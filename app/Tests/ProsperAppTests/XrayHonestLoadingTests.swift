import XCTest
@testable import ProsperApp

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

    /// A partial block with rows draws them under "Updating…" with no count; the whole block ends it, also when its rows
    /// are the same (one redraw for the Updating row). Red with the count shown while partial (title) or partial ignored.
    func testPartialBlockWithRowsIsUpdatingWithNoCount() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, XrayChaptersTests.Run().run)
            XCTAssertFalse(p.updating(.tasks), "control: the one-shot read was final")
            t.send(fake, [XrayFollowTests.snapshot()] + Self.tasks(partial: true, ["1", "2"]) + Self.memory(partial: true, ["m1"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"])
            XCTAssertTrue(p.updating(.tasks))
            XCTAssertTrue(p.updating(.memory))
            XCTAssertEqual(p.title(.tasks), "Tasks", "never a count that is not final")
            XCTAssertEqual(p.title(.memory), "Memory")
            XCTAssertEqual(p.spoken(.tasks), "Tasks, updating")
            // the block's value changes (partial) and the Updating row goes: at most these two sends, one redraw (coalesced)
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
    func testFastFirstPaintThenFullReset() async throws {
        let t = T()
        try await t.withFollow { fake, panels in
            let p = t.panel(panels)
            await t.open(p, Self.partialReads)
            t.send(fake, [Self.rangeSnapshot] + Self.tasks(partial: true, []) + Self.memory(partial: false, ["m1"]))
            XCTAssertEqual(p.dchChapters?.count, 6, "control: the fast paint's chapters")
            XCTAssertEqual(p.emptyLines(.tasks), [Self.reading], "the first paint's empty tasks block: never No tasks")
            XCTAssertEqual(p.title(.tasks), "Tasks")
            XCTAssertTrue(p.updating(.prompts), "the range-cut first paint is not the whole list")
            XCTAssertEqual(p.title(.prompts), "Prompts")
            XCTAssertFalse(p.updating(.memory), "a final block in the same paint is final")
            t.send(fake, [Self.full])
            XCTAssertTrue(p.updating(.prompts), "between the reset and its snapshot: not final")
            t.send(fake, [Self.rangeSnapshot] + Self.tasks(partial: false, ["1", "2"]) + Self.memory(partial: false, ["m1"]))
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1", "2"])
            XCTAssertEqual(p.title(.tasks), "Tasks 2")
            XCTAssertFalse(p.updating(.tasks))
            XCTAssertFalse(p.updating(.prompts), "the snapshot after the full reset is final, its range cut kept")
            XCTAssertEqual(p.title(.prompts), "Prompts \(p.shown(.prompts).count)")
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
        XCTAssertEqual(p.title(.tasks), "Tasks")
        XCTAssertEqual(p.title(.memory), "Memory")
        XCTAssertEqual(publishes(p) { p.take((0, XrayPanelTasksTests.tasksOut)) }, 1, "the same rows, now final: the Updating row goes")
        XCTAssertFalse(p.updating(.tasks))
        XCTAssertEqual(p.title(.tasks), "Tasks 3")
        let row = XrayPanelTasksTests.memory[1]
        p.takeMemory((0, Self.ndjson([Self.memoryHeader(partial: true), row, Self.done(1)])))
        XCTAssertTrue(p.updating(.memory), "a partial read is not the first final answer")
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
        XCTAssertEqual(p.emptyLines(.tasks), [Self.reading], "a cut read is not the whole list")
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
        XCTAssertTrue(p.updating(.questions), "the same block with partial true is not the whole list")
        XCTAssertEqual(p.title(.questions), "Questions")
        p.takeQuestions((0, Self.ndjson([XrayQuestionsTabTests.header, q, Self.done(1, dropped: 2)])))
        XCTAssertFalse(p.updating(.questions))
        XCTAssertEqual(XrayBottomTitles.title(p, .questions), "Questions 1")
        p.take((0, XrayPanelTasksTests.tasksOut))   // source claude, done dropped 2
        XCTAssertFalse(p.updating(.tasks), "a Claude list's dropped is no cut run")
        XCTAssertEqual(p.title(.tasks), "Tasks 3")
    }

    /// The follow's schedules block: partial with no row says "Reading…", with rows "Updating…" and no count; the whole
    /// block counts. Red with takeFollow's schedules mark final.
    func testPartialSchedulesBlock() async throws {
        let s = S()
        try await s.withFollow { fake, panels in
            let p = await s.panel(panels)
            let head = S.header().replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#)
            s.send(fake, [XrayFollowTests.snapshot(), head, Self.done(0)])
            XCTAssertEqual(p.emptyLines(.schedules), [Self.reading], "never No schedules while partial")
            XCTAssertEqual(p.title(.schedules), "Schedules")
            s.send(fake, [head, S.cron("c1"), Self.done(1)])
            XCTAssertTrue(p.updating(.schedules))
            XCTAssertEqual(p.title(.schedules), "Schedules")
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
}
