import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3404: which fields a structure may have, from the bytes of several objects; and how they get into the list.
final class ProcessMemoryStructureGuessTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private static let page: UInt64 = 0x1_4000_0000

    /// Bytes laid out by hand, little end first.
    private struct Laid {
        var bytes: [UInt8] = []

        func number<T: FixedWidthInteger>(_ value: T) -> Laid { adding(withUnsafeBytes(of: value.littleEndian) { Array($0) }) }
        func float(_ value: Float) -> Laid { number(value.bitPattern) }
        func double(_ value: Double) -> Laid { number(value.bitPattern) }
        func text(_ text: String, _ size: Int) -> Laid { adding(Array(Array(text.utf8) + [UInt8](repeating: 0, count: size)).prefix(size)) }
        func wide(_ text: String, _ size: Int) -> Laid {
            adding((text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } + [UInt8](repeating: 0, count: size)).prefix(size))
        }
        func adding(_ more: some Sequence<UInt8>) -> Laid { Laid(bytes: bytes + more) }
    }

    /// Everything in 0x1_4000_0000 and the 16 MiB behind it can be read.
    private let inPage: ([UInt64]) -> Set<UInt64>? = { Set($0.filter { (page..<page + 0x100_0000).contains($0) }) }

    private func sample(_ laid: Laid, _ address: UInt64 = 0x1_4000_1000, missing: [Range<Int>] = []) -> StructureSample {
        StructureSample(address: address, bytes: laid.bytes, missing: missing)
    }

    private func guess(_ samples: [StructureSample], from start: Int64 = 0, length: Int? = nil, taken: [Range<Int64>] = [],
                       _ readable: (([UInt64]) -> Set<UInt64>?)?) throws -> [StructureGuess] {
        try StructureGuess.guess(from: start, length: length ?? samples.first?.bytes.count ?? 0, in: samples, taken: taken,
                                 readable: readable)
    }

    private func short(_ type: StructureType) -> String {
        switch type {
        case .value(let kind): kind.rawValue
        case .pointer: "pointer"
        case .text(let length): "text \(length)"
        case .wideText(let length): "wide \(length)"
        case .bytes(let length): "bytes \(length)"
        case .inner: "inner"
        }
    }

    /// "0 pointer, 8 int32"
    private func drawn(_ guesses: [StructureGuess]) -> String {
        guesses.map { "\($0.field.offset) \(short($0.field.type))" }.joined(separator: ", ")
    }

    /// Nil when every byte that is not taken belongs to exactly one field, in order.
    private func fault(_ guesses: [StructureGuess], _ range: Range<Int64>, taken: [Range<Int64>] = []) -> String? {
        var at = range.lowerBound
        func skip() { while at < range.upperBound, let there = taken.first(where: { $0.contains(at) }) { at = there.upperBound } }
        for guess in guesses {
            skip()
            guard guess.field.offset == at, guess.field.type.size > 0 else { return "at \(at): \(drawn(guesses))" }
            at += Int64(guess.field.type.size)
            if taken.contains(where: { $0.overlaps(guess.field.offset..<at) }) { return "over a field at \(guess.field.offset)" }
        }
        skip()
        return at == range.upperBound || (at > range.upperBound && !taken.isEmpty) ? nil : "ends at \(at)"
    }

    /// Class word, count, flags, health, two pointers, a name, four small numbers, a double.
    private func object(_ count: Int32 = 3, health: Float = 99.5, first: UInt64 = 0x1_4000_2000, second: UInt64 = 0x1_4000_3008,
                        name: String = "Mira", exact: Double = 3.14159265) -> Laid {
        Laid().number(UInt64(0x1_4000_0100)).number(count).number(UInt32(0x8001_0000)).float(health).number(Int32(-7))
            .number(first).number(second).text(name, 8).number(Int16(3)).number(Int16(5)).number(Int16(7)).number(Int16(9))
            .double(exact)
    }

    private let objectDrawn = "0 pointer, 8 int32, 12 uint32, 16 float, 20 int32, 24 pointer, 32 pointer, 40 text 8, "
        + "48 int16, 50 int16, 52 int16, 54 int16, 56 double"

    // MARK: Objects

    func testOneObject() throws {
        let found = try guess([sample(object())], inPage)
        XCTAssertEqual(drawn(found), objectDrawn)
        XCTAssertEqual(found.map(\.reason), [.readable, .small, .number, .decimal, .small, .readable, .readable, .letters,
                                             .small, .small, .small, .small, .decimal])
        XCTAssertEqual(found.dropFirst(2).first?.field.show, .hex, "flags read best so")
        XCTAssertEqual(found.first?.certainty, .sure)
    }

    /// Each of the three has a 0 where another one has something.
    func testThreeObjectsWithZerosInOne() throws {
        let samples = [sample(object(0, health: 0, first: 0, name: "")),
                       sample(object(12, health: 0.25, second: 0, name: "Bo", exact: 0), 0x1_4000_5000),
                       sample(object(5, health: 1_250, name: "Miranda", exact: 2.5), 0x1_4000_7000)]
        let found = try guess(samples, inPage)
        XCTAssertEqual(drawn(found), objectDrawn)
        let pointer = try XCTUnwrap(found.first { $0.field.offset == 24 })
        XCTAssertEqual([pointer.filled, pointer.empty, pointer.objects], [2, 1, 3])
        XCTAssertEqual(StructureWords.guess(pointer, locale: english),
                       "Sure: leads to memory that can be read. Seen in 2 of 3 objects, 1 has 0 here.")
        XCTAssertEqual(drawn(try guess([samples[0]], inPage)).contains("24 pointer"), false, "alone it does not tell")
    }

    func testTheSameShiftedByFour() throws {
        let moved: String = objectDrawn.components(separatedBy: ", ").map { part in
            let words = part.split(separator: " ", maxSplits: 1)
            let offset = Int(words.first ?? "") ?? 0
            return "\(offset + 4) \(words.last ?? "")"
        }.joined(separator: ", ")
        // The guess starts 4 further on, and the object lies 4 before a multiple of 8: its places are as even as before.
        XCTAssertEqual(drawn(try guess([sample(object(), 0x1_4000_0FFC)], from: 4, inPage)), moved)
        // Here they are not: a pointer still is one with the caller's yes, a double is two numbers.
        let packed = Laid().number(Int32(1)).adding(object().bytes)
        let wanted = "0 int32, " + moved.replacingOccurrences(of: "60 double", with: "60 int32, 64 float")
        XCTAssertEqual(drawn(try guess([sample(packed)], inPage)), wanted)
    }

    func testObjectsThatContradict() throws {
        typealias Row = (String, [Laid], String, StructureGuess.Reason)
        let pointer = Laid().number(UInt64(0x1_4000_2000))
        let rows: [Row] = [
            ("pointer and number", [pointer, Laid().number(UInt64(5))], "0 uint64", .mixed),
            ("pointer and nowhere", [pointer, Laid().number(UInt64(0x1_9000_2000))], "0 uint64", .mixed),
            ("decimal and number", [Laid().float(1.5), Laid().number(Int32(7))], "0 int32", .mixed),
            ("number and decimal", [Laid().number(Int32(7)), Laid().float(1.5)], "0 int32", .mixed),
            ("letters and number", [Laid().text("Mira", 8), Laid().number(UInt64(70_000))], "0 int32, 4 int32", .number),
            ("below zero in one", [Laid().number(Int64(-4)), Laid().number(Int64(9))], "0 int64", .small),
        ]
        for (name, laid, wanted, reason) in rows {
            let found = try guess(laid.map { sample($0) }, inPage)
            XCTAssertEqual(drawn(found), wanted, name)
            XCTAssertEqual(found.first?.reason, reason, name)
        }
    }

    // MARK: Rules

    func testDecimals() throws {
        let rows: [(String, Laid, String)] = [
            ("smallest", Laid().float(0.001), "0 float"),
            ("largest", Laid().float(-1_000_000), "0 float"),
            ("a leftover", Laid().float(1e-7), "0 int32"),
            ("not a number", Laid().float(.nan), "0 int32"),
            ("without an end", Laid().float(.infinity), "0 int32"),
            ("two floats", Laid().float(12.5).float(100), "0 float, 4 float"),
            ("one double", Laid().double(1), "0 double"),
            ("four switches", Laid().adding([1, 1, 1, 1]), "0 uint8, 1 uint8, 2 uint8, 3 uint8"),
            ("a time in ms", Laid().double(1_798_000_000_123), "0 double"),
            ("a double, not a number", Laid().double(.nan), "0 int32, 4 int32"),
            ("0 and a float", Laid().float(0).float(1), "0 int32, 4 float"),
            ("behind a float", Laid().float(0).float(1).float(0).float(2), "0 int32, 4 float, 8 int32, 12 float"),
            ("alone the same is a double", Laid().double(2), "0 double"),
            ("minus zero in a pair", Laid().float(3).number(UInt32(0x8000_0000)), "0 float, 4 uint32"),
        ]
        for (name, laid, wanted) in rows { XCTAssertEqual(drawn(try guess([sample(laid)], inPage)), wanted, name) }
        let one = try guess([sample(Laid().float(0.1))], inPage), three = try guess(
            [0.1, 7.3, 55].map { sample(Laid().float($0)) }, inPage)
        XCTAssertEqual([one.first?.certainty, three.first?.certainty], [.unsure, .sure])
        XCTAssertEqual(drawn(try guess([sample(Laid().number(UInt32(0x8000_0000))), sample(Laid().float(4))], inPage)), "0 float")
    }

    func testPointersWithoutAnAnswer() throws {
        let rows: [(String, UInt64, String)] = [
            ("usual", 0x6000_0123_4560, "0 pointer"),
            ("last", 0x7FFF_FFFF_FFFF, "0 pointer"),
            ("too high", 0x8000_0000_0000, "0 int32, 4 int32"),
            ("two small numbers", 0x1_0000_0003, "0 int32, 4 int32"),
            ("four letters and more", 0x6000_6162_6364, "0 pointer"),
            ("a short text", 0x6F_6C6C_6548, "0 text 8"),
        ]
        for (name, value, wanted) in rows {
            for readable in [nil, { _ in nil }] as [(([UInt64]) -> Set<UInt64>?)?] {
                let found = try guess([sample(Laid().number(value))], readable)
                XCTAssertEqual(drawn(found), wanted, name)
                if wanted.contains("pointer") {
                    XCTAssertEqual(found.first?.reason, .address, name)
                    XCTAssertEqual(found.first?.certainty, .unsure, name)
                }
            }
        }
        XCTAssertEqual(drawn(try guess([sample(Laid().number(UInt64(0x6000_0123_4560)))], { _ in [] })), "0 int32, 4 int32",
                       "a no counts more than the usual range")
    }

    func testSigningBitsAreTakenOffToAsk() throws {
        var asked: [UInt64] = []
        let signed: UInt64 = 0xA52B_0001_4000_2000
        let samples = [signed, 0x1_4000_3000, 0x1_4000_2000].map { sample(Laid().number($0)) }
        let found = try guess(samples) { asked += $0; return self.inPage($0) }
        XCTAssertEqual(drawn(found), "0 pointer")
        XCTAssertEqual(asked, [0x1_4000_2000, 0x1_4000_3000], "the first and the last lead to the same place")
        asked = []
        _ = try guess([sample(Laid().number(signed | 1 << 55))]) { asked += $0; return [] }
        XCTAssertEqual(asked, [], "an address of the system itself")
    }

    func testTexts() throws {
        let rows: [(String, Laid, String)] = [
            ("to the end", Laid().text("Mira", 4), "0 text 4"),
            ("umlauts", Laid().text("Grüße", 8), "0 text 8"),
            ("wide", Laid().wide("Mira", 12), "0 wide 12"),
            ("wide and others", Laid().wide("Mira 世界", 16), "0 wide 16"),
            ("three letters", Laid().text("Bob", 4), "0 int32"),
            ("marks only", Laid().text("+-*/", 8), "0 int32, 4 int32"),
            ("four letters, then a number", Laid().text("moov", 4).number(Int32(-2)), "0 int32, 4 int32"),
            ("a number behind", Laid().text("Mirabel", 8).number(Int32(4)), "0 text 8, 8 int32"),
            ("no room for a 0", Laid().text("Mirabela", 8).number(Int32(4)), "0 text 8, 8 int32"),
            ("before a pointer", Laid().text("Mirabela", 8).number(UInt64(0x1_4000_2000)), "0 text 8, 8 pointer"),
        ]
        for (name, laid, wanted) in rows { XCTAssertEqual(drawn(try guess([sample(laid)], inPage)), wanted, name) }
    }

    func testWhatTellsNothing() throws {
        let zeros = Laid(bytes: [UInt8](repeating: 0, count: 64))
        let zero = try guess([sample(zeros), sample(zeros)], inPage)
        XCTAssertEqual(drawn(zero), "0 bytes 64")
        XCTAssertEqual(zero.first?.reason, .zero)

        let nothing = try guess([sample(Laid()), sample(object(), missing: [-5..<900])], length: 64, inPage)
        XCTAssertEqual(drawn(nothing), "0 bytes 64")
        XCTAssertEqual(nothing.first?.reason, .unreadable)

        for value in [0, 1, 255] as [UInt8] {
            XCTAssertEqual(drawn(try guess([sample(Laid(bytes: [value]))], inPage)), "0 uint8")
        }
        XCTAssertEqual(drawn(try guess([sample(Laid())], length: 1, inPage)), "0 bytes 1")
        XCTAssertEqual(drawn(try guess([sample(object())], length: 11, inPage)), "0 pointer, 8 bytes 3", "the end inside a number")
        XCTAssertEqual(drawn(try guess([sample(object())], length: 30, inPage)).hasSuffix("24 float, 28 bytes 2"), true)
        XCTAssertEqual(drawn(try guess([sample(Laid().adding([1, 2, 3]).number(Int32(6)), 0x1001)], inPage)), "0 bytes 3, 3 int32")
    }

    /// The missing piece holds what would contradict.
    func testAnObjectWithAMissingPieceHasNoVoteThere() throws {
        let other = Laid(bytes: [UInt8](repeating: 0xEE, count: 64))
        let found = try guess([sample(object()), sample(other, missing: [40..<64, 0..<41])], inPage)
        XCTAssertEqual(drawn(found), objectDrawn)
        XCTAssertEqual(found.first.map { [$0.filled, $0.empty, $0.objects] }, [1, 0, 2])
    }

    func testRefusals() {
        let one = StructureSample(address: 0, bytes: [1])
        func refused(_ start: Int64, _ length: Int, _ count: Int) -> StructureGuessRefusal? {
            do throws(StructureGuessRefusal) {
                _ = try StructureGuess.guess(from: start, length: length, in: Array(repeating: one, count: count))
                return nil
            } catch { return error }
        }
        let rows: [(Int64, Int, Int, StructureGuessRefusal?)] = [
            (0, 1, 0, .noObject), (0, 1, 65, .tooManyObjects(limit: 64)), (0, 1, 64, nil), (0, 0, 1, .length(limit: 65_536)),
            (0, 65_537, 1, .length(limit: 65_536)), (.max, 1, 1, nil), (.max, 2, 1, .outside), (.min, 9, 1, nil),
        ]
        for (start, length, count, wanted) in rows { XCTAssertEqual(refused(start, length, count), wanted, "\(start) \(length) \(count)") }
        XCTAssertEqual(StructureWords.guessRefusal(.length(limit: 65_536), locale: english), "The length can be 1 to 65,536 bytes.")
        XCTAssertEqual(StructureWords.guessRefusal(.tooManyObjects(limit: 64), locale: english), "Types can be guessed from 64 objects at most.")
    }

    // MARK: Many

    func testRandomBytesAreAlwaysCovered() throws {
        var seed: UInt64 = 3404
        func next(_ below: UInt64) -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (seed >> 33) % below
        }
        /// Some of what objects hold, and some of what they do not, so that the rules meet each other.
        func piece() -> [UInt8] {
            switch next(8) {
            case 0: Laid().number(0x1_4000_0000 + next(0x200_0000)).bytes
            case 1: Laid().float(Float(next(4_000)) / 8).bytes
            case 2: Laid().text("Mirabela Grüße", Int(next(16))).bytes
            case 3: Laid().wide("Mira 世界", Int(next(20))).bytes
            case 4: [UInt8](repeating: 0, count: Int(next(12)))
            case 5: Laid().number(UInt32(next(50))).bytes
            default: (0..<next(12)).map { _ in UInt8(next(256)) }
            }
        }
        for round in 0..<3_000 {
            let length = Int(next(96)) + 1, start = Int64(next(40)) - 20
            let samples = (0..<next(4) + 1).map { _ in
                var bytes: [UInt8] = []
                while bytes.count < length { bytes += piece() }
                let hole = Int(next(120))
                return StructureSample(address: 0x1_4000_0000 + next(16), bytes: Array(bytes.prefix(Int(next(4)) == 0 ? length / 2 : length)),
                                       missing: next(3) == 0 ? [hole..<hole + Int(next(20))] : [])
            }
            let low = start + Int64(next(60)), taken = next(2) == 0 ? [] : [low..<low + Int64(next(12)) + 1]
            let found = try guess(samples, from: start, length: length, taken: taken, next(2) == 0 ? nil : inPage)
            if let fault = fault(found, start..<start + Int64(length), taken: taken) { return XCTFail("round \(round): \(fault)") }
        }
    }

    /// 64 objects of 64 KiB, full of pointers, text and numbers.
    func testTheLargestGuess() throws {
        let base = (0..<1_024).flatMap { self.object(Int32($0)).bytes }
        let samples = (0..<64).map { object in
            var laid = base
            for part in 0..<1_024 {
                let first = Laid().number(0x1_4000_0000 + UInt64(object * 8_192 + part * 8)).bytes
                laid.replaceSubrange(part * 64 + 24..<part * 64 + 32, with: first)
            }
            return StructureSample(address: 0x1_4000_0000 + UInt64(object) << 16, bytes: laid)
        }
        var asked: [[UInt64]] = []
        let clock = ContinuousClock(), began = clock.now
        let found = try guess(samples) { asked.append($0); return self.inPage($0) }
        let took = clock.now - began
        print("largest guess: \(took)")
        XCTAssertNil(fault(found, 0..<65_536))
        XCTAssertEqual(found.count, 13 * 1_024)
        XCTAssertEqual(asked.count, 1, "one question for all")
        let numbers = asked.first ?? []
        XCTAssertEqual(Set(numbers).count, numbers.count, "each number once")
        XCTAssertGreaterThanOrEqual(numbers.count, 65_536)
        // Far above what it needs: a slow Mac turns nothing red, a guess that reads things twice does.
        XCTAssertLessThan(took, .seconds(20))
    }

    /// One object is a single long text, the other one no text at all: the text is not read again from every place.
    func testALongTextThatIsNoneInAnotherObject() throws {
        let text = [UInt8](repeating: 0x61, count: 65_536), wide = (0..<32_768).flatMap { $0 % 5 == 4 ? [0x16, 0x4E] : [0x61, 0] as [UInt8] }
        let other = [UInt8](repeating: 0xFF, count: 65_536)
        for bytes in [text, wide] {
            let found = try guess([StructureSample(address: 0, bytes: bytes), StructureSample(address: 0, bytes: other)], inPage)
            XCTAssertNil(fault(found, 0..<65_536))
            XCTAssertFalse(found.contains { $0.reason == .letters })
        }
    }

    // MARK: The list

    private func made(_ fields: [StructureField]) throws -> (StructureList, StructureID) {
        var list = StructureList()
        let id = try list.addStructure(named: "S", fields)
        return (list, id)
    }

    private func drawn(_ list: StructureList, _ id: StructureID) -> String {
        list.fields(of: id).compactMap { list[$0] }.map { "\($0.offset) \($0.name)\(short($0.type))" }.joined(separator: ", ")
    }

    func testGuessingAgainKeepsWhatIsThere() throws {
        var (list, id) = try made([StructureField(offset: 9, name: "mine ", type: .value(.int8)),
                                   StructureField(offset: 24, name: "far ", type: .pointer(nil))])
        let before = StructureLook(list)
        let taken = list.taken(in: id, from: 0, length: 64)
        XCTAssertEqual(taken, [9..<10, 24..<32])
        let found = try guess([sample(object())], taken: taken, inPage)
        XCTAssertNil(fault(found, 0..<64, taken: taken))
        let new = try list.addGuesses(found, to: id)
        XCTAssertEqual(new.count, found.count)
        XCTAssertEqual(drawn(list, id), "0 pointer, 8 uint8, 9 mine int8, 10 bytes 2, 12 uint32, 16 float, 20 int32, 24 far pointer, "
            + "32 pointer, 40 text 8, 48 int16, 50 int16, 52 int16, 54 int16, 56 double")
        XCTAssertEqual(list.overlapping(in: id), [])
        let after = StructureLook(list)
        XCTAssertTrue(list.undo())
        XCTAssertEqual(StructureLook(list), before, "one step")
        XCTAssertTrue(list.redo())
        XCTAssertEqual(StructureLook(list), after)
    }

    /// Guesses made before the structure changed: what lies over a field now is left out.
    func testOldGuessesNeverLieOverAField() throws {
        var (list, id) = try made([StructureField(offset: 6, name: "mine ", type: .value(.int32))])
        let found = try guess([sample(object())], length: 24, inPage)
        XCTAssertEqual(drawn(found), "0 pointer, 8 int32, 12 uint32, 16 float, 20 int32")
        try list.addGuesses(found + found, to: id)
        XCTAssertEqual(drawn(list, id), "6 mine int32, 12 uint32, 16 float, 20 int32")
    }

    func testFillingGapsStaysBetweenTheFields() throws {
        var (list, id) = try made([StructureField(offset: 8, name: "a ", type: .value(.int32)),
                                   StructureField(offset: 20, name: "b ", type: .value(.int32))])
        let before = StructureLook(list)
        let found = try guess([sample(object())], taken: list.taken(in: id, from: 0, length: 64), inPage)
        try list.fillGaps(in: id, with: found)
        XCTAssertEqual(drawn(list, id), "0 pointer, 8 a int32, 12 uint32, 16 float, 20 b int32")
        XCTAssertEqual(list.undoAct, StructureAct(kind: .fillGaps, count: 3))
        XCTAssertTrue(list.undo())
        XCTAssertEqual(StructureLook(list), before)
    }

    func testTheListRefusesAsAWhole() throws {
        var limits = StructureLimits()
        limits.fields = 5
        var list = StructureList(limits: limits)
        let id = try list.addStructure(named: "S", [StructureField(offset: 0, type: .pointer(nil))])
        let other = try list.addStructure(named: "Gone")
        try list.delete(other)
        let look = StructureLook(list), act = list.undoAct
        let found = try guess([sample(object())], inPage)
        func refused(_ body: () throws -> Void) -> StructureRefusal? {
            do { try body(); return nil } catch { return error as? StructureRefusal }
        }
        XCTAssertEqual(refused { try list.addGuesses(found, to: id) }, .tooManyFields(limit: 5))
        XCTAssertEqual(refused { try list.addGuesses([], to: id) }, .nothingChosen)
        XCTAssertEqual(refused { try list.addGuesses(found, to: other) }, .noSuchStructure)
        XCTAssertEqual(refused { try list.addGuesses(Array(found.prefix(1)), to: id) }, .noGaps)
        XCTAssertEqual(refused { try list.fillGaps(in: id, with: found) }, .noGaps)
        XCTAssertEqual(StructureLook(list), look)
        XCTAssertEqual(list.undoAct, act)
    }

    func testTheLastOffset() throws {
        var (list, id) = try made([StructureField(offset: .max, type: .value(.int8))])
        XCTAssertEqual(list.taken(in: id, from: .max - 7, length: 8), [])
        let found = try guess([sample(Laid().number(UInt64(0x1_4000_2000)))], from: .max - 7, inPage)
        XCTAssertEqual(found.last.map { $0.field.offset + Int64($0.field.type.size - 1) }, Int64.max)
        XCTAssertThrowsError(try list.addGuesses(found, to: id)) { XCTAssertEqual($0 as? StructureRefusal, .noGaps) }
    }

    // MARK: Words

    func testWords() {
        let reasons = StructureGuess.Reason.allCases
        XCTAssertEqual(Set(reasons.map(StructureWords.reason)).count, reasons.count)
        XCTAssertTrue(reasons.allSatisfy { !StructureWords.reason($0).contains(" ") }, "one word each")
        XCTAssertEqual(StructureGuess.Certainty.allCases.map(StructureWords.certainty), ["Unsure", "Likely", "Sure"])
        func line(_ reason: StructureGuess.Reason, _ filled: Int, _ empty: Int, _ objects: Int) -> String {
            StructureWords.guess(StructureGuess(field: StructureField(offset: 0, type: .bytes(4)), reason: reason, certainty: .likely,
                                                filled: filled, empty: empty, objects: objects), locale: english)
        }
        XCTAssertEqual(Set(reasons.map { line($0, 1, 0, 1) }).count, reasons.count)
        XCTAssertEqual(line(.decimal, 1, 0, 1), "Likely: a decimal number of a usual size.")
        XCTAssertEqual(line(.decimal, 3, 0, 3), "Likely: a decimal number of a usual size. Seen in all 3 objects.")
        XCTAssertEqual(line(.small, 2, 4, 7), "Likely: a small whole number. Seen in 2 of 7 objects, 4 have 0 here.")
        XCTAssertEqual(line(.small, 2, 0, 7), "Likely: a small whole number. Seen in 2 of 7 objects.")
        XCTAssertEqual(line(.zero, 0, 7, 7), "Likely: only 0 here, so it can be anything.")
    }
}
