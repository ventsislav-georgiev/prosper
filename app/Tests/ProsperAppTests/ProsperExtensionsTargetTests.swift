import Foundation
import ProsperEngineKernel
import LuaRuntime
import ProsperExtensionKit
import XCTest
@testable import ProsperExtensions

/// #2687 (docs/prosper-as-library.md section 3 step 14, phase 1): the extension host's data half without Lua is the
/// ProsperExtensions target: the manifest, the loader, the grants model, the audit log, the TOML guard and KitTOML.
/// BoundedFileRead is in the kernel; ExtensionRecord.grantHolder stays with the registry in ProsperApp. These rows pin
/// where each part lives, the boundary (Foundation, os, the kernel, the kit and TOMLDecoder; no UI or app word;
/// `package` except the host surface #2760 opened), both manifests, and that a host loads an extension folder and checks a grant with
/// no app type. #2730 (phase 3) adds the view, panel node and settings models (the renderers stay in the app) and the
/// PanelLink.open port the app sets at launch. This file imports no ProsperApp. Every folder is a tempDir(), every
/// store a scratch suite.
final class ProsperExtensionsTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let extensionsDir = appDir.appendingPathComponent("Sources/ProsperExtensions", isDirectory: true)

    static let extensionsFiles = ["EngineExtensionHostServices.swift", "ExtensionAuditLog.swift", "ExtensionConfigOps.swift", "ExtensionGrants.swift",
                                  "ExtensionHTTP.swift", "ExtensionHostAPI.swift", "ExtensionHostServicesForwarding.swift", "ExtensionLoader.swift", "ExtensionLuaFeedReading.swift",
                                  "ExtensionManifest.swift", "ExtensionPanelNodes.swift", "ExtensionPrefs.swift", "ExtensionRegistry.swift", "ExtensionSerialChain.swift",
                                  "ExtensionSettingsModel.swift", "ExtensionTakeOwners.swift", "ExtensionView.swift", "KitTOML.swift", "LaneCall.swift",
                                  "ManagedConfigOwner.swift", "MarketListingRefusal.swift", "ScriptJSON.swift", "TOMLGuard.swift", "TimerScheduler.swift"]
    static let movedTypes = ["ExtensionAuditLog", "GrantHolder", "GrantSession", "GrantScope", "GrantEntry",
                             "ExtensionGrantStore", "LoadedExtension", "ExtensionLoadError", "ExtensionLoader",
                             "SemanticVersion", "ExtensionManifest", "ManifestGrants", "ExtensionMeta", "HostRequirement",
                             "KitTOML", "TOMLGuard", "BoundedFileRead",
                             // #2730: the view, panel node and settings models.
                             "PanelSpacing", "PanelTone", "PanelEmphasis", "PanelAxis", "PanelState", "PanelStageState",
                             "PanelBudget", "PanelStack", "PanelText", "PanelValue", "PanelMeta", "PanelHeader", "PanelCard",
                             "PanelSession", "PanelBadge", "PanelStateNode", "PanelStatus", "PanelLink", "PanelEmpty",
                             "PanelDisclosure", "PanelStage", "PanelGate", "PanelButton", "PanelRow", "PanelDetail",
                             "PanelFlow", "PanelNode", "PanelChildren", "PanelSlot", "BoardCell", "BoardNode",
                             "ExtensionPanelTree", "PanelTextContent", "PanelMarkdown", "PanelLinks", "PanelActions",
                             "ExtensionViewNode", "ExtensionAction", "ListNode", "ListItem", "DetailNode", "GridNode",
                             "LoadingNode", "FormNode", "FormFieldKind", "FormField", "ConverterPane", "ConverterNode",
                             "ChartNode", "SettingsUI", "SettingsUISection", "SettingsUIRow", "SettingsUIRecord",
                             "SettingsUIField", "SettingsEvent",
                             // #2731: the Lua tier, its ports, and ShellRunner.Exit as the kernel's ShellExit.
                             "ExtensionPoolStatus", "ExtensionHostServices", "HTTPResponse", "WindowFrame", "ExtensionHost",
                             "TimerScheduler", "TimerStore", "ManagedConfigOwner", "LaneCall", "ExtensionConfigOps",
                             "ExtensionLuaFeedReading", "ExtensionLuaFeedEntry", "ExtensionSerialChain", "ShellExit",
                             // #2746: the engine's working services, the forwarding port, prefs names and host.http.
                             "EngineExtensionHostServices", "ExtensionHostServicesForwarding", "ExtensionPrefs", "ExtensionHTTP",
                             // #2748: the take owners of the main-actor stores (menu bar items, key rules, fs watches).
                             "ExtensionTakeOwners",
                             // #2733: the registry core and its ports.
                             "ExtensionRecord", "ExtensionError", "ExtensionInstallID", "AsyncExtensionRuntimes", "ExtensionRegistry",
                             "ExtensionNativeIdentities", "NoNativeIdentities", "ExtensionManagedConfig", "ExtensionLedgerPathClearing",
                             "NoLedgerPathClearing", "MarketListingRefusal"]

    private func files() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: Self.extensionsDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
    }

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: appDir.appendingPathComponent(path), encoding: .utf8)
    }

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    private static func swiftFiles(_ dir: String) -> [URL] {
        let root = appDir.appendingPathComponent(dir, isDirectory: true)
        return (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
    }

    // MARK: Where each part lives

    /// The six files are in ProsperExtensions, and neither ProsperApp nor ProsperExtensions declares a moved type a
    /// second time (a copy left in the app would compile beside the moved one). BoundedFileRead is declared once, in
    /// the kernel; the registry keeps ExtensionRecord.grantHolder.
    func testThePartsLiveInProsperExtensionsAndTheAppDeclaresNone() throws {
        XCTAssertEqual(try files().map(\.lastPathComponent).sorted(), Self.extensionsFiles)
        let app = Self.swiftFiles("Sources/ProsperApp")
        XCTAssertTrue(app.count > 100, "the guard walked ProsperApp")
        let moved = try Regex("\\b(?:struct|enum|class|actor|protocol|typealias)\\s+(\(Self.movedTypes.joined(separator: "|")))\\b").wordBoundaryKind(.simple)
        var appDecls: [String] = [], homes: [String: [String]] = [:]
        for f in app {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: moved) { appDecls.append("\(f.lastPathComponent): \(text[m.range])") }
        }
        XCTAssertEqual(appDecls, [], "declared once, outside ProsperApp")
        for f in try files() + Self.swiftFiles("Sources/ProsperEngineKernel") {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for m in text.matches(of: moved) {
                homes[f.lastPathComponent, default: []].append(String(text[m.range].split(separator: " ").last ?? ""))
            }
        }
        XCTAssertEqual(homes["BoundedFileRead.swift"], ["BoundedFileRead"], "the bounded read is the kernel's")
        XCTAssertEqual(homes.values.flatMap { $0 }.sorted(), Self.movedTypes.sorted(), "each moved type declared once")
        XCTAssertFalse(FileManager.default.fileExists(atPath: Self.appDir.appendingPathComponent("Sources/ProsperApp/Extensions/ExtensionRegistry.swift").path),
                       "#2733: the core left the app")
        let registry = Self.code(try Self.source("Sources/ProsperExtensions/ExtensionRegistry.swift"))
        XCTAssertTrue(registry.contains("var grantHolder: GrantHolder"), "grantHolder stays next to ExtensionRecord")
    }

    // MARK: The boundary

    /// ProsperExtensions imports Foundation, os, the kernel, the kit and TOMLDecoder only, names no AppKit, SwiftUI,
    /// Lua or app type, and declares nothing open and nothing public past `publicAPI` (#2760: the host surface).
    func testTheTargetImportsNoUIAndDeclaresOnlyTheHostAPIPublic() throws {
        // #2731: LuaRuntime (the Lua tier) and CryptoKit (ExtensionHost hashes a refused path for its notice set) joined.
        let allowed: Set<String> = ["Foundation", "os", "os.log", "ProsperEngineKernel", "ProsperExtensionKit", "TOMLDecoder",
                                    "LuaRuntime", "CryptoKit"]
        let ui = /\b(AppKit|SwiftUI|NSApp|NSApplication|NSWorkspace|NSScreen|NSWindow|NSPanel|NSView|NSImage|NSPasteboard|NSColor|NSEvent|NSMenu|NSAlert|NSOpenPanel|Color|View|ProsperApp|Preferences|ProsperLauncher|ProsperDCH|ProsperTerminal|ProsperShortcuts|ProsperClipboard|LidSleepHelper|ExtensionLuaFeeds|ManagedConfigLua|MenuCommandIndex)\b/.wordBoundaryKind(.simple)
        let files = try files()
        XCTAssertEqual(files.count, Self.extensionsFiles.count, "the guard read ProsperExtensions")
        var imports: [String] = [], hits: [String] = [], seen = 0, packaged = 0
        var publics: [String: [String]] = [:], witnesses: [String: Int] = [:], opens: [String] = []
        for f in files {
            let text = Self.code(try String(contentsOf: f, encoding: .utf8))
            for name in ImportScan.modules(in: text) {
                seen += 1
                if !allowed.contains(name) { imports.append("\(f.lastPathComponent): \(name)") }
            }
            for m in text.matches(of: ui) { hits.append("\(f.lastPathComponent): \(m.1)") }
            packaged += text.matches(of: /\bpackage\s+(?:static\s+|final\s+|mutating\s+|nonisolated(?:\(unsafe\))?\s+|private\(set\)\s+)*(?:let|var|func|init|struct|enum|class|protocol)\b/.wordBoundaryKind(.simple)).count
            let name = f.lastPathComponent
            for m in text.matches(of: /\b(public|open)\s+(?:(?:static|final|indirect|mutating|nonisolated|convenience|package\(set\))\s+)*(let|var|func|init|struct|enum|class|actor|protocol|extension|typealias|subscript)\b\s*(\w*)/.wordBoundaryKind(.simple)) {
                if m.1 == "open" { opens.append("\(name): \(m.2) \(m.3)"); continue }
                // The services' requirement witnesses (func/var) are counted: testEveryRequirementHasAForward and
                // testEveryRequirementHasAProtocolDefault pin them by name.
                if Self.publicWitnesses[name] != nil, m.2 == "func" || m.2 == "var" { witnesses[name, default: 0] += 1; continue }
                publics[name, default: []].append(m.3.isEmpty ? String(m.2) : "\(m.2) \(m.3)")
            }
        }
        XCTAssertTrue(seen >= files.count, "every file's imports were read")
        XCTAssertEqual(imports, [], "ProsperExtensions builds without AppKit, SwiftUI, Lua or ProsperApp")
        XCTAssertEqual(hits, [], "no UI, Lua or app type in ProsperExtensions")
        XCTAssertTrue(packaged > 200, "the guard read the declarations")
        XCTAssertEqual(opens, [], "nothing open: composition through ExtensionHostServicesForwarding, no subclassing")
        XCTAssertEqual(publics, Self.publicAPI, "public: only the host surface (#2760)")
        XCTAssertEqual(witnesses, Self.publicWitnesses, "public witnesses: one per requirement (#2760)")
    }

    /// #2760 (plan #2734 section 1a, OQ-259): the public declarations, per file in source order. Members stay
    /// `package` unless listed; a type named here only because a public signature carries it lists the type alone.
    static let publicAPI: [String: [String]] = [
        "EngineExtensionHostServices.swift": ["class EngineExtensionHostServices", "init"],
        "ExtensionConfigOps.swift": ["struct ExtensionConfigOps", "let standard"],
        "ExtensionGrants.swift": ["struct GrantHolder"],
        "ExtensionHostAPI.swift": ["protocol ExtensionHostServices", "struct HTTPResponse", "let status", "let body", "let headers",
                                   "init", "struct WindowFrame", "let x", "let visibleX", "init"],
        "ExtensionHostServicesForwarding.swift": ["protocol ExtensionHostServicesForwarding"],
        "ExtensionLuaFeedReading.swift": ["protocol ExtensionLuaFeedReading", "struct ExtensionLuaFeedEntry"],
        "ExtensionRegistry.swift": ["class ExtensionRecord", "var enabled", "var trusted", "var privileged", "var id", "var isSystem",
                                    "var title", "var version", "var isLive", "enum ExtensionError", "var errorDescription",
                                    "class ExtensionRegistry", "var records", "init", "var defaultUserDir", "func discover",
                                    // CommandExtensionHost (ProsperCore, public): Prosper's conformance of a public type
                                    "func resolvePlaceholder", "func invokeSync",
                                    "func invokeAsync", "func record", "func start", "func stop", "func setEnabled",
                                    "let inertHostVersion", "func trust", "func untrust", "func grantPrivilege", "func revokePrivilege"],
        "ManagedConfigOwner.swift": ["struct ManagedConfigOwner", "func"],   // its == (one owner is one id), public with the type
        "MarketListingRefusal.swift": ["enum MarketListingRefusal"],
    ]
    /// The public func/var count of the files that hold requirement witnesses: E's working answers, the protocol's
    /// defaults (every requirement), the forwards (every requirement).
    static let publicWitnesses = ["EngineExtensionHostServices.swift": 32, "ExtensionHostAPI.swift": 113,
                                  "ExtensionHostServicesForwarding.swift": 113]

    /// Both manifests declare the target over the kernel, the kit and TOMLDecoder; ProsperApp and the rows depend on
    /// it; it is not in the umbrella and is not app-only (OQ-257). #2761: the root declares its product and the kit's
    /// (the row keeps its old name, which mutant list 2731 filters on).
    func testBothManifestsDeclareTheTargetWithNoProduct() throws {
        let app = try Self.source("Package.swift")
        let target = try XCTUnwrap(app.firstMatch(of: /\.target\(\s*name: "ProsperExtensions",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(target.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                       [#""ProsperEngineKernel""#, ##".product(name: "ProsperExtensionKit""##, #"package: "ExtensionKit")"#,
                        ##".product(name: "TOMLDecoder""##, #"package: "TOMLDecoder")"#, #""LuaRuntime""#])
        let appTarget = try XCTUnwrap(app.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(appTarget.1.contains(#""ProsperExtensions","#), "ProsperApp depends on ProsperExtensions")
        let tests = try XCTUnwrap(app.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperExtensions","#), "the rows import ProsperExtensions")
        let umbrella = try XCTUnwrap(app.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertFalse(umbrella.1.contains("ProsperExtensions"), "not in the umbrella")
        let rootRows = try Self.source("Tests/ProsperAppTests/RootManifestTests.swift")
        let appOnly = try XCTUnwrap(rootRows.firstMatch(of: /appOnlyProsperTargets: Set<String> = \[([^\]]*)\]/))
        XCTAssertFalse(appOnly.1.contains("ProsperExtensions"), "declared in the root too, so not app-only")

        let root = try String(contentsOf: Self.appDir.deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
        // #2761 (OQ-258): the root products are entry points to the same targets, never copies.
        XCTAssertTrue(root.contains(#".library(name: "ProsperExtensions", targets: ["ProsperExtensions"])"#), "the root product")
        XCTAssertTrue(root.contains(#".library(name: "ProsperExtensionKit", targets: ["ProsperExtensionKit"])"#),
                      "the kit product a host links instead of the app/ExtensionKit path package")
        let rootTarget = try XCTUnwrap(root.firstMatch(of: /\.target\(\s*name: "ProsperExtensions",\s*dependencies: \[([^\]]*)\],\s*path: "app\/Sources\/ProsperExtensions"\s*\)/))
        XCTAssertEqual(rootTarget.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                       [#""ProsperEngineKernel""#, #""ProsperExtensionKit""#, ##".product(name: "TOMLDecoder""##,
                        #"package: "TOMLDecoder")"#, #""LuaRuntime""#])
        let rootUmbrella = try XCTUnwrap(root.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertFalse(rootUmbrella.1.contains("ProsperExtensions"), "not in the root umbrella")
    }

    // MARK: A host with no app type

    /// A host loads an extension folder of its own (a tempDir() with one extension.toml and its entry file) through
    /// ExtensionLoader.load, then grants its requested feed on an ExtensionGrantStore over a scratch suite and checks
    /// it. Untrusted holds nothing; an action stays off until answered. No ProsperApp symbol.
    func testAHostLoadsAFolderAndChecksAGrantWithNoAppType() throws {
        let dir = tempDir("extload")
        try """
        [extension]
        id = "com.example.host"
        name = "host"
        title = "Host Fixture"
        description = "Test fixture"
        version = "1.2.0"
        author = "example"
        grants = ["feed.sessions", "act.answer"]

        [extension.host]
        min_version = "2.0.0"
        api_level = 1

        [extension.entry]
        main = "init.lua"
        """.write(to: dir.appendingPathComponent(ExtensionLoader.manifestFileName), atomically: true, encoding: .utf8)
        try "return {}".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)

        let loaded = try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "2.1.0")
        XCTAssertEqual(loaded.manifest.extension.id, "com.example.host")
        XCTAssertEqual(loaded.manifest.requestedGrants, [.feedSessions, .actAnswer])
        XCTAssertEqual(loaded.entryURL.lastPathComponent, "init.lua")
        XCTAssertThrowsError(try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "1.9.0"),
                             "a host below min_version refuses the folder")

        let suite = scratchDefaults("exthost")
        let store = ExtensionGrantStore(defaults: suite, center: NotificationCenter())
        let holder = GrantHolder(id: loaded.manifest.extension.id, trusted: true, isSystem: false,
                                 requested: loaded.manifest.requestedGrants)
        XCTAssertFalse(store.isGranted(holder, .feedSessions), "nothing before the grant")
        XCTAssertEqual(store.grantFeeds(holder), [.feedSessions], "the requested feed, not the action")
        XCTAssertTrue(store.isGranted(holder, .feedSessions))
        XCTAssertTrue(store.isGranted(holder, .feedSessions, session: GrantSession(name: "api")))
        XCTAssertFalse(store.isGranted(holder, .actAnswer), "an action stays off until its first-use answer")
        XCTAssertTrue(store.needsFirstUse(holder, .actAnswer))
        let untrusted = GrantHolder(id: holder.id, trusted: false, isSystem: false, requested: holder.requested)
        XCTAssertFalse(store.isGranted(untrusted, .feedSessions), "an untrusted record holds nothing")
        XCTAssertEqual(ExtensionGrantStore(defaults: suite, center: NotificationCenter()).storedGrants(holder.id),
                       [Grant.feedSessions.rawValue], "a second store over the same suite reads the grant back")
    }

    // MARK: #2730: the view, panel node and settings models

    /// A host decodes what an extension returns for a panel (a board whose cell holds a card with text and a link,
    /// and a list whose row carries a panel node) and for its settings (a Tier B render), with no app type. A settings
    /// row without an id takes its key, and an empty records table (Lua's `{}`) stays an empty list.
    func testAHostDecodesAPanelTreeAndASettingsModelWithNoAppType() throws {
        let board = #"""
        {"type":"board","title":"Ops","cols":2,"rows":1,"cells":[{"x":0,"y":0,"title":"Build","child":
          {"type":"card","title":"api","children":[{"type":"text","text":"green"},
            {"type":"link","title":"Run","url":"https://example.com/run/1"}]}}]}
        """#
        let decoded = try XCTUnwrap(ExtensionPanelTree.decode(json: board))
        XCTAssertTrue(decoded.cut == nil, "nothing past the limits")
        let link = PanelLink(title: "Run", url: try XCTUnwrap(URL(string: "https://example.com/run/1")))
        XCTAssertEqual(decoded.tree, .board(BoardNode(title: "Ops", cols: 2, rows: 1, cells: [
            BoardCell(x: 0, y: 0, w: 1, h: 1, title: "Build", child: .card(PanelCard(
                title: "api", emphasis: .normal, accent: nil, tone: .neutral,
                children: [.text(PanelText(text: "green", markdown: false)), .link(link)]))),
        ])))
        let refused = #"{"type":"board","cols":1,"rows":1,"cells":[{"x":0,"y":0,"child":{"type":"link","url":"file:///Users/example/a"}}]}"#
        XCTAssertTrue(ExtensionPanelTree.decode(json: refused) == nil, "a link that is not http(s) rejects the tree")

        let list = #"{"type":"list","items":[{"id":"api","title":"api","content":{"type":"badge","text":"2","tone":"warning"}}]}"#
        guard case .view(.list(let rows))? = ExtensionPanelTree.decode(json: list)?.tree else {
            return XCTFail("a list root decodes as a v1 view with panel nodes")
        }
        XCTAssertEqual(rows.items.first?.panelNodes, [.badge(PanelBadge(text: "2", tone: .warning))])
        XCTAssertEqual(try ExtensionViewNode.decode(json: list).title, nil, "the same JSON is a plain v1 view too")

        let settings = try SettingsUI.decode(json: #"""
        {"title":"Demo","sections":[{"id":"main","title":"General","rows":[
          {"kind":"toggle","key":"enabled","title":"Enabled","value":"true"},
          {"kind":"records","id":"items","records":{}},
          {"kind":"enum","key":"mode","options":["a","b"],"optionLabels":["A","B"]}]}]}
        """#)
        XCTAssertEqual(settings.title, "Demo")
        XCTAssertEqual(settings.sections.map(\.id), ["main"])
        let section = try XCTUnwrap(settings.sections.first)
        XCTAssertEqual(section.rows.map(\.id), ["enabled", "items", "mode"], "a row without an id takes its key")
        XCTAssertEqual(section.rows.map(\.kind), ["toggle", "records", "enum"])
        XCTAssertEqual(section.rows.first?.value, "true")
        XCTAssertTrue(section.rows.dropFirst().first?.records == [], "an empty records table is an empty list")
        XCTAssertEqual(section.rows.last?.optionLabels, ["A", "B"])
    }

    /// PanelLink.open is the one way a panel's link press leaves ProsperExtensions: PanelLinks.openLive and the
    /// click path (PanelActions.open over openLive) call it, a link that is not http(s) never reaches it, and its
    /// default is a no-op (a host that sets nothing opens nothing). The row swaps in a recorder and puts the
    /// previous value back.
    func testAPanelLinkPressGoesThroughPanelLinkOpen() throws {
        final class Opened: @unchecked Sendable { var urls: [URL] = [] }
        let opened = Opened()
        let saved = PanelLink.open
        defer { PanelLink.open = saved }
        PanelLink.open = { opened.urls.append($0) }

        let page = try XCTUnwrap(URL(string: "https://example.com/a"))
        PanelLinks.openLive(page)
        let actions = PanelActions(onAction: { _, _, _ in }, openLink: { PanelLinks.openLive($0) })
        actions.open(try XCTUnwrap(URL(string: "http://example.com/b")))
        actions.open(try XCTUnwrap(URL(string: "file:///Users/example/c")))
        XCTAssertEqual(opened.urls.map(\.absoluteString), ["https://example.com/a", "http://example.com/b"])

        let nodes = Self.code(try Self.source("Sources/ProsperExtensions/ExtensionPanelNodes.swift"))
        XCTAssertTrue(nodes.contains(/package nonisolated\(unsafe\) static var open: \(URL\) -> Void = \{ _ in \}/),
                      "the default opens nothing")
        XCTAssertFalse(nodes.contains("URLServices"), "the app's URL path is not named here")
    }

    /// AppDelegate sets PanelLink.open at launch, once, to the app's URL path with no browser override, in the
    /// panel wiring after ExtensionPanels' closures (as #2646's wiring rows read the launch code).
    func testAppDelegateSetsPanelLinkOpenAtLaunch() throws {
        let text = Self.code(try Self.source("Sources/ProsperApp/AppDelegate.swift"))
        let assign = /PanelLink\.open\s*=\s*\{\s*URLServices\.open\(\$0\.absoluteString,\s*bundleID:\s*nil\)\s*\}/
        XCTAssertEqual(text.matches(of: assign).count, 1, "one assignment, to the app's URL path")
        XCTAssertEqual(text.matches(of: /PanelLink\.open\s*=/).count, 1, "nothing else sets it")
        XCTAssertTrue(text.contains(/extensions\.onDiscovered = \{ ExtensionPanels\.shared\.reconcile\(\) \}\s*PanelLink\.open\s*=/),
                      "set beside the other extension closures at launch")
    }

    // MARK: #2731: the Lua tier

    /// A host runs a two-line Lua extension through ExtensionHost with its own services and no ProsperApp symbol.
    /// #2746: the fake forwards to EngineExtensionHostServices and writes only what it records (notify, the lid set);
    /// the engine answers the rest: a pref round-trips on the host's store (a scratch suite), host.feed is not_granted
    /// (no feeds), host.config knows Prosper's op table and answers inert (no managed config), and a lid-sleep set
    /// reaches the services on the engine's serial chain.
    func testAHostRunsALuaExtensionThroughExtensionHostWithNoAppType() throws {
        let store = scratchDefaults("hostlua")
        let services = MinimalHostServices(base: EngineExtensionHostServices(defaults: store))
        let lua = try LuaRuntime()
        try ExtensionHost(extensionID: "com.example.host", services: services).install(into: lua)
        try lua.run("""
        function go() host.notify("hello", "from lua"); host.prefs.set("a.b", "kept"); local rows, err = host.feed.sessions(); local plan = host.config.plan{}; host.caffeinate.set_disable_lid_sleep(true); return tostring(rows) .. "," .. tostring(err) .. "," .. tostring(plan.message) .. "," .. tostring(host.prefs.get("a.b")) end
        """)
        XCTAssertEqual(try lua.callGlobal("go"), "nil,not_granted,managed config is not available in this host,kept")
        XCTAssertEqual(store.string(forKey: "ext.com.example.host.a%2Eb"), "kept", "the pref went to the host's store")
        // The lid set may already have run on the chain by now; only the order is pinned here.
        XCTAssertEqual(services.recorded.first, "notify hello from lua")
        let drained = expectation(description: "the engine's lid chain ran the set")
        ExtensionSerialChain.lidSleep.enqueue { drained.fulfill() }
        wait(for: [drained], timeout: 10)
        XCTAssertEqual(services.recorded, ["notify hello from lua", "lid true"], "the set ran on the default chain")
    }

    /// The engine's defaults for the requirements #2731 added: no feeds, Prosper's op table, and a serial chain that
    /// runs ops one at a time in call order (the second waits for the first's gate).
    func testTheNewRequirementsHaveEngineFallbacks() throws {
        let services = MinimalHostServices(base: EngineExtensionHostServices(defaults: scratchDefaults("hostlua")))
        XCTAssertTrue(services.luaFeeds == nil, "no feeds by default")
        XCTAssertEqual(services.configOps.operations, ["plan", "apply", "status", "remove", "repair"])
        XCTAssertEqual(["plan", "apply", "status", "remove", "repair"].filter { services.configOps.writes($0) },
                       ["apply", "remove", "repair"])
        XCTAssertTrue(ExtensionConfigOps.inert("status") == "[]")

        let chain = ExtensionSerialChain(), order = Recorder(), gate = DispatchSemaphore(value: 0)
        let done = expectation(description: "both ops ran")
        let hold: @Sendable () -> Void = { gate.wait() }
        chain.enqueue { await Task.detached { hold() }.value; order.add("first") }
        chain.enqueue { order.add("second"); done.fulfill() }
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(order.items, [], "the second op waits for the first")
        gate.signal()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(order.items, ["first", "second"])
    }

    /// The Lua tier's app ties are the app's: LiveExtensionHostServices answers the hub's feeds and LidSleepHelper's
    /// chain, and TimerScheduler's store is the kernel's AppDefaults.store (the app's Preferences.defaults).
    func testTheAppSuppliesTheLuaTiersAppTies() throws {
        let live = Self.code(try Self.source("Sources/ProsperApp/Extensions/LiveExtensionHostServices.swift"))
        XCTAssertTrue(live.contains("var luaFeeds: (any ExtensionLuaFeedReading)? { ExtensionLuaFeeds.app }"))
        XCTAssertTrue(live.contains("func serialLidSleep(_ op: @escaping @Sendable () async -> Void) { LidSleepHelper.enqueueApply(op) }"))
        // #2751: the menu index call moved to the Mac layer's bodies; #2759: the Mac layer answers the rows, the app
        // passes it the components it runs.
        XCTAssertFalse(live.contains("func menusList("), "the Mac layer answers the menu rows")
        XCTAssertTrue(live.contains("static let componentRuns: @Sendable (EngineComponent) -> Bool = { $0 == .dch || $0 == .launcher }"),
                      "the app says it runs DCH and the launcher")
        let mac = Self.code(try Self.source("Sources/ProsperExtensionsMac/MacExtensionHostServices.swift"))
        XCTAssertTrue(mac.contains("mainSync { MenuCommandIndex.shared.cachedJSON() }"), "the menu index body is the Mac layer's")
        let timers = Self.code(try Self.source("Sources/ProsperExtensions/TimerScheduler.swift"))
        XCTAssertTrue(timers.contains("init(store: TimerStore = AppDefaults.store)"))
        let lua = Self.code(try Self.source("Sources/ProsperApp/ManagedConfigHost/ManagedConfigLua.swift"))
        XCTAssertTrue(lua.contains("static let operations: Set<String> = ExtensionConfigOps.standard.operations"),
                      "the app's table is the engine's")
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String] = []
    var items: [String] { lock.withLock { _items } }
    func add(_ s: String) { lock.withLock { _items.append(s) } }
}

/// #2746: a host's own services over the engine's: it writes only what it records and forwards the rest to `base`.
/// The lid set is written in both forms: the host calls the #1550 owner form, which forwards to `base` otherwise.
private final class MinimalHostServices: ExtensionHostServicesForwarding, @unchecked Sendable {
    let base: any ExtensionHostServices
    private let log = Recorder()
    var recorded: [String] { log.items }
    init(base: any ExtensionHostServices) { self.base = base }
    func notify(title: String, body: String) { log.add("notify \(title) \(body)") }
    func caffeinateSetDisableLidSleep(extensionID: String, on: Bool) async { log.add("lid \(on)") }
    func caffeinateSetDisableLidSleep(extensionID: String, on: Bool, owner: Int) async { log.add("lid \(on)") }
}
