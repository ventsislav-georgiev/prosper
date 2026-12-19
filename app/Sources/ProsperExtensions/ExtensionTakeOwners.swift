import Foundation

// #2748 (plan #2745 phase 3): moved from LiveExtensionHostServices.swift, so the engine's services own the table.
/// #1550: who took each (id, kind, key) of the main-actor stores (menu bar items, key rule sets, fs watches): the
/// generation of the call whose take holds it. Read and written in the same main-actor turn as the store change, so
/// a take and an undo cannot interleave. Explicit removes leave the entry: an undo then finds nothing to release.
@MainActor
package final class ExtensionTakeOwners {
    package static let shared = ExtensionTakeOwners()
    private var owners: [String: Int] = [:]

    private static func key(_ id: String, _ kind: String, _ key: String) -> String { "\(id)\u{1}\(kind)\u{1}\(key)" }

    package func claim(_ id: String, _ kind: String, _ key: String, owner: Int) { owners[Self.key(id, kind, key)] = owner }

    /// True (and forgotten) only while `owner` still holds the key; false leaves a later generation's take alone.
    package func release(_ id: String, _ kind: String, _ key: String, owner: Int) -> Bool {
        let k = Self.key(id, kind, key)
        guard owners[k] == owner else { return false }
        owners[k] = nil
        return true
    }

    /// Teardown: everything under the id, whoever took it.
    package func removeAll(_ id: String) {
        for k in owners.keys where k.hasPrefix("\(id)\u{1}") { owners[k] = nil }
    }
}
