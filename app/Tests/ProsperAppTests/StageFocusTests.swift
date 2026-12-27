import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3114, #3121: before every key the helper asks the program where its cursor is. The answers are made up: no program is
/// asked and no event leaves this process. Which answer counts after a Tab is in StageWaitTests.
final class StageFocusTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let app = StageAppID(pid: 100, started: 1000), a = StagePoint(x: 100, y: 100)
    private var hand: StageHand { StageHand(app: app, window: 1000, rect: Rig.inside) }
    private func text(_ s: String) -> StageInput { .text(StageText(s)) }
    private func strikes(_ s: String) -> [StageEvent] { s.flatMap { [.press(StageKey($0)), .lift(StageKey($0))] } }

    /// One app with one window on the invisible display. A question and a silence wait 30 s, so only where a row says less
    /// are they given up.
    private func rig(_ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try Rig { ($0.apps.settle, $0.apps.focus, $0.apps.silence) = (0, 30, 30); change(&$0) }
        rig.open()
        return rig
    }
    /// The times of the product.
    private func real(_ limits: inout StageServerLimits) {
        let real = StageAppLimits()
        (limits.apps.focus, limits.apps.silence, limits.apps.pair, limits.apps.stays, limits.apps.moves) = (real.focus, real.silence, real.pair, real.stays, real.moves)
    }
    private func hangs(_ rig: Rig, line: UInt = #line) { rig.until("a question without an answer", line: line) { rig.runner.focusUnanswered == 1 } }

    /// The first key has gone out, and the next one waits.
    private enum Wait: CaseIterable {
        /// For the answer to one question; for a program that is asked again and again; for the cursor to move after a Tab.
        case question, silence, tab
        var first: String { self == .tab ? "\t" : "a" }
    }
    private func waiting(_ wait: Wait = .question, _ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try rig { if wait == .tab { $0.apps.stays = 30 }; change(&$0) }
        rig.runner.afterEvent { [weak rig] in
            guard $0 == 2, let rig else { return }
            switch wait {
            case .question: rig.runner.change { $0.silent = [100] }
            case .silence: rig.runner.change { $0.focus = .silent }
            case .tab: break
            }
        }
        rig.say(.request(2, .input(hand, text(wait.first + "bc"))))
        rig.until("the first key") { rig.runner.events.count == 2 }
        if wait == .question { hangs(rig) } else {
            let before = rig.runner.focusQuestions.count
            rig.until("more questions") { rig.runner.focusQuestions.count > before + 3 }
        }
        return rig
    }
    /// The program answers after all, and names a new field, when nobody waits for it any more.
    private func assertALateAnswerSendsNothing(_ rig: Rig, _ sent: [StageEvent], _ what: String = "", line: UInt = #line) {
        rig.runner.change { ($0.silent, $0.focus, $0.element) = ([], .other(window: 1000), 2) }
        rig.runner.answerFocus(.other(window: 1000), element: 2)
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
        XCTAssertEqual(StageRefusal.notAnswering.words, "The app is not answering.")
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
        for role in ["AXWindow", "AXApplication", "AXWebArea"] { XCTAssertEqual(focus(role, nil), .unknown, "the field may be anywhere in it") }
        XCTAssertEqual(focus("AXGroup", nil), .other(window: 7))
    }

    /// The Tab is the third of five characters; the cursor is in a password field from then on.
    func testATabIntoAPasswordField() throws {
        let rig = try rig()
        rig.runner.afterEvent { [weak rig] in if $0 == 6 { rig?.runner.change { ($0.focus, $0.element) = (.password, 2) } } }
        XCTAssertEqual(rig.ask(2, .input(hand, text("ab\tcd"))), .partly(3, .secureInput))
        XCTAssertEqual(rig.runner.events, strikes("ab\t"))
    }

    func testAnotherWindowInTheMiddle() throws {
        let rig = try rig()
        rig.runner.afterEvent { [weak rig] in if $0 == 4 { rig?.runner.change { $0.focus = .other(window: 1001) } } }
        XCTAssertEqual(rig.ask(2, .input(hand, text("abc"))), .partly(2, .otherWindow))
        XCTAssertEqual(rig.runner.events, strikes("ab"))
    }

    func testOneQuestionForALetterAndNoneForTheMouse() throws {
        let rig = try rig(), mouse: [StageInput] = [.click(a, clicks: 2), .drag(from: a, to: StagePoint(x: 180, y: 260)), .scroll(a, down: 1, right: 0)]
        for (n, input) in mouse.enumerated() {
            guard case .done? = rig.ask(UInt32(n) + 2, .input(hand, input)) else { return XCTFail("not done") }
        }
        XCTAssertEqual(rig.runner.focusQuestions, [])
        let counts = Counts()
        rig.runner.afterEvent { [weak rig] _ in if let rig { counts.add(rig.runner.focusQuestions.count) } }
        XCTAssertEqual(rig.ask(6, .input(hand, text("ab\tc"))), .done(4))
        let all = counts.all   // after press and lift of each of the four
        guard all.count == 8 else { return XCTFail("\(all)") }
        XCTAssertGreaterThanOrEqual(all[0], 2, "the first key")
        XCTAssertEqual([all[2] - all[0], all[4] - all[2]], [1, 1], "a letter and the Tab itself, each after a letter")
        XCTAssertGreaterThanOrEqual(all[6] - all[4], 2, "after the Tab")
    }
    private final class Counts: @unchecked Sendable {
        private let lock = NSLock()
        private var numbers: [Int] = []
        func add(_ n: Int) { lock.withLock { numbers.append(n) } }
        var all: [Int] { lock.withLock { numbers } }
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

    // MARK: #3121: who holds secure input

    func testWhoHoldsSecureInput() throws {
        typealias State = StageFakeRunner.State
        let rows: [(String, Bool, (inout State) -> Void)] = [
            ("another program", true, { $0.holder = 90 }), ("the program itself", false, { $0.holder = 100 }),
            ("a process that works for it", false, { ($0.holder, $0.processes[300], $0.helps) = (300, 3000, [300: 100]) }),
            ("a process that works for another", true, { ($0.holder, $0.processes[300], $0.helps) = (300, 3000, [300: 90]) }),
            ("macOS does not say for whom it works", false, { ($0.holder, $0.processes[300], $0.helps) = (300, 3000, [300: nil]) }),
            ("one that has ended", false, { $0.holder = 300 }), ("nobody is named", false, { $0.holder = nil }),
        ]
        for (what, isTyped, change) in rows {
            let rig = try rig()
            rig.runner.change { ($0.focus, $0.isSecure) = (.unknown, true); change(&$0) }
            XCTAssertEqual(rig.ask(2, .input(hand, text("ab"))), isTyped ? .done(2) : .refused(.focusUnknown), what)
            XCTAssertEqual(rig.runner.events, isTyped ? strikes("ab") : [], what)
            rig.runner.change { $0.focus = .password }
            XCTAssertEqual(rig.ask(3, .input(hand, text("c"))), .refused(.secureInput), "\(what): the program names a password field")
        }
    }

    // MARK: #3121: after a key that can move the cursor

    /// The page moves the cursor a while after the Tab; the times of the product.
    func testAPasswordFieldThatComesLate() throws {
        for key in ["\t", "\n"] {
            let rig = try rig { self.real(&$0); ($0.apps.stays, $0.apps.silence) = (10, 10) }   // a stalled Mac must not use the time up; StageWaitTests has the real ones
            rig.runner.afterEvent { [weak rig] in
                guard $0 == 6 else { return }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [weak rig] in rig?.runner.change { ($0.focus, $0.element) = (.password, 2) } }
            }
            XCTAssertEqual(rig.ask(2, .input(hand, text("ab\(key)cd"))), .partly(3, .secureInput))
            XCTAssertEqual(rig.runner.events, strikes("ab\(key)"))
        }
    }

    func testTwentyLinesInATextStayFarBelowTheLimit() throws {
        let rig = try rig { self.real(&$0) }, began = Date()
        rig.runner.change { $0.isArea = true }
        XCTAssertEqual(rig.ask(2, .input(hand, text(String(repeating: "a\n", count: 20)))), .done(40))
        XCTAssertLessThan(Date().timeIntervalSince(began), 5, "with 0.3 s for each line it takes more than 6")
    }

    /// A click and the text after it are two requests, so the text begins with its first key.
    func testATextRightAfterAClickWaits() throws {
        let rig = try rig { $0.apps.moves = 0.6 }
        XCTAssertEqual(rig.ask(2, .input(hand, .click(a, clicks: 1))), .done(1))
        let sent = rig.runner.events
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [weak rig] in rig?.runner.change { ($0.focus, $0.element) = (.password, 2) } }
        XCTAssertEqual(rig.ask(3, .input(hand, text("abc"))), .refused(.secureInput))
        XCTAssertEqual(rig.runner.events, sent)
    }

    func testTabAndEscapeLeaveAPasswordField() throws {
        let rig = try rig()
        rig.runner.change { $0.focus = .password }
        var number: UInt32 = 1
        for (input, isSent) in [(.key(48, []), true), (.key(48, .shift), true), (.key(53, []), true), (text("\t"), true), (.key(48, .control), false), (.key(53, .command), false),
                                (.key(36, []), false), (text("\n"), false), (.key(0, []), false), (text("a"), false)] as [(StageInput, Bool)] {
            number += 1
            XCTAssertEqual(rig.ask(number, .input(hand, input)), isSent ? .done(1) : .refused(.secureInput), "\(input)")
        }
        rig.runner.change { ($0.focus, $0.isSecure, $0.holder) = (.unknown, true, 100) }
        XCTAssertEqual(rig.ask(40, .input(hand, .key(48, []))), .done(1), "not known, and it may be one")
        XCTAssertEqual(rig.ask(41, .input(hand, .key(53, .shift))), .done(1))
        XCTAssertEqual(rig.ask(42, .input(hand, .key(36, []))), .refused(.focusUnknown))
        rig.runner.change { ($0.focus, $0.isSecure) = (.password, false) }
        let before = rig.runner.events.count
        XCTAssertEqual(rig.ask(50, .input(hand, text("\ta"))), .partly(1, .secureInput), "the next field is one too, or it is still the same")
        rig.runner.afterEvent { [weak rig] in if $0 == before + 4 { rig?.runner.change { ($0.focus, $0.element) = (.other(window: 1000), 2) } } }
        XCTAssertEqual(rig.ask(51, .input(hand, text("\tab"))), .done(3))
    }

    func testNoElementIsKeptAfterTheRequest() throws {
        let rig = try rig()
        XCTAssertEqual(rig.ask(2, .input(hand, text("ab"))), .done(2))
        XCTAssertEqual(rig.runner.focusLetGo, [100])
        rig.runner.change { $0.focus = .password }
        XCTAssertEqual(rig.ask(3, .input(hand, text("ab"))), .refused(.secureInput))
        XCTAssertEqual(rig.runner.focusLetGo, [100, 100])
        let stopped = try waiting(.tab)
        stopped.say(.stop)
        XCTAssertEqual(stopped.hearWord(), .stopped)
        XCTAssertEqual(stopped.runner.focusLetGo, [100])
    }

    // MARK: A program that hangs

    func testAHangingProgramHoldsNobodyElseUp() throws {
        for focus in [nil, .silent] as [StageFocus?] {   // it says nothing at all, or the runner says that it is silent
            let rig = try rig(), other = rig.open("Other", pid: 101)
            rig.runner.change { $0.silent = [100] }
            rig.say(.request(2, .input(hand, text("a"))))
            hangs(rig)
            if let focus { rig.runner.answerFocus(focus) }
            XCTAssertEqual(rig.ask(3, .input(StageHand(app: other, window: 1010, rect: Rig.inside), text("bc"))), .done(2))
            XCTAssertEqual(rig.ask(4, .input(hand, text("d"))), .refused(.busy))
            XCTAssertEqual(rig.runner.reached, ["101/1010"])
            rig.runner.change { $0.silent = [] }
            rig.until("its answer") { rig.runner.answerFocus(.other(window: nil)) || rig.runner.focusUnanswered == 0 }
            XCTAssertEqual(rig.hearWord(), .answer(2, .done(1)))
        }
    }

    /// Whatever secure input says, before the first key and before a letter in the middle.
    func testAProgramThatStaysSilentGetsNoKey() throws {
        for isSecure in [true, false] {
            let rig = try rig { ($0.apps.focus, $0.apps.silence) = (0.03, 0.2) }
            rig.runner.change { ($0.silent, $0.isSecure, $0.holder) = ([100], isSecure, 90) }
            for number in [2, 3] as [UInt32] { XCTAssertEqual(rig.ask(number, .input(hand, text("abc"))), .refused(.notAnswering)) }
            XCTAssertEqual(rig.runner.focusQuestions, [100], "the others did not pile up behind the first")
            XCTAssertEqual(rig.runner.events, [])
            let middle = try waiting(.silence) { $0.apps.silence = 0.3 }
            middle.runner.change { $0.isSecure = isSecure }
            XCTAssertEqual(middle.hearWord(), .answer(2, .partly(1, .notAnswering)))
            XCTAssertEqual(middle.runner.events, strikes("a"))
        }
    }

    func testSilentForAWhileThenAnAnswer() throws {
        for wait in [Wait.question, .silence] {
            let rig = try waiting(wait)
            XCTAssertEqual(rig.runner.events, strikes("a"), "a letter waits too")
            rig.runner.change { ($0.silent, $0.focus) = ([], .other(window: 1000)) }
            rig.runner.answerFocus(.silent)
            XCTAssertEqual(rig.hearWord(), .answer(2, .done(3)))
        }
        let first = try rig()
        first.runner.change { $0.focus = .silent }
        first.say(.request(2, .input(hand, text("ab"))))
        first.until("asked again") { first.runner.focusQuestions.count > 3 }
        XCTAssertEqual(first.runner.events, [])
        first.runner.change { $0.focus = .password }
        XCTAssertEqual(first.hearWord(), .answer(2, .refused(.secureInput)))
    }

    /// The question is given up. Its answer comes while the key still waits, and only the next one counts.
    func testALateAnswerDoesNotCountForTheSameKey() throws {
        let rig = try waiting { $0.apps.focus = 0.05 }
        usleep(150_000)
        rig.runner.change { $0.silent = [] }
        XCTAssertTrue(rig.runner.answerFocus(.password))
        XCTAssertEqual(rig.hearWord(), .answer(2, .done(3)))
    }

    /// The time of the question before the first key ends while the one for the second key is out: 0.8 s, 0.4 s after it.
    func testTheTimeOfAnOldQuestionDoesNotEndTheNextOne() throws {
        let rig = try waiting { ($0.apps.pace, $0.apps.focus) = (50, 0.8) }
        usleep(600_000)
        XCTAssertTrue(rig.runner.answerFocus(.password))
        XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .secureInput)), "it came in time")
    }

    func testALateAnswerDoesNotCountForTheNextRequest() throws {
        let rig = try rig { $0.apps.silence = 1 }
        rig.runner.change { $0.silent = [100] }
        XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .refused(.notAnswering))
        rig.say(.request(3, .input(hand, text("b"))))
        usleep(50_000)
        XCTAssertEqual(rig.runner.focusQuestions.count, 1)
        rig.runner.change { ($0.silent, $0.focus) = ([], .password) }
        XCTAssertTrue(rig.runner.answerFocus(.other(window: 1000)))
        XCTAssertEqual(rig.hearWord(), .answer(3, .refused(.secureInput)))
        XCTAssertEqual(rig.runner.events, [])
    }

    func testTheLimitOfTheRequestEndsTheWait() throws {
        let rig = try rig { $0.apps.input = 0.2 }
        rig.runner.change { $0.silent = [100] }
        XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .refused(.tooSlow))
        assertALateAnswerSendsNothing(rig, [])
    }

    // MARK: The end during a wait

    func testAStopDuringTheWait() throws {
        for wait in Wait.allCases {
            let rig = try waiting(wait)
            rig.say(.stop)
            XCTAssertEqual(rig.hearWord(), .stopped, "\(wait)")
            XCTAssertEqual(rig.rect(1000), Rig.home)
            assertALateAnswerSendsNothing(rig, strikes(wait.first), "\(wait)")
        }
    }

    func testTheHelperLeavesDuringTheWait() throws {
        for wait in Wait.allCases {
            let rig = try waiting(wait)
            rig.shut()
            XCTAssertEqual(rig.exits.wait(5), [.done], "\(wait)")
            XCTAssertEqual(rig.rect(1000), Rig.home)
            assertALateAnswerSendsNothing(rig, strikes(wait.first), "\(wait)")
        }
    }

    func testALockDuringTheWait() throws {
        for wait in Wait.allCases {
            let rig = try waiting(wait)
            rig.maker.mark(locked: true)
            XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .away)), "\(wait)")
            assertALateAnswerSendsNothing(rig, strikes(wait.first), "\(wait)")
        }
    }

    func testTheProgramEndsDuringTheWait() throws {
        for wait in Wait.allCases {
            for time in [nil, 1001] as [UInt64?] {   // gone, and its pid given to another program
                let rig = try waiting(wait)
                rig.runner.change { $0.processes[100] = time }
                XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .notOurs)), "\(wait)")
                rig.heard("its end") { $0 == .ended(self.app) }
                assertALateAnswerSendsNothing(rig, strikes(wait.first), "\(wait)")
            }
        }
    }

    func testItTakesTheFrontDuringTheWait() throws {
        for wait in Wait.allCases {
            let rig = try waiting(wait)
            rig.runner.change { $0.front = 100 }
            XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .tookFront)), "\(wait)")
            rig.heard("in front") { $0 == .tookFront(self.app, isPaused: false) }   // it comes after the front was given back
            XCTAssertEqual(rig.runner.asked("front"), ["front 90"])
            assertALateAnswerSendsNothing(rig, strikes(wait.first), "\(wait)")
        }
    }

    /// As in the middle of a drag: both wait for the end of the request.
    func testAQuitOrTheWayHomeDuringTheWaitIsBusy() throws {
        for wait in Wait.allCases {
            let rig = try waiting(wait)
            XCTAssertEqual(rig.ask(3, .quit(app)), .refused(.busy), "\(wait)")
            XCTAssertEqual(rig.ask(4, .bringHome(app)), .refused(.busy), "\(wait)")
            rig.runner.change { ($0.focus, $0.element) = (.password, 2) }
            rig.runner.answerFocus(.password)
            XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .secureInput)), "\(wait)")
        }
    }

    /// The question was given up, the request is over, and the program goes before it answers.
    func testAnAnswerAfterAQuitOrTheWayHome() throws {
        for (request, answer) in [(.quit(app), .ended), (.bringHome(app), .home(left: 0))] as [(StageRequest, StageAnswer)] {
            let rig = try rig { $0.apps.silence = 0.05 }
            rig.runner.change { $0.silent = [100] }
            XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .refused(.notAnswering))
            XCTAssertEqual(rig.ask(3, request), answer)
            assertALateAnswerSendsNothing(rig, [], "\(request)")
        }
    }
}
