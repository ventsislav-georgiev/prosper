// #3138: the speed of the cores, measured now and the highest, for one window.
//
// `CPUFrequency` measures between two of its own readings, so each `CPUSpeedReader` has one of its own: the menu bar's is
// never asked and never moved. A reading with nothing shortly before it has no speed to give, only the highest.
// #3141: such a reading also begins with a new `CPUFrequency`: it repeats the last speed of a cluster that is parked, and
// after a break that would be one from before it.

import Foundation

/// GHz. nil: not known.
public struct CPUSpeed: Sendable, Equatable {
    public struct Part: Sendable, Equatable {
        public var now: Double?, top: Double?
        public init(now: Double? = nil, top: Double? = nil) { (self.now, self.top) = (now, top) }
    }
    public var performance: Part, efficiency: Part
    public init(performance: Part = Part(), efficiency: Part = Part()) { (self.performance, self.efficiency) = (performance, efficiency) }
}

/// `@unchecked Sendable`: all of it is touched only under the lock. Nothing is opened before the first reading.
public final class CPUSpeedReader: @unchecked Sendable {
    /// `read` gives GHz; what is no number is not known.
    struct Source {
        let top: (e: Double?, p: Double?), read: () -> (e: Double, p: Double)
        init(top: (e: Double?, p: Double?), read: @escaping () -> (e: Double, p: Double)) { (self.top, self.read) = (top, read) }

        static func real() -> Source {
            let tables = CPUFrequency.readFreqTables()
            // Less than the second between two samples, so that each sample gets a speed of its own.
            let clock = CPUFrequency(minInterval: 0.5)
            return Source(top: (tables.e.max(), tables.p.max()), read: { clock?.read() ?? (.nan, .nan) })
        }
    }

    private let lock = NSLock(), now: () -> Double, make: () -> Source
    private var source: Source?, last: Double?, longest = MacHistory.longest
    /// #3429: it will be asked about this often, in seconds.
    public func expect(every pace: Double) { lock.withLock { longest = MacHistory.longest(every: pace) } }

    public convenience init() { self.init(now: NetworkReader.monotonicSeconds, make: Source.real) }
    init(now: @escaping () -> Double, make: @escaping () -> Source) { (self.now, self.make) = (now, make) }

    public func read() -> CPUSpeed {
        lock.withLock {
            let time = now()
            // The page was away, or the Mac slept: the clocks would be those of the whole time between.
            let follows = last.map { time > $0 && time - $0 <= longest } ?? false
            let source = follows ? source ?? make() : make()
            self.source = source
            last = time
            let clock = source.read()       // also when it is not used: the next one is measured from here
            func known(_ value: Double?) -> Double? { value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
            return CPUSpeed(performance: .init(now: follows ? known(clock.p) : nil, top: known(source.top.p)),
                            efficiency: .init(now: follows ? known(clock.e) : nil, top: known(source.top.e)))
        }
    }
}
