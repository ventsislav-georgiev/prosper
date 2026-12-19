import Foundation
import ProsperEngineKernel

// #2757 (X-ray phase 4): moved from ProsperApp/AgentWindow/XrayRefCard.swift, `package` added; Definition.mark reads
// commandMark here (XrayRefContext.commandMark forwards). The ref texts below are new: both ports' (DCHControl.refAnswer).

/// #1416 (#1356 step 2, dch README "--ref"): `dch --xray <n> --ref <text> --scope project --full --json`'s NDJSON, one
/// object per line with schema 1: first, definition, mention, tally, progress, resolved, done. Every string is outside
/// data, cleaned here (OutsideText.shown). An unknown key, kind or word is kept as a word or skipped; parse never throws.
package struct XrayRefStream: Equatable {
    package struct First: Equatable {
        package var session: String
        package var key: String
        package var shape: String
        package var text: String
        /// #1565 (6.3): dch's own ms from its start to this line (`elapsed_ms`, xray.c:4983 at v1.99.0); nil: not sent.
        package var elapsed: Int? = nil
    }

    package struct Definition: Equatable {
        package var session: String
        package var at: Date?
        package var title: String
        /// Cleaned, newlines kept, at most passageCap scalars.
        package var passage: String
        package var rule: String
        package var chapter: String?          // an anchor: checked by DchCtl.anchorOK before any use, never shown
        /// source "command": dch's define_command gave it (README "define_command").
        package var command: Bool
        package var url: String?              // display form (cleaned, capped): shown, never opened
        package var rawURL: String?           // as dch sent it (capped), for a later http/https-checked Open
        package var status: String?
        package var index: Int
        /// dch's card: "\u{00B7} your define_command" on a command definition.
        package var mark: String? { command ? XrayRefStream.commandMark : nil }
    }

    package struct Mention: Equatable {
        package var session: String
        package var chapter: String?          // null for another session's line (README "Scope")
        package var at: Date?
        package var line: String
        package var offset: Int?
        package var index: Int
        /// #1528 (dch 1.100.0, README "--ref"): the turn's pN (nil when dch does not know it), who said it ("user",
        /// "assistant", "tool"; nil before dch 1.97) and its tool, and the sentence split at the ref; all nil from an older dch.
        package var turn: Int? = nil
        package var who: String? = nil
        package var tool: String? = nil
        package var sentence: Sentence? = nil
        /// #1589 (dch 1.104.0, README v1.104.0:1694): the session's own id (stable across renames; nil: none or an older
        /// dch), and on a line of another session of this project its turn's title and that session's last activity.
        /// `recall`: such a line (dch sent turn_title or last_active, even null); never from an older dch or another project.
        package var sessionID: String? = nil
        package var turnTitle: String? = nil
        package var lastActive: Date? = nil
        package var recall = false
        /// #1760: the snippet (the sentence, else the line) as Markdown runs, parsed once here; `fold` their text
        /// lowercased for the card's filter.
        package var rich: [XrayRich.Run] = []
        package var fold = ""
    }

    /// #1528: the sentence around the ref, each part cleaned on its own; `hit` "" when dch's span did not hold (the plain
    /// sentence is all in `before`).
    package struct Sentence: Equatable {
        package var before: String
        package var hit: String
        package var after: String
    }

    /// dch's sentence is at most 400 bytes (README "--ref"); a longer one is not dch's and is shown plain, cut.
    package static let sentenceCap = 400

    /// #1528 (review-clean-then-parse): the RAW sentence sliced at the span's UTF-8 byte offsets first, then each part
    /// cleaned. A span that is not two ints with 0 <= start <= end <= the byte count, both on scalar boundaries, or a
    /// sentence over the cap, keeps the plain sentence with no highlight.
    package static func sentence(_ outside: String, span: Any?) -> Sentence {
        var raw = outside
        raw.makeContiguousUTF8()   // a bridged string's indices: native UTF-8 ones, so samePosition is exact
        let u = raw.utf8
        let v = raw.unicodeScalars   // sliced as scalars: String's own subscript would round to a Character
        func show(_ s: String.UnicodeScalarView.SubSequence) -> String { OutsideText.shown(String(s), max: sentenceCap) }
        if u.count <= sentenceCap, let p = span as? [Any], p.count == 2, let a = p.first as? Int, let b = p.last as? Int,
           0 <= a, a <= b, b <= u.count,   // checked before offsetBy: a bad span never moves an index past the end
           let i = u.index(u.startIndex, offsetBy: a).samePosition(in: v),
           let j = u.index(u.startIndex, offsetBy: b).samePosition(in: v) {
            return Sentence(before: show(v[..<i]), hit: show(v[i..<j]), after: show(v[j...]))
        }
        return Sentence(before: show(v.prefix(sentenceCap * 4)), hit: "", after: "")
    }

    package struct Tally: Equatable {
        package var session: String
        package var count: Int
        package var mentionsDropped: Int
    }

    package struct Resolved: Equatable {
        package var kind: String
        package var state: String
        package var title: String
        package var subtitle: String
        package var lines: [String]
    }

    package struct Counts: Equatable {
        package var session: Int
        package var project: Int
        package var projectSessions: Int
        package var all: Int?
        package var allSessions: Int?
    }

    package var first: First?
    package var definitions: [Definition] = []
    package var mentions: [Mention] = []
    package var tallies: [Tally] = []
    package var resolved: Resolved?
    /// done's counts, else the last progress line's (counts so far).
    package var counts: Counts?
    /// A done line came (within the byte cap). None: cancelled (SIGTERM, a closed pipe, the cap), never complete.
    package var done = false
    package var donePartial = false
    package var why: String?
    package var defineWarn: String?

    /// No done line, or done said partial: every count is a lower bound and the definitions are "found so far".
    package var partial: Bool { !done || donePartial }

    /// Caps: dch's 4 MiB output cap plus room; a passage 600 scalars, a mention line 200, resolved 14 lines x 200.
    package static let maxBytes = 4 * 1024 * 1024 + 64 * 1024
    package static let passageCap = 600
    package static let lineCap = 200
    package static let resolvedLines = 14
    package static let wordCap = 32
    package static let urlCap = 2048

    /// Bytes in; a line that is not a schema-1 object or names no known kind is skipped. Past maxBytes nothing more is
    /// read and the stream counts as cancelled (dch keeps room for done under its own 4 MiB, so more is not dch's).
    package static func parse(_ data: Data) -> XrayRefStream {
        var s = XrayRefStream()
        func text(_ v: Any?, _ max: Int) -> String? {
            // raw prefix first so a huge string is not walked whole
            (v as? String).map { OutsideText.shown(String($0.unicodeScalars.prefix(max * 4)), max: max) }
        }
        func int(_ v: Any?) -> Int? { (v as? Int).map { min(max(0, $0), Int(Int32.max)) } }   // bounded: no overflow later
        func date(_ v: Any?) -> Date? { (v as? Double).flatMap { (0...1e10).contains($0) ? Date(timeIntervalSince1970: $0) : nil } }
        func counts(_ v: Any?) -> Counts? {
            guard let c = v as? [String: Any] else { return nil }
            return Counts(session: int(c["session"]) ?? 0, project: int(c["project"]) ?? 0,
                          projectSessions: int(c["project_sessions"]) ?? 0, all: int(c["all"]), allSessions: int(c["all_sessions"]))
        }
        for line in data.prefix(maxBytes).split(separator: 0x0a) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], o["schema"] as? Int == 1 else { continue }
            if let f = o["first"] as? [String: Any] {
                s.first = First(session: text(f["session"], 64) ?? "", key: text(f["key"], XrayRefs.maxRefBytes) ?? "",
                                shape: text(f["shape"], wordCap) ?? "", text: text(f["text"], XrayRefs.maxRefBytes) ?? "",
                                elapsed: int(f["elapsed_ms"]))
            } else if let d = o["definition"] as? [String: Any] {
                let passage = (d["passage"] as? String).map {
                    String(XrayMemory.cleanBody(String($0.unicodeScalars.prefix(passageCap * 4))).text.unicodeScalars.prefix(passageCap))
                } ?? ""
                s.definitions.append(Definition(session: text(d["session"], 64) ?? "", at: date(d["at"]),
                                                title: text(d["title"], XrayRefs.titleCap) ?? "", passage: passage,
                                                rule: text(d["rule"], wordCap) ?? "", chapter: (d["chapter"] as? String).map { String($0.prefix(128)) },
                                                command: d["source"] as? String == "command", url: text(d["url"], lineCap),
                                                rawURL: (d["url"] as? String).map { String($0.prefix(urlCap)) },
                                                status: text(d["status"], wordCap), index: s.definitions.count))
            } else if let m = o["mention"] as? [String: Any] {
                s.mentions.append(Mention(session: text(m["session"], 64) ?? "", chapter: (m["chapter"] as? String).map { String($0.prefix(128)) },
                                          at: date(m["at"]), line: text(m["line"], lineCap) ?? "", offset: int(m["offset"]),
                                          index: s.mentions.count,
                                          turn: (m["turn"] as? Int).flatMap { (1...Int(Int32.max)).contains($0) ? $0 : nil },
                                          who: text(m["who"], wordCap), tool: text(m["tool"], wordCap),
                                          sentence: (m["sentence"] as? String).map { sentence($0, span: m["span"]) },
                                          sessionID: text(m["session_id"], 64), turnTitle: text(m["turn_title"], XrayRefs.titleCap),
                                          lastActive: date(m["last_active"]), recall: m["turn_title"] != nil || m["last_active"] != nil))
                if var last = s.mentions.popLast() {   // #1760: parsed once, from the parts cleaned above (cleaned again after)
                    last.rich = last.sentence.map { XrayRich.runs(before: $0.before, hit: $0.hit, after: $0.after, max: sentenceCap) }
                        ?? XrayRich.runs(last.line, max: lineCap)
                    last.fold = XrayRich.fold(last.rich)
                    s.mentions.append(last)
                }
            } else if let t = o["tally"] as? [String: Any] {
                s.tallies.append(Tally(session: text(t["session"], 64) ?? "", count: int(t["count"]) ?? 0,
                                       mentionsDropped: int(t["mentions_dropped"]) ?? 0))
            } else if let p = o["progress"] as? [String: Any] {
                if !s.done, let c = counts(p["counts"]) { s.counts = c }
            } else if let r = o["resolved"] as? [String: Any] {
                s.resolved = Resolved(kind: text(r["kind"], wordCap) ?? "", state: text(r["state"], wordCap) ?? "",
                                      title: text(r["title"], lineCap) ?? "", subtitle: text(r["subtitle"], lineCap) ?? "",
                                      lines: ((r["lines"] as? [Any]) ?? []).prefix(resolvedLines).compactMap { text($0, lineCap) })
            } else if o["done"] as? Bool == true {
                s.done = true
                s.donePartial = o["partial"] as? Bool == true
                s.why = text(o["why"], wordCap)
                s.defineWarn = text(o["define_warn"], lineCap)
                if let c = counts(o["counts"]) { s.counts = c }
            }
        }
        if data.count > maxBytes { s.done = false }   // a done past the cap was never read; one before it is not dch's last
        return s
    }
}

extension XrayRefStream {
    /// #2757: dch's card mark for a define_command definition (was XrayRefContext.commandMark, which forwards).
    package static let commandMark = "your define_command"

    /// #2757: the ref read's answers in words, the card's and both ctl ports' (was XrayPanelModel's, which forwards).
    package enum Texts {
        package static let noCorpus = "No X-ray history for this session"
        package static let notARef = "dch did not read this as a ref"
        package static let tooLong = "Too long to look up here"
        package static let failed = "The ref read failed"
        /// #1568: a remote --xray's exit 6 (dch README v1.99.0:1267-1269: the host's hello lacks the `xray` token).
        package static let noXray = "The host's dch has no X-ray: needs dch serve 1.55.0+"
    }
}
