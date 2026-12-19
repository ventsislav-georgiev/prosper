import Foundation
import ProsperEngineKernel
import ProsperExtensionKit

// #2624: the extension API v2 grants model (docs/extension-api-v2.md section 6), without UI. Grants are an axis next to
// Trust and System Access: an untrusted record holds nothing, a bundled system extension holds every grant implicitly,
// the requested feed grants are granted together on enable, each action grant starts off and is answered once per
// extension, and system.helper is its own switch. Enforcement (feeds, actions, terminal streams) is later phases.

extension Grant {
    /// The four kinds section 6 treats differently: feeds (granted together), actions (answered once at first use),
    /// the passive terminal read, and the system helper (its own switch).
    package enum Kind: String, Sendable { case feed, action, passive, system }

    package var kind: Kind {
        switch self {
        case .feedSessions, .feedQuestions, .feedPRs, .feedFiles, .feedLedger, .feedCCPool: return .feed
        case .actAnswer, .actSessionsStart, .actSessionsStop, .terminalWrite: return .action
        case .terminalRead: return .passive
        case .systemHelper: return .system
        }
    }

    /// An action grant (`act.*`, `terminal.write`): starts off and is confirmed once per extension at first use.
    package var isAction: Bool { kind == .action }

    /// #2663 (QA q1692 n1): a session scope (groups or names) can narrow the grant. feed.ledger (a ledger's questions,
    /// any project) and feed.ccpool (the pool's status) carry no session, so nothing could apply such a scope: their
    /// scope is all, whatever is stored, it cannot be set, and Settings shows no scope editor for them.
    package var hasSessionScope: Bool {
        switch self {
        case .feedLedger, .feedCCPool: return false
        default: return true
        }
    }
}

/// What the store needs to know about an extension: its id, its trust, whether it is bundled, and what it requests.
/// #2760: public as a type (ExtensionLuaFeedEntry carries it); its members stay `package`.
public struct GrantHolder: Sendable, Equatable {
    package let id: String
    package let trusted: Bool
    package let isSystem: Bool
    package let requested: [Grant]

    /// #2687: the memberwise init, `package` (the synthesized one is internal; the registry and mode b build one).
    package init(id: String, trusted: Bool, isSystem: Bool, requested: [Grant]) {
        self.id = id
        self.trusted = trusted
        self.isSystem = isSystem
        self.requested = requested
    }
}

/// The session a scope is checked against: its dch name and the names of the groups it falls in.
package struct GrantSession: Sendable, Equatable {
    package let name: String
    package let groups: [String]

    package init(name: String, groups: [String] = []) {
        self.name = name
        self.groups = groups
    }
}

/// A grant's scope: every session, the sessions in some dch groups, or some sessions by name.
package enum GrantScope: Codable, Sendable, Equatable {
    case all
    case groups([String])
    case names([String])

    package func covers(_ session: GrantSession) -> Bool {
        switch self {
        case .all: return true
        case .groups(let gs): return session.groups.contains { gs.contains($0) }
        case .names(let ns): return ns.contains(session.name)
        }
    }

    /// The ctl form: {kind: "all"|"groups"|"names", values: [..]}.
    package var kindName: String {
        switch self {
        case .all: return "all"
        case .groups: return "groups"
        case .names: return "names"
        }
    }

    package var values: [String] {
        switch self {
        case .all: return []
        case .groups(let v), .names(let v): return v
        }
    }
}

/// One grant of one extension as stored.
package struct GrantEntry: Codable, Sendable, Equatable {
    package var granted: Bool
    package var scope: GrantScope = .all
    /// The first-use answer of an action grant (true: allowed, false: refused); nil until answered, cleared by a revoke.
    package var answer: Bool? = nil
}

/// #2624: the grants each extension holds, keyed by extension id, persisted as one JSON value in the app's defaults
/// (as trust and "Allow on iPhone" are, ExtensionRegistry). Thread-safe: later phases check grants off the main actor.
/// Rows pass a scratch defaults and their own notification center.
package final class ExtensionGrantStore: @unchecked Sendable {
    package static let shared = ExtensionGrantStore()

    /// Posted on `center` whenever a grant an extension held is taken away (revoke, revokeAll, dropUnrequested, setGrant
    /// off; the registry's uninstall, untrust and forgetStoredTrust call revokeAll, its installLocal dropUnrequested).
    /// userInfo: "id" (String), "grants" ([String], the grant names taken away). Streams and subscriptions observe it.
    package static let didRevoke = Notification.Name("ExtensionGrantStore.didRevoke")
    /// Posted on `center` when a grant's scope changes (setScope). userInfo: "id" (String), "grants" ([String], the one
    /// grant name), "scope" (String: all, groups or names). Open feeds re-filter their rows against the new scope.
    package static let didChangeScope = Notification.Name("ExtensionGrantStore.didChangeScope")
    /// #2632: posted on `center` when a grant that was off is turned on (setGrant, the Settings switch; restore, ctl's
    /// Undo of a revoke). userInfo: "id" (String), "grants" ([String]). The helper supervisor hears system.helper here.
    package static let didGrant = Notification.Name("ExtensionGrantStore.didGrant")
    package static let defaultsKey = "extensionGrants"

    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let lock = NSLock()
    /// id -> grant name -> entry. Names are kept as strings so a grant a newer Prosper wrote survives a round trip.
    private var table: [String: [String: GrantEntry]]   // guarded by `lock`
    /// #2649: id -> how many times its entries were dropped wholesale (revokeAll, dropUnrequested), in memory only (an
    /// Undo does not outlive the app either). ctl's Undo of a revoke restores only while it is unchanged.
    private var generations: [String: Int] = [:]   // guarded by `lock`

    package init(defaults: UserDefaults = AppDefaults.store, center: NotificationCenter = .default) {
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
    package func isGranted(_ holder: GrantHolder, _ grant: Grant, session: GrantSession? = nil) -> Bool {
        guard holder.trusted else { return false }
        if holder.isSystem { return true }
        guard holder.requested.contains(grant), let e = entry(holder.id, grant), e.granted else { return false }
        guard let session else { return true }
        return scope(holder.id, grant).covers(session)
    }

    /// The stored entry (nil: never set). Raw: no trust or system rule applied.
    package func entry(_ id: String, _ grant: Grant) -> GrantEntry? {
        lock.withLock { table[id]?[grant.rawValue] }
    }

    /// The scope `grant` is held with: the stored one, or all when none is stored or the grant has no session scope
    /// (#2663, QA q1692 n1: a scope stored for feed.ledger or feed.ccpool by an older build is ignored).
    package func scope(_ id: String, _ grant: Grant) -> GrantScope {
        guard grant.hasSessionScope else { return .all }
        return entry(id, grant)?.scope ?? .all
    }

    /// An action grant still waiting for its one first-use answer (requested, not answered, the holder can hold it).
    package func needsFirstUse(_ holder: GrantHolder, _ grant: Grant) -> Bool {
        grant.isAction && holder.trusted && !holder.isSystem && holder.requested.contains(grant)
            && entry(holder.id, grant)?.answer == nil
    }

    /// The grant names stored for `id`, sorted.
    package func storedGrants(_ id: String) -> [String] { lock.withLock { (table[id] ?? [:]).keys.sorted() } }

    /// #2649: the count `restore(_:_:_:ifGeneration:)` compares; it moves whenever `id`'s entries are dropped wholesale.
    package func generation(_ id: String) -> Int { lock.withLock { generations[id] ?? 0 } }

    // MARK: writes

    /// Grants every requested `feed.*` grant at once (the enable sheet's one click). Untrusted or system: nothing.
    /// Returns the grants it turned on.
    @discardableResult
    package func grantFeeds(_ holder: GrantHolder) -> [Grant] {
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
    package func setGrant(_ holder: GrantHolder, _ grant: Grant, _ on: Bool) -> Bool {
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
        if !was && on { center.post(name: Self.didGrant, object: self, userInfo: ["id": holder.id, "grants": [grant.rawValue]]) }
        return true
    }

    /// The first-use strip's answer for an action grant: set once per extension, so a second answer is refused (false)
    /// until a revoke clears it. Not an action grant, untrusted, system or not requested: refused.
    @discardableResult
    package func answerFirstUse(_ holder: GrantHolder, _ grant: Grant, allow: Bool) -> Bool {
        guard needsFirstUse(holder, grant) else { return false }
        return setGrant(holder, grant, allow)
    }

    /// Sets the scope of a stored or new entry (its granted state stays). Untrusted, system or not requested: false.
    /// An empty group or name list is refused: it would read as "no session" with the grant still shown on.
    /// A scope that changes posts `didChangeScope` (narrowed or widened alike: open feeds re-filter their rows).
    /// #2663 (QA q1692 n1): a grant with no session scope (feed.ledger, feed.ccpool) takes none: false.
    @discardableResult
    package func setScope(_ holder: GrantHolder, _ grant: Grant, _ scope: GrantScope) -> Bool {
        guard holder.trusted, !holder.isSystem, holder.requested.contains(grant), grant.hasSessionScope else { return false }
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
    package func revoke(_ id: String, _ grant: Grant) -> Bool {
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
    package func revokeAll(_ id: String) -> [String] {
        let held: [String] = lock.withLock {
            let row = table.removeValue(forKey: id) ?? [:]
            persistLocked()
            generations[id, default: 0] &+= 1   // #2649: an Undo from before this never puts an entry back
            return row.filter { $0.value.granted }.keys.sorted()
        }
        if !held.isEmpty { postRevoke(id, held) }
        return held
    }

    /// #2649 (QA n2): at an update, drops the stored entries (granted state, first-use answer, scope) of the grants the
    /// new manifest no longer requests, so a later version that asks again starts with no grant and asks again. A name
    /// this Prosper does not know is kept (a newer Prosper wrote it). Posts `didRevoke` with the dropped grants that
    /// were held, when there were any, and returns them.
    @discardableResult
    package func dropUnrequested(_ id: String, requested: [Grant]) -> [String] {
        let held: [String] = lock.withLock {
            let row = table[id] ?? [:]
            let gone = row.keys.filter { name in Grant(rawValue: name).map { !requested.contains($0) } ?? false }
            guard !gone.isEmpty else { return [] }
            var kept = row
            for name in gone { kept[name] = nil }
            table[id] = kept.isEmpty ? nil : kept
            persistLocked()
            generations[id, default: 0] &+= 1
            return gone.filter { row[$0]?.granted == true }.sorted()
        }
        if !held.isEmpty { postRevoke(id, held) }
        return held
    }

    /// Puts back an entry exactly as it was (ctl's Undo of a revoke); nil removes it. No notification: nothing is taken.
    /// #2649 (QA n3): only while `id`'s generation is still `generation`: after an uninstall, untrust, forget or an
    /// update that dropped entries in between, nothing is put back (false), so a re-trust or reinstall starts with none.
    @discardableResult
    package func restore(_ id: String, _ grant: Grant, _ entry: GrantEntry?, ifGeneration generation: Int) -> Bool {
        var regranted = false
        let restored: Bool = lock.withLock {
            guard (generations[id] ?? 0) == generation else { return false }
            var row = table[id] ?? [:]
            regranted = row[grant.rawValue]?.granted != true && entry?.granted == true
            row[grant.rawValue] = entry
            table[id] = row.isEmpty ? nil : row
            persistLocked()
            return true
        }
        // #2632: an Undo that puts a held grant back is a grant (the helper supervisor starts it again)
        if regranted { center.post(name: Self.didGrant, object: self, userInfo: ["id": id, "grants": [grant.rawValue]]) }
        return restored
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
