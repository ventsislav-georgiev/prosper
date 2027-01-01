// Tiered polling scheduler — the single clock for every module.
//
// One serial queue, one base-interval timer. Each module polls on its own tick
// divider (fast: CPU/RAM/Net/GPU every tick; slow: temps/power every
// `slowDivider` ticks — derived from the user's sensors interval; battery
// every 10) so cheap fast metrics stay responsive while expensive/slow-moving
// ones don't burn cycles. Only ENABLED modules instantiate readers and run.
// Popup-only readouts (ProcSampler's all-pid scan, the CPU clock, the
// voltage/current rails, the ping thread) run only while a popup is open.
//
// The timer fires on `queue`; snapshots are delivered on `deliverQueue` (main
// by default) so the UI never touches reader state. Stop tears the timer down
// fully (no idle wakeups when every menu-bar item is hidden).

import Foundation
import IOKit.ps
import Network
import os

public enum StatsModule: String, CaseIterable, Sendable {
    case cpu, memory, disk, network, gpu, power, sensors, battery

    /// Metric history series this module feeds (empty = not charted). Drives both
    /// which rings the poller allocates and what it snapshots each tick.
    public var historyKeys: [String] {
        switch self {
        case .cpu: ["cpu"]; case .memory: ["memory"]; case .gpu: ["gpu"]
        case .power: ["power"]
        // Network feeds two channels for the popover's dual up/down area chart.
        case .network: ["net.up", "net.down"]
        // Disk charts capacity (menu-bar sparkline) plus a mirrored read/write pair.
        case .disk: ["disk.used", "disk.read", "disk.write"]
        case .sensors, .battery: []
        }
    }
}

public struct StatsSnapshot: Sendable {
    public var cpu: CPUSample?
    public var memory: MemorySample?
    public var network: NetworkSample?
    public var disk: DiskSample?
    public var gpu: GPUSample?
    public var power: PowerSample?
    public var temperatures: [TempSensor]?
    public var powerSensors: [VISensor]?
    public var battery: BatterySample?
    public var topByCPU: [ProcInfo]?
    public var topByPower: [ProcInfo]?
    public var topByMemory: [ProcInfo]?
    /// Busiest processes by disk I/O this interval; empty (not nil) means "sampled,
    /// nothing is touching the disk right now".
    public var topByDisk: [ProcInfo]?
    /// #3240: only while the popup of the GPU is open. nil: nothing to compare with yet; `.missing`: this Mac does not tell.
    public var topByGPU: ProcessAnswer<[ProcInfo]>?
    public var topByNetwork: [NetProcInfo]?
    /// #3634: how old those of them are that are not this person's.
    public var networkOthers = NetOthers.alike
    public var netLatency: NetLatency?
    public var netLink: NetLinkInfo?
    /// Reachability history (oldest→newest); true = an ICMP echo round-tripped.
    public var connectivity: [Bool] = []
    /// Headline metric histories (oldest→newest), keyed cpu/memory/net.up/net.down/
    /// gpu/power. Carried on the snapshot so the UI reads a plain array on the main
    /// thread — no cross-queue `sync` hop into the poller during view rendering.
    public var histories: [String: [Double]] = [:]
    /// #3240: who was first at each point of a history, as long as that is. Empty while no popup is open.
    public var moments: [String: [StatsMoment?]] = [:]
    public init() {}

    /// The temperature shown as the Sensors headline (menu bar + popup big readout).
    /// `pinned` names a sensor the user chose; if it's present its value wins. With no
    /// pick we take the hottest LIVE sensor, skipping static calibration references
    /// (names containing "cal", e.g. "PMU tcal") that never move and would otherwise
    /// peg the readout — the "stuck at 52°" report. Falls back to the plain max if a
    /// machine somehow exposes only calibration sensors.
    public func headlineTemperature(pinned: String? = nil) -> Double? {
        guard let temps = temperatures, !temps.isEmpty else { return nil }
        if let pinned, let s = temps.first(where: { $0.name == pinned }) { return s.celsius }
        let live = temps.filter { !$0.name.lowercased().contains("cal") }
        return (live.isEmpty ? temps : live).map(\.celsius).max()
    }
}

public final class StatsPoller {
    public struct Config {
        public var baseInterval: TimeInterval = 1.0
        public var slowDivider: Int = 2       // temps/power
        public var batteryDivider: Int = 10
        public var historyLength: Int = 120
        /// Faster cadence used WHILE a popup is open, so the live process list and
        /// charts refresh quickly for inspection then drop back to `baseInterval` (the
        /// quiet background rate) on close. Floored against baseInterval so a user who
        /// already set a sub-1.5 s base never gets slowed down.
        public var activeInterval: TimeInterval = 1.0
        public init() {}
    }

    private let queue = DispatchQueue(label: "com.prosper.stats.poller", qos: .utility)
    private let deliverQueue: DispatchQueue
    private let config: Config
    private var timer: DispatchSourceTimer?
    /// Retained IOPS run-loop source (main run loop); nil when not observing.
    private var powerNotifySource: CFRunLoopSource?
    private var tick: UInt64 = 0

    private let enabled: Set<StatsModule>
    /// The module set this poller was created for (controller compares it to
    /// decide whether a config change needs a fresh poller).
    public var enabledSet: Set<StatsModule> { enabled }
    public var onSnapshot: ((StatsSnapshot) -> Void)?
    /// Set true while a popup is open: enables the popup-only readers (top-process
    /// scan, CPU clock, power rails, ping thread) AND reschedules the timer to the
    /// faster `activeInterval` (back to baseInterval on close). One call from the
    /// popover delegate drives all of it.
    private let procFlag = ManagedAtomicFlag()
    /// Set by the IOPS power-source notification (plug/unplug, charge step) so the
    /// next tick reads the battery even if it isn't a `batteryDivider` tick — the
    /// menu-bar bolt would otherwise keep the stale state for up to 10 intervals.
    private let battFlag = ManagedAtomicFlag()
    /// #3240: `module`: whose popup it is, for what only one of them shows.
    public func setPopupActive(_ on: Bool, module: StatsModule? = nil) {
        procFlag.set(on)
        queue.async { [self] in
            popupModule = on ? module : nil
            if popupModule != .gpu { gpuProc = nil; latest.topByGPU = nil }
            if popupModule != .network { netProc?.leave(); (latest.topByNetwork, latest.networkOthers) = (nil, .alike) }
            if !on { latest.moments = [:] }
            guard let timer else { return }   // not running/paused → nothing to reschedule
            // Latency/connectivity are popup-only, and a background ping thread sent
            // ~29k ICMP packets a day to 1.1.1.1. start() sends its first echo now.
            if on { ping?.start() } else { ping?.stop() }
            // Kick a sample at the instant of open so the ~1 s reader work (nettop, the first CPU rates)
            // starts now, not at the next background tick — which may be seconds away
            // if the user picked a slow update interval. Readers deliver via onUpdate.
            if on { poll() }
            let target = on ? Swift.min(config.activeInterval, config.baseInterval) : config.baseInterval
            guard abs(target - currentInterval) > 0.01 else { return }
            currentInterval = target
            timer.schedule(deadline: .now() + target, repeating: target, leeway: .milliseconds(100))
        }
    }
    private var currentInterval: TimeInterval = 0

    // Readers (only those for enabled modules are created).
    private var cpu: CPUReader?
    private var memory: MemoryReader?
    private var network: NetworkReader?
    private var disk: DiskReader?
    private var gpu: GPUReader?
    private var power: PowerReader?, hadWholeMac = false
    private var sensors: IOHIDSensors?
    private var powerSensors: PowerSensorReader?
    private var battery: BatteryReader?
    private var procs: ProcSampler?
    private var topProc: TopProcessReader?
    /// #3240: there only while the popup of the GPU is open. The programs with a connection are asked for in the registry,
    /// and nothing is asked of the others.
    private var gpuProc: GPUProcessReader?
    private var popupModule: StatsModule?
    private let makeGPUProc: () -> GPUProcessReader
    private var leaders: StatsLeaderBook
    private var lastReading: Double?
    private var ping: NetPingReader?
    private var netLink: NetLinkReader?
    /// #3634: reads only while the popup of the network is open.
    private var netProc: NetProcessReader?
    private let makeNetProc: () -> NetProcessReader
    /// Reachability while the ping thread is off (popup closed / first frame after
    /// open): event-driven, sends nothing.
    private var path: NWPathMonitor?
    private let pathUp = ManagedAtomicFlag()

    // Headline histories for charts. Mutated only on `queue`; read via history().
    private var histories: [String: RingBuffer<Double>] = [:]
    private var latest = StatsSnapshot()

    public convenience init(modules: Set<StatsModule>, config: Config = Config(), deliverQueue: DispatchQueue = .main) {
        self.init(modules: modules, config: config, deliverQueue: deliverQueue, gpuProc: { GPUProcessReader() })
    }

    init(modules: Set<StatsModule>, config: Config = Config(),
         deliverQueue: DispatchQueue = .main, gpuProc: @escaping () -> GPUProcessReader,
         netProc: @escaping () -> NetProcessReader = { NetProcessReader() }) {
        self.makeGPUProc = gpuProc
        self.makeNetProc = netProc
        self.leaders = StatsLeaderBook(length: config.historyLength)
        self.enabled = modules
        self.config = config
        self.deliverQueue = deliverQueue
        // Only ring the metrics an enabled module actually pushes — the per-tick
        // snapshot below is then proportional to what's on screen, not a fixed 6.
        for m in modules { for key in m.historyKeys {
            histories[key] = RingBuffer<Double>(capacity: config.historyLength)
        } }
    }

    /// #2808: `paused` starts it as setPaused(true) leaves it: readers built, no timer and no sample until
    /// setPaused(false).
    public func start(paused: Bool = false) {
        queue.async { [self] in
            guard !started else { return }
            started = true
            instantiateReaders()
            guard !paused else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            currentInterval = config.baseInterval
            t.schedule(deadline: .now(), repeating: config.baseInterval, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.poll() }
            timer = t
            t.resume()
        }
    }

    /// Display asleep / screen locked: cancel the tick timer and the ping thread but
    /// keep readers and histories, so resuming is cheap and the charts just show a
    /// gap. Resume polls immediately so the widgets are fresh on wake. Pausing a
    /// poller that never started (or was stopped) is a no-op; resuming one that is
    /// running is a no-op too.
    public func setPaused(_ paused: Bool) {
        queue.async { [self] in
            guard started, paused == (timer != nil) else { return }
            if paused {
                timer?.cancel(); timer = nil
                ping?.stop()
                netProc?.leave()
                return
            }
            let on = procFlag.get()
            let target = on ? Swift.min(config.activeInterval, config.baseInterval) : config.baseInterval
            currentInterval = target
            if on { ping?.start() }   // popup-only, see setPopupActive
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: target, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.poll() }
            timer = t
            t.resume()
        }
    }

    /// Between start() and stop(); a paused poller is still started. Touched on `queue`.
    private var started = false

    public func stop() {
        stopPowerSourceNotifications()   // callback holds an unowned self — kill it first
        queue.async { [self] in
            timer?.cancel(); timer = nil
            started = false
            procs = nil   // drop the pid cpu-time map
            gpuProc = nil
            topProc = nil
            ping?.stop(); ping = nil
            path?.cancel(); path = nil
            netProc?.leave(); netProc = nil; netLink = nil
        }
    }

    private func instantiateReaders() {
        if enabled.contains(.cpu) { cpu = CPUReader() }
        if enabled.contains(.memory) { memory = MemoryReader() }
        if enabled.contains(.network) {
            network = NetworkReader()
            // Started/stopped by setPopupActive: latency/connectivity are popup-only.
            ping = NetPingReader(historyLength: config.historyLength,
                                 interval: Swift.min(config.activeInterval, config.baseInterval))
            let m = NWPathMonitor()
            m.pathUpdateHandler = { [pathUp] p in pathUp.set(p.status == .satisfied) }
            m.start(queue: queue)
            path = m
            netLink = NetLinkReader()
        }
        if enabled.contains(.disk) { disk = DiskReader() }
        if enabled.contains(.gpu) { gpu = GPUReader() }
        // GPU's popup shows ANE utilization, derived from ANE power — so the
        // IOReport reader is created for GPU too, but its history is only pushed
        // when the Power module itself is enabled (see poll()).
        // #3146: the GPU alone needs no watts of the whole Mac.
        if enabled.contains(.power) || enabled.contains(.gpu) { power = PowerReader(whole: enabled.contains(.power)) }
        if enabled.contains(.sensors) { sensors = IOHIDSensors(); powerSensors = PowerSensorReader() }
        if enabled.contains(.battery) {
            battery = BatteryReader()
            startPowerSourceNotifications()
        }
    }

    /// Plug/unplug is an event, not a poll: without this the charging bolt keeps the
    /// stale state until the next `batteryDivider` tick (10 × the refresh interval).
    /// IOPS calls back on the main run loop; we only flag + kick a sample on `queue`.
    private func startPowerSourceNotifications() {
        guard powerNotifySource == nil else { return }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let poller = Unmanaged<StatsPoller>.fromOpaque(ctx).takeUnretainedValue()
            poller.battFlag.set(true)
            poller.queue.async { [weak poller] in
                guard let poller, poller.timer != nil else { return }
                poller.poll()
            }
        }, ctx)?.takeRetainedValue() else { return }
        powerNotifySource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
    }

    private func stopPowerSourceNotifications() {
        guard let src = powerNotifySource else { return }
        powerNotifySource = nil
        CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .defaultMode)
    }

    deinit { stopPowerSourceNotifications() }

    /// #3146: the point for the chart; nil: none. Where the whole Mac was told once, a reading without it is left out: the
    /// watts of the chip alone would look like a fall.
    static func charted(_ power: PowerSample, _ hadWholeMac: inout Bool) -> Double? {
        if power.wholeMacWatts != nil { hadWholeMac = true }
        return hadWholeMac ? power.wholeMacWatts : power.chipWatts
    }

    private func poll() {
        // While a popup is open, every tick is a "slow" tick so temps/power refresh
        // at the active cadence the moment the user is actually looking at them.
        let slow = procFlag.get() || tick % UInt64(max(1, config.slowDivider)) == 0
        let batt = battFlag.get() || tick % UInt64(max(1, config.batteryDivider)) == 0
        if batt { battFlag.set(false) }
        tick &+= 1
        leaders.beginTick()

        // The clock is popup-only; its IOReport sample is skipped on idle ticks.
        cpu?.sampleFrequency = procFlag.get()
        if cpu != nil, let s = try? cpu!.read() {
            latest.cpu = s; push("cpu", s.total)
        }
        if memory != nil, let s = try? memory!.read() {
            latest.memory = s; push("memory", s.usedFraction)
        }
        if network != nil, let s = try? network!.read() {
            latest.network = s
            push("net.up", s.uploadBytesPerSec); push("net.down", s.downloadBytesPerSec)
            latest.netLatency = ping?.latest()
                ?? NetLatency(latencyMs: .nan, jitterMs: .nan, reachable: pathUp.get())
            if let c = ping?.connectivity() { latest.connectivity = c }
            // netLink recomputes off-queue (CoreWLAN RSSI can block ~tens of ms) and
            // we read its cache here — never blocks this serial tick. POPUP-GATED:
            // its refresh also owns the public-IP fetch (api.country.is), and an idle
            // menu-bar app must make no third-party requests — link details are only
            // shown in the popup anyway.
            if procFlag.get() { netLink?.refresh(interface: s.interfaceName) }
            latest.netLink = netLink?.latest()
        }
        if disk != nil, let s = try? disk!.read() {
            latest.disk = s
            push("disk.used", s.usedFraction)
            push("disk.read", s.readBytesPerSec); push("disk.write", s.writeBytesPerSec)
        }
        if gpu != nil, let s = try? gpu!.read() {
            latest.gpu = s; push("gpu", s.utilization)
        }
        // IOReport is charted only when the Power module is on; with Power off its
        // sole consumer is the popup's ANE row (GPU module) — skip the read entirely
        // while no popup is open so an idle tick does no IOReport work.
        if slow, enabled.contains(.power) || procFlag.get(), let p = power?.read() {
            latest.power = p
            if enabled.contains(.power), let watts = Self.charted(p, &hadWholeMac) { push("power", watts) }
        }
        if slow {
            // exelban/stats parity: their default list is the NAMED SMC set only
            // (per-core CPU/GPU tables gated by chip generation + Airflow/NAND/
            // Battery/Airport); the raw HID list ("PMU tcal", "PMU tdie 28", …) is
            // behind a default-off toggle there — it's noise once the named rows
            // resolve. Keep HID as the fallback so an unknown future chip (no
            // generation table) still shows die temps instead of an empty pane.
            let temps = TempSensor.all(smc: powerSensors?.temperatures() ?? []) { sensors?.read() ?? [] }
            // Aggregates first: Average/Hottest CPU/GPU lead the popup list.
            if !temps.isEmpty { latest.temperatures = tempAggregates(temps) + temps }
        }
        // Voltage/current rails are popup-only (temps above feed the menu bar).
        if slow, procFlag.get() {
            Self.onPowerRailsRead?()
            if let vi = powerSensors?.read(), !vi.isEmpty { latest.powerSensors = vi }
        }
        if batt, battery != nil, let b = try? battery!.read() {
            latest.battery = b
        }
        // While a popup is open (and at the faster activeInterval), refresh the
        // process lists every tick. CPU and energy come from TopProcessReader, which adds
        // root-owned daemons (mds, WindowServer) by the numbers of their groups — libproc
        // can't read them unprivileged. Memory stays on the libproc ProcSampler: it's exact for the
        // user apps that actually dominate RAM, and the root daemons it misses are
        // tiny on the memory axis. Disk I/O rides the same libproc sample (the
        // rusage record it already reads carries the ri_diskio_* counters),
        // so it costs one extra delta per pid and no extra syscall.
        if procFlag.get() {
            if procs == nil { procs = ProcSampler() }
            let sampled = procs!.sample(limit: 5)
            latest.topByMemory = sampled.byMemory
            latest.topByDisk = sampled.byDisk
            if topProc == nil {
                topProc = TopProcessReader()
                topProc!.onUpdate = { [weak self] in self?.deliverProcUpdate() }
            }
            // The first 5 by CPU and the first 5 by energy; each list is trimmed to its own below.
            topProc!.refresh(sampled.reading, limit: 5)
            // #3240: the histories got their points of this tick above.
            let taken = sampled.reading.time
            leaders.note(reading: taken, time: Date())
            leaders.name("memory", reading: taken, StatsLeader.first(sampled.byMemory.first) { Double($0.memory) })
            // Of the first reading after a pause the rates are the mean of that pause.
            if Self.isOfNow(taken, after: lastReading) {
                leaders.name("disk.write", reading: taken, StatsLeader.first(sampled.byDisk.first, \.diskTotal))
            }
            lastReading = taken
            if enabled.contains(.gpu), popupModule == .gpu {
                if gpuProc == nil {
                    gpuProc = makeGPUProc()
                    gpuProc!.onUpdate = { [weak self] in self?.deliverProcUpdate() }
                }
                gpuProc!.refresh(reading: taken)
            }
            takeLists()
            if enabled.contains(.network), popupModule == .network {
                if netProc == nil {
                    netProc = makeNetProc()
                    netProc!.onUpdate = { [weak self] in self?.deliverProcUpdate() }
                }
                netProc!.refresh(limit: 8)
            }
            takeNetwork()
        }

        deliver()
    }

    /// Snapshot the rings onto the delivered value (so the UI never reaches back into
    /// `queue`) and hand it to the delivery queue. Small (≤120 Doubles × 6 keys).
    /// Must run on `queue`.
    private func deliver() {
        latest.histories = histories.mapValues { $0.snapshot() }
        if procFlag.get() {
            latest.moments = Dictionary(uniqueKeysWithValues: StatsLeaderBook.keys.compactMap { key in
                histories[key].map { (key, leaders.moments(key, count: $0.count)) }
            })
        }
        let snap = latest
        deliverQueue.async { [onSnapshot] in onSnapshot?(snap) }
    }

    /// Whether a rate between these two readings is one of now, as TopProcessReader has it.
    static func isOfNow(_ taken: Double, after last: Double?) -> Bool {
        last.map { (0...TopProcessReader.longestSpan).contains(taken - $0) } ?? false
    }

    /// What the readers with a queue of their own have ready, which can be of the tick before. On `queue`.
    private func takeLists() {
        if let (rows, taken) = topProc?.taken(), !rows.isEmpty {    // empty until two samples can be compared
            latest.topByCPU = Array(rows.prefix(5))                 // already cpu-sorted
            let byPower = ProcInfo.byEnergy(rows, limit: 5)
            latest.topByPower = byPower
            leaders.name("cpu", reading: taken, StatsLeader.first(rows.first, \.cpu))
            leaders.name("power", reading: taken, StatsLeader.first(byPower.first, \.energyShown, isScore: byPower.first?.watts == nil))
        }
        if let (answer, taken) = gpuProc?.taken() {
            latest.topByGPU = answer
            leaders.name("gpu", reading: taken, StatsLeader.first(answer.value?.first, \.gpu))
        }
    }

    private func takeNetwork() {
        guard popupModule == .network, let netProc else { return }
        (latest.topByNetwork, latest.networkOthers) = netProc.latest()
    }

    /// Called (off-queue) by the process/network readers the instant their async
    /// sample lands. Pulls the fresh caches into `latest` and delivers immediately so
    /// a just-opened popup fills in ~1 s after open instead of waiting a poll tick.
    private func deliverProcUpdate() {
        queue.async { [self] in
            guard procFlag.get() else { return }   // popup closed mid-flight → drop
            takeLists()
            takeNetwork()
            deliver()
        }
    }

    /// Test seam (#2808): the tick timer exists, so the poller is started and not paused.
    var ticking: Bool { queue.sync { timer != nil } }

    /// Test seam: called whenever a tick reads the power rails.
    nonisolated(unsafe) static var onPowerRailsRead: (() -> Void)?

    private func push(_ key: String, _ value: Double) {
        guard histories[key] != nil else { return }
        histories[key]?.append(value)
        leaders.pushed(key)
    }

    /// Thread-safe snapshot of a metric's history (call from any queue).
    public func history(_ key: String) -> [Double] {
        queue.sync { histories[key]?.snapshot() ?? [] }
    }
}

/// Thread-safe boolean flag (popup open/closed). `OSAllocatedUnfairLock` owns the
/// state behind a stable heap pointer — avoids the `os_unfair_lock`-as-stored-var
/// move hazard for zero contention.
final class ManagedAtomicFlag: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    func set(_ v: Bool) { lock.withLock { $0 = v } }
    func get() -> Bool { lock.withLock { $0 } }
}
