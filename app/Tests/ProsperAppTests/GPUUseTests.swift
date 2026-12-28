import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3116: a made-up registry: what each connection to the GPU has used, in seconds.
final class FakeGPU: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: GPUClients? = GPUClients(accelerators: 1, clients: []), _time = 100.0, _reads = 0
    var reads: Int { lock.withLock { _reads } }
    func book() -> ProcessGPUBook {
        ProcessGPUBook(read: { self.lock.withLock { self._reads += 1; return self._all } }, now: { self.lock.withLock { self._time } })
    }
    func set(_ all: GPUClients?, after seconds: Double = 0) { lock.withLock { _all = all; _time += seconds } }
    /// id, pid, seconds of work; nil: without a usable `AppUsage`.
    func set(_ clients: [(UInt64, Int32, Double?)], gpus: Int = 1, after seconds: Double = 0) {
        set(GPUClients(accelerators: gpus, clients: clients.map { GPUClient(id: $0.0, pid: $0.1, nanoseconds: $0.2.map { UInt64($0 * 1e9) }) }), after: seconds)
    }
}

/// What a live source was told, in order.
private final class FakeAsked: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [Bool] = []
    var all: [Bool] { lock.withLock { _all } }
    func add(_ one: Bool) { lock.withLock { _all.append(one) } }
}

final class GPUUseTests: XCTestCase {
    private let two = [fakeProcess(1), fakeProcess(2)]
    private func share(_ row: ProcessRow?) -> Double { row?.gpu.value?.share ?? -1 }

    func testTheShareIsTheWorkSinceTheLastReading() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([(10, 1, 5)])
        let first = book.fill(two, .gpu)
        XCTAssertEqual(first.first?.gpu, .given(ProcessGPU(clients: 1, seconds: 5, share: nil)), "nothing to compare with")
        XCTAssertEqual(first.last?.gpu, .given(ProcessGPU(clients: 0, seconds: 0, share: 0)), "it has no connection: a real 0, at once")
        mac.set([(10, 1, 5.5)], after: 2)
        let next = book.fill(two, .gpu).first
        XCTAssertEqual(share(next), 0.25, accuracy: 1e-9)
        XCTAssertEqual(next?.gpu.value?.seconds, 5.5)
        mac.set([(10, 1, 5.5)], after: 1)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0, "a quiet second is a 0")
    }

    func testAllConnectionsOfAProgramCount() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([(10, 1, 1), (11, 1, 2), (12, 2, 3)])
        _ = book.fill(two, .gpu)
        mac.set([(10, 1, 1.1), (11, 1, 2.2), (12, 2, 3.4)], after: 1)
        let rows = book.fill(two, .gpu)
        XCTAssertEqual(share(rows.first), 0.3, accuracy: 1e-9)
        XCTAssertEqual(rows.first?.gpu.value?.clients, 2)
        XCTAssertEqual(rows.first?.gpu.value?.seconds ?? 0, 3.3, accuracy: 1e-9)
        XCTAssertEqual(share(rows.last), 0.4, accuracy: 1e-9)
    }

    func testOfTwoGPUsItIsTheShareOfBoth() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([(10, 1, 1), (20, 1, 1)], gpus: 2)
        _ = book.fill(two, .gpu)
        mac.set([(10, 1, 2), (20, 1, 1.5)], gpus: 2, after: 1)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0.75, accuracy: 1e-9)
    }

    func testAConnectionThatGoesOrComesIsNoUse() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([(10, 1, 50), (11, 1, 1)])
        _ = book.fill(two, .gpu)
        mac.set([(11, 1, 1.2)], after: 1)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0.2, accuracy: 1e-9, "the one that closed took 50 s with it")
        mac.set([(11, 1, 1.3), (12, 1, 90)], after: 1)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0.1, accuracy: 1e-9, "90 s are not of this second")
        mac.set([(11, 1, 0.5), (12, 1, 90.1)], after: 1)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0.1, accuracy: 1e-9, "a count that falls is no use and takes none away")
        mac.set([(13, 1, 7)], after: 1)
        XCTAssertEqual(book.fill(two, .gpu).first?.gpu, .given(ProcessGPU(clients: 1, seconds: 7, share: nil)), "all are new")
        mac.set([], after: 1)
        XCTAssertEqual(book.fill(two, .gpu).first?.gpu, .given(ProcessGPU(clients: 0, seconds: 0, share: 0)))
    }

    func testTheClock() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([(10, 1, 1)])
        _ = book.fill(two, .gpu)
        mac.set([(10, 1, 1.5)])
        XCTAssertEqual(share(book.fill(two, .gpu).first), -1, "no time has passed")
        mac.set([(10, 1, 1.5)], after: 1)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0.5, accuracy: 1e-9)
        mac.set([(10, 1, 1.7)], after: 0.2)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0.5, accuracy: 1e-9, "too soon: the last one is shown again")
        mac.set([(10, 1, 1.7)], after: 0.8)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0.2, accuracy: 1e-9, "and compared with that")
        for jump in [3_600.0, -50] {
            mac.set([(10, 1, 2)], after: jump)
            XCTAssertEqual(share(book.fill(two, .gpu).first), -1, "after \(jump) s it would say nothing of now")
            mac.set([(10, 1, 2.25)], after: 1)
            XCTAssertEqual(share(book.fill(two, .gpu).first), 0.25, accuracy: 1e-9)
        }
    }

    func testNeverAboveTheWholeGPU() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([(10, 1, 1), (12, 2, 1)])
        _ = book.fill(two, .gpu)
        mac.set([(10, 1, 4), (12, 2, 1.5)], after: 1)       // a job of 3 s has just ended
        let rows = book.fill(two, .gpu)
        XCTAssertEqual(share(rows.first), 1)
        XCTAssertEqual(ProcessGPU.total(rows), 1)
    }

    /// The connection was seen under the first owner of the number.
    func testANumberThatIsSomebodyElsesNowTellsNothing() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([(10, 1, 1)])
        _ = book.fill([fakeProcess(1, start: 10)], .gpu)
        for used in [1.5, 2] {
            mac.set([(10, 1, used)], after: 1)
            XCTAssertEqual(book.fill([fakeProcess(1, start: 99)], .gpu).first?.gpu, .refused)
        }
        mac.set([(11, 1, 3)], after: 1)
        XCTAssertEqual(book.fill([fakeProcess(1, start: 99)], .gpu).first?.gpu.value?.seconds, 3, "its own connection")
        mac.set([(11, 1, 3), (12, 77, 9)], after: 1)
        XCTAssertEqual(book.fill([fakeProcess(1, start: 99)], .gpu).map(\.gpu.value?.seconds), [3], "77 is not in the list")
    }

    func testNotToldIsNotZero() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([], gpus: 0)
        XCTAssertEqual(book.fill(two, .gpu).map(\.gpu), [.missing, .missing], "no accelerator")
        mac.set([(10, 1, nil), (11, 2, nil)])
        XCTAssertEqual(book.fill(two, .gpu).map(\.gpu), [.missing, .missing], "no AppUsage at all")
        mac.set([(10, 1, nil), (11, 2, 1)])
        XCTAssertEqual(book.fill(two, .gpu).map(\.gpu), [.refused, .given(ProcessGPU(clients: 1, seconds: 1, share: nil))])
        mac.set(nil as GPUClients?, after: 1)
        XCTAssertEqual(book.fill(two, .gpu).map(\.gpu), [.late, .late], "the list had holes")
        mac.set([(11, 2, 2)], after: 1)
        XCTAssertEqual(share(book.fill(two, .gpu).last), 0.5, accuracy: 1e-9, "compared with the last one that was whole")
        XCTAssertEqual(book.fill(two, []).map(\.gpu), [.notAsked, .notAsked])
    }

    func testHiddenOrClosedNothingIsRead() {
        let mac = FakeGPU(), book = mac.book()
        mac.set([(10, 1, 1)])
        _ = book.fill(two, .gpu)
        mac.set([(10, 1, 2)], after: 2)
        _ = book.fill(two, [.task, .cpuTotal])
        XCTAssertEqual(mac.reads, 1)
        mac.set([(10, 1, 3)], after: 2)
        XCTAssertEqual(share(book.fill(two, .gpu).first), -1, "no share over the hidden time")
        mac.set([(10, 1, 3.5)], after: 1)
        XCTAssertEqual(share(book.fill(two, .gpu).first), 0.5, accuracy: 1e-9)
        book.close()
        XCTAssertEqual(book.fill(two, .gpu).map(\.gpu), [.notAsked, .notAsked])
        XCTAssertEqual(mac.reads, 3)
    }

    func testWhatTheRegistrySays() {
        func time(_ usage: Any?) -> UInt64? { GPUClient(id: 1, creator: "pid 5, tool", usage: usage)?.nanoseconds }
        let one: [String: Any] = ["API": "Metal", "accumulatedGPUTime": 7, "lastSubmittedTime": 9]
        XCTAssertEqual(time([one, ["API": "GL", "accumulatedGPUTime": 5]]), 12)
        XCTAssertEqual(time([Any]()), 0, "empty: it has done no work")
        for (what, usage) in [("none", nil), ("text", "x"), ("a dictionary", one), ("no time", [one, ["API": "Metal"]]), ("a text for a time", [["accumulatedGPUTime": "7"]]),
                              ("below 0", [["accumulatedGPUTime": -7]]), ("not whole", [["accumulatedGPUTime": 7.5]]), ("other things", [1, 2]),
                              ("too much", [["accumulatedGPUTime": UInt64.max], ["accumulatedGPUTime": 1]])] as [(String, Any?)] {
            XCTAssertTrue(time(usage) == nil, what)
        }
        XCTAssertEqual(GPUClient(id: 1, creator: "pid 812, a, b", usage: nil)?.pid, 812)
        for creator in [nil, 5, "", "pid", "pid , tool", "tool", "pid 99999999999, tool"] as [Any?] {
            XCTAssertTrue(GPUClient(id: 1, creator: creator, usage: [one]) == nil, "\(String(describing: creator))")
        }
    }

    func testTheTotalIsTheSumOfWhatIsKnown() {
        func row(_ pid: Int32, _ use: ProcessAnswer<ProcessGPU>) -> ProcessRow { var row = fakeProcess(pid); row.gpu = use; return row }
        func use(_ share: Double?) -> ProcessAnswer<ProcessGPU> { .given(ProcessGPU(clients: 1, seconds: 1, share: share)) }
        XCTAssertEqual(ProcessGPU.total([row(1, use(0.25)), row(2, use(0.5)), row(2, use(0.5)), row(3, use(nil)), row(4, .refused)]), 0.75, "each once")
        XCTAssertEqual(ProcessGPU.total([row(1, use(0.75)), row(2, use(0.5))]), 1)
        XCTAssertEqual(ProcessGPU.total([row(1, .given(.unused))]), 0, "nobody uses it")
        XCTAssertTrue(ProcessGPU.total([row(1, .given(.unused)), row(2, use(nil))]) == nil, "a first reading")
        XCTAssertTrue(ProcessGPU.total([row(1, .missing), row(2, .notAsked)]) == nil)
        XCTAssertTrue(ProcessGPU.total([]) == nil)
    }

    /// This Mac's own registry: sane, or nothing. A virtual one may have no accelerator.
    func testThisMac() async throws {
        var table = ProcessTable()
        let book = ProcessGPUBook()
        for round in 0..<2 {
            if round > 0 { try await Task.sleep(for: .milliseconds(500)) }
            let rows = book.fill(try XCTUnwrap(table.read([])), .gpu)
            XCTAssertFalse(rows.isEmpty)
            for row in rows {
                XCTAssertTrue(row.gpu != ProcessAnswer<ProcessGPU>.notAsked)
                guard let use = row.gpu.value else { continue }
                XCTAssertTrue(use.seconds.isFinite && use.seconds >= 0 && use.clients >= 0)
                if let share = use.share { XCTAssertTrue((0...1).contains(share), "\(share)") }
            }
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), all = GPUClients.live()
            print("GPU: \(all?.accelerators ?? -1) accelerators, \(all?.clients.count ?? -1) clients, told \(all?.isTold ?? false), one reading "
                  + "\(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6) ms, all programs \(ProcessGPU.total(rows) ?? -1)")
        }
    }
}

/// #3116: the columns, in the model of the window.
@MainActor
final class ProcessGPUColumnTests: XCTestCase {
    private func row(_ pid: Int32, _ use: ProcessAnswer<ProcessGPU>) -> ProcessRow { var row = fakeProcess(pid); row.gpu = use; return row }
    private func use(_ share: Double?, _ seconds: Double = 1) -> ProcessAnswer<ProcessGPU> { .given(ProcessGPU(clients: 1, seconds: seconds, share: share)) }

    func testTextAndWhyThereIsNone() {
        func content(_ use: ProcessAnswer<ProcessGPU>, _ column: ProcessColumn = .gpu) -> [String?] {
            let cell = ProcessCellContent(FlatRow(row: row(1, use), depth: 0, hasChildren: false, isOpen: false), column)
            return [cell.text, cell.hint]
        }
        XCTAssertEqual(content(use(0.0423)).first, "4.23%")
        XCTAssertEqual(content(.given(.unused)).first, "0.00%")
        XCTAssertEqual(content(use(1)).first, "100.00%")
        XCTAssertEqual(content(use(nil)), [ProcessCellContent.dash, ProcessColumnSpec.tooEarly])
        XCTAssertEqual(content(.missing), [ProcessCellContent.dash, ProcessColumnSpec.noGPU])
        XCTAssertEqual(content(.refused, .gpuTime), [ProcessCellContent.dash, ProcessColumnSpec.refusedGPU])
        XCTAssertEqual(content(.late), [ProcessCellContent.dash, ProcessColumnSpec.notComing])
        XCTAssertEqual(content(use(nil, 75.5), .gpuTime).first, "1:15.50", "told at the first reading")
    }

    func testADashIsLastBothWays() {
        let rows = [row(1, .refused), row(2, use(0.1)), row(3, .given(.unused)), row(4, use(0.4)), row(5, use(nil))]
        for column in [ProcessColumn.gpu, .gpuHistory] {
            XCTAssertEqual(column.spec.sorted(rows, false).prefix(3).map(\.id.pid), [4, 2, 3])
            XCTAssertEqual(column.spec.sorted(rows, true).prefix(3).map(\.id.pid), [3, 2, 4])
        }
    }

    func testItIsReadOnlyWhileItCanBeSeen() async {
        let mac = FakeGPU(), feed = ProcessFeed([fakeProcess(1), fakeProcess(2)])
        mac.set([(10, 1, 1), (11, 2, 1)])
        let model = feed.model(columns: ProcessColumn.texts, gpu: mac.book())
        /// `change` starts a reading; it is over when the model waits again.
        func reading(_ what: String, _ change: () -> Void) async {
            let waits = feed.waits.count
            change()
            await eventually(what) { feed.waits.count == waits + 1 }
        }
        await reading("first") { model.start() }
        XCTAssertEqual(mac.reads, 0, "no column of it")
        XCTAssertTrue(model.totals.gpu == nil)
        for (n, column) in [ProcessColumn.gpu, .gpuTime, .gpuHistory].enumerated() {
            await reading("\(column) is shown") { model.setShown(column, true) }
            XCTAssertEqual(mac.reads, n + 1, "\(column) is shown: read at once")
            model.setShown(column, false)
            await reading("\(column) is hidden") { feed.go() }
            XCTAssertEqual(mac.reads, n + 1, "\(column) is hidden")
        }
        mac.set([(10, 1, 2), (11, 2, 2)], after: 2)
        await reading("shown again") { model.setShown(.gpu, true) }
        XCTAssertTrue(model.totals.gpu == nil, "no rate over the hidden time")
        mac.set([(10, 1, 2.25), (11, 2, 2.5)], after: 1)
        await reading("next") { feed.go() }
        XCTAssertEqual(model.totals.gpu ?? -1, 0.75, accuracy: 1e-9)
        XCTAssertEqual(ProcessColumn.gpu.spec.total?(model.totals), "75.00%")
        XCTAssertEqual(model.rows.compactMap(\.row.gpu.value?.share).max() ?? -1, 0.5, accuracy: 1e-9)

        let reads = mac.reads
        model.togglePause()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(mac.reads, reads, "paused")
        await reading("goes on") { model.togglePause() }
        XCTAssertEqual(mac.reads, reads + 1)
        model.isCovered = true
        await reading("covered, the list goes on") { feed.go() }
        XCTAssertEqual(mac.reads, reads + 1, "covered")
        model.alsoReads = { .gpu }
        await reading("the window of a program is seen") { feed.go() }
        XCTAssertEqual(mac.reads, reads + 2)
        model.stop()
        XCTAssertEqual(mac.reads, reads + 2)
    }

    /// The window of one program asks through the list, only while its page with the GPU can be seen.
    func testTheListReadsForTheWindowOfAProgram() async throws {
        let mac = FakeGPU(), feed = ProcessFeed([fakeProcess(1)]), w = ProcessInspectorWindow(), fake = DetailFake()
        mac.set([(10, 1, 1)])
        w.present = { _ in }; w.rememberFrame = { _ in }; w.isCovered = { _ in false }
        w.makeModel = { feed.model(columns: [.name], gpu: mac.book()) }
        w.details.present = { _ in }; w.details.rememberFrame = { _, _ in }; w.details.keepFrame = { _ in }; w.details.isCovered = { _ in false }
        w.details.makeModel = { row, reading in
            ProcessDetailModel(row: row, reading: reading, source: fake.source, icon: { _, _ in nil },
                               signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }),
                               isFed: { true }, history: w.details.history, pause: { _ in try await fake.wait() },
                               ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
        }
        w.extLive = true
        defer { w.extLive = false }
        w.show()
        await eventually("first") { feed.waits.count == 1 }
        XCTAssertTrue(w.details.open(fakeProcess(1), [fakeProcess(1)]) == nil)
        let detail = try XCTUnwrap(w.details.model(fakeProcess(1).id))
        feed.go()
        await eventually("second") { feed.waits.count == 2 }
        XCTAssertEqual(mac.reads, 0, "its first page has no GPU")
        mac.set([(10, 1, 1)], after: 1)
        for page in [ProcessPage.statistics, .performance] {
            detail.turn(to: page)
            // The page's first look goes beside the main thread; late, it would be counted as the reading's.
            if page == .statistics { await eventually("the first look") { mac.reads == 1 } }
            mac.set([(10, 1, 2)], after: 1)
            let reads = mac.reads, waits = feed.waits.count
            feed.go()
            await eventually("\(page)") { feed.waits.count == waits + 1 }
            XCTAssertEqual(mac.reads, reads + 1, "\(page)")
        }
        XCTAssertEqual(w.details.history.newest(fakeProcess(1).id).last.map { $0.gpu == nil }, false, "it has a past")
    }

    func testTheGraphHasItsPast() {
        let history = ProcessHistory(start: Date(timeIntervalSince1970: 0)), id = fakeProcess(1).id
        for n in 0..<600 { history.take([row(1, n == 599 ? .refused : use(Double(n) / 1_000))], at: Date(timeIntervalSince1970: Double(n))) }
        let samples = history.newest(id)
        XCTAssertEqual(samples.count, 512)
        XCTAssertTrue(samples.last.map { $0.gpu == nil && $0.cpu != nil } ?? false, "a gap, not a 0")
        XCTAssertEqual(samples.dropLast().last?.gpu ?? 0, 0.598, accuracy: 1e-6)
        XCTAssertEqual(history.points(id, 2, .gpu).first?.all ?? 0, 0.598, accuracy: 1e-6)
        XCTAssertEqual(ProcessGraphKind.gpu.words(now: "4.00%", Array(samples.prefix(2))), "GPU now 4.00%, highest 8.90% in the last 1 s")
        XCTAssertEqual(ProcessGraphKind.gpu.upper, .graphics, "as in System Information")
        XCTAssertTrue(ProcessGraphKind.gpu.lower == nil)

        // macOS refuses the numbers of another user's program, but not its GPU.
        var other = fakeProcess(2, cpu: nil)
        other.gpu = use(0.5)
        history.take([other], at: Date(timeIntervalSince1970: 600))
        XCTAssertEqual(history.newest(other.id).last?.gpu, 0.5)
        let bars = ProcessGraphBar.bars([ProcessPoint(all: 0.5, part: 0)], .gpu, ProcessTotals(), size: CGSize(width: 40, height: 20), cores: 10)
        XCTAssertEqual(bars.last?.height, 10, "of the whole GPU, not of the cores")
    }

    func testThePagesOfAProgram() {
        var all = ProcessStatistics()
        all.take(row(1, use(0.4, 3)))
        all.take(row(1, use(0.1, 4)))
        func text(_ id: ProcessStatistic) -> String? { all.lines([]).first { $0.id == id }.flatMap { ProcessStatisticColumn.value.text($0) } }
        XCTAssertEqual([text(.gpu), text(.gpuPeak), text(.gpuTime)], ["10.00%", "40.00%", "0:04.00"])
        all.take(row(1, .missing))
        XCTAssertEqual(all.lines([]).first { $0.id == .gpu }?.why, ProcessColumnSpec.noGPU)
        XCTAssertEqual(text(.gpuPeak), "40.00%", "it was that high")
        XCTAssertEqual(ProcessStatistic.allCases.filter { $0.group == .gpu }, [.gpu, .gpuPeak, .gpuTime])

        let sample = ProcessSample(time: Date(timeIntervalSince1970: 0), gpu: 0.25)
        let page = ProcessPerformance([sample], newest: 1, row: row(1, use(0.25)))
        XCTAssertEqual(page.gpu.samples.map(\.first), [0.25])
        XCTAssertEqual(page.gpu.corner, "25.0%")
        XCTAssertEqual(ProcessPerformance([], newest: 0, row: row(1, .missing)).gpu.corner, ProcessColumnSpec.noGPU)
        var other = fakeProcess(2, cpu: nil)
        other.gpu = use(0.5)
        XCTAssertEqual(ProcessPerformance([], newest: 0, row: other).gpu.corner, "50.0%", "told where the others are refused")
    }

    func testTheHeaderSaysWhatItIs() async throws {
        let feed = ProcessFeed([fakeProcess(1)]), w = ProcessInspectorWindow()
        w.present = { _ in }; w.rememberFrame = { _ in }; w.isCovered = { _ in false }
        w.makeModel = { feed.model(columns: [.name, .gpu, .gpuTime, .gpuHistory]) }
        w.extLive = true
        defer { w.extLive = false }
        w.show()
        await eventually("first") { feed.waits.count == 1 }
        func find(_ view: NSView?) -> ProcessNSTableView? { (view as? ProcessNSTableView) ?? view?.subviews.lazy.compactMap { find($0) }.first }
        let table = try XCTUnwrap(find(w.window?.contentView))
        func column(_ id: ProcessColumn) -> NSTableColumn? { table.tableColumn(withIdentifier: .init(id.rawValue)) }
        XCTAssertEqual(column(.gpu)?.headerToolTip, "GPU, all programs together not known\n" + ProcessColumnSpec.aboutGPU)
        XCTAssertEqual(column(.gpuTime)?.headerToolTip, "GPU time of the open connections\n" + ProcessColumnSpec.aboutGPUTime)
        XCTAssertEqual(column(.gpuHistory)?.headerToolTip, ProcessColumnSpec.aboutGPU)
        XCTAssertEqual(column(.gpuTime)?.headerCell.accessibilityHelp(), ProcessColumnSpec.aboutGPUTime)
    }

    /// The live source of a program's own window: only for a page that shows it.
    func testTheWindowOfAProgramReadsForItself() async throws {
        let shown = FakeAsked(), fake = DetailFake(), seen = fakeProcess(1)
        fake.look = .there(seen, parent: nil)
        var source = fake.source
        source.gpu = { look, isShown in
            shown.add(isShown)
            guard isShown, case .there(var row, let parent) = look else { return look }
            row.gpu = .given(ProcessGPU(clients: 1, seconds: 2, share: 0.5))
            return .there(row, parent: parent)
        }
        let model = ProcessDetailModel(row: seen, reading: [seen], source: source, icon: { _, _ in nil },
                                       signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }),
                                       isFed: { false }, page: .general, history: ProcessHistory(start: Date()), layout: ProcessStatisticsLayout(),
                                       keepLayout: { _ in }, now: { Date() }, pause: { _ in try await fake.wait() },
                                       ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
        model.start()
        defer { model.stop() }
        XCTAssertFalse(model.showsGPU, "General has no GPU")
        await eventually("waits") { fake.waits == 1 }
        fake.go()
        await eventually("read") { shown.all.count >= 1 && fake.waits == 2 }
        XCTAssertFalse(shown.all.contains(true))
        model.turn(to: .statistics)
        XCTAssertTrue(model.showsGPU)
        fake.go()
        await eventually("with the GPU") { shown.all.last == true && model.state.row.gpu.value?.share == 0.5 }
        model.isCovered = true
        XCTAssertFalse(model.showsGPU)
    }
}
