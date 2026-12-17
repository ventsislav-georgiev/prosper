import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2642 slice 2b: SessionFeed on its own, with no controller, no store and no AppKit. A real poller over a tempDir()
/// socket dir (one `<name>.sock` per live session) whose list is a fake: no dch runs, no follow child starts (the
/// poller's default starts none under XCTest). The timer's period is an hour, so only the first tick and an explicit
/// refresh list.
@MainActor
final class SessionFeedTests: XCTestCase {
    /// #2694: the poller's prune is ProsperDCH's seam (testRowDataReadsTheRowsThePollerKept needs the app's).
    override func setUp() { super.setUp(); installFeedUntilTeardown() }

    final class Rows: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [AgentSession] = []
        func get() -> [AgentSession] { lock.withLock { rows } }
        func set(_ r: [AgentSession]) { lock.withLock { rows = r } }
    }

    /// Every list the observer got, in order (names sorted, so the poller's urgency sort does not matter).
    @MainActor final class Seen {
        var lists: [[String]] = []
        var dirs: [[String]] = []
    }

    struct Rig {
        let feed: SessionFeed
        let rows: Rows
        let dir: URL
        let seen: Seen
        let poller: AgentIslandPoller
    }

    func session(_ name: String, dir: URL, alias: String = "") -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: dir.path, name: name), alias: alias, activity: 0, state: .working, agents: 0)
    }

    func live(_ rig: Rig, _ names: [String]) {
        let fm = FileManager.default
        let want = Set(names.map { "\($0).sock" })
        for f in (try? fm.contentsOfDirectory(atPath: rig.dir.path)) ?? [] where f.hasSuffix(".sock") && !want.contains(f) {
            try? fm.removeItem(at: rig.dir.appendingPathComponent(f))
        }
        for n in want { fm.createFile(atPath: rig.dir.appendingPathComponent(n).path, contents: nil) }
        rig.rows.set(names.map { session($0, dir: rig.dir) })
    }

    /// A started feed whose first tick listed `names`, observed once.
    func rig(_ names: [String], _ label: String = #function) -> Rig {
        let dir = tempDir(label), rows = Rows(), seen = Seen(), feed = SessionFeed()
        let path = dir.path
        let poller = AgentIslandPoller(dirs: { [path] }, list: { _, _ in rows.get() }, listOnly: { false })
        let r = Rig(feed: feed, rows: rows, dir: dir, seen: seen, poller: poller)
        live(r, names)
        feed.onList = { sessions, dirs in seen.lists.append(sessions.map(\.name).sorted()); seen.dirs.append(dirs) }
        addTeardownBlock { @MainActor in feed.stop() }
        feed.start(poller, hidden: false, every: 3600, onTick: { _ in })
        waitUntil("the first tick landed") { seen.lists.count == 1 }
        return r
    }

    func waitUntil(_ what: String, _ ok: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !ok(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(ok(), what)
    }

    /// The poll queue's work done and the main hops it queued run, with nothing waited for.
    func settle(_ feed: SessionFeed) {
        feed.queue.sync {}
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    }

    /// A poll result becomes the feed's list (and the dirs it was read from), and reaches the observer with it.
    func testAPollResultUpdatesSessions() {
        let r = rig(["api"])
        XCTAssertEqual(r.feed.sessions.map(\.name), ["api"])
        XCTAssertEqual(r.feed.listedDirs, [r.dir.path])
        XCTAssertEqual(r.seen.dirs.last, [r.dir.path])
        live(r, ["api", "api-qa"])
        r.feed.refresh(force: true)
        waitUntil("the second list landed") { r.seen.lists.count == 2 }
        XCTAssertEqual(r.feed.sessions.map(\.name).sorted(), ["api", "api-qa"])
        XCTAssertEqual(r.seen.lists.last, ["api", "api-qa"])
    }

    /// A session whose socket is gone drops from the list on the next tick, and the last one leaving empties it.
    func testARemovalDropsTheSessions() {
        let r = rig(["api", "api-qa"])
        XCTAssertEqual(r.feed.sessions.map(\.name).sorted(), ["api", "api-qa"])
        live(r, ["api"])
        r.feed.refresh()
        waitUntil("the removal landed") { r.seen.lists.count == 2 }
        XCTAssertEqual(r.feed.sessions.map(\.name), ["api"])
        live(r, [])
        r.feed.refresh()
        waitUntil("the last removal landed") { r.seen.lists.count == 3 }
        XCTAssertTrue(r.feed.sessions.isEmpty)
        XCTAssertEqual(r.seen.lists.last, [])
    }

    /// One call per change: an unchanged tick calls nothing, a change calls once, and two lists that queue behind one
    /// main hop land once, the newer one.
    func testTheObserverIsCalledOncePerChange() throws {
        let r = rig(["api"])
        r.feed.refresh()   // nothing moved: the poller returns no list
        settle(r.feed)
        XCTAssertEqual(r.seen.lists.count, 1, "an unchanged tick reaches no observer")
        live(r, ["api", "api-qa"])
        r.feed.refresh(force: true)
        settle(r.feed)
        waitUntil("the change landed") { r.seen.lists.count == 2 }
        settle(r.feed)
        XCTAssertEqual(r.seen.lists.count, 2, "one change, one call")
        let hop = try XCTUnwrap(r.feed.hop)
        hop.send([session("api", dir: r.dir)], [r.dir.path])
        hop.send([session("api-qa", dir: r.dir)], [r.dir.path])
        settle(r.feed)
        XCTAssertEqual(r.seen.lists.count, 3, "two queued lists, one landing")
        XCTAssertEqual(r.seen.lists.last, ["api-qa"])
        XCTAssertEqual(r.feed.sessions.map(\.name), ["api-qa"])
    }

    /// stop(): a list still in the hop is dropped, the list empties, the poll queue is the feed's own.
    func testAListAfterStopIsDropped() throws {
        let r = rig(["api"])
        let hop = try XCTUnwrap(r.feed.hop)
        r.feed.stop()
        XCTAssertTrue(r.feed.timer == nil)
        XCTAssertTrue(r.feed.hop == nil)
        XCTAssertTrue(r.feed.sessions.isEmpty)
        hop.send([session("api-qa", dir: r.dir)], [r.dir.path])
        settle(r.feed)
        XCTAssertEqual(r.seen.lists.count, 1, "a list after stop reaches no observer")
        XCTAssertTrue(r.feed.sessions.isEmpty)
    }

    /// A rename's alias overlays a list that still shows the old one, before the observer sees it; the list that
    /// shows the new alias retires it. stop() drops a pending one.
    func testTheRenameOverlayAppliesBeforeTheObserver() throws {
        let r = rig(["api"])
        let key = AgentSessionKey(dir: r.dir.path, name: "api")
        var aliases: [String] = []
        r.feed.onList = { sessions, _ in aliases.append(sessions.first?.alias ?? "-") }
        r.feed.sentAliases[key] = AgentIsland.SentAlias(alias: "web", was: "")
        let hop = try XCTUnwrap(r.feed.hop)
        hop.send([session("api", dir: r.dir)], [r.dir.path])
        waitUntil("the stale list landed") { aliases.count == 1 }
        XCTAssertEqual(aliases.last, "web", "the sent alias over the stale one")
        XCTAssertEqual(r.feed.sessions.first?.alias, "web")
        hop.send([session("api", dir: r.dir, alias: "web")], [r.dir.path])
        waitUntil("the caught-up list landed") { aliases.count == 2 }
        XCTAssertTrue(r.feed.sentAliases.isEmpty, "the listing shows it: the overlay goes")
        r.feed.sentAliases[key] = AgentIsland.SentAlias(alias: "docs", was: "web")
        r.feed.stop()
        XCTAssertTrue(r.feed.sentAliases.isEmpty, "QA #699 INFO-3: stop drops a pending rename")
    }

    /// #768: the screen's hidden state reaches the poller on the poll queue (its backstop), both ways.
    func testSetHiddenReachesThePoller() {
        let r = rig(["api"])
        let p = r.poller
        XCTAssertFalse(r.feed.queue.sync { p.hidden })
        r.feed.setHidden(true)
        XCTAssertTrue(r.feed.queue.sync { p.hidden })
        r.feed.setHidden(false)
        XCTAssertFalse(r.feed.queue.sync { p.hidden })
    }

    /// #2626: the extension feeds' row source (LiveExtensionFeedSources.sessionRows) reads the rows the poller kept.
    func testRowDataReadsTheRowsThePollerKept() {
        let r = rig(["api"])   // its tick kept r.dir (prune(keeping:))
        addTeardownBlock { ExtensionFeedIslandRows.shared.prune(keeping: []) }
        let json = Data(#"[{"name":"api"}]"#.utf8)
        ExtensionFeedIslandRows.shared.record(json, dir: r.dir.path)
        XCTAssertTrue(SessionFeed.rowData().contains(json))
        XCTAssertEqual(LiveExtensionFeedSources().sessionRows().count, SessionFeed.rowData().count, "one row per dir here")
    }

    // MARK: #2704 the host's face: current, rows and SessionRow

    /// What a `rows` reader got, on main.
    @MainActor final class Got {
        var lists: [[String]] = []
        var ended = false
    }

    /// Reads `stream` on main into `got` until it ends.
    func read(_ stream: AsyncStream<[SessionRow]>, into got: Got) -> Task<Void, Never> {
        Task { @MainActor in
            for await rows in stream { got.lists.append(rows.map(\.name)) }
            got.ended = true
        }
    }

    /// `current` is the landed list as rows; `rows` gives it first, then each landed list, and ends with stop().
    func testCurrentAndRowsCarryEachLandedListUntilStop() {
        let r = rig(["api"])
        XCTAssertEqual(r.feed.current.map(\.name), ["api"])
        let got = Got()
        let reader = read(r.feed.rows, into: got)
        defer { reader.cancel() }
        waitUntil("the stream gave current") { got.lists.count == 1 }
        XCTAssertEqual(got.lists.last, ["api"])
        r.feed.land([session("api-qa", dir: r.dir)], dirs: [r.dir.path])
        waitUntil("the landed list reached the stream") { got.lists.count == 2 }
        XCTAssertEqual(got.lists.last, ["api-qa"])
        XCTAssertEqual(r.feed.current.map(\.name), ["api-qa"])
        r.feed.stop()
        waitUntil("stop ended the stream") { got.ended }
        XCTAssertEqual(r.feed.current, [])
    }

    /// `rows` of a feed that is not running gives `current` (empty) and ends.
    func testRowsOfAStoppedFeedGiveNothingAndEnd() {
        let feed = SessionFeed()
        let got = Got()
        let reader = read(feed.rows, into: got)
        defer { reader.cancel() }
        waitUntil("the stream ended") { got.ended }
        XCTAssertEqual(got.lists, [[]])
    }

    /// SessionRow, the v2 feed's strip rule: no transcript path and no session id reach a host, by name or by value; the
    /// fields it names carry the session's values.
    func testSessionRowCarriesNoTranscriptPathOrSessionID() {
        let path = "/Users/example/.claude/projects/api/0f2c9a.jsonl", id = "0f2c9a-1b2c"
        let s = AgentSession(key: AgentSessionKey(dir: "/Users/example/dch", name: "api"), alias: "API", activity: 7,
                             state: .blocked, agents: 2, version: "1.2.3", claudeSessionID: id, transcriptPath: path,
                             cwd: "/Users/example/api", model: "opus", effort: "high", harness: "h",
                             pty: AgentSessionPty(cols: 80, rows: 24, clients: 3), agent: "claude", group: "g", questions: 1)
        let row = SessionRow(s)
        XCTAssertEqual([row.name, row.dir, row.alias, row.title, row.cwd, row.harness, row.version],
                       ["api", "/Users/example/dch", "API", "API", "/Users/example/api", "h", "1.2.3"])
        XCTAssertEqual([row.agent, row.group, row.model, row.effort], ["claude", "g", "opus", "high"])
        XCTAssertTrue(row.state == .blocked && row.activity == 7 && row.agents == 2 && row.clients == 3 && row.questions == 1)
        let fields = Mirror(reflecting: row).children
        XCTAssertEqual(fields.count, 16, "the guard read every field")
        for f in fields {
            let label = f.label ?? ""
            XCTAssertFalse(label.contains(/(?i)transcript|session_?id/), "no such field: \(label)")
            let text = String(describing: f.value)
            XCTAssertFalse(text.contains("0f2c9a") || text.contains(".claude"), "\(label) carries a transcript path or a session id")
        }
    }
}
