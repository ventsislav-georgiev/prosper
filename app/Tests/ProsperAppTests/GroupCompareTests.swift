import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3512: which of the processor's numbers tell two groups of touched addresses apart. All records are made up.
final class GroupCompareTests: XCTestCase {
    private typealias Number = GroupCompareNumber
    private let english = Locale(identifier: "en_US")

    private func record(_ group: GroupCompareGroup?, _ numbers: [Number: UInt64] = [:], address: UInt64 = 0) -> GroupCompareRecord {
        GroupCompareRecord(address: address, group: group) { numbers[$0] }
    }

    /// One record for each value of this number; nil: not read.
    private func records(_ group: GroupCompareGroup?, _ number: Number, _ values: [UInt64?]) -> [GroupCompareRecord] {
        values.map { value in GroupCompareRecord(address: 0, group: group) { $0 == number ? value : nil } }
    }

    private func compared(_ records: [GroupCompareRecord], _ readable: [Range<UInt64>] = [], line: UInt = #line) throws -> GroupCompared {
        try XCTUnwrap(GroupCompared(records, readable: readable), line: line)
    }

    private func answer(_ number: Number, _ records: [GroupCompareRecord], _ readable: [Range<UInt64>] = [], line: UInt = #line) throws -> GroupCompareAnswer {
        try XCTUnwrap(compared(records, readable, line: line).answers.first { $0.number == number }, line: line)
    }

    private func side(_ value: UInt64, _ count: Int, of read: Int, others: Int, of othersRead: Int) -> GroupCompareSide {
        GroupCompareSide(value: value, count: count, read: read, others: others, othersRead: othersRead)
    }

    private func refusal(_ records: [GroupCompareRecord], _ readable: [Range<UInt64>] = []) -> GroupCompareRefusal? {
        do { _ = try GroupCompared(records, readable: readable); return nil } catch { return error }
    }

    /// Four friends of team 1 and nine others of team 2. X1 is an object of its own in each, X2 the same everywhere.
    private func teams(_ friends: GroupCompareGroup?, _ others: GroupCompareGroup?) -> [GroupCompareRecord] {
        (0..<13).map { at in
            record(at < 4 ? friends : others, [.x1: 0x10_0000 + UInt64(at) * 64, .x2: 7, .x8: at < 4 ? 1 : 2], address: 0x20_0000 + UInt64(at) * 64)
        }
    }

    // What tells them apart.

    func testATeamNumberComesFirstAndNothingIsLeftOut() throws {
        let all = try compared(teams(.one, .two)), best = try XCTUnwrap(all.answers.first)
        XCTAssertEqual([all.first, all.second], [4, 9])
        XCTAssertEqual(best.number, .x8)
        XCTAssertEqual(best.first, side(1, 4, of: 4, others: 0, of: 9))
        XCTAssertEqual(best.second, side(2, 9, of: 9, others: 0, of: 4))
        XCTAssertNil(best.nothing)
        XCTAssertEqual(best.kind, .small)
        XCTAssertEqual(all.answers.count, 33)
        XCTAssertEqual(Set(all.answers.map(\.number)), Set(Number.allCases))
        // Those that say nothing, each with its reason: the ones that were read before the ones that were not.
        XCTAssertEqual(all.answers.dropFirst().prefix(4).map(\.number), [.x1, .x2, .address, .x0])
        XCTAssertEqual(all.answers.dropFirst().prefix(4).map(\.nothing), [.unlike, .same, .unlike, .notRead])
        XCTAssertEqual(all.answers.filter { $0.nothing == nil }.count, 1)
    }

    func testOneAccidentalEqualValueDoesNotThrowANumberOut() throws {
        var all = teams(.one, .two)
        all[12] = record(.two, [.x1: 0x30_0000, .x2: 7, .x8: 1])
        let best = try XCTUnwrap(compared(all).answers.first)
        XCTAssertEqual(best.number, .x8)
        XCTAssertNil(best.nothing)
        XCTAssertEqual(best.first, side(1, 4, of: 4, others: 1, of: 9))
        XCTAssertEqual(best.second, side(2, 8, of: 9, others: 0, of: 4))
    }

    func testTheOrderIsHowWellThenHowManyThenTheFixedOne() throws {
        // X3: 2 of 3 against none. X4, X5, SP and the address: all against none. X6: the same, read in fewer.
        let one = (0..<3).map { at in record(.one, [.x3: at < 2 ? 1 : 9, .x4: 1, .x5: 1, .x6: 1, .sp: 1], address: 1) }
        let two = (0..<3).map { at in
            GroupCompareRecord(address: 2, group: .two) { [.x3: 20 + UInt64(at), .x4: 2, .x5: 2, .x6: at == 0 ? nil : 2, .sp: 2][$0] ?? nil }
        }
        XCTAssertEqual(try compared(one + two).answers.prefix(6).map(\.number), [.x4, .x5, .sp, .address, .x6, .x3])
    }

    /// Group 2 alone may share the value.
    func testEitherGroupCanBeTheOneThatIsAlike() throws {
        let found = try answer(.x8, records(.one, .x8, [1, 2, 3]) + records(.two, .x8, [5, 5, 5, 5]))
        XCTAssertNil(found.nothing)
        XCTAssertEqual(found.first, side(1, 1, of: 3, others: 0, of: 4))
        XCTAssertEqual(found.second, side(5, 4, of: 4, others: 0, of: 3))
    }

    func testWhatTellsNothing() throws {
        func nothing(_ one: [UInt64?], _ two: [UInt64?], line: UInt = #line) throws -> GroupCompareNothing? {
            try answer(.x8, records(.one, .x8, one) + records(.two, .x8, two), line: line).nothing
        }
        XCTAssertEqual(try nothing([7, 7], [7, 7, 7]), .same)
        XCTAssertEqual(try nothing([1, 2], [3, 4, 5]), .unlike)
        XCTAssertEqual(try nothing([1, 1, 2, 2], [1, 2]), .even)
        // #3529: what the sentences may not say: that all records are so, or that no value at all is more common in one group.
        XCTAssertEqual(try nothing([1, nil], [2, 3]), .unlike)
        XCTAssertEqual(try nothing([7, nil], [7, 7]), .same)
        XCTAssertEqual(try nothing([1, 1, 1, 2, 2], [1, 1, 1, 3, 3]), .even)
        XCTAssertEqual(try nothing([5], [5, 6, 7]), .even)
        XCTAssertEqual(try nothing([1, 1], [nil, nil]), .notRead)
        XCTAssertEqual(try nothing([nil, nil], [nil, nil]), .notRead)
        XCTAssertNil(try nothing([1, 1, 2], [1, 2, 2]))
    }

    /// Of two values that are equally common: the one the other group has less often, then the lower.
    func testEquallyCommonValues() throws {
        let found = try answer(.x8, records(.one, .x8, [3, 3, 4, 4, 6, 6]) + records(.two, .x8, [3, 9]))
        XCTAssertEqual(found.first, side(4, 2, of: 6, others: 0, of: 2))
    }

    // The groups.

    func testOneMarkedGroupIsEnoughWhicheverItIs() throws {
        let both = try compared(teams(.one, .two))
        XCTAssertEqual(try compared(teams(.one, nil)), both)
        XCTAssertEqual(try compared(teams(nil, .two)), both)
        // The friends are group 2 now: the same answers in the same order, with the sides changed.
        let mirrored = try compared(teams(nil, .one))
        XCTAssertEqual(try compared(teams(.two, nil)), mirrored)
        XCTAssertEqual(mirrored.answers.map(\.number), both.answers.map(\.number))
        XCTAssertEqual(mirrored.answers.map(\.first), both.answers.map(\.second))
        XCTAssertEqual(mirrored.answers.map(\.second), both.answers.map(\.first))
        XCTAssertEqual(mirrored.answers.map(\.nothing), both.answers.map(\.nothing))
    }

    func testUnmarkedRecordsAreLeftOutWhenBothAreMarked() throws {
        let marked = teams(.one, .two)
        XCTAssertEqual(try compared(marked + records(nil, .x8, [1, 1, 1, 50])), try compared(marked))
    }

    func testReasonsInsteadOfAnAnswer() {
        XCTAssertEqual(refusal([]), .nothingMarked)
        XCTAssertEqual(refusal(teams(nil, nil)), .nothingMarked)
        XCTAssertEqual(refusal(teams(.one, .one)), .onlyGroup(.one))
        XCTAssertEqual(refusal(teams(.two, .two)), .onlyGroup(.two))
        XCTAssertEqual(refusal(teams(.one, .two), [10..<20, 5..<8]), .ranges)
        XCTAssertEqual(refusal(teams(.one, .two), [10..<20, 19..<30]), .ranges)
        XCTAssertNil(refusal(teams(.one, .two), [10..<20, 20..<30]))
    }

    func testAGroupOfOne() throws {
        let found = try answer(.x8, records(.one, .x8, [1]) + records(.two, .x8, [2, 2, 2]))
        XCTAssertNil(found.nothing)
        XCTAssertEqual(found.first, side(1, 1, of: 1, others: 0, of: 3))
        XCTAssertEqual(GroupCompareWords.lone(found), "It was read in only one record of group 1. One record proves little.")
        // One against one: different is all there is to say.
        XCTAssertNil(try answer(.x8, records(.one, .x8, [1]) + records(.two, .x8, [2])).nothing)
        // An object of its own in every record is no mark of the one.
        XCTAssertEqual(try answer(.x8, records(.one, .x8, [1]) + records(.two, .x8, [2, 3, 4])).nothing, .unlike)
    }

    func testAMissingNumberIsNotCounted() throws {
        let found = try answer(.x8, records(.one, .x8, [0, 0, nil, nil, nil]) + records(.two, .x8, [5, 5, nil]))
        XCTAssertEqual(found.first, side(0, 2, of: 2, others: 0, of: 2))
        XCTAssertEqual(found.second, side(5, 2, of: 2, others: 0, of: 2))
        XCTAssertEqual([found.read, found.records], [4, 8])
        XCTAssertNil(try answer(.x8, records(.one, .x8, [nil]) + records(.two, .x8, [5])).first)
    }

    func testTheOrderOfTheRecordsChangesNothing() throws {
        var dice = CompareSample.Dice(state: 3512)
        var all = table(&dice)
        all += teams(.one, .two)
        let ranges: [Range<UInt64>] = [0x10_0000..<0x20_0000]
        let before = try compared(all, ranges)
        for _ in 0..<20 {
            all.shuffle(using: &dice)
            XCTAssertEqual(try compared(all, ranges), before)
        }
        XCTAssertEqual(try compared(all.reversed(), ranges), before)
    }

    // What the numbers look like.

    func testSmallNumbersAndReadableAddresses() throws {
        func kind(_ values: [UInt64?], _ readable: [Range<UInt64>] = [], line: UInt = #line) throws -> GroupCompareKind? {
            let found = try answer(.x8, records(.one, .x8, values) + records(.two, .x8, values), readable, line: line)
            XCTAssertEqual(found.columns != nil, found.kind == .readable && !values.contains(nil), line: line)
            return found.kind
        }
        XCTAssertEqual(try kind([0, 65_535]), .small)
        XCTAssertNil(try kind([0, 65_536]))
        XCTAssertNil(try kind([nil]))
        let ranges: [Range<UInt64>] = [0x10_0000..<0x10_4000, 0x10_4000..<0x10_8000, 0x20_0000..<0x20_4000]
        XCTAssertNil(try kind([0x10_0000]), "nothing is said without ranges")
        XCTAssertEqual(try kind([0x10_0000, 0x10_3FFF, 0x10_4000, 0x10_7FFF, 0x20_0000, 0x20_3FFF], ranges), .readable)
        XCTAssertEqual(try kind([0x10_0000, nil], ranges), .readable)
        for outside: UInt64 in [0xF_FFFF, 0x10_8000, 0x1F_FFFF, 0x20_4000] { XCTAssertNil(try kind([0x10_0000, outside], ranges), "\(outside)") }
        let ends: [Range<UInt64>] = [0..<16, UInt64.max - 16..<UInt64.max]
        XCTAssertEqual(try kind([0, 15, UInt64.max - 16, UInt64.max - 1], ends), .readable)
        XCTAssertEqual(try kind([0, 16], ends), .small)
        XCTAssertNil(try kind([UInt64.max - 17], ends))
        XCTAssertNil(try kind([UInt64.max], ends))
    }

    func testTheListsForTheStructureCompare() throws {
        let range: [Range<UInt64>] = [1000..<9000]
        func columns(_ one: Int, _ two: Int) throws -> GroupCompareColumns {
            let values = (0..<(one + two)).map { UInt64(1000 + $0) }
            // Each address twice, and the highest first: it is taken once.
            let all = records(.one, .x8, values.prefix(one).reversed() + values.prefix(one)) + records(.two, .x8, values.suffix(two).reversed())
            let found = try XCTUnwrap(answer(.x8, all, range).columns)
            XCTAssertTrue(StructureWaySearch(addresses: found.addresses, groups: found.groups) != nil, "\(one), \(two)")
            XCTAssertEqual(found.addresses, Array(values.prefix(one).prefix(found.first) + values.suffix(two).prefix(found.second)))
            XCTAssertEqual(found.groups, Array(repeating: 0, count: found.first) + Array(repeating: 1, count: found.second))
            XCTAssertEqual(found.there, one + two)
            return found
        }
        for (one, two, first, second) in [(1, 1, 1, 1), (4, 9, 4, 9), (32, 32, 32, 32), (40, 24, 40, 24), (40, 25, 39, 25), (100, 100, 32, 32), (100, 1, 63, 1), (1, 100, 1, 63)] {
            let found = try columns(one, two)
            XCTAssertEqual([found.first, found.second], [first, second], "\(one), \(two)")
            XCTAssertEqual(GroupCompareWords.columns(found, locale: english) == nil, one + two <= 64)
        }
        XCTAssertEqual(GroupCompareWords.columns(try columns(1000, 25), locale: english),
                       "64 of 1,025 addresses can be compared: the lowest 39 from group 1 and the lowest 25 from group 2")
    }

    // Limits.

    func testTenThousandRecordsAndNoMore() throws {
        var dice = CompareSample.Dice(state: 1)
        var all = (0..<10_000).map { at in GroupCompareRecord(address: dice.next(), group: at % 2 == 0 ? .one : .two) { $0 == .x8 ? UInt64(at % 2) : dice.next() } }
        let found = try compared(all)
        XCTAssertEqual(found.answers.first?.number, .x8)
        XCTAssertEqual(found.answers.first?.first, side(0, 5000, of: 5000, others: 0, of: 5000))
        all.append(record(nil))
        XCTAssertEqual(refusal(all), .tooManyRecords(limit: 10_000), "unmarked ones count too")
    }

    func testItCanBeStopped() throws {
        var asked = 0
        XCTAssertTrue(try GroupCompared(teams(.one, .two), isCancelled: { asked += 1; return true }) == nil)
        XCTAssertEqual(asked, 1)
        asked = 0
        XCTAssertTrue(try GroupCompared(teams(.one, .two), isCancelled: { asked += 1; return asked == 20 }) == nil)
        XCTAssertEqual(asked, 20, "it is asked between the numbers too")
    }

    // The words.

    func testTheSentences() throws {
        let locale = english
        func both(_ number: Number, _ one: [UInt64?], _ two: [UInt64?]) throws -> [String] {
            let found = try answer(number, records(.one, number, one) + records(.two, number, two))
            return GroupCompareGroup.allCases.map { GroupCompareWords.answer(found, from: $0, locale: locale) }
        }
        XCTAssertEqual(try both(.x8, [1, 1, 1, 1], Array(repeating: 2, count: 9)),
                       ["X8: 4 of 4 in group 1 have 1, 0 of 9 in group 2", "X8: 9 of 9 in group 2 have 2, 0 of 4 in group 1"])
        XCTAssertEqual(try both(.sp, [65_535], [65_536, nil]), ["SP: 1 of 1 in group 1 has 65,535, 0 of 1 in group 2", "SP: 1 of 1 in group 2 has 0x10000, 0 of 1 in group 1"])
        XCTAssertEqual(try both(.x30, [UInt64.max], [nil]), ["X30: 1 of 1 in group 1 has 0xFFFFFFFFFFFFFFFF, not read in group 2", "X30: not read in group 2"])
        XCTAssertEqual(try both(.x0, Array(repeating: 1, count: 1200), [1]).first, "X0: 1,200 of 1,200 in group 1 have 1, 1 of 1 in group 2")
        XCTAssertEqual(Number.allCases.map(GroupCompareWords.name), (0...30).map { "X\($0)" } + ["SP", "Address"])

        let part = try answer(.x8, records(.one, .x8, [1, nil]) + records(.two, .x8, [1, 2]))
        XCTAssertEqual(GroupCompareWords.read(part, locale: locale), "Read in 3 of 4 records")
        XCTAssertEqual(GroupCompareWords.lone(part), "It was read in only one record of group 1. One record proves little.")
        let full = try answer(.x8, teams(.one, .two))
        XCTAssertNil(GroupCompareWords.read(full, locale: locale))
        XCTAssertNil(GroupCompareWords.lone(full))
        XCTAssertEqual(GroupCompareWords.lone(try answer(.x8, records(.one, .x8, [1, 1]) + records(.two, .x8, [2]))),
                       "It was read in only one record of group 2. One record proves little.")
        XCTAssertEqual(GroupCompareWords.lone(try answer(.x8, records(.one, .x8, [1]) + records(.two, .x8, [2]))),
                       "It was read in only one record of each group. One record proves little.")

        XCTAssertEqual(GroupCompareKind.allCases.map(GroupCompareWords.kind), ["A small number, may be a team or a kind", "An address that can be read"])
        XCTAssertEqual(GroupCompareNothing.allCases.map(GroupCompareWords.nothing), [
            "Not read in at least one of the groups", "The same in every record where it was read", "Different in every record where it was read",
            "The value that most records of a group share is no rarer in the other group",
        ])
        let refusals: [GroupCompareRefusal] = [.tooManyRecords(limit: 10_000), .nothingMarked, .onlyGroup(.one), .onlyGroup(.two), .ranges]
        XCTAssertEqual(refusals.map { GroupCompareWords.refusal($0, locale: locale) }, [
            "10,000 records can be compared at most.", "Mark some records as group 1 or group 2.",
            "All records are in group 1. Leave some out of it to compare.", "All records are in group 2. Leave some out of it to compare.",
            "The readable memory could not be told from the rest.",
        ])
    }

    /// The counts are there, no value and no address, in decimal or in hex.
    func testTheDebugTextHoldsCountsOnly() throws {
        let secret: UInt64 = 0x1234_5678_9ABC
        let all = [GroupCompareGroup.one, .one, .two].map { group in GroupCompareRecord(address: secret, group: group) { _ in secret } }
        let found = try compared(all, [secret..<secret + 1]), best = try XCTUnwrap(found.answers.first)
        let values: [Any] = [all[0], found, best, try XCTUnwrap(best.first), try XCTUnwrap(best.columns)]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for text in ["\(value)", String(reflecting: value), dumped] {
                XCTAssertFalse(text.contains("\(secret)") || text.lowercased().contains(String(secret, radix: 16)), text)
            }
        }
        XCTAssertEqual(values.map { "\($0)" }, [
            "GroupCompareRecord(33 numbers)", "GroupCompared(2 and 1 records, 33 answers)", "GroupCompareAnswer(read in 3 of 3)",
            "GroupCompareSide(2 of 2, others 1 of 1)", "GroupCompareColumns(1 and 1 of 2)",
        ])
    }

    // Against a slow way.

    /// Up to 24 records, few different values, some missing.
    private func table(_ dice: inout CompareSample.Dice) -> [GroupCompareRecord] {
        let groups: [GroupCompareGroup?] = [.one, .two, nil]
        return (0..<Int.random(in: 1...24, using: &dice)).map { _ in
            let group = groups.randomElement(using: &dice) ?? nil
            return GroupCompareRecord(address: UInt64.random(in: 0...2, using: &dice), group: group) { number in
                Int.random(in: 0...5, using: &dice) == 0 ? nil : UInt64.random(in: 0...UInt64(number.rawValue % 7), using: &dice)
            }
        }
    }

    func testTheSameAsASlowLoop() throws {
        var dice = CompareSample.Dice(state: 9), judged = 0
        for round in 0..<200 {
            let all = table(&dice)
            var one = all.filter { $0.group == .one }, two = all.filter { $0.group == .two }
            let rest = all.filter { $0.group == nil }
            if one.isEmpty, two.isEmpty { XCTAssertEqual(refusal(all), .nothingMarked); continue }
            if one.isEmpty { one = rest } else if two.isEmpty { two = rest }
            if one.isEmpty || two.isEmpty { XCTAssertEqual(refusal(all), .onlyGroup(one.isEmpty ? .two : .one)); continue }
            judged += 1
            var slow: [(number: Number, how: Double, read: Int)] = []
            let found = try compared(all)
            for number in Number.allCases {
                let a = one.compactMap { $0[number] }, b = two.compactMap { $0[number] }
                let first = slowSide(a, b), second = slowSide(b, a)
                let answer = try XCTUnwrap(found.answers.first { $0.number == number })
                XCTAssertEqual(answer.first, first, "\(round), \(number)")
                XCTAssertEqual(answer.second, second, "\(round), \(number)")
                let isPair = a.count == 1 && b.count == 1
                let shared = [first, second].compactMap { $0 }.filter { $0.othersRead > 0 && ($0.count > 1 || isPair) }
                let how: Double = shared.map { (one: GroupCompareSide) -> Double in
                    let mine = Double(one.count) / Double(one.read), its = Double(one.others) / Double(one.othersRead)
                    return mine - its
                }.max() ?? 0
                XCTAssertEqual(answer.nothing == nil, how > 1e-9, "\(round), \(number)")
                slow.append((number, max(0, how), a.count + b.count))
            }
            // Shares of at most 24 records are equal or further apart than this.
            slow.sort { x, y in
                abs(x.how - y.how) > 1e-9 ? x.how > y.how : x.read != y.read ? x.read > y.read : x.number.rawValue < y.number.rawValue
            }
            XCTAssertEqual(found.answers.map(\.number), slow.map(\.number), "\(round)")
        }
        XCTAssertGreaterThan(judged, 100)
    }

    private func slowSide(_ mine: [UInt64], _ others: [UInt64]) -> GroupCompareSide? {
        var best: GroupCompareSide?
        for value in mine {
            let one = side(value, mine.filter { $0 == value }.count, of: mine.count, others: others.filter { $0 == value }.count, of: others.count)
            guard let old = best else { best = one; continue }
            if (-one.count, one.others, one.value) < (-old.count, old.others, old.value) { best = one }
        }
        return best
    }
}
