import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3409: what may be typed as an address. Names, memory and registers are made up; no program is asked.
final class ProcessMemoryAddressTextTests: XCTestCase {
    private typealias Names = AddressTextNames
    private let english = Locale(identifier: "en_US")
    private static let foo = AddressTextNames.foo, program = AddressTextNames.program

    private func outcome(_ text: String, _ names: Names = Names(), takes: AddressText.Takes = .address) -> AddressOutcome {
        AddressText(text, takes: takes).workedOut(with: names).outcome
    }

    private func check(_ rows: [(String, UInt64)], _ names: Names = Names(), line: UInt = #line) {
        for (text, value) in rows {
            let found = outcome(text, names)
            XCTAssertEqual(found, .value(value), "\(text): \(AddressWords.sentence(found, locale: english))", line: line)
        }
    }

    private func mistake(_ text: String, takes: AddressText.Takes = .address) -> AddressMistake? { AddressText(text, takes: takes).mistake }

    // MARK: Grammar

    func testNumbers() {
        check([("1A2B", 0x1A2B), (" 0x1a2b\t", 0x1A2B), ("0X10", 16), ("#10", 10), ("10", 16), ("FFFFFFFFFFFFFFFF", .max),
               ("#18446744073709551615", .max), ("00000000000000000010", 16), ("0", 0), ("1000\r\n", 0x1000)])
    }

    func testSumsAndProducts() {
        check([("10+20", 0x30), ("10-8", 8), ("2+3*4", 14), ("3*4+2", 14), ("2*3*4", 24), ("(2+3)*4", 20), ("20-2*8", 16), ("20-8-8", 16),
               ("20-(8-8)", 32), ("10 + #16", 32), ("FFFFFFFFFFFFFFFF+1-1", .max), ("8-10+10", 8), ("10\u{2212}8", 8), ("2*(3)", 6)])
    }

    func testTwoMinusSignsMakeAPlus() {
        check([("10--8", 0x18), ("10-+8", 8), ("10+-8", 8), ("10---8", 8), ("-8+10", 8), ("--8", 8), ("10 - - 8", 0x18)])
    }

    func testNames() {
        let foo = Self.foo, program = Self.program
        check([("libfoo.dylib", foo), ("libfoo.dylib+10", foo + 16), ("LIBFOO.DYLIB-10", foo - 16), ("libfoo.dylib!start", foo + 0x200),
               ("libfoo.dylib.start", foo + 0x200), ("libfoo.dylib.__DATA", foo + 0x8000), ("program", program), ("program+10", program + 16),
               ("program.__TEXT+8", program + 8), ("program!main", program + 0x100), ("\"My Game\"!main", program + 0x100),
               ("\"My Game\".__data", program + 0x4000), ("main", program + 0x100), ("MAIN", program + 0x100), ("health", 0x5000),
               ("\"two words\"+1", 0x5101), ("libfoo.dylib!\"operator new\"", foo + 0x500), ("libfoo.dylib.\"operator new\"", foo + 0x500),
               ("\"operator new\"", foo + 0x500), ("libfoo.dylib.a.cold.1", foo + 0x600), ("a.cold.1", foo + 0x600), ("Tools/twin", 0x3_0000_0000),
               ("\"quo\"\"te\"", 0x8_0000_0000), ("player.health", 0x18), ("\"player\".health", 0x18), ("1000+Player.Health", 0x1018),
               ("libfoo.dylib ! add", foo + 0x300), ("cafe!alias", 0x77)])
    }

    /// Exactly as written goes before another case; an own name before a name of the program; the same place twice is one.
    func testWhichOfSeveralIsMeant() {
        check([("Open", Self.foo + 0x400), ("open", Self.foo + 0x410), ("start", 0x5200), ("alias", 0x77)])
        XCTAssertEqual(outcome("1+OPEN"), .several(2..<6, word: "OPEN", [
            AddressChoice(text: "libfoo.dylib!Open", value: Self.foo + 0x400), AddressChoice(text: "libfoo.dylib!open", value: Self.foo + 0x410),
        ], count: 2))
    }

    func testTwoModulesOfOneName() {
        XCTAssertEqual(outcome("twin+10"), .several(0..<4, word: "twin", [
            AddressChoice(text: "Tools/twin", value: 0x3_0000_0000), AddressChoice(text: "Other/twin", value: 0x4_0000_0000),
        ], count: 2))
        let names = Names()
        names.libraries = [("same", 1), ("same", 2)]
        XCTAssertEqual(outcome("same", names), .several(0..<4, word: "same", [
            AddressChoice(text: "1", value: 1), AddressChoice(text: "2", value: 2),
        ], count: 2), "no text tells them apart, so the numbers do")
        names.libraries = (1...30).map { ("Folder\($0)/many", $0) }
        guard case .several(_, _, let choices, let count) = outcome("many", names) else { return XCTFail("one was taken") }
        XCTAssertEqual([choices.count, count], [AddressText.rowLimit, 30])
    }

    func testPointers() {
        let names = Names()
        names.memory = [0x1000: .value(0x2000), 0x2010: .value(0x3000), Self.foo + 8: .value(0x1000)]
        check([("[1000]", 0x2000), ("[[1000]+10]+8", 0x3008), ("[[libfoo.dylib+8]]", 0x2000), ("2*[1000]-[1000]", 0x2000), ("[(800)*2]", 0x2000)], names)
        XCTAssertEqual(outcome("[1000]+[[1000]+20]", names), .unreadable(7..<18, bracket: 2, at: 0x2020), "the second that opens")
        XCTAssertEqual(outcome("[8-10]", names), .outside(1..<5, isBelow: true), "nothing is read there")
    }

    func testRegisters() {
        let names = Names()
        XCTAssertEqual(outcome("8+@x0", names), .notStopped(2..<5))
        XCTAssertEqual(outcome("sp+8", names), .notStopped(0..<2))
        check([("x5", Self.foo + 0x700)], names)
        names.registers = ["x0": 0x100, "x5": 0x500, "sp": 0x7000, "pc": 0x8000]
        check([("@x0", 0x100), ("x0+8", 0x108), ("SP-8", 0x6FF8), ("@PC", 0x8000), ("x5", 0x500), ("\"x5\"", Self.foo + 0x700)], names)
        XCTAssertEqual(outcome("@zero", names), .unknown(0..<5, word: "@zero", near: []))
    }

    func testRanges() {
        let foo = Self.foo
        let rows: [(String, AddressOutcome)] = [
            ("1000..2000", .range(0x1000, 0x2000)), ("1000 .. 10*300", .range(0x1000, 0x3000)), ("1000-2000", .range(0x1000, 0x2000)),
            ("libfoo.dylib..libfoo.dylib+10", .range(foo, foo + 16)), ("libfoo.dylib-libfoo.dylib+10", .range(foo, foo + 16)),
            ("1000", .value(0x1000)), ("2000-1000", .value(0x1000)), ("libfoo.dylib-10", .value(foo - 16)),
            ("libfoo.dylib-10-libfoo.dylib+20", .range(foo - 16, foo + 32)), ("10--20", .value(0x30)),
            ("\"foo-bar.dylib\"-\"foo-bar.dylib\"+20", .range(0x6_0000_0000, 0x6_0000_0020)),
            ("2000..1000", .endBeforeStart(6..<10)), ("1000..1000", .endBeforeStart(6..<10)), ("(1000-2000)", .outside(0..<11, isBelow: true)),
            ("-1000-2000", .outside(0..<10, isBelow: true)),
        ]
        for (text, expected) in rows {
            let found = outcome(text, takes: .range)
            XCTAssertEqual(found, expected, "\(text): \(AddressWords.sentence(found, locale: english))")
        }
        XCTAssertEqual(outcome("1000-2000"), .outside(0..<9, isBelow: true), "a field for one address")
        guard case .unknown(let range, let word, let near) = outcome("1000..foo-bar.dylib", takes: .range) else { return XCTFail("taken") }
        XCTAssertEqual([range.lowerBound, range.upperBound], [6, 9])
        XCTAssertEqual(word, "foo")
        XCTAssertEqual(near.first, AddressFix(range: 6..<19, text: "\"foo-bar.dylib\""), "the name with a minus in it")
    }

    // MARK: Results

    func testAWordThatIsANumberAndANameIsANumber() {
        let result = AddressText("add+FACE+cafe+10+0xadd+main").workedOut(with: Names())
        XCTAssertEqual(result.outcome, .value(0xADD + 0xFACE + 0xCAFE + 0x10 + 0xADD + Self.program + 0x100))
        XCTAssertEqual(result.taken, [AddressFix(range: 0..<3, text: "\"add\""), AddressFix(range: 4..<8, text: "\"face\""),
                                      AddressFix(range: 9..<13, text: "\"cafe\""), AddressFix(range: 14..<16, text: "\"10\"")])
        check([("\"add\"", Self.foo + 0x300), ("libfoo.dylib!add", Self.foo + 0x300), ("\"cafe\"+1", 0x5_0000_0001), ("libfoo.dylib.face", Self.foo + 0x310)])
        XCTAssertEqual(AddressText("\"add\"+beef").workedOut(with: Names()).taken, [])
    }

    func testUnknownNames() {
        XCTAssertEqual(outcome("10+hralth"), .unknown(3..<9, word: "hralth", near: [AddressFix(range: 3..<9, text: "health")]))
        XCTAssertEqual(outcome("libfoo"), .unknown(0..<6, word: "libfoo", near: [AddressFix(range: 0..<6, text: "libfoo.dylib")]))
        XCTAssertEqual(outcome("libfoo.dylib.opne"),
                       .unknown(13..<17, word: "opne", near: ["Open", "open"].map { AddressFix(range: 13..<17, text: $0) }))
        XCTAssertEqual(outcome("nolib!main"), .unknown(0..<5, word: "nolib", near: []))
        XCTAssertEqual(outcome("libfoo.dylib!__DATA"), .unknown(13..<19, word: "__DATA", near: []), "no segment behind this sign")
        XCTAssertEqual(outcome("$print(1)"), .mistake(AddressMistake(reason: .signMissing, range: 6..<6), fix: nil), "nothing ever runs")
        XCTAssertEqual(outcome("$print"), .unknown(0..<6, word: "$print", near: []))
        let names = Names()
        names.own = (0..<9).map { ("value\($0)", $0) }
        guard case .unknown(_, _, let near) = outcome("valuex", names) else { return XCTFail("taken") }
        XCTAssertEqual(near.map(\.text), ["value0", "value1", "value2"])
    }

    func testANameWithBlanksThatHasNoQuotes() {
        XCTAssertEqual(outcome("[My Other Game+10]"), .mistake(AddressMistake(reason: .signMissing, range: 4..<4),
                                                              fix: AddressFix(range: 1..<14, text: "\"My Other Game\"")))
        XCTAssertEqual(outcome("main start"), .mistake(AddressMistake(reason: .signMissing, range: 5..<5), fix: nil))
    }

    func testOutsideOfAllAddresses() {
        let rows: [(String, Range<Int>, Bool)] = [
            ("FFFFFFFFFFFFFFFF+1", 0..<18, false), ("8-10", 0..<4, true), ("1+10000000000000000", 2..<19, false), ("-8", 0..<2, true),
            ("FFFFFFFFFFFFFFFF*FFFFFFFFFFFFFFFF*FFFFFFFFFFFFFFFF", 0..<50, false),
            ("(-FFFFFFFFFFFFFFFF)*FFFFFFFFFFFFFFFF*FFFFFFFFFFFFFFFF", 0..<53, true), ("#18446744073709551616", 0..<21, false),
        ]
        for (text, range, isBelow) in rows { XCTAssertEqual(outcome(text), .outside(range, isBelow: isBelow), text) }
        // 2 to the 126th, twice: a sum past 128 bits; and with a zero further on, no large number at all.
        let large = "8000000000000000*8000000000000000"
        XCTAssertEqual(outcome("\(large)+\(large)"), .outside(0..<67, isBelow: false))
        XCTAssertEqual(outcome("-\(large)-\(large)-1"), .outside(0..<70, isBelow: true))
        XCTAssertEqual(outcome("-(-\(large)-\(large))"), .outside(2..<70, isBelow: true), "the lowest number has no opposite")
        check([("\(large)*8*0", 0), ("\(large)-\(large)+5", 5)])
    }

    func testLoadingThatComesLater() {
        let names = Names(), text = AddressText("[later+8]+1")
        names.loadingNames = ["later"]
        let first = text.workedOut(with: names)
        XCTAssertEqual(first.outcome, .loading(1..<6))
        XCTAssertFalse(first.isSettled)
        names.symbols.append(("later", .program, 0x1000))
        names.memory[0x1008] = .loading
        XCTAssertEqual(text.workedOut(with: names).outcome, .loading(0..<9), "the name has come, the pointer has not")
        names.memory[0x1008] = .value(0x2000)
        let early = text.workedOut(with: names)
        XCTAssertEqual(early.outcome, .value(0x2001))
        XCTAssertFalse(early.isSettled, "another one of this name can still come")
        names.loadingNames = []
        XCTAssertTrue(text.workedOut(with: names).isSettled)
        names.symbols.append(("later", .named("cafe"), 0x9000))
        guard case .several = text.workedOut(with: names).outcome else { return XCTFail("one was taken") }
        names.loadingNames = ["later2"]
        XCTAssertEqual(outcome("later2+nothing", names), .unknown(7..<14, word: "nothing", near: []), "what stays wrong is said first")
        names.memory = [1: .loading, 2: .loading]
        let before = names.pointersAsked.count
        XCTAssertEqual(outcome("[1]+[2]", names), .loading(0..<3))
        XCTAssertEqual(Array(names.pointersAsked.dropFirst(before)), [1, 2], "both are on their way")
    }

    // MARK: Mistakes

    func testMistakesAndWhereTheyAre() {
        let rows: [(String, AddressMistake.Reason, Range<Int>)] = [
            ("10+", .valueMissing, 3..<3), ("10*", .valueMissing, 3..<3), ("*10", .valueMissing, 0..<0), ("+10", .plusFirst, 0..<1),
            ("10+*2", .valueMissing, 3..<3), ("2*-3", .valueMissing, 2..<2), ("[]", .valueMissing, 1..<1), ("-", .valueMissing, 1..<1),
            ("[10", .openBracket, 0..<1), ("1+(10", .openBracket, 2..<3), ("10]", .strayBracket, 2..<3), ("[10)", .strayBracket, 3..<4),
            ("10 20", .signMissing, 3..<3), ("[1][2]", .signMissing, 3..<3), ("0x", .unfinishedNumber, 2..<2), ("1+#", .unfinishedNumber, 3..<3),
            ("#1F", .notDecimal, 0..<3), ("10/2", .noSuchSign, 0..<4), ("3\u{D7}2", .noSuchSign, 1..<2), ("1..2", .rangeNotHere, 1..<3),
            ("8+@", .registerMissing, 2..<3), ("cafe!", .nameMissing, 5..<5), ("!main", .nameMissing, 0..<0), ("\"a b\".", .nameMissing, 6..<6),
            ("\"\"", .emptyQuotes, 0..<2), ("1+\"open", .openQuote, 2..<7), ("a!b!c", .signMissing, 3..<3),
        ]
        for (text, reason, range) in rows { XCTAssertEqual(mistake(text), AddressMistake(reason: reason, range: range), text) }
        for (text, range) in [("1..2..3", 4..<6), ("[1..2]", 2..<4)] {
            XCTAssertEqual(mistake(text, takes: .range), AddressMistake(reason: .rangeNotHere, range: range), text)
        }
        XCTAssertEqual(mistake("1..", takes: .range), AddressMistake(reason: .valueMissing, range: 3..<3))
        for text in ["", " \n\t "] {
            XCTAssertTrue(AddressText(text).isEmpty)
            XCTAssertEqual(outcome(text), .empty)
        }
    }

    func testSignsThatAreNotSeen() {
        for sign in ["\u{202E}", "\u{2066}", "\u{200F}", "\u{200B}", "\u{FEFF}", "\u{0}", "\u{1B}", "\u{AD}"] {
            XCTAssertEqual(mistake("10\(sign)+2"), AddressMistake(reason: .hiddenSign, range: 2..<3))
            XCTAssertEqual(mistake("\"a\(sign)b\""), AddressMistake(reason: .hiddenSign, range: 2..<3))
        }
        XCTAssertEqual(mistake("\"a\nb\""), AddressMistake(reason: .hiddenSign, range: 2..<3))
        XCTAssertNil(mistake("10\r\n+\u{2028}2\u{A0}"), "line ends are blanks")
        XCTAssertNil(mistake("\"\u{1F469}\u{200D}\u{1F680}\""), "a picture made of two")
    }

    func testLimitsAtTheEdgeAndOneOver() {
        let length = AddressText.lengthLimit, depth = AddressText.depthLimit, parts = AddressText.partLimit
        XCTAssertEqual([length, depth, parts], [1_024, 32, 64])
        XCTAssertNil(mistake(String(repeating: "0", count: length)))
        XCTAssertEqual(mistake(String(repeating: "0", count: length + 1)), AddressMistake(reason: .tooLong(limit: length), range: 0..<length + 1))
        func nested(_ count: Int, _ open: String, _ close: String) -> String {
            String(repeating: open, count: count) + "1" + String(repeating: close, count: count)
        }
        for (open, close) in [("[", "]"), ("(", ")")] {
            XCTAssertNil(mistake(nested(depth, open, close)))
            XCTAssertEqual(mistake(nested(depth + 1, open, close)), AddressMistake(reason: .tooDeep(limit: depth), range: depth..<depth + 1))
        }
        XCTAssertNil(mistake(Array(repeating: "(1)", count: parts).joined(separator: "+")), "beside each other is not deep")
        XCTAssertEqual(outcome(Array(repeating: "1", count: parts).joined(separator: "+")), .value(64))
        XCTAssertEqual(mistake(Array(repeating: "1", count: parts + 1).joined(separator: "+")),
                       AddressMistake(reason: .tooManyParts(limit: parts), range: parts * 2..<parts * 2 + 1))
    }

    // MARK: Text back and paths

    private func path(_ text: String, _ names: Names? = nil) -> Result<AddressPath, AddressPathFault> {
        do throws(AddressPathFault) { return .success(try AddressText(text).path(with: names)) } catch { return .failure(error) }
    }

    private func place(_ library: PlaceLibrary, _ offset: Int64, _ added: Int64 = 0) -> KeptPlace {
        .library(library, PlaceDistance(offset), added: PlaceDistance(added))
    }

    func testAPointerPathBothWays() {
        let foo = place(.named("libfoo.dylib"), 0x10)
        let both: [(String, AddressPath)] = [
            ("[[libfoo.dylib+10]+20]+8", AddressPath(start: foo, offsets: [0x20, 8])), ("[libfoo.dylib+10]", AddressPath(start: foo, offsets: [0])),
            ("[[program]-8]", AddressPath(start: place(.program, 0), offsets: [-8, 0])), ("libfoo.dylib+10", AddressPath(start: foo)),
            ("[1000]+8", AddressPath(start: .address(0x1000), offsets: [8])), ("[program+0+8]", AddressPath(start: place(.program, 0, 8), offsets: [0])),
        ]
        for (text, path) in both {
            XCTAssertEqual(self.path(text), .success(path), text)
            XCTAssertEqual(self.path(text, Names()), .success(path), text)
            XCTAssertEqual(AddressText.text(of: path), text)
        }
        let oneWay: [(String, AddressPath)] = [
            ("8+[ (libfoo.dylib+8*2) ]-10", AddressPath(start: foo, offsets: [-8])), ("-8+1000", AddressPath(start: .address(0xFF8))),
            ("[1000]+#10", AddressPath(start: .address(0x1000), offsets: [10])),
        ]
        for (text, path) in oneWay { XCTAssertEqual(self.path(text), .success(path), text) }
        XCTAssertEqual(path("LIBFOO.dylib+10", Names()), .success(AddressPath(start: foo)), "the name as the module has it")
    }

    func testWhatIsNoPointerPath() {
        let rows: [(String, AddressPathFault)] = [
            ("[1]+[2]", .notAPath(4..<7)), ("[1]*2", .notAPath(0..<5)), ("10-[1]", .notAPath(3..<6)), ("[1]-(10-program)", .notAPath(8..<15)),
            ("[@x0]", .notAPath(1..<4)), ("[program!main]", .notAPath(1..<13)), ("[1]+8000000000000000", .tooFar(0..<20)),
            ("", .outcome(.empty)), ("[1", .outcome(.mistake(AddressMistake(reason: .openBracket, range: 0..<1), fix: nil))),
            ("8-10", .outcome(.outside(0..<4, isBelow: true))),
        ]
        for (text, fault) in rows { XCTAssertEqual(path(text), .failure(fault), text) }
        XCTAssertEqual(path("[main]+8", Names()), .failure(.notAPath(1..<5)), "a function is no module")
        XCTAssertEqual(path("[start]", Names()), .failure(.notAPath(1..<6)), "an own name")
        XCTAssertEqual(path("[nothing]", Names()), .failure(.outcome(.unknown(1..<8, word: "nothing", near: []))))
        do throws(AddressPathFault) {
            _ = try AddressText("1..2", takes: .range).path(with: nil)
            XCTFail("a range")
        } catch { XCTAssertEqual(error, .notAPath(3..<4)) }
    }

    func testNamesAsTheyAreTyped() {
        let rows: [(String, String?)] = [
            ("libfoo.dylib", "libfoo.dylib"), ("Tools/twin", "Tools/twin"), ("face", "\"face\""), ("program", "\"program\""), ("a b", "\"a b\""),
            ("a+b", "\"a+b\""), ("quo\"te", "\"quo\"\"te\""), ("x0", "\"x0\""), ("SP", "\"SP\""), ("x32", "x32"), ("a..b", "\"a..b\""), ("a..\u{903}b", "\"a..\u{903}b\""), (".a", "\".a\""),
            ("10/2", "\"10/2\""), ("a!b", "\"a!b\""), ("@a", "\"@a\""), ("", nil), ("a\u{202E}b", nil), ("a\nb", nil), (String(repeating: "m", count: 2_000), nil),
        ]
        for (name, text) in rows { XCTAssertEqual(AddressText.written(name), text, name) }
        XCTAssertNil(AddressText.text(of: .afterParent(PlaceDistance(8))))
        XCTAssertNil(AddressText.text(of: AddressPath(start: .address(1), offsets: Array(repeating: 1, count: 33))))
        XCTAssertNotNil(AddressText.text(of: AddressPath(start: .address(1), offsets: Array(repeating: .min, count: 32))))
    }

    func testMadeUpPlacesComeBackFromTheirText() throws {
        var dice = AddressTextDice(state: 3409)
        let letters = Array("abfx019. +-*/[]()!@#\"_\u{416}\u{1F3AE}\u{301}$:,<".unicodeScalars)
        for number in 0..<4_000 {
            func distance() -> PlaceDistance { PlaceDistance(Int64(bitPattern: dice.next() >> UInt64.random(in: 0...63, using: &dice)) * (Bool.random(using: &dice) ? 1 : -1)) }
            var start: KeptPlace
            switch number % 4 {
            case 0: start = .address(dice.next() >> UInt64.random(in: 0...63, using: &dice))
            case 1: start = .library(.program, distance(), added: number % 8 == 1 ? distance() : .zero)
            default:
                var name = String.UnicodeScalarView()
                for _ in 0..<Int.random(in: 1...12, using: &dice) { name.append(letters.randomElement(using: &dice) ?? "a") }
                start = .library(.named(String(name)), distance(), added: number % 8 == 2 ? distance() : .zero)
            }
            if number % 16 == 0 { start = .number(0x1000, PlaceDistance(-8), added: PlaceDistance(4)) ?? start }
            let offsets = (0..<Int.random(in: 0...5, using: &dice)).map { _ in Int64(bitPattern: dice.next() >> UInt64.random(in: 0...63, using: &dice)) }
            let path = AddressPath(start: start, offsets: offsets)
            let text = try XCTUnwrap(AddressText.text(of: path), "number \(number)")
            XCTAssertEqual(self.path(text), .success(path), text)
            guard offsets.isEmpty, case .library(let library) = start.base else { continue }
            // Today's fields read the same place in it.
            XCTAssertEqual(try PlaceReader(libraries: nil, known: [library]).read(text).place, start, text)
        }
    }

    // MARK: Any text

    func testNoTextIsATrapAndEachPlaceIsInsideIt() {
        var dice = AddressTextDice(state: 93)
        let parts = ["[", "]", "(", ")", "+", "-", "*", "..", ".", "!", "\"", "@", "#", "0x", " ", "10", "FFFFFFFFFFFFFFFF", "add", "libfoo.dylib",
                     "twin", "main", "x0", "program", "/", "\u{1F3AE}", "\u{202E}", "\u{301}", "$", "\r\n", "player.health", "foo-bar.dylib", "\"a b\""]
        let values = ["10", "FFFFFFFFFFFFFFFF", "add", "libfoo.dylib", "twin", "main", "x0", "program", "player.health", "[10]", "(8)", "health"]
        let signs = ["+", "-", "*", "..", " - "], names = Names()
        names.memory = [0x10: .value(0x20), 0x20: .value(.max), 0: .loading]
        var kinds: Set<String> = []
        for number in 0..<6_000 {
            // One in three is well formed, or nearly all would end at the first mistake.
            let isWhole = number % 3 == 0, length = Int.random(in: 0...(number % 50 == 0 ? 120 : 9), using: &dice)
            let text = (0..<length).map { at in
                (isWhole ? at % 2 == 0 ? values : signs : parts).randomElement(using: &dice) ?? ""
            }.joined()
            let count = text.utf16.count, before = names.asks
            let address = AddressText(text, takes: number % 2 == 0 ? .address : .range)
            XCTAssertLessThanOrEqual(address.steps, 3 * count + 3, text)
            let result = address.workedOut(with: names)
            var ranges = result.taken.map(\.range)
            switch result.outcome {
            case .value: kinds.insert("value")
            case .range(let start, let end):
                kinds.insert("range")
                XCTAssertLessThan(start, end)
            case .empty: kinds.insert("empty")
            case .endBeforeStart(let range), .loading(let range), .outside(let range, _), .notStopped(let range), .unreadable(let range, _, _):
                kinds.insert("place")
                ranges.append(range)
            case .several(let range, _, let choices, _):
                kinds.insert("several")
                ranges.append(range)
                XCTAssertGreaterThan(choices.count, 1)
            case .unknown(let range, _, let near):
                kinds.insert("unknown")
                ranges += [range] + near.map(\.range)
            case .mistake(let mistake, let fix):
                kinds.insert("mistake")
                ranges += [mistake.range] + (fix.map { [$0.range] } ?? [])
            }
            XCTAssertFalse(AddressWords.sentence(result.outcome, locale: english).isEmpty)
            if let rows = address.suggestions(at: Int.random(in: -1...count + 1, using: &dice), with: names) {
                ranges.append(rows.range)
                XCTAssertLessThanOrEqual(rows.rows.count, AddressText.rowLimit)
            }
            _ = path(text, names)
            for range in ranges { XCTAssertTrue(range.lowerBound >= 0 && range.upperBound <= count, "\(range) in \(text)") }
            XCTAssertLessThanOrEqual(names.asks - before, 20 * (count + 1), text)
        }
        XCTAssertEqual(kinds, ["value", "range", "empty", "place", "several", "unknown", "mistake"], "the made-up texts reach every kind")
    }

    // MARK: While typing

    private func suggested(_ text: String, at caret: Int? = nil, _ names: Names = Names()) -> (Range<Int>, [String])? {
        AddressText(text).suggestions(at: caret ?? text.utf16.count, with: names).map { ($0.range, $0.rows.map(\.text)) }
    }

    private func check(_ text: String, at caret: Int? = nil, _ range: Range<Int>, _ rows: [String], line: UInt = #line) {
        let found = suggested(text, at: caret)
        XCTAssertEqual(found?.0, range, text, line: line)
        XCTAssertEqual(found?.1, rows, text, line: line)
    }

    func testSuggestions() {
        check("[8+hea", 3..<6, ["health"])
        check("lib+10", at: 3, 0..<3, ["libfoo.dylib", "\"foo-bar.dylib\""])
        check("libx", at: 3, 0..<4, ["libfoo.dylib", "\"foo-bar.dylib\""])
        check("fac", 0..<3, ["\"face\""])
        check("ope", 0..<3, ["open", "openFile", "\"operator new\"", "Open"])
        check("Op", 0..<2, ["Open", "open", "openFile", "\"operator new\""])
        check("star", 0..<4, ["start", "program!start", "libfoo.dylib!start"])
        check("__D", 0..<3, ["program.__DATA", "libfoo.dylib.__DATA"])
        check("twi", 0..<3, ["Other/twin", "Tools/twin"])
        check("libfoo.dylib.__", 0..<15, ["libfoo.dylib.__DATA"])
        for (text, caret) in [("", 0), ("10+", 3), ("0x1", 3), ("#1", 2), ("@x", 2), ("health", 0), ("health ", 7), ("\"add\"", 5)] {
            XCTAssertNil(suggested(text, at: caret)?.1, text)
        }
    }

    func testSuggestionsInQuotesAndBehindAModule() {
        check("\"two", 0..<4, ["\"two words\""])
        check("\"my o+10", at: 5, 0..<5, ["\"My Other Game\""])
        check("\"hea\"+1", at: 4, 0..<5, ["\"health\""])
        check("program!", 8..<8, ["main", "alias", "start"])
        check("program!st", 8..<10, ["start"])
        check("program!st", at: 8, 8..<10, ["main", "alias", "start"])
        check("program!\"st", 8..<11, ["\"start\""])
        check("\"My Game\".__", 10..<12, ["__DATA", "__TEXT"])
        check("program!__", 8..<10, [])
    }

    func testTheBestTwentySuggestions() {
        let names = Names()
        names.own = (10..<50).map { ("item\($0)", $0) }
        XCTAssertEqual(suggested("item", names)?.1, (10..<30).map { "item\($0)" })
        names.own = [("evil\u{202E}", 1), ("evil\u{1F469}\u{200D}\u{1F680}", 2)]
        names.symbols = []
        let rows = AddressText("evi").suggestions(at: 3, with: names)?.rows
        XCTAssertEqual(rows?.map(\.shown), ["\"evil\u{1F469}\\u{200D}\u{1F680}\""], "what cannot be typed is not offered")
    }

    // MARK: Words

    func testTheSentences() {
        func said(_ text: String, _ names: Names = Names(), takes: AddressText.Takes = .address) -> String {
            AddressWords.sentence(outcome(text, names, takes: takes), locale: english)
        }
        let loading = Names()
        loading.loadingNames = ["later"]
        let rows: [(String, String)] = [
            (said("10+10"), "This is the address 20."), (said("1..2", takes: .range), "From 1 up to 2."),
            (said("2..1", takes: .range), "The end must come after the start."), (said("zzz"), "Nothing is called “zzz”."),
            (said("hralth"), "Nothing is called “hralth”. Did you mean “health”?"), (said("twin"), "2 places are called “twin”. Choose one."),
            (said("[10]"), "Bracket 1 cannot be read: there is no pointer at 10."), (said("later", loading), "Still loading what this needs."),
            (said("8-9"), "This is below zero, so it is no address."), (said("FFFFFFFFFFFFFFFF+1"), "This is past the last possible address."),
            (said("sp"), "Registers can be read only while the program is stopped."), (said(""), "Type an address."),
            (said("My Game"), "A sign is missing here. A name with blanks goes in quotes. Did you mean \"My Game\"?"),
            (said(String(repeating: "0", count: 1_025)), "The text can have 1,024 characters at most."),
            (AddressWords.taken(AddressFix(range: 0..<3, text: "\"add\"")), "Taken as a number. For the name, type \"add\"."),
            (AddressWords.name("a\u{202E}b"), "“a\\u{202E}b”"), (AddressWords.name(String(repeating: "m", count: 49)).count.description, "50"),
        ]
        for (text, expected) in rows { XCTAssertEqual(text, expected) }
        let reasons: [AddressMistake.Reason] = [
            .tooLong(limit: 1), .tooDeep(limit: 1), .tooManyParts(limit: 1), .hiddenSign, .openQuote, .emptyQuotes, .valueMissing, .plusFirst, .openBracket,
            .strayBracket, .signMissing, .unfinishedNumber, .notDecimal, .noSuchSign, .rangeNotHere, .registerMissing,
        ]
        let all = reasons.map { AddressWords.mistake($0, locale: english) }
        XCTAssertEqual(Set(all).count, reasons.count)
        for text in all + [AddressWords.hint] { XCTAssertTrue(text.hasSuffix("."), text) }
        XCTAssertEqual(AddressWords.path(.notAPath(0..<1), locale: english), "A pointer path has one module or number at its start, and only offsets after it.")
        XCTAssertFalse("\(AddressText("secret"))".contains("secret"), "never in a log")
    }
}
