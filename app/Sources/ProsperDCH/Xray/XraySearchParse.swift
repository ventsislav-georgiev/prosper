import Foundation
import ProsperEngineKernel

/// #1355 (X-ray P7, dch README "Search"): `dch --xray <n> --search <text> --json`'s one object as the Search tab's
/// rows. Every string is outside data: OutsideText.shown cleans it where it is drawn (XraySearchRow).
package struct XraySearch: Equatable {
    package struct Hit: Equatable {
        /// dch's `who`: "user", "assistant" or "tool" (any other word kept, capped).
        package var who: String
        package var tool: String?
        package var at: Date?
        package var snippet: String
        /// #1611 (dch 1.111.0): dch's `"answer": true` on one hit per group; false from an older dch.
        package var answer = false
    }

    /// #1611 (dch #498, 1.110.0 `--scope project`): another session's group, as dch sent it (only one with a hit).
    /// `sessionID` keys "open that session"; the name is the fallback (an ended session's name can be reused, dch #493).
    package struct Group: Equatable {
        package var session: String
        package var sessionID: String?
        package var lastActive: Date?
        package var hits: [Hit]
        package var more: Bool
    }

    /// #1611 (dch 1.111.0): the top-level `first` and `latest` mentions; nil from an older dch or when dch sent null.
    package struct Moment: Equatable {
        package var session: String
        package var at: Date?
        package var snippet: String
    }

    package var hits: [Hit]
    /// dch 1.94 (#457) keeps the hits of the newest 50 turns, up to 500, newest first; it says `more` past a 51st turn or a
    /// 501st hit. Prosper draws the first 50 hits (maxHits), so a host that sends more than 50 counts as `more` too.
    package var more: Bool
    /// dch stopped early (`why`: "bytes", "time" or "range"); the hits shown stand.
    package var partial: Bool
    package var why: String?
    /// #1611: the other sessions' groups in dch's order (its project newest first, then other projects); [] unscoped.
    package var others: [Group] = []
    package var first: Moment? = nil
    package var latest: Moment? = nil

    /// #1611: `--search --scope` (#498) and --search inside --requests (#501) need dch 1.110.0 (XrayTabs.minimumDch's pattern).
    package static let scopeMinimum = [1, 110, 0]
    package static func scoped(_ version: [Int]?) -> Bool { version.map { DchCommand.isAtLeast($0, scopeMinimum) } ?? false }
    /// #1611: dch's file cap (64 sessions) bounds the groups kept.
    package static let maxGroups = 64

    /// Caps: 50 drawn hits (the newest of dch's up to 500); a snippet 400 scalars (dch: about
    /// 160 bytes), a tool name 120, `who` and `why` 16; the whole answer 16 MiB (XrayPanels.maxReadBytes).
    package static let maxHits = 50
    package static let snippetCap = 400
    package static let toolCap = 120
    package static let wordCap = 16

    /// dch 1.94 (#456): a snippet that starts past the text's start begins with "\u{2026} ". Drawn as the cue that the text
    /// was cut; spoken without it. Only that leading pair goes, never one inside the text. (Search has no highlight.)
    package static func withoutLeadingEllipsis(_ s: String) -> String {
        s.unicodeScalars.starts(with: "\u{2026} ".unicodeScalars) ? String(s.unicodeScalars.dropFirst(2)) : s
    }

    package static let tooLarge = "The search answer was too large"
    package static let cannotSearch = "This host\u{2019}s dch cannot search"
    package static let refused = "Search was refused"
    /// The query rule, said where a query fails DchCtl.searchOK (nothing runs then).
    package static let badQuery = "Search needs 2 to 200 bytes and no control character"

    /// The parse: bytes in, never throws; nil unless one object with schema 1 and a hits array. A hit that is not an
    /// object or has no snippet is skipped.
    /// #1611: a scoped answer (a `sessions` array, dch #498) takes its first group as this session's hits and the rest
    /// as `others`, in dch's order (Round 4: never re-sorted by time); a group that is not an object is skipped.
    package static func parse(_ data: Data) -> XraySearch? {
        guard data.count <= XrayReads.maxBytes, let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              o["schema"] as? Int == 1 else { return nil }
        func text(_ v: Any?, _ max: Int) -> String? { (v as? String).map { String($0.unicodeScalars.prefix(max)) } }
        // bounded before Date: a far time from outside stays in range
        func date(_ v: Any?) -> Date? { (v as? Double).flatMap { (0...1e10).contains($0) ? Date(timeIntervalSince1970: $0) : nil } }
        func hits(_ list: [Any]) -> (hits: [Hit], over: Bool) {
            let rows = list.compactMap { $0 as? [String: Any] }
            return (rows.prefix(maxHits).compactMap { h -> Hit? in
                guard let snippet = text(h["snippet"], snippetCap) else { return nil }
                return Hit(who: text(h["who"], wordCap) ?? "", tool: text(h["tool"], toolCap), at: date(h["at"]), snippet: snippet,
                           answer: h["answer"] as? Bool == true)
            }, rows.count > maxHits)
        }
        func moment(_ v: Any?) -> Moment? {
            guard let m = v as? [String: Any], let snippet = text(m["snippet"], snippetCap) else { return nil }
            return Moment(session: text(m["session"], 64) ?? "", at: date(m["at"]), snippet: snippet)
        }
        let groups = (o["sessions"] as? [Any])?.compactMap { $0 as? [String: Any] }
        // a scoped answer's own group is its first (dch sends it also with no hit); unscoped: today's top-level hits
        guard let list = groups.map({ $0.first?["hits"] as? [Any] ?? [] }) ?? o["hits"] as? [Any] else { return nil }
        let own = hits(list), why = text(o["why"], wordCap)
        var s = XraySearch(hits: own.hits, more: (groups?.first ?? o)["more"] as? Bool == true || own.over,
                           partial: o["partial"] as? Bool == true, why: why)
        s.others = (groups ?? []).dropFirst().prefix(maxGroups).map { g in
            let h = hits(g["hits"] as? [Any] ?? [])
            return Group(session: text(g["session"], 64) ?? "", sessionID: text(g["session_id"], 64), lastActive: date(g["last_active"]),
                         hits: h.hits, more: g["more"] as? Bool == true || h.over)
        }.filter { !$0.hits.isEmpty }
        (s.first, s.latest) = (moment(o["first"]), moment(o["latest"]))
        return s
    }

    /// #2406: the neutral cap notice (dch README: "the 50 newest are shown"), an info item, not a warning.
    package var capNote: [String] { more ? ["the \(Self.maxHits) newest are shown"] : [] }

    /// The warning lines under the hits (the early stop and why).
    package var footer: [String] {
        var out: [String] = []
        if partial {
            let reason = ["bytes": ": too much to read", "time": ": too long", "range": ": the history changed",
                          "files": ": too many sessions"][why ?? ""] ?? ""   // #1611: dch #498's 64-file cap
            out.append("the search stopped early" + reason)
        }
        return out
    }
}
