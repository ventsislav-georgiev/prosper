@testable import ProsperAppStageCore
import XCTest

/// #3121: which answer counts after a key that can move the cursor. No clock runs: a row says what the program names at
/// each millisecond, and it is asked every 20.
final class StageWaitTests: XCTestCase {
    private func seen(_ element: Int?, _ focus: StageFocus = .other(window: nil), isArea: Bool = false) -> StageSeen { StageSeen(focus, element: element, isArea: isArea) }

    /// What counts and after how many milliseconds; nil: nothing within 2 s.
    private func ended(isMoving: Bool = true, before: Int?, _ says: (Int) -> StageSeen) -> (focus: StageFocus, ms: Int)? {
        var wait = StageWait(isMoving: isMoving, before: before, start: 0, limits: StageAppLimits())
        for ms in stride(from: 0, through: 2000, by: 20) {
            if let focus = wait.take(says(ms), Double(ms) / 1000) { return (focus, ms) }
        }
        return nil
    }
    private func assert(_ got: (focus: StageFocus, ms: Int)?, _ focus: StageFocus, _ ms: Int, _ what: String = "", line: UInt = #line) {
        XCTAssertEqual(got?.focus, focus, what, line: line)
        XCTAssertEqual(got?.ms, ms, what, line: line)
    }

    func testTheNewFieldCountsAtItsSecondAnswer() {
        for (moves, ms) in [(0, 20), (100, 120), (280, 300), (300, 320)] {
            assert(ended(before: 1) { $0 >= moves ? self.seen(2, .password) : self.seen(1) }, .password, ms, "it moves after \(moves)")
        }
    }

    func testTheOldFieldCountsAfterThreeTenths() {
        assert(ended(before: 1) { _ in self.seen(1) }, .other(window: nil), 300)
        assert(ended(before: 1) { _ in self.seen(1, .password) }, .password, 300)
    }

    func testATextOfManyLinesIsQuicker() {
        assert(ended(before: 1) { _ in self.seen(1, isArea: true) }, .other(window: nil), 60)
        assert(ended(before: 1) { self.seen($0 < 40 ? 1 : 2, $0 < 40 ? .other(window: nil) : .password, isArea: $0 < 40) }, .password, 60, "it left the text")
    }

    func testTheCursorMovesTwice() {
        assert(ended(before: 1) { $0 < 100 ? self.seen(1) : $0 < 120 ? self.seen(2) : self.seen(3, .password) }, .password, 140)
    }

    func testNeverTwoTheSame() {
        assert(ended(before: 1) { self.seen($0 + 10) }, .unknown, 300)
        assert(ended(before: 1) { self.seen($0 + 10, $0 % 40 == 0 ? .password : .other(window: nil)) }, .password, 300, "one of the last two was a password field")
    }

    func testNoFieldBefore() {
        assert(ended(before: nil) { _ in self.seen(1) }, .other(window: nil), 60)
        assert(ended(before: nil) { $0 < 40 ? self.seen(1) : self.seen(2, .password) }, .password, 60)
        assert(ended(before: nil) { _ in self.seen(nil, .unknown) }, .unknown, 300)
        assert(ended(before: nil) { $0 < 200 ? self.seen(9, .unknown) : self.seen(2, .password) }, .password, 220, "the page itself right after a click")
    }

    func testNoneIsNotANewField() {
        assert(ended(before: 1) { _ in self.seen(nil, .unknown) }, .unknown, 300)
        assert(ended(before: 1) { $0 < 100 ? self.seen(nil, .unknown) : self.seen(2) }, .other(window: nil), 120)
        assert(ended(before: 1) { $0 < 100 ? self.seen(9, .unknown) : self.seen(2, .password) }, .password, 120, "the page itself for a moment")
        assert(ended(before: 1) { _ in self.seen(9, .unknown) }, .unknown, 300, "and for good")
    }

    func testSilenceNeverCountsAndEndsThePair() {
        XCTAssertTrue(ended(before: 1) { _ in self.seen(nil, .silent) } == nil)
        XCTAssertTrue(ended(isMoving: false, before: 1) { _ in self.seen(nil, .silent) } == nil)
        assert(ended(before: 1) { $0 == 20 ? self.seen(nil, .silent) : self.seen(2) }, .other(window: nil), 60, "two in a row, not two in all")
        assert(ended(before: 1) { $0 < 700 ? self.seen(nil, .silent) : self.seen($0 < 720 ? 1 : 2, $0 < 720 ? .other(window: nil) : .password) }, .password, 740)
    }

    func testALetterTakesTheFirstAnswer() {
        assert(ended(isMoving: false, before: 1) { _ in self.seen(1) }, .other(window: nil), 0)
        assert(ended(isMoving: false, before: 1) { $0 < 40 ? self.seen(nil, .silent) : self.seen(2) }, .other(window: nil), 40)
    }

    func testTheTimes() {
        let limits = StageAppLimits()
        XCTAssertEqual([limits.focus, limits.silence, limits.pair, limits.stays, limits.moves], [0.3, 2, 0.02, 0.3, 0.05])
    }

    func testWhichKeysWriteNothing() {
        for code in [48, 53] as [UInt8] {
            for (modifiers, nothing) in [([], true), (.shift, true), (.command, false), (.option, false), (.control, false), ([.shift, .command], false)] as [(StageModifiers, Bool)] {
                XCTAssertEqual(StageKey(code: code, modifiers: modifiers).writesNothing, nothing, "\(code) \(modifiers.rawValue)")
            }
        }
        XCTAssertTrue(StageKey("\t").writesNothing)
        for key in [StageKey("\n"), StageKey("a"), StageKey(code: 0, modifiers: []), StageKey(code: 51, modifiers: [])] { XCTAssertFalse(key.writesNothing) }
    }
}
