// #3240: which program was first at each point of the histories in the Stats popup, so that pointing at a peak can say who
// caused it, also when that program has ended since. Noted only while a popup is open, from the lists read for it anyway;
// while none is open a push counts one up and drops what the history has lost. In memory only: never written, logged or
// given to ctl or agents.

import Foundation

public struct StatsLeader: Sendable, Equatable {
    public let pid: Int32
    /// Kept here, because the program may be gone when somebody asks.
    public let name: String
    /// As in the list of the popup: CPU 1.0 = one core, memory in bytes, disk in bytes per second (read and written
    /// together), GPU 0...1 of the whole, energy in watts or, with `isScore`, the score without a unit.
    public let value: Double
    public let isScore: Bool

    public init(pid: Int32, name: String, value: Double, isScore: Bool = false) {
        (self.pid, self.name, self.value, self.isScore) = (pid, name, value, isScore)
    }

    /// nil: nobody used anything.
    static func first(_ row: ProcInfo?, _ value: (ProcInfo) -> Double, isScore: Bool = false) -> StatsLeader? {
        guard let row, value(row).isFinite, value(row) > 0 else { return nil }
        return StatsLeader(pid: row.pid, name: row.name, value: value(row), isScore: isScore)
    }
}

/// One point of a history that was read while a popup was open.
public struct StatsMoment: Sendable, Equatable {
    public let time: Date
    /// nil: no program has a number for it yet, or none used anything.
    public internal(set) var leader: StatsLeader?

    public init(time: Date, leader: StatsLeader? = nil) { (self.time, self.leader) = (time, leader) }
}

/// Belongs to one poller and is touched on its queue only.
struct StatsLeaderBook {
    /// The histories a program can be named for. The disk's two have one leader, kept with the first.
    static let keys: Set<String> = ["cpu", "memory", "gpu", "power", "disk.write"]

    private struct Noted {
        /// Which push of the history it is, from 1.
        let place: Int
        /// The time of the reading of all processes in the same tick: the lists made from it come later, and find it by this.
        let reading: Double
        var moment: StatsMoment
    }
    private let length: Int
    private var pushes: [String: Int] = [:]
    private var noted: [String: [Noted]] = [:]      // oldest first
    /// The histories that got a point in this tick.
    private var fresh: [String] = []

    /// `length`: of the histories.
    init(length: Int) { self.length = length }

    mutating func beginTick() { fresh.removeAll(keepingCapacity: true) }

    /// The history of `key` got one more point.
    mutating func pushed(_ key: String) {
        guard Self.keys.contains(key) else { return }
        let count = pushes[key, default: 0] + 1
        pushes[key] = count
        fresh.append(key)
        guard let oldest = noted[key]?.first, oldest.place <= count - length else { return }
        noted[key]?.removeAll { $0.place <= count - length }
    }

    /// A popup is open: the points of this tick get a time, and can get a leader.
    mutating func note(reading: Double, time: Date) {
        for key in fresh {
            guard let place = pushes[key] else { continue }
            noted[key, default: []].append(Noted(place: place, reading: reading, moment: StatsMoment(time: time)))
        }
        fresh.removeAll(keepingCapacity: true)
    }

    /// Who was first in `reading`. Without a point of that reading nothing is kept.
    mutating func name(_ key: String, reading: Double, _ leader: StatsLeader?) {
        guard let leader, let at = noted[key]?.lastIndex(where: { $0.reading == reading }) else { return }
        noted[key]?[at].moment.leader = leader
    }

    /// One for each of the `count` points of the history, oldest first; nil where no popup was open. Empty: none was at all.
    func moments(_ key: String, count: Int) -> [StatsMoment?] {
        guard count > 0, let all = noted[key], !all.isEmpty, let last = pushes[key] else { return [] }
        var found = [StatsMoment?](repeating: nil, count: count)
        for one in all {
            let place = one.place - (last - count) - 1
            if found.indices.contains(place) { found[place] = one.moment }
        }
        return found
    }
}
