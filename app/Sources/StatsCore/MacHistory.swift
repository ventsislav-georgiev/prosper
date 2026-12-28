// #3123: the last 512 readings of the whole Mac, for graphs. One owner (`shared`), one timer.
//
// It samples only while somebody holds a token; the last release stops the timer and keeps the samples. The values come
// from the readers the menu bar uses (CPUReader, MemoryReader, DiskReader, NetworkReader, GPUReader, IOReportKit,
// BatteryReader), so there is one way to count.
//
// #3142: a sample is 280 bytes beside its cores, so 512 are 143 KB.
//
// A value that could not be read, or a rate with no usable reading before it, is nil: a gap, never 0.

import Foundation

/// #3138: the use of each core at one reading, in the order of `CPUSample.perCore`, and #3141 the system's part of it. Two
/// bytes each, so four a core, in steps of 0.0015 %: 512 readings of 32 cores are 512 x (8 + 32 + 128) = 86 KB.
public struct MacCores: Sendable, Equatable {
    private static let whole: Double = 65_534, none = UInt16.max
    /// First the use of each core, then the system's part of each.
    private let parts: [UInt16]

    /// nil: no core at all. A `system` of another length is not known.
    public init?(_ use: [Double], system: [Double] = []) {
        guard !use.isEmpty else { return nil }
        func pack(_ value: Double) -> UInt16 { value.isFinite && value >= 0 ? UInt16((min(1, value) * Self.whole).rounded()) : Self.none }
        let isSplit = system.count == use.count
        parts = use.map(pack) + use.indices.map { isSplit ? pack(min(system[$0], use[$0])) : Self.none }
    }
    public var count: Int { parts.count / 2 }
    /// 0...1; nil: that core gave no number, or there is none of that number.
    public subscript(_ place: Int) -> Double? {
        (0..<count).contains(place) ? unpack(parts[place]) : nil
    }
    /// #3141: 0...1 of the core, never more than its use; nil: not known.
    public func system(_ place: Int) -> Double? {
        self[place] == nil ? nil : unpack(parts[count + place])
    }
    private func unpack(_ part: UInt16) -> Double? { part == Self.none ? nil : Double(part) / Self.whole }
}

public struct MacSample: Sendable, Equatable {
    public let time: Date
    /// #3133: seconds on a clock nobody sets, which goes on while the Mac sleeps.
    public let steady: Double
    /// 0...1 of all cores. `cpuUser` is all that is neither system nor idle, so the two add up to `CPUSample.total`.
    public var cpuSystem: Double?, cpuUser: Double?
    /// Bytes.
    public var memoryUsed: Double?, swapUsed: Double?
    /// Bytes per second.
    public var diskRead: Double?, diskWrite: Double?
    /// #3137: bytes per second, all adapters together.
    public var netReceived: Double?, netSent: Double?
    /// #3137: 0...1, and bytes of the shared memory.
    public var gpu: Double?, gpuMemory: Double?
    /// #3138
    public var cores: MacCores?
    /// #3142: watts, as the chip itself counts them. The total has the memory too, where the chip tells it.
    public var powerCPU: Double?, powerGPU: Double?, powerANE: Double?, powerTotal: Double?
    /// #3142: 0...1, and the watts that go in; below 0: that come out. Read every tenth tick, and the same until the next.
    public var charge: Double?, batteryWatts: Double?

    public init(time: Date, steady: Double = 0, cpuSystem: Double? = nil, cpuUser: Double? = nil, memoryUsed: Double? = nil,
                swapUsed: Double? = nil, diskRead: Double? = nil, diskWrite: Double? = nil, netReceived: Double? = nil, netSent: Double? = nil,
                gpu: Double? = nil, gpuMemory: Double? = nil, cores: MacCores? = nil, powerCPU: Double? = nil, powerGPU: Double? = nil,
                powerANE: Double? = nil, powerTotal: Double? = nil, charge: Double? = nil, batteryWatts: Double? = nil) {
        self.time = time; self.steady = steady
        self.cpuSystem = cpuSystem; self.cpuUser = cpuUser
        self.memoryUsed = memoryUsed; self.swapUsed = swapUsed
        self.diskRead = diskRead; self.diskWrite = diskWrite
        self.netReceived = netReceived; self.netSent = netSent
        self.gpu = gpu; self.gpuMemory = gpuMemory
        self.cores = cores
        self.powerCPU = powerCPU; self.powerGPU = powerGPU; self.powerANE = powerANE; self.powerTotal = powerTotal
        self.charge = charge; self.batteryWatts = batteryWatts
    }
}

/// #3137: what is read only while a holder asks for it. #3138: `cores` come with the processor in any case, and are only kept.
public enum MacPart: Sendable { case network, gpu, cores, power, battery }

/// #3137: of the newest reading, what the samples do not keep.
public struct MacNow: Sendable, Equatable {
    /// nil: not read, or it failed.
    public var network: NetworkSample?
    /// When the bytes of `network` began to be counted.
    public var networkSince: Date?
    public var gpu: GPUSample?
    /// nil: it was never asked for. A reading that fails once does not make it go.
    public var hasGPU: Bool?
    /// #3138: of each core, as the reader last said; empty: not asked for yet.
    public var coreKinds: [CPUCoreKind?] = []
    /// #3142: nil: not asked for, it failed, or nothing shortly before it to compare with.
    public var power: PowerSample?
    /// #3142: nil: it never answered yet. As `hasGPU`, a reading that fails later does not make it go.
    public var hasPower: Bool?
    /// #3142: of the last tick that read it.
    public var battery: BatterySample?
    public var hasBattery: Bool?
    public init() {}
}

/// What a tick reads.
struct MacReaders {
    var cpu: () throws -> CPUSample
    var memory: () throws -> MemorySample
    var disk: () throws -> DiskSample
    var network: () throws -> NetworkSample = { throw StatsError.unavailable("network") }
    var gpu: () throws -> GPUSample = { throw StatsError.unavailable("GPU") }
    /// #3142: the first reading, and one after a break, is no answer yet: see `MacHistory.usable`.
    var power: () throws -> PowerSample = { throw StatsError.unavailable("power") }
    var battery: () throws -> BatterySample = { throw StatsError.unavailable("battery") }

    static func real() -> MacReaders {
        var cpu = CPUReader(frequency: false), memory = MemoryReader(), disk = DiskReader(smart: false)
        var network = NetworkReader(link: false, longest: MacHistory.longest), gpu = GPUReader(frameRate: false), battery = BatteryReader()
        // Made when it is first asked for: the main window never asks.
        var kit: IOReportKit?, isMade = false
        cpu.sampleFrequency = false
        return MacReaders(cpu: { try cpu.read() }, memory: { try memory.read() }, disk: { try disk.read() },
                          network: { try network.read() }, gpu: { try gpu.read() }, power: {
            if !isMade { (kit, isMade) = (IOReportKit(), true) }
            guard let now = kit?.read() else { throw StatsError.unavailable("power") }
            return now
        }, battery: { try battery.read() })
    }
}

/// `@unchecked Sendable`: what the lock guards is touched only under it, what `queue` owns only on it.
public final class MacHistory: @unchecked Sendable {
    public static let shared = MacHistory()
    public static let length = 512
    public static let interval: TimeInterval = 1
    /// More seconds than this between two readings (asleep, stopped) is a gap.
    static let longest: Double = 5
    /// The wall clock may drift this many seconds from the steady one between two readings; more is a jump, so a gap.
    static let drift: Double = 2
    /// #3142: the battery is read at each tenth tick: its own chip gives new numbers about once a minute.
    static let batteryEvery = 10

    /// While it lives the history samples. Released once, by `release()` or when it is dropped.
    public final class Token: Sendable {
        private let history: MacHistory, id: Int
        fileprivate init(_ history: MacHistory, _ id: Int) { self.history = history; self.id = id }
        public func release() { history.release(id) }
        deinit { history.release(id) }
    }

    typealias Told = @MainActor @Sendable () -> Void
    /// Starts calling the block on the queue, at once and then each interval; gives back what stops it.
    typealias Ticks = (DispatchQueue, @escaping @Sendable () -> Void) -> () -> Void
    private struct Holder { let parts: Set<MacPart>, told: Told? }

    private let queue = DispatchQueue(label: "prosper.mac-history", qos: .utility)
    private let ticks: Ticks, clock: () -> (steady: Double, date: Date), makeReaders: () -> MacReaders

    private let lock = NSLock()
    private var holders: [Int: Holder] = [:], nextID = 0
    private var run = 0                     // one more at each start and each stop
    private var stop: (() -> Void)?
    private var ring = RingBuffer<MacSample>(capacity: MacHistory.length)
    private var taken = 0, latest = MacNow()

    // Owned by `queue`.
    private var readers: MacReaders?
    private var lastRun = 0, last: (steady: Double, date: Date) = (0, .distantPast)
    /// #3142: when the power was last read; the battery as last read, and the ticks until it is read again.
    private var powerAt: Double?, battery: BatterySample?, batteryWait = 0
    /// #3142: a power reading takes 4 to 5 ms, so a chip that gives none is asked again only after a break or a new start.
    private var hadPower = false, isPowerNone = false

    init(ticks: @escaping Ticks = MacHistory.timer,
         clock: @escaping () -> (steady: Double, date: Date) = { (NetworkReader.monotonicSeconds(), Date()) },
         readers: @escaping () -> MacReaders = MacReaders.real) {
        self.ticks = ticks; self.clock = clock; self.makeReaders = readers
    }

    /// `parts`: what to read beside processor, memory and disks. `told` runs on the main thread after each new sample,
    /// never after the release.
    public func hold(_ parts: Set<MacPart> = [], told: (@MainActor @Sendable () -> Void)? = nil) -> Token {
        lock.withLock {
            let id = nextID
            nextID += 1
            holders[id] = Holder(parts: parts, told: told)
            if holders.count == 1 {
                run += 1
                let mine = run
                stop = ticks(queue) { [weak self] in self?.tick(mine) }
            }
            return Token(self, id)
        }
    }

    /// Oldest first, and how many were ever taken: the number of the last one.
    public func samples() -> (samples: [MacSample], taken: Int, latest: MacNow) { lock.withLock { (ring.snapshot(), taken, latest) } }

    private func release(_ id: Int) {
        // Dropped after the lock: its block may be the last owner of another token, whose end comes here too.
        let gone = lock.withLock { () -> Holder? in
            guard let gone = holders.removeValue(forKey: id) else { return nil }
            guard holders.isEmpty else { return gone }
            run += 1
            stop?()
            stop = nil
            return gone
        }
        withExtendedLifetime(gone) {}
    }

    private func tick(_ run: Int) {
        let asked: Set<MacPart>? = lock.withLock { run == self.run ? holders.values.reduce(into: []) { $0.formUnion($1.parts) } : nil }
        guard let asked else { return }
        if readers == nil { readers = makeReaders() }
        guard let readers else { return }
        let now = clock(), steady = now.steady - last.steady, wall = now.date.timeIntervalSince(last.date)
        let follows = lastRun == run && steady > 0 && steady <= Self.longest && abs(wall - steady) <= Self.drift
        lastRun = run
        last = now
        // Read even when the rate is not used: the next one compares with this.
        let cpu = try? readers.cpu(), memory = try? readers.memory(), disk = try? readers.disk()
        let network = asked.contains(.network) ? (try? readers.network()) : nil, gpu = asked.contains(.gpu) ? (try? readers.gpu()) : nil
        if !follows || !asked.contains(.power) { isPowerNone = false }
        let readsPower = asked.contains(.power) && !isPowerNone, given = readsPower ? (try? readers.power()) : nil
        let isPowerKnown = follows && powerAt.map { now.steady - $0 <= Self.longest } ?? false
        if given != nil { powerAt = now.steady }
        let power = isPowerKnown ? given.flatMap(Self.usable) : nil
        // A first reading says nothing yet about a Mac whose chip gives none.
        let isPowerTold = readsPower && (given == nil || isPowerKnown)
        if power != nil { hadPower = true }
        if isPowerTold, !hadPower { isPowerNone = true }
        let givesPower = hadPower
        readBattery(asked.contains(.battery) ? readers.battery : nil, isNew: !follows)
        let battery = battery
        var sample = MacSample(time: now.date, steady: now.steady, memoryUsed: memory.map { Double($0.used) }, swapUsed: memory.map { Double($0.swapUsed) })
        if follows, let cpu, cpu.isLoadKnown {
            sample.cpuSystem = cpu.system
            sample.cpuUser = max(0, cpu.total - cpu.system)
            if asked.contains(.cores) { sample.cores = MacCores(cpu.perCore, system: cpu.perCoreSystem) }
        }
        if follows, let disk {
            sample.diskRead = disk.isReadKnown ? disk.readBytesPerSec : nil
            sample.diskWrite = disk.isWriteKnown ? disk.writeBytesPerSec : nil
        }
        if follows, let network, network.isKnown {
            sample.netReceived = network.downloadBytesPerSec
            sample.netSent = network.uploadBytesPerSec
        }
        if let gpu {
            sample.gpu = gpu.isUseKnown ? gpu.utilization : nil
            sample.gpuMemory = gpu.isMemoryKnown ? Double(gpu.usedMemory) : nil
        }
        if let power {
            sample.powerCPU = Self.watts(power.cpuWatts)
            sample.powerGPU = Self.watts(power.gpuWatts)
            sample.powerANE = Self.watts(power.aneWatts)
            sample.powerTotal = Self.watts(power.totalWatts)
        }
        if let battery {
            sample.charge = (0...1).contains(battery.charge) ? battery.charge : nil
            // The reader says 0 W when it has no voltage or no current.
            let isKnown = battery.voltage.isFinite && battery.amperage.isFinite && battery.powerWatts.isFinite
            sample.batteryWatts = isKnown ? battery.powerWatts : nil
        }
        let told: [Int] = lock.withLock {
            guard run == self.run else { return [] }   // released during the reading: not kept
            (latest.network, latest.gpu) = (network, gpu)
            if network != nil, latest.networkSince == nil { latest.networkSince = now.date }
            if asked.contains(.gpu) { latest.hasGPU = gpu != nil || latest.hasGPU == true }
            if asked.contains(.cores), let cpu { latest.coreKinds = cpu.kinds }
            (latest.power, latest.battery) = (power, battery)
            if isPowerTold { latest.hasPower = givesPower }
            if asked.contains(.battery) { latest.hasBattery = battery != nil || latest.hasBattery == true }
            if !follows, !ring.isEmpty { add(MacSample(time: now.date, steady: now.steady)) }
            add(sample)
            return holders.filter { $0.value.told != nil }.map(\.key).sorted()
        }
        guard !told.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { for id in told { self?.told(id)?() } }
        }
    }

    /// #3142. A processor that has just read this used some energy: 0 W is a counter that stands still (an M4 Pro on macOS
    /// 27.2 has one for the processor, while that of the GPU goes on), and the total without it would be wrong.
    private static func usable(_ power: PowerSample) -> PowerSample? {
        let all = [power.cpuWatts, power.gpuWatts, power.aneWatts, power.dramWatts, power.totalWatts]
        return power.cpuWatts != 0 && all.contains { $0.isFinite && $0 > 0 } ? power : nil
    }
    private static func watts(_ value: Double) -> Double? { value.isFinite && value >= 0 ? value : nil }

    /// #3142, on `queue`. `read` nil: nobody asks. At the first tick, after a break and at every tenth from there.
    private func readBattery(_ read: (() throws -> BatterySample)?, isNew: Bool) {
        guard let read else {
            (battery, batteryWait) = (nil, 0)
            return
        }
        guard isNew || batteryWait == 0 else {
            batteryWait -= 1
            return
        }
        batteryWait = Self.batteryEvery - 1
        // One that has none of these is a battery beside the Mac (a UPS), which the reader also finds.
        battery = (try? read()).flatMap { $0.voltage.isFinite || $0.health.isFinite || $0.maxCapacity > 0 ? $0 : nil }
    }

    private func told(_ id: Int) -> Told? { lock.withLock { holders[id]?.told } }

    /// Under the lock.
    private func add(_ sample: MacSample) { ring.append(sample); taken += 1 }

    static func timer(_ queue: DispatchQueue, _ fire: @escaping @Sendable () -> Void) -> () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(100))
        timer.setEventHandler(handler: fire)
        timer.resume()
        return { timer.cancel() }
    }
}
