import XCTest
@testable import ProsperApp

/// #2210 (operator 2026-11-30: "it is strange why does it say questions unavailable ... make this working robust and
/// fast"): one failed or empty `--questions` read no longer ends the poll. A failure keeps the last rows and is read
/// again at 2, 5, then 15 s, then every 30 s, only while the bottom pane shows Questions; a refusal (exit 2) says
/// unavailable at once and keeps the 30 s poll; an empty list says "No questions" and keeps polling; dch #789's
/// "stale":true,"age":N shows the rows plus "Updated <age> ago". A fake runner answers by form (no dch, no process, no
/// window, no wall clock); the rows count dch reads, not time.
@MainActor
final class XrayQuestionsRetryTests: XCTestCase {
    typealias Q = XrayQuestionsTabTests
    nonisolated static let empty = XrayPanelTasksTests.ndjson([Q.header, #"{"done":true,"count":0,"dropped":0}"#])

    /// The Questions answer can change between reads; every read's form is counted.
    final class Runner: @unchecked Sendable {
        private let lock = NSLock()
        private var _forms: [String] = []
        private var _questions: (status: Int32, out: Data)
        init(_ q: (status: Int32, out: Data)) { _questions = q }
        var questions: (status: Int32, out: Data) {
            get { lock.withLock { _questions } }
            set { lock.withLock { _questions = newValue } }
        }
        func count(_ f: String) -> Int { lock.withLock { _forms.filter { $0 == f }.count } }
        var run: XrayPanels.Run {
            { [self] _, a, _ in
                let f = XrayOpenFastTests.Gate.form(a)
                let q: (status: Int32, out: Data) = lock.withLock { _forms.append(f); return _questions }
                return f == "tasks" ? (0, XrayPanelTasksTests.tasksOut) : f == "memory" ? XrayChaptersTests.mem
                    : f == "questions" ? q : XrayChaptersTests.chapters
            }
        }
    }

    func panel() -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        return p
    }

    /// An open panel whose bottom pane shows (or hides) Questions, the seam on; `body` gets it after the open's reads.
    func opened(_ r: Runner, shown: Bool = true, _ body: (XrayPanelModel, Q.Clock) async throws -> Void) async rethrows {
        let gate = XrayPanels.questionsTab
        defer { XrayPanels.questionsTab = gate }
        XrayPanels.questionsTab = { true }
        let clock = Q.Clock(), p = panel()
        p.now = { clock.t }
        p.paneState = { (true, true) }
        p.mtime = { _ in XrayChaptersTests.base }
        p.panels = XrayPanels()
        p.below = { shown ? .questions : nil }
        p.bottomFolded = { false }   // #2392: a folded shared bottom pane polls Questions; not this row's case
        p.read(dch: "/fake/dch", run: r.run)
        await p.reading?.value
        try await body(p, clock)
        p.stop()
    }

    /// Ticks each second from `from` to `to`; the seconds at which a --questions read started.
    func ticks(_ p: XrayPanelModel, _ clock: Q.Clock, _ r: Runner, _ from: Int, _ to: Int) async -> [Int] {
        var at: [Int] = []
        for s in from...to {
            let n = r.count("questions")
            clock.t = XrayChaptersTests.base + Double(s)
            p.tick()
            await p.reading?.value
            if r.count("questions") > n { at.append(s) }
        }
        return at
    }

    /// A failed open read stays Reading… (the loader) and is read again at 2, 5, 15 s, then every 30 s; only after the
    /// retries with no answer ever does it say unavailable; the next success shows the rows. Red at base: the tick never
    /// read --questions again (asked needed questions != nil, XrayPoller.swift:72), and the open's failure said
    /// "Questions unavailable" at once (XrayPoller.swift:203).
    func testTransientFailureThenSuccessShowsRows() async {
        let r = Runner((1, Data()))
        await opened(r) { p, clock in
            XCTAssertEqual(r.count("questions"), 1, "the open's read")
            XCTAssertTrue(p.loading(.questions), "no answer yet: Reading…, never unavailable after one failure")
            XCTAssertEqual(p.emptyLines(.questions), [XrayPanelModel.reading])
            let a = await ticks(p, clock, r, 1, 21)
            XCTAssertEqual(a, [2, 7], "2 s, then 5 s after it")
            XCTAssertEqual(p.emptyLines(.questions), [XrayPanelModel.reading], "three failures: still Reading…")
            let b = await ticks(p, clock, r, 22, 82)
            XCTAssertEqual(b, [22, 52, 82], "15 s, then the 30 s cadence")
            XCTAssertEqual(p.emptyLines(.questions), ["Questions unavailable"], "the retries ran out with no answer ever")
            r.questions = (0, Q.out)
            let c = await ticks(p, clock, r, 83, 112)
            XCTAssertEqual(c, [112], "still polled at 30 s")
            XCTAssertTrue(p.has(.questions))
            XCTAssertEqual(p.title(.questions), "Questions 2")
            XCTAssertEqual(p.questionsFails, 0, "an answer resets the backoff")
        }
    }

    /// A failed poll after rows keeps them (and their count), and is retried at 2 s. Red at base: put(\.questions, nil).
    func testFailureAfterRowsKeepsThem() async {
        let r = Runner((0, Q.out))
        await opened(r) { p, clock in
            XCTAssertTrue(p.has(.questions))
            r.questions = (1, Data())
            let a = await ticks(p, clock, r, 1, 30)
            XCTAssertEqual(a, [30])
            XCTAssertTrue(p.questions != nil, "the last good rows stay")
            XCTAssertEqual(p.title(.questions), "Questions 2")
            XCTAssertFalse(p.unavailable.contains(.questions))
            r.questions = (-1, Data())   // a timeout
            let b = await ticks(p, clock, r, 31, 32)
            XCTAssertEqual(b, [32], "retried after 2 s")
            XCTAssertTrue(p.questions != nil)
        }
    }

    /// An empty list is a known "No questions" and the poll goes on; rows that come later show. Red at base: questions
    /// nil stopped the poll (asked).
    func testEmptyListKeepsPolling() async {
        let r = Runner((0, Self.empty))
        await opened(r) { p, clock in
            XCTAssertFalse(p.has(.questions))
            XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session."])
            let a = await ticks(p, clock, r, 1, 30)
            XCTAssertEqual(a, [30], "the 30 s poll")
            r.questions = (0, Q.out)
            _ = await ticks(p, clock, r, 31, 100)
            XCTAssertTrue(p.has(.questions), "the new rows show")
        }
    }

    /// An older dch's refusal (exit 2, bad usage) says unavailable at once, with no fast retry, and is polled at 30 s.
    func testRefusalSaysUnavailable() async {
        let r = Runner((2, Data("dch: bad usage: --questions\n".utf8)))
        await opened(r) { p, clock in
            XCTAssertEqual(p.emptyLines(.questions), ["Questions unavailable"])
            XCTAssertFalse(p.loading(.questions))
            let a = await ticks(p, clock, r, 1, 30)
            XCTAssertEqual(a, [30], "no 2/5/15 s retries for a refusal, the 30 s poll only")
            XCTAssertEqual(p.questionsFails, 0)
        }
    }

    /// While the bottom pane does not show Questions a failed read gets no retry (no read at all); shown again, it reads
    /// at the next tick.
    func testHiddenTabDoesNotRetry() async {
        let r = Runner((1, Data()))
        await opened(r, shown: false) { p, clock in
            XCTAssertEqual(r.count("questions"), 1, "the open's read")
            let a = await ticks(p, clock, r, 1, 60)
            XCTAssertEqual(a, [], "hidden: no retry")
            p.below = { .questions }
            let b = await ticks(p, clock, r, 61, 61)
            XCTAssertEqual(b, [61], "shown: read at once")
        }
    }

    /// dch #789: "stale":true and "age" in the header show the rows plus "Updated 5m ago"; a fresh answer drops the
    /// line; an older dch (no keys) reads fresh; stale with no or a bad age says "Updated earlier". A stale read is
    /// no sidebar count.
    func testStaleAgeShowsRowsAndTheLine() {
        let was = XrayPanelModel.noteCounts
        defer { XrayPanelModel.noteCounts = was }
        var noted = 0
        XrayPanelModel.noteCounts = { _, _ in noted += 1 }
        let p = panel()
        func stale(_ extra: String) -> Data {
            XrayPanelTasksTests.ndjson([Q.header.replacingOccurrences(of: #""partial":false"#, with: #""partial":false,"# + extra)]
                                       + Q.rows + [Q.done])
        }
        p.takeQuestions((0, stale(#""stale":true,"age":300"#)))
        XCTAssertTrue(p.has(.questions))
        XCTAssertEqual(p.title(.questions), "Questions 2")
        XCTAssertEqual(p.questionsFooter, ["Updated 5m ago"])
        XCTAssertEqual(noted, 0, "a cached answer is no count")
        p.takeQuestions((0, Q.out))
        XCTAssertEqual(p.questionsFooter, [], "an older dch's header (no stale key): fresh")
        XCTAssertEqual(noted, 1)
        p.takeQuestions((0, stale(#""stale":true"#)))
        XCTAssertEqual(p.questionsFooter, ["Updated earlier"])
        p.takeQuestions((0, stale(#""stale":true,"age":-5"#)))
        XCTAssertEqual(p.questionsFooter, ["Updated earlier"], "a negative age is no age")
        p.takeQuestions((0, stale(#""stale":false,"age":300"#)))
        XCTAssertEqual(p.questionsFooter, [])
    }

    /// #2215 (QA n1): after an answer, failures keep the rows with no line through the 2/5/15 s retries; the fourth
    /// failure (past them) says "Updated <age> ago" from the last good answer's time; the next answer clears it, and
    /// later failures count from that newer answer (52 s: "1m", not the first answer's 134 s "2m"). Red at base: no
    /// failure ever set questionsStaleSince (XrayPoller.swift:149, only the 2210 unavailable check), footer [].
    func testFailurePastTheRetriesSaysTheAnswersAge() async {
        let r = Runner((0, Q.out))
        await opened(r) { p, clock in
            XCTAssertEqual(p.questionsFooter, [])
            r.questions = (1, Data())
            let a = await ticks(p, clock, r, 1, 37)
            XCTAssertEqual(a, [30, 32, 37], "three failures: the retries")
            XCTAssertEqual(p.questionsFooter, [], "no line during the 2/5/15 s retries")
            let b = await ticks(p, clock, r, 38, 52)
            XCTAssertEqual(b, [52], "the fourth failure, past the retries")
            XCTAssertEqual(p.questionsFooter, ["Updated 1m ago"], "the rows say how old they are")
            XCTAssertEqual(p.title(.questions), "Questions 2", "the rows stay")
            r.questions = (0, Q.out)
            let c = await ticks(p, clock, r, 53, 82)
            XCTAssertEqual(c, [82])
            XCTAssertEqual(p.questionsFooter, [], "the next answer clears it")
            r.questions = (3, Data())   // exit 3: stdout write
            let d = await ticks(p, clock, r, 83, 133)
            XCTAssertEqual(d, [112, 114, 119])
            XCTAssertEqual(p.questionsFooter, [], "retries again: no line")
            _ = await ticks(p, clock, r, 134, 134)
            XCTAssertEqual(p.questionsFooter, ["Updated 1m ago"], "from the newer answer (82 s), not the open's")
        }
    }

    /// #2215: a kept "No questions" (an empty list) past the retries says its age under the line too (a false none
    /// says so). Red at base: emptyLines gave the "No questions" line alone (XrayPanel.swift:1053).
    func testEmptyListPastTheRetriesSaysItsAge() async {
        let r = Runner((0, Self.empty))
        await opened(r) { p, clock in
            r.questions = (-1, Data())   // a timeout
            _ = await ticks(p, clock, r, 1, 37)
            XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session."], "retries: no line")
            _ = await ticks(p, clock, r, 38, 200)
            XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session.", "Updated 3m ago"])
        }
    }

    /// #2215 (QA INFO 1): "stale":true with an age of the wrong type is still stale ("Updated earlier"). Red at base:
    /// one Decodable for both keys (XrayPanel.swift:636) threw on the string, so stale read false and the footer was [].
    func testStaleWithABadAgeIsStillStale() {
        let h = #"{"schema":1,"session":"api","source":"command","title":"example questions","partial":false,"cached":true,"age":"300","stale":true}"#
        XCTAssertTrue(XrayPanelModel.staleHeader(XrayPanelTasksTests.ndjson([h, Q.done])) == (true, nil, false))
        let p = panel()
        p.takeQuestions((0, XrayPanelTasksTests.ndjson([h] + Q.rows + [Q.done])))
        XCTAssertEqual(p.questionsFooter, ["Updated earlier"])
        let s = #"{"schema":1,"source":"command","partial":false,"age":300,"stale":"true"}"#
        XCTAssertTrue(XrayPanelModel.staleHeader(XrayPanelTasksTests.ndjson([s, Q.done])) == (false, nil, false), "only a boolean true is stale")
    }

    /// #2215: dch 1.231.0's exact headers (dch.c xr_qs_print, xray.c xr_tasks_print): a stale kept answer carries the
    /// failed run's warn, and a kept empty list's source is "none"; both are answers, never failures. A fresh kept one
    /// ("cached", "age", no stale) is a plain answer. Red at base: the stale empty one read as .failed
    /// (XrayPanel.swift:618: empty, source none, warn), so it stayed Reading… and was retried at 2 s.
    func testDchStaleShapesAreAnswers() {
        let rows = #"{"schema":1,"session":"api","session_id":"s-1","source":"command","title":"example questions","partial":false,"cached":true,"age":200,"stale":true,"warn":"questions_command: exit 1"}"#
        let none = #"{"schema":1,"session":"api","session_id":"s-1","source":"none","title":null,"partial":false,"cached":true,"age":200,"stale":true,"warn":"questions_command: stopped early after 5 s"}"#
        let fresh = #"{"schema":1,"session":"api","session_id":"s-1","source":"command","title":"example questions","partial":false,"cached":true,"age":3}"#
        let empty = #"{"done":true,"count":0,"dropped":0}"#
        let was = XrayPanelModel.noteCounts
        defer { XrayPanelModel.noteCounts = was }
        XrayPanelModel.noteCounts = { _, _ in }   // the fresh one's sidebar count goes nowhere
        let withRows = XrayPanelTasksTests.ndjson([rows] + Q.rows + [Q.done]), noRows = XrayPanelTasksTests.ndjson([none, empty])
        XCTAssertEqual(XrayPanelModel.parse(.questions, (0, withRows)).outcome, .answer)
        XCTAssertEqual(XrayPanelModel.parse(.questions, (0, noRows)).outcome, .answer, "a stale kept empty list")
        XCTAssertEqual(XrayPanelModel.parse(.questions, (0, XrayPanelTasksTests.ndjson([fresh] + Q.rows + [Q.done]))).outcome, .answer)
        let p = panel()
        p.takeQuestions((0, withRows))
        XCTAssertEqual(p.title(.questions), "Questions 2")
        XCTAssertEqual(p.questionsFooter, ["Updated 3m ago"])
        p.takeQuestions((0, noRows))
        XCTAssertFalse(p.has(.questions))
        XCTAssertEqual(p.questionsFails, 0, "an answer, not a failure")
        XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session.", "Updated 3m ago"])
        for _ in 0...3 { p.takeQuestions((1, Data())) }   // past the retries: still the kept answer's own age
        XCTAssertEqual(p.emptyLines(.questions), ["No questions in this session.", "Updated 3m ago"])
        p.takeQuestions((0, XrayPanelTasksTests.ndjson([fresh] + Q.rows + [Q.done])))
        XCTAssertEqual(p.questionsFooter, [], "fresh kept: no line")
    }

    /// The outcomes, from parse: exit 2 and another schema are refusals; other exits, a timeout, over the cap, no
    /// header and dch's "source":"none" with a warn are failures; rows, an empty list and "none" with no warn answer.
    func testOutcomes() {
        func o(_ s: Int32, _ d: Data) -> XrayParsed.Outcome { XrayPanelModel.parse(.questions, (s, d)).outcome }
        XCTAssertEqual(o(2, Data()), .refused)
        XCTAssertEqual(o(0, XrayPanelTasksTests.ndjson([#"{"schema":2}"#] + Q.rows + [Q.done])), .refused)
        for s: Int32 in [1, 3, 4, 7, -1, XrayPanels.overCap] { XCTAssertEqual(o(s, Q.out), .failed, "exit \(s)") }
        XCTAssertEqual(o(0, Data("not json".utf8)), .failed, "no header")
        let failed = #"{"schema":1,"session":"api","source":"none","partial":false,"warn":"questions_command: exit 1"}"#
        XCTAssertEqual(o(0, XrayPanelTasksTests.ndjson([failed, Q.done])), .failed, "dch's own failure line")
        let none = #"{"schema":1,"session":"api","source":"none","partial":false}"#
        XCTAssertEqual(o(0, XrayPanelTasksTests.ndjson([none, Q.done])), .answer, "no command or no row: an empty answer")
        XCTAssertEqual(o(0, Self.empty), .answer)
        XCTAssertEqual(o(0, Q.out), .answer)
        XCTAssertEqual(XrayPanelModel.parse(.tasks, (2, Data())).outcome, .refused, "#2268: Tasks reads set it too")
        XCTAssertEqual(XrayPanelModel.parse(.memory, (2, Data())).outcome, .answer, "never a Memory read")
    }
}
