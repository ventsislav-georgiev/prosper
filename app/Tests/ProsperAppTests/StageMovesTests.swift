import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3112: the moves of a program that hangs. The slow program is made up: a move that runs waits until the row lets it go on.
final class StageMovesTests: XCTestCase {
    private final class Slow: @unchecked Sendable {
        let queue = DispatchQueue(label: "stage-test-moves"), moves: StageMoves
        private let lock = NSLock(), begun = DispatchSemaphore(value: 0), goOn = DispatchSemaphore(value: 0)
        private var all: [String] = []
        init() { moves = StageMoves(on: queue) }
        var carried: [String] { lock.withLock { all } }

        /// A move that hangs before its second call into the program.
        func hang() {
            moves.add(1) { [self] in
                lock.withLock { all.append("list") }
                begun.signal()
                _ = goOn.wait(timeout: .now() + 10)
                if !moves.isOver { lock.withLock { all.append("place") } }
            }
            XCTAssertEqual(begun.wait(timeout: .now() + 10), .success)
        }
        func add(_ window: UInt32, _ name: String) { moves.add(window) { [self] in lock.withLock { all.append("\(window) \(name)") } } }
        /// The program answers again; back when nothing is left on its queue.
        func wake() { goOn.signal(); queue.sync {} }
    }

    func testOfTheMovesThatWaitTheNewestForEachWindowIsCarriedOut() {
        let slow = Slow()
        slow.hang()
        for n in 1...10 { slow.add(1, "\(n)"); slow.add(2, "\(n)") }
        XCTAssertEqual(slow.carried, ["list"])
        slow.wake()
        XCTAssertEqual(slow.carried, ["list", "place", "1 10", "2 10"])
        slow.add(1, "later")
        slow.queue.sync {}
        XCTAssertEqual(slow.carried.last, "1 later", "one that finds none waiting has its own turn")
    }

    func testAfterTheEndNoneIsCarriedOutAndTheOneThatHangsGoesNoFurther() {
        let slow = Slow()
        slow.hang()
        slow.add(1, "waits")
        slow.add(2, "waits")
        slow.moves.end()   // comes back while the program still hangs
        XCTAssertTrue(slow.moves.isOver)
        slow.add(3, "after the end")
        slow.wake()
        XCTAssertEqual(slow.carried, ["list"])
    }

    /// The same through the whole helper: the program hangs while its window should come, and then Prosper goes or the program ends.
    func testProsperGoneOrTheProgramEndedWhileMovesWait() throws {
        for isProsperGone in [true, false] {
            var state = StageFakeRunner.State()
            state.hangs = true
            let rig = try StageAppsRig(state) { $0.apps.refuses = 60 }
            rig.say(.request(1, .open(bundle: "/Applications/Example.app", file: nil)))
            rig.until("moves wait") { rig.runner.asked("move").count > 2 }
            if isProsperGone {
                rig.shut()
                XCTAssertEqual(rig.exits.wait(5), [.done])
            } else {
                rig.runner.change { $0.processes[100] = 5555 }   // the window list still has the window, now of another program
                XCTAssertEqual(rig.hearWord(), .answer(1, .refused(.endedEarly)))
            }
            XCTAssertEqual(rig.runner.watched, [])
            rig.runner.change { $0.hangs = false }
            usleep(100_000)
            XCTAssertEqual(rig.rect(1000), StageFakeRunner.first, "it woke and nothing was moved; Prosper gone: \(isProsperGone)")
        }
    }

    func testAProgramThatWakesInTimeIsMoved() throws {
        var state = StageFakeRunner.State()
        state.hangs = true
        let rig = try StageAppsRig(state) { $0.apps.refuses = 60 }
        rig.say(.request(1, .open(bundle: "/Applications/Example.app", file: nil)))
        rig.until("moves wait") { rig.runner.asked("move").count > 2 }
        rig.runner.change { $0.hangs = false }
        XCTAssertEqual(rig.hearWord(), .answer(1, .opened(StageAppID(pid: 100, started: 1000), windows: 1)))
        XCTAssertEqual(rig.rect(1000), StageAppsRig.inside)
    }
}
