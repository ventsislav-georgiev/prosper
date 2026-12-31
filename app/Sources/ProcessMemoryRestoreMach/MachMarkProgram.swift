import Foundation
import ProcessMemoryRestore
import ProcessMemoryRestoreWire
import ProsperAppStageCore

/// #3433: the clean-up process as a whole: one thread, one queue of the kernel, and nothing that runs beside it. It waits for
/// the pipe, a breakpoint, the end of the tool, the end of the target, or the time `MarkCleanerEnd` has named. With no change
/// noted there is no such time, and the wait ends with one of the others: at the latest when its parent does.
///
/// It decides nothing about the target: that is `MarkCleaner` and `MarkTakeBack`.
package final class MachMarkProgram {
    /// For one wake, so that a target that hits without a pause cannot keep the pipe or the clock waiting.
    private static let mostTraps = 64

    private let queue: Int32, traps: MachTrapPort, parent: pid_t
    private let pipe: MarkPipe, peer: StagePeer, prosper: MarkFateWriter?
    private var end: MarkCleanerEnd?, target: MachMarkTarget?
    /// As it was when this process was started; counts only when it is the proven one.
    private var token: Data?
    private var isPipeWatched = true, hasNews = false, hasTraps = false
    private var hasToolExited = false, hasTargetEnded = false

    /// Takes over both files. nil: no port, no queue, or the parent has ended.
    package init?(peer: StagePeer, pipe: Int32 = MarkProgram.pipe, prosper: Int32 = MarkProgram.prosper) {
        self.pipe = MarkPipe(owning: pipe)
        self.prosper = MarkFateWriter(owning: prosper)
        (self.peer, parent) = (peer, getppid())
        let queue = kqueue()
        guard queue >= 0, let traps = MachTrapPort() else { return nil }
        (self.queue, self.traps) = (queue, traps)
        _ = fcntl(queue, F_SETFD, FD_CLOEXEC)
        // The parent is looked at again once its end can no longer be missed.
        guard watch(UInt(parent), EVFILT_PROC, UInt32(NOTE_EXIT)), getppid() == parent,
              watch(UInt(traps.set), EVFILT_MACHPORT), watch(UInt(pipe), EVFILT_READ) else { return nil }
    }
    deinit { _ = close(queue) }

    /// Everything but the first files, whatever this process was started with.
    package static func closeOthers() {
        let size = MemoryLayout<proc_fdinfo>.stride
        let most = Int(proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)) / size + 16
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: most)
        let got = Int(proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &files, Int32(most * size))) / size
        for file in files.prefix(max(0, got)) where file.proc_fd > MarkProgram.prosper { _ = close(file.proc_fd) }
    }

    /// Until there is nothing left to do. The exit code.
    package func run() -> Int32 {
        token = peer.token(pipe.fd)
        let end = MarkCleanerEnd(pipe: pipe, peer: peer, ports: MachAskedPorts(), prosper: prosper, endTool: { [unowned self] in endTool() },
                                 make: { [unowned self] port, link in make(port, link) })
        self.end = end
        end.begin()
        while !isOver(end) {
            end.turn(within: .max) { self.wait($0) }
            if hasToolExited { end.cleaner?.toolExited() }   // counts once
            if hasTargetEnded {
                hasTargetEnded = false
                end.cleaner?.takeBack.targetEnded()
            }
            if hasTraps { takeTraps() }
        }
        // One that came while the handler was put back. What lies there later goes back unanswered with this process.
        takeTraps()
        if let cleaner = end.cleaner { return Int32(cleaner.takeBack.report.code.rawValue) }
        if case .unproven = end.end { return MarkProgram.Exit.unproven.rawValue }
        return MarkProgram.Exit.noTarget.rawValue
    }

    private func isOver(_ end: MarkCleanerEnd) -> Bool {
        if let cleaner = end.cleaner { return cleaner.isEnded }
        // Without a target nothing was changed.
        return end.end != nil || hasToolExited
    }

    // MARK: the target

    private func make(_ port: UInt32, _ link: any MarkToolLink) -> MarkCleaner? {
        guard let target = try? MachMarkTarget(port: port), let pid = try? target.identity().pid else { return nil }
        // By its pid, so the port is asked once more when the watch is there. After an exec the port is dead as well.
        guard watch(UInt(pid), EVFILT_PROC, UInt32(NOTE_EXIT) | UInt32(NOTE_EXEC)), !target.isGone() else { return nil }
        self.target = target
        return MarkCleaner(target: target, link: link, handler: traps.handler)
    }

    private func takeTraps() {
        hasTraps = false
        for _ in 0..<Self.mostTraps {
            switch traps.next() {
            case .nothing: return
            case .broken: continue
            case .trap(let message):
                guard let target, let cleaner = end?.cleaner else {
                    message.giveBack()
                    continue
                }
                cleaner.trap(target.take(message))
            }
        }
    }

    /// D3: by the token of the pipe. macOS compares all of it, so it can hit no other process that has the pid by now.
    private func endTool() -> Bool {
        guard !hasToolExited, getppid() == parent, let token, token.count == MemoryLayout<audit_token_t>.size, end?.isTool(token) == true else { return false }
        var who = token.withUnsafeBytes { $0.loadUnaligned(as: audit_token_t.self) }
        return proc_signal_with_audittoken(&who, SIGKILL) == 0
    }

    // MARK: the wait

    /// The struct, not the call of the same name.
    private typealias Event = kevent

    private func watch(_ what: UInt, _ filter: Int32, _ notes: UInt32 = 0, _ flags: Int32 = EV_ADD) -> Bool {
        var change = Event(ident: what, filter: Int16(filter), flags: UInt16(flags), fflags: notes, data: 0, udata: nil)
        return kevent(queue, &change, 1, nil, 0, nil) == 0
    }

    /// True: something lies in the pipe, or it is closed. A pipe that is over is not asked: it would be news for ever.
    private func wait(_ time: UInt64) -> Bool {
        if isPipeWatched, end?.end != nil || hasToolExited {
            isPipeWatched = false
            _ = watch(UInt(pipe.fd), EVFILT_READ, 0, EV_DELETE)
        }
        var events = [Event](repeating: Event(), count: 8), limit = timespec()
        let isEndless = time > UInt64(Int32.max)
        if !isEndless { (limit.tv_sec, limit.tv_nsec) = (Int(time / 1000), Int(time % 1000) * 1_000_000) }
        let count = isEndless ? kevent(queue, nil, 0, &events, 8, nil) : kevent(queue, nil, 0, &events, 8, &limit)
        hasNews = false
        for event in events.prefix(max(0, Int(count))) {
            switch Int32(event.filter) {
            case EVFILT_READ: hasNews = true
            case EVFILT_MACHPORT: hasTraps = true
            case EVFILT_PROC: if event.ident == UInt(parent) { hasToolExited = true } else { hasTargetEnded = true }
            default: break
            }
        }
        return hasNews && isPipeWatched
    }
}
