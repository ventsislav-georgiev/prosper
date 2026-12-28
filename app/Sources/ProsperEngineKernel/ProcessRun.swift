import Darwin
import Foundation
import os

/// #1563 (v2.1 7.3, 7.4): `host.process.run{argv=,timeout=,max_bytes=}` for the system tier. argv[1] is an absolute
/// path to an existing regular executable, run directly (no shell, no PATH lookup) with a fixed environment, stdin
/// /dev/null and the extension's directory as cwd. The child leads its own group (Foundation's Process spawns with
/// POSIX_SPAWN_SETPGROUP, ProcessGroupKillTests); a timeout or a dropped request ends that group with #833's kill
/// (ProcessGroups.killGroup: SIGTERM, SIGKILL after 1 s). Each stream is capped and drained. At most two run at once
/// for the app, and each live group is in ProcessGroups.livePGIDs so the quit drain takes it down.
/// #2693: a kernel member (docs/prosper-as-library.md section 3 step 5); the group kill and the registry came with it
/// out of CodexHarness (ProcessGroups.swift), so it needs nothing from ProsperApp.
package enum ProcessRun {
    package static let maxTimeout: TimeInterval = 10
    package static let defaultTimeout: TimeInterval = 5
    package static let maxBytes = 1 << 20
    package static let maxConcurrent = 2
    /// argv entries past this are refused (a table that size is a bug, not a command line).
    package static let maxArgs = 1024
    package static let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(),
                                      "LANG": "en_US.UTF-8"]
    /// How long the reader keeps going past the deadline for the group kill to land (grace 1 s + 1 s).
    package static let killSlack: TimeInterval = 2.5

    package struct Result: Equatable, Sendable {
        package var status: Int32?
        package var stdout = ""
        package var stderr = ""
        package var timedOut = false
        package var truncated = false
        /// The refusal, in host words: argv[1] in it went through OutsideText.shown.
        package var error: String?

        /// The memberwise init, spelled out: a synthesized one is internal and ProsperApp builds a timed-out Result.
        package init(status: Int32? = nil, stdout: String = "", stderr: String = "", timedOut: Bool = false,
                     truncated: Bool = false, error: String? = nil) {
            self.status = status
            self.stdout = stdout
            self.stderr = stderr
            self.timedOut = timedOut
            self.truncated = truncated
            self.error = error
        }

        package var ok: Bool { error == nil && !timedOut && status == 0 }

        /// The Lua table: {ok, status, stdout, stderr, timed_out, truncated[, error]}.
        package var lua: [String: Any] {
            var t: [String: Any] = ["ok": ok, "stdout": stdout, "stderr": stderr, "timed_out": timedOut,
                                    "truncated": truncated]
            if let status { t["status"] = Int(status) }
            if let error { t["error"] = error }
            return t
        }
    }

    package static func refused(_ why: String) -> Result { Result(error: "host.process.run: " + why) }

    private static let running = OSAllocatedUnfairLock(initialState: 0)

    /// The refusal for `argv` run in `cwd`, nil when it may run. Only argv[0] (Lua's argv[1]) is checked: the rest
    /// are arguments, passed as they are.
    package static func refusal(argv: [String], cwd: URL?) -> String? {
        guard let path = argv.first, !path.isEmpty else { return "argv[1] is missing" }
        guard argv.count <= maxArgs else { return "argv has more than \(maxArgs) entries" }
        let shown = OutsideText.shown(path)
        guard path.hasPrefix("/") else { return "argv[1] is not an absolute path: \(shown)" }
        var st = stat()
        guard stat(path, &st) == 0 else { return "argv[1] does not exist: \(shown)" }
        guard st.st_mode & S_IFMT == S_IFREG else { return "argv[1] is not a regular file: \(shown)" }
        guard access(path, X_OK) == 0 else { return "argv[1] is not executable: \(shown)" }
        return cwd == nil ? "the extension has no directory" : nil
    }

    /// Runs `argv` and returns how it ended. Cancelling the calling task (the request was dropped) kills the group.
    /// #3103: `longest` and `isCounted` are for a caller inside Prosper with a limit of its own for how many run at once:
    /// nothing that an extension starts is refused because of it.
    package static func run(argv: [String], cwd: URL?, timeout: TimeInterval = defaultTimeout,
                            maxBytes cap: Int = maxBytes, longest: TimeInterval = maxTimeout, isCounted: Bool = true) async -> Result {
        if let why = refusal(argv: argv, cwd: cwd) { return refused(why) }
        guard let cwd else { return refused("the extension has no directory") }
        let taken = !isCounted || running.withLock { n -> Bool in
            guard n < maxConcurrent else { return false }
            n += 1
            return true
        }
        guard taken else { return refused("\(maxConcurrent) processes are already running") }
        let job = Job()
        let limit = ProcessRun.limit(timeout, longest: longest)
        let cap = min(max(cap, 0), maxBytes)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = job.execute(argv: argv, cwd: cwd, timeout: limit, cap: cap)
                    if isCounted { running.withLock { $0 -= 1 } }
                    continuation.resume(returning: r)   // the one resume site
                }
            }
        } onCancel: {
            job.kill()
        }
    }

    package static func limit(_ timeout: TimeInterval, longest: TimeInterval = maxTimeout) -> TimeInterval {
        min(max(timeout.isFinite ? timeout : defaultTimeout, 0), longest)
    }

    private final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t = 0
        private var stopped = false

        /// A dropped request or the timeout: the group goes (once), or the spawn does not happen.
        func kill() {
            let pid: pid_t = lock.withLock {
                defer { stopped = true }
                return stopped ? 0 : self.pid
            }
            if pid > 0 { ProcessGroups.killGroup(pid, grace: 1) }
        }

        func execute(argv: [String], cwd: URL, timeout: TimeInterval, cap: Int) -> Result {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: argv[0])
            process.arguments = Array(argv.dropFirst())
            process.environment = ProcessRun.environment
            process.currentDirectoryURL = cwd
            process.standardInput = FileHandle.nullDevice
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            lock.lock()
            guard !stopped else { lock.unlock(); return ProcessRun.refused("the request was dropped") }
            do {
                try process.run()
            } catch {
                lock.unlock()
                return ProcessRun.refused("argv[1] did not start: \(OutsideText.shown(argv[0]))")
            }
            pid = process.processIdentifier
            ProcessGroups.livePGIDs.withLock { $0[pid] = ProcessGroups.startTime(pid) ?? 0 }
            lock.unlock()

            let deadline = Date().addingTimeInterval(timeout)
            var timedOut = false
            var result = Result()
            var bufs = [Data(), Data()]
            var open = [out.fileHandleForReading.fileDescriptor, err.fileHandleForReading.fileDescriptor]
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            // As ShellRunner (#1026): EOF alone is not the end, a child that left the group can hold a pipe; once the
            // leader is gone only what is already in the pipes is read. Past the deadline plus the kill's slack the
            // reader stops whatever is left, so a flood from an escaped child cannot hold it.
            while open.contains(where: { $0 >= 0 }) {
                let now = Date()
                if !timedOut, now >= deadline { timedOut = true; kill() }
                if now >= deadline.addingTimeInterval(ProcessRun.killSlack) { break }
                let exited = !process.isRunning   // before the poll: empty pipes after it are final
                var fds = open.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                let ready = poll(&fds, nfds_t(fds.count), exited ? 0 : 100)
                if ready < 0 { if errno == EINTR { continue }; break }
                if ready == 0 { if exited { break }; continue }
                for i in fds.indices where fds[i].fd >= 0 && fds[i].revents != 0 {
                    let n = buf.withUnsafeMutableBytes { read(fds[i].fd, $0.baseAddress, $0.count) }
                    if n < 0, errno == EINTR || errno == EAGAIN { continue }
                    if n <= 0 { open[i] = -1; continue }   // EOF or a read error: this stream is done
                    let room = cap - bufs[i].count
                    if n > room { result.truncated = true }   // drained: read on, keep nothing past the cap
                    bufs[i].append(contentsOf: buf[0..<min(n, max(room, 0))])
                }
            }
            try? out.fileHandleForReading.close()   // a writer still there gets SIGPIPE instead of a full pipe
            try? err.fileHandleForReading.close()
            // An early end of the output is not the end of the program: it has the rest of its time (#2964). Only isRunning
            // is asked: once it was seen false, waitUntilExit still took about 70 ms. The first steps are short, for most
            // programs end right after their output; with 5 ms from the start each call took about 8 ms longer.
            var step: UInt32 = 250
            while process.isRunning, !timedOut, !open.contains(where: { $0 >= 0 }) {
                if Date() >= deadline { timedOut = true; kill() } else { usleep(step); step = min(step * 2, 5_000) }
            }
            if process.isRunning { kill() }   // over its time, or a poll error: the group goes before the last wait
            let last = Date().addingTimeInterval(ProcessRun.killSlack)
            while process.isRunning, Date() < last { usleep(5_000) }
            let ended = !process.isRunning   // asked once: how it ended may be read only of a program that did
            let pgid = process.processIdentifier
            let killed = lock.withLock { () -> Bool in
                defer { pid = 0; stopped = true }   // reaped: a late cancel must not signal a recycled pid
                return stopped
            }
            // A group the kill took is unregistered by its escalate. A leader that ended by itself may leave members
            // behind: they go the same way (the id stays reserved while one lives); an empty group is unregistered here.
            if !killed {
                if ProcessGroups.sendSignal(-pgid, 0) == 0 { ProcessGroups.killGroup(pgid, grace: 1) }
                else { ProcessGroups.livePGIDs.withLock { _ = $0.removeValue(forKey: pgid) } }
            }
            result.timedOut = timedOut || !ended   // not even the kill ended it: escalate leaves the group registered
            // A signal death reads as the shell's 128 + signal, so status is a number once it ended.
            if ended {
                let s = process.terminationStatus
                result.status = process.terminationReason == .uncaughtSignal ? 128 + s : s
            }
            result.stdout = String(decoding: bufs[0], as: UTF8.self)
            result.stderr = String(decoding: bufs[1], as: UTF8.self)
            return result
        }
    }
}

/// How a shell command ended (#1055): its exit status, or the signal that killed it. ShellRunner.Exit (ProsperLauncher)
/// is this type; #2731 moved it here so ExtensionHostServices.shellRunCapped (ProsperExtensions) can name it.
/// #2760: public (ExtensionHostServices.shellRunCapped names it): the type and its cases; members stay `package`.
public enum ShellExit: Equatable, Sendable {
    case exit(Int32)
    case signal(Int32)
}
