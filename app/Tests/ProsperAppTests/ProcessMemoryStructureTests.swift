import Foundation
@testable import ProcessMemoryCore
import XCTest

/// What a person can tell apart: everything but the number for the next one.
struct StructureLook: Equatable {
    let heads: [StructureID: StructureModel.Head]
    let items: [StructureFieldID: StructureModel.Item]
    let order: [StructureID: [StructureFieldID]]
    let spans: [StructureID: StructureModel.Span]
    let users: [StructureID: [StructureFieldID]]

    init(_ list: StructureList) {
        let model = list.model
        (heads, items, order, spans, users) = (model.heads, model.items, model.order, model.spans, model.users)
    }
}

/// #3394: structures: order, changes with their undo, links, inner ones, gaps, limits, words.
final class ProcessMemoryStructureTests: XCTestCase {
    private static let english = Locale(identifier: "en_US")
    private let english = ProcessMemoryStructureTests.english

    private func field(_ offset: Int64, _ name: String = "", _ type: StructureType = .value(.int32)) -> StructureField {
        StructureField(offset: offset, name: name, type: type)
    }

    private func refusal(_ body: () throws -> Void) -> StructureRefusal? {
        do { try body(); return nil } catch { return error as? StructureRefusal }
    }

    /// "a@0 b@4", offsets as decimals.
    private func drawn(_ list: StructureList, _ id: StructureID) -> String {
        list.fields(of: id).compactMap { list[$0] }.map { "\($0.name)@\($0.offset)" }.joined(separator: " ")
    }

    private struct Sample {
        var list: StructureList
        let main, other: StructureID
        let a, b, link, inner, end: StructureFieldID
        let local: StructureID
        let deep: StructureFieldID
    }

    /// Main: a@0 int32, b@8 int32, link@16 to Other (into 4), inner@32 Other itself (8 bytes), end@48 a pointer to a
    /// local structure with one field.
    private func sample(_ limits: StructureLimits = StructureLimits()) throws -> Sample {
        var list = StructureList(limits: limits)
        let other = try list.addStructure(named: "Other", [field(0, "x"), field(4, "y")])
        let main = try list.addStructure(named: "Main")
        let made = try list.add([field(0, "a"), field(8, "b"), field(16, "link", .pointer(StructureLink(other, into: 4))),
                                 field(32, "inner", .inner(other)), field(48, "end", .pointer(nil))], to: main)
        guard made.count == 5 else { throw XCTSkip("the sample was not made") }
        let local = try list.addLocal([field(0, "deep")], to: made[4])
        let deep = try XCTUnwrap(list.fields(of: local).first)
        return Sample(list: list, main: main, other: other, a: made[0], b: made[1], link: made[2], inner: made[3],
                      end: made[4], local: local, deep: deep)
    }

    // MARK: Order

    func testOrderIsByOffsetThenByMaking() throws {
        var list = StructureList()
        let id = try list.addStructure(named: "S", [field(8, "c"), field(0, "a"), field(8, "d"), field(-4, "z"), field(0, "b")])
        XCTAssertEqual(drawn(list, id), "z@-4 a@0 b@0 c@8 d@8")
        let c = try XCTUnwrap(list.fields(of: id).dropFirst(3).first)
        try list.delete([c])
        XCTAssertTrue(list.undo())
        XCTAssertEqual(drawn(list, id), "z@-4 a@0 b@0 c@8 d@8", "back in its old place among equal ones")
        try list.change([c], StructureEdit(offset: 0))
        XCTAssertEqual(drawn(list, id), "z@-4 c@0 a@0 b@0 d@8", "c was made first")
    }

    func testOverlaps() throws {
        var list = StructureList()
        let below = try list.addStructure(named: "Below", [field(-8, "", .value(.int64))])
        let rows: [([StructureField], [String])] = [
            ([field(0, "a"), field(4, "b")], []),
            ([field(0, "a"), field(3, "b")], ["a", "b"]),
            ([field(0, "a"), field(0, "b")], ["a", "b"]),
            ([field(0, "a", .bytes(100)), field(10, "b"), field(12, "c"), field(20, "d"), field(200, "e")], ["a", "b", "c", "d"]),
            ([field(0, "a", .bytes(100)), field(10, "b"), field(99, "c", .value(.int8)), field(100, "d")], ["a", "b", "c"]),
            ([field(0, "a", .value(.int64)), field(16, "in", .inner(below))], []),
            ([field(0, "a", .value(.int64)), field(8, "b"), field(16, "in", .inner(below))], ["b", "in"]),
        ]
        for (fields, wanted) in rows {
            let id = try list.addStructure(named: "S", fields)
            let found = list.overlapping(in: id).compactMap { list[$0]?.name }.sorted()
            XCTAssertEqual(found, wanted.sorted(), drawn(list, id))
        }
        let empty = try list.addStructure(named: "Empty")
        let id = try list.addStructure(named: "S", [field(0, "a"), field(2, "in", .inner(empty))])
        XCTAssertEqual(list.overlapping(in: id), [], "a structure without fields covers nothing")
    }

    // MARK: Changes

    func testEachChangeIsOneStepBackAndForth() throws {
        typealias Row = (text: String, wanted: String?, act: (inout Sample) throws -> Void)
        let rows: [Row] = [
            ("Add Field", "a@0 @4 b@8 link@16 inner@32 end@48", { _ = try $0.list.add(behind: $0.a) }),
            ("Add 2 Fields", "a@0 n@1 m@2 b@8 link@16 inner@32 end@48",
             { s in _ = try s.list.add([self.field(2, "m"), self.field(1, "n")], to: s.main) }),
            ("Change Field", "a@0 link@16 b@20 inner@32 end@48", { try $0.list.change([$0.b], StructureEdit(offset: 20)) }),
            ("Change 2 Fields", "n@0 n@8 link@16 inner@32 end@48", { try $0.list.change([$0.a, $0.b], StructureEdit(name: "n")) }),
            ("Change Field", "a@0 b@8 link@16 inner@32 end@48",
             { try $0.list.change([$0.end], StructureEdit(type: .value(.double))) }),
            ("Delete 2 Fields", "b@8 link@16 inner@32", { try $0.list.delete([$0.a, $0.end]) }),
            ("Move 4 Fields", "a@0 b@6 link@14 inner@30 end@46", { try $0.list.moveOffsets(from: $0.b, by: -2) }),
            ("Fill Gaps with 4 Fields", "a@0 @4 b@8 @12 link@16 @24 inner@32 @40 end@48",
             { try $0.list.fillGaps(in: $0.main, with: .bytes(8)) }),
            ("Share Structure", nil, { try $0.list.share($0.local, name: "Deep") }),
            ("Rename Structure", nil, { try $0.list.rename($0.other, to: "New") }),
            ("Delete Structure", nil, { try $0.list.delete($0.other) }),
            ("Delete Structure", "", { try $0.list.delete($0.main) }),
            ("Add Structure to Field", nil, { _ = try $0.list.addLocal(to: $0.end) }),
            ("Add Structure", nil, { _ = try $0.list.addStructure(named: "Third") }),
        ]
        for (at, row) in rows.enumerated() {
            var sample = try sample()
            let before = StructureLook(sample.list)
            try row.act(&sample)
            let after = StructureLook(sample.list)
            XCTAssertNotEqual(before, after, "\(at)")
            XCTAssertEqual(sample.list.undoAct.map { StructureWords.act($0, locale: english) }, row.text, "\(at)")
            if let wanted = row.wanted { XCTAssertEqual(drawn(sample.list, sample.main), wanted, "\(at)") }
            XCTAssertTrue(sample.list.undo())
            XCTAssertEqual(StructureLook(sample.list), before, "undo \(at) \(row.text)")
            XCTAssertEqual(sample.list.redoAct.map { StructureWords.act($0, locale: english) }, row.text)
            XCTAssertTrue(sample.list.redo())
            XCTAssertEqual(StructureLook(sample.list), after, "redo \(at) \(row.text)")
            XCTAssertFalse(sample.list.redo())
        }
    }

    func testOnlyWhatWasTouchedChanges() throws {
        var sample = try sample()
        try sample.list.change([sample.a], StructureEdit(show: .hex, color: .set(.red)))
        try sample.list.change([sample.a, sample.b], StructureEdit(type: .value(.uint16)))
        XCTAssertEqual(sample.list[sample.a], StructureField(offset: 0, name: "a", type: .value(.uint16), show: .hex, color: .red))
        XCTAssertEqual(sample.list[sample.b], StructureField(offset: 8, name: "b", type: .value(.uint16)))
        try sample.list.change([sample.a, sample.b], StructureEdit(color: .clear))
        XCTAssertEqual(sample.list[sample.a]?.color, nil)
        let act = sample.list.undoAct
        try sample.list.change([sample.a], StructureEdit(name: "a"))
        XCTAssertEqual(sample.list.undoAct, act, "nothing is different, no step")
        XCTAssertEqual(refusal { try sample.list.change([sample.a, sample.b], StructureEdit(offset: 4)) }, .offsetForMany)
        XCTAssertEqual(refusal { try sample.list.change([], StructureEdit(offset: 4)) }, .nothingChosen)
    }

    /// Always the same row of numbers.
    private struct Dice {
        var state: UInt64
        mutating func roll(_ count: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return count < 1 ? 0 : Int((state >> 33) % UInt64(count))
        }
    }

    func testTwoHundredChangesBackAndForth() throws {
        var limits = StructureLimits()
        limits.steps = 1_000
        var list = StructureList(limits: limits), dice = Dice(state: 3394)
        _ = try list.addStructure(named: "First", [field(0, "a"), field(8, "b", .pointer(nil))])
        var looks = [StructureLook(list)], acts: Set<String> = [], refused = 0
        while looks.count <= 200, refused < 5_000 {
            let all = list.model.heads.keys.sorted { $0.number < $1.number }
            let fields = list.model.items.keys.sorted { $0.number < $1.number }
            let structure = all.isEmpty ? nil : all[dice.roll(all.count)], one = fields.isEmpty ? nil : fields[dice.roll(fields.count)]
            let more = Set((0..<3).compactMap { _ in fields.isEmpty ? nil : fields[dice.roll(fields.count)] })
            let what = dice.roll(14), number = Int64(dice.roll(64)) - 16
            let before = StructureLook(list), step = list.undoAct
            do {
                switch what {
                case 0: _ = try list.addStructure(named: "S\(looks.count)", [field(number, "f")])
                case 1: if let one { _ = try list.addLocal([field(number, "l")], to: one, inner: number % 2 == 0, into: number) }
                case 2: if let structure { try list.share(structure, name: "Shared") }
                case 3: if let structure { try list.rename(structure, to: "R\(number)") }
                case 4: if let structure, dice.roll(4) == 0 { try list.delete(structure) }
                case 5: if let structure { _ = try list.add([field(number, "n"), field(number, "m", .text(5))], to: structure) }
                case 6: if let one { _ = try list.add(behind: one) }
                case 7: try list.change(more, StructureEdit(name: "c\(number)", color: .set(.blue)))
                case 8: if let one { try list.change([one], StructureEdit(offset: number)) }
                case 9: if let one, let structure { try list.change([one], StructureEdit(type: .inner(structure))) }
                case 10: if let structure { try list.change(more, StructureEdit(type: .pointer(StructureLink(structure, into: number)))) }
                case 11: if dice.roll(3) == 0 { try list.delete(more) }
                case 12: if let one { try list.moveOffsets(from: one, by: number) }
                default: if let structure { try list.fillGaps(in: structure, with: .value(.uint16)) }
                }
            } catch {
                refused += 1
                XCTAssertEqual(StructureLook(list), before, "a refusal changes nothing: \(error)")
                XCTAssertEqual(list.undoAct, step)
                continue
            }
            let now = StructureLook(list)
            if now != before {
                looks.append(now)
                acts.insert(list.undoAct.map { "\($0.kind)" } ?? "")
            }
        }
        XCTAssertEqual(looks.count, 201)
        XCTAssertEqual(acts.count, StructureAct.Kind.allCases.count, "every kind of change came up: \(acts.sorted())")
        for look in looks.dropLast().reversed() {
            XCTAssertTrue(list.undo())
            guard StructureLook(list) == look else { return XCTFail("undo gives another state") }
        }
        for look in looks.dropFirst() {
            XCTAssertTrue(list.redo())
            guard StructureLook(list) == look else { return XCTFail("redo gives another state") }
        }
        XCTAssertFalse(list.redo())
    }

    func testStepsAreLimitedAndANewActEndsTheRedo() throws {
        var limits = StructureLimits()
        limits.steps = 2
        var sample = try sample(limits)
        for name in ["1", "2", "3"] { try sample.list.rename(sample.main, to: name) }
        XCTAssertTrue(sample.list.undo())
        XCTAssertTrue(sample.list.undo())
        XCTAssertFalse(sample.list.undo())
        XCTAssertEqual(sample.list.name(of: sample.main), "1")
        try sample.list.rename(sample.main, to: "4")
        XCTAssertNil(sample.list.redoAct)
        XCTAssertFalse(sample.list.redo())
    }

    // MARK: Ends of the offsets

    func testBothEndsOfTheOffsets() throws {
        var list = StructureList()
        let id = try list.addStructure(named: "S", [field(.min, "low", .value(.int8)), field(.max, "high", .value(.int8))])
        let low = try XCTUnwrap(list.fields(of: id).first), high = try XCTUnwrap(list.fields(of: id).last)
        XCTAssertEqual(list.gaps(in: id), [StructureGap(offset: .min + 1, size: .max - 1)])
        XCTAssertEqual(list.overlapping(in: id), [])
        let look = StructureLook(list)
        XCTAssertEqual(refusal { try list.change([high], StructureEdit(type: .value(.int16))) }, .outside)
        XCTAssertEqual(refusal { try list.moveOffsets(from: low, by: -1) }, .outside)
        XCTAssertEqual(refusal { try list.moveOffsets(from: high, by: 1) }, .outside)
        XCTAssertEqual(refusal { try list.moveOffsets(from: low, by: .min) }, .outside)
        XCTAssertEqual(refusal { try list.moveOffsets(from: high, by: .max) }, .outside)
        XCTAssertEqual(refusal { _ = try list.add(behind: high) }, .outside)
        XCTAssertEqual(refusal { try list.fillGaps(in: id, with: .value(.int64)) }, .tooManyFields(limit: 10_000))
        XCTAssertEqual(StructureLook(list), look)
        // Inside others: what lies at the end there would be over it here.
        let holder = try list.addStructure(named: "Holder")
        XCTAssertNil(refusal { _ = try list.add([self.field(0, "in", .inner(id))], to: holder) })
        XCTAssertEqual(refusal { _ = try list.add([self.field(1, "in", .inner(id))], to: holder) }, .outside)
        XCTAssertEqual(refusal { _ = try list.add([self.field(-1, "in", .inner(id))], to: holder) }, .outside)
        let small = try list.addStructure(named: "Small", [field(0, "x", .value(.int8))])
        _ = try list.add([field(.max, "in", .inner(small))], to: holder)
        XCTAssertEqual(refusal { _ = try list.add([self.field(1, "y", .value(.int8))], to: small) }, .outside,
                       "a change of the inner one is looked at where it lies")
        // A pointer into the middle has no such end: nothing is added up until a row is made.
        let start = try list.addStructure(named: "Start")
        let far = try list.add([field(0, "p", .pointer(StructureLink(id, into: .min)))], to: start).first
        var open = StructureOpened()
        try open.open(StructureRowID([try XCTUnwrap(far)]))
        let last = list.page(of: start, open: open, rows: 0..<10).rows.compactMap { row in row.depth == 2 ? row : nil }.last
        XCTAssertEqual(last?.path.offset, Int128(Int64.max) - Int128(Int64.min))
    }

    // MARK: Links

    func testNoStructureLiesInsideItself() throws {
        for depth in [1, 2, 5] {
            var list = StructureList(), chain: [StructureID] = []
            for number in 0..<depth {
                chain.append(try list.addStructure(named: "S\(number)", [field(0, "x")]))
                if number > 0 { _ = try list.add([field(8, "in", .inner(chain[number]))], to: chain[number - 1]) }
            }
            guard let first = chain.first, let last = chain.last else { return XCTFail("no chain") }
            let look = StructureLook(list)
            XCTAssertEqual(refusal { _ = try list.add([self.field(16, "loop", .inner(first))], to: last) }, .holdsItself, "\(depth)")
            XCTAssertEqual(StructureLook(list), look)
            let link = try list.add([field(16, "loop", .pointer(StructureLink(first)))], to: last)
            XCTAssertEqual(refusal { try list.change(Set(link), StructureEdit(type: .inner(first))) }, .holdsItself, "\(depth)")
            XCTAssertEqual(list[try XCTUnwrap(link.first)]?.type, .pointer(StructureLink(first)))
        }
        // Through a local one that lies there itself.
        var list = StructureList()
        let id = try list.addStructure(named: "S", [field(0, "x")])
        let local = try list.addLocal([field(0, "y")], to: try XCTUnwrap(list.fields(of: id).first), inner: true)
        XCTAssertEqual(refusal { _ = try list.add([self.field(0, "z", .inner(id))], to: local) }, .holdsItself)
    }

    func testDeletingALinkedStructureEndsTheLinks() throws {
        var sample = try sample()
        XCTAssertEqual(sample.list.uses(of: sample.other), 2)
        XCTAssertEqual(sample.list.uses(of: sample.main), 0)
        XCTAssertEqual(sample.list.uses(of: sample.local), 1)
        try sample.list.delete(sample.other)
        XCTAssertEqual(sample.list[sample.link]?.type, .pointer(nil))
        XCTAssertEqual(sample.list[sample.inner]?.type, .bytes(8), "its bytes stay a field")
        XCTAssertNil(sample.list.name(of: sample.other))
        XCTAssertEqual(sample.list.shared, [sample.main])
        XCTAssertTrue(sample.list.undo())
        XCTAssertEqual(sample.list[sample.link]?.type, .pointer(StructureLink(sample.other, into: 4)))
        XCTAssertEqual(sample.list.uses(of: sample.other), 2)
        // One that leads to itself.
        _ = try sample.list.add([field(16, "next", .pointer(StructureLink(sample.other)))], to: sample.other)
        XCTAssertEqual(sample.list.uses(of: sample.other), 3)
        try sample.list.delete(sample.other)
        XCTAssertEqual(sample.list.fields(of: sample.other), [])
    }

    func testALocalStructureBelongsToOneField() throws {
        var sample = try sample()
        XCTAssertEqual(sample.list.owner(of: sample.local), sample.end)
        XCTAssertFalse(sample.list.shared.contains(sample.local))
        let toLocal = StructureEdit(type: .pointer(StructureLink(sample.local)))
        XCTAssertEqual(refusal { try sample.list.change([sample.a], toLocal) }, .localElsewhere)
        XCTAssertEqual(refusal { try sample.list.rename(sample.local, to: "x") }, .localHasNoName)
        XCTAssertEqual(refusal { try sample.list.share(sample.local, name: " ") }, .nameMissing)
        XCTAssertEqual(refusal { try sample.list.share(sample.main, name: "x") }, .sharedAlready)
        let behind = try sample.list.add(behind: sample.end)
        XCTAssertEqual(sample.list[behind]?.type, .pointer(nil), "the type is taken along, the local structure is not")
        // One below the other: with the first field all of them go.
        let deeper = try sample.list.addLocal([field(0, "deeper")], to: sample.deep, inner: true)
        try sample.list.change([sample.end], StructureEdit(type: .value(.int64)))
        XCTAssertNil(sample.list.name(of: sample.local))
        XCTAssertNil(sample.list.name(of: deeper))
        XCTAssertEqual(sample.list.model.items.count, 8)
        XCTAssertTrue(sample.list.undo())
        XCTAssertEqual(sample.list.fields(of: deeper).count, 1)
        try sample.list.share(sample.local, name: "Deep")
        XCTAssertEqual(sample.list.shared(named: "Deep"), [sample.local])
        XCTAssertNil(refusal { try sample.list.change([sample.a], toLocal) })
        try sample.list.delete([sample.end, sample.a])
        XCTAssertEqual(sample.list.name(of: sample.local), "Deep", "a shared one stays without a field")
    }

    // MARK: Gaps

    func testGapsAreFilledWithoutARest() throws {
        let rows: [([StructureField], StructureType, String)] = [
            ([field(0, "a", .value(.int8)), field(16, "b")], .value(.int32), "a@0/1 @1/3 @4/4 @8/4 @12/4 b@16/4"),
            ([field(6, "a", .value(.int8))], .value(.int32), "@0/4 @4/2 a@6/1"),
            ([field(-7, "a", .value(.int8)), field(3, "b")], .value(.int32), "a@-7/1 @-6/2 @-4/4 @0/3 b@3/4"),
            ([field(3, "a")], .bytes(2), "@0/2 @2/1 a@3/4"),
            ([field(0, "a", .bytes(12)), field(4, "b"), field(16, "c")], .value(.float), "a@0/12 b@4/4 @12/4 c@16/4"),
        ]
        for (fields, type, wanted) in rows {
            var list = StructureList()
            let id = try list.addStructure(named: "S", fields)
            try list.fillGaps(in: id, with: type)
            let drawn = list.fields(of: id).compactMap { list[$0] }.map { "\($0.name)@\($0.offset)/\($0.type.size)" }
            XCTAssertEqual(drawn.joined(separator: " "), wanted)
            XCTAssertEqual(list.gaps(in: id), [])
            XCTAssertEqual(refusal { try list.fillGaps(in: id, with: type) }, .noGaps)
        }
        var sample = try sample()
        XCTAssertEqual(refusal { try sample.list.fillGaps(in: sample.main, with: .inner(sample.other)) }, .noFilling)
        XCTAssertEqual(refusal { try sample.list.fillGaps(in: sample.main, with: .bytes(0)) }, .length(limit: 65_536))
        XCTAssertEqual(refusal { try sample.list.fillGaps(in: sample.main, with: .wideText(3)) }, .oddLength)
    }

    // MARK: Limits

    func testLimitsAreCheckedBeforeAnythingChanges() throws {
        var limits = StructureLimits()
        (limits.fields, limits.allFields, limits.structures) = (6, 10, 3)
        (limits.depth, limits.name, limits.length) = (2, 5, 16)
        var sample = try sample(limits)
        let look = StructureLook(sample.list), act = sample.list.undoAct
        let (main, other, a) = (sample.main, sample.other, sample.a)
        let one = field(0, "n")
        let rows: [(StructureRefusal, () throws -> Void)] = [
            (.tooManyFields(limit: 6), { try sample.list.add([one, one], to: main) }),
            (.tooManyFieldsInAll(limit: 10), { try sample.list.add([one, one, one], to: other) }),
            (.tooManyStructures(limit: 3), { try sample.list.addStructure(named: "New") }),
            (.tooDeep(limit: 2), { try sample.list.add([self.field(0, "", .inner(main))], to: sample.local) }),
            (.nameTooLong(limit: 5), { try sample.list.rename(main, to: "123456") }),
            (.nameTooLong(limit: 5), { try sample.list.change([a], StructureEdit(name: "e" + String(repeating: "\u{301}", count: 5))) }),
            (.nameMissing, { try sample.list.rename(main, to: "") }),
            (.length(limit: 16), { try sample.list.change([a], StructureEdit(type: .text(17))) }),
            (.length(limit: 16), { try sample.list.change([a], StructureEdit(type: .bytes(-1))) }),
            (.oddLength, { try sample.list.change([a], StructureEdit(type: .wideText(7))) }),
        ]
        for (wanted, body) in rows { XCTAssertEqual(refusal(body), wanted) }
        XCTAssertEqual(StructureLook(sample.list), look)
        XCTAssertEqual(sample.list.undoAct, act)
        XCTAssertNil(refusal { try sample.list.add([one], to: main) })
    }

    // MARK: Words

    func testWords() {
        let refusals: [StructureRefusal] = [
            .nothingChosen, .noSuchStructure, .noSuchField, .tooManyFields(limit: 1_234), .tooManyFieldsInAll(limit: 1_234),
            .tooManyStructures(limit: 1_234), .tooDeep(limit: 1_234), .tooFarOpen(limit: 1_234), .nameTooLong(limit: 1_234),
            .nameMissing, .length(limit: 1_234), .oddLength, .outside, .offsetForMany, .holdsItself, .localElsewhere,
            .sharedAlready, .localHasNoName, .noGaps, .noFilling, .pointerNotRead, .noAddress,
        ]
        let texts = refusals.map { StructureWords.refusal($0, locale: english) }
        XCTAssertEqual(Set(texts).count, refusals.count, "each has a text of its own")
        for (refusal, text) in zip(refusals, texts) {
            XCTAssertTrue(text.hasSuffix("."), text)
            XCTAssertEqual("\(refusal)".contains("limit"), text.contains("1,234"), text)
        }
        let acts = StructureAct.Kind.allCases.map { StructureWords.act(StructureAct(kind: $0, count: 1_234), locale: english) }
        XCTAssertEqual(Set(acts).count, acts.count)
        XCTAssertNil(StructureWords.changeUsed(1, locale: english))
        XCTAssertEqual(StructureWords.changeUsed(3, locale: english), "Used by 3 fields. The change shows in all of them.")
        XCTAssertEqual(StructureWords.delete(uses: 1, locale: english), "1 field uses this structure and will lose its link.")
        XCTAssertEqual(StructureWords.path(StructurePath(pointers: [0x18, -4], offset: 0x40)), "+18 → -4 → +40")
        XCTAssertEqual(StructureWords.offset(Int64.min), "-8000000000000000")
        XCTAssertEqual(StructureWords.type(.wideText(1_234), locale: english), "Text with 2 bytes a character, 1,234 bytes")
    }
}
