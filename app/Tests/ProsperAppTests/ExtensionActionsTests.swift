import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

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
    }

    private func fixture(rate: Int = ExtensionActions.answersPerMinute) -> Fixture {
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-actions"), center: NotificationCenter())
        let audit = ExtensionAuditLog(directory: tempDir(), now: { Self.fixed })
        let strip = ExtensionFirstUseModel(store: store, log: audit)
        strip.titleFor = { $0 == "com.example.board" ? "Board" : nil }
        let sinks = FakeSinks(), clock = Clock()
        let actions = ExtensionActions(grants: store, audit: audit, sinks: sinks,
                                       firstUse: { h, g in await strip.requestFirstUse(holder: h, grant: g) },
                                       answerRate: ExtensionActionRate(limit: rate, now: { clock.now }))
        let d = ExtensionXPCDispatch(grants: store, audit: audit, handlers: actions.handlers())
        return Fixture(dispatch: d, store: store, audit: audit, strip: strip, sinks: sinks, clock: clock)
    }

    private func holder(_ id: String? = nil, trusted: Bool = true, system: Bool = false) -> GrantHolder {
        GrantHolder(id: id ?? ext, trusted: trusted, isSystem: system, requested: [.feedQuestions, .actAnswer])
    }

    private func args(_ session: String = "api", _ qid: String = "OQ-7", _ text: String = "9090") -> JSONValue {
        .object(["session": .string(session), "qid": .string(qid), "text": .string(text)])
    }

    private func bytes(_ a: JSONValue) -> Data {
        (try? Envelope.request(Request(id: "r1", op: .questionsAnswer, args: a)).encoded()) ?? Data()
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
    private func askNoStrip(_ f: Fixture, _ a: JSONValue, holder h: GrantHolder? = nil,
                            file: StaticString = #filePath, line: UInt = #line) async -> Reply.Outcome? {
        let d = f.dispatch, data = bytes(a), who = h ?? holder()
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
        XCTAssertEqual(outcome(await task.value), Self.delivered)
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
        XCTAssertEqual(code(outcome(await task.value)), .notGranted)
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
        XCTAssertEqual(outcome(await first.value), Self.delivered)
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
        XCTAssertEqual(outcome(await task.value), Self.delivered)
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

    /// The dispatch lets a pending first use through only for a self-gated op with a handler: sessions.stop (3b, no
    /// gate of its own) is still refused before its handler.
    func testOnlySelfGatedOpsPassAPendingFirstUse() async {
        XCTAssertEqual(ExtensionXPCDispatch.selfGated, [.questionsAnswer])
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-actions-gate"), center: NotificationCenter())
        let ran = ReplyBox()
        let d = ExtensionXPCDispatch(grants: store, audit: nil, handlers: [
            .sessionsStop: { _, _ in ran.set(Data([1])); return .success(.null) },
        ])
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.actSessionsStop, .actAnswer])
        let stop = outcome(await d.handle((try? Envelope.request(Request(id: "s", op: .sessionsStop,
                                                                          args: .object(["name": .string("api")]))).encoded()) ?? Data(),
                                          holder: h))
        XCTAssertEqual(code(stop), .notGranted)
        XCTAssertTrue(ran.value == nil)
        let answer = outcome(await d.handle(bytes(args()), holder: h))
        XCTAssertEqual(code(answer), .notGranted, "no answer handler: refused, not unsupported")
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
