import Foundation

// #2684 (docs/prosper-as-library.md section 3 step 10): the Ledger component's watch half, moved out of ProsperApp's
// ExtensionLedger: what a ledger's watch looks at, and the port a watcher implements. The live watcher (FSEvents through
// ProsperApp's ExtensionFSWatch) stays in the app, which owns that watch service.

/// #2663 (QA q1692 r4): what a ledger's watch looks at: the folder that holds it, kept to two names of it, the database
/// and its -wal. A watch on the -wal itself may never fire when that file appears (SQLite makes it at the first write
/// after a checkpoint), so the folder is watched and its changes are filtered.
package struct LedgerWatchTarget: Sendable, Equatable {
    package let folder: String
    package let names: Set<String>

    /// `path`: the ledger as stored (resolved, so its folder is spelled as the app's SecretPaths.canonical spells it).
    package init(_ path: String) {
        let ns = path as NSString
        folder = ns.deletingLastPathComponent
        names = [ns.lastPathComponent, ns.lastPathComponent + "-wal"]
    }

    /// A window's changed paths touch the ledger: one of them is one of `names` right in `folder` (FSEvents spells it
    /// with /private, which `folded` drops as the stored path did; compared case-insensitively, as the volume is), or
    /// the window had paths past its cap (`more`), which may be the ledger's.
    package func touches(_ paths: [String], more: Int) -> Bool {
        if more > 0 { return true }
        return paths.contains { p in
            let ns = p as NSString
            return names.contains(ns.lastPathComponent)
                && Self.folded(ns.deletingLastPathComponent).caseInsensitiveCompare(folder) == .orderedSame
        }
    }

    /// The two spellings a resolved path drops: the data volume's firmlinks and /private (the same fold as the app's
    /// SecretPaths.folded, which LedgerTargetTests pins).
    package static func folded(_ path: String) -> String {
        var p = path
        for prefix in ["/System/Volumes/Data", "/private"] where p.hasPrefix(prefix + "/") {
            p.removeFirst(prefix.count)
        }
        return p
    }
}

/// Where a ledger is watched. Rows pass a fake; the app's is LiveExtensionLedgerWatcher (FSEvents).
package protocol LedgerWatcher: Sendable {
    /// Watches `target` under `key` (replacing what `key` watched); `onChange` runs on a change that touches it.
    func watch(key: String, target: LedgerWatchTarget, onChange: @escaping @Sendable () -> Void)
    func stop(key: String)
}
