// #3162: what a program waits for, in words, from the calls of a sample report. A report shows where a thread stands. It does not
// show who holds a lock, which file or server it is, or that the program is paused: nothing here says more than that.

import Foundation

public enum StuckReason: Int, Sendable, Hashable, CaseIterable {
    case busy, lock, signal, connection, disk
    /// The end of another program, or an answer from one.
    case programEnd, answer
    case sleep, idle
    /// A plain read or write, or a wait until one is possible: of a file, a pipe or a connection.
    case fileOrPipe
    case unknown

    /// After "It ", "Mostly it ".
    var phrase: String {
        switch self {
        case .busy: "is busy with work of its own"
        case .lock: "waits for a lock: something that only one part of a program may use at a time"
        case .signal: "waits for a signal from another part of the program"
        case .connection: "waits for a connection, to the network or to another program"
        case .disk: "waits for a disk"
        case .programEnd: "waits for another program to end"
        case .answer: "waits for an answer from another program or from macOS"
        case .sleep: "sleeps until a set time has passed"
        case .idle: "waits for something to do"
        case .fileOrPipe: "waits to read or write: a file, a pipe or a connection"
        case .unknown: "waits for something that the report does not show"
        }
    }

    /// Of one thread, for a list.
    public var title: String {
        switch self {
        case .busy: "Busy"
        case .lock: "Waits for a lock"
        case .signal: "Waits for a signal from another thread"
        case .connection: "Waits for a connection"
        case .disk: "Waits for a disk"
        case .programEnd: "Waits for another program to end"
        case .answer: "Waits for an answer from another program or macOS"
        case .sleep: "Sleeps"
        case .idle: "Has nothing to do"
        case .fileOrPipe: "Waits to read or write a file, a pipe or a connection"
        case .unknown: "Not known"
        }
    }
}

/// What a report says of a program and of each of its threads.
public struct StuckExplanation: Sendable, Equatable {
    public struct Share: Sendable, Equatable {
        public var reason: StuckReason, samples: Int
    }
    public struct Thread: Sendable, Equatable {
        /// The largest first. Empty: the report has no calls of it.
        public var shares: [Share]
        /// Places in the thread's `calls`, the last function first.
        public var path: [Int]
        /// Where the program's own part of the thread begins; what other systems call its start address.
        public var start: Int?
        /// The program's own function that waits, or works, for the largest reason.
        public var place: Int?

        public var reason: StuckReason { shares.first?.reason ?? .unknown }
        /// Of the largest reason, 0 to 1.
        public var part: Double {
            let all = shares.reduce(0) { $0 + $1.samples }
            return all > 0 ? Double(shares[0].samples) / Double(all) : 0
        }
    }

    /// For the program: one sentence, or two. It names no function.
    public var sentence: String
    /// In the order of the report's.
    public var threads: [Thread]
    /// The main thread's `place`: a detail beside the sentence.
    public var place: SampleReport.Call?

    /// `state` is the one of the process table: a paused program looks like any other in a report.
    public init(_ report: SampleReport, state: ProcessState = .unknown, locale: Locale = .current) {
        let owner = report.owner
        let found = report.threads.map { Thread($0, of: owner) }
        threads = found
        let main = report.threads.firstIndex(where: \.isMain)
        place = main.flatMap { thread in found[thread].place.map { report.threads[thread].calls[$0] } }
        sentence = if state == .stopped {
            "It is paused: it does nothing until it is resumed."
        } else if let main, !found[main].shares.isEmpty {
            Self.words(found[main], others: found.indices.filter { $0 != main }.map { found[$0].reason }, locale)
        } else {
            "It is not known what it waits for: the report does not show its main thread."
        }
    }

    private static func words(_ main: Thread, others: [StuckReason], _ locale: Locale) -> String {
        let often = main.part >= 0.7 ? "" : main.part >= 0.5 ? "mostly " : "most often "
        guard main.reason == .idle else {
            if main.reason == .unknown, often.isEmpty { return "It is not known what it waits for: the report does not show it." }
            let start = often.isEmpty ? "It" : often.prefix(1).uppercased() + String(often.dropFirst()) + "it"
            return "\(start) \(main.reason.phrase)."
        }
        let first = "It is not stuck: \(often)it \(main.reason.phrase)."
        func count(_ reason: StuckReason, _ one: String, _ more: String) -> String? {
            let number = others.lazy.filter { $0 == reason }.count
            return number == 0 ? nil : number == 1 ? "one of its other threads \(one)" : "\(number.formatted(.number.locale(locale))) of its other threads \(more)"
        }
        let second = [count(.busy, "is busy", "are busy"), count(.lock, "waits for a lock", "wait for a lock")].compactMap { $0 }.joined(separator: ", and ")
        return second.isEmpty ? first : first + " But " + second + "."
    }

    /// To copy: the sentence, then each thread with its reason and its heaviest path.
    public func text(_ report: SampleReport, locale: Locale = .current) -> String {
        var lines = [sentence]
        if let place { lines.append("In its function: " + place.function) }
        if report.isCut { lines.append("The report is not complete.") }
        for (thread, found) in zip(report.threads, threads) {
            let names = ["Thread \(thread.number)", thread.isMain ? "main thread" : "", thread.name, thread.queue?.name ?? ""]
            lines += ["", names.filter { !$0.isEmpty }.joined(separator: ", ")]
            lines.append(found.shares.isEmpty ? StuckReason.unknown.title : found.shares.map { share in
                let part = Double(share.samples) / Double(max(found.shares.reduce(0) { $0 + $1.samples }, 1))
                return "\(share.reason.title) (\(part.formatted(.percent.precision(.fractionLength(0)).locale(locale))))"
            }.joined(separator: ", "))
            for (number, place) in found.path.enumerated() { lines.append("\(number)  " + Self.line(thread.calls[place])) }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// pread  libsystem_kernel.dylib + 8  0x198601648
    private static func line(_ call: SampleReport.Call) -> String {
        var library = call.library ?? ""
        if let offset = call.offsets.first { library += " + \(offset)" } else if let offset = call.libraryOffset { library += " + 0x" + String(offset, radix: 16) }
        let source = call.file.map { file in file + (call.line.map { ":\($0)" } ?? "") }
        return [call.function, library, call.addresses.first.map { "0x" + String($0, radix: 16) } ?? "", source ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "  ")
    }
}

// MARK: From calls to a reason

extension StuckExplanation.Thread {
    init(_ thread: SampleReport.Thread, of report: SampleReport.Owner) {
        let calls = thread.calls, own = thread.ownSamples
        // What the callers make of a wait. Handed down from each call to those below it: a caller stands before them.
        var callers: [StuckCaller] = [], samples: [StuckReason: Int] = [:]
        callers.reserveCapacity(calls.count)
        // #3103: and the waiting function that a call stands in, or is.
        var blocks: [StuckReason?] = []
        blocks.reserveCapacity(calls.count)
        // Of each reason, the call with most samples.
        var heaviest: [StuckReason: Int] = [:]
        for (place, call) in calls.enumerated() {
            let caller = call.caller.map { callers[$0] } ?? .macOS
            let isOwn = report.isOwn(call), block = call.caller.flatMap { blocks[$0] }
            callers.append(StuckCaller(call, under: caller, isOwn: isOwn))
            blocks.append((isOwn ? nil : StuckReason.blocking(call.function)) ?? block)
            guard own[place] > 0 else { continue }
            var reason = StuckReason(call, under: caller)
            // A run loop inside a waiting function is no idle one.
            if reason == .idle, let block { reason = block }
            samples[reason, default: 0] += own[place]
            if let best = heaviest[reason], own[best] >= own[place] { continue }
            heaviest[reason] = place
        }
        shares = samples.map { StuckExplanation.Share(reason: $0.key, samples: $0.value) }
            .sorted { ($1.samples, $0.reason.rawValue) < ($0.samples, $1.reason.rawValue) }
        let stack = thread.heaviestPath
        path = stack
        // Swift and C++ put small functions of their own into a program: they tell nobody anything.
        func isTelling(_ place: Int) -> Bool {
            let name = calls[place].function
            return report.isOwn(calls[place]) && name != "???" && !["thunk for ", "partial apply for ", "void* std::"].contains { name.hasPrefix($0) }
        }
        start = stack.last(where: isTelling) ?? stack.last { report.isOwn(calls[$0]) }
        place = nil
        var at = shares.first.flatMap { heaviest[$0.reason] }
        while let here = at, place == nil {
            if isTelling(here) { place = here }
            at = calls[here].caller
        }
    }
}

/// Which wait the callers of a function are in.
enum StuckCaller: Equatable {
    case program, macOS
    case lock, signal, idle

    init(_ call: SampleReport.Call, under caller: StuckCaller, isOwn: Bool) {
        let library = call.library ?? ""
        // Between the call that waits and the kernel stand only these: what the caller began goes on through them.
        guard !isOwn, ["libsystem_", "libdispatch", "CoreFoundation"].contains(where: { library.hasPrefix($0) }) else {
            self = isOwn || call.library == nil ? .program : .macOS
            return
        }
        let name = StuckReason.plain(call.function)
        self = Self.names.first { $0.starts.contains { name.hasPrefix($0) } }?.caller ?? (library.hasPrefix("CoreFoundation") ? .macOS : caller)
    }

    /// Without the underscores before them.
    private static let names: [(caller: StuckCaller, starts: [String])] = [
        (.idle, ["CFRunLoopServiceMachPort", "mach_msg_server", "dispatch_sig_thread", "dispatch_worker_thread"]),
        (.lock, ["os_unfair_lock_lock", "os_unfair_recursive_lock_lock", "dispatch_sync", "dispatch_barrier_sync", "dispatch_lane_barrier_sync",
                 "DISPATCH_WAIT_FOR_QUEUE", "dispatch_event_loop_wait_for_ownership", "dispatch_once"]),
        (.signal, ["dispatch_semaphore_wait", "dispatch_group_wait", "dispatch_block_wait", "pthread_join", "pthread_cond", "os_sync_wait_on_address"]),
    ]
}

extension StuckReason {
    /// A thread waits only inside the kernel's library. Everything else is work.
    init(_ call: SampleReport.Call, under caller: StuckCaller) {
        guard call.library?.hasPrefix("libsystem_kernel") == true else { self = .busy; return }
        let name = Self.plain(call.function)
        switch name {
        case "mach_msg2_trap", "mach_msg_trap", "mach_msg_overwrite_trap":
            // A program that calls it by itself can wait for anything.
            self = caller == .idle ? .idle : caller == .macOS ? .answer : .unknown
        case "kevent", "kevent64", "kevent_qos", "kevent_id": self = caller == .lock ? .lock : .idle
        case "semaphore_wait_trap", "semaphore_timedwait_trap", "semaphore_wait_signal_trap", "semaphore_timedwait_signal_trap":
            self = caller == .lock ? .lock : caller == .idle ? .idle : .signal
        case "ulock_wait", "ulock_wait2": self = caller == .lock ? .lock : caller == .signal ? .signal : .unknown
        case "sigsuspend": self = caller == .idle ? .idle : .unknown
        default: self = Self.names[name] ?? .unknown
        }
    }

    /// #3103: functions that run a run loop until what they wait for has come. Not known here: it looks idle.
    static func blocking(_ function: String) -> StuckReason? { blocking.first { function.hasSuffix($0.end) }?.reason }
    private static let blocking: [(end: String, reason: StuckReason)] = [
        ("Task waitUntilExit]", .programEnd),                                           // NSTask, NSConcreteTask
        (" sendSynchronousRequest:returningResponse:error:]", .connection),             // NSURLConnection
        ("CFMessagePortSendRequest", .answer),
    ]

    /// __read_nocancel, read$NOCANCEL and read are one.
    static func plain(_ function: String) -> String {
        var name = function.drop { $0 == "_" }
        if let end = name.firstIndex(of: "$") { name = name[..<end] }
        if name.hasSuffix("_nocancel") { name = name.dropLast(9) }
        return String(name)
    }

    private static let names: [String: StuckReason] = {
        let all: [(StuckReason, String)] = [
            (.busy, "psynch_cvsignal psynch_cvbroad psynch_mutexdrop psynch_rw_unlock ulock_wake semaphore_signal_trap swtch swtch_pri thread_switch mach_absolute_time madvise mmap munmap mprotect kernelrpc_mach_vm_allocate_trap kernelrpc_mach_vm_deallocate_trap"),
            (.lock, "psynch_mutexwait psynch_rw_rdlock psynch_rw_wrlock psynch_rw_longrdlock psynch_rw_yieldwrlock psynch_rw_upgrade flock"),
            (.signal, "psynch_cvwait sem_wait"),
            (.connection, "recvfrom recvmsg recvmsg_x sendto sendmsg sendmsg_x sendfile accept connect connectx"),
            (.disk, "pread preadv pwrite pwritev fsync fdatasync sync msync fcntl open openat open_dprotected_np guarded_open_np guarded_pwrite_np stat stat64 lstat lstat64 fstat fstat64 fstatat fstatat64 statfs statfs64 fstatfs fstatfs64 getattrlist getattrlistat fgetattrlist getattrlistbulk setattrlist getdirentries getdirentries64 access faccessat readlink readlinkat getxattr fgetxattr setxattr fsetxattr listxattr flistxattr mkdir mkdirat rmdir unlink unlinkat rename renameat renameatx_np link linkat symlink truncate ftruncate clonefileat fclonefileat"),
            (.programEnd, "wait4 waitid"),
            (.sleep, "semwait_signal mach_wait_until"),
            (.idle, "workq_kernreturn"),
            (.fileOrPipe, "read readv write writev poll select pselect"),
        ]
        return Dictionary(all.flatMap { reason, names in names.split(separator: " ").map { (String($0), reason) } }, uniquingKeysWith: { first, _ in first })
    }()
}

// MARK: Search

extension SampleReport {
    public struct Hit: Sendable, Equatable {
        /// The place in `threads`.
        public var thread: Int
        /// The place in its `calls`; nil: the thread's own name has it.
        public var call: Int?
        /// The row in its heaviest path, 0 is the last function; nil: it is on another branch.
        public var row: Int?
    }

    /// Functions, libraries and names of threads that hold the text, as the search of the process list compares: without case,
    /// accents and width. Only blanks find nothing.
    public func hits(_ text: String) -> [Hit] {
        func folded(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).precomposedStringWithCanonicalMapping
        }
        let wanted = folded(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !wanted.isEmpty else { return [] }
        // The same few names come again and again.
        var known: [String: Bool] = [:]
        func fits(_ name: String) -> Bool {
            if let answer = known[name] { return answer }
            let answer = folded(name).contains(wanted)
            known[name] = answer
            return answer
        }
        var hits: [Hit] = []
        for (number, thread) in threads.enumerated() {
            if fits(thread.name) { hits.append(Hit(thread: number)) }
            let rows = Dictionary(uniqueKeysWithValues: thread.heaviestPath.enumerated().map { ($1, $0) })
            for (place, call) in thread.calls.enumerated() where fits(call.function) || call.library.map(fits) == true {
                hits.append(Hit(thread: number, call: place, row: rows[place]))
            }
        }
        return hits
    }
}
