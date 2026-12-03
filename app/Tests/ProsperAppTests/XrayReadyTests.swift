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
