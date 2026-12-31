// #3430: the log of started and ended processes: what an entry says, a ring of the newest 4,096, and the part that turns the
// words of ProcessStartWatch into entries. In memory only. No arguments of a program are ever read for it.

import Darwin
import Foundation

/// What is asked of a process that has just been noticed.
package struct ProcessLogFacts: Sendable, Equatable {
    package let id: ProcessIdentity, parent: Int32, name: String, path: String?

    package init(id: ProcessIdentity, parent: Int32, name: String, path: String?) {
        (self.id, self.parent, self.name, self.path) = (id, parent, name, path)
    }

    /// nil: it is gone, or waits only for its parent to hear of its end.
    @Sendable package static func live(_ pid: Int32) -> ProcessLogFacts? {
        guard let one = try? ProcessDetailSource.record(pid).get(), one.state != .zombie else { return nil }
        let path = ProcessSource.livePath(pid)
        return ProcessLogFacts(id: one.id, parent: one.parentPID, name: ProcessTable.name(short: one.shortName, path: path), path: path)
    }
}

/// How a program ended, as the kernel says it with the end itself.
package enum ProcessEnding: Sendable, Equatable {
    case code(Int32), signal(Int32)

    /// `status` as wait(2) has it.
    package init(status: Int32) {
        let signal = status & 0x7F
        self = signal == 0 ? .code((status >> 8) & 0xFF) : .signal(signal)
    }
}

/// Names and paths are the person's: nothing that prints this value has them.
package struct ProcessLogEntry: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package enum Kind: Sendable, Equatable { case started, replaced, ended }
    package struct Parent: Sendable, Equatable {
        package let pid: Int32, name: String?
        package init(pid: Int32, name: String?) { (self.pid, self.name) = (pid, name) }
    }
    /// Given by the ring: one more for each entry, also over a Clear.
    package internal(set) var number = 0
    package let kind: Kind, time: Date, pid: Int32
    /// nil: it ended before macOS was asked who it was. Then the name is not known either.
    package var id: ProcessIdentity?
    package var name: String?, path: String?, user: String?, parent: Parent?
    /// Of one that replaced itself: the program that it was.
    package var before: String?
    /// Of an end. `since`: it is known only that it ended after this, when the list was read before.
    package var ending: ProcessEnding?, since: Date?
    /// It became another program just before its end, and nobody saw which one: the name is the one before.
    package var isNameOld = false

    package init(_ kind: Kind, at time: Date, pid: Int32) { (self.kind, self.time, self.pid) = (kind, time, pid) }

    /// Seconds; nil: not known, or the clock was set back.
    package var lived: Double? {
        guard kind == .ended, let id else { return nil }
        let time = time.timeIntervalSince(id.started)
        return time >= 0 ? time : nil
    }

    package var description: String { "an entry of the log" }
    package var debugDescription: String { description }
    package var customMirror: Mirror { Mirror(self, children: []) }
}

/// The newest entries, the oldest first.
package struct ProcessLogRing: Sendable {
    package static let most = 4_096
    package private(set) var entries: [ProcessLogEntry] = []
    /// How many fell out at the front since the last Clear.
    package private(set) var dropped = 0
    private var next = 0

    package init() {}

    package mutating func add(_ new: [ProcessLogEntry]) {
        let tooMany = max(entries.count + new.count - Self.most, 0)
        dropped += tooMany
        entries.removeFirst(min(tooMany, entries.count))
        for (place, one) in new.enumerated().suffix(Self.most) {
            var entry = one
            entry.number = next + place
            entries.append(entry)
        }
        next += new.count
    }

    package mutating func clear() { (entries, dropped) = ([], 0) }
    /// #3437: how many a Clear has taken away, since the log is on.
    package var cleared: Int { max(next - dropped - entries.count, 0) }

    package func entry(_ number: Int) -> ProcessLogEntry? {
        guard let first = entries.first?.number, number >= first, number - first < entries.count else { return nil }
        return entries[number - first]
    }
}

/// The part beside the main thread, on the queue of the watch: one of it for each time that the log is on.
package final class ProcessLogWork: @unchecked Sendable {
    /// What one round of the watch brought.
    package struct Batch: Sendable {
        package var entries: [ProcessLogEntry] = []
        /// Were there before the log began.
        package var there: [ProcessIdentity] = []
        var isEmpty: Bool { entries.isEmpty && there.isEmpty }
    }
    private struct Known { var facts: ProcessLogFacts?, isOld = false }

    private let facts: @Sendable (Int32) -> ProcessLogFacts?, now: @Sendable () -> Date
    private let user: String?, began: Date, give: @Sendable (Batch) -> Void
    // On the queue only. `known` has the processes that run, no more.
    private var known: [Int32: Known] = [:], batch = Batch()

    /// `give` is called once a round at most.
    package init(user: String?, began: Date, facts: @escaping @Sendable (Int32) -> ProcessLogFacts?, now: @escaping @Sendable () -> Date,
                 give: @escaping @Sendable (Batch) -> Void) {
        (self.user, self.began, self.facts, self.now, self.give) = (user, began, facts, now, give)
    }

    package var ears: ProcessStartEars {
        ProcessStartEars(replaced: { [weak self] in self?.replaced($0) }, ended: { [weak self] in self?.ended($0, $1, wasReplaced: $2) }, over: { [weak self] in self?.over() })
    }

    package func found(_ pid: Int32) {
        let new = facts(pid)
        known[pid] = Known(facts: new)
        guard let new else { return }
        if new.id.started >= began { batch.entries.append(entry(.started, new, at: new.id.started)) } else { batch.there.append(new.id) }
    }

    private func replaced(_ pid: Int32) {
        guard let old = known[pid]?.facts else { return found(pid) }
        guard let new = facts(pid) else {
            known[pid]?.isOld = true
            return
        }
        guard new.id == old.id else { return found(pid) }
        known[pid] = Known(facts: new)
        // The program was read after it had replaced itself, so the log has it already.
        guard new.name != old.name || new.path != old.path else { return }
        var entry = entry(.replaced, new, at: now())
        entry.before = old.name
        batch.entries.append(entry)
    }

    private func ended(_ pid: Int32, _ status: Int32?, wasReplaced: Bool) {
        let time = now(), old = known.removeValue(forKey: pid)
        var entry = old?.facts.map { self.entry(.ended, $0, at: time) } ?? ProcessLogEntry(.ended, at: time, pid: pid)
        entry.user = user
        entry.ending = status.map(ProcessEnding.init)
        entry.isNameOld = old?.facts != nil && (wasReplaced || old?.isOld == true)
        batch.entries.append(entry)
    }

    private func over() {
        guard !batch.isEmpty else { return }
        give(batch)
        batch = Batch()
    }

    private func entry(_ kind: ProcessLogEntry.Kind, _ facts: ProcessLogFacts, at time: Date) -> ProcessLogEntry {
        var entry = ProcessLogEntry(kind, at: time, pid: facts.id.pid)
        (entry.id, entry.name, entry.path, entry.user) = (facts.id, facts.name, facts.path, user)
        entry.parent = parent(of: facts)
        return entry
    }

    /// A younger process with the parent's number is another one.
    private func parent(of one: ProcessLogFacts) -> ProcessLogEntry.Parent? {
        guard one.parent > 0, one.parent != one.id.pid else { return nil }
        if one.parent == 1 { return .init(pid: 1, name: "launchd") }
        let found = known[one.parent]?.facts ?? facts(one.parent)
        return .init(pid: one.parent, name: found.flatMap { $0.id.isYounger(than: one.id) ? nil : $0.name })
    }
}
