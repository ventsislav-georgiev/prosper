import Foundation
import ProsperEngineKernel

/// #1415 (#1356 step 1, dch README "Refs"): the `refs` of `dch --xray <n> --json`, the same object XrayChapters reads.
/// Every string is outside data (OutsideText.shown). Gated off (XrayPanels.refsTab) until the ref card ships.
package struct XrayRefs: Equatable {
    /// dch's shapes; a word Prosper does not know stays a row with a generic kind (shape nil).
    package enum Shape: String, Equatable { case issue, pull, ticket, commit, file, url
        /// dch 1.93.0 (#458): a backticked span or a CONST_CASE/snake_case identifier; always defined:false, its one definition is the first mention.
        case term
    }

    package struct Entry: Equatable {
        package var key: String
        package var shape: Shape?
        package var text: String
        /// A commit's hex as written.
        package var full: String?
        package var count: Int
        /// The byte offset (or ring seq) of the latest mention; nil from a dch before 1.62.0.
        package var lastOffset: Int?
        package var defined: Bool
        package var definitions: Int
        package var title: String
        package var underline: Bool
        /// The place in dch's list (its own order: count, then first seen).
        package var index: Int

        /// #2695: spelled out (a memberwise init is internal): ProsperApp builds entries (XrayRefLink, XrayExtensionRefs).
        package init(key: String, shape: Shape?, text: String, full: String?, count: Int, lastOffset: Int?, defined: Bool,
                     definitions: Int, title: String, underline: Bool, index: Int) {
            (self.key, self.shape, self.text, self.full, self.count, self.lastOffset) = (key, shape, text, full, count, lastOffset)
            (self.defined, self.definitions, self.title, self.underline, self.index) = (defined, definitions, title, underline, index)
        }
    }

    package var entries: [Entry]
    package var droppedKeys: Int
    package var complete: Bool
    package var why: String?
    package var sessionID: String?
    /// #1560 (dch README "other_projects"): other sessions in other project dirs, what `--ref --scope all` would add.
    package var otherProjects = 0

    /// Caps: dch holds at most 2000 keys (README "refs"); a ref's text is 1-256 bytes (README "--ref"); a title 120
    /// scalars. A row past them is dropped (rows past maxRows count in droppedKeys).
    package static let maxRows = 2000
    package static let maxRefBytes = 256
    package static let titleCap = 120

    /// The parse: bytes in, never throws; nil (no refs) unless one object with schema 1 and a refs array. A row that is
    /// not an object, has no text, or whose key or text is over 256 bytes is skipped and counted in droppedKeys (R1415-i1 a).
    package static func parse(_ data: Data) -> XrayRefs? {
        guard data.count <= XrayReads.maxBytes, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return parse(o)
    }

    /// #1475: the same parse of an object in hand (a follow's snapshot with its deltas applied, XrayFollow.swift).
    package static func parse(_ o: [String: Any]) -> XrayRefs? {
        var none = Cache()
        return parse(o, reusing: &none, changed: [])
    }

    /// #1631: a follow's rows parsed before, by key (a key held once in the list; a skipped row is kept as nil), and the
    /// rows parsed so far (the cost row counts them: one changed ref is one parse, not one per row).
    package struct Cache {
        package var rows: [String: Entry?] = [:]
        package private(set) var parses = 0
        /// #2695: XrayFollow keeps one (a memberwise init is internal).
        package init() {}
        mutating func parsed() { parses &+= 1 }   // a counter only: wrapping is harmless
    }

    /// #1631: the same parse, where a row whose key is in `cache` and not in `changed` keeps its parsed value (only its
    /// place is set again); the rest are parsed and `cache` becomes this list's rows. A key twice in the list (only a
    /// snapshot can hold one: a delta replaces by key) is parsed each time and never kept.
    package static func parse(_ o: [String: Any], reusing cache: inout Cache, changed: Set<String>) -> XrayRefs? {
        guard o["schema"] as? Int == 1, let list = o["refs"] as? [Any] else { cache.rows = [:]; return nil }
        var entries: [Entry] = [], next: [String: Entry?] = [:], twice: Set<String> = []
        for (k, v) in list.prefix(maxRows).enumerated() {
            let key = (v as? [String: Any])?["key"] as? String
            var e: Entry?
            if let key, !changed.contains(key), let hit = cache.rows[key] { e = hit; e?.index = k }
            else { e = entry(v, k); cache.parsed() }
            if let key, next.updateValue(e, forKey: key) != nil { twice.insert(key) }
            if let e { entries.append(e) }
        }
        for key in twice { next.removeValue(forKey: key) }
        cache.rows = next
        // both counts are of arrays in hand (at most the 16 MiB read): no overflow; dch's count is bounded by int
        let over = list.count - entries.count
        return XrayRefs(entries: entries, droppedKeys: (int(o["dropped_keys"]) ?? 0) + over,
                        complete: o["complete"] as? Bool != false, why: (o["why"] as? String).map { OutsideText.shown($0, max: 40) },
                        sessionID: (o["session_id"] as? String).map { OutsideText.shown($0, max: 64) },
                        otherProjects: int(o["other_projects"]) ?? 0)
    }

    private static func int(_ v: Any?) -> Int? { (v as? Int).map { min(max(0, $0), Int(Int32.max)) } }   // bounded: no overflow below

    /// One row (at place `k`), or nil when skipped: the OutsideText work of a parse.
    private static func entry(_ v: Any, _ k: Int) -> Entry? {
        guard let c = v as? [String: Any], let rawText = c["text"] as? String, !rawText.isEmpty,
              rawText.utf8.count <= maxRefBytes, ((c["key"] as? String) ?? "").utf8.count <= maxRefBytes else { return nil }
        let shapeWord = (c["shape"] as? String) ?? ""
        let title = (c["title"] as? String).map { String($0.unicodeScalars.prefix(titleCap)) } ?? ""
        return Entry(key: OutsideText.shown(c["key"] as? String ?? "", max: maxRefBytes), shape: Shape(rawValue: shapeWord),
                     text: OutsideText.shown(rawText, max: maxRefBytes),
                     full: (c["full"] as? String).map { OutsideText.shown($0, max: 40) }, count: int(c["count"]) ?? 0,
                     lastOffset: int(c["last_offset"]), defined: c["defined"] as? Bool == true,
                     definitions: int(c["definitions"]) ?? 0, title: OutsideText.shown(title, max: titleCap),
                     underline: c["underline"] as? Bool == true, index: k)
    }

    /// dch's Refs order: latest mention first (last_offset), then count, then later in dch's list first; terms after the
    /// rest (#1489, dch #459: a term never crowds out an issue, a pull or a ticket).
    package var ordered: [Entry] {
        entries.sorted { a, b in
            if (a.shape == .term) != (b.shape == .term) { return b.shape == .term }
            if (a.lastOffset ?? -1) != (b.lastOffset ?? -1) { return (a.lastOffset ?? -1) > (b.lastOffset ?? -1) }
            if a.count != b.count { return a.count > b.count }
            return a.index > b.index
        }
    }

    /// dch's default view: issues, pulls and tickets (and a shape it does not know, so no row is lost); `a` shows the rest.
    package static func byDefault(_ e: Entry) -> Bool { ![XrayRefs.Shape.commit, .file, .url].contains { $0 == e.shape } }
}
