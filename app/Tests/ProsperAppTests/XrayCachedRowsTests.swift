import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2525 (operator 2026-12-10, "yes, do it for all consistently, show cached and updating dynamically"): every X-ray tab
/// draws its cached or partial rows at once under "Updating…" and the live answer replaces them in place, with no empty
/// frame between; a failed refresh keeps them; a count and a "No …" line are never final until the source is complete
/// (the bottom slot draws the #2520 loader over rows under "Updating…"; a final empty Questions or Schedules is "0").
/// Fakes only: the follow seam, fake runners, no dch, no window, no input.
@MainActor
final class XrayCachedRowsTests: XCTestCase {
    typealias H = XrayHonestLoadingTests
    typealias T = XrayFollowTasksTests
    typealias S = XrayFollowSchedulesTests

    static let q1 = #"{"question":{"id":"OQ-3","title":"Ship the flag on?","status":"pending","label":"OPEN"}}"#
    static let q2 = #"{"question":{"id":"OQ-5","title":"Drop the flag?","status":"pending","label":"OPEN"}}"#
    static let partialQuestions = XrayQuestionsTabTests.header.replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#)

    /// Tasks, Memory and Prompts from a running follow: the partial blocks (and the range-cut first paint) show at once
    /// under "Updating…" with no count; the whole ones swap in, in one step each, never through an empty list. Red with
    /// land's `!ended` back (Tasks and Memory say Reading… until the whole block).
    func testFollowedTabsShowPartialRowsAtOnceThenTheWholeBlock() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, H.partialReads)
            XCTAssertTrue(p.tasks == nil && p.memory == nil, "control: the open's partial reads had no rows")
            var tasks: [[String]?] = []
            let a = p.$tasks.dropFirst().sink { tasks.append($0?.tasks.map(\.id)) }
            defer { a.cancel() }
            t.send(fake, [H.rangeSnapshot] + H.tasks(partial: true, ["1"]) + H.memory(partial: true, ["m1"]))
            for tab in [XrayTab.tasks, .memory, .prompts] {
                XCTAssertTrue(p.has(tab), "\(tab): rows at once")
                XCTAssertTrue(p.updating(tab), "\(tab): under Updating…")
                XCTAssertEqual(p.title(tab), tab.rawValue, "\(tab): no count while partial")
                XCTAssertFalse(p.ready(tab), "\(tab): not final")
            }
            t.send(fake, H.tasks(partial: true, []) + H.memory(partial: true, []))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1"], "an empty partial Tasks block never empties the rows")
            XCTAssertEqual(p.memory?.items.map(\.id), ["m1"], "nor an empty partial Memory block")
            t.send(fake, [H.full, XrayFollowTests.snapshot()] + H.tasks(partial: false, ["1", "2"]) + H.memory(partial: false, ["m1", "m2"]))
            for tab in [XrayTab.tasks, .memory, .prompts] {
                XCTAssertFalse(p.updating(tab) || p.cut.contains(tab), "\(tab): the whole answer is final")
            }
            XCTAssertEqual(p.title(.tasks), "Tasks 2")
            XCTAssertEqual(p.title(.memory), "Memory 2")
            XCTAssertEqual(tasks, [["1"], ["1", "2"]], "Tasks: rows, then the whole rows, no empty step")
            XCTAssertEqual(p.memory?.items.map(\.id), ["m1", "m2"], "Memory: the whole block")
            p.stop()
        }
    }

    /// Refs from a running follow: a partial snapshot's refs show at once, cut; the reset's empty state never empties them
    /// (land's `empty`); the whole snapshot swaps in. Red with land's `!ended` back (Reading…) or the Refs `empty` gone.
    func testRefsPartialSnapshotShowsAtOnceAndTheResetNeverEmptiesIt() async throws {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        func snap(_ refs: [String], complete: Bool) -> String {
            let r = refs.map { #"{"key":"issue:"# + $0 + #"","shape":"issue","text":""# + $0 + #"","count":2}"# }.joined(separator: ",")
            // a Claude snapshot cut to its range: dch's fast first paint (XrayFollow: the state is not complete)
            return XrayFollowTests.snapshot(#"{"schema":1,"corpus":"claude","chapters":[{"anchor":"s:10","offset":10,"i":1,"title":"one","kind":"prompt"}],"refs":["#
                + r + #"],"dropped_keys":0"# + (complete ? "" : #","complete":false,"why":"range""#) + "}")
        }
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, XrayChaptersTests.Run().run)
            var seen: [[String]?] = []
            let s = p.$refs.dropFirst().sink { seen.append($0?.entries.map(\.text)) }
            defer { s.cancel() }
            t.send(fake, [snap(["#12"], complete: false)])
            XCTAssertEqual(p.follow?.state?.complete, false, "control: a partial snapshot")
            XCTAssertEqual(p.refs?.entries.map(\.text), ["#12"], "the partial refs at once")
            XCTAssertTrue(p.updating(.refs) && p.cut.contains(.refs))
            XCTAssertEqual(p.title(.refs), "Refs", "no count while partial")
            t.send(fake, [XrayFollowTests.reset])
            XCTAssertEqual(p.refs?.entries.map(\.text), ["#12"], "the reset's empty state never empties them")
            XCTAssertNotEqual(p.emptyLines(.refs), [H.reading])
            t.send(fake, [snap(["#12", "#13"], complete: true)])
            XCTAssertEqual(p.refs?.entries.map(\.text), ["#12", "#13"], "the whole snapshot swaps in")
            XCTAssertFalse(p.updating(.refs) || p.cut.contains(.refs))
            XCTAssertTrue(p.title(.refs).hasSuffix("2"), p.title(.refs))
            XCTAssertFalse(seen.contains { $0 == nil || $0?.isEmpty == true }, "no empty frame: \(seen)")
            p.stop()
        }
    }

    /// Schedules from a running follow: a partial block's rows at once (cut, the bottom loader), then the whole block.
    /// Red with land's `!ended` back.
    func testSchedulesPartialBlockShowsAtOnce() async throws {
        let s = S()
        try await s.withFollow { fake, panels in
            let p = await s.panel(panels)
            let head = S.header().replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#)
            s.send(fake, [XrayFollowTests.snapshot(), head, S.cron("c1"), H.done(1)])
            XCTAssertEqual(p.schedules?.schedules.count, 1, "the partial row at once")
            XCTAssertTrue(p.updating(.schedules))
            XCTAssertEqual(XrayBottomTitles.state(p, .schedules), .loading, "the loader in the bottom slot, not a count")
            s.send(fake, [head, H.done(0)])
            XCTAssertEqual(p.schedules?.schedules.count, 1, "an empty partial block never empties the row")
            s.send(fake, S.schedules([S.cron("c1"), S.cron("c2")]))
            XCTAssertEqual(p.schedules?.schedules.count, 2)
            XCTAssertFalse(p.updating(.schedules))
            XCTAssertEqual(XrayBottomTitles.state(p, .schedules), .known(2))
            p.stop()
        }
    }

    /// One-shot reads (Tasks, Memory, Questions): partial rows show, cut; an empty partial read never empties them (before
    /// it put nil: Reading…, an empty frame); the whole answer swaps in. Red with the `empty` argument gone at a take.
    func testOneShotCutRowsStayThroughAnEmptyPartialRead() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.take((0, H.ndjson(H.tasks(partial: true, ["1"]))))
        XCTAssertTrue(p.cut.contains(.tasks), "control: cut rows")
        p.take((0, H.ndjson(H.tasks(partial: true, []))))
        XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1"], "Tasks: an empty partial read leaves the rows")
        XCTAssertTrue(p.updating(.tasks))
        p.take((0, H.ndjson(H.tasks(partial: false, ["1", "2"]))))
        XCTAssertEqual(p.title(.tasks), "Tasks 2")

        let m = XrayPanelModel(target: XrayChaptersTests.local, tab: .memory)
        m.take(XrayPanelModel.parse(.memory, (0, H.ndjson(H.memory(partial: true, ["m1"])))))
        XCTAssertTrue(m.cut.contains(.memory), "control: cut rows")
        m.take(XrayPanelModel.parse(.memory, (0, H.ndjson(H.memory(partial: true, [])))))
        XCTAssertEqual(m.memory?.items.map(\.id), ["m1"], "Memory: an empty partial read leaves the rows")
        XCTAssertTrue(m.updating(.memory))

        let q = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        q.takeQuestions((0, H.ndjson([Self.partialQuestions, Self.q1, H.done(1)])))
        XCTAssertTrue(q.cut.contains(.questions), "control: cut rows")
        q.takeQuestions((0, H.ndjson([Self.partialQuestions, H.done(0)])))
        XCTAssertEqual(q.questions?.tasks.map(\.id), ["OQ-3"], "Questions: an empty partial read leaves the rows")
        XCTAssertTrue(q.updating(.questions))
    }

    /// Kept rows (the last panel's, the cached answer) show at once under "Updating…"; a refresh that fails keeps them and
    /// drops "Updating…" (keepShown), never "unavailable" or "Reading…". Tasks, Memory, Questions, Prompts.
    func testCachedRowsThenAFailedRefreshKeepsThem() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        let questions = XrayPanelModel.parse(.questions, (0, H.ndjson([XrayQuestionsTabTests.header, Self.q1, H.done(1)]))).tasks
        let chapters = XrayPanelModel.parse(.chapters, XrayChaptersTests.chapters).chapters
        XCTAssertTrue(questions != nil && chapters != nil, "control: the cached lists parse")
        p.seed(XrayPanels.Kept(tasks: XrayPanelModel.tasksTab((0, XrayPanelTasksTests.tasksOut)), questions: questions,
                               memory: XrayMemory.parse(H.ndjson(XrayPanelTasksTests.memory)), chapters: chapters, anchors: [:]))
        let tabs: [XrayTab] = [.tasks, .memory, .questions, .prompts]
        for tab in tabs {
            XCTAssertTrue(p.has(tab) && p.updating(tab), "\(tab): the cached rows at once, under Updating…")
            XCTAssertFalse(p.ready(tab), "\(tab): not final")
        }
        p.take((1, Data()))
        p.take(XrayPanelModel.parse(.memory, (6, Data())))
        p.takeQuestions((1, Data()))
        p.take(XrayPanelModel.parse(.chapters, (6, Data())))
        for tab in tabs {
            XCTAssertTrue(p.has(tab), "\(tab): the failed refresh keeps the rows")
            XCTAssertFalse(p.updating(tab), "\(tab): and drops Updating…")
            XCTAssertFalse(p.unavailable.contains(tab), "\(tab): never unavailable over rows")
        }
    }

    /// The top strip (supervisor review of #2525, "for all consistently"): a tab still loading and a tab with partial
    /// rows draw the #2520 loader in their count slot and say "<Name>, loading"; the whole answer draws its count; a
    /// kept whole list under "Updating…" keeps its count (R4); Search has no slot. Red with countLoading's loading or
    /// cut branch gone, items() not passing it, or the strip's spoken not saying loading.
    func testTopStripLoaderWhileLoadingOrPartialAndTheCountWhenWhole() {
        func item(_ p: XrayPanelModel, _ t: XrayTab) -> XrayTabStrip.Item? { XrayTabStrip.items(p).first { $0.tab == t } }
        func slot(_ i: XrayTabStrip.Item?) -> XrayPillText.Filling? { i.map { XrayPillText.filling(count: $0.count, loading: $0.loading) } }
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        XCTAssertFalse(p.loaded, "control: not drawn yet")
        XCTAssertEqual(slot(item(p, .tasks)), .loader, "before the open's reads: the loader")
        XCTAssertEqual(item(p, .tasks)?.spoken, "Tasks, loading")
        p.apply([XrayPanelModel.parse(.tasks, (0, H.ndjson(H.tasks(partial: true, ["1"]))))])
        XCTAssertTrue(p.loaded && p.cut.contains(.tasks), "control: drawn, Tasks partial")
        XCTAssertEqual(slot(item(p, .tasks)), .loader, "partial rows: the loader, not a blank slot")
        XCTAssertEqual(item(p, .tasks)?.spoken, "Tasks, loading")
        XCTAssertTrue(item(p, .tasks).map { XrayTabStrip.pill($0, counts: true).loading } == true, "the strip's pill draws it")
        XCTAssertTrue(p.loading(.memory), "control: Memory not answered")
        XCTAssertEqual(slot(item(p, .memory)), .loader, "Reading…: the loader")
        XCTAssertEqual(item(p, .memory)?.spoken, "Memory, loading")
        p.searchable = true   // the Search tab shown (its gate)
        XCTAssertEqual(item(p, .search)?.loading, false, "Search: no count slot")
        p.take((0, H.ndjson(H.tasks(partial: false, ["1", "2"]))))
        XCTAssertEqual(slot(item(p, .tasks)), .count("2"), "the whole answer's count")
        XCTAssertEqual(item(p, .tasks)?.spoken, "Tasks, 2 open")

        let k = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        k.seed(XrayPanels.Kept(tasks: XrayPanelModel.tasksTab((0, XrayPanelTasksTests.tasksOut)), anchors: [:]))
        XCTAssertTrue(k.loaded && k.updating(.tasks), "control: kept rows under Updating…")
        XCTAssertEqual(slot(item(k, .tasks)), .count("3"), "R4: a kept whole list keeps its count")
        XCTAssertEqual(item(k, .tasks)?.spoken, "Tasks, 3 open, updating")
    }

    /// The bottom strip's count (#2520's slot): cut rows draw the loader (before: a blank slot); a final empty Questions
    /// or Schedules answer is "0"; an empty tab waiting for a whole answer is loading; a kept whole list under "Updating…"
    /// keeps its count (#2259 R4). Red with state's cut branch gone (.known: a blank slot) or its known-0 branch gone.
    func testBottomCountIsALoaderWhileCutAndZeroWhenFinalEmpty() async throws {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        func slot() -> XrayPillText.Filling {
            XrayPillText.filling(count: XrayPillText.count(XrayBottomTitles.title(p, .questions), name: "Questions"),
                                 loading: XrayBottomTitles.state(p, .questions) == .loading)
        }
        p.takeQuestions((0, H.ndjson([Self.partialQuestions, Self.q1, H.done(1)])))
        XCTAssertTrue(p.cut.contains(.questions), "control: cut rows")
        XCTAssertEqual(XrayBottomTitles.state(p, .questions), .loading)
        XCTAssertEqual(slot(), .loader, "the loader, never a blank slot")
        XCTAssertEqual(XrayBottomTitles.spoken(p, .questions), "Questions, loading", "the loader drawn: said so")
        p.takeQuestions((0, H.ndjson([XrayQuestionsTabTests.header, Self.q1, Self.q2, H.done(2)])))
        XCTAssertEqual(slot(), .count("2"), "the whole answer's count")
        p.takeQuestions((0, H.ndjson([XrayQuestionsTabTests.header, H.done(0)])))
        XCTAssertEqual(XrayBottomTitles.state(p, .questions), .known(0), "a final empty answer is 0")
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 0")
        XCTAssertEqual(slot(), .count("0"))
        p.takeQuestions((0, H.ndjson([Self.partialQuestions, Self.q1, H.done(1)])))
        XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session."], "control: the last whole answer stays")
        XCTAssertEqual(XrayBottomTitles.state(p, .questions), .loading, "a newer answer is on its way: no final 0")
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions")
        XCTAssertEqual(slot(), .loader)

        let k = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        let kept = XrayPanelModel.parse(.questions, (0, H.ndjson([XrayQuestionsTabTests.header, Self.q1, H.done(1)]))).tasks
        k.seed(XrayPanels.Kept(questions: kept, anchors: [:]))
        XCTAssertTrue(k.updating(.questions), "control: kept rows under Updating…")
        XCTAssertEqual(XrayBottomTitles.state(k, .questions), .known(1), "#2259 R4: a kept whole list keeps its count")

        let refused = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        refused.takeQuestions((2, Data()))
        XCTAssertTrue(refused.heard.contains(.questions) && refused.unavailable.contains(.questions), "control: refused")
        XCTAssertEqual(XrayBottomTitles.state(refused, .questions), .unavailable, "unavailable is no 0")
        XCTAssertEqual(XrayBottomTitles.title(refused, .questions), "Questions")

        let s = S()
        try await s.withFollow { fake, panels in
            let sp = await s.panel(panels)
            XCTAssertEqual(XrayBottomTitles.state(sp, .schedules), .loading, "control: no block yet")
            s.send(fake, [XrayFollowTests.snapshot()] + S.schedules([]))
            XCTAssertEqual(XrayBottomTitles.state(sp, .schedules), .known(0), "a final empty Schedules block is 0")
            XCTAssertEqual(XrayBottomTitles.title(sp, .schedules), "Schedules 0")
            XCTAssertEqual(XrayBottomTitles.spoken(sp, .schedules), "Schedules, 0 pending")
            sp.stop()
        }
    }
}
