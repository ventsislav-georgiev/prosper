import XCTest
@testable import ProsperEngineKernel
@testable import ProsperApp
@testable import ProsperDCH

/// #2014 (dch #686, 1.188.0): X-ray's Schedules tab from the follow's schedules block (`--follow --tasks --memory
/// --schedules --json`), through the XrayPanels.follow seam (XrayFollowTests.Fake) and a probed fake dch version. No dch,
/// no window, no key, no timer.
@MainActor
final class XrayFollowSchedulesTests: XCTestCase {
    typealias Fake = XrayFollowTests.Fake
    typealias T = XrayFollowTasksTests

    static let withSchedules = ["--xray", "api", "--follow", "--tasks", "--memory", "--schedules", "--json"]
    static let base = XrayChaptersTests.base

    static func iso(_ s: TimeInterval) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
        return f.string(from: base + s)
    }
    static func header(live: Bool = true, source: String = "claude") -> String {
        #"{"schema":1,"block":"schedules","session":"api","session_id":"s-1","source":""# + source + #"","live":"# + "\(live)" + #","title":null,"partial":false}"#
    }
    static func cron(_ id: String, status: String = "pending", next: TimeInterval = 600, prompt: String = "check CI", durable: Bool = false) -> String {
        #"{"schedule":{"id":""# + id + #"","kind":"cron","status":""# + status + #"","recurring":true,"cron":"*/10 * * * *","human":"every 10 minutes","durable":"# + (durable ? "true" : "false") + #","prompt":""# + prompt + #"","reason":null,"created":null,"next":""# + iso(next) + #"","last_fired":null,"expires":""# + iso(7 * 86400) + #"","fires":0}}"#
    }
    static func wakeup(status: String = "pending", next: TimeInterval = 90) -> String {
        #"{"schedule":{"id":"wakeup","kind":"wakeup","status":""# + status + #"","recurring":false,"cron":null,"human":"in 20m","durable":false,"prompt":"check again","next":""# + iso(next) + #"","expires":null,"fires":14}}"#
    }
    static let done = #"{"done":true,"count":2,"dropped":0}"#
    /// A tasks header in the 1.187.0 shape ("block":"tasks").
    static let tasksHeader = #"{"schema":1,"block":"tasks","session":"api","session_id":"s-1","source":"claude","title":"Example Org api","partial":false}"#
    static func schedules(_ rows: [String], live: Bool = true) -> [String] { [header(live: live)] + rows + [done] }

    func withFollow(dch version: [Int] = [1, 188, 0], _ body: (Fake, XrayPanels) async throws -> Void) async rethrows {
        let (ok, follow, probed) = (XrayPanels.followOK, XrayPanels.follow, XrayPanels.probed)
        defer { (XrayPanels.followOK, XrayPanels.follow, XrayPanels.probed) = (ok, follow, probed) }
        let fake = Fake()
        XrayPanels.followOK = { true }
        XrayPanels.follow = fake.follow
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: version)
        try await body(fake, XrayPanels())
    }

    func panel(_ panels: XrayPanels, clock: XrayFollowTests.Clock = .init()) async -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayFollowTests.target("api"), tab: .schedules)
        p.now = { clock.t }
        p.paneState = { (true, true) }
        p.mtime = { _ in Self.base }
        p.fromDch = { true }
        p.panels = panels
        p.read(dch: "/fake/dch", run: XrayChaptersTests.Run().run)
        await p.reading?.value
        return p
    }

    func send(_ fake: Fake, _ lines: [String], to n: Int = 1) { for l in lines { fake.send(n, l) } }

    private func lines(_ ls: [String]) -> [Data] { ls.map { Data($0.utf8) } }

    /// Red with route-by-block removed (XrayFollow.swift:313 at base: `o["session"] != nil ? "task" : "memory"`): the
    /// schedules header carries `source` and `session`, so its block replaced the tasks block and no schedules came.
    func testSchedulesHeaderRoutesToItsBlockThoughItHasSourceAndSession() {
        let f = XrayFollow(target: XrayFollowTests.target("api"))
        f.take(lines([XrayFollowTests.snapshot(), Self.tasksHeader, T.task("1"), T.task("2"), Self.done]
                     + Self.schedules([Self.cron("c1"), Self.wakeup()])))
        XCTAssertEqual(f.state?.tasks?.tasks.map(\.id), ["1", "2"], "the tasks block is untouched")
        XCTAssertEqual(f.state?.schedules?.schedules.map(\.id), ["c1", "wakeup"])
        XCTAssertEqual(f.state?.schedules?.schedules.map(\.kind), [.cron, .wakeup])
        XCTAssertEqual(f.blockParses, 2, "one tasks parse, one schedules parse")
    }

    /// The old rule still holds for a header without "block" (a dch before 1.187.0): `session` is tasks, none memory.
    /// Red if blockKey read a header without "block" as no block at all (nil): no tasks, no memory.
    func testAnOldStyleHeaderWithoutBlockStillRoutesToTasksAndMemory() {
        let f = XrayFollow(target: XrayFollowTests.target("api"))
        f.take(lines([XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"])))
        XCTAssertEqual(f.state?.tasks?.tasks.map(\.id), ["1"])
        XCTAssertEqual(f.state?.memory?.items.map(\.id), ["m1"])
        XCTAssertTrue(f.state?.schedules == nil)
        XCTAssertEqual(XrayStateBuilder.blockKey(["source": "claude", "session": "api"]), "task")
        XCTAssertEqual(XrayStateBuilder.blockKey(["source": "claude"]), "memory")
        XCTAssertEqual(XrayStateBuilder.blockKey(["source": "claude", "session": "api", "block": "schedules"]), "schedule")
        XCTAssertTrue(XrayStateBuilder.blockKey(["source": "claude", "block": "later"]) == nil)
    }

    /// A full block, a changed row (in place, dch's order kept), a gone row; a row's own bytes again builds nothing; no
    /// new process for a delta. Red with the gone branch removed (XrayFollow takeBlockLine `if gone { b.rows.remove }`):
    /// c1 stays.
    func testFullBlockThenAChangedRowThenAGoneRow() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            XCTAssertEqual(fake.args, [Self.withSchedules])
            send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"])
                 + Self.schedules([Self.cron("c1"), Self.cron("c2", next: 1200), Self.wakeup()]))
            XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c1", "c2", "wakeup"])
            XCTAssertEqual(p.count(.schedules), 3)
            XCTAssertTrue(p.has(.schedules))
            let applies = p.follow?.applies ?? -1
            fake.send(1, Self.cron("c1"))
            XCTAssertEqual(p.follow?.applies, applies, "the held row's bytes again: no build")
            fake.send(1, Self.cron("c1", prompt: "check CI again"))
            XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c1", "c2", "wakeup"], "the row changes in place")
            XCTAssertEqual(p.schedules?.schedules.first?.prompt, "check CI again")
            XCTAssertEqual(p.follow?.applies, applies + 1, "one delta, one build")
            fake.send(1, #"{"schedule":{"id":"c1","gone":true}}"#)
            XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c2", "wakeup"], "gone removes the row")
            XCTAssertEqual(p.count(.schedules), 2)
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["1"], "tasks untouched")
            XCTAssertEqual(fake.args.count, 1, "no new process for a delta")
            p.stop()
        }
    }

    /// The agent left: the block again with live:false. dch marks the rows ended itself; Prosper does too, so a row
    /// still "pending" there reads ended, the count is 0 and the /loop marker goes. Red with the live:false mapping removed
    /// (XraySchedules.parse `if !r.live`): c1 and the wake-up stay pending, count 2.
    func testLiveFalseTurnsPendingRowsToEnded() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"])
                 + Self.schedules([Self.cron("c1"), Self.cron("c0", status: "deleted"), Self.wakeup()]))
            XCTAssertEqual(p.count(.schedules), 2)
            send(fake, Self.schedules([Self.cron("c1"), Self.cron("c0", status: "deleted"), Self.wakeup()], live: false))
            XCTAssertEqual(p.schedules?.live, false)
            XCTAssertEqual(p.schedules?.schedules.map(\.status), ["ended", "deleted", "ended"])
            XCTAssertEqual(p.count(.schedules), 0)
            XCTAssertEqual(p.title(.schedules), "Schedules 0")
            XCTAssertTrue(p.schedules?.schedules.compactMap { XrayScheduleRow($0, now: Self.base).countdown }.isEmpty == true,
                          "an ended row has no countdown")
            p.stop()
        }
    }

    /// live:false keeps a durable pending cron pending (it outlives the session) with its countdown; the session cron ends.
    /// Red with the `!durable` test removed in XraySchedules.parse: both rows end, count 0.
    func testLiveFalseKeepsADurablePendingCron() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"])
                 + Self.schedules([Self.cron("d1", durable: true), Self.cron("c1")], live: false))
            XCTAssertEqual(p.schedules?.schedules.map(\.status), ["pending", "ended"])
            XCTAssertEqual(p.count(.schedules), 1)
            let rows = p.schedules?.schedules.map { XrayScheduleRow($0, now: Self.base).countdown }
            XCTAssertTrue(rows?.first == "in 10m" && rows?.last == .some(nil), "durable keeps its countdown, ended has none")
            p.stop()
        }
    }

    /// The countdown from `next` (90 s ahead: "in 1m 30s"; past: "due"), and for a wake-up with no `next`, from `expires`.
    /// Red if the countdown read seconds as minutes or dropped the past case.
    func testCountdownTextFor90sAndAPastNext() throws {
        XCTAssertEqual(XrayScheduleRow.countdown(Self.base + 90, now: Self.base), "in 1m 30s")
        XCTAssertEqual(XrayScheduleRow.countdown(Self.base - 5, now: Self.base), "due")
        XCTAssertEqual(XrayScheduleRow.countdown(Self.base + 45, now: Self.base), "in 45s")
        XCTAssertEqual(XrayScheduleRow.countdown(Self.base + 7500, now: Self.base), "in 2h 5m")
        XCTAssertEqual(XrayScheduleRow.countdown(Self.base + 1e15, now: Self.base), "in 11574d 1h", "a far date is bounded, never a trap")
        let s = XraySchedules.parse(lines(Self.schedules([Self.wakeup(next: 90)])))
        let w = try XCTUnwrap(s.schedules.first)
        XCTAssertEqual(XrayScheduleRow(w, now: Self.base).countdown, "in 1m 30s")
        XCTAssertEqual(XrayScheduleRow(w, now: Self.base + 100).countdown, "due")
        var e = w; e.next = nil; e.expires = Self.base + 60
        XCTAssertEqual(XrayScheduleRow(e, now: Self.base).countdown, "in 1m")
        XCTAssertEqual(XrayScheduleRow(w, now: Self.base).kind, "wake-up")
    }

    /// The countdowns move with the panel's own ticker: one redraw per second only while a row is due within the hour,
    /// none for the ticks inside the same second; per minute otherwise. Red if schedulesTick sent on every tick (3, not 1).
    func testCountdownRedrawsOnThePanelTickOnlyWhenItsClockMoves() async throws {
        await withFollow { fake, panels in
            let clock = XrayFollowTests.Clock()
            let p = await panel(panels, clock: clock)
            send(fake, [XrayFollowTests.snapshot()] + Self.schedules([Self.wakeup(next: 90)]))
            p.below = { .schedules }   // #2145: Schedules shows in the bottom pane
            let r0 = p.schedulesRedraws
            for _ in 0..<3 { p.tick() }
            XCTAssertEqual(p.schedulesRedraws, r0 + 1, "one redraw for one second")
            clock.t = Self.base + 1
            p.tick()
            XCTAssertEqual(p.schedulesRedraws, r0 + 2)
            send(fake, Self.schedules([Self.cron("c1", next: 7200)]))
            clock.t = Self.base + 2; p.tick()
            let r1 = p.schedulesRedraws
            clock.t = Self.base + 3; p.tick()
            XCTAssertEqual(p.schedulesRedraws, r1, "no row due within the hour: the minute clock, no redraw per second")
            XCTAssertEqual(fake.args.count, 1, "no process for a tick")
            p.stop()
        }
    }

    /// The /loop marker on a pending wake-up (title and VoiceOver) and none once it is gone. Red if loopActive ignored the
    /// status or the gone row stayed.
    func testLoopMarkerOnAPendingWakeupAndNoneAfterItIsGone() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            send(fake, [XrayFollowTests.snapshot()] + Self.schedules([Self.cron("c1"), Self.wakeup()]))
            XCTAssertEqual(p.title(.schedules), "Schedules 2 \u{21BB}")
            XCTAssertEqual(p.spoken(.schedules), "Schedules, 2 pending, loop active")
            fake.send(1, #"{"schedule":{"id":"wakeup","gone":true}}"#)
            XCTAssertEqual(p.title(.schedules), "Schedules 1")
            XCTAssertEqual(p.spoken(.schedules), "Schedules, 1 pending")
            p.stop()
        }
    }

    /// Red with the version gate removed (`withSchedules = !schedulesRefused`): dch 1.187.0 gets --schedules too.
    func testArgvCarriesSchedulesOnlyFrom1188() async throws {
        XCTAssertEqual(XrayFollow.schedulesDch, [1, 188, 0])
        await withFollow(dch: [1, 187, 0]) { fake, panels in
            let p = await panel(panels)
            XCTAssertEqual(fake.args, [T.withTasks])
            p.stop()
        }
        await withFollow(dch: [1, 188, 0]) { fake, panels in
            let p = await panel(panels)
            XCTAssertEqual(fake.args, [Self.withSchedules])
            p.stop()
        }
    }

    /// No schedules block (a shell's source "none", or none sent): no tab, and the chapters, tasks and memory go on.
    func testChaptersKeepWorkingWhenTheSchedulesBlockIsAbsent() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"]))
            XCTAssertEqual(p.dchChapters?.count, 6)
            XCTAssertFalse(p.has(.schedules))
            XCTAssertTrue(p.has(.prompts) && p.has(.tasks))
            send(fake, [Self.header(source: "none"), Self.done])
            XCTAssertFalse(p.has(.schedules), "a shell has no Schedules rows")
            XCTAssertEqual(p.emptyLines(.schedules), ["No schedules in this session."], "#2182: the tab stays and says so")
            fake.send(1, XrayFollowTests.chapter7)
            XCTAssertEqual(p.dchChapters?.count, 7)
            p.stop()
        }
    }

    /// A host's older dch answers `--follow --schedules` with exit 2 before any snapshot: the follow starts again without
    /// it (once), the chapters come, and the Schedules tab says "needs dch 1.188.0". Red with that restart removed: the
    /// follow fails (no second start), no note.
    func testExitTwoShowsNeedsDchOnSchedulesAndChaptersGoOn() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            fake.end(1, 2)
            XCTAssertEqual(fake.args, [Self.withSchedules, T.withTasks], "again without --schedules")
            XCTAssertTrue(p.follow != nil, "the same follow, still attached")
            send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"]), to: 2)
            XCTAssertEqual(p.dchChapters?.count, 6)
            XCTAssertEqual(p.schedulesNote, "needs dch 1.188.0")
            XCTAssertTrue(p.has(.schedules) && p.has(.prompts))
            XCTAssertEqual(p.count(.schedules), 0)
            fake.end(2, 2)
            XCTAssertEqual(fake.args.count, 2, "once: a second exit 2 after a snapshot starts nothing")
            p.stop()
        }
    }

    /// #2035 n1: a pending cron whose `next` passed reads "due" for good: the minute clock, no redraw per second. Red with
    /// the `0 <` bound removed (XraySchedules scheduleClock): every tick of the five moves the clock (5 redraws, not 0).
    func testAnOverduePendingRowKeepsNoPerSecondClock() async throws {
        await withFollow { fake, panels in
            let clock = XrayFollowTests.Clock()
            let p = await panel(panels, clock: clock)
            send(fake, [XrayFollowTests.snapshot()] + Self.schedules([Self.cron("c1", next: -30)]))
            p.below = { .schedules }   // #2145: Schedules shows in the bottom pane
            p.tick()
            let r0 = p.schedulesRedraws
            for s in 1...5 { clock.t = Self.base + TimeInterval(s); p.tick() }
            XCTAssertEqual(p.schedulesRedraws, r0, "inside one minute: no redraw for an overdue row")
            p.stop()
        }
    }

    /// #2035 n2: an agent session whose schedules block has no rows has no tab (tasksTab's rule: an empty block is nil,
    /// also when a block empties while shown). Red with the `!s.schedules.isEmpty` test removed (schedulesTab).
    func testAnEmptyBlockForAClaudeSessionShowsNoTab() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            send(fake, [XrayFollowTests.snapshot()] + Self.schedules([]))
            XCTAssertTrue(p.schedules == nil)
            XCTAssertFalse(p.has(.schedules))
            send(fake, Self.schedules([Self.cron("c1")]))
            XCTAssertTrue(p.has(.schedules))
            fake.send(1, #"{"schedule":{"id":"c1","gone":true}}"#)
            XCTAssertFalse(p.has(.schedules), "the last row gone: no rows")
            XCTAssertEqual(p.emptyLines(.schedules), ["No schedules in this session."], "#2182: the tab stays and says so")
            p.stop()
        }
    }

    // MARK: #2180: the tab lists only schedules that will still run

    func parsed(_ rows: [String], live: Bool = true) -> XraySchedules {
        XraySchedules.parse(Self.schedules(rows, live: live).map { Data($0.utf8) })
    }

    /// A block mixing pending, fired and deleted lists only the pending rows, in dch's order; count unchanged.
    /// Red with the filter dropped (XraySchedules.shown): all five ids list.
    func testOnlyPendingRowsAreListedInOrder() {
        let s = parsed([Self.cron("a"), Self.cron("f", status: "fired"), Self.cron("b"), Self.cron("d", status: "deleted"), Self.wakeup()])
        XCTAssertEqual(s.shown(now: Self.base).map(\.id), ["a", "b", "wakeup"])
        XCTAssertEqual(s.pendingCount, 3)
        XCTAssertTrue(s.loopActive)
    }

    /// A recurring pending row past its expires draws "expired" and is not listed; a dch "expired" row neither.
    /// Red with the filter on the raw status (`$0.pending`): the derived expired row lists.
    func testADerivedExpiredRowIsNotListed() throws {
        let past = #"{"schedule":{"id":"x1","kind":"cron","status":"pending","recurring":true,"cron":"* * * * *","human":"every minute","durable":false,"prompt":"p","next":null,"expires":""# + Self.iso(-60) + #"","fires":1}}"#
        let s = parsed([past, Self.cron("c1"), Self.cron("e1", status: "expired")])
        XCTAssertEqual(s.schedules.map(\.pending), [true, true, false])
        XCTAssertEqual(s.shown(now: Self.base).map(\.id), ["c1"])
        XCTAssertEqual(s.shown(now: Self.base - 120).map(\.id), ["x1", "c1"], "before its expires it is still running")
        // the tab's number is the list's length at the panel's now (red with count(.schedules) back on raw pendingCount)
        let p = XrayPanelModel(target: XrayFollowTests.target("api"), tab: .schedules)
        p.schedules = s
        p.now = { Self.base }
        XCTAssertEqual(p.count(.schedules), 1)
        p.now = { Self.base - 120 }
        XCTAssertEqual(p.count(.schedules), 2)
    }

    /// live:false: the non-durable pending row reads ended and is not listed; the durable pending cron is.
    /// Red with the filter on the raw status of a copy without the live:false mapping, or dropped.
    func testLiveFalseListsOnlyTheDurablePendingCron() {
        let s = parsed([Self.cron("c1"), Self.cron("d1", durable: true), Self.wakeup()], live: false)
        XCTAssertEqual(s.shown(now: Self.base).map(\.id), ["d1"])
        XCTAssertEqual(s.pendingCount, 1)
    }

    /// A block of only inactive rows keeps the tab (count 0) with the placeholder; no block: no tab, no placeholder; a
    /// pending row: no placeholder. Red with the placeholder gone (schedulesEmptyText nil), or the tab hidden for all-inactive.
    func testAllInactiveBlockShowsTheTabWithThePlaceholder() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            XCTAssertTrue(p.schedulesEmptyText(now: Self.base) == nil && !p.has(.schedules), "no block: no rows, no block placeholder")
            XCTAssertEqual(p.emptyLines(.schedules), [XrayPanelModel.reading], "#2182: before the block: loading, never No …")
            send(fake, [XrayFollowTests.snapshot()] + Self.schedules([Self.cron("f", status: "fired"), Self.cron("d", status: "deleted")]))
            XCTAssertTrue(p.has(.schedules))
            XCTAssertEqual(p.count(.schedules), 0)
            XCTAssertEqual(p.schedulesEmptyText(now: Self.base), "No scheduled runs")
            send(fake, Self.schedules([Self.cron("f", status: "fired"), Self.cron("c1")]))
            XCTAssertTrue(p.schedulesEmptyText(now: Self.base) == nil, "a pending row: no placeholder")
            p.stop()
        }
    }

    static let shellSnapshot = XrayFollowTests.snapshot(
        XrayChaptersTests.json.replacingOccurrences(of: #""corpus":"claude""#, with: #""corpus":"shell""#))

    /// #2035 n3: a shell on a host before 1.188.0 gets no tab and no note. Red with the agent-only test removed
    /// (XrayPanel takeFollow `c == "claude" || c == "codex"`): the note and the tab show.
    func testAShellOnAnOlderHostGetsNoTabAndNoNote() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            fake.end(1, 2)
            send(fake, [Self.shellSnapshot] + T.blocks(tasks: ["1"], memories: ["m1"]), to: 2)
            XCTAssertEqual(p.dchChapters?.count, 6)
            XCTAssertTrue(p.schedulesNote == nil)
            XCTAssertFalse(p.has(.schedules))
            p.stop()
        }
    }

    /// #2035 n3: the agent's session (the snapshot's corpus codex) gets the note and the tab, as before.
    func testACodexSessionOnAnOlderHostGetsTheNoteAndTheTab() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            fake.end(1, 2)
            send(fake, [XrayFollowTests.snapshot(XrayChaptersTests.json.replacingOccurrences(of: #""corpus":"claude""#, with: #""corpus":"codex""#))]
                 + T.blocks(tasks: ["1"], memories: ["m1"]), to: 2)
            XCTAssertEqual(p.schedulesNote, "needs dch 1.188.0")
            XCTAssertTrue(p.has(.schedules))
            p.stop()
        }
    }

    /// #2035 n4: the tasks refusal (a host before 1.91) restarts once with neither flag. Red with the
    /// `tasksRefused = true` line removed from finish (XrayFollow): a second restart, with --tasks.
    func testATasksRefusalRestartsOnceWithNeitherFlag() async throws {
        await withFollow { fake, panels in
            let p = await panel(panels)
            fake.end(1, XrayPanels.followTasksRefused)
            XCTAssertEqual(fake.args, [Self.withSchedules, T.plain], "one restart, neither --schedules nor --tasks")
            p.stop()
        }
    }

    // MARK: #2167 the schedule card

    private func sched(prompt: String? = "check CI", human: String? = "every 10 minutes", next: TimeInterval? = 600, expires: TimeInterval? = 7 * 86400) -> XraySchedules.Schedule {
        XraySchedules.Schedule(id: "c1", kind: .cron, status: "pending", recurring: true, durable: false, cron: "*/10 * * * *", human: human,
                               prompt: prompt, next: next.map { Self.base + $0 }, expires: expires.map { Self.base + $0 }, fires: 3)
    }

    /// Red at base: no XrayScheduleCard. Red if a field is dropped, or an empty one kept.
    func testCardFieldsAreAllThereAndEmptyOnesDropped() {
        let f = XrayScheduleCard.fields(sched(), now: Self.base).map { "\($0.label): \($0.value)" }
        XCTAssertEqual(f.map { $0.prefix { $0 != ":" } }, ["Prompt", "Kind", "Status", "Schedule", "Recurring", "Durable", "Next", "Expires", "Fires"])
        XCTAssertEqual(f.first, "Prompt: check CI")
        XCTAssertTrue(f.contains("Kind: cron") && f.contains("Status: pending") && f.contains("Schedule: every 10 minutes"))
        XCTAssertTrue(f.contains("Recurring: yes") && f.contains("Durable: no") && f.contains("Fires: 3"))
        XCTAssertTrue(f.contains { $0.hasPrefix("Next: ") && $0.hasSuffix("(in 10m)") }, "absolute time and the row's countdown")
        let bare = XrayScheduleCard.fields(sched(prompt: "", human: nil, next: nil, expires: nil), now: Self.base).map(\.label)
        XCTAssertEqual(bare, ["Kind", "Status", "Schedule", "Recurring", "Durable", "Fires"], "empty prompt, no next, expires; cron stands in for human")
        XCTAssertEqual(XrayScheduleCard.fields(sched(human: nil), now: Self.base).first { $0.label == "Schedule" }?.value, "*/10 * * * *")
    }

    /// Red if the prompt skipped OutsideText.shown: a zero-width space and an RTL override would show.
    func testCardPromptIsCleanedAndCapped() {
        let dirty = "ab\u{200B}c\u{202E}d" + String(repeating: "x", count: 500)
        let v = XrayScheduleCard.fields(sched(prompt: dirty), now: Self.base).first?.value ?? ""
        XCTAssertTrue(v.hasPrefix("abcdxx") && v.count == 400 && v.hasSuffix("…"))
    }

    /// dch 1.235.0: a row line with the new keys, parsed the way the follow parses it.
    private func parsed(_ extra: String, prompt: String = "check CI") -> XraySchedules.Schedule? {
        let line = #"{"schedule":{"id":"c1","kind":"cron","status":"pending","recurring":true,"cron":"*/10 * * * *","human":"every 10 minutes","durable":false,"prompt":""# + prompt
            + #"","next":""# + Self.iso(600) + "\"" + extra + #","expires":null,"fires":1}}"#
        return XraySchedules.parse([Data(line.utf8)]).schedules.first
    }

    func testMultiLinePromptRowIsFirstLineCardKeepsLines() throws {
        let s = try XCTUnwrap(parsed("", prompt: "line one\\nline two"))
        XCTAssertEqual(XrayScheduleRow(s, now: Self.base).prompt, "line one")
        XCTAssertEqual(XrayScheduleRow(s, now: Self.base).spoken, "cron, every 10 minutes, pending, recurring, line one, in 10m")
        XCTAssertEqual(XrayScheduleCard.fields(s, now: Self.base).first?.value, "line one\nline two")
        let lead = try XCTUnwrap(parsed("", prompt: "\\n\\n  \\nfirst\\n\\n\\nsecond"))
        XCTAssertEqual(XrayScheduleRow(lead, now: Self.base).prompt, "first")
        XCTAssertEqual(XrayScheduleCard.fields(lead, now: Self.base).first?.value, "first\nsecond")
    }

    func testCutPromptEndsWithMarkerOnTheCardOnly() throws {
        let s = try XCTUnwrap(parsed(#","cut":true"#, prompt: "a\\nb"))
        XCTAssertTrue(s.cut)
        XCTAssertEqual(XrayScheduleCard.fields(s, now: Self.base).first?.value, "a\nb\n…")
        XCTAssertEqual(XrayScheduleRow(s, now: Self.base).prompt, "a")
    }

    func testLongCutPromptHasOneMarker() throws {
        let s = try XCTUnwrap(parsed(#","cut":true"#, prompt: String(repeating: "x", count: 500)))
        let v = try XCTUnwrap(XrayScheduleCard.fields(s, now: Self.base).first?.value)
        XCTAssertTrue(v.hasSuffix("…"))
        XCTAssertFalse(v.contains("…\n…"))
        XCTAssertEqual(v.count, 400)
    }

    func testJitterWording() throws {
        func next(_ j: String) throws -> String {
            let s = try XCTUnwrap(parsed(#","jitter_s":"# + j, prompt: "p"))
            return try XCTUnwrap(XrayScheduleCard.fields(s, now: Self.base).first { $0.label == "Next" }).value
        }
        for j in ["0", "59", "null", "-5", "\"x\"", "1e400"] { XCTAssertFalse(try next(j).contains("later"), j) }
        XCTAssertTrue(try next("60").hasSuffix("(in 10m) · runs about 1 min later"))
        XCTAssertTrue(try next("600").hasSuffix("· runs about 10 min later"))
        XCTAssertTrue(try next("5340").hasSuffix("· runs about 89 min later"))
        XCTAssertTrue(try next("5400").hasSuffix("· runs about 1 h 30 min later"))
        XCTAssertTrue(try next("7200").hasSuffix("· runs about 2 h later"))
        XCTAssertNotNil(parsed(#","jitter_s":"x""#), "a bad jitter keeps the row")
        XCTAssertNil(try XCTUnwrap(parsed(#","jitter_s":-5"#)).jitter)
        XCTAssertEqual(try XCTUnwrap(parsed(#","jitter_s":1e30"#)).jitter, 31_536_000)
    }

    func testPreviousIdToleratedAndOldRowUnchanged() throws {
        let s = try XCTUnwrap(parsed("", prompt: "check CI"))
        XCTAssertEqual(s.prompt, "check CI"); XCTAssertFalse(s.cut); XCTAssertNil(s.jitter)
        let line = #"{"schedule":{"id":"c2","kind":"cron","status":"pending","recurring":true,"durable":false,"prompt":"p","next":null,"jitter_s":null,"expires":null,"fires":2,"previous_id":"c1"}}"#
        let n = try XCTUnwrap(XraySchedules.parse([Data(line.utf8)]).schedules.first)
        XCTAssertEqual(n.id, "c2"); XCTAssertEqual(n.fires, 2)
        XCTAssertEqual(XrayScheduleCard.fields(s, now: Self.base).first { $0.label == "Next" }?.value.hasSuffix("(in 10m)"), true)
    }

    /// Red if the row has no click action or the panel does not go through its presenter.
    func testActivatingARowPresentsTheCard() {
        let shown = XrayPanelMemoryTests.Shown()
        let p = XrayPanelModel(target: XrayFollowTests.target("api"), tab: .schedules)
        p.present = { v, s in shown.views.append(v); shown.cards.append(s) }
        var opened = 0
        let row = XrayScheduleRowView(row: XrayScheduleRow(sched(), now: Self.base)) { opened += 1; p.openScheduleCard(self.sched()) }
        row.open()
        XCTAssertEqual(opened, 1)
        XCTAssertEqual(shown.cards, [XrayScheduleCard.size])
    }
}
