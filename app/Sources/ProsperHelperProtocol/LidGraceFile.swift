import Foundation

/// #2875: what a starting lid helper knows of the battery grace an earlier process began.
public enum StoredGrace: Equatable {
    /// No file, or one that another helper binary wrote (an update came between): a new grace.
    case missing
    /// This same binary began it that many seconds ago, rounded up.
    case began(secondsAgo: Int)
    /// Damaged, not ours, or from the future.
    case unreadable
}

/// The one line that keeps the start of the lid grace across a restart of the helper (rules:
/// LidHelperCore.reclaimAtStartup). It lives in /var/run, which a boot empties.
///
/// - The clock is CLOCK_MONOTONIC_RAW: nobody can set it, and it goes on while the Mac sleeps, so a restart
///   never finds less time gone than there was. It starts anew at a boot, as the folder does.
/// - The line names the helper binary (volume, inode, modification time). launchd restarts a crashed helper from the same
///   file, an update brings another one: only the first goes on with the stored time.
/// - Written to a second name with O_EXCL, then renamed: no link is followed, and a kill leaves the old line,
///   no line or the whole new one.
///
/// Not thread-safe: the daemon calls it on its state queue.
public final class LidGraceFile {
    public static let systemPath = "/private/var/run/eu.illegible.prosper.lid-grace"

    private let path: String
    private let owner: uid_t
    private let binary: String
    private let clock: () -> UInt64
    private let log: (String) -> Void
    private var logged = false

    public init(path: String, owner: uid_t = 0, binary: String,
                clock: @escaping () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) },
                log: @escaping (String) -> Void) {
        self.path = path
        self.owner = owner
        self.binary = binary
        self.clock = clock
        self.log = log
    }

    /// true: the grace begins now. false: no grace, no file. A failure is logged once per process.
    public func keep(_ on: Bool) {
        if on ? save() : clear(path) { return }
        let why = String(cString: strerror(errno))
        // An old line must not speak for the new grace.
        if on { _ = clear(path) }
        guard !logged else { return }
        logged = true
        log("lid grace file: \(on ? "write" : "remove") failed: \(why)")
    }

    public func load() -> StoredGrace {
        // O_NONBLOCK: a pipe with that name cannot hang the start.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return errno == ENOENT ? .missing : .unreadable }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == owner,
              st.st_mode & (S_IWGRP | S_IWOTH) == 0, st.st_nlink == 1 else { return .unreadable }
        var bytes = [UInt8](repeating: 0, count: 256)
        let n = read(fd, &bytes, bytes.count)
        guard n > 0, n < bytes.count, let line = String(bytes: bytes[..<n], encoding: .utf8), line.hasSuffix("\n")
        else { return .unreadable }
        // Any later version must still write this shape, or an update reads as damage.
        let parts = line.dropLast().split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "lid-grace-1", let began = UInt64(parts[1]) else { return .unreadable }
        guard parts[2] == binary else { return .missing }
        let now = clock()
        guard began <= now else { return .unreadable }
        let gone = now - began
        return .began(secondsAgo: Int(gone / 1_000_000_000) + (gone % 1_000_000_000 == 0 ? 0 : 1))
    }

    private func save() -> Bool {
        let fresh = path + ".new"
        guard clear(fresh) else { return false }   // left by a kill in the middle of a save
        let fd = open(fresh, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let line = Array("lid-grace-1 \(clock()) \(binary)\n".utf8)
        let whole = write(fd, line, line.count) == line.count
        close(fd)
        // rename replaces a link itself, but not a folder: that is removed first when it is empty.
        if whole, rename(fresh, path) == 0 || (clear(path) && rename(fresh, path) == 0) { return true }
        let why = errno
        _ = clear(fresh)
        errno = why
        return false
    }

    /// remove(3): a link itself, never its target; a folder only when empty.
    private func clear(_ path: String) -> Bool { remove(path) == 0 || errno == ENOENT }

    /// Names the file at `path`. Taken once, at the start: an update can put another file there while this runs.
    /// An unreadable one always gives the same name, so its restarts still share one grace.
    public static func binaryName(at path: String) -> String {
        var st = stat()
        guard stat(path, &st) == 0 else { return "unknown" }
        return "\(st.st_dev).\(st.st_ino).\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
    }

    /// The running program's own file.
    public static func thisBinaryName() -> String {
        var buf = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(getpid(), &buf, UInt32(buf.count))
        guard n > 0 else { return "unknown" }
        return binaryName(at: String(decoding: buf[..<Int(n)], as: UTF8.self))
    }
}
