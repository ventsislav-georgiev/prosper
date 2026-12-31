import Foundation
@testable import ProcessMemoryCore
import ProsperEngineKernel
import XCTest

/// #3385: percent and "not", and what the panel makes of them, of a text and of bytes.
final class ProcessMemoryShareTests: XCTestCase {
    private static let us = Locale(identifier: "en_US")

    private func rule(_ kind: RuleKind, _ type: ValueType, _ a: String = "", _ b: String = "", not: Bool = false,
                      percent: Bool = true) throws -> ScanRule {
        try ScanRule(kind, type: type, text: a, secondText: b, isNot: not, isPercent: percent, locale: Self.us)
    }

    /// Which of the pairs of an old value and one now fit.
    private func fits<T: BitwiseCopyable>(_ rule: ScanRule, _ pairs: [(old: T, now: T)]) throws -> [Bool] {
        var hits = PieceHits()
        try pairs.map(\.now).withUnsafeBytes { now in
            try pairs.map(\.old).withUnsafeBytes { try PieceCompare.run(rule, piece: now, old: $0, into: &hits) }
        }
        let places = Set(hits.offsets().map { $0 / MemoryLayout<T>.size })
        XCTAssertEqual(places.count, hits.count)
        return pairs.indices.map(places.contains)
    }

    // MARK: Percent

    func testEveryPairOfOneByteAgainstExactNumbers() throws {
        let kinds: [(RuleKind, String, String, low: Int, high: Int?)] = [
            (.upBy, "10", "", 100, nil), (.upBy, "0", "", 0, nil), (.downBy, "7", "", 70, nil), (.downBy, "12.5 %", "", 125, nil),
            (.between, "5", "20", 50, 200), (.between, "20", "5", 50, 200), (.between, "0", "0.5", 0, 5),
        ]
        func check<T: FixedWidthInteger & BitwiseCopyable>(_ type: ValueType, _: T.Type) throws {
            let all = (T.min...T.max).flatMap { old in (T.min...T.max).map { (old: old, now: $0) } }
            for (kind, a, b, low, high) in kinds {
                // In tenths of a percent.
                func expected(_ old: Int, _ now: Int) -> Bool? {
                    if old == 0 { return nil }
                    let change = abs(now - old) * 1000, size = abs(old)
                    if kind != .between, kind == .upBy ? now <= old : now >= old { return false }
                    return change >= low * size && change <= (high ?? .max / 1000) * size
                }
                let plain = try fits(rule(kind, type, a, b), all), turned = try fits(rule(kind, type, a, b, not: true), all)
                let wrong = all.indices.first { index in
                    let wanted = expected(Int(all[index].old), Int(all[index].now))
                    return plain[index] != (wanted == true) || turned[index] != (wanted == false)
                }
                XCTAssertTrue(wrong == nil, "\(type) \(kind) \(a) \(b): \(wrong.map { all[$0] } as Any)")
                XCTAssertTrue(plain.contains(true) && plain.contains(false), "\(kind) \(a)")
            }
        }
        try check(.int8, Int8.self)
        try check(.uint8, UInt8.self)
    }

    func testTheEndsOfEachWholeType() throws {
        func check<T: FixedWidthInteger & BitwiseCopyable>(_ type: ValueType, _: T.Type) throws {
            let pairs: [(old: T, now: T)] = [(.min, .max), (.max, .min), (.max, .max), (0, .max), (.max, .max - 1)]
            XCTAssertEqual(try fits(rule(.upBy, type, "10"), pairs), [T.min != 0, false, false, false, false], "\(type)")
            XCTAssertEqual(try fits(rule(.downBy, type, "100"), pairs), [false, true, false, false, false], "\(type)")
            XCTAssertEqual(try fits(rule(.between, type, "0", "1e300"), pairs), [T.min != 0, true, true, false, true], "\(type)")
        }
        try check(.int8, Int8.self)
        try check(.uint8, UInt8.self)
        try check(.int16, Int16.self)
        try check(.uint16, UInt16.self)
        try check(.int32, Int32.self)
        try check(.uint32, UInt32.self)
        try check(.int64, Int64.self)
        try check(.uint64, UInt64.self)
    }

    func testPercentOfDecimals() throws {
        let nan = Double.nan, inf = Double.infinity, most = Double.greatestFiniteMagnitude, least = Double.leastNonzeroMagnitude
        let pairs: [(old: Double, now: Double)] = [
            (0.1, 0.11), (1, 1.1), (1, 1.0999), (-100, -90), (-100, -110), (0, 5), (-0.0, 5), (nan, 5), (5, nan), (inf, 5), (5, inf),
            (inf, inf), (-most, most), (most, most), (least, least * 2), (100, 121), (100, 120),
        ]
        let up = [true, true, false, true, false, false, false, false, false, false, false, false, true, false, true, true, true]
        XCTAssertEqual(try fits(rule(.upBy, .double, "10"), pairs), up)
        let floats = pairs.prefix(12).map { (old: Float($0.old), now: Float($0.now)) }
        XCTAssertEqual(try fits(rule(.upBy, .float, "10"), floats), Array(up.prefix(12)))
        XCTAssertEqual(try fits(rule(.between, .double, "10", "20"), pairs),
                       [true, true, false, true, true] + [Bool](repeating: false, count: 11) + [true])
        // No share: neither the rule nor its opposite.
        let turned = try fits(rule(.upBy, .double, "10", not: true), pairs)
        XCTAssertEqual(turned, zip(up, pairs).map { !$0 && $1.old.isFinite && $1.now.isFinite && $1.old != 0 })
    }

    func testPercentAsTyped() throws {
        func refusal(_ kind: RuleKind, _ a: String, _ b: String = "") -> RuleRefusal? {
            do { _ = try rule(kind, .int32, a, b); return nil } catch { return error as? RuleRefusal }
        }
        for text in ["10", "10%", " 10 % ", "12.5", "5 + 5", "0", "1e3"] { XCTAssertNil(refusal(.upBy, text), text) }
        for (text, why) in [("", TypedValueRefusal.empty), ("%", .empty), ("-5", .negative), ("x", .notANumber), ("10 %%", .notANumber),
                            ("1e999", .tooLarge), ("1e-999", .tooSmall)] {
            XCTAssertEqual(refusal(.upBy, text), RuleRefusal(field: .first, reason: why), text)
        }
        XCTAssertEqual(refusal(.between, "5", "x"), RuleRefusal(field: .second, reason: .notANumber))
        XCTAssertTrue(try rule(.upBy, .int32, "10").needsOldBytes && rule(.between, .int32, "1", "2").needsOldBytes)
        XCTAssertFalse(try rule(.between, .int32, "1", "2", percent: false).needsOldBytes)
    }

    // MARK: Not

    func testARuleAndItsOppositeShareNothingAndLeaveOutOnlyWhatIsNoNumber() throws {
        let odd: [Double] = [.nan, .infinity, -.infinity, 0, -0.0, 5, 5.04, 7, -5, 12, 1e30]
        let pairs = odd.flatMap { old in odd.map { (old: old, now: $0) } }
        // More than one word of bits, and an end that fills none.
        let wholes = (0..<150).map { (old: Int32($0 % 7), now: Int32($0 % 11)) }
        for kind in RuleKind.allCases where kind.takesNot {
            let plain = try fits(rule(kind, .double, "5", "7", percent: false), pairs)
            let turned = try fits(rule(kind, .double, "5", "7", not: true, percent: false), pairs)
            for (index, pair) in pairs.enumerated() {
                let isNumber = !pair.now.isNaN && !(kind.needsOldBytes && pair.old.isNaN)
                XCTAssertEqual(turned[index], isNumber && !plain[index], "\(kind) \(pair)")
                XCTAssertFalse(plain[index] && !isNumber, "\(kind) \(pair)")
            }
            XCTAssertEqual(try fits(rule(kind, .int32, "5", "7", not: true, percent: false), wholes),
                           try fits(rule(kind, .int32, "5", "7", percent: false), wholes).map { !$0 }, "\(kind)")
        }
        XCTAssertEqual(RuleKind.allCases.filter { !$0.takesNot }, [.same, .changed, .unknown, .formula])
    }

    func testNotAndPercentInASession() throws {
        let target = FakeTarget(pages: 1), start: UInt64 = 0x10000
        for index in 0..<4 { target.put(Int32(100), at: start + UInt64(index * 4)) }
        let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        XCTAssertEqual(try first(session, rule(.exact, .int32, "0", not: true, percent: false)), .done)
        XCTAssertEqual(session.result?.count, 4)
        for (index, now) in [Int32(109), 110, 90, 121].enumerated() { target.put(now, at: start + UInt64(index * 4)) }
        for (kind, not, wanted) in [(RuleKind.upBy, false, [4, 12]), (.upBy, true, [0, 8]), (.downBy, false, [8]), (.between, false, [4, 8])] {
            XCTAssertEqual(try next(session, rule(kind, .int32, "10", "20", not: not)), .done)
            XCTAssertEqual(try addresses(session), wanted.map { start + UInt64($0) }, "\(kind) \(not)")
            XCTAssertTrue(session.undo())
        }
        // Every slot held, with the old bytes in the file.
        XCTAssertEqual(try first(session, rule(.unknown, .int32, percent: false)), .done)
        target.put(Int32(220), at: start + 4)
        XCTAssertEqual(try next(session, rule(.upBy, .int32, "100")), .done)
        XCTAssertEqual(try addresses(session), [start + 4])
    }

    // MARK: The panel

    private func opened(_ events: ScanEvent...) -> ScanPanel {
        var panel = ScanPanel(locale: Self.us)
        for event in [.program(.opened)] + events { XCTAssertNil(panel.handle(event)) }
        return panel
    }

    /// The first search is done and found something.
    private func between(_ events: ScanEvent..., found: Int = 5) -> ScanPanel {
        var panel = ScanPanel(locale: Self.us)
        for event in [.program(.opened)] + events { _ = panel.handle(event) }
        guard case .first(let number, _, _, _)? = panel.handle(.search) else { XCTFail("no search"); return panel }
        XCTAssertNil(panel.handle(.finished(number, .done(found: found))))
        return panel
    }

    private func there(_ panel: ScanPanel) -> Set<ScanControl> {
        Set([.value, .secondValue, .hex, .sign, .step, .not, .percent, .ignoreCase].filter { panel.look($0).isThere })
    }

    func testWhichFieldsAndSwitchesEachShapeShows() {
        XCTAssertEqual(there(opened()), [.value, .hex, .sign, .step, .not])
        XCTAssertEqual(there(opened(.rule(.unknown))), [.hex, .sign, .step])
        XCTAssertEqual(there(opened(.shape(.text))), [.value, .ignoreCase])
        XCTAssertEqual(there(opened(.shape(.bytes))), [.value])
        XCTAssertEqual(opened(.shape(.text)).rules, [.exact])
        var panel = between(.value("5"))
        XCTAssertEqual(there(panel), [.value, .hex, .sign, .step, .not])
        for (rule, wanted) in [(RuleKind.upBy, Set<ScanControl>([.value, .hex, .sign, .step, .not, .percent])),
                               (.between, [.value, .secondValue, .hex, .sign, .step, .not, .percent]), (.changed, [.hex, .sign, .step])] {
            XCTAssertNil(panel.handle(.rule(rule)))
            XCTAssertEqual(there(panel), wanted, "\(rule)")
        }
        panel = between(.shape(.text), .value("abc"))
        XCTAssertEqual(panel.rules, [.exact, .same, .changed])
        XCTAssertEqual(there(panel), [.value, .ignoreCase, .not])
        XCTAssertNil(panel.handle(.rule(.changed)))
        XCTAssertEqual(there(panel), [])
        XCTAssertEqual(there(between(.shape(.bytes), .value("48"))), [.value, .not])
    }

    func testASwitchThatIsNotThereIsNeverOn() {
        var panel = between(.value("5"))
        for event in [ScanEvent.rule(.upBy), .percent(true), .not(true)] { XCTAssertNil(panel.handle(event)) }
        XCTAssertTrue(panel.fields.isPercent && panel.fields.isNot)
        XCTAssertNil(panel.handle(.rule(.between)))
        XCTAssertTrue(panel.fields.isPercent && panel.fields.isNot, "both rules have them")
        let before = panel.fields
        XCTAssertNil(panel.handle(.search))
        XCTAssertFalse(panel.fields.isPercent, "a first search has nothing to compare with")
        XCTAssertTrue(panel.fields.isNot)
        XCTAssertNil(panel.handle(.undo))
        XCTAssertEqual(panel.fields, before)
        XCTAssertNil(panel.handle(.rule(.changed)))
        XCTAssertFalse(panel.fields.isPercent || panel.fields.isNot)
        XCTAssertNil(panel.handle(.percent(true)))
        XCTAssertFalse(panel.fields.isPercent)
    }

    func testTheOrderCarriesWhatIsOnTheScreen() throws {
        var panel = opened(.shape(.text), .value("Gold "), .ignoreCase(true))
        XCTAssertEqual(panel.handle(.search), .first(number: 1, rule: try ScanRule(.exact, searchText: "Gold ", ignoresCase: true), step: 1, area: ScanArea()))
        panel = opened(.everyByte(false), .shape(.bytes), .value("48 ??"))
        XCTAssertEqual(panel.handle(.search), .first(number: 1, rule: try ScanRule(.exact, searchBytes: "48 ??"), step: 1, area: ScanArea()))
        panel = between(.value("5"))
        for event in [ScanEvent.rule(.upBy), .percent(true), .not(true), .value("12.5 %")] { XCTAssertNil(panel.handle(event)) }
        XCTAssertEqual(panel.handle(.next), .next(number: 2, rule: try rule(.upBy, .int32, "12.5", not: true), step: 4, area: ScanArea()))
        // The shortest hit has to fit in: "漢" takes three bytes, or two.
        for (end, reason) in [("12", String?.none), ("11", "There is no room for a value between start and end.")] {
            XCTAssertEqual(opened(.shape(.text), .value("漢"), .start("10"), .end(end)).look(.search).reason, reason)
        }
    }

    func testWhatStaysOfTheValue() {
        var panel = opened(.value("255"), .hex(true), .shape(.bytes))
        XCTAssertEqual(panel.fields.value, "FF", "the letters stay, as the screen shows them")
        XCTAssertFalse(panel.fields.isHex)
        XCTAssertTrue(panel.look(.search).isOn)
        XCTAssertNil(panel.handle(.shape(.text)))
        XCTAssertNil(panel.handle(.shape(.whole2)))
        XCTAssertEqual(panel.fields.value, "FF")
        XCTAssertEqual(panel.note(.value), ScanNote(text: "This is not a number.", offer: nil))
        panel = opened(.sign(false), .shape(.text), .shape(.whole1))
        XCTAssertEqual(panel.fields.type, .uint8, "the sign comes back")
        panel = between(.value("5"))
        for event in [ScanEvent.rule(.upBy), .value("16"), .hex(true), .percent(true)] { XCTAssertNil(panel.handle(event)) }
        XCTAssertEqual(panel.fields.value, "16", "percent has no hex: the same number")
        XCTAssertFalse(panel.fields.isHex)
    }

    func testWordsForEachRefusal() {
        let rows: [(ValueShape, String, String?)] = [
            (.text, String(repeating: "a", count: 257), "This text is too long: 256 characters is the most."), (.text, "x", nil),
            (.bytes, "4G", "Character 2, \u{201C}G\u{201D}, is not part of a byte: use 0 to 9, A to F, and ? or * for a gap."),
            (.bytes, "48 \u{202E}", "Character 4 is not part of a byte: use 0 to 9, A to F, and ? or * for a gap."),
            (.bytes, "48 8", "Character 4 is only half a byte. Type two for each byte, such as 0A or ?A."),
            (.bytes, "?? ??", "These are only gaps. Type at least one half of a byte."),
            (.bytes, String(repeating: "48", count: 257), "This pattern is too long: 256 bytes is the most."),
        ]
        for (shape, value, words) in rows {
            let panel = opened(.shape(shape), .value(value))
            XCTAssertEqual(panel.note(.value)?.text, words)
            XCTAssertEqual(panel.look(.search).reason, words)
        }
        for (shape, words) in [(ValueShape.text, "Type the text to look for."), (.bytes, "Type bytes in hex, such as 48 8B ?? 05.")] {
            var panel = opened(.shape(shape))
            XCTAssertNil(panel.note(.value))
            XCTAssertEqual(panel.look(.search).reason, words)
            XCTAssertNil(panel.handle(.enter))
            XCTAssertEqual(panel.note(.value)?.text, words)
        }
        var panel = between(.value("5"))
        for event in [ScanEvent.rule(.upBy), .percent(true), .value("-5")] { XCTAssertNil(panel.handle(event)) }
        XCTAssertEqual(panel.look(.next).reason, "A percentage here is never below zero. Choose whether the value went up or down.")
        XCTAssertEqual(between(.shape(.text), .value("abc"), found: 0).status,
                       "Nothing found. Start a new search with fewer letters, or with upper and lower case the same.")
        XCTAssertEqual(between(.value("5"), .not(true), found: 0).status, "Nothing found. Start a new search without Not.")
        let names = ValueShape.allCases.map { ScanWords.name($0) } + [false, true].flatMap { percent in
            [RuleKind.exact, .upBy, .downBy, .between].map { ScanWords.name($0, shape: .whole4, isPercent: percent) }
        }
        XCTAssertEqual(Set(names).count, names.count - 1, "only Exactly reads the same with percent")
    }

    func testTheTextOfAHitIsCleanedAsAllOutsideText() {
        // Every sign of the first plane, and some behind it.
        for value in Array(0...0xFFFF as ClosedRange<UInt32>) + [0x1F600, 0xE0001, 0xF0000, 0x10FFFF] {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let text = "a\(Character(scalar))b"
            if ScanWords.shown(text) != OutsideText.shown(text) { XCTFail("U+\(String(value, radix: 16))") }
        }
        for text in ["e" + String(repeating: "\u{301}", count: 9), String(repeating: "x", count: 400), ""] {
            XCTAssertEqual(ScanWords.shown(text), OutsideText.shown(text))
        }
        XCTAssertEqual(ScanWords.text(ScanPlace(address: 1, bytes: Array("a\u{202E}\nb".utf8), form: .utf8)), "ab")
        XCTAssertNil(ScanWords.text(ScanPlace(address: 1, bytes: [0x61])))
    }
}
