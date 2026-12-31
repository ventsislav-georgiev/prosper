import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// Waits for what is meant, not for a time.
@MainActor
func labUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () -> Bool) async {
    for _ in 0..<12_000 where !isSo() { try? await Task.sleep(for: .milliseconds(5)) }
    XCTAssertTrue(isSo(), what, file: file, line: line)
}

/// #3455: a list of another program before it is taken. All lists here are made by hand.
@MainActor
final class ProcessLabSavedForeignTests: XCTestCase {
    static let english = Locale(identifier: "en_US")

    static func row(_ name: String, _ depth: Int = 0, _ kind: ForeignKind = .number(.int32), at place: UInt64 = 0x1000) -> ForeignRow {
        var row = ForeignRow(depth: depth)
        (row.name, row.kind, row.place) = (name, kind, kind == .group || kind == .script ? .none : .at(.address(place)))
        return row
    }

    /// 0 Player (group): 1 Health, 2 Deep (group): 3 Gold, 4 Silver; 5 Fly (script); 6 Speed, a value with 7 Slow inside.
    static func list(scripts: [ForeignText]? = nil) -> ForeignList {
        var list = ForeignList()
        list.rows = [row("Player", 0, .group), row("Health", 1, at: 0x1000), row("Deep", 1, .group), row("Gold", 2, at: 0x1010), row("Silver", 2, at: 0x1020),
                     row("Fly", 0, .script), row("Speed", 0, at: 0x1030), row("Slow", 1, at: 0x1040)]
        list.notes = "Their notes"
        (list.summary.rows, list.summary.groups, list.summary.whole) = (8, 2, 5)
        (list.summary.marks, list.summary.parts) = ([.script: 1], [.script: 1, .tableScript: 1, .keys: 1])
        list.scripts = scripts ?? [ForeignText(row: 5, title: "Fly", text: "first line\n\tsecond"), ForeignText(row: nil, title: "", text: "whole")]
        list.keys = [ForeignKeys(row: 1, keys: ["Control", "F1"], title: "Set to 100")]
        return list
    }

    static func foreign(_ list: ForeignList, isAdding: Bool = false, mine: Int = 0) -> ProcessLabForeign {
        ProcessLabForeign(ProcessLabForeignRows(list), lines: ForeignListWords.lines(list.summary, locale: english), problem: nil, name: "table",
                          url: URL(fileURLWithPath: "/Users/example/table"), isAdding: isAdding, mine: mine, locale: english)
    }

    private func names(_ foreign: ProcessLabForeign) throws -> [String] { try foreign.order(nil).file().get().lines.map(\.content.name) }
    private func done(_ r: LabSavedRig, file: StaticString = #filePath, line: UInt = #line) async {
        await labUntil("the work ends", file: file, line: line) { r.saved.work == nil }
    }

    // MARK: ticks

    func testATickAtAGroupIsForAllInsideIt() throws {
        let f = Self.foreign(Self.list())
        XCTAssertTrue(f.ticks.count == 8 && !f.isPart && f.canTake, "all at first")
        f.turnAll(false)
        f.turn(0)
        XCTAssertEqual(try names(f), ["Player", "Health", "Deep", "Gold", "Silver"])
        XCTAssertEqual(f.ticks.count, 5)
        f.turn(3)
        XCTAssertEqual(try names(f), ["Player", "Health", "Deep", "Silver"], "one that is not ticked does not come")
        XCTAssertEqual([0, 1, 2, 3, 4, 5].map(f.state), [.part, .all, .part, .none, .all, .none])
        f.turn(0)
        XCTAssertEqual(f.state(0), .all, "a half tick becomes a whole one")
        f.turn(0)
        XCTAssertEqual(f.ticks.count, 0)
    }

    func testWhatLiesAboveComesAndAnEmptyGroupGoes() throws {
        let f = Self.foreign(Self.list())
        f.turnAll(false)
        f.turn(4)
        XCTAssertEqual(try names(f), ["Player", "Deep", "Silver"])
        XCTAssertEqual(f.ticks.count, 3, "the number says what comes")
        f.turn(4)
        XCTAssertEqual(f.ticks.count, 0, "no group without anything in it")
        f.turn(7)
        XCTAssertEqual(try names(f), ["Speed", "Slow"])
        f.turn(7)
        XCTAssertEqual(try names(f), ["Speed"], "a value has a tick of its own")
        XCTAssertEqual(f.state(6), .part)
        f.turnAll(true)
        XCTAssertEqual(try names(f).count, 8)
    }

    func testWithNoneTickedNothingIsTaken() async throws {
        let r = LabSavedRig(tempDir()), f = Self.foreign(Self.list())
        r.saved.showForTest(.foreign(f))
        f.turnAll(false)
        XCTAssertFalse(f.canTake)
        r.saved.take(f)
        XCTAssertTrue(r.saved.work == nil && r.saved.sheet != nil && r.names.isEmpty)
    }

    // MARK: taking

    func testTheNotesComeOnlyWithTheWholeList() throws {
        let f = Self.foreign(Self.list())
        XCTAssertEqual(try f.order(nil).file().get().frame.notes, "Their notes")
        f.turn(1)
        XCTAssertEqual(try f.order(nil).file().get().frame.notes, "")
    }

    func testAPartIsTakenIntoTheList() async throws {
        let r = LabSavedRig(tempDir()), f = Self.foreign(Self.list())
        r.saved.showForTest(.foreign(f))
        f.turnAll(false)
        f.turn(0)
        r.saved.take(f)
        XCTAssertTrue(f.isTaking && !f.canTake)
        f.turn(5)
        r.saved.take(f)
        await done(r)
        XCTAssertEqual(r.names, ["Player"])
        XCTAssertEqual(r.kept.list.count, 5, "no tick changes while it is taken")
        XCTAssertTrue(r.saved.sheet == nil && r.saved.document.url == nil)
    }

    func testAPartIsAddedThroughThePlan() async throws {
        let r = LabSavedRig(tempDir()), f = Self.foreign(Self.list(), isAdding: true)
        r.kept.add([LabSavedRig.row("Mine", 0x1040)])
        r.saved.showForTest(.foreign(f))
        f.turnAll(false)
        f.turn(6)
        r.saved.take(f)
        await done(r)
        guard case .adding(let adding)? = r.saved.sheet else { return XCTFail("no plan: \(r.kept.problem ?? "")") }
        XCTAssertEqual([adding.plan.added, adding.plan.other], [1, 1])
        XCTAssertEqual(r.names, ["Mine"], "asked first")
    }

    /// More rows than the list holds: said in the sheet, and a part of them can go.
    func testTooManyRowsAreSaidAndAPartCanGo() async throws {
        var list = ForeignList()
        list.rows = (0...KeptLimits().rows).map { Self.row("Row \($0)", at: UInt64($0) * 8) }
        let f = Self.foreign(list), r = LabSavedRig(tempDir())
        r.saved.showForTest(.foreign(f))
        r.saved.take(f)
        await done(r)
        XCTAssertEqual(f.problem, "The list can hold 10,000 rows at most.")
        XCTAssertTrue(r.saved.sheet != nil && r.names.isEmpty && !f.canTake)
        f.turn(3)
        XCTAssertTrue(f.problem == nil && f.canTake)
        r.saved.take(f)
        await done(r)
        XCTAssertEqual(r.kept.list.count, 10_000)
    }

    /// Closed while it was being taken, by Escape or with the window.
    func testAClosedSheetTakesNothing() async throws {
        for isWindow in [false, true] {
            let r = LabSavedRig(tempDir()), f = Self.foreign(Self.list())
            r.saved.showForTest(.foreign(f))
            r.saved.take(f)
            if isWindow { r.saved.leave() } else { r.saved.closeSheet() }
            XCTAssertNil(r.saved.work)
            for _ in 0..<40 { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(r.names.isEmpty && r.saved.sheet == nil)
        }
    }

    // MARK: scripts for the notes

    func testScriptsGoIntoTheNotesOnlyWhenAskedFor() throws {
        let f = Self.foreign(Self.list())
        XCTAssertTrue(f.canKeepScripts && !f.keepsScripts)
        XCTAssertFalse(try f.order(nil).file().get().frame.notes.contains("second"))
        f.keepsScripts = true
        XCTAssertEqual(try f.order(nil).file().get().frame.notes, "Their notes\n\nScripts, not run\n\nFly\nfirst line\n\tsecond\n\nScript\nwhole")
        f.turn(1)
        XCTAssertEqual(try f.order(nil).file().get().frame.notes, "Scripts, not run\n\nFly\nfirst line\n\tsecond", "that of the whole list stays behind")
        f.turn(5)
        XCTAssertFalse(f.canKeepScripts, "no chosen row has one")
        XCTAssertEqual(try f.order(nil).file().get().frame.notes, "")
    }

    func testScriptsThatDoNotFitAreSaidBefore() throws {
        let limit = KeptFrame.notesLimit, big = String(repeating: "\u{E9}", count: limit * 3 / 10)
        let f = Self.foreign(Self.list(scripts: [ForeignText(row: 5, title: "One", text: big), ForeignText(row: 5, title: "Two", text: big), ForeignText(row: 5, title: "Three", text: "small")]))
        XCTAssertEqual(f.left, 0, "nobody asked for them")
        f.keepsScripts = true
        XCTAssertEqual(f.left, 1)
        XCTAssertEqual(ProcessLabForeignWords.left(1, Self.english), "1 script does not fit into the notes and stays behind.")
        XCTAssertEqual(ProcessLabForeignWords.left(1_200, Self.english), "1,200 scripts do not fit into the notes and stay behind.")
        let notes = try f.order(nil).file().get().frame.notes
        XCTAssertTrue(notes.contains("One (Fly)\n") && !notes.contains("Two (Fly)\n") && notes.hasSuffix("Three (Fly)\nsmall"))
        XCTAssertLessThanOrEqual(notes.utf8.count, limit)
    }

    func testAPartNamesTheScriptsOfTheListThatStayBehind() throws {
        let big = String(repeating: "x", count: KeptFrame.notesLimit), none = Self.foreign(Self.list(scripts: [ForeignText(row: 5, title: "Big", text: big)]))
        XCTAssertEqual(none.staysWords, "Only a part is taken: the notes of the list stay behind.")
        none.keepsScripts = true
        none.turn(1)
        XCTAssertEqual(none.leftWords, "1 script does not fit into the notes and stays behind.")
        let f = Self.foreign(Self.list(scripts: [ForeignText(row: nil, title: "Main", text: big), ForeignText(row: 5, title: "Big", text: big)]))
        XCTAssertEqual(f.staysWords, "Only a part is taken: the notes and 1 script of the whole list stay behind.")
        XCTAssertEqual(ProcessLabForeignWords.stays(1_200, Self.english), "Only a part is taken: the notes and 1,200 scripts of the whole list stay behind.")
        f.keepsScripts = true
        XCTAssertEqual(f.leftWords, "2 scripts do not fit into the notes and stay behind.")
        f.turn(1)
        XCTAssertEqual(f.leftWords, "1 script of the chosen rows does not fit into the notes and stays behind.", "none is counted twice")
        XCTAssertEqual(try f.order(nil).file().get().frame.notes, "")
        f.turnAll(true)
        XCTAssertEqual(f.left, 2, "with all rows it belongs to them again")
    }

    /// To the byte, with their notes and those that are there.
    func testTheRoomInTheNotesIsCountedExactly() throws {
        let used = "Their notes\n\nScripts, not run\n\nOne (Fly)\n".utf8.count + 100 + 2
        for (more, left) in [(0, 0), (1, 1)] {
            let text = String(repeating: "a", count: KeptFrame.notesLimit - used + more)
            let f = Self.foreign(Self.list(scripts: [ForeignText(row: 5, title: "One", text: text)]), isAdding: true, mine: 100)
            f.keepsScripts = true
            XCTAssertEqual(f.left, left)
            var mine = KeptList()
            try mine.setNotes(String(repeating: "m", count: 100))
            guard case .success = f.order(mine).file() else { return XCTFail("the notes are too long") }
        }
    }

    // MARK: finding, opening

    private final class Held: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Void, Never>] = []
        var count: Int { lock.withLock { waiting.count } }
        func wait() async { await withCheckedContinuation { new in lock.withLock { waiting.append(new) } } }
        func letGo(_ at: Int) { lock.withLock { waiting.indices.contains(at) ? waiting[at] : nil }?.resume() }
    }

    func testOnlyTheAnswerForTheLastTextCounts() async throws {
        let f = Self.foreign(Self.list()), held = Held()
        f.search = { run in
            await held.wait()
            return run()
        }
        f.find("gold")
        await labUntil("the first is on its way") { held.count == 1 }
        f.find("SPEED")
        await labUntil("the second is on its way") { held.count == 2 }
        held.letGo(1)
        await labUntil("the second is there") { f.shown == [6] }
        held.letGo(0)
        for _ in 0..<40 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(f.shown, [6])
        f.find("")
        XCTAssertEqual(f.shown.count, 8)
    }

    func testFoundRowsComeWithThoseAboveAndTicksStay() async throws {
        let f = Self.foreign(Self.list())
        f.setOpen(0, false)
        XCTAssertEqual(f.shown, [0, 5, 6, 7])
        f.setOpen(1, false)
        XCTAssertTrue(f.isOpen(1), "nothing lies in it")
        f.find(" g\u{D3}ld ")
        await labUntil("it is found") { f.shown == [0, 2, 3] }
        f.setOpen(2, false)
        XCTAssertEqual(f.shown, [0, 2])
        XCTAssertEqual(f.ticks.count, 8)
        f.find("")
        XCTAssertEqual(f.shown, [0, 5, 6, 7], "closed as before")
        f.setOpen(0, true)
        XCTAssertEqual(f.shown.count, 8)
    }

    // MARK: a stranger's text

    func testNoSignOfAStrangerTurnsOrHidesAText() {
        let line = { ProcessLabForeignText.line($0) }, script = { ProcessLabForeignText.script($0) }
        XCTAssertEqual(line("a\u{202E}b\u{200B}c\nd\u{2066}\u{0}"), "a\\u{202E}b\\u{200B}c\\u{A}d\\u{2066}\\u{0}")
        XCTAssertEqual(line("e" + String(repeating: "\u{301}", count: 50)).unicodeScalars.count, 4)
        XCTAssertEqual(line("Gr\u{F6}\u{DF}e \u{1F469}\u{200D}\u{1F680} \u{2764}\u{FE0F}"), "Gr\u{F6}\u{DF}e \u{1F469}\u{200D}\u{1F680} \u{2764}\u{FE0F}")
        XCTAssertEqual(line("a\u{200D}b"), "a\\u{200D}b")
        XCTAssertEqual(line(String(repeating: "x", count: 5_000)).count, ProcessLabForeignText.longest + 1)
        XCTAssertEqual(script("a\r\nb\rc\n\td\u{202E}\u{2028}"), "a\nb\nc\n\td\\u{202E}\\u{2028}")
        XCTAssertEqual(ProcessLabForeignText.script("abcde\nfg", lineMax: 2), "ab\ncd\ne\nfg")
        var list = Self.list(scripts: [ForeignText(row: 0, title: "t\u{202E}", text: "s\u{202E}")])
        (list.rows[0].name, list.rows[1].kind) = ("n\u{202E}", .custom("c\u{202E}"))
        list.rows[3].place = .at(.library(.named("l\u{202E}ib"), .zero))
        list.keys = [ForeignKeys(row: 0, keys: ["k\u{202E}"], title: "w\u{202E}")]
        list.notes = "o\u{202E}\n\tp"
        XCTAssertEqual(ProcessLabForeignWords.text(0, list), "o\\u{202E}\n\tp")
        XCTAssertFalse(ProcessLabForeignRows(list).text(of: [0]).unicodeScalars.contains("\u{202E}"), "a script in the notes")
        let f = Self.foreign(list), pane = ProcessLabForeignRowsPane(f)
        var all = (0..<f.textCount).flatMap { [f.textTitle($0).title, f.textTitle($0).owner, ProcessLabForeignWords.text($0, list)] }
        for row in 0..<f.rows.count { for column in ProcessLabForeignRowsPane.Column.allCases { all += [pane.content(row, column).text, pane.content(row, column).hint] } }
        all.append(f.rows.text(of: [0]))
        XCTAssertFalse(all.contains { $0.unicodeScalars.contains("\u{202E}") }, "\(all)")
        XCTAssertGreaterThanOrEqual(all.count { $0.contains("\\u{202E}") }, 7)
    }

    /// #3475: what is taken is what was shown, and it is counted as it is taken.
    func testTheNotesAreTakenAsTheyAreShown() throws {
        var list = Self.list(scripts: [])
        list.notes = "a\u{200B}b\r\n\tc\u{202E}d"
        let shown = "a\\u{200B}b\n\tc\\u{202E}d"
        XCTAssertEqual(ProcessLabForeignWords.text(0, list), shown)
        for isAdding in [false, true] { XCTAssertEqual(try Self.foreign(list, isAdding: isAdding).order(nil).file().get().frame.notes, shown) }
        XCTAssertEqual(list.file().frame.notes, list.notes, "the engine changes nothing by itself")
        // One hidden sign of 3 bytes is written out in 8: with it the script does not fit any more.
        let room = KeptFrame.notesLimit - "a\\u{202E}".utf8.count - 2 - "Scripts, not run\n\nFly\n".utf8.count
        for (more, left) in [(0, 0), (1, 1)] {
            list.scripts = [ForeignText(row: 5, title: "Fly", text: String(repeating: "x", count: room + more))]
            list.notes = "a\u{202E}"
            let f = Self.foreign(list)
            f.keepsScripts = true
            XCTAssertEqual(f.left, left)
            XCTAssertEqual(try f.order(nil).file().get().frame.notes.utf8.count, left == 0 ? KeptFrame.notesLimit : "a\\u{202E}".utf8.count)
        }
    }

    // MARK: how long it takes

    /// 100,000 rows. The numbers are printed: a Mac that is busy makes no row red.
    func testALargeListIsWholeAndQuick() async throws {
        var list = ForeignList()
        list.rows = (0..<100_000).map { $0 % 10 == 0 ? Self.row("Group \($0)", 0, .group) : Self.row("Row \($0)", 1, at: UInt64($0) * 8) }
        let clock = ContinuousClock()
        var rows: ProcessLabForeignRows?, found: [Bool] = []
        let build = clock.measure { rows = ProcessLabForeignRows(list) }, made = try XCTUnwrap(rows)
        let find = clock.measure { found = made.found("row 99999") }
        let f = Self.foreign(list), pane = ProcessLabForeignRowsPane(f)
        pane.frame = NSRect(x: 0, y: 0, width: 736, height: 300)
        let first = clock.measure { pane.layoutSubtreeIfNeeded() }
        let few = ProcessLabForeignRowsPane(Self.foreign(Self.list()))
        few.frame = pane.frame
        let small = clock.measure { few.layoutSubtreeIfNeeded() }
        var again: ProcessLabForeign?
        let opening = clock.measure { again = ProcessLabForeign(made, lines: [], problem: nil, name: "", url: f.url, isAdding: false, mine: 0, locale: Self.english) }
        XCTAssertEqual(again?.shown.count, 100_000)
        let close = clock.measure { f.setOpen(0, false) }, none = clock.measure { f.turnAll(false) }, all = clock.measure { f.turnAll(true) }, one = clock.measure { f.turn(0) }
        print("3455 TIMES build(off main) \(build) find(off main) \(find) first \(first) of 8 rows \(small) state \(opening) close \(close) none \(none) all \(all) one \(one)")
        XCTAssertEqual(found.indices.filter { found[$0] }, [99_990, 99_999])
        XCTAssertEqual(f.shown.count, 99_991)
        XCTAssertEqual(f.ticks.count, 99_990)
        XCTAssertGreaterThan(pane.made, 0)
        XCTAssertLessThan(pane.made, 2_000, "only what is in sight")
    }
}
