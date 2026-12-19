import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2182 (operator 2026-11-29, "all tabs to be always visible, and just show not available or empty label when selected,
/// never dynamic hiding"): every X-ray drawer tab stays in its strip across a cached replay, a one-shot read, a follow
/// block or a failure; the tab the person picked is kept; a tab with no rows says "No …", a failed or refused read
/// "… unavailable". Fakes only: the follow seam, fake runners, no dch, no window.
@MainActor
final class XrayTabsStayTests: XCTestCase {
    typealias T = XrayFollowTasksTests
    typealias S = XrayFollowSchedulesTests
    static let top: [XrayTab] = [.tasks, .memory, .prompts]   // under XCTest: the Refs and Search gates are off

    /// Tasks emptied by a follow block, then Memory: each tab stays, the picked one stays picked, its "No …" shows, and
    /// rows coming back fill it. Red at base: tabs dropped the empty tab and takeFollow moved the picked tab (XrayPanel:645).
    func testTasksAndMemoryEmptiedByAFollowBlockStayPicked() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, XrayChaptersTests.Run().run)
            t.send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"]))
            p.select(.tasks)
            t.send(fake, T.blocks(tasks: [], memories: ["m1"]))
            XCTAssertTrue(p.tasks == nil, "control: the block emptied Tasks")
            XCTAssertEqual(p.tabs, Self.top)
            XCTAssertEqual(p.tab, .tasks, "the picked tab stays")
            XCTAssertEqual(p.emptyLines(.tasks), ["No tasks for this session"])
            XCTAssertEqual(p.title(.tasks), "Tasks 0", "the title as before")
            t.send(fake, T.blocks(tasks: ["2"], memories: ["m1"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["2"])
            p.select(.memory)
            t.send(fake, T.blocks(tasks: ["2"], memories: []))
            XCTAssertTrue(p.memory == nil, "control: the block emptied Memory")
            XCTAssertEqual(p.tabs, Self.top)
            XCTAssertEqual(p.tab, .memory, "the picked tab stays")
            XCTAssertEqual(p.emptyLines(.memory), ["No memory for this session"])
            p.stop()
        }
    }

    /// One-shot reads: Tasks and Memory refused (exit 6, 2) over shown rows keep them (#2259, R3: they said unavailable
    /// before) with no Updating…; a later whole answer with no row says "No memory". Red at base: the tabs vanished, and
    /// landed() moved the shown tab.
    func testFailedOneShotReadsSayUnavailableAndKeepTheTab() async {
        let c = XrayChaptersTests(), clock = XrayChaptersTests.Clock(), run = XrayChaptersTests.Run()
        let p = c.panel(XrayChaptersTests.local, clock)
        await c.open(p, run)
        p.select(.memory)
        await p.reading?.value   // the switch's Memory read lands first
        p.take((6, Data()))
        p.takeMemory((2, Data()))
        XCTAssertEqual(p.tabs, Self.top)
        XCTAssertEqual(p.tab, .memory, "the picked tab stays")
        XCTAssertNotNil(p.tasks, "#2259: the shown Tasks list stays")
        XCTAssertNotNil(p.memory, "#2259: the shown Memory list stays")
        XCTAssertFalse(p.updating(.tasks) || p.updating(.memory))
        p.takeMemory((0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.memory[0], #"{"done":true,"count":0,"dropped":0}"#])))
        XCTAssertEqual(p.emptyLines(.memory), ["No memory for this session"], "an answer with no row: empty, not unavailable")
        p.stop()
    }

    /// Prompts: no chapters read at all says unavailable (never "No prompts": nothing answered); a refused chapters poll (exit 6) on the shown Prompts tab keeps
    /// it and (#2259, R3) its shown chapters, with no Updating…. Red at base: the tab went and the strip moved to Tasks (landed()).
    func testPromptsWithNoChaptersStaysAndSaysWhy() async {
        let c = XrayChaptersTests(), clock = XrayChaptersTests.Clock(), run = XrayChaptersTests.Run()
        let none = c.panel(XrayChaptersTests.local, clock)
        none.fromDch = { false }   // no chapters read
        await c.open(none, run)
        XCTAssertTrue(none.dchChapters == nil)
        XCTAssertEqual(none.tabs, Self.top)
        XCTAssertEqual(none.tab, .prompts, "opened on Prompts, kept")
        XCTAssertEqual(none.emptyLines(.prompts), ["Prompts unavailable"])
        let p = c.panel(XrayChaptersTests.local, clock)
        await c.open(p, run)
        XCTAssertTrue(p.has(.prompts), "control: the chapters came")
        run.chapters = (6, Data())
        await c.tick(p, clock, at: 15)
        XCTAssertNotNil(p.dchChapters, "#2259: the poll was refused, the shown chapters stay")
        XCTAssertFalse(p.updating(.prompts))
        XCTAssertEqual(p.tabs, Self.top)
        XCTAssertEqual(p.tab, .prompts, "the picked tab stays")
        none.stop(); p.stop()
    }

    /// Refs (gate on): an empty list keeps the tab with "No refs"; a failed refs read says unavailable. Red at base: no
    /// Refs tab for an empty list.
    func testRefsEmptyOrFailedStays() {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let r = XrayRefsTabTests()
        let p = r.applied("[]")
        p.select(.refs)
        XCTAssertEqual(p.tabs, Self.top + [.refs])
        XCTAssertEqual(p.tab, .refs)
        XCTAssertEqual(p.emptyLines(.refs), ["No refs for this session"])
        p.takeRefs((3, Data()))
        XCTAssertEqual(p.tabs, Self.top + [.refs])
        XCTAssertEqual(p.tab, .refs, "the picked tab stays")
        XCTAssertEqual(p.emptyLines(.refs), ["Refs unavailable"])
    }

    /// The bottom pane: Questions with no row says "No questions", a refused read says unavailable; Schedules with no
    /// block says "No schedules", the host's older dch keeps "needs dch" (has(.schedules), its list's note). The top tab
    /// stays through each. Red at base: no "unavailable" (XrayPanelView.none said "No questions" for a refusal too).
    func testBottomQuestionsAndSchedulesSayEmptyOrUnavailable() {
        let p = XrayTabPriorityTests.sevenTabs()
        p.answeredAll()
        p.select(.memory)
        p.takeQuestions((0, XrayPanelTasksTests.ndjson([XrayQuestionsTabTests.header, #"{"done":true,"count":0,"dropped":0}"#])))
        XCTAssertFalse(p.has(.questions))
        XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session."])
        p.takeQuestions((2, Data()))   // #2210: a refusal (exit 2); a failed read keeps "No questions" and is retried
        XCTAssertEqual(p.emptyLines(.questions), ["Questions unavailable"])
        p.schedules = nil
        XCTAssertEqual(p.emptyLines(.schedules), ["Schedules unavailable"], "no follow carries --schedules: never No …")
        p.schedulesNote = "needs dch 1.188.0"
        XCTAssertTrue(p.has(.schedules), "the note draws in the Schedules list, its wording kept")
        XCTAssertEqual(p.tab, .memory, "no update moved the top tab")
        XCTAssertEqual(XrayBottomTab.allCases.count, 5, "the bottom strip draws every tab")
    }

    /// Operator 2026-11-29, "never lie the user that there is not data": before its source answered a tab is loading (no
    /// "No …", no count), also after the other reads answered; after an empty answer it says "No …" with its count. Red
    /// with the heard test gone from loading(_:).
    func testLoadingUntilTheSourceAnswersThenNo() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        XCTAssertEqual(p.emptyLines(.tasks), [XrayPanelModel.reading])
        XCTAssertEqual(p.title(.tasks), "Tasks", "no final-looking count")
        XCTAssertEqual(p.spoken(.tasks), "Tasks, loading")
        p.takeMemory((0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)))
        p.answeredAll()
        XCTAssertEqual(p.emptyLines(.tasks), [XrayPanelModel.reading], "Tasks has not answered")
        p.take((0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.header, #"{"done":true,"count":0,"dropped":0}"#])))
        XCTAssertEqual(p.emptyLines(.tasks), ["No tasks for this session"])
        XCTAssertEqual(p.title(.tasks), "Tasks 0")
        XCTAssertEqual(p.tab, .tasks)
        let r = XrayPanelModel(target: XrayTarget(name: "example-host:api", dir: nil), tab: .tasks)
        r.take((4, Data()))
        XCTAssertTrue(r.unreachable, "control: the host did not answer")
        XCTAssertEqual(r.emptyLines(.tasks), ["Tasks unavailable"], "no rows to keep: unavailable, not loading for good")
    }

    /// The Schedules title is drawn whichever tab shows: with the bottom pane off Schedules, a recurring row's expiry
    /// redraws it once (the count drops), and no redraw happens before it. Red with the expiry tick limited to a shown
    /// Schedules tab again (XrayPoller tick).
    func testSchedulesTitleDropsAtExpiryOffItsTab() async throws {
        let s = S()
        try await s.withFollow { fake, panels in
            let clock = XrayFollowTests.Clock()
            let p = await s.panel(panels, clock: clock)
            p.below = { .questions }
            let soon = #"{"schedule":{"id":"x1","kind":"cron","status":"pending","recurring":true,"cron":"* * * * *","human":"every minute","durable":false,"prompt":"p","next":null,"expires":""# + S.iso(30) + #"","fires":1}}"#
            s.send(fake, [XrayFollowTests.snapshot()] + S.schedules([soon, S.cron("c1")]))
            clock.t = S.base
            XCTAssertEqual(p.title(.schedules), "Schedules 2")
            p.tick()
            let r0 = p.schedulesRedraws
            for t in [1.0, 10, 29] { clock.t = S.base + t; p.tick() }
            XCTAssertEqual(p.schedulesRedraws, r0, "no redraw before the expiry")
            clock.t = S.base + 31
            p.tick()
            XCTAssertEqual(p.schedulesRedraws, r0 + 1, "one redraw at the expiry")
            XCTAssertEqual(p.title(.schedules), "Schedules 1")
            for t in [32.0, 90] { clock.t = S.base + t; p.tick() }
            XCTAssertEqual(p.schedulesRedraws, r0 + 1, "none after it")
            p.stop()
        }
    }
}
