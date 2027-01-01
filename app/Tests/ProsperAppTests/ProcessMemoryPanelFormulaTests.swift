import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3496: "Formula" among the rules of the search panel: where it is, what is said while it is typed, and what is asked for.
final class ProcessMemoryPanelFormulaTests: XCTestCase {
    private static let us = Locale(identifier: "en_US")
    private static let typed: [ValueShape: String] = [.text: "a", .bytes: "05", .bits: "1010 1010 1", .together: "4:1"]

    private func opened(_ events: ScanEvent..., locale: Locale = us) -> ScanPanel {
        var panel = ScanPanel(locale: locale)
        for event in [.program(.opened)] + events { XCTAssertNil(panel.handle(event), "\(event)") }
        return panel
    }
    /// After a first search for 5.
    private func between(_ events: ScanEvent...) -> ScanPanel {
        var panel = opened(.value("5"))
        for event in [.search, .finished(1, .done(found: 9))] + events { _ = panel.handle(event) }
        return panel
    }

    func testOnlyOneTypeOfNumberOffersIt() {
        for shape in ValueShape.allCases {
            var panel = opened(.shape(shape), .value(Self.typed[shape] ?? "5"))
            XCTAssertEqual(panel.rules.contains(.formula), shape.isNumber, "\(shape)")
            XCTAssertNotNil(panel.handle(.search), "\(shape)")
            XCTAssertNil(panel.handle(.finished(1, .done(found: 9))))
            XCTAssertEqual(panel.rules.contains(.formula), shape.isNumber, "\(shape), next")
            XCTAssertNil(panel.handle(.rule(.formula)))
            XCTAssertEqual(panel.fields.rule == .formula, shape.isNumber, "\(shape)")
            for control in [ScanControl.not, .percent, .secondValue, .hex] where shape.isNumber { XCTAssertFalse(panel.look(control).isThere, "\(shape), \(control)") }
        }
        XCTAssertEqual(ScanWords.name(RuleKind.formula), "Formula")
    }

    func testItIsReadAsEachType() {
        for type in ValueType.allCases {
            for isFirst in [true, false] {
                for text in ScanWords.formulaExamples(isFirst: isFirst) {
                    XCTAssertNoThrow(try ScanRule(formula: text, for: .number(type), isFirst: isFirst), "\(type): \(text)")
                    XCTAssertTrue(ScanWords.formulaHelp(isFirst: isFirst).contains(text))
                }
            }
        }
        // Each word that the help names is one.
        let line = ScanWords.formulaHelp(isFirst: true).split(separator: "\n").first { $0.hasPrefix("Words: ") }
        let words = line.map { $0.dropFirst(7).components(separatedBy: ", ") } ?? []
        XCTAssertEqual(words.count, 14)
        for word in words {
            XCTAssertThrowsError(try ScanFormula(word, type: .int32), word) { XCTAssertNotEqual(($0 as? FormulaMistake)?.reason, .unknownWord, word) }
        }
        XCTAssertNil(opened().help)
        XCTAssertEqual(opened(.rule(.formula)).help, ScanWords.formulaHelp(isFirst: true))
        XCTAssertEqual(between(.rule(.formula)).help, ScanWords.formulaHelp(isFirst: false))
    }

    // MARK: while it is typed

    func testAMistakeIsSaidWithItsPlaceAndNothingCanBeSearched() {
        func words(_ reason: FormulaMistake.Reason) -> String { ScanWords.formula(reason, locale: Self.us) }
        let long = "value > 1" + String(repeating: " ", count: 1000)
        let rows: [(String, String)] = [
            ("valu > 5", "Character 1, \u{201C}valu\u{201D}: " + words(.unknownWord)),
            ("value > 5 5", "Before character 11: " + words(.signMissing)),
            ("value > ", "At the end: " + words(.valueMissing)),
            (" value + 1 ", words(.notAQuestion)),
            ("value > 1,5", "Character 10, \u{201C},\u{201D}: " + words(.strayComma)),
            ("value >\r\n?", "Character 9, \u{201C}?\u{201D}: " + words(.unknownSign)),
            ("value > 1\u{200B}", "Character 10: " + words(.hiddenSign)),
            ("(value > 5", "Character 1, \u{201C}(\u{201D}: " + words(.openBracket)),
            (long, words(.tooLong(limit: ScanFormula.lengthLimit))),
        ]
        for (text, wanted) in rows {
            var panel = opened(.rule(.formula), .value(text))
            XCTAssertEqual(panel.note(.value), ScanNote(text: wanted, offer: nil), text.debugDescription)
            XCTAssertFalse(panel.look(.search).isOn, text.debugDescription)
            XCTAssertEqual(panel.look(.search).reason, wanted, text.debugDescription)
            XCTAssertNil(panel.handle(.search), text.debugDescription)
            XCTAssertNil(panel.handle(.enter), text.debugDescription)
            XCTAssertEqual(panel.phase, .before)
        }
        // An empty one says nothing until Enter.
        var panel = opened(.rule(.formula))
        XCTAssertNil(panel.note(.value))
        XCTAssertEqual(panel.look(.search).reason, words(.empty))
        XCTAssertNil(panel.handle(.enter))
        XCTAssertEqual(panel.note(.value)?.text, words(.empty))
        XCTAssertNil(panel.handle(.value("value > 5")))
        XCTAssertNil(panel.note(.value))
        XCTAssertTrue(panel.look(.search).isOn)
        XCTAssertEqual([panel.look(.value).title, panel.look(.value).voice], ["Formula", "Formula to search by"])
        XCTAssertEqual(panel.focus, .value)
        guard case .first(_, let rule, let step, _)? = panel.handle(.search) else { return XCTFail("no search") }
        XCTAssertEqual(rule, try ScanRule(formula: "value > 5", for: .number(.int32)))
        XCTAssertEqual(step, 4)
    }

    func testBeforeNeedsASearchBefore() {
        let words = "Character 9, \u{201C}before\u{201D}: " + ScanWords.formula(.nothingBefore, locale: Self.us)
        var panel = opened(.rule(.formula), .value("value > before"))
        XCTAssertEqual(panel.note(.value)?.text, words)
        XCTAssertNil(panel.handle(.search))
        for event in [.rule(.unknown), .search, .finished(1, .done(found: 9)), .rule(.formula)] as [ScanEvent] { _ = panel.handle(event) }
        XCTAssertNil(panel.note(.value))
        guard case .next(_, let rule, _, _, _, _)? = panel.handle(.next) else { return XCTFail("no search") }
        XCTAssertTrue(rule.needsOldBytes)
        XCTAssertNil(panel.handle(.finished(2, .done(found: 0))))
        XCTAssertEqual(panel.status, "Nothing found. Undo, then try a wider formula.")
        XCTAssertNil(panel.handle(.search))
        XCTAssertEqual(panel.phase, .before, "a new search")
        XCTAssertEqual(panel.note(.value)?.text, words)
        XCTAssertFalse(panel.look(.search).isOn)
    }

    func testWhatWasTypedStaysOverAnotherRule() {
        var panel = opened(.value("5"), .rule(.formula))
        XCTAssertEqual([panel.fields.typed, panel.fields.value], ["", "5"])
        _ = panel.handle(.value("value > 0xFF"))
        for event in [ScanEvent.rule(.more), .shape(.text), .shape(.bits), .shape(.together), .shape(.whole2), .hex(true)] {
            _ = panel.handle(event)
            XCTAssertNotEqual(panel.fields.typed, "value > 0xFF", "\(event)")
        }
        XCTAssertEqual(panel.fields.value, "5")
        _ = panel.handle(.rule(.formula))
        XCTAssertEqual(panel.fields.typed, "value > 0xFF")
        XCTAssertTrue(panel.look(.search).isOn, "the tick for hex is about the values")
        _ = panel.handle(.rule(.exact))
        XCTAssertEqual(panel.fields.typed, "5")
        // New Search and its Undo.
        panel = between(.rule(.formula), .value("value > before"), .search, .value("value > 1"), .undo)
        XCTAssertEqual(panel.fields.typed, "value > before")
    }

    // MARK: as with the other rules

    func testAnEarlierSearchAndRepeating() {
        var panel = between(.next, .finished(2, .done(found: 8)), .rule(.formula), .value("value > 1"))
        XCTAssertEqual(panel.look(.base).reason, "A formula without the word before looks only at the values of now.")
        _ = panel.handle(.value("value > BEFORE + "))
        XCTAssertTrue(panel.look(.base).isOn, "while it is typed")
        for event in [ScanEvent.value("value > BEFORE"), .base(.first), .repeats(true)] { _ = panel.handle(event) }
        guard case .next(3, let rule, _, _, let base, let repeats)? = panel.handle(.next) else { return XCTFail("no search") }
        XCTAssertEqual([base, repeats ? 1 : 0], [1, 1])
        XCTAssertNotNil(rule.formula)
        for event in [ScanEvent.repeated(3, found: 7), .repeated(3, found: 6), .finished(3, .done(found: 6)), .next, .finished(4, .done(found: 6))] { _ = panel.handle(event) }
        XCTAssertEqual(panel.title(.number(3)), "3: Formula")
        _ = panel.handle(.undo)
        XCTAssertEqual(panel.found, 6)
        // Without the word it compares with nothing, whatever was chosen.
        _ = panel.handle(.value("value > 1"))
        guard case .next(_, _, _, _, 0, _)? = panel.handle(.next) else { return XCTFail("no search") }
    }

    func testNothingThatIsLoggedSaysIt() {
        let panel = opened(.rule(.formula), .value("value > 4711"))
        for text in ["\(panel)", "\(panel.fields)", "\(ScanEvent.value("value > 4711"))"] { XCTAssertFalse(text.contains("4711"), text) }
        XCTAssertTrue("\(panel.fields)".contains("formula, 12 characters"), "\(panel.fields)")
    }
}
