import ProsperExtensions
import Foundation
import Security
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool
import ProsperEngineKernel

/// #2644 (docs/prosper-as-library.md 2.2, section 3 step 8): the pool builds from a PoolConfig its host hands it, and
/// reaches the app only through seams that are inert until Prosper's installProsper() sets them at launch. Every row
/// that sets a seam saves and restores it. No runtime is built, no Keychain item read, no port bound.
@MainActor
final class AgentPoolConfigTests: XCTestCase {
    private static let sourcesDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp")

    private func source(_ path: String) throws -> String {
        try String(contentsOf: Self.sourcesDir.appendingPathComponent(path), encoding: .utf8)
    }

    /// Prosper's config is today's values: the agentpool folder below the host's storage root, the production port, the
    /// ccpool Keychain service and the host's keeper and launcher.
    func testProsperConfigIsTodaysValues() {
        var tools = EngineHost.current.tools
        tools.poolKeeper = URL(fileURLWithPath: "/Users/example/Prosper.app/Contents/MacOS/CCPoolKeeper")
        tools.poolLauncher = URL(fileURLWithPath: "/Users/example/ext/ccpool/bin/ccpool-launch")
        let root = URL(fileURLWithPath: "/Users/example/Library/Application Support/Prosper", isDirectory: true)
        let cfg = PoolConfig.prosper(host: EngineHost(storageRoot: root, tools: tools))
        XCTAssertEqual(cfg.directory, root.appendingPathComponent("agentpool", isDirectory: true))
        XCTAssertEqual(cfg.port, AgentPoolService.defaultPort)
        XCTAssertEqual(cfg.keychainService, "eu.illegible.prosper.ccpool")
        XCTAssertEqual(cfg.keeperPath, "/Users/example/Prosper.app/Contents/MacOS/CCPoolKeeper")
        XCTAssertEqual(cfg.launcherPath, "/Users/example/ext/ccpool/bin/ccpool-launch")
        tools.poolLauncher = nil
        XCTAssertTrue(PoolConfig.prosper(host: EngineHost(storageRoot: root, tools: tools)).launcherPath == nil)
        XCTAssertEqual(AgentPoolStore.defaultDirectory, AgentPoolStore.directory(storageRoot: EngineHost.current.storageRoot))
    }

    /// The Keychain queries carry the instance's service, not a constant of the pool's.
    func testTheKeychainServiceIsTheConfigs() {
        let secrets = AgentPoolKeychainSecrets(service: "example.pool.service")
        XCTAssertEqual(secrets.baseQuery(id: "id-1")[kSecAttrService as String] as? String, "example.pool.service")
        XCTAssertEqual(secrets.readQuery(id: "id-1")[kSecAttrService as String] as? String, "example.pool.service")
        XCTAssertEqual(secrets.addQuery(id: "id-1", label: "alpha", token: Data("t".utf8))[kSecAttrService as String] as? String,
                       "example.pool.service")
    }

    /// Unset, the seams build nothing, observe nothing and register nothing.
    func testTheSeamsAreInertByDefault() {
        XCTAssertTrue(AgentPoolRuntime.productionConfig() == nil, "no config: no pool is built")
        XCTAssertTrue(AgentPoolRuntime.relaunchNotification == nil)
        XCTAssertTrue(AgentPoolRuntime.production(nil) == nil)
    }

    /// Prosper's launch wiring sets all three (and the pane's folder chooser, #2644 phase B); each is restored after.
    func testInstallProsperSetsTheSeams() {
        let (config, sink, relaunch, source) = (AgentPoolRuntime.productionConfig, AgentPoolRuntime.statusSink,
                                                AgentPoolRuntime.relaunchNotification, ExtensionPoolStatus.source)
        let picker = AgentPoolPaneModel.folderPicker
        defer {
            AgentPoolRuntime.productionConfig = config
            AgentPoolRuntime.statusSink = sink
            AgentPoolRuntime.relaunchNotification = relaunch
            ExtensionPoolStatus.source = source
            AgentPoolPaneModel.folderPicker = picker
        }
        AgentPoolRuntime.installProsper()
        XCTAssertEqual(AgentPoolRuntime.productionConfig(), PoolConfig.prosper())
        XCTAssertEqual(AgentPoolRuntime.relaunchNotification, LiveStatusPublisher.updateWillRelaunch)
        ExtensionPoolStatus.source = nil
        AgentPoolRuntime.statusSink { "{\"example\":true}" }
        XCTAssertEqual(ExtensionPoolStatus.json(), "{\"example\":true}")
        // Under XCTest the config still builds nothing.
        XCTAssertTrue(AgentPoolRuntime.production(AgentPoolRuntime.productionConfig()) == nil)
    }

    /// The pool's own off answer is the host's.
    func testThePoolsOffAnswerIsTheHosts() {
        XCTAssertEqual(AgentPoolService.offJSON, ExtensionPoolStatus.off)
    }

    /// production(_:) builds from the config it is given (it never runs under XCTest, so its wiring is read here), and
    /// AppDelegate installs Prosper's seams before its first live push.
    func testProductionReadsTheConfigAndTheAppInstallsItFirst() throws {
        let runtime = try source("../ProsperAgentPool/AgentPoolRuntime.swift")   // #2644: the ProsperAgentPool target
        for wired in ["guard NSClassFromString(\"XCTestCase\") == nil, let pool else { return nil }", "config.port = pool.port", "pool.directory.appendingPathComponent(\"keeper\", isDirectory: true)",
                      "posixSpawn(executable: pool.keeperPath,", "config.keeper = keeperLink(pool)",
                      "config.clientMode = pool.clientMode", "made.roleChanged(EngineOwnerGate.shared.role)", "AgentPoolKeychainSecrets(service: pool.keychainService)",
                      "launcherPath: pool.launcherPath)", "AgentPoolRuntime(directory: pool.directory,",
                      "if let relaunch = relaunchNotification {", "addObserver(forName: relaunch,",
                      "build: { production(productionConfig()) }", "statusSink(AgentPoolService.statusSource(shared?.service))"] {
            XCTAssertTrue(runtime.contains(wired), wired)
        }
        for gone in ["LiveStatusPublisher", "ExtensionPoolStatus", "EngineHost.current.tools", "defaultDirectory"] {
            XCTAssertFalse(runtime.contains(gone), gone)
        }
        let app = try source("AppDelegate.swift")
        let install = try XCTUnwrap(app.range(of: "AgentPoolRuntime.installProsper()"))
        let push = try XCTUnwrap(app.range(of: "AgentPoolRuntime.setExtensionLive(ccpoolExtLive)"))
        XCTAssertTrue(install.upperBound <= push.lowerBound, "the seams are set before the first push")
    }
}
