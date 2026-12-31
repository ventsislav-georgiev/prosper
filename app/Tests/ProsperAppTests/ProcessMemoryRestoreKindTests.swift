import Foundation
@testable import ProcessMemoryRestore
import XCTest

/// #3408: whose a place is, what is noted, and what is refused. All over a made-up program.
final class ProcessMemoryRestoreKindTests: XCTestCase {
    private typealias M = MadeUp
    private let world = MadeUpWorld()
    private lazy var calls = MadeUpCalls(world, world.target, M.cleaner.port)
    private var program: MadeUpProgram { world.target }
    private let at = MadeUp.page + 0x100

    private func part(_ mark: Mark) throws -> MarkPart {
        var journal = MarkJournal()
        try journal.note(1, [mark], on: calls)
        return try XCTUnwrap(journal.marks.first?.parts.first)
    }

    private func putBack(_ part: inout MarkPart) throws -> MarkOutcome {
        program.holds = [calls.port]
        return try part.putBack(on: calls)
    }

    // MARK: kinds and owners

    func testCodeIsOldOursPartlyOrForeign() throws {
        let old = program.bytes(at, 8), ours = M.brk + M.brk
        let noted = try part(.code(at: at, ours: ours))
        XCTAssertEqual(noted.old, .bytes(old))
        let rows: [([UInt8], MarkOwner, [UInt8], MarkOutcome)] = [
            (old, .old, old, .wasOld), (ours, .ours, old, .back), (M.brk + old[4...], .partly, old, .back), (old[..<4] + M.brk, .partly, old, .back),
            ([1, 2, 3, 4, 5, 6, 7, 8], .foreign, [1, 2, 3, 4, 5, 6, 7, 8], .foreign),
            // Somebody wrote over half of ours: the other half goes back, theirs stays.
            (M.brk + [5, 6, 7, 8], .partly, old[..<4] + [5, 6, 7, 8], .foreign),
            // Half an instruction is not ours.
            (Array(M.brk[..<2]) + [9, 9] + old[4...], .foreign, Array(M.brk[..<2]) + [9, 9] + old[4...], .foreign),
        ]
        for (now, owner, after, outcome) in rows {
            var part = noted
            program.set(now, at)
            XCTAssertEqual(try part.owner(on: calls), owner, "\(now)")
            XCTAssertEqual(try putBack(&part), outcome, "\(now)")
            XCTAssertEqual(program.bytes(at, 8), after, "\(now)")
            XCTAssertEqual(program.pages[M.page]?.protection, 5, "\(now)")
        }
    }

    /// Killed between "writable" and "runnable": the page is ours. Once "done" was said, a writable page is the program's own.
    func testAPageThatWasLeftOpenIsClosedAndOnlyThen() throws {
        for (bytes, outcome) in [(program.bytes(at), MarkOutcome.back), (M.brk, .back), ([1, 2, 3, 4], .foreign)] {
            program.pages[M.page]?.protection = 5
            program.set(Array(MadeUpProgram.code[0x100..<0x104]), at)
            var part = try part(.code(at: at, ours: M.brk))
            program.pages[M.page]?.protection = MarkProtection.writing
            program.set(bytes, at)
            XCTAssertNotEqual(try part.owner(on: calls), .old)
            XCTAssertEqual(try putBack(&part), outcome)
            XCTAssertEqual(program.pages[M.page]?.protection, 5)
        }
        program.set(Array(MadeUpProgram.code[0x100..<0x104]), at)
        var journal = MarkJournal()
        try journal.note(1, [.code(at: at, ours: M.brk)], on: calls)
        XCTAssertTrue(journal.done(1, on: calls))
        for protection: Int32 in [MarkProtection.writing, 7, 1] {
            var part = try XCTUnwrap(journal.marks.first?.parts.first)
            program.set(M.brk, at)
            program.pages[M.page]?.protection = protection
            XCTAssertEqual(try putBack(&part), .back)
            XCTAssertEqual(program.pages[M.page]?.protection, protection, "the program's own")
        }
    }

    /// #3439: the program made the second address while ours lay there. Also a page that a cut write left open, and a second
    /// try after a write that failed.
    func testASecondAddressMadeAfterTheMarkGetsTheOldBytesToo() throws {
        let old = program.bytes(at)
        for (protection, failsOnce) in [(Int32(5), false), (5, true), (MarkProtection.writing, false), (MarkProtection.writing, true)] {
            program.cut(M.page)
            var part = try part(.code(at: at, ours: M.brk))
            program.set(M.brk, at)
            program.pages[M.page]?.protection = protection
            program.makeTwin()
            if failsOnce {
                calls.fault = { $0 == .write ? .refused(5) : nil }
                XCTAssertThrowsError(try putBack(&part))
                calls.fault = { _ in nil }
                XCTAssertEqual(program.pages[M.page]?.protection, 5, "closed meanwhile")
            }
            XCTAssertEqual(try putBack(&part), .back)
            XCTAssertEqual([at, at - M.page + M.second].map { program.bytes($0) }, [old, old], "\(protection) \(failsOnce)")
            XCTAssertEqual(program.pages[M.page]?.protection, 5)
            XCTAssertEqual(program.twins, [M.page, M.second], "still one page")
        }
    }

    /// #3439: then the second address keeps ours, and no try after that one may call the place back.
    func testAPageThatOpensOnlyAsACopyIsNeverCalledBack() throws {
        let old = program.bytes(at)
        for failing in [nil, MadeUpCalls.Call.write, .flush] {
            var part = try part(.code(at: at, ours: M.brk))
            program.set(M.brk, at)
            program.makeTwin()
            program.refusesBoth = true
            if let failing {
                calls.fault = { $0 == failing ? .refused(5) : nil }
                XCTAssertThrowsError(try putBack(&part))
                calls.fault = { _ in nil }
            }
            XCTAssertEqual(try putBack(&part), .foreign, "\(String(describing: failing))")
            XCTAssertEqual([at, at - M.page + M.second].map { program.bytes($0) }, [old, M.brk])
            XCTAssertEqual(program.pages[M.page]?.protection, 5)
        }
        // With one address a refusal is an error as before, and the next try may succeed.
        var part = try part(.code(at: at, ours: M.brk)), asked = 0
        program.set(M.brk, at)
        calls.before = { if $0 == .setProtection { asked += 1 } }
        calls.fault = { $0 == .setProtection && asked == 1 ? .refused(5) : nil }
        XCTAssertThrowsError(try putBack(&part))
        XCTAssertEqual(try putBack(&part), .back)
    }

    /// #3439: both lie at the lost second address, though only the first one that goes back finds the page there.
    func testEachMarkInAPageThatWasCutApartIsCounted() throws {
        for refuses in [false, true] {
            program.cut(M.page)
            let takeBack = MarkTakeBack(target: calls)
            try takeBack.journal.note(1, [.code(at: at, ours: M.brk)], on: calls)
            try takeBack.journal.note(2, [.code(at: at + 8, ours: M.brk)], on: calls)
            program.set(M.brk, at)
            program.set(M.brk, at + 8)
            program.makeTwin()
            program.refusesBoth = refuses
            takeBack.start()
            XCTAssertEqual([takeBack.report.back, takeBack.report.foreign, takeBack.report.left], refuses ? [0, 2, 0] : [2, 0, 0])
            XCTAssertEqual(takeBack.report.code, refuses ? .someForeign : .allBack)
        }
        XCTAssertEqual(calls.slips, [])
    }

    /// #3439: a page that was made to run and not to be written is opened again when it goes back.
    func testAPageMarkIsTakenBackAtBothAddresses() throws {
        for refuses in [false, true] {
            program.pages[M.page]?.protection = 3
            var part = try part(.protection(page: M.page, ours: 5))
            program.pages[M.page]?.protection = 5
            program.makeTwin()
            program.refusesBoth = refuses
            XCTAssertEqual(try putBack(&part), refuses ? .foreign : .back)
            XCTAssertEqual(program.pages[M.page]?.protection, 3)
            XCTAssertEqual(program.twins.isEmpty, refuses)
            XCTAssertEqual(try putBack(&part), refuses ? .foreign : .wasOld, "asked again")
        }
    }

    /// The old bytes may lie there and not be what runs.
    func testAWriteThatWasCutEmptiesTheInstructionCache() throws {
        var part = try part(.code(at: at, ours: M.brk))
        calls.log = []
        XCTAssertEqual(try putBack(&part), .wasOld)
        XCTAssertEqual(calls.log.count { $0 == .flush }, 1)
        XCTAssertFalse(calls.log.contains(.write))
    }

    func testAPageIsOldOursOrForeign() throws {
        let noted = try part(.protection(page: M.data, ours: 1))
        for (now, owner, after) in [(Int32(3), MarkOwner.old, Int32(3)), (1, .ours, 3), (7, .foreign, 7), (0, .foreign, 0)] {
            var part = noted
            program.pages[M.data]?.protection = now
            XCTAssertEqual(try part.owner(on: calls), owner)
            _ = try putBack(&part)
            XCTAssertEqual(program.pages[M.data]?.protection, after)
        }
        XCTAssertEqual(program.pages[M.second]?.protection, 5, "never the region")
    }

    func testASlotIsOldOursPartlyOrForeignAndTheOthersStay() throws {
        let cut = MarkSlot(address: M.slot.address, control: 0), theirs = MarkSlot(address: M.slot.address, control: 0x3E5)
        let own = try part(.register(thread: 1, slot: M.watch, ours: M.slot)), born = try part(.newThreads(slot: M.watch, ours: M.slot))
        for (now, owner, after) in [(MarkSlot.off, MarkOwner.old, MarkSlot.off), (M.slot, .ours, .off), (cut, .partly, .off), (M.foreignSlot, .foreign, M.foreignSlot),
                                    (theirs, .foreign, theirs)] {
            for var part in [own, born] {
                var registers = program.unborn
                registers[M.watch] = now
                registers[MarkSlotPlace(.watch, 1)] = M.foreignSlot
                registers.isStepping = true
                program.threads[1]?.registers = registers
                program.unborn = registers
                XCTAssertEqual(try part.owner(on: calls), owner)
                _ = try putBack(&part)
                registers[M.watch] = after
                XCTAssertEqual(part.place.thread == nil ? program.unborn : program.threads[1]?.registers, registers)
            }
        }
    }

    /// Who set the bit cannot be told: on is ours, as it was off before.
    func testTheStepBitIsOldOrOurs() throws {
        var part = try part(.step(thread: 1))
        XCTAssertEqual(try part.owner(on: calls), .old)
        program.threads[1]?.registers.isStepping = true
        XCTAssertEqual(try part.owner(on: calls), .ours)
        XCTAssertEqual(try putBack(&part), .back)
        XCTAssertEqual(program.threads[1]?.registers, program.unborn)
    }

    func testAHandlerIsOldOursPartlyDeadOrForeign() throws {
        program.threads[1]?.handler = MarkHandler(port: 5, kinds: 64)
        let old = MarkHandler(port: 5, kinds: 64), known = try part(.threadHandler(thread: 1, ours: M.tool)), unknown = try part(.threadHandler(thread: 1, ours: nil))
        let partly = MarkHandler(port: M.tool.port, kinds: 1), dead = MarkHandler(port: .max)
        let rows: [(MarkPart, MarkHandler, MarkOwner, MarkHandler)] = [
            (known, old, .old, old), (known, M.tool, .ours, old), (known, partly, .partly, old), (known, M.other, .foreign, M.other), (known, dead, .ours, old),
            (unknown, old, .old, old), (unknown, M.tool, .foreign, M.tool), (unknown, dead, .ours, old),
        ]
        for (noted, now, owner, after) in rows {
            var part = noted
            program.threads[1]?.handler = now
            XCTAssertEqual(try part.owner(on: calls), owner)
            _ = try putBack(&part)
            XCTAssertEqual(program.threads[1]?.handler, after)
        }
    }

    /// Another debugger comes between the look and the swap, once more while its handler goes back, and with an error there.
    func testAHandlerThatComesBetweenGoesBackAtOnce() throws {
        var journal = MarkJournal()
        try journal.takeTaskHandler(M.cleaner, on: calls)
        let noted = try XCTUnwrap(journal.changes.first?.parts.first)
        for failsOnce in [false, true] {
            var part = noted, swaps = 0
            program.handler = M.cleaner
            // The swap of the made-up program reads what is there first: the other one comes just before that.
            var looks = 0
            calls.before = { [program] call in
                if call == .handler {
                    looks += 1
                    if looks == 2 { program.handler = M.other }
                }
                if call == .swapHandler { swaps += 1 }
            }
            calls.fault = { failsOnce && $0 == .swapHandler && swaps == 2 ? .refused(5) : nil }
            if failsOnce {
                XCTAssertThrowsError(try putBack(&part))
                calls.fault = { _ in nil }
                XCTAssertEqual(try putBack(&part), .back)
            } else {
                XCTAssertEqual(try putBack(&part), .foreign)
            }
            XCTAssertEqual(program.handler, M.other)
            calls.before = { _ in }
        }
    }

    // MARK: the journal

    func testDoneReadsTheThreadsPortAndGoneLooksItself() throws {
        var journal = MarkJournal()
        try journal.note(1, [.threadHandler(thread: 1, ours: nil), .register(thread: 1, slot: M.watch, ours: M.slot)], on: calls)
        program.threads[1]?.handler = M.tool
        XCTAssertTrue(journal.done(1, on: calls))
        XCTAssertEqual(journal.marks.first?.parts.first?.ours, .handler(M.tool))
        XCTAssertFalse(journal.done(2, on: calls))
        XCTAssertFalse(journal.done(MarkJournal.taskNumber, on: calls))
        XCTAssertEqual(journal.gone(1, on: calls), .stillThere)
        program.threads[1]?.handler = .none
        calls.fault = { $0 == .registers ? .refused(5) : nil }
        XCTAssertEqual(journal.gone(1, on: calls), .stillThere, "it could not look")
        calls.fault = { _ in nil }
        XCTAssertEqual(journal.gone(1, on: calls), .dropped)
        XCTAssertEqual(journal.gone(1, on: calls), .unknown)
        XCTAssertEqual(journal.marks, [])
    }

    func testGoneWaitsForAThreadThatWasBornWithOurs() throws {
        var journal = MarkJournal()
        try journal.note(1, [.newThreads(slot: M.watch, ours: M.slot)], on: calls)
        program.unborn[M.watch] = M.slot
        program.born(3)
        program.unborn[M.watch] = .off
        XCTAssertEqual(journal.gone(1, on: calls), .stillThere)
        program.threads[3]?.registers[M.watch] = .off
        XCTAssertEqual(journal.gone(1, on: calls), .dropped)
    }

    /// Its slot holds ours already when it is noted. Ours must not become its old state.
    func testAThreadBornWithOursIsNotedWithTheStateFromBefore() throws {
        var journal = MarkJournal()
        try journal.note(1, [.newThreads(slot: M.watch, ours: M.slot)], on: calls)
        program.unborn[M.watch] = M.slot
        program.born(3)
        try journal.note(2, [.register(thread: 3, slot: M.watch, ours: M.slot)], on: calls)
        XCTAssertEqual(journal.marks.last?.parts.first?.old, .slot(.off))
    }

    func testSeveralPlacesAreNotedAllOrNone() throws {
        var journal = MarkJournal()
        let good = Mark.code(at: at, ours: M.brk)
        XCTAssertThrowsError(try journal.note(1, [good, .code(at: M.data, ours: M.brk)], on: calls)) { XCTAssertEqual($0 as? MarkRefusal, .notRunnable) }
        XCTAssertEqual(journal.marks, [])
        try journal.note(1, [good, .code(at: at + 4, ours: M.brk)], on: calls)
        XCTAssertEqual(journal.marks.map(\.parts.count), [2])
        program.set(M.brk, at)
        XCTAssertEqual(journal.gone(1, on: calls), .stillThere, "all of it or nothing")
    }

    // MARK: refusals

    private func refusal(_ marks: [Mark], number: UInt32 = 9, _ prepare: (inout MarkJournal) throws -> Void = { _ in }) throws -> MarkRefusal? {
        var journal = MarkJournal()
        try prepare(&journal)
        let before = journal.changes
        do throws(MarkRefusal) { try journal.note(number, marks, on: calls) } catch {
            XCTAssertEqual(journal.changes, before)
            return error
        }
        return nil
    }

    func testEachRefusal() throws {
        let code = Mark.code(at: at, ours: M.brk), slot = Mark.register(thread: 1, slot: M.watch, ours: M.slot)
        XCTAssertNil(try refusal([code]))
        XCTAssertEqual(try refusal([code], number: 0), .badNumber)
        XCTAssertEqual(try refusal([code], number: 1) { try $0.note(1, [slot], on: self.calls) }, .badNumber)
        XCTAssertEqual(try refusal([]), .nothingToChange)
        XCTAssertEqual(try refusal([.code(at: at, ours: [])]), .nothingToChange)
        XCTAssertEqual(try refusal([.code(at: at, ours: program.bytes(at))]), .nothingToChange)
        XCTAssertEqual(try refusal([.code(at: at + 2, ours: M.brk)]), .notAligned)
        XCTAssertEqual(try refusal([.code(at: at, ours: [1, 2, 3])]), .notAligned)
        XCTAssertEqual(try refusal([.protection(page: M.data + 4, ours: 1)]), .notAligned)
        XCTAssertEqual(try refusal([.code(at: M.page, ours: Array(repeating: 1, count: MarkLimits.mostCode + 4))]), .tooLong)
        XCTAssertNil(try refusal([.code(at: M.page, ours: Array(repeating: 1, count: MarkLimits.mostCode))]))
        XCTAssertEqual(try refusal([.code(at: M.data - 4, ours: M.brk + M.brk)]), .crossesPage)
        XCTAssertEqual(try refusal([.code(at: .max - 3, ours: M.brk)]), .crossesPage)
        XCTAssertEqual(try refusal([.code(at: M.data, ours: M.brk)]), .notRunnable)
        XCTAssertEqual(try refusal([.code(at: M.library, ours: M.brk)]), .sharedLibrary)
        XCTAssertEqual(try refusal([.protection(page: M.library, ours: 1)]), .sharedLibrary)
        XCTAssertEqual(try refusal([.protection(page: M.data, ours: 8)]), .badProtection)
        XCTAssertEqual(try refusal([.protection(page: M.data, ours: 3)]), .nothingToChange)
        XCTAssertEqual(try refusal([.register(thread: 1, slot: MarkSlotPlace(.watch, 4), ours: M.slot)]), .noSuchSlot)
        XCTAssertEqual(try refusal([.newThreads(slot: MarkSlotPlace(.stop, -1), ours: M.slot)]), .noSuchSlot)
        XCTAssertEqual(try refusal([.register(thread: 8, slot: M.watch, ours: M.slot)]), .noThread)
        XCTAssertEqual(try refusal([.step(thread: 8)]), .noThread)
        XCTAssertEqual(try refusal([.code(at: 0, ours: M.brk)]), .failed(.nothingThere))
        program.set(M.brk, at + 4)
        XCTAssertEqual(try refusal([.code(at: at, ours: Array(repeating: 1, count: 8))]), .breakpointThere)
        // Any number a `brk` may carry.
        program.set([0x20, 0x00, 0x3E, 0xD4], at + 4)
        XCTAssertEqual(try refusal([.code(at: at + 4, ours: M.brk)]), .breakpointThere)
        program.threads[2]?.registers[M.watch] = M.foreignSlot
        XCTAssertEqual(try refusal([slot]), .slotInUse, "in another thread")
        XCTAssertEqual(try refusal([.newThreads(slot: M.watch, ours: M.slot)]), .slotInUse)
        program.threads[1]?.registers.isStepping = true
        XCTAssertEqual(try refusal([.step(thread: 1)]), .slotInUse)
        program.isGone = true
        XCTAssertEqual(try refusal([code]), .failed(.gone))
    }

    /// #3432
    func testAPageThatWouldBecomeWritableAndCodeAtTwoAddressesAreRefused() throws {
        for ours in [Int32(2), 3, 7] { XCTAssertEqual(try refusal([.protection(page: M.page, ours: ours)]), .addsWriting, "\(ours)") }
        for ours in [Int32(0), 1, 4] { XCTAssertNil(try refusal([.protection(page: M.page, ours: ours)]), "\(ours)") }
        for ours in [Int32(0), 2, 7] { XCTAssertNil(try refusal([.protection(page: M.data, ours: ours)]), "it can be written already: \(ours)") }
        XCTAssertNil(try refusal([.code(at: M.second, ours: M.brk)]))
        for page in [M.second, M.data, M.library] { program.pages[page]?.hasSecondAddress = true }
        XCTAssertEqual(try refusal([.code(at: M.second, ours: M.brk)]), .twoAddresses)
        XCTAssertEqual(try refusal([.code(at: M.data, ours: M.brk)]), .notRunnable)
        XCTAssertEqual(try refusal([.code(at: M.library, ours: M.brk)]), .sharedLibrary)
        XCTAssertNil(try refusal([.protection(page: M.data, ours: 1)]))
        XCTAssertEqual(MarkRefusal.twoAddresses.words?.contains("hardware stop"), true)
        XCTAssertEqual(MarkRefusal.addsWriting.words?.contains("file"), true)
        XCTAssertNil(MarkRefusal.notRunnable.words)
    }

    func testAnOverlapIsRefusedUntilTheFirstIsGone() throws {
        let first: [Mark] = [.code(at: at, ours: M.brk + M.brk), .register(thread: 1, slot: M.watch, ours: M.slot), .step(thread: 1), .threadHandler(thread: 1, ours: nil),
                             .newThreads(slot: M.watch, ours: M.slot), .protection(page: M.data, ours: 1)]
        for second: Mark in first + [.code(at: at + 4, ours: M.brk), .protection(page: M.page, ours: 1)] {
            XCTAssertEqual(try refusal([second]) { try $0.note(1, first, on: self.calls) }, .overlaps, "\(second)")
        }
        XCTAssertEqual(try refusal([first[0], first[0]]), .overlaps, "within one change")
        XCTAssertNil(try refusal([.code(at: at + 8, ours: M.brk), .code(at: at - 4, ours: M.brk)]) { try $0.note(1, first, on: self.calls) })
        XCTAssertNil(try refusal([first[0]]) {
            try $0.note(1, first, on: self.calls)
            XCTAssertEqual($0.gone(1, on: self.calls), .dropped)
        })
    }

    func testTheLimits() throws {
        let many = (0..<MarkLimits.mostLines).map { Mark.code(at: M.page + UInt64($0 * 4), ours: M.brk) }
        XCTAssertEqual(try refusal(many + [.step(thread: 1)]), .tooManyLines)
        XCTAssertEqual(try refusal([.step(thread: 1), .step(thread: 2)]) { try $0.note(1, Array(many[..<200]), on: self.calls) }, nil)
        for id in 3...UInt64(MarkLimits.mostThreads) { program.born(id) }
        XCTAssertNil(try refusal([.step(thread: 1)]))
        program.born(UInt64(MarkLimits.mostThreads) + 1)
        XCTAssertEqual(try refusal([.step(thread: 1)]), .tooManyThreads)
        // Whole pages: old and new bytes count, 512 of them are 16 MB.
        let whole = [UInt8](repeating: 1, count: MarkLimits.mostCode), pages = MarkLimits.mostBytes / (2 * MarkLimits.mostCode)
        for index in 0...UInt64(pages) { program.pages[0x2_0000_0000 + index * MarkLimits.page] = .init(bytes: MadeUpProgram.code, protection: 5) }
        let all = (0...UInt64(pages)).map { Mark.code(at: 0x2_0000_0000 + $0 * MarkLimits.page, ours: whole) }
        XCTAssertNil(try refusal(Array(all.dropLast())))
        XCTAssertEqual(try refusal(all), .tooManyBytes)
    }
}
