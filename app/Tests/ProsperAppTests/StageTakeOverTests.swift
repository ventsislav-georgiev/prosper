import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3243: the person takes a made-up program while an agent's input is under way. The runner writes the events down, none
/// leaves this process.
final class StageTakeOverTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let app = StageAppID(pid: 100, started: 1000), a = StagePoint(x: 100, y: 100), b = StagePoint(x: 180, y: 260)
    private var hand: StageHand { StageHand(app: app, window: 1000, rect: Rig.inside) }
    private func text(_ s: String) -> StageInput { .text(StageText(s)) }
    private func strikes(_ s: String) -> [StageEvent] { s.flatMap { [.press(StageKey($0)), .lift(StageKey($0))] } }

    /// `pace` 1000: 4 s from one key event to the next, so a take over always comes in between, on a slow Mac too.
    private func rig(pace: Double = 0.2, _ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try Rig { ($0.apps.settle, $0.apps.pace) = (0, pace); change(&$0) }
        rig.open()
        return rig
    }

    // MARK: What is under way

    /// Taken right after the second of eight steps, with a click of the person right behind.
    func testADragIsLetGoWhereItIsAndThePersonsClickComesAfter() throws {
        let rig = try rig(pace: 1), app = app, theirs = StageRequest.personInput(hand, .click(b, clicks: 1))
        rig.runner.afterEvent { [weak rig] in
            if $0 == 6 { rig?.say(.request(3, .takeOver(app))); rig?.say(.request(4, theirs)) }
        }
        rig.say(.request(2, .input(hand, .drag(from: a, to: b))))
        XCTAssertEqual(rig.hearWord(), .answer(2, .partly(0, .takenOver)), "the agent hears it first")
        XCTAssertEqual(rig.hearWord(), .answer(3, .done(0)))
        XCTAssertEqual(rig.hearWord(), .answer(4, .done(1)))
        let events = rig.runner.events, up = try XCTUnwrap(events.firstIndex { $0.isRelease })
        guard up > 0, case .mouse(.drag, let last, _, _) = events[up - 1] else { return XCTFail("no drag before it: \(events)") }
        XCTAssertEqual(events[up], .mouse(.up, last, clicks: 1, isDrag: true), "where it was")
        XCTAssertNotEqual(last, b, "the drag did not go on to its end")
        XCTAssertEqual(Array(events.dropFirst(up + 1)), [.mouse(.move, b, clicks: 0), .mouse(.down, b, clicks: 1), .mouse(.up, b, clicks: 1)])
    }

    func testTheRestOfATextIsNotTyped() throws {
        let rig = try rig(pace: 1000), app = app
        rig.runner.afterEvent { [weak rig] in if $0 == 1 { rig?.say(.request(3, .takeOver(app))) } }
        rig.say(.request(2, .input(hand, text("abc"))))
        XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .takenOver)), "the key that was down counts")
        XCTAssertEqual(rig.hearWord(), .answer(3, .done(0)))
        XCTAssertEqual(rig.runner.events, strikes("a"))
    }

    func testAKeyWithModifiersComesUp() throws {
        let rig = try rig(pace: 1000), app = app, key = StageKey(code: 0, modifiers: [.command, .shift])
        rig.runner.afterEvent { [weak rig] in if $0 == 1 { rig?.say(.request(3, .takeOver(app))) } }
        rig.say(.request(2, .input(hand, .key(0, [.command, .shift]))))
        XCTAssertEqual(rig.hearWord(), .answer(2, .partly(1, .takenOver)))
        XCTAssertEqual(rig.runner.events, [.press(key), .lift(key)])
    }

    /// The steps that were planned before the take over come due while the person types.
    func testNothingOfTheAgentGoesInBetween() throws {
        let rig = try rig(pace: 10), app = app, theirs = StageRequest.personInput(hand, text("XYZ"))
        rig.runner.afterEvent { [weak rig] in
            if $0 == 3 { rig?.say(.request(3, .takeOver(app))); rig?.say(.request(4, theirs)) }
        }
        rig.say(.request(2, .input(hand, text(String(repeating: "a", count: 100)))))
        guard case .answer(2, .partly(let count, .takenOver))? = rig.hearWord() else { return XCTFail("not stopped") }
        XCTAssertLessThan(count, 100)
        XCTAssertEqual(rig.hearWord(), .answer(3, .done(0)))
        XCTAssertEqual(rig.hearWord(), .answer(4, .done(3)))
        XCTAssertEqual(rig.runner.events, strikes(String(repeating: "a", count: Int(count))) + strikes("XYZ"))
    }

    /// The first key waits for where the cursor is, so nothing was sent. The late answer sends nothing either.
    func testATakeOverWhileTheFirstKeyWaits() throws {
        let rig = try rig { $0.apps.silence = 15 }
        rig.runner.change { $0.silent = [100] }
        rig.say(.request(2, .input(hand, text("ab"))))
        rig.until("the question") { rig.runner.focusUnanswered == 1 }
        rig.say(.request(3, .takeOver(app)))
        XCTAssertEqual(rig.hearWord(), .answer(2, .refused(.takenOver)))
        XCTAssertEqual(rig.hearWord(), .answer(3, .done(0)))
        rig.runner.change { $0.silent = [] }
        XCTAssertTrue(rig.runner.answerFocus(.other(window: 1000)))
        XCTAssertEqual(rig.ask(4, .personInput(hand, text("X"))), .done(1))
        XCTAssertEqual(rig.runner.events, strikes("X"))
    }

    /// macOS takes the event that lets go no more: the answers come all the same, and the person can go on.
    func testALetGoThatDoesNotGoOut() throws {
        let rig = try rig(pace: 1000), app = app
        rig.runner.afterEvent { [weak rig] in
            if $0 == 1 { rig?.runner.change { $0.takesEvents = false }; rig?.say(.request(3, .takeOver(app))) }
        }
        rig.say(.request(2, .input(hand, text("ab"))))
        XCTAssertEqual(rig.hearWord(), .answer(2, .partly(0, .takenOver)))
        XCTAssertEqual(rig.hearWord(), .answer(3, .done(0)))
        XCTAssertEqual(rig.ask(4, .personInput(hand, text("X"))), .refused(.notSent), "the person's own input is under way, so nothing is held up")
    }

    // MARK: Who may

    func testWhoMaySendBeforeDuringAndAfter() throws {
        let rig = try rig(), kinds: [StageInput] = [.click(a, clicks: 1), .drag(from: a, to: b), .scroll(a, down: 1, right: 0), .key(0, []), text("a")]
        for input in kinds { XCTAssertEqual(rig.ask(2, .personInput(hand, input)), .refused(.notTaken)) }
        XCTAssertEqual(rig.ask(3, .takeOver(app)), .done(0))
        for input in kinds { XCTAssertEqual(rig.ask(4, .input(hand, input)), .refused(.takenOver)) }
        XCTAssertEqual(rig.ask(5, .giveBack(app)), .done(0))
        XCTAssertEqual(rig.runner.events, [], "and nothing that was refused comes later")
        XCTAssertEqual(rig.ask(6, .personInput(hand, text("X"))), .refused(.notTaken))
        XCTAssertEqual(rig.ask(7, .input(hand, text("a"))), .done(1))
        XCTAssertEqual(rig.runner.events, strikes("a"))
    }

    func testATakeOverWhileNothingRunsCostsNothing() throws {
        let rig = try rig(), log = rig.runner.log, fronts = rig.runner.frontQuestions
        XCTAssertEqual(rig.ask(2, .takeOver(app)), .done(0))
        XCTAssertEqual(rig.ask(3, .takeOver(app)), .done(0), "twice")
        XCTAssertEqual(rig.ask(4, .giveBack(app)), .done(0))
        XCTAssertEqual(rig.ask(5, .giveBack(app)), .done(0), "twice")
        XCTAssertEqual(rig.runner.log, log)
        XCTAssertEqual(rig.runner.frontQuestions, fronts)
        XCTAssertEqual(rig.runner.focusLetGo, [])
    }

    /// A second press, and the way back, while the person's own text is typed.
    func testThePersonsOwnInputIsNotStopped() throws {
        let rig = try rig(pace: 1), app = app
        XCTAssertEqual(rig.ask(2, .takeOver(app)), .done(0))
        rig.runner.afterEvent { [weak rig] in
            if $0 == 3 { rig?.say(.request(4, .takeOver(app))); rig?.say(.request(5, .giveBack(app))) }
        }
        rig.say(.request(3, .personInput(hand, text("XYZXYZXYZ"))))
        let heard = [rig.hearWord(), rig.hearWord(), rig.hearWord()]
        for answer in [StageMessage.answer(3, .done(9)), .answer(4, .done(0)), .answer(5, .done(0))] { XCTAssertTrue(heard.contains(answer), "\(answer)") }
        XCTAssertEqual(rig.runner.events, strikes("XYZXYZXYZ"))
    }

    // MARK: Which program

    func testAnotherProgramGoesOn() throws {
        let rig = try rig(), other = rig.open("Other", pid: 101)
        XCTAssertEqual(rig.ask(2, .takeOver(app)), .done(0))
        XCTAssertEqual(rig.ask(3, .input(StageHand(app: other, window: 1010, rect: Rig.inside), text("a"))), .done(1))
        XCTAssertEqual(rig.ask(4, .takeOver(StageAppID(pid: 101, started: 1011))), .refused(.notOurs), "its pid is another program's")
        XCTAssertEqual(rig.ask(5, .giveBack(StageAppID(pid: 102, started: 1020))), .refused(.notOurs))
        XCTAssertEqual(rig.ask(6, .input(hand, text("a"))), .refused(.takenOver), "still")
    }

    func testATakeOverBesideAQuitAndItsEndWithTheProgram() throws {
        let rig = try rig { $0.apps.quit = 15 }
        rig.runner.change { $0.quits = false }
        rig.say(.request(2, .quit(app)))
        rig.say(.request(3, .takeOver(app)))
        XCTAssertEqual(rig.hearWord(), .answer(3, .done(0)), "it waits for no request")
        rig.runner.change(tell: 100) { $0.processes[100] = nil }
        XCTAssertEqual(rig.hearWord(), .answer(2, .ended))
        let next = try self.rig()
        XCTAssertEqual(next.ask(2, .takeOver(app)), .done(0))
        XCTAssertEqual(next.ask(3, .quit(app)), .ended)
        let again = next.open(pid: 101)
        XCTAssertEqual(next.ask(4, .input(StageHand(app: again, window: 1010, rect: Rig.inside), text("a"))), .done(1), "a new start is nobody's")
    }
}
