import Foundation
import XCTest
@testable import ProcessMemoryCore

/// #3472: the search along pointers, over made-up memory. Nothing is read of any program.
final class ProcessMemoryStructureWaysTests: XCTestCase {
    private static let a: UInt64 = 0x1_0100_0000, b = a + 0x1000, c = a + 0x2000, d = a + 0x3000
    private static let four = [a, b, c, d], two = [0, 0, 1, 1]

    private struct Memory {
        var bytes: [UInt64: UInt8] = [:]
        mutating func room(_ address: UInt64, _ count: Int = 256) { for at in 0..<UInt64(count) { bytes[address + at] = 0 } }
        mutating func put(_ number: some FixedWidthInteger, _ address: UInt64) {
            withUnsafeBytes(of: number.littleEndian) { for (at, byte) in $0.enumerated() { bytes[address + UInt64(at)] = byte } }
        }
        func read(_ spot: MemorySpot) -> [UInt8]? {
            let found = (0..<spot.count).compactMap { bytes[spot.address + UInt64($0)] }
            return found.count == spot.count ? found : nil
        }
    }

    /// To the end; `before` sees each question, and can change the memory.
    @discardableResult
    private func run(_ search: inout StructureWaySearch, _ memory: inout Memory, _ before: (StructureWaySearch, [MemorySpot], inout Memory) -> Void = { _, _, _ in },
                     file: StaticString = #filePath, line: UInt = #line) -> Int {
        for number in 0..<5_000 {
            let spots = search.question()
            if spots.isEmpty {
                XCTAssertTrue(search.isDone, file: file, line: line)
                return number
            }
            XCTAssertLessThanOrEqual(spots.count, 1_000, file: file, line: line)
            XCTAssertLessThanOrEqual(spots.reduce(0) { $0 + $1.count }, 1 << 20, file: file, line: line)
            before(search, spots, &memory)
            let now = memory
            search.take(spots.map(now.read))
        }
        XCTFail("it never stops asking", file: file, line: line)
        return 0
    }
    private func search(_ addresses: [UInt64] = four, _ groups: [Int] = two, steps: Int = 2, bytes: Int = 256, limits: StructureWayLimits = StructureWayLimits()) throws -> StructureWaySearch {
        try XCTUnwrap(StructureWaySearch(addresses: addresses, groups: groups, settings: XCTUnwrap(StructureWaySettings(bytes: bytes, steps: steps)), limits: limits))
    }
    private func texts(_ search: StructureWaySearch) -> [String] { search.found.map { "\(StructureWords.path($0.path)) \($0.type)" } }

    /// Each object leads to one of its own, that to a second one and that to a third.
    private func chain(_ objects: [UInt64] = four) -> Memory {
        var memory = Memory()
        for (at, object) in objects.enumerated() {
            let isFirst = at < objects.count / 2, first = object + 0x100000, second = object + 0x200000, third = object + 0x300000
            for place in [object, first, second, third] { memory.room(place) }
            memory.put(Int32(isFirst ? 7 : 8), object + 0xC)
            memory.put(first, object + 0x18)
            memory.put(Int32(isFirst ? 1 : 2), first + 0x40)
            memory.put(Int32(at), first + 0x44)                         // not alike within a group
            memory.put(second, first + 0x20)
            memory.put(Float(isFirst ? 1.5 : 2.5).bitPattern, second + 0x10)
            memory.put(third, second + 0x8)
            memory.put(Double(isFirst ? 0.1 : 0.3).bitPattern, third + 0x30)
        }
        return memory
    }

    func testItFindsWaysOfOneTwoAndThreeSteps() throws {
        var memory = chain(), three = try search(steps: 3)
        run(&three, &memory)
        XCTAssertEqual(texts(three), ["+C int32", "+18 → +40 int32", "+18 → +20 → +10 float", "+18 → +20 → +8 → +30 double"])
        XCTAssertEqual(three.found.map(\.reason), [.small, .small, .decimal, .decimal])
        XCTAssertEqual(three.found.first?.values, [[7, 0, 0, 0], [7, 0, 0, 0], [8, 0, 0, 0], [8, 0, 0, 0]])
        XCTAssertEqual([three.seen, three.dropped, three.gone], [256, 0, 0])
        XCTAssertFalse(three.isCut)
        var one = try search(steps: 1)
        run(&one, &memory)
        XCTAssertEqual(texts(one), ["+C int32", "+18 → +40 int32"])
    }

    func testAValueThatDiffersWithinAGroupIsNone() throws {
        var memory = chain(), search = try search()
        memory.put(Int32(9), Self.b + 0xC)
        run(&search, &memory)
        XCTAssertFalse(texts(search).contains { $0.contains("+C ") || $0.contains("+44") })
        XCTAssertTrue(texts(search).contains("+18 → +40 int32"))
        // Decimals by the tolerance of the comparison: these are alike.
        memory.put(Float(1.5).nextUp.bitPattern, Self.b + 0x200000 + 0x10)
        var again = try self.search()
        run(&again, &memory)
        XCTAssertTrue(texts(again).contains("+18 → +20 → +10 float"))
    }

    /// One object in each group: every pointer differs between them, also behind the last step.
    func testAPointerIsNoValue() throws {
        var memory = chain([Self.a, Self.c]), search = try search([Self.a, Self.c], [0, 1], steps: 1)
        memory.put(Self.a + 0x100000 | 0x0081_0000_0000_0000 & ~(1 << 55), Self.a + 0x28)       // with a signature above it
        memory.put(Self.c + 0x100000 | 0x0012_0000_0000_0000, Self.c + 0x28)
        run(&search, &memory)
        XCTAssertEqual(texts(search).filter { !$0.contains("+44") }, ["+C int32", "+18 → +40 int32", "+28 → +40 int32"])
    }

    /// Two numbers side by side can look like an address. Nothing lies there, so they are numbers.
    func testNumbersThatLookLikeAPointerAreFound() throws {
        for steps in [1, 2] {
            var memory = chain(), search = try search(steps: steps)
            for (at, object) in Self.four.enumerated() {
                memory.put(Int32(100_000), object + 0x100000 + 0x60)
                memory.put(Int32(at < 2 ? 1 : 2), object + 0x100000 + 0x64)
            }
            run(&search, &memory)
            XCTAssertTrue(texts(search).contains("+18 → +64 int32"), "\(steps)")
            XCTAssertEqual(search.dropped, 0)
        }
    }

    func testACircleIsNotFollowed() throws {
        var memory = Memory()
        for (at, object) in Self.four.enumerated() {
            memory.room(object)
            memory.room(object + 0x100000)
            memory.put(object + 0x100000, object + 0x18)
            memory.put(object, object + 0x100000)                       // and back
            memory.put(Int32(at < 2 ? 1 : 2), object + 0x100000 + 0x40)
        }
        var search = try search(steps: 4)
        run(&search, &memory)
        XCTAssertEqual(texts(search), ["+18 → +40 int32"])
        XCTAssertEqual([search.seen, search.dropped], [128, 0])
        // One object alone goes back: the way ends there and is counted.
        memory.put(Self.a + 0x180000, Self.a + 0x100000)
        memory.room(Self.a + 0x180000)
        var other = try self.search(steps: 4)
        run(&other, &memory)
        XCTAssertEqual([other.seen, other.dropped], [128, 1])
    }

    func testAnObjectThatCannotBeReadEndsTheWay() throws {
        var memory = chain(), search = try search()
        for at in 0..<UInt64(256) { memory.bytes[Self.d + 0x100000 + at] = nil }
        run(&search, &memory)
        XCTAssertEqual(texts(search), ["+C int32"])
        XCTAssertEqual(search.dropped, 1)
        XCTAssertTrue(StructureWayWords.result(search, locale: Locale(identifier: "en_US")).contains("not to be read at every address: 1."))

        memory = chain()
        memory.put(UInt64(0), Self.d + 0x18)
        var empty = try self.search()
        run(&empty, &memory)
        XCTAssertEqual([empty.found.count, empty.dropped], [1, 1])

        var none = try self.search([Self.a, Self.b, Self.c, 0x5000])
        run(&none, &memory)
        XCTAssertEqual([none.seen, none.found.count], [0, 0])
        XCTAssertEqual(StructureWayWords.result(none, locale: Locale(identifier: "en_US")), "One of the addresses cannot be read, so there is nothing to compare.")
        var end = try self.search([Self.a, UInt64.max - 3], [0, 1])
        run(&end, &memory)
        XCTAssertEqual(end.seen, 0)
    }

    /// 16 bytes before the end of what can be read.
    func testAnObjectAtTheEndOfItsMemoryIsReadUpToThere() throws {
        var memory = chain([Self.a, Self.c])
        let end = Self.b + 0x1000 - 16
        memory.room(end, 16)
        memory.put(Int32(9), end + 0xC)
        for at in 0..<UInt64(16) { memory.bytes[Self.b + 0x1000 + at] = nil }
        var search = try search([Self.a, end], [0, 1])
        run(&search, &memory)
        XCTAssertEqual(texts(search), ["+C int32"])
        XCTAssertEqual([search.seen, search.dropped], [4, 60])
    }

    func testALimitEndsItAndIsTold() throws {
        var limits = StructureWayLimits(), memory = chain()
        limits.ways = 100
        var search = try search(limits: limits)
        run(&search, &memory)
        XCTAssertTrue(search.isCut)
        XCTAssertEqual(search.seen, 100)
        XCTAssertEqual(texts(search), ["+C int32", "+18 → +40 int32"])
        XCTAssertEqual(StructureWayWords.result(search, limits: limits, locale: Locale(identifier: "en_US")),
                       "2 ways tell the groups apart. Looked at 100 ways. There may be more: the search stops at 100 ways, at 2,000 found, or when too many pointers wait to be followed.")
        limits = StructureWayLimits()
        limits.found = 1
        var few = try self.search(limits: limits)
        run(&few, &memory)
        XCTAssertTrue(few.isCut)
        XCTAssertEqual(texts(few), ["+C int32"])
        limits.found = 3
        var exact = try self.search(limits: limits)
        run(&exact, &memory)
        XCTAssertEqual(exact.found.count, 3)
        XCTAssertFalse(exact.isCut, "all there are")
        XCTAssertEqual([StructureWayLimits().ways, StructureWayLimits().found, StructureWayLimits().waiting], [200_000, 2_000, 16 << 20])
    }

    /// #3495: 64 objects whose pointers lead to 1,024 numbers that look like pointers too. What the other program holds decides how many wait.
    func testThePointersThatWaitStayWithinTheirBytes() throws {
        var memory = Memory()
        let objects = (0..<64).map { Self.a + UInt64($0) * 0x1000 }, slots = UInt64(0)..<32
        for group in UInt64(0)..<2 {
            for slot in slots {
                let room = Self.a + 0x1000_0000 + group * 0x10_0000 + slot * 0x1000
                memory.room(room)
                for object in objects.indices where object % 2 == Int(group) { memory.put(room, objects[object] + slot * 8) }
                for inner in slots { memory.put(Self.a + 0x2000_0000 + group * 0x100_0000 + slot * 0x1000 + inner * 8, room + inner * 8) }
            }
        }
        func ways(_ limits: StructureWayLimits) throws -> (search: StructureWaySearch, most: Int) {
            var search = try search(objects, objects.indices.map { $0 % 2 }, steps: 1, limits: limits), most = 0
            run(&search, &memory) { search, _, _ in most = max(most, search.waiting) }
            XCTAssertEqual(search.waiting, 0, "nothing is left behind")
            return (search, most)
        }
        var limits = StructureWayLimits()
        let all = try ways(limits)
        XCTAssertEqual(all.search.found.count, 1_024)
        XCTAssertFalse(all.search.isCut)
        XCTAssertTrue(all.search.found.allSatisfy { $0.values.count == 64 && $0.values.allSatisfy { !$0.isEmpty } }, "from the second reading")
        // At least one address for each object, and not much more: no values.
        XCTAssertGreaterThan(all.most, 1_024 * 64 * 8)
        XCTAssertLessThan(all.most, 1_024 * 1_000)
        limits.waiting = 300_000
        let few = try ways(limits)
        XCTAssertGreaterThan(few.most, 0)
        XCTAssertLessThanOrEqual(few.most, 300_000)
        XCTAssertTrue(few.search.isCut)
        XCTAssertTrue(StructureWayWords.result(few.search, limits: limits, locale: Locale(identifier: "en_US")).contains("too many pointers wait"))
    }

    func testTheSecondReadingTakesAwayWhatChanged() throws {
        var memory = chain(), search = try search(), isChanged = false
        run(&search, &memory) { search, _, memory in
            guard search.isAgain, !isChanged else { return }
            isChanged = true
            memory.put(Int32(5), Self.a + 0xC)                          // no longer alike in its group
            memory.put(UInt64(0), Self.c + 0x100000 + 0x20)             // leads nowhere now
            for object in Self.four.suffix(2) { memory.put(Int32(6), object + 0x100000 + 0x40) }
        }
        XCTAssertTrue(isChanged)
        XCTAssertEqual(texts(search), ["+18 → +40 int32"])
        XCTAssertEqual(search.found.first?.values.last, [6, 0, 0, 0], "the values of the second reading")
        XCTAssertEqual(search.gone, 2)
    }

    func testTheSameTargetInEveryObjectIsNotFollowed() throws {
        var memory = chain()
        memory.room(Self.a + 0x500000)
        for object in Self.four { memory.put(Self.a + 0x500000, object + 0x80) }
        var search = try search(steps: 1)
        run(&search, &memory)
        XCTAssertEqual(search.seen, 128)
    }

    func testTheLargestObjectsFitIntoThePages() throws {
        var memory = Memory()
        let objects = (0..<64).map { Self.a + UInt64($0) * 0x2000 + 8 }
        for (at, object) in objects.enumerated() {
            memory.room(object, 4_096)
            memory.put(Int32(at % 2), object + 4_092)
        }
        var search = try search(objects, objects.indices.map { $0 % 2 }, steps: 4, bytes: 4_096)
        run(&search, &memory)
        XCTAssertEqual(texts(search), ["+FFC int32"])
    }

    func testAnswersOfAnotherNumberAreNone() throws {
        var search = try search()
        XCTAssertEqual(search.question().count, 4)
        search.take([[1]])
        XCTAssertEqual(search.question(), [])
        XCTAssertTrue(search.isDone && search.found.isEmpty)
        search.take([nil])
        XCTAssertEqual(search.question(), [])
    }

    func testWhatIsAllowed() {
        for (bytes, steps) in [(15, 2), (4_097, 2), (256, 0), (256, 5)] { XCTAssertTrue(StructureWaySettings(bytes: bytes, steps: steps) == nil) }
        XCTAssertEqual(StructureWaySettings(bytes: 256, steps: 2), .usual)
        XCTAssertTrue(StructureWaySearch(addresses: [Self.a, Self.b], groups: [1, 1]) == nil)
        XCTAssertTrue(StructureWaySearch(addresses: [Self.a, Self.b], groups: [0, 16]) == nil)
        XCTAssertTrue(StructureWaySearch(addresses: [Self.a], groups: [0, 1]) == nil)
        XCTAssertTrue(StructureWaySearch(addresses: (0..<65).map { Self.a + $0 }, groups: (0..<65).map { $0 % 2 }) == nil)
    }
}
