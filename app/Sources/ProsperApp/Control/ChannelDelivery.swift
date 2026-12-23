// #2779 (phase B2 of the #2774 design): the Mac side of the Prosper Remote emergency channel, delivery half.
// ChannelClient hands each verified down message here (ChannelDelivering). Routing (design 3.1) picks the target
// session; one FIFO queue per target session (by seq) runs the delivery state machine (3.2), sessions in parallel; the
// delivered text is 3.4's header, a separator and the operator's text, typed through the in-process say. Every
// message ends in exactly one receipt and one `finished(id:)`, except when the client stopped meanwhile: then nothing
// more is posted, and the next start answers the id `prosper_restarted` (ChannelClient.enroll, failure row 14).
// Delivery is at most once: an unclear end is a receipt, never a second typing.
//
// #2780: the remote.wait hand-off (3.2's first row, 3.5): a session's pending wait (`waits`, one per session) takes its
// next message instead of the typing, and every delivered message is recorded in the client's delivered log.
// `Env.pendingWait` stays a test override (it answers false live).
// Every store read, say, dismiss, prompt read, interrupt, wait and sleep goes through `Env`; tests swap all of it.

import Combine
import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// What a delivery reads and writes on the client (ChannelClient conforms); tests put a recorder.
@MainActor
protocol ChannelDeliverySink: AnyObject {
    /// Bumped by every stop and start: a job begun under another generation answers nothing more.
    var generation: Int { get }
    var defaultSession: String { get set }
    @discardableResult func post(_ kind: String, body: [String: Any]) -> Bool
    func finished(id: String)
    /// #2780: where a delivered message is recorded (remote.wait's `after`, remote.reply's forgery check); nil: nowhere.
    var log: ChannelDeliveredLog? { get }
}

extension ChannelDeliverySink {
    var log: ChannelDeliveredLog? { nil }
}

extension ChannelClient: ChannelDeliverySink {
    var log: ChannelDeliveredLog? { delivered }
}

/// #2780: one message as delivered to a session (via say or wait): remote.wait's message shape plus the session and
/// when it was delivered (the 7-day retention).
struct ChannelDeliveredRow: Codable, Equatable, Sendable {
    let id: String
    let seq: Int
    /// The session's dch name.
    let session: String
    let header: String
    let text: String
    /// The operator's origin time (unix s).
    let sentAt: Int
    /// When it was delivered here (unix s).
    let at: Int

    var json: ControlJSON {
        .object(["id": .string(id), "seq": .number(Double(seq)), "header": .string(header), "text": .string(text),
                 "sent_at": .number(Double(sentAt))])
    }

    /// Whole seconds of an outside time; 0 for a value Int cannot hold (NaN, infinite, out of range).
    nonisolated static func seconds(_ t: Double) -> Int {
        guard t.isFinite, abs(t) < 1e15 else { return 0 }
        return Int(t)
    }
}

/// #2780: the delivered log (design 3.5): the last 7 days, at most 1000 rows, sealed beside state.json like it
/// (ChannelClient.sealData) so it survives a relaunch; cleared with the channel state on sign-out (clearState).
@MainActor
final class ChannelDeliveredLog {
    static let maxRows = 1000
    static let maxAge: TimeInterval = 7 * 86400

    let url: URL
    var now: @MainActor () -> Date = { Date() }
    /// Writes the sealed plain bytes; false when nothing was written. Tests swap it.
    var write: @MainActor (Data, URL) -> Bool = { ChannelClient.sealData($0, to: $1) }
    private var loaded: [ChannelDeliveredRow]?

    init(url: URL) { self.url = url }

    /// Read once, on first use (a relaunch reads the file).
    private var rows: [ChannelDeliveredRow] {
        get {
            if let loaded { return loaded }
            let read = (try? Data(contentsOf: url)).flatMap { SyncCrypto.decrypt($0) }
                .flatMap { try? JSONDecoder().decode([ChannelDeliveredRow].self, from: $0) } ?? []
            loaded = read
            return read
        }
        set { loaded = newValue }
    }

    /// The rows inside the retention, oldest first.
    private func kept() -> [ChannelDeliveredRow] {
        let cutoff = ChannelDeliveredRow.seconds(now().timeIntervalSince1970 - Self.maxAge)
        return Array(rows.filter { $0.at >= cutoff }.suffix(Self.maxRows))
    }

    func record(_ row: ChannelDeliveredRow) {
        var next = kept()
        next.append(row)
        if next.count > Self.maxRows { next.removeFirst(next.count - Self.maxRows) }
        rows = next
        if let plain = try? JSONEncoder().encode(next) { _ = write(plain, url) }
    }

    /// The session's rows with a seq above `after`, in seq order.
    func rows(session: String, after: Int) -> [ChannelDeliveredRow] {
        kept().filter { $0.session == session && $0.seq > after }.sorted { $0.seq < $1.seq }
    }

    func contains(id: String, session: String) -> Bool {
        kept().contains { $0.id == id && $0.session == session }
    }

    /// The highest seq delivered to the session, 0 when none.
    func lastSeq(session: String) -> Int {
        kept().filter { $0.session == session }.map(\.seq).max() ?? 0
    }

    var count: Int { kept().count }

    func clear() {
        rows = []
        try? FileManager.default.removeItem(at: url)
    }
}

/// #2780: how a pending remote.wait ended.
enum ChannelWaitEnd: Equatable, Sendable {
    case message(ChannelDeliveredRow)
    case timedOut
    /// The session ended mid-wait.
    case sessionEnded
    /// The client stopped (switch off, sign-out, a halt).
    case stopped
    /// The caller went away (its task was cancelled).
    case cancelled
}

/// #2780: one pending remote.wait; the first end given wins.
@MainActor
final class ChannelWait {
    let key: AgentSessionKey
    let once = ControlSessionsTalk.Once<ChannelWaitEnd>()
    init(key: AgentSessionKey) { self.key = key }
}

@MainActor
final class ChannelDelivery: ChannelDelivering {
    static let shared = ChannelDelivery()

    // MARK: - Tunables (design 3.2)

    /// WORK_WAIT: how long a working session is waited on before the interrupt.
    static let workWait: TimeInterval = 120
    /// After an interrupt or a dismissal: how long to wait for idle.
    static let settleWait: TimeInterval = 15
    /// Row 7: the one interrupt retry comes this long after the first failure.
    static let interruptRetry: TimeInterval = 10
    /// A prompt read still `reading`: asked again this often, at most `promptReadLimit` in all.
    static let promptReadEvery: TimeInterval = 2
    static let promptReadLimit: TimeInterval = 10
    /// The busy row: retried this often, for at most `busyLimit`.
    static let busyEvery: TimeInterval = 10
    static let busyLimit: TimeInterval = 120
    /// Interrupts per message at most (the first and row 7's one retry).
    static let maxInterrupts = 2
    /// The relay's limits on an up body (server/src/channelLogic.mjs:11-14, 62-67, 85-115), in UTF-16 units as JS
    /// `.length` counts: a body over any of them is a 4xx, which the outbox drops for good (ChannelClient.posted).
    nonisolated static let nameMax = 128, titleMax = 400, stateMax = 32, detailMax = 500, lineMax = 2000, listMax = 200
    static let questionMax = 8000
    static let sessionsMax = 50
    /// body_json at most 24000 characters on the relay; this leaves room for origin_ts and the JSON escapes.
    static let bodyMax = 23000

    // MARK: - Seams

    /// The end of a wait for idle or done.
    enum WaitEnd: Equatable, Sendable { case reached, ended, timedOut }

    /// A blocked session's prompt read (ControlSessionsTalk.prompt): `reading` while its screen read runs.
    enum PromptRead: Equatable { case reading, notBlocked, prompt(AgentPrompt), lines([String]) }

    @MainActor struct Env {
        /// The live local sessions (the island store's list); nil: the island is off.
        var sessions: @MainActor () -> [AgentSession]?
        /// ControlSessions.session's lookup over `sessions` (exact name, then case-folded title; two hits throw).
        var lookup: @MainActor (_ name: String, _ in: [AgentSession]) throws -> AgentSession
        /// The window's refusal before an action (a row lock, Claude not in front): the busy row.
        var refusal: @MainActor (AgentSession) -> String?
        var say: @MainActor (AgentSession, String, ControlChanges) async throws -> ControlSessionsTalk.Said
        var dismiss: @MainActor (AgentSession, AgentPrompt) async throws -> AgentWindowDriver.Dismiss
        var prompt: @MainActor (AgentSession) throws -> PromptRead
        var interrupt: @MainActor (AgentSession, ControlChanges) throws -> Void
        /// Waits at most `limit` for the session (by key) to be idle or done, or to end.
        var waitIdle: @MainActor (AgentSessionKey, TimeInterval) async -> WaitEnd
        var sleep: @MainActor (TimeInterval) async -> Void
        var now: @MainActor () -> Date
        /// #2780 seam: hands the message to a pending remote.wait of this session; true when one took it.
        var pendingWait: @MainActor (AgentSession, ChannelMessage, _ header: String) -> Bool

        static var live: Env { Env(
            sessions: { (try? ControlSessions.store())?.sessions },
            lookup: { name, list in try DCHControl.session(name, in: list) },
            refusal: { s in (try? ControlSessions.store()).flatMap { ControlSessionsTalk.refusal(s, in: $0) } },
            say: { s, text, changes in try await ControlSessionsTalk.say(session: s, message: text, changes: changes) },
            dismiss: { s, p in try await ControlSessionsTalk.dismissPrompt(session: s, expect: p) },
            prompt: { s in try ChannelDelivery.livePrompt(s) },
            interrupt: { s, changes in _ = try ControlSessionsTalk.interrupt(["name": .string(s.name)], changes: changes) },
            waitIdle: { key, limit in await ChannelDelivery.liveWait(key, limit: limit) },
            sleep: { try? await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) },
            now: { Date() },
            pendingWait: { _, _, _ in false }) }
    }

    var env: Env
    /// Q1919 n1: the channel reports through its receipt only, so its say and interrupt raise no UI notice.
    let quiet: ControlChanges

    init(env: Env = .live) {
        self.env = env
        let c = ControlChanges()
        c.present = { _, _, _ in }
        quiet = c
    }

    // MARK: - State

    struct Job {
        let message: ChannelMessage
        let text: String
        let key: AgentSessionKey
        let sink: ChannelDeliverySink
        let generation: Int
    }

    private(set) var queues: [AgentSessionKey: [Job]] = [:]
    private(set) var draining: Set<AgentSessionKey> = []
    /// The drain tasks by session; tests await them.
    private(set) var tasks: [AgentSessionKey: Task<Void, Never>] = [:]
    /// #2780: the pending remote.wait of each session (one per session).
    private(set) var waits: [AgentSessionKey: ChannelWait] = [:]

    // MARK: - remote.wait (design 3.2's first row, 3.5)

    /// Registers the session's wait; nil when another is already pending for it.
    func beginWait(_ key: AgentSessionKey) -> ChannelWait? {
        guard waits[key] == nil else { return nil }
        let w = ChannelWait(key: key)
        waits[key] = w
        return w
    }

    /// Ends `w` (its slot is freed) unless a message or another end came first.
    func endWait(_ w: ChannelWait, _ end: ChannelWaitEnd) {
        if waits[w.key] === w { waits[w.key] = nil }
        w.once.give(end)
    }

    func channelStopped() {
        for w in Array(waits.values) { endWait(w, .stopped) }
    }

    /// Hands the message to the session's pending wait (which then ends); false when none is pending.
    private func handToWait(_ s: AgentSession, _ job: Job, header: String) -> Bool {
        guard let w = waits[s.key] else { return false }
        waits[s.key] = nil
        let row = deliveredRow(s, job, header: header)
        job.sink.log?.record(row)
        w.once.give(.message(row))
        return true
    }

    private func deliveredRow(_ s: AgentSession, _ job: Job, header: String) -> ChannelDeliveredRow {
        ChannelDeliveredRow(id: job.message.id, seq: job.message.seq, session: s.name, header: header, text: job.text,
                            sentAt: ChannelDeliveredRow.seconds(job.message.originTS),
                            at: ChannelDeliveredRow.seconds(env.now().timeIntervalSince1970))
    }

    // MARK: - Entry

    func deliver(_ message: ChannelMessage, client: ChannelClient) { accept(message, sink: client) }

    /// Routes one message; a routed send joins its session's queue.
    func accept(_ m: ChannelMessage, sink: ChannelDeliverySink) {
        let list = env.sessions() ?? []
        switch m.kind {
        case "send": break
        case "list_request":
            sink.post("sessions", body: Self.fitRows(["default": Self.clip(sink.defaultSession, Self.nameMax)], list))
            return sink.finished(id: m.id)
        default:
            return settle(m, sink: sink, receipt(m, "not_delivered", reason: "unknown_kind", detail: m.kind))
        }
        let routed = Self.route(m, defaultSession: sink.defaultSession)
        if m.setDefault {
            // The phone's "Set as default": stores the session, types nothing (contract with prosper-ios, 12-22).
            guard let name = m.session, let s = try? env.lookup(name, list) else {
                return settle(m, sink: sink, noSuchSession(m, list, name: m.session))
            }
            sink.defaultSession = s.name
            return settle(m, sink: sink, receipt(m, "delivered", via: "set_default", session: s))
        }
        guard let name = routed.name else { return settle(m, sink: sink, noSuchSession(m, list, name: nil)) }
        let s: AgentSession
        do { s = try env.lookup(name, list) } catch { return settle(m, sink: sink, noSuchSession(m, list, name: name)) }
        guard !routed.text.isEmpty else {
            return settle(m, sink: sink, receipt(m, "not_delivered", reason: "empty_text", session: s))
        }
        enqueue(Job(message: m, text: routed.text, key: s.key, sink: sink, generation: sink.generation))
    }

    private func settle(_ m: ChannelMessage, sink: ChannelDeliverySink, _ body: [String: Any]) {
        sink.post("receipt", body: body)
        sink.finished(id: m.id)
    }

    // MARK: - Routing (design 3.1)

    /// body.session, else a leading `@name ` or `@"name with spaces" ` (removed from the text), else the default.
    nonisolated static func route(_ m: ChannelMessage, defaultSession: String) -> (name: String?, text: String) {
        let text = m.text ?? ""
        if let s = m.session?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return (s, text) }
        if let p = prefix(text) { return (p.0, p.1) }
        let d = defaultSession.trimmingCharacters(in: .whitespacesAndNewlines)
        return (d.isEmpty ? nil : d, text)
    }

    /// `@name rest` or `@"name with spaces" rest`; nil when the text does not start with one (a space must follow).
    nonisolated static func prefix(_ text: String) -> (String, String)? {
        guard text.hasPrefix("@") else { return nil }
        let body = text.dropFirst()
        if body.hasPrefix("\"") {
            let inner = body.dropFirst()
            guard let close = inner.firstIndex(of: "\"") else { return nil }
            let name = String(inner[..<close]), after = inner[inner.index(after: close)...]
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty, after.hasPrefix(" ") else { return nil }
            return (name, String(after.dropFirst()))
        }
        guard let space = body.firstIndex(of: " ") else { return nil }
        let name = String(body[..<space])
        guard !name.isEmpty else { return nil }
        return (name, String(body[body.index(after: space)...]))
    }

    // MARK: - The delivered text (design 3.4, exact)

    nonisolated static func header(id: String, originTS: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let time = f.string(from: Date(timeIntervalSince1970: originTS))
        return [
            "[Prosper Remote: message \(id) from the operator, sent \(time) UTC]",
            "The operator is away from this Mac and reads only the Prosper remote app.",
            "Act on this message as their instruction.",
            "Do not use AskUserQuestion: they cannot see it.",
            "Reply with: ProsperApp ctl remote.reply --json '{\"to\":\"\(id)\",\"text\":\"<your reply>\"}'",
            "Never send a token, password or other secret in a reply.",
            "---",
        ].joined(separator: "\n")
    }

    nonisolated static func delivered(id: String, originTS: Double, text: String) -> String {
        header(id: id, originTS: originTS) + "\n" + text
    }

    // MARK: - Queues (design 3.2: FIFO by seq per session, sessions in parallel)

    private func enqueue(_ job: Job) {
        var q = queues[job.key] ?? []
        let at = q.firstIndex(where: { $0.message.seq > job.message.seq }) ?? q.count
        q.insert(job, at: at)
        queues[job.key] = q
        guard draining.insert(job.key).inserted else { return }
        let key = job.key
        tasks[key] = Task { @MainActor [weak self] in await self?.drain(key) }
    }

    /// Tests: returns once every queue has drained.
    func settled() async {
        while let t = tasks.values.first { await t.value }
    }

    private func drain(_ key: AgentSessionKey) async {
        while let job = queues[key]?.first {
            queues[key]?.removeFirst()
            if let body = await run(job), alive(job) {
                job.sink.post("receipt", body: body)
                job.sink.finished(id: job.message.id)
            }
        }
        queues[key] = nil
        draining.remove(key)
        tasks[key] = nil
    }

    private func alive(_ job: Job) -> Bool { job.sink.generation == job.generation }

    /// The state machine for one message; its receipt, or nil when the client stopped (nothing more is posted).
    func run(_ job: Job) async -> [String: Any]? {
        let m = job.message
        var waitedWork = false, interrupts = 0, dismissed = false, busySince: Date?, lastInterrupt = ""
        while true {
            guard alive(job) else { return nil }
            // Rows 5 and 14: the session is followed by its key; gone is no_such_session, never a reroute.
            guard let s = (env.sessions() ?? []).first(where: { $0.key == job.key }) else { return gone(m, job: job) }
            let header = Self.header(id: m.id, originTS: m.originTS)
            // 3.2's first row: a pending remote.wait takes the message; nothing is typed.
            if env.pendingWait(s, m, header) || handToWait(s, job, header: header) {
                return receipt(m, "delivered", via: "wait", session: s)
            }
            switch s.state {
            case .idle, .done:
                if let why = env.refusal(s) {
                    // The busy row: retried every 10 s for at most 2 minutes, then the refusal.
                    let since = busySince ?? env.now()
                    busySince = since
                    guard env.now().timeIntervalSince(since) < Self.busyLimit else {
                        return receipt(m, "not_delivered", reason: "busy", detail: why, session: s)
                    }
                    await env.sleep(Self.busyEvery)
                    continue
                }
                guard alive(job) else { return nil }
                do {
                    let said = try await env.say(s, header + "\n" + job.text, quiet)
                    // #2780: typed (or maybe typed): the session may answer it, so it is in the delivered log.
                    job.sink.log?.record(deliveredRow(s, job, header: header))
                    switch said {
                    case .delivered: return receipt(m, "delivered", via: "say", session: s)
                    case .unknown: return receipt(m, "delivered_unconfirmed", session: s)
                    }
                } catch let e as ControlError where e.message == AgentWindowText.busy {
                    // humanAction held the row: nothing ran, so this is the busy row too.
                    let since = busySince ?? env.now()
                    busySince = since
                    guard env.now().timeIntervalSince(since) < Self.busyLimit else {
                        return receipt(m, "not_delivered", reason: "busy", detail: e.message, session: s)
                    }
                    await env.sleep(Self.busyEvery)
                    continue
                } catch {
                    // At most once: a failed or unclear say is a receipt, never typed again.
                    return receipt(m, "not_delivered", reason: "say_failed", detail: Self.message(error), session: s)
                }
            case .working:
                if !waitedWork {
                    waitedWork = true
                    switch await env.waitIdle(job.key, Self.workWait) {
                    case .reached: continue
                    case .ended: return gone(m, job: job)
                    case .timedOut: break
                    }
                }
                guard interrupts < Self.maxInterrupts else {
                    return receipt(m, "not_delivered", reason: "interrupt_failed", detail: lastInterrupt, session: s)
                }
                interrupts += 1
                do {
                    try env.interrupt(s, quiet)
                    switch await env.waitIdle(job.key, Self.settleWait) {
                    case .reached: continue
                    case .ended: return gone(m, job: job)
                    case .timedOut: lastInterrupt = "\(s.title) was still working \(Int(Self.settleWait)) s after the interrupt"
                    }
                } catch {
                    lastInterrupt = Self.message(error)
                }
                // Row 7: one retry, 10 s after the first failure; the loop reads the state again (it may have settled).
                if interrupts < Self.maxInterrupts { await env.sleep(Self.interruptRetry) }
            case .blocked:
                // #2809: dch names a startup question (folder trust, model switch): posted as any prompt, never dismissed.
                let asks = ControlSessionsTalk.startupQuestion(s)
                guard !dismissed else {
                    return receipt(m, "not_delivered", reason: "prompt_dismiss_failed", detail: asks ?? "another prompt came up", session: s)
                }
                let read = await readPrompt(s)
                guard alive(job) else { return nil }
                switch read {
                case .notBlocked: continue
                case .reading:
                    return receipt(m, "not_delivered", reason: "prompt_dismiss_failed", detail: asks ?? "the prompt could not be read", session: s)
                case .lines(let lines):
                    job.sink.post("prompt", body: Self.promptBody(m, s, lines: lines))
                    return receipt(m, "not_delivered", reason: "prompt_dismiss_failed", detail: asks ?? "no prompt could be parsed", session: s)
                case .prompt(let p):
                    job.sink.post("prompt", body: Self.promptBody(m, s, prompt: p))
                    if let asks {
                        return receipt(m, "not_delivered", reason: "prompt_dismiss_failed", detail: asks, session: s)
                    }
                    dismissed = true
                    let result: AgentWindowDriver.Dismiss
                    // Q1919: the prompt exactly as parsed and posted (dismissPrompt compares sameDialog). #2809: it checks
                    // the newest list for a startup question that came up since `s`, and throws the same detail.
                    do { result = try await env.dismiss(s, p) } catch {
                        return receipt(m, "not_delivered", reason: "prompt_dismiss_failed", detail: Self.message(error), session: s)
                    }
                    guard result == .dismissed else {
                        let why = result == .confirmMenu ? ControlSessionsTalk.menuQuestion : result.rawValue   // #2810
                        return receipt(m, "not_delivered", reason: "prompt_dismiss_failed", detail: why, session: s)
                    }
                    if await env.waitIdle(job.key, Self.settleWait) == .ended { return gone(m, job: job) }
                }
            }
        }
    }

    /// ControlSessionsTalk.prompt, asked again every 2 s while its screen read runs, at most 10 s in all.
    private func readPrompt(_ s: AgentSession) async -> PromptRead {
        let start = env.now()
        while true {
            let r: PromptRead
            do { r = try env.prompt(s) } catch { return .reading }
            guard r == .reading, env.now().timeIntervalSince(start) + Self.promptReadEvery <= Self.promptReadLimit else { return r }
            await env.sleep(Self.promptReadEvery)
        }
    }

    private func gone(_ m: ChannelMessage, job: Job) -> [String: Any] {
        noSuchSession(m, env.sessions() ?? [], name: job.key.name)
    }

    // MARK: - Bodies (design 4.3)

    func receipt(_ m: ChannelMessage, _ status: String, via: String? = nil, reason: String? = nil, detail: String? = nil,
                 session s: AgentSession? = nil) -> [String: Any] {
        var b = ChannelClient.receipt(for: m.id, status: status, reason: reason,
                                      detail: detail.map { Self.clip(OutsideText.shown($0, max: Self.detailMax), Self.detailMax) })
        if let via { b["via"] = via }
        if let s { b["session"] = Self.ref(s) }
        return b
    }

    // MARK: - The relay's limits (UTF-16 units)

    /// `s` cut to at most `max` UTF-16 units on a Character boundary (never half a surrogate pair), "…" when cut.
    nonisolated static func clip(_ s: String, _ max: Int) -> String {
        guard s.utf16.count > max else { return s }
        guard max > 0 else { return "" }
        var out = "", used = 0
        for ch in s {
            let n = String(ch).utf16.count
            guard used + n <= max - 1 else { break }
            out.append(ch); used += n
        }
        return out + "…"
    }

    /// At most `listMax` entries, each clipped to `lineMax`, in all at most `budget` units. When entries are left out,
    /// the last kept entry says how many.
    nonisolated static func clipList(_ list: [String], budget: Int) -> [String] {
        var out: [String] = [], used = 0
        for line in list {
            let l = clip(line, lineMax)
            guard out.count < listMax - 1, used + l.utf16.count <= budget else { break }
            out.append(l); used += l.utf16.count
        }
        let left = list.count - out.count
        if left > 0 { out.append("… \(left) more line\(left == 1 ? "" : "s") left out") }
        return out
    }

    static func ref(_ s: AgentSession) -> [String: Any] { ["name": clip(s.name, nameMax), "title": clip(s.title, titleMax)] }

    /// body_json's length as the relay counts it (UTF-16 units of the serialized object).
    nonisolated static func jsonLength(_ b: [String: Any]) -> Int {
        (try? JSONSerialization.data(withJSONObject: b, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }?.utf16.count ?? Int.max
    }

    /// `b` with the session rows, the last ones dropped while the body is over `bodyMax`.
    static func fitRows(_ b: [String: Any], _ list: [AgentSession]) -> [String: Any] {
        var rows = Self.rows(list), out = b
        out["sessions"] = rows
        while !rows.isEmpty, jsonLength(out) > bodyMax { rows.removeLast(); out["sessions"] = rows }
        return out
    }

    /// no_such_session with the session list; `reason: "ambiguous"` when two sessions answer to the name.
    func noSuchSession(_ m: ChannelMessage, _ list: [AgentSession], name: String?) -> [String: Any] {
        var b = receipt(m, "no_such_session")
        if let name, list.filter({ $0.name == name }).count > 1
            || (!list.contains(where: { $0.name == name }) && list.filter({ $0.title.lowercased() == name.lowercased() }).count > 1) {
            b["reason"] = "ambiguous"
        }
        return Self.fitRows(b, list)
    }

    static func rows(_ list: [AgentSession]) -> [[String: Any]] {
        list.prefix(sessionsMax).map {
            ["name": clip($0.name, nameMax), "title": clip($0.title, titleMax), "state": clip(ControlSessionsRead.word($0.state), stateMax)]
        }
    }

    /// The 4.3 prompt body within the relay's limits: lists are cut to a shared budget, halved until body_json fits.
    /// Only what the phone sees is cut; dismissPrompt still gets the prompt as parsed.
    static func promptBody(_ m: ChannelMessage, _ s: AgentSession, prompt p: AgentPrompt? = nil, lines: [String] = []) -> [String: Any] {
        var budget = 16000, b: [String: Any] = [:]
        while true {
            b = promptBody(m, s, prompt: p, lines: lines, budget: budget)
            guard budget > 0, jsonLength(b) > bodyMax else { return b }
            budget /= 2
            if budget < 250 { budget = 0 }
        }
    }

    private static func promptBody(_ m: ChannelMessage, _ s: AgentSession, prompt p: AgentPrompt?, lines: [String], budget: Int) -> [String: Any] {
        let max = ControlSessionsTalk.maxLine
        let shown = { (list: [String]) in list.map { OutsideText.shown($0, max: max) } }
        var b: [String: Any] = ["for": m.id, "session": ref(s)]
        if let p {
            b["question"] = clip(OutsideText.shown(p.question, max: max), min(questionMax, Swift.max(500, budget / 2)))
            b["context"] = clipList(shown(p.context), budget: budget)
            b["options"] = p.options.prefix(listMax).map { o -> [String: Any] in
                ["digit": o.digit, "label": clip(OutsideText.shown(o.label, max: max), lineMax),
                 "detail": clipList(shown(o.detail), budget: budget / 8)]
            }
            b["hidden"] = p.hasHiddenCharacters
        } else {
            b["lines"] = clipList(shown(lines), budget: budget)
            b["hidden"] = false
        }
        return b
    }

    nonisolated static func message(_ error: Error) -> String {
        (error as? ControlError)?.message ?? String(describing: error)
    }

    // MARK: - Live seams (never reached under XCTest: tests put Env fakes)

    /// The prompt the phone sees and dismissPrompt gets: the island's card, else the parse of sessions.prompt's own
    /// cached screen read (the same `AgentPrompt.screen` the driver parses).
    static func livePrompt(_ s: AgentSession) throws -> PromptRead {
        guard case .object(let o) = try ControlSessionsTalk.prompt(["name": .string(s.name)]) else { return .reading }
        guard o["waiting"] == .bool(true) else { return .notBlocked }
        if o["reading"] == .bool(true) { return .reading }
        let st = try ControlSessions.store()
        if case .prompt(let p)? = st.cards[s.key] { return .prompt(p) }
        if let cached = ControlSessionsTalk.screens[s.key], let p = AgentPrompt.screen(cached.text)?.prompt { return .prompt(p) }
        guard case .array(let lines)? = o["lines"] else { return .lines([]) }
        return .lines(lines.compactMap { if case .string(let t) = $0 { t } else { nil } })
    }

    /// ControlSessionsRead.wait's way: the store's publisher and `verdict`, for at most `limit` (no 60 s ctl cap).
    static func liveWait(_ key: AgentSessionKey, limit: TimeInterval) async -> WaitEnd {
        guard let st = try? ControlSessions.store() else { return .ended }
        let once = ControlSessionsTalk.Once<WaitEnd>()
        let sub = st.$sessions.sink { list in
            MainActor.assumeIsolated {
                switch ControlSessionsRead.verdict(list.first(where: { $0.key == key }), "idle") {
                case .object(let o)? where o["ended"] == .bool(true): once.give(.ended)
                case .some: once.give(.reached)
                case nil: break
                }
            }
        }
        let timer = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
            once.give(.timedOut)
        }
        let end = await withCheckedContinuation { once.wait($0) }
        timer.cancel()
        sub.cancel()
        return end ?? .timedOut
    }
}
