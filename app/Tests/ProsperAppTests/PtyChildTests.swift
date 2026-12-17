import XCTest
@testable import ProsperApp
import ProsperTerminal

/// #517: Prosper.app runs with cwd "/", so a phone-created session started its shell
/// there. PtyChild chdirs the child to `cwd` (default: home) before exec, and falls
/// back to "/" when that dir is gone so a session always starts.
final class PtyChildTests: XCTestCase {

    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: [UInt8] = []
        func append(_ b: [UInt8]) { lock.withLock { bytes += b } }
        var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
    }

    /// How the last pwd() child's reader ended, for the failure messages (#1942).
    private var readerEnd = ""
    private var readBytes = 0

    /// Runs /bin/pwd in a PtyChild and returns its output line once the child is reaped.
    private func pwd(cwd: String?) throws -> String {
        let out = Output()
        let exited = expectation(description: "pwd exited")
        var code: Int32 = -1
        let onOutput: ([UInt8]) -> Void = { out.append($0) }
        let onExit: (Int32) -> Void = { code = $0; exited.fulfill() }
        // No PWD in env: /bin/pwd then reports the physical cwd.
        let env = ["PATH": "/usr/bin:/bin"]
        let child = if let cwd {
            try PtyChild(exe: "/bin/pwd", args: [], env: env, cols: 80, rows: 24, cwd: cwd,
                         onOutput: onOutput, onExit: onExit)
        } else {
            try PtyChild(exe: "/bin/pwd", args: [], env: env, cols: 80, rows: 24,
                         onOutput: onOutput, onExit: onExit)
        }
        child.run()
        wait(for: [exited], timeout: 15)
        readerEnd = child.endReason
        readBytes = out.text.utf8.count
        XCTAssertEqual(code, 0, "pwd did not exec cleanly: \(out.text) (reader ended: \(readerEnd))")
        return out.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// /var -> /private/var: compare physical paths on both sides.
    private func real(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }

    func testExplicitDirIsTheChildsCwd() throws {
        let dir = tempDir().path
        XCTAssertEqual(try pwd(cwd: dir), real(dir), "reader ended: \(readerEnd)")
    }

    func testDefaultCwdIsHome() throws {
        XCTAssertEqual(try pwd(cwd: nil), real(NSHomeDirectory()), "reader ended: \(readerEnd)")
    }

    /// #1942: the reader says how it ended and how many bytes it read.
    func testReaderEndReasonCountsTheBytes() throws {
        _ = try pwd(cwd: nil)
        XCTAssertTrue(readBytes > 0, "no output: reader ended: \(readerEnd)")
        XCTAssertTrue(["EOF", "EIO"].map { "\($0) after \(readBytes) bytes" }.contains(readerEnd), readerEnd)
    }

    /// The fallback must land in "/", not the test runner's own cwd.
    func testMissingDirFallsBackToRoot() throws {
        XCTAssertNotEqual(FileManager.default.currentDirectoryPath, "/",
                          "runner cwd is / — this test could not tell the fallback from no chdir")
        let missing = tempDir().appendingPathComponent("gone").path
        XCTAssertEqual(try pwd(cwd: missing), "/", "reader ended: \(readerEnd)")
    }

    /// #1804: a child that prints and exits before the reader's first read keeps its output. Without the parent's own
    /// slave fd, Darwin flushes it ~0.6 s after the child's exit and the reader gets EOF after 0 bytes (CI, loaded).
    func testOutputSurvivesAReaderThatStartsLate() throws {
        let out = Output()
        let exited = expectation(description: "pwd exited")
        let child = try PtyChild(exe: "/bin/pwd", args: [], env: ["PATH": "/usr/bin:/bin"], cols: 80, rows: 24,
                                 cwd: "/", onOutput: { out.append($0) }, onExit: { _ in exited.fulfill() })
        Thread.sleep(forTimeInterval: 0.9)   // pwd printed and is exiting; the old code lost its line here every time
        child.run()
        wait(for: [exited], timeout: 15)
        XCTAssertEqual(out.text.trimmingCharacters(in: .whitespacesAndNewlines), "/", "reader ended: \(child.endReason)")
    }

    /// #2715 (q1793 n2): an fd the parent holds without close-on-exec (as a Foundation Pipe() is) is not open
    /// in the client. The fake child stats /dev/fd/N for fds 0-2 and the leaked one, and prints the open ones (no
    /// redirect: bash saves fds at 10 and up for one, which made a leaked fd 10 look open).
    func testChildInheritsNoFdAboveTwo() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        defer { fds.forEach { if $0 >= 0 { close($0) } } }
        for fd in fds { XCTAssertEqual(fcntl(fd, F_SETFD, 0), 0) }   // no FD_CLOEXEC, like Pipe()
        // A second copy of the write end at 10 or above: bash keeps its own saved fds from 10 up, so the probe below
        // must not depend on the number; F_DUPFD leaves FD_CLOEXEC clear.
        let leaked = fcntl(fds[1], F_DUPFD, 10)
        defer { if leaked >= 0 { close(leaked) } }
        XCTAssertTrue(leaked >= 10)
        let script = tempDir().appendingPathComponent("listfds.sh")
        try "#!/bin/sh\nfor fd in 0 1 2 $1; do if [ -e /dev/fd/$fd ]; then echo \"open $fd\"; fi; done\necho listed\n"
            .write(to: script, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(script.path, 0o755), 0)
        let out = Output()
        let exited = expectation(description: "lister exited")
        let child = try PtyChild(exe: script.path, args: [String(leaked)], env: ["PATH": "/usr/bin:/bin"],
                                 cols: 80, rows: 24, cwd: "/",
                                 onOutput: { out.append($0) }, onExit: { _ in exited.fulfill() })
        child.run()
        wait(for: [exited], timeout: 15)
        let lines = Set(out.text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        XCTAssertTrue(lines.contains("listed"), "lister did not finish: \(out.text) (reader ended: \(child.endReason))")
        for fd in 0...2 { XCTAssertTrue(lines.contains("open \(fd)"), "fd \(fd) missing: \(out.text)") }
        XCTAssertFalse(lines.contains("open \(leaked)"), "fd \(leaked) leaked into the child: \(out.text)")
    }

    /// #522, a scan by necessity: a Swift String bridged to a C string in the forked
    /// child behaves the same when it happens not to deadlock, so no run can catch it.
    /// The child block's code (comments stripped) holds no string literal, and every
    /// identifier in it is on an allowlist: pre-fork C strings and async-signal-safe
    /// calls. Any other name (cwd, exe, print, String) fails, named with its line;
    /// and the source before ptyFork( must still declare dir, root, argv and envp via strdup.
    func testForkedChildBridgesNoSwiftString() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperTerminal/PtyChild.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "if child == 0 {"))
        let end = try XCTUnwrap(source.range(of: "_exit(127)", range: start.upperBound..<source.endIndex))
        let code = source[start.upperBound..<end.lowerBound].split(separator: "\n")
            .map { $0.components(separatedBy: "//")[0] }
        XCTAssertTrue(code.contains { $0.contains("execve(") }, "child block not found")
        let fork = try XCTUnwrap(source.range(of: "ptyFork()\n"), "ptyFork() call not found")
        let prefork = source[..<fork.lowerBound]
        for (name, decl) in [("dir", #"let dir = strdup\(cwd\)"#), ("root", #"let root = strdup\("/"\)"#),
                             ("argv", #"let argv = [^\n]*\.map \{ strdup\("#),
                             ("envp", #"let envp = [^\n]*\.map \{ strdup\("#)] {
            XCTAssertNotNil(prefork.range(of: decl, options: .regularExpression),
                            "pre-fork C-string declaration of \(name) missing: \(decl)")
        }
        let allowed: Set = ["none", "sigset_t", "sigemptyset", "sigprocmask", "SIG_SETMASK",
                            "dir", "chdir", "root", "argv", "envp", "execve",
                            "close", "amaster", "login_tty", "aslave", "_exit",
                            "fd", "Int32", "while", "fdLimit",
                            "if", "let", "var", "nil", "_"]
        for line in code {
            XCTAssertFalse(line.contains("\""), "string literal in the forked child: \(line)")
            for m in line.matches(of: /[\p{L}_][\p{L}\p{N}_]*/) where !allowed.contains(String(m.output)) {
                XCTFail("identifier \(m.output) not allowed in the forked child: \(line)")
            }
        }
    }
}
