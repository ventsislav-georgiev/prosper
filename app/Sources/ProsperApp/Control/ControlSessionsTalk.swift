import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// #1839: talk to a running session over the control channel: sessions.say (the window composer's send),
/// sessions.interrupt (its Esc) and sessions.prompt (the question a blocked session waits on). Say and interrupt take
/// the window's own path: its list-state check, its row lock and not-in-front refusals, then the controller's
/// human-click path (humanAction) with the window's driver, whose screen read refuses over a prompt. Answering a
/// prompt stays human-only: nothing here sends a digit or a key to one. Work runs on demand only: no observer, no poll.
@MainActor
enum ControlSessionsTalk {
    /// The controller's human-click path (AgentIslandController.humanAction); false: the session is held, nothing ran.
    static var act: @MainActor (AgentSession, @escaping @Sendable (AgentPromptIO) -> AgentWindowOutcome,
                                @escaping @MainActor @Sendable (AgentWindowOutcome) -> Void) -> Bool = { s, run, done in
        AgentIslandController.shared.humanAction(s, prompt: nil, run: run, done: done)
    }
    /// One screen read off main (dch --read through the island's IO), its text handed back on main.
    static var read: @MainActor (AgentSessionKey, @escaping @MainActor @Sendable (String) -> Void) -> Void = { key, done in
        let io = AgentIslandController.shared.io
        DispatchQueue.global(qos: .userInitiated).async {
            let text = io.read(key)
            DispatchQueue.main.async { MainActor.assumeIsolated { done(text) } }
        }
    }

    /// #1994: the live sessions' own dch records (the controller's seam, none under XCTest), read off main in the say's job;
    /// #1996: only for a row whose list gave no `agent` (AgentIsland.runsCodex).
    static var liveRecords: @MainActor () -> @Sendable ([AgentSession]) -> [DchHistoryRecord] = {
        AgentIslandController.shared.readLiveRecords
    }

    /// A message's cap: the island composer's (AgentIsland.messageCap, UTF-8 bytes).
    static let maxBytes = AgentIsland.messageCap
    /// A prompt line in a reply: at most this many characters (OutsideText.shown).
    static let maxLine = 2000

    /// sessions.prompt's screen reads: the read for a session while its activity is unchanged; `reading` while one runs.
    private(set) static var screens: [AgentSessionKey: (activity: TimeInterval, text: String)] = [:]
    private(set) static var reading: Set<AgentSessionKey> = []

    // MARK: - sessions.say

    /// An agent string with a control or unseen scalar (OutsideText.isUnseen) other than `allowing`.
    /// #2738: DCHControlSessions.hasUnseen's (both ports check text the same way).
    static func hasUnseen(_ raw: String, allowing: Set<Unicode.Scalar> = []) -> Bool {
        DCHControlSessions.hasUnseen(raw, allowing: allowing)
    }

    /// Text from an agent is outside text: refused whole over the cap, with a control or hidden character other than LF
    /// and tab, or starting with / or !; else trimmed. `key` names the argument (say's text; sessions.new's prompt;
    /// sessions.resume's message). #2738: DCHControlSessions.text's (its cap is AgentIsland.messageCap's value).
    static func text(_ args: [String: ControlJSON], key: String = "text") throws -> String {
        try DCHControlSessions.text(args, key: key)
    }

    /// The window's refusals before an action (AgentWindowModel.act): the row's running text, Claude not in front.
    static func refusal(_ s: AgentSession, in st: AgentIslandStore) -> String? {
        if let lock = AgentWindowControls.lock(st.actions[s.key]) { return AgentWindowControls.lockPlaceholder(lock) }
        return s.claudeForeground == false ? AgentWindowText.notForeground : nil
    }

    /// #2785: `refusal` as the error a command throws: its text, with the row lock's code or not_in_front.
    static func refusalError(_ s: AgentSession, in st: AgentIslandStore) -> ControlError? {
        guard let why = refusal(s, in: st) else { return nil }
        return ControlError(why, code: why == AgentWindowText.notForeground ? ControlRefusal.notInFront : ControlRefusal.code(for: why))
    }

    /// #1875: how long say waits for the driver's outcome (dch --say's composer gate presses Enter more than once,
    /// then the driver's confirm reads, about 6 s). One-shot wait, no poll; rows shorten it through `sleep`.
    static var bound = 20.0
    static var sleep: @Sendable (Double) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    static let unknownNote = "no outcome within the wait: the message may still be on its way; sessions.wait or sessions.screen tells"

    /// The composer's send: only while the list says idle or done (a blocked session's prompt is never typed into).
    /// #1875: waits (at most `bound`) for the driver: {"delivered": true}; a failure (a draft in the composer, a prompt,
    /// nothing confirmed) throws its reason; no outcome in time is {"delivered": "unknown"}. The UI notice stays.
    static func say(_ args: [String: ControlJSON], changes: ControlChanges) async throws -> ControlChange {
        let st = try ControlSessions.store(), s = try ControlSessions.session(try ControlSessions.required(args, "name"), in: st)
        let message = try text(args)
        let result: ControlJSON
        switch try await deliver(s, in: st, message: message, changes: changes) {
        case .delivered: result = .object(["delivered": .bool(true)])
        case .unknown: result = .object(["delivered": .string("unknown"), "note": .string(unknownNote)])
        }
        return ControlChange(summary: "\(s.title): \(message)", result: result, verb: "sent", object: "Message to \(s.title)", target: s.title, body: message)
    }

    /// #2782: what a say came to when it did not throw: `delivered` is the ctl reply's {"delivered": true}, `unknown` its
    /// {"delivered": "unknown"} (no outcome within `bound`). A failure is the thrown ControlError, as the ctl path's.
    enum Said: Equatable, Sendable { case delivered, unknown }

    /// #2782 (#2774 3.2): sessions.say's body for an in-process caller (the emergency channel's delivery), with no ctl
    /// args: `message` gets the ctl text checks (`text`: cap, control or hidden characters, a leading / or !, blank),
    /// then the same state check, `refusal`, `start`/`act` (humanAction) and `Once` + `bound` wait as the ctl say.
    static func say(session s: AgentSession, message raw: String, changes: ControlChanges = .shared) async throws -> Said {
        let st = try ControlSessions.store()
        let message = try text(["text": .string(raw)])
        return try await deliver(s, in: st, message: message, changes: changes)
    }

    /// The shared body: only while the list says idle or done; then the driver's send through `start`, waited on.
    private static func deliver(_ s: AgentSession, in st: AgentIslandStore, message: String,
                                changes: ControlChanges) async throws -> Said {
        if let e = ControlRefusal.restarting(s) { throw e }   // #2802
        guard s.state == .idle || s.state == .done else {
            throw ControlError(AgentWindowText.named(s.state == .blocked ? AgentWindowText.blocked : AgentWindowText.working,
                                                     codex: AgentIsland.runsCodex(s, records: [])),
                               code: ControlRefusal.code(state: s.state))
        }
        let key = s.key, once = Once<AgentWindowOutcome>(), read = liveRecords()
        try start(s, in: st, changes: changes, what: "message", run: {
            AgentWindowDriver(key: key, io: $0).send(message, codex: AgentIsland.runsCodex(s, records: read([s])))
        },
                  then: { once.give($0) })
        let sleep = Self.sleep, bound = Self.bound
        let timer = Task { @MainActor in await sleep(bound); once.give(nil) }
        let outcome = await withCheckedContinuation { once.wait($0) }
        timer.cancel()
        switch outcome {
        case .failed(let why)?: throw ControlError("\(s.title): not delivered: \(OutsideText.shown(why, max: 200))")
        case nil: return .unknown
        case .done?, .answered(_)?: return .delivered
        }
    }

    // MARK: - Prompt dismissal (#2782, the emergency channel only; no ctl command)

    /// #2809: Claude's startup question by dch's word (`prompt`), as the receipt's detail; nil: none named. Esc answers them
    /// (on the folder trust one it ends the session), so they are the person's. Our words, never dch's text.
    static func startupQuestion(_ s: AgentSession) -> String? {
        switch s.prompt {
        case .trust: return "Claude asks \"\(AgentIsland.trustText)\" and waits for your answer on the Mac."
        case .modelSwitch: return "Claude asks \"\(AgentIsland.modelSwitchText)\" and waits for your answer on the Mac."
        case .resumeSummary: return "Claude asks \"\(AgentIsland.resumeSummaryText)\" and waits for your answer on the Mac."
        case .unknown: return menuQuestion
        case nil: return nil
        }
    }

    /// #2810: the receipt's detail for a menu the driver leaves to the person (`Dismiss.confirmMenu`).
    static let menuQuestion = "Claude shows a menu that waits for your answer on the Mac."

    /// #2774 3.3: the channel's one key onto a prompt, through the human-click path (`act`, humanAction) as say: the
    /// window's `refusal` first (a row lock, Claude not in front), a held session is `busy`; then the driver's
    /// dismissPrompt, waited on for at most `bound`. No outcome in time is `unconfirmed` (the Esc may have gone out).
    /// #2809: a startup question on the newest list (the caller's `s` may be older) is refused last, right before the driver
    /// runs: the one way to the driver's dismissal, so no caller can send Esc onto one the list names.
    static func dismissPrompt(session s: AgentSession, expect: AgentPrompt) async throws -> AgentWindowDriver.Dismiss {
        let st = try ControlSessions.store()
        if let e = refusalError(s, in: st) { throw e }
        let key = s.key, once = Once<AgentWindowOutcome>()
        if let asks = startupQuestion(st.sessions.first { $0.key == key } ?? s) { throw ControlError(asks, code: ControlRefusal.blocked) }
        let ok = act(s, { AgentWindowDriver(key: key, io: $0).dismissPrompt(expect: expect).outcome }) { once.give($0) }
        guard ok else { throw ControlError(AgentWindowText.busy, code: ControlRefusal.busy) }
        let sleep = Self.sleep, bound = Self.bound
        let timer = Task { @MainActor in await sleep(bound); once.give(nil) }
        let outcome = await withCheckedContinuation { once.wait($0) }
        timer.cancel()
        return outcome.map(AgentWindowDriver.Dismiss.init(outcome:)) ?? .unconfirmed
    }

    // MARK: - sessions.resume with a message

    /// #1877: how long sessions.resume waits for its message: the revive, Claude's start and the first message's rounds
    /// (AgentIslandController.firstWait, 90 s) do not fit under ControlCLI.replyTimeout (70 s), so 60 s (kits.install's
    /// deadline): a later outcome is {"delivered": "unknown"} while sayFirst keeps trying. One-shot wait through `sleep`.
    static var resumeBound = 60.0
    static let resumeUnknownNote = "resumed; no outcome for the message within the wait: Prosper keeps trying to type it until "
        + "\(Int(AgentIslandController.firstWait)) s after the resume; sessions.wait or sessions.screen tells"

    /// sessions.resume (ControlSessions.resume): the change is recorded once the resume runs, whatever the message does.
    /// Without a message the reply is the name, at once (#3669: with a model or an effort for another Mac, how it ended). With one it waits (at most `resumeBound`) for sayFirst:
    /// {"name", "delivered": true}; a failure throws naming the resume and why; no outcome in time is "unknown".
    static func resume(_ args: [String: ControlJSON], changes: ControlChanges, sender: String? = nil) async throws -> ControlJSON {
        let once = Once<String?>(), up = Once<ControlFar.Resumed>()
        let c = try ControlSessions.resume(args, far: { up.give($0) }) { once.give(.some($0)) }
        changes.record(command: "sessions.resume", change: c, sender: sender)
        guard ControlSessions.string(args, "message") != nil else {
            guard let host = c.host, !host.isEmpty, args["model"] != nil || args["effort"] != nil else { return c.result }
            return try await ControlFar.resumed(title: c.target ?? "", host: host, up: up)   // #3669
        }
        if let host = c.host, !host.isEmpty {   // #3354
            return try await ControlFar.firstMessage(try ControlFar.message(args, key: "message"), title: c.target ?? c.object ?? "", host: host, up: up, changes)
        }
        let sleep = Self.sleep, bound = Self.resumeBound
        let timer = Task { @MainActor in await sleep(bound); once.give(nil) }
        let outcome = await withCheckedContinuation { once.wait($0) }
        timer.cancel()
        switch outcome {
        case .some(.some(let failure)): throw ControlError(failure)
        case .some(nil): return .object(["name": c.result, "delivered": .bool(true)])
        case nil: return .object(["name": c.result, "delivered": .string("unknown"), "note": .string(resumeUnknownNote)])
        }
    }

    /// The first of the outcome and the bound (nil), handed to the one waiter whichever comes first.
    @MainActor final class Once<T: Sendable> {
        private var given = false, value: T?, waiter: CheckedContinuation<T?, Never>?
        func give(_ r: T?) {
            guard !given else { return }
            given = true; value = r
            waiter?.resume(returning: r); waiter = nil
        }
        func wait(_ c: CheckedContinuation<T?, Never>) {
            if given { c.resume(returning: value) } else { waiter = c }
        }
    }

    // MARK: - sessions.interrupt

    /// The window's Esc: only while the list says working; the driver presses it only with no prompt on screen.
    static func interrupt(_ args: [String: ControlJSON], changes: ControlChanges) throws -> ControlChange {
        let st = try ControlSessions.store(), s = try ControlSessions.session(try ControlSessions.required(args, "name"), in: st)
        guard s.state == .working else { throw ControlError(AgentWindowText.named(AgentWindowText.notWorking, codex: AgentIsland.runsCodex(s, records: []))) }
        let key = s.key, codex = AgentIsland.runsCodex(s, records: [])
        try start(s, in: st, changes: changes, what: "interrupt") { AgentWindowDriver(key: key, io: $0).interrupt(codex: codex) }
        return ControlChange(summary: s.title, result: .string(s.name), verb: "interrupted", object: s.title)
    }

    private static func start(_ s: AgentSession, in st: AgentIslandStore, changes: ControlChanges, what: String,
                              run: @escaping @Sendable (AgentPromptIO) -> AgentWindowOutcome,
                              then: @escaping @MainActor @Sendable (AgentWindowOutcome) -> Void = { _ in }) throws {
        if let e = refusalError(s, in: st) { throw e }
        let title = s.title, name = s.name   // A click on the failure's notice opens that session
        let ok = act(s, run) { r in
            if case .failed(let why) = r { changes.presentFailure(command: "sessions.say", title: "\(what.prefix(1).uppercased() + what.dropFirst()) to \(OutsideText.shown(title, max: 60)) failed", why: why, session: name) }
            then(r)
        }
        guard ok else { throw ControlError(AgentWindowText.busy, code: ControlRefusal.busy) }
    }

    // MARK: - sessions.prompt

    /// {name, state, waiting, reading, question, context, options, lines}. Not blocked: waiting false. Blocked: the
    /// island's card when it has one, else a screen read for this session's current activity; with none yet one read
    /// starts off main and the reply says reading (ask again). Every screen string is outside text (OutsideText.shown).
    static func prompt(_ args: [String: ControlJSON]) throws -> ControlJSON {
        let st = try ControlSessions.store(), s = try ControlSessions.session(try ControlSessions.required(args, "name"), in: st)
        let live = Set(st.sessions.map(\.key))
        screens = screens.filter { live.contains($0.key) }
        var out: [String: ControlJSON] = ["name": .string(s.name), "state": .string(s.state.label), "waiting": .bool(false),
                                          "reading": .bool(false)]
        guard s.state == .blocked else { screens[s.key] = nil; return .object(out) }
        out["waiting"] = .bool(true)
        switch st.cards[s.key] {
        case .prompt(let p)?: return .object(out.merging(describe(p)) { $1 })
        case .context(let lines)?: return .object(out.merging(["lines": shown(lines)]) { $1 })
        case .changed?, nil: break
        }
        if let cached = screens[s.key], cached.activity == s.activity {
            if let p = AgentPrompt.screen(cached.text)?.prompt { return .object(out.merging(describe(p)) { $1 }) }
            return .object(out.merging(["lines": shown(AgentPrompt.tail(cached.text))]) { $1 })
        }
        out["reading"] = .bool(true)
        let key = s.key, activity = s.activity
        if reading.insert(key).inserted {
            read(key) { text in
                reading.remove(key)
                // An empty read (dch timed out) tells nothing: the next call reads again.
                if !text.isEmpty { screens[key] = (activity, text) }
            }
        }
        return .object(out)
    }

    static func describe(_ p: AgentPrompt) -> [String: ControlJSON] {
        ["question": .string(OutsideText.shown(p.question, max: maxLine)), "context": shown(p.context),
         "options": .array(p.options.map { o in
             .object(["digit": .number(Double(o.digit)), "label": .string(OutsideText.shown(o.label, max: maxLine)),
                      "detail": shown(o.detail)])
         }),
         "hidden": .bool(p.hasHiddenCharacters)]
    }

    static func shown(_ lines: [String]) -> ControlJSON { .array(lines.map { .string(OutsideText.shown($0, max: maxLine)) }) }
}

// #2738: sessions.say, sessions.interrupt and sessions.prompt are DCHControlSessions' (ProsperEngine), registered by
// DCHControl.register and served through AppDCHControlPort (say, interrupt, prompt above).

/// #2785: the machine-readable cause a refused sessions.model, sessions.effort, sessions.say or sessions.interrupt
/// carries next to its unchanged text (ControlError.code, the reply's `code`), so a script that acts on many sessions
/// can tell "retry shortly" from "will not work". Defined once here; the describe summaries of sessions.model and sessions.effort name them.
enum ControlRefusal {
    /// The row shows a relaunch's running text (Restarting, Queued, Relaunching, Resuming, Starting), or dch says its Claude or
    /// Codex is relaunching, whoever started it (#2802, `restarting`): retry once it is up (#2812: queued behind other
    /// restarts, that can take many minutes).
    static let relaunching = "relaunching"
    /// Any other running text on the row (Preparing, Pausing, Exiting, Stopping, Ending, Sending...), or the window's one
    /// in-flight action (AgentWindowText.busy): retry in a moment.
    static let busy = "busy"
    /// The session is mid-turn.
    static let working = "working"
    /// A question waits for the person.
    static let blocked = "blocked"
    /// Claude is not in front, and no relaunch shows on the row.
    static let notInFront = "not_in_front"

    /// The running texts of a relaunch: the session's Claude is on its way back up, or waits its turn for it (Queued).
    static let relaunchTexts: Set<String> = [AgentIsland.restartingText, "Queued\u{2026}", AgentIsland.queuedSuspendedText, "Relaunching\u{2026}", AgentIsland.resumingText,
                                             "Starting\u{2026}"]

    /// A row lock's code (`lock` is one of AgentIsland.runningTexts, AgentWindowControls.lock's answer).
    static func code(lock: String) -> String { relaunchTexts.contains(lock) ? relaunching : busy }

    /// The code of a refusal text the window gave: busy for AgentWindowText.busy, a lock's code for its
    /// lockPlaceholder; nil for every other text.
    static func code(for text: String) -> String? {
        if text == AgentWindowText.busy { return busy }
        return AgentIsland.runningTexts.first { AgentWindowControls.lockPlaceholder($0) == text }.map { code(lock: $0) }
    }

    /// #2802: a session dch lists as relaunching and working, refused as its own Restarting lock refuses; nil: not one.
    static func restarting(_ s: AgentSession) -> ControlError? {
        s.restarting ? ControlError(AgentWindowControls.lockPlaceholder(AgentIsland.restartingText), code: relaunching) : nil
    }

    /// The code of a list state that refuses an action: blocked for a waiting question, else working.
    static func code(state: AgentState) -> String { state == .blocked ? blocked : working }
}
