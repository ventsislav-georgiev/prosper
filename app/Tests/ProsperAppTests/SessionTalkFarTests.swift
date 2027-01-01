import AppKit
import ProsperCore
import ProsperLauncher
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel

/// #3286: the Sessions mode and the sessions of other Macs. The list is a fake follow child, dch a recorder that prints what
/// dch 1.314.0 prints (README "Machine-readable output" and "Control verbs", exit codes): no process, no host, no window.
@MainActor
final class SessionTalkFarTests: XCTestCase {
    typealias Page = SessionTalkPage
    typealias Run = SessionTalkRun

    /// Records each argv; `out` is by "host verb name", `gates` hold a host's call back.
    private final class Proc: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        var out: [String: (text: String, status: Int32)] = [:]
        var gates: [String: DispatchSemaphore] = [:]
        var args: [[String]] { lock.withLock { calls } }
        func runner() -> DchActionRunner {
            DchActionRunner(launch: { _, args, _, _, onPid, onOutput in
                self.lock.withLock { self.calls.append(args) }
                onPid(4242)
                let host = args.first == "--host" ? args[1] : "here"
                _ = self.gates[host]?.wait(timeout: .now() + 20)
                let (text, status) = self.out[host] ?? ("", 0)
                onOutput(Data(text.utf8))
                return (status, Data(text.utf8))
            }, signal: { _ in })
        }
    }

    private let proc = Proc()
    private var lister: AgentRemoteSessions!
    private var child: AgentWindowRemoteFollowTests.FakeFollow?
    private var controller: AgentIslandController!
    private var talk: SessionTalkRunner!
    private var time: TimeInterval = 100

    override func setUp() async throws {
        let saved = (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed)
        let was = (CommandRouter.sessionTalk, CommandRouter.registry)
        (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed) = (true, true)
        let l = AgentRemoteSessions(), dch = DchCommand.Binary(path: "/fake/dch", version: [1, 314, 0])
        l.remoteRun = { _, _ in nil }
        l.remoteHistoryRun = { _, _ in nil }
        l.remoteFollowVersion = { [1, 314, 0] }
        l.remoteFollowStart = { [unowned self] args, _, data, exit in
            let f = AgentWindowRemoteFollowTests.FakeFollow(args, data, exit)
            child = f
            return f
        }
        l.remoteAfter = { _, _ in }
        let c = AgentIslandController(remotes: l)
        c.showsPanel = false
        c.monitorClicks = { _ in nil }
        c.controlDch = { dch }
        c.controlEnv = { ["DCH_SOCKET_DIR": $0] }
        c.readHistory = { _, _ in [] }
        c.historyDirs = { [] }
        c.runner = proc.runner()
        let store = AgentIslandStore(geometry: AgentIslandControllerTests.geometry)
        store.controlDch = dch
        c.store = store
        let r = SessionTalkRunner { c }
        (lister, controller, talk) = (l, c, r)
        CommandRouter.sessionTalk = r
        CommandRouter.registry = nil
        l.want(.island)
        addTeardownBlock { @MainActor in
            l.unwant(.island)
            (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed) = saved
            (CommandRouter.sessionTalk, CommandRouter.registry) = was
        }
    }

    override func tearDown() async throws { (lister, controller, talk, child) = (nil, nil, nil, nil) }

    // MARK: The rig

    private func row(_ name: String, _ state: String? = "idle", host: String = "mini", title: String = "", agent: String? = "claude",
                     cwd: String = "/Users/example/api", stale: Bool = false, more: String = "") -> String {
        #"{"name":"\#(name)","alias":"\#(title)","host":"\#(host)","state":\#(state.map { "\"\($0)\"" } ?? "null"),"stale":\#(stale),"#
            + #""activity":1767000060,"cwd":"\#(cwd)","agent":\#(agent.map { "\"\($0)\"" } ?? "null")\#(more)}"#
    }
    private func far(_ rows: String...) {
        child?.send(#"{"sessions":["# + rows.joined(separator: ",") + #"],"hosts":[{"host":"mini","stale":false},{"host":"studio","stale":false}]}"# + "\n")
    }
    private func here(_ names: String...) { controller.store?.sessions = names.map { SessionTalkAnswerTests.session($0, dir: "/d") } }
    private func key(_ name: String, _ host: String = "mini") -> AgentSessionKey { AgentSessionKey(dir: "@" + host, name: name) }
    private func said(_ name: String, _ result: String = "ok", _ reason: String = "", _ detail: String = "") -> String {
        #"{"name":"\#(name)","result":"\#(result)","reason":"\#(reason)","detail":"\#(detail)"}"# + "\n"
    }
    private func page(_ text: String) -> Page { Page.make(text, runner: talk) }
    private func card(_ text: String, line: UInt = #line) throws -> SessionTalkCard { try XCTUnwrap(page(text).card, text, line: line) }
    private func send(_ card: SessionTalkCard, line: UInt = #line) throws -> Run {
        let a = talk.send(card, confirmed: true)
        guard case .started(let run) = a else { XCTFail("\(a)", line: line); throw XCTSkip("not started") }
        return run
    }
    private func settle(_ done: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !done() && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: Who is meant

    func testTheSameNameHereAndThereAsks() throws {
        here("api")
        far(row("api"))
        proc.out["mini"] = (said("api"), 0)
        let p = page("tell api to rest")
        XCTAssertEqual(p.summary, "Which one do you mean?")
        XCTAssertTrue(p.card == nil)
        XCTAssertFalse(p.selectsFirst)
        XCTAssertEqual(p.rows.map(\.title), ["api", "api on mini"])
        XCTAssertEqual(p.rows.first?.text.hasPrefix("On this Mac"), true)
        let there = p.after(try XCTUnwrap(p.rows.last).act, runner: talk)
        XCTAssertEqual(there.card?.headline, "Send to api on mini")
        XCTAssertEqual(there.card?.next, .send)
        let run = try send(try XCTUnwrap(there.card))
        settle { run.finished }
        XCTAssertEqual(proc.args, [["--host", "mini", "--say", "api", "--json", "--", "rest"]])
        XCTAssertEqual(run.rows.map(\.title), ["api on mini"])
        XCTAssertEqual(run.rows.map(\.text), ["Sent"])
    }

    func testTheMacInTheWordsChooses() throws {
        here("api")
        far(row("api"), row("api", host: "studio.example.net"), row("n7", title: "docs"), row("docs", host: "studio.example.net"))
        for (text, meant) in [("stop api on mini", "api on mini"), ("stop api on studio", "api on studio"),
                              ("tell api on Mini: rest", "api on mini"), ("ask api on studio.example.net to rest", "api on studio"),
                              ("stop n7", "docs on mini"), ("stop docs on studio", "docs on studio")] {
            XCTAssertEqual(try card(text).targets.map(\.label), [meant], text)
        }
        XCTAssertEqual(page("stop api").rows.map(\.title), ["api", "api on mini", "api on studio"])
        XCTAssertEqual(page("open docs").rows.map(\.title), ["docs on mini", "docs on studio"], "one by its title, one by its name")
        XCTAssertEqual(try card("stop api on mini").question, "Stop 1 session, api on mini? It ends; History can resume it.")
        XCTAssertEqual(page("stop api on laptop").card == nil, true)
        XCTAssertEqual(page("stop api on laptop").summary, "No session called \u{201C}api on laptop\u{201D}")
    }

    func testAllMeansThisMacAndSaysSo() throws {
        here("web", "qa")
        XCTAssertEqual(try card("stop all").question, "Stop 2 sessions? They end; History can resume them.")
        far(row("api"))
        let c = try card("stop all")
        XCTAssertEqual(c.targets.map(\.label), ["web", "qa"])
        XCTAssertEqual(c.question, "Stop 2 sessions on this Mac? They end; History can resume them.")
        XCTAssertEqual(c.headline, "Stop 2 sessions on this Mac")
        XCTAssertEqual(page("tell all on mini to rest").card == nil, true, "never the others of a Mac")
        here()
        XCTAssertEqual(page("stop all").notes, ["No Claude or Codex session to talk to on this Mac"])
    }

    func testAColonHereAndAHostNamedLikeASession() throws {
        here("mini:api", "mini")
        far(row("api"), row("a:b"))
        XCTAssertEqual(try card("stop mini").targets.map(\.key), [AgentSessionKey(dir: "/d", name: "mini")])
        let run = try send(card("stop mini:api"))
        settle { run.finished }
        XCTAssertEqual(proc.args, [["--stop", "mini:api", "--json"]], "never api on mini")
        let colon = try card("stop a:b on mini")
        XCTAssertEqual(colon.targets, [])
        XCTAssertEqual(colon.unable.map { $0.note?.text(stop: true) }, ["not stopped: its name has \":\""])
        XCTAssertEqual(colon.refusal, SessionTalkCard.farText)
        XCTAssertEqual(colon.headline, "Stop a:b on mini")
    }

    func testAShellABlockAndAnEndedOneAreNotSpokenTo() {
        far(row("sh", agent: nil), row("web", more: #","block":{"type":"web","beside":"api"}"#), row("api"))
        XCTAssertEqual(talk.far.map(\.row.name), ["api"])
    }

    // MARK: Off, stale, gone

    func testTheSwitchOrTheIslandOff() {
        here("web")
        far(row("api"))
        XCTAssertTrue(page("stop nobody").footer == nil)
        Preferences.agentIslandOtherMacs = false
        let p = page("stop api")
        XCTAssertEqual(p.summary, "No session called \u{201C}api\u{201D}")
        XCTAssertTrue(p.card == nil)
        XCTAssertEqual(p.footer, "Sessions of other Macs are not listed")
        controller.store = nil
        XCTAssertEqual(page("stop api").summary, ControlSessions.islandOff)
        XCTAssertEqual(page("stop api").footer, "Sessions of other Macs are not listed")
        XCTAssertEqual(talk.far, [])
    }

    func testAnEarlierRowIsNamedAndNotAsked() throws {
        here("web")
        far(row("api", "blocked", stale: true), row("qa", "blocked"))
        let c = try card("tell api to rest")
        XCTAssertEqual(c.unable.map(\.label), ["api on mini"])
        XCTAssertEqual(c.unable.map { SessionTalkCardView.about($0, stop: false) },
                       ["/Users/example/api \u{B7} not sent: that Mac does not answer"], "and no state")
        guard case .refused = talk.send(c, confirmed: true) else { return XCTFail("it went out") }
        let both = try card("tell api and web to rest")
        XCTAssertEqual(both.targets.map(\.label), ["web"])
        XCTAssertEqual(both.next, .ask)
        XCTAssertEqual(try card("stop qa").targets.map(\.label), ["qa on mini"])
        child?.exit(1)
        XCTAssertEqual(try card("stop qa").targets, [], "nobody says these rows now")
        XCTAssertEqual(page("open api").rows.first?.text.hasPrefix(Page.quietText), true)
        XCTAssertEqual(proc.args, [])
    }

    func testGoneOrAnotherOneBetweenTheCardAndReturn() throws {
        far(row("api"))
        let gone = try card("stop api"), other = try card("stop api"), off = try card("stop api")
        far(row("web"))
        XCTAssertEqual(try send(gone).rows.map(\.text), ["No longer listed on mini, nothing sent"])
        far(row("api", cwd: "/Users/example/web"))
        let run = try send(other)
        XCTAssertEqual(run.rows.map(\.text), [Run.changedText])
        XCTAssertEqual(run.rows.map(\.state), [.notSent])
        far(row("api", stale: true))
        XCTAssertEqual(try send(off).rows.map(\.text), ["not stopped: that Mac does not answer"])
        XCTAssertEqual(proc.args, [])
    }

    func testTheOneLeftOfAChoiceIsNotTakenByItself() throws {
        here("api")
        far(row("api"))
        let p = page("stop api"), mini = p.after(try XCTUnwrap(p.rows.last).act, runner: talk)
        XCTAssertEqual(mini.card?.targets.map(\.label), ["api on mini"])
        far(row("web"))
        for left in [p.again(runner: talk), mini.again(runner: talk)] {
            XCTAssertTrue(left.card == nil, "not the local one, silently")
            XCTAssertEqual(left.rows.map(\.title), ["api"])
            XCTAssertFalse(left.selectsFirst)
            let picked = left.after(try XCTUnwrap(left.rows.first).act, runner: talk)
            XCTAssertEqual(picked.card?.targets.map(\.key.dir), ["/d"])
        }
    }

    // MARK: Sending

    func testOneCardOverThreeMacsAndEachRowItsOwnOutcome() throws {
        here("docs")
        far(row("api"), row("web", "working", host: "studio"))
        proc.out = ["here": (said("docs"), 0), "mini": (said("api", "skipped", "draft", "an unsent draft") + said("web"), 0),
                    "studio": ("dch: studio: unreachable: the connection was lost\n", 7)]
        let late = DispatchSemaphore(value: 0)
        proc.gates["studio"] = late
        let c = try card("tell api, web and docs to rest")
        XCTAssertEqual(c.targets.map(\.label), ["api on mini", "web on studio", "docs"])
        XCTAssertEqual(c.targets.map(\.note), [nil, .queued, nil])
        let run = try send(c)
        settle { run.rows.filter { $0.state == .running }.count == 1 }
        XCTAssertEqual(run.rows.map(\.state), [.skipped, .running, .ok], "a line of web from mini is not studio's")
        late.signal()
        settle { run.finished }
        XCTAssertEqual(run.rows.map(\.state), [.skipped, .unconfirmed, .ok])
        XCTAssertEqual(run.rows[safe: 1]?.text, "studio did not answer: it is not known whether it arrived. Look at it there.")
        XCTAssertEqual(run.rows[safe: 1]?.detail, "dch: studio: unreachable: the connection was lost")
        XCTAssertEqual(Set(proc.args), [["--say", "docs", "--json", "--", "rest"], ["--host", "mini", "--say", "api", "--json", "--", "rest"],
                                        ["--host", "studio", "--say", "web", "--json", "--", "rest"]])
        XCTAssertEqual(proc.args.count, 3)
        guard case .already = talk.send(c, confirmed: true) else { return XCTFail("sent twice") }
        XCTAssertEqual(proc.args.count, 3)
    }

    func testTwoOfOneMacAStopIsOneCallAMessageOneEach() throws {
        far(row("api"), row("web"))
        proc.out["mini"] = (said("api"), 0)
        let stop = try send(card("stop api and web"))
        settle { stop.finished }
        XCTAssertEqual(proc.args, [["--host", "mini", "--stop", "api", "web", "--json"]])
        XCTAssertEqual(stop.rows.map(\.state), [.ok, .unconfirmed], "half the lines")
        XCTAssertEqual(stop.rows.last?.text, "mini did not say how it ended: it is not known whether it stopped. Look at it there.")
        let say = try send(card("tell api and web to rest"))
        settle { say.finished }
        XCTAssertEqual(Set(proc.args.dropFirst()), [["--host", "mini", "--say", "api", "--json", "--", "rest"],
                                                    ["--host", "mini", "--say", "web", "--json", "--", "rest"]], "dch takes one name there")
        XCTAssertEqual(say.rows.map(\.state), [.ok, .unconfirmed])
    }

    func testAStopThereLeavesTheOneHereAlone() throws {
        here("api")
        far(row("api"))
        proc.out["mini"] = (said("api"), 0)
        let run = try send(card("stop api on mini"))
        settle { run.finished }
        XCTAssertEqual(proc.args, [["--host", "mini", "--stop", "api", "--json"]])
        XCTAssertEqual(run.rows.map(\.key), [key("api")])
    }

    func testEveryStopAndEveryEndingHasItsWords() throws {
        far(row("api"))
        XCTAssertEqual(try card("stop api").next, .ask)
        guard case .askFirst = talk.send(try card("stop api")) else { return XCTFail("a stop without the second step") }
        let endings: [(DchActionResult, Run.State, String)] = [
            (.init(status: 6), .notSent, "Not sent: Prosper or dch on mini is too old"),
            (.init(status: 4), .notSent, "Not sent: mini refused it"),
            (.init(status: 7), .unconfirmed, "mini did not answer: it is not known whether it arrived. Look at it there."),
            (.init(status: 143, stopped: true), .unconfirmed, "mini did not answer: it is not known whether it arrived. Look at it there."),
            (.init(status: 1), .unconfirmed, "mini did not say how it ended: it is not known whether it arrived. Look at it there."),
        ]
        for (r, state, text) in endings {
            let run = Run(rows: [.init(key: key("api"), title: "api on mini", state: .running, text: "")])
            run.done(r, dir: "@mini", names: ["api"], .message, mac: "mini")
            XCTAssertEqual(run.rows.map(\.state), [state], text)
            XCTAssertEqual(run.rows.map(\.text), [text])
        }
    }

    func testTheIslandGoesAwayMeanwhile() throws {
        far(row("api"))
        let gate = DispatchSemaphore(value: 0)
        proc.gates["mini"] = gate
        proc.out["mini"] = (said("api"), 0)
        let first = try card("tell api to rest"), second = try card("stop api"), run = try send(first)
        controller.store = nil
        gate.signal()
        settle { run.finished }
        XCTAssertEqual(run.rows.map(\.state), [.ok])
        guard case .refused(let why) = talk.send(second, confirmed: true) else { return XCTFail("it went out") }
        XCTAssertEqual(why, ControlSessions.islandOff)
        XCTAssertEqual(proc.args.count, 1)
    }

    func testAnotherCallOnItRunsAndALongMessage() throws {
        far(row("api"))
        let gate = DispatchSemaphore(value: 0)
        proc.gates["mini"] = gate
        let first = try send(card("tell api to rest"))
        XCTAssertEqual(try send(card("stop api")).rows.map(\.text), [AgentIsland.stopBusyText])
        gate.signal()
        settle { first.finished }
        XCTAssertEqual(proc.args.count, 1)
        let long = String(repeating: "\"", count: SessionTalkCard.farCap / 2 + 1)
        XCTAssertEqual(try card("tell api to \(long)x").refusal, SessionTalkCard.farLongText)
        here("web")
        XCTAssertTrue(try card("tell web to \(long)x").refusal == nil, "this Mac takes it")
        controller.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 320, 0])
        XCTAssertTrue(try card("tell api to \(long)x").refusal == nil, "#3669: on its stdin")
    }

    func testADchShimHereSpeaksForThisMacOnly() throws {
        here("web")
        far(row("api"))
        controller.store?.shim = DchShimBackend(path: "/fake/shim", handshake: SessionBackendTests.info(["say"]))
        let c = try card("tell api and web to rest")
        XCTAssertEqual(c.unable.map { $0.note?.text(stop: false) }, ["not sent: " + AgentIsland.shimRefusal])
        let run = try send(c)
        settle { run.finished }
        XCTAssertEqual(proc.args, [["say", "web", "--", "rest"]])
    }

    func testAHostOrNameThatCouldBeAnOptionNeverReachesDch() throws {
        far(row("api", host: "-oProxyCommand=x"), row("--all"), row("web"))
        XCTAssertEqual(try card("stop web").targets.map(\.label), ["web on mini"])
        for f in talk.far where f.row.name != "web" { XCTAssertTrue(f.why != nil, "\(f.row.host) \(f.row.name)") }
    }

    func testAnOldDchHereRefusesTheFarOnesInWords() throws {
        far(row("api"))
        controller.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 40, 9])
        let c = try card("stop api")
        XCTAssertEqual(c.targets, [])
        XCTAssertEqual(c.unable.first?.note?.text(stop: true).hasPrefix("not stopped: "), true)
        controller.store?.controlDch = nil
        XCTAssertEqual(try card("stop api").targets, [])
    }

    func testALocalTitleThatReadsLikeAFarOneAsks() {
        controller.store?.sessions = [SessionTalkAnswerTests.session("n1", dir: "/d", title: "api on mini")]
        far(row("api"))
        let p = page("stop api on mini")
        XCTAssertTrue(p.card == nil)
        XCTAssertEqual(p.rows.count, 2)
        XCTAssertEqual(p.rows.filter { $0.text.hasPrefix("On this Mac") }.count, 1)
    }

    func testAfterAStopTheRecordsOfTheOtherMacsAreAskedAgain() throws {
        final class Count: @unchecked Sendable { var n = 0 }
        let asked = Count()
        lister.remoteHistoryRun = { _, _ in asked.n += 1; return nil }
        lister.want(.window)
        addTeardownBlock { @MainActor [lister] in lister?.unwant(.window) }
        lister.want(.window)
        XCTAssertEqual(asked.n, 1, "at its own spacing")
        far(row("api"))
        let say = try send(card("tell api to rest"))
        settle { say.finished }
        lister.want(.window)
        XCTAssertEqual(asked.n, 1)
        let stop = try send(card("stop api"))
        settle { stop.finished }
        lister.want(.window)
        XCTAssertEqual(asked.n, 2)
    }

    // MARK: Answers and opening

    /// The launcher's own way, not the recorder: the row of that Mac is clicked, never one of this Mac by its name.
    func testOpeningClicksTheRowOfThatMac() throws {
        let base = AgentWindowD1Tests(), (m, st, rig) = AgentWindowRemoteFollowTests().model([1, 62, 0])
        let was = (ControlSessions.model, ControlSessions.showForPerson)
        _ = base.fakeTerminal(m)
        st.sessions = [base.session("api", .idle)]
        ControlSessions.model = { m }
        ControlSessions.showForPerson = { m }
        defer { (ControlSessions.model, ControlSessions.showForPerson) = was; m.close() }
        try XCTUnwrap(rig.follows.last).send(AgentWindowRemoteFollowTests.line("mini", "api"))
        let rp = RunnerPanel()
        rp.showSession(key("api"))
        XCTAssertEqual(m.selection, .remote(host: "mini", name: "api"))
        XCTAssertEqual(proc.args, [])
    }

    func testAnswersNameTheMacAndSayWhatIsNotKnown() {
        here("web")
        far(row("api", "blocked", more: #","state_reason":"Which database?","questions":2"#), row("qa", nil), row("old", "blocked", host: "studio", stale: true))
        let p = page("who waits?")
        XCTAssertEqual(p.summary, "1 waits on you \u{B7} +2 open questions")
        XCTAssertEqual(p.rows.map(\.title), ["api on mini"])
        XCTAssertEqual(p.rows.first?.text, "Which database? \u{B7} +2 open questions")
        XCTAssertEqual(p.footer, "studio does not answer now and is not included")
        XCTAssertEqual(page("what is running").summary, "Nothing is working \u{B7} 1 waits on you \u{B7} 1 idle, no details", "qa's state is not said")
    }

    func testEnterOpensTheFarOneAndReturnSendsOnce() {
        final class Seen { var opened: [AgentSessionKey] = [] }
        far(row("api"))
        proc.out["mini"] = (said("api"), 0)
        let seen = Seen(), rp = RunnerPanel(), p = rp.panel
        addTeardownBlock { MainActor.assumeIsolated { p.contentView = NSView() } }
        rp.onScreen = { _ in }
        rp.offScreen = { _ in }
        rp.showSession = { seen.opened.append($0) }
        rp.model.talk.uptime = { [unowned self] in time }
        rp.model.talk.announce = { _ in }
        func type(_ text: String) {
            rp.model.enterCommandMode(ModeTrigger.sessions.mode)
            rp.model.input = text
            rp.model.inputChanged()
            settle { if case .sessions(let p) = rp.model.outcome { p.text == text } else { false } }
            time += 1
        }
        type("tell api to rest")
        rp.view.commitSelected()
        rp.view.commitSelected()
        settle { rp.model.talk.runs.first?.finished == true }
        XCTAssertEqual(proc.args, [["--host", "mini", "--say", "api", "--json", "--", "rest"]])
        XCTAssertEqual(rp.model.resultOpens(key("api")), key("api"))
        type("open api")
        rp.view.commitSelected()
        XCTAssertEqual(seen.opened, [key("api")])
        far(row("web"))
        XCTAssertTrue(rp.model.resultOpens(key("api")) == nil)
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
