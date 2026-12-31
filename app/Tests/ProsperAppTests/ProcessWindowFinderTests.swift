import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3150: a made-up screen. Nothing here looks at the windows of this Mac, moves its pointer or shows a window.
@MainActor
final class FakeScreen {
    static let own: Int32 = 900
    var windows: [[String: Any]] = [], point = CGPoint(x: 650, y: 750), screens = [CGRect(x: 0, y: 0, width: 1000, height: 800)]
    private(set) var marks: [FindMark?] = [], crosses: [ProcessWindowFinder.Cross] = [], orders: [ProcessWindowFinder.Order] = []
    private(set) var held: [Bool] = [], deafened = 0
    private(set) var hear: (@MainActor (ProcessWindowFinder.Event) -> Void)?

    static func window(_ number: UInt32, _ pid: Int32, _ bounds: CGRect, layer: Int = 0, alpha: Double = 1, owner: String = "Example") -> [String: Any] {
        [kCGWindowNumber as String: number, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
         kCGWindowOwnerName as String: owner, kCGWindowBounds as String: bounds.dictionaryRepresentation]
    }

    var seams: ProcessWindowFinder.Seams {
        var seams = ProcessWindowFinder.Seams()
        seams.ownPID = Self.own
        seams.list = { [unowned self] in windows }
        seams.pointer = { [unowned self] in point }
        seams.screens = { [unowned self] in screens }
        seams.cursor = { [unowned self] in crosses.append($0) }
        seams.mark = { [unowned self] in marks.append($0) }
        seams.order = { [unowned self] in orders.append($1) }
        seams.listen = { [unowned self] isHeld, hear in
            held.append(isHeld)
            self.hear = hear
            return { [unowned self] in
                deafened += 1
                self.hear = nil
            }
        }
        return seams
    }
    func move(_ x: CGFloat, _ y: CGFloat) {
        point = CGPoint(x: x, y: y)
        hear?(.move)
    }
}

@MainActor
final class ProcessWindowFinderTests: XCTestCase {
    private typealias Stage = ProcessServicesTabTests.Stage
    private static let rows = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell"), fakeProcess(15, name: "other"),
                               fakeProcess(20, name: "sampled", path: "/usr/libexec/sampled")]

    @MainActor private final class Rig {
        let s: Stage, screen = FakeScreen()
        var starts: [Int32: UInt64?] = [:], refusal: String?, killed = 0
        var finder: ProcessWindowFinder { s.model.frame.finder }
        var notes: [String] { s.live.actions.notes.map(\.text) }
        init(_ feed: ServiceFeed, tab: ProcessTab) throws {
            starts = Dictionary(uniqueKeysWithValues: ProcessWindowFinderTests.rows.map { ($0.id.pid, $0.id.startedMicroseconds) })
            var box: Rig?
            let signals = ProcessSignals(refusal: { _ in box?.refusal }, kill: { _, _, _ in box?.killed += 1; return nil }, start: { box?.starts[$0] ?? nil },
                                         suspendRefusal: { _ in nil }, setSuspended: { _, _, _ in "a test" }, isSuspended: { _ in nil }, list: { nil })
            s = try Stage(feed, ProcessWindowFinderTests.rows, size: NSSize(width: 980, height: 420), tab: tab.name, paused: false, signals: signals)
            box = self
            clear = { box = nil }
            let own = UInt32(clamping: s.window.windowNumber)
            // From front to back: another app's palette elsewhere, a window over Prosper's, Prosper's, and two more.
            screen.windows = [FakeScreen.window(7001, 15, CGRect(x: 900, y: 700, width: 50, height: 50), layer: 3),
                              FakeScreen.window(7002, 15, CGRect(x: 0, y: 0, width: 100, height: 100), owner: "Other"),
                              FakeScreen.window(own, FakeScreen.own, CGRect(x: 200, y: 0, width: 200, height: 200)),
                              FakeScreen.window(7003, 12, CGRect(x: 200, y: 0, width: 400, height: 400), owner: "Shell"),
                              FakeScreen.window(7004, 99, CGRect(x: 700, y: 0, width: 100, height: 100), owner: "Gone"),
                              FakeScreen.window(7005, 20, CGRect(x: 700, y: 200, width: 100, height: 100), owner: "Sampled")]
            finder.seams = screen.seams
        }
        var clear: () -> Void = {}
    }

    private func rig(tab: ProcessTab = .processes) async throws -> Rig {
        let feed = ServiceFeed(tempDir("3150"))
        try feed.fill()
        let r = try Rig(feed, tab: tab)
        addTeardownBlock { @MainActor in
            feed.held = false
            r.s.w.window?.close()
            r.clear()
        }
        await eventually("processes") { r.s.processes.reads == 1 && !r.s.model.rows.isEmpty }
        if tab.name == ProcessTab.services.name { await eventually("services") { r.s.feed.waits.count == 1 } }
        await r.s.settle()
        return r
    }
    /// As a press on the button: the event goes to the button alone.
    private func press(_ r: Rig, _ flags: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: r.s.window.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        try XCTUnwrap(r.s.button("Find Window")).mouseDown(with: event)
    }
    private func isOver(_ r: Rig, _ what: String, line: UInt = #line) {
        XCTAssertFalse(r.finder.isActive, what, line: line)
        XCTAssertTrue(r.screen.marks.last == .some(nil), "the frame goes: \(what)", line: line)
        XCTAssertEqual(r.screen.crosses.last, .ends, "the cursor goes: \(what)", line: line)
        XCTAssertEqual(r.screen.crosses.filter { $0 == .begins }.count, r.screen.crosses.filter { $0 == .ends }.count, what, line: line)
        XCTAssertEqual(r.screen.deafened, r.screen.held.count, "nothing listens: \(what)", line: line)
    }

    // MARK: press, drag, let go

    func testDraggedOverTwoWindowsAndLetGo() async throws {
        for tab in [ProcessTab.processes, .services] {
            let r = try await rig(tab: tab)
            try press(r)
            XCTAssertTrue(r.finder.isActive)
            XCTAssertEqual(r.screen.held, [true])
            XCTAssertEqual(r.screen.orders, [.back])
            XCTAssertEqual(r.screen.crosses.first, .begins)
            r.screen.move(50, 50)
            r.screen.move(51, 50)
            r.screen.move(500, 300)
            XCTAssertEqual(r.screen.marks.compactMap { $0?.text }, ["Other (15)", "Shell (12)"], "once for each window")
            XCTAssertEqual(r.screen.marks.last??.window, CGRect(x: 200, y: 400, width: 400, height: 400), "from the lower left corner")
            XCTAssertEqual(r.s.model.actions.selected, [], "nothing is chosen on the way")
            r.screen.hear?(.choose)
            isOver(r, "let go")
            XCTAssertEqual(r.screen.orders, [.back, .place(onTop: false, .below, 7002)], "under the window that was over it")
            XCTAssertEqual(r.s.model.frame.tab.name, ProcessTab.processes.name)
            XCTAssertEqual(r.s.model.actions.selected.map(\.pid), [12])
            await r.s.settle()
            let table = try XCTUnwrap(r.s.views(ProcessNSTableView.self).first)
            XCTAssertEqual(table.selectedRowIndexes.compactMap { r.s.model.rows.indices.contains($0) ? r.s.model.rows[$0].id.pid : nil }, [12], "in the table too")
            XCTAssertTrue(r.s.model.takeWanted() == nil, "nothing is left for the next change of tab")
            XCTAssertEqual(r.notes, [])
            XCTAssertTrue(r.s.model.actions.question == nil)
        }
    }

    func testWhereNothingIsToBeFound() async throws {
        let r = try await rig()
        for (x, y, what) in [(650, 700, "the desktop"), (300, 100, "a window of Prosper"), (5_000, 5_000, "no screen")] as [(CGFloat, CGFloat, String)] {
            try press(r)
            r.screen.move(x, y)
            XCTAssertTrue(r.screen.marks.compactMap { $0 }.isEmpty, "no frame: \(what)")
            r.screen.hear?(.choose)
            XCTAssertFalse(r.finder.isActive)
            XCTAssertEqual(r.notes, ["No window of another app there"], what)
            XCTAssertEqual(r.s.model.actions.selected, [], what)
        }
        try press(r)
        XCTAssertEqual(r.notes, [], "the old line goes with the next press")
        r.screen.hear?(.cancel)
        XCTAssertEqual(r.notes, [])
    }

    func testAPlainClickChoosesNothing() async throws {
        let r = try await rig()
        r.screen.point = CGPoint(x: 50, y: 50)
        try press(r, .option)
        r.screen.move(52, 51)
        r.screen.hear?(.choose)
        isOver(r, "a click")
        XCTAssertEqual(r.notes, ["Keep the button pressed, drag onto a window and let go"])
        XCTAssertEqual(r.s.model.actions.selected, [])
        XCTAssertTrue(r.s.model.actions.question == nil)
    }

    func testAProgramThatHasGone() async throws {
        let r = try await rig(tab: .services)
        let gone = "its program is not in the list of Processes. It may have ended, or the list is older"
        try press(r)
        r.screen.move(750, 50)
        r.screen.hear?(.choose)
        XCTAssertEqual(r.notes, ["Gone (99): \(gone)"])
        XCTAssertEqual(r.s.model.frame.tab.name, ProcessTab.processes.name)
        // Its number is another program's now.
        r.starts[15] = 77
        try press(r, .option)
        r.screen.move(50, 50)
        r.screen.hear?(.choose)
        XCTAssertEqual(r.notes, ["Other (15): \(gone)"])
        XCTAssertEqual(r.s.model.actions.selected, [])
        XCTAssertTrue(r.s.model.actions.question == nil)
    }

    func testHiddenByTheSearchAndByARule() async throws {
        let r = try await rig()
        r.s.model.type("launcher")
        await eventually("searched") { r.s.model.status.isOn }
        try press(r, .option)
        r.screen.move(50, 50)
        r.screen.hear?(.choose)
        XCTAssertEqual(r.notes, [])
        XCTAssertEqual(r.s.model.actions.notes.map(\.text), ["other (15) is hidden by the search \u{201C}launcher\u{201D}"])
        r.s.model.type("")
        await eventually("no search") { !r.s.model.status.isOn }
        ProcessCommand.hide(.macOS).run(in: r.s.model)
        await eventually("a rule") { r.s.model.isRuledOut(Self.rows[3].id) }
        try press(r, .option)
        r.screen.move(750, 250)
        r.screen.hear?(.choose)
        XCTAssertEqual(r.notes, [])
        XCTAssertEqual(r.s.model.actions.notes.last?.text, "\(Self.rows[3].shownName) (20) is hidden by \u{201C}Hide Apple's System Processes\u{201D} in the View menu")
        XCTAssertTrue(r.s.model.actions.question == nil, "a program that is not shown is not asked about")
        XCTAssertEqual(r.s.model.actions.selected, [])
        // #3231: nor is another one that is chosen.
        r.s.model.actions.select([Self.rows[0].id])
        try press(r, .option)
        r.screen.move(760, 250)
        r.screen.hear?(.choose)
        XCTAssertTrue(r.s.model.actions.question == nil && r.s.model.actions.selected == [Self.rows[0].id])
    }

    // MARK: every way out

    func testEscape() async throws {
        let r = try await rig()
        try press(r)
        r.screen.move(50, 50)
        r.screen.hear?(.cancel)
        isOver(r, "Escape")
        XCTAssertEqual(r.screen.orders.last, .place(onTop: false, .below, 7002))
        XCTAssertEqual(r.s.model.actions.selected, [])
        XCTAssertEqual(r.notes, [])
    }

    func testTheWindowClosesOrTheExtensionGoesOffMeanwhile() async throws {
        for goes in [{ $0.s.window.close() }, { $0.s.w.extLive = false }] as [(Rig) -> Void] {
            let r = try await rig()
            let finder = r.finder, model = r.s.model
            try press(r)
            r.screen.move(50, 50)
            goes(r)
            XCTAssertFalse(finder.isActive)
            isOver(r, "closed")
            XCTAssertEqual(r.screen.orders, [.back], "a window that closes is not ordered in again")
            finder.seams = r.screen.seams
            finder.begin(in: model, isHeld: true)
            XCTAssertFalse(finder.isActive, "nothing begins in a closed window")
        }
    }

    func testAQuestionThatCameMeanwhileStaysTheOnlyThing() async throws {
        let r = try await rig()
        try press(r, .option)
        r.screen.move(50, 50)
        r.s.model.actions.ask(force: false, [Self.rows[0].id])
        r.screen.hear?(.choose)
        isOver(r, "asked")
        XCTAssertEqual(r.s.model.actions.question?.targets.map(\.id.pid), [11])
        XCTAssertEqual(r.s.model.actions.selected, [])
        try press(r)
        ProcessCommand.findWindow.run(in: r.s.model)
        XCTAssertFalse(r.finder.isActive, "nor does it begin under one")
    }

    // MARK: Option

    func testWithOptionItAsksAndEndsNothing() async throws {
        let r = try await rig()
        try press(r, .option)
        r.screen.move(50, 50)
        XCTAssertTrue(r.s.model.actions.question == nil)
        r.screen.hear?(.choose)
        XCTAssertEqual(r.s.model.actions.question?.action, .end)
        XCTAssertEqual(r.s.model.actions.question?.targets.map(\.id.pid), [15])
        XCTAssertEqual(r.killed, 0)
        r.s.model.actions.answer(false)
        XCTAssertEqual(r.killed, 0)
        r.refusal = "a part of macOS"
        try press(r, .option)
        r.screen.move(500, 300)
        r.screen.hear?(.choose)
        XCTAssertTrue(r.s.model.actions.question == nil, "never for one that End refuses")
        XCTAssertEqual(r.s.model.actions.notes.map(\.text), ["shell (12) was left alone: a part of macOS"])
        XCTAssertEqual(r.killed, 0)
    }

    // MARK: from the menu

    func testFromTheMenuTheNextClickChooses() async throws {
        let r = try await rig(tab: .services)
        let view = try XCTUnwrap(ProcessMenu.all.last)
        let item = try XCTUnwrap(ProcessMenu.menu(view.entries, in: r.s.model).items.first { $0.title == "Find Window" } as? ProcessMenuItem)
        XCTAssertTrue(item.isEnabled, "on both tabs")
        XCTAssertEqual(item.toolTip, ProcessWindowFinder.menuTip)
        item.press()
        XCTAssertEqual(r.screen.held, [false])
        r.screen.move(50, 50)
        r.screen.hear?(.choose)
        isOver(r, "clicked")
        XCTAssertEqual(r.s.model.actions.selected.map(\.pid), [15])
        item.press()
        XCTAssertTrue(r.finder.isActive)
        try press(r)
        isOver(r, "a second press")
        // A key on the button, or VoiceOver's press: no mouse button is held.
        try XCTUnwrap(r.s.button("Find Window")).performClick(nil)
        XCTAssertEqual(r.screen.held.last, false)
        r.finder.cancel()
    }

    func testTheClickIsOneOfItsOwn() throws {
        let view = FindShieldView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        var heard: [ProcessWindowFinder.Event] = []
        view.hear = { heard.append($0) }
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseUp(with: try event(.leftMouseUp))
        XCTAssertEqual(heard, [], "the end of the click on the menu")
        view.mouseMoved(with: try event(.mouseMoved))
        view.mouseDown(with: try event(.leftMouseDown))
        XCTAssertEqual(heard, [.move])
        view.mouseUp(with: try event(.leftMouseUp))
        view.rightMouseUp(with: try event(.rightMouseUp))
        XCTAssertEqual(heard, [.move, .choose, .cancel])
        XCTAssertTrue(view.acceptsFirstMouse(for: nil))
    }

    // MARK: windows and places

    func testWhichWindowIsUnderThePointer() {
        let all = CGRect(x: 0, y: 0, width: 100, height: 100), point = CGPoint(x: 5, y: 5)
        func found(_ windows: [[String: Any]]) -> UInt32? { FoundWindow.under(point, in: windows)?.number }
        let plain = FakeScreen.window(1, 1, all)
        XCTAssertEqual(found([FakeScreen.window(2, 2, all, layer: 3), plain]), 2, "one that is kept on top")
        XCTAssertEqual(found([FakeScreen.window(2, 2, all, layer: 25), plain]), 1, "the menu bar")
        XCTAssertEqual(found([FakeScreen.window(2, 2, all, layer: 1_001), plain]), 1, "the frame itself")
        XCTAssertEqual(found([FakeScreen.window(2, 2, all, alpha: 0), plain]), 1, "one that nobody sees")
        XCTAssertTrue(found([FakeScreen.window(2, 2, all, layer: -2_147_483_603)]) == nil, "the desktop")
        XCTAssertEqual(FoundWindow.under(point, in: [FakeScreen.window(1, 1, all, owner: "two\nlines")])?.label, "two lines (1)")
    }

    func testThePlaceInTheOrder() {
        func list(_ numbers: [UInt32], layer: Int = 0) -> [[String: Any]] { numbers.map { FakeScreen.window($0, 1, .zero, layer: layer) } }
        let place = WindowPlace(of: 5, in: list([9], layer: 3) + list([1, 2, 5, 6]))
        XCTAssertEqual([place.above, place.below], [2, 6])
        func step(_ place: WindowPlace, _ now: [UInt32]) -> [Int] {
            let step = place.step(in: list(now))
            return [step.mode.rawValue, step.neighbour]
        }
        let above = NSWindow.OrderingMode.above.rawValue, below = NSWindow.OrderingMode.below.rawValue
        XCTAssertEqual(step(place, [1, 2, 6, 5]), [below, 2])
        XCTAssertEqual(step(place, [1, 6, 5]), [above, 6], "the one over it has gone")
        XCTAssertEqual(step(place, [1, 5]), [above, 0])
        XCTAssertEqual(step(WindowPlace(of: 5, in: list([5, 6])), [6, 5]), [above, 0], "it was in front")
        XCTAssertTrue(WindowPlace(of: 5, in: list([9], layer: 3) + list([5])).above == nil, "another level is no neighbour")
    }

    func testWithKeepOnTopItComesBackOnTop() async throws {
        let r = try await rig()
        r.s.model.frame.change { $0.isOnTop = true }
        try press(r)
        r.screen.hear?(.cancel)
        XCTAssertEqual(r.screen.orders, [.back, .place(onTop: true, .below, 7002)])
    }

    /// The main screen, one at its left and a larger one above it. Points are points on each, whatever its scale.
    func testTheScreensBeside() async throws {
        let r = try await rig()
        let main = CGRect(x: 0, y: 0, width: 1000, height: 800), left = CGRect(x: -1200, y: -100, width: 1200, height: 900), above = CGRect(x: 0, y: 800, width: 1600, height: 1000)
        r.screen.screens = [main, left, above]
        r.screen.windows = [FakeScreen.window(1, 15, CGRect(x: -1100, y: 100, width: 300, height: 200)), FakeScreen.window(2, 12, CGRect(x: 100, y: -900, width: 400, height: 300)),
                            FakeScreen.window(3, 11, CGRect(x: 0, y: 0, width: 1000, height: 800))]
        try press(r)
        r.screen.move(-1000, 150)
        XCTAssertEqual(r.screen.marks.last, FindMark(window: CGRect(x: -1100, y: 500, width: 300, height: 200), screen: left, text: "Example (15)"))
        r.screen.move(200, -800)
        XCTAssertEqual(r.screen.marks.last, FindMark(window: CGRect(x: 100, y: 1400, width: 400, height: 300), screen: above, text: "Example (12)"))
        r.screen.move(500, 400)
        XCTAssertEqual(r.screen.marks.last, FindMark(window: main, screen: main, text: "Example (11)"))
        r.finder.cancel()
    }

    func testTheLineStaysOnTheScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800), size = CGSize(width: 120, height: 20)
        func place(_ window: CGRect) -> CGRect { FindMark(window: window, screen: screen, text: "").place(label: size) }
        XCTAssertEqual(place(CGRect(x: 100, y: 100, width: 300, height: 200)).origin, CGPoint(x: 100, y: 304), "over it")
        XCTAssertEqual(place(screen).origin, CGPoint(x: 0, y: 773), "inside, under the frame")
        for window in [CGRect(x: 950, y: 100, width: 300, height: 200), CGRect(x: -200, y: -300, width: 300, height: 250), CGRect(x: 100, y: 700, width: 30, height: 300)] {
            XCTAssertTrue(screen.contains(place(window)), "\(window)")
        }
    }

    // MARK: our own windows

    func testThePanelsTakeNothing() {
        for takesClicks in [false, true] {
            let panel = ProcessFindPanel(NSRect(x: -500, y: 900, width: 40, height: 40), takesClicks: takesClicks)
            XCTAssertEqual(panel.ignoresMouseEvents, !takesClicks)
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.canBecomeMain)
            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertTrue(panel.isExcludedFromWindowsMenu)
            XCTAssertTrue(panel.collectionBehavior.contains(.ignoresCycle))
            XCTAssertFalse(panel.isVisible)
            XCTAssertGreaterThan(panel.level.rawValue, Int(CGWindowLevelForKey(.modalPanelWindow)), "never a target")
            XCTAssertEqual(panel.frame.origin, NSPoint(x: -500, y: 900))
        }
    }

    /// No event tap, no global monitor, and no question of macOS for a permission.
    func testWhatIsNotUsed() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/ProcessWindow")
        for file in ["ProcessWindowFinder.swift", "ProcessWindowMenu.swift"] {
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            for word in ["tapCreate", "addGlobalMonitor", "TrustedWithOptions", "CGRequest", "kCGWindowName ", "Logger(", "print("] { XCTAssertFalse(text.contains(word), "\(word) in \(file)") }
        }
    }

    // MARK: for the eye

    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        func write(_ view: NSView, _ name: String) throws {
            let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
        }
        for isDark in [true, false] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let r = try await rig()
            r.s.window.contentView?.appearance = NSApp?.appearance
            await r.s.settle()
            try write(try XCTUnwrap(r.s.window.contentView), "look-\(isDark ? "dark" : "light")-toolbar")
        }
        ThemeRuntime.palette = saved.0
        // A window that is half dark and half light, on a desktop.
        final class Desk: NSView {
            override func draw(_ dirtyRect: NSRect) {
                NSColor.gray.setFill(); bounds.fill()
                NSColor(white: 0.1, alpha: 1).setFill(); NSRect(x: 40, y: 40, width: 200, height: 220).fill()
                NSColor.white.setFill(); NSRect(x: 240, y: 40, width: 200, height: 220).fill()
            }
        }
        let desk = Desk(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        let mark = FindMarkView(FindMark(window: CGRect(x: 40, y: 40, width: 400, height: 220), screen: desk.bounds, text: "Example (4321)"), accent: NSColor(Neon.blue))
        mark.frame.origin = mark.area.origin
        desk.addSubview(mark)
        try write(desk, "look-dark-frame")
    }
}
