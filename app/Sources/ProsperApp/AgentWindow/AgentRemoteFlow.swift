import Foundation
import ProsperDCH

/// #3190: what stays from one remote list to the next, and what a new one makes of it. A plain value, no clock of its own:
/// AgentRemoteSessions asks it for each list and ends the wait for a silent host (`release`).
struct AgentRemoteFlow {
    /// Per listed host that ever said its groups; a host that leaves the list takes its entry along.
    private(set) var kept: [String: AgentRemoteList.KeptHost] = [:]
    /// Hosts the child's first list named as stale with no rows: the rows shown before stand, stale, until the host answers.
    private(set) var held: Set<String> = []

    /// The list to show for `list`, given the one shown now. `first`: the child's first: only there does "stale, no rows"
    /// mean "not heard yet"; later it is dch dropping a host that was quiet for two minutes, and the rows go.
    mutating func take(_ list: AgentRemoteList, first: Bool, shown: AgentRemoteList) -> AgentRemoteList {
        let withRows = Set(list.rows.map(\.host))
        guard let listed = list.hosts else {   // the bare array: only its rows name hosts, and none says its groups
            held = []
            if !kept.isEmpty { kept = kept.filter { withRows.contains($0.key) } }
            let hosts = (shown.hosts ?? []).filter { withRows.contains($0.host) }   // #3295: nor an address: an old one is none
            return AgentRemoteList(rows: list.rows.map(renamed), hosts: hosts.map { .init(host: $0.host, stale: $0.stale, groups: $0.groups) })
        }
        let names = Set(listed.map(\.host))
        kept = kept.filter { names.contains($0.key) }
        for h in listed {
            guard let groups = h.groups else { continue }   // not said: the ones it said last stay
            kept[h.host, default: .init()].hear(groups) {
                Set(list.rows.lazy.filter { $0.host == h.host }.compactMap(Self.groupKey))
            }
        }
        let silent = Set(listed.lazy.filter { $0.stale && !withRows.contains($0.host) }.map(\.host))
        held = first ? silent.intersection(shown.rows.map(\.host)) : held.intersection(silent)
        let waiting = held.isEmpty ? [] : shown.rows.filter { held.contains($0.host) }.map(\.asStale)
        return AgentRemoteList(rows: (list.rows + waiting).map(renamed),
                               hosts: listed.map { .init(host: $0.host, stale: $0.stale, groups: kept[$0.host]?.groups, addr: $0.addr) })
    }

    /// The wait is over: `rows` without those of the hosts that never answered.
    mutating func release(_ rows: [AgentSidebar.Remote]) -> [AgentSidebar.Remote] {
        defer { held = [] }
        return rows.filter { !held.contains($0.host) }
    }

    private static func groupKey(_ r: AgentSidebar.Remote) -> String? {
        guard case let .named(name) = r.group else { return nil }
        return DchGroupName.nameKey(name)
    }

    /// A row that still says a renamed group's old name, under the name that group has now.
    private func renamed(_ r: AgentSidebar.Remote) -> AgentSidebar.Remote {
        guard let host = kept[r.host], !host.oldNames.isEmpty, let key = Self.groupKey(r), let id = host.oldNames[key],
              let now = host.groups?.first(where: { $0.id == id }) else { return r }
        var r = r
        r.group = .named(now.name)
        return r
    }
}

extension AgentRemoteList.KeptHost {
    /// The old names kept per host; past it, first those that no row says.
    static let maxOldNames = 16

    /// The groups the host says now. A group (by id) under another name than before leaves its old one behind; an old name
    /// is forgotten when a group has it now and when its own group is gone. `said`: the keys of the names its rows say.
    mutating func hear(_ now: [AgentRemoteList.Group], said: () -> Set<String>) {
        var fresh = Set<String>()
        for old in groups ?? [] {
            guard let id = old.id, let new = now.first(where: { $0.id == id }), new.key != old.key else { continue }
            oldNames[old.key] = id
            fresh.insert(old.key)
        }
        groups = now
        guard !oldNames.isEmpty else { return }
        let ids = Set(now.compactMap(\.id)), taken = Set(now.map(\.key))
        oldNames = oldNames.filter { ids.contains($0.value) && !taken.contains($0.key) }
        guard oldNames.count > Self.maxOldNames else { return }
        let keep = said().union(fresh), rank = { (key: String) in keep.contains(key) ? 1 : 0 }
        let order = oldNames.keys.sorted { (rank($0), $0) < (rank($1), $1) }
        for key in order.prefix(oldNames.count - Self.maxOldNames) { oldNames[key] = nil }
    }
}

/// #3190: one follow child's output, read to lists off the main thread. Each whole line is the whole list, so of the lines
/// that wait for the parser only the newest is parsed. AgentRemoteSessions drops what comes after a stop or a new child.
final class AgentRemoteFollowReader: @unchecked Sendable {
    /// The one serial queue the child delivers on and the lines are parsed on.
    static let queue = DispatchQueue(label: "prosper.agents.remote-list", qos: .utility)

    private let lock = NSLock()
    private var lines = AgentRemoteFollowLines()
    private var newest: Data?
    private var parsed = 0
    private let offMain: Bool
    private let onList: @MainActor @Sendable (AgentRemoteList) -> Void
    private let onExit: @MainActor @Sendable (Int32) -> Void

    /// `offMain` false (XCTest): all of it inline, on the main thread that calls.
    init(offMain: Bool, onList: @escaping @MainActor @Sendable (AgentRemoteList) -> Void,
         onExit: @escaping @MainActor @Sendable (Int32) -> Void) {
        (self.offMain, self.onList, self.onExit) = (offMain, onList, onExit)
    }

    /// Lines handed to the parser (tests).
    var parses: Int { lock.withLock { parsed } }

    func read(_ chunk: Data) {
        let whole = lock.withLock { () -> Bool in
            guard let line = lines.append(chunk).last else { return false }
            newest = line
            return true
        }
        // Behind the chunks already on the queue, so a line one of them completes replaces this one unparsed.
        if whole { work { self.parse() } }
    }

    /// The exit reaches the model after the last whole line.
    func exited(_ status: Int32) {
        work {
            self.parse()
            self.toMain { self.onExit(status) }
        }
    }

    /// A bad line is no answer: the model keeps what it has.
    private func parse() {
        let line = lock.withLock { () -> Data? in
            defer { newest = nil }
            if newest != nil { parsed += 1 }
            return newest
        }
        guard let line, let list = AgentRemoteList.parse(line) else { return }
        toMain { self.onList(list) }
    }

    private func work(_ job: @escaping @Sendable () -> Void) {
        if offMain { Self.queue.async(execute: job) } else { job() }
    }

    private func toMain(_ job: @escaping @MainActor @Sendable () -> Void) {
        if offMain { DispatchQueue.main.async { MainActor.assumeIsolated(job) } } else { MainActor.assumeIsolated(job) }
    }
}

/// #3364: the other Macs with a session in a group. Once in, a Mac stays as long as it has a listed session, whatever becomes
/// of the group, so the groups do not come and go with one session.
struct AgentRemoteGrouped {
    private(set) var hosts: Set<String> = []
    /// Those the child's first list has as stale with no rows: not heard yet, so they stay until `release`.
    private(set) var waits: Set<String> = []

    /// `list`: as it is shown now.
    mutating func take(_ list: AgentRemoteList, first: Bool) {
        let withRows = Set(list.rows.map(\.host))
        let silent = (list.hosts ?? []).filter { $0.stale && !withRows.contains($0.host) }.map(\.host)
        waits = (first ? hosts : waits).intersection(silent)
        hosts = hosts.intersection(withRows.union(waits))
        for r in list.rows { if case .named = r.group { hosts.insert(r.host) } }
    }

    /// The wait is over.
    mutating func release(_ rows: [AgentSidebar.Remote]) {
        waits = []
        hosts.formIntersection(rows.map(\.host))
    }
}
