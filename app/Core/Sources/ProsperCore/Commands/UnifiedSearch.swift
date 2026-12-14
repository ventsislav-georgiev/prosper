import Foundation

/// One ranked result in the universal launcher list. The launcher no longer
/// runs apps / quicklinks / bookmarks as an exclusive priority chain (first
/// non-empty source wins) — that let a stray fuzzy app match shadow an exact
/// bookmark, so "pods" and "pods)" returned different things. Instead every
/// source is scored on ONE ladder (`SearchScore`) and merged, Alfred-style.
public struct SearchHit: Sendable, Equatable {
    public enum Kind: Int, Sendable, Equatable {
        // Lower rawValue wins an exact score tie → apps feel primary in a launcher.
        // Extension commands rank last on a tie so a real app/link/bookmark target
        // isn't shadowed by a same-scored command, but an exact name match (score
        // 900) still floats a command to the top of its own results.
        // Menu commands rank last on a tie: they're contextual to whatever app
        // happens to be frontmost, so they must never shadow a thing the user
        // actually named.
        case app = 0, quicklink = 1, bookmark = 2, command = 3, menu = 4
    }
    public let kind: Kind
    public let title: String
    public let subtitle: String
    public let score: Int
    public var appURL: URL? = nil          // app rows: Enter launches
    public var openTarget: String? = nil   // quicklink/bookmark rows: Enter opens the target
    public var quicklink: QuicklinkHit? = nil // backing link for edit/delete on quicklink rows
    // Extension-command rows (kind == .command): how Enter activates the command.
    public var commandID: String? = nil       // the command to invoke / lock into
    public var commandIcon: String? = nil     // SF Symbol for the row
    public var commandLaunchesWindow: Bool = false // opens its own window on Enter (vs enter mode)
    /// Native Prosper action (not an extension command): Enter runs this meta
    /// command. Lets "settings" surface a real "Prosper Settings" row.
    public var metaCommand: MetaCommand? = nil
    /// Short right-hand chip (menu rows: the keyboard shortcut, e.g. `⇧⌘E`).
    public var accessory: String? = nil
    /// Payload for the row's single action — menu rows carry `"<gen>:<idx>"`.
    public var actionValue: String? = nil

    /// The memberwise initializer, public for the app's router (#2557).
    public init(kind: Kind, title: String, subtitle: String, score: Int,
                appURL: URL? = nil, openTarget: String? = nil, quicklink: QuicklinkHit? = nil,
                commandID: String? = nil, commandIcon: String? = nil,
                commandLaunchesWindow: Bool = false, metaCommand: MetaCommand? = nil,
                accessory: String? = nil, actionValue: String? = nil) {
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.score = score
        self.appURL = appURL
        self.openTarget = openTarget
        self.quicklink = quicklink
        self.commandID = commandID
        self.commandIcon = commandIcon
        self.commandLaunchesWindow = commandLaunchesWindow
        self.metaCommand = metaCommand
        self.accessory = accessory
        self.actionValue = actionValue
    }
}

/// Pure, source-agnostic relevance scorer. Same ladder for apps, quicklinks and
/// bookmarks so a real match in any source outranks a fuzzy match in another.
///
/// Token semantics: the query is split on whitespace and ALL tokens must appear
/// in the match text (AND), mirroring the bookmarks matcher — so "kubernetes
/// prod" finds a bookmark titled "Prod Kubernetes". Fuzzy subsequence is kept
/// only as the lowest tier and only for a single-token query, so it can never
/// outrank a substring hit.
public enum SearchScore {
    /// `q` and `matchText` must be lowercased; `tokens` is `q` split on spaces.
    /// `tieLen` is the DISPLAY length used for the tie-break (shorter = closer),
    /// kept separate from `matchText` so a bookmark scored over its long
    /// title+url+folder haystack still tie-breaks on its title length.
    /// Returns nil when nothing matches.
    public static func score(q: String, tokens: [String], matchText: String,
                             tieLen: Int, isAlias: Bool = false) -> Int? {
        if isAlias { return 1000 }
        guard !tokens.isEmpty else { return nil }
        // Tie-break penalty stays strictly within one 100-pt tier so a real
        // substring hit on a long title can never sink below a weaker hit on a
        // short one (page titles run 100–200 chars; an unclamped subtract leaks
        // across tiers). Shorter still wins inside a tier.
        let tie = min(max(tieLen, 0), 99)
        for t in tokens where !matchText.contains(t) {
            // Fuzzy subsequence is the lowest tier and only for a single token of
            // ≥2 chars — a 1-char query would make almost everything a subsequence
            // match (sort-the-world on the hot path) for no real signal.
            if tokens.count == 1, t.count >= 2, isSubsequence(t, of: matchText) {
                return 200 - tie
            }
            return nil
        }
        let base: Int
        if matchText == q { base = 900 }
        else if matchText.hasPrefix(q) { base = 800 }
        else if wordPrefix(matchText, q) { base = 700 }
        else if matchText.contains(q) { base = 600 }
        else { base = 500 } // all tokens present but scattered (multi-word query)
        return base - tie
    }

    /// True if any whitespace-separated word of `text` starts with `q`. Scans in
    /// place (no `split` array allocation) since this is called per candidate on
    /// the per-keystroke hot path.
    private static func wordPrefix(_ text: String, _ q: String) -> Bool {
        guard !q.isEmpty else { return false }
        var atWordStart = true
        var i = text.startIndex
        while i < text.endIndex {
            if atWordStart, text[i...].hasPrefix(q) { return true }
            atWordStart = text[i] == " "
            i = text.index(after: i)
        }
        return false
    }

    /// Merge-sort comparator: higher score, then apps before links before
    /// bookmarks on a tie, then shorter title, then alphabetical (stable).
    public static func before(_ a: SearchHit, _ b: SearchHit) -> Bool {
        if a.score != b.score { return a.score > b.score }
        if a.kind != b.kind { return a.kind.rawValue < b.kind.rawValue }
        if a.title.count != b.title.count { return a.title.count < b.title.count }
        return a.title < b.title
    }

    /// Classic fuzzy subsequence test: are all chars of `needle` found in
    /// `haystack` in order (not necessarily contiguous)? Moved from `AppIndex`
    /// (#2557), which forwards here.
    public static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var it = haystack.makeIterator()
        var next = it.next()
        for ch in needle {
            while let c = next, c != ch { next = it.next() }
            guard next != nil else { return false }
            next = it.next()
        }
        return true
    }
}
