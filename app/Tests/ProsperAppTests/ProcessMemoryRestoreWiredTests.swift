import CCPoolKeeperCore
import Darwin
import Foundation
@testable import ProcessMemoryRestore
@testable import ProcessMemoryRestoreWire
@testable import ProsperAppStageCore
import XCTest

/// #3416: the two machines of #3408 over a real socket pair.
final class ProcessMemoryRestoreWiredTests: XCTestCase {
    private typealias M = MadeUp
    private let at = MadeUp.page + 0x100
    private struct Stop: Error {}

    /// The way of the design (#3211, section 6) in ten steps, up to step `last`.
    private func play(_ pair: WiredPair, until last: Int) throws {
        func step(_ number: Int) throws { if number == last { throw Stop() } }
        let program = pair.program, tool = try XCTUnwrap(pair.tool)
        pair.start()
        try step(1)   // it has asked, and the tool has not looked yet
        pair.toolEnd.read()
        XCTAssertEqual(pair.ports.given, [MadeUpPorts.control])
        try step(2)   // `take` lies in the pipe
        pair.pump()
        XCTAssertEqual(program.handler, M.cleaner)
        try step(3)
        let ports = try tool.note([.threadHandler(thread: 1, ours: M.tool), .threadHandler(thread: 2, ours: M.tool), .step(thread: 1)])
        try step(4)
        pair.pump()
        XCTAssertTrue(tool.mayChange(ports))
        try step(5)
        for thread in [UInt64(1), 2] { program.threads[thread]?.handler = M.tool }
        tool.done(ports)
        let slots = try tool.note([.register(thread: 1, slot: M.watch, ours: M.slot), .newThreads(slot: M.watch, ours: M.slot)])
        pair.pump()
        program.threads[1]?.registers[M.watch] = M.slot
        program.unborn[M.watch] = M.slot
        try step(6)
        tool.done(slots)
        let code = try tool.note([.code(at: at, ours: M.brk)])
        pair.pump()
        XCTAssertTrue(tool.mayChange(code))
        program.holds.insert(M.tool.port)
        program.pages[M.page]?.protection = MarkProtection.writing
        try step(7)
        program.set(M.brk, at)
        try step(8)
        program.pages[M.page]?.protection = 5
        program.holds.remove(M.tool.port)
        tool.done(code)
        let trap = pair.world.hit(program, 1, at)
        pair.pump()
        XCTAssertEqual(pair.toolTraps, [trap])
        try step(9)
        tool.stop()
        try step(10)   // `takingBack` lies in the pipe
    }

    private func played(_ last: Int) throws -> (WiredPair, MadeUpSnapshot) {
        let pair = try WiredPair(), before = MadeUpSnapshot(pair.world)
        XCTAssertThrowsError(try play(pair, until: last)) { XCTAssertTrue($0 is Stop, "\($0)") }
        return (pair, before)
    }

    private func check(_ pair: WiredPair, _ before: MadeUpSnapshot, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(MadeUpSnapshot(pair.world).wrong(before), [], what, file: file, line: line)
        XCTAssertEqual(pair.cleanerCalls.slips + pair.toolCalls.slips, [], what, file: file, line: line)
    }

    // MARK: the matrix

    func testTheToolKilledAfterEachStep() throws {
        for step in 1...10 {
            let (pair, before) = try played(step)
            defer { pair.close() }
            pair.killTool()
            pair.tellEnds()
            XCTAssertEqual(pair.cleanerEnd.end, .closed, "step \(step)")
            pair.run()
            check(pair, before, "step \(step)")
            XCTAssertTrue(pair.isCleanerDead, "step \(step): it ends")
            pair.prosper.read()
            pair.prosper.read()
            XCTAssertTrue(pair.prosper.isEnded)
            XCTAssertEqual(pair.prosper.fate, .told(step >= 6 ? .allBack : .nothingToDo), "step \(step)")
            XCTAssertEqual(pair.endsOfTool, 0)
        }
    }

    func testTheCleanerKilledAfterEachStep() throws {
        for step in 1...10 {
            let (pair, before) = try played(step)
            defer { pair.close() }
            pair.killCleaner()
            pair.program.holds.remove(M.tool.port)   // of the write that is under way
            pair.tellEnds()
            XCTAssertThrowsError(try pair.tool.note([.step(thread: 2)]), "step \(step): nothing is armed any more")
            pair.run()
            check(pair, before, "step \(step)")
            XCTAssertEqual(pair.isToolDead, step > 1, "step \(step): it took back and ended")
        }
    }

    func testThePersonStopsAndTheLastWordArrives() throws {
        let (pair, before) = try played(9)
        defer { pair.close() }
        pair.tool.stop()
        pair.run()
        check(pair, before, "stopped")
        XCTAssertTrue(pair.isToolDead && pair.isCleanerDead)
        XCTAssertEqual(pair.endsOfTool + pair.endsOfCleaner, 0)
        pair.prosper.read()
        XCTAssertEqual(pair.prosper.fate, .told(.nothingToDo), "the tool had put all back")
        // `left` counts also when its sender is gone as it is read.
        let late = try WiredPair()
        defer { late.close() }
        late.open()
        late.tool.stop()
        late.cleanerEnd.read()
        late.toolEnd.read()   // "go ahead"; it takes back and says `leave`
        late.cleanerEnd.read()
        for _ in 0..<100 where late.cleaner?.isEnded != true {
            late.world.clock += 100
            late.cleanerEnd.tick()
        }
        XCTAssertEqual(late.cleaner?.isEnded, true)
        late.killCleaner()
        late.toolCalls.log = []
        late.pump()
        XCTAssertEqual(late.toolEnd.end, .closed)
        XCTAssertFalse(late.toolCalls.log.contains(.swapHandler), "it had left in order")
    }

    // MARK: what is wrong

    func testAWrongWordEndsTheToolOnce() throws {
        let take = try XCTUnwrap(MarkToolWord.take(MarkIdentity(pid: 7, version: 3)).frame), leave = try XCTUnwrap(MarkToolWord.leave.frame)
        var version = leave
        version[4] = 9
        let note = try XCTUnwrap(MarkToolWord.note(9, [.step(thread: 2)]).frame)
        for (what, bytes) in [("a second take", take), ("unknown", StageFrame.wrap([1, 99])), ("a length", StageFrame.wrap([1, 9, 0])), ("a version", version),
                              ("too long", MarkWire.bytes(UInt32.max)), ("a number nobody gave", try XCTUnwrap(MarkToolWord.done(77).frame)), ("our own word", try XCTUnwrap(MarkCleanerWord.ready.frame))] {
            let (pair, before) = try played(9)
            defer { pair.close() }
            pair.isToolHanging = true
            pair.raw(bytes + note, from: pair.toolPipe)
            pair.pump()
            XCTAssertEqual(pair.endsOfTool, 1, what)
            pair.raw(bytes, from: pair.toolPipe)
            pair.pump()
            pair.cleanerEnd.tick()
            XCTAssertEqual(pair.endsOfTool, 1, "\(what): told once")
            XCTAssertEqual(pair.program.bytes(at), M.brk, "\(what): nothing is written before its exit")
            XCTAssertFalse(try pair.said().contains(.noted(9)), what)
            pair.killTool()
            pair.tellEnds()
            pair.run()
            check(pair, before, what)
        }
    }

    func testAWrongWordEndsTheCleanerOnce() throws {
        for (what, bytes) in [("asked again", MarkWire.ask), ("unknown", StageFrame.wrap([1, 99])), ("a length", StageFrame.wrap([1, 33, 0])), ("a version", StageFrame.wrap([2, 33])),
                              ("a number nobody asked for", try XCTUnwrap(MarkCleanerWord.noted(77).frame)), ("our own word", try XCTUnwrap(MarkToolWord.leave.frame))] {
            let (pair, before) = try played(9)
            defer { pair.close() }
            pair.raw(bytes, from: pair.cleanerPipe)
            pair.toolEnd.read()
            XCTAssertEqual(pair.endsOfCleaner, 1, what)
            XCTAssertNotNil(pair.toolEnd.end, what)
            pair.run()
            check(pair, before, what)
            XCTAssertEqual(pair.endsOfCleaner, 1, what)
        }
    }

    /// The token is looked at again after each read.
    func testAStrangersBytesAreNotTaken() throws {
        for isTool in [true, false] {
            let isLater = WireCount()
            let other: (inout StagePeer) -> Void = { $0.token = {
                let token = PortKeeper.systemPeerToken($0)
                return isLater.now == 0 ? token : WirePeer.changed(token, value: 7)
            } }
            let pair = try isTool ? WiredPair(forTool: other) : WiredPair(forCleaner: other), before = MadeUpSnapshot(pair.world)
            defer { pair.close() }
            pair.open()
            isLater.now = 1
            if isTool {
                pair.raw(try XCTUnwrap(MarkCleanerWord.areYouThere(1).frame), from: pair.cleanerPipe)
                pair.toolEnd.read()
                XCTAssertEqual(pair.toolEnd.end, .broken)
                XCTAssertEqual(pair.endsOfCleaner, 1)
            } else {
                _ = try pair.tool.note([.step(thread: 1)])
                pair.cleanerEnd.read()
                XCTAssertEqual(pair.cleanerEnd.end, .broken)
                XCTAssertEqual(pair.endsOfTool, 1)
                XCTAssertEqual(pair.cleaner?.takeBack.journal.marks.count, 0, "nothing was noted")
                pair.killTool()
                pair.tellEnds()
            }
            pair.run()
            check(pair, before, "tool: \(isTool)")
        }
    }

    func testRefusalsStayWhatTheJournalSays() throws {
        func note(_ number: UInt32, _ mark: Mark) throws -> [UInt8] { try XCTUnwrap(MarkToolWord.note(number, [mark]).frame) }
        let pair = try WiredPair()
        defer { pair.close() }
        pair.start()
        pair.isToolHanging = true
        XCTAssertEqual(pair.toolPipe.receive(), .bytes(MarkWire.ask))
        pair.raw(try note(1, .step(thread: 1)), from: pair.toolPipe)
        pair.pump()
        XCTAssertEqual(try pair.said(), [.refused(1, .notReady)])
        XCTAssertTrue(pair.giver.give(to: try XCTUnwrap(WirePeer.right().prove(pair.toolPipe.fd))))
        pair.raw(try XCTUnwrap(MarkToolWord.take(MarkIdentity(pid: 7, version: 3)).frame), from: pair.toolPipe)
        pair.pump()
        XCTAssertEqual(try pair.said(), [.ready])
        pair.raw(try note(2, .code(at: at + 1, ours: M.brk)) + note(3, .step(thread: 99)) + note(4, .step(thread: 1)), from: pair.toolPipe)
        pair.pump()
        XCTAssertEqual(try pair.said(), [.refused(2, .notAligned), .refused(3, .noThread), .noted(4)])
        // One more than may be open.
        pair.raw(try (10...14).flatMap { try note($0, .code(at: at + UInt64($0) * 4, ours: M.brk)) }, from: pair.toolPipe)
        pair.pump()
        XCTAssertEqual(try pair.said(), [.noted(10), .noted(11), .noted(12), .noted(13), .refused(14, .tooManyOpen)])
        XCTAssertEqual(pair.endsOfTool, 0)
        XCTAssertNil(pair.cleanerEnd.end)
    }

    func testAPortOfAnotherProgramIsRefused() throws {
        let pair = try WiredPair()
        defer { pair.close() }
        pair.ports.owner = MarkIdentity(pid: 7, version: 4)
        pair.start()
        pair.pump()
        XCTAssertEqual(pair.ports.returned, [MadeUpPorts.control])
        XCTAssertTrue(pair.cleaner == nil)
        XCTAssertEqual(pair.endsOfCleaner, 1, "the tool ends it")
        XCTAssertEqual(pair.program.handler, .none)
        pair.prosper.read()
        XCTAssertEqual(pair.prosper.fate, .unknown)
    }

    /// The tool's own no. Without it the note would wait for an answer, and the clean-up process would count as dead.
    func testANoteThatDoesNotFitIsRefusedHere() throws {
        let pair = try WiredPair()
        defer { pair.close() }
        pair.open()
        let large = (0..<MarkLimits.mostCode / 4).flatMap { _ in M.brk }
        let number = try pair.tool.note([.code(at: M.page, ours: large), .code(at: M.second, ours: M.brk)])
        XCTAssertEqual(pair.toolEnd.nextTick, pair.world.clock)
        pair.toolEnd.tick()
        XCTAssertFalse(pair.tool.mayChange(number))
        XCTAssertEqual(pair.tool.journal.marks.count, 0)
        let next = try pair.tool.note([.code(at: M.page, ours: large)])
        pair.pump()
        XCTAssertTrue(pair.tool.mayChange(next), "a whole page goes")
        XCTAssertEqual(pair.endsOfCleaner, 0)
    }

    // MARK: slow and dead

    func testASlowOrDeadOtherSideAtEachStep() throws {
        // The clean-up process never asks, or only in part.
        for part in [[], Array(MarkWire.ask.prefix(3))] {
            let pair = try WiredPair()
            defer { pair.close() }
            XCTAssertTrue(pair.giver.lay() && pair.giver.started())
            if !part.isEmpty { pair.raw(part, from: pair.cleanerPipe) }
            pair.toolEnd.read()
            pair.world.clock += MarkWire.startTime - 1
            pair.toolEnd.tick()
            XCTAssertNil(pair.toolEnd.end)
            pair.world.clock += 1
            pair.toolEnd.tick()
            XCTAssertEqual(pair.toolEnd.end, .late)
            XCTAssertEqual(pair.endsOfCleaner, 1)
            XCTAssertEqual(pair.ports.dropped, [MadeUpPorts.service])
            XCTAssertNil(pair.toolEnd.nextTick)
        }
        // It ends before it asks, and right after it.
        for hasAsked in [false, true] {
            let pair = try WiredPair()
            defer { pair.close() }
            XCTAssertTrue(pair.giver.lay() && pair.giver.started())
            if hasAsked { pair.cleanerEnd.begin() }
            pair.killCleaner()
            pair.pump()
            XCTAssertEqual(pair.toolEnd.end, .closed)
            XCTAssertEqual(pair.ports.given, [])
            XCTAssertEqual(pair.endsOfCleaner, 0)
        }
        // The tool never says its first word. It is not ended for it.
        do {
            let pair = try WiredPair()
            defer { pair.close() }
            pair.start()
            XCTAssertEqual(pair.cleanerEnd.nextTick, pair.world.clock + MarkWire.startTime)
            pair.world.clock += MarkWire.startTime
            pair.cleanerEnd.tick()
            XCTAssertEqual(pair.cleanerEnd.end, .late)
            XCTAssertEqual(pair.endsOfTool, 0)
            XCTAssertNil(pair.cleanerEnd.nextTick)
            pair.prosper.read()
            XCTAssertEqual(pair.prosper.fate, .told(.nothingToDo))
        }
        // "Noted" does not come within the time of MarkLimits.
        do {
            let pair = try WiredPair(), before = MadeUpSnapshot(pair.world)
            defer { pair.close() }
            pair.open()
            _ = try pair.tool.note([.step(thread: 1)])
            pair.world.clock += MarkLimits.noteTime - 1
            pair.toolEnd.tick()
            XCTAssertEqual(pair.endsOfCleaner, 0)
            pair.world.clock += 1
            pair.toolEnd.tick()
            XCTAssertEqual(pair.endsOfCleaner, 1)
            XCTAssertEqual(pair.toolEnd.end, .broken)
            pair.run()
            check(pair, before, "no answer")
        }
        // A part of a frame, and no more.
        for isTool in [true, false] {
            let (pair, before) = try played(9)
            defer { pair.close() }
            let frame = try XCTUnwrap(isTool ? MarkCleanerWord.newThread(9).frame : MarkToolWord.yours(thread: 9).frame)
            pair.raw(Array(frame.dropLast()), from: isTool ? pair.cleanerPipe : pair.toolPipe)
            if isTool { pair.toolEnd.read() } else { pair.cleanerEnd.read() }
            XCTAssertTrue(pair.toolEnd.end == nil && pair.cleanerEnd.end == nil)
            pair.world.clock += MarkWire.frameTime
            if isTool { pair.toolEnd.tick() } else { pair.cleanerEnd.tick() }
            XCTAssertEqual(isTool ? pair.toolEnd.end : pair.cleanerEnd.end, .broken)
            XCTAssertEqual(isTool ? pair.endsOfCleaner : pair.endsOfTool, 1)
            if !isTool {
                pair.killTool()
                pair.tellEnds()
            }
            pair.run()
            check(pair, before, "half a frame, tool: \(isTool)")
        }
    }

    /// The tool lives and reads nothing: a word waits a moment for room, and then that is the pipe's end.
    func testAToolThatReadsNothingIsEndedAMomentLater() throws {
        let (pair, before) = try played(9)
        defer { pair.close() }
        pair.isToolHanging = true
        let chunk = [UInt8](repeating: 0, count: 4096)
        while Darwin.send(pair.cleanerPipe.fd, chunk, chunk.count, 0) > 0 {}
        while Darwin.send(pair.cleanerPipe.fd, chunk, 1, 0) > 0 {}
        XCTAssertFalse(pair.cleanerEnd.send(.goAhead))
        XCTAssertEqual(pair.cleanerEnd.nextTick, pair.world.clock)
        pair.cleanerEnd.tick()
        XCTAssertEqual(pair.cleanerEnd.end, .stuck)
        XCTAssertEqual(pair.endsOfTool, 0)
        pair.run(MarkLimits.exitTime)
        XCTAssertEqual(pair.endsOfTool, 1)
        XCTAssertEqual(pair.program.bytes(at), M.brk, "nothing is written before its exit")
        pair.killTool()
        pair.tellEnds()
        pair.run()
        check(pair, before, "stuck")
    }

    /// D4: the tool is killed while the clean-up process writes, and Prosper is dead when the byte is written.
    func testTheToolDiesWhileTheCleanerWritesAndProsperIsDead() throws {
        let ends = try XCTUnwrap(MarkFate.pipe()), fate = try XCTUnwrap(MarkFateWriter(owning: ends.cleaner))
        close(ends.prosper)
        XCTAssertFalse(fate.tell(.allBack))
        let (pair, before) = try played(4)
        defer { pair.close() }
        pair.killTool()
        XCTAssertFalse(pair.cleanerEnd.send(.noted(1)), "before it has heard of the end")
        XCTAssertEqual(pair.cleanerEnd.nextTick, pair.world.clock)
        pair.cleanerEnd.tick()
        XCTAssertEqual(pair.cleanerEnd.end, .closed)
        pair.tellEnds()
        pair.run()
        check(pair, before, "killed while it writes")
        XCTAssertTrue(pair.isCleanerDead)
    }

    func testDamagedStreamsOverThePipeEndInOrder() throws {
        var dice = MadeUpDice(state: 34_160)
        for round in 0..<200 {
            let pair = try WiredPair(), before = MadeUpSnapshot(pair.world)
            defer { pair.close() }
            pair.open()
            pair.isToolHanging = true
            var stream = try [MarkToolWord.note(1, [.step(thread: 1)]), .done(1), .gone(1), .alive(1), .takingBack, .leave].shuffled(using: &dice).flatMap { try XCTUnwrap($0.frame) }
            for _ in 0..<2 { stream[Int.random(in: 0..<stream.count, using: &dice)] = UInt8.random(in: 0...255, using: &dice) }
            pair.raw(stream, from: pair.toolPipe)
            pair.run(20_000)
            pair.killTool()
            pair.tellEnds()
            pair.run()
            check(pair, before, "round \(round)")
            XCTAssertTrue(pair.isCleanerDead, "round \(round)")
        }
    }

    /// `turn` is what the programs call: it wakes by the pipe, not by the time it may wait.
    func testATurnWakesByThePipeAndIsNoLongerThanTheNextTick() throws {
        let pair = try WiredPair()
        defer { pair.close() }
        pair.start()
        pair.toolEnd.turn(within: 60_000)
        XCTAssertEqual(pair.tool.phase, .taking(until: pair.world.clock + MarkLimits.noteTime))
        pair.cleanerEnd.turn(within: 60_000)
        pair.toolEnd.turn(within: 60_000)
        XCTAssertEqual(pair.tool.phase, .ready)
        XCTAssertNil(pair.cleanerEnd.nextTick, "no time runs without a line")
        XCTAssertNil(pair.toolEnd.nextTick)
    }
}
