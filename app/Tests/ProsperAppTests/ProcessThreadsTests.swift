import AppKit
import Darwin
import ProsperClipboard
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

private func thread(_ id: UInt64, _ name: String = "", _ state: ProcessThread.State = .waiting, cpu: Double = 0, system: Double = 0, priority: Int = 31) -> ProcessThread {
    ProcessThread(id: id, name: name, state: state, priority: priority, basePriority: 20, userSeconds: cpu, systemSeconds: system)
}
private func reading(_ threads: [ProcessThread], at time: Double, total: Int? = nil) -> ProcessThreadReading { ProcessThreadReading(threads, total: total, time: time) }

/// #3129: the calls and what is made of two readings.
final class ProcessThreadReadingTests: XCTestCase {
    private func info(_ state: Int32 = TH_STATE_WAITING, name: [UInt8] = []) -> proc_threadinfo {
        var info = proc_threadinfo()
        (info.pth_run_state, info.pth_curpri, info.pth_priority, info.pth_user_time, info.pth_system_time) = (state, 47, 31, 2_500_000_000, 500_000_000)
        withUnsafeMutableBytes(of: &info.pth_name) { $0.copyBytes(from: name.prefix($0.count)) }
        return info
    }
    private func calls(_ list: [UInt64]?, count: Int? = nil, _ thread: @escaping @Sendable (UInt64) -> proc_threadinfo?) -> ProcessThreadCalls {
        ProcessThreadCalls(now: { 5 }, list: { _, room in list.map { Array($0.prefix(room)) } }, count: { _ in count }, thread: { _, id in thread(id) })
    }

    func testRatesOfTwoReadings() {
        var rates = ProcessThreadRates()
        rates.take(reading([thread(1, cpu: 1), thread(2, cpu: 9), thread(3, cpu: 5)], at: 10), longest: 5)
        XCTAssertEqual(rates.shares, [:], "a first reading has none")
        rates.take(reading([thread(1, cpu: 1.5, system: 0.5), thread(3, cpu: 1), thread(4, cpu: 7)], at: 12), longest: 5)
        XCTAssertEqual(rates.shares, [1: 0.5], "2 is gone, 3 is another one with the same number, 4 is new")
        rates.take(reading([thread(1, cpu: 2), thread(3, cpu: 9), thread(4, cpu: 7)], at: 14), longest: 5)
        XCTAssertEqual(rates.shares, [1: 0, 3: 1, 4: 0], "never more than one core")
        rates.take(reading([thread(1, cpu: 3)], at: 14.01), longest: 5)
        XCTAssertEqual(rates.shares[1], 0, "too soon: the one before stays")
        rates.take(reading([thread(1, cpu: 3)], at: 16), longest: 5)
        XCTAssertEqual(rates.shares, [1: 0.5], "against the reading at 14")
        rates.take(reading([thread(1, cpu: 4)], at: 3), longest: 5)
        XCTAssertEqual(rates.shares, [:], "the clock went back")
        rates.take(reading([thread(1, cpu: 5)], at: 5), longest: 5)
        XCTAssertEqual(rates.shares, [1: 0.5])
        rates.take(reading([thread(1, cpu: 9)], at: 11), longest: 5)
        XCTAssertEqual(rates.shares, [:], "a gap")
    }

    func testWhatTheKernelAnswers() throws {
        let info = info(), all = try XCTUnwrap(ProcessThreadReading.read(7, calls([4, 5, 6]) { $0 == 5 ? nil : info }))
        XCTAssertEqual(all.threads.map(\.id), [4, 6], "5 ended after the list was made")
        XCTAssertEqual([all.total, all.threads.first?.priority, all.threads.first?.basePriority], [2, 47, 31])
        XCTAssertEqual([all.threads.first?.userSeconds, all.threads.first?.systemSeconds, all.threads.first?.cpuSeconds, all.time], [2.5, 0.5, 3, 5])
        XCTAssertTrue(ProcessThreadReading.read(7, calls(nil) { _ in info }) == nil, "refused")
        XCTAssertTrue(ProcessThreadReading.read(7, calls([4, 5]) { _ in nil }) == nil, "not one of them answers: that is no empty list")
        XCTAssertEqual(ProcessThreadReading.read(7, calls([]) { _ in info })?.total, 0)

        let most = ProcessThreadReading.most
        for (there, count, total) in [(most, 9_000, most), (most + 1, 9_000, 9_000), (most + 1, nil, most + 1)] as [(Int, Int?, Int)] {
            let many = try XCTUnwrap(ProcessThreadReading.read(7, calls((0..<UInt64(there)).map { $0 }, count: count) { _ in info }))
            XCTAssertEqual([many.threads.count, many.total], [most, total])
        }
        XCTAssertEqual(ProcessThreadsState(reading([thread(1), thread(2, "", .running)], at: 0, total: 4_097)).status, "Showing 2 of \(4_097.formatted()) threads, 1 running")
    }

    func testStatesAndNames() {
        XCTAssertEqual([1, 2, 3, 4, 5, 9].map { ProcessThread.State($0) }, [.running, .stopped, .waiting, .undisturbed, .halted, .unknown(9)])
        let states = [ProcessThread.State.running, .waiting, .undisturbed, .stopped, .halted].map { ProcessThreadColumn.state($0) }
        XCTAssertEqual(states.map(\.text), ["Running", "Waiting", "Waiting, not to be disturbed", "Stopped", "Halted"])
        XCTAssertTrue(states.allSatisfy { $0.hint != nil && $0.order != .unknown })
        let odd = ProcessThreadColumn.state(.unknown(9))
        XCTAssertTrue(odd.text == ProcessCellContent.dash && odd.order == .unknown && odd.hint?.contains("9") == true)

        XCTAssertEqual(ProcessThread(id: 1, info(name: Array("render".utf8) + [0, 65])).name, "render", "up to its end")
        XCTAssertEqual(ProcessThread(id: 1, info(name: [UInt8](repeating: 65, count: 64))).name.count, 64, "without an end")
        XCTAssertEqual(ProcessThread(id: 1, info(name: [0xFF, 65])).name, "\u{FFFD}A")
        func name(_ text: String) -> PlainListCell { ProcessThreadColumn.name.cell(thread(1, text), share: nil) }
        XCTAssertEqual([name("a\n\u{202E}b").text, name("").text, name("\u{7}").text], ["a b", ProcessCellContent.dash, ProcessCellContent.dash])
        XCTAssertTrue(name("").hint != nil && ProcessThreadColumn.cpu.cell(thread(1), share: nil).hint == ProcessColumnSpec.tooEarly)
        XCTAssertEqual([ProcessThreadColumn.core, .cpu].map { $0.cell(thread(1), share: 1).text }, ["100.0%", ProcessFormat.percent(1 / ProcessFormat.cores)])
        XCTAssertEqual([ProcessThreadColumn.cpuTime, .userTime, .systemTime].map { $0.cell(thread(1, cpu: 61, system: 2), share: nil).text }, ["1:03.00", "1:01.00", "0:02.00"])
        let rows = ProcessThreadRows(reading([thread(5, "", .stopped), thread(6, "net", .running)], at: 0), ProcessThreadRates(), isColoured: true).rows
        XCTAssertEqual(rows.map(\.spoken), ["Thread 5, Stopped, CPU not known", "net, Running, CPU not known"])
        XCTAssertEqual(rows.map(\.kind), [.suspended, nil])
        XCTAssertEqual(ProcessThreadRows(reading([thread(5, "", .stopped)], at: 0), ProcessThreadRates(), isColoured: false).rows.map(\.kind), [nil])
    }

    /// The only row that asks macOS, and only about this process.
    func testTheThreadsOfThisProcess() throws {
        final class Seen: @unchecked Sendable { var id: UInt64 = 0, seconds = 0.0 }        // read after `ready`
        let seen = Seen(), ready = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        @Sendable func own() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
        let busy = Thread {
            pthread_setname_np("prosper row 3129")
            pthread_threadid_np(nil, &seen.id)
            while own() < 0.3 {}
            seen.seconds = own()
            ready.signal()
            done.wait()
        }
        busy.start()
        defer { done.signal() }
        XCTAssertEqual(ready.wait(timeout: .now() + 30), .success)
        let me = try ProcessDetailSource.record(getpid()).get().id, source = ProcessDetailSource.live { _, _ in nil }
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let answer = source.threads(me)
        let took = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6
        let all = try XCTUnwrap(answer.value), found = try XCTUnwrap(all.threads.first { $0.id == seen.id })
        print("THREADS live: \(all.threads.count) threads in \(took) ms; busy for \(seen.seconds) s, macOS says user \(found.userSeconds) s, system \(found.systemSeconds) s")
        XCTAssertEqual(found.name, "prosper row 3129")
        XCTAssertEqual(found.cpuSeconds, seen.seconds, accuracy: 0.05, "the unit is a nanosecond")
        XCTAssertEqual(all.total, all.threads.count)
        XCTAssertEqual(source.threads(ProcessIdentity(pid: getpid(), startSeconds: 1, startMicroseconds: 0)), .not(.ended), "another program with this number")
    }
}

/// #3129: the list by itself, with rows that are no threads.
@MainActor
final class ProcessPlainListTests: XCTestCase {
    private let columns = [PlainListColumn(id: "file", title: "File", hint: "A file.", width: 100, isWide: true),
                           PlainListColumn(id: "size", title: "Size", hint: "Its size.", width: 60, isRight: true),
                           PlainListColumn(id: "kind", title: "Kind", hint: "Its kind.", width: 60, isUsual: false)]
    private func row(_ id: String, _ file: String?, _ size: Double?, _ kind: String = "disk") -> PlainListRow {
        PlainListRow(id: id, cells: [file.map { PlainListCell($0) } ?? .init(unknown: "no name"), size.map { PlainListCell("\($0) MB", $0) } ?? .init(unknown: "no size"), PlainListCell(kind)],
                     spoken: file ?? "a file")
    }
    private var rows: [PlainListRow] { [row("1", "b.txt", 5), row("2", nil, 7), row("3", "\u{C4}pfel two", nil, "net"), row("4", "c", 5)] }
    private func ids(_ list: PlainList) -> [String] { list.visible.map(\.id) }

    func testSortAndTheThirdClick() {
        let list = PlainList(name: "files", columns: columns)
        list.show(rows)
        XCTAssertEqual(ids(list), ["1", "2", "3", "4"], "as they came")
        var seen: [[String]] = []
        for column in ["size", "file"] { for _ in 0..<3 { list.click(column); seen.append(ids(list)) } }
        XCTAssertEqual(seen, [["2", "1", "4", "3"], ["1", "4", "2", "3"], ["1", "2", "3", "4"], ["3", "1", "4", "2"], ["4", "1", "3", "2"], ["1", "2", "3", "4"]], "not known is last both ways")
        list.click("from-the-future")
        XCTAssertTrue(list.layout.sort == nil)

        let other = PlainList(name: "files", columns: columns, usual: .init(column: "size", ascending: false))
        other.show(rows)
        seen = [ids(other)]
        for column in ["size", "size", "file", "file", "file"] { other.click(column); seen.append(ids(other)) }
        XCTAssertEqual(seen, [["2", "1", "4", "3"], ["1", "4", "2", "3"], ["2", "1", "4", "3"], ["3", "1", "4", "2"], ["4", "1", "3", "2"], ["2", "1", "4", "3"]])
        XCTAssertEqual(PlainListCell("x", .nan).order, .unknown)
    }

    func testEveryColumnOfTheThreadsSorts() {
        let list = PlainList(name: "threads", columns: ProcessThreadColumn.all, usual: ProcessThreadColumn.usual)
        var rates = ProcessThreadRates()
        rates.take(reading([thread(1), thread(2), thread(3)], at: 0), longest: 5)
        rates.take(reading([thread(1, cpu: 1), thread(2, cpu: 2), thread(3)], at: 2), longest: 5)
        list.show(ProcessThreadRows(reading([thread(1, "b", .waiting, cpu: 1, system: 3, priority: 5), thread(2, "a", .running, cpu: 2, system: 1, priority: 9),
                                             thread(4, "", .unknown(8), priority: 7)], at: 2), rates, isColoured: true).rows)
        XCTAssertEqual(ids(list), ["2", "1", "4"], "the usual order: CPU")
        let expected: [ProcessThreadColumn: [String]] = [.number: ["4", "2", "1"], .cpu: ["1", "2", "4"], .core: ["2", "1", "4"], .name: ["2", "1", "4"], .start: ["2", "1", "4"], .state: ["2", "1", "4"],
                                                         .priority: ["2", "4", "1"], .basePriority: ["2", "1", "4"], .cpuTime: ["1", "2", "4"], .userTime: ["2", "1", "4"], .systemTime: ["1", "2", "4"]]
        for column in ProcessThreadColumn.allCases {
            list.set(sort: nil)
            list.click(column.rawValue)
            XCTAssertEqual(ids(list), expected[column], column.rawValue)
        }
    }

    func testTheFilterStaysOverAReading() {
        let list = PlainList(name: "files", columns: columns)
        list.show(rows)
        XCTAssertTrue(list.count == nil && !list.clearFilter())
        list.filter = "  "
        XCTAssertTrue(ids(list).count == 4 && list.count == nil, "only blanks are no filter")
        list.selection = ["1", "4"]
        list.filter = "NET apf"
        XCTAssertEqual(ids(list), ["3"], "all words, in any column, shown or not")
        XCTAssertEqual(list.count, "1 of 4")
        list.show(rows.dropFirst() + [row("5", "apfel", 1, "net")])
        XCTAssertEqual(ids(list), ["3", "5"])
        XCTAssertEqual(list.selection, ["4"], "hidden, not forgotten; 1 is gone")
        list.filter = "no size"
        XCTAssertEqual(ids(list), [], "a reason is no text of the row")
        XCTAssertTrue(list.clearFilter())
        XCTAssertEqual(ids(list).count, 4)
    }

    func testWhatIsKeptByName() {
        var kept: [PlainListLayout] = []
        let list = PlainList(name: "files", columns: columns) { kept.append($0) }
        list.toggle("size")
        list.toggle("file")
        XCTAssertEqual(list.shownColumns.map(\.id), ["file"], "the last one stays")
        list.toggle("kind")
        list.toggle("size")
        XCTAssertEqual(list.shownColumns.map(\.id), ["file", "size", "kind"], "each in its own place")
        list.move(to: ["kind", "file", "size"])
        list.widen("file", to: 220)
        list.click("size")
        XCTAssertEqual(kept.last.map { PlainListLayout(stored: $0.kept) }, list.layout)
        XCTAssertEqual(list.layout.widths, ["file": 220])
        let count = kept.count
        list.widen("file", to: 220)
        XCTAssertEqual(kept.count, count, "nothing new, nothing kept")
        list.toggle("size")
        XCTAssertTrue(list.layout.sort == nil, "not sorted by what is hidden")
        list.usualColumns()
        XCTAssertEqual(list.shownColumns.map(\.id), ["file", "size"])
        list.click("size")
        list.usualColumns()
        XCTAssertEqual(list.layout.sort?.column, "size", "it is still there")
        list.toggle("kind")
        list.click("kind")
        list.usualColumns()
        XCTAssertTrue(list.layout.sort == nil, "the usual columns do not have it")

        for damaged in [nil, 5, "x", ["shown": 3, "widths": [1.0], "sort": 9], ["shown": [1], "widths": ["file": -4.0, "size": "x", "kind": Double.nan], "ascending": true]] as [Any?] {
            XCTAssertEqual(PlainListLayout(stored: damaged), PlainListLayout())
        }
        var future = PlainListLayout(stored: ["shown": ["future", "kind", "kind"], "widths": ["future": 50.0], "sort": "future"])
        XCTAssertEqual(future.columns(of: columns).map(\.id), ["kind"])
        XCTAssertTrue(PlainList(name: "files", columns: columns, layout: future).sort == nil)
        future.shown = ["future"]
        XCTAssertEqual(future.columns(of: columns).map(\.id), ["file", "size"])

        let key = "processInspectorLists", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        Preferences.keepProcessInspectorList("threads", list.layout)
        Preferences.keepProcessInspectorList("files", future)
        XCTAssertEqual([Preferences.processInspectorList("threads"), Preferences.processInspectorList("files")], [list.layout, future])
        Preferences.defaults.set("damaged", forKey: key)
        XCTAssertEqual(Preferences.processInspectorList("files"), PlainListLayout())
    }
}

/// #3129: the page in its window. None is shown, no real process is read.
@MainActor
final class ProcessThreadsPageTests: XCTestCase {
    private final class ThreadFake: @unchecked Sendable {
        private let lock = NSLock()
        private var _answer = ProcessDetailAnswer<ProcessThreadReading>.given(ProcessThreadReading()), _held = false, _reads = 0
        var answer: ProcessDetailAnswer<ProcessThreadReading> { get { lock.withLock { _answer } } set { lock.withLock { _answer = newValue } } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        var reads: Int { lock.withLock { _reads } }
        func read() -> ProcessDetailAnswer<ProcessThreadReading> {
            lock.withLock { _reads += 1 }
            while held { usleep(1_000) }
            return answer
        }
    }

    @MainActor private final class Rig {
        let windows = ProcessDetailWindows(), fake = DetailFake(), threads = ThreadFake()
        let row = ProcessRow(id: ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: geteuid(), user: "example", state: .running, nice: 0,
                             name: "tool", path: "/opt/example/tool", numbers: nil, rates: nil, age: 100)
        var covered = false, page = ProcessPage.threads, layout = PlainListLayout(), off: Set<ProcessRowKind> = [], kept: [PlainListLayout] = []
        init() {
            fake.look = .there(row, parent: nil)
            windows.present = { _ in }
            windows.rememberFrame = { _, _ in }
            windows.keepFrame = { _ in }
            windows.isCovered = { [unowned self] _ in covered }
            windows.makeModel = { [unowned self] row, reading in
                let fake = fake, threads = threads
                var source = fake.source
                source.threads = { _ in threads.read() }
                return ProcessDetailModel(row: row, reading: reading, source: source, icon: { _, _ in nil },
                                          signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }), page: page,
                                          list: { [layout] _ in layout }, keepList: { [weak self] _, new in self?.kept.append(new) }, coloursOff: { [weak self] in self?.off ?? [] },
                                          pause: { _ in try await fake.wait() }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
            }
            windows.extLive = true
        }
        func done() {
            (fake.held, threads.held) = (false, false)
            windows.extLive = false
        }
    }

    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func settle(_ window: NSWindow) async {
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func opened(_ r: Rig, _ threads: [ProcessThread] = []) async throws -> (ProcessDetailModel, NSWindow) {
        r.threads.answer = .given(reading(threads, at: 0))
        XCTAssertTrue(r.windows.open(r.row) == nil)
        let model = try XCTUnwrap(r.windows.model(r.row.id)), window = try XCTUnwrap(r.windows.window(r.row.id))
        await eventually("it waits") { r.fake.waits >= 1 && !model.isAskingThreads }
        return (model, window)
    }
    /// The window's next reading.
    private func next(_ r: Rig, _ model: ProcessDetailModel, _ answer: ProcessDetailAnswer<ProcessThreadReading>? = nil) async {
        if let answer { r.threads.answer = answer }
        let waits = r.fake.waits
        r.fake.go()
        await eventually("the next reading") { (r.fake.waits == waits + 1 || model.ended != nil) && !model.isAskingThreads }
    }
    private func cover(_ r: Rig, _ window: NSWindow, _ isCovered: Bool) {
        r.covered = isCovered
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }

    /// #3361: at once, also during a pause, and also while a reading is out.
    func testAnOptionColoursTheRowsAnew() async throws {
        let r = rig(), (model, _) = try await opened(r, [thread(1), thread(2, "", .running)])
        func kinds() -> [ProcessRowKind?] { model.threads.rows.map(\.kind) }
        XCTAssertEqual(kinds(), [.waiting, .running], "both are usual")
        var reads = r.threads.reads
        model.threads.turn(ProcessThreadOption.highlightWaiting.rawValue)
        await eventually("one off") { kinds() == [nil, .running] && !model.isAskingThreads }
        XCTAssertEqual(r.threads.reads, reads + 1)
        r.threads.held = true
        model.threads.turn(ProcessThreadOption.highlightWaiting.rawValue)
        await eventually("asked") { r.threads.reads == reads + 2 }
        model.threads.turn(ProcessThreadOption.highlightRunning.rawValue)
        r.threads.held = false
        await eventually("the one that was out is not the last") { kinds() == [.waiting, nil] && !model.isAskingThreads }
        reads = r.threads.reads
        model.turn(to: .general)
        model.threads.turn(ProcessThreadOption.highlightRunning.rawValue)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(r.threads.reads, reads, "nobody sees it")
    }

    func testItReadsOnlyWhileItIsOnScreen() async throws {
        let r = rig()
        r.page = .general
        let (model, window) = try await opened(r, [thread(1, cpu: 1)])
        await next(r, model)
        XCTAssertEqual(r.threads.reads, 0, "another page")
        model.turn(to: .threads)
        await eventually("at once") { model.live.threads.status == "1 thread, 0 running" }
        await next(r, model, .given(reading([thread(1, cpu: 2), thread(2, "new", .running)], at: 2)))
        XCTAssertEqual(model.live.threads.status, "2 threads, 1 running")
        XCTAssertEqual(model.threads.rows.map { $0.cells.dropFirst(2).first?.text }, ["50.0%", ProcessCellContent.dash])
        var reads = r.threads.reads
        model.turn(to: .statistics)
        await next(r, model)
        XCTAssertEqual(r.threads.reads, reads)
        model.turn(to: .threads)
        await eventually("back") { r.threads.reads == reads + 1 && !model.isAskingThreads }
        await next(r, model, .given(reading([thread(1, cpu: 9)], at: 60)))
        XCTAssertEqual(model.threads.rows.first?.cells.dropFirst(2).first?.hint, ProcessColumnSpec.tooEarly, "no rate over a gap")
        reads = r.threads.reads
        cover(r, window, true)
        r.fake.go()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.threads.reads, reads, "covered")
        cover(r, window, false)
        await eventually("seen again") { r.threads.reads > reads && !model.isAskingThreads }   // or twice: the `go` from while it was covered is still there
        window.close()
        reads = r.threads.reads
        r.fake.go()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(r.threads.reads, reads, "closed")
    }

    func testClosedDuringAReading() async throws {
        let r = rig()
        r.threads.held = true
        XCTAssertTrue(r.windows.open(r.row) == nil)
        await eventually("it reads") { r.threads.reads == 1 }
        weak var model = r.windows.model(r.row.id)
        XCTAssertEqual(model?.live.threads.instead, "Reading the threads\u{2026}")
        r.windows.window(r.row.id)?.close()
        r.threads.held = false
        await eventually("no model is left") { model == nil }
    }

    func testRefusedNoneAndEnded() async throws {
        let r = rig(), (model, _) = try await opened(r)
        XCTAssertEqual([model.live.threads.instead, model.live.threads.status], ["There are no threads to display.", ""])
        await next(r, model, .not(.belongsTo("root")))
        XCTAssertEqual(model.live.threads.instead, "Not told: it belongs to root")
        await next(r, model, .given(reading([thread(1, "main")], at: 1)))
        await next(r, model, .not(.ended))
        XCTAssertEqual(model.threads.visible.map(\.id), ["1"])
        r.fake.look = .ended
        await next(r, model)
        XCTAssertTrue(model.ended != nil && model.live.threads.instead == nil)
        XCTAssertEqual(model.threads.visible.map(\.id), ["1"], "the last list stays")
        model.turn(to: .general)
        model.turn(to: .threads)
        XCTAssertEqual(model.threads.visible.map(\.id), ["1"])

        let other = rig()
        other.page = .general
        let (late, _) = try await opened(other)
        other.fake.look = .ended
        await next(other, late)
        late.turn(to: .threads)
        XCTAssertEqual(late.live.threads.instead, "Not known: it ended before this was read")
    }

    private func key(_ text: String, _ plain: String? = nil, code: UInt16, _ held: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                       charactersIgnoringModifiers: plain ?? text, isARepeat: false, keyCode: code))
    }

    func testTheSelectionStaysWithItsRowAndCopies() async throws {
        let r = rig(), all = [thread(1, "main", cpu: 1), thread(2, "net", .stopped), thread(3, "", .running)]
        let (model, window) = try await opened(r, all)
        await settle(window)
        let table = try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController), list = model.threads
        func chosen() -> [String] { table.selectedRowIndexes.compactMap { list.visible.indices.contains($0) ? list.visible[$0].id : nil } }
        func text(_ row: Int, _ column: Int) -> String? { (table.view(atColumn: column, row: row, makeIfNecessary: true) as? PlainListCellView)?.label.stringValue }
        XCTAssertEqual(table.tableColumns.map(\.headerCell.stringValue), ["TID", "CPU \u{2193}", "CPU (one core)", "Name", "Start function", "State", "Priority"])
        XCTAssertEqual((0..<3).map { text($0, 0) }, ["1", "2", "3"])
        XCTAssertEqual((0..<3).map { (table.rowView(atRow: $0, makeIfNecessary: true) as? ProcessRowView)?.kind }, [.waiting, .suspended, .running])
        table.selectRowIndexes([1], byExtendingSelection: false)
        XCTAssertEqual(list.selection, ["2"])
        await next(r, model, .given(reading([thread(1, "main", cpu: 1), thread(2, "net", .stopped, cpu: 1), thread(3, "", .running)], at: 2)))
        await settle(window)
        XCTAssertEqual([text(0, 0), chosen().first], ["2", "2"], "it went to the top, and its selection with it")
        XCTAssertEqual((table.rowView(atRow: 0, makeIfNecessary: true) as? ProcessRowView)?.kind, .suspended)
        let changed = controller.changedCells
        await next(r, model, .given(reading([thread(1, "main", cpu: 1), thread(2, "net", .stopped, cpu: 2), thread(3, "", .waiting)], at: 4)))
        await settle(window)
        XCTAssertEqual(controller.changedCells, changed + table.numberOfColumns, "only the row of 3, whose colour goes with its state")

        let header = try XCTUnwrap(table.tableColumns.first)
        controller.tableView(table, didClick: header)
        await settle(window)
        XCTAssertEqual([text(0, 0), chosen().first], ["3", "2"])
        XCTAssertEqual(r.kept.last?.sort, .init(column: "number", ascending: false))
        list.filter = "main"
        await settle(window)
        XCTAssertEqual([table.numberOfRows, chosen().count], [1, 0])
        await next(r, model)
        XCTAssertTrue(window.makeFirstResponder(nil))
        window.sendEvent(try key("\u{1B}", code: 53, []))
        await settle(window)
        XCTAssertEqual([list.filter, chosen().first], ["", "2"], "Escape empties the filter")
        XCTAssertEqual(r.windows.count, 1, "and the window stays")

        defer { Pasteboard.general.clearContents() }
        func copied() -> String? { Pasteboard.general.string(forType: .string) }
        XCTAssertTrue(window.makeFirstResponder(table))
        for plain in ["c", "\u{0446}"] {
            Pasteboard.general.clearContents()
            XCTAssertTrue(table.performKeyEquivalent(with: try key("c", plain, code: 8)))
            XCTAssertEqual(copied(), "2\t\(ProcessFormat.percent(0.5 / ProcessFormat.cores) ?? "")\t50.0%\tnet\t–\tStopped\t31", plain)
        }
        XCTAssertTrue(table.performKeyEquivalent(with: try key("a", code: 0)))
        XCTAssertEqual(list.selection, ["1", "2", "3"])
        let menu = controller.menu(row: 0, column: 5)
        XCTAssertEqual(menu.items.map(\.title), ["Stack\u{2026}", "", "Copy", "Copy \"State\"", "Copy All", "", "Sort By", "Columns", "", "Save\u{2026}"])
        (menu.items.dropFirst(3).first as? ProcessMenuItem)?.press()
        XCTAssertEqual(copied(), "Waiting\nStopped\nWaiting")
        (menu.items.dropFirst(4).first as? ProcessMenuItem)?.press()
        XCTAssertEqual(copied()?.split(separator: "\n").map { $0.split(separator: "\t").first }, ["TID", "3", "2", "1"])
        XCTAssertTrue(table.performKeyEquivalent(with: try key("f", code: 3)))
        XCTAssertTrue(window.firstResponder is NSTextView, "Command-F goes to the filter")
        window.sendEvent(try key("\u{1B}", code: 53, []))
        XCTAssertEqual(r.windows.count, 0, "nothing to empty: Escape closes")
    }

    /// #3151: for the eye: the name took the rest after another column was widened.
    func testPictureOfAWidenedColumn() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        let json = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions/theme-daylight/theme.json").standardized
        let store = ThemeStore(defaults: scratchDefaults("3151"), cacheDir: tempDir("3151-themes"))
        store.setAvailable([ThemeDescriptor(id: "light", title: "light", appearance: .light, extensionID: "test", jsonPath: json)])
        store.select(id: "light")
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        let r = rig(), (_, window) = try await opened(r, (1...14).map { thread($0, "worker \($0)", cpu: Double($0)) })
        window.contentView?.appearance = NSApp?.appearance
        await settle(window)
        let page = try XCTUnwrap(window.contentView), table = try XCTUnwrap(views(PlainListTable.self, in: page).first)
        table.tableColumns.first { $0.identifier.rawValue == "state" }?.width += 70
        await settle(window)
        let picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
        page.cacheDisplay(in: page.bounds, to: picture)
        try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("look-light-threads.png"))
    }

    func testColumnsAreShownMovedAndWidenedByTheTable() async throws {
        let r = rig()
        r.layout = PlainListLayout(stored: ["shown": ["name", "future", "number"], "widths": ["number": 90.0]])
        r.off = [.suspended]
        let (model, window) = try await opened(r, [thread(1, "main", .stopped)])
        await settle(window)
        let table = try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
        func ids() -> [String] { table.tableColumns.map(\.identifier.rawValue) }
        XCTAssertEqual(ids(), ["name", "number"])
        XCTAssertEqual(table.tableColumns.last?.width, sz(90).rounded())
        XCTAssertTrue((table.rowView(atRow: 0, makeIfNecessary: true) as? ProcessRowView)?.kind == nil, "row colours are off")
        let menu = controller.columnMenu()
        XCTAssertEqual(menu.items.map(\.title), ProcessThreadColumn.all.map(\.title) + ["", "Column Sets", "Usual Columns"])
        XCTAssertEqual(menu.items.filter { $0.state == .on }.map(\.title), ["TID", "Name"])
        (menu.items.first { $0.title == "State" } as? ProcessMenuItem)?.press()
        await settle(window)
        XCTAssertEqual(ids(), ["name", "state", "number"])
        XCTAssertEqual((table.view(atColumn: 1, row: 0, makeIfNecessary: true) as? PlainListCellView)?.label.stringValue, "Stopped")
        table.moveColumn(2, toColumn: 0)
        XCTAssertEqual(r.kept.last?.shown, ["number", "name", "state"])
        table.tableColumns.last?.width = 200
        XCTAssertEqual(r.kept.last?.widths["state"] ?? 0, Double(200 / ThemeRuntime.scale), accuracy: 0.01)
        XCTAssertEqual(r.kept.last?.widths.count, 2, "the width of the name was not chosen by the person")
        (controller.columnMenu().items.last as? ProcessMenuItem)?.press()
        XCTAssertEqual(ids(), model.threads.columns.filter(\.isUsual).map(\.id))
        XCTAssertTrue(table.tableColumns.allSatisfy { $0.headerToolTip != nil })
    }

    func testNothingIsCutAtTheSmallestAndANewThemeIsTaken() async throws {
        let scale = ThemeRuntime.scale, palette = ThemeRuntime.palette
        defer { (ThemeRuntime.scale, ThemeRuntime.palette) = (scale, palette) }
        for (size, still) in [(0.85, true), (1, false), (1.5, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            let r = rig(), names = (0..<60).map { thread(9_884_965_829 + $0, "com.apple.NSURLConn", .undisturbed, cpu: 1, priority: 127) }
            let (model, window) = try await opened(r, names)
            window.contentView = NSHostingView(rootView: ProcessDetailView(model: model).environment(\._accessibilityReduceMotion, still))
            await next(r, model, .given(reading(names.map { var one = $0; one.userSeconds = 3; return one }, at: 2)))
            for smallest in [false, true] {
                if smallest { window.setContentSize(ProcessDetailWindows.contentMinSize(scale: size)) }
                await settle(window)
                let table = try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
                let all = table.tableColumns.map(\.width).reduce(0, +)
                // #3361: with Start function beside Priority the smallest window scrolls sideways; the usual one does not.
                if smallest { XCTAssertGreaterThan(all, clip.bounds.width) } else { XCTAssertEqual(all, clip.bounds.width, accuracy: 1, "no horizontal scroller at \(size)") }
                XCTAssertGreaterThan(clip.bounds.height, sz(200))
                for column in 0..<table.numberOfColumns {
                    let cell = try XCTUnwrap(table.view(atColumn: column, row: 0, makeIfNecessary: true) as? PlainListCellView)
                    cell.layoutSubtreeIfNeeded()
                    if smallest, table.tableColumns[column].identifier.rawValue == ProcessThreadColumn.name.rawValue { continue }   // its least width: a long name is cut there
                    // A label as wide as its text to the point is drawn with an ellipsis.
                    XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width + 1, cell.label.frame.width, "\(cell.label.stringValue) at \(size)")
                    let c = table.tableColumns[column], title = ProcessHeaderCell.text(c.headerCell.stringValue, isOn: true).size().width
                    XCTAssertLessThanOrEqual(title, c.width - sz(12) + 0.5, "\(c.headerCell.stringValue) at \(size)")
                }
            }
            for column in ProcessThreadColumn.all {
                let title = ProcessHeaderCell.text(column.title + " \u{2193}", isOn: true).size().width
                XCTAssertLessThanOrEqual(title, sz(column.width) - sz(12), "\(column.title) with its arrow at \(size)")
            }
            let table = try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? PlainListCellView)
            table.selectRowIndexes([1], byExtendingSelection: false)
            ThemeRuntime.palette = try Self.theme("daylight")
            controller.look(at: -7)
            XCTAssertEqual(cell.label.textColor, NSColor(Neon.textPrimary))
            XCTAssertEqual(table.backgroundColor, NSColor(Neon.card))
            XCTAssertEqual(table.selectedRowIndexes, [1])
            ThemeRuntime.palette = palette
            r.done()
        }
    }
    static func theme(_ name: String) throws -> ThemePalette {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions/theme-\(name)/theme.json")
        return .resolve(try ThemeSpec.decode(Data(contentsOf: file)))
    }

    /// Printed: a reading of 300 threads, off the main thread and on it.
    func testTheCostOfThreeHundredThreads() async throws {
        let r = rig(), (model, window) = try await opened(r)
        await settle(window)
        let table = try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first), controller = try XCTUnwrap(table.delegate as? PlainListController)
        var rates = ProcessThreadRates(), made: [Double] = [], shown: [Double] = []
        func timed(_ run: () -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            run()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
        }
        for n in 0..<21 {
            let new = reading((0..<300).map { thread(UInt64($0), "worker \($0)", cpu: Double(n * ($0 * 37 % 100)) / 100) }, at: Double(n))
            var rows: ProcessThreadRows?
            made.append(timed { rates.take(new, longest: 5); rows = ProcessThreadRows(new, rates, isColoured: true) })
            shown.append(timed { model.threads.show(rows?.rows ?? []); controller.update() })
        }
        print("THREADS 300: made in \(ProcessStatisticLine.median(made) ?? 0) ms beside the main thread, shown in \(ProcessStatisticLine.median(shown) ?? 0) ms on it (medians of 21, debug build)")
        XCTAssertEqual(table.numberOfRows, 300)
        XCTAssertLessThan(ProcessStatisticLine.median(shown) ?? 0, 250)
    }
}
