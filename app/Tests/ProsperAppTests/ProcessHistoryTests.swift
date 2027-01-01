import AppKit
import Darwin
import ProsperClipboard
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3128: a made-up process with every number. `nil` rates: a first reading.
private func made(_ pid: Int32 = 7, start: Int = 10, name: String = "tool", user: UInt32 = geteuid(), state: ProcessState = .running, cpu: Double? = 0.5,
                  system: Double? = 0.1, memory: UInt64 = 40 << 20, peak: UInt64 = 60 << 20, read: Double = 0, write: Double = 0,
                  isRefused: Bool = false, age: Double? = 100, gpu: ProcessAnswer<ProcessGPU> = .notAsked,
                  network: ProcessRowNetwork = .notAsked) -> ProcessRow {
    ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: 1, userID: user, user: "example", state: state, nice: 0,
               name: name, path: "/opt/example/\(name)",
               numbers: isRefused ? nil : ProcessNumbers(cpuSeconds: 50, memory: memory, diskRead: 3 << 20, diskWritten: 1 << 20, systemSeconds: 10, peakMemory: peak,
                                                         residentMemory: 30 << 20, energy: 7_200, fastSeconds: 20, cycles: 9_000_000),
               rates: isRefused ? nil : cpu.map { ProcessRates(cpu: $0, diskRead: read, diskWritten: write, cpuSystem: system, wakeups: 3, memoryChange: 0, power: 0.2, instructionsPerCycle: 0) },
               age: age, gpu: gpu, network: network)
}
private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_000_000 + seconds) }

@MainActor
final class ProcessHistoryTests: XCTestCase {
    private let id = made().id
    private func history() -> ProcessHistory { ProcessHistory(start: at(0)) }

    func testFiveHundredAndTwelveAndNoMore() {
        let history = history()
        XCTAssertEqual(history.newest(id), [])
        for n in 0..<600 {
            history.take([made(memory: UInt64(n))], at: at(Double(n)))
            if n == 59 { XCTAssertLessThanOrEqual(history.bytes, 64 * MemoryLayout<PackedProcessSample>.stride, "a minute does not hold 512 places") }
        }
        XCTAssertEqual(history.newest(id).map(\.memory), (88..<600).map { Double($0) })
        XCTAssertEqual(history.newest(id).last?.time, at(599))
        XCTAssertEqual(history.taken(id), 600)
        XCTAssertEqual(history.newest(id, 3).map(\.memory), [597, 598, 599])
        XCTAssertEqual(history.newest(id, 0), [])
        XCTAssertEqual(history.bytes, 512 * MemoryLayout<PackedProcessSample>.stride)
    }

    func testTheSameNumberWithAnotherStartIsAnotherHistory() {
        let history = history(), next = made(start: 99, memory: 5)
        history.take([made(memory: 1)], at: at(0))
        history.take([next], at: at(1))
        XCTAssertEqual(history.newest(next.id).map(\.memory), [5])
        XCTAssertEqual(history.newest(id), [])
    }

    func testAnEndedOneIsFreedUnlessAWindowHoldsIt() {
        let history = history(), other = made(8)
        history.hold(id)
        history.hold(id)
        history.take([made(), other], at: at(0))
        history.take([made(state: .zombie)], at: at(1))
        XCTAssertEqual(history.newest(other.id), [], "freed")
        XCTAssertEqual(history.newest(id).count, 1, "held, and nothing more comes to it")
        history.release(id, isLast: false)
        XCTAssertEqual(history.newest(id).count, 1, "held once more")
        history.release(id, isLast: false)
        XCTAssertEqual(history.count, 0)
        history.release(id, isLast: true)       // too often: nothing

        history.take([made(), other], at: at(2))
        history.hold(id)
        history.release(id, isLast: false)
        XCTAssertEqual(history.count, 2, "it runs, and the main window goes on")
        history.hold(id)
        history.freeAllNotHeld()
        XCTAssertEqual(history.newest(other.id), [])
        XCTAssertEqual(history.newest(id).count, 1, "the main window closed")
        history.release(id, isLast: true)
        XCTAssertEqual(history.count, 0)

        history.take([made(), other], at: at(3))
        history.drop(allBut: [other])
        XCTAssertTrue(history.newest(id).isEmpty && history.newest(other.id).count == 1, "covered: nothing is kept, what ended goes")
    }

    func testALongWaitIsAGapInTime() {
        let history = history()
        history.take([made()], at: at(0))
        history.take([made()], at: at(5))
        XCTAssertEqual(history.newest(id).count, 2)
        history.take([made()], at: at(20))
        let after = history.newest(id)
        XCTAssertEqual(after.count, 4)
        XCTAssertEqual(after.dropFirst(2).first, ProcessSample(time: at(20)), "the gap")
        XCTAssertTrue(after.last?.cpu == nil && after.last?.memory != nil, "its rates are those of the gap")
        history.take([made()], at: at(3))       // the clock was set back
        XCTAssertEqual(history.newest(id).count, 6)
        history.take([made()], at: at(13), longest: ProcessHistory.longest(interval: .seconds(10)))
        XCTAssertEqual(history.newest(id).count, 7, "an interval of ten seconds is no gap")
        XCTAssertEqual(ProcessHistory.longest(interval: .milliseconds(500)), 5)
    }

    func testWhatIsNotKnownIsNeverZero() {
        let history = history()
        history.take([made(cpu: nil)], at: at(0))
        history.take([made(isRefused: true)], at: at(1))
        history.take([made(system: nil)], at: at(2))
        history.take([made(cpu: 0, system: 0, memory: 0)], at: at(3))
        let all = history.newest(id)
        XCTAssertTrue(all.first?.cpu == nil && all.first?.diskRead == nil && all.first?.memory == Double(40 << 20))
        XCTAssertEqual(all.dropFirst().first, ProcessSample(time: at(1)))
        XCTAssertTrue(all.dropFirst(2).first?.cpu == 0.5 && all.dropFirst(2).first?.cpuUser == nil)
        XCTAssertEqual(all.last, ProcessSample(time: at(3), cpu: 0, cpuSystem: 0, memory: 0, diskRead: 0, diskWrite: 0))
    }

    func testTheSmallNumbersAreRight() {
        for (cpu, system, read, write) in [(7.321, 1.234, 12_345_678.0, 3.0), (0.0004, 0.0004, 0, 900), (0.01, 0, 0, 0)] {
            let given = ProcessSample(time: at(86_400 * 30 + 0.25), cpu: cpu, cpuSystem: system, memory: 5_368_709_120, diskRead: read, diskWrite: write)
            let back = PackedProcessSample(given, since: at(0)).sample(since: at(0))
            XCTAssertEqual(back.time.timeIntervalSince(given.time), 0, accuracy: 0.01)
            XCTAssertEqual(back.memory, given.memory)
            for (a, b) in [(back.cpu, cpu), (back.cpuSystem, system), (back.cpuUser, cpu - system)] { XCTAssertEqual(a ?? -1, b, accuracy: 1e-4 * cpu) }
            for (a, b) in [(back.diskRead, read), (back.diskWrite, write)] { XCTAssertEqual(a ?? -1, b, accuracy: 1e-4 * max(read + write, 1)) }
        }
        let odd = PackedProcessSample(ProcessSample(time: .distantFuture, cpu: .nan, memory: -1, diskRead: .infinity, diskWrite: 1), since: at(0)).sample(since: at(0))
        XCTAssertTrue(odd.cpu == nil && odd.memory == nil && odd.disk == nil)
    }

    /// Printed; the limit on time is one only a mistake reaches.
    func testWhatThirteenHundredTake() {
        func inUse() -> Int {
            var all = malloc_statistics_t()
            malloc_zone_statistics(nil, &all)
            return all.size_in_use
        }
        let rows = (0..<1_300).map { made(Int32($0)) }, history = history(), before = inUse()
        var times: [Double] = []
        for n in 0..<520 {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            history.take(rows, at: at(Double(n)))
            times.append(Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6)
        }
        let taken = inUse() - before, median = ProcessStatisticLine.median(times) ?? 0
        print("HISTORY 1300 x 512: samples \(history.bytes) bytes, allocated \(taken) bytes; one reading \(median) ms (median of 520)")
        XCTAssertEqual(history.count, 1_300)
        XCTAssertLessThan(history.bytes, 16_500_000)
        XCTAssertLessThan(taken, 20_000_000, "16 MB alone; other threads of the run allocate too")
        XCTAssertLessThan(median, 100)
    }

    /// Without the reading before, the window's own readings would never have a rate.
    func testTheReaderOfOneProgramHasRates() {
        final class Clock: @unchecked Sendable { var now = 0.0 }        // one thread
        let clock = Clock(), keeper = ProcessLookKeeper(), id = id
        let record = ProcessRecord(id: id, parentPID: 7, userID: 501, state: .running, nice: 0, shortName: "tool")
        let source = ProcessSource(now: { clock.now }, list: { nil }, usage: { _ in ProcessUsage(cpuTicks: 0, memory: 1, diskRead: UInt64(clock.now * 100), diskWritten: 0) },
                                   path: { _ in nil }, userName: { _ in nil }, ports: { _ in 12 })
        func look() -> ProcessRow? {
            if case .there(let row, _) = ProcessDetailSource.look(id, record: { _ in .success(record) }, source: source, keeper: keeper) { row } else { nil }
        }
        XCTAssertTrue(look().map { $0.rates == nil && $0.ports == .given(12) } ?? false, "the first one")
        clock.now = 2
        XCTAssertEqual(look()?.rates?.diskRead, 100)
        clock.now = 60
        XCTAssertTrue(look().map { $0.rates == nil } ?? false, "a rate over a minute says nothing of now")
    }
}

final class ProcessStatisticsTests: XCTestCase {
    private func counts(_ switches: UInt64? = 100, threads: Int = 4, files: Int = 9) -> ProcessCounts {
        var task = ProcessTaskNumbers(threads: threads, running: 0, switches: switches, faults: 0, virtualSize: 1 << 30, pageIns: 0)
        task.priority = 31
        return ProcessCounts(task: .given(task), files: .given(files), ports: .given(1_234))
    }
    private func line(_ id: ProcessStatistic, _ lines: [ProcessStatisticLine]) throws -> ProcessStatisticLine { try XCTUnwrap(lines.first { $0.id == id }) }

    func testAverageAndMedian() throws {
        XCTAssertTrue(ProcessStatisticLine.average([]) == nil && ProcessStatisticLine.median([]) == nil)
        XCTAssertEqual([ProcessStatisticLine.average([3]), ProcessStatisticLine.median([3])], [3, 3])
        XCTAssertEqual([ProcessStatisticLine.average([10, 1, 2, 3]), ProcessStatisticLine.median([10, 1, 2, 3])], [4, 2.5])
        XCTAssertEqual(ProcessStatisticLine.median([9, 1, 2]), 2)
        var all = ProcessStatistics()
        all.take(made(cpu: 0.2))
        let samples = [ProcessSample(time: at(0), cpu: 0.2), ProcessSample(time: at(1)), ProcessSample(time: at(2), cpu: 0.4)]
        XCTAssertEqual(try line(.cpu, all.lines(samples)).average ?? 0, 0.3, accuracy: 1e-9, "a gap is not a 0")
        XCTAssertTrue(try line(.cpu, all.lines([])).average == nil)
    }

    func testFivePercentIsNotMoreThanFivePercent() {
        func side(_ value: Double, _ average: Double) -> ProcessStatisticLine.Side? { ProcessStatisticLine(id: .cpu, value: value, average: average).side }
        for average in [1, 100, 0.3, 12_345_678] {
            XCTAssertNil(side(average * 1.05, average))
            XCTAssertNil(side(average * 0.95, average))
            XCTAssertEqual(side(average * 1.0501, average), .above)
            XCTAssertEqual(side(average * 0.9499, average), .below)
        }
        XCTAssertNil(side(0, 0))
        XCTAssertEqual(side(-90, -100), .above)
        XCTAssertNil(ProcessStatisticLine(id: .cpu, average: 1).side)
    }

    func testZeroIsAValueAndUnknownSaysWhy() throws {
        var all = ProcessStatistics()
        XCTAssertTrue(all.isEmpty)
        XCTAssertTrue(all.lines([]).allSatisfy { $0.value == nil && $0.why == ProcessColumnSpec.tooEarly })
        all.take(made(cpu: 0, system: 0, gpu: .given(.unused), network: .given(ProcessNetwork(received: 0, sent: 0, rates: FlowRates(received: 0, sent: 0), since: at(0)))))
        all.take(counts(0, files: 0), at: at(0), longest: 5)
        let lines = all.lines([])
        XCTAssertEqual(lines.map(\.id), ProcessStatistic.allCases)
        XCTAssertEqual(ProcessStatisticColumn.value.text(try line(.cpu, lines)), "0.0%")
        XCTAssertEqual(ProcessStatisticColumn.value.text(try line(.openFiles, lines)), "0")
        XCTAssertEqual(ProcessStatisticColumn.value.text(try line(.ports, lines)), 1_234.formatted())
        XCTAssertEqual(ProcessStatisticCellContent(try line(.diskReadRate, lines), .value).text, "0 B/s")
        XCTAssertEqual(try line(.switchRate, lines).why, ProcessColumnSpec.tooEarly)
        for line in lines where line.id != .switchRate && line.id != .faultRate { XCTAssertTrue(ProcessStatisticColumn.value.text(line) != nil, "\(line.id)") }

        var other = ProcessStatistics()
        other.take(made(user: geteuid() + 1, isRefused: true, age: nil, network: .refused))
        other.take(ProcessCounts(task: .refused, files: .refused, ports: .refused), at: at(0), longest: 5)
        for line in other.lines([]) where line.id != .nice && line.id.group != .gpu {
            let cell = ProcessStatisticCellContent(line, .value)
            XCTAssertEqual([cell.text, cell.spoken], [ProcessCellContent.dash, "not known"], "\(line.id)")
            XCTAssertEqual(cell.hint, line.id == .runningTime ? ProcessColumnSpec.noStart : ProcessColumnSpec.refusedOther, "\(line.id)")
        }
        all.take(counts(nil), at: at(1), longest: 5)
        XCTAssertEqual(try line(.switches, all.lines([])).why, ProcessColumnSpec.full)
    }

    func testCountersKeepFiveHundredAndTwelveAndTheirRates() throws {
        var all = ProcessStatistics()
        all.take(made())
        for n in 0..<600 { all.take(counts(UInt64(n * 10), threads: n), at: at(Double(n)), longest: 5) }
        var lines = all.lines([])
        let threads = try line(.threads, lines)
        XCTAssertEqual([threads.min, threads.max, threads.average, threads.median], [0, 599, 343.5, 343.5], "of the last 512; the range since the opening")
        XCTAssertEqual(try line(.switchRate, lines).value, 10)
        all.take(counts(6_000), at: at(599.1), longest: 5)
        XCTAssertEqual(try line(.switchRate, all.lines([])).value, 10, "too soon to compare")
        all.take(counts(1), at: at(601), longest: 5)
        lines = all.lines([])
        XCTAssertTrue(try line(.switchRate, lines).value == nil, "the counter went back")
        all.take(counts(5_000), at: at(700), longest: 5)
        XCTAssertTrue(try line(.switchRate, all.lines([])).value == nil, "a gap")
    }

    func testOrderAndTheThirdClick() {
        typealias Sort = ProcessStatisticsLayout.Sort
        var layout = ProcessStatisticsLayout()
        let lines = [ProcessStatisticLine(id: .cpu, value: 1), .init(id: .cpuUser), .init(id: .cpuSystem, value: 3), .init(id: .cpuAverage, value: 1)]
        func ids(_ sort: Sort?) -> [ProcessStatistic] { layout.sort = sort; return layout.ordered(lines).map(\.id) }
        XCTAssertEqual(ids(nil), [.cpu, .cpuUser, .cpuSystem, .cpuAverage])
        let first = Sort.after(nil, click: .value), second = Sort.after(first, click: .value)
        XCTAssertEqual(ids(first), [.cpuSystem, .cpu, .cpuAverage, .cpuUser])
        XCTAssertEqual(ids(second), [.cpu, .cpuAverage, .cpuSystem, .cpuUser], "unknown is last both ways")
        XCTAssertNil(Sort.after(second, click: .value))
        XCTAssertEqual(Sort.after(first, click: .property), Sort(column: .property, ascending: true))
        XCTAssertEqual(ids(.init(column: .property, ascending: true)), [.cpuAverage, .cpuSystem, .cpuUser, .cpu], "by the names: CPU per Core is the last")
    }

    func testWhatIsKeptOfTheList() {
        var layout = ProcessStatisticsLayout()
        (layout.folded, layout.sort, layout.shares) = ([.disk], .init(column: .max, ascending: true), [0.4, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1])
        XCTAssertEqual(ProcessStatisticsLayout(stored: layout.kept), layout)
        for damaged in [nil, 5, "x", ["folded": 3, "sort": 9, "shares": [1.0]], ["folded": ["future", 1], "sort": "future", "shares": [0, 1, 1, 1, 1, 1, .nan]]] as [Any?] {
            XCTAssertEqual(ProcessStatisticsLayout(stored: damaged), ProcessStatisticsLayout())
        }
        // #3489: a layout of a version before this has no word of it, and the sum of the shares tells it.
        for (first, isWide) in [(0.4, false), (0.7, true)] {
            layout.shares[0] = first
            XCTAssertTrue(layout.kept["wide"] == nil)
            for damaged in [nil, "x", 5] as [Any?] {
                var stored = layout.kept
                stored["wide"] = damaged
                XCTAssertEqual(ProcessStatisticsLayout(stored: stored), layout)
                XCTAssertEqual(ProcessStatisticsLayout(stored: stored).isWide, isWide)
            }
            layout.wasWide = !isWide
            XCTAssertEqual(ProcessStatisticsLayout(stored: layout.kept), layout)
            XCTAssertEqual(ProcessStatisticsLayout(stored: layout.kept).isWide, !isWide)
            layout.wasWide = nil
        }
        XCTAssertEqual(ProcessStatisticsLayout(stored: ["shares": [1.0], "wide": true] as [String: Any]), ProcessStatisticsLayout(), "of no use without its shares")
        let least: [CGFloat] = [120, 60, 60, 60, 60, 60, 60]
        for width in [480, 545, 641, 1_203] as [CGFloat] {
            let widths = ProcessStatisticsLayout.widths(ProcessStatisticsLayout.usualShares, in: width, least: least)
            XCTAssertEqual(widths.reduce(0, +), width)
            XCTAssertTrue(zip(widths, least).allSatisfy { $0 >= $1 }, "\(widths)")
        }
        XCTAssertEqual(ProcessStatisticsLayout.widths(ProcessStatisticsLayout.usualShares, in: 100, least: least), least)
        XCTAssertEqual(ProcessStatisticsLayout.widths([1, 0.5, 0.1, 0.1, 0.1, 0.1, 0.1], in: 1_000, least: least).reduce(0, +), 2_000, "made wider by hand")
        let key = "processInspectorStatistics", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        Preferences.processInspectorStatistics = layout
        XCTAssertEqual(Preferences.processInspectorStatistics, layout)
    }

    func testTheScaleOfEachGraph() {
        func edges(_ samples: [ProcessSample], _ row: ProcessRow, width: CGFloat = 400) -> [String] {
            ProcessPerformance(samples, newest: samples.count, row: row).all.map { $0.edge(width: width) }
        }
        let calm = ProcessSample(time: at(0), cpu: 0.4, cpuSystem: 0.1, memory: Double(40 << 20), diskRead: 10, diskWrite: 5)
        let busy = ProcessSample(time: at(0), cpu: 3.4, cpuSystem: 0.4, memory: Double(70 << 20), diskRead: 3e6, diskWrite: 1e6)
        XCTAssertEqual(edges([calm], made()), ["100%", "60 MB", "1.0 MB/s", "1.0 MB/s", "100%"])
        XCTAssertEqual(edges([busy, calm], made()), ["500%", "70 MB", "5.0 MB/s", "1.0 MB/s", "100%"])
        XCTAssertEqual(edges([busy, calm, calm], made(), width: 4), ["100%", "70 MB", "1.0 MB/s", "1.0 MB/s", "100%"], "the visible peak")
        XCTAssertEqual(edges([], made(isRefused: true)), ["100%", "1 MB", "1.0 MB/s", "1.0 MB/s", "100%"])
        XCTAssertEqual(edges([calm], made(), width: -5).first, "100%")
        let all = ProcessPerformance([calm], newest: 1, row: made(cpu: 0.031, system: 0.01, read: 12_000, write: 3_000, gpu: .given(ProcessGPU(clients: 1, seconds: 2, share: 0.256)),
                                                                           network: .given(ProcessNetwork(received: 9, sent: 9, rates: FlowRates(received: 15_000, sent: 4_000), since: at(0)))))
        XCTAssertEqual(all.all.map(\.corner), ["3.1%  (system 1.0%, user 2.1%)", "40 MB", "Read 12 KB/s,  write 3 KB/s", "Receive 15 KB/s,  send 4 KB/s", "25.6%"])
        XCTAssertEqual(ProcessPerformance([], newest: 0, row: made(user: geteuid() + 1, isRefused: true)).cpu.corner, "Not told: it belongs to example")
        // #3575: a value, or why there is none: in the order of the graphs.
        func whys(_ row: ProcessRow) -> [Bool] { ProcessPerformance([calm], newest: 1, row: row).all.map(\.cornerSaysWhy) }
        XCTAssertEqual(all.all.map(\.cornerSaysWhy), [false, false, false, false, false])
        XCTAssertEqual(whys(made(isRefused: true)), [true, true, true, true, true])
        XCTAssertEqual(whys(made(cpu: nil)), [true, false, true, true, true], "before the second reading")
    }

    @MainActor func testBothColoursReadOnEveryTheme() throws {
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions")
        let themes = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("theme-") }
        XCTAssertGreaterThan(themes.count, 10)
        for theme in themes {
            ThemeRuntime.palette = .resolve(try ThemeSpec.decode(Data(contentsOf: theme.appendingPathComponent("theme.json"))))
            let look = ProcessStatisticsLook(generation: 0)
            for (color, ground) in [(look.above, Neon.card), (look.above, Neon.cardHi), (look.below, Neon.card), (look.below, Neon.cardHi)] {
                XCTAssertGreaterThanOrEqual(ThemeRuntime.contrastRatio(Color(nsColor: color), ground), 4.5, theme.lastPathComponent)
            }
        }
    }
}

/// #3128: both pages in the window of one program. None is shown; no real process is read.
@MainActor
final class ProcessPagesTests: XCTestCase {
    @MainActor final class Rig {
        let main = ProcessInspectorWindow(), feed: ProcessFeed, fake = DetailFake()
        var windows: ProcessDetailWindows { main.details }
        var covered = false, seconds = 0.0, page = ProcessPage.performance, layout = ProcessStatisticsLayout(), still = false
        var kept: [ProcessStatisticsLayout] = []
        init(_ rows: [ProcessRow]) {
            feed = ProcessFeed(rows)
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            main.makeModel = { [unowned self] in feed.model() }
            windows.present = { _ in }
            windows.rememberFrame = { _, _ in }
            windows.keepFrame = { _ in }
            windows.isCovered = { [unowned self] _ in covered }
            windows.now = { [unowned self] in at(seconds) }
            windows.makeModel = { [unowned self] row, reading in
                let fake = fake
                var source = fake.source
                source.counts = { _ in
                    while fake.held { usleep(1_000) }
                    return ProcessCounts(task: .given(ProcessTaskNumbers(threads: 4, running: 0, switches: 123_456_789, faults: 20, virtualSize: 1 << 32)), files: .given(9), ports: .given(15))
                }
                return ProcessDetailModel(row: row, reading: reading, source: source, icon: { _, _ in nil },
                                          signals: ProcessSignals(refusal: { _ in nil }, kill: { _, _, _ in "a test" }, start: { _ in nil }),
                                          isFed: { [weak self] in self?.windows.isFed() ?? false }, page: page, history: windows.history, layout: layout,
                                          keepLayout: { [weak self] in self?.kept.append($0) }, now: { [weak self] in at(self?.seconds ?? 0) },
                                          pause: { _ in try await fake.wait() }, ending: { _ in try await Task.sleep(for: .seconds(3_600)) })
            }
            main.extLive = true
        }
        func done() { main.extLive = false }
    }

    private func rig(_ rows: [ProcessRow] = [made()], page: ProcessPage = .performance) -> Rig {
        let r = Rig(rows)
        r.page = page
        addTeardownBlock { @MainActor in r.fake.held = false; r.done() }
        return r
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func settle(_ window: NSWindow) async {
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    /// The main window with one reading, and the window of the process.
    private func opened(_ r: Rig) async throws -> (ProcessDetailModel, NSWindow) {
        r.main.show()
        await eventually("first") { r.feed.waits.count >= 1 }
        XCTAssertTrue(r.windows.open(made(), [made()]) == nil)
        return (try XCTUnwrap(r.windows.model(made().id)), try XCTUnwrap(r.windows.window(made().id)))
    }
    private func read(_ r: Rig, _ rows: [ProcessRow]) async {
        let before = r.feed.waits.count
        r.seconds += 1
        r.feed.rows = rows
        r.feed.go()
        await eventually("the next reading") { r.feed.waits.count == before + 1 }
    }
    private func line(_ id: ProcessStatistic, _ model: ProcessDetailModel) -> ProcessStatisticLine? { model.live.lines.first { $0.id == id } }

    func testItOpensWithItsPastAndGoesOnByItself() async throws {
        let r = rig()
        for n in 0..<600 { r.windows.history.take([made(cpu: Double(n) / 1_000)], at: at(Double(n - 600))) }
        r.fake.look = .there(made(cpu: 0.9), parent: nil)
        let (model, window) = try await opened(r)
        XCTAssertEqual(model.live.performance.cpu.samples.count, 512, "full from the first moment")
        await settle(window)
        let graphs = views(ProcessGraphView.self, in: window.contentView)
        XCTAssertEqual(graphs.map(\.data.title), ["CPU per Core", "Memory", "Disk", "Network", "GPU"])
        XCTAssertEqual(graphs.first?.data.samples.count, 512)
        await read(r, [made(cpu: 0.7), made(8)])
        XCTAssertEqual(model.live.performance.cpu.newest, 602)
        XCTAssertEqual(r.windows.history.count, 2)
        await eventually("it waits") { r.fake.waits == 1 }

        r.main.window?.close()
        XCTAssertEqual(r.windows.history.count, 1, "only what a window holds")
        r.seconds += 2
        r.fake.go()
        await eventually("its own reading") { model.live.performance.cpu.newest == 603 }
        XCTAssertEqual(r.windows.history.newest(model.id, 1).first?.cpu ?? 0, 0.9, accuracy: 1e-6, "in the same history")
        await eventually("it waits again") { r.fake.waits == 2 }
        r.seconds += 60
        r.fake.go()
        await eventually("after a long wait") { model.live.performance.cpu.newest == 605 }
        XCTAssertEqual(model.live.performance.memory.samples.suffix(2).map { $0.first == nil }, [true, false], "a gap")
        window.close()
        XCTAssertEqual(r.windows.history.count, 0)
    }

    /// #3160: its rates go back to its own last look, and the main window read in between.
    func testAfterTheMainWindowReadTheFirstRateOfItsOwnIsAGap() async throws {
        let r = rig(), (model, _) = try await opened(r)
        r.fake.look = .there(made(cpu: 0.9), parent: nil)
        await eventually("it waits") { r.fake.waits == 1 }
        model.refreshNow()
        await eventually("its own look") { r.fake.count("look") == 1 && r.fake.waits == 2 }
        for _ in 0..<20 { await read(r, [made(cpu: 0.7)]) }
        XCTAssertEqual(r.windows.history.newest(model.id, 1).last?.cpu ?? 0, 0.7, accuracy: 1e-6)
        r.main.window?.close()
        let taken = r.windows.history.taken(model.id)
        func next() async -> ProcessSample? {
            let waits = r.fake.waits
            r.seconds += 2
            r.fake.go()
            await eventually("its next look") { r.fake.waits == waits + 1 }
            return r.windows.history.newest(model.id, 1).last
        }
        let first = await next()
        XCTAssertEqual(r.windows.history.taken(model.id), taken + 1)
        XCTAssertTrue(first != nil && first?.cpu == nil && first?.memory != nil, "22 s are no reading of now")
        let second = await next()
        XCTAssertEqual(second?.cpu ?? 0, 0.9, accuracy: 1e-6)
    }

    func testALookFinishedAfterTheMainWindowCameBackIsNotCounted() async throws {
        let r = rig(), (model, _) = try await opened(r)
        r.fake.look = .there(made(cpu: 0.9), parent: nil)
        await eventually("it waits") { r.fake.waits == 1 }
        r.main.window?.close()
        r.fake.held = true
        r.fake.go()
        await eventually("it reads") { r.fake.count("look") == 1 }
        let waits = r.feed.waits.count
        r.seconds += 1
        r.main.show()
        await eventually("the main window reads") { r.feed.waits.count == waits + 1 }
        let taken = r.windows.history.taken(model.id)
        XCTAssertEqual(taken, 2)
        r.fake.held = false
        await eventually("its look came") { r.fake.waits == 2 }
        XCTAssertEqual(r.windows.history.taken(model.id), taken)
    }

    func testBothPagesStayAsTheyWereAtTheEnd() async throws {
        for page in [ProcessPage.statistics, .performance] {
            let r = rig(page: page), (model, _) = try await opened(r)
            await eventually("counted at the opening") { page == .performance || self.line(.threads, model)?.value == 4 }
            await read(r, [made(cpu: 0.8)])
            await eventually("counted") { page == .performance || self.line(.switchRate, model)?.value == 0 }
            let (lines, graphs) = (model.live.lines, model.live.performance)
            await read(r, [made(9)])
            XCTAssertTrue(model.ended != nil)
            await read(r, [made(9)])
            XCTAssertEqual(model.live.lines, lines)
            XCTAssertEqual(model.live.performance, graphs)
            XCTAssertEqual(r.windows.history.taken(model.id), 2, "no more samples")
            model.turn(to: page == .statistics ? .performance : .statistics)
            XCTAssertEqual(model.live.performance.cpu.samples.count, 2, "the other page has its last values too")
            XCTAssertEqual(line(.cpu, model)?.value, 0.8)
            r.done()
        }
    }

    func testAnotherProgramInTheSameProcess() async throws {
        let r = rig(page: .statistics), (model, window) = try await opened(r)
        await read(r, [made(name: "next", cpu: nil)])
        XCTAssertEqual(window.title, "next (7)")
        XCTAssertTrue(line(.cpu, model)?.value == nil && line(.cpu, model)?.why == ProcessColumnSpec.tooEarly)
        XCTAssertEqual([line(.cpu, model)?.max, line(.cpu, model)?.average], [0.5, 0.5], "the process is the same")
    }

    func testMinAndMaxCountOnAnotherPageAndNotUnderACover() async throws {
        let r = rig(page: .statistics), (model, window) = try await opened(r)
        model.turn(to: .general)
        await read(r, [made(cpu: 0.9)])
        model.turn(to: .statistics)
        XCTAssertEqual([line(.cpu, model)?.min, line(.cpu, model)?.max], [0.5, 0.9])
        func cover(_ isCovered: Bool) {
            r.covered = isCovered
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        cover(true)
        await read(r, [made(cpu: 3)])
        XCTAssertEqual(line(.cpu, model)?.max, 0.9)
        cover(false)
        await read(r, [made(cpu: 0.1)])
        XCTAssertEqual([line(.cpu, model)?.min, line(.cpu, model)?.max], [0.1, 0.9])
        XCTAssertEqual(r.windows.history.taken(model.id), 4, "the main window saw all four")
    }

    /// The columns State, Threads, Switches and Faults make the list ask for one of the three calls only.
    func testWhatTheListDoesNotAskForIsAskedByTheWindow() async throws {
        var row = made()
        row.task = .given(ProcessTaskNumbers(threads: 5, running: 0, switches: 1, faults: 1, virtualSize: 1))
        let r = rig(page: .statistics), (model, _) = try await opened(r)
        await eventually("counted at the opening") { self.line(.openFiles, model)?.value == 9 }
        await read(r, [row])
        XCTAssertEqual(line(.openFiles, model)?.value, 9, "\(line(.openFiles, model)?.why ?? "")")
        XCTAssertEqual(line(.threads, model)?.value, 4, "both from its own call")
        XCTAssertEqual(line(.ports, model)?.value, 15)
        row.openFiles = .given(3)
        await read(r, [row])
        XCTAssertEqual([line(.openFiles, model)?.value, line(.ports, model)?.value], [9, 15], "the list has no ports: all from its own call")
        row.ports = .given(6)
        await read(r, [row])
        await eventually("all from the list") {
            self.line(.openFiles, model)?.value == 3 && self.line(.threads, model)?.value == 5 && self.line(.ports, model)?.value == 6
        }
    }

    func testACoveredMainWindowKeepsNothing() async throws {
        let r = rig([made(), made(8)]), (model, _) = try await opened(r)
        r.fake.look = .failed
        r.main.model?.isCovered = true
        await read(r, [made()])
        XCTAssertEqual(r.windows.history.taken(model.id), 1)
        XCTAssertEqual(r.windows.history.count, 1, "but what ended is freed")
    }

    func testClosedDuringAReading() async throws {
        let r = rig(page: .statistics)
        r.fake.held = true
        let (_, window) = try await opened(r)
        weak var model = r.windows.model(made().id)
        window.close()
        XCTAssertEqual(r.windows.history.count, 1, "the main window still has it")
        r.fake.held = false
        await eventually("no model is left") { model == nil }
    }

    func testTheListFoldsSortsAndCopies() async throws {
        let r = rig(page: .statistics)
        r.layout.folded = [.energy]
        let (model, window) = try await opened(r)
        await settle(window)
        let table = try XCTUnwrap(views(ProcessStatisticsTable.self, in: window.contentView).first)
        let controller = try XCTUnwrap(table.delegate as? ProcessStatisticsController)
        func titles() -> [String] {
            (0..<table.numberOfRows).compactMap { (table.item(atRow: $0) as? ProcessStatisticsController.Node).map { $0.statistic?.words.title ?? "# \($0.group.title)" } }
        }
        let usual = titles()
        XCTAssertEqual(usual.filter { $0.hasPrefix("#") }, ["# CPU", "# GPU", "# Memory", "# Disk", "# Network", "# Other", "# Energy"])
        XCTAssertEqual(usual.last, "# Energy", "folded as it was kept")
        XCTAssertEqual(Array(usual.prefix(4)), ["# CPU", "CPU per Core", "CPU (user)", "CPU (system)"])
        let rate = try XCTUnwrap(usual.firstIndex(of: "Switches per second"))
        XCTAssertEqual((table.view(atColumn: 1, row: rate, makeIfNecessary: true) as? ProcessStatisticCell)?.label.toolTip, ProcessColumnSpec.tooEarly)
        table.collapseItem(table.item(atRow: 0))
        XCTAssertEqual(r.kept.last?.folded, [.energy, .cpu])
        table.expandItem(table.item(atRow: 0))
        XCTAssertEqual(r.kept.last?.folded, [.energy])

        table.selectRowIndexes([1], byExtendingSelection: false)
        let value = try XCTUnwrap(table.tableColumns.dropFirst().first)
        controller.outlineView(table, didClick: value)
        XCTAssertEqual(r.kept.last?.sort, .init(column: .value, ascending: false))
        XCTAssertNotEqual(titles(), usual)
        XCTAssertEqual(titles().first, "# CPU", "a group stays in its place")
        XCTAssertEqual((table.item(atRow: table.selectedRow) as? ProcessStatisticsController.Node)?.statistic, .cpu, "the selection goes with its row")
        controller.outlineView(table, didClick: value)
        controller.outlineView(table, didClick: value)
        XCTAssertEqual(titles(), usual)
        XCTAssertTrue(model.layout.sort == nil)

        defer { Pasteboard.general.clearContents() }
        await read(r, [made(cpu: 1.5)])
        await settle(window)
        XCTAssertEqual(table.selectedRow, 1, "a reading leaves the selection alone")
        let cell = try XCTUnwrap(table.view(atColumn: 1, row: 1, makeIfNecessary: true) as? ProcessStatisticCell)
        XCTAssertEqual([cell.label.stringValue, cell.label.accessibilityLabel()], ["\u{25B2} 150.0%", "150.0%, above its average"])

        XCTAssertTrue(window.makeFirstResponder(table))
        for plain in ["c", "\u{0446}"] {      // the second: a Cyrillic layout
            Pasteboard.general.clearContents()
            let copy = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                                     characters: "c", charactersIgnoringModifiers: plain, isARepeat: false, keyCode: 8))
            XCTAssertTrue(table.performKeyEquivalent(with: copy))
            XCTAssertNotNil(Pasteboard.general.string(forType: .string), plain)
        }
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "CPU per Core\t150.0%\t50.0%\t150.0%\t100.0%\t100.0%\t100.0%")
        let menu = controller.menu(row: 2, column: 3)
        XCTAssertEqual(menu.items.map(\.title), ["Copy", "Copy \"Max\"", "Copy All", "", "Sort By"])
        (menu.items.dropFirst().first as? ProcessMenuItem)?.press()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "140.0%", "the user part, of the row under the pointer")
        (menu.items.dropFirst(2).first as? ProcessMenuItem)?.press()
        XCTAssertEqual(Pasteboard.general.string(forType: .string)?.split(separator: "\n").count, 1 + ProcessStatistic.Group.allCases.count + ProcessStatistic.allCases.count)
        (menu.items.last?.submenu?.items.last as? ProcessMenuItem)?.press()
        XCTAssertEqual(r.kept.last?.sort, .init(column: .median, ascending: false), "by the keyboard too")
    }

    func testNothingIsCutAtTheSmallestAndEachBoxIsAsHigh() async throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let row = made(cpu: 11.234, system: 1.234, memory: 123 << 20, read: 123_400_000, write: 123_400_000)
        for (size, still) in [(0.7, true), (0.85, true), (1, false), (1.5, true)] as [(CGFloat, Bool)] {
            ThemeRuntime.scale = size
            let r = rig(page: .statistics), (model, window) = try await opened(r)
            window.contentView = NSHostingView(rootView: ProcessDetailView(model: model).environment(\._accessibilityReduceMotion, still))
            for smallest in [false, true] {
                if smallest { window.setContentSize(ProcessDetailWindows.contentMinSize(scale: size)) }
                model.turn(to: .statistics)
                await read(r, [row])
                await settle(window)
                XCTAssertTrue(line(.diskReadRate, model)?.side == .above, "with its mark")
                let table = try XCTUnwrap(views(ProcessStatisticsTable.self, in: window.contentView).first), clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
                XCTAssertEqual(table.tableColumns.map(\.width).reduce(0, +), clip.bounds.width, accuracy: 0.5, "no horizontal scroller at \(size)")
                for place in 0..<table.numberOfRows {
                    for column in 0..<table.numberOfColumns {
                        guard let cell = table.view(atColumn: column, row: place, makeIfNecessary: true) as? ProcessStatisticCell else { XCTFail("no cell"); continue }
                        cell.layoutSubtreeIfNeeded()
                        // Rounded up: the same text was 60.5 wide on one Mac and 61 on another.
                        XCTAssertLessThanOrEqual(cell.label.intrinsicContentSize.width.rounded(.up), cell.label.frame.width + 0.5, "\(cell.label.stringValue) at \(size), \(column)")
                    }
                }
                model.turn(to: .performance)
                await settle(window)
                let graphs = views(ProcessGraphView.self, in: window.contentView), heights = graphs.map(\.bounds.height)
                XCTAssertEqual(graphs.count, 5)
                XCTAssertLessThanOrEqual((heights.max() ?? 0) - (heights.min() ?? 0), 1, "\(heights)")
                XCTAssertGreaterThan(heights.reduce(0, +), (window.contentView?.bounds.height ?? 0) * 0.45, "they fill the page, the lines above and between the five aside")
            }
            r.done()
        }
    }

    /// Printed: what a reading costs the main thread while a page is on screen.
    func testTheCostOfAReading() {
        let history = ProcessHistory(start: at(0))
        for n in 0..<512 { history.take([made(cpu: Double(n * 37 % 100) / 100)], at: at(Double(n))) }
        var all = ProcessStatistics()
        for n in 0..<512 {
            all.take(made(age: Double(n)))
            all.take(ProcessCounts(task: .given(ProcessTaskNumbers(threads: n, running: 0, switches: UInt64(n), faults: 1, virtualSize: 1))), at: at(Double(n)), longest: 5)
        }
        func median(_ run: () -> Void) -> Double {
            let times = (0..<21).map { _ -> Double in
                let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                run()
                return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e6
            }
            return ProcessStatisticLine.median(times) ?? 0
        }
        let id = made().id
        let lines = median { _ = all.lines(history.newest(id)) }
        let graphs = median { _ = ProcessPerformance(history.newest(id), newest: 512, row: made()) }
        print("PAGES with 512 samples: statistics \(lines) ms, performance \(graphs) ms (medians of 21, debug build)")
        XCTAssertLessThan(max(lines, graphs), 250)
    }
}
