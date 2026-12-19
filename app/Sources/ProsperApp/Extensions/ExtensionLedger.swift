import ProsperExtensions
import Foundation
import ProsperExtensionKit
import ProsperLedger

// #2663: phase 5b of docs/extension-api-v2.md section 4, the ledger feed over the mode (b) connection:
// ledger.questions (a pull) and ledger.changed (a push on a change of the ledger file or its -wal), both behind
// feed.ledger. The ledger is the agent kit's SQLite file the user picked for the record in Settings > Extensions; it is
// opened read-only (SQLITE_OPEN_READONLY), read and closed per call, off main. No path is ever guessed: a record with no
// file set is answered failed.
// #2684: the reader (LedgerReader), the watch target and the watcher port live in the Ledger component (ProsperLedger,
// docs/prosper-as-library.md section 3 step 10). What stays here is the extension-API glue: the per-record path setting
// and its grant link, the feed's arguments, rate, audit and JSON, and the live FSEvents watcher (ExtensionFSWatch).

// MARK: - the path setting

/// #2663: the ledger file each extension record reads, by record id, persisted as one JSON value in the app's defaults
/// (as the grants are, ExtensionGrantStore). A path is stored resolved (symlinks, `~`), and never a secret path
/// (SecretPaths.denies) or one inside ~/.claude. Thread-safe: the feed reads it off main. `listener` runs after a
/// change with the record id (the ledger feed re-watches that record's file).
final class ExtensionLedgerPaths: @unchecked Sendable {
    static let shared = ExtensionLedgerPaths(revokes: ExtensionGrantStore.shared)
    static let storeKey = "extensionLedgerPaths"

    private let store: UserDefaults
    private let lock = NSLock()
    private var table: [String: String]                    // guarded by `lock`
    private var listener: (@Sendable (String) -> Void)?    // guarded by `lock`
    /// #2664 (QA q1702 n1, r1): the didRevoke observation of one grant store, on the center that store posts on; both
    /// set once in init, removed in deinit.
    private let revokeCenter: NotificationCenter?
    private var revokeObserver: NSObjectProtocol?

    /// `revokes`: the grant store whose didRevoke this observes (posted on `center`, the one that store was made with):
    /// a revoke that takes feed.ledger from a record clears that record's path, whatever route took the grant (Settings'
    /// Remove, an update that stops asking, the Grants switch, Revoke all, ctl). nil: no observation. Only that store's
    /// notifications count (a different store's revoke of the same id is not this one's).
    init(defaults: UserDefaults = Preferences.defaults, revokes: ExtensionGrantStore? = nil,
         center: NotificationCenter = .default) {
        store = defaults
        if let data = defaults.data(forKey: Self.storeKey),
           let t = try? JSONDecoder().decode([String: String].self, from: data) {
            table = t
        } else {
            table = [:]
        }
        if let revokes {
            // A revoke that landed before this store existed (it is lazy) was missed: a stored path with no
            // feed.ledger grant in `revokes` goes now, and the result is persisted.
            let kept = table.filter { revokes.entry($0.key, .feedLedger)?.granted == true }
            if kept.count != table.count {
                table = kept
                if kept.isEmpty {
                    defaults.removeObject(forKey: Self.storeKey)
                } else if let data = try? JSONEncoder().encode(kept) {
                    defaults.set(data, forKey: Self.storeKey)
                }
            }
            revokeCenter = center
            revokeObserver = center.addObserver(forName: ExtensionGrantStore.didRevoke, object: revokes, queue: nil) {
                [weak self] note in
                guard let id = note.userInfo?["id"] as? String,
                      let grants = note.userInfo?["grants"] as? [String],
                      grants.contains(Grant.feedLedger.rawValue) else { return }
                self?.set(id, nil)
            }
        } else {
            revokeCenter = nil
        }
    }

    deinit {
        if let revokeObserver { revokeCenter?.removeObserver(revokeObserver) }
    }

    func setListener(_ l: (@Sendable (String) -> Void)?) { lock.withLock { listener = l } }

    /// The stored path of record `id`; nil when none is set.
    func path(_ id: String) -> String? { lock.withLock { table[id] } }

    /// `path` as it is stored: resolved, absolute, and allowed; nil when it is refused (empty, relative, a secret path,
    /// or inside ~/.claude as written or resolved).
    static func allowed(_ path: String) -> String? {
        // A relative path would resolve against the app's working folder: refused as written.
        guard (path as NSString).expandingTildeInPath.hasPrefix("/"), let real = SecretPaths.resolve(path),
              real.hasPrefix("/") else { return nil }
        guard !SecretPaths.denies(real), !ExtensionFiles.pointsIntoClaude(path),
              !ExtensionFiles.pointsIntoClaude(real) else { return nil }
        return real
    }

    /// Sets (a path) or clears (nil) record `id`'s ledger file. A refused path changes nothing and answers false.
    @discardableResult
    func set(_ id: String, _ path: String?) -> Bool {
        let value: String?
        if let path {
            guard let real = Self.allowed(path) else { return false }
            value = real
        } else {
            value = nil
        }
        let notify: (@Sendable (String) -> Void)? = lock.withLock {
            guard table[id] != value else { return nil }
            table[id] = value
            if table.isEmpty {
                store.removeObject(forKey: Self.storeKey)
            } else if let data = try? JSONEncoder().encode(table) {
                store.set(data, forKey: Self.storeKey)
            }
            return listener
        }
        notify?(id)
        return true
    }

    /// #2664 (QA q1692 r3): the one rule for a record that has just lost grants (uninstall, untrust, forget, an added app's
    /// Remove or untrust): its ledger path is cleared, which stops the watch (the listener), unless `grants` still holds
    /// feed.ledger for it, as a kept native-only record does after a drop that left that grant. A reinstall or a re-trust
    /// so never regains read access to a file chosen for the old record.
    func clearUnlessHeld(_ id: String, grants: ExtensionGrantStore) {
        if grants.entry(id, .feedLedger)?.granted == true { return }
        set(id, nil)
    }
}

// MARK: - the watcher

/// #2684: the watch target and the watcher port are the Ledger component's (ProsperLedger/LedgerWatch.swift); these
/// names keep the feed's and the rows' spelling.
typealias ExtensionLedgerWatchTarget = LedgerWatchTarget
typealias ExtensionLedgerWatcher = LedgerWatcher

/// The live watcher: one host-side ExtensionFSWatch watch on the ledger's folder, filtered to its two names, under an
/// extension id of its own so `stop` takes it away.
/// #2663 (QA q1692 r2): every watch and stop runs through `run`, one FIFO path onto the main actor (the main queue),
/// in the order they were called, so a Clear quickly followed by a set ends watched. ExtensionLedger calls them under
/// its lock, so that order is the order of its decisions.
struct LiveExtensionLedgerWatcher: ExtensionLedgerWatcher {
    typealias Run = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void
    static let mainQueue: Run = { op in DispatchQueue.main.async { MainActor.assumeIsolated { op() } } }

    /// Seam: where the operations run, in call order. Live: async on the main queue; rows collect them.
    let run: Run

    init(run: @escaping Run = LiveExtensionLedgerWatcher.mainQueue) { self.run = run }

    static func watchID(_ key: String) -> String { "ledger\u{1}" + key }

    func watch(key: String, target: ExtensionLedgerWatchTarget, onChange: @escaping @Sendable () -> Void) {
        let id = Self.watchID(key)
        run {
            ExtensionFSWatch.shared.removeAll(extensionID: id)
            ExtensionFSWatch.shared.watch(extensionID: id, path: target.folder, handler: "",
                                          onPaths: { paths, more in if target.touches(paths, more: more) { onChange() } })
        }
    }

    func stop(key: String) {
        let id = Self.watchID(key)
        run { ExtensionFSWatch.shared.removeAll(extensionID: id) }
    }
}

// MARK: - the feed

/// ledger.questions and the ledger.changed watch: the arguments, the record's path, the 1/s rate per extension, then a
/// read-only read of at most maxRows questions. Every refusal writes one audit line ("refused", the cause as its reason),
/// as ExtensionFiles does; a read that fails answers failed and is not a refusal.
final class ExtensionLedger: @unchecked Sendable {
    static let maxRows = ProsperExtensionLimits.ledgerMaxRows
    static let interval: TimeInterval = 1
    static let states = ["open", "answered", "dropped", "note"]
    static let noPathMessage = "no ledger file is set for this extension in Settings"
    static let refusedPathMessage = "the ledger file set in Settings is not one extensions may read"
    static let unreadMessage = "the ledger file could not be read as a ledger"
    static let argsMessage = "ledger.questions takes {project?, state?}: project a string, state one of open, answered, dropped, note"
    static let rateMessage = "at most one ledger.questions per second"
    /// #2671: a question's body, in UTF-8 bytes.
    static let maxBodyBytes = 8 << 10
    static let projectsRateMessage = "at most one ledger.projects per second"

    /// The app's: the paths set in Settings, FSEvents, audited (no audit file under XCTest).
    static let shared = ExtensionLedger(paths: .shared, watcher: LiveExtensionLedgerWatcher(),
                                        audit: NSClassFromString("XCTestCase") == nil ? ExtensionAuditLog.shared : nil)

    let paths: ExtensionLedgerPaths
    let watcher: ExtensionLedgerWatcher
    let audit: ExtensionAuditLog?
    private let now: @Sendable () -> TimeInterval

    private let lock = NSLock()
    private var lastRead: [String: TimeInterval] = [:]                  // guarded by `lock`: by extension id
    private var watched: [String: @Sendable () -> Void] = [:]           // guarded by `lock`: by record id

    init(paths: ExtensionLedgerPaths, watcher: ExtensionLedgerWatcher, audit: ExtensionAuditLog?,
         now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.paths = paths
        self.watcher = watcher
        self.audit = audit
        self.now = now
        // A path changed in Settings: a watched record watches its new file (or none).
        paths.setListener { [weak self] id in self?.rewatch(id) }
    }

    // MARK: ledger.questions

    /// The filters of a request: `project` and `state` (case-folded), each optional. nil: a bad argument.
    static func filters(_ request: Request) -> (project: String?, state: String?)? {
        var project: String?, state: String?
        switch request.args["project"] {
        case nil, .null?: project = nil
        case .string(let s)?: project = s
        default: return nil
        }
        switch request.args["state"] {
        case nil, .null?: state = nil
        case .string(let s)?:
            let folded = s.lowercased()
            guard states.contains(folded) else { return nil }
            state = folded
        default: return nil
        }
        return (project, state)
    }

    /// `ledger.questions {project?, state?}` -> `{questions:[{id, project, text, body, asked_at, state, session?}]}` (#2671: body), in this
    /// order: the arguments (failed), a path set for the record (failed), the path still allowed (failed: a folder on
    /// it may have been swapped for a symlink into a secret root since it was set), the rate (rate_limited: one read
    /// per extension per second), then the read off main (failed with one message for a missing file, a file that is
    /// not SQLite, or one with no questions table).
    func questions(_ request: Request, _ holder: GrantHolder) async -> Reply.Outcome {
        let op = request.op.rawValue
        guard let filters = Self.filters(request) else { return refuse(holder, op, .failed, Self.argsMessage) }
        guard let stored = paths.path(holder.id) else { return refuse(holder, op, .failed, Self.noPathMessage) }
        guard let path = ExtensionLedgerPaths.allowed(stored) else {
            return refuse(holder, op, .failed, Self.refusedPathMessage, reason: "secret")
        }
        guard takeSlot(holder.id) else { return refuse(holder, op, .rateLimited, Self.rateMessage) }
        let rows = await withCheckedContinuation { (c: CheckedContinuation<[JSONValue]?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                c.resume(returning: Self.read(path, project: filters.project, state: filters.state))
            }
        }
        guard let rows else { return .failure(ReplyError(code: .failed, message: Self.unreadMessage)) }
        return .success(.object(["questions": .array(rows)]))
    }

    // MARK: ledger.projects (#2671)

    /// The most paths kept per project.
    static let maxProjectPaths = 100

    /// `ledger.projects` -> `{rows:[{name, paths:[...]}]}` from the same file ledger.questions reads, in this order: a
    /// path set for the record (failed), the path still allowed (failed), the rate (rate_limited: one per extension per
    /// second, a slot of its own beside ledger.questions'), then the read-only read off main (failed with
    /// unreadMessage: a missing file, not SQLite, or no projects table). Arguments are ignored (it takes none).
    func projects(_ request: Request, _ holder: GrantHolder) async -> Reply.Outcome {
        let op = request.op.rawValue
        guard let stored = paths.path(holder.id) else {   // the same refusals as ledger.questions'
            return self.refuse(holder, op, .failed, Self.noPathMessage)
        }
        guard let path = ExtensionLedgerPaths.allowed(stored) else {
            return self.refuse(holder, op, .failed, Self.refusedPathMessage, reason: "secret")
        }
        guard takeSlot(holder.id + "\u{1}projects") else { return refuse(holder, op, .rateLimited, Self.projectsRateMessage) }
        let rows = await withCheckedContinuation { (c: CheckedContinuation<[JSONValue]?, Never>) in
            DispatchQueue.global(qos: .utility).async { c.resume(returning: Self.readProjects(path)) }
        }
        guard let rows else { return .failure(ReplyError(code: .failed, message: Self.unreadMessage)) }
        return .success(.object(["rows": .array(rows)]))
    }

    /// The projects of the ledger at `path`, by name, at most maxRows, read by the Ledger component (LedgerReader,
    /// read-only): `paths` as the reader splits them (one per line, trimmed, empty ones left out), at most
    /// maxProjectPaths, each cut as the other feeds cut strings. nil: the file did not open, is not SQLite, has no
    /// projects table, or a step failed.
    static func readProjects(_ path: String) -> [JSONValue]? {
        guard let rows = LedgerReader.projects(path, limit: maxRows) else { return nil }
        return rows.map { p in
            JSONValue.object(["name": .string(ExtensionFeeds.cut(p.name)),
                     "paths": .array(p.paths.prefix(maxProjectPaths).map { JSONValue.string(ExtensionFeeds.cut($0)) })])
        }
    }

    /// The database at `path` opened read-only (LedgerReader.openReadOnly); nil when it does not open. The caller
    /// closes it.
    static func openReadOnly(_ path: String) -> OpaquePointer? { LedgerReader.openReadOnly(path) }

    /// The questions of the ledger at `path`, read by the Ledger component (LedgerReader, read-only): OPEN first, then
    /// asked_at newest first, at most `limit` clamped to maxRows, each string cut as the other feeds cut theirs. nil:
    /// the file did not open, is not SQLite, has no questions table, or a step failed.
    static func read(_ path: String, project: String?, state: String?, limit: Int = maxRows) -> [JSONValue]? {
        guard let rows = LedgerReader.questions(path, project: project, state: state,
                                                limit: max(0, min(limit, maxRows)), bodyBytes: maxBodyBytes) else {
            return nil
        }
        return rows.map(row)
    }

    /// One row as section 4's question: id = qid, text = title, state = status lowercased, session only when not null.
    private static func row(_ q: LedgerReader.Question) -> JSONValue {
        var o: [String: JSONValue] = [
            "id": .string(ExtensionFeeds.cut(q.id)),
            "project": .string(ExtensionFeeds.cut(q.project)),
            "text": .string(ExtensionFeeds.cut(q.title, ExtensionFeeds.maxQuestionText)),
            "asked_at": .string(ExtensionFeeds.cut(q.askedAt)),
            "state": .string(ExtensionFeeds.cut(q.status.lowercased())),
        ]
        if let s = q.session { o["session"] = .string(ExtensionFeeds.cut(s)) }
        // #2671: the body, read as at most maxBodyBytes + 1 bytes (the query's substr), cut at a UTF-8 boundary
        o["body"] = .string(utf8Prefix(q.body))
        return .object(o)
    }

    /// #2671: `bytes` as text, at most `limit` bytes of it, cut at a UTF-8 boundary (LedgerReader.utf8Prefix).
    static func utf8Prefix(_ bytes: [UInt8], limit: Int = maxBodyBytes) -> String {
        LedgerReader.utf8Prefix(bytes, limit: limit)
    }

    // MARK: ledger.changed

    /// What a change of the ledger at `path` touches: its folder, kept to the database and its write-ahead log.
    static func watchTarget(_ path: String) -> ExtensionLedgerWatchTarget { ExtensionLedgerWatchTarget(path) }

    // #2663 (QA q1692 r1): watch and unwatch decide AND act under `lock`, and each rechecks the caller's subscribers
    // (`wanted`) there, so a subscribe and the last unregister of one record cannot interleave between a decision and
    // its watcher call: whichever takes `lock` second sees the other's subscriber table and the watch the first left.
    // Lock order: this lock, then the caller's (`wanted` takes the hub's), then the paths' (startWatchLocked). Nothing
    // holds the hub's or the paths' lock while it takes this one.

    /// Record `record` has a ledger.changed subscriber: its file (when one is set and allowed) is watched, and each
    /// change calls `onChange`. A record already watched is left as it is; so is one whose subscriber is gone again by
    /// the time this runs (`wanted` false, read under the lock).
    func watch(record: String, onChange: @escaping @Sendable () -> Void, wanted: () -> Bool = { true }) {
        lock.withLock {
            guard watched[record] == nil, wanted() else { return }
            watched[record] = onChange
            startWatchLocked(record, onChange)
        }
    }

    /// Record `record` may have no ledger.changed subscriber left: its watch stops, unless `wanted` (read under the
    /// lock) says one subscribed since.
    func unwatch(record: String, wanted: () -> Bool = { false }) {
        lock.withLock {
            guard watched[record] != nil, !wanted() else { return }
            watched[record] = nil
            watcher.stop(key: record)
        }
    }

    func isWatched(_ record: String) -> Bool { lock.withLock { watched[record] != nil } }

    private func rewatch(_ record: String) {
        lock.withLock {
            guard let onChange = watched[record] else { return }
            startWatchLocked(record, onChange)
        }
    }

    /// Under `lock`: the watcher told to watch the record's file, or to stop when none is set or it is refused now.
    private func startWatchLocked(_ record: String, _ onChange: @escaping @Sendable () -> Void) {
        guard let stored = paths.path(record), let path = ExtensionLedgerPaths.allowed(stored) else {
            watcher.stop(key: record)
            return
        }
        watcher.watch(key: record, target: Self.watchTarget(path), onChange: onChange)
    }

    // MARK: private

    /// The rate gate: one read per extension per `interval`.
    private func takeSlot(_ ext: String) -> Bool {
        let t = now()
        return lock.withLock {
            lastRead = lastRead.filter { t - $0.value < Self.interval }
            guard lastRead[ext] == nil else { return false }
            lastRead[ext] = t
            return true
        }
    }

    private func refuse(_ holder: GrantHolder, _ op: String, _ code: ErrorCode, _ message: String,
                        reason: String? = nil) -> Reply.Outcome {
        audit?.append(ext: holder.id, grant: Grant.feedLedger.rawValue, op: op, session: nil, outcome: "refused",
                      detail: .reason(reason ?? code.rawValue))
        return .failure(ReplyError(code: code, message: message))
    }
}
