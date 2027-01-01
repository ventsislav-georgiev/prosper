import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3117: a made-up Mac: its counters, its clock, and how often each reader was made and asked.
final class FakeTotals: @unchecked Sendable {
    private final class Disks: DiskSource {
        let mac: FakeTotals
        init(_ mac: FakeTotals) { self.mac = mac }
        let volumes = [DiskVolume(name: "Test", mountPath: "/", bsdName: "disk0s1", fileSystem: "apfs", total: 1_000, free: 500,
                                  isInternal: true, isRemovable: false)]
        var isCounting: Bool { mac.isCounting }
        func refresh() {}
        func counters() -> (read: UInt64, write: UInt64) { (mac.diskRead, mac.diskWritten) }
    }
    private struct Failure: Error {}

    private let lock = NSLock()
    private var _time = 100.0, _load = 0.5, _used: UInt64 = 8 << 30, _read: UInt64 = 1_000_000_000, _written: UInt64 = 1_000_000_000
    private var _fails = false, _isCounting = true, _asked = [0, 0, 0], _made = 0
    private func locked<T>(_ value: () -> T) -> T { lock.withLock { value() } }

    var time: Double { get { locked { _time } } set { lock.withLock { _time = newValue } } }
    var load: Double { get { locked { _load } } set { lock.withLock { _load = newValue } } }
    var used: UInt64 { get { locked { _used } } set { lock.withLock { _used = newValue } } }
    var diskRead: UInt64 { get { locked { _read } } set { lock.withLock { _read = newValue } } }
    var diskWritten: UInt64 { get { locked { _written } } set { lock.withLock { _written = newValue } } }
    var fails: Bool { get { locked { _fails } } set { lock.withLock { _fails = newValue } } }
    var isCounting: Bool { get { locked { _isCounting } } set { lock.withLock { _isCounting = newValue } } }
    /// CPU, memory, disk.
    var asked: [Int] { locked { _asked } }
    /// The disk reader waits here when there is one.
    var gate: DispatchSemaphore? { get { locked { _gate } } set { lock.withLock { _gate = newValue } } }
    private var _gate: DispatchSemaphore?, _threadsAsked = 0
    /// #3124
    var threadsAsked: Int { locked { _threadsAsked } }
    /// #3238
    var filesAsked: Int { locked { _filesAsked } }
    private var _filesAsked = 0

    private func ask(_ place: Int) throws {
        let fails = lock.withLock { _asked[place] += 1; return _fails }
        if fails { throw Failure() }
    }

    func book(limit: Double = 30) -> ProcessTotalsBook {
        ProcessTotalsBook(ProcessTotalSources(cpu: {
            var isFirst = true                      // as CPUReader does
            return {
                try self.ask(0)
                defer { isFirst = false }
                let load = isFirst ? 0 : self.load
                return CPUSample(total: load, performance: 0, efficiency: 0, system: 0, user: 0, idle: 1 - load, perCore: [], isLoadKnown: !isFirst)
            }
        }, threads: { self.lock.withLock { self._threadsAsked += 1 }; return 4_872 }, files: { self.lock.withLock { self._filesAsked += 1 }; return 9_587 }, memory: {
            return {
                try self.ask(1)
                return MemorySample(total: 16 << 30, used: self.used, app: 0, wired: 0, compressed: 0, free: (16 << 30) - self.used, pressure: 0, swapUsed: 0)
            }
        }, disk: {
            var reader = DiskReader(now: { self.time }, source: Disks(self))
            return {
                try self.ask(2)
                self.gate?.wait()
                return try reader.read()
            }
        }), limit: limit, now: { self.time })
    }

    /// Two seconds on, with 2 MB/s read and 1 MB/s written.
    func pass(_ seconds: Double = 2) {
        time += seconds
        diskRead += UInt64(max(seconds, 0) * 2_000_000)
        diskWritten += UInt64(max(seconds, 0) * 1_000_000)
    }
}

final class ProcessTotalsTests: XCTestCase {
    func testTheFirstReadingHasNoRateAndTheNextHasOne() async {
        let mac = FakeTotals(), book = mac.book()
        let first = await book.read(.totals)
        XCTAssertEqual(first, ProcessTotals(memory: Double(8 << 30), memoryFree: Double(8 << 30), memorySize: Double(16 << 30)), "a rate needs two readings: a dash, not 0")
        mac.pass()
        let second = await book.read(.totals)
        XCTAssertEqual(second, ProcessTotals(cpu: 0.5, memory: Double(8 << 30), memoryFree: Double(8 << 30), memorySize: Double(16 << 30), diskRead: 2_000_000, diskWritten: 1_000_000))
        mac.load = 0
        mac.time += 2
        let quiet = await book.read(.totals)
        XCTAssertEqual(quiet, ProcessTotals(cpu: 0, memory: Double(8 << 30), memoryFree: Double(8 << 30), memorySize: Double(16 << 30), diskRead: 0, diskWritten: 0), "a quiet Mac is a real 0")
    }

    func testEachTotalIsInTheUnitOfItsColumn() {
        let all = ProcessTotals(cpu: 0.5, memory: Double(8 << 30), memoryFree: Double(8 << 30), memorySize: Double(16 << 30), diskRead: 2_000_000, diskWritten: 1_000_000)
        func texts(_ totals: ProcessTotals) -> [ProcessColumn: String] {
            Dictionary(uniqueKeysWithValues: ProcessColumn.allCases.compactMap { c in c.spec.total.map { (c, $0(totals) ?? "none") } })
        }
        XCTAssertEqual(texts(all), [.cpu: StatsFormat.percent(0.5 * ProcessFormat.cores), .cpuOfMac: "50.00%", .gpu: "none", .memory: "8.0 GB",
                                    .disk: "3.0 MB/s", .diskRead: "2.0 MB/s", .diskWrite: "1.0 MB/s"])
        XCTAssertEqual(texts(ProcessTotals(diskRead: 5)), [.cpu: "none", .cpuOfMac: "none", .gpu: "none", .memory: "none", .disk: "none", .diskRead: "5 B/s", .diskWrite: "none"])
        XCTAssertEqual(Set(texts(ProcessTotals(cpu: .nan, memory: .infinity, diskRead: .nan, diskWritten: .nan)).values), ["none"])
    }

    func testOnlyWhatIsAskedForIsReadAndWhatWasHiddenStartsAnew() async {
        let mac = FakeTotals(), book = mac.book()
        _ = await book.read(.memoryTotal)
        XCTAssertEqual(mac.asked, [0, 1, 0])
        _ = await book.read(.coalitions)
        XCTAssertEqual(mac.asked, [0, 1, 0])
        _ = await book.read([.cpuTotal, .diskTotal])
        mac.pass()
        let shown = await book.read([.cpuTotal, .diskTotal])
        XCTAssertEqual(shown, ProcessTotals(cpu: 0.5, diskRead: 2_000_000, diskWritten: 1_000_000))
        mac.pass()
        _ = await book.read([])
        mac.pass()
        let again = await book.read([.cpuTotal, .diskTotal])
        XCTAssertEqual(again, ProcessTotals(), "no rate over the time in which it was hidden")
        XCTAssertEqual(mac.asked, [3, 1, 3])
        mac.pass()
        let next = await book.read([.cpuTotal, .diskTotal])
        XCTAssertEqual(next.cpu, 0.5)
    }

    func testAJumpOfTheClockOrOfACounterIsADash() async {
        for (what, jump) in [("back", -50.0), ("far on", 16)] {
            let mac = FakeTotals(), book = mac.book()
            _ = await book.read(.totals)
            mac.pass(jump)
            let jumped = await book.read(.totals)
            XCTAssertEqual(jumped, ProcessTotals(memory: Double(8 << 30), memoryFree: Double(8 << 30), memorySize: Double(16 << 30)), what)
            mac.pass()
            let after = await book.read(.totals)
            XCTAssertEqual(after.cpu, 0.5, what)
            XCTAssertEqual(after.diskRead, 2_000_000, what)
        }
        let mac = FakeTotals(), book = mac.book()
        _ = await book.read(.totals)
        mac.pass()
        mac.diskRead = 5
        let back = await book.read(.totals)
        XCTAssertTrue(back.diskRead == nil && back.diskWritten == 1_000_000, "only the one that went back: \(back)")
        XCTAssertTrue(ProcessColumn.disk.spec.total?(back) == nil, "half a sum is none")
        mac.pass()
        mac.isCounting = false
        let none = await book.read(.totals)
        XCTAssertTrue(none.diskRead == nil && none.diskWritten == nil, "no disk with counters was found")
    }

    func testTheCPUCountersMayFillUpButNotGoBack() {
        let a: CPUReader.Ticks = (100, 100, 100, 100)
        XCTAssertTrue(CPUReader.isLoadKnown(from: [a, a], to: [a, (101, 100, 100, 100)]))
        XCTAssertFalse(CPUReader.isLoadKnown(from: [a], to: [a]), "no time has passed")
        XCTAssertFalse(CPUReader.isLoadKnown(from: [a], to: [a, a]))
        XCTAssertFalse(CPUReader.isLoadKnown(from: [a, a], to: [(200, 200, 200, 200), (200, 200, 99, 200)]))
        XCTAssertTrue(CPUReader.isLoadKnown(from: [(.max, 0, 0, 0)], to: [(4, 0, 0, 0)]), "full, it starts again at 0")
    }

    func testTwoReadingsCloseToEachOtherAreNotCompared() async {
        let mac = FakeTotals(), book = mac.book()
        _ = await book.read(.totals)
        mac.pass()
        let before = await book.read(.totals)
        mac.pass(0.1)
        mac.load = 1
        let soon = await book.read(.totals)
        XCTAssertEqual(soon, before)
        XCTAssertEqual(mac.asked, [2, 2, 2])
    }

    func testAReaderThatFailsIsADashUntilItAnswers() async {
        let mac = FakeTotals(), book = mac.book()
        _ = await book.read(.totals)
        mac.pass()
        mac.fails = true
        let failed = await book.read(.totals)
        XCTAssertEqual(failed, ProcessTotals())
        mac.fails = false
        mac.pass()
        let first = await book.read(.totals)
        XCTAssertEqual(first, ProcessTotals(memory: Double(8 << 30), memoryFree: Double(8 << 30), memorySize: Double(16 << 30)), "it starts anew")
        mac.pass()
        let second = await book.read(.totals)
        XCTAssertEqual(second.diskRead, 2_000_000)
    }

    /// A volume on a server that is gone.
    func testADiskThatDoesNotAnswerHoldsNothingUp() async {
        let mac = FakeTotals(), gate = DispatchSemaphore(value: 0), book = mac.book(limit: 0.3)
        mac.gate = gate
        defer { mac.gate = nil; gate.signal() }
        let first = await book.read(.totals)
        XCTAssertTrue(first.diskRead == nil)
        mac.pass()
        _ = await book.read(.totals)
        XCTAssertEqual(mac.asked[2], 1, "not asked a second time meanwhile")
        XCTAssertEqual(mac.asked[0], 2, "the others go on")
        mac.gate = nil
        gate.signal()
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(mac.asked[2], 1, "and no question waited behind the first")
        var last = ProcessTotals()
        for _ in 0..<200 where last.diskRead == nil {
            mac.pass()
            last = await book.read(.totals)
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(last.diskRead != nil, "it comes back")
    }

    func testClosedItAsksNothing() async {
        let mac = FakeTotals(), book = mac.book()
        book.close()
        let all = await book.read(.totals)
        XCTAssertEqual(all, ProcessTotals())
        XCTAssertEqual(mac.asked, [0, 0, 0])
    }

    func testTheRealMacAnswersInASaneRange() async throws {
        let book = ProcessTotalsBook(limit: 20)
        _ = await book.read(.totals)
        try await Task.sleep(for: .milliseconds(600))
        let all = await book.read(.totals)
        let cpu = try XCTUnwrap(all.cpu), memory = try XCTUnwrap(all.memory)
        XCTAssertTrue((0...1).contains(cpu), "\(cpu)")
        XCTAssertTrue(memory > 0 && memory <= Double(ProcessInfo.processInfo.physicalMemory) * 2, "\(memory)")
        let free = try XCTUnwrap(all.memoryFree), size = try XCTUnwrap(all.memorySize)
        XCTAssertTrue(size > 0 && (0...size).contains(free), "\(free) of \(size)")
        if let read = all.diskRead { XCTAssertTrue((0...25_000_000_000).contains(read), "\(read)") }   // a virtual Mac may have no such counter
    }
}

/// The table in a window that is never ordered in, over a fake reader and a made-up Mac.
@MainActor
private final class TotalsStage {
    let mac = FakeTotals(), feed: ProcessFeed, model: ProcessInspectorModel, controller: ProcessTableController, window: NSWindow
    var table: ProcessNSTableView { controller.table }
    var clip: NSClipView { controller.scroll.contentView }
    var header: ProcessHeaderView? { table.headerView as? ProcessHeaderView }

    init(_ rows: [ProcessRow], columns: [ProcessColumn] = ProcessColumn.usual, width: CGFloat = 800, style: NSScroller.Style? = nil) async {
        feed = ProcessFeed(rows)
        model = feed.model(columns: columns, totals: mac.book())
        model.frame.change { $0.showsStatusBar = false }     // it asks for two of them too
        controller = ProcessTableController(model: model)
        if let style { controller.scroll.scrollerStyle = style }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 404), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scroll
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        // Again: on CI's Mac it stood at the system's style here (nightly of 29 December).
        if let style { controller.scroll.scrollerStyle = style }
        lay()
    }

    func lay() { window.contentView?.layoutSubtreeIfNeeded() }
    func next(_ rows: [ProcessRow]? = nil, after seconds: Double = 2) async {
        let waits = feed.waits.count
        if let rows { feed.rows = rows }
        mac.pass(seconds)
        feed.go()
        await eventually("next") { feed.waits.count == waits + 1 }
        lay()
    }
    func scroll(x: CGFloat, y: CGFloat? = nil) {
        clip.scroll(to: NSPoint(x: x, y: y ?? clip.bounds.minY))
        controller.scroll.reflectScrolledClipView(clip)
        lay()
    }
    func column(_ column: ProcessColumn) -> NSTableColumn? { table.tableColumn(withIdentifier: .init(column.rawValue)) }
    func total(_ column: ProcessColumn) -> String? { self.column(column)?.headerCell.representedObject as? String }
    func said(_ column: ProcessColumn) -> String? { self.column(column)?.headerCell.accessibilityLabel() }
    func names() -> [(row: ProcessRowView, cell: ProcessCell)] {
        var all: [(ProcessRowView, ProcessCell)] = []
        table.enumerateAvailableRowViews { view, _ in
            if let row = view as? ProcessRowView, let cell = view.view(atColumn: 0) as? ProcessCell { all.append((row, cell)) }
        }
        return all
    }
    func end() { model.stop(); window.contentView = nil }
}

@MainActor
final class ProcessTotalsHeaderTests: XCTestCase {
    private func stage(_ rows: [ProcessRow]? = nil, _ columns: [ProcessColumn] = ProcessColumn.usual) async -> TotalsStage {
        let s = await TotalsStage(rows ?? (1...300).map { fakeProcess($0) }, columns: columns)
        addTeardownBlock { @MainActor in s.end() }
        return s
    }
    private let dash = "\u{2013}", half = "50.00%"

    func testTheNumberStandsUnderTheTitleAndIsSaid() async {
        let s = await stage()
        XCTAssertEqual([s.total(.cpuOfMac), s.total(.memory), s.total(.disk)], [dash, "8.0 GB", dash])
        XCTAssertEqual(s.said(.cpuOfMac), "CPU, all programs together not known, not sorted")
        XCTAssertTrue(s.total(.pid) == nil && s.total(.name) == nil)
        await s.next()
        XCTAssertEqual([s.total(.cpuOfMac), s.total(.memory), s.total(.disk)], [half, "8.0 GB", "3.0 MB/s"])
        XCTAssertEqual(s.said(.cpuOfMac), "CPU, all programs together \(half), not sorted")
        XCTAssertEqual(s.column(.cpuOfMac)?.headerToolTip, "CPU, all programs together \(half)\n100% is all cores of this Mac.")
        s.model.click(.cpuOfMac)
        XCTAssertEqual(s.column(.cpuOfMac)?.headerCell.stringValue, "CPU \u{2193}", "the title keeps its arrow")
        XCTAssertEqual(s.said(.cpuOfMac), "CPU, all programs together \(half), sorted descending")
        XCTAssertEqual(s.said(.pid), "PID, not sorted")
        let copy = s.column(.cpuOfMac)?.headerCell.copy() as? NSCell
        XCTAssertEqual(copy?.representedObject as? String, half, "AppKit draws a copy while a header is dragged")
        s.model.type("p299")
        await eventually("searched") { s.model.rows.count == 1 }
        XCTAssertEqual(s.total(.cpuOfMac), half, "a search does not change it")
        XCTAssertEqual(s.total(.memory), "8.0 GB")
    }

    func testTheHeaderIsHigherOnlyWithATotalAndTheRowsStay() async throws {
        let s = await stage(nil, [.name, .pid, .user])
        let header = try XCTUnwrap(s.header), low = sz(24), high = sz(38)
        func top() -> CGFloat { s.clip.bounds.minY + s.clip.contentInsets.top }
        XCTAssertEqual(header.frame.height, low, accuracy: 0.01)
        XCTAssertEqual(s.feed.askedTotals, [[]])
        XCTAssertEqual(s.mac.asked, [0, 0, 0])
        for y in [CGFloat(0), 505] {
            s.scroll(x: 0, y: y - s.clip.contentInsets.top)
            XCTAssertEqual(top(), y, accuracy: 0.5)
            s.model.setShown(.memory, true)
            s.lay()
            XCTAssertEqual(header.frame.height, high, accuracy: 0.01)
            XCTAssertEqual(top(), y, accuracy: 0.5, "the row at the top stays there")
            s.model.setShown(.memory, false)
            s.lay()
            XCTAssertEqual(header.frame.height, low, accuracy: 0.01)
            XCTAssertEqual(top(), y, accuracy: 0.5)
        }
    }

    /// #3569
    func testWithoutTheTotalsTheHeaderIsLowAndNothingIsReadForThem() async throws {
        let s = await stage()
        await s.next()
        let header = try XCTUnwrap(s.header), low = sz(24), high = sz(38)
        func top() -> CGFloat { s.clip.bounds.minY + s.clip.contentInsets.top }
        XCTAssertEqual(ProcessCommand.headerTotals.look(in: s.model).isOn, true)
        for y in [CGFloat(0), 505] {
            s.scroll(x: 0, y: y - s.clip.contentInsets.top)
            XCTAssertEqual(header.frame.height, high, accuracy: 0.01)
            ProcessCommand.headerTotals.run(in: s.model)
            s.lay()
            XCTAssertEqual(header.frame.height, low, accuracy: 0.01)
            XCTAssertEqual(top(), y, accuracy: 0.5, "the row at the top stays there")
            XCTAssertTrue(s.total(.cpuOfMac) == nil && s.total(.memory) == nil)
            XCTAssertEqual(s.said(.cpuOfMac), "CPU, not sorted")
            XCTAssertEqual(ProcessCommand.headerTotals.look(in: s.model).isOn, false)
            await s.next()
            XCTAssertEqual(s.feed.askedTotals.last, [])
            let waits = s.feed.waits.count
            ProcessCommand.headerTotals.run(in: s.model)
            await eventually("read at once") { s.feed.waits.count > waits }
            s.lay()
            XCTAssertEqual(s.feed.askedTotals.last, .totals)
            XCTAssertEqual(header.frame.height, high, accuracy: 0.01)
            XCTAssertEqual(top(), y, accuracy: 0.5)
            XCTAssertEqual(s.total(.memory), "8.0 GB")
        }
        ProcessCommand.headerTotals.run(in: s.model)
        s.model.setShown(.memoryHistory, true)
        await s.next()
        XCTAssertEqual(s.feed.askedTotals.last, .memoryTotal, "the scale of a graph in the rows needs it")
        XCTAssertEqual(header.frame.height, low, accuracy: 0.01)
    }

    func testHiddenAndShownAgainItStartsWithADash() async {
        let s = await stage()
        await s.next()
        s.model.setShown(.cpuOfMac, false)
        await s.next()
        XCTAssertEqual(s.feed.askedTotals.last, [.memoryTotal, .diskTotal])
        let reads = s.feed.reads
        s.mac.pass()
        s.model.setShown(.cpuOfMac, true)
        XCTAssertEqual(s.total(.cpuOfMac), dash)
        await eventually("read at once") { s.feed.reads == reads + 1 && s.feed.waits.count == reads + 1 }
        XCTAssertEqual(s.total(.cpuOfMac), dash, "no rate over the hidden time")
        await s.next()
        XCTAssertEqual(s.total(.cpuOfMac), half)
    }

    func testPausedTheNumbersStayAndNothingIsRead() async {
        let s = await stage()
        await s.next()
        let asked = s.mac.asked
        s.model.togglePause()
        s.mac.load = 1
        s.model.setShown(.cpu, true)
        s.model.setShown(.threads, true)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(s.mac.asked, asked)
        XCTAssertEqual(s.total(.cpuOfMac), half)
        XCTAssertEqual(s.total(.cpu), StatsFormat.percent(0.5 * ProcessFormat.cores), "of the same reading")
    }

    func testTheHeaderIsDrawnAgainOnlyForAnotherNumber() async {
        let s = await stage()
        await s.next()
        let drawn = s.controller.changedHeaders
        await s.next((1...300).map { fakeProcess($0, cpu: 0.7) })
        XCTAssertEqual(s.controller.changedHeaders, drawn, "the rows changed, the totals did not")
        s.mac.used = 9 << 30
        await s.next()
        XCTAssertEqual(s.controller.changedHeaders, drawn + 1)
        XCTAssertEqual(s.total(.memory), "9.0 GB")
    }

    func testADraggedColumnTakesItsNumberAlong() async {
        let s = await stage(nil, ProcessColumn.texts)
        await s.next()
        s.table.moveColumn(2, toColumn: 5)
        XCTAssertEqual(s.model.columns.last, .cpu)
        XCTAssertEqual(s.table.tableColumns.map { $0.headerCell.representedObject as? String }, [nil, nil, "8.0 GB", "3.0 MB/s", nil, StatsFormat.percent(0.5 * ProcessFormat.cores)])
        s.mac.load = 0.25
        await s.next()
        XCTAssertEqual(s.total(.cpu), StatsFormat.percent(0.25 * ProcessFormat.cores))
    }

    func testAReaderThatFailsLeavesTheRowsAlone() async {
        let s = await stage()
        s.mac.fails = true
        await s.next([fakeProcess(7)])
        XCTAssertEqual(s.controller.shown.map(\.id.pid), [7])
        XCTAssertEqual([s.total(.cpuOfMac), s.total(.memory), s.total(.disk)], [dash, dash, dash])
    }

    func testAColumnThatComesDuringAReadingIsReadAfterItAndAClosedWindowDropsIt() async {
        let s = await stage(nil, [.name, .pid])
        s.feed.held = true
        s.feed.go()
        await eventually("reading") { s.feed.running == 1 }
        s.model.setShown(.memory, true)
        XCTAssertEqual(s.total(.memory), dash)
        s.mac.pass()
        s.feed.held = false
        await eventually("one more") { s.feed.waits.count == 2 }
        XCTAssertEqual(s.feed.askedTotals, [[], [], .memoryTotal])
        XCTAssertEqual(s.total(.memory), "8.0 GB")

        s.feed.held = true
        s.feed.go()
        await eventually("reading") { s.feed.running == 1 }
        s.model.stop()
        XCTAssertEqual(s.model.totals, ProcessTotals())
        let asked = s.mac.asked
        s.feed.held = false
        await eventually("read to its end") { s.feed.running == 0 }
        s.model.refreshNow()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(s.model.totals, ProcessTotals(), "a late reading is not shown")
        XCTAssertEqual(s.mac.asked, asked)
    }

    /// The largest texts there can be, at the usual widths.
    func testNothingIsCutAtTheSmallestAndTheLargestSize() {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.7, 1, 1.45] {
            ThemeRuntime.scale = size
            let most = ProcessTotals(cpu: 1, memory: 999.9 * 1_073_741_824, diskRead: 499_900_000, diskWritten: 499_900_000, gpu: 1)
            for column in ProcessColumn.allCases {
                guard let text = column.spec.total?(most) else { continue }
                let room = sz(column.spec.width) - sz(12), total = ProcessHeaderCell.text(text, isOn: true, isTotal: true).size()
                let title = ProcessHeaderCell.text(column.spec.title + " \u{2193}", isOn: true).size()
                XCTAssertLessThanOrEqual(total.width, room, "\(column) \(size)")
                XCTAssertLessThanOrEqual(title.width, room, "\(column) \(size)")
                XCTAssertLessThanOrEqual(sz(12) + title.height / 2, sz(28) - total.height / 2 + 0.5, "one over the other \(size)")
                XCTAssertLessThanOrEqual(sz(28) + total.height / 2, sz(38), "\(size)")
            }
        }
    }
}

@MainActor
private func colours(_ view: NSView, _ rect: NSRect) throws -> [NSColor?] {
    let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
    view.cacheDisplay(in: rect, to: picture)
    var all: [NSColor?] = []
    for x in stride(from: 0, to: picture.pixelsWide, by: 2) {
        for y in stride(from: 0, to: picture.pixelsHigh, by: 2) { all.append(picture.colorAt(x: x, y: y)) }
    }
    return all
}

/// #3117: the name column while the table is scrolled sideways: at two widths, with both kinds of scroll bars.
@MainActor
final class ProcessHeldNameTests: XCTestCase {
    private static let wide: [ProcessColumn] = ProcessColumn.usual + [.threads, .path, .started]

    private func eachStage(_ rows: [ProcessRow], _ body: @MainActor (TotalsStage) async throws -> Void) async throws {
        for width in [CGFloat(420), 700] {
            for style in [NSScroller.Style.overlay, .legacy] {
                let s = await TotalsStage(rows, columns: Self.wide, width: width, style: style)
                XCTAssertEqual(s.controller.scroll.scrollerStyle, style)
                XCTAssertGreaterThan(s.table.bounds.width, s.clip.bounds.width + 200)
                do { try await body(s) } catch { s.end(); throw error }
                s.end()
            }
        }
    }
    private func tree() -> [ProcessRow] {
        (1...300).map { fakeProcess($0, parent: $0 == 2 ? 1 : 0, name: "program \($0)", path: "/opt/tools/p\($0)") }
    }

    func testTheNameLiesOverTheOthersAtTheLeftEdge() async throws {
        try await eachStage(tree()) { s in
            let header = try XCTUnwrap(s.header), width = s.table.rect(ofColumn: 0).width
            s.table.selectRowIndexes([1], byExtendingSelection: false)
            s.lay()
            @MainActor func looks(_ row: Int, _ x: CGFloat) throws -> [NSColor?] {
                let view = try XCTUnwrap(s.table.rowView(atRow: row, makeIfNecessary: false))
                return try colours(view, NSRect(x: x, y: 0, width: width - 2, height: view.bounds.height))
            }
            let plain = try looks(0, 0), chosen = try looks(1, 0), title = try colours(header, NSRect(x: 0, y: 0, width: width - 2, height: header.bounds.height))
            XCTAssertNotEqual(plain, chosen)
            XCTAssertTrue(header.name.isHidden)
            XCTAssertEqual(s.names().first?.cell.ground?.isHidden, true)
            s.scroll(x: 150)
            XCTAssertFalse(s.names().isEmpty)
            for (row, cell) in s.names() {
                XCTAssertEqual(cell.frame.minX, 150, accuracy: 0.01)
                XCTAssertEqual(cell.frame.width, width, accuracy: 0.01)
                XCTAssertTrue(row.subviews.last === cell, "over the others")
                XCTAssertEqual(cell.ground?.isHidden, false)
                let hit = row.superview.flatMap { row.hitTest(row.convert(NSPoint(x: 150 + width / 2, y: row.bounds.midY), to: $0)) }
                XCTAssertTrue(hit?.isDescendant(of: cell) ?? false, "the clicks are the name's")
            }
            XCTAssertEqual(try looks(0, 150), plain, "nothing shines through")
            XCTAssertEqual(try looks(1, 150), chosen, "the ground of the selected row, with its mark")
            XCTAssertFalse(header.name.isHidden)
            let place = s.table.rect(ofColumn: 3)
            XCTAssertEqual(header.convert(header.headerRect(ofColumn: 3), to: nil).minX, s.table.convert(place, to: nil).minX, accuracy: 0.01,
                           "each title over its column")
            XCTAssertEqual(header.name.convert(header.name.bounds, to: nil).minX, s.clip.convert(s.clip.bounds, to: nil).minX, accuracy: 0.01)
            XCTAssertEqual(header.name.frame, NSRect(x: 150, y: 0, width: width, height: header.bounds.height))
            XCTAssertEqual(try colours(header, NSRect(x: 150, y: 0, width: width - 2, height: header.bounds.height)), title)
            s.scroll(x: 0)
            XCTAssertEqual(s.names().first?.cell.frame.minX ?? -1, s.table.rect(ofColumn: 0).minX, accuracy: 0.01)
            XCTAssertEqual(s.names().first?.cell.ground?.isHidden, true)
            XCTAssertTrue(header.name.isHidden)
            XCTAssertEqual(try looks(0, 0), plain)
        }
    }

    func testClicksMenusAndDragsWorkWhereTheNameIsHeld() async throws {
        try await eachStage(tree()) { s in
            s.scroll(x: 150)
            let header = try XCTUnwrap(s.header)
            @MainActor func event(_ type: NSEvent.EventType, _ point: NSPoint, in view: NSView) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                                 windowNumber: s.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            let second = s.table.rect(ofRow: 1), point = NSPoint(x: 160, y: second.midY)
            XCTAssertEqual(s.table.row(at: point), 1, "a click on a name is a click on its row")
            let menu = s.table.menu(for: try event(.rightMouseDown, point, in: s.table))
            XCTAssertTrue(menu != nil)
            XCTAssertEqual(s.table.selectedRowIndexes, [1])
            let triangle = s.names().first?.cell.triangle
            XCTAssertEqual(triangle?.isHidden, false)
            let middle = triangle.map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: s.table) } ?? .zero
            XCTAssertTrue((150...(150 + s.table.rect(ofColumn: 0).width)).contains(middle.x))
            XCTAssertTrue(s.table.superview.flatMap { s.table.hitTest(s.table.convert(middle, to: $0)) } === triangle)
            _ = triangle.map { $0.sendAction($0.action, to: $0.target) }
            XCTAssertEqual(s.controller.shown.prefix(2).map(\.id.pid), [1, 3], "closed")

            let place = NSPoint(x: 160, y: header.bounds.midY)
            XCTAssertTrue(header.superview.flatMap { header.hitTest(header.convert(place, to: $0)) } === header.name)
            header.name.mouseDown(with: try event(.leftMouseDown, NSPoint(x: 10, y: 5), in: header.name))
            header.name.mouseUp(with: try event(.leftMouseUp, NSPoint(x: -50, y: 5), in: header.name))
            XCTAssertTrue(s.model.tree.sort == nil, "let go beside it")
            header.name.mouseUp(with: try event(.leftMouseUp, NSPoint(x: 10, y: 5), in: header.name))
            XCTAssertEqual(s.model.tree.sort?.column, .name)
            XCTAssertEqual(header.name.cell?.stringValue, "Name \u{2191}")
            XCTAssertEqual(header.name.menu(for: try event(.rightMouseDown, NSPoint(x: 10, y: 5), in: header.name))?.items.first?.title, "Hide Name")

            s.table.moveColumn(3, toColumn: 1)
            XCTAssertEqual(s.model.columns.prefix(3), [.name, .cpuHistory, .pid], "past the held name")
            s.table.moveColumn(3, toColumn: 0)
            XCTAssertEqual(s.model.columns.first, .name, "not before it")
            s.lay()
            XCTAssertTrue(s.names().allSatisfy { $0.row.subviews.last === $0.cell && abs($0.cell.frame.minX - 150) < 0.01 })
        }
    }

    func testItIsHeldAfterARefreshAndForRowsThatCome() async throws {
        try await eachStage(tree()) { s in
            s.scroll(x: 150, y: 1_000)
            await s.next((1...300).filter { $0 != 20 && $0 != 50 }.map { fakeProcess($0, name: "other \($0)") } + (400...500).map { fakeProcess($0) })
            XCTAssertEqual(s.clip.bounds.minX, 150, accuracy: 0.01, "the scroll place")
            XCTAssertTrue(s.names().allSatisfy { abs($0.cell.frame.minX - 150) < 0.01 })
            for y in stride(from: CGFloat(1_000), to: 6_000, by: 500) {
                s.scroll(x: 150, y: y)
                XCTAssertTrue(s.names().allSatisfy { abs($0.cell.frame.minX - 150) < 0.01 && $0.row.subviews.last === $0.cell }, "\(y)")
            }
            s.model.setShown(.nice, true)
            s.lay()
            XCTAssertTrue(s.names().allSatisfy { $0.row.subviews.last === $0.cell }, "also over a column that came later")
            s.window.setContentSize(NSSize(width: 3_000, height: 404))
            s.lay()
            XCTAssertEqual(s.clip.bounds.minX, 0, accuracy: 0.01)
            XCTAssertTrue(s.names().allSatisfy { $0.cell.frame.minX == 0 && $0.cell.ground?.isHidden == true }, "everything fits: nothing is held")
            XCTAssertEqual(s.header?.name.isHidden, true)
        }
    }

    func testVoiceOverGoesFromLeftToRight() async throws {
        try await eachStage(tree()) { s in
            let row = try XCTUnwrap(s.names().first?.row)
            @MainActor func order() -> [String] {
                (row.accessibilityChildren() ?? []).compactMap { element in
                    var view = (element as? NSView) ?? (element as? NSCell)?.controlView
                    while let at = view, !(at is ProcessCell) { view = at.superview }
                    return view?.identifier?.rawValue
                }
            }
            let before = order()
            print("VOICEOVER children:", before)
            s.scroll(x: 150)
            XCTAssertEqual(order(), before)
            if !before.isEmpty { XCTAssertEqual(before.first, "name") }
        }
    }

    /// The time is printed, not asserted: a debug build on a shared machine.
    func testAHundredStepsSidewaysReadAndBuildNothing() async throws {
        let rows = (1...1_300).map { fakeProcess(Int32($0), path: "/opt/tools/p\($0)") }
        try await eachStage(rows) { s in
            let cells = s.names().map { ObjectIdentifier($0.cell) }, reads = s.feed.reads, asked = s.mac.asked
            let (changed, drawn) = (s.controller.changedCells, s.controller.changedHeaders)
            let begin = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            for step in 1...100 { s.scroll(x: CGFloat(step * 2)) }
            print("SIDEWAYS 1300 rows, \(cells.count) row views, 100 steps:", Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - begin) / 1e6, "ms")
            XCTAssertEqual(s.names().map { ObjectIdentifier($0.cell) }, cells)
            XCTAssertEqual(s.names().first?.cell.frame.minX ?? 0, 200, accuracy: 0.01)
            XCTAssertEqual([s.feed.reads, s.controller.changedCells, s.controller.changedHeaders], [reads, changed, drawn])
            XCTAssertEqual(s.mac.asked, asked)
        }
    }
}
