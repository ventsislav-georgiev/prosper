import Foundation
import ProsperEngineKernel

// #2646 (docs/prosper-as-library.md section 3 step 13, phase 1): the ctl framework, its own target and product. The
// registry, the request and reply types, the server and the CLI client; Foundation and the kernel only. Prosper's own
// commands (`ControlRegistry.standard()` and every handler) stay in ProsperApp. Public: what a host needs to serve its
// own commands (ControlJSON, ControlError, ControlArg, ControlCommand, ControlRegistry's init and register, and
// ControlServer's init, start and stop; #2834: ControlCommand's endsWithCaller; #3046: the registry's sessionFolders; #2728: ControlChange, ControlCommand.change, ControlChangeLog, the registry's
// changeLog, offMessage and, to read, sender; #2740: registerDescribe, and register reports a refused duplicate);
// everything else is `package` (ProsperControlTargetTests pins the list).

/// #1807: a JSON value that crosses threads (Sendable), for control requests, replies and arg schemas.
public indirect enum ControlJSON: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ControlJSON])
    case object([String: ControlJSON])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([ControlJSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: ControlJSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// The JSON-schema type name this value matches.
    package var typeName: String {
        switch self {
        case .null: "null"
        case .bool: "boolean"
        case .number: "number"
        case .string: "string"
        case .array: "array"
        case .object: "object"
        }
    }
}

/// A wire request: one line `{"cmd": "...", "args": {...}, "from": "..."}`.
package struct ControlRequest: Codable, Equatable {
    package var cmd: String
    package var args: [String: ControlJSON]?
    /// #2047: the client's DCH_SESSION (the dch session it runs in), absent outside one. For the notice and
    /// the log, which name that session. #3046: a command that acts as the session (`provesSession`) does not go by it.
    package var from: String? = nil

    package init(cmd: String, args: [String: ControlJSON]?, from: String? = nil) {
        self.cmd = cmd
        self.args = args
        self.from = from
    }
}

/// A wire reply: `{"ok": true, "result": ...}` or `{"ok": false, "error": "..."}`. #2785: a refusal whose cause a
/// script can act on also carries `code` (`{"code": "busy", "error": "...", "ok": false}`): the thrown ControlError's
/// code, a short fixed word such as "busy" or "relaunching" (sessions.model's describe summary names them). No
/// `code` key when it has none; a reply line without one (an older Prosper) decodes with code nil.
package struct ControlReply: Codable, Equatable {
    package var ok: Bool
    package var result: ControlJSON?
    package var error: String?
    /// #2785: the refusal's machine-readable cause; nil (omitted from the line) for a success or an uncoded error.
    package var code: String? = nil

    package init(ok: Bool, result: ControlJSON?, error: String?, code: String? = nil) {
        self.ok = ok
        self.result = result
        self.error = error
        self.code = code
    }

    package static func failure(_ message: String, code: String? = nil) -> ControlReply {
        ControlReply(ok: false, result: nil, error: message, code: code)
    }

    /// One JSON line, keys sorted so output is stable.
    package var line: Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return ((try? e.encode(self)) ?? Data(#"{"error":"encode failed","ok":false}"#.utf8)) + Data("\n".utf8)
    }
}

/// An error a command throws: its message is the reply's `error`; #2785: its code, when it has one, the reply's `code`.
public struct ControlError: Error, Equatable {
    public let message: String
    /// #2785: a machine-readable cause (for example "busy": retry later); nil: none, and the reply has no `code` key.
    public let code: String?
    public init(_ message: String, code: String? = nil) {
        self.message = message
        self.code = code
    }
}

/// One argument of a command: its JSON type, whether it must be present, the allowed values (strings), a one-liner.
public struct ControlArg: Sendable, Equatable {
    package var type: String
    package var required = false
    package var allowed: [String]? = nil
    package var summary = ""

    public init(type: String, required: Bool = false, allowed: [String]? = nil, summary: String = "") {
        self.type = type
        self.required = required
        self.allowed = allowed
        self.summary = summary
    }
}

/// A command the control channel serves. `run` is called on main with arguments already checked against `args`.
public struct ControlCommand: Sendable {
    package let name: String
    package let summary: String
    package let args: [String: ControlArg]
    /// True when the command changes the host's state: refused while agent control is off. Built with
    /// `ControlCommand.change` (ControlChange.swift), which hands the change to the registry's change log.
    package let mutates: Bool
    package let run: @MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) throws -> ControlJSON
    /// #1834: a command that awaits its answer (a dch read): run on main in place of `run`; nil for the rest.
    package var runAsync: (@MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON)? = nil
    /// #2834: true: the command ends with its caller. When the caller closes its socket or its process dies, the server
    /// cancels the task `runAsync` runs in; the command has to notice that (`Task.isCancelled`) and clean up. False, the
    /// default: it finishes, whoever still listens.
    public var endsWithCaller = false
    /// #3046: true: the command acts as the session it is called from. Before it runs the reply path finds that session itself
    /// (CallerSession) and puts it into the registry's `from`, whatever the request says; with none it is refused.
    package var provesSession = false
    /// #3070: true: the same, and stricter: also refused are a call that comes without a socket, whose session is only what it
    /// says, and a caller below a Codex that several sessions share. Needs no `provesSession` beside it.
    package var provesUnsharedSession = false
    /// #3632: true: it is told who calls, and nobody is refused for it. `from`, `fromFolder` and `fromMaster` are those of the
    /// session the caller was found in, as with `provesUnsharedSession`, or nil, whatever the request says; `process` is the caller.
    package var namesCaller = false

    public init(name: String, summary: String, args: [String: ControlArg], mutates: Bool,
                run: @escaping @MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) throws -> ControlJSON,
                runAsync: (@MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON)? = nil) {
        self.name = name
        self.summary = summary
        self.args = args
        self.mutates = mutates
        self.run = run
        self.runAsync = runAsync
    }

    /// JSON-schema-like description: {"type":"object","properties":{...},"required":[...]}.
    package var argsSchema: ControlJSON {
        var props: [String: ControlJSON] = [:]
        for (k, a) in args {
            var p: [String: ControlJSON] = ["type": .string(a.type)]
            if let allowed = a.allowed { p["enum"] = .array(allowed.map { .string($0) }) }
            if !a.summary.isEmpty { p["description"] = .string(a.summary) }
            props[k] = .object(p)
        }
        let required = args.filter(\.value.required).keys.sorted().map { ControlJSON.string($0) }
        return .object(["type": .string("object"), "properties": .object(props), "required": .array(required)])
    }

    /// Unknown, missing, mistyped or out-of-enum arguments are refused before `run` sees them.
    package func validate(_ given: [String: ControlJSON]) throws {
        for key in given.keys.sorted() where args[key] == nil { throw ControlError("unknown argument '\(key)' for \(name)") }
        for (key, a) in args.sorted(by: { $0.key < $1.key }) {
            guard let v = given[key] else {
                if a.required { throw ControlError("missing argument '\(key)' for \(name)") }
                continue
            }
            guard v.typeName == a.type else { throw ControlError("argument '\(key)' must be \(a.type), got \(v.typeName)") }
            if let allowed = a.allowed, case .string(let s) = v, !allowed.contains(s) {
                throw ControlError("argument '\(key)' must be one of \(allowed.joined(separator: ", "))")
            }
        }
    }
}

/// #2646, #2728: the host's change log, the port a registry names the calling session through and hands every
/// `ControlCommand.change` to. Prosper's is ControlChanges (ControlNotice.swift: the notice, Undo, `ctl log`), whose
/// `sender(for:)` is ControlSessions.sender; the app's `ControlRegistry.changes` reads and sets it. nil (a bare
/// registry, a host's default): no sender is looked up, nothing is recorded and nothing can be undone.
public protocol ControlChangeLog: AnyObject, Sendable {
    /// #2047: the shown title of the live session named `session` (the request's `from`), nil when none has it.
    /// Called once per state-changing request that names one; never for a read.
    @MainActor func sender(for session: String) -> String?
    /// #2728: a change as made by `command`, with the calling session's title (nil: not known). Called once per change
    /// built with `ControlCommand.change`, after it ran; the log keeps `change.undo` if it offers one.
    @MainActor func record(command: String, change: ControlChange, sender: String?)
}

/// #1807: every command the control channel knows. `describe` returns the whole list, so an agent learns everything
/// from one call. Prosper's commands are registered by `standard()` (ProsperApp); a host registers its own.
public struct ControlRegistry: Sendable {
    package private(set) var commands: [String: ControlCommand] = [:]
    /// #1808, #2646: where state-changing commands log their changes and undos, and who names the sender; rows swap in
    /// their own. Prosper sets ControlChanges.shared (ControlRegistry.changes, in the app).
    public var changeLog: (any ControlChangeLog)?
    /// #2047: the calling session's shown title for this request (set by reply(to:) for a mutating command); nil = unknown.
    /// #2728: public to read, so a host command names its caller; only the reply path sets it.
    public package(set) var sender: String?
    /// #2780: the request's `from` (the client's DCH_SESSION, a dch name) for every command, read or change; nil outside a
    /// dch session. Any program can write any name there. #3046: for a command with `provesSession` it is the session the
    /// caller was found in instead. Only the reply path sets it.
    public package(set) var from: String?
    /// #3046: the session folder the caller was found in; nil when nobody looked.
    package var fromFolder: String?
    /// #3070: who that session is, for what must not pass to a later one of the same name; nil when nobody looked.
    package var fromMaster: CallerSession.Master?
    /// #3632: the process at the other end of the socket, for a command with `namesCaller`; nil: there is no socket, or it has gone.
    package var process: CallerSession.Caller?
    /// #3046: the folders in which the host's sessions have their sockets: a command with `provesSession` serves no session
    /// of another folder. Read off the main thread, once per such command. None by default, so all of them are refused.
    public var sessionFolders: @Sendable () -> [String] = { [] }
    /// How a caller's session is found; rows give their own.
    package var callerSession = CallerSession.live
    /// #1808, #2728 (n1): the reply of a state-changing command while the host's agentControlEnabled is off. Neutral for
    /// a host; Prosper's `standard()` sets "agent control is off in Settings", where its switch lives.
    public var offMessage = "agent control is off"

    /// #2740: Prosper's own registry (`standard()`) traps in a debug build on a name registered twice, so a move that
    /// left a copy behind fails its tests; a host's registry (false) gets the refusal from `register` instead.
    package var trapsOnDuplicate = false

    /// An empty registry: no commands (not even `describe`), no change log, the neutral `offMessage`.
    public init() {}

    /// Adds `c` under its name. #2740: a name is registered once. A second command of a name already present is
    /// refused: the first stays and the call returns false (a host checks it, or ignores it with the first kept). To
    /// serve its own command in place of one of the engine's, a host registers its own first and then calls
    /// `Engine.registerControlCommands(into:)`, which then keeps the host's.
    @discardableResult
    public mutating func register(_ c: ControlCommand) -> Bool {
        if commands[c.name] != nil {
            assert(!trapsOnDuplicate, "ctl command \(c.name) is registered twice")
            return false
        }
        commands[c.name] = c
        return true
    }

    /// One command's {name, summary, mutates, args}: the element of `describe` and the whole reply of describe {"command"}.
    private func entry(_ c: ControlCommand) -> ControlJSON {
        .object(["name": .string(c.name), "summary": .string(c.summary), "mutates": .bool(c.mutates), "args": c.argsSchema])
    }

    /// {"commands": [{name, summary, mutates, args}, ...]} sorted by name.
    package var describe: ControlJSON {
        .object(["commands": .array(commands.keys.sorted().compactMap { commands[$0] }.map(entry))])
    }

    /// #2728, #2740: registers the `describe` command, which lists every command in `r` (sorted by name, with its
    /// summary, whether it changes state and its arguments) or, given `command`, that one entry. A host calls it once
    /// so an agent learns the host's commands, the engine's and its own, from one call; Prosper's standard() calls it
    /// too. Its text is pinned by app/Tests/Fixtures/ctl-describe.json.
    public static func registerDescribe(_ r: inout ControlRegistry) {
        r.register(ControlCommand(name: "describe", summary: "List every command with its summary, arguments and whether it changes state; pass command to get one.",
                                  args: ["command": ControlArg(type: "string", summary: "one command's name: returns just that entry")],
                                  mutates: false) { reg, a in try reg.describe(command: { if case .string(let n)? = a["command"] { return n } else { return nil } }()) })
    }

    /// #2499: nil is the whole list; a name is that one entry; an unknown name (empty too) errors with the valid names.
    package func describe(command: String?) throws -> ControlJSON {
        guard let command else { return describe }
        guard let c = commands[command] else {
            throw ControlError("unknown command '\(command)'; commands: \(commands.keys.sorted().joined(separator: ", "))")
        }
        return entry(c)
    }

    /// Parse one request line, check it, run its command on main. Never throws: every failure is an error reply.
    /// `caller`: the connected socket the line came from, for a command that ends with its caller (#2834). It stays the
    /// server's: nothing here closes it, and nothing here knows it any more when this returns.
    /// nil: a call from inside the host, which is not checked and may say whose it is; ControlServer always has a socket.
    package func reply(to line: Data, caller: Int32? = nil) async -> ControlReply {
        guard let req = try? JSONDecoder().decode(ControlRequest.self, from: line) else {
            return .failure("bad request: expected one JSON line {\"cmd\": \"...\", \"args\": {...}}")
        }
        guard let cmd = commands[req.cmd] else { return .failure("unknown command: \(req.cmd) (run describe for the list)") }
        let args = req.args ?? [:]
        do {
            try cmd.validate(args)
            var registry = self
            registry.from = req.from
            // #3046: once, before the command starts: it holds until the command ends.
            var refusal: ControlError?
            if cmd.provesSession || cmd.provesUnsharedSession, let caller {
                registry.from = nil
                switch callerSession.session(of: caller, in: sessionFolders(), unshared: cmd.provesUnsharedSession) {
                case .success(let found): (registry.from, registry.fromFolder, registry.fromMaster) = (found.name, found.folder, found.master)
                case .failure(let why): refusal = why.error
                }
            } else if cmd.provesUnsharedSession {
                registry.from = nil
                refusal = CallerSession.Refusal.noSocket.error
            } else if cmd.namesCaller {
                registry.from = nil
                if let caller {
                    registry.process = callerSession.caller(caller)
                    if case .success(let found) = callerSession.session(of: caller, in: sessionFolders(), unshared: true) {
                        (registry.from, registry.fromFolder) = (found.name, found.folder)
                        registry.fromMaster = found.master
                    }
                }
            }
            let asked = registry, refused = refusal
            let result = if cmd.endsWithCaller, let caller {
                try await ControlCallerWatch.run(caller) { try await Self.run(cmd, asked, args, refused) }
            } else {
                try await Self.run(cmd, asked, args, refused)
            }
            return ControlReply(ok: true, result: result, error: nil)
        } catch let e as ControlError {
            return .failure(e.message, code: e.code)
        } catch {
            return .failure(String(describing: error))
        }
    }

    /// Checked on main with the run itself, so a flip of the switch cannot land between check and change.
    @MainActor
    private static func run(_ cmd: ControlCommand, _ registry: ControlRegistry, _ args: [String: ControlJSON],
                            _ refusal: ControlError?) async throws -> ControlJSON {
        if cmd.mutates, !EngineSettings.current.agentControlEnabled { throw ControlError(registry.offMessage) }
        if let refusal { throw refusal }
        var registry = registry
        // #2047: once per change, never for a read; one pass over the live sessions (#2646: through the change log port).
        if cmd.mutates, let from = registry.from { registry.sender = registry.changeLog?.sender(for: from) }
        if let a = cmd.runAsync { return try await a(registry, args) }
        return try cmd.run(registry, args)
    }
}
