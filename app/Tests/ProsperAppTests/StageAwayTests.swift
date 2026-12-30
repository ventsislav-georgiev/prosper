import Foundation
@testable import ProsperAppStageCore
import XCTest

private let real = StageDisplay(id: 1, vendor: 1, product: 1, serial: 1, isMain: true, width: 1728, height: 1117)

extension StageAppsRig {
    /// As measured: the real display leaves the list, and ours is the only and main one.
    func lock(tells: Bool = true) {
        maker.mark(locked: true, tells: tells) { held, others in
            others = []
            held?.isMain = true
            held?.x = 0
        }
    }
    func unlock(id: UInt32 = StageFakeDisplay.id, x: Int = 1728) {
        maker.mark(locked: false) { held, others in
            others = [real]
            held?.id = id
            held?.isMain = false
            held?.isMirrored = false
            held?.x = x
        }
    }
}

/// #3108: the Mac is locked or its screen goes off while the helper holds a display and programs. Lock, displays, windows
/// and programs are made up: nothing here locks, sleeps or asks macOS.
final class StageAwayTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let app = StageAppID(pid: 100, started: 1000), a = StagePoint(x: 100, y: 100), b = StagePoint(x: 180, y: 260)
    private let bundle = "/Applications/Example.app"
    private var hand: StageHand { StageHand(app: app, window: 1000, rect: Rig.inside) }
    private func text(_ s: String) -> StageInput { .text(StageText(s)) }
    private func strikes(_ s: String) -> [StageEvent] { s.flatMap { [.press(StageKey($0)), .lift(StageKey($0))] } }

    /// One app with one window on the invisible display, and its start over.
    private func rig(_ state: StageFakeRunner.State = .init(), _ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        let rig = try Rig(state) { $0.apps.settle = 0; change(&$0) }
        rig.open()
        return rig
    }

    private func hears(_ rig: Rig, away: Bool, line: UInt = #line) { rig.heard("away \(away)", line: line) { $0 == .away(away) } }
    private func aways(_ rig: Rig) -> [Bool] {
        while rig.hear(0.1) != nil {}
        return rig.news.compactMap { if case .away(let isAway) = $0 { isAway } else { nil } }
    }
    private func reason(_ m: StageMessage?) -> String? { if case .failed(let r) = m { r } else { nil } }

    // MARK: What says away

    func testWhatCountsAsAway() {
        let ours = StageDisplay(id: 77, vendor: StageOrder.vendor, product: StageOrder.product, serial: 9, width: 1440, height: 900)
        var asleep = real, beta = ours
        asleep.isAsleep = true
        (beta.id, beta.serial) = (78, 8)
        let rows: [(String, [StageDisplay], Bool, Bool)] = [
            ("a real one", [real, ours], false, false), ("locked, the screen still on", [real, ours], true, true),
            ("asleep", [asleep, ours], false, true), ("one of two asleep", [asleep, ours, real], false, false),
            ("ours alone", [ours], false, true), ("that of another Prosper", [ours, beta], false, true), ("none", [], false, true),
        ]
        for (what, list, isLocked, want) in rows { XCTAssertEqual(StageDisplay.isAway(list, ours: 77, isLocked: isLocked), want, what) }
        var unnamed = ours
        (unnamed.vendor, unnamed.product) = (5, 5)
        XCTAssertTrue(StageDisplay.isAway([unnamed], ours: 77, isLocked: false), "ours by its id")
    }

    func testTheMarkOfTheLock() {
        XCTAssertTrue(VirtualDisplayMaker.isLocked(["CGSSessionScreenIsLocked": true]))
        XCTAssertFalse(VirtualDisplayMaker.isLocked(["CGSSessionScreenIsLocked": false]))
        XCTAssertFalse(VirtualDisplayMaker.isLocked(["kCGSSessionOnConsoleKey": true]), "macOS leaves the key out")
        XCTAssertFalse(VirtualDisplayMaker.isLocked(nil))
    }

    // MARK: A lock

    func testALockInTheMiddleOfAText() throws {
        let rig = try rig { $0.apps.pace = 1 }
        rig.runner.afterEvent { [weak rig] in if $0 == 5, let rig { rig.lock() } }
        XCTAssertEqual(rig.ask(2, .input(hand, text("abcdef"))), .partly(3, .away))
        XCTAssertEqual(rig.runner.events, strikes("abc"), "the key that was down came up and counts, and nothing more went out")
        hears(rig, away: true)
        XCTAssertEqual(rig.ask(3, .input(hand, text("a"))), .refused(.away))
        XCTAssertEqual(rig.runner.events.count, 6)
    }

    /// macOS has not told of a change yet: the look before the next event finds it.
    func testALockInTheMiddleOfADragLetsTheButtonGo() throws {
        let rig = try rig { $0.apps.slow = 60 }
        rig.runner.afterEvent { [weak rig] in if $0 == 6, let rig { rig.lock(tells: false) } }
        XCTAssertEqual(rig.ask(2, .input(hand, .drag(from: a, to: b))), .partly(0, .away))
        XCTAssertEqual(rig.runner.events.count, 7)
        XCTAssertEqual(rig.runner.events.last?.isRelease, true)
    }

    /// The lock screen takes the front and macOS gives it to our program after it; the display has another id and place.
    func testALockBetweenTwoRequests() throws {
        let rig = try rig { $0.apps.after = 30 }
        let click = StageInput.click(a, clicks: 1)
        func records() -> Int { rig.runner.events.count { $0 == .active } }
        XCTAssertEqual(rig.ask(1, .input(hand, click)), .done(1))
        let once = records(), moves = rig.runner.asked("move").count
        XCTAssertGreaterThan(once, 0)
        rig.lock()
        rig.runner.change(tell: 100) { $0.front = 100 }
        hears(rig, away: true)
        for (n, request) in [StageRequest.open(bundle: bundle, file: nil), .bringHome(app), .quit(app), .input(hand, click), .personInput(hand, click)].enumerated() {
            XCTAssertEqual(rig.ask(UInt32(10 + n), request), .refused(.away))
        }
        XCTAssertEqual(rig.ask(20, .windows), .windows([StageWindow(id: 1000, app: app, rect: Rig.inside, isInside: false, stays: false)], foreign: 0, more: 0))
        XCTAssertEqual(rig.ask(21, .resume(app)), .done(0))
        XCTAssertEqual(rig.ask(22, .takeOver(app)), .done(0), "#3243: a person can take it, and give it back")
        XCTAssertEqual(rig.ask(23, .giveBack(app)), .done(0))
        usleep(150_000)
        XCTAssertEqual(rig.runner.asked("move").count, moves, "no window was moved")
        XCTAssertEqual(rig.runner.asked("quit"), [])

        rig.unlock(id: 91, x: 3000)
        hears(rig, away: false)
        let now = try XCTUnwrap(StageRect(x: 3060, y: 50, width: 800, height: 600))
        rig.until("the window is on the display again") { rig.rect(1000) == now }
        let again = StageHand(app: app, window: 1000, rect: now)
        XCTAssertEqual(rig.ask(30, .input(again, click)), .refused(.inFront), "the person may be using it")
        rig.runner.change { $0.front = 90 }
        XCTAssertEqual(rig.ask(31, .input(again, click)), .done(1))
        XCTAssertEqual(records(), once * 2, "it was told anew that it is active")
        XCTAssertEqual(aways(rig), [true, false], "once for each change")
        XCTAssertEqual(rig.runner.asked("front"), [], "nobody was given the front")
        XCTAssertFalse(rig.news.contains { if case .tookFront = $0 { true } else { false } })

        rig.say(.stop)
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual(rig.rect(1000), Rig.home, "home is the real display, not ours under its new id")
    }

    /// The guard sees our program in front in the same moment as the lock.
    func testTheGuardAsksForTheLockBeforeItBlamesAProgram() throws {
        let rig = try rig { ($0.apps.after, $0.apps.slow) = (30, 60) }
        XCTAssertEqual(rig.ask(1, .input(hand, text("a"))), .done(1))
        rig.lock(tells: false)
        rig.runner.change { $0.front = 100 }
        hears(rig, away: true)
        XCTAssertFalse(rig.news.contains(.tookFront(app, isPaused: false)))
        XCTAssertEqual(rig.runner.asked("front"), [])
    }

    func testNobodyTellsOfTheLockAndNoProgramIsHeld() throws {
        let rig = try Rig()
        rig.maker.mark(locked: true, tells: false)
        XCTAssertEqual(rig.ask(1, .open(bundle: bundle, file: nil)), .refused(.away))
        rig.maker.mark(locked: false, tells: false)
        hears(rig, away: false)
        rig.open()
        rig.maker.mark(locked: true, tells: false)
        rig.until("the look finds it") { _ = rig.hear(0.02); return rig.news.last == .away(true) }
    }

    func testAPausedProgramStaysPaused() throws {
        let rig = try rig { $0.apps.after = 30 }
        XCTAssertEqual(rig.ask(1, .input(hand, text("a"))), .done(1))
        rig.runner.change { $0.front = 100 }
        rig.heard("the first time") { $0 == .tookFront(self.app, isPaused: false) }
        let seen = rig.runner.frontQuestions
        rig.until("two looks") { rig.runner.frontQuestions >= seen + 2 }
        rig.runner.change { $0.front = 100 }
        rig.heard("the second time") { $0 == .tookFront(self.app, isPaused: true) }
        rig.lock()
        hears(rig, away: true)
        rig.runner.change { $0.front = 90 }
        rig.unlock()
        hears(rig, away: false)
        XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .refused(.paused))
    }

    func testAwayBackAndAwayAgainAtOnceIsOneChange() throws {
        let rig = try rig { $0.settle = 0.3 }
        rig.lock()
        hears(rig, away: true)
        rig.unlock()
        usleep(50_000)
        XCTAssertEqual(rig.ask(1, .input(hand, text("a"))), .refused(.away), "not right long enough")
        rig.lock()
        usleep(350_000)
        rig.unlock()
        hears(rig, away: false)
        XCTAssertEqual(aways(rig), [true, false])
    }

    // MARK: A start and a quit under way

    func testAStartGoesOnAfterTheLock() throws {
        var state = StageFakeRunner.State()
        state.answers = false
        let rig = try Rig(state) { $0.apps.start = 0.5 }
        rig.say(.request(1, .open(bundle: bundle, file: nil)))
        rig.until("asked") { !rig.runner.asked("start").isEmpty }
        rig.lock()
        hears(rig, away: true)
        usleep(700_000)
        rig.runner.change {
            $0.processes[100] = 1000
            $0.windows = [StageListed(id: 1000, pid: 100, layer: 0, rect: StageFakeRunner.first)]
        }
        rig.runner.answerStart(100)
        XCTAssertNil(rig.hearWord(0.2), "its limit is over, but it stood still")
        XCTAssertEqual(rig.runner.asked("move"), [])
        rig.unlock()
        XCTAssertEqual(rig.hearWord(), .answer(1, .opened(app, windows: 1)))
        XCTAssertEqual(rig.rect(1000), Rig.inside)
    }

    /// Its limit was over during the lock, and macOS says the pid only after it. The front it took is given back as in any start.
    func testAStartThatMacOSAnswersAfterTheLock() throws {
        var state = StageFakeRunner.State()
        state.answers = false
        let rig = try Rig(state) { ($0.apps.start, $0.apps.settle) = (0.6, 0) }
        rig.say(.request(1, .open(bundle: bundle, file: nil)))
        rig.until("asked") { !rig.runner.asked("start").isEmpty }
        rig.lock()
        hears(rig, away: true)
        usleep(800_000)
        rig.unlock()
        hears(rig, away: false)
        XCTAssertNil(rig.hearWord(0.1))
        rig.runner.change {
            $0.processes[100] = 1000
            $0.windows = [StageListed(id: 1000, pid: 100, layer: 0, rect: StageFakeRunner.first)]
            $0.front = 100
        }
        rig.runner.answerStart(100)
        XCTAssertEqual(rig.hearWord(), .answer(1, .opened(app, windows: 1)))
        XCTAssertEqual(rig.runner.asked("front"), ["front 90"])
    }

    func testAWayHomeGoesOnAfterTheLock() throws {
        let rig = try rig { ($0.apps.home, $0.apps.refuses) = (0.5, 60) }
        rig.runner.change { $0.fixed = [1000] }
        rig.say(.request(2, .bringHome(app)))
        rig.until("asked home") { rig.runner.asked("move").count > 1 }
        rig.lock()
        hears(rig, away: true)
        usleep(700_000)
        rig.unlock()
        hears(rig, away: false)
        XCTAssertNil(rig.hearWord(0.1), "its limit stood still")
        rig.runner.change { $0.fixed = [] }
        XCTAssertEqual(rig.hearWord(), .answer(2, .home(left: 0)))
        XCTAssertEqual(rig.rect(1000), Rig.home)
    }

    /// The look has seen no lock, and it comes before the look reads the windows and the displays.
    func testALockInTheMiddleOfALookMovesNothing() throws {
        let rig = try rig(), moves = rig.runner.asked("move").count
        rig.runner.inNextList { [weak rig] in rig?.lock() }
        rig.runner.change(tell: 100) { _ in }
        hears(rig, away: true)
        usleep(100_000)
        XCTAssertEqual(rig.runner.asked("move").count, moves)
        XCTAssertEqual(rig.rect(1000), Rig.inside)
    }

    func testAStartThatFailsWhileAwayIsAnswered() throws {
        var state = StageFakeRunner.State()
        state.answers = false
        let rig = try Rig(state)
        rig.say(.request(1, .open(bundle: bundle, file: nil)))
        rig.until("asked") { !rig.runner.asked("start").isEmpty }
        rig.lock()
        hears(rig, away: true)
        rig.runner.answerStart(nil)
        XCTAssertEqual(rig.hearWord(), .answer(1, .refused(.notStarted)))
    }

    func testAQuitGoesOnAfterTheLockOrEndsDuringIt() throws {
        for ends in [false, true] {
            var state = StageFakeRunner.State()
            state.quits = false
            let rig = try rig(state) { $0.apps.quit = 0.4 }
            rig.say(.request(2, .quit(app)))
            rig.until("asked") { !rig.runner.asked("quit").isEmpty }
            rig.lock()
            hears(rig, away: true)
            XCTAssertNil(rig.hearWord(0.6), "its limit stood still")
            XCTAssertEqual(rig.rect(1000), Rig.inside)
            if ends {
                rig.runner.change { $0.processes[100] = nil }
                XCTAssertEqual(rig.hearWord(), .answer(2, .ended))
            } else {
                rig.unlock()
                hears(rig, away: false)
                XCTAssertNil(rig.hearWord(0.1), "and goes on")
                XCTAssertEqual(rig.hearWord(), .answer(2, .stillOpen(left: 0)))
                XCTAssertEqual(rig.rect(1000), Rig.home)
            }
        }
    }

    // MARK: The display is wrong

    func testMainOrMirroredWhileAwayIsNoEnd() throws {
        for mirrored in [false, true] {
            let rig = try rig { $0.wrong = 0.05 }
            rig.maker.mark(locked: true) { held, _ in
                held?.isMain = !mirrored
                held?.isMirrored = mirrored
            }
            hears(rig, away: true)
            usleep(200_000)
            rig.maker.mark(locked: false)   // still wrong, and longer than `wrong`
            XCTAssertNil(rig.hearWord(0.2))
            rig.unlock()
            hears(rig, away: false)
            XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .done(1))
        }
    }

    func testNotRightInTimeAfterTheLockIsAnEnd() throws {
        XCTAssertEqual(StageServerLimits().back, 8)
        let rig = try rig { $0.back = 0.2 }
        rig.lock()
        hears(rig, away: true)
        rig.maker.mark(locked: false) { _, others in others = [real] }
        XCTAssertEqual(reason(rig.hearWord()), "macOS made the invisible display the main one, so Prosper took it away again.")
        XCTAssertEqual(rig.exits.wait(5), [.failed])
        XCTAssertEqual(aways(rig), [true])
        XCTAssertEqual(rig.rect(1000), Rig.home)
    }

    func testWrongForAMomentBeforeTheLockIsNoEnd() throws {
        let rig = try rig { $0.wrong = 0.5 }
        rig.maker.change { held, _ in
            held?.isMain = true
            held?.x = 0
        }
        XCTAssertNil(rig.hearWord(0.2))
        XCTAssertEqual(rig.rect(1000), Rig.inside, "nothing is moved in between")
        XCTAssertEqual(aways(rig), [], "nothing says away yet")
        rig.lock()
        XCTAssertNil(rig.hearWord(0.6))
        rig.unlock()
        hears(rig, away: false)
        XCTAssertEqual(aways(rig), [true, false])
    }

    func testWrongForAMomentAndRightAgainIsNothing() throws {
        let rig = try rig { $0.wrong = 0.3 }
        rig.maker.change { held, _ in held?.isMain = true }
        usleep(100_000)
        rig.maker.change { held, _ in held?.isMain = false }
        XCTAssertNil(rig.hearWord(0.5))
        XCTAssertEqual(aways(rig), [])
        XCTAssertEqual(rig.ask(2, .input(hand, text("a"))), .done(1))
    }

    func testWrongWithoutALockIsAnEnd() throws {
        XCTAssertEqual(StageServerLimits().wrong, 1)
        let rig = try rig { $0.wrong = 0.3 }, began = Date()
        rig.maker.change { held, _ in held?.isMirrored = true }
        XCTAssertEqual(reason(rig.hearWord()), "macOS mirrored the invisible display, so Prosper took it away again.")
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 0.25)
        XCTAssertEqual(rig.exits.wait(5), [.failed])
    }

    // MARK: Starting

    func testNoDisplayIsMadeWhileAway() throws {
        let rig = try Rig(isReady: false, isLocked: true)
        XCTAssertEqual(rig.hear(), .news(.away(true)))
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertEqual(rig.maker.log, [])
    }

    func testALockBeforeReadyLetsTheDisplayGo() throws {
        let rig = try Rig(isReady: false) { $0.settle = 1 }
        rig.until("made") { rig.maker.isHeld }
        rig.lock()
        XCTAssertEqual(rig.hear(), .news(.away(true)), "and no word of a main display")
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertEqual(rig.maker.log, ["make 9", "let go"])
    }

    // MARK: The end while away

    /// With the screen on the windows go home as always; with it off there is no display to bring them to.
    func testAStopWhileAway() throws {
        for isOff in [false, true] {
            let rig = try rig { $0.leave = 0.5 }
            if isOff { rig.lock() } else { rig.maker.mark(locked: true) }
            hears(rig, away: true)
            rig.say(.stop)
            XCTAssertEqual(rig.hearWord(), .stopped)
            XCTAssertEqual(rig.exits.wait(5), [.done])
            XCTAssertEqual(rig.rect(1000), isOff ? Rig.inside : Rig.home)
            XCTAssertEqual(rig.news.contains(.left(windows: 1)), isOff)
            XCTAssertFalse(rig.maker.isHeld)
            XCTAssertEqual(rig.runner.watched, [])
        }
    }

    func testProsperGoneWhileAway() throws {
        let rig = try rig()
        rig.lock()
        hears(rig, away: true)
        rig.shut()
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertFalse(rig.maker.isHeld)
        XCTAssertEqual(rig.runner.asked("quit"), [])
    }

    func testAProgramThatEndsWhileAwayIsToldOnce() throws {
        let rig = try rig()
        rig.lock()
        hears(rig, away: true)
        rig.runner.change { $0.processes[100] = nil; $0.windows = [] }
        rig.heard("its end") { $0 == .ended(self.app) }
        rig.unlock()
        hears(rig, away: false)
        XCTAssertEqual(rig.news.count { $0 == .ended(app) }, 1)
        rig.open(pid: 101)
    }

    func testTheDisplayGoneWhileAwayIsAnEnd() throws {
        let rig = try rig { $0.leave = 0.3 }
        rig.lock()
        hears(rig, away: true)
        rig.maker.change { held, _ in held = nil }
        XCTAssertEqual(reason(rig.hearWord()), "macOS took the invisible display away.")
        XCTAssertEqual(rig.exits.wait(5), [.failed])
    }

    func testALockWhileTheHelperLeavesChangesNothing() throws {
        let rig = try rig { $0.leave = 1 }
        rig.runner.change { $0.fixed = [1000] }
        rig.say(.stop)
        rig.until("asked home") { rig.runner.asked("move").count > 1 }
        rig.lock()
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual(rig.exits.wait(5), [.done])
        XCTAssertFalse(rig.news.contains(.away(true)))
    }
}
