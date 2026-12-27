import Darwin
import Foundation
@testable import ProcessMemoryCore
import XCTest

/// #3052: the reader and the writer on the practice program, over the port it handed over itself.
final class ProcessMemoryMachTests: XCTestCase {
    private func rig() throws -> PracticeRig {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        return rig
    }

    private func value(_ rig: PracticeRig, _ name: String) throws -> String {
        String(try rig.child.ask("say \(name)").dropFirst("ok \(name) ".count))
    }

    private func assertRuns(_ rig: PracticeRig, _ note: String = "", line: UInt = #line) throws {
        XCTAssertEqual(rig.openHolds.count, 0, note, line: line)
        XCTAssertEqual(rig.suspendCount, 0, note, line: line)
        // Asked only when it runs: a held program gives no answer.
        if rig.suspendCount == 0 { XCTAssertTrue(try rig.secondThreadGoesOn(), note, line: line) }
    }

    // MARK: lifecycle

    func testAProgramThatEndsDuringAScanStopsItAndTheResultBeforeStays() throws {
        let rig = try rig()
        _ = try rig.made("region 64")
        let reads = Shared(0), last = Shared(Int.max)
        var calls = rig.calls()
        let read = calls.read
        calls.read = { port, address, buffer in
            if reads.change({ $0 += 1; return $0 }) == last.value {
                rig.child.kill()
                _ = rig.child.ends()
            }
            return read(port, address, buffer)
        }
        let settings = scanSettings(tempDir())
        let session = try ScanSession(memory: rig.reader(RegionFilter(), calls), settings: settings)
        XCTAssertEqual(try first(session, scanRule(.exact, "111111")), .done)
        let before = session.result
        XCTAssertGreaterThan(reads.value, 3)
        last.value = reads.value + 3
        XCTAssertEqual(try first(session, scanRule(.exact, "111111")), .stopped(.targetGone))
        XCTAssertEqual(reads.value, last.value, "nothing is read after the end")
        XCTAssertTrue(before != nil && session.result === before)
        XCTAssertEqual(settings.buffers.live, 0)
    }

    func testAProgramThatEndsWhileItIsHeldIsGoneAndItsHoldIsGivenBack() throws {
        let rig = try rig(), address = try rig.address("i32")
        var calls = rig.calls()
        let write = calls.write
        calls.write = { port, address, bytes in
            let rc = write(port, address, bytes)
            rig.child.kill()
            return rc
        }
        let writer = try rig.writer(calls)
        let answer = writer.write(littleEndian(Int32(5)), at: address)
        // The signal may act while the program is held or only when it runs again. A program that is gone already while
        // held is made up in ProcessMemoryMachAnswerTests: macOS has no call that ends one at once.
        XCTAssertTrue([.written(old: littleEndian(Int32(111_111))), .gone].contains(answer), "\(answer)")
        XCTAssertTrue(rig.child.ends(), "it was let go")
        XCTAssertEqual(rig.openHolds, [])
        XCTAssertEqual(rig.allHolds.count, 1)
        XCTAssertFalse(rig.allHolds.contains(where: PracticeRig.isDeadName), "the right of the hold was given back")
        XCTAssertEqual(writer.write([1], at: address), .gone)
    }

    func testAReaderDroppedDuringAReadStaysUntilTheReadIsBack() throws {
        let rig = try rig(), address = try rig.address("i32"), stop = ReadStop()
        var calls = rig.calls()
        let read = calls.read
        calls.read = { port, address, buffer in
            stop.hold()
            return read(port, address, buffer)
        }
        let port = try rig.readPort()   // the test's own right, to count by
        defer { mach_port_deallocate(mach_task_self_, port) }
        let reader = Shared<MachReader?>(try rig.reader(RegionFilter(), calls))
        XCTAssertEqual(PracticeRig.rights(port), 2)
        let answer = Later { try? reader.value?.bytes(address, 4) }
        defer { stop.letGo() }
        XCTAssertTrue(stop.waitUntilHeld())
        reader.value = nil
        XCTAssertEqual(PracticeRig.rights(port), 2, "the running read keeps the port")
        stop.letGo()
        XCTAssertEqual(answer.value(), littleEndian(Int32(111_111)))
        XCTAssertEqual(PracticeRig.rights(port), 1, "then it is given back")
    }

    func testAWriterDroppedWhileItHoldsLetsTheProgramRunAgain() throws {
        let rig = try rig(), address = try rig.address("i32"), stop = ReadStop()
        var calls = rig.calls()
        let write = calls.write
        calls.write = { port, address, bytes in
            stop.hold()
            return write(port, address, bytes)
        }
        let writer = Shared<MachWriter?>(try rig.writer(calls))
        let answer = Later { writer.value?.write(littleEndian(Int32(5)), at: address) }
        defer { stop.letGo() }
        XCTAssertTrue(stop.waitUntilHeld())
        XCTAssertEqual(rig.suspendCount, 1, "held during the write")
        writer.value = nil
        stop.letGo()
        XCTAssertEqual(answer.value(), .written(old: littleEndian(Int32(111_111))))
        XCTAssertEqual(PracticeRig.rights(rig.task), 1, "only the rig's own right is left")
        try assertRuns(rig)
        XCTAssertEqual(try value(rig, "i32"), "5")
    }

    func testASecondWriteWaitsForTheFirstAndSeesItsValue() throws {
        let rig = try rig(), address = try rig.address("i32"), stop = ReadStop(), writes = Shared(0)
        let old = littleEndian(Int32(111_111)), one = littleEndian(Int32(1)), two = littleEndian(Int32(2))
        var calls = rig.calls()
        let write = calls.write
        calls.write = { port, address, bytes in
            if writes.change({ $0 += 1; return $0 }) == 1 { stop.hold() }
            return write(port, address, bytes)
        }
        let writer = try rig.writer(calls), begun = DispatchSemaphore(value: 0)
        let first = Later { writer.write(one, at: address, expecting: old) }
        defer { stop.letGo() }
        XCTAssertTrue(stop.waitUntilHeld())
        let second = Later {
            begun.signal()
            return writer.write(two, at: address, expecting: old)
        }
        begun.wait()
        XCTAssertTrue(second.value(within: 0.3) == nil)
        XCTAssertEqual(rig.allHolds.count, 1, "the second has not begun")
        stop.letGo()
        XCTAssertEqual(first.value(), .written(old: old))
        XCTAssertEqual(second.value(), .changed(now: one, wrote: false))
        XCTAssertEqual(rig.allHolds.count, 2)
        try assertRuns(rig)
        XCTAssertEqual(try value(rig, "i32"), "1")
    }

    func testAPortOfAnotherProgramIsRefusedAndGivenBack() throws {
        let one = try rig(), other = try rig()
        let later = TargetIdentity(pid: one.identity.pid, version: one.identity.version &+ 1)
        for wrong in [other.identity, later] {
            XCTAssertThrowsError(try MachReader(port: one.controlPort(), expecting: wrong)) {
                XCTAssertEqual($0 as? TargetRefusal, .anotherProgram)
            }
            XCTAssertThrowsError(try MachWriter(port: one.controlPort(), expecting: wrong)) {
                XCTAssertEqual($0 as? TargetRefusal, .anotherProgram)
            }
            XCTAssertEqual(PracticeRig.rights(one.task), 1)
        }
        XCTAssertNoThrow(try MachReader(port: one.controlPort(), expecting: one.identity))
        XCTAssertNoThrow(try MachWriter(port: one.controlPort(), expecting: one.identity))
        XCTAssertEqual(PracticeRig.rights(one.task), 1)
    }

    func testAfterTheEndEveryCallSaysGone() throws {
        let rig = try rig(), address = try rig.address("i32")
        let reader = try rig.reader(), writer = try rig.writer()
        rig.child.kill()
        XCTAssertTrue(rig.child.ends())
        for _ in 0..<2 {
            XCTAssertThrowsError(try reader.bytes(address, 4)) { XCTAssertEqual($0 as? ReadFault, .targetGone) }
            XCTAssertThrowsError(try reader.regions()) { XCTAssertEqual($0 as? ReadFault, .targetGone) }
            XCTAssertEqual(writer.write([1], at: address), .gone)
        }
        // One right for the rig, one for the writer, and one more to hand in.
        // The program can be gone a moment before its port is a dead name.
        let end = Date() + 10
        while !PracticeRig.isDeadName(rig.task), Date() < end { usleep(1000) }
        XCTAssertEqual(mach_port_mod_refs(mach_task_self_, rig.task, MACH_PORT_RIGHT_DEAD_NAME, 1), KERN_SUCCESS)
        XCTAssertEqual(PracticeRig.rights(rig.task), 3)
        XCTAssertThrowsError(try MachReader(port: rig.task, expecting: rig.identity)) {
            XCTAssertEqual($0 as? TargetRefusal, .gone)
        }
        XCTAssertEqual(PracticeRig.rights(rig.task), 2, "the port of an ended program is given back too")
        withExtendedLifetime(writer) {}
    }

    func testTwoHundredRoundsLeaveNoPortBehind() throws {
        let rig = try rig(), address = try rig.address("i32")
        let own = try rig.readPort()
        defer { mach_port_deallocate(mach_task_self_, own) }
        let wrong = TargetIdentity(pid: rig.identity.pid, version: rig.identity.version &+ 1)
        func round(_ number: Int32) throws {
            let reader = try rig.reader(), writer = try rig.writer()
            XCTAssertFalse(try reader.regions().isEmpty)
            let old = try reader.bytes(address, 4)
            XCTAssertEqual(writer.write(littleEndian(number), at: address, expecting: old), .written(old: old))
            XCTAssertEqual(writer.write(old, at: address, expecting: old), .changed(now: littleEndian(number), wrote: false))
            XCTAssertThrowsError(try MachWriter(port: rig.controlPort(), expecting: wrong))
        }
        try round(-1)
        let before = try portNames()
        for number in 0..<Int32(200) { try round(number) }
        // Other parts of the test process may open a few of their own meanwhile.
        XCTAssertLessThan(try portNames(), before + 50)
        XCTAssertEqual(PracticeRig.rights(rig.task), 1)
        XCTAssertEqual(PracticeRig.rights(own), 1)
        XCTAssertEqual(rig.allHolds.count, 402)
        try assertRuns(rig)
        XCTAssertEqual(try value(rig, "i32"), "199")
    }

    private func portNames() throws -> Int {
        var names: mach_port_name_array_t?, kinds: mach_port_type_array_t?
        var count: mach_msg_type_number_t = 0, kindCount: mach_msg_type_number_t = 0
        guard mach_port_names(mach_task_self_, &names, &count, &kinds, &kindCount) == KERN_SUCCESS else {
            throw MemoryPracticeTests.Trouble(description: "no port names")
        }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: names), vm_size_t(count) * 4)
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: kinds), vm_size_t(kindCount) * 4)
        return Int(count)
    }

    // MARK: reading

    func testEveryNamedValueIsReadThroughAPortThatCanOnlyRead() throws {
        let rig = try rig(), reader = try rig.reader(), at = try rig.addresses()
        let expected: [String: [UInt8]] = [
            "i8": littleEndian(Int8(11)), "i16": littleEndian(Int16(1111)), "i32": littleEndian(Int32(111_111)),
            "i64": littleEndian(Int64(1_111_111_111_111)), "float": littleEndian(Float(1.5)),
            "double": littleEndian(2.25), "text": Array("practice".utf8) + [0], "chain": littleEndian(Int32(777)),
        ]
        for (name, bytes) in expected { XCTAssertEqual(try reader.bytes(try XCTUnwrap(at[name]), bytes.count), bytes, name) }
        XCTAssertTrue(rig.child.ready.contains(" page \(reader.pageSize) "), rig.child.ready)
        // The two pointers the way to `chain` goes over.
        func pointer(_ address: UInt64) throws -> UInt64 {
            try reader.bytes(address, 8).withUnsafeBytes { try XCTUnwrap($0.count == 8 ? $0.loadUnaligned(as: UInt64.self) : nil) }
        }
        let middle = try pointer(try XCTUnwrap(at["base"]))
        XCTAssertEqual(try pointer(middle + 0x10) + 0x18, at["chain"])
        XCTAssertThrowsError(try reader.bytes(8, 4)) { XCTAssertEqual($0 as? ReadFault, .unreadable) }
        XCTAssertThrowsError(try reader.bytes(.max - 1, 4)) { XCTAssertEqual($0 as? ReadFault, .unreadable) }
        XCTAssertEqual(try reader.bytes(8, 0), [])
        XCTAssertEqual(rig.allHolds.count, 0, "reading never holds the program")
    }

    func testRegionsAreTheOnesTheFilterTakes() throws {
        let rig = try rig(), page = UInt64(getpagesize()), base = try rig.made("region 4")
        _ = try rig.child.ask("hide 1")
        _ = try rig.child.ask("lock 2")
        let code = try rig.made("answer")
        // At the same place in every program of this Mac.
        let library = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "getpid"))
        let libraryAddress = UInt64(UInt(bitPattern: library))
        func region(_ map: MachMap, _ address: UInt64) -> MachRegion? {
            map.regions.first { address >= $0.memory.start && address - $0.memory.start < $0.memory.size }
        }
        func assertApart(_ map: MachMap) {
            XCTAssertTrue(map.isWhole)
            for (low, high) in zip(map.regions, map.regions.dropFirst()) {
                XCTAssertGreaterThanOrEqual(high.memory.start, low.memory.start + low.memory.size)
            }
        }

        let usual = try rig.reader().map()
        assertApart(usual)
        for (name, address) in try rig.addresses() { XCTAssertTrue(region(usual, address) != nil, name) }
        XCTAssertTrue(region(usual, base) != nil && region(usual, base + 3 * page) != nil)
        XCTAssertEqual(region(usual, base + page), nil, "hidden")
        XCTAssertEqual(region(usual, base + 2 * page), nil, "read only")
        XCTAssertEqual(region(usual, code), nil)
        XCTAssertEqual(region(usual, libraryAddress), nil)
        XCTAssertTrue(usual.regions.allSatisfy { $0.protection & (VM_PROT_READ | VM_PROT_WRITE) == VM_PROT_READ | VM_PROT_WRITE })
        XCTAssertTrue(usual.regions.contains { $0.tag == UInt32(VM_MEMORY_STACK) }, "the tag says what it is for")

        var filter = RegionFilter()
        filter.writableOnly = false
        filter.privateOnly = false
        let more = try rig.reader(filter).map()
        assertApart(more)
        XCTAssertEqual(region(more, base + 2 * page)?.protection, VM_PROT_READ)
        XCTAssertEqual(region(more, code)?.protection, VM_PROT_READ | VM_PROT_EXECUTE)
        XCTAssertEqual(region(more, base + page), nil, "hidden")
        XCTAssertEqual(region(more, libraryAddress), nil)

        filter.sharedCache = true
        let all = try rig.reader(filter).map()
        assertApart(all)
        XCTAssertTrue(region(all, libraryAddress) != nil)
    }

    func testAScanFindsAValueAndThenItsChange() throws {
        let rig = try rig(), address = try rig.address("i32")
        let session = try ScanSession(memory: rig.reader(), settings: scanSettings(tempDir(), workers: 4))
        XCTAssertEqual(try rig.child.ask("set i32 1732050807"), "ok i32 1732050807")
        XCTAssertEqual(try first(session, scanRule(.exact, "1732050807")), .done)
        XCTAssertTrue(try addresses(session).contains(address))
        XCTAssertEqual(try rig.child.ask("set i32 1414213562"), "ok i32 1414213562")
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        let found = try session.result?.places(from: 0, limit: .max).first { $0.address == address }
        XCTAssertEqual(found?.bytes, littleEndian(Int32(1_414_213_562)))
        XCTAssertEqual(try next(session, scanRule(.changed)), .done)
        XCTAssertFalse(try addresses(session).contains(address), "it has not changed again")
    }

    func testAPageThatGoesAwayDropsOutAndIsCounted() throws {
        let rig = try rig(), page = UInt64(getpagesize()), base = try rig.made("region 8"), reader = try rig.reader()
        // Page K starts with a mark of its own: found at one place, and maybe where the program worked with it.
        func mark(_ page: UInt64) -> String { String(0x5052_4143_0000_0000 + page) }
        for (number, command) in [(UInt64(3), "hide"), (5, "drop")] {
            let session = ScanSession(memory: reader, settings: scanSettings(tempDir()))
            XCTAssertEqual(try first(session, scanRule(.exact, mark(number * page), type: .int64)), .done)
            XCTAssertTrue(try addresses(session).contains(base + number * page))
            _ = try rig.child.ask("\(command) \(number)")
            XCTAssertEqual(try next(session, scanRule(.same, type: .int64)), .done)
            XCTAssertFalse(try addresses(session).contains(base + number * page), command)
            // The place of a page given back may serve something else by now, which is then read.
            if command == "hide" {
                XCTAssertEqual(session.result?.droppedCount, 1)
                XCTAssertEqual(session.result?.notReadBytes, page)
            }
        }
    }

    // MARK: writing

    func testAWriteIsSeenByTheProgramAndItsSecondThreadGoesOn() throws {
        let rig = try rig(), writer = try rig.writer(), at = try rig.addresses()
        let old = littleEndian(Int32(111_111)), new = littleEndian(Int32(-7))
        XCTAssertEqual(writer.write(new, at: try XCTUnwrap(at["i32"]), expecting: old), .written(old: old))
        XCTAssertEqual(try value(rig, "i32"), "-7")
        try assertRuns(rig)
        XCTAssertEqual(writer.write([12], at: try XCTUnwrap(at["i8"])), .written(old: [11]))
        XCTAssertEqual(writer.write(littleEndian(2.5), at: try XCTUnwrap(at["double"])), .written(old: littleEndian(2.25)))
        let text = Array("0123456789".utf8) + [0]
        XCTAssertEqual(writer.write(text, at: try XCTUnwrap(at["text"])), .written(old: Array("practice".utf8) + [0, 0, 0]))
        XCTAssertEqual(try ["i8", "double", "text"].map { try value(rig, $0) }, ["12", "2.5", "0123456789"])
        XCTAssertEqual(rig.allHolds.count, 4)
        try assertRuns(rig)
    }

    func testAValueChangedMeanwhileIsLeftAloneAndTheProgramRunsOn() throws {
        let rig = try rig(), writer = try rig.writer(), address = try rig.address("i32")
        XCTAssertEqual(writer.write(littleEndian(Int32(5)), at: address, expecting: littleEndian(Int32(4))),
                       .changed(now: littleEndian(Int32(111_111)), wrote: false))
        try assertRuns(rig)
        XCTAssertEqual(try value(rig, "i32"), "111111")
    }

    func testAPlaceThatIsNotWritableIsRefusedAndKeepsItsProtection() throws {
        let rig = try rig(), writer = try rig.writer(), page = UInt64(getpagesize()), base = try rig.made("region 4")
        _ = try rig.child.ask("hide 1")
        let locked = try rig.child.ask("lock 2")
        XCTAssertEqual(writer.write([1], at: base + page), .notWritable(.protected))
        XCTAssertEqual(writer.write([1], at: base + 2 * page), .notWritable(.protected))
        XCTAssertEqual(writer.write([UInt8](repeating: 1, count: 8), at: base + 3 * page - 4), .notWritable(.protected))
        // Half on a writable page, half on a hidden one: nothing is written.
        XCTAssertEqual(writer.write([UInt8](repeating: 1, count: 8), at: base + page - 4), .notWritable(.protected))
        XCTAssertEqual(try rig.reader().bytes(base + page - 8, 8), littleEndian(0x5052_4143_0000_0000 + page - 8))
        XCTAssertEqual(writer.write([1], at: 8), .notWritable(.nothingThere))
        XCTAssertEqual(try rig.child.ask("page 2"), locked)
        XCTAssertTrue(try rig.child.ask("page 1").contains(" no-access "))
        try assertRuns(rig)
    }

    func testAPortThatCanOnlyReadHoldsAndWritesNothing() throws {
        let rig = try rig(), address = try rig.address("i32")
        let writer = try MachWriter(port: rig.readPort(), expecting: rig.identity, calls: rig.calls())
        let answer = writer.write(littleEndian(Int32(5)), at: address)
        guard case .notWritable(.refused) = answer else { return XCTFail("\(answer)") }
        XCTAssertEqual(try value(rig, "i32"), "111111")
        try assertRuns(rig)
    }
}
