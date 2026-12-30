import XCTest
@testable import ProcessMemoryCore

/// #3376: reading, the text column, copied text and pasted text of the byte view.
final class ByteViewCopyTests: XCTestCase {
    private let us = Locale(identifier: "en_US"), de = Locale(identifier: "de_DE")

    private func signs(_ bytes: [UInt8?], _ code: ByteCode, at start: UInt64 = 0x1000) -> [String] {
        let seen = SeenBytes(start: start, bytes: bytes)
        return bytes.indices.map { code.sign(at: start + UInt64($0), in: seen).shown }
    }

    // MARK: Reading

    func testABadPageCostsThatPageOnly() throws {
        let page = UInt64(FakeTarget.page), target = FakeTarget([(0x10000, [UInt8](repeating: 7, count: 3 * FakeTarget.page))])
        target.spoil(page: 0x10000 + page)
        for isShort in [false, true] {
            target.isShort = isShort
            let seen = try SeenBytes(reading: (0x10000 + page - 2)...(0x10000 + 2 * page + 1), of: target)
            XCTAssertEqual(seen.bytes.count, FakeTarget.page + 4)
            XCTAssertEqual(Array(seen.bytes.prefix(3)), [7, 7, nil])
            XCTAssertEqual(Array(seen.bytes.suffix(3)), [nil, 7, 7])
            XCTAssertEqual(seen.bytes.filter { $0 == nil }.count, FakeTarget.page)
        }
    }

    func testAnEndedProgramAndTheEndOfAllAddresses() throws {
        let target = FakeTarget(pages: 1)
        let top = try SeenBytes(reading: (UInt64.max - 9)...UInt64.max, of: FakeTarget([]))
        XCTAssertEqual(top.bytes, Array(repeating: nil, count: 10))
        XCTAssertEqual(top[.max], .hole)
        XCTAssertEqual(SeenBytes(start: .max - 1, bytes: [1, 2, 3]).bytes, [1, 2], "what no address has is left out")
        XCTAssertTrue(top.covers((UInt64.max - 3)...UInt64.max))
        XCTAssertFalse(top.covers((UInt64.max - 10)...UInt64.max))
        target.end()
        XCTAssertThrowsError(try SeenBytes(reading: 0x10000...0x10010, of: target)) { XCTAssertEqual($0 as? ReadFault, .targetGone) }
        XCTAssertEqual(try SeenBytes(reading: 0...UInt64.max, of: FakeTarget([])).bytes.count, SeenBytes.limit)
    }

    func testWhatAnAnswerLeftOutIsAHole() {
        let seen = SeenBytes(start: 0x1002, bytes: [1, nil, 3]).over(0x1000...0x1006)
        XCTAssertEqual(seen.start, 0x1000)
        XCTAssertEqual(seen.bytes, [nil, nil, 1, nil, 3, nil, nil])
        XCTAssertEqual(seen[0xFFF], .late)
        XCTAssertEqual(seen[0x1007], .late)
    }

    // MARK: Text column

    func testTheTextCodes() {
        XCTAssertEqual(signs([0x41, 0, 0x7F, 0x80, nil, 0x20], .ascii), ["A", ".", ".", ".", "?", " "])
        XCTAssertEqual(signs([0x80, 0xE9, 0x0A], .windowsLatin), ["\u{20AC}", "\u{E9}", "."])
        XCTAssertEqual(signs([0x80, 0x8E, 0x0A], .macRoman), ["\u{C4}", "\u{E9}", "."])
        XCTAssertEqual(signs([0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x99, 0x82, 0x41], .utf8), ["\u{E9}", "", "\u{20AC}", "", "", "\u{1F642}", "", "", "", "A"])
        // A lone rest, a too long form, half of a pair, a character that the end cuts.
        XCTAssertEqual(signs([0xA9, 0xC0, 0x80, 0xED, 0xA0, 0x80, 0xE2, 0x82], .utf8), Array(repeating: ".", count: 8))
        XCTAssertEqual(signs([0xC3, nil, 0xA9], .utf8), [".", "?", "."])
        XCTAssertEqual(signs([0x41, 0, 0x3D, 0xD8, 0x42, 0xDE, 0x42, 0xDE, 0x0A, 0], .utf16), ["A", "", "\u{1F642}", "", "", "", ".", ".", ".", ""])
        XCTAssertEqual(signs([0x61, 0xCC, 0x81], .utf8), ["a", "\u{25CC}\u{301}", ""], "an accent on its own gets a ring")
        XCTAssertEqual(signs([0x41, 0, 0x42], .utf16, at: 0x1001), [".", "\u{4200}", ""],
                       "a unit begins at an even address")
    }

    func testACharacterIsTheSameWhereverTheReadingBegins() {
        let bytes: [UInt8?] = "x\u{20AC}\u{1F642}y".utf8.map(Optional.some)
        let whole = SeenBytes(start: 0, bytes: bytes)
        for skip in 0..<bytes.count {
            let part = SeenBytes(start: UInt64(skip), bytes: Array(bytes.dropFirst(skip)))
            for place in skip + 3..<max(bytes.count, skip + 3) {
                XCTAssertEqual(ByteCode.utf8.sign(at: UInt64(place), in: part), ByteCode.utf8.sign(at: UInt64(place), in: whole))
            }
        }
        for code in ByteCode.allCases {
            let top = SeenBytes(start: .max - 1, bytes: [0xF0, 0x9F])
            XCTAssertNotEqual(code.sign(at: .max, in: top), .late)
        }
    }

    // MARK: Copy

    private func copy(_ range: ClosedRange<UInt64>, _ form: ByteCopy.Form, _ bytes: [UInt8?], _ way: ByteWay = .hex1, _ code: ByteCode = .ascii, locale: Locale? = nil) -> String {
        ByteCopy.text(range, as: form, code: code, layout: ByteLayout(span: 0x1000...0x10FF, way: way, length: 8), seen: SeenBytes(start: 0x1000, bytes: bytes), locale: locale ?? us)
    }

    func testTheThreeWaysToCopy() {
        let bytes: [UInt8?] = [0x41, 0x42, nil, 0, 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF]
        XCTAssertEqual(copy(0x1001...0x1009, .hex, bytes), "42 ?? 00 01 00 00 00\nFF FF")
        XCTAssertEqual(copy(0x1001...0x1009, .numbers, bytes), "42 ?? 00 01 00 00 00\nFF FF")
        XCTAssertEqual(copy(0x1000...0x100B, .numbers, bytes, .signed4), "??\t1\n-1")
        XCTAssertEqual(copy(0x1000...0x100B, .hex, bytes, .signed4), "41 42 ?? 00 01 00 00 00\nFF FF FF FF")
        XCTAssertEqual(copy(0x1000...0x1004, .text, bytes), "AB?..")
        XCTAssertEqual(copy(0x1000...0x1002, .text, [0x61, 0xCC, 0x81], .hex1, .utf8), "a\u{301}", "the accent joins its letter")
        XCTAssertEqual(copy(0x10F0...0x10FF, .hex, bytes), Array(repeating: "?? ?? ?? ?? ?? ?? ?? ??", count: 2).joined(separator: "\n"), "never a zero for what was not read")
    }

    func testACopyAtTheTopOfAllAddresses() {
        let layout = ByteLayout(span: 0...UInt64.max, way: .unsigned2), seen = SeenBytes(start: .max - 3, bytes: [1, 0, 2, 0])
        for form in ByteCopy.Form.allCases {
            let text = ByteCopy.text((UInt64.max - 3)...UInt64.max, as: form, code: .utf16, layout: layout, seen: seen, locale: us)
            XCTAssertEqual(text, form == .hex ? "01 00 02 00" : form == .numbers ? "1\t2" : "..")
        }
    }

    // MARK: Paste

    func testWhatIsCopiedCanBeReadBack() throws {
        var random = SystemRandomNumberGenerator()
        for way in ByteWay.allCases {
            for locale in [us, de] {
                var bytes: [UInt8?] = (0..<240).map { _ in UInt8.random(in: 0...255, using: &random) }
                for place in 16..<24 { bytes[place] = nil }
                bytes += [0, 0, 0x80, 0x7F, 1, 0, 0x80, 0x7F, 0, 0, 0, 0, 0, 0, 0, 0x80] as [UInt8?]
                XCTAssertEqual(try ByteCopy.bytes(numbers: copy(0x1000...0x10FF, .numbers, bytes, way, locale: locale), way: way, locale: locale), bytes, "\(way)")
                XCTAssertEqual(try ByteCopy.bytes(hex: copy(0x1000...0x10FF, .hex, bytes, way)), bytes)
            }
        }
        for code in ByteCode.allCases {
            let bytes = try XCTUnwrap(ByteCopy.bytes(text: "Ab~1", code: code)), padded = bytes.map { Optional($0) }
            XCTAssertEqual(copy(0x1000...(0x1000 + UInt64(bytes.count) - 1), .text, padded, .hex1, code), "Ab~1")
            XCTAssertEqual(ByteCopy.bytes(text: "\u{4E2D}", code: code) == nil, [.ascii, .windowsLatin, .macRoman].contains(code))
        }
    }

    func testPastedHexInTheFormsPeopleHave() throws {
        XCTAssertEqual(try ByteCopy.bytes(hex: " 0x7F 45,".replacingOccurrences(of: ",", with: "\n")), [0x7F, 0x45])
        XCTAssertEqual(try ByteCopy.bytes(hex: "7f454C46 ??0A 5"), [0x7F, 0x45, 0x4C, 0x46, nil, 0x0A, 5])
        for (text, fault) in [("", .empty), (" \n", .empty), ("41 4G", .word(2)), ("414", .word(1)), ("41 ?5", .word(2)), ("0x", .word(1)), ("\u{FF11}\u{FF11}", .word(1))] as [(String, BytePasteFault)] {
            XCTAssertThrowsError(try ByteCopy.bytes(hex: text), text) { XCTAssertEqual($0 as? BytePasteFault, fault, text) }
        }
        for (text, way, fault) in [("1 300", .unsigned1, .word(2)), ("1.5", .signed4, .word(1)), ("NaN x", .float, .word(2)), ("", .double, .empty), ("-1", .hex1, .word(1))] as [(String, ByteWay, BytePasteFault)] {
            XCTAssertThrowsError(try ByteCopy.bytes(numbers: text, way: way, locale: us), text) { XCTAssertEqual($0 as? BytePasteFault, fault, text) }
        }
        XCTAssertEqual(try ByteCopy.bytes(numbers: "NaN 0x7F800001 1", way: .float, locale: us), [1, 0, 0x80, 0x7F, 0, 0, 0x80, 0x3F])
        let much = String(repeating: "0", count: 2 * SeenBytes.limit)
        XCTAssertEqual(try ByteCopy.bytes(hex: much).count, SeenBytes.limit)
        XCTAssertThrowsError(try ByteCopy.bytes(hex: much + "00")) { XCTAssertEqual($0 as? BytePasteFault, .tooLong) }
    }
}
