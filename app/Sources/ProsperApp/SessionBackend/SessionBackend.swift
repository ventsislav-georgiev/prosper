import Darwin
import ProsperDCH
import ProsperEngineKernel
import Foundation

// #2494 (#2489 step 3a): the session backend interface of docs/session-backend.md, core verbs only. Two backends:
// DchBackend speaks today's dch argv exactly (no behaviour change), DchShimBackend speaks interface 1.0's uniform
// form (`<shim> <verb> [args]`, one JSON value on stdout, `{"error":{"code","message"}}` + exit 1) that a "dch shim"
// for another multiplexer implements. #2495 (3b): history, the actions and config-set in the shim's form (actArgs,
// history, configSet). #2496 (3c): X-ray as the optional `xray` verb (xrayArgs; XrayTabs.gate(_:shim:), routed).

/// The `<shim> info` handshake (docs/session-backend.md "Handshake and versioning"); for dch, derived.
struct BackendInfo: Equatable, Sendable {
    /// `"major.minor"` as two numbers.
    let interface: [Int]
    let name: String
    let version: String
    let verbs: Set<String>
    /// Q4: a dch shim that also forwards dch's raw argv names the dch version it speaks; nil: none (no phone ctl).
    let compatDch: [Int]?
    /// #2495 (F3): the `config-set` keys the shim acts on (`config_keys`, parsed like `verbs`; absent: none). Only these are
    /// sent, and Prosper's island stands down on permission prompts only when it lists `auto_allow`.
    var configKeys: Set<String> = []

    /// The interface major Prosper speaks; a backend with a newer major is refused.
    static let major = 1
    /// Every verb a backend must answer (docs "Required verbs").
    static let required: Set<String> = ["list", "attach", "create", "kill", "rename", "read", "send", "keys"]
    /// The optional 3a verbs dch has offered since before every gate Prosper still keeps (`--status`, `--say`,
    /// `--ls-json --follow`); Appendix C maps the later ones.
    static let dchVerbs: Set<String> = required.union(["status", "say", "list-follow", "run", "detach"])

    func offers(_ verb: String) -> Bool { verbs.contains(verb) }

    /// dch answers no handshake (it is recognised by the empty setting): its verbs come from `--version` through
    /// Appendix C (only the 3a ones so far).
    static func dch(version: [Int]?) -> BackendInfo {
        var verbs = dchVerbs
        if let version {
            if DchCommand.isAtLeast(version, DchCommand.passiveDch) { verbs.formUnion(["passive", "active"]) }
            if DchCommand.isAtLeast(version, DchCommand.controlMinimum) { verbs.insert("stop") }
        }
        return BackendInfo(interface: [major, 0], name: "dch", version: version.map(DchCommand.versionString) ?? "",
                           verbs: verbs, compatDch: version)
    }

    /// One handshake answer; nil when it is not the JSON object the interface defines. The interface is two short ASCII numbers, so `Int(` never sees
    /// more than four digits; `compat_dch` must parse as a dch version.
    static func parse(_ data: Data) -> BackendInfo? {
        guard data.count <= 65_536, let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let iface = o["interface"] as? String, let name = o["name"] as? String, !name.isEmpty,
              let verbs = o["verbs"] as? [String] else { return nil }
        let parts = iface.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ (1...4).contains($0.count) && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let maj = Int(parts[0]), let min = Int(parts[1]) else { return nil }
        let compat = (o["compat_dch"] as? String).flatMap { DchCommand.parseVersion("dch " + $0) }
        return BackendInfo(interface: [maj, min], name: String(name.prefix(64)), version: String((o["version"] as? String ?? "").prefix(64)),
                           verbs: Set(verbs.prefix(256)), compatDch: compat, configKeys: Set(((o["config_keys"] as? [String]) ?? []).prefix(256)))
    }
}

/// A client or stream child Prosper starts itself (attach on its own pty, list-follow on pipes): what to exec.
struct BackendSpawn: Equatable, Sendable {
    let path: String
    let args: [String]
    let env: [String: String]
}

/// `read`'s answer: the screen bytes, the caret as dch's `--cursor` line reports it (stderr), or no mirror (exit 3).
struct BackendScreen: Equatable, Sendable {
    let screen: Data
    let cursor: String?
    let noMirror: Bool
}

/// The core verbs (docs "Step 3 plan", 3a). Every method is synchronous and called off main, as DchCommand's are.
protocol SessionBackend: Sendable {
    /// The executable every verb runs.
    var path: String { get }
    /// True only for the bundled dch (no Settings path): the #2378 master move and the control-candidate search run for it alone.
    var isDefault: Bool { get }
    /// True when dch's socket-dir side channels answer isLive and activity; false: `list` answers them (Q5).
    var sideChannels: Bool { get }
    func info() -> BackendInfo?
    func list(dir: String) -> [DchListRow]?
    /// The streamed list's child; nil when the backend does not offer `list-follow`.
    func followList(dir: String) -> BackendSpawn?
    func attach(_ key: AgentSessionKey, create: [String]?, force: Bool, scrollback: Int?) -> BackendSpawn
    func spawn(_ key: AgentSessionKey, argv: [String], group: String?) -> BackendSpawn
    /// true: killed; false: no such session; nil: no answer.
    func kill(_ key: AgentSessionKey) -> Bool?
    /// nil on success, else the line to show.
    func rename(_ key: AgentSessionKey, alias: String) -> String?
    func read(_ key: AgentSessionKey, ansi: Bool, cursor: Bool) -> BackendScreen?
    /// false only for dch's "input dropped" (the program is not reading); a timeout counts as delivered.
    func send(_ key: AgentSessionKey, text: String) -> Bool
    func keys(_ key: AgentSessionKey, _ keys: [String]) -> Bool
    func say(_ key: AgentSessionKey, text: String) -> Data?
    func status(_ key: AgentSessionKey) -> String?
    func isLive(_ key: AgentSessionKey) -> Bool
    /// Each live session of `dirs` with the epoch (s) of its last output.
    func activity(dirs: [String]) -> [AgentSessionKey: TimeInterval]
}

/// Every backend: the verb gate and one bounded call in a session's namespace (DCH_SOCKET_DIR = the key's dir).
extension SessionBackend {
    func offers(_ verb: String) -> Bool { info()?.offers(verb) ?? BackendInfo.required.contains(verb) }

    func run(_ args: [String], dir: String, timeout: TimeInterval? = nil) -> (out: Data, err: String, status: Int32)? {
        let path = path, env = AgentIsland.listEnv(dir: dir)
        return DchCommand.bounded(timeout ?? DchCommand.islandTimeout) { onPid, onExit in
            DchCommand.runCapturingBoth(args: args, env: env, path: path, onPid: onPid, onExit: onExit)
        }
    }
}

/// dch, the bundled one (the empty setting). Its verbs are today's dch argv, exactly as the call sites build them, and
/// its side channels are the socket dir's own files.
struct DchBackend: SessionBackend {
    let path: String
    var isDefault: Bool { true }
    var sideChannels: Bool { true }

    func info() -> BackendInfo? {
        BackendInfo.dch(version: NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion(path) : nil)
    }

    /// AgentIsland.list's body for one dir: `--ls-json`, else dch's legacy `-lj`; nil when `-lj` timed out too.
    func list(dir: String) -> [DchListRow]? {
        let env = AgentIsland.listEnv(dir: dir)
        let json = DchCommand.runIsland(args: ["--ls-json"], env: env, path: path) ?? Data()
        let rows = DchCommand.parseListJSON(json)
        guard rows.isEmpty else { return rows }
        guard let tsv = DchCommand.runIsland(args: ["-lj"], env: env, path: path) else { return nil }
        return DchCommand.parseListTSV(String(decoding: tsv, as: UTF8.self))
    }

    func followList(dir: String) -> BackendSpawn? {
        BackendSpawn(path: path, args: AgentIslandPoller.followArgs, env: AgentIsland.listEnv(dir: dir))
    }

    /// The window's `-E -a NAME` (attach only) or the phone's `-E [-f] -n NAME [-- ARGV]` when `create` is given.
    func attach(_ key: AgentSessionKey, create: [String]?, force: Bool, scrollback: Int?) -> BackendSpawn {
        var env = DchCommand.childEnv()
        env["DCH_SOCKET_DIR"] = key.dir
        var args = create.map { DchCommand.spawnArgs(name: key.name, command: $0, attach: force) } ?? ["-E", "-a", key.name]
        if let scrollback { args += ["--scrollback", String(scrollback)] }
        return BackendSpawn(path: path, args: args, env: env)
    }

    func spawn(_ key: AgentSessionKey, argv: [String], group: String?) -> BackendSpawn {
        BackendSpawn(path: path, args: AgentIsland.newSessionArgs(folder: "", command: argv, taken: [], name: key.name, group: group),
                     env: AgentIsland.listEnv(dir: key.dir))
    }

    func kill(_ key: AgentSessionKey) -> Bool? { run(["-k", key.name], dir: key.dir).map { $0.status == 0 } }

    func rename(_ key: AgentSessionKey, alias: String) -> String? {
        guard let r = run(["-m", key.name, alias], dir: key.dir) else { return DchCommand.renameTimedOut(key.name) }
        return r.status == 0 ? nil : DchCommand.renameFailure(key.name, err: r.err, status: r.status)
    }

    func read(_ key: AgentSessionKey, ansi: Bool, cursor: Bool) -> BackendScreen? {
        let args = ["--read", key.name] + (ansi ? ["--ansi"] : []) + (cursor ? ["--cursor"] : [])
        guard let r = run(args, dir: key.dir) else { return nil }
        return BackendScreen(screen: r.out, cursor: cursor ? DchCommand.cursorCUP(r.err) : nil, noMirror: r.status == 3)
    }

    func send(_ key: AgentSessionKey, text: String) -> Bool {
        guard let r = run(["--send", key.name, "--", text], dir: key.dir) else { return true }
        return !(r.status == 1 && r.err.contains("input dropped"))
    }

    func keys(_ key: AgentSessionKey, _ keys: [String]) -> Bool { run(["--keys", key.name] + keys, dir: key.dir)?.status == 0 }

    func say(_ key: AgentSessionKey, text: String) -> Data? {
        run(["--say", key.name, "--json", "--", text], dir: key.dir, timeout: AgentPromptIO.sayTimeout)?.out
    }

    func status(_ key: AgentSessionKey) -> String? { run(["--status", key.name], dir: key.dir).map { String(decoding: $0.out, as: UTF8.self) } }

    func isLive(_ key: AgentSessionKey) -> Bool { DchCommand.sessionLive("\(key.dir)/\(key.name).sock") }

    func activity(dirs: [String]) -> [AgentSessionKey: TimeInterval] {
        var out: [AgentSessionKey: TimeInterval] = [:]
        for dir in dirs {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where n.hasSuffix(".sock") {
                out[AgentSessionKey(dir: dir, name: String(n.dropLast(5)))] = AgentDirScanner.mtime("\(dir)/\(n).act") ?? 0
            }
        }
        return out
    }
}

/// A dch shim: the program a third party writes so another multiplexer (rex, herdr, cmux, ...) sits behind Prosper.
/// Interface 1.0's uniform form: `<shim> <verb> [args]`, one JSON value on stdout, an error is
/// `{"error":{"code","message"}}` on stdout with exit 1. Its `info` verbs gate the optional features, `list` answers
/// liveness and activity (Q5), and the master move and control-candidate search never run for it.
struct DchShimBackend: SessionBackend {
    let path: String
    /// nil until the handshake lands (only the required verbs are offered meanwhile).
    let handshake: BackendInfo?
    var isDefault: Bool { false }
    var sideChannels: Bool { false }
    func info() -> BackendInfo? { handshake }

    /// The fixed error codes of interface 1.0.
    static let errorCodes: Set<String> = ["no_session", "bad_name", "name_taken", "no_mirror", "not_reading", "unsupported", "failed"]

    /// One call's JSON answer, or its error (code, message); nil: no answer (timeout, could not run, not JSON).
    enum Answer { case value(Any), error(code: String, message: String) }

    /// A non-zero exit without the error object is `failed` with "exit N" as its message.
    func call(_ args: [String], dir: String, timeout: TimeInterval? = nil) -> Answer? {
        guard let r = run(args, dir: dir, timeout: timeout) else { return nil }
        if let e = Self.decodeError(r.out) { return .error(code: e.code, message: e.message) }
        guard r.status == 0 else { return .error(code: "failed", message: "exit \(r.status)") }
        guard r.out.count <= 16 << 20, let v = try? JSONSerialization.jsonObject(with: r.out, options: [.fragmentsAllowed]) else { return nil }
        return .value(v)
    }

    /// The one decoder of interface 1.0's `{"error":{"code","message"}}`: a code off the fixed list reads `failed`,
    /// the message is cut at 300 characters. nil: not an error object.
    static func decodeError(_ data: Data) -> (code: String, message: String)? {
        guard data.count <= 1 << 20, data.first(where: { !($0 == 0x20 || $0 == 0x0a || $0 == 0x09 || $0 == 0x0d) }) == UInt8(ascii: "{"),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let e = o["error"] as? [String: Any] else { return nil }
        let code = (e["code"] as? String).flatMap { errorCodes.contains($0) ? $0 : nil } ?? "failed"
        return (code, String((e["message"] as? String ?? "").prefix(300)))
    }

    /// What a person reads for a failed shim call: the last error object's message, else its code, else the exit status;
    /// never the raw JSON.
    static func failureText(_ lines: [String], status: Int32) -> String {
        for l in lines.reversed() {
            if let e = decodeError(Data(l.utf8)) { return e.message.isEmpty ? e.code : e.message }
        }
        return "exit \(status)"
    }

    func list(dir: String) -> [DchListRow]? { listJSON(dir: dir).map(DchCommand.parseListJSON) }

    /// `list`'s array as JSON bytes (dch's `--ls-json` row keys); nil: no answer or an error.
    func listJSON(dir: String) -> Data? {
        guard case .value(let v)? = call(["list"], dir: dir), v is [Any] else { return nil }
        return try? JSONSerialization.data(withJSONObject: v)
    }

    func followList(dir: String) -> BackendSpawn? {
        guard offers("list-follow") else { return nil }
        return BackendSpawn(path: path, args: ["list", "--follow"], env: AgentIsland.listEnv(dir: dir))
    }

    /// `attach NAME [--force] [--create [--cwd DIR] -- ARGV...]` on Prosper's pty (--force before --create: after `--`
    /// every word is the program's). No scrollback in 1.0.
    func attach(_ key: AgentSessionKey, create: [String]?, force: Bool, scrollback: Int?) -> BackendSpawn {
        var env = DchCommand.childEnv()
        env["DCH_SOCKET_DIR"] = key.dir
        let args = ["attach", key.name] + (force ? ["--force"] : []) + (create.map { ["--create", "--"] + $0 } ?? [])
        return BackendSpawn(path: path, args: args, env: env)
    }

    func spawn(_ key: AgentSessionKey, argv: [String], group: String?) -> BackendSpawn {
        BackendSpawn(path: path, args: Self.createArgs(key.name, argv: argv, group: group, cwd: nil), env: AgentIsland.listEnv(dir: key.dir))
    }

    /// `create NAME [--group G] [--cwd DIR] -- ARGV...` (empty ARGV: the shim's default shell).
    static func createArgs(_ name: String, argv: [String], group: String?, cwd: String?) -> [String] {
        ["create", name] + (group.map { ["--group", $0] } ?? []) + (cwd.map { ["--cwd", $0] } ?? []) + ["--"] + argv
    }

    func kill(_ key: AgentSessionKey) -> Bool? {
        switch call(["kill", key.name], dir: key.dir) {
        case .value?: true
        case .error(let code, _)?: code == "no_session" ? false : nil
        case nil: nil
        }
    }

    /// `rename NAME -- ALIAS` (#2495, QA n1: an alias that starts with "-" is never read as a flag).
    func rename(_ key: AgentSessionKey, alias: String) -> String? {
        switch call(["rename", key.name, "--", alias], dir: key.dir) {
        case .value?: nil
        case .error(let code, let message)?:
            code == "no_session" ? "Couldn't rename \(DchCommand.renameShown(key.name)): no such session"
                : "Couldn't rename \(DchCommand.renameShown(key.name)): \(message.isEmpty ? code : message)"   // decodeError's rule
        case nil: DchCommand.renameTimedOut(key.name)
        }
    }

    /// `read NAME [--ansi]` answers `{"screen": TEXT, "cursor": {"row": R, "col": C}}` (1-based; cursor optional).
    func read(_ key: AgentSessionKey, ansi: Bool, cursor: Bool) -> BackendScreen? {
        switch call(["read", key.name] + (ansi ? ["--ansi"] : []), dir: key.dir) {
        case .value(let v)?:
            guard let o = v as? [String: Any], let screen = o["screen"] as? String else { return nil }
            let c = o["cursor"] as? [String: Any]
            let row = c?["row"] as? Int ?? 0, col = c?["col"] as? Int ?? 0
            let cup = cursor && (1...65_535).contains(row) && (1...65_535).contains(col) ? "\u{1b}[\(row);\(col)H" : nil
            return BackendScreen(screen: Data(screen.utf8), cursor: cup, noMirror: false)
        case .error(let code, _)?: return code == "no_mirror" ? BackendScreen(screen: Data(), cursor: nil, noMirror: true) : nil
        case nil: return nil
        }
    }

    func send(_ key: AgentSessionKey, text: String) -> Bool {
        if case .error("not_reading", _)? = call(["send", key.name, "--", text], dir: key.dir) { return false }
        return true
    }

    func keys(_ key: AgentSessionKey, _ keys: [String]) -> Bool {
        if case .value? = call(["keys", key.name] + keys, dir: key.dir) { return true }
        return false
    }

    func say(_ key: AgentSessionKey, text: String) -> Data? {
        guard offers("say") else { return nil }
        return run(["say", key.name, "--", text], dir: key.dir, timeout: AgentPromptIO.sayTimeout)?.out
    }

    /// `status NAME` answers `{"state": "working"|"idle"|"blocked"|"done"|""}`.
    func status(_ key: AgentSessionKey) -> String? {
        guard offers("status"), case .value(let v)? = call(["status", key.name], dir: key.dir) else { return nil }
        return (v as? [String: Any])?["state"] as? String
    }

    // MARK: - #2495 (#2489 step 3b): the optional action, history and config verbs, each offered only when `info` lists it

    /// `history` in one namespace: an array of records with dch's `--history --json` keys (DchHistoryRecord's parser);
    /// nil when the shim does not offer it, errs or does not answer. Live records come in it too (Q5: no record file is read).
    /// r2b: a shim record is addressed by its NAME only: its `file` is set to the name, whatever the shim sent, so no
    /// record reads as moved aside and Resume, pin, unpin and forget always send NAME.
    func history(dir: String) -> [DchHistoryRecord]? {
        guard offers("history"), case .value(let v)? = call(["history"], dir: dir), v is [Any],
              let data = try? JSONSerialization.data(withJSONObject: v) else { return nil }
        return AgentIsland.parseHistory(data, dir: dir).map { r in
            var r = r
            r.file = r.name
            return r
        }
    }

    /// dch's flag of each action Prosper builds (the AgentIsland `*Args` builders) and the shim verb it is.
    static let dchVerbs: [String: String] = [
        "--revive": "revive", "--stop": "stop", "--restart": "restart", "--pin": "pin", "--unpin": "unpin", "--forget": "forget",
        "--group-set": "group-set", "--stop-shell": "stop-shell", "--view-agent": "view-agent", "--passive": "passive",
        "--active": "active", "-k": "kill", "-m": "rename", "--say": "say",
    ]
    /// The flags each verb's uniform form takes and how many words follow each (docs "Optional verbs"). Any other flag
    /// (dch's `--codex-*`, `--all` where the form has none) makes the whole call nil: never dch argv to a shim.
    static let verbFlags: [String: [String: Int]] = [
        "revive": ["--as": 1, "--no-message": 0, "--env": 1, "--unset": 1], "restart": ["--include-agents": 0, "-f": 0],
        "forget": ["--all": 0], "group-set": ["--auto": 0], "passive": ["--pid": 1], "active": ["--pid": 1],
    ]

    /// #2495: one of Prosper's dch action argv in interface 1.0's uniform form: `--json` goes (the action lines are the
    /// form's output), `-f` reads `--force`, free text goes after `--` (rename, say). nil: the shim does not offer the
    /// verb, or the argv is no form it has (Resume interrupted's and Restart all's `--all`); nothing runs then.
    /// 3a's New session already builds the shim's own `create` and passes through.
    func actArgs(_ a: [String]) -> [String]? {
        guard let first = a.first else { return nil }
        if first == "create" { return a }
        guard let verb = Self.dchVerbs[first], offers(verb) else { return nil }
        if verb == "rename" { return a.count == 3 ? ["rename", a[1], "--", a[2]] : nil }
        if verb == "say" { return a.count == 5 && a[2] == "--json" && a[3] == "--" ? ["say", a[1], "--", a[4]] : nil }
        let rest = a.dropFirst().filter { $0 != "--json" }, flags = Self.verbFlags[verb] ?? [:]
        var out = [verb], i = rest.startIndex
        while i < rest.endIndex {
            let t = rest[i]
            guard t.hasPrefix("-") else { out.append(t); i += 1; continue }
            guard let n = flags[t], i + n < rest.endIndex else { return nil }
            out += [t == "-f" ? "--force" : t] + rest[(i + 1)..<(i + 1 + n)]
            i += n + 1
        }
        return out.count > 1 ? out : nil
    }

    /// #2495: a shim action's result read as dch's: an error object's line becomes its message (never the raw JSON),
    /// and a `kill` (dch's `-k`, which prints text) reads "killed: NAME" on exit 0 or "no session: NAME" for `no_session`.
    static func normalized(_ r: DchActionResult, kill name: String?) -> DchActionResult {
        var r = r, gone = false
        r.text = r.text.map { l in
            guard let e = decodeError(Data(l.utf8)) else { return l }
            if e.code == "no_session" { gone = true }
            return e.message.isEmpty ? e.code : e.message
        }
        if let name, !r.stopped {
            if r.status == 0 { r.text.append("killed: \(name)") } else if gone { r.text.append("no session: \(name)") }
        }
        return r
    }

    /// #2496 (3c): the X-ray forms' flags that take a value (DchCtl's lists) and `--answer`'s two (QID, then TEXT or "-").
    static let xrayValued: [String: Int] = Dictionary(uniqueKeysWithValues: DchCtl.xrayValued.union(DchCtl.xrayGatedValued).map { ($0, 1) })
        .merging(["--answer": 2]) { $1 }

    /// #2496 (3c): Prosper's dch X-ray argv (`--xray NAME FORM... --json`) in the `xray` verb's uniform form,
    /// `xray NAME FORM...`: `--json` goes (one JSON value is the form's output; the follow form JSON lines), every value
    /// after a valued flag is kept as it is, so a search text "--json" stays. A record target (`NAME.json`) is addressed
    /// by its NAME (3b's history rule). nil: no `--xray`, no NAME (dch's all-session `--xray --requests`), or a path as
    /// the target: nothing runs then.
    static func xrayArgs(_ a: [String]) -> [String]? {
        guard a.count >= 2, a[0] == "--xray", !a[1].hasPrefix("-"), !a[1].contains("/") else { return nil }
        let name = a[1].hasSuffix(".json") ? String(a[1].dropLast(5)) : a[1]
        guard !name.isEmpty else { return nil }
        var out = ["xray", name], i = 2
        while i < a.count {
            let t = a[i], n = xrayValued[t] ?? 0
            guard i + n < a.count else { return nil }
            if t != "--json" { out += a[i...(i + n)] }
            i += n + 1
        }
        return out
    }

    /// `config-set KEY -- VALUE...`: auto_allow and sidekick_pattern take one value, group and group_color every line's
    /// value in order (none clears them). false: a key the shim does not take (takes), an error or no answer.
    static let configKeys: Set<String> = ["auto_allow", "sidekick_pattern", "group", "group_color"]
    func configSet(_ key: String, _ values: [String]) -> Bool {
        guard takes(key), case .value? = call(["config-set", key, "--"] + values, dir: DchCommand.defaultSocketDir) else { return false }
        return true
    }

    /// #2495 (F3): one of the four keys, `config-set` offered and `info`'s `config_keys` listing the key.
    func takes(_ key: String) -> Bool {
        Self.configKeys.contains(key) && offers("config-set") && handshake?.configKeys.contains(key) == true
    }

    /// #2495 (F3): the shim answers permission prompts itself (it takes auto_allow), so Prosper's island stands down;
    /// offering `config-set` alone does not say so.
    var answersPrompts: Bool { takes("auto_allow") }

    /// Q5: list membership (one fork), never a socket file.
    func isLive(_ key: AgentSessionKey) -> Bool { list(dir: key.dir)?.contains { $0.name == key.name } ?? false }

    /// Q5: `activity_epoch` from `list`.
    func activity(dirs: [String]) -> [AgentSessionKey: TimeInterval] {
        var out: [AgentSessionKey: TimeInterval] = [:]
        for dir in dirs {
            for row in list(dir: dir) ?? [] { out[AgentSessionKey(dir: dir, name: row.name)] = TimeInterval(max(0, row.activityEpoch)) }
        }
        return out
    }
}

/// The one shared current backend: Settings › Agent Sessions › "dch shim" (Q1): empty is the bundled dch, a set and
/// trusted path is a dch shim.
enum SessionBackends {
    /// Test seam: stands in for `EngineSettings.current.sessionBackendPath`; nil reads it.
    nonisolated(unsafe) static var pathOverride: String?

    /// The bundled dch's resolution (Contents/Resources/dch, then the fallbacks DchCommand always had).
    /// #2639: the bundled copy is the engine host's ToolLocator.dch.
    static var bundledPath: String {
        let candidates = [
            EngineHost.current.tools.dch?.path,
            "/opt/homebrew/bin/dch",
            "\(NSHomeDirectory())/personal/dch/dch",
            "/usr/local/bin/dch",
        ].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "dch"
    }

    /// Why a set path is not used (and the bundled dch is), or nil when it is usable or empty.
    /// The control-candidate search's own trust rule (DchCommand.trusted): an absolute path to a regular executable
    /// whose file and directory are owned by you or root and not group- or world-writable.
    static func refusal(_ raw: String, home: String = NSHomeDirectory()) -> String? {
        let p = raw.trimmingCharacters(in: .whitespaces)
        guard !p.isEmpty else { return nil }
        guard p.hasPrefix("/") else { return "Not an absolute path; using the bundled dch." }
        var st = stat()
        guard stat(p, &st) == 0 else { return "No such file; using the bundled dch." }
        guard FileManager.default.isExecutableFile(atPath: p), st.st_mode & S_IFMT == S_IFREG else {
            return "Not an executable file; using the bundled dch."
        }
        guard !DchCommand.trusted([p], home: home).isEmpty else {
            return "Must be owned by you or root and not writable by others; using the bundled dch."
        }
        return nil
    }

    /// The configured path when it passes `refusal`; nil: the bundled dch.
    static var configuredPath: String? {
        let p = (pathOverride ?? EngineSettings.current.sessionBackendPath).trimmingCharacters(in: .whitespaces)
        return p.isEmpty || refusal(p) != nil ? nil : p
    }

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var map: [String: (mtime: TimeInterval, info: BackendInfo?)] = [:]
        /// Paths whose probe was started from main and has not landed: never a second one.
        var pending: Set<String> = []
    }
    private static let cache = Cache()

    /// `<shim> info`, bounded at the island's 4 s; nil for an error, no JSON or a timeout.
    static func handshake(_ path: String) -> BackendInfo? {
        let env = AgentIsland.listEnv(dir: DchCommand.defaultSocketDir)
        guard let out = DchCommand.bounded(DchCommand.islandTimeout, { onPid, onExit in
            DchCommand.runCapturingBoth(args: ["info"], env: env, path: path, onPid: onPid, onExit: onExit)
        }), out.status == 0 else { return nil }
        return BackendInfo.parse(out.out)
    }

    /// The dch shim at `path` (a configured one), its handshake probed once per path and mtime. On main a miss is not
    /// probed there (the 4 s bound must never hold main): the shim offers only the required verbs until the probe lands.
    /// A shim that does not answer `info` keeps the required verbs only; a newer interface major is refused: the
    /// bundled dch.
    static func backend(at path: String, probe: @escaping @Sendable (String) -> BackendInfo? = { handshake($0) }) -> any SessionBackend {
        let m = AgentDirScanner.mtime(path) ?? 0
        let hit = cache.lock.withLock { cache.map[path] }.flatMap { $0.mtime == m ? $0 : nil }
        let info: BackendInfo?
        if let hit { info = hit.info } else if Thread.isMainThread {
            if cache.lock.withLock({ cache.pending.insert(path).inserted }) {
                let probe = probe
                DispatchQueue.global(qos: .utility).async {
                    let i = probe(path)
                    cache.lock.withLock { cache.map[path] = (m, i); _ = cache.pending.remove(path) }
                }
            }
            return DchShimBackend(path: path, handshake: nil)
        } else {
            info = probe(path)
            cache.lock.withLock { cache.map[path] = (m, info) }
        }
        if let info, info.interface.first != BackendInfo.major { return DchBackend(path: bundledPath) }
        return DchShimBackend(path: path, handshake: info)
    }

    /// The shared current backend: the bundled dch for the empty setting (or a refused one), else the dch shim.
    static var current: any SessionBackend {
        guard let p = configuredPath else { return DchBackend(path: bundledPath) }
        return backend(at: p)
    }

    /// Q1: outer nil when no dch shim is in use (the control-candidate search runs as before); `.some(nil)` for a dch
    /// shim: no dch control binary, so every dch version gate refuses; #2495: the shim's own verbs gate its actions.
    static func controlBinary() -> DchCommand.Binary?? {
        guard configuredPath != nil, !current.isDefault else { return nil }
        return .some(nil)
    }

    /// #2494: the dch shim in use, or nil for the bundled dch: every core call site keeps its dch branch byte-identical
    /// and takes the shim's uniform form only when this is set. Never probes on main (backend(at:)).
    static var shim: DchShimBackend? { configuredPath.flatMap { backend(at: $0) as? DchShimBackend } }

    /// Q4: the binary the phone's raw ctl (dch argv) runs: `dch` with no shim, the shim itself when its `info` names a
    /// `compat_dch` (it forwards dch's argv), else nil (ctl and ctl-cancel are not offered, a 0x30 is refused).
    static func ctlPath(dch: String, shim: DchShimBackend? = shim) -> String? {
        guard let shim else { return dch }
        return shim.handshake?.compatDch != nil ? shim.path : nil
    }

    /// Tests: forget every handshake.
    static func resetCache() { cache.lock.withLock { cache.map = [:]; cache.pending = [] } }
}
