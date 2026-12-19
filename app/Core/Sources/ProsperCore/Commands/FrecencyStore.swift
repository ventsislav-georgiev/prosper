import Foundation

/// Local, on-device "frecency" (frequency × recency) of file engagements, used to
/// float a user's most-opened files toward the top of `f ` search results —
/// matching how Alfred/Raycast rank by usage, not just name match.
///
/// Storage is a small `path → { count, lastUsed }` map in `UserDefaults` (same
/// dependency-free precedent as `CompletionStats`; the data is tiny and a full
/// GRDB store would be overkill). Local-only, never transmitted, and clearable.
///
/// `@unchecked Sendable`: the only shared mutable state is `UserDefaults`
/// (thread-safe) guarded by a lock for the read-modify-write bump.
public final class FrecencyStore: @unchecked Sendable {

    // `shared` (backed by the app's `Preferences.defaults`) is declared by the app (#2557).

    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()
    /// true = the path exists, false = it is gone, nil = it cannot be checked. nil store-wide = no prune.
    private let pathState: (@Sendable (String) -> Bool?)?
    private let pruneQueue = DispatchQueue(label: "prosper.frecency.prune", qos: .utility)

    /// `defaults`/`storageKey` are injectable so tests get an isolated suite; `pathState` so a
    /// test decides what is gone or uncheckable.
    public init(defaults: UserDefaults, storageKey: String = "files.frecency.v1",
                pathState: (@Sendable (String) -> Bool?)? = nil) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.pathState = pathState
    }

    /// Gone only when the folder is there without the file; a missing folder may be a volume that is not
    /// mounted, and any error other than ENOENT is unknown, so both are kept. macOS paths and lstat:
    /// Darwin only; another platform passes its own `pathState` (or nil: no prune).
    #if canImport(Darwin)
    public static let livePathState: @Sendable (String) -> Bool? = { path in
        // An external disk or network share: never stat it (could wake it); cannot be checked.
        if path.hasPrefix("/Volumes/") { return nil }
        var st = stat()
        if lstat(path, &st) == 0 { return true }
        guard errno == ENOENT else { return nil }
        return lstat((path as NSString).deletingLastPathComponent, &st) == 0 ? false : nil
    }
    #endif

    /// One file's running engagement: how many times acted on, and when last.
    public struct Entry: Codable, Equatable, Sendable {
        public var count: Int
        public var lastUsed: TimeInterval  // epoch seconds

        public init(count: Int, lastUsed: TimeInterval) {
            self.count = count
            self.lastUsed = lastUsed
        }
    }

    // MARK: - Mutation

    /// Records one engagement with `path` (open / reveal / quick look / …). Bumps
    /// the count and stamps the time. No-op for an empty path.
    public func record(path: String, now: TimeInterval = Date().timeIntervalSince1970) {
        guard !path.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var map = load()
        var e = map[path] ?? Entry(count: 0, lastUsed: now)
        e.count += 1
        e.lastUsed = now
        map[path] = e
        // Keep the table bounded: if it grows large, drop the lowest-scoring half
        // so a long-lived install doesn't accumulate unbounded paths.
        if map.count > 2000 {
            let ranked = map.sorted { Self.score($0.value, now: now) > Self.score($1.value, now: now) }
            map = Dictionary(uniqueKeysWithValues: ranked.prefix(1000).map { ($0.key, $0.value) })
        }
        save(map)
        if pathState != nil { pruneQueue.async { self.pruneGonePaths(now: now) } }
    }

    /// Drops entries unused for more than `decayDays` whose path is gone (#1153), so a file created again
    /// there long after starts unranked; a path away for a while (branch switch, rebuild) keeps its rank.
    /// Runs on `pruneQueue`, never on main and never under the lock; only entries past the window are statted.
    private func pruneGonePaths(now: TimeInterval) {
        guard let pathState else { return }
        lock.lock(); let snapshot = load(); lock.unlock()
        let gone = snapshot.filter { now - $0.value.lastUsed > Self.decayDays * 86_400 && pathState($0.key) == false }
        guard !gone.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var map = load()
        for (p, e) in gone where map[p] == e { map[p] = nil }  // re-recorded since the snapshot: keep
        save(map)
    }

    /// Blocks until every prune queued so far has run (tests).
    @_spi(ProsperApp) public func waitForPrune() { pruneQueue.sync {} }

    /// Forgets all recorded engagements (Settings "clear" affordance).
    public func clear() {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: storageKey)
    }

    // MARK: - Lookup

    /// Frecency boost for a single path (0 when never engaged). Used as a ranking
    /// signal blended in by `FileSearchEngine.rank`.
    public func boost(path: String, now: TimeInterval = Date().timeIntervalSince1970) -> Double {
        lock.lock(); defer { lock.unlock() }
        guard let e = load()[path] else { return 0 }
        return Self.score(e, now: now)
    }

    /// Boosts for a set of paths in one read (avoids re-decoding per path).
    public func boosts(for paths: [String], now: TimeInterval = Date().timeIntervalSince1970) -> [String: Double] {
        lock.lock(); defer { lock.unlock() }
        let map = load()
        var out: [String: Double] = [:]
        for p in paths { if let e = map[p] { out[p] = Self.score(e, now: now) } }
        return out
    }

    // MARK: - Scoring (pure → unit-testable)

    /// Recency decay constant in days; also the age past which a gone path's entry is pruned.
    public static let decayDays: Double = 30

    /// Frecency score: usage count decayed by recency, with a ~30-day half-life
    /// so a file opened often-but-long-ago fades behind one opened recently.
    public static func score(_ e: Entry, now: TimeInterval) -> Double {
        guard e.count > 0 else { return 0 }
        let ageDays = max(0, (now - e.lastUsed) / 86_400)
        let recency = exp(-ageDays / decayDays)  // 1.0 today → ~0.37 at 30 days → ~0.14 at 60
        return Double(e.count) * recency
    }

    // MARK: - Persistence

    private func load() -> [String: Entry] {
        guard let data = defaults.data(forKey: storageKey),
              let map = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return map
    }

    private func save(_ map: [String: Entry]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
