// #3089: macOS' own groups of an app with its helpers ("coalitions"). A private call gives what a whole group has used,
// also for root's programs, whose own numbers the kernel refuses. A member that ended stays counted.
//
// So for a program that is alone in its group the group's numbers can stand for its own, and for an app with helpers they
// are the app's. ProcessTable stays the list and each process's own numbers.

import Darwin
import Foundation

/// What a group has used since its first member started. nil: this macOS did not write the field.
public struct CoalitionUsage: Sendable, Equatable {
    public var cpuTicks: UInt64?            // mach ticks, as rusage has them
    public var diskRead: UInt64?            // bytes
    public var diskWritten: UInt64?         // bytes
    public var energy: UInt64?              // nanojoules
    public var lived: UInt64?               // nanoseconds with at least one member
    public var idleWakeups: UInt64?         // of the package, as in rusage and in the IDLEW of top
    public var ended: UInt64?               // members that ended

    public init(cpuTicks: UInt64? = nil, diskRead: UInt64? = nil, diskWritten: UInt64? = nil, energy: UInt64? = nil, lived: UInt64? = nil,
                idleWakeups: UInt64? = nil, ended: UInt64? = nil) {
        (self.cpuTicks, self.diskRead, self.diskWritten, self.energy, self.lived) = (cpuTicks, diskRead, diskWritten, energy, lived)
        (self.idleWakeups, self.ended) = (idleWakeups, ended)
    }
}

/// Called off the main thread, for a second one while the first has not answered. An answer may never come.
public protocol CoalitionReader: Sendable {
    func usage(_ coalition: UInt64) -> ProcessAnswer<CoalitionUsage>
}

/// This Mac. The call is not in the public SDK; it is looked up when first used.
public struct LiveCoalitions: CoalitionReader {
    typealias Call = @convention(c) @Sendable (UInt64, UnsafeMutableRawPointer, Int) -> Int32
    static let live = dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, "coalition_info_resource_usage")
        .map { unsafeBitCast($0, to: Call.self) }

    var call = live
    var countsEnergy = ProcessSource.liveCountsEnergy

    public init() {}

    /// coalition_resource_usage in xnu's osfmk/mach/coalition.h, fields of 8 bytes. macOS 27.2 writes 50 of them; the
    /// kernel writes no more than it has, so what an older one does not know keeps the mark that was there before.
    private enum Field { static let ended = 1, lived = 2, cpu = 3, idleWakeups = 5, read = 6, written = 7, energy = 11 }
    private static let room = 128

    public func usage(_ coalition: UInt64) -> ProcessAnswer<CoalitionUsage> {
        guard let call else { return .missing }
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: Self.room) { record in
            record.initialize(repeating: .max)
            guard let start = record.baseAddress, call(coalition, start, Self.room * MemoryLayout<UInt64>.stride) == 0 else { return .refused }
            func field(_ place: Int) -> UInt64? { record[place] == .max ? nil : record[place] }
            // The energy is checked against rusage on Apple silicon only; a virtual Mac writes 0.
            return .given(CoalitionUsage(cpuTicks: field(Field.cpu), diskRead: field(Field.read), diskWritten: field(Field.written),
                                         energy: countsEnergy ? field(Field.energy) : nil, lived: field(Field.lived),
                                         idleWakeups: field(Field.idleWakeups), ended: field(Field.ended)))
        }
    }
}

// MARK: - What a row has of its group

/// One group in one reading. Its members' rows share it.
public final class ProcessGroup: Sendable, Equatable {
    /// The change per second between two readings. nil: nothing to compare with, or the counter went back.
    public struct Rates: Sendable, Equatable {
        public var cpu: Double?             // 1.0 = one core
        public var diskRead: Double?        // bytes per second
        public var diskWritten: Double?     // bytes per second
        public var power: Double?           // watts

        public init(cpu: Double? = nil, diskRead: Double? = nil, diskWritten: Double? = nil, power: Double? = nil) {
            (self.cpu, self.diskRead, self.diskWritten, self.power) = (cpu, diskRead, diskWritten, power)
        }
    }

    public let members: Int                 // that live
    /// false: a process whose group is not known yet may be one more member.
    public let isComplete: Bool
    /// Of the members whose memory is known, bytes.
    public let memory: Double
    public let membersWithoutMemory: Int
    public let usage: ProcessAnswer<CoalitionUsage>
    public let rates: Rates
    /// The same single member was there in both readings that `rates` compares.
    public let hasOwnRates: Bool

    init(members: Int, isComplete: Bool = true, memory: Double = 0, membersWithoutMemory: Int = 0,
         usage: ProcessAnswer<CoalitionUsage> = .notAsked, rates: Rates = Rates(), hasOwnRates: Bool = false) {
        self.members = members
        self.isComplete = isComplete
        self.memory = memory
        self.membersWithoutMemory = membersWithoutMemory
        self.usage = usage
        self.rates = rates
        self.hasOwnRates = hasOwnRates
    }

    /// Nobody else is counted here but members that ended.
    public var isOne: Bool { members == 1 && isComplete }

    public var cpuSeconds: Double? { usage.value?.cpuTicks.map { Double($0) * ProcSampler.machToNS / 1_000_000_000 } }
    /// Joules.
    public var energy: Double? { usage.value?.energy.map { Double($0) / 1_000_000_000 } }
    /// Over the time the group has lived, which is longer than its member has when that one was started again. The time in
    /// which the Mac slept is not in it, unlike in the age of a process with numbers of its own.
    public var cpuAverage: Double? {
        guard let cpuSeconds, let lived = usage.value?.lived, lived > 0 else { return nil }
        return cpuSeconds / (Double(lived) / 1_000_000_000)
    }

    public static func == (a: ProcessGroup, b: ProcessGroup) -> Bool {
        a === b || (a.members == b.members && a.isComplete == b.isComplete && a.memory == b.memory
            && a.membersWithoutMemory == b.membersWithoutMemory && a.usage == b.usage && a.rates == b.rates && a.hasOwnRates == b.hasOwnRates)
    }
}

// MARK: - The book

/// Puts the groups into the rows of each reading and remembers an earlier reading of each group for the rates. The calls
/// are made inside `fill`, which waits for them no longer than `limit`. So a paused or closed window asks nothing.
///
/// A call that hangs keeps its thread. Its group is `late` from then on, and the next `fill` asks the others with another
/// thread, up to `mostHung`.
public final class ProcessGroupBook: @unchecked Sendable {      // everything mutable only under the lock
    public static let usualLimit = 0.05
    static let mostHung = 4
    /// As in ProcessTable: readings closer to each other are not compared, the rates shown last stay.
    static let shortestSpan = 0.4

    /// What the next rates of a group are compared with.
    private struct Base {
        let usage: CoalitionUsage, time: Double
        /// All that lived then. And the single one, nil when there were others at any time since.
        let members: Set<ProcessIdentity>
        var only: ProcessIdentity?
        /// The rates shown last.
        let rates: ProcessGroup.Rates, hasOwnRates: Bool
    }

    /// The members of one group in one reading.
    private struct Gathered {
        var members: Set<ProcessIdentity> = []
        var isComplete = true, memory = 0.0, membersWithoutMemory = 0
        /// The one member, when it is certain that there is no other.
        var only: ProcessIdentity? { members.count == 1 && isComplete ? members.first : nil }
    }

    /// The answers of one `fill`. After its end nothing more is taken.
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var given: [UInt64: (ProcessAnswer<CoalitionUsage>, Double)] = [:]
        private var isOver = false
        private var waiting: CheckedContinuation<Void, Never>?

        var isOpen: Bool { lock.withLock { !isOver } }
        func wait(_ waiting: CheckedContinuation<Void, Never>) { lock.withLock { self.waiting = waiting } }
        func put(_ id: UInt64, _ answer: ProcessAnswer<CoalitionUsage>, _ time: Double) {
            lock.withLock { if !isOver { given[id] = (answer, time) } }
        }
        func end() {
            let waiting = lock.withLock {
                isOver = true
                defer { self.waiting = nil }
                return self.waiting
            }
            waiting?.resume()
        }
        var all: [UInt64: (ProcessAnswer<CoalitionUsage>, Double)] { lock.withLock { given } }
    }

    private static let work = DispatchQueue(label: "eu.illegible.prosper.process-groups", qos: .userInitiated, attributes: .concurrent)
    private static let clock = DispatchQueue(label: "eu.illegible.prosper.process-groups-clock", qos: .userInitiated)

    private let reader: any CoalitionReader
    private let limit: Double
    private let now: @Sendable () -> Double
    private let lock = NSLock()
    private var bases: [UInt64: Base] = [:]
    /// Asked and not answered yet, from any `fill`.
    private var asked: Set<UInt64> = []
    private var busy = 0
    private var isClosed = false

    public convenience init(_ reader: any CoalitionReader, limit: Double = usualLimit) {
        self.init(reader, limit: limit, now: NetworkReader.monotonicSeconds)
    }

    init(_ reader: any CoalitionReader, limit: Double, now: @escaping @Sendable () -> Double) {
        (self.reader, self.limit, self.now) = (reader, limit, now)
    }

    /// For the test that ended ones are dropped.
    var knownCount: Int { lock.withLock { bases.count } }

    /// Nothing more is asked, and what still comes is dropped.
    public func close() {
        lock.withLock {
            isClosed = true
            bases = [:]
        }
    }

    /// The rows with their groups; the rows must have their `ids`. `.coalitions` asks for the groups with a member that has no
    /// numbers of its own, `.appUse` for all, `.appMembers` for none.
    public func fill(_ rows: [ProcessRow], _ reads: ProcessReads) async -> [ProcessRow] {
        guard !reads.isDisjoint(with: .groups), !lock.withLock({ isClosed }) else {
            lock.withLock { bases = [:] }
            return rows
        }
        guard let (groups, needy) = Self.gather(rows) else {
            // Until each process has said its group, none can be called complete.
            lock.withLock { bases = [:] }
            let late = ProcessGroup(members: 0, isComplete: false, usage: .late)
            return Self.put(rows) { _ in late }
        }
        let wanted = reads.contains(.appUse) ? Array(groups.keys) : reads.contains(.coalitions) ? Array(needy) : []
        let answers = await ask(wanted)
        let made: [UInt64: ProcessGroup] = lock.withLock { isClosed ? [:] : make(groups, wanted, answers) }
        return Self.put(rows) { made[$0] }
    }

    private static func put(_ rows: [ProcessRow], _ group: (UInt64) -> ProcessGroup?) -> [ProcessRow] {
        var rows = rows
        for place in rows.indices where rows[place].state != .zombie {
            guard let id = rows[place].box?.facts.ids.value?.coalition else { continue }
            rows[place].group = group(id)
        }
        return rows
    }

    /// The groups, and those with a member without numbers. nil: some processes have not been asked for theirs yet.
    /// One that has ended and waits for its parent is no member. A process starts in its parent's group; so one that does not
    /// say its group, or is just being made, leaves that one open.
    private static func gather(_ rows: [ProcessRow]) -> ([UInt64: Gathered], Set<UInt64>)? {
        var groups: [UInt64: Gathered] = [:], needy: Set<UInt64> = [], groupOf: [Int32: UInt64] = [:], parents: [Int32] = []
        groups.reserveCapacity(rows.count)
        groupOf.reserveCapacity(rows.count)
        for row in rows where row.state != .zombie {
            let ids = row.box?.facts.ids ?? .notAsked
            guard let id = ids.value?.coalition else {
                if ids == .notAsked, row.state != .starting { return nil }
                parents.append(row.parentPID)
                continue
            }
            groupOf[row.id.pid] = id
            // The list can name a process twice.
            guard groups[id, default: Gathered()].members.insert(row.id).inserted else { continue }
            if let memory = row.numbers?.memory { groups[id]?.memory += Double(memory) } else { groups[id]?.membersWithoutMemory += 1 }
            if row.numbers == nil { needy.insert(id) }
        }
        for parent in parents { if let id = groupOf[parent] { groups[id]?.isComplete = false } }
        return (groups, needy)
    }

    private func ask(_ wanted: [UInt64]) async -> [UInt64: (ProcessAnswer<CoalitionUsage>, Double)] {
        guard !wanted.isEmpty else { return [:] }
        let answers = Answers()
        await withCheckedContinuation { waiting in
            answers.wait(waiting)
            Self.work.async {
                self.ask(wanted, answers)
                answers.end()
            }
            Self.clock.asyncAfter(deadline: .now() + limit) { answers.end() }
        }
        return answers.all
    }

    private func ask(_ wanted: [UInt64], _ answers: Answers) {
        let isFree = lock.withLock {
            guard busy < Self.mostHung else { return false }
            busy += 1
            return true
        }
        guard isFree else { return }
        defer { lock.withLock { busy -= 1 } }
        for id in wanted where answers.isOpen {
            let isMine = lock.withLock { !isClosed && asked.insert(id).inserted }
            guard isMine else { continue }
            let time = now(), answer = reader.usage(id)
            lock.withLock { _ = asked.remove(id) }
            answers.put(id, answer, time)
        }
    }

    /// Under the lock. What is not in this reading is forgotten.
    private func make(_ groups: [UInt64: Gathered], _ wanted: [UInt64],
                      _ answers: [UInt64: (ProcessAnswer<CoalitionUsage>, Double)]) -> [UInt64: ProcessGroup] {
        let wanted = Set(wanted)
        var next: [UInt64: Base] = [:], made: [UInt64: ProcessGroup] = [:]
        next.reserveCapacity(wanted.count)
        made.reserveCapacity(groups.count)
        for (id, group) in groups {
            var old = bases[id]
            if old?.only != group.only { old?.only = nil }
            var usage = ProcessAnswer<CoalitionUsage>.notAsked, rates = ProcessGroup.Rates(), hasOwnRates = false
            if wanted.contains(id) {
                usage = answers[id]?.0 ?? .late
                if case .late = usage {
                    next[id] = old                      // the next rate is over the whole time
                } else if let now = usage.value, let time = answers[id]?.1 {
                    if let old, (0..<Self.shortestSpan).contains(time - old.time) {
                        (rates, hasOwnRates) = (old.rates, old.hasOwnRates && old.only != nil)
                        next[id] = old
                    } else {
                        // None of the members from then: another group under a number given out again.
                        if let old, !old.members.isDisjoint(with: group.members) {
                            rates = Self.rates(from: old.usage, to: now, seconds: time - old.time)
                            hasOwnRates = old.only != nil
                        }
                        next[id] = Base(usage: now, time: time, members: group.members, only: group.only, rates: rates, hasOwnRates: hasOwnRates)
                    }
                }
            }
            made[id] = ProcessGroup(members: group.members.count, isComplete: group.isComplete, memory: group.memory,
                                    membersWithoutMemory: group.membersWithoutMemory, usage: usage, rates: rates, hasOwnRates: hasOwnRates)
        }
        bases = next
        return made
    }

    /// Each for itself: a counter that went back gives no rate, the others go on.
    static func rates(from before: CoalitionUsage, to now: CoalitionUsage, seconds: Double) -> ProcessGroup.Rates {
        func rate(_ field: KeyPath<CoalitionUsage, UInt64?>) -> Double? {
            guard seconds > 0, let old = before[keyPath: field], let new = now[keyPath: field], new >= old else { return nil }
            return Double(new - old) / seconds
        }
        return ProcessGroup.Rates(cpu: rate(\.cpuTicks).map { $0 * ProcSampler.machToNS / 1_000_000_000 }, diskRead: rate(\.diskRead),
                                  diskWritten: rate(\.diskWritten), power: rate(\.energy).map { $0 / 1_000_000_000 })
    }
}
