import Foundation

/// Why the file of old values could not be used: the step and the system's error number. No path and no byte of it.
public struct OldValueFault: Error, Equatable, Sendable {
    public enum Step: Sendable { case folder, create, write, read }
    public let step: Step
    public let code: Int32
}

/// The two system calls a test replaces. They answer as pwrite and pread do, -1 with errno set.
struct FileCalls: Sendable {
    var write: @Sendable (Int32, UnsafeRawPointer, Int, off_t) -> Int = { pwrite($0, $1, $2, $3) }
    var read: @Sendable (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) }
}

/// How many of something exist now, and the most there ever were.
final class LiveCount: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (live: 0, peak: 0)
    var live: Int { lock.withLock { counts.live } }
    var peak: Int { lock.withLock { counts.peak } }
    func add() { lock.withLock { counts.live += 1; counts.peak = max(counts.peak, counts.live) } }
    func drop() { lock.withLock { counts.live -= 1 } }
}

/// Copies of the target's memory, so secrets: a file for this person only whose name goes away right after opening. No
/// one can open it, no backup finds it, and the system frees it when this object goes or the program ends in any way.
final class OldValueFile: @unchecked Sendable {
    let descriptor: Int32
    private let calls: FileCalls
    private let live: LiveCount
    private let lock = NSLock()
    private var end: off_t = 0

    /// Makes the folder when it is missing. One that is a link, no folder, or another person's is refused.
    init(folder: URL, calls: FileCalls = FileCalls(), live: LiveCount = LiveCount()) throws(OldValueFault) {
        try Self.prepare(folder)
        let path = folder.appendingPathComponent("values-\(UUID().uuidString)").path
        let opened = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard opened >= 0 else { throw OldValueFault(step: .create, code: errno) }
        // Nothing is written yet. A file that keeps its name is not used.
        guard unlink(path) == 0 else {
            let code = errno
            close(opened)
            throw OldValueFault(step: .create, code: code)
        }
        descriptor = opened
        self.calls = calls
        self.live = live
        live.add()
    }

    deinit {
        close(descriptor)
        live.drop()
    }

    private static func prepare(_ folder: URL) throws(OldValueFault) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw OldValueFault(step: .folder, code: ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)
                .flatMap { Int32(exactly: $0.code) } ?? EIO)
        }
        var info = stat()
        guard lstat(folder.path, &info) == 0 else { throw OldValueFault(step: .folder, code: errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw OldValueFault(step: .folder, code: ENOTDIR) }
        guard info.st_uid == geteuid() else { throw OldValueFault(step: .folder, code: EPERM) }
        // A second lock only: a file without a name is in no backup anyway.
        var folder = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    /// Room for `count` bytes at the end, for one writer.
    func room(for count: Int) -> off_t {
        lock.withLock {
            defer { end += off_t(count) }
            return end
        }
    }

    func write(_ bytes: UnsafeRawBufferPointer, at offset: off_t) throws(OldValueFault) {
        var done = 0
        while done < bytes.count, let from = bytes.baseAddress {
            let count = calls.write(descriptor, from + done, bytes.count - done, offset + off_t(done))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw OldValueFault(step: .write, code: count < 0 ? errno : ENOSPC) }
            done += count
        }
    }

    func read(into bytes: UnsafeMutableRawBufferPointer, at offset: off_t) throws(OldValueFault) {
        var done = 0
        while done < bytes.count, let to = bytes.baseAddress {
            let count = calls.read(descriptor, to + done, bytes.count - done, offset + off_t(done))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw OldValueFault(step: .read, code: count < 0 ? errno : EIO) }
            done += count
        }
    }

    /// Bytes this person can still write to the disk of `folder`; 0 when the system does not say. A folder still to be
    /// made is asked for by the nearest one above it.
    static func freeSpace(of folder: URL) -> UInt64 {
        var info = statfs()
        var place = folder.standardizedFileURL
        while statfs(place.path, &info) != 0 {
            guard errno == ENOENT, place.path != "/" else { return 0 }
            place.deleteLastPathComponent()
        }
        let (bytes, over) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        return over ? .max : bytes
    }
}

/// Where the bytes of one piece lie in the file. Pages of only zeros are left out and take no room.
struct OldCopy: Sendable {
    /// Independent of the target's pages.
    static let page = 16_384

    let length: Int
    /// The parts that are in the file, one behind the other from `offset` on.
    let parts: [Range<Int>]
    /// Bytes in the file.
    let stored: Int
    var offset: off_t = 0

    init(of piece: UnsafeRawBufferPointer) {
        var parts: [Range<Int>] = []
        for start in stride(from: 0, to: piece.count, by: Self.page) {
            let page = start..<min(start + Self.page, piece.count)
            if Self.isZero(piece[page]) { continue }
            if let last = parts.last, last.upperBound == start {
                parts[parts.count - 1] = last.lowerBound..<page.upperBound
            } else {
                parts.append(page)
            }
        }
        length = piece.count
        self.parts = parts
        stored = parts.reduce(0) { $0 + $1.count }
    }

    /// Stops at the first byte that is not 0: each byte is compared with the one before it.
    private static func isZero(_ bytes: Slice<UnsafeRawBufferPointer>) -> Bool {
        let bytes = UnsafeRawBufferPointer(rebasing: bytes)
        guard let start = bytes.baseAddress else { return true }
        return bytes[0] == 0 && memcmp(start, start + 1, bytes.count - 1) == 0
    }

    func write(_ piece: UnsafeRawBufferPointer, to file: OldValueFile) throws(OldValueFault) {
        var at = offset
        for part in parts {
            try file.write(UnsafeRawBufferPointer(rebasing: piece[part]), at: at)
            at += off_t(part.count)
        }
    }

    /// The bytes of `range` of the piece. `file` may be nil when nothing is stored.
    func load(_ range: Range<Int>, from file: OldValueFile?,
              into bytes: UnsafeMutableRawBufferPointer) throws(OldValueFault) {
        memset(bytes.baseAddress!, 0, range.count)
        var at = offset
        for part in parts {
            let wanted = part.clamped(to: range)
            if !wanted.isEmpty {
                guard let file else { throw OldValueFault(step: .read, code: EBADF) }
                let to = wanted.lowerBound - range.lowerBound
                try file.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[to..<to + wanted.count]),
                              at: at + off_t(wanted.lowerBound - part.lowerBound))
            }
            at += off_t(part.count)
        }
    }
}
