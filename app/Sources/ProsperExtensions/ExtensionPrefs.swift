import Foundation

/// #2746 (OQ-257, plan #2745 phase 1): the per-extension pref names, moved from LiveExtensionHostServices with their
/// migration and its marker key, unchanged, so every host names an extension's prefs the way Prosper does.
package enum ExtensionPrefs {
    /// #1542: "ext.<id>.<key>" with each "." of the key written as "%2E". The key part then has no dot, so the id
    /// is everything before the last "." and no id can name another id's key, though ids hold dots (com.prosper
    /// vs com.prosper.x: before, ("com.prosper", "x.k") and ("com.prosper.x", "k") were one default). A key
    /// with no dot keeps its old name byte for byte, so the native stores that read "ext.<id>.items" etc. agree.
    // shortcut: a key holding a literal "%2E" names the same pref as its dotted form, only ever within one id.
    package static func prefKey(_ id: String, _ key: String) -> String {
        "ext.\(id).\(key.replacingOccurrences(of: ".", with: "%2E"))"
    }

    /// #1542: a dotted key saved before the change ("ext.<id>.a.b") is copied to its new name for each loaded id,
    /// unless that old name is now a loaded id's own key (id "<id>.a", key "b"): then it stays that id's alone.
    /// Copies only where the new name is unset and removes nothing, so a second run changes nothing.
    /// shortcut: with ids A and A.x both loaded, an old "ext.A.x.y.k" is copied to both (it was both of theirs
    /// before the change and nothing tells the owner); A.x's later writes go to its new name, which A cannot reach.
    /// #1596: runs once per defaults domain (marker below, outside "ext."): a later run would hand a not-loaded
    /// A.x's keys (uninstalled with prefs kept, or refused), even its undotted post-update writes, to A.
    package static func migrateDottedPrefKeys(ids: [String], in defaults: UserDefaults) {
        guard !defaults.bool(forKey: dottedPrefsMigratedKey) else { return }
        let known = Set(ids)
        let old = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("ext.") }
        for id in known {
            let head = "ext.\(id)."
            for (name, value) in old where name.hasPrefix(head) {
                let key = String(name.dropFirst(head.count))
                guard let dot = key.lastIndex(of: "."), !known.contains("\(id).\(key[..<dot])") else { continue }
                let new = prefKey(id, key)
                if defaults.object(forKey: new) == nil { defaults.set(value, forKey: new) }
            }
        }
        // An empty scan (no extension found) migrated nothing, so it does not use up the one run.
        if !known.isEmpty { defaults.set(true, forKey: dottedPrefsMigratedKey) }
    }

    package static let dottedPrefsMigratedKey = "prosper.extPrefsDottedMigrated"
}
