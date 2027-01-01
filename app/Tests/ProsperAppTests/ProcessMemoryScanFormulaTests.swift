import Foundation
@testable import ProcessMemoryCore
import ProcessMemoryToolCore
import XCTest

/// #3484: a search by a formula: what is read, what is refused and where, and what it finds.
final class ProcessMemoryScanFormulaTests: XCTestCase {
    private static let start: UInt64 = 0x10000

    private struct Dice {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (state ^ state >> 29) &* 0xBF58_476D_1CE4_E5B9 >> 7 ^ state >> 41
        }
    }

    private func bytes<T>(_ values: [T]) -> [UInt8] { values.withUnsafeBytes(Array.init) }

    private func run(_ formula: String, _ type: ValueType, _ now: [UInt8], _ old: [UInt8], step: Int? = nil) throws -> PieceHits {
        let rule = try ScanRule(formula: formula, for: .number(type))
        var hits = PieceHits()
        try now.withUnsafeBytes { now in try old.withUnsafeBytes { try PieceCompare.run(rule, piece: now, old: $0, step: step, into: &hits) } }
        return hits
    }

    private func holds<T>(_ formula: String, _ type: ValueType, _ value: T, _ before: T) throws -> Bool {
        XCTAssertEqual(MemoryLayout<T>.size, type.size)
        return try run(formula, type, bytes([value]), bytes([before])).count == 1
    }

    private func check<T>(_ type: ValueType, _: T.Type, _ rows: [(String, T, T, Bool)]) throws {
        for (formula, value, before, wanted) in rows {
            XCTAssertEqual(try holds(formula, type, value, before), wanted, "\(type): \(formula), value \(value), before \(before)")
        }
    }

    // MARK: Answers

    func testWholeNumbers() throws {
        try check(.int32, Int32.self, [
            ("value > 100 and value % 5 = 0", 105, 0, true), ("value > 100 and value % 5 = 0", 103, 0, false), ("value > 100 and value % 5 = 0", 100, 0, false),
            ("value % 5 = -3", -103, 0, true), ("value / 2 = 3", 7, 0, true), ("value / 2 = -3", -7, 0, true), ("value / 2.0 = 3.5", 7, 0, true),
            ("2 + 3 * value = 17", 5, 0, true), ("(2 + 3) * value = 25", 5, 0, true), ("10 - 3 - 2 = value", 5, 0, true), ("100 / 10 / 5 = value", 2, 0, true),
            ("not value = 5", 5, 0, false), ("not value = 5", 6, 0, true), ("not not value = 5", 5, 0, true), ("not value = 5 and value > 0", -1, 0, false),
            ("-value = 5", -5, 0, true), ("- -value = 5", 5, 0, true), ("3 - -value = 8", 5, 0, true), ("value = \u{2212}5", -5, 0, true), ("value = --5", 5, 0, true),
            ("VALUE = 0XfF AnD 1<2", 255, 0, true), ("\tvalue\n=\u{A0}5 ", 5, 0, true),
            ("value != 5", 5, 0, false), ("value != 5", 4, 0, true), ("value < 5", 5, 0, false), ("value < 5", 4, 0, true), ("value > 5", 5, 0, false),
            ("value > 5", 6, 0, true), ("value <= 5", 5, 0, true), ("value <= 5", 6, 0, false), ("value >= 5", 5, 0, true), ("value >= 5", 4, 0, false),
            ("value - before = -10", 5, 15, true), ("(value + 1) > (before + 1)", 5, 4, true), ("(value + 1) >= (before + 1)", 4, 5, false),
        ])
    }

    func testAndBindsMoreThanOr() throws {
        try check(.int32, Int32.self, [
            ("value = 1 or value = 2 and before = 9", 1, 0, true), ("value = 1 or value = 2 and before = 9", 2, 0, false),
            ("before = 9 and value = 2 or value = 1", 1, 0, true), ("(value = 1 or value = 2) and before = 9", 1, 0, false),
        ])
    }

    func testFunctions() throws {
        try check(.int32, Int32.self, [
            ("abs(value) = 5", -5, 0, true), ("min(value, before) = 2", 7, 2, true), ("min(value, before) = 2", 2, 7, true), ("max(value, before) = 7", 7, 2, true),
            ("max(value, before) = 7", 2, 7, true), ("max(value, 2.5) = 2.5", 1, 0, true), ("max(value, 2.5) = 3", 3, 0, true),
            ("floor(value / 2.0) = 3", 7, 0, true), ("floor(value / 2.0) = -4", -7, 0, true), ("round(value / 2.0) = 4", 7, 0, true),
            ("round(value / 2.0) = -4", -7, 0, true), ("floor(value) = 7 and round(value) = 7", 7, 0, true),
            ("sqrt(value) = 3", 9, 0, true), ("sqrt(value) > 1.41 and sqrt(value) < 1.42", 2, 0, true), ("sqrt(16) = value", 4, 0, true),
            ("bitand(value, 0xF0) = 0x30", 0x3C, 0, true), ("bitor(value, 3) = 7", 4, 0, true), ("bitxor(value, before) = 6", 5, 3, true),
            ("bitand(value, 0xFF) = 0xFE", -2, 0, true), ("shl(value, 4) = 80", 5, 0, true), ("shl(value, 1) = -10", -5, 0, true), ("shr(value, 1) = -4", -7, 0, true),
            ("shr(value, before) = 2", 8, 2, true), ("shl(1, 62) > value", 0, 0, true), ("shr(value, 63) = -1", -1, 0, true),
        ])
        try check(.double, Double.self, [
            ("floor(value) = -3", -2.5, 0, true), ("round(value) = 3", 2.5, 0, true), ("round(value) = -3", -2.5, 0, true), ("abs(value) = 2.5", -2.5, 0, true),
            ("min(value, before) = 1.5", 2, 1.5, true), ("max(value, before) = 2", 2, 1.5, true), ("sqrt(value) = 1.5", 2.25, 0, true),
        ])
    }

    /// The table in `ScanFormula`.
    func testAWholeNumberThatMeetsADecimalOneBecomesDecimal() throws {
        try check(.int32, Int32.self, [
            ("(value + 0.5) + (value + 1) = 11.5", 5, 0, true), ("(value + 1) - (value * 0.5) = 3.5", 5, 0, true), ("value - (value * 0.5) = 2.5", 5, 0, true),
            ("(value * 0.5) - value = -2.5", 5, 0, true), ("before = 1.5 * value", 4, 6, true), ("value > 4.5", 5, 0, true), ("value > 4.5", 4, 0, false),
            ("4.5 > value", 4, 0, true), ("value = 5.0", 5, 0, true), ("abs(value - before) < 0.5", 5, 5, true), ("abs(value - before) < 0.5", 5, 4, false),
            ("value + before * 0.5 = 7", 5, 4, true), ("-(value * 0.5) = -2.5", 5, 0, true),
        ])
        // Past 2 to the 53rd only the nearest one is left; whole against whole stays exact.
        try check(.int64, Int64.self, [("value = 9007199254740993.0", 1 << 53, 0, true), ("value = 9007199254740993", 1 << 53, 0, false)])
        try check(.uint64, UInt64.self, [("value / 2.0 > 9000000000000000000", .max, 0, true), ("-(value * 0.5) < 0", 5, 0, true)])
    }

    func testDecimals() throws {
        try check(.float, Float.self, [
            ("value = 0.1", 0.1, 0, true), ("value > 0.1", 0.1, 0, false), ("value = 3", 3, 0, true), ("value = 0xFF", 255, 0, true),
            ("abs(value - before) < 0.5", 1, 1.25, true), ("abs(value - before) < 0.5", 1, 1.5, false), ("value % 1 = 0.5", 2.5, 0, true),
            ("value % 2 = -1.5", -3.5, 0, true), ("-value = 5", -5, 0, true), ("value = 0", -0.0, 0, true), ("value = 16777217", 16_777_216, 0, true),
        ])
        try check(.double, Double.self, [
            ("value = 0.1", 0.1, 0, true), ("value * 3 - 1 = 0.5", 0.5, 0, true), ("value / 4 = 0.5", 2, 0, true), ("value + before = 4", 1.5, 2.5, true),
            ("value != 2 and value < 3 and value <= 2.5 and value > 2 and value >= 2.5", 2.5, 0, true), ("value != 2.5", 2.5, 0, false),
            ("value > 100", .infinity, 0, true), ("value < before", 1, .infinity, true), ("-value < 0 and abs(value) > 5", .infinity, 0, true),
        ])
    }

    private func checkEnds<T: FixedWidthInteger>(_ type: ValueType, _: T.Type) throws {
        try check(type, T.self, [
            ("value = \(T.min)", T.min, 0, true), ("value = \(T.max)", T.max, 0, true), ("value = \(T.max)", T.min, 0, false),
            ("value < \(T.min)", T.min, 0, false), ("value > \(T.max)", T.max, 0, false), ("value >= \(T.min) and value <= \(T.max)", T.min, 0, true),
            ("value >= \(T.min) and value <= \(T.max)", T.max, 0, true), ("value > before", T.max, T.min, true), ("value < before", T.min, T.max, true),
        ])
        // Reckoned in 64 bits: only the types that have as many can go past the end.
        if T.bitWidth < 64 {
            try check(type, T.self, [("value + 1 = \(Int64(T.max) + 1)", T.max, 0, true), ("before - value = \(Int64(T.min) - Int64(T.max))", T.max, T.min, true)])
        }
    }

    func testBothEndsOfEachWholeType() throws {
        try checkEnds(.int8, Int8.self); try checkEnds(.uint8, UInt8.self); try checkEnds(.int16, Int16.self); try checkEnds(.uint16, UInt16.self)
        try checkEnds(.int32, Int32.self); try checkEnds(.uint32, UInt32.self); try checkEnds(.int64, Int64.self); try checkEnds(.uint64, UInt64.self)
        try check(.uint64, UInt64.self, [("value = 0xFFFFFFFFFFFFFFFF", .max, 0, true), ("shr(value, 63) = 1", .max, 0, true), ("abs(value) = 5", 5, 0, true),
                            ("max(value, before) - min(value, before) = 5", 5, 10, true)])
        try check(.int64, Int64.self, [("value = 0x7FFFFFFFFFFFFFFF", .max, 0, true), ("value % before = 0", .min, -1, true)])
    }

    private func checkNoAnswer<T>(_ type: ValueType, _: T.Type, _ rows: [(String, T, T)]) throws {
        for (formula, value, before) in rows {
            // Neither it nor its opposite, and nothing beside it helps.
            for text in [formula, "not (\(formula))", "value = value or \(formula)", "not (\(formula)) or value = value"] {
                XCTAssertFalse(try holds(text, type, value, before), "\(type): \(text), value \(value), before \(before)")
            }
        }
    }

    func testWhatHasNoAnswerIsNoHit() throws {
        try checkNoAnswer(.int64, Int64.self, [
            ("value + 9223372036854775807 < 0", 1, 0), ("value - 2 > 0", .min, 0), ("value * 4 = 0", 1 << 62, 0), ("-value < 0", .min, 0), ("abs(value) < 0", .min, 0),
            ("value / before = 0", 5, 0), ("value % before = 0", 5, 0), ("value / before < 0", .min, -1), ("shl(value, before) = 1", 1, 64), ("shl(value, before) = 0", 1, -1),
            ("shr(value, before) = 1", 1, 64), ("shr(value, before) = 0", 1, -1), ("shl(value, 1) = 0", .min, 0), ("sqrt(value) >= 0", -1, 0), ("value / 0.0 > 0", 1, 0), ("value % 0.0 = 0", 1, 0),
        ])
        try checkNoAnswer(.uint64, UInt64.self, [("value + 1 = 0", .max, 0), ("value - before > 5", 5, 10), ("value * 2 > 5", .max, 0), ("value / before = 0", 5, 0), ("shl(value, 1) > 5", .max, 0)])
        try checkNoAnswer(.double, Double.self, [
            ("value * 10 > 0", 1e308, 0), ("value + value > 0", 1e308, 0), ("value / before > 0", 1, 0), ("value % before = 0", 1, 0), ("sqrt(value) = 0", -1, 0), ("value - value = 0", .infinity, 0),
            ("value + 1 > 5", .infinity, 0), ("value > 1", .nan, 0), ("value = 1", .nan, 0), ("value != 1", .nan, 0), ("value > before", 1, .nan),
        ])
        try checkNoAnswer(.float, Float.self, [("value > 1", .nan, 0), ("value > before", 1, .nan)])
        XCTAssertTrue(try holds("value > 1", .double, 5, Double.nan), "before is not asked for")
    }

    // MARK: Refusals

    /// The place of the mistake stands between « and ».
    private func refusal(_ marked: String, _ type: ValueType = .int32, isFirst: Bool = false) -> (FormulaMistake?, Range<Int>) {
        let from = marked.utf16.firstIndex(of: 0xAB).map { marked.utf16.distance(from: marked.utf16.startIndex, to: $0) } ?? -1
        let to = marked.utf16.firstIndex(of: 0xBB).map { marked.utf16.distance(from: marked.utf16.startIndex, to: $0) - 1 } ?? -1
        do {
            _ = try ScanRule(formula: marked.filter { $0 != "«" && $0 != "»" }, for: .number(type), isFirst: isFirst)
            return (nil, from..<max(from, to))
        } catch { return (error, from..<max(from, to)) }
    }

    func testEachMistakeSaysWhatAndWhere() {
        let long = "1" + String(repeating: "0", count: 40), short = "0." + String(repeating: "0", count: 50) + "1"
        let rows: [(FormulaMistake.Reason, ValueType, [String])] = [
            (.empty, .int32, ["«»", "  «»"]),
            (.hiddenSign, .int32, ["value«\u{200B}» > 1"]),
            (.unknownSign, .int32, ["value «&» 3", "value «!» 3", "value > 1 and «😀»", "value > 1 «;»"]),
            (.unknownWord, .int32, ["«health» > 5", "value > 1 «é»", "«value1» > 1"].map { $0.replacing(" «é»", with: " and «é»") }),
            (.valueMissing, .int32, ["value >«»", "value > «»= 3", "value > 1 and«»", "«»+5 < value", "(«»)", "abs(«») > 1", "value > 1 and «»or value < 3", "-«»", "min(value, «») > 1"]),
            (.signMissing, .int32, ["value «»5 > 3", "value > 1 «»value", "(value «»5) > 1", "value > 1 «»(value > 2)", "min(value «»3) > 1"]),
            (.openBracket, .int32, ["«(»value > 1", "abs«(»value", "min«(»value, 2"]),
            (.strayBracket, .int32, ["value > 1«)»"]),
            (.strayComma, .int32, ["value > 0«,»5", "(value«,» 1) > 1"]),
            (.bracketMissing, .int32, ["abs «»value > 1", "value > abs«»"]),
            (.takes(1), .int32, ["abs(value«,» 2) > 1"]),
            (.takes(2), .int32, ["min(value«») > 1", "max(1, value«,» 3) > 1"]),
            (.notANumber, .int32, ["value > «1e5»", "«1.2.3» < value", "value > «.5»", "value > «0xZ1»", "value > «12ab»"]),
            (.unfinishedNumber, .int32, ["value > 5.«»", "value > 0x«»"]),
            (.tooLarge, .int64, ["value > «9223372036854775808»", "value > -«9223372036854775809»", "value > «0x10000000000000000»", "value > «\(long)»"]),
            (.tooLarge, .uint64, ["value < «18446744073709551616»"]),
            (.tooLarge, .float, ["value < «\(long)»", "value < «\(long).5»"]),
            (.tooLarge, .double, ["value < «1\(String(repeating: "0", count: 400))»"]),
            (.tooSmall, .float, ["value > «\(short)»"]),
            (.belowZero, .uint64, ["value > «-»1", "«-»value < 3"]),
            (.comparedTwice, .int32, ["1 < value «<» 5", "value = 1 «=» 1"]),
            (.notAQuestion, .int32, ["«value + 1»", "«value» and value > 1", "value > 1 and «value»", "«value» or value > 1", "value > 1 or «3»", "not «value»", "«abs(value)»", "«(value)»"]),
            (.numberNeeded, .int32, ["«(value > 1)» + 2 > 1", "abs(«value > 1») > 0", "value > «(value = 1)»", "min(1, «value > 1») > 0", "-«(value > 1)» > 0"]),
            (.wholeNeeded, .int32, ["bitand(value, «1.5») = 0", "shl(«value / 2.0», 1) = 2", "shr(«sqrt(value)», 1) = 2", "bitor(«0.5», 1) = value", "bitxor(1, «0.5») = value"]),
            (.wholeNeeded, .float, ["bitand(«value», 1) = 0"]),
            (.asksNothing, .int32, ["«1 < 2»"]),
        ]
        for (reason, type, texts) in rows {
            for text in texts {
                let (mistake, range) = refusal(text, type)
                XCTAssertEqual(mistake, FormulaMistake(reason: reason, range: range), "\(type): \(text)")
            }
        }
        let (first, range) = refusal("value > «before»", isFirst: true)
        XCTAssertEqual(first, FormulaMistake(reason: .nothingBefore, range: range))
        XCTAssertNil(refusal("value > 1", isFirst: true).0)
        XCTAssertNil(refusal("value > \(short)", .double).0, "a double can hold it")
    }

    func testTheLimits() throws {
        func made(_ text: String) -> FormulaMistake? {
            do { _ = try ScanFormula(text, type: .int32); return nil } catch { return error }
        }
        let length = ScanFormula.lengthLimit, depth = ScanFormula.depthLimit, steps = ScanFormula.stepLimit
        XCTAssertNil(made("value > 1" + String(repeating: " ", count: length - 9)))
        XCTAssertEqual(made("value > 1" + String(repeating: " ", count: length - 8)), FormulaMistake(reason: .tooLong(limit: length), range: 0..<length + 1))

        func nested(_ count: Int) -> String { String(repeating: "(", count: count) + "value" + String(repeating: ")", count: count) + " > 1" }
        XCTAssertNil(made(nested(depth)))
        XCTAssertEqual(made(nested(depth + 1)), FormulaMistake(reason: .tooDeep(limit: depth), range: depth..<depth + 1))
        XCTAssertEqual(made(String(repeating: "abs(", count: depth + 1) + "value"), FormulaMistake(reason: .tooDeep(limit: depth), range: depth * 4 + 3..<depth * 4 + 4))
        XCTAssertNil(made(Array(repeating: "(value > 1)", count: depth + 5).joined(separator: " or ")), "one after the other is not deep")

        // One comparison and so many plus signs.
        func sum(_ count: Int) -> String { "0<value" + String(repeating: "+1", count: count) }
        XCTAssertNil(made(sum(steps - 1)))
        XCTAssertEqual(try ScanFormula(sum(steps - 1), type: .int32).steps.count, steps)
        // The comparison comes last, and its sign stands at 1.
        XCTAssertEqual(made(sum(steps)), FormulaMistake(reason: .tooManySteps(limit: steps), range: 1..<2))
        // Many signs in a row are no depth and no steps.
        XCTAssertNil(made(String(repeating: "not ", count: 200) + "value = " + String(repeating: "-", count: 150) + "5"))
    }

    func testEachMistakeHasASentenceOfItsOwn() {
        let reasons: [FormulaMistake.Reason] = [
            .empty, .tooLong(limit: 1000), .tooDeep(limit: 1000), .tooManySteps(limit: 1000), .hiddenSign, .unknownSign, .unknownWord, .valueMissing, .signMissing, .openBracket,
            .strayBracket, .strayComma, .bracketMissing, .takes(1), .takes(2), .notANumber, .unfinishedNumber, .tooLarge, .tooSmall, .belowZero, .comparedTwice, .notAQuestion,
            .numberNeeded, .wholeNeeded, .asksNothing, .nothingBefore, .oneTypeOnly,
        ]
        let texts = reasons.map { ScanWords.formula($0, locale: Locale(identifier: "en_US")) }
        XCTAssertEqual(Set(texts).count, texts.count)
        for text in texts { XCTAssertTrue(text.hasSuffix(".") && !text.lowercased().contains("scan"), text) }
        XCTAssertEqual(ScanWords.formula(.tooLong(limit: 1000), locale: Locale(identifier: "de_DE")), "A formula can have 1.000 characters at most.")
    }

    // MARK: The rule

    func testWhereAFormulaCannotBe() throws {
        for subject in [ScanSubject.text, .bytes, .allNumbers, .bits, .together] {
            XCTAssertThrowsError(try ScanRule(formula: "value > 1", for: subject)) {
                XCTAssertEqual($0 as? FormulaMistake, FormulaMistake(reason: .oneTypeOnly, range: 0..<9), "\(subject)")
            }
        }
        let plain = try ScanRule(formula: "value > 1", for: .number(.int32)), older = try ScanRule(formula: "value > before", for: .number(.int32))
        XCTAssertTrue(plain.makesSense && older.makesSense)
        XCTAssertFalse(plain.needsOldBytes)
        XCTAssertTrue(older.needsOldBytes)
        XCTAssertNotEqual(plain, older)

        let session = ScanSession(memory: FakeTarget(pages: 1), settings: scanSettings(tempDir()))
        XCTAssertThrowsError(try session.first(older) { _ in }) { XCTAssertEqual($0 as? ScanRefusal, .needsEarlierScan) }
        // The kind alone says nothing.
        for bare in [try ScanRule(.formula, type: .int32), try ScanRule(.formula, type: .double)] {
            XCTAssertFalse(bare.makesSense)
            XCTAssertThrowsError(try session.first(bare) { _ in }) { XCTAssertEqual($0 as? ScanRefusal, .badRule) }
            var hits = PieceHits()
            try [UInt8](repeating: 0, count: 80).withUnsafeBytes { try PieceCompare.run(bare, piece: $0, into: &hits) }
            XCTAssertEqual(hits.count, 0)
        }
        XCTAssertTrue(LabRule(.formula, .int32, first: "value > 1", locale: "").makesSense, "#3496: it travels to the tool")

        var hits = PieceHits()
        XCTAssertThrowsError(try [UInt8](repeating: 0, count: 8).withUnsafeBytes { try PieceCompare.run(older, piece: $0, into: &hits) }) {
            XCTAssertEqual($0 as? PieceFault, .noOldBytes)
        }
        XCTAssertEqual(try first(session, plain), .done)
        XCTAssertThrowsError(try session.next(ScanRule(formula: "value > 1", for: .number(.float))) { _ in }) { XCTAssertEqual($0 as? ScanRefusal, .otherType(.int32)) }
    }

    // MARK: Any bytes

    /// Every act, with numbers from memory on both sides.
    private static let wild = [
        "value + before > value - before", "value * before != before * value + 1", "value / before <= before", "value % before >= 0", "-value < abs(before)",
        "min(value, before) = floor(value) or max(value, before) = round(before)", "sqrt(value) < before / 2.5", "value * 0.5 + before % 0.3 > sqrt(before)",
        "bitand(value, before) = bitor(value, before) or bitxor(value, before) > 5", "shl(value, before) > shr(value, before)", "shl(before, bitand(value, 63)) != 0",
    ]

    func testAnyBytesNeverTrap() throws {
        var dice = Dice(state: 3484)
        func some(_ count: Int) -> [UInt8] {
            // Whole runs of the bytes that ends of types are made of, between made-up ones.
            var result: [UInt8] = []
            while result.count < count {
                let roll = dice.next()
                let one: [UInt8] = [[0], [0xFF], [0, 0, 0, 0, 0, 0, 0, 0x80], [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F], [0, 0, 0xC0, 0x7F], [1, 0, 0, 0, 0, 0, 0, 0]][Int(roll % 6)]
                for _ in 0..<(roll >> 8) % 9 { result += one }
                for _ in 0..<(roll >> 16) % 24 { result.append(UInt8(truncatingIfNeeded: dice.next())) }
            }
            return Array(result.prefix(count))
        }
        let now = some(9_001), old = some(9_001)
        for type in ValueType.allCases {
            for formula in Self.wild {
                if type.isDecimal, formula.contains("bit") || formula.contains("sh") { continue }
                if type == .uint64, formula.hasPrefix("-") { continue }
                for step in [type.size, 1, 3] {
                    let plain = try run(formula, type, now, old, step: step), turned = try run("not (\(formula))", type, now, old, step: step)
                    XCTAssertEqual(plain.slots, (now.count - type.size) / step + 1)
                    XCTAssertTrue(zip(plain.words, turned.words).allSatisfy { $0 & $1 == 0 }, "\(type) \(step) \(formula)")
                    XCTAssertGreaterThan(plain.count + turned.count, 0, "\(type) \(step) \(formula)")
                    XCTAssertLessThan(plain.offsets().last ?? 0, now.count - type.size + 1)
                }
            }
        }
    }

    func testAnyWordsInAnyOrderNeverTrap() {
        let words = ["value", "before", "=", "<", "+", "and", "(", ")", "or", "not", ",", "-", "*", "/", "%", ">", "!=", "<=", "abs(", "min(", "shl(", "sqrt(", "0", "1.5", "0xFF",
                     "9223372036854775808", ".", "é", "\u{200B}", "😀", "5."]
        var dice = Dice(state: 84), read = 0
        let bytes = (0..<512).map { _ in UInt8(truncatingIfNeeded: dice.next()) }
        for round in 0..<6_000 {
            // Half of them of the few words in front, which make a formula now and then.
            let most = UInt64(round % 2 == 0 ? words.count : 8)
            let text = (0..<1 + Int(dice.next() % 12)).map { _ in words[Int(dice.next() % most)] }.joined(separator: " ")
            for type in [ValueType.int32, .uint64, .double] {
                do {
                    _ = try run(text, type, bytes, bytes)
                    read += 1
                } catch let error as FormulaMistake {
                    XCTAssertTrue(error.range.lowerBound >= 0 && error.range.upperBound <= text.utf16.count, text)
                } catch { XCTFail("\(error)") }
            }
        }
        XCTAssertGreaterThan(read, 0, "none was a formula")
    }

    // MARK: Searches

    private func target(_ values: [Int32]) -> [(start: UInt64, bytes: [UInt8])] { [(Self.start, bytes(values))] }

    /// Many hits and few, over more than one piece and with two at work, against the same said in Swift.
    func testAFirstAndANextSearchFindWhatALoopFinds() throws {
        var dice = Dice(state: 7)
        let count = 10 * FakeTarget.page / 4 + 5
        let then = (0..<count).map { _ in Int32(truncatingIfNeeded: dice.next() % 4_000) - 2_000 }
        let now = then.map { dice.next() % 3 == 0 ? $0 : $0 + Int32(dice.next() % 9) - 4 }
        let firsts: [(String, (Int64) -> Bool)] = [
            ("value > 100 and value % 5 = 0", { $0 > 100 && $0 % 5 == 0 }), ("value % 1000 = 7 or value = -1500", { $0 % 1000 == 7 || $0 == -1500 }),
            ("not (value < 0 or bitand(value, 1) = 1)", { $0 >= 0 && $0 & 1 == 0 }),
        ]
        let nexts: [(String, (Int64, Int64) -> Bool)] = [
            ("value - before >= 2 or value = before", { $0 - $1 >= 2 || $0 == $1 }), ("abs(value - before) < 1.5 and value * 2 > before", { abs($0 - $1) < 2 && $0 * 2 > $1 }),
            ("value % 3 = 0", { value, _ in value % 3 == 0 }),
        ]
        for (one, fits) in firsts {
            for (two, still) in nexts {
                let memory = FakeTarget(target(then)), session = ScanSession(memory: memory, settings: scanSettings(tempDir(), workers: 2))
                XCTAssertEqual(try first(session, ScanRule(formula: one, for: .number(.int32), isFirst: true)), .done)
                let held = then.indices.filter { fits(Int64(then[$0])) }
                XCTAssertGreaterThan(held.count, 0)
                XCTAssertEqual(try addresses(session), held.map { Self.start + UInt64($0 * 4) }, one)
                memory.replace(target(now))
                XCTAssertEqual(try next(session, ScanRule(formula: two, for: .number(.int32))), .done)
                let left = held.filter { still(Int64(now[$0]), Int64(then[$0])) }
                XCTAssertGreaterThan(left.count, 0)
                XCTAssertEqual(try addresses(session), left.map { Self.start + UInt64($0 * 4) }, "\(one), then \(two)")
            }
        }
    }

    /// A long formula over one piece: asked every 4,096 places, and after a no not one more is worked out.
    func testItAsksInsideAPieceWhetherItIsStillWanted() throws {
        let rule = try ScanRule(formula: "value = 0", for: .number(.int8)), zeros = [UInt8](repeating: 0, count: 5 * 4096 + 7)
        for most in [0, 2, 100] {
            var asked = 0, hits = PieceHits()
            // Used before, so that what is left of it would be seen.
            try zeros.withUnsafeBytes { try PieceCompare.run(rule, piece: $0, into: &hits) }
            XCTAssertEqual(hits.count, zeros.count)
            try zeros.withUnsafeBytes { try PieceCompare.run(rule, piece: $0, into: &hits, isWanted: { asked += 1; return asked <= most }) }
            XCTAssertEqual(asked, min(most + 1, 6))
            XCTAssertEqual(hits.count, min(most * 4096, zeros.count))
            var places = 0
            hits.forEachOffset { _ in places += 1 }
            XCTAssertEqual(places, hits.count)
        }
    }

    func testAtEveryByteAndOverTheBorderOfAPiece() throws {
        let memory = FakeTarget(pages: 5), session = ScanSession(memory: memory, settings: scanSettings(tempDir()))
        // The second one lies in two pieces.
        let places = [Self.start + 1, Self.start + 4 * UInt64(FakeTarget.page) - 2, Self.start + 5 * UInt64(FakeTarget.page) - 4]
        for place in places { memory.put(Int32(0x1234_5678), at: place) }
        XCTAssertEqual(try first(session, ScanRule(formula: "value / 2 = 0x91A2B3C", for: .number(.int32)), step: 1), .done)
        XCTAssertEqual(try addresses(session), places)
    }

    func testBeforeIsTheValueOfTheSearchThatIsMeant() throws {
        let a = Self.start + 8, b = Self.start + 64, memory = FakeTarget(pages: 6), session = ScanSession(memory: memory, settings: scanSettings(tempDir()))
        func put(_ first: Int32, _ second: Int32) { memory.put(first, at: a); memory.put(second, at: b) }
        put(10, 10)
        XCTAssertEqual(try first(session, scanRule(.unknown)), .done)
        put(20, 5)
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        put(15, 7)
        let rule = try ScanRule(formula: "value - before = 5 or value = before + 2", for: .number(.int32))
        for (base, want) in [(nil, [b]), (2, [b]), (1, [a])] as [(Int?, [UInt64])] {
            XCTAssertEqual(try ending { try session.next(rule, base: base, done: $0) }, .done)
            XCTAssertEqual(try addresses(session), want, "\(String(describing: base))")
            XCTAssertTrue(session.undo())
        }
    }
}
