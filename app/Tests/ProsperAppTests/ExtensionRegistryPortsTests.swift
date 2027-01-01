@testable import ProsperExtensions
import ProsperEngineKernel
import XCTest
@testable import ProsperApp

// #2732 (engine step 14, phase 5): ExtensionRegistry's app ties are ports with inert defaults (ExtensionRegistry.swift);
// AppDelegate sets Prosper's values (ExtensionRegistry+App.swift) at launch. The test bundle runs as the app does: the
// same values go in from a module initializer, before any test and under any --filter (as ScratchDefaults' observer).
#if compiler(>=6.4)
@used @section("__DATA,__mod_init_func")
private let installProsperRegistryPorts: @convention(c) () -> Void = {
    MainActor.assumeIsolated {
        ExtensionRegistry.modeBIdentity = ExtensionRegistry.prosperModeBIdentity
        ExtensionRegistry.ledgerPathStore = ExtensionRegistry.prosperLedgerPathStore
        ExtensionRegistry.onSystemUsage = ExtensionRegistry.prosperSystemUsage
        ExtensionRegistry.onXrefContributions = ExtensionRegistry.prosperXrefContributions
        ExtensionRegistry.installProsperCorePorts()   // #2733
    }
}
#endif

// #2733: the core's init has no `services:` default in ProsperExtensions (the app passes LiveExtensionHostServices.shared
// at its two call sites). The rows written against the old default build their registries through this test-bundle
// init, which passes the same services the app does; a row that wants a host's services passes `services:` itself.
extension ExtensionRegistry {
    @MainActor
    convenience init(systemDir: URL? = nil, userDir: URL = ExtensionRegistry.defaultUserDir,
                     hostVersion: String = ExtensionRegistry.inertHostVersion, defaults: UserDefaults = AppDefaults.store,
                     callTimeout: TimeInterval = ExtensionHost.defaultCallTimeout) {
        self.init(systemDir: systemDir, userDir: userDir, hostVersion: hostVersion, defaults: defaults,
                  services: LiveExtensionHostServices.shared, callTimeout: callTimeout)
    }
}

@MainActor
final class ExtensionRegistryPortsTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let sources = appDir.appendingPathComponent("Sources/ProsperApp", isDirectory: true)

    /// Comments and string literals out (as LedgerTargetTests), so a doc line naming a type is not a use.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    private static func source(_ path: String) throws -> String {
        code(try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8))
    }

    /// The phase-6 allowlist, one phase early: the core names no AppKit, ManagedConfig, Kit, Theme, X-ray, Analytics or
    /// mode (b) type and imports no AppKit. ManagedConfigOwner is ProsperExtensions' and allowed.
    func testTheRegistryCoreNamesNoAppType() throws {
        let text = try Self.source("../ProsperExtensions/ExtensionRegistry.swift")   // #2733: the core's home
        XCTAssertTrue(text.contains("final class ExtensionRegistry"), "the guard read the core")
        let imports = ImportScan.modules(in: text)
        XCTAssertTrue(imports.contains("ProsperEngineKernel"), "the imports were read")
        XCTAssertFalse(imports.contains("AppKit"), "the core imports no AppKit")
        XCTAssertFalse(imports.contains("SwiftUI"), "the core imports no SwiftUI")
        let names = text.matches(of: /\b(NS(?:Alert|Application|App|Workspace|Window|View|Menu|Image)|ManagedConfig(?:Refresh|Provider|Piece|Paths|RefusalReason|Lua)?|Kit[A-Z]\w*|Theme[A-Z]\w*|Xray\w*|Analytics\w*|ModeB\w*)\b/.wordBoundaryKind(.simple))
            .map { String($0.1) }
        XCTAssertEqual(names, [], "the app types stay in ExtensionRegistry+App/+Market/+Themes.swift")
    }

    /// The three files the ties moved to hold them: the guard above passes on the move, not on a deletion.
    func testTheMovedTiesLiveInTheThreeAppFiles() throws {
        let app = try Self.source("Extensions/ExtensionRegistry+App.swift")
        for needle in ["static func newPermissionsAlert", "static func removeManagedPieces", "func modeBRecords",
                       "static var bundledSystemDir", "static var bundleVersion", "extension ModeBIdentityStore: ExtensionNativeIdentities",
                       "extension ManagedConfigProvider: ExtensionManagedConfig"] {
            XCTAssertTrue(app.contains(needle), needle)
        }
        XCTAssertTrue(try Self.source("Extensions/ExtensionRegistry+Themes.swift").contains("func contributedThemes()"))
        let market = try Self.source("Extensions/ExtensionRegistry+Market.swift")
        for needle in ["func installFromMarket", "func prepareFromMarket", "private func recheckKitListing", "struct PreparedMarketInstall"] {
            XCTAssertTrue(market.contains(needle), needle)
        }
    }

    // MARK: AppDelegate sets each port (a mutant removes one assignment; its row fails)

    private func appDelegate() throws -> String { try Self.source("AppDelegate.swift") }

    /// The assignment is in AppDelegate's code and comes before the registry's first discover.
    private func assertSetBeforeDiscover(_ line: String, file: StaticString = #filePath, lineNo: UInt = #line) throws {
        let text = try appDelegate()
        let set = try XCTUnwrap(text.range(of: line), "AppDelegate sets \(line)", file: file, line: lineNo)
        let discover = try XCTUnwrap(text.range(of: "extensions.discover()"), file: file, line: lineNo)
        XCTAssertTrue(set.lowerBound < discover.lowerBound, "\(line) is set before the first discover", file: file, line: lineNo)
    }

    func testAppDelegateSetsTheModeBIdentityPort() throws {
        try assertSetBeforeDiscover("ExtensionRegistry.modeBIdentity = ExtensionRegistry.prosperModeBIdentity")
    }

    func testAppDelegateSetsTheLedgerPathStorePort() throws {
        try assertSetBeforeDiscover("ExtensionRegistry.ledgerPathStore = ExtensionRegistry.prosperLedgerPathStore")
    }

    func testAppDelegateSetsTheSystemUsagePort() throws {
        try assertSetBeforeDiscover("ExtensionRegistry.onSystemUsage = ExtensionRegistry.prosperSystemUsage")
    }

    func testAppDelegateSetsTheXrefContributionsPort() throws {
        try assertSetBeforeDiscover("ExtensionRegistry.onXrefContributions = ExtensionRegistry.prosperXrefContributions")
    }

    func testAppDelegateSetsTheNewPermissionsReview() throws {
        try assertSetBeforeDiscover("extensions.reviewNewPermissions = { ExtensionRegistry.newPermissionsAlert(title: $0, added: $1) }")
    }

    /// #2733: AppDelegate installs the core's ports before the first discover, and installProsperCorePorts assigns
    /// every one of them by name (a mutant removes one assignment; this row fails).
    func testAppDelegateInstallsTheCorePortsAndEachIsAssigned() throws {
        try assertSetBeforeDiscover("ExtensionRegistry.installProsperCorePorts()")
        let app = try Self.source("Extensions/ExtensionRegistry+App.swift")
        let start = try XCTUnwrap(app.range(of: "static func installProsperCorePorts() {"), "the installer")
        let end = try XCTUnwrap(app.range(of: "\n    }\n", range: start.upperBound..<app.endIndex), "its end")
        let body = String(app[start.upperBound..<end.lowerBound])
        for port in ["ExtensionInstallID.isValidKitID", "fallbackSearchID", "snippetsID", "luaFeedEvents",
                     "removeHiddenMembers", "viewWarnings", "onHelperDeclared", "marketUpdate", "releaseWorkFolder",
                     "liveRemoteFetch", "liveMarketFetch", "liveMarketDetail", "liveMarketIndex", "remoteArtifactCap",
                     "installerRefusal"] {
            XCTAssertTrue(body.contains("\n        \(port) = "), "installProsperCorePorts sets \(port)")
        }
    }

    // MARK: QA q1854 n2 row 3: XrefRuleMemo's miss path

    /// The memo answers its stored rules only to the registry they are for, at its rulesVersion; another registry (one
    /// with no stored rules and no xrefs) misses and answers its own compile, empty, and that is stored in turn.
    func testXrefRuleMemoMissAnswersTheAskingRegistrysOwnRules() throws {
        let suite = scratchDefaults("xrefmemo")
        let first = ExtensionRegistry(systemDir: nil, userDir: tempDir("xrefmemo-a"), defaults: suite)
        let other = ExtensionRegistry(systemDir: nil, userDir: tempDir("xrefmemo-b"), defaults: suite)
        let rule = XrayExtensionRule(extensionID: "com.example.kit", id: "r", template: "ACME-{n}", label: "r",
                                     inCode: .never, handler: nil, timeout: 3, pieces: try XrayExtensionRefs.pieces("ACME-{n}"))
        let memo = XrefRuleMemo()
        memo.store(first, [rule])
        XCTAssertEqual(memo.rules(first), [rule], "a hit answers the stored rules")
        XCTAssertEqual(memo.rules(other), [], "a registry with no stored rules answers empty")
        XCTAssertEqual(memo.rules(first), [], "the miss stored the other's; the first is compiled again")
    }

    func testAppDelegatePassesTheBundledFolderAndVersion() throws {
        let text = try appDelegate()
        XCTAssertTrue(text.contains("ExtensionRegistry(systemDir: ExtensionRegistry.bundledSystemDir,"), "the bundled folder")
        XCTAssertTrue(text.contains("hostVersion: ExtensionRegistry.bundleVersion,"), "the bundle version")
        // #2733: the core has no services default; Prosper passes its own.
        XCTAssertTrue(text.contains("services: LiveExtensionHostServices.shared, callTimeout: 60)"), "the app's services")
    }

    func testAppDelegateSetsTheManagedConfigPort() throws {
        XCTAssertTrue(try appDelegate().contains("extensions.managedConfig = ManagedConfigProvider.live"))
    }

    // MARK: the inert defaults a host lives with

    func testTheInertDefaultsDoNothing() {
        let none = NoNativeIdentities()
        XCTAssertTrue(none.nativeRequested("com.example.app") == nil)
        XCTAssertTrue(none.nativeHelper("com.example.app") == nil)
        XCTAssertFalse(ExtensionRegistry.declineNewPermissions("Example", ["shell"]), "the review declines")
        XCTAssertEqual(ExtensionRegistry.inertHostVersion, "2.0.0")
    }

    /// A registry with no host values: no bundled folder, the inert version, the review declining, no managed config.
    func testARegistryWithoutHostValuesIsInert() {
        let dir = tempDir("registry-ports")
        defer { try? FileManager.default.removeItem(at: dir) }
        let reg = ExtensionRegistry(userDir: dir, defaults: scratchDefaults("registry-ports"))
        reg.discover()
        XCTAssertEqual(reg.records.count, 0, "no bundled folder: nothing seeded or found")
        XCTAssertEqual(reg.hostVersion, ExtensionRegistry.inertHostVersion)
        XCTAssertFalse(reg.reviewNewPermissions("Example", ["shell"]))
        XCTAssertTrue(reg.managedConfig == nil)
    }

    /// Prosper's mode (b) port: the app's defaults get the shared store, other defaults one of their own (as grantStore).
    func testProsperModeBIdentityPicksTheSharedStoreOnlyForTheAppDefaults() {
        XCTAssertTrue(ExtensionRegistry.prosperModeBIdentity(Preferences.defaults) === ModeBIdentityStore.shared)
        let store = scratchDefaults("registry-ports")
        XCTAssertFalse(ExtensionRegistry.prosperModeBIdentity(store) === ModeBIdentityStore.shared)
        XCTAssertTrue(ExtensionRegistry.prosperLedgerPathStore(Preferences.defaults) === ExtensionLedgerPaths.shared)
        XCTAssertFalse(ExtensionRegistry.prosperLedgerPathStore(store) === ExtensionLedgerPaths.shared)
    }
}
