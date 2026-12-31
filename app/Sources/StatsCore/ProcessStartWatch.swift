// #3168: tells when a program of this user starts, or replaces itself (exec), without asking again and again. One kqueue
// holds an entry for each process of the user and for launchd. A fork names no child, so it is only a sign to list the
// user's process numbers and look at those that are new. Nothing starts: nothing runs. Much starts: one round a second.

import Darwin
import Foundation

/// What the kernel says of one process; several of a kind before a look are one.
package struct ProcessStartEvent: Sendable, Equatable {
    package let pid: Int32
    package var hasForked = false, isReplaced = false, hasEnded = false
    /// #3430: of an end, as wait(2) has it. nil: the kernel did not tell.
    package var status: Int32?

    package init(_ pid: Int32, hasForked: Bool = false, isReplaced: Bool = false, hasEnded: Bool = false, status: Int32? = nil) {
        (self.pid, self.hasForked, self.isReplaced, self.hasEnded, self.status) = (pid, hasForked, isReplaced, hasEnded, status)
    }
}

/// Says that events wait. Any thread.
package protocol ProcessStartSource: Sendable {
    /// Says nothing until `go`; the events stay in the kernel.
    func hold()
    func go()
    /// For good, held or not. The kqueue is closed afterwards, on the source's queue.
    func cancel()
}

/// All that the watch asks of macOS.
package struct ProcessStartCalls: Sendable {
    package var open: @Sendable () -> Result<Int32, POSIXError>
    package var listen: @Sendable (_ kqueue: Int32, _ on: DispatchQueue, _ ready: @escaping @Sendable () -> Void,
                                   _ close: @escaping @Sendable () -> Void) -> any ProcessStartSource
    package var close: @Sendable (_ kqueue: Int32) -> Void
    /// false: it has ended, or may not be watched.
    package var attach: @Sendable (_ kqueue: Int32, _ pid: Int32, _ onlyForks: Bool) -> Bool
    /// All that wait, and none of them again.
    package var events: @Sendable (_ kqueue: Int32) -> [ProcessStartEvent]
    /// The numbers of this user's processes.
    package var list: @Sendable () -> [Int32]?
    /// Nanoseconds, standing still while the Mac sleeps.
    package var now: @Sendable () -> UInt64
    package var after: @Sendable (_ nanoseconds: UInt64, _ on: DispatchQueue, _ work: @escaping @Sendable () -> Void) -> Void

    package init(open: @escaping @Sendable () -> Result<Int32, POSIXError>,
                 listen: @escaping @Sendable (Int32, DispatchQueue, @escaping @Sendable () -> Void, @escaping @Sendable () -> Void) -> any ProcessStartSource,
                 close: @escaping @Sendable (Int32) -> Void,
                 attach: @escaping @Sendable (Int32, Int32, Bool) -> Bool,
                 events: @escaping @Sendable (Int32) -> [ProcessStartEvent],
                 list: @escaping @Sendable () -> [Int32]?,
                 now: @escaping @Sendable () -> UInt64,
                 after: @escaping @Sendable (UInt64, DispatchQueue, @escaping @Sendable () -> Void) -> Void) {
        (self.open, self.listen, self.close, self.attach) = (open, listen, close, attach)
        (self.events, self.list, self.now, self.after) = (events, list, now, after)
    }

    package static let live = ProcessStartCalls(
        open: {
            let queue = Darwin.kqueue()
            return queue >= 0 ? .success(queue) : .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EMFILE))
        },
        listen: { LiveStartSource($0, $1, $2, $3) },
        close: { _ = Darwin.close($0) },
        attach: { queue, pid, onlyForks in
            guard let ident = UInt(exactly: pid) else { return false }
            let notes = onlyForks ? UInt32(NOTE_FORK) : UInt32(NOTE_FORK) | UInt32(NOTE_EXEC) | UInt32(NOTE_EXIT)
            func add(_ notes: UInt32) -> Bool {
                var entry = Darwin.kevent(ident: ident, filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_CLEAR), fflags: notes, data: 0, udata: nil)
                return kevent(queue, &entry, 1, nil, 0, nil) == 0
            }
            // #3430: how it ended comes with the end, for each program that this user may signal. Refused, it is watched without.
            return !onlyForks && add(notes | UInt32(NOTE_EXITSTATUS)) || add(notes)
        },
        events: liveEvents, list: { liveList(PROC_UID_ONLY, geteuid()) },
        now: { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
        after: { wait, queue, work in queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: wait)), execute: work) })

    @Sendable private static func liveEvents(_ queue: Int32) -> [ProcessStartEvent] {
        let most = 256
        var room = Array(repeating: Darwin.kevent(), count: most), none = timespec(), all: [ProcessStartEvent] = []
        while true {
            let count = Int(kevent(queue, nil, 0, &room, Int32(most), &none))
            guard count > 0 else { return all }
            for one in room.prefix(count) {
                guard let pid = Int32(exactly: one.ident) else { continue }
                all.append(.init(pid, hasForked: one.fflags & UInt32(NOTE_FORK) != 0, isReplaced: one.fflags & UInt32(NOTE_EXEC) != 0,
                                 hasEnded: one.fflags & UInt32(NOTE_EXIT) != 0,
                                 status: one.fflags & UInt32(NOTE_EXITSTATUS) != 0 ? Int32(truncatingIfNeeded: one.data) : nil))
            }
            if count < most { return all }
        }
    }

    /// `kind` and `of` as proc_listpids has them.
    package static func liveList(_ kind: Int32, _ of: UInt32) -> [Int32]? {
        let stride = MemoryLayout<Int32>.stride
        var room = 2_048
        while room <= 1 << 17 {
            var pids = [Int32](repeating: 0, count: room)
            let count = Int(proc_listpids(UInt32(kind), of, &pids, Int32(room * stride))) / stride
            guard count > 0 else { return nil }
            if count < room { return pids.prefix(count).filter { $0 > 0 } }
            room *= 4               // full: there may be more
        }
        return nil
    }
}

/// A read source on a kqueue. A held source must not be let go, so `cancel` lets it run once more.
private final class LiveStartSource: ProcessStartSource, @unchecked Sendable {
    private let source: any DispatchSourceRead
    private let lock = NSLock()
    private var isHeld = false, isCancelled = false

    init(_ kqueue: Int32, _ queue: DispatchQueue, _ ready: @escaping @Sendable () -> Void, _ close: @escaping @Sendable () -> Void) {
        source = DispatchSource.makeReadSource(fileDescriptor: kqueue, queue: queue)
        source.setEventHandler(handler: ready)
        source.setCancelHandler(handler: close)
        source.resume()
    }
    func hold() {
        lock.withLock {
            guard !isHeld, !isCancelled else { return }
            isHeld = true
            source.suspend()
        }
    }
    func go() { lock.withLock { letGo() } }
    func cancel() {
        lock.withLock {
            guard !isCancelled else { return }
            isCancelled = true
            source.cancel()
            letGo()
        }
    }
    private func letGo() {
        guard isHeld else { return }
        isHeld = false
        source.resume()
    }
}

/// #3430: what the log hears besides `found`, all on the queue of the watch.
package struct ProcessStartEars: Sendable {
    /// It runs another program now. Then `found` is not told.
    package var replaced: @Sendable (Int32) -> Void
    /// `wasReplaced`: since the last round it became another program too.
    package var ended: @Sendable (_ pid: Int32, _ status: Int32?, _ wasReplaced: Bool) -> Void
    /// The round has told all.
    package var over: @Sendable () -> Void
}

/// Started once and stopped once. It knows no rules: `found` gets the number of each process that is there at the start, is
/// new, or runs another program now, on `queue`. Its path is read after that, so an exec in between is not missed: the
/// process is watched already.
package final class ProcessStartWatch: @unchecked Sendable {
    /// Between two rounds, in nanoseconds.
    package static let span: UInt64 = 1_000_000_000
    /// Lists in one round. Where programs start faster than they are listed, the next round has the rest.
    package static let mostLists = 10

    private let calls: ProcessStartCalls, queue: DispatchQueue
    private let found: @Sendable (Int32) -> Void, ears: ProcessStartEars?
    private let lock = NSLock()
    private var source: (any ProcessStartSource)?, isStopped = false        // under `lock`
    private var kqueue: Int32 = -1                                          // written once, before the first round
    // On `queue` only.
    private var watched = Set<Int32>(), last: UInt64?, isPlanned = true, hasFailed = false

    package init(_ calls: ProcessStartCalls, on queue: DispatchQueue, ears: ProcessStartEars? = nil, found: @escaping @Sendable (Int32) -> Void) {
        (self.calls, self.queue, self.ears, self.found) = (calls, queue, ears, found)
    }
    deinit { stop() }

    /// nil: it watches, else macOS's reason why not.
    package func start(after wait: UInt64 = 0) -> String? {
        switch calls.open() {
        case .failure(let error): return String(cString: strerror(error.code.rawValue))
        case .success(let new): kqueue = new
        }
        let close = calls.close, number = kqueue
        let source = calls.listen(number, queue, { [weak self] in self?.ready() }, { close(number) })
        lock.withLock { self.source = source }
        plan(wait, lists: true)
        return nil
    }

    /// Any thread. A round that runs ends at its next process.
    package func stop() {
        let source = lock.withLock {
            isStopped = true
            defer { self.source = nil }
            return self.source
        }
        source?.cancel()
    }

    private var isOver: Bool { lock.withLock { isStopped } }

    private func plan(_ wait: UInt64, lists: Bool) {
        let round: @Sendable () -> Void = { [weak self] in self?.round(lists: lists) }
        if wait == 0 { queue.async(execute: round) } else { calls.after(wait, queue, round) }
    }

    /// The first events after a quiet time are answered at once, later ones a second after the last round.
    private func ready() {
        guard !isOver else { return }
        lock.withLock { source }?.hold()
        if isPlanned { return }
        let now = calls.now(), since = last.map { now >= $0 ? now - $0 : 0 } ?? Self.span
        if since >= Self.span { return round(lists: false) }
        isPlanned = true
        plan(Self.span - since, lists: false)
    }

    private func round(lists: Bool) {
        isPlanned = false
        guard !isOver else { return }
        var needsList = lists, replaced = Set<Int32>(), again = false
        func read() {
            for event in calls.events(kqueue) {
                if event.hasForked { needsList = true }
                if event.isReplaced { replaced.insert(event.pid) }
                if event.hasEnded {
                    let wasWatched = watched.remove(event.pid) != nil, wasReplaced = replaced.remove(event.pid) != nil
                    if wasWatched { ears?.ended(event.pid, event.status, wasReplaced) }
                }
            }
        }
        read()
        if needsList {
            // For what launchd starts. It is not this user's, so it is in no list.
            if !watched.contains(1), calls.attach(kqueue, 1, true) { watched.insert(1) }
            for _ in 0..<Self.mostLists {
                guard let list = calls.list() else {
                    again = again || !hasFailed          // once more, not for ever
                    hasFailed = true
                    break
                }
                hasFailed = false
                read()                          // a number in the list may be a new process with the number of an ended one
                var new: [Int32] = []
                for pid in list where pid > 1 && pid != getpid() && !watched.contains(pid) {
                    if isOver { return }
                    guard calls.attach(kqueue, pid, false) else { continue }
                    watched.insert(pid)
                    new.append(pid)
                }
                for pid in new {
                    if isOver { return }
                    found(pid)
                }
                if new.isEmpty { break }
                again = true                    // a process nobody watches (login, of root) may have started one just now
            }
        }
        for pid in replaced {
            if isOver { return }
            if let ears { ears.replaced(pid) } else { found(pid) }
        }
        ears?.over()
        last = calls.now()
        if again {
            isPlanned = true
            plan(Self.span, lists: true)
        }
        lock.withLock { source }?.go()
    }
}

/// #3168: one process of the full table, for a rule that is changed.
package struct ProcessStanding: Sendable, Equatable {
    package let pid: Int32, start: UInt64, parent: Int32, user: UInt32

    package init(pid: Int32, start: UInt64, parent: Int32, user: UInt32) {
        (self.pid, self.start, self.parent, self.user) = (pid, start, parent, user)
    }

    /// Every process now. nil: it could not be read.
    @Sendable package static func table() -> [ProcessStanding]? {
        ProcessSource.liveList()?.compactMap { one in
            one.id.startedMicroseconds.map { ProcessStanding(pid: one.id.pid, start: $0, parent: one.parentPID, user: one.userID) }
        }
    }
    @Sendable package static func path(_ pid: Int32) -> String? { ProcessSource.livePath(pid) }
    /// All of them, or nil: refused, or cut by the kernel.
    @Sendable package static func arguments(_ pid: Int32) -> [String]? {
        ProcessDetailSource.liveArguments(pid).flatMap { $0.isCut ? nil : $0.list }
    }
}
