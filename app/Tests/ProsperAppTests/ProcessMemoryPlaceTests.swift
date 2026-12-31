import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3165: an address as text, and the list of libraries it is worked out against. Made-up libraries only.
final class ProcessMemoryPlaceTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private static let base: UInt64 = 0x1_0000_0000

    /// Each 0x1000 long, 0x10000 apart, in this order from `base` on. The first is the program.
    private static let paths = [
        "/Users/example/Games/My Game", "/usr/lib/libfoo.dylib", "/A/Tools/libbar.dylib", "/B/Tools/libbar.dylib",
        "/usr/lib/cafe", "/usr/lib/dead", "/x/a+b.dylib", "/x/quo\"te", "/x/", "/x/with blank", "/x/\u{416}\u{443}\u{43A}.dylib",
        "/x/program", "/usr/lib/twin", "/opt/usr/lib/twin", "/x/#12", "/x/0x", "/x/0xlib", "/x/\u{301}mark", "/x/\u{2212}m",
        "/x/\"", "/x/a[1]*2", "/x/10/2", "/x/e\u{301}cran", "/x/foo-bar.dylib", "bare", "/x/\u{1F3AE}", "/x/a\r\n\"b",
    ]

    private static func entry(_ path: String, _ at: Int, isProgram: Bool = false) -> PlaceEntry {
        PlaceEntry(name: PlaceLibraries.lastPart(path), path: path, start: base + UInt64(at) * 0x10000, size: 0x1000,
                   isProgram: isProgram)
    }

    private let libraries = PlaceLibraries(paths.enumerated().map { entry($1, $0, isProgram: $0 == 0) }, number: 1)

    private func distance(_ value: Int64) -> PlaceDistance { PlaceDistance(value) }

    private func refusal(_ text: String, _ libraries: PlaceLibraries?, known: Set<PlaceLibrary> = [],
                         hasParent: Bool = true) -> PlaceRefusal? {
        do throws(PlaceRefusal) {
            _ = try PlaceReader(libraries: libraries, known: known, hasParent: hasParent).read(text)
            return nil
        } catch { return error }
    }

    // MARK: Text to place

    func testWhatIsTaken() throws {
        let foo = PlaceLibrary.named("libfoo.dylib")
        let rows: [(String, KeptPlace?)] = [
            ("1A2B", .address(0x1A2B)), (" 0x1a2b ", .address(0x1A2B)), ("0X10", .address(16)), ("10", .address(16)),
            ("#10", .address(10)), ("0", .address(0)), ("FFFFFFFFFFFFFFFF", .address(.max)),
            ("0000000000000000000001", .address(1)), ("#18446744073709551615", .address(.max)),
            ("10+8", .number(0x10, distance(8))), ("10 - 8 + #10", .number(0x10, distance(-8), added: distance(10))),
            ("FFFFFFFFFFFFFFFF + 1 - 1", .number(.max, distance(1), added: distance(-1))),
            ("libfoo.dylib", .library(foo, .zero)), ("libfoo.dylib+1A2B", .library(foo, distance(0x1A2B))),
            ("libfoo.dylib - 10", .library(foo, distance(-16))), ("libfoo.dylib\u{2212}10", .library(foo, distance(-16))),
            ("\"libfoo.dylib\"\t+\n10+1+2-4", .library(foo, distance(16), added: distance(-1))),
            ("lib/libfoo.dylib+1", .library(.named("lib/libfoo.dylib"), distance(1))),
            ("A/Tools/libbar.dylib", .library(.named("A/Tools/libbar.dylib"), .zero)),
            ("\"a+b.dylib\"+1", .library(.named("a+b.dylib"), distance(1))),
            ("\"quo\"\"te\"+1", .library(.named("quo\"te"), distance(1))), ("\"\"", .library(.named(""), .zero)),
            ("\"My Game\"+10", .library(.program, distance(16))),
            ("\"cafe\"+1", .library(.named("cafe"), distance(1))), ("0xlib", .library(.named("0xlib"), .zero)),
            ("+10", .afterParent(distance(16))), ("-10", .afterParent(distance(-16))),
            (" - 10 + 20 ", .afterParent(distance(-16), added: distance(32))), ("+0", .afterParent(.zero)),
        ]
        for (text, wanted) in rows {
            XCTAssertNotNil(wanted, text)
            XCTAssertEqual(try PlaceReader(libraries: libraries).read(text), wanted.map { PlaceRead(place: $0, quoted: nil) }, text)
        }
        // A number (or the word for the program) wins over a library of that name, and the answer says how to get it.
        for (text, place, quoted) in [("cafe", KeptPlace.address(0xCAFE), "\"cafe\""),
                                      ("dead-1", try XCTUnwrap(.number(0xDEAD, distance(-1))), "\"dead\""),
                                      ("program+10", .library(.program, distance(16)), "\"program\"")] {
            let read = try PlaceReader(libraries: libraries).read(text)
            XCTAssertEqual(read, PlaceRead(place: place, quoted: quoted), text)
            XCTAssertEqual(try PlaceReader(libraries: libraries).read(quoted).place.base,
                           .library(.named(String(quoted.dropFirst().dropLast()))), text)
        }
    }

    func testWhatIsRefusedWhereAndWhatIsOffered() {
        let rows: [(String, PlaceRefusal.Reason, Range<Int>, String?)] = [
            ("", .empty, 0..<0, nil), ("  ", .empty, 0..<2, nil), ("10+", .unfinished, 3..<3, nil), ("+", .unfinished, 1..<1, nil),
            ("0x", .unfinished, 0..<2, nil), ("10+#", .unfinished, 3..<4, nil), ("#1F", .notDecimal, 0..<3, nil),
            ("10 20", .signMissing, 3..<3, nil), ("+10 20", .signMissing, 4..<4, nil), ("10+-5", .notANumber, 3..<4, nil),
            ("10+xyz", .notANumber, 3..<6, nil), ("10+libfoo.dylib", .nameNotFirst, 3..<15, nil),
            ("10+\"a\"", .nameNotFirst, 3..<6, nil), ("10+program", .nameNotFirst, 3..<10, nil),
            ("10*2", .notHere, 2..<3, nil), ("12/2", .notHere, 0..<4, nil), ("10+8/2", .notHere, 3..<6, nil),
            ("[10]+8", .notHere, 0..<1, nil), ("\"libfoo", .openQuote, 0..<7, nil), ("\"a\"\"", .openQuote, 0..<4, nil),
            ("libbar.dylib+1", .severalLibraries, 0..<12, nil), ("Tools/libbar.dylib", .severalLibraries, 0..<18, nil),
            ("libfo.dylib+10", .unknownName, 0..<11, "libfoo.dylib"), (" LIBFOO.dylib", .unknownName, 1..<13, "libfoo.dylib"),
            ("+1-prgram", .notANumber, 3..<9, nil), ("prgram+1", .unknownName, 0..<6, nil),
            ("\"wth blank\"", .unknownName, 0..<11, "\"with blank\""), ("libbaz.dylib", .unknownName, 0..<12, nil),
            ("nothing-like-it", .unknownName, 0..<7, nil), ("\u{1F3AE}\u{1F3AE}+1", .unknownName, 0..<4, nil),
            ("My Game+10", .unknownName, 0..<7, "\"My Game\""), ("foo-bar.dylib+10", .unknownName, 0..<13, "\"foo-bar.dylib\""),
            (" a+b.dylib", .notANumber, 1..<10, "\"a+b.dylib\""), ("a[1]*2+4", .notHere, 0..<6, "\"a[1]*2\""),
            ("10000000000000000", .pastEnd, 0..<17, nil), ("FFFFFFFFFFFFFFFF+1", .pastEnd, 0..<18, nil),
            ("1-2", .pastEnd, 0..<3, nil), ("+FFFFFFFFFFFFFFFF+FFFFFFFFFFFFFFFF+1", .pastEnd, 0..<36, nil),
            (String(repeating: "1", count: 8_193), .tooLong(limit: 8_192), 0..<8_193, nil),
            ("1" + String(repeating: "+1", count: 17), .tooManyTerms(limit: 16), 34..<35, nil),
        ]
        for (text, reason, range, suggestion) in rows {
            XCTAssertEqual(refusal(text, libraries), PlaceRefusal(reason: reason, range: range, suggestion: suggestion),
                           String(text.prefix(40)))
        }
        // What is offered is taken.
        for text in rows.compactMap(\.3) { XCTAssertNil(refusal(text, libraries), text) }
        let alone = PlaceLibraries([Self.entry("/x/Game", 0, isProgram: true)], number: 1)
        XCTAssertEqual(refusal("prgram+1", alone)?.suggestion, "program", "no library of that name beside it")
        XCTAssertNil(refusal("1" + String(repeating: "+1", count: 16), nil))
        XCTAssertEqual(refusal("+10", libraries, hasParent: false)?.reason, .noParent)
        XCTAssertEqual(refusal("libfoo.dylib", nil)?.reason, .unknownName)
        XCTAssertNil(refusal("libgone.dylib+10", libraries, known: [.named("libgone.dylib")]))
    }

    func testDistances() throws {
        for (text, wanted) in [("10", 16), ("+10", 16), ("-10+4", -12), ("#16", 16), ("10-20", nil), ("0", 0)] as [(String, Int64?)] {
            XCTAssertEqual(try? PlaceReader.distance(text), wanted.map { distance($0) }, text)
        }
        XCTAssertThrowsError(try PlaceReader.distance("program"))
        XCTAssertThrowsError(try PlaceReader.distance("+FFFFFFFFFFFFFFFF+1"))
        XCTAssertNil(PlaceDistance(exactly: Int128(UInt64.max) + 1))
    }

    // MARK: Place to text

    func testEveryPlaceIsTheSameAgainAfterItsTextIsTyped() throws {
        var random = KeptSeed(state: 3165), places: [KeptPlace] = []
        let ends: [Int128] = [0, 1, -1, Int128(UInt64.max), -Int128(UInt64.max), 0xCAFE, -0x10]
        func any() throws -> PlaceDistance {
            let value = ends.randomElement(using: &random) ?? 0
            return try XCTUnwrap(PlaceDistance(exactly: value))
        }
        let names = Self.paths + Self.paths.map(PlaceLibraries.lastPart) + ["gone", "FFFFFFFFFFFFFFFFFF", "\u{201C}x\u{201D}", "0d10"]
        for round in 0..<600 {
            let offset = try any(), added = try any()
            switch round % 4 {
            case 0: places += [KeptPlace.number(UInt64.random(in: 0 ... .max, using: &random), offset, added: added)].compactMap { $0 }
            case 1: places.append(.afterParent(offset, added: added))
            case 2: places.append(.library(.program, offset, added: added))
            default: places.append(.library(.named(names[round / 4 % names.count]), offset, added: added))
            }
        }
        XCTAssertGreaterThan(places.count, 480)
        for place in places {
            let text = PlaceText.whole(place)
            var known: Set<PlaceLibrary> = []
            if case .library(let library) = place.base { known = [library] }
            // Whatever is loaded.
            for loaded in [libraries, nil] {
                XCTAssertEqual(try PlaceReader(libraries: loaded, known: known).read(text).place, place, text)
            }
        }
    }

    func testAnAddressInALibraryBecomesTheShortestTextThatMeansIt() throws {
        let wanted = ["program", "libfoo.dylib", "A/Tools/libbar.dylib", "B/Tools/libbar.dylib", "\"cafe\"", "\"dead\"",
                      "\"a+b.dylib\"", "\"quo\"\"te\"", "\"\"", "\"with blank\"", "\u{416}\u{443}\u{43A}.dylib", "\"program\"",
                      "/usr/lib/twin", "opt/usr/lib/twin", "\"#12\"", "\"0x\"", "0xlib", "\"\u{301}mark\"", "\"\u{2212}m\"",
                      "\"\"\"\"", "\"a[1]*2\"", "\"2\"", "\"e\u{301}cran\"", "\"foo-bar.dylib\"", "bare", "\"\u{1F3AE}\"",
                      "\"a\r\n\"\"b\""]
        XCTAssertEqual(wanted.count, Self.paths.count)
        for (at, name) in wanted.enumerated() {
            let start = Self.base + UInt64(at) * 0x10000
            for (offset, end) in [(0, ""), (0xABC, "+ABC"), (0xFFF, "+FFF")] as [(UInt64, String)] {
                let place = libraries.place(of: start + offset)
                XCTAssertEqual(PlaceText.whole(place), name + end)
                XCTAssertEqual(place.workedOut(in: libraries, parent: nil), .at(start + offset), name)
                XCTAssertEqual(try PlaceReader(libraries: libraries).read(name + end).place, place, "typed without knowing the row")
            }
            XCTAssertEqual(libraries.place(of: start + 0x1000), .address(start + 0x1000), "just behind it")
        }
        XCTAssertEqual(libraries.place(of: 5), .address(5))
        XCTAssertEqual(libraries.path(of: .program), "/Users/example/Games/My Game")
        XCTAssertNil(libraries.path(of: .named("libbar.dylib")))
        // The same file twice, or two programs: no text tells them apart.
        let same = PlaceLibraries([Self.entry("/x/a", 0), Self.entry("/x/a", 1), Self.entry("/x/p", 2, isProgram: true),
                                   Self.entry("/x/q", 3, isProgram: true)], number: 1)
        for at in 0..<4 {
            let address = Self.base + UInt64(at) * 0x10000 + 4
            XCTAssertEqual(same.place(of: address), .address(address))
        }
        XCTAssertEqual(KeptPlace.library(.program, .zero).workedOut(in: same, parent: nil), .nowhere(.severalLibraries))
        let long = PlaceLibraries([Self.entry("/x/" + String(repeating: "n", count: 9_000), 0)], number: 1)
        XCTAssertEqual(long.place(of: Self.base), .address(Self.base), "its text could not be typed")
    }

    /// #3400: a library is called what its maker likes.
    func testNoNameIsShownAsItCame() {
        let name = "evil\u{202E}\u{7}\n.dylib", place = KeptPlace.library(.named(name), .zero)
        for text in [PlaceText.short(place), PlaceWords.spoken(place), PlaceWords.suggestion(name), PlaceWords.quoted(name)] {
            XCTAssertTrue(text.contains("evil.dylib"), text)
            XCTAssertFalse(text.unicodeScalars.contains { $0.value == 0x202E || $0.value < 0x20 }, text)
        }
        XCTAssertEqual(PlaceText.whole(place), "\"\(name)\"", "it is typed as it is")
    }

    func testTheShortTextNeverReadsAsAnotherPlace() {
        let long = "libAVeryLongNameThatNobodyCanReadInAColumn.dylib"
        for (place, wanted) in [
            (KeptPlace.address(0xAB), "AB"), (.library(.program, distance(-1)), "program-1"), (.afterParent(.zero), "+0"),
            (.library(.named("A/Tools/libbar.dylib"), distance(16)), "\u{2026}/libbar.dylib+10"),
            (.library(.named(long), distance(16), added: distance(4)), "libAVeryLongNa\u{2026}AColumn.dylib+10+4"),
            (.library(.named("with blank"), .zero), "\"with blank\""),
            (.library(.named("x/lib\u{202E}bar\u{7}.dylib"), distance(16)), "\u{2026}/libbar.dylib\u{2026}+10"),
        ] as [(KeptPlace, String)] {
            let text = PlaceText.short(place)
            XCTAssertEqual(text, wanted)
            if text != PlaceText.whole(place) { XCTAssertEqual(refusal(text, libraries)?.reason, .unknownName, text) }
        }
    }

    // MARK: Libraries

    func testOverlapsEmptyOnesAndTheEndOfTheAddresses() {
        let max = UInt64.max
        func at(_ name: String, _ start: UInt64, _ size: UInt64) -> PlaceEntry {
            PlaceEntry(name: name, path: "/x/" + name, start: start, size: size)
        }
        let entries = [at("wide", 0, 1_000), at("in", 100, 50), at("deep", 110, 10), at("none", 120, 0), at("over", 900, 300),
                       at("twin1", 2_000, 10), at("twin2", 2_000, 20), at("end", max - 9, 500), at("last", max, 1)]
        let list = PlaceLibraries(entries, number: 1)
        for (address, wanted) in [(0, "wide"), (99, "wide"), (100, "in"), (110, "deep"), (119, "deep"), (120, "in"), (149, "in"),
                                  (150, "wide"), (899, "wide"), (900, "over"), (1_199, "over"), (1_200, nil), (1_999, nil),
                                  (2_000, "twin1"), (2_009, "twin1"), (2_010, "twin2"), (2_020, nil), (max - 10, nil),
                                  (max - 9, "end"), (max - 1, "end"), (max, "last")] as [(UInt64, String?)] {
            XCTAssertEqual(list.entry(at: address)?.name, wanted, "\(address)")
        }
        XCTAssertEqual(KeptPlace.library(.named("none"), distance(4)).workedOut(in: list, parent: nil), .at(124), "by name")
        XCTAssertNil(PlaceLibraries([], number: 0).entry(at: 0))

        // Against looking at every entry.
        var random = KeptSeed(state: 600)
        for _ in 0..<60 {
            let some = (0..<12).map { at("\($0)", UInt64.random(in: 0..<200, using: &random), UInt64.random(in: 0..<60, using: &random)) }
            let list = PlaceLibraries(some, number: 1)
            for address in UInt64(0)..<270 {
                let holding = some.filter { $0.start <= address && address - $0.start < $0.size }
                let start = holding.map(\.start).max()
                XCTAssertEqual(list.entry(at: address), holding.first { $0.start == start })
            }
        }
    }

    // MARK: Words

    func testWords() {
        let reasons: [PlaceRefusal.Reason] = [
            .empty, .tooLong(limit: 8_192), .tooManyTerms(limit: 16), .unfinished, .openQuote, .unknownName, .severalLibraries,
            .nameNotFirst, .notHere, .signMissing, .notANumber, .notDecimal, .pastEnd, .noParent,
        ]
        for texts in [reasons.map { PlaceWords.refusal($0, locale: english) }, PlaceFault.allCases.map(PlaceWords.fault)] {
            XCTAssertEqual(Set(texts).count, texts.count)
            for text in texts { XCTAssertTrue(text.hasSuffix(".") && text.count < 90, text) }
        }
        XCTAssertTrue(PlaceWords.refusal(.tooLong(limit: 8_192), locale: Locale(identifier: "de_DE")).contains("8.192"))
        XCTAssertTrue(PlaceWords.hint.contains("#4096"), "how to type a decimal number")
        for (place, wanted) in [
            (.address(0xAB), "AB"), (.library(.program, distance(16)), "the program plus 10"),
            (.library(.named("A/x.dylib"), distance(-16), added: distance(1)), "x.dylib minus 10 plus 1"),
            (.afterParent(distance(16)), "10 after the row above"), (.afterParent(distance(-1)), "1 before the row above"),
            (.library(.named(""), .zero), "library without a name"),
        ] as [(KeptPlace, String)] { XCTAssertEqual(PlaceWords.spoken(place), wanted) }
    }

    func testNoReasonCarriesANameAPathOrAnAddress() throws {
        let secret = PlaceLibraries([Self.entry("/Users/example/secret.dylib", 0)], number: 1)
        let refused = try XCTUnwrap(refusal("secrt.dylib+ABCDEF", secret))
        XCTAssertEqual(refused.suggestion, "secret.dylib")
        let said = ["\(refused)", String(reflecting: refused), refused.localizedDescription, "\(secret)", String(reflecting: secret),
                    PlaceWords.refusal(refused.reason, locale: english)].joined(separator: " ")
        for word in ["secr", "example", "ABCDEF", "4294967296", "100000000"] { XCTAssertFalse(said.contains(word), word) }
    }
}
