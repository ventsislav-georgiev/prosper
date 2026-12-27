// Every process of the Mac, for the Process Inspector: the list, each process's numbers, their rates
// per second and the tree order. One reading is one sysctl for the list (everybody's processes) plus one
// proc_pid_rusage for each process; the kernel answers the second only for the user's own processes, the
// others keep their row with nil numbers. About 8 ms for 1,300 processes, so it belongs off the main thread.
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

/// What a process has used since it started, and its memory now.
public struct ProcessNumbers: Sendable, Equatable {
    public let cpuSeconds: Double
    public let memory: UInt64           // physical footprint, bytes
    public let diskRead: UInt64         // bytes
    public let diskWritten: UInt64      // bytes
}

/// The change per second since the last reading of the same process that was compared, which is at least
/// 0.4 s old. A reading that comes sooner shows the rates of the reading before it again.
public struct ProcessRates: Sendable, Equatable {
    public let cpu: Double              // 1.0 = one core
    public let diskRead: Double         // bytes per second
    public let diskWritten: Double      // bytes per second
}

public struct ProcessRow: Sendable, Equatable, Identifiable {
    public let id: ProcessIdentity
    public let parentPID: Int32
    public let userID: UInt32
    public let user: String?            // nil: this user id has no name
    public let state: ProcessState
    public let nice: Int32
    public let name: String
    public let path: String?
    public let numbers: ProcessNumbers? // nil: the kernel refuses them, which is not 0
    public let rates: ProcessRates?     // nil: nothing to compare with, or not for long enough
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
}

/// Counters as rusage gives them. CPU time stays in mach ticks, as `ProcSampler.cpuRate` wants it.
struct ProcessUsage: Sendable {
    var cpuTicks: UInt64
    var memory: UInt64
    var diskRead: UInt64
    var diskWritten: UInt64
}

struct ProcessSource: Sendable {
    var now: @Sendable () -> Double
    var list: @Sendable () -> [ProcessRecord]?
    var usage: @Sendable (Int32) -> ProcessUsage?
    var path: @Sendable (Int32) -> String?
    var userName: @Sendable (UInt32) -> String?

    static let live = ProcessSource(
        now: NetworkReader.monotonicSeconds, list: liveList,
        usage: { pid in newestUsage { liveUsage(pid, version: $0) } },
        path: livePath, userName: liveUserName)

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
            })
    }

    static func liveUsage(_ pid: Int32, version: Int32) -> Result<ProcessUsage, POSIXError> {
        // The kernel writes the whole struct where the pointer points, so it must be the struct itself
        // (see ProcSampler.rusage). Version 6 begins with the fields of version 4 and is the larger one.
        var info = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, version, $0) }
        }
        guard rc == 0 else { return .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM)) }
        return .success(ProcessUsage(cpuTicks: info.ri_user_time &+ info.ri_system_time, memory: info.ri_phys_footprint,
                                     diskRead: info.ri_diskio_bytesread, diskWritten: info.ri_diskio_byteswritten))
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
    private static let shortestSpan = 0.4

    private struct Known {
        var shortName: String
        var name: String
        var path: String?
        /// The base: what the next rates are compared with, and when it was read.
        var usage: ProcessUsage?
        var time: Double
        /// The rates shown last.
        var rates: ProcessRates?
    }

    private let source: ProcessSource
    private var known: [ProcessIdentity: Known] = [:]
    private var users: [UInt32: String?] = [:]

    public init() { self.init(source: .live) }

    init(source: ProcessSource) { self.source = source }

    /// How many processes are remembered, for the test that ended ones are dropped.
    var knownCount: Int { known.count }

    /// All processes, in the kernel's order. nil when the list itself could not be read; nothing is forgotten then.
    ///
    /// The rates compare this reading with the process's base, an earlier reading, and this one is the next base.
    /// While the base is less than `shortestSpan` old, it stays and the rates shown last are shown again (none
    /// after a first reading). A process that is new, or that refused its numbers last time, gets a base and no
    /// rates. Everything else in a row is always from this reading.
    public mutating func read() -> [ProcessRow]? {
        guard let records = source.list() else { return nil }
        let time = source.now()
        // Built new each time, so whatever is no longer listed is forgotten.
        var next: [ProcessIdentity: Known] = [:]
        next.reserveCapacity(records.count)
        var rows: [ProcessRow] = []
        rows.reserveCapacity(records.count)

        for record in records {
            let before = known[record.id]
            let usage = source.usage(record.id.pid)
            var now: Known
            // The same process with another short name has started another program (exec), so its path is new too.
            if let before, before.shortName == record.shortName {
                now = before
            } else {
                let path = source.path(record.id.pid)
                now = Known(shortName: record.shortName, name: Self.name(short: record.shortName, path: path),
                            path: path, usage: nil, time: time)
            }
            // A clock that went back gives a negative time: not "too soon", or the base would stay for good.
            if let before, before.usage != nil, usage != nil, (0..<Self.shortestSpan).contains(time - before.time) {
                now.usage = before.usage
                now.time = before.time
                now.rates = before.rates
            } else {
                now.rates = Self.rates(from: before?.usage, to: usage, seconds: time - (before?.time ?? time))
                now.usage = usage
                now.time = time
            }
            next[record.id] = now

            rows.append(ProcessRow(
                id: record.id, parentPID: record.parentPID, userID: record.userID, user: userName(record.userID),
                state: record.state, nice: record.nice, name: now.name, path: now.path,
                numbers: usage.map(Self.numbers),
                rates: now.rates))
        }
        known = next
        return rows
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
        ProcessNumbers(cpuSeconds: Double(usage.cpuTicks) * ProcSampler.machToNS / 1_000_000_000,
                       memory: usage.memory, diskRead: usage.diskRead, diskWritten: usage.diskWritten)
    }

    /// nil without two readings; 0 for a counter that went back or no time between them (ProcSampler's rule).
    static func rates(from before: ProcessUsage?, to now: ProcessUsage?, seconds: Double) -> ProcessRates? {
        guard let before, let now else { return nil }
        return ProcessRates(
            cpu: ProcSampler.cpuRate(from: before.cpuTicks, to: now.cpuTicks, seconds: seconds),
            diskRead: ProcSampler.byteRate(from: before.diskRead, to: now.diskRead, seconds: seconds),
            diskWritten: ProcSampler.byteRate(from: before.diskWritten, to: now.diskWritten, seconds: seconds))
    }

    /// Each row under its parent, every row exactly once. Roots and siblings keep the order they came in, so
    /// sort first. A row is a root when its parent is missing, is younger than the row (the pid was given out
    /// again), or when the row itself is part of a loop.
    public static func treeOrder(_ rows: [ProcessRow]) -> [ProcessTreeRow] {
        let places = Dictionary(rows.indices.map { (rows[$0].id.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var parents: [Int?] = rows.map { row in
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
