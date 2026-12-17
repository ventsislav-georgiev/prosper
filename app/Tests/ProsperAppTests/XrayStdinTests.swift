import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1410: XrayPanels.runBounded / DchCommand.runCapturingBoth's `stdin`: the bytes reach the child through a pipe that
/// is closed (the child sees EOF); nil keeps today's child, which inherits this process's stdin. /bin/sh, /bin/cat and
/// /usr/bin/stat only: no dch, no window, no key posted.
final class XrayStdinTests: XCTestCase {
    /// Red without the write (empty out) or without the close (cat never ends: -1 at the 5 s bound).
    func testStdinBytesReachTheChildAndEnd() {
        for bytes in [Data("login test\n".utf8), Data(repeating: 0x61, count: Int(PIPE_BUF))] {
            let r = XrayPanels.runBounded(XrayChild(), "/bin/sh", ["-c", "exec /bin/cat"], [:], timeout: 5, stdin: bytes)
            XCTAssertEqual(r.status, 0, "\(bytes.count) bytes")
            XCTAssertEqual(r.out, bytes, "\(bytes.count) bytes")
        }
    }

    /// #2711: past stdinMax nothing runs (no pid, -1). Red without the cap check (cat runs, status 0).
    func testOverStdinMaxRunsNothing() {
        XCTAssertEqual(DchCommand.stdinMax, 16 * 1024, "at most one fresh pipe buffer: the writer never blocks")
        var pids = 0
        let r = DchCommand.runCapturingBoth(args: ["-c", "exec /bin/cat"], env: [:], path: "/bin/sh", onPid: { _ in pids += 1 },
                                            stdin: Data(repeating: 0x61, count: DchCommand.stdinMax + 1))
        XCTAssertEqual(r.status, -1)
        XCTAssertEqual(pids, 0, "nothing spawned")
    }

    /// #2711: over PIPE_BUF up to stdinMax reaches the child whole (513, 4001 and 16 KiB: past PIPE_BUF, so the
    /// write must not block the reader of stdout). Red with the old PIPE_BUF cap (-1) or without the writer's close (cat
    /// never ends: -1 at the 5 s bound).
    func testStdinOverPipeBufReachesTheChild() {
        for n in [Int(PIPE_BUF) + 1, 4001, DchCommand.stdinMax] {
            let bytes = Data((0..<n).map { UInt8(truncatingIfNeeded: $0 % 251) })
            let r = XrayPanels.runBounded(XrayChild(), "/bin/sh", ["-c", "exec /bin/cat"], [:], timeout: 5, stdin: bytes)
            XCTAssertEqual(r.status, 0, "\(n) bytes")
            XCTAssertTrue(r.out == bytes, "\(n) bytes: got \(r.out.count)")
        }
    }

    /// #2711: a fake dch (a script in a temp dir, never the real dch) run as an answer is: XrayReader.run with a 4000-byte
    /// ruling plus its newline; the fake writes its stdin to a file and the file holds exactly those bytes. Red with the
    /// old PIPE_BUF cap (-1, no file).
    func testA4000ByteAnswerReachesAFakeDchWhole() throws {
        let dir = tempDir("xray-stdin-answer")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = dir.appendingPathComponent("dch")
        let out = dir.appendingPathComponent("got")
        try "#!/bin/sh\n/bin/cat > '\(out.path)'\nprintf '{}'\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let text = String(repeating: "r", count: XrayAnswerRules.answerMax)
        XCTAssertTrue(XrayAnswerRules.answerCheck(text) == nil)
        XCTAssertTrue(XrayAnswerRules.answerCheck(text + "r") != nil, "over 4000 is still refused by the field")
        let ruling = Data((text + "\n").utf8)
        let r = XrayReader.run(fake.path, ["--xray", "api", "--answer", "q1", "-", "--json"], dir: dir.path, stdin: ruling)
        XCTAssertEqual(r.status, 0)
        XCTAssertTrue((try? Data(contentsOf: out)) == ruling)
    }

    /// #2711: a child that exits without reading its stdin returns its own status at once (the write ends with EPIPE:
    /// F_SETNOSIGPIPE, no SIGPIPE here; not a -1). onPid (called before the writer starts) waits until the child is
    /// gone, so the write meets a pipe with no reader at all: EPIPE every run, given Foundation closed our read end
    /// (testFoundationClosesThePipesReadEndInTheParent). Red without F_SETNOSIGPIPE (SIGPIPE ends xctest) or if EPIPE
    /// counted as a failure (-1).
    func testAChildThatNeverReadsReturnsItsStatus() {
        let started = Date()
        var gone = false
        let r = DchCommand.runCapturingBoth(args: ["-c", "exit 7"], env: [:], path: "/bin/sh", onPid: { pid in
            let until = Date().addingTimeInterval(3)
            while Date() < until { if kill(pid, 0) != 0 { gone = true; break }; usleep(10_000) }
        }, stdin: Data(repeating: 0x61, count: DchCommand.stdinMax))
        XCTAssertTrue(gone, "the child exited and was reaped before the write")
        XCTAssertEqual(r.status, 7)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4, "no hang")
    }

    /// #2711 (q1788 n1): runCapturingBoth hands stdin to Process as a Pipe and never closes an fd by number, which
    /// relies on Foundation closing the parent's copy of the read end after the spawn. Pinned here: once the child
    /// exited, a write to the write end sees EPIPE (no reader left). Red if Foundation kept the read end open (the write
    /// lands in the buffer and returns 1).
    func testFoundationClosesThePipesReadEndInTheParent() throws {
        let pipe = Pipe()
        let w = pipe.fileHandleForWriting
        XCTAssertEqual(fcntl(w.fileDescriptor, F_SETNOSIGPIPE, 1), 0)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "exit 0"]
        p.standardInput = pipe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        var byte: UInt8 = 0x61
        let n = Darwin.write(w.fileDescriptor, &byte, 1)
        let e = errno
        try? w.close()
        XCTAssertEqual(n, -1)
        XCTAssertEqual(e, EPIPE)
    }

    /// #2711: writeAll returns true for EPIPE (the child's choice) and false for any other failure (a closed fd: -1).
    func testWriteAllFailsOnlyOnANonEPIPEError() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&fds), 0)
        _ = fcntl(fds[1], F_SETNOSIGPIPE, 1)
        close(fds[0])
        XCTAssertTrue(DchCommand.writeAll(fds[1], Data("x".utf8)), "EPIPE")
        close(fds[1])
        XCTAssertFalse(DchCommand.writeAll(-1, Data("x".utf8)), "EBADF")
        XCTAssertTrue(DchCommand.writeAll(-1, Data()), "nothing to write")
    }

    /// An existing caller (stdin nil) gets no pipe: two such children share one fd 0 (this process's, inherited), while
    /// a child given bytes has its own pipe. Red if nil ever builds a pipe (two fresh pipes, two inodes).
    func testNilStdinInheritsOursAndBytesDoNot() {
        func inode(_ stdin: Data?) -> String {
            let r = XrayPanels.runBounded(XrayChild(), "/bin/sh", ["-c", "exec /usr/bin/stat -L -f '%i' /dev/stdin"], [:],
                                          timeout: 5, stdin: stdin)
            XCTAssertEqual(r.status, 0)
            return String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let plain = (inode(nil), inode(nil)), piped = inode(Data("x\n".utf8))
        XCTAssertFalse(plain.0.isEmpty)
        XCTAssertEqual(plain.0, plain.1, "both inherit the same stdin")
        XCTAssertNotEqual(piped, plain.0, "bytes: a pipe of its own (ours stays open, so its inode is not reused)")
    }

    /// dch 1.83.0 reads "-" until EOF before it looks the session up: a child that reads its stdin to the end (as dch
    /// does) and writes it to a file finishes, and the file holds exactly the bytes. Red without the close (-1 at 5 s).
    func testAChildReadingToEOFFinishes() throws {
        let dir = tempDir("xray-stdin")
        let r = XrayPanels.runBounded(XrayChild(), "/bin/sh", ["-c", "/bin/cat > \"$D/stdin\""], ["D": dir.path], timeout: 5,
                                      stdin: Data("#12\n".utf8))
        XCTAssertEqual(r.status, 0)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("stdin")), Data("#12\n".utf8))
    }
}
