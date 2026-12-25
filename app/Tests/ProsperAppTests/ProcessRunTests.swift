import ProsperExtensions
import XCTest
import LuaRuntime
@testable import ProsperApp
import ProsperEngineKernel

/// No-op host services: host.process.run does not go through them.
private final class ProcRunServices: ExtensionHostServices, @unchecked Sendable {
    func clipboardRead() -> String? { nil }
    func clipboardWrite(_ text: String) {}
    func clipboardHistory(limit: Int) -> [String] { [] }
    func llmComplete(_ prompt: String) async -> String { "" }
    func llmTranslate(_ text: String, target: String, source: String?) async -> String { "" }
    func llmChat(_ prompt: String) async -> String { "" }
    func shellRun(_ command: String) async -> String { "" }
    func httpRequest(method: String, url: String, headers: [String: String],
                     body: String?, timeout: TimeInterval) async -> HTTPResponse? { nil }
    func currentEpochSeconds() -> Double { 0 }
    func focusedWindowFrame() -> WindowFrame? { nil }
    func setFocusedWindowFrame(x: Double, y: Double, width: Double, height: Double) -> Bool { false }
    func prefGet(extensionID: String, key: String) -> String? { nil }
    func prefSet(extensionID: String, key: String, value: String) {}
    func notify(title: String, body: String) {}
    func listDirectories(_ path: String) -> [String] { [] }
}

/// #1563 (v2.1 13.6): host.process.run, system tier. Spawns only /bin/echo and /bin/sh -c with fixed literals (as
/// #833's ShellRunnerTests do); every pid a row reads from its own child is killed by that row's defer.
final class ProcessRunTests: XCTestCase {

    /// A VM with the host installed for an extension whose directory is `dir`; `run` is a Lua expression for opts.
    private func lua(_ dir: URL, privileged: Bool = true, trusted: Bool = true) throws -> LuaRuntime {
        let rt = try LuaRuntime()
        try ExtensionHost(extensionID: "com.test.procrun", services: ProcRunServices(), privileged: privileged,
                          trusted: trusted,
                          configOwner: ManagedConfigOwner(id: "com.test.procrun", version: "1.0.0", extensionDir: dir))
            .install(into: rt)
        return rt
    }

    private func luaRun(_ rt: LuaRuntime, _ opts: String) throws -> [String: Any] {
        try rt.run("function probe() return host.json.encode(host.process.run(\(opts))) end")
        // the throwing calls stay outside XCTUnwrap: an error inside its autoclosure is a recorded failure, which the
        // XCTAssertThrowsError rows below (a Lua raise) must not leave behind
        let raw = try rt.callGlobal("probe")
        let json = try XCTUnwrap(raw)
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return try XCTUnwrap(object as? [String: Any])
    }

    /// Lua's argv reaches the child as it is: no shell sees it, so a "; touch", "$(id)" or backticks stay text.
    func testArgvIsPassedLiterally() throws {
        let dir = tempDir()
        let sentinel = dir.appendingPathComponent("sentinel").path
        let rt = try lua(dir)
        let args = ["; /usr/bin/touch \(sentinel)", "$(id)", "`id`", "a b", "'q'"]
        let lit = args.map { "\"" + $0.replacingOccurrences(of: "\\", with: "\\\\")
                                    .replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let r = try luaRun(rt, "{ argv = { \"/bin/echo\", \(lit.joined(separator: ", ")) } }")
        XCTAssertEqual(r["stdout"] as? String, args.joined(separator: " ") + "\n")
        XCTAssertEqual(r["ok"] as? Bool, true)
        XCTAssertEqual(r["status"] as? Int, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel), "a shell ran the argument")
    }

    /// argv[1] must be an absolute path to an existing regular executable: relative, missing and directory are
    /// refused and nothing runs. A wrong opts shape raises.
    func testRelativeMissingAndDirectoryArgvAreRefused() async throws {
        let dir = tempDir()
        for (path, why) in [("bin/echo", "not an absolute path"), ("echo", "not an absolute path"),
                            (dir.appendingPathComponent("nope").path, "does not exist"),
                            (dir.path, "not a regular file"), ("", "missing")] {
            let r = await ProcessRun.run(argv: [path, "x"], cwd: dir)
            XCTAssertFalse(r.ok, path)
            XCTAssertTrue(r.status == nil, "\(path) ran")
            XCTAssertTrue(r.error?.contains(why) == true, "\(path): \(r.error ?? "nil")")
        }
        let empty = await ProcessRun.run(argv: [], cwd: dir)
        XCTAssertTrue(empty.error?.contains("missing") == true)
        let noDir = await ProcessRun.run(argv: ["/bin/echo"], cwd: nil)
        XCTAssertTrue(noDir.error?.contains("no directory") == true)
        let rt = try lua(dir)
        let r = try luaRun(rt, "{ argv = { \"bin/echo\" } }")
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertTrue((r["error"] as? String)?.contains("not an absolute path") == true)
        XCTAssertThrowsError(try luaRun(rt, "{ argv = { \"/bin/echo\", 1 } }"), "a number argv entry")
        XCTAssertThrowsError(try luaRun(rt, "{ argv = { \"/bin/echo\" }, shell = true }"), "an unknown option")
        XCTAssertThrowsError(try luaRun(rt, "{ argv = { \"/bin/echo\", \"a\\0b\" } }"), "a NUL byte")
    }

    /// A refusal names argv[1] cleaned for display: a control or bidi character in it does not reach the text.
    func testRefusalTextIsCleaned() async throws {
        let r = await ProcessRun.run(argv: ["rel\u{202E}\u{1B}[31mx\n"], cwd: tempDir())
        let why = try XCTUnwrap(r.error)
        XCTAssertFalse(why.unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\u{1B}" || $0 == "\n" }, why)
    }

    /// A timeout ends the whole group (the shell and its background child): ESRCH within 500 ms of the return.
    func testTimeoutKillsTheGroup() async throws {
        let dir = tempDir()
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", "echo $$; /bin/sleep 30 & wait"], cwd: dir, timeout: 0.5)
        let pgid = try XCTUnwrap(parsePid(r.stdout.split(separator: "\n").first.map(String.init)))
        defer { _ = killIfReal(pgid) }   // our own child's group
        XCTAssertTrue(r.timedOut)
        XCTAssertFalse(r.ok)
        let gone = await groupGone(pgid, within: 0.5)
        XCTAssertTrue(gone, "the group outlived the timeout")
        // escalate unregisters the group once its poll (50 ms) sees it empty
        var registered = true
        for _ in 0..<50 where registered {
            registered = CodexHarness.livePGIDs.withLock { $0[pgid] != nil }
            if registered { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertFalse(registered, "the killed group is still registered")
    }

    /// A dropped request (the calling task cancelled) ends the group the same way.
    func testDroppedRequestKillsTheGroup() async throws {
        let dir = tempDir()
        let task = Task { await ProcessRun.run(argv: ["/bin/sh", "-c", "echo $$; exec /bin/sleep 30"], cwd: dir,
                                               timeout: 10) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let r = await task.value
        let pgid = try XCTUnwrap(parsePid(r.stdout.split(separator: "\n").first.map(String.init)))
        defer { _ = killIfReal(pgid) }
        XCTAssertFalse(r.timedOut)
        XCTAssertFalse(r.ok)
        let gone = await groupGone(pgid, within: 0.5)
        XCTAssertTrue(gone, "the group outlived the dropped request")
    }

    /// 10 MB on each stream: each is cut at the cap, both are drained (the writers finish: exit 0, no timeout).
    func testTenMegabyteFloodIsCapped() async {
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c",
                                            "/usr/bin/yes | /usr/bin/head -c 10485760; /usr/bin/yes e | /usr/bin/head -c 10485760 1>&2"],
                                     cwd: tempDir(), timeout: 10, maxBytes: 50 << 20)
        XCTAssertEqual(r.stdout.utf8.count, ProcessRun.maxBytes, "the cap is clamped to 1 MiB")
        XCTAssertEqual(r.stderr.utf8.count, ProcessRun.maxBytes)
        XCTAssertTrue(r.truncated)
        XCTAssertFalse(r.timedOut, "a stream was not drained")
        XCTAssertEqual(r.status, 0)
        let small = await ProcessRun.run(argv: ["/bin/sh", "-c", "/usr/bin/yes | /usr/bin/head -c 1000"],
                                         cwd: tempDir(), maxBytes: 100)
        XCTAssertEqual(small.stdout.utf8.count, 100)
        XCTAssertTrue(small.truncated)
    }

    /// Below the system tier host.process.run refuses and runs nothing, trusted or not.
    func testNonSystemExtensionIsRefused() throws {
        let dir = tempDir()
        for trusted in [true, false] {
            let r = try luaRun(try lua(dir, privileged: false, trusted: trusted), "{ argv = { \"/bin/echo\", \"ran\" } }")
            XCTAssertEqual(r["ok"] as? Bool, false)
            XCTAssertEqual(r["stdout"] as? String, "", "a non-system extension ran a process")
            XCTAssertTrue((r["error"] as? String)?.contains("restricted to system extensions") == true)
        }
    }

    /// The child gets PATH, HOME and LANG only (not ours), stdin at /dev/null, and the extension dir as cwd.
    func testEnvIsNotInherited() async throws {
        setenv("PROSPER_PROC_RUN_CANARY", "leak", 1)
        defer { unsetenv("PROSPER_PROC_RUN_CANARY") }
        let dir = tempDir()
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c",
                                            "echo \"[$PROSPER_PROC_RUN_CANARY]|$PATH|$LANG|$HOME\"; read x; echo \"read=$?\"; pwd -P"],
                                     cwd: dir)
        let lines = r.stdout.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "[]|/usr/bin:/bin:/usr/sbin:/sbin|en_US.UTF-8|\(NSHomeDirectory())")
        XCTAssertTrue(lines.contains("read=1"), "stdin is not at EOF: \(lines)")
        // realpath(3), as pwd -P: resolvingSymlinksInPath drops a leading /private (/var/folders is /private/var/folders)
        let real = try XCTUnwrap(realpath(dir.path, nil).map { p in defer { free(p) }; return String(cString: p) })
        XCTAssertEqual(lines.last, real)
        XCTAssertEqual(r.status, 0)
    }

    /// #1881: stdin is /dev/null whatever ours is. A CI xctest's own stdin is already at EOF, so the row above passes
    /// with the child inheriting ours; here our fd 0 is a pipe holding a line for the run (red with standardInput
    /// unset, mutant stdin: the child reads the line and prints read=0). Our fd 0 is put back before the row ends.
    func testStdinIsNullEvenWhenOursHoldsALine() async throws {
        let dir = tempDir()
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(Data("line\n".utf8))
        let saved = dup(0)
        guard saved >= 0 else { return XCTFail("dup(0) failed") }
        defer {
            dup2(saved, 0)
            close(saved)
            try? pipe.fileHandleForWriting.close()
        }
        XCTAssertEqual(dup2(pipe.fileHandleForReading.fileDescriptor, 0), 0)
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", "read x; echo \"read=$?\""], cwd: dir)
        XCTAssertEqual(r.stdout, "read=1\n", "the child read our stdin")
        XCTAssertEqual(r.status, 0)
    }

    /// At most two run at once for the app; a live group is registered for the quit drain.
    func testAtMostTwoRunAtOnceAndGroupsAreRegistered() async throws {
        let dir = tempDir()
        let tasks = (0..<2).map { _ in
            Task { await ProcessRun.run(argv: ["/bin/sh", "-c", "echo $$; exec /bin/sleep 30"], cwd: dir, timeout: 5) }
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        let third = await ProcessRun.run(argv: ["/bin/echo", "x"], cwd: dir)
        let registered = CodexHarness.livePGIDs.withLock { $0.count }
        tasks.forEach { $0.cancel() }
        var pgids: [pid_t] = []
        for t in tasks { if let p = parsePid((await t.value).stdout.split(separator: "\n").first.map(String.init)) { pgids.append(p) } }
        defer { pgids.forEach { _ = killIfReal($0) } }
        XCTAssertTrue(third.error?.contains("already running") == true, third.error ?? "the third ran")
        XCTAssertGreaterThanOrEqual(registered, 2, "the live groups are not registered for quit")
        XCTAssertEqual(pgids.count, 2)
        let after = await ProcessRun.run(argv: ["/bin/echo", "x"], cwd: dir)
        XCTAssertEqual(after.stdout, "x\n", "a slot was not given back")
    }

    // MARK: a program that closed its output (#2964)

    private static let closesItsOutput = "exec >&- 2>&-; "

    private func pid(in r: ProcessRun.Result) throws -> pid_t {
        try XCTUnwrap(parsePid(r.stdout.split(separator: "\n").first.map(String.init)), "no pid: \(r)")
    }

    private func unregistered(_ pgid: pid_t) async -> Bool {
        for _ in 0..<150 {
            if ProcessGroups.livePGIDs.withLock({ $0[pgid] == nil }) { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    /// It has the rest of its time and its own status. Before #2964 it was ended at once: status 143.
    func testProgramThatOnlyClosedItsOutputKeepsItsTime() async {
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", "echo x; " + Self.closesItsOutput + "/bin/sleep 0.5; exit 3"],
                                     cwd: tempDir(), timeout: 10)
        XCTAssertEqual(r, ProcessRun.Result(status: 3, stdout: "x\n"))
    }

    func testProgramThatClosedItsOutputAndRunsOverItsTimeIsKilled() async throws {
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", "echo $$; " + Self.closesItsOutput + "exec /bin/sleep 20"],
                                     cwd: tempDir(), timeout: 1)
        let pgid = try pid(in: r)
        defer { _ = killIfReal(pgid) }   // our own child's group
        XCTAssertTrue(r.timedOut)
        XCTAssertEqual(r.status, 128 + SIGTERM)
        let gone = await groupGone(pgid, within: 2), cleared = await unregistered(pgid)
        XCTAssertTrue(gone, "the group outlived its time")
        XCTAssertTrue(cleared, "the killed group is still registered")
    }

    func testProgramThatClosedItsOutputAndIgnoresTermIsKilled() async throws {
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", "trap '' TERM; echo $$; " + Self.closesItsOutput
                                            + "exec /bin/sleep 20"], cwd: tempDir(), timeout: 1)
        let pgid = try pid(in: r)
        defer { _ = killIfReal(pgid) }
        XCTAssertTrue(r.timedOut)
        XCTAssertEqual(r.status, 128 + SIGKILL)
        let gone = await groupGone(pgid, within: 2)
        XCTAssertTrue(gone, "the group outlived SIGKILL")
    }

    func testRequestDroppedAfterTheOutputClosedKillsTheGroup() async throws {
        let dir = tempDir(), closed = dir.appendingPathComponent("closed").path
        let task = Task { await ProcessRun.run(argv: ["/bin/sh", "-c", "echo $$; " + Self.closesItsOutput
                                                      + ": > closed; exec /bin/sleep 20"], cwd: dir, timeout: 10) }
        let limit = Date().addingTimeInterval(8)
        while !FileManager.default.fileExists(atPath: closed), Date() < limit { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)   // the reader is past its loop
        let start = Date()
        task.cancel()
        let r = await task.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        let pgid = try pid(in: r)
        defer { _ = killIfReal(pgid) }
        XCTAssertFalse(r.timedOut)
        XCTAssertEqual(r.status, 128 + SIGTERM)
        let gone = await groupGone(pgid, within: 2)
        XCTAssertTrue(gone, "the group outlived the dropped request")
    }

    func testSignalThatEndsAProgramAfterItsOutputClosedIsInTheStatus() async {
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", Self.closesItsOutput + "/bin/sleep 0.3; kill -KILL $$"],
                                     cwd: tempDir(), timeout: 10)
        XCTAssertEqual(r, ProcessRun.Result(status: 128 + SIGKILL))
    }

    /// The program ends by itself; what it left in its group goes, its own status stays.
    func testChildLeftInTheGroupGoesAfterTheProgramEnded() async throws {
        let dir = tempDir()
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", "echo $$; " + Self.closesItsOutput
                                            + "/bin/sleep 20 & /bin/sleep 0.3; exit 4"], cwd: dir, timeout: 10)
        let pgid = try pid(in: r)
        defer { _ = killIfReal(pgid) }
        XCTAssertEqual(r.status, 4)
        XCTAssertFalse(r.timedOut)
        let gone = await groupGone(pgid, within: 3), cleared = await unregistered(pgid)
        XCTAssertTrue(gone, "the child outlived the program")
        XCTAssertTrue(cleared)
    }

    /// A child with a group of its own (`set -m`) holds the pipe: the answer does not wait for it.
    func testChildThatLeftTheGroupDoesNotHoldTheAnswer() async throws {
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", "set -m; /bin/sleep 20 & echo $!; exit 5"], cwd: tempDir(),
                                     timeout: 10)
        let child = try pid(in: r)
        defer { _ = killIfReal(child, group: false) }   // our own recorded pid
        XCTAssertEqual(kill(child, 0), 0, "precondition: the child still holds the pipe")
        XCTAssertEqual(r.status, 5)
        XCTAssertFalse(r.timedOut)
    }

    func testRequestDroppedBeforeTheStartRunsNothing() async {
        let dir = tempDir(), ran = dir.appendingPathComponent("ran").path
        let task = Task { () -> ProcessRun.Result in
            withUnsafeCurrentTask { $0?.cancel() }   // already cancelled: onCancel runs before execute
            return await ProcessRun.run(argv: ["/usr/bin/touch", ran], cwd: dir)
        }
        let r = await task.value
        XCTAssertTrue(r.error?.contains("dropped") == true, r.error ?? "it ran")
        XCTAssertTrue(r.status == nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran))
    }

    /// Dropped at 0 to 11 ms, across the start and the end: each answers, and none leaves its group registered.
    func testRequestDroppedAroundTheStartAnswers() async {
        let dir = tempDir(), before = Set(ProcessGroups.livePGIDs.withLock { Array($0.keys) })
        for i in 0..<36 {
            let task = Task { await ProcessRun.run(argv: ["/bin/echo", "x"], cwd: dir) }
            try? await Task.sleep(nanoseconds: UInt64(i % 12) * 1_000_000)
            task.cancel()
            let r = await task.value
            XCTAssertFalse(r.timedOut, "run \(i)")
            XCTAssertTrue(r.error?.contains("dropped") == true || r.status == 0 || r.status == 128 + SIGTERM, "run \(i): \(r)")
        }
        for pgid in ProcessGroups.livePGIDs.withLock({ Array($0.keys) }) where !before.contains(pgid) {
            let cleared = await unregistered(pgid)
            XCTAssertTrue(cleared, "group \(pgid) is still registered")
        }
    }

    /// The kill does not end it (the seam holds back every signal to it): timed out, no status, and the group stays
    /// registered for the quit. Asking such a program how it ended would raise.
    func testProgramThatOutlivesTheKillAnswersAsTimedOut() async throws {
        let real = ProcessGroups.sendSignal, earlier = Set(ProcessGroups.livePGIDs.withLock { Array($0.keys) })
        ProcessGroups.sendSignal = { earlier.contains(-$0) ? kill($0, $1) : 0 }
        defer { ProcessGroups.sendSignal = real }
        let r = await ProcessRun.run(argv: ["/bin/sh", "-c", "echo $$; exec /bin/sleep 20"], cwd: tempDir(), timeout: 0.5)
        let pgid = try pid(in: r)
        defer {
            _ = killIfReal(pgid)
            ProcessGroups.livePGIDs.withLock { _ = $0.removeValue(forKey: pgid) }
        }
        XCTAssertTrue(r.timedOut)
        XCTAssertTrue(r.status == nil, "a status of a program that still runs: \(r)")
        XCTAssertEqual(kill(pgid, 0), 0, "precondition: it still runs")
        XCTAssertTrue(ProcessGroups.livePGIDs.withLock { $0[pgid] != nil }, "the quit would not find the group")
    }

    /// waitUntilExit after isRunning was seen false took about 70 ms, and it has no end.
    func testTheRunnerNeverWaitsThroughFoundation() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperEngineKernel/ProcessRun.swift")
        let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        XCTAssertTrue(code.contains { $0.contains("process.isRunning") }, "the row reads the runner")
        XCTAssertEqual(code.filter { $0.contains("waitUntilExit") }, [])
    }

    private func groupGone(_ pgid: pid_t, within limit: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if kill(-pgid, 0) == -1, errno == ESRCH { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return kill(-pgid, 0) == -1 && errno == ESRCH
    }
}
