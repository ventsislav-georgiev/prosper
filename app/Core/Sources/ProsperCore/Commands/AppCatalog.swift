import Foundation

/// A single installed application discovered by an `AppCatalogSource`. Moved from
/// the app's `AppIndex.swift` (#2573); the icon is not part of it (the app looks
/// the icon up from `url` on its own side).
public struct AppEntry: Identifiable, Sendable, Equatable {
    /// Absolute path to the `.app` bundle (stable identity).
    public var id: String { url.path }
    public let name: String       // display name without the ".app" extension
    public let url: URL           // the bundle URL
    public let bundleId: String?  // CFBundleIdentifier if readable

    public init(name: String, url: URL, bundleId: String?) {
        self.name = name
        self.url = url
        self.bundleId = bundleId
    }

    public static func == (lhs: AppEntry, rhs: AppEntry) -> Bool { lhs.url == rhs.url }
}

/// Where a platform finds its installed apps (#2573). The Mac source walks the
/// application folders (`MacAppCatalogSource` in the app); a Windows source reads
/// the Start menu. `scan()` returns the full list, de-duplicated and sorted the way
/// the platform's pickers show it.
public protocol AppCatalogSource {
    func scan() -> [AppEntry]
}

/// The platform-neutral half of the app index (#2573, moved from `AppIndex`): the
/// built list, its lowercased-name cache, the alias table and the ranking. The
/// list comes from an `AppCatalogSource`; the Mac `AppIndex.shared` wraps one of
/// these over the Mac source.
@MainActor
public final class AppCatalog {
    private let source: any AppCatalogSource

    public private(set) var apps: [AppEntry] = []
    /// Lowercased display names, parallel to `apps`. Precomputed once per index
    /// build so the per-keystroke unified search never re-lowercases ~hundreds of
    /// names (hot path: see `CommandRouter.unifiedSearch`).
    public private(set) var appsLower: [String] = []
    private var built = false
    private var lastBuild = Date.distantPast

    public init(source: any AppCatalogSource) {
        self.source = source
    }

    /// Maps lowercased human/legacy names to the canonical app name that actually
    /// ships, so familiar terms still resolve. Matched as a whole-query alias.
    public nonisolated static let aliases: [String: String] = [
        "system preferences": "System Settings",
        "preferences": "System Settings",
        "settings": "System Settings",
        "control panel": "System Settings",
        "terminal": "Terminal",
        "activity monitor": "Activity Monitor",
        "calculator": "Calculator",
        "calc": "Calculator",
        "files": "Finder",
        "browser": "Safari",
        "mail": "Mail",
        "music": "Music",
        "photos": "Photos",
        "messages": "Messages",
        "notes": "Notes",
        "screenshot": "Screenshot",
        "screen capture": "Screenshot",
    ]

    /// Builds (or rebuilds, if older than `maxAge`) the app index.
    @discardableResult
    public func ensureBuilt(maxAge: TimeInterval = 300) -> [AppEntry] {
        if built, Date().timeIntervalSince(lastBuild) < maxAge { return apps }
        apps = source.scan()
        appsLower = apps.map { $0.name.lowercased() }
        built = true
        lastBuild = Date()
        return apps
    }

    /// Ranked app matches for `query` (best first). Empty when nothing matches.
    public func search(_ query: String, limit: Int = 6) -> [AppEntry] {
        Self.rank(query: query, in: ensureBuilt(), limit: limit)
    }

    /// The single best match for `query`, or nil.
    public func best(_ query: String) -> AppEntry? { search(query, limit: 1).first }

    /// The full built index plus its parallel lowercased-name array, for callers
    /// that score apps themselves (the unified launcher search merges apps with
    /// quicklinks/bookmarks on one ladder). Both arrays are COW snapshots — cheap
    /// to hand off to an off-main scorer — and the lowercasing is already done.
    public func entriesWithLower() -> (apps: [AppEntry], lower: [String]) {
        _ = ensureBuilt()
        return (apps, appsLower)
    }

    /// The canonical app name an alias resolves to (lowercased query in, lowercased
    /// name out), or nil. Lets the unified scorer keep alias hits at the top tier.
    public nonisolated static func aliasTarget(for query: String) -> String? {
        aliases[query.trimmingCharacters(in: .whitespaces).lowercased()]?.lowercased()
    }

    /// Test seam: install a prebuilt list (e.g. a scan of a fake tree) so the shared
    /// index never walks the real application folders; nil forgets it.
    public func install(apps list: [AppEntry]?) {
        apps = list ?? []
        appsLower = apps.map { $0.name.lowercased() }
        built = list != nil
        lastBuild = list != nil ? Date() : .distantPast
    }

    // MARK: - Pure helpers (no shared state → unit-testable)

    /// Ranks `apps` against `query`. Scoring (high → low): whole-query alias hit,
    /// exact name, prefix, word-boundary prefix, substring, fuzzy subsequence.
    /// Non-matches are dropped. Ties break on shorter name (closer match) then
    /// alphabetical for stability.
    public nonisolated static func rank(query: String, in apps: [AppEntry], limit: Int) -> [AppEntry] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }

        let aliasTarget = aliases[q]?.lowercased()

        var scored: [(app: AppEntry, score: Int)] = []
        for app in apps {
            let name = app.name.lowercased()
            var score = 0
            if let aliasTarget, name == aliasTarget {
                score = 1000
            } else if name == q {
                score = 900
            } else if name.hasPrefix(q) {
                score = 800 - name.count
            } else if wordPrefixMatch(name: name, query: q) {
                score = 700 - name.count
            } else if name.contains(q) {
                score = 500 - name.count
            } else if SearchScore.isSubsequence(q, of: name) {
                score = 200 - name.count
            } else {
                continue
            }
            scored.append((app, score))
        }
        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.app.name.count != $1.app.name.count { return $0.app.name.count < $1.app.name.count }
            return $0.app.name < $1.app.name
        }
        return scored.prefix(limit).map(\.app)
    }

    /// True if any space-separated word of `name` starts with `query`
    /// (e.g. "set" → "System **Set**tings"… no; "mid" → "Audio **MID**I Setup").
    nonisolated private static func wordPrefixMatch(name: String, query: String) -> Bool {
        name.split(separator: " ").contains { $0.hasPrefix(query) }
    }
}
