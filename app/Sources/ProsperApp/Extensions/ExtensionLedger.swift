import Foundation
import ProsperExtensionKit
import SQLite3

// #2663: phase 5b of docs/extension-api-v2.md section 4, the ledger feed over the mode (b) connection:
// ledger.questions (a pull) and ledger.changed (a push on a change of the ledger file or its -wal), both behind
// feed.ledger. The ledger is the agent kit's SQLite file the user picked for the record in Settings > Extensions; it is
// opened read-only (SQLITE_OPEN_READONLY), read and closed per call, off main. No path is ever guessed: a record with no
// file set is answered failed.

// MARK: - the path setting

/// #2663: the ledger file each extension record reads, by record id, persisted as one JSON value in the app's defaults
/// (as the grants are, ExtensionGrantStore). A path is stored resolved (symlinks, `~`), and never a secret path
/// (SecretPaths.denies) or one inside ~/.claude. Thread-safe: the feed reads it off main. `listener` runs after a
/// change with the record id (the ledger feed re-watches that record's file).
final class ExtensionLedgerPaths: @unchecked Sendable {
    static let shared = ExtensionLedgerPaths()
    static let storeKey = "extensionLedgerPaths"

    private let store: UserDefaults
    private let lock = NSLock()
    private var table: [String: String]                    // guarded by `lock`
    private var listener: (@Sendable (String) -> Void)?    // guarded by `lock`

    init(defaults: UserDefaults = Preferences.defaults) {
        store = defaults
        if let data = defaults.data(forKey: Self.storeKey),
           let t = try? JSONDecoder().decode([String: String].self, from: data) {
            table = t
        } else {
            table = [:]
        }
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
}

// MARK: - the watcher

/// Where the ledger feed watches a record's file. Rows pass a fake; the app's is ExtensionFSWatch (FSEvents).
protocol ExtensionLedgerWatcher: Sendable {
    /// Watches `paths` under `key` (replacing what `key` watched); `onChange` runs on any change of one of them.
    func watch(key: String, paths: [String], onChange: @escaping @Sendable () -> Void)
    func stop(key: String)
}

/// The live watcher: one host-side ExtensionFSWatch watch per path (the database file and its -wal), on the main actor,
/// under an extension id of its own so `stop` takes every one of them away at once.
struct LiveExtensionLedgerWatcher: ExtensionLedgerWatcher {
    static func watchID(_ key: String) -> String { "ledger\u{1}" + key }

    func watch(key: String, paths: [String], onChange: @escaping @Sendable () -> Void) {
        let id = Self.watchID(key)
        Task { @MainActor in
            ExtensionFSWatch.shared.removeAll(extensionID: id)
            for p in paths {
                ExtensionFSWatch.shared.watch(extensionID: id, path: p, handler: "", onChange: { onChange() })
            }
        }
    }

    func stop(key: String) {
        let id = Self.watchID(key)
        Task { @MainActor in ExtensionFSWatch.shared.removeAll(extensionID: id) }
    }
}

// MARK: - the feed

/// ledger.questions and the ledger.changed watch: the arguments, the record's path, the 1/s rate per extension, then a
/// read-only read of at most maxRows questions. Every refusal writes one audit line ("refused", the cause as its reason),
/// as ExtensionFiles does; a read that fails answers failed and is not a refusal.
final class ExtensionLedger: @unchecked Sendable {
    static let maxRows = ProsperExtensionLimits.ledgerMaxRows
    static let interval: TimeInterval = 1
    /// How long a read waits on a writer's lock (the kit writes in short transactions).
    static let busyTimeoutMS: Int32 = 500
    static let states = ["open", "answered", "dropped", "note"]
    static let noPathMessage = "no ledger file is set for this extension in Settings"
    static let refusedPathMessage = "the ledger file set in Settings is not one extensions may read"
    static let unreadMessage = "the ledger file could not be read as a ledger"
    static let argsMessage = "ledger.questions takes {project?, state?}: project a string, state one of open, answered, dropped, note"
    static let rateMessage = "at most one ledger.questions per second"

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

    /// `ledger.questions {project?, state?}` -> `{questions:[{id, project, text, asked_at, state, session?}]}`, in this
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

    /// The database at `path` opened read-only (no create, no write), with the busy timeout; nil when it does not open.
    /// The caller closes it.
    static func openReadOnly(_ path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        sqlite3_busy_timeout(db, busyTimeoutMS)
        return db
    }

    static let query = """
        SELECT qid, project, title, asked_at, status, session FROM questions
        WHERE (?1 IS NULL OR project = ?1) AND (?2 IS NULL OR status = ?2)
        ORDER BY (status = 'OPEN') DESC, asked_at DESC, project, qid LIMIT ?3
        """

    /// The questions of the ledger at `path`: OPEN first, then asked_at newest first, at most `limit`, each string cut
    /// as the other feeds cut theirs. nil: the file did not open, is not SQLite, has no questions table, or a step failed.
    static func read(_ path: String, project: String?, state: String?, limit: Int = maxRows) -> [JSONValue]? {
        guard let db = openReadOnly(path) else { return nil }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let project { sqlite3_bind_text(stmt, 1, project, -1, transient) } else { sqlite3_bind_null(stmt, 1) }
        if let state { sqlite3_bind_text(stmt, 2, state.uppercased(), -1, transient) } else { sqlite3_bind_null(stmt, 2) }
        sqlite3_bind_int(stmt, 3, Int32(max(0, min(limit, maxRows))))
        var out: [JSONValue] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { return nil }
            out.append(row(stmt))
        }
        return out
    }

    /// One row as section 4's question: id = qid, text = title, state = status lowercased, session only when not null.
    private static func row(_ stmt: OpaquePointer) -> JSONValue {
        func text(_ i: Int32) -> String? {
            guard sqlite3_column_type(stmt, i) != SQLITE_NULL, let c = sqlite3_column_text(stmt, i) else { return nil }
            return String(cString: c)
        }
        var o: [String: JSONValue] = [
            "id": .string(ExtensionFeeds.cut(text(0) ?? "")),
            "project": .string(ExtensionFeeds.cut(text(1) ?? "")),
            "text": .string(ExtensionFeeds.cut(text(2) ?? "", ExtensionFeeds.maxQuestionText)),
            "asked_at": .string(ExtensionFeeds.cut(text(3) ?? "")),
            "state": .string(ExtensionFeeds.cut((text(4) ?? "").lowercased())),
        ]
        if let s = text(5) { o["session"] = .string(ExtensionFeeds.cut(s)) }
        return .object(o)
    }

    // MARK: ledger.changed

    /// The files a change of the ledger at `path` touches: the database and its write-ahead log.
    static func watchedPaths(_ path: String) -> [String] { [path, path + "-wal"] }

    /// Record `record` has a ledger.changed subscriber: its file (when one is set and allowed) is watched, and each
    /// change calls `onChange`. A record already watched is left as it is.
    func watch(record: String, onChange: @escaping @Sendable () -> Void) {
        let fresh: Bool = lock.withLock {
            guard watched[record] == nil else { return false }
            watched[record] = onChange
            return true
        }
        if fresh { startWatch(record, onChange) }
    }

    /// Record `record` has no ledger.changed subscriber left: its watch stops.
    func unwatch(record: String) {
        let was = lock.withLock { watched.removeValue(forKey: record) != nil }
        if was { watcher.stop(key: record) }
    }

    func isWatched(_ record: String) -> Bool { lock.withLock { watched[record] != nil } }

    private func rewatch(_ record: String) {
        guard let onChange = lock.withLock({ watched[record] }) else { return }
        startWatch(record, onChange)
    }

    private func startWatch(_ record: String, _ onChange: @escaping @Sendable () -> Void) {
        guard let stored = paths.path(record), let path = ExtensionLedgerPaths.allowed(stored) else {
            watcher.stop(key: record)
            return
        }
        watcher.watch(key: record, paths: Self.watchedPaths(path), onChange: onChange)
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
