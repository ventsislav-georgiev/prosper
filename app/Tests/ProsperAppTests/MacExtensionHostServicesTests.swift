import AppKit
import Foundation
import ProsperClipboard
import ProsperExtensions
import ProsperExtensionsMac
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

    private func services(board: NSPasteboard? = nil, box: Box = Box(), pickers: MacPickers = noPicker,
                          workspace: MacWorkspace = noWorkspace) -> MacExtensionHostServices {
        // Rows that write pass their own named board; the rest get the process's private one (released at exit).
        nonisolated(unsafe) let scratch = board ?? ProsperClipboard.Pasteboard.general
        let clipboard = MacClipboard(board: { scratch }, monitorRunning: { box.running },
                                     suppressNextChange: { box.add("suppress") })
        return MacExtensionHostServices(base: EngineExtensionHostServices(defaults: scratchDefaults("machost")),
                                        pickers: pickers, clipboard: clipboard, workspace: workspace,
                                        focusedWindow: { box.add("window"); return nil },
                                        notifier: { title, body in box.add("notify \(title) \(body)") })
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
}
