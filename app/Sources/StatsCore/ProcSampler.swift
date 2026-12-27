// Top processes by CPU, memory and disk I/O via libproc — popup tables only, NOT a
// menu-bar hot path. Enumerates pids, reads per-process rusage (phys footprint
// + cpu time), and rates CPU as the time delta between samples (first sample
// has no CPU rate). Sampling every pid is ~1-2ms, so the poller runs this on a
// slow tier and only while a popup is open.

import Foundation
import Darwin

public struct ProcInfo: Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let cpu: Double          // 0...1 of one core-second per wall-second
    public let memory: UInt64       // phys_footprint bytes
    public var power: Double = 0     // top's relative energy-impact score (Activity Monitor "Energy")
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

public struct ProcSampler {
    // pid → (cumulative cpu nanoseconds, cumulative disk bytes read/written,
    //        wall time of that reading)
    private var prevCPU: [Int32: (ns: UInt64, read: UInt64, written: UInt64, t: Double)] = [:]
    private let now: () -> Double
    private let starts: StartReader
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
         pids: @escaping () -> [Int32] = ProcSampler.allPIDs) {
        self.now = now
        self.starts = starts
        self.pids = pids
    }

    /// Top `limit` by memory, by CPU and by disk I/O. One enumeration feeds all three.
    public mutating func sample(limit: Int = 5)
        -> (byCPU: [ProcInfo], byMemory: [ProcInfo], byDisk: [ProcInfo]) {
        let t = now()
        let began = starts.clock()
        let pids = self.pids()
        var infos = [ProcInfo]()
        infos.reserveCapacity(pids.count)
        var live = Set<Int32>()

        for pid in pids where pid > 0 {
            guard let ru = Self.rusage(pid) else { continue }
            live.insert(pid)
            let cpuNS = ru.ri_user_time &+ ru.ri_system_time
            var cpu = 0.0, dRead = 0.0, dWrite = 0.0
            if let prev = prevCPU[pid], t > prev.t {
                let dt = t - prev.t
                cpu = Self.cpuRate(from: prev.ns, to: cpuNS, seconds: dt)
                dRead = Self.byteRate(from: prev.read, to: ru.ri_diskio_bytesread, seconds: dt)
                dWrite = Self.byteRate(from: prev.written, to: ru.ri_diskio_byteswritten, seconds: dt)
            }
            prevCPU[pid] = (cpuNS, ru.ri_diskio_bytesread, ru.ri_diskio_byteswritten, t)
            infos.append(ProcInfo(pid: pid, name: Self.name(pid),
                                  cpu: max(0, cpu), memory: ru.ri_phys_footprint,
                                  diskRead: dRead, diskWrite: dWrite))
        }
        // Drop dead pids so the map doesn't grow unbounded.
        prevCPU = prevCPU.filter { live.contains($0.key) }

        let byMem = Array(infos.sorted { $0.memory > $1.memory }.prefix(limit))
        let byCPU = Array(infos.sorted { $0.cpu > $1.cpu }.prefix(limit))
        let byDisk = Self.topByDisk(infos, limit: limit)
        // One process is often in more than one list: each is asked once.
        var identities: [Int32: ProcessIdentity] = [:]
        for pid in Set((byCPU + byMem + byDisk).map(\.pid)) { identities[pid] = starts.identity(pid, began: began) }
        func identified(_ rows: [ProcInfo]) -> [ProcInfo] {
            rows.map { row in
                var row = row
                row.identity = identities[row.pid]
                return row
            }
        }
        return (identified(byCPU), identified(byMem), identified(byDisk))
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
