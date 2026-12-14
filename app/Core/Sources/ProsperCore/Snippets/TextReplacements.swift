import Foundation

/// #732: the id namespace of the macOS Text Replacements the matcher and the expander tell apart (a replacement fires
/// at a word boundary only, and inserts literally). The read itself is the Mac app's (`TextReplacements.refresh`);
/// another platform has none, so none of its ids are made.
public enum TextReplacements {
    public static let idPrefix = "\u{1}textreplacement\u{1}"
    public static let label = "Text Replacements"
    public static func id(_ shortcut: String) -> String { idPrefix + shortcut }
    public static func isID(_ id: String) -> Bool { id.hasPrefix(idPrefix) }

    /// The replacement behind an id: name = phrase, keyword = shortcut, text = the phrase, literal.
    public static func hit(id: String, in items: [String: String]) -> SnippetHit? {
        guard isID(id) else { return nil }
        let shortcut = String(id.dropFirst(idPrefix.count))
        guard let phrase = items[shortcut] else { return nil }
        return SnippetHit(name: phrase, keyword: shortcut, text: phrase, collection: label, literal: true)
    }
}
