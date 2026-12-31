import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3435: all number types at once, and single bits, each against a slow search written out here.
final class ProcessMemoryScanAllTests: XCTestCase {
    private static let start: UInt64 = 0x10000

    /// Small pieces, so that there are many borders.
    private func settings(piece: Int = 64) -> ScanSettings {
        var settings = scanSettings(tempDir())
        settings.pieceSize = piece
        return settings
    }

    /// The same numbers in each run.
    struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ state >> 29
        }
    }

    private func value<T: BitwiseCopyable>(_ bytes: [UInt8], _ at: Int, _: T.Type) -> T {
        bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: T.self) }
    }

    /// The number of this type there: a whole one or a decimal.
    private func number(_ bytes: [UInt8], _ at: Int, _ type: ValueType) -> (whole: Int128?, decimal: Double) {
        func whole<T: FixedWidthInteger & BitwiseCopyable>(_: T.Type) -> (Int128?, Double) { (Int128(value(bytes, at, T.self)), 0) }
        switch type {
        case .int8: return whole(Int8.self)
        case .uint8: return whole(UInt8.self)
        case .int16: return whole(Int16.self)
        case .uint16: return whole(UInt16.self)
        case .int32: return whole(Int32.self)
        case .uint32: return whole(UInt32.self)
        case .int64: return whole(Int64.self)
        case .uint64: return whole(UInt64.self)
        case .float: return (nil, Double(value(bytes, at, Float.self)))
        case .double: return (nil, value(bytes, at, Double.self))
        }
    }

    private typealias Found = [Int: Set<ValueType>]

    /// Every place of every type at its own step.
    private func slow(_ count: Int, _ types: Set<ValueType>, _ fits: (Int, ValueType) -> Bool) -> Found {
        var found: Found = [:]
        for type in types {
            for at in stride(from: 0, through: count - type.size, by: type.size) where fits(at, type) { found[at, default: []].insert(type) }
        }
        return found
    }

    private func found(_ session: ScanSession, _ bytes: [UInt8], line: UInt = #line) throws -> Found {
        var found: Found = [:], last: UInt64 = 0
        let places = try session.result?.places(from: 0, limit: .max) ?? []
        XCTAssertEqual(places.count, session.result?.count ?? 0, line: line)
        for place in places {
            guard case .types(let types)? = place.detail else { XCTFail("no types", line: line); continue }
            XCTAssertGreaterThan(place.address, last, "each place once, in order", line: line)
            last = place.address
            let at = Int(place.address - Self.start)
            found[at] = Set(types.types)
            XCTAssertEqual(place.bytes, Array(bytes[at..<at + types.size]), line: line)
        }
        return found
    }

    private func rule(_ kind: RuleKind, _ text: String = "", _ second: String = "", isNot: Bool = false, isPercent: Bool = false) throws -> ScanRule {
        try ScanRule(kind, allNumbers: text, secondText: second, isNot: isNot, isPercent: isPercent, locale: Locale(identifier: "en_US"))
    }

    private static let wholes: Set<ValueType> = [.int8, .uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64]

    /// Bytes of a few kinds, numbers of each type at places of their own, and one across each border of 64 bytes that is no step of it.
    private func made(_ dice: inout Dice, count: Int, few: Bool) -> [UInt8] {
        var bytes = (0..<count).map { _ in few ? [0, 0, 0, 12, 200, 0xFF].randomElement(using: &dice)! : UInt8.random(in: 0...255, using: &dice) }
        func put<T: BitwiseCopyable>(_ value: T, _ at: Int) {
            withUnsafeBytes(of: value) { for (index, byte) in $0.enumerated() where at + index < count { bytes[at + index] = byte } }
        }
        for _ in 0..<count / 24 {
            let at = Int.random(in: 0..<count, using: &dice)
            switch Int.random(in: 0..<9, using: &dice) {
            case 0: put(Int8(-5), at)
            case 1: put(Int16(300), at & ~1)
            case 2: put(Int32(-5), at & ~3)
            case 3: put(Int64(12), at & ~7)
            case 4: put(Float(12.5), at & ~3)
            case 5: put(12.25, at & ~7)
            case 6: put(UInt16(65_000), at & ~1)
            case 7: put(UInt64.max - 4, at & ~7)
            default: put(Double.nan, at & ~7)
            }
        }
        return bytes
    }

    func testAllTypesFindWhatASlowSearchFinds() throws {
        var dice = Dice(state: 1)
        let wholes = Self.wholes, all = Set(ValueType.allCases)
        // Typed, the types that can hold it, and what fits, for whole numbers and for decimals.
        let rows: [(rule: ScanRule, types: Set<ValueType>, whole: (Int128) -> Bool, decimal: (Double) -> Bool)] = [
            (try rule(.exact, "12"), all, { $0 == 12 }, { $0 >= 11.5 && $0 < 12.5 }),
            (try rule(.exact, "200"), all.subtracting([.int8]), { $0 == 200 }, { $0 >= 199.5 && $0 < 200.5 }),
            (try rule(.exact, "-5"), [.int8, .int16, .int32, .int64, .float, .double], { $0 == -5 }, { $0 >= -5.5 && $0 < -4.5 }),
            (try rule(.exact, "65000"), wholes.subtracting([.int8, .uint8, .int16]).union([.float, .double]), { $0 == 65_000 }, { $0 >= 64_999.5 && $0 < 65_000.5 }),
            (try rule(.exact, "12.5"), [.float, .double], { _ in false }, { $0 >= 12.45 && $0 < 12.55 }),
            (try rule(.exact, "18446744073709551611"), [.uint64, .float, .double], { $0 == Int128(UInt64.max) - 4 }, { $0 == 0x1p64 }),
            (try rule(.between, "300", "10"), all.subtracting([.int8, .uint8]), { $0 >= 10 && $0 <= 300 }, { $0 >= 10 && $0 <= 300 }),
            (try rule(.more, "64999"), wholes.subtracting([.int8, .uint8, .int16]).union([.float, .double]), { $0 > 64_999 }, { $0 > 64_999 }),
            (try rule(.less, "-4"), [.int8, .int16, .int32, .int64, .float, .double], { $0 < -4 }, { $0 < -4 }),
            (try rule(.unknown), all, { _ in true }, { _ in true }),
        ]
        for few in [true, false] {
            for (index, row) in rows.enumerated() {
                let bytes = made(&dice, count: 1003, few: few)
                let session = ScanSession(memory: FakeTarget([(Self.start, bytes)]), settings: settings(piece: few ? 64 : 256))
                XCTAssertEqual(try first(session, row.rule), .done)
                let wanted = slow(bytes.count, row.types) { at, type in
                    let (whole, decimal) = number(bytes, at, type)
                    return whole.map(row.whole) ?? row.decimal(decimal)
                }
                XCTAssertEqual(try found(session, bytes), wanted, "row \(index), few \(few)")
                XCTAssertEqual(session.result?.subject, .allNumbers)
            }
        }
    }

    /// Few hits lie in a list, many as bits with a copy in the file: both narrow the places and the types.
    func testANextSearchNarrowsPlacesAndTypes() throws {
        typealias Fits = ((Int128, Int128) -> Bool, (Double, Double) -> Bool)
        let signed: Set<ValueType> = [.int8, .int16, .int32, .int64, .float, .double]
        let rows: [(rule: ScanRule, types: Set<ValueType>?, bare: Bool?, fits: Fits)] = [
            (try rule(.up), nil, nil, ({ $0 > $1 }, { $0 > $1 })), (try rule(.down), nil, nil, ({ $0 < $1 }, { $0 < $1 })),
            (try rule(.same), nil, true, ({ $0 == $1 }, { $0 == $1 })), (try rule(.changed), nil, false, ({ $0 != $1 }, { $0 != $1 })),
            (try rule(.exact, "-5"), signed, nil, ({ now, _ in now == -5 }, { now, _ in now >= -5.5 && now < -4.5 })),
            (try rule(.exact, "12", isNot: true), nil, nil, ({ now, _ in now != 12 }, { now, _ in !(now >= 11.5 && now < 12.5) && !now.isNaN })),
            (try rule(.upBy, "1"), nil, nil, ({ $0 == $1 + 1 }, { $0 - $1 >= 0.5 && $0 - $1 < 1.5 })),
        ]
        var dice = Dice(state: 2)
        // One piece of a list, many pieces, and one large enough for bits.
        for (count, piece) in [(1003, 64), (40_003, 32_768)] {
            for (index, row) in rows.enumerated() {
                var bytes = made(&dice, count: count, few: true)
                let target = FakeTarget([(Self.start, bytes)]), session = ScanSession(memory: target, settings: settings(piece: piece))
                XCTAssertEqual(try first(session, rule(.unknown)), .done)
                var held = slow(count, Set(ValueType.allCases)) { _, _ in true }
                for round in 0..<3 {
                    let old = bytes
                    for _ in 0..<count / 6 {
                        let at = Int.random(in: 0..<count, using: &dice)
                        bytes[at] = Bool.random(using: &dice) ? bytes[at] &+ 1 : [0, 12, 0xFB, 0xFF].randomElement(using: &dice)!
                    }
                    target.replace([(Self.start, bytes)])
                    XCTAssertEqual(try next(session, row.rule), .done)
                    var left: Found = [:]
                    for (at, types) in held {
                        let kept = types.filter { type in
                            if let types = row.types, !types.contains(type) { return false }
                            if let isSame = row.bare { return (bytes[at..<at + type.size] == old[at..<at + type.size]) == isSame }
                            let now = number(bytes, at, type), before = number(old, at, type)
                            if let whole = now.whole, let before = before.whole { return row.fits.0(whole, before) }
                            return row.fits.1(now.decimal, before.decimal)
                        }
                        if !kept.isEmpty { left[at] = kept }
                    }
                    held = left
                    XCTAssertTrue(try found(session, bytes) == held, "row \(index), round \(round), \(count) bytes")
                }
            }
        }
    }

    /// 200 fits one byte without a sign only: then -56, the same byte, is no hit any more.
    func testATypeThatNoLongerFitsIsGone() throws {
        let target = FakeTarget([(Self.start, [100, 0, 0, 0, 0, 0, 0, 0])]), session = ScanSession(memory: target, settings: settings())
        func types() throws -> [ValueType] {
            guard case .types(let types)? = try session.result?.places(from: 0, limit: 1).first?.detail else { return [] }
            return types.types
        }
        XCTAssertEqual(try first(session, rule(.exact, "100")), .done)
        XCTAssertEqual(try types(), [.int8, .uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64])
        target.put(UInt32(200), at: Self.start)
        XCTAssertEqual(try next(session, rule(.exact, "200")), .done)
        XCTAssertEqual(try types(), [.uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64])
        target.put(UInt32(0x100 + 200), at: Self.start)
        XCTAssertEqual(try next(session, rule(.exact, "456")), .done)
        XCTAssertEqual(try types(), [.int16, .uint16, .int32, .uint32, .int64, .uint64], "one byte cannot hold it")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try types().first, .uint8)
        XCTAssertEqual(try next(session, rule(.exact, "-56")), .done)
        XCTAssertEqual(session.result?.count, 0)
    }

    /// A long type may end in a page that cannot be read, and a short one there not.
    func testWhatCannotBeReadCostsTheLongTypesOnly() throws {
        let page = FakeTarget.page
        for isEarly in [true, false] {
            let target = FakeTarget(pages: 2), ranged = RangedMemory(target), at = Self.start + UInt64(page) - 4
            ranged.range = ScanRange(start: at, end: at + 64)
            target.put(UInt32(12), at: at)
            let session = ScanSession(memory: ranged, settings: settings(piece: 32))
            if isEarly { target.spoil(page: Self.start + UInt64(page)) }
            XCTAssertEqual(try first(session, rule(.exact, "12")), .done)
            if !isEarly {
                target.spoil(page: Self.start + UInt64(page))
                XCTAssertEqual(try next(session, rule(.exact, "12")), .done)
            }
            let place = try XCTUnwrap(session.result?.places(from: 0, limit: 9).first)
            XCTAssertEqual(place.detail, ScanTypes(bits: 0b11_1111).map(ScanDetail.types))
            XCTAssertEqual([place.bytes.count, session.result?.count], [4, 1])
        }
    }

    func testWhatAllTypesRefuse() throws {
        func refusal(_ text: String, _ second: String = "") -> RuleRefusal? {
            do throws(RuleRefusal) { _ = try ScanRule(.between, allNumbers: text, secondText: second, locale: Locale(identifier: "en_US")); return nil } catch { return error }
        }
        XCTAssertEqual(refusal(""), RuleRefusal(field: .first, reason: .empty))
        XCTAssertEqual(refusal("1", "x"), RuleRefusal(field: .second, reason: .notANumber))
        XCTAssertEqual(refusal("1e400", "1"), RuleRefusal(field: .first, reason: .tooLarge))
        XCTAssertNil(refusal("1", "300"))
        let session = ScanSession(memory: FakeTarget(pages: 1), settings: settings())
        func start(_ body: (@escaping @Sendable (ScanEnd) -> Void) throws(ScanRefusal) -> Void) -> ScanRefusal? {
            do throws(ScanRefusal) { try body { _ in }; return nil } catch { return error }
        }
        let twelve = try rule(.exact, "12"), not = try rule(.exact, "12", isNot: true), bits = try ScanRule(.exact, searchBits: "101")
        XCTAssertEqual(start { done throws(ScanRefusal) in try session.first(twelve, step: 4, done: done) }, .badStep)
        XCTAssertEqual(start { done throws(ScanRefusal) in try session.first(not, done: done) }, .badRule)
        XCTAssertEqual(try first(session, twelve), .done)
        XCTAssertEqual(start { done throws(ScanRefusal) in try session.next(bits, done: done) }, .otherSubject(.allNumbers))
        XCTAssertNil(ScanTypes(bits: 0))
        XCTAssertNil(ScanTypes(bits: 1 << 10))
    }

    // MARK: Bits

    /// Bit number 0 is the lowest of the first byte.
    private func bit(_ bytes: [UInt8], _ at: Int) -> Character { bytes[at / 8] >> UInt8(at % 8) & 1 == 1 ? "1" : "0" }

    private func fits(_ typed: [Character], _ bytes: [UInt8], _ at: Int) -> Bool {
        guard at + typed.count <= bytes.count * 8 else { return false }
        // The last typed one is the lowest.
        return typed.reversed().enumerated().allSatisfy { $0.element == "?" || $0.element == bit(bytes, at + $0.offset) }
    }

    private func runs(_ session: ScanSession) throws -> [Int] {
        try (session.result?.places(from: 0, limit: .max) ?? []).map { place in
            guard case .bit(let bit)? = place.detail else { return -1 }
            return Int(place.address - Self.start) * 8 + bit
        }
    }

    func testBitsAreFoundAsASlowSearchFindsThem() throws {
        var dice = Dice(state: 3)
        for count in [1, 2, 7, 8, 9, 13, 17, 31, 57, 63, 64] {
            for round in 0..<4 {
                var bytes = (0..<300).map { _ in UInt8.random(in: 0...255, using: &dice) }
                var typed = (0..<count).map { _ in "01?".randomElement(using: &dice)! }
                if round == 0 { typed = typed.map { $0 == "?" ? "1" : $0 } }
                typed[Int.random(in: 0..<count, using: &dice)] = "1"
                // Some at any bit, and one over each border.
                for at in [62 * 8 + 5, 127 * 8 + 7, 192 * 8 - 1, 2400 - count] + (0..<6).map({ _ in Int.random(in: 0...2400 - count, using: &dice) }) {
                    for (offset, char) in typed.reversed().enumerated() where char != "?" && at + offset < 2400 {
                        let place = (at + offset) / 8, mask = UInt8(1) << UInt8((at + offset) % 8)
                        bytes[place] = char == "1" ? bytes[place] | mask : bytes[place] & ~mask
                    }
                }
                let session = ScanSession(memory: FakeTarget([(Self.start, bytes)]), settings: settings())
                XCTAssertEqual(try first(session, ScanRule(.exact, searchBits: String(typed))), .done)
                let wanted = (0..<2400).filter { fits(typed, bytes, $0) }
                XCTAssertEqual(try runs(session), wanted, String(typed))
                XCTAssertFalse(wanted.isEmpty)
            }
        }
    }

    /// The bits beside the run and those that do not matter may do what they like.
    func testANextSearchLooksAtTheBitsAlone() throws {
        var dice = Dice(state: 4)
        // Few hits, and so many that they lie in the file.
        for (typed, count, piece) in [(Array("1?0011?1"), 400, 64), (Array("1?0"), 60_000, 32_768)] {
            for kind in [RuleKind.same, .changed, .exact] {
                var bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &dice) }
                let target = FakeTarget([(Self.start, bytes)]), session = ScanSession(memory: target, settings: settings(piece: piece))
                XCTAssertEqual(try first(session, ScanRule(.exact, searchBits: String(typed))), .done)
                let held = try runs(session), old = bytes
                for _ in 0..<count { bytes[Int.random(in: 0..<count, using: &dice)] ^= 1 << UInt8.random(in: 0..<8, using: &dice) }
                target.replace([(Self.start, bytes)])
                let later = Array("0?1")
                XCTAssertEqual(try next(session, ScanRule(kind, searchBits: String(later))), .done)
                func isSame(_ at: Int) -> Bool {
                    typed.reversed().enumerated().allSatisfy { $0.element == "?" || bit(bytes, at + $0.offset) == bit(old, at + $0.offset) }
                }
                let wanted = held.filter { kind == .exact ? fits(later, bytes, $0) : isSame($0) == (kind == .same) }
                XCTAssertTrue(try runs(session) == wanted, "\(kind), \(count) bytes")
                XCTAssertFalse(wanted.isEmpty)
            }
        }
    }

    func testBitsThatAreNone() {
        func refusal(_ text: String) -> PatternRefusal? {
            do throws(PatternRefusal) { _ = try ScanBits(text); return nil } catch { return error }
        }
        XCTAssertNil(refusal(" 1 0?* "))
        XCTAssertNil(refusal(String(repeating: "1", count: 64)))
        XCTAssertEqual(refusal(String(repeating: "1", count: 65)), .tooLong(limit: 64))
        XCTAssertEqual(refusal(" "), .empty)
        XCTAssertEqual(refusal("??"), .onlyGaps)
        XCTAssertEqual(refusal("10 2"), .notBit("2", at: 4))
        XCTAssertEqual(refusal("\u{661}"), .notBit("\u{661}", at: 1), "a digit of another script")
    }
}
