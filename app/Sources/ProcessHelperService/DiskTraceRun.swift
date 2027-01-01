import Darwin
import Foundation
import ProcessHelperCore

// #3666: one run of Apple's /usr/bin/fs_usage for the app's tab Disk. macOS has ONE such trace for all programs, and
// while it is taken and its text is not read, the whole Mac waits for it: so the text is read always, kept up to a cap, and the
// run ends by itself when nobody asks. Its lines are not to be trusted, and nothing here looks into them: they are cut at their
// ends and counted, that is all.

/// Whose the kernel's trace is.
enum DiskTraceOwner: Sendable, Equatable {
    case nobody
    /// Apple's own recorder in the background, which takes it back when another one ends. That macOS hands it over was never tried.
    case background(Int32)
    case other(Int32)
    /// It died without giving the trace back: macOS names it until the next one takes the trace, and refuses that one nothing.
    case gone(Int32)
    case unknown(errno: Int32)

    init(owning: Int32, background: Int32, look: (_ pid: Int32) -> ProcessRef.Look) {
        self = owning == 0 ? .nobody : owning > 0 && owning == background ? .background(owning)
            : owning > 0 && look(owning) == .none ? .gone(owning) : .other(owning)
    }
    var pid: Int32? {
        switch self {
        case .background(let pid), .other(let pid), .gone(let pid): pid
        case .nobody, .unknown: nil
        }
    }
}

/// A program this one started. `hasEnded` is the one that waits for it, so until it says yes the number is no other program's.
struct DiskTraceChild: Sendable {
    let pid: Int32
    /// Waits for so many milliseconds at most. 0: nothing yet; below 0: nothing more will come.
    var read: @Sendable (_ room: UnsafeMutableRawBufferPointer, _ wait: Int32) -> Int
    var hasEnded: @Sendable () -> Bool
    var close: @Sendable () -> Void
}

/// What a run needs of the Mac. A test gives its own.
struct DiskTraceOutside: Sendable {
    /// No child: the errno.
    var spawn: @Sendable () -> (child: DiskTraceChild?, errno: Int32)
    var owner: @Sendable () -> DiskTraceOwner
    var signal: @Sendable (_ pid: Int32, _ signal: Int32) -> Void

    static let path = "/usr/bin/fs_usage", arguments = ["-e", "-w", "-f", "diskio"]
    static let live = DiskTraceOutside(spawn: { start(path, arguments) }, owner: liveOwner, signal: { _ = kill($0, $1) })
    /// Starts nothing.
    static let none = DiskTraceOutside(spawn: { (nil, ENOENT) }, owner: { .unknown(errno: ENOENT) }, signal: { _, _ in })

    /// Two numbers that macOS tells everybody. It takes nothing.
    @Sendable private static func liveOwner() -> DiskTraceOwner {
        func number(_ name: String) -> Int32? {
            var value: Int32 = 0, size = MemoryLayout<Int32>.size
            return sysctlbyname(name, &value, &size, nil, 0) == 0 && size == MemoryLayout<Int32>.size ? value : nil
        }
        guard let owning = number("ktrace.owning_pid"), let background = number("ktrace.background_pid") else { return .unknown(errno: errno) }
        return DiskTraceOwner(owning: owning, background: background, look: ProcessRef.live)
    }

    /// No shell, no environment, no file but its own pipe, and every signal as macOS has it: one that outlives this program ends at
    /// its next line. #3677: also for PurgeRun. `ended`: once, with the status, when it was waited for.
    static func start(_ path: String, _ arguments: [String], ended told: @escaping @Sendable (Int32) -> Void = { _ in }) -> (child: DiskTraceChild?, errno: Int32) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return (nil, errno) }
        let (out, into) = (ends[0], ends[1])
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        var files: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&files)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&files)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&files, into, 1)
        posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0)
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        for fixed in [SIGKILL, SIGSTOP] { sigdelset(&all, fixed) }
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        var words: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil], nothing: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { for word in words { free(word) } }
        var pid: pid_t = 0
        let failure = posix_spawn(&pid, path, &files, &attributes, &words, &nothing)
        close(into)
        guard failure == 0, pid > 1 else {
            close(out)
            return (nil, failure)
        }
        let child = pid
        return (DiskTraceChild(pid: child, read: { read(out, $0, $1) }, hasEnded: {
            var status: Int32 = 0
            let ended = waitpid(child, &status, WNOHANG)
            if ended == child { told(status) }
            return ended == child || ended == -1 && errno == ECHILD
        }, close: { _ = close(out) }), 0)
    }

    private static func read(_ file: Int32, _ room: UnsafeMutableRawBufferPointer, _ wait: Int32) -> Int {
        var ready = pollfd(fd: file, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, wait) > 0 else { return 0 }
        let count = Darwin.read(file, room.baseAddress, room.count)
        guard count <= 0 else { return count }
        if count < 0, errno == EINTR { return 0 }
        usleep(UInt32(min(max(wait, 0), 20)) * 1_000)        // it is closed: this comes back at once from now on
        return -1
    }
}

/// The text that waits for a question: whole lines only, up to the caps. What does not fit is counted.
struct DiskTraceText {
    private var held: [UInt8] = [], part: [UInt8] = []
    /// Of a line that is too long the rest is passed over.
    private var isSkipping = false
    private var lost: UInt64 = 0
    /// Of the whole run, for the log.
    private(set) var lines: UInt64 = 0, bytes: UInt64 = 0, allLost: UInt64 = 0
    var size: Int { held.count + part.count }

    mutating func add(_ text: UnsafeRawBufferPointer) {
        guard let base = text.baseAddress else { return }
        bytes += UInt64(text.count)
        var at = 0
        while at < text.count {
            let end = memchr(base + at, 10, text.count - at).map { UnsafeRawPointer($0) - base }, piece = text[at..<(end ?? text.count)]
            at = (end ?? text.count) + 1
            if isSkipping {
                isSkipping = end == nil
            } else if part.count + piece.count > DiskTraceAnswer.longest {
                lose()
                isSkipping = end == nil
            } else if end == nil {
                part.append(contentsOf: piece)
            } else if held.count + part.count + piece.count + 1 > DiskTraceAnswer.most {
                lose()
            } else {
                held += part
                held.append(contentsOf: piece)
                held.append(10)
                part.removeAll(keepingCapacity: true)
                lines += 1
            }
        }
    }

    private mutating func lose() {
        part = []
        lost += 1
        allLost += 1
    }

    /// Nothing more comes: half a line is none.
    mutating func finish() { if !part.isEmpty { lose() } }

    mutating func take() -> (text: [UInt8], lost: UInt64) {
        defer { (held, lost) = ([], 0) }
        return (held, lost)
    }
    mutating func forget() { (held, part, lost) = ([], [], 0) }
}

/// THE one run of the whole helper. Each call comes back at once; the child has a thread of its own, which alone reads, signals and waits
/// for it. So a child that hangs holds nobody up, and no signal goes to a number that is another program's by now.
final class DiskTrace: @unchecked Sendable {
    /// Nanoseconds. Without a question for so long it ends; after the first signal the second; then nobody waits for its end any more.
    static let silence: UInt64 = 15_000_000_000, grace: UInt64 = 2_000_000_000, patience: UInt64 = 5_000_000_000
    private static let beat: UInt64 = 1_000_000_000
    /// Milliseconds.
    private static let turn: Int32 = 200

    /// Everything only under the lock.
    private final class Run: @unchecked Sendable {
        let id: UInt64, user: uid_t
        var askedAt: UInt64, endsAt: UInt64 = 0
        /// Set: it has to end, or has.
        var why: DiskTraceWhy?
        /// The child is gone and was waited for.
        var isOver = false
        /// Nobody is to be told how it ended.
        var isForgotten = false
        var text = DiskTraceText()
        init(_ id: UInt64, _ user: uid_t, _ now: UInt64) { (self.id, self.user, askedAt) = (id, user, now) }
    }

    private let outside: DiskTraceOutside, now: @Sendable () -> UInt64, log: @Sendable (HelperLogLine) -> Void
    private let lock = NSLock()
    private var run: Run?

    init(_ outside: DiskTraceOutside, now: @escaping @Sendable () -> UInt64, log: @escaping @Sendable (HelperLogLine) -> Void) {
        (self.outside, self.now, self.log) = (outside, now, log)
    }

    /// Whose run there is; nil: no child.
    var user: uid_t? { lock.withLock { run.flatMap { $0.isOver ? nil : $0.user } } }

    /// Starts a run when there is none, and gives what has gathered. `beat`: from another thread, about once a second while the child
    /// lives, and when it is gone.
    func ask(_ id: UInt64, user: uid_t, beat: @escaping @Sendable () -> Void) -> HelperReading {
        let time = now()
        let (answer, new) = lock.withLock { () -> (HelperReading?, Run?) in
            if let run, !run.isOver {
                if run.why == nil, run.id == id {
                    run.askedAt = time
                    return (Self.given(nil, &run.text), nil)
                }
                // The old one is ending: the next question will start the new one.
                let isSoon = run.why != nil && Self.passed(run.endsAt, time) < Self.patience
                return (isSoon ? Self.nothing : HelperReading(result: .busy), nil)
            }
            if let run, run.id == id {
                self.run = nil
                return (Self.given(run.why, &run.text), nil)
            }
            let new = Run(id, user, time)
            run = new
            return (nil, new)
        }
        guard let new else { return answer ?? Self.nothing }
        return start(new, beat)
    }

    /// `id` nil: whoever's it is. Comes back at once; the thread of the child does it.
    func end(_ id: UInt64?, _ why: DiskTraceWhy) {
        let time = now()
        lock.withLock {
            guard let run, id == nil || run.id == id else { return }
            guard !run.isOver else { return self.run = nil }
            if run.why == nil { (run.why, run.endsAt) = (why, time) }
            run.isForgotten = true
            run.text.forget()
        }
    }

    private static let nothing = HelperReading(result: .done, data: DiskTraceAnswer.data(end: nil, lost: 0, text: []))
    private static func given(_ why: DiskTraceWhy?, _ text: inout DiskTraceText) -> HelperReading {
        let (lines, lost) = text.take()
        return HelperReading(result: .done, data: DiskTraceAnswer.data(end: why, lost: lost, text: lines))
    }
    private static func passed(_ from: UInt64, _ to: UInt64) -> UInt64 { to > from ? to - from : 0 }

    /// Only when nobody has the trace, or one that is gone, or the one in the background. An `end` meanwhile counts as soon as there is a child.
    private func start(_ new: Run, _ beat: @escaping @Sendable () -> Void) -> HelperReading {
        func not(_ reading: HelperReading) -> HelperReading {
            lock.withLock { run = nil }
            return reading
        }
        switch outside.owner() {
        case .nobody, .gone, .background: break
        case .other: return not(HelperReading(result: .busy))
        case .unknown(let why): return not(HelperReading(result: .unreadable, errno: why))
        }
        let (child, failure) = outside.spawn()
        guard let child else { return not(HelperReading(result: .unreadable, errno: failure)) }
        log(.diskStarted(user: new.user))
        Thread.detachNewThread { [self] in work(new, child, beat) }
        return Self.nothing
    }

    /// From the start of the child to its end, on its own thread.
    private func work(_ run: Run, _ child: DiskTraceChild, _ beat: @Sendable () -> Void) {
        let room = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 << 10, alignment: 16)
        defer { room.deallocate() }
        func take(_ count: Int) {
            guard count > 0 else { return }
            lock.withLock { if run.why == nil { run.text.add(UnsafeRawBufferPointer(rebasing: room[..<min(count, room.count)])) } }
        }
        var beatAt = now(), askedToEndAt: UInt64?, isKilled = false
        while true {
            let count = child.read(room, Self.turn)
            take(count)             // also when it has to end: it could stand still in a full pipe
            if child.hasEnded() { break }
            let time = now()
            let hasToEnd = lock.withLock { () -> Bool in
                if run.why == nil, count < 0 || Self.passed(run.askedAt, time) >= Self.silence { (run.why, run.endsAt) = (count < 0 ? .ended : .silent, time) }
                return run.why != nil
            }
            if hasToEnd {
                if let askedToEndAt {
                    if !isKilled, Self.passed(askedToEndAt, time) >= Self.grace {
                        isKilled = true
                        outside.signal(child.pid, SIGKILL)
                    }
                } else {
                    askedToEndAt = time
                    outside.signal(child.pid, SIGINT)
                }
            }
            if Self.passed(beatAt, time) >= Self.beat {
                beatAt = time
                beat()
            }
        }
        // It is gone, and waited for: from here on its number is anybody's. What is left in the pipe is less than one room.
        for _ in 0..<4 {
            let count = child.read(room, 0)
            guard count > 0 else { break }
            take(count)
        }
        child.close()
        let owner = outside.owner(), isHeld = owner.pid == child.pid
        let line = lock.withLock { () -> HelperLogLine in
            var why = run.why ?? .ended
            if why == .ended, case .other = owner, !isHeld { why = .busy }
            run.text.finish()
            (run.why, run.isOver) = (why, true)
            if run.isForgotten, self.run === run { self.run = nil }
            return .diskEnded(why, lines: run.text.lines, bytes: run.text.bytes, lost: run.text.allLost, isHeld: isHeld)
        }
        log(line)
        beat()
    }
}
