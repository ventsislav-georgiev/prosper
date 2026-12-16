import Foundation

/// The tree's rule for showing an outside string (a name, a link target): unseen scalars dropped, then cut.
package enum OutsideText {
    private static let unseenCategories: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator,
                                                                         .privateUse, .surrogate, .unassigned]

    /// A scalar no label may hold: a control, format, separator, private-use, surrogate, unassigned
    /// or default-ignorable code point (U+3164, U+034F, U+FE0F, ...), or whitespace other than U+0020.
    package static func isUnseen(_ s: Unicode.Scalar) -> Bool {
        unseenCategories.contains(s.properties.generalCategory) || s.properties.isDefaultIgnorableCodePoint
            || (s.properties.isWhitespace && s != " ")
            || s == "\u{2800}"   // QA #751 INFO-7: BRAILLE PATTERN BLANK is a symbol that renders blank
    }

    /// Review INFO 2: an outside string (a symbolic link's target) as the pane may show it: every
    /// scalar the label rule refuses dropped, each base's combining marks capped at three (#1251), then at most `max` characters.
    package static func shown(_ outside: String, max: Int = 160) -> String {
        var w = Work()
        return shown(outside, max: max, work: &w)
    }

    /// #2553: what a clean cost, for the rows that prove the cut: `lookups`, scalars that took Unicode's property tables
    /// (any but printable ASCII); `passes`, strings walked scalar by scalar; `counts`, Character counts taken for a cap.
    package struct Work: Equatable {
        package var lookups = 0, passes = 0, counts = 0
        /// #2643: the memberwise init at package access (ProsperApp builds an empty one in XrayMemory).
        package init(lookups: Int = 0, passes: Int = 0, counts: Int = 0) {
            self.lookups = lookups
            self.passes = passes
            self.counts = counts
        }
    }

    /// #2553: shown, its cost added to `work`. The same text as before (isUnseen's drop, then capMarks, then the cap).
    package static func shown(_ outside: String, max: Int, work: inout Work) -> String {
        let s = clean(outside, newlines: false, work: &work)
        // a Character holds at least one UTF-8 byte: bytes that fit are Characters that fit, without a grapheme walk
        if s.utf8.count <= max { return s }
        work.counts &+= 1
        return s.count <= max ? s : String(s.prefix(Swift.max(0, max - 1))) + "…"
    }

    /// #2553: isUnseen's drop and capMarks' cap (maxMarks) in one walk: a dropped scalar never counts as a mark, so the
    /// result is capMarks(the kept scalars), as shown built it in two. Printable ASCII (U+0020...U+007E) is never unseen
    /// and never a mark: kept with no table lookup, and a string of nothing else is returned as it is. `newlines`
    /// (XrayMemory.cleanBody): U+000A is kept too and starts a new base, as cleaning each line on its own and joining
    /// them on "\n" did.
    package static func clean(_ s: String, newlines: Bool, work: inout Work) -> String {
        if s.utf8.allSatisfy({ ($0 >= 0x20 && $0 < 0x7F) || (newlines && $0 == 0x0A) }) { return s }
        work.passes &+= 1
        var out = String.UnicodeScalarView(), marks = 0
        for u in s.unicodeScalars {
            if (u.value >= 0x20 && u.value < 0x7F) || (newlines && u.value == 0x0A) {
                out.append(u)
                marks = 0
                continue
            }
            work.lookups &+= 1
            if isUnseen(u) { continue }
            let c = u.properties.generalCategory
            marks = c == .nonspacingMark || c == .enclosingMark ? marks + 1 : 0
            if marks <= maxMarks { out.append(u) }
        }
        return String(out)
    }

    /// #1251 R1251-s1a (OQ-150): the marks one base may carry and still be drawn as marks: three, so ordinary Hindi,
    /// Tibetan and pointed Hebrew words stay whole. The one number of capMarks and of the card (AgentPrompt.maxMarks).
    package static let maxMarks = 3

    /// #1251 (B1235-1): at most `max` (three) nonspacing or enclosing marks (Mn, Me) per BASE, so one glyph's ink stays
    /// near its own line; every other scalar stays. B1251-2: the count starts again at every scalar that is not such a
    /// mark, so each consonant of an Indic conjunct (one Character) carries its own marks and ordinary words stay whole.
    package static func capMarks(_ s: String, max: Int = maxMarks) -> String {
        var out = String.UnicodeScalarView(), marks = 0
        for u in s.unicodeScalars {
            let c = u.properties.generalCategory
            marks = c == .nonspacingMark || c == .enclosingMark ? marks + 1 : 0
            if marks <= max { out.append(u) }
        }
        return String(out)
    }
}
