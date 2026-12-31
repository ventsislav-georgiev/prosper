// #3133: which program used most at each reading of the process list, so that a graph of the whole Mac can say who caused
// a peak, also when that program has ended since.

import Foundation

public struct ProcessLeader: Sendable, Equatable {
    public let id: ProcessIdentity
    /// Kept here, because the program may be gone when somebody asks.
    public let name: String
    /// CPU: 0...1 of ALL cores, as in the graph of the whole Mac and not as in the list, where 1 is one core.
    /// Disk: bytes per second, read and written together.
    public let value: Double
    /// #3151: how many more share `value` with it: macOS tells the numbers of their group only, so not who of them used it.
    public let others: Int

    public init(id: ProcessIdentity, name: String, value: Double, others: Int = 0) {
        self.id = id; self.name = name; self.value = value; self.others = others
    }
}

/// Of one reading. nil: no program has a rate yet, or none used anything.
public struct ProcessLeaders: Sendable, Equatable {
    public let time: Date
    /// Seconds on the clock of `MacSample.steady`.
    public let steady: Double
    public let cpu: ProcessLeader?, disk: ProcessLeader?

    public init(time: Date, steady: Double, cpu: ProcessLeader? = nil, disk: ProcessLeader? = nil) {
        self.time = time; self.steady = steady; self.cpu = cpu; self.disk = disk
    }

    /// One pass. Of two that used the same it is the one with the lower pid, whatever the order of the rows.
    public static func of(_ rows: [ProcessRow], time: Date = Date(), steady: Double = NetworkReader.monotonicSeconds(),
                          cores: Int = SystemFacts.current.logicalCores) -> ProcessLeaders {
        var cpu: (row: ProcessRow, value: Double)?, disk: (row: ProcessRow, value: Double)?
        func leads(_ row: ProcessRow, _ value: Double, _ best: (row: ProcessRow, value: Double)?) -> Bool {
            guard value.isFinite, value > 0 else { return false }
            guard let best else { return true }
            return value > best.value || value == best.value && row.id.pid < best.row.id.pid
        }
        var shared: [ObjectIdentifier: Shared] = [:]
        for row in rows {
            if let group = row.group, group.members > 1, group.isComplete { shared[ObjectIdentifier(group), default: Shared(group: group)].add(row) }
            let group = row.rates == nil ? row.ratesOfGroup : nil
            if let used = row.rates?.cpu ?? group?.cpu, leads(row, used, cpu) { cpu = (row, used) }
            if let read = row.rates?.diskRead ?? group?.diskRead, let written = row.rates?.diskWritten ?? group?.diskWritten,
               leads(row, read + written, disk) { disk = (row, read + written) }
        }
        var cpuOthers = 0, diskOthers = 0
        for one in shared.values {
            guard let row = one.first, one.seen == one.group.members else { continue }      // the rest of it is not in this reading
            if let all = one.group.rates.cpu, leads(row, all - one.cpu, cpu) { (cpu, cpuOthers) = ((row, all - one.cpu), one.untold - 1) }
            if let read = one.group.rates.diskRead, let written = one.group.rates.diskWritten, leads(row, read + written - one.disk, disk) {
                (disk, diskOthers) = ((row, read + written - one.disk), one.untold - 1)
            }
        }
        return ProcessLeaders(time: time, steady: steady,
                              cpu: cpu.map { ProcessLeader(id: $0.row.id, name: $0.row.name, value: $0.value / Double(max(cores, 1)), others: cpuOthers) },
                              disk: disk.map { ProcessLeader(id: $0.row.id, name: $0.row.name, value: $0.value, others: diskOthers) })
    }

    /// #3151: a group with several programs. What those with numbers of their own used is taken off; the rest is of the others
    /// together, and the one with the lowest pid stands for them.
    private struct Shared {
        let group: ProcessGroup
        var seen = 0, untold = 0, cpu = 0.0, disk = 0.0
        var first: ProcessRow?
        init(group: ProcessGroup) { self.group = group }
        mutating func add(_ row: ProcessRow) {
            seen += 1
            if row.numbers == nil, row.rates == nil {
                untold += 1
                if first.map({ row.id.pid < $0.id.pid }) ?? true { first = row }
            } else if let rates = row.rates {
                cpu += rates.cpu
                disk += (rates.diskRead ?? 0) + (rates.diskWritten ?? 0)
            }
        }
    }
}

extension ProcessRow {
    /// As in the columns (#3089): where macOS refuses the numbers of a program, those of its group while it is alone there.
    var ratesOfGroup: ProcessGroup.Rates? { numbers == nil ? group.flatMap { $0.isOne && $0.hasOwnRates ? $0.rates : nil } : nil }
}

/// The leaders of the last 512 readings, and to which second of `MacHistory` each belongs.
@MainActor
public final class ProcessLeaderHistory {
    public static let length = 512
    /// The list is read every 1 to 10 s, a tenth later at most, and a reading takes its time. After a longer pause the
    /// rates are the mean of that pause, and do not say who led in one second of it.
    static let longest: Double = 15

    private struct Entry {
        let leaders: ProcessLeaders
        /// It covers the time after this, up to its own. The same as its own: it covers nothing.
        let from: Double
    }
    private var ring = RingBuffer<Entry>(capacity: ProcessLeaderHistory.length)

    public init() {}

    public var count: Int { ring.count }

    /// Every reading, also one without leaders: the next one covers the time since this one.
    public func take(_ new: ProcessLeaders) {
        let span = ring.last.map { new.steady - $0.leaders.steady } ?? 0
        if span < 0 { ring.removeAll() }
        ring.append(Entry(leaders: new, from: span > 0 && span <= Self.longest ? new.steady - span : new.steady))
    }

    public func removeAll() { ring.removeAll() }

    /// One answer for each sample, which are oldest first. A sample is about the second before it, so it belongs to the
    /// reading that covers the middle of that second. nil: none does, or it has not come yet.
    public func leaders(of samples: [MacSample]) -> [ProcessLeaders?] {
        var found = [ProcessLeaders?](repeating: nil, count: samples.count)
        let all = ring.snapshot()
        var at = all.count - 1
        for place in samples.indices.reversed() {
            // #3429: at a slow pace it is about more than a second; beyond the slowest pace it is a gap.
            let step = place > 0 ? samples[place].steady - samples[place - 1].steady : 0, usual = MacHistory.interval
            let isLong = step > 1.5 * usual && step <= MacHistory.longest(every: 10)
            let middle = samples[place].steady - (isLong ? step : usual) / 2
            while at >= 0, all[at].from >= middle { at -= 1 }
            guard at >= 0 else { break }
            if middle <= all[at].leaders.steady { found[place] = all[at].leaders }
        }
        return found
    }
}
