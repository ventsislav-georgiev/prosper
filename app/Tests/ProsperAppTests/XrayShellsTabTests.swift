import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2052: the X-ray drawer's Shells tab: each row's output tail (read from dch's `output` file, bounded, cleaned, only a
/// regular file) and Stop (`dch --stop-shell <name> <id> --json` through the window model's seam, one inline confirm,
/// none for a null id or a session that is not live and local). Offscreen: no dch runs (the seam is a recorder), files are
/// under the test temp dir, a hosted view is never shown.
@MainActor
final class XrayShellsTabTests: XCTestCase {
    static let dir = "/Users/example/.dch"
    static let key = AgentSessionKey(dir: dir, name: "api")

    final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var args: [[String]] = []
        var envs: [[String: String]] = []
        var timeouts: [TimeInterval] = []
        var answer: Data?
        init(_ answer: String?) { self.answer = answer.map { Data($0.utf8) } }
        var run: @Sendable ([String], [String: String], TimeInterval) -> Data? {
            { a, e, t in self.lock.withLock { self.args.append(a); self.envs.append(e); self.timeouts.append(t); return self.answer } }
        }
    }

    static func session() -> AgentSession {
        var s = AgentSession(key: key, alias: "", activity: 0, state: .working, agents: 1)
        s.shells = [DchShell(id: "b1", pid: 41, started: 9_880, command: "npm test", background: true, output: "/Users/example/b1.output"),
                    DchShell(id: nil, pid: 42, started: 9_000, command: "tail -f log", monitor: true)]
        return s
    }

    // MARK: Stop

    /// Red at TIP (no stopShell). Mutant 2052-stop-argv (the "--json" left out) fails the argv line: exactly
    /// ["--stop-shell", name, id, "--json"], with the session's own socket dir, once.
    func testStopRunsExactlyTheStopShellArgvThroughTheSeam() async {
        let m = AgentWindowModel()
        let r = Recorder(#"{"name":"api","id":"b1","result":"ok","reason":""}"# + "\n")
        m.stopShellRun = r.run
        let why = await m.stopShell(Self.key, id: "b1")
        XCTAssertTrue(why == nil, "ok: stopped")
        XCTAssertEqual(r.args, [["--stop-shell", "api", "b1", "--json"]])
        XCTAssertEqual(r.envs.last?["DCH_SOCKET_DIR"], Self.dir)
        XCTAssertTrue(r.envs.last?["DCH_SESSION"] == nil, "never nested in a dch session")
    }

    /// #3298: a session of this Mac named as another Mac's is stopped here.
    func testAStopOfANameWithAColonStaysOnThisMac() async {
        let m = AgentWindowModel(), r = Recorder(nil)
        m.stopShellRun = r.run
        for name in ["mini:api", "api"] { _ = await m.stopShell(AgentSessionKey(dir: Self.dir, name: name), id: "b1") }
        XCTAssertEqual(r.envs.map { $0["DCH_NO_REMOTE"] }, ["1", ProcessInfo.processInfo.environment["DCH_NO_REMOTE"]])
    }

    /// dch's answer read honestly. Mutant 2052-stop-any-result-ok (every result read as ok) fails the failed line.
    func testStopReportsDchsReasonOrWhatWentWrong() async {
        let m = AgentWindowModel()
        let cases: [(String?, String)] = [
            (#"{"name":"api","id":"b1","result":"failed","reason":"no_shell"}"#, "the shell already ended"),
            (#"{"name":"api","id":"b1","result":"failed","reason":"no_session"}"#, "no such session"),
            (#"{"name":"api","id":"b1","result":"failed","reason":"old_master"}"#, "the session's dch is too old"),
            (#"{"name":"api","id":"b1","result":"failed","reason":"not_claude"}"#, "no live Claude in the session"),
            (#"{"name":"api","id":"b1","result":"failed","reason":"changed"}"#, "the shell changed, try again"),
            (#"{"name":"api","id":"b1","result":"failed","reason":"survived"}"#, "its processes did not end"),
            (#"{"name":"api","id":"b1","result":"failed","reason":"disk_on_fire"}"#, "disk_on_fire"),
            (#"{"name":"api","id":"b1","result":"failed","reason":""}"#, "dch could not stop it"),
            (nil, "dch did not answer in 15 s"),
            ("api: stopped b1", "unexpected answer from dch"),
            (#"{"name":"api"}"#, "unexpected answer from dch"),
        ]
        for (answer, want) in cases {
            m.stopShellRun = Recorder(answer).run
            let why = await m.stopShell(Self.key, id: "b1")
            XCTAssertEqual(why, want, answer ?? "nil")
        }
    }

    /// Round 2: the stop waits on dch's own stop (about 3 s), so it gets the longer bound, never islandTimeout (4 s).
    /// Red at round 1 (the seam had no timeout; runIsland's 4 s killed a slow stop). Mutant 2052-stop-short-bound (the
    /// stop back on islandTimeout) fails the timeouts line.
    func testStopRunsWithTheLongerStopBound() async {
        let m = AgentWindowModel()
        let r = Recorder(#"{"result":"ok"}"#)
        m.stopShellRun = r.run
        _ = await m.stopShell(Self.key, id: "b1")
        XCTAssertEqual(r.timeouts, [15])
        XCTAssertEqual(AgentWindowModel.stopShellTimeout, 15)
        XCTAssertTrue(AgentWindowModel.stopShellTimeout > DchCommand.islandTimeout)
    }

    /// Round 2: no answer in the bound is not a failure: the row says so plainly (the next list refresh drops the row if
    /// the shell stopped) and Stop is offered again. A real "failed" keeps "Couldn't stop". Red at round 1 ("Couldn't stop:
    /// dch did not answer"). Mutant 2052-stop-noanswer-as-failed fails the first line.
    func testNoAnswerIsNotShownAsAFailure() {
        var s = XrayShellStop()
        s.ask(); XCTAssertTrue(s.confirm())
        s.finish(AgentWindowModel.stopShellNoAnswer)
        XCTAssertEqual(s.line, "dch did not answer in 15 s")
        XCTAssertTrue(s.phase == .unanswered)
        s.ask()
        XCTAssertTrue(s.phase == .confirming, "Stop again after no answer")
        XCTAssertTrue(s.confirm())
        s.finish("no_shell")
        XCTAssertEqual(s.line, "Couldn't stop: no_shell")
    }

    /// Mutant 2052-stop-flag-guard (the id check dropped) fails: a name or id dch would read as a flag never runs.
    func testStopNeverRunsForAFlagLikeOrEmptyNameOrId() async {
        let m = AgentWindowModel()
        let r = Recorder(#"{"result":"ok"}"#)
        m.stopShellRun = r.run
        for (name, id) in [("api", "-k"), ("api", ""), ("-x", "b1"), ("", "b1")] {
            let why = await m.stopShell(AgentSessionKey(dir: Self.dir, name: name), id: id)
            XCTAssertEqual(why, "not a shell dch can name", "\(name) \(id)")
        }
        XCTAssertEqual(r.args.count, 0, "no dch ran")
    }

    /// Mutant 2052-stoppable-always (stoppable true) fails: a live local session's row carries its id and output; a null
    /// id has no Stop; a remote session, a History record or no session has no rows at all (so no Stop).
    func testStopIsOfferedOnlyForANamedShellOfALiveLocalSession() {
        let lines = XrayBottomShells(Self.session(), now: 10_000).lines
        XCTAssertEqual(lines?.count, 2)
        XCTAssertEqual(lines?.first?.shell, XrayShellRef(key: Self.key, id: "b1", output: "/Users/example/b1.output", command: "npm test"))
        XCTAssertEqual(lines?.first?.shell?.stoppable, true)
        XCTAssertEqual(lines?.last?.shell?.stoppable, false, "a null id: dch cannot name it")
        XCTAssertTrue(lines?.last?.shell?.output == nil)
        let all = [Self.session()]
        XCTAssertTrue(XrayBottomLists.session(all, XrayTarget(name: "api", dir: Self.dir)) != nil, "live local")
        XCTAssertTrue(XrayBottomLists.session(all, XrayTarget(name: "host:api", dir: nil)) == nil, "remote")
        XCTAssertTrue(XrayBottomLists.session(all, XrayTarget(name: "api", dir: Self.dir, record: true)) == nil, "History")
        XCTAssertTrue(XrayBottomLists.session(all, XrayTarget(name: "old", dir: Self.dir)) == nil, "ended")
        XCTAssertTrue(XrayBottomShells(nil, now: 10_000).lines == nil)
    }

    /// The row id is the process, so a newer shell above keeps an open row's state; ids stay unique.
    func testRowIdsFollowTheProcessNotTheIndex() {
        var s = Self.session()
        let before = XrayBottomShells(s, now: 10_000).lines?.map(\.id) ?? []
        s.shells.insert(DchShell(id: "b3", pid: 43, started: 9_990, command: "make"), at: 0)
        let after = XrayBottomShells(s, now: 10_000).lines?.map(\.id) ?? []
        XCTAssertEqual(Array(after.dropFirst()), before)
        XCTAssertEqual(Set(after).count, after.count)
    }

    /// The panel's stopShell is what the drawer's Stop reaches; a closed drawer runs nothing.
    func testTheOpenerStopsThroughThePanel() async {
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: Self.dir), tab: .tasks)
        var got: [String] = []
        p.stopShell = { key, id in got.append("\(key.name) \(id)"); return nil }
        let why = await XrayBottomOpener(panel: p).stop(Self.key, "b1")
        XCTAssertTrue(why == nil)
        XCTAssertEqual(got, ["api b1"])
        let closed = await XrayBottomOpener(panel: nil).stop(Self.key, "b1")
        XCTAssertEqual(closed, "the drawer closed")
    }

    /// The inline confirm. Mutant 2052-confirm-twice (confirm's guard dropped) fails the second confirm: one press, one run.
    func testConfirmFlow() {
        var s = XrayShellStop()
        XCTAssertFalse(s.confirm(), "no confirm without a Stop press")
        s.ask()
        XCTAssertEqual(s.phase, .confirming)
        XCTAssertTrue(s.line == nil)
        s.cancel()
        XCTAssertEqual(s.phase, .idle, "Cancel, Esc or the timeout: back to Stop")
        s.ask()
        XCTAssertTrue(s.confirm())
        XCTAssertEqual(s.phase, .stopping)
        XCTAssertFalse(s.confirm(), "a second press while it runs does nothing")
        s.ask()
        s.cancel()
        XCTAssertEqual(s.phase, .stopping, "neither Stop nor Cancel touches a running stop")
        XCTAssertEqual(s.line, "Stopping…")
        s.finish("no_shell")
        XCTAssertEqual(s.line, "Couldn't stop: no_shell")
        s.ask()
        XCTAssertEqual(s.phase, .confirming, "a failure can be tried again")
        XCTAssertTrue(s.confirm())
        s.finish(nil)
        XCTAssertEqual(s.line, "Stopped")
        s.finish("late")
        s.ask()
        XCTAssertEqual(s.phase, .stopped, "stopped stays until the row leaves")
    }

    /// Hosting the rows (Stop and the disclosure) shows no window and runs no dch.
    func testHostingTheRowsShowsNoWindow() {
        let visible = NSApplication.shared.windows.filter(\.isVisible).count
        let lines = XrayBottomShells(Self.session(), now: 10_000).lines
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: Self.dir), tab: .tasks)
        var ran = 0
        p.stopShell = { _, _ in ran += 1; return nil }
        let v = NSHostingView(rootView: XrayBottomList(symbol: "terminal", lines: lines, empty: "", unknown: "")
            .environment(\.xrayBottomOpen, XrayBottomOpener(panel: p)).frame(width: 400, height: 200))
        v.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(v.fittingSize.height, 0)
        XCTAssertEqual(NSApplication.shared.windows.filter(\.isVisible).count, visible)
        XCTAssertEqual(ran, 0)
    }

    // MARK: Output tail

    func write(_ name: String, _ text: String) throws -> String {
        let u = tempDir().appendingPathComponent(name)
        try Data(text.utf8).write(to: u)
        return u.path
    }

    /// Red at TIP. Mutant 2052-tail-unbounded (the whole file read) fails the byte count; 2052-tail-lines (no line cap)
    /// the line count: at most 8 KB from the end (the cut first line dropped), the last 12 lines.
    func testTailReadsAtMost8KBFromTheEndAndTwelveLines() throws {
        let text = (1...3000).map { "line \($0)" }.joined(separator: "\n") + "\n"
        XCTAssertGreaterThan(text.utf8.count, 3 * XrayShellTail.maxBytes)
        let path = try write("big.output", text)
        XCTAssertEqual(XrayShellTail.bytes(path)?.count, XrayShellTail.maxBytes, "bytes read: the bound, not the file")
        let shown = try XCTUnwrap(XrayShellTail.read(path))
        let lines = shown.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, XrayShellTail.maxLines)
        XCTAssertEqual(lines.last, "line 3000")
        XCTAssertEqual(lines.first, "line 2989")
        let small = try write("small.output", "first\nsecond\n\n")
        XCTAssertEqual(XrayShellTail.read(small), "first\nsecond", "a whole small file keeps its first line; trailing blanks dropped")
        XCTAssertEqual(XrayShellTail.read(try write("empty.output", "")), "", "empty: the row says No output yet")
    }

    /// #2220: CRLF output reads line by line; a bare "\r" still redraws. Mutant 2220-tail-crlf (no trailing "\r" drop) fails
    /// the CRLF line (blank lines).
    func testTailReadsCRLFLinesAndStillTakesTheLastRedraw() throws {
        XCTAssertEqual(XrayShellTail.read(try write("crlf.output", "one\r\ntwo\r\n")), "one\ntwo")
        XCTAssertEqual(XrayShellTail.read(try write("cr.output", "a\rb\n")), "b")
        XCTAssertEqual(XrayShellTail.read(try write("crcrlf.output", "a\rb\r\n")), "b")
        let big = String(repeating: "a", count: 3000) + "\r\n" + String(repeating: "b", count: 3000) + "\r\n" + String(repeating: "c", count: 3000) + "\r\n"
        let shown = try XCTUnwrap(XrayShellTail.read(try write("bigcrlf.output", big)))
        XCTAssertTrue(shown.hasPrefix("b"), "a CRLF file cut mid-line drops the cut first line (mutant 2220-tail-cutline)")
    }

    /// Mutant 2052-tail-csi (CSI kept) fails: colour and OSC title sequences, controls and a carriage return's overwritten
    /// text never reach the row; invalid UTF-8 decodes lossily.
    func testTailStripsEscapesAndControls() throws {
        let raw = "\u{1B}[31mred\u{1B}[0m\n\u{1B}]0;title\u{07}ok\tx\u{0}\n50%\r100%\n\u{1B}]8;;https://example.com\u{1B}\\link\u{1B}]8;;\u{1B}\\\n"
        let path = try write("esc.output", raw)
        XCTAssertEqual(XrayShellTail.read(path), "red\nokx\n100%\nlink")
        let u = tempDir().appendingPathComponent("bad.output")
        try Data([0x61, 0xFF, 0x62, 0x0A]).write(to: u)
        XCTAssertEqual(XrayShellTail.read(u.path), "a\u{FFFD}b")
    }

    /// Mutant 2052-tail-regular (both regular-file checks dropped) fails the device line (/dev/null would read as an empty
    /// output); a symbolic link, a FIFO, a directory and a missing file read as unavailable too.
    func testTailRefusesFIFOSymlinkDirectoryAndMissing() throws {
        let d = tempDir()
        let target = try write("real.output", "secret\n")
        let link = d.appendingPathComponent("link.output").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertTrue(XrayShellTail.read(link) == nil, "a symbolic link")
        let fifo = d.appendingPathComponent("fifo.output").path
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        XCTAssertTrue(XrayShellTail.bytes(fifo) == nil, "a FIFO: never opened to read")
        XCTAssertTrue(XrayShellTail.read(d.path) == nil, "a directory")
        XCTAssertTrue(XrayShellTail.bytes("/dev/null") == nil, "a device (read-only check, nothing written)")
        XCTAssertTrue(XrayShellTail.read(d.appendingPathComponent("gone.output").path) == nil, "missing")
        XCTAssertEqual(XrayShellTail.read(target), "secret", "the regular file itself reads")
    }
}
