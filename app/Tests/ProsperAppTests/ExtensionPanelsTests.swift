@testable import ProsperExtensions
import AppKit
import XCTest
import LuaRuntime
@testable import ProsperApp
import ProsperShortcuts

// #2619: Lua live panels. Every row here is offscreen: the panels get a recording presenter (no window is built,
// shown, ordered front or made key), a fake clock, a scratch defaults suite and fake host services. No row touches
// ExtensionPanels.shared, the pasteboard or the person's defaults.

// MARK: - Fixtures

private func panelView(_ json: String) throws -> ViewContribution {
    try JSONDecoder().decode(ViewContribution.self, from: Data(json.utf8))
}

private let listJSON = #"{"type":"list","items":[{"id":"a","title":"A"}]}"#
private func listTree(_ title: String) -> String { #"{"type":"list","items":[{"id":"\#(title)","title":"\#(title)"}]}"# }

/// Records what the panels ask of the windows. Nothing here is AppKit.
@MainActor
private final class PanelPresenterRecorder: ExtensionPanelPresenting {
    enum Call: Equatable {
        case show(String, NSRect?, Bool)
        case render(String)
        case hide(String)
    }
    var calls: [Call] = []
    var nodes: [ExtensionPanelTree] = []
    var focused: Set<String> = []

    func show(_ key: ExtensionPanelKey, title: String, node: ExtensionPanelTree, frame: NSRect?, activate: Bool) {
        calls.append(.show(key.viewID, frame, activate))
        nodes.append(node)
    }
    func render(_ key: ExtensionPanelKey, node: ExtensionPanelTree) {
        calls.append(.render(key.viewID))
        nodes.append(node)
    }
    func hide(_ key: ExtensionPanelKey) { calls.append(.hide(key.viewID)) }
    func isFocused(_ key: ExtensionPanelKey) -> Bool { focused.contains(key.viewID) }
}

/// The coalescing clock: `t` is now; `scheduled` holds what the panels asked to run later, run by hand.
@MainActor
private final class PanelClock {
    var t: TimeInterval = 100
    var scheduled: [(delay: TimeInterval, run: @MainActor () -> Void)] = []
    func runScheduled() {
        let due = scheduled
        scheduled = []
        for job in due { job.run() }
    }
}

@MainActor
private final class PanelEventLog {
    var events: [String] = []
}

// MARK: - Manifest

final class ExtensionPanelManifestTests: XCTestCase {

    private static let manifest = """
    [extension]
    id = "com.test.panels"
    name = "panels"
    title = "Panels"
    description = "panel fixture"
    version = "1.0.0"
    author = "tester"

    [extension.host]
    min_version = "2.0.0"
    api_level = 1

    [extension.entry]
    main = "init.lua"

    [[contributes.views]]
    id = "board"
    title = "Board"
    kind = "panel"
    size = "640x420"
    hotkey = "ctrl+opt+b"
    anchor = "top"

    [[contributes.views]]
    id = "small"
    title = "Small"
    kind = "panel"
    size = "100x50"

    [[contributes.views]]
    id = "plain"
    title = "Plain"
    kind = "panel"

    [[contributes.views]]
    id = "bad"
    title = "Bad"
    kind = "panel"
    size = "wide"
    anchor = "left"
    hotkey = "b"

    [[contributes.views]]
    id = "typed"
    title = "Typed"
    kind = "panel"
    size = 640

    [[contributes.views]]
    id = "side"
    title = "Side"
    kind = "sidebar"

    [[contributes.views]]
    id = "over"
    title = "Over"
    kind = "overlay"

    [[contributes.views]]
    id = "bar"
    title = "Bar"
    kind = "menu-bar"
    """

    private func load() throws -> Contributes {
        let dir = tempDir().appendingPathComponent("panels", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.manifest.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try "".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        let loaded = try ExtensionLoader.load(directory: dir, isSystem: false, hostVersion: "2.0.0")
        return try XCTUnwrap(loaded.manifest.contributes)
    }

    private func view(_ c: Contributes, _ id: String) throws -> ViewContribution {
        try XCTUnwrap(c.allViews.first { $0.id == id }, id)
    }

    /// The new fields parse; only panels are panel views; a wrong-typed field does not refuse the manifest.
    func testPanelFieldsParse() throws {
        let c = try load()
        XCTAssertEqual(c.allViews.count, 8, "every view loads, the wrong-typed one too")
        XCTAssertEqual(c.panelViews.map(\.id), ["board", "small", "plain", "bad", "typed"])
        let board = try view(c, "board")
        XCTAssertEqual(board.panelSize, CGSize(width: 640, height: 420))
        XCTAssertEqual(board.panelAnchor, .top)
        XCTAssertEqual(board.panelHotkey, KeyCombo.parse("ctrl+opt+b"))
        XCTAssertTrue(board.panelHotkey != nil)
        XCTAssertEqual(board.panelWarnings, [])
        let plain = try view(c, "plain")
        XCTAssertEqual(plain.panelSize, ViewContribution.panelDefaultSize)
        XCTAssertEqual(plain.panelAnchor, .center)
        XCTAssertTrue(plain.panelHotkey == nil)
        XCTAssertEqual(plain.panelWarnings, [])
        XCTAssertEqual(try view(c, "small").panelSize, CGSize(width: 320, height: 240), "raised to the minimum")
        let typed = try view(c, "typed")
        XCTAssertEqual(typed.unreadable, ["size"])
        XCTAssertTrue(typed.size == nil)
        XCTAssertEqual(typed.panelSize, ViewContribution.panelDefaultSize)
    }

    /// One warning line each: sidebar and overlay views, a size below the minimum, a malformed size, an unknown
    /// anchor, a hotkey with no modifier and a wrong-typed field. menu-bar and clean panels add none.
    func testWarnings() throws {
        let c = try load()
        XCTAssertEqual(c.viewWarnings, [
            "view small: size \"100x50\" is below 320x240; raised to 320x240",
            "view bad: size \"wide\" is not WxH; 480x360 used",
            "view bad: anchor \"left\" is not top or center; center used",
            "view bad: hotkey \"b\" is not a key combination with a modifier; no hotkey",
            "view typed: size must be a string; ignored",
            "view side: kind \"sidebar\" is not supported yet; the view does nothing",
            "view over: kind \"overlay\" is not supported yet; the view does nothing",
        ])
        let bad = try view(c, "bad")
        XCTAssertEqual(bad.panelAnchor, .center)
        XCTAssertTrue(bad.panelHotkey == nil)
        XCTAssertEqual(bad.panelSize, ViewContribution.panelDefaultSize)
    }

    /// "WxH": two whole numbers of 1-5 ASCII digits, 1...10000 each.
    func testParsePanelSize() {
        func p(_ s: String) -> [Int]? { ViewContribution.parsePanelSize(s).map { [$0.width, $0.height] } }
        XCTAssertEqual(p("640x420"), [640, 420])
        XCTAssertEqual(p("640X420"), [640, 420])
        XCTAssertEqual(p(" 640 x 420 "), [640, 420])
        XCTAssertEqual(p("10000x1"), [10000, 1])
        for bad in ["", "x", "640", "640x", "x420", "1x2x3", "-5x10", "0x10", "10x0", "10001x10", "123456x10",
                    "6.5x10", "\u{FF16}40x420", "640 420", "abcxdef"] {
            XCTAssertTrue(p(bad) == nil, bad)
        }
    }

    /// An anchor is read case-insensitively.
    func testAnchorCase() throws {
        let v = try panelView(#"{"id":"a","title":"A","kind":"panel","anchor":"TOP"}"#)
        XCTAssertEqual(v.panelAnchor, .top)
        XCTAssertEqual(v.panelWarnings, [])
    }
}

// MARK: - The panels (state, coalescing, events, frames)

@MainActor
final class ExtensionPanelsTests: XCTestCase {
    private let ext = "com.test.panels"
    private var clock: PanelClock!
    private var presenter: PanelPresenterRecorder!
    private var log: PanelEventLog!
    private var defaults: UserDefaults!
    private let active = NSRect(x: 0, y: 0, width: 1440, height: 875)

    private func make(views: [ViewContribution]) -> ExtensionPanels {
        clock = PanelClock()
        presenter = PanelPresenterRecorder()
        log = PanelEventLog()
        defaults = scratchDefaults("panels")
        let clock = clock!, log = log!, ext = ext, active = active
        let panels = ExtensionPanels(defaults: defaults, now: { clock.t },
                                     schedule: { delay, run in clock.scheduled.append((delay, run)) })
        panels.view = { e, id in e == ext ? views.first { $0.id == id } : nil }
        panels.emit = { e, event, payload in log.events.append("\(e) \(event) \(payload)") }
        panels.presenter = presenter
        panels.screens = { (active, [active]) }
        return panels
    }

    private func board(anchor: String = "center") throws -> ViewContribution {
        try panelView(#"{"id":"board","title":"Board","kind":"panel","size":"640x420","anchor":"\#(anchor)"}"#)
    }

    private var key: ExtensionPanelKey { ExtensionPanelKey(extensionID: ext, viewID: "board") }

    /// open shows with the computed frame; update renders; close hides; the tree is the one given.
    func testOpenUpdateClose() throws {
        let panels = make(views: [try board()])
        XCTAssertTrue(panels.open(extensionID: ext, viewID: "board", nodeJSON: listTree("one"), activate: true) == nil)
        XCTAssertTrue(panels.isOpen(key))
        let centred = NSRect(x: 400, y: 228, width: 640, height: 420)
        XCTAssertEqual(presenter.calls, [.show("board", centred, true)])
        clock.t += 1
        XCTAssertTrue(panels.update(extensionID: ext, viewID: "board", nodeJSON: listTree("two")) == nil)
        XCTAssertEqual(presenter.calls.last, .render("board"))
        XCTAssertEqual(presenter.nodes.last, .view(try ExtensionViewNode.decode(json: listTree("two"))))
        panels.close(extensionID: ext, viewID: "board")
        XCTAssertEqual(presenter.calls.last, .hide("board"))
        XCTAssertFalse(panels.isOpen(key))
        XCTAssertEqual(log.events, [], "host.panel.close sends no panel.closed")
    }

    /// open from a timer or an event passes activate = false through; a second open while up keeps the frame.
    func testQuietOpenAndRaiseKeepsTheFrame() throws {
        let panels = make(views: [try board()])
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: false)
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: true)
        XCTAssertEqual(presenter.calls, [.show("board", NSRect(x: 400, y: 228, width: 640, height: 420), false),
                                         .show("board", nil, true)])
    }

    /// Unknown id, a view that is not a panel, and a tree that is not a list/detail/grid: an error, nothing shown.
    func testErrors() throws {
        let side = try panelView(#"{"id":"side","title":"Side","kind":"sidebar"}"#)
        let panels = make(views: [try board(), side])
        XCTAssertEqual(panels.open(extensionID: ext, viewID: "nope", nodeJSON: listJSON, activate: true),
                       "unknown view \"nope\"")
        XCTAssertEqual(panels.open(extensionID: "com.test.other", viewID: "board", nodeJSON: listJSON, activate: true),
                       "unknown view \"board\"", "another extension's view is unknown")
        XCTAssertEqual(panels.open(extensionID: ext, viewID: "side", nodeJSON: listJSON, activate: true),
                       "view \"side\" is not a panel")
        for tree in [#"{"type":"form","fields":[]}"#, #"{"type":"loading"}"#, "not json", #"{"type":"board"}"#,
                     #"{"type":"board","cols":1,"rows":1,"cells":[{"x":0,"y":0,"child":{"type":"nope"}}]}"#] {
            XCTAssertEqual(panels.open(extensionID: ext, viewID: "board", nodeJSON: tree, activate: true),
                           ExtensionPanels.badTree, tree)
        }
        XCTAssertEqual(panels.update(extensionID: ext, viewID: "nope", nodeJSON: listJSON), "unknown view \"nope\"",
                       "update reports an unknown id even while nothing is open")
        XCTAssertEqual(panels.update(extensionID: ext, viewID: "side", nodeJSON: listJSON), "view \"side\" is not a panel")
        XCTAssertEqual(panels.update(extensionID: ext, viewID: "board", nodeJSON: "{}"), ExtensionPanels.badTree)
        XCTAssertEqual(presenter.calls, [])
        for tree in [listJSON, #"{"type":"detail","markdown":"x"}"#, #"{"type":"grid","items":[]}"#,
                     #"{"type":"board","cols":1,"rows":1,"cells":{}}"#] {
            XCTAssertTrue(ExtensionPanels.decodeTree(tree) != nil, tree)
        }
    }

    /// An update while the panel is closed (never opened, or closed since) is dropped without an error.
    func testUpdateWhileClosedIsDropped() throws {
        let panels = make(views: [try board()])
        XCTAssertTrue(panels.update(extensionID: ext, viewID: "board", nodeJSON: listJSON) == nil)
        XCTAssertEqual(presenter.calls, [])
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listTree("one"), activate: false)
        panels.close(extensionID: ext, viewID: "board")
        clock.t += 1
        XCTAssertTrue(panels.update(extensionID: ext, viewID: "board", nodeJSON: listTree("two")) == nil)
        XCTAssertEqual(presenter.calls.count, 2, "show and hide only")
        XCTAssertEqual(panels.tree(key), .view(try ExtensionViewNode.decode(json: listTree("one"))))
        XCTAssertEqual(clock.scheduled.count, 0)
    }

    /// Updates inside 0.1 s of the last shown tree wait for one scheduled flush, which shows the latest; one after
    /// the interval shows at once.
    func testUpdatesCoalesceAndTheLatestWins() throws {
        let panels = make(views: [try board()])
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listTree("zero"), activate: false)
        clock.t = 100.05
        _ = panels.update(extensionID: ext, viewID: "board", nodeJSON: listTree("one"))
        clock.t = 100.06
        _ = panels.update(extensionID: ext, viewID: "board", nodeJSON: listTree("two"))
        XCTAssertEqual(presenter.calls.count, 1, "nothing rendered inside the interval")
        XCTAssertEqual(clock.scheduled.count, 1, "one flush for the burst")
        XCTAssertEqual(clock.scheduled.first?.delay ?? -1, 0.05, accuracy: 1e-9)
        clock.t = 100.1
        clock.runScheduled()
        XCTAssertEqual(presenter.calls.last, .render("board"))
        XCTAssertEqual(presenter.calls.count, 2)
        XCTAssertEqual(presenter.nodes.last, .view(try ExtensionViewNode.decode(json: listTree("two"))), "the latest wins")
        clock.t = 100.25
        _ = panels.update(extensionID: ext, viewID: "board", nodeJSON: listTree("three"))
        XCTAssertEqual(presenter.calls.count, 3, "past the interval: at once")
        XCTAssertEqual(clock.scheduled.count, 0)
        XCTAssertEqual(presenter.nodes.last, .view(try ExtensionViewNode.decode(json: listTree("three"))))
    }

    /// A flush that comes after the panel closed shows nothing.
    func testFlushAfterCloseShowsNothing() throws {
        let panels = make(views: [try board()])
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: false)
        clock.t += 0.01
        _ = panels.update(extensionID: ext, viewID: "board", nodeJSON: listTree("late"))
        panels.close(extensionID: ext, viewID: "board")
        clock.t += 1
        clock.runScheduled()
        XCTAssertEqual(presenter.calls, [.show("board", NSRect(x: 400, y: 228, width: 640, height: 420), false),
                                         .hide("board")])
    }

    /// A row or button action fires panel.action {view, action, value?} to the owner; none from a closed panel.
    func testActionEvent() throws {
        let panels = make(views: [try board()])
        panels.action(key, id: "go", value: "7")
        XCTAssertEqual(log.events, [], "a closed panel reports no action")
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: false)
        panels.action(key, id: "go", value: "7")
        panels.action(key, id: "stop", value: nil)
        XCTAssertEqual(log.events, [
            #"com.test.panels panel.action {"action":"go","value":"7","view":"board"}"#,
            #"com.test.panels panel.action {"action":"stop","view":"board"}"#,
        ])
    }

    /// A close by the person fires panel.closed once; a window the host closed reports nothing when its close
    /// notification arrives.
    func testClosedEvent() throws {
        let panels = make(views: [try board()])
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: false)
        panels.userClosed(key)
        panels.userClosed(key)
        XCTAssertEqual(log.events, [#"com.test.panels panel.closed {"view":"board"}"#])
        XCTAssertFalse(panels.isOpen(key))
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: false)
        panels.close(extensionID: ext, viewID: "board")
        panels.userClosed(key)   // the window's willClose after the host's own close
        XCTAssertEqual(log.events.count, 1)
    }

    /// The hotkey: closed -> shown and key with a placeholder (nothing was ever opened); up but not key -> raised;
    /// key -> closed, with panel.closed. A view that is not a panel, or unknown, does nothing.
    func testToggle() throws {
        let side = try panelView(#"{"id":"side","title":"Side","kind":"sidebar"}"#)
        let b = try board(anchor: "top")
        let panels = make(views: [b, side])
        panels.toggle(extensionID: ext, viewID: "side")
        panels.toggle(extensionID: ext, viewID: "nope")
        XCTAssertEqual(presenter.calls, [])
        panels.toggle(extensionID: ext, viewID: "board")
        XCTAssertEqual(presenter.calls, [.show("board", NSRect(x: 400, y: 455, width: 640, height: 420), true)],
                       "top anchor: top centre of the active screen, and the keys")
        XCTAssertEqual(presenter.nodes.last, ExtensionPanels.placeholder(b))
        panels.toggle(extensionID: ext, viewID: "board")
        XCTAssertEqual(presenter.calls.last, .show("board", nil, true), "up, not key: raised where it is")
        presenter.focused = ["board"]
        panels.toggle(extensionID: ext, viewID: "board")
        XCTAssertEqual(presenter.calls.last, .hide("board"))
        XCTAssertFalse(panels.isOpen(key))
        XCTAssertEqual(log.events, [#"com.test.panels panel.closed {"view":"board"}"#])
        presenter.focused = []
        _ = panels.update(extensionID: ext, viewID: "board", nodeJSON: listTree("ignored"))
        panels.toggle(extensionID: ext, viewID: "board")
        XCTAssertEqual(presenter.nodes.last, ExtensionPanels.placeholder(b), "the last tree comes back")
        XCTAssertTrue(panels.isOpen(key))
    }

    /// The hotkey brings back the tree the extension last showed.
    func testToggleShowsTheLastTree() throws {
        let panels = make(views: [try board()])
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listTree("kept"), activate: false)
        panels.userClosed(key)
        panels.toggle(extensionID: ext, viewID: "board")
        XCTAssertEqual(presenter.nodes.last, .view(try ExtensionViewNode.decode(json: listTree("kept"))))
        XCTAssertEqual(presenter.calls.last, .show("board", NSRect(x: 400, y: 228, width: 640, height: 420), true))
    }

    /// Disable/uninstall: every panel of that extension closes with no event and forgets its tree; another
    /// extension's stays.
    func testCloseAll() throws {
        let other = "com.test.other"
        let b = try board(), notes = try panelView(#"{"id":"notes","title":"Notes","kind":"panel"}"#)
        let panels = make(views: [b, notes])
        panels.view = { _, id in [b, notes].first { $0.id == id } }   // both extensions declare both
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: false)
        _ = panels.open(extensionID: ext, viewID: "notes", nodeJSON: listJSON, activate: false)
        _ = panels.open(extensionID: other, viewID: "board", nodeJSON: listJSON, activate: false)
        presenter.calls = []
        panels.closeAll(extensionID: ext)
        XCTAssertEqual(Set(presenter.calls.map { "\($0)" }), Set([Call.hide("board"), .hide("notes")].map { "\($0)" }))
        XCTAssertEqual(presenter.calls.count, 2)
        XCTAssertTrue(panels.tree(key) == nil, "the tree is dropped")
        XCTAssertFalse(panels.isOpen(key))
        XCTAssertTrue(panels.isOpen(ExtensionPanelKey(extensionID: other, viewID: "board")))
        XCTAssertEqual(log.events, [])
    }
    private typealias Call = PanelPresenterRecorder.Call

    /// A rescan: a panel whose view is gone or became another kind closes, with panel.closed while its extension is
    /// loaded and without it once the extension is gone; a panel still declared stays up.
    func testReconcileClosesRemovedOrChangedViews() throws {
        let other = "com.test.gone"
        let b = try board(), notes = try panelView(#"{"id":"notes","title":"Notes","kind":"panel"}"#)
        let keep = try panelView(#"{"id":"keep","title":"Keep","kind":"panel"}"#)
        let panels = make(views: [])
        var declared: [String: [ViewContribution]] = [ext: [b, notes, keep], other: [b]]
        var loaded: Set<String> = [ext, other]
        panels.view = { e, id in declared[e]?.first { $0.id == id } }
        panels.isLoaded = { loaded.contains($0) }
        for (e, v) in [(ext, "board"), (ext, "notes"), (ext, "keep"), (other, "board")] {
            XCTAssertTrue(panels.open(extensionID: e, viewID: v, nodeJSON: listJSON, activate: false) == nil, v)
        }
        presenter.calls = []
        panels.reconcile()
        XCTAssertEqual(presenter.calls, [], "nothing changed: nothing closes")

        let side = try panelView(#"{"id":"notes","title":"Notes","kind":"sidebar"}"#)
        declared[ext] = [side, keep]          // board removed, notes now a sidebar
        declared[other] = nil                 // the other extension removed
        loaded.remove(other)
        panels.reconcile()
        XCTAssertEqual(presenter.calls.count, 3)
        XCTAssertEqual(Set(presenter.calls.map { "\($0)" }),
                       Set([Call.hide("board"), .hide("notes"), .hide("board")].map { "\($0)" }))
        XCTAssertFalse(panels.isOpen(key))
        XCTAssertFalse(panels.isOpen(ExtensionPanelKey(extensionID: ext, viewID: "notes")))
        XCTAssertFalse(panels.isOpen(ExtensionPanelKey(extensionID: other, viewID: "board")))
        XCTAssertTrue(panels.isOpen(ExtensionPanelKey(extensionID: ext, viewID: "keep")))
        XCTAssertEqual(log.events.sorted(), [#"com.test.panels panel.closed {"view":"board"}"#,
                                             #"com.test.panels panel.closed {"view":"notes"}"#],
                       "the loaded extension hears it; the removed one does not")
        panels.reconcile()
        XCTAssertEqual(log.events.count, 2, "a second rescan closes nothing more")
    }

    /// The frame key is per extension and view; a saved frame round-trips through the injected suite only, and a
    /// stored value that is not a rect reads as none.
    func testFrameKeysAndStore() throws {
        let a = ExtensionPanelKey(extensionID: "com.test.a", viewID: "board")
        let b = ExtensionPanelKey(extensionID: "com.test.a", viewID: "notes")
        let c = ExtensionPanelKey(extensionID: "com.test.b", viewID: "board")
        XCTAssertEqual(ExtensionPanelFrames.key(a), "extensionPanelFrame.com.test.a/board")
        XCTAssertEqual(Set([a, b, c].map(ExtensionPanelFrames.key)).count, 3)
        let store = ExtensionPanelFrames(defaults: scratchDefaults("panel-frames"))
        XCTAssertTrue(store.load(a) == nil)
        store.save(a, NSRect(x: 10, y: 20, width: 500, height: 300))
        XCTAssertEqual(store.load(a), NSRect(x: 10, y: 20, width: 500, height: 300))
        XCTAssertTrue(store.load(b) == nil)
        store.defaults.set("garbage", forKey: ExtensionPanelFrames.key(b))
        XCTAssertTrue(store.load(b) == nil)
        store.defaults.set("{{1, 2}, {0, 5}}", forKey: ExtensionPanelFrames.key(c))
        XCTAssertTrue(store.load(c) == nil, "a zero-width rect is none")
    }

    /// A move or resize of an open panel is saved under its key and used the next time it opens from closed.
    func testFrameIsSavedAndRestored() throws {
        let panels = make(views: [try board()])
        let moved = NSRect(x: 30, y: 40, width: 700, height: 500)
        panels.frameChanged(key, moved)
        XCTAssertTrue(ExtensionPanelFrames(defaults: defaults).load(key) == nil, "a closed panel saves nothing")
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: false)
        panels.frameChanged(key, moved)
        XCTAssertEqual(ExtensionPanelFrames(defaults: defaults).load(key), moved)
        panels.close(extensionID: ext, viewID: "board")
        _ = panels.open(extensionID: ext, viewID: "board", nodeJSON: listJSON, activate: false)
        XCTAssertEqual(presenter.calls.last, .show("board", moved, false))
    }

    /// Geometry: top sits at the top centre; center keeps a saved origin while on a screen, else centres; the size
    /// is the saved one, at least the minimum, at most the active screen.
    func testGeometry() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let size = CGSize(width: 640, height: 420)
        XCTAssertEqual(ExtensionPanelGeometry.frame(size: size, anchor: .top, saved: nil, active: screen, screens: [screen]),
                       NSRect(x: 400, y: 455, width: 640, height: 420))
        XCTAssertEqual(ExtensionPanelGeometry.frame(size: size, anchor: .center, saved: nil, active: screen, screens: [screen]),
                       NSRect(x: 400, y: 228, width: 640, height: 420))
        let saved = NSRect(x: 30, y: 40, width: 700, height: 500)
        XCTAssertEqual(ExtensionPanelGeometry.frame(size: size, anchor: .center, saved: saved, active: screen, screens: [screen]),
                       saved)
        XCTAssertEqual(ExtensionPanelGeometry.frame(size: size, anchor: .top, saved: saved, active: screen, screens: [screen]),
                       NSRect(x: 370, y: 375, width: 700, height: 500), "top: the saved size, never the saved origin")
        let gone = NSRect(x: 5000, y: 5000, width: 700, height: 500)
        XCTAssertEqual(ExtensionPanelGeometry.frame(size: size, anchor: .center, saved: gone, active: screen, screens: [screen]),
                       NSRect(x: 370, y: 188, width: 700, height: 500), "a frame on no screen is centred")
        XCTAssertEqual(ExtensionPanelGeometry.frame(size: CGSize(width: 5000, height: 10), anchor: .center, saved: nil,
                                                    active: screen, screens: [screen]),
                       NSRect(x: 0, y: 318, width: 1440, height: 240), "clamped to the screen and to the minimum")
    }
}

// MARK: - The Lua surface

/// Records host.panel.* as the services see it. `answer` is what open/update return (nil: success).
private final class PanelServicesRecorder: ExtensionHostServices, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }
    var answer: String?
    private func record(_ s: String) { lock.lock(); _calls.append(s); lock.unlock() }

    func panelOpen(extensionID: String, viewID: String, nodeJSON: String, activate: Bool) -> String? {
        record("open \(extensionID) \(viewID) \(activate) \(nodeJSON)")
        return answer
    }
    func panelUpdate(extensionID: String, viewID: String, nodeJSON: String) -> String? {
        record("update \(viewID) \(nodeJSON)")
        return answer
    }
    func panelClose(extensionID: String, viewID: String) { record("close \(viewID)") }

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

final class ExtensionPanelHostTests: XCTestCase {

    private func lua(_ svc: ExtensionHostServices, userAction: Bool = false) throws -> LuaRuntime {
        let rt = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test.panels", services: svc, privileged: false,
                          userAction: { userAction }).install(into: rt)
        return rt
    }

    private func run(_ rt: LuaRuntime, _ body: String) throws -> String {
        try rt.run("function probe() \(body) end")
        return try rt.callGlobal("probe") ?? "<none>"
    }

    /// open/update/close reach the services with the view id and the tree as JSON; open and update return true.
    func testCallsReachTheServices() throws {
        let svc = PanelServicesRecorder()
        let rt = try lua(svc)
        XCTAssertEqual(try run(rt, #"return tostring(host.panel.open("board", host.ui.list{ items = { { id = "a", title = "A" } } }))"#), "true")
        XCTAssertEqual(try run(rt, #"return tostring(host.panel.update("board", host.ui.detail{ markdown = "x" }))"#), "true")
        XCTAssertEqual(try run(rt, #"host.panel.close("board"); return "done""#), "done")
        XCTAssertEqual(try run(rt, #"return tostring(host.panel.update("board", '{"type":"grid","items":[]}'))"#), "true",
                       "a host.ui.render string passes through")
        let calls = svc.calls
        XCTAssertEqual(calls.count, 4)
        XCTAssertTrue(calls.first?.hasPrefix("open com.test.panels board false ") == true, calls.first ?? "")
        let openTree = String(calls.first?.split(separator: " ", maxSplits: 4).last ?? "")
        XCTAssertEqual(try ExtensionViewNode.decode(json: openTree), try ExtensionViewNode.decode(json: listJSON))
        XCTAssertTrue(calls.dropFirst().first?.hasPrefix("update board ") == true)
        XCTAssertEqual(calls.dropFirst(2).first, "close board")
        XCTAssertEqual(calls.last, #"update board {"type":"grid","items":[]}"#)
    }

    /// #2621: a board built as a Lua table (empty tables, integers, booleans) reaches the services as JSON that decodes
    /// to the board it describes.
    func testABoardFromLuaDecodes() throws {
        let svc = PanelServicesRecorder()
        let rt = try lua(svc)
        let board = #"{ type = "board", cols = 2, rows = 1, cells = { { x = 0, y = 0, title = "Main", child = { type = "stack", children = {} } }, { x = 1, y = 0, w = 1, h = 1, child = { type = "disclosure", title = "More", expanded = true, children = { { type = "button", title = "Go", action = "go" } } } } } }"#
        XCTAssertEqual(try run(rt, "return tostring(host.panel.open(\"board\", \(board)))"), "true")
        let json = String(svc.calls.first?.split(separator: " ", maxSplits: 4).last ?? "")
        XCTAssertEqual(ExtensionPanelTree.decode(json: json)?.tree, .board(BoardNode(title: nil, cols: 2, rows: 1, cells: [
            BoardCell(x: 0, y: 0, w: 1, h: 1, title: "Main", child: .stack(PanelStack(axis: .vertical, spacing: .medium, children: []))),
            BoardCell(x: 1, y: 0, w: 1, h: 1, title: nil, child: .disclosure(PanelDisclosure(
                title: "More", expanded: true,
                children: [.button(PanelButton(title: "Go", action: "go", value: nil, tone: .neutral))]))),
        ])), json)
    }

    /// The panel takes the keys only for a person's call, and opts.activate = false keeps even that quiet.
    func testActivateOnlyForAUserAction() throws {
        let quiet = PanelServicesRecorder()
        _ = try run(try lua(quiet), #"host.panel.open("board", host.ui.list{ items = {} })"#)
        XCTAssertTrue(quiet.calls.first?.hasPrefix("open com.test.panels board false") == true)
        let person = PanelServicesRecorder()
        let rt = try lua(person, userAction: true)
        _ = try run(rt, #"host.panel.open("board", host.ui.list{ items = {} })"#)
        _ = try run(rt, #"host.panel.open("board", host.ui.list{ items = {} }, { activate = false })"#)
        _ = try run(rt, #"host.panel.open("board", host.ui.list{ items = {} }, { activate = true })"#)
        XCTAssertEqual(person.calls.map { $0.split(separator: " ").dropFirst(3).first.map(String.init) ?? "" },
                       ["true", "false", "true"])
    }

    /// A service error comes back as nil, err; a bad id or tree is refused in Lua before any service call.
    func testErrors() throws {
        let svc = PanelServicesRecorder()
        svc.answer = "unknown view \"x\""
        let rt = try lua(svc)
        let both = "local ok, err = %@; return tostring(ok) .. '|' .. tostring(err)"
        func call(_ expr: String) throws -> String { try run(rt, both.replacingOccurrences(of: "%@", with: expr)) }
        XCTAssertEqual(try call(#"host.panel.open("x", host.ui.list{ items = {} })"#), "nil|unknown view \"x\"")
        XCTAssertEqual(try call(#"host.panel.update("x", host.ui.list{ items = {} })"#), "nil|unknown view \"x\"")
        XCTAssertEqual(svc.calls.count, 2)
        XCTAssertEqual(try call(#"host.panel.open(5, {})"#), "nil|panel id must be a non-empty string")
        XCTAssertEqual(try call(#"host.panel.open("", {})"#), "nil|panel id must be a non-empty string")
        XCTAssertEqual(try call(#"host.panel.open("x", 5)"#), "nil|panel tree must be a table")
        XCTAssertEqual(try call(#"host.panel.update("x", nil)"#), "nil|panel tree must be a table")
        XCTAssertEqual(try run(rt, "host.panel.close(7); return 'ok'"), "ok")
        XCTAssertEqual(svc.calls.count, 2, "a refused call reaches no service")
    }

    /// A host with no panels (tests, minimal hosts) answers open and update with an error, not a crash.
    func testNoPanelsHost() throws {
        let rt = try lua(LaunchRecordingServices())
        XCTAssertEqual(try run(rt, #"local ok, err = host.panel.open("b", host.ui.list{ items = {} }); return tostring(ok) .. '|' .. err"#),
                       "nil|" + ExtensionHost.panelsUnavailable)
    }

    /// The raw bindings are not left as globals.
    func testRawBindingsAreHidden() throws {
        let rt = try lua(PanelServicesRecorder())
        XCTAssertEqual(try run(rt, "return tostring(__h_panel_open) .. tostring(__h_panel_update) .. tostring(__h_panel_close)"),
                       "nilnilnil")
    }
}

// MARK: - Registry: events, lifecycle, hotkeys

@MainActor
final class ExtensionPanelRegistryTests: XCTestCase {

    private struct Fixture { let id: String; let system: Bool; let extra: String; let lua: String }

    private func registry(_ services: ExtensionHostServices, _ exts: [Fixture]) throws -> ExtensionRegistry {
        let root = tempDir("panel-registry")
        for e in exts {
            let dir = root.appendingPathComponent("\(e.system ? "system" : "user")/\(e.id)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try """
            [extension]
            id = "\(e.id)"
            name = "fixture"
            title = "Fixture"
            description = "panel registry fixture"
            version = "1.0.0"
            author = "tester"
            \(e.system ? "system = true" : "")

            [extension.host]
            min_version = "2.0.0"
            api_level = 1

            [extension.entry]
            main = "init.lua"

            [[contributes.views]]
            id = "board"
            title = "Board"
            kind = "panel"
            hotkey = "ctrl+opt+b"

            [[contributes.views]]
            id = "side"
            title = "Side"
            kind = "sidebar"

            \(e.extra)
            """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
            try e.lua.write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        }
        let defaults = scratchDefaults("panel-registry")
        defaults.set(exts.filter { !$0.system }.map(\.id), forKey: "trustedExtensionIDs")
        let registry = ExtensionRegistry(
            systemDir: root.appendingPathComponent("system", isDirectory: true),
            userDir: root.appendingPathComponent("user", isDirectory: true),
            hostVersion: "2.0.0", defaults: defaults, services: services)
        registry.discover()
        for e in exts { XCTAssertNotNil(registry.record(id: e.id), "fixture \(e.id) not discovered") }
        return registry
    }

    private static let events = """
    [[contributes.events]]
    event = "panel.action"
    handler = "on_act"

    [[contributes.events]]
    event = "panel.closed"
    handler = "on_closed"
    """

    private static func lua(_ tag: String) -> String {
        """
        function on_act(p) local e = host.json.decode(p); host.notify("\(tag) act " .. e.view .. " " .. e.action .. " " .. tostring(e.value), "") end
        function on_closed(p) local e = host.json.decode(p); host.notify("\(tag) closed " .. e.view, "") end
        """
    }

    /// panel.action and panel.closed reach the owner's handlers with their payload, through the v1 event path, and
    /// no other extension's (B subscribes to the same events).
    func testEventsReachOnlyTheOwner() async throws {
        let services = LaunchRecordingServices()
        let a = "com.test.panel-a", b = "com.test.panel-b"
        let reg = try registry(services, [Fixture(id: a, system: true, extra: Self.events, lua: Self.lua("a")),
                                          Fixture(id: b, system: true, extra: Self.events, lua: Self.lua("b"))])
        XCTAssertEqual(reg.panelEventHandlers(extensionID: a, event: "panel.action"), ["on_act"])
        XCTAssertEqual(reg.panelEventHandlers(extensionID: a, event: "timer.fired"), [])
        await reg.deliverPanelEvent(extensionID: a, event: ExtensionPanels.actionEvent,
                                    payloadJSON: ExtensionPanels.json(["view": "board", "action": "go", "value": "7"]))
        await reg.deliverPanelEvent(extensionID: a, event: ExtensionPanels.closedEvent,
                                    payloadJSON: ExtensionPanels.json(["view": "board"]))
        XCTAssertEqual(services.titles, ["a act board go 7", "a closed board"])
        try reg.setEnabled(false, id: a)
        XCTAssertEqual(reg.panelEventHandlers(extensionID: a, event: "panel.action"), [], "an extension that is off gets none")
    }

    /// A command run on the main VM, or on the async lane with userAction, may make the panel key; the lane's default
    /// (no person here) and the same handler run as an event may not.
    func testOnlyACommandRunActivates() async throws {
        let services = PanelServicesRecorder()
        let u = "com.test.panel-cmd"
        let extra = """
        [[contributes.commands]]
        id = "board.show"
        title = "Show Board"
        mode = "no-view"
        """
        let lua = #"function board_show() host.panel.open("board", host.ui.list{ items = { { id = "a", title = "A" } } }); return "ok" end"#
        let reg = try registry(services, [Fixture(id: u, system: false, extra: extra, lua: lua)])
        XCTAssertEqual(reg.invokeSync(commandID: "board.show", query: ""), "ok")
        XCTAssertFalse(reg.mainUserAction, "the flag ends with the call")
        let laneResult = await reg.invokeAsync(commandID: "board.show", query: "")
        XCTAssertEqual(laneResult, "ok")
        let personResult = await reg.invokeAsync(commandID: "board.show", query: "", userAction: true)
        XCTAssertEqual(personResult, "ok")
        await reg.deliverEvent(extensionID: u, handler: "board_show", payloadJSON: "{}")
        XCTAssertEqual(services.calls.map { $0.split(separator: " ").dropFirst(3).first.map(String.init) ?? "" },
                       ["true", "false", "true", "false"],
                       "main VM command, lane command by default, lane command with userAction, event")
    }

    /// QA q1627 n1: a panel takes the keys only when a person at this Mac started the call. The phone's Remote
    /// Terminal run (allowlisted system command and approved user command), the Settings > Shortcuts listing and an
    /// agent's actions.run (fire without userAction) open it quietly; the palette (locked mode and the universal
    /// route), a person's hotkey (fire with userAction) and the PR-refresh click take the keys.
    func testOnlyAPersonAtThisMacActivates() async throws {
        let services = PanelServicesRecorder()
        let sys = "com.prosper.toggles", u = "com.test.panel-who"
        let open = #"local function open(tag) host.panel.open("board", host.ui.list{ items = { { id = tag, title = tag } } }) end"#
        let sysExtra = """
        [[contributes.commands]]
        id = "toggles.lock"
        title = "Lock"
        mode = "no-view"
        """
        let userExtra = """
        [[contributes.commands]]
        id = "board.show"
        title = "Show Board"
        mode = "no-view"
        match = "^boardgo"
        phone = true

        [[contributes.commands]]
        id = "board.list"
        title = "List Boards"
        mode = "no-view"
        prefix = "bl "
        list_on_empty = true
        bindable_items = true

        [[contributes.commands]]
        id = "\(XrayPRRefresh.commandID)"
        title = "Refresh"
        mode = "no-view"
        """
        let userLua = open + "\n" + """
        function board_show(q) open("show"); return "ok" end
        function board_list(q) open("list"); return host.ui.render(host.ui.list{ items = { { id = "a", title = "A" } } }) end
        function prs_refresh(q) open("prs"); return "" end
        """
        let sysLua = open + "\n" + #"function toggles_lock(q) open("lock"); return "locked" end"#
        let reg = try registry(services, [Fixture(id: sys, system: true, extra: sysExtra, lua: sysLua),
                                          Fixture(id: u, system: false, extra: userExtra, lua: userLua)])
        reg.setPhoneApproved(true, id: u)
        let previous = CommandRouter.registry
        CommandRouter.registry = reg
        defer { CommandRouter.registry = previous }
        // "<ext> <activate>" for each host.panel.open, in order.
        func opens() -> [String] {
            services.calls.map { $0.split(separator: " ").dropFirst(1).prefix(3).enumerated()
                .filter { $0.offset != 1 }.map { String($0.element) }.joined(separator: " ") }
        }

        _ = await DchCommandOps.invoke("toggles.lock", "", { reg })
        _ = await DchCommandOps.invoke(DchCommandOps.phoneID(u, "board.show"), "", { reg })
        XCTAssertEqual(opens(), ["\(sys) false", "\(u) false"], "phone runs: allowlisted system command, user command")

        let listed = await ExtensionShortcuts.bindableActions(registry: reg)
        XCTAssertTrue(listed.contains { $0.commandID == "board.list" && $0.item == "A" }, "the listing ran the handler")
        XCTAssertEqual(opens().last, "\(u) false", "the Settings > Shortcuts listing")
        XCTAssertEqual(opens().count, 3)

        await ExtensionShortcuts.fire(commandID: "board.list", item: "A", registry: reg)
        XCTAssertEqual(opens().last, "\(u) false", "fire without userAction (an agent's actions.run)")
        await ExtensionShortcuts.fire(commandID: "board.list", item: "A", registry: reg, userAction: true)
        XCTAssertEqual(opens().last, "\(u) true", "fire with userAction (a person's hotkey)")
        XCTAssertEqual(opens().count, 5)

        _ = await CommandRouter.run("", mode: .ext(id: "board.show", title: "Show Board", icon: "square"))
        XCTAssertEqual(opens().last, "\(u) true", "the palette's locked mode")
        XCTAssertEqual(opens().count, 6)
        _ = await CommandRouter.run("boardgo")
        XCTAssertEqual(opens().last, "\(u) true", "the palette's universal route")
        XCTAssertEqual(opens().count, 7)

        _ = await XrayPRRefresh().run("q")
        XCTAssertEqual(opens().last, "\(u) true", "the PR-refresh click")
        XCTAssertEqual(opens().count, 8)
    }

    /// Every discover (a rescan) runs the onDiscovered hook after the new records are in, so a view whose kind changed
    /// on disk reads as changed there.
    func testRescanRunsTheHookWithTheNewManifest() throws {
        let a = "com.test.panel-rescan"
        let reg = try registry(LaunchRecordingServices(), [Fixture(id: a, system: false, extra: "", lua: "")])
        let seen = PanelEventLog()
        reg.onDiscovered = { seen.events.append(reg.panelView(extensionID: a, viewID: "board")?.kind.rawValue ?? "none") }
        let toml = try XCTUnwrap(reg.record(id: a)?.loaded.directory.appendingPathComponent("extension.toml"))
        let text = try String(contentsOf: toml, encoding: .utf8)
        try text.replacingOccurrences(of: "id = \"board\"\ntitle = \"Board\"\nkind = \"panel\"",
                                      with: "id = \"board\"\ntitle = \"Board\"\nkind = \"overlay\"")
            .write(to: toml, atomically: true, encoding: .utf8)
        reg.discover()
        XCTAssertEqual(seen.events, ["overlay"])
    }

    /// Views resolve for a live extension only.
    func testPanelViewIsLiveOnly() throws {
        let a = "com.test.panel-live"
        let reg = try registry(LaunchRecordingServices(), [Fixture(id: a, system: true, extra: "", lua: "")])
        XCTAssertEqual(reg.panelView(extensionID: a, viewID: "board")?.kind, .panel)
        XCTAssertEqual(reg.panelView(extensionID: a, viewID: "side")?.kind, .sidebar)
        XCTAssertTrue(reg.panelView(extensionID: a, viewID: "nope") == nil)
        XCTAssertTrue(reg.panelView(extensionID: "com.test.none", viewID: "board") == nil)
        try reg.setEnabled(false, id: a)
        XCTAssertTrue(reg.panelView(extensionID: a, viewID: "board") == nil)
    }

    /// Disable, untrust and uninstall close the extension's panels; re-enable and a reset (a reload) do not.
    func testLifecycleClosesPanels() async throws {
        let a = "com.test.panel-sys", u = "com.test.panel-user"
        let reg = try registry(LaunchRecordingServices(), [Fixture(id: a, system: true, extra: "", lua: ""),
                                                          Fixture(id: u, system: false, extra: "", lua: "")])
        XCTAssertTrue(reg.record(id: u)?.isLive == true, "the user fixture is trusted")
        let log = PanelEventLog()
        reg.panelCloser = { log.events.append($0) }
        try reg.setEnabled(false, id: a)
        XCTAssertEqual(log.events, [a])
        try reg.setEnabled(true, id: a)
        try reg.reset(id: a)
        XCTAssertEqual(log.events, [a], "re-enable and reset keep the panels")
        try reg.untrust(id: u)
        XCTAssertEqual(log.events, [a, u])
        try await reg.uninstall(id: u)
        XCTAssertEqual(log.events, [a, u, u])
    }

    /// The panel hotkey is listed in Settings > Shortcuts (a manifest row keyed by its panel id), registered with
    /// the user's override applied, and dropped with the extension.
    func testHotkeyIsListedAndRegistered() throws {
        let a = "com.test.panel-keys"
        let reg = try registry(LaunchRecordingServices(), [Fixture(id: a, system: true, extra: "", lua: "")])
        let id = ExtensionShortcuts.panelCommandID(extensionID: a, viewID: "board")
        XCTAssertEqual(ExtensionShortcuts.panelTarget(id), ExtensionPanelKey(extensionID: a, viewID: "board"))
        XCTAssertTrue(ExtensionShortcuts.panelTarget("calc.eval") == nil)
        XCTAssertTrue(ExtensionShortcuts.panelTarget(ExtensionShortcuts.panelCommandPrefix + a) == nil)
        XCTAssertTrue(ExtensionShortcuts.panelTarget(ExtensionShortcuts.panelCommandPrefix + a + "\u{1}") == nil, "no view")
        XCTAssertTrue(ExtensionShortcuts.panelTarget(ExtensionShortcuts.panelCommandPrefix + "\u{1}board") == nil, "no extension")

        let listed = ExtensionShortcuts.manifestKeybindings(registry: reg)
        XCTAssertEqual(listed.map(\.commandID), [id], "the sidebar view has no hotkey row")
        XCTAssertEqual(listed.first?.defaultCombo, KeyCombo.parse("ctrl+opt+b"))
        XCTAssertEqual(listed.first?.label, "Fixture \u{203A} Board")
        let rows = ShortcutCatalog.build(prosperActions: [], combos: [:], manifestKeybindings: listed)
        XCTAssertEqual(rows.filter { $0.kind == .manifest }.map(\.key), [id])

        let plain = ExtensionShortcuts.registrations(registry: reg, overrides: [:], userShortcuts: [])
        XCTAssertEqual(plain.map(\.commandID), [id])
        XCTAssertEqual(plain.first?.combo, KeyCombo.parse("ctrl+opt+b"))
        let rebound = try XCTUnwrap(KeyCombo.parse("cmd+shift+9"))
        XCTAssertEqual(ExtensionShortcuts.registrations(registry: reg, overrides: [id: rebound], userShortcuts: [])
            .first?.combo, rebound)
        XCTAssertEqual(ExtensionShortcuts.registrations(registry: reg, overrides: [id: unsetKeyCombo], userShortcuts: []),
                       [], "a cleared hotkey is not registered")
        try reg.setEnabled(false, id: a)
        XCTAssertEqual(ExtensionShortcuts.registrations(registry: reg, overrides: [:], userShortcuts: []), [])
        XCTAssertEqual(ExtensionShortcuts.manifestKeybindings(registry: reg).map(\.commandID), [])
    }
}
