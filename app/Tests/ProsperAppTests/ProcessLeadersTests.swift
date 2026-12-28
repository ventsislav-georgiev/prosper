import Foundation
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3133: who used most at each reading of the list, and to which second it belongs.
@MainActor
final class ProcessLeadersTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_000_000)

    private func of(_ rows: [ProcessRow], cores: Int = 8) -> ProcessLeaders { .of(rows, time: day, steady: 1, cores: cores) }
    private func reading(_ steady: Double, _ name: String?, pid: Int32 = 7, start: Int = 10) -> ProcessLeaders {
        ProcessLeaders(time: day, steady: steady, cpu: name.map {
            ProcessLeader(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), name: $0, value: 0.5)
        })
    }
    private func names(_ history: ProcessLeaderHistory, _ times: [Double]) -> [String?] {
        history.leaders(of: times.map { MacSample(time: day, steady: $0) }).map { $0?.cpu?.name }
    }
    private func history(_ all: [ProcessLeaders]) -> ProcessLeaderHistory {
        let history = ProcessLeaderHistory()
        for one in all { history.take(one) }
        return history
    }

    // MARK: one reading

    func testTheHighestLeadsAndCPUIsAPartOfAllCores() {
        let writer = ProcessRow(id: fakeProcess(4).id, parentPID: 0, userID: 501, user: nil, state: .running, nice: 0, name: "writer", path: nil,
                                numbers: nil, rates: ProcessRates(cpu: 0, diskRead: 1_000, diskWritten: 2_500))
        let found = of([fakeProcess(1, cpu: 0.5, disk: 3_000), fakeProcess(2, name: "compiler", cpu: 2), writer, fakeProcess(5, cpu: nil)])
        XCTAssertEqual(found.cpu, ProcessLeader(id: fakeProcess(2).id, name: "compiler", value: 0.25))
        XCTAssertEqual(found.disk, ProcessLeader(id: writer.id, name: "writer", value: 3_500), "read and written together")
        XCTAssertEqual(of([fakeProcess(1, cpu: 1)], cores: 0).cpu?.value, 1)
    }

    /// The list shows the numbers of its group for a program that macOS tells nothing of, so it can lead too.
    func testAProgramAloneInItsGroupLeadsAsInTheList() async throws {
        func refused(_ pid: Int32, members: Int = 1, isKnown: Bool = true) -> ProcessRow {
            var row = ProcessRow(id: fakeProcess(pid).id, parentPID: 1, userID: 0, user: "root", state: .running, nice: 0, name: "p\(pid)", path: nil, numbers: nil, rates: nil)
            row.group = ProcessGroup(members: members, usage: .given(CoalitionUsage()), rates: .init(cpu: 4, diskRead: 5, diskWritten: 6), hasOwnRates: isKnown)
            return row
        }
        let mine = fakeProcess(1, name: "mine", cpu: 0.5, disk: 7), rows = [mine, refused(2)]
        XCTAssertEqual(ProcessColumn.cpu.spec.sorted(rows, false).first?.id, rows[1].id, "the first of the list")
        XCTAssertEqual(of(rows).cpu, ProcessLeader(id: rows[1].id, name: "p2", value: 0.5))
        XCTAssertEqual(of(rows).disk?.value, 11)
        for other in [refused(2, members: 2), refused(2, isKnown: false)] {
            XCTAssertEqual([of([mine, other]).cpu?.name, of([mine, other]).disk?.name], ["mine", "mine"], "shared, or not yet its own")
        }
        let found = await ProcessReader(source: { _ in rows }).read(FlatTree(), RowSearch(), [])
        XCTAssertEqual(found?.leaders.cpu?.name, "p2")
    }

    func testATieIsTheLowerPidInAnyOrder() {
        let rows = [fakeProcess(9, cpu: 1, disk: 5), fakeProcess(3, cpu: 1, disk: 5), fakeProcess(6, cpu: 1, disk: 5)]
        for rows in [rows, rows.reversed()] { XCTAssertEqual([of(rows).cpu?.id.pid, of(rows).disk?.id.pid], [3, 3]) }
    }

    func testNobodyLeadsWithoutRatesOrWithNothingUsed() {
        for rows in [[], [fakeProcess(1, cpu: nil), fakeProcess(2, cpu: nil)], [fakeProcess(1), fakeProcess(2)],
                     [fakeProcess(1, cpu: .nan, disk: .infinity), fakeProcess(2, cpu: -1, disk: -1)]] {
            XCTAssertTrue(of(rows).cpu == nil && of(rows).disk == nil)
        }
    }

    // MARK: which second

    func testASecondBelongsToTheReadingThatCoversIt() {
        let h = history([reading(10, nil), reading(12.2, "a"), reading(14.2, "b")])
        XCTAssertEqual(names(h, [10, 11, 12, 13, 14, 14.6, 15, 16]), [nil, "a", "a", "b", "b", "b", nil, nil],
                       "before the first none, and after the last not yet")
        h.take(reading(16.2, "c"))
        XCTAssertEqual(names(h, [15, 16]), ["c", "c"], "it came")
        XCTAssertEqual(names(h, []), [])
        XCTAssertEqual(names(ProcessLeaderHistory(), [1, 2]), [nil, nil])
    }

    func testReadingsEveryTenSecondsCoverAllOfThem() {
        let h = history((0...4).map { reading(Double($0) * 11.5, "r\($0)") })
        let found = names(h, (1...46).map(Double.init))
        XCTAssertEqual(found.filter { $0 == nil }.count, 0)
        XCTAssertEqual(found.first, "r1")
        XCTAssertEqual(found.last, "r4")
    }

    func testAPauseHasNoLeader() {
        let h = history([reading(0, nil), reading(2, "a"), reading(60, "mean of a minute"), reading(62, "b")])
        XCTAssertEqual(names(h, [2, 3, 30, 59, 60, 61, 62]), ["a", nil, nil, nil, nil, "b", "b"])
    }

    func testAClockThatJumpsChangesNothingAndOneThatGoesBackStartsAnew() {
        let h = ProcessLeaderHistory()
        for (steady, wall) in [(0, 0), (2, 2), (4, -3_600), (6, 90_000)] as [(Double, Double)] {
            h.take(ProcessLeaders(time: day + wall, steady: steady, cpu: ProcessLeader(id: fakeProcess(7).id, name: "at \(Int(steady))", value: 1)))
        }
        XCTAssertEqual(names(h, [2, 4, 6]), ["at 2", "at 4", "at 6"], "the clock on the wall is not asked")
        h.take(reading(1, "other"))
        XCTAssertEqual(h.count, 1)
        XCTAssertEqual(names(h, [1, 2, 4]), [nil, nil, nil])
        h.take(reading(1, "the same moment"))
        XCTAssertEqual(names(h, [1, 2]), [nil, nil])
    }

    func testAnEndedProgramKeepsItsNameAndAPidUsedAgainIsAnother() {
        let h = history([reading(0, nil), reading(2, "old", start: 10), reading(4, "new", start: 99), reading(6, nil)])
        let found = h.leaders(of: [2, 4, 6].map { MacSample(time: day, steady: $0) }).map { $0?.cpu }
        XCTAssertEqual(found.map { $0?.name }, ["old", "new", nil])
        XCTAssertEqual(found.map { $0?.id.pid }, [7, 7, nil])
        XCTAssertTrue(found.first??.id != found.dropFirst().first??.id)
    }

    func testItKeeps512AndNoMore() {
        let h = history((0..<600).map { reading(Double($0), "r\($0)") })
        XCTAssertEqual(h.count, 512)
        XCTAssertEqual(names(h, [87, 88, 599]), [nil, "r88", "r599"])
        h.removeAll()
        XCTAssertEqual(names(h, [599]), [nil])
    }

    // MARK: from the list

    func testTheReaderSaysWhoLed() async throws {
        let reader = ProcessReader(source: { _ in [fakeProcess(1, cpu: 0.1), fakeProcess(2, name: "compiler", cpu: 4, disk: 70)] })
        let before = NetworkReader.monotonicSeconds(), found = await reader.read(FlatTree(), RowSearch(), [])
        let leaders = try XCTUnwrap(found?.leaders)
        XCTAssertEqual(leaders.cpu?.name, "compiler")
        XCTAssertEqual(leaders.cpu?.value ?? 0, 4 / Double(SystemFacts.current.logicalCores), accuracy: 1e-9)
        XCTAssertEqual(leaders.disk?.value, 70)
        XCTAssertTrue((before...NetworkReader.monotonicSeconds()).contains(leaders.steady))
    }

    func testAReadingOf1500ProgramsIsCheap() {
        let rows = (0..<1_500).map { (n: Int) -> ProcessRow in
            let cpu = Double(n % 97) / 50, disk = Double(n % 31)
            return fakeProcess(Int32(n + 1), cpu: cpu, disk: disk)
        }
        let start = NetworkReader.monotonicSeconds()
        for _ in 0..<100 { _ = of(rows) }
        let one = (NetworkReader.monotonicSeconds() - start) * 10
        print("LEADERS of 1500 rows: \(one) ms, off the main thread")
        XCTAssertLessThan(one, 100)
    }
}
