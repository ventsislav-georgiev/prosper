import Darwin
import Foundation
@testable import ProcessMemoryCore
import ProcessMemoryToolAppSide
@testable import ProcessMemoryToolCore
import ProsperAppStageCore
import XCTest

/// #3390: every search of the core over the memory tool's wire: a text, bytes, percent, not, and the form of a hit.
final class ProcessMemoryToolWireTests: XCTestCase {
    private static let locale = "en_US"

    private func utf16(_ text: String) -> [UInt8] {
        text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }

    /// nil: more bytes are awaited.
    private func decoded(_ bytes: [UInt8], _ longest: Int = LabWire.longestReply) -> Result<LabMessage?, StageDecoder.Problem> {
        var decoder = LabDecoder(longest: longest)
        decoder.push(bytes)
        do throws(StageDecoder.Problem) { return .success(try decoder.next()) } catch { return .failure(error) }
    }

    // MARK: there and back

    func testEachPartOfARuleComesBackByteForByte() throws {
        // Letters that Swift holds for equal and memory does not, a mark some readers drop, a zero.
        let texts = ["", "Zoë 漢😀", "e\u{301}", "\u{E9}", "\u{FEFF}a", "a\0b", " \n"]
        var rules: [LabRule] = []
        for subject in LabSubject.allCases {
            for marks in 0..<8 {
                rules.append(LabRule(.exact, .uint8, subject: subject, first: "1", ignoresCase: marks & 1 != 0, isNot: marks & 2 != 0, isPercent: marks & 4 != 0,
                                     locale: Self.locale))
            }
            for way in DecimalRounding.allCases { rules.append(LabRule(.exact, .float, subject: subject, first: "1", rounding: way, locale: "")) }
            for kind in RuleKind.allCases { rules.append(LabRule(kind, .double, subject: subject, first: "1", second: "2", locale: "")) }
            for type in ValueType.allCases { rules.append(LabRule(.same, type, subject: subject, locale: "")) }
            for text in texts { rules.append(LabRule(.exact, .uint8, subject: subject, first: text, second: text, locale: text)) }
        }
        for rule in rules {
            for call in [LabCall.scanNext(rule), .scanStart(rule, step: 1, RegionFilter())] {
                guard case .success(.call(7, let back)?) = decoded(LabWire.frame(.call(7, call)), LabWire.longestCall) else { return XCTFail(call.told) }
                XCTAssertEqual(back, call)
                switch back {
                case .scanNext(let got, _, _, _), .scanStart(let got, _, _, _, _, _, _):
                    for (now, was) in [(got.first, rule.first), (got.second, rule.second), (got.locale, rule.locale)] { XCTAssertEqual(Array(now.utf8), Array(was.utf8)) }
                default: XCTFail("\(back)")
                }
            }
        }
    }

    func testWhereToLookComesBackAsItWasAndNothingUnknownIsTaken() throws {
        let rule = LabRule(.exact, .double, first: "1", rounding: .cut, locale: Self.locale)
        func isTaken(_ frame: [UInt8]) -> LabCall? {
            guard case .success(.call(_, let call)?) = decoded(frame, LabWire.longestCall) else { return nil }
            return call
        }
        for text in ["8", "08", "10", "4A0", "0000", "FFFF"] {
            let call = LabCall.scanStart(rule, step: 0, .all, range: ScanRange(start: 1, end: .max - 1), ending: try ScanEnding(text))
            XCTAssertTrue(call.fits && call.makesSense)
            XCTAssertEqual(isTaken(LabWire.frame(.call(1, call))), call, text)
        }
        let whole = LabCall.scanStart(rule, step: 0, .usual, range: .all, ending: ScanEnding(0x10, digits: 2)), frame = LabWire.frame(.call(1, whole))
        XCTAssertEqual(isTaken(frame), whole)
        // Where they lie: 4 for the length, version, message, 4 for the number, call; then set (4), small, pages, step, range, ending, rule.
        let pages = 16, digits = pages + 2 + 4 + 16, rounding = digits + 3 + 2
        func taken(_ at: Int) -> [UInt8] {
            (UInt8.min...UInt8.max).filter {
                var changed = frame
                changed[at] = $0
                guard let call = isTaken(changed) else { return false }
                XCTAssertEqual(LabWire.frame(.call(1, call)), changed, "\(at) as \($0)")
                return true
            }
        }
        XCTAssertEqual(taken(pages).count, 27 * 4, "each state of each kind, and two marks")
        XCTAssertEqual(taken(pages + 1), [0, 1], "#3570: only changed pages, or all")
        XCTAssertEqual(taken(digits), [2, 3, 4], "0010 has two digits at least")
        XCTAssertEqual(taken(rounding), [1, 2, 3])
    }

    func testARowSaysTheFormAndItsSizeIsWhatItTakes() {
        let bytes = [UInt8](repeating: 7, count: LabWire.longestHit), none = LabWire.frame(.reply(1, .results([]))).count
        for form in [nil, .utf8, .utf16] as [TextForm?] {
            for (old, now) in [([1], nil), ([], []), ([1, 2], [3, 4]), (bytes, bytes), (bytes, nil)] as [([UInt8], [UInt8]?)] {
                let row = LabRow(address: .max, old: old, now: now, form: form), frame = LabWire.frame(.reply(1, .results([row, row])))
                XCTAssertEqual(decoded(frame), .success(.reply(1, .results([row, row]))))
                XCTAssertEqual(frame.count, none + 2 * LabWire.size(row))
            }
        }
        for (old, now) in [(bytes + [7], bytes), (bytes, bytes + [7])] {
            XCTAssertEqual(decoded(LabWire.frame(.reply(1, .results([LabRow(address: 1, old: old, now: now, form: .utf8)])))), .failure(.payload))
        }
    }

    /// Each byte of each new frame as each other value: refused, still awaited, or a message that says just these bytes.
    func testAnyByteChangedOrCutOffIsRefusedOrAnotherValue() {
        let messages: [LabMessage] = [
            .call(1, .scanStart(LabRule(.exact, searchText: "Zoë", ignoresCase: true), step: 1, RegionFilter())),
            .call(2, .scanNext(LabRule(.exact, searchBytes: "4? 05", isNot: true))),
            .call(6, .scanStart(LabRule(.upBy, .float, first: "1.5", rounding: .near, locale: "bg"), step: 0, .all, range: ScanRange(start: 5, end: 1 << 40), ending: ScanEnding(0x4A0, digits: 3))),
            .call(3, .scanNext(LabRule(.between, .int8, first: "1", second: "2", isNot: true, isPercent: true, locale: "bg"))),
            .reply(4, .results([LabRow(address: 1, old: [1, 2], now: nil, form: .utf16), LabRow(address: 2, old: [3], now: [4], form: .utf8), LabRow(address: 3, old: [], now: [])])),
            .call(34, .handMap(0x0102030405060708)), .reply(35, .refused(.cannotHand)),
            .call(36, .pathsStart(MemoryPathsWish(target: 7), starts: [1, 2])), .reply(37, .startTaken(isOtherBuild: true)), .news(.pathsStopped(.otherMask, limit: 2)),
            .call(41, .pathsGoOn(starts: [1, 2])), .news(.pathsFound(MemoryPathsFound(count: 5, end: .size, restAt: 300))), .reply(42, .refused(.restGone)),
            // #3616
            .call(38, .checkPaths(0x0102030405060708)), .call(40, .letGoStarts(restToo: true)), .call(43, .letGoStarts(restToo: false)), .reply(39, .pathsTaken(count: 5, depth: 4)), .news(.pathsChecked(MemoryPathsChecked(before: 5, kept: 4, missing: 1))), .news(.checkStopped(.freeSpace, limit: 5)),
            .call(16, .pause), .call(17, .goOn), .reply(18, .paused(true)), .reply(19, .paused(false)), .reply(20, .refused(.neverPaused)),
            .call(21, .mapStart(MemoryMapWish(step: 4, mappedFiles: true))), .reply(22, .refused(.mapRuns)), .news(.mapStopped(.freeSpace, limit: 5)),
            .news(.mapProgress(MemoryMapProgress(done: 5, all: 9, pointers: 3))), .news(.mapMade(MemoryMapMade(pointers: 5, size: 1 << 40, hasGaps: true, hasLoaded: false))),
            .call(24, .scanNext(LabRule(.up, .int8, locale: "bg"), base: 0x01020304, repeats: true)), .call(25, .results(from: 1, count: 2, base: 3)), .reply(26, .refused(.baseGone)),
            // #3496
            .call(29, .scanStart(LabRule(.formula, .int32, first: "value > 5", locale: "bg"), step: 4, RegionFilter())), .news(.scanStopped(.baseGone, limit: 0)),
            .news(.repeated(LabHits(count: 1, notReadBytes: 2, dropped: 3))), .news(.forgot([1, 0x01020304])),
            .call(23, .pathsStart(MemoryPathsWish(target: 7, settings: SearchRig.settings { ($0.offsetsPerStep, $0.lastOffsets) = (nil, [-8]) }))), .call(24, .pathsStart(MemoryPathsWish(target: 7))),
            .call(25, .pathsAnswer(2, goOn: true)), .call(26, .paths(from: 3, count: 4, bytes: 5)), .reply(27, .heard),
            .reply(28, .paths(MemoryPathsPage(count: 9, libraries: [MemoryPathsLibrary(name: "Zoë", isProgram: true)], rows: [
                MemoryPath(library: 0, distance: 5, offsets: [-8, 16], now: .at(6, [1, 2])), MemoryPath(library: 0, distance: 5, offsets: [1], now: .at(6, nil)), MemoryPath(library: 0, distance: 5, offsets: [1, 2], now: .broken(step: 1))]))),
            .news(.pathsProgress(MemoryPathsProgress(addresses: 5, paths: 3, share: 500))), .news(.pathsAsk(MemoryPathsAsk(number: 1, why: .size, limit: 5, paths: 3))),
            .news(.pathsFound(MemoryPathsFound(count: 5, end: .cancelled))), .news(.pathsStopped(.freeSpace, limit: 5)),
            // #3514
            .call(30, .textsStart(MemoryTextsWish(number: 0x01020304, filter: MemoryTextsWish.pages(readOnlyToo: true), least: 9, typed: "Zoë"))), .call(31, .textsStop(keeps: true)), .call(32, .texts(number: 3, from: 4, count: 5)),
            .reply(33, .texts(MemoryTextsPage(number: 3, count: 9, rows: [MemoryText(address: 5, length: 2000, form: .utf8, now: .text([65, 66])), MemoryText(address: 6, length: 4, form: .utf16, now: .text([65, 0])),
                                                                          MemoryText(address: 7, length: 8, form: .utf8, now: .noText), MemoryText(address: 7, length: 8, form: .utf16, now: .unreadable)]))),
            .news(.textsProgress(MemoryTextsProgress(number: 1, done: 5, all: 9, texts: 3))), .news(.textsFound(MemoryTextsFound(number: 1, count: 5, end: .cancelled, notRead: 7))), .news(.textsStopped(number: 1, .unreadable)),
            .reply(5, .refused(.otherSubject)), .call(8, .forget()), .reply(9, .forgotten),
            .call(10, .modulesStamp), .call(11, .modules(from: 3)), .reply(12, .modulesStamp(5)), .reply(13, .changing),
            .reply(14, .modules(ProgramModulePage(stamp: 5, count: 2, cache: ProgramSharedCache(id: UUID(), slide: 1), files: [ProgramModuleFound(path: "/Zoë", header: 9, isMain: true), ProgramModuleFound(path: "", header: 1)]))),
            .reply(15, .modules(ProgramModulePage(stamp: 5, count: 0, cache: nil, files: []))),
        ]
        for message in messages {
            let bytes = LabWire.frame(message), body = Array(bytes.dropFirst(4))
            var wrong: [String] = [], refused = 0, others = 0
            for at in bytes.indices {
                for value in UInt8.min...UInt8.max where value != bytes[at] {
                    var changed = bytes
                    changed[at] = value
                    switch decoded(changed) {
                    case .failure: refused += 1
                    case .success(nil): if at >= 4 { wrong.append("\(at) as \(value): awaits more") }
                    case .success(let other?):
                        others += 1
                        if LabWire.frame(other) != changed { wrong.append("\(at) as \(value): \(other)") }
                    }
                }
                if decoded(Array(bytes.prefix(at))) != .success(nil) { wrong.append("\(at) bytes of the frame") }
            }
            for count in body.indices {
                if case .success = decoded(StageFrame.wrap(Array(body.prefix(count)))) { wrong.append("a body of \(count) bytes") }
            }
            XCTAssertEqual(wrong.prefix(5), [], "\(wrong.count) of \(message)")
            XCTAssertTrue(refused > 0 && others > 0, "\(message)")
        }
    }

    func testARowSaysTypesBitAndPlaces() {
        let parts = [ScanPart(distance: 0, count: 4), ScanPart(distance: 1016, count: 8)]
        let details = [ScanDetail.bit(0), .bit(7), .parts([]), .parts(parts)] + (0..<10).compactMap { ScanTypes(bits: 1 << $0).map(ScanDetail.types) }
        let none = LabWire.frame(.reply(1, .results([]))).count
        for detail in details {
            let row = LabRow(address: 5, old: [1, 2], now: [3, 4], detail: detail), frame = LabWire.frame(.reply(1, .results([row, row])))
            XCTAssertEqual(decoded(frame), .success(.reply(1, .results([row, row]))))
            XCTAssertEqual(frame.count, none + 2 * LabWire.size(row))
        }
        for wrong in [ScanDetail.bit(8), .parts([ScanPart(distance: 1017, count: 8)]), .parts([ScanPart](repeating: parts[0], count: 17))] {
            XCTAssertEqual(decoded(LabWire.frame(.reply(1, .results([LabRow(address: 5, old: [1], now: nil, detail: wrong)])))), .failure(.payload))
        }
    }

    // MARK: limits

    func testTheLongestTypedTexts() throws {
        XCTAssertEqual(LabWire.longestPattern, ScanPattern.longestText * 4)
        XCTAssertEqual(LabWire.longestHit, ScanPattern.mostBytes)
        XCTAssertEqual(LabWire.longestHit, ScanTogether.mostStretch)
        XCTAssertEqual(LabWire.longestPattern, ScanTogether.longestLine)
        let text = String(repeating: "😀", count: ScanPattern.longestText), hex = Array(repeating: "4F", count: ScanPattern.longestBytes).joined(separator: " ")
        for rule in [LabRule(.exact, searchText: text), LabRule(.exact, searchBytes: hex)] {
            XCTAssertTrue(LabCall.scanNext(rule).fits)
            XCTAssertEqual(decoded(LabWire.frame(.call(1, .scanNext(rule))), LabWire.longestCall), .success(.call(1, .scanNext(rule))))
        }
        XCTAssertNoThrow(try ScanRule(.exact, searchText: text))
        XCTAssertNoThrow(try ScanRule(.exact, searchBytes: hex))
        func digits(_ count: Int) -> String { String(repeating: "1", count: count) }
        func rule(_ subject: LabSubject, _ first: Int, _ second: Int = 0, _ locale: Int = 0) -> LabRule {
            LabRule(.exact, .uint8, subject: subject, first: digits(first), second: digits(second), locale: digits(locale))
        }
        let rows: [(LabRule, Bool)] = [
            (rule(.number, 64, 64, 64), true), (rule(.number, 65), false), (rule(.number, 1, 65), false), (rule(.number, 1, 1, 65), false),
            (rule(.text, 1024, 64, 64), true), (rule(.text, 1025), false), (rule(.text, 1, 65), false), (rule(.text, 1, 0, 65), false),
            (rule(.bytes, 1024), true), (rule(.bytes, 1025), false),
            (rule(.allNumbers, 64, 64, 64), true), (rule(.allNumbers, 65), false), (rule(.bits, 1024), true), (rule(.bits, 1025), false),
            (rule(.together, 1024), true), (rule(.together, 1025), false),
            // #3496: a character has four bytes at most.
            (LabRule(.formula, .int32, first: digits(4 * ScanFormula.lengthLimit), locale: ""), true), (LabRule(.formula, .int32, first: digits(4 * ScanFormula.lengthLimit + 1), locale: ""), false),
            (LabRule(.formula, .int32, first: "1", second: digits(65), locale: ""), false), (LabRule(.formula, .int32, first: "1", locale: digits(65)), false),
        ]
        for (rule, fits) in rows {
            let what = "\(rule.subject) \(rule.first.count) \(rule.second.count) \(rule.locale.count)"
            for call in [LabCall.scanNext(rule), .scanStart(rule, step: 0, RegionFilter())] {
                XCTAssertEqual(call.fits, fits, what)
                XCTAssertEqual(decoded(LabWire.frame(.call(1, call)), LabWire.longestCall), fits ? .success(.call(1, call)) : .failure(.payload), what)
            }
        }
    }

    // MARK: contradictions

    /// Every rule the wire can say, also those no window makes.
    private var allRules: [LabRule] {
        var all: [LabRule] = []
        for subject in LabSubject.allCases {
            for kind in RuleKind.allCases {
                for (type, way) in [(ValueType.uint8, DecimalRounding.rounded), (.uint8, .cut), (.int32, .rounded), (.double, .rounded), (.double, .near)] {
                    for marks in 0..<8 {
                        all.append(LabRule(kind, type, subject: subject, first: "11", second: "12", ignoresCase: marks & 1 != 0, isNot: marks & 2 != 0,
                                           isPercent: marks & 4 != 0, rounding: way, locale: Self.locale))
                    }
                }
            }
        }
        return all
    }

    /// The core is asked wherever it can be told the rule at all.
    func testTheWireRefusesWhatTheCoreRefuses() throws {
        var senses = 0
        for rule in allRules {
            let core: ScanRule?
            switch rule.subject {
            case .number:
                core = rule.ignoresCase ? nil : try ScanRule(rule.kind, type: rule.type, text: "11", secondText: "12", isNot: rule.isNot, isPercent: rule.isPercent, rounding: rule.rounding)
            case .text: core = rule.isPercent || rule.rounding != .rounded ? nil : try ScanRule(rule.kind, searchText: "11", ignoresCase: rule.ignoresCase, isNot: rule.isNot)
            case .bytes: core = rule.isPercent || rule.ignoresCase || rule.rounding != .rounded ? nil : try ScanRule(rule.kind, searchBytes: "11", isNot: rule.isNot)
            case .allNumbers:
                core = rule.ignoresCase ? nil : try ScanRule(rule.kind, allNumbers: "11", secondText: "12", isNot: rule.isNot, isPercent: rule.isPercent, rounding: rule.rounding)
            case .bits: core = rule.isPercent || rule.ignoresCase || rule.rounding != .rounded ? nil : try ScanRule(rule.kind, searchBits: "11", isNot: rule.isNot)
            case .together: core = rule.isPercent || rule.ignoresCase || rule.rounding != .rounded ? nil : try ScanRule(rule.kind, searchLine: "1:1 1:2", isNot: rule.isNot)
            }
            XCTAssertEqual(rule.makesSense, core?.makesSense == true && core?.type == rule.type, rule.told)
            XCTAssertEqual(LabCall.scanNext(rule).makesSense, rule.makesSense)
            XCTAssertEqual(LabCall.scanStart(rule, step: 0, RegionFilter()).makesSense, rule.makesSense)
            if rule.makesSense { senses += 1 }
        }
        XCTAssertGreaterThan(senses, 0)
        XCTAssertLessThan(senses, allRules.count)
    }

    private func formula(_ text: String) -> LabRule { LabRule(.formula, .int32, first: text, locale: Self.locale) }

    /// #3496: it goes with its text and its type, and with nothing else.
    func testAFormulaGoesAlone() {
        let text = "value > 5"
        for type in ValueType.allCases { XCTAssertTrue(LabRule(.formula, type, first: text, locale: Self.locale).makesSense, "\(type)") }
        let most = text + String(repeating: " ", count: ScanFormula.lengthLimit - text.count)
        XCTAssertTrue(formula(most).makesSense)
        XCTAssertNoThrow(try ScanRule(formula: most, for: .number(.int32)))
        // Four bytes each, and still as many characters as the reader takes.
        let wide = String(repeating: "\u{1F600}", count: ScanFormula.lengthLimit)
        XCTAssertTrue(formula(wide).makesSense && LabCall.scanNext(formula(wide)).fits)
        var wrong = [("too long", formula(most + " ")), ("empty", formula("")), ("a second", LabRule(.formula, .int32, first: text, second: "1", locale: Self.locale)),
                     ("not", LabRule(.formula, .int32, first: text, isNot: true, locale: Self.locale)), ("percent", LabRule(.formula, .int32, first: text, isPercent: true, locale: Self.locale)),
                     ("letters", LabRule(.formula, .int32, first: text, ignoresCase: true, locale: Self.locale))]
        for way in DecimalRounding.allCases where way != .rounded { wrong.append(("\(way)", LabRule(.formula, .double, first: text, rounding: way, locale: Self.locale))) }
        for subject in LabSubject.allCases where subject != .number { wrong.append(("\(subject)", LabRule(.formula, LabRule.patternType, subject: subject, first: text, locale: Self.locale))) }
        for (what, rule) in wrong {
            XCTAssertFalse(rule.makesSense, what)
            XCTAssertFalse(LabCall.scanNext(rule).makesSense || LabCall.scanStart(rule, step: 0, RegionFilter()).makesSense, what)
        }
    }

    /// Past Prosper's own check: the tool says no to each one and goes on.
    func testTheToolAnswersEachContradictionItself() throws {
        let practice = try PracticeRig(), port = try practice.readPort()
        defer { practice.end() }
        var facts = LabToolRig.facts
        (facts.pid, facts.version) = (practice.identity.pid, practice.identity.version)
        let made = facts
        var system = LabToolRig.system { _ in (KERN_SUCCESS, port) }
        system.look = { _ in made }
        let rig = try LabToolRig(system, asker: LabToolRig.Asker(.read), folder: tempDir())
        try rig.open(LabTarget(pid: made.pid, unique: made.unique, version: made.version, path: LabToolRig.target.path), reach: .lab)
        guard case .opened = try rig.next() else { return XCTFail("not opened") }
        var number: UInt32 = 0
        func answer(_ call: LabCall) throws -> LabMessage? {
            number += 1
            // #3600: one that was refused has used its number.
            if case .scanStart(let rule, let step, let filter, let range, let ending, _, _) = call {
                rig.say(.call(number, .scanStart(rule, step: step, filter, range: range, ending: ending, set: number)))
            } else { rig.say(.call(number, call)) }
            return try rig.next()
        }
        for rule in allRules where !rule.makesSense {
            for call in [LabCall.scanStart(rule, step: 0, RegionFilter()), .scanNext(rule)] {
                let got = try answer(call)
                guard got == .reply(number, .refused(.badRule)) else { return XCTFail("\(call.told): \(String(describing: got))") }
            }
        }
        // Typed wrong.
        for rule in [LabRule(.exact, searchText: ""), LabRule(.exact, searchText: String(repeating: "a", count: 257)), LabRule(.exact, searchBytes: "4"),
                     LabRule(.exact, searchBytes: "??"), LabRule(.exact, searchText: "a", isNot: true)] {
            XCTAssertEqual(try answer(.scanStart(rule, step: 0, RegionFilter())), .reply(number, .refused(.badRule)), rule.told)
        }
        // #3496: a formula goes to the reader in the tool, whatever Prosper made of it.
        for text in ["value", "value >", "valu > 5", "value > 1,5", " ", "value > 1\u{200B}", "5 > 4", "bitand(value, 1.5) = 1"] {
            for call in [LabCall.scanStart(formula(text), step: 0, RegionFilter()), .scanNext(formula(text))] {
                XCTAssertTrue(call.makesSense, text)
                XCTAssertEqual(try answer(call), .reply(number, .refused(.badRule)), text)
            }
        }
        XCTAssertEqual(try answer(.scanStart(formula("value > before"), step: 0, RegionFilter())), .reply(number, .refused(.needsEarlierScan)))
        XCTAssertEqual(try answer(.scanStart(LabRule(.exact, searchText: "a"), step: 2, RegionFilter())), .reply(number, .refused(.badStep)))
        let five = LabRule(.exact, .int32, first: "5", locale: Self.locale), eight = try ScanEnding("8")
        for call in [LabCall.scanStart(five, step: 0, .usual, range: ScanRange(start: 8, end: 8)), .scanStart(five, step: 4, .usual, ending: eight),
                     .scanStart(LabRule(.exact, searchText: "a"), step: 0, .usual, ending: eight)] {
            XCTAssertEqual(try answer(call), .reply(number, .refused(.badRule)), call.told)
        }
        XCTAssertEqual(try answer(.scanUndo()), .reply(number, .refused(.setGone)))
    }

    // MARK: the real tool

    /// How the scan ended; nil: not well, or not in a minute.
    private func scan(_ client: MemoryToolClient, _ events: LabEvents, _ call: LabCall, line: UInt = #line) -> LabHits? {
        let seen = events.all.value.count
        XCTAssertEqual(client.answer(call), .success(.started), line: line)
        let end = Date(timeIntervalSinceNow: 60)
        while Date() < end {
            for event in events.all.value.dropFirst(seen) {
                if case .news(.scanDone(let hits, _)) = event { return hits }
                if case .news(.progress) = event { continue }
                XCTFail("\(event)", line: line)
                return nil
            }
            usleep(1000)
        }
        return nil
    }

    private func rows(_ client: MemoryToolClient, from: UInt64 = 0) -> [LabRow]? {
        guard case .success(.results(let rows))? = client.answer(.results(from: from, count: UInt16(LabWire.mostRows))) else { return nil }
        return rows
    }

    /// Into the practice program's own memory, which this test started.
    private func put(_ bytes: [UInt8], _ writer: MachWriter, at address: UInt64) throws {
        for from in stride(from: 0, to: bytes.count, by: MachWriter.mostBytes) {
            guard case .written = writer.write(Array(bytes[from...].prefix(MachWriter.mostBytes)), at: address + UInt64(from)) else {
                throw MemoryPracticeTests.Trouble(description: "not written at \(from)")
            }
        }
    }

    func testAllTypesBitsAndSeveralValuesThroughTheRealTool() throws {
        let practice = try PracticeRig(), tool = LabRealTool(), events = tool.events
        defer { practice.end() }
        let page = try practice.made("region 1"), writer = try practice.writer(), at = page + 64
        // 40,000 as four bytes, then after a gap of 4 a mark, and a run of bits no other byte has.
        try put([0x40, 0x9C, 0, 0, 1, 1, 1, 1, 0xA7, 0x5B, 0xC3, 0x1D, 0, 0, 0, 0], writer, at: at)
        let client = try tool.client("yes", on: practice, folder: tempDir()), here = ScanRange(start: page, end: page + 4096)
        client.start()
        try tool.opened()
        func start(_ rule: LabRule) -> UInt64? { scan(client, events, .scanStart(rule, step: 0, RegionFilter(), range: here))?.count }

        XCTAssertEqual(start(LabRule(.exact, allNumbers: "40000", locale: Self.locale)), 1)
        let types = try XCTUnwrap(ScanTypes(bits: 0b11_1000))
        XCTAssertEqual(rows(client), [LabRow(address: at, old: [0x40, 0x9C, 0, 0], now: [0x40, 0x9C, 0, 0], detail: .types(types))], "eight bytes are another number")
        XCTAssertEqual(start(LabRule(.exact, searchBits: "0001 1101 1100 0011 0101 1011 1010 011")), 1)
        XCTAssertEqual(rows(client), [LabRow(address: at + 8, old: [0xA7, 0x5B, 0xC3, 0x1D], now: [0xA7, 0x5B, 0xC3, 0x1D], detail: .bit(1))])
        XCTAssertEqual(start(LabRule(.exact, searchLine: "4P:40000 W:4 B:'A7 5B'")), 1)
        try put([0xA8], writer, at: at + 8)
        let parts = ScanDetail.parts([ScanPart(distance: 0, count: 4), ScanPart(distance: 8, count: 2)])
        XCTAssertEqual(rows(client), [LabRow(address: at, old: [0x40, 0x9C, 0, 0, 0xA7, 0x5B], now: [0x40, 0x9C, 0, 0, 0xA8, 0x5B], detail: parts)])
        XCTAssertEqual(scan(client, events, .scanNext(LabRule(.changed, searchLine: "")))?.count, 1)
        XCTAssertEqual(client.answer(.scanNext(LabRule(.exact, searchBits: "1"))), .success(.refused(.otherSubject)))
        XCTAssertEqual(client.answer(.scanStart(LabRule(.exact, searchLine: "4:"), step: 0, RegionFilter())), .success(.refused(.badRule)))
    }

    /// #3496: what a loop finds, in the memory of the practice program.
    func testAFormulaThroughTheRealTool() throws {
        let practice = try PracticeRig(), tool = LabRealTool(), events = tool.events
        defer { practice.end() }
        let page = try practice.made("region 1"), writer = try practice.writer()
        func laid(_ numbers: [Int32]) -> [UInt8] { numbers.withUnsafeBytes(Array.init) }
        let old = (0..<256).map { Int32($0 * 7919 % 200 - 60) }, new = old.enumerated().map { $0 % 3 == 0 ? $1 + Int32($0 % 5) : $1 }
        try put(laid(old), writer, at: page)
        let client = try tool.client("yes", on: practice, folder: tempDir()), here = ScanRange(start: page, end: page + UInt64(4 * old.count))
        client.start()
        try tool.opened()
        func places(_ holds: (Int) -> Bool) -> [UInt64] { old.indices.filter(holds).map { page + UInt64(4 * $0) } }

        let first = places { old[$0] > 5 && old[$0] % 3 == 0 || old[$0] == -60 }
        XCTAssertEqual(scan(client, events, .scanStart(formula("value > 5 and value % 3 = 0 or value = -60"), step: 0, RegionFilter(), range: here))?.count, UInt64(first.count))
        XCTAssertEqual(rows(client)?.map(\.address), first)
        try put(laid(new), writer, at: page)
        let next = places { first.contains(page + UInt64(4 * $0)) && new[$0] - old[$0] >= 2 }
        XCTAssertTrue(!next.isEmpty && next.count < first.count)
        XCTAssertEqual(scan(client, events, .scanNext(formula("value - before >= 2")))?.count, UInt64(next.count))
        XCTAssertEqual(rows(client)?.map(\.address), next)
        XCTAssertEqual(client.answer(.scanNext(formula("value -"))), .success(.refused(.badRule)))
        XCTAssertEqual(rows(client)?.map(\.address), next, "nothing was searched")
        client.stop()
    }

    func testTextsBytesPercentAndNotThroughTheRealTool() throws {
        let practice = try PracticeRig(), tool = LabRealTool(), events = tool.events
        defer { practice.end() }
        let page = try practice.made("region 1"), writer = try practice.writer(), one = page + 7, two = page + 101, text = "Zoë 漢😀", later = "Zoé 漢😀"
        try put(Array(text.utf8), writer, at: one)
        try put(utf16(text), writer, at: two)
        let client = try tool.client("yes", on: practice, folder: tempDir())
        client.start()
        try tool.opened()

        let both = [LabRow(address: one, old: Array(text.utf8), now: Array(text.utf8), form: .utf8), LabRow(address: two, old: utf16(text), now: utf16(text), form: .utf16)]
        XCTAssertEqual(scan(client, events, .scanStart(LabRule(.exact, searchText: text), step: 0, RegionFilter()))?.count, 2)
        XCTAssertEqual(rows(client), both)
        XCTAssertEqual(scan(client, events, .scanNext(LabRule(.exact, searchText: "zOË 漢😀")))?.count, 0)
        guard case .success(.undone) = client.answer(.scanUndo()) else { return XCTFail("no undo") }
        XCTAssertEqual(scan(client, events, .scanNext(LabRule(.exact, searchText: "zOË 漢😀", ignoresCase: true)))?.count, 2)
        XCTAssertEqual(rows(client), both)
        try put(utf16(later), writer, at: two)
        XCTAssertEqual(rows(client)?.last, LabRow(address: two, old: utf16(text), now: utf16(later), form: .utf16))
        XCTAssertEqual(client.answer(.scanNext(LabRule(.exact, .uint8, first: "1", locale: Self.locale))), .success(.refused(.otherSubject)))
        XCTAssertEqual(client.answer(.scanNext(LabRule(.exact, searchBytes: "01"))), .success(.refused(.otherSubject)))
        XCTAssertEqual(scan(client, events, .scanNext(LabRule(.exact, searchText: text, isNot: true)))?.count, 1)
        XCTAssertEqual(rows(client), [LabRow(address: two, old: utf16(later), now: utf16(later), form: .utf16)])

        // "Zoë" with a gap: only the form of one byte a letter.
        XCTAssertEqual(scan(client, events, .scanStart(LabRule(.exact, searchBytes: "5A 6F C3 ?? 20 E6"), step: 0, RegionFilter()))?.count, 1)
        let start = Array(text.utf8.prefix(6))
        XCTAssertEqual(rows(client), [LabRow(address: one, old: start, now: start)])

        let place = try practice.address("i32")
        XCTAssertEqual(try practice.child.ask("set i32 7654000"), "ok i32 7654000")
        func number(_ kind: RuleKind, _ first: String, isNot: Bool = false, isPercent: Bool = false) -> LabRule {
            LabRule(kind, .int32, first: first, isNot: isNot, isPercent: isPercent, locale: Self.locale)
        }
        func holdsPlace() -> Bool? { rows(client)?.contains { $0.address == place && $0.form == nil } }
        XCTAssertNotNil(scan(client, events, .scanStart(number(.exact, "7654000"), step: 0, RegionFilter())))
        XCTAssertEqual(holdsPlace(), true)
        XCTAssertEqual(client.answer(.scanNext(LabRule(.exact, searchText: text))), .success(.refused(.otherType)))
        XCTAssertEqual(try practice.child.ask("set i32 11481000"), "ok i32 11481000")
        XCTAssertNotNil(scan(client, events, .scanNext(number(.upBy, "50 %", isPercent: true))), "half as much again; 50 would be far less")
        XCTAssertEqual(holdsPlace(), true)
        XCTAssertNotNil(scan(client, events, .scanNext(number(.exact, "11481000", isNot: true))))
        XCTAssertEqual(holdsPlace(), false)
        client.stop()
        XCTAssertEqual(events.end, .ended(.stopped))
    }

    /// Hits of the longest text, more of them than one frame holds.
    func testTheLargestAnswerIsCutBetweenRowsAndGoesOn() throws {
        let practice = try PracticeRig(), tool = LabRealTool(), events = tool.events
        defer { practice.end() }
        let page = try practice.made("region 1"), size = Int(getpagesize()), sign = Array("😀".utf8)
        try put(Array(repeating: sign, count: size / 4).flatMap { $0 }, try practice.writer(), at: page)
        let client = try tool.client("yes", on: practice, folder: tempDir())
        client.start()
        try tool.opened()
        let text = String(repeating: "😀", count: 256), all = (size - 1024) / 4 + 1
        XCTAssertEqual(scan(client, events, .scanStart(LabRule(.exact, searchText: text), step: 0, RegionFilter()))?.count, UInt64(all))
        func row(_ index: Int) -> LabRow { LabRow(address: page + UInt64(4 * index), old: Array(text.utf8), now: Array(text.utf8), form: .utf8) }
        let most = LabWire.mostBytes / LabWire.size(row(0))
        XCTAssertLessThan(most, LabWire.mostRows)
        var got: [LabRow] = [], answers: [Int] = []
        while answers.count < 100, let next = rows(client, from: UInt64(got.count)) {
            answers.append(next.count)
            if next.isEmpty { break }
            got += next
        }
        XCTAssertEqual(answers, Array(repeating: most, count: all / most) + (all % most > 0 ? [all % most] : []) + [0], tool.story)
        XCTAssertTrue(got == (0..<all).map(row), "each hit once, in order")
        XCTAssertLessThanOrEqual(LabWire.frame(.reply(.max, .results(Array(got.prefix(most))))).count - 4, LabWire.longestReply)
        // Without the bytes of now a row is shorter, so more of them fit.
        XCTAssertTrue(try practice.child.ask("hide 0").hasPrefix("ok"))
        let gone = rows(client) ?? []
        XCTAssertEqual(gone.count, min(LabWire.mostRows, all))
        XCTAssertTrue(gone.allSatisfy { $0.now == nil && $0.old.count == 1024 })
        client.stop()
        XCTAssertEqual(events.end, .ended(.stopped))
    }
}
