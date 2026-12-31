import Darwin
import XCTest
@testable import ProsperApp
@testable import StatsCore

private func call(_ function: String, _ library: String? = "example.dylib", depth: Int) -> SampleReport.Call {
    SampleReport.Call(function: function, library: library, samples: 9, depth: depth, caller: depth > 0 ? depth - 1 : nil)
}
private func thread(_ id: UInt64, _ state: ProcessThread.State = .waiting) -> ProcessThread {
    ProcessThread(id: id, name: "", state: state, priority: 31, basePriority: 31, userSeconds: 0, systemSeconds: 0)
}

/// #3361: where a thread began, and the colours of the running and the waiting ones.
final class ProcessThreadStartTests: XCTestCase {
    private func start(_ names: [String], start: Int? = nil, path: [Int]? = nil) -> String? {
        let calls = names.enumerated().map { call($1, depth: $0) }
        return ProcessThreadStart.of(calls, path: path ?? names.indices.reversed(), start: start)?.function
    }

    func testTheOwnFunctionFirstThenTheOneThatSaysSomething() {
        XCTAssertEqual(start(["thread_start", "_pthread_start", "worker_main", "read"], start: 2), "worker_main")
        XCTAssertEqual(start(["start_wqthread", "_pthread_wqthread", "_dispatch_worker", "wait"]), "_dispatch_worker", "a thread of macOS alone")
        XCTAssertEqual(start(["start_wqthread", "_pthread_wqthread"]), "start_wqthread", "nothing says more")
        XCTAssertTrue(start([]) == nil, "the report has no calls of it")
        XCTAssertEqual(start(["a", "b"], start: 7, path: [9, 1, 0, -1]), "a", "a place that is not there")
    }

    func testTheCellSaysFunctionAndFileAndWhatIsNotKnown() {
        func cell(_ function: String, _ library: String?) -> PlainListCell? { ProcessThreadStart.of([call(function, library, depth: 0)], path: [0], start: nil)?.cell }
        XCTAssertEqual(cell("worker\u{202E}main", "libexample.dylib")?.text, "worker main (libexample.dylib)")
        let nameless = cell("???", nil)
        XCTAssertEqual(nameless?.text, "No name (no file)")
        XCTAssertEqual(nameless?.hint?.contains("no name for the function"), true)
        let none = ProcessThreadColumn.start.cell(thread(1), share: nil)
        XCTAssertTrue(none.order == .unknown && none.text == ProcessCellContent.dash && none.hint == ProcessThreadStart.unknown)
        XCTAssertTrue(ProcessThreadStart.unknown.contains("Stack\u{2026}"), "it says how to get it")
    }

    func testAReportGivesEachThreadItsStart() throws {
        let text = "Analysis of sampling api (pid 7) every 1 millisecond\nPath:  /Users/example/api\nCall graph:\n"
            + "    9 Thread_5: one\n      9 thread_start  (in libsystem_pthread.dylib) + 8  [0x10]\n        9 work  (in api) + 8  [0x20]\n"
            + "    9 Thread_5: other\n      9 second  (in api) + 8  [0x10]\n    9 Thread_6\n      9 net  (in api) + 8  [0x30]\n\nBinary Images:\n"
        let result = try XCTUnwrap(ProcessStuckResult(Data(text.utf8), state: .running, seconds: 1, at: Date()))
        let all = ProcessThreadStart.all(result)
        XCTAssertEqual(all.mapValues(\.cell.text), [5: "work (api)", 6: "net (api)"], "of two with one number the first")
        let rows = ProcessThreadRows(ProcessThreadReading([thread(5), thread(7)], total: nil, time: 0), ProcessThreadRates(), isColoured: true, starts: all).rows
        let place = try XCTUnwrap(ProcessThreadColumn.allCases.firstIndex(of: .start))
        XCTAssertEqual(rows.map { $0.cells.dropFirst(place).first?.text }, ["work (api)", ProcessCellContent.dash])
    }

    func testStatesAreColoursAndAlsoWords() {
        let states: [ProcessThread.State] = [.running, .waiting, .undisturbed, .stopped, .halted, .unknown(9)]
        func kinds(_ on: Set<String>, isColoured: Bool = true) -> [ProcessRowKind?] {
            ProcessThreadRows(ProcessThreadReading(states.enumerated().map { thread(UInt64($0), $1) }, total: nil, time: 0), ProcessThreadRates(),
                              isColoured: isColoured, on: on).rows.map(\.kind)
        }
        let both = Set(ProcessThreadOption.allCases.map(\.rawValue))
        XCTAssertEqual(kinds(both), [.running, .waiting, .waiting, .suspended, nil, nil])
        XCTAssertEqual(kinds(["highlightRunning"], isColoured: false), [.running, nil, nil, nil, nil, nil])
        XCTAssertEqual(kinds(["highlightWaiting"]), [nil, .waiting, .waiting, .suspended, nil, nil])
        XCTAssertTrue(ProcessThreadOption.all.allSatisfy(\.isUsual) && Set(ProcessThreadOption.all.map(\.id)) == both)
        XCTAssertTrue([ProcessRowKind.running, .waiting].allSatisfy { !ProcessRowKind.allCases.contains($0) }, "not in the legend of the programs")
        for (state, word) in zip(states, ["Running", "Waiting", "Waiting", "Stopped"]) {
            XCTAssertTrue(ProcessThreadColumn.state(state).text.hasPrefix(word), "never by colour alone")
        }
    }
}

/// #3361: page-ins, the share of the fast cores, and instructions per cycle.
final class ProcessSecondStatisticsTests: XCTestCase {
    private func usage(_ instructions: UInt64?, _ cycles: UInt64?) -> ProcessUsage {
        ProcessUsage(cpuTicks: 5, memory: 1, diskRead: 0, diskWritten: 0, instructions: instructions, cycles: cycles)
    }
    private func rate(_ a: (UInt64?, UInt64?), _ b: (UInt64?, UInt64?)) -> Double? {
        ProcessTable.rates(from: usage(a.0, a.1), to: usage(b.0, b.1), seconds: 1)?.instructionsPerCycle
    }
    private func row(cpu: Double = 50, fast: Double? = 20, counts: Bool = true, peak: UInt64? = 1, rates: ProcessRates? = nil) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: 7, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: geteuid(), user: "example", state: .running, nice: 0,
                   name: "tool", path: nil, numbers: ProcessNumbers(cpuSeconds: cpu, memory: 1, diskRead: 0, diskWritten: 0, peakMemory: peak, fastSeconds: fast, cycles: counts ? 1 : nil),
                   rates: rates, age: 100)
    }
    private func line(_ id: ProcessStatistic, _ row: ProcessRow, _ counts: ProcessCounts? = nil) -> ProcessStatisticLine? {
        var all = ProcessStatistics()
        all.take(row)
        if let counts { all.take(counts, at: Date(timeIntervalSince1970: 0), longest: 5) }
        return all.lines([]).first { $0.id == id }
    }

    func testInstructionsPerCycleOfTwoReadings() {
        XCTAssertEqual(rate((100, 1_000), (700, 1_200)), 3, "of the time between the two, not since the start")
        XCTAssertEqual(rate((100, 1_000), (100, 1_200)), 0)
        XCTAssertTrue(rate((100, 1_000), (100, 1_000)) == nil, "no cycle")
        XCTAssertTrue(rate((900, 1_000), (100, 1_200)) == nil, "its counter went back")
        XCTAssertTrue(rate((100, 1_200), (900, 1_000)) == nil, "its counter went back")
        XCTAssertTrue(rate((nil, nil), (700, 1_200)) == nil)
    }

    func testNotKnownAndNoneAreTwoThings() {
        let still = ProcessRates(cpu: 0, diskRead: 0, diskWritten: 0), busy = ProcessRates(cpu: 1, diskRead: 0, diskWritten: 0, instructionsPerCycle: 2.345)
        XCTAssertEqual(line(.instructionsPerCycle, row(rates: busy)).flatMap(ProcessStatisticColumn.value.text), "2.35")
        XCTAssertEqual(line(.instructionsPerCycle, row(rates: still))?.why, ProcessStatistics.noCore)
        XCTAssertEqual(line(.instructionsPerCycle, row())?.why, ProcessColumnSpec.tooEarly)
        XCTAssertEqual(line(.instructionsPerCycle, row(counts: false, rates: still))?.why, ProcessStatistics.noCycles)
        XCTAssertEqual(line(.instructionsPerCycle, row(counts: false, peak: nil, rates: still))?.why, ProcessColumnSpec.refused, "the root helper does not tell it")
        XCTAssertEqual(line(.fastShare, row()).flatMap(ProcessStatisticColumn.value.text), "40.0%")
        XCTAssertEqual(line(.fastShare, row(cpu: 10))?.value, 1, "the two are read one after the other")
        XCTAssertEqual(line(.fastShare, row(cpu: 0, fast: 0))?.why, ProcessStatistics.noTime)
        XCTAssertEqual(line(.fastShare, row(fast: nil))?.why, ProcessColumnSpec.oneKind)
        XCTAssertEqual(line(.fastShare, row(fast: nil, peak: nil))?.why, ProcessColumnSpec.refused)
    }

    func testPageIns() {
        var info = proc_taskinfo()
        info.pti_pageins = 1_025
        XCTAssertEqual(ProcessTaskNumbers(info).pageIns, 1_025)
        func counts(_ pageIns: UInt64?) -> ProcessCounts {
            ProcessCounts(task: .given(ProcessTaskNumbers(threads: 1, running: 0, switches: 1, faults: 1, virtualSize: 1, priority: 31, pageIns: pageIns)), files: .given(1))
        }
        XCTAssertEqual(line(.pageIns, row(), counts(1_025))?.value, 1_025)
        XCTAssertEqual(line(.pageIns, row(), counts(0)).flatMap(ProcessStatisticColumn.value.text), "0", "none is a number")
        XCTAssertEqual(line(.pageIns, row(), counts(nil))?.why, ProcessColumnSpec.full)
        XCTAssertEqual(line(.pageIns, row())?.why, ProcessColumnSpec.tooEarly)
    }

    /// Asks macOS about this process alone.
    func testWhatMacOSTellsOfThisProcess() throws {
        let usage = try ProcessSource.liveUsage(getpid(), version: RUSAGE_INFO_V6).get()
        XCTAssertEqual(usage.cycles == nil, usage.instructions == nil, "both or none; a virtual Mac has none")
        if let cycles = usage.cycles { XCTAssertGreaterThan(cycles, 0) }
        XCTAssertTrue(ProcessSource.liveTask(getpid())?.pageIns != nil)
    }
}
