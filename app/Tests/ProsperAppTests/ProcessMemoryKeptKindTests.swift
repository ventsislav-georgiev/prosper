import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3403: texts, rows of bytes and pointer rows in the kept list. Made-up rows only; no program is read.
final class ProcessMemoryKeptKindTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    private func length(_ bytes: Int) throws -> KeptLength { try XCTUnwrap(KeptLength(bytes)) }
    private func utf8(_ bytes: Int, ended: Bool = false) throws -> KeptKind { .text(.utf8, try length(bytes), isEnded: ended) }
    private func utf16(_ bytes: Int, ended: Bool = false) throws -> KeptKind { .text(.utf16, try length(bytes), isEnded: ended) }
    private func bytes(_ count: Int) throws -> KeptKind { .bytes(try length(count)) }
    private func path(_ steps: [Int64]) throws -> KeptPath { try XCTUnwrap(KeptPath(steps.map { PlaceDistance($0) })) }

    private func row(_ name: String, _ kind: KeptKind, _ place: KeptPlace = .address(0x1000), path: KeptPath? = nil,
                     choices: [KeptChoice] = []) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: place, kind: kind, choices: choices, path: path))
    }

    private func text(_ bytes: [UInt8], _ kind: KeptKind) -> String? { KeptValue.text(bytes, kind: kind, show: .usual, locale: english) }

    private func typed(_ text: String, _ kind: KeptKind, own: [UInt8]? = nil) -> Result<[UInt8], KeptMiss> {
        Result { () throws(KeptMiss) in try KeptValue.change(text, own: own, kind: kind, show: .usual, locale: english) }
    }

    /// Every new kind, short and as long as can be, each also behind pointers.
    private func samples() throws -> [KeptContent] {
        var rows: [KeptContent] = []
        for count in [1, 7, 65_536] {
            for kind in [try utf8(count), try utf8(count, ended: true), try utf16(count), try utf16(count, ended: true), try bytes(count)] {
                rows.append(row("\(kind)", kind))
            }
        }
        for steps in [[0], Array(repeating: Int64(-8), count: 64), [0xF0, -0x1C, 8]] {
            rows.append(row("pointer \(steps.count)", .number(.float), .library(.program, PlaceDistance(0x10), added: PlaceDistance(8)), path: try path(steps)))
        }
        rows.append(row("both", try utf16(64, ended: true), .library(.named("My Game"), .zero), path: try path([1]), choices: [KeptChoice(value: "on", name: "On")]))
        return rows
    }

    private func write(_ undo: KeptUndo) -> KeptPlan? { if case .write(let plan) = undo { plan } else { nil } }

    // MARK: Limits

    func testLengthsAndStepsHaveTheirLimits() {
        XCTAssertEqual([-1, 0, 1, 65_536, 65_537, .max].map { KeptLength($0)?.bytes }, [nil, nil, 1, 65_536, nil, nil])
        XCTAssertEqual(KeptLength.limit, StructureLimits().length)
        XCTAssertEqual([0, 1, 64, 65].map { KeptPath(Array(repeating: .zero, count: $0))?.steps.count }, [nil, 1, 64, nil])
    }

    // MARK: Shown and typed

    func testTextsAreShown() throws {
        let table: [([UInt8], KeptKind, String)] = [
            (Array("Hero".utf8), try utf8(4), "Hero"), (Array("Hero".utf8), try utf8(4, ended: true), "Hero"),
            (Array("Hi\0x".utf8), try utf8(4, ended: true), "Hi"), (Array("Hi\0x".utf8), try utf8(4), "Hi\0x"), ([0, 0x41], try utf8(2, ended: true), ""),
            ([0xFF, 0x41], try utf8(2), "\u{FFFD}A"), ([0xC3], try utf8(1), "\u{FFFD}"),
            ([0x41, 0, 0, 0x01, 0, 0], try utf16(6, ended: true), "A\u{100}"), ([0x3D, 0xD8, 0, 0xDE], try utf16(4), "\u{1F600}"),
            // Half a pair, and an odd byte at the end.
            ([0x3D, 0xD8, 0x41, 0], try utf16(4), "\u{FFFD}A"), ([0x00, 0xDE], try utf16(2), "\u{FFFD}"),
            ([0x41, 0, 0x42], try utf16(3), "A\u{FFFD}"), ([0x41], try utf16(1), "\u{FFFD}"), ([0], try utf16(1, ended: true), "\u{FFFD}"),
            ([0x41, 0, 0, 0, 0x42], try utf16(5, ended: true), "A"),
            ([0x0A, 0xFF, 0], try bytes(3), "0A FF 00"),
        ]
        for (bytes, kind, wanted) in table { XCTAssertEqual(text(bytes, kind).map { Array($0.unicodeScalars) }, Array(wanted.unicodeScalars), "\(bytes) \(kind)") }
        for kind in [try utf8(4), try utf16(4), try bytes(4)] {
            XCTAssertNil(text([1, 2, 3], kind))
            XCTAssertNil(text([1, 2, 3, 4, 5], kind))
        }
    }

    func testOnlyWhatWasTypedIsWrittenAndNeverMoreThanTheRow() throws {
        let table: [(String, KeptKind, Result<[UInt8], KeptMiss>)] = [
            ("Hi", try utf8(4), .success([0x48, 0x69])), ("Hi", try utf8(4, ended: true), .success([0x48, 0x69, 0])),
            // Fills the row: no room for a zero, and none is written behind it.
            ("Hero", try utf8(4, ended: true), .success(Array("Hero".utf8))), ("Hero!", try utf8(4, ended: true), .failure(.longerThanRow)),
            ("Hero!", try utf8(4), .failure(.longerThanRow)), ("\u{E9}\u{E9}", try utf8(3), .failure(.longerThanRow)),
            ("A", try utf16(4, ended: true), .success([0x41, 0, 0, 0])), ("AB", try utf16(5, ended: true), .success([0x41, 0, 0x42, 0])),
            ("\u{1F600}", try utf16(4), .success([0x3D, 0xD8, 0, 0xDE])), ("\u{1F600}", try utf16(3), .failure(.longerThanRow)), ("A", try utf16(1), .failure(.longerThanRow)),
            ("", try utf8(4, ended: true), .success([0])), ("", try utf8(4), .failure(.typed(.empty))),
            // Blanks and signs of arithmetic are text.
            (" +5 ", try utf8(4, ended: true), .success(Array(" +5 ".utf8))), ("a\u{FFFD}", try utf8(9), .failure(.brokenText)),
            ("0a 1B", try bytes(4), .success([0x0A, 0x1B])), ("0a1b2C3d", try bytes(4), .success([0x0A, 0x1B, 0x2C, 0x3D])),
            ("0a1b2C3d4", try bytes(4), .failure(.longerThanRow)), ("0a 1", try bytes(4), .failure(.halfByte(at: 4))),
            ("0 a1", try bytes(4), .failure(.halfByte(at: 1))), ("0a ??", try bytes(4), .failure(.notHex(at: 4))),
            (" ", try bytes(4), .failure(.typed(.empty))), ("+1", try bytes(4), .failure(.notHex(at: 1))),
        ]
        for (text, kind, wanted) in table { XCTAssertEqual(typed(text, kind, own: [1, 2, 3, 4]), wanted, "\(text) \(kind)") }
    }

    /// Same signs, same bytes and same reasons as in the search.
    func testTypedAsInTheSearch() throws {
        for text in ["0a 1B", "0a1b", "0 a", "0a 1", "xy", "0a z"] {
            var search: KeptMiss?
            do throws(PatternRefusal) { _ = try ScanPattern.bytes(text) } catch {
                switch error {
                case .notHex(_, let at): search = .notHex(at: at)
                case .halfByte(let at): search = .halfByte(at: at)
                default: XCTFail(text)
                }
            }
            switch typed(text, try bytes(16)) {
            case .success(let bytes):
                XCTAssertNil(search, text)
                XCTAssertEqual(try ScanPattern.bytes(text), try ScanPattern.bytes(KeptValue.row(bytes)), text)
            case .failure(let miss): XCTAssertEqual(miss, search, text)
            }
        }
        for form in TextForm.allCases {
            let text = "a \u{E9}\u{1F600}", all = text.unicodeScalars.flatMap(form.bytes)
            XCTAssertEqual(typed(text, .text(form, try length(all.count), isEnded: true)), .success(all))
        }
    }

    func testTheLongestRowThereAndBack() throws {
        let rows: [(KeptKind, [UInt8])] = [(try utf8(65_536), Array(repeating: UInt8(0x41), count: 65_536)), (try utf16(65_536), Array(repeating: [0x41, 0], count: 32_768).flatMap(\.self)),
                              (try self.bytes(65_536), (0..<65_536).map { UInt8(truncatingIfNeeded: $0) }), (try utf8(1), [0x41]), (try self.bytes(1), [0xFF])]
        for (kind, bytes) in rows {
            let shown = try XCTUnwrap(text(bytes, kind))
            XCTAssertTrue(typed(shown, kind) == .success(bytes), "\(kind)")
            XCTAssertTrue(typed(shown + "41", kind) == .failure(.longerThanRow), "\(kind)")
        }
    }

    // MARK: In the list

    func testAShorterTextLeavesTheRestAlsoOnTheWayBack() throws {
        var list = KeptList()
        let id = try XCTUnwrap(list.add([row("name", try utf8(6, ended: true))]).first)
        XCTAssertEqual(list.reads(for: [id]).pieces, [.init(address: 0x1000, size: 6)])
        list.take([Array("Hero\0x".utf8)], for: list.reads(for: [id]))
        XCTAssertEqual(list.text(of: id, locale: english), "Hero")
        let plan = try list.plan("Al", for: [id], locale: english)
        XCTAssertEqual(plan.writes, [KeptWrite(row: id, address: 0x1000, kind: try utf8(6, ended: true), bytes: Array("Al\0".utf8), seen: Array("Her".utf8))])
        XCTAssertEqual(list.finish(plan, [id: .done(old: Array("Her".utf8))])?.changed, 1)
        XCTAssertEqual(list.state(of: id), .bytes(Array("Al\0o\0x".utf8)))
        let back = try XCTUnwrap(write(list.undo()))
        XCTAssertEqual(back.writes, [KeptWrite(row: id, address: 0x1000, kind: try utf8(6, ended: true), bytes: Array("Her".utf8), seen: Array("Al\0".utf8))])
        list.finish(back, [id: .done(old: Array("Al\0".utf8))])
        XCTAssertEqual(list.state(of: id), .bytes(Array("Hero\0x".utf8)))
        let again = try XCTUnwrap(write(list.redo()))
        list.finish(again, [id: .done(old: Array("Her".utf8))])
        XCTAssertEqual(list.text(of: id, locale: english), "Al")
        // Never read: the rest is not known, so the row is not either.
        var unread = KeptList()
        let other = try XCTUnwrap(unread.add([row("b", try bytes(4))]).first)
        let first = try unread.plan("01", for: [other], locale: english)
        XCTAssertEqual(first.writes.first?.seen, nil)
        unread.finish(first, [other: .done(old: [9])])
        XCTAssertEqual(unread.state(of: other), .notRead)
        XCTAssertEqual(unread.undoAct?.kind, .value)
    }

    func testRowsThatShareBytesAreWrittenOnce() throws {
        var list = KeptList()
        let ids = try list.add([row("a", try bytes(65_536), .address(0x1000)), row("b", try bytes(4), .address(0x1001)), row("c", try bytes(4), .address(0x1002)),
                                row("d", try bytes(4), .address(0xFFF)), row("end", try bytes(2), .address(.max - 1))])
        let plan = try list.plan("01 02", for: Set(ids), locale: english)
        XCTAssertEqual(plan.writes.map(\.row), [ids[0], ids[2], ids[4]])
        XCTAssertEqual(plan.missed, [KeptMissed(row: ids[1], reason: .sameBytes), KeptMissed(row: ids[3], reason: .sameBytes)])
        let past = try XCTUnwrap(list.add([row("past", try bytes(3), .address(.max - 1))]).first)
        XCTAssertEqual(list.address(of: past), .nowhere(.pastEnd))
    }

    func testANewKindForgetsTheValueAndComesBack() throws {
        var list = KeptList()
        let id = try XCTUnwrap(list.add([KeptContent(name: "a", data: KeptData(place: .address(0x10), kind: .int32, show: .hex))]).first)
        list.take([[1, 2, 3, 4]], for: list.reads(for: [id]))
        let old = list.reads(for: [id])
        try list.setKind([id], try utf8(4))
        XCTAssertEqual(list[id]?.data, KeptData(place: .address(0x10), kind: try utf8(4)), "a text has no other look")
        XCTAssertEqual(list.state(of: id), .notRead)
        list.take([[1, 2, 3, 4]], for: old)
        XCTAssertEqual(list.state(of: id), .notRead, "read as a number")
        _ = list.undo()
        XCTAssertEqual(list[id]?.data, KeptData(place: .address(0x10), kind: .int32, show: .hex))
        _ = list.redo()
        XCTAssertEqual(list[id]?.data?.kind, try utf8(4))
    }

    func testColumnsWithEveryKindAreInOrder() throws {
        var list = KeptList()
        let ids = try list.add([row("0", try bytes(2), .address(0)), row("1", try utf8(2), .address(0x10)), row("2", .number(.int8), .address(0x20)), row("3", try bytes(2), .address(0x30)),
                                row("4", try utf16(2), .address(0x40)), row("5", try bytes(1), .address(0x50)), row("6", .number(.double), .address(0x60))])
        list.take([[2, 1], [0x62, 0x62], [5], [1, 9], [0x61, 0], nil, [0, 0, 0, 0, 0, 0, 0, 0]], for: list.reads(for: ids))
        func names(_ column: KeptColumn, _ descending: Bool = false) -> String { list.ordered(ids, by: column, descending: descending, locale: english).compactMap { list[$0]?.name }.joined() }
        XCTAssertEqual(names(.value), "6241305")
        XCTAssertEqual(names(.value, true), "0314265")
        XCTAssertEqual(names(.kind), "2614503")
    }

    func testNamesForTextsAndBytes() throws {
        let on = KeptChoice(value: "on", name: "Runs"), all = KeptChoice(value: "0A 0B", name: "Set")
        let text = KeptData(place: .address(0), kind: try utf8(4, ended: true), choices: [on]), row = KeptData(place: .address(0), kind: try bytes(2), choices: [all])
        XCTAssertEqual(text.choice(for: Array("on\0x".utf8)), on)
        XCTAssertNil(text.choice(for: Array("one\0".utf8)))
        XCTAssertEqual(row.choice(for: [0x0A, 0x0B]), all)
        XCTAssertEqual(try text.readChoices("on = Runs"), [on])
        XCTAssertThrowsError(try text.readChoices("longer = x")) { XCTAssertEqual(($0 as? KeptChoiceFault)?.reason, .value(.longerThanRow)) }
    }

    // MARK: Pointer rows

    /// "way" at 1000 over two pointers, "field" 8 behind where it leads, "next" over one pointer from there.
    private func pointers() throws -> (list: KeptList, ids: [KeptID]) {
        var list = KeptList()
        try list.add([KeptLine(depth: 0, content: row("way", .number(.int32), path: try path([0x10, -8]))),
                      KeptLine(depth: 1, content: row("field", try utf8(4), .afterParent(PlaceDistance(8)))),
                      KeptLine(depth: 2, content: row("next", .number(.int8), .afterParent(PlaceDistance(0x20)), path: try path([4])))])
        return (list, list.shown.map(\.id))
    }

    func testThePathIsHandedOutAndTheAddressTakenBack() throws {
        var (list, ids) = try pointers()
        XCTAssertEqual(ids.map { list.address(of: $0) }, Array(repeating: .nowhere(.notFollowed), count: 3))
        XCTAssertEqual(list.reads(for: ids).pieces, [])
        XCTAssertEqual(KeptWords.state(try XCTUnwrap(list.state(of: ids[0]))), "The pointers have not been followed yet.")
        // Also when only a row that counts from it is asked for.
        let first = list.paths(for: [ids[2]])
        XCTAssertEqual(first.items, [.init(row: ids[0], base: 0x1000, path: try path([0x10, -8]))])
        list.take([.at(0x5000)], for: first)
        XCTAssertEqual(ids.map { list.address(of: $0) }, [.at(0x5000), .at(0x5008), .nowhere(.notFollowed)])
        let second = list.paths(for: ids)
        XCTAssertEqual(second.items.map(\.row), [ids[0], ids[2]])
        XCTAssertEqual(second.items.last?.base, 0x5028)
        list.take([.at(0x5000), .at(0x7000)], for: second)
        XCTAssertEqual(list.address(of: ids[2]), .at(0x7000))
        XCTAssertEqual(list.acts, 1, "following is no act")

        // The same again keeps the values, another address forgets them.
        list.take([[1, 0, 0, 0], [0x41, 0x42, 0x43, 0x44], [7]], for: list.reads(for: ids))
        list.take([.at(0x5000), .at(0x7000)], for: list.paths(for: ids))
        XCTAssertEqual(list.state(of: ids[0]), .bytes([1, 0, 0, 0]))
        let plan = try list.plan("5", for: [ids[0]], locale: english)
        XCTAssertEqual(plan.writes.first?.address, 0x5000)
        list.finish(plan, [ids[0]: .done(old: [1, 0, 0, 0])])
        let late = list.paths(for: ids)
        list.take([.at(0x6000), .at(0x7000)], for: late)
        XCTAssertEqual(ids.map { list.state(of: $0) }, [.notRead, .notRead, .nowhere(.notFollowed)], "the last one's first pointer is elsewhere now")
        // What was written stands elsewhere: not put back.
        let back = try XCTUnwrap(write(list.undo()))
        XCTAssertEqual(back.writes, [])
        XCTAssertEqual(back.missed, [KeptMissed(row: ids[0], reason: .moved)])
        list.finish(back, [:])
        // Another program: nothing is known, and an answer from before changes nothing.
        let old = list.paths(for: ids)
        list.programEnded()
        list.take([.at(0x6000)], for: old)
        XCTAssertEqual(list.address(of: ids[0]), .nowhere(.notFollowed))
    }

    func testEachStepThatFailsIsSaid() throws {
        for count in [1, 3, 64] {
            var list = KeptList()
            let ids = try list.add([row("p", .number(.int32), path: try path(Array(repeating: 8, count: count)))])
            let below = try list.add([row("c", .number(.int8), .afterParent(.zero))], at: .into(ids[0]))
            for step in 1...count {
                list.take([.failed(step: step)], for: list.paths(for: ids))
                XCTAssertEqual(list.state(of: ids[0]), .nowhere(.step(step)))
                XCTAssertEqual(list.state(of: ids[0]).flatMap(KeptWords.state), "Step \(step) of the pointers leads nowhere.")
                XCTAssertEqual(list.address(of: below[0]), .nowhere(.noParentAddress))
                XCTAssertEqual(try list.plan("1", for: Set(ids), locale: english).missed.first?.reason, .nowhere(.step(step)))
            }
            for step in [0, -1, count + 1, .max, .min] {
                list.take([.failed(step: step)], for: list.paths(for: ids))
                XCTAssertEqual(list.state(of: ids[0]), .nowhere(.step(count)), "no such step")
            }
            list.take([], for: list.paths(for: ids))
            XCTAssertEqual(list.state(of: ids[0]), .nowhere(.step(count)), "an answer is missing")
        }
    }

    func testAnswersForAnotherPlaceOrPathOrAGoneRowAreNotTaken() throws {
        var list = KeptList()
        let id = try XCTUnwrap(list.add([row("p", .number(.int32), path: try path([8]))]).first)
        let first = list.paths(for: [id])
        try list.setPlace([id], .address(0x2000))
        XCTAssertEqual(list[id]?.data?.path, try path([8]), "the steps stay")
        list.take([.at(0x5000)], for: first)
        XCTAssertEqual(list.address(of: id), .nowhere(.notFollowed))
        let second = list.paths(for: [id])
        try list.setPlace([id], .address(0x2000), path: try path([9]))
        XCTAssertEqual(list.undoAct, KeptAct(kind: .place, rows: 1))
        list.take([.at(0x5000)], for: second)
        XCTAssertEqual(list.address(of: id), .nowhere(.notFollowed))
        list.take([.at(0x5000)], for: list.paths(for: [id]))
        XCTAssertEqual(list.address(of: id), .at(0x5000))
        // Gone and back: followed anew.
        let last = list.paths(for: [id])
        try list.delete([id])
        list.take([.at(0x5000)], for: last)
        _ = list.undo()
        XCTAssertEqual(list.address(of: id), .nowhere(.notFollowed))
        try list.setPlace([id], .address(0x2000), path: nil)
        XCTAssertEqual(list.address(of: id), .at(0x2000))
        XCTAssertEqual(list.paths(for: [id]).items, [])
    }

    func testAShiftMovesTheFirstPointerOnly() throws {
        var (list, ids) = try pointers()
        list.take([.at(0x5000)], for: list.paths(for: ids))
        let shift = try list.shift([ids[0]], by: PlaceDistance(0x100))
        XCTAssertEqual(shift.rows.map(\.outcome), [.shifted])
        XCTAssertEqual(shift.rows.first?.new, "1100")
        XCTAssertEqual([shift.along, shift.lost], [2, 0], "where it leads then is not known, which is not lost")
        try list.apply(shift)
        XCTAssertEqual(list[ids[0]]?.data, KeptData(place: .address(0x1100), kind: .number(.int32), path: try path([0x10, -8])))
        XCTAssertEqual(list.address(of: ids[0]), .nowhere(.notFollowed))
        _ = list.undo()
        XCTAssertEqual(list.address(of: ids[0]), .at(0x5000))
        // By its base, not by where it leads.
        XCTAssertEqual(try list.shift([ids[0]], by: PlaceDistance(-0x1001)).rows.first?.outcome, .refused)
        XCTAssertEqual(try list.shift([ids[0]], by: PlaceDistance(-0x1000)).rows.first?.outcome, .shifted)
    }

    // MARK: Copied, saved, merged

    func testCopiedAndPasted() throws {
        let lines = try samples().map { KeptLine(depth: 0, content: $0) }
        XCTAssertEqual(try KeptText.read(KeptText.write(lines)), lines)
        XCTAssertEqual(KeptText.write([KeptLine(depth: 0, content: row("n", try utf16(64, ended: true), path: try path([0xF0, -8]))),
                                       KeptLine(depth: 0, content: row("b", try bytes(16)))]), """
            Process Lab rows, version 1
            "n"; 1000; utf16 64 ended; pointer +F0 -8
            "b"; 1000; bytes 16

            """)
        func reason(_ row: String) -> KeptTextFault.Reason? {
            do throws(KeptTextFault) { _ = try KeptText.read(KeptText.title + "1\n\"a\"; " + row) } catch { return error.reason }
            return nil
        }
        let steps = String(repeating: " +8", count: 64)
        for (row, wanted) in [("10; utf8", KeptTextFault.Reason.length), ("10; utf8 0", .length), ("10; bytes 65537", .length), ("10; bytes x", .length), ("10; bytes 99999999999999999999", .length),
                              ("10; utf9 5", .kind), ("10; bytes 5 ended", .kind), ("10; utf8 5 zero", .kind), ("10; utf8 5 ended ended", .kind), ("10; ", .kind),
                              ("10; int8; pointer", .steps), ("10; int8; pointer x", .steps), ("10; int8; pointer\(steps) +8", .steps),
                              ("10; int8; pointer +8; pointer +8", .twice), ("group; pointer +8", .word), ("10; utf8 5; hex", .word)] {
            XCTAssertEqual(reason(row), wanted, row)
        }
        XCTAssertNil(reason("10; int8; pointer\(steps)"))
    }

    /// Copied after its type has changed, as from the table.
    func testALookThatTheNewTypeLacksIsGivenUp() throws {
        var list = KeptList()
        let ids = Set(try list.add([KeptContent(name: "a", data: KeptData(place: .address(1), kind: .uint32, show: .signed)), KeptContent(name: "b", data: KeptData(place: .address(1), kind: .uint32, show: .hex))]))
        try list.setKind(ids, .float)
        XCTAssertEqual(list.shown.map { list[$0.id]?.data?.show }, [.usual, .hex])
        let copied = KeptText.write(list.lines(of: ids))
        XCTAssertFalse(copied.contains("signed"))
        XCTAssertEqual(try KeptText.read(copied), list.lines(of: ids))
        try list.setShow(ids, .unsigned)
        XCTAssertEqual(list.shown.map { list[$0.id]?.data?.show }, [.usual, .usual])
        while case .done = list.undo() {}
        while case .done = list.redo() {}
        XCTAssertEqual(try KeptText.read(KeptText.write(list.lines(of: ids))), list.lines(of: ids))
    }

    func testSavedAndOpened() throws {
        var list = KeptList()
        try list.add(try samples())
        let file = KeptFile(list), written = try file.written()
        XCTAssertEqual(try KeptFile(reading: written), file)
        XCTAssertTrue(String(decoding: written, as: UTF8.self).hasSuffix("  \"version\": 2\n}\n"))
        var other = KeptList()
        try other.open(try KeptFile(reading: written))
        XCTAssertEqual(try KeptFile(other).written(), written)
        XCTAssertEqual(other.undo(), .done)
        XCTAssertEqual(other.count, 0)
        XCTAssertEqual(other.redo(), .done)
        XCTAssertEqual(KeptFile(other).lines, file.lines)
        // Each new thing alone makes it version 2, and a list without them stays as it was.
        for (row, version) in [(row("a", try bytes(1)), 2), (row("a", .number(.int8), path: try path([1])), 2), (row("a", .number(.int8)), 1), (KeptContent(name: "g", data: nil), 1)] {
            var one = KeptList()
            try one.add([row])
            XCTAssertTrue(String(decoding: try KeptFile(one).written(), as: UTF8.self).contains("\"version\": \(version)\n"), "\(row)")
        }
    }

    /// Written by the version before this one, letter by letter.
    func testAListFromBeforeOpensAndIsSavedAsItWas() throws {
        let old = """
            {
              "format": "Process Lab list",
              "notes": "Note",
              "rows": [
                {
                  "marks": ["pointer", "text"],
                  "name": "From another list",
                  "type": "group"
                },
                {
                  "choices": [
                    ["0", "Dead"]
                  ],
                  "color": "blue",
                  "later": 5,
                  "name": "Health",
                  "place": "program+1A20",
                  "rows": [
                    {
                      "name": "Speed",
                      "place": "+8",
                      "type": "float",
                      "value": "1.5"
                    }
                  ],
                  "show": "signed",
                  "type": "uint32"
                }
              ],
              "version": 1
            }

            """
        let file = try KeptFile(reading: Array(old.utf8))
        XCTAssertEqual(file.lines.map(\.content.data), [nil, KeptData(place: .library(.program, PlaceDistance(0x1A20)), kind: .uint32, show: .signed, choices: [KeptChoice(value: "0", name: "Dead")]),
                                                        KeptData(place: .afterParent(PlaceDistance(8)), kind: .float)])
        XCTAssertEqual(String(decoding: try file.written(), as: UTF8.self), old)
        var list = KeptList()
        try list.open(file)
        XCTAssertEqual(KeptFile(list).lines, file.lines)
    }

    func testDamagedNewFields() throws {
        func fault(_ fields: String) -> KeptFileFault? {
            do throws(KeptFileFault) {
                _ = try KeptFile(reading: Array("{\"format\": \"Process Lab list\", \"version\": 2, \"rows\": [{\"name\": \"a\", \(fields)}]}".utf8))
            } catch { return error }
            return nil
        }
        func text(_ length: String, _ ended: String, _ more: String = "") -> String { "\"place\": \"10\", \"type\": \"utf8\", \"length\": \(length), \"ended\": \(ended)\(more)" }
        func steps(_ steps: String) -> String { "\"place\": \"10\", \"type\": \"int8\", \"steps\": \(steps)" }
        XCTAssertNil(fault(text("2", "true", ", \"value\": \"41 00\"")))
        XCTAssertNil(fault(steps("[\"+8\"]")))
        var table: [(String, KeptFileFault.Reason)] = [
            ("\"place\": \"10\", \"type\": \"utf8\", \"ended\": true", .missing(.length)), ("\"place\": \"10\", \"type\": \"utf16\", \"length\": 2", .missing(.ended)),
            ("\"place\": \"10\", \"type\": \"bytes\"", .missing(.length)), ("\"type\": \"bytes\", \"length\": 2", .missing(.place)),
            ("\"place\": \"10\", \"type\": \"bytes\", \"length\": 2, \"ended\": false", .wrong(.ended)), ("\"place\": \"10\", \"type\": \"int8\", \"ended\": false", .wrong(.ended)),
            ("\"place\": \"10\", \"type\": \"int8\", \"length\": 1", .wrong(.length)), (text("2", "true", ", \"show\": \"hex\""), .wrong(.show)),
        ]
        table += ["0", "-1", "65537", "2.0", "1e1", "99999999999999999999", "\"2\"", "null", "[]", "true"].map { (text($0, "true"), .wrong(.length)) }
        table += ["0", "\"true\"", "null", "[]", "{}"].map { (text("2", $0), .wrong(.ended)) }
        table += ["\"41\"", "\"41 00 00\"", "\"A\"", "\"\"", "5"].map { (text("2", "true", ", \"value\": \($0)"), .wrong(.value)) }
        let many = "[" + Array(repeating: "\"+8\"", count: 65).joined(separator: ",") + "]"
        table += ["[]", "5", "\"+8\"", "[8]", "[\"\"]", "[\"x\"]", "[\"+8\", null]", "[\"+1FFFFFFFFFFFFFFFF\"]", many].map { (steps($0), .wrong(.steps)) }
        table += [("\"length\": 2", KeptFileFault.Part.length), ("\"ended\": true", .ended), ("\"steps\": [\"+8\"]", .steps)].map { ("\"type\": \"group\", \($0)", .wrong($1)) }
        for (fields, reason) in table { XCTAssertEqual(fault(fields), KeptFileFault(spot: .row(1), reason: reason), fields) }
    }

    func testValuesOfTextsAndBytesNeedTheSecondYes() throws {
        var list = KeptList()
        let ids = try list.add([row("t", try utf8(3), .address(0)), row("b", try bytes(2), .address(0x10)), row("n", .number(.int8), .address(0x20))])
        list.take([[0xFF, 0, 0x41], [1, 2], [3]], for: list.reads(for: ids))
        XCTAssertEqual(KeptFile(list).values, [:])
        XCTAssertEqual(KeptFile(list, values: .numbers).values, [2: [3]])
        let all = KeptFile(list, values: .all)
        XCTAssertEqual(all.values, [0: [0xFF, 0, 0x41], 1: [1, 2], 2: [3]])
        XCTAssertEqual(try KeptFile(reading: all.written()).values, all.values)
    }

    func testMergingKeepsApartWhatIsNotTheSame() throws {
        func merged(_ mine: [KeptContent], _ theirs: [KeptContent], _ choice: KeptMerge.Choice = .mine) throws -> (counts: [Int], list: KeptList) {
            var list = KeptList(), other = KeptList()
            if !mine.isEmpty { try list.add(mine) }
            if !theirs.isEmpty { try other.add(theirs) }
            let plan = try list.merged(with: KeptFile(other))
            try list.merge(plan, choice)
            return ([plan.added, plan.same, plan.other], list)
        }
        let all = try samples().enumerated().map { at, row in
            var row = row
            if row.data?.path == nil { row.data?.place = .address(UInt64(at) << 20) }
            return row
        }
        XCTAssertEqual(try merged(all, all).counts, [0, all.count, 0])
        XCTAssertEqual(try merged([], all).counts, [all.count, 0, 0])
        // One base: other steps are another row, and so is a row without any.
        let plain = row("a", .number(.int8)), one = row("a", .number(.int8), path: try path([8])), two = row("a", .number(.int8), path: try path([8, 0]))
        XCTAssertEqual(try merged([plain, one], [two, one, plain]).counts, [1, 2, 0])
        let below = [one, two].map { KeptContent(name: "c", data: KeptData(place: .afterParent(.zero), kind: .number(.int8), path: $0.data?.path)) }
        XCTAssertEqual(try merged([below[0]], [below[1]]).counts, [1, 0, 0])
        // One place with another length is the same row with another type.
        let taken = try merged([row("a", try utf8(4))], [row("a", try utf8(5))], .theirs)
        XCTAssertEqual(taken.counts, [0, 0, 1])
        XCTAssertEqual(taken.list.shown.first.flatMap { taken.list[$0.id]?.data?.kind }, try utf8(5))
        // Rows that lost different things.
        func lost(_ marks: String...) -> KeptContent {
            var row = KeptContent(name: "a", data: nil, color: .red)
            if !marks.isEmpty { row.extra = KeptExtra(["marks": .array(marks.map { .text($0) })]) }
            return row
        }
        let two2 = try merged([], [lost("bits"), lost("custom"), lost("bits"), lost()])
        XCTAssertEqual(two2.counts, [3, 1, 0])
        XCTAssertEqual(two2.list.shown.compactMap { two2.list[$0.id] }, [lost("bits"), lost("custom"), lost()])
        XCTAssertEqual(try merged([lost("bits")], [lost("custom"), lost("bits")]).counts, [1, 1, 0])
    }

    // MARK: Words

    func testWords() throws {
        XCTAssertEqual(try [utf8(1), utf16(65_536, ended: true), bytes(16), .number(.int8)].map { KeptWords.kind($0, locale: english) },
                       ["Text, UTF-8, 1 byte", "Text, UTF-16, 65,536 bytes, ended by zero", "Row of bytes, 16 bytes", KeptWords.kind(.int8)])
        XCTAssertEqual(PlaceText.whole(KeptData(place: .library(.program, PlaceDistance(0x10)), kind: .int8, show: .usual, path: try path([0xF0, -8]))), "program+10 \u{2192} +F0 \u{2192} -8")
        let misses: [KeptMiss] = [.longerThanRow, .brokenText, .notHex(at: 1), .halfByte(at: 1)]
        XCTAssertEqual(Set(misses.map(KeptWords.miss)).count, misses.count)
        XCTAssertEqual(KeptWords.paste(KeptTextFault(line: 2, reason: .length), locale: english), "Nothing was pasted. Line 2: The length of a text or a row of bytes goes from 1 to 65,536 bytes.")
        var list = KeptList()
        let id = try XCTUnwrap(list.add([row("name", try utf8(4))]).first)
        list.take([Array("Hero".utf8)], for: list.reads(for: [id]))
        XCTAssertEqual(KeptWords.spoken(id, in: list, locale: english), "name, Hero, Text, UTF-8, 4 bytes")
    }

    // MARK: The disk

    private func mark(_ url: URL, _ name: String) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = getxattr(url.path, name, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        return count < 0 ? nil : Array(bytes.prefix(count))
    }

    func testSavingOverAFileKeepsItsTagsAndRights() throws {
        let folder = tempDir(), url = folder.appendingPathComponent("list." + SavedListFile.ending), tags = "com.apple.metadata:_kMDItemUserTags"
        var list = KeptList()
        try SavedListFile.write(KeptFile(list), to: url)
        XCTAssertEqual(mark(url, tags), nil)
        let tag = [UInt8](try PropertyListSerialization.data(fromPropertyList: ["Red\n6"], format: .binary, options: 0))
        XCTAssertEqual(setxattr(url.path, tags, tag, tag.count, 0, 0), 0)
        try list.add([row("a", .number(.int8))])
        for rights in [mode_t(0o640), 0o644, 0o600, 0o444] {
            XCTAssertEqual(chmod(url.path, rights), 0)
            try SavedListFile.write(KeptFile(list), to: url)
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, rights)
            XCTAssertEqual(mark(url, tags), tag)
            XCTAssertEqual(try SavedListFile.read(url), KeptFile(list))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [url.lastPathComponent])
        // One that cannot be looked at gives nothing, and is no reason not to save.
        XCTAssertEqual(chmod(url.path, 0o200), 0)
        try SavedListFile.write(KeptFile(list), to: url)
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
    }
}
