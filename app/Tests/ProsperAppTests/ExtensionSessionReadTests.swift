@testable import ProsperExtensions
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool
@testable import ProsperDCH

/// #2671 (Atrium port GAP-6): sessions.read {name, recent} over fake sessions and a fake read: recent clamped to
/// 1...500 (bad args failed), the 64 KiB cut keeping the newest bytes on a UTF-8 lead byte, not_found for a name not
/// live on this Mac, the terminal.read scope (out_of_scope) and grant (not_granted). No dch, no XPC, no real home.
final class ExtensionSessionReadTests: XCTestCase {
    private let ext = "com.example.reader"

    // MARK: fakes

    private struct FakeSessions: ExtensionTerminalSessions {
        let live: [String: ExtensionTerminalTarget]
        func session(named name: String) async -> ExtensionTerminalTarget? { live[name] }
    }

    /// The read seam: what it was asked (session, recent), and the bytes it answers (nil: dch did not answer).
    private final class FakeRead: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [(name: String, recent: Int)] = []
        private var _out: Data? = Data("line 1\nline 2\n".utf8)
        var asked: [(name: String, recent: Int)] { lock.withLock { _asked } }
        var out: Data? { get { lock.withLock { _out } } set { lock.withLock { _out = newValue } } }
        func read(_ key: AgentSessionKey, _ recent: Int) -> Data? {
            lock.withLock {
                _asked.append((key.name, recent))
                return _out
            }
        }
    }

    private final class NoSources: ExtensionFeedSources, @unchecked Sendable {
        func sessionRows() -> [JSONValue] { [] }
        func questions() -> [String: [Question]] { [:] }
        func poolStatus() -> CCPoolStatus? { nil }
    }

    private struct Rig {
        let reads: ExtensionSessionRead
        let fake: FakeRead
        let store: ExtensionGrantStore
        let audit: ExtensionAuditLog
        let holder: GrantHolder
    }

    private static func target(_ name: String, dir: String = "/Users/example/.dch", groups: [String] = []) -> ExtensionTerminalTarget {
        ExtensionTerminalTarget(key: AgentSessionKey(dir: dir, name: name), subject: GrantSession(name: name, groups: groups))
    }

    private func rig(grant: Bool = true) -> Rig {
        let store = ExtensionGrantStore(defaults: scratchDefaults("session-read"), center: NotificationCenter())
        let audit = ExtensionAuditLog(directory: tempDir("session-read-audit"))
        let fake = FakeRead()
        let sessions = FakeSessions(live: [
            "api": Self.target("api", groups: ["work"]),
            "api-qa": Self.target("api-qa", groups: ["qa"]),
            "api-remote": Self.target("api-remote", dir: "@other-mac"),
        ])
        let reads = ExtensionSessionRead(grants: store, audit: audit, sessions: sessions, read: { key, recent in fake.read(key, recent) })
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.terminalRead])
        if grant { XCTAssertTrue(store.setGrant(h, .terminalRead, true)) }
        return Rig(reads: reads, fake: fake, store: store, audit: audit, holder: h)
    }

    private func request(_ args: [String: JSONValue]) -> Request { Request(id: "1", op: .sessionsRead, args: .object(args)) }

    private func ask(_ r: Rig, _ name: String = "api", recent: JSONValue? = .int(50)) async -> Reply.Outcome {
        var a: [String: JSONValue] = ["name": .string(name)]
        if let recent { a["recent"] = recent }
        return await r.reads.serve(request(a), r.holder)
    }

    private func code(_ o: Reply.Outcome) -> ErrorCode? {
        if case .failure(let e) = o { return e.code }
        return nil
    }

    private func value(_ o: Reply.Outcome) -> JSONValue? {
        if case .success(let v) = o { return v }
        return nil
    }

    // MARK: arguments

    /// recent below 1 reads 1, above 500 reads 500, in range as asked; a recent that is not a whole number, a missing
    /// one, and a missing or empty name answer failed with the one message and read nothing.
    func testRecentIsClampedToOneTo500AndBadArgumentsFail() async {
        let r = rig()
        for (given, read) in [(0, 1), (-7, 1), (1, 1), (200, 200), (500, 500), (501, 500), (100_000, 500)] {
            let out = await ask(r, recent: .int(given))
            XCTAssertTrue(value(out) != nil, "\(given)")
            XCTAssertEqual(r.fake.asked.last?.recent, read, "recent \(given) reads \(read)")
        }
        let before = r.fake.asked.count
        for bad in [JSONValue.double(2.5), .string("50"), .null, .bool(true)] {
            let out = await ask(r, recent: bad)
            XCTAssertEqual(code(out), .failed, "\(bad)")
            if case .failure(let e) = out { XCTAssertEqual(e.message, ExtensionSessionRead.argsMessage) }
        }
        let missing = await ask(r, recent: nil)
        XCTAssertEqual(code(missing), .failed)
        let noName = await r.reads.serve(request(["recent": .int(5)]), r.holder)
        XCTAssertEqual(code(noName), .failed)
        let empty = await ask(r, "", recent: .int(5))
        XCTAssertEqual(code(empty), .failed)
        XCTAssertEqual(r.fake.asked.count, before, "a bad argument reads nothing")
    }

    // MARK: the result

    /// The reply is {name, text, truncated}; past 64 KiB the start is cut and the newest bytes kept; a dch that did not
    /// answer is failed (not a refusal).
    func testTheTextIsCutTo64KiBFromTheStartKeepingTheNewest() async {
        let r = rig()
        let small = await ask(r)
        XCTAssertEqual(value(small), .object(["name": .string("api"), "text": .string("line 1\nline 2\n"), "truncated": .bool(false)]))
        let big = String(repeating: "old line\n", count: 10_000) + "NEWEST"
        r.fake.out = Data(big.utf8)
        let cut = await ask(r)
        let text = value(cut)?["text"]?.stringValue ?? ""
        XCTAssertEqual(text.utf8.count, ExtensionSessionRead.maxBytes)
        XCTAssertTrue(text.hasSuffix("NEWEST"), "the newest bytes are kept")
        XCTAssertEqual(value(cut)?["truncated"], .bool(true))
        r.fake.out = Data(String(repeating: "x", count: ExtensionSessionRead.maxBytes).utf8)
        let exact = await ask(r)
        XCTAssertEqual(value(exact)?["truncated"], .bool(false), "exactly 64 KiB is not cut")
        r.fake.out = nil
        let unread = await ask(r)
        XCTAssertEqual(code(unread), .failed)
        XCTAssertTrue(r.audit.read(ext: ext, limit: 100).filter { $0.outcome == "refused" }.isEmpty, "a failed read is no refusal")
    }

    /// The cut starts on a UTF-8 lead byte: a character the byte cut would split is left out whole.
    func testTheCutNeverStartsInsideACharacter() {
        let two = Data("aéé".utf8)   // 61 C3 A9 C3 A9
        XCTAssertEqual(ExtensionSessionRead.tail(two, limit: 3).text, "é")
        XCTAssertEqual(ExtensionSessionRead.tail(two, limit: 4).text, "éé")
        XCTAssertEqual(ExtensionSessionRead.tail(two, limit: 4).truncated, true)
        XCTAssertEqual(ExtensionSessionRead.tail(two, limit: 5).truncated, false)
        let emoji = Data("ab😀".utf8)   // a 4-byte character last
        XCTAssertEqual(ExtensionSessionRead.tail(emoji, limit: 4).text, "😀")
        XCTAssertEqual(ExtensionSessionRead.tail(emoji, limit: 5).text, "b😀")
        XCTAssertEqual(ExtensionSessionRead.tail(emoji, limit: 3).text, "", "all of it inside the one character: empty")
    }

    // MARK: refusals

    /// An unknown name and another Mac's session are not_found, before the scope, and read nothing.
    func testANameNotLiveOnThisMacIsNotFound() async {
        let r = rig()
        for name in ["nope", "api-remote"] {
            let out = await ask(r, name)
            XCTAssertEqual(code(out), .notFound, name)
        }
        XCTAssertTrue(r.fake.asked.isEmpty)
        XCTAssertEqual(r.audit.read(ext: ext, limit: 100).filter { $0.outcome == "refused" }.first?.detail, "not_found", "a refusal writes its line (a second one inside the window is counted, #2660)")
    }

    /// terminal.read's scope: a session outside it is out_of_scope and not read; inside it (names or groups) reads; a
    /// system extension reads any.
    func testASessionOutsideTheTerminalReadScopeIsOutOfScope() async {
        let r = rig()
        XCTAssertTrue(r.store.setScope(r.holder, .terminalRead, .names(["api-qa"])))
        let out = await ask(r, "api")
        XCTAssertEqual(code(out), .outOfScope)
        XCTAssertTrue(r.fake.asked.isEmpty, "nothing read outside the scope")
        let inside = await ask(r, "api-qa")
        XCTAssertEqual(value(inside)?["name"]?.stringValue, "api-qa")
        XCTAssertTrue(r.store.setScope(r.holder, .terminalRead, .groups(["work"])))
        let grouped = await ask(r, "api")
        XCTAssertTrue(value(grouped) != nil)
        let qa = await ask(r, "api-qa")
        XCTAssertEqual(code(qa), .outOfScope)
        let system = GrantHolder(id: "com.example.system", trusted: true, isSystem: true, requested: [.terminalRead])
        let any = await r.reads.serve(request(["name": .string("api-qa"), "recent": .int(5)]), system)
        XCTAssertTrue(value(any) != nil)
    }

    /// Through the dispatch, without terminal.read the op is not_granted and nothing is read; with it, it is served.
    func testWithoutTerminalReadTheReadIsNotGranted() async {
        let r = rig(grant: false)
        let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: NoSources(), grants: r.store))
        var d = ExtensionXPCDispatch.feeds(grants: r.store, audit: nil, hub: hub)
        d.handlers.merge(r.reads.handlers()) { first, _ in first }
        let req = request(["name": .string("api"), "recent": .int(10)])
        let refused = await d.outcome(req, holder: r.holder)
        XCTAssertEqual(code(refused), .notGranted)
        XCTAssertTrue(r.fake.asked.isEmpty)
        XCTAssertTrue(r.store.setGrant(r.holder, .terminalRead, true))
        let served = await d.outcome(req, holder: r.holder)
        XCTAssertEqual(value(served)?["name"]?.stringValue, "api")
        XCTAssertEqual(r.fake.asked.last?.recent, 10)
    }

    // MARK: one read in flight per extension

    /// A read seam that holds each call open until `finish` answers it; `started` counts calls that reached it.
    private final class HeldRead: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Data?, Never>] = []
        private var _started = 0
        var started: Int { lock.withLock { _started } }
        func read(_ key: AgentSessionKey, _ recent: Int) async -> Data? {
            await withCheckedContinuation { c in lock.withLock { _started += 1; waiting.append(c) } }
        }
        /// Answers the oldest held call.
        func finish(_ out: Data?) {
            let c: CheckedContinuation<Data?, Never>? = lock.withLock { waiting.isEmpty ? nil : waiting.removeFirst() }
            c?.resume(returning: out)
        }
        func waitStarted(_ n: Int, within seconds: TimeInterval = 5) async {
            let deadline = Date().addingTimeInterval(seconds)
            while started < n, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        }
    }

    /// One sessions.read {name, recent 50} served in its own task (only Sendable values cross into it).
    private static func serving(_ reads: ExtensionSessionRead, _ holder: GrantHolder, _ name: String) -> Task<Reply.Outcome, Never> {
        let req = Request(id: "1", op: .sessionsRead, args: .object(["name": .string(name), "recent": .int(50)]))
        return Task { await reads.serve(req, holder) }
    }

    private func heldRig() -> (Rig, HeldRead) {
        let base = rig()
        let held = HeldRead()
        let sessions = FakeSessions(live: ["api": Self.target("api", groups: ["work"]), "api-qa": Self.target("api-qa", groups: ["qa"]),
                                           "api-remote": Self.target("api-remote", dir: "@other-mac")])
        let reads = ExtensionSessionRead(grants: base.store, audit: base.audit, sessions: sessions,
                                         read: { key, recent in await held.read(key, recent) })
        return (Rig(reads: reads, fake: base.fake, store: base.store, audit: base.audit, holder: base.holder), held)
    }

    /// A second read while the first is held is rate_limited (audited); once the first returns data, or returns nil
    /// (failed), a new read is served.
    func testASecondReadWhileOneIsInFlightIsRateLimited() async {
        let (r, held) = heldRig()
        let first = Self.serving(r.reads, r.holder, "api")
        await held.waitStarted(1)
        XCTAssertEqual(held.started, 1)
        // The checks come before the slot: while the first is held, a refused call keeps its own answer.
        let missing = await ask(r, "nope")
        XCTAssertEqual(code(missing), .notFound)
        XCTAssertTrue(r.store.setScope(r.holder, .terminalRead, .names(["api"])))
        let scoped = await ask(r, "api-qa")
        XCTAssertEqual(code(scoped), .outOfScope, "out_of_scope is answered before the slot")
        XCTAssertTrue(r.store.setScope(r.holder, .terminalRead, .all))
        // Under a mutant with no limit the second call reaches the held read: bound it so the row fails, not hangs.
        let secondTask = Self.serving(r.reads, r.holder, "api-qa")
        await held.waitStarted(2, within: 1)
        if held.started >= 2 { held.finish(Data("x".utf8)); held.finish(nil) }
        let second = await secondTask.value
        XCTAssertEqual(code(second), .rateLimited)
        if case .failure(let e) = second { XCTAssertEqual(e.message, ExtensionSessionRead.busyMessage) }
        XCTAssertEqual(held.started, 1, "the refused call reads nothing")
        XCTAssertEqual(r.audit.read(ext: ext, limit: 100).filter { $0.outcome == "refused" }.map(\.detail).contains("rate_limited"), true)
        held.finish(Data("x".utf8))
        let firstOut = await first.value
        XCTAssertTrue(value(firstOut) != nil)

        let third = Self.serving(r.reads, r.holder, "api")
        await held.waitStarted(2)
        XCTAssertEqual(held.started, 2, "after a read with data, a new one runs")
        held.finish(nil)
        let thirdOut = await third.value
        XCTAssertEqual(code(thirdOut), .failed)

        let fourth = Self.serving(r.reads, r.holder, "api")
        await held.waitStarted(3)
        XCTAssertEqual(held.started, 3, "after a failed read, a new one runs")
        held.finish(Data("y".utf8))
        let fourthOut = await fourth.value
        XCTAssertTrue(value(fourthOut) != nil)
    }

    /// Two extensions each hold their own slot: both read at once.
    func testTwoExtensionsCanEachReadAtOnce() async {
        let (r, held) = heldRig()
        let other = GrantHolder(id: "com.example.other", trusted: true, isSystem: false, requested: [.terminalRead])
        XCTAssertTrue(r.store.setGrant(other, .terminalRead, true))
        let first = Self.serving(r.reads, r.holder, "api")
        await held.waitStarted(1)
        let second = Self.serving(r.reads, other, "api")
        await held.waitStarted(2)
        XCTAssertEqual(held.started, 2, "another extension's read is not held up")
        held.finish(Data("a".utf8))
        held.finish(Data("b".utf8))
        let a = await first.value
        let b = await second.value
        XCTAssertTrue(value(a) != nil)
        XCTAssertTrue(value(b) != nil)
    }

    /// A refused call (bad args, not_found, out_of_scope) never takes the slot: the next good read runs.
    func testARefusedCallNeverTakesTheSlot() async {
        let (r, held) = heldRig()
        XCTAssertTrue(r.store.setScope(r.holder, .terminalRead, .names(["api"])))
        let bad = await ask(r, recent: .string("x"))
        XCTAssertEqual(code(bad), .failed)
        let missing = await ask(r, "nope")
        XCTAssertEqual(code(missing), .notFound)
        let outside = await ask(r, "api-qa")
        XCTAssertEqual(code(outside), .outOfScope)
        XCTAssertEqual(held.started, 0)
        let good = Self.serving(r.reads, r.holder, "api")
        await held.waitStarted(1)
        XCTAssertEqual(held.started, 1, "no refusal left the slot taken")
        held.finish(Data("z".utf8))
        let out = await good.value
        XCTAssertTrue(value(out) != nil)
    }

    // MARK: wiring (XPC glue and the live read, which no row runs)

    /// The app host serves sessions.read and feeds refs.changed from the reads that already happen; the live read is
    /// ControlSessionsRead's bounded `dch --read` with `--recent N`; X-ray's Refs read offers each live session's refs.
    func testTheHostWiresTheReadAndTheRefsListener() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp")
        let xpc = try String(contentsOf: src.appendingPathComponent("Extensions/ExtensionXPCService.swift"), encoding: .utf8)
        XCTAssertTrue(xpc.contains("dispatch.handlers.merge(reads.handlers())"))
        XCTAssertTrue(xpc.contains("ExtensionFeedXrayRefs.shared.setListener { [weak hub] session, refs in hub?.refsDidChange(session, refs) }"))
        let mine = try String(contentsOf: src.appendingPathComponent("Extensions/ExtensionSessionRead.swift"), encoding: .utf8)
        XCTAssertTrue(mine.contains(#"ControlSessionsRead.boundedRead(key, extra: ["--recent", String(recent)]"#))
        let panel = try String(contentsOf: src.appendingPathComponent("AgentWindow/XrayPanel.swift"), encoding: .utf8)
        XCTAssertTrue(panel.contains("if refs != oldValue, let r = refs, !target.record, target.host == nil { ExtensionFeedXrayRefs.shared.record(target.name, r) }"))
    }
}
