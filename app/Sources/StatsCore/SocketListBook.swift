// #3650: when the root helper is asked for the connections of all users, and what of its answer goes into the tab Network of
// Process Inspector. Only that tab may use this: no ctl command, extension or agent gets any of it, and it is not logged and
// not sent; into a file it comes only by the person's Save List. The tab's own reading comes first and is never waited for.

import Foundation
import os

/// What the tab has of other users' programs.
public enum SocketsTold: Sendable, Equatable {
    /// Nobody is asked: the facts of all programs are off.
    case off
    /// No answer yet.
    case late
    case given(SocketsGiven)
    /// There are more connections than the helper tells at a time.
    case tooMany
    /// No answer that can be used, for longer than one or two missed ones.
    case refused
    public var given: SocketsGiven? { if case .given(let given) = self { given } else { nil } }
}

public struct SocketsGiven: Sendable, Equatable {
    /// Of programs of other users and of macOS alone. `FlowProgram.user` says whose.
    public var flows: [NetFlow]
    /// From the last two answers.
    public var rates: [String: FlowRates]
    /// Entries that could not be read.
    public var wrong: Int
}

public final class SocketListBook: @unchecked Sendable {        // everything mutable only under the lock
    /// HelperCall.Name.connections, and the results that are an answer and that say "once more, later".
    static let call: UInt32 = 9, done: Int32 = 0, later: Set<Int32> = [6, 8]
    /// Every second reading, and at least so many seconds between two questions: the helper itself allows one a second.
    static let readings = 2, pace = 1.5
    /// So many seconds after the first missed answer the last one is not shown any more, as on the pages of a program.
    static let longestMiss = 10.0

    struct Outside: Sendable {
        /// nil: it has ended.
        var program: @Sendable (Int32) -> (program: FlowProgram, userID: UInt32)?
        var ownUser: UInt32
        var wall: @Sendable () -> Date = { Date() }

        static let live = Outside(program: { pid in
            guard let record = try? ProcessDetailSource.record(pid).get(), record.state != .zombie else { return nil }
            let path = ProcessSource.livePath(pid), user = ProcessSource.liveUserName(record.userID) ?? "user \(record.userID)"
            return (FlowProgram(id: record.id, name: ProcessTable.name(short: record.shortName, path: path), path: path, user: user), record.userID)
        }, ownUser: getuid())
    }

    private struct Last { var counts: [String: (received: UInt32, sent: UInt64)], time: Double }
    private let source: ProcessHelperSource, outside: Outside, lock = NSLock()
    private var told = SocketsTold.off, last: Last?
    private var isOut = false, askedAt: Double?, since = 0, missedAt: Double?
    /// Raised when nobody looks any more or it is off: the rates and an answer from before do not count.
    private var round = 0

    package convenience init(_ source: ProcessHelperSource) { self.init(source, .live) }
    init(_ source: ProcessHelperSource, _ outside: Outside) { (self.source, self.outside) = (source, outside) }

    /// What there is now. Off is off at once, also between two readings.
    public var now: SocketsTold {
        guard source.isOn() else {
            forget()
            return .off
        }
        return lock.withLock { told == .off ? .late : told }
    }
    /// A question is on its way.
    var isAsking: Bool { lock.withLock { isOut } }

    /// With each reading of the tab, and only then. `isPressed`: a person asked for it, so it need not be the second one.
    /// `onNew`: there is something else to show now; on no particular thread.
    public func next(isPressed: Bool = false, onNew: @escaping @Sendable () -> Void) {
        guard source.isOn() else { return forget() }
        let time = source.now()
        let asked = lock.withLock { () -> Int? in
            since += 1
            guard !isOut, askedAt.map({ !(0..<Self.pace).contains(time - $0) && (isPressed || since >= Self.readings) }) ?? true else { return nil }
            (isOut, askedAt, since) = (true, time, 0)
            return round
        }
        guard let asked else { return }
        let source = source, wall = outside.wall()
        Task.detached(priority: .userInitiated) { [weak self] in
            let answer = await source.page(Self.call, [])
            if self?.take(answer, asked, at: source.now(), wall) == true { onNew() }
        }
    }

    /// The tab is left, covered or paused: the next rate would be that of the whole time between. The connections stay until the
    /// next answer, which is asked for with the next reading.
    public func rest() {
        lock.withLock {
            round += 1          // an answer that is on its way would begin a rate
            (last, since, missedAt) = (nil, Self.readings, nil)
        }
    }
    /// The window closes, or it is off.
    public func forget() {
        lock.withLock {
            round += 1
            (told, last, since, missedAt) = (.off, nil, Self.readings, nil)
        }
    }

    /// nil: it has ended, or it is a program of this person.
    public func program(_ pid: Int32) -> FlowProgram? { outside.program(pid).flatMap { $0.userID == outside.ownUser ? nil : $0.program } }

    /// true: there is something else to show.
    private func take(_ answer: ProcessHelperAnswer?, _ asked: Int, at time: Double, _ wall: Date) -> Bool {
        let isAnswer = answer?.result == Self.done && answer?.isCut == false
        // Beside the lock: thousands of connections take a while.
        let read = isAnswer ? answer.map { found(SocketList($0.entries), wall) } : nil
        return lock.withLock {
            isOut = false
            guard asked == round, source.isOn() else { return false }
            if let read, !read.flows.isEmpty || read.wrong == 0 {
                told = .given(SocketsGiven(flows: read.flows, rates: rates(read.counts, time), wrong: read.wrong))
                missedAt = nil
                return true
            }
            let before = told.given == nil ? told : nil
            if answer?.isCut == true {
                (told, last, missedAt) = (.tooMany, nil, nil)
            } else {
                let first = missedAt ?? time, isLong = !(0...Self.longestMiss).contains(time - first)
                missedAt = first
                guard isLong || told.given == nil && !Self.later.contains(answer?.result ?? -1) else { return false }
                (told, last) = (.refused, nil)
            }
            return told != before
        }
    }

    private typealias Found = (flows: [NetFlow], counts: [String: (received: UInt32, sent: UInt64)], wrong: Int)
    /// Those of other users' programs that still run. One that began after the question has only the number of an ended one.
    private func found(_ list: SocketList, _ asked: Date) -> Found {
        var programs: [Int32: FlowProgram?] = [:], all: Found = ([], [:], list.wrong)
        for one in list.all {
            let program = programs[one.pid] ?? outside.program(one.pid).flatMap { $0.userID == outside.ownUser || $0.program.id.started > asked ? nil : $0.program }
            programs[one.pid] = .some(program)
            guard let program else { continue }
            let id = "all \(one.pid) \(program.id.startSeconds) \(program.id.startMicroseconds) \(one.generation)"
            all.flows.append(NetFlow(id: id, program: program, socket: one.socket, received: one.received, sent: one.sent))
            all.counts[id] = (one.receivedLow, one.sent)
        }
        return all
    }

    /// Under the lock.
    private func rates(_ counts: [String: (received: UInt32, sent: UInt64)], _ time: Double) -> [String: FlowRates] {
        defer { last = Last(counts: counts, time: time) }
        guard let last, time > last.time else { return [:] }
        let seconds = time - last.time
        return counts.reduce(into: [:]) { all, one in
            guard let old = last.counts[one.key], one.value.sent >= old.sent else { return }
            all[one.key] = FlowRates(received: Double(one.value.received &- old.received) / seconds, sent: Double(one.value.sent - old.sent) / seconds)
        }
    }
}

extension FlowReading {
    /// Both together. A connection that the tab's own reading has stands once: that one knows more.
    public func with(_ others: SocketsGiven?) -> FlowReading {
        guard let others, !others.flows.isEmpty else { return self }
        func ends(_ flow: NetFlow) -> String? {
            guard flow.socket.kind == .tcp, let local = flow.socket.local, let remote = flow.socket.remote else { return nil }
            return "\(local.host)%\(local.zone) \(local.port) \(remote.host)%\(remote.zone) \(remote.port)"
        }
        let own = Set(flows.compactMap(ends))
        var all = self
        all.flows += others.flows.filter { ends($0).map { !own.contains($0) } ?? true }
        return all
    }
}
