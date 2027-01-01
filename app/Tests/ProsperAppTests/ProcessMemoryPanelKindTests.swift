import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3447: all number types at once, bits and several values in the search panel.
final class ProcessMemoryPanelKindTests: XCTestCase {
    private static let us = Locale(identifier: "en_US"), kinds: [ValueShape] = [.allNumbers, .bits, .together]
    private static let typed: [ValueShape: String] = [.allNumbers: "7", .bits: "111", .together: "4:7 4:7"]

    private func opened(_ events: ScanEvent..., locale: Locale = us) -> ScanPanel {
        var panel = ScanPanel(locale: locale)
        _ = panel.handle(.program(.opened))
        for event in events { XCTAssertNil(panel.handle(event), "\(event)") }
        return panel
    }
    private func rows(_ panel: ScanPanel) -> [String] { panel.fields.table.rows.map(\.text) }
    private func id(_ panel: ScanPanel, _ index: Int) -> Int { panel.fields.table.rows.dropFirst(index).first?.id ?? -1 }

    /// Each rule and each switch that can be pressed, in a first and in a next search, given to a real session.
    func testAKindOffersOnlyWhatTheEngineTakes() throws {
        let folder = tempDir(), start: UInt64 = 0x10000
        var searches = 0
        for shape in Self.kinds {
            for isNext in [false, true] {
                var base = opened(.shape(shape), .value(Self.typed[shape] ?? ""))
                let target = FakeTarget(pages: 1, at: start)
                for index in 0..<4 { target.put(Int32(7), at: start + UInt64(index * 4)) }
                func search(_ session: ScanSession, _ order: ScanOrder?, _ name: String) throws {
                    searches += 1
                    switch order {
                    case .first(_, let rule, let step, let area)?: _ = try ending { try session.first(rule, step: step, ending: area.ending, done: $0) }
                    case .next(_, let rule, _, _, _, _)?: _ = try ending { try session.next(rule, done: $0) }
                    default: XCTFail("\(name): no search")
                    }
                }
                let session = ScanSession(memory: target, settings: scanSettings(folder))
                if isNext {
                    try search(session, base.handle(.search), "\(shape), first")
                    XCTAssertNil(base.handle(.finished(1, .done(found: session.result?.count ?? 0))))
                    XCTAssertGreaterThan(session.result?.count ?? 0, 0, "\(shape)")
                }
                XCTAssertEqual(base.rules.contains(.more), shape == .allNumbers, "\(shape)")
                for rule in base.rules {
                    for press in [ScanEvent.rule(rule), .not(true), .percent(true), .rounding(.cut), .everyByte(true), .ending("8"), .hex(true), .sign(false)] {
                        var panel = base
                        _ = panel.handle(.rule(rule))
                        _ = panel.handle(.secondValue("9"))
                        _ = panel.handle(press)
                        let name = "\(shape), \(rule), \(press), \(isNext ? "next" : "first")", order = panel.handle(isNext ? .next : .search)
                        do { try search(session, order, name) } catch { XCTFail("\(name): the engine refused it: \(error)") }
                        if isNext { XCTAssertTrue(session.undo(), name) }
                    }
                }
            }
        }
        XCTAssertGreaterThan(searches, 100)
    }

    func testWhatAKindCannotDoIsGreyWithItsReason() {
        for shape in Self.kinds {
            let panel = opened(.shape(shape), .value(Self.typed[shape] ?? ""))
            for control in [ScanControl.not, .step, .ending] {
                let look = panel.look(control)
                XCTAssertTrue(look.isThere && !look.isOn && look.reason?.isEmpty == false, "\(shape), \(control)")
            }
            XCTAssertTrue(panel.look(.search).isOn, "\(shape)")
        }
        let all = opened(.shape(.allNumbers))
        XCTAssertTrue(all.look(.hex).reason != nil && all.look(.sign).reason != nil && all.look(.rounding).isOn)
        XCTAssertEqual(all.look(.search).reason, "Type a number.")
        XCTAssertEqual(ScanPanel(locale: Self.us).look(.search).reason, "Choose a program first.")
    }

    /// Double takes whatever a whole type takes, so two numbers always have a type in common.
    func testTwoNumbersOfAnyKindGoTogether() {
        for (first, second) in [("0x1F", "1.5"), ("18446744073709551615", "-0.5"), ("-9223372036854775808", "0xFFFFFFFFFFFFFFFF"), ("2+3", "1e30")] {
            var panel = opened(.shape(.allNumbers), .rule(.between), .value(first), .secondValue(second))
            XCTAssertTrue(panel.note(.value) == nil && panel.note(.secondValue) == nil, first)
            guard case .first? = panel.handle(.search) else { return XCTFail("\(first) and \(second): no search") }
        }
        let panel = opened(.shape(.allNumbers), .rule(.between), .value("1"), .secondValue("x"))
        XCTAssertTrue(panel.note(.value) == nil && panel.note(.secondValue) != nil && !panel.look(.search).isOn)
    }

    // MARK: bits

    func testBitsAsTypedAndAsANumber() throws {
        var panel = opened(.shape(.bits), .value("0000 0101"), .asNumber(true))
        XCTAssertEqual([panel.fields.value, panel.fields.bitCount], ["5", "8"])
        XCTAssertNil(panel.handle(.bitCount("4")))
        guard case .first(_, let rule, let step, _)? = panel.handle(.search) else { return XCTFail("no search") }
        XCTAssertEqual(rule, try ScanRule(.exact, searchBits: "0101"))
        XCTAssertEqual(step, 1)
        XCTAssertEqual(MemorySearch(rule, step: step, area: ScanArea(), fields: panel.fields, locale: Self.us).first, "0101", "the tool reads bits, not the number")
        panel = opened(.shape(.bits), .asNumber(true), .value("-1"), .bitCount("3"), .asNumber(false))
        XCTAssertEqual(panel.fields.value, "111")
        panel = opened(.shape(.bits), .asNumber(true), .value("16"), .bitCount("4"))
        XCTAssertEqual(panel.note(.value)?.text, "This number does not fit into 4 bits.")
        for count in ["0", "65", "x", ""] {
            XCTAssertNil(panel.handle(.bitCount(count)))
            XCTAssertNotNil(panel.note(.bitCount), count)
            XCTAssertFalse(panel.look(.search).isOn, count)
        }
        panel = opened(.shape(.bits), .value("102"))
        XCTAssertEqual(panel.note(.value)?.text, "Character 3 is no bit. Use 0, 1, and ? or * for one that does not matter.")
    }

    func testOneOrTwoBitsAreSaidBefore() {
        for (text, isSaid) in [("1", true), ("10", true), ("1?0", true), ("101", false), ("", false), ("2", false)] {
            XCTAssertEqual(opened(.shape(.bits), .value(text)).warning != nil, isSaid, text)
        }
        XCTAssertNotNil(opened(.shape(.bits), .asNumber(true), .value("1"), .bitCount("2")).warning)
        XCTAssertNil(opened(.value("1")).warning)
        XCTAssertTrue(opened(.shape(.bits), .value("1")).look(.search).isOn, "it is said, not forbidden")
    }

    func testABitIsCountedFromTheLowest() {
        // 0b0110_1000: the run 1101 begins at bit 3.
        XCTAssertEqual(ScanSought.bits([0x68], from: 3, count: 4), "1101")
        XCTAssertEqual(ScanSought.bits([0x80, 0x01], from: 7, count: 2), "11", "over a border")
        XCTAssertNil(ScanSought.bits([0x80], from: 7, count: 2))
        XCTAssertEqual(ScanSought.bits([UInt8](repeating: 0xFF, count: 9), from: 7, count: 64), String(repeating: "1", count: 64))
    }

    // MARK: several values

    func testTheTableAndTheLineSayTheSame() throws {
        var panel = opened(.shape(.together), .value("4:100 F:1.5 S:'it''s' B:'48 ??' W:3 2R:0-500 4:=1 D:* BA:8"))
        XCTAssertEqual(rows(panel), ["100", "1.5", "it's", "48 ??", "3", "0 to 500", "=1", "any"])
        XCTAssertEqual(panel.fields.table.rows.map(\.kind), [.whole4, .float, .textAnyCase, .bytes, .gap, .whole2, .whole4, .double])
        XCTAssertEqual([panel.fields.table.spacing, panel.fields.table.stretch], ["8", ""])
        let before = panel.fields.table.together
        // The same text typed again writes the line anew.
        XCTAssertNil(panel.handle(.row(.text(id(panel, 0), "100"))))
        XCTAssertEqual(panel.fields.table.together, before)
        XCTAssertEqual(panel.fields.table.line, "BA:8 4:100 F:1.5 S:'it''s' B:'48 ??' W:3 2R:0-500 4:=1 D:*")
        XCTAssertNil(panel.handle(.row(.text(id(panel, 0), "7"))))
        XCTAssertTrue(panel.fields.table.line.contains("4:7 "))
        XCTAssertNil(panel.handle(.row(.remove(id(panel, 1)))))
        XCTAssertEqual(rows(panel), ["7", "it's", "48 ??", "3", "0 to 500", "=1", "any"])
        for event in [ScanEvent.order(.any), .stretch("64")] { XCTAssertNil(panel.handle(event)) }
        XCTAssertTrue(panel.fields.table.line.contains("BS:64 OOO:U"))
        XCTAssertNil(panel.handle(.value("4:1 4:")))
        XCTAssertEqual(rows(panel), ["1", "any"])
        XCTAssertEqual(panel.fields.table.order, .given)
        XCTAssertNil(panel.handle(.value("4:1 4x")))
        XCTAssertEqual(rows(panel), ["1", "any"], "what cannot be read leaves the table")
        XCTAssertEqual(panel.note(.value)?.text.hasPrefix("Word 2: "), true)
        guard case .first(_, let rule, let step, _)? = { () -> ScanOrder? in _ = panel.handle(.value("4:1 4:")); return panel.handle(.search) }() else { return XCTFail("no search") }
        XCTAssertEqual([rule == (try ScanRule(.exact, searchLine: "4:1 4:*")), step == 1], [true, true])
        XCTAssertEqual(MemorySearch(rule, step: step, area: ScanArea(), fields: panel.fields, locale: Self.us).first, "4:1 4:")
    }

    func testTheTableHasTheDecimalMarkOfThePerson() {
        var panel = opened(.shape(.together), .value("F:1.5"), locale: Locale(identifier: "de_DE"))
        XCTAssertEqual(rows(panel), ["1,5"])
        XCTAssertNil(panel.handle(.row(.text(id(panel, 0), "2,5 to 3,5"))))
        XCTAssertEqual(panel.fields.table.line, "FR:2.5-3.5")
    }

    func testAnEmptyLineOfTheTableIsNotSent() {
        var panel = opened(.shape(.together), .row(.add), .row(.add))
        XCTAssertEqual(panel.look(.search).reason, "Type a value.")
        XCTAssertNil(panel.note(.value), "nothing is said before Return")
        XCTAssertNil(panel.handle(.row(.text(id(panel, 0), "5"))))
        XCTAssertNil(panel.handle(.row(.text(id(panel, 2), "=1"))))
        XCTAssertEqual(panel.fields.table.line, "4:5 4:=1")
        XCTAssertTrue(panel.look(.search).isOn)
        XCTAssertNil(panel.handle(.row(.text(id(panel, 2), "=2"))))
        XCTAssertNotNil(panel.note(row: id(panel, 2)), "that line is empty")
    }

    func testAMistakeStandsAtItsPlace() {
        var panel = opened(.shape(.together), .row(.add))
        XCTAssertNil(panel.handle(.row(.text(id(panel, 0), "5"))))
        XCTAssertNil(panel.handle(.row(.text(id(panel, 1), "12x"))))
        XCTAssertEqual(panel.note(row: id(panel, 1))?.text, "This is not a number.")
        XCTAssertTrue(panel.note(row: id(panel, 0)) == nil && panel.note(.value) == nil && panel.note(.stretch) == nil)
        XCTAssertEqual(panel.look(.search).reason, "Value 2: This is not a number.")
        XCTAssertNil(panel.handle(.row(.text(id(panel, 1), "6"))))
        for (text, words) in [("1025", "Type at most 1,024 bytes."), ("7", "The values need at least 8 bytes."), ("x", "Type at most 1,024 bytes.")] {
            XCTAssertNil(panel.handle(.stretch(text)))
            XCTAssertEqual(panel.note(.stretch)?.text, words)
            XCTAssertFalse(panel.look(.search).isOn, text)
        }
        XCTAssertNil(panel.handle(.stretch("1024")))
        XCTAssertTrue(panel.look(.search).isOn)
        for event in [ScanEvent.stretch(""), .order(.any)] { XCTAssertNil(panel.handle(event)) }
        XCTAssertEqual(panel.note(.stretch)?.text, "Type how many bytes all the values stand in.")
        for event in [ScanEvent.order(.given), .spacing("0")] { XCTAssertNil(panel.handle(event)) }
        XCTAssertEqual(panel.note(.spacing)?.text, "Type a step from 1 to 4,096.")
    }

    func testTheTableTakesSixteenValuesAndKeepsOneLine() {
        var panel = opened(.shape(.together))
        for _ in 0..<20 { XCTAssertNil(panel.handle(.row(.add))) }
        XCTAssertEqual(panel.fields.table.rows.count, ScanTogether.mostValues)
        for _ in 0..<20 { XCTAssertNil(panel.handle(.row(.remove(id(panel, 0))))) }
        XCTAssertEqual(rows(panel), [""])
    }

    // MARK: from one kind to another

    func testAnotherKindKeepsWhatWasTyped() {
        var panel = opened(.value("100"), .shape(.allNumbers))
        XCTAssertEqual(panel.fields.value, "100")
        XCTAssertNil(panel.handle(.shape(.together)))
        XCTAssertEqual(rows(panel), ["100"], "it is the first line")
        XCTAssertEqual(panel.fields.table.line, "4:100")
        XCTAssertNil(panel.handle(.value("4:5 4:6")))
        for shape in [ValueShape.bits, .float, .whole4] { XCTAssertNil(panel.handle(.shape(shape))); XCTAssertEqual(panel.fields.value, "100", "\(shape)") }
        XCTAssertNil(panel.handle(.shape(.together)))
        XCTAssertEqual(rows(panel), ["5", "6"])
        panel = opened(.value("255"), .hex(true), .shape(.allNumbers))
        XCTAssertEqual([panel.fields.value, "\(panel.fields.isHex)"], ["255", "false"])
        panel = opened(.shape(.text), .value("a b"), .shape(.together))
        XCTAssertEqual(panel.fields.table.line, "SX:'a b'")
    }

    // MARK: what a result is

    func testTheLikeliestTypeAndTheWordsForAll() throws {
        func types(_ all: [ValueType]) throws -> ScanTypes { try XCTUnwrap(ScanTypes(bits: all.reduce(0) { $0 | ScanTypes.bit($1) })) }
        for (all, one, words) in [([ValueType.int8, .uint8, .int16, .uint16, .int32, .uint32], ValueType.int32, "4, 2, 1 bytes"), ([.uint8], .uint8, "1 byte"),
                                  ([.int8, .uint8, .float], .float, "Float, 1 byte"), ([.uint32, .double], .double, "Double, 4 bytes")] {
            XCTAssertEqual(try types(all).likeliest, one)
            XCTAssertEqual(ScanWords.fits(try types(all)), words)
        }
        XCTAssertEqual(Set(ScanTypes.likely), Set(ValueType.allCases))
    }

    func testTheTypesOfSeveralValues() throws {
        let sought = try XCTUnwrap(ScanSought(try ScanRule(.exact, searchLine: "4:100 W:4 4:4000000000 F:1.5 SX:'ab' B:'48 ??' 4:=3")))
        XCTAssertEqual(sought.count, 6, "without the gap")
        let two = try XCTUnwrap(KeptLength(2))
        XCTAssertEqual((0..<6).map { sought.kind($0, size: $0 == 3 || $0 == 4 ? 2 : 4) },
                       [.number(.int32), .number(.uint32), .number(.float), .text(.utf8, two, isEnded: false), .bytes(two), .number(.uint32)])
        XCTAssertNil(ScanSought(try ScanRule(.changed, searchLine: "")))
        XCTAssertNil(ScanSought(try ScanRule(.exact, type: .int32, text: "1")))
    }

    func testEachWordOfTheNewKindsIsASentence() {
        let reasons: [TogetherFault.Reason] = [.empty, .tooLong(limit: 5), .tooManyValues(limit: 5), .unknownWord, .twice, .unfinished, .notRange, .number(.empty), .number(.notANumber),
                                               .newLine, .nothingBefore, .severalAgain, .badGap(limit: 5), .gapInAnyOrder, .needsStretch, .stretchTooShort(needs: 5), .stretchTooLong(limit: 5),
                                               .badStep(limit: 5), .onlyAnything]
        let texts = reasons.map { ScanWords.together(TogetherFault($0), place: nil, locale: Self.us) } + [BitsFault.badCount, .tooWide(count: 5), .number(.tooLarge)].map { ScanWords.bits($0, locale: Self.us) }
            + [ScanWords.amount(nil, locale: Self.us), ScanWords.amount(0, locale: Self.us), ScanWords.amount(1 << 30, locale: Self.us), ScanWords.amount(1 << 20, of: 1 << 30, locale: Self.us), ScanWords.changedOnly, ScanWords.fewBits(1), ScanWords.fewBits(2)]
        XCTAssertEqual(Set(texts).count, texts.count)
        XCTAssertTrue(texts.allSatisfy { $0.hasSuffix(".") && !$0.lowercased().contains("scan") })
        XCTAssertEqual(Set(ScanTableKind.allCases.map(ScanWords.name)).count, ScanTableKind.allCases.count)
    }
}
