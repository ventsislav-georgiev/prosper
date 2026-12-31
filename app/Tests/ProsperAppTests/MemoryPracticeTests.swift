import Darwin
import Foundation
import XCTest

/// #3049: the practice program (Sources/MemoryPractice/main.c), started as this test's own child from the build folder
/// and ended by its own process. Nothing here touches another process: the one memory write from outside goes through the
/// port the child itself handed over, after a check that the port is that child's.
final class MemoryPracticeTests: XCTestCase {

    // MARK: the child

    struct Trouble: Error, CustomStringConvertible { let description: String }

    /// One running practice program. Its pipes are its own: Foundation's Process passes no other file on to a child.
    final class Practice: @unchecked Sendable {   // used by one test, on its own thread; ProcessMemoryMachTests too
        let process = Process()
        private let input = Pipe(), output = Pipe(), ended = DispatchSemaphore(value: 0)
        private var kept = Data()
        private(set) var ready = ""

        static var program: URL {
            Bundle(for: MemoryPracticeTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("MemoryPractice")
        }

        init(_ arguments: [String], waits: Bool = true) throws {
            guard FileManager.default.isExecutableFile(atPath: Self.program.path) else {
                throw Trouble(description: "no MemoryPractice in the build folder")
            }
            process.executableURL = Self.program
            process.arguments = arguments
            process.standardInput = input
            process.standardOutput = output
            process.terminationHandler = { [ended] _ in ended.signal() }
            // A write to a child that has ended is an error here, never a signal that ends the test run.
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Trouble(description: "F_SETNOSIGPIPE") }
            try process.run()
            if waits { ready = try line() }
        }

        var pid: pid_t { process.processIdentifier }

        func send(_ text: String) throws { try input.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
        func send(raw: [UInt8]) throws { try input.fileHandleForWriting.write(contentsOf: Data(raw)) }
        func ask(_ command: String) throws -> String {
            try send(command + "\n")
            return try line()
        }

        /// The next answer line; an error when none comes in 10 s or the child has ended.
        func line() throws -> String {
            let fd = output.fileHandleForReading.fileDescriptor
            let end = Date(timeIntervalSinceNow: 10)
            while true {
                if let at = kept.firstIndex(of: 10) {
                    let line = String(decoding: kept[kept.startIndex..<at], as: UTF8.self)
                    kept = Data(kept[kept.index(after: at)...])
                    return line
                }
                let left = end.timeIntervalSinceNow
                guard left > 0 else { throw Trouble(description: "no answer in 10 s") }
                var wait = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                guard poll(&wait, 1, Int32(left * 1000) + 1) > 0 else { continue }
                var chunk = [UInt8](repeating: 0, count: 4096)
                let n = read(fd, &chunk, chunk.count)
                guard n > 0 else { throw Trouble(description: "the program has ended") }
                kept.append(contentsOf: chunk.prefix(n))
            }
        }

        func closeInput() { try? input.fileHandleForWriting.close() }
        func closeOutput() { try? output.fileHandleForReading.close() }

        /// Whether it has ended within `seconds`.
        func ends(within seconds: Double = 10) -> Bool {
            guard ended.wait(timeout: .now() + seconds) == .success else { return false }
            ended.signal()   // so that a later question gets the same answer
            process.waitUntilExit()
            return true
        }

        /// Ends the own child by its recorded pid, and only while it runs.
        func kill() {
            if process.isRunning { _ = Darwin.kill(pid, SIGKILL) }
        }
    }

    private func start(_ arguments: String..., waits: Bool = true) throws -> Practice {
        let child = try Practice(arguments, waits: waits)
        addTeardownBlock { child.kill() }
        return child
    }

    private struct Entry { let type: String, size: Int, address: UInt64 }

    private static func hex(_ text: Substring) -> UInt64? { text.hasPrefix("0x") ? UInt64(text.dropFirst(2), radix: 16) : nil }

    private func entries(_ child: Practice) throws -> [String: Entry] {
        let line = try child.ask("list")
        XCTAssertTrue(line.hasPrefix("ok "), line)
        var found: [String: Entry] = [:]
        for part in line.dropFirst(3).components(separatedBy: " | ") {
            let words = part.split(separator: " ")
            guard words.count >= 4, let size = Int(words[2]), let address = Self.hex(words[3]) else { throw Trouble(description: "a bad entry: \(part)") }
            found[String(words[0])] = Entry(type: String(words[1]), size: size, address: address)
        }
        return found
    }

    /// The number in "ok NAME NUMBER".
    private func number(_ child: Practice, _ name: String) throws -> Int {
        let line = try child.ask("say \(name)")
        guard let n = line.split(separator: " ").last.flatMap({ Int($0) }) else { throw Trouble(description: line) }
        return n
    }

    /// Asks until the number passes `limit`, for at most 10 s.
    private func waitUntil(_ child: Practice, _ name: String, passes limit: Int) throws -> Int {
        let end = Date(timeIntervalSinceNow: 10)
        while true {
            let n = try number(child, name)
            if n > limit || Date() > end { return n }
            usleep(5000)
        }
    }

    private static let firstValues = ["i8 11", "i16 1111", "i32 111111", "i64 1111111111111", "float 1.5", "double 2.25", "text practice", "chain 777"]

    private func assertUntouched(_ child: Practice, _ note: String) throws {
        for value in Self.firstValues {
            let name = value.prefix { $0 != " " }
            XCTAssertEqual(try child.ask("say \(name)"), "ok \(value)", note)
        }
    }

    // MARK: lifecycle

    func testAChildStoppedDuringItsStartIsGone() throws {
        let child = try start("--hand-port", waits: false)
        child.kill()
        XCTAssertTrue(child.ends())
        XCTAssertEqual(child.process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.process.terminationStatus, SIGKILL)
    }

    func testQuitEndsItAndALaterCommandIsAnErrorForTheParent() throws {
        let child = try start()
        XCTAssertEqual(try child.ask("quit"), "ok quit")
        XCTAssertTrue(child.ends())
        XCTAssertEqual(child.process.terminationReason, .exit)
        XCTAssertEqual(child.process.terminationStatus, 0)
        XCTAssertThrowsError(try child.ask("say i8"))
    }

    func testTheEndOfItsInputEndsItAlsoWhileAValueRises() throws {
        let child = try start()
        XCTAssertEqual(try child.ask("rise i32 1"), "ok rise i32 1")
        try child.send("say i8")   // half a line: the parent went away in the middle of it
        child.closeInput()
        XCTAssertTrue(child.ends())
        XCTAssertEqual(child.process.terminationReason, .exit)
        XCTAssertEqual(child.process.terminationStatus, 0)
        XCTAssertThrowsError(try child.line(), "half a line is not answered")
    }

    func testAParentGoneAtBothEndsEndsIt() throws {
        let child = try start()
        try child.send("list\n")
        child.closeOutput()
        child.closeInput()
        XCTAssertTrue(child.ends())
    }

    func testTheTimeLimitEndsItWithItsInputStillOpen() throws {
        let child = try start("--limit", "1")
        XCTAssertTrue(child.ready.contains(" limit 1 "), child.ready)
        XCTAssertTrue(child.ends())
        XCTAssertEqual(child.process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(child.process.terminationStatus, SIGALRM)
    }

    func testTheLimitIsTwoMinutesAndABadStartValueStartsNothing() throws {
        let child = try start()
        XCTAssertEqual(child.ready, "ready \(child.pid) page \(getpagesize()) limit 120 port kept")
        for bad in [["--limit", "0"], ["--limit", "3601"], ["--limit", "x"], ["--limit"], ["--other"]] {
            let refused = try Practice(bad)
            addTeardownBlock { refused.kill() }
            XCTAssertTrue(refused.ready.hasPrefix("error "), "\(bad): \(refused.ready)")
            XCTAssertTrue(refused.ends(), "\(bad)")
            XCTAssertEqual(refused.process.terminationStatus, 2, "\(bad)")
        }
    }

    func testAChildKilledWhileAPageIsUnreadableIsGoneAndTheNextStartsFresh() throws {
        let child = try start()
        XCTAssertTrue(try child.ask("region 2").hasPrefix("ok region 2 "))
        XCTAssertTrue(try child.ask("hide 1").hasSuffix(" no-access unread"))
        child.kill()
        XCTAssertTrue(child.ends())
        XCTAssertEqual(child.process.terminationStatus, SIGKILL)
        let next = try start()
        XCTAssertEqual(try next.ask("page 1"), "error no such page")
        XCTAssertTrue(try next.ask("region 2").hasPrefix("ok region 2 "))
    }

    func testTwoAtOnceDoNotDisturbEachOther() throws {
        let one = try start(), two = try start()
        XCTAssertNotEqual(one.pid, two.pid)
        XCTAssertEqual(try one.ask("set i32 5"), "ok i32 5")
        XCTAssertEqual(try one.ask("rise i16 1"), "ok rise i16 1")
        XCTAssertGreaterThan(try waitUntil(one, "i16", passes: 1115), 1115)
        try assertUntouched(two, "the other one")
        one.closeInput()
        XCTAssertTrue(one.ends())
        XCTAssertEqual(try two.ask("say i32"), "ok i32 111111", "it outlives the first")
    }

    // MARK: values

    func testTheListNamesEveryValueWithTypeSizeAndAddress() throws {
        let child = try start()
        let found = try entries(child)
        let expected: [String: (String, Int)] = [
            "i8": ("int8", 1), "i16": ("int16", 2), "i32": ("int32", 4), "i64": ("int64", 8), "float": ("float", 4),
            "double": ("double", 8), "text": ("utf8", 64), "chain": ("int32", 4), "beat": ("int64", 8), "base": ("pointer", 8),
        ]
        XCTAssertEqual(Set(found.keys), Set(expected.keys))
        for (name, want) in expected {
            XCTAssertEqual(found[name]?.type, want.0, name)
            XCTAssertEqual(found[name]?.size, want.1, name)
            XCTAssertNotEqual(found[name]?.address ?? 0, 0, name)
        }
        XCTAssertEqual(Set(found.values.map(\.address)).count, expected.count, "each has a place of its own")
        XCTAssertTrue(try child.ask("list").hasSuffix(" +0x10 +0x18"), "the two steps from base to chain")
        try assertUntouched(child, "at the start")
    }

    func testSetAndAddChangeAValueAndSayReadsIt() throws {
        let child = try start()
        for (command, answer) in [
            ("set i8 -128", "ok i8 -128"), ("add i8 255", "error i8 does not take that"), ("add i8 -1", "error i8 stays as it is"),
            ("add i8 28", "ok i8 -100"), ("set i8 128", "error i8 does not take that"),
            ("set i16 32767", "ok i16 32767"), ("add i16 1", "error i16 stays as it is"),
            ("add i32 -111112", "ok i32 -1"),
            ("set i64 9223372036854775807", "ok i64 9223372036854775807"), ("add i64 1", "error i64 stays as it is"),
            ("set i64 9223372036854775808", "error i64 does not take that"),
            ("set float 0.1", "ok float 0.100000001"), ("add float 1", "ok float 1.10000002"), ("set float 1e39", "error float does not take that"),
            ("set double -0.5", "ok double -0.5"), ("add double 1", "ok double 0.5"), ("set double 1x", "error double does not take that"),
            ("set text Здравей, two  words", "ok text Здравей, two  words"), ("add text x", "error text stays as it is"),
            ("set chain 5", "ok chain 5"), ("add chain -6", "ok chain -1"),
        ] {
            XCTAssertEqual(try child.ask(command), answer, command)
        }
        for value in ["i8 -100", "i16 32767", "i32 -1", "i64 9223372036854775807", "float 1.10000002", "double 0.5", "text Здравей, two  words", "chain -1"] {
            XCTAssertEqual(try child.ask("say \(value.prefix { $0 != " " })"), "ok \(value)")
        }
        XCTAssertEqual(try child.ask("set text " + String(repeating: "a", count: 63)), "ok text " + String(repeating: "a", count: 63))
        XCTAssertEqual(try child.ask("set text " + String(repeating: "b", count: 64)), "error text does not take that")
        try child.send(raw: Array("set text ".utf8) + [0xFF, 0xFE, 10])
        XCTAssertEqual(try child.line(), "error text does not take that", "not UTF-8")
        XCTAssertEqual(try child.ask("set text "), "ok text ")
    }

    func testAValueRisesUntilStop() throws {
        let child = try start()
        XCTAssertEqual(try child.ask("rise i32 2"), "ok rise i32 2")
        XCTAssertGreaterThan(try waitUntil(child, "i32", passes: 111_120), 111_120)
        XCTAssertEqual(try child.ask("stop"), "ok stop")
        let held = try number(child, "i32")
        usleep(60_000)
        XCTAssertEqual(try number(child, "i32"), held, "stopped")
        // A second rise takes the place of the first, and one at its highest value stays there.
        XCTAssertEqual(try child.ask("rise i32 1"), "ok rise i32 1")
        XCTAssertEqual(try child.ask("set i8 125"), "ok i8 125")
        XCTAssertEqual(try child.ask("rise i8 1"), "ok rise i8 1")
        let atSwitch = try number(child, "i32")
        XCTAssertEqual(try waitUntil(child, "i8", passes: 126), 127)
        usleep(30_000)
        XCTAssertEqual(try number(child, "i8"), 127)
        XCTAssertEqual(try number(child, "i32"), atSwitch)
    }

    func testTheSecondThreadWritesItsOwnValue() throws {
        let child = try start()
        let first = try number(child, "beat")
        XCTAssertGreaterThan(try waitUntil(child, "beat", passes: first + 1), first + 1)
        for command in ["set beat 1", "add beat 1", "rise beat 1"] {
            XCTAssertEqual(try child.ask(command), "error beat belongs to the second thread")
        }
        try assertUntouched(child, "it writes nothing else")
    }

    func testAnswerSaysWhatTheFunctionReturnsAndWhereItLies() throws {
        let child = try start()
        let words = try child.ask("answer").split(separator: " ")
        XCTAssertEqual(words.prefix(3), ["ok", "answer", "42"])
        XCTAssertNotEqual(words.last.flatMap(Self.hex) ?? 0, 0)
    }

    func testALineThatIsNoCommandGivesAnErrorAndChangesNothing() throws {
        let child = try start()
        for line in ["", " ", "nothing", "QUIT", "quit now", "list i8", "set", "set i8", "set i8 ", "set i8 5 6", "set  i8 5", "set i8 +5", "set i8 0x5",
                     "set none 5", "add i8", "say", "say none", "rise i32", "rise i32 0", "rise i32 60001", "rise float 1", "stop i32",
                     "region", "region 0", "region -1", "region 524289", "hide 0", "page 0", "answer 43", "room 1", "again i8", String(repeating: "x", count: 5000)] {
            let answer = try child.ask(line)
            XCTAssertTrue(answer.hasPrefix("error "), "\(line.prefix(20)): \(answer)")
        }
        try child.send(raw: Array("set i8 5".utf8) + [0, 10])
        XCTAssertTrue(try child.line().hasPrefix("error "), "a zero byte")
        try assertUntouched(child, "after bad lines")
    }

    // MARK: the region

    func testPagesOfTheRegionAreHiddenLockedAndGivenBack() throws {
        let child = try start()
        let made = try child.ask("region 4").split(separator: " ")
        let base = try XCTUnwrap(made.last.flatMap(Self.hex)), size = UInt64(getpagesize())
        func page(_ k: UInt64, _ state: String, reads: Bool = true) -> String {
            "ok page \(k) 0x\(String(base + k * size, radix: 16)) \(state) "
                + (reads ? "0x\(String(0x5052_4143_0000_0000 + k * size, radix: 16))" : "unread")
        }
        for k in UInt64(0)..<4 { XCTAssertEqual(try child.ask("page \(k)"), page(k, "read-write")) }
        XCTAssertEqual(try child.ask("hide 1"), page(1, "no-access", reads: false))
        XCTAssertEqual(try child.ask("lock 2"), page(2, "read-only"))
        let dropped = try child.ask("drop 3")   // the place is free: something else may already lie there
        XCTAssertTrue([page(3, "gone", reads: false), page(3, "reused", reads: false)].contains(dropped), dropped)
        XCTAssertEqual(try child.ask("page 0"), page(0, "read-write"), "the neighbour keeps its content")
        XCTAssertEqual(try child.ask("lock 1"), page(1, "read-only"), "a hidden page kept its content")
        for command in ["drop 3", "hide 3", "lock 3"] { XCTAssertEqual(try child.ask(command), "error page 3 is gone") }
        XCTAssertEqual(try child.ask("page 4"), "error no such page")
        XCTAssertEqual(try child.ask("region 1"), "error there is a region already")
    }

    /// #3420: an exec of itself: the same process, all values new, the room at the same address, and the old time limit.
    func testAgainStartsItsOwnFileAnewInTheSameProcess() throws {
        let child = try start("--limit", "100")
        XCTAssertEqual(try child.ask("room"), "ok room 0x300000000000 0x524f4f4d00000000")
        XCTAssertEqual(try child.ask("room"), "ok room 0x300000000000 0x524f4f4d00000000", "made once")
        for _ in 0..<2 {
            XCTAssertEqual(try child.ask("set i32 5"), "ok i32 5")
            XCTAssertEqual(try child.ask("again"), "ready \(child.pid) page \(getpagesize()) limit 100 port kept")
            try assertUntouched(child, "a new start")
            XCTAssertEqual(try child.ask("room"), "ok room 0x300000000000 0x524f4f4d00000000")
        }
        XCTAssertEqual(try child.ask("quit"), "ok quit")
        XCTAssertTrue(child.ends())
    }

    // MARK: the handed port

    /// A receive port of this test in the third registered slot while `body` starts a child; the slots are put back.
    private func withGiftPort<T>(_ body: (mach_port_t) throws -> T) throws -> T {
        var gift = mach_port_t(MACH_PORT_NULL)
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &gift) == KERN_SUCCESS else { throw Trouble(description: "no port") }
        defer { mach_port_mod_refs(mach_task_self_, gift, MACH_PORT_RIGHT_RECEIVE, -1) }
        guard mach_port_insert_right(mach_task_self_, gift, gift, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            throw Trouble(description: "no send right")
        }
        defer { mach_port_deallocate(mach_task_self_, gift) }
        return try withThirdSlot(gift) { try body(gift) }
    }

    /// This port, or none, in the third registered slot of the test process while `body` runs; the slots are put back.
    private func withThirdSlot<T>(_ port: mach_port_t, _ body: () throws -> T) throws -> T {
        var list: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        guard mach_ports_lookup(mach_task_self_, &list, &count) == KERN_SUCCESS, let found = list, count == 3 else { throw Trouble(description: "no slots") }
        var slots = [found[0], found[1], found[2]]
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: found), vm_size_t(3 * MemoryLayout<mach_port_t>.stride))
        let before = slots
        slots[2] = port
        guard mach_ports_register(mach_task_self_, &slots, 3) == KERN_SUCCESS else { throw Trouble(description: "not registered") }
        defer {
            var old = before
            mach_ports_register(mach_task_self_, &old, 3)
        }
        return try body()
    }

    /// The task port a child sent to `gift`; nil when no message lies there after `milliseconds`.
    private func taken(from gift: mach_port_t, milliseconds: UInt32) -> mach_port_t? {
        // The message: header (24 bytes), descriptor count (4), one port descriptor (12, the name first), then a trailer.
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 256, alignment: 8)
        defer { buffer.deallocate() }
        memset(buffer, 0, 256)
        let head = buffer.assumingMemoryBound(to: mach_msg_header_t.self)
        guard mach_msg(head, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 256, gift, milliseconds, mach_port_t(MACH_PORT_NULL)) == MACH_MSG_SUCCESS,
              head.pointee.msgh_id == 3049, buffer.load(fromByteOffset: 24, as: UInt32.self) == 1 else { return nil }
        return buffer.load(fromByteOffset: 28, as: mach_port_t.self)
    }

    func testAWriteThroughTheHandedPortIsSeenAndThePortIsHandedOnce() throws {
        try withGiftPort { gift in
            let child = try start("--hand-port")
            XCTAssertTrue(child.ready.hasSuffix(" port handed"), child.ready)
            let task = try XCTUnwrap(taken(from: gift, milliseconds: 5000), "the child sent no port")
            defer { mach_port_deallocate(mach_task_self_, task) }
            var owner: pid_t = 0
            guard pid_for_task(task, &owner) == KERN_SUCCESS, owner == child.pid else { throw Trouble(description: "not the port of this child") }
            let address = try XCTUnwrap(try entries(child)["i32"]?.address)
            var value: Int32 = 20_491
            let rc = withUnsafeMutablePointer(to: &value) { mach_vm_write(task, address, vm_offset_t(bitPattern: $0), 4) }
            XCTAssertEqual(rc, KERN_SUCCESS)
            XCTAssertEqual(try child.ask("say i32"), "ok i32 20491")
            XCTAssertTrue(taken(from: gift, milliseconds: 200) == nil, "a second taking finds nothing")
            // A chain bent from outside is an answer, not a crash.
            let base = try XCTUnwrap(try entries(child)["base"]?.address)
            var nowhere: UInt64 = 8
            XCTAssertEqual(withUnsafeMutablePointer(to: &nowhere) { mach_vm_write(task, base, vm_offset_t(bitPattern: $0), 8) }, KERN_SUCCESS)
            XCTAssertEqual(try child.ask("say chain"), "error chain cannot be read")
            XCTAssertEqual(try child.ask("set chain 1"), "error chain stays as it is")
        }
    }

    func testWithoutTheSwitchNoPortIsHandedAndWithoutATakerNoneIsSent() throws {
        try withGiftPort { gift in
            let child = try start()
            XCTAssertTrue(child.ready.hasSuffix(" port kept"), child.ready)
            XCTAssertTrue(taken(from: gift, milliseconds: 200) == nil)
        }
        // Emptied first: another test may have left a port in the third slot. Never sent to launchd's in the first.
        try withThirdSlot(mach_port_t(MACH_PORT_NULL)) {
            let child = try start("--hand-port")
            XCTAssertTrue(child.ready.hasSuffix(" port not-taken"), child.ready)
            XCTAssertEqual(try child.ask("say i8"), "ok i8 11")
        }
    }
}
