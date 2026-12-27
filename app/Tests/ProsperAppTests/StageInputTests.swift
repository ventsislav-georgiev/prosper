import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3107: clicks, drags, scrolling, keys and text for a window of a made-up program. No event leaves this process: the
/// runner writes them down.
final class StageInputTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let app = StageAppID(pid: 100, started: 1000), a = StagePoint(x: 100, y: 100), b = StagePoint(x: 180, y: 260)
    private var hand: StageHand { StageHand(app: app, window: 1000, rect: Rig.inside) }
    private var drag: StageInput { .drag(from: a, to: b) }
    private func click(_ clicks: UInt8 = 1) -> StageInput { .click(a, clicks: clicks) }
    private func text(_ s: String) -> StageInput { .text(StageText(s)) }
    private func moved(_ x: Int, width: Int = 800) -> StageRect { StageRect(x: x, y: 50, width: width, height: 600)! }
    private func listed(_ id: UInt32 = 1000, _ rect: StageRect = StageAppsRig.inside, pid: Int32 = 100, layer: Int = 0) -> StageListed { StageListed(id: id, pid: pid, layer: layer, rect: rect) }

    /// One app with one window on the invisible display. The time in which a front is given back is over.
    private func rig(_ state: StageFakeRunner.State = .init(), _ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try Rig(state) { $0.apps.settle = 0; change(&$0) }
        rig.open()
        return rig
    }
    private func ups(_ rig: Rig) -> Int { rig.runner.events.count { if case .mouse(.up, _, _, _) = $0 { true } else { false } } }
    private func downs(_ rig: Rig) -> Int { rig.runner.events.count { if case .mouse(.down, _, _, _) = $0 { true } else { false } } }
    private func records(_ rig: Rig) -> Int { rig.runner.events.count { $0 == .active } }
    private func strikes(_ s: String) -> [StageEvent] { s.flatMap { [.press(StageKey($0)), .lift(StageKey($0))] } }
    /// Every key that went down came up, and nothing followed.
    private func assertNoKeyIsDown(_ rig: Rig, line: UInt = #line) {
        let events = rig.runner.events
        XCTAssertEqual(events.count { $0.isPress }, events.count { $0.isRelease }, line: line)
        XCTAssertEqual(events.last?.isRelease, true, line: line)
    }

    func testTheEventsOfEachKind() throws {
        let rig = try rig()
        XCTAssertEqual(rig.ask(1, .input(hand, click(2))), .done(2))
        XCTAssertEqual(rig.runner.events, [.active, .focus, .mouse(.move, a, clicks: 0), .mouse(.down, a, clicks: 1), .mouse(.up, a, clicks: 1), .mouse(.down, a, clicks: 2), .mouse(.up, a, clicks: 2)])
        XCTAssertEqual(rig.ask(2, .input(hand, drag)), .done(1))
        let way = (1...8).map { StageEvent.mouse(.drag, StagePoint(x: 100 + $0 * 10, y: 100 + $0 * 20), clicks: 1, isDrag: true) }
        XCTAssertEqual(Array(rig.runner.events.dropFirst(7)), [.mouse(.move, a, clicks: 0), .mouse(.down, a, clicks: 1, isDrag: true)] + way + [.mouse(.up, b, clicks: 1, isDrag: true)])
        XCTAssertEqual(rig.ask(3, .input(hand, .scroll(a, down: 3, right: -2))), .done(1))
        XCTAssertEqual(Array(rig.runner.events.dropFirst(18)), [.mouse(.move, a, clicks: 0), .wheel(a, down: 3, right: -2)])
        let key = StageKey(code: 0, modifiers: [.command, .shift])
        XCTAssertEqual(rig.ask(4, .input(hand, .key(0, [.command, .shift]))), .done(1))
        XCTAssertEqual(Array(rig.runner.events.dropFirst(20)), [.press(key), .lift(key)])
        XCTAssertEqual(rig.runner.reached, ["100/1000"])
    }

    func testTextGoesByWholeCharacters() throws {
        let rig = try rig(), string = "ae\u{301}👩‍👧🇧🇬\n\t"
        XCTAssertEqual(rig.ask(1, .input(hand, text(string))), .done(6))
        XCTAssertEqual(rig.runner.events, strikes(string), "and no activation record")
        XCTAssertEqual(rig.runner.events.compactMap { event -> String? in if case .press(let key) = event { key.text?.string ?? "key \(key.code)" } else { nil } }, ["a", "e\u{301}", "👩‍👧", "🇧🇬", "key 36", "key 48"])
    }

    func testTextThatCannotBeTypedIsRefusedBeforeAnythingIsSent() throws {
        let rig = try rig()
        for (n, bad) in ["ab\u{7}", "a\r\nb", "a\u{7F}", "a\u{F702}", "a" + String(repeating: "\u{301}", count: 20)].enumerated() {
            XCTAssertEqual(rig.ask(UInt32(n + 1), .input(hand, text(bad))), .refused(.badText), "\(n)")
        }
        XCTAssertEqual(rig.runner.events, [])
    }

    /// Whoever prints a request, by whatever way, gets the count.
    func testTheTextIsNeverPrinted() {
        let request = StageMessage.request(1, .input(hand, text("hunter2"))), event = StageEvent.press(StageKey("Ω"))
        var dumped = ""
        dump(request, to: &dumped)
        dump(event, to: &dumped)
        for printed in ["\(request)", String(reflecting: request), "\(event)", String(reflecting: event), dumped] {
            XCTAssertFalse(printed.contains("hunter2") || printed.contains("Ω"))
        }
        XCTAssertTrue("\(request)".contains("7 characters"))
    }

    func testAPointAtTheEdge() {
        func refusal(_ x: Int, _ y: Int) -> StageRefusal? { StageRequest.input(hand, .click(StagePoint(x: x, y: y), clicks: 1)).refusal }
        XCTAssertNil(refusal(0, 0))
        XCTAssertNil(refusal(799, 599))
        for (x, y) in [(-1, 0), (0, -1), (800, 0), (0, 600)] { XCTAssertEqual(refusal(x, y), .outside) }
    }

    // MARK: What must hold

    func testWhatMustHoldBeforeTheFirstEvent() throws {
        let rows: [(String, StageRefusal, (inout StageFakeRunner.State) -> Void)] = [
            ("its pid is another program's", .notOurs, { $0.processes[100] = 1001 }), ("it has ended", .notOurs, { $0.processes[100] = nil }),
            ("no window", .noWindow, { $0.windows = [] }), ("the number is another program's window", .noWindow, { $0.windows = [self.listed(pid: 90)] }),
            ("a menu", .noWindow, { $0.windows = [self.listed(layer: 101)] }), ("one point to the right", .moved, { $0.windows = [self.listed(1000, self.moved(1789))] }),
            ("one point wider", .moved, { $0.windows = [self.listed(1000, self.moved(1788, width: 801))] }), ("in front", .inFront, { $0.front = 100 }), ("nobody knows who is in front", .inFront, { $0.front = nil }),
        ]
        for (what, why, change) in rows {
            for input in [click(), drag, .scroll(a, down: 1, right: 0), .key(0, []), text("a")] {
                let rig = try rig()
                rig.runner.change(change)
                XCTAssertEqual(rig.ask(2, .input(hand, input)), .refused(why), what)
                XCTAssertEqual(rig.runner.events, [], what)
            }
        }
    }

    func testAWindowThatIsNotOnTheInvisibleDisplay() throws {
        var state = StageFakeRunner.State()
        state.fixed = [1000]
        let never = try rig(state)
        XCTAssertEqual(never.ask(2, .input(StageHand(app: app, window: 1000, rect: StageFakeRunner.first), click())), .refused(.notInside))
        let going = try rig()
        going.runner.change { $0.fixed = [1000] }
        XCTAssertEqual(going.ask(2, .bringHome(app)), .home(left: 1))
        XCTAssertEqual(going.ask(3, .input(hand, click())), .refused(.notInside), "it was sent home, though it is still there")
        XCTAssertEqual(never.runner.events + going.runner.events, [])
    }

    /// The change comes right after the second of eight steps of a drag, and while the third key is down.
    func testWhatStopsHoldingInTheMiddle() throws {
        let rows: [(String, StageRefusal, @Sendable (Rig) -> Void)] = [
            ("it moved by a point", .moved, { [r = moved(1789)] in $0.runner.change { $0.windows = [StageListed(id: 1000, pid: 100, layer: 0, rect: r)] } }),
            ("it closed", .noWindow, { $0.runner.change { $0.windows = [] } }), ("in front", .tookFront, { $0.runner.change { $0.front = 100 } }), ("nobody knows who is in front", .inFront, { $0.runner.change { $0.front = nil } }),
            ("the display has gone and macOS has not said so", .noDisplay, { $0.maker.change(tells: false) { held, _ in held = nil } }),
        ]
        for (what, why, change) in rows {
            let one = try rig()
            one.runner.afterEvent { [weak one] in if $0 == 6, let one { change(one) } }
            XCTAssertEqual(one.ask(2, .input(hand, drag)), .partly(0, why), what)
            XCTAssertEqual(one.runner.events.count, 7, what)
            XCTAssertEqual(one.runner.events.last, .mouse(.up, StagePoint(x: 120, y: 140), clicks: 1, isDrag: true), what)
            let two = try rig()
            two.runner.afterEvent { [weak two] in if $0 == 5, let two { change(two) } }
            XCTAssertEqual(two.ask(2, .input(hand, text("abcdef"))), .partly(3, why), what)
            XCTAssertEqual(two.runner.events, strikes("abc"), what)
        }
    }

    func testAProgramThatEndsInTheMiddleGetsNothingMore() throws {
        for time in [nil, 1001] as [UInt64?] {   // gone, and its pid given to another program
            let one = try rig()
            one.runner.afterEvent { [weak one] in if $0 == 6 { one?.runner.change { $0.processes[100] = time } } }
            XCTAssertEqual(one.ask(2, .input(hand, drag)), .partly(0, .notOurs))
            one.heard("its end") { $0 == .ended(self.app) }
            XCTAssertEqual(one.runner.events.count, 6)
            XCTAssertEqual(ups(one), 0)
            let two = try rig()
            two.runner.afterEvent { [weak two] in if $0 == 5 { two?.runner.change { $0.processes[100] = time } } }
            XCTAssertEqual(two.ask(2, .input(hand, text("abcdef"))), .partly(2, .notOurs))
            XCTAssertEqual(two.runner.events.count, 5)
        }
    }

    func testAnEventMacOSDoesNotTake() throws {
        let rig = try rig()
        rig.runner.change { $0.takesEvents = false }
        XCTAssertEqual(rig.ask(2, .input(hand, click())), .refused(.notSent))
        rig.runner.change { $0.takesEvents = true }
        rig.runner.afterEvent { [weak rig] in if $0 == 3 { rig?.runner.change { $0.takesEvents = false } } }
        XCTAssertEqual(rig.ask(3, .input(hand, click())), .partly(0, .notSent))
        XCTAssertEqual(rig.runner.events.count, 3, "no button went down, so none comes up")
    }

    // MARK: The end in the middle

    func testAStopDuringADragLetsTheButtonGoBeforeTheWindowsGoHome() throws {
        let rig = try rig { $0.apps.pace = 1 }
        rig.runner.afterEvent { [weak rig] in if $0 == 6 { rig?.say(.stop) } }
        rig.say(.request(2, .input(hand, drag)))
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual([downs(rig), ups(rig)], [1, 1])
        XCTAssertEqual(rig.runner.events.last?.isRelease, true)
        XCTAssertLessThan(rig.runner.events.count, 13, "the drag did not go on")
        let log = rig.runner.log
        XCTAssertLessThan(try XCTUnwrap(log.lastIndex(of: "event")), try XCTUnwrap(log.lastIndex(of: "move 1000")))
        XCTAssertEqual(rig.rect(1000), Rig.home)
    }

    func testProsperGoneDuringAText() throws {
        let rig = try rig { $0.apps.pace = 1 }
        rig.runner.afterEvent { [weak rig] in if $0 == 5 { rig?.shut() } }
        rig.say(.request(2, .input(hand, text(String(repeating: "a", count: 200)))))
        XCTAssertEqual(rig.exits.wait(3), [.done])
        assertNoKeyIsDown(rig)
        XCTAssertLessThan(rig.runner.events.count, 100)
        XCTAssertEqual(rig.rect(1000), Rig.home)
    }

    func testTheDisplayGoesDuringADrag() throws {
        let rig = try rig { $0.apps.pace = 1 }
        rig.runner.afterEvent { [weak rig] in if $0 == 6 { rig?.maker.change { held, _ in held = nil } } }
        rig.say(.request(2, .input(hand, drag)))
        guard case .failed? = rig.hearWord() else { return XCTFail("not failed") }
        XCTAssertEqual(rig.exits.wait(3), [.failed])
        XCTAssertEqual([downs(rig), ups(rig)], [1, 1])
        XCTAssertEqual(rig.runner.log.last, "move 1000")
    }

    func testAQuitDuringADragIsBusyAndTheDragGoesOn() throws {
        let rig = try rig { $0.apps.pace = 1 }, app = app
        rig.runner.afterEvent { [weak rig] in if $0 == 6 { rig?.say(.request(3, .quit(app))) } }
        rig.say(.request(2, .input(hand, drag)))
        XCTAssertEqual(rig.hearWord(), .answer(3, .refused(.busy)))
        XCTAssertEqual(rig.hearWord(), .answer(2, .done(1)))
        XCTAssertEqual(rig.runner.asked("quit"), [])
        XCTAssertEqual(rig.ask(4, .quit(app)), .ended)
    }

    /// The pauses are not slept: other requests are answered while a text is on its way.
    func testALongTextHoldsNobodyUp() throws {
        let rig = try rig { $0.apps.pace = 1 }, other = rig.open("Other", pid: 101)
        rig.say(.request(2, .input(hand, text(String(repeating: "a", count: 100)))))
        guard case .windows(let windows, _, _)? = rig.ask(3, .windows) else { return XCTFail("no list") }
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(rig.ask(4, .input(hand, click())), .refused(.busy))
        XCTAssertEqual(rig.ask(5, .input(StageHand(app: other, window: 1010, rect: Rig.inside), text("b"))), .done(1), "another program does not wait")
        XCTAssertEqual(rig.hearWord(), .answer(2, .done(100)))
        XCTAssertEqual(rig.runner.reached, ["100/1000", "101/1010"])
    }

    func testATextThatTakesTooLong() throws {
        let rig = try rig { ($0.apps.pace, $0.apps.input) = (1, 0.5) }
        guard case .partly(let count, .tooSlow)? = rig.ask(2, .input(hand, text(String(repeating: "a", count: 500)))) else { return XCTFail("not ended") }
        XCTAssertGreaterThan(count, 0)
        XCTAssertLessThan(count, 500)
        XCTAssertEqual(rig.runner.events.count, Int(count) * 2)
    }

    // MARK: Passwords, records, private calls

    /// #3114: only for a program that does not say where its cursor is; the rule itself is in StageFocusTests.
    func testSecureInput() throws {
        var state = StageFakeRunner.State()
        state.focus = .unknown
        let rig = try rig(state)
        rig.runner.change { $0.isSecure = true }
        XCTAssertEqual(rig.ask(1, .input(hand, text("abc"))), .refused(.focusUnknown))
        XCTAssertEqual(rig.ask(2, .input(hand, .key(0, []))), .refused(.focusUnknown))
        XCTAssertEqual(rig.runner.events, [])
        XCTAssertEqual(rig.ask(3, .input(hand, click())), .done(1), "a click tells nobody a password")
        let later = try self.rig(state)
        later.runner.afterEvent { [weak later] in if $0 == 4 { later?.runner.change { $0.isSecure = true } } }
        XCTAssertEqual(later.ask(1, .input(hand, text("abcdef"))), .partly(2, .focusUnknown))
        XCTAssertEqual(later.runner.events, strikes("ab"))
        let down = try self.rig(state)
        down.runner.afterEvent { [weak down] in if $0 == 5 { down?.runner.change { $0.isSecure = true } } }
        XCTAssertEqual(down.ask(1, .input(hand, text("abcdef"))), .partly(3, .focusUnknown))
        XCTAssertEqual(down.runner.events, strikes("abc"), "the key that was down came up")
    }

    func testTheRecordsGoOnceForAWindow() throws {
        let rig = try rig(), second = StageHand(app: app, window: 1001, rect: moved(1900))
        rig.runner.change { [w = listed(1001, moved(1900))] in $0.windows.append(w) }
        var number: UInt32 = 1
        func send(_ hand: StageHand, _ input: StageInput, _ total: Int, line: UInt = #line) {
            number += 1
            XCTAssertEqual(rig.ask(number, .input(hand, input)), .done(1), line: line)
            XCTAssertEqual(records(rig), total, line: line)
        }
        send(hand, click(), 1)
        send(hand, drag, 1)
        send(second, click(), 2)
        send(hand, click(), 3)
        send(second, .key(0, []), 3)
        send(hand, click(), 4)
        rig.runner.change { $0.front = 100 }
        XCTAssertEqual(rig.ask(90, .input(hand, click())), .refused(.inFront))
        rig.runner.change { $0.front = 90 }
        send(hand, click(), 5)
        let short = try self.rig { $0.apps.active = 0 }
        for n in 1...2 as ClosedRange<UInt32> { XCTAssertEqual(short.ask(n, .input(hand, click())), .done(1)) }
        XCTAssertEqual(records(short), 2, "their time was over")
    }

    func testNoRecordForAWindowOfAnotherProcess() throws {
        let rig = try rig()
        rig.runner.change { $0.owners = [1000: 90] }
        XCTAssertEqual(rig.ask(1, .input(hand, click())), .refused(.notOurs))
        XCTAssertEqual(rig.runner.events, [])
    }

    func testAMissingPrivateCallTakesItsKindsOnly() throws {
        let rig = try rig(), inputs = [click(), drag, .scroll(a, down: 1, right: 0), .key(0, []), text("a")]
        for need in StageInput.Need.allCases {
            rig.runner.change { $0.missing = [need] }
            for (n, input) in inputs.enumerated() {
                XCTAssertEqual(rig.ask(UInt32(n + 1), .input(hand, input)), input.need == need ? .refused(.missingCall) : .done(1))
            }
        }
    }

    /// #3107, a row of QA: the program ends in the long pause after the records, so the look sees it before the next event does.
    func testAProgramThatEndsBetweenTwoEvents() throws {
        for time in [nil, 1001] as [UInt64?] {
            let rig = try StageAppsRig { $0.apps.settle = 0; $0.apps.pace = 1 }, app = rig.open()
            rig.runner.afterEvent { [weak rig] in if $0 == 2 { rig?.runner.change { $0.processes[100] = time } } }
            let hand = StageHand(app: app, window: 1000, rect: StageAppsRig.inside)
            XCTAssertEqual(rig.ask(2, .input(hand, .click(StagePoint(x: 1, y: 1), clicks: 1))), .partly(0, .notOurs))
            rig.heard("its end") { $0 == .ended(app) }
            XCTAssertEqual(rig.runner.events, [.active, .focus])
        }
    }

    // MARK: The try by hand

    func testTheTryClicksTypesAndScrolls() {
        XCTAssertEqual(StageTry.next(2, hand), .request(4, .input(hand, .click(StagePoint(x: 400, y: 300), clicks: 1))))
        XCTAssertEqual(StageTry.next(4, hand), .request(5, .input(hand, text("abc"))))
        for (n, code) in [36, 123, 51].enumerated() { XCTAssertEqual(StageTry.next(UInt32(n) + 5, hand), .request(UInt32(n) + 6, .input(hand, .key(UInt8(code), [])))) }
        XCTAssertEqual(StageTry.next(8, hand), .request(9, .input(hand, .scroll(StagePoint(x: 400, y: 300), down: 3, right: 0))))
        XCTAssertTrue(StageTry.next(9, hand) == nil)
        XCTAssertTrue(StageTry.next(2, nil) == nil, "without the last word")
    }
}
