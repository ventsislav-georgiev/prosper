import Foundation
import StatsCore

/// #3117: the numbers of the whole Mac in the table's header, as macOS gives them and never summed from the rows. nil: not
/// asked for, not known yet, or refused.
struct ProcessTotals: Sendable, Equatable {
    /// 0 to 1, of all cores together.
    var cpu: Double?
    var memory: Double?
    /// Bytes per second, all disks together.
    var diskRead: Double?, diskWritten: Double?
}

/// Which of them a column has, in the column's own unit.
struct ProcessTotal: Sendable {
    let reads: ProcessReads
    let value: @Sendable (ProcessTotals) -> Double?

    /// In the words of the column. A value that is not finite is none.
    func shown(_ text: @escaping @Sendable (Double) -> String?) -> @Sendable (ProcessTotals) -> String? {
        let value = value
        return { all in
            guard let number = value(all), number.isFinite else { return nil }
            return text(number)
        }
    }

    /// As in the rows: each busy core is 100 %.
    static let cpu = Self(reads: .cpuTotal) { $0.cpu.map { $0 * ProcessFormat.cores } }
    static let cpuOfMac = Self(reads: .cpuTotal) { $0.cpu }
    static let memory = Self(reads: .memoryTotal) { $0.memory }
    static let disk = Self(reads: .diskTotal) { all in all.diskRead.flatMap { read in all.diskWritten.map { read + $0 } } }
    static let diskRead = Self(reads: .diskTotal) { $0.diskRead }
    static let diskWritten = Self(reads: .diskTotal) { $0.diskWritten }
}

/// Makes the readers of System Stats. Each counts from its own first reading on.
struct ProcessTotalSources: Sendable {
    var cpu: @Sendable () -> () throws -> CPUSample = {
        var reader = CPUReader(frequency: false)
        return { try reader.read() }
    }
    var memory: @Sendable () -> () throws -> MemorySample = {
        var reader = MemoryReader()
        return { try reader.read() }
    }
    var disk: @Sendable () -> () throws -> DiskSample = {
        var reader = DiskReader(smart: false)
        return { try reader.read() }
    }
}

/// Reads them together with the rows. No reading waits longer than `limit` for them: the disk reader asks each volume, and
/// one on a server that is gone may never answer. It is a dash until it does, and is not asked a second time meanwhile.
final class ProcessTotalsBook: @unchecked Sendable {        // everything mutable is under the lock
    static let usualLimit = 0.25

    private let cpu: ProcessTotalCounter<CPUSample>
    private let memory: ProcessTotalCounter<MemorySample>
    private let disk: ProcessTotalCounter<DiskSample>
    private let limit: Double
    private let now: @Sendable () -> Double
    private let lock = NSLock()
    private var isClosed = false

    init(_ sources: ProcessTotalSources = ProcessTotalSources(), limit: Double = usualLimit,
         now: @escaping @Sendable () -> Double = { NetworkReader.monotonicSeconds() }) {
        cpu = ProcessTotalCounter(sources.cpu)
        memory = ProcessTotalCounter(sources.memory)
        disk = ProcessTotalCounter(sources.disk)
        self.limit = limit
        self.now = now
    }

    func close() { lock.withLock { isClosed = true } }

    func read(_ reads: ProcessReads) async -> ProcessTotals {
        guard !lock.withLock({ isClosed }) else { return ProcessTotals() }
        let time = now()
        async let load = self.cpu.read(reads.contains(.cpuTotal), at: time, limit: limit)
        async let used = self.memory.read(reads.contains(.memoryTotal), at: time, limit: limit)
        async let rates = self.disk.read(reads.contains(.diskTotal), at: time, limit: limit)
        let (cpu, memory, disk) = await (load, used, rates)
        return ProcessTotals(cpu: cpu.flatMap { $0.isLoadKnown ? $0.total : nil }, memory: memory.map { Double($0.used) },
                             diskRead: disk.flatMap { $0.isReadKnown ? $0.readBytesPerSec : nil },
                             diskWritten: disk.flatMap { $0.isWriteKnown ? $0.writeBytesPerSec : nil })
    }
}

/// One reader and what it said last.
private final class ProcessTotalCounter<Sample: Sendable>: @unchecked Sendable {
    private let make: @Sendable () -> () throws -> Sample
    private let queue = DispatchQueue(label: "com.prosper.process.totals", qos: .userInitiated)
    /// Used on `queue` only.
    private var reader: (() throws -> Sample)?
    private let lock = NSLock()
    // Under the lock. nil: the next reading is a first one.
    private var last: (time: Double, sample: Sample)?
    /// Asked and not answered yet.
    private var isOut = false

    init(_ make: @escaping @Sendable () -> () throws -> Sample) { self.make = make }

    private enum Step { case give(Sample?), ask(isFirst: Bool) }

    func read(_ isAsked: Bool, at time: Double, limit: Double) async -> Sample? {
        switch lock.withLock({ step(isAsked, time) }) {
        case .give(let sample): return sample
        case .ask(let isFirst):
            return await withCheckedContinuation { waiting in
                let answer = ProcessTotalAnswer(waiting)
                queue.async { answer.give(self.ask(isFirst, time)) }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit) { answer.give(nil) }
            }
        }
    }

    /// Not asked for, it is forgotten: shown again, a rate over the hidden time would be no rate of now. So it is after a
    /// long pause and with a clock that went back. Two readings close to each other are not compared, as in the rows.
    private func step(_ isAsked: Bool, _ time: Double) -> Step {
        guard isAsked else {
            last = nil
            return .give(nil)
        }
        guard !isOut else { return .give(nil) }
        let since = last.map { time - $0.time }
        if let last, let since, (0..<ProcessTable.shortestSpan).contains(since) { return .give(last.sample) }
        isOut = true
        return .ask(isFirst: !(since.map { (0...Self.longestSpan).contains($0) } ?? false))
    }

    /// DiskReader's own; the CPU has the same.
    private static var longestSpan: Double { 15 }

    private func ask(_ isFirst: Bool, _ time: Double) -> Sample? {
        let read = isFirst ? make() : reader ?? make()
        reader = read
        let sample = try? read()
        lock.withLock {
            isOut = false
            last = sample.map { (time, $0) }
        }
        return sample
    }
}

/// The first answer counts.
private final class ProcessTotalAnswer<Sample: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Sample?, Never>?

    init(_ waiting: CheckedContinuation<Sample?, Never>) { self.waiting = waiting }

    func give(_ sample: Sample?) {
        let waiting = lock.withLock {
            defer { self.waiting = nil }
            return self.waiting
        }
        waiting?.resume(returning: sample)
    }
}
