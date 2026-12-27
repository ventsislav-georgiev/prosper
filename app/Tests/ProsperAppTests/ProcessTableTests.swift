import Darwin
import XCTest

@testable import StatsCore

/// #3020: the reader behind the Process Inspector. Everything but the last row runs on a fake kernel.
final class ProcessTableTests: XCTestCase {

    /// A kernel whose answers a row sets between two readings; it counts what is asked.
    private final class FakeKernel: @unchecked Sendable {
        var time = 100.0
        var records: [ProcessRecord]? = []
        var usages: [Int32: ProcessUsage] = [:]
        var paths: [Int32: String] = [:]
        var pathCalls: [Int32: Int] = [:]
        var userCalls: [UInt32: Int] = [:]

        var source: ProcessSource {
            ProcessSource(
                now: { self.time }, list: { self.records }, usage: { self.usages[$0] },
                path: { self.pathCalls[$0, default: 0] += 1; return self.paths[$0] },
                userName: { self.userCalls[$0, default: 0] += 1; return $0 == 501 ? "example" : nil })
        }
    }

    private func record(_ pid: Int32, start: Int = 10, parent: Int32 = 1, user: UInt32 = 501,
                        name: String = "tool") -> ProcessRecord {
        ProcessRecord(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0),
                      parentPID: parent, userID: user, state: .running, nice: 0, shortName: name)
    }

    private func usage(cpuSeconds: Double = 0, memory: UInt64 = 1, read: UInt64 = 0, written: UInt64 = 0) -> ProcessUsage {
        ProcessUsage(cpuTicks: UInt64((cpuSeconds * 1_000_000_000 / ProcSampler.machToNS).rounded()),
                     memory: memory, diskRead: read, diskWritten: written)
    }

    private func row(_ pid: Int32, parent: Int32, start: Int = 10) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent,
                   userID: 501, user: nil, state: .running, nice: 0, name: "p\(pid)", path: nil, numbers: nil, rates: nil)
    }

    /// "pid:depth" in tree order.
    private func tree(_ rows: [ProcessRow]) -> [String] {
        ProcessTable.treeOrder(rows).map { "\($0.row.id.pid):\($0.depth)" }
    }

    // MARK: rates

    func testFirstReadingHasNumbersAndNoRate() {
        let kernel = FakeKernel()
        kernel.records = [record(7)]
        kernel.usages[7] = usage(cpuSeconds: 3, memory: 4_096, read: 10, written: 20)
        var table = ProcessTable(source: kernel.source)
        let first = table.read()?.first
        XCTAssertEqual(first?.numbers?.cpuSeconds ?? -1, 3, accuracy: 0.001)
        XCTAssertEqual(first?.numbers?.memory, 4_096)
        XCTAssertEqual(first?.numbers?.diskRead, 10)
        XCTAssertEqual(first?.numbers?.diskWritten, 20)
        XCTAssertTrue(first != nil && first?.rates == nil, "a rate needs two readings")
    }

    func testRatesAreTheDifferencePerSecond() {
        let kernel = FakeKernel()
        kernel.records = [record(7)]
        kernel.usages[7] = usage(cpuSeconds: 3, read: 1_000, written: 5_000)
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        kernel.time += 2
        kernel.usages[7] = usage(cpuSeconds: 6, read: 5_000, written: 6_000)
        let rates = table.read()?.first?.rates
        XCTAssertEqual(rates?.cpu ?? -1, 1.5, accuracy: 0.001)
        XCTAssertEqual(rates?.diskRead ?? -1, 2_000, accuracy: 0.001)
        XCTAssertEqual(rates?.diskWritten ?? -1, 500, accuracy: 0.001)
    }

    func testReusedPidGivesNoRateAndANewName() {
        let kernel = FakeKernel()
        kernel.records = [record(7, start: 10, name: "old")]
        kernel.usages[7] = usage(cpuSeconds: 1)
        kernel.paths[7] = "/Users/example/old"
        var table = ProcessTable(source: kernel.source)
        XCTAssertEqual(table.read()?.first?.name, "old")
        kernel.time += 1
        // The same short name, so only the start time tells the two apart.
        kernel.records = [record(7, start: 11, name: "old")]
        kernel.usages[7] = usage(cpuSeconds: 2)
        kernel.paths[7] = "/Users/example/new/old"
        let second = table.read()?.first
        XCTAssertTrue(second != nil && second?.rates == nil, "another process under the same pid")
        XCTAssertEqual(second?.path, "/Users/example/new/old")
        XCTAssertEqual(table.knownCount, 1)
    }

    func testACounterGoingBackGivesNoRate() {
        let kernel = FakeKernel()
        kernel.records = [record(7)]
        kernel.usages[7] = usage(cpuSeconds: 5, read: 900, written: 900)
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        kernel.time += 1
        kernel.usages[7] = usage(cpuSeconds: 1, read: 10, written: 1_000)
        let back = table.read()?.first
        XCTAssertTrue(back?.numbers != nil && back?.rates == nil, "not 0 (#3087)")
        for next in [usage(cpuSeconds: 2, read: 5, written: 1_000), usage(cpuSeconds: 3, read: 5, written: 1)] {
            kernel.time += 1
            kernel.usages[7] = next
            XCTAssertTrue(table.read()?.first?.rates == nil, "one of them is enough")
        }
        kernel.time += 1
        kernel.usages[7] = usage(cpuSeconds: 3.5, read: 5, written: 1)
        XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, 0.5, accuracy: 0.001)
    }

    func testAClockThatWentBackGivesNoRateAndANewBase() {
        let kernel = FakeKernel()
        kernel.records = [record(7)]
        kernel.usages[7] = usage()
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        kernel.time -= 1
        kernel.usages[7] = usage(cpuSeconds: 1, read: 10, written: 10)
        XCTAssertTrue(table.read()?.first?.rates == nil)
        kernel.time += 0.5
        kernel.usages[7] = usage(cpuSeconds: 1.25, read: 20, written: 10)
        let next = table.read()?.first?.rates
        XCTAssertEqual(next?.cpu ?? -1, 0.5, accuracy: 0.001, "compared with the reading after the jump")
        XCTAssertEqual(next?.diskRead ?? -1, 20, accuracy: 0.001)
    }

    // MARK: readings close together (#3083)

    /// Process 7 after readings at 100 s and 101 s that showed 50% and 100 B/s; the base is the one at 101 s.
    private func shown(_ kernel: FakeKernel) -> ProcessTable {
        kernel.records = [record(7)]
        kernel.usages[7] = usage(cpuSeconds: 1, read: 1_000)
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        kernel.time = 101
        kernel.usages[7] = usage(cpuSeconds: 1.5, read: 1_100)
        let rates = table.read()?.first?.rates
        XCTAssertEqual(rates?.cpu ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(rates?.diskRead ?? -1, 100, accuracy: 0.001)
        return table
    }

    func testAReadingTooSoonKeepsTheRatesAndTakesTheRest() {
        for after in [0, 0.03, 0.39] {
            let kernel = FakeKernel()
            var table = shown(kernel)
            kernel.time = 101 + after
            kernel.records?[0].state = .stopped
            kernel.usages[7] = usage(cpuSeconds: 2.5, memory: 77, read: 9_000, written: 5)
            let row = table.read()?.first
            XCTAssertEqual(row?.rates?.cpu ?? -1, 0.5, accuracy: 0.001, "after \(after) s")
            XCTAssertEqual(row?.rates?.diskRead ?? -1, 100, accuracy: 0.001, "after \(after) s")
            XCTAssertEqual(row?.rates?.diskWritten, 0, "after \(after) s")
            XCTAssertEqual(row?.numbers?.memory, 77)
            XCTAssertEqual(row?.numbers?.cpuSeconds ?? -1, 2.5, accuracy: 0.001)
            XCTAssertEqual(row?.numbers?.diskRead, 9_000)
            XCTAssertEqual(row?.numbers?.diskWritten, 5)
            XCTAssertEqual(row?.state, .stopped)
        }
    }

    func testFromTheLimitOnTheRatesAreNew() {
        let kernel = FakeKernel()
        var table = shown(kernel)
        kernel.time = 101.4
        kernel.usages[7] = usage(cpuSeconds: 1.9, read: 1_500, written: 200)
        let rates = table.read()?.first?.rates
        XCTAssertEqual(rates?.cpu ?? -1, 1, accuracy: 0.001)
        XCTAssertEqual(rates?.diskRead ?? -1, 1_000, accuracy: 0.001)
        XCTAssertEqual(rates?.diskWritten ?? -1, 500, accuracy: 0.001)
    }

    func testTheThirdOfThreeQuickReadingsComparesWithTheFirst() {
        let kernel = FakeKernel()
        var table = shown(kernel)
        kernel.time = 101.2
        kernel.usages[7] = usage(cpuSeconds: 1.7, read: 1_100)
        XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, 0.5, accuracy: 0.001)
        kernel.time = 101.4
        kernel.usages[7] = usage(cpuSeconds: 1.7, read: 1_500)
        let third = table.read()?.first?.rates
        XCTAssertEqual(third?.cpu ?? -1, 0.5, accuracy: 0.001, "0.2 s of CPU in the 0.4 s since the first")
        XCTAssertEqual(third?.diskRead ?? -1, 1_000, accuracy: 0.001)
    }

    func testANewProcessHasNoRatesUntilTheLimit() {
        let kernel = FakeKernel()
        kernel.records = [record(7)]
        kernel.usages[7] = usage(cpuSeconds: 1)
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        kernel.time = 100.1
        kernel.usages[7] = usage(cpuSeconds: 1.1)
        let soon = table.read()?.first
        XCTAssertTrue(soon?.numbers != nil && soon?.rates == nil, "too soon to say, which is not 0")
        kernel.time = 100.5
        kernel.usages[7] = usage(cpuSeconds: 1.25)
        XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, 0.5, accuracy: 0.001, "0.25 s in the 0.5 s since the first")
    }

    func testARefusalSoonAfterForgetsTheBaseAndTheRates() {
        let kernel = FakeKernel()
        var table = shown(kernel)
        kernel.time = 101.1
        kernel.usages[7] = nil
        let refused = table.read()?.first
        XCTAssertTrue(refused != nil && refused?.numbers == nil && refused?.rates == nil)
        kernel.time = 101.2
        kernel.usages[7] = usage(cpuSeconds: 2)
        let back = table.read()?.first
        XCTAssertTrue(back?.numbers != nil && back?.rates == nil, "the rates of before the refusal do not come back")
        kernel.time = 101.5
        XCTAssertTrue(table.read()?.first?.rates == nil, "0.3 s after the new base")
        kernel.time = 101.7
        kernel.usages[7] = usage(cpuSeconds: 2.25)
        XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, 0.5, accuracy: 0.001, "0.25 s in the 0.5 s since it came back")
    }

    func testAnotherProgramSoonAfterKeepsTheRatesAndTheBase() {
        let kernel = FakeKernel()
        var table = shown(kernel)
        kernel.time = 101.1
        kernel.records = [record(7, name: "git")]
        kernel.paths[7] = "/usr/bin/git"
        kernel.usages[7] = usage(cpuSeconds: 1.6, read: 1_100)
        let after = table.read()?.first
        XCTAssertEqual(after?.name, "git")
        XCTAssertEqual(after?.path, "/usr/bin/git")
        XCTAssertEqual(after?.rates?.cpu ?? -1, 0.5, accuracy: 0.001)
        kernel.time = 101.5
        kernel.usages[7] = usage(cpuSeconds: 2, read: 1_100)
        XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, 1, accuracy: 0.001, "0.5 s in the 0.5 s since before the exec")
    }

    func testAPidGivenOutAgainSoonAfterHasNoRates() {
        let kernel = FakeKernel()
        var table = shown(kernel)
        kernel.time = 101.1
        kernel.records = [record(7, start: 11)]
        kernel.usages[7] = usage(cpuSeconds: 0.01)
        let other = table.read()?.first
        XCTAssertTrue(other?.numbers != nil && other?.rates == nil, "the rates shown were another process's")
    }

    func testAFailedListSoonAfterChangesNothing() {
        let kernel = FakeKernel()
        var table = shown(kernel)
        kernel.time = 101.1
        kernel.records = nil
        XCTAssertTrue(table.read() == nil)
        kernel.records = [record(7)]
        kernel.time = 101.2
        kernel.usages[7] = usage(cpuSeconds: 1.7, read: 1_100)
        XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, 0.5, accuracy: 0.001, "the rates shown last")
        kernel.time = 101.5
        kernel.usages[7] = usage(cpuSeconds: 2, read: 1_100)
        XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, 1, accuracy: 0.001, "the base of before the failure")
    }

    func testTheShortestIntervalGivesNewRatesEachTime() {
        let kernel = FakeKernel()
        kernel.records = [record(7)]
        kernel.usages[7] = usage()
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        var used = 0.0
        for share in [0.2, 0.8, 0.4, 1.0] {
            kernel.time += 0.5
            used += share / 2
            kernel.usages[7] = usage(cpuSeconds: used)
            XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, share, accuracy: 0.001)
        }
    }

    // MARK: refused

    func testRefusedProcessKeepsItsRowWithoutNumbers() {
        let kernel = FakeKernel()
        kernel.records = [record(7), record(8, user: 0)]
        kernel.usages[7] = usage()
        var table = ProcessTable(source: kernel.source)
        for _ in 0..<2 {
            let rows = table.read()
            XCTAssertEqual(rows?.map(\.id.pid), [7, 8])
            XCTAssertTrue(rows?.last?.numbers == nil, "not readable is not 0")
            XCTAssertTrue(rows?.last?.rates == nil, "no rate out of nothing")
            kernel.time += 1
        }
    }

    func testARefusalInBetweenStartsTheRatesAgain() {
        let kernel = FakeKernel()
        kernel.records = [record(7)]
        kernel.usages[7] = usage(cpuSeconds: 1)
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        kernel.time += 1
        kernel.usages[7] = nil
        XCTAssertTrue(table.read()?.first?.rates == nil)
        kernel.time += 1
        kernel.usages[7] = usage(cpuSeconds: 2)
        let back = table.read()?.first
        XCTAssertTrue(back?.numbers != nil && back?.rates == nil, "the last reading had nothing to compare with")
    }

    func testVersionFourIsAskedOnlyWhenSixIsUnknown() {
        var asked: [Int32] = []
        func answer(_ code: POSIXErrorCode) -> ProcessUsage? {
            asked = []
            return ProcessSource.newestUsage { version in
                asked.append(version)
                return version == RUSAGE_INFO_V6 ? .failure(POSIXError(code)) : .success(self.usage(memory: 44))
            }
        }
        XCTAssertEqual(answer(.EINVAL)?.memory, 44)
        XCTAssertEqual(asked, [RUSAGE_INFO_V6, RUSAGE_INFO_V4])
        XCTAssertTrue(answer(.EPERM) == nil)
        XCTAssertEqual(asked, [RUSAGE_INFO_V6], "a refusal is not asked twice")
    }

    func testAFailedListKeepsTheLastReading() {
        let kernel = FakeKernel()
        kernel.records = [record(7)]
        kernel.usages[7] = usage(cpuSeconds: 1)
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        kernel.time += 1
        kernel.records = nil
        XCTAssertTrue(table.read() == nil)
        kernel.time += 1
        kernel.records = [record(7)]
        kernel.usages[7] = usage(cpuSeconds: 2)
        XCTAssertEqual(table.read()?.first?.rates?.cpu ?? -1, 0.5, accuracy: 0.001, "1 s of CPU in the 2 s since then")
    }

    // MARK: names

    func testPathAndUserAreReadOnceInThreeReadings() {
        let kernel = FakeKernel()
        kernel.records = [record(7), record(8), record(9, user: 77)]
        kernel.paths[7] = "/Users/example/tool"
        var table = ProcessTable(source: kernel.source)
        for _ in 0..<3 {
            let rows = table.read()
            XCTAssertEqual(rows?.map(\.path), ["/Users/example/tool", nil, nil])
            XCTAssertEqual(rows?.map(\.user), ["example", "example", nil])
            kernel.time += 1
        }
        XCTAssertEqual(kernel.pathCalls, [7: 1, 8: 1, 9: 1], "a path that is not given is not asked again either")
        XCTAssertEqual(kernel.userCalls, [501: 1, 77: 1])
    }

    func testAnotherProgramInTheSameProcessGetsItsOwnNameAndKeepsTheRate() {
        let kernel = FakeKernel()
        kernel.records = [record(7, name: "zsh")]
        kernel.paths[7] = "/bin/zsh"
        kernel.usages[7] = usage(cpuSeconds: 1)
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        kernel.time += 1
        kernel.records = [record(7, name: "git")]
        kernel.paths[7] = "/usr/bin/git"
        kernel.usages[7] = usage(cpuSeconds: 2)
        let after = table.read()?.first
        XCTAssertEqual(after?.name, "git")
        XCTAssertEqual(after?.path, "/usr/bin/git")
        XCTAssertEqual(after?.rates?.cpu ?? -1, 1, accuracy: 0.001)
    }

    func testEndedProcessIsForgotten() {
        let kernel = FakeKernel()
        kernel.records = [record(7), record(8)]
        var table = ProcessTable(source: kernel.source)
        _ = table.read()
        XCTAssertEqual(table.knownCount, 2)
        kernel.records = [record(8)]
        XCTAssertEqual(table.read()?.map(\.id.pid), [8])
        XCTAssertEqual(table.knownCount, 1)
    }

    func testOnlyACutNameIsCompletedFromThePath() {
        let long = "/Apps/Example Helper (Renderer)"
        XCTAssertEqual(ProcessTable.name(short: "Example Helper (", path: long), "Example Helper (Renderer)")
        XCTAssertEqual(ProcessTable.name(short: "node", path: "/opt/node-22"), "node", "started through a link")
        XCTAssertEqual(ProcessTable.name(short: "a-link-with-a-name", path: "/opt/other"), "a-link-with-a-name")
        XCTAssertEqual(ProcessTable.name(short: "Example Prüfun\u{FFFD}", path: "/Apps/Example Prüfungen"), "Example Prüfungen")
        XCTAssertEqual(ProcessTable.name(short: "kernel_task", path: nil), "kernel_task")
        XCTAssertEqual(ProcessTable.name(short: "", path: "/opt/other"), "other")
    }

    // MARK: tree

    func testChildrenFollowTheirParentInTheOrderGiven() {
        XCTAssertEqual(tree([row(5, parent: 3), row(1, parent: 0), row(3, parent: 1), row(4, parent: 1),
                             row(2, parent: 0), row(6, parent: 3)]),
                       ["1:0", "3:1", "5:2", "6:2", "4:1", "2:0"])
    }

    func testOrphanIsARoot() {
        XCTAssertEqual(tree([row(1, parent: 0), row(9, parent: 555)]), ["1:0", "9:0"])
    }

    func testParentYoungerThanItsChildIsNotTaken() {
        XCTAssertEqual(tree([row(1, parent: 0, start: 20), row(2, parent: 1, start: 19), row(3, parent: 1, start: 20)]),
                       ["1:0", "3:1", "2:0"])
    }

    func testRowsOfALoopAreRootsAndKeepTheirOtherChildren() {
        XCTAssertEqual(tree([row(4, parent: 4)]), ["4:0"], "its own parent")
        XCTAssertEqual(tree([row(1, parent: 2), row(2, parent: 1)]), ["1:0", "2:0"])
        XCTAssertEqual(tree([row(3, parent: 1), row(1, parent: 2), row(2, parent: 1), row(4, parent: 4)]),
                       ["1:0", "3:1", "2:0", "4:0"])
    }

    func testEveryRowComesOutExactlyOnce() {
        XCTAssertEqual(tree([]), [])
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            // Few pids and start times, so that loops, equal pids, missing and younger parents all happen.
            let rows = (0..<Int.random(in: 1...12, using: &random)).map { _ in
                row(.random(in: 0...8, using: &random), parent: .random(in: 0...9, using: &random),
                    start: .random(in: 1...3, using: &random))
            }
            func key(_ row: ProcessRow) -> String { "\(row.id.pid) \(row.parentPID) \(row.id.startSeconds)" }
            XCTAssertEqual(ProcessTable.treeOrder(rows).map { key($0.row) }.sorted(), rows.map(key).sorted())
        }
    }

    // MARK: this Mac

    func testThisProcessIsFoundOnTheRealMac() throws {
        var table = ProcessTable()
        let rows = try XCTUnwrap(table.read())
        let own = try XCTUnwrap(rows.first { $0.id.pid == getpid() })
        XCTAssertEqual(own.parentPID, getppid())
        XCTAssertTrue(rows.contains { $0.id.pid == getppid() }, "the parent is in the list")
        XCTAssertEqual(own.userID, geteuid())
        XCTAssertEqual(own.user, getpwuid(geteuid()).map { String(cString: $0.pointee.pw_name) })
        XCTAssertGreaterThan(own.numbers?.memory ?? 0, 0)
        XCTAssertGreaterThan(own.numbers?.cpuSeconds ?? 0, 0)
        XCTAssertTrue(own.rates == nil)
        XCTAssertEqual(own.path.map { ($0 as NSString).lastPathComponent }, own.name)
        XCTAssertLessThan(own.id.started, Date())
        XCTAssertEqual(ProcessTable.treeOrder(rows).count, rows.count)

        Thread.sleep(forTimeInterval: 0.5)      // a reading sooner than that has no rates yet
        let again = try XCTUnwrap(table.read()?.first { $0.id == own.id }, "the same identity in the next reading")
        XCTAssertGreaterThanOrEqual(again.rates?.cpu ?? -1, 0)
    }
}
