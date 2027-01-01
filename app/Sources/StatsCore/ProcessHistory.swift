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
    /// #3116: of the whole GPU, 0 to 1.
    public var gpu: Double?
    /// #3507: bytes per second; both or none.
    public var received: Double?, sent: Double?

    public init(time: Date, cpu: Double? = nil, cpuSystem: Double? = nil, memory: Double? = nil, diskRead: Double? = nil, diskWrite: Double? = nil,
                gpu: Double? = nil, received: Double? = nil, sent: Double? = nil) {
        (self.time, self.received, self.sent) = (time, received, sent)
        (self.cpu, self.cpuSystem, self.memory, self.diskRead, self.diskWrite, self.gpu) = (cpu, cpuSystem, memory, diskRead, diskWrite, gpu)
    }

    /// The part the program itself used.
    public var cpuUser: Double? { cpu.flatMap { all in cpuSystem.map { max(all - $0, 0) } } }
    public var disk: Double? { diskRead.flatMap { read in diskWrite.map { read + $0 } } }
    public var network: Double? { received.flatMap { received in sent.map { received + $0 } } }

    init(_ row: ProcessRow, at time: Date, hasRates: Bool) {
        let rates = hasRates ? row.rates : nil
        // #3092: as in the columns: where macOS refuses the numbers of a program, those of its group while it is alone there.
        let group = hasRates ? row.ratesOfGroup : nil
        self.init(time: time, cpu: rates?.cpu ?? group?.cpu, cpuSystem: rates?.cpuSystem, memory: (row.numbers?.memory).map { Double($0) },
                  diskRead: rates?.diskRead ?? group?.diskRead, diskWrite: rates?.diskWritten ?? group?.diskWritten,
                  gpu: hasRates ? row.gpu.value?.share : nil,
                  received: hasRates ? row.network.value?.rates?.received : nil, sent: hasRates ? row.network.value?.rates?.sent : nil)
    }

    /// Without what is known of its group only; a program's own numbers always come with its memory. The GPU is told of each
    /// program, also where macOS refuses the others.
    var own: ProcessSample { memory == nil ? ProcessSample(time: time, gpu: gpu) : self }
}

/// #3092: what a small graph in the list shows.
public enum ProcessGraphKind: Sendable { case cpu, memory, disk, gpu }

/// #3092: one reading as a small graph needs it. Two plain numbers and no optionals: thousands are made at each reading.
public struct ProcessPoint: Sendable, Equatable {
    /// Never negative or infinite. NaN: a gap.
    public let all: Double
    /// Of it the system part, or what was read; 0 where that is not known.
    public let part: Double
    public init(all: Double, part: Double) { (self.all, self.part) = (all, part) }
}

/// A sample in 24 bytes. A pair (system and all, read and both) is its sum and the first one's share of it, so the parts
/// always add up; a share is right to 1/131,068 of the sum.
struct PackedProcessSample {
    /// Hundredths of a second since the history began.
    private var time: Int32
    private var cpu: Float, memory: Float, disk: Float, gpu: Float      // NaN: not known
    private var system: UInt16, read: UInt16
    private static let whole = 65_534.0, unknown = UInt16.max

    init(_ sample: ProcessSample, since start: Date) {
        let hundredths = (sample.time.timeIntervalSince(start) * 100).rounded()
        time = Int32(exactly: hundredths) ?? (hundredths > 0 ? .max : .min)
        cpu = Self.number(sample.cpu)
        memory = Self.number(sample.memory)
        disk = Self.number(sample.disk)
        gpu = Self.number(sample.gpu)
        system = Self.share(sample.cpuSystem, of: sample.cpu)
        read = Self.share(sample.diskRead, of: sample.disk)
    }

    func sample(since start: Date) -> ProcessSample {
        let disk = Self.value(disk), read = Self.part(read, of: disk)
        return ProcessSample(time: start.addingTimeInterval(Double(time) / 100), cpu: Self.value(cpu), cpuSystem: Self.part(system, of: Self.value(cpu)),
                             memory: Self.value(memory), diskRead: read, diskWrite: read.flatMap { read in disk.map { max($0 - read, 0) } },
                             gpu: Self.value(gpu))
    }

    /// #3092: the same numbers as `sample` has.
    func point(_ kind: ProcessGraphKind) -> ProcessPoint {
        let number = kind == .cpu ? cpu : kind == .memory ? memory : kind == .disk ? disk : gpu
        guard number.isFinite else { return ProcessPoint(all: .nan, part: 0) }
        let all = Double(number)
        switch kind {
        case .cpu: return ProcessPoint(all: all, part: system == Self.unknown ? 0 : all * Double(system) / Self.whole)
        case .memory, .gpu: return ProcessPoint(all: all, part: 0)
        case .disk:
            guard read != Self.unknown else { return ProcessPoint(all: .nan, part: 0) }
            let part = all * Double(read) / Self.whole, rest = all - part
            let both = rest > 0 ? part + rest : part
            return ProcessPoint(all: both, part: part)
        }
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
        /// #3507: the network of the same places. Nothing until a reading had it: most programs never do. NaN: not known.
        typealias Flow = (received: Float, sent: Float)
        private var flows = UnsafeMutableBufferPointer<Flow>(start: nil, count: 0)
        var flowRoom: Int { flows.count }
        func flow(_ place: Int) -> Flow? {
            guard flows.count > 0 else { return nil }
            let flow = flows[(next + place) % count]
            return flow.received.isFinite && flow.sent.isFinite ? flow : nil
        }
        private func put(_ sample: ProcessSample, at place: Int) {
            func number(_ value: Double?) -> Float { value.map { $0 >= 0 ? Float($0) : .nan } ?? .nan }
            let flow: Flow = (number(sample.received), number(sample.sent))
            if flows.count == 0, flow.received.isFinite { makeFlows(kept.count) }
            if flows.count > 0 { flows[place] = flow }
        }
        private func makeFlows(_ room: Int) {
            let more = UnsafeMutableBufferPointer<Flow>.allocate(capacity: room)
            more.initialize(repeating: (.nan, .nan))
            for place in 0..<flows.count { more[place] = flows[place] }
            flows.deallocate()
            flows = more
        }
        /// #3092: `taken` as it was at the last reading of all processes.
        var listed = 0
        /// #3151: the list as it was at that reading, while the window of the program reads on: that turns the ring.
        private(set) var held: [PackedProcessSample]?
        func hold() { if held == nil, listed > 0 { held = (0..<max(count - (taken - listed), 0)).map { self[$0] } } }
        func letGo() { held = nil }
        var listedCount: Int { held?.count ?? max(count - (taken - listed), 0) }
        func listed(at place: Int) -> PackedProcessSample { held.map { $0[place] } ?? self[place] }
        var room: Int { kept.count }
        deinit { kept.deallocate(); flows.deallocate() }        // the samples are plain numbers
        var last = Date.distantPast
        /// The reading of all processes that had it last.
        var round = 0

        func add(_ whole: ProcessSample, since start: Date) {
            let sample = PackedProcessSample(whole, since: start)
            taken += 1
            if count < ProcessHistory.length {
                if count == kept.count { grow() }
                kept.initializeElement(at: count, to: sample)
                put(whole, at: count)
                count += 1
            } else {
                kept[next] = sample
                put(whole, at: next)
                next = (next + 1) % ProcessHistory.length
            }
        }

        private func grow() {
            let more = UnsafeMutableBufferPointer<PackedProcessSample>.allocate(capacity: min(max(count * 2, 8), ProcessHistory.length))
            _ = more.moveInitialize(fromContentsOf: kept[..<count])
            kept.deallocate()
            kept = more
            if flows.count > 0 { makeFlows(more.count) }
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
    /// #3436: when the oldest sample that is kept was taken. nil: nothing is kept.
    public var oldest: Date? { tracks.values.lazy.filter { $0.count > 0 }.map { $0[0].sample(since: self.start).time }.min() }
    /// How many were ever taken: the number of the newest one, for a graph's grid.
    public func taken(_ id: ProcessIdentity) -> Int { tracks[id]?.taken ?? 0 }
    /// The newest `most`, oldest first. Its cost goes with `most`, not with what is kept.
    public func newest(_ id: ProcessIdentity, _ most: Int = length) -> [ProcessSample] {
        guard let track = tracks[id], most > 0 else { return [] }
        let all = track.count, shown = min(most, all)
        return (all - shown..<all).map { place in
            var sample = track[place].sample(since: start).own
            if let flow = track.flow(place) { (sample.received, sample.sent) = (Double(flow.received), Double(flow.sent)) }
            return sample
        }
    }

    /// #3092: how many readings of all processes were kept. While it stands still, so do the graphs in the list.
    public var readings: Int { round }
    /// `newest` for the list: up to its last reading, so not what the window of one program has read since; and with the CPU
    /// and the disk of a program that is alone in its group.
    public func newestListed(_ id: ProcessIdentity, _ most: Int) -> [ProcessSample] {
        guard let track = tracks[id] else { return [] }
        return listed(track, most).map { track.listed(at: $0).sample(since: start) }
    }
    /// `newestListed` for one graph.
    public func points(_ id: ProcessIdentity, _ most: Int, _ kind: ProcessGraphKind) -> [ProcessPoint] {
        var points: [ProcessPoint] = []
        guard let track = tracks[id] else { return points }
        let places = listed(track, most), end = places.upperBound
        points.reserveCapacity(places.count)
        var place = places.lowerBound
        while place < end {             // not `for`: this is most of the work of a debug build
            points.append(track.listed(at: place).point(kind))
            place += 1
        }
        return points
    }
    private func listed(_ track: Track, _ most: Int) -> Range<Int> {
        let all = track.listedCount, shown = min(most, all)
        return all - max(shown, 0)..<all
    }

    /// What the samples take, with the room not used yet.
    var bytes: Int { tracks.values.reduce(0) { $0 + ($1.room + ($1.held?.count ?? 0)) * MemoryLayout<PackedProcessSample>.stride + $1.flowRoom * 8 } }

    // MARK: readings

    /// A finished reading of all processes. What it does not have has ended, and is freed unless a window holds it.
    public func take(_ rows: [ProcessRow], at time: Date, longest: Double = 5) {
        round += 1
        for row in rows where row.state != .zombie {
            let track = enter(row, at: time, longest: longest)
            track.letGo()
            track.listed = track.taken
        }
        free { $0.round != round }
    }

    /// A reading that is not kept, because the list is not looked at: only what has ended goes.
    public func drop(allBut rows: [ProcessRow]) {
        let there = Set(rows.lazy.filter { $0.state != .zombie }.map(\.id))
        tracks = tracks.filter { there.contains($0.key) || holders[$0.key] != nil }
    }

    /// One process, read by its own window.
    /// #3160: `hasRates` false: its rates are of a longer time than one reading, and are not kept.
    public func add(_ row: ProcessRow, at time: Date, longest: Double = 5, hasRates: Bool = true) {
        tracks[row.id]?.hold()
        _ = enter(row, at: time, longest: longest, hasRates: hasRates)
    }

    private func enter(_ row: ProcessRow, at time: Date, longest: Double, hasRates: Bool = true) -> Track {
        let track = tracks[row.id] ?? Track()
        let since = time.timeIntervalSince(track.last)
        let follows = since >= 0 && since <= longest
        // The rates of the first one after a gap are those of the gap.
        if !follows, track.taken > 0 { track.add(ProcessSample(time: time), since: start) }
        track.add(ProcessSample(row, at: time, hasRates: hasRates && (follows || track.taken == 0)), since: start)
        track.last = time
        track.round = round
        tracks[row.id] = track
        return track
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
    public func freeAllNotHeld() {
        free { _ in true }
        for track in tracks.values {
            track.letGo()
            track.listed = 0        // no list: the window of one program that reads on needs no copy of it
        }
    }

    private func free(_ isDone: (Track) -> Bool) {
        // Mostly nothing: then the table is not built again.
        let gone = tracks.filter { holders[$0.key] == nil && isDone($0.value) }.map(\.key)
        for id in gone { tracks[id] = nil }
    }
}
