import CCPoolKeeperCore
import Darwin
import Foundation
@testable import ProcessMemoryRestore
@testable import ProcessMemoryRestoreMach
import ProcessMemoryRestoreWire
import ProsperAppStageCore
import XCTest

/// #3421: macOS's calls behind the clean-up process, on practice programs that the row starts and that hand over their own port.
final class ProcessMemoryRestoreMachTests: XCTestCase {
    private typealias Trouble = MemoryPracticeTests.Trouble

    private func start() throws -> (PracticeRig, MachMarkTarget) {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        return (rig, try MachMarkTarget(port: rig.controlPort()))
    }

    private func fault(_ body: () throws -> Void) -> MarkFault? {
        do { try body() } catch { return error as? MarkFault }
        return nil
    }

    /// Asks until it is so, for at most a minute.
    private func waits(_ body: () -> Bool) -> Bool {
        let end = Date(timeIntervalSinceNow: 60)
        while !body() {
            guard Date() < end else { return false }
            usleep(5000)
        }
        return true
    }

    // MARK: the target

    func testCodeIsWrittenAndPutBackAndNoOtherProgramGetsIt() throws {
        let (rig, target) = try start(), (other, _) = try start()
        let at = try rig.made("answer"), page = at - at % MarkLimits.page
        let old = try target.read(at: at, count: 8), before = try target.region(at: at)
        XCTAssertEqual(before, MarkRegion(protection: 5))
        XCTAssertEqual(fault { try target.write(old, at: at) }, .refused(KERN_INVALID_ADDRESS), "the page is not writable yet")
        // mov w0, #43; ret
        for (bytes, says) in [(littleEndian(UInt32(0x5280_0560)) + littleEndian(UInt32(0xD65F_03C0)), "ok answer 43 "), (old, "ok answer 42 ")] {
            try target.hold()
            try target.setProtection(MarkProtection.writing, page: page)
            try target.write(bytes, at: at)
            try target.flush(at: at, count: bytes.count)
            try target.setProtection(before.protection, page: page)
            try target.letGo()
            XCTAssertEqual(try target.read(at: at, count: 8), bytes)
            XCTAssertEqual(try target.region(at: at), before)
            let line = try rig.child.ask("answer")
            XCTAssertTrue(line.hasPrefix(says), line)
            let others = try other.child.ask("answer")
            XCTAssertTrue(others.hasPrefix("ok answer 42 "), "the same file, another program: \(others)")
        }
    }

    func testTheProtectionOfOnePageAndBack() throws {
        let (rig, target) = try start()
        let first = try rig.made("region 3"), page = first + MarkLimits.page
        let pages = [first, page, page + MarkLimits.page]
        for (protection, all) in [(Int32(1), [Int32(3), 1, 3]), (0, [3, 0, 3]), (3, [3, 3, 3])] {
            try target.setProtection(protection, page: page)
            XCTAssertEqual(try pages.map { try target.region(at: $0).protection }, all)
        }
        try target.setProtection(0, page: page)
        XCTAssertEqual(fault { _ = try target.read(at: page, count: 4) }, .refused(KERN_INVALID_ADDRESS), "it is there, but closed")
        try target.setProtection(3, page: page)
        XCTAssertTrue(try rig.child.ask("page 1").contains(" read-write "))
        XCTAssertEqual(fault { try target.setProtection(1, page: page + 8) }, .refused(KERN_INVALID_ARGUMENT), "not a page")
        XCTAssertEqual(fault { try target.setProtection(0x13, page: page) }, .refused(KERN_INVALID_ARGUMENT), "more than the three")
        XCTAssertEqual(try target.region(at: page).protection, 3)
    }

    func testDataAProgramSharesStaysShared() throws {
        let (rig, target) = try start()
        let line = try rig.child.ask("share"), places = line.split(separator: " ").compactMap(PracticeRig.hex)
        guard places.count == 2, let one = places.first, let two = places.last else { throw Trouble(description: line) }
        try target.setProtection(1, page: one)
        try target.setProtection(3, page: one)
        try target.write([1, 2, 3, 4], at: one)
        XCTAssertEqual(try target.read(at: two, count: 4), [1, 2, 3, 4])
    }

    /// #3432: with one user macOS calls such a page private, so only the file tells whether the program still writes to it.
    func testAPageOfASharedFileThatIsGivenBackStillReachesTheFile() throws {
        let (rig, target) = try start(), file = tempDir().appendingPathComponent("shared")
        try Data(count: Int(MarkLimits.page)).write(to: file)
        let page = try rig.made("file \(file.path)")
        XCTAssertEqual(try rig.child.ask("write 7"), "ok write 7")
        XCTAssertEqual(Array(try Data(contentsOf: file).prefix(8)), littleEndian(Int64(7)), "the page is the file")
        var journal = MarkJournal()
        try journal.note(1, [.protection(page: page, ours: 0)], on: target)
        try target.setProtection(0, page: page)
        XCTAssertEqual(try rig.child.ask("write 8"), "error the page of the file stays as it is")
        var part = try XCTUnwrap(journal.marks.last?.parts.last)
        XCTAssertEqual(try part.putBack(on: target), .back)
        XCTAssertEqual(try target.region(at: page).protection, 3)
        XCTAssertEqual(try rig.child.ask("write 77"), "ok write 77")
        XCTAssertEqual(Array(try Data(contentsOf: file).prefix(8)), littleEndian(Int64(77)), "written after the page was given back")
    }

    private func refusal(_ mark: Mark, on target: MachMarkTarget) -> MarkRefusal? {
        var journal = MarkJournal()
        do throws(MarkRefusal) { try journal.note(1, [mark], on: target) } catch { return error }
        return nil
    }

    func testCodeAtTwoAddressesIsRefused() throws {
        let (rig, target) = try start()
        let line = try rig.child.ask("twin"), places = line.split(separator: " ").compactMap(PracticeRig.hex)
        guard places.count == 2, let writes = places.first, let runs = places.last else { throw Trouble(description: line) }
        XCTAssertEqual(try target.region(at: writes), MarkRegion(protection: 3, hasSecondAddress: true))
        XCTAssertEqual(try target.region(at: runs), MarkRegion(protection: 5, hasSecondAddress: true))
        XCTAssertEqual(refusal(.code(at: runs, ours: MadeUp.brk), on: target), .twoAddresses)
        XCTAssertEqual(refusal(.code(at: writes, ours: MadeUp.brk), on: target), .notRunnable)
        XCTAssertNil(refusal(.protection(page: runs, ours: 1), on: target), "closing it cuts nothing")
        XCTAssertEqual(refusal(.protection(page: runs, ours: 7), on: target), .addsWriting)
    }

    /// #3439: our stop lies in a page of the practice program, then the program makes a second address of it.
    private func markedThenTwice(_ rig: PracticeRig, _ target: MachMarkTarget) throws -> (part: MarkPart, old: [UInt8], one: UInt64, two: UInt64) {
        let one = try rig.made("second"), old = try target.read(at: one, count: 4)
        var journal = MarkJournal()
        try journal.note(1, [.code(at: one, ours: MadeUp.brk)], on: target)
        try target.hold()
        try target.setProtection(MarkProtection.writing, page: one)
        try target.write(MadeUp.brk, at: one)
        try target.flush(at: one, count: 4)
        try target.setProtection(5, page: one)
        try target.letGo()
        XCTAssertTrue(journal.done(1, on: target))
        let two = try rig.made("second")
        XCTAssertNotEqual(one, two)
        for at in [one, two] {
            XCTAssertEqual(try target.region(at: at), MarkRegion(protection: 5, hasSecondAddress: true))
            XCTAssertEqual(try target.read(at: at, count: 4), MadeUp.brk)
        }
        return (try XCTUnwrap(journal.marks.last?.parts.last), old, one, two)
    }

    func testTakingBackReachesASecondAddressMadeAfterTheMark() throws {
        let (rig, target) = try start()
        var (part, old, one, two) = try markedThenTwice(rig, target)
        try target.hold()
        XCTAssertEqual(try part.putBack(on: target), .back)
        try target.letGo()
        XCTAssertEqual(try target.read(at: one, count: 4), old)
        XCTAssertEqual(try target.read(at: two, count: 4), old, "our stop is still at the second address")
        XCTAssertEqual(try [one, two].map { try target.region(at: $0).protection }, [5, 5])
        // The program itself writes at the second one.
        let number = littleEndian(try rig.made("second"))
        XCTAssertEqual(try target.read(at: two + 8, count: 8), number)
        XCTAssertEqual(try target.read(at: one + 8, count: 8), number, "a later write is not seen at the first address")
    }

    /// #3439: with the most a page may be allowed set to read and run, macOS (27.3.1) answers 2 to the plain opening and allows the copy.
    func testAPageThatMacOSOpensOnlyAsACopyIsNotCalledBack() throws {
        let (rig, target) = try start()
        var (part, old, one, two) = try markedThenTwice(rig, target)
        XCTAssertEqual(mach_vm_protect(rig.task, one, MarkLimits.page, 1, 5), KERN_SUCCESS)
        XCTAssertEqual(fault { try target.setProtection(MarkProtection.writing, page: one, atEachAddress: true) }, .refused(KERN_PROTECTION_FAILURE))
        try target.hold()
        for _ in 0..<2 { XCTAssertEqual(try part.putBack(on: target), .foreign) }
        try target.letGo()
        XCTAssertEqual(try target.read(at: one, count: 4), old)
        XCTAssertEqual(try target.read(at: two, count: 4), MadeUp.brk)
        XCTAssertEqual(try target.region(at: one).protection, 5)
    }

    /// #3439: to put a mark in, a page is always opened as a copy, whatever macOS says of its addresses.
    func testTheFirstOpeningOfCodeIsACopyAlsoWithASecondAddress() throws {
        let (rig, target) = try start()
        let line = try rig.child.ask("twin"), places = line.split(separator: " ").compactMap(PracticeRig.hex)
        guard places.count == 2, let writes = places.first, let runs = places.last else { throw Trouble(description: line) }
        let old = try target.read(at: writes, count: 4)
        try target.hold()
        try target.setProtection(MarkProtection.writing, page: runs)
        try target.write(MadeUp.brk, at: runs)
        try target.setProtection(5, page: runs)
        try target.letGo()
        XCTAssertEqual(try target.read(at: runs, count: 4), MadeUp.brk)
        XCTAssertEqual(try target.read(at: writes, count: 4), old, "ours went into a page that others see")
    }

    /// #3439: a page both may write, made to run and not to be written, and given back.
    func testAPageMarkThatIsTakenBackKeepsTheSecondAddress() throws {
        let (rig, target) = try start()
        let line = try rig.child.ask("share"), places = line.split(separator: " ").compactMap(PracticeRig.hex)
        guard places.count == 2, let one = places.first, let two = places.last else { throw Trouble(description: line) }
        var journal = MarkJournal()
        try journal.note(1, [.protection(page: one, ours: 5)], on: target)
        try target.setProtection(5, page: one)
        var part = try XCTUnwrap(journal.marks.last?.parts.last)
        XCTAssertEqual(try part.putBack(on: target), .back)
        XCTAssertEqual(try target.region(at: one), MarkRegion(protection: 3, hasSecondAddress: true))
        try target.write([1, 2, 3, 4], at: one)
        XCTAssertEqual(try target.read(at: two, count: 4), [1, 2, 3, 4])
    }

    /// #3439: macOS has a word of its own for this kind (SM_SHARED), another one than for a page that was given a second address.
    func testAFileMappedTwiceInOneProgramHasASecondAddress() throws {
        let (rig, target) = try start(), file = tempDir().appendingPathComponent("twice")
        try Data(count: Int(MarkLimits.page)).write(to: file)
        let line = try rig.child.ask("second \(file.path)"), places = line.split(separator: " ").compactMap(PracticeRig.hex)
        guard places.count == 2, let one = places.first, let two = places.last else { throw Trouble(description: line) }
        for at in [one, two] { XCTAssertEqual(try target.region(at: at), MarkRegion(protection: 3, hasSecondAddress: true)) }
        try target.write([1, 2, 3, 4], at: one)
        XCTAssertEqual(try target.read(at: two, count: 4), [1, 2, 3, 4])
    }

    func testOwnCodeALibraryAndPrivateCodeAreTakenAlsoASecondTime() throws {
        let (rig, target) = try start()
        for name in ["answer", "library"] {
            let at = try rig.made(name) & ~3, page = at - at % MarkLimits.page
            XCTAssertNil(refusal(.code(at: at, ours: MadeUp.brk), on: target), name)
            let old = try target.read(at: at, count: 4)
            try target.hold()
            try target.setProtection(MarkProtection.writing, page: page)
            try target.write(old, at: at)
            try target.flush(at: at, count: 4)
            try target.setProtection(5, page: page)
            try target.letGo()
            XCTAssertNil(refusal(.code(at: at, ours: MadeUp.brk), on: target), "\(name), its own copy by now")
        }
        // Private memory of which one page in the middle runs.
        let page = try rig.made("region 3") + MarkLimits.page
        try target.setProtection(5, page: page)
        XCTAssertNil(refusal(.code(at: page, ours: MadeUp.brk), on: target))
    }

    func testMemoryThatIsNotThereAndTheSharedLibraries() throws {
        let (_, target) = try start()
        XCTAssertEqual(fault { _ = try target.region(at: 0x4000) }, .nothingThere)
        XCTAssertEqual(fault { _ = try target.read(at: 0x4000, count: 4) }, .nothingThere)
        XCTAssertEqual(fault { try target.setProtection(1, page: 0x4000) }, .nothingThere)
        XCTAssertEqual(fault { _ = try target.read(at: .max - 1, count: 4) }, .nothingThere, "over the end")
        for count in [-1, 0, MarkLimits.mostCode + 1] {
            XCTAssertEqual(fault { _ = try target.read(at: 0x4000, count: count) }, .refused(KERN_INVALID_ARGUMENT))
        }
        // The libraries lie at the same address in every program.
        let library = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "getpid"))
        XCTAssertTrue(try target.region(at: UInt64(UInt(bitPattern: library))).isShared)
        XCTAssertLessThanOrEqual(target.now(), target.now())
    }

    func testARegisterOfOneThreadAndOfThoseBornLater() throws {
        let (rig, target) = try start()
        try XCTSkipIf(MachMarkTarget.slots.stops == 0 || MachMarkTarget.slots.watches == 0, "this Mac has no debug registers")
        let ours = MarkSlot(address: try rig.made("answer") & ~3, control: 0x1E5)
        func born() throws -> UInt64 {
            let line = try rig.child.ask("thread")
            return try XCTUnwrap(line.split(separator: " ").last.flatMap { UInt64($0) }, line)
        }
        // These two only wait: neither runs the instruction.
        let one = try born(), two = try born()
        XCTAssertTrue(Set(try target.threads()).isSuperset(of: [one, two]))
        let place = MarkSlotPlace(.stop, 1), none = try target.registers(of: .thread(one))
        XCTAssertEqual(none.stops.count, MachMarkTarget.slots.stops)
        XCTAssertEqual(none[place], .off)
        var set = none
        set[place] = ours
        try target.setRegisters(set, of: .thread(one))
        XCTAssertEqual(try target.registers(of: .thread(one)), set)
        XCTAssertEqual(try target.registers(of: .thread(two)), none, "the other thread")
        try target.setRegisters(none, of: .thread(one))
        XCTAssertEqual(try target.registers(of: .thread(one)), none)

        let unborn = try target.registers(of: .unborn)
        XCTAssertEqual(unborn[place], .off)
        var later = unborn
        later[place] = ours
        try target.setRegisters(later, of: .unborn)
        XCTAssertEqual(try target.registers(of: .unborn), later)
        XCTAssertEqual(try target.registers(of: .thread(two)), none, "one that was there")
        let three = try born()
        XCTAssertEqual(try target.registers(of: .thread(three))[place], ours)
        try target.setRegisters(unborn, of: .unborn)
        try target.setRegisters(none, of: .thread(three))
        XCTAssertEqual(try target.registers(of: .thread(three))[place], .off)
        XCTAssertEqual(try target.registers(of: .thread(try born()))[place], .off)
        XCTAssertEqual(fault { try target.setRegisters(MarkRegisters(stops: [], watches: []), of: .unborn) }, .refused(KERN_INVALID_ARGUMENT))
        XCTAssertTrue(try rig.child.ask("answer").hasPrefix("ok answer 42 "))
    }

    func testTheHandlerIsSwappedInOneCallAndPutBack() throws {
        let (rig, target) = try start()
        let port = try XCTUnwrap(MachPorts.receiver())
        XCTAssertEqual(mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)), KERN_SUCCESS)
        var isOpen = true
        defer { if isOpen { mach_port_destruct(mach_task_self_, port, -1, 0) } }
        let ours = MarkHandler(port: port, kinds: 64, behaviour: Int32(bitPattern: 0x8000_0001), flavour: ARM_THREAD_STATE64)
        let thread = try XCTUnwrap(try target.threads().first)
        for (whose, other) in [(MarkHandlers.task, MarkHandlers.thread(thread)), (.thread(thread), .task)] {
            let old = try target.handler(of: whose), others = try target.handler(of: other)
            XCTAssertNotEqual(old, ours)
            XCTAssertEqual(try target.swapHandler(ours, of: whose), old)
            XCTAssertEqual(try target.handler(of: whose), ours)
            XCTAssertEqual(try target.handler(of: other), others)
            XCTAssertEqual(try target.swapHandler(old, of: whose), ours, "what was removed")
            XCTAssertEqual(try target.handler(of: whose), old)
        }
        var wide = ours
        wide.kinds = 64 | 2
        XCTAssertEqual(fault { _ = try target.swapHandler(wide, of: .task) }, .refused(KERN_INVALID_ARGUMENT), "breakpoints only")
        // Its owner ends.
        let old = try target.swapHandler(ours, of: .task)
        XCTAssertEqual(mach_port_destruct(mach_task_self_, port, -1, 0), KERN_SUCCESS)
        isOpen = false
        XCTAssertTrue(try target.handler(of: .task).isDead)
        XCTAssertTrue(try target.swapHandler(old, of: .task).isDead)
        XCTAssertEqual(try target.handler(of: .task), old)
        XCTAssertEqual(try rig.child.ask("say i8"), "ok i8 11")
    }

    func testAHoldIsOneAndEndsWithItsOwner() throws {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        var target: MachMarkTarget? = try MachMarkTarget(port: rig.controlPort())
        try target?.hold()
        try target?.hold()
        XCTAssertEqual(rig.suspendCount, 1)
        try target?.letGo()
        try target?.letGo()
        XCTAssertEqual(rig.suspendCount, 0)
        try target?.hold()
        XCTAssertEqual(rig.suspendCount, 1)
        target = nil
        XCTAssertEqual(rig.suspendCount, 0)
        XCTAssertTrue(try rig.secondThreadGoesOn())
    }

    /// The same call as MachCalls.hold, made by a child of this test that is killed then.
    func testMacOSLiftsTheHoldOfOneThatWasKilled() throws {
        let (rig, _) = try start(), holder = try handOver(rig)
        XCTAssertEqual(try holder.ask("hold"), "ok hold")
        XCTAssertEqual(rig.suspendCount, 1)
        holder.end()
        XCTAssertTrue(waits { rig.suspendCount == 0 })
        XCTAssertEqual(try rig.child.ask("say i8"), "ok i8 11")
    }

    func testAProgramThatEndedIsGoneForEachCall() throws {
        let (rig, target) = try start()
        let thread = try XCTUnwrap(try target.threads().first)
        XCTAssertEqual(try target.identity(), MarkIdentity(pid: rig.identity.pid, version: rig.identity.version))
        XCTAssertFalse(target.isGone())
        XCTAssertEqual(fault { _ = try target.registers(of: .thread(1)) }, .noThread)
        XCTAssertEqual(fault { _ = try target.handler(of: .thread(1)) }, .noThread)
        try target.hold()
        rig.child.kill()
        XCTAssertTrue(rig.child.ends())
        XCTAssertTrue(waits { target.isGone() })
        let off = MarkRegisters(stops: Array(repeating: .off, count: MachMarkTarget.slots.stops), watches: Array(repeating: .off, count: MachMarkTarget.slots.watches))
        let calls: [(String, () throws -> Void)] = [
            ("letGo", { try target.letGo() }), ("hold", { try target.hold() }), ("identity", { _ = try target.identity() }), ("threads", { _ = try target.threads() }),
            ("region", { _ = try target.region(at: MarkLimits.page) }), ("read", { _ = try target.read(at: MarkLimits.page, count: 4) }),
            ("write", { try target.write([0], at: MarkLimits.page) }), ("protection", { try target.setProtection(1, page: MarkLimits.page) }),
            ("flush", { try target.flush(at: MarkLimits.page, count: 4) }), ("registers", { _ = try target.registers(of: .unborn) }),
            ("of a thread", { _ = try target.registers(of: .thread(thread)) }), ("set", { try target.setRegisters(off, of: .unborn) }),
            ("handler", { _ = try target.handler(of: .task) }), ("swap", { _ = try target.swapHandler(.none, of: .thread(thread)) }),
        ]
        for (name, call) in calls { XCTAssertEqual(fault(call), .gone, name) }
        XCTAssertEqual(fault { _ = try MachMarkTarget(port: rig.controlPort()) }, .gone)
    }

    func testOtherPortsAreRefusedAndEachRightGoesBack() throws {
        let rig = try PracticeRig()
        addTeardownBlock { rig.end() }
        let before = PracticeRig.rights(rig.task)
        var target: MachMarkTarget? = try MachMarkTarget(port: rig.controlPort())
        XCTAssertEqual(PracticeRig.rights(rig.task), before + 1)
        _ = try target?.threads()
        _ = try target?.threads()
        let threads = target.map { Array($0.threadPorts.values) } ?? []
        XCTAssertGreaterThanOrEqual(threads.count, 2)
        for port in threads { XCTAssertEqual(PracticeRig.rights(port), 1) }
        target = nil
        for port in threads { XCTAssertEqual(PracticeRig.rights(port), 0) }
        XCTAssertEqual(PracticeRig.rights(rig.task), before)

        // A port nobody answers at: a call there would never return.
        let silent = try XCTUnwrap(MachPorts.receiver())
        XCTAssertEqual(mach_port_insert_right(mach_task_self_, silent, silent, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)), KERN_SUCCESS)
        defer { mach_port_destruct(mach_task_self_, silent, 0, 0) }
        let read = try rig.readPort()
        mach_port_mod_refs(mach_task_self_, mach_task_self_, MACH_PORT_RIGHT_SEND, 1)
        for port in [silent, read, mach_task_self_] {
            let rights = PracticeRig.rights(port)
            XCTAssertEqual(fault { _ = try MachMarkTarget(port: port) }, .refused(KERN_INVALID_ARGUMENT))
            XCTAssertEqual(PracticeRig.rights(port), rights - 1)
        }
    }

    func testATrapNobodyTookHasNoAnswer() throws {
        let (_, target) = try start(), trap = MarkTrap(number: 1, thread: 1, at: 0)
        let calls: [() throws -> Void] = [{ _ = try target.sender(of: trap) }, { try target.answer(trap, .goOn) }, { _ = try target.copy(of: trap) }]
        for call in calls { XCTAssertEqual(fault(call), .noThread) }
        target.dropPort(of: trap)
        XCTAssertFalse(target.isGone())
    }

    // MARK: the hand-over

    /// A practice program that asks, with a socket pair as its input and output, as the clean-up process will have.
    private final class Asker: @unchecked Sendable {   // used by one test, on its own thread
        static let asks = ["--ask-port", String(MachMarkMessage.question), String(MachMarkMessage.answer)]
        let process = Process(), pipe: Int32
        private(set) var ready = ""

        init(_ arguments: [String]) throws {
            var ends: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw Trouble(description: "no socket pair") }
            pipe = ends[0]
            defer { close(ends[1]) }
            var on: Int32 = 1
            setsockopt(pipe, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let theirs = FileHandle(fileDescriptor: ends[1], closeOnDealloc: false)
            (process.executableURL, process.arguments) = (MemoryPracticeTests.Practice.program, arguments)
            (process.standardInput, process.standardOutput) = (theirs, theirs)
            try process.run()
            do { ready = try line() } catch {
                end()
                throw error
            }
        }
        deinit { close(pipe) }

        func ask(_ command: String) throws -> String {
            let bytes = Array((command + "\n").utf8)
            guard write(pipe, bytes, bytes.count) == bytes.count else { throw Trouble(description: "the asking program has ended") }
            return try line()
        }

        /// Byte by byte, so that nothing of a later line is taken along.
        private func line() throws -> String {
            var bytes: [UInt8] = []
            while true {
                var wait = pollfd(fd: pipe, events: Int16(POLLIN), revents: 0), byte: UInt8 = 0
                guard poll(&wait, 1, 60_000) > 0, read(pipe, &byte, 1) == 1 else { throw Trouble(description: "no line") }
                if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
                bytes.append(byte)
            }
        }

        /// By the pid of its start.
        func end() {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }

        func proven() throws -> StageProven {
            var peer = StagePeer.child(process.processIdentifier, identifier: "MemoryPractice")
            peer.skipsSignature = true
            return try XCTUnwrap(peer.prove(pipe))
        }
    }

    /// The whole way of MarkPortGiver with a second program as the asking side; it has the port of `rig` then.
    private func handOver(_ rig: PracticeRig) throws -> Asker {
        let giver = MarkPortGiver(control: rig.task, ports: MachServicePorts())
        XCTAssertTrue(giver.lay())
        let asker = try Asker(Asker.asks)
        addTeardownBlock { asker.end() }
        XCTAssertTrue(giver.started())
        XCTAssertTrue(asker.ready.hasSuffix(" port asked"), asker.ready)
        let rights = PracticeRig.rights(rig.task)
        XCTAssertTrue(giver.give(to: try asker.proven()))
        XCTAssertEqual(PracticeRig.rights(rig.task), rights, "a copy went")
        XCTAssertEqual(try asker.ask("taken"), "ok taken \(rig.child.pid)")
        return asker
    }

    func testAnotherProgramAsksAndGetsThePort() throws {
        let (rig, target) = try start()
        try handOver(rig).end()
        XCTAssertFalse(target.isGone())
        XCTAssertEqual(try target.region(at: try rig.made("answer")).protection, 5)
    }

    /// The numbers of macOS's own calls end at about 3 million.
    func testTheNumbersOfOurMessagesAreNoneOfMacOSsOwn() {
        XCTAssertGreaterThan(min(MachMarkMessage.question, MachMarkMessage.answer), 100_000_000)
        XCTAssertNotEqual(MachMarkMessage.question, MachMarkMessage.answer)
    }

    /// Q1 of the security session: macOS writes the same 32 bytes into a Mach message and at the end of a socket pair.
    func testTheTokenOfAMessageIsTheTokenOfTheSocketPair() throws {
        let ports = MachServicePorts(), service = ports.make()
        XCTAssertTrue(ports.setSlot(service))
        defer { _ = ports.setSlot(0) }
        let asker = try Asker(Asker.asks)
        defer { asker.end() }
        let token = try XCTUnwrap(ports.question())
        XCTAssertEqual(token.count, 32)
        XCTAssertEqual(token, PortKeeper.systemPeerToken(asker.pipe))
        XCTAssertTrue(try asker.proven().isToken(token))
        XCTAssertTrue(ports.question() == nil, "one question")
    }

    /// Both ends in this process: a service port, laid and asked.
    private func laid(_ ports: MachServicePorts) throws -> UInt32 {
        let service = ports.make()
        guard service != 0, ports.setSlot(service) else { throw Trouble(description: "not laid") }
        addTeardownBlock { _ = MachPorts.setThird(0) }
        return service
    }

    func testTheAskedSideTakesThePortAndAsksItWhoseItIs() throws {
        let (rig, _) = try start(), rights = PracticeRig.rights(rig.task)
        let right = MarkIdentity(pid: rig.identity.pid, version: rig.identity.version)
        for (says, expected) in [(right, MarkPortTaker.Take.right(rig.task)), (MarkIdentity(pid: right.pid, version: right.version &+ 1), .wrongTarget)] {
            let ports = MachServicePorts(), asked = MachAskedPorts(), taker = MarkPortTaker(ports: asked), service = try laid(ports)
            XCTAssertTrue(taker.ask())
            XCTAssertFalse(MachAskedPorts().ask(), "the slot was emptied")
            XCTAssertNotNil(ports.question())
            XCTAssertTrue(ports.answer(rig.task))
            XCTAssertFalse(ports.answer(rig.task), "one answer")
            XCTAssertEqual(taker.take(says), expected)
            if case .right(let port) = expected { asked.giveBack(port) }
            XCTAssertEqual(PracticeRig.rights(rig.task), rights)
            ports.drop(service)
            XCTAssertEqual(PracticeRig.rights(service), 0)
        }
    }

    func testAStrangersQuestionGetsNoPortAndIsToldSo() throws {
        let (rig, _) = try start(), rights = PracticeRig.rights(rig.task)
        let giver = MarkPortGiver(control: rig.task, ports: MachServicePorts())
        XCTAssertTrue(giver.lay())
        let asker = try Asker(["--limit", "60"]), stranger = MachAskedPorts()   // the proven one asks nothing
        defer { asker.end() }
        XCTAssertTrue(stranger.ask())
        XCTAssertTrue(giver.started())
        XCTAssertFalse(giver.give(to: try asker.proven()))
        XCTAssertEqual(stranger.answer(), 0, "the kernel's word that no answer comes")
        XCTAssertEqual(PracticeRig.rights(rig.task), rights)
    }

    /// A message of any form, with what this process puts into it.
    private func post(_ service: mach_port_t, id: mach_msg_id_t, size: Int, remote: Int32 = MACH_MSG_TYPE_COPY_SEND, reply: (port: mach_port_t, kind: Int32)? = nil,
                      descriptor: mach_port_t? = nil) -> kern_return_t {
        withUnsafeTemporaryAllocation(byteCount: 1024, alignment: 8) { buffer in
            memset(buffer.baseAddress!, 0, buffer.count)
            var head = mach_msg_header_t()
            head.msgh_bits = MachMarkMessage.bits(remote, reply?.kind ?? 0) | (descriptor == nil ? 0 : MACH_MSGH_BITS_COMPLEX)
            (head.msgh_size, head.msgh_remote_port, head.msgh_local_port, head.msgh_id) = (mach_msg_size_t(size), service, reply?.port ?? 0, id)
            buffer.storeBytes(of: head, as: mach_msg_header_t.self)
            if let descriptor {
                buffer.storeBytes(of: 1, toByteOffset: 24, as: UInt32.self)
                var port = mach_msg_port_descriptor_t()
                (port.name, port.disposition) = (descriptor, mach_msg_type_name_t(MACH_MSG_TYPE_COPY_SEND))
                buffer.storeBytes(of: port, toByteOffset: 28, as: mach_msg_port_descriptor_t.self)
            }
            return mach_msg(MachMarkMessage.header(buffer), MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(size), 0, 0, 0, 0)
        }
    }

    private func take(_ port: mach_port_t) -> mach_msg_id_t? {
        MachMarkMessage.withRoom { buffer in
            guard MachMarkMessage.take(from: port, into: buffer) == .whole else { return nil }
            return buffer.load(as: mach_msg_header_t.self).msgh_id
        }
    }

    func testAMessageThatIsNoQuestionIsDestroyedWhole() throws {
        let (rig, _) = try start(), ports = MachServicePorts(), service = try laid(ports), rights = PracticeRig.rights(rig.task)
        let reply = try XCTUnwrap(MachPorts.receiver())
        defer { mach_port_destruct(mach_task_self_, reply, 0, 0) }
        let once = (reply, MACH_MSG_TYPE_MAKE_SEND_ONCE), question = MachMarkMessage.question
        let cases: [(String, () -> kern_return_t, Bool)] = [
            ("another number", { self.post(service, id: question + 1, size: 24, reply: once) }, true),
            ("longer", { self.post(service, id: question, size: 28, reply: once) }, true),
            ("longer than the room", { self.post(service, id: question, size: 512, reply: once) }, true),
            ("a port in it", { self.post(service, id: question, size: 40, reply: once, descriptor: rig.task) }, true),
            ("a port in it and the right size", { self.post(service, id: question, size: 40, descriptor: rig.task) }, false),
            ("no way to answer", { self.post(service, id: question, size: 24) }, false),
            ("a right to send often", { self.post(service, id: question, size: 24, reply: (reply, MACH_MSG_TYPE_MAKE_SEND)) }, false),
        ]
        for (name, send, isTold) in cases {
            XCTAssertEqual(send(), MACH_MSG_SUCCESS, name)
            XCTAssertEqual(ports.question(), Data(), name)
            XCTAssertFalse(ports.answer(rig.task), name)
            XCTAssertEqual(PracticeRig.rights(rig.task), rights, name)
            // MACH_NOTIFY_SEND_ONCE: the right to answer was given back.
            XCTAssertEqual(take(reply), isTold ? 71 : nil, name)
            XCTAssertEqual(PracticeRig.rights(reply), 0, name)
        }
        XCTAssertTrue(ports.question() == nil)
        // The practice program's own message with its port, from another process.
        XCTAssertTrue(ports.setSlot(service))
        let child = try MemoryPracticeTests.Practice(["--hand-port"])
        addTeardownBlock { child.kill() }
        XCTAssertTrue(child.ready.hasSuffix(" port handed"), child.ready)
        XCTAssertEqual(ports.question(), Data())
    }

    /// The parser alone, with bits that name a question and a count of ports behind it.
    func testAQuestionWithAPortIsNoneWhateverItsSize() throws {
        let port = try XCTUnwrap(MachPorts.receiver()), reply = try XCTUnwrap(MachPorts.receiver())
        defer { for one in [port, reply] { mach_port_destruct(mach_task_self_, one, 0, 0) } }
        XCTAssertEqual(mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)), KERN_SUCCESS)
        defer { MachPorts.giveBack(port) }
        XCTAssertEqual(post(port, id: MachMarkMessage.question, size: 24, reply: (reply, MACH_MSG_TYPE_MAKE_SEND_ONCE)), MACH_MSG_SUCCESS)
        MachMarkMessage.withRoom { buffer in
            XCTAssertEqual(MachMarkMessage.take(from: port, into: buffer), .whole)
            let message = UnsafeRawBufferPointer(buffer)
            XCTAssertNotNil(MachMarkMessage.readQuestion(message))
            let head = message.load(as: mach_msg_header_t.self)
            var other = head
            other.msgh_bits |= MACH_MSGH_BITS_COMPLEX
            buffer.storeBytes(of: other, as: mach_msg_header_t.self)
            XCTAssertTrue(MachMarkMessage.readQuestion(message) == nil)
            buffer.storeBytes(of: head, as: mach_msg_header_t.self)
            mach_msg_destroy(MachMarkMessage.header(buffer))
        }
    }

    /// The same question, received without asking for the token: the kernel's trailer is shorter then.
    func testAShortTrailerHasNoToken() throws {
        let port = try XCTUnwrap(MachPorts.receiver()), reply = try XCTUnwrap(MachPorts.receiver())
        defer { for one in [port, reply] { mach_port_destruct(mach_task_self_, one, 0, 0) } }
        XCTAssertEqual(mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)), KERN_SUCCESS)
        defer { MachPorts.giveBack(port) }
        XCTAssertEqual(post(port, id: MachMarkMessage.question, size: 24, reply: (reply, MACH_MSG_TYPE_MAKE_SEND_ONCE)), MACH_MSG_SUCCESS)
        MachMarkMessage.withRoom { buffer in
            memset(buffer.baseAddress!, 0, buffer.count)
            XCTAssertEqual(mach_msg(MachMarkMessage.header(buffer), MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 256, port, 0, 0), MACH_MSG_SUCCESS)
            XCTAssertLessThan(buffer.load(fromByteOffset: 28, as: UInt32.self), 52)
            XCTAssertTrue(MachMarkMessage.readQuestion(UnsafeRawBufferPointer(buffer)) == nil)
            mach_msg_destroy(MachMarkMessage.header(buffer))
        }
    }

    func testAFullPortAndADeadAskerAreNeverWaitedFor() throws {
        let (rig, _) = try start(), ports = MachServicePorts(), service = try laid(ports)
        var asked: [MachAskedPorts] = []
        // The kernel keeps five messages of a port.
        for _ in 0..<5 {
            asked.append(MachAskedPorts())
            XCTAssertTrue(ports.setSlot(service))
            XCTAssertEqual(asked.last?.ask(), true)
        }
        let rights = PracticeRig.rights(service)
        XCTAssertTrue(ports.setSlot(service))
        XCTAssertFalse(MachAskedPorts().ask())
        XCTAssertEqual(PracticeRig.rights(service), rights)
        XCTAssertEqual(ports.question()?.count, 32)
        XCTAssertEqual(ports.question()?.count, 32)
        XCTAssertEqual(asked.first?.answer(), 0, "the answer goes to the question taken last")
        weak var second = asked.dropFirst().first
        XCTAssertFalse(MachPorts.isDead(ports.reply))
        asked = []
        XCTAssertTrue(second == nil)
        XCTAssertTrue(MachPorts.isDead(ports.reply), "the asker's port ended with it")
        let control = PracticeRig.rights(rig.task)
        XCTAssertFalse(ports.answer(rig.task))
        XCTAssertEqual(PracticeRig.rights(rig.task), control)
    }

    func testOnlyTheServicePortLiesInTheSlot() throws {
        let (rig, _) = try start(), ports = MachServicePorts()
        XCTAssertFalse(ports.setSlot(rig.task))
        let service = ports.make()
        XCTAssertFalse(ports.setSlot(rig.task))
        XCTAssertEqual(ports.make(), 0, "one service port")
        XCTAssertTrue(ports.setSlot(service))
        func third() throws -> mach_port_t {
            let slots = try XCTUnwrap(MachPorts.registered())
            slots.forEach(MachPorts.giveBack)
            return try XCTUnwrap(slots.last)
        }
        XCTAssertEqual(try third(), service)
        XCTAssertTrue(ports.setSlot(0))
        XCTAssertEqual(try third(), 0)
    }

    /// What a tool in the wrong hands could send instead of the port.
    func testAnAnswerThatIsNoneAndAPortThatIsNoProgram() throws {
        let (rig, _) = try start(), rights = PracticeRig.rights(rig.task), silent = MachServicePorts(), plain = silent.make()
        for (id, port, isAnswer) in [(MachMarkMessage.answer + 1, rig.task, false), (MachMarkMessage.answer, plain, true)] {
            let asked = MachAskedPorts(), service = try XCTUnwrap(MachPorts.receiver())
            defer { mach_port_destruct(mach_task_self_, service, 0, 0) }
            XCTAssertEqual(mach_port_insert_right(mach_task_self_, service, service, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)), KERN_SUCCESS)
            XCTAssertTrue(MachPorts.setThird(service))
            XCTAssertTrue(asked.ask())
            MachPorts.giveBack(service)
            XCTAssertTrue(asked.answer() == nil, "nothing yet, and no wait")
            let reply = MachMarkMessage.withRoom { buffer -> mach_port_t? in
                guard MachMarkMessage.take(from: service, into: buffer) == .whole else { return nil }
                return MachMarkMessage.readQuestion(UnsafeRawBufferPointer(buffer))?.reply
            }
            XCTAssertEqual(post(try XCTUnwrap(reply), id: id, size: 40, remote: MACH_MSG_TYPE_MOVE_SEND_ONCE, descriptor: port), MACH_MSG_SUCCESS)
            XCTAssertEqual(asked.answer(), isAnswer ? port : 0)
            XCTAssertNil(asked.identity(of: port == plain ? plain : 0), "asked of nobody who could keep us waiting")
            if isAnswer { asked.giveBack(port) }
        }
        XCTAssertEqual(PracticeRig.rights(rig.task), rights)
        XCTAssertEqual(PracticeRig.rights(plain), 1)
    }
}
