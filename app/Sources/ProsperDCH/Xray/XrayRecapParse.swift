import Foundation
import ProsperEngineKernel

// #2755 (X-ray phase 2): dch's `--since` answer and its parse, moved from ProsperApp's XrayRecap.swift (#1625, #1764),
// which keeps the clock, the per-window recaps and the strip.

/// dch's `--since` answer. Every string is outside data: drawn through OutsideText.shown (title, refsLine).
package struct XrayRecap: Equatable {
    package struct Chapter: Equatable {
        /// dch's `chapter` anchor (the --chapter form's argument; DchCtl.anchorOK checks it before any read).
        package var anchor: String
        /// dch's `turn_title`; nil when dch sent null.
        package var title: String?
        package var at: Date?
    }

    package struct Ref: Equatable {
        package var key: String
        package var shape: String
        package var text: String
        /// The mentions since `since` (1 when dch sent no good count).
        package var count: Int
        package var lastAt: Date?
    }

    package var since: Date?
    package var chapters: [Chapter]
    package var refs: [Ref]
    /// dch's `more` (a cap cut), or more rows than dch's caps came.
    package var more: Bool
    /// dch's `partial`: the read stopped before `since`; only the newest turns are here.
    package var partial: Bool

    /// dch 1.113.0 (#516) knows `--since` (XraySearch.scopeMinimum's pattern).
    package static let minimumDch = [1, 113, 0]
    package static func supported(_ version: [Int]?) -> Bool { version.map { DchCommand.isAtLeast($0, minimumDch) } ?? false }

    /// The gap: a session focused again this long after it last left the focus gets a recap.
    package static let gap: TimeInterval = 30 * 60

    /// dch's caps (20 chapters, 30 refs) held against a host that sends more; a title as TranscriptOutline's.
    package static let maxChapters = 20
    package static let maxRefs = 30
    package static let anchorCap = 128
    package static let keyCap = 512
    package static let textCap = 240
    package static let shapeCap = 16
    /// #1764: the strip draws the first 2 titles, each cut near 32 characters, and the top 3 refs.
    package static let shownChapters = 2
    package static let shownRefs = 3
    package static let shortTitle = 32
    /// #1764: the ref shapes the strip keeps (tickets, OQ ids as "ticket:OQ-n", PRs and issues); never a file or a URL.
    package static let keptShapes: Set<XrayRefs.Shape> = [.ticket, .pull, .issue]

    package var isEmpty: Bool { chapters.isEmpty && refs.isEmpty }

    /// Bytes in, never throws: nil unless one object with schema 1 and both arrays. A row that is not an object, a
    /// chapter with no anchor or a ref with no key or text is skipped. #1764: a harness turn (isHarness) and a ref of
    /// another shape than keptShapes are dropped here, once; the refs are kept most mentioned first (dch's order on a tie).
    package static func parse(_ data: Data) -> XrayRecap? {
        guard data.count <= XrayChapters.maxBytes, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              o["schema"] as? Int == 1, let cs = o["chapters"] as? [Any], let rs = o["refs"] as? [Any] else { return nil }
        func text(_ v: Any?, _ max: Int) -> String? { (v as? String).map { String($0.unicodeScalars.prefix(max)) } }
        // bounded before Date: a far time from outside stays in range
        func date(_ v: Any?) -> Date? { (v as? Double).flatMap { (0...1e10).contains($0) ? Date(timeIntervalSince1970: $0) : nil } }
        let chapterRows = cs.compactMap { $0 as? [String: Any] }, refRows = rs.compactMap { $0 as? [String: Any] }
        let chapters = chapterRows.prefix(maxChapters).compactMap { c -> Chapter? in
            guard let a = text(c["chapter"], anchorCap), !a.isEmpty, !isHarness(c["turn_title"] as? String) else { return nil }
            return Chapter(anchor: a, title: text(c["turn_title"], TranscriptOutline.titleCap), at: date(c["at"]))
        }
        let refs = refRows.prefix(maxRefs).compactMap { r -> Ref? in
            guard let k = text(r["key"], keyCap), !k.isEmpty, let t = text(r["text"], textCap),
                  let shape = text(r["shape"], shapeCap), XrayRefs.Shape(rawValue: shape).map({ keptShapes.contains($0) }) == true else { return nil }
            return Ref(key: k, shape: shape, text: t, count: XrayChapters.count(r["count"]) ?? 1, lastAt: date(r["last_at"]))
        }.enumerated().sorted { ($0.element.count, $1.offset) > ($1.element.count, $0.offset) }.map(\.element)
        return XrayRecap(since: date(o["since"]), chapters: chapters, refs: refs,
                         more: XrayChapters.isTrue(o["more"]) || chapterRows.count > maxChapters || refRows.count > maxRefs,
                         partial: XrayChapters.isTrue(o["partial"]))
    }

    /// #1764: a turn the harness wrote, not the person: a title that opens with a tag (<task-notification>,
    /// <system-reminder>, <command-name>, <local-command-stdout>, ...) or "[Request interrupted".
    package static func isHarness(_ title: String?) -> Bool {
        guard let t = title?.drop(while: \.isWhitespace) else { return false }
        return t.hasPrefix("[Request interrupted") || t.prefixMatch(of: /<[a-z][a-z0-9_-]*[\s>]/) != nil
    }

    /// #1764: "Away 2h \u{00B7} 13 new prompts" ("no new prompts" when only refs came; "13+" past a cap; " \u{00B7} newest only" when dch stopped early); no
    /// "Away" part when dch sent no since.
    package func headline(now: Date) -> String {
        let n = chapters.count
        let prompts = n == 0 && !more ? "no new prompts" : "\(n)\(more ? "+" : "") new prompt\(n == 1 && !more ? "" : "s")"
        return ([since.map { "Away " + Self.span(now.timeIntervalSince($0)) }, prompts].compactMap { $0 }
            .joined(separator: " \u{00B7} ")) + (partial ? " \u{00B7} newest only" : "")
    }

    /// "45m", "2h", "3d", floored; a clock that went back is "0m".
    package static func span(_ t: TimeInterval) -> String {
        let m = t.isFinite ? Int(min(max(t, 0), 1e12) / 60) : 0
        return m < 60 ? "\(m)m" : m < 24 * 60 ? "\(m / 60)h" : "\(m / (24 * 60))d"
    }

    /// A title in full, cleaned (the tooltip); "Untitled turn" for none.
    package static func fullTitle(_ c: Chapter) -> String {
        let t = OutsideText.shown(c.title ?? "", max: TranscriptOutline.titleCap)
        return t.trimmingCharacters(in: .whitespaces).isEmpty ? "Untitled turn" : t
    }

    /// #1764: a title as drawn: at most shortTitle characters, cut at the last word boundary with an ellipsis (a
    /// single long word is cut where it reaches the cap).
    package static func title(_ c: Chapter) -> String {
        let t = fullTitle(c)
        guard t.count > shortTitle else { return t }
        let head = t.prefix(shortTitle - 1)
        let word = head.lastIndex(of: " ").map { head[..<$0] }.flatMap { $0.count >= shortTitle / 2 ? $0 : nil } ?? head
        return String(word).replacing(/[\s\p{P}]+$/, with: "") + "\u{2026}"   // "fix it:" + ... reads "fix it..."
    }

    /// #1764: the top refs as chips, cleaned: "o/r#41 \u{00D7}2", "FT-1"; "\u{00D7}N" only above 1.
    package var refChips: [String] {
        refs.prefix(Self.shownRefs).map { OutsideText.shown($0.text, max: 40) + ($0.count > 1 ? " \u{00D7}\($0.count)" : "") }
    }

    /// #1764: the refs past the chips ("+N more" opens the X-ray drawer); 0: none.
    package var moreRefs: Int { max(0, refs.count - Self.shownRefs) }
}

extension XrayTarget {
    /// #1625: dch README v1.113.0:2132 "dch --xray <n> --since <time> --json"; the time as epoch seconds (the Mac's
    /// clock, so a remote host's own clock never moves it), floored: dch keeps what began at or after it.
    package func sinceArgs(_ since: Date, dch version: [Int]?) -> [String] {
        let s = since.timeIntervalSince1970
        return head(dch: version) + ["--since", String(Int(s.isFinite ? min(max(s, 0), 1e10) : 0)), "--json"]
    }
}
