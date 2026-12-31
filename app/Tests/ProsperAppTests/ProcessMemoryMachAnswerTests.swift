import Darwin
import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3052: answers of the kernel that the practice program does not bring about, made up. No process is touched.
final class ProcessMemoryMachAnswerTests: XCTestCase {
    private static let one = TargetIdentity(pid: 4711, version: 1)

    /// Calls that reach nothing; `isGone` is asked by the identity call.
    private func calls(_ isGone: Shared<Bool> = Shared(false)) -> MachCalls {
        var calls = MachCalls()
        let one = Self.one
        calls.identity = { _ in isGone.value ? nil : one }
        calls.pageSize = { _ in 0x4000 }
        calls.region = { _, _, _ in (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
        calls.read = { _, _, _ in (KERN_INVALID_ADDRESS, 0) }
        calls.write = { _, _, _ in KERN_INVALID_ADDRESS }
        calls.hold = { _ in (KERN_FAILURE, 0) }
        calls.letGo = { _ in }
        return calls
    }

    private func reader(_ calls: MachCalls, _ filter: RegionFilter = RegionFilter()) throws -> MachReader {
        try MachReader(port: 0, expecting: Self.one, filter: filter, calls: calls)
    }

    private func fault(_ body: () throws -> Void) -> ReadFault? {
        do { try body(); return nil } catch { return error as? ReadFault }
    }

    // MARK: the walk

    func testARegionThatGrowsDuringTheWalkIsNotGivenTwice() throws {
        var calls = calls()
        calls.region = { _, address, _ in
            switch address {
            case 0: (KERN_SUCCESS, MapEntry(start: 0x4000, size: 0x4000))
            // Joined with the one before meanwhile.
            case 0x8000: (KERN_SUCCESS, MapEntry(start: 0x4000, size: 0xC000))
            // The next ones are gone; the walk goes on behind them.
            case 0x10000: (KERN_SUCCESS, MapEntry(start: 0x40000, size: 0x4000, protection: VM_PROT_READ))
            case 0x44000: (KERN_SUCCESS, MapEntry(start: .max - 0x3FFF, size: 0x8000))
            default: (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0))
            }
        }
        let map = try reader(calls).map()
        XCTAssertEqual(map.regions.map(\.memory), [MemoryRegion(start: 0x4000, size: 0x4000),
                                                   MemoryRegion(start: 0x8000, size: 0x8000),
                                                   MemoryRegion(start: .max - 0x3FFF, size: 0x3FFF)])
        XCTAssertTrue(map.isWhole)
    }

    func testAWalkThatLeadsNowhereEndsAndSaysSo() throws {
        var calls = calls()
        let steps = Shared(0)
        calls.region = { _, _, _ in
            steps.change { $0 += 1 }
            return (KERN_SUCCESS, MapEntry(start: 0x4000, size: 0x4000))
        }
        var map = try reader(calls).map()
        XCTAssertEqual([map.regions.count, steps.value], [1, 2], "the same entry again")
        XCTAssertFalse(map.isWhole)

        calls.region = { _, address, _ in (KERN_SUCCESS, MapEntry(start: address, size: 0x4000)) }
        map = try reader(calls).map(steps: 100)
        XCTAssertEqual(map.regions.count, 100)
        XCTAssertFalse(map.isWhole, "cut at the limit")

        // Maps inside maps without an end.
        calls.region = { _, address, depth in
            (KERN_SUCCESS, MapEntry(start: address, size: 0x4000, isSubmap: true, depth: depth))
        }
        var filter = RegionFilter()
        filter.sharedCache = true
        map = try reader(calls, filter).map(steps: 100)
        XCTAssertTrue(map.regions.isEmpty && !map.isWhole)
    }

    func testTheFilterLeavesOutSharedMemoryAndTheLibrariesOfTheSystem() throws {
        let entries = [MapEntry(start: 0, size: 1), MapEntry(start: 0, size: 1, share: SM_COW),
                       MapEntry(start: 0, size: 1, share: SM_TRUESHARED), MapEntry(start: 0, size: 1, share: SM_SHARED),
                       MapEntry(start: 0, size: 1, tag: UInt32(VM_MEMORY_UNSHARED_PMAP)),
                       MapEntry(start: 0, size: 1, protection: VM_PROT_READ), MapEntry(start: 0, size: 1, protection: VM_PROT_WRITE)]
        var filter = RegionFilter()
        XCTAssertEqual(entries.map(filter.takes), [true, true, false, false, false, false, false])
        filter.privateOnly = false
        XCTAssertEqual(entries.map(filter.takes), [true, true, true, true, false, false, false])
        filter.sharedCache = true
        filter.writable = .either
        XCTAssertEqual(entries.map(filter.takes), [true, true, true, true, true, true, false])
    }

    /// #3053: MachWriter asks this while it holds the program, so it must end whatever the kernel says.
    func testAnEntryThatIsAlwaysAMapInAMapEndsAtTheDeepest() throws {
        for depth in [UInt32(0), 99] {
            let asked = Shared<[UInt32]>([])
            var calls = calls()
            calls.region = { _, address, wanted in
                asked.change { $0.append(wanted) }
                return (KERN_SUCCESS, MapEntry(start: address, size: 0x4000, isSubmap: true, depth: depth))
            }
            let answer = try MachTask.take(0, expecting: Self.one, calls: calls).entry(at: 0x4000)
            XCTAssertTrue(answer.1.isSubmap)
            XCTAssertEqual(asked.value, Array(0...MachTask.deepest), "one answer for each depth, whatever depth it says")
        }
        var calls = calls()
        calls.region = { _, address, wanted in (KERN_SUCCESS, MapEntry(start: address, size: 1, isSubmap: wanted < 2, depth: wanted)) }
        XCTAssertEqual(try MachTask.take(0, expecting: Self.one, calls: calls).entry(at: 1).1.depth, 2, "no deeper than it must")
    }

    // MARK: failures

    func testAFailedCallIsGoneOnlyWhenTheProgramIs() throws {
        let isGone = Shared(false)
        var calls = calls(isGone)
        let known = try reader(calls)
        XCTAssertEqual(fault { _ = try known.bytes(0x4000, 4) }, .unreadable)
        XCTAssertEqual(try known.map(), MachMap(regions: [], isWhole: true))
        calls.region = { _, _, _ in (KERN_FAILURE, MapEntry(start: 0, size: 0)) }
        let broken = try reader(calls)
        XCTAssertEqual(fault { _ = try broken.map() }, .unreadable)
        isGone.value = true
        XCTAssertEqual(fault { _ = try known.bytes(0x4000, 4) }, .targetGone)
        // The end of the map is answered in the same words as an ended program.
        XCTAssertEqual(fault { _ = try known.map() }, .targetGone)
        XCTAssertEqual(fault { _ = try broken.map() }, .targetGone)
    }

    func testAShortReadSaysHowMuchCame() throws {
        var calls = calls()
        let count = Shared<UInt64>(3)
        calls.read = { _, _, buffer in
            memset(buffer.baseAddress!, 7, buffer.count)
            return (KERN_SUCCESS, count.value)
        }
        let reader = try reader(calls)
        XCTAssertEqual(try reader.bytes(0x4000, 8), [7, 7, 7])
        count.value = 100
        XCTAssertEqual(try reader.bytes(0x4000, 8).count, 8, "never more than there is room for")
    }

    // MARK: the writer

    /// Two regions of memory made of an array, held and let go by counting. The second is as long as asked for.
    private final class Made: Sendable {
        let bytes: Shared<[UInt8]>, end: UInt64
        init(second: Int = 0x4000) { (bytes, end) = (Shared([UInt8](repeating: 0, count: 0x4000 + second)), UInt64(0x4000 + second)) }
        let holds = Shared((taken: 0, open: 0))
        let secondProtection = Shared(VM_PROT_READ | VM_PROT_WRITE)
        let writes = Shared(0)

        func calls(_ base: MachCalls) -> MachCalls {
            var calls = base
            calls.hold = { _ in self.holds.change { $0.taken += 1; $0.open += 1 }; return (KERN_SUCCESS, 0) }
            calls.letGo = { _ in self.holds.change { $0.open -= 1 } }
            calls.region = { _, address, _ in
                if address >= self.end { return (KERN_INVALID_ADDRESS, MapEntry(start: 0, size: 0)) }
                let isSecond = address >= 0x4000
                return (KERN_SUCCESS, MapEntry(start: isSecond ? 0x4000 : 0, size: isSecond ? self.end - 0x4000 : 0x4000,
                                               protection: isSecond ? self.secondProtection.value : VM_PROT_READ | VM_PROT_WRITE))
            }
            calls.read = { _, address, buffer in
                buffer.copyBytes(from: self.bytes.value[Int(address)..<Int(address) + buffer.count])
                return (KERN_SUCCESS, UInt64(buffer.count))
            }
            calls.write = { _, address, bytes in
                self.writes.change { $0 += 1 }
                self.bytes.change { $0.replaceSubrange(Int(address)..<Int(address) + bytes.count, with: bytes) }
                return KERN_SUCCESS
            }
            return calls
        }
    }

    private func writer(_ calls: MachCalls) throws -> MachWriter {
        try MachWriter(port: 0, expecting: Self.one, calls: calls)
    }

    func testAWriteOverTwoRegionsNeedsBothWritable() throws {
        let made = Made(), writer = try writer(made.calls(calls()))
        XCTAssertEqual(writer.write([1, 2, 3, 4], at: 0x3FFE), .written(old: [0, 0, 0, 0]))
        made.secondProtection.value = VM_PROT_READ
        XCTAssertEqual(writer.write([5, 5, 5, 5], at: 0x3FFE), .notWritable(.protected))
        XCTAssertEqual(writer.write([5, 5], at: 0x7FFF), .notWritable(.protected))
        made.secondProtection.value = VM_PROT_READ | VM_PROT_WRITE
        XCTAssertEqual(writer.write([5, 5], at: 0x7FFF), .notWritable(.nothingThere))
        XCTAssertEqual(made.writes.value, 1)
        XCTAssertEqual(Array(made.bytes.value[0x3FFE..<0x4002]), [1, 2, 3, 4])
        XCTAssertEqual([made.holds.value.taken, made.holds.value.open], [4, 0])
    }

    func testWhatLiesThereAfterTheWriteIsWhatIsAnswered() throws {
        let made = Made()
        var calls = made.calls(calls())
        // Something outside the program writes there too, at once.
        calls.write = { _, address, _ in
            made.bytes.change { $0[Int(address)] = 9 }
            return KERN_SUCCESS
        }
        XCTAssertEqual(try writer(calls).write([1], at: 0x100), .changed(now: [9], wrote: true))
        // The kernel refuses and nothing has changed, also when the new value is the old one.
        calls.write = { _, _, _ in KERN_NO_SPACE }
        XCTAssertEqual(try writer(calls).write([1], at: 0x100), .notWritable(.refused(KERN_NO_SPACE)))
        XCTAssertEqual(try writer(calls).write([9], at: 0x100), .notWritable(.refused(KERN_NO_SPACE)))
        XCTAssertEqual([made.holds.value.taken, made.holds.value.open], [3, 0])
    }

    /// #3411: a long value the kernel took a part of only. It is said, with what lies there, and nothing is called written.
    func testAPartOfALongWriteIsNotCalledWritten() throws {
        let made = Made(), short = Shared(true)
        var calls = made.calls(calls())
        let write = calls.write
        calls.write = { port, address, bytes in
            _ = write(port, address, Array(bytes.prefix(short.value ? 0x3F00 : 0)))
            return KERN_FAILURE
        }
        let writer = try writer(calls), new = [UInt8](repeating: 7, count: 0x5000)
        XCTAssertEqual(writer.write(new, at: 0x100, expecting: [UInt8](repeating: 0, count: 0x5000)),
                       .changed(now: [UInt8](repeating: 7, count: 0x3F00) + [UInt8](repeating: 0, count: 0x1100), wrote: true))
        short.value = false
        XCTAssertEqual(writer.write([1], at: 0x7000), .notWritable(.refused(KERN_FAILURE)))
        XCTAssertEqual(made.holds.value.open, 0)
    }

    /// #3411: a value that is right costs one read and no hold. One that is not is looked at once more while the program is held.
    func testKeepHoldsTheProgramOnlyToWrite() throws {
        let made = Made(), writer = try writer(made.calls(calls()))
        XCTAssertEqual(writer.keep(at: 0x100, count: 2) { $0 == [0, 0] ? nil : [0, 0] }, nil)
        XCTAssertEqual([made.holds.value.taken, made.writes.value], [0, 0])
        XCTAssertEqual(writer.keep(at: 0x100, count: 2) { _ in [5, 6] }, .written(old: [0, 0]))
        XCTAssertEqual(Array(made.bytes.value[0x100..<0x102]), [5, 6])
        var asked = 0
        XCTAssertEqual(writer.keep(at: 0x100, count: 2) { _ in asked += 1; return asked == 1 ? [1, 1] : nil }, nil, "it became right in between")
        XCTAssertEqual([asked, made.holds.value.taken, made.holds.value.open, made.writes.value], [2, 2, 0, 1])
        made.secondProtection.value = VM_PROT_READ
        XCTAssertEqual(writer.keep(at: 0x4000, count: 1) { _ in [1] }, .notWritable(.protected))
        for (address, count, want) in [(UInt64(1), 0, WriteObstacle.badLength), (1, -1, .badLength), (1, MachWriter.mostBytes + 1, .badLength), (.max, 2, .nothingThere)] {
            XCTAssertEqual(writer.keep(at: address, count: count) { _ in [1] }, .notWritable(want))
        }
        XCTAssertEqual(made.holds.value.open, 0)
    }

    func testFailuresWhileHeldLetGoOnEveryWay() throws {
        let made = Made(), isGone = Shared(false), reads = Shared(0), good = Shared(0)
        var calls = made.calls(calls(isGone))
        let read = calls.read
        calls.read = { port, address, buffer in
            reads.change({ $0 += 1; return $0 }) > good.value ? (KERN_INVALID_ADDRESS, 0) : read(port, address, buffer)
        }
        for (goodReads, expected) in [(0, WriteAnswer.notWritable(.cannotBeRead)), (1, .notConfirmed)] {
            (reads.value, good.value, isGone.value) = (0, goodReads, false)
            XCTAssertEqual(try self.writer(calls).write([1], at: 0x100), expected)
            reads.value = 0
            let writer = try self.writer(calls)
            isGone.value = true
            XCTAssertEqual(writer.write([1], at: 0x100), .gone)
        }
        XCTAssertEqual([made.holds.value.taken, made.holds.value.open], [4, 0])
    }

    /// #3420: an exec between two turns, with every call still answered. Asked while the program is held.
    func testAnotherProgramAtTheSamePortIsNotWrittenTo() throws {
        for next in [TargetIdentity(pid: Self.one.pid, version: 2), nil] {
            let made = Made(), now = Shared<TargetIdentity?>(Self.one)
            var calls = made.calls(calls())
            calls.identity = { _ in now.value }
            let hold = calls.hold
            let writer = try writer(calls)
            XCTAssertEqual(writer.keep(at: 0x100, count: 1) { $0 == [5] ? nil : [5] }, .written(old: [0]))
            made.bytes.change { $0[0x100] = 9 }
            now.value = next
            XCTAssertEqual(writer.keep(at: 0x100, count: 1) { $0 == [5] ? nil : [5] }, .gone)
            XCTAssertEqual(writer.write([5], at: 0x100, expecting: [9]), .gone, "a change that has the port already")
            XCTAssertEqual([made.writes.value, made.holds.value.taken, made.holds.value.open], [1, 3, 0])
            XCTAssertEqual(made.bytes.value[0x100], 9)
            // The exec comes after the last look and before the hold.
            now.value = Self.one
            var late = calls
            late.hold = { port in now.value = next; return hold(port) }
            XCTAssertEqual(try self.writer(late).write([5], at: 0x100), .gone)
            XCTAssertEqual([made.writes.value, made.holds.value.open], [1, 0])
        }
    }

    func testAWriteThatCannotBeRightNeverHoldsTheProgram() throws {
        let made = Made(second: 0x1_0000), writer = try writer(made.calls(calls()))
        XCTAssertEqual(writer.write([], at: 0x100), .notWritable(.badLength))
        XCTAssertEqual(writer.write([UInt8](repeating: 1, count: MachWriter.mostBytes + 1), at: 0x100), .notWritable(.badLength))
        XCTAssertEqual(writer.write([1, 2], at: 0x100, expecting: [0]), .notWritable(.badLength))
        XCTAssertEqual(writer.write([1, 2], at: .max), .notWritable(.nothingThere))
        XCTAssertEqual(made.holds.value.taken, 0)
        XCTAssertEqual(writer.write([UInt8](repeating: 1, count: MachWriter.mostBytes), at: 0x100),
                       .written(old: [UInt8](repeating: 0, count: MachWriter.mostBytes)))
        // A hold that is refused is not let go.
        XCTAssertEqual(try self.writer(calls()).write([1], at: 0x100), .notWritable(.refused(KERN_FAILURE)))
    }

    func testAHoldWhoseProgramHasEndedIsGivenBack() {
        // A port of this test without a receiver, as the right of a hold is once its program has ended.
        var hold = mach_port_t(MACH_PORT_NULL)
        XCTAssertEqual(mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &hold), KERN_SUCCESS)
        XCTAssertEqual(mach_port_insert_right(mach_task_self_, hold, hold, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)), KERN_SUCCESS)
        XCTAssertEqual(mach_port_mod_refs(mach_task_self_, hold, MACH_PORT_RIGHT_RECEIVE, -1), KERN_SUCCESS)
        XCTAssertTrue(PracticeRig.isDeadName(hold))
        MachCalls().letGo(hold)
        XCTAssertFalse(PracticeRig.isDeadName(hold))
    }
}
