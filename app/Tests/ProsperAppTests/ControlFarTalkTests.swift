import AppKit
import ProsperControl
import ProsperEngine
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3354: sessions.say, a first prompt of sessions.new and a message of sessions.resume for a session of another Mac,
/// through ControlRegistry.reply as the channel's calls go. Fakes only: the lists are JSON, the runner is a real
/// DchActionRunner over a recorder that prints what dch 1.319.0 prints (README "Machine-readable output" and "Control
/// verbs"); no dch, no host, no window on screen.
@MainActor
final class ControlFarTalkTests: XCTestCase {
    /// Records each argv; `gate` holds a call back until it is opened or its child is ended.
    private final class Proc: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(path: String, args: [String])] = [], _ended: [pid_t] = []
        private var _out = (text: "", status: Int32(0)), _gate: DispatchSemaphore?
        var calls: [(path: String, args: [String])] { lock.withLock { _calls } }
        var ended: [pid_t] { lock.withLock { _ended } }
        var out: (text: String, status: Int32) { get { lock.withLock { _out } } set { lock.withLock { _out = newValue } } }
        var gate: DispatchSemaphore? { get { lock.withLock { _gate } } set { lock.withLock { _gate = newValue } } }
        private var _texts: [Data?] = []
        var texts: [Data?] { lock.withLock { _texts } }
        func runner(_ version: [Int]? = nil) -> DchActionRunner {
            DchActionRunner(launchInput: { path, args, _, _, stdin, onPid, onOutput, _ in
                self.lock.withLock { self._calls.append((path, args)); self._texts.append(stdin) }
                onPid(4242)
                _ = self.gate?.wait(timeout: .now() + 60)
                let (text, status) = self.out
                onOutput(Data(text.utf8))
                return (status, Data(text.utf8))
            }, version: { _ in version }, signal: { pid in
                self.lock.withLock { self._ended.append(pid) }
                self.gate?.signal()
            })
        }
    }

    private final class Lists: @unchecked Sendable {
        private let lock = NSLock()
        private var _json = "", _calls: [[String]] = []
        var json: String { get { lock.withLock { _json } } set { lock.withLock { _json = newValue } } }
        var calls: [[String]] { lock.withLock { _calls } }
        func hit(_ args: [String]) -> (status: Int32, out: Data) { lock.withLock { _calls.append(args); return (0, Data(_json.utf8)) } }
    }

    private let proc = Proc(), lists = Lists()
    private var notices: [(text: ControlNoticeContent, undo: (@MainActor () -> Void)?, session: ControlNoticeSession?)] = []
    private var log = ControlChanges(), restore: () -> Void = {}

    override func setUp() async throws {
        _ = ThemeStore.shared
        let s = (ControlSessions.islandStore, ControlSessions.model, ControlSessions.showWindow, ControlFar.remotes, ControlFar.run)
        let t = (ControlFar.talk, ControlFar.noWindow.start, ControlSessionsTalk.sleep, ControlSessions.storeImages)
        let on = Preferences.agentControlEnabled
        restore = {
            (ControlSessions.islandStore, ControlSessions.model, ControlSessions.showWindow, ControlFar.remotes, ControlFar.run) = s
            (ControlFar.talk, ControlFar.noWindow.start, ControlSessionsTalk.sleep, ControlSessions.storeImages) = t
            Preferences.agentControlEnabled = on
            ControlFar.noWindow.close()
            ControlFar.noWindow.took([])
        }
        Preferences.agentControlEnabled = true
        let lists = lists, list = AgentRemoteSessions(), runner = proc.runner()
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        store.sessions = [AgentWindowRemoteRowsTests().session("api")]
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 319, 0])
        ControlSessions.islandStore = { store }
        ControlSessions.model = { nil }
        ControlSessions.showWindow = { nil }
        ControlFar.remotes = { list }
        ControlFar.run = { _, args, _ in lists.hit(args) }
        ControlFar.talk = { (runner, { ["DCH_SOCKET_DIR": $0] }) }
        ControlFar.noWindow.start = { _, _, _, _, _, _ in true }
        ControlSessionsTalk.sleep = { _ in try? await Task.sleep(for: .seconds(60)) }
        list.remoteFollowVersion = { nil }
        list.remoteAfter = { _, _ in }
        log.present = { [weak self] in self?.notices.append(($0, $1, $2)) }
        lists.json = Self.all(Self.row())
    }

    override func tearDown() async throws { restore() }

    private static func row(_ name: String = "api", state: String? = "idle", agent: String? = "claude", front: Bool? = true, stale: Bool = false) -> String {
        func word(_ s: String?) -> String { s.map { "\"\($0)\"" } ?? "null" }
        return #"{"name":"\#(name)","alias":"","host":"studio.local","state":\#(word(state)),"stale":\#(stale),"cwd":"/Users/example/far","agent":\#(word(agent))"#
            + (front.map { #","claude_foreground":\#($0)"# } ?? "") + "}"
    }
    private static func all(_ rows: String...) -> String {
        #"{"sessions":["# + rows.joined(separator: ",") + #"],"hosts":[{"host":"studio.local","stale":false}]}"#
    }
    private func said(_ result: String, _ reason: String = "", name: String = "api") -> String {
        #"{"name":"\#(name)","result":"\#(result)","reason":"\#(reason)","detail":"at 10.1.2.3\u001b[2J"}"# + "\n"
    }
    private func call(_ cmd: String, _ args: [String: ControlJSON]) async -> ControlReply {
        var r = ControlRegistry.standard()
        r.changeLog = log
        return await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args)))
    }
    private func say(_ text: String = "go on", _ name: String = "api", host: String = "studio.local") async -> ControlReply {
        await call("sessions.say", ["name": .string(name), "host": .string(host), "text": .string(text)])
    }
    private func until(_ line: UInt = #line, _ holds: () -> Bool) async {
        for _ in 0..<20_000 where !holds() { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(holds(), line: line)
    }
    private func field(_ r: ControlReply, _ key: String) -> ControlJSON? {
        guard case .object(let o)? = r.result else { return nil }
        return o[key]
    }

    // MARK: sessions.say

    func testASayIsOneCallWithTheHostFirstAndTheTextLast() async {
        proc.out = (said("ok"), 0)
        let text = "-k then $(rm) \"a\" --all\n\tand `b`"
        let r = await say(text)
        XCTAssertEqual(r.result, .object(["delivered": .bool(true)]), r.error ?? "")
        XCTAssertEqual(proc.calls.map(\.args), [["--host", "studio.local", "--say", "api", "--json", "--", text]], "one argument, no shell")
        XCTAssertEqual(proc.calls.map(\.path), ["/fake/dch"])
        XCTAssertEqual(log.entries.map(\.command), ["sessions.say"], "recorded once")
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.last?.session, ControlNoticeSession(name: "api", mac: .other("studio.local")))
        XCTAssertTrue(notices.last?.text.title.contains("api on studio") == true, notices.last?.text.title ?? "")
        XCTAssertTrue(notices.last.map { $0.undo == nil } == true)
    }

    /// #3669: with dch 1.320.0 here a text longer than a request goes out; its Mac too old for it says so, and nothing is sent again.
    func testALongTextGoesOutOnStdin() async throws {
        let store = try XCTUnwrap(ControlSessions.islandStore()), runner = proc.runner([1, 320, 0])
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 320, 0])
        ControlFar.talk = { (runner, { ["DCH_SOCKET_DIR": $0] }) }
        let long = String(repeating: "a", count: DchSay.maxBytes)
        proc.out = (said("ok"), 0)
        let r = await say(long)
        XCTAssertEqual(r.result, .object(["delivered": .bool(true)]), r.error ?? "")
        proc.out = ("dch: studio.local: does not support --say --say-stdin (needs dch serve 1.320.0+)\n", 6)
        let old = await say(long)
        XCTAssertEqual(old.error, "api on studio: not delivered: Not sent: Prosper or dch on studio is too old")
        let form = ["--host", "studio.local", "--say", "api", "--say-stdin", "--json"]
        XCTAssertEqual(proc.calls.map(\.args), [form, form])
        XCTAssertTrue(proc.texts == [Data(long.utf8), Data(long.utf8)])
        let more = await say(long + "a")
        XCTAssertNotNil(more.error)
        XCTAssertEqual(proc.calls.count, 2)
    }

    func testOnlyAnAgentThatWaitsInFrontIsTypedInto() async {
        let cannotTell = "api on studio: that Mac does not say "
        let rows: [(String, String, String?)] = [
            (Self.row(state: "working"), AgentWindowText.working, "working"),
            (Self.row(state: "blocked"), AgentWindowText.blocked, "blocked"),
            (Self.row(front: false), AgentWindowText.notForeground, "not_in_front"),
            (Self.row(front: nil), cannotTell + "that Claude is in front", nil),
            (Self.row(state: nil), cannotTell + "what it does now", nil),
            (Self.row(agent: nil), cannotTell + "that Claude or Codex runs in it", nil),
        ]
        for (row, error, code) in rows {
            lists.json = Self.all(row)
            let r = await say()
            XCTAssertEqual(r.error, error, row)
            XCTAssertEqual(r.code, code, row)
        }
        XCTAssertEqual(proc.calls.count, 0, "nothing is typed")
        XCTAssertEqual(notices.count, 0)
        proc.out = (said("ok"), 0)
        for row in [Self.row(state: "done"), Self.row(agent: "codex", front: nil)] {
            lists.json = Self.all(row)
            let r = await say()
            XCTAssertEqual(field(r, "delivered"), .bool(true), "\(row) \(r.error ?? "")")
        }
    }

    func testAnUnknownMacAGoneSessionAndASilentMacAreRefused() async {
        for host in ["", "nope", "-x", "studio", "studio.local:api"] {
            let r = await say(host: host)
            XCTAssertEqual(r.error, "no other Mac is known as \"\(host)\" (remote.list lists them)")
        }
        let gone = await say("go on", "web")
        XCTAssertEqual(gone.error, "no live session named web on studio.local (sessions.list with host lists them)")
        ControlFar.run = { _, args, _ in
            args.contains("--remote") ? (0, Data(#"{"sessions":[],"hosts":[{"host":"studio.local","stale":true}]}"#.utf8)) : (7, Data("10.1.2.3".utf8))
        }
        let silent = await say()
        XCTAssertEqual(silent.error, "studio.local cannot be reached")
        XCTAssertEqual(proc.calls.count, 0)
    }

    func testTheTextIsCheckedBeforeAnythingIsAsked() async {
        let person = "a message cannot start with / or !: slash commands and shell mode stay with the person"
        let hidden = "text has a control or hidden character: only line breaks (LF) and tabs are allowed"
        let long = String(repeating: "a", count: SessionTalkCard.farCap)
        for (text, error) in [("/clear", person), (" \n!ls", person), ("a\u{202E}b", hidden), ("a\u{1B}[201~", hidden), ("a\u{200B}", hidden),
                              (" \n", "argument 'text' is empty"), (long + "a", ControlFar.tooLong),
                              (String(repeating: "\"", count: SessionTalkCard.farCap / 2 + 1), ControlFar.tooLong)] {
            let r = await say(text)
            XCTAssertEqual(r.error, error, String(text.prefix(20)))
        }
        XCTAssertEqual(lists.calls, [], "no list, no Mac")
        XCTAssertEqual(proc.calls.count, 0)
        proc.out = (said("ok"), 0)
        let most = await say(long)
        XCTAssertEqual(field(most, "delivered"), .bool(true), most.error ?? "")
    }

    /// dch's codes become the local ones; only "ok" for this session is delivered, and only a refusal is "not sent".
    func testWhatTheOtherMacSaysIsReadAndNeverPassedOn() async {
        let not = "api on studio: not delivered: "
        let refused: [(String, Int32, String, String?)] = [
            (said("skipped", "prompt"), 1, not + AgentWindowText.blocked, "blocked"),
            (said("failed", "not_foreground"), 1, not + AgentWindowText.notForeground, "not_in_front"),
            (said("skipped", "draft"), 1, not + AgentWindowText.draft, nil),
            (said("failed", "no_session"), 1, not + "dch didn't send it (no_session). Open in terminal", nil),
            (said("failed", #"x\u001b[2J\u202ey"#), 1, not + "dch didn't send it (x[2Jy). Open in terminal", nil),
            ("dch: 10.1.2.3: too old\n", 6, not + "Not sent: Prosper or dch on studio is too old", nil),
            ("dch: refused\n", 4, not + "Not sent: studio refused it", nil),
        ]
        for (out, status, error, code) in refused {
            proc.out = (out, status)
            let r = await say()
            XCTAssertEqual(r.error, error, out)
            XCTAssertEqual(r.code, code, out)
        }
        XCTAssertEqual(log.entries.count, 0, "nothing was sent")
        XCTAssertEqual(notices.count, refused.count, "each failure is a notice, as here")
        XCTAssertTrue(notices.allSatisfy { $0.session == ControlNoticeSession(name: "api", mac: .other("studio.local")) })
        let told = notices.map { "\($0.text)" }.joined()
        XCTAssertFalse(told.contains("10.1.2.3") || told.contains("\u{1B}") || told.contains("\u{202E}"), told)
        // A lost link, a dch that prints no JSON, a word not known, another session's answer, no start at all.
        let unknown: [(String, Int32)] = [("dch: studio: unreachable\n", 7), ("api: sent\n", 0), ("", 0), ("", -1), ("usage\n", 1),
                                          (said("later"), 0), (said("ok", name: "web"), 0)]
        for (out, status) in unknown {
            proc.out = (out, status)
            let r = await say()
            XCTAssertEqual(r.result, .object(["delivered": .string("unknown"), "note": .string(ControlFar.sayUnknownNote)]), "\(out) \(status) \(r.error ?? "")")
        }
        XCTAssertEqual(log.entries.count, unknown.count, "what may have arrived is recorded")
    }

    func testNoAnswerInTimeIsUnknownAndALateFailureIsANotice() async {
        let gate = DispatchSemaphore(value: 0), proc = proc
        proc.gate = gate
        ControlSessionsTalk.sleep = { _ in while proc.calls.isEmpty { try? await Task.sleep(for: .milliseconds(1)) } }
        let r = await say()
        XCTAssertEqual(field(r, "delivered"), .string("unknown"), r.error ?? "")
        XCTAssertEqual(proc.ended, [], "it may still arrive")
        XCTAssertEqual(notices.count, 1)
        proc.out = (said("skipped", "draft"), 1)
        gate.signal()
        await until { notices.count == 2 }
        XCTAssertEqual(notices.last?.text.title, "Message to api on studio failed")
    }

    func testASecondSayToOneSessionIsBusy() async {
        let gate = DispatchSemaphore(value: 0)
        proc.gate = gate
        proc.out = (said("ok"), 0)
        let first = Task { await say("one") }
        await until { proc.calls.count == 1 }
        let second = await say("two")
        XCTAssertEqual(second.error, AgentWindowText.busy)
        XCTAssertEqual(second.code, "busy")
        gate.signal()
        let r = await first.value
        XCTAssertEqual(field(r, "delivered"), .bool(true), r.error ?? "")
        XCTAssertEqual(proc.calls.compactMap(\.args.last), ["one"])
    }

    func testACancelledSayEndsItsChildAndIsNotToldAsDelivered() async {
        proc.gate = DispatchSemaphore(value: 0)
        let task = Task { await say() }
        await until { proc.calls.count == 1 }
        task.cancel()
        let r = await task.value
        XCTAssertNotEqual(field(r, "delivered"), .bool(true))
        await until { !proc.ended.isEmpty }
        XCTAssertEqual(proc.ended, [4242])
    }

    func testASessionThatIsBeingRestartedFromHereIsRefusedAsRelaunching() async {
        let restart = await call("sessions.restart", ["name": .string("api"), "host": .string("studio.local")])
        XCTAssertEqual(restart.error, nil)
        let r = await say()
        XCTAssertEqual(r.code, "relaunching")
        XCTAssertEqual(r.error, AgentWindowControls.lockPlaceholder(AgentIsland.restartingText))
        XCTAssertEqual(proc.calls.count, 0)
    }

    func testTheSwitchIsReadAgainAfterTheList() async {
        let lists = lists
        ControlFar.run = { _, args, _ in
            await MainActor.run { Preferences.agentControlEnabled = false }
            return lists.hit(args)
        }
        let r = await say()
        XCTAssertEqual(r.error, ControlChanges.offError)
        XCTAssertEqual(proc.calls.count, 0)
    }

    // MARK: sessions.new

    private final class Asked {
        var jobs: [AgentRemoteStart.Job] = [], events: [@Sendable (AgentRemoteStart.Event) -> Void] = []
        var verbs: [[String]] = []
    }

    private func form(dch: [Int] = [1, 319, 0]) -> (m: AgentWindowModel, asked: Asked) {
        let saved = AgentWindowD1Tests.newSessionPrefs.map { ($0, Preferences.defaults.object(forKey: $0)) }
        addTeardownBlock { @MainActor in for (k, v) in saved { Preferences.defaults.set(v, forKey: k) } }
        for (k, _) in saved { Preferences.defaults.removeObject(forKey: k) }
        let asked = Asked()
        let (m, store, _) = AgentWindowRemoteRowsTests().model(.init(Self.all(Self.row())), sessions: [])
        addTeardownBlock { @MainActor in m.close() }
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: dch)
        let island = AgentIslandController()
        island.historyDirs = { ["/tmp/dch-test"] }
        m.island = { island }
        m.home = "/Users/example"
        m.farDrafts = AgentRemoteStart.Drafts()
        m.promptImagesDir = URL(fileURLWithPath: "/Users/example/c")
        m.remoteVerb = { _, _, args, _ in asked.verbs.append(args); return true }
        m.remoteStart = { job, _, event in asked.jobs.append(job); asked.events.append(event) }
        m.spawnSession = { _, _, _, _ in XCTFail("never this Mac's"); return nil }
        m.refresh()
        ControlSessions.model = { m }
        return (m, asked)
    }

    private func new(_ more: [String: ControlJSON] = [:], host: String? = "studio.local") async -> ControlReply {
        var a: [String: ControlJSON] = ["agent": .string("claude"), "name": .string("site"), "cwd": .string("/Users/example/site")]
        if let host { a["host"] = .string(host) }
        return await call("sessions.new", a.merging(more) { $1 })
    }

    /// What AgentRemoteStart sends for `job`: each argv, the text, and the events.
    private func sent(_ job: AgentRemoteStart.Job, _ ran: AgentRemoteStart.Ran, images: [String] = []) -> (args: [[String]], text: String, events: [AgentRemoteStart.Event]) {
        final class Seen: @unchecked Sendable { var args: [[String]] = [], text = "" }
        let seen = Seen()
        var events: [AgentRemoteStart.Event] = []
        var io = AgentRemoteStart.IO()
        io.files = { _, _, _, _ in .arrived(images) }
        io.call = { _, args, text, output in
            seen.args.append(args)
            seen.text = String(decoding: text ?? Data(), as: UTF8.self)
            output(ran.out)
            return ran
        }
        io.pause = { _ in }
        AgentRemoteStart.run(job, AgentRemoteStart.Stop(), io: io) { events.append($0) }
        return (seen.args, seen.text, events)
    }

    func testANewSessionThereTakesAPromptAModelAndAnEffort() async throws {
        let (m, asked) = form()
        let r = await new(["prompt": .string("fix the build"), "model": .string("opus[1m]"), "effort": .string("high")])
        XCTAssertEqual(r.result, .string("site"), r.error ?? "")
        XCTAssertEqual(asked.verbs, [], "one start")
        let job = try XCTUnwrap(asked.jobs.first)
        let end = sent(job, .init(status: 0, out: Data("{\"name\":\"site\",\"result\":\"started\"}\n{\"name\":\"site\",\"result\":\"ok\"}\n".utf8)))
        XCTAssertEqual(end.args, [["--host", "studio.local", "--spawn", "site", "--cwd", "/Users/example/site", "--say-stdin", "--json", "--"]
                                  + AgentIsland.naming(["claude", "--model", "opus[1m]", "--effort", "high"], name: "site")])
        XCTAssertEqual(end.text, "fix the build", "on stdin, in no argv")
        XCTAssertEqual(end.events, [.started, .ended(.delivered, text: "fix the build")])
        XCTAssertEqual(notices.last?.session, ControlNoticeSession(name: "site", mac: .other("studio.local")))
        // That Mac refuses it: nothing was started, and the form says why in clean words.
        let why = sent(job, .init(status: 1, err: "dch: no such model\u{1B}[2J\n"))
        XCTAssertEqual(why.events.count, 1)
        try XCTUnwrap(asked.events.first)(why.events[0])
        await until { m.newSession?.status != nil }
        XCTAssertTrue(m.newSession?.starting == nil)
        XCTAssertFalse(m.newSession?.status?.contains("\u{1B}") ?? true)
    }

    func testTheImagesOfAPromptGoThereAndItsNoticeHasNoUndo() async throws {
        let (_, asked) = form()
        ControlSessions.storeImages = { src, _, done in
            done(.init(made: src.indices.map { .init(path: "/Users/example/c/\($0).png", thumb: nil) }))
        }
        let r = await new(["prompt": .string("see"), "images": .array([.string("/Users/example/a.png"), .string("/Users/example/b.png")])])
        XCTAssertEqual(r.result, .string("site"), r.error ?? "")
        let job = try XCTUnwrap(asked.jobs.first)
        XCTAssertEqual(job.images, ["/Users/example/c/0.png", "/Users/example/c/1.png"])
        let end = sent(job, .init(status: 7), images: ["/tmp/x/0.png", "/tmp/x/1.png"])
        XCTAssertTrue(end.text.hasPrefix("see") && end.text.contains("/tmp/x/0.png") && end.text.contains("/tmp/x/1.png"), end.text)
        XCTAssertFalse(end.text.contains("/Users/example"), "no path of this Mac")
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices.last.map { $0.undo == nil } == true, "an undo would stop this Mac's session of that name")
        XCTAssertEqual(notices.last?.session, ControlNoticeSession(name: "site", mac: .other("studio.local")))
    }

    func testWhatANewSessionThereCannotTakeIsRefusedBeforeTheFormOpens() async {
        let (m, asked) = form()
        for (more, host, error) in [
            (["prompt": "!ls"], "studio.local", "a message cannot start with / or !: slash commands and shell mode stay with the person"),
            (["model": "opus"], nil, ControlSessions.launchThere),
            (["model": "-x"], "studio.local", "argument 'model': Cannot start with -"),
            (["model": "a b"], "studio.local", "argument 'model': Only A-Z a-z 0-9 ._:-[]"),
            (["agent": "codex", "effort": "high"], "studio.local", "model and effort are Claude Code launch flags: they need agent claude"),
        ] as [([String: String], String?, String)] {
            let r = await new(more.mapValues { .string($0) }, host: host)
            XCTAssertEqual(r.error, error)
            XCTAssertTrue(m.newSession == nil)
        }
        m.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 307, 9])
        let old = await new(["prompt": .string("hi")])
        XCTAssertEqual(old.error, "A first prompt there needs dch 1.308.0 or later on this Mac")
        XCTAssertTrue(m.newSession == nil && asked.jobs.isEmpty && asked.verbs.isEmpty)
    }

    /// #2852: while the person types, a start there with a prompt gets its pane as one without a prompt does.
    func testAStartNobodySeesGetsItsPaneOnceItRuns() async throws {
        let (m, asked) = form()
        try m.unseen { _ = try ControlSessions.new(["agent": .string("claude"), "name": .string("site"), "host": .string("studio.local"),
                                                    "cwd": .string("/Users/example/site"), "prompt": .string("hi")], changes: log) }
        XCTAssertTrue(m.newSession == nil)
        XCTAssertEqual(m.unseenStarts.count, 0)
        try XCTUnwrap(asked.events.first)(.started)
        await until { !m.unseenStarts.isEmpty }
        XCTAssertEqual(m.unseenStarts.map(\.key), [AgentSessionKey(dir: "@studio.local", name: "site")])
    }

    // MARK: sessions.resume

    private final class Verbs {
        var calls: [[String]] = [], done: [@Sendable (DchActionResult) -> Void] = []
    }

    /// A window on a follow child, with one ended Claude of studio.local in its History.
    private func history() async throws -> (m: AgentWindowModel, child: AgentWindowRemoteFollowTests.FakeFollow, verbs: Verbs) {
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry), m = AgentWindowModel(), verbs = Verbs()
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 319, 0])
        var child: AgentWindowRemoteFollowTests.FakeFollow?
        m.now = { AgentWindowD1Tests.now }
        m.openSession = { _ in }
        m.resume = { _ in XCTFail("never this Mac's") }
        m.onVisible = { _ in }
        m.ageInterval = 3600
        m.remoteRun = { _, _ in nil }
        m.remoteHistoryRun = { _, _ in
            Data(#"[{"name":"docs","alias":"","argv":["claude"],"cwd":"/Users/example/docs","ended":1799999500,"end":"stopped","file":"docs","agent":{"kind":"claude","session_id":"0b7c2f3e-1111-2222-3333-444455556666"},"host":"studio.local","stale":false}]"#.utf8)
        }
        m.remoteFollowVersion = { [1, 319, 0] }
        m.remoteFollowStart = { args, _, data, exit in
            let f = AgentWindowRemoteFollowTests.FakeFollow(args, data, exit)
            child = f
            return f
        }
        m.remoteAfter = { _, _ in }
        m.remoteVerb = { _, _, args, done in verbs.calls.append(args); verbs.done.append(done); return true }
        m.bind(store)
        m.setVisible(true)
        addTeardownBlock { @MainActor in m.close() }
        let f = try XCTUnwrap(child)
        f.send(Self.all(Self.row()) + "\n")
        ControlSessions.model = { m }
        ControlFar.remotes = { m.remotes }
        await until { m.rows.contains { $0.host != nil } }
        return (m, f, verbs)
    }

    private func resume(_ more: [String: ControlJSON] = ["message": .string("go on")]) async -> ControlReply {
        await call("sessions.resume", ["id": .string("studio.local:docs")].merging(more) { $1 })
    }
    private static let revived = DchActionResult(status: 0, json: [AgentIsland.jsonLine(#"{"name":"docs.json","result":"ok"}"#)].compactMap { $0 })

    func testAResumeThereSendsItsMessageOnceTheSessionWaits() async throws {
        let (_, child, verbs) = try await history()
        proc.out = (said("ok", name: "docs"), 0)
        let task = Task { await resume() }
        await until { verbs.done.count == 1 }
        XCTAssertEqual(verbs.calls, [["--host", "studio.local", "--revive", "docs.json", "--no-message", "--json"]])
        verbs.done[0](Self.revived)
        child.send(Self.all(Self.row(), Self.row("docs", state: "working")) + "\n")
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(proc.calls.count, 0, "it does not wait yet")
        child.send(Self.all(Self.row(), Self.row("docs")) + "\n")
        let r = await task.value
        XCTAssertEqual(r.result, .object(["name": .string("docs"), "delivered": .bool(true)]), r.error ?? "")
        XCTAssertEqual(proc.calls.map(\.args), [["--host", "studio.local", "--say", "docs", "--json", "--", "go on"]])
        XCTAssertEqual(log.entries.map(\.command), ["sessions.resume"], "recorded once")
    }

    func testAResumeWhoseMessageFailsSaysBoth() async throws {
        let (_, child, verbs) = try await history()
        let task = Task { await resume() }
        await until { verbs.done.count == 1 }
        verbs.done[0](Self.revived)
        child.send(Self.all(Self.row("docs", state: "blocked")) + "\n")
        let r = await task.value
        XCTAssertEqual(r.error, "docs: resumed as docs on studio.local, message not delivered: " + AgentWindowText.blocked)
        XCTAssertEqual(r.code, "blocked")
        XCTAssertEqual(proc.calls.count, 0, "its question is the person's")
    }

    func testAResumeThatFailsSendsNothingAndSaysSo() async throws {
        let (_, _, verbs) = try await history()
        let task = Task { await resume() }
        await until { verbs.done.count == 1 }
        verbs.done[0](DchActionResult(status: 1, json: [AgentIsland.jsonLine(#"{"name":"docs.json","result":"failed","reason":"live","detail":"x\u202e"}"#)].compactMap { $0 }))
        let r = await task.value
        XCTAssertTrue(r.error?.hasPrefix("docs: not resumed on studio.local, message not sent: ") == true, r.error ?? "")
        XCTAssertFalse(r.error?.contains("\u{202E}") ?? true)
        XCTAssertEqual(proc.calls.count, 0)
    }

    /// The time is over before the session waits: the error says both, and a list that comes later sends nothing.
    func testAMessageNotSentInTimeIsNeverSentLater() async throws {
        let (m, child, verbs) = try await history()
        let (over, end) = AsyncStream.makeStream(of: Void.self)
        ControlSessionsTalk.sleep = { _ in for await _ in over { return } }
        let task = Task { await resume() }
        await until { verbs.done.count == 1 }
        verbs.done[0](Self.revived)
        await until { m.remotes.followCount == 1 }
        end.yield()
        let r = await task.value
        XCTAssertEqual(r.error, "docs: resumed as docs on studio.local, message not delivered: it was not ready for it in time. Send it with sessions.say and host")
        await until { m.remotes.followCount == 0 }
        child.send(Self.all(Self.row("docs")) + "\n")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(proc.calls.count, 0)
    }

    func testAResumeStillOnItsWayAtTheEndSendsNothing() async throws {
        let (_, child, verbs) = try await history()
        ControlSessionsTalk.sleep = { _ in }
        let r = await resume()
        XCTAssertEqual(r.error, "docs: still resuming on studio.local, message not sent: send it with sessions.say and host once it is up")
        await until { verbs.done.count == 1 }
        verbs.done[0](Self.revived)
        child.send(Self.all(Self.row("docs")) + "\n")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(proc.calls.count, 0)
    }

    func testWhatAResumeThereCannotTakeIsRefusedBeforeItRuns() async throws {
        let (m, child, verbs) = try await history()
        for (more, error) in [
            (["message": "/clear"], "a message cannot start with / or !: slash commands and shell mode stay with the person"),
            (["message": String(repeating: "a", count: SessionTalkCard.farCap + 1)], ControlFar.tooLong),
            (["model": "opus"], "Not run: model and effort (needs dch 1.320.0, found 1.319.0)"),   // #3669
            (["model": "-x"], "argument 'model': " + (AgentIsland.modelRefusal("-x") ?? "")),
            (["message": "hi", "effort": "high"], ControlFar.launchAlone),
        ] {
            let r = await resume(more.mapValues { .string($0) })
            XCTAssertEqual(r.error, error)
        }
        // The dch here: too old to send --no-message, or to follow that Mac's list.
        m.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 26, 9])
        let quiet = await resume()
        XCTAssertTrue(quiet.error?.hasPrefix("Not run: " + AgentIsland.resumeNoMessageLabel) == true, quiet.error ?? "")
        m.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 319, 0])
        var second: AgentWindowRemoteFollowTests.FakeFollow?
        m.remoteFollowStart = { args, _, data, exit in
            let f = AgentWindowRemoteFollowTests.FakeFollow(args, data, exit)
            second = f
            return f
        }
        child.exit(2)   // a dch without --with-hosts, asked once more without it, then one without --follow
        try XCTUnwrap(second).exit(2)
        await until { m.remotes.remoteFollows == false }
        let old = await resume()
        XCTAssertEqual(old.error, ControlFar.messageNeeds)
        XCTAssertEqual(verbs.calls, [])
    }

    // MARK: #3669: a model and an effort with it

    private static let far = DchCommand.Binary(path: "/fake/dch", version: [1, 320, 0])
    private static let opus: [String: ControlJSON] = ["model": .string("opus"), "effort": .string("high")]

    func testAResumeThereTakesAModelAndAnEffort() async throws {
        for (more, words) in [(Self.opus, ["--model", "opus", "--effort", "high"]), (["effort": .string("high")], ["--effort", "high"])] {
            let (m, _, verbs) = try await history()
            m.store?.controlDch = Self.far
            let task = Task { await resume(more) }
            await until { verbs.done.count == 1 }
            XCTAssertEqual(verbs.calls, [["--host", "studio.local", "--revive", "docs.json", "--json"] + words])
            verbs.done[0](Self.revived)
            let r = await task.value
            XCTAssertEqual(r.result, .string("docs"), r.error ?? "")
        }
        XCTAssertEqual(proc.calls.count, 0, "no message")
    }

    func testHowSuchAResumeFailsIsTold() async throws {
        let old = "dch: studio.local: does not support --revive --model and --effort (needs dch serve 1.320.0+)"
        for (status, line, error) in [(6, old, "Not resumed: Prosper or dch on studio is too old"),
                                      (7, "dch: studio.local: unreachable", "studio did not answer: it is not known whether it resumed. Look at it there."),
                                      (4, "dch: studio.local: no", "Resume failed: dch: studio.local: no")] as [(Int32, String, String)] {
            let (m, _, verbs) = try await history()
            m.store?.controlDch = Self.far
            let task = Task { await resume(Self.opus) }
            await until { verbs.done.count == 1 }
            verbs.done[0](AgentIsland.actionResult(status: status, output: Data((line + "\n").utf8)))
            let r = await task.value
            XCTAssertEqual(r.error, "docs on studio.local: " + error)
            XCTAssertEqual(verbs.calls.count, 1, "never run again")
        }
    }

    func testSuchAResumeWithNoEndInTimeIsUnknown() async throws {
        let (m, _, verbs) = try await history()
        m.store?.controlDch = Self.far
        ControlSessionsTalk.sleep = { _ in }
        let r = await resume(Self.opus)
        XCTAssertEqual(field(r, "resumed"), .string("unknown"), r.error ?? "")
        await until { verbs.done.count == 1 }
        verbs.done[0](Self.revived)
    }

    func testAModelDoesNotGoBesideAnotherName() async throws {
        let (m, child, verbs) = try await history()
        m.store?.controlDch = Self.far
        child.send(Self.all(Self.row(), Self.row("docs")) + "\n")
        await until { m.remotes.remoteSessions.contains { $0.name == "docs" } }
        let r = await resume(Self.opus)
        XCTAssertNotNil(r.error)
        XCTAssertEqual(verbs.calls, [])
    }

    func testTheSwitchTurnedOffDuringTheResumeSendsNothing() async throws {
        let (_, child, verbs) = try await history()
        let task = Task { await resume() }
        await until { verbs.done.count == 1 }
        Preferences.agentControlEnabled = false
        verbs.done[0](Self.revived)
        child.send(Self.all(Self.row("docs")) + "\n")
        let r = await task.value
        XCTAssertEqual(r.error, "docs: resumed as docs on studio.local, message not delivered: " + ControlChanges.offError)
        XCTAssertEqual(proc.calls.count, 0)
    }

    func testACancelledResumeSendsNoMessageLater() async throws {
        let (m, child, verbs) = try await history()
        let task = Task { await resume() }
        await until { verbs.done.count == 1 }
        verbs.done[0](Self.revived)
        await until { m.remotes.followCount == 1 }
        task.cancel()
        let r = await task.value
        XCTAssertNotNil(r.error)
        child.send(Self.all(Self.row("docs")) + "\n")
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(proc.calls.count, 0)
    }
}
