import AppKit
import ProsperCore

// `AppEntry`, the built list with its lowercased cache, the alias table and the
// ranking live in ProsperCore's `AppCatalog` (#2573). This file keeps the Mac
// source (the application folders and the Info.plist reads) and forwards the rest.

/// The Mac `AppCatalogSource`: the application folders `AppIndex.scan` walks.
package struct MacAppCatalogSource: AppCatalogSource {
    package init() {}
    package func scan() -> [AppEntry] { AppIndex.scan() }
}

/// Indexes installed applications across the standard macOS locations and ranks
/// them against a query so the runner can surface apps Raycast-style (type a few
/// letters → the app appears, Enter launches it).
///
/// Why an explicit index instead of `NSWorkspace.urlForApplication(...)`: that API
/// resolves a *bundle identifier* or an exact file name, so a user typing a human
/// app name ("System Preferences", "settings", "calc") gets nothing. We enumerate
/// the bundles ourselves, keep their display names, fuzzy-match, and apply an alias
/// table for renamed/aliased system apps (e.g. the old "System Preferences" is now
/// "System Settings" on macOS 13+).
@MainActor
package final class AppIndex {
    package static let shared = AppIndex()

    /// The core catalog over the Mac folders: the list, its lowercased cache, the
    /// alias table and the build age live there; the members below forward to it.
    private let catalog = AppCatalog(source: MacAppCatalogSource())

    package var apps: [AppEntry] { catalog.apps }

    /// Directories scanned for `.app` bundles. Top level of each plus the
    /// `Utilities` subfolders — deep recursion is avoided (large apps bundle
    /// dozens of helper `.app`s inside `Contents/`, which must not appear here).
    package nonisolated static let searchDirs: [String] = {
        let home = NSHomeDirectory()
        return [
            "/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices/Applications",
            (home as NSString).appendingPathComponent("Applications"),
        ]
    }()

    /// Roots whose immediate sub-folders are also scanned one level deep, so apps
    /// that vendors nest in a folder (Setapp, JetBrains Toolbox, Adobe, …) are
    /// found. Only a single level is descended and `.app` bundles are never
    /// entered, so this stays cheap and never surfaces helper apps from inside a
    /// bundle's `Contents/`.
    package nonisolated static let nestedRoots: [String] = {
        let home = NSHomeDirectory()
        return [
            "/Applications",
            (home as NSString).appendingPathComponent("Applications"),
        ]
    }()

    /// Individual `.app` bundles that live outside the scanned directories but
    /// users still expect to launch. `/System/Library/CoreServices` itself is not
    /// scanned wholesale — it holds dozens of internal helper apps (Dock,
    /// Spotlight, loginwindow, …) that must not flood the launcher — so the few
    /// user-facing ones are listed explicitly.
    package nonisolated static let extraAppPaths: [String] = [
        "/System/Library/CoreServices/Finder.app",
    ]

    /// Builds (or rebuilds, if older than `maxAge`) the app index.
    @discardableResult
    package func ensureBuilt(maxAge: TimeInterval = 300) -> [AppEntry] {
        catalog.ensureBuilt(maxAge: maxAge)
    }

    /// Ranked app matches for `query` (best first). Empty when nothing matches.
    package func search(_ query: String, limit: Int = 6) -> [AppEntry] {
        catalog.search(query, limit: limit)
    }

    /// The single best match for `query`, or nil.
    package func best(_ query: String) -> AppEntry? { catalog.best(query) }

    /// The full built index plus its parallel lowercased-name array (see
    /// `AppCatalog.entriesWithLower`).
    package func entriesWithLower() -> (apps: [AppEntry], lower: [String]) {
        catalog.entriesWithLower()
    }

    // MARK: - Pure helpers (no shared state → unit-testable)

    /// CFBundleIdentifier read straight from `<app>/Contents/Info.plist`, else from
    /// `<app>/WrappedBundle/Info.plist` (an iOS app wrapped for Apple silicon: a symlink to
    /// `Wrapper/X.app`, whose plist is flat). Never `Bundle(url:)`: that registers every
    /// scanned app in `Bundle.allBundles` for the life of the process. A missing, oversized
    /// or malformed plist gives nil, which is what `Bundle(url:)?.bundleIdentifier` gave.
    package nonisolated static func bundleIdentifier(ofApp path: String) -> String? {
        for rel in ["Contents/Info.plist", "WrappedBundle/Info.plist"] {
            if let id = bundleIdentifier(inPlist: (path as NSString).appendingPathComponent(rel)) { return id }
        }
        return nil
    }

    nonisolated private static func bundleIdentifier(inPlist plist: String) -> String? {
        // stat follows symlinks like Bundle did; the regular-file test keeps a FIFO from blocking the read.
        var st = stat()
        guard stat(plist, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0, st.st_size <= off_t(maxInfoPlistBytes),
              let data = try? Data(contentsOf: URL(fileURLWithPath: plist)),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let id = (obj as? [String: Any])?["CFBundleIdentifier"] as? String else { return nil }
        return id
    }
    package nonisolated static let maxInfoPlistBytes = 1_048_576

    /// Test seam: install a prebuilt list (e.g. a scan of a fake tree) so the shared
    /// index never walks the real application folders; nil forgets it.
    package func install(apps list: [AppEntry]?) {
        catalog.install(apps: list)
    }

    /// Enumerates `.app` bundles across the standard search directories,
    /// de-duplicating by display name (a user copy in /Applications wins over a
    /// system copy of the same name), sorted by name.
    ///
    /// The sort is for the Settings app-pickers, which show this list verbatim and
    /// were otherwise in filesystem scan order (visibly shuffled). Dedup precedence
    /// is unaffected — that's enforced by the first-seen guard in `add`, not by the
    /// output order. Search is unaffected too: `rank` / `SearchScore.before` sort by
    /// score with their own tie-breaks, so this only makes equal-score ties
    /// deterministic instead of dependent on directory enumeration.
    package nonisolated static func scan(dirs: [String] = searchDirs,
                                 nested: [String] = nestedRoots,
                                 extraPaths: [String] = extraAppPaths) -> [AppEntry] {
        let fm = FileManager.default
        var byName: [String: AppEntry] = [:]

        func add(path: String) {
            guard path.hasSuffix(".app") else { return }
            let url = URL(fileURLWithPath: path)
            let name = String((path as NSString).lastPathComponent.dropLast(4)) // strip ".app"
            let key = name.lowercased()
            guard byName[key] == nil else { return }
            let bundleId = bundleIdentifier(ofApp: path)
            byName[key] = AppEntry(name: name, url: url, bundleId: bundleId)
        }

        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                add(path: (dir as NSString).appendingPathComponent(item))
            }
        }
        // One level deep under the nested roots: scan each non-`.app` sub-folder's
        // immediate `.app` children (Setapp, JetBrains Toolbox, vendor folders).
        for root in nested {
            guard let subItems = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for sub in subItems where !sub.hasSuffix(".app") {
                let subDir = (root as NSString).appendingPathComponent(sub)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: subDir, isDirectory: &isDir), isDir.boolValue,
                      let apps = try? fm.contentsOfDirectory(atPath: subDir) else { continue }
                for item in apps where item.hasSuffix(".app") {
                    add(path: (subDir as NSString).appendingPathComponent(item))
                }
            }
        }
        // Explicitly-listed apps outside the scanned dirs (e.g. Finder). Only add
        // ones that actually exist so a removed/renamed bundle is silently skipped.
        for path in extraPaths where fm.fileExists(atPath: path) {
            add(path: path)
        }
        // localizedStandardCompare = the Finder's ordering: case-insensitive and
        // digit-aware, so "iMovie" files under I and "Item 2" precedes "Item 10".
        return byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Ranks `apps` against `query` (the body lives in `AppCatalog.rank`, #2573).
    package nonisolated static func rank(query: String, in apps: [AppEntry], limit: Int) -> [AppEntry] {
        AppCatalog.rank(query: query, in: apps, limit: limit)
    }

    /// Classic fuzzy subsequence test: are all chars of `needle` found in
    /// `haystack` in order (not necessarily contiguous)? The body lives in
    /// ProsperCore's `SearchScore.isSubsequence` (#2557).
    package nonisolated static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        SearchScore.isSubsequence(needle, of: haystack)
    }
}
