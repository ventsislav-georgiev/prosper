import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1415 (#1356 step 1): the Refs tab behind gate A (XrayPanels.refsTab, restored by every row). A fake runner answers
/// by form with literal JSON, the clock is injected and the ticks are called by hand. No dch, no window, no key posted.
@MainActor
final class XrayRefsTabTests: XCTestCase {

    typealias Answer = (status: Int32, out: Data)
    nonisolated static let base = XrayPanelTasksTests.now
    nonisolated static let three = #"""
    [{"key":"issue:#831","shape":"issue","text":"#831","count":2,"last_offset":376,"defined":true,"definitions":1,\#
    "title":"Agent panes","underline":true},\#
    {"key":"pull:acme/api#7","shape":"pull","text":"acme/api#7","count":1,"last_offset":900,"title":"Fix the login flow"},\#
    {"key":"file:/Users/example/api/src/main.c:12","shape":"file","text":"src/main.c:12","count":1,"last_offset":100}]
    """#

    /// The fake dch: records each argv; Tasks and Memory answer as XrayPanelTasksTests', the --json read with `json`.
    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[String]] = []
        var json: Answer   // rows change it between reads, never while one runs
        init(json: Answer = (0, XrayRefsParseTests.object(refs: XrayRefsTabTests.three))) { self.json = json }
        var calls: [[String]] { lock.withLock { _calls } }
        var jsonReads: Int { calls.filter { $0.last == "--json" && $0.count == 3 }.count }
        var tasksReads: Int { calls.filter { $0.contains("--tasks") }.count }
        var run: XrayPanels.Run {
            { [self] _, args, _ in
                lock.withLock { _calls.append(args) }
                if args.contains("--tasks") { return (0, XrayPanelTasksTests.tasksOut) }
                if args.contains("--memory") { return (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)) }
                return json
            }
        }
    }

    final class Clock { var t = XrayRefsTabTests.base }

    /// A local panel on "api", Tasks shown, shown and live; `dchPane`: a Terminal-mode pane (dch's chapters).
    func panel(_ clock: Clock, dchPane: Bool = false) -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: "/tmp/dch-test"), tab: .tasks)
        p.now = { clock.t }
        p.paneState = { (true, true) }
        p.mtime = { _ in Self.base }
        p.fromDch = { dchPane }
        return p
    }

    func open(_ p: XrayPanelModel, _ run: Run) async {
        p.read(dch: "/fake/dch", run: run.run)
        await p.reading?.value
    }

    func tick(_ p: XrayPanelModel, _ clock: Clock, at s: TimeInterval) async {
        clock.t = Self.base + s
        p.tick()
        await p.reading?.value
    }

    /// A panel that took `refs` from a Terminal-mode pane's chapters read.
    func applied(_ refs: String = XrayRefsTabTests.three, complete: Bool = true, dropped: Int = 0) -> XrayPanelModel {
        let p = panel(Clock(), dchPane: true)
        p.apply(tasks: (0, XrayPanelTasksTests.tasksOut), memory: (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)),
                chapters: (0, XrayRefsParseTests.object(refs: refs, dropped: dropped, complete: complete)))
        return p
    }

    func testTabOnlyWithTheGateOnAndRefs() {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XCTAssertTrue(XrayPanels.refsTabShips, "#1417: gate A is on in the product")
        XCTAssertFalse(XrayPanels.refsTab(), "gate A is off under XCTest")
        var p = applied()
        XCTAssertEqual(p.tabs.filter(p.has), [.tasks, .memory, .prompts], "gate off: the tab set is unchanged")
        XCTAssertEqual(p.tabs, [.tasks, .memory, .prompts], "#2182: the gate alone decides Refs")
        XCTAssertTrue(applied().refs == nil, "gate off: no refs kept")
        XrayPanels.refsTab = { true }
        p = applied()
        XCTAssertEqual(p.tabs.filter(p.has), [.tasks, .memory, .prompts, .refs], "last (#2145: Tasks, Memory, Prompts, Search, Refs)")
        p = applied("[]")
        XCTAssertEqual(p.tabs.filter(p.has), [.tasks, .memory, .prompts], "an empty list: no rows")
        XCTAssertEqual(p.tabs, [.tasks, .memory, .prompts, .refs], "#2182: the Refs tab stays, empty")
    }

    func testCountIsEveryRefHiddenKindsIncluded() {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let p = applied()
        XCTAssertEqual(p.shownRefs.count, 2, "the file is hidden by default")
        XCTAssertEqual(p.title(.refs), "Refs 3")
        XCTAssertEqual(p.spoken(.refs), "Refs, 3")
        XCTAssertEqual(applied(complete: false).title(.refs), "Refs \u{2265}3", "dch's list not complete: a lower bound")
    }

    func testDefaultKindsAndTheShowAllToggle() throws {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let p = applied(XrayRefsParseTests.six, dropped: 5)
        XCTAssertEqual(p.shownRefs.map(\.text), ["acme/api#7", "API-12", "#831"], "issues, pulls and tickets, dch's order")
        let t = try XCTUnwrap(p.refsChips.first)
        XCTAssertEqual(t.label, "Files, commits and links")
        XCTAssertEqual(t.count, 3)
        XCTAssertFalse(t.shown)
        XCTAssertEqual(p.refsInfo, ["5 more refs not indexed"])
        XCTAssertEqual(p.refsFooter, [])
        p.showAllRefs = true
        XCTAssertEqual(p.shownRefs.map(\.text),
                       ["acme/api#7", "API-12", "#831", "src/main.c:12", "abc1234", "https://example.org/acme/api"])
        XCTAssertEqual(p.refsChips.first?.shown, true)
        XCTAssertEqual(p.refsChips.first?.count, 3, "the count stays when shown")
        XCTAssertEqual(applied().refsInfo, [], "no dropped keys: no line")
    }

    func testFilterIsOverTextAndTitleCaseInsensitive() {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let p = applied(XrayRefsParseTests.six)
        p.filter = "LOGIN"
        XCTAssertEqual(p.shownRefs.map(\.text), ["acme/api#7"], "by its title only")
        p.filter = "api-12"
        XCTAssertEqual(p.shownRefs.map(\.text), ["API-12"], "by its text")
        p.filter = "main.c"
        XCTAssertEqual(p.shownRefs.map(\.text), [], "a hidden kind stays hidden")
        XCTAssertEqual(p.refsChips.first?.count, 1)
    }

    /// #1955: the Refs chip: label, count, shown, toggle and spoken label. Red at TIP: refsToggle is (text, button), no chip.
    func testRefsChipCarriesCountAndToggles() throws {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let p = applied(XrayRefsParseTests.six)
        let chip = try XCTUnwrap(p.refsChips.first)
        XCTAssertEqual(p.refsChips.count, 1)
        XCTAssertEqual(chip.label, "Files, commits and links")
        XCTAssertEqual(chip.count, 3)
        XCTAssertFalse(chip.shown)
        XCTAssertEqual(chip.spoken, "Files, commits and links, 3 rows")
        chip.toggle()
        XCTAssertTrue(p.showAllRefs)
        XCTAssertEqual(p.shownRefs.count, 6)
        XCTAssertEqual(p.refsChips.first?.shown, true)
        p.refsChips.first?.toggle()
        XCTAssertFalse(p.showAllRefs)
    }

    func testBoldWhenDefinedOrTwoMentions() throws {
        let r = try XCTUnwrap(XrayRefs.parse(XrayRefsParseTests.object(refs: XrayRefsParseTests.six)))
        func bold(_ text: String) -> Bool? {
            r.entries.first { $0.text == text }.map { XrayRefRow($0, complete: true, home: "/Users/example", cwd: nil).bold }
        }
        XCTAssertEqual(bold("#831"), true, "defined")
        XCTAssertEqual(bold("API-12"), true, "3 mentions, no definition")
        XCTAssertEqual(bold("acme/api#7"), false, "one mention, no definition")
    }

    func testFilesRelativeToTheCwdElseHome() throws {
        let r = try XCTUnwrap(XrayRefs.parse(XrayRefsParseTests.object(refs: XrayRefsParseTests.six)))
        let f = try XCTUnwrap(r.entries.first { $0.shape == .file })
        XCTAssertEqual(XrayRefRow(f, complete: true, home: "/Users/example", cwd: "/Users/example/api").text, "src/main.c:12")
        XCTAssertEqual(XrayRefRow(f, complete: true, home: "/Users/example", cwd: "/Users/example/web").text, "~/api/src/main.c:12")
        XCTAssertEqual(XrayRefRow(f, complete: true, home: "/Users/other", cwd: nil).text, "/Users/example/api/src/main.c:12")
    }

    /// #1489: terms are in the default list, after issues, pulls and tickets, and they never count as hidden. Red on the old ordered.
    func testTermsAreInTheDefaultListAfterTheOthers() {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let p = applied(XrayRefTermTests.refs)
        XCTAssertEqual(p.shownRefs.map(\.text), ["#831", "API-12", "E-1", "ERR_LEDGER_SKEW", "test_retry_timeout", "dryRun", "--ref"])
        XCTAssertTrue(p.refsChips.isEmpty, "no file, commit or link here: nothing hidden")
    }

    func testRowIsAButtonWithASpokenLabel() throws {
        let r = try XCTUnwrap(XrayRefs.parse(XrayRefsParseTests.object(refs: XrayRefsParseTests.six)))
        let e = try XCTUnwrap(r.entries.first)
        XCTAssertEqual(XrayRefRow(e, complete: true, home: "/Users/example", cwd: nil).spoken, "Issue #831, Agent panes, 2 mentions")
        let low = XrayRefRow(e, complete: false, home: "/Users/example", cwd: nil)
        XCTAssertEqual(low.spoken, "Issue #831, Agent panes, at least 2 mentions")
        XCTAssertEqual(low.count, "\u{2265}2")
    }

    /// A Transcript pane runs `--xray <n> --json` on open, on a switch to Refs and every 30 s while Refs is shown and the
    /// session live; never while hidden, ended, or on another tab; its chapters are ignored.
    func testTranscriptPaneReadsJsonOnOpenSwitchAndEvery30sWhileShown() async {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let clock = Clock(), run = Run(), p = panel(clock)
        var (visible, live) = (true, true)
        p.paneState = { (visible, live) }
        await open(p, run)
        XCTAssertEqual(run.jsonReads, 1, "the read on open")
        XCTAssertEqual(run.calls.filter { $0.count == 3 }.last, ["--xray", "api", "--json"])
        XCTAssertTrue(p.dchChapters == nil, "the pane keeps its own chapters")
        XCTAssertEqual(p.tabs.filter(p.has), [.tasks, .memory, .refs])
        for s in [5.0, 10, 30, 60] { await tick(p, clock, at: s) }
        XCTAssertEqual(run.jsonReads, 1, "Tasks shown: no --json poll")
        XCTAssertEqual(run.tasksReads, 5, "Tasks polls every 5 s")
        clock.t = Self.base + 100
        p.select(.refs)
        await p.reading?.value
        XCTAssertEqual(run.jsonReads, 2, "a switch to Refs reads")
        await tick(p, clock, at: 129)
        XCTAssertEqual(run.jsonReads, 2, "not before 30 s")
        await tick(p, clock, at: 130)
        XCTAssertEqual(run.jsonReads, 3, "every 30 s")
        visible = false
        for s in [160.0, 200, 400] { await tick(p, clock, at: s) }
        XCTAssertEqual(run.jsonReads, 3, "hidden: no read")
        (visible, live) = (true, false)
        for s in [500.0, 600] { await tick(p, clock, at: s) }
        XCTAssertEqual(run.jsonReads, 3, "ended: no read")
        XCTAssertEqual(run.tasksReads, 5)
    }

    /// R1415-i1 (a): a row the parse drops (no text, a text over 256 bytes, not an object) counts in "not indexed".
    func testParseDroppedRowsCountAsNotIndexed() {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let long = String(repeating: "a", count: 257)
        let refs = ##"[{"key":"issue:#1","shape":"issue","text":"#1","count":1},{"key":"issue:#2","shape":"issue","count":1},"##
            + ##"{"key":"ticket:X","shape":"ticket","text":"\##(long)","count":1},7]"##
        let p = applied(refs, dropped: 2)
        XCTAssertEqual(p.refs?.entries.count, 1)
        XCTAssertEqual(p.refsInfo, ["5 more refs not indexed"], "dch's 2 and the 3 the parse dropped")
    }

    /// R1415-i1 (b): a filter that matches nothing says so; no filter says nothing.
    func testAFilterMatchingNothingSaysNoRefsMatch() {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let p = applied()
        XCTAssertTrue(p.refsEmpty == nil)
        p.filter = "nothing-like-this"
        XCTAssertEqual(p.shownRefs.count, 0)
        XCTAssertEqual(p.refsEmpty, "No refs match")
        p.filter = "login"
        XCTAssertTrue(p.refsEmpty == nil)
    }

    /// R1415-i1 (c): a Refs re-read that fails while Refs is shown: #2259 (R3) the shown refs stay (they went to "Refs
    /// unavailable" before), no Updating…, and no Refs poll again. A host that did not answer (exit 4) keeps them too.
    func testRefsGoneWhileShownLandsOnTheFirstTab() async {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let clock = Clock(), run = Run(), p = panel(clock)
        await open(p, run)
        p.select(.refs)
        await p.reading?.value
        run.json = (4, Data())
        await tick(p, clock, at: 30)
        XCTAssertEqual(p.tab, .refs, "exit 4: the rows stay")
        XCTAssertEqual(p.refsFooter, ["host unreachable"])
        run.json = (3, Data())
        await tick(p, clock, at: 60)
        let shown = p.refs
        XCTAssertNotNil(shown)
        XCTAssertFalse(p.updating(.refs))
        XCTAssertEqual(p.tabs.filter(p.has), [.tasks, .memory, .refs])
        XCTAssertEqual(p.tab, .refs, "#2182: the shown tab stays")
        XCTAssertEqual(p.tabs, [.tasks, .memory, .prompts, .refs], "#2182: the Refs tab stays in the strip")
        let reads = run.calls.count
        await tick(p, clock, at: 90)
        XCTAssertEqual(run.calls.count, reads, "a failed Refs read: no poll again")
        XCTAssertEqual(p.refs, shown)
    }

    /// R1415-i1 (d): a switch to Refs while another read runs reads the refs at the next tick, not 30 s later.
    func testSwitchToRefsWhileAReadIsInFlightReadsAtTheNextTick() async {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let clock = Clock(), run = Run(), p = panel(clock)
        await open(p, run)
        clock.t = Self.base + 5
        p.tick()
        XCTAssertTrue(p.reading != nil, "the Tasks poll runs")
        p.select(.refs)
        XCTAssertEqual(run.jsonReads, 1, "no second read over the one in flight")
        await p.reading?.value
        await tick(p, clock, at: 6)
        XCTAssertEqual(run.jsonReads, 2, "the next tick reads")
    }

    func testGateOffTranscriptPaneRunsNoJsonRead() async {
        let clock = Clock(), run = Run(), p = panel(clock)
        await open(p, run)
        XCTAssertEqual(run.calls.count, 2, "Tasks and Memory only, as before")
        XCTAssertEqual(run.jsonReads, 0)
        XCTAssertEqual(p.tabs.filter(p.has), [.tasks, .memory])
    }
}
