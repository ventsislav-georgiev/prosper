import Darwin
import Foundation
import ProsperAppStageCore

/// #3061: the running helper, as StageClient needs it.
package struct StageChild: Sendable {
    package let pid: pid_t
    /// Ends it hard. The display goes with it.
    package let end: @Sendable () -> Void
    package init(pid: pid_t, end: @escaping @Sendable () -> Void) { (self.pid, self.end) = (pid, end) }
}

/// Starts the helper with `pipe` as its end (the caller keeps and closes its own copy); nil when it did not start.
/// `onExit` comes once, on any thread, with the exit code (128 plus the signal when one ended it).
package typealias StageSpawner = @Sendable (_ pipe: Int32, _ onExit: @escaping @Sendable (Int32) -> Void) -> StageChild?

package enum StageProcess {
    /// A child in a session of its own with nothing but the pipe: no other file, no environment. Under XCTest it starts the
    /// helper only with the made-up display, so no test makes a real one. `testWord`: the first word another program must have
    /// there (#3053: the memory tool).
    package static func spawner(executable: String, arguments: [String] = [], testWord: String = "--fake-display") -> StageSpawner {
        { pipe, onExit in
            guard NSClassFromString("XCTestCase") == nil || arguments.first == testWord else { return nil }
            var files: posix_spawn_file_actions_t?, how: posix_spawnattr_t?
            guard posix_spawn_file_actions_init(&files) == 0 else { return nil }
            defer { posix_spawn_file_actions_destroy(&files) }
            guard posix_spawnattr_init(&how) == 0 else { return nil }
            defer { posix_spawnattr_destroy(&how) }
            posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&files, 1, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0)
            if pipe == StagePipe.helperEnd {
                posix_spawn_file_actions_addinherit_np(&files, pipe)
            } else {
                posix_spawn_file_actions_adddup2(&files, pipe, StagePipe.helperEnd)
            }
            // This runs on a dispatch queue, whose threads block TERM, ALRM and others, and a child inherits that. Handlers
            // need no reset: Prosper ignores SIGPIPE only (AppDelegate), and so does the helper.
            var none = sigset_t()
            sigemptyset(&none)
            posix_spawnattr_setsigmask(&how, &none)
            posix_spawnattr_setflags(&how, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK))
            let argv = ([executable] + arguments).map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            let environment: [UnsafeMutablePointer<CChar>?] = [nil]
            var pid: pid_t = 0
            guard posix_spawn(&pid, executable, &files, &how, argv, environment) == 0 else { return nil }
            let reaper = Reaper(pid: pid, onExit: onExit)
            reaper.watch()
            return StageChild(pid: pid, end: { reaper.end() })
        }
    }

    /// Takes the child's end once. Its number is ours until then, so `end` can never hit another process.
    private final class Reaper: @unchecked Sendable {
        private let pid: pid_t, lock = NSLock(), onExit: @Sendable (Int32) -> Void
        private var isOver = false
        private var source: DispatchSourceProcess?

        init(pid: pid_t, onExit: @escaping @Sendable (Int32) -> Void) { (self.pid, self.onExit) = (pid, onExit) }

        func watch() {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .userInitiated))
            // Held until the child has ended. macOS can tell of the end a moment before waitpid may take it (1 of 1,300
            // measured), and tells it once only, so here it waits for it.
            source.setEventHandler { self.reap(0) }
            lock.withLock { self.source = source }
            source.resume()
            reap(WNOHANG)   // it may have ended before the source was there
        }

        private func reap(_ how: Int32) {
            var status: Int32 = 0
            let isMine = lock.withLock {
                guard !isOver else { return false }
                var got = waitpid(pid, &status, how)
                while got == -1, errno == EINTR { got = waitpid(pid, &status, how) }
                guard got == pid else { return false }
                isOver = true
                source?.cancel()
                source = nil
                return true
            }
            if isMine { onExit(status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)) }
        }

        func end() { lock.withLock { if !isOver { _ = kill(pid, SIGKILL) } } }
    }
}
