import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3393: opening a file in place of the list and taking one into it, each one step of the undo. Made-up rows only.
final class ProcessMemoryKeptMergeTests: XCTestCase {
    private func row(_ name: String, _ address: UInt64, _ kind: ValueType = .int32, _ color: KeptColor? = nil) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: .address(address), kind: kind), color: color)
    }

    private func below(_ name: String, _ distance: Int64) -> KeptContent {
        KeptContent(name: name, data: KeptData(place: .afterParent(PlaceDistance(distance)), kind: .int32))
    }

    private func group(_ name: String, _ color: KeptColor? = nil) -> KeptContent { KeptContent(name: name, data: nil, color: color) }

    private func file(_ rows: [(Int, KeptContent)], notes: String = "") throws -> KeptFile {
        var list = KeptList()
        if !rows.isEmpty { try list.add(rows.map { KeptLine(depth: $0.0, content: $0.1) }) }
        try list.setNotes(notes)
        return KeptFile(list)
    }

    private func list(_ rows: [(Int, KeptContent)], notes: String = "") throws -> KeptList {
        var list = KeptList()
        try list.open(try file(rows, notes: notes))
        return list
    }

    /// The tree as text: "a(b c(d)) e".
    private func drawn(_ list: KeptList, below parent: KeptID? = nil) -> String {
        list.children(of: parent).map { id in
            let below = drawn(list, below: id)
            return (list[id]?.name ?? "?") + (below.isEmpty ? "" : "(\(below))")
        }.joined(separator: " ")
    }

    private func counts(_ plan: KeptMerge) -> [Int] { [plan.added, plan.same, plan.other] }

    private func refusal(_ body: () throws -> Void) -> KeptRefusal? {
        do { try body(); return nil } catch { return error as? KeptRefusal }
    }

    // MARK: Merge

    /// Each case with both choices, then once more (nothing changes), then back and forth.
    func testBothChoicesTwiceAndBack() throws {
        typealias Rows = [(Int, KeptContent)]
        let cases: [(name: String, mine: Rows, file: Rows, counts: [Int], kept: String, taken: String)] = [
            ("new, equal and another name", [(0, row("a", 1)), (0, row("b", 2))], [(0, row("a", 1)), (0, row("B", 2)), (0, row("c", 3))],
             [1, 1, 1], "a b c", "a B c"),
            ("another type", [(0, row("a", 1))], [(0, row("a", 1, .float))], [0, 0, 1], "a", "a"),
            ("the same one twice", [], [(0, row("a", 1)), (0, row("a", 1))], [1, 1, 0], "a", "a"),
            ("twice, and there with another name", [(0, row("a", 1))], [(0, row("b", 1)), (0, row("b", 1))], [0, 1, 1], "a", "b"),
            ("two of one place, one of them is there", [(0, row("a", 1))], [(0, row("f", 1, .float)), (0, row("a", 1))], [1, 1, 0], "a f", "a f"),
            ("the same type finds its own", [(0, row("i", 1)), (0, row("f", 1, .float))], [(0, row("F", 1, .float))], [0, 0, 1], "i f", "i F"),
            ("into a group that is there", [(0, group("g")), (1, row("a", 1))], [(0, group("g", .red)), (1, row("a", 1)), (1, row("b", 2))],
             [1, 1, 1], "g(a b)", "g(a b)"),
            ("one that was moved stays where it is", [(0, row("a", 1))], [(0, group("g")), (1, row("a", 1))], [0, 2, 0], "a", "a"),
            ("an empty group comes", [], [(0, group("g"))], [1, 0, 0], "g", "g"),
            ("counted from the row above", [(0, row("a", 1)), (1, below("x", 8)), (0, row("b", 2))],
             [(0, row("b", 2)), (1, below("x", 8)), (0, row("a", 1)), (1, below("y", 8)), (2, below("z", 4))], [2, 2, 1], "a(x(z)) b(x)", "a(y(z)) b(x)"),
            ("groups of one name", [(0, group("g")), (1, group("h")), (0, group("g")), (1, group("k"))],
             [(0, group("g")), (1, group("h")), (0, group("g")), (1, group("k"))], [0, 4, 0], "g(h) g(k)", "g(h) g(k)"),
        ]
        for (name, mine, theirs, wanted, kept, taken) in cases {
            for choice in KeptMerge.Choice.allCases {
                var list = try list(mine, notes: "mine")
                let before = drawn(list), acts = list.acts, file = try file(theirs, notes: "theirs")
                let plan = try list.merged(with: file)
                XCTAssertEqual(counts(plan), wanted, name)
                XCTAssertTrue(plan.joinsNotes, name)
                XCTAssertEqual(list.acts, acts, "asking changes nothing")
                try list.merge(plan, choice)
                let after = drawn(list), content = KeptFile(list)
                XCTAssertEqual(after, choice == .mine ? kept : taken, name)
                XCTAssertEqual(list.frame.notes, "mine\n\ntheirs", name)
                XCTAssertEqual([list.acts, list.undoAct?.kind == .merge ? 1 : 0], [acts + 1, 1], name)

                let again = try list.merged(with: file)
                XCTAssertEqual([again.added, again.joinsNotes ? 1 : 0], [0, 0], name)
                if choice == .theirs { XCTAssertEqual(again.other, 0, name) }
                try list.merge(again, choice)
                XCTAssertEqual(KeptFile(list), content, name)
                XCTAssertEqual(list.acts, acts + 1, "\(name): the second one is no step")

                XCTAssertEqual(list.undo(), .done)
                XCTAssertEqual(drawn(list), before, name)
                XCTAssertEqual(list.frame.notes, "mine", name)
                XCTAssertEqual(list.redo(), .done)
                XCTAssertEqual(KeptFile(list), content, name)
            }
        }
    }

    /// Each row counts once: two that change and one that comes are three.
    func testTheActCountsEachRowOnce() throws {
        var list = try list([(0, row("a", 1)), (0, row("b", 2)), (0, row("same", 3))])
        let plan = try list.merged(with: try file([(0, row("A", 1)), (0, row("B", 2)), (0, row("same", 3)), (0, row("c", 4))]))
        XCTAssertEqual(counts(plan), [1, 1, 2])
        XCTAssertEqual(plan.meeting.map(\.row), list.shown.map(\.id))
        try list.merge(plan, .theirs)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .merge, rows: 3))
        XCTAssertEqual(drawn(list), "A B same c")
    }

    func testTheTypeAndTheUnknownFieldsFollowTheChoice() throws {
        func extra(_ fields: [String: String]) -> KeptExtra { KeptExtra(fields.mapValues { .text($0) }) }
        func with(_ file: KeptFile, _ extra: KeptExtra) -> [KeptLine] {
            file.lines.map { line in
                var row = line.content
                row.extra = extra
                return KeptLine(depth: line.depth, content: row)
            }
        }
        for choice in KeptMerge.Choice.allCases {
            var mine = try file([(0, row("a", 1))]), theirs = try file([(0, row("b", 1, .float, .red))])
            (mine.lines, mine.frame.extra) = (with(mine, extra(["x": "mine", "m": "1"])), extra(["x": "mine"]))
            (theirs.lines, theirs.frame.extra) = (with(theirs, extra(["x": "theirs", "t": "1"])), extra(["x": "theirs", "t": "1"]))
            theirs.frame.program = KeptFileProgram(name: "Other")
            mine.frame.program = KeptFileProgram(name: "Game")
            var list = KeptList()
            try list.open(mine)
            try list.merge(try list.merged(with: theirs), choice)
            let row = try XCTUnwrap(KeptFile(list).lines.first?.content), who = choice == .mine ? "mine" : "theirs"
            XCTAssertEqual(row.data?.kind, choice == .mine ? .number(.int32) : .number(.float))
            XCTAssertEqual(row.color, choice == .mine ? nil : .red)
            XCTAssertEqual(row.extra, extra(["x": who, "m": "1", "t": "1"]), "none is lost")
            XCTAssertEqual(list.frame.extra, extra(["x": who, "t": "1"]))
            XCTAssertEqual(list.frame.program?.name, "Game")
            let acts = list.acts
            try list.merge(try list.merged(with: theirs), choice)
            XCTAssertEqual(list.acts, acts)
        }
    }

    /// The own row knows the folder, its file does not.
    func testALibraryInAPersonsFolderFindsItself() throws {
        let place = KeptPlace.library(.named("/Users/example/Tools/a.dylib"), PlaceDistance(4))
        var list = KeptList()
        let ids = try list.add([KeptContent(name: "a", data: KeptData(place: place, kind: .int32))])
        var file = try KeptFile(reading: try KeptFile(list).written())
        XCTAssertEqual(counts(try list.merged(with: file)), [0, 1, 0])
        file.lines = file.lines.map { KeptLine(depth: $0.depth, content: KeptContent(name: "b", data: $0.content.data)) }
        try list.merge(try list.merged(with: file), .theirs)
        XCTAssertEqual(ids.first.flatMap { list[$0] }, KeptContent(name: "b", data: KeptData(place: place, kind: .int32)))
    }

    func testNotesAreJoinedAndNeverLost() {
        let cases = [("", "", ""), ("a", "", "a"), ("", "b", "b"), ("a", " \n", "a"), ("a", "b", "a\n\nb"), ("a", "a", "a"), ("a\n\nb", "b", "a\n\nb"),
                     ("a\n\nb", "a", "a\n\nb"), ("ab", "b", "ab\n\nb"), ("a\nb", "b", "a\nb\n\nb"), ("a\n", "b\n", "a\n\n\nb\n"), ("\u{E9}", "e\u{301}", "\u{E9}\n\ne\u{301}")]
        for (mine, theirs, wanted) in cases {
            let once = KeptFrame.joined(mine, theirs)
            XCTAssertEqual(Array(once.unicodeScalars), Array(wanted.unicodeScalars), "\(mine) + \(theirs)")
            XCTAssertEqual(Array(KeptFrame.joined(once, theirs).unicodeScalars), Array(once.unicodeScalars))
        }
    }

    func testAMergeThatDoesNotFitOrComesTooLateChangesNothing() throws {
        var limits = KeptLimits()
        (limits.rows, limits.depth) = (3, 2)
        var list = KeptList(limits: limits)
        let ids = try list.add([KeptLine(depth: 0, content: group("g")), KeptLine(depth: 1, content: row("a", 1))])
        let before = KeptFile(list), acts = list.acts
        XCTAssertEqual(refusal { _ = try list.merged(with: try file([(0, row("b", 2)), (0, row("c", 3))])) }, .tooManyRows(limit: 3))
        // `a` lies one deeper here than in the file.
        XCTAssertEqual(refusal { _ = try list.merged(with: try file([(0, row("a", 1)), (1, below("x", 4))])) }, .tooDeep(limit: 2))
        let long = String(repeating: "x", count: KeptFrame.notesLimit)
        try list.setNotes("y")
        XCTAssertEqual(refusal { _ = try list.merged(with: try file([], notes: long)) }, .notesTooLong(limit: KeptFrame.notesLimit))
        XCTAssertEqual(refusal { try list.setNotes(long + "x") }, .notesTooLong(limit: KeptFrame.notesLimit))
        XCTAssertEqual(list.undo(), .done)

        let plan = try list.merged(with: try file([(0, row("b", 2))]))
        try list.rename(Set(ids), to: "h")
        XCTAssertNil(refusal { _ = try list.merged(with: plan.file) })
        XCTAssertEqual(list.undo(), .done)
        try list.add([row("b", 2)])
        XCTAssertEqual(refusal { try list.merge(plan) }, .previewOutdated)
        XCTAssertEqual(list.undo(), .done)
        XCTAssertEqual(KeptFile(list), before)
        XCTAssertEqual(list.acts, acts + 3, "only what this row did itself")
    }

    /// A stranger can make a file in which all rows are at one place.
    func testThousandsOfRowsAtOnePlace() throws {
        let rows = (0..<5_000).map { (0, row("r\($0)", 1)) }
        var list = try list(rows)
        let plan = try list.merged(with: try file(rows.reversed().map { ($0.0, row($0.1.name + "x", 1)) }))
        XCTAssertEqual(counts(plan), [0, 0, 5_000])
        try list.merge(plan, .theirs)
        XCTAssertEqual(counts(try list.merged(with: plan.file)), [0, 5_000, 0])
    }

    // MARK: Open

    func testOpeningIsOneStepThatUndoTakesBack() throws {
        var list = try list([(0, group("g")), (1, row("a", 1)), (0, row("b", 2))], notes: "old")
        let old = KeptFile(list), acts = list.acts
        var new = try file([(0, row("n", 9)), (1, below("m", 4))], notes: "new")
        new.frame.program = KeptFileProgram(name: "Game", bundleID: "com.example.game")
        let ids = try list.open(new)
        XCTAssertEqual(ids.map { list[$0]?.name }, ["n", "m"])
        XCTAssertEqual(KeptFile(list), new)
        XCTAssertEqual(list.acts, acts + 1)
        XCTAssertEqual(list.undoAct, KeptAct(kind: .open, rows: 2))
        XCTAssertEqual(list.undo(), .done)
        XCTAssertEqual(KeptFile(list), old)
        XCTAssertEqual(drawn(list), "g(a) b")
        XCTAssertEqual(list.redo(), .done)
        XCTAssertEqual(KeptFile(list), new)

        var few = KeptLimits()
        few.rows = 1
        var small = KeptList(limits: few)
        XCTAssertEqual(refusal { try small.open(new) }, .tooManyRows(limit: 1))
        (few.rows, few.depth) = (5, 1)
        small = KeptList(limits: few)
        XCTAssertEqual(refusal { try small.open(new) }, .tooDeep(limit: 1))
        XCTAssertEqual([small.count, small.acts], [0, 0])
    }
}
