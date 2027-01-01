@testable import ProsperExtensions
import Foundation
import LuaRuntime
import ProsperExtensionKit
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool

// #2622: the v2 feeds as Lua (docs/extension-api-v2.md section 4 "In Lua", section 8). Fake sources, a scratch grant
// store, a hub that pushes in place on a fake clock, and a Lua runtime as the host rows use. No dch, no XPC, no
// window, no pasteboard, no person's defaults.

private let feedGrants: [Grant] = [.feedSessions, .feedQuestions, .feedPRs, .feedCCPool]

private final class FeedSources: ExtensionFeedSources, @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [JSONValue] = []
    private var _questions: [String: [Question]] = [:]
    private var _pool: CCPoolStatus?
    var rows: [JSONValue] { get { lock.withLock { _rows } } set { lock.withLock { _rows = newValue } } }
    var questionsBy: [String: [Question]] {
        get { lock.withLock { _questions } } set { lock.withLock { _questions = newValue } }
    }
    var pool: CCPoolStatus? { get { lock.withLock { _pool } } set { lock.withLock { _pool = newValue } } }
    func sessionRows() -> [JSONValue] { rows }
    func questions() -> [String: [Question]] { questionsBy }
    func poolStatus() -> CCPoolStatus? { pool }
}

private final class FeedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _t: TimeInterval = 1_000
    var t: TimeInterval { get { lock.withLock { _t } } set { lock.withLock { _t = newValue } } }
}

/// What the Lua sink handed on: "extension event payload".
private final class DeliverRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _got: [(id: String, event: String, json: String)] = []
    var got: [(id: String, event: String, json: String)] { lock.withLock { _got } }
    func of(_ event: String) -> [String] { got.filter { $0.event == event }.map(\.json) }
    var deliver: ExtensionLuaFeeds.Deliver {
        { [self] id, event, json in lock.withLock { _got.append((id, event, json)) } }
    }

    /// #2660: a reconcile hands pushes on through the connection's lane (a task), so a row waits for them: true once
    /// `n` pushes of `event` arrived, false after 5 s.
    func waitFor(_ event: String, _ n: Int = 1) -> Bool {
        let end = Date().addingTimeInterval(5)
        while of(event).count < n {
            if Date() > end { return false }
            usleep(2_000)
        }
        return true
    }
}

/// #2660: an object a lane's handler holds, to see the lane's task let it go.
private final class HandlerToken: @unchecked Sendable {}

/// #2660: holds a lane's handler until `release` (rows release it in a defer, so no task is left suspended).
private final class LaneGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let go = lock.withLock { () -> Bool in
                if open { return true }
                waiters.append(c)
                return false
            }
            if go { c.resume() }
        }
    }

    func release() {
        let w = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            open = true
            defer { waiters = [] }
            return waiters
        }
        w.forEach { $0.resume() }
    }
}

/// #2660: the lane's drop log lines: (extension id, count).
private final class DropLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _got: [(id: String, n: Int)] = []
    var got: [(id: String, n: Int)] { lock.withLock { _got } }
    var record: @Sendable (String, Int) -> Void { { [self] id, n in lock.withLock { _got.append((id, n)) } } }
}

/// #2661: a lane's resync payloads: "R1", "R2", ... by call; the calls listed in `nils` return nil (none built).
private final class ResyncSource: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    private let nils: Set<Int>
    init(nils: Set<Int> = []) { self.nils = nils }
    var calls: Int { lock.withLock { n } }
    var next: @Sendable () -> String? {
        { [self] in
            let k = lock.withLock { () -> Int in
                n += 1
                return n
            }
            return nils.contains(k) ? nil : "R\(k)"
        }
    }
}

/// The rig: sources, store, clock, and a hub whose pushes run in place (on the connection's queue, synchronously).
private struct FeedRig {
    let src: FeedSources
    let store: ExtensionGrantStore
    let clock: FeedClock
    let hub: ExtensionFeedHub
    let feeds: ExtensionLuaFeeds

    init(store: ExtensionGrantStore, audit: ExtensionAuditLog? = nil) {
        let src = FeedSources()
        src.rows = [Self.row("api", group: "work"), Self.row("api-qa", group: "qa"), Self.row("docs")]
        let clock = FeedClock()
        let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: src, grants: store), now: { clock.t },
                                   schedule: { _, _ in }, hop: { $0() },
                                   pushRun: { queue, block in queue.sync(execute: block) })
        self.src = src
        self.store = store
        self.clock = clock
        self.hub = hub
        self.feeds = ExtensionLuaFeeds(hub: hub, audit: audit)
    }

    static func row(_ name: String, group: String? = nil, state: String = "idle", meta: JSONValue? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["name": .string(name), "state": .string(state)]
        if let group { o["group"] = .string(group) }
        if let meta { o["meta"] = meta }
        return .object(o)
    }

    static func pr(_ url: String) -> JSONValue {
        .object(["prs": .object(["open": .array([.object(["url": .string(url), "repo": .string("repo"),
                                                          "title": .string("t")])])])])
    }
}

/// Host services with no side effects; `luaFeeds` is the rig's. `notify` titles are recorded (the registry rows'
/// handlers report through it) and fulfil an expectation set for that title.
private final class FeedServices: ExtensionHostServices, @unchecked Sendable {
    let luaFeeds: (any ExtensionLuaFeedReading)?
    private let lock = NSLock()
    private var _titles: [String] = []
    private var expectations: [String: XCTestExpectation] = [:]
    init(_ feeds: ExtensionLuaFeeds?) { luaFeeds = feeds }
    var titles: [String] { lock.withLock { _titles } }
    func expect(_ title: String, _ e: XCTestExpectation) { lock.withLock { expectations[title] = e } }

    func clipboardRead() -> String? { nil }
    func clipboardWrite(_ text: String) {}
    func clipboardHistory(limit: Int) -> [String] { [] }
    func llmComplete(_ prompt: String) async -> String { "" }
    func llmTranslate(_ text: String, target: String, source: String?) async -> String { "" }
    func llmChat(_ prompt: String) async -> String { "" }
    func shellRun(_ command: String) async -> String { "" }
    func httpRequest(method: String, url: String, headers: [String: String],
                     body: String?, timeout: TimeInterval) async -> HTTPResponse? { nil }
    func currentEpochSeconds() -> Double { 0 }
    func focusedWindowFrame() -> WindowFrame? { nil }
    func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool { false }
    func prefGet(extensionID: String, key: String) -> String? { nil }
    func prefSet(extensionID: String, key: String, value: String) {}
    func notify(title: String, body: String) {
        let e = lock.withLock { () -> XCTestExpectation? in
            _titles.append(title)
            return expectations.removeValue(forKey: title)
        }
        e?.fulfill()
    }
    func listDirectories(_ path: String) -> [String] { [] }
}

// MARK: - host.feed.*

final class ExtensionLuaFeedsHostTests: XCTestCase {
    private let ext = "com.example.board"

    private var holder: GrantHolder { GrantHolder(id: ext, trusted: true, isSystem: false, requested: feedGrants) }

    private func rig() -> FeedRig {
        FeedRig(store: ExtensionGrantStore(defaults: scratchDefaults("lua-feeds"), center: NotificationCenter()))
    }

    /// A Lua VM for `ext` whose services have `rig`'s feeds, the extension live (its holder known, no events).
    private func lua(_ r: FeedRig?, live: Bool = true) throws -> LuaRuntime {
        if let r, live { r.feeds.reconcile([.init(holder: holder, events: [])], deliver: { _, _, _ in }) }
        let rt = try LuaRuntime()
        try ExtensionHost(extensionID: ext, services: FeedServices(r?.feeds), privileged: false).install(into: rt)
        return rt
    }

    private func run(_ rt: LuaRuntime, _ body: String) throws -> String {
        try rt.run("function probe() \(body) end")
        return try rt.callGlobal("probe") ?? "<none>"
    }

    /// `expr`'s two results as "first|second" (`first` through `show` when it is a table).
    private func both(_ rt: LuaRuntime, _ expr: String, show: String = "'table'") throws -> String {
        try run(rt, "local r, err = \(expr); if r == nil then return 'nil|' .. tostring(err) end; return \(show)")
    }

    private static let rowNames = "(function() local t = {} for _, x in ipairs(r.rows) do t[#t + 1] = x.name end return table.concat(t, ',') end)()"

    func testSessionsGrantedRefusedAndScoped() throws {
        let r = rig()
        let rt = try lua(r)
        XCTAssertEqual(try both(rt, "host.feed.sessions()", show: Self.rowNames), "nil|not_granted", "no grant held")
        XCTAssertTrue(r.store.setGrant(holder, .feedSessions, true))
        XCTAssertEqual(try both(rt, "host.feed.sessions()", show: Self.rowNames), "api,api-qa,docs")
        XCTAssertTrue(r.store.setScope(holder, .feedSessions, .groups(["work"])))
        XCTAssertEqual(try both(rt, "host.feed.sessions()", show: Self.rowNames), "api", "rows outside the scope are filtered")
        XCTAssertTrue(r.store.revoke(ext, .feedSessions))
        XCTAssertEqual(try both(rt, "host.feed.sessions()", show: Self.rowNames), "nil|not_granted", "revoked")
    }

    /// #2863: the program's own text reaches Lua only with feed.questions: by the call, by both events and by the
    /// payload a lane resyncs with.
    func testTheProgramsTextNeedsFeedQuestionsInLua() throws {
        let r = rig()
        let rt = try lua(r)
        XCTAssertTrue(r.store.setGrant(holder, .feedSessions, true))
        let rec = DeliverRecorder()
        r.feeds.reconcile([.init(holder: holder, events: [.sessionsChanged, .sessionsState])], deliver: rec.deliver)
        defer { r.feeds.reconcile([], deliver: { _, _, _ in }) }
        func asking(_ state: String) -> [JSONValue] {
            [.object(["name": .string("api"), "state": .string(state), "state_reason": .string("ship it?"),
                      "program_status": .object(["kind": .string("permission"), "msg": .string("ship it?")])])]
        }
        let shown = "tostring(r.rows[1].state_reason) .. ':' .. tostring(r.rows[1].program_status.msg) .. ':' .. r.rows[1].program_status.kind"
        r.src.rows = asking("blocked")
        r.hub.sessionsDidChange()
        XCTAssertTrue(rec.waitFor("sessions.changed") && rec.waitFor("sessions.state"))
        XCTAssertEqual(try both(rt, "host.feed.sessions()", show: shown), "nil:nil:permission")
        XCTAssertFalse(rec.got.contains { $0.json.contains("ship it?") }, "no event holds the text")
        XCTAssertEqual(r.feeds.resyncPayload(ext)?.contains("ship it?"), false)

        XCTAssertTrue(r.store.setGrant(holder, .feedQuestions, true))
        r.clock.t += 1
        r.src.rows = asking("idle")
        r.hub.sessionsDidChange()
        XCTAssertTrue(rec.waitFor("sessions.changed", 2) && rec.waitFor("sessions.state", 2))
        XCTAssertEqual(try both(rt, "host.feed.sessions()", show: shown), "ship it?:ship it?:permission")
        XCTAssertEqual(rec.of("sessions.changed").last?.contains("ship it?"), true)
        XCTAssertEqual(rec.of("sessions.state").last?.contains("ship it?"), true)
        XCTAssertEqual(r.feeds.resyncPayload(ext)?.contains("ship it?"), true)
    }

    func testQuestionsGrantedRefusedAndOutOfScope() throws {
        let r = rig()
        r.src.questionsBy = ["api": [Question(qid: "q1", text: "ship?", options: ["yes", "no"], state: "OPEN")],
                             "api-qa": [Question(qid: "q2", text: "retry?", state: "OPEN")]]
        let rt = try lua(r)
        XCTAssertEqual(try both(rt, #"host.feed.questions{ session = "api" }"#), "nil|not_granted")
        XCTAssertEqual(try both(rt, "host.feed.questions()"), "nil|not_granted")
        XCTAssertTrue(r.store.setGrant(holder, .feedQuestions, true))
        XCTAssertEqual(try both(rt, #"host.feed.questions{ session = "api" }"#,
                                show: "r.session .. ':' .. r.questions[1].qid .. ':' .. r.questions[1].options[2]"),
                       "api:q1:no")
        XCTAssertEqual(try both(rt, "host.feed.questions()", show: "#r.questions .. ':' .. r.questions[2].session"), "2:api-qa")
        XCTAssertTrue(r.store.setScope(holder, .feedQuestions, .names(["api"])))
        XCTAssertEqual(try both(rt, #"host.feed.questions{ session = "api-qa" }"#), "nil|out_of_scope")
        XCTAssertEqual(try both(rt, "host.feed.questions()", show: "#r.questions .. ':' .. r.questions[1].session"), "1:api")
    }

    func testPRsGrantedRefusedAndOutOfScope() throws {
        let r = rig()
        r.src.rows = [FeedRig.row("api", group: "work", meta: FeedRig.pr("https://github.com/example/repo/pull/1")),
                      FeedRig.row("api-qa", group: "qa", meta: FeedRig.pr("https://github.com/example/repo/pull/2"))]
        let rt = try lua(r)
        XCTAssertEqual(try both(rt, #"host.feed.prs{ session = "api" }"#), "nil|not_granted")
        XCTAssertTrue(r.store.setGrant(holder, .feedPRs, true))
        XCTAssertEqual(try both(rt, #"host.feed.prs{ session = "api" }"#, show: "r.session .. ' ' .. r.prs[1].url"),
                       "api https://github.com/example/repo/pull/1")
        XCTAssertEqual(try both(rt, "host.feed.prs()", show: "#r.prs .. ' ' .. r.prs[2].session"), "2 api-qa")
        XCTAssertTrue(r.store.setScope(holder, .feedPRs, .groups(["work"])))
        XCTAssertEqual(try both(rt, #"host.feed.prs{ session = "api-qa" }"#), "nil|out_of_scope")
        XCTAssertEqual(try both(rt, "host.feed.prs()", show: "#r.prs .. ' ' .. r.prs[1].session"), "1 api")
    }

    /// ccpool has no session, so no scope: it is granted or refused.
    func testCCPoolGrantedAndRefused() throws {
        let r = rig()
        r.src.pool = CCPoolStatus(running: true, port: 8080, current: "main",
                                  accounts: [CCPoolAccount(label: "main", state: "active")])
        let rt = try lua(r)
        XCTAssertEqual(try both(rt, "host.feed.ccpool()"), "nil|not_granted")
        XCTAssertTrue(r.store.setGrant(holder, .feedCCPool, true))
        XCTAssertEqual(try both(rt, "host.feed.ccpool()",
                                show: "tostring(r.running) .. ' ' .. tostring(r.port == 8080) .. ' ' .. r.current .. ' ' .. r.accounts[1].state"),
                       "true true main active")
        XCTAssertTrue(r.store.revoke(ext, .feedCCPool))
        XCTAssertEqual(try both(rt, "host.feed.ccpool()"), "nil|not_granted")
    }

    /// One grant opens only its own feed.
    func testEachFunctionNeedsItsOwnGrant() throws {
        let r = rig()
        let rt = try lua(r)
        XCTAssertTrue(r.store.setGrant(holder, .feedSessions, true))
        XCTAssertEqual(try both(rt, "host.feed.sessions()"), "table")
        XCTAssertEqual(try both(rt, "host.feed.questions()"), "nil|not_granted")
        XCTAssertEqual(try both(rt, "host.feed.prs()"), "nil|not_granted")
        XCTAssertEqual(try both(rt, "host.feed.ccpool()"), "nil|not_granted")
    }

    /// An extension the registry does not hold as live (off, untrusted, uninstalled) gets not_granted even with a
    /// stored grant; so does a host with no feeds.
    func testNotLiveAndNoFeedsAreNotGranted() throws {
        let r = rig()
        XCTAssertTrue(r.store.setGrant(holder, .feedSessions, true))
        XCTAssertEqual(try both(try lua(r, live: false), "host.feed.sessions()"), "nil|not_granted")
        XCTAssertEqual(try both(try lua(nil), "host.feed.sessions()"), "nil|not_granted")
    }

    /// A session that is not a string, or options that are not a table, fail in Lua before any feed is read.
    func testBadArgumentsFail() throws {
        let r = rig()
        let rt = try lua(r)
        XCTAssertTrue(r.store.setGrant(holder, .feedQuestions, true))
        XCTAssertEqual(try both(rt, "host.feed.questions{ session = 5 }"), "nil|failed")
        XCTAssertEqual(try both(rt, #"host.feed.questions("api")"#), "nil|failed")
        XCTAssertEqual(try both(rt, "host.feed.prs(7)"), "nil|failed")
    }

    /// #3607: a host in the options is refused, whatever its type and before the grant; without one, each call is as it was.
    func testAHostInTheOptionsIsUnsupported() throws {
        let r = rig()
        r.src.questionsBy = ["api": [Question(qid: "q1", text: "ship?", state: "OPEN")]]
        let rt = try lua(r)
        XCTAssertEqual(try both(rt, #"host.feed.questions{ session = "api", host = "studio" }"#), "nil|unsupported")
        r.store.grantFeeds(holder)
        for op in ["sessions", "questions", "prs"] {
            for host in [#""studio""#, #""""#, "1", "false", "{}"] {
                XCTAssertEqual(try both(rt, "host.feed.\(op){ session = \"api\", host = \(host) }"), "nil|unsupported", "\(op) \(host)")
                XCTAssertEqual(try both(rt, "host.feed.\(op){ host = \(host) }"), "nil|unsupported", "\(op) \(host)")
            }
            XCTAssertEqual(try both(rt, "host.feed.\(op){ session = \"api\", host = nil }"), "table", op)
            XCTAssertEqual(try both(rt, "host.feed.\(op)()"), "table", op)
        }
        XCTAssertEqual(try both(rt, "host.feed.sessions(5)"), "table", "it never looked at its arguments")
    }

    /// The call path itself: an op host.feed does not serve is unsupported, whatever is granted.
    func testAnUnservedOpIsUnsupported() {
        let r = rig()
        r.feeds.reconcile([.init(holder: holder, events: [])], deliver: { _, _, _ in })
        r.store.grantFeeds(holder)
        XCTAssertEqual(r.feeds.call(extensionID: ext, op: "refs.list", session: "api").error, "unsupported")
        XCTAssertEqual(r.feeds.call(extensionID: ext, op: "sessions.list", session: nil).error, nil)
    }

    /// #2660: a refusal writes the "refused" line ExtensionActions writes (ext, grant, op, session, the code as the
    /// reason): not_granted once, out_of_scope once. An answered call writes none, nor does an unsupported op or an
    /// extension that is not live.
    func testRefusedCallsWriteOneAuditLineEach() throws {
        let audit = ExtensionAuditLog(directory: tempDir("lua-feeds-audit"))
        let r = FeedRig(store: ExtensionGrantStore(defaults: scratchDefaults("lua-feeds-audit"), center: NotificationCenter()),
                        audit: audit)
        r.src.questionsBy = ["api": [Question(qid: "q1", text: "ship?", state: "OPEN")]]
        let rt = try lua(r)
        XCTAssertEqual(try both(rt, #"host.feed.questions{ session = "api" }"#), "nil|not_granted")
        XCTAssertEqual(audit.read(limit: 10).count, 1)
        let refused = try XCTUnwrap(audit.read(limit: 10).last)
        XCTAssertEqual([refused.ext, refused.grant, refused.op, refused.session, refused.outcome, refused.detail],
                       [ext, "feed.questions", "questions.list", "api", "refused", "not_granted"])

        XCTAssertTrue(r.store.setGrant(holder, .feedQuestions, true))
        XCTAssertEqual(try both(rt, #"host.feed.questions{ session = "api" }"#), "table")
        XCTAssertEqual(try both(rt, "host.feed.questions()"), "table")
        XCTAssertEqual(audit.read(limit: 10).count, 1, "an answered call writes no line")

        XCTAssertTrue(r.store.setScope(holder, .feedQuestions, .names(["docs"])))
        XCTAssertEqual(try both(rt, #"host.feed.questions{ session = "api" }"#), "nil|out_of_scope")
        XCTAssertEqual(audit.read(limit: 10).count, 2)
        let scoped = try XCTUnwrap(audit.read(limit: 10).last)
        XCTAssertEqual([scoped.ext, scoped.grant, scoped.op, scoped.session, scoped.outcome, scoped.detail],
                       [ext, "feed.questions", "questions.list", "api", "refused", "out_of_scope"])

        XCTAssertEqual(r.feeds.call(extensionID: ext, op: "refs.list", session: nil).error, "unsupported")
        XCTAssertEqual(r.feeds.call(extensionID: "com.example.gone", op: "sessions.list", session: nil).error, "not_granted")
        XCTAssertEqual(audit.read(limit: 10).count, 2, "unsupported and not live write no line")
    }

    /// #2660: a call with no session writes the line without one.
    func testANotGrantedCallWithoutASessionWritesNoSession() throws {
        let audit = ExtensionAuditLog(directory: tempDir("lua-feeds-audit-nosession"))
        let r = FeedRig(store: ExtensionGrantStore(defaults: scratchDefaults("lua-feeds-audit"), center: NotificationCenter()),
                        audit: audit)
        XCTAssertEqual(try both(try lua(r), "host.feed.ccpool()"), "nil|not_granted")
        let line = try XCTUnwrap(audit.read(limit: 10).last)
        XCTAssertEqual(audit.read(limit: 10).count, 1)
        XCTAssertTrue(line.session == nil)
        XCTAssertEqual([line.grant, line.op, line.detail], ["feed.ccpool", "ccpool.status", "not_granted"])
    }

    /// #2660 (QA q1675 n1): a Lua loop calling host.feed.sessions() without the grant writes one refused line, not one
    /// per call, so it cannot rotate the grant changes out of the log.
    func testARefusedLoopWritesOneLine() throws {
        let audit = ExtensionAuditLog(directory: tempDir("lua-feeds-audit-loop"))
        let r = FeedRig(store: ExtensionGrantStore(defaults: scratchDefaults("lua-feeds-audit"), center: NotificationCenter()),
                        audit: audit)
        let rt = try lua(r)
        XCTAssertEqual(try run(rt, "local n = 0 for i = 1, 500 do local r, e = host.feed.sessions() if e == 'not_granted' then n = n + 1 end end return tostring(n)"), "500")
        XCTAssertEqual(audit.read(limit: 600).count, 1)
        XCTAssertEqual(audit.read(limit: 600).last?.detail, "not_granted")
    }

    func testRawBindingIsHidden() throws {
        XCTAssertEqual(try run(try lua(rig()), "return tostring(__h_feed)"), "nil")
    }
}

// MARK: - the pushes through the hub

final class ExtensionLuaFeedsPushTests: XCTestCase {
    private let ext = "com.example.board"
    private var holder: GrantHolder { GrantHolder(id: ext, trusted: true, isSystem: false, requested: feedGrants) }

    private func rig() -> FeedRig {
        FeedRig(store: ExtensionGrantStore(defaults: scratchDefaults("lua-feed-push"), center: NotificationCenter()))
    }

    private func entry(_ events: Set<Event>) -> ExtensionLuaFeeds.Entry { .init(holder: holder, events: events) }

    /// Only the five feed events of a manifest's `[[contributes.events]]` subscribe.
    func testFeedEventsAreTheFiveNames() {
        let subs = ["sessions.changed", "sessions.state", "questions.changed", "prs.changed", "ccpool.changed",
                    "timer.fired", "panel.action", "ledger.changed"].map { EventSubscription(event: $0, handler: "h") }
        XCTAssertEqual(ExtensionLuaFeeds.feedEvents(subs),
                       [.sessionsChanged, .sessionsState, .questionsChanged, .prsChanged, .ccpoolChanged])
        XCTAssertEqual(ExtensionLuaFeeds.feedEvents([EventSubscription(event: "system.launch", handler: "h")]), [])
    }

    /// Each event reaches the extension's dispatch with the native payload.
    func testEachEventIsDeliveredWithTheNativePayload() throws {
        let r = rig()
        r.store.grantFeeds(holder)
        let rec = DeliverRecorder()
        r.feeds.reconcile([entry([.sessionsChanged, .sessionsState, .questionsChanged, .prsChanged, .ccpoolChanged])],
                          deliver: rec.deliver)
        let conn = try XCTUnwrap(r.feeds.connection(ext))
        XCTAssertEqual(r.hub.events(conn), [.sessionsChanged, .sessionsState, .questionsChanged, .prsChanged, .ccpoolChanged])

        r.src.rows = [FeedRig.row("api", group: "work", state: "working", meta: FeedRig.pr("https://github.com/example/repo/pull/1")),
                      FeedRig.row("api-qa", group: "qa"), FeedRig.row("docs")]
        r.hub.sessionsDidChange()
        XCTAssertTrue(["sessions.state", "prs.changed", "sessions.changed"].allSatisfy { rec.waitFor($0) })
        let changed = try XCTUnwrap(rec.of("sessions.changed").last)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: Data(changed.utf8)),
                       r.hub.feeds.sessionsList(holder), "sessions.changed carries the sessions.list shape")
        let state = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(rec.of("sessions.state").last).utf8))
        XCTAssertEqual(state["name"]?.stringValue, "api")
        XCTAssertEqual(state["from"]?.stringValue, "idle")
        XCTAssertEqual(state["to"]?.stringValue, "working")
        let prs = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(rec.of("prs.changed").last).utf8))
        XCTAssertEqual(prs["session"]?.stringValue, "api")

        r.src.questionsBy = ["api": [Question(qid: "q1", text: "ship?", state: "OPEN")]]
        r.hub.questionsDidChange("api")
        XCTAssertTrue(rec.waitFor("questions.changed"))
        let q = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(rec.of("questions.changed").last).utf8))
        XCTAssertEqual(q["session"]?.stringValue, "api")

        r.src.pool = CCPoolStatus(running: true, port: 1, accounts: [])
        r.hub.ccpoolDidChange()
        XCTAssertTrue(rec.waitFor("ccpool.changed"))
        let pool = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(rec.of("ccpool.changed").last).utf8))
        XCTAssertEqual(pool["running"], .bool(true))
        XCTAssertTrue(rec.got.allSatisfy { $0.id == ext })
    }

    /// The hub's send-time checks apply: after a revoke nothing is delivered, another held grant still is, and an
    /// extension the registry dropped (its holder gone) gets nothing even before its connection goes.
    func testNoEventAfterARevoke() {
        let r = rig()
        r.store.grantFeeds(holder)
        let rec = DeliverRecorder()
        r.feeds.reconcile([entry([.sessionsChanged, .ccpoolChanged])], deliver: rec.deliver)
        r.hub.sessionsDidChange()
        XCTAssertTrue(rec.waitFor("sessions.changed"))
        XCTAssertTrue(r.store.revoke(ext, .feedSessions))
        r.clock.t += 1
        r.hub.sessionsDidChange()
        r.hub.ccpoolDidChange()
        XCTAssertTrue(rec.waitFor("ccpool.changed"), "another grant still held")
        // In order (#2660): a sessions.changed sent before the ccpool one would have arrived first.
        XCTAssertEqual(rec.of("sessions.changed").count, 1, "revoked: dropped at send time")
    }

    /// The scope narrows a push as it narrows a pull.
    func testPushesFollowTheScope() throws {
        let r = rig()
        r.store.grantFeeds(holder)
        XCTAssertTrue(r.store.setScope(holder, .feedSessions, .names(["docs"])))
        let rec = DeliverRecorder()
        r.feeds.reconcile([entry([.sessionsChanged])], deliver: rec.deliver)
        r.hub.sessionsDidChange()
        XCTAssertTrue(rec.waitFor("sessions.changed"))
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(rec.of("sessions.changed").last).utf8))
        guard case .array(let rows)? = v["rows"] else { return XCTFail("no rows") }
        XCTAssertEqual(rows.compactMap { $0["name"]?.stringValue }, ["docs"])
    }

    /// A reconcile without the extension (disable, uninstall, untrust) unregisters its connection; one with other
    /// events re-subscribes; an extension that names no feed event gets no connection but keeps its holder.
    func testReconcileUnregistersAndResubscribes() throws {
        let r = rig()
        r.store.grantFeeds(holder)
        let rec = DeliverRecorder()
        r.feeds.reconcile([entry([.sessionsChanged])], deliver: rec.deliver)
        let first = try XCTUnwrap(r.feeds.connection(ext))
        r.feeds.reconcile([entry([.sessionsChanged])], deliver: rec.deliver)
        XCTAssertEqual(r.feeds.connection(ext), first, "unchanged: the same connection")
        r.feeds.reconcile([entry([.ccpoolChanged])], deliver: rec.deliver)
        let second = try XCTUnwrap(r.feeds.connection(ext))
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(r.hub.events(first), [], "the old connection is gone")
        XCTAssertEqual(r.hub.events(second), [.ccpoolChanged])
        r.feeds.reconcile([entry([])], deliver: rec.deliver)
        XCTAssertTrue(r.feeds.connection(ext) == nil)
        XCTAssertEqual(r.feeds.holder(ext), holder, "no feed event: still callable")
        r.feeds.reconcile([], deliver: rec.deliver)
        XCTAssertTrue(r.feeds.holder(ext) == nil)
        XCTAssertEqual(r.hub.events(second), [])
        r.hub.sessionsDidChange()
        r.hub.ccpoolDidChange()
        XCTAssertEqual(rec.got.count, 0, "unregistered: nothing delivered")
    }

    /// The hub reads a Lua connection's holder from its own lookup, never the host's: a mode (b) record of the same id
    /// does not open a Lua extension that is gone.
    func testALuaConnectionNeverFallsBackToTheHostLookup() {
        let r = rig()
        r.store.grantFeeds(holder)
        let h = holder
        r.hub.setHolderLookup { _ in h }
        let rec = DeliverRecorder()
        r.feeds.reconcile([entry([.sessionsChanged])], deliver: rec.deliver)
        r.feeds.reconcile([], deliver: rec.deliver)   // gone, but suppose the connection were still there:
        let conn = r.hub.register(record: ext, sink: ExtensionLuaFeedSink(extensionID: ext, deliver: rec.deliver),
                                  holder: { [feeds = r.feeds, id = ext] in feeds.holder(id) })
        _ = r.hub.subscribe(Request(id: "s", op: .subscribe, args: .object(["events": .array([.string("sessions.changed")])])),
                            connection: conn)
        r.hub.sessionsDidChange()
        XCTAssertEqual(rec.got.count, 0)
    }

    /// #2660: two pushes sent back to back reach the handler in the order the hub sent them, even when the first one's
    /// handler is still running as the second arrives (a push per task would let the second overtake it).
    func testTwoPushesReachTheHandlerInOrder() {
        let r = rig()
        r.store.grantFeeds(holder)
        let rec = DeliverRecorder()
        r.feeds.reconcile([entry([.sessionsChanged, .ccpoolChanged])]) { id, event, json in
            if event == "sessions.changed" { try? await Task.sleep(nanoseconds: 200_000_000) }
            rec.deliver(id, event, json)
        }
        r.hub.sessionsDidChange()
        r.hub.ccpoolDidChange()
        XCTAssertTrue(rec.waitFor("ccpool.changed"))
        XCTAssertTrue(rec.waitFor("sessions.changed"))
        XCTAssertEqual(rec.got.map(\.event), ["sessions.changed", "ccpool.changed"])
    }

    /// #2660: the lane ends when reconcile drops its connection: its task lets the handler go. One kept for an
    /// unchanged connection holds it.
    func testADroppedConnectionEndsItsLane() {
        let r = rig()
        var token: HandlerToken? = HandlerToken()
        weak var held = token
        r.feeds.reconcile([entry([.sessionsChanged])], deliver: { [token] _, _, _ in _ = token })
        token = nil
        r.feeds.reconcile([entry([.sessionsChanged])], deliver: { _, _, _ in })
        usleep(50_000)
        XCTAssertTrue(held != nil, "the live lane's task holds its handler")
        r.feeds.reconcile([], deliver: { _, _, _ in })
        let end = Date().addingTimeInterval(5)
        while held != nil, Date() < end { usleep(2_000) }
        XCTAssertTrue(held == nil, "the dropped lane's task ended")
    }

    /// #2660: what was sent before `close` is still handed on, in order; a send after it is dropped.
    func testALaneDeliversWhatCameBeforeCloseAndNothingAfter() {
        let rec = DeliverRecorder()
        let lane = ExtensionLuaFeedLane(extensionID: ext) { id, event, json in rec.deliver(id, event, json) }
        lane.send("a", "1")
        lane.send("b", "2")
        lane.close()
        lane.send("c", "3")
        XCTAssertTrue(rec.waitFor("b"))
        usleep(100_000)
        XCTAssertEqual(rec.got.map(\.event), ["a", "b"])
        XCTAssertTrue(rec.got.allSatisfy { $0.id == ext })
    }

    /// #2660 (QA q1675 n3): with the handler busy, the lane keeps the newest `bufferLimit` waiting pushes and drops the
    /// oldest; what it keeps reaches the handler in the order sent.
    func testALaneKeepsTheNewest256AndHandsThemOnInOrder() {
        XCTAssertEqual(ExtensionLuaFeedLane.bufferLimit, 256)
        let rec = DeliverRecorder(), gate = LaneGate()
        defer { gate.release() }
        let lane = ExtensionLuaFeedLane(extensionID: ext, handler: { id, event, json in
            rec.deliver(id, event, json)
            if event == "p0" { await gate.wait() }
        }, dropLog: { _, _ in })
        lane.send("p0", "0")
        XCTAssertTrue(rec.waitFor("p0"), "the lane's task holds p0: nothing is waiting")
        for i in 1...300 { lane.send("p\(i)", "\(i)") }
        gate.release()
        XCTAssertTrue(rec.waitFor("p300"))
        usleep(50_000)
        XCTAssertEqual(rec.got.map(\.event), ["p0"] + (45...300).map { "p\($0)" })
        lane.close()
    }

    /// #2660: drops log at most once per minute per lane, each line with the count since the last; a push that fits
    /// logs nothing.
    func testDropsLogOncePerMinuteWithTheCount() {
        let clock = FeedClock(), rec = DeliverRecorder(), gate = LaneGate(), logs = DropLogRecorder()
        defer { gate.release() }
        let lane = ExtensionLuaFeedLane(extensionID: ext, handler: { id, event, json in
            rec.deliver(id, event, json)
            if event == "p0" { await gate.wait() }
        }, now: { Date(timeIntervalSince1970: clock.t) }, dropLog: logs.record)
        lane.send("p0", "0")
        XCTAssertTrue(rec.waitFor("p0"))
        for i in 1...ExtensionLuaFeedLane.bufferLimit { lane.send("p\(i)", "") }
        XCTAssertTrue(logs.got.isEmpty, "a full buffer drops nothing yet")
        for _ in 0..<3 { lane.send("x", "") }
        XCTAssertEqual(logs.got.map(\.n), [1], "the first drop logs at once; the next two are counted")
        clock.t += 59
        lane.send("x", "")
        XCTAssertEqual(logs.got.count, 1)
        clock.t += 1
        lane.send("x", "")
        XCTAssertEqual(logs.got.map(\.n), [1, 4])
        XCTAssertTrue(logs.got.allSatisfy { $0.id == ext })
        lane.close()
    }

    /// #2661 (QA q1677 r1): the first drop queues one sessions.changed resync after every push waiting then; the drops
    /// that follow while it waits queue none; once the handler took it, the next burst gets its own.
    func testADropResyncsOnceAfterTheBacklog() {
        let rec = DeliverRecorder(), gate = LaneGate(), gate2 = LaneGate(), resyncs = ResyncSource()
        defer { gate.release(); gate2.release() }
        let lane = ExtensionLuaFeedLane(extensionID: ext, handler: { id, event, json in
            rec.deliver(id, event, json)
            if event == "p0" { await gate.wait() }
            if event == "q0" { await gate2.wait() }
        }, dropLog: { _, _ in }, resync: resyncs.next)
        lane.send("p0", "0")
        XCTAssertTrue(rec.waitFor("p0"), "the lane's task holds p0: nothing is waiting")
        for i in 1...300 { lane.send("p\(i)", "\(i)") }
        XCTAssertEqual(resyncs.calls, 1, "one resync for the burst, not one per drop")
        gate.release()
        XCTAssertTrue(rec.waitFor("p300"))
        usleep(50_000)
        // p257 dropped p1 and queued the resync, which dropped p2; p258...p300 dropped p3...p45 and wait after it.
        XCTAssertEqual(rec.got.map(\.event),
                       ["p0"] + (46...257).map { "p\($0)" } + ["sessions.changed"] + (258...300).map { "p\($0)" })
        XCTAssertEqual(rec.of("sessions.changed"), ["R1"])

        lane.send("q0", "")
        XCTAssertTrue(rec.waitFor("q0"))
        for i in 1...(ExtensionLuaFeedLane.bufferLimit + 1) { lane.send("q\(i)", "") }
        gate2.release()
        XCTAssertTrue(rec.waitFor("sessions.changed", 2), "a later burst resyncs again")
        XCTAssertEqual(resyncs.calls, 2)
        XCTAssertEqual(rec.of("sessions.changed").last, "R2")
        XCTAssertTrue(rec.got.allSatisfy { $0.id == ext })
        lane.close()
    }

    /// #2661: a resync that is itself dropped (the handler still behind) is built again and queued at the end; its
    /// drop is not counted as a push dropped.
    func testADroppedResyncIsQueuedAgainAndNotCounted() {
        let clock = FeedClock(), rec = DeliverRecorder(), gate = LaneGate(), logs = DropLogRecorder()
        let resyncs = ResyncSource()
        defer { gate.release() }
        let lane = ExtensionLuaFeedLane(extensionID: ext, handler: { id, event, json in
            rec.deliver(id, event, json)
            if event == "p0" { await gate.wait() }
        }, now: { Date(timeIntervalSince1970: clock.t) }, dropLog: logs.record, resync: resyncs.next)
        lane.send("p0", "0")
        XCTAssertTrue(rec.waitFor("p0"))
        // p257 queues R1 (p1, p2 dropped); p258...p512 drop p3...p257; p513 drops R1, and R2 queued drops p258.
        for i in 1...513 { lane.send("p\(i)", "") }
        XCTAssertEqual(resyncs.calls, 2)
        clock.t += ExtensionLuaFeedLane.dropLogInterval
        lane.send("x", "")   // drops p259 and flushes the count
        XCTAssertEqual(logs.got.map(\.n).reduce(0, +), 259, "p1...p259: the pushes dropped, not R1")
        gate.release()
        XCTAssertTrue(rec.waitFor("x"))
        usleep(50_000)
        XCTAssertEqual(rec.got.map(\.event), ["p0"] + (260...513).map { "p\($0)" } + ["sessions.changed", "x"])
        XCTAssertEqual(rec.of("sessions.changed"), ["R2"])
        lane.close()
    }

    /// #2661: when no resync payload is built (nil), nothing is queued and the next drop asks again.
    func testAResyncNotBuiltIsAskedForAgain() {
        let rec = DeliverRecorder(), gate = LaneGate(), resyncs = ResyncSource(nils: [1])
        defer { gate.release() }
        let lane = ExtensionLuaFeedLane(extensionID: ext, handler: { id, event, json in
            rec.deliver(id, event, json)
            if event == "p0" { await gate.wait() }
        }, dropLog: { _, _ in }, resync: resyncs.next)
        lane.send("p0", "0")
        XCTAssertTrue(rec.waitFor("p0"))
        for i in 1...(ExtensionLuaFeedLane.bufferLimit + 2) { lane.send("p\(i)", "") }
        XCTAssertEqual(resyncs.calls, 2)
        gate.release()
        XCTAssertTrue(rec.waitFor("sessions.changed"))
        usleep(50_000)
        // p257 dropped p1 (no resync built); p258 dropped p2 and queued R2, which dropped p3.
        XCTAssertEqual(rec.got.map(\.event), ["p0"] + (4...258).map { "p\($0)" } + ["sessions.changed"])
        XCTAssertEqual(rec.of("sessions.changed"), ["R2"])
        lane.close()
    }

    /// #2661: floods `events`' connection with ccpool.changed while its handler holds the first push, then lets it go;
    /// what the handler got.
    private func flood(_ r: FeedRig, _ events: Set<Event>) -> DeliverRecorder {
        let rec = DeliverRecorder(), gate = LaneGate()
        defer { gate.release() }
        r.src.pool = CCPoolStatus(running: true, port: 1, accounts: [])
        r.feeds.reconcile([entry(events)]) { id, event, json in
            rec.deliver(id, event, json)
            if rec.got.count == 1 { await gate.wait() }
        }
        for _ in 0...ExtensionLuaFeedLane.bufferLimit + 10 {
            r.clock.t += ExtensionFeedHub.ccpoolInterval
            r.hub.ccpoolDidChange()
        }
        gate.release()
        _ = rec.waitFor("ccpool.changed", ExtensionLuaFeedLane.bufferLimit)
        usleep(100_000)
        return rec
    }

    /// #2661: through reconcile, a lane that drops resyncs with the extension's current sessions.list as the hub
    /// builds it: only the rows its scope covers, as they are when the drop happened.
    func testAFloodedLaneResyncsWithTheScopedRowsNow() throws {
        let r = rig()
        r.store.grantFeeds(holder)
        XCTAssertTrue(r.store.setScope(holder, .feedSessions, .names(["docs"])))
        defer { r.feeds.reconcile([], deliver: { _, _, _ in }) }
        r.src.rows = [FeedRig.row("api", group: "work"), FeedRig.row("docs", state: "working")]
        let rec = flood(r, [.sessionsChanged, .ccpoolChanged])
        XCTAssertEqual(rec.of("sessions.changed").count, 1, "one resync for the flood")
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(try XCTUnwrap(rec.of("sessions.changed").last).utf8))
        XCTAssertEqual(v, r.hub.feeds.sessionsList(holder), "the sessions.changed shape, scoped")
        guard case .array(let rows)? = v["rows"] else { return XCTFail("no rows") }
        XCTAssertEqual(rows.compactMap { $0["name"]?.stringValue }, ["docs"], "only what the scope covers")
        XCTAssertEqual(rows.first?["state"]?.stringValue, "working", "the rows as they are now")
        XCTAssertTrue(rec.got.allSatisfy { $0.id == ext })
    }

    /// #2661: no resync for an extension that does not subscribe to sessions.changed, nor for one without the
    /// feed.sessions grant (the hub would send it no sessions.changed either).
    func testNoResyncWithoutTheEventOrTheGrant() {
        let unsubscribed = rig()
        unsubscribed.store.grantFeeds(holder)
        defer { unsubscribed.feeds.reconcile([], deliver: { _, _, _ in }) }
        let a = flood(unsubscribed, [.ccpoolChanged])
        XCTAssertGreaterThanOrEqual(a.of("ccpool.changed").count, ExtensionLuaFeedLane.bufferLimit, "the flood arrived")
        XCTAssertEqual(a.of("sessions.changed").count, 0, "not subscribed")

        let ungranted = rig()
        XCTAssertTrue(ungranted.store.setGrant(holder, .feedCCPool, true))
        defer { ungranted.feeds.reconcile([], deliver: { _, _, _ in }) }
        let b = flood(ungranted, [.sessionsChanged, .ccpoolChanged])
        XCTAssertGreaterThanOrEqual(b.of("ccpool.changed").count, ExtensionLuaFeedLane.bufferLimit, "the flood arrived")
        XCTAssertEqual(b.of("sessions.changed").count, 0, "feed.sessions not held")
    }

    /// The sink drops bytes that are not a push.
    func testTheSinkDropsWhatIsNotAPush() throws {
        let rec = DeliverRecorder()
        let sink = ExtensionLuaFeedSink(extensionID: ext, deliver: rec.deliver)
        sink.push(Data("not json".utf8))
        sink.push(try Envelope.request(Request(id: "x", op: .sessionsList)).encoded())
        XCTAssertEqual(rec.got.count, 0)
        sink.push(try Envelope.push(Push(event: .ccpoolChanged, seq: 1, data: .object(["running": .bool(false)]))).encoded())
        XCTAssertEqual(rec.got.last?.event, "ccpool.changed")
        XCTAssertEqual(rec.got.last?.json, #"{"running":false}"#)
    }
}

// MARK: - the registry: a Lua handler gets the event, and disable unregisters

@MainActor
final class ExtensionLuaFeedsRegistryTests: XCTestCase {
    private let ext = "com.example.board"

    private static let manifestEvents = """
    [[contributes.events]]
    event = "sessions.changed"
    handler = "on_sessions"
    """

    private static let lua = """
    function on_sessions(p)
        local e = host.json.decode(p)
        local t = {}
        for _, r in ipairs(e.rows) do t[#t + 1] = r.name end
        host.notify("sessions " .. table.concat(t, ","), "")
    end
    function probe() local r, err = host.feed.sessions(); return r and tostring(#r.rows) or err end
    """

    private func registry(_ services: FeedServices) throws -> ExtensionRegistry {
        let root = tempDir("lua-feeds-registry")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("user/\(ext)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        [extension]
        id = "\(ext)"
        name = "fixture"
        title = "Fixture"
        description = "lua feeds fixture"
        version = "1.0.0"
        author = "tester"
        grants = ["feed.sessions"]

        [extension.host]
        min_version = "2.0.0"
        api_level = 1

        [extension.entry]
        main = "init.lua"

        \(Self.manifestEvents)
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try Self.lua.write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        let defaults = scratchDefaults("lua-feeds-registry")
        defaults.set([ext], forKey: "trustedExtensionIDs")
        let reg = ExtensionRegistry(systemDir: root.appendingPathComponent("system", isDirectory: true),
                                    userDir: root.appendingPathComponent("user", isDirectory: true),
                                    hostVersion: "2.0.0", defaults: defaults, services: services)
        reg.discover()
        XCTAssertNotNil(reg.record(id: ext), "fixture not discovered")
        return reg
    }

    private func rig() -> FeedRig {
        FeedRig(store: ExtensionGrantStore(defaults: scratchDefaults("lua-feeds-registry-grants"), center: NotificationCenter()))
    }

    /// Load registers the live extension with its manifest's holder; a sessions.changed reaches its Lua handler with
    /// the sessions.list payload, and host.feed.sessions() answers on the same VM.
    func testAnEventIsDeliveredToTheHandler() async throws {
        let r = rig()
        let services = FeedServices(r.feeds)
        let reg = try registry(services)
        let holder = try XCTUnwrap(reg.record(id: ext)?.grantHolder)
        XCTAssertEqual(r.feeds.holder(ext), holder)
        let conn = try XCTUnwrap(r.feeds.connection(ext), "load registers")
        XCTAssertEqual(r.hub.events(conn), [.sessionsChanged])
        XCTAssertTrue(r.store.setGrant(holder, .feedSessions, true))
        let got = expectation(description: "handler ran")
        services.expect("sessions api,api-qa,docs", got)
        r.hub.sessionsDidChange()
        await fulfillment(of: [got], timeout: 10)
        XCTAssertEqual(services.titles, ["sessions api,api-qa,docs"])
        XCTAssertEqual(reg.callExtensionString(extensionID: ext, function: "probe", arg: ""), "3")
    }

    /// #2658: one record, one grant set: with an added app of the same id, the feeds hold the union (the app's grants
    /// too), taken when the identities change; removing the app goes back to the Lua half's own.
    func testTheFeedsHoldTheUnionWithAnAddedApp() throws {
        let r = rig()
        let reg = try registry(FeedServices(r.feeds))
        let native = ModeBNativeManifest(title: "App", grantNames: ["feed.prs"], apiLevel: 2, minProsper: nil, trusted: true)
        reg.modeBIdentities.set(ModeBIdentity(appBundleID: "io.example.Board", route: .sideLoad, teamID: "ABCDE12345",
                                              native: native), for: ext)
        reg.identitiesChanged()
        XCTAssertEqual(r.feeds.holder(ext)?.requested, [.feedSessions, .feedPRs])
        reg.modeBIdentities.set(nil, for: ext)
        reg.identitiesChanged()
        XCTAssertEqual(r.feeds.holder(ext)?.requested, [.feedSessions])
    }

    /// Disable unregisters (the hub drops the connection, the holder goes, so a push and a call find nothing);
    /// enable registers again. Untrust unregisters too.
    func testDisableAndUntrustUnregister() throws {
        let r = rig()
        let reg = try registry(FeedServices(r.feeds))
        let first = try XCTUnwrap(r.feeds.connection(ext))
        try reg.setEnabled(false, id: ext)
        XCTAssertTrue(r.feeds.connection(ext) == nil, "disable unregisters")
        XCTAssertTrue(r.feeds.holder(ext) == nil)
        XCTAssertEqual(r.hub.events(first), [])
        try reg.setEnabled(true, id: ext)
        let again = try XCTUnwrap(r.feeds.connection(ext), "enable registers again")
        XCTAssertEqual(r.hub.events(again), [.sessionsChanged])
        try reg.untrust(id: ext)
        XCTAssertTrue(r.feeds.connection(ext) == nil, "untrust unregisters")
        XCTAssertEqual(r.hub.events(again), [])
    }
}
