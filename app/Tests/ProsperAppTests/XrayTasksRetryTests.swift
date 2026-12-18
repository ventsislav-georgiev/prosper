import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2268 (operator 2026-12-01, beta.13: a remote session's ~1 MB, 127-task Tasks answer flipped rows -> "Reading…" ->
/// rows -> "Tasks unavailable" -> rows; beta.14 then froze the list under "Updated … ago" after one failed read). dch
/// 1.243.0 never exits non-zero for a failed tasks_command: it answers its built-in list (A) or none (B) with a
/// "tasks_command:" warn on the header, or the command's rows cut short with the warn on the done line (C). Each is a
/// failed read, as a non-refusal exit (1, 3, a signal, a local timeout): the rows stay and are read again at 2, 5, then
/// 15 s, as Questions (#2210); a refusal (2, 6) or over the cap still stops. Fakes only (XrayPollTests.PollRun),
/// synthetic answers of dch's shapes; no dch, no window.
@MainActor
final class XrayTasksRetryTests: XCTestCase {
    typealias Poll = XrayPollTests
    typealias Clock = XrayPollTests.Clock

    /// A synthetic `--tasks --json` answer of the large one's shape: a header, `n` task lines (20 of them ~16.5 KB, the
    /// rest ~7 KB: about 1 MB for 127), a done line.
    static func large(_ n: Int = 127, title: String = "Task") -> Data { answer("command", rows: rows(n, title: title)) }

    /// `n` task lines (20 of them ~16.5 KB, the rest ~7 KB).
    static func rows(_ n: Int, title: String = "Task") -> [String] {
        (0..<n).map { i -> String in
            let body = String(repeating: "step \(i) of the plan; ", count: (i < 20 ? 16_400 : 6_300) / 20)
            let status = ["pending", "done", "active", "dropped"][i % 4]
            return #"{"task":{"id":"\#(i + 1)","title":"\#(title) \#(i + 1)","status":"\#(status)","label":"\#(status)","note":"note \#(i)","description":"\#(body)","created":"2026-11-16T09:00:00Z","updated":"2026-11-16T10:00:00Z","blocked_by":[],"group":"work"}}"#
        }
    }

    /// One `--tasks --json` answer: dch's header (its source, a header warn), the rows, the done line (its warn).
    static func answer(_ source: String, warn: String? = nil, rows: [String] = [], doneWarn: String? = nil) -> Data {
        func w(_ s: String?) -> String { s.map { #","warn":"\#($0)""# } ?? "" }
        let header = #"{"schema":1,"block":"tasks","session":"api","session_id":"s-1","source":"\#(source)","title":"api","partial":false\#(w(warn))}"#
        return Data(([header] + rows + [#"{"done":true,"count":\#(rows.count),"dropped":0\#(w(doneWarn))}"#]).joined(separator: "\n").utf8)
    }

    static let exit1 = "tasks_command: exit 1: ledger unreadable"
    static let wall = "tasks_command: stopped early after 5 s"
    /// (A) the command failed with no row printed, a transcript there: dch's built-in list (Claude Code's own todos).
    static let builtIn = answer("claude", warn: exit1, rows: rows(2, title: "Claude"))
    /// (B) the same with no corpus: source none, the warn, no row (dch's failure line).
    static let failureLine = answer("none", warn: wall)
    /// (C) the command printed 40 rows, then hit the 5 s wall: its rows, the warn on the done line.
    static let cutShort = answer("command", rows: rows(40, title: "Cut"), doneWarn: wall)
    /// A built-in answer with no warn: the session has no tasks_command, or it answered nothing cleanly.
    static let builtInClean = answer("claude", rows: rows(2, title: "Claude"))

    /// Each shape's outcome: a warn starting "tasks_command:" (header or done line) or exit 1 / 3 / a signal is a
    /// failure; 2, 6 and over the cap a refusal; a built-in list with no warn (or another warn) an answer.
    func testOutcomesOfDchShapes() {
        let failed: [(String, Poll.Answer)] = [("A", (0, Self.builtIn)), ("B", (0, Self.failureLine)), ("C", (0, Self.cutShort)),
                                               ("exit 1", (1, Data())), ("exit 3", (3, Data())), ("signal", (15, Data()))]
        for (name, r) in failed { XCTAssertEqual(XrayPanelModel.parse(.tasks, r).outcome, .failed, name) }
        XCTAssertEqual(XrayPanelModel.parse(.tasks, (0, Self.builtIn)).why, Self.exit1)
        XCTAssertEqual(XrayPanelModel.parse(.tasks, (0, Self.cutShort)).why, Self.wall, "the done line's warn")
        for code in [Int32(2), 6, XrayPanels.overCap] { XCTAssertEqual(XrayPanelModel.parse(.tasks, (code, Data())).outcome, .refused, "\(code)") }
        XCTAssertEqual(XrayPanelModel.parse(.tasks, (0, Self.builtInClean)).outcome, .answer)
        XCTAssertEqual(XrayPanelModel.parse(.tasks, (0, Self.answer("command", rows: Self.rows(1), doneWarn: "tasks_command was slow"))).outcome,
                       .answer, "only the tasks_command: prefix")
    }

    func testSyntheticAnswerHasTheShape() {
        let d = Self.large()
        XCTAssertGreaterThan(d.count, 900_000)
        XCTAssertLessThan(d.count, 1_100_000)
        let p = XrayPanelModel.parse(.tasks, (0, d))
        XCTAssertEqual(p.tasks?.tasks.count, 127)
        XCTAssertTrue(p.final)
        XCTAssertEqual(p.outcome, .answer)
    }

    /// The flip: on the large remote list, a read dch answered with its built-in list (A) replaced the 127 rows with
    /// Claude's own 2; its failure line (B) with none; the cut-short rows (C) with 40; exit 1, 3 and a signal stopped the
    /// poll until the dch path moved. Now each keeps the rows, no "Updating…", no stale line, and the list is read again
    /// 2 s later; that read's answer replaces the rows. Red at base: A, B, C replace the rows; no read at +2 s.
    func testLargeListKeepsItsRowsOnAFailedReadAndRetriesAtTwoSeconds() async {
        for bad: Poll.Answer in [(0, Self.builtIn), (0, Self.failureLine), (0, Self.cutShort), (15, Data()), (1, Data()), (3, Data())] {
            let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(remote: true, clock)
            run.tasks = (0, Self.large())
            await Poll().open(p, run)
            XCTAssertEqual(p.tasks?.tasks.count, 127, "control: the large list landed")
            let shown = p.tasks
            run.tasks = bad
            await Poll().tick(p, clock, at: 15)
            XCTAssertEqual(run.tasksReads, 2, "control: the poll read")
            XCTAssertEqual(p.tasks, shown, "status \(bad.status): the shown rows stay")
            XCTAssertFalse(p.updating(.tasks), "status \(bad.status)")
            XCTAssertFalse(p.loading(.tasks), "status \(bad.status): never Reading…")
            XCTAssertEqual(p.staleLine(.tasks), [], "status \(bad.status): still polling, no stale line")
            XCTAssertFalse(p.unreachable)
            run.tasks = (0, Self.large(126, title: "Moved"))
            await Poll().tick(p, clock, at: 16.9)
            XCTAssertEqual(run.tasksReads, 2, "status \(bad.status): not before 2 s")
            await Poll().tick(p, clock, at: 17)
            XCTAssertEqual(run.tasksReads, 3, "status \(bad.status): read again at 2 s")
            XCTAssertEqual(p.tasks?.tasks.count, 126, "status \(bad.status): the answer replaces the rows")
            XCTAssertEqual(p.tasks?.tasks.first?.title, "Moved 1")
            XCTAssertEqual(p.staleLine(.tasks), [])
            await Poll().tick(p, clock, at: 31.9)
            XCTAssertEqual(run.tasksReads, 3, "status \(bad.status): back on the 15 s cadence")
            await Poll().tick(p, clock, at: 32)
            XCTAssertEqual(run.tasksReads, 4)
            p.stop()
        }
    }

    /// A local timeout (-1) in a row: 2, 5, then 15 s, then the 5 s cadence; past the retries the kept list says its
    /// age; an answer then replaces it with no stale line. Red at base: one failure stopped the poll (tasksStopped).
    func testFailuresBackOffThenTheCadenceAndAnAnswerClearsTheStaleLine() async {
        let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(clock)
        await Poll().open(p, run)
        let shown = p.tasks
        run.tasks = (-1, Data())
        var at: TimeInterval = 5
        await Poll().tick(p, clock, at: at)
        XCTAssertEqual(run.tasksReads, 2)
        for (n, gap) in [2.0, 5, 15, 5].enumerated() {
            await Poll().tick(p, clock, at: at + gap - 0.5)
            XCTAssertEqual(run.tasksReads, 2 + n, "not before \(gap) s")
            at += gap
            await Poll().tick(p, clock, at: at)
            XCTAssertEqual(p.tasks, shown, "the rows stay")
        }
        XCTAssertEqual(run.tasksReads, 6, "2, 5, 15, then the 5 s cadence")
        XCTAssertEqual(p.staleLine(.tasks).count, 1, "past the retries the kept list says its age")
        XCTAssertTrue(p.staleLine(.tasks).first?.hasPrefix("Updated") == true, "\(p.staleLine(.tasks))")
        XCTAssertFalse(p.updating(.tasks))
        run.tasks = (0, Self.large(3))
        await Poll().tick(p, clock, at: at + 5)
        XCTAssertEqual(run.tasksReads, 7)
        XCTAssertEqual(p.tasks?.tasks.count, 3, "the answer replaces the rows")
        XCTAssertEqual(p.staleLine(.tasks), [], "and the stale line goes")
        XCTAssertFalse(p.tasksStopped)
    }

    /// A refusal (2, 6) and an over-cap answer still stop the Tasks poll, rows kept, stale line shown (#2268: exit 1 is
    /// retried, testLargeListKeepsItsRowsOnAFailedReadAndRetriesAtTwoSeconds).
    func testRefusalAndOverCapStillStop() async {
        for code in [Int32(2), 6, XrayPanels.overCap] {
            let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(clock)
            await Poll().open(p, run)
            run.tasks = (code, Data())
            await Poll().tick(p, clock, at: 5)
            XCTAssertNotNil(p.tasks, "status \(code): the rows stay")
            for s in [7.0, 10, 20, 60] { await Poll().tick(p, clock, at: s) }
            XCTAssertEqual(run.tasksReads, 2, "status \(code): no retry")
            XCTAssertTrue(p.tasksStopped, "status \(code)")
            XCTAssertEqual(p.staleLine(.tasks).count, 1, "status \(code): the stopped list says its age")
            p.stop()
        }
    }

    /// The first open of a session with kept rows: the kept rows show at once and stay through the open's reads (a
    /// failed one included) until a whole answer swaps them in one step; no state in between hides the list (no
    /// Reading…, no "Tasks unavailable", no "No tasks"). Red at base: the failure line put no rows ("No tasks").
    func testFirstOpenWithKeptRowsNeverHidesTheList() async {
        let keep = XrayPanels.keepRows
        defer { XrayPanels.keepRows = keep }
        XrayPanels.keepRows = { true }
        let panels = XrayPanels(), clock = Clock(), run = Poll.PollRun()
        let target = XrayTarget(name: "example-host:api", dir: nil)
        panels.keep(target, XrayPanels.Kept(tasks: XrayPanelModel.parse(.tasks, (0, Self.large())).tasks, anchors: [:]))
        let p = Poll().panel(remote: true, clock)
        p.panels = panels
        var hidden: [String] = []
        let s = p.objectWillChange.sink { [weak p] _ in
            DispatchQueue.main.async { if let p, !p.has(.tasks) { hidden.append(p.emptyLines(.tasks).joined()) } }
        }
        defer { s.cancel() }
        run.tasks = (0, Self.failureLine)
        p.read(dch: "/fake/dch", run: run.run)
        XCTAssertEqual(p.tasks?.tasks.count, 127, "the kept rows show on this frame")
        XCTAssertTrue(p.loaded, "drawn at once")
        await p.reading?.value
        XCTAssertEqual(p.tasks?.tasks.count, 127, "a failed open read keeps the kept rows")
        XCTAssertFalse(p.loading(.tasks))
        run.tasks = (0, Self.large(5, title: "Fresh"))
        await Poll().tick(p, clock, at: 2)
        XCTAssertEqual(p.tasks?.tasks.map(\.title).first, "Fresh 1", "the retry's answer swaps in")
        XCTAssertEqual(p.tasks?.tasks.count, 5)
        XCTAssertFalse(p.updating(.tasks))
        await Task.yield()
        XCTAssertEqual(hidden, [], "no state hid the list")
        p.stop()
    }

    /// (A) on the first read, nothing shown: never Claude's list, never "Tasks unavailable": Reading… (no count) until
    /// the 2 s retry's answer. Red at base: the built-in list shows.
    func testWarnedFirstReadStaysReadingThenTheRetryShowsTheRows() async {
        let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(remote: true, clock)
        run.tasks = (0, Self.builtIn)
        await Poll().open(p, run)
        XCTAssertTrue(p.answered, "control: the open's reads answered")
        XCTAssertNil(p.tasks, "never the built-in list")
        XCTAssertTrue(p.loading(.tasks))
        XCTAssertEqual(p.emptyLines(.tasks), [XrayPanelModel.reading])
        XCTAssertEqual(p.title(.tasks), "Tasks", "no count")
        run.tasks = (0, Self.large())
        await Poll().tick(p, clock, at: 2)
        XCTAssertEqual(run.tasksReads, 2, "read again at 2 s")
        XCTAssertEqual(p.tasks?.tasks.count, 127)
        XCTAssertFalse(p.updating(.tasks))
        XCTAssertEqual(p.staleLine(.tasks), [])
        p.stop()
    }

    /// Nothing shown and the first read plus its three retries failed: "Tasks unavailable" with dch's warn (one line), and
    /// the poll goes on at the cadence; its answer then shows the rows. (B) and exit 3 the same, with no warn line.
    /// Red at base: the open's (A) shows Claude's list; exit 3 stops the poll.
    func testThreeFailedRetriesWithNothingShownSayUnavailableWithTheWarn() async {
        for (bad, why) in [((Int32(0), Self.builtIn), [Self.exit1]), ((0, Self.failureLine), [Self.wall]), ((3, Data()), [])] {
            let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(remote: true, clock)
            run.tasks = bad
            await Poll().open(p, run)
            for at in [2.0, 7, 22] {
                XCTAssertEqual(p.emptyLines(.tasks), [XrayPanelModel.reading], "\(why): Reading… through the retries")
                await Poll().tick(p, clock, at: at)
            }
            XCTAssertEqual(run.tasksReads, 4, "the open's read and three retries")
            XCTAssertNil(p.tasks)
            XCTAssertEqual(p.emptyLines(.tasks), ["Tasks unavailable"] + why)
            await Poll().tick(p, clock, at: 36.9)
            XCTAssertEqual(run.tasksReads, 4, "then the 15 s cadence")
            run.tasks = (0, Self.large(3))
            await Poll().tick(p, clock, at: 37)
            XCTAssertEqual(run.tasksReads, 5, "never stopped")
            XCTAssertEqual(p.tasks?.tasks.count, 3)
            XCTAssertNil(p.tasksWhy)
            p.stop()
        }
    }

    /// (C) is all there is after the retries: its rows show cut ("Updating…", no count), with its warn in the footer,
    /// never as a whole list; the next whole answer replaces them. Red at base: the 40 rows land as whole at once.
    func testCutShortRowsShowPastTheRetriesWhenNothingElseIs() async {
        let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(remote: true, clock)
        run.tasks = (0, Self.cutShort)
        await Poll().open(p, run)
        XCTAssertNil(p.tasks, "not on the first read")
        for at in [2.0, 7] { await Poll().tick(p, clock, at: at) }
        XCTAssertTrue(p.loading(.tasks), "nor through the retries")
        await Poll().tick(p, clock, at: 22)
        XCTAssertEqual(p.tasks?.tasks.count, 40, "past them: the cut-short rows")
        XCTAssertTrue(p.updating(.tasks), "under Updating…")
        XCTAssertEqual(p.title(.tasks), "Tasks", "no count")
        XCTAssertTrue(p.footer.contains(Self.wall), "\(p.footer)")
        XCTAssertEqual(p.staleLine(.tasks), [])
        run.tasks = (0, Self.large())
        await Poll().tick(p, clock, at: 37)
        XCTAssertEqual(p.tasks?.tasks.count, 127)
        XCTAssertFalse(p.updating(.tasks))
        p.stop()
    }

    /// A built-in answer with no warn is the session's list (no tasks_command, or it answered nothing cleanly): shown,
    /// replacing the rows, as today. Green at base (a pin).
    func testBuiltInAnswerWithoutAWarnIsShown() async {
        let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(remote: true, clock)
        await Poll().open(p, run)
        run.tasks = (0, Self.builtInClean)
        await Poll().tick(p, clock, at: 15)
        XCTAssertEqual(p.tasks?.tasks.map(\.title), ["Claude 1", "Claude 2"])
        XCTAssertFalse(p.updating(.tasks))
        p.stop()
    }

    /// The follow's tasks block (dch re-runs the command on the stream): (A) and (C) blocks never replace the shown
    /// list, a state repeating one counts it once, and a good block replaces the rows. Red at base: (A) shows Claude's list.
    func testFollowBlockWithTheWarnKeepsTheRows() async {
        let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(remote: true, clock)
        run.tasks = (0, Self.large())
        await Poll().open(p, run)
        let shown = p.tasks
        for bad in [Self.builtIn, Self.cutShort] {
            let s = XrayFollow.State(anchors: [:], tasks: XrayTasks.parse(bad))
            p.takeFollow(s)
            p.takeFollow(s)
            XCTAssertEqual(p.tasks, shown, "the rows stay")
        }
        XCTAssertEqual(p.tasksFails, 2, "each block once")
        p.takeFollow(XrayFollow.State(anchors: [:], tasks: XrayTasks.parse(Self.large(4, title: "Moved"))))
        XCTAssertEqual(p.tasks?.tasks.count, 4, "a good block replaces them")
        XCTAssertEqual(p.tasksFails, 0)
        p.stop()
    }

    /// QA n1: the follow polls no Tasks (no 2/5/15 s ladder) and a repeated warned block counts once, so with nothing
    /// shown a warned follow block lands at once, past the retries: built-in rows never shown, "Tasks unavailable" plus
    /// the warn; a repeat changes nothing. Red at base: the tab stays Reading….
    func testFollowWarnedBuiltInBlockWithNothingShownSaysUnavailableAtOnce() async {
        let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(remote: true, clock)
        run.tasks = (3, Data())
        await Poll().open(p, run)
        XCTAssertEqual(p.emptyLines(.tasks), [XrayPanelModel.reading])
        let s = XrayFollow.State(anchors: [:], tasks: XrayTasks.parse(Self.builtIn))
        p.takeFollow(s)
        p.takeFollow(s)
        XCTAssertNil(p.tasks, "the built-in rows are not shown")
        XCTAssertEqual(p.emptyLines(.tasks), ["Tasks unavailable", Self.exit1])
        p.stop()
    }

    /// The same with the command's rows cut short (warn on the done line): shown cut, under Updating…, no count.
    func testFollowWarnedCutShortBlockWithNothingShownShowsTheCutRowsAtOnce() async {
        let clock = Clock(), run = Poll.PollRun(), p = Poll().panel(remote: true, clock)
        run.tasks = (3, Data())
        await Poll().open(p, run)
        p.takeFollow(XrayFollow.State(anchors: [:], tasks: XrayTasks.parse(Self.cutShort)))
        XCTAssertEqual(p.tasks?.tasks.count, 40)
        XCTAssertTrue(p.updating(.tasks))
        XCTAssertEqual(p.title(.tasks), "Tasks")
        p.stop()
    }
}
