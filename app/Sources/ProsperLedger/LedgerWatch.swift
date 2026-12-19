import Foundation
import ProsperEngineKernel

// #2684 (docs/prosper-as-library.md section 3 step 10): the Ledger component's watch half, moved out of ProsperApp's
// ExtensionLedger: what a ledger's watch looks at, and the port a watcher implements.
// #2729 (section 3 step 14, phase 2): and the live watcher, LiveExtensionLedgerWatcher (FSEvents through the kernel's
// ExtensionFSWatch), so a host gets ledger changes without ProsperApp.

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

/// Where a ledger is watched. Rows pass a fake; the live one is LiveExtensionLedgerWatcher (FSEvents).
package protocol LedgerWatcher: Sendable {
    /// Watches `target` under `key` (replacing what `key` watched); `onChange` runs on a change that touches it.
    func watch(key: String, target: LedgerWatchTarget, onChange: @escaping @Sendable () -> Void)
    func stop(key: String)
}

/// The live watcher: one host-side ExtensionFSWatch watch on the ledger's folder, filtered to its two names, under an
/// extension id of its own so `stop` takes it away.
/// #2663 (QA q1692 r2): every watch and stop runs through `run`, one FIFO path onto the main actor (the main queue),
/// in the order they were called, so a Clear quickly followed by a set ends watched. ExtensionLedger calls them under
/// its lock, so that order is the order of its decisions.
package struct LiveExtensionLedgerWatcher: LedgerWatcher {
    package typealias Run = @Sendable (@escaping @MainActor @Sendable () -> Void) -> Void
    package static let mainQueue: Run = { op in DispatchQueue.main.async { MainActor.assumeIsolated { op() } } }

    /// Seam: where the operations run, in call order. Live: async on the main queue; rows collect them.
    package let run: Run

    package init(run: @escaping Run = LiveExtensionLedgerWatcher.mainQueue) { self.run = run }

    package static func watchID(_ key: String) -> String { "ledger\u{1}" + key }

    package func watch(key: String, target: LedgerWatchTarget, onChange: @escaping @Sendable () -> Void) {
        let id = Self.watchID(key)
        run {
            ExtensionFSWatch.shared.removeAll(extensionID: id)
            ExtensionFSWatch.shared.watch(extensionID: id, path: target.folder, handler: "",
                                          onPaths: { paths, more in if target.touches(paths, more: more) { onChange() } })
        }
    }

    package func stop(key: String) {
        let id = Self.watchID(key)
        run { ExtensionFSWatch.shared.removeAll(extensionID: id) }
    }
}
