import Foundation
import os
import XCTest

@testable import StatsCore

/// #3029: each row of a Stats popup list carries the process it was sampled from. Fakes for the kernel's answers;
/// nettop and top are not started.
final class SampledStartTests: XCTestCase {
    private func identity(_ pid: Int32) -> ProcessIdentity {
        ProcessIdentity(pid: pid, startSeconds: 1_700_000_000, startMicroseconds: pid)
    }

    /// A reader whose sample begins at tick 100; `ticks` = when the process that has the pid now started. `log` gets
    /// the order of the calls.
    private func reader(_ ticks: [Int32: UInt64], unreadable: Set<Int32> = [],
                        log: OSAllocatedUnfairLock<[String]> = .init(initialState: [])) -> StartReader {
        StartReader(clock: { log.withLock { $0.append("clock") }; return 100 },
                    start: { pid in
                        log.withLock { $0.append("start \(pid)") }
                        return unreadable.contains(pid) ? nil
                            : ProcessIdentity(pid: pid, startSeconds: 1_700_000_000, startMicroseconds: pid)
                    },
                    startTicks: { pid in log.withLock { $0.append("ticks \(pid)") }; return ticks[pid] })
    }

    func testOnlyAProcessOlderThanTheSampleIsTheRows() {
        let starts = reader([1: 99, 2: 100, 3: 101, 5: 50], unreadable: [5])
        XCTAssertEqual(starts.identity(1, began: 100), identity(1))
        XCTAssertEqual(starts.identity(2, began: 100), identity(2))
        XCTAssertEqual(starts.identity(3, began: 100), nil, "younger: it may have taken the pid over")
        XCTAssertEqual(starts.identity(4, began: 100), nil, "gone")
        XCTAssertEqual(starts.identity(5, began: 100), nil, "no start time")
    }

    /// The age is asked after the start time: the other way round the pid could change hands in between.
    func testTheAgeIsAskedLast() {
        let log = OSAllocatedUnfairLock<[String]>(initialState: [])
        _ = reader([1: 99], log: log).identity(1, began: 100)
        XCTAssertEqual(log.withLock { $0 }, ["start 1", "ticks 1"])
    }

    func testNetworkRowsCarryTheirProcess() {
        let log = OSAllocatedUnfairLock<[String]>(initialState: [])
        let text = "time,bytes_in,bytes_out,\nold.app.41,300,0,\nyoung.42,200,0,\ngone.43,100,0,\n"
        let rows = NetProcessReader.run(limit: 8, starts: reader([41: 7, 42: 150], log: log),
                                        read: { log.withLock { $0.append("nettop") }; return text })
        XCTAssertEqual(rows.map(\.pid), [41, 42, 43], "every row stays listed")
        XCTAssertEqual(rows.map(\.identity), [identity(41), nil, nil])
        XCTAssertEqual(log.withLock { Array($0.prefix(3)) }, ["clock", "nettop", "start 41"])
        XCTAssertEqual(NetProcessReader.run(limit: 8, starts: reader([:]), read: { nil }), [])
    }

    func testTopRowsCarryTheirProcessIntoTheList() {
        let log = OSAllocatedUnfairLock<[String]>(initialState: [])
        let text = "PID %CPU IDLEW COMMAND\n41 9.0 5 Old App\n42 8.0 5 Young\n"
        let raw = TopProcessReader.run(limit: 5, starts: reader([41: 7, 42: 150], log: log),
                                       read: { _ in log.withLock { $0.append("top") }; return text })
        XCTAssertEqual(log.withLock { Array($0.prefix(3)) }, ["clock", "top", "start 41"])
        let rows = TopProcessReader(now: { 1 }).computeEnergy(raw, limit: 5)
        XCTAssertEqual(rows.map(\.name), ["Old App", "Young"])
        XCTAssertEqual(rows.map(\.identity), [identity(41), nil])
        XCTAssertTrue(TopProcessReader.run(limit: 5, starts: reader([:]), read: { _ in nil }).isEmpty)
    }

    /// The numbers of this process are real, its start time is not. It is in two lists and asked once.
    func testMemoryAndCPURowsCarryTheirProcess() {
        let me = getpid()
        let cases: [(UInt64, ProcessIdentity?)] = [(7, identity(me)), (150, nil)]
        for (ticks, want) in cases {
            let log = OSAllocatedUnfairLock<[String]>(initialState: [])
            var sampler = ProcSampler(starts: reader([me: ticks], log: log),
                                      pids: { log.withLock { $0.append("list") }; return [me] })
            let out = sampler.sample()
            XCTAssertEqual(out.byMemory.map(\.pid), [me])
            XCTAssertEqual(out.byMemory.map(\.identity), [want])
            XCTAssertEqual(out.byCPU.map(\.identity), [want])
            XCTAssertEqual(log.withLock { $0 }, ["clock", "list", "start \(me)", "ticks \(me)"])
        }
    }

    /// The disk list's rows too: the second sample sees this process write.
    func testDiskRowsCarryTheirProcess() throws {
        let me = getpid()
        var sampler = ProcSampler(starts: reader([me: 7]), pids: { [me] })
        _ = sampler.sample()
        let file = tempDir("sampled-start").appendingPathComponent("io.bin")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(count: 2 << 20).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.synchronize()
        try handle.close()
        XCTAssertEqual(sampler.sample().byDisk.map(\.identity), [identity(me)])
    }

    /// The kernel's own answers: this process is older than now and younger than tick 0; both readers agree on its start.
    func testTheLiveReaderKnowsThisProcess() throws {
        let me = getpid()
        let mine = try XCTUnwrap(StartReader.live.identity(me, began: StartReader.live.clock()))
        XCTAssertEqual(ProcessSource.liveList()?.first { $0.id.pid == me }?.id, mine)
        XCTAssertEqual(StartReader.live.identity(me, began: 0), nil)
        XCTAssertEqual(StartReader.liveStart(0), nil)
    }

    func testTheStartTimeAsOneNumber() {
        func number(_ seconds: Int, _ rest: Int32) -> UInt64? {
            ProcessIdentity(pid: 1, startSeconds: seconds, startMicroseconds: rest).startedMicroseconds
        }
        XCTAssertEqual(number(1_700_000_000, 5), 1_700_000_000_000_005)
        XCTAssertEqual(number(-1, 0), nil)
        XCTAssertEqual(number(1, -1), nil)
        XCTAssertEqual(number(.max, 0), nil)
        XCTAssertEqual(number(18_446_744_073_709, 551_616), nil, "the sum does not fit")
    }
}
