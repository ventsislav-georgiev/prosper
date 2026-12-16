import Foundation

/// #2644 (docs/prosper-as-library.md 2.2, section 3 step 8): where a host's account pool lives. The pool hard-codes none
/// of these: AgentPoolRuntime.production(_:) builds from the one its host hands it (Prosper: PoolConfig.prosper(), in the
/// app). A library host gives its own folder, port and Keychain service, so it never shares Prosper's pool.
struct PoolConfig: Sendable, Equatable {
    /// The pool's folder: state.json, the usage records, codex-login/ and keeper/ below it.
    var directory: URL
    /// The proxy's loopback port.
    var port: UInt16
    /// The Keychain service of the account tokens (generic-password items in the data-protection keychain).
    var keychainService: String
    /// The port keeper executable (CCPoolKeeper) the pool spawns detached.
    var keeperPath: String
    /// The shipped ccpool-launch; nil when the host has none (the pane then names bin/ccpool-launch relatively).
    var launcherPath: String?
}
