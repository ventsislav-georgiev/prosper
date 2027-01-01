@testable import ProsperExtensions
import Foundation
import ProsperControl
import ProsperExtensionKit
import XCTest
@testable import ProsperApp
import ProsperEngineKernel
@testable import ProsperDCH

/// #2629: questions.answer behind act.answer (docs/extension-api-v2.md sections 4 and 6), through the dispatch with a
/// fake sink (no dch, no X-ray panel), an offscreen first-use strip model (never shown in a window) and a tempDir() audit
/// log; and X-ray's answer route with a fake runner.
@MainActor
final class ExtensionActionsTests: XCTestCase {
    private let ext = "com.example.board"
    private nonisolated static let fixed = Date(timeIntervalSince1970: 1_800_000_000)   // read from the Sendable now closure

    /// The app side the handler reaches: the live sessions, the Open qids, and the answers it was asked to run.
    final class FakeSinks: ExtensionActionSinks, @unchecked Sendable {
        private let lock = NSLock()
        private var _answers: [(session: String, qid: String, text: String)] = []
        var groups: [String: [String]] = ["api": ["web"], "api-qa": []]
        var open: Set<String> = ["api/OQ-7", "api-qa/OQ-8"]
        var result: ExtensionAnswerResult = .delivered

        var answers: [(session: String, qid: String, text: String)] { lock.withLock { _answers } }

        func session(named name: String) async -> GrantSession? {
            lock.withLock { groups[name].map { GrantSession(name: name, groups: $0) } }
        }
        func isOpen(session: String, qid: String) async -> Bool { lock.withLock { open.contains("\(session)/\(qid)") } }
        func answer(session: String, qid: String, text: String) async -> ExtensionAnswerResult {
            if Task.isCancelled { return .failed("cancelled while running") }   // a real dch would be SIGTERMed
            return lock.withLock {
                _answers.append((session, qid, text))
                return result
            }
        }

        // #2629 3b
        struct Start: Equatable { let name, cwd, harness: String; let group: String? }
        private var _starts: [Start] = []
        private var _stops: [String] = []
        var startResult: ExtensionSessionResult?
        var stopResult: ExtensionSessionResult = .done("")
        var starts: [Start] { lock.withLock { _starts } }
        var stops: [String] { lock.withLock { _stops } }

        func start(name: String, cwd: String, harness: String, group: String?) async -> ExtensionSessionResult {
            lock.withLock {
                _starts.append(Start(name: name, cwd: cwd, harness: harness, group: group))
                return startResult ?? .done(name)
            }
        }
        func stop(name: String) async -> ExtensionSessionResult {
            lock.withLock {
                _stops.append(name)
                if case .done = stopResult { return .done(name) }
                return stopResult
            }
        }

        // #2670: the ended sessions of this host (name: groups) and the revives asked for
        var endedGroups: [String: [String]] = ["api-old": [], "api-web-old": ["web"]]
        private var _revives: [String] = []
        var reviveResult: ExtensionSessionResult?
        var revives: [String] { lock.withLock { _revives } }

        func ended(named name: String) async -> GrantSession? {
            lock.withLock { endedGroups[name].map { GrantSession(name: name, groups: $0) } }
        }
        func revive(name: String) async -> ExtensionSessionResult {
            lock.withLock {
                _revives.append(name)
                return reviveResult ?? .done(name)
            }
        }
    }

    /// #2670: the grants a fake first-use closure was asked for.
    final class Asks: @unchecked Sendable {
        let lock = NSLock()
        var grants: [Grant] = []
    }

    /// #2673: a flag one task sets and another reads (the call reached the first-use gate, or the call ended).
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var value: Bool { lock.withLock { on } }
        func set() { lock.withLock { on = true } }
    }

    /// A clock rows move by hand.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = ExtensionActionsTests.fixed
        var now: Date { lock.withLock { t } }
        func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
    }

    struct Fixture {
        let dispatch: ExtensionXPCDispatch
        let store: ExtensionGrantStore
        let audit: ExtensionAuditLog
        let strip: ExtensionFirstUseModel
        let sinks: FakeSinks
        let clock: Clock
        let asked: Flag   // #2673: set when the call reaches the first-use closure (the gate)
    }

    private func fixture(rate: Int = ExtensionActions.answersPerMinute, deadline: Duration? = nil) -> Fixture {
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-actions"), center: NotificationCenter())
        let audit = ExtensionAuditLog(directory: tempDir(), now: { Self.fixed })
        let strip = ExtensionFirstUseModel(store: store, log: audit)
        strip.titleFor = { $0 == "com.example.board" ? "Board" : nil }
        if let deadline { strip.deadline = deadline }
        let sinks = FakeSinks(), clock = Clock(), asked = Flag()
        let actions = ExtensionActions(grants: store, audit: audit, sinks: sinks,
                                       firstUse: { h, g in
                                           asked.set()
                                           return await strip.requestFirstUse(holder: h, grant: g)
                                       },
                                       answerRate: ExtensionActionRate(limit: rate, now: { clock.now }),
                                       startRate: ExtensionActionRate(limit: ExtensionActions.startsPerMinute, now: { clock.now }),
                                       stopRate: ExtensionActionRate(limit: ExtensionActions.stopsPerMinute, now: { clock.now }))
        let d = ExtensionXPCDispatch(grants: store, audit: audit, handlers: actions.handlers())
        return Fixture(dispatch: d, store: store, audit: audit, strip: strip, sinks: sinks, clock: clock, asked: asked)
    }

    private func holder(_ id: String? = nil, trusted: Bool = true, system: Bool = false) -> GrantHolder {
        GrantHolder(id: id ?? ext, trusted: trusted, isSystem: system, requested: [.feedQuestions, .actAnswer])
    }

    private func args(_ session: String = "api", _ qid: String = "OQ-7", _ text: String = "9090") -> JSONValue {
        .object(["session": .string(session), "qid": .string(qid), "text": .string(text)])
    }

    private func bytes(_ a: JSONValue, op: Op = .questionsAnswer) -> Data {
        (try? Envelope.request(Request(id: "r1", op: op, args: a)).encoded()) ?? Data()
    }

    private func outcome(_ reply: Data) -> Reply.Outcome? {
        guard case .reply(let r)? = try? Envelope.decode(reply) else { return nil }
        return r.outcome
    }

    private func code(_ o: Reply.Outcome?) -> ErrorCode? {
        if case .failure(let e)? = o { return e.code }
        return nil
    }

    private static let delivered: Reply.Outcome = .success(.object(["delivered": .bool(true)]))

    /// An ask whose strip must never show (answered already, or refused before it): a strip shown anyway (a failure)
    /// is answered Don't Allow so the task never waits for ever.
    private func askNoStrip(_ f: Fixture, _ a: JSONValue, holder h: GrantHolder? = nil, op: Op = .questionsAnswer,
                            file: StaticString = #filePath, line: UInt = #line) async -> Reply.Outcome? {
        let d = f.dispatch, data = bytes(a, op: op), who = h ?? holder()
        let task = Task.detached { await d.handle(data, holder: who) }
        await drainMain()
        XCTAssertTrue(f.strip.current == nil, "no first-use strip", file: file, line: line)
        while f.strip.current != nil { f.strip.answer(allow: false) }
        return outcome(await task.value)
    }

    /// Lets the main queue run what is queued so far.
    private func drainMain(_ turns: Int = 5) async {
        for _ in 0..<turns {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
        }
    }

    /// Waits (bounded) until the strip is clear. A question still shown (a failure) is answered Don't Allow, so no
    /// caller waits for ever and a mutant fails on the assertion, never on a hang.
    private func expectClear(_ m: ExtensionFirstUseModel, _ why: String, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where m.current != nil { await drainMain(1) }
        XCTAssertTrue(m.current == nil, why, file: file, line: line)
        while m.current != nil { m.answer(allow: false) }
    }

    /// Waits (bounded) until the strip shows a question.
    private func waitForStrip(_ m: ExtensionFirstUseModel, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where m.current == nil { await drainMain(1) }
        XCTAssertTrue(m.current != nil, "the strip shows a question", file: file, line: line)
    }

    /// #2673: waits, with no count of turns, until the call reaches the first-use closure or ends without it (`done`).
    /// sessions.start checks its folder on disk before the gate (startFolder: fileExists, SecretPaths.denies and
    /// resolve) and can outlast waitForStrip's 200 main turns: on one dev Mac startFolder took 4-8 ms, mostly
    /// SecretPaths.matcher() resolving its 18 roots under the absent XCTest home, while 200 turns took 3.9 ms. From the
    /// gate the strip shows within a turn. A call that hangs before the gate fails the row after 10 s (QA q1728 r1).
    private func waitForGate(_ f: Fixture, or done: Flag, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(10)
        while !f.asked.value && !done.value {
            guard Date() < deadline else { return XCTFail("the call never reached the first-use gate nor ended", file: file, line: line) }
            await drainMain(1)
        }
    }

    // MARK: granted, refused, out of scope

    /// Granted: the answer goes through the sink once with its session, qid and text, the reply is {delivered:true},
    /// and the call writes exactly one audit line with its session and the text's length, never the text.
    func testGrantedAnswerIsDeliveredWithOneAuditLine() async throws {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(holder(), .actAnswer, allow: true))
        let before = f.audit.read(ext: ext, limit: 10).count
        let o = await askNoStrip(f, args("api", "OQ-7", "port 9090, as the proxy expects"))
        XCTAssertEqual(o, Self.delivered)
        XCTAssertEqual(f.sinks.answers.count, 1)
        XCTAssertEqual(f.sinks.answers.last?.session, "api")
        XCTAssertEqual(f.sinks.answers.last?.qid, "OQ-7")
        XCTAssertEqual(f.sinks.answers.last?.text, "port 9090, as the proxy expects")
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, before + 1, "one line per answer: the dispatch writes none of its own")
        XCTAssertEqual(lines.last?.op, "questions.answer")
        XCTAssertEqual(lines.last?.grant, "act.answer")
        XCTAssertEqual(lines.last?.session, "api")
        XCTAssertEqual(lines.last?.outcome, "ok")
        XCTAssertEqual(lines.last?.detail, "length 31")
        let raw = try String(contentsOf: f.audit.fileURL, encoding: .utf8)
        XCTAssertFalse(raw.contains("proxy expects"), "message text is never logged")
    }

    /// Refused: an extension answered Don't Allow is refused by the dispatch, no strip, nothing run, the refusal logged.
    func testRefusedAfterDontAllowRunsNothing() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(holder(), .actAnswer, allow: false))
        let o = await askNoStrip(f, args())
        XCTAssertEqual(code(o), .notGranted)
        XCTAssertTrue(f.sinks.answers.isEmpty)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.outcome, "refused")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "not granted", "refused by the dispatch, before the handler")
        // Untrusted: the same, and it never reaches the strip either.
        let u = await askNoStrip(f, args(), holder: holder("com.example.other", trusted: false))
        XCTAssertEqual(code(u), .notGranted)
        XCTAssertTrue(f.sinks.answers.isEmpty)
    }

    /// Out of scope: a session the act.answer scope does not cover is refused before anything runs; a group scope is
    /// checked against the session's group from the live rows.
    func testASessionOutsideTheScopeIsOutOfScope() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(holder(), .actAnswer, allow: true))
        XCTAssertTrue(f.store.setScope(holder(), .actAnswer, .names(["api-qa"])))
        let o = await askNoStrip(f, args("api"))
        XCTAssertEqual(code(o), .outOfScope)
        XCTAssertTrue(f.sinks.answers.isEmpty)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.session, "api")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "out_of_scope")
        XCTAssertTrue(f.store.setScope(holder(), .actAnswer, .groups(["web"])))
        let g = await askNoStrip(f, args("api"))
        XCTAssertEqual(g, Self.delivered, "api is in the web group")
        let qa = await askNoStrip(f, args("api-qa", "OQ-8"))
        XCTAssertEqual(code(qa), .outOfScope, "api-qa is in no group")
        XCTAssertEqual(f.sinks.answers.count, 1)
    }

    /// Out of scope is checked before the first-use strip: no question is shown for a call that would be refused.
    func testOutOfScopeAsksNothing() async {
        let f = fixture()
        XCTAssertTrue(f.store.setScope(holder(), .actAnswer, .names(["api-qa"])))
        let o = await askNoStrip(f, args("api"))
        XCTAssertEqual(code(o), .outOfScope)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == nil, "still unanswered")
    }

    // MARK: first use

    /// First use, Allow: the strip asks before any effect (nothing ran while it waits), Allow stores the answer and the
    /// answer is delivered.
    func testFirstUseAllowRunsAfterTheAnswer() async {
        let f = fixture()
        let d = f.dispatch, data = bytes(args()), h = holder()
        let task = Task.detached { await d.handle(data, holder: h) }
        await waitForStrip(f.strip)
        XCTAssertEqual(f.strip.current?.grant, .actAnswer)
        XCTAssertTrue(f.strip.current?.text.hasPrefix("Allow Board to ") == true)
        XCTAssertTrue(f.sinks.answers.isEmpty, "nothing runs before the answer")
        f.strip.answer(allow: true)
        let taskOutcome = outcome(await task.value)
        XCTAssertEqual(taskOutcome, Self.delivered)
        XCTAssertEqual(f.sinks.answers.count, 1)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == true)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.outcome, "ok")
    }

    /// First use, Don't Allow: not_granted, nothing runs, the refusal is stored (a later call is refused at once).
    func testFirstUseDontAllowIsNotGranted() async {
        let f = fixture()
        let d = f.dispatch, data = bytes(args()), h = holder()
        let task = Task.detached { await d.handle(data, holder: h) }
        await waitForStrip(f.strip)
        f.strip.answer(allow: false)
        let taskOutcome = outcome(await task.value)
        XCTAssertEqual(code(taskOutcome), .notGranted)
        XCTAssertTrue(f.sinks.answers.isEmpty)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == false)
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.last?.op, "questions.answer")
        XCTAssertEqual(lines.last?.outcome, "refused")
        XCTAssertEqual(lines.last?.detail, "not_granted")
        let again = await askNoStrip(f, args())
        XCTAssertEqual(code(again), .notGranted)
    }

    /// A second use asks nothing: after Allow the next answer runs with no strip.
    func testASecondUseAsksNothing() async {
        let f = fixture()
        let d = f.dispatch, data = bytes(args()), h = holder()
        let first = Task.detached { await d.handle(data, holder: h) }
        await waitForStrip(f.strip)
        f.strip.answer(allow: true)
        let firstOutcome = outcome(await first.value)
        XCTAssertEqual(firstOutcome, Self.delivered)
        let second = await askNoStrip(f, args("api-qa", "OQ-8"))
        XCTAssertEqual(second, Self.delivered)
        XCTAssertEqual(f.sinks.answers.count, 2)
    }

    // MARK: cancellation and the connection

    /// A cancelled caller resolves false at once, stores no answer, and its question leaves the strip.
    func testACancelledCallerResolvesFalse() async {
        let f = fixture()
        let m = f.strip, h = holder()
        let task = Task { await m.requestFirstUse(holder: h, grant: .actAnswer) }
        await waitForStrip(m)
        task.cancel()
        await expectClear(m, "the question went with its only caller")
        let got = await task.value
        XCTAssertFalse(got)
        XCTAssertEqual(m.waitingCount, 0)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == nil, "no answer stored")
        // A task cancelled before it asks gets false without a question.
        let early = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await m.requestFirstUse(holder: h, grant: .actAnswer)
        }
        await drainMain()
        await expectClear(m, "a cancelled caller never shows a question")
        let e = await early.value
        XCTAssertFalse(e)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == nil, "no answer stored")
    }

    /// One of two callers of the same question cancelled: the other still waits and gets the answer.
    func testACancelledCallerLeavesTheOthersWaiting() async {
        let f = fixture()
        let m = f.strip, h = holder()
        let a = Task { await m.requestFirstUse(holder: h, grant: .actAnswer) }
        let b = Task { await m.requestFirstUse(holder: h, grant: .actAnswer) }
        await waitForStrip(m)
        for _ in 0..<200 where m.waitingCount < 2 { await drainMain(1) }
        XCTAssertEqual(m.waitingCount, 2)
        a.cancel()
        let av = await a.value
        XCTAssertFalse(av)
        XCTAssertTrue(m.current != nil, "b still waits")
        m.answer(allow: true)
        let bv = await b.value
        XCTAssertTrue(bv)
    }

    /// A dropped connection resolves false: the host cancels the connection's requests (ExtensionRequestTasks), so a
    /// request waiting on the strip answers not_granted, runs nothing, and the strip is clear; a request that arrives
    /// after the end starts cancelled.
    func testADroppedConnectionResolvesFalse() async {
        let f = fixture()
        let inFlight = ExtensionRequestTasks()
        let d = f.dispatch, data = bytes(args()), h = holder()
        let box = ReplyBox()
        let task = inFlight.run { box.set(await d.handle(data, holder: h)) }
        await waitForStrip(f.strip)
        XCTAssertEqual(inFlight.count, 1)
        inFlight.cancelAll()
        await expectClear(f.strip, "the dropped connection's question went")
        await task.value
        XCTAssertEqual(code(outcome(box.value ?? Data())), .notGranted)
        XCTAssertTrue(f.sinks.answers.isEmpty)
        XCTAssertEqual(inFlight.count, 0)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == nil, "no answer stored")
        let late = inFlight.run { box.set(await d.handle(data, holder: h)) }
        await drainMain()
        await expectClear(f.strip, "a request after the end never shows a question")
        await late.value
        XCTAssertEqual(code(outcome(box.value ?? Data())), .notGranted)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == nil, "no answer stored")
    }

    /// A request that finished is forgotten.
    func testRequestTasksForgetFinishedOnes() async {
        let inFlight = ExtensionRequestTasks()
        await inFlight.run {}.value
        XCTAssertEqual(inFlight.count, 0)
    }

    /// The grant is read again after the strip: a strip that says yes while the store holds no grant (a revoke right
    /// after the answer) runs nothing.
    func testTheGrantIsReadAgainAfterTheStrip() async {
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-actions-reread"), center: NotificationCenter())
        let sinks = FakeSinks()
        let actions = ExtensionActions(grants: store, audit: nil, sinks: sinks, firstUse: { _, _ in true })
        let d = ExtensionXPCDispatch(grants: store, audit: nil, handlers: actions.handlers())
        let o = outcome(await d.handle(bytes(args()), holder: holder()))
        XCTAssertEqual(code(o), .notGranted)
        XCTAssertTrue(sinks.answers.isEmpty)
    }

    /// An answer under way is not stopped by its caller's cancel (its own task): dch never stops half way.
    func testAnAnswerUnderWayIsNotCancelled() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(holder(), .actAnswer, allow: true))
        let d = f.dispatch, data = bytes(args()), h = holder()
        let task = Task.detached { () -> Data in
            withUnsafeCurrentTask { $0?.cancel() }
            return await d.handle(data, holder: h)
        }
        let taskOutcome = outcome(await task.value)
        XCTAssertEqual(taskOutcome, Self.delivered)
        XCTAssertEqual(f.sinks.answers.count, 1)
    }

    final class ReplyBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        func set(_ d: Data) { lock.withLock { data = d } }
        var value: Data? { lock.withLock { data } }
    }

    /// Two extensions asking: one question at a time, the next after the first is answered.
    func testQuestionsShowOneAtATime() async {
        let f = fixture()
        let m = f.strip, a = holder(), b = holder("com.example.other")
        let ta = Task { await m.requestFirstUse(holder: a, grant: .actAnswer) }
        await waitForStrip(m)
        let tb = Task { await m.requestFirstUse(holder: b, grant: .actAnswer) }
        for _ in 0..<200 where m.waitingCount < 2 { await drainMain(1) }
        XCTAssertEqual(m.current?.holder.id, ext)
        m.answer(allow: true)
        let av = await ta.value
        XCTAssertTrue(av)
        XCTAssertEqual(m.current?.holder.id, "com.example.other")
        m.answer(allow: false)
        let bv = await tb.value
        XCTAssertFalse(bv)
        XCTAssertTrue(m.current == nil)
    }

    // MARK: limits and the sink's answers

    /// The arguments, the 16 KB text limit, an empty text, the 10-a-minute rate and a qid not Open.
    func testLimitsAndArguments() async {
        let f = fixture(rate: 2)
        XCTAssertTrue(f.store.answerFirstUse(holder(), .actAnswer, allow: true))
        let noQid = await askNoStrip(f, .object(["session": .string("api"), "text": .string("x")]))
        XCTAssertEqual(code(noQid), .failed)
        let numText = await askNoStrip(f, .object(["session": .string("api"), "qid": .string("OQ-7"), "text": .int(1)]))
        XCTAssertEqual(code(numText), .failed)
        let big = await askNoStrip(f, args("api", "OQ-7", String(repeating: "é", count: ExtensionActions.maxAnswerBytes / 2 + 1)))
        XCTAssertEqual(code(big), .tooLarge, "bytes, not characters")
        let atLimit = await askNoStrip(f, args("api", "OQ-7", String(repeating: "a", count: ExtensionActions.maxAnswerBytes)))
        XCTAssertEqual(atLimit, Self.delivered, "the cap exactly is taken")
        XCTAssertEqual(ExtensionActions.maxAnswerBytes, XrayPanelModel.answerMax, "an answer the host takes, X-ray takes")
        let empty = await askNoStrip(f, args("api", "OQ-7", "  \n"))
        XCTAssertEqual(code(empty), .failed)
        let notOpen = await askNoStrip(f, args("api", "OQ-1"))
        XCTAssertEqual(code(notOpen), .notFound)
        let limited = await askNoStrip(f, args())
        XCTAssertEqual(code(limited), .rateLimited, "2 taken in this minute (the 16 KB answer and OQ-1)")
        f.clock.advance(60)
        let later = await askNoStrip(f, args())
        XCTAssertEqual(later, Self.delivered)
        XCTAssertEqual(f.sinks.answers.count, 2)
    }

    /// The rate is per extension.
    func testTheRateIsPerExtension() {
        let clock = Clock()
        let r = ExtensionActionRate(limit: 1, now: { clock.now })
        XCTAssertTrue(r.take("a"))
        XCTAssertFalse(r.take("a"))
        XCTAssertTrue(r.take("b"))
        clock.advance(59)
        XCTAssertFalse(r.take("a"))
        clock.advance(1)
        XCTAssertTrue(r.take("a"))
    }

    /// What X-ray's path answered maps onto the section 4 codes, each with a "failed" audit line.
    func testSinkResultsMapToCodes() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(holder(), .actAnswer, allow: true))
        let cases: [(ExtensionAnswerResult, ErrorCode)] = [
            (.notFound("gone"), .notFound), (.unsupported("off"), .unsupported), (.failed("dch did not answer"), .failed),
        ]
        for (result, want) in cases {
            f.sinks.result = result
            let o = await askNoStrip(f, args())
            XCTAssertEqual(code(o), want)
            XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.outcome, "failed")
        }
    }

    /// The dispatch lets a pending first use through only for a self-gated op with a handler (3b: sessions.start and
    /// sessions.stop are self-gated too; the live wiring registers all three handlers); a self-gated op with no handler
    /// is refused before anything runs.
    func testOnlySelfGatedOpsPassAPendingFirstUse() async {
        XCTAssertEqual(ExtensionXPCDispatch.selfGated, [.questionsAnswer, .sessionsStart, .sessionsStop, .sessionsRevive])   // #2670: revive
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-actions-gate"), center: NotificationCenter())
        let actions = ExtensionActions(grants: store, audit: nil, sinks: FakeSinks(), firstUse: { _, _ in false })
        XCTAssertEqual(Set(actions.handlers().keys), [.questionsAnswer, .sessionsStart, .sessionsStop, .sessionsRevive])
        let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: LiveExtensionFeedSources(), grants: store))
        let live = ExtensionXPCDispatch.feeds(grants: store, audit: nil, hub: hub, actions: actions)
        for op in [Op.questionsAnswer, .sessionsStart, .sessionsStop] {
            XCTAssertTrue(live.handlers[op] != nil, "\(op.rawValue) is served")
        }
        let d = ExtensionXPCDispatch(grants: store, audit: nil, handlers: [:])
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.actSessionsStop, .actAnswer])
        let stop = outcome(await d.handle(bytes(.object(["name": .string("api")]), op: .sessionsStop), holder: h))
        XCTAssertEqual(code(stop), .notGranted, "no stop handler: refused, not unsupported")
        let answer = outcome(await d.handle(bytes(args()), holder: h))
        XCTAssertEqual(code(answer), .notGranted, "no answer handler: refused, not unsupported")
    }

    // MARK: sessions.start and sessions.stop (#2629 3b)

    private func sessionHolder(_ id: String? = nil, trusted: Bool = true) -> GrantHolder {
        GrantHolder(id: id ?? ext, trusted: trusted, isSystem: false, requested: [.actSessionsStart, .actSessionsStop, .actAnswer])
    }

    private func startArgs(_ name: String = "api-new", cwd: String, harness: JSONValue = .string("claude"),
                           group: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["name": .string(name), "cwd": .string(cwd), "harness": harness]
        if let group { o["group"] = .string(group) }
        return .object(o)
    }

    private func stopArgs(_ name: String = "api") -> JSONValue { .object(["name": .string(name)]) }

    private static let stopped: Reply.Outcome = .success(.object(["stopped": .bool(true)]))
    private static func started(_ name: String = "api-new") -> Reply.Outcome { .success(.object(["name": .string(name)])) }

    private func start(_ f: Fixture, _ a: JSONValue, file: StaticString = #filePath, line: UInt = #line) async -> Reply.Outcome? {
        await askNoStrip(f, a, holder: sessionHolder(), op: .sessionsStart, file: file, line: line)
    }

    private func stop(_ f: Fixture, _ name: String = "api", file: StaticString = #filePath, line: UInt = #line) async -> Reply.Outcome? {
        await askNoStrip(f, stopArgs(name), holder: sessionHolder(), op: .sessionsStop, file: file, line: line)
    }

    // MARK: sessions.revive (#2670)

    private func revive(_ f: Fixture, _ name: String = "api-old", file: StaticString = #filePath,
                        line: UInt = #line) async -> Reply.Outcome? {
        await askNoStrip(f, .object(["name": .string(name)]), holder: sessionHolder(), op: .sessionsRevive, file: file, line: line)
    }

    /// Granted (act.sessions.start answered Allow): the island's revive runs once with the name, the reply is the name it
    /// revived as, one audit line (grant act.sessions.start, op sessions.revive, the session); a failed revive is `failed`.
    func testGrantedReviveRunsTheIslandsResumeOnceWithOneAuditLine() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        let before = f.audit.read(ext: ext, limit: 10).count
        f.sinks.reviveResult = .done("api-old-2")
        let o = await revive(f)
        XCTAssertEqual(o, Self.started("api-old-2"), "the name it revived as")
        XCTAssertEqual(f.sinks.revives, ["api-old"])
        XCTAssertTrue(f.sinks.starts.isEmpty, "a revive is not a new start")
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, before + 1, "one line per revive")
        XCTAssertEqual(lines.last?.op, "sessions.revive")
        XCTAssertEqual(lines.last?.grant, "act.sessions.start")
        XCTAssertEqual(lines.last?.session, "api-old")
        XCTAssertEqual(lines.last?.outcome, "ok")
        f.sinks.reviveResult = .failed("api-old is busy: try again")
        let busy = await revive(f)
        XCTAssertEqual(code(busy), .failed)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.outcome, "failed")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).count, before + 2)
    }

    /// A name that is live (not in the ended list) or unknown is not_found before the scope, the rate and the strip;
    /// a missing or empty name is `failed`. Nothing runs, nothing is asked.
    func testReviveOfALiveOrUnknownNameIsNotFound() async {
        let f = fixture()
        let liveName = await revive(f, "api")
        XCTAssertEqual(code(liveName), .notFound, "api is live, not ended")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "not_found")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.session, "api")
        let unknown = await revive(f, "nope")
        XCTAssertEqual(code(unknown), .notFound)
        let empty = await revive(f, "")
        XCTAssertEqual(code(empty), .failed)
        let missing = await askNoStrip(f, .object([:]), holder: sessionHolder(), op: .sessionsRevive)
        XCTAssertEqual(code(missing), .failed)
        XCTAssertTrue(f.sinks.revives.isEmpty)
        XCTAssertTrue(f.store.entry(ext, .actSessionsStart)?.answer == nil, "nothing was asked")
        // A not_found takes no rate slot: six revives still run after three of them.
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        for _ in 0..<3 { _ = await revive(f, "nope") }
        for _ in 0..<6 {
            let o = await revive(f)
            XCTAssertEqual(o, Self.started("api-old"))
        }
    }

    /// Out of scope (act.sessions.start's scope, judged on the ended session's name and group), before the strip.
    func testReviveOutsideTheScopeIsOutOfScope() async {
        let f = fixture()
        XCTAssertTrue(f.store.setScope(sessionHolder(), .actSessionsStart, .groups(["web"])))
        let old = await revive(f, "api-old")
        XCTAssertEqual(code(old), .outOfScope, "api-old is in no group")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "out_of_scope")
        XCTAssertTrue(f.store.entry(ext, .actSessionsStart)?.answer == nil, "nothing was asked")
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        XCTAssertTrue(f.store.setScope(sessionHolder(), .actSessionsStart, .groups(["web"])))
        let web = await revive(f, "api-web-old")
        XCTAssertEqual(web, Self.started("api-web-old"))
        XCTAssertTrue(f.store.setScope(sessionHolder(), .actSessionsStart, .names(["api-old"])))
        let other = await revive(f, "api-web-old")
        XCTAssertEqual(code(other), .outOfScope)
        let named = await revive(f, "api-old")
        XCTAssertEqual(named, Self.started("api-old"))
        XCTAssertEqual(f.sinks.revives, ["api-web-old", "api-old"])
    }

    /// One bucket with sessions.start: 6 a minute per extension, starts and revives together.
    func testReviveSharesTheStartRate() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        let dir = tempDir().path
        for i in 0..<3 {
            let o = await start(f, startArgs("api-\(i)", cwd: dir))
            XCTAssertEqual(o, Self.started("api-\(i)"))
        }
        for _ in 0..<3 {
            let o = await revive(f)
            XCTAssertEqual(o, Self.started("api-old"))
        }
        let limited = await revive(f)
        XCTAssertEqual(code(limited), .rateLimited, "three starts and three revives use the six")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "rate_limited")
        let startLimited = await start(f, startArgs("api-9", cwd: dir))
        XCTAssertEqual(code(startLimited), .rateLimited, "and a revive's slots count for start")
        f.clock.advance(60)
        let later = await revive(f)
        XCTAssertEqual(later, Self.started("api-old"))
        XCTAssertEqual(f.sinks.revives.count, 4)
        XCTAssertEqual(f.sinks.starts.count, 3)
    }

    /// The first-use answer is act.sessions.start's: answered for a start, a revive asks nothing (no strip); a revive
    /// that asks first (once, for act.sessions.start) leaves a later start asking nothing; Don't Allow refuses both.
    func testReviveSharesTheStartsFirstUseAnswer() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        let o = await revive(f)   // askNoStrip: a strip shown is a failure
        XCTAssertEqual(o, Self.started("api-old"))

        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-actions-revive-first-use"), center: NotificationCenter())
        let asks = Asks(), sinks = FakeSinks()
        let actions = ExtensionActions(grants: store, audit: nil, sinks: sinks, firstUse: { h, g in
            asks.lock.withLock { asks.grants.append(g) }
            return store.answerFirstUse(h, g, allow: true)
        })
        let d = ExtensionXPCDispatch(grants: store, audit: nil, handlers: actions.handlers())
        let r = outcome(await d.handle(bytes(.object(["name": .string("api-old")]), op: .sessionsRevive), holder: sessionHolder()))
        XCTAssertEqual(r, Self.started("api-old"))
        XCTAssertEqual(asks.lock.withLock { asks.grants }, [.actSessionsStart], "asked once, for act.sessions.start")
        let s = outcome(await d.handle(bytes(startArgs(cwd: tempDir().path), op: .sessionsStart), holder: sessionHolder()))
        XCTAssertEqual(s, Self.started())
        XCTAssertEqual(asks.lock.withLock { asks.grants.count }, 1, "the start asks nothing: the revive's answer covers it")

        let g = fixture()
        XCTAssertTrue(g.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: false))
        let no = await revive(g)
        XCTAssertEqual(code(no), .notGranted, "Don't Allow for start is Don't Allow for revive")
        XCTAssertTrue(g.sinks.revives.isEmpty)
    }

    /// Waits (by the clock, at most `seconds`) until the strip is clear; a question still shown then (a failure) is
    /// answered Don't Allow so no caller waits for ever: a mutant fails on the assertion, never on a hang.
    private func waitClear(_ m: ExtensionFirstUseModel, _ why: String, seconds: Double = 5,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(seconds)
        while m.current != nil, Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(m.current == nil, why, file: file, line: line)
        while m.current != nil { m.answer(allow: false) }
    }

    /// Granted: the start goes through the sink once with its name, the resolved folder, the harness and the group;
    /// the reply is {name}; one audit line, the dispatch writing none of its own.
    func testGrantedStartRunsTheCtlPathWithOneAuditLine() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        let dir = tempDir().path
        let before = f.audit.read(ext: ext, limit: 10).count
        let o = await start(f, startArgs(cwd: dir, harness: .string("codex"), group: "web"))
        XCTAssertEqual(o, Self.started())
        XCTAssertEqual(f.sinks.starts.count, 1)
        XCTAssertEqual(f.sinks.starts.last, FakeSinks.Start(name: "api-new", cwd: SecretPaths.resolve(dir) ?? "", harness: "codex",
                                                             group: "web"))
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, before + 1, "one line per start")
        XCTAssertEqual(lines.last?.op, "sessions.start")
        XCTAssertEqual(lines.last?.grant, "act.sessions.start")
        XCTAssertEqual(lines.last?.session, "api-new")
        XCTAssertEqual(lines.last?.outcome, "ok")
        // The sink's name is the reply's (a start may land under another name), and its failure is `failed`.
        f.sinks.startResult = .done("api-new-2")
        let renamed = await start(f, startArgs(cwd: dir))
        XCTAssertEqual(renamed, Self.started("api-new-2"))
        f.sinks.startResult = .failed("the New session form is open")
        let failed = await start(f, startArgs(cwd: dir))
        XCTAssertEqual(code(failed), .failed)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.outcome, "failed")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "the New session form is open")
    }

    /// Refused: Don't Allow (or untrusted) is refused by the dispatch, no strip, nothing started, a refused line.
    func testRefusedStartAndStopRunNothing() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: false))
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStop, allow: false))
        let s = await start(f, startArgs(cwd: tempDir().path))
        XCTAssertEqual(code(s), .notGranted)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.op, "sessions.start")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.outcome, "refused")
        let t = await stop(f)
        XCTAssertEqual(code(t), .notGranted)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.op, "sessions.stop")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.outcome, "refused")
        let u = await askNoStrip(f, stopArgs(), holder: sessionHolder("com.example.other", trusted: false), op: .sessionsStop)
        XCTAssertEqual(code(u), .notGranted)
        XCTAssertTrue(f.sinks.starts.isEmpty)
        XCTAssertTrue(f.sinks.stops.isEmpty)
    }

    /// Out of scope, before the strip: a group scope starts only in its groups (no group given is out of scope), a
    /// names scope only its names; nothing asked, nothing started, the refusal logged with the new session's name.
    func testStartOutsideTheScopeIsOutOfScope() async {
        let f = fixture()
        let dir = tempDir().path
        XCTAssertTrue(f.store.setScope(sessionHolder(), .actSessionsStart, .groups(["web"])))
        let none = await start(f, startArgs(cwd: dir))
        XCTAssertEqual(code(none), .outOfScope, "no group under a group scope")
        let other = await start(f, startArgs(cwd: dir, group: "ops"))
        XCTAssertEqual(code(other), .outOfScope)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.session, "api-new")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "out_of_scope")
        XCTAssertTrue(f.store.entry(ext, .actSessionsStart)?.answer == nil, "still unanswered: nothing was asked")
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        XCTAssertTrue(f.store.setScope(sessionHolder(), .actSessionsStart, .groups(["web"])))
        let web = await start(f, startArgs(cwd: dir, group: "web"))
        XCTAssertEqual(web, Self.started())
        XCTAssertTrue(f.store.setScope(sessionHolder(), .actSessionsStart, .names(["api-qa"])))
        let named = await start(f, startArgs("api-new", cwd: dir))
        XCTAssertEqual(code(named), .outOfScope)
        let qa = await start(f, startArgs("api-qa", cwd: dir))
        XCTAssertEqual(qa, Self.started("api-qa"))
        XCTAssertEqual(f.sinks.starts.map(\.name), ["api-new", "api-qa"])
    }

    /// At most 6 starts a minute per extension; refusals before the rate (a bad folder) take none.
    func testStartIsRateLimited() async {
        XCTAssertEqual(ExtensionActions.startsPerMinute, 6)
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        let dir = tempDir().path
        let bad = await start(f, startArgs(cwd: dir + "/missing"))
        XCTAssertEqual(code(bad), .failed)
        for i in 0..<6 {
            let o = await start(f, startArgs("api-\(i)", cwd: dir))
            XCTAssertEqual(o, Self.started("api-\(i)"))
        }
        let limited = await start(f, startArgs("api-6", cwd: dir))
        XCTAssertEqual(code(limited), .rateLimited)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "rate_limited")
        f.clock.advance(60)
        let later = await start(f, startArgs("api-7", cwd: dir))
        XCTAssertEqual(later, Self.started("api-7"))
        XCTAssertEqual(f.sinks.starts.count, 7)
    }

    /// The harness is one of three values: anything else (a command, an argv, a number, missing) is `failed`, before
    /// the strip; so are a missing name or cwd and a group that is not a string.
    func testABadHarnessOrArgumentFails() async {
        let f = fixture()
        let dir = tempDir().path
        for bad: JSONValue in [.string("bash"), .string("/bin/sh"), .string("claude --dangerously-skip-permissions"),
                               .array([.string("claude")]), .int(1), .string("")] {
            let o = await start(f, startArgs(cwd: dir, harness: bad))
            XCTAssertEqual(code(o), .failed, "\(bad)")
            XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "failed")
        }
        let noName = await start(f, .object(["cwd": .string(dir), "harness": .string("claude")]))
        XCTAssertEqual(code(noName), .failed)
        let noCwd = await start(f, .object(["name": .string("api-new"), "harness": .string("claude")]))
        XCTAssertEqual(code(noCwd), .failed)
        let numGroup = await start(f, .object(["name": .string("api-new"), "cwd": .string(dir), "harness": .string("claude"),
                                               "group": .int(2)]))
        XCTAssertEqual(code(numGroup), .failed)
        XCTAssertTrue(f.sinks.starts.isEmpty)
        XCTAssertTrue(f.store.entry(ext, .actSessionsStart)?.answer == nil, "nothing was asked")
        XCTAssertEqual(ExtensionActions.harnesses, ["claude", "codex", "shell"])
        // null group and host are absent.
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        let nulls = await start(f, .object(["name": .string("api-new"), "cwd": .string(dir), "harness": .string("shell"),
                                            "group": .null, "host": .null]))
        XCTAssertEqual(nulls, Self.started())
        XCTAssertTrue(f.sinks.starts.count == 1 && f.sinks.starts.last?.group == nil)
    }

    // MARK: a host is refused (#3607)

    /// Every known op is in one of two lists, so a new one has to be placed: about the sessions of this Mac (a `host` is
    /// refused), or about something else.
    private static let notAboutSessions: Set<Op> = [
        .filesClose, .ledgerQuestions, .ledgerProjects, .ccpoolStatus, .panelOpen, .panelClose, .helperSend,
    ]
    /// Everything a caller may put into `host` that is not null.
    private static let hosts: [JSONValue] = [.string("studio"), .string(""), .int(1), .bool(false), .array([]), .object([:])]

    /// Over all ops, with a handler for each: with a host, one about sessions is refused before its handler, also for a
    /// bundled extension; without one, and with null, its handler runs. The other ops do not look at it.
    func testEveryOpAboutSessionsRefusesAHost() async {
        let about = ExtensionXPCDispatch.aboutSessions
        XCTAssertEqual(about.union(Self.notAboutSessions), Set(Op.known), "a new op goes into one of the two lists")
        XCTAssertTrue(about.isDisjoint(with: Self.notAboutSessions))
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-host"), center: NotificationCenter())
        let ran: Reply.Outcome = .success(.string("ran"))
        var d = ExtensionXPCDispatch(grants: store, audit: nil)
        for op in Op.known { d.handlers[op] = { _, _ in ran } }
        d.connectionHandlers = [.subscribe: { _, _, _ in ran }, .terminalAttach: { _, _, _ in ran }]
        let system = holder(system: true)
        for op in Op.known {
            var o: [String: JSONValue] = ["session": .string("api"), "name": .string("api"),
                                          "events": .array([.string("sessions.changed")])]
            let without = await d.outcome(Request(id: "1", op: op, args: .object(o)), holder: system, connection: 1)
            XCTAssertEqual(without, ran, "\(op) without a host")
            o["host"] = .null
            let null = await d.outcome(Request(id: "1", op: op, args: .object(o)), holder: system, connection: 1)
            XCTAssertEqual(null, ran, "\(op) with null")
            for host in Self.hosts {
                o["host"] = host
                let got = await d.outcome(Request(id: "1", op: op, args: .object(o)), holder: system, connection: 1)
                let refused: Reply.Outcome = .failure(ReplyError(code: .unsupported, message: ExtensionXPCDispatch.hostMessage))
                XCTAssertEqual(got, about.contains(op) ? refused : ran, "\(op) with \(host)")
            }
        }
    }

    /// Whatever an old grant covers (all, the group, the name), a start, stop, revive or answer with a host reaches no
    /// sink and not the namesake here, and writes one refused line. The same call with null does what it did.
    func testAnOldGrantNeverActsForAnotherMac() async {
        let dir = tempDir().path
        let calls: [(Op, Grant, [String: JSONValue])] = [
            (.sessionsStart, .actSessionsStart, ["name": .string("api"), "cwd": .string(dir), "harness": .string("claude"),
                                                 "group": .string("web")]),
            (.sessionsStop, .actSessionsStop, ["name": .string("api")]),
            (.sessionsRevive, .actSessionsStart, ["name": .string("api-web-old")]),
            (.questionsAnswer, .actAnswer, ["session": .string("api"), "qid": .string("OQ-7"), "text": .string("9090")]),
        ]
        for scope in [GrantScope.all, .groups(["web"]), .names(["api", "api-web-old"])] {
            for (op, grant, plain) in calls {
                let f = fixture(), who = sessionHolder()
                XCTAssertTrue(f.store.answerFirstUse(who, grant, allow: true))
                XCTAssertTrue(f.store.setScope(who, grant, scope))
                func acted() -> Int { f.sinks.starts.count + f.sinks.stops.count + f.sinks.revives.count + f.sinks.answers.count }
                let before = f.audit.read(ext: ext, limit: 20).count
                var a = plain
                a["host"] = .string("studio")
                let no = await askNoStrip(f, .object(a), holder: who, op: op)
                XCTAssertEqual(code(no), .unsupported, "\(op) \(scope)")
                XCTAssertEqual(acted(), 0, "\(op) \(scope)")
                let lines = f.audit.read(ext: ext, limit: 20)
                XCTAssertEqual(lines.count, before + 1, "\(op): one line")
                XCTAssertEqual(lines.last?.op, op.rawValue)
                XCTAssertEqual(lines.last?.grant, grant.rawValue)
                XCTAssertEqual(lines.last?.session, (plain["name"] ?? plain["session"])?.stringValue)
                XCTAssertEqual(lines.last?.outcome, "refused")
                XCTAssertEqual(lines.last?.detail, "unsupported")
                a["host"] = .null
                let yes = await askNoStrip(f, .object(a), holder: who, op: op)
                XCTAssertTrue(code(yes) == nil && yes != nil, "\(op) \(scope) with null")
                XCTAssertEqual(acted(), 1, "\(op) \(scope) with null")
            }
        }
    }

    /// The check comes before the grants: a call that holds none hears of the host, and no first use is asked.
    func testAHostIsRefusedBeforeTheGrants() async {
        let f = fixture()
        let o = await askNoStrip(f, .object(["name": .string("api"), "host": .string("studio")]),
                                 holder: sessionHolder(trusted: false), op: .sessionsStop)
        XCTAssertEqual(code(o), .unsupported)
        XCTAssertFalse(f.asked.value)
    }

    /// cwd: a missing path, a file, a relative path, a secret folder (SecretPaths' list under a temp home), a folder
    /// below one, a link to one, and a name with an unseen scalar are all `failed` with one message (a secret path is
    /// refused exactly like a missing one); a plain folder starts, resolved.
    func testStartRefusesAMissingFileOrSecretFolder() async throws {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStart, allow: true))
        let home = tempDir()
        let saved = SecretPaths.home
        SecretPaths.home = home.path
        defer { SecretPaths.home = saved }
        let fm = FileManager.default
        let ssh = home.appendingPathComponent(".ssh"), inner = ssh.appendingPathComponent("inner")
        let file = home.appendingPathComponent("notes.txt"), link = home.appendingPathComponent("keys")
        let ok = home.appendingPathComponent("api"), unseen = home.appendingPathComponent("a\u{202E}b")
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        try fm.createDirectory(at: ok, withIntermediateDirectories: true)
        try fm.createDirectory(at: unseen, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        try fm.createSymbolicLink(at: link, withDestinationURL: ssh)
        let cases: [(String, String)] = [
            (home.appendingPathComponent("missing").path, "missing"), (file.path, "a file"), (".", "relative"),
            (ssh.path, "a secret folder"), (inner.path, "below a secret folder"), (link.path, "a link to a secret folder"),
            (unseen.path, "an unseen scalar"),
        ]
        for (cwd, why) in cases {
            let o = await start(f, startArgs(cwd: cwd))
            XCTAssertEqual(code(o), .failed, why)
            if case .failure(let e)? = o { XCTAssertEqual(e.message, ExtensionActions.folderMessage, why) }
        }
        XCTAssertTrue(f.sinks.starts.isEmpty)
        let good = await start(f, startArgs(cwd: ok.path))
        XCTAssertEqual(good, Self.started())
        XCTAssertEqual(f.sinks.starts.last?.cwd, SecretPaths.resolve(ok.path))
    }

    /// Granted stop: the island's stop of that one name, {stopped:true}, one audit line with the session.
    func testGrantedStopStopsThatSessionWithOneAuditLine() async {
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStop, allow: true))
        let before = f.audit.read(ext: ext, limit: 10).count
        let o = await stop(f, "api-qa")
        XCTAssertEqual(o, Self.stopped)
        XCTAssertEqual(f.sinks.stops, ["api-qa"])
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, before + 1, "one line per stop")
        XCTAssertEqual(lines.last?.op, "sessions.stop")
        XCTAssertEqual(lines.last?.grant, "act.sessions.stop")
        XCTAssertEqual(lines.last?.session, "api-qa")
        XCTAssertEqual(lines.last?.outcome, "ok")
        f.sinks.stopResult = .failed("api-qa is busy: try again")
        let busy = await stop(f, "api-qa")
        XCTAssertEqual(code(busy), .failed)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.outcome, "failed")
        f.sinks.stopResult = .notFound("gone")
        let gone = await stop(f, "api-qa")
        XCTAssertEqual(code(gone), .notFound, "gone between the lookup and the stop")
    }

    /// Unknown target: not_found before the scope, the rate and the strip; an empty or missing name is `failed`.
    func testStopOfAnUnknownSessionIsNotFound() async {
        let f = fixture()
        let o = await stop(f, "nope")
        XCTAssertEqual(code(o), .notFound)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "not_found")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.session, "nope")
        let all = await stop(f, "--all")
        XCTAssertEqual(code(all), .notFound, "there is no all")
        let empty = await stop(f, "")
        XCTAssertEqual(code(empty), .failed)
        let missing = await askNoStrip(f, .object([:]), holder: sessionHolder(), op: .sessionsStop)
        XCTAssertEqual(code(missing), .failed)
        XCTAssertTrue(f.sinks.stops.isEmpty)
        XCTAssertTrue(f.store.entry(ext, .actSessionsStop)?.answer == nil, "nothing was asked")
    }

    /// Out of scope: a session the act.sessions.stop scope does not cover, before the strip.
    func testStopOutsideTheScopeIsOutOfScope() async {
        let f = fixture()
        XCTAssertTrue(f.store.setScope(sessionHolder(), .actSessionsStop, .groups(["web"])))
        let qa = await stop(f, "api-qa")
        XCTAssertEqual(code(qa), .outOfScope, "api-qa is in no group")
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "out_of_scope")
        XCTAssertTrue(f.store.entry(ext, .actSessionsStop)?.answer == nil, "nothing was asked")
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStop, allow: true))
        XCTAssertTrue(f.store.setScope(sessionHolder(), .actSessionsStop, .groups(["web"])))
        let api = await stop(f, "api")
        XCTAssertEqual(api, Self.stopped, "api is in the web group")
        XCTAssertEqual(f.sinks.stops, ["api"])
    }

    /// At most 6 stops a minute per extension.
    func testStopIsRateLimited() async {
        XCTAssertEqual(ExtensionActions.stopsPerMinute, 6)
        let f = fixture()
        XCTAssertTrue(f.store.answerFirstUse(sessionHolder(), .actSessionsStop, allow: true))
        for _ in 0..<6 {
            let o = await stop(f)
            XCTAssertEqual(o, Self.stopped)
        }
        let limited = await stop(f)
        XCTAssertEqual(code(limited), .rateLimited)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "rate_limited")
        f.clock.advance(60)
        let later = await stop(f)
        XCTAssertEqual(later, Self.stopped)
        XCTAssertEqual(f.sinks.stops.count, 7)
    }

    /// First use, Allow then Don't Allow, for each op: the strip asks before any effect, Allow runs it and stores the
    /// answer, Don't Allow is not_granted with a refused line and is stored.
    func testStartAndStopFirstUseAllowAndDontAllow() async {
        let dir = tempDir().path
        for (op, a, grant) in [(Op.sessionsStart, startArgs(cwd: dir), Grant.actSessionsStart),
                               (Op.sessionsStop, stopArgs(), Grant.actSessionsStop)] {
            for allow in [true, false] {
                let f = fixture()
                let d = f.dispatch, data = bytes(a, op: op), h = sessionHolder(), done = Flag()
                let task = Task.detached { () -> Data in
                    defer { done.set() }
                    return await d.handle(data, holder: h)
                }
                await waitForGate(f, or: done)
                await waitForStrip(f.strip)
                XCTAssertEqual(f.strip.current?.grant, grant)
                XCTAssertTrue(f.sinks.starts.isEmpty && f.sinks.stops.isEmpty, "nothing runs before the answer")
                f.strip.answer(allow: allow)
                let o = outcome(await task.value)
                XCTAssertTrue(f.store.entry(ext, grant)?.answer == allow)
                let last = f.audit.read(ext: ext, limit: 10).last
                XCTAssertEqual(last?.op, op.rawValue)
                if allow {
                    XCTAssertEqual(o, op == .sessionsStart ? Self.started() : Self.stopped)
                    XCTAssertEqual(f.sinks.starts.count + f.sinks.stops.count, 1)
                    XCTAssertEqual(last?.outcome, "ok")
                } else {
                    XCTAssertEqual(code(o), .notGranted)
                    XCTAssertTrue(f.sinks.starts.isEmpty && f.sinks.stops.isEmpty)
                    XCTAssertEqual(last?.outcome, "refused")
                    XCTAssertEqual(last?.detail, "not_granted")
                }
            }
        }
    }

    /// The grant is read again after the strip for start and stop: a yes with no grant stored runs nothing.
    func testStartAndStopReadTheGrantAgainAfterTheStrip() async {
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-actions-reread-3b"), center: NotificationCenter())
        let sinks = FakeSinks()
        let actions = ExtensionActions(grants: store, audit: nil, sinks: sinks, firstUse: { _, _ in true })
        let d = ExtensionXPCDispatch(grants: store, audit: nil, handlers: actions.handlers())
        let s = outcome(await d.handle(bytes(startArgs(cwd: tempDir().path), op: .sessionsStart), holder: sessionHolder()))
        XCTAssertEqual(code(s), .notGranted)
        let t = outcome(await d.handle(bytes(stopArgs(), op: .sessionsStop), holder: sessionHolder()))
        XCTAssertEqual(code(t), .notGranted)
        XCTAssertTrue(sinks.starts.isEmpty && sinks.stops.isEmpty)
    }

    // MARK: the first-use deadline (QA q1672 n1)

    /// The deadline is 120 s in the app.
    func testTheFirstUseDeadlineIs120Seconds() {
        XCTAssertEqual(ExtensionFirstUseModel.defaultDeadline, .seconds(120))
        let m = ExtensionFirstUseModel(store: ExtensionGrantStore(defaults: scratchDefaults("ext-actions-deadline"),
                                                                  center: NotificationCenter()), log: nil)
        XCTAssertEqual(m.deadline, .seconds(120))
    }

    /// Nobody answers in time: the caller gets false, nothing is stored, the question leaves the strip with its last
    /// caller, and the call is not_granted with a refused line whose reason is first_use_timeout; a later call asks again.
    func testAFirstUseNobodyAnswersTimesOut() async {
        let f = fixture(deadline: .milliseconds(100))
        let d = f.dispatch, data = bytes(stopArgs(), op: .sessionsStop), h = sessionHolder()
        let task = Task.detached { await d.handle(data, holder: h) }
        await waitForStrip(f.strip)
        await waitClear(f.strip, "the question left with its last caller at the deadline")
        let o = outcome(await task.value)
        XCTAssertEqual(code(o), .notGranted)
        XCTAssertTrue(f.sinks.stops.isEmpty)
        XCTAssertTrue(f.store.entry(ext, .actSessionsStop)?.answer == nil, "nothing stored")
        XCTAssertEqual(f.strip.waitingCount, 0)
        let last = f.audit.read(ext: ext, limit: 10).last
        XCTAssertEqual(last?.op, "sessions.stop")
        XCTAssertEqual(last?.outcome, "refused")
        XCTAssertEqual(last?.detail, ExtensionActions.firstUseTimeoutReason)
        // A later call asks again (a long deadline now, so the answer below is never raced by it).
        f.strip.deadline = .seconds(120)
        let again = Task.detached { await d.handle(data, holder: h) }
        await waitForStrip(f.strip)
        f.strip.answer(allow: true)
        let againOutcome = outcome(await again.value)
        XCTAssertEqual(againOutcome, Self.stopped)
        XCTAssertEqual(f.sinks.stops, ["api"])
    }

    /// The strip alone: a timed-out caller resolves false and stores nothing; an answer before the deadline wins and
    /// the deadline does nothing after it.
    func testTheStripsDeadlineResolvesFalse() async {
        let f = fixture(deadline: .milliseconds(100))
        let m = f.strip, h = holder()
        let late = Task { await m.requestFirstUse(holder: h, grant: .actAnswer) }
        await waitForStrip(m)
        await waitClear(m, "timed out")
        let lv = await late.value
        XCTAssertFalse(lv)
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == nil, "nothing stored")
        let inTime = Task { await m.requestFirstUse(holder: h, grant: .actAnswer) }
        await waitForStrip(m)
        m.answer(allow: true)
        let iv = await inTime.value
        XCTAssertTrue(iv)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(f.store.entry(ext, .actAnswer)?.answer == true, "the deadline after an answer changes nothing")
    }

    /// The ctl path refuses a group the form would not send as --group (an older dch here), so a start never lands in
    /// a group the caller did not name; the form closes and nothing spawns.
    func testCtlNewRefusesAGroupTheFormWouldNotSend() throws {
        let g = AgentSessionGroupMoveTests()
        let st = g.store([]), rec = AgentSessionGroupMoveTests.Launches(), c = g.controller(st, rec)
        let m = g.groupModel(st, c)
        defer { m.close() }
        let saved = (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow)
        defer { (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow) = saved }
        ControlSessions.model = { m }
        ControlSessions.islandStore = { st }
        ControlSessions.showWindow = { nil }
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 195, 9])
        let a: [String: ControlJSON] = ["agent": .string("shell"), "name": .string("api"), "cwd": .string("/Users/example/api")]
        try AgentWindowD1Tests().withNewSessionPrefs {
            XCTAssertThrowsError(try ControlSessions.new(a, group: "Work")) { e in
                XCTAssertEqual((e as? ControlError)?.message, "no group Work to start in")
            }
        }
        XCTAssertTrue(m.newSession == nil, "a refusal closes the form")
        XCTAssertEqual(rec.args.count, 0)
    }

    // MARK: X-ray's answer route

    /// The live route: Send's argv with the text on stdin and the asker told, only for an Open question of a session
    /// X-ray read; once answered it is no longer Open.
    func testXrayRouteRunsSendsAnswer() async {
        let saved = XrayPanels.run
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        defer { XrayPanels.run = saved; XrayPanels.probed = nil }
        let rec = XrayAnswerTests.Recorder((0, Data(#"{"answered":true}"#.utf8)))
        XrayPanels.run = rec.run
        let routes = XrayAnswerRoutes()
        let target = XrayTarget(name: "api", dir: "/Users/example/.dch")
        routes.record(target, XrayTasks.parse(XrayAnswerTests.out()))
        XCTAssertTrue(routes.isOpen("api", "OQ-7"))
        XCTAssertFalse(routes.isOpen("api", "OQ-1"), "an answered row is not Open")
        let none = await routes.answer(session: "api", qid: "OQ-1", text: "x", live: [])
        XCTAssertEqual(none, .notFound("the question is not open"))
        XCTAssertEqual(rec.calls.count, 0)
        let r = await routes.answer(session: "api", qid: "OQ-7", text: " 9090 ", live: ["api-qa"])
        XCTAssertEqual(r, .delivered)
        XCTAssertEqual(rec.calls.last?.args, ["--xray", "api", "--answer", "OQ-7", "-", "--json", "--notify", "api-qa"])
        XCTAssertEqual(rec.calls.last?.stdin, Data("9090".utf8))
        XCTAssertFalse(routes.isOpen("api", "OQ-7"))
        // A History record is never a route.
        var record = XrayTarget(name: "old", dir: nil)
        record.record = true
        routes.record(record, XrayTasks.parse(XrayAnswerTests.out()))
        XCTAssertFalse(routes.isOpen("old", "OQ-7"))
    }

    /// The panel's questions read is what fills the routes (XrayPanelModel.questions).
    func testAPanelsQuestionsReadFillsTheRoute() {
        let t = XrayTarget(name: "api-route-row", dir: "/Users/example/.dch")
        let p = XrayPanelModel(target: t, tab: .questions)
        p.takeQuestions((0, XrayAnswerTests.out()))
        XCTAssertTrue(XrayAnswerRoutes.shared.isOpen("api-route-row", "OQ-7"))
    }

    /// X-ray's gate: no header answer:true, or a dch below answerDch: unsupported, nothing runs.
    func testXrayRouteNeedsTheGate() async {
        let saved = XrayPanels.run
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 188, 9])
        defer { XrayPanels.run = saved; XrayPanels.probed = nil }
        let rec = XrayAnswerTests.Recorder((0, Data()))
        XrayPanels.run = rec.run
        let routes = XrayAnswerRoutes()
        routes.record(XrayTarget(name: "api", dir: "/Users/example/.dch"), XrayTasks.parse(XrayAnswerTests.out()))
        let old = await routes.answer(session: "api", qid: "OQ-7", text: "x", live: [])
        XCTAssertEqual(old, .unsupported("answering is off for this session"))
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        routes.record(XrayTarget(name: "api", dir: "/Users/example/.dch"),
                      XrayTasks.parse(XrayAnswerTests.out(header: #"{"schema":1,"source":"command","answer":false}"#)))
        let off = await routes.answer(session: "api", qid: "OQ-7", text: "x", live: [])
        XCTAssertEqual(off, .unsupported("answering is off for this session"))
        XCTAssertEqual(rec.calls.count, 0)
    }
}
