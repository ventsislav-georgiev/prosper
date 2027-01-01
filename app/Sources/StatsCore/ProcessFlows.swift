// #3507: what each program of this person receives and sends, from the readings of FlowReader. `ProcessFlowBook` only counts;
// `ProcessFlowDesk` has the one reader of the list and of the windows of single programs, and says when it is left.

import Foundation

/// Of one program.
public struct ProcessNetwork: Sendable, Equatable {
    /// Bytes since `since`, not since the program started.
    public let received: UInt64, sent: UInt64
    /// nil: there is no second reading yet.
    public let rates: FlowRates?
    public let since: Date
    public init(received: UInt64, sent: UInt64, rates: FlowRates?, since: Date) {
        (self.received, self.sent, self.rates, self.since) = (received, sent, rates, since)
    }
    public var total: Double { Double(received) + Double(sent) }
}

public enum ProcessRowNetwork: Sendable, Equatable {
    /// `uncounted`: macOS gave the connections without their bytes. `refused`: another person's program.
    case notAsked, paused, uncounted, refused, given(ProcessNetwork)
    public var value: ProcessNetwork? { if case .given(let value) = self { value } else { nil } }
}

public struct ProcessFlowBook: Sendable {
    private struct Bytes {
        var received: UInt64 = 0, sent: UInt64 = 0
        mutating func add(_ more: Bytes) {
            func sum(_ a: UInt64, _ b: UInt64) -> UInt64 { let (all, isOver) = a.addingReportingOverflow(b); return isOver ? .max : all }
            (received, sent) = (sum(received, more.received), sum(sent, more.sent))
        }
    }
    private var programs: [ProcessIdentity: Bytes] = [:]
    private var connections: [String: (owner: ProcessIdentity, bytes: Bytes)] = [:]
    /// Of the last two readings; nil: there are no two that follow each other.
    private var rates: [ProcessIdentity: FlowRates]?
    private var time: Double?
    /// When the newest connection that was ever read began, on the clock that they all have. One that began later is new; an
    /// older one that was missing for a reading has been counted.
    private var newest: UInt64 = 0
    /// The first reading with bytes, and the last reading.
    public private(set) var since: Date?
    private var last: Date?, isCounted = true
    public init() {}

    public mutating func take(_ reading: FlowReading, at now: Date) {
        guard reading.isCounted else {          // the connections stay: what they count meanwhile is not lost
            (isCounted, last) = (false, now)
            return rest()
        }
        let seconds = time.map { reading.time - $0 }
        if isCounted, let seconds, (0..<FlowRateBook.shortest).contains(seconds) { return }
        let isFirst = since == nil
        if isFirst { since = now }
        var new: [String: (owner: ProcessIdentity, bytes: Bytes)] = [:], gained: [ProcessIdentity: Bytes] = [:]
        for flow in reading.flows {
            let old = connections[flow.id].flatMap { $0.owner == flow.program.id ? $0 : nil }
            guard let received = flow.received, let sent = flow.sent else {
                new[flow.id] = old
                continue
            }
            let bytes = Bytes(received: received, sent: sent)
            new[flow.id] = (flow.program.id, bytes)
            if let old = old?.bytes {
                // A count that went back is another connection's, and that one began after the last reading.
                let goesOn = received >= old.received && sent >= old.sent
                gained[flow.program.id, default: Bytes()].add(goesOn ? Bytes(received: received - old.received, sent: sent - old.sent) : bytes)
            } else if !isFirst, flow.began.map({ $0 > newest }) ?? since.map({ flow.program.id.started > $0 }) ?? false {
                gained[flow.program.id, default: Bytes()].add(bytes)
            }
        }
        for (id, more) in gained { programs[id, default: Bytes()].add(more) }
        rates = seconds.flatMap { seconds in
            seconds > 0 ? gained.mapValues { FlowRates(received: Double($0.received) / seconds, sent: Double($0.sent) / seconds) } : nil
        }
        // .max: no reading has told one yet. From the first that does, new ones can be told from old ones.
        newest = reading.flows.lazy.compactMap(\.began).max().map { newest == .max ? $0 : max($0, newest) } ?? (isFirst && !reading.flows.isEmpty ? .max : newest)
        (connections, time, last, isCounted) = (new, reading.time, now, true)
    }

    /// Nobody reads for now: the next rate would be that of the whole time between.
    public mutating func rest() { (time, rates) = (nil, nil) }

    /// Of the others nothing is kept.
    public mutating func keep(_ there: Set<ProcessIdentity>) {
        if programs.contains(where: { !there.contains($0.key) }) { programs = programs.filter { there.contains($0.key) } }
        if connections.contains(where: { !there.contains($0.value.owner) }) { connections = connections.filter { there.contains($0.value.owner) } }
    }

    /// Of a program of this person. One without a connection has received nothing, and that is known.
    public func network(of id: ProcessIdentity) -> ProcessRowNetwork {
        guard isCounted else { return .uncounted }
        guard let since, let last, id.started <= last else { return .notAsked }
        let bytes = programs[id] ?? Bytes()
        return .given(ProcessNetwork(received: bytes.received, sent: bytes.sent, rates: rates.map { $0[id] ?? FlowRates(received: 0, sent: 0) }, since: since))
    }
}

/// One reader for the list and the windows of single programs. Each of them says with `hold` that it shows these numbers now;
/// when nobody does, the reader is left. While the tab Network reads, that reading is taken and this reader rests.
public final class ProcessFlowDesk: @unchecked Sendable {        // everything mutable is under `lock`
    private let reader: FlowReader, ownUser: UInt32, now: @Sendable () -> Date
    /// `turn`: one reading at a time, the tab's too.
    private let turn = NSLock(), lock = NSLock()
    private var book = ProcessFlowBook(), same = FlowSame()
    /// `paused`: #3529: those that read again only when they are asked to. The last reading stays for them: their next rate is that since
    /// then, as the one of the CPU and of the disk.
    private var holders: Set<ObjectIdentifier> = [], paused: Set<ObjectIdentifier> = [], isTabOn = false, isOpen = false, isReading = false

    public init(_ reader: FlowReader = FlowReader(), ownUser: UInt32 = getuid(), now: @escaping @Sendable () -> Date = { Date() }) {
        (self.reader, self.ownUser, self.now) = (reader, ownUser, now)
    }

    public var since: Date? { lock.withLock { book.since } }

    public func hold(_ who: ObjectIdentifier, _ isOn: Bool, isPaused: Bool = false) {
        lock.withLock {
            if isOn { holders.insert(who) } else { holders.remove(who) }
            if isPaused { paused.insert(who) } else { paused.remove(who) }
        }
        settle()
    }
    /// The tab Network reads at its own beat, or has stopped.
    public func setTab(_ isOn: Bool) {
        lock.withLock { isTabOn = isOn }
        settle()
    }

    /// Never on the main thread. Without anybody who shows it nothing is read.
    public func read() {
        turn.withLock {
            guard lock.withLock({
                guard !holders.isEmpty, !isTabOn else { return false }
                (isOpen, isReading) = (true, true)
                return true
            }) else { return }
            let answer = reader.read()
            lock.withLock {
                isReading = false
                book.take(same.take(answer), at: now())
            }
        }
        settle()
    }
    /// A reading of the tab Network, with its own reader.
    public func read(by tab: FlowReader) -> FlowReading {
        let answer = turn.withLock {
            let answer = tab.read()
            lock.withLock { book.take(same.take(answer), at: now()) }
            return answer
        }
        settle()
        return answer
    }

    /// A new reading, in these rows. Without one, what is known.
    public func fill(_ rows: [ProcessRow]) -> [ProcessRow] {
        read()
        let book = lock.withLock { book }
        var rows = rows
        for place in rows.indices {
            let row = rows[place]
            rows[place].network = row.userID == ownUser && row.state != .zombie ? book.network(of: row.id) : .refused
        }
        return rows
    }
    /// `rows`: all programs there are.
    public func keep(_ rows: [ProcessRow]) { lock.withLock { if book.since != nil { book.keep(Set(rows.lazy.map(\.id))) } } }

    private func settle() {
        let isLeft = lock.withLock { () -> Bool in
            if holders.isEmpty, paused.isEmpty, !isTabOn { book.rest() }
            guard isOpen, !isReading, holders.isEmpty || isTabOn else { return false }
            isOpen = false
            return true
        }
        if isLeft { reader.leave() }
    }
}
