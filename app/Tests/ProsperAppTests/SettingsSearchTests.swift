@testable import ProsperExtensions
import SwiftUI
import XCTest
@testable import ProsperApp

/// Settings search index: the generated native table, and the runtime extension one.
///
/// The generated table's whole anti-rot story is `testGeneratedIndexIsCurrent` —
/// nothing regenerates it at build time, so a stale checkout has to fail here.
final class SettingsSearchTests: XCTestCase {

    /// `app/`, walked up from this file the same way `SystemExtensionsParityTests` does.
    private var appRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()      // ProsperAppTests
            .deletingLastPathComponent()      // Tests
            .deletingLastPathComponent()      // app
    }

    // MARK: - 1. The generated table is not stale

    func testGeneratedIndexIsCurrent() throws {
        let script = appRoot.appendingPathComponent("scripts/gen-settings-index.py")
        try XCTSkipIf(!FileManager.default.fileExists(atPath: script.path),
                      "generator missing — source checkout only")

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = ["python3", script.path, "--check"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        task.waitUntilExit()

        XCTAssertEqual(task.terminationStatus, 0,
                       "SettingsIndex.generated.swift is stale — run "
                       + "app/scripts/gen-settings-index.py.\n\(output)")
    }

    // MARK: - 2. Every pane the sidebar can show is searchable

    /// The one failure the generator cannot see itself: a new pane whose `case` the
    /// struct→id scrape missed, so it silently never enters the index.
    @MainActor
    func testEveryPaneIsIndexed() {
        let indexed = Set(nativeSettingsIndex.map(\.paneID))
        XCTAssertFalse(indexed.isEmpty, "generated index is empty")
        for (group, tabs) in settingsSidebarGroups(registry: nil) {
            for tab in tabs {
                XCTAssertTrue(indexed.contains(tab.id),
                              "pane '\(tab.id)' (\(group)) is not in nativeSettingsIndex")
            }
        }
    }

    /// Every indexed pane row carries the sidebar's own title, so results read right.
    @MainActor
    func testPaneTitlesMatchTheSidebar() {
        let titles = Dictionary(
            nativeSettingsIndex.map { ($0.paneID, $0.paneTitle) }, uniquingKeysWith: { a, _ in a })
        for (_, tabs) in settingsSidebarGroups(registry: nil) {
            for tab in tabs where titles[tab.id] != nil {
                XCTAssertEqual(titles[tab.id], tab.title, "pane '\(tab.id)' title drifted")
            }
        }
    }

    // MARK: - 3. Anchors are unique

    /// Two sections with the same title in one pane collide on `.id`, and SwiftUI
    /// then scrolls to whichever it feels like. A failure here is a rename.
    func testAnchorsAreUniqueWithinPane() {
        var seen = Set<SettingsAnchor>()
        for entry in nativeSettingsIndex {
            XCTAssertTrue(seen.insert(entry.anchor).inserted,
                          "duplicate anchor: pane '\(entry.paneID)' section '\(entry.section)'")
        }
    }

    // MARK: - 4. Matching

    func testMatching() {
        let entry = SettingsIndexEntry(
            paneID: "demo", paneTitle: "Générale", section: "Clipboard", keywords: ["pasteboard"])

        // Case folding lowercases; diacritic folding strips the accent.
        XCTAssertEqual(SettingsSearch.fold("Générale"), "generale")
        XCTAssertTrue(SettingsSearch.matches("generale", entry), "case + diacritic folded")
        XCTAssertTrue(SettingsSearch.matches("CLIP", entry), "section substring")
        XCTAssertTrue(SettingsSearch.matches("paste", entry), "keyword substring")
        XCTAssertFalse(SettingsSearch.matches("", entry), "empty query matches nothing")
        XCTAssertFalse(SettingsSearch.matches("   ", entry), "whitespace-only matches nothing")
        XCTAssertFalse(SettingsSearch.matches("nonsense", entry))

        XCTAssertTrue(SettingsSearch.results("", index: nativeSettingsIndex).isEmpty)

        // Known queries land on the expected pane.
        let mixer = SettingsSearch.results("mixer", index: nativeSettingsIndex)
        XCTAssertTrue(mixer.allSatisfy { $0.paneID == "audio-mixer" }, "\(mixer)")
        XCTAssertFalse(mixer.isEmpty)

        let clipboard = SettingsSearch.results("clipboard", index: nativeSettingsIndex)
        XCTAssertTrue(clipboard.contains { $0.paneID == "general" && $0.section == "Clipboard" })

        // Pane-level escape-hatch keywords apply to the pane row only.
        let hotkey = SettingsSearch.results("hotkey", index: nativeSettingsIndex)
        XCTAssertEqual(hotkey.map(\.anchor), [SettingsAnchor(pane: "shortcuts", section: "")])

        // Results keep index order.
        let all = SettingsSearch.results("e", index: nativeSettingsIndex)
        XCTAssertEqual(all, nativeSettingsIndex.filter { SettingsSearch.matches("e", $0) })
    }

    /// The General master switches are rows, not sections. With autocomplete or the
    /// agent off, its sidebar group is hidden and search is the only way back to the
    /// switch, so these queries must land on the section that holds it.
    func testGeneralRowsAreSearchable() {
        let expected = [
            "dock": "Essentials",
            "placement": "Essentials",
            "autocomplete": "Local AI",
            "coding agent": "Local AI",
        ]
        for (query, section) in expected {
            let hits = SettingsSearch.results(query, index: nativeSettingsIndex)
            XCTAssertTrue(hits.contains { $0.paneID == "general" && $0.section == section },
                          "'\(query)' should find General › \(section), got \(hits.map(\.anchor))")
        }
    }

    /// Permission rows and Toggle labels are row titles too (#218): QA's
    /// "accessibility" / "screen recording" used to return nothing.
    func testPermissionRowsAndTogglesAreSearchable() {
        for (query, pane) in [("accessibility", "general"), ("accessibility", "context"),
                              ("screen recording", "context")] {
            let hits = SettingsSearch.results(query, index: nativeSettingsIndex)
            XCTAssertTrue(hits.contains { $0.paneID == pane && $0.section == "Permissions" },
                          "'\(query)' should find \(pane) › Permissions, got \(hits.map(\.anchor))")
        }
        let toggle = SettingsSearch.results("verbose troubleshooting", index: nativeSettingsIndex)
        XCTAssertTrue(toggle.contains { $0.paneID == "about" && $0.section == "Troubleshooting" },
                      "Toggle label not indexed: \(toggle.map(\.anchor))")
    }

    /// System Stats module sections have computed titles (#218): a row hit must land
    /// on its module's section, never the pane top, and the hand-kept row list in
    /// `moduleSearchIndex` must match the pane's own NeonRow literals.
    @MainActor
    func testSystemStatsRowsLandOnTheirModuleSection() throws {
        let index = settingsSearchIndex(registry: nil, groups: settingsSidebarGroups(registry: nil))
        let fan = SettingsSearch.results("fan re-engage", index: index).map(\.anchor)
        XCTAssertEqual(fan, [SettingsAnchor(pane: "system-stats", section: SystemStatsPane.moduleTitle(.sensors))])
        let upload = SettingsSearch.results("upload colour", index: index).map(\.anchor)
        XCTAssertEqual(upload, [SettingsAnchor(pane: "system-stats", section: SystemStatsPane.moduleTitle(.network))])
        let label = SettingsSearch.results("show label", index: index)
        XCTAssertFalse(label.isEmpty)
        XCTAssertFalse(label.contains { $0.section.isEmpty }, "row landed on the pane top")
        XCTAssertFalse(label.contains { $0.section == SystemStatsPane.moduleTitle(.network) })

        let source = try String(contentsOf: appRoot.appendingPathComponent(
            "Sources/ProsperApp/SystemStats/SystemStatsPane.swift"), encoding: .utf8)
        let literals = Set(source.matches(of: /NeonRow\("([^"]+)"/).map { String($0.1) })
        let menuBar = nativeSettingsIndex.first { $0.paneID == "system-stats" && $0.section == "Menu Bar" }
        let indexed = Set(SystemStatsPane.moduleSearchIndex.flatMap(\.keywords) + (menuBar?.keywords ?? []))
        XCTAssertEqual(indexed, literals, "moduleSearchIndex drifted from SystemStatsPane's rows")
    }

    /// Sidebar group order, pinned to literals for each of the four switch states (#1051; it
    /// used to follow the live preferences). The two feature groups appear only while their
    /// master switch is on. The switches are put back afterwards.
    @MainActor
    func testSidebarGroupOrder() {
        let keys = ["autocompleteEnabled", "agentEnabled"]
        let saved = keys.map { Preferences.defaults.object(forKey: $0) }
        defer { for (k, v) in zip(keys, saved) { Preferences.defaults.set(v, forKey: k) } }
        func names(autocomplete: Bool, agent: Bool) -> [String] {
            Preferences.autocompleteEnabled = autocomplete
            Preferences.agentEnabled = agent
            return settingsSidebarGroups(registry: nil).map(\.0)
        }
        XCTAssertEqual(names(autocomplete: false, agent: false),
                       ["General", "System Stats", "Volume Mixer", "AI Models", "More"])
        XCTAssertEqual(names(autocomplete: true, agent: false),
                       ["General", "System Stats", "Volume Mixer", "AI Models", "Inline Autocomplete", "More"])
        XCTAssertEqual(names(autocomplete: false, agent: true),
                       ["General", "System Stats", "Volume Mixer", "AI Models", "Coding Agent", "More"])
        XCTAssertEqual(names(autocomplete: true, agent: true),
                       ["General", "System Stats", "Volume Mixer", "AI Models", "Inline Autocomplete", "Coding Agent", "More"])
    }

    // MARK: - 5. Extension index, straight off the manifest

    private static let manifest = """
    [extension]
    id = "com.test.searchindex"
    name = "searchindex"
    title = "Search Index"
    description = "fixture"
    version = "1.0.0"
    author = "test"
    system = true

    [extension.host]
    min_version = "2.0.0"
    api_level = 1

    [extension.entry]
    main = "init.lua"

    [[contributes.commands]]
    id = "searchindex.noop"
    title = "Noop"
    mode = "no-view"
    match = "^__never__"

    [[contributes.settings_sections]]
    id = "static"
    title = "Static Section"
    placement = "sidebar"
    dynamic = false

      [[contributes.settings_sections.controls]]
      kind = "group"
      title = "First Group"

      [[contributes.settings_sections.controls]]
      kind = "toggle"
      key = "flag"
      title = "Enable Widget"

      [[contributes.settings_sections.controls]]
      kind = "group"
      title = "Second Group"

      [[contributes.settings_sections.controls]]
      kind = "text"
      key = "token"
      title = "API Token"

    [[contributes.settings_sections]]
    id = "dyn"
    title = "Dynamic Section"
    placement = "sidebar"
    dynamic = true
    """

    @MainActor
    private func makeRegistry() throws -> ExtensionRegistry {
        let systemRoot = tempDir("prosper-search-index")
        let dir = systemRoot.appendingPathComponent("searchindex", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.manifest.write(to: dir.appendingPathComponent("extension.toml"),
                                atomically: true, encoding: .utf8)
        try "error('settings search must never spawn Lua')"
            .write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: systemRoot) }

        let registry = ExtensionRegistry(
            systemDir: systemRoot,
            userDir: tempDir("prosper-search-index-user"),
            hostVersion: "2.0.0",
            defaults: scratchDefaults("search-index"))
        registry.discover()
        return registry
    }

    /// The fixture's `init.lua` does nothing but `error(...)`, and the index builder is
    /// synchronous while every render path is `async` — so a Lua spawn here would be
    /// both impossible to await and loud if it happened.
    @MainActor
    func testExtensionIndexFromManifest() throws {
        let registry = try makeRegistry()
        try XCTSkipIf(registry.record(id: "com.test.searchindex") == nil,
                      "synthetic extension not discovered")

        let index = extensionSettingsIndex(registry: registry)
        let staticRows = index.filter { $0.paneID == "ext:com.test.searchindex|static" }
        let dynamicRows = index.filter { $0.paneID == "ext:com.test.searchindex|dyn" }

        // Static section: the pane row plus one row per `group` control.
        XCTAssertEqual(staticRows.map(\.section), ["", "First Group", "Second Group"])
        XCTAssertEqual(staticRows[0].paneTitle, "Static Section")
        // Non-group controls ride along as keywords on their enclosing group.
        XCTAssertEqual(staticRows[1].keywords, ["Enable Widget"])
        XCTAssertEqual(staticRows[2].keywords, ["API Token"])
        XCTAssertTrue(SettingsSearch.matches("api token", staticRows[2]))

        // Dynamic section: pane granularity only — its rows come from Lua.
        XCTAssertEqual(dynamicRows.map(\.section), [""])
        XCTAssertEqual(dynamicRows[0].paneTitle, "Dynamic Section")

        XCTAssertEqual(dynamicRows[0].anchor,
                       SettingsAnchor(pane: "ext:com.test.searchindex|dyn", section: ""))
    }

    // MARK: - 6. The sidebar's combined index

    /// What the search field actually searches: native + extension rows, minus every
    /// pane the rail is not currently showing. A hidden pane that stays searchable
    /// selects a pane the user then cannot navigate back to.
    @MainActor
    func testSidebarIndexIsUnionNarrowedToVisiblePanes() throws {
        let registry = try makeRegistry()
        try XCTSkipIf(registry.record(id: "com.test.searchindex") == nil,
                      "synthetic extension not discovered")

        let groups = settingsSidebarGroups(registry: registry)
        let index = settingsSearchIndex(registry: registry, groups: groups)
        let visible = Set(groups.flatMap { $0.1.map(\.id) })

        XCTAssertFalse(index.isEmpty)
        // Union: both halves are present.
        XCTAssertTrue(index.contains { $0.paneID == "general" }, "native half missing")
        XCTAssertTrue(index.contains { $0.paneID.hasPrefix("ext:") }, "extension half missing")
        // Nothing outside the rail.
        XCTAssertTrue(index.allSatisfy { visible.contains($0.paneID) })

        // Drop a group and its panes leave the index with it.
        let trimmed = groups.filter { $0.0 != "General" }
        let dropped = Set(groups.first { $0.0 == "General" }?.1.map(\.id) ?? [])
        try XCTSkipIf(dropped.isEmpty, "no General group to trim")
        let narrowed = settingsSearchIndex(registry: registry, groups: trimmed)
        XCTAssertTrue(narrowed.allSatisfy { !dropped.contains($0.paneID) })

        // No registry at all → native rows only, never a crash.
        let nativeOnly = settingsSearchIndex(registry: nil, groups: groups)
        XCTAssertFalse(nativeOnly.isEmpty)
        XCTAssertFalse(nativeOnly.contains { $0.paneID.hasPrefix("ext:") })
    }

    /// #1758: words of the groups editor that are no row title find the Agent Island pane's row, and only it. The two
    /// that are titles left the hand-kept list with #3335: they find their section (one result, not two).
    func testSessionGroupTermsFindTheAgentIslandPane() {
        let island = SettingsIndexEntry(paneID: "ext:com.prosper.agentisland|agentisland", paneTitle: "Agent Island", section: "")
        let general = SettingsIndexEntry(paneID: "general", paneTitle: "General", section: "")
        let pool = SettingsIndexEntry(paneID: "ext:com.prosper.agentpool|agentpool", paneTitle: "Account Pool", section: "")
        for q in ["Add Claude account", "Usage history"] { XCTAssertTrue(SettingsSearch.matches(q, pool), q) }
        for q in ["Group pattern", "sidekick", "X-ray"] {
            XCTAssertTrue(SettingsSearch.matches(q, island), q)
            XCTAssertFalse(SettingsSearch.matches(q, general), q)
        }
        for q in ["session groups", "group tabs"] {
            XCTAssertFalse(SettingsSearch.matches(q, island), q)
            let rows = extensionNativeSettings["com.prosper.agentisland"] ?? []
            XCTAssertEqual(rows.filter { $0.keywords.contains { $0.lowercased() == q } }.map(\.section), ["Session list"], q)
        }
    }

    // MARK: - 7. Native sections on the pages of built-in extensions (#3335)

    /// The bundled manifests of `extensionNativeSettings`, copied beside an empty entry chunk, all switched on.
    @MainActor
    private func bundledRegistry() throws -> ExtensionRegistry {
        let shipped = appRoot.appendingPathComponent("Sources/ProsperApp/Resources/extensions", isDirectory: true)
        try XCTSkipIf(!FileManager.default.fileExists(atPath: shipped.path), "source checkout only")
        let systemRoot = tempDir("prosper-search-bundled")
        for name in ["translate", "window", "menubar", "calendar", "mouse", "agentisland", "ccpool", "processinspector"] {
            let dir = systemRoot.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: shipped.appendingPathComponent("\(name)/extension.toml"),
                                             to: dir.appendingPathComponent("extension.toml"))
            try "".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        }
        let registry = ExtensionRegistry(systemDir: systemRoot, userDir: tempDir("prosper-search-bundled-user"),
                                         hostVersion: "2.0.0", defaults: scratchDefaults("search-bundled"))
        registry.discover()
        for id in extensionNativeSettings.keys {
            let record = try XCTUnwrap(registry.record(id: id), "\(id) not discovered")
            if !record.enabled { try registry.setEnabled(true, id: id) }
            XCTAssertTrue(record.isLive, "\(id) is not live")
        }
        return registry
    }

    @MainActor
    private func search(_ query: String, _ registry: ExtensionRegistry) -> [SettingsAnchor] {
        SettingsSearch.results(query, index: settingsSearchIndex(
            registry: registry, groups: settingsSidebarGroups(registry: registry))).map(\.anchor)
    }

    /// One literal title of each page: found at its page and section, not from the manifest alone (what the search read
    /// before #3335), and gone with the extension.
    @MainActor
    func testNativeRowsOfExtensionPagesAreFoundWhileTheExtensionIsOn() throws {
        let registry = try bundledRegistry()
        let rows: [(id: String, page: String, query: String, section: String)] = [
            ("com.prosper.translate", "translate", "AI Model", "AI Model"),   // its section has no literal row title
            ("com.prosper.window", "window", "Edge sensitivity", "Zones"),
            ("com.prosper.menubar", "menubar", "Auto-rehide", "Hiding"),
            ("com.prosper.calendar", "calendar", "Show calendar weeks", "Calendar"),
            ("com.prosper.mouse", "mouse", "Invert horizontal scrolling", "Scroll direction"),
            ("com.prosper.agentisland", "agentisland", "Sessions of other Macs", "Sessions"),
            ("com.prosper.agentisland", "agentisland", "Always allow permission prompts", "Permission prompts"),
            ("com.prosper.agentpool", "agentpool", "Move off an account at", "Account switching"),
            ("com.prosper.processinspector", "processinspector", "Search engine", "Search Online"),
            ("com.prosper.processinspector", "processinspector", "Show in the menu bar", "Menu Bar"),
        ]
        XCTAssertEqual(Set(rows.map(\.id)), Set(extensionNativeSettings.keys), "a page without a row here")
        let manifestOnly = extensionSettingsIndex(registry: registry, native: [:])
        for row in rows {
            let anchor = SettingsAnchor(pane: "ext:\(row.id)|\(row.page)", section: row.section)
            XCTAssertEqual(SettingsSearch.results(row.query, index: manifestOnly).map(\.anchor), [], row.query)
            XCTAssertEqual(search(row.query, registry).filter { $0.pane.hasPrefix("ext:") }, [anchor], row.query)
        }
        for row in rows {
            if registry.record(id: row.id)?.enabled == true { try registry.setEnabled(false, id: row.id) }
            XCTAssertEqual(search(row.query, registry).filter { $0.pane.hasPrefix("ext:") }, [], "\(row.query) with \(row.id) off")
        }
    }

    /// The whole joined index, every page on: one entry per place, and the native table holds no extension page.
    @MainActor
    func testAnchorsAreUniqueOverTheWholeIndex() throws {
        let registry = try bundledRegistry()
        var seen = Set<SettingsAnchor>()
        for entry in settingsSearchIndex(registry: registry, groups: settingsSidebarGroups(registry: registry)) {
            XCTAssertTrue(seen.insert(entry.anchor).inserted, "double \(entry.anchor)")
        }
        XCTAssertTrue(seen.contains { $0.pane.hasPrefix("ext:") })
        XCTAssertFalse(nativeSettingsIndex.contains { $0.paneID.hasPrefix("ext:") })
    }

    /// A native section titled like a manifest group is that group's entry; "" is the page's own row; a dynamic page
    /// gets the native rows as well.
    @MainActor
    func testNativeRowsJoinTheManifestsOwn() throws {
        let index = extensionSettingsIndex(registry: try makeRegistry(), native: [
            "com.test.searchindex": [
                ExtensionNativeRow(section: "", keywords: ["Loose Row"]),
                ExtensionNativeRow(section: "First Group", keywords: ["Enable Widget", "Native Row"]),
                ExtensionNativeRow(section: "Footer", keywords: ["Footer Row"]),
            ],
            "com.test.absent": [ExtensionNativeRow(section: "Nowhere")],
        ])
        func rows(_ page: String) -> [SettingsIndexEntry] { index.filter { $0.paneID == "ext:com.test.searchindex|\(page)" } }
        func entry(_ page: String, _ title: String, _ section: String, _ keywords: [String]) -> SettingsIndexEntry {
            SettingsIndexEntry(paneID: "ext:com.test.searchindex|\(page)", paneTitle: title, section: section, keywords: keywords)
        }
        XCTAssertEqual(rows("static"), [
            entry("static", "Static Section", "", ["Loose Row"]),
            entry("static", "Static Section", "First Group", ["Enable Widget", "Native Row"]),
            entry("static", "Static Section", "Second Group", ["API Token"]),
            entry("static", "Static Section", "Footer", ["Footer Row"]),
        ])
        XCTAssertEqual(rows("dyn"), [
            entry("dyn", "Dynamic Section", "", ["Loose Row"]),
            entry("dyn", "Dynamic Section", "First Group", ["Enable Widget", "Native Row"]),
            entry("dyn", "Dynamic Section", "Footer", ["Footer Row"]),
        ])
        XCTAssertFalse(index.contains { $0.section == "Nowhere" })
    }

    /// Every extension `switch extID` gives a native header or footer is in the table, or here with its reason.
    func testEveryNativeExtensionPageIsIndexedOrLeftOutByName() throws {
        let leftOut: Set = [
            "com.prosper.agentsmap", "com.prosper.agentscleanup",   // one line of text while Agent Island is off
            "com.prosper.processlab",   // #3210: the shortcut alone, as every page has one
        ]
        let source = try String(contentsOf: appRoot.appendingPathComponent("Sources/ProsperApp/SettingsWindow.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "switch extID {"))
        let end = try XCTUnwrap(source.range(of: "\n        default:", range: start.upperBound..<source.endIndex))
        let cases = Set(source[start.upperBound..<end.lowerBound].matches(of: /"(com\.prosper\.[^"]+)"/).map { String($0.1) })
        XCTAssertGreaterThan(cases.count, leftOut.count)
        XCTAssertEqual(cases, leftOut.union(extensionNativeSettings.keys), "new page: re-run the generator, or name it in leftOut")
        XCTAssertTrue(leftOut.isDisjoint(with: extensionNativeSettings.keys))
    }

    // MARK: - 8. A result goes to its native section

    private final class Place { var top: CGFloat? }

    /// How the real footers lay out their sections: loose (Calendar, Mouse, Agent Island), in one stack (Window,
    /// Menu Bar), in one stack under a clock (the account pool).
    private enum Shape: CaseIterable { case loose, stack, clock }

    private struct FakeFooter: View {
        let shape: Shape
        let place: Place
        var body: some View {
            switch shape {
            case .loose: Group { sections }
            case .stack: VStack(alignment: .leading, spacing: 16) { sections }
            case .clock: TimelineView(.periodic(from: .now, by: 30)) { _ in VStack(alignment: .leading, spacing: 16) { sections } }
            }
        }
        @ViewBuilder private var sections: some View {
            section(1); section(2); section(3); section(4); section(5); section(6); section(7); section(8)
        }
        private func section(_ n: Int) -> some View {
            NeonSection("Native \(n)") {
                Color.clear.frame(height: 200)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { if n == 5 { place.top = $0 } }
            }
        }
    }

    /// Mounts a page in a window that is never shown, asks for "Native 5" before or after, and gives the place of that
    /// section's top once it is in the page's upper part (or after 3 s, wherever it is then).
    @MainActor
    private func topAfterARequest(pane: String, before: Bool, reduceMotion: Bool, _ name: String,
                                  page: @MainActor (Shape, Place) -> AnyView, shape: Shape) -> (top: CGFloat?, reached: Bool) {
        let router = SettingsFocusRouter.shared, place = Place()
        _ = router.take(pane: pane)
        defer { _ = router.take(pane: pane) }
        let ask = { router.request(SettingsAnchor(pane: pane, section: "Native 5")) }
        if before { ask() }
        let (window, host) = AXTreeSupport.hosted(
            page(shape, place)
                .environment(\.settingsPaneID, pane)
                .environment(\._accessibilityReduceMotion, reduceMotion)
                .frame(width: 600, height: 400),
            CGSize(width: 600, height: 400))
        defer { window.contentView = nil }
        func pump(_ seconds: Double, until done: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            repeat {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            } while !done() && Date() < end
        }
        func reached() -> Bool { place.top.map { (0..<150).contains($0) } == true }
        if !before {
            pump(0.3) { false }
            XCTAssertFalse(reached(), "\(name): on screen before anyone asked")
            ask()
        }
        pump(3) { reached() }
        XCTAssertTrue(router.pending == nil, "\(name): still pending")
        return (place.top, reached())
    }

    /// The router's request reaches a section of a native footer far below the fold, asked before the page is built (a
    /// result on another page) and while it is on screen; also on a dynamic page whose render failed (the fixture's Lua
    /// throws), where the footer stands under the error.
    @MainActor
    func testARequestReachesASectionOfANativeFooter() throws {
        _ = ThemeStore.shared
        let registry = try makeRegistry()
        func extensionPage(_ id: String) throws -> @MainActor (Shape, Place) -> AnyView {
            let (record, section) = try XCTUnwrap(registry.settingsSection(extensionID: "com.test.searchindex", sectionID: id))
            return { shape, place in
                AnyView(ExtensionSettingsPane(registry: registry, record: record, section: section,
                                              footer: AnyView(FakeFooter(shape: shape, place: place))))
            }
        }
        for id in ["static", "dyn"] {
            let page = try extensionPage(id)
            for shape in Shape.allCases {
                for before in [true, false] {
                    let name = "\(id), \(shape), \(before ? "before" : "after") mount"
                    let got = topAfterARequest(pane: "ext:com.test.searchindex|\(id)", before: before, reduceMotion: true, name,
                                               page: page, shape: shape)
                    XCTAssertTrue(got.reached, "\(name): the section's top is at \(got.top.map { "\($0)" } ?? "no place, never built")")
                }
            }
        }
        // With the animation, a window that is never shown may not scroll at all: then a native pane stands still too.
        let page = try extensionPage("static")
        for before in [true, false] {
            let name = "animated, \(before ? "before" : "after") mount"
            let native = topAfterARequest(pane: "native-pane", before: before, reduceMotion: false, "native, \(name)",
                                          page: { shape, place in AnyView(NeonScroll { FakeFooter(shape: shape, place: place) }) }, shape: .stack)
            let got = topAfterARequest(pane: "ext:com.test.searchindex|static", before: before, reduceMotion: false, name,
                                       page: page, shape: .stack)
            print("#3335 \(name): native pane \(native), extension page \(got)")
            XCTAssertEqual(got.reached, native.reached, "\(name): native pane \(native), extension page \(got)")
        }
    }
}
