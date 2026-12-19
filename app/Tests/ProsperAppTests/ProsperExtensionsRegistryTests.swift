import Foundation
import ProsperEngineKernel
import ProsperExtensionKit
import XCTest
@testable import ProsperExtensions

/// #2733 (docs/prosper-as-library.md section 3 step 14, phase 6): the registry core is ProsperExtensions'. A host
/// builds one over its own folder, a scratch suite and the engine's services, with no ProsperApp symbol: this file
/// imports no ProsperApp. The test bundle's module initializer sets Prosper's ports (ExtensionRegistryPortsTests.swift),
/// so every row here saves the ports, puts them back to inert (ExtensionRegistry.resetPortsToInert) and restores them
/// in a defer. Every folder is a tempDir(), every store a scratch suite.
@MainActor
final class ProsperExtensionsRegistryTests: XCTestCase {
    private static let hostID = "com.example.host"
    private static let systemID = "com.example.sysfx"

    private static func manifest(id: String, command: String?) -> String {
        """
        [extension]
        id = "\(id)"
        name = "\(id.split(separator: ".").last ?? "fx")"
        title = "Registry Fixture"
        description = "Test fixture"
        version = "1.0.0"
        author = "example"

        [extension.host]
        min_version = "2.0.0"
        api_level = 1

        [extension.entry]
        main = "init.lua"
        """ + (command.map { "\n\n[[contributes.commands]]\nid = \"\($0)\"\ntitle = \"Echo\"\nmode = \"no-view\"\n" } ?? "")
    }

    /// One extension folder `<root>/<id>` (extension.toml and init.lua); returns it.
    @discardableResult
    private func writeExtension(in root: URL, id: String, command: String? = nil, lua: String = "return {}") throws -> URL {
        let dir = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.manifest(id: id, command: command)
            .write(to: dir.appendingPathComponent(ExtensionLoader.manifestFileName), atomically: true, encoding: .utf8)
        try lua.write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        return dir
    }

    // MARK: A host's registry (plan phase 6)

    /// A host discovers its one extension, disables it (the managed config forgets what it declared, QA q1854 n2
    /// row 1) and enables it again (nothing more is forgotten), on its own folder, suite and services.
    func testAHostDiscoversDisablesAndEnablesWithNoAppType() throws {
        let ports = CorePorts()
        defer { ports.restore() }
        ExtensionRegistry.resetPortsToInert()

        let user = tempDir("reghost")
        try writeExtension(in: user, id: Self.hostID)
        let suite = scratchDefaults("reghost")
        let registry = ExtensionRegistry(systemDir: nil, userDir: user, defaults: suite,
                                         services: EngineExtensionHostServices(defaults: suite))
        let config = RecordingManagedConfig()
        registry.managedConfig = config
        registry.discover()
        XCTAssertEqual(registry.records.count, 1, "the host's one extension")
        XCTAssertEqual(registry.records.first?.id, Self.hostID)
        XCTAssertTrue(registry.record(id: Self.hostID)?.enabled == true, "on by default")

        try registry.setEnabled(false, id: Self.hostID)
        XCTAssertTrue(registry.record(id: Self.hostID)?.enabled == false, "disabled")
        XCTAssertEqual(config.forgotten, [Self.hostID], "a disabled extension declares nothing")

        try registry.setEnabled(true, id: Self.hostID)
        XCTAssertTrue(registry.record(id: Self.hostID)?.enabled == true, "enabled again")
        XCTAssertEqual(config.forgotten, [Self.hostID], "an enable forgets nothing")
        XCTAssertThrowsError(try registry.setEnabled(false, id: "com.example.missing"), "an unknown id")
    }

    // MARK: The inert ports

    /// Every port's inert value, as #2732 and #2733 list them: no added apps, no ledger paths, no kit id passes, no
    /// per-keystroke ids, no feed events, nothing swept or released, every download throws, every lookup answers nil,
    /// no cap, no installer refusal, no view warnings, no helper revoked, a market update throws. onSystemUsage and
    /// onXrefContributions are no-ops (called here; they have nothing to observe).
    func testEveryPortResetsToItsInertValue() async throws {
        let ports = CorePorts()
        defer { ports.restore() }
        ExtensionRegistry.resetPortsToInert()

        let suite = scratchDefaults("reginert")
        XCTAssertTrue(ExtensionRegistry.modeBIdentity(suite) is NoNativeIdentities, "modeBIdentity")
        XCTAssertTrue(ExtensionRegistry.ledgerPathStore(suite) is NoLedgerPathClearing, "ledgerPathStore")
        ExtensionRegistry.onSystemUsage(Self.systemID)
        XCTAssertFalse(ExtensionInstallID.isValidKitID("com.example.kit"), "isValidKitID: none passes")
        XCTAssertTrue(ExtensionRegistry.fallbackSearchID == nil, "fallbackSearchID")
        XCTAssertTrue(ExtensionRegistry.snippetsID == nil, "snippetsID")
        XCTAssertTrue(ExtensionRegistry.luaFeedEvents([]).isEmpty, "luaFeedEvents")

        let root = tempDir("reginert")
        let dir = try writeExtension(in: root, id: Self.hostID)
        let hidden = dir.appendingPathComponent(".hidden")
        try "x".write(to: hidden, atomically: true, encoding: .utf8)
        try ExtensionRegistry.removeHiddenMembers(dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hidden.path), "removeHiddenMembers keeps it")
        ExtensionRegistry.releaseWorkFolder(dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path), "releaseWorkFolder keeps it")

        do {
            _ = try await ExtensionRegistry.liveRemoteFetch("https://example.com/fx.zip", nil)
            XCTFail("liveRemoteFetch fetches nothing")
        } catch { XCTAssertEqual((error as? URLError)?.code, .unsupportedURL, "liveRemoteFetch") }
        do {
            _ = try await ExtensionRegistry.liveMarketFetch(Self.hostID, "1.0.0")
            XCTFail("liveMarketFetch fetches nothing")
        } catch { XCTAssertEqual((error as? URLError)?.code, .unsupportedURL, "liveMarketFetch") }
        let detail = await ExtensionRegistry.liveMarketDetail(Self.hostID)
        XCTAssertTrue(detail == nil, "liveMarketDetail")
        let index = await ExtensionRegistry.liveMarketIndex()
        XCTAssertTrue(index == nil, "liveMarketIndex")
        XCTAssertTrue(ExtensionRegistry.remoteArtifactCap == nil, "remoteArtifactCap")
        XCTAssertFalse(ExtensionRegistry.installerRefusal(URLError(.badURL)), "installerRefusal")

        let loaded = try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "2.0.0")
        XCTAssertEqual(ExtensionRegistry.viewWarnings(loaded), [], "viewWarnings")
        let registry = ExtensionRegistry(systemDir: nil, userDir: root, defaults: suite,
                                         services: EngineExtensionHostServices(defaults: suite))
        ExtensionRegistry.onXrefContributions(registry, [])
        XCTAssertFalse(ExtensionRegistry.onHelperDeclared(registry, Self.hostID, "/Users/example/helper"), "onHelperDeclared")
        do {
            try await ExtensionRegistry.marketUpdate(registry, Self.hostID, "1.0.0", false, nil)
            XCTFail("marketUpdate installs nothing")
        } catch { XCTAssertEqual((error as? URLError)?.code, .unsupportedURL, "marketUpdate") }
    }

    // MARK: QA q1854 n2 row 2: a system command's result counts a use

    /// A system extension's command that returns a result calls onSystemUsage with its id, on the main VM
    /// (invokeSync) and on the off-main lane (invokeAsync); a declined call (nil) counts nothing.
    func testASystemCommandResultCallsOnSystemUsage() async throws {
        let ports = CorePorts()
        defer { ports.restore() }
        ExtensionRegistry.resetPortsToInert()
        let seen = SeenIDs()
        ExtensionRegistry.onSystemUsage = { seen.ids.append($0) }

        let system = tempDir("regsys")
        try writeExtension(in: system, id: Self.systemID, command: "sysfx.echo", lua: """
        function sysfx_echo(q) if q == "" then return nil end return "echo:" .. q end
        """)
        let suite = scratchDefaults("regsys")
        let registry = ExtensionRegistry(systemDir: system, userDir: tempDir("regsysuser"), defaults: suite,
                                         services: EngineExtensionHostServices(defaults: suite))
        registry.discover()
        XCTAssertTrue(registry.record(id: Self.systemID)?.isSystem == true, "a system record")

        XCTAssertEqual(registry.invokeSync(commandID: "sysfx.echo", query: "a"), "echo:a")
        XCTAssertEqual(seen.ids, [Self.systemID], "the main VM's result counts")
        XCTAssertTrue(registry.invokeSync(commandID: "sysfx.echo", query: "") == nil)
        XCTAssertEqual(seen.ids, [Self.systemID], "a declined call counts nothing")

        let viaLane = await registry.invokeAsync(commandID: "sysfx.echo", query: "b")
        XCTAssertEqual(viaLane, "echo:b")
        XCTAssertEqual(seen.ids, [Self.systemID, Self.systemID], "the lane's result counts")
    }
}

/// Every port #2732 and #2733 added, as they were; `restore()` puts them back (the module initializer's values).
@MainActor
private struct CorePorts {
    let modeBIdentity = ExtensionRegistry.modeBIdentity
    let ledgerPathStore = ExtensionRegistry.ledgerPathStore
    let onSystemUsage = ExtensionRegistry.onSystemUsage
    let onXrefContributions = ExtensionRegistry.onXrefContributions
    let isValidKitID = ExtensionInstallID.isValidKitID
    let fallbackSearchID = ExtensionRegistry.fallbackSearchID
    let snippetsID = ExtensionRegistry.snippetsID
    let luaFeedEvents = ExtensionRegistry.luaFeedEvents
    let removeHiddenMembers = ExtensionRegistry.removeHiddenMembers
    let releaseWorkFolder = ExtensionRegistry.releaseWorkFolder
    let liveRemoteFetch = ExtensionRegistry.liveRemoteFetch
    let liveMarketFetch = ExtensionRegistry.liveMarketFetch
    let liveMarketDetail = ExtensionRegistry.liveMarketDetail
    let liveMarketIndex = ExtensionRegistry.liveMarketIndex
    let remoteArtifactCap = ExtensionRegistry.remoteArtifactCap
    let installerRefusal = ExtensionRegistry.installerRefusal
    let viewWarnings = ExtensionRegistry.viewWarnings
    let onHelperDeclared = ExtensionRegistry.onHelperDeclared
    let marketUpdate = ExtensionRegistry.marketUpdate

    func restore() {
        ExtensionRegistry.modeBIdentity = modeBIdentity
        ExtensionRegistry.ledgerPathStore = ledgerPathStore
        ExtensionRegistry.onSystemUsage = onSystemUsage
        ExtensionRegistry.onXrefContributions = onXrefContributions
        ExtensionInstallID.isValidKitID = isValidKitID
        ExtensionRegistry.fallbackSearchID = fallbackSearchID
        ExtensionRegistry.snippetsID = snippetsID
        ExtensionRegistry.luaFeedEvents = luaFeedEvents
        ExtensionRegistry.removeHiddenMembers = removeHiddenMembers
        ExtensionRegistry.releaseWorkFolder = releaseWorkFolder
        ExtensionRegistry.liveRemoteFetch = liveRemoteFetch
        ExtensionRegistry.liveMarketFetch = liveMarketFetch
        ExtensionRegistry.liveMarketDetail = liveMarketDetail
        ExtensionRegistry.liveMarketIndex = liveMarketIndex
        ExtensionRegistry.remoteArtifactCap = remoteArtifactCap
        ExtensionRegistry.installerRefusal = installerRefusal
        ExtensionRegistry.viewWarnings = viewWarnings
        ExtensionRegistry.onHelperDeclared = onHelperDeclared
        ExtensionRegistry.marketUpdate = marketUpdate
    }
}

/// The ids onSystemUsage was called with (always on main: invokeSync, and invokeAsync after its await).
private final class SeenIDs {
    var ids: [String] = []
}

/// A managed config that records what it is told to forget and changes nothing.
private final class RecordingManagedConfig: ExtensionManagedConfig {
    private(set) var forgotten: [String] = []
    func removePieces(owner: ManagedConfigOwner, extensionID: String, passDeclared: Bool) async -> (stop: String?, left: String?) {
        (nil, nil)
    }
    func forgetDeclared(_ extensionID: String) { forgotten.append(extensionID) }
    func rescan() {}
}
