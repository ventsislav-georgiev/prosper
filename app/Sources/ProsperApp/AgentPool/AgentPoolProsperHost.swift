import Foundation
import ProsperEngineKernel

/// #2644 (docs/prosper-as-library.md section 3 step 8): what Prosper hands its account pool. The pool component hard-codes
/// no folder, port, Keychain service or tool path; these are Prosper's, unchanged byte for byte.
extension PoolConfig {
    /// Prosper's pool: ~/Library/Application Support/Prosper/agentpool, port 8790, the eu.illegible.prosper.ccpool
    /// Keychain service, Contents/MacOS/CCPoolKeeper and the bundled extension's ccpool/bin/ccpool-launch.
    static func prosper(host: EngineHost = .current) -> PoolConfig {
        // #2639: the keeper and the launcher come from the engine host's tools (the app bundle's copies).
        let tools = host.tools
        let keeperExe = tools.poolKeeper.path
        return PoolConfig(directory: AgentPoolStore.directory(storageRoot: host.storageRoot), port: Self.prosperPort,
                          keychainService: Self.prosperKeychainService, keeperPath: keeperExe,
                          launcherPath: tools.poolLauncher?.path)
    }

    static let prosperPort: UInt16 = 8790
    static let prosperKeychainService = "eu.illegible.prosper.ccpool"
}

extension AgentPoolStore {
    /// Production default: ~/Library/Application Support/Prosper/agentpool (#2012: AgentPoolMigration moved the ccpool folder here).
    /// #2639: below the engine host's storage root.
    static var defaultDirectory: URL { directory(storageRoot: EngineHost.current.storageRoot) }

    static func directory(storageRoot: URL) -> URL {
        storageRoot.appendingPathComponent("agentpool", isDirectory: true)
    }
}

extension AgentPoolRuntime {
    /// #2644: Prosper's launch wiring, before the first live push: the pool Prosper builds, host.ccpool.status()'s
    /// source, and Sparkle's relaunch notice (an update's relaunch keeps the port).
    static func installProsper() {
        productionConfig = { PoolConfig.prosper() }
        statusSink = { ExtensionPoolStatus.source = $0 }
        relaunchNotification = LiveStatusPublisher.updateWillRelaunch
    }
}
