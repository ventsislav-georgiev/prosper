// CPU load via Mach `host_processor_info(PROCESSOR_CPU_LOAD_INFO)`.
//
// Per-core cumulative tick counters (user/system/idle/nice); load is the delta
// between two reads, so the FIRST read returns zeros (no prior baseline). The
// kernel hands back vm-allocated memory we must vm_deallocate every call.
//
// E/P split: SystemFacts gives the cluster sizes. On Apple Silicon the
// processor list is E-cores first, then P-cores (validated: E+P == logical in
// SystemFactsTests). `eFirst` is the calibration knob if a future SoC reorders.

import Foundation
import Darwin

/// #3138
public enum CPUCoreKind: Sendable { case performance, efficiency }

public struct CPUReader: StatsReader {
    private let facts: SystemFacts
    private let eFirst: Bool
    typealias Ticks = (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)
    private var prev: [Ticks] = []
    private var kinds: [CPUCoreKind?] = []
    // Reference type: residency state lives across reads. nil on Intel / when the
    // IOReport "CPU Stats" group or DVFS tables are unavailable → freq stays NaN.
    private let freq: CPUFrequency?
    /// The clock is a popup-only readout: the poller clears this while no popup is
    /// open so an idle tick skips the IOReport sample + delta (freq then reads NaN).
    public var sampleFrequency = true
    /// Test seam: called whenever a read samples the clock.
    nonisolated(unsafe) static var onFrequencySample: (() -> Void)?

    public init(facts: SystemFacts = .current, eCoresFirst: Bool = true, frequency: Bool = true) {
        self.facts = facts
        self.eFirst = eCoresFirst
        self.freq = frequency ? CPUFrequency() : nil
    }

    public mutating func read() throws -> CPUSample {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(statsHostPort, PROCESSOR_CPU_LOAD_INFO,
                                     &cpuCount, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info else { throw StatsError.machCall(kr) }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride))
        }

        let n = Int(cpuCount)
        let stride = Int(CPU_STATE_MAX)   // 4: user, system, idle, nice
        var cur = [Ticks]()
        cur.reserveCapacity(n)
        info.withMemoryRebound(to: UInt32.self, capacity: n * stride) { p in
            for c in 0..<n {
                let base = c * stride
                cur.append((p[base + Int(CPU_STATE_USER)],
                            p[base + Int(CPU_STATE_SYSTEM)],
                            p[base + Int(CPU_STATE_IDLE)],
                            p[base + Int(CPU_STATE_NICE)]))
            }
        }

        if kinds.count != n {
            kinds = Self.kinds(count: n, performance: facts.performanceCores, efficiency: facts.efficiencyCores, eFirst: eFirst)
        }
        let loadAvg = Self.loadAverage()
        let uptime = Self.uptimeSeconds()
        // Residency is a ratio over the interval — both readers share the same
        // tick cadence, so freq's delta window lines up with the load delta.
        var f: (e: Double, p: Double) = (.nan, .nan)
        if sampleFrequency { Self.onFrequencySample?(); f = freq?.read() ?? f }

        // First read: store baseline, report idle (no prior delta to rate).
        guard prev.count == n else {
            prev = cur
            return CPUSample(total: 0, performance: 0, efficiency: 0,
                             system: 0, user: 0, idle: 1,
                             perCore: Array(repeating: 0, count: n),
                             loadAverage: loadAvg, uptimeSeconds: uptime,
                             freqE: f.0, freqP: f.1, isLoadKnown: false, kinds: kinds)
        }
        let isLoadKnown = Self.isLoadKnown(from: prev, to: cur)
        let load = Self.load(from: prev, to: cur)
        prev = cur

        // Total busy = everything not idle (includes nice), matching Activity Monitor.
        let total = load.all > 0 ? (load.all - load.idle) / load.all : 0
        let (eLoad, pLoad) = clusterLoads(load.perCore)
        return CPUSample(
            total: max(0, min(1, total)),
            performance: pLoad,
            efficiency: eLoad,
            system: load.all > 0 ? load.system / load.all : 0,
            user: load.all > 0 ? load.user / load.all : 0,
            idle: load.all > 0 ? load.idle / load.all : 1,
            perCore: load.perCore,
            loadAverage: loadAvg, uptimeSeconds: uptime,
            freqE: f.0, freqP: f.1, isLoadKnown: isLoadKnown, kinds: kinds, perCoreSystem: load.perCoreSystem)
    }

    /// #3141: what each core did between two readings, 0...1 of its own time, all of it and the system's part; and the ticks
    /// of all cores together. A core that did not move did nothing.
    static func load(from before: [Ticks], to now: [Ticks])
        -> (perCore: [Double], perCoreSystem: [Double], user: Double, system: Double, idle: Double, all: Double) {
        var perCore: [Double] = [], perCoreSystem: [Double] = []
        perCore.reserveCapacity(now.count)
        perCoreSystem.reserveCapacity(now.count)
        var sumUser = 0.0, sumSys = 0.0, sumIdle = 0.0, sumTotal = 0.0
        for (a, b) in zip(before, now) {
            let du = Double(b.user &- a.user)
            let ds = Double(b.system &- a.system)
            let di = Double(b.idle &- a.idle)
            let dn = Double(b.nice &- a.nice)
            let busy = du + ds + dn
            let tot = busy + di
            perCore.append(tot > 0 ? busy / tot : 0)
            perCoreSystem.append(tot > 0 ? ds / tot : 0)
            sumUser += du; sumSys += ds; sumIdle += di; sumTotal += tot
        }
        return (perCore, perCoreSystem, sumUser, sumSys, sumIdle, sumTotal)
    }

    /// #3117: time has passed and no counter went back. The counters are 32 bits wide and start again at 0 when full, so
    /// "back" is a step of more than half of that.
    static func isLoadKnown(from before: [Ticks], to now: [Ticks]) -> Bool {
        guard before.count == now.count else { return false }
        var moved = false
        for (a, b) in zip(before, now) {
            for step in [b.user &- a.user, b.system &- a.system, b.idle &- a.idle, b.nice &- a.nice] {
                if step > UInt32.max / 2 { return false }
                if step > 0 { moved = true }
            }
        }
        return moved
    }

    /// 1/5/15-minute run-queue load averages via libc `getloadavg`.
    static func loadAverage() -> [Double] {
        var l = [Double](repeating: 0, count: 3)
        return getloadavg(&l, 3) == 3 ? l : []
    }

    /// Seconds since boot from `kern.boottime` (wall-clock delta).
    static func uptimeSeconds() -> Int {
        var bt = timeval(); var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &bt, &size, nil, 0) == 0, bt.tv_sec != 0 else { return 0 }
        return max(0, Int(time(nil) - bt.tv_sec))
    }

    /// #3138: which entry of the processor list is which kind of core. nil: the Mac names no kinds, or not this one.
    static func kinds(count: Int, performance p: Int, efficiency e: Int, eFirst: Bool) -> [CPUCoreKind?] {
        guard e > 0, p > 0, e + p <= count else { return Array(repeating: nil, count: count) }
        let slow = [CPUCoreKind?](repeating: .efficiency, count: e), fast = [CPUCoreKind?](repeating: .performance, count: p)
        let rest = [CPUCoreKind?](repeating: nil, count: count - e - p)
        return eFirst ? slow + fast + rest : fast + rest + slow
    }

    /// Average load of the E and P clusters from the per-core array.
    private func clusterLoads(_ perCore: [Double]) -> (efficiency: Double, performance: Double) {
        func avg(_ kind: CPUCoreKind) -> Double {
            let all = zip(perCore, kinds).filter { $0.1 == kind }.map(\.0)
            return all.isEmpty ? .nan : all.reduce(0, +) / Double(all.count)
        }
        return (avg(.efficiency), avg(.performance))
    }
}
