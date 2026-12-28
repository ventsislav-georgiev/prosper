// #3146: the one reader of power, for System Stats and System Information: the watts of the whole Mac from the SMC, beside
// those of the parts of the chip where its own counters move.
//
// PSTR is commonly read as the whole Mac (exelban/stats names it so too); Apple documents neither key. On an M4 Pro on its
// adapter it follows PDTR, what comes in from there. The SMC is only read here, never written.

import Foundation
import SMCKit

/// Watts. nil: this Mac does not tell it, or not now; never 0 for that.
public struct PowerSample: Sendable, Equatable {
    public let cpuWatts: Double?, gpuWatts: Double?
    /// The neural engine and the memory.
    public let aneWatts: Double?, dramWatts: Double?
    /// Never less than its parts together: they are an average since the last reading, this is one moment.
    public let wholeMacWatts: Double?
    /// What comes in from the power adapter; nil without one.
    public let adapterWatts: Double?

    /// What is no number, and what is below 0, is not told.
    public init(cpuWatts: Double? = nil, gpuWatts: Double? = nil, aneWatts: Double? = nil, dramWatts: Double? = nil,
                wholeMacWatts: Double? = nil, adapterWatts: Double? = nil) {
        func told(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
        self.cpuWatts = told(cpuWatts); self.gpuWatts = told(gpuWatts)
        self.aneWatts = told(aneWatts); self.dramWatts = told(dramWatts)
        let parts = [cpuWatts, gpuWatts, aneWatts, dramWatts].compactMap(told).reduce(0, +)
        self.wholeMacWatts = told(wholeMacWatts).map { max($0, parts) }
        self.adapterWatts = told(adapterWatts)
    }

    /// The sum of the told parts; nil without the processor's: a total without it would be wrong.
    public var chipWatts: Double? { cpuWatts.map { [gpuWatts, aneWatts, dramWatts].compactMap { $0 }.reduce($0, +) } }
    /// The one number to show: of the whole Mac, else of the chip.
    public var watts: Double? { wholeMacWatts ?? chipWatts }
    /// Without the parts, whose watts are an average since the last reading.
    var ofThisMoment: PowerSample { PowerSample(wholeMacWatts: wholeMacWatts, adapterWatts: adapterWatts) }
}

/// Not thread-safe, as `SMC`: each owner has its own and calls it on one queue. The SMC's connection closes with it.
public final class PowerReader {
    /// A second reading so soon (a popup opens right after a tick) repeats the parts: the counters step in thousandths of a
    /// joule, so over a few milliseconds a processor may seem to stand still.
    static let shortest: Double = 0.2
    /// More than any Mac takes from its plug.
    static let most: Double = 1_000

    private let chip: () -> ChipEnergy?, key: (String) -> (type: String, value: Double)?, now: () -> Double
    /// When the chip's counters were last read.
    private var last: Double?, parts = PowerSample()
    /// The GPU rests at true 0 W, also where the processor's counter stands still: one that ever moved is a working one.
    private var hasGPUMoved = false

    /// `whole` false: only the parts of the chip; the SMC is not opened.
    public convenience init(whole: Bool = true) {
        let kit = IOReportKit(), smc = whole ? try? SMC() : nil
        self.init(chip: { kit?.energy() }, key: { name in smc?.read(name).map { ($0.type, $0.double) } })
    }

    init(chip: @escaping () -> ChipEnergy?, key: @escaping (String) -> (type: String, value: Double)?,
         now: @escaping () -> Double = NetworkReader.monotonicSeconds) {
        self.chip = chip; self.key = key; self.now = now
    }

    /// The parts are nil at the first reading: nothing to compare with yet. The whole Mac is known at once.
    public func read() -> PowerSample {
        let time = now(), span = last.map { time - $0 }
        if span.map({ $0 < 0 || $0 >= Self.shortest }) ?? true {
            let energy = chip()
            parts = energy.flatMap { energy in span.map { rates(energy, over: $0) } } ?? PowerSample()
            if energy != nil { last = time }
        }
        return PowerSample(cpuWatts: parts.cpuWatts, gpuWatts: parts.gpuWatts, aneWatts: parts.aneWatts, dramWatts: parts.dramWatts,
                           wholeMacWatts: watts("PSTR"), adapterWatts: watts("PDTR"))
    }

    /// A processor that has just read this used some energy, and so did the memory: 0 is a counter that stands still (an M4
    /// Pro on macOS 27.2 has such ones, while that of its GPU goes on). Where the processor's moves, 0 of the neural engine
    /// and of the GPU is rest.
    private func rates(_ energy: ChipEnergy, over span: Double) -> PowerSample {
        guard span > 0 else { return PowerSample() }
        func moving(_ joules: Double?) -> Double? { joules.flatMap { $0 > 0 ? $0 / span : nil } }
        let cpu = moving(energy.cpu), works = cpu != nil
        if moving(energy.gpu) != nil { hasGPUMoved = true }
        return PowerSample(cpuWatts: cpu, gpuWatts: works || hasGPUMoved ? energy.gpu.map { $0 / span } : nil,
                           aneWatts: works ? energy.ane.map { $0 / span } : moving(energy.ane), dramWatts: moving(energy.dram))
    }

    private func watts(_ name: String) -> Double? {
        guard let (type, value) = key(name), type == "flt ", value.isFinite, value > 0, value <= Self.most else { return nil }
        return value
    }
}
