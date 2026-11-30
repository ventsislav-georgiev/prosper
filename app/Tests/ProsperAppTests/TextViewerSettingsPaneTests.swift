import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import ProsperApp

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
    private final class InertServices: ExtensionHostServices, @unchecked Sendable {
        func clipboardRead() -> String? { nil }
        func clipboardWrite(_ text: String) {}
        func clipboardHistory(limit: Int) -> [String] { [] }
        func llmComplete(_ prompt: String) async -> String { "" }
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

    /// #2206: a section with nothing rendered yet (a dynamic section whose render gives nothing back: Paste Plain has
    /// no settings_render) draws ONE hand trace loader read as "Loading…", not the system spinner; a page that
    /// rendered (the static Text Viewer page) draws none. Never-shown windows. Red at TIP (ProgressView); mutant
    /// 2206-settings-spinner fails here.
    func testASectionWithNothingYetDrawsTheTraceLoaderAndARenderedPageNone() throws {
        _ = install()
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let r = registry("tvpane-loader")
        let (record, section) = try textViewerPage(r)
        let dynamic = SettingsSection(id: "dyn", title: "Dynamic", icon: nil, accent: nil, subtitle: nil, placement: nil,
                                      dynamic: true, controls: nil)
        let other = try XCTUnwrap(r.record(id: Self.otherID))   // no settings_render: its render gives nothing back
        let (win, host) = AXTreeSupport.hosted(ExtensionSettingsPane(registry: r, record: other, section: dynamic),
                                               CGSize(width: 600, height: 600))
        defer { win.contentView = nil; win.close() }
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host, want: 1).count, 1, "one loader while the section has nothing")
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.named(ProsperLoadingPane.loading) } }
        XCTAssertTrue(tree.contains { $0.named(ProsperLoadingPane.loading) }, "spoken Loading…: \(tree.map(\.names))")
        XCTAssertFalse(win.isVisible, "never shown")

        let (win2, host2) = AXTreeSupport.hosted(ExtensionSettingsPane(registry: r, record: record, section: section),
                                                 CGSize(width: 600, height: 1600))
        defer { win2.contentView = nil; win2.close() }
        _ = AXTreeSupport.poll(host2) { Self.has($0, Self.infoTitle) }
        XCTAssertEqual(XrayDrawerLoaderTests.loaders(host2, want: 0).count, 0, "a rendered page: no loader")
    }
}
