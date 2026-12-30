import Foundation
import ProsperControl
import ProsperEngine
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3287: the reading commands with `host`, through ControlRegistry.reply as the channel's calls go. The list of the other
/// Macs has a fake child, every dch run is a recorder: no dch, no host, no window.
@MainActor
final class ControlFarTests: XCTestCase {
    private typealias Fake = AgentWindowRemoteFollowTests.FakeFollow
    private let base = AgentWindowD1Tests()   // its store and sessions

    /// Answers each argv from a table; the rest did not run.
    private final class Runs: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[String]] = [], _maxes: [Int] = [], answers: [String: (Int32, Data)] = [:]
        var calls: [[String]] { lock.withLock { _calls } }
        var maxes: [Int] { lock.withLock { _maxes } }
        func set(_ args: String, _ status: Int32, _ out: String) { lock.withLock { answers[args] = (status, Data(out.utf8)) } }
        func hit(_ args: [String], _ max: Int = 0) -> (status: Int32, out: Data) {
            lock.withLock {
                _calls.append(args)
                _maxes.append(max)
                let a = answers[args.joined(separator: " ")] ?? (-1, Data())
                return (a.0, a.1)
            }
        }
    }

    private final class Version: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [Int]? = [1, 310, 0]
        var value: [Int]? {
            get { lock.withLock { kept } }
            set { lock.withLock { kept = newValue } }
        }
    }

    private var runs = Runs(), xray = Runs(), list = AgentRemoteSessions(), follows: [Fake] = [], version = Version()
    private var restore: () -> Void = {}

    override func setUp() async throws {
        let s = (ControlSessions.islandStore, ControlSessions.model, ControlFar.remotes, ControlFar.run, ControlFar.hold, ControlXray.sleep)
        let x = (XrayPanels.run, XrayPanels.probed, XrayPanels.namesHere, XrayPanels.shimmed)
        restore = {
            (ControlSessions.islandStore, ControlSessions.model, ControlFar.remotes, ControlFar.run, ControlFar.hold, ControlXray.sleep) = s
            (XrayPanels.run, XrayPanels.probed, XrayPanels.namesHere, XrayPanels.shimmed) = x
        }
        let runs = runs, xray = xray, list = list
        use(["api"])
        ControlSessions.model = { nil }
        ControlFar.remotes = { list }
        ControlFar.run = { dch, args, max in dch == "/fake/dch" ? runs.hit(args, max) : (-1, Data()) }
        ControlFar.hold = { try? await Task.sleep(for: .seconds(60)) }
        XrayPanels.run = { _, args, _ in xray.hit(args) }
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 310, 0])
        XrayPanels.namesHere = { [] }
        XrayPanels.shimmed = { false }
        list.remoteFollowVersion = { [version] in version.value }
        list.remoteFollowStart = { [weak self] args, _, data, exit in
            let f = Fake(args, data, exit)
            self?.follows.append(f)
            return f
        }
        list.remoteAfter = { _, _ in }
    }

    override func tearDown() async throws { restore() }

    /// This Mac's sessions, all working.
    private func use(_ names: [String], dch: [Int] = [1, 310, 0]) {
        let st = base.store(names.map { base.session($0, .working) })
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: dch)
        ControlSessions.islandStore = { st }
    }

    private static func row(_ name: String, _ host: String = "studio", state: String = "idle", stale: Bool = false, activity: Int = 1_767_000_060) -> String {
        #"{"name":"\#(name)","alias":"","host":"\#(host)","state":"\#(state)","stale":\#(stale),"cwd":"/Users/example/\#(name)","agent":"claude","activity":\#(activity),"agents":2,"shells":1,"questions":3,"group":"Ops"}"#
    }
    private static func lists(_ rows: [String], _ hosts: [String: Bool] = ["studio": false]) -> String {
        let named = hosts.keys.sorted().map { #"{"host":"\#($0)","stale":\#(hosts[$0]!)}"# }
        return #"{"sessions":["# + rows.joined(separator: ",") + #"],"hosts":["# + named.joined(separator: ",") + "]}"
    }
    private static let once = "--ls-json --remote --with-hosts"

    /// Somebody reads the list, and it says `json`.
    private func speak(_ json: String) {
        if follows.isEmpty { list.want(.island) }
        follows.last?.send(json + "\n")
    }

    private func call(_ cmd: String, _ args: [String: ControlJSON] = [:]) async -> ControlReply {
        await ControlRegistry.standard().reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args)))
    }
    private func far(_ cmd: String, _ name: String? = "api", _ more: [String: ControlJSON] = [:], host: String = "studio") async -> ControlReply {
        var args = more
        args["host"] = .string(host)
        if let name { args[cmd.hasPrefix("xray.") ? "session" : "name"] = .string(name) }
        return await call(cmd, args)
    }
    private func obj(_ j: ControlJSON?) -> [String: ControlJSON] { if case .object(let o)? = j { o } else { [:] } }
    private func rows(_ j: ControlJSON?, _ key: String = "sessions") -> [[String: ControlJSON]] {
        if case .array(let a)? = obj(j)[key] { a.map { obj($0) } } else { [] }
    }
    private func until(_ holds: () -> Bool, _ line: UInt = #line) async {
        for _ in 0..<4_000 where !holds() { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(holds(), line: line)
    }

    // MARK: The host

    private static let reads: [(String, [String: ControlJSON])] = [
        ("sessions.list", [:]), ("sessions.get", [:]), ("sessions.wait", [:]), ("sessions.screen", [:]), ("sessions.transcript", [:]),
        ("xray.search", ["query": .string("build")]), ("xray.ref", ["path": .string("a.swift")]), ("xray.chapters", [:]),
        ("xray.tasks", [:]), ("xray.memory", [:]), ("xray.recap", [:]),
    ]

    func testAHostNobodyListsIsRefusedByEveryReadAndNeverCalled() async {
        speak(Self.lists([Self.row("api")]))
        for (cmd, more) in Self.reads {
            for host in ["", " ", "nope", "-x", "studio ", "Studio", "studio:api", "this-mac"] {
                let r = await far(cmd, cmd == "sessions.list" ? nil : "api", more, host: host)
                XCTAssertEqual(r.error, "no other Mac is known as \"\(host)\" (remote.list lists them)", "\(cmd) \(host)")
            }
        }
        XCTAssertEqual(runs.calls + xray.calls, [])
    }

    func testEveryReadSaysItTakesAHost() {
        let all = ControlRegistry.standard().commands
        for (cmd, _) in Self.reads { XCTAssertEqual(all[cmd]?.args["host"], DCHControl.host, cmd) }
        XCTAssertTrue(all.keys.filter { $0.hasPrefix("xray.") }.allSatisfy { all[$0]?.args["host"] != nil }, "a new X-ray read needs one too")
    }

    func testAFolderIsOfThisMac() async {
        speak(Self.lists([Self.row("api")]))
        for (cmd, more) in Self.reads where cmd.hasPrefix("xray.") {
            let r = await far(cmd, nil, more.merging(["cwd": .string("/Users/example/api")]) { $1 })
            XCTAssertEqual(r.error, ControlFar.cwdHere, cmd)
        }
        XCTAssertEqual(xray.calls, [])
    }

    func testTheSameNameHereAndThereIsNeverMixedUp() async {
        speak(Self.lists([Self.row("api", state: "blocked"), Self.row("web")]))
        let here = await call("sessions.get", ["name": .string("api")]), there = await far("sessions.get")
        XCTAssertEqual(obj(here.result)["status"], .string("working"))
        XCTAssertTrue(obj(here.result)["host"] == nil)
        XCTAssertEqual(obj(there.result)["status"], .string("needs-you"))
        XCTAssertEqual(obj(there.result)["host"], .string("studio"))
        use(["docs"])
        let gone = await far("sessions.get", "docs")
        XCTAssertEqual(gone.error, "no live session named docs on studio (sessions.list with host lists them)", "only here")
    }

    func testWithoutAHostOnlyThisMacIsLookedAt() async {
        speak(Self.lists([Self.row("web")]))
        for name in ["web", "studio:web"] {
            for (cmd, key) in [("sessions.get", "name"), ("sessions.wait", "name"), ("sessions.screen", "name"), ("sessions.transcript", "name"), ("xray.tasks", "session")] {
                let r = await call(cmd, [key: .string(name)])
                XCTAssertEqual(r.error, "no live session named \(name) (sessions.list lists them)" + ControlFar.hint, cmd)
            }
        }
        let none = await call("sessions.get", ["name": .string("nope")])
        XCTAssertEqual(none.error, "no live session named nope (sessions.list lists them)", "nobody has it: as before")
        XCTAssertEqual(runs.calls + xray.calls, [])
    }

    func testALocalReplyIsAsBeforeAndRunsNothing() async throws {
        let r = await call("sessions.list"), st = try ControlSessions.store()
        XCTAssertEqual(r.line, ControlReply(ok: true, result: try ControlSessions.list(), error: nil).line)
        let got = await call("sessions.get", ["name": .string("api")])
        XCTAssertEqual(got.line, ControlReply(ok: true, result: try ControlSessionsRead.row(st.sessions[0], in: st), error: nil).line)
        XCTAssertEqual(runs.calls, [])
        XCTAssertEqual(follows.count, 0)
    }

    func testTheIslandOffAShimAndAnOldDchAreRefusedInWords() async throws {
        use(["api"], dch: [1, 40, 0])
        let old = await far("sessions.list", nil)
        XCTAssertEqual(old.error, "another Mac needs dch 1.41.0")
        ControlSessions.islandStore = { nil }
        for cmd in ["sessions.list", "remote.list"] {
            let off = await call(cmd, cmd == "remote.list" ? [:] : ["host": .string("studio")])
            XCTAssertEqual(off.error, ControlSessions.islandOff, cmd)
        }
        use(["api"])
        try ControlSessions.store().shim = DchShimBackend(path: "/fake/shim", handshake: SessionBackendTests.info(["say"]))
        speak(Self.lists([Self.row("api")]))
        for (cmd, more) in Self.reads {
            let r = await far(cmd, cmd == "sessions.list" ? nil : "api", more)
            XCTAssertEqual(r.error, "sessions of another Mac are not offered by the dch shim", cmd)
        }
        XCTAssertEqual(runs.calls + xray.calls, [])
    }

    func testAnEngineReadsNoOtherMac() async {
        let port = EngineControlSessionsTests.FakePort()
        do {
            _ = try await port.far("sessions.list", ["host": .string("studio")])
            XCTFail("answered")
        } catch { XCTAssertEqual((error as? ControlError)?.message, "sessions of another Mac are not read here: leave out host") }
        XCTAssertEqual(port.calls, [])
    }

    func testANameWithAColonThereHasNoXray() async {
        speak(Self.lists([Self.row("a:b")]))
        for cmd in ["xray.tasks", "sessions.transcript"] {
            let r = await far(cmd, "a:b")
            XCTAssertEqual(r.error, "a:b on studio cannot be read from here: its name has \":\"", cmd)
        }
        XCTAssertEqual(xray.calls, [])
    }

    // MARK: The list

    func testTheListThatIsReadNowAnswersWithoutACall() async {
        speak(Self.lists([Self.row("api"), Self.row("web", "mini")], ["studio": false, "mini": false]))
        let r = await far("sessions.list", nil), o = obj(r.result), s = rows(r.result).first ?? [:]
        XCTAssertEqual(o["host"], .string("studio"))
        XCTAssertEqual(o["stale"], .bool(false))
        XCTAssertEqual(rows(r.result).count, 1, "one Mac's alone")
        XCTAssertEqual(s, ["name": .string("api"), "title": .string("api"), "state": .string(AgentState.idle.label), "agent": .string("claude"),
                           "cwd": .string("/Users/example/api"), "group": .string("Ops"), "stale": .bool(false), "subagents": .number(2), "shells": .number(1)],
                       "and no word of its questions")
        XCTAssertEqual(runs.calls, [])
    }

    func testWhatAFarRowDoesNotSayIsNull() async {
        speak(Self.lists([#"{"name":"api","host":"studio","group":null}"#]))
        let s = rows((await far("sessions.list", nil)).result).first ?? [:]
        for key in ["state", "agent", "cwd", "subagents", "shells"] { XCTAssertEqual(s[key], .null, key) }
        XCTAssertEqual(s["group"], .string(""), "it said: in none")
        let got = obj((await far("sessions.get")).result)
        for key in ["status", "activity", "model", "effort", "prs", "merged"] { XCTAssertEqual(got[key], .null, key) }
    }

    func testAStaleMacIsSaidToBeAndItsCountsAreNotOfNow() async {
        speak(Self.lists([Self.row("api", stale: true)], ["studio": true, "mini": true]))
        let r = await far("sessions.list", nil), s = rows(r.result).first ?? [:]
        XCTAssertEqual(obj(r.result)["stale"], .bool(true))
        XCTAssertEqual([s["state"], s["subagents"], s["shells"]], [.null, .null, .null])
        let mini = await far("sessions.list", nil, host: "mini")
        XCTAssertEqual(mini.error, "mini does not answer now: what runs there is not known", "never an empty list")
        XCTAssertEqual(runs.calls, [])
    }

    func testNobodyReadsTheListSoItIsReadOnce() async {
        runs.set(Self.once, 0, Self.lists([Self.row("api")]))
        let r = await far("sessions.list", nil)
        XCTAssertEqual(rows(r.result).count, 1)
        XCTAssertEqual(runs.calls, [["--ls-json", "--remote", "--with-hosts"]])
        XCTAssertEqual(runs.maxes, [ControlFar.maxList])
        XCTAssertEqual(follows.count, 0, "no child stays")
        use(["api"], dch: [1, 304, 0])
        runs.set("--ls-json --remote", 0, "[" + Self.row("api") + "]")
        let old = await far("sessions.list", nil)
        XCTAssertEqual(rows(old.result).count, 1, "the bare list of an older dch")
        for (status, out) in [(-1, ""), (1, ""), (DchCommand.overCap, ""), (0, "not json"), (0, #"{"sessions":"#)] {
            runs.set("--ls-json --remote", status, out)
            let bad = await far("sessions.list", nil)
            XCTAssertEqual(bad.error, ControlFar.listFailed, "\(status) \(out)")
        }
    }

    /// The one call gives a Mac 0.3 s; a slower one is asked by itself, and its own rows have other keys.
    func testAMacTooSlowForTheOneCallIsAskedItself() async {
        runs.set(Self.once, 0, Self.lists([], ["studio": true]))
        runs.set("--host studio --ls-json", 0, #"[{"name":"api","alias":"","state":"blocked","activity_epoch":1767000060,"agents":1,"shells":[{"pid":1},{"pid":2}]}]"#)
        let r = await far("sessions.list", nil), s = rows(r.result).first ?? [:]
        XCTAssertEqual(obj(r.result)["stale"], .bool(false))
        XCTAssertEqual(s["state"], .string(AgentState.blocked.label))
        XCTAssertEqual(s["shells"], .number(2))
        let got = await far("sessions.get")
        XCTAssertEqual(obj(got.result)["activity"], .string("2025-12-29T09:21:00Z"))
        XCTAssertEqual(runs.calls.prefix(2), [["--ls-json", "--remote", "--with-hosts"], ["--host", "studio", "--ls-json"]])
        for (status, words) in [(4, "studio refused to give its sessions"), (6, "the dch on studio is too old to give its sessions"),
                                (7, "studio cannot be reached"), (-1, "studio did not answer in time"), (DchCommand.overCap, DCHControl.tooLarge),
                                (1, "studio could not give its sessions"), (0, "studio could not give its sessions")] as [(Int32, String)] {
            runs.set("--host studio --ls-json", status, "no list")
            let bad = await far("sessions.list", nil)
            XCTAssertEqual(bad.error, words)
        }
        runs.set(Self.once, 0, Self.lists([Self.row("api", stale: true)], ["studio": true]))
        runs.set("--host studio --ls-json", 7, "")
        let kept = await far("sessions.list", nil)
        XCTAssertEqual(obj(kept.result)["stale"], .bool(true), "what it said last, and that it is old")
        runs.set("--host studio --ls-json", 4, "")
        let refused = await far("sessions.list", nil)
        XCTAssertEqual(refused.error, "studio refused to give its sessions", "nothing of a Mac that refuses us")
    }

    func testRemoteListNeedsNoWindow() async {
        runs.set(Self.once, 0, Self.lists([Self.row("api")], ["studio": false, "mini": true, "den": false]))
        let r = await call("remote.list"), hosts = rows(r.result, "hosts")
        XCTAssertEqual(obj(r.result)["listing"], .bool(false), "read once")
        XCTAssertEqual(hosts.map { $0["host"] }, [.string("den"), .string("mini"), .string("studio")])
        XCTAssertEqual(hosts.map { $0["stale"] }, [.bool(false), .bool(true), .bool(false)])
        XCTAssertEqual(hosts.first?["sessions"], .array([]), "it has none")
        XCTAssertEqual(hosts.dropFirst().first?["sessions"], .null, "it has not said")
        XCTAssertEqual(rows(hosts.last.map { .object($0) }).first?["subagents"], .number(2))
        XCTAssertEqual(hosts.last?["history"], .null, "no window read the records")
        speak(Self.lists([Self.row("api")]))
        let live = await call("remote.list")
        XCTAssertEqual(obj(live.result)["listing"], .bool(true))
        XCTAssertEqual(runs.calls.count, 1)
    }

    func testAnotherMacsTextIsCleanedAndAnAmbiguousTitleRefused() async {
        speak(Self.lists([#"{"name":"a","alias":"Fix\u202e it","host":"studio","state":"idle"}"#, #"{"name":"b","alias":"fix it","host":"studio","state":"idle"}"#]))
        let r = await far("sessions.list", nil)
        XCTAssertEqual(rows(r.result).map { $0["title"] }, [.string("Fix it"), .string("fix it")])
        let two = await far("sessions.get", "FIX IT")
        XCTAssertEqual(two.error, "2 sessions on studio are named FIX IT: use the name, not the title")
    }

    // MARK: sessions.wait

    private func wait(_ more: [String: ControlJSON] = [:]) -> Task<ControlReply, Never> {
        Task { await far("sessions.wait", "api", more.merging(["timeout": .number(20)]) { a, _ in a }) }
    }

    func testAWaitFollowsTheListOnlyWhileItRuns() async {
        runs.set(Self.once, 0, Self.lists([Self.row("api", state: "working")]))
        let t = wait()
        await until { follows.count == 1 }
        follows.last?.send(Self.lists([Self.row("api", state: "working")]) + "\n")
        follows.last?.send(Self.lists([Self.row("api", state: "idle")]) + "\n")
        let r = await t.value
        XCTAssertEqual(r.result, .object(["reached": .bool(true), "state": .string("idle")]))
        XCTAssertEqual(follows.last?.stops, 1, "its child ends with it")
        XCTAssertEqual(runs.calls.count, 1)
    }

    func testTwoWaitsShareTheListAndLeaveAReadersChildAlone() async {
        speak(Self.lists([Self.row("api", state: "working")]))
        let a = wait(), b = wait(["state": .string("needs-you")])
        await until { list.followCount == 2 }
        speak(Self.lists([Self.row("api", state: "blocked")]))
        let needs = await b.value
        XCTAssertEqual(needs.result, .object(["reached": .bool(true), "state": .string("needs-you")]))
        speak(Self.lists([Self.row("api", state: "done")]))
        let idle = await a.value
        XCTAssertEqual(idle.result, .object(["reached": .bool(true), "state": .string("done")]))
        XCTAssertEqual(follows.count, 1)
        XCTAssertEqual(follows.last?.stops, 0, "the island still reads it")
        XCTAssertEqual(list.followCount, 0)
    }

    func testChangedWaitsForAMoveOfItsOwn() async {
        speak(Self.lists([Self.row("api")]))
        let t = wait(["changed": .bool(true)])
        await until { list.followCount == 1 }
        speak(Self.lists([Self.row("api"), Self.row("web")]))
        await Task.yield()
        XCTAssertEqual(list.followCount, 1, "another session's change")
        speak(Self.lists([Self.row("api", activity: 1_767_000_120)]))
        let r = await t.value
        XCTAssertEqual(r.result, .object(["reached": .bool(true), "state": .string("idle")]))
    }

    func testEndedNeedsAnAnswerOfThatMac() async {
        speak(Self.lists([Self.row("api", state: "working")]))
        let ends = wait(["state": .string("ended")])
        await until { list.followCount == 1 }
        speak(Self.lists([]))
        let ended = await ends.value
        XCTAssertEqual(ended.result, .object(["reached": .bool(true), "state": .string("ended")]))
        for gone in [Self.lists([Self.row("api", stale: true)], ["studio": true]), Self.lists([], ["studio": true]), Self.lists([], [:])] {
            speak(Self.lists([Self.row("api", state: "working")]))
            let t = wait(["state": .string("ended")])
            await until { list.followCount == 1 }
            speak(gone)
            let away = await t.value
            XCTAssertEqual(away.error, "studio does not answer now: what runs there is not known", gone)
        }
    }

    func testAChildThatEndsEarlyOrAMacThatNeverAnswersIsNotTheEnd() async {
        runs.set(Self.once, 0, Self.lists([Self.row("api", state: "working")]))
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        ControlFar.hold = { for await _ in held { return } }
        let t = wait(["state": .string("ended")])
        await until { follows.count == 1 }
        follows.last?.exit(1)
        await Task.yield()
        XCTAssertEqual(list.followCount, 1, "it waits on")
        release.yield()
        let r = await t.value
        XCTAssertEqual(r.error, "studio does not answer now: what runs there is not known")
        XCTAssertEqual(list.followCount, 0)
    }

    func testAWaitEndsAtItsDeadlineWhenItsCallerLeavesAndWithADchThatCannotFollow() async {
        speak(Self.lists([Self.row("api", state: "working")]))
        ControlXray.sleep = { _ in }
        let late = await far("sessions.wait", "api", ["timeout": .number(3)])
        XCTAssertEqual(late.error, DCHControl.waitLate("idle", 3))
        await until { list.followCount == 0 }
        ControlXray.sleep = { _ in try? await Task.sleep(for: .seconds(60)) }
        let left = wait()
        await until { list.followCount == 1 }
        left.cancel()
        let r = await left.value
        XCTAssertFalse(r.ok)
        await until { list.followCount == 0 }
        list.unwant(.island)
        version.value = [1, 61, 0]
        runs.set(Self.once, 0, Self.lists([Self.row("api", state: "working")]))
        let old = await wait().value
        XCTAssertEqual(old.error, ControlFar.waitNeeds)
        XCTAssertEqual(list.followCount, 0)
    }

    func testAWaitWhoseChildNeverStartsAndOneLeftWhileItsDchIsProbed() async {
        runs.set(Self.once, 0, Self.lists([Self.row("api", state: "working")]))
        ControlFar.hold = {}
        var starts = 0
        list.remoteFollowStart = { _, _, _, _ in
            starts += 1
            return nil
        }
        let r = await wait().value
        XCTAssertEqual(r.error, "studio does not answer now: what runs there is not known")
        XCTAssertEqual([starts, list.followCount], [1, 0])

        ControlFar.hold = { try? await Task.sleep(for: .seconds(60)) }
        let late = AgentRemoteSessions(), gate = DispatchSemaphore(value: 0), probed = expectation(description: "probed")
        ControlFar.remotes = { late }
        late.remoteOffMain = true
        late.remoteFollowVersion = {
            _ = gate.wait(timeout: .now() + 20)
            probed.fulfill()
            return [1, 310, 0]
        }
        late.remoteFollowStart = { _, _, _, _ in
            starts += 1
            return nil
        }
        let t = wait()
        await until { late.followCount == 1 }
        t.cancel()
        _ = await t.value
        await until { late.followCount == 0 }
        gate.signal()
        await fulfillment(of: [probed], timeout: 25)
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertEqual(starts, 1, "nobody waits: no child")
    }

    func testAListThatIsGoneIsLeftWithoutAWord() {
        var gone: AgentRemoteSessions? = AgentRemoteSessions()
        gone?.remoteFollowVersion = { [1, 310, 0] }
        gone?.remoteFollowStart = { _, _, _, _ in nil }
        gone?.remoteAfter = { _, _ in }
        let leave = gone?.follow {}
        weak let kept = gone
        gone = nil
        XCTAssertTrue(kept == nil, "a wait holds no list")
        leave?()
    }

    // MARK: sessions.screen

    func testAScreenIsReadOnItsMac() async {
        speak(Self.lists([Self.row("api"), Self.row("a:b")]))
        runs.set("--host studio --read api", 0, "one\ntwo\u{202E}\tx\nthree\n\n")
        let r = await far("sessions.screen", "api", ["lines": .number(2)])
        XCTAssertEqual(r.result, .object(["host": .string("studio"), "name": .string("api"), "lines": .number(2), "text": .string("two x\nthree")]))
        XCTAssertEqual(runs.calls, [["--host", "studio", "--read", "api"]])
        XCTAssertEqual(runs.maxes, [DCHControl.screenMaxChars * 4])
        for (status, words) in [(4, "studio refused to give that screen"), (6, "the dch on studio is too old to give that screen"),
                                (7, "studio cannot be reached"), (-1, "studio did not answer in time"), (DchCommand.overCap, DCHControl.tooLarge),
                                (1, "studio could not give that screen")] as [(Int32, String)] {
            runs.set("--host studio --read api", status, "text")
            let bad = await far("sessions.screen")
            XCTAssertEqual(bad.error, words)
        }
        let n = runs.calls.count, colon = await far("sessions.screen", "a:b")
        XCTAssertEqual(colon.error, "a:b on studio cannot be read from here: its name has \":\"")
        XCTAssertEqual(runs.calls.count, n)
    }

    // MARK: xray.* and sessions.transcript

    private static let chapters = #"{"schema":1,"chapters":[{"offset":0,"i":1,"at":100,"title":"Fix the build","kind":"prompt","response":"Done\nall"},{"offset":50,"i":2,"at":null,"title":"x","summary":"a job ended","kind":"prompt","auto":true},{"offset":90,"i":3,"at":300,"title":"Go\u202e on","kind":"prompt"}]}"#

    func testEachXrayReadGoesToItsMac() async {
        speak(Self.lists([Self.row("api")]))
        let head = ["--host", "studio", "--xray", "api"]
        let want: [String: [String]] = [
            "xray.chapters": ["--json"], "xray.tasks": ["--tasks", "--json"], "xray.memory": ["--memory", "--json"],
            "xray.search": ["--search", "build", "--scope", "project", "--json"], "xray.recap": ["--since"], "sessions.transcript": ["--json"],
            "xray.ref": ["--ref", "a.swift", "--scope", "project", "--full"],
        ]
        for (cmd, more) in Self.reads {
            guard let rest = want[cmd] else { continue }
            let n = xray.calls.count
            let r = await far(cmd, "api", more)
            XCTAssertEqual(r.error, "host unreachable", cmd)
            XCTAssertEqual(xray.calls.count, n + 1, cmd)
            XCTAssertEqual(xray.calls.last.map { Array($0.prefix(4 + rest.count)) }, head + rest, cmd)
        }
        xray.set("--host studio --xray api --json", 0, Self.chapters)
        let ok = await far("xray.chapters")
        XCTAssertEqual(obj(ok.result)["total"], .number(3))
        xray.set("--host studio --xray api --json", 6, "")
        let old = await far("xray.chapters")
        XCTAssertEqual(old.error, DCHControl.refused)
    }

    func testANamesakeOfThisMacIsNotReadInItsPlace() async {
        speak(Self.lists([Self.row("api")]))
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 305, 0])
        XrayPanels.namesHere = { ["studio:api"] }
        let r = await far("xray.tasks")
        XCTAssertTrue(r.error?.hasPrefix("api on studio cannot be told apart") == true, r.error ?? "")
        XCTAssertEqual(xray.calls, [])
    }

    /// sec-1's N1: the target lost on the way is a refusal, never this Mac's session of the same name.
    func testAHostWithNoTargetBoundReadsNothing() async {
        for host in [ControlJSON.string("studio"), .null] {
            do {
                _ = try await ControlXray.search(["session": .string("api"), "query": .string("build"), "host": host])
                XCTFail("read")
            } catch { XCTAssertEqual((error as? ControlError)?.message, "Nothing was read: the session is on another Mac") }
        }
        XCTAssertEqual(xray.calls, [])
    }

    func testATranscriptIsMadeOfTheChapters() async {
        speak(Self.lists([Self.row("api")]))
        xray.set("--host studio --xray api --json", 0, Self.chapters)
        func entry(_ at: ControlJSON, _ kind: String, _ text: String) -> ControlJSON { .object(["at": at, "kind": .string(kind), "text": .string(text)]) }
        let first = [entry(.number(100), "user", "Fix the build"), entry(.number(100), "assistant", "Done\nall")]
        let last = [entry(.null, "notice", "a job ended"), entry(.number(300), "user", "Go on")]
        func read(_ more: [String: ControlJSON]) async -> ControlReply { await far("sessions.transcript", "api", more) }
        let all = await read([:]), tail = await read(["limit": .number(2)]), head = await read(["since": .number(0), "limit": .number(1)])
        XCTAssertEqual(all.result, .object(["entries": .array(first + last), "next": .number(90)]))
        XCTAssertEqual(tail.result, .object(["entries": .array(last), "next": .number(90)]))
        XCTAssertEqual(head.result, .object(["entries": .array(first), "next": .number(50)]), "a prompt is never cut from its answer")
        let on = await read(["since": .number(50)]), again = await read(["since": .number(90), "limit": .number(1)])
        XCTAssertEqual(on.result, .object(["entries": .array(last), "next": .number(90)]))
        XCTAssertEqual(again.result, .object(["entries": .array(Array(last.suffix(1))), "next": .number(90)]))
        let past = await read(["since": .number(91)])
        XCTAssertEqual(past.error, "since is past that session's newest prompt (90)")
        xray.set("--host studio --xray api --json", 0, #"{"schema":2,"chapters":[]}"#)
        let other = await read([:])
        XCTAssertEqual(other.error, DCHControl.noChapters)
    }
}
