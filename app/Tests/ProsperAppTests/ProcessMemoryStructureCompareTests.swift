import Foundation
@testable import ProcessMemoryCore
import XCTest

/// Bytes, pages and columns for the rows of the comparison.
enum StructureSample {
    static func bytes<T>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value) { Array($0) } }

    /// One field behind the other, without a gap.
    static func page(_ types: [StructureType]) throws -> StructurePage {
        var list = StructureList(), offset: Int64 = 0, fields: [StructureField] = []
        for (at, type) in types.enumerated() {
            fields.append(StructureField(offset: offset, name: "f\(at)", type: type))
            offset += Int64(type.size)
        }
        let id = try list.addStructure(named: "S", fields)
        return list.page(of: id, open: StructureOpened(), rows: 0..<types.count)
    }

    /// One field; each group is a list of cells, nil where nothing could be read.
    static func cells(_ type: StructureType, _ groups: [[[UInt8]?]]) throws -> StructureCells {
        var columns: [StructureColumn] = []
        for (group, cells) in groups.enumerated() {
            for cell in cells { columns.append(StructureColumn(id: columns.count, group: group, pieces: [cell])) }
        }
        return try StructureCells(page: page([type]), columns: columns)
    }

    struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}

/// #3406: structures beside each other: one answer for each row and group, by type, and the rows that differ.
final class ProcessMemoryStructureCompareTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    private func refusal(_ body: () throws -> Void) -> StructureCompareRefusal? {
        do { try body(); return nil } catch { return error as? StructureCompareRefusal }
    }

    private func answers(_ type: StructureType, _ groups: [[[UInt8]?]],
                         _ settings: StructureCompareSettings = .usual) throws -> [StructureAnswer] {
        let compared = try XCTUnwrap(StructureCompared(StructureSample.cells(type, groups), settings))
        return groups.indices.map { compared.answer(row: 0, group: $0) }
    }

    /// Whether two cells of one group are alike. Both ways round, and as two groups of one the same.
    private func isAlike(_ type: StructureType, _ a: [UInt8], _ b: [UInt8], _ settings: StructureCompareSettings = .usual,
                         line: UInt = #line) throws -> Bool {
        let one = try answers(type, [[a, b]], settings)
        XCTAssertEqual(one, try answers(type, [[b, a]], settings), "the other way round", line: line)
        let two = try answers(type, [[a], [b]], settings), alike = one == [.alike]
        XCTAssertEqual(two, Array(repeating: alike ? .groupsAlike : .groupsDiffer, count: 2), "as two groups", line: line)
        return alike
    }

    // MARK: Answers

    func testTheAnswersOfOneTwoAndThreeGroups() throws {
        let rows: [([[Int32?]], [StructureAnswer])] = [
            ([[1]], [.alike]), ([[1, 1]], [.alike]), ([[1, 2]], [.unlike]), ([[nil]], [.nothing]), ([[nil, nil]], [.nothing]),
            ([[nil, 1]], [.alike]), ([[1, nil, 1]], [.alike]), ([[1, nil, 2]], [.unlike]),

            ([[1], [1]], [.groupsAlike, .groupsAlike]), ([[1], [2]], [.groupsDiffer, .groupsDiffer]),
            ([[1, 1], [1]], [.groupsAlike, .groupsAlike]), ([[1, 1], [2, 2]], [.groupsDiffer, .groupsDiffer]),
            ([[1, 2], [1, 1]], [.unlike, .alike]), ([[1, 1], [1, 2]], [.alike, .unlike]), ([[1, 2], [1, 2]], [.unlike, .unlike]),
            ([[nil], [1]], [.nothing, .alike]), ([[nil, nil], [1, 2]], [.nothing, .unlike]), ([[nil], [nil]], [.nothing, .nothing]),
            ([[nil, 1], [2, nil]], [.groupsDiffer, .groupsDiffer]), ([[nil, 1], [1, nil]], [.groupsAlike, .groupsAlike]),

            ([[1], [1], [1]], [.groupsAlike, .groupsAlike, .groupsAlike]),
            ([[1], [1], [2]], [.groupsDiffer, .groupsDiffer, .groupsDiffer]),
            ([[1], [2], [3]], [.groupsDiffer, .groupsDiffer, .groupsDiffer]),
            ([[1], [2], [3, 4]], [.alike, .alike, .unlike]), ([[1, 2], [3], [4, 5]], [.unlike, .alike, .unlike]),
            ([[1], [nil], [1]], [.groupsAlike, .nothing, .groupsAlike]),
            ([[1], [nil], [2]], [.groupsDiffer, .nothing, .groupsDiffer]),
            ([[1], [nil], [1, 2]], [.alike, .nothing, .unlike]), ([[nil], [1, 1], [nil]], [.nothing, .alike, .nothing]),
            ([[nil], [nil], [nil]], [.nothing, .nothing, .nothing]),
        ]
        for (groups, wanted) in rows {
            let cells = groups.map { $0.map { $0.map { StructureSample.bytes($0) } } }
            XCTAssertEqual(try answers(.value(.int32), cells), wanted, "\(groups)")
        }
    }

    func testGroupsAreFoundByTheirNumberNotTheirPlace() throws {
        let page = try StructureSample.page([.value(.uint8)])
        let columns = [(15, 1), (2, 7), (15, 1), (2, 7)].enumerated().map { at, column in
            StructureColumn(id: at, group: column.0, pieces: [[UInt8(column.1)]])
        }
        let compared = try XCTUnwrap(StructureCompared(StructureCells(page: page, columns: columns)))
        XCTAssertEqual(compared.groups, [2, 15])
        XCTAssertEqual([2, 15, 3].map { compared.answer(row: 0, group: $0) }, [.groupsDiffer, .groupsDiffer, .nothing])
        XCTAssertEqual([-1, 1].map { compared.answer(row: $0, group: 2) }, [.nothing, .nothing])
    }

    func testWhatCannotBeCompared() throws {
        let page = try StructureSample.page([.value(.uint8)])
        func columns(_ count: Int, group: Int = 0) -> [StructureColumn] {
            (0..<count).map { StructureColumn(id: $0, group: group, pieces: [[1]]) }
        }
        XCTAssertEqual(refusal { _ = try StructureCells(page: page, columns: []) }, .noColumns)
        XCTAssertNil(refusal { _ = try StructureCells(page: page, columns: columns(64, group: 15)) })
        XCTAssertEqual(refusal { _ = try StructureCells(page: page, columns: columns(65)) }, .tooManyColumns(limit: 64))
        XCTAssertEqual(refusal { _ = try StructureCells(page: page, columns: columns(1, group: 16)) }, .tooManyGroups(limit: 16))
        XCTAssertEqual(refusal { _ = try StructureCells(page: page, columns: columns(1, group: -1)) }, .tooManyGroups(limit: 16))
        XCTAssertEqual(refusal { _ = try StructureCells(page: page, columns: columns(1) + columns(1)) }, .sameColumnTwice)
        for wrong in [-1, .nan, .infinity] as [Double] {
            XCTAssertEqual(refusal { _ = try StructureCompareSettings(tolerance: .apart(wrong)) }, .tolerance)
            XCTAssertEqual(refusal { _ = try StructureCompareSettings(tolerance: .share(wrong)) }, .tolerance)
        }
        XCTAssertEqual(refusal { _ = try StructureCompareSettings(tolerance: .share(0.5)) }, .tolerance)
        XCTAssertNil(refusal { _ = try StructureCompareSettings(tolerance: .apart(0)) })
    }

    // MARK: By type

    func testTheSameBytesInTwoTypes() throws {
        let zero = StructureSample.bytes(UInt32(0)), minusZero = StructureSample.bytes(UInt32(0x8000_0000))
        XCTAssertTrue(try isAlike(.value(.float), zero, minusZero))
        XCTAssertFalse(try isAlike(.value(.int32), zero, minusZero))
        XCTAssertFalse(try isAlike(.bytes(4), zero, minusZero))
        // The same number, 100, as a whole one and as a decimal, each against its neighbour.
        XCTAssertFalse(try isAlike(.value(.int32), StructureSample.bytes(Int32(100)), StructureSample.bytes(Int32(101))))
        XCTAssertTrue(try isAlike(.value(.float), StructureSample.bytes(Float(100)), StructureSample.bytes(Float(100).nextUp)))
        for type in [ValueType.int8, .uint8] { XCTAssertFalse(try isAlike(.value(type), [0xFF], [1])) }
        // One object, read as both: each row has its own answer.
        let page = try StructureSample.page([.value(.int32), .value(.float)])
        let columns = [zero + zero, minusZero + minusZero].enumerated().map { StructureColumn(id: $0, group: 0, pieces: [$1]) }
        let compared = try XCTUnwrap(StructureCompared(StructureCells(page: page, columns: columns)))
        XCTAssertEqual((0..<2).map { compared.answer(row: $0, group: 0) }, [.unlike, .alike])
    }

    func testDecimalsAtTheEdgeOfTheTolerance() throws {
        func double(_ a: Double, _ b: Double, _ tolerance: StructureCompareSettings.Tolerance, _ line: UInt = #line) throws -> Bool {
            try isAlike(.value(.double), StructureSample.bytes(a), StructureSample.bytes(b),
                        StructureCompareSettings(tolerance: tolerance), line: line)
        }
        func float(_ a: Float, _ b: Float, _ tolerance: StructureCompareSettings.Tolerance, _ line: UInt = #line) throws -> Bool {
            try isAlike(.value(.float), StructureSample.bytes(a), StructureSample.bytes(b),
                        StructureCompareSettings(tolerance: tolerance), line: line)
        }
        XCTAssertTrue(try double(1, 1.1, .apart(0.1)), "the edge as people write it")
        XCTAssertTrue(try float(1, 1.1, .apart(0.1)))
        XCTAssertTrue(try float(-1, -1.1, .apart(0.1)))
        XCTAssertFalse(try double(1, 1.100001, .apart(0.1)))
        XCTAssertFalse(try float(1, 1.10001, .apart(0.1)))
        XCTAssertTrue(try double(99, 100, .share(0.01)))
        XCTAssertFalse(try double(98.99, 100, .share(0.01)))
        XCTAssertFalse(try double(-1, 1, .share(0.49)))
        XCTAssertFalse(try double(1, 1.0.nextUp, .none))
        XCTAssertFalse(try double(1, 1.0.nextUp, .apart(0)))
        // Very large and very small.
        XCTAssertFalse(try double(9_007_199_254_740_992, 9_007_199_254_740_994, .apart(0.001)), "a step of the type is no excuse")
        XCTAssertTrue(try double(1e300, 1.0000001e300, .share(0.000_001)))
        XCTAssertFalse(try double(-1.7e308, 1.7e308, .apart(1.7e308)), "too far apart for a number")
        XCTAssertTrue(try double(0, 5e-324, .apart(0.001)))
        XCTAssertFalse(try double(0, 5e-324, .share(0.000_001)), "nothing is a share of zero")
        XCTAssertFalse(try double(1e-20, 2e-20, .share(0.000_001)))
        XCTAssertTrue(try float(1e-40, 1e-40, .none))
        // Those that are no numbers.
        for tolerance in [.none, .apart(1), .share(0.1)] as [StructureCompareSettings.Tolerance] {
            XCTAssertTrue(try double(.nan, -Double.nan, tolerance), "whatever its bits are")
            XCTAssertFalse(try double(.nan, 0, tolerance))
            XCTAssertFalse(try double(.nan, .infinity, tolerance))
            XCTAssertTrue(try double(.infinity, .infinity, tolerance))
            XCTAssertFalse(try double(.infinity, -.infinity, tolerance))
            XCTAssertFalse(try double(.infinity, .greatestFiniteMagnitude, tolerance))
            XCTAssertTrue(try double(0, -0.0, tolerance))
        }
    }

    func testAChainOfNearDecimalsIsNotAlike() throws {
        let settings = try StructureCompareSettings(tolerance: .apart(1))
        func row(_ groups: [[Double]]) throws -> [StructureAnswer] {
            try answers(.value(.double), groups.map { $0.map { StructureSample.bytes($0) } }, settings)
        }
        XCTAssertEqual(try row([[1, 2, 3]]), [.unlike], "each is near the next one, the ends are not")
        XCTAssertEqual(try row([[2, 1, 3]]), [.unlike], "the order does not matter")
        XCTAssertEqual(try row([[1, 2], [2, 3]]), [.groupsDiffer, .groupsDiffer])
        XCTAssertEqual(try row([[1, 2], [2, 1.5]]), [.groupsAlike, .groupsAlike])
        XCTAssertEqual(try row([[2], [1], [3]]), [.groupsDiffer, .groupsDiffer, .groupsDiffer])
    }

    func testTextsUpToTheirEnd() throws {
        func text(_ text: String, _ rest: UInt8, _ size: Int = 8) -> [UInt8] {
            let bytes = Array(text.utf8) + [0]
            return bytes + Array(repeating: rest, count: size - bytes.count)
        }
        func wide(_ text: String, _ rest: UInt8) -> [UInt8] {
            let bytes: [UInt8] = text.utf16.flatMap { StructureSample.bytes($0) } + [0, 0] as [UInt8]
            return bytes + Array(repeating: rest, count: 12 - bytes.count)
        }
        XCTAssertTrue(try isAlike(.text(8), text("abc", 1), text("abc", 2)))
        XCTAssertFalse(try isAlike(.text(8), text("abc", 1), text("abd", 1)))
        XCTAssertFalse(try isAlike(.text(8), text("abc", 1), text("ab", 1)))
        XCTAssertTrue(try isAlike(.text(8), text("", 1), text("", 2)))
        XCTAssertFalse(try isAlike(.text(3), Array("abc".utf8), Array("abd".utf8)), "without an end all of it counts")
        XCTAssertFalse(try isAlike(.bytes(8), text("abc", 1), text("abc", 2)), "bytes have no end")
        XCTAssertTrue(try isAlike(.wideText(12), wide("abc", 1), wide("abc", 2)))
        XCTAssertFalse(try isAlike(.wideText(12), wide("abc", 1), wide("abd", 1)))
        // U+0100 then U+0001: two zero bytes side by side that belong to no one sign.
        XCTAssertFalse(try isAlike(.wideText(6), [1, 0, 0, 1, 5, 5], [1, 0, 0, 1, 6, 6]))
        XCTAssertTrue(try isAlike(.wideText(6), [1, 0, 0, 0, 5, 5], [1, 0, 0, 0, 6, 6]))
    }

    func testPointersByNumberOrByWhetherTheyLead() throws {
        let leads = try StructureCompareSettings(tolerance: .none, pointers: .leadsSomewhere)
        let zero = StructureSample.bytes(UInt64(0)), a = StructureSample.bytes(UInt64(0x1000)), b = StructureSample.bytes(UInt64(1) << 40)
        XCTAssertFalse(try isAlike(.pointer(nil), a, b))
        XCTAssertFalse(try isAlike(.pointer(nil), a, zero))
        XCTAssertTrue(try isAlike(.pointer(nil), a, b, leads))
        XCTAssertFalse(try isAlike(.pointer(nil), a, zero, leads))
        XCTAssertFalse(try isAlike(.pointer(nil), b, zero, leads), "all eight bytes are looked at")
        XCTAssertFalse(try isAlike(.value(.uint64), a, b, leads), "a number is no pointer")
    }

    // MARK: Many

    /// Slow and plain: every cell against every other one.
    private func plain(_ cells: StructureCells, row: Int, _ tolerance: Double) -> [Int: StructureAnswer] {
        let type = cells.page.rows[row].field.type
        func same(_ a: [UInt8], _ b: [UInt8]) -> Bool {
            switch type {
            case .value(let kind) where kind.isDecimal:
                guard case .decimal(let x)? = KeptValue.number(a, kind), case .decimal(let y)? = KeptValue.number(b, kind) else { return false }
                return x == y || (x.isNaN && y.isNaN) || abs(x - y) <= tolerance
            case .value(let kind): return KeptValue.number(a, kind) == KeptValue.number(b, kind)
            case .text: return a.prefix { $0 != 0 } == b.prefix { $0 != 0 }
            default: return a == b
            }
        }
        func allSame(_ values: [[UInt8]]) -> Bool { values.allSatisfy { a in values.allSatisfy { same(a, $0) } } }
        var groups: [Int: [[UInt8]]] = [:]
        for column in cells.columns {
            groups[column.group, default: []] += [cells.page.bytes(of: row, in: column.pieces)].compactMap { $0 }
        }
        let known = groups.values.filter { !$0.isEmpty }
        return groups.mapValues { values in
            if values.isEmpty { return .nothing }
            if !allSame(values) { return .unlike }
            if known.count < 2 || !known.allSatisfy(allSame) { return .alike }
            return allSame(known.flatMap { $0 }) ? .groupsAlike : .groupsDiffer
        }
    }

    func testRandomColumnsAgainstThePlainWay() throws {
        var dice = StructureSample.Dice(state: 3406), seen: [StructureAnswer: Int] = [:]
        let types: [StructureType] = [.value(.int8), .value(.float), .value(.double), .text(4), .bytes(3), .pointer(nil),
                                      .value(.uint32), .value(.float)]
        // Quarters: every distance and the tolerance are exact.
        let settings = try StructureCompareSettings(tolerance: .apart(0.25)), numbers = [1, 1.25, 1.5, -0.0, 0, .nan, .infinity]
        for _ in 0..<150 {
            let page = try StructureSample.page(types), spread = Int.random(in: 1...3, using: &dice)
            let columns = (0..<Int.random(in: 1...9, using: &dice)).map { id in
                var bytes: [UInt8] = []
                for type in types {
                    let number = numbers[Int.random(in: 0..<spread, using: &dice) + (spread < 3 ? [0, 3, 5][id % 3] : 0)]
                    let byte = UInt8.random(in: 0..<UInt8(spread), using: &dice)
                    switch type {
                    case .value(.float): bytes += StructureSample.bytes(Float(number))
                    case .value(.double): bytes += StructureSample.bytes(number)
                    case .text: bytes += [65, byte, UInt8.random(in: 0...1, using: &dice), 7]
                    default: bytes += Array(repeating: byte, count: type.size)
                    }
                }
                // Missing, cut short, or whole.
                let fate = Int.random(in: 0..<8, using: &dice)
                return StructureColumn(id: id, group: Int.random(in: 0..<3, using: &dice),
                                       pieces: [fate == 0 ? nil : fate == 1 ? Array(bytes.prefix(12)) : bytes])
            }
            let cells = try StructureCells(page: page, columns: columns)
            let compared = try XCTUnwrap(StructureCompared(cells, settings))
            var between: [Int] = [], within: [Int] = []
            for row in types.indices {
                let wanted = plain(cells, row: row, 0.25)
                for (group, answer) in wanted {
                    XCTAssertEqual(compared.answer(row: row, group: group), answer, "\(types[row]) \(columns)")
                    seen[answer, default: 0] += 1
                }
                if wanted.values.contains(.groupsDiffer) { between.append(row) }
                if wanted.values.contains(.unlike) { within.append(row) }
            }
            XCTAssertEqual(compared.rows(.betweenGroups), between)
            XCTAssertEqual(compared.rows(.withinGroup), within)
        }
        for answer in StructureAnswer.allCases { XCTAssertGreaterThan(seen[answer] ?? 0, 50, "\(answer) is hardly tried") }
    }

    func testNextAndPreviousRow() throws {
        let page = try StructureSample.page(Array(repeating: .value(.uint8), count: 6))
        // Rows 1 and 4 tell the groups apart, 2 and 5 differ within the first one.
        let columns = [(0, [0, 1, 1, 0, 1, 1]), (0, [0, 1, 2, 0, 1, 2]), (1, [0, 2, 1, 0, 2, 1])].enumerated().map { at, column in
            StructureColumn(id: at, group: column.0, pieces: [column.1.map { UInt8($0) }])
        }
        let compared = try XCTUnwrap(StructureCompared(StructureCells(page: page, columns: columns)))
        XCTAssertEqual(compared.rows(.betweenGroups), [1, 4])
        XCTAssertEqual(compared.rows(.withinGroup), [2, 5])
        XCTAssertEqual([nil, 0, 1, 3, 4, 99].map { compared.next(after: $0, .betweenGroups) }, [1, 1, 4, 4, nil, nil])
        XCTAssertEqual([nil, 5, 4, 1, 0].map { compared.previous(before: $0, .betweenGroups) }, [4, 4, 1, nil, nil])
        XCTAssertEqual(compared.next(after: 2, .withinGroup), 5)
        XCTAssertEqual(compared.previous(before: 2, .withinGroup), nil)
    }

    func testABigStructureIsQuickAndCanBeStopped() throws {
        let types = (0..<10_000).map { [StructureType.value(.float), .value(.int32), .pointer(nil), .text(8)][$0 % 4] }
        let page = try StructureSample.page(types)
        XCTAssertEqual(page.rows.count, 10_000)
        XCTAssertGreaterThan(page.pieces.count, 0)
        // Every float cell has bytes of its own within the tolerance; every hundredth row tells the groups apart.
        let columns = (0..<64).map { id in
            var bytes: [UInt8] = []
            for at in types.indices {
                let mark = at % 100 == 0 ? id % 16 : 0
                switch at % 4 {
                case 0: bytes += StructureSample.bytes(Float(1_000 + mark) + Float(id) * 0.001)
                case 1: bytes += StructureSample.bytes(Int32(at))
                case 2: bytes += StructureSample.bytes(UInt64(at))
                default: bytes += [65, 66, 0, UInt8(id), 0, 0, 0, 0]
                }
            }
            let pieces = page.pieces.map { piece in Array(bytes[Int(piece.path.offset)..<Int(piece.path.offset) + piece.size]) as [UInt8]? }
            return StructureColumn(id: id, group: id % 16, pieces: pieces)
        }
        let cells = try StructureCells(page: page, columns: columns), settings = try StructureCompareSettings(tolerance: .apart(0.1))
        var best = UInt64.max, asked = 0
        for _ in 0..<3 {
            // Time of this thread, not of the wall: a stall of the Mac does not count.
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let compared = try XCTUnwrap(StructureCompared(cells, settings) { asked += 1; return false })
            best = min(best, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
            XCTAssertEqual(compared.rows(.betweenGroups), (0..<100).map { $0 * 100 })
            XCTAssertEqual(compared.rows(.withinGroup), [])
        }
        print("STRUCTURE COMPARE 10,000 x 64: \(best / 1_000_000) ms")
        XCTAssertLessThan(best, 1_000_000_000)
        XCTAssertGreaterThan(asked, 3 * 100, "asked again and again")

        var calls = 0
        XCTAssertTrue(StructureCompared(cells, settings) { calls += 1; return calls == 10 } == nil)
        XCTAssertEqual(calls, 10, "nothing goes on after a stop")
        calls = 0
        XCTAssertTrue(StructureCompared(cells, settings) { calls += 1; return true } == nil)
        XCTAssertEqual(calls, 1)
    }

    // MARK: Words

    func testWords() {
        XCTAssertEqual(StructureAnswer.allCases.map(StructureCompareWords.answer), [
            "Nothing to compare", "Alike in this group", "Different within this group",
            "Alike in this group and the same in the others", "Alike in each group, but the groups differ",
        ])
        let refusals: [(StructureCompareRefusal, String)] = [
            (.noColumns, "Add an address to compare."), (.tooManyColumns(limit: 64), "64 addresses can be compared at most."),
            (.tooManyGroups(limit: 16), "There can be 16 groups at most."), (.sameColumnTwice, "This address is in the comparison already."),
            (.tolerance, "The tolerance must be zero or more. As a share of the number it must be less than a half."),
            (.tooManyWatched(limit: 10_000), "10,000 fields can be watched at most."),
            (.tooMuchKept(limit: 128 << 20),
             "Some fields are not watched: the kept values would need more than 128 MB. Watch fewer fields or addresses."),
        ]
        for (refusal, words) in refusals { XCTAssertEqual(StructureCompareWords.refusal(refusal, locale: english), words) }
        XCTAssertEqual(StructureCompareWords.change(StructureChange(before: [1], times: 1, round: 2), locale: english), "Changed once, in round 2")
        XCTAssertEqual(StructureCompareWords.change(StructureChange(before: [1], times: 1_000, round: 1_200), locale: english),
                       "Changed 1,000 times, last in round 1,200")
        XCTAssertEqual(StructureDifference.allCases.map(StructureCompareWords.noMore),
                       ["No more fields that tell the groups apart.", "No more fields that differ within a group."])
    }
}
