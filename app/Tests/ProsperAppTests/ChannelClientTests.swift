import AppKit
import CryptoKit
import XCTest
@testable import ProsperApp

/// #2776 (phase B1 of #2774): the channel client. A fake relay (transport), fake timers, a fake clock, a test signing
/// key in place of the server's, a private NotificationCenter, a tempDir() state dir and scratch defaults: no network,
/// no real home, no real Keychain, no real wake notification.
@MainActor
final class ChannelClientTests: XCTestCase {

    final class Cancels: @unchecked Sendable {
        private let lock = NSLock()
        private var ids = Set<Int>()
        func insert(_ id: Int) { lock.lock(); ids.insert(id); lock.unlock() }
        func contains(_ id: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return ids.contains(id) }
    }

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    @MainActor final class Sink: ChannelDelivering {
        var got: [ChannelMessage] = []
        var finish = false
        func deliver(_ message: ChannelMessage, client: ChannelClient) {
            got.append(message)
            if finish { client.finished(id: message.id) }
        }
    }

    @MainActor final class Rig {
        struct Timer { let delay: TimeInterval; let id: Int; let fire: @MainActor () -> Void }
        let dir: URL
        let defaults: UserDefaults
        let center = NotificationCenter()
        let key = Curve25519.Signing.PrivateKey()
        let macID = String(repeating: "a", count: 64)
        let email = "user@example.com"
        var clock: TimeInterval = 1_800_000_000
        var timers: [Timer] = []
        let cancels = Cancels()
        var nextID = 0
        var requests: [ChannelRequest] = []
        var enrollStatus: Int? = 200
        /// Answers taken first, one per enrolment, before enrollStatus.
        var enrollQueue: [Int?] = []
        /// Enroll's down_seq; nil answers "{}" (no field).
        var enrollDownSeq: Int?
        var pullStatus: Int? = 200
        var postStatus: [Int?] = []
        var pages: [[ChannelEnvelope]] = []
        var hold: Set<String> = []
        var held: [CheckedContinuation<(status: Int, body: Data)?, Never>] = []
        var heldAnswer: (status: Int, body: Data)?
        var failWrites = false
        var creds: StoredCredentials?
        var pathFire: (@MainActor () -> Void)?
        let sink = Sink()

        init(dir: URL, defaults: UserDefaults) {
            self.dir = dir
            self.defaults = defaults
            creds = StoredCredentials(email: email, session: "mac-bearer", token: "t")
        }

        func make() -> ChannelClient {
            let c = ChannelClient(dir: dir, defaults: defaults, center: center)
            c.now = { [unowned self] in Date(timeIntervalSince1970: self.clock) }
            c.after = { [unowned self] delay, fire in
                let id = self.nextID
                self.nextID += 1
                self.timers.append(Timer(delay: delay, id: id, fire: fire))
                return { [cancels] in cancels.insert(id) }
            }
            c.credentials = { [unowned self] in self.creds }
            c.deviceID = { [unowned self] in self.macID }
            c.wakeID = { "0123456789abcdef-api" }
            let pub = key.publicKey
            c.verifyRelay = { sig, msg in
                guard let d = SupporterToken.b64urlDecode(sig) else { return false }
                return pub.isValidSignature(d, for: Data(msg.utf8))
            }
            c.writeState = { [unowned self] s, url in self.failWrites ? false : ChannelClient.seal(s, to: url) }
            c.watchPath = { [unowned self] fire in
                self.pathFire = fire
                return {}
            }
            c.transport = { [unowned self] req in
                self.requests.append(req)
                if self.hold.contains(req.path) {
                    return await withCheckedContinuation { self.held.append($0) }
                }
                switch req.path {
                case "/channel/enroll":
                    let s = self.enrollQueue.isEmpty ? self.enrollStatus : self.enrollQueue.removeFirst()
                    // The relay's enroll answer (channelStore.mjs enroll: {ok, enabled, down_seq}) when down_seq is set.
                    let body = self.enrollDownSeq.map { "{\"ok\":true,\"enabled\":true,\"down_seq\":\($0)}" } ?? "{}"
                    return s.map { ($0, Data(body.utf8)) }
                case "/channel/pull":
                    guard let s = self.pullStatus else { return nil }
                    let page = self.pages.isEmpty ? [] : self.pages.removeFirst()
                    return (s, Self.page(page))
                default:
                    let s = self.postStatus.isEmpty ? 201 : self.postStatus.removeFirst()
                    return s.map { ($0, Data("{}".utf8)) }
                }
            }
            c.delivery = sink
            return c
        }

        /// The pull answer's shape (design 4.3, "Mac read": the down envelopes in seq order, with server_now).
        static func page(_ envelopes: [ChannelEnvelope]) -> Data {
            struct Page: Encodable { let server_now: Int; let messages: [ChannelEnvelope] }
            return (try? JSONEncoder().encode(Page(server_now: 1_800_000_000, messages: envelopes))) ?? Data()
        }

        func env(seq: Int, id: String? = nil, clientID: String? = nil, email: String? = nil, mac: String? = nil,
                 text: String = "hello", originTS: Double? = nil, badSig: Bool = false, json given: String? = nil) -> ChannelEnvelope {
            let body: [String: Any] = ["origin_ts": originTS ?? clock, "text": text]
            let json = given ?? String(data: try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]), encoding: .utf8)!
            let unsigned = ChannelEnvelope(id: id ?? "m_\(seq)", seq: seq, kind: "send", mac_id: mac ?? macID,
                                           email: email ?? self.email, client_id: clientID ?? "c-\(seq)",
                                           created_at: Int(clock), body_json: json, relay_sig: nil)
            var sig = try! key.signature(for: Data(ChannelClient.relayCanonical(unsigned).utf8))
            if badSig { sig = try! Curve25519.Signing.PrivateKey().signature(for: Data(ChannelClient.relayCanonical(unsigned).utf8)) }
            let b64 = sig.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            return ChannelEnvelope(id: unsigned.id, seq: seq, kind: "send", mac_id: unsigned.mac_id, email: unsigned.email,
                                   client_id: unsigned.client_id, created_at: unsigned.created_at,
                                   body_json: json, relay_sig: b64)
        }

        var live: [Timer] { timers.filter { !cancels.contains($0.id) } }

        func json(_ r: ChannelRequest) -> [String: Any] {
            ((try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any]) ?? [:]
        }

        func requests(_ path: String) -> [ChannelRequest] { requests.filter { $0.path == path } }

        /// The bodies the outbox posted, parsed: kind, client_id and the body object.
        func posts() -> [(kind: String, clientID: String, body: [String: Any])] {
            requests("/channel/post").map { r in
                let o = json(r)
                let b = ((o["body_json"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]) ?? [:]
                return ((o["kind"] as? String) ?? "", (o["client_id"] as? String) ?? "", b)
            }
        }

        func resumeHeld(_ answer: (status: Int, body: Data)?) {
            let all = held
            held = []
            for c in all { c.resume(returning: answer) }
        }
    }

    private func rig() -> Rig { Rig(dir: tempDir(), defaults: scratchDefaults("channel")) }

    /// Waits on main (the run loop and the main queue turn) until `cond` holds, at most 2 s.
    private func until(_ what: String, _ cond: () -> Bool) async {
        for _ in 0..<200 where !cond() { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(cond(), "timed out waiting for: \(what)")
    }

    /// Enabled, enrolled and its first pull scheduled.
    private func started(_ r: Rig) async -> ChannelClient {
        let c = r.make()
        await c.setEnabled(true)?.value
        XCTAssertTrue(c.enrolled)
        return c
    }

    // MARK: - #3254: a sign-in rings

    /// Rings and lets the first try end.
    private func ring(_ c: ChannelClient, _ stillWaits: @escaping @MainActor () -> Bool = { true }) async {
        await c.ringSignIn("si-abcdefghijklmnopqrstuvwxyz", while: stillWaits)?.value
    }

    func testASignInIsPostedOnceAndNotThroughTheOutbox() async throws {
        let r = rig(), c = await started(r)
        r.clock += 0.7
        await ring(c)
        let request = try XCTUnwrap(r.requests("/channel/post").first), body = r.json(request)
        XCTAssertEqual(r.requests("/channel/post").count, 1)
        XCTAssertEqual(request.bearer, "mac-bearer")
        XCTAssertEqual(Set(body.keys), ["mac_id", "kind", "client_id", "body_json"], "the server takes no other key")
        XCTAssertEqual([body["mac_id"] as? String, body["kind"] as? String], [r.macID, "signin"])
        XCTAssertEqual(body["body_json"] as? String, #"{"for":"si-abcdefghijklmnopqrstuvwxyz","origin_ts":1800000000}"#)
        XCTAssertTrue(c.state.outbox.isEmpty)
        XCTAssertFalse(c.post("signin", body: ["for": "si-1"]), "never kept for later")
    }

    func testASignInThatIsOverIsNotPosted() async {
        let r = rig(), c = await started(r)
        await ring(c) { false }
        XCTAssertTrue(r.requests("/channel/post").isEmpty)
        var waits = true
        r.postStatus = [nil]
        await ring(c) { waits }
        let again = r.live.last { $0.delay == ChannelClient.busyInterval }
        XCTAssertNotNil(again?.id)
        waits = false
        again?.fire()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(r.requests("/channel/post").count, 1, "over before the second try")
    }

    /// 409: enough for this hour. 400: a wrong form. Any answer at all is the end of it.
    func testAnAnsweredSignInIsNotPostedAgain() async {
        for status in [200, 201, 400, 409, 429, 500, 503] {
            let r = rig(), c = await started(r), timers = r.timers.count
            r.postStatus = [status]
            await ring(c)
            XCTAssertEqual(r.requests("/channel/post").count, 1, "\(status)")
            XCTAssertEqual(r.timers.count, timers, "\(status): no second try is planned")
            XCTAssertTrue(c.running, "\(status)")
        }
        let r = rig(), c = await started(r)
        r.postStatus = [401]
        await ring(c)
        XCTAssertFalse(c.running, "signed out on the server, as with every other post")
    }

    func testASignInThatReachedNobodyIsPostedOnceMore() async {
        let r = rig(), c = await started(r)
        r.postStatus = [nil, nil]
        await ring(c)
        let again = r.live.last { $0.delay == ChannelClient.busyInterval }, timers = r.timers.count
        again?.fire()
        await until("the second try") { r.requests("/channel/post").count == 2 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(r.timers.count, timers, "no third")
        let bodies = r.requests("/channel/post").map(\.body)
        XCTAssertEqual(bodies.first, bodies.last, "the same request")
    }

    /// Signed out, switched off or not enrolled: no push. The request stands in the list of the phone all the same.
    func testWithoutAnEnrolmentNoSignInIsPosted() async {
        let r = rig(), c = r.make()
        await ring(c)
        r.enrollStatus = 402
        await c.setEnabled(true)?.value
        await ring(c)
        r.enrollStatus = 200
        await c.setEnabled(true)?.value
        c.stop()
        await ring(c)
        XCTAssertTrue(r.requests("/channel/post").isEmpty)
    }

    // MARK: - Failure row 2: relay down

    func testPullBacksOffOn5xx() async {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 1)]]
        await c.pullOnce()  // traffic: the fast window
        XCTAssertEqual(r.live.last?.delay, ChannelClient.busyInterval)
        r.pullStatus = 500
        var delays: [TimeInterval] = []
        for _ in 0..<5 {
            await c.pullOnce()
            delays.append(r.live.last?.delay ?? -1)
        }
        XCTAssertEqual(delays, [10, 20, 40, 60, 60], "doubling from 5 s, capped at 60 s")
        XCTAssertTrue(c.running)
        r.pullStatus = 200
        await c.pullOnce()
        XCTAssertEqual(r.live.last?.delay, ChannelClient.busyInterval, "a good pull resets the backoff")
        r.pullStatus = nil  // network error: the same backoff
        await c.pullOnce()
        XCTAssertEqual(r.live.last?.delay, 10)
        XCTAssertEqual(r.live.count, 1, "one pull timer, never two")
    }

    func testOutboxResendsInOrderWithTheSameClientID() async {
        let r = rig()
        let c = await started(r)
        r.postStatus = [503, nil, 201, 201]
        XCTAssertTrue(c.post("receipt", body: ChannelClient.receipt(for: "m_1", status: "delivered")))
        XCTAssertTrue(c.post("reply", body: ["text": "pong", "unprompted": true]))
        XCTAssertFalse(c.post("send", body: [:]), "only up kinds")
        await until("first attempt") { r.posts().count == 1 }
        for n in 2...4 {
            await until("retry timer") { r.live.contains { $0.delay < ChannelClient.idleInterval && $0.delay > 0 } || r.posts().count >= n }
            if r.posts().count < n, let t = r.live.last(where: { $0.delay > 0 && $0.delay < ChannelClient.idleInterval }) {
                r.cancels.insert(t.id)
                t.fire()
            }
            await until("attempt \(n)") { r.posts().count >= n }
        }
        await until("outbox empty") { c.state.outbox.isEmpty }
        let p = r.posts()
        XCTAssertEqual(p.map { $0.kind }, ["receipt", "receipt", "receipt", "reply"])
        XCTAssertEqual(Set(p.prefix(3).map { $0.clientID }).count, 1, "a resend keeps its client_id")
        XCTAssertNotEqual(p.first?.clientID, p.last?.clientID)
        XCTAssertEqual(p.last?.body["text"] as? String, "pong")
        XCTAssertNotNil(p.last?.body["origin_ts"])
    }

    func testOutboxSurvivesARelaunch() async {
        let r = rig()
        let c = await started(r)
        r.postStatus = [nil]
        c.post("reply", body: ["text": "queued"])
        await until("attempt") { r.posts().count == 1 }
        c.stop()
        let b = r.make()
        await b.setEnabled(true)?.value
        await until("resent after launch") { r.posts().count == 2 }
        XCTAssertEqual(r.posts().first?.clientID, r.posts().last?.clientID)
    }

    // MARK: - Failure row 4: duplicates

    func testRepeatedIDIsDroppedBeforeDelivery() async {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 1)], [r.env(seq: 1)], [r.env(seq: 2, id: "m_1")], [r.env(seq: 3, clientID: "c-1")], [r.env(seq: 4)],
                   [r.env(seq: 2, id: "m_fresh", clientID: "c-fresh")]]
        for _ in 0..<6 { await c.pullOnce() }
        XCTAssertEqual(r.sink.got.map(\.id), ["m_1", "m_4"], "a re-served seq, a repeated id, a repeated client_id and a fresh id at a seq at or below the cursor never reach delivery")
        XCTAssertEqual(c.state.cursor, 4)
        XCTAssertEqual(r.posts().count, 0, "a duplicate gets no receipt")
    }

    func testSeenRingKeepsTheLastThousand() async {
        let r = rig()
        let c = await started(r)
        r.sink.finish = true
        r.pages = [(1...600).map { r.env(seq: $0) }]
        await c.pullOnce()
        XCTAssertEqual(c.state.seen.count, ChannelClient.ringSize)
        XCTAssertEqual(c.state.seen.last, "c-600")
        XCTAssertFalse(c.state.seen.contains("m_1"), "the oldest went")
        XCTAssertEqual(r.sink.got.count, 600)
        XCTAssertTrue(c.state.inFlight.isEmpty, "finished ids leave the in-flight list")
    }

    // MARK: - Failure row 10: sign-out

    func testSignOutDisablesBeforeLogoutAndClearsTheStateFiles() async {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 1)]]
        await c.pullOnce()
        XCTAssertTrue(FileManager.default.fileExists(atPath: c.stateURL.path))
        let owed = c.prepareSignOut()
        XCTAssertTrue(owed)
        XCTAssertFalse(c.running)
        XCTAssertFalse(c.enabled)
        XCTAssertFalse(r.defaults.bool(forKey: ChannelClient.enabledKey), "the switch goes off with the account")
        XCTAssertTrue(r.live.isEmpty, "no loop left")
        let calls = Calls()
        let enrollsBefore = r.requests("/channel/enroll").count
        await SupporterClient.runSignOutCalls(disableChannel: owed, offline: true, logout: true, wakeMeta: true, perform: { call in
            calls.add("\(call)")
            if call == .channelDisable { _ = await c.postEnroll(enabled: false, bearer: "mac-bearer", generation: nil) }
            if call == .logout {
                let disabled = await MainActor.run { r.requests("/channel/enroll").count > enrollsBefore }
                calls.add(disabled ? "logout-after-disable" : "logout-before-disable")
            }
        }, clear: {
            calls.add("clear")
            c.clearState()
        })
        XCTAssertEqual(calls.all, ["channelDisable", "offline", "logout", "logout-after-disable", "wakeMeta", "clear"])
        XCTAssertEqual(r.requests("/channel/enroll").last.map { r.json($0)["enabled"] as? Bool }, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.stateURL.path), "state files cleared")
        XCTAssertEqual(c.state, ChannelState())
    }

    func testSignOutWithTheChannelNeverOnPostsNoDisable() async {
        let r = rig()
        let c = r.make()
        XCTAssertFalse(c.prepareSignOut())
        let calls = Calls()
        await SupporterClient.runSignOutCalls(disableChannel: false, offline: false, logout: true, wakeMeta: false,
                                              perform: { calls.add("\($0)") }, clear: { calls.add("clear") })
        XCTAssertEqual(calls.all, ["logout", "clear"])
    }

    // MARK: - Failure row 12: early exit

    func testUnauthorizedHaltsWithASettingsLine() async {
        for code in [401, 403] {
            let r = rig()
            let c = await started(r)
            r.pullStatus = code
            await c.pullOnce()
            XCTAssertFalse(c.running, "\(code)")
            XCTAssertEqual(c.statusLine, ChannelClient.signedOutLine)
            XCTAssertTrue(r.live.isEmpty, "\(code): no tight retry, no loop")
        }
        let r = rig()
        r.enrollStatus = 401
        let c = r.make()
        await c.setEnabled(true)?.value
        XCTAssertFalse(c.running)
        XCTAssertEqual(c.statusLine, ChannelClient.signedOutLine)
        XCTAssertTrue(r.live.isEmpty)
    }

    func testServerErrorBacksOffAndContinues() async {
        let r = rig()
        let c = await started(r)
        r.pullStatus = 500
        await c.pullOnce()
        XCTAssertTrue(c.running)
        XCTAssertNil(c.statusLine)
        XCTAssertEqual(r.live.count, 1)
        XCTAssertGreaterThanOrEqual(r.live.last?.delay ?? 0, ChannelClient.idleInterval)
        r.pullStatus = 200
        r.pages = []
        await c.pullOnce()
        XCTAssertTrue(c.running)
        // A body that does not decode is "other errors": back off and go on.
        let r2 = rig()
        let c2 = await started(r2)
        c2.transport = { _ in (200, Data("not json".utf8)) }
        await c2.pullOnce()
        XCTAssertTrue(c2.running)
        XCTAssertEqual(r2.live.count, 1)
        // An enrolment that fails on 5xx retries later, it does not halt.
        let r3 = rig()
        r3.enrollStatus = 500
        let c3 = r3.make()
        await c3.setEnabled(true)?.value
        XCTAssertTrue(c3.running)
        XCTAssertFalse(c3.enrolled)
        XCTAssertEqual(r3.live.count, 1)
    }

    // MARK: - Failure row 15: foreign signer

    func testBadRelaySigIsDroppedWithAnUnverifiedReceipt() async {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 1, badSig: true)], [r.env(seq: 1, badSig: true)]]
        await c.pullOnce()
        await c.pullOnce()
        XCTAssertTrue(r.sink.got.isEmpty)
        XCTAssertEqual(c.state.cursor, 0, "a forged seq never moves the cursor")
        await until("receipt posted") { r.posts().count == 1 }
        XCTAssertEqual(r.posts().first?.body["reason"] as? String, "unverified")
        XCTAssertEqual(r.posts().first?.body["for"] as? String, "m_1")
        XCTAssertEqual(r.posts().first?.body["status"] as? String, "not_delivered")
        XCTAssertEqual(r.posts().count, 1, "one receipt, not one per re-serve")
    }

    func testMissingRelaySigIsUnverified() async {
        let r = rig()
        let c = await started(r)
        let e = r.env(seq: 1)
        r.pages = [[ChannelEnvelope(id: e.id, seq: 1, kind: e.kind, mac_id: e.mac_id, email: e.email, client_id: e.client_id,
                                    created_at: e.created_at, body_json: e.body_json, relay_sig: nil)]]
        await c.pullOnce()
        XCTAssertTrue(r.sink.got.isEmpty)
        await until("receipt") { r.posts().count == 1 }
    }

    func testAnotherEmailIsDroppedAndPostsNothing() async {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 1, email: "other@example.com")]]
        await c.pullOnce()
        XCTAssertTrue(r.sink.got.isEmpty)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(r.posts().count, 0, "nothing goes back on this account's channel for another account")
        XCTAssertTrue(c.state.outbox.isEmpty)
    }

    func testEmailIsComparedNormalised() async {
        let r = rig()
        r.creds = StoredCredentials(email: " User@Example.COM ", session: "mac-bearer", token: "t")
        let c = await started(r)
        r.pages = [[r.env(seq: 1, email: "USER@example.com")]]
        await c.pullOnce()
        XCTAssertEqual(r.sink.got.count, 1)
    }

    func testAnotherMacIDIsDroppedWithAnUnverifiedReceipt() async {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 1, mac: String(repeating: "b", count: 64))]]
        await c.pullOnce()
        XCTAssertTrue(r.sink.got.isEmpty)
        await until("receipt") { r.posts().count == 1 }
        XCTAssertEqual(r.posts().first?.body["reason"] as? String, "unverified")
        XCTAssertEqual(r.posts().first?.body["detail"] as? String, "mac_id")
    }

    func testOriginMoreThanFiveMinutesAheadIsDropped() async {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 1, originTS: r.clock + 301), r.env(seq: 2, originTS: r.clock + 300),
                    r.env(seq: 3, originTS: r.clock - 86_400 * 6)]]
        await c.pullOnce()
        XCTAssertEqual(r.sink.got.map(\.id), ["m_2", "m_3"], "5 min ahead is the limit; an old message never expires (OQ-2772)")
        await until("receipt") { r.posts().count == 1 }
        XCTAssertEqual(r.posts().first?.body["detail"] as? String, "origin_ts")
    }

    /// The canonical is the relay's relayCanonical (#2775) to the byte: nine fields, no expires_at.
    func testRelaySigOverTheRelaysExactCanonicalIsAccepted() async {
        let r = rig()
        let c = await started(r)
        let body = "{\"origin_ts\":\(r.clock),\"text\":\"hi\"}"
        let hash = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
        let canon = ["prosper-channel-relay-v1", r.email, r.macID, "m_9", "9", String(Int(r.clock)), "send", "c-9", hash]
            .joined(separator: "\n")
        let unsigned = ChannelEnvelope(id: "m_9", seq: 9, kind: "send", mac_id: r.macID, email: r.email, client_id: "c-9",
                                       created_at: Int(r.clock), body_json: body, relay_sig: nil)
        XCTAssertEqual(ChannelClient.relayCanonical(unsigned), canon)
        let sig = try! r.key.signature(for: Data(canon.utf8)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        r.pages = [[ChannelEnvelope(id: "m_9", seq: 9, kind: "send", mac_id: r.macID, email: r.email, client_id: "c-9",
                                    created_at: Int(r.clock), body_json: body, relay_sig: sig)]]
        await c.pullOnce()
        XCTAssertEqual(r.sink.got.map(\.id), ["m_9"], "a signature over the relay's exact string verifies")
        XCTAssertEqual(r.posts().count, 0, "no unverified receipt")
    }

    func testTheEmbeddedKeyRefusesAnotherSigner() {
        let c = ChannelClient(dir: tempDir(), defaults: scratchDefaults("channel"), center: NotificationCenter())
        let msg = "prosper-channel-relay-v1\nuser@example.com"
        let sig = try! Curve25519.Signing.PrivateKey().signature(for: Data(msg.utf8)).base64EncodedString()
        XCTAssertFalse(c.verifyRelay(sig, msg))
        XCTAssertFalse(c.verifyRelay("", msg))
    }

    // MARK: - Lifecycle: stop during start

    func testStopDuringEnrollIgnoresTheLateAnswerAndLeavesNoLoop() async {
        let r = rig()
        r.hold = ["/channel/enroll"]
        let c = r.make()
        let task = c.setEnabled(true)
        await until("enroll in flight") { r.held.count == 1 }
        _ = c.setEnabled(false)
        r.hold = []
        r.resumeHeld((200, Data("{}".utf8)))
        await task?.value
        XCTAssertFalse(c.running)
        XCTAssertFalse(c.enrolled)
        XCTAssertTrue(r.live.isEmpty, "no pull loop remains")
        XCTAssertTrue(r.requests("/channel/pull").isEmpty)
        XCTAssertEqual(r.requests("/channel/enroll").last.map { r.json($0)["enabled"] as? Bool }, false,
                       "a relay that enabled late is told to disable")
    }

    func testStopDuringFirstPullIgnoresTheLateAnswer() async {
        let r = rig()
        let c = await started(r)
        r.hold = ["/channel/pull"]
        let pull = Task { await c.pullOnce() }
        await until("pull in flight") { r.held.count == 1 }
        _ = c.setEnabled(false)
        r.resumeHeld((200, Rig.page([r.env(seq: 1)])))
        await pull.value
        XCTAssertTrue(r.sink.got.isEmpty, "the late page is not ours")
        XCTAssertEqual(c.state.cursor, 0)
        XCTAssertTrue(r.live.isEmpty)
    }

    // MARK: - Lifecycle: failed rollback

    func testEnableWhoseStateWriteFailsPostsDisable() async {
        let r = rig()
        r.failWrites = true
        let c = r.make()
        await c.setEnabled(true)?.value
        XCTAssertEqual(r.requests("/channel/enroll").map { r.json($0)["enabled"] as? Bool }, [true, false])
        XCTAssertFalse(c.enabled)
        XCTAssertFalse(c.running)
        XCTAssertEqual(c.statusLine, ChannelClient.unsavedLine)
        XCTAssertFalse(r.defaults.bool(forKey: ChannelClient.pendingDisableKey), "the relay took the disable")
        XCTAssertTrue(r.live.isEmpty)
    }

    func testFailedDisableIsRetriedAtNextLaunch() async {
        let r = rig()
        r.failWrites = true
        r.enrollQueue = [200, 500]  // the enable is taken, its rollback disable is not
        let c = r.make()
        await c.setEnabled(true)?.value
        XCTAssertEqual(r.requests("/channel/enroll").map { r.json($0)["enabled"] as? Bool }, [true, false])
        XCTAssertTrue(r.defaults.bool(forKey: ChannelClient.pendingDisableKey), "owed")
        c.stop()
        // The next launch: the switch is off, the disable is retried and settles.
        let next = r.make()
        XCTAssertFalse(next.enabled)
        let before = r.requests("/channel/enroll").count
        await next.launch()?.value
        XCTAssertEqual(r.requests("/channel/enroll").count, before + 1)
        XCTAssertEqual(r.requests("/channel/enroll").last.map { r.json($0)["enabled"] as? Bool }, false)
        XCTAssertFalse(r.defaults.bool(forKey: ChannelClient.pendingDisableKey))
        r.creds = nil
        XCTAssertTrue(r.make().launch() == nil, "signed out: no launch enroll")
    }

    /// #2775 review: a signed-in launch with the switch off enrolls once with enabled:false, so the relay records
    /// this Mac's Bearer; no pull loop follows, and a failed enroll retries with the backoff.
    func testSwitchOffLaunchEnrollsOnceDisabledAndStartsNoLoop() async {
        let r = rig()
        let c = r.make()
        XCTAssertFalse(c.enabled)
        await c.launch()?.value
        XCTAssertEqual(r.requests("/channel/enroll").count, 1)
        XCTAssertEqual(r.requests("/channel/enroll").last.map { r.json($0)["enabled"] as? Bool }, false)
        XCTAssertEqual(r.requests("/channel/enroll").last?.bearer, "mac-bearer")
        XCTAssertTrue(r.requests("/channel/pull").isEmpty)
        XCTAssertTrue(r.live.isEmpty, "no pull loop, no retry timer")
        XCTAssertFalse(c.running)

        // A failed launch enroll is retried with the backoff, once per timer, and stops when it is taken.
        let r2 = rig()
        r2.enrollQueue = [500, 200]
        let c2 = r2.make()
        await c2.launch()?.value
        XCTAssertEqual(r2.live.count, 1)
        XCTAssertEqual(r2.live.last?.delay, c2.backoff(ChannelClient.idleInterval, failures: 1))
        r2.live.last?.fire()
        await until("retry") { r2.requests("/channel/enroll").count == 2 }
        await until("settled") { r2.requests("/channel/enroll").count == 2 }
        XCTAssertEqual(r2.timers.count, 1, "taken: no further retry timer")
        XCTAssertEqual(r2.requests("/channel/enroll").last.map { r2.json($0)["enabled"] as? Bool }, false)
        XCTAssertTrue(r2.requests("/channel/pull").isEmpty)
    }

    /// #2816: launch takes the account startup already read and asks the credentials seam for nothing; without one it reads.
    func testLaunchUsesTheAccountHandedOverAndReadsNoneItself() async {
        let given = StoredCredentials(email: "user@example.com", session: "given-bearer", token: "t")
        for on in [false, true] {
            for stored in [given, nil] {
                let r = rig()
                r.defaults.set(on, forKey: ChannelClient.enabledKey)
                let c = r.make()
                var reads = 0
                c.credentials = {
                    reads += 1
                    return r.creds
                }
                let task = c.launch(stored: stored)
                XCTAssertEqual(reads, stored == nil ? 1 : 0, "switch on: \(on)")
                await task?.value
                XCTAssertEqual(r.requests("/channel/enroll").first?.bearer, stored == nil ? "mac-bearer" : "given-bearer", "switch on: \(on)")
                c.stop()
            }
        }
    }

    // MARK: - f1: the request budget (design 14): every 4xx but 408/429 is final

    func testLaunchEnroll404SendsOneRequestLeavesNoTimerAndStopsForTheRun() async {
        let r = rig()
        r.enrollStatus = 404
        let c = r.make()
        await c.launch()?.value
        XCTAssertEqual(r.requests("/channel/enroll").count, 1)
        XCTAssertTrue(r.timers.isEmpty, "a 404 schedules no retry")
        XCTAssertTrue(c.relayAbsent)
        XCTAssertTrue(c.launch() == nil, "no launch enroll again in this app run")
        XCTAssertEqual(r.requests("/channel/enroll").count, 1)
        // A 400 is final too, but only a 404 says the relay has no routes: the next launch call still enrolls.
        let r2 = rig()
        r2.enrollStatus = 400
        let c2 = r2.make()
        await c2.launch()?.value
        XCTAssertTrue(r2.timers.isEmpty, "a 400 schedules no retry")
        XCTAssertFalse(c2.relayAbsent)
        await c2.launch()?.value
        XCTAssertEqual(r2.requests("/channel/enroll").count, 2)
    }

    func testSwitchOnEnroll4xxLeavesNoRetryTimer() async {
        for code in [400, 404, 409] {
            let r = rig()
            r.enrollStatus = code
            let c = r.make()
            await c.setEnabled(true)?.value
            XCTAssertEqual(r.requests("/channel/enroll").count, 1, "\(code)")
            XCTAssertTrue(r.timers.isEmpty, "\(code): no retry timer")
            XCTAssertFalse(c.running, "\(code)")
            XCTAssertFalse(c.enrolled, "\(code)")
            XCTAssertEqual(c.statusLine, ChannelClient.refusedLine(code))
            XCTAssertTrue(r.requests("/channel/pull").isEmpty)
        }
    }

    func testEnroll429And408And5xxRetryOnceWithTheBackoff() async {
        for code in [429, 408, 503] {
            // Switch off (launch enroll).
            let r = rig()
            r.enrollQueue = [code, 200]
            let c = r.make()
            await c.launch()?.value
            XCTAssertEqual(r.live.count, 1, "\(code): one retry timer")
            XCTAssertEqual(r.live.last?.delay, c.backoff(ChannelClient.idleInterval, failures: 1))
            r.live.last?.fire()
            await until("\(code): retry") { r.requests("/channel/enroll").count == 2 }
            XCTAssertEqual(r.timers.count, 1, "\(code): retried once, then taken")
            // Switch on.
            let r2 = rig()
            r2.enrollQueue = [code, 200]
            let c2 = r2.make()
            await c2.setEnabled(true)?.value
            XCTAssertTrue(c2.running, "\(code)")
            XCTAssertFalse(c2.enrolled, "\(code)")
            XCTAssertEqual(r2.live.count, 1, "\(code): one retry timer")
            r2.live.last?.fire()
            await until("\(code): enrolled on retry") { c2.enrolled }
            XCTAssertEqual(r2.requests("/channel/enroll").count, 2)
        }
        XCTAssertTrue(ChannelClient.enrollRetries(nil), "a network error retries")
        XCTAssertFalse(ChannelClient.enrollRetries(418))
        XCTAssertFalse(ChannelClient.enrollRetries(201))
        XCTAssertTrue(ChannelClient.enrollRetries(500))
    }

    // MARK: - f2: enroll's down_seq rebases a cursor the relay is behind

    func testEnrollDownSeqBelowTheCursorResetsItBeforeTheNextPull() async {
        let r = rig()
        let a = await started(r)
        r.pages = [[r.env(seq: 40)]]
        await a.pullOnce()
        XCTAssertEqual(a.state.cursor, 40)
        a.stop()
        // The device was deleted on the relay: its seq restarted, enroll answers down_seq 0.
        r.enrollDownSeq = 0
        let b = r.make()
        await b.setEnabled(true)?.value
        XCTAssertEqual(b.state.cursor, 0)
        XCTAssertTrue(b.state.seen.isEmpty, "the old sequence's ids go")
        XCTAssertEqual(b.loadState(email: r.email).cursor, 0, "written before the next pull")
        XCTAssertTrue(r.requests("/channel/pull").count == 1, "only a's pull so far")
        r.pages = [[r.env(seq: 1), r.env(seq: 2, id: "m_40", clientID: "c-40")]]
        await b.pullOnce()
        XCTAssertEqual(r.requests("/channel/pull").last.map { r.json($0)["after"] as? Int }, 0)
        XCTAssertEqual(r.sink.got.map(\.id), ["m_40", "m_1", "m_40"], "seq 1 and a reused id of the old sequence are delivered")
        XCTAssertEqual(b.state.cursor, 2)
    }

    func testSwitchOffLaunchEnrollRebasesTheSavedCursor() async {
        let r = rig()
        XCTAssertTrue(ChannelClient.seal(ChannelState(email: r.email, cursor: 40, seen: ["m_40", "c-40"]),
                                         to: r.dir.appending(path: "state.json")))
        r.enrollDownSeq = 3
        let c = r.make()
        await c.launch()?.value
        let saved = c.loadState(email: r.email)
        XCTAssertEqual(saved.cursor, 3)
        XCTAssertTrue(saved.seen.isEmpty)
        XCTAssertTrue(r.requests("/channel/pull").isEmpty, "switch off: still no pull")
    }

    func testRebaseOnlyMovesACursorAboveDownSeq() {
        var s = ChannelState(email: "e", cursor: 40, seen: ["x"])
        XCTAssertFalse(ChannelClient.rebase(&s, downSeq: nil))
        XCTAssertFalse(ChannelClient.rebase(&s, downSeq: 40))
        XCTAssertFalse(ChannelClient.rebase(&s, downSeq: 55), "a relay ahead: the pull's clamp handles it")
        XCTAssertEqual(s.cursor, 40)
        XCTAssertEqual(s.seen, ["x"])
        XCTAssertTrue(ChannelClient.rebase(&s, downSeq: 39))
        XCTAssertEqual(s.cursor, 39)
        XCTAssertTrue(s.seen.isEmpty)
    }

    func testDownSeqIsReadOnlyAsAWholeNumberZeroOrAbove() {
        func d(_ s: String) -> Int? { ChannelClient.downSeq(Data(s.utf8)) }
        XCTAssertEqual(d(#"{"ok":true,"enabled":true,"down_seq":5}"#), 5)
        XCTAssertEqual(d(#"{"down_seq":0}"#), 0)
        XCTAssertTrue(d(#"{"down_seq":-1}"#) == nil)
        XCTAssertTrue(d(#"{"down_seq":1.5}"#) == nil)
        XCTAssertTrue(d(#"{"down_seq":"5"}"#) == nil)
        XCTAssertTrue(d(#"{"down_seq":true}"#) == nil)
        XCTAssertTrue(d(#"{"down_seq":1e300}"#) == nil)
        XCTAssertTrue(d(#"{"down_seq":9007199254740992}"#) == nil, "2^53 and above: not a seq the relay makes")
        XCTAssertEqual(d(#"{"down_seq":9007199254740991}"#), 9_007_199_254_740_991)
        XCTAssertTrue(d(#"{}"#) == nil)
        XCTAssertTrue(d("not json") == nil)
    }

    // MARK: - n1, n2

    func testSettingsSectionIsShownWithDelivery() {
        XCTAssertTrue(ChannelClient.settingsVisible, "shown since P3b (#2779) delivers messages")
    }

    func testUnverifiedEnvelopeNeverEntersTheSeenRing() async {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 1, id: "m_x", clientID: "c-x", badSig: true)],
                   [r.env(seq: 2, id: "m_y", clientID: "c-y", mac: String(repeating: "b", count: 64))],
                   [r.env(seq: 3, id: "m_x", clientID: "c-x"), r.env(seq: 4, id: "m_y", clientID: "c-y")]]
        await c.pullOnce()
        await c.pullOnce()
        XCTAssertTrue(c.state.seen.isEmpty, "a bad relay_sig or another mac_id burns no id")
        await c.pullOnce()
        XCTAssertEqual(r.sink.got.map(\.id), ["m_x", "m_y"], "the genuine ones with the same ids are delivered")
        await until("two unverified receipts") { r.posts().count == 2 }
        XCTAssertEqual(r.posts().map { $0.body["detail"] as? String }, ["relay_sig", "mac_id"])
    }

    func testAnsweredUnverifiedIdsAreBounded() async {
        let r = rig()
        let c = await started(r)
        r.hold = ["/channel/post"]  // the receipts wait in the outbox; one post held, resumed below
        r.pages = [(1...600).map { r.env(seq: $0, id: "a_\($0)", badSig: true) },
                   (601...1200).map { r.env(seq: $0, id: "b_\($0)", badSig: true) }]
        await c.pullOnce()
        XCTAssertEqual(c.answeredUnverified.count, 600)
        await c.pullOnce()
        XCTAssertLessThanOrEqual(c.answeredUnverified.count, ChannelClient.ringSize)
        XCTAssertTrue(c.answeredUnverified.contains("b_1200"), "the newest are kept")
        XCTAssertTrue(c.state.seen.isEmpty)
        await until("post held") { r.held.count == 1 }
        r.hold = []
        r.resumeHeld(nil)
        c.stop()
    }

    // MARK: - Lifecycle: dropped owner

    func testDeinitMidPullLeavesNoTimer() async {
        let r = rig()
        var c: ChannelClient? = await started(r)
        weak var gone = c
        r.hold = ["/channel/pull"]
        let first = r.live.last
        XCTAssertNotNil(first)
        first?.fire()  // the scheduled pull starts
        await until("pull in flight") { r.held.count == 1 }
        c = nil
        r.resumeHeld((200, Rig.page([])))
        await until("client freed") { gone == nil }
        XCTAssertTrue(r.live.isEmpty, "every timer was cancelled by deinit")
        r.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(r.requests("/channel/pull").count, 1, "no observer outlives the client")
    }

    func testInFlightAtLaunchComesBackAsProsperRestartedNeverRehanded() async {
        let r = rig()
        let a = await started(r)
        r.pages = [[r.env(seq: 1)]]
        await a.pullOnce()
        XCTAssertEqual(r.sink.got.count, 1)
        XCTAssertEqual(a.state.inFlight, ["m_1"], "recorded before the hand-off")
        a.stop()  // Prosper quits mid-delivery
        let handed = r.sink.got.count
        let b = r.make()
        await b.setEnabled(true)?.value
        XCTAssertTrue(b.state.inFlight.isEmpty)
        await until("restart receipt") { r.posts().count == 1 }
        XCTAssertEqual(r.posts().first?.body["reason"] as? String, "prosper_restarted")
        XCTAssertEqual(r.posts().first?.body["for"] as? String, "m_1")
        r.pages = [[r.env(seq: 1)]]
        await b.pullOnce()
        XCTAssertEqual(r.sink.got.count, handed, "never handed again")
        XCTAssertEqual(r.requests("/channel/pull").last.map { r.json($0)["after"] as? Int }, 1, "the cursor survived")
    }

    // MARK: - Cadence (design 14)

    func testCadenceIsThreeHundredSecondsIdleAndFiveForTwoMinutesAfterTraffic() async {
        let r = rig()
        let c = await started(r)
        XCTAssertEqual(r.live.last?.delay, 0, "the first pull goes at once")
        await c.pullOnce()
        XCTAssertEqual(r.live.last?.delay, 300, "idle: 5 minutes")
        r.pages = [[r.env(seq: 1)]]
        await c.pullOnce()
        XCTAssertEqual(r.live.last?.delay, 5, "after traffic: 5 s")
        r.clock += 119
        await c.pullOnce()
        XCTAssertEqual(r.live.last?.delay, 5, "still within 2 minutes")
        r.clock += 2
        await c.pullOnce()
        XCTAssertEqual(r.live.last?.delay, 300, "the fast window ends after 2 minutes")
        // Up traffic opens the window too.
        c.post("reply", body: ["text": "pong"])
        await until("posted") { r.posts().count == 1 }
        await until("fast pull") { r.live.last?.delay == 5 }
        XCTAssertTrue(r.timers.allSatisfy { $0.delay == 0 || $0.delay >= ChannelClient.busyInterval }, "no loop faster than 5 s")
        XCTAssertEqual(ChannelClient.idleInterval, 300)
        XCTAssertEqual(ChannelClient.busyInterval, 5)
        XCTAssertEqual(ChannelClient.busyWindow, 120)
    }

    func testWakeAndANewPathPullAtOnce() async {
        let r = rig()
        let c = await started(r)
        await c.pullOnce()
        XCTAssertEqual(r.live.last?.delay, 300)
        r.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        await until("wake pull scheduled") { r.live.last?.delay == 0 }
        XCTAssertEqual(r.live.count, 1, "the idle timer was replaced")
        await c.pullOnce()
        r.pathFire?()
        XCTAssertEqual(r.live.last?.delay, 0)
        XCTAssertEqual(r.live.count, 1)
    }

    // MARK: - Enrolment and the state file

    func testEnrollPostsTheMacIDTheWakeIDAndTheBearer() async {
        let r = rig()
        _ = await started(r)
        let e = r.requests("/channel/enroll").first
        XCTAssertEqual(e?.bearer, "mac-bearer")
        XCTAssertEqual(e.map { r.json($0)["mac_id"] as? String }, r.macID)
        XCTAssertEqual(e.map { r.json($0)["enabled"] as? Bool }, true)
        XCTAssertEqual(e.map { r.json($0)["wake_id"] as? String }, "0123456789abcdef-api")

    }

    func testSwitchDefaultsOffAndNothingRunsSignedOut() async {
        let r = rig()
        let c = r.make()
        XCTAssertFalse(c.enabled)
        XCTAssertNil(c.start())
        r.creds = nil
        XCTAssertNil(c.setEnabled(true), "signed out: no enrolment")
        XCTAssertTrue(r.requests.isEmpty)
    }

    /// #3610: a page, a message's body and the kept state nest 64 levels at most; deeper is as broken.
    func testAPageABodyAndTheStateNestSixtyFourLevelsAndNoMore() async throws {
        for nest in [JSONDepthReadersTests.lists, JSONDepthReadersTests.maps] {
            for (n, read) in [(64, true), (65, false)] {
                let r = rig()
                let c = await started(r)
                let body = r.env(seq: 1, json: #"{"origin_ts":\#(Int(r.clock)),"text":"hi","other":\#(nest(n - 1))}"#)
                let verdict = c.verify(body, email: r.email, seen: [], cursor: 0)
                if case .accept(let m) = verdict { XCTAssertEqual(m.text, "hi"); XCTAssertTrue(read, "\(n)") } else {
                    XCTAssertEqual(verdict, .unverified("body"))
                    XCTAssertFalse(read, "\(n)")
                }
                XCTAssertTrue(ChannelClient.sealData(try deeper(JSONEncoder().encode(ChannelState(email: r.email, cursor: 7)), nest(n - 1)), to: c.stateURL))
                XCTAssertEqual(c.loadState(email: r.email).cursor, read ? 7 : 0, "\(n)")
                let page = try deeper(Rig.page([r.env(seq: 1)]), nest(n - 1))
                c.transport = { $0.path == "/channel/pull" ? (200, page) : (201, Data("{}".utf8)) }
                await c.pullOnce()
                XCTAssertEqual(r.sink.got.map(\.seq), read ? [1] : [], "\(n)")
            }
        }
    }

    /// `object` with one more member, `value`.
    private func deeper(_ object: Data, _ value: String) throws -> Data {
        let text = String(decoding: object, as: UTF8.self)
        XCTAssertEqual(text.first, "{")
        return Data((#"{"other":"# + value + "," + text.dropFirst()).utf8)
    }

    func testStateFileIsSealedAndPrivate() async throws {
        let r = rig()
        let c = await started(r)
        r.pages = [[r.env(seq: 7, id: "m_plainmarker")]]
        await c.pullOnce()
        let attrs = try FileManager.default.attributesOfItem(atPath: c.stateURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let raw = try Data(contentsOf: c.stateURL)
        XCTAssertNil(raw.range(of: Data("m_plainmarker".utf8)), "sealed, not plain JSON")
        XCTAssertEqual(c.loadState(email: r.email).cursor, 7)
        XCTAssertEqual(c.loadState(email: "other@example.com"), ChannelState(email: "other@example.com"),
                       "another account never reuses this cursor")
        XCTAssertEqual(c.stateURL.deletingLastPathComponent(), r.dir)
        XCTAssertTrue(ChannelClient.defaultDir.path.hasPrefix(FileManager.default.temporaryDirectory.path), "never the real home under XCTest")
    }

    func testWakeIDFromTheMetaURL() {
        XCTAssertEqual(ChannelClient.wakeID(fromMeta: "https://example.com/wake/0123456789abcdef-api/meta"), "0123456789abcdef-api")
        XCTAssertNil(ChannelClient.wakeID(fromMeta: nil))
        XCTAssertNil(ChannelClient.wakeID(fromMeta: "https://example.com/wake/x"))
        XCTAssertNil(ChannelClient.wakeID(fromMeta: "https://example.com/other/x/meta"))
    }

    func testDefaultSessionIsTrimmedAndClearedWhenEmpty() {
        let c = ChannelClient(dir: tempDir(), defaults: scratchDefaults("channel"), center: NotificationCenter())
        c.defaultSession = "  api  "
        XCTAssertEqual(c.defaultSession, "api")
        c.defaultSession = " "
        XCTAssertNil(c.defaults.object(forKey: ChannelClient.defaultSessionKey))
    }

    func testLiveTransportIsNotLiveUnderXCTest() async {
        let a = await ChannelClient.liveTransport(ChannelRequest(path: "/channel/pull", bearer: "x", body: Data()))
        XCTAssertTrue(a == nil)
    }
}
