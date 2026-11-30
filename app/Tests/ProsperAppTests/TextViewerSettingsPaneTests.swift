import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import ProsperApp

/// #2213: a trusted (system) test extension whose settings_render answers by section id: "nil" returns nil, "boom"
/// throws (its message carries a path the pane must not show), "bad" returns a string that is no settings tree,
/// "held" waits on host.llm.complete (a fake that holds until the row opens it) and then returns nil.
enum RenderMissExtension {
    static let id = "com.test.rendermiss"
    static let toml = """
    [extension]
    id = "com.test.rendermiss"
    name = "rendermiss"
    title = "Render Miss"
    description = "demo"
    version = "1.0.0"
    author = "test"
    system = true

    [extension.host]
    min_version = "2.0.0"
    api_level = 1

    [extension.entry]
    main = "init.lua"

    [[contributes.commands]]
    id = "rendermiss.noop"
    title = "Noop"
    mode = "no-view"
    match = "^__never__"

    [[contributes.settings_sections]]
    id = "nil"
    title = "Nothing"
    dynamic = true
    """
    static let lua = """
    function settings_render(section_id, state)
        if section_id == "held" then host.llm.complete("hold"); return nil end
        if section_id == "boom" then error("render blew up at /Users/example/rendermiss/init.lua") end
        if section_id == "bad" then return "not a settings tree" end
        return nil
    end
    """

    static func write(in parent: URL) throws {
        let d = parent.appendingPathComponent("rendermiss", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try toml.write(to: d.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try lua.write(to: d.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
    }

    static func section(_ id: String) -> SettingsSection {
        SettingsSection(id: id, title: "Dynamic", icon: nil, accent: nil, subtitle: nil, placement: nil,
                        dynamic: true, controls: nil)
    }
}

/// #2213: holds every caller of `wait()` until `open()`; `entered` once one is waiting (or passed).
final class RenderHold: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false, entered = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var isEntered: Bool { lock.withLock { entered } }
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let go: Bool = lock.withLock {
                entered = true
                if !opened { waiting.append(c) }
                return opened
            }
            if go { c.resume() }
        }
    }
    func open() {
        let all: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            defer { waiting = [] }
            return waiting
        }
        all.forEach { $0.resume() }
    }
}

/// #1134 round 3 (QA 871 F1): the Default App section is on the Text Viewer's Settings page, built through
/// ExtensionSettingsPane itself, and only there. Every row runs against `FakeDefaultApps` and never presses
/// the button; no row builds `WorkspaceDefaultApps` or changes a default handler on this Mac.
@MainActor
final class TextViewerSettingsPaneTests: XCTestCase {

    /// Reads answer nil; a set is only recorded (no row presses the button, so none is expected).
    private final class FakeDefaultApps: DefaultAppHandlers {
        private(set) var sets = 0
        func defaultApp(for type: UTType) -> URL? { nil }
        func setDefault(_ app: URL, for type: UTType, done: @escaping @Sendable (Error?) -> Void) { sets += 1 }
    }

    /// Host services that do nothing: the static section's prefValue reads go here (nil), not to any defaults.
    /// #2213: host.llm.complete waits on `hold` (only the render-miss extension's "held" section calls it).
    private final class InertServices: ExtensionHostServices, @unchecked Sendable {
        let hold = RenderHold()
        func clipboardRead() -> String? { nil }
        func clipboardWrite(_ text: String) {}
        func clipboardHistory(limit: Int) -> [String] { [] }
        func llmComplete(_ prompt: String) async -> String { await hold.wait(); return "" }
        func llmTranslate(_ text: String, target: String, source: String?) async -> String { "" }
        func llmChat(_ prompt: String) async -> String { "" }
        func shellRun(_ command: String) async -> String { "" }
        func httpRequest(method: String, url: String, headers: [String: String],
                         body: String?, timeout: TimeInterval) async -> HTTPResponse? { nil }
        func currentEpochSeconds() -> Double { 0 }
        func focusedWindowFrame() -> WindowFrame? { nil }
        func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool { false }
        func prefGet(extensionID: String, key: String) -> String? { nil }
        func prefSet(extensionID: String, key: String, value: String) {}
        func notify(title: String, body: String) {}
        func listDirectories(_ path: String) -> [String] { [] }
    }

    /// The Text Viewer manifest's info row: the pane has rendered its own sections once this is in the tree.
    private static let infoTitle = "Open Markdown and text files from Finder's Open With menu"
    private static let otherID = "com.prosper.pasteplain"

    /// Puts a fake behind the seam for the rest of the row (under XCTest the seam is nil otherwise).
    private func install() -> FakeDefaultApps {
        XCTAssertTrue(TextViewerDefaultApp.handlers == nil, "the real seam is never built under XCTest")
        let fake = FakeDefaultApps()
        TextViewerDefaultApp.handlers = fake
        addTeardownBlock { @MainActor in TextViewerDefaultApp.handlers = nil }
        return fake
    }

    private func extensionsDir() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/Resources/extensions", isDirectory: true)
    }

    /// The bundled extensions, a temp user folder and scratch defaults: never the operator's own.
    private func registry(_ label: String) -> ExtensionRegistry {
        let r = ExtensionRegistry(systemDir: extensionsDir(), userDir: tempDir(label),
                                  defaults: scratchDefaults(label), services: InertServices())
        r.discover()
        return r
    }

    /// #2213: only the render-miss test extension, in a temp system folder (trusted); the hold opens at teardown.
    private func missRegistry(_ label: String) throws -> (ExtensionRegistry, RenderHold) {
        let systemRoot = tempDir(label)
        try RenderMissExtension.write(in: systemRoot)
        let services = InertServices()
        addTeardownBlock { services.hold.open() }   // a failed row never leaves the lane waiting
        let r = ExtensionRegistry(systemDir: systemRoot, userDir: tempDir(label + "-user"), hostVersion: "2.0.0",
                                  defaults: scratchDefaults(label), services: services, callTimeout: 30)
        r.discover()
        XCTAssertTrue(r.record(id: RenderMissExtension.id) != nil, "the test extension was discovered")
        return (r, services.hold)
    }

    private typealias AXItem = AXTreeNode

    private static func has(_ items: [AXItem], _ s: String) -> Bool {
        items.contains { $0.label == s || $0.title == s || $0.value == s }
    }

    private static func hasButton(_ items: [AXItem]) -> Bool {
        items.contains { $0.role == "AXButton" && ($0.label == TextViewerDefaultAppSection.buttonTitle
                                                   || $0.title == TextViewerDefaultAppSection.buttonTitle) }
    }

    /// The pane hosted in a never-shown window, tall enough that the lazy column builds its footer;
    /// the tree once `ready` holds (or after 5 s). SwiftUI builds it once this process (only) is asked to.
    private func tree(_ pane: ExtensionSettingsPane, ready: ([AXItem]) -> Bool) -> [AXItem] {
        AXTreeSupport.tree(pane.frame(width: 600, height: 1600), CGSize(width: 600, height: 1600), until: ready)
    }

    private func textViewerPage(_ r: ExtensionRegistry) throws -> (ExtensionRecord, SettingsSection) {
        try XCTUnwrap(r.settingsSection(extensionID: TextViewerDefaultApp.extensionID, sectionID: "textviewer"))
    }

    /// Row 1: the Text Viewer's own page, built as SettingsWindow builds it (no caller footer), shows the
    /// Default App section's button. Opening the page sets nothing.
    func testTextViewerPageShowsTheDefaultAppButton() throws {
        let fake = install()
        let r = registry("tvpane-own")
        let (record, section) = try textViewerPage(r)
        let items = tree(ExtensionSettingsPane(registry: r, record: record, section: section),
                         ready: { Self.has($0, Self.infoTitle) && Self.hasButton($0) })
        XCTAssertTrue(Self.has(items, Self.infoTitle), "the manifest's own row rendered")
        XCTAssertTrue(Self.hasButton(items), "the Default App section is on the Text Viewer page")
        XCTAssertEqual(fake.sets, 0, "showing the page sets nothing")
    }

    /// Row 2: the same section under another extension's record: the page renders, the button is not on it.
    /// It waits the full 5 s bound by design: the page has no mark of an empty footer slot, and an absence
    /// needs a bound (a long one can only make the row pass late, never wrongly).
    func testAnotherExtensionsPageHasNoDefaultAppButton() throws {
        let fake = install()
        let r = registry("tvpane-other")
        let (_, section) = try textViewerPage(r)
        let other = try XCTUnwrap(r.record(id: Self.otherID))
        let items = tree(ExtensionSettingsPane(registry: r, record: other, section: section),
                         ready: { Self.has($0, Self.infoTitle) && Self.hasButton($0) })
        XCTAssertTrue(Self.has(items, Self.infoTitle), "the page rendered before absence is read")
        XCTAssertFalse(Self.hasButton(items), "no Default App section for \(Self.otherID)")
        XCTAssertEqual(fake.sets, 0)
    }

    /// Row 3: a caller's own footer wins over the Text Viewer's (pageFooter is `footer ?? …`).
    func testACallersFooterWins() throws {
        let fake = install()
        let r = registry("tvpane-caller")
        let (record, section) = try textViewerPage(r)
        let mine = "Caller footer"
        let items = tree(ExtensionSettingsPane(registry: r, record: record, section: section,
                                               footer: AnyView(Text(mine))),
                         ready: { Self.has($0, Self.infoTitle) && Self.has($0, mine) })
        XCTAssertTrue(Self.has(items, Self.infoTitle))
        XCTAssertTrue(Self.has(items, mine), "the caller's footer is on the page")
        XCTAssertFalse(Self.hasButton(items), "and the Text Viewer's is not")
        XCTAssertEqual(fake.sets, 0)
    }

    /// #2206 + #2213: a dynamic section whose render is in flight (settings_render waits on host.llm.complete, held by
    /// the fake) draws ONE hand trace loader read as "Loading…", not the system spinner, and no final line; once the
    /// render answers (nil) the loader goes and "Nothing to show" stays. A page that rendered (the static Text Viewer
    /// page) draws none. Never-shown windows. Red at TIP: after the hold opens the loader stays (TIP keeps it forever);
    /// mutants 2206-settings-spinner, 2213-in-flight-final and 2213-loader-always fail here.
    func testASectionWithNothingYetDrawsTheTraceLoaderAndARenderedPageNone() throws {
        _ = install()
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (m, hold) = try missRegistry("tvpane-held")
        let held = try XCTUnwrap(m.record(id: RenderMissExtension.id))
        let (win, host) = AXTreeSupport.hosted(
            ExtensionSettingsPane(registry: m, record: held, section: RenderMissExtension.section("held")),
            CGSize(width: 600, height: 600))
        defer { win.contentView = nil; win.close() }
        let deadline = Date().addingTimeInterval(5)
        while !hold.isEntered && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(hold.isEntered, "the render is in flight, waiting on host.llm.complete")
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host, want: 1).count, 1, "one loader while the render is in flight")
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.named(ProsperLoadingPane.loading) } }
        XCTAssertTrue(tree.contains { $0.named(ProsperLoadingPane.loading) }, "spoken Loading…: \(tree.map(\.names))")
        XCTAssertFalse(Self.has(tree, ExtensionSettingsPane.nothingToShow), "no final line while in flight")
        XCTAssertFalse(win.isVisible, "never shown")

        hold.open()
        let done = AXTreeSupport.poll(host) { Self.has($0, ExtensionSettingsPane.nothingToShow) }
        XCTAssertTrue(Self.has(done, ExtensionSettingsPane.nothingToShow), "answered nil: \(done.map(\.names))")
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host, want: 0).count, 0, "the loader ends with the answer")

        let r = registry("tvpane-loader")
        let (record, section) = try textViewerPage(r)
        let (win2, host2) = AXTreeSupport.hosted(ExtensionSettingsPane(registry: r, record: record, section: section),
                                                 CGSize(width: 600, height: 1600))
        defer { win2.contentView = nil; win2.close() }
        _ = AXTreeSupport.poll(host2) { Self.has($0, Self.infoTitle) }
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host2, want: 0).count, 0, "a rendered page: no loader")
    }

    /// #2213: a settings_render that returns nil ends in "Nothing to show" with no loader and no failure line.
    /// Red at TIP (the loader forever); mutants 2213-nil-keeps-loader, 2213-nil-as-failed, 2213-loader-always.
    func testANilRenderEndsInNothingToShowAndNoLoader() throws {
        _ = install()
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (m, _) = try missRegistry("tvpane-nil")
        let record = try XCTUnwrap(m.record(id: RenderMissExtension.id))
        let (win, host) = AXTreeSupport.hosted(
            ExtensionSettingsPane(registry: m, record: record, section: RenderMissExtension.section("nil")),
            CGSize(width: 600, height: 600))
        defer { win.contentView = nil; win.close() }
        let tree = AXTreeSupport.poll(host) { Self.has($0, ExtensionSettingsPane.nothingToShow) }
        XCTAssertTrue(Self.has(tree, ExtensionSettingsPane.nothingToShow), "the final line: \(tree.map(\.names))")
        XCTAssertFalse(Self.has(tree, ExtensionRegistry.renderFailed), "nil is not a failure")
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host, want: 0).count, 0, "no loader after the answer")
    }

    /// #2213: a settings_render that throws shows the failure line, not the loader, not "Nothing to show", and not
    /// the Lua error's own text (it carries a path). Red at TIP (the loader forever); mutants 2213-failed-dropped,
    /// 2213-failed-as-nothing, 2213-lane-throw-as-nil, 2213-registry-failed-as-nothing, 2213-loader-always.
    func testAnErroringRenderShowsTheFailureAndNoLoader() throws {
        _ = install()
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (m, _) = try missRegistry("tvpane-boom")
        let record = try XCTUnwrap(m.record(id: RenderMissExtension.id))
        let (win, host) = AXTreeSupport.hosted(
            ExtensionSettingsPane(registry: m, record: record, section: RenderMissExtension.section("boom")),
            CGSize(width: 600, height: 600))
        defer { win.contentView = nil; win.close() }
        let tree = AXTreeSupport.poll(host) { Self.has($0, ExtensionRegistry.renderFailed) }
        XCTAssertTrue(Self.has(tree, ExtensionRegistry.renderFailed), "the failure line: \(tree.map(\.names))")
        XCTAssertFalse(Self.has(tree, ExtensionSettingsPane.nothingToShow), "a failure is not 'nothing'")
        XCTAssertFalse(tree.contains { ($0.label + $0.title + $0.value).contains("/Users/example") },
                       "the Lua error text is not shown")
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host, want: 0).count, 0, "no loader after the failure")
    }
}
