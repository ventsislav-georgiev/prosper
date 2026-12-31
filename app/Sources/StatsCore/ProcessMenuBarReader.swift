// #3440: the numbers of the whole Mac for the Process Inspector's item in the menu bar: only those its meters show, and none
// that `MacHistory` has just read for a window.

import Darwin
import Foundation

public enum ProcessMenuBarPart: Sendable, CaseIterable { case cpu, memory, disk, network, gpu, pressure, temperature }

/// nil: not asked for, not known yet, or refused. Then the graph has a gap, never 0.
public struct ProcessMenuBarSample: Sendable, Equatable {
    public var mac: MacSample
    /// 0...1: the part of the memory that macOS does not call free.
    public var pressure: Double?
    public init(_ mac: MacSample = MacSample(time: Date()), pressure: Double? = nil) { (self.mac, self.pressure) = (mac, pressure) }
}

/// Each makes a reader, which counts from its own first reading on.
struct ProcessMenuBarSources {
    var cpu: () -> () throws -> CPUSample = {
        var reader = CPUReader(frequency: false)
        return { try reader.read() }
    }
    var memory: () -> () throws -> MemorySample = {
        var reader = MemoryReader()
        return { try reader.read() }
    }
    var disk: () -> () throws -> DiskSample = {
        var reader = DiskReader(smart: false)
        return { try reader.read() }
    }
    var network: () -> () throws -> NetworkSample = {
        var reader = NetworkReader(link: false, longest: ProcessMenuBarReader.longest)
        return { try reader.read() }
    }
    var gpu: () -> () throws -> GPUSample = {
        var reader = GPUReader(frameRate: false)
        return { try reader.read() }
    }
    var heat: () -> () throws -> MacHeat = {
        let reader = TemperatureReader()
        return { reader.read(all: false, isNew: true) }
    }
    var pressure: () -> Double? = ProcessMenuBarReader.pressure
}

/// `@unchecked Sendable`: everything mutable is touched on `queue` only.
public final class ProcessMenuBarReader: @unchecked Sendable {
    /// More seconds than this between two readings (asleep, locked): a rate over them is none of now.
    static let longest: Double = 15
    /// The sensors take some milliseconds, and a temperature moves slowly.
    static let heatEvery: Double = 10
    /// A window's history has a reading each second.
    static let fresh: Double = 2

    private struct Kept<Sample> {
        var read: (() throws -> Sample)?, at = 0.0
        mutating func next(_ now: Double, _ make: () -> () throws -> Sample) -> Sample? {
            let follows = read != nil && now >= at && now - at <= ProcessMenuBarReader.longest
            let ask = follows ? read ?? make() : make()
            (read, at) = (ask, now)
            return try? ask()
        }
    }

    private let queue = DispatchQueue(label: "prosper.process-menu-bar", qos: .utility)
    private let sources: ProcessMenuBarSources, history: () -> MacSample?, clock: () -> Double
    private var cpu = Kept<CPUSample>(), memory = Kept<MemorySample>(), disk = Kept<DiskSample>()
    private var network = Kept<NetworkSample>(), gpu = Kept<GPUSample>(), heat = Kept<MacHeat>()
    private var hottest: (cpu: Double?, gpu: Double?) = (nil, nil), heatAt: Double?

    public convenience init() { self.init(ProcessMenuBarSources(), history: { MacHistory.shared.newest(within: Self.fresh) }) }

    init(_ sources: ProcessMenuBarSources, history: @escaping () -> MacSample?, clock: @escaping () -> Double = NetworkReader.monotonicSeconds) {
        (self.sources, self.history, self.clock) = (sources, history, clock)
    }

    /// Off the main thread, one after the other.
    public func read(_ parts: Set<ProcessMenuBarPart>) async -> ProcessMenuBarSample {
        await withCheckedContinuation { waiting in queue.async { waiting.resume(returning: self.take(parts)) } }
    }

    /// On `queue`. What a window's history has is taken from there; it has the network and the GPU only while a window shows them.
    func take(_ parts: Set<ProcessMenuBarPart>) -> ProcessMenuBarSample {
        let now = clock(), had = history()
        var mac = MacSample(time: Date(), steady: now), pressure: Double?
        if parts.contains(.cpu) {
            if let had, had.cpuSystem != nil, had.cpuUser != nil {
                (mac.cpuSystem, mac.cpuUser) = (had.cpuSystem, had.cpuUser)
            } else if let new = cpu.next(now, sources.cpu), new.isLoadKnown {
                (mac.cpuSystem, mac.cpuUser) = (new.system, max(0, new.total - new.system))
            }
        }
        if parts.contains(.memory) {
            mac.memoryUsed = had?.memoryUsed ?? memory.next(now, sources.memory).map { Double($0.used) }
        }
        if parts.contains(.disk) {
            if let had, had.diskRead != nil, had.diskWrite != nil {
                (mac.diskRead, mac.diskWrite) = (had.diskRead, had.diskWrite)
            } else if let new = disk.next(now, sources.disk) {
                (mac.diskRead, mac.diskWrite) = (new.isReadKnown ? new.readBytesPerSec : nil, new.isWriteKnown ? new.writeBytesPerSec : nil)
            }
        }
        if parts.contains(.network) {
            if let had, had.netReceived != nil, had.netSent != nil {
                (mac.netReceived, mac.netSent) = (had.netReceived, had.netSent)
            } else if let new = network.next(now, sources.network), new.isKnown {
                (mac.netReceived, mac.netSent) = (new.downloadBytesPerSec, new.uploadBytesPerSec)
            }
        }
        if parts.contains(.gpu) {
            if let had, had.gpu != nil || had.gpuMemory != nil {
                (mac.gpu, mac.gpuMemory) = (had.gpu, had.gpuMemory)
            } else if let new = gpu.next(now, sources.gpu) {
                (mac.gpu, mac.gpuMemory) = (new.isUseKnown ? new.utilization : nil, new.isMemoryKnown ? Double(new.usedMemory) : nil)
            }
        }
        if parts.contains(.temperature) {
            if let had, had.hottestCPU != nil || had.hottestGPU != nil {
                (mac.hottestCPU, mac.hottestGPU) = (had.hottestCPU, had.hottestGPU)
            } else {
                if heatAt.map({ now < $0 || now - $0 >= Self.heatEvery }) ?? true {
                    heatAt = now
                    let sensors = heat.next(now, sources.heat)?.sensors ?? []
                    hottest = (hottestTemp(sensors, "CPU"), hottestTemp(sensors, "GPU"))
                }
                (mac.hottestCPU, mac.hottestGPU) = hottest
            }
        }
        if parts.contains(.pressure) { pressure = sources.pressure() }
        return ProcessMenuBarSample(mac, pressure: pressure)
    }

    /// One call: macOS says how much of the memory is free, in percent.
    static func pressure() -> Double? {
        var free: Int32 = 0, size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_level", &free, &size, nil, 0) == 0, (0...100).contains(free) else { return nil }
        return Double(100 - free) / 100
    }
}
