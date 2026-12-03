import XCTest
@testable import ProsperApp

/// #2373 (operator 2026-12-03, the 10 ms rule as the person sees it): each shown X-ray tab is timed from its show to
/// its source's complete answer ("xray.ready.<tab>", wall time, perf diagnostics), once per show, never at partial
/// rows; and the Prosper-side first-read delays are gone (a cancelled open reads again at once, a follow's sparse
/// lines are taken at once). Fakes only: the follow seam, fake runners, an injected clock, a perf store in tempDir.
@MainActor
final class XrayReadyTests: XCTestCase {
    typealias T = XrayFollowTasksTests
    typealias H = XrayHonestLoadingTests
    typealias S = XrayFollowSchedulesTests
    static let base = XrayChaptersTests.base

    /// The perf sink on a store in tempDir for the body; the "xray.ready.*" op lines it got (ms, in order).
    func withSink(_ body: () async throws -> Void) async rethrows -> [String: [Double]] {
        let store = PerfStore(dir: tempDir())
        let was = PerfRecorder.sink
        PerfRecorder.sink = store
        defer { PerfRecorder.sink = was }
        try await body()
        store.flush()
        let now = Date().timeIntervalSince1970
        return store.read(since: now - 86_400, until: now + 86_400).ops.filter { $0.key.hasPrefix("xray.ready.") }
    }

    func shownAbove(_ p: XrayPanelModel, below: XrayTab? = nil) {
        p.above = { true }
        p.below = { below }
        p.unfoldTop = {}
    }

    /// Tasks: a partial one-shot read and a partial follow block record nothing (the tab is not ready); the whole block
    /// records the wall time since its show (the switch back at 1 s), once (a second whole block records nothing); switched away from and back,
    /// the now-complete tab records ~0; Memory, hidden before its block was whole, records nothing. Red with ready(_:)
    /// ignoring pending (the partial block records) or with no record (no op line).
    func testTasksRecordsOncePerShowAtTheWholeBlockNeverAtPartialRows() async throws {
        let t = T()
        let ops = await withSink {
            await t.withFollow { fake, panels in
                let clock = XrayFollowTests.Clock()
                let p = t.panel(panels, clock: clock)
                shownAbove(p)
                await t.open(p, H.partialReads)
                clock.t = Self.base + 1
                t.send(fake, [XrayFollowTests.snapshot()] + H.tasks(partial: true, ["1", "2"]) + H.memory(partial: true, []))
                XCTAssertTrue(p.loaded, "control: the snapshot drew the drawer")
                XCTAssertFalse(p.ready(.tasks), "a partial block is not complete")
                p.select(.memory)   // Memory shown while partial, then hidden before its whole block: no op
                XCTAssertFalse(p.ready(.memory))
                p.select(.tasks)
                clock.t = Self.base + 3
                t.send(fake, H.tasks(partial: false, ["1", "2", "3"]))
                XCTAssertTrue(p.ready(.tasks), "control: the whole block")
                t.send(fake, H.tasks(partial: false, ["1", "2", "3", "4"]))   // the same show: no second op
                p.select(.memory)
                t.send(fake, H.memory(partial: false, ["m1"]))   // Memory's show now ends whole: its op
                p.select(.tasks)   // complete on show: ~0
                p.stop()
            }
        }
        XCTAssertEqual(ops["xray.ready.tasks"], [2000, 0], "once at the whole block (2 s after its show), then ~0 on the next show")
        XCTAssertEqual(ops["xray.ready.memory"], [0], "the hidden partial show records nothing; the next records at its whole block")
        XCTAssertEqual(XrayPanelModel.readyOp(.schedules), "xray.ready.schedules")
    }

    /// Schedules in the bottom pane: Reading… from the open until the follow's schedules block, then one op with that
    /// wait. Tasks above: its whole one-shot answer, drawn under "Updating…" until the follow's own block (#2184), is
    /// not ready before that block. Red with the bottom pane's tab left out of the shown tabs (no op), or with ready(_:)
    /// ignoring pending (Tasks records 0 at the open).
    func testBottomPaneSchedulesRecordsAtItsBlock() async throws {
        let ops = await withSink {
            await S().withFollow { fake, panels in
                let clock = XrayFollowTests.Clock()
                let p = T().panel(panels, clock: clock)
                shownAbove(p, below: .schedules)
                await T().open(p, XrayChaptersTests.Run().run)
                XCTAssertTrue(p.has(.tasks) && p.updating(.tasks), "control: the one-shot rows wait for the follow's block")
                XCTAssertFalse(p.ready(.tasks))
                clock.t = Self.base + 1.5
                T().send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"]))
                XCTAssertTrue(p.loading(.schedules), "control: no schedules block yet")
                clock.t = Self.base + 2
                T().send(fake, S.schedules([S.cron("c1")]))
                XCTAssertTrue(p.ready(.schedules))
                p.stop()
            }
        }
        XCTAssertEqual(ops["xray.ready.schedules"], [2000])
        XCTAssertEqual(ops["xray.ready.tasks"], [1500], "at the follow's tasks block, never at the held rows")
    }

    /// A drawer closed before its tab is complete records nothing.
    func testCloseBeforeCompleteRecordsNothing() async throws {
        let t = T()
        let ops = await withSink {
            await t.withFollow { _, panels in
                let p = t.panel(panels)
                shownAbove(p)
                await t.open(p, H.partialReads)
                XCTAssertFalse(p.ready(.tasks))
                p.stop()
                XCTAssertTrue(p.readyFrom.isEmpty, "the show ended with the close")
            }
        }
        XCTAssertTrue(ops.isEmpty, "\(ops)")
    }

    /// An open whose reads a selection change cancelled (hidden before they answered) reads again on the first tick it is
    /// shown, not at the 5 s poll. Red at base: the tick waited for `interval` since the cancelled read's lastRead.
    func testACancelledOpenReadsAgainAtOnce() async {
        let clock = XrayPollTests.Clock(), run = XrayPollTests.PollRun(), p = XrayPollTests().panel(clock)
        shownAbove(p)
        run.hold = true
        p.read(dch: "/fake/dch", run: run.run)
        var n = 0
        while n < 10_000, run.held < 1 { n += 1; await Task.yield() }
        let old = p.reading
        p.isCurrent = { false }
        p.tick()   // hidden by a selection change: the open's reads are cancelled
        await old?.value
        XCTAssertFalse(p.answered, "control: the open never answered")
        let before = run.tasksReads
        run.hold = false
        p.isCurrent = { true }
        clock.t = XrayPollTests.base + 1
        p.tick()
        await p.reading?.value
        XCTAssertEqual(run.tasksReads, before + 1, "shown again: the open's reads start at once")
        XCTAssertTrue(p.answered)
        clock.t = XrayPollTests.base + 2
        p.tick()
        await p.reading?.value
        XCTAssertEqual(run.tasksReads, before + 1, "the steady poll keeps its 5 s cadence")
        p.stop()
    }

    // MARK: #2375 (QA v1186 f1 on #2373): the return and the bottom switch start the clock and the re-read at once

    /// A window model showing "api" (visible, single pane, fake terminals), the X-ray seams pointed at it; a poll panel
    /// on "api" open on its focused pane, current as the product's isCurrent (AgentsWindow.toggleXray), its open's reads
    /// parked (held). All put back after; no window is built.
    func returnRig(_ body: @MainActor (AgentWindowModel, XrayPanelModel, XrayPollTests.Clock, XrayPollTests.PollRun) async throws -> Void) async rethrows {
        let d1 = AgentWindowD1Tests()
        let seams = (XrayPanels.model, XrayPanels.keepRows, XrayPanels.chaptersRead)
        defer {
            XrayPanels.shared.open = [:]
            (XrayPanels.model, XrayPanels.keepRows, XrayPanels.chaptersRead) = seams
        }
        let m = d1.windowModel(d1.store([d1.session("api", .idle, agent: "claude"), d1.session("web", .idle, agent: "claude")]))
        defer { m.close() }
        m.terminal.request = { AgentTerminalSpawn.local($0, cols: $1, rows: $2, dch: "/opt/example/bin/dch", env: [:]) }
        m.terminal.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        m.setVisible(true)
        m.select(.live(AgentSessionKey(dir: "/tmp/dch-test", name: "api")))
        XrayPanels.model = { [weak m] _ in m }
        XrayPanels.keepRows = { false }
        XrayPanels.chaptersRead = { _, _ in false }
        let clock = XrayPollTests.Clock(), run = XrayPollTests.PollRun(), p = XrayPollTests().panel(clock)
        let pane = m.layout.focused, panels = XrayPanels.shared
        panels.open[pane] = p   // wire: paneState is the model's (visible, live)
        p.isCurrent = { [weak m, weak p] in
            guard let m, let p else { return false }
            return panels.open[pane] === p && m.newSession == nil && XrayTarget.of(m.selectedRow) == p.target
        }
        shownAbove(p)
        XCTAssertTrue(p.isCurrent() && p.paneState().visible && p.paneState().live, "control: shown and live")
        run.hold = true
        p.read(dch: "/fake/dch", run: run.run)
        var n = 0
        while n < 10_000, run.held < 1 { n += 1; await Task.yield() }
        try await body(m, p, clock, run)
        p.stop()
    }

    func key(_ n: String) -> AgentSessionKey { AgentSessionKey(dir: "/tmp/dch-test", name: n) }

    /// Hidden, switched to "web" (the ticker's tick cancels the open's reads) and back to "api", then shown: the window
    /// tells no change (now == last), yet the drawer is current again. Its ready clock starts and its reads start again at
    /// the show itself, with no tick() call. Red with the setVisible hook removed (mutant return_on_show): no read, no op.
    func testShownAgainAfterAHiddenSwitchReadsAndTimesAtTheShow() async throws {
        let ops = try await withSink {
            try await returnRig { m, p, clock, run in
                let old = p.reading
                m.setVisible(false)
                m.select(.live(key("web")))
                XCTAssertFalse(p.isCurrent(), "control: another session")
                clock.t = XrayPollTests.base + 1
                p.tick()   // the 1 s ticker while hidden (not the path under test): the open's reads are cancelled
                await old?.value
                XCTAssertFalse(p.answered, "control: the open never answered")
                XCTAssertTrue(p.readyFrom.isEmpty, "control: not current, no show")
                m.select(.live(key("api")))
                let before = run.tasksReads
                run.hold = false
                clock.t = XrayPollTests.base + 2
                m.setVisible(true)
                XCTAssertTrue(p.readyFrom[.tasks] == XrayPollTests.base + 2, "the ready clock starts at the show")
                XCTAssertTrue(p.reading != nil, "the open's reads start again at the show, before any tick")
                clock.t = XrayPollTests.base + 2.25
                await p.reading?.value
                XCTAssertEqual(run.tasksReads, before + 1)
                XCTAssertTrue(p.answered)
            }
        }
        XCTAssertEqual(ops["xray.ready.tasks"], [250], "from the show to the answer")
    }

    /// Visible: a switch to "web" whose handler left the drawer open (the told change; toggleXray refuses before closing
    /// anything when XrayPanels.dch() is nil) cancels the open's reads at the switch, and the switch back starts the clock
    /// and the reads at once, with no tick() call. Red with the noteXrayShown hook removed (mutant return_on_told).
    func testAToldSwitchAwayAndBackCancelsAndReadsAtTheSwitch() async throws {
        let ops = try await withSink {
            try await returnRig { m, p, clock, run in
                var told = 0
                m.xrayShownChanged = { _, _ in told += 1 }   // the drawer stays open, as under a closed gate
                let old = p.reading
                clock.t = XrayPollTests.base + 1
                m.select(.live(key("web")))
                XCTAssertEqual(told, 1, "control: the switch is told")
                // a read left running is parked (run.hold) and would never answer: fail, release and stop it, never hang
                guard p.reading == nil else {
                    XCTFail("hidden by the switch: the open's reads are cancelled at once")
                    run.hold = false; run.answer(); old?.cancel(); return
                }
                await old?.value
                XCTAssertTrue(p.readyFrom.isEmpty)
                let before = run.tasksReads
                run.hold = false
                clock.t = XrayPollTests.base + 3
                m.select(.live(key("api")))
                XCTAssertEqual(told, 2)
                XCTAssertTrue(p.readyFrom[.tasks] == XrayPollTests.base + 3, "the ready clock starts at the return")
                XCTAssertTrue(p.reading != nil, "the open's reads start again at the return, before any tick")
                clock.t = XrayPollTests.base + 3.5
                await p.reading?.value
                XCTAssertEqual(run.tasksReads, before + 1)
                XCTAssertTrue(p.answered)
            }
        }
        XCTAssertEqual(ops["xray.ready.tasks"], [500])
    }

    /// An open panel on the shared bottom pane (its product `below`), the Questions seam on, the open's reads answered;
    /// the pane at `tab`, folded or not. XrayBottomPane.shared and its stored keys are put back after.
    func bottomRig(tab: XrayBottomTab, folded: Bool,
                   _ body: @MainActor (XrayBottomPane, XrayPanelModel, XrayQuestionsTabTests.Clock, XrayQuestionsRetryTests.Runner) async throws -> Void) async rethrows {
        let b = XrayBottomPane.shared, d = Preferences.defaults, keys = ["xrayBottomTab", "xrayBottomFraction", "xrayTopCollapsed"]
        XCTAssertFalse(d === UserDefaults.standard, "a private defaults store")
        let saved = keys.map { d.object(forKey: $0) }, was = (b.tab, b.collapsed, b.topCollapsed)
        let gate = (XrayPanels.questionsTab, XrayPanels.keepRows)
        defer {
            XrayPanels.shared.open = [:]
            b.tab = was.0
            if was.1 { b.fold(top: false, true) } else if was.2 { b.fold(top: true, true) } else { b.reset() }
            for (k, v) in zip(keys, saved) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
            (XrayPanels.questionsTab, XrayPanels.keepRows) = gate
        }
        XrayPanels.questionsTab = { true }
        XrayPanels.keepRows = { false }
        b.reset()
        b.tab = tab
        if folded { b.fold(top: false, true) }
        let r = XrayQuestionsRetryTests.Runner((0, XrayQuestionsTabTests.out)), clock = XrayQuestionsTabTests.Clock()
        let p = XrayQuestionsRetryTests().panel()
        p.now = { clock.t }
        p.mtime = { _ in XrayChaptersTests.base }
        XrayPanels.shared.open[UUID()] = p
        p.paneState = { (true, true) }   // after wire (no model for this pane)
        p.above = { true }
        p.unfoldTop = {}
        p.read(dch: "/fake/dch", run: r.run)
        await p.reading?.value
        XCTAssertTrue(p.answered && p.has(.questions), "control: the open read Questions")
        XCTAssertTrue(p.below() == nil, "control: no panel tab shown below")
        try await body(b, p, clock, r)
        p.stop()
    }

    /// The bottom pane switched to Questions 40 s after the open: its show (complete: ~0) is timed from the switch and its
    /// due 30 s poll reads at the switch, with no tick() call. Red with the tab didSet hook removed (bottom_tab_switch).
    func testABottomTabSwitchTimesAndPollsAtTheSwitch() async throws {
        let ops = try await withSink {
            try await bottomRig(tab: .agents, folded: false) { b, p, clock, r in
                clock.t = XrayChaptersTests.base + 40
                b.show(.questions)
                XCTAssertTrue(p.readyDone.contains(.questions), "timed at the switch (complete on show)")
                XCTAssertTrue(p.reading != nil, "the due poll starts at the switch, before any tick")
                clock.t = XrayChaptersTests.base + 40.5
                await p.reading?.value
                XCTAssertEqual(r.count("questions"), 2, "one poll: the open's and this")
            }
        }
        XCTAssertEqual(ops["xray.ready.questions"], [0])
    }

    /// The bottom pane folded at Questions, unfolded by a header group's show (the same tab: no tab change): the show is
    /// timed and the due poll reads at the unfold, with no tick() call. Red with the fraction didSet hook removed
    /// (bottom_unfold).
    func testUnfoldingTheBottomPaneTimesAndPollsAtTheUnfold() async throws {
        let ops = try await withSink {
            try await bottomRig(tab: .questions, folded: true) { b, p, clock, r in
                clock.t = XrayChaptersTests.base + 40
                b.show(.questions)
                XCTAssertFalse(b.collapsed, "control: unfolded")
                XCTAssertTrue(p.readyDone.contains(.questions), "timed at the unfold")
                XCTAssertTrue(p.reading != nil, "the due poll starts at the unfold, before any tick")
                await p.reading?.value
                XCTAssertEqual(r.count("questions"), 2, "one poll: the open's and this")
            }
        }
        XCTAssertEqual(ops["xray.ready.questions"], [0])
    }

    /// A follow's lines after a quiet `wait` are taken at once (the snapshot, a block); lines within `wait` of the last
    /// drain wait out the rest of it (still one take per `wait`). Red at base: every first line waited the full 100 ms.
    func testPendingLinesDrainAtOnceAfterAQuietWait() {
        let lines = XrayPendingLines(), t0: UInt64 = 5_000_000_000
        XCTAssertEqual(lines.delay(now: t0), 0, "no drain yet: at once")
        _ = lines.drain(now: t0)
        XCTAssertEqual(lines.delay(now: t0 + 30_000_000), XrayPendingLines.wait - 0.03, accuracy: 1e-9, "30 ms after a drain: the rest")
        XCTAssertEqual(lines.delay(now: t0 + 100_000_000), 0, "a quiet wait past the drain: at once")
        XCTAssertEqual(lines.delay(now: t0 - 1), XrayPendingLines.wait, "a clock that went back: the full wait")
    }
}
