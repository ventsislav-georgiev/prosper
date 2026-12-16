import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2517 (operator report: the Questions pane's loader past 5 s while dch answers `--questions` in 0.04 s): a Questions
/// read never waits for the follow's first snapshot, for the open's other reads (the reader's snapshot ask beside the
/// follow) or for the top tab's poll. The follow is the fake seam (it sends nothing: its first snapshot is held), dch is a
/// fake runner or a fake `--requests` reader child, the clock is injected. No dch, no process, no window shown.
@MainActor
final class XrayQuestionsOwnSlotTests: XCTestCase {
    typealias Gate = XrayOpenFastTests.Gate
    typealias Q = XrayQuestionsTabTests

    /// The seams this class sets, put back after `body`: Questions on, follows on through `fake`.
    func withSeams(_ body: (XrayFollowTests.Fake, XrayPanels) async throws -> Void) async rethrows {
        let saved = (XrayPanels.questionsTab, XrayPanels.followOK, XrayPanels.follow, XrayPanels.probed)
        defer { (XrayPanels.questionsTab, XrayPanels.followOK, XrayPanels.follow, XrayPanels.probed) = saved }
        let fake = XrayFollowTests.Fake()
        XrayPanels.questionsTab = { true }
        XrayPanels.followOK = { true }
        XrayPanels.follow = fake.follow
        let panels = XrayPanels()   // held here: the panel keeps it weakly
        try await body(fake, panels)
    }

    /// A live, shown panel on Prompts (it fills from the follow) with the bottom pane on Questions.
    func panel(_ panels: XrayPanels, _ clock: Q.Clock) -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .prompts)
        p.now = { clock.t }
        p.paneState = { (true, true) }
        p.mtime = { _ in XrayChaptersTests.base }
        p.fromDch = { true }
        p.panels = panels
        p.below = { .questions }
        p.bottomFolded = { false }
        p.above = { true }
        return p
    }

    /// Bounded wait on a condition (1 ms steps, at most 5 s).
    func until(_ cond: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !cond(), Date() < end { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    /// Control of the trace: the open's own --questions answer lands as it comes, with the follow's first snapshot held:
    /// rows, ready, the drawer drawn, the follow still silent. Green at base too (the open's group takes each answer).
    func testTheOpensAnswerShowsWithTheFollowHeld() async {
        await withSeams { fake, ps in
            let gate = Gate(hold: []), clock = Q.Clock(), p = panel(ps, clock)
            gate.questions = (0, Q.out)
            p.read(dch: "/fake/dch", run: gate.run)
            await p.reading?.value
            XCTAssertEqual(fake.args.count, 1, "control: one follow started")
            XCTAssertTrue(p.follow?.state == nil, "control: the follow sent nothing")
            XCTAssertTrue(p.has(.questions))
            XCTAssertTrue(p.ready(.questions), "ready on its own answer")
            p.stop()
        }
    }

    /// The open's --questions read failed (exit 1) and the follow has sent no snapshot (Prompts waits for it, so the drawer
    /// is not drawn): the 2 s retry reads at 2 s and its answer shows and is ready, with the follow still silent. Red at
    /// base: the poll needed `loaded` (the follow's first snapshot), so Questions said Reading... until the follow's 10 s
    /// give-up; red without the poll's openStep (ready() needs loaded).
    func testARetryDoesNotWaitForTheFollowsFirstSnapshot() async {
        await withSeams { fake, ps in
            let gate = Gate(hold: []), clock = Q.Clock(), p = panel(ps, clock)
            gate.questions = (1, Data())
            p.read(dch: "/fake/dch", run: gate.run)
            await p.reading?.value
            XCTAssertTrue(p.answered && !p.loaded, "control: the open answered, the drawer waits for the follow")
            XCTAssertEqual(p.questionsFails, 1, "control: the open's read failed")
            XCTAssertTrue(p.loading(.questions), "control: Reading...")
            gate.questions = (0, Q.out)
            clock.t = XrayChaptersTests.base + 2
            p.tick()
            await p.questionsReading?.value
            XCTAssertEqual(gate.count("questions"), 2, "the retry at 2 s")
            XCTAssertTrue(p.follow?.state == nil, "control: the follow still sent nothing")
            XCTAssertTrue(p.has(.questions), "the rows show")
            XCTAssertTrue(p.loaded, "the answer draws the drawer, as the open's would")
            XCTAssertTrue(p.ready(.questions), "ready without the follow")
            p.stop()
        }
    }

    /// The open's reads still out (Tasks held, as the reader's snapshot ask beside a follow can take seconds), its
    /// --questions read failed: the 2 s retry starts beside the open's reads, and lands. Red at base: one read in flight
    /// (`reading`), so the retry waited for the slowest open read.
    func testARetryStartsBesideTheOpensReads() async {
        await withSeams { _, ps in
            let gate = Gate(hold: ["tasks"]), clock = Q.Clock(), p = panel(ps, clock)
            gate.questions = (1, Data())
            p.read(dch: "/fake/dch", run: gate.run)
            await until { p.questionsFails == 1 && gate.parkedCount == 1 }
            XCTAssertEqual(p.questionsFails, 1, "control: the open's questions read failed")
            XCTAssertTrue(p.reading != nil && !p.answered, "control: the open's Tasks read is still out")
            gate.questions = (0, Q.out)
            clock.t = XrayChaptersTests.base + 2
            p.tick()
            XCTAssertTrue(p.questionsReading != nil, "the retry starts beside the open's reads")
            await p.questionsReading?.value
            XCTAssertEqual(gate.count("questions"), 2)
            XCTAssertTrue(p.has(.questions) && p.ready(.questions), "shown and ready while Tasks is still out")
            XCTAssertTrue(p.reading != nil, "the open's read was left running")
            gate.release()
            await p.reading?.value
            p.stop()
        }
    }

    /// The local reader (dch 1.277.0): its snapshot ask beside the follow is held, the first --questions ask fails, the
    /// next answers at once. The 2 s retry goes to the reader beside the held snapshot and shows. Red at base: the retry
    /// waited for the open's group, i.e. the reader's snapshot.
    func testARetryOnTheReaderDoesNotWaitForItsSnapshot() async throws {
        try await withSeams { _, ps in
            XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 277, 0])
            final class Asks: @unchecked Sendable {
                let lock = NSLock(); var questions = 0
                func next() -> Int { lock.withLock { questions += 1; return questions } }
            }
            let asks = Asks()
            typealias L = XrayLocalReaderTests
            let spawns = L.Spawns {
                L.LocalChild { n, argv in
                    switch argv.dropFirst().first {
                    case "--json": nil   // the snapshot ask beside the follow: held
                    case "--questions": asks.next() == 1 ? L.answer(n, [], exit: 1)
                        : L.answer(n, [Q.header] + Q.rows + [Q.done])
                    case "--tasks": L.answer(n, [XrayPanelTasksTests.header] + XrayPanelTasksTests.rows + [XrayPanelTasksTests.done])
                    case "--memory": L.answer(n, XrayPanelTasksTests.memory)
                    default: L.answer(n, [], exit: 2, why: "refused")
                    }
                }
            }
            let panels = XrayPanels()
            panels.requests.spawn = spawns.spawn
            panels.requests.shimmed = { false }
            defer { panels.requests.windowClosed() }
            let clock = Q.Clock(), p = panel(panels, clock), cold = XrayRequestsTests.Cold()
            p.read(dch: "/fake/dch", run: cold.run)
            await until { p.questionsFails == 1 && spawns.children.last?.req(["api", "--json"]) != nil }
            XCTAssertEqual(p.questionsFails, 1, "control: the reader's first questions answer failed")
            XCTAssertTrue(p.reading != nil, "control: the snapshot ask is still out")
            clock.t = XrayChaptersTests.base + 2
            p.tick()
            XCTAssertTrue(p.questionsReading != nil, "the retry starts beside the held snapshot")
            await p.questionsReading?.value
            XCTAssertTrue(spawns.children.last?.req(["api", "--questions", "--json"]) != nil, "asked of the reader")
            XCTAssertTrue(cold.calls.allSatisfy { !$0.contains("--questions") }, "never cold")
            XCTAssertTrue(p.follow?.state == nil, "control: the follow sent nothing")
            XCTAssertTrue(p.has(.questions) && p.ready(.questions), "shown and ready before the snapshot and the follow")
            let c = try XCTUnwrap(spawns.children.last), n = try XCTUnwrap(c.req(["api", "--json"]))
            L.answer(n, [], exit: 1).forEach(c.push)   // the held snapshot ends (the follow fills Prompts)
            await p.reading?.value
            p.stop()
        }
    }

    /// A cancel (the panel hidden by a selection change, its stop) ends a Questions read in flight too. Red with cancel()
    /// leaving questionsReading.
    func testACancelEndsTheQuestionsRead() async {
        await withSeams { _, ps in
            let gate = Gate(hold: []), clock = Q.Clock(), p = panel(ps, clock)
            gate.questions = (1, Data())
            p.read(dch: "/fake/dch", run: gate.run)
            await p.reading?.value
            gate.hold = ["questions"]
            clock.t = XrayChaptersTests.base + 2   // the retry, before the follow's 10 s give-up
            p.tick()
            await until { gate.parkedCount == 1 }
            let t = p.questionsReading
            XCTAssertTrue(t != nil, "control: the 2 s retry is out")
            p.cancel()
            XCTAssertTrue(p.questionsReading == nil)
            XCTAssertEqual(t?.isCancelled, true, "the poll's task is cancelled (the product runner SIGTERMs its dch)")
            gate.release()
            await t?.value
            p.stop()
        }
    }

    /// An open whose reads a cancel left out (hidden before they answered): back, the open's reads run again together
    /// (readBoth, with Questions in it), not a lone Questions read that leaves the rest for the next tick. Red with the
    /// Questions slot taking a tick while the open is unanswered and nothing is out.
    func testAnUnansweredOpenRereadsQuestionsWithTheRest() async {
        await withSeams { fake, ps in
            let gate = Gate(hold: ["tasks", "memory", "questions"]), clock = Q.Clock(), p = panel(ps, clock)
            p.read(dch: "/fake/dch", run: gate.run)
            await until { gate.parkedCount == 3 }
            fake.send(1, XrayFollowTests.snapshot())   // the follow has its state: no 10 s give-up re-runs the open
            p.cancel()
            XCTAssertTrue(!p.answered && p.reading == nil, "control: the open left unanswered")
            gate.hold = []
            gate.release()
            gate.questions = (0, Q.out)
            clock.t = XrayChaptersTests.base + 40
            p.tick()
            XCTAssertTrue(p.reading != nil, "the open's reads start again")
            XCTAssertTrue(p.questionsReading == nil, "Questions goes with them, not alone")
            await p.reading?.value
            XCTAssertEqual(gate.count("questions"), 2, "the open's and the re-run's")
            XCTAssertTrue(p.has(.questions))
            p.stop()
        }
    }
}

extension XrayPanelModel {
    /// #2517 (rows): the top read and the Questions read in flight, both awaited.
    func reads() async {
        await reading?.value
        await questionsReading?.value
    }
}
