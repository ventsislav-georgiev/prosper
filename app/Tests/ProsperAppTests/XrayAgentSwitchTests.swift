import AppKit
@testable import ProsperEngineKernel
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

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

    /// #3298: a session of this Mac named as another Mac's is switched here.
    func testASwitchInANameWithAColonStaysOnThisMac() async {
        let m = AgentWindowModel(), r = Recorder(nil)
        m.viewAgentRun = r.run
        for name in ["mini:api", "api"] { _ = await m.viewAgent(AgentSessionKey(dir: Self.dir, name: name), id: "a1") }
        XCTAssertEqual(r.envs.map { $0["DCH_NO_REMOTE"] }, ["1", ProcessInfo.processInfo.environment["DCH_NO_REMOTE"]])
    }

    /// Mutant 2053-short-bound (the switch on islandTimeout) fails: dch's dialog wait alone is 5 s.
    func testTheSwitchBoundCoversDchsDialogDrive() {
        XCTAssertEqual(AgentWindowModel.viewAgentTimeout, 15)
        XCTAssertTrue(AgentWindowModel.viewAgentTimeout > DchCommand.islandTimeout)
        XCTAssertEqual(AgentWindowModel.viewAgentNoAnswer, "dch did not answer in 15 s")
    }

    /// #2222: red at TIP (no dchViewAgentCap). dch 1.232.0 ends --view-agent itself by 12 s, its close rule inside, so
    /// Prosper's bound sits above it and never kills dch mid-drive. Mutant 2222-bound-at-cap (viewAgentTimeout = 12) fails
    /// the `>` line.
    func testTheSwitchBoundSitsAboveDchsOwnCap() {
        XCTAssertEqual(AgentWindowModel.dchViewAgentCap, 12)
        XCTAssertTrue(AgentWindowModel.viewAgentTimeout > AgentWindowModel.dchViewAgentCap)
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
        // #2222: dch 1.232.0's answer to the first SIGTERM is a refusal like any other (mutant 2222-interrupted-unanswered)
        XCTAssertEqual(map(#"{"name":"api","result":"refused","reason":"interrupted","detail":""}"#), .refused("interrupted"))
        XCTAssertEqual(map(#"{"name":"api","result":"refused","reason":"interrupted","detail":"view moved to main"}"#),
                       .refused("view moved to main", main: true))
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
        XCTAssertEqual(s.line, "Claude is busy: switches when the turn ends", "#2318: never the dead end")
        XCTAssertTrue(s.queued == nil, "no key named: nothing to queue on")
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
        XCTAssertEqual(a.lines?.map(\.title), ["Explore", "worker-opus-medium", "worker-sonnet"])   // #2418: oldest started first
        XCTAssertEqual(a.lines?.map { $0.agent?.axLabel }, [nil, "Show Fix the parser", nil], "background and no-id rows: plain")
        XCTAssertEqual(a.lines?.compactMap(\.agent).first, XrayAgentRef(key: Self.key, id: "a1", name: "Fix the parser", busy: true))
        XCTAssertEqual(a.main?.agent?.axLabel, "Show Main")
        XCTAssertEqual(a.main?.agent?.target, "main")
        let codex = XrayBottomAgents(Self.session(agent: "codex"), now: 10_000)
        XCTAssertEqual(codex.lines?.compactMap(\.agent).count, 0, "Codex: no switching")
        XCTAssertTrue(codex.main == nil)
        var none = Self.session()
        none.subagents = []
        // #2222: no rows and no `viewing`: Main only while Prosper's own last switch left a subagent shown
        XCTAssertEqual(XrayBottomAgents(none, now: 10_000).main?.agent?.whenAway, true, "no rows: Main only after a switch away")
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
        // #2396: Claude vs Codex also differ in `mainSlot`; two Claude lists alike but for Main (dch says the view is Main,
        // so none is offered) keep mutant 2053-eq-no-main red
        var onMain = bgClaude
        onMain.viewing = "main"
        let z = XrayBottomAgents(onMain, now: 10_000)
        XCTAssertTrue(x.main != nil && z.main == nil && x.mainSlot == z.mainSlot, "control: only Main differs")
        XCTAssertEqual(x.lines, z.lines)
        XCTAssertFalse(x == z, "the Main row is part of the list's equality (same slot)")
    }

    // MARK: #2221 run_in_background, #2222 viewing

    /// #2221: red at TIP (no runInBackground). A JSON true or false only; absent or any other type is nil (unknown).
    /// Mutant 2221-rib-any-number (the CFBoolean check dropped) fails the `1` line.
    func testRunInBackgroundParse() throws {
        let json = #"[{"state":"running","id":"t","run_in_background":true},{"state":"running","id":"f","run_in_background":false},"#
            + #"{"state":"running","id":"a"},{"state":"running","id":"n","run_in_background":1},"#
            + #"{"state":"running","id":"s","run_in_background":"true"},{"state":"running","id":"z","run_in_background":null}]"#
        let list = DchSubagent.list(try JSONSerialization.jsonObject(with: Data(json.utf8)))
        XCTAssertEqual(list?.count, 6)
        XCTAssertEqual(list?.first?.runInBackground, true)
        XCTAssertEqual(list?.dropFirst().first?.runInBackground, false)
        XCTAssertTrue(list?.dropFirst(2).first?.runInBackground == nil, "absent: unknown")
        XCTAssertTrue(list?.dropFirst(3).first?.runInBackground == nil, "a number is not a bool")
        XCTAssertTrue(list?.dropFirst(4).first?.runInBackground == nil, "a string is not a bool")
        XCTAssertTrue(list?.last?.runInBackground == nil, "null is not a bool")
    }

    /// #2221: red at TIP (the foreground row clickable). A running subagent dch says ran in the foreground is plain (no
    /// click, no "Show"); a backgrounded one and an unknown one (older dch) stay clickable. Mutant 2221-viewable-ignores-rib
    /// (the `!= false` check dropped) fails the false line; 2221-viewable-needs-true (`== true`) fails the absent line.
    func testForegroundSubagentIsPlain() {
        var s = Self.session()
        s.subagents = [DchSubagent(state: "running", id: "f1", type: "Explore", description: "Foreground", started: 9_300, runInBackground: false),
                       DchSubagent(state: "running", id: "b1", type: "Explore", description: "Backgrounded", started: 9_200, runInBackground: true),
                       DchSubagent(state: "running", id: "u1", type: "Explore", description: "Unknown", started: 9_100)]
        let a = XrayBottomAgents(s, now: 10_000)
        XCTAssertEqual(a.lines?.map(\.detail), ["Unknown", "Backgrounded", "Foreground"])   // #2418: oldest started first
        XCTAssertEqual(a.lines?.map { $0.agent?.axLabel }, ["Show Unknown", "Show Backgrounded", nil])
        XCTAssertFalse(XrayBottomAgents.viewable(DchSubagent(state: "running", id: "f1", runInBackground: false)))
        XCTAssertTrue(XrayBottomAgents.viewable(DchSubagent(state: "running", id: "u1")))
        // only foreground rows and no `viewing`: Main only after Prosper switched away
        s.subagents = [DchSubagent(state: "running", id: "f1", type: "Explore", description: "Foreground", started: 9_300, runInBackground: false)]
        XCTAssertEqual(XrayBottomAgents(s, now: 10_000).main?.agent?.whenAway, true)
    }

    /// #2222: red at TIP (no DchListRow.viewing). A non-empty string of at most 64 characters OutsideText leaves whole;
    /// anything else nil. Mutants 2222-viewing-no-cap, 2222-viewing-unsafe and 2222-viewing-empty fail their lines.
    func testViewingParse() {
        XCTAssertEqual(DchListRow.viewing("a1b2c3"), "a1b2c3")
        XCTAssertEqual(DchListRow.viewing("main"), "main")
        XCTAssertEqual(DchListRow.viewing(String(repeating: "a", count: 64))?.count, 64)
        XCTAssertTrue(DchListRow.viewing(String(repeating: "a", count: 65)) == nil, "over 64 characters")
        XCTAssertTrue(DchListRow.viewing("a\u{7}1") == nil, "a control character")
        XCTAssertTrue(DchListRow.viewing("a\u{202E}1") == nil, "a format character")
        XCTAssertTrue(DchListRow.viewing("") == nil, "empty")
        XCTAssertTrue(DchListRow.viewing(7) == nil, "not a string")
        XCTAssertTrue(DchListRow.viewing(nil) == nil, "absent")
        let rows = DchCommand.parseListJSON(Data(#"[{"name":"api","alias":"","viewing":"a1"},{"name":"old","alias":""}]"#.utf8))
        XCTAssertEqual(rows.first?.viewing, "a1")
        XCTAssertTrue(rows.last?.viewing == nil, "an older dch: unknown")
    }

    /// #2222: red at TIP (no view(_:)). dch's `viewing`, when it says, marks the view over Prosper's last switch; absent,
    /// the last switch as before (the unanswered reset stays: testSwitchStateIsHonest). Mutant 2222-eye-last-switch-first
    /// (`shown ?? viewing`) fails the second line; the rows carry the session's viewing (2222-ref-no-viewing).
    func testTheEyeFollowsViewingOverTheLastSwitch() {
        var st = XrayAgentSwitch()
        XCTAssertTrue(st.begin("a1"))
        st.finish(.shown("a1"))
        XCTAssertEqual(st.view(nil), "a1", "dch did not say: Prosper's last switch")
        XCTAssertEqual(st.view("main"), "main", "dch says main: the eye moves to Main")
        XCTAssertEqual(XrayAgentSwitch().view("a2"), "a2", "known without a switch from Prosper")
        var s = Self.session()
        s.viewing = "a1"
        let a = XrayBottomAgents(s, now: 10_000)
        XCTAssertEqual(a.lines?.compactMap(\.agent).first?.viewing, "a1")
        XCTAssertEqual(a.main?.agent?.viewing, "a1")
    }

    /// #2233: red at TIP (view was `viewing ?? shown`, so the stale "a1" won). Right after a switch lands, dch's old
    /// `viewing` does not hold the eye; once dch reports a different value the eye follows dch again. Mutants
    /// 2233-no-hold (`held &&` dropped to false), 2233-hold-always (`viewing == seen` to true), 2233-begin-no-seen
    /// (begin drops `viewing`) and 2233-refused-holds (finish sets held for any answer) fail their lines.
    func testTheEyeMarksAFreshSwitchUntilDchMoves() {
        var st = XrayAgentSwitch()
        XCTAssertTrue(st.begin("a2", viewing: "a1"))
        XCTAssertEqual(st.view("a1"), "a1", "in flight: dch's view stands")
        st.finish(.shown("a2"))
        XCTAssertEqual(st.view("a1"), "a2", "the lag: dch still says a1, the eye is on the switch")
        XCTAssertEqual(st.view("a2"), "a2", "dch caught up")
        XCTAssertEqual(st.view("main"), "main", "hand-back: dch reports a new value, the eye follows dch")
        var m = XrayAgentSwitch()
        XCTAssertTrue(m.begin("a2", viewing: "main"))
        m.finish(.shown("a2"))
        XCTAssertEqual(m.view("main"), "a2", "the lag from main")
        XCTAssertEqual(m.view(nil), "a2", "dch stops saying: the last switch")
        var r = XrayAgentSwitch()
        XCTAssertTrue(r.begin("a2", viewing: "a1"))
        r.finish(.refused("no such agent"))
        XCTAssertEqual(r.view("a1"), "a1", "refused: dch's view, unchanged")
        var b = XrayAgentSwitch()
        XCTAssertTrue(b.begin("a2", viewing: "a1"))
        b.finish(.busy)
        XCTAssertEqual(b.view("a1"), "a1", "busy: unchanged")
    }

    /// #2233: the row passes its session's `viewing` into the switch (2233-run-no-viewing fails it).
    func testSwitchModelRecordsTheViewingItBeganOn() async {
        let sw = XrayAgentSwitchModel()
        sw.run("a2", viewing: "a1") { .shown("a2") }
        XCTAssertEqual(sw.state.seen, "a1")
        for _ in 0..<200 where sw.state.pending != nil { await Task.yield() }
        XCTAssertEqual(sw.state.view("a1"), "a2")
    }

    /// #2233 round 2: red under round 1 (no saw; `held` never cleared, so view("a1") stayed "a2"). Once dch reports a
    /// value other than `seen` after a landed switch, `held` ends for good: the user's switch back to a1 inside Claude
    /// Code moves the eye to a1. Mutants 2233-saw-same-clears, 2233-saw-no-inflight, 2233-saw-not-held-writes and
    /// 2233-saw-keeps-held fail their lines.
    func testTheEyeFollowsDchBackOnceItMoved() {
        var st = XrayAgentSwitch()
        XCTAssertTrue(st.begin("a2", viewing: "a1"))
        st.finish(.shown("a2"))
        XCTAssertFalse(st.saw("a1"), "the lag: dch reports nothing new, nothing written")
        XCTAssertEqual(st.view("a1"), "a2", "the lag: the eye on the switch")
        XCTAssertTrue(st.saw("a2"), "dch caught up: held ends")
        XCTAssertFalse(st.held)
        XCTAssertFalse(st.saw("a2"), "the same value again writes nothing")
        XCTAssertFalse(st.saw("a1"), "back to seen: held already ended, nothing written")
        XCTAssertEqual(st.view("a1"), "a1", "the user switched back inside Claude Code: the eye follows dch")
        var r = XrayAgentSwitch()   // dch moves before the switch's answer lands
        XCTAssertTrue(r.begin("a2", viewing: "a1"))
        XCTAssertTrue(r.saw("a2"), "in flight: dch's new value becomes seen")
        XCTAssertEqual(r.seen, "a2")
        r.finish(.shown("a2"))
        XCTAssertTrue(r.saw("a1"), "after the landed switch, back to a1 ends held")
        XCTAssertEqual(r.view("a1"), "a1")
        var n = XrayAgentSwitch()   // no switch from Prosper: saw never writes
        XCTAssertFalse(n.saw("a1"))
        XCTAssertTrue(n == XrayAgentSwitch())
        var f = XrayAgentSwitch()   // a refused switch never holds
        XCTAssertTrue(f.begin("a2", viewing: "a1"))
        f.finish(.refused("no such agent"))
        let before = f
        XCTAssertFalse(f.saw("main"))
        XCTAssertTrue(f == before)
    }

    /// #2233 round 2: the model writes `state` (one publish) only when saw changes it; polls and redraws with the same
    /// `viewing` publish nothing (2233-model-always-writes fails the counts).
    func testSwitchModelSawPublishesOnlyOnChange() async {
        let sw = XrayAgentSwitchModel()
        var published = 0
        let sink = sw.objectWillChange.sink { _ in published += 1 }   // main actor
        defer { sink.cancel() }
        for _ in 0..<50 { sw.saw("a1") }
        XCTAssertEqual(published, 0, "no switch: nothing published")
        sw.run("a2", viewing: "a1") { .shown("a2") }
        for _ in 0..<200 where sw.state.pending != nil { await Task.yield() }
        XCTAssertTrue(sw.state.held)
        let landed = published
        for _ in 0..<50 { sw.saw("a1") }
        XCTAssertEqual(published, landed, "dch lags: the same value publishes nothing")
        XCTAssertEqual(sw.state.view("a1"), "a2")
        for _ in 0..<50 { sw.saw("a2") }
        XCTAssertEqual(published, landed + 1, "dch caught up: one publish, then none")
        sw.saw("a1")
        XCTAssertEqual(published, landed + 1, "back to seen: nothing published")
        XCTAssertEqual(sw.state.view("a1"), "a1", "the eye follows dch back")
    }

    /// #2222: red at TIP (Main followed any live row). The Main row in each case. Mutants 2222-main-no-viewable (the
    /// viewable term dropped), 2222-main-away-only-true (`away == true`), 2222-main-never-whenaway (whenAway false) and
    /// 2222-shows-always (shows' guard returns true) fail their lines.
    func testTheMainRowInEachCase() {
        var bg = Self.session()   // a background row only: nothing clickable
        bg.subagents = [DchSubagent(state: "background", id: "a2", type: "worker-sonnet", description: "Watch CI", started: 9_500)]
        var s = Self.session()   // a1 running, clickable
        s.viewing = "main"
        XCTAssertEqual(XrayBottomAgents(s, now: 10_000).main?.agent?.whenAway, false, "a clickable row: Main, whatever dch says")
        bg.viewing = "main"
        XCTAssertTrue(XrayBottomAgents(bg, now: 10_000).main == nil, "nothing clickable and dch says main: no Main")
        bg.viewing = "a2"
        XCTAssertEqual(XrayBottomAgents(bg, now: 10_000).main?.agent?.whenAway, false, "dch says a subagent shows: Main")
        bg.subagents = []
        XCTAssertEqual(XrayBottomAgents(bg, now: 10_000).main?.agent?.whenAway, false, "even with no rows left: the way back")
        bg.viewing = nil
        let away = XrayBottomAgents(bg, now: 10_000).main?.agent
        XCTAssertEqual(away?.whenAway, true, "dch did not say: Main as Prosper's own switch says")
        var st = XrayAgentSwitch()
        guard let away else { return XCTFail("no Main row") }
        XCTAssertFalse(st.shows(away), "nothing switched: no Main")
        XCTAssertTrue(st.begin("a2"))
        XCTAssertTrue(st.shows(away) == false, "a subagent switch in flight is not the Main row's")
        st.finish(.shown("a2"))
        XCTAssertTrue(st.shows(away), "Prosper switched to a subagent: Main")
        XCTAssertTrue(st.begin("main"))
        st.finish(.shown("main"))
        XCTAssertFalse(st.shows(away), "back on main: no Main")
        XCTAssertTrue(st.shows(XrayAgentRef(key: Self.key, id: nil, name: "Main")), "a plain Main row always shows")
        var codex = Self.session(agent: "codex")
        codex.viewing = "a1"
        XCTAssertTrue(XrayBottomAgents(codex, now: 10_000).main == nil, "Codex: no switching")
    }

    /// #2222: with no subagent rows left, the Main row stands above the empty line so the drawer can go back. Mutant
    /// 2222-empty-no-lead (the lead dropped from the empty branch) fails here. Offscreen, no dch.
    func testHostedMainRowStaysWithNoRows() {
        var s = Self.session()
        s.subagents = []
        s.viewing = "a1"
        let a = XrayBottomAgents(s, now: 10_000)
        let p = XrayPanelModel(target: XrayTarget(name: "api", dir: Self.dir), tab: .tasks)
        p.viewAgent = { _, _ in .busy }
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let (win, host) = AXTreeSupport.hosted(XrayBottomList(symbol: "cpu", lines: a.lines, empty: XrayBottomAgents.empty, unknown: "", lead: a.main)
            .environment(\.xrayBottomOpen, XrayBottomOpener(panel: p)), CGSize(width: 480, height: 240))
        defer { win.contentView = nil; win.close() }
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads("Show Main") } }
        XCTAssertTrue(tree.contains { $0.reads("Show Main") })
        XCTAssertTrue(tree.contains { $0.reads(XrayBottomAgents.empty) })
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

    // MARK: #2318 the busy click: a read-only live view, the switch queued for the turn's end

    static func ref(_ id: String?, busy: Bool, key: AgentSessionKey = key) -> XrayAgentRef {
        XrayAgentRef(key: key, id: id, name: id ?? "Main", busy: busy, transcript: id.flatMap { XrayAgentRef.transcript("/p/s1.jsonl", id: $0) })
    }

    /// Red at base (no XrayAgentRef.transcript). The path is the one dch --ls-json reads; a dch id or session file that
    /// could leave the session's folder builds none.
    func testSubagentTranscriptPathIsBuiltSafely() {
        let tp = "/Users/example/.claude/projects/-w/0f1e-ab_C.jsonl"
        XCTAssertEqual(XrayAgentRef.transcript(tp, id: "a1b2-c_3"), "/Users/example/.claude/projects/-w/0f1e-ab_C/subagents/agent-a1b2-c_3.jsonl")
        for id in ["", "../x", "a/b", "a.b", "a b", "é1", "a\0"] { XCTAssertTrue(XrayAgentRef.transcript(tp, id: id) == nil, id) }
        for p in [nil, "", "rel/s.jsonl", "/p/s.json", "/p/../s.jsonl", "/p/./s.jsonl", "/p//s.jsonl", "/p/s.x.jsonl", "/p/.jsonl"] {
            XCTAssertTrue(XrayAgentRef.transcript(p, id: "a1") == nil, p ?? "nil")
        }
        var s = Self.session()
        s.transcriptPath = tp
        let a = XrayBottomAgents(s, now: 10_000)
        XCTAssertEqual(a.lines?.compactMap(\.agent).first?.transcript, XrayAgentRef.transcript(tp, id: "a1"))
        XCTAssertEqual(a.lines?.compactMap(\.agent).first?.busy, true, "dch working: busy")
        XCTAssertTrue(a.main?.agent?.transcript == nil, "Main has no transcript of its own here")
        s.transcriptPath = nil
        XCTAssertTrue(XrayBottomAgents(s, now: 10_000).lines?.compactMap(\.agent).first?.transcript == nil)
        var idle = AgentSession(key: Self.key, alias: "", activity: 0, state: .idle, agents: 3)
        (idle.subagents, idle.agent) = (s.subagents, "claude")
        XCTAssertEqual(XrayBottomAgents(idle, now: 10_000).lines?.compactMap(\.agent).first?.busy, false)
    }

    /// Red at base: XrayAgentRow.run called sw.run (dch --view-agent) on every click, busy or not (old XrayPanel.swift
    /// `sw.run(ref.target, viewing: ref.viewing) { await open.view(key, id) }`), and the busy answer was the dead-end line.
    func testBusyClickOpensTheLiveViewAndTypesNoKeys() {
        let sw = XrayAgentSwitchModel()
        var dch = 0
        sw.click(Self.ref("a1", busy: true)) { dch += 1; return .shown("a1") }
        XCTAssertEqual(dch, 0, "the dch seam is never called on a busy click")
        XCTAssertEqual(sw.state.live, "a1")
        XCTAssertEqual(sw.state.queued, "a1")
        XCTAssertEqual(sw.state.line, XrayAgentSwitch.busy)
        XCTAssertTrue(sw.state.pending == nil, "nothing in flight")
    }

    /// The idle click still runs the switch as before, through the seam, once.
    func testIdleClickRunsTheSwitch() async {
        let sw = XrayAgentSwitchModel()
        var dch: [String] = []
        sw.click(Self.ref("a1", busy: false)) { dch.append("a1"); return .shown("a1") }
        for _ in 0..<200 where sw.state.pending != nil { await Task.yield() }
        XCTAssertEqual(dch, ["a1"])
        XCTAssertEqual(sw.state.shown, "a1")
        XCTAssertTrue(sw.state.live == nil && sw.state.queued == nil)
    }

    /// Red at base (no queue): the queued switch runs once when the session goes idle, and never after the user moved on
    /// (a second click on the row, a click on another row, an idle click, or the drawer on another session).
    func testQueuedSwitchFiresOnceOnIdleAndDropsWhenTheUserMovesOn() async {
        let sw = XrayAgentSwitchModel()
        var dch: [String] = []
        func go(_ t: String) -> @MainActor () async -> XrayAgentView { { dch.append(t); return .shown(t) } }
        func settle() async { for _ in 0..<200 where sw.state.pending != nil { await Task.yield() } }
        sw.click(Self.ref("a1", busy: true), go("a1"))
        sw.busyChanged(Self.ref("a1", busy: true), go("a1"))
        XCTAssertEqual(dch, [], "still busy")
        sw.busyChanged(Self.ref("a2", busy: false), go("a2"))
        XCTAssertEqual(dch, [], "another row's idle edge runs nothing")
        sw.busyChanged(Self.ref("a1", busy: false, key: AgentSessionKey(dir: Self.dir, name: "web")), go("a1"))
        // red with `guard pending == nil, queued == target else { return false }` in XrayAgentSwitch.idle (mutant
        // 2318-idle-any-session): the wrong session's edge ran the switch inside a Task, unseen without these checks
        XCTAssertEqual(sw.state.queued, "a1", "another session's idle edge leaves the switch queued")
        XCTAssertNil(sw.state.pending, "and starts no switch")
        await settle()
        XCTAssertEqual(dch, [], "the same id in another session runs nothing")
        sw.busyChanged(Self.ref("a1", busy: false), go("a1"))
        await settle()
        sw.busyChanged(Self.ref("a1", busy: false), go("a1"))
        await settle()
        XCTAssertEqual(dch, ["a1"], "fires once")
        XCTAssertEqual(sw.state.shown, "a1")
        XCTAssertTrue(sw.state.queued == nil && sw.state.live == nil, "the switch ran: the read-only view closes")

        // moved on: the same row again closes the view and drops the queue
        sw.click(Self.ref("a2", busy: true), go("a2"))
        sw.click(Self.ref("a2", busy: true), go("a2"))
        XCTAssertTrue(sw.state.queued == nil && sw.state.live == nil && sw.state.line == nil)
        sw.busyChanged(Self.ref("a2", busy: false), go("a2"))
        // moved on: another row takes the queue
        sw.click(Self.ref("a2", busy: true), go("a2"))
        sw.click(Self.ref(nil, busy: true), go("main"))
        XCTAssertEqual(sw.state.queued, "main")
        XCTAssertEqual(sw.state.live, "main", "Main's row has no transcript: no view drawn, the line says it waits")
        sw.busyChanged(Self.ref("a2", busy: false), go("a2"))
        await settle()
        XCTAssertEqual(dch, ["a1"], "a2 was dropped")
        // moved on: an idle click switches now and drops the queue
        sw.click(Self.ref("a2", busy: false), go("a2"))
        await settle()
        sw.busyChanged(Self.ref(nil, busy: false), go("main"))
        await settle()
        XCTAssertEqual(dch, ["a1", "a2"], "main was dropped by the idle click")
    }

    /// dch saw the turn first (Prosper's state still idle) or, dch #831, left its dialog for the turn's end: the same
    /// view and queue as a busy click. An unknown refusal stays a refusal (never a false final).
    func testDchBusyOrDialogOpenAnswerQueuesTheSwitch() async {
        XCTAssertEqual(AgentWindowModel.viewAgentResult(Data(#"{"name":"api","result":"refused","reason":"dialog_open","detail":"x"}"#.utf8), target: "a1"), .busy)
        XCTAssertEqual(AgentWindowModel.viewAgentResult(Data(#"{"name":"api","result":"refused","reason":"busy","detail":""}"#.utf8), target: "a1"), .busy)
        XCTAssertEqual(AgentWindowModel.viewAgentResult(Data(#"{"name":"api","result":"refused","reason":"new_code","detail":""}"#.utf8), target: "a1"), .refused("new_code"))
        XCTAssertEqual(AgentWindowModel.viewAgentResult(Data(#"{"name":"api","result":"refused","reason":"unverified","detail":"Claude Code 2.1.400 is not 2.1.332, the version --view-agent was verified on; no key sent"}"#.utf8), target: "a1"), .refused(AgentWindowModel.viewAgentUnverified))
        let sw = XrayAgentSwitchModel()
        var runs = 0
        sw.click(Self.ref("a1", busy: false)) { runs += 1; return .busy }
        for _ in 0..<200 where sw.state.pending != nil { await Task.yield() }
        XCTAssertEqual(sw.state.live, "a1")
        XCTAssertEqual(sw.state.queued, "a1")
        XCTAssertEqual(sw.state.line, XrayAgentSwitch.busy)
        sw.busyChanged(Self.ref("a1", busy: false)) { runs += 1; return .shown("a1") }
        for _ in 0..<200 where sw.state.pending != nil { await Task.yield() }
        XCTAssertEqual(runs, 2, "the queued switch ran at the next idle edge")
    }

    // MARK: #2385 dch 1.275.0 switches mid-turn

    /// The busy session "api" on a master of `version`, as the Agents list builds its refs.
    static func refs(_ version: String) -> (sub: XrayAgentRef?, main: XrayAgentRef?) {
        var s = session()
        s.version = version
        let a = XrayBottomAgents(s, now: 10_000)
        return (a.lines?.compactMap(\.agent).first, a.main?.agent)
    }

    /// Red at base (no switchesBusy). Mutants 2385-gate-dropped (the version check in click gone), 2385-threshold
    /// (busySwitchDch 1.276.0) and 2385-unknown-new (an empty version read as new) fail their lines: only a master at or
    /// above 1.275.0 switches a busy row at once, the subagent row and Main alike.
    func testBusyRowsSwitchNowOnlyFromDch1275() {
        XCTAssertEqual(XrayAgentRef.busySwitchDch, [1, 275, 0])
        for v in ["1.275.0", "1.275.1", "1.300.0", "2.0.0", "1.275.0-rc1"] {
            let r = Self.refs(v)
            XCTAssertTrue(r.sub?.busy == true && r.sub?.switchesBusy == true, v)
            XCTAssertTrue(r.main?.busy == true && r.main?.switchesBusy == true, "Main too: \(v)")
        }
        for v in ["1.274.0", "1.274.99", "1.99.0", "", "dch", "0.0.0"] {
            let r = Self.refs(v)
            XCTAssertTrue(r.sub?.switchesBusy == false, "holds: \(v)")
            XCTAssertTrue(r.main?.switchesBusy == false, "Main holds: \(v)")
        }
    }

    /// 1.275.0: a busy click runs dch at once, as an idle click (no read-only view, no queue); Main the same.
    func testBusyClickOnDch1275SwitchesAtOnce() async {
        let sw = XrayAgentSwitchModel()
        var dch: [String] = []
        func settle() async { for _ in 0..<200 where sw.state.pending != nil { await Task.yield() } }
        let r = Self.refs("1.275.0")
        guard let sub = r.sub, let main = r.main else { return XCTFail("rows") }
        sw.click(sub) { dch.append("a1"); return .shown("a1") }
        XCTAssertEqual(sw.state.pending, "a1", "the switch runs now")
        XCTAssertTrue(sw.state.queued == nil && sw.state.live == nil && sw.state.line == nil, "nothing queued")
        await settle()
        XCTAssertEqual(dch, ["a1"])
        XCTAssertEqual(sw.state.shown, "a1")
        sw.click(main) { dch.append("main"); return .shown("main") }
        await settle()
        XCTAssertEqual(dch, ["a1", "main"], "Main switches at once too")
        XCTAssertEqual(sw.state.shown, "main")
        sw.busyChanged(XrayAgentRef(key: Self.key, id: "a1", name: "a1", switchesBusy: true)) { dch.append("again"); return .shown("a1") }
        await settle()
        XCTAssertEqual(dch, ["a1", "main"], "the turn's end runs nothing: nothing was queued")
    }

    /// 1.274.0 and an unknown version: today's #2318 hold (the read-only view, the switch queued, dch never called).
    func testBusyClickBelowDch1275OrUnknownHolds() {
        for v in ["1.274.0", ""] {
            let sw = XrayAgentSwitchModel()
            var dch = 0
            guard let sub = Self.refs(v).sub, let main = Self.refs(v).main else { return XCTFail("rows \(v)") }
            sw.click(sub) { dch += 1; return .shown("a1") }
            XCTAssertEqual(dch, 0, v)
            XCTAssertTrue(sw.state.pending == nil, v)
            XCTAssertEqual(sw.state.live, "a1", v)
            XCTAssertEqual(sw.state.queued, "a1", v)
            XCTAssertEqual(sw.state.line, XrayAgentSwitch.busy, v)
            sw.click(main) { dch += 1; return .shown("main") }
            XCTAssertEqual(dch, 0, "Main holds: \(v)")
            XCTAssertEqual(sw.state.queued, "main", v)
        }
    }

    /// An idle click on a new master is the plain switch; a busy answer from it (it can still say busy, mutant
    /// 2385-busy-answer-refused) queues the switch for the turn's end as before.
    func testNewMasterIdleClickAndBusyAnswer() async {
        let sw = XrayAgentSwitchModel()
        var runs = 0
        func settle() async { for _ in 0..<200 where sw.state.pending != nil { await Task.yield() } }
        let idle = XrayAgentRef(key: Self.key, id: "a1", name: "a1", busy: false, switchesBusy: true)
        sw.click(idle) { runs += 1; return .shown("a1") }
        await settle()
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(sw.state.shown, "a1")
        guard let busy = Self.refs("1.275.0").main else { return XCTFail("Main") }
        sw.click(busy) { runs += 1; return .busy }
        await settle()
        XCTAssertEqual(runs, 2, "ran at once")
        XCTAssertEqual(sw.state.queued, "main")
        XCTAssertEqual(sw.state.line, XrayAgentSwitch.busy)
        sw.busyChanged(XrayAgentRef(key: Self.key, id: nil, name: "Main", busy: false, switchesBusy: true)) { runs += 1; return .shown("main") }
        await settle()
        XCTAssertEqual(runs, 3, "the queued switch ran at the turn's end")
        XCTAssertEqual(sw.state.shown, "main")
    }

    /// dch 1.275.0's Main-row refusals: `timeout`, the detail ending in the focus outcome. The line under the row keeps
    /// the reason and the outcome and drops dch's debug figures (mutant 2385-figures-kept fails the exact lines).
    func testTimeoutDetailReadsAsALine() {
        func line(_ detail: String) -> String? {
            var s = XrayAgentSwitch()
            _ = s.begin("main")
            let json = try? JSONSerialization.data(withJSONObject: ["name": "api", "result": "refused", "reason": "timeout", "detail": detail])
            s.finish(AgentWindowModel.viewAgentResult(json, target: "main"))
            return s.line
        }
        XCTAssertEqual(line("Down did not focus the panel's rows (focus read as 1, row 0); focus back on the composer"),
                       "Couldn't switch: Down did not focus the panel's rows; focus back on the composer")
        XCTAssertEqual(line("Down did not move the focus off the composer (focus read as 0, row -1); the focus may not be on the composer"),
                       "Couldn't switch: Down did not move the focus off the composer; the focus may not be on the composer")
        XCTAssertEqual(line("no /tasks dialog seen"), "Couldn't switch: no /tasks dialog seen", "other details as is")
        XCTAssertEqual(AgentWindowModel.viewAgentDetail("a (focus read as 1"), "a (focus read as 1", "unclosed: as is")
        XCTAssertEqual(AgentWindowModel.viewAgentDetail("x (focus read as 2, row 3)"), "x")
    }

    /// #2387: dch's dialog_open detail suffix (both forms) is said in words, after the #2385 figures strip. Mutants
    /// 2387-suffix-kept, 2387-esc-form-missed, 2387-strip-before-figures, 2387-reason-not-busy, 2387-note-dropped fail rows.
    func testDialogOpenDetailSuffixReadsAsWords() {
        let note = AgentWindowModel.viewAgentDialogNote
        func map(_ reason: String, _ detail: String) -> XrayAgentView {
            let json = try? JSONSerialization.data(withJSONObject: ["name": "api", "result": "refused", "reason": reason, "detail": detail])
            return AgentWindowModel.viewAgentResult(json, target: "a1")
        }
        XCTAssertEqual(map("timeout", "no /tasks dialog seen; dialog_open"), .refused("no /tasks dialog seen; " + note))
        XCTAssertEqual(map("not_listed", "a1 is not listed; dialog_open"), .refused("a1 is not listed; " + note))
        XCTAssertEqual(map("not_listed", "a1 is not listed; dialog_open (Esc not verified on Ghostty)"), .refused("a1 is not listed; " + note))
        XCTAssertEqual(map("timeout", "dialog_open (Esc not verified on Ghostty)"), .refused(note), "the Esc form alone")
        XCTAssertEqual(map("timeout", "No focus (focus read as 1, row 0); focus back on the composer; dialog_open"),
                       .refused("No focus; focus back on the composer; " + note), "figures and suffix")
        XCTAssertEqual(map("timeout", "no /tasks dialog seen"), .refused("no /tasks dialog seen"), "no suffix: as is")
        XCTAssertEqual(map("timeout", "the dialog_open flag was set"), .refused("the dialog_open flag was set"), "mid-text token stays")
        XCTAssertEqual(map("timeout", "undialog_open"), .refused("undialog_open"), "not a word of its own")
        XCTAssertEqual(map("ambiguous", "two rows; view moved to main; dialog_open"), .refused("two rows; view moved to main; " + note, main: true))
        XCTAssertEqual(map("dialog_open", "x; dialog_open"), .busy, "the reason form stays busy")
        let long = map("timeout", String(repeating: "w", count: 300) + "; dialog_open")
        if case .refused(let t, _) = long { XCTAssertLessThanOrEqual(t.count, 100); XCTAssertTrue(t.hasSuffix(note)) } else { XCTFail("refused") }
    }

    /// Red at base (no XrayAgentTail): prompt, answers and tool calls as one line each; tool results and thinking left out.
    func testTailShowsMessagesAndToolCalls() throws {
        let f = tempDir().appendingPathComponent("agent-a1.jsonl")
        try Data(Self.lines.joined().utf8).write(to: f)
        XCTAssertEqual(XrayAgentTail.read(f.path)?.lines, ["› Fix the parser", "Reading it first.", "→ Read: /w/p.swift", "→ Bash: Run the tests", "✗ exit 1"])
        XCTAssertTrue(XrayAgentTail.read(f.deletingLastPathComponent().appendingPathComponent("none.jsonl").path) == nil, "unavailable")
        XCTAssertTrue(XrayAgentTail.read(f.deletingLastPathComponent().path) == nil, "a directory is never read")
    }

    /// The tail is bounded: a file past maxBytes is read from its end only, whole lines.
    func testTailReadsOnlyTheEnd() throws {
        let f = tempDir().appendingPathComponent("agent-a1.jsonl")
        let filler = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"old"}]}}"# + "\n"
        let body = String(repeating: filler, count: XrayAgentTail.maxBytes / filler.utf8.count + 50) + Self.lines[1]
        try Data(body.utf8).write(to: f)
        let got = try XCTUnwrap(XrayAgentTail.read(f.path)?.lines)
        XCTAssertEqual(got.count, XrayAgentTail.maxLines)
        XCTAssertEqual(got.suffix(2), ["Reading it first.", "→ Read: /w/p.swift"])
        XCTAssertEqual(got.first, "old")
    }

    /// #2318 h1, red at 8b326a26 on `else if b.count == maxBytes { return [] }`: the final record is longer than maxBytes
    /// (a big tool result, stored twice): no newline in the tail. The file has records: never "No messages yet".
    func testTailOfOneOverLongRecordIsNotEmpty() throws {
        let f = tempDir().appendingPathComponent("agent-a1.jsonl")
        try Data((Self.lines[0] + Self.result(XrayAgentTail.maxBytes + 10)).utf8).write(to: f)
        let r = XrayAgentTail.read(f.path)
        XCTAssertEqual(r, XrayAgentTail.Tail(lines: [], records: true))
        XCTAssertEqual(XrayAgentTail.shown(r, before: nil), [XrayAgentTail.hidden], "nothing on screen: says the output is not shown")
    }

    /// #2318 h1, red at 8b326a26 on `return Array(out.suffix(maxLines))` (an empty list, shown as "No messages yet"): only
    /// records the view leaves out (a tool result that is not an error, thinking).
    func testTailOfOnlyUnshownRecordsIsNotNoMessages() throws {
        let f = tempDir().appendingPathComponent("agent-a1.jsonl")
        let thinking = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"}]}}"# + "\n"
        try Data((Self.lines[2] + thinking).utf8).write(to: f)
        let r = XrayAgentTail.read(f.path)
        XCTAssertEqual(r, XrayAgentTail.Tail(lines: [], records: true))
        XCTAssertEqual(XrayAgentTail.shown(r, before: nil), [XrayAgentTail.hidden])
        XCTAssertEqual(XrayAgentTail.shown(r, before: ["› Fix the parser"]), ["› Fix the parser"], "lines on screen stay")
    }

    /// #2318 n1, red at 8b326a26 on `if b.count == maxBytes, let nl = d.firstIndex(of: 0x0A)`: a file exactly maxBytes long
    /// of whole lines was read whole, yet its first line was dropped as if cut.
    func testTailOfAFileExactlyMaxBytesKeepsItsFirstLine() throws {
        let f = tempDir().appendingPathComponent("agent-a1.jsonl")
        let body = Self.lines[0] + Self.result(XrayAgentTail.maxBytes - Self.lines[0].utf8.count)
        XCTAssertEqual(body.utf8.count, XrayAgentTail.maxBytes)
        try Data(body.utf8).write(to: f)
        XCTAssertEqual(XrayAgentTail.read(f.path), XrayAgentTail.Tail(lines: ["› Fix the parser"], records: true))
        // one byte more: the first line is cut and dropped (the record after it shows nothing)
        try Data(("x" + body).utf8).write(to: f)
        XCTAssertEqual(XrayAgentTail.read(f.path), XrayAgentTail.Tail(lines: [], records: true))
    }

    /// #2318 h1 guard, green at 8b326a26 (it returned [] here too): "No messages yet" stays for a file with no record.
    func testTrulyEmptyFileSaysNoMessagesYet() async throws {
        let f = tempDir().appendingPathComponent("agent-a1.jsonl")
        for body in ["", "\n\n"] {
            try Data(body.utf8).write(to: f)
            XCTAssertEqual(XrayAgentTail.read(f.path), XrayAgentTail.Tail(lines: [], records: false))
            XCTAssertEqual(XrayAgentTail.shown(XrayAgentTail.read(f.path), before: ["old"]), [], "no record: the view's empty line")
        }
        let m = XrayAgentLiveModel(path: f.path)
        m.refresh()
        for _ in 0..<500 where m.reads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(m.lines, .some([]))
        m.stop()
    }

    /// #2318 h1, red at 8b326a26 on `if self.lines != .some(r) { self.lines = .some(r) }`: a big record appended after a shown
    /// line left nothing showable in the tail, and the list on screen was replaced by "No messages yet".
    func testLiveViewKeepsLinesWhenTheTailHasNothingShowable() async throws {
        let f = tempDir().appendingPathComponent("agent-a1.jsonl")
        try Data(Self.lines[0].utf8).write(to: f)
        let m = XrayAgentLiveModel(path: f.path)
        m.settle = .zero
        m.refresh()
        for _ in 0..<500 where m.reads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(m.lines, .some(["› Fix the parser"]))
        let n = m.reads
        let h = try FileHandle(forWritingTo: f)
        try h.seekToEnd()
        try h.write(contentsOf: Data(Self.result(XrayAgentTail.maxBytes + 10).utf8))
        try h.close()
        XCTAssertEqual(XrayAgentTail.read(f.path), XrayAgentTail.Tail(lines: [], records: true), "nothing showable in the tail")
        for _ in 0..<500 where m.reads == n { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertGreaterThan(m.reads, n, "the watch saw the append")
        XCTAssertEqual(m.lines, .some(["› Fix the parser"]), "the lines on screen stay")
        m.stop()
        let fresh = XrayAgentLiveModel(path: f.path)
        fresh.refresh()
        for _ in 0..<500 where fresh.reads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(fresh.lines, .some([XrayAgentTail.hidden]), "nothing shown before: says so, never the empty line")
        fresh.stop()
    }

    /// A non-error tool result record exactly `size` bytes long (newline included); the view shows nothing of it.
    static func result(_ size: Int) -> String {
        let head = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":""#
        let end = #""}]}}"# + "\n"
        return head + String(repeating: "x", count: size - head.utf8.count - end.utf8.count) + end
    }

    static let lines = [
        #"{"type":"user","isSidechain":true,"agentId":"a1","message":{"role":"user","content":"Fix the parser"}}"# + "\n",
        #"{"type":"assistant","isSidechain":true,"agentId":"a1","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"Reading it first."},{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/w/p.swift"}}]}}"# + "\n",
        #"{"type":"user","isSidechain":true,"agentId":"a1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"1 let x"}]}}"# + "\n",
        #"{"type":"assistant","isSidechain":true,"agentId":"a1","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"Bash","input":{"command":"swift test","description":"Run the tests"}}]}}"# + "\n",
        #"{"type":"user","isSidechain":true,"agentId":"a1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","is_error":true,"content":"exit 1"}]}}"# + "\n",
    ]

    /// Red at base (no live view): a fake transcript in a temp dir is shown read-only and follows appends through the real
    /// kqueue watch on the main queue (no window, no dch, the file never written by the model).
    func testLiveViewFollowsAppendedLines() async throws {
        let f = tempDir().appendingPathComponent("agent-a1.jsonl")
        try Data(Self.lines[0].utf8).write(to: f)
        let before = try FileManager.default.attributesOfItem(atPath: f.path)[.modificationDate] as? Date
        let m = XrayAgentLiveModel(path: f.path)
        m.settle = .zero
        m.refresh()
        for _ in 0..<500 where m.reads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(m.lines, .some(["› Fix the parser"]))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: f.path)[.modificationDate] as? Date, before, "read-only")
        let h = try FileHandle(forWritingTo: f)
        try h.seekToEnd()
        try h.write(contentsOf: Data(Self.lines[1].utf8))
        try h.close()
        for _ in 0..<500 where m.lines == .some(["› Fix the parser"]) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(m.lines, .some(["› Fix the parser", "Reading it first.", "→ Read: /w/p.swift"]), "the watch saw the append")
        m.stop()
        let missing = XrayAgentLiveModel(path: f.deletingLastPathComponent().appendingPathComponent("none.jsonl").path)
        missing.refresh()
        for _ in 0..<500 where missing.reads == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(missing.lines == .some(nil), "honest: unavailable, never an empty list")
    }

    // MARK: #2419 a background subagent waiting on its shells (dch 1.283.0)

    /// "api" with one background subagent "a2" and `shells` running shells it owns, on a master of `version`, in `state`.
    static func background(_ version: String, shells: Int = 1, state: AgentState = .idle, rib: Bool? = nil,
                           viewing: String? = nil) -> AgentSession {
        var s = AgentSession(key: key, alias: "", activity: 0, state: state, agents: 1)
        s.agent = "claude"
        s.version = version
        s.viewing = viewing
        s.transcriptPath = "/Users/example/.claude/projects/p/s1.jsonl"
        s.subagents = [DchSubagent(state: "background", id: "a2", type: "worker-sonnet", description: "Watch CI", started: 9_500,
                                   runInBackground: rib)]
        s.shells = (0..<shells).map { DchShell(id: "b\($0)", pid: 40 + $0, started: 9_800, command: "npm test", agent: .some("a2"), background: true) }
        return s
    }

    /// Red at base (a background row never clickable). One line per condition, all through XrayBottomAgents.init as the
    /// drawer builds it. Mutants 2419-background-refused, -version-gate-dropped, -shells-gate-dropped,
    /// -busy-gate-dropped, -main-ignores-background and -threshold-1282 each fail a line here.
    func testBackgroundSubagentWithShellsIsClickableOnDch1283AndIdleMain() {
        XCTAssertEqual(XrayAgentRef.backgroundSwitchDch, [1, 283, 0])
        // (1) 1.283.0 (and later), idle, one shell: clickable, its label kept, and Main follows it
        for v in ["1.283.0", "1.283.1", "1.300.0", "2.0.0"] {
            let a = XrayBottomAgents(Self.background(v), now: 10_000)
            XCTAssertEqual(a.lines?.first?.label, "background · 1 running shell", v)
            XCTAssertEqual(a.lines?.compactMap(\.agent).first?.target, "a2", v)
            XCTAssertEqual(a.lines?.compactMap(\.agent).first?.axLabel, "Show Watch CI", v)
            XCTAssertEqual(a.main?.agent?.whenAway, false, "Main follows a clickable background row: \(v)")
            XCTAssertTrue(XrayBottomAgents(Self.background(v, viewing: "main"), now: 10_000).main != nil, "Main even on main: \(v)")
        }
        // (2) older masters: plain, and Main only as Prosper's own way back (none when dch says main)
        for v in ["1.282.0", "1.282.99", "1.275.0", "", "dch"] {
            let a = XrayBottomAgents(Self.background(v), now: 10_000)
            XCTAssertTrue(a.lines?.compactMap(\.agent).isEmpty == true, "plain: \(v)")
            XCTAssertEqual(a.lines?.first?.label, "background · 1 running shell", v)
            XCTAssertEqual(a.main?.agent?.whenAway, true, "Main only after a switch away: \(v)")
            XCTAssertTrue(XrayBottomAgents(Self.background(v, viewing: "main"), now: 10_000).main == nil, "no Main: \(v)")
        }
        // (3) no running shell: plain
        let noShell = XrayBottomAgents(Self.background("1.283.0", shells: 0, viewing: "main"), now: 10_000)
        XCTAssertTrue(noShell.lines?.compactMap(\.agent).isEmpty == true && noShell.main == nil, "no shell")
        XCTAssertEqual(noShell.lines?.count, 1)
        // two shells: clickable too
        XCTAssertEqual(XrayBottomAgents(Self.background("1.283.0", shells: 2), now: 10_000).lines?.compactMap(\.agent).count, 1)
        // (4) a busy main at 1.283.0: plain (dch would answer "busy"; #2430: 1.284.0 differs); idle again: clickable
        for st in [AgentState.working] {
            let busy = XrayBottomAgents(Self.background("1.283.0", state: st, viewing: "main"), now: 10_000)
            XCTAssertTrue(busy.lines?.compactMap(\.agent).isEmpty == true && busy.main == nil, "busy main")
        }
        for st in [AgentState.idle, .done, .blocked] {
            XCTAssertEqual(XrayBottomAgents(Self.background("1.283.0", state: st), now: 10_000).lines?.compactMap(\.agent).count, 1, "\(st)")
        }
        // (5) run_in_background false: refused as before; true and unknown: clickable
        let fg = XrayBottomAgents(Self.background("1.283.0", rib: false, viewing: "main"), now: 10_000)
        XCTAssertTrue(fg.lines?.compactMap(\.agent).isEmpty == true && fg.main == nil, "foreground")
        XCTAssertEqual(XrayBottomAgents(Self.background("1.283.0", rib: true), now: 10_000).lines?.compactMap(\.agent).count, 1)
        // no id: plain
        var noID = Self.background("1.283.0", viewing: "main")
        noID.subagents = [DchSubagent(state: "background", id: "", type: "worker-sonnet", started: 9_500)]
        XCTAssertTrue(XrayBottomAgents(noID, now: 10_000).main == nil, "no id")
        // a shell owned by another agent does not count
        var other = Self.background("1.283.0", shells: 0, viewing: "main")
        other.shells = [DchShell(id: "b9", pid: 49, started: 9_800, command: "npm test", agent: .some("a9"), background: true)]
        XCTAssertTrue(XrayBottomAgents(other, now: 10_000).main == nil, "another agent's shell")
        // a done subagent with a shell stays out of the list's clickable rows
        var done = Self.background("1.283.0", viewing: "main")
        done.subagents = [DchSubagent(state: "done", id: "a2", type: "worker-sonnet", started: 9_500)]
        XCTAssertTrue(XrayBottomAgents(done, now: 10_000).main == nil, "done")
        // Codex: never
        var codex = Self.background("1.283.0")
        codex.agent = "codex"
        XCTAssertTrue(XrayBottomAgents(codex, now: 10_000).main == nil, "codex")
    }

    /// #2430: a background row on a busy main is clickable from dch 1.284.0 (no transcript, switches at once), not at
    /// 1.283.0 (the #2419 idle-only rule); an idle main stays clickable at 1.284.0. The #2419 busy line at 1.283.0 is unchanged.
    func testBackgroundSubagentIsClickableOnBusyMainFromDch1284() {
        XCTAssertEqual(XrayAgentRef.backgroundBusySwitchDch, [1, 284, 0])
        for v in ["1.284.0", "1.285.0", "2.0.0"] {
            let a = XrayBottomAgents(Self.background(v, state: .working, viewing: "main"), now: 10_000)
            let ref = a.lines?.compactMap(\.agent).last
            XCTAssertEqual(ref?.target, "a2", v)
            XCTAssertTrue(ref?.transcript == nil, "no read-only view for a background row: \(v)")
            XCTAssertEqual(ref?.busy, true, v)
            XCTAssertEqual(ref?.switchesBusy, true, "the click switches at once: \(v)")
            XCTAssertTrue(a.main?.agent != nil, "Main shown on a busy main: \(v)")
            XCTAssertEqual(a.main?.agent?.whenAway, false, v)
        }
        for v in ["1.283.0", "1.283.9"] {
            let a = XrayBottomAgents(Self.background(v, state: .working, viewing: "main"), now: 10_000)
            XCTAssertTrue(a.lines?.compactMap(\.agent).isEmpty == true, "the #2419 rule below 1.284.0: \(v)")
            XCTAssertTrue(a.main == nil, "nothing else viewable: \(v)")
        }
        let idle = XrayBottomAgents(Self.background("1.284.0"), now: 10_000)
        XCTAssertEqual(idle.lines?.compactMap(\.agent).last?.target, "a2")
        XCTAssertEqual(idle.lines?.compactMap(\.agent).last?.busy, false)
        XCTAssertTrue(idle.main?.agent != nil)
    }

    /// (6) a running subagent is unchanged on both sides of 1.283.0, idle or busy; the helper's old one-argument form
    /// keeps refusing a background row.
    func testRunningSubagentUnchangedAcrossDch1283() {
        for v in ["1.282.0", "1.283.0"] {
            for st in [AgentState.idle, .working] {
                var s = Self.background(v, state: st)
                s.subagents = [DchSubagent(state: "running", id: "a1", type: "worker-opus", description: "Fix the parser", started: 9_000)]
                let a = XrayBottomAgents(s, now: 10_000)
                XCTAssertEqual(a.lines?.compactMap(\.agent).first?.target, "a1", "\(v) \(st)")
                XCTAssertEqual(a.lines?.compactMap(\.agent).first?.transcript, "/Users/example/.claude/projects/p/s1/subagents/agent-a1.jsonl")
                XCTAssertEqual(a.main?.agent?.whenAway, false, "\(v) \(st)")
            }
        }
        XCTAssertFalse(XrayBottomAgents.viewable(DchSubagent(state: "background", id: "a2")))
        XCTAssertFalse(XrayBottomAgents.viewable(DchSubagent(state: "background", id: "a2"), shells: 1))
        XCTAssertTrue(XrayBottomAgents.viewable(DchSubagent(state: "background", id: "a2"), shells: 1, background: true))
        XCTAssertFalse(XrayBottomAgents.viewable(DchSubagent(state: "done", id: "a2"), shells: 1, background: true))
    }

    /// The background row's click runs dch at once (never #2318's hold, no read-only view: no transcript), and dch's
    /// refusals land as a running row's do: "busy" as the busy line, not_listed and ambiguous as "Couldn't switch".
    func testBackgroundClickSwitchesAtOnceAndRefusalsSurface() async {
        guard let ref = XrayBottomAgents(Self.background("1.283.0"), now: 10_000).lines?.compactMap(\.agent).first
        else { return XCTFail("row") }
        XCTAssertTrue(ref.transcript == nil && !ref.busy, "no read-only view, no hold")
        func settle(_ sw: XrayAgentSwitchModel) async { for _ in 0..<200 where sw.state.pending != nil { await Task.yield() } }
        let sw = XrayAgentSwitchModel()
        var dch = 0
        sw.click(ref) { dch += 1; return .shown("a2") }
        XCTAssertEqual(sw.state.pending, "a2", "the switch runs now")
        await settle(sw)
        XCTAssertEqual(dch, 1)
        XCTAssertEqual(sw.state.shown, "a2")
        for (reason, line) in [("not_listed", "Couldn't switch: not_listed"), ("ambiguous", "Couldn't switch: ambiguous"),
                               ("busy", XrayAgentSwitch.busy)] {
            let json = #"{"name":"api","result":"refused","reason":"\#(reason)","detail":""}"#
            let r = AgentWindowModel.viewAgentResult(Data(json.utf8), target: "a2")
            let sw = XrayAgentSwitchModel()
            sw.click(ref) { r }
            await settle(sw)
            XCTAssertEqual(sw.state.line, line, reason)
            XCTAssertEqual(sw.state.last, "a2", reason)
        }
    }
}
