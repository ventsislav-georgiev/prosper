import Darwin
@testable import ProcessHelperCore
import XCTest

/// #3199: the calls as numbers, and the check of the one program a call names.
final class ProcessHelperCallTests: XCTestCase {
    private let ref = ProcessRef(pid: 70, uniqueID: 1 << 40, pidVersion: -5)
    private var all: [HelperCall] {
        [.processNumbers, .processDetails(ref), .processArguments(ref), .openFiles(ref), .sockets(ref), .threads(ref),
         .memoryMap(ref, filesOnly: true), .memoryMap(ref, filesOnly: false), .whoHasFile(device: -3, inode: .max), .connections, .diskTrace, .endDiskTrace, .threadOwners]
    }

    func testEachCallComesBackFromItsNumbers() {
        XCTAssertEqual(Set(all.map(\.name)), Set(HelperCall.Name.allCases), "control: every call is here")
        for call in all {
            XCTAssertEqual(HelperCall(groups: 1, number: call.name.rawValue, values: call.values), call)
        }
    }

    func testAnUnknownGroupOrCallIsRefused() {
        for groups: UInt32 in [0, 2, 3, 5, 1 << 31, .max] {
            XCTAssertNil(HelperCall(groups: groups, number: 1, values: []), "\(groups)")
        }
        for number: UInt32 in [0, 13, 14, 256, .max] {
            for values in [[], [1, 2], [70, 1, 1], [70, 1, 1, 1]] as [[UInt64]] {
                XCTAssertNil(HelperCall(groups: 1, number: number, values: values), "\(number)")
            }
        }
    }

    func testValuesThatDoNotFitAreRefused() {
        for call in all {
            XCTAssertNil(HelperCall(groups: 1, number: call.name.rawValue, values: call.values + [0]), "one too many: \(call)")
            if !call.values.isEmpty { XCTAssertNil(HelperCall(groups: 1, number: call.name.rawValue, values: call.values.dropLast()), "one too few: \(call)") }
        }
        let map = HelperCall.Name.memoryMap.rawValue, details = HelperCall.Name.processDetails.rawValue
        XCTAssertNil(HelperCall(groups: 1, number: map, values: [70, 1, 1, 2]), "no Bool")
        XCTAssertNil(HelperCall(groups: 1, number: details, values: [1 << 31, 1, 1]), "no pid")
        XCTAssertNil(HelperCall(groups: 1, number: details, values: [.max, 1, 1]), "no pid")
        XCTAssertNil(HelperCall(groups: 1, number: details, values: [70, 1, 1 << 32]), "no version")
        XCTAssertNil(HelperCall(groups: 1, number: HelperCall.Name.whoHasFile.rawValue, values: [1 << 32, 1]), "no device")
        XCTAssertEqual(HelperCall.processDetails(ProcessRef(pid: -1, uniqueID: 1, pidVersion: 1)).values, [0, 1, 1])
    }

    /// The table of the design (3.2); entries and bytes it does not name are ours.
    func testTheLimits() {
        let want: [HelperCall.Name: (Int, Int, UInt64)] = [
            .processNumbers: (8_192, 2 << 20, 500_000_000), .processDetails: (1, 16 << 10, 0), .processArguments: (65_536, 256 << 10, 0),
            .openFiles: (10_000, 4 << 20, 0), .sockets: (10_000, 4 << 20, 0), .threads: (4_096, 1 << 20, 0),
            .memoryMap: (50_000, 8 << 20, 0), .whoHasFile: (1_024, 32 << 10, 0), .connections: (50_000, 4 << 20, 1_000_000_000),
            .diskTrace: (2, 4 << 20 + 24, 500_000_000), .endDiskTrace: (0, 0, 0), .threadOwners: (8_192, 2 << 20, 500_000_000),
        ]
        for name in HelperCall.Name.allCases {
            let limits = name.limits
            XCTAssertTrue(want[name].map { $0 == (limits.entries, limits.bytes, limits.gap) } ?? false, "\(name): \(limits)")
        }
    }

    // MARK: the program

    func testOnlyTheSameStartIsTheSameProgram() {
        func check(_ look: ProcessRef.Look) -> HelperResult { ref.check(ours: 9) { pid in XCTAssertEqual(pid, 70); return look } }
        XCTAssertEqual(check(.found(ref)), .done)
        XCTAssertEqual(check(.found(ProcessRef(pid: 70, uniqueID: ref.uniqueID, pidVersion: -4))), .gone, "after an exec")
        XCTAssertEqual(check(.found(ProcessRef(pid: 70, uniqueID: 7, pidVersion: -5))), .gone, "its pid is another program's")
        XCTAssertEqual(check(.found(ProcessRef(pid: 71, uniqueID: ref.uniqueID, pidVersion: -5))), .gone, "an answer about another pid")
        XCTAssertEqual(check(.none), .gone)
        XCTAssertEqual(check(.unreadable), .unreadable)
    }

    func testThePidsThatAreNeverAskedFor() {
        for pid: Int32 in [.min, -1, 0, 1, 9] {
            let ref = ProcessRef(pid: pid, uniqueID: 1, pidVersion: 1)
            XCTAssertEqual(ref.check(ours: 9) { _ in XCTFail("not looked at"); return .found(ref) }, .notAllowed, "\(pid)")
        }
        let two = ProcessRef(pid: 2, uniqueID: 1, pidVersion: 1)
        XCTAssertEqual(two.check(ours: 9) { _ in .found(two) }, .done)
    }

    func testWhatWasReadOfAnotherProgramIsDropped() {
        var now = ProcessRef.Look.found(ref), work = 0
        func read(_ value: Int?, then next: ProcessRef.Look) -> (HelperResult, Int?) {
            ref.read(ours: 9, { _ in now }) { work += 1; now = next; return value }
        }
        XCTAssertTrue(read(5, then: .found(ref)) == (.done, 5))
        XCTAssertTrue(read(nil, then: .found(ref)) == (.unreadable, nil))
        XCTAssertTrue(read(5, then: .unreadable) == (.unreadable, nil))
        now = .found(ref)
        XCTAssertTrue(read(5, then: .none) == (.gone, nil), "changed while it was read")
        XCTAssertEqual(work, 4)
        XCTAssertTrue(read(5, then: .none) == (.gone, nil))
        XCTAssertEqual(work, 4, "gone before: nothing is read")
    }

    // MARK: the kernel, on this test and its own children

    /// The pid version by the private record is the one in the public audit token.
    func testTheRecordOfThisProcess() throws {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let got = withUnsafeMutablePointer(to: &token) { place in
            place.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        XCTAssertEqual(got, KERN_SUCCESS)
        guard case .found(let now) = ProcessRef.live(getpid()) else { return XCTFail("\(ProcessRef.live(getpid()))") }
        XCTAssertEqual(now.pid, getpid())
        XCTAssertEqual(UInt32(bitPattern: now.pidVersion), token.val.7)
        XCTAssertEqual(ProcessRef.live(getpid()), .found(now), "the same twice")
        XCTAssertEqual(ProcessRef.live(.max), .none)
    }

    func testARecordOfAnotherShapeIsUnreadable() {
        func record(_ uniqueID: UInt64, _ version: Int32, size: Int = 56) -> [UInt8] {
            var bytes = [UInt8](repeating: 9, count: 128)
            bytes.replaceSubrange(16..<24, with: withUnsafeBytes(of: uniqueID) { Array($0) })
            bytes.replaceSubrange(32..<36, with: withUnsafeBytes(of: version) { Array($0) })
            return Array(bytes.prefix(size))
        }
        XCTAssertEqual(ProcessRef.found(70, record(ref.uniqueID, -5)), .found(ref))
        for size in [1, 35, 55, 57, 64, 128] { XCTAssertEqual(ProcessRef.found(70, record(7, 3, size: size)), .unreadable, "\(size) bytes") }
        XCTAssertEqual(ProcessRef.found(70, record(0, 3)), .unreadable)
        XCTAssertEqual(ProcessRef.found(70, record(7, 0)), .unreadable)
    }

    /// Our own practice program: macOS tells the environment of this one, and not that of its own programs.
    func testTheEnvironmentOfAChildStaysBehind() throws {
        let program = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("MemoryPractice").path
        let child = try ProcessHelperChild(program, ["--limit", "60"], environment: ["PRACTICE_SECRET": "hunter2"])
        defer { child.end() }
        XCTAssertEqual(child.line()?.hasPrefix("ready "), true)
        let whole = HelperArguments.live(child.pid) { Data($0) }
        XCTAssertTrue(whole?.range(of: Data("hunter2".utf8)) != nil, "control: the kernel gave it")
        let data = HelperArguments.live(child.pid) { HelperArguments.frame(of: $0) }
        let answer = data.flatMap { HelperFrame.read($0, HelperCall.Name.processArguments.limits) }
        XCTAssertEqual(answer?.entries, [program, "--limit", "60"].map { Data($0.utf8) })
        XCTAssertEqual(answer?.isCut, false)
    }

    /// The shell waits for a line and then becomes `cat`: the same pid and unique id, another version.
    func testAChildThatBecomesAnotherProgram() throws {
        let child = try ProcessHelperChild("/bin/sh", ["-c", "echo a; read x; exec /bin/cat", "tool", "", "two words"])
        defer { child.end() }
        XCTAssertEqual(child.line(), "a")
        guard case .found(let shell) = ProcessRef.live(child.pid) else { return XCTFail("the child is there") }
        XCTAssertEqual(shell.check(ours: getpid(), ProcessRef.live), .done)

        let data = try XCTUnwrap(shell.read(ours: getpid(), ProcessRef.live) { HelperArguments.live(child.pid) { HelperArguments.frame(of: $0) } }.1)
        let answer = HelperFrame.read(data, HelperCall.Name.processArguments.limits)
        XCTAssertEqual(answer?.entries.map { String(decoding: $0, as: UTF8.self) },
                       ["/bin/sh", "-c", "echo a; read x; exec /bin/cat", "tool", "", "two words"])
        XCTAssertEqual(answer?.isCut, false)

        child.say("go\nb\n")   // the shell reads the first line, cat gives the second back
        XCTAssertEqual(child.line(), "b")
        guard case .found(let cat) = ProcessRef.live(child.pid) else { return XCTFail("it is still there") }
        XCTAssertEqual(cat.uniqueID, shell.uniqueID)
        XCTAssertNotEqual(cat.pidVersion, shell.pidVersion)
        XCTAssertEqual(shell.check(ours: getpid(), ProcessRef.live), .gone)
        child.end()
        XCTAssertEqual(cat.check(ours: getpid(), ProcessRef.live), .gone)
    }
}

/// A child of the test. Every wait has an end.
final class ProcessHelperChild {
    private let child = Process(), input = Pipe(), output = Pipe(), ended = DispatchSemaphore(value: 0)
    var pid: Int32 { child.processIdentifier }

    init(_ program: String, _ arguments: [String], environment: [String: String] = [:]) throws {
        child.executableURL = URL(fileURLWithPath: program)
        child.arguments = arguments
        child.environment = environment
        child.standardInput = input
        child.standardOutput = output
        child.terminationHandler = { [ended] _ in ended.signal() }
        try child.run()
    }

    func say(_ text: String) { input.fileHandleForWriting.write(Data(text.utf8)) }

    /// nil: none within 10 s.
    func line() -> String? {
        let end = Date() + 10, file = output.fileHandleForReading.fileDescriptor
        var bytes: [UInt8] = []
        while Date() < end {
            var ready = pollfd(fd: file, events: Int16(POLLIN), revents: 0), byte: UInt8 = 0
            guard poll(&ready, 1, 100) > 0 else { continue }
            guard Darwin.read(file, &byte, 1) == 1 else { return nil }
            if byte == 10 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return nil
    }

    /// Its input closes, and the shell or `cat` ends by itself.
    func end() {
        try? input.fileHandleForWriting.close()
        if child.isRunning, ended.wait(timeout: .now() + 5) != .success { child.terminate() }
    }
}
