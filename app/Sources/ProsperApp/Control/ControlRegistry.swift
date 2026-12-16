import Foundation
import ProsperEngineKernel

/// #1807: a JSON value that crosses threads (Sendable), for control requests, replies and arg schemas.
indirect enum ControlJSON: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([ControlJSON])
    case object([String: ControlJSON])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([ControlJSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: ControlJSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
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
    var typeName: String {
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
struct ControlRequest: Codable, Equatable {
    var cmd: String
    var args: [String: ControlJSON]?
    /// #2047: the client's DCH_SESSION (the dch session it runs in), absent outside one. Display only: the notice and
    /// the log name that session; the peer uid check stays the gate.
    var from: String? = nil
}

/// A wire reply: `{"ok": true, "result": ...}` or `{"ok": false, "error": "..."}`.
struct ControlReply: Codable, Equatable {
    var ok: Bool
    var result: ControlJSON?
    var error: String?

    static func failure(_ message: String) -> ControlReply { ControlReply(ok: false, result: nil, error: message) }

    /// One JSON line, keys sorted so output is stable.
    var line: Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return ((try? e.encode(self)) ?? Data(#"{"error":"encode failed","ok":false}"#.utf8)) + Data("\n".utf8)
    }
}

struct ControlError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

/// One argument of a command: its JSON type, whether it must be present, the allowed values (strings), a one-liner.
struct ControlArg: Sendable, Equatable {
    var type: String
    var required = false
    var allowed: [String]? = nil
    var summary = ""
}

/// A command the control channel serves. `run` is called on main with arguments already checked against `args`.
struct ControlCommand: Sendable {
    let name: String
    let summary: String
    let args: [String: ControlArg]
    /// True when the command changes Prosper's state: refused while the Settings switch is off. Build these with
    /// `ControlCommand.change` (ControlNotice.swift), which adds the notice, the undo and the log line.
    let mutates: Bool
    let run: @MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) throws -> ControlJSON
    /// #1834: a command that awaits its answer (a dch read): run on main in place of `run`; nil for the rest.
    var runAsync: (@MainActor @Sendable (_ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON)? = nil

    /// JSON-schema-like description: {"type":"object","properties":{...},"required":[...]}.
    var argsSchema: ControlJSON {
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
    func validate(_ given: [String: ControlJSON]) throws {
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

/// #1807: every command the control channel knows. `describe` returns the whole list, so an agent learns everything
/// from one call. Later phases add their commands with one `register` line each in `standard()`.
struct ControlRegistry: Sendable {
    private(set) var commands: [String: ControlCommand] = [:]
    /// #1808: where mutating commands log their changes and undos; rows swap in their own.
    var changes = ControlChanges.shared
    /// #2047: the calling session's shown title for this request (set by reply(to:) for a mutating command); nil = unknown.
    var sender: String?

    mutating func register(_ c: ControlCommand) { commands[c.name] = c }

    /// The registry the app serves.
    static func standard() -> ControlRegistry {
        var r = ControlRegistry()
        r.register(ControlCommand(name: "describe", summary: "List every command with its summary, arguments and whether it changes state; pass command to get one.",
                                  args: ["command": ControlArg(type: "string", summary: "one command's name: returns just that entry")],
                                  mutates: false) { reg, a in try reg.describe(command: { if case .string(let n)? = a["command"] { return n } else { return nil } }()) })
        r.register(ControlCommand(name: "ping", summary: "Check that Prosper is running and answering.",
                                  args: [:], mutates: false) { _, _ in .string("pong") })
        r.register(ControlCommand(name: "version", summary: "Prosper's version and build number.",
                                  args: [:], mutates: false) { _, _ in
            .object(["version": .string(AppInfo.shortVersion), "build": AppInfo.buildNumber.map { .string($0) } ?? .null])
        })
        r.register(ControlCommand(name: "log", summary: "The last changes agents made to Prosper, oldest first, with whether each was undone.",
                                  args: [:], mutates: false) { reg, _ in reg.changes.logJSON })
        ControlRegistry.registerActions(&r)
        ControlRegistry.registerSettings(&r)
        ControlRegistry.registerExtensions(&r)
        ControlRegistry.registerSessions(&r)
        ControlRegistry.registerXray(&r)
        ControlRegistry.registerXrayReads(&r)
        ControlRegistry.registerSessionsTalk(&r)
        ControlRegistry.registerSessionsEdit(&r)
        ControlRegistry.registerSessionsRead(&r)
        ControlRegistry.registerLayouts(&r)
        ControlRegistry.registerAgentPool(&r)
        ControlRegistry.registerInfo(&r)
        ControlRegistry.registerSnippets(&r)
        ControlRegistry.registerNav(&r)
        ControlRegistry.registerAgentPoolHold(&r)
        ControlRegistry.registerClipboard(&r)
        ControlRegistry.registerSessionGroups(&r)
        ControlRegistry.registerRemote(&r)
        ControlRegistry.registerKits(&r)
        ControlRegistry.registerPerf(&r)
        r.register(ControlTextViewer.command)
        return r
    }

    /// One command's {name, summary, mutates, args}: the element of `describe` and the whole reply of describe {"command"}.
    private func entry(_ c: ControlCommand) -> ControlJSON {
        .object(["name": .string(c.name), "summary": .string(c.summary), "mutates": .bool(c.mutates), "args": c.argsSchema])
    }

    /// {"commands": [{name, summary, mutates, args}, ...]} sorted by name.
    var describe: ControlJSON {
        .object(["commands": .array(commands.keys.sorted().compactMap { commands[$0] }.map(entry))])
    }

    /// #2499: nil is the whole list; a name is that one entry; an unknown name (empty too) errors with the valid names.
    func describe(command: String?) throws -> ControlJSON {
        guard let command else { return describe }
        guard let c = commands[command] else {
            throw ControlError("unknown command '\(command)'; commands: \(commands.keys.sorted().joined(separator: ", "))")
        }
        return entry(c)
    }

    /// Parse one request line, check it, run its command on main. Never throws: every failure is an error reply.
    func reply(to line: Data) async -> ControlReply {
        guard let req = try? JSONDecoder().decode(ControlRequest.self, from: line) else {
            return .failure("bad request: expected one JSON line {\"cmd\": \"...\", \"args\": {...}}")
        }
        guard let cmd = commands[req.cmd] else { return .failure("unknown command: \(req.cmd) (run describe for the list)") }
        let args = req.args ?? [:]
        do {
            try cmd.validate(args)
            let registry = self
            let result = try await Self.run(cmd, registry, args, from: req.from)
            return ControlReply(ok: true, result: result, error: nil)
        } catch let e as ControlError {
            return .failure(e.message)
        } catch {
            return .failure(String(describing: error))
        }
    }

    /// Checked on main with the run itself, so a flip of the switch cannot land between check and change.
    @MainActor
    private static func run(_ cmd: ControlCommand, _ registry: ControlRegistry, _ args: [String: ControlJSON],
                            from: String?) async throws -> ControlJSON {
        if cmd.mutates, !EngineSettings.current.agentControlEnabled { throw ControlError(ControlChanges.offError) }
        var registry = registry
        // #2047: once per change, never for a read; one pass over the live sessions.
        if cmd.mutates, let from { registry.sender = ControlSessions.sender(from) }
        if let a = cmd.runAsync { return try await a(registry, args) }
        return try cmd.run(registry, args)
    }
}
