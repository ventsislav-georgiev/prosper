import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2231 (operator 2026-11-30: "18" typed in the Questions filter also showed in the Tasks filter and narrowed Tasks) and
/// #2156 (QA R0aa7b3ae n2: ⌘F and the answer editor never reached the bottom pane): the drawer's top and bottom panes
/// share one XrayPanelModel, each with its own filter and focus. Model rows only: no window, no key event, no real dch.
@MainActor
final class XrayPaneFilterTests: XCTestCase {

    override func tearDown() { XrayPanels.probed = nil }

    /// Tasks and Memory on top, Questions in the bottom pane (shown: `below` says Questions).
    func panel(below: XrayTab? = .questions) -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        p.apply(tasks: (0, XrayPanelTasksTests.tasksOut), memory: (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)))
        p.takeQuestions((0, XrayQuestionsTabTests.out))
        p.below = { below }
        p.bottomFolded = { false }   // #2392: a folded shared bottom pane polls Questions; not this row's case
        return p
    }

    func taskIds(_ p: XrayPanelModel) -> [String] { p.taskLines.compactMap(\.task?.id) }
    func questionIds(_ p: XrayPanelModel) -> [String] { p.questionLines.compactMap(\.task?.id) }

    /// Red at base: shownQuestionGroups filtered through the one `filter` (XrayPanel.swift:943), so "port" typed under
    /// Questions emptied Tasks too, and "ship" typed on top emptied Questions.
    func testEachPaneFiltersOnlyItsOwnList() {
        let p = panel()
        XrayTaskFoldTests.unfold(p)   // #2240: Pending and Done are folded by default
        let tasks = taskIds(p), questions = questionIds(p)
        XCTAssertEqual(tasks.count, 4)
        XCTAssertEqual(questions.count, 3, "#2232: the answered one is under its collapsed header")
        p.bottomFilter = "port"
        XCTAssertEqual(questionIds(p), ["OQ-2"], "the bottom list narrows")
        XCTAssertEqual(taskIds(p), tasks, "the top list does not")
        XCTAssertEqual(p.filter, "", "nor does the top field's text change")
        XCTAssertEqual(p.taskFilterNote(p.taskLines), [], "no \"<shown> of <total>\" on top for a bottom filter")
        p.bottomFilter = ""
        p.filter = "ship"
        XCTAssertEqual(taskIds(p), ["13"])
        XCTAssertEqual(questionIds(p), questions, "a top filter leaves the bottom list whole")
        XCTAssertEqual(p.bottomFilter, "")
        XCTAssertEqual(p.taskFilterNote(p.taskLines), ["1 of 4"])
    }

    /// The field binds the drawing pane's filter: Questions the bottom's, every top tab the top's.
    func testTheFieldBindsItsPanesFilter() {
        let p = panel()
        XCTAssertEqual(XrayPane(.questions), .bottom)
        XCTAssertEqual(XrayPane(.schedules), .bottom)
        for t in [XrayTab.tasks, .memory, .prompts, .search, .refs] { XCTAssertEqual(XrayPane(t), .top, t.rawValue) }
        p[filter: XrayPane(.questions)] = "18"
        XCTAssertEqual(p.bottomFilter, "18")
        XCTAssertEqual(p.filter, "", "the operator's 18 stays in the bottom field")
        p[filter: XrayPane(.tasks)] = "ship"
        XCTAssertEqual(p.filter, "ship")
        XCTAssertEqual(p.bottomFilter, "18")
    }

    /// Red with bottomFilter's didSet calling listChanged(): a bottom keystroke moved the top list to its top (listGen)
    /// and rebuilt Prompts (promptMemo). A top keystroke leaves the bottom list's generation alone.
    func testABottomKeystrokeInvalidatesOnlyTheBottomList() {
        let p = panel()
        _ = p.prompts
        let (built, top, bottom) = (p.promptsBuilt, p.listGen, p.paneGen(.questions))
        p.bottomFilter = "port"
        XCTAssertEqual(p.listGen, top, "the top list keeps its place")
        XCTAssertEqual(p.paneGen(.tasks), top)
        XCTAssertEqual(p.paneGen(.questions), bottom + 1, "the bottom list starts at its top")
        _ = p.prompts
        XCTAssertEqual(p.promptsBuilt, built, "Prompts is not rebuilt")
        p.bottomFilter = "port"
        XCTAssertEqual(p.paneGen(.questions), bottom + 1, "the same text: no change")
        p.filter = "ship"
        XCTAssertEqual(p.paneGen(.questions), bottom + 1, "a top keystroke leaves the bottom list")
        XCTAssertEqual(p.paneGen(.tasks), top + 1)
    }

    /// Esc clears its own pane's filter, then closes (the other pane's text stays).
    func testEscClearsItsOwnPanesFilter() {
        let p = panel()
        var closed = 0
        p.close = { closed += 1 }
        (p.filter, p.bottomFilter) = ("ship", "port")
        p.escape(.bottom)
        XCTAssertEqual(p.bottomFilter, "")
        XCTAssertEqual(p.filter, "ship", "the top's text stays")
        XCTAssertEqual(closed, 0)
        p.escape(.top)
        XCTAssertEqual(p.filter, "")
        XCTAssertEqual(closed, 0)
        p.escape(.bottom)
        XCTAssertEqual(closed, 1, "an empty filter: Esc closes, as on top")
    }

    /// #2156 (QA #1486 n1): Esc while the answer editor is open cancels the answer and keeps the drawer; the next Esc
    /// (an empty filter) closes it. Red at TIP: escape(.bottom) went straight to close().
    func testEscInTheAnswerEditorCancelsItFirst() throws {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayChaptersTests.base }
        p.takeQuestions((0, XrayAnswerTests.out()))
        p.below = { .questions }
        var closed = 0
        p.close = { closed += 1 }
        let q = try XCTUnwrap(p.questions?.tasks.first { $0.id == "OQ-7" })
        p.openAnswer(q)
        XCTAssertTrue(p.answerQuestion?.id == "OQ-7")
        p.escape(.bottom)
        XCTAssertTrue(p.answerQuestion == nil, "the answer is cancelled")
        XCTAssertFalse(p.answerFocused)
        XCTAssertEqual(closed, 0, "the drawer stays")
        p.escape(.bottom)
        XCTAssertEqual(closed, 1, "then an empty filter: Esc closes")
    }

    /// #2236 (QA #1486 v986 INFO 1): editor open, the keys in the bottom filter with text: Esc clears the filter and keeps
    /// the answer and its text; the next Esc (empty filter) cancels the answer; the third closes. Red at TIP: the
    /// first Esc cancelled the answer.
    func testEscInTheBottomFilterWithTextKeepsTheAnswer() throws {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayChaptersTests.base }
        p.takeQuestions((0, XrayAnswerTests.out()))
        p.below = { .questions }
        var closed = 0
        p.close = { closed += 1 }
        let q = try XCTUnwrap(p.questions?.tasks.first { $0.id == "OQ-7" })
        p.openAnswer(q)
        p.answerText = "draft"
        p.bottomFilterFocused = true
        p.answerFocused = false
        p.bottomFilter = "port"
        p.escape(.bottom)
        XCTAssertEqual(p.bottomFilter, "", "the filter is cleared")
        XCTAssertTrue(p.answerQuestion?.id == "OQ-7", "the answer stays open")
        XCTAssertEqual(p.answerText, "draft")
        XCTAssertEqual(closed, 0)
        p.escape(.bottom)
        XCTAssertTrue(p.answerQuestion == nil, "the empty filter: the answer is cancelled")
        XCTAssertEqual(closed, 0)
        p.escape(.bottom)
        XCTAssertEqual(closed, 1)
    }

    /// #2236: the editor has the keys while the bottom filter still holds text: Esc cancels the answer (the editor's Esc),
    /// the filter text is kept. Pins the answerFocused term of the gate (the other rows have an empty filter).
    func testEscInTheFocusedEditorCancelsItWhateverTheFilterHolds() throws {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayChaptersTests.base }
        p.takeQuestions((0, XrayAnswerTests.out()))
        p.below = { .questions }
        var closed = 0
        p.close = { closed += 1 }
        let q = try XCTUnwrap(p.questions?.tasks.first { $0.id == "OQ-7" })
        p.openAnswer(q)
        p.bottomFilter = "port"
        p.answerFocused = true
        p.escape(.bottom)
        XCTAssertTrue(p.answerQuestion == nil, "the answer is cancelled")
        XCTAssertEqual(p.bottomFilter, "port", "the filter text is kept")
        XCTAssertEqual(closed, 0)
    }

    /// Focus is per pane: the bottom's flag never sets the top's, nor the reverse; each notes the pane that had it.
    func testFocusStaysPerPane() {
        let p = panel()
        XCTAssertEqual(p.focusPane, .top, "a new panel: the top")
        p.bottomFilterFocused = true
        XCTAssertFalse(p.filterFocused, "the bottom field's focus is not the top's")
        XCTAssertEqual(p.focusPane, .bottom)
        p.bottomFilterFocused = false
        p.filterFocused = true
        XCTAssertFalse(p.bottomFilterFocused)
        XCTAssertEqual(p.focusPane, .top)
        p.filterFocused = false
        XCTAssertEqual(p.focusPane, .top, "losing focus keeps the pane that last had it")
        p.noteFocus(.bottom)
        XCTAssertEqual(p.focusPane, .bottom)
        p.noteFocus(.top)
        XCTAssertEqual(p.focusPane, .top, "the drawer itself took focus")
    }

    /// The ⌘F rule (report.txt): the pane that last had focus while it shows a filter, else the top. Red at base:
    /// key() only ever set filterFocused (XrayPanel.swift:1131), the top's.
    func testCommandFTargetsThePaneThatLastHadFocus() {
        let p = panel()
        XCTAssertTrue(p.key("f", command: true))
        XCTAssertTrue(p.filterFocused, "nothing focused yet: the top")
        XCTAssertFalse(p.bottomFilterFocused)
        p.filterFocused = false
        p.bottomFilterFocused = true
        p.bottomFilterFocused = false   // focus went elsewhere (the terminal): the bottom last had it
        XCTAssertTrue(p.key("f", command: true))
        XCTAssertTrue(p.bottomFilterFocused, "⌘F with the bottom pane at Questions focuses ITS filter")
        XCTAssertFalse(p.filterFocused, "never the top's")
        p.bottomFilterFocused = false
        p.filterFocused = true
        p.filterFocused = false
        XCTAssertTrue(p.key("f", command: true))
        XCTAssertTrue(p.filterFocused, "the top last had focus: the top")
        XCTAssertFalse(p.bottomFilterFocused)
    }

    /// The bottom pane folded or at Schedules shows no filter: ⌘F goes to the top even when the bottom last had focus.
    func testCommandFFallsBackToTheTopWithoutABottomFilter() {
        for below in [XrayTab?.none, .schedules] {
            let p = panel(below: below)
            p.bottomFilterFocused = true
            p.bottomFilterFocused = false
            XCTAssertEqual(p.findPane, .top, "\(String(describing: below))")
            XCTAssertTrue(p.key("f", command: true))
            XCTAssertTrue(p.filterFocused, "\(String(describing: below))")
            XCTAssertFalse(p.bottomFilterFocused)
        }
    }

    /// "/" types inside any field: the top filter, the bottom filter, the answer editor (red without each guard).
    func testSlashTypesInEveryField() {
        let p = panel()
        p.bottomFilterFocused = true
        XCTAssertFalse(p.key("/", command: false), "in the bottom filter a slash types")
        p.bottomFilterFocused = false
        p.answerFocused = true
        XCTAssertFalse(p.key("/", command: false), "in the answer editor a slash types")
        XCTAssertFalse(p.filterFocused)
        p.answerFocused = false
        XCTAssertTrue(p.key("/", command: false), "outside every field: the filter of the pane that last had focus")
        XCTAssertTrue(p.bottomFilterFocused, "the editor is the bottom pane's")
    }

    /// #2156: opening the answer editor gives it the keys (the bottom pane's); Cancel gives them back. Red at base: no
    /// answerFocused, openAnswer (XrayAnswer.swift:121-126) set no focus.
    func testTheAnswerEditorTakesFocus() throws {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayChaptersTests.base }
        p.takeQuestions((0, XrayAnswerTests.out()))
        p.below = { .questions }
        let q = try XCTUnwrap(p.questions?.tasks.first { $0.id == "OQ-7" })
        XCTAssertFalse(p.answerFocused)
        p.openAnswer(q)
        XCTAssertTrue(p.answerQuestion?.id == "OQ-7")
        XCTAssertTrue(p.answerFocused, "the editor takes focus on open")
        XCTAssertEqual(p.focusPane, .bottom)
        XCTAssertFalse(p.filterFocused)
        XCTAssertFalse(p.bottomFilterFocused)
        p.cancelAnswer()
        XCTAssertFalse(p.answerFocused, "Cancel gives the keys back")
        XCTAssertTrue(p.key("f", command: true))
        XCTAssertTrue(p.bottomFilterFocused, "⌘F after the editor: the bottom pane's filter")
    }
}
