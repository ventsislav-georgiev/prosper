import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// An answer of the window server, made up.
private func info(_ id: Any, _ pid: Any, _ app: Any? = nil, _ title: Any? = nil, _ box: (Double, Double, Double, Double)? = (0, 0, 800, 600), on: Any? = true) -> [String: Any] {
    // A number of macOS is an NSNumber; one of Swift in an Any would fit no other kind.
    func number(_ value: Any) -> Any { (value as? Int).map { NSNumber(value: $0) } ?? value }
    var all: [String: Any] = [kCGWindowNumber as String: number(id), kCGWindowOwnerPID as String: number(pid)]
    all[kCGWindowOwnerName as String] = app
    all[kCGWindowName as String] = title
    all[kCGWindowIsOnscreen as String] = on
    all[kCGWindowBounds as String] = box.map { ["X": $0.0, "Y": $0.1, "Width": $0.2, "Height": $0.3] }
    return all
}
private let one = MacScreen(name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1_500, height: 1_000))
private let two = MacScreen(name: "Desk", frame: CGRect(x: 1_500, y: -200, width: 2_000, height: 1_200))

/// The windows as they are read: given, and held back while `held`.
private final class Windows: @unchecked Sendable {
    private let lock = NSLock()
    private var _infos: [[String: Any]]?, _may: Bool, _held = false, _reads = 0, _onMain = 0, _pauses = 0, _ticks = 0
    init(_ infos: [[String: Any]]?, titles: Bool = true) { (_infos, _may) = (infos, titles) }
    var infos: [[String: Any]]? { get { lock.withLock { _infos } } set { lock.withLock { _infos = newValue } } }
    var may: Bool { get { lock.withLock { _may } } set { lock.withLock { _may = newValue } } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var reads: Int { lock.withLock { _reads } }
    var onMain: Int { lock.withLock { _onMain } }
    /// How many pauses run now.
    var pauses: Int { lock.withLock { _pauses } }
    /// The next pause ends.
    func tick() { lock.withLock { _ticks += 1 } }

    var reader: MacWindowReader {
        MacWindowReader(read: { [self] in
            lock.withLock { (_reads, _onMain) = (_reads + 1, _onMain + (Thread.isMainThread ? 1 : 0)) }
            while held { usleep(1_000) }
            return lock.withLock { MacWindowReading(windows: _infos?.compactMap(MacWindow.init), mayHaveTitles: _may, programs: [7: "/Applications/Shop.app/Contents/MacOS/Shop"]) }
        }, screens: { [one, two] })
    }
    @Sendable func pause() async throws {
        lock.withLock { _pauses += 1 }
        defer { lock.withLock { _pauses -= 1 } }
        while !(lock.withLock { if _ticks > 0 { _ticks -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(1)) }
    }
}

/// #3234: the reader and the list, without the window. No window of this Mac is read, and nothing is moved or asked.
@MainActor
final class ProcessWindowListTests: XCTestCase {
    private func model(_ source: Windows, layout: PlainListLayout = .init()) -> ProcessWindowList {
        let model = ProcessWindowList(reader: source.reader, layout: layout, pause: { try await source.pause() })
        addTeardownBlock { @MainActor in
            source.held = false
            model.stop()
        }
        return model
    }
    private func texts(_ model: ProcessWindowList, _ column: Int) -> [String] { model.list.visible.compactMap { $0.cell(column)?.text } }

    // MARK: the reader

    func testAWindowIsReadFromWhatMacOSTells() throws {
        let window = try XCTUnwrap(MacWindow(info(41, 7, "Shop", "Orders", (10, 20, 300, 200))))
        XCTAssertEqual(window.id, 41)
        XCTAssertEqual(window.pid, 7)
        XCTAssertEqual(window.app, "Shop")
        XCTAssertEqual(window.title, "Orders")
        XCTAssertEqual(window.bounds, CGRect(x: 10, y: 20, width: 300, height: 200))
        XCTAssertTrue(window.isOnScreen)
        // Damaged answers: without a number it is no window; anything else is only not known.
        XCTAssertTrue(MacWindow([:]) == nil)
        XCTAssertTrue(MacWindow(info(-1, 7)) == nil)
        XCTAssertTrue(MacWindow(info("41", 7)) == nil)
        XCTAssertTrue(MacWindow(info(41, 1 << 40)) == nil)
        let bare = try XCTUnwrap(MacWindow(info(42, 8, 5, 6, nil, on: nil)))
        XCTAssertTrue(bare.app.isEmpty && bare.title == nil && bare.bounds == nil && !bare.isOnScreen)
        XCTAssertTrue(try XCTUnwrap(MacWindow(info(43, 8, "a", "b", (0, 0, .infinity, 5)))).bounds == nil)
        XCTAssertTrue(try XCTUnwrap(MacWindow(info(43, 8, "a", "b", (.nan, 0, 5, 5)))).bounds == nil)
        XCTAssertEqual(MacWindow(info(44, 8, "a\nb", " one\u{202E}\ntwo "))?.title, "one two")
        XCTAssertEqual(MacWindow(info(44, 8, "a", String(repeating: "x", count: 90_000)))?.title?.count, MacWindow.longestTitle)
    }

    /// What prints a window, on purpose or by accident, has no title of it.
    func testATitleIsNotInWhatIsPrinted() throws {
        let window = try XCTUnwrap(MacWindow(info(41, 7, "Shop", "hunter2")))
        var dumped = ""
        dump(window, to: &dumped)
        for text in ["\(window)", String(reflecting: window), "\([window])", "\(MacWindowReading(windows: [window]))", dumped] { XCTAssertFalse(text.contains("hunter2"), "a title is printed") }
    }

    func testTheScreenIsTheOneWithMostOfTheWindow() {
        func name(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> String? { MacScreen.of(CGRect(x: x, y: y, width: w, height: h), in: [one, two])?.name }
        XCTAssertEqual(name(100, 100, 400, 300), "Built-in")
        XCTAssertEqual(name(1_300, 100, 1_000, 300), "Desk")
        XCTAssertEqual(name(1_000, 100, 700, 300), "Built-in")
        XCTAssertTrue(name(-5_000, 0, 100, 100) == nil && name(10, 10, 0, 0) == nil)
        XCTAssertTrue(MacScreen.of(CGRect(x: 0, y: 0, width: 9, height: 9), in: []) == nil)
    }

    // MARK: the list

    func testTheRowsTheOrderAndTheStatus() async throws {
        let source = Windows([info(3, 9, "Writer", "b", (1_600, 0, 1_200, 800), on: false), info(2, 7, "Shop", "Orders", (0, 0, 90, 100)), info(1, 7, "Shop", "", (0, 0, 1_000, 10)),
                              info(4, 5, nil, "x", nil), info(2, 7, "Shop", "again")])
        let model = model(source)
        XCTAssertEqual(model.status, "Reading\u{2026}")
        await model.readNow()
        XCTAssertEqual(source.onMain, 0)
        XCTAssertEqual(model.list.visible.map(\.id), ["2", "1", "3", "4"], "by app, then by title; what is not known is last")
        XCTAssertEqual(texts(model, 0), ["Shop", "Shop", "Writer", "\u{2013}"])
        XCTAssertEqual(texts(model, 1), ["Orders", "", "b", "x"])
        XCTAssertEqual(texts(model, 2), ["7", "7", "9", "5"])
        XCTAssertEqual(texts(model, 3), ["90 \u{D7} 100", "\(1_000.formatted()) \u{D7} 10", "\(1_200.formatted()) \u{D7} 800", "\u{2013}"])
        XCTAssertEqual(texts(model, 4), ["Built-in", "Built-in", "Desk", "\u{2013}"])
        XCTAssertEqual(texts(model, 5), ["Yes", "Yes", "", "Yes"])
        XCTAssertEqual(model.status, "4 windows, 3 on screen")
        XCTAssertFalse(model.lacksTitles)
        XCTAssertEqual(model.list.visible.last?.spoken, "A program, x, process 5, on screen")
        XCTAssertEqual(model.list.visible.first?.spoken, "Shop, Orders, process 7, 90 \u{D7} 100, Built-in, on screen")
        XCTAssertEqual(model.list.visible.first?.program, "/Applications/Shop.app/Contents/MacOS/Shop")
        model.list.click("size")
        XCTAssertEqual(model.list.visible.map(\.id), ["3", "1", "2", "4"], "the largest first, by the area")
        model.list.filter = "desk writer"
        XCTAssertEqual(model.list.visible.map(\.id), ["3"])
        model.list.filter = ""
        model.list.turn(ProcessWindowList.away)
        XCTAssertEqual(model.list.visible.map(\.id), ["1", "2", "4"])
        XCTAssertEqual(model.list.counts.unnamed, 1)
    }

    /// s10.5c: without the permission every other column is there, and one line says why there is no title.
    func testWithoutThePermissionThereAreRowsWithoutTitlesAndTheReason() async throws {
        let source = Windows([info(1, 7, "Shop"), info(2, 8, "Prosper", "Its own")], titles: false), model = model(source)
        var opened = 0
        model.openPermission = { opened += 1 }
        await model.readNow()
        XCTAssertTrue(model.lacksTitles)
        XCTAssertEqual(texts(model, 0), ["Prosper", "Shop"])
        XCTAssertEqual(texts(model, 1), ["Its own", "\u{2013}"], "macOS gives the titles of its own windows to each app")
        XCTAssertEqual(model.list.visible.last?.cell(1)?.hint, ProcessWindowList.needsPermission)
        XCTAssertEqual(texts(model, 4), ["Built-in", "Built-in"])
        XCTAssertEqual(opened, 0, "nothing is asked for by itself")
        // Given meanwhile.
        source.may = true
        source.infos = [info(1, 7, "Shop", "Orders"), info(3, 7, "Shop")]
        await model.readNow()
        XCTAssertFalse(model.lacksTitles)
        XCTAssertEqual(model.list.visible.last?.cell(1)?.hint, "The window has no title")
    }

    func testAFailedReadingKeepsTheOldRowsAndSaysSo() async {
        let source = Windows(nil), model = model(source)
        await model.readNow()
        XCTAssertEqual(model.status, "macOS did not give the list of the windows.")
        source.infos = [info(1, 7, "Shop", "a")]
        await model.readNow()
        XCTAssertEqual(model.status, "1 window, 1 on screen")
        source.infos = nil
        await model.readNow()
        XCTAssertEqual(model.status, "macOS did not give the list of the windows. This one is older.")
        XCTAssertEqual(model.list.visible.count, 1)
    }

    func testItReadsOnlyWhileItIsSeenAndOneAtATime() async {
        let source = Windows([info(1, 7, "Shop", "a")]), model = model(source)
        XCTAssertEqual(source.reads, 0, "making it reads nothing")
        model.isSeen = true
        await eventually("the first") { source.reads == 1 && source.pauses == 1 }
        source.tick()
        await eventually("the next one after the pause") { source.reads == 2 && source.pauses == 1 }
        model.isSeen = false
        await eventually("no pause is left") { source.pauses == 0 }
        XCTAssertEqual(source.reads, 2)
        // Seen again while a reading is held: there is no second one beside it.
        source.held = true
        model.isSeen = true
        await eventually("held") { source.reads == 3 }
        model.refresh()
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(source.reads, 3)
        // Closed meanwhile: the late answer fills nothing, and nothing goes on.
        model.stop()
        source.held = false
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(model.list.visible.isEmpty && source.pauses == 0)
        model.isSeen = true
        await model.readNow()
        XCTAssertEqual(source.reads, 3, "a stopped one never reads again")
    }

    func testGoToProcessGivesThePidAndSaysWhyNot() async throws {
        let source = Windows([info(1, 7, "Shop", "a")]), model = model(source)
        var went: [Int32] = [], why: String?, later: ((String) -> Void)?, spoken: [String] = []
        model.goToProcess = { went.append($0); later = $1; return why }
        model.announce = { spoken.append($0) }
        await model.readNow()
        let row = try XCTUnwrap(model.list.visible.first)
        XCTAssertTrue(row.canOpen)
        model.list.opening?.run(row)
        XCTAssertEqual(went, [7])
        XCTAssertTrue(model.said == nil)
        why = "it has ended"
        model.go(row)
        XCTAssertEqual(model.said, "Go to Process: it has ended")
        why = nil
        model.go(row)
        XCTAssertTrue(model.said == nil, "the old line goes")
        later?("Go to Program: gone")
        XCTAssertEqual(spoken, ["Go to Process: it has ended", "Go to Program: gone"])
        // The window went meanwhile, and its row with it.
        source.infos = []
        await model.readNow()
        model.go(row)
        XCTAssertEqual(went, [7, 7, 7])
    }

    func testBringToFrontIsTheActOfTheWindowMenu() async throws {
        let source = Windows([info(1, 7, "Shop", "a"), info(2, 8, "Prosper", "b"), info(3, 9, "agent", "c")]), model = model(source)
        final class Acts: @unchecked Sendable { let lock = NSLock(); var all: [String] = []; var answer = ProcessWindowOutcome.done }
        let acts = Acts()
        var isTrusted = false
        model.access = ProcessWindowAccess(ownPID: 8, isTrusted: { isTrusted }, isApp: { $0 != 9 }, act: { act, pid, window in
            acts.lock.withLock { acts.all.append("\(act) \(pid) \(window)"); return acts.answer }
        })
        await model.readNow()
        func rows(_ ids: String...) -> [PlainListRow] { model.list.rows.filter { ids.contains($0.id) } }
        func entry(_ ids: String...) throws -> PlainList.Main.Entry { try XCTUnwrap(XCTUnwrap(model.list.entries?(model.list.rows.filter { ids.contains($0.id) }).first)) }
        XCTAssertFalse(try entry("1").isEnabled)
        XCTAssertEqual(try entry("1").hint, "Bring to Front is not possible: \(ProcessActions.whyNoAccess)")
        isTrusted = true
        XCTAssertEqual(try entry("2").hint, "Bring to Front is not possible: this is Prosper's own window")
        XCTAssertEqual(try entry("3").hint, "Bring to Front is not possible: its program is no app")
        XCTAssertEqual(try entry("1", "2").hint, "Bring to Front is not possible: choose one window first")
        for row in rows("2", "3") { model.bringToFront(row) }
        XCTAssertTrue(try entry("1").isEnabled)
        try entry("1").run()
        await eventually("done") { acts.lock.withLock { acts.all } == ["front 7 1"] }
        for (answer, text) in [(ProcessWindowOutcome.gone, "Shop: the window is gone"), (.silent, "Shop does not answer for this window"), (.refused, "Shop: Bring to Front is not possible for this window")] {
            acts.lock.withLock { acts.answer = answer }
            try entry("1").run()
            await eventually(text) { model.said == text }
        }
    }
}

/// #3234: the window itself, built and never shown.
@MainActor
final class ProcessWindowListWindowTests: XCTestCase {
    @MainActor private final class Rig {
        let main = ProcessInspectorWindow(), feed: ProcessFeed, source: Windows
        var presented = 0, isCovered = false, opened = 0
        var windows: ProcessWindowListWindow { main.windowList }
        init(_ source: Windows, _ rows: [ProcessRow]) {
            (self.source, feed) = (source, ProcessFeed(rows))
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            let signals = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { pid in rows.first { $0.id.pid == pid }?.id.startedMicroseconds })
            main.makeModel = { [unowned self] in feed.model(signals: signals) }
            windows.present = { [unowned self] _ in presented += 1 }
            windows.rememberFrame = { _ in }
            windows.isOnTop = { false }
            windows.isCovered = { [unowned self] _ in isCovered }
            windows.makeModel = { [unowned self] in
                let source = self.source, model = ProcessWindowList(reader: source.reader, pause: { try await source.pause() })
                model.openPermission = { [unowned self] in opened += 1 }
                return model
            }
            main.extLive = true
        }
    }
    private func rig(_ source: Windows = Windows([info(1, 7, "Shop", "Orders"), info(2, 9, "Writer", "Letter")]), _ rows: [ProcessRow] = []) -> Rig {
        let r = Rig(source, rows)
        addTeardownBlock { @MainActor in
            r.source.held = false
            r.main.extLive = false
        }
        return r
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func settle(_ window: NSWindow?) async {
        for _ in 0..<6 { window?.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func key(_ text: String, _ code: UInt16, _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private func opened(_ r: Rig) async throws -> (ProcessWindowList, ProcessDetailNSWindow, PlainListTable, PlainListController) {
        XCTAssertTrue(r.windows.open())
        let window = try XCTUnwrap(r.windows.window), model = try XCTUnwrap(r.windows.model)
        await eventually("read") { model.list.rows.count == r.source.infos?.count }
        await settle(window)
        let table = try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first)
        return (model, window, table, try XCTUnwrap(table.delegate as? PlainListController))
    }

    func testOneWindowFromTheToolsMenuThatStaysWithoutTheMainOneAndGoesWithTheExtension() async throws {
        let r = rig()
        XCTAssertTrue(r.main.show())
        XCTAssertEqual(r.source.reads, 0, "nothing is read before it is opened")
        ProcessCommand.windows.run(in: try XCTUnwrap(r.main.model))
        let window = try XCTUnwrap(r.windows.window)
        XCTAssertEqual(window.title, "Windows")
        XCTAssertTrue(r.windows.open() && r.windows.window === window)
        XCTAssertEqual(r.presented, 2)
        r.main.window?.close()
        XCTAssertTrue(r.main.window == nil && r.windows.window === window)
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 780, height: 450))
        r.main.extLive = false
        XCTAssertTrue(r.windows.window == nil && r.windows.model == nil)
        await eventually("nothing waits") { r.source.pauses == 0 }
        XCTAssertFalse(r.windows.open())
        XCTAssertFalse(window.isVisible)
    }

    func testACoveredWindowReadsNothing() async throws {
        let r = rig(), (model, window, _, _) = try await opened(r)
        await eventually("between two readings") { r.source.pauses == 1 }
        r.isCovered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(model.isSeen)
        await eventually("nothing waits") { r.source.pauses == 0 }
        let reads = r.source.reads
        r.isCovered = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        await eventually("read at once") { r.source.reads == reads + 1 }
    }

    func testTheMenuTheKeysAndCopy() async throws {
        defer { Pasteboard.general.clearContents() }
        let r = rig(), (model, window, table, controller) = try await opened(r)
        XCTAssertEqual(table.tableColumns.map(\.title), ["App \u{2191}", "Title", "PID", "Size", "Screen", "On Screen"])
        XCTAssertEqual(controller.menu(row: 0, column: 1).items.map(\.title),
                       ["Go to Process", "Bring to Front", "", "Copy", "Copy \"Title\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
        XCTAssertTrue(window.firstResponder === table, "the list has the keys from the start")
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.onCopy?()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "Shop\tOrders\t7\t800 \u{D7} 600\tBuilt-in\tYes")
        await eventually("between two readings") { r.source.pauses == 1 }
        let reads = r.source.reads
        XCTAssertTrue(window.performKeyEquivalent(with: try key("r", 15, .command)))
        await eventually("Command-R reads") { r.source.reads == reads + 1 }
        XCTAssertEqual(model.list.selection, ["1"], "a new reading leaves the choice")
        model.list.filter = "letter"
        window.sendEvent(try key("\u{1B}", 53))
        XCTAssertTrue(model.list.filter.isEmpty && r.windows.window != nil, "Escape empties the filter first")
        window.sendEvent(try key("\u{1B}", 53))
        XCTAssertTrue(r.windows.window == nil)
    }

    /// 274c: also when the main window is closed.
    func testReturnSelectsTheProcessInTheMainWindow() async throws {
        let rows = [fakeProcess(7, path: "/opt/a"), fakeProcess(9, path: "/opt/b")], r = rig(rows: rows), (model, _, table, _) = try await opened(r)
        table.selectRowIndexes([1], byExtendingSelection: false)
        table.keyDown(with: try key("\r", 36))
        XCTAssertTrue(r.main.window != nil, "it opens")
        await eventually("chosen") { r.main.model?.actions.selected == [rows[1].id] }
        XCTAssertTrue(model.said == nil)
        r.main.model?.stop()
    }
    private func rig(rows: [ProcessRow]) -> Rig { rig(Windows([info(1, 7, "Shop", "Orders"), info(2, 9, "Writer", "Letter")]), rows) }

    /// The line about the permission takes its place under the list, and only then.
    func testTheLineAboutThePermissionHasItsPlace() async throws {
        func height(_ titles: Bool) async throws -> CGFloat {
            let r = rig(Windows([info(1, 7, "Shop")], titles: titles)), (_, _, table, _) = try await opened(r)
            XCTAssertEqual(r.opened, 0)
            return try XCTUnwrap(table.enclosingScrollView).frame.height
        }
        let with = try await height(false), without = try await height(true)
        XCTAssertLessThan(with, without - 10)
    }

    /// At the usual size every column is there, with permanent bars too; the titles and the usual words fit.
    func testTheColumnsFit() async throws {
        _ = ThemeStore.shared
        let (_, _, table, _) = try await opened(rig())
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        XCTAssertLessThanOrEqual(ProcessWindowList.columns.reduce(0) { $0 + sz($1.width) } + bar, sz(860))
        for column in table.tableColumns { XCTAssertLessThanOrEqual(column.headerCell.cellSize.width.rounded(.up) + 1, column.width, column.title) }
        let font = PlainListLook(generation: 0, isMain: true).digits
        for (word, id) in [("9999999", "pid"), ("10,000 \u{D7} 10,000", "size")] {
            let width = (word as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1 + 2 * sz(6)
            XCTAssertLessThanOrEqual(width, try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == id }).width, word)
        }
    }

    /// For the eye.
    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for (name, isDark, titles, isSmall) in [("dark", true, true, false), ("light", false, true, false), ("dark-no-titles", true, false, false), ("light-no-titles-small", false, false, true)] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            func text(_ title: String) -> String? { titles ? title : nil }
            let r = rig(Windows([info(1, 7, "Shop", text("Orders of this week")), info(2, 7, "Shop", text("Settings"), (1_700, 0, 1_440, 900)), info(3, 9, "Writer", text("A letter with a long name that does not fit its column at all.txt"), (0, 0, 1_200, 800), on: false),
                                 info(4, 11, "Window Server", text("Menubar"), (0, 0, 1_500, 33)), info(5, 12, nil, text(""), (-900, -900, 1, 1), on: false)], titles: titles))
            let (_, window, table, _) = try await opened(r)
            window.contentView?.appearance = NSApp?.appearance
            if isSmall { window.setContentSize(ProcessWindowListWindow.contentMinSize(scale: ThemeRuntime.scale)) }
            table.selectRowIndexes([1], byExtendingSelection: false)
            await settle(window)
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width) * 2, pixelsHigh: Int(page.bounds.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = page.bounds.size
            page.cacheDisplay(in: page.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("windows-\(name).png"))
            r.main.extLive = false
        }
    }
}
