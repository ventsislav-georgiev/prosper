import Foundation
@testable import ProcessMemoryCore
import ProcessMemoryToolCore
import XCTest

/// #3539: types of one's own: what is shown, the way back, the search and what is written down. No memory but these rows of bytes.
final class OwnTypeTests: XCTestCase {
    private static let us = Locale(identifier: "en_US_POSIX"), german = Locale(identifier: "de_DE")

    private func bytes<T>(_ values: [T]) -> [UInt8] { values.withUnsafeBytes(Array.init) }

    private func made(_ type: ValueType, _ formula: String, back: String? = nil, isTurned: Bool = false, name: String = "Health") throws -> OwnType {
        try OwnType(name: name, type: type, isTurned: isTurned, formula: formula, back: back)
    }

    private func miss(_ body: () throws -> Void) -> OwnTypeMiss? {
        do { try body(); return nil } catch { return error as? OwnTypeMiss }
    }

    private func fault(_ body: () throws -> Void) -> OwnTypeFault? {
        do { try body(); return nil } catch { return error as? OwnTypeFault }
    }

    // MARK: O1, O3: shown and typed

    func testAValueIsShownAndTyped() throws {
        let rows: [(ValueType, String, Bool, [UInt8], String)] = [
            (.int32, "value / 8", false, bytes([Int32(96)]), "12"), (.int32, "value / 8", true, [0, 0, 0, 96], "12"), (.int32, "value * 8", true, bytes([Int32(-2).byteSwapped]), "-16"),
            (.int8, "value + 1000", true, [0xFF], "999"), (.uint16, "bitxor(value, 0xFF00)", true, [0xFF, 0x01], "1"), (.int32, "value / 2.0", false, bytes([Int32(7)]), "3.5"),
            (.uint64, "value - 10", false, bytes([UInt64.max]), "18446744073709551605"), (.double, "value * 8", true, bytes([Double(0.5).bitPattern.byteSwapped]), "4"),
            // As exact as the type: a double would be 0.800000011920929.
            (.float, "value * 8", false, bytes([Float(0.1)]), "0.8"),
        ]
        for (type, formula, isTurned, own, text) in rows {
            let one = try made(type, formula, isTurned: isTurned)
            XCTAssertEqual(try one.text(own, locale: Self.us), text, formula)
            XCTAssertEqual(try one.bytes(text, locale: Self.us), own, formula)
        }
        let half = try made(.int32, "value / 2.0")
        XCTAssertEqual(try half.text(bytes([Int32(7)]), locale: Self.german), "3,5")
        XCTAssertEqual(try half.bytes("3,5", locale: Self.german), bytes([Int32(7)]))
        // A decimal result is a little beside the whole number; the nearest is meant.
        let tenth = try made(.int32, "value * 0.1")
        XCTAssertEqual(try tenth.bytes(try tenth.text(bytes([Int32(3)]), locale: Self.us), locale: Self.us), bytes([Int32(3)]))
        XCTAssertEqual(try tenth.bytes("0.3", locale: Self.us), bytes([Int32(3)]))
    }

    func testATypedChangeCalculatesWithTheShownNumber() throws {
        let own = bytes([Int32(96)]), one = try made(.int32, "value / 8")
        for (text, wanted) in [("+5", 136), ("*2", 192), ("/3", 32), ("+-2", 80), ("7", 56)] as [(String, Int32)] {
            XCTAssertEqual(try one.change(text, own: own, locale: Self.us), bytes([wanted]), text)
        }
        XCTAssertEqual(miss { _ = try one.change("/5", own: own, locale: Self.us) }, .value(.leavesRest))
        XCTAssertEqual(miss { _ = try one.change("+5", own: nil, locale: Self.us) }, .value(.notRead))
    }

    func testWhatCannotBeShownOrTypedIsAMiss() throws {
        let shown: [(ValueType, String, [UInt8], OwnTypeMiss)] = [
            (.int64, "value * 8", bytes([Int64.max]), .noAnswer), (.int32, "100 / value", bytes([Int32(0)]), .noAnswer), (.int32, "value / 0", bytes([Int32(1)]), .noAnswer),
            (.int32, "shl(1, value)", bytes([Int32(64)]), .noAnswer), (.uint64, "value - 10", bytes([UInt64(9)]), .noAnswer), (.double, "value + 1", bytes([Double.nan]), .noAnswer),
            (.double, "value", bytes([Double.infinity]), .notFinite), (.float, "value * 8", bytes([Float(1e38)]), .notFinite), (.int32, "value", [1, 2], .value(.cannotBeRead)),
        ]
        for (type, formula, own, wanted) in shown {
            let one = try made(type, formula)
            XCTAssertEqual(miss { _ = try one.text(own, locale: Self.us) }, wanted, "\(type) \(formula)")
        }
        let typed: [(ValueType, String, String?, String, OwnTypeMiss)] = [
            (.int8, "value * 8", nil, "1024", .outside), (.int32, "value * 8", nil, "12", .neverShown), (.int32, "value / 2.0", nil, "3.3", .neverShown),
            (.int32, "value / 2.0", nil, "1e300", .outside), (.uint8, "value + 1", nil, "0", .outside), (.uint64, "value + 10", nil, "5", .noAnswer), (.double, "value / 8", nil, "1.7e308", .noAnswer),
            (.double, "value / 8", nil, "infinity", .notFinite), (.double, "value / 8", nil, "nan", .notFinite), (.float, "value * 8", nil, "1e-45", .outside), (.float, "value / 8", nil, "1e38", .outside),
            (.int32, "shl(value, 1)", "shr(value, 64)", "8", .noAnswer), (.int32, "abs(value)", "value / 0", "8", .noAnswer), (.int32, "abs(value)", nil, "8", .noWayBack),
            (.int32, "value / 8", nil, "", .value(.typed(.empty))), (.int32, "value / 8", nil, "1.5", .value(.typed(.notWhole))), (.int32, "value / 8", nil, "x", .value(.typed(.notANumber))),
        ]
        for (type, formula, back, text, wanted) in typed {
            let one = try made(type, formula, back: back)
            XCTAssertEqual(miss { _ = try one.bytes(text, locale: Self.us) }, wanted, "\(type) \(formula), \(text)")
        }
        XCTAssertEqual(try made(.int8, "value * 8").bytes("1016", locale: Self.us), [127], "the end of the type")
        let all: [OwnTypeMiss] = [.value(.leavesRest), .noAnswer, .notFinite, .outside, .neverShown, .noWayBack]
        XCTAssertEqual(Set(all.map(OwnTypeWords.miss)).count, all.count)
    }

    func testWhatIsNoType() {
        func mistake(_ formula: String, _ back: String? = nil) -> OwnTypeFault? { fault { _ = try made(.int32, formula, back: back) } }
        XCTAssertEqual(mistake("value > 1"), .formula(FormulaMistake(reason: .numberNeeded, range: 0..<9)))
        XCTAssertEqual(mistake("value + before"), .formula(FormulaMistake(reason: .nothingBefore, range: 8..<14)))
        XCTAssertEqual(mistake("5"), .formula(FormulaMistake(reason: .asksNothing, range: 0..<1)))
        XCTAssertEqual(mistake(" "), .formula(FormulaMistake(reason: .empty, range: 1..<1)))
        XCTAssertEqual(mistake("abs(value)", "health"), .back(FormulaMistake(reason: .unknownWord, range: 0..<6)))
        let long = "value" + String(repeating: " ", count: ScanFormula.lengthLimit)
        XCTAssertEqual(mistake(long), .formula(FormulaMistake(reason: .tooLong(limit: ScanFormula.lengthLimit), range: 0..<long.utf16.count)))
        XCTAssertEqual(fault { _ = try made(.int32, "value", name: " ") }, .name(.empty))
        XCTAssertEqual(fault { _ = try made(.int32, "value", name: "a\u{200B}") }, .name(.hiddenSign))
        XCTAssertEqual(OwnTypeWords.fault(.formula(FormulaMistake(reason: .empty, range: 0..<0)), locale: Self.us), "Type a formula, such as value / 8.")
        for reason in [FormulaMistake.Reason.empty, .unknownWord, .valueMissing, .signMissing, .asksNothing, .nothingBefore] {
            XCTAssertFalse(OwnTypeWords.fault(.formula(FormulaMistake(reason: reason, range: 0..<0)), locale: Self.us).contains("before,"), "\(reason)")
        }
    }

    // MARK: O2: the way back

    func testTheWayBackIsWorkedOut() throws {
        let rows: [(ValueType, String, String?)] = [
            (.int32, "value", "value"), (.int32, "value / 8", "value * 8"), (.int32, "value * 8 + 3", "(value - 3) / 8"), (.int32, "3 + 8 * value", "(value - 3) / 8"),
            (.int32, "100 - value", "100 - value"), (.int32, "100 / value", "100 / value"), (.int32, "-value", "-value"), (.int32, "(value - 5) / -2", "(value * -2) + 5"),
            (.int32, "bitxor(value, 0xFF)", "bitxor(value, 255)"), (.int32, "bitxor(255, value) + 1", "bitxor(value - 1, 255)"), (.int32, "value / 8.0", "value * 8.0"),
            (.double, "value * 0.0000001", "value / 0.0000001"), (.double, "value * 10000000000000000000000", "value / 10000000000000000000000.0"), (.float, "value * 0.1", "value / 0.1"),
            (.int32, "value + value", nil), (.int32, "value * 8 + value", nil), (.int32, "bitxor(value, value)", nil), (.int32, "value * 0", nil), (.int32, "value / 0", nil), (.int32, "0 / value", nil),
            (.int32, "abs(value)", nil), (.int32, "value % 5", nil), (.int32, "value * (2 + 3)", nil), (.int32, "sqrt(value)", nil), (.int32, "bitand(value, 7)", nil),
        ]
        for (type, formula, back) in rows {
            let one = try made(type, formula)
            XCTAssertEqual(one.back, back, formula)
            XCTAssertEqual(one.canBeWritten, back != nil, formula)
            XCTAssertEqual(one.isBackWorkedOut, back != nil, formula)
        }
        let root = try made(.int32, "sqrt(value)", back: "value * value")
        XCTAssertEqual(root.back, "value * value")
        XCTAssertFalse(root.isBackWorkedOut)
        XCTAssertEqual(try root.bytes("3", locale: Self.us), bytes([Int32(9)]))
        XCTAssertEqual(try made(.int32, "value / 8", back: "value * 9").back, "value * 8", "nobody is asked for what follows from the formula")
    }

    func testTheCheckSaysForWhichNumbersTheWayBackIsAnother() throws {
        func told(_ type: ValueType, _ formula: String, back: String? = nil, isTurned: Bool = false) throws -> [String] {
            try made(type, formula, back: back, isTurned: isTurned).doubts(locale: Self.us).map(OwnTypeWords.doubt)
        }
        for (type, formula) in [(.int32, "value * 8"), (.int32, "bitxor(value, 0x55)"), (.uint8, "100 - value"), (.int16, "value / 2.0"), (.double, "value"), (.float, "value / 3")] as [(ValueType, String)] {
            XCTAssertEqual(try told(type, formula), [], formula)
            XCTAssertEqual(try told(type, formula, isTurned: true), [], formula)
        }
        let eighth = try told(.int32, "value / 8")
        XCTAssertTrue(eighth.contains("100 in memory is shown as 12, and typed again it becomes 96."), "\(eighth)")
        XCTAssertTrue(eighth.contains { $0.hasPrefix("-1 in") } && eighth.contains { $0.hasPrefix("2147483647 in") }, "\(eighth)")
        XCTAssertFalse(eighth.contains { $0.hasPrefix("0 in") }, "\(eighth)")
        XCTAssertTrue(try told(.int64, "value * 8").contains("9223372036854775807 in memory: The formula of this type gives no number here."))
        XCTAssertTrue(try told(.int32, "abs(value)", back: "value").contains("-7 in memory is shown as 7, and typed again it becomes 7."))
        XCTAssertTrue(try told(.int32, "value % 200", back: "value + 1").contains { $0.contains("Typed again: ") })
        XCTAssertEqual(try told(.int32, "abs(value)"), [])
    }

    // MARK: O4: the search

    private func found(_ search: OwnTypeSearch, _ now: [UInt8], _ old: [UInt8]? = nil) throws -> [Int] {
        let old = old ?? now
        var hits = PieceHits()
        try now.withUnsafeBytes { now in try old.withUnsafeBytes { try PieceCompare.run(search.rule, piece: now, old: $0, step: nil, into: &hits) } }
        return hits.offsets().map { $0 / search.rule.type.size }
    }

    private struct Ask {
        let kind: RuleKind, first: String, second: String, isNot: Bool
        init(_ kind: RuleKind, _ first: String, _ second: String = "", not isNot: Bool = false) { (self.kind, self.first, self.second, self.isNot) = (kind, first, second, isNot) }

        func fits(_ value: Double) -> Bool {
            let a = Double(first) ?? .nan, b = Double(second) ?? .nan
            let fits = switch kind {
            case .exact: value == a
            case .more: value > a
            case .less: value < a
            default: value >= min(a, b) && value <= max(a, b)
            }
            return fits != isNot
        }
    }

    private static let asks: [Ask] = [false, true].flatMap { isNot in
        ["12", "-12", "0", "85", "5000"].flatMap { [Ask(.exact, $0, not: isNot), Ask(.more, $0, not: isNot), Ask(.less, $0, not: isNot)] }
            + [Ask(.between, "-3", "40", not: isNot), Ask(.between, "40", "-3", not: isNot), Ask(.between, "7", "7", not: isNot)]
    }

    /// Each search against a plain loop over the same values. `seen` is nil where the formula has no answer. Gives the kinds that were asked.
    private func compare<T: FixedWidthInteger>(_ one: OwnType, _ values: [T], _ asks: [Ask] = asks, _ seen: (T) -> Double?) throws -> Set<RuleKind> {
        XCTAssertEqual(MemoryLayout<T>.size, one.type.size)
        let memory = bytes(one.isTurned ? values.map(\.byteSwapped) : values)
        var kinds: Set<RuleKind> = []
        for ask in asks {
            let what = "\(one.formula), \(one.type), turned \(one.isTurned): \(ask)"
            let wanted = values.indices.filter { seen(values[$0]).map(ask.fits) ?? false }
            do {
                let search = try one.search(ask.kind, ask.first, ask.second, isNot: ask.isNot, locale: Self.us)
                XCTAssertTrue(try found(search, memory) == wanted, what)
                kinds.insert(search.rule.kind)
                // It is one that the tool takes as it is.
                XCTAssertTrue(LabRule(search.rule.kind, one.type, first: search.first, second: search.second, isNot: search.rule.isNot, locale: "en_US_POSIX").makesSense, what)
            } catch OwnTypeSearchFault.neverShown { XCTAssertEqual(wanted.count, 0, what) }
        }
        return kinds
    }

    func testTheSearchFindsWhatAPlainLoopFinds() throws {
        let all = Array(Int16.min...Int16.max)
        for isTurned in [false, true] {
            let up = try compare(made(.int16, "value / 8", isTurned: isTurned), all) { Double($0 / 8) }
            let down = try compare(made(.int16, "100 - value * 3", isTurned: isTurned), all) { Double(100 - Int($0) * 3) }
            let neither = try compare(made(.int16, "abs(value - 50)", isTurned: isTurned), all) { Double(abs(Int($0) - 50)) }
            let mixed = try compare(made(.int16, "bitxor(value, 85)", isTurned: isTurned), all) { Double($0 ^ 85) }
            _ = try compare(made(.uint16, "value + 1", isTurned: isTurned), Array(UInt16.min...UInt16.max)) { Double($0) + 1 }
            XCTAssertEqual(neither, [.formula])
            XCTAssertEqual(mixed, [.formula])
            XCTAssertEqual(up, isTurned ? [.formula] : [.between])
            XCTAssertEqual(down, isTurned ? [.exact, .formula] : [.exact, .between])
        }
        _ = try compare(made(.int8, "value * -2", isTurned: true), Array(Int8.min...Int8.max)) { Double($0) * -2 }
    }

    func testTheEndsOfTheWidestTypes() throws {
        let signed: [Int64] = [.min, .min + 1, -(1 << 60) - 1, -(1 << 60), -200, -100, -13, -12, -1, 0, 1, 2, 5, 12, 13, 85, 255, 256, 5000, 1 << 59, 1 << 60, (1 << 60) + 1, .max - 1, .max]
        let plain: [UInt64] = [0, 1, 9, 10, 11, 17, 22, 50, 95, 5009, 5010, 5011, 1 << 63, .max - 1, .max]
        for isTurned in [false, true] {
            _ = try compare(made(.int64, "value * 8", isTurned: isTurned), signed) { $0.multipliedReportingOverflow(by: 8).overflow ? nil : Double($0 * 8) }
            _ = try compare(made(.int64, "value", isTurned: isTurned), signed) { Double($0) }
            let asks = Self.asks.filter { !$0.first.hasPrefix("-") && !$0.second.hasPrefix("-") }
            _ = try compare(made(.uint64, "value - 10", isTurned: isTurned), plain, asks) { $0 < 10 ? nil : Double($0 - 10) }
        }
    }

    func testTheRangeHasTheRightEnds() throws {
        let eighth = try made(.int32, "value / 8"), times = try made(.int32, "value * 8"), turned = try made(.int32, "value * 8", isTurned: true)
        func asked(_ one: OwnType, _ kind: RuleKind, _ text: String) throws -> [String] {
            let search = try one.search(kind, text, locale: Self.us)
            return [search.rule.kind.rawValue, search.first, search.second]
        }
        XCTAssertEqual(try asked(eighth, .exact, "12"), ["between", "96", "103"])
        XCTAssertEqual(try asked(eighth, .exact, "-12"), ["between", "-103", "-96"])
        XCTAssertEqual(try asked(eighth, .exact, "0"), ["between", "-7", "7"])
        XCTAssertEqual(try asked(eighth, .more, "12"), ["between", "104", "2147483647"])
        XCTAssertEqual(try asked(times, .exact, "96"), ["exact", "12", ""])
        XCTAssertEqual(try asked(turned, .exact, "96"), ["exact", "\(Int32(12).byteSwapped)", ""])
        XCTAssertThrowsError(try asked(times, .exact, "12")) { XCTAssertEqual($0 as? OwnTypeSearchFault, .neverShown) }
    }

    func testDecimalsAreSearchedByTheirRange() throws {
        let values = (-2000...2000).map { Double($0) * 0.37 } + [-0.0, 1e300, -1e300, .greatestFiniteMagnitude, .infinity, -.infinity, .nan]
        let asks = Self.asks.filter { $0.kind != .exact }
        for (formula, isRange, seen) in [("3 - value * 0.5", true, { 3 - $0 * 0.5 }), ("value * 4", true, { $0 * 4 }), ("value * value", false, { $0 * $0 })] as [(String, Bool, (Double) -> Double)] {
            let one = try made(.double, formula)
            for ask in asks where !ask.isNot || ask.kind != .between {
                let search = try? one.search(ask.kind, ask.first, ask.second, isNot: ask.isNot, locale: Self.us)
                let wanted = values.indices.filter { seen(values[$0]).isFinite && ask.fits(seen(values[$0])) }
                guard let search else { XCTAssertEqual(wanted.count, 0, "\(formula): \(ask)"); continue }
                XCTAssertEqual(search.rule.kind, isRange ? .between : .formula, "\(formula): \(ask)")
                XCTAssertEqual(try found(search, bytes(values)), wanted, "\(formula): \(ask)")
            }
        }
        // As many digits as typed, as for a number of today.
        let floats: [Float] = [3.1, 3.1125, 3.1249, 3.1251, 3.2, 1e38], eight = try made(.float, "value * 8")
        XCTAssertEqual(try found(eight.search(.exact, "24.9", locale: Self.us), bytes(floats)), [1])
        XCTAssertEqual(try found(eight.search(.exact, "24,9", isNot: true, locale: Self.german), bytes(floats.dropLast())), [0, 2, 3, 4])
    }

    func testUpDownAndTheSearchesOfTheBits() throws {
        for isTurned in [false, true] {
            let old: [Int32] = [80, 80, 80, 80], now: [Int32] = [80, 87, 88, 79]
            func memory(_ values: [Int32]) -> [UInt8] { bytes(isTurned ? values.map(\.byteSwapped) : values) }
            let one = try made(.int32, "VALUE / 8", isTurned: isTurned)
            func hits(_ kind: RuleKind, not isNot: Bool = false) throws -> [Int] { try found(one.search(kind, isNot: isNot, locale: Self.us), memory(now), memory(old)) }
            XCTAssertEqual(try hits(.up), [2], "87 is shown as 10 too")
            XCTAssertEqual(try hits(.down), [3])
            XCTAssertEqual(try hits(.up, not: true), [0, 1, 3])
            XCTAssertEqual(try hits(.same), [0])
            XCTAssertEqual(try hits(.changed), [1, 2, 3])
            XCTAssertEqual(try hits(.unknown), [0, 1, 2, 3])
        }
    }

    func testWhatCannotBeSearchedIsSaid() throws {
        func fault(_ one: OwnType, _ kind: RuleKind, _ text: String = "1", _ second: String = "2") -> OwnTypeSearchFault? {
            do { _ = try one.search(kind, text, second, locale: Self.us); return nil } catch { return error }
        }
        let turned = try made(.float, "value * 8", isTurned: true), plain = try made(.int32, "value * 8")
        for kind in [RuleKind.exact, .more, .between, .up] { XCTAssertEqual(fault(turned, kind), .turnedDecimal, "\(kind)") }
        for kind in [RuleKind.same, .changed, .unknown] { XCTAssertNil(fault(turned, kind), "\(kind)") }
        for kind in [RuleKind.upBy, .downBy, .formula] { XCTAssertEqual(fault(plain, kind), .notForOwnTypes, "\(kind)") }
        XCTAssertEqual(fault(plain, .exact, "x"), .typed(RuleRefusal(field: .first, reason: .notANumber)))
        XCTAssertEqual(fault(plain, .between, "1", ""), .typed(RuleRefusal(field: .second, reason: .empty)))
        let many = try made(.int64, "abs(value) + value + value + value", isTurned: true)
        XCTAssertEqual(fault(many, .exact), .tooLong)
        let all: [OwnTypeSearchFault] = [.typed(RuleRefusal(field: .first, reason: .empty)), .neverShown, .turnedDecimal, .notForOwnTypes, .tooLong]
        XCTAssertEqual(Set(all.map(OwnTypeWords.search)).count, all.count)
    }

    // MARK: O5: written down

    private func read(_ text: String) throws -> OwnTypes { try JSONDecoder().decode(OwnTypes.self, from: Data(text.utf8)) }

    private func entry(_ name: String, id: UUID = UUID(), version: Int = 1, type: String = "int32", formula: String = "value / 8", more: String = "") -> String {
        "{\"version\":\(version),\"id\":\"\(id.uuidString)\",\"name\":\"\(name)\",\"type\":\"\(type)\",\"formula\":\"\(formula)\"\(more)}"
    }

    func testTheListComesBackAsItWas() throws {
        var types = OwnTypes()
        try types.put(made(.int32, "value / 8", isTurned: true))
        try types.put(made(.double, "sqrt(value)", back: "value * value", name: "Root"))
        try types.put(made(.uint8, "abs(value)", name: "Seen only"))
        let data = try JSONEncoder().encode(types)
        XCTAssertEqual(try JSONDecoder().decode(OwnTypes.self, from: data).all, types.all)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(fields.map { Set($0.keys) }, [["version", "id", "name", "type", "turned", "formula"], ["version", "id", "name", "type", "formula", "back"], ["version", "id", "name", "type", "formula"]])
    }

    func testABrokenEntryNeverCostsTheOthers() throws {
        let id = UUID()
        let entries = [
            entry("A", id: id), entry("B", version: 2), "7", "{\"version\":1,\"name\":\"C\"}", entry("D", type: "int128"), entry("E", formula: "value >"), entry("a"), entry("F", id: id), "null",
            "{\"version\":9,\"name\":\"G\",\"formula\":[1]}", entry("H", formula: "abs(value)", more: ",\"back\":\"health\""), entry("I", more: ",\"later\":[{}]"),
        ]
        let types = try read("[\(entries.joined(separator: ","))]")
        XCTAssertEqual(types.all.map(\.name), ["A", "I"])
        XCTAssertEqual(types.left, [
            OwnTypeLeft(number: 2, name: "B", reason: .version(2)), OwnTypeLeft(number: 3, name: nil, reason: .broken), OwnTypeLeft(number: 4, name: "C", reason: .broken), OwnTypeLeft(number: 5, name: "D", reason: .broken),
            OwnTypeLeft(number: 6, name: "E", reason: .refused(.formula(FormulaMistake(reason: .valueMissing, range: 7..<7)))), OwnTypeLeft(number: 7, name: "a", reason: .refused(.taken)),
            OwnTypeLeft(number: 8, name: "F", reason: .broken), OwnTypeLeft(number: 9, name: nil, reason: .broken), OwnTypeLeft(number: 10, name: "G", reason: .version(9)),
            OwnTypeLeft(number: 11, name: "H", reason: .refused(.back(FormulaMistake(reason: .unknownWord, range: 0..<6)))),
        ])
        XCTAssertEqual(types.left.first.map { OwnTypeWords.left($0, locale: Self.us) }, "Type 2, \u{201C}B\u{201D}, was left out: it was made by a newer Prosper.")
        XCTAssertThrowsError(try read("{}"))
    }

    func testNoMoreThanSoManyAreKeptAndLookedAt() throws {
        let many = try read("[\((0..<300).map { entry("T\($0)") }.joined(separator: ","))]")
        XCTAssertEqual(many.all.count, OwnTypes.limit)
        XCTAssertEqual(many.left, [OwnTypeLeft(number: OwnTypes.limit + 1, name: nil, reason: .rest)])
        let broken = try read("[\((0..<300).map { _ in "1" }.joined(separator: ",")),\(entry("Last"))]")
        XCTAssertEqual(broken.all.count, 0)
        XCTAssertEqual(broken.left.count, OwnTypes.looked + 1)
        XCTAssertEqual(broken.left.last?.reason, .rest)

        var types = many
        let more = try made(.int32, "value")
        XCTAssertEqual(fault { try types.put(more) }, .tooMany(limit: OwnTypes.limit))
        let first = try XCTUnwrap(types.all.first)
        try types.put(OwnType(id: first.id, name: "Other", type: .int8, formula: "value"))
        XCTAssertEqual(types.all.first?.name, "Other", "in the same place")
        types.remove(first.id)
        XCTAssertNil(types[first.id].map(\.name))
        try types.put(more)
        XCTAssertEqual(types.all.count, OwnTypes.limit)
    }
}
