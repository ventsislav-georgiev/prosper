// Top processes by memory and disk I/O via libproc — popup tables only, NOT a
// menu-bar hot path. Enumerates pids, reads per-process rusage (phys footprint,
// disk bytes, cpu time), and rates the disk as the delta between samples (the first
// sample has no rate). TopProcessReader makes the CPU and energy lists of the same reading.
// Measured with 1,486 processes (#3239, medians of 2 x 25): a sample 5.2 and 5.5 ms,
// where naming each of them made it 6.8 and 7.9; the CPU and energy lists 2.1 ms more, on their own queue.
// So the poller runs this only while a popup is open.
// #3240: version 6 of the numbers (energy, fast cores) instead of version 4 is about 1 ms more a sample, with 1,550 processes.

import Foundation
import Darwin

public struct ProcInfo: Sendable, Equatable {
    public let pid: Int32
    public internal(set) var name: String
    public let cpu: Double          // 0...1 of one core-second per wall-second
    public let memory: UInt64       // phys_footprint bytes
    public var power: Double = 0     // the relative energy-impact score (Activity Monitor "Energy")
    // Per-process disk I/O, delta'd out of rusage_info_v4's cumulative `ri_diskio_*`
    // counters exactly the way `cpu` is delta'd out of cumulative CPU time. Rates
    // rather than raw counters, so the popup column formats through the same
    // `StatsFormat.rateMenu` the network table uses.
    public var diskRead: Double = 0     // bytes/sec
    public var diskWrite: Double = 0    // bytes/sec
    public var diskTotal: Double { diskRead + diskWrite }
    /// #3029: the process this row was sampled from. nil: its start time could not be read, or another process may
    /// have taken the pid while the sample was read.
    public var identity: ProcessIdentity? = nil
    /// #3240: what it uses now. nil: not told; then it is so for each row of the list, and `power` counts.
    public var watts: Double? = nil
    /// 0...1: the part of its CPU time since its start that was on the fast cores. nil: not told, or the Mac has one kind.
    public var fastShare: Double? = nil
    /// 0...1 of the whole GPU.
    public var gpu: Double = 0
    /// What the list of energy is sorted by and shows.
    public var energyShown: Double { watts ?? power }

    static func byEnergy(_ rows: [ProcInfo], limit: Int) -> [ProcInfo] { Array(rows.sorted { $0.energyShown > $1.energyShown }.prefix(limit)) }
}

/// #3029: which process a sampled pid was. Asked only for the rows a list shows, right after the sample: two calls to
/// the kernel, about 7 µs a row, where the list of all processes costs 500 µs.
struct StartReader: Sendable {
    /// Mach ticks, the clock of `startTicks`. Not the wall clock: that one can be set back while a sample is read.
    var clock: @Sendable () -> UInt64
    var start: @Sendable (Int32) -> ProcessIdentity?
    var startTicks: @Sendable (Int32) -> UInt64?

    static let live = StartReader(clock: { mach_absolute_time() }, start: liveStart,
                                  startTicks: { ProcSampler.rusage($0)?.ri_proc_start_abstime })

    /// The process that had `pid` since before `began`, the moment before the sample. nil for a younger one: the
    /// sampled one may have ended and left it the pid. `startTicks` is asked last: when that process is old enough,
    /// nobody else had the pid at `start` either.
    func identity(_ pid: Int32, began: UInt64) -> ProcessIdentity? {
        guard let identity = start(pid), let ticks = startTicks(pid), ticks <= began else { return nil }
        return identity
    }

    /// The same record `KillProcessSupport.startTime` compares with. nil for a gone pid and for other users' processes.
    @Sendable static func liveStart(_ pid: Int32) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              let seconds = Int(exactly: info.pbi_start_tvsec),
              let rest = Int32(exactly: info.pbi_start_tvusec) else { return nil }
        return ProcessIdentity(pid: pid, startSeconds: seconds, startMicroseconds: rest)
    }
}

/// #3239: what one sample read of every process, for the CPU and energy lists.
public struct ProcReading: Sendable {
    struct Own: Sendable {
        let started: UInt64         // mach ticks; with the pid it names one process
        let cpuTicks: UInt64
        let idleWakeups: UInt64
        // #3240, nil: not told.
        var energy: UInt64? = nil       // nanojoules
        var fastTicks: UInt64? = nil    // counted in cpuTicks too
    }
    let time: Double
    /// Mach ticks, the moment before the list was read.
    let began: UInt64
    var own: [Int32: Own] = [:]
    /// Those whose numbers macOS refuses: the programs of other users, and the kernel (pid 0).
    var silent: [Int32] = []
}

public struct ProcSampler {
    // pid → (its start, cumulative disk bytes read/written, wall time of that reading)
    private var prevDisk: [Int32: (started: UInt64, read: UInt64, written: UInt64, t: Double)] = [:]
    private let now: () -> Double
    private let starts: StartReader
    private let names: (Int32) -> String
    private let pids: () -> [Int32]

    // proc_pid_rusage reports ri_user_time/ri_system_time in MACH time units, not
    // nanoseconds — on Apple Silicon a tick is 125/3 ≈ 41.67 ns, so treating the raw
    // value as ns undercounts CPU ~42×. Convert with the machine's timebase (numer/
    // denom == 1 on Intel, so this is a no-op there).
    static let machToNS: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb.denom == 0 ? 1 : Double(tb.numer) / Double(tb.denom)
    }()

    /// Cumulative CPU time (mach ticks) → core-seconds per wall-second.
    /// Pure so a test can pin the timebase conversion (one busy core for `dt` ⇒ ~1.0).
    /// `now < prev` is a recycled pid, as in `byteRate`: 0.
    static func cpuRate(from prev: UInt64, to now: UInt64, seconds dt: Double) -> Double {
        guard dt > 0, now >= prev else { return 0 }
        return (Double(now - prev) * machToNS / 1_000_000_000) / dt
    }

    /// Cumulative byte counter → bytes/sec. `now < prev` means the counter went
    /// backwards, which only happens when a pid was recycled onto a new process
    /// between samples — report 0 rather than a wrapped-around exabyte spike.
    static func byteRate(from prev: UInt64, to now: UInt64, seconds dt: Double) -> Double {
        guard dt > 0, now >= prev else { return 0 }
        return Double(now - prev) / dt
    }

    /// Busiest `limit` processes by combined read+write rate. Processes doing no I/O
    /// this interval are dropped — a table of idle daemons at 0 B/s is noise.
    static func topByDisk(_ infos: [ProcInfo], limit: Int) -> [ProcInfo] {
        Array(infos.filter { $0.diskTotal > 0 }
                   .sorted { $0.diskTotal > $1.diskTotal }
                   .prefix(limit))
    }

    public init(now: @escaping () -> Double = NetworkReader.monotonicSeconds) {
        self.init(now: now, starts: .live)
    }

    init(now: @escaping () -> Double = NetworkReader.monotonicSeconds, starts: StartReader,
         pids: @escaping () -> [Int32] = ProcSampler.allPIDs,
         names: @escaping (Int32) -> String = ProcSampler.name) {
        self.names = names
        self.now = now
        self.starts = starts
        self.pids = pids
    }

    /// Top `limit` by memory and by disk I/O, and what TopProcessReader needs. One enumeration feeds all.
    public mutating func sample(limit: Int = 5)
        -> (byMemory: [ProcInfo], byDisk: [ProcInfo], reading: ProcReading) {
        let t = now()
        let began = starts.clock()
        let pids = self.pids()
        var infos = [ProcInfo]()
        infos.reserveCapacity(pids.count)
        var reading = ProcReading(time: t, began: began)
        reading.own.reserveCapacity(pids.count)

        for pid in pids where pid >= 0 {
            guard pid > 0, let (ru, isNewest) = Self.newest(pid) else {
                reading.silent.append(pid)
                continue
            }
            let started = ru.ri_proc_start_abstime
            reading.own[pid] = ProcReading.Own(started: started, cpuTicks: ru.ri_user_time &+ ru.ri_system_time,
                                               idleWakeups: ru.ri_pkg_idle_wkups,
                                               energy: isNewest && ProcessSource.liveCountsEnergy ? ru.ri_energy_nj : nil,
                                               fastTicks: isNewest && ProcessSource.liveHasFastCores ? ru.ri_user_ptime &+ ru.ri_system_ptime : nil)
            var dRead = 0.0, dWrite = 0.0
            if let prev = prevDisk[pid], prev.started == started, t > prev.t {
                let dt = t - prev.t
                dRead = Self.byteRate(from: prev.read, to: ru.ri_diskio_bytesread, seconds: dt)
                dWrite = Self.byteRate(from: prev.written, to: ru.ri_diskio_byteswritten, seconds: dt)
            }
            prevDisk[pid] = (started, ru.ri_diskio_bytesread, ru.ri_diskio_byteswritten, t)
            infos.append(ProcInfo(pid: pid, name: "", cpu: 0, memory: ru.ri_phys_footprint,
                                  diskRead: dRead, diskWrite: dWrite))
        }
        // Drop dead pids so the map doesn't grow unbounded.
        prevDisk = prevDisk.filter { reading.own[$0.key] != nil }

        let byMem = Array(infos.sorted { $0.memory > $1.memory }.prefix(limit))
        let byDisk = Self.topByDisk(infos, limit: limit)
        // Only the rows shown are named. One process is often in both lists: each is asked once. The name comes first:
        // when the process that has the pid after it is older than the sample, it was the one sampled and named.
        var known: [Int32: (name: String, identity: ProcessIdentity?)] = [:]
        for pid in Set((byMem + byDisk).map(\.pid)) {
            let name = names(pid), identity = starts.identity(pid, began: began)
            known[pid] = (identity == nil ? "pid \(pid)" : name, identity)
        }
        func identified(_ rows: [ProcInfo]) -> [ProcInfo] {
            rows.map { row in
                guard let known = known[row.pid] else { return row }
                var row = row
                (row.name, row.identity) = known
                return row
            }
        }
        return (identified(byMem), identified(byDisk), reading)
    }

    // MARK: libproc

    static func allPIDs() -> [Int32] {
        let cap = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard cap > 0 else { return [] }
        let count = Int(cap) / MemoryLayout<Int32>.stride
        var buf = [Int32](repeating: 0, count: count)
        let n = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &buf, cap)
        guard n > 0 else { return [] }
        let actual = Int(n) / MemoryLayout<Int32>.stride
        return Array(buf.prefix(actual))
    }

    /// #3240: version 6 has the energy and the fast cores too, in the one call for each process. A kernel that does not know
    /// it says EINVAL and is asked for version 4, whose fields version 6 begins with; one that refuses is not asked twice.
    static func newest(_ pid: Int32) -> (info: rusage_info_v6, isNewest: Bool)? {
        var info = rusage_info_v6()
        func ask(_ version: Int32) -> Int32 {
            withUnsafeMutablePointer(to: &info) { p in
                p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, version, $0) }
            }
        }
        if ask(RUSAGE_INFO_V6) == 0 { return (info, true) }
        return errno == EINVAL && ask(RUSAGE_INFO_V4) == 0 ? (info, false) : nil
    }

    static func rusage(_ pid: Int32) -> rusage_info_v4? {
        // proc_pid_rusage writes the whole rusage_info_v4 into the storage the
        // buffer points at — so it must point at `info`, NOT at a pointer slot.
        // (Passing &someRawPointer smashes the stack: ~200 bytes into 8.)
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return rc == 0 ? info : nil
    }

    static func name(_ pid: Int32) -> String {
        var buf = [UInt8](repeating: 0, count: 256)   // 2*MAXCOMLEN-ish
        let n = buf.withUnsafeMutableBytes { proc_name(pid, $0.baseAddress, UInt32($0.count)) }
        guard n > 0 else { return "pid \(pid)" }
        if let nul = buf.firstIndex(of: 0) { buf.removeSubrange(nul...) }
        return String(decoding: buf, as: UTF8.self)
    }
}

extension ProcessIdentity {
    /// #3369: the program that has this number now. nil for a gone pid and for other users' processes.
    @Sendable package static func now(_ pid: Int32) -> ProcessIdentity? { StartReader.liveStart(pid) }
}
