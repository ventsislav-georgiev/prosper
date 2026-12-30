// #3129: the threads of one program. Three calls of proc_pidinfo: their numbers, how many there are, and each by its number.

import Darwin
import Foundation

public struct ProcessThread: Sendable, Equatable, Identifiable {
    /// mach/thread_info.h, TH_STATE_. A suspended thread is `stopped`.
    public enum State: Sendable, Equatable {
        case running, waiting, undisturbed, stopped, halted, unknown(Int32)
        init(_ value: Int32) {
            self = switch value {
            case TH_STATE_RUNNING: .running
            case TH_STATE_STOPPED: .stopped
            case TH_STATE_WAITING: .waiting
            case TH_STATE_UNINTERRUPTIBLE: .undisturbed
            case TH_STATE_HALTED: .halted
            default: .unknown(value)
            }
        }
    }
    /// The number that `sample` and Console print. macOS gives it to no other thread until it starts again.
    public let id: UInt64
    /// As the program gave it; empty for most.
    public var name: String
    public var state: State
    /// Now, and what macOS goes back to.
    public var priority: Int, basePriority: Int
    public var userSeconds: Double, systemSeconds: Double
    public var cpuSeconds: Double { userSeconds + systemSeconds }

    public init(id: UInt64, name: String = "", state: State = .waiting, priority: Int = 31, basePriority: Int = 31,
                userSeconds: Double = 0, systemSeconds: Double = 0) {
        (self.id, self.name, self.state, self.priority, self.basePriority) = (id, name, state, priority, basePriority)
        (self.userSeconds, self.systemSeconds) = (userSeconds, systemSeconds)
    }

    /// Both times are nanoseconds here (measured, #3129), unlike those of the whole program, which are ticks.
    init(id: UInt64, _ info: proc_threadinfo) {
        let name = withUnsafeBytes(of: info.pth_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        self.init(id: id, name: name, state: State(info.pth_run_state), priority: Int(info.pth_curpri), basePriority: Int(info.pth_priority),
                  userSeconds: Double(info.pth_user_time) / 1e9, systemSeconds: Double(info.pth_system_time) / 1e9)
    }
}

public struct ProcessThreadReading: Sendable, Equatable {
    public static let most = 4_096
    public var threads: [ProcessThread]
    /// More than `threads` when the program has more than `most`.
    public var total: Int
    /// Seconds of a clock that nobody sets.
    public var time: Double
    /// #3303: the root helper's answer was full: there are more than `total`.
    public var isCut = false
    public init(_ threads: [ProcessThread] = [], total: Int? = nil, time: Double = 0) {
        (self.threads, self.total, self.time) = (threads, total ?? threads.count, time)
    }

    /// nil: macOS refuses, or the program is gone; `ask` finds out which.
    static func read(_ pid: Int32, _ calls: ProcessThreadCalls = .live) -> ProcessThreadReading? {
        let time = calls.now()
        guard let all = calls.list(pid, most + 1) else { return nil }
        let threads = all.prefix(most).compactMap { id in calls.thread(pid, id).map { ProcessThread(id: id, $0) } }
        // One that ended since the list was made is left out. All of them: the program ended, or something is wrong.
        guard !threads.isEmpty || all.isEmpty else { return nil }
        let total = all.count > most ? max(calls.count(pid) ?? 0, all.count) : threads.count
        return ProcessThreadReading(threads, total: total, time: time)
    }
}

/// What reaches the kernel. A test gives its own.
struct ProcessThreadCalls: Sendable {
    var now: @Sendable () -> Double
    /// Their numbers, `room` at most. nil: refused.
    var list: @Sendable (_ pid: Int32, _ room: Int) -> [UInt64]?
    var count: @Sendable (_ pid: Int32) -> Int?
    var thread: @Sendable (_ pid: Int32, _ id: UInt64) -> proc_threadinfo?

    /// PROC_PIDLISTTHREADIDS of Apple's published kernel source (bsd/sys/proc_info_private.h). The SDK's header has only the
    /// list of addresses (PROC_PIDLISTTHREADS), and no call that makes a number of one, yet it has the call that takes the
    /// number (PROC_PIDTHREADID64INFO). A macOS without it answers with an error: the page then says that it is refused.
    private static let listNumbers: Int32 = 28

    static let live = ProcessThreadCalls(
        now: NetworkReader.monotonicSeconds,
        list: { pid, room in
            let stride = MemoryLayout<UInt64>.stride
            var numbers = [UInt64](repeating: 0, count: room)
            errno = 0
            let size = Int(proc_pidinfo(pid, listNumbers, 0, &numbers, Int32(room * stride)))
            // No thread and no answer are both 0.
            guard size > 0 || (size == 0 && errno == 0) else { return nil }
            return Array(numbers.prefix(size / stride))
        },
        count: { pid in
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size ? Int(info.pti_threadnum) : nil
        },
        thread: { pid, id in
            var info = proc_threadinfo()
            let size = Int32(MemoryLayout<proc_threadinfo>.size)
            return proc_pidinfo(pid, PROC_PIDTHREADID64INFO, id, &info, size) == size ? info : nil
        })
}

/// What each thread uses of one core, from two readings.
public struct ProcessThreadRates: Sendable {
    /// 1 is one core. A thread that is not in it was not there before, or the reading before is too old.
    public private(set) var shares: [UInt64: Double] = [:]
    private var time: Double?, seconds: [UInt64: Double] = [:]
    public init() {}

    public mutating func take(_ reading: ProcessThreadReading, longest: Double) {
        let now = Dictionary(reading.threads.map { ($0.id, $0.cpuSeconds) }, uniquingKeysWith: { first, _ in first })
        if let time {
            let passed = reading.time - time
            if (0..<ProcessTable.shortestSpan).contains(passed) { return }      // too soon: compared with the older one next time
            shares = [:]
            if passed > 0, passed <= longest {
                for (id, new) in now {
                    // The two halves of a program's list are not read in one moment: never more than its core.
                    if let old = seconds[id], new >= old { shares[id] = min((new - old) / passed, 1) }
                }
            }
        }
        (time, seconds) = (reading.time, now)
    }
}
