import Foundation
import ProcessMemoryCore
import XCTest

/// #3048: one piece of memory against a rule (rows 1 to 7 of the plan, and a slow second compare).
final class ProcessMemoryCompareTests: XCTestCase {
    private static let locale = Locale(identifier: "en_US")

    private func run(_ rule: ScanRule, _ now: [UInt8], _ old: [UInt8]? = nil, starts: Int? = nil,
                     step: Int? = nil) throws -> PieceHits {
        var hits = PieceHits()
        try now.withUnsafeBytes { now in
            if let old {
                try old.withUnsafeBytes { try PieceCompare.run(rule, piece: now, old: $0, starts: starts, step: step, into: &hits) }
            } else {
                try PieceCompare.run(rule, piece: now, starts: starts, step: step, into: &hits)
            }
        }
        return hits
    }

    private func bytes<T>(_ values: [T]) -> [UInt8] { values.withUnsafeBytes(Array.init) }

    /// The indexes of the values that fit.
    private func fit<T>(_ kind: RuleKind, _ type: ValueType, _ values: [T], old: [T]? = nil, _ text: String = "",
                        _ second: String = "") throws -> [Int] {
        XCTAssertEqual(MemoryLayout<T>.size, type.size)
        let rule = try ScanRule(kind, type: type, text: text, secondText: second, locale: Self.locale)
        return try run(rule, bytes(values), old.map(bytes)).offsets().map { $0 / type.size }
    }

    // MARK: Rows 1 to 3

    private func checkLimits<T: FixedWidthInteger>(_ type: ValueType, _: T.Type) throws {
        // -1 is the highest number of a type without a sign, bit by bit.
        let v: [T] = [.min, .max, 0, T(truncatingIfNeeded: -1), 5]
        let name = "\(type)"
        XCTAssertEqual(try fit(.exact, type, v, "\(T.min)"), v.indices.filter { v[$0] == .min }, name)
        XCTAssertEqual(try fit(.exact, type, v, "\(T.max)"), v.indices.filter { v[$0] == .max }, name)
        XCTAssertEqual(try fit(.more, type, v, "5"), T.isSigned ? [1] : [1, 3], name)
        XCTAssertEqual(try fit(.less, type, v, "5"), T.isSigned ? [0, 2, 3] : [0, 2], name)
        XCTAssertEqual(try fit(.more, type, v, "\(T.max)"), [], name)
        XCTAssertEqual(try fit(.less, type, v, "\(T.min)"), [], name)
        XCTAssertEqual(try fit(.between, type, v, "\(T.min)", "\(T.max)"), [0, 1, 2, 3, 4], name)
        XCTAssertEqual(try fit(.between, type, v, "0", "5"), T.isSigned ? [2, 4] : [0, 2, 4], name)

        // now against before: down to the end, up to the end, 0 to -1, -1 to 0, not moved.
        let now: [T] = [.min, .max, T(truncatingIfNeeded: -1), 0, 5], old: [T] = [.max, .min, 0, T(truncatingIfNeeded: -1), 5]
        XCTAssertEqual(try fit(.same, type, now, old: old), [4], name)
        XCTAssertEqual(try fit(.changed, type, now, old: old), [0, 1, 2, 3], name)
        XCTAssertEqual(try fit(.up, type, now, old: old), T.isSigned ? [1, 3] : [1, 2], name)
        XCTAssertEqual(try fit(.down, type, now, old: old), T.isSigned ? [0, 2] : [0, 3], name)

        // By 10, over either end: the sum would go round, and is no hit.
        let end: [T] = [T.min + 4, T.max - 5, 15, 5], from: [T] = [T.max - 5, T.min + 4, 5, 15]
        XCTAssertEqual(try fit(.upBy, type, end, old: from, "10"), [2], name)
        XCTAssertEqual(try fit(.downBy, type, end, old: from, "10"), [3], name)
    }

    func testEachWholeTypeAtItsLimits() throws {
        try checkLimits(.int8, Int8.self)
        try checkLimits(.uint8, UInt8.self)
        try checkLimits(.int16, Int16.self)
        try checkLimits(.uint16, UInt16.self)
        try checkLimits(.int32, Int32.self)
        try checkLimits(.uint32, UInt32.self)
        try checkLimits(.int64, Int64.self)
        try checkLimits(.uint64, UInt64.self)
    }

    private func checkDecimals<T: BinaryFloatingPoint & LosslessStringConvertible>(_ type: ValueType, _: T.Type) throws {
        func n(_ text: String) -> T { T(text) ?? .nan }
        let near = [n("12.45").nextDown, n("12.45"), n("12.5"), n("12.55").nextDown, n("12.55")]
        XCTAssertEqual(try fit(.exact, type, near, "12.5"), [1, 2, 3], "\(type)")
        XCTAssertEqual(try fit(.exact, type, [n("11.4"), n("11.5"), n("12.49"), n("12.5")], "12"), [1, 2], "\(type)")
        XCTAssertEqual(try fit(.exact, type, [n("0"), n("0.04"), n("0.05"), n("0.1"), n("0.15"), n("0.2")], "0.1"), [2, 3],
                       "\(type): not 0 up to 0.2")
        XCTAssertEqual(try fit(.more, type, [n("0.1"), n("0.1").nextUp], "0.1"), [1], "\(type)")
        XCTAssertEqual(try fit(.less, type, [n("0.1"), n("0.1").nextDown], "0.1"), [1], "\(type)")
        XCTAssertEqual(try fit(.between, type, [n("0.1").nextDown, n("0.1"), n("0.2"), n("0.2").nextUp], "0.2", "0.1"), [1, 2],
                       "\(type)")

        let top = T.greatestFiniteMagnitude
        let v: [T] = [.nan, .infinity, -.infinity, -0.0, 0, top, -top]
        XCTAssertEqual(try fit(.exact, type, v, "0"), [3, 4], "\(type)")
        XCTAssertEqual(try fit(.exact, type, v, "\(top)"), [5], "\(type): not infinity")
        XCTAssertEqual(try fit(.exact, type, v, "-\(top)"), [6], "\(type): not minus infinity")
        XCTAssertEqual(try fit(.more, type, v, "0"), [1, 5], "\(type)")
        XCTAssertEqual(try fit(.less, type, v, "0"), [2, 6], "\(type)")
        XCTAssertEqual(try fit(.between, type, v, "-\(top)", "\(top)"), [3, 4, 5, 6], "\(type)")

        // Every pair with "not a number" on a side, then infinities and zeros.
        let now: [T] = [.nan, .nan, 1, .infinity, .infinity, -.infinity, -0.0, top, 3]
        let old: [T] = [.nan, 1, .nan, .infinity, 1, .infinity, 0, -top, 1]
        XCTAssertEqual(try fit(.same, type, now, old: old), [0, 3], "\(type)")
        XCTAssertEqual(try fit(.changed, type, now, old: old), [1, 2, 4, 5, 6, 7, 8], "\(type)")
        XCTAssertEqual(try fit(.up, type, now, old: old), [4, 7, 8], "\(type)")
        XCTAssertEqual(try fit(.down, type, now, old: old), [5], "\(type)")
        XCTAssertEqual(try fit(.upBy, type, now, old: old, "2"), [8], "\(type)")
        XCTAssertEqual(try fit(.downBy, type, old, old: now, "2"), [8], "\(type)")
        XCTAssertEqual(try fit(.upBy, type, now, old: old, "\(top)"), [], "\(type): a difference beyond the type")
        XCTAssertEqual(try fit(.downBy, type, old, old: now, "\(top)"), [], "\(type)")
        XCTAssertEqual(try fit(.upBy, type, [n("0.3")], old: [n("0.1")], "0.2"), [0], "\(type): 0.19999999999999998")
    }

    func testDecimals() throws {
        try checkDecimals(.float, Float.self)
        try checkDecimals(.double, Double.self)
    }

    func testBetweenWithEndsSwappedAndEqual() throws {
        let v: [Int32] = [-6, -5, 0, 7, 8]
        XCTAssertEqual(try fit(.between, .int32, v, "-5", "7"), [1, 2, 3])
        XCTAssertEqual(try fit(.between, .int32, v, "7", "-5"), [1, 2, 3])
        XCTAssertEqual(try fit(.between, .int32, v, "7", "7"), [3])
        XCTAssertEqual(try fit(.between, .double, [12.4, 12.5, 12.6], "12.5", "12.5"), [1])
    }

    // MARK: Rows 4 to 7

    func testTheFirstAndTheLastSlotOfAPiece() throws {
        let rule = try ScanRule(.exact, type: .uint32, text: "7", locale: Self.locale)
        var hits = PieceHits()
        for slots in [1, 2, 63, 64, 65, 127, 128, 129] {
            var values = [UInt32](repeating: 0, count: slots)
            values[0] = 7
            values[slots - 1] = 7
            try values.withUnsafeBytes { try PieceCompare.run(rule, piece: $0, into: &hits) }
            XCTAssertEqual(hits.offsets(), slots == 1 ? [0] : [0, (slots - 1) * 4], "\(slots) slots, the hits used again")
            XCTAssertEqual(hits.count, slots == 1 ? 1 : 2)
            XCTAssertEqual(hits.slots, slots)
        }
    }

    func testStepOneFindsAValueOverTheBorderOfTwoPiecesOnce() throws {
        let rule = try ScanRule(.exact, type: .uint32, text: "0x01020304", locale: Self.locale)
        for place in 0...(256 - 4) {
            var region = [UInt8](repeating: 0, count: 256)
            region.replaceSubrange(place..<(place + 4), with: [4, 3, 2, 1])
            let first = try run(rule, Array(region[0..<(128 + 3)]), starts: 128, step: 1).offsets()
            let second = try run(rule, Array(region[128...]), step: 1).offsets().map { $0 + 128 }
            XCTAssertEqual(first + second, [place])
            // Two regions that do not touch are read without the bytes behind them.
            let apart = try run(rule, Array(region[0..<128]), starts: 128, step: 1).offsets() + second
            XCTAssertEqual(apart, (125..<128).contains(place) ? [] : [place])
        }
    }

    func testStepOneChangedFindsTheSlotsOverTheChangedByteOnly() throws {
        let old = [UInt8](repeating: 9, count: 200)
        var now = old
        now[100] = 8
        let rule = try ScanRule(.changed, type: .int32)
        XCTAssertEqual(try run(rule, now, old, step: 1).offsets(), [97, 98, 99, 100])
        XCTAssertEqual(try run(rule, now, old, step: 4).offsets(), [100])
        XCTAssertEqual(try run(ScanRule(.changed, type: .uint8), now, old).offsets(), [100])
        XCTAssertEqual(try run(ScanRule(.same, type: .int32), now, old, step: 1).count, 197 - 4)
    }

    func testAPieceThatEndsInsideAValueAndOldBytesThatAreMissing() throws {
        let exact = try ScanRule(.exact, type: .int64, text: "0", locale: Self.locale)
        for count in 0..<8 {
            let hits = try run(exact, [UInt8](repeating: 0, count: count))
            XCTAssertEqual(hits.slots, 0)
            XCTAssertEqual(hits.offsets(), [])
        }
        XCTAssertEqual(try run(exact, [UInt8](repeating: 0, count: 23)).offsets(), [0, 8])
        XCTAssertEqual(try run(exact, [UInt8](repeating: 0, count: 23), step: 5).offsets(), [0, 5, 10, 15])
        XCTAssertEqual(try run(exact, [UInt8](repeating: 0, count: 23), starts: 0).slots, 0)
        XCTAssertEqual(try run(exact, [UInt8](repeating: 0, count: 23), starts: -4).slots, 0)

        func fault(_ rule: ScanRule, old: Int?, step: Int? = nil) -> PieceFault? {
            do {
                _ = try run(rule, [UInt8](repeating: 0, count: 23), old.map { [UInt8](repeating: 0, count: $0) }, step: step)
                return nil
            } catch { return error as? PieceFault }
        }
        let same = try ScanRule(.same, type: .int64)
        XCTAssertEqual(fault(same, old: nil), .noOldBytes)
        XCTAssertEqual(fault(same, old: 15), .noOldBytes)
        XCTAssertNil(fault(same, old: 16), "enough for both slots")
        XCTAssertEqual(fault(same, old: 23, step: 0), .badStep)
        XCTAssertEqual(fault(exact, old: nil, step: -8), .badStep)
    }

    func testUnknownKeepsEverySlotWithoutBits() throws {
        let hits = try run(ScanRule(.unknown, type: .int16), [1, 2, 3, 4, 5])
        XCTAssertTrue(hits.isAll)
        XCTAssertEqual(hits.words, [])
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits.offsets(), [0, 2])
        var again = hits
        try [UInt8](repeating: 0, count: 4).withUnsafeBytes {
            try PieceCompare.run(ScanRule(.changed, type: .int16), piece: $0, old: $0, into: &again)
        }
        XCTAssertFalse(again.isAll, "the hits of an unknown scan used again")
        XCTAssertEqual(again.offsets(), [])
    }

    // MARK: Against a slow and simple compare

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// The bits of one random value: now and then any bits, else an odd one, else one near the typed numbers.
    private func pick(_ type: ValueType, _ random: inout Seeded) -> UInt64 {
        let roll = random.next()
        let small = Int64((roll >> 8) % 40)
        if roll % 8 == 0 { return random.next() }
        switch type {
        case .float:
            let odd: [Float] = [.nan, .infinity, -.infinity, -0.0, .greatestFiniteMagnitude, 12.45, 12.55]
            return UInt64((roll % 8 == 1 ? odd[Int(small) % odd.count] : 12 + Float(small) / 20).bitPattern)
        case .double:
            let odd: [Double] = [.nan, .infinity, -.infinity, -0.0, .greatestFiniteMagnitude, 12.45, 12.55]
            return (roll % 8 == 1 ? odd[Int(small) % odd.count] : 12 + Double(small) / 20).bitPattern
        default:
            let odd: [UInt64] = [0, .max, 0x7F, 0x80, 0x7FFF, 0x8000, 0x7FFF_FFFF, 0x8000_0000, 1 << 63, (1 << 63) - 1]
            return roll % 8 == 1 ? odd[Int(small) % odd.count] : UInt64(bitPattern: 80 + small)
        }
    }

    func testOneRandomMegabyteOfEachTypeAndRuleAgainstASlowCompare() throws {
        var random = Seeded(state: 3048)
        for type in ValueType.allCases {
            let size = type.size, slots = (1 << 20) / size
            var now: [UInt8] = [], old: [UInt8] = []
            var nowBits: [UInt64] = [], oldBits: [UInt64] = []
            let mask: UInt64 = size == 8 ? .max : (1 << UInt64(size * 8)) - 1
            for _ in 0..<slots {
                let a = pick(type, &random) & mask
                let b = random.next() % 3 == 0 ? a : pick(type, &random) & mask
                nowBits.append(a)
                oldBits.append(b)
                for byte in 0..<size {
                    now.append(UInt8(truncatingIfNeeded: a >> UInt64(byte * 8)))
                    old.append(UInt8(truncatingIfNeeded: b >> UInt64(byte * 8)))
                }
            }
            for kind in RuleKind.allCases where kind != .formula {
                let text = type.isDecimal ? "12.5" : "100", second = type.isDecimal ? "13.1" : "90"
                let by = kind == .upBy || kind == .downBy
                let rule = try ScanRule(kind, type: type, text: by ? (type.isDecimal ? "0.5" : "3") : text, secondText: second,
                                        locale: Self.locale)
                let hits = try run(rule, now, old)
                XCTAssertEqual(hits.slots, slots)
                if kind == .unknown {
                    XCTAssertTrue(hits.isAll && hits.count == slots, "\(type)")
                    continue
                }
                var words = [UInt64](repeating: 0, count: (slots + 63) / 64), count = 0
                for slot in 0..<slots {
                    let fits = type.isDecimal ? Self.slowDecimal(kind, type, nowBits[slot], oldBits[slot])
                        : Self.slowWhole(kind, type, nowBits[slot], oldBits[slot])
                    if fits {
                        words[slot / 64] += 1 << UInt64(slot % 64)
                        count += 1
                    }
                }
                XCTAssertGreaterThan(count, 0, "\(type) \(kind): the bytes hold no hit")
                XCTAssertLessThan(count, slots, "\(type) \(kind): the bytes hold no miss")
                XCTAssertEqual(hits.count, count, "\(type) \(kind)")
                XCTAssertTrue(hits.words == words, "\(type) \(kind): other hits")
            }
        }
    }

    /// Whole numbers by the order of their bits in 64 bits without a sign.
    private static func slowWhole(_ kind: RuleKind, _ type: ValueType, _ now: UInt64, _ old: UInt64) -> Bool {
        let signed = [.int8, .int16, .int32, .int64].contains(type)
        let top: UInt64 = 1 << UInt64(type.size * 8 - 1)
        // Moved up by half the range, a number with a sign keeps its order without one.
        func order(_ bits: UInt64) -> UInt64 { signed ? bits ^ top : bits }
        let shift = signed ? top : 0
        let a = order(now), b = order(old)
        switch kind {
        case .exact: return now == 100
        case .more: return a > 100 + shift
        case .less: return a < 100 + shift
        case .between: return !(a < 90 + shift) && !(a > 100 + shift)
        case .same: return now ^ old == 0
        case .changed: return now ^ old != 0
        case .up: return a > b
        case .down: return b > a
        case .upBy: return a > b && a - b == 3
        case .downBy: return b > a && b - a == 3
        case .unknown: return true
        case .formula: return false   // ProcessMemoryScanFormulaTests
        }
    }

    /// Decimals as doubles; a difference of floats is rounded to a float.
    private static func slowDecimal(_ kind: RuleKind, _ type: ValueType, _ now: UInt64, _ old: UInt64) -> Bool {
        let single = type == .float
        func number(_ bits: UInt64) -> Double {
            single ? Double(Float(bitPattern: UInt32(bits))) : Double(bitPattern: bits)
        }
        func typed(_ value: Double) -> Double { single ? Double(Float(value)) : value }
        let a = number(now), b = number(old)
        switch kind {
        case .same: return now ^ old == 0
        case .changed: return now ^ old != 0
        default: break
        }
        if a.isNaN { return false }
        switch kind {
        case .exact: return !(a < typed(12.45)) && a < typed(12.55)
        case .more: return a > 12.5
        case .less: return a < 12.5
        case .between: return !(a < 12.5) && !(a > typed(13.1))
        default: break
        }
        if b.isNaN { return false }
        switch kind {
        case .up: return a > b
        case .down: return b > a
        default:
            let by = typed(kind == .upBy ? a - b : b - a)
            return !by.isNaN && !(by < typed(0.45)) && by < typed(0.55)
        }
    }
}
