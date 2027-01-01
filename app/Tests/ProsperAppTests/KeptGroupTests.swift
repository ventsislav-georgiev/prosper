import Foundation
import XCTest
@testable import ProcessMemoryCore

/// #3508: what a row hands on to the rows below it, and rows moved by what one of them shows. Made-up rows only.
final class KeptGroupTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    private func value(_ name: String, _ address: UInt64, _ below: KeptBelow = [], _ kind: ValueType = .uint8) -> KeptContent {
        value(name, .address(address), below, kind)
    }
    private func value(_ name: String, _ place: KeptPlace, _ below: KeptBelow = [], _ kind: ValueType = .uint8) -> KeptContent {
        var row = KeptContent(name: name, data: KeptData(place: place, kind: kind))
        row.below = below
        return row
    }
    private func group(_ name: String, _ below: KeptBelow = []) -> KeptContent {
        var row = KeptContent(name: name, data: nil)
        row.below = below
        return row
    }
    private func list(_ lines: [(Int, KeptContent)]) throws -> (KeptList, [String: KeptID]) {
        var list = KeptList()
        try list.add(lines.map { KeptLine(depth: $0.0, content: $0.1) })
        return (list, ids(list))
    }
    private func ids(_ list: KeptList) -> [String: KeptID] {
        Dictionary(list.tree.items.map { ($0.value.content.name, $0.key) }) { a, _ in a }
    }
    private func names(_ list: KeptList, _ rows: [KeptID]) -> [String] { rows.map { list[$0]?.name ?? "?" } }

    // MARK: the options

    func testEachOptionGoesDownAloneAndAsFarAsEachLevelSays() throws {
        for option in KeptBelow.all {
            let (list, id) = try list([(0, group("Top", option)), (1, value("a", 1)), (1, group("Inner", option)), (2, value("b", 2)),
                                       (1, group("Shut", KeptBelow(KeptBelow.all).subtracting(option))), (2, value("c", 3)), (1, value("d", 4, option)), (2, value("e", 5))])
            let top = try XCTUnwrap(id["Top"])
            XCTAssertEqual(names(list, list.rowsBelow(top, passing: option)), ["a", "b", "d", "e"])
            for other in KeptBelow.all where other != option { XCTAssertEqual(list.rowsBelow(top, passing: other), []) }
            XCTAssertEqual(names(list, list.rowsBelow(top, passing: option, always: true)), ["a", "b", "d", "e"])
            let other = try XCTUnwrap(KeptBelow.all.first { $0 != option })
            XCTAssertEqual(names(list, list.rowsBelow(top, passing: other, always: true)), ["a", "c", "d"], "one level, and on where that one says so")
        }
    }

    func testOfMoreThanOneChosenRowEachIsReachedOnce() throws {
        let (list, id) = try list([(0, group("Top", .holds)), (1, value("a", 1)), (1, group("Inner", .holds)), (2, value("b", 2)), (0, value("c", 3, .holds)), (1, value("d", 4))])
        let chosen = Set(["Top", "Inner", "a", "c"].compactMap { id[$0] })
        XCTAssertEqual(names(list, list.rowsBelow(chosen, passing: .holds)), ["b", "d"])
        XCTAssertEqual(list.rowsBelow(chosen, passing: .letsGo), [])
    }

    func testSettingIsOneStepForThoseWithRowsBelow() throws {
        var (list, id) = try list([(0, group("A")), (1, value("a", 1)), (0, value("B", 2)), (1, value("b", 3)), (0, value("C", 4))])
        let all = Set(["A", "B", "C"].compactMap { id[$0] }), acts = list.acts
        try list.setBelow(all, .holds, true)
        XCTAssertEqual(list.acts, acts + 1)
        XCTAssertEqual(["A", "B", "C"].map { id[$0].flatMap { list[$0]?.below } }, [[.holds], [.holds], []])
        XCTAssertEqual(list.undoAct.map { KeptWords.act($0, locale: english) }, "Change Rows Below of 2 Rows")
        try list.setBelow(all, .hides, true)
        try list.setBelow(all, .holds, false)
        XCTAssertEqual(id["A"].flatMap { list[$0]?.below }, [.hides])
        _ = list.undo()
        XCTAssertEqual(id["A"].flatMap { list[$0]?.below }, [.holds, .hides])
        let lone = try XCTUnwrap(id["C"])
        XCTAssertThrowsError(try list.setBelow([lone], .holds, true)) { XCTAssertEqual($0 as? KeptRefusal, .nothingBelow) }
        id = [:]
    }

    // MARK: file, text, merge, foreign lists

    func testTheFileHasThemAndAnOldOneHasNone() throws {
        let (list, _) = try list([(0, group("A", KeptBelow(KeptBelow.all))), (1, value("a", 1, .hides)), (1, value("b", 2))])
        let bytes = try KeptFile(list).written(), text = String(decoding: bytes, as: UTF8.self), back = try KeptFile(reading: bytes)
        XCTAssertEqual(back.lines.map(\.content.below), [KeptBelow(KeptBelow.all), .hides, []])
        XCTAssertEqual(text.components(separatedBy: "\"below\"").count, 3, "a row without any says nothing")
        let old = #"{"format":"Process Lab list","version":1,"rows":[{"name":"A","type":"group","rows":[{"name":"a","type":"uint8","place":"1000"}]}]}"#
        XCTAssertEqual(try KeptFile(reading: Array(old.utf8)).lines.map(\.content.below), [[], []])
    }

    func testAnUnknownWordIsNoErrorAndGoesBackIntoTheFile() throws {
        for (field, below) in [(#"["hold", "later", 7]"#, KeptBelow.holds), (#""hold""#, []), (#"["Hold"]"#, [])] {
            let text = #"{"format":"Process Lab list","version":1,"rows":[{"name":"A","type":"group","below":\#(field),"rows":[]}]}"#
            let file = try KeptFile(reading: Array(text.utf8))
            XCTAssertEqual(file.lines.map(\.content.below), [below], field)
            let again = try KeptFile(reading: try file.written())
            XCTAssertEqual(again, file, field)
            XCTAssertEqual(String(decoding: try file.written(), as: UTF8.self).contains("later"), field.contains("later"))
        }
    }

    func testTheTextHasThem() throws {
        let (list, _) = try list([(0, group("A", [.holds, .changes])), (1, value("a", 0x10, KeptBelow(KeptBelow.all))), (2, value("b", 0x20))])
        let text = KeptText.write(list.lines(of: Set(list.tree.items.keys)))
        XCTAssertTrue(text.contains("below hold value"), text)
        XCTAssertTrue(text.contains("below hold letgo value hide"), text)
        XCTAssertEqual(try KeptText.read(text).map(\.content.below), [[.holds, .changes], KeptBelow(KeptBelow.all), []])
        XCTAssertEqual(try KeptText.read(text.replacingOccurrences(of: "below hold value", with: "below later value")).first?.content.below, .changes)
        XCTAssertThrowsError(try KeptText.read(text.replacingOccurrences(of: "below hold value", with: "below hold; below value")))
    }

    func testRowsThatDifferInThemAloneAreOneRowAndTheOwnStay() throws {
        var (list, id) = try list([(0, group("A", .holds)), (1, value("a", 1)), (1, value("b", 2, .hides)), (2, value("c", 3))])
        let (other, _) = try self.list([(0, group("A", .hides)), (1, value("a", 1)), (1, value("b", 2)), (2, value("c", 3))])
        for choice in KeptMerge.Choice.allCases {
            let plan = try list.merged(with: KeptFile(other))
            XCTAssertEqual([plan.added, plan.other], [0, 0])
            try list.merge(plan, choice)
            XCTAssertEqual(["A", "b"].map { id[$0].flatMap { list[$0]?.below } }, [[.holds], [.hides]])
            XCTAssertEqual(list.tree.items.count, 4)
        }
        id = [:]
    }

    func testAForeignListBringsTheFourAndCountsTheOthers() throws {
        func read(_ options: String) throws -> ForeignList {
            try ForeignList(reading: Array("""
                <?xml version="1.0" encoding="utf-8"?>
                <CheatTable CheatEngineTableVersion="45"><CheatEntries><CheatEntry><Description>"A"</Description><Options \(options)/><GroupHeader>1</GroupHeader>
                <CheatEntries><CheatEntry><Description>"a"</Description><VariableType>4 Bytes</VariableType><Address>1A20</Address></CheatEntry></CheatEntries></CheatEntry></CheatEntries></CheatTable>
                """.utf8))
        }
        for (name, option) in [("moActivateChildrenAsWell", KeptBelow.holds), ("moDeactivateChildrenAsWell", .letsGo), ("moRecursiveSetValue", .changes),
                               ("moHideChildren", .hides), ("moBindActivation", [.holds, .letsGo])] {
            let list = try read("\(name)=\"1\"")
            XCTAssertEqual(list.file().lines.map(\.content.below), [option, []], name)
            XCTAssertNil(list.summary.parts[.option], name)
            XCTAssertEqual(try read("\(name)=\"0\"").file().lines.first?.content.below, [], name)
        }
        let more = try read("moHideChildren=\"1\" moAllowManualCollapseAndExpand=\"1\" moAlwaysHideChildren=\"1\"")
        XCTAssertEqual(more.file().lines.first?.content.below, .hides)
        XCTAssertEqual(more.summary.parts, [.option: 2])
    }

    // MARK: moving

    private func places(_ list: KeptList, _ id: [String: KeptID]) -> [String: String] { id.compactMapValues { list[$0]?.data.map { PlaceText.whole($0.place) } } }
    private func fault(_ list: KeptList, _ id: KeptID?, _ place: KeptPlace, _ choice: KeptMoveChoice = .one, _ chosen: Set<KeptID> = []) -> KeptMoveFault? {
        guard let id else { return nil }
        do throws(KeptMoveFault) { _ = try list.moving(id, to: place, choice, chosen: chosen) } catch { return error }
        return nil
    }

    func testEachOfTheThreeChoicesMovesItsOwnRows() throws {
        let start: UInt64 = 0x1000_0000
        let (list, id) = try list([(0, value("it", start)), (0, value("edge", start + 0x100_0000)), (0, value("low", start - 0x100_0000)), (0, value("far", start + 0x100_0001)),
                                   (0, value("lib", .library(.program, PlaceDistance(0x10)))), (0, KeptContent(name: "Group", data: nil))])
        let it = try XCTUnwrap(id["it"]), chosen = Set(["far", "lib", "Group"].compactMap { id[$0] }), was = places(list, id)
        for (choice, moved) in [(KeptMoveChoice.one, ["it"]), (.chosen, ["it", "far", "lib"]), (.near, ["it", "edge", "low"])] {
            var list = list
            let shift = try list.moving(it, to: .address(start + 0x1A20), choice, chosen: chosen)
            XCTAssertEqual(places(list, id), was, "looking changes nothing")
            XCTAssertEqual(KeptWords.moving(shift, locale: english), moved.count == 1 ? "1 row moves by +1A20." : "3 rows move by +1A20.")
            let acts = list.acts
            try list.apply(shift)
            XCTAssertEqual(list.acts, acts + 1)
            let now = places(list, id)
            XCTAssertEqual(Set(now.keys.filter { now[$0] != was[$0] }), Set(moved))
            XCTAssertEqual(now["it"], "10001A20")
            _ = list.undo()
            XCTAssertEqual(places(list, id), was)
        }
    }

    func testALibraryNeedsNoProgramAndKeepsToItself() throws {
        var (list, id) = try list([(0, value("it", .library(.program, PlaceDistance(0x100)))), (0, value("same", .library(.program, PlaceDistance(0x900)))), (0, value("plain", 0x100))])
        let it = try XCTUnwrap(id["it"]), plain = try list[XCTUnwrap(id["plain"])]
        try list.apply(try list.moving(it, to: .library(.program, PlaceDistance(0xF0)), .near))
        XCTAssertEqual(["it", "same"].map { id[$0].flatMap { list[$0]?.data?.place } }, [.library(.program, PlaceDistance(0xF0)), .library(.program, PlaceDistance(0x8F0))])
        XCTAssertEqual(id["plain"].flatMap { list[$0] }, plain)
        guard case .unknown? = fault(list, it, .address(0x5000)) else { return XCTFail("how far that is nobody knows without the program") }
        list.setLibraries(PlaceLibraries([PlaceEntry(name: "Shop", path: "/Applications/Shop.app/Contents/MacOS/Shop", start: 0x4000, size: 0x20000, isProgram: true)], number: 1))
        try list.apply(try list.moving(it, to: .address(0x5000), .near))
        XCTAssertEqual(list.address(of: it), .at(0x5000))
        XCTAssertEqual(id["it"].flatMap { list[$0]?.data?.place.base }, .library(.program), "it stays a distance in the file")
        id = [:]
    }

    func testAPointerRowMovesAtItsStartAndOneBelowIsNotMovedTwice() throws {
        let led = KeptContent(name: "led", data: KeptData(place: .address(0x1000), kind: .number(.uint8), path: KeptPath([PlaceDistance(0x10)])))
        var (list, id) = try list([(0, value("it", 0x2000)), (1, value("next", .afterParent(PlaceDistance(8)))), (0, led)])
        let it = try XCTUnwrap(id["it"]), all = Set(id.values)
        for (choice, count) in [(KeptMoveChoice.one, 2), (.chosen, 3), (.near, 3)] {
            XCTAssertEqual(try list.moving(it, to: .address(0x2100), choice, chosen: all).moving, count)
        }
        try list.apply(try list.moving(it, to: .address(0x2100), .chosen, chosen: all))
        XCTAssertEqual(id["next"].flatMap { list[$0]?.data?.place }, .afterParent(PlaceDistance(8)))
        XCTAssertEqual(id["next"].flatMap { list.address(of: $0) }, .at(0x2108))
        XCTAssertEqual(id["led"].flatMap { list[$0]?.data?.place }, .address(0x1100))
        XCTAssertEqual(id["led"].flatMap { list[$0]?.data?.path?.steps }, [PlaceDistance(0x10)])
        XCTAssertFalse(list.isFixed(try XCTUnwrap(id["next"])))
        XCTAssertEqual(fault(list, id["next"], .address(1)), .notFixed)
        XCTAssertEqual(fault(list, it, .address(0x2100)), .samePlace)
        id = [:]
    }

    func testOutOfRangeAtEitherEndNamesTheRowAndNothingMoves() throws {
        let (list, id) = try list([(0, value("it", 0x1000)), (0, value("low", 0x10)), (0, value("high", UInt64.max - 0x10)), (0, value("above", UInt64.max - 0x20)), (1, value("under", .afterParent(PlaceDistance(0x10))))])
        let it = try XCTUnwrap(id["it"]), all = Set(["low", "high"].compactMap { id[$0] })
        let low = try XCTUnwrap(id["low"]), high = try XCTUnwrap(id["high"]), under = try XCTUnwrap(id["under"])
        XCTAssertEqual(fault(list, it, .address(0x0F00), .chosen, all), .outside(low))
        XCTAssertEqual(fault(list, it, .address(0x1100), .chosen, all), .outside(high))
        XCTAssertEqual(fault(list, it, .address(0x1018), .chosen, Set([id["above"]].compactMap { $0 })), .outside(under), "one that only comes along")
        XCTAssertEqual(KeptWords.moving(.outside(low)) { list[$0]?.name ?? "" }, "\u{201C}low\u{201D} would be outside of all possible addresses, so nothing moves.")
    }
}

private extension KeptBelow {
    init(_ all: [KeptBelow]) { self = all.reduce(into: []) { $0.formUnion($1) } }
}
