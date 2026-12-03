import XCTest
@testable import ProsperApp

/// #2380 (dch #856): a kept Questions answer that says "refreshing":true shows at once (its age as the stale line) and is
/// re-read at 0.5 s, 1 s, then 3 s after the previous answer (at most 3, none after the first answer without
/// refreshing). Fake runner, injected clock, ticks by hand: no dch, no timer, no wall clock.
@MainActor
final class XrayQuestionsRefreshTests: XCTestCase {
    typealias Q = XrayQuestionsTabTests
    typealias R = XrayQuestionsRetryTests

    /// The first Questions line with `extra` after "partial":false.
    nonisolated static func answer(_ extra: String, rows: [String] = Q.rows) -> Data {
        XrayPanelTasksTests.ndjson([Q.header.replacingOccurrences(of: #""partial":false"#, with: #""partial":false,"# + extra)]
                                   + rows + [Q.done])
    }
    nonisolated static let refreshing = answer(#""cached":true,"age":300,"refreshing":true"#)

    func panel(_ clock: Q.Clock) -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { clock.t }
        return p
    }

    /// An open panel (Questions shown) whose open read answered `r.questions`; `body` runs, then the panel stops.
    func opened(_ r: R.Runner, _ body: @MainActor (XrayPanelModel, Q.Clock) async -> Void) async {
        let gate = XrayPanels.questionsTab, was = XrayPanelModel.noteCounts
        defer { XrayPanels.questionsTab = gate; XrayPanelModel.noteCounts = was }
        XrayPanels.questionsTab = { true }
        XrayPanelModel.noteCounts = { _, _ in }
        let clock = Q.Clock(), p = panel(clock)
        p.paneState = { (true, true) }
        p.mtime = { _ in XrayChaptersTests.base }
        p.panels = XrayPanels()
        p.below = { .questions }
        p.read(dch: "/fake/dch", run: r.run)
        await p.reading?.value
        await body(p, clock)
        p.stop()
    }

    /// One tick at `s` seconds after the open; true when it started a --questions read (awaited).
    func tick(_ p: XrayPanelModel, _ clock: Q.Clock, _ r: R.Runner, _ s: Double) async -> Bool {
        let n = r.count("questions")
        clock.t = XrayChaptersTests.base + s
        p.tick()
        await p.reading?.value
        return r.count("questions") > n
    }

    /// The header parse: refreshing true / false / absent / malformed, with stale and cached alone.
    func testHeaderParse() {
        func h(_ extra: String) -> (stale: Bool, age: Int?, refreshing: Bool) {
            XrayPanelModel.staleHeader(Self.answer(extra))
        }
        XCTAssertTrue(h(#""cached":true,"age":7,"refreshing":true"#) == (false, 7, true), "refreshing: its age, no stale")
        XCTAssertTrue(h(#""cached":true,"age":7,"refreshing":false"#) == (false, nil, false))
        XCTAssertTrue(h(#""cached":true,"age":7"#) == (false, nil, false), "an exact cached answer is current")
        XCTAssertTrue(h(#""x":1"#) == (false, nil, false), "no keys: the old dch")
        XCTAssertTrue(h(#""cached":true,"age":7,"refreshing":"true""#) == (false, nil, false), "a string reads false")
        XCTAssertTrue(h(#""cached":true,"age":7,"refreshing":1"#) == (false, nil, false), "a number reads false")
        XCTAssertTrue(h(#""age":"7","refreshing":true"#) == (false, nil, true), "a bad age keeps refreshing")
        XCTAssertTrue(h(#""age":-1,"refreshing":true"#) == (false, nil, true), "a negative age is no age")
        XCTAssertTrue(h(#""cached":true,"age":300,"stale":true"#) == (true, 300, false), "stale alone is as before")
        XCTAssertTrue(h(#""age":300,"stale":true,"refreshing":true"#) == (true, 300, true))
        XCTAssertEqual(XrayPanelModel.parse(.questions, (0, Self.refreshing)).refreshing, true)
        XCTAssertEqual(XrayPanelModel.parse(.questions, (0, Self.refreshing)).outcome, .answer)
        XCTAssertEqual(XrayPanelModel.parse(.questions, (0, Q.out)).refreshing, false)
    }

    /// The three header shapes plus the old one: footer and sidebar count.
    func testFooterAndCountByShape() {
        let was = XrayPanelModel.noteCounts
        defer { XrayPanelModel.noteCounts = was }
        var noted = 0
        XrayPanelModel.noteCounts = { _, _ in noted += 1 }
        let p = panel(Q.Clock())
        p.takeQuestions((0, Self.refreshing))
        XCTAssertEqual(p.title(.questions), "Questions 2", "shown at once")
        XCTAssertEqual(p.questionsFooter, ["Updated 5m ago"], "refreshing: the age line")
        XCTAssertEqual(noted, 0, "a refreshing answer's count is not noted")
        p.takeQuestions((0, Self.answer(#""cached":true,"age":300"#)))
        XCTAssertEqual(p.questionsFooter, [], "exact cached: current")
        XCTAssertEqual(noted, 1, "and its count is noted")
        p.takeQuestions((0, Self.answer(#""cached":true,"age":300,"refreshing":true"#)))
        XCTAssertEqual(p.questionsFooter, ["Updated 5m ago"])
        p.takeQuestions((0, Self.answer(#""cached":true,"age":300,"refreshing":"yes""#)))
        XCTAssertEqual(p.questionsFooter, [], "a malformed refreshing reads false")
        XCTAssertEqual(noted, 2)
        p.takeQuestions((0, Self.answer(#""cached":true,"age":120,"stale":true"#)))
        XCTAssertEqual(p.questionsFooter, ["Updated 2m ago"], "stale alone: as before")
        XCTAssertEqual(noted, 2, "stale: no count")
        p.takeQuestions((0, Q.out))
        XCTAssertEqual(p.questionsFooter, [])
        XCTAssertEqual(noted, 3, "the old header: counted")
        p.takeQuestions((0, Self.refreshing))
        p.takeQuestions((0, Self.answer(#""refreshing":true"#, rows: [])))
        XCTAssertEqual(p.questionsFooter, ["Updated earlier"], "refreshing with no age")
    }

    /// 0.5 s, 1 s, then 3 s after the previous answer; the fourth read never comes before the 30 s poll; the cap is 3.
    func testRereadScheduleAndCap() async {
        let r = R.Runner((0, Self.refreshing))
        await opened(r) { p, clock in
            XCTAssertEqual(r.count("questions"), 1, "the open's read")
            XCTAssertEqual(p.questionsFooter, ["Updated 5m ago"])
            var a = await tick(p, clock, r, 0.4)
            XCTAssertFalse(a, "not due before 0.5 s")
            a = await tick(p, clock, r, 0.5)
            XCTAssertTrue(a, "the first re-read at 0.5 s")
            a = await tick(p, clock, r, 1.4)
            XCTAssertFalse(a, "1 s after the first re-read is 1.5")
            a = await tick(p, clock, r, 1.5)
            XCTAssertTrue(a, "the second, 1 s after the first")
            a = await tick(p, clock, r, 4.4)
            XCTAssertFalse(a)
            a = await tick(p, clock, r, 4.5)
            XCTAssertTrue(a, "the third, 3 s after the second")
            XCTAssertEqual(r.count("questions"), 4)
            for s in stride(from: 5.0, through: 34.0, by: 1) {
                let more = await tick(p, clock, r, s)
                XCTAssertFalse(more, "at most 3 re-reads: nothing at \(s) s")
            }
            a = await tick(p, clock, r, 34.5)
            XCTAssertTrue(a, "the 30 s poll, from the last read")
            XCTAssertEqual(r.count("questions"), 5)
            a = await tick(p, clock, r, 35)
            XCTAssertTrue(a, "the poll's answer is a refreshing one again: its own chain, 0.5 s on")
        }
    }

    /// Each re-read answer replaces the rows; the first one without refreshing ends the chain and drops the line.
    func testRereadReplacesRowsAndStopsAtTheFreshAnswer() async {
        let r = R.Runner((0, Self.refreshing))
        await opened(r) { p, clock in
            XCTAssertTrue(p.questions != nil)
            r.questions = (0, Self.answer(#""cached":true,"age":90,"refreshing":true"#, rows: [Q.rows[0]]))
            var a = await tick(p, clock, r, 0.5)
            XCTAssertTrue(a)
            XCTAssertEqual(p.title(.questions), "Questions 1", "replaced by the re-read's rows")
            XCTAssertEqual(p.questionsFooter, ["Updated 1m ago"])
            r.questions = (0, Self.answer(#""cached":true,"age":0"#, rows: [Q.rows[0], Q.rows[2], Q.rows[3]]))
            a = await tick(p, clock, r, 1.5)
            XCTAssertTrue(a)
            XCTAssertEqual(p.title(.questions), "Questions 2", "the fresh answer's rows (two pending)")
            XCTAssertEqual(p.questionsFooter, [])
            for s in [2.5, 4.5, 5.5, 10] {
                let more = await tick(p, clock, r, s)
                XCTAssertFalse(more, "no re-read after an answer without refreshing")
            }
        }
    }

    /// No re-read without refreshing: stale alone, exact cached, the old header; and none after a failed read.
    func testNoRereadWithoutRefreshing() async {
        for body in [Self.answer(#""cached":true,"age":300,"stale":true"#), Self.answer(#""cached":true,"age":3"#), Q.out,
                     Self.answer(#""refreshing":"true""#)] {
            let r = R.Runner((0, body))
            await opened(r) { p, clock in
                for s in [0.5, 1.5, 4.5, 10, 29] {
                    let more = await tick(p, clock, r, s)
                    XCTAssertFalse(more, "no re-read at \(s) s")
                }
                XCTAssertEqual(r.count("questions"), 1)
            }
        }
        let r = R.Runner((0, Self.refreshing))
        await opened(r) { p, clock in
            r.questions = (1, Data())
            var a = await tick(p, clock, r, 0.5)
            XCTAssertTrue(a, "the re-read runs and fails")
            r.questions = (0, Self.refreshing)
            a = await tick(p, clock, r, 1.5)
            XCTAssertFalse(a, "a failure ends the chain (the 2 s retry is the failure's)")
        }
    }

    /// A hidden bottom pane leaves no re-read pending; shown again, no re-read comes. One read in flight at a time.
    func testHideLeavesNoPendingAndOneInFlight() async {
        let r = R.Runner((0, Self.refreshing))
        await opened(r) { p, clock in
            var shown = false
            p.below = { shown ? .questions : nil }
            var a = await tick(p, clock, r, 0.6)
            XCTAssertFalse(a, "hidden: no re-read")
            shown = true
            a = await tick(p, clock, r, 0.7)
            XCTAssertFalse(a, "shown again: the pending re-read was dropped")
            XCTAssertEqual(r.count("questions"), 1)
        }
        let r2 = R.Runner((0, Self.refreshing))
        await opened(r2) { p, clock in
            clock.t = XrayChaptersTests.base + 0.5
            p.tick()
            p.tick()
            await p.reading?.value
            XCTAssertEqual(r2.count("questions"), 2, "two ticks, one read in flight")
            p.questionsRefreshAt = clock.t.addingTimeInterval(0.5)
            p.cancel()
            XCTAssertTrue(p.questionsRefreshAt == nil, "a cancel leaves no re-read pending")
        }
    }
}
