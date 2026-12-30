import Darwin
import Foundation

/// #3320: the bytes of one 0x30 with "stdin":N, from its 0x38 frames to its dch's stdin (dch serve's ctl_take, ctl_feed
/// and ctl_in_end, serve.c:1690-1780@v1.310.0). They live in memory only: what dch has not taken yet waits here, and past
/// `room` the connection stops reading its socket (`whenRoom`), so the app never holds a whole 32 MiB file. No write
/// blocks: the pipe is non-blocking, and a full one is fed on from a dispatch source.
final class DchCtlInput: @unchecked Sendable {
    /// sec-1: past this many waiting bytes the socket is not read.
    static let room = 1 << 20

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "io.prosper.dch.ctl-input", qos: .userInitiated)
    private var need: Int                 // the client still owes
    private var held: [UInt8] = []        // here, not taken yet: from `off` on
    private var off = 0
    private var fd: Int32 = -1            // the pipe's write end; -1: not there yet, or closed
    private var source: DispatchSourceWrite?
    private var armed = false             // `source` is resumed
    private var over = false
    private var movedAt: TimeInterval = 0 // when bytes last came or went (serve's in_at)
    private var onRoom: (@Sendable () -> Void)?

    private let stall: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private let after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    init(count: Int, stall: TimeInterval = 30, now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         after: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = DchCtl.after) {
        need = count
        self.stall = stall
        self.now = now
        self.after = after
    }

    deinit { shut() }   // a suspended source must not be released

    /// Bytes of the N are still to come.
    var due: Bool { lock.withLock { !over && need > 0 } }
    /// dch's pipe took all N.
    var complete: Bool { lock.withLock { need == 0 && held.count == off } }
    /// Held here now.
    var waiting: Int { lock.withLock { held.count - off } }

    /// A 0x38's bytes. False: more than were due, and none of them is taken.
    func take(_ bytes: Data) -> Bool {
        lock.withLock {
            guard !over else { return true }   // dropped
            guard bytes.count <= need else { return false }
            if held.count == off { movedAt = now() }   // while dch has bytes to take, only its taking them is progress
            if off > 0, off >= held.count - off { held.removeSubrange(..<off); off = 0 }
            held.append(contentsOf: bytes)
            need -= bytes.count
            feed()
            return true
        }
    }

    /// dch runs: `fd`, its stdin's write end (non-blocking, no SIGPIPE), is this object's from here on. `stalled`: 30 s
    /// (CTL_IN_MS) without progress while bytes are due or wait.
    func attach(_ fd: Int32, stalled: @escaping @Sendable () -> Void) {
        let runs = lock.withLock {
            guard !over else { Darwin.close(fd); return false }   // cut meanwhile
            self.fd = fd
            movedAt = now()
            feed()
            return true
        }
        if runs { watch(stall, stalled) }
        roomNow()
    }

    private func watch(_ delay: TimeInterval, _ stalled: @escaping @Sendable () -> Void) {
        after(delay) { [weak self] in self?.tick(stalled) }
    }

    private func tick(_ stalled: @escaping @Sendable () -> Void) {
        let quiet: TimeInterval? = lock.withLock { over || need == 0 && held.count == off ? nil : now() - movedAt }
        guard let quiet else { return }
        if quiet >= stall { stalled() } else { watch(stall - quiet, stalled) }
    }

    /// The end of it, whatever is missing: the pipe closed, what waits dropped, later bytes too.
    func end() {
        lock.withLock {
            over = true
            shut()
            held = []
            off = 0
        }
        roomNow()
    }

    /// Runs `go` once, now or as soon as at most `room` bytes wait here.
    func whenRoom(_ go: @escaping @Sendable () -> Void) {
        lock.withLock { onRoom = go }
        roomNow()
    }

    private func roomNow() {
        let go: (@Sendable () -> Void)? = lock.withLock {
            guard over || held.count - off <= Self.room else { return nil }
            defer { onRoom = nil }
            return onRoom
        }
        go?()
    }

    /// Under `lock`: what waits, into the pipe as far as it takes it now; closed after the last of the N. A dch that closed
    /// its stdin leaves the rest waiting: its exit 0 is then no "ok", and it stalls as one that takes nothing.
    private func feed() {
        while fd >= 0, held.count > off {
            let n = held.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, $0.count - off) }
            if n > 0 {
                off += n
                movedAt = now()
                if off == held.count { held.removeAll(keepingCapacity: true); off = 0 }
            } else if n < 0, errno == EINTR {
                continue
            } else if n < 0, errno == EAGAIN {
                return arm()
            } else {
                shut()
            }
        }
        if fd >= 0, need == 0 { shut() } else { disarm() }
    }

    private func arm() {
        if source == nil {
            let raw = fd, s = DispatchSource.makeWriteSource(fileDescriptor: raw, queue: queue)
            s.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.feed() }
                self.roomNow()
            }
            s.setCancelHandler { Darwin.close(raw) }
            source = s
        }
        if !armed { armed = true; source?.resume() }
    }

    private func disarm() {
        if armed { armed = false; source?.suspend() }
    }

    /// Under `lock` (or in deinit): closes the pipe once. A source closes it in its cancel handler, never while it watches it.
    private func shut() {
        guard fd >= 0 else { return }
        defer { fd = -1 }
        guard let s = source else { Darwin.close(fd); return }
        s.cancel()
        if !armed { s.resume() }   // a suspended one never runs its cancel handler
        (source, armed) = (nil, false)
    }
}

/// #3320: at most one --put-file per device (its address, as DchFollows) at a time. Prosper has no limit on connections, per
/// peer or in all, and every one of them could hold DchCtlInput.room and a child.
final class DchPuts: @unchecked Sendable {
    static let shared = DchPuts()
    static let busy = DchFrame.encode(DchFrame.error, Array(#"{"code":"busy","message":"a --put-file from this device is already running"}"#.utf8))
    private let lock = NSLock()
    private var devices: [String: Int] = [:]
    private var last = 0

    /// The slot, for `leave`; nil: taken.
    func enter(_ device: String) -> Int? {
        lock.withLock {
            guard devices[device] == nil else { return nil }
            last += 1
            devices[device] = last
            return last
        }
    }

    /// Frees `slot`; a second call never frees the next one's.
    func leave(_ device: String, _ slot: Int) { lock.withLock { if devices[device] == slot { devices[device] = nil } } }
}
