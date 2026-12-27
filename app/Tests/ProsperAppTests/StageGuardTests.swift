import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3110: a program comes to the front while Prosper works in it or just after. Who is in front is made up: no program is
/// activated and no event leaves this process.
final class StageGuardTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let app = StageAppID(pid: 100, started: 1000), a = StagePoint(x: 100, y: 100), b = StagePoint(x: 180, y: 260)
    private var hand: StageHand { StageHand(app: app, window: 1000, rect: Rig.inside) }
    private func text(_ s: String) -> StageInput { .text(StageText(s)) }
    private func strikes(_ s: String) -> [StageEvent] { s.flatMap { [.press(StageKey($0)), .lift(StageKey($0))] } }

    /// One app with one window on the invisible display, the start over, and a guard that outlasts the row.
    private func rig(_ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try Rig { ($0.apps.settle, $0.apps.after) = (0, 30); change(&$0) }
        rig.open()
        return rig
    }
    /// The same after a request that is over.
    private func worked(_ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try rig(change)
        XCTAssertEqual(rig.ask(1, .input(hand, text("a"))), .done(1))
        return rig
    }
    private func given(_ rig: Rig) -> [String] { rig.runner.asked("front") }
    /// The answer comes first, then the front goes back, then this news: rows that ask who was given the front wait for it.
    private func hearsTaken(_ rig: Rig, isPaused: Bool, line: UInt = #line) {
        rig.heard("in front, paused \(isPaused)", line: line) { $0 == .tookFront(self.app, isPaused: isPaused) }
    }
    /// All the news of it so far: whether it was paused, for each time.
    private func taken(_ rig: Rig) -> [Bool] {
        while rig.hear(0.1) != nil {}
        return rig.news.compactMap { news -> Bool? in if case .tookFront(let id, let isPaused) = news, id == app { isPaused } else { nil } }
    }
    /// The guard has looked at what is there now.
    private func looked(_ rig: Rig, line: UInt = #line) {
        let before = rig.runner.frontQuestions
        rig.until("two looks", line: line) { rig.runner.frontQuestions >= before + 2 }
    }
    private func assertNobodyLooks(_ rig: Rig, _ what: String, line: UInt = #line) {
        usleep(50_000)   // the look that was on its way
        let before = rig.runner.frontQuestions
        usleep(150_000)
        XCTAssertEqual(rig.runner.frontQuestions, before, what, line: line)
    }
    /// It came to the front twice in the time after a request.
    private func paused() throws -> Rig {
        let rig = try worked()
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: false)
        looked(rig)
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: true)
        return rig
    }

    // MARK: The first time

    func testTakenInTheMiddleOfAText() throws {
        let rig = try rig { $0.apps.pace = 1 }
        rig.runner.afterEvent { [weak rig] in if $0 == 5 { rig?.runner.change { $0.front = 100 } } }
        XCTAssertEqual(rig.ask(2, .input(hand, text("abcdef"))), .partly(3, .tookFront), "found while the third key was down, or right after")
        XCTAssertFalse(rig.news.contains(.tookFront(app, isPaused: false)), "the answer comes first")
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(rig.runner.events, strikes("abc"), "the key that was down came up")
        XCTAssertEqual(given(rig), ["front 90"])
        XCTAssertEqual(rig.ask(3, .input(hand, text("b"))), .done(1), "the first time pauses nothing")
    }

    func testTakenInTheMiddleOfADragLetsTheButtonGo() throws {
        let rig = try rig()
        rig.runner.afterEvent { [weak rig] in if $0 == 6 { rig?.runner.change { $0.front = 100 } } }
        XCTAssertEqual(rig.ask(2, .input(hand, .drag(from: a, to: b))), .partly(0, .tookFront))
        XCTAssertEqual(rig.runner.events.count, 7)
        XCTAssertEqual(rig.runner.events.last, .mouse(.up, StagePoint(x: 120, y: 140), clicks: 1, isDrag: true))
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 90"])
        XCTAssertEqual(rig.ask(3, .input(hand, .click(a, clicks: 1))), .done(1))
        XCTAssertEqual(rig.runner.events.count { $0 == .active }, 2, "it is not the active one any more")
    }

    /// The watch ends the request while a key or the button is down: that one goes out whole, so it counts, and whoever sends
    /// the rest does not send it twice.
    func testAKeyOrAClickThatWasDownCounts() throws {
        for (input, count) in [(text("abc"), 1), (.click(a, clicks: 1), 1), (.drag(from: a, to: b), 0)] as [(StageInput, UInt32)] {
            let rig = try rig { $0.apps.pace = 1 }
            rig.runner.afterEvent { [weak rig] _ in
                if rig?.runner.events.last?.release != nil { rig?.runner.change { $0.front = 100 } }   // it is down
            }
            XCTAssertEqual(rig.ask(2, .input(hand, input)), .partly(count, .tookFront), "\(input)")
            XCTAssertEqual(rig.runner.events.last?.isRelease, true)
        }
    }

    /// The person went to another program since the start.
    func testTheFrontGoesBackToWhereThePersonIsNow() throws {
        let rig = try rig { $0.apps.guarding = 60 }
        rig.runner.change { $0.processes[95] = 950; $0.front = 95 }
        rig.runner.afterEvent { [weak rig] in if $0 == 1 { rig?.runner.change { $0.front = 100 } } }
        guard case .partly(_, .tookFront)? = rig.ask(2, .input(hand, text("abc"))) else { return XCTFail("not ended") }
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 95"])
    }

    /// The next event would come 5 s later.
    func testTheWatchDoesNotWaitForTheNextEvent() throws {
        let rig = try rig { $0.apps.pace = 20 }, start = Date()
        rig.runner.afterEvent { [weak rig] in if $0 == 2 { rig?.runner.change { $0.front = 100 } } }
        XCTAssertEqual(rig.ask(2, .input(hand, .click(a, clicks: 1))), .partly(0, .tookFront))
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertEqual(rig.runner.events, [.active, .focus])
    }

    func testTakenBetweenTwoLooksIsFoundBeforeTheNextEvent() throws {
        let rig = try rig { $0.apps.guarding = 60 }
        rig.runner.afterEvent { [weak rig] in if $0 == 5 { rig?.runner.change { $0.front = 100 } } }
        XCTAssertEqual(rig.ask(2, .input(hand, text("abcdef"))), .partly(3, .tookFront))
        XCTAssertEqual(rig.runner.events, strikes("abc"))
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 90"])
        XCTAssertEqual(taken(rig), [false])
    }

    func testTakenAfterTheEndAndFoundByTheNextRequest() throws {
        let rig = try worked { $0.apps.guarding = 60 }
        rig.runner.change { $0.front = 100 }
        XCTAssertEqual(rig.ask(2, .input(hand, text("b"))), .refused(.inFront))
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 90"])
        XCTAssertEqual(taken(rig), [false])
        XCTAssertEqual(rig.ask(3, .input(hand, text("b"))), .done(1))
        XCTAssertEqual(rig.runner.events, strikes("ab"))
    }

    func testTakenInTheSecondAfterTheEnd() throws {
        let rig = try worked()
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 90"])
        XCTAssertEqual(taken(rig), [false])
        XCTAssertEqual(rig.runner.events, strikes("a"))
    }

    /// In its first second the start has its own rule (`giveFrontBack`); the two together give the front back once.
    func testTakenRightAfterTheStartIsGivenBackOnce() throws {
        let rig = try worked { $0.apps.settle = 60 }
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 90"])
        looked(rig)
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: true)
        usleep(100_000)
        XCTAssertEqual(given(rig), ["front 90"])
    }

    /// Only the guard does it then: a front that the rule of the start gave back would be told to nobody.
    func testTheRuleOfTheStartRestsWhileTheGuardLooks() throws {
        let rig = try worked { ($0.apps.settle, $0.apps.guarding) = (60, 60) }
        rig.runner.change { $0.front = 100 }
        usleep(150_000)   // many looks of the start
        XCTAssertEqual(given(rig), [])
        XCTAssertEqual(rig.ask(2, .input(hand, text("b"))), .refused(.inFront))
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 90"])
        XCTAssertEqual(taken(rig), [false])
    }

    func testTheProgramBeforeHasEndedOrItsPidIsAnothers() throws {
        for time in [nil, 901] as [UInt64?] {
            let rig = try worked()
            rig.runner.change { $0.processes[90] = time; $0.front = 100 }
            hearsTaken(rig, isPaused: false)
            looked(rig)
            XCTAssertEqual(given(rig), [])
        }
    }

    func testInFrontFromTheBeginningIsThePersonsDoing() throws {
        let rig = try rig()
        rig.runner.change { $0.front = 100 }
        XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .refused(.inFront))
        assertNobodyLooks(rig, "nothing was sent")
        XCTAssertEqual(given(rig), [])
        XCTAssertEqual(taken(rig), [])
        XCTAssertEqual(rig.runner.events, [])
    }

    // MARK: The second time

    func testTwiceInTenSecondsPauses() throws {
        let rig = try paused()
        XCTAssertEqual(given(rig), ["front 90"], "the second time the front stays")
        XCTAssertEqual(rig.runner.now.front, 100)
        assertNobodyLooks(rig, "from here on the person uses it")
        for front in [100, 90] as [Int32] {
            rig.runner.change { $0.front = front }
            XCTAssertEqual(rig.ask(2, .input(hand, text("b"))), .refused(.paused))
        }
        XCTAssertEqual(rig.runner.events, strikes("a"))
        guard case .windows(let windows, _, _)? = rig.ask(3, .windows) else { return XCTFail("no list") }
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(rig.ask(4, .bringHome(app)), .home(left: 0))
        XCTAssertEqual(rig.ask(5, .quit(app)), .ended)
        XCTAssertEqual(taken(rig), [false, true])
    }

    func testAgainAfterMoreThanTheTimeIsAFirstTime() throws {
        let rig = try worked { $0.apps.twice = 0.2 }
        for times in 1...2 {
            rig.runner.change { $0.front = 100 }
            rig.until("given back") { given(rig).count == times }
            usleep(400_000)
        }
        XCTAssertEqual(taken(rig), [false, false])
        XCTAssertEqual(rig.ask(2, .input(hand, text("b"))), .done(1))
    }

    /// The front was given back and macOS does not follow, or not at once.
    func testAStayInFrontDoesNotCountAgain() throws {
        let stays = try worked()
        stays.runner.change { ($0.script, $0.holdsFront) = ([100, nil, 100], true) }   // unknown in between is no change
        hearsTaken(stays, isPaused: false)
        looked(stays)
        looked(stays)
        XCTAssertEqual(stays.ask(2, .input(hand, text("b"))), .refused(.inFront))
        XCTAssertEqual(taken(stays), [false])
        XCTAssertEqual(given(stays), ["front 90"])
        let again = try worked()
        again.runner.change { ($0.script, $0.holdsFront) = ([100, 100, 100, 90, 100], true) }
        hearsTaken(again, isPaused: true)
        XCTAssertEqual(taken(again), [false, true], "another one was in front in between")
        XCTAssertEqual(given(again), ["front 90"])
    }

    func testResumeEndsThePause() throws {
        let rig = try paused()
        XCTAssertEqual(rig.ask(2, .resume(app)), .done(0))
        XCTAssertEqual(rig.ask(3, .input(hand, text("b"))), .refused(.inFront), "it is still in front")
        rig.runner.change { $0.front = 90 }
        XCTAssertEqual(rig.ask(4, .input(hand, text("b"))), .done(1))
        rig.runner.change { $0.front = 100 }
        rig.until("given back") { given(rig) == ["front 90", "front 90"] }
        XCTAssertEqual(taken(rig), [false, true, false], "the next time is a first one")
    }

    func testResumeWithoutAPause() throws {
        let rig = try rig { $0.apps.pace = 1 }
        XCTAssertEqual(rig.ask(1, .resume(app)), .done(0))
        XCTAssertEqual(rig.ask(2, .resume(StageAppID(pid: 100, started: 1001))), .refused(.notOurs))
        rig.say(.request(3, .input(hand, text(String(repeating: "a", count: 100)))))
        XCTAssertEqual(rig.ask(4, .resume(app)), .done(0), "beside a request")
        XCTAssertEqual(rig.hearWord(), .answer(3, .done(100)))
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: false)
        looked(rig)
        XCTAssertEqual(rig.ask(5, .resume(app)), .done(0))
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: true)   // the first time was not forgotten
    }

    // MARK: Who is guarded, and until when

    func testBringHomeEndsTheWatch() throws {
        let rig = try worked()
        XCTAssertEqual(rig.ask(2, .bringHome(app)), .home(left: 0))
        rig.runner.change { $0.front = 100 }
        assertNobodyLooks(rig, "the person asked for it")
        XCTAssertEqual(given(rig), [])
        XCTAssertEqual(taken(rig), [])
    }

    func testAStopEndsTheWatch() throws {
        let rig = try worked(), moves = rig.runner.asked("move").count
        rig.runner.change { $0.fixed = [1000] }   // so that letting go takes a while
        rig.say(.stop)
        rig.until("on the way home") { rig.runner.asked("move").count > moves }
        rig.runner.change { $0.front = 100 }
        XCTAssertEqual(rig.hearWord(10), .stopped)
        XCTAssertEqual(given(rig), [])
        XCTAssertEqual(taken(rig), [])
    }

    func testTheProgramEndsDuringTheWatch() throws {
        for time in [nil, 1001] as [UInt64?] {   // gone, and its pid given to another program, which is in front
            let rig = try worked()
            rig.runner.change { $0.processes[100] = time; $0.front = 100 }
            rig.heard("its end") { $0 == .ended(self.app) }
            assertNobodyLooks(rig, "it has ended")
            XCTAssertEqual(given(rig), [])
            XCTAssertEqual(taken(rig), [])
        }
    }

    func testTheProgramEndsWhilePaused() throws {
        let rig = try paused()
        rig.runner.change { $0.processes[100] = nil; $0.windows = []; $0.front = 90 }
        rig.heard("its end") { $0 == .ended(self.app) }
        XCTAssertEqual(rig.ask(2, .resume(app)), .refused(.notOurs))
        let next = rig.open(pid: 101)
        XCTAssertEqual(rig.ask(3, .input(StageHand(app: next, window: 1010, rect: Rig.inside), text("b"))), .done(1), "the pause went with it")
    }

    func testProsperGoneWhilePaused() throws {
        let rig = try paused()
        rig.shut()
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertEqual(rig.rect(1000), Rig.home)
        XCTAssertEqual(given(rig), ["front 90"])
        XCTAssertEqual(rig.runner.asked("quit"), [])
    }

    func testOfTwoProgramsOnlyTheOneThatTookTheFront() throws {
        let rig = try worked(), other = rig.open("Other", pid: 101)
        XCTAssertEqual(rig.ask(2, .input(StageHand(app: other, window: 1010, rect: Rig.inside), text("b"))), .done(1))
        rig.runner.change { ($0.front, $0.holdsFront) = (101, true) }
        rig.heard("the other one") { $0 == .tookFront(other, isPaused: false) }
        XCTAssertEqual(given(rig), ["front 90"])
        XCTAssertEqual(taken(rig), [])
        XCTAssertEqual(rig.ask(3, .input(hand, text("c"))), .done(1))
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 90", "front 90"], "not to the one the front was just taken from")
    }

    /// Two programs, each guarded after a request.
    private func two() throws -> (Rig, StageAppID) {
        let rig = try worked(), other = rig.open("Other", pid: 101)
        XCTAssertEqual(rig.ask(2, .input(StageHand(app: other, window: 1010, rect: Rig.inside), text("b"))), .done(1))
        return (rig, other)
    }

    /// The second takes it from the first, before anybody saw the program of the person there again.
    func testTwoOfOursOneRightAfterTheOther() throws {
        let (rig, other) = try two()
        rig.runner.change { $0.script = [100, 101] }
        rig.heard("the other one") { $0 == .tookFront(other, isPaused: false) }
        XCTAssertEqual(taken(rig), [false])
        XCTAssertEqual(given(rig), ["front 90", "front 90"])
        XCTAssertEqual(rig.runner.now.front, 90)
    }

    /// The first has ended by then: it still was one of ours.
    func testTheFrontPassesAnEndedOneOfOurs() throws {
        let (rig, other) = try two()
        rig.runner.change { ($0.front, $0.holdsFront) = (101, true) }
        rig.heard("the other one") { $0 == .tookFront(other, isPaused: false) }
        looked(rig)
        rig.runner.change { $0.processes[101] = nil; $0.windows.removeAll { $0.pid == 101 } }
        rig.heard("its end") { $0 == .ended(other) }
        rig.runner.change { $0.front = 100 }
        hearsTaken(rig, isPaused: false)
        XCTAssertEqual(given(rig), ["front 90", "front 90"])
    }

    func testOneThatWasBroughtHomeGetsTheFrontBack() throws {
        let (rig, other) = try two()
        XCTAssertEqual(rig.ask(3, .bringHome(app)), .home(left: 0))
        rig.runner.change { $0.front = 100 }
        looked(rig)
        rig.runner.change { $0.front = 101 }
        rig.heard("the other one") { $0 == .tookFront(other, isPaused: false) }
        XCTAssertEqual(given(rig), ["front 100"], "the person uses it")
    }

    func testAPausedProgramThatThePersonUsesGetsTheFrontBack() throws {
        let rig = try worked(), other = rig.open("Other", pid: 101)
        XCTAssertEqual(rig.ask(2, .input(StageHand(app: other, window: 1010, rect: Rig.inside), text("b"))), .done(1))
        for isPaused in [false, true] {
            rig.runner.change { $0.front = 100 }
            hearsTaken(rig, isPaused: isPaused)
            looked(rig)
        }
        rig.runner.change { $0.front = 101 }
        rig.heard("the other one") { $0 == .tookFront(other, isPaused: false) }
        XCTAssertEqual(given(rig), ["front 90", "front 100"])
    }

    func testNobodyLooksWhenNothingIsGuarded() throws {
        let rig = try rig { $0.apps.after = 0.5 }
        assertNobodyLooks(rig, "no request yet")
        let before = rig.runner.frontQuestions
        XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .done(1))
        looked(rig)
        XCTAssertGreaterThan(rig.runner.frontQuestions, before)
        usleep(700_000)
        assertNobodyLooks(rig, "the time after the request is over")
        rig.runner.change { $0.front = 100 }
        XCTAssertEqual(taken(rig), [], "outside of a request it is the person's doing")
        XCTAssertEqual(given(rig), [])
    }
}
