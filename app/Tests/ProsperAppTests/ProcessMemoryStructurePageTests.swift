import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3394: the rows of a structure for a view: only what is on screen, their paths, and what to read.
final class ProcessMemoryStructurePageTests: XCTestCase {
    private func field(_ offset: Int64, _ name: String = "", _ type: StructureType = .value(.int32)) -> StructureField {
        StructureField(offset: offset, name: name, type: type)
    }

    /// "x@+18 → +4" with a dot for each row above.
    private func drawn(_ page: StructurePage) -> [String] {
        page.rows.map { String(repeating: ".", count: $0.depth - 1) + $0.field.name + "@" + StructureWords.path($0.path) }
    }

    private func refusal(_ body: () throws -> Void) -> StructureRefusal? {
        do { try body(); return nil } catch { return error as? StructureRefusal }
    }

    func testRowsOfOpenPointersAndInnerStructures() throws {
        var list = StructureList()
        let point = try list.addStructure(named: "Point", [field(0, "x"), field(4, "y")])
        let node = try list.addStructure(named: "Node", [field(0, "next"), field(8, "at", .inner(point)), field(16, "n")])
        let fields = list.fields(of: node)
        let next = try XCTUnwrap(fields.first), at = try XCTUnwrap(fields.dropFirst().first)
        try list.change([next], StructureEdit(type: .pointer(StructureLink(node))))
        var open = StructureOpened()
        XCTAssertEqual(drawn(list.page(of: node, open: open, rows: 0..<100)), ["next@+0", "at@+8", "n@+10"])
        try open.open(StructureRowID([next, at]))
        XCTAssertTrue(open.contains(StructureRowID([next])), "the row above is open too")
        let page = list.page(of: node, open: open, rows: 0..<100)
        XCTAssertEqual(drawn(page), ["next@+0", ".next@+0 → +0", ".at@+0 → +8", "..x@+0 → +8", "..y@+0 → +C", ".n@+0 → +10",
                                     "at@+8", "n@+10"])
        XCTAssertEqual(page.count, 8)
        XCTAssertEqual(page.rows.map(\.isOpen), [true, false, true, false, false, false, false, false])
        XCTAssertEqual(page.rows.map(\.canOpen), [true, true, true, false, false, false, true, false])
        XCTAssertEqual(page.rows.map(\.size), [8, 8, 0, 4, 4, 4, 0, 4])

        // The field goes: its open row does no harm.
        try list.change([next], StructureEdit(type: .value(.int64)))
        XCTAssertEqual(list.page(of: node, open: open, rows: 0..<100).count, 3)
        list.undo()
        open.close(StructureRowID([next]))
        XCTAssertFalse(open.contains(StructureRowID([next])))
        try open.open(StructureRowID([next]))
        XCTAssertFalse(open.contains(StructureRowID([next, at])), "closing forgot what was open below")
        try list.delete(node)
        XCTAssertEqual(list.page(of: node, open: open, rows: 0..<100), StructurePage())
    }

    func testEveryPartIsThatPartOfTheWhole() throws {
        var list = StructureList()
        let id = try list.addStructure(named: "S", (0..<6).map { field($0 * 8, "f\($0)") })
        let fields = list.fields(of: id)
        for at in [0, 2, 3, 5] where fields.indices.contains(at) {
            try list.change([fields[at]], StructureEdit(type: .pointer(StructureLink(id, into: at == 3 ? 20 : 0))))
        }
        guard fields.count == 6 else { return XCTFail("no fields") }
        var open = StructureOpened()
        for path in [[0], [2, 0], [2, 3, 5], [3], [5, 5, 5], [5, 0]] { try open.open(StructureRowID(path.map { fields[$0] })) }
        let whole = list.page(of: id, open: open, rows: 0..<1_000)
        XCTAssertEqual(whole.rows.count, whole.count)
        XCTAssertEqual(Set(whole.rows.map(\.id)).count, whole.count, "no row twice")
        for from in 0...whole.count {
            for to in from...whole.count {
                let part = list.page(of: id, open: open, rows: from..<to)
                XCTAssertEqual(part.rows, Array(whole.rows[from..<to]), "\(from)..<\(to)")
                XCTAssertEqual(part.made, to - from)
            }
        }
        XCTAssertEqual(list.page(of: id, open: open, rows: -5..<2).rows, Array(whole.rows.prefix(2)))
        XCTAssertEqual(list.page(of: id, open: open, rows: 5_000..<6_000).rows, [])
    }

    func testABigStructureMakesOnlyTheRowsOnScreen() throws {
        var list = StructureList()
        let id = try list.addStructure(named: "Big", (0..<10_000).map { field($0 * 8, "f\($0)", .pointer(nil)) })
        let middle = try XCTUnwrap(list.fields(of: id).dropFirst(5_000).first)
        try list.change([middle], StructureEdit(type: .pointer(StructureLink(id))))
        var open = StructureOpened()
        try open.open(StructureRowID([middle, middle]))
        let page = list.page(of: id, open: open, rows: 15_000..<15_040)
        XCTAssertEqual(page.count, 30_000)
        XCTAssertEqual(page.made, 40)
        XCTAssertEqual(page.rows.count, 40)
        XCTAssertEqual(page.rows.first?.field.name, "f4998", "5,001 rows, 5,001 of the first open one, then 4,998 of the second")
        XCTAssertEqual(page.rows.first?.depth, 3)
        XCTAssertEqual(page.pieces.map(\.size), [40 * 8], "one object, one piece")
    }

    func testAPointerOpenedAHundredLevelsDeep() throws {
        var list = StructureList()
        let id = try list.addStructure(named: "Node", [field(0, "next"), field(8, "n")])
        let next = try XCTUnwrap(list.fields(of: id).first)
        try list.change([next], StructureEdit(type: .pointer(StructureLink(id))))
        var open = StructureOpened()
        let deep = StructureRowID(Array(repeating: next, count: 100))
        try open.open(deep)
        let page = list.page(of: id, open: open, rows: 99..<102)
        XCTAssertEqual(page.count, 202)
        XCTAssertEqual(page.made, 3)
        XCTAssertEqual(page.rows.map(\.depth), [100, 101, 101])
        XCTAssertEqual(page.rows.last?.path, StructurePath(pointers: Array(repeating: 0, count: 100), offset: 8))
        XCTAssertNil(refusal { try open.open(StructureRowID(Array(repeating: next, count: 255))) })
        XCTAssertEqual(refusal { try open.open(StructureRowID(Array(repeating: next, count: 256))) }, .tooFarOpen(limit: 256))
        XCTAssertEqual(list.page(of: id, open: open, rows: 0..<1).count, 512)
    }

    func testAPointerIntoTheMiddleBeginsThere() throws {
        var list = StructureList()
        let other = try list.addStructure(named: "Other", [field(-8, "head"), field(0, "a"), field(8, "b", .value(.int64)), field(16, "c")])
        let main = try list.addStructure(named: "Main", [field(0, "p")])
        let p = try XCTUnwrap(list.fields(of: main).first)
        var open = StructureOpened()
        try open.open(StructureRowID([p]))
        let rows: [(Int64, [String])] = [
            (0, [".head@+0 → -8", ".a@+0 → +0", ".b@+0 → +8", ".c@+0 → +10"]),
            (8, [".b@+0 → +0", ".c@+0 → +8"]), (12, [".b@+0 → -4", ".c@+0 → +4"]), (16, [".c@+0 → +0"]),
            (100, [".head@+0 → -6C", ".a@+0 → -64", ".b@+0 → -5C", ".c@+0 → -54"]),
        ]
        for (into, wanted) in rows {
            try list.change([p], StructureEdit(type: .pointer(StructureLink(other, into: into))))
            let page = list.page(of: main, open: open, rows: 0..<10)
            XCTAssertEqual(drawn(page), ["p@+0"] + wanted, "\(into)")
            XCTAssertEqual(page.count, wanted.count + 1)
        }
    }

    func testFieldsOfOneObjectAreReadTogether() throws {
        var list = StructureList()
        let point = try list.addStructure(named: "Point", [field(0, "x"), field(4, "y")])
        let main = try list.addStructure(named: "Main", [
            field(0, "p", .pointer(StructureLink(point))), field(8, "in", .inner(point)), field(16, "u", .value(.int8)),
            field(16, "v"), field(24, "far", .bytes(65_536)), field(65_560, "next"),
        ])
        var open = StructureOpened()
        for id in list.fields(of: main).prefix(2) { try open.open(StructureRowID([id])) }
        let page = list.page(of: main, open: open, rows: 0..<100)
        XCTAssertEqual(drawn(page), ["p@+0", ".x@+0 → +0", ".y@+0 → +4", "in@+8", ".x@+8", ".y@+C", "u@+10", "v@+10",
                                     "far@+18", "next@+10018"])
        XCTAssertEqual(page.pieces, [
            StructurePage.Piece(path: StructurePath(pointers: [], offset: 0), size: 20),
            StructurePage.Piece(path: StructurePath(pointers: [], offset: 24), size: 65_536),
            StructurePage.Piece(path: StructurePath(pointers: [], offset: 65_560), size: 4),
            StructurePage.Piece(path: StructurePath(pointers: [0], offset: 0), size: 8),
        ])
        let answers: [[UInt8]?] = [Array(0..<20), nil, [1, 2, 3], Array(100..<108)]
        XCTAssertEqual((0..<page.rows.count).map { page.bytes(of: $0, in: answers) }, [
            Array(0..<8), Array(100..<104), Array(104..<108), nil, Array(8..<12), Array(12..<16), [16], Array(16..<20), nil, nil,
        ])
        XCTAssertNil(page.bytes(of: 0, in: []))
        XCTAssertNil(page.bytes(of: 99, in: answers))
        XCTAssertNil(page.bytes(of: -1, in: answers))
    }

    func testARowGoesIntoTheListOfValues() throws {
        let plain = StructurePath(pointers: [], offset: 0x20), behind = StructurePath(pointers: [0x18], offset: -8)
        XCTAssertEqual(PlaceText.whole(try plain.place(from: .library(.program, PlaceDistance(0x1000)))), "program+1020")
        XCTAssertEqual(PlaceText.whole(try plain.place(from: .address(0x4000))), "4020")
        XCTAssertEqual(refusal { _ = try behind.place(from: .address(0x4000)) }, .pointerNotRead)
        XCTAssertEqual(PlaceText.whole(try behind.place(from: .library(.program, .zero), followed: 0x9000)), "8FF8")
        XCTAssertEqual(refusal { _ = try behind.place(from: .address(0x4000), followed: 7) }, .noAddress)
        XCTAssertEqual(refusal { _ = try plain.place(from: .address(.max)) }, .noAddress)
        let endless = StructurePath(pointers: [], offset: Int128.max)
        XCTAssertEqual(refusal { _ = try endless.place(from: .address(0)) }, .noAddress)
        // Into the list with one call.
        var list = KeptList()
        let id = try list.add([KeptContent(name: "x", data: KeptData(place: try plain.place(from: .address(0x4000)), kind: .int32))]).first
        XCTAssertEqual(list.address(of: try XCTUnwrap(id)), .at(0x4020))
    }
}
