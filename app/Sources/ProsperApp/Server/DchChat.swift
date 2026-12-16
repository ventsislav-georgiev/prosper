import Foundation
import ProsperDCH
import ProsperEngineKernel
import os

/// #618: the phone chats with this Mac's local agent model over Remote Terminal (P3 of the
/// phone-parity plan). DchConnection only dispatches 0x1e models and 0x1f chat here; one
/// instance (`shared`) serves every connection, so one phone chat runs at a time.
///
/// Residency: the engine comes from ModelResidencyCoordinator. While it is resident inline
/// autocomplete is off (CoreBridge checks isAgentActive), so a model the PHONE loaded is
/// released again after `idleDelay` with no phone chat, chat window or agent turn. A model
/// the Mac loaded is the Mac's to release (its chat window closing does it).
///
/// Every closure is a seam with the production default; tests never load a model. Under
/// XCTest the default `isModelOnDisk` is false, so an unstubbed test never reaches the
/// coordinator (the handshake of every connection test asks it).
final class DchChat: @unchecked Sendable {
    static let shared = DchChat()

    typealias Reply = DchControlOps.Reply

    /// The one model the phone can use. Read only: agentModel syncs between Macs.
    var modelId: @Sendable () -> String = { EngineSettings.current.agentModel }
    var isModelOnDisk: @Sendable (String) -> Bool = {
        NSClassFromString("XCTestCase") == nil && ModelFiles.isModelDownloaded($0)
    }
    var isResident: @Sendable () async -> Bool = { await ModelResidencyCoordinator.shared.currentAgentEngine() != nil }
    /// The id of the resident agent model, nil when none. Default: asks the coordinator (a read; under XCTest nothing
    /// is resident unless a row put an engine in, so it answers nil and loads nothing). Runs on the cooperative pool.
    var residentId: @Sendable () async -> String? = { await ModelResidencyCoordinator.shared.currentAgentModelId() }
    /// Takes the id this chat read and returns the engine with the id it holds (#1181: another model may be
    /// resident); the think format follows the returned id. Runs on the cooperative pool.
    var acquire: @Sendable (String) async throws -> (engine: any AgentChatEngine, modelId: String) = { id in
        try await ModelResidencyCoordinator.shared.acquireLoadedAgent(modelId: id) { _, _ in }
    }
    var release: @Sendable () async -> Void = { await ModelResidencyCoordinator.shared.releaseAgent() }
    /// The Mac's own agent is mid-turn. The llama engine is one actor and a decode never
    /// yields, so a phone chat would block the Mac's agent for a whole generation.
    var macAgentBusy: @MainActor @Sendable () -> Bool = { AgentController.shared.isActive }
    var macChatOpen: @MainActor @Sendable () -> Bool = { ChatWindow.shared.isOpen }
    var idleDelay: TimeInterval = 300
    /// #1640: 10 % slack on the idle release (minutes away; nobody sees the moment). Never changes the delay.
    static func idleTolerance(_ delay: TimeInterval) -> Duration { .seconds(delay.isFinite && delay > 0 ? delay / 10 : 0) }
    /// Runs `fire` after `delay` seconds; tests capture it and fire by hand.
    var schedule: @Sendable (_ delay: TimeInterval, _ fire: @escaping @Sendable () async -> Void) -> Void = { delay, fire in
        Task {
            try? await Task.sleep(for: .seconds(delay), tolerance: DchChat.idleTolerance(delay))
            await fire()
        }
    }

    static let roles: Set<String> = ["system", "user", "assistant"]
    static let defaultMaxTokens = 1024
    static let maxTokensRange = 1...4096
    /// Total UTF-8 bytes of every message's content.
    static let maxContent = 256 << 10

    private let lock = NSLock()
    /// A phone chat holds the model (any connection).
    private var running = false
    /// The phone's acquire loaded the model; the idle timer may free it.
    private var phoneLoaded = false
    /// Bumped per armed timer: only the newest one may release.
    private var idleGeneration = 0
    /// The idle release in progress; a chat waits it out before its own acquire.
    private var releasing: Task<Void, Never>?

    /// "chat" joins machineInfo's ops only while this is true.
    var available: Bool { isModelOnDisk(modelId()) }

    struct Request {
        var model: String?
        var turns: [MLXEngine.ChatTurn]
        var maxTokens: Int
    }

    static func error(_ message: String) -> Data { DchControlOps.error(message) }

    private static let log = EngineHost.current.log.logger(category: "DchServer")

    /// #988: what the phone is told when the load or the generation throws. A fixed sentence per
    /// cause, chosen by the error's TYPE only; the error's text (it can hold a path on this Mac)
    /// goes to this Mac's log, private and cut to 300 characters, never to the phone.
    static func loadFailureText(_ error: Error) -> String {
        log.error("phone chat: model load failed: \(String(String(describing: error).prefix(300)), privacy: .private)")
        if case .modelMissing = error as? LlamaAgentEngine.EngineError { return "The model file is missing on the Mac." }
        return "The model could not be loaded on the Mac."
    }

    static func inferenceFailureText(_ error: Error) -> String {
        log.error("phone chat: inference failed: \(String(String(describing: error).prefix(300)), privacy: .private)")
        if case .promptTooLong = error as? LlamaAgentEngine.EngineError { return "The conversation is too long for the model on the Mac." }
        return "The Mac could not finish the answer."
    }

    /// `{model?, messages: [{role, content}], max_tokens?}`; nil for any other shape. Unknown
    /// keys are ignored. max_tokens is clamped to maxTokensRange.
    static func parse(_ payload: Data) -> Request? {
        guard let o = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let raw = o["messages"] as? [Any], !raw.isEmpty else { return nil }
        var turns: [MLXEngine.ChatTurn] = []
        for m in raw {
            guard let m = m as? [String: Any], let role = m["role"] as? String, roles.contains(role),
                  let content = m["content"] as? String else { return nil }
            turns.append(MLXEngine.ChatTurn(role: role, content: content))
        }
        guard turns.last?.role == "user" else { return nil }
        var req = Request(turns: turns, maxTokens: defaultMaxTokens)
        if let v = o["model"] {
            guard let s = v as? String else { return nil }
            req.model = s
        }
        if let v = o["max_tokens"] {
            // A JSON integer, never a bool (DchSessionMeta.count's rule).
            guard let n = DchSessionMeta.count(v) else { return nil }
            req.maxTokens = min(max(n, maxTokensRange.lowerBound), maxTokensRange.upperBound)
        }
        return req
    }

    /// 0x1e: modelsResp `[{id, name, loaded}]`, the agent model only when it is on disk. #1703: "loaded" is true
    /// while ANY agent model is resident (a chat is answered by it at once, so the phone shows no cold hint). #1716: that
    /// resident model is the one named; the setting model is named only when none is resident.
    func models(_ payload: Data, reply: Reply) async {
        let o = payload.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        guard o?.isEmpty == true else { return reply(Self.error("malformed models request: send nothing or {}")) }
        let id = modelId()
        guard isModelOnDisk(id) else { return reply(DchFrame.encode(DchFrame.modelsResp, json: [Any]())) }
        // #1716: the row names the model that answers: the resident one while loaded (acquireLoadedAgent), else the setting.
        let resident = await residentId()
        let shown = resident ?? id
        let row: [String: Any] = ["id": shown, "name": AgentModelRegistry.model(for: shown).label, "loaded": resident != nil]
        reply(DchFrame.encode(DchFrame.modelsResp, json: [row]))
    }

    /// 0x1f: chatDelta frames through `send`, then exactly one `reply`: chatDone or an error.
    /// Nothing goes out before the first delta, which can be 30 s or more on a first load.
    func chat(_ payload: Data, send: @escaping Reply, reply: Reply) async {
        guard let req = Self.parse(payload) else { return reply(Self.error("malformed")) }
        guard req.turns.reduce(0, { $0 + $1.content.utf8.count }) <= Self.maxContent else {
            return reply(Self.error("too long"))
        }
        let id = modelId()
        guard isModelOnDisk(id) else { return reply(Self.error("no local model")) }
        // #1703 (OQ-190): the id of the model the engine holds is answered too (it is loaded, the acquire returns it).
        // #1728: a known agent model id (the models row may have named it before it was released) is answered by the
        // setting model, as the setting id would be; only an id no registry knows is refused.
        if let m = req.model, m != id, await residentId() != m,
           !AgentModelRegistry.all().contains(where: { $0.id == m }) { return reply(Self.error("unknown model")) }
        let claimed = lock.withLock { () -> Bool in
            guard !running else { return false }
            running = true
            return true
        }
        guard claimed else { return reply(Self.error("busy: another chat is running")) }
        if await macAgentBusy() {
            lock.withLock { running = false }
            return reply(Self.error("busy: the Mac's agent is running"))
        }
        let final = await generate(req, model: id, send: send)
        // Free before the reply, so the phone's next chat is never refused as busy.
        lock.withLock { running = false }
        armIdleTimer()
        reply(final)
    }

    private func generate(_ req: Request, model: String, send: Reply) async -> Data {
        let pending = lock.withLock { releasing }
        await pending?.value
        let engine: any AgentChatEngine
        let loadedId: String
        do {
            let before = await isResident()
            // QA #502 INFO-2: closed while waiting on the release or isResident; the acquire's
            // load can't be cancelled, so never start one for nobody. The reply is dropped.
            guard !Task.isCancelled else { return DchFrame.encode(DchFrame.chatDone, json: ["stop": "stop"]) }
            let loaded = try await acquire(model)
            engine = loaded.engine
            loadedId = loaded.modelId
            if !before { lock.withLock { phoneLoaded = true } }
        } catch {
            return Self.error(Self.loadFailureText(error))
        }
        // QA #500 INFO-5: the connection closed during the acquire. phoneLoaded stays as set,
        // so the idle timer still frees a model the phone loaded; the reply is dropped.
        guard !Task.isCancelled else { return DchFrame.encode(DchFrame.chatDone, json: ["stop": "stop"]) }
        do {
            // Closing the connection cancels this Task; the stream ends its generation.
            let stream = engine.generateChat(messages: req.turns, tools: [], maxTokens: req.maxTokens,
                                             temperature: 0.7, topP: 0.95, stop: [])
            // #1181: a leading think block is never sent (the server's StreamSplitter, its format gate). No tool
            // markers: the phone chat has no tools, so every other turn goes out in today's chunks.
            let format = AgentModelRegistry.toolFormat(for: loadedId)
            var splitter = StreamSplitter(markers: [], leadingThink: StreamSplitter.dropsLeadingThink(format))
            for try await chunk in stream {
                let text = splitter.ingest(chunk)
                if !text.isEmpty { send(DchFrame.encode(DchFrame.chatDelta, json: ["text": text])) }
            }
            guard !Task.isCancelled else { return DchFrame.encode(DchFrame.chatDone, json: ["stop": "stop"]) }
            let tail = splitter.finish()
            if !tail.isEmpty { send(DchFrame.encode(DchFrame.chatDelta, json: ["text": tail])) }
            // Ended inside the block: nothing was sent; the fixed line is the whole answer, once.
            if splitter.endedInThink { send(DchFrame.encode(DchFrame.chatDelta, json: ["text": StreamSplitter.unclosedThinkNotice])) }
        } catch {
            return Self.error(Self.inferenceFailureText(error))
        }
        // The engine can't tell a natural stop from the max_tokens limit, so this is always "stop".
        // A cancelled chat (connection closed) ends here too; its reply is dropped.
        return DchFrame.encode(DchFrame.chatDone, json: ["stop": "stop"])
    }

    /// (Re)starts the idle release after a chat, only for a model the phone loaded.
    private func armIdleTimer() {
        let gen = lock.withLock { () -> Int? in
            guard phoneLoaded else { return nil }
            idleGeneration += 1
            return idleGeneration
        }
        guard let gen else { return }
        schedule(idleDelay) { [self] in await idleFired(gen) }
    }

    /// The newest timer, with no phone chat running: releases unless the Mac's chat window
    /// is open or its agent is mid-turn. In those two the Mac is using the model and its own
    /// lifecycle releases it, so the phone gives up its claim.
    private func idleFired(_ gen: Int) async {
        func current() -> Bool { phoneLoaded && idleGeneration == gen && !running }
        // One check, after the hop: a chat that claims first makes it false, one that claims
        // later waits on `releasing`.
        let macUsing = await macChatOpen() ? true : await macAgentBusy()
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard current() else { return nil }
            phoneLoaded = false
            guard !macUsing else { return nil }
            let release = release
            let t = Task { await release() }
            releasing = t
            return t
        }
        guard let task else { return }
        await task.value
        lock.withLock { if releasing == task { releasing = nil } }
    }
}
