import Darwin
import Foundation
@testable import ProcessHelperCore
@testable import ProcessHelperService
@testable import StatsCore
import XCTest

/// #3200: each call of the root helper, on children of the test, as this user. Nothing here is root.
final class ProcessHelperReadsTests: XCTestCase {
    private func ref(_ pid: Int32) throws -> ProcessRef {
        guard case .found(let ref) = ProcessRef.live(pid) else { throw XCTSkip("the child is not there") }
        return ref
    }

    private func entries(_ call: HelperCall, file: StaticString = #filePath, line: UInt = #line) throws -> [Data] {
        let reading = ProcessHelperReads.read(call, person: getuid())
        XCTAssertEqual(reading.result, .done, "errno \(reading.errno)", file: file, line: line)
        return try XCTUnwrap(HelperFrame.read(try XCTUnwrap(reading.data, file: file, line: line), call.name.limits), file: file, line: line).entries
    }

    /// As the app does it: into an empty record, the zeros at the end are not sent.
    private func record<Info>(_ entry: Data, after head: Int, _ empty: Info) -> Info? {
        let rest = entry.dropFirst(head)
        guard entry.count >= head, rest.count <= MemoryLayout<Info>.size else { return nil }
        var info = empty
        withUnsafeMutableBytes(of: &info) { $0.copyBytes(from: rest) }
        return info
    }
    private func number<Value: FixedWidthInteger>(_ entry: Data, _ at: Int, _: Value.Type) -> Value? {
        guard entry.count >= at + MemoryLayout<Value>.size else { return nil }
        return entry.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: Value.self) }
    }
    private func refs(_ entries: [Data]) -> [ProcessRef] {
        entries.compactMap { entry in
            guard let pid = number(entry, 0, Int32.self), let version = number(entry, 4, Int32.self),
                  let id = number(entry, 8, UInt64.self) else { return nil }
            return ProcessRef(pid: pid, uniqueID: id, pidVersion: version)
        }
    }
    private func path<Field>(_ field: Field) -> String { withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }

    /// A shell with this file open as number 3, in /usr/lib. It ends when its input closes.
    private func shell(_ file: String = "/dev/null") throws -> ProcessHelperChild {
        let child = try ProcessHelperChild("/bin/sh", ["-c", "exec 3<\"$1\"; cd /usr/lib; echo a; read x", "tool", file])
        XCTAssertEqual(child.line(), "a")
        return child
    }

    func testNumbers() throws {
        let child = try shell()
        defer { child.end() }
        let ref = try ref(child.pid), all = try entries(.processNumbers)
        let entry = try XCTUnwrap(zip(refs(all), all).first { $0.0 == ref }?.1, "the child is in the list")
        let task = try XCTUnwrap(record(entry, after: 52, proc_taskinfo()))
        XCTAssertEqual(task.pti_threadnum, 1)
        XCTAssertGreaterThan(task.pti_resident_size, 0)
        XCTAssertFalse(refs(all).contains { $0.pid <= 1 || $0.pid == getpid() })

        // The child waits, so its numbers stand nearly still.
        var usage = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(child.pid, RUSAGE_INFO_V6, $0) }
        }
        XCTAssertEqual(rc, 0)
        let numbers = try XCTUnwrap(self.usage(entry))
        XCTAssertEqual(ProcessHelperReads.countsEnergy, ProcessSource.liveCountsEnergy)
        XCTAssertEqual(numbers.state, ProcessSource.liveCountsEnergy ? 2 : 1)
        let direct = [usage.ri_phys_footprint, usage.ri_diskio_bytesread, usage.ri_diskio_byteswritten, numbers.state == 2 ? usage.ri_energy_nj : 0]
        XCTAssertGreaterThan(numbers.values.first ?? 0, 0)
        for (ours, theirs) in zip(numbers.values, direct) {
            XCTAssertLessThan(max(ours, theirs) - min(ours, theirs), 4 << 20, "\(numbers) \(direct)")
        }
    }

    // MARK: usage (#3299)

    private func usage(_ entry: Data) -> (state: UInt32, values: [UInt64])? {
        guard let state = number(entry, 16, UInt32.self) else { return nil }
        let values = [20, 28, 36, 44].compactMap { number(entry, $0, UInt64.self) }
        return values.count == 4 ? (state, values) : nil
    }

    /// Of the kernel only what `ask` says.
    private func made(_ countsEnergy: Bool, _ ask: (Int32) -> Int32) -> (state: UInt32, values: [UInt64], asked: [Int32])? {
        var asked: [Int32] = []
        let bytes = ProcessHelperReads.usage(70, countsEnergy: countsEnergy) { _, version, info in
            asked.append(version)
            (info.ri_phys_footprint, info.ri_diskio_bytesread, info.ri_diskio_byteswritten, info.ri_energy_nj) = (11, 12, 13, 14)
            return ask(version)
        }
        XCTAssertEqual(bytes.count, 36)
        return usage(Data([UInt8](repeating: 9, count: 16) + bytes)).map { ($0.state, $0.values, asked) }
    }

    func testUsageNotReadAndEnergyNotCountedAreNoZeros() throws {
        for (countsEnergy, ask, state, values, asked) in [
            (true, { _ in 0 }, 2, [11, 12, 13, 14], [6]), (false, { _ in 0 }, 1, [11, 12, 13, 0], [6]),
            (true, { $0 == 6 ? EINVAL : 0 }, 1, [11, 12, 13, 0], [6, 4]),
            (true, { _ in EPERM }, 0, [0, 0, 0, 0], [6]), (true, { _ in ESRCH }, 0, [0, 0, 0, 0], [6]), (true, { _ in EINVAL }, 0, [0, 0, 0, 0], [6, 4]),
        ] as [(Bool, (Int32) -> Int32, UInt32, [UInt64], [Int32])] {
            let made = try XCTUnwrap(made(countsEnergy, ask))
            XCTAssertEqual(made.state, state)
            XCTAssertEqual(made.values, values)
            XCTAssertEqual(made.asked, asked)
        }
    }

    private func numbers(_ ask: ProcessHelperReads.AskUsage) throws -> [Data] {
        let limits = HelperCall.Name.processNumbers.limits
        var frame = HelperFrame.Writer(limits)
        XCTAssertEqual(ProcessHelperReads.numbers(getpid(), &frame, ask), 0)
        return try XCTUnwrap(HelperFrame.read(frame.data, limits)).entries
    }

    func testAProgramWhoseUsageIsRefusedStaysInTheList() throws {
        let child = try shell()
        defer { child.end() }
        let ref = try ref(child.pid), all = try numbers { _, _, _ in EPERM }
        let entry = try XCTUnwrap(zip(refs(all), all).first { $0.0 == ref }?.1)
        XCTAssertEqual(usage(entry)?.state, 0)
        XCTAssertEqual(try XCTUnwrap(record(entry, after: 52, proc_taskinfo())).pti_threadnum, 1)
    }

    /// Between the two reads one child ends and another becomes `cat`, whose numbers are not the shell's.
    func testAProgramThatEndsOrChangesBetweenTheTwoReads() throws {
        let ends = try shell(), changes = try ProcessHelperChild("/bin/sh", ["-c", "echo a; read x; exec /bin/cat"])
        defer { ends.end(); changes.end() }
        XCTAssertEqual(changes.line(), "a")
        var seen: Set<Int32> = []
        let all = try numbers { pid, _, _ in
            if pid == ends.pid {
                seen.insert(pid)
                ends.end()
            } else if pid == changes.pid {
                seen.insert(pid)
                changes.say("go\nb\n")
                XCTAssertEqual(changes.line(), "b")
            }
            return 0
        }
        XCTAssertEqual(seen, [ends.pid, changes.pid])
        XCTAssertFalse(refs(all).contains { seen.contains($0.pid) })
        XCTAssertFalse(all.isEmpty)
    }

    // MARK: whose the threads are (#3676)

    private func owners(_ limits: HelperLimits = HelperCall.Name.threadOwners.limits, _ threads: (Int32) -> [UInt64]? = ProcessHelperReads.threadNumbers) throws -> HelperFrame.Answer {
        var frame = HelperFrame.Writer(limits)
        XCTAssertEqual(ProcessHelperReads.threadOwners(getpid(), &frame, threads), 0)
        return try XCTUnwrap(HelperFrame.read(frame.data, limits))
    }

    func testWhoseTheThreadsAre() throws {
        let child = try shell()
        defer { child.end() }
        let ref = try ref(child.pid), all = try entries(.threadOwners)
        let entry = try XCTUnwrap(zip(refs(all), all).first { $0.0 == ref }?.1, "the child is in the list")
        let numbers = try XCTUnwrap(ProcessThreadCalls.live.list(child.pid, 10))
        XCTAssertEqual(numbers.count, 1)
        XCTAssertEqual(entry.count, 40, "the program, its start and one thread: nothing else of it")
        XCTAssertEqual(number(entry, 32, UInt64.self), numbers.first)
        XCTAssertFalse(refs(all).contains { $0.pid <= 1 || $0.pid == getpid() })
        // The other end reads it, and names the program as the lists do.
        let told = OtherThreads(all, isCut: false), id = try ProcessDetailSource.record(child.pid).get().id
        XCTAssertEqual(numbers.first.flatMap { told.owner(of: $0) }, id)
        child.end()
        XCTAssertTrue(numbers.first.flatMap { told.owner(of: $0) } == nil, "it has ended")
    }

    /// While its threads are read one child ends and another becomes `cat`.
    func testThreadsOfAProgramThatEndsOrChangesMeanwhile() throws {
        let ends = try shell(), changes = try ProcessHelperChild("/bin/sh", ["-c", "echo a; read x; exec /bin/cat"])
        defer { ends.end(); changes.end() }
        XCTAssertEqual(changes.line(), "a")
        var seen: Set<Int32> = []
        let all = try owners { pid in
            if pid == ends.pid {
                seen.insert(pid)
                ends.end()
            } else if pid == changes.pid {
                seen.insert(pid)
                changes.say("go\nb\n")
                XCTAssertEqual(changes.line(), "b")
            }
            return [7]
        }
        XCTAssertEqual(seen, [ends.pid, changes.pid])
        XCTAssertFalse(refs(all.entries).contains { seen.contains($0.pid) })
        XCTAssertFalse(all.entries.isEmpty)
    }

    func testTooManyThreadsAreMarkedAsCut() throws {
        let limits = HelperCall.Name.threadOwners.limits
        XCTAssertFalse(try owners().isCut, "this Mac fits")
        let few = try owners(HelperLimits(entries: 2, bytes: limits.bytes, gap: 0))
        XCTAssertEqual(few.entries.count, 2)
        XCTAssertTrue(few.isCut)
        let large = try owners(limits) { _ in [UInt64](repeating: 1, count: limits.bytes / 8) }
        XCTAssertEqual(large.entries.count, 0)
        XCTAssertTrue(large.isCut)
        XCTAssertTrue(try owners { _ in nil }.entries.isEmpty, "refused: left out")
    }

    /// The numbers of the threads and never their addresses, which macOS has under a name of nearly the same letters.
    func testThreadsAreAskedForByNumberAlone() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProcessHelperService/ProcessHelperReads.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(text.matches(of: /proc_pidinfo\(pid, 28, 0,/).count, 1)
        XCTAssertFalse(text.contains(/\bPROC_PIDLISTTHREADS\b/.wordBoundaryKind(.simple)))
        let after = try XCTUnwrap(text.range(of: "static func threadOwners(")?.upperBound)
        let rest = text[after...], end = try XCTUnwrap(rest.range(of: "\n    }\n")?.lowerBound)
        XCTAssertEqual(rest[..<end].matches(of: /PROC_\w+/).map { String($0.output) }, ["PROC_PIDTBSDINFO"], "nothing more of a thread")
    }

    func testTheLargestFrameHoldsEveryProgram() {
        let limits = HelperCall.Name.processNumbers.limits
        let entry = [UInt8](repeating: 1, count: 16 + ProcessHelperReads.usage(getpid()).count + MemoryLayout<proc_taskinfo>.size)
        XCTAssertEqual(entry.count, 148)
        var frame = HelperFrame.Writer(limits)
        for _ in 0..<8_192 { _ = entry.withUnsafeBytes { frame.add($0) } }
        XCTAssertFalse(frame.isCut)
        XCTAssertEqual(HelperFrame.read(frame.data, limits)?.entries.count, 8_192)
        XCTAssertLessThanOrEqual(8_192 * (entry.count + 4), limits.bytes)
    }

    func testDetails() throws {
        let child = try shell()
        defer { child.end() }
        let all = try entries(.processDetails(ref(child.pid))), entry = try XCTUnwrap(all.first)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(MemoryLayout<kinfo_proc>.size, 648)
        let info = try XCTUnwrap(record(Data(entry.prefix(648)), after: 0, kinfo_proc()))
        XCTAssertEqual(info.kp_proc.p_pid, child.pid)
        XCTAssertEqual(info.kp_eproc.e_ppid, getpid())
        let folders = try XCTUnwrap(record(entry, after: 648, proc_vnodepathinfo()))
        XCTAssertEqual(path(folders.pvi_cdir.vip_path), "/usr/lib")
    }

    /// The whole way: the token, the program's facts, the cut.
    func testArgumentsWithoutTheEnvironment() throws {
        let program = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("MemoryPractice").path
        let child = try ProcessHelperChild(program, ["--limit", "60"], environment: ["PRACTICE_SECRET": "hunter2"])
        defer { child.end() }
        XCTAssertEqual(child.line()?.hasPrefix("ready "), true)
        XCTAssertEqual(try entries(.processArguments(ref(child.pid))), [program, "--limit", "60"].map { Data($0.utf8) })
    }

    /// The shell becomes `cat`: the same pid, another version. Its token is not that of the shell.
    func testTheTokenOfThisStartOnly() throws {
        let child = try ProcessHelperChild("/bin/sh", ["-c", "echo a; read x; exec /bin/cat"])
        defer { child.end() }
        XCTAssertEqual(child.line(), "a")
        let shell = try ref(child.pid)
        XCTAssertEqual(try ProcessHelperReads.token(shell).get().count, 32)
        XCTAssertEqual(whyNoToken(ProcessRef(pid: shell.pid, uniqueID: shell.uniqueID, pidVersion: shell.pidVersion &+ 1)), .ESRCH)
        child.say("go\nb\n")
        XCTAssertEqual(child.line(), "b")
        XCTAssertEqual(whyNoToken(shell), .ESRCH, "it is another program by now")
        let cat = try ref(child.pid)
        XCTAssertTrue(whyNoToken(cat) == nil)
        XCTAssertEqual(ProcessHelperReads.read(.processArguments(shell), person: getuid()), HelperReading(result: .gone))
    }

    private func whyNoToken(_ ref: ProcessRef) -> POSIXErrorCode? {
        guard case .failure(let error) = ProcessHelperReads.token(ref) else { return nil }
        return error.code
    }

    /// #3299: macOS refuses this user the token of root's programs; only their numbers are asked for here.
    func testARefusedTokenIsNotAnEndedProgram() throws {
        try XCTSkipIf(getuid() == 0, "root is refused nothing")
        XCTAssertEqual(whyNoToken(try ref(1)), .EPERM)
        let refused = (Int32(2)..<5_000).lazy.compactMap { pid -> ProcessRef? in
            guard case .found(let ref) = ProcessRef.live(pid) else { return nil }
            return self.whyNoToken(ref) == .EPERM ? ref : nil
        }.first
        XCTAssertEqual(ProcessHelperReads.read(.processArguments(try XCTUnwrap(refused)), person: getuid()), HelperReading(result: .unreadable, errno: EPERM))
        let child = try ProcessHelperChild("/bin/cat", []), ended = try ref(child.pid)
        child.end()
        XCTAssertEqual(whyNoToken(ended), .ESRCH)
    }

    func testTheHelperReadsTheSignatureOnly() {
        XCTAssertFalse(ProcessHelperReads.reader(501).looksFurther)
    }

    func testOpenFilesAndWhoHasOne() throws {
        let file = tempDir().appendingPathComponent("open.txt")
        try Data("x".utf8).write(to: file)
        var facts = stat()
        XCTAssertEqual(stat(file.path, &facts), 0)
        let child = try shell(file.path)
        defer { child.end() }
        let ref = try ref(child.pid), all = try entries(.openFiles(ref))
        let third = try XCTUnwrap(all.first { number($0, 0, Int32.self) == 3 })
        XCTAssertEqual(number(third, 4, UInt32.self), UInt32(PROX_FDTYPE_VNODE))
        let info = try XCTUnwrap(record(third, after: 8, vnode_fdinfowithpath()))
        XCTAssertEqual(info.pvip.vip_vi.vi_stat.vst_ino, facts.st_ino)
        XCTAssertTrue(path(info.pvip.vip_path).hasSuffix("/open.txt"))
        let input = try XCTUnwrap(all.first { number($0, 0, Int32.self) == 0 })
        XCTAssertEqual(number(input, 4, UInt32.self), UInt32(PROX_FDTYPE_PIPE))
        let pipe: pipe_fdinfo? = record(input, after: 8, pipe_fdinfo())   // the type said: XCTest alone would make it Any
        XCTAssertTrue(pipe != nil)
        XCTAssertGreaterThan(input.count, 8)

        // Another program of the user (a search index, a virus scanner) may have it open too.
        XCTAssertTrue(refs(try entries(.whoHasFile(device: facts.st_dev, inode: facts.st_ino))).contains(ref))
        XCTAssertFalse(refs(try entries(.whoHasFile(device: facts.st_dev &+ 1, inode: facts.st_ino))).contains(ref))
        child.end()
        XCTAssertFalse(refs(try entries(.whoHasFile(device: facts.st_dev, inode: facts.st_ino))).contains(ref))
        XCTAssertEqual(ProcessHelperReads.read(.openFiles(ref), person: getuid()), HelperReading(result: .gone))
    }

    /// The child has a listening socket of the test as its input, on a port the system chose. Nobody connects to it.
    func testSocketsAndConnections() throws {
        let listening = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listening) }
        var address = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listening, $0, size) + listen(listening, 1) + getsockname(listening, $0, &size) }
        }
        XCTAssertEqual(rc, 0)
        XCTAssertNotEqual(address.sin_port, 0)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        child.standardInput = FileHandle(fileDescriptor: listening)
        try child.run()
        defer { child.terminate() }

        let all = try entries(.sockets(ref(child.processIdentifier))), entry = try XCTUnwrap(all.first)
        XCTAssertEqual(all.count, 1, "its other files are no sockets")
        XCTAssertEqual(number(entry, 0, Int32.self), 0)
        let info = try XCTUnwrap(record(entry, after: 8, socket_fdinfo()))
        XCTAssertEqual(info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport, Int32(address.sin_port))

        let mine = try entries(.connections).filter { number($0, 18, UInt16.self) == address.sin_port && number($0, 16, UInt16.self) == 0 }
        XCTAssertEqual(mine.count, 1)
        XCTAssertEqual(mine.first.flatMap { number($0, 4, UInt32.self) }, 16)
        XCTAssertGreaterThan(mine.first?.count ?? 0, 104, "more than its first record; how many bytes is up to the macOS")
    }

    func testThreadsAndTheMemoryMap() throws {
        let child = try shell()
        defer { child.end() }
        let ref = try ref(child.pid), threads = try entries(.threads(ref))
        XCTAssertEqual(threads.count, 1)
        XCTAssertNotEqual(threads.first.flatMap { number($0, 0, UInt64.self) } ?? 0, 0)
        let thread: proc_threadinfo? = record(try XCTUnwrap(threads.first), after: 8, proc_threadinfo())
        XCTAssertTrue(thread.map { $0.pth_priority > 0 } ?? false)

        let whole = try entries(.memoryMap(ref, filesOnly: false)).compactMap { record($0, after: 0, proc_regionwithpathinfo()) }
        let files = try entries(.memoryMap(ref, filesOnly: true)).compactMap { record($0, after: 0, proc_regionwithpathinfo()) }
        XCTAssertGreaterThan(whole.count, 10)
        XCTAssertGreaterThan(whole.count, files.count)
        XCTAssertEqual(whole.map(\.prp_prinfo.pri_address), whole.map(\.prp_prinfo.pri_address).sorted())
        XCTAssertTrue(files.contains { path($0.prp_vip.vip_path).hasPrefix("/bin/") })
        XCTAssertFalse(files.contains { path($0.prp_vip.vip_path).isEmpty })
    }

    func testWhatIsNeverAsked() throws {
        let child = try ProcessHelperChild("/bin/cat", [])
        let ended = try ref(child.pid), ours = try ref(getpid())
        child.end()
        for (ref, result) in [(ended, .gone), (ours, .notAllowed), (ProcessRef(pid: 1, uniqueID: 1, pidVersion: 1), .notAllowed)] as [(ProcessRef, HelperResult)] {
            for call in [.processDetails(ref), .processArguments(ref), .openFiles(ref), .sockets(ref), .threads(ref), .memoryMap(ref, filesOnly: true)] as [HelperCall] {
                XCTAssertEqual(ProcessHelperReads.read(call, person: getuid()), HelperReading(result: result), "\(call)")
            }
        }
    }

    // MARK: the list of connections

    private func split(_ records: [(length: UInt32, kind: UInt32)], cut: Int = 0) -> (Int32, [Int]?) {
        var block: [UInt8] = []
        for (length, kind) in records {
            var one = [length, kind].flatMap { number in withUnsafeBytes(of: number) { Array($0) } }
            one += [UInt8](repeating: 7, count: max(0, (Int(length) + 7) / 8 * 8 - 8))
            block += one
        }
        block.removeLast(min(cut, block.count))
        return split(block)
    }
    private func split(_ block: [UInt8]) -> (Int32, [Int]?) {
        let limits = HelperCall.Name.connections.limits
        var frame = HelperFrame.Writer(limits)
        let why = block.withUnsafeBytes { ProcessHelperReads.split($0, &frame) }
        return (why, HelperFrame.read(frame.data, limits)?.entries.map(\.count))
    }

    func testTheListOfConnectionsIsCut() {
        XCTAssertTrue(split([(24, 0), (24, 0)]) == (0, []), "none")
        XCTAssertTrue(split([(24, 2), (104, 16), (104, 1), (204, 32), (104, 16), (32, 2), (24, 2)]) == (0, [416, 136]))
        for (records, cut) in [([], 0), ([(24, 1)], 0), ([(4, 1), (24, 1)], 0), ([(24, 1), (104, 1), (24, 1)], 0), ([(24, 1), (104, 16)], 0),
                               ([(24, 1), (104, 16), (0, 1), (24, 1)], 0), ([(24, 1), (104, 16), (24, 1)], 40)] as [([(UInt32, UInt32)], Int)] {
            XCTAssertEqual(split(records.map { (length: $0.0, kind: $0.1) }, cut: cut).0, EIO, "\(records) \(cut)")
        }
    }

    func testRandomBytesIntoTheListOfConnections() {
        var dice = SystemRandomNumberGenerator(), whole = 0
        for round in 0..<20_000 {
            var block = [UInt8](repeating: 0, count: Int.random(in: 0...160, using: &dice))
            for at in stride(from: 0, to: block.count, by: 4) { block[at] = [0, 1, 8, 16, 24, 32, 255][Int.random(in: 0..<7, using: &dice)] }
            if round % 50 == 0, block.count > 3 { block[3] = 255 }
            let (why, sizes) = split(block)
            guard why == 0 || why == EIO, let sizes, sizes.reduce(0, +) <= block.count else { return XCTFail("round \(round): \(block)") }
            if why == 0 { whole += 1 }
        }
        XCTAssertGreaterThan(whole, 0, "some were lists")
    }
}
