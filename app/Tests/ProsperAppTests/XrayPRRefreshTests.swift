import XCTest
@testable import ProsperApp

/// #2395: the PRs tab's Refresh button. Its model only: no window, no extension VM, no process (the `available` and
/// `run` seams stand in for the registry); the session is XrayBottomPaneTests' fixture ("api").
@MainActor
final class XrayPRRefreshTests: XCTestCase {
    var model: XrayPRRefresh!
    var queries: [String] = []

    override func setUp() async throws {
        model = XrayPRRefresh()
        queries = []
        model.available = { true }
        model.run = { [weak self] q in self?.queries.append(q) }
    }

    override func tearDown() async throws { model.reset() }

    func live(checked: Int? = 100, sid: String? = "abc-1", transcript: String? = "/Users/example/p/abc-1.jsonl") -> AgentSession {
        var s = XrayBottomPaneTests.session()
        s.meta = DchSessionMeta(openPRs: s.meta?.openPRs ?? [], merged: 3, checked: checked)
        s.claudeSessionID = sid
        s.transcriptPath = transcript
        return s
    }

    /// Runs queued main-actor work (the click's run Task) to its end.
    func settle() async { for _ in 0..<5 { await Task.yield() } }

    /// Shown only for a live session and only while a live extension has the command; a remote or ended session
    /// (the list's `unknown` text) has no target at all. Mutants 2395-shows-no-command and 2395-shows-remote fail here.
    func testShownOnlyForALiveSessionWithTheCommand() throws {
        let t = try XCTUnwrap(XrayBottomPRs(live()).refresh)
        XCTAssertTrue(model.shows(t))
        XCTAssertTrue(XrayBottomPRs(nil).refresh == nil, "remote or ended: no target")
        XCTAssertFalse(model.shows(XrayBottomPRs(nil).refresh))
        XCTAssertEqual(XrayBottomPRs(nil).unknownText, XrayBottomPRs.unknown)
        model.available = { false }
        XCTAssertFalse(model.shows(t), "no live extension with prs.refresh: no button")
    }

    /// A click runs the command once with the session's JSON; a second click while it spins does nothing.
    /// Mutants 2395-double-click and 2395-query-no-sid fail here.
    func testClickRunsOnceAndASecondClickWhileSpinningDoesNothing() async throws {
        let t = try XCTUnwrap(XrayPRRefresh.Target(live()))
        XCTAssertFalse(model.spinning(t))
        model.click(t)
        XCTAssertTrue(model.spinning(t))
        model.click(t)
        await settle()
        XCTAssertEqual(queries.count, 1)
        XCTAssertEqual(queries.last, #"{"session":"api","sid":"abc-1","transcript":"\/Users\/example\/p\/abc-1.jsonl"}"#)
        let bare = try XCTUnwrap(XrayPRRefresh.Target(live(sid: nil, transcript: "")))
        XCTAssertEqual(bare.query, #"{"session":"api"}"#, "unknown sid and transcript are left out")
    }

    /// The spin ends when the meta's `checked` moves (the list's next target); then a click runs again.
    /// Mutant 2395-checked-ignored fails here.
    func testSpinEndsWhenCheckedMoves() async throws {
        let t = try XCTUnwrap(XrayPRRefresh.Target(live(checked: 100)))
        model.click(t)
        let moved = try XCTUnwrap(XrayBottomPRs(live(checked: 160)).refresh)
        XCTAssertFalse(XrayBottomPRs(live(checked: 100)) == XrayBottomPRs(live(checked: 160)), "a moved checked draws the list again")
        XCTAssertFalse(model.spinning(moved))
        model.click(moved)
        await settle()
        XCTAssertEqual(queries.count, 2)
    }

    /// The spin ends after `timeout` when `checked` never moves (a failed run, an older kit). Mutant 2395-no-timeout fails here.
    func testSpinEndsOnTimeout() async throws {
        model.timeout = .milliseconds(50)
        let t = try XCTUnwrap(XrayPRRefresh.Target(live(checked: nil)))
        model.click(t)
        XCTAssertTrue(model.spinning(t))
        let deadline = Date().addingTimeInterval(5)
        while model.spinning(t), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.spinning(t), "timed out")
        model.click(t)
        await settle()
        XCTAssertEqual(queries.count, 2)
    }
}
