import AppKit
import Foundation
import ProsperClipboard
import ProsperExtensions
import ProsperExtensionsMac
import UniformTypeIdentifiers
import XCTest
@testable import ProsperApp

/// #2749 (plan #2745 phase 4): MacExtensionHostServices' rows, with no real side effect: the clipboard on a named
/// scratch board, recorders for the monitor, the notifier, the workspace and PanelLink.open, a fake picker, and
/// `{ nil }` for the focused window (no AX call on a real window). No panel, notification or URL ever leaves a row.
final class MacExtensionHostServicesTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var _items: [String] = []
        private var _running = false
        var items: [String] { lock.withLock { _items } }
        var running: Bool {
            get { lock.withLock { _running } }
            set { lock.withLock { _running = newValue } }
        }
        func add(_ s: String) { lock.withLock { _items.append(s) } }
    }

    private static let noWorkspace = MacWorkspace(open: { _, _ in false }, defaultBrowser: { "" })
    private static let noPicker = MacPickers(chooseApp: { nil })

    /// No row asks Accessibility or reads a TCC-protected folder: every one passes fake grants.
    private static let noPermissions = MacPermissions(accessibility: { false }, fullDiskAccess: { false })

    private func services(board: NSPasteboard? = nil, box: Box = Box(), pickers: MacPickers = noPicker,
                          workspace: MacWorkspace = noWorkspace, permissions: MacPermissions = noPermissions,
                          base: (any ExtensionHostServices)? = nil,
                          resources: ExtensionResources? = nil) -> MacExtensionHostServices {
        // Rows that write pass their own named board; the rest get the process's private one (released at exit).
        nonisolated(unsafe) let scratch = board ?? ProsperClipboard.Pasteboard.general
        let clipboard = MacClipboard(board: { scratch }, monitorRunning: { box.running },
                                     suppressNextChange: { box.add("suppress") })
        // No row reaches the shared assertion registry: a fresh one whose create and release are recorders.
        let resources = resources ?? ExtensionResources(createAssertion: { _, _ in 1 }, releaseAssertion: { _ in })
        return MacExtensionHostServices(base: base ?? EngineExtensionHostServices(defaults: scratchDefaults("machost")),
                                        pickers: pickers, clipboard: clipboard, workspace: workspace,
                                        focusedWindow: { box.add("window"); return nil },
                                        notifier: { title, body in box.add("notify \(title) \(body)") },
                                        permissions: permissions, resources: resources)
    }

    // MARK: Clipboard

    /// A write suppresses the next `clipboard.changed` only while a monitor runs; write("") clears the board.
    func testClipboardWriteSuppressesOnlyWhileAMonitorRuns() {
        let board = NSPasteboard(name: NSPasteboard.Name("com.prosper.tests.macclip.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let box = Box()
        let mac = services(board: board, box: box)

        mac.clipboardWrite("stopped")
        XCTAssertEqual(board.string(forType: .string), "stopped")
        XCTAssertEqual(mac.clipboardRead(), "stopped")
        XCTAssertEqual(box.items, [], "no monitor runs: nothing to suppress")

        box.running = true
        mac.clipboardWrite("running")
        XCTAssertEqual(mac.clipboardRead(), "running")
        XCTAssertEqual(box.items, ["suppress"], "a running monitor drops the write's own change")

        mac.clipboardWrite("")
        XCTAssertTrue(board.string(forType: .string) == nil, "write(\"\") leaves the board empty")
        XCTAssertEqual(box.items.count, 2)
    }

    // MARK: PanelLink default

    /// installDefaults() sets PanelLink.open only when nothing set it, a second call keeps the first, and it never
    /// replaces the app's opener. A link that is not http(s) never reaches the opener. Recorders only; restored after.
    func testPanelLinkDefaultIsSetOnlyWhenUnsetAndNeverOverwritesTheApps() throws {
        let saved = PanelLink.open, savedSet = PanelLink.openSet
        defer { PanelLink.open = saved; PanelLink.openSet = savedSet }
        let box = Box()
        let page = try XCTUnwrap(URL(string: "https://example.com/a"))

        PanelLink.openSet = false
        MacExtensionHostServices.installDefaults(opener: { box.add("first \($0.absoluteString)") })
        MacExtensionHostServices.installDefaults(opener: { box.add("second \($0.absoluteString)") })
        PanelLinks.openLive(page)
        let actions = PanelActions(onAction: { _, _, _ in }, openLink: { PanelLinks.openLive($0) })
        actions.open(try XCTUnwrap(URL(string: "file:///Users/example/c")))
        XCTAssertEqual(box.items, ["first https://example.com/a"], "set once; a refused link reaches no opener")

        PanelLink.open = { box.add("app \($0.absoluteString)") }
        MacExtensionHostServices.installDefaults(opener: { box.add("default \($0.absoluteString)") })
        PanelLinks.openLive(page)
        XCTAssertEqual(box.items.last, "app https://example.com/a", "the app's opener stays")
        XCTAssertEqual(box.items.count, 2)
    }

    // MARK: Notify

    /// notify returns before the notifier (UNUserNotificationCenter in the live one) under XCTest and with no bundle.
    func testNotifyGuardReturnsBeforePostingUnderXCTest() {
        let box = Box()
        services(box: box).notify(title: "t", body: "b")
        XCTAssertEqual(box.items, [], "nothing posted under XCTest")
        XCTAssertTrue(MacExtensionHostServices.underXCTest)
        XCTAssertTrue(MacExtensionHostServices.mayNotify(bundleID: "com.example.app", underXCTest: false))
        XCTAssertFalse(MacExtensionHostServices.mayNotify(bundleID: "com.example.app", underXCTest: true))
        XCTAssertFalse(MacExtensionHostServices.mayNotify(bundleID: nil, underXCTest: false))
    }

    // MARK: chooseApp

    /// The picked bundle answers {bundleID, name}; a cancel or a folder that is no app bundle answers "".
    func testChooseAppGoesThroughAFakePicker() throws {
        let dir = tempDir("macpicker")
        let app = dir.appendingPathComponent("Picked.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": "com.example.picked", "CFBundleName": "Picked Name",
                                    "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let plain = dir.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)

        let picked = services(pickers: MacPickers(chooseApp: { app })).chooseApp()
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(picked.utf8)) as? [String: String])
        XCTAssertEqual(obj, ["bundleID": "com.example.picked", "name": "Picked Name"])
        XCTAssertEqual(services(pickers: MacPickers(chooseApp: { nil })).chooseApp(), "", "cancelled")
        XCTAssertEqual(services(pickers: MacPickers(chooseApp: { plain })).chooseApp(), "", "not an app bundle")
    }

    // MARK: Window frame (nil path only)

    func testWindowFrameRowsAnswerTheNilPathWithNoFocusedWindow() {
        let box = Box()
        let mac = services(box: box)
        XCTAssertTrue(mac.focusedWindowFrame() == nil)
        XCTAssertFalse(mac.setFocusedWindowFrame(x: 0, y: 0, width: 100, height: 100))
        XCTAssertEqual(box.items, ["window", "window"], "both asked the seam, never a real window")
    }

    // MARK: URLs

    func testURLOpenIsPlainThroughTheWorkspaceSeam() {
        let box = Box()
        let workspace = MacWorkspace(open: { url, bundleID in box.add("\(url.absoluteString) \(bundleID ?? "-")"); return true },
                                     defaultBrowser: { "com.example.browser" })
        let mac = services(workspace: workspace)
        XCTAssertTrue(mac.urlOpen("https://example.com/a", bundleID: "com.example.browser"))
        XCTAssertTrue(mac.urlOpen("https://example.com/b", bundleID: nil))
        XCTAssertFalse(mac.urlOpen("no scheme", bundleID: nil), "not a URL with a scheme: nothing opened")
        XCTAssertEqual(box.items, ["https://example.com/a com.example.browser", "https://example.com/b -"])
        XCTAssertEqual(mac.urlDefaultBrowser(), "com.example.browser")
    }

    // MARK: Forwarding and Prosper's wiring

    /// A row the Mac layer does not answer goes to `base` (a pref round-trips on the scratch suite).
    func testOtherRowsForwardToTheEngineBase() {
        let mac = services()
        mac.prefSet(extensionID: "com.example.mac", key: "k", value: "v")
        XCTAssertEqual(mac.prefGet(extensionID: "com.example.mac", key: "k"), "v")
    }

    /// Prosper's services sit on the Mac layer, which sits on the engine's, and keep their own urlOpen.
    func testLiveServicesBaseIsTheMacLayerOverTheEngine() throws {
        let live = LiveExtensionHostServices(defaults: scratchDefaults("livemac"))
        let mac = try XCTUnwrap(live.base as? MacExtensionHostServices, "Live's base is the Mac layer")
        XCTAssertTrue(mac.base is EngineExtensionHostServices, "the Mac layer's base is the engine's")
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Extensions/LiveExtensionHostServices.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("func urlOpen(_ url: String, bundleID: String?) -> Bool { URLServices.open(url, bundleID: bundleID) }"))
        XCTAssertFalse(source.contains("func clipboardWrite("), "the write moved to the Mac layer")
        XCTAssertFalse(source.contains("UNUserNotificationCenter"), "notify moved to the Mac layer")
    }

    // MARK: Privacy grants (#2750 5b)

    /// The Mac default answers accessibility and full disk access through its seam, and false for every grant that
    /// is the app's (lid-helper, calendar, automation) or unknown, even while both fakes say granted.
    func testPermissionGrantedAnswersAccessibilityAndFullDiskAccessOnlyThroughTheSeam() {
        let box = Box()
        let granted = MacPermissions(accessibility: { box.add("ax"); return true },
                                     fullDiskAccess: { box.add("fda"); return true })
        let mac = services(permissions: granted)
        XCTAssertTrue(mac.permissionGranted("accessibility"))
        XCTAssertTrue(mac.permissionGranted("full-disk-access"))
        XCTAssertFalse(mac.permissionGranted("lid-helper"), "the lid helper is the app's")
        XCTAssertFalse(mac.permissionGranted("calendar"), "calendar is the app's")
        XCTAssertFalse(mac.permissionGranted("automation"))
        XCTAssertFalse(mac.permissionGranted("unknown"))
        XCTAssertEqual(box.items, ["ax", "fda"], "only the two grants asked the seam")

        let denied = services(permissions: MacPermissions(accessibility: { false }, fullDiskAccess: { false }))
        XCTAssertFalse(denied.permissionGranted("accessibility"))
        XCTAssertFalse(denied.permissionGranted("full-disk-access"))
    }

    /// One full disk access rule: PermissionsManager forwards to MacPermissions. Fake probes only (the real ones read
    /// TCC-protected folders): a missing first folder lets the second decide, a denied first one decides.
    func testPermissionsManagerForwardsFullDiskAccessToTheMacRule() {
        let missingThenReadable: [() -> MacPermissions.FDAProbeResult] = [{ .missing }, { .readable }]
        let deniedThenReadable: [() -> MacPermissions.FDAProbeResult] = [{ .denied }, { .readable }]
        XCTAssertTrue(MacPermissions.hasFullDiskAccess(probes: missingThenReadable))
        XCTAssertTrue(PermissionsManager.hasFullDiskAccess(probes: missingThenReadable), "the app forwards")
        XCTAssertFalse(MacPermissions.hasFullDiskAccess(probes: deniedThenReadable))
        XCTAssertFalse(PermissionsManager.hasFullDiskAccess(probes: deniedThenReadable), "the app forwards")
    }

    // MARK: App picker filter (#2750 5b)

    @MainActor
    private final class FakePanel: AppPickerPanel {
        var allowedContentTypes: [UTType] = []
        var allowsMultipleSelection = true
        var directoryURL: URL?
    }

    /// The live picker's settings, on a fake panel: applications only, one at a time, in /Applications. No
    /// NSOpenPanel is made and nothing is shown.
    @MainActor
    func testAppPickerFiltersToApplicationsWithoutAPanel() {
        let panel = FakePanel()
        MacPickers.configureAppPanel(panel)
        XCTAssertEqual(panel.allowedContentTypes, [.application])
        XCTAssertFalse(panel.allowsMultipleSelection)
        XCTAssertEqual(panel.directoryURL?.path, "/Applications")
    }

    // MARK: resetResources order (#2750 5b)

    /// A base that records its reset, then forwards to the engine's.
    private final class RecordingBase: ExtensionHostServicesForwarding, @unchecked Sendable {
        let base: any ExtensionHostServices
        let box: Box
        init(box: Box, base: any ExtensionHostServices) {
            self.base = base
            self.box = box
        }
        func resetResources(extensionID: String) {
            box.add("base \(extensionID)")
            base.resetResources(extensionID: extensionID)
        }
    }

    /// resetResources runs `base` first, then releases this extension's power assertions (recorders: no real
    /// assertion); another extension's assertion stays held.
    func testResetResourcesRunsBaseFirstThenReleasesTheAssertions() {
        let box = Box()
        let ids = Box()
        let resources = ExtensionResources(createAssertion: { _, _ in
            ids.add("x")
            return UInt32(ids.items.count)
        }, releaseAssertion: { box.add("release \($0)") })
        let engine = EngineExtensionHostServices(defaults: scratchDefaults("machostbase"))
        let mac = services(base: RecordingBase(box: box, base: engine), resources: resources)
        mac.caffeinatePreventIdleSleep(extensionID: "com.example.r", kind: "display", on: true)
        mac.caffeinatePreventIdleSleep(extensionID: "com.example.r", kind: "system", on: true, owner: 3)
        mac.caffeinatePreventIdleSleep(extensionID: "com.example.other", kind: "display", on: true)
        XCTAssertTrue(resources.holdsAssertion(extID: "com.example.r", kind: "display"))
        XCTAssertEqual(box.items, [], "nothing released or reset yet")

        mac.resetResources(extensionID: "com.example.r")
        XCTAssertEqual(box.items.first, "base com.example.r", "base runs first")
        XCTAssertEqual(box.items.count, 3)
        XCTAssertEqual(Set(box.items.dropFirst()), ["release 1", "release 2"], "both of its assertions released")
        XCTAssertFalse(resources.holdsAssertion(extID: "com.example.r", kind: "display"))
        XCTAssertFalse(resources.holdsAssertion(extID: "com.example.r", kind: "system"))
        XCTAssertTrue(resources.holdsAssertion(extID: "com.example.other", kind: "display"), "another's stays")
        resources.releaseAll(extID: "com.example.other")
    }
}
