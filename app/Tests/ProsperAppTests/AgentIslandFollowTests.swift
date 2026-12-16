import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2163: the island's list from `dch --ls-json --follow` (one child per live listed dir) instead of the 1 s poll's
/// fork. Every child is a fake handed in through AgentIslandPoller's followStart seam: no dch runs, no window is
/// ordered front, every fixture dir comes from tempDir().
final class AgentIslandFollowTests: XCTestCase {
    /// #2694: the poller's parseLine default is ProsperDCH's seam; the app's parse (AgentIsland.followed) is wired here.
    override func setUp() { super.setUp(); installFeedUntilTeardown() }

    private let notched = AgentIslandGeometry.make(
        frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
        topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32),
        safeTop: 32)

    final class FakeChild: AgentRemoteFollowHandle, @unchecked Sendable {
        var stops = 0
        func stop() { stops += 1 }
    }

    struct Started {
        let dir: String
        let onData: @Sendable (Data) -> Void
        let onExit: @Sendable (Int32) -> Void
        let child: FakeChild
    }

    /// Everything the fakes record. Poll queue and test thread: the controller row reads it through `queue.sync`.
    final class Rig: @unchecked Sendable {
        var now: TimeInterval = 10_000
        var lists: [[String]] = []
        var rows: [AgentSession] = []
        var starts: [Started] = []
        var published: [[String]] = []
        var binary = "/fake/dch 1"
        var refuse = false
    }

    nonisolated static func poller(_ dir: String, _ r: Rig, stream: Bool = true) -> AgentIslandPoller {
        let p = AgentIslandPoller(now: { r.now }, dirs: { [dir] }, list: { d, _ in
            r.lists.append(d)
            return r.rows.filter { d.contains($0.key.dir) }
        }, followStart: { dir, _, onData, onExit in
            if r.refuse { return nil }
            let c = FakeChild()
            r.starts.append(Started(dir: dir, onData: onData, onExit: onExit, child: c))
            return c
        }, followBinary: { r.binary })
        if stream { p.stream = (DispatchQueue(label: "follow-test"), { s, _ in r.published.append(s.map(\.name)) }) }
        return p
    }

    private func touch(_ dir: URL, _ name: String, mtime: TimeInterval? = nil) {
        let path = dir.appendingPathComponent(name).path
        FileManager.default.createFile(atPath: path, contents: nil)
        if let mtime {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: mtime)], ofItemAtPath: path)
        }
    }

    /// One `--ls-json` array line of idle rows, newline included.
    private func line(_ names: [String]) -> Data {
        Data(("[" + names.map { #"{"name":"\#($0)","state":"idle","activity_epoch":9000}"# }.joined(separator: ",") + "]\n").utf8)
    }

    /// Each line is applied in the order it came, through the publish a poll's list takes; a chunk of several lines
    /// parses only its newest (each is the whole list). While the stream is live the tick lists nothing, a printing
    /// session or not; the stat scan still runs (a session whose socket goes drops at once). Old line that makes it red:
    /// `let polled = dirs.filter { live.contains($0) && (force || !streamed.contains($0)) }` without the streamed test.
    func testStreamLinesApplyInOrderAndThePollStopsWhileTheStreamIsLive() throws {
        let dir = tempDir(), r = Rig()
        touch(dir, "a.sock")
        let p = Self.poller(dir.path, r)
        _ = p.tick()
        XCTAssertEqual(r.starts.count, 1, "one child for the live dir")
        XCTAssertEqual(r.starts.first?.dir, dir.path)
        XCTAssertEqual(r.lists.count, 1, "before its first line the poll lists the dir")
        let s = try XCTUnwrap(r.starts.last)
        s.onData(line(["a"]))
        touch(dir, "b.sock")
        s.onData(line(["a", "b"]))
        XCTAssertEqual(r.published, [["a"], ["a", "b"]], "in order")
        XCTAssertEqual(p.streamParses, 2)
        touch(dir, "c.sock")
        s.onData(line(["a"]) + line(["a", "b", "c"]))
        XCTAssertEqual(r.published.last, ["a", "b", "c"], "the newest line of the chunk")
        XCTAssertEqual(p.streamLines, 4)
        XCTAssertEqual(p.streamParses, 3, "one parse for a two-line chunk")
        for i in 1...60 {
            r.now += 1
            touch(dir, "a.sock.act", mtime: r.now - 1)   // printing every second
            _ = p.tick()
            if i == 1 { XCTAssertEqual(r.lists.count, 1) }
        }
        XCTAssertEqual(r.lists.count, 1, "no poll for a minute while the stream is live")
        XCTAssertEqual(p.polls, 1)
        XCTAssertEqual(r.starts.count, 1, "no second child")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("c.sock"))
        r.now += 1
        XCTAssertEqual(p.tick()?.map(\.name), ["a", "b"], "the socket's going drops its row at the tick, as before")
    }

    /// A line the child cut short (it ended before the newline) is never applied, nor is a bad whole line; the rows
    /// stay. Old line that makes it red: `guard let rows = parseLine(...)` falling back to `?? []` (the bad line empties
    /// the list), or no `f.lines = AgentRemoteFollowLines()` in followExited (the cut tail completes with a late chunk).
    func testACutFinalLineAndABadLineAreDropped() throws {
        let dir = tempDir(), r = Rig()
        touch(dir, "a.sock")
        touch(dir, "b.sock")
        let p = Self.poller(dir.path, r)
        _ = p.tick()
        let s = try XCTUnwrap(r.starts.last)
        s.onData(line(["a"]))
        s.onData(Data("not json\n".utf8))
        XCTAssertEqual(r.published.last, ["a"], "a bad line keeps the rows")
        s.onData(Data(#"[{"name":"a"},{"name":"#.utf8))
        s.onExit(0)
        XCTAssertEqual(r.published.last, ["a"], "the cut line never applies")
        s.onData(Data(#""b"}]"#.utf8) + Data("\n".utf8))
        XCTAssertEqual(r.published.last, ["a"], "nor does a chunk after the exit")
        XCTAssertEqual(AgentIsland.followed(Data("[]".utf8), dir: dir.path, keeping: [])?.count, 0, "[] is a list: no rows")
        XCTAssertTrue(AgentIsland.followed(Data("[{\"name\":".utf8), dir: dir.path, keeping: []) == nil)
    }

    /// The child's exit hands the dir back to the poll at once (the next tick lists it past the gate), and the child
    /// starts again after 1 s, then 2, 4 ... up to 30 s; one that lived 30 s starts over at 1 s. A child that did not
    /// start is an exit. Exit 2 (a dch without --follow) is polled until the binary changes. Old lines that make it
    /// red: no `if streamed.remove(dir) != nil { gate = AgentPollGate() }` in followExited (the dir stays unpolled), or
    /// `f.retryAt = t + f.delay` dropped (a restart every tick).
    func testAnExitRestartsWithBackoffAndThePollCoversTheGap() throws {
        let dir = tempDir(), r = Rig()
        touch(dir, "a.sock")
        r.rows = [AgentSession(key: AgentSessionKey(dir: dir.path, name: "a"), alias: "", activity: 0, state: .idle, agents: 0)]
        let p = Self.poller(dir.path, r)
        _ = p.tick()
        try XCTUnwrap(r.starts.last).onData(line(["a"]))
        r.now += 5
        _ = p.tick()
        XCTAssertEqual(r.lists.count, 1, "streamed: not polled")
        try XCTUnwrap(r.starts.last).onExit(0)
        r.now += 0.5
        _ = p.tick()
        XCTAssertEqual(r.lists.count, 2, "the poll lists the dir at the next tick")
        XCTAssertEqual(r.starts.count, 1, "not before the 1 s backoff")
        var delays: [TimeInterval] = []
        for _ in 0..<7 {
            let n = r.starts.count, from = r.now
            var waited: TimeInterval = 0
            while r.starts.count == n, waited < 60 { r.now += 0.5; waited += 0.5; _ = p.tick() }
            delays.append(r.now - from)
            try XCTUnwrap(r.starts.last).onExit(0)   // dies at once
        }
        XCTAssertEqual(delays, [0.5, 2, 4, 8, 16, 30, 30], "1 s (0.5 already waited), doubling to 30 s")
        r.now += 30
        _ = p.tick()
        try XCTUnwrap(r.starts.last).onData(line(["a"]))
        r.now += 31
        try XCTUnwrap(r.starts.last).onExit(0)   // lived past followSettled
        let n = r.starts.count
        r.now += 1
        _ = p.tick()
        XCTAssertEqual(r.starts.count, n + 1, "a settled child restarts after 1 s")
        r.refuse = true
        try XCTUnwrap(r.starts.last).onExit(2)
        r.refuse = false
        for _ in 0..<120 { r.now += 1; _ = p.tick() }
        XCTAssertEqual(r.starts.count, n + 1, "exit 2: polled, never restarted")
        r.binary = "/fake/dch 2"
        r.now += 1
        _ = p.tick()
        XCTAssertEqual(r.starts.count, n + 2, "a new dch binary follows again")
    }

    /// A child that did not start is an exit: retried after the backoff, the poll listing meanwhile.
    func testAChildThatDidNotStartIsRetriedAndPolled() {
        let dir = tempDir(), r = Rig()
        touch(dir, "a.sock")
        r.refuse = true
        let p = Self.poller(dir.path, r)
        _ = p.tick()
        XCTAssertEqual(p.followStarts, 1)
        r.now += 0.5
        _ = p.tick()
        XCTAssertEqual(p.followStarts, 1, "the backoff")
        r.now += 0.5
        _ = p.tick()
        XCTAssertEqual(p.followStarts, 2)
        XCTAssertEqual(r.lists.count, 1, "polled, by the gate")
    }

    /// A forced tick (#2142's spawn answer, #2105's move) still lists a streamed dir at once; the new row shows
    /// without the stream's 2 s tick. Old line that makes it red: the `force ||` in `polled` dropped.
    func testAForcedTickListsAStreamedDirAtOnce() throws {
        let dir = tempDir(), r = Rig()
        touch(dir, "a.sock")
        let p = Self.poller(dir.path, r)
        _ = p.tick()
        try XCTUnwrap(r.starts.last).onData(line(["a"]))
        touch(dir, "sh.sock")
        r.rows = ["a", "sh"].map {
            AgentSession(key: AgentSessionKey(dir: dir.path, name: $0), alias: "", activity: 0, state: .idle, agents: 0)
        }
        r.now += 0.3
        XCTAssertEqual(p.tick(force: true)?.map(\.name), ["a", "sh"])
        XCTAssertEqual(r.lists.count, 2)
        r.now += 1
        _ = p.tick()
        XCTAssertEqual(r.lists.count, 2, "the timer's tick still leaves it to the stream")
    }

    /// A new dch binary stops the child by its pid and starts one with it at once; the display asleep stops every
    /// child (the poll's long backstop lists) and waking starts one again; stopFollows (island off) stops it and nothing
    /// starts after. Old line that makes it red: `f.binary != binary` dropped from syncFollows' stop loop.
    func testBinaryChangeHiddenAndStopEndEachChild() throws {
        let dir = tempDir(), r = Rig()
        touch(dir, "a.sock")
        let p = Self.poller(dir.path, r)
        _ = p.tick()
        let first = try XCTUnwrap(r.starts.last)
        r.binary = "/fake/dch 2"
        r.now += 1
        _ = p.tick()
        XCTAssertEqual(first.child.stops, 1)
        XCTAssertEqual(r.starts.count, 2)
        p.hidden = true
        r.now += 1
        _ = p.tick()
        XCTAssertEqual(r.starts.last?.child.stops, 1, "hidden: stopped")
        XCTAssertEqual(r.starts.count, 2)
        p.hidden = false
        r.now += 1
        _ = p.tick()
        XCTAssertEqual(r.starts.count, 3)
        p.stopFollows()
        XCTAssertEqual(r.starts.last?.child.stops, 1)
        r.now += 60
        _ = p.tick()
        XCTAssertEqual(r.starts.count, 3, "stopped: none starts again")
    }

    /// Through the controller: a stream line reaches the store by the same apply as a poll's list, and the island off
    /// stops the child by its pid. The timer ticks once at launch. Old line that makes it red: no
    /// `queue.async { poller.stopFollows() }` in teardown.
    @MainActor
    func testIslandOffStopsTheFollowChild() throws {
        let dir = tempDir(), r = Rig()
        touch(dir, "a.sock")
        let path = dir.path
        let c = AgentIslandController()
        c.showsPanel = false
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.monitorClicks = { _ in nil }
        let g = notched
        c.currentGeometry = { g }
        c.pollEvery = 3600
        c.makePoller = { Self.poller(path, r, stream: false) }
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        c.setExpanded(true)
        func waitUntil(_ what: String, _ ok: () -> Bool) {
            let deadline = Date().addingTimeInterval(5)
            while !ok(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            XCTAssertTrue(ok(), what)
        }
        waitUntil("the child started") { c.queue.sync { r.starts.count } == 1 }
        let s = try XCTUnwrap(c.queue.sync { r.starts.last })
        c.queue.async { s.onData(Data((#"[{"name":"a","state":"idle","activity_epoch":9000}]"# + "\n").utf8)) }
        waitUntil("the line is in the store") { c.store?.sessions.map(\.name) == ["a"] }
        c.extLive = false
        c.reload()
        XCTAssertEqual(c.queue.sync { s.child.stops }, 1, "island off: stopped by its pid")
    }
}
