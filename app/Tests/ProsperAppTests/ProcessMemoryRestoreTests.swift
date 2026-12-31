import Foundation
@testable import ProcessMemoryRestore
import XCTest

/// #3408: the take-back over a made-up program, by the clean-up process and by the tool.
final class ProcessMemoryRestoreTests: XCTestCase {
    private typealias M = MadeUp
    private let at = MadeUp.page + 0x100

    private struct Stop: Error {}

    /// The 20 steps of the design (#3211, section 6), up to step `last`.
    private func play(_ pair: MadeUpPair, until last: Int) throws {
        func step(_ number: Int) throws { if number == last { throw Stop() } }
        let program = pair.program, tool = try XCTUnwrap(pair.tool), old = program.bytes(at)
        try step(1)
        try tool.begin()
        try step(2)
        pair.cleaner.receive(pair.toCleaner.removeFirst())
        XCTAssertEqual(program.handler, M.cleaner)
        try step(3)
        pair.pump()
        let ports = try tool.note([.threadHandler(thread: 1, ours: M.tool), .threadHandler(thread: 2, ours: M.tool), .step(thread: 1)])
        XCTAssertFalse(tool.mayChange(ports), "not noted yet")
        try step(4)
        pair.pump()
        XCTAssertTrue(tool.mayChange(ports))
        try step(5)
        program.threads[1]?.handler = M.tool
        try step(6)
        program.threads[2]?.handler = M.tool
        tool.done(ports)
        let slots = try tool.note([.register(thread: 1, slot: M.watch, ours: M.slot), .register(thread: 2, slot: M.watch, ours: M.slot), .newThreads(slot: M.watch, ours: M.slot)])
        pair.pump()
        program.threads[1]?.registers[M.watch] = M.slot
        try step(7)
        program.threads[2]?.registers[M.watch] = M.slot
        try step(8)
        program.unborn[M.watch] = M.slot
        program.born(3)
        try step(9)
        tool.done(slots)
        let code = try tool.note([.code(at: at, ours: M.brk)])
        pair.pump()
        XCTAssertTrue(program.holds.contains(M.cleaner.port), "the clean-up process holds as well")
        program.holds.insert(M.tool.port)
        try step(10)
        program.pages[M.page]?.protection = MarkProtection.writing
        try step(11)
        program.set(M.brk, at)
        try step(12)
        program.pages[M.page]?.protection = 5
        try step(13)
        program.holds.remove(M.tool.port)
        tool.done(code)
        pair.pump()
        XCTAssertEqual(program.holds, [])
        let first = pair.world.hit(program, 1, at)
        pair.pump()
        XCTAssertEqual(pair.toolTraps, [first])
        try step(14)
        try tool.reopen(code)
        pair.pump()
        pair.write(old, at)
        program.threads[1]?.registers.isStepping = true
        try step(15)
        tool.done(code)
        pair.toolTraps = []
        pair.world.answer(first, .goOn)
        let second = pair.world.hit(program, 1, at + 4)
        pair.pump()
        program.threads[1]?.registers.isStepping = false
        try step(16)
        try tool.reopen(code)
        pair.pump()
        pair.write(M.brk, at)
        tool.done(code)
        pair.toolTraps = []
        pair.world.answer(second, .goOn)
        program.frozen[2] = M.tool.port
        try step(17)
        program.frozen = [:]
        try tool.reopen(code)
        pair.pump()
        pair.write(old, at)
        try step(18)
        XCTAssertTrue(tool.gone(code))
        pair.pump()
        XCTAssertEqual(pair.cleaner.takeBack.journal.marks.map(\.number), [ports, slots])
        program.threads[1]?.registers[M.watch] = .off
        try step(19)
        tool.stop()
        pair.cleaner.receive(pair.toCleaner.removeFirst())
        tool.receive(pair.toTool.removeFirst())
        XCTAssertEqual(pair.toCleaner, [.leave])
        try step(20)
    }

    private func played(_ last: Int, file: StaticString = #filePath, line: UInt = #line) throws -> (MadeUpPair, MadeUpSnapshot) {
        let pair = MadeUpPair(), before = MadeUpSnapshot(pair.world)
        XCTAssertThrowsError(try play(pair, until: last), file: file, line: line) { XCTAssertTrue($0 is Stop, "\($0)", file: file, line: line) }
        var expected = before
        if pair.program.threads[3] != nil { (expected.registers[3], expected.handlers[3]) = (before.unborn, MarkHandler.none) }
        return (pair, expected)
    }

    private func check(_ pair: MadeUpPair, _ before: MadeUpSnapshot, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(MadeUpSnapshot(pair.world).wrong(before), [], what, file: file, line: line)
        XCTAssertEqual(pair.cleanerCalls.slips + pair.toolCalls.slips, [], what, file: file, line: line)
        XCTAssertFalse(pair.world.copies.contains(where: \.wasEndedByUs), "a copy ended: \(what)", file: file, line: line)
    }

    // MARK: the matrix

    func testTheToolKilledAfterEachOfTheTwentySteps() throws {
        for step in 1...20 {
            let (pair, before) = try played(step)
            defer { pair.close() }
            pair.killTool()
            pair.tellEnds()
            pair.run()
            check(pair, before, "step \(step)")
            XCTAssertTrue(pair.isCleanerDead, "step \(step): it ends")
            XCTAssertEqual(pair.told, [(6...19).contains(step) ? .allBack : .nothingToDo], "step \(step)")
        }
    }

    func testTheCleanerKilledAfterEachOfTheTwentySteps() throws {
        for step in 1...20 {
            let (pair, before) = try played(step)
            defer { pair.close() }
            pair.killCleaner()
            // The write that is under way, or the frozen thread, is the tool's own.
            pair.program.holds.remove(M.tool.port)
            pair.program.frozen = [:]
            pair.tellEnds()
            XCTAssertThrowsError(try pair.tool.note([.step(thread: 2)]), "step \(step): nothing is armed any more")
            pair.run()
            check(pair, before, "step \(step)")
            XCTAssertEqual(pair.isToolDead, step > 1, "step \(step): it took back and ended")
        }
    }

    /// Stopped by the person after each step that leaves nothing half done.
    func testTheToolTakesBackWhenThePersonStops() throws {
        for step in [1, 3, 6, 9, 14, 16, 19] {
            let (pair, before) = try played(step)
            defer { pair.close() }
            pair.pump()
            pair.tool.stop()
            pair.run()
            check(pair, before, "step \(step)")
            XCTAssertTrue(pair.isToolDead && pair.isCleanerDead, "step \(step)")
            if step > 3 { XCTAssertTrue(pair.sent.contains(.left(.nothingToDo)), "step \(step): the tool had put all back") }
        }
    }

    // MARK: the end of the tool

    /// A closed pipe is no exit: the tool is ended, and nothing is written before it has.
    func testAToolThatClosedThePipeIsEndedAndNothingIsWrittenBefore() throws {
        let (pair, before) = try played(14)
        defer { pair.close() }
        pair.isToolHanging = true
        pair.cleanerCalls.log = []
        pair.cleaner.pipeClosed()
        XCTAssertTrue(pair.program.holds.contains(M.cleaner.port), "held at the first sign")
        XCTAssertEqual(pair.endsOfTool, 0)
        pair.run(99)
        XCTAssertEqual(pair.endsOfTool, 0)
        pair.run(1)
        XCTAssertEqual(pair.endsOfTool, 1)
        pair.run(950)
        XCTAssertEqual(pair.program.holds, [], "let go after a second")
        XCTAssertEqual(pair.told, [.notAllBack])
        pair.run(200_000)
        XCTAssertGreaterThan(pair.endsOfTool, 50)
        XCTAssertLessThan(pair.endsOfTool, 70, "each second for a minute, then each minute")
        XCTAssertTrue(Set(pair.cleanerCalls.log).isDisjoint(with: [.write, .setProtection, .setRegisters, .swapHandler]))
        XCTAssertEqual(pair.program.bytes(at), M.brk)
        pair.killTool()
        pair.tellEnds()
        pair.run()
        check(pair, before, "after the exit event")
        XCTAssertEqual(pair.told, [.notAllBack, .allBack])
    }

    func testAHangIsFiveQuestionsInARowWithoutAnAnswer() throws {
        let (pair, before) = try played(14)
        defer { pair.close() }
        pair.run(20_000)
        XCTAssertEqual(pair.endsOfTool, 0, "it answers")
        let asked = pair.sent.count
        pair.isToolHanging = true
        // The clean-up process stood still itself: late, but only one question.
        pair.world.clock += 60_000
        pair.cleaner.tick()
        XCTAssertEqual(pair.sent.count, asked + 1)
        pair.isToolHanging = false
        pair.pump()
        pair.isToolHanging = true
        pair.run(5900)
        XCTAssertEqual(pair.endsOfTool, 0)
        XCTAssertEqual(pair.sent.count, asked + 6)
        pair.run(1100)
        XCTAssertGreaterThan(pair.endsOfTool, 0)
        XCTAssertEqual(pair.program.bytes(at), M.brk, "no write before its exit")
        pair.killTool()
        pair.tellEnds()
        pair.run()
        check(pair, before, "after the hang")
    }

    func testNothingIsAskedWithoutALine() throws {
        let pair = MadeUpPair()
        defer { pair.close() }
        try pair.open()
        XCTAssertNil(pair.cleaner.nextTick)
        XCTAssertNil(pair.tool.nextTick)
        let number = try pair.put([.step(thread: 1)])
        XCTAssertEqual(pair.cleaner.nextTick, pair.world.clock + MarkLimits.questionTime)
        pair.program.threads[1]?.registers.isStepping = false
        XCTAssertTrue(pair.tool.gone(number))
        pair.run()
        XCTAssertNil(pair.cleaner.nextTick)
        XCTAssertEqual(pair.sent.filter { if case .areYouThere = $0 { true } else { false } }, [])
    }

    /// D4: the pipe breaks while the clean-up process writes into it, and Prosper is gone when the last byte is written.
    func testAWordToADeadToolOrProsperChangesNothing() throws {
        let words: [(MarkCleanerWord) -> Bool] = [
            { $0 == .ready }, { if case .noted = $0 { true } else { false } }, { if case .reopened = $0 { true } else { false } },
            { if case .dropped = $0 { true } else { false } }, { if case .newThread = $0 { true } else { false } }, { if case .areYouThere = $0 { true } else { false } },
        ]
        for (index, word) in words.enumerated() {
            let pair = MadeUpPair(), before = MadeUpSnapshot(pair.world)
            defer { pair.close() }
            (pair.toolDiesAt, pair.isProsperDead) = (word, true)
            try pair.open()
            if !pair.isToolDead { try pair.put([.register(thread: 1, slot: M.watch, ours: M.slot)]) }
            var code: UInt32 = 0
            if !pair.isToolDead { code = try pair.put([.code(at: at, ours: M.brk)]) }
            if index == 2 || index == 3 { try pair.takeOff(code) }
            if index == 4 { pair.world.hit(pair.program, 2, at) }
            pair.pump()
            if index == 5 { pair.run(1000) }
            XCTAssertTrue(pair.isToolDead, "word \(index)")
            pair.tellEnds()
            pair.run()
            check(pair, before, "word \(index)")
            XCTAssertTrue(pair.isCleanerDead)
        }
    }

    func testABrokenToolIsEndedAndACleanerThatSaysTooMuchToo() throws {
        for word: MarkToolWord in [.done(9), .gone(9), .reopen(9), .alive(1)] {
            let pair = MadeUpPair()
            defer { pair.close() }
            try pair.open()
            pair.cleaner.receive(word)
            XCTAssertEqual(pair.endsOfTool, 1, "\(word)")
            pair.cleaner.receive(.note(1, [.step(thread: 1)]))
            XCTAssertEqual(pair.sent.last, .refused(1, .takingBack))
        }
        for word: MarkCleanerWord in [.noted(9), .refused(9, .overlaps)] {
            let pair = MadeUpPair(), before = MadeUpSnapshot(pair.world)
            defer { pair.close() }
            try pair.open()
            try pair.put([.code(at: at, ours: M.brk)])
            pair.tool.receive(word)
            XCTAssertTrue(pair.isCleanerDead)
            pair.run()
            check(pair, before, "\(word)")
        }
    }

    func testTheFirstWordAndTheOpenNotes() throws {
        let pair = MadeUpPair()
        defer { pair.close() }
        pair.cleaner.receive(.note(1, [.step(thread: 1)]))
        pair.cleaner.receive(.take(MarkIdentity(pid: 7, version: 4)))
        XCTAssertEqual(pair.program.handler, .none)
        pair.toTool = []
        XCTAssertThrowsError(try pair.tool.note([.step(thread: 1)])) { XCTAssertEqual($0 as? MarkRefusal, .notReady) }
        try pair.open()
        pair.cleaner.receive(.take(MarkIdentity(pid: 7, version: 3)))
        XCTAssertEqual(pair.sent, [.refused(1, .notReady), .refused(0, .wrongTarget), .ready, .refused(0, .takenAlready)])
        pair.toTool = []
        for index in 0..<UInt64(MarkLimits.mostOpen) { _ = try pair.tool.note([.code(at: at + index * 4, ours: M.brk)]) }
        XCTAssertThrowsError(try pair.tool.note([.step(thread: 1)])) { XCTAssertEqual($0 as? MarkRefusal, .tooManyOpen) }
        // No answer within a second: it counts as dead.
        pair.world.clock += MarkLimits.noteTime
        pair.tool.tick()
        XCTAssertTrue(pair.isCleanerDead)
    }

    /// Its own hold ends with "done", or after a second.
    func testTheHoldForAWriteOfCodeEnds() throws {
        let pair = MadeUpPair()
        defer { pair.close() }
        try pair.open()
        _ = try pair.tool.note([.code(at: at, ours: M.brk)])
        pair.pump()
        XCTAssertEqual(pair.program.holds, [M.cleaner.port])
        pair.run(999)
        XCTAssertEqual(pair.program.holds, [M.cleaner.port])
        pair.run(2)
        XCTAssertEqual(pair.program.holds, [])
        _ = try pair.tool.note([.code(at: M.second, ours: M.brk)])
        pair.pump()
        pair.tool.done(2)
        pair.pump()
        XCTAssertEqual(pair.program.holds, [])
        XCTAssertEqual(pair.cleanerCalls.slips, [])
    }

    // MARK: order and failures

    func testTheOrderOfTheTakeBack() throws {
        let (pair, _) = try played(14)
        defer { pair.close() }
        pair.killTool()
        pair.cleanerCalls.log = []
        var places: [String] = []
        pair.cleanerCalls.before = { [program = pair.program] call in
            switch call {
            // What is still ours when each call begins.
            case .hold, .write, .setRegisters, .swapHandler, .answer, .letGo:
                let isBorn = program.unborn[M.watch] == M.slot, threads = program.threads.values.count { $0.registers[M.watch] == M.slot }
                places.append("\(call) \(isBorn ? 1 : 0)\(threads)\(program.bytes(self.at) == M.brk ? 1 : 0)\(program.handler == M.cleaner ? 1 : 0)")
            default: break
            }
        }
        pair.tellEnds()
        XCTAssertEqual(places.first, "hold 1311")
        XCTAssertEqual(places.filter { $0.hasPrefix("setRegisters") }, ["setRegisters 1311", "setRegisters 0311", "setRegisters 0211", "setRegisters 0111"])
        XCTAssertEqual(places.filter { $0.hasPrefix("write") }, ["write 0011"], "code after the threads")
        XCTAssertEqual(places.last { $0.hasPrefix("swapHandler") }, "swapHandler 0001", "the task's port when nothing else is left")
        XCTAssertEqual(places.suffix(2), ["answer 0000", "letGo 0000"])
    }

    func testTheLastLineGoesBackFirst() throws {
        let pair = MadeUpPair()
        defer { pair.close() }
        try pair.open()
        try pair.put([.code(at: at, ours: M.brk), .code(at: at + 4, ours: M.brk)])
        try pair.put([.code(at: at + 8, ours: M.brk)])
        pair.killTool()
        var left: [Int] = []
        pair.cleanerCalls.before = { [program = pair.program] call in
            guard call == .write else { return }
            left.append((0..<3).count { program.bytes(self.at + UInt64($0) * 4) == M.brk } * 10 + (program.bytes(self.at) == M.brk ? 1 : 0))
        }
        pair.tellEnds()
        XCTAssertEqual(left, [31, 21, 11])
    }

    /// Each call fails the first one or two times, from its first to its sixth on, and for good until the fault is over.
    func testEachCallFailsOnceTwiceAndAlways() throws {
        for call in MadeUpCalls.Call.allCases {
            for (skip, times) in [(0, 1), (1, 1), (2, 1), (3, 1), (4, 1), (5, 1), (0, 2), (1, 2), (2, 2), (0, Int.max)] {
                let (pair, before) = try played(14), what = "\(call), \(times) times after \(skip)"
                defer { pair.close() }
                let copy = pair.program.fork(5)
                pair.world.copies = [copy]
                pair.world.hit(copy, 50, at)
                pair.killTool()
                var count = 0
                pair.cleanerCalls.fault = {
                    guard $0 == call else { return nil }
                    count += 1
                    return count > skip && count - skip <= times ? .refused(5) : nil
                }
                pair.tellEnds()
                pair.run(5000)
                if times == .max {
                    XCTAssertFalse(pair.program.isGone, what)
                    if call != .letGo, !pair.isCleanerDead { XCTAssertFalse(pair.program.holds.contains(M.cleaner.port), "let go: \(what)") }
                    pair.cleanerCalls.fault = { _ in nil }
                    pair.run(70_000)
                    if call == .sender { pair.world.copies = [] }
                } else {
                    XCTAssertEqual(copy.bytes(at), Array(MadeUpProgram.code[0x100..<0x104]), what)
                    XCTAssertEqual(copy.handler, .none, what)
                }
                check(pair, before, what)
                XCTAssertTrue(pair.isCleanerDead, what)
                XCTAssertEqual(pair.told.last, .allBack, what)
            }
        }
    }

    /// What is left is told, tried each second for a minute and then each minute, and the thread at it waits.
    func testWhatCannotBePutBackIsKept() throws {
        let (pair, before) = try played(14)
        defer { pair.close() }
        pair.killTool()
        var tries = 0
        pair.cleanerCalls.fault = { call in
            if call == .write { tries += 1 }
            return call == .write ? .refused(2) : nil
        }
        pair.tellEnds()
        XCTAssertEqual(tries, MarkLimits.tries)
        XCTAssertEqual(pair.told, [.notAllBack])
        XCTAssertEqual(pair.cleaner.takeBack.phase, .guarding)
        XCTAssertEqual(pair.cleaner.takeBack.waiting.map(\.at), [at])
        XCTAssertEqual(pair.program.holds, [])
        XCTAssertEqual(pair.program.handler, M.cleaner, "a hit still has to come here")
        XCTAssertEqual(pair.program.pages[M.page]?.protection, 5, "the others can run")
        XCTAssertEqual(pair.program.threads[2]?.registers, before.registers[2])
        // Another thread runs into it, and one stands at a breakpoint of its own.
        pair.world.hit(pair.program, 2, at)
        pair.run(60_500)
        XCTAssertEqual(pair.cleaner.takeBack.waiting.map(\.thread), [1, 2])
        let after = tries
        XCTAssertTrue((59...62).contains(after - 3), "\(after)")
        pair.run(180_000)
        XCTAssertTrue((2...4).contains(tries - after), "\(tries - after)")
        pair.cleanerCalls.fault = { _ in nil }
        pair.run(61_000)
        check(pair, before, "in the end")
        XCTAssertEqual(pair.told, [.notAllBack, .allBack])
    }

    /// A slow call: no hold is longer than two seconds and the call that was under way.
    func testTheHoldHasAnEnd() throws {
        let (pair, before) = try played(14)
        defer { pair.close() }
        pair.killTool()
        var since: UInt64 = 0, longest: UInt64 = 0
        pair.cleanerCalls.before = { [world = pair.world] call in
            if call == .hold { since = world.clock }
            if call == .registers { world.clock += 700 }
            if call == .letGo { longest = max(longest, world.clock - since) }
        }
        pair.tellEnds()
        XCTAssertEqual(pair.told, [.notAllBack])
        pair.run(60_000)
        XCTAssertLessThanOrEqual(longest, MarkLimits.mostHold + 4 * 700)
        pair.cleanerCalls.before = { _ in }
        pair.run(61_000)
        check(pair, before, "in the end")
    }

    // MARK: foreign hands

    func testForeignStateOverOursStays() throws {
        for isTool in [false, true] {
            let (pair, before) = try played(14)
            defer { pair.close() }
            pair.world.answer(pair.toolTraps.removeFirst(), .notHandled)
            pair.program.isGone = false
            pair.program.wasEndedByUs = false
            pair.program.set([1, 2, 3, 4], at)
            pair.program.threads[1]?.registers[M.watch] = M.foreignSlot
            pair.program.threads[2]?.handler = M.other
            pair.program.handler = M.other
            if isTool { pair.killCleaner() } else { pair.killTool() }
            pair.tellEnds()
            pair.run()
            let wrong = MadeUpSnapshot(pair.world).wrong(before)
            XCTAssertEqual(wrong, ["bytes", "registers", "handlers"])
            XCTAssertEqual(pair.program.bytes(at), [1, 2, 3, 4])
            XCTAssertEqual(pair.program.threads[1]?.registers[M.watch], M.foreignSlot)
            XCTAssertEqual(pair.program.threads[2]?.registers, before.registers[2])
            XCTAssertEqual(pair.program.threads[2]?.handler, M.other)
            XCTAssertEqual(pair.program.handler, M.other)
            if !isTool { XCTAssertEqual(pair.told, [.someForeign]) }
        }
    }

    /// The tool leaves in order, and what somebody else changed is no reason to stay.
    func testLeavingWithAForeignPlaceAndWithOneOfOurs() throws {
        let pair = MadeUpPair()
        defer { pair.close() }
        try pair.open()
        try pair.put([.code(at: at, ours: M.brk)])
        pair.cleaner.receive(.leave)
        XCTAssertEqual(pair.sent.last, .stillThere(1))
        XCTAssertEqual(pair.program.handler, M.cleaner)
        pair.toTool = []
        pair.program.set([1, 2, 3, 4], at)
        pair.tool.stop()
        pair.run()
        XCTAssertEqual(pair.program.bytes(at), [1, 2, 3, 4])
        XCTAssertEqual(pair.program.handler, .none)
        XCTAssertTrue(pair.sent.contains(.left(.someForeign)))
        XCTAssertEqual(pair.endsOfTool, 0)
    }

    // MARK: traps, threads, copies, the end of the target

    func testTwoThreadsInOneTrapGoOnAfterAllIsBack() throws {
        let (pair, before) = try played(14)
        defer { pair.close() }
        // The third was born since and has no port of its own.
        let own = pair.world.hit(pair.program, 3, at)
        pair.pump()
        XCTAssertEqual(pair.sent.last, .newThread(3))
        XCTAssertNil(pair.world.answers[own.number], "kept while the tool lives")
        pair.killTool()
        pair.pump()
        XCTAssertEqual(pair.cleaner.takeBack.waiting.map(\.thread), [3, 1])
        XCTAssertEqual(pair.program.bytes(at), M.brk, "no exit event yet")
        pair.tellEnds()
        XCTAssertEqual(Set(pair.world.answers.values), [.goOn])
        pair.run()
        check(pair, before, "both live")
    }

    func testANewThreadIsHandedToTheTool() throws {
        let (pair, before) = try played(14)
        defer { pair.close() }
        pair.tool.isBorn = { [unowned pair] thread in
            _ = try? pair.put([.threadHandler(thread: thread, ours: M.tool), .register(thread: thread, slot: M.watch, ours: M.slot)])
            pair.tool.isMine(thread: thread)
        }
        let first = pair.world.hit(pair.program, 3, at)
        pair.pump()
        XCTAssertEqual(pair.world.answers[first.number], .goOn)
        XCTAssertEqual(pair.toolTraps.map(\.thread), [1, 3], "the same hit came again, and to the tool")
        XCTAssertEqual(pair.cleaner.takeBack.waiting, [])
        pair.killTool()
        pair.tellEnds()
        pair.run()
        check(pair, before, "with a line for the third")
    }

    /// Between two lists, although the target is held.
    func testAThreadThatComesDuringTheTakeBackIsFound() throws {
        let (pair, before) = try played(14)
        defer { pair.close() }
        pair.killTool()
        var lists = 0, expected = before
        pair.cleanerCalls.before = { [program = pair.program] call in
            guard call == .threads else { return }
            lists += 1
            guard lists == 2 else { return }
            program.threads[4] = MadeUpProgram.Thread(registers: before.unborn)
            program.threads[4]?.registers[M.watch] = M.slot
        }
        (expected.registers[4], expected.handlers[4]) = (before.unborn, MarkHandler.none)
        pair.tellEnds()
        pair.run()
        check(pair, expected, "the fourth")
    }

    func testAThreadThatEndsAndMemoryThatIsGivenAwayAreNothingToPutBack() throws {
        let (pair, before) = try played(13)
        defer { pair.close() }
        pair.killTool()
        pair.program.threads[2] = nil
        pair.program.pages[M.page] = nil
        pair.tellEnds()
        pair.run()
        var expected = before
        (expected.registers[2], expected.handlers[2], expected.bytes[M.page], expected.protections[M.page]) = (nil, nil, nil, nil)
        check(pair, expected, "the rest is back")
        XCTAssertEqual(pair.told, [.allBack])
    }

    /// Never held back, never "go on": it would come again for ever.
    func testABreakpointOfTheProgramsOwnIsNotOurs() throws {
        let (pair, _) = try played(14)
        defer { pair.close() }
        pair.program.set(M.brk, at + 0x40)
        let own = pair.world.hit(pair.program, 3, at + 0x40)
        pair.pump()
        XCTAssertEqual(pair.world.answers[own.number], .notHandled)
        XCTAssertFalse(pair.sent.contains(.newThread(3)))
    }

    /// D1: whether the tool lives or not, unread and at once.
    func testAnotherProgramsTrapIsNotHandled() throws {
        for isDead in [false, true] {
            let (pair, _) = try played(14)
            defer { pair.close() }
            var traps: [MarkTrap] = []
            for change: (MadeUpProgram) -> Void in [{ $0.hasExeced = true }, { $0.hasTargetsFile = false }, { $0.set([1, 2, 3, 4], self.at) }] {
                let other = pair.program.fork(UInt64(20 + traps.count))
                change(other)
                pair.world.copies.append(other)
                traps.append(pair.world.hit(other, other.number * 10, at))
            }
            if isDead { pair.killTool() }
            pair.cleanerCalls.log = []
            pair.pump()
            XCTAssertEqual(traps.map { pair.world.answers[$0.number] }, [.notHandled, .notHandled, .notHandled])
            XCTAssertEqual(traps.map { trap in pair.world.dropped.count { $0 == trap.number } }, [1, 1, 1])
            XCTAssertEqual(pair.cleanerCalls.log.count { $0 == .copy }, 1, "only the last one looks like a copy")
        }
    }

    /// D2: all code at once, also what the target itself no longer has, and the second thread's message with it.
    func testACopyIsRepairedAtItsFirstTrap() throws {
        for isDead in [false, true] {
            let pair = MadeUpPair(), before = MadeUpSnapshot(pair.world)
            defer { pair.close() }
            try pair.open()
            let first = try pair.put([.code(at: at, ours: M.brk)])
            try pair.put([.code(at: at + 8, ours: M.brk), .code(at: M.second, ours: M.brk)])
            let copy = pair.program.fork(5), second = copy.fork(6)
            pair.world.copies = [copy, second]
            try pair.takeOff(first)
            if isDead {
                pair.killTool()
                pair.tellEnds()
                pair.run(5000)
                check(pair, before, "the target alone")
                XCTAssertEqual(pair.cleaner.takeBack.phase, .staying)
                XCTAssertEqual(pair.told, [.allBack], "told although it stays")
                pair.program.isGone = true
            }
            copy.threads[51] = copy.threads[50]
            let traps = [pair.world.hit(copy, 50, at), pair.world.hit(copy, 51, at + 8)]
            pair.pump()
            XCTAssertEqual(traps.map { pair.world.answers[$0.number] }, [.goOn, .goOn])
            XCTAssertEqual(copy.pages.mapValues(\.bytes), before.bytes)
            XCTAssertEqual(copy.pages.mapValues(\.protection), before.protections)
            XCTAssertEqual(copy.handler, .none)
            XCTAssertEqual(copy.holds, [])
            XCTAssertEqual(second.bytes(at), M.brk, "each at its own first trap")
            guard isDead else { continue }
            pair.run(130_000)
            XCTAssertFalse(pair.isCleanerDead, "a copy of the copy lives")
            pair.world.hit(second, 60, at)
            pair.run(61_000)
            XCTAssertEqual(second.pages.mapValues(\.bytes), before.bytes)
            XCTAssertTrue(pair.isCleanerDead, "nobody is left")
            XCTAssertEqual(pair.told, [.allBack])
        }
    }

    func testTheTargetEndsOrExecsBeforeAndInTheTakeBack() throws {
        for isExec in [false, true] {
            for end in 0..<30 {
                let (pair, _) = try played(14)
                defer { pair.close() }
                pair.killTool()
                var calls = 0
                pair.cleanerCalls.before = { [program = pair.program] _ in
                    calls += 1
                    if calls > end { if isExec { program.hasExeced = true } else { program.isGone = true } }
                }
                pair.tellEnds()
                pair.run()
                XCTAssertTrue(pair.isCleanerDead, "\(isExec) \(end)")
                XCTAssertEqual(pair.cleanerCalls.slips, [])
                XCTAssertFalse(pair.told.contains(.notAllBack), "\(isExec) \(end)")
            }
        }
        // While the tool lives.
        let (pair, _) = try played(14)
        defer { pair.close() }
        pair.program.isGone = true
        pair.run()
        XCTAssertTrue(pair.cleaner.isEnded)
    }

    // MARK: random orders

    /// `should`: the made-up program without us. Only what is foreign, born or ended happens there.
    func testRandomOrdersLeaveNothingOfOurs() throws {
        var dice = MadeUpDice(state: 3408), hits = 0, repairs = 0
        for round in 0..<3000 {
            let pair = MadeUpPair(), should = MadeUpProgram(number: 1), program = pair.program, world = pair.world
            defer { pair.close() }
            pair.tool.isBorn = { [unowned pair] thread in
                _ = try? pair.put([.threadHandler(thread: thread, ours: M.tool)])
                pair.tool.isMine(thread: thread)
            }
            try pair.open()
            var changes: [UInt32] = [], next: UInt64 = 3
            func spot() -> UInt64 { at + UInt64.random(in: 0..<4, using: &dice) * 4 }
            func thread() -> UInt64 { program.threads.keys.sorted().randomElement(using: &dice) ?? 1 }
            func slot() -> MarkSlotPlace { MarkSlotPlace(.watch, Int.random(in: 0..<2, using: &dice)) }
            for _ in 0..<Int.random(in: 1...25, using: &dice) {
                switch Int.random(in: 0..<16, using: &dice) {
                case 0...4:
                    var marks: [Mark] = []
                    for _ in 0..<Int.random(in: 1...3, using: &dice) {
                        switch Int.random(in: 0..<7, using: &dice) {
                        case 0, 1: marks.append(.code(at: spot(), ours: M.brk))
                        case 2: marks.append(.protection(page: M.data, ours: 1))
                        case 3: marks.append(.register(thread: thread(), slot: slot(), ours: M.slot))
                        case 4: marks.append(.newThreads(slot: slot(), ours: M.slot))
                        case 5: marks.append(.step(thread: thread()))
                        default: marks.append(.threadHandler(thread: thread(), ours: M.tool))
                        }
                    }
                    if let number = try? pair.put(marks, isDone: Bool.random(using: &dice)) { changes.append(number) }
                case 5: if let number = changes.randomElement(using: &dice) { try? pair.takeOff(number) }
                case 6, 7:
                    let place = spot(), bytes = [UInt8.random(in: 0...255, using: &dice), 1, 2, 0x11]
                    program.set(bytes, place)
                    should.set(bytes, place)
                case 8:
                    let id = thread(), slot = slot(), theirs = MarkSlot(address: M.foreignSlot.address + UInt64.random(in: 0..<9, using: &dice) * 8, control: 0x1E5)
                    program.threads[id]?.registers[slot] = theirs
                    should.threads[id]?.registers[slot] = theirs
                case 9:
                    let id = thread(), isTask = Int.random(in: 0..<4, using: &dice) == 0
                    if isTask { (program.handler, should.handler) = (M.other, M.other) } else {
                        program.threads[id]?.handler = M.other
                        should.threads[id]?.handler = M.other
                    }
                case 10:
                    program.pages[M.page]?.protection = 7
                    should.pages[M.page]?.protection = 7
                case 11, 12:
                    program.born(next)
                    should.born(next)
                    next += 1
                case 13:
                    let id = thread()
                    guard program.threads.count > 1, !world.hits.values.contains(where: { $0.program === program && $0.trap.thread == id }) else { break }
                    (program.threads[id], should.threads[id]) = (nil, nil)
                case 14:
                    // One thread, or a copy's, runs into a mark. Not where somebody else would be asked.
                    let id = thread(), place = spot()
                    let handler = [program.threads[id]?.handler ?? .none, program.handler].first(where: world.isLive)
                    guard program.bytes(place) == M.brk, handler != M.other, !world.hits.values.contains(where: { $0.trap.thread == id }) else { break }
                    hits += 1
                    if Bool.random(using: &dice), program.handler == M.cleaner {
                        let copy = program.fork(100 + next)
                        next += 1
                        world.copies.append(copy)
                        world.hit(copy, copy.number * 10, place)
                        pair.pump()
                        repairs += 1
                        XCTAssertFalse(copy.isGone, "round \(round)")
                        XCTAssertNotEqual(copy.bytes(place), M.brk, "round \(round)")
                    } else {
                        world.hit(program, id, place)
                        pair.pump()
                    }
                default: pair.run(UInt64.random(in: 1...2500, using: &dice))
                }
            }
            let failing = MadeUpCalls.Call.allCases.randomElement(using: &dice), seed = dice.next()
            var faults = MadeUpDice(state: seed)
            if Bool.random(using: &dice) {
                for calls in [pair.cleanerCalls, pair.toolCalls] { calls.fault = { $0 == failing && Bool.random(using: &faults) ? .refused(5) : nil } }
            }
            let end = Int.random(in: 0..<4, using: &dice)
            switch end {
            case 0: pair.killTool()
            case 1: pair.killCleaner()
            case 2: pair.tool.stop()
            default:
                pair.tool.stop()
                pair.killTool()
            }
            pair.tellEnds()
            pair.run(3000)
            for calls in [pair.cleanerCalls, pair.toolCalls] { calls.fault = { _ in nil } }
            world.copies = []
            pair.run(130_000)
            let what = "round \(round), end \(end), \(failing.map(\.rawValue) ?? "")"
            let wished = MadeUpWorld()
            (wished.target.pages, wished.target.threads, wished.target.unborn, wished.target.handler) = (should.pages, should.threads, should.unborn, should.handler)
            XCTAssertEqual(MadeUpSnapshot(world).wrong(MadeUpSnapshot(wished)), [], what)
            XCTAssertEqual(pair.cleanerCalls.slips + pair.toolCalls.slips, [], what)
            XCTAssertTrue(pair.isToolDead && pair.isCleanerDead, what)
            if testRun?.failureCount ?? 0 > 5 { return }
        }
        XCTAssertGreaterThan(hits, 100)
        XCTAssertGreaterThan(repairs, 50)
    }
}
