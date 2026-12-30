// #3116: how much of the GPU each program uses, for the Process Inspector.
//
// Each connection of a program to the GPU is a client below the accelerator in the IORegistry. Its `AppUsage` has the time the
// GPU has worked for it, in nanoseconds; everybody's are readable, those of root too. Measured on an M4 Pro: about 60 clients
// take 0.6 ms; the time of a job is added when the job ends; a client that is closed is gone at once, with its time; and the
// sum of all is within 2 % of "Device Utilization %" under load.

import Foundation
import IOKit

/// What macOS tells of one program and the GPU.
public struct ProcessGPU: Sendable, Equatable {
    /// How many connections it has now. 0: it does not use the GPU, and the numbers are a real 0.
    public let clients: Int
    /// The work for the connections that are open now.
    public let seconds: Double
    /// Of the whole GPU, 0 to 1; of several, of all together. nil: nothing to compare with yet.
    public let share: Double?

    init(clients: Int, seconds: Double, share: Double?) { (self.clients, self.seconds, self.share) = (clients, seconds, share) }
    static let unused = ProcessGPU(clients: 0, seconds: 0, share: 0)

    /// All programs together, never above 1. nil: not asked for, not told, or of no program with a connection known yet.
    public static func total(_ rows: [ProcessRow]) -> Double? {
        var seen: Set<ProcessIdentity> = [], isTold = false, users = 0, known = 0, sum = 0.0
        for row in rows {
            guard let use = row.gpu.value else { continue }
            isTold = true
            guard use.clients > 0, seen.insert(row.id).inserted else { continue }     // the list can name a process twice
            users += 1
            guard let share = use.share else { continue }
            known += 1
            sum += share
        }
        return !isTold || (users > 0 && known == 0) ? nil : min(sum, 1)
    }
}

/// One connection, as the registry gives it.
struct GPUClient: Sendable, Equatable {
    /// The registry never gives it out again before a restart.
    let id: UInt64
    let pid: Int32
    /// nil: it has no `AppUsage`, or one of another shape.
    let nanoseconds: UInt64?

    /// `creator`: "pid 123, name". nil: no program's.
    init?(id: UInt64, creator: Any?, usage: Any?) {
        guard let words = creator as? String, words.hasPrefix("pid "),
              let pid = Int32(words.dropFirst(4).prefix { $0.isASCII && $0.isNumber }) else { return nil }
        self.init(id: id, pid: pid, nanoseconds: Self.sum(usage))
    }
    init(id: UInt64, pid: Int32, nanoseconds: UInt64?) { (self.id, self.pid, self.nanoseconds) = (id, pid, nanoseconds) }

    /// One entry for each kind of use. With one that cannot be read the sum would be too small, so there is none.
    private static func sum(_ usage: Any?) -> UInt64? {
        guard let entries = usage as? [Any] else { return nil }
        var sum: UInt64 = 0
        for entry in entries {
            guard let number = (entry as? [String: Any])?["accumulatedGPUTime"] as? NSNumber, let time = UInt64(exactly: number) else { return nil }
            let (more, isTooLarge) = sum.addingReportingOverflow(time)
            if isTooLarge { return nil }
            sum = more
        }
        return sum
    }
}

struct GPUClients: Sendable, Equatable {
    var accelerators: Int
    var clients: [GPUClient]

    /// Without an accelerator, or where no client says how much it used, nothing is known of any program.
    var isTold: Bool { accelerators > 0 && (clients.isEmpty || clients.contains { $0.nanoseconds != nil }) }

    /// nil: programs came and went during each try, and the list would have holes.
    @Sendable static func live() -> GPUClients? {
        for _ in 0..<3 { if let all = walk() { return all } }
        return nil
    }

    private static func walk() -> GPUClients? {
        var found = GPUClients(accelerators: 0, clients: []), accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accelerators) == KERN_SUCCESS else { return found }
        defer { IOObjectRelease(accelerators) }
        while case let accelerator = IOIteratorNext(accelerators), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            found.accelerators += 1
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let child = IOIteratorNext(children), child != 0 {
                defer { IOObjectRelease(child) }
                var id: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(child, &id) == KERN_SUCCESS, let creator = property("IOUserClientCreator", of: child),
                      let client = GPUClient(id: id, creator: creator, usage: property("AppUsage", of: child)) else { continue }
                found.clients.append(client)
            }
            guard IOIteratorIsValid(children) != 0 else { return nil }
        }
        return IOIteratorIsValid(accelerators) != 0 ? found : nil
    }

    private static func property(_ key: String, of entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

/// Puts the GPU into the rows, and remembers an earlier reading of each client for the shares.
public final class ProcessGPUBook: @unchecked Sendable {        // everything mutable is under the lock
    /// Seconds. Over a longer time, a pause or sleep, a share would say little of now.
    static let longestSpan = 15.0

    private struct Known {
        /// Whose it was when it was first seen: the pid alone may be another program's by now.
        let owner: ProcessIdentity
        let nanoseconds: UInt64
    }
    private struct Base {
        let time: Double
        let clients: [UInt64: Known]
        /// The shares shown with it.
        let shares: [ProcessIdentity: Double]
    }
    private struct Use { var clients = 0, seconds = 0.0, new = 0.0, isCompared = false, isTold = false, isDoubtful = false }

    private let read: @Sendable () -> GPUClients?
    private let now: @Sendable () -> Double
    private let lock = NSLock()
    private var base: Base?
    private var isClosed = false

    public convenience init() { self.init(read: GPUClients.live, now: NetworkReader.monotonicSeconds) }
    /// `now`: as ProcessTable's, a clock that goes on during sleep.
    init(read: @escaping @Sendable () -> GPUClients?, now: @escaping @Sendable () -> Double) { (self.read, self.now) = (read, now) }

    public func close() {
        lock.withLock { (isClosed, base) = (true, nil) }
    }

    /// Not asked for, nothing is read and the last reading is forgotten: shown again, a share over the hidden time would be
    /// none of now.
    public func fill(_ rows: [ProcessRow], _ reads: ProcessReads) -> [ProcessRow] {
        let isWanted = lock.withLock { () -> Bool in
            if !reads.contains(.gpu) { base = nil }
            return reads.contains(.gpu) && !isClosed
        }
        guard isWanted else { return rows }
        let time = now()
        guard let all = read() else { return Self.put(rows) { _ in .late } }
        guard all.isTold else {
            lock.withLock { base = nil }
            return Self.put(rows) { _ in .missing }
        }
        let owners = Dictionary(rows.lazy.filter { $0.state != .zombie }.map { ($0.id.pid, $0.id) }, uniquingKeysWith: { first, _ in first })
        let uses = lock.withLock { isClosed ? [:] : take(all, owners, time) }
        return Self.put(rows) { uses[$0] ?? .given(.unused) }
    }

    /// #3240: without a list of all processes, for the popup of the GPU: `owners` is asked who the programs with a connection
    /// are. `.late`: the registry did not hold still. `.missing`: this Mac does not tell.
    func uses(_ owners: (Set<Int32>) -> [Int32: ProcessIdentity]) -> ProcessAnswer<[ProcessIdentity: ProcessAnswer<ProcessGPU>]> {
        guard !lock.withLock({ isClosed }) else { return .notAsked }
        let time = now()
        guard let all = read() else { return .late }
        guard all.isTold else {
            lock.withLock { base = nil }
            return .missing
        }
        let known = owners(Set(all.clients.map(\.pid)))
        return .given(lock.withLock { isClosed ? [:] : take(all, known, time) })
    }

    private static func put(_ rows: [ProcessRow], _ answer: (ProcessIdentity) -> ProcessAnswer<ProcessGPU>) -> [ProcessRow] {
        var rows = rows
        for place in rows.indices { rows[place].gpu = answer(rows[place].id) }
        return rows
    }

    /// Under the lock. Client by client: one that is new has no use of now, and one that is gone takes nothing away.
    private func take(_ all: GPUClients, _ owners: [Int32: ProcessIdentity], _ time: Double) -> [ProcessIdentity: ProcessAnswer<ProcessGPU>] {
        let old = base, seconds = old.map { time - $0.time } ?? -1
        let isTooSoon = (0..<ProcessTable.shortestSpan).contains(seconds)
        let isCompared = !isTooSoon && (0...Self.longestSpan).contains(seconds)
        var uses: [ProcessIdentity: Use] = [:], next: [UInt64: Known] = [:]
        next.reserveCapacity(all.clients.count)
        for client in all.clients {
            guard let owner = owners[client.pid] else { continue }      // started after the list, or ended since
            let before = old?.clients[client.id]
            var use = uses[owner] ?? Use()
            defer { uses[owner] = use }
            use.clients += 1
            guard let time = client.nanoseconds else { continue }
            next[client.id] = Known(owner: before?.owner ?? owner, nanoseconds: time)
            use.isTold = true
            use.seconds += Double(time) / 1e9
            guard let before else { continue }
            if before.owner != owner { use.isDoubtful = true }
            use.isCompared = true
            if time > before.nanoseconds { use.new += Double(time - before.nanoseconds) / 1e9 }
        }
        var shares: [ProcessIdentity: Double] = [:]
        if isCompared {
            // A long job counts when it ends, so it can bring more time than has passed.
            for (id, use) in uses where use.isCompared { shares[id] = min(use.new / seconds / Double(max(all.accelerators, 1)), 1) }
        } else if isTooSoon {
            shares = old?.shares ?? [:]
        }
        if !isTooSoon { base = Base(time: time, clients: next, shares: shares) }
        return uses.reduce(into: [:]) { answers, one in
            let (id, use) = one
            answers[id] = use.isTold && !use.isDoubtful ? .given(ProcessGPU(clients: use.clients, seconds: use.seconds, share: shares[id])) : .refused
        }
    }
}
