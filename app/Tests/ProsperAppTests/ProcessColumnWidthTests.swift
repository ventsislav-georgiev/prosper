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
        let before = s.width(.name), edge = name.bounds.maxX - 2, writes = s.saved.count
        try send(.leftMouseDown, edge)
        XCTAssertTrue(s.controller.isDragged())
        try send(.leftMouseDragged, edge + 30)
        XCTAssertEqual(s.width(.name), before + 30, accuracy: 1)
        XCTAssertEqual(name.frame.width, s.width(.name), "the header with it")
        // #3381: the run loop turns in its default mode between two steps, as nothing tracks the mouse here.
        for step in [10, 30] as [CGFloat] {
            try send(.leftMouseDragged, edge + step)
            await withCheckedContinuation { turned in RunLoop.main.perform(inModes: [.default]) { turned.resume() } }
        }
        XCTAssertEqual(s.saved.count, writes, "not at each step")
        try send(.leftMouseUp, edge + 30)
        XCTAssertFalse(s.controller.isDragged())
        XCTAssertEqual(s.saved.count, writes + 1)
        XCTAssertEqual(s.saved.last?["name"] ?? 0, Double((before + 30) / ThemeRuntime.scale), accuracy: 1)
        XCTAssertTrue(s.model.tree.sort == nil, "an edge sorts nothing")
        try send(.leftMouseDown, name.bounds.maxX - 2, clicks: 2)
        try send(.leftMouseUp, name.bounds.maxX - 2, clicks: 2)
        XCTAssertEqual(s.width(.name), s.fit(.name), accuracy: 1)
        XCTAssertTrue(s.model.tree.sort == nil)
    }

    /// #3381: held, it would cover all other columns.
    func testANameAsWideAsTheWindowIsNotHeld() async throws {
        let s = await stage(width: 560), name = try XCTUnwrap((s.table.headerView as? ProcessHeaderView)?.name)
        func left() -> CGFloat? { s.layout(); return s.cell(.name)?.frame.minX }
        let most = s.clip.bounds.width - sz(ProcessTableController.leastBesideName)
        s.column(.name)?.width = most
        s.layout()
        s.clip.scroll(to: NSPoint(x: 100, y: s.clip.bounds.minY))
        s.controller.scroll.reflectScrolledClipView(s.clip)
        XCTAssertFalse(name.isHidden)
        XCTAssertEqual(left(), 100)
        s.column(.name)?.width = most + 1
        XCTAssertEqual(left(), 0, "it moves with the others")
        XCTAssertTrue(name.isHidden)
        s.window.setContentSize(NSSize(width: 600, height: 404))
        XCTAssertEqual(left(), 100, "a wider window has room for it")
        XCTAssertFalse(name.isHidden)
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

    // MARK: beside permanent scroll bars (#3395)

    private static let styles = [NSScroller.Style.overlay, .legacy]
    @MainActor private final class Lower {
        let scroll: NSScrollView, table: NSTableView, window: NSWindow
        private let controller: AnyObject       // the table holds it weakly
        /// Each width the room had.
        private(set) var rooms: [CGFloat] = []
        init(_ controller: AnyObject, _ scroll: NSScrollView, _ table: NSTableView, _ style: NSScroller.Style, _ size: NSSize) {
            (self.controller, self.scroll, self.table) = (controller, scroll, table)
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            scroll.scrollerStyle = style
            NotificationCenter.default.addObserver(self, selector: #selector(changed), name: NSView.frameDidChangeNotification, object: scroll.contentView)
            layout()
        }
        @objc private func changed() { rooms.append(room) }
        func layout() {
            window.contentView?.layoutSubtreeIfNeeded()
            table.tile()        // a table that no window shows takes the height of its new rows later
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func size(_ width: CGFloat, _ height: CGFloat? = nil) {
            rooms = []
            window.setContentSize(NSSize(width: width, height: height ?? scroll.frame.height))
            layout()
        }
        func column(_ id: String) -> NSTableColumn? { table.tableColumns.first { $0.identifier.rawValue == id } }
        var widths: [CGFloat] { table.tableColumns.map(\.width) }
        var sum: CGFloat { widths.reduce(0, +) }
        var room: CGFloat { scroll.contentView.bounds.width }
        var hasBar: Bool { room < scroll.frame.width }
        /// The rows fit, but not beside a bar under them.
        var tight: CGFloat { (table.headerView?.frame.height ?? 0) + CGFloat(table.numberOfRows) * table.rowHeight + 5 }
    }
    private func lines(_ count: Int) -> [PlainListRow] {
        (0..<count).map { PlainListRow(id: "\($0)", cells: [PlainListCell("\($0)", Double($0)), PlainListCell("name \($0)"), PlainListCell("1 KB", 1)], spoken: "\($0)") }
    }
    private func plain(_ style: NSScroller.Style, _ count: Int = 2) -> (list: PlainList, controller: PlainListController, view: Lower) {
        _ = ThemeStore.shared
        let list = PlainList(name: "threads", columns: [PlainListColumn(id: "pid", title: "PID", hint: "", width: 80, isRight: true),
                                                        PlainListColumn(id: "name", title: "Name", hint: "", width: 120, isWide: true),
                                                        PlainListColumn(id: "size", title: "Size", hint: "", width: 80, isRight: true)])
        list.show(lines(count))
        let controller = PlainListController(list)
        return (list, controller, Lower(controller, controller.scroll, controller.table, style, NSSize(width: sz(500), height: 300)))
    }

    func testAColumnOfALowerListStaysWiderThanTheWindow() async throws {
        for style in Self.styles {
            for isHeld in [false, true] {
                let (list, controller, view) = plain(style), what = "\(style.rawValue) \(isHeld)"
                let pid = try XCTUnwrap(view.column("pid")), name = try XCTUnwrap(view.column("name"))
                XCTAssertEqual(view.sum, view.room, accuracy: 1, what)
                if isHeld {
                    controller.isDragged = { true }
                    let before = view.widths
                    view.size(sz(560))
                    XCTAssertEqual(view.widths, before, "\(what): nothing moves under the mouse")
                    view.size(sz(500))
                }
                for width in [sz(300), sz(520), sz(700)] {
                    pid.width = width
                    view.layout()
                    XCTAssertEqual(pid.width, width, what)
                }
                controller.isDragged = { false }
                await eventually("let go") { name.width == sz(120).rounded() }
                XCTAssertEqual(pid.width, sz(700), what)
                XCTAssertEqual(list.layout.widths, ["pid": Double(sz(700) / ThemeRuntime.scale)], what)
                for width in [sz(1_000), sz(1_200), sz(950)] {
                    view.size(width)
                    XCTAssertEqual(pid.width, sz(700), "\(what) \(width)")
                    XCTAssertEqual(view.sum, view.room, accuracy: 1, "\(what) \(width): the name takes and gives the room")
                }
            }
        }
    }

    func testTheBarsOfALowerListMoveNothingThatIsWider() throws {
        for style in Self.styles {
            let (list, controller, view) = plain(style)
            func show(_ count: Int, isWide: Bool = false) {
                list.show(lines(count))
                controller.update()
                view.layout()
                // Beside a bar below, AppKit shows the other one but takes no room for it, also in a bare table.
                if isWide { if count > 50 { XCTAssertEqual(view.scroll.verticalScroller?.isHidden, false) }; return }
                XCTAssertEqual(view.hasBar, style == .legacy && count > 50, "\(style.rawValue) \(count)")
            }
            for count in [100, 2, 100, 2] {
                show(count)
                XCTAssertEqual(view.sum, view.room, accuracy: 1, "\(style.rawValue) \(count): up to the edge")
            }
            try XCTUnwrap(view.column("pid")).width = sz(700)
            view.layout()
            let wide = view.widths
            for count in [100, 2, 100, 2] {
                show(count, isWide: true)
                XCTAssertEqual(view.widths, wide, "\(style.rawValue) \(count)")
            }
        }
    }

    /// A narrower window brings the bar below, which brings the one beside; the name gives way, and both go.
    func testTheNameEndsAtTheEdgeWhenBothBarsHaveGone() async {
        let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        for style in Self.styles {
            let main = await stage()
            let views = [Lower(main.controller, main.controller.scroll, main.table, style, NSSize(width: 900, height: 404)), plain(style, 6).view]
            for (n, view) in views.enumerated() {
                view.size(900, view.tight)
                XCTAssertFalse(view.hasBar, "\(n)")
                var both = false
                for width in [860, 800, 799, 760, 900, 780] as [CGFloat] {
                    view.size(width)
                    XCTAssertFalse(view.hasBar, "\(n) \(width)")
                    XCTAssertEqual(view.sum, width, accuracy: 1, "\(style.rawValue) \(n) \(width)")
                    both = both || view.rooms.contains(width - bar)
                }
                XCTAssertEqual(both, style == .legacy, "\(n): the bars were there in between")
            }
        }
    }

    func testAColumnOfTheStatisticsStaysWiderThanTheWindow() throws {
        _ = ThemeStore.shared
        for style in Self.styles {
            for isHeld in [false, true] {
                var kept: [ProcessStatisticsLayout] = []
                let controller = ProcessStatisticsController(layout: ProcessStatisticsLayout()) { kept.append($0) }, table = controller.table
                let view = Lower(controller, controller.scroll, table, style, NSSize(width: sz(1_000), height: 300)), what = "\(style.rawValue) \(isHeld)"
                let groups = (0..<table.numberOfRows).compactMap { table.item(atRow: $0) }.filter { table.level(forItem: $0) == 0 }
                func fold(_ isFolded: Bool, isWide: Bool = false) {
                    for group in groups { if isFolded { table.collapseItem(group) } else { table.expandItem(group) } }
                    view.layout()
                    if isWide { if !isFolded { XCTAssertEqual(view.scroll.verticalScroller?.isHidden, false, what) }; return }
                    XCTAssertEqual(view.hasBar, style == .legacy && !isFolded, "\(what) \(isFolded)")
                }
                view.size(sz(1_000), view.tight * 2 / 3)
                for isFolded in [true, false] {
                    fold(isFolded)
                    XCTAssertEqual(view.sum, view.room, accuracy: 1, what)
                }
                controller.isDragged = { isHeld }
                if isHeld {
                    let before = view.widths
                    fold(true)
                    XCTAssertEqual(view.widths, before, "\(what): nothing moves under the mouse")
                    fold(false)
                }
                let property = try XCTUnwrap(table.tableColumns.first), others = view.widths.dropFirst()
                for width in [sz(600), sz(1_100)] {
                    property.width = width
                    view.layout()
                    XCTAssertEqual(property.width, width, what)
                    XCTAssertEqual(view.widths.dropFirst(), others, what)
                }
                controller.isDragged = { false }
                XCTAssertEqual(kept.last?.shares, controller.layout.shares, what)
                let wide = view.widths
                for isFolded in [true, false, true, false] {
                    fold(isFolded, isWide: true)
                    XCTAssertEqual(view.widths, wide, "\(what): a bar moves nothing")
                }
                view.size(sz(1_200))
                XCTAssertEqual(property.width, sz(1_320), accuracy: 1, what)
                view.size(sz(1_000))
                XCTAssertEqual(view.widths, wide, "\(what): as before")
            }
        }
    }

    /// #3489: also a little wider: then the shares of the room and the bar are together less than one.
    func testAStatisticsColumnDraggedALittleTooWideComesBackAsItWas() throws {
        _ = ThemeStore.shared
        for style in Self.styles {
            for over in [1, 5] as [CGFloat] {
                var kept: [ProcessStatisticsLayout] = []
                func open(_ layout: ProcessStatisticsLayout) -> Lower {
                    let controller = ProcessStatisticsController(layout: layout) { kept.append($0) }
                    let view = Lower(controller, controller.scroll, controller.table, style, NSSize(width: sz(1_000), height: 300))
                    view.size(sz(1_000), view.tight * 2 / 3)
                    return view
                }
                let view = open(ProcessStatisticsLayout()), property = try XCTUnwrap(view.table.tableColumns.first), what = "\(style.rawValue) \(over)"
                XCTAssertEqual(view.hasBar, style == .legacy, what)
                XCTAssertEqual(view.sum, view.room, accuracy: 0.01, what)
                property.width += over
                view.layout()
                let wide = view.widths
                XCTAssertEqual(kept.last?.wasWide, true, what)
                XCTAssertEqual(open(ProcessStatisticsLayout(stored: kept.last?.kept)).widths, wide, what)
                property.width -= over + 20
                view.layout()
                XCTAssertEqual(kept.last?.wasWide, false, "\(what): and back")
                let last = open(ProcessStatisticsLayout(stored: kept.last?.kept))
                XCTAssertEqual(last.sum, last.room, accuracy: 0.01, "\(what): up to the edge")
            }
        }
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
