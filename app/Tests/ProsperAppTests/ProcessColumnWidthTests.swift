import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3230: the widths of the columns of the main list, their fit, their store and their sets, and the tips of cut texts.
/// No window is ordered in, and the mouse is made of events that are handed to the view.
@MainActor
final class ProcessColumnWidthTests: XCTestCase {
    @MainActor private final class Stage {
        let feed: ProcessFeed, model: ProcessInspectorModel, controller: ProcessTableController, window: NSWindow
        var saved: [[String: Double]] = []
        var table: ProcessNSTableView { controller.table }
        var clip: NSClipView { controller.scroll.contentView }

        init(_ rows: [ProcessRow], _ columns: [ProcessColumn], width: CGFloat, _ prepare: (ProcessInspectorModel) -> Void) async {
            _ = ThemeStore.shared
            feed = ProcessFeed(rows)
            model = feed.model(columns: columns)
            prepare(model)
            controller = ProcessTableController(model: model)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 404), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = controller.scroll
            model.keepWidths = { [weak self] in self?.saved.append($0) }
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            layout()
        }
        func layout() { window.contentView?.layoutSubtreeIfNeeded() }
        func column(_ column: ProcessColumn) -> NSTableColumn? { table.tableColumn(withIdentifier: .init(column.rawValue)) }
        func width(_ column: ProcessColumn) -> CGFloat { self.column(column)?.width ?? -1 }
        func place(_ column: ProcessColumn) -> Int { table.column(withIdentifier: .init(column.rawValue)) }
        func cell(_ column: ProcessColumn, row: Int = 0) -> ProcessCell? {
            table.view(atColumn: place(column), row: row, makeIfNecessary: false) as? ProcessCell
        }
        func fit(_ column: ProcessColumn) -> CGFloat { controller.tableView(table, sizeToFitWidthOfColumn: place(column)) }
        var sum: CGFloat { table.tableColumns.map(\.width).reduce(0, +) }
        func next(_ rows: [ProcessRow]) async {
            let count = feed.waits.count
            feed.rows = rows
            feed.go()
            await eventually("next") { feed.waits.count == count + 1 }
            layout()
        }
    }

    private func stage(_ rows: [ProcessRow] = [fakeProcess(1), fakeProcess(2)], _ columns: [ProcessColumn] = ProcessColumn.texts, width: CGFloat = 900,
                       _ prepare: (ProcessInspectorModel) -> Void = { _ in }) async -> Stage {
        let s = await Stage(rows, columns, width: width, prepare)
        addTeardownBlock { @MainActor in s.model.stop(); s.window.contentView = nil }
        return s
    }

    // MARK: by hand

    func testAnEdgeUnderTheMouse() async {
        let s = await stage(), name = s.width(.name)
        XCTAssertTrue(s.table.allowsColumnResizing)
        for column in s.table.tableColumns { XCTAssertTrue(column.resizingMask.contains(.userResizingMask), column.identifier.rawValue) }
        XCTAssertEqual(s.sum, s.clip.bounds.width, accuracy: 1, "the name has what is left")
        s.controller.isDragged = { true }
        for width in [90, 110, 130] as [CGFloat] {
            s.column(.pid)?.width = width
            s.layout()
            XCTAssertEqual(s.cell(.pid)?.frame.width ?? 0, width, accuracy: 1, "the cells at once")
            XCTAssertEqual(s.width(.name), name, "no other edge moves under the mouse")
        }
        XCTAssertEqual(s.saved, [], "not at each step")
        await s.next([fakeProcess(1, memory: 9 << 20), fakeProcess(3)])
        s.window.setContentSize(NSSize(width: 1_000, height: 404))
        s.layout()
        XCTAssertEqual([s.width(.pid), s.width(.name)], [130, name], "neither a reading meanwhile nor the window changes a width")
        s.column(.pid)?.width = 140         // under a real mouse the default mode of the run loop, in which the end is told, does not come before it
        s.controller.isDragged = { false }
        await eventually("let go") { abs(s.sum - s.clip.bounds.width) <= 1 }
        XCTAssertEqual(s.saved.last, ["pid": 140 / Double(ThemeRuntime.scale)])
        XCTAssertFalse(s.window.isKeyWindow || s.window.isVisible)
    }

    func testTheLeastWidthAndTheNameByHand() async {
        let s = await stage()
        s.column(.name)?.width = 1
        XCTAssertEqual(s.width(.name), sz(ProcessColumn.name.leastWidth))
        s.column(.name)?.width = 250
        s.column(.user)?.width = 1
        XCTAssertEqual(s.width(.user), sz(ProcessColumn.user.leastWidth))
        XCTAssertEqual(s.width(.name), 250, "its own width now, not what is left")
        s.window.setContentSize(NSSize(width: 1_200, height: 404))
        s.layout()
        XCTAssertEqual(s.width(.name), 250)
        s.model.resetWidths()
        XCTAssertEqual(s.width(.user), sz(ProcessColumn.user.spec.width))
        XCTAssertEqual(s.sum, s.clip.bounds.width, accuracy: 1)
        XCTAssertEqual(s.saved.last, [:])
        s.window.setContentSize(NSSize(width: 1_000, height: 404))
        s.layout()
        XCTAssertEqual(s.sum, s.clip.bounds.width, accuracy: 1, "with the window")
    }

    /// Scrolled sideways, the header of the name stands over the others and has an edge of its own.
    func testTheEdgeOfTheHeldName() async throws {
        let s = await stage(width: 420)
        s.clip.scroll(to: NSPoint(x: 100, y: s.clip.bounds.minY))
        s.controller.scroll.reflectScrolledClipView(s.clip)
        let name = try XCTUnwrap((s.table.headerView as? ProcessHeaderView)?.name)
        XCTAssertFalse(name.isHidden)
        func send(_ type: NSEvent.EventType, _ x: CGFloat, clicks: Int = 1) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: name.convert(NSPoint(x: x, y: 5), to: nil), modifierFlags: [], timestamp: 0,
                                                         windowNumber: s.window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
            switch type {
            case .leftMouseDown: name.mouseDown(with: event)
            case .leftMouseDragged: name.mouseDragged(with: event)
            default: name.mouseUp(with: event)
            }
        }
        let before = s.width(.name), edge = name.bounds.maxX - 2
        try send(.leftMouseDown, edge)
        XCTAssertTrue(s.controller.isDragged())
        try send(.leftMouseDragged, edge + 30)
        XCTAssertEqual(s.width(.name), before + 30, accuracy: 1)
        XCTAssertEqual(name.frame.width, s.width(.name), "the header with it")
        try send(.leftMouseUp, edge + 30)
        XCTAssertFalse(s.controller.isDragged())
        XCTAssertEqual(s.saved.last?["name"] ?? 0, Double((before + 30) / ThemeRuntime.scale), accuracy: 1)
        XCTAssertTrue(s.model.tree.sort == nil, "an edge sorts nothing")
        try send(.leftMouseDown, name.bounds.maxX - 2, clicks: 2)
        try send(.leftMouseUp, name.bounds.maxX - 2, clicks: 2)
        XCTAssertEqual(s.width(.name), s.fit(.name), accuracy: 1)
        XCTAssertTrue(s.model.tree.sort == nil)
    }

    // MARK: the fit

    func testADoubleClickFitsWhatIsInView() async {
        let long = String(repeating: "wide name ", count: 5)
        let names: [Int32: String] = [3: long, 199: long + long], user = String(repeating: "W", count: 300)
        let rows = (1...200 as ClosedRange<Int32>).map { fakeProcess($0, name: names[$0], user: $0 == 2 ? user : "example") }
        let s = await stage(rows, width: 1_200)
        s.column(.name)?.width = s.fit(.name)
        s.layout()
        XCTAssertEqual(s.cell(.name, row: 2)?.label.isCut, false)
        let wide = s.fit(.name)
        XCTAssertLessThan(wide, sz(500), "not the longer one far below")
        s.column(.name)?.width = wide - 12
        s.layout()
        XCTAssertEqual(s.cell(.name, row: 2)?.label.isCut, true, "no wider than it must be")
        XCTAssertEqual(s.fit(.user), sz(ProcessColumnWidths.widestFit), "with a limit")
        let title = ProcessHeaderCell.text("PID", isOn: true).size().width
        XCTAssertGreaterThan(s.fit(.pid), title + sz(12))
        XCTAssertLessThan(s.fit(.pid), sz(ProcessColumn.pid.spec.width))
    }

    /// The bar takes room from the rows, and AppKit tells of that before it tells of the wider column.
    func testAWiderNameStaysWhenItBringsAPermanentScrollBar() async {
        let s = await stage(), wide = s.clip.bounds.width + 100
        s.controller.scroll.scrollerStyle = .legacy
        s.layout()
        s.column(.name)?.width = wide
        s.layout()
        XCTAssertEqual(s.width(.name), wide)
        XCTAssertEqual(s.saved.last, ["name": Double(wide / ThemeRuntime.scale)])
        s.model.resetWidths()
        s.layout()
        XCTAssertEqual(s.sum, s.clip.bounds.width, accuracy: 1, "what is left again")
        s.window.setContentSize(NSSize(width: 1_100, height: 404))
        s.layout()
        XCTAssertEqual(s.sum, s.clip.bounds.width, accuracy: 1, "with the window")
    }

    // MARK: kept

    func testWidthsAreKeptByName() async {
        let key = "processInspectorColumnWidths", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        Preferences.defaults.set(["pid": 123.0, "from-the-future": 80.0, "cpu": 1e9, "disk": -4.0, "user": "wide", "memory": Double.nan] as [String: Any], forKey: key)
        let model = ProcessInspectorWindow().makeModel()        // never started: it reads no real process
        XCTAssertEqual(model.widths, ["pid": 123, "from-the-future": 80], "what is broken or huge is the usual width")
        model.widen(.path, to: 1e12)
        model.widen(.path, to: .nan)
        XCTAssertTrue(Preferences.processInspectorColumnWidths["path"] == nil, "not while it is dragged")
        model.stop()
        XCTAssertEqual(Preferences.processInspectorColumnWidths, ["pid": 123, "from-the-future": 80, "path": 2_000], "closed with the edge in the hand")
        model.resetWidths()
        XCTAssertEqual(Preferences.processInspectorColumnWidths.count, 3, "a closed window keeps nothing")
        let s = await stage { $0.takeKeptLook(Locale(identifier: "en_US")) }
        XCTAssertEqual(s.width(.pid), sz(123).rounded())
        for damaged in ["wide", 5, [1, 2], Data()] as [Any] { XCTAssertEqual(ProcessColumnWidths.known(damaged), [:]) }
    }

    func testResetInTheChooserAndUndo() async {
        let s = await stage { $0.widen(.pid, to: 200) }
        XCTAssertEqual(s.width(.pid), sz(200))
        s.model.choice.openChooser()
        XCTAssertTrue(s.model.choice.canResetWidths)
        XCTAssertFalse(s.model.choice.canUndo)
        s.model.resetWidths()
        XCTAssertEqual(s.width(.pid), sz(ProcessColumn.pid.spec.width))
        XCTAssertFalse(s.model.choice.canResetWidths)
        XCTAssertTrue(s.model.choice.canUndo)
        s.model.choice.undo()
        XCTAssertEqual(s.width(.pid), sz(200))
    }

    func testASetKeepsWidthsAndSorting() async throws {
        let s = await stage(), choice = s.model.choice
        s.column(.pid)?.width = 140
        s.model.click(.memory)
        choice.askName()
        choice.type("Mine")
        choice.save()
        let set = try XCTUnwrap(ProcessColumnSet.sets(stored: choice.sets.map(\.kept)).first)
        XCTAssertEqual(set, choice.sets.first, "through the store")
        s.model.resetWidths()
        s.model.widen(.path, to: 333)
        s.model.sort(by: nil)
        s.model.show([.name, .user])
        s.model.show(set)
        XCTAssertEqual(s.model.columns, ProcessColumn.texts)
        XCTAssertEqual(s.width(.pid), 140, accuracy: 1)
        XCTAssertEqual(s.model.widths["path"], 333, "a column that the set has not keeps its own")
        XCTAssertEqual(s.model.tree.sort, ProcessSort(column: .memory, ascending: false))
        let old = try XCTUnwrap(ProcessColumnSet.sets(stored: [["name": "Old", "columns": ["name", "pid", "memory"]] as [String: Any]]).first)
        s.model.show(old)
        XCTAssertEqual(s.model.columns, [.name, .pid, .memory])
        XCTAssertEqual(s.width(.pid), 140, accuracy: 1, "an old set says nothing of widths")
        XCTAssertEqual(s.model.tree.sort?.column, .memory, "nor of the order")
        let odd = ProcessColumnSet.sets(stored: [["name": "Odd", "columns": ["pid"], "widths": ["pid": "x"], "sort": "from-the-future"] as [String: Any]]).first
        s.model.show(try XCTUnwrap(odd))
        XCTAssertEqual(s.width(.pid), sz(ProcessColumn.pid.spec.width))
        XCTAssertTrue(s.model.tree.sort == nil)
    }

    // MARK: tips

    func testACutTextIsWholeInATip() async throws {
        let name = "A program with quite a long name of its own", user = "someone\u{202E}\nwith a long name"
        let s = await stage([fakeProcess(1, name: name, path: "/opt/one", user: user)], width: 1_000)
        func tip(_ cell: ProcessCell) -> String { cell.label.view(cell.label, stringForToolTip: 0, point: .zero, userData: nil) }
        /// What AppKit shows over a cell that is cut.
        func isExpanded(_ cell: ProcessCell) throws -> Bool {
            let inner = try XCTUnwrap(cell.label.cell)
            return cell.label.allowsExpansionToolTips && !inner.expansionFrame(withFrame: cell.label.bounds, in: cell.label).isEmpty
        }
        let one = try XCTUnwrap(s.cell(.name)), other = try XCTUnwrap(s.cell(.user))
        s.column(.user)?.width = 400
        s.column(.name)?.width = 500
        s.layout()
        XCTAssertFalse(try isExpanded(other))
        XCTAssertTrue(tip(one).hasPrefix("Path: /opt/one"), "it fits: only what the tip says besides")
        s.column(.user)?.width = 60
        s.column(.name)?.width = 130
        s.layout()
        XCTAssertTrue(try isExpanded(other))
        XCTAssertEqual(other.label.stringValue, ProcessText.shown(user), "the tip is the cell's own text, cleaned")
        XCTAssertTrue(tip(one).hasPrefix(name + "\nPath: /opt/one"))
        XCTAssertFalse(one.label.allowsExpansionToolTips, "one tip, not two")
        for column in ProcessColumn.allCases where column.spec.isText && column != .name {
            XCTAssertTrue(ProcessCell(column) { _ in }.label.allowsExpansionToolTips, column.rawValue)
        }
    }
}
