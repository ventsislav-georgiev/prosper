// #3128: the last 512 readings of every process, for the graphs and the averages of the Process Inspector.
//
// It reads nothing and has no timer: whoever has a finished reading gives it here. A value that the reading does not have
// is a gap, never 0. One owner, on the main actor: taking a reading of 1,300 processes is a walk over the list.

import Foundation

/// One reading of one process. All nil: a gap in time.
public struct ProcessSample: Sendable, Equatable {
    public let time: Date
    /// 1.0 is one core. `cpuSystem` is a part of `cpu`; it alone can be missing.
    public var cpu: Double?, cpuSystem: Double?
    /// Bytes.
    public var memory: Double?
    /// Bytes per second; both or none.
    public var diskRead: Double?, diskWrite: Double?

    public init(time: Date, cpu: Double? = nil, cpuSystem: Double? = nil, memory: Double? = nil, diskRead: Double? = nil, diskWrite: Double? = nil) {
        self.time = time
        (self.cpu, self.cpuSystem, self.memory, self.diskRead, self.diskWrite) = (cpu, cpuSystem, memory, diskRead, diskWrite)
    }

    /// The part the program itself used.
    public var cpuUser: Double? { cpu.flatMap { all in cpuSystem.map { max(all - $0, 0) } } }
    public var disk: Double? { diskRead.flatMap { read in diskWrite.map { read + $0 } } }

    init(_ row: ProcessRow, at time: Date, hasRates: Bool) {
        let rates = hasRates ? row.rates : nil
        self.init(time: time, cpu: rates?.cpu, cpuSystem: rates?.cpuSystem, memory: row.numbers.map { Double($0.memory) },
                  diskRead: rates?.diskRead, diskWrite: rates?.diskWritten)
    }
}

/// A sample in 20 bytes. A pair (system and all, read and both) is its sum and the first one's share of it, so the parts
/// always add up; a share is right to 1/131,068 of the sum.
struct PackedProcessSample {
    /// Hundredths of a second since the history began.
    private var time: Int32
    private var cpu: Float, memory: Float, disk: Float      // NaN: not known
    private var system: UInt16, read: UInt16
    private static let whole = 65_534.0, unknown = UInt16.max

    init(_ sample: ProcessSample, since start: Date) {
        let hundredths = (sample.time.timeIntervalSince(start) * 100).rounded()
        time = Int32(exactly: hundredths) ?? (hundredths > 0 ? .max : .min)
        cpu = Self.number(sample.cpu)
        memory = Self.number(sample.memory)
        disk = Self.number(sample.disk)
        system = Self.share(sample.cpuSystem, of: sample.cpu)
        read = Self.share(sample.diskRead, of: sample.disk)
    }

    func sample(since start: Date) -> ProcessSample {
        let disk = Self.value(disk), read = Self.part(read, of: disk)
        return ProcessSample(time: start.addingTimeInterval(Double(time) / 100), cpu: Self.value(cpu), cpuSystem: Self.part(system, of: Self.value(cpu)),
                             memory: Self.value(memory), diskRead: read, diskWrite: read.flatMap { read in disk.map { max($0 - read, 0) } })
    }

    private static func number(_ value: Double?) -> Float { value.map { $0.isFinite && $0 >= 0 ? Float($0) : .nan } ?? .nan }
    private static func value(_ number: Float) -> Double? { number.isFinite ? Double(number) : nil }
    private static func share(_ part: Double?, of all: Double?) -> UInt16 {
        guard let part, let all, part >= 0, part.isFinite, all.isFinite else { return unknown }
        guard all > 0 else { return 0 }
        return UInt16((min(part / all, 1) * whole).rounded())       // 0...65,534
    }
    private static func part(_ share: UInt16, of all: Double?) -> Double? {
        share == unknown ? nil : all.map { $0 * Double(share) / whole }
    }
}

@MainActor
public final class ProcessHistory {
    /// `nonisolated`: a number.
    public nonisolated static let length = 512
    /// More seconds than this between two samples are a gap: a pause, a covered window, sleep. A slow interval has more.
    public nonisolated static func longest(interval: Duration) -> Double {
        let (seconds, rest) = interval.components
        return max(5, 2.5 * (Double(seconds) + Double(rest) / 1e18))
    }

    /// A class, so that a new sample never copies the old ones.
    private final class Track {
        /// Oldest first until it is full; then `next` is the place of the oldest, which goes. Not an array: its header takes
        /// one of 512 into the next size of malloc, a fifth more.
        private var kept = UnsafeMutableBufferPointer<PackedProcessSample>(start: nil, count: 0)
        private(set) var count = 0
        private var next = 0
        var taken = 0
        var room: Int { kept.count }
        deinit { kept.deallocate() }        // the samples are plain numbers
        var last = Date.distantPast
        /// The reading of all processes that had it last.
        var round = 0

        func add(_ sample: PackedProcessSample) {
            taken += 1
            if count < ProcessHistory.length {
                if count == kept.count { grow() }
                kept.initializeElement(at: count, to: sample)
                count += 1
            } else {
                kept[next] = sample
                next = (next + 1) % ProcessHistory.length
            }
        }

        private func grow() {
            let more = UnsafeMutableBufferPointer<PackedProcessSample>.allocate(capacity: min(max(count * 2, 8), ProcessHistory.length))
            _ = more.moveInitialize(fromContentsOf: kept[..<count])
            kept.deallocate()
            kept = more
        }

        /// `place` 0 is the oldest one.
        subscript(place: Int) -> PackedProcessSample { kept[(next + place) % count] }
    }

    private var tracks: [ProcessIdentity: Track] = [:]
    private var holders: [ProcessIdentity: Int] = [:]
    private var round = 0
    private let start: Date

    public init(start: Date = Date()) { self.start = start }

    // MARK: what is known

    public var count: Int { tracks.count }
    /// How many were ever taken: the number of the newest one, for a graph's grid.
    public func taken(_ id: ProcessIdentity) -> Int { tracks[id]?.taken ?? 0 }
    /// The newest `most`, oldest first. Its cost goes with `most`, not with what is kept.
    public func newest(_ id: ProcessIdentity, _ most: Int = length) -> [ProcessSample] {
        guard let track = tracks[id], most > 0 else { return [] }
        let all = track.count, shown = min(most, all)
        return (all - shown..<all).map { track[$0].sample(since: start) }
    }

    /// What the samples take, with the room not used yet.
    var bytes: Int { tracks.values.reduce(0) { $0 + $1.room * MemoryLayout<PackedProcessSample>.stride } }

    // MARK: readings

    /// A finished reading of all processes. What it does not have has ended, and is freed unless a window holds it.
    public func take(_ rows: [ProcessRow], at time: Date, longest: Double = 5) {
        round += 1
        for row in rows where row.state != .zombie { add(row, at: time, longest: longest) }
        free { $0.round != round }
    }

    /// A reading that is not kept, because the list is not looked at: only what has ended goes.
    public func drop(allBut rows: [ProcessRow]) {
        let there = Set(rows.lazy.filter { $0.state != .zombie }.map(\.id))
        tracks = tracks.filter { there.contains($0.key) || holders[$0.key] != nil }
    }

    /// One process, read by its own window.
    public func add(_ row: ProcessRow, at time: Date, longest: Double = 5) {
        let track = tracks[row.id] ?? Track()
        let since = time.timeIntervalSince(track.last)
        let follows = since >= 0 && since <= longest
        // The rates of the first one after a gap are those of the gap.
        if !follows, track.taken > 0 { track.add(PackedProcessSample(ProcessSample(time: time), since: start)) }
        track.add(PackedProcessSample(ProcessSample(row, at: time, hasRates: follows || track.taken == 0), since: start))
        track.last = time
        track.round = round
        tracks[row.id] = track
    }

    // MARK: who needs it

    /// Kept, also after its end, until as many `release` calls came.
    public func hold(_ id: ProcessIdentity) { holders[id, default: 0] += 1 }
    /// It stays while the readings of all processes go on; `isLast` (they do not): it goes now.
    public func release(_ id: ProcessIdentity, isLast: Bool) {
        guard let count = holders[id] else { return }
        holders[id] = count > 1 ? count - 1 : nil
        if count == 1, isLast || tracks[id]?.round != round { tracks[id] = nil }
    }
    /// The readings of all processes ended.
    public func freeAllNotHeld() { free { _ in true } }

    private func free(_ isDone: (Track) -> Bool) {
        // Mostly nothing: then the table is not built again.
        let gone = tracks.filter { holders[$0.key] == nil && isDone($0.value) }.map(\.key)
        for id in gone { tracks[id] = nil }
    }
}
