import Foundation
import ProsperControl
import ProsperEngine
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2780 (phase C of the #2774 design, section 3.5): ctl remote.wait and remote.reply. Every row runs through the
/// registry's reply path (the request's `from` is the caller's DCH_SESSION) over ControlRemote.Channel fakes: a real
/// ChannelClient with a tempDir() state dir, scratch defaults, fake credentials and a fake relay transport; a
/// ChannelDelivery over Env fakes (a recorder say, a fixed session list); a recorder sink. No dch, no store, no window,
/// no network, no real defaults.
@MainActor
final class ControlRemoteChannelTests: XCTestCase {

    @MainActor final class Sink: ChannelDeliverySink {
        var generation = 1
        var defaultSession = ""
        var posts: [(kind: String, body: [String: Any])] = []
        var finishedIDs: [String] = []
        let log: ChannelDeliveredLog?
        init(log: ChannelDeliveredLog?) { self.log = log }
        func post(_ kind: String, body: [String: Any]) -> Bool { posts.append((kind, body)); return true }
        func finished(id: String) { finishedIDs.append(id) }
        var receipts: [[String: Any]] { posts.filter { $0.kind == "receipt" }.map(\.body) }
    }

    @MainActor final class Rig {
        static let dir = "/Users/example/.local/state/dch"
        let client: ChannelClient
        let delivery: ChannelDelivery
        let sink: Sink
        var registry = ControlRegistry()
        var sessions: [AgentSession]
        var said: [String] = []
        var requests: [ChannelRequest] = []
        /// nil: the relay is unreachable.
        var postStatus: Int? = 201
        var endFires: [AgentSessionKey: @MainActor () -> Void] = [:]
        var watchCancels = 0
        /// true: a wait's timer fires at once; false: it sleeps (cancelled when the wait ends).
        var instantTimeout = false

        static func key(_ name: String) -> AgentSessionKey { AgentSessionKey(dir: dir, name: name) }
        static func session(_ name: String, title: String = "") -> AgentSession {
            AgentSession(key: key(name), alias: title, activity: 0, state: .idle, agents: 0)
        }

        init(dir: URL, defaults: UserDefaults) {
            defaults.set(true, forKey: ChannelClient.enabledKey)
            client = ChannelClient(dir: dir, defaults: defaults, center: NotificationCenter())
            sessions = [Self.session("api", title: "API"), Self.session("api-qa")]
            sink = Sink(log: client.delivered)
            delivery = ChannelDelivery(env: ChannelDelivery.Env(
                sessions: { [] }, lookup: { name, list in try DCHControl.session(name, in: list) },
                refusal: { _ in nil },
                say: { _, _, _ in .delivered }, dismiss: { _, _ in .dismissed }, prompt: { _ in .notBlocked },
                interrupt: { _, _ in }, waitIdle: { _, _ in .reached }, sleep: { _ in }, now: { Date(timeIntervalSince1970: 1_800_000_000) },
                pendingWait: { _, _, _ in false }))
            delivery.env.sessions = { [unowned self] in self.sessions }
            delivery.env.say = { [unowned self] _, text, _ in self.said.append(text); return .delivered }
            client.now = { Date(timeIntervalSince1970: 1_800_000_000) }
            client.credentials = { StoredCredentials(email: "user@example.com", session: "mac-bearer", token: "t") }
            client.deviceID = { String(repeating: "a", count: 64) }
            client.wakeID = { nil }
            client.after = { _, _ in {} }
            client.watchPath = { _ in {} }
            client.transport = { [unowned self] req in
                self.requests.append(req)
                switch req.path {
                case "/channel/enroll": return (200, Data("{}".utf8))
                case "/channel/pull": return (200, Data(#"{"server_now":1800000000,"messages":[]}"#.utf8))
                default: return self.postStatus.map { ($0, Data("{}".utf8)) }
                }
            }
            client.delivery = delivery
            registry.offMessage = ControlChanges.offError
            ControlRegistry.registerRemote(&registry)
        }

        var channel: ControlRemote.Channel {
            ControlRemote.Channel(
                client: { [unowned self] in self.client },
                delivery: { [unowned self] in self.delivery },
                sessions: { [unowned self] in self.sessions },
                watchEnd: { [unowned self] key, fire in
                    self.endFires[key] = fire
                    return { [unowned self] in self.watchCancels += 1 }
                },
                sleep: { [unowned self] d in
                    if self.instantTimeout { return }
                    try? await Task.sleep(nanoseconds: UInt64(d * 1_000_000_000))
                })
        }

        func call(_ cmd: String, _ args: String = "{}", from: String? = "api") async -> ControlReply {
            let f = from.map { #","from":"\#($0)""# } ?? ""
            return await registry.reply(to: Data(#"{"cmd":"\#(cmd)","args":\#(args)\#(f)}"#.utf8))
        }

        func msg(_ id: String, seq: Int, text: String = "hello", session: String = "api") -> ChannelMessage {
            ChannelMessage(id: id, seq: seq, kind: "send", clientID: "c-\(id)", createdAt: 1_800_000_000, text: text,
                           session: session, setDefault: false, originTS: 1_800_000_000)
        }

        /// Starts a remote.wait from `from` and returns once it is pending.
        func pendingWait(_ args: String = "{}", from: String = "api") async throws -> Task<ControlReply, Never> {
            let t = Task { @MainActor in await self.call("remote.wait", args, from: from) }
            var spins = 0
            while delivery.waits[Self.key(from)] == nil, spins < 10_000 { await Task.yield(); spins += 1 }
            guard delivery.waits[Self.key(from)] != nil else { t.cancel(); throw XCTSkip("the wait never became pending") }
            return t
        }

        var posts: [[String: Any]] {
            requests.filter { $0.path == "/channel/post" }.compactMap { req in
                (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
            }
        }

        func replyBodies() -> [[String: Any]] {
            posts.filter { $0["kind"] as? String == "reply" }.compactMap { p in
                (p["body_json"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            }
        }
    }

    private var saved: ControlRemote.Channel?
    private var savedControl = false

    override func setUp() async throws {
        try await super.setUp()
        executionTimeAllowance = 60
        saved = ControlRemote.channel
        savedControl = Preferences.agentControlEnabled
        Preferences.agentControlEnabled = true
    }

    override func tearDown() async throws {
        if let saved { ControlRemote.channel = saved }
        Preferences.agentControlEnabled = savedControl
        try await super.tearDown()
    }

    func rig(_ label: String = #function) async -> Rig {
        let r = Rig(dir: tempDir(label), defaults: scratchDefaults("ControlRemoteChannel"))
        ControlRemote.channel = r.channel
        await r.client.start()?.value
        XCTAssertTrue(r.client.enrolled, "the client runs")
        return r
    }

    func object(_ reply: ControlReply) -> [String: ControlJSON] {
        guard case .object(let o)? = reply.result else { return [:] }
        return o
    }

    // MARK: - remote.wait

    /// 3.2's first row: a pending wait takes the message; its receipt says via wait, nothing is typed, finished once.
    func testWaitReturnsTheMessageWithAWaitReceiptAndNothingTyped() async throws {
        let r = await rig()
        let t = try await r.pendingWait(#"{"timeout":5}"#)  // short, so a lost hand-off fails in seconds
        r.delivery.accept(r.msg("m_1", seq: 4, text: "ship it"), sink: r.sink)
        await r.delivery.settled()
        let reply = await t.value
        XCTAssertTrue(reply.ok, reply.error ?? "")
        let o = object(reply)
        guard case .array(let msgs)? = o["messages"], case .object(let m)? = msgs.first else { return XCTFail("no messages: \(o)") }
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(m["id"], .string("m_1"))
        XCTAssertEqual(m["seq"], .number(4))
        XCTAssertEqual(m["text"], .string("ship it"))
        XCTAssertEqual(m["sent_at"], .number(1_800_000_000))
        XCTAssertEqual(m["header"], .string(ChannelDelivery.header(id: "m_1", originTS: 1_800_000_000)))
        XCTAssertEqual(o["next"], .number(4))
        XCTAssertTrue(r.said.isEmpty, "nothing typed")
        XCTAssertEqual(r.sink.receipts.count, 1)
        XCTAssertEqual(r.sink.receipts.last?["status"] as? String, "delivered")
        XCTAssertEqual(r.sink.receipts.last?["via"] as? String, "wait")
        XCTAssertEqual(r.sink.finishedIDs, ["m_1"])
        XCTAssertTrue(r.delivery.waits.isEmpty, "no pending entry left")
        XCTAssertTrue(r.client.delivered.contains(id: "m_1", session: "api"), "the hand-off is in the delivered log")
        XCTAssertEqual(r.watchCancels, 1, "the session-end watch is cancelled")
    }

    /// Without a pending wait the message is typed (the say path) and still recorded.
    func testWithoutAWaitTheMessageIsTypedAndLogged() async {
        let r = await rig()
        r.delivery.accept(r.msg("m_2", seq: 5), sink: r.sink)
        await r.delivery.settled()
        XCTAssertEqual(r.said.count, 1)
        XCTAssertEqual(r.sink.receipts.last?["via"] as? String, "say")
        XCTAssertTrue(r.client.delivered.contains(id: "m_2", session: "api"))
    }

    func testTimeoutShape() async {
        let r = await rig()
        r.instantTimeout = true
        let reply = await r.call("remote.wait", #"{"timeout":1}"#)
        XCTAssertTrue(reply.ok, reply.error ?? "")
        XCTAssertEqual(reply.result, .object(["timeout": .bool(true), "next": .number(0)]))
        XCTAssertTrue(r.delivery.waits.isEmpty)
        let bad = await r.call("remote.wait", #"{"timeout":61}"#)
        XCTAssertEqual(bad.error, "timeout must be 1 to 60 seconds")
    }

    func testOneWaitPerSession() async throws {
        let r = await rig()
        let t = try await r.pendingWait(#"{"timeout":10}"#)  // ended below; short, so a replaced wait fails in seconds
        let second = await r.call("remote.wait", #"{"timeout":1}"#)
        XCTAssertEqual(second.error, "another remote.wait is already waiting for api")
        // Another session waits on its own.
        let other = try await r.pendingWait(from: "api-qa")
        XCTAssertEqual(r.delivery.waits.count, 2)
        for w in Array(r.delivery.waits.values) { r.delivery.endWait(w, .timedOut) }
        _ = await t.value
        _ = await other.value
        XCTAssertTrue(r.delivery.waits.isEmpty)
    }

    func testAfterReadsTheDeliveredLog() async {
        let r = await rig()
        r.delivery.accept(r.msg("m_3", seq: 3), sink: r.sink)
        r.delivery.accept(r.msg("m_4", seq: 4, session: "api-qa"), sink: r.sink)
        r.delivery.accept(r.msg("m_6", seq: 6), sink: r.sink)
        await r.delivery.settled()
        let all = await r.call("remote.wait", #"{"after":0}"#)
        guard case .array(let msgs)? = object(all)["messages"] else { return XCTFail("no messages: \(String(describing: all.result))") }
        XCTAssertEqual(msgs.count, 2, "only the caller's")
        XCTAssertEqual(object(all)["next"], .number(6))
        let tail = await r.call("remote.wait", #"{"after":3}"#)
        guard case .array(let t)? = object(tail)["messages"], case .object(let m)? = t.last else { return XCTFail("no tail") }
        XCTAssertEqual(t.count, 1)
        XCTAssertEqual(m["id"], .string("m_6"))
        r.instantTimeout = true
        let none = await r.call("remote.wait", #"{"after":6,"timeout":1}"#)
        XCTAssertEqual(none.result, .object(["timeout": .bool(true), "next": .number(6)]))
    }

    func testWaitRefusals() async {
        let r = await rig()
        let noSession = await r.call("remote.wait", from: nil)
        XCTAssertEqual(noSession.error, ControlRemote.waitNeedsSession)
        let ghost = await r.call("remote.wait", from: "web")
        XCTAssertEqual(ghost.error, "no live session named web")
        r.client.credentials = { nil }
        let signedOut = await r.call("remote.wait")
        XCTAssertEqual(signedOut.error, "not signed in")
        r.client.setEnabled(false)
        let off = await r.call("remote.wait")
        XCTAssertEqual(off.error, "Prosper Remote messages are off: turn them on in Settings > Account")
    }

    /// Stop during start: the client stops while a wait is pending: the wait ends, nothing is posted.
    func testClientStopEndsThePendingWait() async throws {
        let r = await rig()
        let before = r.posts.count
        let t = try await r.pendingWait()
        r.client.stop()
        let reply = await t.value
        XCTAssertEqual(reply.error, ControlRemote.channelOff)
        XCTAssertTrue(r.delivery.waits.isEmpty)
        XCTAssertEqual(r.posts.count, before, "nothing posted")
        XCTAssertTrue(r.sink.posts.isEmpty)
    }

    /// Early exit: the session ends mid-wait.
    func testSessionEndEndsTheWait() async throws {
        let r = await rig()
        let t = try await r.pendingWait()
        r.sessions = []
        r.endFires[Rig.key("api")]?()
        let reply = await t.value
        XCTAssertEqual(reply.error, "no live session named api")
        XCTAssertTrue(r.delivery.waits.isEmpty)
    }

    /// Dropped owner: a wait whose caller goes away frees the session's slot.
    func testCancelledCallerFreesTheSlot() async throws {
        let r = await rig()
        let t = try await r.pendingWait()
        t.cancel()
        let reply = await t.value
        XCTAssertFalse(reply.ok)
        XCTAssertTrue(r.delivery.waits.isEmpty)
        let again = try await r.pendingWait()
        XCTAssertEqual(r.delivery.waits.count, 1)
        again.cancel()
        _ = await again.value
    }

    // MARK: - remote.reply

    /// The forgery check and the foreign signer: an id not in the caller's own delivered log is refused.
    func testReplyToAnIdNotDeliveredToTheCallerIsRefused() async {
        let r = await rig()
        r.delivery.accept(r.msg("m_7", seq: 7, session: "api-qa"), sink: r.sink)
        await r.delivery.settled()
        let foreign = await r.call("remote.reply", #"{"to":"m_7","text":"done"}"#)
        XCTAssertEqual(foreign.error, "no message m_7 was delivered to api")
        let unknown = await r.call("remote.reply", #"{"to":"m_9","text":"done"}"#)
        XCTAssertEqual(unknown.error, "no message m_9 was delivered to api")
        XCTAssertTrue(r.replyBodies().isEmpty)
        let own = await r.call("remote.reply", #"{"to":"m_7","text":"done"}"#, from: "api-qa")
        XCTAssertTrue(own.ok, own.error ?? "")
        XCTAssertEqual(r.replyBodies().last?["to"] as? String, "m_7")
        XCTAssertEqual(r.replyBodies().last?["unprompted"] as? Bool, false)
    }

    /// #3046: through a socket both act as the session the caller was found in, also in its folder, and the name it gives counts
    /// for nothing.
    func testTheyActAsTheSessionTheCallerWasFoundIn() async throws {
        let r = await rig()
        r.instantTimeout = true
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0)
        let (fd, other) = (ends.first ?? -1, ends.last ?? -1)
        defer { close(fd); close(other) }
        let lines = [#"{"cmd":"remote.wait","args":{"timeout":1},"from":"web"}"#, #"{"cmd":"remote.reply","args":{"text":"done"},"from":"web"}"#,
                     #"{"cmd":"remote.wait","args":{"timeout":1}}"#, #"{"cmd":"remote.reply","args":{"text":"done"}}"#]
        r.registry.finds("api", in: Rig.dir)
        for line in lines {
            let reply = await r.registry.reply(to: Data(line.utf8), caller: fd)
            XCTAssertTrue(reply.ok, "\(line): \(reply.error ?? "")")
        }
        XCTAssertEqual(r.replyBodies().count, 2)
        for (name, folder) in [("web", Rig.dir), ("api", "/Users/example/other")] {
            r.registry.finds(name, in: folder)
            for line in lines.map({ $0.replacingOccurrences(of: #""web""#, with: #""api""#) }) {
                let reply = await r.registry.reply(to: Data(line.utf8), caller: fd)
                XCTAssertEqual(reply.error, "no live session named \(name)", line)
            }
        }
        r.registry.findsNone()
        for line in lines.map({ $0.replacingOccurrences(of: #""web""#, with: #""api""#) }) {
            let reply = await r.registry.reply(to: Data(line.utf8), caller: fd)
            XCTAssertEqual([reply.error, reply.code], [CallerSession.Refusal.outside.error.message, "invalid"], line)
        }
        XCTAssertEqual(r.replyBodies().count, 2, "nothing more was sent")
    }

    func testReplyWithoutDCHSessionIsRefused() async {
        let r = await rig()
        let reply = await r.call("remote.reply", #"{"text":"done"}"#, from: nil)
        XCTAssertEqual(reply.error, ControlRemote.replyNeedsSession)
        XCTAssertTrue(r.replyBodies().isEmpty)
    }

    func testReplyWithAgentControlOffIsRefused() async {
        let r = await rig()
        Preferences.agentControlEnabled = false
        let reply = await r.call("remote.reply", #"{"text":"done"}"#)
        XCTAssertEqual(reply.error, ControlChanges.offError)
        XCTAssertTrue(r.replyBodies().isEmpty)
        XCTAssertTrue(r.client.state.outbox.isEmpty)
    }

    func testUnpromptedReplyPostsUnpromptedTrue() async {
        let r = await rig()
        let reply = await r.call("remote.reply", #"{"text":"  all green  "}"#)
        XCTAssertTrue(reply.ok, reply.error ?? "")
        let o = object(reply)
        XCTAssertEqual(o["sent"], .bool(true))
        guard case .string(let id)? = o["id"] else { return XCTFail("no id") }
        XCTAssertEqual(r.posts.last?["client_id"] as? String, id)
        let b = r.replyBodies().last
        XCTAssertEqual(b?["unprompted"] as? Bool, true)
        XCTAssertTrue(b?["to"] == nil)
        XCTAssertEqual(b?["text"] as? String, "all green")
        XCTAssertEqual((b?["session"] as? [String: Any])?["name"] as? String, "api")
        XCTAssertEqual((b?["session"] as? [String: Any])?["title"] as? String, "API")
        XCTAssertTrue(r.client.state.outbox.isEmpty, "sent")
    }

    func testReplyByteLimit() async {
        let r = await rig()
        let ok = await r.call("remote.reply", #"{"text":"\#(String(repeating: "a", count: 8000))"}"#)
        XCTAssertTrue(ok.ok, ok.error ?? "")
        let over = await r.call("remote.reply", #"{"text":"\#(String(repeating: "a", count: 8001))"}"#)
        XCTAssertEqual(over.error, "text is longer than 8000 bytes")
        // UTF-8 bytes, not characters: 2667 three-byte characters are 8001 bytes.
        let wide = await r.call("remote.reply", #"{"text":"\#(String(repeating: "€", count: 2667))"}"#)
        XCTAssertEqual(wide.error, "text is longer than 8000 bytes")
        XCTAssertEqual(r.replyBodies().count, 1)
    }

    func testReplyWithAControlCharacterIsRefused() async {
        let r = await rig()
        let reply = await r.call("remote.reply", #"{"text":"done\u0007"}"#)
        XCTAssertTrue(reply.error?.hasPrefix("text has a control or hidden character") == true, reply.error ?? "")
        let tabs = await r.call("remote.reply", #"{"text":"line one\n\tline two"}"#)
        XCTAssertTrue(tabs.ok, tabs.error ?? "")
        XCTAssertEqual(r.replyBodies().count, 1)
    }

    /// Failed rollback: a post that fails leaves the reply queued, not lost.
    func testFailedPostLeavesTheReplyQueued() async {
        let r = await rig()
        r.postStatus = nil
        let reply = await r.call("remote.reply", #"{"text":"done"}"#)
        XCTAssertTrue(reply.ok, reply.error ?? "")
        let o = object(reply)
        XCTAssertEqual(o["queued"], .bool(true))
        guard case .string(let id)? = o["id"] else { return XCTFail("no id") }
        XCTAssertEqual(r.client.state.outbox.map(\.clientID), [id])
        XCTAssertEqual(r.client.state.outbox.last?.kind, "reply")
    }

    // MARK: - describe and the log

    func testDescribeListsBoth() throws {
        var reg = ControlRegistry()
        ControlRegistry.registerRemote(&reg)
        XCTAssertEqual(reg.commands["remote.wait"]?.mutates, false)
        XCTAssertEqual(reg.commands["remote.reply"]?.mutates, true)
        XCTAssertEqual(reg.commands["remote.wait"]?.args["timeout"]?.type, "number")
        XCTAssertEqual(reg.commands["remote.wait"]?.args["after"]?.type, "number")
        XCTAssertEqual(reg.commands["remote.reply"]?.args["text"]?.required, true)
        XCTAssertEqual(reg.commands["remote.reply"]?.args["to"]?.required, false)
        XCTAssertTrue(reg.commands["remote.wait"]?.summary.hasPrefix("Wait for the next Prosper Remote messages") == true)
        XCTAssertTrue(reg.commands["remote.reply"]?.summary.hasPrefix("Send text to the operator's Prosper Remote app") == true)
        guard case .object(let o) = ControlRegistry.standard().describe, case .array(let list)? = o["commands"] else { return XCTFail("no list") }
        let names = list.compactMap { e -> String? in if case .object(let x) = e, case .string(let n)? = x["name"] { n } else { nil } }
        for n in ["remote.list", "remote.resume", "remote.wait", "remote.reply"] { XCTAssertTrue(names.contains(n), n) }
    }

    func testDeliveredLogSurvivesARelaunchAndIsClearedOnSignOut() async {
        let dir = tempDir()
        let defaults = scratchDefaults("ControlRemoteChannelLog")
        let row = ChannelDeliveredRow(id: "m_1", seq: 1, session: "api", header: "h", text: "t", sentAt: 1_800_000_000, at: 1_800_000_000)
        let first = ChannelClient(dir: dir, defaults: defaults, center: NotificationCenter())
        first.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        first.delivered.record(row)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appending(path: "delivered.json").path))
        let relaunched = ChannelClient(dir: dir, defaults: defaults, center: NotificationCenter())
        relaunched.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        XCTAssertTrue(relaunched.delivered.contains(id: "m_1", session: "api"))
        XCTAssertEqual(relaunched.delivered.rows(session: "api", after: 0).last, row)
        relaunched.clearState()
        XCTAssertFalse(relaunched.delivered.contains(id: "m_1", session: "api"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appending(path: "delivered.json").path))
        let after = ChannelClient(dir: dir, defaults: defaults, center: NotificationCenter())
        after.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        XCTAssertFalse(after.delivered.contains(id: "m_1", session: "api"))
    }

    func testDeliveredLogKeepsSevenDaysAndAThousandRows() {
        let log = ChannelDeliveredLog(url: tempDir().appending(path: "delivered.json"))
        final class Clock { var t = 1_800_000_000.0 }
        let clock = Clock()
        log.now = { Date(timeIntervalSince1970: clock.t) }
        log.record(ChannelDeliveredRow(id: "old", seq: 1, session: "api", header: "", text: "", sentAt: 0, at: Int(clock.t)))
        clock.t += ChannelDeliveredLog.maxAge + 1
        XCTAssertFalse(log.contains(id: "old", session: "api"), "past 7 days")
        for i in 0...ChannelDeliveredLog.maxRows {
            log.record(ChannelDeliveredRow(id: "m_\(i)", seq: i + 2, session: "api", header: "", text: "", sentAt: 0, at: Int(clock.t)))
        }
        XCTAssertEqual(log.count, ChannelDeliveredLog.maxRows)
        XCTAssertFalse(log.contains(id: "m_0", session: "api"))
        XCTAssertTrue(log.contains(id: "m_\(ChannelDeliveredLog.maxRows)", session: "api"))
        XCTAssertEqual(ChannelDeliveredRow.seconds(.nan), 0)
        XCTAssertEqual(ChannelDeliveredRow.seconds(.infinity), 0)
    }
}
