import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3385: the search for a text in both forms and for bytes with gaps, first and next, on made-up memory.
final class ProcessMemoryPatternTests: XCTestCase {
    private static let start: UInt64 = 0x10000
    private static let page = UInt64(FakeTarget.page)

    private func utf16(_ text: String) -> [UInt8] {
        text.utf16.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }

    private func put(_ bytes: [UInt8], _ target: FakeTarget, at address: UInt64) {
        for (index, byte) in bytes.enumerated() { target.put(byte, at: address + UInt64(index)) }
    }

    private func places(_ session: ScanSession) throws -> [ScanPlace] {
        try session.result?.places(from: 0, limit: .max) ?? []
    }

    /// Where the pattern lies in these bytes.
    private func found(_ pattern: ScanPattern, _ bytes: [UInt8]) -> [Int] {
        var result: [Int] = []
        bytes.withUnsafeBytes { pattern.find(in: $0, 0..<bytes.count, starts: bytes.count) { result.append($0) } }
        return result
    }

    private func refusal(_ text: String) -> PatternRefusal? {
        do throws(PatternRefusal) { _ = try ScanPattern.bytes(text); return nil } catch { return error }
    }

    // MARK: Text

    func testATextIsFoundInBothFormsAndEachHitSaysWhich() throws {
        let target = FakeTarget(pages: 2), session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        let text = "Zoë 漢😀", one = Self.start + 7, two = Self.start + 101
        put(utf16(text), target, at: one)
        put(Array(text.utf8), target, at: two)
        XCTAssertEqual(try first(session, ScanRule(.exact, searchText: text)), .done)
        XCTAssertEqual(try places(session), [ScanPlace(address: one, bytes: utf16(text), form: .utf16),
                                             ScanPlace(address: two, bytes: Array(text.utf8), form: .utf8)])
        XCTAssertEqual(session.result?.subject, .text)
        XCTAssertEqual(try places(session).map { ScanWords.text($0) }, [text, text])
    }

    func testPlainLettersAreFoundOnceForEachForm() throws {
        let target = FakeTarget(pages: 1)
        // "a" and a zero: the one-byte form and the two-byte form begin at the same place.
        target.put(UInt8(ascii: "a"), at: Self.start + 9)
        for ignoresCase in [false, true] {
            let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
            XCTAssertEqual(try first(session, ScanRule(.exact, searchText: "a", ignoresCase: ignoresCase)), .done)
            XCTAssertEqual(try places(session), [ScanPlace(address: Self.start + 9, bytes: [0x61], form: .utf8),
                                                 ScanPlace(address: Self.start + 9, bytes: [0x61, 0], form: .utf16)])
            XCTAssertEqual(try session.result?.places(from: 1, limit: 5).map(\.form), [.utf16])
        }
    }

    func testSmallAndCapitalLetters() throws {
        let rows: [(typed: String, there: String, isSame: Bool)] = [
            ("hello", "HeLLo", true), ("HELLO 1", "hello 1", true), ("hello", "hellp", false), ("a[", "A{", false),
            ("ёлка", "ЁЛКА", true), ("Größe", "GRÖßE", true), ("straße", "STRASSE", false), ("Σ", "σ", true), ("ÿ", "Ÿ", true),
            ("i", "I", true), ("i", "İ", false), ("é", "e\u{301}", false), ("ǅ", "ǅ", true), ("ǅ", "ǆ", true), ("ǅ", "Ǆ", true),
        ]
        for form in TextForm.allCases {
            for (typed, there, isSame) in rows {
                let bytes = [1] + there.unicodeScalars.flatMap(form.bytes) + [1]
                XCTAssertEqual(found(try .text(typed, form, ignoresCase: true), bytes), isSame ? [1] : [], "\(typed) \(there) \(form)")
                XCTAssertEqual(found(try .text(typed, form, ignoresCase: false), bytes), typed == there && isSame ? [1] : [], typed)
            }
        }
        // The small letter needs fewer bytes: left out there, found where both have two.
        XCTAssertEqual(found(try .text("\u{212A}", .utf8, ignoresCase: true), Array("k".utf8)), [])
        XCTAssertEqual(found(try .text("\u{212A}", .utf16, ignoresCase: true), utf16("k")), [0])
    }

    func testTextRefusals() {
        func refusal(_ text: String) -> PatternRefusal? {
            do throws(PatternRefusal) { _ = try ScanRule(.exact, searchText: text); return nil } catch { return error }
        }
        XCTAssertEqual(refusal(""), .empty)
        XCTAssertNil(refusal(" "), "a space is a text")
        let most = String(repeating: "😀", count: 256)
        XCTAssertNil(refusal(most))
        XCTAssertEqual(refusal(most + "a"), .tooLong(limit: 256))
        XCTAssertEqual(try ScanPattern.text(most, .utf8, ignoresCase: true).count, ScanPattern.mostBytes)
        XCTAssertEqual(try ScanPattern.text(most, .utf16, ignoresCase: true).count, ScanPattern.mostBytes)
    }

    // MARK: Byte patterns

    func testWhatIsWrongAndWhere() {
        let rows: [(String, PatternRefusal?)] = [
            ("48 8B ?? 05", nil), ("488b??05", nil), ("4? ?B", nil), ("*48*", nil), ("  48\t8B ", nil), ("48 ? 05", nil),
            ("", .empty), ("  ", .empty), ("4G", .notHex("G", at: 2)), ("48 0x8B", .notHex("x", at: 5)), ("48, 8B", .notHex(",", at: 3)),
            ("٤٤", .notHex("٤", at: 1)), ("4", .halfByte(at: 1)), ("48 8 05", .halfByte(at: 4)), ("488", .halfByte(at: 3)),
            ("48?", .halfByte(at: 3)), ("4*", .halfByte(at: 1)), ("?*", .halfByte(at: 1)), ("??", .onlyGaps), ("* ? ????", .onlyGaps),
            (String(repeating: "4 ", count: 1), .halfByte(at: 1)),
            (String(repeating: "48", count: 256), nil), (String(repeating: "48", count: 257), .tooLong(limit: 256)),
            (String(repeating: "* ", count: 257), .tooLong(limit: 256)),
        ]
        for (text, wanted) in rows { XCTAssertEqual(refusal(text), wanted, "\"\(text.prefix(20))\"") }
    }

    func testPatternsAgainstASlowModel() throws {
        var seed: UInt64 = 3385
        func random(_ below: Int) -> Int {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            return Int(seed % UInt64(below))
        }
        // Few values, so patterns are met often and lie over each other.
        let values: [UInt8] = [0, 0x48, 0x4B, 0x8B, 0xFF], bytes = (0..<3000).map { _ in values[random(values.count)] }
        let halves = ["0", "4", "8", "B", "F", "?", "?"]
        var hits = 0, tried = 0
        for _ in 0..<400 {
            let typed = (0..<1 + random(4)).map { _ in halves[random(7)] + halves[random(7)] }
            guard typed.contains(where: { $0 != "??" }) else { continue }
            let expected = (0...bytes.count - typed.count).filter { place in
                typed.enumerated().allSatisfy { index, byte in
                    zip(byte, String(format: "%02X", bytes[place + index])).allSatisfy { $0 == "?" || $0 == $1 }
                }
            }
            XCTAssertEqual(found(try .bytes(typed.joined(separator: random(2) == 0 ? " " : "")), bytes), expected, "\(typed)")
            (hits, tried) = (hits + expected.count, tried + 1)
        }
        XCTAssertGreaterThan(tried, 300)
        XCTAssertGreaterThan(hits, 1000)
    }

    // MARK: Borders

    func testWhatLiesOverABorderIsFoundOnce() throws {
        // Two regions that touch; the border of two pieces lies in the first.
        let text = "Border", border = Self.start + 4 * Self.page, second = Self.start + 5 * Self.page
        func zeros(_ pages: Int) -> [UInt8] { [UInt8](repeating: 0, count: pages * FakeTarget.page) }
        for edge in [border, second] {
            for (form, bytes) in [(TextForm.utf8, Array(text.utf8)), (.utf16, utf16(text))] {
                for back in 0...UInt64(bytes.count) {
                    let target = FakeTarget([(Self.start, zeros(5)), (second, zeros(4))])
                    for (index, byte) in bytes.enumerated() { target.put(byte, at: edge - back + UInt64(index)) }
                    let session = ScanSession(memory: target, settings: scanSettings(tempDir(), workers: 2))
                    XCTAssertEqual(try first(session, ScanRule(.exact, searchText: text)), .done)
                    XCTAssertEqual(try places(session), [ScanPlace(address: edge - back, bytes: bytes, form: form)], "\(back) bytes before")
                    XCTAssertEqual(try next(session, ScanRule(.same, searchText: "")), .done)
                    XCTAssertEqual(try places(session).map(\.address), [edge - back])
                }
            }
        }
    }

    func testTheNextPieceCountsWhatStartsInIt() throws {
        // More is read than the piece itself: what starts there is not its own.
        let pattern = try ScanPattern.bytes("09 08"), bytes: [UInt8] = [9, 8, 9, 8, 9, 8]
        var found: [Int] = []
        bytes.withUnsafeBytes { pattern.find(in: $0, 0..<6, starts: 4) { found.append($0) } }
        guard found == [0, 2] else { return XCTFail("\(found)") }
        // Three hits, the last right behind the border of two small pieces.
        let target = FakeTarget(pages: 1), border = Self.start + 64
        for place in [border - 6, border - 3, border] { put([9, 8, 7], target, at: place) }
        var settings = scanSettings(tempDir())
        settings.pieceSize = 64
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, ScanRule(.exact, searchBytes: "09 ?8 07")), .done)
        XCTAssertEqual(try places(session).map(\.address), [border - 6, border - 3, border])
    }

    func testATextLongerThanSeveralPieces() throws {
        let target = FakeTarget(pages: 1), long = (0..<256).map { UInt8(truncatingIfNeeded: $0 * 7 + 1) }
        put(long, target, at: Self.start + 61)
        var settings = scanSettings(tempDir(), workers: 3)
        settings.pieceSize = 64
        let session = ScanSession(memory: target, settings: settings)
        XCTAssertEqual(try first(session, ScanRule(.exact, searchBytes: long.map { String(format: "%02X", $0) }.joined())), .done)
        XCTAssertEqual(try places(session), [ScanPlace(address: Self.start + 61, bytes: long)])
    }

    func testRegionsWithRoomBetweenThemAndTheEndOfAllAddresses() throws {
        let page = FakeTarget.page, zeros = [UInt8](repeating: 0, count: page - 2)
        let apart = FakeTarget([(Self.start, zeros + [1, 2]), (Self.start + 2 * Self.page, [3, 4] + zeros)])
        let session = ScanSession(memory: apart, settings: scanSettings(tempDir()))
        XCTAssertEqual(try first(session, ScanRule(.exact, searchBytes: "01 02 03 04")), .done)
        XCTAssertEqual(session.result?.count, 0)
        // The last bytes there are; the next search is for a longer text than fits behind them.
        let last = UInt64.max - Self.page + 1
        let top = FakeTarget([(last, [UInt8](repeating: 0, count: page - 4) + Array("end".utf8))])
        let high = ScanSession(memory: top, settings: scanSettings(tempDir()))
        XCTAssertEqual(try first(high, ScanRule(.exact, searchText: "end")), .done)
        XCTAssertEqual(try places(high).map(\.address), [.max - 3])
        XCTAssertEqual(try next(high, ScanRule(.exact, searchText: "ending", isNot: true)), .done)
        XCTAssertEqual(try places(high).map(\.bytes), [Array("end".utf8)], "no room for it, so it is not that text")
        XCTAssertEqual(try next(high, ScanRule(.exact, searchText: "ending")), .done)
        XCTAssertEqual(high.result?.count, 0)
    }

    // MARK: Pages that cannot be read

    func testAnUnreadPageIsNeverAHit() throws {
        for isDense in [false, true] {
            let fill: UInt8 = isDense ? 0 : 1
            let target = FakeTarget([(Self.start, [UInt8](repeating: fill, count: 4 * FakeTarget.page))])
            // Zeros up to the page, over its border and right behind it.
            let edge = Self.start + Self.page, after = Self.start + 2 * Self.page
            for place in [edge - 2, edge - 1, edge, after, after + 1] { target.put(UInt8(0), at: place) }
            target.spoil(page: edge)
            let session = ScanSession(memory: target, settings: scanSettings(tempDir()))
            XCTAssertEqual(try first(session, ScanRule(.exact, searchBytes: "00 00")), .done)
            if isDense {
                XCTAssertEqual(session.result?.count, 3 * FakeTarget.page - 2)
                let all = Set(try places(session).map(\.address))
                XCTAssertTrue(all.contains(edge - 2) && !all.contains(edge - 1) && !all.contains(after - 1) && all.contains(after))
            } else {
                XCTAssertEqual(try places(session).map(\.address), [edge - 2, after])
            }
            XCTAssertEqual(session.result?.notReadBytes, Self.page)
            // Now the page behind goes too: its places are dropped and counted, also for "changed".
            let held = try XCTUnwrap(session.result?.count)
            target.spoil(page: after)
            XCTAssertEqual(try next(session, ScanRule(.changed, searchBytes: "")), .done)
            XCTAssertEqual(session.result?.count, 0)
            XCTAssertEqual(session.result?.droppedCount, isDense ? FakeTarget.page : 1)
            XCTAssertTrue(session.undo())
            XCTAssertEqual(session.result?.count, held)
        }
    }

    // MARK: Next searches

    /// Few hits, in a list, and so many that they lie in the file.
    func testStillThereChangedAndUndo() throws {
        for isDense in [false, true] {
            let target = FakeTarget(pages: 8), settings = scanSettings(tempDir()), session = ScanSession(memory: target, settings: settings)
            // In both forms by turns, in both pieces.
            let count: UInt64 = isDense ? 1500 : 4
            let all = (0..<count).flatMap { [Self.start + $0 * 40, Self.start + 4 * Self.page + $0 * 40] }.sorted()
            func bytes(_ index: Int, _ text: String) -> [UInt8] { index % 4 < 2 ? Array(text.utf8) : utf16(text) }
            for (index, place) in all.enumerated() { put(bytes(index, "gold"), target, at: place) }
            XCTAssertEqual(try first(session, ScanRule(.exact, searchText: "GOLD", ignoresCase: true)), .done)
            let hits = try places(session)
            XCTAssertEqual(hits, all.enumerated().map { ScanPlace(address: $1, bytes: bytes($0, "gold"), form: $0 % 4 < 2 ? .utf8 : .utf16) })
            let form = try XCTUnwrap(session.result?.blocks.last?.form)
            if case .dense = form { XCTAssertTrue(isDense) } else { XCTAssertFalse(isDense) }
            for from in [1, 3, all.count - 1] {
                XCTAssertEqual(try session.result?.places(from: from, limit: 3), Array(hits.dropFirst(from).prefix(3)), "\(from)")
            }

            let changed = [1, 2, all.count - 1]
            for index in changed { put(bytes(index, "Gold"), target, at: all[index]) }
            XCTAssertEqual(try next(session, ScanRule(.changed, searchText: "")), .done)
            XCTAssertEqual(try places(session).map(\.address), changed.map { all[$0] })
            XCTAssertEqual(try places(session).map(\.bytes), changed.map { bytes($0, "Gold") }, "the bytes of this search")
            XCTAssertEqual(try next(session, ScanRule(.same, searchText: "")), .done)
            XCTAssertEqual(session.result?.count, 3)
            XCTAssertTrue(session.undo())
            XCTAssertEqual(try next(session, ScanRule(.changed, searchText: "")), .done)
            XCTAssertEqual(session.result?.count, 0)

            XCTAssertEqual(try first(session, ScanRule(.exact, searchText: "gold")), .done)
            XCTAssertEqual(session.result?.count, all.count - 3)
            put(bytes(0, "xxxx"), target, at: all[0])
            XCTAssertEqual(try next(session, ScanRule(.same, searchText: "")), .done)
            XCTAssertEqual(session.result?.count, all.count - 4)
            XCTAssertTrue(session.undo())
            XCTAssertEqual(try places(session).first?.bytes, bytes(0, "gold"), "undo has the old bytes")
            session.clear()
            XCTAssertEqual(settings.files.live, 0)
        }
    }

    func testAnotherTextAtTheSamePlace() throws {
        let target = FakeTarget(pages: 2), session = ScanSession(memory: target, settings: scanSettings(tempDir()))
        // The first page ends inside the new, longer text of the second place.
        let one = Self.start + 8, two = Self.start + Self.page - 3, three = Self.start + 300
        put(Array("Ann".utf8), target, at: one)
        put(Array("Ann".utf8), target, at: two)
        put(utf16("Ann"), target, at: three)
        XCTAssertEqual(try first(session, ScanRule(.exact, searchText: "Ann")), .done)
        XCTAssertEqual(session.result?.count, 3)
        put(Array("Barbara".utf8), target, at: two)
        put(utf16("Barbara"), target, at: three)
        XCTAssertEqual(try next(session, ScanRule(.exact, searchText: "Barbara")), .done)
        XCTAssertEqual(try places(session), [ScanPlace(address: three, bytes: utf16("Barbara"), form: .utf16),
                                             ScanPlace(address: two, bytes: Array("Barbara".utf8), form: .utf8)])
        put(Array("Barbarb".utf8), target, at: two)
        XCTAssertEqual(try next(session, ScanRule(.changed, searchText: "")), .done)
        XCTAssertEqual(try places(session).map(\.address), [two], "the last letter counts too")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try next(session, ScanRule(.exact, searchText: "Barb", isNot: true)), .done)
        XCTAssertEqual(session.result?.count, 0)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(try next(session, ScanRule(.exact, searchText: "Barbara", isNot: true)), .done)
        XCTAssertEqual(try places(session).map(\.bytes), [Array("Barbarb".utf8)])
    }

    // MARK: Limits

    func testManyHitsShareTheirBytesInTheFile() throws {
        let letters = [UInt8](repeating: 0x61, count: 8 * FakeTarget.page), folder = tempDir()
        let text = String(repeating: "a", count: 200)
        func end(_ set: (inout ScanLimits) -> Void) throws -> (ScanEnd?, ScanResult?) {
            var settings = scanSettings(folder)
            set(&settings.limits)
            let session = ScanSession(memory: FakeTarget([(Self.start, letters)]), settings: settings)
            return (try first(session, ScanRule(.exact, searchText: text)), session.result)
        }
        let (done, result) = try end { _ in }
        XCTAssertEqual(done, .done)
        XCTAssertEqual(result?.count, letters.count - 199)
        XCTAssertEqual(result?.diskBytes, UInt64(letters.count + 399), "each piece once, and what it shares with the next")
        XCTAssertLessThan(result?.memoryBytes ?? .max, letters.count, "less than a byte for each hit")
        XCTAssertEqual(try end { $0.results = 1000 }.0, .stopped(.results(limit: 1000)))
        XCTAssertEqual(try end { $0.memory = 1000 }.0, .stopped(.memory(limit: 1000)))
        XCTAssertEqual(try end { $0.disk = 1000 }.0, .stopped(.disk(limit: 1000)))
    }

    func testRulesThatDoNotGoTogetherAreRefused() throws {
        let session = ScanSession(memory: FakeTarget(pages: 1), settings: scanSettings(tempDir()))
        func refusal(_ start: @autoclosure () throws -> Void) -> ScanRefusal? {
            do { try start(); return nil } catch { return error as? ScanRefusal }
        }
        let text = try ScanRule(.exact, searchText: "a")
        XCTAssertEqual(refusal(try session.first(text, step: 4) { _ in }), .badStep)
        XCTAssertEqual(refusal(try session.first(ScanRule(.exact, searchText: "a", isNot: true)) { _ in }), .badRule)
        XCTAssertEqual(refusal(try session.first(ScanRule(.more, searchText: "a")) { _ in }), .badRule)
        XCTAssertEqual(refusal(try session.first(ScanRule(.unknown, type: .int32, isNot: true)) { _ in }), .badRule)
        XCTAssertEqual(refusal(try session.first(ScanRule(.exact, type: .int32, text: "5", isPercent: true)) { _ in }), .badRule)
        XCTAssertEqual(refusal(try session.first(ScanRule(.between, type: .int32, text: "5", secondText: "6", isPercent: true)) { _ in }),
                       .needsEarlierScan)
        XCTAssertEqual(refusal(try session.first(ScanRule(.changed, searchText: "")) { _ in }), .needsEarlierScan)
        XCTAssertEqual(try first(session, text), .done)
        XCTAssertEqual(refusal(try session.next(ScanRule(.same, type: .int32, isNot: true)) { _ in }), .badRule)
        XCTAssertEqual(refusal(try session.next(ScanRule(.same, type: .uint8)) { _ in }), .otherSubject(.text))
        XCTAssertEqual(refusal(try session.next(ScanRule(.exact, searchBytes: "61")) { _ in }), .otherSubject(.text))
        XCTAssertEqual(try first(session, scanRule(.unknown, type: .uint8)), .done)
        XCTAssertEqual(refusal(try session.next(text) { _ in }), .otherType(.uint8))
    }
}
