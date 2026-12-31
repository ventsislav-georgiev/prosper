import Foundation
import XCTest
@testable import ProcessMemoryCore

/// #3377: the ways to show a value, the names of values, and rows as text.
final class KeptTableTextTests: XCTestCase {
    private let english = Locale(identifier: "en_US")
    private func row(_ name: String, _ address: UInt64 = 0x1000, _ kind: ValueType = .int32, show: KeptShow = .usual,
                     _ choices: [KeptChoice] = [], color: KeptColor? = nil) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: .address(address), kind: kind, show: show, choices: choices), color: color)
    }

    // MARK: ways to show

    func testTheSameBytesInEachWay() {
        let table: [([UInt8], ValueType, KeptShow, String)] = [
            ([0x05], .uint8, .binary, "0b00000101"), ([0x01, 0x80], .int16, .binary, "0b10000000 00000001"),
            ([0xFF], .uint8, .signed, "-1"), ([0xFF], .int8, .unsigned, "255"), ([0xFF], .int8, .usual, "-1"),
            ([0xFE, 0xFF], .int16, .hex, "0xFFFE"), ([0, 0, 0x80, 0x3F], .float, .signed, "1"),
            ([0, 0, 0x80, 0x3F], .float, .binary, "0b00111111 10000000 00000000 00000000"),
            ([UInt8](repeating: 0xFF, count: 8), .uint64, .signed, "-1"),
            ([UInt8](repeating: 0xFF, count: 8), .int64, .unsigned, "18446744073709551615"),
        ]
        for (bytes, kind, show, text) in table {
            XCTAssertEqual(KeptValue.text(bytes, kind: kind, show: show, locale: english), text)
            XCTAssertEqual(try? KeptValue.bytes(text, kind: kind, show: show, locale: english), bytes, text)
            XCTAssertEqual(try? KeptValue.change(text, own: nil, kind: kind, show: show, locale: english), bytes, text)
        }
        XCTAssertEqual(KeptValue.text([1, 2], kind: .uint8, show: .binary, locale: english) == nil, true)
        for kind in ValueType.allCases {
            for show in KeptShow.allCases {
                XCTAssertEqual(show.kind(for: kind).size, kind.size)
                let bytes = (0..<kind.size).map { UInt8(truncatingIfNeeded: $0 * 37 + 129) }
                let text = KeptValue.text(bytes, kind: kind, show: show, locale: english) ?? ""
                XCTAssertEqual(try? KeptValue.bytes(text, kind: kind, show: show, locale: english), bytes, "\(kind) \(show) \(text)")
            }
        }
    }

    func testBitsThatAreNone() {
        func refusal(_ text: String) -> KeptMiss? {
            do throws(KeptMiss) { _ = try KeptValue.bytes(text, kind: .uint8, show: .binary, locale: english); return nil } catch { return error }
        }
        XCTAssertEqual(refusal("0b"), .typed(.unfinished))
        XCTAssertEqual(refusal("0b102"), .typed(.notANumber))
        XCTAssertEqual(refusal("0b1 00000000"), .typed(.tooLarge))
        XCTAssertNil(refusal("0b0000 00000001"))
        XCTAssertNil(refusal("101"), "a number as in any other row")
    }

    func testAWayToShowIsOneStepAndARowWithoutOneIsAsBefore() throws {
        XCTAssertEqual(KeptData(place: .address(1), kind: .int8), KeptData(place: .address(1), kind: .int8, show: .usual))
        var data = KeptData(place: .address(1), kind: .int8, show: .binary)
        data.isHex = false
        XCTAssertEqual(data.show, .binary)
        data.isHex = true
        data.isHex = false
        XCTAssertEqual(data.show, .usual)
        var list = KeptList()
        let ids = try list.add([row("a"), row("b"), KeptContent(name: "g", data: nil)])
        try list.setShow(Set(ids), .binary)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .show, rows: 2))
        guard case .done = list.undo() else { return XCTFail("no undo") }
        XCTAssertEqual(ids.map { list[$0]?.data?.show }, [.usual, .usual, nil])
    }

    // MARK: names of values

    func testChoicesAreReadWholeOrNot() throws {
        let data = KeptData(place: .address(1), kind: .uint8)
        XCTAssertEqual(try data.readChoices("0 = Off\n\n 1=On = yes \n"), [KeptChoice(value: "0", name: "Off"), KeptChoice(value: "1", name: "On = yes")])
        let faults: [(String, Int, KeptChoiceFault.Reason)] = [
            ("0 = Off\nOn", 2, .noEqualSign), ("0 =", 1, .noName), ("\n300 = Much", 2, .value(.typed(.tooLarge))),
            ("1 = On\n0x1 = One", 2, .twice), ("= On", 1, .value(.typed(.empty))),
        ]
        for (text, line, reason) in faults {
            XCTAssertThrowsError(try data.readChoices(text), text) { XCTAssertEqual($0 as? KeptChoiceFault, KeptChoiceFault(line: line, reason: reason), text) }
        }
        let many = (0...KeptChoice.limit).map { "\($0) = n" }.joined(separator: "\n")
        XCTAssertThrowsError(try KeptData(place: .address(1), kind: .int32).readChoices(many)) {
            XCTAssertEqual(($0 as? KeptChoiceFault)?.reason, .tooMany(limit: KeptChoice.limit))
        }
        XCTAssertEqual(KeptWords.choices(KeptChoiceFault(line: 2, reason: .noName), locale: english), "Line 2: The name after the equal sign is missing.")
    }

    func testTheNameOfTheValueThatIsThere() throws {
        var list = KeptList()
        let id = try XCTUnwrap(list.add([row("mode", 0x10, .uint8, [KeptChoice(value: "0", name: "Off"), KeptChoice(value: "1", name: "On")])]).first)
        XCTAssertNil(list.choice(of: id))
        list.take([[1]], for: list.reads(for: [id]))
        XCTAssertEqual(list.choice(of: id)?.name, "On")
        XCTAssertEqual(KeptWords.spoken(id, in: list, locale: english), "mode, On, 1, Whole number, 1 byte, never below zero")
        list.take([[7]], for: list.reads(for: [id]))
        XCTAssertNil(list.choice(of: id))
    }

    // MARK: rows as text

    private var sample: [KeptLine] {
        [KeptLine(depth: 0, content: KeptContent(name: "Player", data: nil, color: .red)),
         KeptLine(depth: 1, content: row("Health", 0x1A20, .uint8, show: .hex, [KeptChoice(value: "0", name: "Dead"), KeptChoice(value: "100", name: "Full, \"all\"")], color: .blue)),
         KeptLine(depth: 2, content: KeptContent(name: "", data: KeptData(place: .afterParent(PlaceDistance(-16)), kind: .double))),
         KeptLine(depth: 0, content: KeptContent(name: "a;b\\\n\u{202E}\u{1F468}\u{200D}\u{1F469}", data: KeptData(place: .library(.program, PlaceDistance(0x10), added: PlaceDistance(8)), kind: .int16, show: .unsigned)))]
    }

    func testAPersonCanReadIt() {
        XCTAssertEqual(KeptText.write(sample), """
        Process Lab rows, version 1
        "Player"; group; red
          "Health"; 1A20; uint8; hex; blue; "0" = "Dead", "100" = "Full, \\"all\\""
            ""; -10; double
        "a;b\\\\\\u{A}\\u{202E}\u{1F468}\u{200D}\u{1F469}"; program+10+8; int16; unsigned

        """)
    }

    func testWhatWasCopiedComesBack() throws {
        XCTAssertEqual(try KeptText.read(KeptText.write(sample)), sample)
        XCTAssertEqual(try KeptText.read("\r\n" + KeptText.write(sample).replacingOccurrences(of: "\n", with: "\r\n")), sample, "as another system ends lines")
        // Libraries that are not loaded here, also with names that need care.
        for name in ["libgame.dylib", "Tools/libgame.dylib", "group", "10/2", "my \"best\"; lib", "a\nb", "back\\slash", "1A", "program", "x+1"] {
            let lines = [KeptLine(depth: 0, content: KeptContent(name: "n", data: KeptData(place: .library(.named(name), PlaceDistance(0x1A2B)), kind: .float)))]
            XCTAssertEqual(try KeptText.read(KeptText.write(lines)), lines, name)
            let bare = [KeptLine(depth: 0, content: KeptContent(name: "n", data: KeptData(place: .library(.named(name), .zero), kind: .float)))]
            XCTAssertEqual(try KeptText.read(KeptText.write(bare)), bare, name)
        }
    }

    func testOneBadLineAndNothingIsTaken() {
        let head = "Process Lab rows, version 1\n\"ok\"; 10; int8\n"
        let table: [(String, Int?, KeptTextFault.Reason)] = [
            ("", nil, .noRows), ("hello", nil, .noRows), ("Process Lab rows, version 1\n", nil, .noRows), ("Process Lab rows, version 2\n\"a\"; group", 1, .otherVersion),
            (head + "    \"a\"; group", 3, .indent), (head + " \"a\"; group", 3, .indent), (head + "a; group", 3, .name), (head + "\"a; group", 3, .quote),
            (head + "\"a\\x\"; group", 3, .quote), (head + "\"\\u{110000}\"; group", 3, .quote), (head + "\"a\"", 3, .missing), (head + "\"a\"; 10", 3, .missing),
            (head + "\"a\"; 10+; int8", 3, .address(.unfinished)), (head + "\"a\"; 10; int9", 3, .kind), (head + "\"a\"; 10; int8; pink", 3, .word),
            (head + "\"a\"; 10; float; signed", 3, .word), (head + "\"a\"; group; hex", 3, .word), (head + "\"a\"; 10; int8; red; blue", 3, .twice),
            (head + "\"a\"; 10; int8; hex; hex", 3, .twice), (head + "\"a\"; 10; int8; \"1\" \"On\"", 3, .choice), (head + "\"a\"; 10; int8; \"1\" = \"\"", 3, .choice),
            (head + "\n\"a\"; group; \"1\" = \"On\"", 4, .word),
        ]
        for (text, line, reason) in table {
            XCTAssertThrowsError(try KeptText.read(text), text) { XCTAssertEqual($0 as? KeptTextFault, KeptTextFault(line: line, reason: reason), text) }
        }
        var limits = KeptLimits()
        limits.rows = 1
        XCTAssertThrowsError(try KeptText.read(head + "\"b\"; group", limits: limits)) { XCTAssertEqual(($0 as? KeptTextFault)?.reason, .tooManyRows(limit: 1)) }
        XCTAssertEqual(KeptWords.paste(KeptTextFault(line: 3, reason: .kind), locale: english), "Nothing was pasted. Line 3: There is no type with this name.")
    }

    func testRowsWithRowsBelowComeAsOneStep() throws {
        var limits = KeptLimits()
        limits.depth = 3
        var list = KeptList(limits: limits)
        let first = try XCTUnwrap(list.add([row("first"), row("last")]).first)
        let tops = try list.add(sample, at: .after(first))
        XCTAssertEqual(list.shown.map(\.depth), [1, 1, 2, 3, 1, 1])
        XCTAssertEqual(tops.count, 2)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .add, rows: 4))
        XCTAssertEqual(list.lines(of: Set(tops)), sample)
        XCTAssertEqual(list.lines(of: Set(list.shown.map(\.id))).count, 6, "a row inside a chosen one comes once")
        XCTAssertThrowsError(try list.add(sample, at: .into(first))) { XCTAssertEqual($0 as? KeptRefusal, .tooDeep(limit: 3)) }
        XCTAssertEqual(list.count, 6)
        _ = list.undo()
        XCTAssertEqual(list.count, 2)
        _ = list.redo()
        XCTAssertEqual(list.lines(of: Set(tops)), sample)
    }

    func testLookingInAnotherOrderChangesNothing() throws {
        var list = KeptList()
        let ids = try list.add([row("b", 0x20), row("a", 0x10, .uint8, show: .signed), row("c", 0x30, .uint8)])
        XCTAssertEqual(list.ordered(ids, by: .name, locale: english), [ids[1], ids[0], ids[2]])
        list.take([[0xFF], [1]], for: list.reads(for: [ids[1], ids[2]]))
        XCTAssertEqual(list.ordered(ids, by: .value, locale: english), [ids[1], ids[2], ids[0]], "minus one, one, not read")
        XCTAssertEqual(list.children(of: nil), ids)
        XCTAssertTrue(list.canMove([ids[0]], to: .into(ids[1])))
        XCTAssertFalse(list.canMove([ids[0]], to: .into(ids[0])))
        XCTAssertEqual(list.acts, 1)
    }
}
