import Darwin
import Foundation
import ProcessHelperCore

// #3677: one run of Apple's /usr/sbin/purge, which needs root, after an administrator's yes. Nothing of a caller goes into it.

/// What it needs of the Mac. A test gives its own.
struct PurgeOutside: Sendable {
    /// No child: the errno. `ended`: once, with the status, when it was waited for.
    var spawn: @Sendable (_ ended: @escaping @Sendable (Int32) -> Void) -> (child: DiskTraceChild?, errno: Int32)
    var signal: @Sendable (_ pid: Int32, _ signal: Int32) -> Void

    static let path = "/usr/sbin/purge"
    static let live = PurgeOutside(spawn: { DiskTraceOutside.start(path, [], ended: $0) }, signal: { _ = kill($0, $1) })
    /// Starts nothing.
    static let none = PurgeOutside(spawn: { _ in (nil, ENOENT) }, signal: { _, _ in })
}

/// THE one of the whole helper. `run` comes back only when the child is gone and was waited for, so each signal is sent while the
/// number is still the child's.
final class PurgeRun: @unchecked Sendable {     // what changes only under the lock
    /// Nanoseconds: from one start to the next, the most a run may take, and from the first signal to the second.
    static let gap: UInt64 = 30_000_000_000, limit: UInt64 = 20_000_000_000, grace: UInt64 = 2_000_000_000
    /// Milliseconds.
    private static let turn: Int32 = 100

    private let outside: PurgeOutside, now: @Sendable () -> UInt64, log: @Sendable (HelperLogLine) -> Void
    private let lock = NSLock()
    private var startedAt: UInt64?, runs = false, isStopped = false

    init(_ outside: PurgeOutside, now: @escaping @Sendable () -> UInt64, log: @escaping @Sendable (HelperLogLine) -> Void) {
        (self.outside, self.now, self.log) = (outside, now, log)
    }

    var isRunning: Bool { lock.withLock { runs } }
    var isTooEarly: Bool {
        let time = now()
        return lock.withLock { isEarly(time) }
    }
    private func isEarly(_ time: UInt64) -> Bool { startedAt.map { Self.passed($0, time) < Self.gap } ?? false }
    private static func passed(_ from: UInt64, _ to: UInt64) -> UInt64 { to > from ? to - from : 0 }

    /// The helper ends: a run is ended now, and none begins.
    func stop() { lock.withLock { isStopped = true } }

    /// - Returns: for the log also why it could not be started, or 0.
    func run() -> (HelperResult, errno: Int32) {
        let time = now()
        let refused = lock.withLock { () -> HelperResult? in
            guard !isStopped else { return .notConnected }
            guard !isEarly(time), !runs else { return .tooEarly }
            (startedAt, runs) = (time, true)
            return nil
        }
        if let refused { return (refused, 0) }
        defer { lock.withLock { runs = false } }
        let told = Status()
        let (child, failure) = outside.spawn { told.set($0) }
        guard let child else { return (.failed, failure) }
        wait(child, since: time)
        child.close()
        guard let status = told.value else { return (.failed, 0) }
        log(.purgeEnded(status: status))
        return (status == 0 ? .done : .failed, 0)
    }

    private func wait(_ child: DiskTraceChild, since start: UInt64) {
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: 4_096, alignment: 16)
        defer { room.deallocate() }
        var askedToEndAt: UInt64?, isKilled = false
        while true {
            _ = child.read(room, Self.turn)     // what it says is not looked at, but a full pipe would hold it up
            if child.hasEnded() { return }
            let time = now()
            if let askedToEndAt {
                if !isKilled, Self.passed(askedToEndAt, time) >= Self.grace {
                    isKilled = true
                    outside.signal(child.pid, SIGKILL)
                }
            } else if lock.withLock({ isStopped }) || Self.passed(start, time) >= Self.limit {
                askedToEndAt = time
                outside.signal(child.pid, SIGINT)
            }
        }
    }

    private final class Status: @unchecked Sendable {
        private let lock = NSLock()
        private var status: Int32?
        func set(_ new: Int32) { lock.withLock { status = new } }
        var value: Int32? { lock.withLock { status } }
    }
}
