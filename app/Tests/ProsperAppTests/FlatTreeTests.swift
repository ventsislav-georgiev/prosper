import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3022: made-up processes for the table's rows. nil `cpu`: the kernel gave no numbers.
func fakeProcess(_ pid: Int32, parent: Int32 = 0, start: Int = 10, name: String? = nil, path: String? = nil, user: String? = "example",
                 cpu: Double? = 0, memory: UInt64 = 1 << 20, disk: Double = 0) -> ProcessRow {
    ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), parentPID: parent, userID: 501,
               user: user, state: .running, nice: 0, name: name ?? "p\(pid)", path: path,
               numbers: cpu.map { _ in ProcessNumbers(cpuSeconds: 1, memory: memory, diskRead: 0, diskWritten: 0) },
               rates: cpu.map { ProcessRates(cpu: $0, diskRead: disk, diskWritten: 0) })
}

/// #3124: how the list says a share of the whole Mac, of a program that uses so many cores.
func ofMac(_ cpu: Double) -> String { String(format: "%.2f%%", cpu / ProcessFormat.cores * 100) }

/// The usual columns as they were before the graph (#3092), the GPU (#3116) and the CPU of the whole Mac (#3124).
extension ProcessColumn {
    static let texts: [ProcessColumn] = [.name, .pid, .cpu, .memory, .disk, .user]
}

/// #3022: the visible rows of the Process Inspector's table: tree, branches and the three-step sort.
final class FlatTreeTests: XCTestCase {
    private func pids(_ rows: [FlatRow]) -> [Int32] { rows.map(\.id.pid) }

    /// 1 > (2 > 3, 4), 5
    private let family = [fakeProcess(5), fakeProcess(4, parent: 1), fakeProcess(3, parent: 2), fakeProcess(2, parent: 1), fakeProcess(1)]

    func testChildrenFollowTheirParentAndSiblingsStandByPID() {
        var tree = FlatTree()
        let rows = tree.rows(of: family)
        XCTAssertEqual(pids(rows), [1, 2, 3, 4, 5])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2, 1, 0])
        XCTAssertEqual(rows.map(\.hasChildren), [true, true, false, false, false])
        XCTAssertEqual(rows.map(\.isOpen), [true, true, false, false, false])
        XCTAssertEqual(pids(tree.rows(of: family.reversed())), [1, 2, 3, 4, 5], "the kernel's order does not matter")
    }

    func testAClosedBranchHidesAllBelowItAndOpensAgain() {
        var tree = FlatTree()
        tree.setOpen(family[4].id, false)
        let rows = tree.rows(of: family)
        XCTAssertEqual(pids(rows), [1, 5])
        XCTAssertEqual(rows.first?.hasChildren, true)
        XCTAssertEqual(rows.first?.isOpen, false)
        tree.setOpen(family[4].id, true)
        tree.setOpen(family[3].id, false)
        XCTAssertEqual(pids(tree.rows(of: family)), [1, 2, 4, 5], "a branch inside a branch")
    }

    func testTheThreeStepsForATextAndANumber() {
        for column in ProcessColumn.usual {
            let first = ProcessSort.after(nil, click: column)
            XCTAssertEqual(first, ProcessSort(column: column, ascending: column == .name || column == .user), "\(column)")
            let second = ProcessSort.after(first, click: column)
            XCTAssertEqual(second, ProcessSort(column: column, ascending: column != .name && column != .user), "\(column)")
            XCTAssertTrue(ProcessSort.after(second, click: column) == nil, "\(column): back to the tree")
        }
        let cpu = ProcessSort.after(nil, click: .cpu)
        XCTAssertEqual(ProcessSort.after(cpu, click: .name), ProcessSort(column: .name, ascending: true), "another column starts anew")
    }

    func testSortedRowsAreFlatAndShowClosedBranchesToo() {
        var tree = FlatTree()
        tree.setOpen(family[4].id, false)
        tree.sort = ProcessSort(column: .pid, ascending: false)
        let rows = tree.rows(of: family)
        XCTAssertEqual(pids(rows), [5, 4, 3, 2, 1])
        XCTAssertTrue(rows.allSatisfy { $0.depth == 0 && !$0.hasChildren })
        tree.sort = nil
        XCTAssertEqual(pids(tree.rows(of: family)), [1, 5], "back in the tree the branch is still closed")
    }

    func testRowsWithoutANumberGoLastBothWaysAndTiesStandByPIDThenStart() {
        let rows = [fakeProcess(9, cpu: nil), fakeProcess(8, cpu: 0), fakeProcess(7, cpu: 0.5), fakeProcess(6, cpu: nil),
                    fakeProcess(3, cpu: 0), fakeProcess(4, cpu: .nan)]
        var tree = FlatTree()
        for column in [ProcessColumn.cpu, .disk, .memory] {
            for ascending in [true, false] {
                tree.sort = ProcessSort(column: column, ascending: ascending)
                XCTAssertEqual(Array(pids(tree.rows(of: rows)).suffix(2)), [6, 9], "\(column) \(ascending)")
            }
        }
        tree.sort = ProcessSort(column: .cpu, ascending: true)
        XCTAssertEqual(pids(tree.rows(of: rows)), [3, 8, 7, 4, 6, 9])
        tree.sort = ProcessSort(column: .cpu, ascending: false)
        XCTAssertEqual(pids(tree.rows(of: rows)), [7, 3, 8, 4, 6, 9])
        tree.sort = ProcessSort(column: .user, ascending: false)
        let users = [fakeProcess(2, user: nil), fakeProcess(3, user: "a"), fakeProcess(4, user: "b")]
        XCTAssertEqual(pids(tree.rows(of: users)), [4, 3, 2])
        tree.sort = ProcessSort(column: .cpu, ascending: false)
        XCTAssertEqual(tree.rows(of: [fakeProcess(5, start: 20), fakeProcess(5, start: 10)]).map(\.id.startSeconds), [10, 20])
    }

    func testNamesSortWithoutCaseOrAccents() {
        var tree = FlatTree()
        tree.sort = ProcessSort(column: .name, ascending: true)
        let rows = [fakeProcess(1, name: "zsh"), fakeProcess(2, name: "Éclair"), fakeProcess(3, name: "dock"), fakeProcess(4, name: "Finder")]
        XCTAssertEqual(pids(tree.rows(of: rows)), [3, 2, 4, 1])
    }

    func testAnEndedProcessesClosedBranchIsForgottenAlsoWhenItsPIDComesBack() {
        var tree = FlatTree()
        tree.setOpen(family[4].id, false)
        XCTAssertEqual(pids(tree.rows(of: family)), [1, 5])
        let again = [fakeProcess(1, start: 11), fakeProcess(2, parent: 1, start: 12)]
        XCTAssertEqual(pids(tree.rows(of: again)), [1, 2], "the same pid, another process: open")
        XCTAssertTrue(tree.closed.isEmpty)
    }

    func testAProcessListedTwiceIsOneRow() {
        var tree = FlatTree()
        XCTAssertEqual(pids(tree.rows(of: family + [fakeProcess(5)])), [1, 2, 3, 4, 5])
    }

    // MARK: a search (#3023)

    func testTheParentsOfAHitStayAndDoNotFit() {
        var tree = FlatTree()
        let rows = tree.rows(of: family, fitting: [family[2].id])
        XCTAssertEqual(pids(rows), [1, 2, 3], "3 and the way to it; 4 and 5 are hidden")
        XCTAssertEqual(rows.map(\.fits), [false, false, true])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2])
        XCTAssertEqual(rows.map(\.hasChildren), [true, true, false])
        let parent = tree.rows(of: family, fitting: [family[3].id, family[0].id])
        XCTAssertEqual(pids(parent), [1, 2, 5], "a hit does not bring its children")
        XCTAssertEqual(parent.map(\.hasChildren), [true, false, false], "no triangle over nothing")
        XCTAssertEqual(pids(tree.rows(of: family, fitting: [family[2].id, family[1].id])), [1, 2, 3, 4], "one parent for two hits")
        XCTAssertEqual(tree.rows(of: family, fitting: []).count, 0)
        XCTAssertTrue(tree.rows(of: family).allSatisfy(\.fits))
    }

    func testAClosedBranchOpensForTheSearchOnly() {
        var tree = FlatTree()
        tree.setOpen(family[4].id, false)
        XCTAssertEqual(pids(tree.rows(of: family, fitting: [family[2].id])), [1, 2, 3])
        tree.setOpen(family[3].id, false, inSearch: true)
        XCTAssertEqual(pids(tree.rows(of: family, fitting: [family[2].id])), [1, 2], "the person can close one in the search")
        tree.searchChanged()
        XCTAssertEqual(pids(tree.rows(of: family, fitting: [family[2].id])), [1, 2, 3], "another text: open again")
        tree.setOpen(family[3].id, false, inSearch: true)
        tree.setOpen(family[3].id, true, inSearch: true)
        XCTAssertEqual(pids(tree.rows(of: family, fitting: [family[2].id])), [1, 2, 3])
        XCTAssertEqual(pids(tree.rows(of: family)), [1, 5], "after the search it is closed as before")
        tree.setOpen(family[4].id, true)
        XCTAssertEqual(pids(tree.rows(of: family)), [1, 2, 3, 4, 5], "and what was closed in the search is not")
    }

    func testSortedOnlyTheHitsAreShown() {
        var tree = FlatTree()
        tree.sort = ProcessSort(column: .pid, ascending: false)
        let rows = tree.rows(of: family, fitting: [family[2].id, family[0].id])
        XCTAssertEqual(pids(rows), [5, 3])
        XCTAssertTrue(rows.allSatisfy { $0.fits && $0.depth == 0 })
    }

    func testThirteenHundredRowsPrintTheirTime() {
        let rows = (1...1_300).map { fakeProcess(Int32($0), parent: Int32($0 / 8), name: "process \($0 % 97)", cpu: Double($0 % 50)) }
        for sort in [nil, ProcessSort(column: .cpu, ascending: false), ProcessSort(column: .name, ascending: true)] {
            var tree = FlatTree()
            tree.sort = sort
            let start = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(tree.rows(of: rows).count, 1_300)
            print("FlatTree 1300 rows, \(sort?.column.rawValue ?? "tree"): \(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) ms")
        }
    }

    // MARK: a whole branch (#3093)

    func testABranchHasAllBelowItAParentFirst() {
        func branch(_ pids: Set<Int32>, _ rows: [ProcessRow]) -> [Int32] {
            FlatTree.branch(of: Set(rows.map(\.id).filter { pids.contains($0.pid) }), in: rows).map(\.id.pid)
        }
        let rows = [fakeProcess(25), fakeProcess(24, parent: 21), fakeProcess(23, parent: 22), fakeProcess(22, parent: 21), fakeProcess(21)]
        XCTAssertEqual(branch([21], rows), [21, 22, 23, 24])
        XCTAssertEqual(branch([21], rows + rows), [21, 22, 23, 24], "listed twice, once in it")
        XCTAssertEqual(branch([22, 25], rows), [22, 23, 25])
        XCTAssertEqual(branch([21, 23], rows), [21, 22, 23, 24], "one below the other")
        XCTAssertEqual(branch([23], rows), [23])
        XCTAssertEqual(branch([99], rows), [])
        // A cycle, and one that is its own parent.
        XCTAssertEqual(branch([31], [fakeProcess(31, parent: 32), fakeProcess(32, parent: 31), fakeProcess(33, parent: 31)]), [31, 33])
        XCTAssertEqual(branch([31], [fakeProcess(31, parent: 31), fakeProcess(32, parent: 31)]), [31, 32])
        // A number that a younger process has taken is not the parent.
        XCTAssertEqual(branch([31], [fakeProcess(31, start: 50), fakeProcess(32, parent: 31, start: 20)]), [31])
        // launchd: what lost its parent is not in anybody's tree.
        let mac = [fakeProcess(0), fakeProcess(1), fakeProcess(41, parent: 1), fakeProcess(42, parent: 41), fakeProcess(43, parent: 1)]
        XCTAssertEqual(branch([41], mac), [41, 42])
        XCTAssertEqual(branch([1], mac), [])
        XCTAssertEqual(branch([51], [fakeProcess(51), fakeProcess(1, parent: 51), fakeProcess(52, parent: 1), fakeProcess(53, parent: 51)]), [51, 1, 53],
                       "it is named, and its own are not taken")
    }
}
