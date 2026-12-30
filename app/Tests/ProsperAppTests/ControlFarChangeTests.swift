import AppKit
import os
import ProsperControl
import ProsperEngine
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #3341: sessions.rename, stop, restart and focus with `host`, through ControlRegistry.reply as the channel's calls go.
/// Fakes only: the list of the other Macs is JSON, the runner a recorder that refuses a session it holds
/// (DchActionRunner.conflicts), terminals are recorded; no dch, no host, a window that is never shown.
@MainActor
final class ControlFarChangeTests: XCTestCase {
    private typealias Rows = AgentWindowRemoteRowsTests

    /// The island's one runner: a call holds its session until it ends, whichever set started it.
    private final class Runner {
        var calls: [(key: AgentSessionKey, dch: String, args: [String])] = []
        var dones: [@Sendable (DchActionResult) -> Void] = []
        var held: Set<AgentSessionKey> = []
        var args: [[String]] { calls.map(\.args) }
        func start(_ key: AgentSessionKey, _ dch: String, _ args: [String], _ done: @escaping @Sendable (DchActionResult) -> Void) -> Bool {
            guard held.insert(key).inserted else { return false }
            calls.append((key, dch, args))
            dones.append(done)
            return true
        }
    }

    private final class Lists: @unchecked Sendable {
        private let lock = NSLock()
        private var _json = "", _calls: [[String]] = []
        var json: String { get { lock.withLock { _json } } set { lock.withLock { _json = newValue } } }
        var calls: [[String]] { lock.withLock { _calls } }
        func hit(_ args: [String]) -> (status: Int32, out: Data) { lock.withLock { _calls.append(args); return (0, Data(_json.utf8)) } }
    }

    private var runner = Runner(), lists = Lists(), list = AgentRemoteSessions(), store: AgentIslandStore!
    private var local: [String] = [], shows = 0
    private var notices: [(text: ControlNoticeContent, undo: (@MainActor () -> Void)?, session: ControlNoticeSession?)] = []
    private var log = ControlChanges(), restore: () -> Void = {}

    override func setUp() async throws {
        _ = ThemeStore.shared
        let s = (ControlSessions.islandStore, ControlSessions.model, ControlSessions.showWindow, ControlFar.remotes, ControlFar.run)
        let e = (ControlFar.noWindow.start, ControlSessionsEdit.rename, AgentPaneLayout.splitsEnabled)
        restore = {
            (ControlSessions.islandStore, ControlSessions.model, ControlSessions.showWindow, ControlFar.remotes, ControlFar.run) = s
            (ControlFar.noWindow.start, ControlSessionsEdit.rename, AgentPaneLayout.splitsEnabled) = e
            ControlFar.noWindow.close()
        }
        AgentPaneLayout.splitsEnabled = true
        let runner = runner, lists = lists, list = list
        store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        store.sessions = [Rows().session("api")]
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 310, 0])
        let st = store!
        ControlSessions.islandStore = { st }
        ControlSessions.model = { nil }
        ControlSessions.showWindow = { [weak self] in self?.shows += 1; return nil }
        ControlSessionsEdit.rename = { [weak self] s, to in self?.local.append("rename \(s.name) \(to)"); return true }
        ControlFar.remotes = { list }
        ControlFar.run = { _, args, _ in lists.hit(args) }
        ControlFar.noWindow.start = { key, dch, args, _, _, done in runner.start(key, dch, args, done) }
        list.remoteFollowVersion = { nil }
        list.remoteAfter = { _, _ in }
        log.present = { [weak self] in self?.notices.append(($0, $1, $2)) }
        lists.json = Self.both
    }

    override func tearDown() async throws { restore() }

    private static func row(_ name: String = "api", _ host: String = "studio.local", alias: String = "", state: String = "idle", stale: Bool = false) -> String {
        #"{"name":"\#(name)","alias":"\#(alias)","host":"\#(host)","state":"\#(state)","stale":\#(stale),"cwd":"/Users/example/far","agent":"claude"}"#
    }
    private static func all(_ rows: String...) -> String {
        #"{"sessions":["# + rows.joined(separator: ",") + #"],"hosts":[{"host":"studio.local","stale":false},{"host":"mini.local","stale":false}]}"#
    }
    private static let both = all(row(), row("api", "mini.local"), row("web"))

    /// A window on `json`, its row clicks and its runner recorded; ctl finds it until `forget`.
    private func window(_ json: String = "[\(row()),\(row("api", "mini.local")),\(row("web"))]") -> (m: AgentWindowModel, lister: Rows.Lister, log: Rows.Log) {
        let lister = Rows.Lister(json), runner = runner
        let (m, st, tlog) = Rows().model(lister, sessions: [Rows().session("api")], layouts: AgentWindowD1Tests().layoutSuite())
        st.controlDch = store.controlDch
        store = st
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        m.farActions.start = { key, dch, args, _, _, done in runner.start(key, dch, args, done) }
        m.stopSession = { [weak self] in self?.local.append("stop \($0.name)"); return true }
        m.restartSession = { [weak self] s, _ in self?.local.append("restart \(s.name)"); return true }
        m.renameSession = { [weak self] s, to in self?.local.append("rename \(s.name) \(to)"); return true }
        ControlSessions.model = { m }
        ControlSessions.showWindow = { [weak self] in self?.shows += 1; return m }
        ControlFar.remotes = { m.remotes }
        addTeardownBlock { @MainActor in m.close() }
        return (m, lister, tlog)
    }

    private func call(_ cmd: String, _ args: [String: String]) async -> ControlReply {
        var r = ControlRegistry.standard()
        r.changeLog = log
        return await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args.mapValues { .string($0) })))
    }
    private func far(_ verb: String, _ name: String = "api", host: String = "studio.local", _ more: [String: String] = [:]) async -> ControlReply {
        var a = ["name": name, "host": host].merging(more) { $1 }
        if verb == "rename", a["to"] == nil { a["to"] = "Front" }
        return await call("sessions.\(verb)", a)
    }
    private func until(_ holds: () -> Bool, _ line: UInt = #line) async {
        for _ in 0..<4_000 where !holds() { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(holds(), line: line)
    }
    /// Call `i` ends with `r`, delivered on main.
    private func end(_ i: Int, _ r: DchActionResult) async throws {
        let done = try XCTUnwrap(runner.dones.indices.contains(i) ? runner.dones[i] : nil, "call \(i)")
        runner.held.remove(runner.calls[i].key)
        done(r)
        let e = expectation(description: "main queue")
        DispatchQueue.main.async { e.fulfill() }
        await fulfillment(of: [e], timeout: 5)
    }
    private static func result(_ verb: String, _ result: String = "ok") -> DchActionResult {
        let l = #"{"name":"api","verb":"\#(verb)","result":"\#(result)","reason":"x","detail":"why\u202e"}"#
        return DchActionResult(status: result == "ok" ? 0 : 1, json: [AgentIsland.jsonLine(l)].compactMap { $0 })
    }
    private static let argv: [String: [String]] = [
        "rename": ["--host", "studio.local", "-m", "api", "Front"],
        "stop": ["--host", "studio.local"] + (AgentIsland.stopArgs(["api"]) ?? []),
        "restart": ["--host", "studio.local", "--restart", "api", "--include-agents", "--json"],
    ]

    // MARK: Which session

    func testEachRunsOnThatMacAloneWithTheSidebarsArgv() async throws {
        XCTAssertEqual(Self.argv["stop"]?.prefix(4), ["--host", "studio.local", "--stop", "api"])
        for (i, verb) in ["rename", "stop", "restart"].enumerated() {
            let r = await far(verb)
            XCTAssertEqual(r.result, .string("api"), "\(verb) \(r.error ?? "")")
            XCTAssertEqual(runner.args.last, Self.argv[verb])
            XCTAssertEqual(runner.calls.last?.key, AgentSessionKey(dir: "@studio.local", name: "api"))
            XCTAssertEqual(runner.calls.last?.dch, "/fake/dch")
            try await end(i, verb == "rename" ? DchActionResult(status: 0) : Self.result(verb))
        }
        XCTAssertEqual(runner.calls.count, 3)
        XCTAssertEqual(local, [], "never the namesake here")
        XCTAssertEqual(notices.map(\.text.title), ["api on studio is being renamed to Front", "api on studio is stopping", "api on studio is restarting"])
        XCTAssertTrue(notices.allSatisfy { $0.session == ControlNoticeSession(name: "api", mac: .other("studio.local")) }, "a click opens that Mac's")
        XCTAssertEqual(notices.map { $0.undo != nil }, [true, false, false])
        XCTAssertEqual(shows, 0)
    }

    func testAHostNobodyListsIsRefusedAndNothingRuns() async {
        _ = window()
        for verb in ["rename", "stop", "restart", "focus"] {
            for host in ["", "nope", "-x", "studio", "studio.local ", "studio.local:api"] {
                let r = await far(verb, host: host)
                XCTAssertEqual(r.error, "no other Mac is known as \"\(host)\" (remote.list lists them)", "\(verb) \(host)")
            }
            let gone = await far(verb, "nope")
            XCTAssertEqual(gone.error, "no live session named nope on studio.local (sessions.list with host lists them)", verb)
        }
        XCTAssertEqual(runner.calls.count + local.count + shows + notices.count, 0)
    }

    /// Without host this Mac alone: the replies and the notices as they were, and no list is asked for.
    func testWithoutAHostOnlyThisMacIsLookedAt() async {
        _ = window()
        for (verb, title) in [("stop", "api stopped"), ("restart", "api restarted"), ("rename", "api renamed to Front")] {
            let r = await call("sessions.\(verb)", verb == "rename" ? ["name": "api", "to": "Front"] : ["name": "api"])
            XCTAssertEqual(r.result, .string("api"), verb)
            XCTAssertEqual(notices.last?.text.title, title)
            XCTAssertEqual(notices.last?.session == nil, true, verb)
            for name in ["web", "studio.local:api"] {
                let no = await call("sessions.\(verb)", verb == "rename" ? ["name": name, "to": "Front"] : ["name": name])
                XCTAssertEqual(no.error, "no live session named \(name) (sessions.list lists them)", verb)
            }
        }
        let split = await call("sessions.focus", ["name": "studio.local:api"])
        XCTAssertEqual(split.error, "no live session named studio.local:api (sessions.list lists them)")
        XCTAssertEqual(local, ["stop api", "restart api", "rename api Front"])
        XCTAssertEqual(runner.calls.count + lists.calls.count, 0)
    }

    /// The registry's synchronous way knows no host, so it never takes the namesake here instead.
    func testTheSynchronousWayRefusesAHost() {
        _ = window()
        let r = ControlRegistry.standard()
        for verb in ["restart", "focus", "stop", "rename"] {
            XCTAssertThrowsError(try r.commands["sessions.\(verb)"]?.run(r, ["name": .string("api"), "host": .string("studio.local"), "to": .string("x")]), verb)
            XCTAssertEqual(r.commands["sessions.\(verb)"]?.args["host"], DCHControl.host, verb)
        }
        XCTAssertEqual(local.count + shows, 0)
    }

    func testAnEngineChangesNoSessionOfAnotherMac() async {
        let port = EngineControlSessionsTests.FakePort()
        var r = ControlRegistry()
        DCHControl.register(&r, port: port)
        for verb in ["restart", "stop", "rename"] {
            let args = ["name": "api", "host": "studio.local"].merging(verb == "rename" ? ["to": "x"] : [:]) { $1 }
            let a = await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: "sessions.\(verb)", args: args.mapValues { .string($0) })))
            XCTAssertEqual(a.error, "sessions of another Mac are not changed here: leave out host", verb)
        }
        XCTAssertEqual(port.calls, [])
    }

    // MARK: Refusals

    func testWhatTheMenuRefusesIsTheCommandsErrorInItsWords() async throws {
        let (m, lister, tlog) = window()
        func now(_ json: String) { lister.answer(json); tlog.clock += AgentWindowModel.remoteEvery; m.refresh() }
        let names = ["rename": "Rename", "stop": "Stop", "restart": "Restart agent"]
        now("[\(Self.row("a:b")),\(Self.row("api", stale: true))]")
        for (verb, title) in names {
            let colon = await far(verb, "a:b")
            XCTAssertEqual(colon.error, #"Not run: \#(title) (its name has ":")"#)
            let stale = await far(verb)
            XCTAssertEqual(stale.error, "Not run: that Mac does not answer", verb)
        }
        now("[\(Self.row())]")
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 40, 0])
        for (verb, title) in names {
            let old = await far(verb)
            XCTAssertEqual(old.error?.hasPrefix("Not run: Controls needs dch 1."), true, "\(title) \(old.error ?? "")")
        }
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 310, 0])
        store.shim = DchShimBackend(path: "/fake/shim", handshake: SessionBackendTests.info(["restart", "stop"]))
        for verb in ["rename", "stop", "restart", "focus"] {
            let shim = await far(verb)
            XCTAssertEqual(shim.error?.contains(AgentIsland.shimRefusal), true, "\(verb) \(shim.error ?? "")")
        }
        store.shim = nil
        now("[\(Self.row("web"))]")
        for verb in ["rename", "stop", "restart"] {
            let gone = await far(verb)
            XCTAssertEqual(gone.error, "no live session named api on studio.local (sessions.list with host lists them)", verb)
        }
        XCTAssertEqual(runner.calls.count + local.count + notices.count + shows, 0)
    }

    func testTheIslandOffIsSaid() async {
        ControlSessions.islandStore = { nil }
        for verb in ["rename", "stop", "restart", "focus"] {
            let r = await far(verb)
            XCTAssertEqual(r.error, ControlSessions.islandOff, verb)
        }
        XCTAssertEqual(runner.calls.count + lists.calls.count, 0)
    }

    func testARestartTakesNoModelOrEffortAndARenameChecksItsTitle() async {
        for more in [["model": "opus"], ["effort": "high"]] {
            let r = await far("restart", "api", more)
            XCTAssertEqual(r.error, ControlFar.launchHere)
        }
        let bad = await far("restart", "api", ["model": "-x"])
        XCTAssertEqual(bad.error?.hasPrefix("argument 'model': "), true)
        let hidden = await far("rename", "api", ["to": "a\u{202e}b"])
        XCTAssertEqual(hidden.error, "to has a control or hidden character")
        lists.json = Self.all(Self.row(alias: "Front"))
        let same = await far("rename", "Front")
        XCTAssertEqual(same.error, "Front on studio is already named Front")
        XCTAssertEqual(runner.calls.count, 0)
    }

    /// The switch turned off while the list is read: nothing runs.
    func testTheSwitchIsReadAgainAfterTheWait() async {
        let was = Preferences.agentControlEnabled, lists = lists
        defer { Preferences.agentControlEnabled = was }
        Preferences.agentControlEnabled = true
        ControlFar.run = { _, args, _ in
            await MainActor.run { Preferences.agentControlEnabled = false }
            return lists.hit(args)
        }
        let r = await far("stop")
        XCTAssertEqual(r.error, ControlChanges.offError)
        XCTAssertEqual(runner.calls.count, 0)
    }

    /// The time is over while the list is on its way: the call says so, and the list that then comes stops nothing.
    func testAListAfterTheDeadlineChangesNothing() async {
        let was = ControlXray.sleep, lists = lists, isOpen = OSAllocatedUnfairLock(initialState: false), came = OSAllocatedUnfairLock(initialState: false)
        defer { ControlXray.sleep = was }
        ControlXray.sleep = { _ in while lists.calls.isEmpty, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } }
        ControlFar.run = { _, args, _ in
            let answer = lists.hit(args)
            await Task.detached { while !isOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) } }.value   // not ended by a cancel
            came.withLock { $0 = true }
            return answer
        }
        let r = await far("stop")
        XCTAssertEqual(r.error, ControlXray.timedOut("sessions.stop", DCHControl.readTimeout))
        XCTAssertFalse(came.withLock { $0 }, "the call did not wait for the list")
        isOpen.withLock { $0 = true }
        await until { came.withLock { $0 } }
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(runner.calls.count, 0)
        XCTAssertTrue(local.isEmpty && notices.isEmpty)
    }

    // MARK: One action on a session

    func testBusyWhoeverStartedTheFirst() async throws {
        let (m, _, _) = window(), key = AgentSessionKey(dir: "@studio.local", name: "api")
        let first = await far("stop")
        XCTAssertEqual(first.ok, true)
        XCTAssertEqual(m.farActions.words[key], AgentIsland.stoppingText, "the row says it")
        XCTAssertEqual(m.runFar(.restart, try XCTUnwrap(m.farNow(key))), AgentIsland.restartBusyText, "the sidebar after ctl")
        try await end(0, Self.result("stop", "failed"))
        XCTAssertEqual(notices.count, 1, "its row says how it ended")
        XCTAssertEqual(m.farActions.words[key]?.isEmpty, false)
        XCTAssertTrue(m.runFar(.stop, try XCTUnwrap(m.farNow(key))) == nil)
        for (verb, words) in [("stop", AgentIsland.stopBusyText), ("restart", AgentIsland.restartBusyText), ("rename", AgentIsland.renameBusyText)] {
            let r = await far(verb)
            XCTAssertEqual(r.error, words, "ctl after the sidebar")
        }
        let other = await far("stop", host: "mini.local")
        XCTAssertEqual(other.ok, true, "a third Mac's namesake is free")
        XCTAssertEqual(runner.calls.count, 3)
    }

    /// A window opened during a call has a set of its own: the runner refuses its action, and the end of the call is a notice.
    func testAWindowOpenedDuringTheCall() async throws {
        _ = await far("stop")
        let (m, _, _) = window(), key = AgentSessionKey(dir: "@studio.local", name: "api")
        XCTAssertTrue(m.farActions.words[key] == nil)
        XCTAssertEqual(m.runFar(.restart, try XCTUnwrap(m.farNow(key))), AgentIsland.restartBusyText)
        let second = await far("stop")
        XCTAssertEqual(second.error, AgentIsland.stopBusyText)
        try await end(0, DchActionResult(status: 7))
        XCTAssertEqual(notices.last?.text.title, "Stop of api on studio")
        XCTAssertTrue(m.runFar(.restart, try XCTUnwrap(m.farNow(key))) == nil, "free again")
    }

    func testAWindowClosedDuringTheCallLeavesItsEndToANotice() async throws {
        let (m, _, _) = window()
        _ = await far("restart")
        m.close()
        ControlSessions.model = { m }   // still kept, closed
        try await end(0, DchActionResult(status: 6))
        XCTAssertEqual(notices.last?.text.title, "Restart of api on studio")
        XCTAssertEqual(notices.last?.text.detail, "Restart not run: studio needs a newer Prosper or dch")
        let r = await far("restart")
        XCTAssertEqual(r.ok, true)
        XCTAssertTrue(ControlFar.noWindow.words[AgentSessionKey(dir: "@studio.local", name: "api")] != nil, "a closed window's set takes no call")
    }

    func testEachEndWithNoWindowIsSaidInWordsAndASuccessIsNot() async throws {
        let ends: [(String, DchActionResult, String?)] = [
            ("stop", Self.result("stop"), nil), ("restart", Self.result("restart"), nil), ("rename", DchActionResult(status: 0), nil),
            ("stop", DchActionResult(status: 4), "Not stopped: studio refused it"),
            ("stop", DchActionResult(status: 6), "Not stopped: Prosper or dch on studio is too old"),
            ("stop", DchActionResult(status: 7), "studio did not answer: it is not known whether it stopped. Look at it there."),
            ("stop", DchActionResult(status: -1, stopped: true), "studio did not answer: it is not known whether it stopped. Look at it there."),
            ("stop", DchActionResult(status: 0, text: ["hello"]), "studio did not say how it ended: it is not known whether it stopped. Look at it there."),
            ("restart", DchActionResult(status: 4), "Restart failed (exit 4)"),
            ("restart", DchActionResult(status: 6), "Restart not run: studio needs a newer Prosper or dch"),
            ("restart", DchActionResult(status: 7), "Restart: no answer from studio, it may have run"),
            ("restart", DchActionResult(status: 0, text: ["hello"]), "studio did not say how it ended: look at it there"),
            ("rename", DchActionResult(status: 7), "Rename: no answer from studio, it may have been renamed"),
            ("rename", DchActionResult(status: 1, text: ["no\u{202e} such"]), "Couldn't rename api: no such"),
        ]
        for (i, (verb, r, why)) in ends.enumerated() {
            notices = []
            let started = await far(verb)
            XCTAssertEqual(started.ok, true, "\(i) \(started.error ?? "")")
            try await end(i, r)
            XCTAssertEqual(notices.dropFirst().map(\.text.detail), why.map { [$0] } ?? [], "\(i) \(verb)")
            if why != nil { XCTAssertEqual(notices.last?.session, ControlNoticeSession(name: "api", mac: .other("studio.local"))) }
            XCTAssertEqual(ControlFar.noWindow.words, [:], "nothing is kept")
        }
        notices = []
        _ = await far("stop")
        try await end(ends.count, Self.result("stop", "failed"))
        XCTAssertEqual(notices.last?.text.detail.contains("\u{202e}"), false, "outside text")
        XCTAssertEqual(notices.count, 2)
    }

    /// #3360: a window the person sees says it once, on its row; a closed one that is kept a while says nothing to anybody.
    func testAFailureIsANoticeWhileTheWindowIsNotSeen() async throws {
        let (m, _, _) = window(), key = AgentSessionKey(dir: "@studio.local", name: "api")
        let words = "Rename: no answer from studio, it may have been renamed"
        _ = await far("rename")
        let started = notices.count
        try await end(0, DchActionResult(status: 7))
        XCTAssertEqual(m.farActions.words[key], words)
        XCTAssertEqual(notices.count, started, "the row alone")
        _ = await far("rename", "api", ["to": "Side"])
        m.setVisible(false)
        let two = notices.count
        try await end(1, DchActionResult(status: 7))
        XCTAssertEqual(notices.count, two + 1)
        XCTAssertEqual(notices.last?.text.title, "Rename of api on studio")
        XCTAssertEqual(notices.last?.text.detail, words)
    }

    func testAnUnansweredRenameIsNoFailureAndItsWordsGoWithTheNext() async throws {
        let (m, _, _) = window(), key = AgentSessionKey(dir: "@studio.local", name: "api")
        let words = "Rename: no answer from studio, it may have been renamed"
        let ends: [(DchActionResult, String?)] = [
            (DchActionResult(status: 7), words), (DchActionResult(status: 0), nil), (DchActionResult(status: -1, stopped: true), words),
            (DchActionResult(status: 143), words), (DchActionResult(status: 1, text: ["no such"]), "Couldn't rename api: no such"),
            (DchActionResult(status: 0), nil)]
        for (i, (r, say)) in ends.enumerated() {
            let started = await far("rename", "api", ["to": "Front \(i)"])
            XCTAssertEqual(started.ok, true, started.error ?? "")
            try await end(i, r)
            XCTAssertEqual(m.farActions.words[key], say, "\(i)")
        }
    }

    // MARK: Undo of a rename

    func testUndoPutsTheTitleBeforeBackOnlyWhileThatMacListsTheSession() async throws {
        lists.json = Self.all(Self.row(alias: "Old"), Self.row("web", alias: "api"))
        _ = await far("rename")
        let id = try XCTUnwrap(log.entries.last?.id)
        try await end(0, DchActionResult(status: 0))
        lists.json = Self.all(Self.row("web", alias: "api"))   // gone; another one has its name as a title
        _ = log.undo(id)
        await until { notices.count == 2 }
        XCTAssertEqual(notices.last?.text.title, ControlFar.undoTitle)
        XCTAssertEqual(notices.last?.text.detail, "no live session named api on studio.local (sessions.list with host lists them)")
        XCTAssertEqual(log.entries.last?.undone, false, "it can be tried again")
        XCTAssertEqual(runner.calls.count, 1)
        lists.json = Self.all(Self.row(alias: "Old"))   // back, its list still with the title before
        _ = log.undo(id)
        await until { runner.calls.count == 2 }
        XCTAssertEqual(runner.args.last, ["--host", "studio.local", "-m", "api", "Old"])
        try await end(1, DchActionResult(status: 7))
        XCTAssertEqual(log.entries.last?.undone, false, "dch did not do it")
    }

    /// An undo while another action runs there is refused in the menu's words and can be tried again.
    func testUndoWhileAnotherActionRunsIsRefusedAsBusy() async throws {
        lists.json = Self.all(Self.row(alias: "Old"))
        _ = await far("rename")
        let id = try XCTUnwrap(log.entries.last?.id)
        try await end(0, DchActionResult(status: 0))
        let stop = await far("stop")
        XCTAssertEqual(stop.ok, true)
        _ = log.undo(id)
        await until { notices.last?.text.title == ControlFar.undoTitle }
        XCTAssertEqual(notices.last?.text.detail, AgentIsland.renameBusyText)
        XCTAssertEqual(log.entries.first { $0.id == id }?.undone, false, "it can be tried again")
        XCTAssertEqual(runner.calls.count, 2, "nothing was sent")
    }

    // MARK: Focus

    private static let id = AgentSidebar.RowID.remote(host: "studio.local", name: "api")
    private func attached(_ log: Rows.Log) -> Int { log.spawns.filter { $0.args.contains("--host") }.count }

    func testFocusShowsTheRowAndAttachesNothingAndUndoGoesBack() async throws {
        let (m, _, tlog) = window()
        m.select(.live(Rows.localKey))
        let r = await far("focus")
        XCTAssertEqual(r.result, .string("api"), r.error ?? "")
        XCTAssertEqual(m.selection, Self.id)
        XCTAssertEqual(attached(tlog), 0)
        XCTAssertEqual(m.terminal.held, AgentTerminalSpawn.remoteKey(host: "studio.local", name: "api"), "its Attach card")
        XCTAssertFalse(m.terminal.focusPending)
        XCTAssertEqual(notices.last?.text.title, "api on studio focused")
        XCTAssertEqual(shows, 1)
        // One of this Mac over it, whose undo goes back to the far one: shown, not attached.
        _ = await call("sessions.focus", ["name": "api"])
        XCTAssertEqual(m.selection, .live(Rows.localKey))
        XCTAssertTrue(log.undo(try XCTUnwrap(log.entries.last?.id)))
        XCTAssertEqual(m.selection, Self.id)
        XCTAssertEqual(attached(tlog), 0)
        XCTAssertTrue(log.undo(try XCTUnwrap(log.entries.first?.id)))
        XCTAssertEqual(m.selection, .live(Rows.localKey))
    }

    func testFocusUndoDoesNotGoBackToAFarSessionThatIsGone() async throws {
        let (m, lister, tlog) = window()
        m.keepingKeys { m.select(Self.id) }
        _ = await call("sessions.focus", ["name": "api"])
        lister.answer("[\(Self.row("web"))]")
        tlog.clock += AgentWindowModel.remoteEvery
        m.refresh()
        XCTAssertFalse(log.undo(try XCTUnwrap(log.entries.last?.id)))
        XCTAssertEqual(m.selection, .live(Rows.localKey))
    }

    func testFocusKeepsTheLocalGuards() async throws {
        let (m, _, tlog) = window()
        m.select(.live(Rows.localKey))
        _ = m.focusSelection()
        XCTAssertTrue(m.terminal.focusPending || m.terminal.view != nil, "premise: the keys are headed for it")
        let keys = await far("focus")
        XCTAssertEqual(keys.error, ControlSessions.keysInPane)
        m.dropPendingFocus()
        let island = AgentIslandController()
        m.island = { island }
        m.home = "/Users/example"
        m.openNewSession()
        XCTAssertTrue(m.newSession != nil, "premise")
        let form = await far("focus")
        XCTAssertEqual(form.error, ControlSessions.formOpen)
        XCTAssertTrue(m.newSession != nil, "still open")
        m.cancelNewSession()
        XCTAssertEqual(m.selection, .live(Rows.localKey))
        XCTAssertEqual(attached(tlog) + notices.count, 0)
    }

    func testFocusLeavesAFieldThePersonTypesIn() async throws {
        let (m, _, _) = window()
        m.select(.live(Rows.localKey))
        let (win, host) = AgentWindowD1Tests().focusWindow(m), field = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        defer { win.close() }
        host.addSubview(field)
        m.dropPendingFocus()
        XCTAssertTrue(win.makeFirstResponder(field) && m.typesInPaneField, "premise")
        let r = await far("focus")
        XCTAssertEqual(r.error, ControlSessions.fieldOpen)
        XCTAssertEqual(m.selection, .live(Rows.localKey))
        XCTAssertFalse(win.isVisible || win.isKeyWindow)
    }

    /// The window opens for it and does not have that Mac's list yet: words, no wait and no later click.
    func testFocusBeforeTheWindowListsItIsAnError() async {
        let (m, _, tlog) = window("[]")
        ControlSessions.model = { nil }
        ControlFar.remotes = { [list] in list }
        let before = m.selection
        let r = await far("focus")
        XCTAssertEqual(r.error, "Agent Sessions does not list api on studio yet: ask again in a moment")
        XCTAssertEqual(shows, 1)
        XCTAssertTrue(m.awaitedRow == nil)
        XCTAssertEqual(m.selection, before)
        XCTAssertEqual(attached(tlog), 0)
        ControlSessions.showWindow = { nil }
        let off = await far("focus")
        XCTAssertEqual(off.error, ControlSessions.islandOff)
    }

    // MARK: Outside text

    func testATitleIsCleanedAndCapped() async throws {
        lists.json = Self.all(Self.row(alias: "a\\u202e" + String(repeating: "b", count: 200)))
        _ = await far("stop")
        let title = notices.last?.text.title ?? ""
        XCTAssertTrue(title.hasPrefix("abbb") && title.hasSuffix("… on studio is stopping") && title.count < 100, title)
        try await end(0, Self.result("stop"))
        lists.json = Self.all(Self.row(alias: String(repeating: "b", count: 300)))   // the list drops such a title: the name stands
        _ = await far("restart")
        XCTAssertEqual(notices.last?.text.title, "api on studio is restarting")
        XCTAssertEqual(log.entries.count, 2)
        XCTAssertTrue(log.entries.allSatisfy { !$0.summary.contains("\u{202e}") })
    }
}
