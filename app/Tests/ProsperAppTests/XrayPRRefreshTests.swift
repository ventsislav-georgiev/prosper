@testable import ProsperExtensions
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2395: the PRs tab's Refresh button. Its model only: no window, no extension VM, no process (the `available` and
/// `run` seams stand in for the registry); the session is XrayBottomPaneTests' fixture ("api").
@MainActor
final class XrayPRRefreshTests: XCTestCase {
    var model: XrayPRRefresh!
    var queries: [String] = []
    /// The run's reply: "" is a success (the kit's stdout line).
    var reply: String? = ""

    override func setUp() async throws {
        model = XrayPRRefresh()
        (queries, reply) = ([], "")
        model.available = { true }
        model.run = { [weak self] q in self?.queries.append(q); return self?.reply }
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

    /// QA v1216 F2: the arrow needs the command's extension live AND with System Access (the tier that has
    /// host.process.run); a live but unprivileged one, an untrusted or a disabled one, or none, has no arrow.
    /// Mutant 2395f-no-privilege fails here.
    func testOnlyALiveExtensionWithSystemAccessRunsIt() throws {
        let json = #"{"extension":{"id":"dev.example.kit","name":"kit","title":"Kit","description":"d","version":"1.0.0","author":"x","host":{"min_version":"0.0.1","api_level":1},"entry":{"main":"init.lua"}}}"#
        let m = try JSONDecoder().decode(ExtensionManifest.self, from: Data(json.utf8))
        let l = LoadedExtension(manifest: m, directory: URL(fileURLWithPath: "/Users/example/kit"), isSystem: false)
        XCTAssertTrue(XrayPRRefresh.runs(ExtensionRecord(loaded: l, enabled: true, trusted: true, privileged: true)))
        XCTAssertFalse(XrayPRRefresh.runs(ExtensionRecord(loaded: l, enabled: true, trusted: true, privileged: false)), "no System Access")
        XCTAssertFalse(XrayPRRefresh.runs(ExtensionRecord(loaded: l, enabled: true, trusted: false, privileged: true)), "untrusted")
        XCTAssertFalse(XrayPRRefresh.runs(ExtensionRecord(loaded: l, enabled: false, trusted: true, privileged: true)), "off")
        XCTAssertFalse(XrayPRRefresh.runs(nil), "no extension has the command")
        // #2403: the footer's "needs System Access" note: live and unprivileged only
        XCTAssertTrue(XrayPRRefresh.lacksAccess(ExtensionRecord(loaded: l, enabled: true, trusted: true, privileged: false)))
        XCTAssertFalse(XrayPRRefresh.lacksAccess(ExtensionRecord(loaded: l, enabled: true, trusted: true, privileged: true)))
        XCTAssertFalse(XrayPRRefresh.lacksAccess(ExtensionRecord(loaded: l, enabled: false, trusted: true, privileged: false)), "off")
        XCTAssertFalse(XrayPRRefresh.lacksAccess(nil))
    }

    /// QA v1216 F2: the kit's replies: "failed: <why>" and no reply are failures; its stdout line (empty too) is not.
    func testFailureText() {
        XCTAssertEqual(XrayPRRefresh.failure("failed: prs-tools is off"), "Refresh failed: prs-tools is off")
        XCTAssertEqual(XrayPRRefresh.failure("failed:"), "Refresh failed")
        XCTAssertEqual(XrayPRRefresh.failure(nil), "Refresh failed: no reply from the kit")
        XCTAssertTrue(XrayPRRefresh.failure("refreshed 2 open, 1 found") == nil)
        XCTAssertTrue(XrayPRRefresh.failure("") == nil)
        XCTAssertEqual(XrayPRRefresh.failure("failed: " + String(repeating: "x", count: 400))?.count, "Refresh failed: ".count + 300, "capped")
    }

    /// QA v1216 F2: a failed run ends the spin at once (no 15 s timeout) and the row's model says why, until the next
    /// click, a moved `checked` or `failureShown`. Mutants 2395f-failure-ignored and 2395f-failure-not-kept fail here.
    func testAFailedRunEndsTheSpinAtOnceAndSaysWhy() async throws {
        model.timeout = .seconds(600)
        reply = "failed: prs-tools is off"
        let t = try XCTUnwrap(XrayPRRefresh.Target(live(checked: 100)))
        model.click(t)
        XCTAssertTrue(model.spinning(t))
        await settle()
        XCTAssertFalse(model.spinning(t), "ended by the reply, not the timeout")
        XCTAssertEqual(model.failure(t), "Refresh failed: prs-tools is off")
        XCTAssertTrue(model.failure(try XCTUnwrap(XrayPRRefresh.Target(live(checked: 160)))) == nil, "checked moved: gone")
        // no reply at all is a failure too; the next click clears the old text first
        reply = nil
        let gate = AsyncStream<Void>.makeStream()
        model.run = { [weak self] q in self?.queries.append(q); for await _ in gate.stream { break }; return self?.reply }
        model.click(t)
        XCTAssertTrue(model.failure(t) == nil, "a click clears it")
        XCTAssertTrue(model.spinning(t))
        gate.continuation.yield()
        let deadline = Date().addingTimeInterval(5)
        while model.spinning(t), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(model.failure(t), "Refresh failed: no reply from the kit")
        // and it goes by itself
        model.failureShown = .milliseconds(50)
        reply = "failed: x"
        model.run = { [weak self] _ in self?.reply }
        model.click(t)
        await settle()
        XCTAssertEqual(model.failure(t), "Refresh failed: x")
        let gone = Date().addingTimeInterval(5)
        while model.failure(t) != nil, Date() < gone { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(model.failure(t) == nil, "gone after failureShown")
    }

    /// A success keeps the spin until `checked` moves or the timeout (today's behaviour), and says nothing.
    func testASuccessSpinsOn() async throws {
        model.timeout = .seconds(600)
        reply = "refreshed"
        let t = try XCTUnwrap(XrayPRRefresh.Target(live(checked: 100)))
        model.click(t)
        await settle()
        XCTAssertTrue(model.spinning(t), "still spinning: the list moves through the meta")
        XCTAssertTrue(model.failure(t) == nil)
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
