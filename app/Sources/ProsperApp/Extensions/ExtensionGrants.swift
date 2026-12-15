import Foundation
import ProsperExtensionKit

// #2624: the extension API v2 grants model (docs/extension-api-v2.md section 6), without UI. Grants are an axis next to
// Trust and System Access: an untrusted record holds nothing, a bundled system extension holds every grant implicitly,
// the requested feed grants are granted together on enable, each action grant starts off and is answered once per
// extension, and system.helper is its own switch. Enforcement (feeds, actions, terminal streams) is later phases.

extension Grant {
    /// The four kinds section 6 treats differently: feeds (granted together), actions (answered once at first use),
    /// the passive terminal read, and the system helper (its own switch).
    enum Kind: String, Sendable { case feed, action, passive, system }

    var kind: Kind {
        switch self {
        case .feedSessions, .feedQuestions, .feedPRs, .feedFiles, .feedLedger, .feedCCPool: return .feed
        case .actAnswer, .actSessionsStart, .actSessionsStop, .terminalWrite: return .action
        case .terminalRead: return .passive
        case .systemHelper: return .system
        }
    }

    /// An action grant (`act.*`, `terminal.write`): starts off and is confirmed once per extension at first use.
    var isAction: Bool { kind == .action }
}

/// What the store needs to know about an extension: its id, its trust, whether it is bundled, and what it requests.
struct GrantHolder: Sendable, Equatable {
    let id: String
    let trusted: Bool
    let isSystem: Bool
    let requested: [Grant]
}

extension ExtensionRecord {
    var grantHolder: GrantHolder {
        GrantHolder(id: id, trusted: trusted, isSystem: isSystem, requested: manifest.requestedGrants)
    }
}

/// The session a scope is checked against: its dch name and the names of the groups it falls in.
struct GrantSession: Sendable, Equatable {
    let name: String
    let groups: [String]

    init(name: String, groups: [String] = []) {
        self.name = name
        self.groups = groups
    }
}

/// A grant's scope: every session, the sessions in some dch groups, or some sessions by name.
enum GrantScope: Codable, Sendable, Equatable {
    case all
    case groups([String])
    case names([String])

    func covers(_ session: GrantSession) -> Bool {
        switch self {
        case .all: return true
        case .groups(let gs): return session.groups.contains { gs.contains($0) }
        case .names(let ns): return ns.contains(session.name)
        }
    }

    /// The ctl form: {kind: "all"|"groups"|"names", values: [..]}.
    var kindName: String {
        switch self {
        case .all: return "all"
        case .groups: return "groups"
        case .names: return "names"
        }
    }

    var values: [String] {
        switch self {
        case .all: return []
        case .groups(let v), .names(let v): return v
        }
    }
}

/// One grant of one extension as stored.
struct GrantEntry: Codable, Sendable, Equatable {
    var granted: Bool
    var scope: GrantScope = .all
    /// The first-use answer of an action grant (true: allowed, false: refused); nil until answered, cleared by a revoke.
    var answer: Bool? = nil
}

/// #2624: the grants each extension holds, keyed by extension id, persisted as one JSON value in the app's defaults
/// (as trust and "Allow on iPhone" are, ExtensionRegistry). Thread-safe: later phases check grants off the main actor.
/// Rows pass a scratch defaults and their own notification center.
final class ExtensionGrantStore: @unchecked Sendable {
    static let shared = ExtensionGrantStore()

    /// Posted on `center` whenever a grant an extension held is taken away (revoke, revokeAll, setGrant off; the
    /// registry's uninstall, untrust and forgetStoredTrust call revokeAll).
    /// userInfo: "id" (String), "grants" ([String], the grant names taken away). Streams and subscriptions observe it.
    static let didRevoke = Notification.Name("ExtensionGrantStore.didRevoke")
    /// Posted on `center` when a grant's scope changes (setScope). userInfo: "id" (String), "grants" ([String], the one
    /// grant name), "scope" (String: all, groups or names). Open feeds re-filter their rows against the new scope.
    static let didChangeScope = Notification.Name("ExtensionGrantStore.didChangeScope")
    static let defaultsKey = "extensionGrants"

    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let lock = NSLock()
    /// id -> grant name -> entry. Names are kept as strings so a grant a newer Prosper wrote survives a round trip.
    private var table: [String: [String: GrantEntry]]   // guarded by `lock`

    init(defaults: UserDefaults = Preferences.defaults, center: NotificationCenter = .default) {
        self.defaults = defaults
        self.center = center
        if let data = defaults.data(forKey: Self.defaultsKey),
           let t = try? JSONDecoder().decode([String: [String: GrantEntry]].self, from: data) {
            table = t
        } else {
            table = [:]
        }
    }

    // MARK: reads

    /// Whether `holder` may use `grant`. An untrusted record holds nothing; a bundled system extension holds every
    /// grant; any other holds a grant only when it requests it, it is granted, and (with a session) its scope covers it.
    /// With no session the answer is "granted at all": a feed filters its rows by `scope(_:_:)` itself.
    func isGranted(_ holder: GrantHolder, _ grant: Grant, session: GrantSession? = nil) -> Bool {
        guard holder.trusted else { return false }
        if holder.isSystem { return true }
        guard holder.requested.contains(grant), let e = entry(holder.id, grant), e.granted else { return false }
        guard let session else { return true }
        return e.scope.covers(session)
    }

    /// The stored entry (nil: never set). Raw: no trust or system rule applied.
    func entry(_ id: String, _ grant: Grant) -> GrantEntry? {
        lock.withLock { table[id]?[grant.rawValue] }
    }

    func scope(_ id: String, _ grant: Grant) -> GrantScope { entry(id, grant)?.scope ?? .all }

    /// An action grant still waiting for its one first-use answer (requested, not answered, the holder can hold it).
    func needsFirstUse(_ holder: GrantHolder, _ grant: Grant) -> Bool {
        grant.isAction && holder.trusted && !holder.isSystem && holder.requested.contains(grant)
            && entry(holder.id, grant)?.answer == nil
    }

    /// The grant names stored for `id`, sorted.
    func storedGrants(_ id: String) -> [String] { lock.withLock { (table[id] ?? [:]).keys.sorted() } }

    // MARK: writes

    /// Grants every requested `feed.*` grant at once (the enable sheet's one click). Untrusted or system: nothing.
    /// Returns the grants it turned on.
    @discardableResult
    func grantFeeds(_ holder: GrantHolder) -> [Grant] {
        guard holder.trusted, !holder.isSystem else { return [] }
        let feeds = holder.requested.filter { $0.kind == .feed }
        return mutate(holder.id) { row in
            feeds.filter { g in
                var e = row[g.rawValue] ?? GrantEntry(granted: false)
                guard !e.granted else { return false }
                e.granted = true
                row[g.rawValue] = e
                return true
            }
        }
    }

    /// Turns one requested grant on or off (the Settings switch; for an action grant also its answer). Untrusted, system
    /// or not requested: refused (false). Turning a held grant off is a revocation and posts `didRevoke`.
    @discardableResult
    func setGrant(_ holder: GrantHolder, _ grant: Grant, _ on: Bool) -> Bool {
        guard holder.trusted, !holder.isSystem, holder.requested.contains(grant) else { return false }
        let was = mutate(holder.id) { row -> Bool in
            var e = row[grant.rawValue] ?? GrantEntry(granted: false)
            let was = e.granted
            e.granted = on
            if grant.isAction { e.answer = on }
            row[grant.rawValue] = e
            return was
        }
        if was && !on { postRevoke(holder.id, [grant.rawValue]) }
        return true
    }

    /// The first-use strip's answer for an action grant: set once per extension, so a second answer is refused (false)
    /// until a revoke clears it. Not an action grant, untrusted, system or not requested: refused.
    @discardableResult
    func answerFirstUse(_ holder: GrantHolder, _ grant: Grant, allow: Bool) -> Bool {
        guard needsFirstUse(holder, grant) else { return false }
        return setGrant(holder, grant, allow)
    }

    /// Sets the scope of a stored or new entry (its granted state stays). Untrusted, system or not requested: false.
    /// An empty group or name list is refused: it would read as "no session" with the grant still shown on.
    /// A scope that changes posts `didChangeScope` (narrowed or widened alike: open feeds re-filter their rows).
    @discardableResult
    func setScope(_ holder: GrantHolder, _ grant: Grant, _ scope: GrantScope) -> Bool {
        guard holder.trusted, !holder.isSystem, holder.requested.contains(grant) else { return false }
        if scope != .all, scope.values.isEmpty { return false }
        let changed = mutate(holder.id) { row -> Bool in
            var e = row[grant.rawValue] ?? GrantEntry(granted: false)
            let changed = e.scope != scope
            e.scope = scope
            row[grant.rawValue] = e
            return changed
        }
        if changed {
            center.post(name: Self.didChangeScope, object: self,
                        userInfo: ["id": holder.id, "grants": [grant.rawValue], "scope": scope.kindName])
        }
        return true
    }

    /// Takes one grant away: off, its first-use answer cleared (asked again next time), its scope kept. Returns whether
    /// it was held; only then is `didRevoke` posted.
    @discardableResult
    func revoke(_ id: String, _ grant: Grant) -> Bool {
        let was = mutate(id) { row -> Bool in
            guard var e = row[grant.rawValue] else { return false }
            let was = e.granted
            e.granted = false
            e.answer = nil
            row[grant.rawValue] = e
            return was
        }
        if was { postRevoke(id, [grant.rawValue]) }
        return was
    }

    /// Drops every grant of `id` (uninstall, untrust, Revoke all). Posts `didRevoke` with the grants that were held,
    /// when there were any. Returns them.
    @discardableResult
    func revokeAll(_ id: String) -> [String] {
        let held: [String] = lock.withLock {
            let row = table.removeValue(forKey: id) ?? [:]
            persistLocked()
            return row.filter { $0.value.granted }.keys.sorted()
        }
        if !held.isEmpty { postRevoke(id, held) }
        return held
    }

    /// Puts back an entry exactly as it was (ctl's Undo of a revoke); nil removes it. No notification: nothing is taken.
    func restore(_ id: String, _ grant: Grant, _ entry: GrantEntry?) {
        mutate(id) { row in row[grant.rawValue] = entry }
    }

    // MARK: private

    @discardableResult
    private func mutate<T>(_ id: String, _ body: (inout [String: GrantEntry]) -> T) -> T {
        lock.withLock {
            var row = table[id] ?? [:]
            let out = body(&row)
            table[id] = row.isEmpty ? nil : row
            persistLocked()
            return out
        }
    }

    private func persistLocked() {
        if table.isEmpty { defaults.removeObject(forKey: Self.defaultsKey); return }
        if let data = try? JSONEncoder().encode(table) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    private func postRevoke(_ id: String, _ grants: [String]) {
        center.post(name: Self.didRevoke, object: self, userInfo: ["id": id, "grants": grants])
    }
}
