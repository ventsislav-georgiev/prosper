import AppKit
import ProsperEngineKernel
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3291: X-ray's Agents and Shells of a session of another Mac. Beside it always a session of this Mac and one of a third
/// Mac with the same name. Fakes only: every call is held back and answered by the row, no dch, no host, no window shown.
@MainActor
final class XrayFarListsTests: XCTestCase {
    typealias Lister = AgentWindowRemoteRowsTests.Lister
    private let base = AgentWindowRemoteRowsTests()
    private static let far = XrayTarget(host: "studio.local", name: "api")!, third = XrayTarget(host: "mini", name: "api")!
    private static let farKey = AgentSessionKey(dir: "@studio.local", name: "api")
    private static let hereKey = AgentSessionKey(dir: AgentWindowRemoteRowsTests.dir, name: "api")
    private static let now = AgentWindowD1Tests.now
    private static let dch = "/opt/example/bin/dch"
    private static let lsArgs = ["--host", "studio.local", "--ls-json"]

    /// The other Macs: what was run, and each read held until `answer`.
    @MainActor private final class Macs {
        final class Runs: @unchecked Sendable {
            let lock = NSLock()
            private var _args: [[String]] = [], _bounds: [TimeInterval] = [], _dch: Set<String> = []
            private var _reply: @Sendable ([String]) -> (status: Int32, out: Data) = { _ in (0, Data()) }
            var args: [[String]] { lock.withLock { _args } }
            var bounds: [TimeInterval] { lock.withLock { _bounds } }
            var dch: Set<String> { lock.withLock { _dch } }
            func reply(_ f: @escaping @Sendable ([String]) -> (status: Int32, out: Data)) { lock.withLock { _reply = f } }
            func run(_ dch: String, _ a: [String], _ t: TimeInterval) -> (status: Int32, out: Data) {
                let f = lock.withLock { _args.append(a); _bounds.append(t); _dch.insert(dch); return _reply }
                return f(a)
            }
        }
        final class Wait { let seconds: TimeInterval, go: @MainActor () -> Void; var off = false; init(_ s: TimeInterval, _ g: @escaping @MainActor () -> Void) { (seconds, go) = (s, g) } }
        let macs = XrayFarMacs(), runs = Runs()
        var held: [@Sendable () -> @MainActor @Sendable () -> Void] = []
        var waits: [Wait] = []
        var live: [Wait] { waits.filter { !$0.off } }

        init() {
            let runs = runs
            macs.run = { _, dch, args, t, _ in runs.run(dch, args, t) }
            macs.offMain = { [unowned self] in held.append($0) }
            macs.after = { [unowned self] s, go in
                let w = Wait(s, go)
                waits.append(w)
                return XrayFarWait { w.off = true }
            }
        }
        /// The first call that is out runs, and is answered.
        func answer(_ status: Int32 = 0, _ out: String = "", file: StaticString = #filePath, line: UInt = #line) {
            guard !held.isEmpty else { return XCTFail("no call is out", file: file, line: line) }
            let data = Data(out.utf8)
            runs.reply { _ in (status, data) }
            held.removeFirst()()()
        }
        func fire(_ seconds: TimeInterval) {
            guard let w = live.first(where: { $0.seconds == seconds }) else { return XCTFail("no wait of \(seconds) s") }
            w.off = true
            w.go()
        }
    }

    private struct Rig {
        let m: AgentWindowModel, store: AgentIslandStore, lister: Lister, log: AgentWindowRemoteRowsTests.Log, macs: Macs
        @MainActor func says(_ json: String) {
            lister.answer(json)
            log.clock += AgentWindowModel.remoteIdleMax   // an answer without news makes the next wait longer
            m.refresh()
        }
    }

    override func setUp() async throws {
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.scale, XrayFarMacs.shared, XrayPanels.model, XrayPanels.window, XrayBottomPane.shared.tab, Preferences.xrayBottomFraction)
        ThemeRuntime.scale = 1
        addTeardownBlock { @MainActor in
            (ThemeRuntime.scale, XrayFarMacs.shared, XrayPanels.model, XrayPanels.window, XrayBottomPane.shared.tab, Preferences.xrayBottomFraction) = saved
            XrayPanels.shared.open = [:]
        }
    }

    /// A row of the window's own list.
    private static func listed(_ host: String, agents: Int = 1, shells: Int = 2, stale: Bool = false) -> String {
        #"{"name":"api","alias":"","host":"\#(host)","state":"idle","stale":\#(stale),"activity":5,"cwd":"/Users/other/api","agents":\#(agents),"shells":\#(shells)}"#
    }
    private static func window(_ r: String...) -> String { "[" + (r + [listed("mini")]).joined(separator: ",") + "]" }

    private func rig() -> Rig {
        let lister = Lister(Self.window(Self.listed("studio.local"))), macs = Macs()
        XrayFarMacs.shared = macs.macs
        var local = base.session("api")
        local.shells = [DchShell(id: "b1", pid: 7, started: 1, command: "make here")]
        local.subagents = [DchSubagent(state: "running", id: "a1", type: "worker", description: "Here", started: 1)]
        let (m, store, log) = base.model(lister, sessions: [local])
        store.controlDch = DchCommand.Binary(path: Self.dch, version: [1, 310, 0])
        return Rig(m: m, store: store, lister: lister, log: log, macs: macs)
    }

    private static func shell(_ id: String, _ command: String, pid: Int = 11, ago: Int = 240, output: String = "/tmp/x.output") -> String {
        #"{"id":"\#(id)","pid":\#(pid),"started":\#(Int(now) - ago),"command":"\#(command)","background":true,"output":"\#(output)"}"#
    }
    private static let agents = #"[{"state":"running","id":"a1","type":"worker","description":"Fix the parser","started":\#(Int(now) - 120),"run_in_background":true},{"state":"running","id":"a0","type":"worker","description":"Older","started":\#(Int(now) - 600),"run_in_background":true},{"state":"done","id":"a9","type":"worker","description":"Done"}]"#
    private static func full(shells: String? = shell("b1", "npm test") + "," + shell("b2", "sleep 9", pid: 12), agents: String? = agents, name: String = "api",
                             viewing: String = "main") -> String {
        #"{"name":"\#(name)","alias":"","state":"idle","version":"1.310.0","cwd":"/Users/other/api","transcript_path":"/Users/other/t.jsonl","viewing":"\#(viewing)""#
            + (shells.map { #","shells":[\#($0)]"# } ?? "") + (agents.map { #","subagents":\#($0)"# } ?? "") + "}"
    }
    private static func answer(_ rows: String...) -> String {
        "[" + (rows + [full(shells: shell("z1", "of another session"), agents: "[]", name: "web")]).joined(separator: ",") + "]"
    }

    private func shells(_ l: XrayFarList, _ r: Rig) -> XrayBottomShells { XrayBottomShells(far: l.shown(r.m, .shells), now: Self.now) }
    private func agents(_ l: XrayFarList, _ r: Rig) -> XrayBottomAgents { XrayBottomAgents(far: l.shown(r.m, .agents), now: Self.now) }
    /// A list in sight and answered.
    private func open(_ r: Rig, _ t: XrayTarget = XrayFarListsTests.far) -> XrayFarList {
        let l = XrayFarList(t)
        l.show(r.m)
        r.macs.answer(0, Self.answer(Self.full()))
        return l
    }

    // MARK: R33, the lists

    func testTheRowsAreALocalSessionsRows() throws {
        let r = rig()
        defer { r.m.close() }
        let l = open(r)
        defer { l.hide() }
        XCTAssertEqual(r.macs.runs.args, [Self.lsArgs])
        XCTAssertEqual(r.macs.runs.dch, [Self.dch])
        XCTAssertEqual(r.macs.runs.bounds, [DchCommand.remoteTimeout])
        let sh = shells(l, r), a = agents(l, r)
        XCTAssertEqual(sh.lines?.map(\.title), ["npm test", "sleep 9"], "that session's alone")
        XCTAssertEqual(sh.lines?.map(\.age), ["4m", "4m"])
        XCTAssertEqual(sh.lines?.map(\.label), ["background", "background"])
        XCTAssertEqual(sh.lines?.compactMap(\.shell).map(\.stoppable), [true, true])
        XCTAssertEqual(sh.lines?.compactMap(\.shell).map(\.key), [Self.farKey, Self.farKey])
        XCTAssertEqual(a.lines?.map(\.detail), ["Older", "Fix the parser"], "oldest first, as here")
        XCTAssertEqual(a.lines?.map(\.age), ["10m", "2m"])
        XCTAssertEqual(a.finished, 1)
        XCTAssertEqual(a.lines?.compactMap(\.agent).map(\.key), [Self.farKey, Self.farKey])
        XCTAssertNotNil(a.main)
        XCTAssertEqual([l.count(r.m, .agents), l.count(r.m, .shells)], [2, 2])
        XCTAssertEqual(XrayBottomLists.session(r.store.sessions, XrayTarget(name: "api", dir: AgentWindowRemoteRowsTests.dir))?.shells.map(\.command), ["make here"])
    }

    func testAnAgeOfAClockThatIsAheadIsNow() {
        let r = rig(), l = XrayFarList(Self.far)
        defer { r.m.close(); l.hide() }
        l.show(r.m)
        r.macs.answer(0, Self.answer(Self.full(shells: Self.shell("b1", "npm test", ago: -500))))
        XCTAssertEqual(shells(l, r).lines?.map(\.age), ["now"])
    }

    /// A path in a far row names a file there; here it is a real one of this Mac.
    func testNoPathOfThatMacIsKept() throws {
        let dir = tempDir(), file = dir.appendingPathComponent("b1.output")
        try Data("OF THIS MAC".utf8).write(to: file)
        let got = XrayFarWire.row(0, Data(Self.answer(Self.full(shells: Self.shell("b1", "npm test", output: file.path)
            .replacingOccurrences(of: #""background""#, with: #""x":1,"background""#))).utf8), of: Self.far)
        let s = try got.get().session
        XCTAssertEqual(s.shells.map(\.command), ["npm test"])
        XCTAssertTrue(s.shells.allSatisfy { $0.output == nil })
        XCTAssertTrue(s.transcriptPath == nil && s.cwd.isEmpty && s.meta == nil)
        XCTAssertEqual(s, AgentSession(key: s.key, alias: "", activity: 0, state: s.state, agents: 0, version: s.version, subagents: s.subagents,
                                       viewing: s.viewing, shells: s.shells, agent: s.agent), "only what the tabs draw")
        let r = rig()
        defer { r.m.close() }
        let l = XrayFarList(Self.far)
        l.show(r.m)
        defer { l.hide() }
        r.macs.answer(0, Self.answer(Self.full(shells: Self.shell("b1", "npm test", output: file.path))))
        XCTAssertTrue(shells(l, r).lines?.compactMap(\.shell).allSatisfy { $0.output == nil } == true)
        XCTAssertTrue(agents(l, r).lines?.compactMap(\.agent).allSatisfy { $0.transcript == nil } == true)
        let t = tail(l)
        r.macs.answer(0, #"{"ok":true,"text":"of that Mac\n","cut":false}"#)
        XCTAssertEqual(t.text, "of that Mac")
        t.stop()
    }

    func testItAsksAtOpeningAtOtherCountsAndTenSecondsAfterAnAnswer() {
        let r = rig(), l = open(r)
        defer { r.m.close() }
        XCTAssertEqual(r.macs.live.map(\.seconds), [XrayFarList.every])
        l.looked(l.look(r.m))
        r.says(Self.window(Self.listed("studio.local")))
        l.looked(l.look(r.m))
        XCTAssertEqual(r.macs.held.count, 0, "the same counts")
        r.says(Self.window(Self.listed("studio.local", shells: 3)))
        l.looked(l.look(r.m))
        XCTAssertEqual(r.macs.held.count, 1, "another count")
        XCTAssertEqual(r.macs.live.count, 0, "its wait is over")
        r.says(Self.window(Self.listed("studio.local", shells: 4)))
        l.looked(l.look(r.m))
        XCTAssertEqual(r.macs.held.count, 1, "one call at a time")
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertEqual(r.macs.held.count, 1, "once more: the count moved while it ran")
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertEqual(r.macs.held.count, 0)
        r.macs.fire(XrayFarList.every)
        XCTAssertEqual(r.macs.held.count, 1)
        l.hide()
        XCTAssertEqual(r.macs.live.count, 0)
        XCTAssertTrue(r.macs.runs.args.allSatisfy { $0 == Self.lsArgs })
    }

    func testClosedWhileACallRunsItsAnswerIsDropped() {
        let r = rig(), l = XrayFarList(Self.far)
        defer { r.m.close() }
        l.show(r.m)
        l.hide()
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertTrue(l.row == nil && l.problem == nil, "a late answer")
        XCTAssertEqual([r.macs.live.count, r.macs.held.count], [0, 0], "nothing goes on")
        l.show(r.m)
        XCTAssertEqual(r.macs.held.count, 1, "opened again")
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertEqual(shells(l, r).lines?.count, 2)
        l.hide()
        weak var gone: XrayFarList?
        do {
            let other = XrayFarList(Self.far)
            other.show(r.m)
            gone = other
        }
        XCTAssertTrue(gone == nil, "a call keeps no list")
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertEqual(r.macs.live.count, 0)
    }

    func testAHiddenWindowAsksNothingAndAShownOneAtOnce() {
        let r = rig(), l = open(r), t = tail(l)
        defer { r.m.close() }
        r.macs.answer(0, #"{"ok":true,"text":"one"}"#)
        XCTAssertEqual(r.macs.live.count, 2)
        r.m.setVisible(false)
        l.turned()
        XCTAssertEqual([r.macs.live.count, r.macs.held.count], [0, 0], "no wait, no call")
        r.m.setVisible(true)
        l.turned()
        XCTAssertEqual(r.macs.held.count, 1)
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertEqual(r.macs.held.count, 1, "the open row's text too")
        t.stop()
        l.hide()
    }

    func testTwoPanelsOnOneMacGiveOneCallAtATime() {
        let r = rig(), a = XrayFarList(Self.far), b = XrayFarList(Self.far), c = XrayFarList(Self.third)
        defer { r.m.close() }
        a.show(r.m)
        b.show(r.m)
        XCTAssertEqual(r.macs.held.count, 1)
        c.show(r.m)
        XCTAssertEqual(r.macs.held.count, 2, "another Mac has its own line")
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertTrue(a.row != nil && b.row == nil && c.row == nil)
        r.macs.answer(0, Self.answer(Self.full(shells: "", agents: "[]")))
        XCTAssertEqual(shells(c, r).lines, [], "a third Mac's own")
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertTrue(b.row != nil)
        XCTAssertEqual(r.macs.runs.args, [Self.lsArgs, ["--host", "mini", "--ls-json"], Self.lsArgs])
        for l in [a, b, c] { l.hide() }
    }

    func testAnOldDchThereIsAskedOnceForAPanel() {
        let r = rig(), l = XrayFarList(Self.far)
        defer { r.m.close() }
        l.show(r.m)
        r.macs.answer(6, "")
        XCTAssertTrue(shells(l, r).lines == nil)
        XCTAssertEqual(shells(l, r).unknownText, "Update Prosper or dch on that Mac to see them here.")
        l.hide()
        l.show(r.m)
        l.ask()
        XCTAssertEqual([r.macs.held.count, r.macs.live.count], [0, 0], "not again in this panel")
        l.hide()
        let anew = XrayFarList(Self.far)
        anew.show(r.m)
        XCTAssertEqual(r.macs.held.count, 1, "opened anew")
        anew.hide()
    }

    func testAnAnswerThatIsNoneKeepsTheLastRowsQuiet() {
        for (status, out) in [(4, ""), (7, "[{"), (-1, ""), (0, #"[{"name":"api","she"#), (1, "")] as [(Int32, String)] {
            let r = rig(), l = XrayFarList(Self.far)
            l.show(r.m)
            r.macs.answer(status, out)
            let none = shells(l, r)
            XCTAssertTrue(none.lines == nil, "\(status)")
            XCTAssertEqual(none.unknownText.contains("does not answer"), [4, 7, -1].contains(status), "\(status)")
            r.macs.fire(XrayFarList.every)
            r.macs.answer(0, Self.answer(Self.full()))
            XCTAssertEqual(shells(l, r).lines?.map(\.quiet), [false, false])
            r.macs.fire(XrayFarList.every)
            r.macs.answer(status, out)
            let sh = shells(l, r), a = agents(l, r)
            XCTAssertEqual(sh.lines?.map(\.quiet), [true, true], "\(status)")
            XCTAssertTrue(sh.lines?.allSatisfy { $0.shell == nil } == true && a.lines?.allSatisfy { $0.agent == nil } == true && a.main == nil, "nothing to press")
            XCTAssertEqual(r.macs.live.count, 1, "it goes on asking")
            l.hide()
            r.m.close()
        }
    }

    func testATooLargeAnswerIsNotKnownAndNotReadAgain() {
        let r = rig(), l = open(r)
        defer { r.m.close(); l.hide() }
        r.macs.fire(XrayFarList.every)
        r.macs.answer(DchCommand.overCap, "")
        XCTAssertTrue(shells(l, r).lines == nil)
        XCTAssertEqual(shells(l, r).unknownText, "Shells are not known: that Mac's answer could not be read.")
        XCTAssertEqual(r.macs.live.count, 0)
    }

    func testAnEmptyListIsNotAnUnknownOne() {
        let r = rig(), l = XrayFarList(Self.far)
        defer { r.m.close(); l.hide() }
        l.show(r.m)
        XCTAssertTrue(l.shown(r.m, .shells).loading)
        r.macs.answer(0, Self.answer(Self.full(shells: "", agents: "[]")))
        XCTAssertEqual(shells(l, r).lines, [])
        XCTAssertEqual(agents(l, r).lines, [])
        r.macs.fire(XrayFarList.every)
        r.macs.answer(4)
        XCTAssertTrue(shells(l, r).lines == nil, "none is said of now alone")
        r.macs.fire(XrayFarList.every)
        r.macs.answer(0, Self.answer(Self.full(shells: nil, agents: nil)))
        XCTAssertTrue(shells(l, r).lines == nil && agents(l, r).lines == nil)
        XCTAssertEqual(shells(l, r).unknownText, "Shells are not reported for this session.")
        r.macs.fire(XrayFarList.every)
        r.macs.answer(0, Self.answer())
        XCTAssertEqual(shells(l, r).unknownText, "Shells are not known: that Mac no longer lists this session.")
    }

    func testAStaleSessionIsQuietAndNotAsked() {
        let r = rig(), l = open(r)
        defer { r.m.close(); l.hide() }
        r.says(Self.window(Self.listed("studio.local", stale: true)))
        l.looked(l.look(r.m))
        XCTAssertEqual([r.macs.held.count, r.macs.live.count], [0, 0])
        XCTAssertEqual(shells(l, r).lines?.map(\.label), ["Stale", "Stale"])
        XCTAssertTrue(shells(l, r).lines?.allSatisfy { $0.shell == nil } == true)
        r.says(Self.window(Self.listed("studio.local")))
        l.looked(l.look(r.m))
        XCTAssertEqual(r.macs.held.count, 1, "it answers again")
        r.says(Self.window())
        l.looked(l.look(r.m))
        XCTAssertEqual(agents(l, r).unknownText, "Subagents are not known: that Mac no longer lists this session.")
        XCTAssertTrue(agents(l, r).lines == nil)
    }

    func testAnOlderDchHereAndAShimAskNothing() async {
        let r = rig(), l = XrayFarList(Self.far)
        defer { r.m.close(); l.hide() }
        r.store.controlDch = DchCommand.Binary(path: Self.dch, version: [1, 305, 9])
        l.show(r.m)
        XCTAssertEqual(r.macs.held.count, 0)
        XCTAssertEqual(shells(l, r).unknownText, "Shells of another Mac are not known here: this Mac needs dch 1.306.0.")
        r.store.controlDch = DchCommand.Binary(path: Self.dch, version: [1, 306, 0])
        l.looked(l.look(r.m))
        r.macs.answer(0, Self.answer(Self.full()))
        XCTAssertEqual(shells(l, r).lines?.compactMap(\.shell).map(\.stoppable), [false, false], "listed, no Stop")
        XCTAssertTrue(agents(l, r).main == nil && agents(l, r).lines?.allSatisfy { $0.agent == nil } == true)
        let calls = r.macs.runs.args.count
        r.m.backendShim = { DchShimBackend(path: "/opt/example/bin/shim", handshake: SessionBackendTests.info(["stop-shell", "view-agent"])) }
        l.looked(l.look(r.m))
        XCTAssertEqual([r.macs.held.count, r.macs.live.count], [0, 0], "a shim asks no other Mac")
        XCTAssertEqual(shells(l, r).unknownText, "Shells of another Mac are not offered by the dch shim.")
        let stop = await r.m.stopShell(Self.farKey, id: "b1"), view = await r.m.viewAgent(Self.farKey, id: "a1")
        XCTAssertEqual(stop, AgentIsland.shimRefusal)
        XCTAssertEqual(view, .refused(AgentIsland.shimRefusal))
        XCTAssertEqual(r.macs.runs.args.count, calls)
    }

    // MARK: R33, the text

    private func tail(_ l: XrayFarList, _ id: String? = "b1", agent: Bool = false) -> XrayFarTail {
        let t = XrayFarTail(l, id: id, agent: agent)
        t.start()
        return t
    }

    func testAnOpenRowsTextIsCleanedAsALocalOneAndAskedEveryFiveSeconds() {
        let r = rig(), l = open(r)
        defer { r.m.close(); l.hide() }
        let t = tail(l)
        XCTAssertTrue(t.text == nil)
        r.macs.answer(0, #"{"ok":true,"text":"\u001b[31mred\u001b[0m\r\nab\u202Ecd\n50%\r100%\n","cut":false}"#)
        XCTAssertEqual(r.macs.runs.args.last, ["--host", "studio.local", "--tail", "api", "--shell", "b1", "--json"])
        XCTAssertEqual(t.text, "red\nabcd\n100%")
        r.macs.fire(XrayFarTail.every)
        let many = (1...3000).map { "line \($0)" }.joined(separator: "\\n")
        r.macs.answer(0, #"{"ok":true,"text":"\#(many)","cut":true}"#)
        XCTAssertEqual(t.text?.split(separator: "\n").count, XrayShellTail.maxLines)
        XCTAssertEqual(t.text?.hasSuffix("line 3000"), true)
        r.macs.fire(XrayFarTail.every)
        r.macs.answer(7)
        XCTAssertEqual(t.text?.hasSuffix("line 3000"), true, "what was read stays")
        r.macs.fire(XrayFarTail.every)
        t.stop()
        r.macs.answer(0, #"{"ok":true,"text":"late"}"#)
        XCTAssertEqual(t.text?.hasSuffix("line 3000"), true, "closed: a late answer is dropped")
        XCTAssertEqual(r.macs.live.map(\.seconds), [XrayFarList.every])
    }

    func testATextThatDoesNotCome() {
        let r = rig(), l = open(r)
        defer { r.m.close(); l.hide() }
        for (status, out, says) in [(1, #"{"ok":false,"reason":"not_found"}"#, XrayShellTail.unavailable), (0, #"{"ok":tr"#, XrayShellTail.unavailable),
                                    (DchCommand.overCap, "", XrayShellTail.unavailable), (4, "", XrayFarTail.silent),
                                    (0, #"{"ok":true,"text":""}"#, XrayShellTail.empty)] as [(Int32, String, String)] {
            let t = tail(l)
            r.macs.answer(status, out)
            XCTAssertEqual(t.text, says, "\(status) \(out)")
            t.stop()
        }
        let t = tail(l)
        r.macs.answer(6)
        XCTAssertEqual(t.text, XrayFarTail.old)
        let other = tail(l, "b2")
        XCTAssertEqual(other.text, XrayFarTail.old)
        XCTAssertEqual(r.macs.held.count, 0, "said once, not asked again")
        t.stop(); other.stop()
    }

    func testAnAgentsTranscriptIsShownAsALocalOne() {
        let r = rig(), l = open(r)
        defer { r.m.close(); l.hide() }
        let t = tail(l, "a1", agent: true)
        let line = #"{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Reading it first.\"}]}}"#
        r.macs.answer(0, #"{"ok":true,"text":"half a line\n\#(line)\n","cut":true}"#)
        XCTAssertEqual(r.macs.runs.args.last, ["--host", "studio.local", "--tail", "api", "--agent", "a1", "--json"])
        XCTAssertEqual(t.text, "Reading it first.")
        t.stop()
    }

    func testAnIdDchWouldNotTakeStartsNoProgram() async {
        let r = rig(), l = open(r)
        defer { r.m.close(); l.hide() }
        let calls = r.macs.runs.args.count
        for id in ["", "-x", "main", String(repeating: "a", count: 64), "a/b", "a\nb", "\u{E9}"] {
            XCTAssertFalse(XrayFarWire.idOK(id), id)
            let t = tail(l, id)
            XCTAssertEqual(t.text, XrayShellTail.unavailable, id)
            t.stop()
            let stop = await r.m.stopShell(Self.farKey, id: id), view = await r.m.viewAgent(Self.farKey, id: id)
            XCTAssertEqual(stop, "not a shell dch can name", id)
            XCTAssertEqual(view, .refused("not an agent dch can name"), id)
        }
        XCTAssertTrue(XrayFarWire.idOK(String(repeating: "a", count: 63)) && XrayFarWire.idOK("B-1_2.x"))
        XCTAssertEqual(r.macs.held.count, 0)
        XCTAssertEqual(r.macs.runs.args.count, calls)
        r.macs.fire(XrayFarList.every)
        r.macs.answer(0, Self.answer(Self.full(shells: Self.shell("-x", "npm test"), agents: Self.agents.replacingOccurrences(of: #""a1""#, with: #""a/1""#))))
        XCTAssertEqual(shells(l, r).lines?.compactMap(\.shell).map(\.stoppable), [false])
        XCTAssertEqual(agents(l, r).lines?.map { $0.agent?.id }, ["a0", nil])
    }

    // MARK: R34

    /// A panel of the far session whose verbs go to `r`.
    private func panel(_ r: Rig) -> XrayPanelModel {
        let p = XrayPanelModel(target: Self.far, tab: .search), m = r.m
        p.stopShell = { await m.stopShell($0, id: $1) }
        p.viewAgent = { await m.viewAgent($0, id: $1) }
        p.farList.show(m)
        r.macs.answer(0, Self.answer(Self.full()))
        return p
    }

    func testStopAndTheSwitchGoToThatMacAlone() async {
        let r = rig(), p = panel(r), open = XrayBottomOpener(panel: p)
        defer { r.m.close(); p.farList.hide() }
        let local = AgentWindowD1Tests.now   // the local seams must stay silent
        r.m.stopShellRun = { _, _, _ in XCTFail("a local stop \(local)"); return nil }
        r.m.viewAgentRun = { _, _, _ in XCTFail("a local switch"); return nil }
        r.macs.runs.reply { _ in (0, Data(#"{"name":"api","id":"b1","result":"ok"}"#.utf8)) }
        let why = await open.stop(Self.farKey, "b1")
        XCTAssertTrue(why == nil)
        XCTAssertEqual(r.macs.runs.args.last, ["--host", "studio.local", "--stop-shell", "api", "b1", "--json"])
        XCTAssertEqual(r.macs.runs.bounds.last, AgentWindowModel.stopShellTimeout + AgentRemoteActions.linkSlack)
        XCTAssertEqual(r.macs.held.count, 1, "the list is asked after it")
        r.macs.answer(0, Self.answer(Self.full()))
        r.macs.runs.reply { _ in (0, Data(#"{"name":"api","result":"switched"}"#.utf8)) }
        let a = await open.view(Self.farKey, "a1")
        XCTAssertEqual(a, .shown("a1"))
        XCTAssertEqual(r.macs.runs.args.last, ["--host", "studio.local", "--view-agent", "api", "a1", "--json"])
        let main = await open.view(Self.farKey, nil)
        XCTAssertEqual(main, .shown("main"))
        XCTAssertEqual(r.macs.runs.args.last, ["--host", "studio.local", "--view-agent", "api", "main", "--json"])
        XCTAssertTrue(r.macs.runs.args.allSatisfy { $0.starts(with: ["--host", "studio.local"]) }, "never a third Mac's, never this one's")
    }

    func testARefusalAndNoAnswerOfThatMac() async {
        let r = rig(), p = panel(r), open = XrayBottomOpener(panel: p)
        defer { r.m.close(); p.farList.hide() }
        r.macs.runs.reply { _ in (6, Data()) }
        let old = await open.stop(Self.farKey, "b1"), oldView = await open.view(Self.farKey, "a1")
        XCTAssertEqual(old, AgentWindowModel.farOld)
        XCTAssertEqual(oldView, .refused(AgentWindowModel.farOld))
        for status in [4, 7, -1] as [Int32] {
            r.macs.runs.reply { _ in (status, Data()) }
            let none = await open.stop(Self.farKey, "b1"), view = await open.view(Self.farKey, "a1")
            XCTAssertEqual(view, .unanswered, "\(status)")
            var s = XrayShellStop()
            s.far = true
            s.ask()
            XCTAssertTrue(s.confirm())
            s.finish(none)
            XCTAssertEqual(s.phase, .unanswered, "\(status): never failed")
            XCTAssertEqual(s.line, AgentWindowModel.farSilence)
            var sw = XrayAgentSwitch()
            XCTAssertTrue(sw.begin("a1", key: Self.farKey))
            sw.finish(view)
            XCTAssertEqual(sw.line, AgentWindowModel.farSilence)
        }
        r.macs.runs.reply { _ in (1, Data(#"{"name":"api","id":"b1","result":"failed","reason":"survived"}"#.utf8)) }
        let survived = await open.stop(Self.farKey, "b1")
        XCTAssertEqual(survived, "its processes did not end")
        r.macs.runs.reply { _ in (0, Data(#"{"name":"api","res"#.utf8)) }
        let half = await open.stop(Self.farKey, "b1")
        XCTAssertEqual(half, "unexpected answer from dch")
        var here = XrayAgentSwitch()
        XCTAssertTrue(here.begin("a1", key: Self.hereKey))
        here.finish(.unanswered)
        XCTAssertEqual(here.line, AgentWindowModel.viewAgentNoAnswer, "a local one's words stay")
    }

    func testWhatIsGoneAtThePressIsNotSent() async {
        let r = rig(), p = panel(r), open = XrayBottomOpener(panel: p)
        defer { r.m.close(); p.farList.hide() }
        r.macs.fire(XrayFarList.every)
        r.macs.answer(0, Self.answer(Self.full(shells: Self.shell("b2", "sleep 9"), agents: "[]")))
        let calls = r.macs.runs.args.count
        let shell = await open.stop(Self.farKey, "b1"), agent = await open.view(Self.farKey, "a1")
        XCTAssertEqual(shell, "the shell already ended")
        XCTAssertEqual(agent, .refused("the agent already ended"))
        r.says(Self.window(Self.listed("studio.local", stale: true)))
        let stale = await open.stop(Self.farKey, "b2")
        XCTAssertEqual(stale, "that Mac does not answer")
        r.says(Self.window())
        let left = await open.stop(Self.farKey, "b2"), main = await open.view(Self.farKey, nil)
        XCTAssertEqual(left, "no such session")
        XCTAssertEqual(main, .refused("no such session"))
        XCTAssertEqual(r.macs.runs.args.count, calls, "nothing was sent")
        XCTAssertEqual(AgentWindowModel.farName("a:b"), AgentRemoteActions.colonReason)
        XCTAssertTrue(AgentWindowModel.farName("-x") != nil && AgentWindowModel.farName("api") == nil)
    }

    // MARK: The process

    /// The default runner on a stand-in program: a call nobody waits for is ended, and the next one starts after it.
    func testACallNobodyWaitsForIsEnded() async throws {
        let dir = tempDir(), sh = dir.appendingPathComponent("slow"), macs = XrayFarMacs()
        try Data("#!/bin/sh\nif [ \"$2\" = slow ]; then echo x > \"$0.up\"; exec /bin/sleep 8; fi\necho \"$2\"\n".utf8).write(to: sh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sh.path)
        macs.run = XrayFarMacs.process
        final class Got: @unchecked Sendable { var said: [String] = [] }   // the main thread alone
        let got = Got()
        let slow = macs.ask("slow", dch: sh.path, ["--ls-json"], max: 1000) { _, _ in { got.said.append("late") } }
        let up = sh.path + ".up", begun = Date()
        while !FileManager.default.fileExists(atPath: up), Date().timeIntervalSince(begun) < 6 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: up))
        let next = macs.ask("slow", dch: "/usr/bin/true", ["--ls-json"], max: 1000) { s, _ in { got.said.append("next \(s)") } }
        let at = Date()
        slow.cancel()
        while got.said.isEmpty, Date().timeIntervalSince(at) < 6 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(got.said, ["next 0"])
        XCTAssertLessThan(Date().timeIntervalSince(at), 5, "ended, not waited for")
        next.cancel()
    }

    // MARK: Drawn

    func testTheTabsAreAskedOnlyInSightAndDrawTheRows() throws {
        let r = rig(), pane = XrayBottomPane.shared
        defer { r.m.close() }
        pane.tab = .prs
        if pane.collapsed { pane.reset() }
        let ax = AXTreeSupport.axOn()
        defer { ax() }
        let p = XrayPanelModel(target: Self.far, tab: .search)
        for still in [true, false] {
            pane.tab = .prs
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(panel: p, target: Self.far, store: r.store, total: 400, alone: true, far: r.m)
                .environment(\._accessibilityReduceMotion, still), CGSize(width: 640, height: 400))
            defer { win.contentView = nil; win.close() }
            func reads(_ word: String) -> Bool { AXTreeSupport.poll(host) { $0.contains { $0.named(word) } }.contains { $0.named(word) } }
            func settle() { for _ in 0..<4 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() } }
            XCTAssertTrue(reads("Shells, 2 running"), "the window's own count")
            settle()
            XCTAssertEqual(r.macs.held.count, 0, "another tab: nothing asked")
            pane.show(.shells)
            settle()
            XCTAssertEqual(r.macs.held.count, 1)
            r.macs.answer(0, Self.answer(Self.full(shells: Self.shell("b1", "npm test"))))
            XCTAssertTrue(reads("Stop npm test"))
            XCTAssertTrue(reads("Shells, 1 running"), "its rows")
            pane.show(.agents)
            settle()
            XCTAssertEqual(r.macs.held.count, 0, "the same answer")
            XCTAssertTrue(reads("Show Fix the parser"))
            r.macs.fire(XrayFarList.every)
            pane.show(.prs)
            settle()
            XCTAssertEqual(r.macs.live.count, 0)
            r.macs.answer(0, Self.answer(Self.full()))
            XCTAssertTrue(p.farList.row == nil && r.macs.live.isEmpty, "late, and nothing goes on")
            pane.show(.shells)
            settle()
            XCTAssertEqual(r.macs.held.count, 1)
            pane.fold(top: false, true)
            settle()
            r.macs.answer(0, Self.answer(Self.full()))
            XCTAssertTrue(p.farList.row == nil && r.macs.live.isEmpty, "folded")
            pane.tab = .prs
            pane.reset()
            settle()
        }
    }
}
