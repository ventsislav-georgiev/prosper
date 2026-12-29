import Foundation

// #2728 (docs/prosper-as-library.md section 3 step 13, phase 2 part 1): the change helper, moved out of ProsperApp so a
// host builds its state-changing commands the way Prosper does. The notice, its Undo button and `ctl log` stay the app's
// (ControlChanges); here only the value a change returns and the builder that hands it to the registry's change log.

/// What a state-changing command did: the line the notice and the log show, the reply's result, and how to put it back.
public struct ControlChange {
    public var summary: String
    public var result: ControlJSON
    /// #2523: the outcome, past tense, after the object in the notice's title ("applied", "sent", "renamed to web");
    /// "changed" unless a change says otherwise. With no `object` the title reads "<Verb>: <summary>".
    public var verb: String
    /// #2523: the title-worthy name the notice's title starts with ("Prosper Agent Kit 0.4.30"); nil: the summary.
    public var object: String?
    /// #2523: the rollback or no-Undo note on the notice's quiet second line ("Roll back in Settings"); nil: none.
    public var note: String?
    /// nil = no known inverse: the notice has no Undo button and the log marks the entry not undoable. Only a host
    /// that keeps a change log can call it (with no log, nothing is recorded and nothing can be undone). One that changed
    /// nothing calls `undoRefused`.
    public var undo: (@MainActor () -> Void)?
    /// #2047: a message's session and the whole message (sessions.say, sessions.new's prompt, sessions.resume's message):
    /// the notice shows the message below its title and second line. nil: no message.
    public var target: String?
    public var body: String?
    /// The session a click on the notice opens, when `target` is not a name ControlSessions.open
    /// resolves ("<name> on <host>" for another Mac's, a resumed record's title). nil: `target`.
    public var session: String?
    /// #3280: the Mac `session` is on: another Mac's host as dch names it, "" for this Mac. nil: not said. Read only
    /// with `session`; a `target` is always this Mac's.
    public var host: String?

    public init(summary: String, result: ControlJSON = .bool(true), verb: String = "changed", object: String? = nil,
                note: String? = nil, undo: (@MainActor () -> Void)? = nil, target: String? = nil, body: String? = nil,
                session: String? = nil, host: String? = nil) {
        self.summary = summary
        self.result = result
        self.verb = verb
        self.object = object
        self.note = note
        self.undo = undo
        self.target = target
        self.body = body
        self.session = session
        self.host = host
    }
}

extension ControlChange {
    /// #2876: an undo that changed nothing says so to the log that runs it. One that learns it later (dch, a sheet) reads this
    /// before it waits and calls it then. Outside `runUndo` it does nothing.
    @MainActor public package(set) static var undoRefused: @MainActor () -> Void = {}

    /// How a change log runs a change's `undo`: `refused` is called, during the run or later, when it changed nothing.
    @MainActor public static func runUndo(_ undo: @MainActor () -> Void, refused: @escaping @MainActor () -> Void) {
        let was = undoRefused
        undoRefused = refused
        defer { undoRefused = was }
        undo()
    }
}

extension ControlCommand {
    /// #1808: the one helper every state-changing command goes through. It runs the change and hands it, with the
    /// calling session's title, to the registry's change log (Prosper's shows the "Agent changed" notice with Undo and
    /// appends one line to its bounded log); with no log the change still runs and replies, and nothing is recorded.
    /// The off switch is checked before `run` in ControlRegistry.reply (it covers every `mutates` command).
    public static func change(name: String, summary: String, args: [String: ControlArg] = [:],
                              apply: @escaping @MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) throws -> ControlChange) -> ControlCommand {
        ControlCommand(name: name, summary: summary, args: args, mutates: true) { reg, a in
            let c = try apply(reg, a)
            reg.changeLog?.record(command: name, change: c, sender: reg.sender)
            return c.result
        }
    }
}
