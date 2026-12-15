import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

/// #2626: the host feeds of docs/extension-api-v2.md section 4 over fake sources and a scratch grant store: each op
/// granted and refused, the three scopes, the field strip at depth, each limit, coalescing on an injected clock, and a
/// push dropped after a revoke. No dch, no XPC.
final class ExtensionFeedsTests: XCTestCase {
    private let ext = "com.example.board"
    private let feedGrants: [Grant] = [.feedSessions, .feedQuestions, .feedPRs, .feedCCPool]

    // MARK: fakes

    private final class FakeSources: ExtensionFeedSources, @unchecked Sendable {
        private let lock = NSLock()
        private var _rows: [JSONValue] = []
        private var _questions: [String: [Question]] = [:]
        private var _pool: CCPoolStatus?
        private var _reads = 0, _readsOnMain = 0
        var rows: [JSONValue] { get { lock.withLock { _rows } } set { lock.withLock { _rows = newValue } } }
        var questionsBy: [String: [Question]] {
            get { lock.withLock { _questions } } set { lock.withLock { _questions = newValue } }
        }
        var pool: CCPoolStatus? { get { lock.withLock { _pool } } set { lock.withLock { _pool = newValue } } }
        /// #2659: how many times the rows were read, and how many of those on the main thread.
        var reads: (all: Int, onMain: Int) { lock.withLock { (_reads, _readsOnMain) } }
        func sessionRows() -> [JSONValue] {
            let main = Thread.isMainThread
            return lock.withLock {
                _reads += 1
                if main { _readsOnMain += 1 }
                return _rows
            }
        }
        func questions() -> [String: [Question]] { questionsBy }
        func poolStatus() -> CCPoolStatus? { pool }
    }

    private final class Sink: ExtensionPushSink, @unchecked Sendable {
        private let lock = NSLock()
        private var _pushes: [Push] = []
        var pushes: [Push] { lock.withLock { _pushes } }
        func push(_ envelope: Data) {
            guard case .push(let p)? = try? Envelope.decode(envelope) else { return }
            lock.withLock { _pushes.append(p) }
        }
        func of(_ e: Event) -> [Push] { pushes.filter { $0.event == e } }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _t: TimeInterval = 1_000
        private var queued: [@Sendable () -> Void] = []
        private var _waits: [TimeInterval] = []
        var t: TimeInterval { get { lock.withLock { _t } } set { lock.withLock { _t = newValue } } }
        var waits: [TimeInterval] { lock.withLock { _waits } }
        func schedule(_ s: TimeInterval, _ b: @escaping @Sendable () -> Void) {
            lock.withLock { _waits.append(s); queued.append(b) }
        }
        /// Runs what is queued now (not what those blocks queue).
        func runQueued() {
            let q = lock.withLock { () -> [@Sendable () -> Void] in let q = queued; queued = []; return q }
            for b in q { b() }
        }
        func dropQueued() { lock.withLock { queued = [] } }
    }

    private final class HolderBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _h: GrantHolder?
        init(_ h: GrantHolder?) { _h = h }
        var holder: GrantHolder? { get { lock.withLock { _h } } set { lock.withLock { _h = newValue } } }
    }

    private func holder(system: Bool = false) -> GrantHolder {
        GrantHolder(id: ext, trusted: true, isSystem: system, requested: feedGrants)
    }

    private func store() -> ExtensionGrantStore {
        ExtensionGrantStore(defaults: scratchDefaults("feeds"), center: NotificationCenter())
    }

    private func row(_ name: String, group: String? = nil, state: String = "idle", meta: JSONValue? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["name": .string(name), "state": .string(state)]
        if let group { o["group"] = .string(group) }
        if let meta { o["meta"] = meta }
        return .object(o)
    }

    private func names(_ v: JSONValue) -> [String] {
        guard case .array(let rows)? = v["rows"] else { return [] }
        return rows.compactMap { $0["name"]?.stringValue }
    }

    private func result(_ o: Reply.Outcome) -> JSONValue? {
        if case .success(let v) = o { return v }
        return nil
    }

    private func code(_ o: Reply.Outcome) -> ErrorCode? {
        if case .failure(let e) = o { return e.code }
        return nil
    }

    private func three() -> [JSONValue] {
        [row("api", group: "work"), row("api-qa", group: "qa"), row("docs")]
    }

    // MARK: grants

    func testEachFeedOpIsRefusedUntilItsOwnGrantIsHeld() async {
        let ops: [(Op, Grant)] = [(.sessionsList, .feedSessions), (.questionsList, .feedQuestions),
                                  (.prsList, .feedPRs), (.ccpoolStatus, .feedCCPool)]
        for (op, grant) in ops {
            let s = store()
            let src = FakeSources()
            src.rows = three()
            let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: src, grants: s))
            let d = ExtensionXPCDispatch.feeds(grants: s, audit: nil, hub: hub)
            let h = holder()
            for (o, _) in ops {
                let c = code(await d.outcome(Request(id: "1", op: o), holder: h))
                XCTAssertEqual(c, .notGranted, "\(o) before any grant")
            }
            XCTAssertTrue(s.setGrant(h, grant, true))
            for (o, _) in ops {
                let out = await d.outcome(Request(id: "1", op: o), holder: h)
                if o == op {
                    XCTAssertTrue(result(out) != nil, "\(o) served with \(grant)")
                } else {
                    XCTAssertEqual(code(out), .notGranted, "\(o) still refused with only \(grant)")
                }
            }
        }
    }

    func testASystemExtensionIsServedEveryFeedWithNoStoredGrant() async {
        let s = store()
        let src = FakeSources()
        src.rows = three()
        let d = ExtensionXPCDispatch.feeds(grants: s, audit: nil, hub: ExtensionFeedHub(feeds: ExtensionFeeds(sources: src, grants: s)))
        let out = await d.outcome(Request(id: "1", op: .sessionsList), holder: holder(system: true))
        XCTAssertEqual(result(out).map { self.names($0) }, ["api", "api-qa", "docs"])
    }

    // MARK: scope

    func testSessionsListFollowsScopeAllGroupsAndNames() {
        let s = store()
        let src = FakeSources()
        src.rows = three()
        let f = ExtensionFeeds(sources: src, grants: s)
        let h = holder()
        s.grantFeeds(h)
        XCTAssertEqual(names(f.sessionsList(h)), ["api", "api-qa", "docs"])
        XCTAssertTrue(s.setScope(h, .feedSessions, .groups(["qa"])))
        XCTAssertEqual(names(f.sessionsList(h)), ["api-qa"])
        XCTAssertTrue(s.setScope(h, .feedSessions, .names(["api", "docs"])))
        XCTAssertEqual(names(f.sessionsList(h)), ["api", "docs"])
    }

    func testQuestionsFollowScopeAndAnOutOfScopeSessionIsRefused() {
        let s = store()
        let src = FakeSources()
        src.rows = three()
        src.questionsBy = ["api": [Question(qid: "q1", text: "ship?", state: "OPEN")],
                           "api-qa": [Question(qid: "q2", text: "rerun?", state: "OPEN")]]
        let f = ExtensionFeeds(sources: src, grants: s)
        let h = holder()
        s.grantFeeds(h)
        let all = result(f.questionsList(Request(id: "1", op: .questionsList), h))
        guard case .array(let every)? = all?["questions"] else { return XCTFail("no questions") }
        XCTAssertEqual(every.compactMap { $0["session"]?.stringValue }, ["api", "api-qa"])
        XCTAssertTrue(s.setScope(h, .feedQuestions, .groups(["work"])))
        let scoped = result(f.questionsList(Request(id: "1", op: .questionsList), h))
        guard case .array(let kept)? = scoped?["questions"] else { return XCTFail("no questions") }
        XCTAssertEqual(kept.compactMap { $0["qid"]?.stringValue }, ["q1"])
        let one = Request(id: "1", op: .questionsList, args: .object(["session": .string("api-qa")]))
        XCTAssertEqual(code(f.questionsList(one, h)), .outOfScope)
        let mine = Request(id: "1", op: .questionsList, args: .object(["session": .string("api")]))
        XCTAssertEqual(result(f.questionsList(mine, h))?["session"]?.stringValue, "api")
        let bad = Request(id: "1", op: .questionsList, args: .object(["session": .int(3)]))
        XCTAssertEqual(code(f.questionsList(bad, h)), .failed)
    }

    func testPRsComeFromMetaAndFollowNamesScope() {
        let s = store()
        let src = FakeSources()
        let pr: JSONValue = .object(["url": .string("https://github.com/example/repo/pull/7"), "repo": .string("example/repo"),
                                     "num": .int(7), "title": .string("Fix"), "ci": .string("pass"),
                                     "mergeable": .string("conflict"), "draft": .bool(true)])
        let meta: JSONValue = .object(["prs": .object(["open": .array([pr])])])
        src.rows = [row("api", meta: meta), row("api-qa", meta: meta)]
        let f = ExtensionFeeds(sources: src, grants: s)
        let h = holder()
        s.grantFeeds(h)
        XCTAssertTrue(s.setScope(h, .feedPRs, .names(["api"])))
        let out = result(f.prsList(Request(id: "1", op: .prsList), h))
        guard case .array(let list)? = out?["prs"] else { return XCTFail("no prs") }
        XCTAssertEqual(list.count, 1)
        let p = list.first
        XCTAssertEqual(p?["session"]?.stringValue, "api")
        XCTAssertEqual(p?["number"]?.intValue, 7)
        XCTAssertEqual(p?["checks"]?.stringValue, "pass")
        XCTAssertEqual(p?["mergeable"]?.stringValue, "conflict")
        XCTAssertEqual(p?["state"]?.stringValue, "draft")
        let other = Request(id: "1", op: .prsList, args: .object(["session": .string("api-qa")]))
        XCTAssertEqual(code(f.prsList(other, h)), .outOfScope)
    }

    // MARK: the field strip

    func testTranscriptPathAndSessionIDKeysAreStrippedAtAnyDepth() {
        let s = store()
        let src = FakeSources()
        let deep: JSONValue = .object(["codex_session_id": .string("c"), "keep": .int(1),
                                       "list": .array([.object(["x_session_id": .string("x"), "y": .string("z"),
                                                                "transcript_path": .string("/Users/example/t.jsonl")])])])
        let meta: JSONValue = .object(["transcript_path": .string("/Users/example/t.jsonl"), "nested": deep,
                                       "future_key": .string("kept"), "session_id_count": .int(2)])
        src.rows = [.object(["name": .string("api"), "transcript_path": .string("/Users/example/a.jsonl"),
                             "claude_session_id": .string("s"), "meta": meta])]
        let f = ExtensionFeeds(sources: src, grants: s)
        let h = holder()
        s.grantFeeds(h)
        guard case .array(let rows)? = f.sessionsList(h)["rows"], let r = rows.first else { return XCTFail("no row") }
        XCTAssertTrue(r["transcript_path"] == nil)
        XCTAssertTrue(r["claude_session_id"] == nil)
        XCTAssertTrue(r["meta"]?["transcript_path"] == nil)
        XCTAssertTrue(r["meta"]?["nested"]?["codex_session_id"] == nil)
        XCTAssertEqual(r["meta"]?["nested"]?["keep"]?.intValue, 1)
        XCTAssertEqual(r["meta"]?["future_key"]?.stringValue, "kept")
        XCTAssertEqual(r["meta"]?["session_id_count"]?.intValue, 2, "only keys ending in _session_id go")
        guard case .array(let list)? = r["meta"]?["nested"]?["list"], let item = list.first else { return XCTFail("no list") }
        XCTAssertEqual(item, .object(["y": .string("z")]))
    }

    // MARK: limits

    func testRowsAreCappedAndStringsCutByScalars() {
        let s = store()
        let src = FakeSources()
        let long = String(repeating: "é", count: 5_000)
        let marks = "e" + String(repeating: "\u{301}", count: 5_000)   // one grapheme, 5,001 scalars
        src.rows = (0..<2_050).map { i in
            i == 0 ? .object(["name": .string("api"), "cwd": .string(long), "meta": .object(["note": .string(marks)])])
                : row("s\(i)")
        }
        let f = ExtensionFeeds(sources: src, grants: s)
        let h = holder()
        s.grantFeeds(h)
        guard case .array(let rows)? = f.sessionsList(h)["rows"], let first = rows.first else { return XCTFail("no rows") }
        XCTAssertEqual(rows.count, ExtensionFeeds.maxRows)
        XCTAssertEqual(first["cwd"]?.stringValue?.unicodeScalars.count, ExtensionFeeds.maxString)
        XCTAssertEqual(first["meta"]?["note"]?.stringValue?.unicodeScalars.count, ExtensionFeeds.maxString)
        XCTAssertEqual(ExtensionFeeds.cut("short"), "short")
    }

    func testQuestionsAreCutTo200AndTheirTextTo8K() {
        let s = store()
        let src = FakeSources()
        src.rows = [row("api")]
        src.questionsBy = ["api": (0..<250).map { i in
            Question(qid: "q\(i)", text: String(repeating: "a", count: 9_000), options: [String(repeating: "o", count: 5_000)],
                     state: "OPEN")
        }]
        let f = ExtensionFeeds(sources: src, grants: s)
        let h = holder()
        s.grantFeeds(h)
        let one = Request(id: "1", op: .questionsList, args: .object(["session": .string("api")]))
        guard case .array(let qs)? = result(f.questionsList(one, h))?["questions"], let q = qs.last else {
            return XCTFail("no questions")
        }
        XCTAssertEqual(qs.count, ExtensionFeeds.maxQuestionsPerSession)
        XCTAssertEqual(q["text"]?.stringValue?.unicodeScalars.count, ExtensionFeeds.maxQuestionText)
        guard case .array(let opts)? = q["options"] else { return XCTFail("no options") }
        XCTAssertEqual(opts.first?.stringValue?.unicodeScalars.count, ExtensionFeeds.maxString)
    }

    func testPRsAreCutTo100PerSession() {
        let s = store()
        let src = FakeSources()
        let open: [JSONValue] = (0..<130).map { i in
            .object(["url": .string("https://github.com/example/repo/pull/\(i)"), "repo": .string("repo"),
                     "num": .int(i), "title": .string("t")])
        }
        src.rows = [row("api", meta: .object(["prs": .object(["open": .array(open)])]))]
        let f = ExtensionFeeds(sources: src, grants: s)
        let h = holder()
        s.grantFeeds(h)
        let one = Request(id: "1", op: .prsList, args: .object(["session": .string("api")]))
        guard case .array(let prs)? = result(f.prsList(one, h))?["prs"] else { return XCTFail("no prs") }
        XCTAssertEqual(prs.count, ExtensionFeeds.maxPRsPerSession)
        XCTAssertEqual(prs.last?["number"]?.intValue, 99)
    }

    func testCCPoolStatusIsTodaysShapeAndOffWhenUnread() {
        let s = store()
        let src = FakeSources()
        let f = ExtensionFeeds(sources: src, grants: s)
        XCTAssertEqual(f.ccpoolStatus(), .object(["running": .bool(false), "port": .int(0), "accounts": .array([])]))
        src.pool = CCPoolStatus(running: true, port: 9000, current: "a",
                                accounts: [CCPoolAccount(label: "a", state: "limited", until: 5)])
        XCTAssertEqual(f.ccpoolStatus(), .object([
            "running": .bool(true), "port": .int(9000), "current": .string("a"),
            "accounts": .array([.object(["label": .string("a"), "state": .string("limited"), "until": .int(5)])]),
        ]))
    }

    // MARK: pushes

    private struct Rig {
        let store: ExtensionGrantStore
        let src: FakeSources
        let clock: Clock
        let hub: ExtensionFeedHub
        let box: HolderBox
    }

    /// The rows' hub runs its hop and its pushes in place (pushes still on the connection's queue, synchronously), so
    /// a push is in the sink when the call returns; #2659's rows pass the live ones.
    private func rig(hop: ExtensionFeedHub.Hop? = { $0() },
                     pushRun: @escaping ExtensionFeedHub.PushRun = { queue, block in queue.sync(execute: block) }) -> Rig {
        let s = store()
        let src = FakeSources()
        src.rows = three()
        let clock = Clock()
        let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: src, grants: s), now: { clock.t },
                                   schedule: { clock.schedule($0, $1) }, hop: hop, pushRun: pushRun)
        let box = HolderBox(holder())
        let id = ext
        hub.setHolderLookup { $0 == id ? box.holder : nil }
        s.grantFeeds(holder())
        return Rig(store: s, src: src, clock: clock, hub: hub, box: box)
    }

    private func subscribe(_ r: Rig, _ events: [Event]) -> (UInt64, Sink) {
        let sink = Sink()
        let id = r.hub.register(record: ext, sink: sink)
        let out = r.hub.subscribe(Request(id: "s", op: .subscribe,
                                          args: .object(["events": .array(events.map { .string($0.rawValue) })])),
                                  connection: id)
        XCTAssertTrue(result(out) != nil)
        return (id, sink)
    }

    func testSubscribeThroughTheDispatchRegistersOnItsConnection() async {
        let r = rig()
        let d = ExtensionXPCDispatch.feeds(grants: r.store, audit: nil, hub: r.hub)
        let id = r.hub.register(record: ext, sink: Sink())
        let req = Request(id: "s", op: .subscribe, args: .object(["events": .array([.string("sessions.changed")])]))
        let none = await d.outcome(req, holder: holder())
        XCTAssertEqual(code(none), .unsupported, "no connection: nothing to subscribe")
        let out = await d.outcome(req, holder: holder(), connection: id)
        XCTAssertEqual(result(out), .object(["events": .array([.string("sessions.changed")])]))
        XCTAssertEqual(r.hub.events(id), [.sessionsChanged])
        r.hub.unregister(id)
        XCTAssertEqual(r.hub.events(id), [])
    }

    func testSessionsChangedIsCoalescedToFourPerSecond() {
        let r = rig()
        let (_, sink) = subscribe(r, [.sessionsChanged])
        r.hub.sessionsDidChange()
        XCTAssertEqual(sink.of(.sessionsChanged).count, 1, "the first change goes at once")
        r.clock.t += 0.1
        r.src.rows = [row("api")]
        r.hub.sessionsDidChange()
        r.clock.t += 0.1
        r.src.rows = [row("api"), row("docs")]
        r.hub.sessionsDidChange()
        XCTAssertEqual(sink.of(.sessionsChanged).count, 1, "inside 250 ms: held")
        XCTAssertEqual(r.clock.waits.count, 1, "one wait for the burst")
        XCTAssertEqual(r.clock.waits.first ?? 0, 0.15, accuracy: 1e-9)
        r.clock.t += 0.05
        r.clock.runQueued()
        let pushes = sink.of(.sessionsChanged)
        XCTAssertEqual(pushes.count, 2)
        XCTAssertEqual(pushes.last.map { self.names($0.data) }, ["api", "docs"], "the newest list, once")
        XCTAssertEqual(pushes.map(\.seq), [1, 2])
        r.clock.t += 0.3
        r.hub.sessionsDidChange()
        XCTAssertEqual(sink.of(.sessionsChanged).count, 3, "past the interval: at once again")
    }

    func testCCPoolChangedIsAtMostOncePerSecond() {
        let r = rig()
        let (_, sink) = subscribe(r, [.ccpoolChanged])
        XCTAssertEqual(r.clock.waits, [1], "a pool check a second while subscribed")
        r.clock.dropQueued()
        r.hub.ccpoolDidChange()
        XCTAssertEqual(sink.of(.ccpoolChanged).count, 1)
        r.clock.t += 0.5
        r.hub.ccpoolDidChange()
        r.clock.t += 0.2
        r.hub.ccpoolDidChange()
        XCTAssertEqual(sink.of(.ccpoolChanged).count, 1, "inside a second: held")
        XCTAssertEqual(r.clock.waits.count, 2)
        XCTAssertEqual(r.clock.waits.last ?? 0, 0.5, accuracy: 1e-9)
        r.clock.t += 0.3
        r.clock.runQueued()
        XCTAssertEqual(sink.of(.ccpoolChanged).count, 2)
    }

    func testThePoolCheckPushesOnlyAChange() {
        let r = rig()
        r.src.pool = CCPoolStatus(running: true, port: 9000, accounts: [])
        let (_, sink) = subscribe(r, [.ccpoolChanged])
        r.clock.t += 1
        r.clock.runQueued()
        XCTAssertEqual(sink.of(.ccpoolChanged).count, 0, "unchanged since subscribe")
        r.src.pool = CCPoolStatus(running: false, port: 9000, accounts: [])
        r.clock.t += 1
        r.clock.runQueued()
        XCTAssertEqual(sink.of(.ccpoolChanged).last?.data["running"], .bool(false))
    }

    func testSessionsStateIsHeldToTwentyPerSecondPerExtension() {
        let r = rig()
        let (_, sink) = subscribe(r, [.sessionsState])
        for i in 0..<25 {
            r.src.rows = [row("api", state: i % 2 == 0 ? "working" : "idle")]
            r.hub.sessionsDidChange()
        }
        let pushes = sink.of(.sessionsState)
        XCTAssertEqual(pushes.count, ExtensionFeedHub.statePerSecond)
        XCTAssertEqual(pushes.first?.data["from"]?.stringValue, "idle")
        XCTAssertEqual(pushes.first?.data["to"]?.stringValue, "working")
        XCTAssertEqual(pushes.first?.data["at"]?.intValue, 1_000)
        r.clock.t += 1
        r.src.rows = [row("api", state: "blocked")]
        r.hub.sessionsDidChange()
        XCTAssertEqual(sink.of(.sessionsState).count, ExtensionFeedHub.statePerSecond + 1, "a new second: sent")
    }

    func testPushesFollowTheScope() {
        let r = rig()
        XCTAssertTrue(r.store.setScope(holder(), .feedSessions, .names(["api"])))
        let (_, sink) = subscribe(r, [.sessionsChanged, .sessionsState])
        r.src.rows = [row("api", group: "work", state: "working"), row("api-qa", group: "qa", state: "working"), row("docs")]
        r.hub.sessionsDidChange()
        XCTAssertEqual(sink.of(.sessionsChanged).last.map { self.names($0.data) }, ["api"])
        XCTAssertEqual(sink.of(.sessionsState).compactMap { $0.data["name"]?.stringValue }, ["api"])
    }

    func testQuestionsAndPRsChangedArePushed() {
        let r = rig()
        let (_, sink) = subscribe(r, [.questionsChanged, .prsChanged])
        r.src.questionsBy = ["api": [Question(qid: "q1", text: "ship?", state: "OPEN")]]
        r.hub.questionsDidChange("api")
        XCTAssertEqual(sink.of(.questionsChanged).last?.data["session"]?.stringValue, "api")
        let pr: JSONValue = .object(["url": .string("https://github.com/example/repo/pull/1"), "repo": .string("repo"),
                                     "title": .string("t")])
        r.src.rows = [row("api", group: "work", meta: .object(["prs": .object(["open": .array([pr])])])), row("api-qa", group: "qa"), row("docs")]
        r.hub.sessionsDidChange()
        let p = sink.of(.prsChanged)
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p.last?.data["session"]?.stringValue, "api")
        r.hub.sessionsDidChange()
        XCTAssertEqual(sink.of(.prsChanged).count, 1, "no change: no push")
    }

    func testAPushIsDroppedOnceTheGrantIsRevokedOrTheRecordIsGone() {
        let r = rig()
        let (_, sink) = subscribe(r, [.sessionsChanged, .questionsChanged])
        r.hub.sessionsDidChange()
        XCTAssertEqual(sink.of(.sessionsChanged).count, 1)
        XCTAssertTrue(r.store.revoke(ext, .feedSessions))
        r.clock.t += 1
        r.hub.sessionsDidChange()
        XCTAssertEqual(sink.of(.sessionsChanged).count, 1, "revoked: dropped at send time")
        r.hub.questionsDidChange("api")
        XCTAssertEqual(sink.of(.questionsChanged).count, 1, "another grant still held")
        r.box.holder = nil
        r.hub.questionsDidChange("api")
        XCTAssertEqual(sink.of(.questionsChanged).count, 1, "the record went: dropped")
    }

    // MARK: sources

    func testIslandRowsKeepArraysOnlyAndCallTheListenerOnAChange() {
        let rows = ExtensionFeedIslandRows()
        final class Count: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func bump() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }
        let calls = Count()
        rows.prune(keeping: ["/Users/example/d"])
        rows.record(Data(#"[{"name":"api"}]"#.utf8), dir: "/Users/example/d")
        rows.setListener { calls.bump() }
        rows.record(Data(#"[{"name":"api"}]"#.utf8), dir: "/Users/example/d")
        XCTAssertEqual(calls.value, 0, "the same bytes: no change")
        rows.record(Data("api\tidle\n".utf8), dir: "/Users/example/d")
        XCTAssertEqual(calls.value, 0, "an -lj fallback is not stored")
        rows.record(Data(#" [{"name":"docs"}]"#.utf8), dir: "/Users/example/d")
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(rows.snapshot(), [Data(#" [{"name":"docs"}]"#.utf8)])
    }

    // MARK: #2659 (QA q1660 n1-n4)

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    /// Waits (off the main queue's work: the pushes run on their own queues) until `done` holds, at most 10 s.
    private func waitUntil(_ done: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !done(), Date() < deadline { usleep(2_000) }
    }

    func testNoRowsAreReadForAQuestionsChangeWithNoQuestionsSubscriber() {
        let r = rig()
        let (_, other) = subscribe(r, [.sessionsChanged])
        let before = r.src.reads.all
        r.hub.questionsDidChange("api")
        XCTAssertEqual(r.src.reads.all, before, "no questions.changed subscriber: the rows are not read")
        XCTAssertEqual(other.pushes.count, 0)
        let (_, sink) = subscribe(r, [.questionsChanged])
        r.hub.questionsDidChange("api")
        XCTAssertEqual(r.src.reads.all, before + 1, "a subscriber: the rows are read once per change")
        XCTAssertEqual(sink.of(.questionsChanged).count, 1)
    }

    func testAQuestionsChangeFromMainReadsTheRowsOffMain() {
        XCTAssertTrue(Thread.isMainThread, "the row calls questionsDidChange from main, as XrayPanel's didSet does")
        let r = rig(hop: nil)   // the live hop: the hub's utility queue
        let (_, sink) = subscribe(r, [.questionsChanged])
        r.src.questionsBy = ["api": [Question(qid: "q1", text: "ship?", state: "OPEN")]]
        r.hub.questionsDidChange("api")
        waitUntil { sink.of(.questionsChanged).count == 1 }
        XCTAssertEqual(sink.of(.questionsChanged).count, 1)
        XCTAssertEqual(r.src.reads.all, 1)
        XCTAssertEqual(r.src.reads.onMain, 0, "the rows are decoded on the hub's queue, never on main")
    }

    func testAPrunedDirDropsItsRowsAndCallsTheListenerOnce() {
        let rows = ExtensionFeedIslandRows()
        let a = Data(#"[{"name":"api"}]"#.utf8), b = Data(#"[{"name":"api-qa"}]"#.utf8)
        rows.prune(keeping: ["/Users/example/a", "/Users/example/b"])
        rows.record(a, dir: "/Users/example/a")
        rows.record(b, dir: "/Users/example/b")
        let calls = Count()
        rows.setListener { calls.bump() }
        rows.prune(keeping: ["/Users/example/a", "/Users/example/b"])
        XCTAssertEqual(calls.value, 0, "every dir still read: nothing goes")
        XCTAssertEqual(rows.snapshot(), [a, b])
        rows.prune(keeping: ["/Users/example/a"])
        XCTAssertEqual(rows.snapshot(), [a], "the dir no longer read goes")
        XCTAssertEqual(calls.value, 1, "the feeds hear of it once")
        rows.prune(keeping: ["/Users/example/a"])
        XCTAssertEqual(calls.value, 1, "nothing more went: no call")
    }

    func testTheIslandPollerPrunesADirItNoLongerReads() {
        // A list-only poller over a fake list: no dch, no stat of a real socket dir, no follow child.
        let gone = "/Users/example/gone-\(UUID().uuidString)"
        let bytes = Data("[{\"name\":\"api-\(UUID().uuidString)\"}]".utf8)
        ExtensionFeedIslandRows.shared.prune(keeping: [gone])
        ExtensionFeedIslandRows.shared.record(bytes, dir: gone)
        XCTAssertTrue(ExtensionFeedIslandRows.shared.snapshot().contains(bytes))
        let poller = AgentIslandPoller(now: { 1_000 }, dirs: { ["/Users/example/kept"] }, list: { _, _ in [] },
                                       followStart: { _, _, _, _ in nil }, followBinary: { "dch 0" }, listOnly: { true })
        _ = poller.tick()
        XCTAssertFalse(ExtensionFeedIslandRows.shared.snapshot().contains(bytes), "a dir the island no longer reads leaves the feeds")
    }

    func testARecordForADirTheIslandDoesNotPollIsIgnoredAndItsListenerStaysQuiet() {
        let rows = ExtensionFeedIslandRows()
        let calls = Count()
        rows.setListener { calls.bump() }
        let a = Data(#"[{"name":"api"}]"#.utf8)
        rows.record(a, dir: "/Users/example/phone")
        XCTAssertTrue(rows.snapshot().isEmpty, "before the first prune nothing is stored")
        XCTAssertEqual(calls.value, 0)
        rows.prune(keeping: ["/Users/example/island"])
        rows.record(a, dir: "/Users/example/phone")
        XCTAssertTrue(rows.snapshot().isEmpty, "a dir outside the kept set is ignored")
        XCTAssertEqual(calls.value, 0, "and its listener does not fire")
    }

    func testARecordForAKeptDirIsStored() {
        let rows = ExtensionFeedIslandRows()
        let d = "/Users/example/island"
        let a = Data(#"[{"name":"api"}]"#.utf8)
        rows.prune(keeping: [d])
        rows.record(a, dir: d)
        XCTAssertEqual(rows.snapshot(), [a])
    }

    func testADirRemovedByALaterPruneDropsItsRowsAndRefusesNewRecords() {
        let rows = ExtensionFeedIslandRows()
        let d = "/Users/example/island", e = "/Users/example/other"
        let a = Data(#"[{"name":"api"}]"#.utf8), b = Data(#"[{"name":"api-qa"}]"#.utf8)
        rows.prune(keeping: [d, e])
        rows.record(a, dir: d)
        rows.record(b, dir: e)
        rows.prune(keeping: [e])
        XCTAssertEqual(rows.snapshot(), [b], "the removed dir's rows went")
        rows.record(a, dir: d)
        XCTAssertEqual(rows.snapshot(), [b], "a removed dir refuses new records")
    }

    func testQuestionsOfASessionNoRowHasAreDropped() {
        let s = store()
        let src = FakeSources()
        src.rows = [row("api")]
        src.questionsBy = ["api": [Question(qid: "q1", text: "ship?", state: "OPEN")],
                           "api-qa": [Question(qid: "q2", text: "rerun?", state: "OPEN")]]
        let f = ExtensionFeeds(sources: src, grants: s)
        let h = holder()
        s.grantFeeds(h)
        guard case .array(let every)? = result(f.questionsList(Request(id: "1", op: .questionsList), h))?["questions"] else {
            return XCTFail("no questions")
        }
        XCTAssertEqual(every.compactMap { $0["qid"]?.stringValue }, ["q1"], "api-qa left every row: its questions go")
        let gone = Request(id: "1", op: .questionsList, args: .object(["session": .string("api-qa")]))
        XCTAssertEqual(result(f.questionsList(gone, h))?["questions"], .array([]))
        XCTAssertEqual(f.questionsChanged("api-qa", h)?["questions"], .array([]))
        guard case .array(let kept)? = f.questionsChanged("api", h)?["questions"] else { return XCTFail("no questions") }
        XCTAssertEqual(kept.count, 1, "a session a row still has keeps its questions")
    }

    func testPushesToOneConnectionLeaveInSeqOrderUnderConcurrentDelivers() {
        let r = rig(pushRun: ExtensionFeedHub.asyncPush)   // the live per-connection queue
        // A payload with some weight, so the encoding takes long enough for racing delivers to overtake each other.
        r.src.questionsBy = ["api": (0..<40).map { Question(qid: "q\($0)", text: String(repeating: "a", count: 400), state: "OPEN") }]
        let (_, sink) = subscribe(r, [.questionsChanged])
        let n = 300
        let hub = r.hub
        DispatchQueue.concurrentPerform(iterations: n) { _ in hub.questionsDidChange("api") }
        waitUntil { sink.pushes.count >= n }
        let seqs = sink.pushes.map(\.seq)
        XCTAssertEqual(seqs.count, n)
        XCTAssertEqual(seqs, Array(1...n), "one connection's pushes arrive in seq order")
    }
}
