import Foundation
import ProcessMemoryRestoreWire

/// #3433: the tool's side of the start (design #3211, section 1, step 4). The caller lays the service port right before and
/// clears the slot right after (`MarkPortGiver`).
package enum MachMarkStart {
    /// In a session of its own, with these files and no other, no environment. The caller keeps and closes its own copies.
    /// The pid is the caller's to wait for. nil: it did not start.
    package static func start(_ executable: String, _ arguments: [String] = [], pipe: Int32, prosper: Int32?) -> pid_t? {
        // Copies far up, so that neither lies where the other one goes.
        var high: [Int32] = []
        defer { high.forEach { _ = close($0) } }
        for file in [pipe, prosper].compactMap(\.self) {
            let copy = fcntl(file, F_DUPFD_CLOEXEC, 16)
            guard copy >= 0 else { return nil }
            high.append(copy)
        }
        var files: posix_spawn_file_actions_t?, how: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&files) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&files) }
        guard posix_spawnattr_init(&how) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&how) }
        for (file, way) in [(Int32(0), O_RDONLY), (1, O_WRONLY), (2, O_WRONLY)] {
            guard posix_spawn_file_actions_addopen(&files, file, "/dev/null", way, 0) == 0 else { return nil }
        }
        for (copy, file) in zip(high, [MarkProgram.pipe, MarkProgram.prosper]) {
            guard posix_spawn_file_actions_adddup2(&files, copy, file) == 0 else { return nil }
        }
        var none = sigset_t()
        sigemptyset(&none)
        guard posix_spawnattr_setsigmask(&how, &none) == 0,
              posix_spawnattr_setflags(&how, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK)) == 0 else { return nil }
        let words = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        let environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        return posix_spawn(&pid, executable, &files, &how, words, environment) == 0 ? pid : nil
    }
}
