import Foundation

// #2494 (#2489 step 3a): the session backend interface of docs/session-backend.md, core verbs only. Two backends:
// DchBackend speaks today's dch argv exactly (no behaviour change), DchShimBackend speaks interface 1.0's uniform
// form (`<shim> <verb> [args]`, one JSON value on stdout, `{"error":{"code","message"}}` + exit 1) that a "dch shim"
// for another multiplexer implements. #2495 (3b): history, the actions and config-set in the shim's form (actArgs,
// history, configSet). #2496 (3c): X-ray as the optional `xray` verb (xrayArgs; XrayTabs.gate(_:shim:), routed).
// #2690 (docs/prosper-as-library.md section 3 step 5, phase 5c1): the port is the kernel's, so components meet at it
// without linking each other. A session's key and a list row are the backend's own types (Key, Row): ProsperDCH's
// backends take AgentSessionKey and answer DchListRow. The dch parts of BackendInfo (dch(version:), parse(_:), which
// reads a dch version) and the backends themselves are ProsperDCH's (DchBackends.swift).

/// The `<shim> info` handshake (docs/session-backend.md "Handshake and versioning"); for dch, derived.
package struct BackendInfo: Equatable, Sendable {
    /// `"major.minor"` as two numbers.
    package let interface: [Int]
    package let name: String
    package let version: String
    package let verbs: Set<String>
    /// Q4: a dch shim that also forwards dch's raw argv names the dch version it speaks; nil: none (no phone ctl).
    package let compatDch: [Int]?
    /// #2495 (F3): the `config-set` keys the shim acts on (`config_keys`, parsed like `verbs`; absent: none). Only these are
    /// sent, and Prosper's island stands down on permission prompts only when it lists `auto_allow`.
    package var configKeys: Set<String> = []

    /// #2690: the memberwise init, spelled out for `package` access (same labels, order and default).
    package init(interface: [Int], name: String, version: String, verbs: Set<String>, compatDch: [Int]?,
                 configKeys: Set<String> = []) {
        (self.interface, self.name, self.version, self.verbs, self.compatDch, self.configKeys) =
            (interface, name, version, verbs, compatDch, configKeys)
    }

    /// The interface major Prosper speaks; a backend with a newer major is refused.
    package static let major = 1
    /// Every verb a backend must answer (docs "Required verbs").
    package static let required: Set<String> = ["list", "attach", "create", "kill", "rename", "read", "send", "keys"]

    package func offers(_ verb: String) -> Bool { verbs.contains(verb) }
}

/// A client or stream child Prosper starts itself (attach on its own pty, list-follow on pipes): what to exec.
/// #2707: public (SessionActions.attach gives a host's own terminal one: the program, its argv and its env); the init
/// stays `package`.
public struct BackendSpawn: Equatable, Sendable {
    /// The executable: the host's dch.
    public let path: String
    /// Its arguments, without the program name.
    public let args: [String]
    /// The whole environment the child gets.
    public let env: [String: String]

    package init(path: String, args: [String], env: [String: String]) { (self.path, self.args, self.env) = (path, args, env) }
}

/// `read`'s answer: the screen bytes, the caret as dch's `--cursor` line reports it (stderr), or no mirror (exit 3).
package struct BackendScreen: Equatable, Sendable {
    package let screen: Data
    package let cursor: String?
    package let noMirror: Bool

    package init(screen: Data, cursor: String?, noMirror: Bool) { (self.screen, self.cursor, self.noMirror) = (screen, cursor, noMirror) }
}

/// The core verbs (docs "Step 3 plan", 3a). Every method is synchronous and called off main, as DchCommand's are.
/// #2690: `Key` names one session (ProsperDCH: AgentSessionKey, a socket dir and a name), `Row` is one `list` row
/// (ProsperDCH: DchListRow).
package protocol SessionBackend<Key, Row>: Sendable {
    associatedtype Key: Hashable & Sendable
    associatedtype Row: Sendable
    /// The executable every verb runs.
    var path: String { get }
    /// True only for the bundled dch (no Settings path): the #2378 master move and the control-candidate search run for it alone.
    var isDefault: Bool { get }
    /// True when dch's socket-dir side channels answer isLive and activity; false: `list` answers them (Q5).
    var sideChannels: Bool { get }
    func info() -> BackendInfo?
    func list(dir: String) -> [Row]?
    /// The streamed list's child; nil when the backend does not offer `list-follow`.
    func followList(dir: String) -> BackendSpawn?
    func attach(_ key: Key, create: [String]?, force: Bool, scrollback: Int?) -> BackendSpawn
    func spawn(_ key: Key, argv: [String], group: String?) -> BackendSpawn
    /// true: killed; false: no such session; nil: no answer.
    func kill(_ key: Key) -> Bool?
    /// nil on success, else the line to show.
    func rename(_ key: Key, alias: String) -> String?
    func read(_ key: Key, ansi: Bool, cursor: Bool) -> BackendScreen?
    /// false only for dch's "input dropped" (the program is not reading); a timeout counts as delivered.
    func send(_ key: Key, text: String) -> Bool
    func keys(_ key: Key, _ keys: [String]) -> Bool
    func say(_ key: Key, text: String) -> Data?
    func status(_ key: Key) -> String?
    func isLive(_ key: Key) -> Bool
    /// Each live session of `dirs` with the epoch (s) of its last output.
    func activity(dirs: [String]) -> [Key: TimeInterval]
}

/// Every backend: the verb gate (the bounded call in a session's namespace is ProsperDCH's `run`).
extension SessionBackend {
    package func offers(_ verb: String) -> Bool { info()?.offers(verb) ?? BackendInfo.required.contains(verb) }
}
