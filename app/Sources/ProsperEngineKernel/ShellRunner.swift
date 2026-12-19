import Foundation

// #2747 (OQ-257, plan #2745 phase 2): moved verbatim from ProsperLauncher/SystemCommands.swift, so the engine's
// EngineExtensionHostServices runs host.shell over the same runner as Launcher's `> cmd` (which imports it from here).

/// Runs a shell command (`> <cmd>`) via `/bin/zsh -c` and captures output.
///
/// Cancellation-aware (#833): `ExtensionHost.awaitSync` cancels the task on timeout, and
/// the cancel kills zsh's whole process group (TERM, SIGKILL after 1 s), so neither zsh
/// nor anything it started outlives the extension's timeout (unless the call opts out
/// with `keep_running`).
package enum ShellRunner {
    /// Captured output stops at the cap. Past it the pipe is still read and discarded, so a
    /// `> cmd` with a lot of output still finishes its side effects, but only up to
    /// `drainCap` bytes in all: then the read end is closed and the writer gets SIGPIPE,
    /// as under `| head` (#1026: `> yes` drained forever). `> cmd` is read by a human: 1 MiB
    /// plus the marker. host.shell.run output is parsed (bookmarks JSON), so its cap is a
    /// memory guard only and truncation is reported as a flag, never in the text.
    package static let outputCap = 1 << 20
    package static let hostOutputCap = 64 << 20
    package static let drainCap = 256 << 20
    package static let truncationMarker = "[output truncated at 1 MiB]"
    /// Tests never run a real login shell (it sources the operator's zprofile).
    package static let shellFlag = loginFlag(underTest: NSClassFromString("XCTestCase") != nil)
    package static func loginFlag(underTest: Bool) -> String { underTest ? "-c" : "-lc" }
    /// Test seam (#1026): the environment zsh gets, so a test points ZDOTDIR and HOME at a
    /// dir it made and zsh reads no real dotfile. nil (production): inherit ours.
    package nonisolated(unsafe) static var testEnvironment: [String: String]?
    /// How zsh ended (#1055): its exit status, or the signal that killed it. #2731: the enum is the kernel's ShellExit,
    /// so ExtensionHostServices (ProsperExtensions, which links no Launcher) names the same type.
    package typealias Exit = ShellExit

    /// `> cmd`: 1 MiB, marker appended on truncation.
    package static func run(_ command: String) async -> String {
        let r = await run(command, cap: outputCap)
        return r.truncated ? r.text + "\n" + truncationMarker : r.text
    }

    package static func run(_ command: String, cap: Int,
                    shellFlag: String = ShellRunner.shellFlag) async -> (text: String, truncated: Bool, exit: Exit?) {
        let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        // exit nil = nothing ran: a blank command, a cancel before the spawn, zsh not launched.
        guard !cmd.isEmpty else { return ("", false, nil) }
        let job = Job()
        let environment = testEnvironment
        // The kill ends zsh, and the reader stops once zsh is gone, so the single resume still
        // runs: a cancel racing a normal exit can neither double-resume nor leak the continuation.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: job.execute(cmd, cap: cap, shellFlag: shellFlag,
                                                               environment: environment))
                }
            }
        } onCancel: {
            job.cancel()
        }
    }

    private final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t = 0
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            let pid = self.pid
            lock.unlock()
            // Foundation spawns the child as its own group leader (ProcessGroupKillTests).
            if pid > 0 { ProcessGroups.killGroup(pid, grace: 1) }
        }

        func execute(_ cmd: String, cap: Int, shellFlag: String,
                     environment: [String: String]?) -> (text: String, truncated: Bool, exit: Exit?) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            // Login shell (`-l`): sources /etc/zprofile (path_helper adds
            // /usr/local/bin) and ~/.zprofile (e.g. `brew shellenv` adds
            // /opt/homebrew/bin). A GUI app launched by LaunchServices only
            // inherits PATH=/usr/bin:/bin:/usr/sbin:/sbin, so without this a
            // bare `code`, `cursor`, `gh`, etc. is not found.
            process.arguments = [shellFlag, cmd]
            if let environment { process.environment = environment }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            // Spawn under the lock so a cancel either sees the pid or stops the spawn.
            lock.lock()
            guard !cancelled else { lock.unlock(); return ("", false, nil) }
            do {
                try process.run()
            } catch {
                lock.unlock()
                return ("error: \(error.localizedDescription)", false, nil)
            }
            pid = process.processIdentifier
            lock.unlock()

            var data = Data()
            var truncated = false
            var seen = 0
            let reader = pipe.fileHandleForReading
            let fd = reader.fileDescriptor
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            // #1026: EOF alone is not the end. A child that left zsh's group (setsid, set -m)
            // holds the write end past zsh's exit or the group kill; once zsh is gone, read
            // only what is already in the pipe and stop.
            // shortcut: a 200 ms poll notices zsh's exit, upgrade to a termination fd if it shows in profiles.
            while seen < ShellRunner.drainCap {
                let exited = !process.isRunning   // before the poll: an empty pipe after it is final
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, exited ? 0 : 200)
                if ready < 0 { if errno == EINTR { continue }; break }
                if ready == 0 { if exited { break }; continue }
                let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n < 0 { if errno == EINTR || errno == EAGAIN { continue }; break }
                if n == 0 { break }   // EOF
                seen += n
                let room = cap - data.count
                if n > room { truncated = true }
                data.append(contentsOf: buf[0..<min(n, room)])
            }
            try? reader.close()   // a writer still there gets SIGPIPE/EPIPE instead of a full pipe
            process.waitUntilExit()
            lock.lock()
            pid = 0   // reaped: a late cancel must not signal a recycled pid
            lock.unlock()
            let status = process.terminationStatus
            let exit: Exit = process.terminationReason == .uncaughtSignal ? .signal(status) : .exit(status)
            // decoding (not String(data:)): a cap cut inside a UTF-8 sequence must not blank the output.
            return (String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), truncated, exit)
        }
    }
}
