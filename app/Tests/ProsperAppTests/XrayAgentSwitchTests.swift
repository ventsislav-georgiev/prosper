import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2053: the X-ray drawer's Agents tab switches Claude Code's own view: a click on a running subagent runs
/// `dch --view-agent <name> <id> --json` (Main: `main`) through the window model's seam, and the drawer says honestly
/// what came of it. Offscreen: no dch runs (the seam is a recorder), a hosted view is never shown.
@MainActor
final class XrayAgentSwitchTests: XCTestCase {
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

    /// "api": a running subagent with an id, a background one, a done one, a running one dch gave no id.
    static func session(agent: String? = "claude") -> AgentSession {
        var s = AgentSession(key: key, alias: "", activity: 0, state: .working, agents: 3)
        s.agent = agent
        s.subagents = [DchSubagent(state: "running", id: "a1", type: "worker-opus-medium", description: "Fix the parser", started: 9_000),
                       DchSubagent(state: "background", id: "a2", type: "worker-sonnet", description: "Watch CI", started: 9_500),
                       DchSubagent(state: "done", id: "a0", type: "Explore", description: "Look around", started: 8_000),
                       DchSubagent(state: "running", id: "", type: "Explore", description: "", started: 8_500)]
        return s
    }

    // MARK: The verb

    /// Red at TIP (no viewAgent). Mutant 2053-argv-json (the "--json" left out) fails the args line: exactly
    /// ["--view-agent", name, id, "--json"], and `main` for Main, with the session's socket dir and the 15 s bound.
    func testViewAgentRunsExactlyTheDocumentedArgvThroughTheSeam() async {
        let m = AgentWindowModel()
        let r = Recorder(#"{"name":"api","result":"switched","reason":"","detail":""}"#)
        m.viewAgentRun = r.run
        let got = await m.viewAgent(Self.key, id: "a1")
        XCTAssertEqual(got, .shown("a1"))
        r.answer = Data(#"{"name":"api","result":"already_main","reason":"","detail":""}"#.utf8)
        let back = await m.viewAgent(Self.key, id: nil)
        XCTAssertEqual(back, .shown("main"))
        XCTAssertEqual(r.args, [["--view-agent", "api", "a1", "--json"], ["--view-agent", "api", "main", "--json"]])
        XCTAssertEqual(r.envs.last?["DCH_SOCKET_DIR"], Self.dir)
        XCTAssertTrue(r.envs.last?["DCH_SESSION"] == nil, "never nested in a dch session")
        XCTAssertEqual(r.timeouts, [15, 15])
    }

    /// Mutant 2053-short-bound (the switch on islandTimeout) fails: dch's dialog wait alone is 5 s.
    func testTheSwitchBoundCoversDchsDialogDrive() {
        XCTAssertEqual(AgentWindowModel.viewAgentTimeout, 15)
        XCTAssertTrue(AgentWindowModel.viewAgentTimeout > DchCommand.islandTimeout)
        XCTAssertEqual(AgentWindowModel.viewAgentNoAnswer, "dch did not answer in 15 s")
    }

    /// One row per guard, so each guard's mutant (2053-guard-name-empty, -name-flag, -id-empty, -id-flag, -id-main)
    /// fails its own line: nothing dch would misread ever runs.
    func testGuardsNeverRunDch() async {
        let m = AgentWindowModel()
        let r = Recorder(#"{"result":"switched"}"#)
        m.viewAgentRun = r.run
        let emptyName = await m.viewAgent(AgentSessionKey(dir: Self.dir, name: ""), id: "a1")
        XCTAssertEqual(emptyName, .refused("not a session dch can name"), "empty name")
        let flagName = await m.viewAgent(AgentSessionKey(dir: Self.dir, name: "-k"), id: nil)
        XCTAssertEqual(flagName, .refused("not a session dch can name"), "flag-like name")
        let emptyId = await m.viewAgent(Self.key, id: "")
        XCTAssertEqual(emptyId, .refused("not an agent dch can name"), "empty id")
        let flagId = await m.viewAgent(Self.key, id: "--send")
        XCTAssertEqual(flagId, .refused("not an agent dch can name"), "flag-like id")
        let mainId = await m.viewAgent(Self.key, id: "main")
        XCTAssertEqual(mainId, .refused("not an agent dch can name"), "an id that reads as main")
        XCTAssertEqual(r.args.count, 0, "no dch ran")
    }

    /// dch's answer read honestly. Mutants 2053-busy-as-refused (the busy case dropped), 2053-any-result-shown (every
    /// result read as switched) and 2053-noanswer-as-refused fail their lines.
    func testResultMapping() {
        func map(_ s: String?, _ t: String = "a1") -> XrayAgentView {
            AgentWindowModel.viewAgentResult(s.map { Data($0.utf8) }, target: t)
        }
        XCTAssertEqual(map(#"{"name":"api","result":"switched","reason":"","detail":""}"#), .shown("a1"), "ok")
        XCTAssertEqual(map(#"{"name":"api","result":"already_main","reason":"","detail":""}"#, "main"), .shown("main"))
        XCTAssertEqual(map(#"{"name":"api","result":"refused","reason":"busy","detail":"Claude is mid-turn; try when idle"}"#), .busy)
        XCTAssertEqual(map(#"{"name":"api","result":"refused","reason":"timeout","detail":"no /tasks dialog seen"}"#),
                       .refused("no /tasks dialog seen"), "dch's own timeout is a refusal with its detail")
        XCTAssertEqual(map(#"{"name":"api","result":"refused","reason":"not_listed","detail":""}"#), .refused("not_listed"))
        XCTAssertEqual(map(#"{"name":"api","result":"refused","reason":"","detail":""}"#), .refused("dch could not switch"))
        XCTAssertEqual(map(#"{"name":"api","result":"refused","reason":"ambiguous","detail":"two rows; view moved to main"}"#),
                       .refused("two rows; view moved to main", main: true))
        XCTAssertEqual(map(nil), .unanswered, "no answer in the bound")
        XCTAssertEqual(map("api: switched"), .refused("unexpected answer from dch"))
        XCTAssertEqual(map(#"{"name":"api","result":"already_main"}"#, "a1"), .refused("unexpected answer from dch"))
    }

    // MARK: The drawer's state

    /// Mutant 2053-unanswered-keeps-shown (the reset of `shown` dropped) fails the unanswered line; 2053-begin-twice
    /// (begin's guard dropped) fails the second begin.
    func testSwitchStateIsHonest() {
        var s = XrayAgentSwitch()
        XCTAssertTrue(s.shown == nil, "not known until Prosper switches it")
        XCTAssertTrue(s.begin("a1"))
        XCTAssertEqual(s.pending, "a1")
        XCTAssertFalse(s.begin("main"), "one switch at a time")
        s.finish(.shown("a1"))
        XCTAssertEqual(s.shown, "a1")
        XCTAssertTrue(s.line == nil && s.pending == nil)
        XCTAssertTrue(s.begin("main"))
        s.finish(.busy)
        XCTAssertEqual(s.line, "Claude is busy: try when it is idle")
        XCTAssertEqual(s.shown, "a1", "busy: nothing typed, the view stays")
        XCTAssertEqual(s.last, "main")
        XCTAssertTrue(s.begin("main"))
        s.finish(.refused("not_listed"))
        XCTAssertEqual(s.line, "Couldn't switch: not_listed")
        XCTAssertEqual(s.shown, "a1")
        XCTAssertTrue(s.begin("a1"))
        s.finish(.refused("timeout; view moved to main", main: true))
        XCTAssertEqual(s.shown, "main", "dch said where the view went")
        XCTAssertTrue(s.begin("a1"))
        s.finish(.unanswered)
        XCTAssertEqual(s.line, "dch did not answer in 15 s")
        XCTAssertTrue(s.shown == nil, "no answer: the view is not known, never a false final")
        s.finish(.shown("a1"))
        XCTAssertTrue(s.shown == nil, "a late answer with nothing in flight changes nothing")
    }

    // MARK: The rows

    /// Mutants 2053-viewable-any-state (the running check dropped), 2053-viewable-no-id (the id check dropped) and
    /// 2053-codex-switchable (the Codex check dropped) fail here: only a running subagent with an id is clickable, with
    /// "Show <description>"; Main is offered while there are rows; a Codex or unknown list has none.
    func testClickabilityByStateAndSession() {
        let a = XrayBottomAgents(Self.session(), now: 10_000)
        XCTAssertEqual(a.lines?.map(\.title), ["worker-sonnet", "worker-opus-medium", "Explore"])
        XCTAssertEqual(a.lines?.map { $0.agent?.axLabel }, [nil, "Show Fix the parser", nil], "background and no-id rows: plain")
        XCTAssertEqual(a.lines?.compactMap(\.agent).first, XrayAgentRef(key: Self.key, id: "a1", name: "Fix the parser"))
        XCTAssertEqual(a.main?.agent?.axLabel, "Show Main")
        XCTAssertEqual(a.main?.agent?.target, "main")
        let codex = XrayBottomAgents(Self.session(agent: "codex"), now: 10_000)
        XCTAssertEqual(codex.lines?.compactMap(\.agent).count, 0, "Codex: no switching")
        XCTAssertTrue(codex.main == nil)
        var none = Self.session()
        none.subagents = []
        XCTAssertTrue(XrayBottomAgents(none, now: 10_000).main == nil, "no rows: no Main")
        none.subagents = nil
        XCTAssertTrue(XrayBottomAgents(none, now: 10_000).main == nil, "unknown: no Main")
        XCTAssertTrue(XrayBottomAgents(nil, now: 10_000).main == nil)
        // lines alike (a background row is never clickable), Main differs: mutant 2053-eq-no-main fails here
        var bgClaude = Self.session(), bgCodex = Self.session(agent: "codex")
        bgClaude.subagents = [DchSubagent(state: "background", id: "a2", type: "worker-sonnet", description: "Watch CI", started: 9_500)]
        bgCodex.subagents = bgClaude.subagents
        let (x, y) = (XrayBottomAgents(bgClaude, now: 10_000), XrayBottomAgents(bgCodex, now: 10_000))
        XCTAssertEqual(x.lines, y.lines)
        XCTAssertFalse(x == y, "the Main row is part of the list's equality")
    }

    /// Remote, ended and History targets reach no session, so no rows and no switching (XrayBottomLists.session).
    func testOnlyALiveLocalSessionSwitches() {
        let all = [Self.session()]
        XCTAssertTrue(XrayBottomLists.session(all, XrayTarget(name: "host:api", dir: nil)) == nil, "remote")
        XCTAssertTrue(XrayBottomLists.session(all, XrayTarget(name: "api", dir: Self.dir, record: true)) == nil, "History")
        XCTAssertTrue(XrayBottomLists.session(all, XrayTarget(name: "old", dir: Self.dir)) == nil, "ended")
    }

    /// The panel's viewAgent is what a row's click reaches; a closed drawer runs nothing.
    func testTheOpenerSwitchesThroughThePanel() async {
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: Self.dir), tab: .tasks)
        var got: [String] = []
        p.viewAgent = { key, id in got.append("\(key.name) \(id ?? "main")"); return .shown(id ?? "main") }
        let a = await XrayBottomOpener(panel: p).view(Self.key, "a1")
        let b = await XrayBottomOpener(panel: p).view(Self.key, nil)
        XCTAssertEqual(a, .shown("a1"))
        XCTAssertEqual(b, .shown("main"))
        XCTAssertEqual(got, ["api a1", "api main"])
        let closed = await XrayBottomOpener(panel: nil).view(Self.key, "a1")
        XCTAssertEqual(closed, .refused("the drawer closed"))
    }

    /// The panel's switch model runs one switch at a time and lands the answer in its state.
    func testSwitchModelRunsOnceAndLandsTheAnswer() async {
        let sw = XrayAgentSwitchModel()
        var runs = 0
        let gate = AsyncStream<Void>.makeStream()
        sw.run("a1") { runs += 1; for await _ in gate.stream { break }; return .busy }
        sw.run("main") { runs += 1; return .shown("main") }
        XCTAssertEqual(sw.state.pending, "a1")
        gate.continuation.yield()
        for _ in 0..<200 where sw.state.pending != nil { await Task.yield() }
        XCTAssertEqual(runs, 1, "the second click while one runs did nothing")
        XCTAssertEqual(sw.state.line, XrayAgentSwitch.busy)
        gate.continuation.finish()
    }

    /// Hosting the rows (Main and the subagents) shows no window and runs no dch; an AX client reads the
    /// "Show <description>" buttons.
    func testHostedRowsShowNoWindowAndReadTheirLabels() {
        let visible = NSApplication.shared.windows.filter(\.isVisible).count
        let a = XrayBottomAgents(Self.session(), now: 10_000)
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: Self.dir), tab: .tasks)
        var ran = 0
        p.viewAgent = { _, _ in ran += 1; return .busy }
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "cpu", lines: a.lines, empty: "", unknown: "", lead: a.main)
            .environment(\.xrayBottomOpen, XrayBottomOpener(panel: p)), CGSize(width: 480, height: 240))
        defer { win.contentView = nil; win.close() }
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads("Show Fix the parser") } }
        XCTAssertTrue(tree.contains { $0.reads("Show Fix the parser") })
        XCTAssertTrue(tree.contains { $0.reads("Show Main") })
        XCTAssertFalse(tree.contains { $0.reads("Show Watch CI") }, "a background row is not a switch")
        XCTAssertEqual(NSApplication.shared.windows.filter(\.isVisible).count, visible)
        XCTAssertEqual(ran, 0)
    }
}
