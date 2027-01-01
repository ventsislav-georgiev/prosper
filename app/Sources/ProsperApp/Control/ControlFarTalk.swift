import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// #3354: sessions.say with `host`, and the first message of a session resumed on another Mac: one
/// `dch --host H --say NAME --say-stdin --json < TEXT` (#3669; an older dch: `--json -- TEXT`) on the island's one runner, as a spoken message goes (SessionTalkRunner).
/// Before it: the text by the local rule and the remote one, the session by ControlFar.session, its state as its Mac lists
/// it now. What that Mac does not tell is refused. After it that Mac's dch decides: it types only into an empty composer,
/// never over a question, and says why not. Its codes are read, its sentences are not passed on.
extension ControlFar {
    /// The island's runner and the env of its calls; none that runs anything under XCTest.
    static var talk: @MainActor () -> (runner: DchActionRunner, env: @Sendable (String) -> [String: String]) = {
        guard NSClassFromString("XCTestCase") == nil else {
            return (DchActionRunner(launch: { _, _, _, _, _, _ in (-1, Data()) }), { _ in [:] })
        }
        let c = AgentIslandController.shared
        return (c.runner, c.controlEnv)
    }

    static let tooLong = "the message is too long for a session of another Mac (over \(SessionTalkCard.farCap / 1024) KB as it is sent)"
    static let sayUnknownNote = "the other Mac did not say how it ended: the message may have arrived, so do not send it again by itself; "
        + "sessions.screen with host tells"
    static let resumeSilentNote = "resumed; " + sayUnknownNote

    static let messageNeeds = "a message for a session of another Mac needs dch \(DchCommand.versionString(AgentRemoteSessions.remoteFollowDch)) on this Mac"

    // MARK: The checks

    /// The message as it goes out: the local say's rule, then the one for a text another Mac gets, then dch's limit of a request.
    static func message(_ args: [String: ControlJSON], key: String = "text") throws -> String {
        let text: String
        switch AgentRemoteStart.checked(try ControlSessionsTalk.text(args, key: key)) {
        case .none: throw ControlError("argument '\(key)' is empty")
        case .refused(let why): throw ControlError(why)
        case .text(let t): text = t
        }
        // #3669: an older dch here puts the text in its request; a Mac there that needs that form for a longer one is told as too old
        guard (try? ControlSessions.store())?.pipesSay == true || SessionTalkCard.wired(text) <= SessionTalkCard.farCap else { throw ControlError(tooLong) }
        return text
    }

    /// Why nothing is typed into `r` now; nil: its Mac says an agent waits there for the next message.
    static func sayRefusal(_ r: Remote) -> ControlError? {
        if let lock = AgentWindowControls.lock((window()?.farActions ?? noWindow).words[AgentSidebar.key(r)]) {
            return ControlError(AgentWindowControls.lockPlaceholder(lock), code: ControlRefusal.code(lock: lock))
        }
        guard !r.stale else { return silent(r.host) }
        let l = label(r.title, r.host)
        guard let agent = r.agent else { return ControlError("\(l): that Mac does not say that Claude or Codex runs in it") }
        let codex = agent == .codex
        switch r.state {
        case .idle?, .done?: break
        case let state?:
            return ControlError(AgentWindowText.named(state == .blocked ? AgentWindowText.blocked : AgentWindowText.working, codex: codex),
                                code: ControlRefusal.code(state: state))
        case nil: return ControlError("\(l): that Mac does not say what it does now")
        }
        guard !codex, r.claudeForeground != true else { return nil }
        return r.claudeForeground == false ? ControlError(AgentWindowText.notForeground, code: ControlRefusal.notInFront)
            : ControlError("\(l): that Mac does not say that Claude is in front")
    }

    // MARK: sessions.say

    static func say(_ args: [String: ControlJSON], _ name: String, _ host: String, _ changes: ControlChanges) async throws -> ControlChange {
        let text = try message(args)
        let r = try await found("sessions.say", name, host), l = label(r.title, r.host)
        let result: ControlJSON = switch try await deliver(r, text, changes) {
        case .delivered: .object(["delivered": .bool(true)])
        case .unknown: .object(["delivered": .string("unknown"), "note": .string(sayUnknownNote)])
        }
        return ControlChange(summary: "\(l): \(text)", result: result, verb: "sent", object: "Message to \(l)", target: l, body: text,
                             session: r.name, host: r.host)
    }

    @MainActor private final class Sending { var over = false }

    /// Types `text` (from `message`) into `r` and waits as the local say does (ControlSessionsTalk.bound). Later than that, or
    /// with the caller gone, it is unknown: it may have been typed. A caller that goes ends the call.
    private static func deliver(_ r: Remote, _ text: String, _ changes: ControlChanges) async throws -> ControlSessionsTalk.Said {
        guard EngineSettings.current.agentControlEnabled else { throw ControlError(ControlChanges.offError) }
        if let e = sayRefusal(r) { throw e }
        let call: AgentWindowModel.FarCall
        switch try ControlSessions.store().farCall(r) {
        case .failure(let why): throw ControlError("Not sent: " + why.words)
        case .success(let c): call = c
        }
        guard let args = AgentIsland.messageArgs([call.name], text) else { throw ControlError("Not sent: not a session dch can name") }
        guard !Task.isCancelled else { throw DCHControl.cancelled }
        let key = AgentSidebar.key(r), (runner, env) = talk(), sending = Sending(), once = ControlSessionsTalk.Once<DchActionResult>()
        let started = runner.start(key, rows: [call.name], path: call.dch, args: ["--host", call.host] + args,
                                   bound: SessionTalkRunner.bound(.message) + AgentRemoteActions.linkSlack,
                                   env: { env(DchCommand.defaultSocketDir) }) { res in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    sending.over = true
                    once.give(res)
                    if case .failure(let e) = said(res, r) {   // also one that comes after the reply, as the local say's
                        changes.presentFailure(command: "sessions.say", title: "Message to \(label(r.title, r.host)) failed", why: e.message,
                                               session: r.name, host: r.host)
                    }
                }
            }
        }
        guard started else { throw ControlError(AgentWindowText.busy, code: ControlRefusal.busy) }
        let sleep = ControlSessionsTalk.sleep, bound = ControlSessionsTalk.bound
        let timer = Task { @MainActor in await sleep(bound); once.give(nil) }
        let res = await withTaskCancellationHandler {
            await withCheckedContinuation { once.wait($0) }
        } onCancel: {
            Task { @MainActor in
                if !sending.over { runner.cancel(key) }
                once.give(nil)
            }
        }
        timer.cancel()
        guard let res else { return .unknown }
        do { return try said(res, r).get() } catch { throw ControlError("\(label(r.title, r.host)): not delivered: \(error.message)", code: error.code) }
    }

    /// What `res` says of the message to `r`, by dch's codes alone. Only a refusal says that nothing was typed there; no answer,
    /// a lost link or a word not known is `unknown`, never `delivered`.
    static func said(_ res: DchActionResult, _ r: Remote) -> Result<ControlSessionsTalk.Said, ControlError> {
        guard let o = res.json.last(where: { $0.name == r.name && $0.isFinal }) else {
            let (state, words) = SessionTalkRun.unheard(res, .message, mac: AgentSidebar.shortHost(r.host))
            return state == .notSent ? .failure(ControlError(OutsideText.shown(words, max: 200))) : .success(.unknown)
        }
        if o.result == "ok" { return .success(.delivered) }
        guard o.result == "skipped" || o.failed, let why = AgentWindowDriver.sayFailure((o.result ?? "", o.reason)) else { return .success(.unknown) }
        // `why` is ours; a reason not known is in it cleaned and cut by sayFailure.
        let code: String? = switch o.reason {
        case "prompt": ControlRefusal.blocked
        case "not_foreground": ControlRefusal.notInFront
        default: nil
        }
        return .failure(ControlError(AgentWindowText.named(why, codex: r.agent == .codex), code: code))
    }

    // MARK: sessions.resume with a model or an effort (#3669)

    static let launchAlone = "model and effort go to another Mac with a resume only without a message: send it with sessions.say and host once it is up"
    static func launchTaken(_ title: String, _ host: String) -> String {
        "a session named \(shown(title)) runs on \(shown(host)): model and effort go there only while its name is free"
    }

    /// The end of such a resume: the name it runs under, or its row's words; `unknown` when none came in time.
    static func resumed(title: String, host: String, up: ControlSessionsTalk.Once<Resumed>) async throws -> ControlJSON {
        let sleep = ControlSessionsTalk.sleep, bound = ControlSessionsTalk.resumeBound
        let timer = Task { @MainActor in await sleep(bound); up.give(nil) }
        let r = await withCheckedContinuation { up.wait($0) }
        timer.cancel()
        guard let r else {
            return .object(["resumed": .string("unknown"), "note": .string("still resuming on \(shown(host)): sessions.list with host tells")])
        }
        guard let name = r.name else { throw ControlError("\(shown(title)) on \(shown(host)): \(OutsideText.shown(r.text, max: 200))") }
        return .string(OutsideText.shown(name, max: 256))
    }

    // MARK: sessions.resume with a message

    /// How a resume there ended: the name it runs under, nil when it does not; `text`, the row's words.
    struct Resumed: Sendable {
        var name: String?
        var text: String
    }

    @MainActor private final class Step { var name: String?, asked = false }

    /// The first message of a session that is being resumed on `host`: once `up` says it runs and its Mac lists it as waiting.
    /// All of it within ControlSessionsTalk.resumeBound. A message not asked for by then, or with the caller gone, never goes
    /// out later. Every error says what became of the resume and of the message.
    static func firstMessage(_ text: String, title: String, host: String, up: ControlSessionsTalk.Once<Resumed>,
                             _ changes: ControlChanges) async throws -> ControlJSON {
        let step = Step(), once = ControlSessionsTalk.Once<Result<ControlSessionsTalk.Said, ControlError>>()
        let mac = shown(host), what = shown(title)
        let work = Task { @MainActor in
            do {
                let r = await withCheckedContinuation { up.wait($0) }
                guard let name = r?.name else { throw ControlError(OutsideText.shown(r?.text ?? "", max: 200)) }
                step.name = name
                let row = try await ready(name, host)
                guard !Task.isCancelled else { throw DCHControl.cancelled }
                step.asked = true
                once.give(.success(try await deliver(row, text, changes)))
            } catch { once.give(.failure(error as? ControlError ?? DCHControl.cancelled)) }
        }
        let sleep = ControlSessionsTalk.sleep, bound = ControlSessionsTalk.resumeBound
        let timer = Task { @MainActor in await sleep(bound); once.give(nil) }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { once.wait($0) }
        } onCancel: {
            work.cancel()
            Task { @MainActor in once.give(nil) }
        }
        timer.cancel()
        if !step.asked { work.cancel() }
        func resumed(_ name: String, _ why: String, code: String? = nil) -> ControlError {
            ControlError("\(what): resumed as \(shown(name)) on \(mac), message not delivered: \(why)", code: code)
        }
        switch (outcome, step.name) {
        case (.success(let said)?, let name?):
            let n = ControlJSON.string(OutsideText.shown(name, max: 256))
            return said == .delivered ? .object(["name": n, "delivered": .bool(true)])
                : .object(["name": n, "delivered": .string("unknown"), "note": .string(resumeSilentNote)])
        case (.failure(let e)?, let name?): throw resumed(name, e.message, code: e.code)
        case (.failure(let e)?, nil): throw ControlError("\(what): not resumed on \(mac), message not sent: \(e.message)")
        case (nil, let name?) where step.asked:
            return .object(["name": .string(OutsideText.shown(name, max: 256)), "delivered": .string("unknown"), "note": .string(resumeSilentNote)])
        case (nil, let name?): throw resumed(name, "it was not ready for it in time. Send it with sessions.say and host")
        case (_, nil): throw ControlError("\(what): still resuming on \(mac), message not sent: send it with sessions.say and host once it is up")
        }
    }

    /// The session `name` of `host` once its Mac lists it with an agent that waits for a message or a person. Ends with its task.
    private static func ready(_ name: String, _ host: String) async throws -> Remote {
        let (found, cont) = AsyncStream.makeStream(of: Remote.self, bufferingPolicy: .bufferingOldest(1)), list = remotes()
        func look() {
            guard list.speaks, list.answers(host) == true, let r = list.remoteSessions.first(where: { $0.host == host && $0.name == name }),
                  !r.stale, r.agent != nil, r.state == .blocked || sayRefusal(r) == nil else { return }
            cont.yield(r)
            cont.finish()
        }
        let leave = list.follow { look() }
        defer { leave() }
        look()
        for await r in found { return r }
        throw DCHControl.cancelled
    }
}
