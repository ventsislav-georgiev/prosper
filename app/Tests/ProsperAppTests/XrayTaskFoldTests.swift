import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2240 (operator 2026-11-30: "make it also for tasks, and make pending and done collapsed by default, only inprogress
/// to be expanded by default"): the Tasks list's In progress, Pending and Done groups fold behind their headers as the
/// Questions list's Answered does (#2232). Model rows only: no window, no key event, no real dch, nothing in defaults.
@MainActor
final class XrayTaskFoldTests: XCTestCase {

    override func tearDown() { XrayPanels.probed = nil }

    static let inProgress = XrayFold(.tasks, "In progress"), pending = XrayFold(.tasks, "Pending"), done = XrayFold(.tasks, "Done")

    /// The XrayPanelTasksTests list (1 in progress, 2 pending, 1 done) on top, its Questions below.
    func panel(_ tasks: (Int32, Data) = (0, XrayPanelTasksTests.tasksOut)) -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        p.apply(tasks: tasks, memory: (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)))
        p.takeQuestions((0, XrayQuestionsTabTests.out))
        p.below = { .questions }
        return p
    }

    /// Opens Pending and Done (rows written before #2240 that read every task line follow the new default this way).
    static func unfold(_ p: XrayPanelModel) {
        p.toggleFold(pending)
        p.toggleFold(done)
    }

    func headers(_ p: XrayPanelModel) -> [String] {
        p.taskLines.compactMap { l in l.header.map { "\($0) \(l.fold.map { $0 ? "open" : "shut" } ?? "-")" } }
    }

    /// The defaults: In progress open, Pending and Done shut (their rows not built), each header naming its group for
    /// the click; a second drawer starts the same (nothing kept in defaults). Red with Pending's or Done's default open
    /// in XrayFold.groups, or with taskLines passing no fold (every row drawn under plain headers).
    func testInProgressIsOpenAndPendingAndDoneAreFoldedByDefault() {
        let p = panel()
        XCTAssertEqual(headers(p), ["In progress 1 open", "Pending 2 shut", "Done 1 shut"])
        XCTAssertEqual(p.taskLines.map(\.id), ["h:In progress", "t:1", "h:Pending", "h:Done"])
        XCTAssertEqual(p.taskLines.compactMap(\.group), ["In progress", "Pending", "Done"])
        XCTAssertTrue(p.isOpen(Self.inProgress) && !p.isOpen(Self.pending) && !p.isOpen(Self.done))
        XCTAssertEqual(p.title(.tasks), "Tasks 3", "the tab still counts every open task")
        XCTAssertEqual(headers(panel()), headers(p), "another drawer starts the same")
    }

    /// A click opens and shuts a group, In progress included, and moves no list generation (the reader's row is kept).
    /// Red with toggleFold writing nothing for the Tasks groups (e.g. only Answered handled).
    func testAClickOpensAndShutsAGroup() {
        let p = panel()
        let gens = (p.paneGen(.tasks), p.paneGen(.questions))
        p.toggleFold(Self.pending)
        XCTAssertEqual(headers(p), ["In progress 1 open", "Pending 2 open", "Done 1 shut"])
        XCTAssertEqual(p.taskLines.map(\.id), ["h:In progress", "t:1", "h:Pending", "t:12", "t:13", "h:Done"])
        p.toggleFold(Self.inProgress)
        XCTAssertEqual(p.taskLines.map(\.id), ["h:In progress", "h:Pending", "t:12", "t:13", "h:Done"])
        p.toggleFold(Self.pending)
        p.toggleFold(Self.inProgress)
        XCTAssertEqual(headers(p), ["In progress 1 open", "Pending 2 shut", "Done 1 shut"], "back to the defaults")
        XCTAssertTrue(p.paneGen(.tasks) == gens.0 && p.paneGen(.questions) == gens.1, "no list moved to its top")
        p.toggleFold(XrayFold(.questions, "Open"))
        XCTAssertTrue(p.foldOpen[XrayFold(.questions, "Open")] == nil, "a group that does not fold keeps no state")
        XCTAssertEqual(XrayFold.groups[XrayFold(.tasks, "Dropped")], false, "operator: only In progress opens by default")
        XCTAssertFalse(p.answeredOpen, "the Questions list's Answered is its own")
    }

    /// A Tasks filter that matches inside folded Pending opens it while it is typed; a click then shuts it; clearing the
    /// filter folds it again (the person's choice), and the next match opens it again. Red with foldShown ignoring the
    /// filter (13 hidden under "Pending 1"), or with the top filter's clearing not forgetting the click (the next match
    /// came up shut).
    func testAFilterMatchInsideFoldedPendingOpensItUntilCleared() {
        let p = panel()
        p.filter = "ship"
        XCTAssertEqual(p.taskLines.map(\.id), ["h:Pending", "t:13"])
        XCTAssertEqual(headers(p), ["Pending 1 open"])
        XCTAssertFalse(p.isOpen(Self.pending), "the person's choice is untouched")
        XCTAssertEqual(p.taskFilterNote(p.taskLines), ["1 of 4"])
        p.toggleFold(Self.pending)
        XCTAssertEqual(p.taskLines.map(\.id), ["h:Pending"], "a click shuts what the filter opened")
        XCTAssertFalse(p.isOpen(Self.pending))
        p.filter = ""
        XCTAssertEqual(headers(p), ["In progress 1 open", "Pending 2 shut", "Done 1 shut"], "folded again")
        p.filter = "ship"
        XCTAssertEqual(headers(p), ["Pending 1 open"], "a new filter opens it again")
        p.filter = "old"
        XCTAssertEqual(p.taskLines.map(\.id), ["h:Done", "t:9"], "Done the same")
        p.bottomFilter = "flag"
        XCTAssertEqual(p.taskLines.map(\.id), ["h:Done", "t:9"], "the bottom filter opens nothing on top")
    }

    /// #2227 with #2240: a lone Pending group holding the tab's count has no header, so it is drawn open (no rows hide
    /// behind a missing header), filtered or not. Red with lines asking `fold` for a headerless group: no line at all.
    func testALoneGroupWithoutAHeaderShowsItsRows() {
        let rows = XrayPanelTasksTests.rows
        let p = panel((0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.header, rows[1], rows[2], XrayPanelTasksTests.done])))
        XCTAssertEqual(p.title(.tasks), "Tasks 2")
        XCTAssertEqual(p.taskLines.map(\.id), ["t:12", "t:13"])
        XCTAssertFalse(p.isOpen(Self.pending), "its default is untouched; only the drawing opens it")
        p.filter = "ship"
        XCTAssertEqual(p.taskLines.map(\.id), ["t:13"])
        p.toggleFold(Self.pending)
        p.filter = ""
        XCTAssertEqual(p.taskLines.map(\.id), ["t:12", "t:13"], "still drawn open")
        let doneOnly = panel((0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.header, rows[3], XrayPanelTasksTests.done])))
        XCTAssertEqual(doneOnly.taskLines.map(\.id), ["h:Done"], "a lone Done keeps its header (tab 0), the control")
    }

    /// Answered keeps its own state: the Tasks groups' clicks and filters do not reach it, nor the Questions filter's
    /// clearing a click that shut a filtered Tasks group. Red with one shared filter-closed flag or a fold keyed by
    /// title only across lists.
    func testAnsweredAndTheTasksGroupsAreSeparate() {
        let p = panel()
        p.toggleAnswered()
        XCTAssertTrue(p.answeredOpen)
        XCTAssertFalse(p.isOpen(Self.pending), "opening Answered opens no Tasks group")
        p.filter = "ship"
        p.toggleFold(Self.pending)
        p.bottomFilter = "flag"
        p.bottomFilter = ""
        XCTAssertEqual(p.taskLines.map(\.id), ["h:Pending"], "the Questions filter's clearing leaves the Tasks click")
        XCTAssertFalse(p.answeredFilterClosed)
        XCTAssertTrue(p.answeredShown(p.shownQuestionGroups), "Answered as the person left it")
    }
}
