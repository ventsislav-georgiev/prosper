import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #523: Live status on iPhone. A fake clock, fake timers and a fake transport:
/// no network, no real sleep notification, no real credentials.
@MainActor
final class LiveStatusPublisherTests: XCTestCase {

    /// Drives one publisher: `clock` is wall time, `advance` fires due timers in order.
    @MainActor private final class Rig {
        struct Post { let json: String; let bearer: String; let waited: Bool }
        let p = LiveStatusPublisher()
        let center = NotificationCenter()
        /// QA #600 INFO-4: Sparkle's center, apart from the workspace one, so a publisher listening on the wrong one fails.
        let appCenter = NotificationCenter()
        var clock: TimeInterval = 1_800_000_000
        var timers: [(due: TimeInterval, id: Int, fire: @MainActor () -> Void)] = []
        var cancelled: Set<Int> = []
        var nextID = 0
        var posts: [Post] = []
        var reply: Int? = 204
        /// Holding: posts stay in flight until the test answers them through `pending`.
        var hold = false
        var pending: [@MainActor (Int?, Data?) -> Void] = []
        /// #1074: a fake Worker's stored seq. When set it answers instead of `reply`: a seq at
        /// or below it gets 409 stale_seq with it (while `staleAnswers` lasts, then 204),
        /// anything above is stored and gets 204.
        var workerSeq: Int64?
        var staleAnswers = Int.max
        /// Added to the stored seq after each stale answer: a Worker that keeps moving ahead.
        var staleDrift: Int64 = 0
        /// The persisted seq (Preferences.liveStatusSeq stand-in); a new Rig given the
        /// old one's value is a relaunch.
        var savedSeq: Int64 = 0
        var bearer: String? = "tok"
        var bearerReads = 0
        var activated = true
        var enabled = true

        init() {
            p.now = { [unowned self] in Date(timeIntervalSince1970: self.clock) }
            p.after = { [unowned self] delay, fire in
                let id = self.nextID
                self.nextID += 1
                self.timers.append((self.clock + delay, id, fire))
                return { [unowned self] in self.cancelled.insert(id) }
            }
            p.post = { [unowned self] body, bearer, done in
                self.posts.append(Post(json: String(decoding: body, as: UTF8.self), bearer: bearer, waited: false))
                if self.hold { self.pending.append(done); return }
                guard let stored = self.workerSeq else { done(self.reply, nil); return }
                let seq = Self.parse(String(decoding: body, as: UTF8.self))["seq"] as? Int64 ?? 0
                if seq > stored || self.staleAnswers <= 0 { self.workerSeq = max(seq, stored); done(204, nil); return }
                self.staleAnswers -= 1
                self.workerSeq = stored + self.staleDrift   // another poster moves it on after answering
                done(409, Data(#"{"error":"stale_seq","seq":\#(stored)}"#.utf8))
            }
            p.postAndWait = { [unowned self] body, bearer in
                self.posts.append(Post(json: String(decoding: body, as: UTF8.self), bearer: bearer, waited: true))
            }
            p.bearer = { [unowned self] in self.bearerReads += 1; return self.bearer }
            p.isActivated = { [unowned self] in self.activated }
            p.enabled = { [unowned self] in self.enabled }
            p.macID = { "mac1" }
            p.loadSeq = { [unowned self] in self.savedSeq }
            p.saveSeq = { [unowned self] in self.savedSeq = $0 }
            p.center = center
            p.appCenter = appCenter
            p.start()
        }

        func advance(_ dt: TimeInterval) {
            let end = clock + dt
            while let next = timers.filter({ !cancelled.contains($0.id) && $0.due <= end })
                .min(by: { $0.due < $1.due || ($0.due == $1.due && $0.id < $1.id) }) {
                clock = next.due
                cancelled.insert(next.id)
                next.fire()
            }
            clock = end
        }

        var last: [String: Any] { Self.parse(posts.last!.json) }
        static func parse(_ json: String) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        }
        var names: [String] { (last["sessions"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String } }
        var isOffline: Bool { last["offline"] as? Bool == true }
        var seq: Int64? { last["seq"] as? Int64 }
    }

    private func s(_ name: String, _ state: AgentState = .idle, alias: String = "", agents: Int = 0) -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: "/d", name: name), alias: alias, activity: 0, state: state, agents: agents)
    }

    private let ms: Int64 = 1_800_000_000_000

    // MARK: - Body

    func testFirstListPostsAtOnceAsExactJSON() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .working, alias: "Fix it", agents: 2), s("b")])
        XCTAssertEqual(r.posts.count, 1)
        XCTAssertEqual(r.posts[0].json,
            #"{"mac_id":"mac1","seq":\#(ms),"sessions":[{"agents":2,"alias":"Fix it","name":"a","state":"working"},{"name":"b","state":"idle"}]}"#)
        XCTAssertEqual(r.posts[0].bearer, "tok")
        XCTAssertFalse(r.posts[0].waited)
    }

    func testOfflineBodyIsExactJSON() {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        r.clock += 5
        r.enabled = false
        r.p.refresh()
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertEqual(r.posts[1].json, #"{"mac_id":"mac1","offline":true,"seq":\#(ms + 5000)}"#)
    }

    func testEmptyListIsSentAsAnEmptyArray() {
        let r = Rig()
        r.p.sessionsChanged([])
        XCTAssertEqual(r.posts.map(\.json), [#"{"mac_id":"mac1","seq":\#(ms),"sessions":[]}"#])
    }

    // MARK: - Debounce and heartbeat

    /// #766 J6b: a blocked edge goes out in 2 s and takes any calm change pending with it.
    func testABlockedEdgePostsInTwoSecondsAndCarriesThePendingChange() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .working), s("c", .working)])
        XCTAssertEqual(r.posts.count, 1)
        r.p.sessionsChanged([s("a", .working), s("c", .idle)])   // calm: 25 s
        r.advance(1)
        r.p.sessionsChanged([s("a", .blocked), s("c", .idle)])
        r.advance(1.9)
        XCTAssertEqual(r.posts.count, 1, "nothing inside the 2 s window")
        r.advance(0.1)
        XCTAssertEqual(r.posts.count, 2, "one post for both changes, 2 s after the edge")
        let states = (r.last["sessions"] as? [[String: Any]])?.compactMap { $0["state"] as? String }
        XCTAssertEqual(states, ["blocked", "idle"])
        r.advance(30)
        XCTAssertEqual(r.posts.count, 2, "the calm timer went with it")
        // Leaving blocked (answered on the Mac) is an edge too: the card stops saying "needs you".
        r.p.sessionsChanged([s("a", .working), s("c", .idle)])
        r.advance(2)
        XCTAssertEqual(r.posts.count, 3)
        // A new session that appears blocked is an edge.
        r.p.sessionsChanged([s("a", .working), s("b", .blocked), s("c", .idle)])
        r.advance(2)
        XCTAssertEqual(r.posts.count, 4)
    }

    /// #766 J6b: working <-> idle, done, alias, agents and sessions coming or going
    /// coalesce over 25 s: one post, so the phone wakes once for the burst.
    func testCalmChangesCoalesceOverTwentyFiveSeconds() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .working)])
        XCTAssertEqual(r.posts.count, 1)
        r.p.sessionsChanged([s("a", .idle)])
        r.advance(10)
        r.p.sessionsChanged([s("a", .working, agents: 2)])
        r.advance(5)
        r.p.sessionsChanged([s("a", .done, alias: "x"), s("b", .working)])
        r.advance(9.9)
        XCTAssertEqual(r.posts.count, 1, "nothing inside the 25 s window")
        r.advance(0.1)
        XCTAssertEqual(r.posts.count, 2, "one post for the burst, 25 s after its first change")
        XCTAssertEqual(r.names, ["a", "b"])
        XCTAssertEqual((r.last["sessions"] as? [[String: Any]])?.first?["state"] as? String, "done")
        r.advance(24)
        XCTAssertEqual(r.posts.count, 2)
    }

    func testAnActivityOnlyTickPostsNothing() {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        var moved = s("a")
        moved.activity = 99
        r.p.sessionsChanged([moved])
        r.advance(5)
        XCTAssertEqual(r.posts.count, 1)
    }

    func testHeartbeatSendsTheFullListSixtySecondsAfterTheLastPost() {
        let r = Rig()
        r.p.sessionsChanged([s("a"), s("b")])
        r.advance(59)
        XCTAssertEqual(r.posts.count, 1)
        r.advance(1)
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertEqual(r.names, ["a", "b"], "a heartbeat is the full list, never a bare one")
        r.advance(30)
        r.p.sessionsChanged([s("a", .working), s("b")])
        r.advance(2)
        XCTAssertEqual(r.posts.count, 3, "the change at 90 s (a card start) posts at 92 s")
        r.advance(59)
        XCTAssertEqual(r.posts.count, 3, "the heartbeat restarted at the change post")
        r.advance(1)
        XCTAssertEqual(r.posts.count, 4)
        r.advance(60)
        XCTAssertEqual(r.posts.count, 5)
    }

    /// #766 J6b (review round 2): nothing active -> something working or blocked is the
    /// card start, once per activity period: 2 s. Active -> nothing active stays calm.
    func testTheCardStartIsUrgentAndGoingIdleIsCalm() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .idle), s("b", .done)])
        r.p.sessionsChanged([s("a", .working), s("b", .done)])
        r.advance(2)
        XCTAssertEqual(r.posts.count, 2, "the card start goes out in 2 s")
        r.p.sessionsChanged([s("a", .idle), s("b", .done)])
        r.advance(24.9)
        XCTAssertEqual(r.posts.count, 2, "going idle waits")
        r.advance(0.1)
        XCTAssertEqual(r.posts.count, 3)
        r.p.sessionsChanged([s("a", .idle), s("b", .working)])
        r.advance(2)
        XCTAssertEqual(r.posts.count, 4, "the next activity period starts the card in 2 s again")
        r.p.sessionsChanged([s("a", .working), s("b", .working)])
        r.advance(24.9)
        XCTAssertEqual(r.posts.count, 4, "more work while active is calm")
        let e = Rig()
        e.p.sessionsChanged([])
        e.p.sessionsChanged([s("x", .working)])
        e.advance(2)
        XCTAssertEqual(e.posts.count, 2, "from an empty list too")
    }

    /// #766 J5: while something works or is blocked the heartbeat runs on; once nothing
    /// has for idleTail (12 min) it stops, after the Worker ended the idle card (600 s).
    func testHeartbeatStopsTwelveMinutesAfterNothingIsActive() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .working)])
        r.advance(7200)
        XCTAssertEqual(r.posts.count, 121, "2 h working: a heartbeat a minute")
        r.p.sessionsChanged([s("a", .idle)])
        r.advance(25)
        XCTAssertEqual(r.posts.count, 122)
        r.advance(720)
        XCTAssertEqual(r.posts.count, 134, "heartbeats for 12 min after going idle")
        r.advance(3600)
        XCTAssertEqual(r.posts.count, 134, "then none")
        r.p.sessionsChanged([s("a", .idle), s("b")])
        r.advance(25)
        XCTAssertEqual(r.posts.count, 135, "an idle change still posts")
        r.advance(3600)
        XCTAssertEqual(r.posts.count, 135, "and re-arms nothing")
        r.p.sessionsChanged([s("a", .blocked), s("b")])
        r.advance(2)
        XCTAssertEqual(r.posts.count, 136)
        r.advance(60)
        XCTAssertEqual(r.posts.count, 137, "active again: the heartbeat is back")
    }

    /// QA #600 INFO-5: the tail outlasts the Worker's idle end, IDLE_END_S (600 s) in
    /// server/src/pushLogic.mjs, plus one cron minute, so the idle card is ended (online)
    /// before the heartbeats stop and the Mac lapses into "Mac offline".
    func testIdleTailOutlastsTheWorkersIdleEndPlusACronMinute() {
        XCTAssertEqual(LiveStatusPublisher.idleTail, 720)
        XCTAssertGreaterThan(LiveStatusPublisher.idleTail, 600 + 60, "pushLogic.mjs IDLE_END_S + the cron minute")
    }

    /// QA #600 INFO-5 (goQuiet mutant): going quiet resets the idle clock, so the list a
    /// wake posts gets its own 12 min of heartbeats, not the remainder of the old one.
    func testGoingQuietRestartsTheIdleTail() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .idle)])
        r.advance(1000)
        XCTAssertEqual(r.posts.count, 13, "the first post and 12 heartbeats, then none")
        r.center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(r.isOffline)
        r.advance(60)
        r.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(r.posts.count, 15, "the wake posts the list")
        r.advance(3600)
        XCTAssertEqual(r.posts.count, 27, "and 12 heartbeats from the wake, not none")
    }

    func testAnEmptyListHeartbeatsOnlyForTheIdleTail() {
        let r = Rig()
        r.p.sessionsChanged([])
        r.advance(3600)
        XCTAssertEqual(r.posts.count, 13, "the first post and 12 heartbeats")
    }

    /// #766 J5: the session token is read once, not per post (SupporterStore.load is a
    /// file and a keychain read); sign-out, activation and a 401 drop it.
    func testTheBearerIsReadOncePerSignIn() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .working)])
        r.advance(3600)
        r.p.sessionsChanged([s("a", .blocked)])
        r.advance(2)
        XCTAssertEqual(r.posts.count, 62)
        XCTAssertEqual(r.bearerReads, 1)
        XCTAssertNotNil(r.p.signOut())
        r.bearer = "tok2"
        r.p.deviceActivated()
        XCTAssertEqual(r.posts.last?.bearer, "tok2", "a new sign-in is read again")
        let reads = r.bearerReads
        r.reply = 401
        r.advance(60)
        XCTAssertTrue(r.p.halted)
        r.bearer = "tok3"
        r.reply = 204
        r.p.deviceActivated()
        XCTAssertEqual(r.posts.last?.bearer, "tok3")
        XCTAssertEqual(r.bearerReads, reads + 1)
        // A re-activation (a new sign-in) re-reads the token, live or not.
        r.bearer = "tok4"
        r.p.deviceActivated()
        r.p.sessionsChanged([s("a", .idle)])
        r.advance(25)
        XCTAssertEqual(r.posts.last?.bearer, "tok4")
    }

    // MARK: - Offline events

    func testSleepPostsOfflineWaitedOnAndWakeSendsTheListAtOnce() {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        r.center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertTrue(r.isOffline)
        XCTAssertTrue(r.posts[1].waited, "sleep waits for the post")
        r.p.sessionsChanged([s("a"), s("b")])
        r.advance(300)
        XCTAssertEqual(r.posts.count, 2, "no change post and no heartbeat while asleep")
        r.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(r.posts.count, 3, "wake posts at once")
        XCTAssertEqual(r.names, ["a", "b"])
        r.advance(60)
        XCTAssertEqual(r.posts.count, 4, "and the heartbeat is back")
    }

    func testQuitPostsOfflineWaitedOnAndThenNothing() {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        r.p.quit()   // applicationWillTerminate
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertTrue(r.isOffline)
        XCTAssertTrue(r.posts[1].waited)
        r.p.sessionsChanged([s("b")])
        r.advance(300)
        XCTAssertEqual(r.posts.count, 2)
    }

    /// #766 J7: Sparkle relaunching into an update posts no offline (the new process
    /// posts the list within seconds, so the phone's card just stays); a sleep still does.
    func testAnUpdateRelaunchQuitPostsNoOfflineButASleepStillDoes() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .working)])
        r.appCenter.post(name: LiveStatusPublisher.updateWillRelaunch, object: nil)
        XCTAssertTrue(r.p.updateRelaunch)
        r.center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertTrue(r.isOffline, "a sleep is still an honest offline")
        r.center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertEqual(r.posts.count, 3)
        r.p.quit()
        XCTAssertEqual(r.posts.count, 3, "no offline for the relaunch")
        r.p.sessionsChanged([s("b", .blocked)])
        r.advance(300)
        XCTAssertEqual(r.posts.count, 3, "and nothing after it")
        XCTAssertFalse(r.p.isLive)
    }

    func testSignOutHandsBackTheOfflineBodyAndGoesQuiet() throws {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        r.clock += 1
        let body = try XCTUnwrap(r.p.signOut())
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"mac_id":"mac1","offline":true,"seq":\#(ms + 1000)}"#)
        XCTAssertEqual(r.posts.count, 1, "SupporterClient sends it, ahead of the revoke")
        r.bearer = nil
        r.activated = false
        r.p.sessionsChanged([s("b")])
        r.p.refresh()
        r.advance(300)
        XCTAssertEqual(r.posts.count, 1)
        XCTAssertNil(r.p.signOut(), "nothing live, nothing to send")
    }

    /// QA #600 INFO-5 (sign-out cache mutant): the signed-out session's token is not
    /// reused: a gate re-check after sign-out reads the store again, before any activation.
    func testSignOutDropsTheCachedBearer() {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        XCTAssertNotNil(r.p.signOut())
        r.bearer = nil   // the credentials go; the activation flag is not touched
        r.p.refresh()
        r.advance(300)
        XCTAssertEqual(r.posts.count, 1, "no post under the revoked token")
        r.bearer = "tok2"
        r.p.refresh()
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertEqual(r.posts.last?.bearer, "tok2")
    }

    /// QA #600 INFO-1: Sparkle said it would relaunch but the install aborted: a quit past
    /// relaunchWindow is an ordinary quit and posts offline; inside it, none.
    func testAnAbortedUpdateRelaunchIsForgottenAfterTheWindow() {
        for (wait, offline) in [(59.0, false), (60.0, true), (3600.0, true)] {
            let r = Rig()
            r.p.sessionsChanged([s("a", .working)])
            r.appCenter.post(name: LiveStatusPublisher.updateWillRelaunch, object: nil)
            r.advance(wait)
            XCTAssertEqual(r.p.updateRelaunch, !offline, "\(wait) s")
            let before = r.posts.count
            r.p.quit()
            XCTAssertEqual(r.posts.count, before + (offline ? 1 : 0), "\(wait) s")
            if offline { XCTAssertTrue(r.isOffline && r.posts.last!.waited, "\(wait) s") }
        }
        let back = Rig()
        back.p.sessionsChanged([s("a", .working)])
        back.appCenter.post(name: LiveStatusPublisher.updateWillRelaunch, object: nil)
        back.clock -= 3600   // the wall clock set back
        XCTAssertFalse(back.p.updateRelaunch, "a clock set back reads as outside the window")
    }

    func testToggleOffPostsOfflineAndStopsThenOnPostsTheList() {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        r.enabled = false
        r.p.refresh()
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertTrue(r.isOffline)
        XCTAssertFalse(r.posts[1].waited)
        r.p.sessionsChanged([s("b")])
        r.advance(300)
        XCTAssertEqual(r.posts.count, 2)
        r.enabled = true
        r.p.refresh()
        XCTAssertEqual(r.posts.count, 3)
        XCTAssertEqual(r.names, ["b"])
    }

    func testIslandStoppingPostsOffline() {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        r.p.sessionsChanged(nil)
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertTrue(r.isOffline)
        r.advance(300)
        XCTAssertEqual(r.posts.count, 2)
    }

    // MARK: - Gates

    func testNothingPostsWhileSignedOutNotActivatedOrToggledOff() {
        for gate in ["signed out", "not activated", "toggled off"] {
            let r = Rig()
            switch gate {
            case "signed out": r.bearer = nil
            case "not activated": r.activated = false
            default: r.enabled = false
            }
            r.p.sessionsChanged([s("a")])
            r.p.sessionsChanged([s("b")])
            r.advance(300)
            r.p.pause()
            r.p.didWake()
            _ = r.p.signOut()
            r.p.refresh()
            XCTAssertEqual(r.posts.count, 0, gate)
            r.bearer = "tok"; r.activated = true; r.enabled = true
            r.p.refresh()
            XCTAssertEqual(r.posts.count, 1, "\(gate): the gate opening posts the list")
            XCTAssertEqual(r.names, ["b"], gate)
        }
    }

    func testNothingPostsBeforeTheIslandSpeaks() {
        let r = Rig()
        r.p.refresh()
        r.p.didWake()
        r.advance(300)
        XCTAssertEqual(r.posts.count, 0)
    }

    // MARK: - Caps, dedupe, stripping

    /// The 20 most urgent (the island's order), then sorted by name (#766 J6c).
    func testCapsAtTwentyKeepingTheMostUrgent() {
        let r = Rig()
        r.p.sessionsChanged((0..<25).map { s("s\($0)") })
        XCTAssertEqual(r.names, (0..<20).map { "s\($0)" }.sorted())
    }

    /// #766 J6c: the island sorts by activity, so two sessions printing in turn swap
    /// places; the same sessions in another order post nothing.
    func testAReorderPostsNothing() {
        let r = Rig()
        r.p.sessionsChanged([s("b", .working), s("a", .working)])
        XCTAssertEqual(r.names, ["a", "b"])
        r.p.sessionsChanged([s("a", .working), s("b", .working)])
        r.p.sessionsChanged([s("b", .working), s("a", .working)])
        r.advance(30)
        XCTAssertEqual(r.posts.count, 1)
    }

    func testNamesAndAliasesCutToSixtyFourScalars() {
        let long = String(repeating: "x", count: 70)
        let wire = LiveStatusPublisher.wire([s(long, alias: long)])
        XCTAssertEqual(wire.first?.name.unicodeScalars.count, 64)
        XCTAssertEqual(wire.first?.alias?.unicodeScalars.count, 64)
        // 👨‍👩‍👧 is 5 scalars in one Character: the cut counts scalars like the Worker does.
        let family = String(repeating: "👨‍👩‍👧", count: 20)
        let cut = LiveStatusPublisher.clean(family)
        XCTAssertEqual(cut.unicodeScalars.count, 64)
        XCTAssertEqual(Array(cut.unicodeScalars), Array(family.unicodeScalars.prefix(64)), "a scalar prefix, mid-grapheme allowed")
        XCTAssertEqual(LiveStatusPublisher.clean(String(repeating: "é", count: 64)).count, 64)
    }

    func testDedupesByNameAfterStrippingAndCutting() {
        let long = String(repeating: "n", count: 64)
        let wire = LiveStatusPublisher.wire([
            s("a", .blocked), s("a", .idle), s("a\u{7}", .working),
            s(long + "1"), s(long + "2"),
        ])
        XCTAssertEqual(wire.map(\.name), ["a", long])
        XCTAssertEqual(wire.first?.state, "blocked", "the first (most urgent) one wins")
    }

    func testStripsControlBidiSeparatorAndBOMCharacters() {
        let stripped: [UInt32] = [0x00, 0x09, 0x0A, 0x1B, 0x1F, 0x7F, 0x80, 0x85, 0x9F,
                                  0x200E, 0x200F, 0x202A, 0x202C, 0x202E, 0x2066, 0x2068, 0x2069,
                                  0x2028, 0x2029, 0xFEFF,
                                  // every Cf the Worker's CTRL_RE rejects, not only the bidi ones
                                  0xAD, 0x61C, 0x200B, 0x200C, 0x2060, 0x206A, 0xFFF9, 0xE0001]
        for v in stripped {
            let c = String(Character(Unicode.Scalar(v)!))
            XCTAssertEqual(LiveStatusPublisher.clean("a\(c)b"), "ab", String(v, radix: 16))
        }
        let kept: [UInt32] = [0x20, 0x7E, 0xA0, 0x200D, 0x2027, 0x202F, 0xFEFE]
        for v in kept {
            let c = String(Character(Unicode.Scalar(v)!))
            XCTAssertEqual(LiveStatusPublisher.clean("a\(c)b"), "a\(c)b", String(v, radix: 16))
        }
        // A subdivision flag (U+1F3F4, tag characters, U+E007F cancel tag) survives whole.
        let flag = String(String.UnicodeScalarView([0x1F3F4, 0xE0067, 0xE0062, 0xE0065, 0xE006E, 0xE0067, 0xE007F]
            .map { Unicode.Scalar($0)! }))
        XCTAssertEqual(Array(LiveStatusPublisher.clean("x" + flag).unicodeScalars), Array(("x" + flag).unicodeScalars))
        let r = Rig()
        r.p.sessionsChanged([s("evil\u{202E}txt.exe\u{2066}x", alias: "\u{2066}\u{202E}"), s("\u{1B}\u{7}")])
        XCTAssertEqual(r.posts.last?.json,
            #"{"mac_id":"mac1","seq":\#(ms),"sessions":[{"name":"eviltxt.exex","state":"idle"}]}"#,
            "a stripped-empty alias is omitted, a stripped-empty name dropped")
    }

    /// The Worker answers 413 over 32 KB: the worst case (20 sessions, 64 four-byte
    /// scalars or 64 escaped quotes per name and alias, 999 agents) stays well under.
    func testWorstCaseBodyStaysUnder32KB() {
        let r = Rig()
        r.p.sessionsChanged((0..<20).map { i in
            let wide = String(repeating: "\u{1F600}", count: 63) + "\(i % 10)"
            let quotes = String(repeating: "\"", count: 63) + "\(i % 10)"
            return s(i < 10 ? wide : quotes , .blocked, alias: i < 10 ? quotes : wide, agents: 999)
        })
        XCTAssertEqual(r.names.count, 20)
        let bytes = r.posts.last!.json.utf8.count
        XCTAssertLessThan(bytes, 32 * 1024)
        XCTAssertGreaterThan(bytes, 8_000, "the worst case really is wide (8.7 KB today)")
    }

    func testUnknownStateIsIdleAndAgentsAreBounded() {
        let wire = LiveStatusPublisher.wire([
            AgentSession(key: AgentSessionKey(dir: "/d", name: "a"), alias: "", activity: 0,
                         state: AgentState(dch: "thinking"), agents: 5000),
            s("b", .done, agents: 0),
        ])
        XCTAssertEqual(wire, [.init(name: "a", alias: nil, state: "idle", agents: 999),
                              .init(name: "b", alias: nil, state: "done", agents: nil)])
    }

    // MARK: - seq

    func testSeqIsStrictlyIncreasingAndTracksTheClock() {
        let r = Rig()
        r.p.sessionsChanged([s("a")])
        r.enabled = false; r.p.refresh()
        r.enabled = true; r.p.refresh()
        r.clock -= 3600   // the wall clock steps back
        r.enabled = false; r.p.refresh()
        let seqs = r.posts.map { Rig.parse($0.json)["seq"] as? Int64 }
        XCTAssertEqual(seqs, [ms, ms + 1, ms + 2, ms + 3])
        r.clock += 7200
        r.enabled = true; r.p.refresh()
        XCTAssertEqual(r.last["seq"] as? Int64, ms + 3_600_000, "back on the wall clock, never ahead of it")
    }

    /// QA #363 L-2: a clock under 1 h fast is accepted, so the Worker stores its seq;
    /// fixed, then relaunched, the Mac must still post above it (the Worker drops a
    /// lower seq with a bare 204 and the phone's card lapses).
    func testAFastClockFixedWithinAnHourDoesNotRegressSeqAcrossARelaunch() {
        let fast = Rig()
        fast.clock += 1800
        fast.p.sessionsChanged([s("a")])
        XCTAssertEqual(fast.seq, ms + 1_800_000)
        XCTAssertEqual(fast.savedSeq, ms + 1_800_000, "persisted as it goes out")
        fast.clock -= 1800   // the clock is fixed (the fake timers keep their fast due times)
        fast.p.sessionsChanged([s("b")])
        fast.advance(25)
        XCTAssertEqual(fast.posts.count, 2)
        XCTAssertEqual(fast.seq, ms + 1_800_001, "same process: never below the last seq")
        let relaunched = Rig()
        relaunched.savedSeq = fast.savedSeq
        relaunched.clock = fast.clock
        relaunched.p.sessionsChanged([s("a")])
        XCTAssertEqual(relaunched.seq, ms + 1_800_002, "relaunched: above the persisted seq, not on the fixed clock")
    }

    func testAPersistedSeqIsHonouredByANewPublisher() {
        let r = Rig()
        r.savedSeq = ms + 5000
        r.p.sessionsChanged([s("a")])
        XCTAssertEqual(r.seq, ms + 5001)
        r.clock += 10
        r.enabled = false; r.p.refresh()
        XCTAssertEqual(r.seq, ms + 10_000, "back on the wall clock once it passes")
        XCTAssertEqual(r.savedSeq, ms + 10_000)
    }

    /// QA #363 L-2: a clock over 1 h fast gets 400 invalid_seq; once it is fixed, the
    /// next post must go out on wall time, not stay ahead (and rejected) for hours.
    func testA400ResetsSeqSoTheNextPostIsWallTime() {
        let r = Rig()
        r.clock += 7200
        r.reply = 400
        r.p.sessionsChanged([s("a")])
        XCTAssertEqual(r.seq, ms + 7_200_000)
        XCTAssertEqual(r.savedSeq, 0, "the reset is persisted too")
        r.clock -= 7200   // the clock is fixed (the fake timers keep their fast due times)
        r.reply = 204
        r.p.sessionsChanged([s("b")])
        r.advance(25)
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertEqual(r.seq, ms + 25000, "the next post goes out on wall time")
        XCTAssertEqual(r.savedSeq, ms + 25000)
    }

    func testA400BeforeARelaunchStillPostsOnWallTime() {
        let r = Rig()
        r.clock += 7200
        r.reply = 400
        r.p.sessionsChanged([s("a")])
        let relaunched = Rig()
        relaunched.savedSeq = r.savedSeq
        relaunched.p.sessionsChanged([s("a")])
        XCTAssertEqual(relaunched.seq, ms)
    }

    // MARK: - Stale seq (#1074)

    /// #1074: reinstalled after a fast clock, the Mac's seq restarts below the Worker's. The new
    /// Worker answers 409 stale_seq with its seq; the Mac jumps past it and posts the list again.
    func testAStaleSeqAnswerJumpsPastTheStoredSeqAndRepostsTheListOnce() {
        let r = Rig()
        r.workerSeq = ms + 1_800_000   // stored 30 min ahead, before the reinstall
        r.p.sessionsChanged([s("a", .working)])
        XCTAssertEqual(r.posts.count, 2, "the stale post and one repost")
        XCTAssertEqual(r.seq, ms + 1_800_001, "the repost is just past the stored seq")
        XCTAssertEqual(r.names, ["a"])
        XCTAssertEqual(r.workerSeq, ms + 1_800_001, "the Worker took it")
        XCTAssertEqual(r.savedSeq, ms + 1_800_001, "persisted, so a relaunch stays past it too")
        r.p.sessionsChanged([s("a", .working), s("b")])
        r.advance(25)
        XCTAssertEqual(r.posts.count, 3)
        XCTAssertEqual(r.seq, ms + 1_800_002, "the next change goes out above it, accepted")
        XCTAssertEqual(r.workerSeq, ms + 1_800_002)
    }

    /// No loop: a Worker that answers stale with an ever higher seq gets one repost, then only the
    /// heartbeat; a 2xx lets the next stale answer repost again.
    func testStaleAnswersRepostOnceUntilA2xx() {
        let r = Rig()
        r.workerSeq = ms + 1_000_000
        r.staleDrift = 1_000_000
        r.staleAnswers = 5   // bounded, so a looping build fails the count instead of hanging
        r.p.sessionsChanged([s("a", .working)])
        XCTAssertEqual(r.posts.count, 2, "one repost, though the repost was stale too")
        XCTAssertEqual(r.savedSeq, ms + 2_000_000, "each stale answer still moves the seq to it")
        r.advance(60)
        XCTAssertEqual(r.posts.count, 3, "the heartbeat, and no repost of its own")
        XCTAssertEqual(r.seq, ms + 2_000_001)
        XCTAssertEqual(r.savedSeq, ms + 3_000_000)
        r.staleAnswers = 0
        r.advance(60)
        XCTAssertEqual(r.posts.count, 4, "accepted (204)")
        r.staleAnswers = 1
        r.workerSeq = (r.seq ?? 0) + 50_000   // stale once more (another Mac build posted ahead)
        r.staleDrift = 0
        r.p.sessionsChanged([s("a", .working), s("b")])
        r.advance(25)
        XCTAssertEqual(r.posts.count, 6, "after a 2xx a stale answer reposts again")
        XCTAssertEqual(r.seq, r.workerSeq)
    }

    /// New Mac, old Worker: a stale seq gets a bare 204 (pushStore before #1074), so nothing jumps
    /// and nothing reposts, as before.
    func testAnOldWorkersBare204OnAStaleSeqChangesNothing() {
        let r = Rig()
        r.reply = 204
        r.p.sessionsChanged([s("a", .working)])
        r.advance(59)
        XCTAssertEqual(r.posts.count, 1)
        XCTAssertEqual(r.savedSeq, ms)
    }

    /// #3610: 64 levels are read; 65 are among the bodies of the next test.
    func testAStaleSeqAnswerOfSixtyFourLevelsIsRead() {
        let r = Rig()
        r.hold = true
        r.p.sessionsChanged([s("a", .working)])
        r.pending.first?(409, Data(#"{"error":"stale_seq","seq":\#(ms + 9000),"other":\#(JSONDepthReadersTests.maps(63))}"#.utf8))
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertEqual(r.seq, ms + 9001)
    }

    /// Only a well-formed stale_seq answer above our last seq moves the seq; any other 409 body is
    /// treated like a 5xx (no jump, no repost; the heartbeat retries).
    func testA409WithoutAUsableStaleSeqIsLikeA5xx() {
        let bodies: [String?] = [
            nil, "", "{}", "not json", #"{"error":"stale_seq"}"#, #"{"error":"other","seq":\#(ms + 9000)}"#,
            #"{"error":"stale_seq","seq":0}"#, #"{"error":"stale_seq","seq":-5}"#,
            #"{"error":"stale_seq","seq":9007199254740992}"#, #"{"error":"stale_seq","seq":\#(ms + 9000).5}"#,
            #"{"error":"stale_seq","seq":"\#(ms + 9000)"}"#, #"{"error":"stale_seq","seq":\#(ms)}"#,
            #"{"error":"stale_seq","seq":\#(ms + 9000),"other":\#(JSONDepthReadersTests.maps(64))}"#,   // #3610: too deep
            #"{"error":"stale_seq","seq":\#(ms - 1)}"#,
        ]
        for body in bodies {
            let r = Rig()
            r.hold = true
            r.p.sessionsChanged([s("a", .working)])
            XCTAssertEqual(r.pending.count, 1)
            r.pending.first?(409, body.map { Data($0.utf8) })
            XCTAssertEqual(r.posts.count, 1, "\(body ?? "nil"): no repost")
            XCTAssertEqual(r.savedSeq, ms, "\(body ?? "nil"): no jump")
            r.advance(60)
            XCTAssertEqual(r.posts.count, 2, "\(body ?? "nil"): the heartbeat retries")
            XCTAssertEqual(r.seq, ms + 60_000, "\(body ?? "nil"): on wall time")
        }
    }

    /// The largest seq the Worker can hold is a jump (its + 1 cannot overflow Int64).
    func testTheLargestWorkerSeqStillJumps() {
        let r = Rig()
        r.hold = true
        r.p.sessionsChanged([s("a", .working)])
        r.pending.first?(409, Data(#"{"error":"stale_seq","seq":9007199254740991}"#.utf8))
        XCTAssertEqual(r.seq, 9_007_199_254_740_992, "the repost is past it")
        XCTAssertEqual(r.posts.count, 2)
    }

    /// A reordered answer: our older post lands after our newer one, so the Worker's seq is our
    /// own last one. That is no jump and no repost.
    func testAStaleAnswerNamingOurOwnLastSeqIsNoJump() {
        let r = Rig()
        r.hold = true
        r.p.sessionsChanged([s("a", .working)])
        r.clock += 1
        r.p.sessionsChanged([s("a", .blocked)])
        r.advance(2)
        XCTAssertEqual(r.pending.count, 2)
        let newer = r.seq ?? 0
        r.pending.last?(204, nil)
        r.pending.first?(409, Data(#"{"error":"stale_seq","seq":\#(newer)}"#.utf8))
        XCTAssertEqual(r.posts.count, 2, "no repost")
        XCTAssertEqual(r.savedSeq, newer)
    }

    /// A stale answer to an offline post (toggled off) jumps but posts nothing: not live.
    func testAStaleAnswerToAnOfflinePostJumpsWithoutPosting() {
        let r = Rig()
        r.p.sessionsChanged([s("a", .working)])
        r.workerSeq = ms + 1_800_000
        r.clock += 5
        r.enabled = false
        r.p.refresh()
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertTrue(r.isOffline)
        XCTAssertEqual(r.savedSeq, ms + 1_800_000, "jumped")
        r.workerSeq = ms + 3_600_000   // still ahead when it goes live again
        r.enabled = true
        r.p.refresh()
        XCTAssertEqual(r.posts.count, 4, "going live posts, and its stale answer still gets the one repost")
        XCTAssertEqual(r.seq, ms + 3_600_001)
    }

    /// A stale answer to a post sent before a sign-out is ignored like any other late answer.
    func testAStaleAnswerFromBeforeASignOutIsIgnored() {
        let r = Rig()
        r.hold = true
        r.p.sessionsChanged([s("a", .working)])
        _ = r.p.signOut()
        r.pending.first?(409, Data(#"{"error":"stale_seq","seq":\#(ms + 1_800_000)}"#.utf8))
        XCTAssertTrue(r.savedSeq < ms + 1_800_000, "no jump")
    }

    // MARK: - Responses

    func testBackoffOn429And5xx400AndNetworkError() {
        for code in [429, 500, 503, 400, 413, nil] as [Int?] {
            let r = Rig()
            r.reply = code
            r.p.sessionsChanged([s("a")])
            r.advance(59)
            XCTAssertEqual(r.posts.count, 1, "\(String(describing: code)): no retry of its own")
            r.advance(1)
            XCTAssertEqual(r.posts.count, 2, "\(String(describing: code)): the heartbeat retries")
            XCTAssertEqual(r.names, ["a"])
            r.p.sessionsChanged([s("a"), s("b")])
            r.advance(25)
            XCTAssertEqual(r.posts.count, 3, "\(String(describing: code)): so does the next change")
            XCTAssertEqual(r.names, ["a", "b"])
        }
    }

    func testStopsOn401And403UntilTheNextActivation() {
        for code in [401, 403] {
            let r = Rig()
            r.reply = code
            r.p.sessionsChanged([s("a")])
            XCTAssertTrue(r.p.halted)
            r.p.sessionsChanged([s("b")])
            r.advance(300)
            r.p.pause(); r.p.didWake()
            r.enabled = false; r.p.refresh()
            r.enabled = true; r.p.refresh()
            XCTAssertEqual(r.posts.count, 1, "\(code): nothing at all, offline included")
            r.reply = 204
            r.p.deviceActivated()
            XCTAssertEqual(r.posts.count, 2, "\(code): activation posts the list")
            XCTAssertEqual(r.names, ["b"])
        }
    }

    /// QA #363 L-1: a post in flight at sign-out answers 401 (its session was revoked)
    /// only after the next sign-in activated: the new session keeps posting.
    func testA401FromBeforeSignOutDoesNotHaltTheNextSession() {
        let r = Rig()
        r.hold = true
        r.p.sessionsChanged([s("a")])
        XCTAssertNotNil(r.p.signOut())
        r.bearer = nil; r.activated = false
        r.p.refresh()
        r.bearer = "tok2"; r.activated = true
        r.p.deviceActivated()   // the next sign-in
        XCTAssertEqual(r.posts.count, 2)
        XCTAssertEqual(r.posts[1].bearer, "tok2")
        r.pending[0](401, nil)   // the old session's answer lands late
        r.pending[1](204, nil)
        XCTAssertFalse(r.p.halted)
        XCTAssertTrue(r.p.isLive)
        r.hold = false
        r.p.sessionsChanged([s("b")])
        r.advance(25)
        XCTAssertEqual(r.posts.count, 3, "the change still posts")
        XCTAssertEqual(r.names, ["b"])
        r.advance(60)
        XCTAssertEqual(r.posts.count, 4, "and the heartbeat")
    }

    /// The same late answer across an activation alone (a 401 lifted by re-activating).
    func testAResponseFromBeforeAnActivationIsIgnoredButACurrentOneIsNot() {
        let r = Rig()
        r.hold = true
        r.p.sessionsChanged([s("a")])
        r.p.deviceActivated()
        r.pending[0](403, nil)
        XCTAssertFalse(r.p.halted, "sent before the activation")
        r.p.sessionsChanged([s("b")])
        r.advance(25)
        XCTAssertEqual(r.pending.count, 2, "the change posted")
        guard r.pending.count == 2 else { return }
        r.pending[1](403, nil)
        XCTAssertTrue(r.p.halted, "sent after it: stops as before")
    }

    func testSignOutLiftsTheStopForTheNextSignIn() {
        let r = Rig()
        r.reply = 403
        r.p.sessionsChanged([s("a")])
        XCTAssertNil(r.p.signOut())
        XCTAssertFalse(r.p.halted)
    }

    // MARK: - Setting, real queue

    func testSettingsNoteSaysWhyNothingPosts() {
        let base = "Sends session names and states, never terminal text, to your Prosper account for the iPhone app's Live Activity."
        XCTAssertEqual(LiveStatusPublisher.settingsNote(signedIn: true, activated: true, islandOn: true), base)
        XCTAssertEqual(LiveStatusPublisher.settingsNote(signedIn: true, activated: false, islandOn: true),
                       "This Mac is not activated on your account, so nothing is sent. " + base)
        XCTAssertEqual(LiveStatusPublisher.settingsNote(signedIn: false, activated: false, islandOn: false),
                       "Sign in under Account to use it. " + base + " Needs Agent Island turned on.",
                       "signed out says sign in, not activation")
    }

    func testSeqKeyRoundTripsAndIsNotSynced() {
        let key = "liveStatusSeq"
        let saved = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(saved, forKey: key) }
        Preferences.defaults.removeObject(forKey: key)
        XCTAssertEqual(Preferences.liveStatusSeq, 0)
        Preferences.liveStatusSeq = 1_800_000_000_123
        XCTAssertEqual(Preferences.liveStatusSeq, 1_800_000_000_123)
        XCTAssertFalse(SyncedKeys.isSynced(key), "per Mac")
    }

    func testSettingDefaultsOn() {
        let key = "liveStatusEnabled"
        let saved = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(saved, forKey: key) }
        Preferences.defaults.removeObject(forKey: key)
        XCTAssertTrue(Preferences.liveStatusEnabled)
        Preferences.liveStatusEnabled = false
        XCTAssertFalse(Preferences.liveStatusEnabled)
    }

    // MARK: - #2815, #2816: the launch's one read of the account

    /// The session startup read goes to the first list, which posts at once with it and reads the store no more.
    func testTheFirstListPostsWithTheSessionStartupReadAndReadsNothing() {
        let r = Rig()
        SupporterClient.handToLiveStatus(StoredCredentials(email: "a@example.com", session: "launch", token: "t"), r.p)
        XCTAssertEqual(r.posts.count, 0, "handing the token over posts nothing")
        r.p.sessionsChanged([s("a", .working)])
        XCTAssertEqual(r.posts.map(\.bearer), ["launch"])
        XCTAssertEqual(r.bearerReads, 0)
    }

    /// The entitlements come from the credentials given, not from the store; none means free.
    func testRefreshFromCacheAppliesTheCredentialsItIsGiven() {
        let saved = SupporterStore.fileURL
        defer { SupporterStore.fileURL = saved }
        SupporterStore.fileURL = tempDir().appending(path: "supporter.dat")
        XCTAssertTrue(SupporterStore.save(StoredCredentials(email: "stored@example.com", session: "s", token: "t")))
        let e = Entitlements.shared
        defer { e.reset() }
        let claims = SupporterClaims(sub: "a@example.com", status: "supporter", iat: 0, exp: 1, jti: "j", iss: "i")

        e.apply(claims)
        e.refreshFromCache(StoredCredentials(email: "given@example.com", session: "s", token: "not a token"))
        XCTAssertEqual(e.email, "given@example.com")
        XCTAssertFalse(e.isSupporter, "the given token does not verify")

        e.apply(claims)
        e.refreshFromCache(nil)
        XCTAssertFalse(e.isSupporter)
        XCTAssertTrue(e.expiry == nil)
    }

    /// Switched off or not activated at launch: the token is not kept; the first post after that reads it.
    func testATokenIsNotKeptWhileLiveStatusIsOffOrNotActivated() {
        for gate in ["enabled", "activated"] {
            let r = Rig()
            if gate == "enabled" { r.enabled = false } else { r.activated = false }
            r.p.adopt(session: "launch")
            r.p.sessionsChanged([s("a", .working)])
            XCTAssertEqual(r.posts.count, 0, gate)
            r.enabled = true
            r.activated = true
            r.p.refresh()
            XCTAssertEqual(r.posts.map(\.bearer), ["tok"], gate)
        }
    }

    /// A sign-out, an activation and a 401 drop the launch's token as they drop a read one.
    func testTheLaunchTokenIsDroppedLikeAReadOne() {
        let out = Rig()
        out.p.adopt(session: "launch")
        _ = out.p.signOut()   // before the first list
        out.p.sessionsChanged([s("a", .working)])
        XCTAssertEqual(out.posts.map(\.bearer), ["tok"])

        let again = Rig()
        again.p.adopt(session: "launch")
        again.p.deviceActivated()
        again.p.sessionsChanged([s("a", .working)])
        XCTAssertEqual(again.posts.map(\.bearer), ["tok"])

        let refused = Rig()
        refused.reply = 401
        refused.p.adopt(session: "launch")
        refused.p.sessionsChanged([s("a", .working)])
        XCTAssertTrue(refused.p.halted)
        refused.reply = 204
        refused.p.deviceActivated()
        XCTAssertEqual(refused.posts.map(\.bearer), ["launch", "tok"])
    }

    /// startup itself starts network calls, so its one read and the hand-overs are read from the source.
    func testStartupReadsTheStoredAccountOnceAndHandsItOver() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: app.appending(path: "Sources/ProsperApp/Licensing/SupporterClient.swift"), encoding: .utf8)
        let body = try XCTUnwrap(text.components(separatedBy: "func startup() {").last?.components(separatedBy: "\n    }").first)
        XCTAssertEqual(body.components(separatedBy: "SupporterStore.load()").count, 2, "one read")
        var rest = body[...]
        for step in ["let creds = SupporterStore.load()", "Entitlements.shared.refreshFromCache(creds)",
                     "guard let creds else { return }", "Self.handToLiveStatus(creds, .shared)",
                     "ChannelClient.shared.launch(stored: creds)", "Task {"] {
            let found = rest.range(of: step)
            XCTAssertTrue(found != nil, "missing or out of order: \(step)")
            rest = rest[(found?.upperBound ?? rest.startIndex)...]
        }
    }

    /// The island's poll timer ticks on its utility queue; the list must reach
    /// onSessions on main (Swift 6 traps a main-inferred closure called off main).
    func testIslandTickReachesOnSessionsOnMainAndTeardownSendsNil() {
        let c = AgentIslandController()
        c.showsPanel = false
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.currentGeometry = {
            AgentIslandGeometry.make(
                frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
                topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32),
                safeTop: 32)
        }
        c.makePoller = { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }) }
        var got: [[AgentSession]?] = []
        var onMain: [Bool] = []
        let ticked = expectation(description: "list")
        c.onSessions = { list in
            got.append(list)
            onMain.append(Thread.isMainThread)
            if got.count == 1 { ticked.fulfill() }
        }
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        wait(for: [ticked], timeout: 5)
        c.extLive = false
        c.reload()
        XCTAssertEqual(got.count, 2)
        XCTAssertEqual(got.first??.count, 0)
        XCTAssertNil(got.last!)
        XCTAssertEqual(onMain, [true, true])
    }
}
