import Foundation

/// One saved snippet surfaced to the runner UI and the inline expander.
///
/// `keyword` is the bare trigger as the user typed it in the editor (no spaces /
/// quotes — see `SnippetStore.sanitizeKeyword`). The *effective* trigger that
/// fires an expansion is `collection.prefix + keyword + collection.suffix`
/// (Alfred-style collection affixes); see `SnippetKeywords.effectiveKeywords`.
///
/// `text` holds the snippet body. For a plain snippet it is the literal template
/// (with `{placeholder}` tokens resolved at insert time by `PlaceholderEngine`).
/// For a rich snippet (`richText == true`) it holds an RTF document string; the
/// placeholder tokens still apply to its plain-text runs.
public struct SnippetHit: Sendable, Equatable, Identifiable {
    public let name: String
    public let keyword: String
    public let text: String
    public let collection: String
    public let description: String
    public let autoExpand: Bool
    public let richText: Bool
    /// #732: inserted exactly as stored, never through `PlaceholderEngine` (macOS Text Replacements).
    public let literal: Bool
    /// #1858: saved by an agent over the control channel (snippets.set); the only snippets an agent may replace or remove.
    public let agentMade: Bool

    /// Identity is the (unique) name — the same convention `QuicklinkHit` uses.
    public var id: String { name }

    public init(name: String, keyword: String = "", text: String, collection: String = "",
         description: String = "", autoExpand: Bool = true, richText: Bool = false, literal: Bool = false,
         agentMade: Bool = false) {
        self.name = name
        self.keyword = keyword
        self.text = text
        self.collection = collection
        self.description = description
        self.autoExpand = autoExpand
        self.richText = richText
        self.literal = literal
        self.agentMade = agentMade
    }
}

/// A snippet collection (folder). Beyond grouping, a collection can carry an
/// `affix`: a `prefix` prepended and/or `suffix` appended to *every* member
/// keyword to form its effective trigger (Alfred parity — e.g. a `;;` prefix
/// turns keyword `addr` into the trigger `;;addr`).
public struct SnippetCollection: Sendable, Equatable, Identifiable {
    public let name: String
    public let prefix: String
    public let suffix: String

    public var id: String { name }

    public init(name: String, prefix: String = "", suffix: String = "") {
        self.name = name
        self.prefix = prefix
        self.suffix = suffix
    }
}
