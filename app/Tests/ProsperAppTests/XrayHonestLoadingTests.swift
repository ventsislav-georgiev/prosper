import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2183 (operator 2026-11-29, "never lie the user that there is not data or that the data is just 3 items, when it is
/// still streaming more items"; dch #783, README "Complete or not"): a list dch marks partial (a header's "partial":true,
/// no done line, the follow's fast first paint before its "full"
/// reset) is never final: with no rows its tab says "Reading…" (never "No …"), with rows it draws them under
/// "Updating…", and its title has no count either way. Kept rows (#1976) are not final until a fresh final answer. A
/// header with no "partial" key (an older dch) reads final. Fakes only: the follow seam, fake runners, no dch, no window.
@MainActor
final class XrayHonestLoadingTests: XCTestCase {
    typealias T = XrayFollowTasksTests
    typealias S = XrayFollowSchedulesTests
    typealias Answer = XrayChaptersTests.Answer
    static let reading = XrayPanelModel.reading

    static func ndjson(_ l: [String]) -> Data { XrayPanelTasksTests.ndjson(l) }
    static func tasksHeader(partial: Bool?, source: String = "claude") -> String {
        "{\"schema\":1,\"block\":\"tasks\",\"session\":\"api\",\"session_id\":\"s-1\",\"source\":\"\(source)\",\"title\":null"
            + (partial.map { ",\"partial\":\($0)" } ?? "") + "}"
    }
    static func memoryHeader(partial: Bool) -> String {
        "{\"schema\":1,\"block\":\"memory\",\"source\":\"claude\",\"title\":null,\"partial\":\(partial)}"
    }
    static func done(_ n: Int, dropped: Int = 0) -> String { "{\"done\":true,\"count\":\(n),\"dropped\":\(dropped)}" }
    static func tasks(partial: Bool?, _ ids: [String]) -> [String] { [tasksHeader(partial: partial)] + ids.map { T.task($0) } + [done(ids.count)] }
    static func memory(partial: Bool, _ ids: [String]) -> [String] { [memoryHeader(partial: partial)] + ids.map(T.memory) + [done(ids.count)] }
    /// dch's fast first paint of a transcript past 32 MiB: the snapshot cut to its range.
    static let rangeSnapshot = XrayFollowTests.snapshot(XrayChaptersTests.json.replacingOccurrences(
        of: #""chapters_evicted":false"#, with: #""chapters_evicted":false,"complete":false,"why":"range""#))
    static let full = #"{"schema":1,"reset":{"why":"full"}}"#

    /// A fake dch: the Tasks and Memory one-shot reads answer `tasks` and `memory`, the chapters read as XrayChaptersTests.
    static func run(tasks: Answer, memory: Answer) -> XrayPanels.Run {
        { _, a, _ in a.contains("--tasks") ? tasks : a.contains("--memory") ? memory : XrayChaptersTests.chapters }
    }
    static let partialReads = run(tasks: (0, ndjson(tasks(partial: true, []))), memory: (0, ndjson(memory(partial: true, []))))

    func publishes(_ p: XrayPanelModel, _ body: () -> Void) -> Int {
        var n = 0
        let s = p.objectWillChange.sink { _ in n += 1 }
        body()
        s.cancel()
        return n
    }

    /// One-shot reads and follow blocks that say partial with no row: "Reading…" and no count, never "No …"; the final
    /// empty block then says "No …" with its count. Red with partial ignored (XrayPoller take / takeFollow mark final).
    func testPartialAnswersWithNoRowsSayReading() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, Self.partialReads)
            XCTAssertTrue(p.answered, "control: the open's reads answered")
            for (tab, name) in [(XrayTab.tasks, "Tasks"), (.memory, "Memory")] {
                XCTAssertEqual(p.emptyLines(tab), [Self.reading], "a partial one-shot read with no row: \(name)")
                XCTAssertEqual(p.title(tab), name, "no count while partial")
            }
            t.send(fake, [XrayFollowTests.snapshot()] + Self.tasks(partial: true, []) + Self.memory(partial: true, []))
            XCTAssertTrue(p.tasks == nil && p.memory == nil, "control: the blocks came, no rows")
            XCTAssertEqual(p.emptyLines(.tasks), [Self.reading], "a partial block: never No tasks")
            XCTAssertEqual(p.emptyLines(.memory), [Self.reading])
            XCTAssertEqual(p.title(.tasks), "Tasks")
            XCTAssertEqual(p.spoken(.tasks), "Tasks, loading")
            t.send(fake, Self.tasks(partial: false, []) + Self.memory(partial: false, []))
            XCTAssertEqual(p.emptyLines(.tasks), ["No tasks for this session"])
            XCTAssertEqual(p.emptyLines(.memory), ["No memory for this session"])
            XCTAssertEqual(p.title(.tasks), "Tasks 0")
            XCTAssertEqual(p.title(.memory), "Memory 0")
            p.stop()
        }
    }

    /// A partial block over the one-shot read's rows: those rows stay under "Updating…", counted (#2259: they are the
    /// last whole list); the whole block ends it, also when its rows are the same (one redraw for the Updating row).
    /// Red with partial ignored (no Updating…) or shown (the partial rows replace the list).
    func testPartialBlockWithRowsIsUpdatingWithNoCount() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, XrayChaptersTests.Run().run)
            XCTAssertTrue(p.updating(.tasks), "control: #2184 the followed one-shot is whole and waits for the block")
            let read = p.tasks
            t.send(fake, [XrayFollowTests.snapshot()] + Self.tasks(partial: true, ["1", "2"]) + Self.memory(partial: true, ["m1"]))
            XCTAssertEqual(p.tasks, read, "#2259: the partial rows never replace the whole list")
            XCTAssertTrue(p.updating(.tasks))
            XCTAssertTrue(p.updating(.memory))
            XCTAssertEqual(p.title(.tasks), "Tasks \(p.count(.tasks))", "#2259: the shown list's count")
            XCTAssertEqual(p.spoken(.tasks), "Tasks, \(p.count(.tasks)) open, updating")
            t.send(fake, Self.memory(partial: false, ["m1"]))
            t.send(fake, Self.memory(partial: true, ["m1"]))
            // the Updating row goes, the rows are the same: at most these two sends, one redraw (coalesced)
            let sends = publishes(p) { t.send(fake, Self.memory(partial: false, ["m1"])) }
            XCTAssertTrue((1...2).contains(sends), "the same rows, now final: the Updating row goes (\(sends) sends)")
            XCTAssertFalse(p.updating(.memory))
            XCTAssertEqual(p.title(.memory), "Memory 1")
            t.send(fake, Self.tasks(partial: false, ["1", "2", "3"]))
            XCTAssertFalse(p.updating(.tasks))
            XCTAssertEqual(p.title(.tasks), "Tasks 3")
            p.stop()
        }
    }

    /// dch's >32 MiB first paint: a range-cut snapshot and a partial tasks block, then reset "full", the whole snapshot
    /// (still range-cut: past dch's 3.8 range that cut stays) and the whole blocks: Reading/Updating, then final counts.
    /// Red with the snapshot's complete ignored (Prompts would count at once) or the tasks block's partial ignored.
    /// #2259 (supervisor ruling, Prompts R2): with nothing whole on screen the fast paint's chapters show under
    /// "Updating…" (never "Reading…"), are never kept for the next open, the reset's empty state never replaces them, and
    /// the whole snapshot swaps in one step; a later partial snapshot never replaces the whole list. Red with Prompts'
    /// `ended` (fast paint) gone (Reading…), or with its empty-partial guard gone (the reset empties the list).
    func testFastFirstPaintThenFullReset() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, Self.partialReads)
            t.send(fake, [Self.rangeSnapshot] + Self.tasks(partial: true, []) + Self.memory(partial: false, ["m1"]))
            XCTAssertEqual(p.dchChapters?.count, 6, "#2259: the fast paint's chapters show")
            XCTAssertTrue(p.updating(.prompts), "the range-cut first paint is not the whole list: Updating…")
            XCTAssertNil(p.keptRows.chapters, "#2259: and never kept for the next open")
            XCTAssertEqual(p.emptyLines(.tasks), [Self.reading], "the first paint's empty tasks block: never No tasks")
            XCTAssertEqual(p.title(.tasks), "Tasks")
            XCTAssertEqual(p.title(.prompts), "Prompts")
            XCTAssertFalse(p.updating(.memory), "a final block in the same paint is final")
            var swaps = 0
            let sink = p.$dchChapters.dropFirst().sink { _ in swaps += 1 }
            defer { sink.cancel() }
            t.send(fake, [Self.full])
            XCTAssertEqual(p.dchChapters?.count, 6, "#2259: the reset's empty state never replaces the rows")
            XCTAssertTrue(p.updating(.prompts), "between the reset and its snapshot: not final")
            XCTAssertEqual(swaps, 0)
            t.send(fake, [Self.rangeSnapshot] + Self.tasks(partial: false, ["1", "2"]) + Self.memory(partial: false, ["m1"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"])
            XCTAssertEqual(p.title(.tasks), "Tasks 2")
            XCTAssertFalse(p.updating(.tasks))
            XCTAssertFalse(p.updating(.prompts), "the snapshot after the full reset is final, its range cut kept")
            XCTAssertEqual(p.title(.prompts), "Prompts \(p.shown(.prompts).count)")
            XCTAssertNotNil(p.keptRows.chapters, "the whole list is kept")
            let whole = p.dchChapters
            let tail = XrayFollowTests.snapshot(#"{"schema":1,"session":"api","corpus":"claude","complete":false,"why":"range","chapters":[{"anchor":"f3a41c:500","i":6,"title":"Continue","kind":"prompt"}],"refs":[]}"#)
            t.send(fake, [#"{"schema":1,"reset":{"why":"range"}}"#, tail])
            XCTAssertEqual(p.follow?.state?.complete, false, "control: the range-cut tail is partial")
            XCTAssertEqual(p.follow?.state?.chapters?.count, 1, "control: with a row")
            XCTAssertEqual(p.dchChapters, whole, "#2259: a partial snapshot never replaces the whole list")
            XCTAssertTrue(p.updating(.prompts))
            p.stop()
        }
    }

    /// Kept rows (#1976) draw under "Updating…" with no count until a fresh final answer, a partial one included; the
    /// final answer with the same rows sends one redraw. Red with kept rows read as final (seed's pending line gone).
    func testKeptRowsUpdateUntilTheFirstFinalAnswer() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.seed(XrayPanels.Kept(tasks: XrayPanelModel.tasksTab((0, XrayPanelTasksTests.tasksOut)),
                               memory: XrayMemory.parse(Self.ndjson(XrayPanelTasksTests.memory)), anchors: [:]))
        XCTAssertTrue(p.loaded, "control: the kept rows draw at once")
        XCTAssertTrue(p.updating(.tasks))
        XCTAssertTrue(p.updating(.memory))
        XCTAssertEqual(p.title(.tasks), "Tasks 3", "#2259: the kept list's count")
        XCTAssertEqual(p.title(.memory), "Memory \(p.count(.memory))")
        XCTAssertEqual(publishes(p) { p.take((0, XrayPanelTasksTests.tasksOut)) }, 1, "the same rows, now final: the Updating row goes")
        XCTAssertFalse(p.updating(.tasks))
        XCTAssertEqual(p.title(.tasks), "Tasks 3")
        let row = XrayPanelTasksTests.memory[1]
        let kept = p.memory
        p.takeMemory((0, Self.ndjson([Self.memoryHeader(partial: true), row, Self.done(1)])))
        XCTAssertTrue(p.updating(.memory), "a partial read is not the first final answer")
        XCTAssertEqual(p.memory, kept, "#2259: nor does it replace the kept list")
        p.takeMemory((0, Self.ndjson([Self.memoryHeader(partial: false), row, Self.done(1)])))
        XCTAssertFalse(p.updating(.memory))
        XCTAssertEqual(p.title(.memory), "Memory 1")
    }

    /// An older dch's header has no "partial" key: final, as before #2183 ("No tasks", the count). A read cut before its
    /// done line is not. Red with a missing key read as partial.
    func testMissingPartialKeyIsFinalAndNoDoneLineIsNot() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.take((0, Self.ndjson(Self.tasks(partial: nil, []))))
        XCTAssertEqual(p.emptyLines(.tasks), ["No tasks for this session"])
        XCTAssertEqual(p.title(.tasks), "Tasks 0")
        p.take((0, Self.ndjson(Self.tasks(partial: nil, ["1"]))))
        XCTAssertFalse(p.updating(.tasks))
        XCTAssertEqual(p.title(.tasks), "Tasks 1")
        p.take((0, Self.ndjson([Self.tasksHeader(partial: false)])))   // cut: no done line
        XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1"], "#2259: a cut read is not the whole list: the shown one stays")
        XCTAssertTrue(p.updating(.tasks))
        let none = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        none.take((0, Self.ndjson([Self.tasksHeader(partial: false)])))
        XCTAssertEqual(none.emptyLines(.tasks), [Self.reading], "a cut read with no list: Reading…")
    }

    /// QA n1 (dch README :2652-2653, "Complete or not"): a command-sourced list's done dropped counts the lines dch skipped
    /// (not JSON, no title, over 64 KB) and the rows past its cap, the same every run, so partial false with dropped is
    /// final: its count, no Updating, an empty one says No questions. The same block with partial true stays Updating. A
    /// Claude list's dropped is final too. Red with final back to the dropped check for a command source.
    func testCommandSourcedListWithDroppedLinesIsFinal() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        let q = #"{"question":{"id":"OQ-3","title":"Ship the flag on?","status":"pending","label":"OPEN"}}"#
        p.takeQuestions((0, Self.ndjson([XrayQuestionsTabTests.header, q, Self.done(1, dropped: 2)])))
        XCTAssertFalse(p.updating(.questions), "a stray line dch skipped is no cut run")
        XCTAssertEqual(p.title(.questions), "Questions 1")
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 1", "the bottom pane's title too")
        p.takeQuestions((0, Self.ndjson([XrayQuestionsTabTests.header, Self.done(0, dropped: 3)])))
        XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session."], "partial false, no row: the whole list")
        let partialHeader = XrayQuestionsTabTests.header.replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#)
        XCTAssertNotEqual(partialHeader, XrayQuestionsTabTests.header)
        p.takeQuestions((0, Self.ndjson([partialHeader, q, Self.done(1, dropped: 2)])))
        XCTAssertNil(p.questions, "#2259: the same block with partial true is not the whole list: not shown")
        XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session."], "the last whole answer stays")
        p.takeQuestions((0, Self.ndjson([XrayQuestionsTabTests.header, q, Self.done(1, dropped: 2)])))
        XCTAssertFalse(p.updating(.questions))
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 1")
        p.take((0, XrayPanelTasksTests.tasksOut))   // source claude, done dropped 2
        XCTAssertFalse(p.updating(.tasks), "a Claude list's dropped is no cut run")
        XCTAssertEqual(p.title(.tasks), "Tasks 3")
    }

    /// The follow's schedules block: partial with no row says "Reading…", with rows "Updating…" and no count (#2525: shown
    /// at once); the whole block counts. Red with takeFollow's schedules mark final.
    func testPartialSchedulesBlock() async throws {
        let s = S()
        try await s.withFollow { fake, panels in
            let p = await s.panel(panels)
            let head = S.header().replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#)
            s.send(fake, [XrayFollowTests.snapshot(), head, Self.done(0)])
            XCTAssertEqual(p.emptyLines(.schedules), [Self.reading], "never No schedules while partial")
            XCTAssertEqual(p.title(.schedules), "Schedules")
            s.send(fake, [head, S.cron("c1"), Self.done(1)])
            XCTAssertEqual(p.schedules?.schedules.count, 1, "#2525: partial rows show at once")
            XCTAssertTrue(p.updating(.schedules))
            XCTAssertEqual(p.title(.schedules), "Schedules", "no count while partial")
            s.send(fake, S.schedules([S.cron("c1")]))
            XCTAssertFalse(p.updating(.schedules))
            XCTAssertEqual(p.title(.schedules), "Schedules 1")
            p.stop()
        }
    }

    /// Coordinator ruling 2026-11-30 (operator "all of them", "never lie"): the bottom PRs, Agents and Shells say
    /// "Reading…" before the island's first --ls-json listing, then the list or its "No …". Read through AX in a
    /// never-shown window. Red with the listed flag gone (the body draws "… not known here" at once).
    func testBottomSessionListsReadBeforeTheFirstListing() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        let t = XrayTarget(name: "api", dir: XrayBottomPaneTests.dir)
        func has(_ tree: [AXTreeNode], _ want: String) -> Bool { tree.contains { $0.names.contains { $0.contains(want) } } }
        func reads(_ tab: XrayBottomTab, _ want: String) -> Bool {
            let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: t, tab: tab), CGSize(width: 480, height: 240))
            defer { win.contentView = nil; win.close() }
            XCTAssertFalse(win.isVisible, "never shown")
            return has(AXTreeSupport.poll(host) { has($0, want) }, want)
        }
        XCTAssertFalse(store.listed)
        for tab in [XrayBottomTab.prs, .agents, .shells] {
            XCTAssertTrue(reads(tab, "Reading"), "\(tab): Reading… before the first listing")
            // #2246: was a second window polled for "not known here" to its 5 s ceiling (a green run always waited it out).
            // Now a fresh window walked until "not known here" shows or "Reading" held for 8 walks (AXTreeSupport.absence),
            // then read: the line the body would draw at once with the flag gone.
            let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: t, tab: tab), CGSize(width: 480, height: 240))
            defer { win.contentView = nil; win.close() }
            let tree = AXTreeSupport.poll(host, until: AXTreeSupport.absence(shown: { has($0, "Reading") }, wrong: { has($0, "not known here") }))
            XCTAssertFalse(win.isVisible, "never shown")
            XCTAssertFalse(has(tree, "not known here"), "\(tab): never not known here before the first listing")
        }
        var empty = XrayBottomPaneTests.session()
        (empty.subagents, empty.shells, empty.meta) = ([], [], DchSessionMeta(openPRs: []))   // #2200: a known empty prs
        store.sessions = [empty]
        XCTAssertTrue(store.listed)
        for (tab, line) in [(XrayBottomTab.prs, XrayBottomPRs.empty), (.agents, XrayBottomAgents.empty), (.shells, XrayBottomShells.empty)] {
            XCTAssertTrue(reads(tab, line), "\(tab): \(line) after the listing")
        }
    }

    /// QA n1 of #2182: a follow snapshot with no chapters (schema 2) says "Prompts unavailable", as the poller's take does
    /// for the same nil. Red with takeFollow's unconditional mark(.prompts, false) ("No prompts for this session").
    func testMalformedFollowSnapshotSaysPromptsUnavailable() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels, tab: .prompts)
            await t.open(p, XrayChaptersTests.Run().run)
            t.send(fake, [XrayFollowTests.snapshot(XrayChaptersTests.json.replacingOccurrences(of: #"{"schema":1,"session""#,
                                                                                                with: #"{"schema":2,"session""#))])
            XCTAssertTrue(p.dchChapters == nil, "control: the snapshot gave no chapters")
            XCTAssertEqual(p.emptyLines(.prompts), ["Prompts unavailable"])
            p.stop()
        }
    }

    // MARK: #2259 (operator 2026-12-01: the list showed "Updating…", then the whole list went to "Reading…", then came
    // back). R1 "Reading…" only with no whole list; R2 a shown whole list stays under "Updating…" until a newer whole
    // one replaces it in one step, partial rows are never shown; R3 a refresh that fails or ends keeps it and drops
    // "Updating…"; R4 the titles count the shown list.

    /// (a) The bug's run: a shown whole Tasks list, then a partial block with rows (dch's first paint) and a full reset
    /// whose new block is still open (header and a row, no done line): the rows on screen stay, "Updating…", counted;
    /// the done line swaps the new list in one step. Red with land's partial guard gone (the partial rows replace the
    /// list; the reset's open block with no task row, or a partial empty one, empties it to "Reading…").
    func testShownListStaysUntilTheWholeBlock() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, XrayChaptersTests.Run().run)
            t.send(fake, [XrayFollowTests.snapshot()] + Self.tasks(partial: false, ["1", "2"]) + Self.memory(partial: false, ["m1"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "control: the whole block shows")
            var swaps = 0
            let sink = p.$tasks.dropFirst().sink { _ in swaps += 1 }
            defer { sink.cancel() }
            t.send(fake, Self.tasks(partial: true, ["9"]) + Self.memory(partial: true, []))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "a partial block never replaces the shown list")
            XCTAssertEqual(p.memory?.items.map(\.id), ["m1"], "nor an empty partial Memory block")
            XCTAssertTrue(p.updating(.tasks) && p.updating(.memory))
            XCTAssertEqual(p.keptRows.tasks?.tasks.map(\.id), ["1", "2"], "the coordinator's (b): only the whole list is kept")
            XCTAssertEqual(p.title(.tasks), "Tasks 2", "R4: the title counts the list on screen")
            XCTAssertEqual(p.spoken(.tasks), "Tasks, 2 open, updating")
            // one batch, as dch's reader hands them: the reset's open block is built (no row yet, no done line)
            fake.send(1, Self.full, XrayFollowTests.snapshot(), Self.tasksHeader(partial: false))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "the reset's open block (no row yet) leaves the list")
            XCTAssertNotEqual(p.emptyLines(.tasks), [Self.reading])
            t.send(fake, [T.task("3")])
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "its rows before the done line are not shown")
            XCTAssertTrue(p.updating(.tasks))
            XCTAssertEqual(swaps, 0, "nothing swapped yet")
            t.send(fake, [T.task("4"), Self.done(2)] + Self.memory(partial: false, ["m2"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["3", "4"], "the whole block, in one step")
            XCTAssertEqual(swaps, 1)
            XCTAssertFalse(p.updating(.tasks) || p.updating(.memory))
            XCTAssertEqual(p.title(.tasks), "Tasks 2")
            XCTAssertEqual(p.memory?.items.map(\.id), ["m2"])
            p.stop()
        }
    }

    /// (b) The same with the follow ending before the done line: the list stays and "Updating…" goes (R3); a one-shot
    /// refresh that fails (exit 1, a local timeout) over kept rows does the same, never "Tasks unavailable". Red with the
    /// tick's keepShown gone (Updating… for good) or land's failure guard gone (the rows go to "Tasks unavailable").
    func testAnEndedOrFailedRefreshKeepsTheList() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let clock = T.Clock()
            let p = t.panel(panels, clock: clock)
            await t.open(p, XrayChaptersTests.Run().run)
            t.send(fake, [XrayFollowTests.snapshot()] + Self.tasks(partial: false, ["1", "2"]) + Self.memory(partial: false, ["m1"]))
            fake.send(1, Self.full, XrayFollowTests.snapshot(), Self.tasksHeader(partial: false), T.task("3"))
            XCTAssertTrue(p.updating(.tasks), "control: a newer block is on its way")
            fake.end(1, 0)
            await t.tick(p, clock, at: 1)
            XCTAssertNil(p.follow, "control: the ended follow left the panel")
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "the list stays")
            XCTAssertFalse(p.updating(.tasks), "and says no more Updating…")
            XCTAssertEqual(p.title(.tasks), "Tasks 2")
            p.stop()
        }
        for bad in [Int32(1), -1] {
            let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
            p.seed(XrayPanels.Kept(tasks: XrayPanelModel.tasksTab((0, XrayPanelTasksTests.tasksOut)), anchors: [:]))
            XCTAssertTrue(p.updating(.tasks), "control: kept rows wait for a whole answer")
            let kept = p.tasks
            XCTAssertEqual(kept?.tasks.count, 4, "control: four rows, three open")
            p.take((bad, Data()))
            XCTAssertEqual(p.tasks, kept, "exit \(bad): the kept list stays")
            XCTAssertFalse(p.updating(.tasks), "exit \(bad): no Updating… after the refresh ended")
            XCTAssertEqual(p.title(.tasks), "Tasks 3")
            XCTAssertNotEqual(p.emptyLines(.tasks), [Self.reading])
        }
    }

    /// (c) #2525 (operator 2026-12-10, "show cached and updating dynamically"): no list yet, a running follow's partial
    /// block with rows shows them at once under "Updating…" (cut, no count, the bottom slot's loader); an empty partial
    /// block never empties them; the whole block swaps in, in one step, with no empty frame between. The same for the
    /// bottom pane's Schedules. Red with land's `!ended` back (Reading… until the whole block) or its `empty` guard gone
    /// (the empty block empties the rows to Reading…).
    func testPartialRowsShowAtOnceUnderUpdating() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, Self.partialReads)
            XCTAssertNil(p.tasks, "control: the open's partial reads had no rows")
            var seen: [[String]?] = []
            let sink = p.$tasks.dropFirst().sink { seen.append($0?.tasks.map(\.id)) }
            defer { sink.cancel() }
            t.send(fake, [XrayFollowTests.snapshot()] + Self.tasks(partial: true, ["1", "2"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "#2525: the partial rows show at once")
            XCTAssertTrue(p.updating(.tasks) && p.cut.contains(.tasks), "under Updating…, cut")
            XCTAssertEqual(p.title(.tasks), "Tasks", "no count while partial")
            XCTAssertEqual(p.spoken(.tasks), "Tasks, updating")
            XCTAssertNil(p.keptRows.tasks, "never kept for the next open")
            t.send(fake, Self.tasks(partial: true, []))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "an empty partial block never empties the rows")
            XCTAssertNotEqual(p.emptyLines(.tasks), [Self.reading])
            t.send(fake, Self.tasks(partial: false, ["1", "2", "3"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2", "3"])
            XCTAssertFalse(p.updating(.tasks) || p.cut.contains(.tasks), "the whole block is final")
            XCTAssertEqual(p.title(.tasks), "Tasks 3")
            XCTAssertEqual(seen, [["1", "2"], ["1", "2", "3"]], "rows, then the whole rows: no empty step between")
            p.stop()
        }
        let s = S()
        try await s.withFollow { fake, panels in
            let p = await s.panel(panels)
            let head = S.header().replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#)
            s.send(fake, [XrayFollowTests.snapshot(), head, S.cron("c1"), Self.done(1)])
            XCTAssertEqual(p.schedules?.schedules.count, 1, "#2525: a partial Schedules block shows its row at once")
            XCTAssertTrue(p.updating(.schedules))
            XCTAssertEqual(XrayBottomTitles.title(p, .schedules), "Schedules", "no count while partial")
            XCTAssertEqual(XrayBottomTitles.state(p, .schedules), .loading, "#2525: the bottom slot's loader, not a blank")
            s.send(fake, S.schedules([S.cron("c1"), S.cron("c2")]))
            XCTAssertEqual(XrayBottomTitles.state(p, .schedules), .known(2))
            XCTAssertEqual(XrayBottomTitles.title(p, .schedules), "Schedules 2")
            s.send(fake, [head, Self.done(0)])
            XCTAssertEqual(XrayBottomTitles.title(p, .schedules), "Schedules 2", "an empty partial block leaves the list")
            XCTAssertTrue(p.updating(.schedules))
            p.stop()
        }
    }

    /// (d) A switch from session A (a whole list kept on close) to B (none): B says "Reading…", never A's rows; back to
    /// A, A's kept list shows at once under "Updating…", counted. Red with seed taking another target's kept rows.
    func testASwitchToAnotherSessionNeverShowsItsList() async {
        let keep = XrayPanels.keepRows
        defer { XrayPanels.keepRows = keep }
        XrayPanels.keepRows = { true }
        let panels = XrayPanels()
        func open(_ name: String) async -> XrayPanelModel {
            let p = XrayPanelModel(target: XrayFollowTests.target(name), tab: .tasks)
            p.panels = panels
            p.paneState = { (true, true) }
            p.read(dch: "/fake/dch", run: name == "api" ? XrayChaptersTests.Run().run : Self.partialReads)
            return p
        }
        let a = await open("api")
        await a.reading?.value
        XCTAssertEqual(a.title(.tasks), "Tasks \(a.count(.tasks))", "control: A's whole list")
        let shown = a.tasks
        a.stop()
        let b = await open("web")
        XCTAssertNil(b.tasks, "B never draws A's rows")
        XCTAssertEqual(b.emptyLines(.tasks), [Self.reading])
        await b.reading?.value
        XCTAssertEqual(b.emptyLines(.tasks), [Self.reading], "B's partial answer: still Reading…")
        b.stop()
        let back = await open("api")
        XCTAssertEqual(back.tasks, shown, "A's kept list on the first frame")
        XCTAssertTrue(back.updating(.tasks))
        XCTAssertEqual(back.title(.tasks), "Tasks \(back.count(.tasks))", "R4: counted while Updating…")
        await back.reading?.value
        back.stop()
    }

    /// (e) The bottom pane's Questions: a shown whole list stays through a partial answer (counted, Updating…) and a
    /// failed read (no Updating…), then a whole answer swaps it; a whole "No questions" stays through a partial one
    /// (never back to Reading…). Red with mark's partial branch clearing heard, or land's guards gone.
    func testQuestionsKeepTheShownListAndCountIt() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        let q = #"{"question":{"id":"OQ-3","title":"Ship the flag on?","status":"pending","label":"OPEN"}}"#
        let q2 = #"{"question":{"id":"OQ-5","title":"Drop the flag?","status":"pending","label":"OPEN"}}"#
        let partialHeader = XrayQuestionsTabTests.header.replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#)
        p.takeQuestions((0, Self.ndjson([XrayQuestionsTabTests.header, q, Self.done(1)])))
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 1", "control")
        p.takeQuestions((0, Self.ndjson([partialHeader, Self.done(0)])))
        XCTAssertEqual(p.questions?.tasks.map(\.id), ["OQ-3"], "an empty partial answer leaves the list")
        XCTAssertTrue(p.updating(.questions))
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 1")
        p.takeQuestions((1, Data()))
        XCTAssertEqual(p.questions?.tasks.map(\.id), ["OQ-3"])
        XCTAssertFalse(p.updating(.questions), "a failed refresh drops Updating…")
        p.takeQuestions((0, Self.ndjson([XrayQuestionsTabTests.header, q, q2, Self.done(2)])))
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 2")
        p.takeQuestions((0, Self.ndjson([XrayQuestionsTabTests.header, Self.done(0)])))
        XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session."])
        p.takeQuestions((0, Self.ndjson([partialHeader, q, Self.done(1)])))
        XCTAssertNil(p.questions, "partial rows never show alone")
        XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session."], "the last whole answer stays: never Reading…")
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions")
    }

    /// Coordinator 2026-12-01 (the phone's end state): partial rows show with no whole answer on screen, cut
    /// ("Updating…", no count), and are never kept for the next open; a whole list shown stays through an ended partial
    /// read and is what the next open draws. #2525: a running follow's partial block shows at once too (before, only once
    /// the follow ended), and stays cut through the follow's end. Red with keptRows' cut filter gone or land's partial
    /// guard gone (the partial read replaces the whole list).
    func testCutRowsShowAtOnceAndAreNeverKept() async throws {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.take((0, Self.ndjson(Self.tasks(partial: true, ["1"]))))
        XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1"], "the read ended with no whole list: its rows, cut")
        XCTAssertTrue(p.updating(.tasks))
        XCTAssertEqual(p.title(.tasks), "Tasks", "no count for cut rows")
        XCTAssertNil(p.keptRows.tasks, "cut rows are never kept")
        p.take((0, Self.ndjson(Self.tasks(partial: false, ["1", "2"]))))
        XCTAssertEqual(p.title(.tasks), "Tasks 2")
        p.take((0, Self.ndjson(Self.tasks(partial: true, ["9"]))))
        XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "a whole list on screen: the ended partial read leaves it")
        XCTAssertEqual(p.keptRows.tasks?.tasks.map(\.id), ["1", "2"], "the whole list is what the next open draws")
        let t = T()
        try await t.withFollow { fake, panels in
            let clock = T.Clock()
            let f = t.panel(panels, clock: clock)
            await t.open(f, Self.partialReads)
            t.send(fake, [XrayFollowTests.snapshot()] + Self.tasks(partial: true, ["5", "6"]))
            XCTAssertEqual(f.tasks?.tasks.map(\.id), ["5", "6"], "#2525: the follow runs, its partial rows show at once, cut")
            XCTAssertTrue(f.cut.contains(.tasks))
            fake.end(1, 0)
            await t.tick(f, clock, at: 1)
            XCTAssertEqual(f.tasks?.tasks.map(\.id), ["5", "6"], "the follow ended: its partial rows stay, cut")
            XCTAssertTrue(f.updating(.tasks), "cut rows stay under Updating… (keepShown leaves them)")
            XCTAssertNotEqual(f.emptyLines(.tasks), [Self.reading])
            XCTAssertEqual(f.title(.tasks), "Tasks")
            XCTAssertNil(f.keptRows.tasks)
            f.stop()
        }
    }

    /// PRs, Agents and Shells (--ls-json, no partial flag: every listing is whole): once listed, a later listing never
    /// takes the list back to "Reading…" (the listed flag never goes back). Red with listed reset on an empty listing.
    func testBottomSessionListsNeverGoBackToReading() {
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        store.sessions = [XrayBottomPaneTests.session()]
        XCTAssertTrue(store.listed)
        store.sessions = []
        XCTAssertTrue(store.listed, "an empty listing is a whole one: never Reading… again")
    }

    /// #2184 kept on the Mac (supervisor 2026-12-01, the phone's rule): on a tab the running follow carries, a whole
    /// one-shot answer swaps its rows in but stays "Updating…" until the follow's own block lands; the follow failing
    /// settles it; with no follow the one-shot settles at once. Literal list: Tasks and Memory (Schedules has no one-shot
    /// read: XrayPanelModel.sourced). Red with land's `held` gone (settled at the one-shot) or followFailed's keepShown gone.
    func testFollowedTabsStayUpdatingUntilTheFollowsBlock() async throws {
        let tabs: [XrayTab] = [.tasks, .memory]
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, XrayChaptersTests.Run().run)
            XCTAssertTrue(p.follow?.carriesTasks == true, "control: a live follow carries Tasks and Memory")
            for tab in tabs {
                XCTAssertTrue(p.has(tab), "\(tab): the whole one-shot's rows are in")
                XCTAssertTrue(p.updating(tab), "\(tab): Updating… until the follow's block")
            }
            XCTAssertEqual(p.title(.tasks), "Tasks \(p.count(.tasks))", "counted while Updating…")
            t.send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1", "2"], memories: ["m1"]))
            for tab in tabs { XCTAssertFalse(p.updating(tab), "\(tab): the block settles it") }
            p.stop()
        }
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, XrayChaptersTests.Run().run)
            XCTAssertTrue(tabs.allSatisfy(p.updating), "control: held for the follow")
            p.followFailed()
            for tab in tabs { XCTAssertFalse(p.updating(tab), "\(tab): the follow failed: settled") }
            await p.reading?.value
            p.stop()
        }
        let c = XrayChaptersTests(), p = c.panel(XrayChaptersTests.local, XrayChaptersTests.Clock())
        await c.open(p, XrayChaptersTests.Run())
        XCTAssertNil(p.follow, "control: no follow")
        for tab in tabs { XCTAssertTrue(p.has(tab) && !p.updating(tab), "\(tab): not followed: settled at the one-shot") }
        p.stop()
    }

    /// Search (R2, R3; coordinator 2026-12-01, as the phone): a same-query rerun keeps the shown hits under "Updating…"
    /// until it answers; a failed or over-cap rerun keeps them and says it failed; a new query clears them ("Reading…")
    /// until its answer. Red with runSearch's mark gone (no Updating…), takeSearch putting nil over the hits, or the
    /// new-query clear gone (the old query's hits shown as its answer).
    func testSearchKeepsTheShownHits() async {
        let s = XraySearchTabTests(), run = XraySearchTabTests.Run()
        let p = await s.opened(XraySearchTabTests.local, XraySearchTabTests.Clock(), run)
        await s.search(p, "login")
        let hits = p.search
        XCTAssertEqual(hits?.hits.count, 3, "control: hits shown")
        p.runSearch()   // the same query again
        XCTAssertEqual(p.search, hits, "a rerun keeps the hits")
        XCTAssertTrue(p.updating(.search), "under Updating…")
        XCTAssertFalse(p.searchReading)
        await p.reading?.value
        XCTAssertFalse(p.updating(.search))
        for bad in [Int32(2), XrayPanels.overCap] {
            run.answer("login", (bad, Data()))
            await s.search(p, "login")
            XCTAssertEqual(p.search, hits, "exit \(bad): a failed rerun keeps the hits")
            XCTAssertNotNil(p.searchNote, "exit \(bad): it says the search failed")
            XCTAssertFalse(p.updating(.search))
        }
        run.answer("other", XraySearchTabTests.hits(5))
        p.query = "other"
        p.runSearch()
        XCTAssertNil(p.search, "a new query: the old query's hits go")
        XCTAssertTrue(p.searchReading, "Reading… until it answers")
        XCTAssertFalse(p.updating(.search))
        await p.reading?.value
        XCTAssertEqual(p.search?.hits.count, 5, "its answer")
        XCTAssertFalse(p.searchReading)
        run.answer("gone", (2, Data()))
        await s.search(p, "gone")
        XCTAssertNil(p.search, "a failed new query: no other query's hits")
        XCTAssertEqual(p.searchNote, "The search failed")
        XCTAssertFalse(p.searchReading)
        p.stop()
    }

    /// PRs (R3): a listing with no `prs` object (unknown: the kit's bridge off, an older writer) keeps the PR list the
    /// last listing showed; a listing that has one (an empty one included) replaces it. Red with the kept meta gone.
    func testPRsListingWithoutThePrsKeyKeepsTheList() {
        let dir = SessionKnownCountsTests.dir, key = SessionKnownCountsTests.key
        func line(_ meta: String?) -> Data {
            Data(("[{\"name\":\"api\",\"alias\":\"\",\"activity_epoch\":1,\"state\":\"idle\",\"agents\":0"
                  + (meta.map { ",\"meta\":\($0)" } ?? "") + "}]").utf8)
        }
        let pr = #"{"prs":{"open":[{"url":"https://example.com/o/r/pull/7","repo":"o/r","num":7,"title":"Fix"}],"merged":1}}"#
        let known = AgentKnownCounts()
        let first = AgentIsland.followed(line(pr), dir: dir, keeping: [], known: known) ?? []
        let shown = first.first { $0.key == key }?.meta
        XCTAssertEqual(shown?.hasPRs, true, "control: a PR list")
        XCTAssertEqual(shown?.openPRs.count, 1)
        for missing in [nil, "{}"] {
            let next = AgentIsland.followed(line(missing), dir: dir, keeping: first, known: known) ?? []
            XCTAssertEqual(next.first { $0.key == key }?.meta, shown, "meta \(missing ?? "absent"): the list stays")
        }
        let none = AgentIsland.followed(line(#"{"prs":{"open":[]}}"#), dir: dir, keeping: first, known: known) ?? []
        XCTAssertEqual(none.first { $0.key == key }?.meta?.openPRs.count, 0, "a listing with prs replaces it")
    }

    /// Refs (R1, R2): the follow's reset (refs [] until its snapshot, not complete) keeps the shown refs under
    /// "Updating…"; the next snapshot swaps them in one step. Red with land's partial guard gone (the reset empties Refs).
    func testRefsStayThroughAResetUntilTheSnapshot() async throws {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let t = T()
        func snap(_ ref: String) -> String {
            XrayFollowTests.snapshot(#"{"schema":1,"chapters":[{"anchor":"s:10","offset":10,"i":1,"title":"one","kind":"prompt"}],"refs":[{"key":"issue:"# + ref + #"","shape":"issue","text":""# + ref + #"","count":2}],"dropped_keys":0}"#)
        }
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, XrayChaptersTests.Run().run)
            t.send(fake, [snap("#12")])
            XCTAssertEqual(p.refs?.entries.map(\.text), ["#12"], "control: the snapshot's refs")
            XCTAssertFalse(p.updating(.refs))
            t.send(fake, [XrayFollowTests.reset])
            XCTAssertEqual(p.refs?.entries.map(\.text), ["#12"], "the reset's empty state never replaces them")
            XCTAssertTrue(p.updating(.refs))
            XCTAssertNotEqual(p.emptyLines(.refs), [Self.reading])
            t.send(fake, [snap("#13")])
            XCTAssertEqual(p.refs?.entries.map(\.text), ["#13"], "the snapshot swaps in")
            XCTAssertFalse(p.updating(.refs))
            p.stop()
        }
    }

    /// QA n1 (#2259): a kept list whose source this panel reads no more (Prompts refused, Tasks failed or over the cap, Schedules
    /// once the follow ended) says how old it is, as Questions' #2215 line: "Updated <age> ago" from when that list
    /// landed, "Updated earlier" with no time known; none while the source still polls (Tasks' exit 2) and none with no
    /// rows (unavailable). Red with staleLine returning [] (the kept list reads as current).
    func testAStoppedSourceSaysHowOldTheKeptListIs() async throws {
        let remote = XrayTarget(name: "example-host:api", dir: nil)
        let c = XrayChaptersTests(), clock = XrayChaptersTests.Clock(), run = XrayChaptersTests.Run(), q = c.panel(remote, clock)
        await c.open(q, run)
        XCTAssertTrue(q.has(.prompts), "control: Prompts shown")
        XCTAssertEqual(q.staleLine(.prompts), [], "still polled: no line")
        run.chapters = (6, Data())
        await c.tick(q, clock, at: 5 * 60)
        XCTAssertNotNil(q.dchChapters, "control: exit 6 keeps the list (R3)")
        XCTAssertEqual(q.staleLine(.prompts), ["Updated 5m ago"], "the age of the list that landed at the open")
        clock.t = XrayChaptersTests.base + 2 * 3600
        XCTAssertEqual(q.staleLine(.prompts), ["Updated 2h ago"], "it moves with the clock")
        q.select(.prompts)
        clock.t += 60
        XCTAssertGreaterThan(publishes(q) { q.tick() }, 0, "the ticker redraws it each minute")
        q.stop()
        let gone = c.panel(remote, XrayChaptersTests.Clock()), r2 = XrayChaptersTests.Run()
        r2.chapters = (6, Data())
        await c.open(gone, r2)
        XCTAssertEqual(gone.emptyLines(.prompts), ["Prompts unavailable"], "refused with no rows: unavailable")
        XCTAssertEqual(gone.staleLine(.prompts), [])
        gone.stop()

        var at = XrayChaptersTests.base
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { at }
        p.take((0, XrayPanelTasksTests.tasksOut))
        at += 3 * 60
        p.take((2, Data()))
        XCTAssertNotNil(p.tasks, "control: a transient failure keeps the list")
        XCTAssertEqual(p.staleLine(.tasks), ["Updated 3m ago"], "exit 2: no Tasks read until the dch mtime moves (3.9): stopped")
        p.take((XrayPanels.overCap, Data()))
        XCTAssertNotNil(p.tasks, "control: over the cap keeps the list")
        XCTAssertEqual(p.staleLine(.tasks), ["Updated 3m ago"], "#1407: no Tasks read again")
        XCTAssertEqual(p.footer.first, "Updated 3m ago", "drawn in the Tasks footer")
        let k = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        k.seed(XrayPanels.Kept(tasks: XrayPanelModel.tasksTab((0, XrayPanelTasksTests.tasksOut)), anchors: [:]))
        k.take((XrayPanels.overCap, Data()))
        XCTAssertEqual(k.staleLine(.tasks), ["Updated earlier"], "kept from the last panel: no land time")

        let s = S()
        try await s.withFollow { fake, panels in
            let sc = XrayFollowTests.Clock(), p = await s.panel(panels, clock: sc)
            s.send(fake, [XrayFollowTests.snapshot()] + S.schedules([S.cron("c1")]))
            XCTAssertNotNil(p.schedules, "control: a schedule shown")
            XCTAssertEqual(p.staleLine(.schedules), [], "the follow still reads it")
            fake.end(1, 0)
            sc.t = XrayChaptersTests.base + 10 * 60
            p.tick()
            await p.reading?.value
            XCTAssertNotNil(p.schedules, "control: the ended follow's schedules stay")
            XCTAssertEqual(p.staleLine(.schedules), ["Updated 10m ago"], "the follow was its only reader")
            p.stop()
        }
    }

    /// QA n1/n2 (#2259): Memory over a host that refuses it (exit 1, 6, over the cap) keeps its rows with "Updated <age>
    /// ago" and is not read again; with no rows the unavailable line stays and no stale line; a transient failure (exit 2)
    /// keeps polling. Red with .memory off stopped(), or the Memory poll's refused gate gone.
    func testMemoryRefusedKeepsRowsStopsPollingAndSaysHowOld() async {
        final class Mem: @unchecked Sendable { var answer = XrayChaptersTests.mem; var reads = 0 }
        for (code, stops) in [(Int32(6), true), (1, true), (XrayPanels.overCap, true), (2, false)] {
            let c = XrayChaptersTests(), clock = XrayChaptersTests.Clock(), m = Mem()
            let p = c.panel(XrayChaptersTests.local, clock)
            let run: XrayPanels.Run = { _, a, _ in
                guard a.contains("--memory") else { return a.contains("--tasks") ? XrayChaptersTests.ok : XrayChaptersTests.chapters }
                m.reads += 1
                return m.answer
            }
            p.read(dch: "/fake/dch", run: run)
            await p.reading?.value
            p.select(.memory)
            await p.reading?.value
            XCTAssertNotNil(p.memory, "control: Memory rows shown")
            XCTAssertEqual(p.staleLine(.memory), [], "control: still polled")
            m.answer = (code, Data())
            await c.tick(p, clock, at: 5 * 60)
            XCTAssertNotNil(p.memory, "exit \(code): the rows stay (R3)")
            XCTAssertEqual(p.staleLine(.memory), stops ? ["Updated 5m ago"] : [], "exit \(code)")
            let n = m.reads
            await c.tick(p, clock, at: 10 * 60)
            XCTAssertEqual(m.reads, stops ? n : n + 1, "exit \(code): \(stops ? "no further Memory read" : "polls on")")
            p.stop()
        }
        let c = XrayChaptersTests(), clock = XrayChaptersTests.Clock()
        let p = c.panel(XrayChaptersTests.local, clock)
        p.read(dch: "/fake/dch", run: { _, a, _ in a.contains("--memory") ? (6, Data()) : a.contains("--tasks") ? XrayChaptersTests.ok : XrayChaptersTests.chapters })
        await p.reading?.value
        XCTAssertNil(p.memory)
        XCTAssertEqual(p.staleLine(.memory), [], "no rows: no stale line")
        p.stop()
    }

    /// #2280 (QA v1060): cut rows (a partial list that never landed whole) never say "Updated earlier" once their source
    /// stops: the rows draw under "Updating…", so the footer line would contradict it. Tasks refused (over the cap) after
    /// a cut one-shot read, Tasks failed with dch's mtime unmoved before a follow's cut block lands, Prompts and Memory
    /// refused after cut rows; a whole list that then stops still says its age. Red with staleLine's guard not excluding cut.
    func testCutRowsNeverSayUpdatedEarlierOnceStopped() async throws {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.take((0, Self.ndjson(Self.tasks(partial: true, ["1"]))))
        XCTAssertTrue(p.cut.contains(.tasks), "control: cut rows")
        p.tasksRefused = true
        XCTAssertTrue(p.tasksStopped, "control: stopped")
        XCTAssertEqual(p.staleLine(.tasks), [], "(a) cut Tasks rows, then over the cap")

        let m = XrayPanelModel(target: XrayChaptersTests.local, tab: .memory)
        m.take(XrayPanelModel.parse(.memory, (0, Self.ndjson(Self.memory(partial: true, ["m1"])))))
        XCTAssertTrue(m.cut.contains(.memory), "control: cut Memory rows")
        m.take(XrayPanelModel.parse(.memory, (6, Data())))
        XCTAssertTrue(m.stopped(.memory), "control: Memory refused")
        XCTAssertNotNil(m.memory)
        XCTAssertEqual(m.staleLine(.memory), [], "(c) cut Memory rows, then refused")

        let t = T()
        try await t.withFollow { fake, panels in
            let clock = T.Clock()
            let f = t.panel(panels, clock: clock)
            await t.open(f, Self.partialReads)
            t.send(fake, [Self.rangeSnapshot] + Self.tasks(partial: true, ["5", "6"]))
            XCTAssertTrue(f.cut.contains(.prompts), "control: cut Prompts rows")
            f.take(XrayPanelModel.parse(.chapters, (6, Data())))
            XCTAssertTrue(f.stopped(.prompts), "control: Prompts refused")
            XCTAssertEqual(f.staleLine(.prompts), [], "(c) cut Prompts rows, then refused")
            fake.end(1, 0)
            await t.tick(f, clock, at: 1)
            XCTAssertEqual(f.tasks?.tasks.map(\.id), ["5", "6"], "control: the follow's cut block shows")
            XCTAssertTrue(f.cut.contains(.tasks))
            f.failed = true   // a failed read, dch's mtime unmoved (the tick's own read answered it away)
            f.failedMtime = XrayChaptersTests.base
            XCTAssertTrue(f.tasksStopped, "control: failed with the mtime unmoved")
            XCTAssertEqual(f.staleLine(.tasks), [], "(b) a failed set before the follow's cut block landed")
            f.stop()
        }

        let w = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        w.take((0, XrayPanelTasksTests.tasksOut))
        w.take((XrayPanels.overCap, Data()))
        XCTAssertFalse(w.cut.contains(.tasks))
        XCTAssertEqual(w.staleLine(.tasks).count, 1, "(d) a whole list that stops still says its age")
        XCTAssertTrue(w.staleLine(.tasks).first?.hasPrefix("Updated") == true, "\(w.staleLine(.tasks))")
        let k = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        k.seed(XrayPanels.Kept(tasks: XrayPanelModel.tasksTab((0, XrayPanelTasksTests.tasksOut)), anchors: [:]))
        k.take((XrayPanels.overCap, Data()))
        XCTAssertEqual(k.staleLine(.tasks), ["Updated earlier"], "(d) kept rows: no land time")
    }

    /// QA n2 and INFO 1 (#2259): a follow that ends leaves a new-query search in flight ("Reading…" until it answers,
    /// takeSearch / cancel settle it), and its replay never puts its older block over a newer whole one-shot answer
    /// held for the block (the one-shot's rows stay, "Updating…" goes). Red with the tick's .search skip gone (no
    /// Reading…, no hits) or takeFollow's awaitFollow skip gone (the follow's ["1", "2"] come back).
    func testAnEndedFollowKeepsASearchInFlightAndANewerOneShot() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let clock = T.Clock()
            let p = t.panel(panels, clock: clock)
            await t.open(p, XrayChaptersTests.Run().run)
            t.send(fake, [XrayFollowTests.snapshot()] + Self.tasks(partial: false, ["1", "2"]) + Self.memory(partial: false, ["m1"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"], "control: the follow's block")
            p.take((0, Self.ndjson(Self.tasks(partial: false, ["9"]))))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["9"], "control: a newer whole one-shot swaps in")
            XCTAssertTrue(p.updating(.tasks) && p.awaitFollow.contains(.tasks), "control: held for the follow's block")
            p.searchable = true
            p.mark(.search, false, final: false)   // runSearch's new query: no hits, its read in flight
            XCTAssertTrue(p.searchReading, "control: Reading…")
            fake.end(1, 0)
            await t.tick(p, clock, at: 1)
            XCTAssertNil(p.follow, "control: the ended follow left the panel")
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["9"], "INFO 1: the newer one-shot stays")
            XCTAssertFalse(p.updating(.tasks), "and settles")
            XCTAssertTrue(p.searchReading, "n2: the search in flight still says Reading…")
            p.stop()
        }
    }
}
