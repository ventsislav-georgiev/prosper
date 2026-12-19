@testable import ProsperExtensions
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import ProsperApp

/// #2213: a trusted (system) test extension whose settings_render answers by section id: "nil" returns nil, "boom"
/// throws (its message carries a path the pane must not show), "bad" returns a string that is no settings tree,
/// "held" waits on host.llm.complete (a fake that holds until the row opens it) and then returns nil; #2217: "held2"
/// does the same on a second hold.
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
        if section_id == "held2" then host.llm.complete("hold2"); return nil end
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
    /// #2217: and on `hold2` for its "held2" section.
    private final class InertServices: ExtensionHostServices, @unchecked Sendable {
        let hold = RenderHold()
        let hold2 = RenderHold()
        func clipboardRead() -> String? { nil }
        func clipboardWrite(_ text: String) {}
        func clipboardHistory(limit: Int) -> [String] { [] }
        func llmComplete(_ prompt: String) async -> String { await (prompt == "hold2" ? hold2 : hold).wait(); return "" }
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

    /// #2213: only the render-miss test extension, in a temp system folder (trusted); the holds open at teardown.
    private func missRegistry(_ label: String) throws -> (ExtensionRegistry, RenderHold) {
        let (r, hold, _) = try missRegistry2(label)
        return (r, hold)
    }

    /// #2217: missRegistry with the second hold ("held2") too.
    private func missRegistry2(_ label: String) throws -> (ExtensionRegistry, RenderHold, RenderHold) {
        let systemRoot = tempDir(label)
        try RenderMissExtension.write(in: systemRoot)
        let services = InertServices()
        addTeardownBlock { services.hold.open(); services.hold2.open() }   // a failed row never leaves the lane waiting
        let r = ExtensionRegistry(systemDir: systemRoot, userDir: tempDir(label + "-user"), hostVersion: "2.0.0",
                                  defaults: scratchDefaults(label), services: services, callTimeout: 30)
        r.discover()
        XCTAssertTrue(r.record(id: RenderMissExtension.id) != nil, "the test extension was discovered")
        return (r, services.hold, services.hold2)
    }

    /// #2217: runs the main run loop (the pane's and the rows' main-actor tasks) until `done`, or 5 s.
    private func spin(_ what: String, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !done() && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(done(), what)
    }

    /// #2217: the extension reloads (off and on again, as a re-enable does): its lane epoch moves on, it is live again.
    private func reload(_ r: ExtensionRegistry) throws {
        try r.setEnabled(false, id: RenderMissExtension.id)
        try r.setEnabled(true, id: RenderMissExtension.id)
        XCTAssertTrue(r.record(id: RenderMissExtension.id)?.isLive == true, "live again after the reload")
    }

    /// #2217: a render answer a row's own task keeps.
    @MainActor private final class RenderBox { var value: ExtensionRegistry.SettingsRender? }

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
        // #2246: was ready only with the button (the absence read here), so a green run always waited out the 5 s ceiling.
        let items = tree(ExtensionSettingsPane(registry: r, record: other, section: section),
                         ready: AXTreeSupport.absence(shown: { Self.has($0, Self.infoTitle) }, wrong: { Self.hasButton($0) }))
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

    /// #2217: the pane's render is queued behind a held call when the extension reloads, so the lane's epoch guard
    /// refuses it. The pane ends in the re-rendered answer (settings_render returns nil: "Nothing to show"), asked once
    /// more on the new generation, not in the failure line. Red at TIP (the failure line until reopened); mutant
    /// 2217-superseded-not-retried fails here, 2217-guard-as-failed too (TIP's .failed at the epoch guard).
    func testARenderSupersededByAReloadEndsInTheReRenderedAnswer() throws {
        _ = install()
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (m, hold) = try missRegistry("tvpane-superseded")
        let id = RenderMissExtension.id
        Task { _ = await m.renderSettingsResult(extensionID: id, sectionID: "held") }   // blocks the lane
        spin("the lane is busy with the held render") { hold.isEntered }
        let record = try XCTUnwrap(m.record(id: id))
        let (win, host) = AXTreeSupport.hosted(
            ExtensionSettingsPane(registry: m, record: record, section: RenderMissExtension.section("nil")),
            CGSize(width: 600, height: 600))
        defer { win.contentView = nil; win.close() }
        spin("the pane's render is queued behind it") { m.settingsRenderAsks == 2 }
        try reload(m)
        hold.open()
        let tree = AXTreeSupport.poll(host) {
            Self.has($0, ExtensionSettingsPane.nothingToShow) || Self.has($0, ExtensionRegistry.renderFailed)
        }
        XCTAssertTrue(Self.has(tree, ExtensionSettingsPane.nothingToShow), "the re-rendered answer: \(tree.map(\.names))")
        XCTAssertFalse(Self.has(tree, ExtensionRegistry.renderFailed), "a superseded render is not a failure")
        XCTAssertEqual(m.settingsRenderAsks, 3, "the held one, the superseded one and its one retry")
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host, want: 0).count, 0, "no loader after the answer")
    }

    /// #2217: the retry is bounded: a render superseded, then its retry superseded by a second reload, fails (four
    /// asks: held, the render, its retry, held2), never a third ask. Mutant 2217-retry-unbounded fails here (a fifth
    /// ask answers nil).
    func testASupersededRenderIsAskedAgainOnlyOnce() throws {
        let (m, hold, hold2) = try missRegistry2("tvpane-superseded-twice")
        let id = RenderMissExtension.id
        let box = RenderBox()
        Task { _ = await m.renderSettingsResult(extensionID: id, sectionID: "held") }
        spin("the lane is busy with the held render") { hold.isEntered }
        Task { box.value = await m.renderSettingsResult(extensionID: id, sectionID: "nil") }
        spin("the render is queued behind it") { m.settingsRenderAsks == 2 }
        try reload(m)
        Task { _ = await m.renderSettingsResult(extensionID: id, sectionID: "held2") }   // queued on the new epoch
        spin("held2 is queued") { m.settingsRenderAsks == 3 }
        hold.open()   // the render is superseded; its retry queues behind held2, which holds the lane
        spin("the retry is queued and held2 holds the lane") { m.settingsRenderAsks == 4 && hold2.isEntered }
        try reload(m)
        hold2.open()  // the retry is superseded too
        spin("the render answered") { box.value != nil }
        XCTAssertTrue(box.value == .failed(ExtensionRegistry.renderFailed), "superseded twice: \(String(describing: box.value))")
        XCTAssertEqual(m.settingsRenderAsks, 4, "one retry, no more")
    }

    /// #2217: a real failure (settings_render throws) is not asked again: one ask, the failure. Mutant
    /// 2217-retry-on-failure fails here.
    func testARealFailureIsNotAskedAgain() async throws {
        let (m, _) = try missRegistry("tvpane-boom-once")
        let boom = await m.renderSettingsResult(extensionID: RenderMissExtension.id, sectionID: "boom")
        XCTAssertTrue(boom == .failed(ExtensionRegistry.renderFailed), "a real failure still fails: \(boom)")
        XCTAssertEqual(m.settingsRenderAsks, 1, "no retry for a failure")
    }

    /// #2217: VoiceOver reads the failure line as its text alone: no image element beside it (the triangle is hidden),
    /// so the failure pane has no more AXImage nodes than the "Nothing to show" pane, and the reason is one node.
    /// "Nothing to show" is one text node too. Mutant 2217-triangle-shown fails here.
    func testTheFailureLineReadsAsItsTextOnly() throws {
        _ = install()
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let (m, _) = try missRegistry("tvpane-ax-line")
        let record = try XCTUnwrap(m.record(id: RenderMissExtension.id))
        func shown(_ section: String, _ line: String) -> [AXItem] {
            let (win, host) = AXTreeSupport.hosted(
                ExtensionSettingsPane(registry: m, record: record, section: RenderMissExtension.section(section)),
                CGSize(width: 600, height: 600))
            defer { win.contentView = nil; win.close() }
            return AXTreeSupport.poll(host) { Self.has($0, line) }.filter { !$0.ignored }
        }
        let failed = shown("boom", ExtensionRegistry.renderFailed)
        let nothing = shown("nil", ExtensionSettingsPane.nothingToShow)
        XCTAssertEqual(failed.filter { $0.named(ExtensionRegistry.renderFailed) }.count, 1, "one element: \(failed.map(\.names))")
        XCTAssertEqual(nothing.filter { $0.named(ExtensionSettingsPane.nothingToShow) }.count, 1,
                       "one element: \(nothing.map(\.names))")
        let images = { (t: [AXItem]) in t.filter { $0.role == "AXImage" }.count }
        XCTAssertEqual(images(failed), images(nothing), "no symbol element on the failure line: \(failed.map(\.role))")
        XCTAssertFalse(failed.contains { n in n.names.contains { $0.localizedCaseInsensitiveContains("exclamationmark")
            || $0.localizedCaseInsensitiveContains("triangle") || $0.localizedCaseInsensitiveContains("warning") } },
                       "no symbol name is read: \(failed.map(\.names))")
    }
}
