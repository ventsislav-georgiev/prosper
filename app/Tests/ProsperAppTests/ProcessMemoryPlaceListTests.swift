import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3165: rows whose address is worked out: states, late answers, plans, undo, moving and shifting. No program.
final class ProcessMemoryPlaceListTests: XCTestCase {
    private let english = Locale(identifier: "en_US")

    private func distance(_ value: Int64) -> PlaceDistance { PlaceDistance(value) }

    private func row(_ name: String, _ place: KeptPlace, _ kind: ValueType = .int32) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: place, kind: kind))
    }

    private func bytes(_ value: Int32) -> [UInt8] { withUnsafeBytes(of: value) { Array($0) } }

    /// The program at `game`, libfoo at `foo` when it is loaded.
    private func loaded(_ game: UInt64, foo: UInt64?, _ number: UInt64) -> PlaceLibraries {
        PlaceLibraries([PlaceEntry(name: "Game \(number)", path: "/x/Game \(number)", start: game, size: 0x1000, isProgram: true)]
            + (foo.map { [PlaceEntry(name: "libfoo.dylib", path: "/x/libfoo.dylib", start: $0, size: 0x1000)] } ?? []),
                       number: number)
    }

    /// g: program+10 (field: +4 (deep: -2)); f: libfoo.dylib+8; n: 5000; group (in: +4).
    private func sample() throws -> (KeptList, [String: KeptID]) {
        var list = KeptList(), ids: [String: KeptID] = [:]
        list.setLibraries(loaded(0x1000, foo: 0x9000, 1))
        let rows: [(KeptContent, String?)] = [
            (row("g", .library(.program, distance(0x10))), nil), (row("field", .afterParent(distance(4))), "g"),
            (row("deep", .afterParent(distance(-2)), .uint8), "field"),
            (row("f", .library(.named("libfoo.dylib"), distance(8))), nil), (row("n", .address(0x5000)), nil),
            (KeptContent(name: "group", data: nil), nil), (row("in", .afterParent(distance(4))), "group"),
        ]
        for (content, parent) in rows {
            let spot = try parent.map { KeptSpot.into(try XCTUnwrap(ids[$0])) } ?? .end
            ids[content.name] = try XCTUnwrap(try list.add([content], at: spot).first)
        }
        return (list, ids)
    }

    private func states(_ list: KeptList, _ ids: [String: KeptID]) -> [String: PlaceState] {
        ids.compactMapValues { list.address(of: $0) }
    }

    private func refusal(_ body: () throws -> Void) -> KeptRefusal? {
        do { try body(); return nil } catch { return error as? KeptRefusal }
    }

    private func read(_ list: inout KeptList, _ value: Int32 = 7) {
        let reads = list.reads(for: 0..<list.shown.count)
        list.take(reads.pieces.map { Array((bytes(value) + bytes(0)).prefix($0.size)) }, for: reads)
    }

    private func plan(_ undo: KeptUndo) -> KeptPlan? { if case .write(let plan) = undo { plan } else { nil } }

    // MARK: Working out

    func testRowsFollowTheirLibrariesAndSayWhyTheyHaveNoAddress() throws {
        let (made, ids) = try sample()
        var list = made
        var wanted: [String: PlaceState] = ["g": .at(0x1010), "field": .at(0x1014), "deep": .at(0x1012), "f": .at(0x9008),
                                            "n": .at(0x5000), "in": .nowhere(.noParentAddress)]
        XCTAssertEqual(states(list, ids), wanted)
        read(&list)
        let act = list.undoAct, tree = list.tree
        // Another start, another file name: the program is still the program.
        list.setLibraries(loaded(0x7000, foo: nil, 2))
        (wanted["g"], wanted["field"], wanted["deep"], wanted["f"]) = (.at(0x7010), .at(0x7014), .at(0x7012), .nowhere(.notLoaded))
        XCTAssertEqual(states(list, ids), wanted)
        XCTAssertEqual(list.undoAct, act, "no act")
        XCTAssertEqual(list.tree, tree)
        XCTAssertEqual(ids["g"].flatMap { list.state(of: $0) }, .notRead, "read elsewhere")
        XCTAssertEqual(ids["n"].flatMap { list.state(of: $0) }, .bytes(bytes(7)), "did not move")
        XCTAssertEqual(ids["f"].flatMap { list.state(of: $0) }, .nowhere(.notLoaded))
        XCTAssertEqual(ids["f"].map { KeptWords.spoken($0, in: list, locale: english) },
                       "f, The library is not loaded, Whole number, 4 bytes")

        let end = PlaceLibraries([PlaceEntry(name: "g", path: "/x/g", start: .max - 0x12, size: 9, isProgram: true)], number: 3)
        list.setLibraries(end)
        // Four bytes at the last-but-two address would run over the end, and so nothing can count from them.
        wanted["g"] = .nowhere(.pastEnd)
        (wanted["field"], wanted["deep"]) = (.nowhere(.noParentAddress), .nowhere(.noParentAddress))
        XCTAssertEqual(states(list, ids), wanted)
        try list.setKind([try XCTUnwrap(ids["g"])], .uint8)
        XCTAssertEqual(ids["g"].flatMap { list.address(of: $0) }, .at(.max - 2), "one byte fits")
        list.programEnded()
        XCTAssertEqual(ids["g"].flatMap { list.address(of: $0) }, .nowhere(.notLoaded))
        list.setLibraries(end)
        XCTAssertEqual(ids["g"].flatMap { list.address(of: $0) }, .at(.max - 2), "the same number, another program")
    }

    func testRowsWithoutAnAddressAreNeverReadPlannedOrSortedAmongTheOthers() throws {
        let (made, ids) = try sample()
        var list = made
        list.setLibraries(loaded(0x7000, foo: nil, 2))
        let f = try XCTUnwrap(ids["f"]), n = try XCTUnwrap(ids["n"]), inside = try XCTUnwrap(ids["in"])
        XCTAssertEqual(list.reads(for: 0..<99).pieces.map(\.address), [0x7010, 0x7014, 0x7012, 0x5000])
        let plan = try list.plan("5", for: [f, n, inside], locale: english)
        XCTAssertEqual(plan.writes.map(\.address), [0x5000])
        XCTAssertEqual(plan.missed, [KeptMissed(row: f, reason: .nowhere(.notLoaded)),
                                     KeptMissed(row: inside, reason: .nowhere(.noParentAddress))])
        list.finish(plan, [n: .done(old: bytes(1))])
        XCTAssertEqual(list.note(of: f).map(KeptWords.note), "Not changed. The library is not loaded.")
        for (descending, first) in [(false, "n"), (true, "g")] {
            list.order(by: .address, descending: descending, locale: english)
            XCTAssertEqual(list.children(of: nil).first, ids[first])
            XCTAssertEqual(list.children(of: nil).last, ids["group"])
            XCTAssertEqual(list.children(of: nil).dropLast().last, f, "without an address behind the others, both ways")
        }
        // Two texts, one place in memory.
        let twin = try XCTUnwrap(try list.add([row("twin", .address(0x7010))]).first), g = try XCTUnwrap(ids["g"])
        XCTAssertEqual(try list.plan("5", for: [twin, g], locale: english).missed.map(\.reason), [.sameBytes])
        XCTAssertEqual(list.reads(for: 0..<99).pieces.count { $0.address == 0x7010 }, 1)
    }

    // MARK: Late answers and undo

    func testNothingPlannedForTheOldAddressCountsAtARowThatMoved() throws {
        /// Each moves "field" from 0x1014 to somewhere else.
        let moves: [(String, (inout KeptList, [String: KeptID]) throws -> Void)] = [
            ("libraries", { list, _ in list.setLibraries(self.loaded(0x7000, foo: 0x9000, 2)) }),
            ("own place", { list, ids in try list.setPlace([XCTUnwrap(ids["field"])], .address(0x20)) }),
            ("the parent's place", { list, ids in try list.setPlace([XCTUnwrap(ids["g"])], .address(0x20)) }),
            ("another parent", { list, ids in try list.move([XCTUnwrap(ids["field"])], to: .into(XCTUnwrap(ids["n"]))) }),
            ("no parent", { list, ids in try list.move([XCTUnwrap(ids["field"])], to: .end) }),
            ("shift", { list, ids in try list.apply(list.shift([XCTUnwrap(ids["g"])], by: self.distance(1))) }),
        ]
        for (name, move) in moves {
            let (made, ids) = try sample()
            var list = made
            let field = try XCTUnwrap(ids["field"])
            read(&list)
            let written = try list.plan("8", for: [field], locale: english)
            XCTAssertEqual(written.writes.map(\.address), [0x1014])
            list.finish(written, [field: .done(old: bytes(7))])

            let reads = list.reads(for: 0..<99)
            let done = try list.plan("9", for: [field], locale: english), failed = try list.plan("9", for: [field], locale: english)
            try move(&list, ids)
            let state = list.state(of: field)
            XCTAssertFalse(state == .bytes(bytes(8)), name)
            list.take(reads.pieces.map { [UInt8](repeating: 3, count: $0.size) }, for: reads)
            XCTAssertEqual(list.state(of: field), state, name)
            XCTAssertNotNil(list.finish(failed, [field: .refused]))
            XCTAssertNil(list.note(of: field), name)
            XCTAssertEqual(list.finish(done, [field: .done(old: bytes(8))])?.changed, 1)
            XCTAssertEqual(list.state(of: field), state, name)

            // Written there, and the row stands elsewhere: not put back, and the undo before it can go on.
            let back = try XCTUnwrap(plan(list.undo()), name)
            XCTAssertEqual(back.writes, [], name)
            XCTAssertEqual(back.missed, [KeptMissed(row: field, reason: .moved)], name)
            XCTAssertEqual(list.undo(), .waiting)
            XCTAssertEqual(list.finish(back, [:])?.changed, 0)
            XCTAssertEqual(list.note(of: field).map(KeptWords.note), "Not put back. The row is at another address now.")
            XCTAssertNotEqual(list.undo(), .waiting, name)
        }
    }

    func testAValueIsPutBackWhenTheRowIsBackOrDeleted() throws {
        let (made, ids) = try sample()
        let field = try XCTUnwrap(ids["field"])
        var away = made
        read(&away)
        away.finish(try away.plan("8", for: [field], locale: english), [field: .done(old: bytes(7))])
        away.setLibraries(loaded(0x7000, foo: nil, 2))
        away.setLibraries(loaded(0x1000, foo: nil, 3))
        XCTAssertEqual(plan(away.undo())?.writes, [KeptWrite(row: field, address: 0x1014, kind: .number(.int32), bytes: bytes(7),
                                                             seen: bytes(8))], "it stands there again")
        // Written while the row was already deleted: its step lies above the delete.
        for (isReloaded, writes) in [(false, 1), (true, 0)] {
            var list = made
            read(&list)
            let open = try list.plan("8", for: [field], locale: english)
            try list.delete([field])
            list.finish(open, [field: .done(old: bytes(7))])
            if isReloaded { list.setLibraries(loaded(0x7000, foo: nil, 2)) }
            let back = try XCTUnwrap(plan(list.undo()))
            XCTAssertEqual(back.writes.count, writes, "a deleted row: only while no other library list came")
            XCTAssertEqual(back.missed.count, 1 - writes)
        }
    }

    // MARK: Acts

    func testAnotherPlaceIsAnActAndMovingKeepsTheDistance() throws {
        let (made, ids) = try sample()
        var list = made
        let field = try XCTUnwrap(ids["field"]), n = try XCTUnwrap(ids["n"]), group = try XCTUnwrap(ids["group"])
        read(&list)
        let first = list.tree
        try list.setPlace([n, group], .library(.program, distance(0x4000)))
        XCTAssertEqual(list.address(of: n), .at(0x5000))
        XCTAssertEqual(list.state(of: n), .bytes(bytes(7)), "the same address under another text")
        XCTAssertNil(list.address(of: group))
        XCTAssertEqual(list.undoAct.map { KeptWords.act($0, locale: english) }, "Change Address of Row")
        XCTAssertEqual(list.undo(), .done)
        XCTAssertEqual(list.tree, first)
        XCTAssertEqual(list.redo(), .done)
        XCTAssertEqual(refusal { try list.setPlace([group], .address(1)) }, .groupsHaveNoAddress)

        for (spot, wanted) in [(KeptSpot.into(n), .at(0x5004)), (.into(group), .nowhere(.noParentAddress)),
                               (.end, .nowhere(.noParentAddress))] as [(KeptSpot, PlaceState)] {
            try list.move([field], to: spot)
            XCTAssertEqual(list[field]?.data?.place, .afterParent(distance(4)))
            XCTAssertEqual(list.address(of: field), wanted)
            XCTAssertEqual(list.undo(), .done)
            XCTAssertEqual(list.address(of: field), .at(0x1014))
        }
        // The text of a row can be typed at that row, whatever became of it.
        try list.move([field], to: .end)
        list.setLibraries(loaded(0x7000, foo: nil, 2))
        for (name, text) in [("field", "+4"), ("f", "libfoo.dylib+8"), ("in", "+4"), ("g", "program+10")] {
            let id = try XCTUnwrap(ids[name]), place = try XCTUnwrap(list[id]?.data?.place)
            XCTAssertEqual(PlaceText.whole(place), text)
            XCTAssertEqual(try list.read(text, for: [id]).place, place)
        }
        XCTAssertThrowsError(try list.read("+4", for: [n]), "a row at the top")
        XCTAssertThrowsError(try list.read("+4"), "a new row")
        XCTAssertThrowsError(try list.read("libfoo.dylib+8", for: [n]), "not its library, and not loaded")
    }

    func testAShiftMovesEachRowOnce() throws {
        let (made, ids) = try sample()
        var list = made
        func id(_ name: String) throws -> KeptID { try XCTUnwrap(ids[name]) }
        let low = try XCTUnwrap(try list.add([row("low", .address(4))]).first)
        let chosen: Set<KeptID> = [try id("g"), try id("deep"), try id("f"), try id("group"), try id("in"), low]
        let before = states(list, ids), shift = try list.shift(chosen, by: distance(-8))
        XCTAssertEqual(shift.rows.map { "\(list[$0.id]?.name ?? "") \($0.old) \($0.new) \($0.outcome)" }, [
            "g program+10 program+8 shifted", "deep -2 -2 withParent", "f libfoo.dylib+8 libfoo.dylib shifted",
            "group   group", "in +4 -4 shifted", "low 4 4 refused",
        ])
        XCTAssertEqual(PlaceWords.shift(shift, locale: english), "4 rows of 6 will move. So will 1 row counted from them.")
        XCTAssertEqual(states(list, ids), before, "a preview")
        try list.apply(shift)
        for name in ["g", "field", "deep", "f"] {
            guard case .at(let old)? = before[name], case .at(let new)? = list.address(of: try id(name)) else {
                XCTFail(name)
                continue
            }
            XCTAssertEqual(new, old - 8, name)
        }
        XCTAssertEqual(list.address(of: low), .at(4))
        XCTAssertEqual(list.undoAct, KeptAct(kind: .shift, rows: 3))
        XCTAssertEqual(refusal { try list.apply(shift) }, .previewOutdated)
        XCTAssertEqual(list.undo(), .done)
        XCTAssertEqual(states(list, ids), before)
        XCTAssertEqual(refusal { try list.apply(shift) }, nil)
        // A parent that stays takes nobody along, so a chosen child is shifted itself.
        let child = try XCTUnwrap(try list.add([row("child", .afterParent(distance(0x20)))], at: .into(low)).first)
        XCTAssertEqual(try list.shift([low, child], by: distance(-8)).rows.map(\.outcome), [.refused, .shifted])
        XCTAssertEqual(refusal { _ = try list.shift([try id("group")], by: self.distance(1)) }, .groupsHaveNoAddress)
        XCTAssertEqual(refusal { _ = try list.shift([], by: self.distance(1)) }, .nothingChosen)
        // The parent still fits, the rows counted from it no longer do: said before it is done.
        let high = try XCTUnwrap(try list.add([row("high", .address(.max - 0x20), .uint8)]).first)
        let falls = try XCTUnwrap(try list.add([row("falls", .afterParent(distance(0x18)), .uint8)], at: .into(high)).first)
        let under = try XCTUnwrap(try list.add([row("under", .afterParent(distance(1)), .uint8)], at: .into(falls)).first)
        let over = try list.shift([high, falls], by: distance(0x10))
        XCTAssertEqual(over.rows.map(\.outcome), [.shifted, .lost])
        XCTAssertEqual(PlaceWords.shift(over, locale: english), "2 rows of 2 will move. So will 1 row counted from them. Then 2 rows will have no address.")
        try list.apply(over)
        XCTAssertEqual([high, falls, under].map { list.address(of: $0) }, [.at(.max - 0x10), .nowhere(.pastEnd), .nowhere(.noParentAddress)])
        for outcome in [KeptShift.Outcome.withParent, .lost, .refused, .group] { XCTAssertNotNil(PlaceWords.outcome(outcome)) }
    }

    func testHundredsOfActsOverAllForms() throws {
        var random = KeptSeed(state: 3165), limits = KeptLimits()
        (limits.rows, limits.steps) = (80, 2_000)
        var list = KeptList(limits: limits)
        let lists = [loaded(0x1000, foo: 0x9000, 1), loaded(0x7000, foo: nil, 2), loaded(.max - 0x40, foo: 0x100, 3)]
        list.setLibraries(lists[0])
        func place() -> KeptPlace {
            let offset = distance(.random(in: -64...64, using: &random)), added = distance(.random(in: -1...1, using: &random))
            return switch Int.random(in: 0..<4, using: &random) {
            case 0: .number(.random(in: 0x100...0x9000, using: &random), offset, added: added) ?? .address(0)
            case 1: .library(.program, offset, added: added)
            case 2: .library(.named("libfoo.dylib"), offset, added: added)
            default: .afterParent(offset, added: added)
            }
        }
        /// Worked out another way: from the row up.
        func wanted(_ list: KeptList, _ id: KeptID) -> UInt64? {
            guard let data = list[id]?.data else { return nil }
            let start: UInt64? = switch data.place.base {
            case .number(let number): number
            case .library(.program): list.libraries?.entries.first { $0.isProgram }?.start
            case .library(.named(let name)): list.libraries?.entries.first { $0.name == name }?.start
            case .parent: list.parent(of: id).flatMap { wanted(list, $0) }
            }
            guard let start else { return nil }
            let sum = Int128(start) + data.place.offset.value + data.place.added.value
            return UInt64(exactly: sum + Int128(data.kind.size - 1)) == nil ? nil : UInt64(exactly: sum)
        }
        try list.add((0..<8).map { row("\($0)", place()) })
        let start = list.tree
        var steps = 0, homeless = 0
        for act in 0..<400 {
            let all = list.shown.map(\.id), some = Set((0..<3).compactMap { _ in all.randomElement(using: &random) })
            let spot: KeptSpot = act % 3 == 0 ? .end : all.randomElement(using: &random).map { .into($0) } ?? .end
            let before = list.tree
            do {
                switch Int.random(in: 0..<9, using: &random) {
                case 0, 1: try list.add([row("\(act)", place(), ValueType.allCases[act % 10]), KeptContent(data: nil)], at: spot)
                case 2: try list.move(some, to: spot)
                case 3: try list.setPlace(some, place())
                case 4: try list.apply(list.shift(some, by: distance(.random(in: -99...99, using: &random))))
                case 5: list.setLibraries(lists[act % 3])
                case 6: try list.delete(some)
                case 7: list.order(by: .address, locale: english)
                default:
                    let plan = try list.plan("7", for: some, locale: english)
                    _ = list.finish(plan, Dictionary(uniqueKeysWithValues: plan.writes.map {
                        ($0.row, .done(old: [UInt8](repeating: 1, count: $0.bytes.count)))
                    }))
                    if !plan.writes.isEmpty { steps += 1 }
                }
            } catch { XCTAssertEqual(list.tree, before, "refused, so nothing changed") }
            if list.tree != before { steps += 1 }

            let ids = list.shown.map(\.id), addressed = ids.filter { wanted(list, $0) != nil }
            for id in ids {
                guard let data = list[id]?.data else {
                    XCTAssertNil(list.address(of: id))
                    continue
                }
                if let address = wanted(list, id) {
                    XCTAssertEqual(list.address(of: id), .at(address), "act \(act)")
                } else {
                    homeless += 1
                    guard case .nowhere? = list.address(of: id) else { XCTFail("act \(act)"); continue }
                }
                XCTAssertEqual(try list.read(PlaceText.whole(data.place), for: [id]).place, data.place, "act \(act)")
            }
            var copy = list
            let writes = try ids.isEmpty ? [] : copy.plan("1", for: Set(ids), locale: english).writes
            XCTAssertTrue(writes.allSatisfy { wanted(list, $0.row) == $0.address }, "act \(act)")
            XCTAssertEqual(list.reads(for: 0..<ids.count).rows.map(\.id), addressed, "act \(act)")
        }
        XCTAssertGreaterThan(steps, 150)
        XCTAssertGreaterThan(homeless, 100)
        for _ in 0..<steps {
            guard let plan = plan(list.undo()) else { continue }
            XCTAssertTrue(plan.writes.allSatisfy { list[$0.row] == nil || wanted(list, $0.row) == $0.address })
            _ = list.finish(plan, Dictionary(uniqueKeysWithValues: plan.writes.map { ($0.row, .done(old: $0.seen ?? [])) }))
        }
        XCTAssertEqual(list.tree, start)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .add, rows: 8))
    }

    func testAThousandRowsAgainstSixHundredLibraries() throws {
        func libraries(_ number: UInt64) -> PlaceLibraries {
            PlaceLibraries((0..<600).map {
                PlaceEntry(name: "lib\($0).dylib", path: "/usr/lib/lib\($0).dylib", start: (UInt64($0) + number) << 20, size: 1 << 20)
            }, number: number)
        }
        var list = KeptList()
        list.setLibraries(libraries(1))
        try list.add((0..<1_000).map { row("\($0)", .library(.named("lib\($0 % 600).dylib"), distance(Int64($0)))) })
        let next = libraries(2), clock = ContinuousClock()
        let time = clock.measure { list.setLibraries(next) }
        XCTAssertEqual(list.shown.last.flatMap { list.address(of: $0.id) }, .at((399 + 2) << 20 + 999))
        print("#3165: 1,000 rows worked out against 600 libraries in \(time)")
    }
}
