// #3123: the last 512 readings of the whole Mac, for graphs. One owner (`shared`), one timer.
//
// It samples only while somebody holds a token; the last release stops the timer and keeps the samples. The values come
// from the readers the menu bar uses (CPUReader, MemoryReader, DiskReader, NetworkReader, GPUReader), so there is one way to count.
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

    public init(time: Date, steady: Double = 0, cpuSystem: Double? = nil, cpuUser: Double? = nil, memoryUsed: Double? = nil,
                swapUsed: Double? = nil, diskRead: Double? = nil, diskWrite: Double? = nil, netReceived: Double? = nil, netSent: Double? = nil,
                gpu: Double? = nil, gpuMemory: Double? = nil, cores: MacCores? = nil) {
        self.time = time; self.steady = steady
        self.cpuSystem = cpuSystem; self.cpuUser = cpuUser
        self.memoryUsed = memoryUsed; self.swapUsed = swapUsed
        self.diskRead = diskRead; self.diskWrite = diskWrite
        self.netReceived = netReceived; self.netSent = netSent
        self.gpu = gpu; self.gpuMemory = gpuMemory
        self.cores = cores
    }
}

/// #3137: what is read only while a holder asks for it. #3138: `cores` come with the processor in any case, and are only kept.
public enum MacPart: Sendable { case network, gpu, cores }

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
    public init() {}
}

/// What a tick reads.
struct MacReaders {
    var cpu: () throws -> CPUSample
    var memory: () throws -> MemorySample
    var disk: () throws -> DiskSample
    var network: () throws -> NetworkSample = { throw StatsError.unavailable("network") }
    var gpu: () throws -> GPUSample = { throw StatsError.unavailable("GPU") }

    static func real() -> MacReaders {
        var cpu = CPUReader(frequency: false), memory = MemoryReader(), disk = DiskReader(smart: false)
        var network = NetworkReader(link: false, longest: MacHistory.longest), gpu = GPUReader(frameRate: false)
        cpu.sampleFrequency = false
        return MacReaders(cpu: { try cpu.read() }, memory: { try memory.read() }, disk: { try disk.read() },
                          network: { try network.read() }, gpu: { try gpu.read() })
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
        let told: [Int] = lock.withLock {
            guard run == self.run else { return [] }   // released during the reading: not kept
            (latest.network, latest.gpu) = (network, gpu)
            if network != nil, latest.networkSince == nil { latest.networkSince = now.date }
            if asked.contains(.gpu) { latest.hasGPU = gpu != nil || latest.hasGPU == true }
            if asked.contains(.cores), let cpu { latest.coreKinds = cpu.kinds }
            if !follows, !ring.isEmpty { add(MacSample(time: now.date, steady: now.steady)) }
            add(sample)
            return holders.filter { $0.value.told != nil }.map(\.key).sorted()
        }
        guard !told.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { for id in told { self?.told(id)?() } }
        }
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
