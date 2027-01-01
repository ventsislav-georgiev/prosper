import Darwin
import Foundation
import PracticeValues
@testable import ProcessMemoryCore
import XCTest

/// #3554: the nine steps of the practice program. "From outside" is a plain store of this test at the place of a value; the
/// last rows write into the sample host, a child of their own, as the lab does. The time is a number these rows make up.
final class PracticeValuesTests: XCTestCase {
    /// The size of each value at practice_place, by step.
    private static let sizes: [[UInt64]] = [[4, 4], [4], [4, 8], [4], [12, 4], [32, 16], [4, 4], [8, 8, 4], [64, 64, 64, 64]]
    private static let steps = 1...Int32(PRACTICE_STEPS)
    private static let buttons: [Int32: [PracticeButton]] = [
        1: [.spend], 2: [.hit, .rest, .nothing], 3: [.heat, .fuel], 7: [.check], 8: [.move, .moveFive], 9: [.round],
    ]
    private static let wholes: [Int32] = [.min, -1, 0, 1, 6, 7, .max]
    private static let floats: [Float] = [.nan, .signalingNaN, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, .leastNonzeroMagnitude, -0.0]

    // MARK: helpers

    private func start(_ step: Int32, at now: UInt64 = 0, line: UInt = #line) { XCTAssertTrue(practice_start(step, now), line: line) }

    private func place(_ step: Int32, _ which: Int32 = 0) throws -> UInt64 {
        let at = practice_place(step, which)
        guard at != 0 else { throw MemoryPracticeTests.Trouble(description: "step \(step) has no place \(which)") }
        return at
    }

    private func write<T: BitwiseCopyable>(_ value: T, _ step: Int32, _ which: Int32 = 0, plus: UInt64 = 0) throws {
        try XCTUnwrap(UnsafeMutableRawPointer(bitPattern: UInt(place(step, which) + plus))).storeBytes(of: value, as: T.self)
    }

    private func read<T: BitwiseCopyable>(_ type: T.Type, _ step: Int32, _ which: Int32 = 0, plus: UInt64 = 0) throws -> T {
        try XCTUnwrap(UnsafeRawPointer(bitPattern: UInt(place(step, which) + plus))).loadUnaligned(as: T.self)
    }

    private func text(_ text: String) -> [UInt8] { Array(text.utf8) }
    private func write(bytes: [UInt8], _ step: Int32, _ which: Int32 = 0) throws {
        for (i, byte) in bytes.enumerated() { try write(byte, step, which, plus: UInt64(i)) }
    }

    private func check(_ step: Int32, _ happened: PracticeHappened, done: Bool, at now: UInt64 = 0, _ note: String = "", line: UInt = #line) {
        let look = practice_look(step, now)
        XCTAssertEqual(look.happened, happened, note, line: line)
        XCTAssertEqual(look.done, done, note, line: line)
    }

    /// A start, one change from outside, and what the step says of it.
    private func after(_ step: Int32, _ happened: PracticeHappened, done: Bool = false, line: UInt = #line, _ change: () throws -> Void) rethrows {
        start(step, line: line)
        try change()
        check(step, happened, done: done, line: line)
    }

    // MARK: where they lie

    func testEachValueLiesWholeInOnePageOnAMultipleOfItsSizeOver200Starts() throws {
        for step in Self.steps {
            var offsets: Set<UInt64> = []
            for _ in 0..<200 {
                start(step)
                for (which, size) in Self.sizes[Int(step) - 1].enumerated() {
                    let at = try place(step, Int32(which)), unit = size == 12 ? 4 : size
                    XCTAssertEqual(at % unit, 0, "step \(step), \(which)")
                    XCTAssertEqual(at / 4096, (at + size - 1) / 4096, "step \(step), \(which)")
                    XCTAssertEqual(at % 16, 0, "step \(step), \(which)")
                }
                offsets.insert(try place(step) % 16384)
            }
            XCTAssertGreaterThan(offsets.count, 20, "step \(step) lies at another offset each time")
            XCTAssertEqual(practice_place(step, Int32(Self.sizes[Int(step) - 1].count)), 0)
        }
    }

    func testTheValuesAndTheirPlannedCopiesAtTheStart() throws {
        Self.steps.forEach { start($0) }
        XCTAssertEqual(try [read(Int32.self, 1), read(Int32.self, 1, 1)], [100, 100])
        XCTAssertTrue((1...400).contains(try read(Int32.self, 2)))
        XCTAssertEqual(try read(Float.self, 3), 72.5)
        XCTAssertEqual(try read(Double.self, 3, 1), 41.25)
        XCTAssertEqual(try read(Int32.self, 4), 60)
        XCTAssertEqual(try (0..<3).map { try read(Int32.self, 5, plus: $0 * 4) }, [12, 30, 7])
        let singles = try (0..<UInt64(PRACTICE_SINGLES)).map { try read(Int32.self, 5, 1, plus: $0 * UInt64(PRACTICE_SINGLE_STRIDE)) }
        for number: Int32 in [12, 30, 7] { XCTAssertEqual(singles.filter { $0 == number }.count, 200) }
        XCTAssertEqual(try (0..<32).map { try read(UInt8.self, 6, plus: $0) }, text("closed") + [UInt8](repeating: 0, count: 26))
        XCTAssertEqual(try (0..<7).map { try read(UInt16.self, 6, 1, plus: $0 * 2) }, Array("closed".utf16) + [0])
        XCTAssertEqual(try [read(Int32.self, 7), read(Int32.self, 7, 1)], [184_250, 184_250])
        XCTAssertEqual(try read(UInt64.self, 8), practice_place(8, 1))
        XCTAssertEqual(try read(UInt64.self, 8, 1), practice_place(8, 2))
        XCTAssertEqual(try read(Int32.self, 8, 2), 731_900)
        XCTAssertEqual(try (0..<4).map { try read(Int32.self, 9, $0, plus: 16) }, [1, 1, 2, 2])
        for figure: Int32 in 0..<4 {
            let name = try XCTUnwrap(UnsafePointer<CChar>(bitPattern: UInt(read(UInt64.self, 9, figure))))
            XCTAssertFalse(String(cString: name).isEmpty)
        }
    }

    // MARK: the buttons alone

    func testItsOwnButtonsNeverDoAStepIn2000Presses() {
        var made: UInt32 = 3554, now: UInt64 = 0
        for step in Self.steps {
            start(step, at: now)
            for press in 0..<2000 {
                made = made &* 1_664_525 &+ 1_013_904_223
                now += UInt64(made >> 20)   // up to four seconds
                if let all = Self.buttons[step] { _ = practice_press(step, all[Int(made >> 8) % all.count], now) }
                let look = practice_look(step, now)
                guard !look.done, look.happened == .nothing || (step == 8 && look.happened == .notHeld) else {
                    XCTFail("step \(step), press \(press): \(look.happened) \(look.done)")
                    break
                }
            }
        }
    }

    func testEachButtonDoesWhatItSays() throws {
        for step in Self.steps {
            start(step)
            for button in Self.buttons.values.joined() where Self.buttons[step]?.contains(button) != true {
                XCTAssertFalse(practice_press(step, button, 0), "step \(step) has no \(button)")
            }
        }
        XCTAssertTrue(practice_press(1, .spend, 0))
        XCTAssertEqual(try [read(Int32.self, 1), read(Int32.self, 1, 1)], [93, 93])
        XCTAssertEqual(practice_look(1, 0).whole.0, 93)
        let bar = try read(Int32.self, 2)
        XCTAssertTrue(practice_press(2, .hit, 0))
        let hit = try read(Int32.self, 2)
        XCTAssertLessThan(hit, bar)
        XCTAssertTrue(practice_press(2, .nothing, 0))
        XCTAssertEqual(try read(Int32.self, 2), hit)
        XCTAssertTrue(practice_press(2, .rest, 0))
        XCTAssertGreaterThan(try read(Int32.self, 2), hit)
        XCTAssertTrue(practice_press(3, .heat, 0) && practice_press(3, .fuel, 0))
        let heat = practice_look(3, 0)
        XCTAssertEqual(heat.real.0, 74.25)
        XCTAssertEqual(heat.real.1, 43.5)
        XCTAssertTrue(practice_press(7, .check, 0))
        XCTAssertEqual(practice_look(7, 0).whole.0, 184_250)
        let old = (practice_place(8, 0), practice_place(8, 1), practice_place(8, 2))
        XCTAssertTrue(practice_press(8, .move, 0))
        XCTAssertEqual(practice_place(8, 0), old.0, "the first pointer stays")
        XCTAssertNotEqual(practice_place(8, 1), old.1)
        XCTAssertNotEqual(practice_place(8, 2), old.2)
        XCTAssertEqual(practice_look(8, 0).whole.0, 731_900)
        let before = practice_look(9, 0)
        XCTAssertTrue(practice_press(9, .round, 0))
        let after = practice_look(9, 0)
        XCTAssertLessThan(after.real.0, before.real.0)
        XCTAssertLessThan(after.real.3, before.real.3)
    }

    // MARK: the right change, the wrong ones

    func testStep1WantsThePointsAndNotTheShownCopy() throws {
        try after(1, .right, done: true) { try write(Int32(1000), 1) }
        XCTAssertEqual(practice_look(1, 0).whole.0, 1000)
        try after(1, .wrongValue) { try write(Int32(999), 1) }
        try after(1, .onlyCopy) { try write(Int32(1000), 1, 1) }
        XCTAssertEqual(try read(Int32.self, 1, 1), 100, "what is only shown follows the points")
        check(1, .onlyCopy, done: false, "still said, until a button is pressed")
        XCTAssertTrue(practice_press(1, .spend, 0))
        check(1, .nothing, done: false)
    }

    /// 1,007 from outside and one Spend: the number is there, but the button made it.
    func testANumberThatAButtonMadeIsNotDone() throws {
        try after(1, .wrongValue) { try write(Int32(1007), 1) }
        XCTAssertTrue(practice_press(1, .spend, 0))
        XCTAssertEqual(try read(Int32.self, 1), 1000)
        check(1, .wrongValue, done: false)
        XCTAssertTrue(practice_press(1, .nothing, 0) == false)
        check(1, .wrongValue, done: false)
    }

    func testAChangeJustBeforeAButtonStillCounts() throws {
        start(1)
        try write(Int32(1000), 1)
        XCTAssertTrue(practice_press(1, .spend, 0))
        check(1, .right, done: true)
        start(1)
        check(1, .nothing, done: false, "started again")
    }

    func testStep2() throws {
        try after(2, .right, done: true) { try write(Int32(5000), 2) }
        try after(2, .wrongValue) { try write(Int32(4999), 2) }
        XCTAssertEqual(practice_look(2, 0).whole.0, 1000, "the bar is full")
        XCTAssertTrue(practice_press(2, .rest, 0))
        XCTAssertLessThanOrEqual(try read(Int32.self, 2), 400)
    }

    func testStep3WantsBothWithinAHundredth() throws {
        try after(3, .right, done: true) { try write(Float(500), 3); try write(Double(500.009), 3, 1) }
        try after(3, .oneOfTwo) { try write(Float(500), 3) }
        try after(3, .oneOfTwo) { try write(Double(500), 3, 1) }
        try after(3, .wrongValue) { try write(Float(500), 3); try write(Double(500.02), 3, 1) }
        try after(3, .wrongValue) { try write(Float(499.98), 3); try write(Double(500), 3, 1) }
        try after(3, .wrongValue) { try write(Float.nan, 3); try write(Double.nan, 3, 1) }
    }

    func testStep4WantsSixtyBackTenTimes() throws {
        start(4, at: 5000)
        check(4, .nothing, done: false, at: 5999)
        XCTAssertEqual(try read(Int32.self, 4), 60)
        check(4, .nothing, done: false, at: 6000)
        XCTAssertEqual(try read(Int32.self, 4), 59)
        var now: UInt64 = 6000
        for time in 1...10 {
            try write(Int32(60), 4)
            check(4, .right, done: false, at: now + 999)
            now += 1000
            check(4, .right, done: time == 10, at: now, "time \(time)")
            XCTAssertEqual(practice_look(4, now).whole.1, Int64(time))
            XCTAssertEqual(try read(Int32.self, 4), 59)
        }
    }

    func testStep4StartsToCountAgainWhenItIsLetGo() throws {
        start(4)
        check(4, .nothing, done: false, at: 1000)
        for second: UInt64 in 2...10 {
            try write(Int32(60), 4)
            check(4, .right, done: false, at: second * 1000)
        }
        check(4, .notHeld, done: false, at: 11_000)
        XCTAssertEqual(practice_look(4, 11_000).whole.1, 0)
        try write(Int32(1000), 4)
        check(4, .wrongValue, done: false, at: 11_001)
        // Long unseen: one second, not many. A clock that goes back does nothing but wait anew.
        check(4, .wrongValue, done: false, at: 900_000)
        XCTAssertEqual(try read(Int32.self, 4), 999)
        _ = practice_look(4, 5)
        XCTAssertEqual(try read(Int32.self, 4), 999)
        _ = practice_look(4, 1005)
        XCTAssertEqual(try read(Int32.self, 4), 998)
    }

    func testStep5WantsTheMiddleOfTheRealThree() throws {
        try after(5, .right, done: true) { try write(Int32(99), 5, plus: 4) }
        try after(5, .wrongValue) { try write(Int32(98), 5, plus: 4) }
        try after(5, .other) { try write(Int32(99), 5) }
        try after(5, .other) { try write(Int32(99), 5, plus: 8) }
        let last = UInt64(PRACTICE_SINGLES - 1) * UInt64(PRACTICE_SINGLE_STRIDE)
        for plus in [0, 4800, last] { try after(5, .onlyCopy) { try write(Int32(99), 5, 1, plus: plus) } }
    }

    func testStep6WantsTheWordAndAZero() throws {
        try after(6, .right, done: true) { try write(bytes: text("opened"), 6) }
        try after(6, .wrongEnd) { try write(bytes: text("openeds"), 6) }
        try after(6, .wrongValue) { try write(bytes: text("Opened"), 6) }
        try after(6, .wrongValue) { try write(UInt8(1), 6, plus: 31) }
        try after(6, .onlyCopy) { try write(UInt16(111), 6, 1) }
        // No zero at all, and no letters.
        try after(6, .wrongValue) { try write(bytes: [UInt8](repeating: 0xFF, count: 32), 6) }
        let shown = withUnsafeBytes(of: practice_look(6, 0).text) { Array($0) }
        XCTAssertEqual(shown, [UInt8](repeating: 0xFF, count: 32) + [0])
    }

    func testStep7WantsBothAtCheck() throws {
        start(7)
        try write(Int32(9000), 7)
        try write(Int32(9000), 7, 1)
        check(7, .nothing, done: false, "only Check compares")
        XCTAssertTrue(practice_press(7, .check, 0))
        check(7, .right, done: true)
        XCTAssertEqual(practice_look(7, 0).whole.0, 9000)
        for which: Int32 in 0...1 {
            start(7)
            try write(Int32(9000), 7, which)
            XCTAssertTrue(practice_press(7, .check, 0))
            check(7, .oneOfTwo, done: false)
            XCTAssertEqual(try [read(Int32.self, 7), read(Int32.self, 7, 1)], [184_250, 184_250], "the old number comes back")
        }
        for (one, two) in [(Int32(9000), Int32(8999)), (8999, 9000), (8000, 8000)] {
            start(7)
            try write(one, 7)
            try write(two, 7, 1)
            XCTAssertTrue(practice_press(7, .check, 0))
            check(7, .wrongValue, done: false)
            XCTAssertEqual(try read(Int32.self, 7), one == two ? one : 184_250)
        }
    }

    func testStep8WantsTheKeyAfterEachOfFiveMoves() throws {
        start(8)
        try write(Int32(777), 8, 2)
        check(8, .right, done: false, "right, but it did not move yet")
        XCTAssertTrue(practice_press(8, .moveFive, 0))
        XCTAssertFalse(practice_press(8, .move, 1), "not in between")
        for move: UInt64 in 1...5 {
            XCTAssertEqual(try read(Int32.self, 8, 2), 731_900, "move \(move) brings the program's own number")
            try write(Int32(777), 8, 2)
            let key = practice_place(8, 2)
            check(8, .right, done: false, at: move * 2000 - 1, "move \(move)")
            XCTAssertEqual(practice_place(8, 2), key)
            check(8, .right, done: move == 5, at: move * 2000, "move \(move)")
            XCTAssertEqual(practice_look(8, move * 2000).whole.1, Int64(move))
        }
        XCTAssertTrue(practice_press(8, .move, 10_001), "the five are over")
    }

    func testStep8EndsTheFiveWhenTheKeyIsMissing() throws {
        for (late, happened) in [(nil, PracticeHappened.notHeld), (Int32(776), .wrongValue)] {
            start(8)
            XCTAssertTrue(practice_press(8, .moveFive, 0))
            try write(Int32(777), 8, 2)
            check(8, .right, done: false, at: 2000)
            if let late { try write(late, 8, 2) }
            check(8, happened, done: false, at: 4000)
            try write(Int32(777), 8, 2)
            for now: UInt64 in [6000, 8000, 10_000, 12_000] { check(8, .right, done: false, at: now) }
            XCTAssertTrue(practice_press(8, .moveFive, 12_000))
        }
    }

    func testStep9WantsTheGroupOfTheFirstTwo() throws {
        try after(9, .right, done: true) { try write(Int32(1), 9, 2, plus: 16) }
        try after(9, .wrongValue) { try write(Int32(3), 9, 2, plus: 16) }
        try after(9, .other) { try write(Int32(1), 9, 3, plus: 16) }
        try after(9, .other) { try write(Int32(2), 9, 0, plus: 16) }
        try after(9, .other) { try write(Float(1000), 9, 0, plus: 8) }
        try after(9, .wrongValue) { try write(Int32(2), 9, 1, plus: 16); try write(Int32(1), 9, 2, plus: 16) }
    }

    // MARK: any number, any pointer

    func testEachNumberOfItsTypeCanLieThereAndTheButtonsGoOn() throws {
        for number in Self.wholes {
            for (step, which, plus) in [(1, 0, 0), (1, 1, 0), (2, 0, 0), (4, 0, 0), (5, 0, 4), (7, 0, 0), (7, 1, 0), (8, 2, 0), (9, 2, 16)] as [(Int32, Int32, UInt64)] {
                start(step)
                try write(number, step, which, plus: plus)
                XCTAssertEqual(practice_look(step, 0).done, step == 9 && number == 1, "1 is the group step 9 asks for")
                for button in Self.buttons[step] ?? [] { XCTAssertTrue(practice_press(step, button, 0), "step \(step), \(number), \(button)") }
                _ = practice_look(step, 1_000_000)
            }
            start(4)
            try write(number, 4)
            XCTAssertEqual(practice_look(4, 0).whole.0, Int64(number))
            _ = practice_look(4, 1000)
            XCTAssertEqual(try read(Int32.self, 4), number > 0 ? number - 1 : 60)
        }
        for number in Self.floats {
            start(3)
            start(9)
            try write(number, 3)
            try write(Double(number), 3, 1)
            try write(number, 9, 1, plus: 8)
            let decimals = practice_look(3, 0), figures = practice_look(9, 0)
            XCTAssertEqual(decimals.happened, .wrongValue)
            XCTAssertEqual(figures.happened, .other)
            for shown in [decimals.real.0, decimals.real.1, figures.real.1] { XCTAssertTrue(shown == Double(number) || (shown.isNaN && number.isNaN)) }
            XCTAssertTrue(practice_press(3, .heat, 0) && practice_press(3, .fuel, 0) && practice_press(9, .round, 0))
            let after = practice_look(3, 0), round = practice_look(9, 0)
            for shown in [after.real.0, after.real.1, round.real.1] { XCTAssertTrue(shown > 0 && shown < 100, "\(number): \(shown)") }
        }
    }

    func testABrokenPointerEndsNothing() throws {
        for which: Int32 in 0...1 {
            for fixed in [0, 1, UInt64.max, nil] {
                start(8)
                XCTAssertTrue(practice_press(8, .moveFive, 0))
                var address = fixed ?? 0
                if fixed == nil {   // a page that is gone
                    XCTAssertEqual(mach_vm_allocate(mach_task_self_, &address, mach_vm_size_t(getpagesize()), VM_FLAGS_ANYWHERE), KERN_SUCCESS)
                    XCTAssertEqual(mach_vm_deallocate(mach_task_self_, address, mach_vm_size_t(getpagesize())), KERN_SUCCESS)
                }
                try write(address, 8, which)
                check(8, .broken, done: false, "pointer \(which) at \(address)")
                XCTAssertEqual(practice_look(8, 2000).whole.0, 0)
                XCTAssertFalse(practice_press(8, .move, 3000))
                XCTAssertFalse(practice_press(8, .moveFive, 3000))
                check(8, .broken, done: false, at: 4000)
                start(8)
                check(8, .nothing, done: false)
                XCTAssertTrue(practice_press(8, .move, 0))
            }
        }
    }

    /// The pages of each step without access, then read only.
    func testAPageThatCannotBeReadOrWrittenEndsNothing() throws {
        for step in Self.steps {
            for protection in [VM_PROT_NONE, VM_PROT_READ] {
                start(step)
                let page = try place(step) & ~UInt64(getpagesize() - 1)
                XCTAssertEqual(mach_vm_protect(mach_task_self_, page, mach_vm_size_t(getpagesize()), 0, protection), KERN_SUCCESS)
                let look = practice_look(step, 1000)
                if protection == VM_PROT_NONE { XCTAssertEqual(look.happened, .broken, "step \(step)") }
                // Fuel lies in the other page.
                for button in Self.buttons[step] ?? [] where button != .nothing && button != .fuel { XCTAssertFalse(practice_press(step, button, 0), "step \(step), \(button)") }
                start(step)
                check(step, .nothing, done: false, "step \(step)")
            }
        }
    }

    func testThereIsNoOtherStep() {
        for step: Int32 in [.min, -1, 0, 10, .max] {
            XCTAssertFalse(practice_start(step, 0))
            XCTAssertFalse(practice_press(step, .spend, 0))
            XCTAssertFalse(practice_look(step, 0).done)
            XCTAssertEqual(practice_place(step, 0), 0)
        }
        start(1)
        for which: Int32 in [.min, -1, 2, .max] { XCTAssertEqual(practice_place(1, which), 0) }
    }

    // MARK: the sample host

    private func host() throws -> PracticeRig {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        return rig
    }

    /// An answer without its addresses, and these.
    private func ask(_ rig: PracticeRig, _ order: String) throws -> (String, [UInt64]) {
        let words = try rig.child.ask(order).split(separator: " ")
        return (words.filter { !$0.hasPrefix("0x") }.joined(separator: " "), words.compactMap(PracticeRig.hex))
    }

    func testTheSampleHostTakesTheThreeOrders() throws {
        let rig = try host(), writer = try rig.writer()
        for (order, answer) in [("done 1", "error step 1 is not started"), ("press 1 spend", "error step 1 is not started"),
                                ("lesson 0", "error the steps are 1 to 9"), ("lesson 10", "error the steps are 1 to 9"),
                                ("lesson", "error no such command"), ("press 1", "error no such command")] {
            XCTAssertEqual(try rig.child.ask(order), answer, order)
        }
        for step in Self.steps {
            let (answer, places) = try ask(rig, "lesson \(step)")
            XCTAssertEqual(answer, "ok lesson \(step)")
            XCTAssertEqual(places.count, Self.sizes[Int(step) - 1].count)
            XCTAssertEqual(try ask(rig, "done \(step)").0, "ok done \(step) no nothing")
        }
        for (step, names) in [(1, "spend"), (2, "hit rest nothing"), (3, "heat fuel"), (7, "check"), (8, "move move-five"), (9, "round")] {
            for name in names.split(separator: " ") { XCTAssertEqual(try ask(rig, "press \(step) \(name)").0, "ok press \(step) \(name)") }
        }
        XCTAssertEqual(try rig.child.ask("press 1 hit"), "error step 1 does not take that")
        XCTAssertEqual(try rig.child.ask("press 1 jump"), "error step 1 does not take that")
        let points = try XCTUnwrap(try ask(rig, "lesson 1").1.first)
        _ = writer.write(littleEndian(Int32(1000)), at: points)
        XCTAssertEqual(try ask(rig, "done 1").0, "ok done 1 yes right")
    }

    /// A number nobody else has: a search finds the two that are planned, and neither the scrambled copies nor the stack.
    func testASearchInTheSampleHostFindsTheTwoCoinsAndNoThird() throws {
        let rig = try host(), writer = try rig.writer(), rare: Int32 = 1_687_350_419
        let places = try ask(rig, "lesson 7").1
        for place in places { _ = writer.write(littleEndian(rare), at: place) }
        XCTAssertEqual(try ask(rig, "press 7 check").0, "ok press 7 check")
        XCTAssertEqual(try ask(rig, "done 7").0, "ok done 7 no wrong-value")
        let reader = try rig.reader()
        var found: [UInt64] = []
        for region in try reader.regions() {
            guard let bytes = try? reader.bytes(region.start, Int(region.size)) else { continue }
            bytes.withUnsafeBytes { all in
                for at in stride(from: 0, to: all.count - 3, by: 4) where all.load(fromByteOffset: at, as: Int32.self) == rare {
                    found.append(region.start + UInt64(at))
                }
            }
        }
        XCTAssertEqual(found.sorted(), places.sorted())
    }
}
