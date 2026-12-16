import SwiftUI
import ProsperEngineKernel

/// #1760: a card snippet's inline Markdown as styled runs, built once when the card's data is parsed (never in a body).
/// Order (clean after parse): transcript tags folded to Markdown or dropped, line-start block marks made compact,
/// Foundation's inline-only parse (entities decoded there), THEN every run cleaned with OutsideText's rule (unseen
/// scalars dropped, combining marks capped across run joins), then the whole cut at `max` characters.
/// Reuse note: AttributedString(markdown:, .inlineOnlyPreservingWhitespace) over TextViewer's MarkdownRenderer, which
/// lays out a whole document into an NSAttributedString for TextKit; a one-line snippet needs neither.
enum XrayRich {
    struct Run: Equatable, Sendable {
        struct Style: OptionSet, Equatable, Sendable {
            let rawValue: UInt8
            static let bold = Style(rawValue: 1), italic = Style(rawValue: 2), code = Style(rawValue: 4)
            static let strike = Style(rawValue: 8), link = Style(rawValue: 16), hit = Style(rawValue: 32)
            /// #2350: a quoted span ("…", with its marks) and a ref (#N, OQ-N, PR #N); only XrayQuestionBody.styled sets them.
            static let quote = Style(rawValue: 64), ref = Style(rawValue: 128)
        }
        var text: String
        var style: Style = []
    }

    /// Rows count the work, not time: one per runs(_:) call. shortcut: unsynchronised (a test counter), atomics if read live.
    nonisolated(unsafe) static var parses = 0
    /// The ones run on the main thread (a cache-hit open must add none).
    nonisolated(unsafe) static var mainParses = 0

    /// Private-use marks around the ref inside a sentence; OutsideText drops private use, so a cleaned part never holds one.
    static let hitOpen: Unicode.Scalar = "\u{E000}", hitClose: Unicode.Scalar = "\u{E001}"

    /// A sentence's parts (each already cleaned at parse) as one parse, the ref's part flagged `hit`.
    static func runs(before: String, hit: String, after: String, max: Int) -> [Run] {
        hit.isEmpty ? runs(before + after, max: max)
            : runs(before + String(hitOpen) + hit + String(hitClose) + after, max: max)
    }

    static func runs(_ text: String, max: Int) -> [Run] {
        parses += 1
        if Thread.isMainThread { mainParses += 1 }
        var raw: [Run] = []
        var inHit = false
        for (n, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            guard let l = compact(String(line)) else { continue }
            if n > 0, !raw.isEmpty { raw.append(Run(text: "\n")) }   // ours, not outside data
            let opts = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false,
                                                               interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                               failurePolicy: .returnPartiallyParsedIfPossible)
            let a = (try? AttributedString(markdown: untag(l), options: opts)) ?? AttributedString(l)
            for r in a.runs {
                var st: Run.Style = []
                if let i = r.inlinePresentationIntent {
                    if i.contains(.stronglyEmphasized) { st.insert(.bold) }
                    if i.contains(.emphasized) { st.insert(.italic) }
                    if i.contains(.code) { st.insert(.code) }
                    if i.contains(.strikethrough) { st.insert(.strike) }
                }
                if r.link != nil { st.insert(.link) }
                // split at the hit marks: the ref keeps its highlight whatever Markdown wraps it
                var cur = String.UnicodeScalarView()
                for u in String(a[r.range].characters).unicodeScalars {
                    if u == hitOpen || u == hitClose {
                        raw.append(Run(text: String(cur), style: inHit ? st.union(.hit) : st))
                        cur = String.UnicodeScalarView()
                        inHit = u == hitOpen
                    } else {
                        cur.append(u)
                    }
                }
                raw.append(Run(text: String(cur), style: inHit ? st.union(.hit) : st))
            }
        }
        return clean(raw, max: max)
    }

    /// OutsideText's rule over the produced runs: unseen scalars dropped (the "\n" between lines kept: ours), marks
    /// capped per base across run joins, empty runs gone, equal neighbours merged, then cut at `max` characters.
    static func clean(_ runs: [Run], max: Int) -> [Run] {
        var out: [Run] = [], marks = 0, left = Swift.max(1, max)
        for r in runs {
            var v = String.UnicodeScalarView()
            for u in r.text.unicodeScalars {
                if r.text == "\n" { v.append(u); marks = 0; continue }
                if OutsideText.isUnseen(u) { continue }
                let c = u.properties.generalCategory
                marks = c == .nonspacingMark || c == .enclosingMark ? marks + 1 : 0
                if marks <= OutsideText.maxMarks { v.append(u) }
            }
            var t = String(v)
            guard !t.isEmpty, left > 0 else { continue }
            if t.count > left { t = String(t.prefix(Swift.max(0, left - 1))) + "\u{2026}" }
            left -= t.count
            if let last = out.last, last.style == r.style, t != "\n", last.text != "\n" {
                out[out.count - 1].text += t
            } else {
                out.append(Run(text: t, style: r.style))
            }
        }
        while out.last?.text == "\n" { out.removeLast() }
        return out
    }

    /// One line of a block made compact: a fence line gone (nil), a heading's or quote's marks dropped, a list
    /// marker a bullet. The rest of the line stays for the inline parse.
    static func compact(_ line: String) -> String? {
        let t = line.drop { $0 == " " }
        if t.hasPrefix("```") || t.hasPrefix("~~~") { return nil }
        if let h = t.firstIndex(where: { $0 != "#" }), h != t.startIndex, t.distance(from: t.startIndex, to: h) <= 6, t[h] == " " {
            return String(t[t.index(after: h)...])
        }
        for q in ["> ", "- ", "* ", "+ "] where t.hasPrefix(q) {
            return (q == "> " ? "" : "\u{2022} ") + t.dropFirst(2)
        }
        return String(line)
    }

    /// Transcript HTML-ish tags (<summary>, <details>, <b>, ...) outside backtick code: an inline style's tag becomes
    /// its Markdown mark, any other tag goes. A "<" that does not open a tag stays a "<".
    static func untag(_ s: String) -> String {
        let marks: [String: String] = ["b": "**", "strong": "**", "i": "*", "em": "*", "code": "`", "s": "~~",
                                       "del": "~~", "strike": "~~", "br": " "]
        var out = "", code = false, i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == "`" { code.toggle() }
            if c == "<", !code, let close = s[i...].prefix(64).firstIndex(of: ">") {
                let inner = s[s.index(after: i)..<close]
                let name = inner.drop { $0 == "/" }.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                if let f = name.first, f.isLetter,
                   inner.dropFirst(inner.hasPrefix("/") ? 1 : 0).dropFirst(name.count).first.map({ $0 == " " || $0 == "/" }) ?? true {
                    out += marks[name.lowercased()] ?? ""
                    i = s.index(after: close)
                    continue
                }
            }
            out.append(c)
            i = s.index(after: i)
        }
        return out
    }

    /// The runs' text, lowercased once, for the card's filter (no parse per keystroke).
    static func fold(_ runs: [Run]) -> String { runs.map(\.text).joined().lowercased() }

    /// The runs drawn at `size`: bold, italic, code in the mono face on a faint chip, links blue and underlined (never
    /// opened: outside data), strikethrough, the ref semibold blue, and each case-insensitive `match` of the filter on
    /// a highlight (with bold, not by colour alone).
    @MainActor static func attributed(_ runs: [Run], size: CGFloat, match: String = "") -> AttributedString {
        var out = AttributedString()
        for r in runs {
            var parts: [(Substring, Bool)] = []
            var from = r.text.startIndex
            while !match.isEmpty, from < r.text.endIndex,
                  let m = r.text.range(of: match, options: .caseInsensitive, range: from..<r.text.endIndex), !m.isEmpty {
                parts += [(r.text[from..<m.lowerBound], false), (r.text[m], true)]
                from = m.upperBound
            }
            parts.append((r.text[from...], false))
            for (t, hit) in parts where !t.isEmpty {
                var a = AttributedString(String(t))
                let bold = r.style.contains(.bold) || r.style.contains(.hit) || hit
                let weight: Font.Weight = bold ? .semibold : r.style.contains(.ref) ? .medium : .regular   // #2350: a ref medium
                var f = r.style.contains(.code) ? Neon.font(size * 0.92, weight: weight, design: .monospaced) : Neon.font(size, weight: weight)
                if r.style.contains(.italic) || r.style.contains(.quote) { f = f.italic() }
                a.font = f
                a.foregroundColor = r.style.contains(.hit) || r.style.contains(.link) || r.style.contains(.ref) ? XrayInk.accentInk : XrayInk.textPrimary   // #2049: drawn on the card's XrayInk.surface
                if r.style.contains(.code) { a.backgroundColor = XrayInk.textSecondary.opacity(0.14) }
                if r.style.contains(.quote) { a.backgroundColor = XrayInk.accentRing.opacity(0.12) }   // #2350: the operator's words
                if hit { a.backgroundColor = XrayInk.accentRing.opacity(0.24) }
                if r.style.contains(.strike) { a.strikethroughStyle = .single }
                if r.style.contains(.link) { a.underlineStyle = .single }
                out += a
            }
        }
        return out
    }
}

/// #2350 (operator 2026-12-03): a question's body (a ledger question's description, outside data) as blocks for the
/// answer box and the card: paragraphs, labelled lead-ins ("Recommendation: …"), option rows ("(a) …", "(b,
/// recommended) …", "a) …" at a line start) and appended "Update YYYY-MM-DD …" sections. Parsed once per body text
/// (memo below), off main from the view; every block's text goes through XrayRich.runs (inline Markdown, then
/// OutsideText's rule), then `styled` (quotes, refs, bare URLs).
/// Prosper has no text option parser of its own: the chips are dch's `options`/`recommended` fields (XrayTasks.task).
/// The option rule here, pinned by XrayQuestionBodyTests: a marker opens a row only (1) in the body's first section
/// (never inside an Update, where "(a) stays possible" is a mention), (2) at a line start or after ". ", "; " or ": ",
/// (3) as the next letter of a run that starts at "a" (a stray "(b)" or "changes to (b)" stays text), and (4) when the
/// first section holds at least two such markers; else no row at all and the text stays prose.
enum XrayQuestionBody {
    enum Block: Equatable, Sendable {
        case paragraph([XrayRich.Run])
        case labelled(String, [XrayRich.Run])
        case option(letter: String, recommended: Bool, runs: [XrayRich.Run])
        case update(String)
    }

    /// A block's cap, as XrayRichBlock's (the description is 16 KB upstream).
    static let cap = 32 * 1024
    /// The lead-ins that become labelled rows, matched case-insensitively before a ":".
    static let labels = ["What it blocks", "Recommendation", "Blocks", "Options"]
    static let letters: [Character] = ["a", "b", "c", "d", "e", "f", "g", "h"]
    /// Rows count the work, not time: one per body parsed. shortcut: unsynchronised (a test counter), atomics if read live.
    nonisolated(unsafe) static var parses = 0

    final class Box: Sendable {
        let blocks: [Block]
        init(_ b: [Block]) { blocks = b }
    }
    /// Per body text: a re-open, a re-render or the card after the box parses nothing again.
    nonisolated(unsafe) static let memo: NSCache<NSString, Box> = {
        let c = NSCache<NSString, Box>()
        c.countLimit = 64
        return c
    }()

    static func cached(_ text: String) -> [Block]? { memo.object(forKey: text as NSString)?.blocks }

    /// The view's entry: a memo hit at once, else the parse on a detached task (never on main).
    static func parse(_ text: String) async -> [Block] {
        if let b = cached(text) { return b }
        return await Task.detached(priority: .userInitiated) {
            let b = blocks(text)
            memo.setObject(Box(b), forKey: text as NSString)
            return b
        }.value
    }

    static func optionLabel(_ letter: String, recommended: Bool) -> String { "option \(letter)" + (recommended ? ", recommended" : "") }
    static func plain(_ runs: [XrayRich.Run]) -> String { runs.map(\.text).joined() }

    private struct Piece {
        var label: String?
        var body: [Character]
        var marks: [(at: Int, len: Int, letter: Character, rec: Bool)] = []
    }

    static func blocks(_ text: String) -> [Block] {
        parses += 1
        // sections: the first, then one per "Update <date>" line; paragraphs split at blank lines
        var sections: [(header: String?, paras: [[Character]])] = [(nil, [])]
        var para: [Character] = []
        func endPara() {
            if !para.allSatisfy(\.isWhitespace) { sections[sections.count - 1].paras.append(para) }
            para = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let u = update(Substring(line)) {
                endPara()
                sections.append((u.header, []))
                para = Array(u.rest)
            } else if line.allSatisfy(\.isWhitespace) {
                endPara()
            } else {
                if !para.isEmpty { para.append("\n") }
                para += Array(line)
            }
        }
        endPara()
        var parts: [(header: String?, pieces: [[Piece]])] = sections.map { s in (s.header, s.paras.map { pieces($0) }) }
        // the options: first section only, a run from "a" in order, at least two
        var next = 0, found = 0
        for s in parts.indices.prefix(1) {   // parts holds the first section always
            for p in parts[s].pieces.indices {
            for k in parts[s].pieces[p].indices {
                let b = parts[s].pieces[p][k].body
                var i = 0
                while i < b.count, next < letters.count {
                    if boundary(b, i), let m = marker(b, i), m.letter == letters[next] {
                        parts[s].pieces[p][k].marks.append((i, m.len, m.letter, m.rec))
                        next += 1; found += 1; i += m.len
                    } else { i += 1 }
                }
            }
            }
        }
        if found < 2 { parts[0].pieces = parts[0].pieces.map { $0.map { var q = $0; q.marks = []; return q } } }
        var out: [Block] = []
        for s in parts {
            if let h = s.header { out.append(.update(h)) }
            for pc in s.pieces.joined() {
                let lead = pc.body[..<(pc.marks.first?.at ?? pc.body.count)]
                if let l = pc.label { out.append(.labelled(l, runs(trim(lead)))) }
                else if !trim(lead).isEmpty { out.append(.paragraph(runs(trim(lead)))) }
                for (n, m) in pc.marks.enumerated() {
                    let end = n + 1 < pc.marks.count ? pc.marks[n + 1].at : pc.body.count
                    let t = trim(pc.body[(m.at + m.len)..<max(m.at + m.len, end)], drop: ";")
                    out.append(.option(letter: String(m.letter), recommended: m.rec, runs: runs(t)))
                }
            }
        }
        return out
    }

    static func runs<S: Collection>(_ c: S) -> [XrayRich.Run] where S.Element == Character {
        styled(XrayRich.runs(String(c), max: cap))
    }

    static func trim(_ c: ArraySlice<Character>, drop: Character? = nil) -> ArraySlice<Character> {
        var s = c
        while let f = s.first, f.isWhitespace { s = s.dropFirst() }
        while let l = s.last, l.isWhitespace || l == drop { s = s.dropLast() }
        return s
    }

    /// "Update 2026-12-03 …" (any case, a leading "#"/"*" run and spaces allowed): the header and the line's rest.
    static func update(_ line: Substring) -> (header: String, rest: Substring)? {
        let t = line.drop { $0 == " " || $0 == "#" || $0 == "*" }
        guard t.prefix(7).lowercased() == "update " else { return nil }
        let d = t.dropFirst(7).prefix(10)
        guard d.count == 10, d.enumerated().allSatisfy({ ($0.offset == 4 || $0.offset == 7) ? $0.element == "-" : ($0.element.isASCII && $0.element.isNumber) })
        else { return nil }
        let after = t.dropFirst(17)
        guard after.first.map({ !$0.isLetter && !$0.isNumber }) ?? true else { return nil }
        return ("Update " + d, after.drop { $0 == " " || $0 == ":" || $0 == "*" || $0 == "," })
    }

    /// A paragraph cut at its lead-ins ("Recommendation: …"), each at a boundary; the text before the first is unlabelled.
    private static func pieces(_ p: [Character]) -> [Piece] {
        var out = [Piece(label: nil, body: [])], i = 0
        while i < p.count {
            if boundary(p, i), let l = labels.first(where: { l in
                i + l.count < p.count && p[i + l.count] == ":" && String(p[i..<(i + l.count)]).lowercased() == l.lowercased()
            }) {
                out.append(Piece(label: l, body: []))
                i += l.count + 1
                while i < p.count, p[i] == " " { i += 1 }
                continue
            }
            out[out.count - 1].body.append(p[i])
            i += 1
        }
        return out.filter { $0.label != nil || !$0.body.allSatisfy(\.isWhitespace) }
    }

    /// A line start (spaces before it allowed) or right after ". ", "; " or ": ".
    static func boundary(_ c: [Character], _ i: Int) -> Bool {
        var j = i
        while j > 0, c[j - 1] == " " { j -= 1 }
        if j == 0 || c[j - 1] == "\n" { return true }
        return j < i && ".;:".contains(c[j - 1])
    }

    /// "(a)", "(a, recommended)" or, at a line start only, "a)", followed by a space, a ":" or the end.
    static func marker(_ c: [Character], _ i: Int) -> (letter: Character, rec: Bool, len: Int)? {
        func ok(_ n: Int) -> Bool { i + n == c.count || c[i + n].isWhitespace || c[i + n] == ":" }
        guard i < c.count else { return nil }
        if c[i] == "(", i + 2 < c.count, letters.contains(c[i + 1]) {
            if c[i + 2] == ")" { return ok(3) ? (c[i + 1], false, 3) : nil }
            guard c[i + 2] == "," else { return nil }
            var j = i + 3
            while j < c.count, c[j] == " " { j += 1 }
            let w = "recommended"
            guard j + w.count < c.count, String(c[j..<(j + w.count)]).lowercased() == w, c[j + w.count] == ")" else { return nil }
            return ok(j + w.count + 1 - i) ? (c[i + 1], true, j + w.count + 1 - i) : nil
        }
        if letters.contains(c[i]), i + 1 < c.count, c[i + 1] == ")", i == 0 || c[i - 1] == "\n" || c[..<i].reversed().prefix(while: { $0 != "\n" }).allSatisfy({ $0 == " " }) {
            return ok(2) ? (c[i], false, 2) : nil
        }
        return nil
    }

    /// #2350 S2: inside each non-code run, a quoted span ("…" or “…”, marks kept) gets `.quote`, a ref (#N, OQ-N, PR #N)
    /// `.ref`, and a bare http(s) URL `.link` with a short form (host, then its last three path parts): drawn as a
    /// link, never opened here (outside data; the card's Open is the one opener).
    static func styled(_ runs: [XrayRich.Run]) -> [XrayRich.Run] {
        var out: [XrayRich.Run] = []
        for r in runs {
            if r.style.contains(.code) || r.text == "\n" { out.append(r); continue }
            for (seg, q) in quoteSplit(Array(r.text)) {
                let base = q ? r.style.union(.quote) : r.style
                var plain: [Character] = [], i = 0
                func flush() { if !plain.isEmpty { out.append(.init(text: String(plain), style: base)); plain = [] } }
                while i < seg.count {
                    if let u = url(seg, i) {
                        flush(); out.append(.init(text: u.shown, style: base.union(.link))); i += u.len
                    } else if let n = ref(seg, i) {
                        flush(); out.append(.init(text: String(seg[i..<(i + n)]), style: base.union(.ref))); i += n
                    } else {
                        plain.append(seg[i]); i += 1
                    }
                }
                flush()
            }
        }
        return out
    }

    /// Straight quotes open only after a non-letter (an inch mark or "it"s apostrophe-like use stays text); curly pairs always.
    static func quoteSplit(_ c: [Character]) -> [([Character], Bool)] {
        var out: [([Character], Bool)] = [], from = 0, i = 0
        while i < c.count {
            let close: Character? = c[i] == "\u{201C}" ? "\u{201D}"
                : c[i] == "\"" && (i == 0 || !(c[i - 1].isLetter || c[i - 1].isNumber)) ? "\"" : nil
            if let close, let j = c[(i + 1)...].firstIndex(of: close), j > i + 1 {
                if from < i { out.append((Array(c[from..<i]), false)) }
                out.append((Array(c[i...j]), true))
                (from, i) = (j + 1, j + 1)
                continue
            }
            i += 1
        }
        if from < c.count { out.append((Array(c[from...]), false)) }
        return out
    }

    /// "#2341", "OQ-235", "PR #3" standing alone (no letter, digit, "#", "-" or "_" right before or a letter or digit after).
    static func ref(_ c: [Character], _ i: Int) -> Int? {
        if i > 0, c[i - 1].isLetter || c[i - 1].isNumber || "#-_".contains(c[i - 1]) { return nil }
        var j = i
        for p in ["PR #", "OQ-", "#"] where c.count - i > p.count && String(c[i..<(i + p.count)]) == p {
            j = i + p.count
            break
        }
        guard j > i else { return nil }
        var k = j
        while k < c.count, k - j < 9, c[k].isASCII, c[k].isNumber { k += 1 }
        guard k > j, k == c.count || !(c[k].isLetter || c[k].isNumber) else { return nil }
        return k - i
    }

    /// A bare http(s) URL up to whitespace or a quote, trailing sentence punctuation left out; nil when too short.
    static func url(_ c: [Character], _ i: Int) -> (len: Int, shown: String)? {
        if i > 0, c[i - 1].isLetter || c[i - 1].isNumber { return nil }
        let rest = c[i...]
        guard rest.starts(with: "https://") || rest.starts(with: "http://") else { return nil }
        var j = i
        while j < c.count, !c[j].isWhitespace, !"\"<>\u{201D}".contains(c[j]) { j += 1 }
        while j > i, ".,;:)!?'".contains(c[j - 1]) { j -= 1 }
        let raw = String(c[i..<j])
        guard j - i > (raw.hasPrefix("https") ? 8 : 7) else { return nil }
        return (j - i, short(raw))
    }

    /// "github.com/…/repo/pull/25783": the host, then the last three path parts ("…/" when more were left out).
    static func short(_ raw: String) -> String {
        guard let u = URL(string: raw), let h = u.host, !h.isEmpty else { return raw }
        let parts = u.path.split(separator: "/")
        if parts.isEmpty { return h }
        return h + (parts.count > 3 ? "/\u{2026}/" : "/") + parts.suffix(3).joined(separator: "/")
    }
}
