import Foundation
import ProsperControl
import ProsperDCH
import ProsperEngineKernel

// #2738 (docs/prosper-as-library.md section 3 step 13, the ctl plan's phase 4): DCH's session lifecycle and talk
// commands, defined once here and served by the two ports (DCHControl.swift): sessions.new, stop, restart, history,
// say, interrupt and prompt. Prosper's port (AppDCHControlPort) runs each through the app's own path one for one (the
// New session form, the confirm strip's gate, the island's humanAction and io), so Prosper's replies do not change; the
// engine's port runs them over the started engine's SessionActions. What the engine cannot do yet it refuses by name
// ("not in the engine yet"), as phase 3 did for xray.ref. Rename, model, effort and history pin/unpin are #2758.
// Everything here is `package` until phase 6 (#2740) opens it.

package enum DCHControlSessions {
    /// Every name `register` owns (EngineControlSessionsTests and the PA:Control source guard read it).
    package static let names = ["sessions.new", "sessions.stop", "sessions.restart", "sessions.history",
                                "sessions.say", "sessions.interrupt", "sessions.prompt"]
    /// What sessions.new runs (was ControlSessions.agents, which forwards here).
    package static let agents = ["claude", "codex", "shell"]

    /// The commands, each once, through `port`. Names, summaries, args and `mutates` moved as text from
    /// ControlRegistry.registerSessions and registerSessionsTalk (PA:Control; Fixtures/ctl-describe.json pins them).
    package static func register(_ r: inout ControlRegistry, port: any DCHControlPort) {
        let name = ControlArg(type: "string", required: true, summary: "the session's dch name or shown title")
        r.register(.change(name: "sessions.new", summary: "Start a new agent session from Agent Sessions' New session form.", args: [
            "agent": ControlArg(type: "string", required: true, allowed: DCHControlSessions.agents, summary: "what runs in it"),
            "name": ControlArg(type: "string", summary: "its name; a free one from the folder when absent"),
            "cwd": ControlArg(type: "string", summary: "its folder; the form's default when absent"),
            "prompt": ControlArg(type: "string", summary: "the first message (claude or codex)"),
            "host": ControlArg(type: "string", summary: "another Mac from remote.list (canStart) to start it on; this Mac when absent"),
            "images": ControlArg(type: "array", summary: "image file paths (absolute) added to the prompt, as a paste adds them (claude on this Mac, with a prompt)"),
        ]) { reg, a in try port.new(a, reg) })
        r.register(.change(name: "sessions.stop", summary: "Stop a session (its agent is paused, the session ends; no undo).",
                           args: ["name": name]) { _, a in try port.stop(a) })
        r.register(.change(name: "sessions.restart", summary: "Restart a session's agent on the same conversation (no undo).",
                           args: ["name": name]) { _, a in try port.restart(a) })
        // #1833: the History rows (sessions.resume, their Resume, stays the app's).
        r.register(ControlCommand(name: "sessions.history",
                                  summary: "List History records: id, name, cwd, ended, status, age, pinned, host, codex thread, and whether Resume runs.",
                                  args: [:], mutates: false) { _, _ in try port.history() })
        // #1875: awaited (reply(to:) calls runAsync); the record is made here once delivered or unknown, with the sender.
        r.register(ControlCommand(name: "sessions.say", summary: "Send a message to an idle session, as its composer does, and wait (up to 20 s) for the outcome: {delivered: true}, an error naming why it was not sent (a draft already in the composer, a prompt, nothing confirmed), or {delivered: \"unknown\", note} when no outcome came in time (no undo).", args: [
            "name": name,
            "text": ControlArg(type: "string", required: true, summary: "the message; line breaks and tabs allowed, no other control characters"),
        ], mutates: true, run: { _, _ in throw ControlError("sessions.say waits for its outcome: send it through the control channel") },
           runAsync: { reg, a in
            let c = try await port.say(a, reg)
            reg.changeLog?.record(command: "sessions.say", change: c, sender: reg.sender)
            return c.result
        }))
        r.register(.change(name: "sessions.interrupt", summary: "Press Esc in a working session, as its Interrupt does (no undo).",
                           args: ["name": name]) { reg, a in try port.interrupt(a, reg) })
        r.register(ControlCommand(name: "sessions.prompt",
                                  summary: "The question a blocked session waits on: question, context, options. Read only: answering stays with the person.",
                                  args: ["name": name], mutates: false) { _, a in try port.prompt(a) })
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
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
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
/// Before start() and after stop() each answers "dch is not started". A dch run (spawn, `-k`, `--say`) never runs on
/// main: it goes to a detached task (say) or, for the synchronous change commands, is the one bounded call
/// SessionActions makes (its own timeout).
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
    /// so is a missing name. Undo stops it (`dch -k`, off main).
    @MainActor package func new(_ args: [String: ControlJSON], _ registry: ControlRegistry) throws -> ControlChange {
        let all = try live()
        guard DCHControl.string(args, "prompt") == nil, args["images"] == nil, DCHControl.string(args, "host") == nil else {
            throw DCHControlSessions.notInEngine("sessions.new with a prompt, images or a host", "the New session form is Prosper's")
        }
        guard let name = DCHControl.string(args, "name") else {
            throw DCHControlSessions.notInEngine("sessions.new without a name", "picking a free name is Prosper's form's")
        }
        guard !all.contains(where: { $0.name == name }) else { throw ControlError("a live session is named \(name) already") }
        let acts = try actions()
        let agent = DCHControl.string(args, "agent") ?? "claude"
        let cwd = DCHControl.string(args, "cwd") ?? NSHomeDirectory()
        let harness = DCHControlSessions.harness(agent, shell: ProcessInfo.processInfo.environment["SHELL"])
        guard acts.start(name: name, cwd: cwd, harness: harness) else { throw ControlError("dch did not start \(name)") }
        let row = SessionRow(AgentSession(key: AgentSessionKey(dir: acts.dir, name: name), alias: "", activity: 0, state: .idle, agents: 0))
        return ControlChange(summary: name, result: .string(name), verb: "started", object: name, undo: {
            Task.detached(priority: .userInitiated) { _ = acts.stop(session: row) }
        }, target: name)
    }

    /// `dch -k NAME` through SessionActions.stop: true is stopped; false (no such session) and nil (dch did not
    /// answer) are refused.
    @MainActor package func stop(_ args: [String: ControlJSON]) throws -> ControlChange {
        let s = try target(args)
        switch try actions().stop(session: SessionRow(s)) {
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
}
