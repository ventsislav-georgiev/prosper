import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3195: "opened" goes out when the windows are at rest. All made up. What a window looks like is worked out inside the
/// question for the window list, so a Mac that stands still for a moment changes no result: a late look sees a late window.
final class StageRestTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let bundle = "/Applications/Example.app", app = StageAppID(pid: 100, started: 1000)

    /// Calculator's window as measured in the try: milliseconds, how far it is from its last place, its size.
    private static let growth: [(ms: Double, x: Int, y: Int, width: Int, height: Int)] =
        [(0, 2, 3, 226, 402), (16, 1, 2, 228, 404), (49, 1, 1, 228, 406), (63, 0, 0, 230, 408), (132, 0, -1, 230, 410), (173, 0, 0, 230, 408)]
    private static let grown = StageRect(x: 1788, y: 50, width: 230, height: 408)!

    /// Changes the window `id` in every question for the list, from the first that finds it on. Holds its own lock.
    private final class Life: @unchecked Sendable {
        private let lock = NSLock()
        private var start: Double?, steps = 0, isOver = false
        static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

        /// Since the window was first seen.
        var age: Double { lock.withLock { start.map { Self.now() - $0 } ?? 0 } }
        func stop() { lock.withLock { isOver = true } }

        func run(_ id: UInt32, in runner: StageFakeRunner, _ body: @escaping @Sendable (_ old: StageRect, _ ms: Double, _ step: Int) -> StageRect?) {
            runner.inNextList { [weak runner] in
                guard let runner, !self.lock.withLock({ self.isOver }) else { return }
                if let old = runner.now.windows.first(where: { $0.id == id }) {
                    let (ms, step) = self.lock.withLock { () -> (Double, Int) in
                        self.start = self.start ?? Self.now()
                        self.steps += 1
                        return ((Self.now() - (self.start ?? 0)) * 1000, self.steps)
                    }
                    if let rect = body(old.rect, ms, step) {
                        runner.change { state in
                            state.windows = state.windows.map { $0.id == id ? StageListed(id: id, pid: $0.pid, layer: $0.layer, rect: rect) : $0 }
                        }
                    }
                }
                self.run(id, in: runner, body)
            }
        }
    }
    /// Grows as Calculator's does, also after it was moved.
    private func grows(_ id: UInt32, _ runner: StageFakeRunner) -> Life {
        let life = Life()
        life.run(id, in: runner) { old, ms, _ in
            guard let now = Self.growth.last(where: { $0.ms <= ms }) else { return nil }
            let (x, y) = old.x >= 1728 ? (1788, 50) : (74, 62)
            return StageRect(x: x + now.x, y: y + now.y, width: now.width, height: now.height)
        }
        return life
    }
    /// Another size at each look, in the same place.
    private func restless(_ id: UInt32, _ runner: StageFakeRunner) -> Life {
        let life = Life()
        life.run(id, in: runner) { old, _, step in StageRect(x: old.x, y: old.y, width: 300 + step % 500, height: 300) }
        return life
    }

    private func rig(_ change: (inout StageServerLimits) -> Void) throws -> Rig { try Rig { ($0.apps.still, $0.apps.restless) = (0.05, 60); change(&$0) } }
    private func open(_ rig: Rig) { rig.say(.request(1, .open(bundle: bundle, file: nil))) }
    private func windowNews(_ rig: Rig) -> Int { rig.news.count { if case .windows = $0 { true } else { false } } }
    private func inside(_ rig: Rig) { rig.until("inside") { rig.rect(1000).map { $0.x >= 1728 } ?? false } }

    func testTheTimes() {
        let limits = StageAppLimits()
        XCTAssertEqual([limits.still, limits.restless], [0.25, 1.5])
        XCTAssertLessThan(limits.start + limits.restless, 30, "Prosper waits so long for an answer")
        for (one, next) in zip(Self.growth, Self.growth.dropFirst()) { XCTAssertLessThan((next.ms - one.ms) / 1000, limits.still) }
    }

    // MARK: The answer to open

    /// With the shipped times. The first click after it is not refused.
    func testAWindowThatGrowsIsOpenWhenItHasGrown() throws {
        let rig = try rig { ($0.apps.still, $0.apps.restless) = (StageAppLimits().still, 60) }, life = grows(1000, rig.runner)
        open(rig)
        XCTAssertEqual(rig.hearWord(), .answer(1, .opened(app, windows: 1)))
        XCTAssertGreaterThanOrEqual(life.age, 0.173 + 0.25)
        XCTAssertEqual(rig.ask(2, .windows), .windows([StageWindow(id: 1000, app: app, rect: Self.grown, isInside: true, stays: false)], foreign: 0, more: 0))
        let hand = StageHand(app: app, window: 1000, rect: Self.grown)
        XCTAssertEqual(rig.ask(3, .input(hand, .click(StagePoint(x: 10, y: 10), clicks: 1))), .done(1))
        XCTAssertEqual(rig.runner.asked("move"), ["move 1000"])
    }

    /// Only its size changes. A window that has moved goes on being refused.
    func testAWindowThatNeverRestsIsOpenAtTheLimit() throws {
        let rig = try rig { $0.apps.restless = 0.4 }, life = restless(1000, rig.runner)
        open(rig)
        XCTAssertEqual(rig.hearWord(5), .answer(1, .opened(app, windows: 1)))
        XCTAssertGreaterThanOrEqual(life.age, 0.4)
        let old = StageHand(app: app, window: 1000, rect: StageFakeRunner.first)
        XCTAssertEqual(rig.ask(2, .input(old, .click(StagePoint(x: 10, y: 10), clicks: 1))), .refused(.moved))
    }

    /// The limit is a minute here, so the answer does not come from it.
    func testAWindowThatIsStillIsOpenAfterTheShortTime() throws {
        let rig = try rig { _ in }, asked = Life.now()
        open(rig)
        XCTAssertEqual(rig.hearWord(5), .answer(1, .opened(app, windows: 1)))
        XCTAssertGreaterThanOrEqual(Life.now() - asked, 0.05)
    }

    /// The limit ends the wait, and not the 20 s of a start.
    func testAWindowThatClosesDuringTheWait() throws {
        let rig = try rig { ($0.apps.still, $0.apps.restless) = (60, 1) }
        open(rig)
        inside(rig)
        let listed = rig.runner.listed
        rig.until("seen there") { rig.runner.listed > listed + 1 }
        rig.runner.change { $0.windows = [] }
        XCTAssertEqual(rig.hearWord(5), .answer(1, .opened(app, windows: 0)))
    }

    /// A first picture of a program goes and its real window comes: that one is waited for.
    func testAnotherWindowComesInsteadDuringTheWait() throws {
        let rig = try rig { $0.apps.still = 0.5 }
        open(rig)
        inside(rig)
        rig.runner.change { $0.windows = [] }
        XCTAssertNil(rig.hearWord(0.6), "no window is not at rest")
        rig.runner.change { $0.windows = [StageListed(id: 1001, pid: 100, layer: 0, rect: StageFakeRunner.first)] }
        XCTAssertEqual(rig.hearWord(5), .answer(1, .opened(app, windows: 1)))
        XCTAssertEqual(rig.rect(1001), Rig.inside)
    }

    func testOneOfTwoWindowsIsRestless() throws {
        for ends in [false, true] {   // it goes on, or it closes
            let rig = try rig { $0.apps.restless = ends ? 60 : 0.5 }, life = restless(1001, rig.runner)
            rig.runner.change { $0.showsWindow = false }
            open(rig)
            rig.until("started") { rig.runner.watched == [100] }
            rig.runner.change {
                $0.windows = [StageListed(id: 1000, pid: 100, layer: 0, rect: StageFakeRunner.first), StageListed(id: 1001, pid: 100, layer: 0, rect: Rig.inside)]
            }
            if ends {
                XCTAssertNil(rig.hearWord(0.3), "the other one is at rest for long")
                life.stop()
                rig.runner.change { $0.windows.removeAll { $0.id == 1001 } }
            }
            XCTAssertEqual(rig.hearWord(5), .answer(1, .opened(app, windows: ends ? 1 : 2)))
            if !ends { XCTAssertGreaterThanOrEqual(life.age, 0.45) }
        }
    }

    func testTheEndsOfTheWait() throws {
        func waiting(_ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
            let rig = try rig { $0.apps.still = 60; change(&$0) }
            open(rig)
            inside(rig)
            return rig
        }
        let ended = try waiting()
        ended.runner.change { $0.processes[100] = nil; $0.windows = [] }
        XCTAssertEqual(ended.hearWord(5), .answer(1, .refused(.endedEarly)))
        XCTAssertEqual(ended.runner.watched, [])

        let stopped = try waiting()
        XCTAssertEqual(stopped.ask(2, .quit(app)), .refused(.busy))
        stopped.say(.stop)
        XCTAssertEqual(stopped.hearWord(5), .stopped, "and no answer to the open")
        XCTAssertEqual(stopped.rect(1000), Rig.home)
        XCTAssertEqual(stopped.runner.asked("quit"), [])

        let gone = try waiting()
        gone.shut()
        XCTAssertEqual(gone.exits.wait(5), [.done])
        XCTAssertEqual(gone.rect(1000), Rig.home)
    }

    /// The wait begins again after a lock: macOS has moved the windows meanwhile.
    func testAwayDuringTheWait() throws {
        let rig = try rig { ($0.apps.still, $0.apps.restless) = (60, 0.8) }
        open(rig)
        inside(rig)
        rig.lock()
        rig.heard("away") { $0 == .away(true) }
        XCTAssertNil(rig.hearWord(1), "the limit is over, but nothing is looked at")
        rig.unlock()
        rig.heard("back") { $0 == .away(false) }
        let back = Life.now()
        XCTAssertEqual(rig.hearWord(5), .answer(1, .opened(app, windows: 1)))
        XCTAssertGreaterThanOrEqual(Life.now() - back, 0.4)
        XCTAssertEqual(rig.rect(1000), Rig.inside)
    }

    /// Its window is there when the time of a start is over: the wait goes on. One that has never come is not waited for.
    func testTheEndOfTheStartDuringTheWait() throws {
        let late = try rig { ($0.apps.start, $0.apps.restless) = (0.1, 0.6) }, life = restless(1000, late.runner)
        open(late)
        XCTAssertEqual(late.hearWord(5), .answer(1, .opened(app, windows: 1)))
        XCTAssertGreaterThanOrEqual(life.age, 0.6)

        let never = try rig { ($0.apps.start, $0.apps.refuses) = (0.1, 60) }
        never.runner.change { $0.fixed = [1000] }
        open(never)
        XCTAssertEqual(never.hearWord(5), .answer(1, .opened(app, windows: 1)))
        XCTAssertEqual(never.rect(1000), StageFakeRunner.first)
    }

    // MARK: A window that opens later

    func testALaterWindowIsToldWhenItComesAndOnceMoreWhenItRests() throws {
        let rig = try rig { ($0.apps.still, $0.apps.settle) = (0.15, 60) }
        open(rig)
        XCTAssertEqual(rig.hearWord(5), .answer(1, .opened(app, windows: 1)))
        XCTAssertEqual(rig.hear(5), .news(.windows(app, count: 1, staying: 0)))
        let life = grows(1001, rig.runner)
        rig.runner.change(tell: 100) { $0.windows.append(StageListed(id: 1001, pid: 100, layer: 0, rect: StageFakeRunner.first)) }
        XCTAssertEqual(rig.hear(5), .news(.windows(app, count: 2, staying: 0)), "at once")
        XCTAssertEqual(rig.hear(5), .news(.windows(app, count: 2, staying: 0)), "at rest")
        XCTAssertGreaterThanOrEqual(life.age, 0.173 + 0.15)
        XCTAssertEqual(rig.rect(1001), Self.grown)
        XCTAssertNil(rig.hear(0.4), "not again")
    }

    func testARestlessLaterWindowIsNotToldAtEachStep() throws {
        let rig = try rig { ($0.apps.still, $0.apps.settle) = (0.15, 60) }
        open(rig)
        XCTAssertEqual(rig.hearWord(5), .answer(1, .opened(app, windows: 1)))
        XCTAssertEqual(rig.hear(5), .news(.windows(app, count: 1, staying: 0)))
        let life = restless(1001, rig.runner)
        rig.runner.change(tell: 100) { $0.windows.append(StageListed(id: 1001, pid: 100, layer: 0, rect: Rig.inside)) }
        XCTAssertNil(rig.hear(0.5).flatMap { _ in rig.hear(0.5) }, "that it came, and no more")
        XCTAssertEqual(windowNews(rig), 2)
        rig.runner.change(tell: 100) { state in
            state.windows = state.windows.map { $0.id == 1000 ? StageListed(id: 1000, pid: 100, layer: 0, rect: StageRect(x: 1800, y: 60, width: 500, height: 400)!) : $0 }
        }
        XCTAssertEqual(rig.hear(5), .news(.windows(app, count: 2, staying: 0)), "the other one is told meanwhile")
        let listed = rig.runner.listed
        rig.until("another step") { rig.runner.listed > listed + 1 }   // else its last rectangle could be the one just told
        life.stop()
        XCTAssertEqual(rig.hear(5), .news(.windows(app, count: 2, staying: 0)), "and this one when it rests")
    }

    // MARK: The try by hand

    func testTheTryRepeatsAnInputThatWasRefusedAsMoved() {
        func rect(_ width: Int) -> StageRect { StageRect(x: 1788, y: 50, width: width, height: 100)! }
        func list(_ width: Int, id: UInt32 = 1000) -> StageAnswer { .windows([StageWindow(id: id, app: app, rect: rect(width), isInside: true, stays: false)], foreign: 0, more: 0) }
        func click(_ width: Int) -> StageMessage {
            .request(4, .input(StageHand(app: app, window: 1000, rect: rect(width)), .click(StagePoint(x: width / 2, y: 50), clicks: 1)))
        }
        func text(_ width: Int) -> StageMessage { .request(5, .input(StageHand(app: app, window: 1000, rect: rect(width)), .text(StageText("abc")))) }
        var turn = StageTryTurn(types: true)
        XCTAssertEqual(turn.after(2, list(200)), click(200))
        for n in 1...3 {
            XCTAssertEqual(turn.after(4, .refused(.moved)), .request(2, .windows))
            XCTAssertEqual(turn.after(2, list(200 + n * 2)), click(200 + n * 2), "the same input, the new rectangle")
        }
        XCTAssertEqual(turn.after(4, .refused(.moved)), text(206), "three times at most")
        XCTAssertEqual(turn.after(5, .refused(.moved)), .request(2, .windows), "the next one has three of its own")
        XCTAssertEqual(turn.after(2, list(300)), text(300))
        XCTAssertEqual(turn.after(5, .partly(1, .moved)), StageTry.next(5, turn.hand), "a part went out")
        XCTAssertEqual(turn.after(6, .refused(.inFront)), StageTry.next(6, turn.hand), "another reason")
        XCTAssertEqual(turn.after(7, .refused(.moved)), .request(2, .windows))
        XCTAssertTrue(turn.after(2, list(300, id: 7)) == nil, "its window has gone, and no other gets it")
        var quiet = StageTryTurn(types: false)
        XCTAssertTrue(quiet.after(2, list(200)) == nil)
    }

    func testTheTryPrintsTheRectanglesOfItsProgramWhenTheyChange() {
        final class Notes: @unchecked Sendable { var now = 100.0, lines: [String] = [] }   // this thread only
        let notes = Notes(), fake = StageFakeRunner()
        fake.change { $0.windows = [StageListed(id: 1, pid: 90, layer: 0, rect: StageFakeRunner.first)] }
        let watch = StageTryRunner(fake, maker: StageFakeDisplay(), now: { notes.now }, say: { notes.lines.append($0) })
        _ = watch.windows()
        watch.start(bundle: bundle, file: nil) { _ in }
        notes.now += 0.02
        for _ in 0..<2 { _ = watch.windows() }
        fake.change { $0.windows.append(StageListed(id: 1001, pid: 100, layer: 0, rect: Rig.inside)) }
        notes.now += 0.1
        _ = watch.windows()
        fake.change { $0.windows.reverse() }
        _ = watch.windows()
        fake.change { $0.windows = [] }
        _ = watch.windows()
        XCTAssertEqual(notes.lines, ["windows at 20 ms: #1000 100,100 800x600", "windows at 120 ms: #1000 100,100 800x600; #1001 1788,50 800x600", "windows at 120 ms: none"])
    }
}
