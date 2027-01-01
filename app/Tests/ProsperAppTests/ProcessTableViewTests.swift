import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// The processes a row hands to the reader, and the waits between two readings, which end only by `go`.
final class ProcessFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [ProcessRow]?, _held = false
    private var _asked: [ProcessReads] = [], _answer: (@Sendable (ProcessReads) -> [ProcessRow]?)?
    private var _reads = 0, _running = 0, _most = 0, _waits: [Duration] = [], _going = 0, _cancelled = 0

    init(_ rows: [ProcessRow]? = []) { _rows = rows }

    var rows: [ProcessRow]? { get { lock.withLock { _rows } } set { lock.withLock { _rows = newValue } } }
    /// A reading does not end while this is true.
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var reads: Int { lock.withLock { _reads } }
    /// #3087: what each reading was told to take, and who answers it in place of `rows`.
    var asked: [ProcessReads] { lock.withLock { _asked.map { $0.subtracting(.totals).subtracting([.gpu, .network]) } } }
    /// #3507: and the connections.
    var askedNetwork: [Bool] { lock.withLock { _asked.map { $0.contains(.network) } } }
    /// #3116: whether it was told to take the GPU.
    var askedGPU: [Bool] { lock.withLock { _asked.map { $0.contains(.gpu) } } }
    /// #3117: and of the numbers of the whole Mac.
    var askedTotals: [ProcessReads] { lock.withLock { _asked.map { $0.intersection(.totals) } } }
    var answer: (@Sendable (ProcessReads) -> [ProcessRow]?)? { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }
    var running: Int { lock.withLock { _running } }
    var most: Int { lock.withLock { _most } }
    var waits: [Duration] { lock.withLock { _waits } }
    var cancelled: Int { lock.withLock { _cancelled } }
    func go() { lock.withLock { _going += 1 } }

    /// What VoiceOver would have been told.
    @MainActor var said: [String] = []

    /// Without `signals` nothing may be ended, and no real process is asked about.
    /// The clock stands still, so no reading is a slow one unless a row moves it.
    static let still = SuspendingClock.now
    @MainActor func model(signals: ProcessSignals? = nil, interval: ProcessInterval = .usual,
                          keep: @escaping (ProcessInterval) -> Void = { _ in },
                          columns: [ProcessColumn] = ProcessColumn.usual, keepColumns: @escaping ([ProcessColumn]) -> Void = { _ in },
                          sets: [ProcessColumnSet] = [], keepSets: @escaping ([ProcessColumnSet]) -> Void = { _ in },
                          // #3091: a row about something else has no colours, so no ended row stays.
                          coloursOff: Set<ProcessRowKind> = Set(ProcessRowKind.allCases),
                          keepColours: @escaping (Set<ProcessRowKind>) -> Void = { _ in },
                          highlighting: @escaping ProcessInspectorModel.Pause = { _ in try await Task.sleep(for: .seconds(3_600)) },
                          notes: ProcessNoteStore? = nil,
                          readArguments: @escaping @Sendable (ProcessIdentity) -> ProcessDetailAnswer<ProcessArguments> = { _ in .not(.refused) },
                          facts: (any ProcessFactReader)? = nil, coalitions: (any CoalitionReader)? = nil, totals: ProcessTotalsBook? = nil, gpu: ProcessGPUBook? = nil, flows: ProcessFlowDesk? = nil,
                          helper: ProcessHelperSource = .none, makers: ProcessMakerStore? = nil,
                          now: @escaping () -> SuspendingClock.Instant = { ProcessFeed.still },
                          ending: @escaping ProcessInspectorModel.Pause = { _ in try await Task.sleep(for: .seconds(3_600)) }) -> ProcessInspectorModel {
        let none = ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in XCTFail("a signal"); return "a test" }, start: { _ in nil },
                                  suspendRefusal: { _ in nil }, setSuspended: { _, _, _ in XCTFail("a signal"); return "a test" },
                                  isSuspended: { _ in nil }, list: { nil })
        let model = ProcessInspectorModel(source: { await self.read($0) }, facts: facts, coalitions: coalitions, totals: totals, gpu: gpu, flows: flows, helper: helper, makers: makers, signals: signals ?? none,
                                          interval: interval, keep: keep,
                                          columns: columns, keepColumns: keepColumns, sets: sets, keepSets: keepSets,
                                          notes: notes, readArguments: readArguments, coloursOff: coloursOff, keepColours: keepColours, now: now,
                                          pause: { try await self.wait($0) },
                                          resting: { _ in try await Task.sleep(for: .milliseconds(20)) }, ending: ending,
                                          highlighting: highlighting)
        model.announce = { [weak self] in self?.said.append($0) }
        return model
    }

    private func read(_ reads: ProcessReads) async -> [ProcessRow]? {
        lock.withLock { _asked.append(reads); _reads += 1; _running += 1; _most = max(_most, _running) }
        while held { await Task.detached { try? await Task.sleep(for: .milliseconds(2)) }.value }   // also when cancelled
        let rows = answer.map { $0(reads) } ?? self.rows
        return lock.withLock { _running -= 1; return rows }
    }

    private func wait(_ time: Duration) async throws {
        lock.withLock { _waits.append(time) }
        do {
            while !lock.withLock({ if _going > 0 { _going -= 1; return true } else { return false } }) {
                try await Task.sleep(for: .milliseconds(2))
            }
        } catch {
            lock.withLock { _cancelled += 1 }
            throw error
        }
    }
}

@MainActor
func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ holds: () -> Bool) async {
    let end = ContinuousClock.now + .seconds(30)        // a busy Mac; a row that holds never waits so long
    while ContinuousClock.now < end {
        if holds() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("never: \(what)", file: file, line: line)
}

/// #3022: when the Process Inspector reads. Every reading is a fake; the waits end by hand.
@MainActor
final class ProcessInspectorModelTests: XCTestCase {
    func testItReadsEveryTwoSecondsAndEveryFiveWhileCovered() async {
        let feed = ProcessFeed([fakeProcess(1)]), model = feed.model()
        defer { model.stop() }
        model.start()
        model.start()
        await eventually("first wait") { feed.waits.count == 1 }
        XCTAssertEqual(feed.reads, 1, "a second start changes nothing")
        XCTAssertEqual(model.rows.map(\.id.pid), [1])
        model.isCovered = true
        feed.go()
        await eventually("second wait") { feed.waits.count == 2 }
        XCTAssertEqual(feed.waits, [.seconds(2), .seconds(5)])
        model.isCovered = false
        await eventually("seen again: read at once") { feed.waits.count == 3 }
        XCTAssertEqual(feed.waits.last, .seconds(2))
        XCTAssertEqual(feed.reads, 3)
        XCTAssertEqual(feed.cancelled, 1, "the long wait ended")
    }

    func testOneReadingAtATime() async {
        let feed = ProcessFeed([fakeProcess(1)]), model = feed.model()
        defer { model.stop() }
        feed.held = true
        model.start()
        await eventually("reading") { feed.running == 1 }
        model.isCovered = true
        model.isCovered = false             // seen again during a reading: no second one
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(feed.reads, 1)
        XCTAssertEqual(feed.waits.count, 0, "the wait begins after a slow reading")
        feed.held = false
        await eventually("wait") { feed.waits.count == 1 }
        XCTAssertEqual(feed.most, 1)
    }

    func testAFailedReadingKeepsTheRowsAndIsTriedAgain() async {
        let feed = ProcessFeed([fakeProcess(1), fakeProcess(2)]), model = feed.model()
        defer { model.stop() }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        feed.rows = nil
        feed.go()
        await eventually("failed") { feed.waits.count == 2 }
        XCTAssertEqual(model.rows.map(\.id.pid), [1, 2])
        feed.rows = [fakeProcess(2)]
        feed.go()
        await eventually("again") { feed.waits.count == 3 }
        XCTAssertEqual(model.rows.map(\.id.pid), [2])
    }

    func testAClickDuringAReadingIsKept() async {
        let feed = ProcessFeed([fakeProcess(1), fakeProcess(2)]), model = feed.model()
        defer { model.stop() }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        feed.held = true
        feed.go()
        await eventually("reading") { feed.running == 1 }
        model.click(.pid)
        XCTAssertEqual(model.rows.map(\.id.pid), [2, 1], "at once, with the rows it has")
        feed.rows = [fakeProcess(1), fakeProcess(2), fakeProcess(3)]
        feed.held = false
        await eventually("second") { feed.waits.count == 2 }
        XCTAssertEqual(model.rows.map(\.id.pid), [3, 2, 1])
    }

    func testAStoppedModelDropsItsReadingAndItsRows() async {
        let feed = ProcessFeed([fakeProcess(1)]), model = feed.model()
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        feed.held = true
        feed.go()
        await eventually("reading") { feed.running == 1 }
        model.stop()
        XCTAssertEqual(model.rows.count, 0)
        feed.held = false
        await eventually("read to its end") { feed.running == 0 }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(model.rows.count, 0, "a late reading is not shown")
        XCTAssertEqual(feed.waits.count, 1, "and no wait follows it")
        model.isCovered = true
        model.isCovered = false
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(feed.reads, 2, "nor does being seen start it again")
    }

    func testTheLastReferenceDroppedEndsTheTask() async {
        let waiting = ProcessFeed([fakeProcess(1)])
        var model: ProcessInspectorModel? = waiting.model()
        weak var gone = model
        model?.start()
        await eventually("wait") { waiting.waits.count == 1 }
        model = nil
        XCTAssertTrue(gone == nil, "the wait does not hold it")
        await eventually("the wait ends") { waiting.cancelled == 1 }

        let reading = ProcessFeed([fakeProcess(1)])
        reading.held = true
        model = reading.model()
        gone = model
        model?.start()
        await eventually("reading") { reading.running == 1 }
        model = nil
        XCTAssertTrue(gone == nil, "a reading does not hold it")
        reading.held = false
        await eventually("read to its end") { reading.running == 0 }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(reading.waits.count, 0)
    }
}

/// #3022: the table itself, in a window that is never ordered in, over a fake reader.
@MainActor
final class ProcessTableViewTests: XCTestCase {
    @MainActor private final class Stage {
        let feed: ProcessFeed, model: ProcessInspectorModel, controller: ProcessTableController, window: NSWindow
        var table: ProcessNSTableView { controller.table }

        init(_ rows: [ProcessRow]) async {
            feed = ProcessFeed(rows)
            model = feed.model(columns: ProcessColumn.texts)
            controller = ProcessTableController(model: model)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 904), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = controller.scroll
            model.start()
            await settle(1)
        }

        func settle(_ waits: Int) async {
            await eventually("reading \(waits)") { feed.waits.count == waits }
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func next(_ rows: [ProcessRow]) async {
            let waits = feed.waits.count
            feed.rows = rows
            feed.go()
            await settle(waits + 1)
        }
        func pids() -> [Int32] { controller.shown.map(\.id.pid) }
        func select(_ pids: [Int32]) {
            table.selectRowIndexes(IndexSet(controller.shown.indices.filter { pids.contains(controller.shown[$0].id.pid) }), byExtendingSelection: false)
        }
        func selected() -> [Int32] { table.selectedRowIndexes.compactMap { controller.shown.indices.contains($0) ? controller.shown[$0].id.pid : nil } }
        func cell(_ pid: Int32, _ column: ProcessColumn) -> ProcessCell? {
            let n = table.column(withIdentifier: .init(column.rawValue))
            guard n >= 0, let row = controller.shown.firstIndex(where: { $0.id.pid == pid }) else { return nil }
            return table.view(atColumn: n, row: row, makeIfNecessary: false) as? ProcessCell
        }
        func click(_ column: ProcessColumn) {
            guard let c = table.tableColumn(withIdentifier: .init(column.rawValue)) else { return XCTFail("no column") }
            controller.tableView(table, didClick: c)
        }
        func press(_ key: NSEvent.SpecialKey) {
            let text = String(Character(key.unicodeScalar))
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0,
                                               windowNumber: window.windowNumber, context: nil, characters: text,
                                               charactersIgnoringModifiers: text, isARepeat: false,
                                               keyCode: key == .rightArrow ? 124 : 123) else { return XCTFail("no event") }
            table.keyDown(with: event)
        }
        /// The process at the top edge and how far it is scrolled out.
        func top() -> (pid: Int32, offset: CGFloat)? {
            let clip = controller.scroll.contentView, y = clip.bounds.minY + clip.contentInsets.top
            let row = table.row(at: NSPoint(x: 1, y: y))
            guard controller.shown.indices.contains(row) else { return nil }
            return (controller.shown[row].id.pid, table.rect(ofRow: row).minY - y)
        }
        func scroll(toRow row: Int, plus: CGFloat) {
            let clip = controller.scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: row).minY - clip.contentInsets.top + plus))
            controller.scroll.reflectScrolledClipView(clip)
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func stage(_ rows: [ProcessRow]) async -> Stage {
        let s = await Stage(rows)
        addTeardownBlock { @MainActor in s.model.stop(); s.window.contentView = nil }
        return s
    }

    private func many(_ pids: ClosedRange<Int32> = 1...300, cpu: (Int32) -> Double = { _ in 0 }) -> [ProcessRow] {
        pids.map { fakeProcess($0, cpu: cpu($0)) }
    }

    // MARK: cells

    func testOnlyTheCellsWithAnotherTextAreTouched() async {
        let s = await stage(many())
        XCTAssertEqual(s.table.numberOfRows, 300)
        XCTAssertTrue(s.cell(3, .cpu) != nil, "row 3 is on screen")
        XCTAssertEqual(s.controller.changedCells, 0, "the first fill makes cells, it changes none")
        await s.next(many())
        XCTAssertEqual(s.controller.changedCells, 0, "the same reading again")
        await s.next(many(cpu: { $0 == 3 ? 0.5 : 0 }))
        XCTAssertEqual(s.controller.changedCells, 1)
        XCTAssertEqual(s.cell(3, .cpu)?.label.stringValue, "50%")
        await s.next(many(cpu: { $0 == 3 ? 0.5 : $0 == 299 ? 0.9 : 0 }))
        XCTAssertEqual(s.controller.changedCells, 1, "a row that is not on screen costs nothing")
        await s.next(many(2...300, cpu: { $0 == 3 ? 0.5 : 0 }))
        XCTAssertEqual(s.controller.changedCells, 1, "a row removed above: the others move, their cells stay")
        XCTAssertEqual(s.cell(3, .name)?.label.stringValue, "p3")
    }

    func testTheWholeTableIsLoadedOnceOnly() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/ProcessWindow/ProcessTableView.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "reloadData(").count, 2, "95 to 130 ms each (#2996)")
        XCTAssertTrue(text.contains("guard !old.isEmpty else {\n            shown = new\n            table.reloadData()"), "for the first fill")
    }

    func testANumberMacOSDoesNotGiveIsADimDashWithAReason() async {
        let early = ProcessRow(id: ProcessIdentity(pid: 3, startSeconds: 10, startMicroseconds: 0), parentPID: 0, userID: 77, user: nil,
                               state: .running, nice: 0, name: "new", path: nil,
                               numbers: ProcessNumbers(cpuSeconds: 1, memory: 3 << 20, diskRead: 0, diskWritten: 0), rates: nil)
        let s = await stage([fakeProcess(1, cpu: nil), fakeProcess(2, cpu: 1.5, memory: 5 << 20, disk: 2_000_000), early])
        for column in [ProcessColumn.cpu, .memory, .disk] {
            let cell = s.cell(1, column)
            XCTAssertEqual(cell?.label.stringValue, "\u{2013}", "\(column)")
            XCTAssertEqual(cell?.label.toolTip, ProcessCellContent.ownUser == 501 ? ProcessColumnSpec.refused : ProcessColumnSpec.refusedOther, "\(column)")
            XCTAssertEqual(cell?.label.textColor, NSColor(Neon.textSecondary), "\(column)")
            XCTAssertEqual(cell?.label.alignment, .right, "\(column)")
        }
        XCTAssertEqual(ProcessColumn.texts.map { s.cell(2, $0)?.label.stringValue }, ["p2", "2", "150%", "5 MB", "2.0 MB/s", "example"])
        XCTAssertEqual(s.cell(2, .cpu)?.label.textColor, NSColor(Neon.textPrimary))
        XCTAssertTrue(s.cell(2, .cpu)?.label.toolTip == nil)
        XCTAssertEqual(s.cell(3, .cpu)?.label.toolTip, "Known after the next reading.")
        XCTAssertEqual(s.cell(3, .memory)?.label.stringValue, "3 MB")
        XCTAssertEqual(s.cell(3, .user)?.label.stringValue, "77", "a user without a name")
        await s.next([fakeProcess(1, cpu: 0.1), fakeProcess(2, cpu: nil), early])
        XCTAssertTrue(s.cell(1, .cpu)?.label.toolTip == nil, "the reason goes with the dash")
        XCTAssertEqual(s.cell(1, .cpu)?.label.textColor, NSColor(Neon.textPrimary))
        XCTAssertEqual(s.cell(2, .cpu)?.label.textColor, NSColor(Neon.textSecondary))
    }

    // MARK: selection and scroll

    func testTheSelectionStaysOnItsProcesses() async {
        let s = await stage(many(10...300))
        s.select([12, 14, 16])
        await s.next(many(5...300).filter { $0.id.pid != 11 && $0.id.pid != 14 })
        XCTAssertEqual(s.selected(), [12, 16], "rows came and went above; the ended one left the selection")
        await s.next([fakeProcess(12, start: 99)] + many(13...300))
        XCTAssertEqual(s.selected(), [16], "the same pid with another start time is another process")
        s.click(.pid)
        XCTAssertEqual(s.pids().first, 300)
        XCTAssertEqual(s.selected(), [16], "sorted: the row moved")
        await s.next([])
        XCTAssertEqual(s.selected(), [])
        XCTAssertEqual(s.table.numberOfRows, 0)
    }

    func testTheScrollPlaceStaysOnItsProcess() async throws {
        let s = await stage(many(10...300))
        s.scroll(toRow: 100, plus: 5)
        let before = try XCTUnwrap(s.top())
        XCTAssertEqual(before.pid, 110)
        XCTAssertEqual(before.offset, -5, accuracy: 0.5)
        await s.next(many(1...300).filter { $0.id.pid != 50 })
        XCTAssertEqual(s.top()?.pid, 110, "eight more rows above")
        XCTAssertEqual(s.top()?.offset ?? 0, -5, accuracy: 0.5)
        XCTAssertEqual(s.cell(112, .name)?.label.stringValue, "p112")
        await s.next(many(1...300).filter { $0.id.pid != 110 })
        let next = try XCTUnwrap(s.pids().firstIndex(of: 111)), clip = s.controller.scroll.contentView
        XCTAssertEqual(s.table.rect(ofRow: next).minY - clip.bounds.minY - clip.contentInsets.top, s.table.rowHeight - 5, accuracy: 0.5,
                       "the row at the edge ended: the next one stays where it was")
    }

    func testAtTheTopTheListStaysAtItsTop() async {
        let s = await stage(many(10...300))
        await s.next(many(1...300))
        XCTAssertEqual(s.top()?.pid, 1)
    }

    // MARK: header, keys, branches

    func testAHeaderClickSortsTurnsAndReturnsToTheTree() async {
        let s = await stage([fakeProcess(1, cpu: 0.1), fakeProcess(2, parent: 1, cpu: 0.9), fakeProcess(3, cpu: nil)])
        func header() -> (String, String?) {
            let cell = s.table.tableColumn(withIdentifier: .init("cpu"))?.headerCell
            return (cell?.stringValue ?? "", cell?.accessibilityLabel())
        }
        XCTAssertTrue(header() == ("CPU per Core", "CPU per Core, all programs together not known, not sorted"))
        s.click(.cpu)
        XCTAssertEqual(s.pids(), [2, 1, 3])
        XCTAssertTrue(header() == ("CPU per Core \u{2193}", "CPU per Core, all programs together not known, sorted descending"), "\(header())")
        XCTAssertEqual(s.cell(2, .name)?.triangle?.isHidden, true)
        s.click(.cpu)
        XCTAssertEqual(s.pids(), [1, 2, 3])
        XCTAssertTrue(header() == ("CPU per Core \u{2191}", "CPU per Core, all programs together not known, sorted ascending"), "\(header())")
        s.click(.cpu)
        XCTAssertEqual(s.controller.shown.map(\.depth), [0, 1, 0])
        XCTAssertTrue(header() == ("CPU per Core", "CPU per Core, all programs together not known, not sorted"))
    }

    func testRightAndLeftOpenCloseAndGoToTheParent() async {
        let s = await stage([fakeProcess(1), fakeProcess(2, parent: 1), fakeProcess(3, parent: 2), fakeProcess(4)])
        s.select([3])
        s.press(.leftArrow)
        XCTAssertEqual(s.selected(), [2], "nothing to close: the parent")
        s.press(.leftArrow)
        XCTAssertEqual(s.pids(), [1, 2, 4], "closed")
        XCTAssertEqual(s.selected(), [2])
        s.press(.leftArrow)
        XCTAssertEqual(s.selected(), [1])
        s.select([2])
        s.press(.rightArrow)
        XCTAssertEqual(s.pids(), [1, 2, 3, 4], "open again")
        s.select([3])
        s.press(.rightArrow)
        XCTAssertEqual(s.selected(), [3], "no branch")
        s.select([1])
        s.press(.leftArrow)
        XCTAssertEqual(s.pids(), [1, 4])
        await s.next([fakeProcess(1), fakeProcess(2, parent: 1), fakeProcess(4)])
        XCTAssertEqual(s.pids(), [1, 4], "a refresh leaves it closed")
    }

    func testTheTriangleClosesItsBranchAndHasAName() async {
        let s = await stage([fakeProcess(1, name: "launcher"), fakeProcess(2, parent: 1), fakeProcess(4)])
        let button = s.cell(1, .name)?.triangle
        XCTAssertEqual(button?.isHidden, false)
        XCTAssertEqual(button?.accessibilityLabel(), "Close the branch of launcher")
        XCTAssertEqual(s.cell(4, .name)?.triangle?.isHidden, true)
        _ = button.map { $0.sendAction($0.action, to: $0.target) }
        XCTAssertEqual(s.pids(), [1, 4])
        XCTAssertEqual(s.cell(1, .name)?.triangle?.accessibilityLabel(), "Open the branch of launcher")
    }

    func testARowSaysNamePIDAndCPUAndIsFoundByItsName() async {
        let s = await stage([fakeProcess(1, name: "Наблюдател", cpu: 0.25), fakeProcess(2, cpu: nil)])
        XCTAssertEqual(s.table.rowView(atRow: 0, makeIfNecessary: false)?.accessibilityLabel(), "Наблюдател, PID 1, CPU \(ofMac(0.25))")
        XCTAssertEqual(s.table.rowView(atRow: 1, makeIfNecessary: false)?.accessibilityLabel(), "p2, PID 2, CPU not known")
        await s.next([fakeProcess(1, name: "Наблюдател", cpu: 0.5), fakeProcess(2, cpu: nil)])
        XCTAssertEqual(s.table.rowView(atRow: 0, makeIfNecessary: false)?.accessibilityLabel(), "Наблюдател, PID 1, CPU \(ofMac(0.5))")
        XCTAssertTrue(s.table.allowsTypeSelect)
        let found = s.table.tableColumns.map { s.controller.tableView(s.table, typeSelectStringFor: $0, row: 0) }
        XCTAssertEqual(found.compactMap { $0 }, ["Наблюдател"], "by name only")
    }

    // MARK: a search (#3023)

    private func search(_ s: Stage, _ text: String, fits pids: [Int32]) async {
        s.model.type(text)
        await eventually("\(text) finds \(pids)") { s.pids() == pids }
        s.window.contentView?.layoutSubtreeIfNeeded()
    }

    func testAParentIsDimAndSaysThatItDoesNotFit() async {
        let s = await stage([fakeProcess(1, name: "launcher"), fakeProcess(2, parent: 1, name: "worker"), fakeProcess(3)])
        await search(s, "worker", fits: [1, 2])
        for column in ProcessColumn.texts {
            XCTAssertEqual(s.cell(1, column)?.label.textColor, NSColor(Neon.textSecondary), "\(column)")
            XCTAssertEqual(s.cell(2, column)?.label.textColor, NSColor(Neon.textPrimary), "\(column)")
        }
        XCTAssertEqual(s.table.rowView(atRow: 0, makeIfNecessary: false)?.accessibilityLabel(), "launcher, PID 1, CPU 0.00%, does not fit the search")
        XCTAssertEqual(s.table.rowView(atRow: 1, makeIfNecessary: false)?.accessibilityLabel(), "worker, PID 2, CPU 0.00%")
        await search(s, "", fits: [1, 2, 3])
        XCTAssertEqual(s.cell(1, .name)?.label.textColor, NSColor(Neon.textPrimary))
    }

    func testTheSelectionComesBackAfterTheSearch() async {
        let s = await stage(many(10...300))
        s.select([12, 14, 16])
        await search(s, "p16", fits: [16, 160, 161, 162, 163, 164, 165, 166, 167, 168, 169])
        XCTAssertEqual(s.selected(), [16], "a hidden row is not selected: nothing can act on it")
        await s.next(many(10...300).filter { $0.id.pid != 14 })
        XCTAssertEqual(s.selected(), [16])
        await search(s, "nothing", fits: [])
        XCTAssertEqual(s.selected(), [])
        s.model.type("")
        XCTAssertEqual(s.selected(), [12, 16], "14 ended meanwhile")
    }

    func testAChoiceDuringTheSearchStays() async {
        let s = await stage(many(10...300))
        s.select([12])
        await search(s, "p30", fits: [30, 300])
        s.select([300])
        s.model.type("")
        XCTAssertEqual(s.selected(), [300], "the one before the search is given up")
        XCTAssertEqual(s.pids().count, 291)
    }

    func testARefreshDuringASearchKeepsTextSelectionAndPlace() async {
        let s = await stage(many(1...300))
        s.model.type("p")
        await eventually("searched") { s.model.isSearching }
        s.scroll(toRow: 100, plus: 5)
        s.select([110])
        XCTAssertEqual(s.top()?.pid, 101)
        await s.next(many(1...300).filter { $0.id.pid != 50 } + [fakeProcess(400, name: "other", user: "guest")])
        XCTAssertEqual(s.top()?.pid, 101)
        XCTAssertEqual(s.top()?.offset ?? 0, -5, accuracy: 0.5)
        XCTAssertEqual(s.selected(), [110])
        XCTAssertEqual(s.model.search.text, "p")
        XCTAssertEqual(s.model.status.count, "299 of 300 shown")
    }

    func testFromTheFieldIntoTheTable() async {
        let s = await stage([fakeProcess(1, name: "launcher"), fakeProcess(2, parent: 1, name: "worker"), fakeProcess(3)])
        s.window.makeFirstResponder(nil)
        s.model.focusTable?(false)
        XCTAssertTrue(s.window.firstResponder === s.table)
        XCTAssertEqual(s.selected(), [], "Escape selects nothing")
        await search(s, "worker", fits: [1, 2])
        s.window.makeFirstResponder(nil)
        s.model.focusTable?(true)
        XCTAssertTrue(s.window.firstResponder === s.table)
        XCTAssertEqual(s.selected(), [2], "down arrow: the first row that fits, not its parent")
        s.select([1])
        s.model.focusTable?(true)
        XCTAssertEqual(s.selected(), [1], "a selection stays")
    }

    // MARK: look

    func testANewLookIsAppliedInPlace() async {
        let scale = ThemeRuntime.scale, contrast = ThemeRuntime.increaseContrast
        defer { ThemeRuntime.scale = scale; ThemeRuntime.increaseContrast = contrast }
        let s = await stage(many())
        s.select([4])
        let height = s.table.rowHeight, cell = s.cell(4, .cpu)
        ThemeRuntime.scale = scale * 1.5
        ThemeRuntime.increaseContrast = true
        s.controller.look(at: 7)
        XCTAssertEqual(s.table.rowHeight, height * 1.5, accuracy: 0.01)
        XCTAssertEqual(s.selected(), [4])
        XCTAssertTrue(s.cell(4, .cpu) === cell, "no cell is made anew")
        XCTAssertEqual(cell?.label.font?.pointSize ?? 0, 12 * scale * 1.5, accuracy: 0.01)
        // The pairs ThemeContrastTests and IncreaseContrastCustomThemeTests hold for every theme.
        let look = ProcessTableLook(generation: 8)
        XCTAssertEqual(look.background, NSColor(Neon.card))
        XCTAssertEqual(look.raised, NSColor(Neon.cardHi))
        XCTAssertEqual(look.text, NSColor(ThemeRuntime.contrastLines.text))
        XCTAssertEqual(look.dim, NSColor(ThemeRuntime.contrastLines.text))
        XCTAssertEqual(look.mark, NSColor(ThemeRuntime.contrastLines.stroke))
    }

    // MARK: cost

    /// Printed, not asserted: a debug build on a shared machine.
    func testOneRefreshOfThirteenHundredRowsPrintsItsMainThreadTime() async throws {
        func rows(_ round: Int) -> [ProcessRow] {
            (1...1_300).map { n in
                let v = n % 2 == 0 ? (n * 7 + round * 131) % 2_600 : n   // half of them change
                return fakeProcess(Int32(n), parent: Int32(n / 8), path: "/Applications/A\(n).app/Contents/MacOS/a", cpu: Double(v) / 100,
                                   memory: UInt64(v) << 20, disk: Double(v) * 1_000)
            }
        }
        for sort in [ProcessColumn?.none, .cpu] {
            let s = await stage(rows(0))
            if let sort { s.click(sort) }
            let refresh = try XCTUnwrap(s.model.onChange), view = try XCTUnwrap(s.window.contentView)
            let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            var update: [Double] = [], draw: [Double] = []
            func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
            s.model.onChange = {
                let a = now()
                refresh()
                view.layoutSubtreeIfNeeded()
                CATransaction.flush()
                let b = now()
                view.cacheDisplay(in: view.bounds, to: picture)
                update.append(b - a)
                draw.append(now() - b)
            }
            let before = s.controller.changedCells
            for round in 1...50 { await s.next(rows(round)) }
            XCTAssertEqual(update.count, 50)
            guard update.count == 50 else { return }
            update.sort(); draw.sort()
            print("REFRESH 1300 rows, \(sort?.rawValue ?? "tree"), \(s.table.rows(in: s.table.visibleRect).length) visible:",
                  "update median \(update[25]) worst \(update[49]) ms; full draw median \(draw[25]) worst \(draw[49]) ms;",
                  "cells changed per refresh \((s.controller.changedCells - before) / 50)")
        }
    }
}
