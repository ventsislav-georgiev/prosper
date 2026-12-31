import Foundation

/// #3063: an element of a snapshot as the reader keeps it.
package struct AppEntry<Element: Hashable & Sendable>: Equatable, Sendable {
    package var element: Element
    /// The window, sheet, drawer or popover it was found in.
    package var home: Element
    /// In the system's words.
    package var role: String?
    package var isSecret: Bool
    /// The scroll areas around it, from the outside in: what lies outside of one is not seen.
    package var areas: [Element]
}

/// What one snapshot told, node by node with its element.
package struct AppRead<Element: Hashable & Sendable>: Equatable, Sendable {
    package var number: Int
    package var window: Element
    package var under: Element?
    package var find: String?
    package var nodes: [AppNode]
    package var entries: [AppEntry<Element>]
    package var isCut: Bool
}

/// What is other in the later of two snapshots: the fields of the web block's `changes` without `settled`, which only one who looks
/// twice can tell. `added` and `changed` have refs of the later one, `gone` those of the earlier.
package struct AppChanges: Codable, Equatable, Sendable {
    package static let mostNodes = 60, mostBytes = 16 * 1024
    package var snapshot, base: Int
    package var added: [AppNode] = [], changed: [AppNode] = []
    package var gone: [String] = []
    /// There is more than this, or nobody can tell: take a new snapshot.
    package var truncated = false

    /// nil when the two are not of the same part of the same window: then nothing can be compared.
    package static func between<Element>(_ old: AppRead<Element>, _ new: AppRead<Element>) -> AppChanges? {
        guard old.window == new.window, old.under == new.under, old.find == new.find else { return nil }
        var out = AppChanges(snapshot: new.number, base: old.number), room = mostNodes, bytes = mostBytes - 256   // the rest: the fields around the lists
        let encoder = JSONEncoder()
        func fits(_ value: some Encodable) -> Bool {
            guard room > 0, let size = try? encoder.encode(value).count, size < bytes else { out.truncated = true; return false }
            (room, bytes) = (room - 1, bytes - size - 1)
            return true
        }
        let before = Dictionary(zip(old.entries.map(\.element), old.nodes), uniquingKeysWith: { first, _ in first })
        let now = Set(new.entries.map(\.element)), end = new.entries.lastIndex { before[$0.element] != nil } ?? -1
        for (i, (entry, node)) in zip(new.entries, new.nodes).enumerated() {
            if let was = before[entry.element] {
                if was.said != node.said, fits(node) { out.changed.append(node) }
            } else if old.isCut, i > end {
                out.truncated = true   // after the last node of a snapshot that was cut nobody knows what is new
            } else if fits(node) { out.added.append(node) }
        }
        for (entry, node) in zip(old.entries, old.nodes) where !now.contains(entry.element) {
            // One that was cut did not come to all that is there, and a password field has no ref to name.
            guard !new.isCut, let ref = node.ref else { out.truncated = true; continue }
            if fits(ref) { out.gone.append(ref) }
        }
        return out
    }
}
