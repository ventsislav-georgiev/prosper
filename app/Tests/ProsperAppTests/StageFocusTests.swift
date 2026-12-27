import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3114: before every key the helper asks the program where its cursor is. The answers are made up: no program is asked
/// and no event leaves this process.
final class StageFocusTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let app = StageAppID(pid: 100, started: 1000), a = StagePoint(x: 100, y: 100)
    private var hand: StageHand { StageHand(app: app, window: 1000, rect: Rig.inside) }
    private func text(_ s: String) -> StageInput { .text(StageText(s)) }
    private func strikes(_ s: String) -> [StageEvent] { s.flatMap { [.press(StageKey($0)), .lift(StageKey($0))] } }

    /// One app with one window on the invisible display. A question waits 30 s, so only where a row says less is it given up.
    private func rig(_ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try Rig { ($0.apps.settle, $0.apps.focus) = (0, 30); change(&$0) }
        rig.open()
        return rig
    }
    private func asked(_ rig: Rig, _ times: Int, line: UInt = #line) {
        rig.until("\(times) questions", line: line) { rig.runner.focusQuestions.count { $0 == 100 } >= times }
    }
    /// The first key of "abc" has gone out, and the program does not say where the cursor is for the second.
    private func waiting(_ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try rig(change)
        rig.runner.afterEvent { [weak rig] in if $0 == 2 { rig?.runner.change { $0.silent = [100] } } }
        rig.say(.request(2, .input(hand, text("abc"))))
        asked(rig, 2)
        return rig
    }
    /// The answer comes after all, when nobody waits for it any more.
    private func assertALateAnswerSendsNothing(_ rig: Rig, _ sent: [StageEvent], _ what: String = "", line: UInt = #line) {
        XCTAssertTrue(rig.runner.answerFocus(.other(window: 1000)), what, line: line)
        usleep(50_000)
        XCTAssertEqual(rig.runner.events, sent, what, line: line)
    }

    // MARK: The rule

    func testEachLineOfTheRule() throws {
        let rows: [(StageFocus, Bool, StageRefusal?)] = [
            (.password, true, .secureInput), (.password, false, .secureInput),
            (.other(window: nil), true, nil), (.other(window: nil), false, nil), (.other(window: 1000), true, nil), (.other(window: 1000), false, nil),
            (.other(window: 1001), true, .otherWindow), (.other(window: 1001), false, .otherWindow),
            (.unknown, true, .focusUnknown), (.unknown, false, nil),
        ]
        let rig = try rig()
        var number: UInt32 = 1
        for (focus, isSecure, why) in rows {
            rig.runner.change { ($0.focus, $0.isSecure) = (focus, isSecure) }
            for input in [text("a"), .key(0, [])] {
                number += 1
                let before = rig.runner.events.count
                XCTAssertEqual(rig.ask(number, .input(hand, input)), why.map { .refused($0) } ?? .done(1), "\(focus), secure input \(isSecure)")
                XCTAssertEqual(rig.runner.events.count - before, why == nil ? 2 : 0, "\(focus), secure input \(isSecure)")
            }
        }
    }

    func testTheWords() {
        XCTAssertEqual(StageRefusal.secureInput.words, "The cursor is in a password field.")
        XCTAssertEqual(StageRefusal.focusUnknown.words, "Prosper cannot tell whether the cursor is in a password field.")
        XCTAssertEqual(StageRefusal.otherWindow.words, "The cursor is in another window of the app.")
    }

    func testWhatAnElementIs() {
        func focus(_ role: String?, _ subrole: String?, known: Bool = true) -> StageFocus { StageFocus(role: role, subrole: subrole, isSubroleKnown: known, window: 7) }
        XCTAssertEqual(focus("AXTextField", "AXSecureTextField"), .password)
        XCTAssertEqual(focus("AXSecureTextField", nil), .password)
        XCTAssertEqual(focus(nil, "AXSecureTextField"), .password)
        XCTAssertEqual(focus("AXTextField", nil), .other(window: 7))
        XCTAssertEqual(focus("AXTextField", "AXSearchField"), .other(window: 7))
        XCTAssertEqual(focus("AXTextField", nil, known: false), .unknown, "its subrole could not be read")
        XCTAssertEqual(focus(nil, nil), .unknown)
    }

    /// The Tab is the third of five characters; the cursor is in a password field from then on.
    func testATabIntoAPasswordField() throws {
        let rig = try rig()
        rig.runner.afterEvent { [weak rig] in if $0 == 6 { rig?.runner.change { $0.focus = .password } } }
        XCTAssertEqual(rig.ask(2, .input(hand, text("ab\tcd"))), .partly(3, .secureInput))
        XCTAssertEqual(rig.runner.events, strikes("ab\t"))
    }

    func testAnotherWindowInTheMiddle() throws {
        let rig = try rig()
        rig.runner.afterEvent { [weak rig] in if $0 == 4 { rig?.runner.change { $0.focus = .other(window: 1001) } } }
        XCTAssertEqual(rig.ask(2, .input(hand, text("abc"))), .partly(2, .otherWindow))
        XCTAssertEqual(rig.runner.events, strikes("ab"))
    }

    func testOneQuestionForEachKeyAndNoneForTheMouse() throws {
        let rig = try rig(), mouse: [StageInput] = [.click(a, clicks: 2), .drag(from: a, to: StagePoint(x: 180, y: 260)), .scroll(a, down: 1, right: 0)]
        for (n, input) in mouse.enumerated() {
            guard case .done? = rig.ask(UInt32(n) + 2, .input(hand, input)) else { return XCTFail("not done") }
        }
        XCTAssertEqual(rig.runner.focusQuestions, [])
        XCTAssertEqual(rig.ask(6, .input(hand, text("ab\tc"))), .done(4))
        XCTAssertEqual(rig.runner.focusQuestions, [100, 100, 100, 100])
        XCTAssertEqual(rig.ask(7, .input(hand, .key(0, [.shift]))), .done(1))
        XCTAssertEqual(rig.runner.focusQuestions.count, 5)
    }

    /// What held before the question does not count after it.
    func testEverythingIsAskedAnewAfterTheAnswer() throws {
        let rows: [(StageRefusal, @Sendable (inout StageFakeRunner.State) -> Void)] = [
            (.moved, { $0.windows = [StageListed(id: 1000, pid: 100, layer: 0, rect: StageRect(x: 1789, y: 50, width: 800, height: 600)!)] }),
            (.noWindow, { $0.windows = [] }), (.inFront, { $0.front = nil }),
        ]
        for (why, change) in rows {
            let rig = try waiting()
            rig.runner.change(change)
            rig.runner.answerFocus(.other(window: 1000))
            XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, why)))
            XCTAssertEqual(rig.runner.events, strikes("a"))
        }
        let secure = try waiting()
        secure.runner.change { $0.isSecure = true }
        secure.runner.answerFocus(.unknown)
        XCTAssertEqual(secure.hearWord(), .answer(2, .partly(1, .focusUnknown)), "secure input as it is after the answer")
    }

    // MARK: A program that hangs

    func testAHangingProgramHoldsNobodyElseUp() throws {
        let rig = try rig(), other = rig.open("Other", pid: 101)
        rig.runner.change { $0.silent = [100] }
        rig.say(.request(2, .input(hand, text("a"))))
        asked(rig, 1)
        XCTAssertEqual(rig.ask(3, .input(StageHand(app: other, window: 1010, rect: Rig.inside), text("bc"))), .done(2))
        XCTAssertEqual(rig.ask(4, .input(hand, text("d"))), .refused(.busy))
        XCTAssertEqual(rig.runner.reached, ["101/1010"])
        XCTAssertTrue(rig.runner.answerFocus(.other(window: nil)))
        XCTAssertEqual(rig.hearWord(), .answer(2, .done(1)))
    }

    func testNoAnswerInTimeIsNotKnown() throws {
        let rig = try rig { $0.apps.focus = 0.05 }
        rig.runner.change { $0.silent = [100] }
        XCTAssertEqual(rig.ask(2, .input(hand, text("abc"))), .done(3))
        rig.runner.change { $0.isSecure = true }
        XCTAssertEqual(rig.ask(3, .input(hand, text("d"))), .refused(.focusUnknown))
        XCTAssertEqual(rig.runner.events, strikes("abc"))
        XCTAssertEqual(rig.runner.focusQuestions, [100], "the others did not pile up behind the first")
    }

    /// The first question is given up and its key goes out. Its answer comes while the second key waits for its own.
    func testALateAnswerDoesNotCountForTheNextKey() throws {
        let rig = try rig { $0.apps.focus = 1 }
        rig.runner.change { $0.silent = [100] }
        rig.say(.request(2, .input(hand, text("ab"))))
        rig.until("the first key") { rig.runner.events.count == 2 }
        usleep(50_000)
        XCTAssertTrue(rig.runner.answerFocus(.password))
        asked(rig, 2)
        XCTAssertTrue(rig.runner.answerFocus(.other(window: 1000)))
        XCTAssertEqual(rig.hearWord(), .answer(2, .done(2)))
    }

    func testALateAnswerDoesNotCountForTheNextRequest() throws {
        let rig = try rig { $0.apps.focus = 1 }
        rig.runner.change { ($0.silent, $0.isSecure) = ([100], true) }
        XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .refused(.focusUnknown))
        rig.say(.request(3, .input(hand, text("b"))))
        usleep(50_000)
        XCTAssertEqual(rig.runner.focusQuestions.count, 1)
        XCTAssertTrue(rig.runner.answerFocus(.other(window: 1000)))
        asked(rig, 2)
        XCTAssertTrue(rig.runner.answerFocus(.password))
        XCTAssertEqual(rig.hearWord(), .answer(3, .refused(.secureInput)))
        XCTAssertEqual(rig.runner.events, [])
    }

    func testTheLimitOfTheRequestEndsTheQuestion() throws {
        let rig = try rig { $0.apps.input = 0.2 }
        rig.runner.change { $0.silent = [100] }
        XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .refused(.tooSlow))
        assertALateAnswerSendsNothing(rig, [])
    }

    // MARK: The end during a question

    func testAStopDuringTheQuestion() throws {
        let rig = try waiting()
        rig.say(.stop)
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual(rig.rect(1000), Rig.home)
        assertALateAnswerSendsNothing(rig, strikes("a"))
    }

    func testTheHelperLeavesDuringTheQuestion() throws {
        let rig = try waiting()
        rig.shut()
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertEqual(rig.rect(1000), Rig.home)
        assertALateAnswerSendsNothing(rig, strikes("a"))
    }

    func testALockDuringTheQuestion() throws {
        let rig = try waiting()
        rig.maker.mark(locked: true)
        XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .away)))
        assertALateAnswerSendsNothing(rig, strikes("a"))
    }

    func testTheProgramEndsDuringTheQuestion() throws {
        for time in [nil, 1001] as [UInt64?] {   // gone, and its pid given to another program
            let rig = try waiting()
            rig.runner.change { $0.processes[100] = time }
            XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .notOurs)))
            rig.heard("its end") { $0 == .ended(self.app) }
            assertALateAnswerSendsNothing(rig, strikes("a"))
        }
    }

    func testItTakesTheFrontDuringTheQuestion() throws {
        let rig = try waiting()
        rig.runner.change { $0.front = 100 }
        XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .tookFront)))
        rig.heard("in front") { $0 == .tookFront(self.app, isPaused: false) }   // it comes after the front was given back
        XCTAssertEqual(rig.runner.asked("front"), ["front 90"])
        assertALateAnswerSendsNothing(rig, strikes("a"))
    }

    /// As in the middle of a drag: both wait for the end of the request.
    func testAQuitOrTheWayHomeDuringTheQuestionIsBusy() throws {
        let rig = try waiting()
        XCTAssertEqual(rig.ask(3, .quit(app)), .refused(.busy))
        XCTAssertEqual(rig.ask(4, .bringHome(app)), .refused(.busy))
        XCTAssertTrue(rig.runner.answerFocus(.password))
        XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .secureInput)))
    }

    /// The question was given up, the request is over, and the program goes before it answers.
    func testAnAnswerAfterAQuitOrTheWayHome() throws {
        for (request, answer) in [(.quit(app), .ended), (.bringHome(app), .home(left: 0))] as [(StageRequest, StageAnswer)] {
            let rig = try rig { $0.apps.focus = 0.05 }
            rig.runner.change { ($0.silent, $0.isSecure) = ([100], true) }
            XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .refused(.focusUnknown))
            XCTAssertEqual(rig.ask(3, request), answer)
            assertALateAnswerSendsNothing(rig, [], "\(request)")
        }
    }
}
