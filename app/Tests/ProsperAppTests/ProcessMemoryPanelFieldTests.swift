import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3157: the number fields of the search panel, and its words in three regions.
final class ProcessMemoryPanelFieldTests: XCTestCase {
    private static let us = Locale(identifier: "en_US"), de = Locale(identifier: "de_DE"), bg = Locale(identifier: "bg_BG")

    private func opened(_ events: ScanEvent..., locale: Locale = ProcessMemoryPanelFieldTests.us) -> ScanPanel {
        var panel = ScanPanel(locale: locale)
        for event in [.program(.opened)] + events { XCTAssertNil(panel.handle(event)) }
        return panel
    }

    /// Narrow and hard spaces as plain ones.
    private func plain(_ text: String?) -> String? {
        text.map { String($0.map { $0.isWhitespace ? " " : $0 }) }
    }

    // MARK: Fields

    func testAnEmptyFieldSaysNothingUntilEnter() {
        var panel = opened()
        XCTAssertNil(panel.note(.value))
        XCTAssertEqual(panel.look(.search).reason, "Type a number.")
        XCTAssertNil(panel.handle(.enter))
        XCTAssertEqual(panel.note(.value), ScanNote(text: "Type a number.", offer: nil))
        XCTAssertNil(panel.handle(.value("x")))
        XCTAssertEqual(panel.note(.value)?.text, "This is not a number.")
        XCTAssertEqual(panel.look(.search).reason, "This is not a number.")
        XCTAssertNil(panel.handle(.value("")))
        XCTAssertNil(panel.note(.value))
    }

    func testOffersChangeTheKindAndNothingElse() {
        let rows: [(ValueShape, Bool, String, ValueType?)] = [
            (.whole4, true, "12.7", .float), (.whole8, false, "1e300", .double),
            (.whole1, true, "300", .int16), (.whole1, false, "300", .uint16), (.whole1, true, "200", .uint8),
            (.whole1, false, "-1", .int8), (.whole2, false, "-40000", .int32), (.whole4, true, "5000000000", .int64),
            (.whole8, true, "18446744073709551615", .uint64), (.float, true, "1e39", .double), (.float, true, "1e-50", .double),
            (.whole8, false, "99999999999999999999", nil), (.double, true, "1e999", nil), (.whole4, true, "abc", nil), (.whole4, true, "5+", nil),
        ]
        for (shape, sign, text, wanted) in rows {
            var panel = opened(.sign(sign), .shape(shape), .value(text))
            let note = panel.note(.value)
            XCTAssertNotNil(note, text)
            XCTAssertEqual(note?.offer, wanted.map { "Use \(ScanWords.name($0))" }, text)
            var fields = panel.fields
            XCTAssertNil(panel.handle(.takeOffer(.first)))
            XCTAssertEqual(panel.fields.type, wanted ?? shape.type(withSign: sign), text)
            if wanted != nil { XCTAssertNil(panel.note(.value), text) }
            (fields.shape, fields.withSign) = (panel.fields.shape, panel.fields.withSign)
            XCTAssertEqual(panel.fields, fields, text)
        }
        var pair = opened(.sign(false), .shape(.whole1), .rule(.between), .value("-1"), .secondValue("200"))
        XCTAssertNil(pair.handle(.takeOffer(.first)))
        XCTAssertEqual(pair.fields.type, .int16, "one that takes both")
        XCTAssertTrue(pair.look(.search).isOn)
    }

    func testNoOfferWhileTheKindIsFixed() {
        var panel = opened(.value("5"))
        guard case .first(let number, _, _, _)? = panel.handle(.search) else { return XCTFail("no search") }
        XCTAssertNil(panel.handle(.finished(number, .done(found: 3))))
        XCTAssertNil(panel.handle(.value("12.7")))
        XCTAssertEqual(panel.note(.value), ScanNote(text: "This kind holds whole numbers only.", offer: nil))
        XCTAssertNil(panel.handle(.takeOffer(.first)))
        XCTAssertEqual(panel.fields.type, .int32)
    }

    func testHexThereAndBackAtTheLimitsOfEachKind() {
        for type in ValueType.allCases {
            guard let limits = type.wholeLimits else { continue }
            for number in [limits.lowerBound, limits.upperBound] {
                var panel = opened(.sign(type.hasSign), .shape(type.shape), .value("\(number)"), .hex(true))
                XCTAssertEqual(panel.fields.value, (number < 0 ? "-" : "") + String(number.magnitude, radix: 16, uppercase: true))
                XCTAssertEqual(try? panel.fields.scanRule(isFirst: true, locale: Self.us).first?.number, .whole(number), "\(type)")
                XCTAssertNil(panel.handle(.hex(false)))
                XCTAssertEqual(panel.fields.value, "\(number)", "\(type)")
            }
        }
        var panel = opened(.shape(.whole1), .value("300"), .hex(true))
        XCTAssertEqual(panel.fields.value, "12C", "too large for the kind, and still the same number")
        XCTAssertNil(panel.handle(.value("xyz")))
        XCTAssertEqual(panel.note(.value)?.text, "This is not a hex number: use 0 to 9 and A to F.")
        XCTAssertNil(panel.handle(.hex(false)))
        XCTAssertEqual(panel.fields.value, "xyz", "never emptied")
        for (typed, read) in [("FF", "0xFF"), ("-ff + 10", "-0xff + 0x10"), ("0x1F", "0x1F"), ("", ""), ("- ", "- "), ("1 2", "0x1 2")] {
            XCTAssertEqual(ScanFields.hexed(typed), read)
        }
    }

    func testAnotherKindKeepsTheText() {
        var panel = opened(.value("12"), .shape(.float))
        XCTAssertEqual(panel.fields.value, "12")
        XCTAssertNil(panel.handle(.value("12.5")))
        XCTAssertNil(panel.handle(.shape(.whole2)))
        XCTAssertEqual(panel.fields.value, "12.5")
        XCTAssertEqual(panel.note(.value)?.text, "This kind holds whole numbers only.")
        panel = opened(.value("255"), .hex(true), .shape(.double))
        XCTAssertEqual(panel.fields.value, "255", "a decimal has no hex: the same number, not the same letters")
        XCTAssertFalse(panel.fields.isHex)
        panel = opened(.sign(false), .shape(.float), .shape(.whole1))
        XCTAssertEqual(panel.fields.type, .uint8, "the sign comes back")
    }

    func testAddresses() {
        for text in ["1000", "0x1000", "0X10_00", " 10 00 "] {
            XCTAssertEqual(try? opened(.start(text)).fields.range(), ScanRange(start: 0x1000, end: .max), text)
        }
        let rows: [(String, String, String?, String?)] = [
            ("", "", nil, nil), ("20", "10", nil, "The end must come after the start."), ("10", "10", nil, "The end must come after the start."),
            ("10", "13", nil, "There is no room for a value between start and end."), ("11", "14", nil, "There is no room for a value between start and end."),
            ("FFFFFFFFFFFFFFFE", "", nil, "There is no room for a value between start and end."),
            ("xyz", "10", "This is not an address: use 0 to 9 and A to F.", nil), ("0x", "", "This address is not finished.", nil),
            ("-5", "", "An address is never below zero.", nil), ("", "10000000000000000", nil, "This address is too long."), ("1.5", "", "This is not an address: use 0 to 9 and A to F.", nil),
        ]
        for (start, end, atStart, atEnd) in rows {
            let panel = opened(.value("5"), .start(start), .end(end))
            XCTAssertEqual(panel.note(.start)?.text, atStart, start)
            XCTAssertEqual(panel.note(.end)?.text, atEnd, "\(start) \(end)")
            XCTAssertEqual(panel.look(.search).reason, atStart ?? atEnd)
        }
        var panel = opened(.start("10"))
        XCTAssertFalse(panel.isAllMemory)
        XCTAssertNil(panel.handle(.allMemory))
        XCTAssertTrue(panel.isAllMemory && panel.fields.start.isEmpty)
    }

    // MARK: Words

    func testEachReasonHasASentenceOfItsOwn() {
        for type in ValueType.allCases {
            let texts = TypedValueRefusal.allCases.map { ScanWords.refusal($0, type: type, isHex: false, locale: Self.us) }
            XCTAssertEqual(Set(texts).count, TypedValueRefusal.allCases.count, "\(type)")
            XCTAssertTrue(texts.allSatisfy { $0.hasSuffix(".") })
        }
        let stops: [ScanStop] = [.cancelled, .targetGone, .noRegions, .results(limit: 5), .memory(limit: 5), .disk(limit: 5), .freeSpace(mustStay: 5)]
            + [OldValueFault.Step.folder, .create, .write, .read].map { .file(OldValueFault(step: $0, code: EIO)) }
            + [.file(OldValueFault(step: .write, code: ENOSPC))]
        let refusals: [ScanRefusal] = [.alreadyScanning, .badStep, .needsEarlierScan, .firstScanOnly, .otherType(.float), .otherSubject(.text), .otherSubject(.bytes), .badRule]
        let texts = [PatternRefusal.empty, .tooLong(limit: 5), .notHex("g", at: 1), .halfByte(at: 1), .onlyGaps].map { ScanWords.pattern($0, .bytes, locale: Self.us) }
            + TypedValueRefusal.allCases.filter { $0 != .notWhole }.map(ScanWords.percent) + stops.map { ScanWords.stop($0, locale: Self.us) } + refusals.map(ScanWords.refusal)
        XCTAssertEqual(Set(texts).count, texts.count)
        XCTAssertGreaterThan(texts.count, stops.count + refusals.count)
        let advice = RuleKind.allCases.flatMap { rule in [true, false].map { ScanWords.advice(rule, isFirst: $0, isDecimal: false) } }
        let names = RuleKind.allCases.map(ScanWords.name)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertEqual(Set(ValueType.allCases.map { ScanWords.name($0) }).count, ValueType.allCases.count)
        for text in texts + advice + names {
            XCTAssertFalse(text.isEmpty || text.lowercased().contains("scan"), "a person reads \"search\": \(text)")
        }
    }

    func testEachStopSaysWhatIsLeft() {
        for (stop, words) in [(ScanStop.cancelled, "Search cancelled."), (.noRegions, "The memory of this program could not be read."),
                              (.file(OldValueFault(step: .write, code: ENOSPC)), "The disk is full.")] {
            var panel = opened(.value("5"))
            guard case .first(let one, _, _, _)? = panel.handle(.search) else { return XCTFail("no search") }
            XCTAssertNil(panel.handle(.finished(one, .stopped(stop))))
            XCTAssertEqual(panel.status, words + " Nothing was kept.")
            guard case .first(let two, _, _, _)? = panel.handle(.search) else { return XCTFail("no search") }
            XCTAssertNil(panel.handle(.finished(two, .done(found: 214))))
            XCTAssertEqual(panel.status, "214 found")
            guard case .next(let three, _, _, _, _, _)? = panel.handle(.next) else { return XCTFail("no search") }
            XCTAssertNil(panel.handle(.finished(three, .stopped(stop))))
            XCTAssertEqual(panel.status, words + " Your 214 results are still here.")
        }
    }

    func testNumbersInThreeRegions() {
        let rows: [(Locale, String, String, String, String, String)] = [
            (Self.us, "12,480 found", "Searching, 40%", "1,234,567", "-128 to 127", "-9,223,372,036,854,775,808 to 9,223,372,036,854,775,807"),
            (Self.de, "12.480 found", "Searching, 40 %", "1.234.567", "-128 to 127", "-9.223.372.036.854.775.808 to 9.223.372.036.854.775.807"),
            (Self.bg, "12 480 found", "Searching, 40%", "1 234 567", "-128 to 127", "-9 223 372 036 854 775 808 to 9 223 372 036 854 775 807"),
        ]
        for (locale, found, share, limit, small, large) in rows {
            var panel = opened(.value("5"), locale: locale)
            guard case .first(let number, _, _, _)? = panel.handle(.search) else { return XCTFail("no search") }
            XCTAssertEqual(panel.status, "Searching")
            XCTAssertNil(panel.handle(.progress(number, ScanProgress(done: 0, all: 0))))
            XCTAssertEqual(panel.status, "Searching", "the regions are not known yet")
            XCTAssertNil(panel.handle(.progress(number, ScanProgress(done: 409, all: 1000))))
            XCTAssertEqual(plain(panel.status), share)
            XCTAssertNil(panel.handle(.finished(number, .done(found: 12_480))))
            XCTAssertEqual(plain(panel.status), found)
            XCTAssertEqual(plain(ScanWords.stop(.results(limit: 1_234_567), locale: locale)), "Stopped: more than \(limit) results. Look for something rarer.")
            for (type, words) in [(ValueType.int8, small), (.int64, large)] {
                XCTAssertEqual(plain(ScanWords.refusal(.tooLarge, type: type, isHex: false, locale: locale)), "This kind holds \(words).")
            }
        }
        XCTAssertEqual(opened(.shape(.double), .value("12,5"), locale: Self.de).note(.value), nil)
        XCTAssertEqual(plain(ScanWords.stop(.memory(limit: 512 << 20), locale: Self.us)), "Stopped: the results need more than 512 MB of memory. Look for something rarer.")
        XCTAssertEqual(plain(ScanWords.stop(.disk(limit: 20_000_000_000), locale: Self.us)), "Stopped: the results need more than 20 GB on the disk. Look in a smaller part of memory.")
        XCTAssertEqual(ScanWords.found(1, rule: .unknown, isFirst: true, shape: .whole4, locale: Self.us).hasPrefix("1 place noted."), true)
    }
}
