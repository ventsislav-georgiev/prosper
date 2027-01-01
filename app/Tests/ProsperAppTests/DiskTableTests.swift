// #3652: lines become rows of program and file. Programs, threads and times are made up.

import Foundation
@testable import StatsCore
import XCTest

final class DiskTableTests: XCTestCase {
    private let a = ProcessIdentity(pid: 10, startSeconds: 100, startMicroseconds: 0), b = ProcessIdentity(pid: 11, startSeconds: 100, startMicroseconds: 0)

    private func line(_ bytes: UInt64, _ path: String? = "/f", writes: Bool = false, thread: UInt64 = 1, name: String = "tool", seconds: Double = 0.001) -> DiskLine {
        DiskLine(isWrite: writes, bytes: bytes, seconds: seconds, device: "disk1", path: path, thread: thread, name: name)
    }
    private func row(_ table: DiskTable, _ program: DiskTable.Program, _ place: DiskTable.Place = .file("/f")) -> DiskTable.Row? {
        table.rows.first { $0.id == .init(program: program, place: place) }
    }
    private func sum(_ table: DiskTable, _ value: (DiskTable.Row) -> UInt64) -> UInt64 { (table.rows + [table.others].compactMap(\.self)).reduce(0) { $0 + value($1) } }

    func testARowPerProgramAndFile() {
        var table = DiskTable()
        table.beat(at: 50, alive: nil)
        var meta = line(5, nil, writes: true), paging = line(6, nil)
        (meta.isMeta, paging.isPaging) = (true, true)
        table.take([line(100), line(50, thread: 2), line(7, writes: true), line(1, "/g"), meta, paging], owners: [1: a, 2: a], at: 51)
        XCTAssertEqual(table.rows.count, 3)
        let file = row(table, .known(a)), device = row(table, .known(a), .device("disk1"))
        XCTAssertEqual([file?.read, file?.written], [150, 7])
        XCTAssertEqual([file?.operations, file?.metaOperations, file?.pagingOperations], [3, 0, 0])
        XCTAssertEqual([device?.operations, device?.metaOperations, device?.pagingOperations], [2, 1, 1])
        XCTAssertNil(file?.rates, "no beat has closed a step")
        XCTAssertNil(table.others)
    }

    func testTwoProgramsWithOneName() {
        var table = DiskTable()
        table.take([line(1), line(2, thread: 2), line(4, thread: 3), line(8, thread: 4)], owners: [1: a, 2: b], at: 0)
        XCTAssertEqual(row(table, .known(a))?.read, 1)
        XCTAssertEqual(row(table, .known(b))?.read, 2)
        XCTAssertEqual(row(table, .unknown(name: "tool"))?.read, 12)
        XCTAssertEqual(table.rows.count, 3)
        XCTAssertNil(DiskTable.Program.unknown(name: "tool").identity)
        XCTAssertEqual(DiskTable.Program.known(a).identity, a)
    }

    func testANumberUsedAgainIsAnotherProgram() {
        let new = ProcessIdentity(pid: a.pid, startSeconds: 200, startMicroseconds: 0)
        var table = DiskTable()
        table.take([line(1)], owners: [1: a], at: 0)
        table.take([line(2, thread: 9)], owners: [9: new], at: 1)
        table.beat(at: 1, alive: [new])
        XCTAssertEqual(row(table, .known(a))?.read, 1)
        XCTAssertEqual(row(table, .known(a))?.hasEnded, true)
        XCTAssertEqual(row(table, .known(new))?.read, 2)
        XCTAssertEqual(row(table, .known(new))?.hasEnded, false)
    }

    func testAProgramThatEnded() {
        var table = DiskTable()
        table.take([line(1), line(2, thread: 2), line(4, thread: 3)], owners: [1: a, 2: b], at: 0)
        table.beat(at: 1, alive: [b])
        table.beat(at: 2, alive: nil)
        XCTAssertEqual(row(table, .known(a))?.hasEnded, true, "a list that is not known changes nothing")
        XCTAssertEqual(row(table, .known(b))?.hasEnded, false)
        XCTAssertEqual(row(table, .unknown(name: "tool"))?.hasEnded, false)
        table.beat(at: 3, alive: [a, b])
        XCTAssertEqual(row(table, .known(a))?.hasEnded, false)
        table.beat(at: 4, alive: [b])
        table.beat(at: 4 + DiskTable.kept - 1, alive: [b])
        XCTAssertEqual(row(table, .known(a))?.hasEnded, true)
        XCTAssertNil(table.others)
        table.beat(at: 4 + DiskTable.kept, alive: [b])
        XCTAssertNil(row(table, .known(a)))
        XCTAssertEqual(table.others?.read, 1)
        XCTAssertEqual(table.rows.count, 2)
        // A line that comes late is a row again, and nothing is counted twice.
        table.take([line(8)], owners: [1: a], at: 65)
        XCTAssertEqual(row(table, .known(a))?.read, 8)
        XCTAssertEqual(sum(table, \.read), 15)
    }

    func testRateAndAverage() {
        var table = DiskTable()
        table.beat(at: 1_000, alive: nil)
        table.take([line(600), line(200, writes: true)], owners: [1: a], at: 1_001)
        table.beat(at: 1_000.1, alive: nil)         // the clock goes back
        XCTAssertEqual(row(table, .known(a))?.rates, DiskRates(read: 600, written: 200))
        table.take([line(300)], owners: [1: a], at: 1_000.1)
        table.beat(at: 1_000.2, alive: nil)         // too soon: it counts for the next
        XCTAssertEqual(row(table, .known(a))?.rates, DiskRates(read: 600, written: 200))
        table.beat(at: 1_001.1, alive: nil)
        XCTAssertEqual(row(table, .known(a))?.rates?.read ?? 0, 300, accuracy: 0.001)
        XCTAssertEqual(table.shown, 2, accuracy: 0.001)
        XCTAssertEqual(row(table, .known(a))?.average?.read ?? 0, 450, accuracy: 0.001)
        // Ten seconds without a line.
        for i in 1...10 { table.beat(at: 1_001.1 + Double(i), alive: nil) }
        XCTAssertEqual(row(table, .known(a))?.rates, DiskRates())
        XCTAssertEqual(row(table, .known(a))?.average?.read ?? 0, 75, accuracy: 0.001)
        XCTAssertEqual(row(table, .known(a))?.quiet ?? 0, 11, accuracy: 0.001)
        for now in [Double.nan, .infinity, -.infinity] { table.beat(at: now, alive: nil) }
        XCTAssertEqual(table.shown, 12, accuracy: 0.001)
    }

    func testAPauseCountsForNothing() {
        var table = DiskTable()
        table.beat(at: 0, alive: nil)
        table.take([line(100)], owners: [1: a], at: 1)
        table.pause()
        XCTAssertNil(row(table, .known(a))?.rates)
        table.beat(at: 500, alive: nil)
        XCTAssertNil(row(table, .known(a))?.rates, "the first beat only begins")
        table.take([line(50)], owners: [1: a], at: 501)
        table.beat(at: 501, alive: nil)
        XCTAssertEqual(row(table, .known(a))?.rates?.read, 50)
        XCTAssertEqual(row(table, .known(a))?.average?.read, 75)
    }

    func testTheResponseTime() {
        var table = DiskTable()
        table.beat(at: 0, alive: nil)
        table.take([0.003, 2, 0.001].map { line(1, seconds: $0) }, owners: [1: a], at: 1)
        XCTAssertEqual(row(table, .known(a))?.response, 0.003, "the one that waited does not hide the others")
        XCTAssertEqual(row(table, .known(a))?.longest, 2)
        table.beat(at: 5, alive: nil)
        table.take((0..<DiskTable.remembered).map { _ in line(1, seconds: 0.004) }, owners: [1: a], at: 6)
        XCTAssertEqual(row(table, .known(a))?.response, 0.004, "only the last ones count")
        XCTAssertEqual(row(table, .known(a))?.longest, 2)
        table.beat(at: 10, alive: nil)
        XCTAssertEqual(row(table, .known(a))?.longest, 0.004)
        table.beat(at: 15, alive: nil)
        XCTAssertNil(row(table, .known(a))?.longest)
        XCTAssertEqual(row(table, .known(a))?.response, 0.004)
    }

    func testTheLimit() {
        var table = DiskTable()
        table.beat(at: 0, alive: nil)
        table.take([line(1_000, "/old")], owners: [1: a], at: 1)
        // All of one time: of these the one with the most bytes stays.
        table.take((0..<DiskTable.most - 1).map { line($0 == 0 ? 1_000_000 : 10, "/\($0)", writes: true) }, owners: [1: a], at: 2)
        XCTAssertEqual(table.rows.count, DiskTable.most)
        XCTAssertNil(table.others)
        table.take([line(3, "/new")], owners: [1: a], at: 3)
        XCTAssertEqual(table.rows.count, DiskTable.most - DiskTable.leaving + 1)
        XCTAssertNil(row(table, .known(a), .file("/old")), "the quietest goes first, though it is not the smallest")
        XCTAssertNotNil(row(table, .known(a), .file("/0")))
        XCTAssertNotNil(row(table, .known(a), .file("/new")))
        XCTAssertNil(table.others?.id)
        XCTAssertNil(table.others?.response)
        XCTAssertEqual(table.others?.operations, DiskTable.leaving)
        table.beat(at: 4, alive: nil)
        XCTAssertEqual(table.others?.rates, DiskRates(read: 250, written: Double(DiskTable.leaving - 1) * 10 / 4))
        for turn in 0..<3 {
            table.take((0..<3_000).map { line(1, "/\(turn)/\($0)") }, owners: [1: a], at: 5)
            XCTAssertLessThanOrEqual(table.rows.count, DiskTable.most)
        }
        XCTAssertEqual(sum(table, \.read), 10_003)
        XCTAssertEqual(sum(table, \.written), 1_000_000 + UInt64(DiskTable.most - 2) * 10)
        XCTAssertEqual(sum(table) { UInt64($0.operations) }, UInt64(9_001 + DiskTable.most))
    }

    func testNumbersTooLargeForASum() {
        var table = DiskTable()
        table.take([line(.max), line(.max), line(.max, writes: true), line(1, writes: true)], owners: [1: a], at: 0)
        table.beat(at: 1, alive: nil)
        XCTAssertEqual([row(table, .known(a))?.read, row(table, .known(a))?.written], [.max, .max])
    }
}
