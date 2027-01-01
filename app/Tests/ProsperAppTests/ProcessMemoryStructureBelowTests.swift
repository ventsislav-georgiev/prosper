import Foundation
import XCTest
@testable import ProcessMemoryCore

/// #3540: the search below an object, over made-up memory. Nothing is read of any program.
final class ProcessMemoryStructureBelowTests: XCTestCase {
    private static let a: UInt64 = 0x1_0100_0000, first = a + 0x10_0000, second = a + 0x20_0000, english = Locale(identifier: "en_US")

    private struct Memory {
        var bytes: [UInt64: UInt8] = [:]
        mutating func room(_ address: UInt64, _ count: Int = 512) { for at in 0..<UInt64(count) { bytes[address + at] = 0 } }
        mutating func put(_ new: [UInt8], _ address: UInt64) { for (at, byte) in new.enumerated() { bytes[address + UInt64(at)] = byte } }
        mutating func put(_ number: some FixedWidthInteger, _ address: UInt64) { put(withUnsafeBytes(of: number.littleEndian) { Array($0) }, address) }
        func read(_ spot: MemorySpot) -> [UInt8]? {
            let found = (0..<spot.count).compactMap { bytes[spot.address + UInt64($0)] }
            return found.count == spot.count ? found : nil
        }
    }

    /// The object, one thing behind it and one behind that.
    private func chain(hasTexts: Bool = true) -> Memory {
        var memory = Memory()
        for place in [Self.a, Self.first, Self.second] { memory.room(place) }
        memory.put(Int32(77), Self.a + 0xC)
        memory.put(Self.first, Self.a + 0x18)
        memory.put(Int32(75), Self.first + 0x10)
        memory.put(Self.second, Self.first + 0x20)
        // Eight letters can look like a pointer too, and floats like wide letters.
        guard hasTexts else {
            memory.put(Float(12.47).bitPattern, Self.a + 0x28)
            memory.put(Float(12.3).bitPattern, Self.a + 0x2C)
            return memory
        }
        memory.put(Array("Mira the otter".utf8), Self.first + 0x40)
        memory.put(Array("Kelp Otter".utf16).flatMap { [UInt8(truncatingIfNeeded: $0), UInt8($0 >> 8)] }, Self.second + 0x10)
        return memory
    }

    /// To the end; `before` sees each question, and can change the memory.
    private func run(_ search: inout StructureBelowSearch, _ memory: inout Memory, _ before: (StructureBelowSearch, [MemorySpot], inout Memory) -> Void = { _, _, _ in },
                     file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<5_000 {
            let spots = search.question()
            if spots.isEmpty { return XCTAssertTrue(search.isDone, file: file, line: line) }
            XCTAssertLessThanOrEqual(spots.count, 1_000, file: file, line: line)
            XCTAssertLessThanOrEqual(spots.reduce(0) { $0 + $1.count }, 1 << 20, file: file, line: line)
            before(search, spots, &memory)
            let now = memory
            search.take(spots.map(now.read))
        }
        XCTFail("it never stops asking", file: file, line: line)
    }
    private func search(_ wish: StructureBelowWish, steps: Int = 2, bytes: Int = 256, from address: UInt64 = a, limits: StructureWayLimits = StructureWayLimits()) throws -> StructureBelowSearch {
        StructureBelowSearch(address: address, wish: wish, settings: try XCTUnwrap(StructureWaySettings(bytes: bytes, steps: steps)), limits: limits)
    }
    private func word(_ text: String, ignoresCase: Bool = true) throws -> StructureBelowWish { try StructureBelowWish(word: text, ignoresCase: ignoresCase, locale: Self.english) }
    private func number(_ text: String, to end: String? = nil, _ type: ValueType = .int32) throws -> StructureBelowWish { try StructureBelowWish(number: text, to: end, type: type, locale: Self.english) }
    private func texts(_ search: StructureBelowSearch) -> [String] { search.found.map { "\(StructureWords.path($0.path)) \($0.type)" } }
    private func found(_ wish: StructureBelowWish, _ memory: Memory, steps: Int = 2) throws -> [String] {
        var memory = memory, search = try search(wish, steps: steps)
        run(&search, &memory)
        return texts(search)
    }

    // MARK: what is looked for

    func testATextIsFoundInBothForms() throws {
        let mira = "+18 → +40 text(14)", kelp = "+18 → +20 → +10 wideText(20)"
        XCTAssertEqual(try found(word("otter"), chain()), [mira, kelp])
        XCTAssertEqual(try found(word("otter", ignoresCase: false), chain()), [mira])
        XCTAssertEqual(try found(word("Otter", ignoresCase: false), chain()), [kelp])
        XCTAssertEqual(try found(word("otter"), chain(), steps: 1), [mira])
        XCTAssertEqual(try found(word("heron"), chain()), [])
        for (least, all) in [("4", [mira, kelp]), ("10", [mira, kelp]), ("11", [mira]), ("14", [mira]), ("15", [])] { XCTAssertEqual(try found(StructureBelowWish(least: least), chain()), all, least) }
    }

    /// One hit for each text, whichever letter a pointer leads to.
    func testATextIsToldOnce() throws {
        var memory = chain(), search = try search(word("t"))
        memory.put(Self.first + 0x45, Self.a + 0x30)                    // "the otter"
        run(&search, &memory)
        XCTAssertEqual(texts(search), ["+18 → +40 text(14)", "+18 → +20 → +10 wideText(20)"])
        XCTAssertEqual(search.found.first.map { String(decoding: $0.bytes, as: UTF8.self) }, "Mira the otter")
        XCTAssertEqual(search.found.first?.address, Self.first + 0x40)
    }

    func testATextThatBeginsInTheBytesIsReadToItsEnd() throws {
        var memory = chain()
        memory.put(Array("a longer name of an otter".utf8), Self.first + 250)
        XCTAssertEqual(try found(word("an otter"), memory), ["+18 → +FA text(25)"])
        memory.put([0], Self.first + 255)
        memory.put(Array("heron".utf8), Self.first + 300)
        XCTAssertEqual(try found(word("heron"), memory), [], "it begins behind them")
    }

    func testANumberIsFoundByTheRuleOfTheSearch() throws {
        XCTAssertEqual(try found(number("77"), chain()), ["+C \(StructureType.value(.int32))"])
        XCTAssertEqual(try found(number("70", to: "77"), chain()), ["+C \(StructureType.value(.int32))", "+18 → +10 \(StructureType.value(.int32))"])
        XCTAssertEqual(try found(number("77", to: "70"), chain()).count, 2, "the other way round too")
        XCTAssertEqual(try found(number("76", to: "80"), chain()).count, 1)
        // As many digits as typed: 12.47 is 12.5, and 12.3 is not.
        XCTAssertEqual(try found(number("12.5", .float), chain(hasTexts: false)).map { $0.hasPrefix("+28 ") }, [true])
        XCTAssertEqual(try found(number("12.25", to: "12.35", .float), chain(hasTexts: false)).map { $0.hasPrefix("+2C ") }, [true])
        XCTAssertEqual(try found(number("77", .uint8), chain()).first?.hasPrefix("+C "), true)
    }

    func testAnAddressInARange() throws {
        var memory = chain()
        XCTAssertEqual(try found(StructureBelowWish(addresses: Self.second, to: Self.second), memory).map { $0.hasPrefix("+18 → +20 pointer") }, [true])
        XCTAssertEqual(try found(StructureBelowWish(addresses: Self.first + 1, to: Self.second - 1), memory), [])
        XCTAssertEqual(try found(StructureBelowWish(addresses: Self.first, to: Self.second), memory).count, 2)
        memory.put(Self.second | 0x0012_0000_0000_0000, Self.a + 0x80)      // with a signature above it
        XCTAssertEqual(try found(StructureBelowWish(addresses: Self.second, to: Self.second), memory).count, 2)
        XCTAssertEqual(try found(StructureBelowWish(addresses: 0, to: 5), memory), [], "nought is no address")
    }

    func testWhatCannotBeLookedFor() {
        func why(_ body: () throws -> StructureBelowWish) -> String? { do { _ = try body(); return nil } catch { return (error as? StructureBelowWish.Fault)?.words } }
        XCTAssertEqual(why { try word("") }, "Type the text to look for.")
        XCTAssertEqual(why { try word(String(repeating: "a", count: 65)) }, "This text is too long: 64 characters is the most.")
        for text in ["", "2", "65", "x"] { XCTAssertEqual(why { try StructureBelowWish(least: text) }, "Type 3 to 64 characters.", text) }
        XCTAssertEqual(why { try number("") }, "Type a number.")
        XCTAssertEqual(why { try number("1", to: "") }, "Type a number.")
        XCTAssertEqual(why { try number("300", .uint8) }, "This kind holds 0 to 255.")
        XCTAssertEqual(why { try StructureBelowWish(addresses: 9, to: 8) }, "The end must come after the start.")
        XCTAssertNil(why { try StructureBelowWish(addresses: 8, to: 8) })
    }

    // MARK: the ways

    func testARingEnds() throws {
        var memory = chain(hasTexts: false), search = try search(number("77"), steps: 4)
        memory.put(Self.a, Self.second + 0x80)
        memory.put(Self.second, Self.second + 0x88)
        run(&search, &memory)
        XCTAssertEqual(search.found.count, 1)
        XCTAssertEqual([search.seen, search.unread], [3 * 64, 0], "each thing once")
        XCTAssertNil(search.cut)
    }

    /// The shorter way is told, also where two things lie over each other.
    func testTwoWaysToOneThingAreOne() throws {
        var memory = chain(hasTexts: false), search = try search(number("42"), steps: 3)
        memory.put(Int32(42), Self.second + 0x40)
        memory.put(Self.second, Self.a + 0x90)
        memory.put(Self.second + 0x20, Self.a + 0x98)
        run(&search, &memory)
        XCTAssertEqual(search.found.map { StructureWords.path($0.path) }, ["+90 → +40"])
        XCTAssertEqual(search.seen, 4 * 64)
    }

    func testAnUnreadableThingEndsNothing() throws {
        var memory = chain(hasTexts: false), search = try search(number("42")), asked = 0
        let nowhere = Self.a + 0x900_0000
        memory.put(nowhere, Self.a + 0x10)
        memory.put(nowhere, Self.a + 0x20)
        memory.put(nowhere, Self.first + 0x8)
        memory.put(Int32(42), Self.second + 0x40)
        run(&search, &memory) { _, spots, _ in asked += spots.filter { $0.address == nowhere }.count }
        XCTAssertEqual(search.found.map { StructureWords.path($0.path) }, ["+18 → +20 → +40"])
        XCTAssertEqual([search.unread, asked], [1, 1], "one reading, however often it stands there")
        XCTAssertEqual(StructureBelowWords.result(search, locale: Self.english), "1 place fits. Looked at 192 places. Led to nothing that can be read: 1.")
        // In the middle of the only way.
        memory = chain()
        for at in 0..<UInt64(512) { memory.bytes[Self.first + at] = nil }
        var middle = try self.search(number("77"))
        run(&middle, &memory)
        XCTAssertEqual([middle.found.count, middle.unread], [1, 1])
    }

    func testTheEndOfAllAddresses() throws {
        var memory = Memory(), search = try search(number("42"), from: UInt64.max - 8)
        memory.put(Int32(42), UInt64.max - 4)
        memory.put(Int32(7), UInt64.max - 8)
        run(&search, &memory)
        XCTAssertEqual(search.found.map(\.address), [UInt64.max - 4])
        for start in [UInt64.max, UInt64.max - 200, 0x5000] {
            var none = try self.search(word("otter"), from: start)
            run(&none, &memory)
            XCTAssertEqual([none.seen, none.found.count], [0, 0])
            XCTAssertEqual(StructureBelowWords.result(none, locale: Self.english), "This address cannot be read, so there is nothing to look through.")
        }
    }

    // MARK: limits

    func testEachLimitEndsItAndIsTold() throws {
        var limits = StructureWayLimits(), memory = chain(hasTexts: false)
        func ended(_ wish: StructureBelowWish) throws -> StructureBelowSearch {
            var search = try search(wish, limits: limits)
            run(&search, &memory)
            return search
        }
        func words(_ search: StructureBelowSearch) -> String { StructureBelowWords.result(search, limits: limits, locale: Self.english) }
        limits.ways = 64 + 4
        let places = try ended(number("70", to: "80"))
        XCTAssertEqual(places.cut, .places)
        XCTAssertEqual([places.seen, places.found.count], [68, 1], "the second one lies behind the limit")
        XCTAssertTrue(words(places).contains("There may be more: the search stops at 68 places."), words(places))
        limits.ways = 192
        XCTAssertNil(try ended(number("70", to: "80")).cut, "all there are")
        limits = StructureWayLimits()
        limits.found = 1
        let few = try ended(number("70", to: "80"))
        XCTAssertEqual(few.cut, .found)
        XCTAssertEqual(few.found.count, 1)
        XCTAssertTrue(words(few).contains("There may be more: the search stops at 1 found."), words(few))
        limits.found = 2
        XCTAssertNil(try ended(number("70", to: "80")).cut, "all there are")
        limits.waiting = 10
        let waiting = try ended(number("77"))
        XCTAssertEqual(waiting.cut, .waiting)
        XCTAssertEqual(waiting.found.count, 1)
        XCTAssertTrue(words(waiting).contains("There may be more: the search stops when too many pointers wait to be followed."), words(waiting))
    }

    /// Every word is a pointer to another place, and all of them can be read.
    func testAMeanProgramStaysInsideTheLimits() throws {
        var search = try search(number("-5"), steps: 4), most = 0, questions = 0
        while true {
            let spots = search.question()
            if spots.isEmpty { break }
            questions += 1
            guard questions < 5_000 else { return XCTFail("it never stops asking") }
            most = max(most, search.waiting)
            search.take(spots.map { spot in
                stride(from: 0, to: spot.count, by: 8).flatMap { at in
                    let target = 0x10_0001_0000 + ((((spot.address + UInt64(at)) &* 0x9E37_79B9_7F4A_7C15) >> 34) << 3)
                    return withUnsafeBytes(of: target.littleEndian) { Array($0) }
                }
            })
        }
        XCTAssertTrue(search.isDone)
        XCTAssertEqual(search.cut, .places)
        XCTAssertEqual(search.seen, 200_000)
        XCTAssertGreaterThan(most, 0)
        XCTAssertLessThanOrEqual(most, StructureWayLimits().waiting)
        XCTAssertEqual(search.waiting, 0, "nothing is left behind")
    }

    func testTheLargestTextsFitIntoTheSecondReading() throws {
        var memory = Memory()
        memory.room(Self.a, 4_096)
        for at in 0..<250 {
            let place = Self.first + UInt64(at) * 0x2000
            memory.put([UInt8](repeating: 0x61, count: 4_096 + 255) + [0x62], place)
            memory.put(place, Self.a + UInt64(at) * 8)
        }
        var limits = StructureWayLimits()
        limits.ways = 1_000_000
        var search = try search(StructureBelowWish(least: "4"), steps: 1, bytes: 4_096, limits: limits)
        run(&search, &memory)
        XCTAssertEqual(search.found.count, 250)
        XCTAssertTrue(search.found.allSatisfy { $0.bytes.count == 4_096 + 256 })
    }

    // MARK: the second reading

    func testWhatDoesNotHoldIsLeftOut() throws {
        var memory = chain(), search = try search(number("70", to: "80")), isChanged = false
        run(&search, &memory) { search, _, memory in
            guard search.isAgain, !isChanged else { return }
            isChanged = true
            memory.put(Int32(5), Self.a + 0xC)
            memory.put(Int32(78), Self.first + 0x10)
        }
        XCTAssertTrue(isChanged)
        XCTAssertEqual(search.found.map(\.bytes), [[78, 0, 0, 0]], "the value of the second reading")
        XCTAssertEqual(search.gone, 1)
        XCTAssertTrue(StructureBelowWords.result(search, locale: Self.english).hasSuffix("Changed meanwhile: 1."))

        // A pointer that leads elsewhere by now, and a text that is shorter.
        memory = chain()
        var texts = try self.search(word("otter"))
        isChanged = false
        run(&texts, &memory) { search, _, memory in
            guard search.isAgain, !isChanged else { return }
            isChanged = true
            memory.put(Array("an otter\0".utf8), Self.first + 0x40)
            memory.put(UInt64(0), Self.first + 0x20)
        }
        XCTAssertEqual(texts.found.map(\.type), [.text(8)])
        XCTAssertEqual(texts.gone, 1)
    }

    func testAnswersOfAnotherNumberAreNone() throws {
        var search = try search(number("77"))
        XCTAssertEqual(search.question().count, 1)
        search.take([])
        XCTAssertEqual(search.question(), [])
        XCTAssertTrue(search.isDone && search.found.isEmpty)
        search.take([nil])
        XCTAssertEqual(search.question(), [])
    }

    func testWhatIsKeptOfAFind() throws {
        func kept(_ type: StructureType) -> KeptKind? { StructureBelowFind(path: StructurePath(pointers: [], offset: 0), type: type, address: 1, bytes: []).kept?.kind }
        XCTAssertEqual(kept(.value(.double)), .number(.double))
        XCTAssertEqual(kept(.pointer(nil)), .number(.uint64))
        XCTAssertEqual(kept(.text(5)), .text(.utf8, try XCTUnwrap(KeptLength(5)), isEnded: true))
        XCTAssertEqual(kept(.wideText(6)), .text(.utf16, try XCTUnwrap(KeptLength(6)), isEnded: true))
        XCTAssertTrue(kept(.bytes(4)) == nil)
    }
}
