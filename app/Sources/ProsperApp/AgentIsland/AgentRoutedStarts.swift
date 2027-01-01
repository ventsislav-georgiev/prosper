import Foundation
import os
import ProsperDCH
import ProsperEngineKernel

// #3595: which sessions Prosper itself started through the account pool, so that the agents map can say "No use today" of one
// the pool has not counted yet. Kept per Mac in the host's defaults: the session's place in dch's list and when its start ran;
// never an address, a token, an account or a command.

/// One start through the pool that worked.
struct AgentRoutedStart: Codable, Equatable, Sendable {
    var dir: String
    var name: String
    /// Seconds since 1970: right before dch was run for it, and when dch had answered.
    var from: Double
    var to: Double

    var key: AgentSessionKey { AgentSessionKey(dir: dir, name: name) }

    /// Whether `record`, the one dch has of the session that runs now, is of this start. A name can be used again, by hand or
    /// while Prosper is not running; dch's `started` (whole seconds) is of the session and stays over a Restart.
    func isOf(_ record: DchHistoryRecord) -> Bool {
        record.key == key && record.started >= from.rounded(.down) && record.started <= to
    }
}

@MainActor
enum AgentRoutedStarts {
    static let storeKey = "agentRoutedStarts"
    /// The oldest go first. Only a start and a look of the map write, so sessions nobody looks at do not pile up.
    nonisolated static let most = 200

    static func kept(in d: UserDefaults = EngineHost.current.defaults) -> [AgentRoutedStart] {
        d.data(forKey: storeKey).flatMap { try? PropertyListDecoder().decode([AgentRoutedStart].self, from: $0) } ?? []
    }

    /// A start of `key` worked: through the pool (`start`), or not (nil), which takes an older yes away.
    static func began(_ key: AgentSessionKey, _ start: AgentRoutedStart?, in d: UserDefaults = EngineHost.current.defaults) {
        keep(kept(in: d).filter { $0.key != key } + (start.map { [$0] } ?? []), in: d)
    }

    static func keep(_ starts: [AgentRoutedStart], in d: UserDefaults = EngineHost.current.defaults) {
        guard starts != kept(in: d) else { return }
        guard !starts.isEmpty, let data = try? PropertyListEncoder().encode(Array(starts.suffix(most))) else { return d.removeObject(forKey: storeKey) }
        d.set(data, forKey: storeKey)
    }
}

/// What one start of a session learns on its way: whether the env dch gets leads to the pool. Asked on the runner's queue
/// with the very env of the run, so a pool turned off in between counts as off.
final class AgentRouteNote: Sendable {
    /// Whether a command with this env goes through the pool (AgentIslandController.poolRoutes).
    typealias Routes = @Sendable (_ argv: [String], _ env: [String: String]) -> Bool
    private let routes: Routes?
    private let from = OSAllocatedUnfairLock<Double?>(initialState: nil)

    init(_ routes: Routes?) { self.routes = routes }

    func look(_ argv: [String], _ env: [String: String]) {
        guard routes?(argv, env) == true else { return }
        from.withLock { $0 = Date().timeIntervalSince1970 }
    }

    /// The start worked, as `key`.
    @MainActor func worked(_ key: AgentSessionKey) {
        AgentRoutedStarts.began(key, from.withLock { $0 }.map {
            AgentRoutedStart(dir: key.dir, name: key.name, from: $0, to: Date().timeIntervalSince1970)
        })
    }
}

/// The map's look at the kept starts, for as long as one map is open: which of them are of the sessions that run now. It
/// reads dch's records of those sessions, off main, when the map opens and when one of them is another than at the last look.
@MainActor
final class AgentRoutedLook {
    /// A start is kept this long without being listed: the list can be a little behind it.
    static let listSlack: Double = 60
    private struct Asked: Equatable { var start: AgentRoutedStart, sessionID: String? }
    private(set) var yes: Set<AgentSessionKey> = []
    private var asked: [Asked] = []
    private var reading: Task<Void, Never>?

    deinit { reading?.cancel() }

    /// `done`, on main: `yes` is another one now. Never called once this is let go of.
    func look(_ sessions: [AgentSession], read: @escaping @Sendable ([AgentSession]) -> [DchHistoryRecord], done: @escaping @MainActor () -> Void) {
        let kept = AgentRoutedStarts.kept()
        guard !kept.isEmpty || !asked.isEmpty else { return }
        let byKey = Dictionary(sessions.filter { $0.key.remoteHost == nil }.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let now = kept.compactMap { s in byKey[s.key].map { Asked(start: s, sessionID: $0.claudeSessionID) } }
        guard now != asked else { return }
        asked = now
        reading?.cancel()
        // One that is asked about anew is not known until its record is read.
        yes.formIntersection(now.map(\.start.key))
        let rows = now.compactMap { byKey[$0.start.key] }
        reading = Task { [weak self] in
            let records = rows.isEmpty ? [] : await Task.detached { read(rows) }.value
            guard !Task.isCancelled, let self else { return }
            self.land(records, now.map(\.start), listed: Set(byKey.keys), done)
        }
    }

    private func land(_ records: [DchHistoryRecord], _ starts: [AgentRoutedStart], listed: Set<AgentSessionKey>, _ done: @MainActor () -> Void) {
        let byKey = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let new = Set(starts.filter { s in byKey[s.key].map(s.isOf) == true }.map(\.key))
        // Gone: no session of that name is listed, or the one that is began at another time. No list at all says nothing.
        let old = Date().timeIntervalSince1970 - Self.listSlack
        if !listed.isEmpty {
            AgentRoutedStarts.keep(AgentRoutedStarts.kept().filter { s in
                s.to > old || (listed.contains(s.key) && byKey[s.key].map(s.isOf) != false)
            })
        }
        guard new != yes else { return }
        yes = new
        done()
    }
}
