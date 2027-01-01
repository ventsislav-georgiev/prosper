import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3507: made-up connections of programs 1, 2, ... that started at second 10. Each reading is one second after the one before.
private final class Wire: @unchecked Sendable {
    private let lock = NSLock()
    private var _flows: [RawFlow] = [], _isCounted = true, _held = false, _reads = 0, _leaves = 0, _isOpen = false, _running = 0, _most = 0
    var flows: [RawFlow] { get { lock.withLock { _flows } } set { lock.withLock { _flows = newValue } } }
    var isCounted: Bool { get { lock.withLock { _isCounted } } set { lock.withLock { _isCounted = newValue } } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var reads: Int { lock.withLock { _reads } }
    /// How often it was left while something was open.
    var leaves: Int { lock.withLock { _leaves } }
    var isOpen: Bool { lock.withLock { _isOpen } }
    /// Readings at one time, of all that share this.
    var most: Int { lock.withLock { _most } }

    func source(_ other: Wire? = nil) -> FlowSource {
        let all = other ?? self
        return FlowSource(counted: {
            self.lock.withLock { self._reads += 1; self._isOpen = true }
            all.lock.withLock { all._running += 1; all._most = max(all._most, all._running) }
            while self.held { usleep(1_000) }
            all.lock.withLock { all._running -= 1 }
            return self.isCounted ? self.flows : nil
        }, opened: { self.flows }, program: { FlowProgram(id: id($0), name: "p\($0)") }, now: { Double(self.reads) },
        leave: { self.lock.withLock { if self._isOpen { self._leaves += 1 }; self._isOpen = false } })
    }
    func desk(_ other: Wire? = nil) -> ProcessFlowDesk { ProcessFlowDesk(FlowReader(source(other)), ownUser: 501, now: { day }) }
    /// What program 1 and 2 have counted now; both connections were there before.
    func count(_ one: (UInt64, UInt64), _ two: (UInt64, UInt64) = (0, 0)) { flows = [raw(1, "a", one), raw(2, "b", two)] }
}

private let day = Date(timeIntervalSince1970: 1_000_000)
private func id(_ pid: Int32, start: Int = 10) -> ProcessIdentity { ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0) }
private func raw(_ pid: Int32, _ key: String, _ bytes: (UInt64, UInt64), began: UInt64? = 5) -> RawFlow {
    RawFlow(pid: pid, socket: ProcessSocket(family: .ipv4, kind: .tcp), received: bytes.0, sent: bytes.1, key: key, began: began)
}
private func flow(_ key: String, _ bytes: (UInt64, UInt64)?, began: UInt64? = 5, of owner: ProcessIdentity = id(1)) -> NetFlow {
    NetFlow(id: key, program: FlowProgram(id: owner, name: "p"), socket: ProcessSocket(family: .ipv4, kind: .tcp), received: bytes?.0, sent: bytes?.1, began: began)
}
private let columns: [ProcessColumn] = [.networkReceive, .networkSend, .network, .networkReceived, .networkSent, .networkTotal]

@MainActor
final class ProcessNetworkColumnsTests: XCTestCase {
    // MARK: the book

    private func numbers(_ book: ProcessFlowBook, _ of: ProcessIdentity = id(1)) -> [Double]? {
        book.network(of: of).value.map { [Double($0.received), Double($0.sent), $0.rates?.received ?? -1, $0.rates?.sent ?? -1] }
    }

    func testTheBookCountsFromItsFirstReading() {
        var book = ProcessFlowBook()
        XCTAssertEqual(book.network(of: id(1)), .notAsked)
        book.take(FlowReading([flow("a", (1_000, 100)), flow("b", (50, 50))], time: 0), at: day)
        XCTAssertEqual(numbers(book), [0, 0, -1, -1], "what was there before is not its own")
        book.take(FlowReading([flow("a", (1_400, 120)), flow("b", (50, 60))], time: 2), at: day)
        XCTAssertEqual(numbers(book), [400, 30, 200, 15], "both connections together, in two seconds")
        book.take(FlowReading([flow("a", (1_500, 120))], time: 3), at: day)
        XCTAssertEqual(numbers(book), [500, 30, 100, 0], "the closed one keeps what it had counted")
        book.take(FlowReading([flow("a", (1_500, 120)), flow("new", (70, 7), began: 6), flow("missed", (9_000, 9), began: 4), flow("untold", (9_000, 9), began: nil)], time: 4), at: day)
        XCTAssertEqual(numbers(book), [570, 37, 70, 7], "one that began after the book is whole, the others count from here")
        book.take(FlowReading([flow("missed", (9_001, 9), began: 4), flow("late", (5, 5), began: nil, of: id(3, start: 2_000_000))], time: 5), at: day + 2_000_000)
        XCTAssertEqual(numbers(book), [571, 37, 1, 0])
        XCTAssertEqual(numbers(book, id(3, start: 2_000_000)), [5, 5, 5, 5], "the program itself began after the book")
        XCTAssertEqual(numbers(book, id(9)), [0, 0, 0, 0], "without a connection it has received nothing, and that is known")
        XCTAssertEqual(book.network(of: id(9, start: 9_000_000)), .notAsked, "it started after the last reading")
        XCTAssertEqual(book.since, day)
        book.take(FlowReading([flow("new", (80, 8), began: 6), flow("newer", (1, 1), began: 7)], time: 6), at: day)
        XCTAssertEqual(numbers(book), [572, 38, 1, 1], "one that was missing for a reading is not counted twice")
        var empty = ProcessFlowBook()
        empty.take(FlowReading([], time: 0), at: day)
        empty.take(FlowReading([flow("a", (5, 6))], time: 1), at: day)
        XCTAssertEqual(numbers(empty), [5, 6, 5, 6], "there was none: so this one is new")
    }

    func testACountThatGoesBackIsANewStart() {
        var book = ProcessFlowBook()
        book.take(FlowReading([flow("a", (1_000, 100))], time: 0), at: day)
        book.take(FlowReading([flow("a", (30, 200))], time: 1), at: day)
        XCTAssertEqual(numbers(book), [30, 200, 30, 200], "never below 0")
        book.take(FlowReading([flow("a", (.max, .max))], time: 2), at: day)
        book.take(FlowReading([flow("a", (.max, .max)), flow("b", (.max, .max), began: 6)], time: 3), at: day)
        XCTAssertEqual(numbers(book)?.first, Double(UInt64.max), "no overflow")
        XCTAssertEqual(book.network(of: id(1)).value?.total, 2 * Double(UInt64.max))
    }

    func testTheSameNumberForAnotherProgram() {
        var book = ProcessFlowBook()
        book.take(FlowReading([flow("a", (0, 0))], time: 0), at: day)
        book.take(FlowReading([flow("a", (500, 5))], time: 1), at: day)
        XCTAssertEqual(numbers(book, id(1, start: 11)), [0, 0, 0, 0], "another start, another program")
        book.take(FlowReading([flow("a", (800, 8), of: id(1, start: 11))], time: 2), at: day)
        XCTAssertEqual(numbers(book, id(1, start: 11)), [0, 0, 0, 0], "not the difference to the other one's")
        XCTAssertEqual(numbers(book), [500, 5, 0, 0])
        book.keep([id(1, start: 11)])
        XCTAssertEqual(numbers(book), [0, 0, 0, 0], "the list dropped it")
        book.take(FlowReading([flow("a", (801, 8), of: id(1, start: 11))], time: 3), at: day)
        XCTAssertEqual(numbers(book, id(1, start: 11)), [1, 0, 1, 0], "the other one stays")
    }

    func testReadingsThatSayLess() {
        var book = ProcessFlowBook()
        book.take(FlowReading([flow("a", nil)], isCounted: false, time: 0), at: day)
        XCTAssertEqual(book.network(of: id(1)), .uncounted)
        XCTAssertNil(book.since)
        book.take(FlowReading([flow("a", (100, 0))], time: 1), at: day)
        book.take(FlowReading([flow("a", (150, 0))], time: 2), at: day)
        book.take(FlowReading([flow("a", (190, 0))], time: 2.1), at: day)
        XCTAssertEqual(numbers(book), [50, 0, 50, 0], "too soon: as it was")
        book.take(FlowReading([flow("a", nil)], isCounted: false, time: 3), at: day)
        XCTAssertEqual(book.network(of: id(1)), .uncounted, "never 0")
        book.take(FlowReading([flow("a", (400, 0))], time: 4), at: day)
        XCTAssertEqual(numbers(book), [300, 0, -1, -1], "what it counted meanwhile is there; a rate needs two readings")
        book.take(FlowReading([flow("a", nil)], time: 5), at: day)
        book.take(FlowReading([flow("a", (401, 0))], time: 6), at: day)
        XCTAssertEqual(numbers(book), [301, 0, 1, 0], "one connection without bytes for once")
        book.rest()
        XCTAssertEqual(numbers(book), [301, 0, -1, -1])
        book.take(FlowReading([flow("a", (901, 0))], time: 100), at: day)
        XCTAssertEqual(numbers(book), [801, 0, -1, -1], "no rate over the time without a reading")
        book.take(FlowReading([flow("a", (902, 0))], time: 99), at: day)
        XCTAssertEqual(numbers(book), [802, 0, -1, -1], "a clock that went back")
    }

    func testStartTimesThatAreToldOnlyLater() {
        var book = ProcessFlowBook()
        book.take(FlowReading([flow("a", (100, 0), began: nil)], time: 1), at: day)
        book.take(FlowReading([flow("a", (100, 0), began: 5), flow("b", (70, 0), began: 6)], time: 2), at: day)
        XCTAssertEqual(numbers(book), [0, 0, 0, 0], "nobody knows whether b is new")
        book.take(FlowReading([flow("a", (100, 0), began: 5), flow("b", (70, 0), began: 6), flow("c", (30, 0), began: 7)], time: 3), at: day)
        XCTAssertEqual(numbers(book), [30, 0, 30, 0], "c is new")
    }

    // MARK: the desk

    func testOneReaderThatIsLeftOnce() {
        let wire = Wire(), desk = wire.desk(), one = NSObject(), other = NSObject()
        wire.count((1, 1))
        let rows = [fakeProcess(1)]
        XCTAssertEqual(desk.fill(rows).first?.network, .notAsked)
        XCTAssertEqual(wire.reads, 0, "nobody shows it")
        desk.hold(ObjectIdentifier(one), true)
        desk.hold(ObjectIdentifier(other), true)
        wire.count((3, 2))
        _ = desk.fill(rows)
        wire.count((5, 3))
        XCTAssertEqual(desk.fill(rows).first?.network, .given(ProcessNetwork(received: 2, sent: 1, rates: FlowRates(received: 2, sent: 1), since: day)))
        desk.hold(ObjectIdentifier(one), false)
        XCTAssertEqual([wire.reads, wire.leaves], [2, 0], "the other one still shows it")
        desk.hold(ObjectIdentifier(other), false)
        desk.hold(ObjectIdentifier(other), false)
        XCTAssertEqual([wire.reads, wire.leaves], [2, 1])
        XCTAssertEqual(desk.fill(rows).first?.network.value?.rates, nil)
        XCTAssertEqual(wire.reads, 2, "and nothing after it")
        var ended = ProcessRow(id: id(1), parentPID: 0, userID: 501, user: nil, state: .zombie, nice: 0, name: "p", path: nil, numbers: nil, rates: nil)
        XCTAssertEqual(desk.fill([ended]).first?.network, .refused)
        ended = ProcessRow(id: id(1), parentPID: 0, userID: 502, user: nil, state: .running, nice: 0, name: "p", path: nil, numbers: nil, rates: nil)
        XCTAssertEqual(desk.fill([ended]).first?.network, .refused, "another person's")
    }

    /// #3529: as the CPU and the disk, which go from the last reading however long ago it was.
    func testTheLastReadingStaysForAPausedList() {
        let wire = Wire(), desk = wire.desk(), list = NSObject(), page = NSObject(), rows = [fakeProcess(1)]
        func rates() -> FlowRates? { desk.fill(rows).first?.network.value?.rates }
        desk.hold(ObjectIdentifier(list), true)
        wire.count((100, 0))
        XCTAssertNil(rates(), "the first one")
        desk.hold(ObjectIdentifier(list), false, isPaused: true)
        XCTAssertEqual(wire.leaves, 1, "the reader is left all the same")
        desk.hold(ObjectIdentifier(page), true)
        desk.hold(ObjectIdentifier(page), false)
        wire.count((400, 50))
        desk.hold(ObjectIdentifier(list), true, isPaused: true)
        XCTAssertEqual(rates(), FlowRates(received: 300, sent: 50))
        desk.hold(ObjectIdentifier(list), false, isPaused: true)
        XCTAssertEqual(rates(), FlowRates(received: 300, sent: 50), "what was read stays")
        desk.hold(ObjectIdentifier(list), false)
        desk.hold(ObjectIdentifier(list), true)
        XCTAssertNil(rates(), "covered: no rate over that time")
    }

    /// The tab's reading and the list's, asked for at one time by two threads.
    func testTheTabAndTheListNeverReadAtOneTime() async {
        let wire = Wire(), tab = Wire(), desk = wire.desk(), one = NSObject(), reader = FlowReader(tab.source(wire))
        wire.count((1, 1))
        tab.count((10, 10))
        desk.hold(ObjectIdentifier(one), true)
        tab.held = true
        let first = Task.detached { desk.read(by: reader) }
        await eventually("the tab reads") { tab.reads == 1 }
        let second = Task.detached { desk.read() }
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(wire.reads, 0, "it waits for its turn")
        tab.held = false
        _ = await first.value
        await second.value
        XCTAssertEqual([wire.reads, wire.most], [1, 1])

        desk.setTab(true)
        XCTAssertEqual(wire.leaves, 1, "the tab has a reader: this one is left")
        tab.count((110, 15))
        let rows = desk.fill([fakeProcess(1)])
        XCTAssertEqual(wire.reads, 1, "no second one beside it")
        XCTAssertNotNil(rows.first?.network.value, "what the tab has read is taken")
        desk.setTab(false)
        _ = desk.fill([fakeProcess(1)])
        XCTAssertEqual(wire.reads, 2)
        desk.hold(ObjectIdentifier(one), false)
        XCTAssertEqual(wire.leaves, 2)
    }

    /// The last one goes while a reading runs: it ends first, and is left then.
    func testLetGoDuringAReading() async {
        let wire = Wire(), desk = wire.desk(), one = NSObject()
        desk.hold(ObjectIdentifier(one), true)
        wire.held = true
        let reading = Task.detached { desk.read() }
        await eventually("it reads") { wire.reads == 1 }
        desk.hold(ObjectIdentifier(one), false)
        XCTAssertEqual(wire.leaves, 0)
        wire.held = false
        await reading.value
        XCTAssertEqual([wire.leaves, wire.isOpen ? 1 : 0], [1, 0])
    }

    // MARK: the list

    @MainActor private final class Stage {
        let feed = ProcessFeed([fakeProcess(1, name: "syncer"), fakeProcess(2, parent: 1, name: "browser")]), wire = Wire(), tab = FlowFeed(), desk: ProcessFlowDesk
        let w = ProcessInspectorWindow(), fake = DetailFake()
        private(set) var model: ProcessInspectorModel!
        var covered = false, detailCovered = false
        init(_ columns: [ProcessColumn], size: NSSize = NSSize(width: 980, height: 420)) throws {
            desk = wire.desk()
            wire.count((1_000, 100))
            tab.fill()
            w.present = { _ in }
            w.rememberFrame = { $0.setContentSize(size) }
            w.makeModel = { [unowned self] in
                let model = feed.model(columns: columns, flows: desk), tab = tab
                model.frame.network.reader = FlowReader(tab.source)
                model.frame.network.pause = { try await tab.wait($0) }
                return model
            }
            w.isCovered = { [unowned self] _ in covered }
            w.details.present = { _ in }
            w.details.rememberFrame = { _, _ in }
            w.details.keepFrame = { _ in }
            w.details.isCovered = { [unowned self] _ in detailCovered }
            w.details.makeModel = { [unowned self] row, reading in
                let fake = fake
                return ProcessDetailModel(row: row, reading: reading, source: fake.source, flows: desk, icon: { _, _ in nil },
                                          signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }),
                                          isFed: { [weak self] in self?.w.details.isFed() ?? false }, page: .performance, history: w.details.history,
                                          pause: { _ in try await fake.wait() }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
            }
            w.extLive = true
            w.show()
            model = try XCTUnwrap(w.model)
        }
        var window: NSWindow? { w.window }
        func lay() { window?.contentView?.layoutSubtreeIfNeeded() }
        func first() async { await eventually("the first reading") { self.feed.waits.count >= 1 } }
        func next() async {
            let before = feed.waits.count
            feed.go()
            await eventually("the next reading") { self.feed.waits.count > before }
        }
        /// A reading that `change` asks for, to its end: then the wait for the next one has begun.
        func reading(_ what: String, _ change: () -> Void) async {
            let before = feed.waits.count, reads = feed.reads
            change()
            await eventually(what) { self.feed.reads > reads && self.feed.waits.count > before }
        }
        func row(_ pid: Int32) -> ProcessRow? { model.last.first { $0.id.pid == pid } }
        func text(_ column: ProcessColumn, _ pid: Int32 = 1) -> String? { row(pid).flatMap(column.spec.text) }
        func why(_ column: ProcessColumn, _ pid: Int32 = 1) -> String? { row(pid).flatMap { column.spec.text($0) == nil ? column.spec.missing($0, isOwn: true) : nil } }
        func end() {
            (wire.held, tab.held, feed.held, fake.held) = (false, false, false, false)
            w.extLive = false
        }
    }
    private func stage(_ columns: [ProcessColumn] = [.name] + columns, size: NSSize = NSSize(width: 980, height: 420)) async throws -> Stage {
        let s = try Stage(columns, size: size)
        addTeardownBlock { @MainActor in s.end() }
        await s.first()
        return s
    }

    func testOffAtFirstAndNothingIsReadWithoutAColumn() async throws {
        XCTAssertTrue(ProcessColumn.usual.allSatisfy { $0.group != .network })
        XCTAssertEqual(ProcessColumnGroup.network.columns, columns)
        let s = try await stage(ProcessColumn.usual)
        await s.next()
        s.model.sort(by: ProcessSort(column: .network, ascending: false))
        await s.next()
        XCTAssertEqual(s.feed.askedNetwork, [false, false, false], "not for the order alone")
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [0, 0])

        await s.reading("read at once") { s.model.setShown(.networkReceived, true) }
        XCTAssertEqual(s.text(.networkReceived), "0 KB")
        XCTAssertEqual(s.wire.reads, 1)
        s.wire.count((1_000 + (3 << 20), 100))
        await s.next()
        XCTAssertEqual(s.text(.networkReceived), "3 MB")
        XCTAssertEqual(s.text(.networkReceive), StatsFormat.rateMenu(Double(3 << 20)))
        s.model.setShown(.networkReceived, false)
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [2, 1], "left at once")
        await s.next()
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [2, 1])
    }

    func testCoveredPausedAndClosed() async throws {
        let s = try await stage()
        await s.next()
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [2, 0])
        s.model.isCovered = true
        XCTAssertEqual(s.wire.leaves, 1, "covered")
        await s.next()
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [2, 1])
        await s.reading("seen again, read at once") { s.model.isCovered = false }
        XCTAssertEqual(s.wire.reads, 3)
        XCTAssertEqual(s.why(.network), ProcessColumnSpec.tooEarly, "no rate over the time under the cover")
        await s.next()
        XCTAssertEqual(s.text(.network), "0 B/s")

        s.model.togglePause()
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [4, 2], "paused")
        XCTAssertEqual(s.text(.network), "0 B/s", "what was read stays")
        s.wire.count((1_400, 200))
        s.model.refreshNow()
        await eventually("one reading by hand") { s.wire.reads == 5 && s.wire.leaves == 3 }
        // #3529
        await eventually("the rate since the last reading, as the CPU and the disk") { s.text(.network) == StatsFormat.rateMenu(500) }
        await s.reading("goes on") { s.model.togglePause() }
        XCTAssertEqual(s.wire.reads, 6)
        s.w.window?.close()
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [6, 4], "closed")
    }

    func testTheCoverComesDuringAReading() async throws {
        let s = try await stage()
        s.feed.held = true
        s.feed.go()
        await eventually("it reads") { s.feed.running == 1 }
        s.model.isCovered = true
        let waits = s.feed.waits.count
        s.feed.held = false
        await eventually("ended") { s.feed.waits.count > waits }
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [1, 1], "the flows come after the list: none are read for a covered window")
    }

    func testTheTabNetworkReadsAlone() async throws {
        let s = try await stage()
        await s.next()
        s.model.frame.change { $0.tab = ProcessTab.network.name }
        await eventually("the tab reads") { s.tab.reads == 1 }
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [2, 1])
        await s.next()
        XCTAssertEqual(s.wire.reads, 2, "the list reads on without the connections")
        await s.reading("back: read at once") { s.model.frame.change { $0.tab = ProcessTab.processes.name } }
        XCTAssertEqual([s.wire.reads, s.tab.reads], [3, 1])
        await eventually("the tab's is closed") { !s.tab.isOpen }
        s.model.frame.change { $0.tab = ProcessTab.network.name }
        await eventually("the tab reads again") { s.tab.reads == 2 }
        XCTAssertEqual(s.wire.leaves, 2)
        // A page of a single program shows them: the tab's readings serve it.
        s.tab.flows = [FlowFeed.flow(1, "a", .established, port: 50_001, to: ("198.51.100.4", 443), (4_096, 100))]
        XCTAssertNil(s.w.details.open(try XCTUnwrap(s.row(1))))
        await s.next()
        XCTAssertEqual(s.wire.reads, 3)
        XCTAssertNotNil(s.row(1)?.network.value)
        s.model.frame.change { $0.tab = ProcessTab.processes.name }
        await s.next()
        XCTAssertEqual([s.wire.reads, s.tab.reads], [4, 2], "the rows had what the tab read: the next beat is soon enough")
        await eventually("the tab's is closed") { !s.tab.isOpen }
    }

    func testEachWordForTheUnknown() async throws {
        func cell(_ network: ProcessRowNetwork, _ column: ProcessColumn, user: UInt32 = 501) -> ProcessCellContent {
            var row = ProcessRow(id: id(1), parentPID: 0, userID: user, user: nil, state: .running, nice: 0, name: "p", path: nil, numbers: nil, rates: nil)
            row.network = network
            return ProcessCellContent(FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false), column, ownUser: 501)
        }
        let first = ProcessRowNetwork.given(ProcessNetwork(received: 0, sent: 0, rates: nil, since: day))
        for column in columns {
            for (network, why) in [(.refused, ProcessColumnSpec.refusedOther), (.notAsked, ProcessColumnSpec.tooEarly), (.uncounted, ProcessColumnSpec.uncounted), (.paused, ProcessColumnSpec.paused)]
                as [(ProcessRowNetwork, String)] {
                let shown = cell(network, column, user: network == .refused ? 502 : 501)
                XCTAssertEqual([shown.text, shown.hint], [ProcessCellContent.dash, why], "\(column)")
            }
            let shown = cell(first, column)
            XCTAssertEqual(shown.hint, column.spec.isRate ? ProcessColumnSpec.tooEarly : nil, "\(column)")
            XCTAssertEqual(shown.note, column.spec.isRate ? nil : ProcessColumnSpec.countedSince(day), "a total says since when")
            XCTAssertEqual(column.spec.about?.contains("since Prosper began to look") == true, !column.spec.isRate, "\(column)")
        }
        XCTAssertEqual(cell(.refused, .network).hint, ProcessColumnSpec.refused, "its own, and macOS refuses")

        let s = try await stage(ProcessColumn.usual)
        s.model.togglePause()
        s.model.setShown(.networkTotal, true)
        XCTAssertEqual(s.why(.networkTotal), ProcessColumnSpec.paused)
        XCTAssertEqual(s.model.rows.first?.row.network, .paused, "on screen too")
        XCTAssertEqual(s.wire.reads, 0)
        s.wire.isCounted = false
        await s.reading("goes on") { s.model.togglePause() }
        XCTAssertEqual(s.why(.networkTotal), ProcessColumnSpec.uncounted)
        XCTAssertEqual(s.model.about(.networkTotal), ProcessColumn.networkTotal.spec.about)
        s.wire.isCounted = true
        await s.next()
        XCTAssertEqual(s.model.about(.networkTotal), (ProcessColumn.networkTotal.spec.about ?? "") + "\n" + ProcessColumnSpec.countedSince(day), "the heading says it too")
        XCTAssertEqual(s.model.about(.network), ProcessColumn.network.spec.about)
    }

    func testOrderSumsAndCopy() async throws {
        let s = try await stage()
        s.feed.rows = [fakeProcess(1), fakeProcess(2, parent: 1), fakeProcess(3)] + [ProcessRow(id: id(4), parentPID: 0, userID: 502, user: nil, state: .running, nice: 0, name: "p4", path: nil, numbers: nil, rates: nil)]
        await s.next()
        s.wire.count((1_000 + 2_000, 100), (9_000, 0))
        await s.next()
        for (ascending, wanted) in [(false, [2, 1, 3, 4]), (true, [3, 1, 2, 4])] as [(Bool, [Int32])] {
            XCTAssertEqual(ProcessColumn.network.spec.sorted(s.model.last, ascending).map(\.id.pid), wanted, "the unknown one is last both ways")
        }
        let parent = try XCTUnwrap(s.row(1)), child = try XCTUnwrap(s.row(2)), other = try XCTUnwrap(s.row(4))
        XCTAssertEqual(ProcessColumn.network.sum(parent, [child, other]), 11_000, "as with the disk")
        XCTAssertNil(ProcessColumn.network.sum(other, []))
        XCTAssertEqual(ProcessColumn.shown(stored: columns.map(\.rawValue)), [.name] + columns, "as they are stored")
    }

    // MARK: one program

    func testTheStatisticsAndTheGraph() throws {
        func made(_ network: ProcessRowNetwork) -> ProcessRow {
            var row = fakeProcess(1)
            row.network = network
            return row
        }
        let history = ProcessHistory(start: day), known = ProcessRowNetwork.given(ProcessNetwork(received: 3 << 20, sent: 1 << 20, rates: FlowRates(received: 3_000, sent: 1_000), since: day))
        for n in 0..<3 { history.take([made(.notAsked)], at: day + Double(n)) }
        XCTAssertTrue(ProcessPerformance(history.newest(id(1)), newest: 3, row: made(.notAsked)).network.samples.allSatisfy { $0.first == nil && $0.second == nil }, "empty, not 0")
        for n in 3..<9 { history.take([made(known)], at: day + Double(n)) }
        history.take([made(.uncounted)], at: day + 9)
        let samples = history.newest(id(1)), page = ProcessPerformance(samples, newest: 10, row: made(known))
        XCTAssertEqual(page.network.samples.map(\.first), [nil, nil, nil] + Array(repeating: 3_000, count: 6) + [nil])
        XCTAssertEqual(page.network.samples.map(\.second), [nil, nil, nil] + Array(repeating: 1_000, count: 6) + [nil])
        XCTAssertEqual(page.network.corner, "Receive 3 KB/s,  send 1 KB/s")
        XCTAssertEqual(page.all.map(\.title), ["CPU per Core", "Memory", "Disk", "Network", "GPU"])
        for n in 10..<700 { history.take([made(.given(ProcessNetwork(received: 0, sent: 0, rates: FlowRates(received: Double(n), sent: 0), since: day)))], at: day + Double(n)) }
        XCTAssertEqual(history.newest(id(1)).compactMap(\.received), (188..<700).map(Double.init), "512 and no more, in their order")
        for (network, why) in [(.uncounted, ProcessColumnSpec.uncounted), (.notAsked, ProcessColumnSpec.tooEarly), (.refused, "Not told: macOS refuses")] as [(ProcessRowNetwork, String)] {
            XCTAssertEqual(ProcessPerformance([], newest: 0, row: made(network), ownUser: 501).network.corner, why)
        }
        XCTAssertEqual(ProcessPerformance([], newest: 0, row: made(.notAsked), isPaused: true).network.corner, ProcessColumnSpec.paused)
        XCTAssertEqual(ProcessPerformance([], newest: 0, row: made(.refused), ownUser: 502).network.corner, "Not told: it belongs to example")

        XCTAssertEqual(ProcessStatistic.Group.network.rows, [.networkReceived, .networkReceiveRate, .networkSent, .networkSendRate, .networkTotal, .networkRate])
        var all = ProcessStatistics()
        all.take(made(known))
        func lines(paused: Bool = false) -> [ProcessStatisticLine] { all.lines(samples, ownUser: 501, isPaused: paused).filter { $0.id.group == .network } }
        XCTAssertEqual(lines().map { ProcessStatisticColumn.value.text($0) }, ["3 MB", "3 KB/s", "1 MB", "1 KB/s", "4 MB", "4 KB/s"])
        XCTAssertEqual(lines().map { ProcessStatisticCellContent($0, .value).hint }, [0, 1, 0, 1, 0, 1].map { $0 == 0 ? ProcessColumnSpec.countedSince(day) : nil })
        XCTAssertEqual(lines().map(\.average)[1], 3_000, "of the readings that had it")
        XCTAssertTrue([ProcessStatistic.networkReceived, .networkSent, .networkTotal].allSatisfy { $0.words.hint.contains("since Prosper began to look") })
        for (network, why) in [(.uncounted, ProcessColumnSpec.uncounted), (.notAsked, ProcessColumnSpec.tooEarly), (.refused, ProcessColumnSpec.refused)] as [(ProcessRowNetwork, String)] {
            all.take(made(network))
            XCTAssertEqual(lines().map(\.why), Array(repeating: why, count: 6))
            XCTAssertTrue(lines().allSatisfy { ProcessStatisticCellContent($0, .value).text == ProcessCellContent.dash })
        }
        all.take(made(.notAsked))
        XCTAssertEqual(lines(paused: true).map(\.why), Array(repeating: ProcessColumnSpec.paused, count: 6))
    }

    func testAPageOfAProgramReadsWhereTheListDoesNot() async throws {
        let s = try await stage(ProcessColumn.usual)
        XCTAssertNil(s.w.details.open(try XCTUnwrap(s.row(1))))
        let model = try XCTUnwrap(s.w.details.model(id(1)))
        await eventually("the first of two readings") { s.wire.reads == 1 }
        s.wire.count((6_000, 100))
        await s.next()
        XCTAssertEqual(model.live.performance.network.corner, "Receive 5 KB/s,  send 0 B/s")
        XCTAssertEqual(model.live.performance.network.samples.last?.first, 5_000)
        model.turn(to: .general)
        XCTAssertEqual([s.wire.reads, s.wire.leaves], [2, 1], "no other page shows it")
        await s.next()
        XCTAssertEqual(s.wire.reads, 2)
        model.turn(to: .statistics)
        await eventually("once more") { s.wire.reads == 3 }
        s.detailCovered = true
        model.isCovered = true
        XCTAssertEqual(s.wire.leaves, 2)
        model.isCovered = false
        await eventually("the window of its own") { s.fake.count("look") >= 1 }

        // The main window closes: this one reads for itself, with the same reader.
        s.fake.look = .there(fakeProcess(1), parent: nil)
        s.w.window?.close()
        let before = s.wire.reads
        s.fake.go()
        await eventually("by itself") { s.wire.reads > before && model.state.row.network.value != nil }
        model.togglePause()
        await eventually("paused") { !s.wire.isOpen }
        let paused = s.wire.reads
        XCTAssertNotNil(model.state.row.network.value, "what was read stays")
        model.togglePause()
        await eventually("goes on") { s.wire.reads == paused + 1 && s.wire.isOpen }
        s.w.details.window(id(1))?.close()
        await eventually("closed") { !s.wire.isOpen }
        XCTAssertEqual(s.wire.most, 1)
    }

    // MARK: sizes

    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    func testHeadingsAndValuesFitInTheUsualWidths() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [0.7, 1, 1.5] as [CGFloat] {
            ThemeRuntime.scale = size
            let s = try await stage(size: NSSize(width: 1_400 * size, height: 420 * size))
            s.wire.count((1_000 + 888_800_000, 100 + 888_800_000))
            await s.next()
            s.model.click(.networkReceive)
            s.lay()
            let table = try XCTUnwrap(views(ProcessNSTableView.self, in: s.window?.contentView).first)
            for (place, column) in ([.name] + columns).enumerated().dropFirst() {
                let cell = try XCTUnwrap(table.view(atColumn: place, row: 0, makeIfNecessary: true) as? ProcessCell, "\(column)")
                cell.layoutSubtreeIfNeeded()
                XCTAssertTrue(cell.label.stringValue.contains("MB") || cell.label.stringValue.contains("GB"), cell.label.stringValue)
                XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width.rounded(.up) + 1, cell.label.frame.width, "\(cell.label.stringValue) at \(size)")
                // The longest heading has its arrow.
                let head = table.tableColumns[place].headerCell, title = NSAttributedString(string: column.spec.title + " \u{2193}", attributes: [.font: head.font ?? NSFont.systemFont(ofSize: 11 * size)])
                XCTAssertLessThanOrEqual(title.size().width.rounded(.up) + 1, head.titleRect(forBounds: NSRect(x: 0, y: 0, width: table.tableColumns[place].width, height: 30)).width, "\(column) at \(size)")
            }
            s.end()
        }
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3507"), cacheDir: tempDir("3507-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            func save(_ window: NSWindow?, _ name: String) async throws {
                let page = try XCTUnwrap(window?.contentView)
                page.appearance = NSApp?.appearance
                for _ in 0..<8 { page.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width), pixelsHigh: Int(page.bounds.height), bitsPerSample: 8,
                                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                picture.size = page.bounds.size
                page.cacheDisplay(in: page.bounds, to: picture)
                try XCTUnwrap(picture.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("3507-\(theme)-\(name).png"))
            }
            let s = try await stage(), row = try XCTUnwrap(s.row(1))
            s.feed.rows = [fakeProcess(1, name: "syncer"), fakeProcess(2, parent: 1, name: "browser"), ProcessRow(id: id(4), parentPID: 0, userID: 502, user: nil, state: .running, nice: 0, name: "other", path: nil, numbers: nil, rates: nil)]
            XCTAssertNil(s.w.details.open(row))
            var all: (UInt64, UInt64) = (1_000, 100)
            for n in 0..<90 {
                all = (all.0 + UInt64(n * 37 % 50) * 40_000, all.1 + UInt64(n * 23 % 40) * 12_000)
                s.wire.count(all, (all.1, all.0))
                await s.next()
            }
            try await save(s.window, "list")
            let window = try XCTUnwrap(s.w.details.window(id(1))), model = try XCTUnwrap(s.w.details.model(id(1)))
            try await save(window, "performance-usual")
            window.setContentSize(ProcessDetailWindows.contentMinSize(scale: ThemeRuntime.scale))
            try await save(window, "performance-smallest")
            model.turn(to: .statistics)
            await s.next()
            window.setContentSize(NSSize(width: 900, height: 1_250))
            try await save(window, "statistics")
            s.end()
        }
    }
}
