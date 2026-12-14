import Foundation

/// #2576 (Windows C4): one phone's pushed snippet set as the keyword merge reads it: each snippet's id in the
/// matcher and expander (the shell builds it; the Mac's is `PhoneSnippetStore.id(device:name:)`) and its raw keyword.
/// The Mac's `PhoneSnippetStore` (the file, its puts and its id namespace) stays in the app and converts; a platform
/// with no phones passes none.
public struct PhoneKeywordSet: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public var id: String
        /// As the phone sent it: sanitized by the merge (`SnippetStore.sanitizeKeyword`); nil or empty is no trigger.
        public var keyword: String?

        public init(id: String, keyword: String?) {
            self.id = id
            self.keyword = keyword
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }
}

/// #2576 (Windows C4): the merged keyword list the expander matches (`SnippetLibrary.keywords()`): the store's own
/// snippets, then the phones' sets, then the Text Replacements. Pure: every source enters as a value.
public enum SnippetKeywords {
    /// Effective triggers for every snippet that has a keyword AND opts into
    /// auto-expansion, paired with the snippet name. Feeds `SnippetMatcher`.
    /// #731: then the phones' read-only keywords (`triggers`): the store's own wins.
    /// #732: then the macOS Text Replacements, behind both.
    /// `phone`: newest set first (the Mac's `PhoneSnippetStore.sets()` order); `replacements`: [shortcut: phrase].
    public static func effectiveKeywords(_ hits: [SnippetHit], collections: [String: (prefix: String, suffix: String)],
                                         phone: [PhoneKeywordSet],
                                         replacements: [String: String] = [:]) -> [(trigger: String, id: String)] {
        let keyed = hits.filter { !$0.keyword.isEmpty }.map {
            (hit: $0, trigger: SnippetStore.effectiveTrigger(keyword: $0.keyword, collection: $0.collection,
                                                             collections: collections))
        }
        let mac = keyed.compactMap { k -> (trigger: String, id: String)? in
            k.hit.autoExpand && !k.trigger.isEmpty ? (k.trigger, k.hit.name) : nil
        }
        return triggers(mac: mac, macKeywords: Set(keyed.map(\.trigger)), phone: phone, replacements: replacements)
    }

    /// Mac triggers as given, then each phone keyword that no Mac keyword (auto-expanding or not)
    /// and no newer phone set already holds, then (#732) each Text Replacement shortcut nothing
    /// above holds. `macKeywords` is every Mac effective trigger.
    public static func triggers(mac: [(trigger: String, id: String)], macKeywords: Set<String>,
                                phone: [PhoneKeywordSet],
                                replacements: [String: String] = [:]) -> [(trigger: String, id: String)] {
        var taken = macKeywords, out = mac
        for set in phone {
            for s in set.entries {
                let kw = SnippetStore.sanitizeKeyword(s.keyword ?? "")
                guard !kw.isEmpty, taken.insert(kw).inserted else { continue }
                out.append((kw, s.id))
            }
        }
        // A shortcut with a space or quote is not typeable as a keyword: search only, never sanitized
        // into a different trigger.
        for shortcut in replacements.keys.sorted()
        where !shortcut.isEmpty && SnippetStore.sanitizeKeyword(shortcut) == shortcut && taken.insert(shortcut).inserted {
            out.append((shortcut, TextReplacements.id(shortcut)))
        }
        return out
    }
}
