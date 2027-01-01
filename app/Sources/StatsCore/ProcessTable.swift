// Every process of the Mac, for the Process Inspector: the list, each process's numbers, their rates
// per second and the tree order. One reading is one sysctl for the list (everybody's processes) plus one
// proc_pid_rusage for each process; the kernel answers the second only for the user's own processes, the
// others keep their row with nil numbers, or get those of the root helper (#3201). About 8 ms for 1,300 processes, so it belongs
// off the main thread.
// What needs a call of its own is read only when `ProcessReads` asks for it (#3087).
//
// The system calls sit behind `ProcessSource`; the rest of the file is pure and tested with fakes.

import Darwin
import Foundation

/// One process, for as long as it lives. A pid alone is not enough: macOS gives it out again.
public struct ProcessIdentity: Hashable, Sendable {
    public let pid: Int32
    /// Start time as the kernel keeps it: seconds since 1970 and the microseconds on top.
    public let startSeconds: Int
    public let startMicroseconds: Int32

    public init(pid: Int32, startSeconds: Int, startMicroseconds: Int32) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    public var started: Date {
        Date(timeIntervalSince1970: Double(startSeconds) + Double(startMicroseconds) / 1_000_000)
    }

    /// The start time as one number, microseconds since 1970 (the kernel target's `KillProcessSupport.startTime`);
    /// nil when it does not fit.
    public var startedMicroseconds: UInt64? {
        guard let seconds = UInt64(exactly: startSeconds), let rest = UInt64(exactly: startMicroseconds) else { return nil }
        let (whole, tooLarge) = seconds.multipliedReportingOverflow(by: 1_000_000)
        let (sum, tooLargeSum) = whole.addingReportingOverflow(rest)
        return tooLarge || tooLargeSum ? nil : sum
    }

    func isYounger(than other: ProcessIdentity) -> Bool {
        (startSeconds, startMicroseconds) > (other.startSeconds, other.startMicroseconds)
    }
}

public enum ProcessState: Sendable, Equatable {
    case starting, running, sleeping, stopped, zombie, unknown

    init(_ stat: Int32) {
        switch stat {
        case SIDL: self = .starting
        case SRUN: self = .running
        case SSLEEP: self = .sleeping
        case SSTOP: self = .stopped
        case SZOMB: self = .zombie
        default: self = .unknown
        }
    }
}

/// #3087: what a reading takes beyond the list and the numbers, each only when it is asked for.
public struct ProcessReads: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// One call for each process: threads, context switches, faults, virtual size, whether it runs or sleeps.
    public static let task = ProcessReads(rawValue: 1)
    /// One call for each process: how many files it has open.
    public static let files = ProcessReads(rawValue: 2)
    /// No call, but a walk over the list: how many children each process has.
    public static let children = ProcessReads(rawValue: 4)

    // #3088: asked once per process, by ProcessFactBook; `ProcessTable.read` does not look at them.
    public static let signing = ProcessReads(rawValue: 8)
    public static let sandbox = ProcessReads(rawValue: 16)
    public static let responsible = ProcessReads(rawValue: 32)
    public static let bundle = ProcessReads(rawValue: 64)
    public static let ids = ProcessReads(rawValue: 128)
    static let eachFact = [signing, sandbox, responsible, bundle, ids]
    public static let facts = ProcessReads(eachFact)

    // #3089: by ProcessGroupBook, which needs the `ids`; `ProcessTable.read` does not look at them.
    /// One call for each group of processes with a member whose numbers macOS refuses.
    public static let coalitions = ProcessReads(rawValue: 256)
    /// One call for each group.
    public static let appUse = ProcessReads(rawValue: 512)
    /// No call for a group, but a walk over the list: who belongs together.
    public static let appMembers = ProcessReads(rawValue: 1_024)
    public static let groups: ProcessReads = [coalitions, appUse, appMembers]

    // #3117: the numbers of the whole Mac, by ProcessTotalsBook; `ProcessTable.read` does not look at them.
    public static let cpuTotal = ProcessReads(rawValue: 2_048)
    public static let memoryTotal = ProcessReads(rawValue: 4_096)
    public static let diskTotal = ProcessReads(rawValue: 8_192)
    public static let totals: ProcessReads = [cpuTotal, memoryTotal, diskTotal]

    /// #3116: one walk over the clients of the GPU, by ProcessGPUBook; `ProcessTable.read` does not look at it.
    public static let gpu = ProcessReads(rawValue: 16_384)

    /// #3124: how many threads the whole Mac has: one call, by ProcessTotalsBook.
    public static let threadTotal = ProcessReads(rawValue: 32_768)

    /// #3198: which Agent Session each program belongs to, by ProcessSessionBook, which a reading never waits for.
    public static let sessions = ProcessReads(rawValue: 65_536)

    /// #3232: no call: which service each program is, from the list of services that the window has.
    public static let services = ProcessReads(rawValue: 131_072)

    /// #3238: how many files are open on the whole Mac: one call, by ProcessTotalsBook.
    public static let openFileTotal = ProcessReads(rawValue: 262_144)

    /// #3369: no call: the titles of the windows, by ProcessWindowBook, which a reading never waits for.
    public static let windows = ProcessReads(rawValue: 524_288)

    /// #3233: by ProcessArgumentBook, which a reading never waits for.
    public static let arguments = ProcessReads(rawValue: 1_048_576)
    public static let folders = ProcessReads(rawValue: 2_097_152)

    /// #3507: the connections of this person's programs, by ProcessFlowDesk; `ProcessTable.read` does not look at them.
    public static let network = ProcessReads(rawValue: 4_194_304)

    /// #3641: one call for each process: how many Mach ports it has.
    public static let ports = ProcessReads(rawValue: 8_388_608)
}

/// What came of a call that is made only when asked for.
public enum ProcessAnswer<Value: Sendable & Equatable>: Sendable, Equatable {
    /// `late`: asked, and the answer has not come. `missing`: this macOS does not have the call.
    case notAsked, late, missing, refused, given(Value)

    public var value: Value? { if case .given(let value) = self { value } else { nil } }

    func map<New>(_ change: (Value) -> New) -> ProcessAnswer<New> {
        switch self {
        case .notAsked: .notAsked
        case .late: .late
        case .missing: .missing
        case .refused: .refused
        case .given(let value): .given(change(value))
        }
    }
}

/// What a process has used since it started, and its memory now.
public struct ProcessNumbers: Sendable, Equatable {
    public let cpuSeconds: Double
    // #3201: nil: the root helper told the others only.
    public let memory: UInt64?          // physical footprint, bytes
    public let diskRead: UInt64?        // bytes
    public let diskWritten: UInt64?     // bytes
    public internal(set) var systemSeconds = 0.0            // the part of cpuSeconds spent in the kernel
    public internal(set) var peakMemory: UInt64? = 0        // the largest physical footprint so far, bytes; nil: `isPartial`
    public internal(set) var residentMemory: UInt64 = 0     // bytes
    // #3089; nil: this Mac or this macOS does not tell.
    public internal(set) var energy: Double?                // joules
    public internal(set) var fastSeconds: Double?           // the part of cpuSeconds spent on the fast cores
    public internal(set) var cycles: UInt64?                // #3232: of the cores; nil: this Mac does not count them, as a virtual one
    public var countsCycles: Bool { cycles != nil }         // #3361
    /// #3201: from the root helper, which tells no peak memory, wakeups or fast cores.
    public var isPartial: Bool { peakMemory == nil }
}

/// The change per second since the last reading of the same process that was compared, which is at least
/// 0.4 s old. A reading that comes sooner shows the rates of the reading before it again.
public struct ProcessRates: Sendable, Equatable {
    public let cpu: Double              // 1.0 = one core
    // #3201: nil: the root helper did not tell them.
    public let diskRead: Double?        // bytes per second
    public let diskWritten: Double?     // bytes per second
    public internal(set) var cpuSystem: Double?     // the part of cpu spent in the kernel; nil: its counter went back
    public internal(set) var wakeups: Double?       // nil: its counter went back, or not told
    public internal(set) var memoryChange: Double? = 0  // bytes, not per second
    public internal(set) var power: Double?         // #3089: watts; nil: not told, or its counter went back
    public internal(set) var instructionsPerCycle: Double?      // #3361: nil: not told, or no cycle since the last reading
}

public struct ProcessTaskNumbers: Sendable, Equatable {
    public let threads: Int
    public let running: Int             // threads that run now
    public let switches: UInt64?        // context switches since the start; nil: the counter is at its end
    public let faults: UInt64?          // page faults since the start; nil: the counter is at its end
    public let virtualSize: UInt64      // bytes
    public internal(set) var priority: Int? = nil   // #3128: the base priority
    public internal(set) var pageIns: UInt64? = nil // #3361: pages read from a disk since the start; nil: the counter is at its end
}

extension ProcessTaskNumbers {
    init(_ info: proc_taskinfo) {
        self.init(threads: Int(info.pti_threadnum), running: Int(info.pti_numrunning),
                  switches: ProcessSource.counter(info.pti_csw), faults: ProcessSource.counter(info.pti_faults),
                  virtualSize: info.pti_virtual_size, priority: Int(info.pti_priority), pageIns: ProcessSource.counter(info.pti_pageins))
    }
}

/// #3303: what the root helper told of a program whose numbers macOS refuses, and when, on the clock of the readings.
package struct ProcessToldTask: Sendable, Equatable {
    package let task: ProcessTaskNumbers, time: Double
}

public struct ProcessRow: Sendable, Equatable, Identifiable {
    public let id: ProcessIdentity
    public let parentPID: Int32
    public let userID: UInt32
    public let user: String?            // nil: this user id has no name
    /// nil: not known. The list says "running" for sleeping processes too, so running and sleeping come only from
    /// the threads (`ProcessReads.task`).
    public let state: ProcessState?
    public let nice: Int32
    public let name: String
    public let path: String?
    public let numbers: ProcessNumbers? // nil: the kernel refuses them, which is not 0
    public let rates: ProcessRates?     // nil: nothing to compare with, or not for long enough
    /// Seconds since the start, by the clock on the wall; nil when that clock stands before the start.
    public internal(set) var age: Double?
    public internal(set) var children: Int?         // nil: not asked for
    public internal(set) var task = ProcessAnswer<ProcessTaskNumbers>.notAsked
    /// Context switches per second; nil as `rates`.
    public internal(set) var switchRate: Double?
    public internal(set) var openFiles = ProcessAnswer<Int>.notAsked
    public internal(set) var ports = ProcessAnswer<Int>.notAsked    // #3641
    /// #3088: how often this process has become another program (exec) since it was first listed.
    package internal(set) var program = 0
    public internal(set) var architecture: ProcessArchitecture?     // nil: not known
    var box: ProcessFactBox?                                        // `facts`; nil: nothing asked yet
    public internal(set) var group: ProcessGroup?                   // #3089: nil: not asked for, or its group is not known
    public internal(set) var isTraced = false                       // #3091: a debugger holds it
    public internal(set) var isBackground: Bool?                    // #3091: macOS gave it the background role; nil: refused
    public internal(set) var gpu = ProcessAnswer<ProcessGPU>.notAsked   // #3116
    public var comment: String?                                     // #3095: what the person wrote about the program; nil: nothing
    public var session: ProcessRowSession?                          // #3198: nil: none is known, or not asked for
    public var service: ProcessRowService?                          // #3232: nil: not asked for, or the services are not read yet
    public var window: ProcessRowWindow?                            // #3369: nil: not asked for, or the windows are not read yet
    public var isNotResponding = false                              // #3369: an app that takes no events; false also where nobody told
    public internal(set) var maker: ProcessRowMaker?                // #3402: nil: not asked for, or it has no team
    // #3233: nil: not asked for. ProcessTable never fills them.
    public var commandLine: ProcessRowCommandLine?
    public var workingFolder: ProcessDetailAnswer<String>?
    /// #3303: also when the list does not ask for `task`, for the program's own window. nil: macOS tells it, or nobody did.
    package internal(set) var told: ProcessToldTask?
    public var network = ProcessRowNetwork.notAsked                // #3507
}

/// #3232: the service that a program is, by its label. `newer`: the program started after the list of services was read.
public enum ProcessRowService: Sendable, Equatable {
    case label(String), notListed, untold, newer
    public var label: String? { if case .label(let label) = self { label } else { nil } }
}

/// #3369: the title of a program's front window and how many more it has. A title is the person's text: nothing that prints this
/// value has it.
public enum ProcessRowWindow: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case title(String, more: Int), noTitle
    public var title: String? { if case .title(let title, _) = self { title } else { nil } }
    public var description: String { title == nil ? "no title" : "a title" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// #3198: the Agent Session of a program, or the one that a program without a parent says it was started by.
public struct ProcessRowSession: Sendable, Equatable {
    public let name: String
    /// nil: it only says so. Two sessions can have one name.
    public let master: ProcessIdentity?
    /// All programs of that session in the reading, and their memory; nil: macOS tells that of none.
    public var programs = 0, memory: Double?
    /// How many of them have no known memory.
    public var untold = 0

    public init(name: String, master: ProcessIdentity?) { (self.name, self.master) = (name, master) }
}

/// A row in tree order. What is below a row is what follows it with a greater depth.
public struct ProcessTreeRow: Sendable, Equatable {
    public let row: ProcessRow
    public let depth: Int
}

// MARK: - The system calls

/// One process as the list call gives it.
struct ProcessRecord: Sendable {
    var id: ProcessIdentity
    var parentPID: Int32
    var userID: UInt32
    var state: ProcessState
    var nice: Int32
    var shortName: String               // the kernel cuts it at 16 bytes
    var isTranslated = false            // by Rosetta
    var isTraced = false                // by a debugger
}

/// Counters as rusage gives them. CPU time stays in mach ticks, as `ProcSampler.cpuRate` wants it.
struct ProcessUsage: Sendable {
    var cpuTicks: UInt64
    var memory: UInt64?                 // #3201: nil, here and below: the root helper does not tell
    var diskRead: UInt64?
    var diskWritten: UInt64?
    var systemTicks: UInt64 = 0         // counted in cpuTicks too
    var peakMemory: UInt64? = 0
    var residentMemory: UInt64 = 0
    var wakeups: UInt64? = 0
    var program: UUID?                  // of the program file, given to it when it was built
    var energy: UInt64?                 // nanojoules
    var fastTicks: UInt64?              // counted in cpuTicks too: on the fast cores
    var instructions: UInt64?           // #3361: both are nil where the Mac does not count them, as a virtual one
    var cycles: UInt64?
}

struct ProcessSource: Sendable {
    var now: @Sendable () -> Double
    var list: @Sendable () -> [ProcessRecord]?
    var usage: @Sendable (Int32) -> ProcessUsage?
    var path: @Sendable (Int32) -> String?
    var userName: @Sendable (UInt32) -> String?
    /// Seconds since 1970, as the start times are.
    var date: @Sendable () -> Double = { Date().timeIntervalSince1970 }
    // All three nil: refused.
    var task: @Sendable (Int32) -> ProcessTaskNumbers? = { _ in nil }
    var files: @Sendable (Int32) -> Int? = { _ in nil }
    var ports: @Sendable (Int32) -> Int? = { _ in nil }             // #3641
    var isAppleSilicon = ProcessSource.liveIsAppleSilicon
    var isBackground: @Sendable (Int32) -> Bool? = { _ in nil }
    /// #3201: never given out again while the Mac runs; told of the programs of all users.
    var uniqueID: @Sendable (Int32) -> UInt64? = { _ in nil }

    static let live = ProcessSource(
        now: NetworkReader.monotonicSeconds, list: liveList,
        usage: { pid in newestUsage { liveUsage(pid, version: $0) } },
        path: livePath, userName: liveUserName,
        task: liveTask, files: { countFiles($0) }, ports: countPorts, isBackground: liveIsBackground, uniqueID: LiveProcessFacts.uniqueID)

    /// Version 6 of the numbers, or version 4 from a kernel that does not know 6 (EINVAL). A process that
    /// refuses (EPERM) or is gone (ESRCH) is not asked twice.
    static func newestUsage(_ ask: (Int32) -> Result<ProcessUsage, POSIXError>) -> ProcessUsage? {
        switch ask(RUSAGE_INFO_V6) {
        case .success(let usage): return usage
        case .failure(let error): return error.code == .EINVAL ? try? ask(RUSAGE_INFO_V4).get() : nil
        }
    }

    // MARK: live

    @Sendable static func liveList() -> [ProcessRecord]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        // Processes start between asking for the size and reading; then the kernel says ENOMEM.
        for _ in 0..<4 {
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0,
                  size > 0, size < 1 << 28 else { return nil }
            let room = size / stride + 64
            let buffer = UnsafeMutablePointer<kinfo_proc>.allocate(capacity: room)
            defer { buffer.deallocate() }
            size = room * stride
            guard sysctl(&mib, UInt32(mib.count), buffer, &size, nil, 0) == 0 else {
                if errno == ENOMEM { continue }
                return nil
            }
            return UnsafeBufferPointer(start: buffer, count: min(size / stride, room)).map(record)
        }
        return nil
    }

    static func record(_ info: kinfo_proc) -> ProcessRecord {
        let start = info.kp_proc.p_un.__p_starttime
        return ProcessRecord(
            id: ProcessIdentity(pid: info.kp_proc.p_pid, startSeconds: start.tv_sec, startMicroseconds: start.tv_usec),
            parentPID: info.kp_eproc.e_ppid, userID: info.kp_eproc.e_ucred.cr_uid,
            state: ProcessState(Int32(info.kp_proc.p_stat)), nice: Int32(info.kp_proc.p_nice),
            shortName: withUnsafeBytes(of: info.kp_proc.p_comm) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            },
            isTranslated: info.kp_proc.p_flag & P_TRANSLATED != 0,
            isTraced: info.kp_proc.p_flag & P_TRACED != 0)
    }

    /// The Mac, not this program: it may run in Rosetta itself.
    static let liveIsAppleSilicon: Bool = {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &value, &size, nil, 0) == 0 && value == 1
    }()

    /// Whether macOS counts energy. On a virtual Mac the kernel is built without it and writes 0.
    static let liveCountsEnergy: Bool = {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return liveIsAppleSilicon && sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value == 0
    }()

    /// Whether there are fast cores and others.
    static let liveHasFastCores: Bool = {
        var value: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.nperflevels", &value, &size, nil, 0) == 0 && value > 1
    }()

    static func liveUsage(_ pid: Int32, version: Int32) -> Result<ProcessUsage, POSIXError> {
        // The kernel writes the whole struct where the pointer points, so it must be the struct itself
        // (see ProcSampler.rusage). Version 6 begins with the fields of version 4 and is the larger one.
        var info = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, version, $0) }
        }
        guard rc == 0 else { return .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)) }
        // Only version 6 has the energy and the fast cores. The energy: 3 s of one busy core were 10.7 J (measured, Apple silicon).
        let isNewest = version >= RUSAGE_INFO_V6
        // Wakeups: 100 timed sleeps add 100 to the interrupt counter and nothing to ri_pkg_idle_wkups (measured).
        return .success(ProcessUsage(cpuTicks: info.ri_user_time &+ info.ri_system_time, memory: info.ri_phys_footprint,
                                     diskRead: info.ri_diskio_bytesread, diskWritten: info.ri_diskio_byteswritten,
                                     systemTicks: info.ri_system_time, peakMemory: info.ri_lifetime_max_phys_footprint,
                                     residentMemory: info.ri_resident_size, wakeups: info.ri_interrupt_wkups,
                                     program: UUID(uuid: info.ri_uuid),
                                     energy: isNewest && liveCountsEnergy ? info.ri_energy_nj : nil,
                                     fastTicks: isNewest && liveHasFastCores ? info.ri_user_ptime &+ info.ri_system_ptime : nil,
                                     instructions: info.ri_cycles > 0 ? info.ri_instructions : nil, cycles: info.ri_cycles > 0 ? info.ri_cycles : nil))
    }

    /// PRIO_DARWIN_ROLE, 6, and its value PRIO_DARWIN_ROLE_DARWIN_BG, also 6: xnu's bsd/sys/resource_private.h, not in the SDK.
    /// 0.2 microseconds a call (#2996); refused for programs of other users. Pid 0 would mean this program itself.
    @Sendable static func liveIsBackground(_ pid: Int32) -> Bool? {
        guard pid > 0, let who = id_t(exactly: pid) else { return nil }
        errno = 0
        let role = getpriority(6, who)
        return errno == 0 ? role == 6 : nil
    }

    @Sendable static func liveTask(_ pid: Int32) -> ProcessTaskNumbers? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        return ProcessTaskNumbers(info)
    }

    /// These counters have 31 bits. One at its end, or past it, says nothing any more.
    static func counter(_ value: Int32) -> UInt64? { value == .max ? nil : UInt64(exactly: value) }

    /// How many files are open; what they are is not looked at. The kernel fills as much as there is room for, so a
    /// full buffer is asked again with a larger one. (Without a buffer it answers with a guess that is too large.)
    static func countFiles(_ pid: Int32, room: Int = 1_024) -> Int? { withFiles(pid, room: room, \.count) }

    /// Their numbers and kinds; nothing is asked of a file itself, so no disk is waited for.
    static func withFiles<Value>(_ pid: Int32, room: Int = 1_024, _ use: (UnsafeBufferPointer<proc_fdinfo>) -> Value) -> Value? {
        var room = room
        while room <= 1 << 20 {
            let bytes = room * MemoryLayout<proc_fdinfo>.stride
            let buffer = UnsafeMutablePointer<proc_fdinfo>.allocate(capacity: room)
            defer { buffer.deallocate() }
            errno = 0
            let filled = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer, Int32(bytes)))
            // 0 is also the answer for a refusal, which sets errno.
            guard filled > 0 else { return filled == 0 && errno == 0 ? use(UnsafeBufferPointer(start: nil, count: 0)) : nil }
            if filled < bytes { return use(UnsafeBufferPointer(start: buffer, count: filled / MemoryLayout<proc_fdinfo>.stride)) }
            room *= 4
        }
        return nil
    }

    /// #3641: PROC_PIDIPCTABLEINFO, 32, of xnu's bsd/sys/proc_info_private.h, not in the SDK: the places of its table of ports and how many of
    /// them are free. No port is looked at. Refused for programs of other users. Room for two answers, so that a longer one shows.
    @Sendable static func countPorts(_ pid: Int32) -> Int? {
        var table: (places: UInt32, free: UInt32, UInt32, UInt32) = (0, 0, 0, 0)
        let size = proc_pidinfo(pid, 32, 0, &table, Int32(MemoryLayout.size(ofValue: table)))
        return ports(size: size, places: table.places, free: table.free)
    }

    /// The first place is never given out and is not among the free ones. A port's name has 24 bits for its place (MACH_PORT_INDEX).
    /// nil: not this struct, or numbers that no table has.
    static func ports(size: Int32, places: UInt32, free: UInt32) -> Int? {
        guard size == 8, places <= 1 << 24, free < places else { return nil }
        return Int(places - free - 1)
    }

    @Sendable static func livePath(_ pid: Int32) -> String? {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4 * Int(MAXPATHLEN)) { buffer in
            guard proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count)) > 0 else { return nil }
            return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    @Sendable static func liveUserName(_ id: UInt32) -> String? {
        var entry = passwd()
        var found: UnsafeMutablePointer<passwd>?
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 16_384) { buffer in
            guard getpwuid_r(id, &entry, buffer.baseAddress, buffer.count, &found) == 0,
                  let name = found?.pointee.pw_name else { return nil }
            return String(cString: name)
        }
    }
}

// MARK: - The table

/// Reads all processes and remembers an earlier reading of each for the rates. A value for one owner at a time:
/// keep it in an actor or on one queue.
public struct ProcessTable: Sendable {
    /// Seconds that must lie between two readings before they are compared. The numbers of a reading are not all
    /// taken at one moment, and over a very short time that error is most of the rate: a program at 100% showed
    /// 77 to 110% at 0.03 s. Below 0.5 s, the shortest interval of the Process Inspector (ProcessInterval), so
    /// that there every reading gives new rates, also one that comes a little early.
    public static let shortestSpan = 0.4

    private struct Known {
        var shortName: String
        var name: String
        var path: String?
        /// The program file as the numbers name it; nil while they are refused. And how many programs there were before.
        var program: UUID?
        var programs = 0
        /// The base: what the next rates are compared with, and when it was read.
        var usage: ProcessUsage?
        var time: Double
        /// #3201: the base is the root helper's, which is compared with its own answers only.
        var isHelped = false
        /// Who the program is to the kernel; nil: not asked yet.
        var uniqueID: UInt64?
        /// The rates shown last.
        var rates: ProcessRates?
        /// nil: not asked for, or refused, in the last reading.
        var switches: Switches?
    }

    /// The base of the context switches. They are read only while asked for, so they have one of their own.
    private struct Switches {
        var count: UInt64, time: Double, isHelped: Bool
        var rate: Double?
    }

    private let source: ProcessSource
    private var known: [ProcessIdentity: Known] = [:]
    private var users: [UInt32: String?] = [:]

    public init() { self.init(source: .live) }

    init(source: ProcessSource) { self.source = source }

    /// #3100: how many processes there are now, from the same list. nil when it could not be read.
    public static func count() -> Int? { ProcessSource.liveList()?.count }

    /// How many processes are remembered, for the test that ended ones are dropped.
    var knownCount: Int { known.count }

    /// All processes, in the kernel's order. nil when the list itself could not be read; nothing is forgotten then.
    ///
    /// The rates compare this reading with the process's base, an earlier reading, and this one is the next base.
    /// While the base is less than `shortestSpan` old, it stays and the rates shown last are shown again (none
    /// after a first reading). A process that is new, or that refused its numbers last time, gets a base and no
    /// rates. Everything else in a row is always from this reading.
    ///
    /// `reads`: what else is taken. What is not in it causes no call and is `notAsked` in every row. What is in it is
    /// read for all processes and not only for those on screen: which ones are on screen depends on the order, and
    /// that on this reading. For 1,333 processes `task` takes about 6 ms and `files` 10 ms.
    public mutating func read(_ reads: ProcessReads = []) -> [ProcessRow]? { read(reads, helped: nil) }

    /// #3201: `helper`: the root helper's newest answer, for the programs whose numbers macOS refuses and only for those. It must
    /// be from before this call: a program that got its pid only after the list was read is then not in it. For Process
    /// Inspector's window alone; whatever answers a ctl command, an extension or an agent calls `read(_:)`.
    package mutating func read(_ reads: ProcessReads, helped helper: ProcessHelperNumbers?) -> [ProcessRow]? {
        guard let records = source.list() else { return nil }
        let time = source.now(), date = source.date()
        let children = reads.contains(.children) ? Self.children(records) : nil
        // Built new each time, so whatever is no longer listed is forgotten.
        var next: [ProcessIdentity: Known] = [:]
        next.reserveCapacity(records.count)
        var rows: [ProcessRow] = []
        rows.reserveCapacity(records.count)

        for record in records {
            let before = known[record.id]
            let own = source.usage(record.id.pid)
            var helped: ProcessHelperNumbers.Program?, uniqueID = before?.uniqueID
            if own == nil, let program = helper?.program(record.id.pid) {
                uniqueID = uniqueID ?? source.uniqueID(record.id.pid)
                if program.uniqueID == uniqueID { helped = program }
            }
            let usage = own ?? helped?.usage, isHelped = helped != nil
            let taken = isHelped ? helper?.time ?? time : time
            var now: Known
            // The same process with another short name or another program file has started another program (exec), so its
            // path is new too. The same file started again does not show, nor one of the same name that refuses its numbers.
            if let before, before.shortName == record.shortName, !Self.isAnother(usage?.program, than: before.program) {
                now = before
            } else {
                let path = source.path(record.id.pid)
                now = Known(shortName: record.shortName, name: Self.name(short: record.shortName, path: path),
                            path: path, programs: before.map { $0.programs + 1 } ?? 0, usage: nil, time: time)
            }
            now.program = usage?.program ?? now.program
            // A clock that went back gives a negative time: not "too soon", or the base would stay for good.
            let base = before.flatMap { $0.isHelped == isHelped ? $0 : nil }
            if let base, base.usage != nil, usage != nil, (0..<Self.shortestSpan).contains(taken - base.time) {
                now.usage = base.usage
                now.time = base.time
                now.rates = base.rates
            } else {
                now.rates = Self.rates(from: base?.usage, to: usage, seconds: taken - (base?.time ?? taken))
                now.usage = usage
                now.time = taken
            }
            (now.isHelped, now.uniqueID) = (isHelped, uniqueID)
            var task = Self.answer(reads.contains(.task), record.id.pid, source.task)
            let isTaskHelped = isHelped && task == .refused
            if isTaskHelped, let helped { task = .given(helped.task) }
            now.switches = Self.switches(after: before?.switches, task.value?.switches, isTaskHelped ? taken : time, isTaskHelped)
            next[record.id] = now

            let age = date - record.id.started.timeIntervalSince1970
            rows.append(ProcessRow(
                id: record.id, parentPID: record.parentPID, userID: record.userID, user: userName(record.userID),
                state: Self.state(record.state, task.value), nice: record.nice, name: now.name, path: now.path,
                numbers: usage.map(Self.numbers),
                rates: now.rates, age: age >= 0 ? age : nil,
                children: children.map { $0[record.id.pid] ?? 0 }, task: task, switchRate: now.switches?.rate,
                openFiles: Self.answer(reads.contains(.files), record.id.pid, source.files),
                ports: Self.answer(reads.contains(.ports), record.id.pid, source.ports), program: now.programs,
                architecture: source.isAppleSilicon ? (record.isTranslated ? .rosetta : .apple) : .intel,
                isTraced: record.isTraced, isBackground: source.isBackground(record.id.pid),
                told: helped.map { ProcessToldTask(task: $0.task, time: taken) }))
        }
        known = next
        return rows
    }

    /// Only when both are known.
    private static func isAnother(_ now: UUID?, than before: UUID?) -> Bool {
        guard let now, let before else { return false }
        return now != before
    }

    private static func answer<Value>(_ isAsked: Bool, _ pid: Int32, _ ask: (Int32) -> Value?) -> ProcessAnswer<Value> {
        guard isAsked else { return .notAsked }
        return ask(pid).map { .given($0) } ?? .refused
    }

    /// The next base and the rate to show, by the rule of `read`. No rate from a counter or a clock that went back.
    private static func switches(after before: Switches?, _ count: UInt64?, _ time: Double, _ isHelped: Bool) -> Switches? {
        guard let count else { return nil }
        guard let before, before.isHelped == isHelped else { return Switches(count: count, time: time, isHelped: isHelped) }
        let seconds = time - before.time
        if (0..<shortestSpan).contains(seconds) { return before }
        let isRate = seconds > 0 && count >= before.count
        return Switches(count: count, time: time, isHelped: isHelped, rate: isRate ? Double(count - before.count) / seconds : nil)
    }

    /// What the list says is true of a stopped or an ended process; of all others it says "running".
    static func state(_ listed: ProcessState, _ task: ProcessTaskNumbers?) -> ProcessState? {
        switch listed {
        case .starting, .stopped, .zombie: return listed
        case .running, .sleeping, .unknown: return task.map { $0.running > 0 ? .running : .sleeping }
        }
    }

    /// How many children stand directly below each pid. As in `treeOrder`, a parent is never younger than its child.
    private static func children(_ records: [ProcessRecord]) -> [Int32: Int] {
        let all = Dictionary(records.map { ($0.id.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var count: [Int32: Int] = [:]
        for child in all.values where child.parentPID != child.id.pid {
            guard let parent = all[child.parentPID], !parent.id.isYounger(than: child.id) else { continue }
            count[parent.id.pid, default: 0] += 1
        }
        return count
    }

    private mutating func userName(_ id: UInt32) -> String? {
        if let name = users[id] { return name }
        let name = source.userName(id)
        users.updateValue(name, forKey: id)
        return name
    }

    // MARK: pure

    /// The kernel's short name, completed from the path when it was cut. The path alone would be wrong for a
    /// program started through a link, whose file has another name.
    static func name(short: String, path: String?) -> String {
        guard let file = path?.split(separator: "/").last else { return short }
        guard short.isEmpty || short.utf8.count >= 15 else { return short }
        // A cut through a letter of several bytes leaves U+FFFD at the end.
        var stem = Substring(short)
        while stem.last == "\u{FFFD}" { stem.removeLast() }
        return file.hasPrefix(stem) ? String(file) : short
    }

    static func numbers(_ usage: ProcessUsage) -> ProcessNumbers {
        func seconds(_ ticks: UInt64) -> Double { Double(ticks) * ProcSampler.machToNS / 1_000_000_000 }
        return ProcessNumbers(cpuSeconds: seconds(usage.cpuTicks),
                              memory: usage.memory, diskRead: usage.diskRead, diskWritten: usage.diskWritten,
                              systemSeconds: seconds(usage.systemTicks), peakMemory: usage.peakMemory,
                              residentMemory: usage.residentMemory,
                              energy: usage.energy.map { Double($0) / 1_000_000_000 }, fastSeconds: usage.fastTicks.map(seconds),
                              cycles: usage.cycles)
    }

    private static func power(from before: UInt64?, to now: UInt64?, seconds: Double) -> Double? {
        guard let before, let now, now >= before, seconds > 0 else { return nil }
        return Double(now - before) / 1_000_000_000 / seconds
    }

    /// nil without two readings, without time between them, and for a counter that went back (#3087: it was 0).
    static func rates(from before: ProcessUsage?, to now: ProcessUsage?, seconds: Double) -> ProcessRates? {
        guard let before, let now else { return nil }
        // #3201: nil for a number that one of the two does not have.
        func both<Value>(_ number: KeyPath<ProcessUsage, UInt64?>, _ use: (UInt64, UInt64) -> Value?) -> Value? {
            before[keyPath: number].flatMap { old in now[keyPath: number].flatMap { use(old, $0) } }
        }
        func wentBack(_ number: KeyPath<ProcessUsage, UInt64?>) -> Bool { both(number) { $1 < $0 } ?? false }
        func bytes(_ number: KeyPath<ProcessUsage, UInt64?>) -> Double? {
            both(number) { ProcSampler.byteRate(from: $0, to: $1, seconds: seconds) }
        }
        guard seconds > 0, now.cpuTicks >= before.cpuTicks, !wentBack(\.diskRead), !wentBack(\.diskWritten) else { return nil }
        // #3361
        let cycles: Double? = both(\.cycles) { $1 > $0 ? Double($1 - $0) : nil }
        let instructions: Double? = both(\.instructions) { $1 < $0 ? nil : Double($1 - $0) }
        return ProcessRates(
            cpu: ProcSampler.cpuRate(from: before.cpuTicks, to: now.cpuTicks, seconds: seconds),
            diskRead: bytes(\.diskRead), diskWritten: bytes(\.diskWritten),
            cpuSystem: now.systemTicks < before.systemTicks
                ? nil : ProcSampler.cpuRate(from: before.systemTicks, to: now.systemTicks, seconds: seconds),
            wakeups: both(\.wakeups) { $1 < $0 ? nil : Double($1 - $0) / seconds },
            memoryChange: both(\.memory) { Double($1) - Double($0) },
            power: power(from: before.energy, to: now.energy, seconds: seconds),
            instructionsPerCycle: cycles.flatMap { all in instructions.map { $0 / all } })
    }

    /// Each row under its parent, every row exactly once. Roots and siblings keep the order they came in, so
    /// sort first. A row is a root when its parent is missing, is younger than the row (the pid was given out
    /// again), or when the row itself is part of a loop.
    public static func treeOrder(_ rows: [ProcessRow]) -> [ProcessTreeRow] {
        // #3151: a pid can be there twice, while the row of an ended program stays for its second. The parent is the youngest
        // of them that is not younger than the child.
        var places = [Int32: Int](minimumCapacity: rows.count), twice: [Int32: [Int]] = [:]
        for place in rows.indices {
            let pid = rows[place].id.pid
            if let first = places[pid] { twice[pid, default: [first]].append(place) } else { places[pid] = place }
        }
        var parents: [Int?] = rows.map { row in
            if let all = twice[row.parentPID] {
                return all.filter { !rows[$0].id.isYounger(than: row.id) }.max { rows[$1].id.isYounger(than: rows[$0].id) }
            }
            guard let place = places[row.parentPID], !rows[place].id.isYounger(than: row.id) else { return nil }
            return place
        }

        // Follow each row upwards once; meeting the walk's own trail again is a loop, and its rows become roots.
        var walkOf = [Int](repeating: -1, count: rows.count)
        for start in rows.indices {
            var at: Int? = start
            while let place = at, walkOf[place] == -1 {
                walkOf[place] = start
                at = parents[place]
            }
            guard var place = at, walkOf[place] == start else { continue }
            while let up = parents[place] {
                parents[place] = nil
                place = up
            }
        }

        var children = [[Int]](repeating: [], count: rows.count)
        var open: [(place: Int, depth: Int)] = []
        for place in rows.indices.reversed() {      // reversed: `open` is taken from its end
            if let parent = parents[place] { children[parent].append(place) } else { open.append((place, 0)) }
        }
        var result: [ProcessTreeRow] = []
        result.reserveCapacity(rows.count)
        while let (place, depth) = open.popLast() {
            result.append(ProcessTreeRow(row: rows[place], depth: depth))
            for child in children[place] { open.append((child, depth + 1)) }
        }
        return result
    }
}
