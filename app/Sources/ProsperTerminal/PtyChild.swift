import Darwin
import Foundation

/// Darwin's fork(), which Swift marks unavailable; forkpty is this same fork after openpty.
@_silgen_name("fork") private func ptyFork() -> pid_t

/// A child process attached to a pseudo-terminal. Used to run `dch` as a client
/// with a real controlling tty so its line discipline, SIGWINCH redraw, and raw
/// key handling behave exactly as in a terminal. Output is pumped on a dedicated
/// thread with back-pressure (the next read waits until the previous chunk is
/// handed off), so a fast stream (Claude Code) can't run the process out of memory.
package final class PtyChild: @unchecked Sendable {
    private var masterFD: Int32 = -1
    /// #1804: the parent's own slave fd, closed after the reap. With it open, the child's exit waits for the master
    /// to read its output; without it, Darwin flushes unread output ~0.6 s after the last slave close (EOF, 0 bytes).
    private var slaveFD: Int32 = -1
    private var pid: pid_t = -1
    private let onOutput: ([UInt8]) -> Void
    private let onExit: (Int32) -> Void
    private var done = false
    /// Recursive (#885): `signal` runs under it, and a test's seam reads isJiggling there.
    private let lock = NSRecursiveLock()
    /// #885: redraw(rearm:)'s SIGURG; tests record (pid, signal) instead of sending it.
    private let signal: @Sendable (pid_t, Int32) -> Void
    /// Runs redraw()'s restore; 120 ms on a global queue. Tests hold it to resize mid-jiggle (#1003).
    private let scheduleRestore: @Sendable (@escaping @Sendable () -> Void) -> Void
    private var lastCols = 80
    private var lastRows = 24
    private var jiggling = false
    /// Test seam (#212): true from redraw()'s shrink until its delayed restore has run.
    package var isJiggling: Bool { lock.withLock { jiggling } }
    /// How the read loop ended, e.g. "EIO after 12 bytes" (#1942). Set before onExit, so a test reads it there.
    private var _endReason = ""
    package var endReason: String { lock.withLock { _endReason } }

    package enum PtyError: Error { case forkFailed }

    package init(exe: String, args: [String], env: [String: String], cols: Int, rows: Int,
         cwd: String = NSHomeDirectory(),
         signal: @escaping @Sendable (pid_t, Int32) -> Void = { _ = Darwin.kill($0, $1) },
         scheduleRestore: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = {
             DispatchQueue.global().asyncAfter(deadline: .now() + 0.12, execute: $0)
         },
         onOutput: @escaping ([UInt8]) -> Void, onExit: @escaping (Int32) -> Void) throws {
        self.onOutput = onOutput
        self.onExit = onExit
        self.signal = signal
        self.scheduleRestore = scheduleRestore

        // Build C argv/envp BEFORE forking — the child (post-fork, pre-exec) must not
        // allocate or call non-async-signal-safe functions, so everything is ready.
        let argv = ([exe] + args).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        // Prosper.app's own cwd is "/", so without a chdir every session started there.
        let dir = strdup(cwd)
        // The fallback too: a Swift literal passed to chdir bridges (and may allocate) in the child.
        let root = strdup("/")
        defer {
            free(dir)
            free(root)
            argv.forEach { if let p = $0 { free(p) } }
            envp.forEach { if let p = $0 { free(p) } }
        }

        lastCols = cols
        lastRows = rows
        var ws = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        var amaster: Int32 = -1
        var aslave: Int32 = -1
        // forkpty minus its parent-side close of the slave (#1804).
        if openpty(&amaster, &aslave, nil, nil, &ws) != 0 { throw PtyError.forkFailed }
        _ = fcntl(aslave, F_SETFD, FD_CLOEXEC)   // no other child's exec keeps this copy
        let fdLimit = getdtablesize()
        let child = ptyFork()
        if child < 0 { close(amaster); close(aslave); throw PtyError.forkFailed }
        if child == 0 {
            // What forkpty's child does: drop the master, make the slave the controlling tty and fds 0-2.
            close(amaster)
            if login_tty(aslave) != 0 { _exit(1) }   // like forkpty; else the held slave means no EOF ever
            // Close every inherited fd above 2: a Pipe() is not close-on-exec, so a caller's write end would leak (q1793 n2).
            var fd: Int32 = 3
            while fd < fdLimit { close(fd); fd += 1 }
            // Child: replace image. execve only touches the prebuilt C arrays.
            // Clear the signal mask first — it survives fork AND exec, and the Swift
            // runtime thread we fork from has SIGWINCH blocked. dch's client installs a
            // SIGWINCH handler that then never runs, so every resize we push below was
            // dropped: rotating the phone left the session at the old width. sigprocmask
            // is async-signal-safe, so it is legal here.
            var none = sigset_t()
            sigemptyset(&none)
            sigprocmask(SIG_SETMASK, &none, nil)
            // chdir is async-signal-safe. A missing dir must not cost the session: fall back to "/".
            if dir == nil || chdir(dir!) != 0, let root { _ = chdir(root) }
            // argv[0] is exe's pre-fork strdup: passing exe would bridge a Swift String here.
            execve(argv[0], argv, envp)
            _exit(127)  // exec failed
        }
        masterFD = amaster
        slaveFD = aslave
        pid = child
    }

    /// Start the output pump + the SIGCHLD-free reaper. Idempotent-ish: call once.
    package func run() {
        let thread = Thread { [weak self] in self?.pump() }
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// Blocking read loop on the pty master. EOF (child exited / closed its tty) ends
    /// the session; we reap the child for its exit code and notify.
    private func pump() {
        var buf = [UInt8](repeating: 0, count: 1 << 15)
        var total = 0
        var why = "EOF"
        while true {
            let n = buf.withUnsafeMutableBytes { read(masterFD, $0.baseAddress, $0.count) }
            if n > 0 {
                total += n
                onOutput(Array(buf[0..<n]))
            } else if n == 0 {
                break                       // EOF
            } else {
                let e = errno
                if e == EINTR { continue }
                why = e == EIO ? "EIO" : e == EBADF ? "EBADF" : "errno \(e)"
                break                       // EIO when the slave side is gone, etc.
            }
        }
        lock.withLock { _endReason = "\(why) after \(total) bytes" }
        reap()
    }

    private func reap() {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()

        var status: Int32 = 0
        if pid > 0 { waitpid(pid, &status, 0) }
        // Close under the lock so redraw()'s delayed restore can't ioctl a
        // recycled fd after the child is gone.
        lock.lock()
        if masterFD >= 0 { close(masterFD); masterFD = -1 }
        if slaveFD >= 0 { close(slaveFD); slaveFD = -1 }
        lock.unlock()
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        onExit(code)
    }

    /// Write client keystrokes / pasted bytes to the pty. Partial writes are looped.
    package func write(_ bytes: [UInt8]) {
        let fd = lock.withLock { masterFD }
        guard fd >= 0 else { return }
        var off = 0
        bytes.withUnsafeBytes { raw in
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n > 0 { off += n }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
        }
    }

    /// Push a new window size; dch's client gets SIGWINCH and forwards MSG_WINCH.
    /// The size record and the ioctl stay under one lock so redraw()'s restore
    /// can never interleave and leave the pty at a stale size.
    package func resize(cols: Int, rows: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard masterFD >= 0 else { return }
        lastCols = cols
        lastRows = rows
        var ws = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(masterFD, TIOCSWINSZ, &ws)
    }

    /// Force a remote repaint: jiggle the window size (rows-1, then restore after a
    /// beat). A plain SIGWINCH is NOT enough — Node/Ink apps (Claude Code) only
    /// re-render when the queried size actually CHANGED, so a same-size WINCH is
    /// dropped and an attach mid-prompt stays a black screen until a keypress.
    /// Two real size changes guarantee two resize events and a full repaint.
    /// The 120 ms gap keeps the kernel/dch from coalescing them into a no-op.
    ///
    /// `rearm` (#885, the server's 0x07 only): then SIGURG to this child, as dch serve 1.58.0 does after its
    /// jiggle (v1.58.0 serve.c:1815-1829), also when no jiggle starts. A dch 1.58.0+ client answers it with
    /// MSG_ATTACH, so its master re-arms the session's terminal modes, then MSG_REDRAW (attach.c:213-224,
    /// :1134-1149); an older one ignores it, SIGURG's default. Sent under the lock and only while !done:
    /// reap() sets done under this lock before its waitpid, the only reap of this pid, so the pid is still
    /// this child (at worst a zombie), never one the system has handed to another process.
    package func redraw() { redraw(rearm: false) }

    /// #1793: the client's pid while it runs (dch's `--passive`/`--active <name> --pid` names it); nil once reaped.
    package var clientPid: pid_t? { lock.withLock { !done && pid > 0 ? pid : nil } }

    package func redraw(rearm: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        // Claim the jiggle only once we know we'll schedule the restore that
        // releases it — a bail here must not wedge every future redraw().
        if !jiggling, masterFD >= 0, lastRows > 2 {
            jiggling = true
            var small = winsize(ws_row: UInt16(lastRows - 1), ws_col: UInt16(lastCols),
                                ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(masterFD, TIOCSWINSZ, &small)
            // Runs on a global queue, 120 ms on; it takes the lock itself.
            scheduleRestore { [weak self] in
                guard let self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                self.jiggling = false
                guard self.masterFD >= 0 else { return }
                // Restore to the CURRENT size (a real resize may have landed
                // meanwhile). Read + ioctl stay under the lock so a concurrent
                // resize() can't be clobbered by this stale restore.
                var ws = winsize(ws_row: UInt16(self.lastRows), ws_col: UInt16(self.lastCols),
                                 ws_xpixel: 0, ws_ypixel: 0)
                _ = ioctl(self.masterFD, TIOCSWINSZ, &ws)
            }
        }
        if rearm, pid > 0 { signal(pid, SIGURG) }
    }

    /// Detach: SIGHUP the dch client so it exits; its master daemon keeps running.
    ///
    /// SIGHUP alone is not enough. A client whose output stopped being drained blocks in
    /// `write()` on its pty, and in that state it never acts on SIGHUP or SIGTERM —
    /// verified on a Mac where 39 leaked clients survived both and only died to SIGKILL.
    /// Each survivor keeps reporting its window size to the master, and dch keeps one
    /// size per session, so a leak doesn't just waste a process: it narrows the session
    /// for the phone actually looking at it. Hence the escalation. The client is a leaf —
    /// the master daemon and everything running inside the session are untouched.
    package func terminate() {
        lock.lock()
        let alreadyDone = done
        let p = pid
        lock.unlock()
        guard !alreadyDone, p > 0 else { return }
        kill(p, SIGHUP)
        // pump()'s read will hit EOF and reap; closing the fd here would race it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillRunning = !self.done
            self.lock.unlock()
            if stillRunning, kill(p, 0) == 0 { kill(p, SIGKILL) }
        }
    }
}
