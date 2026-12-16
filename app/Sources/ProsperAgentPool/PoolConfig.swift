import Foundation

/// #2644 (docs/prosper-as-library.md 2.2, section 3 step 8): where a host's account pool lives. The pool hard-codes none
/// of these: AgentPoolRuntime.production(_:) builds from the one its host hands it (Prosper: PoolConfig.prosper(), in the
/// app). A library host gives its own folder, port and Keychain service, so it never shares Prosper's pool.
package struct PoolConfig: Sendable, Equatable {
    /// The pool's folder: state.json, the usage records, codex-login/ and keeper/ below it.
    package var directory: URL
    /// The proxy's loopback port.
    package var port: UInt16
    /// The Keychain service of the account tokens (generic-password items in the data-protection keychain).
    package var keychainService: String
    /// The port keeper executable (CCPoolKeeper) the pool spawns detached.
    package var keeperPath: String
    /// The shipped ccpool-launch; nil when the host has none (the pane then names bin/ccpool-launch relatively).
    package var launcherPath: String?

    package init(directory: URL, port: UInt16, keychainService: String, keeperPath: String, launcherPath: String?) {
        self.directory = directory
        self.port = port
        self.keychainService = keychainService
        self.keeperPath = keeperPath
        self.launcherPath = launcherPath
    }
}
