import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3406: what changed since, what is kept for it, and a new structure of the rows that did or did not.
final class ProcessMemoryStructureWatchTests: XCTestCase {
    private func refusal(_ body: () throws -> Void) -> StructureCompareRefusal? {
        do { try body(); return nil } catch { return error as? StructureCompareRefusal }
    }

    private func listRefusal(_ body: () throws -> Void) -> StructureRefusal? {
        do { try body(); return nil } catch { return error as? StructureRefusal }
    }

    /// Each column is the one piece of the page.
    private func cells(_ page: StructurePage, _ columns: [[UInt8]?], ids: [Int]? = nil) throws -> StructureCells {
        try StructureCells(page: page, columns: columns.enumerated().map { at, bytes in
            StructureColumn(id: ids?[at] ?? at, group: 0, pieces: [bytes])
        })
    }

    private func id(_ page: StructurePage, _ row: Int) throws -> StructureRowID { try XCTUnwrap(page.rows.dropFirst(row).first?.id) }

    // MARK: Changes

    func testOneTwoAndFiftyRounds() throws {
        let page = try StructureSample.page([.value(.uint8), .value(.uint8)])
        let a = try id(page, 0), b = try id(page, 1)
        var watch = StructureWatch()
        watch.see([try cells(page, [[1, 7], [2, 7]])])
        XCTAssertNil(watch.change(a, column: 0), "one round tells nothing")
        XCTAssertEqual(watch.rows(of: page, changed: true), [])
        XCTAssertEqual(watch.rows(of: page, changed: false), [], "nor that it did not change")
        watch.see([try cells(page, [[1, 7], [3, 7]])])
        XCTAssertNil(watch.change(a, column: 0))
        XCTAssertEqual(watch.change(a, column: 1), StructureChange(before: [2], times: 1, round: 2))
        XCTAssertNil(watch.change(b, column: 1))
        XCTAssertNil(watch.change(a, column: 9))
        XCTAssertEqual(watch.rows(of: page, changed: true), [0])
        XCTAssertEqual(watch.rows(of: page, changed: false), [1])
        // The first column changes in every even round, the second one no more.
        for round in 3...50 { watch.see([try cells(page, [[UInt8(round / 2), 7], [3, 7]])]) }
        XCTAssertEqual(watch.round, 50)
        XCTAssertEqual(watch.change(a, column: 0), StructureChange(before: [24], times: 24, round: 50))
        XCTAssertEqual(watch.change(a, column: 1), StructureChange(before: [2], times: 1, round: 2), "still the change of round 2")
        XCTAssertEqual(watch.rows(of: page, changed: false), [1])
    }

    func testACellThatCouldNotBeRead() throws {
        let page = try StructureSample.page([.value(.uint8)]), a = try id(page, 0)
        var watch = StructureWatch()
        func see(_ bytes: [UInt8]?) throws { watch.see([try cells(page, [bytes])]) }
        try see(nil)
        try see([1])
        XCTAssertNil(watch.change(a, column: 0), "the first value is no change")
        try see(nil)
        try see([])
        XCTAssertEqual(watch.rows(of: page, changed: false), [], "a hole is no second reading")
        try see([1])
        XCTAssertNil(watch.change(a, column: 0), "the same bytes again")
        XCTAssertEqual(watch.rows(of: page, changed: false), [0])
        try see(nil)
        try see([2])
        XCTAssertEqual(watch.change(a, column: 0), StructureChange(before: [1], times: 1, round: 7))
        try see(nil)
        XCTAssertEqual(watch.change(a, column: 0), StructureChange(before: [1], times: 1, round: 7), "a hole hides no change")
    }

    func testWhatIsAChangeOfEachType() throws {
        let page = try StructureSample.page([.text(4), .bytes(4), .value(.float)])
        var watch = StructureWatch()
        watch.see([try cells(page, [[65, 0, 1, 1] + [65, 0, 1, 1] + StructureSample.bytes(Float(1))])])
        watch.see([try cells(page, [[65, 0, 2, 2] + [65, 0, 2, 2] + StructureSample.bytes(Float(1).nextUp)])])
        XCTAssertEqual(watch.rows(of: page, changed: true), [1, 2], "not what lies behind the end of a text, but the smallest step")
        watch.see([try cells(page, [[66, 67, 0, 2] + [65, 0, 2, 2] + StructureSample.bytes(Float(1))])])
        XCTAssertEqual(watch.change(try id(page, 0), column: 0), StructureChange(before: [65], times: 1, round: 3))
    }

    func testAnotherTypeOrPlaceStartsAnew() throws {
        var list = StructureList()
        let id = try list.addStructure(named: "S", [StructureField(offset: 0, type: .pointer(nil))])
        let field = try XCTUnwrap(list.fields(of: id).first), row = StructureRowID([field])
        func page() -> StructurePage { list.page(of: id, open: StructureOpened(), rows: 0..<1) }
        func bytes(_ value: UInt64) -> [UInt8] { StructureSample.bytes(value) }
        var watch = StructureWatch()
        watch.see([try cells(page(), [bytes(1)])])
        watch.see([try cells(page(), [bytes(2)])])
        try list.change([field], StructureEdit(type: .pointer(StructureLink(id))))
        watch.see([try cells(page(), [bytes(3)])])
        XCTAssertEqual(watch.change(row, column: 0)?.times, 2, "where it leads is nothing new about its bytes")
        try list.change([field], StructureEdit(type: .value(.int64)))
        watch.see([try cells(page(), [bytes(4)])])
        XCTAssertNil(watch.change(row, column: 0))
        watch.see([try cells(page(), [bytes(5)])])
        XCTAssertEqual(watch.change(row, column: 0)?.times, 1)
        try list.change([field], StructureEdit(offset: 8))
        watch.see([try cells(page(), [bytes(6)])])
        XCTAssertNil(watch.change(row, column: 0), "other bytes")
    }

    // MARK: What is kept

    func testOnlyRowsOnScreenAndThoseAskedForAreKept() throws {
        var list = StructureList()
        let structure = try list.addStructure(named: "S", (0..<100).map { StructureField(offset: $0, type: .value(.uint8)) })
        func part(_ rows: Range<Int>, _ value: UInt8, ids: [Int] = [0]) throws -> StructureCells {
            let page = list.page(of: structure, open: StructureOpened(), rows: rows)
            return try cells(page, ids.map { _ in Array(repeating: value, count: rows.count) }, ids: ids)
        }
        let fields = list.fields(of: structure)
        let first = StructureRowID([try XCTUnwrap(fields.first)]), second = StructureRowID([try XCTUnwrap(fields.dropFirst().first)])
        var watch = StructureWatch()
        try watch.ask(for: [first])
        watch.see([try part(0..<10, 1)])
        watch.see([try part(0..<10, 2)])
        XCTAssertEqual(watch.rowCount, 10)
        watch.see([try part(50..<60, 2)])
        XCTAssertEqual(watch.rowCount, 11, "the screen, and the one that was asked for")
        XCTAssertNil(watch.change(second, column: 0), "gone from the screen, forgotten")
        XCTAssertEqual(watch.change(first, column: 0)?.times, 1)
        // Off screen it is followed in a part of its own; twice in one round it counts once.
        watch.see([try part(50..<60, 2), try part(0..<1, 3), try part(0..<1, 4)])
        XCTAssertEqual(watch.change(first, column: 0), StructureChange(before: [2], times: 2, round: 4))
        // Another object in the only column.
        watch.see([try part(50..<60, 2, ids: [1])])
        XCTAssertNil(watch.change(first, column: 0), "the column is gone")
        watch.see([try part(0..<1, 7, ids: [1])])
        XCTAssertNil(watch.change(first, column: 1))
        watch.see([try part(0..<1, 8, ids: [1])])
        XCTAssertEqual(watch.change(first, column: 1)?.before, [7])
        watch.see([])
        XCTAssertEqual(watch.change(first, column: 1)?.before, [7], "nothing on screen: the one asked for stays")
        XCTAssertEqual(watch.rowCount, 1)
        watch.stopAsking(for: [first])
        watch.see([])
        XCTAssertEqual(watch.rowCount, 0)
        XCTAssertEqual(watch.kept, 0)
    }

    func testForgetForgetsAllAtOnce() throws {
        let page = try StructureSample.page([.value(.uint8)]), a = try id(page, 0)
        var watch = StructureWatch()
        try watch.ask(for: [a])
        watch.see([try cells(page, [[1]])])
        watch.see([try cells(page, [[2]])])
        XCTAssertNotNil(watch.change(a, column: 0))
        watch.forget()
        XCTAssertNil(watch.change(a, column: 0))
        XCTAssertEqual([watch.round, watch.rowCount, watch.kept, watch.asked.count], [0, 0, 0, 0])
        watch.see([try cells(page, [[3]])])
        XCTAssertNil(watch.change(a, column: 0), "a first round again")
    }

    func testTheLimitsSayWhy() throws {
        let page = try StructureSample.page(Array(repeating: .value(.uint8), count: 4))
        var limits = StructureWatchLimits()
        limits.rows = 1
        // Room for three cells.
        limits.bytes = 3 * (StructureWatch.besides + 2)
        var watch = StructureWatch(limits: limits)
        let last = try id(page, 3)
        XCTAssertEqual(refusal { try watch.ask(for: [last, try id(page, 0)]) }, .tooManyWatched(limit: 1))
        XCTAssertEqual(watch.asked, [], "all or none")
        try watch.ask(for: [last])
        try watch.ask(for: [last])
        watch.see([try cells(page, [[1, 1, 1, 1]])])
        XCTAssertEqual(watch.shortage, .tooMuchKept(limit: limits.bytes))
        XCTAssertLessThanOrEqual(watch.kept, limits.bytes)
        watch.see([try cells(page, [[2, 2, 2, 2]])])
        XCTAssertEqual(watch.rows(of: page, changed: true), [0, 1, 3], "the one asked for comes first, then from the top")
        let small = try StructureSample.page([.value(.uint8)])
        watch.stopAsking(for: [last])
        watch.see([try cells(small, [[1]])])
        XCTAssertNil(watch.shortage, "there is room again")
        // The largest comparison of numbers fits.
        let usual = StructureWatchLimits()
        XCTAssertLessThanOrEqual(10_000 * StructureCells.mostColumns * (StructureWatch.besides + 2 * 8), usual.bytes)
    }

    // MARK: A new structure

    func testANewStructureIsOneActWithItsUndo() throws {
        var list = StructureList()
        let old = try list.addStructure(named: "S", (0..<4).map {
            StructureField(offset: $0 * 4, name: "f\($0)", type: .value(.uint32), show: .hex, color: .red)
        })
        let page = list.page(of: old, open: StructureOpened(), rows: 0..<4)
        func bytes(_ values: [UInt32]) -> [UInt8] { values.flatMap { StructureSample.bytes($0) } }
        func drawn(_ id: StructureID) -> [String] { list.fields(of: id).compactMap { list[$0] }.map { "\($0.name)@\($0.offset)" } }
        var watch = StructureWatch()
        watch.see([try cells(page, [bytes([1, 2, 3, 4])])])
        watch.see([try cells(page, [bytes([1, 9, 3, 9])])])
        let compared = try XCTUnwrap(StructureCompared(StructureCells(page: page, columns: [
            StructureColumn(id: 0, group: 0, pieces: [bytes([1, 2, 3, 4])]), StructureColumn(id: 1, group: 1, pieces: [bytes([1, 2, 5, 4])]),
        ])))
        let before = StructureLook(list)
        for (name, rows, wanted) in [("Changed", watch.rows(of: page, changed: true), ["f1@4", "f3@12"]),
                                     ("Unchanged", watch.rows(of: page, changed: false), ["f0@0", "f2@8"]),
                                     ("Apart", compared.rows(.betweenGroups), ["f2@8"])] {
            let new = try list.addStructure(named: name, of: rows, in: page)
            XCTAssertEqual(drawn(new), wanted)
            XCTAssertEqual(list.name(of: new), name)
            XCTAssertEqual(list.fields(of: new).first.flatMap { list[$0]?.show }, .hex)
            XCTAssertEqual(list.fields(of: new).first.flatMap { list[$0]?.color }, .red)
            XCTAssertEqual(list.undoAct, StructureAct(kind: .addStructures, count: 1))
            XCTAssertTrue(list.undo())
            XCTAssertEqual(StructureLook(list), before, "one undo takes all of it back")
            XCTAssertTrue(list.redo())
            XCTAssertEqual(drawn(new), wanted)
            XCTAssertTrue(list.undo())
        }
        XCTAssertEqual(listRefusal { _ = try list.addStructure(named: "None", of: [], in: page) }, .nothingChosen)
        XCTAssertEqual(listRefusal { _ = try list.addStructure(named: "None", of: [-1, 4], in: page) }, .nothingChosen)
        XCTAssertEqual(listRefusal { _ = try list.addStructure(named: " ", of: [0], in: page) }, .nameMissing)
        XCTAssertEqual(StructureLook(list), before)
    }

    func testRowsInsideAndBehindAPointer() throws {
        var list = StructureList()
        func field(_ offset: Int64, _ name: String, _ type: StructureType = .value(.int32)) -> StructureField {
            StructureField(offset: offset, name: name, type: type)
        }
        let point = try list.addStructure(named: "Point", [field(0, "x"), field(4, "y")])
        let main = try list.addStructure(named: "Main", [
            field(0, "n"), field(8, "in", .inner(point)), field(16, "p", .pointer(StructureLink(point))), field(24, "own", .pointer(nil)),
        ])
        let fields = list.fields(of: main)
        let own = try XCTUnwrap(fields.last)
        try list.addLocal([field(0, "deep"), field(4, "deeper")], to: own)
        var open = StructureOpened()
        for id in fields.dropFirst() { try open.open(StructureRowID([id])) }
        let page = list.page(of: main, open: open, rows: 0..<100)
        XCTAssertEqual(page.rows.map(\.field.name), ["n", "in", "x", "y", "p", "x", "y", "own", "deep", "deeper"])
        func made(_ rows: [Int]) throws -> [StructureField] {
            let new = try list.addStructure(named: "New", of: rows, in: page)
            return list.fields(of: new).compactMap { list[$0] }
        }
        XCTAssertEqual(try made([3]), [field(12, "y")], "at its place from the base")
        XCTAssertEqual(try made([1, 3]), [field(12, "y")], "the row of a structure inside has no value of its own")
        XCTAssertEqual(try made([5, 6]), [field(16, "p", .pointer(StructureLink(point)))], "the pointer that leads there, once")
        XCTAssertEqual(try made([4, 6]).count, 1)
        XCTAssertEqual(try made([8, 0, 9]), [field(0, "n"), field(24, "own", .pointer(nil))], "a structure of one field stays with it")
        XCTAssertNotNil(list[own]?.type.structure)
        let inner = try XCTUnwrap(StructureCompared(StructureCells(page: page, columns: [
            StructureColumn(id: 0, group: 0, pieces: page.pieces.map { Array(repeating: 1, count: $0.size) }),
        ])))
        XCTAssertEqual((0..<4).map { inner.answer(row: $0, group: 0) }, [.alike, .nothing, .alike, .alike])
        // The page is older than the list.
        try list.delete([own])
        XCTAssertEqual(listRefusal { _ = try made([8]) }, .noSuchField)
    }
}
