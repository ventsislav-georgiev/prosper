import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3159: the list of kept addresses: tree, changes to many rows, one undo, reading, words. Made-up bytes only.
final class ProcessMemoryKeptListTests: XCTestCase {
    private static let english = Locale(identifier: "en_US")
    private let english = ProcessMemoryKeptListTests.english

    private func row(_ name: String, _ address: UInt64 = 0x1000, _ kind: ValueType = .int32) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: .address(address), kind: kind))
    }

    private func bytes(_ value: Int32) -> [UInt8] { withUnsafeBytes(of: value) { Array($0) } }

    /// The tree as text: "a(b c(d)) e".
    private func drawn(_ list: KeptList, below parent: KeptID? = nil) -> String {
        list.children(of: parent).map { id in
            let below = drawn(list, below: id)
            return (list[id]?.name ?? "?") + (below.isEmpty ? "" : "(\(below))")
        }.joined(separator: " ")
    }

    private func refusal(_ body: () throws -> Void) -> KeptRefusal? {
        do { try body(); return nil } catch { return error as? KeptRefusal }
    }

    /// a(b c(d)) e f, each at its own address.
    private func sample(_ limits: KeptLimits = KeptLimits()) throws -> (KeptList, [String: KeptID]) {
        var list = KeptList(limits: limits), ids: [String: KeptID] = [:]
        let rows: [(String, String?)] = [("a", nil), ("b", "a"), ("c", "a"), ("d", "c"), ("e", nil), ("f", nil)]
        for (at, (name, parent)) in rows.enumerated() {
            let spot = try parent.map { KeptSpot.into(try XCTUnwrap(ids[$0])) } ?? .end
            ids[name] = try XCTUnwrap(try list.add([row(name, 0x1000 + UInt64(at) * 0x10)], at: spot).first)
        }
        XCTAssertEqual(drawn(list), "a(b c(d)) e f")
        return (list, ids)
    }

    /// Reads all shown rows as if `memory` were the program.
    private func read(_ list: inout KeptList, _ memory: [UInt64: [UInt8]]) {
        let reads = list.reads(for: 0..<list.shown.count)
        list.take(reads.pieces.map { memory[$0.address] }, for: reads)
    }

    /// Does the writes on `memory` as the writer would, and hands the answers back.
    @discardableResult
    private func write(_ plan: KeptPlan, _ list: inout KeptList, _ memory: inout [UInt64: [UInt8]],
                       refused: Set<KeptID> = []) -> KeptReport? {
        var answers: [KeptID: KeptAnswer] = [:]
        for write in plan.writes {
            guard !refused.contains(write.row), let old = memory[write.address] else {
                answers[write.row] = .refused
                continue
            }
            guard write.seen == nil || write.seen == old else {
                answers[write.row] = .otherValueThere
                continue
            }
            memory[write.address] = write.bytes
            answers[write.row] = .done(old: old)
        }
        return list.finish(plan, answers)
    }

    private func plan(_ undo: KeptUndo) -> KeptPlan? { if case .write(let plan) = undo { plan } else { nil } }

    // MARK: Tree

    func testMoving() throws {
        func id(_ ids: [String: KeptID], _ name: String) throws -> KeptID { try XCTUnwrap(ids[name]) }
        enum To { case before, after, into, end }
        let rows: [([String], To, String, String?)] = [
            (["e"], .before, "a", "e a(b c(d)) f"), (["a"], .after, "f", "e f a(b c(d))"),
            (["e"], .into, "a", "a(b c(d) e) f"), (["d"], .end, "", "a(b c) e f d"),
            (["f", "b"], .before, "a", "b f a(c(d)) e"), (["c", "d"], .end, "", "a(b) e f c(d)"),
            (["a", "e", "f"], .after, "e", "a(b c(d)) e f"), (["a", "f"], .before, "a", "a(b c(d)) f e"),
            (["e"], .before, "e", "a(b c(d)) e f"), (["b"], .after, "c", "a(c(d) b) e f"),
            (["a"], .into, "a", nil), (["a"], .into, "d", nil), (["a", "e"], .before, "b", nil),
            (["c"], .after, "d", nil),
        ]
        for (names, to, target, wanted) in rows {
            let (made, ids) = try sample()
            var list = made
            let chosen = Set(try names.map { try id(ids, $0) })
            let spot: KeptSpot = switch to {
            case .before: .before(try id(ids, target))
            case .after: .after(try id(ids, target))
            case .into: .into(try id(ids, target))
            case .end: .end
            }
            let before = list.undoAct
            let refused = refusal { try list.move(chosen, to: spot) }
            XCTAssertEqual(refused, wanted == nil ? .intoItself : nil, "\(names) \(target)")
            XCTAssertEqual(drawn(list), wanted ?? "a(b c(d)) e f", "\(names) \(target)")
            XCTAssertEqual(list.count, 6)
            if drawn(list) == "a(b c(d)) e f" { XCTAssertEqual(list.undoAct, before, "nothing moved, no step") }
        }
    }

    func testGroupAndDelete() throws {
        let (made, ids) = try sample()
        var list = made
        func set(_ names: String...) -> Set<KeptID> { Set(names.compactMap { ids[$0] }) }
        let group = try list.group(set("c", "d", "f"), name: "g")
        XCTAssertEqual(drawn(list), "a(b g(c(d) f)) e")
        XCTAssertNil(list.state(of: group))
        XCTAssertEqual(list.parent(of: group), ids["a"])
        XCTAssertEqual(list.undoAct, KeptAct(kind: .group, rows: 2))

        XCTAssertEqual(list.countToDelete(set("a", "d")), 6, "a, b, g, c, d, f")
        try list.delete(set("a", "d"))
        XCTAssertEqual(drawn(list), "e")
        XCTAssertEqual(list.undoAct.map { KeptWords.act($0, locale: english) }, "Delete 6 Rows")
        XCTAssertEqual(list.undo(), .done)
        XCTAssertEqual(drawn(list), "a(b g(c(d) f)) e")
        XCTAssertEqual(list.redo(), .done)
        let new = try list.add([row("n")]).first
        XCTAssertFalse(ids.values.contains { $0 == new } || new == group, "no number twice")
        XCTAssertEqual(list.redo(), .nothing, "a new act ends the redo")
        XCTAssertEqual(refusal { try list.delete(set("a")) }, .nothingChosen)
        XCTAssertEqual(refusal { try list.add([self.row("x")], at: .into(group)) }, .noSuchRow)
    }

    func testLimitsAreCheckedBeforeAnythingChanges() throws {
        var limits = KeptLimits()
        (limits.rows, limits.depth) = (7, 3)
        let (made, ids) = try sample(limits)
        var list = made
        let a = try XCTUnwrap(ids["a"]), d = try XCTUnwrap(ids["d"]), e = try XCTUnwrap(ids["e"])
        let before = list.tree, act = list.undoAct
        XCTAssertEqual(refusal { try list.add([self.row("x"), self.row("y")]) }, .tooManyRows(limit: 7))
        XCTAssertEqual(refusal { try list.add([self.row("x")], at: .into(d)) }, .tooDeep(limit: 3))
        XCTAssertEqual(refusal { try list.move([a], to: .into(e)) }, .tooDeep(limit: 3))
        XCTAssertEqual(refusal { _ = try list.group([a], name: "") }, .tooDeep(limit: 3))
        XCTAssertEqual(list.tree, before)
        XCTAssertEqual(list.undoAct, act)
        XCTAssertNil(refusal { _ = try list.group([e], name: "") })
        XCTAssertEqual(refusal { _ = try list.group([e], name: "") }, .tooManyRows(limit: 7))
    }

    func testOrderBothWaysIsStableAndRowsWithoutTheColumnComeLast() throws {
        var list = KeptList()
        let parent = try XCTUnwrap(try list.add([KeptContent(name: "p", data: nil)]).first)
        var ids: [KeptID] = []
        for content in [row("b2", 0x30), row("a10", 0x10, .uint64), row("A2", 0x20, .double),
                        KeptContent(name: "", data: nil), row("b2", 0x10, .double)] {
            ids += try list.add([content], at: .into(parent))
        }
        let big = UInt64(1) << 53 + 1
        read(&list, [0x30: bytes(-3), 0x10: withUnsafeBytes(of: big) { Array($0) },
                     0x20: withUnsafeBytes(of: Double(1 << 53)) { Array($0) }])
        // The last row reads the bytes of `big` as a very small decimal.
        let rows: [(KeptColumn, [Int], [Int])] = [
            (.name, [2, 1, 0, 4, 3], [0, 4, 1, 2, 3]), (.address, [1, 4, 2, 0, 3], [0, 2, 1, 4, 3]),
            (.kind, [0, 1, 2, 4, 3], [2, 4, 1, 0, 3]), (.value, [0, 4, 2, 1, 3], [1, 2, 4, 0, 3]),
        ]
        XCTAssertEqual(rows.map(\.0), KeptColumn.allCases)
        for (column, up, down) in rows {
            for (descending, wanted) in [(false, up), (true, down)] {
                var sorted = list
                sorted.order(by: column, descending: descending, locale: english)
                XCTAssertEqual(sorted.children(of: parent).compactMap { ids.firstIndex(of: $0) }, wanted,
                               "\(column) \(descending)")
            }
        }
    }

    // MARK: Many rows

    func testNameKindHexAndColorOfManyRowsAreOneStepEach() throws {
        let (made, ids) = try sample()
        var list = made
        let e = try XCTUnwrap(ids["e"]), f = try XCTUnwrap(ids["f"])
        let group = try XCTUnwrap(try list.add([KeptContent(name: "g", data: nil)]).first)
        let chosen: Set<KeptID> = [e, f, group]
        read(&list, [0x1040: bytes(1), 0x1050: bytes(2)])
        let first = list.tree
        try list.rename(chosen, to: "same")
        try list.setColor(chosen, .green)
        try list.setHex(chosen, true)
        XCTAssertEqual(list.text(of: e, locale: english), "0x00000001", "hex keeps the value")
        try list.setKind(chosen, .int16)
        XCTAssertEqual(list.state(of: e), .notRead)
        XCTAssertEqual(list[e]?.data, KeptData(place: .address(0x1040), kind: .int16, isHex: true))
        XCTAssertEqual(list[group], KeptContent(name: "same", data: nil, color: .green))
        XCTAssertEqual(refusal { try list.setKind([group], .int8) }, .groupsOnly)
        try list.setKind(chosen, .int16)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .kind, rows: 2), "the same kind again is no step")
        for _ in 0..<4 { XCTAssertEqual(list.undo(), .done) }
        XCTAssertEqual(list.tree, first)
        XCTAssertEqual(list.state(of: e), .notRead, "never the bytes of another kind")
    }

    func testAPlanHoldsEachRowsOwnBytesAndSaysWhoCannotTakeIt() throws {
        var list = KeptList()
        let ids = try list.add([row("a", 0x10), row("b", 0x20), row("c", 0x30, .uint8), row("d", 0x40),
                                KeptContent(name: "g", data: nil), row("h", 0x12, .int16), row("i", 0x50)])
        read(&list, [0x10: bytes(100), 0x20: bytes(-7), 0x30: [250], 0x50: bytes(5)])
        try list.setKind([ids[6]], .uint32)
        let plan = try list.plan("+10", for: Set(ids), locale: english)
        XCTAssertEqual(plan.writes, [
            KeptWrite(row: ids[0], address: 0x10, kind: .number(.int32), bytes: bytes(110), seen: bytes(100)),
            KeptWrite(row: ids[1], address: 0x20, kind: .number(.int32), bytes: bytes(3), seen: bytes(-7)),
        ])
        XCTAssertEqual(plan.missed, [
            KeptMissed(row: ids[2], reason: .typed(.tooLarge)), KeptMissed(row: ids[3], reason: .cannotBeRead),
            KeptMissed(row: ids[4], reason: .group), KeptMissed(row: ids[5], reason: .cannotBeRead),
            KeptMissed(row: ids[6], reason: .notRead),
        ])
        let report = try XCTUnwrap(list.finish(plan, [ids[0]: .done(old: bytes(100))]))
        XCTAssertEqual(KeptWords.report(report, locale: english), "1 of 7 changed.")
        XCTAssertEqual(report.missed.last, KeptMissed(row: ids[1], reason: .noAnswer))
        XCTAssertNil(list.finish(plan, [ids[1]: .done(old: bytes(-7))]), "taken in once")
        XCTAssertEqual(list.text(of: ids[0], locale: english), "110")
        XCTAssertEqual(list.text(of: ids[1], locale: english), "-7")
        XCTAssertEqual(list.note(of: ids[2]), .notChanged(.typed(.tooLarge)))
        XCTAssertNil(list.note(of: ids[4]))
        XCTAssertEqual(list.undoAct, KeptAct(kind: .value, rows: 1))

        try list.setKind([ids[5]], .uint8)
        let plain = try list.plan("1", for: [ids[0], ids[5], ids[6]], locale: english)
        XCTAssertEqual(plain.writes.map(\.row), [ids[0], ids[6]])
        XCTAssertEqual(plain.writes.last?.seen, nil, "never read")
        XCTAssertEqual(plain.missed, [KeptMissed(row: ids[5], reason: .sameBytes)], "0x12 lies inside the row at 0x10")
    }

    // MARK: Undo

    func testUndoPutsBackEachRowsOwnBytesWhereOursStillLie() throws {
        let (made, ids) = try sample()
        var list = made
        let a = try XCTUnwrap(ids["a"]), e = try XCTUnwrap(ids["e"]), f = try XCTUnwrap(ids["f"])
        var memory: [UInt64: [UInt8]] = [0x1000: bytes(1), 0x1040: bytes(2), 0x1050: bytes(3)]
        read(&list, memory)
        write(try list.plan("9", for: [a, e, f], locale: english), &list, &memory)
        XCTAssertEqual([memory[0x1000], memory[0x1040], memory[0x1050]], [bytes(9), bytes(9), bytes(9)])
        memory[0x1040] = bytes(77)

        let back = try XCTUnwrap(plan(list.undo()))
        XCTAssertEqual(back.writes.map(\.seen), [bytes(9), bytes(9), bytes(9)])
        XCTAssertEqual(list.undo(), .waiting)
        XCTAssertEqual(list.redo(), .waiting)
        let report = try XCTUnwrap(write(back, &list, &memory, refused: [f]))
        XCTAssertEqual(KeptWords.report(report, locale: english), "1 of 3 put back.")
        XCTAssertEqual([memory[0x1000], memory[0x1040], memory[0x1050]], [bytes(1), bytes(77), bytes(9)])
        XCTAssertEqual(list.note(of: e), .notPutBack(.otherValueThere))
        XCTAssertEqual(list.note(of: f), .notPutBack(.refused))
        read(&list, memory)
        XCTAssertEqual(list.note(of: e), .notPutBack(.otherValueThere), "stays said")

        XCTAssertEqual(list.redoAct, KeptAct(kind: .value, rows: 1))
        write(try XCTUnwrap(plan(list.redo())), &list, &memory)
        XCTAssertEqual(memory[0x1000], bytes(9))
        write(try XCTUnwrap(plan(list.undo())), &list, &memory)
        XCTAssertEqual(memory[0x1000], bytes(1))
        XCTAssertEqual(list.undo(), .done, "the act before: the last row added")
        XCTAssertNil(list[f])
    }

    func testActsBetweenAPlanAndItsAnswers() throws {
        let (made, ids) = try sample()
        var list = made
        let a = try XCTUnwrap(ids["a"]), e = try XCTUnwrap(ids["e"]), f = try XCTUnwrap(ids["f"])
        var memory: [UInt64: [UInt8]] = [0x1000: bytes(1), 0x1040: bytes(2), 0x1050: bytes(3)]
        read(&list, memory)
        let first = try list.plan("5", for: [a, e, f], locale: english)
        try list.delete([e])
        try list.setKind([f], .uint8)
        write(first, &list, &memory)
        XCTAssertEqual(list.state(of: f), .notRead, "written as another kind")
        XCTAssertNil(list[e])
        let back = try XCTUnwrap(plan(list.undo()))
        try list.rename([a], to: "z")
        write(back, &list, &memory)
        XCTAssertEqual(memory, [0x1000: bytes(1), 0x1040: bytes(2), 0x1050: bytes(3)], "the deleted row's value too")
        XCTAssertEqual(list.redo(), .nothing, "a new act came between")
        XCTAssertEqual(list.undoAct?.kind, .name)
        XCTAssertNil(try list.plan("x", for: [a], locale: english).writes.first)
    }

    func testTheEndOfTheProgramTakesValuesAndTheirStepsOnly() throws {
        let (made, ids) = try sample()
        var list = made
        let a = try XCTUnwrap(ids["a"])
        var memory: [UInt64: [UInt8]] = [0x1000: bytes(1)]
        read(&list, memory)
        let late = list.reads(for: 0..<1)
        write(try list.plan("5", for: [a], locale: english), &list, &memory)
        try list.rename([a], to: "z")
        let open = try list.plan("6", for: [a], locale: english)
        XCTAssertEqual(list.undo(), .done)
        XCTAssertNotNil(plan(list.undo()), "not answered when the program ends")
        list.programEnded()
        XCTAssertEqual(list.state(of: a), .notRead)
        list.take([bytes(1)], for: late)
        XCTAssertEqual(list.state(of: a), .notRead, "from the ended program")
        XCTAssertNil(list.finish(open, [a: .done(old: bytes(5))]))
        XCTAssertEqual(list.redo(), .done, "the name")
        XCTAssertEqual(list[a]?.name, "z")
        XCTAssertEqual(list.undo(), .done)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .add, rows: 1), "no value step is left")
    }

    func testHundredsOfActsKeepTheTreeWholeAndUndoToTheStart() throws {
        var random = KeptSeed(state: 3159), limits = KeptLimits()
        (limits.rows, limits.depth, limits.steps) = (60, 5, 1_000)
        var list = KeptList(limits: limits)
        try list.add((0..<8).map { row("\($0)", UInt64($0) * 8) })
        let start = list.tree
        var seen = Set(list.shown.map(\.id)), alive = seen, steps = 0, refused = 0
        func check(_ list: KeptList, _ act: Int) {
            var found: [KeptID] = []
            list.tree.walk { id, depth in
                found.append(id)
                XCTAssertEqual(list.tree.depth(of: id), depth, "act \(act)")
                XCTAssertLessThanOrEqual(depth, limits.depth)
                return depth < 50
            }
            XCTAssertEqual(found.count, Set(found).count, "act \(act): a row twice")
            XCTAssertEqual(Set(found), Set(list.tree.items.keys), "act \(act): a row lost or left")
            XCTAssertEqual(list.shown.map(\.id), found, "act \(act)")
            XCTAssertLessThanOrEqual(found.count, limits.rows)
        }
        for act in 0..<400 {
            let all = list.shown.map(\.id)
            let some = Set((0..<3).compactMap { _ in all.randomElement(using: &random) })
            let target = all.randomElement(using: &random)
            let spot: KeptSpot = target.map { ([.before($0), .after($0), .into($0), .end] as [KeptSpot])[act % 4] } ?? .end
            let before = list.tree, step = list.undoAct
            do {
                switch Int.random(in: 0..<9, using: &random) {
                case 0, 1, 2: try list.add((0..<3).map { row("\(act)-\($0)", UInt64(act * 24 + $0 * 8)) }, at: spot)
                case 3: try list.move(some, to: spot)
                case 4: _ = try list.group(some, name: "g")
                case 5: try list.delete(some)
                case 6: try list.setKind(some, .uint8)
                case 7: list.order(by: KeptColumn.allCases[act % 4], descending: act % 3 == 0, locale: english)
                default:
                    let plan = try list.plan("7", for: some, locale: english)
                    if !plan.writes.isEmpty { steps += 1 }
                    _ = list.finish(plan, Dictionary(uniqueKeysWithValues: plan.writes.map {
                        ($0.row, .done(old: [UInt8](repeating: 1, count: $0.bytes.count)))
                    }))
                }
            } catch {
                refused += 1
                XCTAssertEqual(list.tree, before, "refused, so nothing changed")
                XCTAssertEqual(list.undoAct, step)
            }
            if list.tree != before { steps += 1 }
            check(list, act)
            let now = Set(list.tree.items.keys)
            XCTAssertTrue(now.subtracting(alive).isDisjoint(with: seen), "a number given twice")
            seen.formUnion(now)
            alive = now
        }
        XCTAssertGreaterThan(steps, 200)
        XCTAssertGreaterThan(refused, 5)

        let end = list.tree
        func go(_ next: (inout KeptList) -> KeptUndo) {
            for _ in 0..<steps {
                if let plan = self.plan(next(&list)) {
                    _ = list.finish(plan, Dictionary(uniqueKeysWithValues: plan.writes.map {
                        ($0.row, .done(old: $0.seen ?? []))
                    }))
                }
            }
            check(list, -1)
        }
        go { $0.undo() }
        XCTAssertEqual(list.tree, start)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .add, rows: 8), "the rows from before")
        go { $0.redo() }
        XCTAssertEqual(list.tree, end)
        XCTAssertEqual(list.redo(), .nothing)
    }

    func testOnlyTheNewestStepsAreKept() throws {
        var limits = KeptLimits()
        limits.steps = 3
        var list = KeptList(limits: limits)
        for name in ["a", "b", "c", "d", "e"] { try list.add([row(name)]) }
        for _ in 0..<3 { XCTAssertEqual(list.undo(), .done) }
        XCTAssertEqual(list.undo(), .nothing)
        XCTAssertEqual(drawn(list), "a b")
    }

    // MARK: Reading

    func testReadsAskOncePerAddressForShownRowsOnly() throws {
        let (made, ids) = try sample()
        var list = made
        let a = try XCTUnwrap(ids["a"]), e = try XCTUnwrap(ids["e"])
        let twin = try XCTUnwrap(try list.add([row("t", 0x1040, .uint64)]).first)
        list.setOpen(a, false)
        XCTAssertEqual(list.shown.map { list[$0.id]?.name }, ["a", "e", "f", "t"])
        XCTAssertFalse(list.isOpen(a))
        let reads = list.reads(for: 1..<900)
        XCTAssertEqual(reads.pieces, [.init(address: 0x1040, size: 8), .init(address: 0x1050, size: 4)])
        XCTAssertEqual(list.reads(for: 40..<50).pieces, [])

        list.take([[1, 0, 0, 0, 1, 0, 0, 0], nil], for: reads)
        XCTAssertEqual(list.text(of: e, locale: english), "1", "the first four of eight bytes")
        XCTAssertEqual(list.text(of: twin, locale: english), "4294967297")
        XCTAssertEqual(ids["f"].flatMap { list.state(of: $0) }, .cannotBeRead)
        XCTAssertEqual(list.state(of: a), .notRead)
        XCTAssertNil(list.text(of: a, locale: english))

        list.take([[2, 0, 0, 0, 0, 0], [3, 0, 0, 0, 0]], for: reads)
        XCTAssertEqual(list.text(of: e, locale: english), "2")
        XCTAssertEqual(list.state(of: twin), .cannotBeRead, "six bytes are not eight")
        XCTAssertEqual(ids["f"].flatMap { list.state(of: $0) }, .cannotBeRead, "more than asked for is no answer")

        try list.setKind([e], .uint8)
        try list.delete([twin])
        list.take([[9, 0, 0, 0, 0, 0, 0, 0], nil], for: reads)
        XCTAssertEqual(list.state(of: e), .notRead, "asked for as another kind")
        XCTAssertNil(list.state(of: twin))
        list.take([], for: list.reads(for: 0..<2))
        XCTAssertEqual(list.state(of: e), .notRead)
    }

    func testAThousandRowsAreReadAndShownQuickly() throws {
        var list = KeptList()
        try list.add((0..<1_000).map { row("row \($0)", UInt64($0) * 8, ValueType.allCases[$0 % 10]) })
        let clock = ContinuousClock()
        var texts = 0
        let time = clock.measure {
            let reads = list.reads(for: 0..<1_000)
            list.take(reads.pieces.map { [UInt8](repeating: 65, count: $0.size) }, for: reads)
            texts = list.shown.compactMap { list.text(of: $0.id, locale: english) }.count
        }
        XCTAssertEqual(texts, 1_000)
        print("#3159: 1,000 rows read and shown in \(time)")
    }

    // MARK: Words

    func testWordsAndNumbersByLocale() throws {
        for (name, limit, value) in [("en_US", "10,000", "1.5"), ("de_DE", "10.000", "1,5"), ("bg_BG", "10\u{a0}000", "1,5")] {
            let locale = Locale(identifier: name)
            XCTAssertEqual(KeptWords.refusal(.tooManyRows(limit: 10_000), locale: locale),
                           "The list can hold \(limit) rows at most.")
            XCTAssertEqual(KeptWords.act(KeptAct(kind: .move, rows: 10_000), locale: locale), "Move \(limit) Rows")
            var list = KeptList()
            let ids = try list.add([row("speed", 0x10, .float), row("", 0x20), KeptContent(name: "", data: nil)])
            read(&list, [0x10: [0, 0, 0xC0, 0x3F]])
            XCTAssertEqual(ids.map { KeptWords.spoken($0, in: list, locale: locale) }, [
                "speed, \(value), Decimal, 4 bytes", "No name, Cannot be read, Whole number, 4 bytes", "Group, 0 rows",
            ])
            list.finish(try list.plan("2", for: [ids[0]], locale: locale), [ids[0]: .refused])
            XCTAssertEqual(ids.first.map { KeptWords.spoken($0, in: list, locale: locale) },
                           "speed, \(value), Decimal, 4 bytes. Not changed. The program did not take the value.")
        }
        XCTAssertEqual(KeptWords.act(KeptAct(kind: .delete, rows: 1), locale: english), "Delete Row")
        XCTAssertEqual(KeptWords.delete(4, locale: english),
                       "4 rows will be deleted, including those inside the selected ones.")
    }

    func testEveryReasonAndActHasItsOwnShortSentence() {
        let misses: [KeptMiss] = TypedValueRefusal.allCases.map { .typed($0) } + [
            .dividedByZero, .leavesRest, .noNumberThere, .notRead, .cannotBeRead, .group, .sameBytes, .leadsElsewhere, .refused,
            .otherValueThere, .noAnswer, .longerThanRow, .brokenText, .notHex(at: 1), .halfByte(at: 1), .notBit(at: 1), .bitCount(1), .bitCount(64),
            .nothingThere, .readOnly, .stopped, .notConfirmed, .atLimit, .otherLibrary, .libraryUnknown, .notWrittenThere, .ownType(.neverShown),
        ]
        let refusals: [KeptRefusal] = [.nothingChosen, .noSuchRow, .intoItself, .tooManyRows(limit: 5),
                                       .tooDeep(limit: 5), .groupsOnly, .nothingBelow, .notesTooLong(limit: 5), .tooManyNames(limit: 5)]
        for texts in [misses.map(KeptWords.miss), refusals.map { KeptWords.refusal($0, locale: english) }] {
            XCTAssertEqual(Set(texts).count, texts.count)
            for text in texts { XCTAssertTrue(text.hasSuffix(".") && text.count < 90, text) }
        }
        XCTAssertEqual(Set(ValueType.allCases.map(KeptWords.kind)).count, 10)
        XCTAssertEqual(Set(KeptAct.Kind.allCases.map { KeptWords.act(KeptAct(kind: $0, rows: 2), locale: english) }).count, 19)
        XCTAssertTrue(KeptWords.changeHint.contains("+-5"))
    }

    // MARK: Guards

    func testTheFilesOfTheListStayPureAndSayNothing() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProcessMemoryCore", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Kept") || $0.lastPathComponent.hasPrefix("Place") }
        XCTAssertEqual(files.count, 20)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertEqual(ImportScan.modules(in: text), ["Foundation"], file.lastPathComponent)
            // Names and values can be private: nothing prints, logs, traps with a text, or writes a file. No Mach call.
            for word in ["print(", "dump(", "Log", "os_log", "fatalError", "precondition", "assert", "FileManager",
                         "FileHandle", ".write(to", "UserDefaults", "URL", "mach_", "task_", "vm_", "MachCalls",
                         "MachWriter"] {
                XCTAssertFalse(text.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
        // A reason has no room for a text or a value: only limits and the engine's own reasons.
        let secret = "secret-name"
        var list = KeptList()
        let ids = try list.add([row(secret, 0xABCDEF)])
        let plan = try list.plan("987654x", for: Set(ids), locale: english)
        let said = plan.missed.map { "\($0) \(KeptWords.miss($0.reason))" }.joined()
        XCTAssertFalse(said.isEmpty)
        for word in [secret, "987654", "\(0xABCDEF)", "ABCDEF"] { XCTAssertFalse(said.contains(word)) }
    }
}
