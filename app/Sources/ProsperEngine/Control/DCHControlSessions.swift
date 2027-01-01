import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngineKernel

// #2738 (docs/prosper-as-library.md section 3 step 13, the ctl plan's phase 4): DCH's session lifecycle and talk
// commands, defined once here and served by the two ports (DCHControl.swift): sessions.new, stop, restart, history,
// say, interrupt and prompt; #2758 (phase 4b): rename, model, effort, history.pin and history.unpin. Prosper's port
// (AppDCHControlPort) runs each through the app's own path one for one (the New session form, the confirm strip's gate,
// the island's humanAction and io, the window's Rename and Model/Effort menus, the History row's pin), so Prosper's
// replies do not change; the engine's port runs them over the started engine's SessionActions. What the engine cannot
// do yet it refuses by name ("not in the engine yet"), as phase 3 did for xray.ref. Everything here is `package` until phase 6 (#2740) opens it.

package enum DCHControlSessions {
    /// Every name `register` owns (EngineControlSessionsTests and the PA:Control source guard read it).
    package static let names = ["sessions.new", "sessions.stop", "sessions.restart", "sessions.history",
                                "sessions.say", "sessions.interrupt", "sessions.prompt",
                                "sessions.rename", "sessions.model", "sessions.effort", "history.pin", "history.unpin"]   // #2758
    /// What sessions.new runs (was ControlSessions.agents, which forwards here).
    package static let agents = ["claude", "codex", "shell"]
    /// #2758: sessions.model's and sessions.effort's enums (were AgentModelEffort.aliases and levelOrder, which forward
    /// here: the ONE list the switch menus and the sent text come from; see there for its source).
    package static let modelAliases = ["default", "opus", "sonnet", "haiku", "opusplan"]
    package static let effortLevels = DchModelLimits.effortLevels   // #2799: the list is ProsperDCH's
    /// #2758: the engine's cap on a new title in UTF-8 bytes: the window's Rename field's (AgentIsland.renameMaxBytes,
    /// the same value; a row pins it). The engine refuses a longer title whole; Prosper's port cuts it, as the field does.
    package static let renameMaxBytes = 599

    /// #2786: sessions.restart's and sessions.resume's optional model and effort (sessions.resume is registered by the app).
    package static let launchModel = ControlArg(type: "string", summary: "the model Claude relaunches on, an alias or a full id (opus, claude-opus-5-6); when absent the conversation keeps its model")
    package static let launchEffort = ControlArg(type: "string", allowed: effortLevels, summary: "the effort Claude relaunches at; when absent the effort it last ran at stays")
    package static let launchNote = launchWords + " They need dch 1.296.0 or later and a Claude Code session on this Mac; otherwise the call is refused and nothing runs."
    /// #3669: sessions.resume's: another Mac's record takes them too.
    package static let launchResumeNote = launchWords + " They need dch 1.296.0 or later and a Claude Code record; otherwise the call is refused and nothing runs. A record of another Mac takes them without a message, while no session there has its name and with dch 1.320.0 or later here and there; the call then waits (up to 60 s) for how the resume ended: the name, an error, or {resumed: \"unknown\", note}."
    private static let launchWords = "The optional model and effort go to the relaunched Claude Code as launch flags: nothing is typed into it and no settings file changes. They stay part of the session's command: a later plain restart uses them again."

    /// The commands, each once, through `port`. Names, summaries, args and `mutates` moved as text from
    /// ControlRegistry.registerSessions and registerSessionsTalk (PA:Control; Fixtures/ctl-describe.json pins them).
    package static func register(_ r: inout ControlRegistry, port: any DCHControlPort) {
        let name = ControlArg(type: "string", required: true, summary: "the session's dch name or shown title")
        // #2738 r2: new and stop are awaited too (the engine's port runs its dch call off main); `awaited` records the
        // change once with the sender, as ControlCommand.change does, and the log keeps sessions.new's undo.
        r.register(awaited(name: "sessions.new", summary: "Start a new agent session from Agent Sessions' New session form. With host, the prompt and its images go to that Mac once the session runs there; the answer does not wait for them, and that session's row in Agent Sessions says when they did not arrive. That Mac can still refuse the start after the answer: sessions.list with host tells whether the session is there.", args: [
            "agent": ControlArg(type: "string", required: true, allowed: DCHControlSessions.agents, summary: "what runs in it"),
            "name": ControlArg(type: "string", summary: "its name; a free one from the folder when absent"),
            "cwd": ControlArg(type: "string", summary: "its folder; the form's default when absent"),
            "prompt": ControlArg(type: "string", summary: "the first message (claude or codex)"),
            "host": ControlArg(type: "string", summary: "another Mac from remote.list (canStart) to start it on; this Mac when absent"),
            "images": ControlArg(type: "array", summary: "image file paths (absolute) added to the prompt, as a paste adds them (claude, with a prompt)"),
            "model": ControlArg(type: "string", summary: "with host: the model its claude starts on, an alias or a full id; that Mac's default when absent"),
            "effort": ControlArg(type: "string", allowed: effortLevels, summary: "with host: the effort its claude starts at"),
        ]) { reg, a in try await port.new(a, reg) })
        // #3341: these two and rename take a host.
        r.register(hosted(awaited(name: "sessions.stop", summary: "Stop a session (its agent is paused, the session ends; no undo). With host, the answer comes when the stop has started: sessions.list with host tells when it is gone.",
                                  args: ["name": name]) { _, a in try await port.stop(a) }) { reg, a in try await port.farChange("sessions.stop", a, reg) })
        r.register(hosted(.change(name: "sessions.restart", summary: "Restart a session's agent on the same conversation (no undo). With host, only when it is older than the version installed there. \(launchNote)",
                                  args: ["name": name, "model": launchModel, "effort": launchEffort]) { _, a in try port.restart(a) }) { reg, a in
            try await port.farChange("sessions.restart", a, reg)
        })
        // #1833: the History rows (sessions.resume, their Resume, stays the app's).
        r.register(ControlCommand(name: "sessions.history",
                                  summary: "List History records: id, name, cwd, ended, status, age, pinned, host, codex thread, and whether Resume runs.",
                                  args: [:], mutates: false) { _, _ in try port.history() })
        // #1875: awaited (reply(to:) calls runAsync); the record is made here once delivered or unknown, with the sender.
        // #3354: with host ControlFar.say.
        r.register(hosted(ControlCommand(name: "sessions.say", summary: "Send a message to an idle session, as its composer does, and wait (up to 20 s) for the outcome: {delivered: true}, an error naming why it was not sent (a draft already in the composer, a prompt, nothing confirmed), or {delivered: \"unknown\", note} when no outcome came in time (no undo). A refusal can carry code: working, blocked (a question waits for the person), relaunching, busy or not_in_front. With host, what that Mac does not tell of the session is a refusal too, and a text over 60 KB needs dch 1.320.0 or later here and there.", args: [
            "name": name,
            "text": ControlArg(type: "string", required: true, summary: "the message; line breaks and tabs allowed, no other control characters"),
        ], mutates: true, run: { _, _ in throw ControlError("sessions.say waits for its outcome: send it through the control channel") },
           runAsync: { reg, a in
            let c = try await port.say(a, reg)
            reg.changeLog?.record(command: "sessions.say", change: c, sender: reg.sender)
            return c.result
        })) { reg, a in try await port.farChange("sessions.say", a, reg) })
        r.register(.change(name: "sessions.interrupt", summary: "Press Esc in a working session, as its Interrupt does (no undo).",
                           args: ["name": name]) { reg, a in try port.interrupt(a, reg) })
        r.register(ControlCommand(name: "sessions.prompt",
                                  summary: "The question a blocked session waits on: question, context, options. Read only: answering stays with the person.",
                                  args: ["name": name], mutates: false) { _, a in try port.prompt(a) })
        registerEdits(&r, port: port, name: name)
    }

    /// #2758: was ControlRegistry.registerSessionsEdit (sessions.rename, model, effort; PA:Control/ControlSessionsEdit.swift)
    /// and registerSessionGroups' history rows (PA:Control/ControlSessionGroups.swift), text unchanged. Rename is awaited
    /// (the engine's port runs `dch -m` off main); `awaited` records it once with the sender and keeps its undo.
    package static func registerEdits(_ r: inout ControlRegistry, port: any DCHControlPort, name: ControlArg) {
        r.register(hosted(awaited(name: "sessions.rename", summary: "Rename a session (its shown title; undo puts the old title back).", args: [
            "name": name, "to": ControlArg(type: "string", required: true, summary: "the new title"),
        ]) { _, a in try await port.rename(a) }) { reg, a in try await port.farChange("sessions.rename", a, reg) })
        r.register(.change(name: "sessions.model", summary: "Switch a Claude session's model (only while idle or done; undo switches back). A refusal carries code: relaunching (its agent is restarting, resuming or queued for a restart, which can take many minutes: retry once it is up), busy (retry in a moment), working (retry when the turn ends), blocked (a question waits for the person) or not_in_front (Claude is suspended or not running there).", args: [
            "name": name, "model": ControlArg(type: "string", required: true, allowed: DCHControlSessions.modelAliases),
        ]) { _, a in try port.switchSession(a, model: true) })
        r.register(.change(name: "sessions.effort", summary: "Switch a Claude session's effort (only while idle or done; undo switches back). A refusal carries code: relaunching (its agent is restarting, resuming or queued for a restart, which can take many minutes: retry once it is up), busy (retry in a moment), working (retry when the turn ends), blocked (a question waits for the person) or not_in_front (Claude is suspended or not running there).", args: [
            "name": name, "effort": ControlArg(type: "string", required: true, allowed: DCHControlSessions.effortLevels),
        ]) { _, a in try port.switchSession(a, model: false) })
        let id = ControlArg(type: "string", required: true, summary: "the History record's id (sessions.history)")
        r.register(.change(name: "history.pin", summary: "Pin a History record: dch's prune and Clear unpinned keep it.", args: ["id": id]) { _, a in
            try port.pin(a, pinned: true)
        })
        r.register(.change(name: "history.unpin", summary: "Unpin a History record.", args: ["id": id]) { _, a in
            try port.pin(a, pinned: false)
        })
    }

    /// A state-changing command reply(to:) awaits (runAsync): `apply`'s change is handed to the registry's change log
    /// once, with the sender, after it ran (as ControlCommand.change does for a synchronous one; the log keeps its
    /// undo). The synchronous `run` is never called by the control channel; called directly it refuses.
    package static func awaited(name: String, summary: String, args: [String: ControlArg],
                                apply: @escaping @MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlChange) -> ControlCommand {
        ControlCommand(name: name, summary: summary, args: args, mutates: true,
                       run: { _, _ in throw ControlError("\(name) waits for dch: send it through the control channel") },
                       runAsync: { reg, a in
            let c = try await apply(reg, a)
            reg.changeLog?.record(command: name, change: c, sender: reg.sender)
            return c.result
        })
    }

    /// #3341: `c` with an argument "host": without it `c` as it is, with it `far` and nothing of this Mac, recorded once.
    package static func hosted(_ c: ControlCommand, far: @escaping @MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlChange) -> ControlCommand {
        ControlCommand(name: c.name, summary: c.summary, args: c.args.merging(["host": DCHControl.host]) { own, _ in own }, mutates: c.mutates, run: { reg, a in
            guard a["host"] == nil else { throw ControlError("\(c.name) with host waits for dch: send it through the control channel") }
            return try c.run(reg, a)
        }, runAsync: { reg, a in
            guard a["host"] != nil else {
                if let here = c.runAsync { return try await here(reg, a) }
                return try c.run(reg, a)
            }
            let change = try await far(reg, a)
            reg.changeLog?.record(command: c.name, change: change, sender: reg.sender)
            return change.result
        })
    }

    // MARK: - A message's text (both ports; was ControlSessionsTalk.text, which forwards here)

    /// A message's cap in UTF-8 bytes: the island composer's (the app's messageCap, the same value; a row pins it).
    package static let messageCap = 256 * 1024

    /// An agent string with a control or unseen scalar (OutsideText.isUnseen) other than `allowing`.
    package static func hasUnseen(_ raw: String, allowing: Set<Unicode.Scalar> = []) -> Bool {
        raw.unicodeScalars.contains { !allowing.contains($0) && OutsideText.isUnseen($0) }
    }

    /// Text from an agent is outside text: over the cap, or with a control character other than LF and tab (CR, ESC,
    /// DEL, C1) or another unseen scalar, or starting with / or !, it is refused whole, never cleaned and sent; then it
    /// is trimmed (what the window driver's `message` leaves of a text with no control but LF and tab). `key` names the
    /// argument (say's text; sessions.new's prompt; sessions.resume's message).
    package static func text(_ args: [String: ControlJSON], key: String = "text") throws -> String {
        guard case .string(let raw)? = args[key] else { throw ControlError("argument '\(key)' is empty") }
        guard raw.utf8.count <= messageCap else { throw ControlError("\(key) is longer than \(messageCap) bytes") }
        if hasUnseen(raw, allowing: ["\n", "\t"]) {
            throw ControlError("\(key) has a control or hidden character: only line breaks (LF) and tabs are allowed")
        }
        // A leading / or ! would run a slash command or shell mode in the target: those stay with the person.
        if let first = raw.unicodeScalars.first(where: { !$0.properties.isWhitespace }), first == "/" || first == "!" {
            throw ControlError("a message cannot start with / or !: slash commands and shell mode stay with the person")
        }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw ControlError("argument '\(key)' is empty") }
        return t
    }

    // MARK: - The engine's answers

    package static let unknownNote = "dch gave no outcome: the message may still be on its way; sessions.wait or sessions.screen tells"

    /// `dch --say NAME --json` output (`out`; nil: dch did not answer) read as the window reads it (its last JSON line
    /// with a `result`): ok is {"delivered": true}; another result throws naming dch's reason; no such line (or no
    /// answer) is {"delivered": "unknown", note}.
    package static func sayAnswer(_ out: Data?, title: String) throws -> ControlJSON {
        let unknown: ControlJSON = .object(["delivered": .string("unknown"), "note": .string(unknownNote)])
        guard let out else { return unknown }
        for line in String(decoding: out, as: UTF8.self).split(whereSeparator: \.isNewline).reversed() {
            guard let o = JSONDepth.object(Data(line.utf8)) as? [String: Any],
                  let result = o["result"] as? String else { continue }
            guard result != "ok" else { return .object(["delivered": .bool(true)]) }
            let why = (o["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? result
            throw ControlError("\(title): not delivered: dch didn't send it (\(OutsideText.shown(why, max: 200)))")
        }
        return unknown
    }

    /// The refusal of a command the engine cannot run yet: what it needs is still Prosper's.
    package static func notInEngine(_ command: String, _ why: String) -> ControlError {
        ControlError("\(command) is not in the engine yet: \(why)")
    }

    /// sessions.new's harness for `agent` (claude, codex, or the user's login shell for "shell").
    package static func harness(_ agent: String, shell: String?) -> [String] {
        agent == "shell" ? [shell.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"] : [agent]
    }
}

/// #2738: the engine port's session commands, over the started engine's SessionActions (EngineControlState.actions).
/// Before start() and after stop() each answers "dch is not started". Each command checks its arguments and the feed
/// on main; a dch run (new's `--spawn`, stop's `-k`, say's `--say`, rename's `-m`) then goes to a detached task that
/// the command awaits (the registry's runAsync), so main is free while dch runs and the reply comes once dch answered
/// or its SessionActions bound ran out. sessions.new's undo (`-k`) and rename's (`-m`) run in a detached task too.
extension EngineDCHControlPort {
    @MainActor private func live() throws -> [AgentSession] {
        guard let feed = state.feed else { throw DCHControl.notStarted(.dch) }
        return feed.sessions
    }

    /// The session `args` names (name or shown title), from the started feed.
    @MainActor private func target(_ args: [String: ControlJSON]) throws -> AgentSession {
        let all = try live()
        guard let name = DCHControl.string(args, "name") else { throw ControlError("argument 'name' is empty") }
        return try DCHControl.session(name, in: all)
    }

    @MainActor private func actions() throws -> SessionActions {
        guard let a = state.actions else { throw DCHControl.notStarted(.dch) }
        return a
    }

    /// `dch --spawn NAME -- HARNESS` in `cwd` (the user's home when absent) through SessionActions.start. The New
    /// session form (its free name, prompt, images, another Mac) is Prosper's: a prompt, images or host is refused, and
    /// so is a missing name, and a cwd that is not an absolute path to an existing folder. The spawn runs off main (a detached task, awaited). Undo stops it (`dch -k`, off main).
    @MainActor package func new(_ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange {
        let all = try live()
        guard DCHControl.string(args, "prompt") == nil, args["images"] == nil, DCHControl.string(args, "host") == nil else {
            throw DCHControlSessions.notInEngine("sessions.new with a prompt, images or a host", "the New session form is Prosper's")
        }
        guard args["model"] == nil, args["effort"] == nil else {
            throw DCHControlSessions.notInEngine("sessions.new with a model or an effort", "they go with a host")
        }
        guard let name = DCHControl.string(args, "name") else {
            throw DCHControlSessions.notInEngine("sessions.new without a name", "picking a free name is Prosper's form's")
        }
        if let why = SessionActions.nameRefusal(name) { throw ControlError(why) }   // #3304
        guard !all.contains(where: { $0.name == name }) else { throw ControlError("a live session is named \(name) already") }
        let acts = try actions()
        let agent = DCHControl.string(args, "agent") ?? "claude"
        let cwd = DCHControl.string(args, "cwd") ?? NSHomeDirectory()
        // QA q1865 n1: a relative cwd would resolve against the engine process's folder; checked before any dch run.
        var isFolder: ObjCBool = false
        guard cwd.hasPrefix("/"), FileManager.default.fileExists(atPath: cwd, isDirectory: &isFolder), isFolder.boolValue else {
            throw ControlError("cwd \(OutsideText.shown(cwd, max: 200)) is not an existing folder given by its full path")
        }
        let harness = DCHControlSessions.harness(agent, shell: ProcessInfo.processInfo.environment["SHELL"])
        let started = await Task.detached(priority: .userInitiated) { acts.start(name: name, cwd: cwd, harness: harness) }.value
        guard started else { throw ControlError("dch did not start \(name)") }
        let row = SessionRow(AgentSession(key: AgentSessionKey(dir: acts.dir, name: name), alias: "", activity: 0, state: .idle, agents: 0))
        return ControlChange(summary: name, result: .string(name), verb: "started", object: name, undo: {
            let refused = ControlChange.undoRefused
            Task.detached(priority: .userInitiated) { if acts.stop(session: row) != true { await refused() } }
        }, target: name)
    }

    /// `dch -k NAME` through SessionActions.stop: true is stopped; false (no such session) and nil (dch did not
    /// answer) are refused. The `-k` runs off main (a detached task, awaited).
    @MainActor package func stop(_ args: [String: ControlJSON]) async throws -> ControlChange {
        let s = try target(args)
        let acts = try actions(), row = SessionRow(s)
        let stopped = await Task.detached(priority: .userInitiated) { acts.stop(session: row) }.value
        switch stopped {
        case true?: return ControlChange(summary: s.title, result: .string(s.name), verb: "stopped", object: s.title)
        case false?: throw ControlError("\(s.title) was not stopped: dch has no such session")
        case nil: throw ControlError("\(s.title) was not stopped: dch did not answer")
        }
    }

    /// A restart keeps the agent's conversation (the island's resume), which is Prosper's.
    @MainActor package func restart(_ args: [String: ControlJSON]) throws -> ControlChange {
        _ = try target(args)
        throw DCHControlSessions.notInEngine("sessions.restart", "restarting on the same conversation is Prosper's")
    }

    /// The History store is Prosper's.
    @MainActor package func history() throws -> ControlJSON {
        _ = try live()
        throw DCHControlSessions.notInEngine("sessions.history", "the History records are Prosper's")
    }

    /// `dch --say NAME --json -- TEXT` through the started backend, off main, only while the feed says idle or done;
    /// the text checked as Prosper's (DCHControlSessions.text). The reply is sayAnswer's.
    @MainActor package func say(_ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange {
        let s = try target(args)
        let message = try DCHControlSessions.text(args)
        guard s.state == .idle || s.state == .done else {
            throw ControlError(s.state == .blocked ? "\(s.title) waits on a prompt: a message is not typed over it"
                               : "\(s.title) is working: send when it is idle (sessions.wait)")
        }
        let backend = try actions().backend, key = s.key
        let out = await Task.detached(priority: .userInitiated) { backend.say(key, text: message) }.value
        let result = try DCHControlSessions.sayAnswer(out, title: s.title)
        return ControlChange(summary: "\(s.title): \(message)", result: result, verb: "sent", object: "Message to \(s.title)",
                             target: s.title, body: message)
    }

    /// The window's Esc reads the screen for a prompt first (its driver), which is Prosper's.
    @MainActor package func interrupt(_ args: [String: ControlJSON], _ registry: ControlRegistry) throws -> ControlChange {
        _ = try target(args)
        throw DCHControlSessions.notInEngine("sessions.interrupt", "its prompt check before Esc is Prosper's window driver")
    }

    /// Not blocked: {name, state, waiting: false, reading: false}, as Prosper answers. A blocked session's question
    /// (the island's card or a screen read) is refused until the card parser moves.
    @MainActor package func prompt(_ args: [String: ControlJSON]) throws -> ControlJSON {
        let s = try target(args)
        guard s.state == .blocked else {
            return .object(["name": .string(s.name), "state": .string(s.state.label), "waiting": .bool(false), "reading": .bool(false)])
        }
        throw DCHControlSessions.notInEngine("sessions.prompt for a blocked session", "reading its question is Prosper's")
    }

    // MARK: #2758: the edit commands

    /// `dch -m NAME ALIAS` through the started backend (DchBackend.rename), off main (a detached task, awaited). Checked
    /// on main first, before any dch run: the session (DCHControl.session), a name dch would read as a flag, a title
    /// with a control or unseen scalar (tab and LF too, as Prosper's), an empty title once trimmed or one over
    /// renameMaxBytes, a title the session has already. dch's failure (or no answer) is the error. Undo puts the alias
    /// before back (empty: dch's own name again), off main.
    @MainActor package func rename(_ args: [String: ControlJSON]) async throws -> ControlChange {
        let s = try target(args)
        guard !s.name.hasPrefix("-") else { throw ControlError("\(s.title) can't be renamed here: dch would read its name as a flag") }
        guard let raw = DCHControl.string(args, "to") else { throw ControlError("argument 'to' is empty") }
        if DCHControlSessions.hasUnseen(raw) { throw ControlError("to has a control or hidden character") }
        guard raw.utf8.count <= DCHControlSessions.renameMaxBytes else {
            throw ControlError("to is longer than \(DCHControlSessions.renameMaxBytes) bytes")
        }
        let to = raw, old = s.alias, key = s.key
        guard to != old else { throw ControlError("\(s.title) is already named \(to)") }
        let backend = try actions().backend
        let failure = await Task.detached(priority: .userInitiated) { backend.rename(key, alias: to) }.value
        if let failure { throw ControlError(failure) }
        return ControlChange(summary: "\(s.title) to \(to)", result: .string(s.name), verb: "renamed to \(to)", object: s.title, undo: {
            let refused = ControlChange.undoRefused
            Task.detached(priority: .userInitiated) { if backend.rename(key, alias: old) != nil { await refused() } }
        })
    }

    /// The window's Model and Effort menus type the switch into Claude Code over Prosper's window driver; ProsperDCH has
    /// no dch call for it, so both refuse by name once the session is found.
    @MainActor package func switchSession(_ args: [String: ControlJSON], model isModel: Bool) throws -> ControlChange {
        _ = try target(args)
        throw DCHControlSessions.notInEngine(isModel ? "sessions.model" : "sessions.effort",
                                             "the switch is typed by Prosper's window driver; dch has no call for it")
    }

    /// The History store (its records, the row's pin gate) is Prosper's.
    @MainActor package func pin(_ args: [String: ControlJSON], pinned: Bool) throws -> ControlChange {
        _ = try live()
        throw DCHControlSessions.notInEngine(pinned ? "history.pin" : "history.unpin", "the History records are Prosper's")
    }
}
