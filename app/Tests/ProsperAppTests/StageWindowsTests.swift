import Darwin
import Foundation
@testable import ProsperAppStageCore
import XCTest

/// #3062: which windows are moved, where to, how often, and who gets the front back. All windows are made up.
final class StageWindowsTests: XCTestCase {
    private typealias Rig = StageAppsRig
    private let bundle = "/Applications/Example.app"
    private func listed(_ id: UInt32, _ rect: StageRect, pid: Int32 = 100, layer: Int = 0) -> StageListed { StageListed(id: id, pid: pid, layer: layer, rect: rect) }
    private func rect(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> StageRect { StageRect(x: x, y: y, width: width, height: height)! }

    /// An app that has started and shows `windows` at once, before the open is answered.
    private func opened(_ windows: [StageListed], fixed: Set<UInt32> = [], attached: [UInt32: UInt32] = [:], _ change: (inout StageServerLimits) -> Void = { _ in }) throws -> Rig {
        var state = StageFakeRunner.State()
        state.showsWindow = false
        (state.fixed, state.attached) = (fixed, attached)
        let rig = try Rig(state, change)
        rig.say(.request(1, .open(bundle: bundle, file: nil)))
        rig.until("started") { rig.runner.watched == [100] }
        rig.runner.change { $0.windows = windows }
        guard case .answer(1, .opened)? = rig.hearWord() else { XCTFail("not opened"); return rig }
        return rig
    }

    func testASecondWindowOverTheFirstIsMovedToo() throws {
        let rig = try Rig()
        rig.open()
        rig.runner.change(tell: 100) { $0.windows.insert(self.listed(1001, StageFakeRunner.first), at: 0) }
        rig.until("the second one") { rig.rect(1001) == Rig.inside }
        XCTAssertEqual(rig.runner.asked("move"), ["move 1000", "move 1001"])
        rig.heard("both") { if case .windows(_, 2, 0) = $0 { true } else { false } }
    }

    func testBothWindowsAtOnceOfTheSameSize() throws {
        let rig = try opened([listed(1001, StageFakeRunner.first), listed(1000, StageFakeRunner.first)])
        rig.until("both") { rig.rect(1000) == Rig.inside && rig.rect(1001) == Rig.inside }
    }

    func testASheetComesWithItsWindow() throws {
        let rig = try opened([listed(1001, rect(300, 150, 400, 200)), listed(1000, StageFakeRunner.first)], attached: [1000: 1001])
        rig.until("both") { rig.rect(1001) == self.rect(1988, 100, 400, 200) }
        usleep(150_000)
        XCTAssertEqual(rig.runner.asked("move"), ["move 1000"], "the sheet is never moved for itself")
    }

    func testASmallWindowThatDoesNotComeAlongIsMovedAfterwards() throws {
        let rig = try opened([listed(1001, rect(300, 150, 400, 200)), listed(1000, StageFakeRunner.first)])
        rig.until("the small one") { rig.rect(1001) == self.rect(1788, 50, 400, 200) }
        XCTAssertEqual(rig.runner.asked("move"), ["move 1000", "move 1001"])
    }

    func testASheetStaysWithAWindowThatWillNotMove() throws {
        let rig = try opened([listed(1001, rect(300, 150, 400, 200)), listed(1000, StageFakeRunner.first)], fixed: [1000])
        rig.heard("both stay") { if case .windows(_, 2, 2) = $0 { true } else { false } }
        XCTAssertEqual(rig.runner.asked("move 1001"), [])
    }

    func testAWindowThatWillNotMoveIsReportedAndLeftAlone() throws {
        let rig = try opened([listed(1000, StageFakeRunner.first)], fixed: [1000])
        rig.heard("it stays") { if case .windows(_, 1, 1) = $0 { true } else { false } }
        let asked = rig.runner.asked("move").count
        XCTAssertGreaterThan(asked, 1)
        usleep(150_000)
        XCTAssertEqual(rig.runner.asked("move").count, asked, "not asked again")
        XCTAssertEqual(rig.ask(2, .windows), .windows([StageWindow(id: 1000, app: StageAppID(pid: 100, started: 1000), rect: StageFakeRunner.first, isInside: false, stays: true)], foreign: 0, more: 0))
    }

    func testAWindowThatJumpsBackIsBroughtBackAFewTimes() throws {
        let rig = try Rig()
        rig.open()
        for n in 1...3 {
            rig.until("inside before jump \(n)") { rig.rect(1000) == Rig.inside }
            let listed = rig.runner.listed
            usleep(100_000)   // the slow look too
            rig.until("seen inside before jump \(n)") { rig.runner.listed > listed }   // or two jumps count as one
            rig.runner.change(tell: n == 1 ? 100 : nil) { $0.windows = [self.listed(1000, StageFakeRunner.first)] }   // once by the notice, then by the look alone
        }
        rig.heard("it stays") { if case .windows(_, 1, 1) = $0 { true } else { false } }
        XCTAssertEqual(rig.runner.asked("move").count, 3, "at the start and twice after")
        XCTAssertEqual(rig.rect(1000), StageFakeRunner.first)
    }

    func testAWindowBroughtHomeIsNotTakenBack() throws {
        let rig = try Rig(), app = rig.open()
        XCTAssertEqual(rig.ask(2, .bringHome(app)), .home(left: 0))
        let moves = rig.runner.asked("move").count
        rig.runner.change(tell: 100) { $0.windows.append(self.listed(1001, StageFakeRunner.first)) }
        usleep(150_000)
        XCTAssertEqual(rig.runner.asked("move").count, moves)
        XCTAssertEqual(rig.rect(1000), Rig.home)
    }

    func testWindowsOfOthersAreCountedAndNeverMoved() throws {
        let rig = try Rig(), app = rig.open()
        rig.runner.change(tell: 100) {
            $0.windows += [self.listed(1, self.rect(1700, 100, 400, 300), pid: 90), self.listed(2, self.rect(10, 100, 400, 300), pid: 90),
                           self.listed(3, self.rect(1800, 100, 400, 300), pid: 90, layer: 25), self.listed(4, self.rect(1800, 100, 20, 20), pid: 90)]
        }
        XCTAssertEqual(rig.ask(2, .windows), .windows([StageWindow(id: 1000, app: app, rect: Rig.inside, isInside: true, stays: false)], foreign: 1, more: 0))
        rig.say(.stop)
        XCTAssertEqual(rig.hearWord(), .stopped)
        XCTAssertEqual(rig.runner.asked("move"), ["move 1000", "move 1000"])
    }

    func testMoreWindowsThanAnAnswerHolds() throws {
        let rig = try Rig()
        rig.open()
        rig.runner.change { $0.windows += (0..<69).map { self.listed(2000 + $0, Rig.inside) } }
        guard case .windows(let windows, 0, 6)? = rig.ask(2, .windows) else { return XCTFail("not 70") }
        XCTAssertEqual(windows.count, 64)
    }

    func testTheSizeChangesOnlyWhenItMust() throws {
        let stage = rect(1728, 0, 1440, 900)
        func fitted(_ r: StageRect, middle: Bool = false) -> (StageRect, Bool) { StageApps.fitted(r, in: stage, middle: middle) }
        XCTAssertTrue(fitted(rect(0, 0, 800, 600)) == (rect(1788, 50, 800, 600), false))
        XCTAssertTrue(fitted(rect(0, 0, 1440, 860)) == (rect(1728, 40, 1440, 860), false), "it just fits")
        XCTAssertTrue(fitted(rect(0, 0, 2000, 1200)) == (rect(1728, 40, 1440, 860), true))
        XCTAssertTrue(fitted(rect(0, 0, 440, 460), middle: true) == (rect(2228, 240, 440, 460), false))
        let rig = try opened([listed(1000, rect(0, 40, 1700, 1000))])
        XCTAssertEqual(rig.rect(1000), rect(1728, 40, 1440, 860))
        XCTAssertEqual(rig.runner.asked("move"), ["move 1000 resized"])
    }

    func testAPlaceOutsideOfAllSenseIsNoWindow() {
        XCTAssertNil(StageRect(x: .max, y: 0, width: 1, height: 1))
        XCTAssertNil(StageRect(x: 0, y: .min, width: 1, height: 1))
        XCTAssertNil(StageRect(x: 0, y: 0, width: -1, height: 1))
        XCTAssertNotNil(StageRect(x: -1_000_000, y: 0, width: 1_000_000, height: 1))
    }

    // MARK: The front

    func testTheFrontIsGivenBackOnceForAStart() throws {
        let rig = try Rig { $0.apps.settle = 60 }
        rig.open()
        rig.runner.change { $0.front = 100 }
        rig.until("given back") { rig.runner.asked("front") == ["front 90"] }
        rig.runner.change { $0.front = 100 }
        usleep(100_000)
        XCTAssertEqual(rig.runner.asked("front"), ["front 90"], "not twice")
        XCTAssertEqual(rig.runner.now.front, 100)
    }

    /// The app is in front before macOS has said which pid it has.
    func testAFrontTakenBeforeThePidIsKnown() throws {
        var state = StageFakeRunner.State()
        state.answers = false
        let rig = try Rig(state)
        rig.say(.request(1, .open(bundle: bundle, file: nil)))
        rig.until("asked") { !rig.runner.log.isEmpty }
        rig.runner.change { $0.processes[100] = 1000; $0.front = 100 }
        usleep(50_000)
        XCTAssertEqual(rig.runner.asked("front"), [])
        rig.runner.answerStart(100)
        rig.until("given back") { rig.runner.asked("front") == ["front 90"] }
    }

    func testAFrontIsNotGivenToAProgramThatEndedOrAfterTheStart() throws {
        let ended = try Rig { $0.apps.settle = 60 }
        ended.open()
        ended.runner.change { $0.processes[90] = 901; $0.front = 100 }   // its pid is another program's now
        usleep(100_000)
        XCTAssertEqual(ended.runner.asked("front"), [])

        let later = try Rig()
        later.open()
        usleep(150_000)
        later.runner.change(tell: 100) { $0.front = 100 }
        usleep(100_000)
        XCTAssertEqual(later.runner.asked("front"), [], "the start is over")
    }
}
