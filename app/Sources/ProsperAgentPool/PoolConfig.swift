import CCPoolKeeperCore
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
    /// #2700 (2.6 (c), section 3 step 8): the bundle identifier the port keeper admits as its peer (it hands its socket only
    /// to an app signed as this, by its own team: PortKeeper.appIdentifier). nil, or one that is not the keeper's: the
    /// host runs without a keeper (no spawn, no fetch, no exit).
    package var keeperPeerIdentity: String?
    /// #2700 (OQ-251): a non-Prosper host's pool. A ccpool proxy that answers on the port gets its new sessions (it binds
    /// nothing), and while the host is a follower of the owner lock it never binds (it hands over to Prosper.app's pool).
    /// false (Prosper): a ccpool holder only shows as held, as before.
    package var clientMode: Bool

    package init(directory: URL, port: UInt16, keychainService: String, keeperPath: String, launcherPath: String?,
                 keeperPeerIdentity: String? = nil, clientMode: Bool = false) {
        self.directory = directory
        self.port = port
        self.keychainService = keychainService
        self.keeperPath = keeperPath
        self.launcherPath = launcherPath
        self.keeperPeerIdentity = keeperPeerIdentity
        self.clientMode = clientMode
    }

    /// The identity today's port keeper admits (PortKeeper.appIdentifier), for a host that does not import the keeper.
    package static let keeperAppIdentifier: String = PortKeeper.appIdentifier
}
