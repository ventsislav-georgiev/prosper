import Darwin
import Foundation
import XCTest

/// #3082: InheritedSockets.swift itself, compiled into a small program that is not the app. Each row starts it with the
/// files it needs; it tells what it had before and after on a pipe, writes to every number, and stays until let go.
final class InheritedSocketsTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let source = appDir.appendingPathComponent("Sources/ProsperApp/InheritedSockets.swift")
    private static let folder = testTempRoot.appendingPathComponent("InheritedSockets-\(UUID().uuidString.prefix(8))", isDirectory: true)

    /// Where the program tells, and where it waits for its end.
    private static let tell: Int32 = 8, hold: Int32 = 9

    private static let program = #"""
    import Darwin

    signal(SIGPIPE, SIG_IGN)
    func files() -> [String] {
        var null = stat()
        stat("/dev/null", &null)
        return (0..<Int32(1024)).compactMap { fd in
            var s = stat()
            guard fstat(fd, &s) == 0 else { return nil }
            let isNull = s.st_mode & S_IFMT == S_IFCHR && s.st_rdev == null.st_rdev
            return "\(fd):\(isNull ? "null" : "\(s.st_dev)/\(s.st_ino)/\(s.st_mode)/\(s.st_rdev)")"
        }
    }
    var notes: [String] = []
    @MainActor func letGo() {
        if CommandLine.arguments.last == "nolist" {
            InheritedSockets.letGo(list: { nil }, note: { notes.append("\($0)+\($1)") })
        } else {
            InheritedSockets.letGo(note: { notes.append("\($0)+\($1)") })
        }
    }
    let before = files()
    if CommandLine.arguments.last == "nonull" {   // no free number under the limit: /dev/null cannot be opened
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        limit.rlim_cur = 3
        setrlimit(RLIMIT_NOFILE, &limit)
    }
    letGo()
    let after = files()
    letGo()
    let again = files()
    for fd in (0..<Int32(1024)) where fd != 8 && fd != 9 { write(fd, "late", 4) }
    let told = [before, after, again, notes].map { $0.joined(separator: " ") }.joined(separator: "\n") + "\n\n"
    told.withCString { _ = write(8, $0, strlen($0)) }
    var byte: UInt8 = 0
    _ = read(9, &byte, 1)
    """#

    private static let built: Result<URL, Error> = Result {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let main = folder.appendingPathComponent("main.swift"), out = folder.appendingPathComponent("sockets")
        let said = folder.appendingPathComponent("compiler.txt")
        try program.write(to: main, atomically: true, encoding: .utf8)
        FileManager.default.createFile(atPath: said.path, contents: nil)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        compiler.arguments = ["swiftc", "-swift-version", "6", main.path, source.path, "-o", out.path]
        let text = try FileHandle(forWritingTo: said)
        compiler.standardOutput = text
        compiler.standardError = text
        try compiler.run()
        let end = Date(timeIntervalSinceNow: 180)
        while compiler.isRunning, Date() < end { usleep(50_000) }
        if compiler.isRunning { compiler.terminate() }
        compiler.waitUntilExit()
        guard compiler.terminationStatus == 0 else {
            throw Trouble(description: "the compiler: \((try? String(contentsOf: said, encoding: .utf8)) ?? "")")
        }
        return out
    }

    private struct Trouble: Error, CustomStringConvertible { let description: String }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: rows

    func testASocketAtAStandardNumberBecomesDevNull() throws {
        for number in Int32(0)...2 {
            let pair = try socketPair()
            let child = try start([number: pair.theirs])
            XCTAssertNotEqual(child.before[number], "null")
            XCTAssertEqual(child.after[number], "null", "\(number)")
            XCTAssertEqual(heard(pair.ours), "end", "\(number): it wrote after the call and still runs")
            XCTAssertEqual(child.notes, ["1+0"])
            XCTAssertEqual(others(child.after, than: [number]), others(child.before, than: [number]))
        }
    }

    func testAllThreeAtOnce() throws {
        let pair = try socketPair()
        let child = try start([0: pair.theirs, 1: pair.theirs, 2: pair.theirs])
        for number in Int32(0)...2 { XCTAssertEqual(child.after[number], "null") }
        XCTAssertEqual(heard(pair.ours), "end")
        XCTAssertEqual(child.notes, ["3+0"])
    }

    func testASocketAboveIsClosedAlsoFarAbove() throws {
        for mode in ["", "nolist"] {
            let near = try socketPair(), far = try socketPair()
            let child = try start([5: near.theirs, 300: far.theirs], mode)
            XCTAssertNotNil(child.before[5])
            XCTAssertNotNil(child.before[300])
            XCTAssertNil(child.after[5], mode)
            XCTAssertNil(child.after[300], mode)
            XCTAssertEqual(heard(near.ours), "end")
            XCTAssertEqual(heard(far.ours), "end")
            XCTAssertEqual(child.notes, ["0+2"])
            XCTAssertEqual(child.after, others(child.before, than: [5, 300]))
        }
    }

    func testEverythingElseStaysAsItIs() throws {
        let pipe = try pipeEnds(), listener = try own(socket(AF_INET, SOCK_STREAM, 0)), v6 = try own(socket(AF_INET6, SOCK_DGRAM, 0))
        let path = tempDir().appendingPathComponent("file.txt").path
        let file = try own(open(path, O_RDWR | O_CREAT, 0o600))
        // 2 is a pipe, 1 a file, 0 /dev/null; the network sockets above and at a standard number.
        let child = try start([1: file, 2: pipe.write, 5: listener, 300: v6])
        XCTAssertEqual(child.after, child.before)
        XCTAssertEqual(child.before[0], "null")
        XCTAssertEqual(child.before.count, 7)
        XCTAssertEqual(child.notes, [])
        XCTAssertEqual(heard(pipe.read), "late")
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "late")

        let other = try start([0: pipe.read, 1: listener, 2: pipe.write])
        XCTAssertEqual(other.after, other.before)
        XCTAssertEqual(other.notes, [])
    }

    func testAClosedNumberStaysClosed() throws {
        let pair = try socketPair()
        let child = try start([2: pair.theirs], closed: [0, 1])
        XCTAssertNil(child.before[0])
        XCTAssertNil(child.after[0])
        XCTAssertNil(child.after[1])
        XCTAssertEqual(child.after[2], "null")
        XCTAssertEqual(heard(pair.ours), "end")
    }

    func testWithoutDevNullTheStandardNumberIsClosed() throws {
        let pair = try socketPair()
        let child = try start([2: pair.theirs], "nonull")
        XCTAssertNotNil(child.before[2])
        XCTAssertNil(child.after[2])
        XCTAssertEqual(child.after[0], "null")
        XCTAssertEqual(heard(pair.ours), "end")
        XCTAssertEqual(child.notes, ["1+0"])
    }

    func testASecondCallDoesNothing() throws {
        let low = try socketPair(), high = try socketPair()
        let child = try start([2: low.theirs, 5: high.theirs])
        XCTAssertEqual(child.again, child.after)
        XCTAssertEqual(child.notes, ["1+1"], "one note, from the first call")
    }

    /// The callers of `agent` and `ctl` can read the answer over a unix socket; the bench and all after it can start programs.
    func testItsPlaceInMain() throws {
        let main = try String(contentsOf: Self.appDir.appendingPathComponent("Sources/ProsperApp/main.swift"), encoding: .utf8)
        let code = main.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("//") }
        let order = ["AgentCLI.runIfRequested()", "ControlCLI.runIfRequested()", "InheritedSockets.letGo()", "HeadlessBenchCLI.runIfRequested()",
                     "if let bundleId = Bundle.main.bundleIdentifier {"]
        let first = try XCTUnwrap(code.firstIndex(of: order[0]))
        XCTAssertEqual(Array(code.dropFirst(first).prefix(order.count)), order)
    }

    // MARK: the child

    private struct Child {
        var before: [Int32: String], after: [Int32: String], again: [Int32: String], notes: [String]
    }

    /// Starts the program with `files` at their numbers, /dev/null at the other standard ones, and nothing else. It still
    /// runs when this returns, and is let go at the end of the test.
    private func start(_ files: [Int32: Int32], _ mode: String = "", closed: Set<Int32> = []) throws -> Child {
        let path = try Self.built.get().path
        let told = try pipeEnds(), held = try pipeEnds()
        var all = files
        let null = try own(open("/dev/null", O_RDWR))
        for number in Int32(0)...2 where all[number] == nil && !closed.contains(number) { all[number] = null }
        all[Self.tell] = told.write
        all[Self.hold] = held.read

        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        for (number, file) in all { posix_spawn_file_actions_adddup2(&actions, file, number) }
        var words: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup(mode), nil]
        defer { words.forEach { free($0) } }
        var pid: pid_t = 0
        let failed = posix_spawn(&pid, path, &actions, &attributes, &words, nil)
        guard failed == 0 else { throw Trouble(description: "posix_spawn: \(failed)") }
        let child = pid, letGo = held.write
        addTeardownBlock {
            _ = write(letGo, "x", 1)
            var status: Int32 = 0
            let end = Date(timeIntervalSinceNow: 5)
            while waitpid(child, &status, WNOHANG) == 0 {
                if Date() > end { kill(child, SIGKILL); waitpid(child, &status, 0); break }
                usleep(5_000)
            }
        }
        // Only the child has these now.
        for file in Set(files.values) where handedOver.contains(file) { drop(file) }
        drop(told.write)

        var text = ""
        while !text.hasSuffix("\n\n") {
            var ready = pollfd(fd: told.read, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 20_000) == 1 else { throw Trouble(description: "the program told nothing more: \(text)") }
            var bytes = [UInt8](repeating: 0, count: 65_536)
            let n = read(told.read, &bytes, bytes.count)
            guard n > 0 else { throw Trouble(description: "the program ended early: \(text)") }
            text += String(decoding: bytes.prefix(n), as: UTF8.self)
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 4 else { throw Trouble(description: "not its answer: \(text)") }
        func parse(_ line: String) -> [Int32: String] {
            var found: [Int32: String] = [:]
            for word in line.split(separator: " ") {
                let parts = word.split(separator: ":", maxSplits: 1)
                if parts.count == 2, let number = Int32(parts[0]) { found[number] = String(parts[1]) }
            }
            return found
        }
        return Child(before: parse(lines[0]), after: parse(lines[1]), again: parse(lines[2]), notes: lines[3].split(separator: " ").map(String.init))
    }

    private func others(_ files: [Int32: String], than numbers: Set<Int32>) -> [Int32: String] { files.filter { !numbers.contains($0.key) } }

    /// What lies at our end: the text, "end", or "nothing yet" while somebody still holds the other end.
    private func heard(_ fd: Int32) -> String {
        var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 0) == 1 else { return "nothing yet" }
        var bytes = [UInt8](repeating: 0, count: 64)
        let n = read(fd, &bytes, bytes.count)
        return n == 0 ? "end" : String(decoding: bytes.prefix(max(n, 0)), as: UTF8.self)
    }

    // MARK: our own files

    private var mine: Set<Int32> = []
    /// The ends only the child may hold after its start.
    private var handedOver: Set<Int32> = []
    private var limit = rlimit()

    override func setUp() {
        super.setUp()
        getrlimit(RLIMIT_NOFILE, &limit)
        var more = limit
        more.rlim_cur = max(limit.rlim_cur, min(1024, limit.rlim_max))
        setrlimit(RLIMIT_NOFILE, &more)
    }

    override func tearDown() {
        mine.forEach { close($0) }
        mine = []
        handedOver = []
        setrlimit(RLIMIT_NOFILE, &limit)
        super.tearDown()
    }

    /// Moved far up and close-on-exec: no source number is ever a number the child gets.
    private func own(_ fd: Int32) throws -> Int32 {
        guard fd >= 0 else { throw Trouble(description: "no file: errno \(errno)") }
        let up = fcntl(fd, F_DUPFD_CLOEXEC, 500)
        close(fd)
        guard up >= 0 else { throw Trouble(description: "no number above 500: errno \(errno)") }
        mine.insert(up)
        return up
    }

    private func drop(_ fd: Int32) {
        if mine.remove(fd) != nil { close(fd) }
        handedOver.remove(fd)
    }

    private func socketPair() throws -> (ours: Int32, theirs: Int32) {
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw Trouble(description: "socketpair: errno \(errno)") }
        let pair = (ours: try own(ends[0]), theirs: try own(ends[1]))
        handedOver.insert(pair.theirs)
        return pair
    }

    private func pipeEnds() throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw Trouble(description: "pipe: errno \(errno)") }
        return (try own(ends[0]), try own(ends[1]))
    }
}
