import Foundation
@testable import ProsperEngineKernel
import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2553: the Memory and Tasks first fill's decode (xray.decode.memory p95 565 ms, xray.decode.tasks p95 166 ms) spent
/// its time cleaning text: OutsideText.shown took four Unicode property lookups, two appends and a Character count per
/// scalar of every body, title and note. The cut is proved by the cost seam (OutsideText.Work), never by a clock:
/// printable ASCII takes no lookup, an all-ASCII string is not walked, a body is walked once, a cap that fits by bytes
/// counts no Characters. The text is the same as before: every row compares bytes with the old rule, kept here verbatim.
final class XrayDecodeCostTests: XCTestCase {

    // MARK: the old rule, verbatim (OutsideText.swift and XrayMemory.swift at 0d64887b)

    static func oldShown(_ outside: String, max: Int = 160) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: outside.unicodeScalars.lazy.filter { !OutsideText.isUnseen($0) })
        let s = OutsideText.capMarks(String(view))
        return s.count <= max ? s : String(s.prefix(Swift.max(0, max - 1))) + "…"
    }

    static func oldCleanBody(_ raw: String) -> (text: String, cut: Bool) {
        let text = raw.components(separatedBy: "\n").map { oldShown($0, max: Int.max) }.joined(separator: "\n")
        guard text.utf8.count > XrayMemory.maxBody else { return (text, false) }
        var out = "", bytes = 0
        for c in text {
            bytes += c.utf8.count
            if bytes > XrayMemory.maxBody { break }
            out.append(c)
        }
        return (out, true)
    }

    /// Byte equality: String's == is canonical equivalence (a precomposed é equals e + U+0301), so compare UTF-8.
    func same(_ a: String, _ b: String, _ what: @autoclosure () -> String, line: UInt = #line) {
        XCTAssertEqual(Array(a.utf8), Array(b.utf8), what(), line: line)
    }

    /// Scalars the new walk sends to the property tables: all but printable ASCII (and "\n" in a body).
    static func others(_ s: String, newlines: Bool) -> Int {
        s.unicodeScalars.filter { !(($0.value >= 0x20 && $0.value < 0x7F) || (newlines && $0.value == 0x0A)) }.count
    }

    // MARK: fixtures (fakes: a session's memory directory and task list as dch prints them)

    /// One line of a memory file: plain Markdown mostly, now and then a line of non-ASCII prose, a tab or a CR.
    static func bodyLine(_ i: Int, _ k: Int) -> String {
        switch (i &* 31 &+ k) % 23 {
        case 0: return "- Prefer the staging API — “never” the prod one → see café notes"
        case 5: return "  * keep\treplies short, one sentence each\r"
        case 11: return "Naïve rows: e\u{0301}\u{0302}\u{0303}\u{0304} and a 🇺🇸 flag, a 👍🏽 and a zero\u{200B}width"
        case 17: return ""
        default: return "Line \(k) of note \(i): run the tests first, keep the diff small, then ask for a review of the change."
        }
    }

    /// A body of about `bytes` bytes, with front matter as Claude's memory files have it.
    static func body(_ i: Int, bytes: Int) -> String {
        var lines = ["---", "name: note-\(i)", "description: what note \(i) is about", "metadata:", "  type: feedback", "---", ""]
        var n = lines.reduce(0) { $0 + $1.utf8.count + 1 }, k = 0
        while n < bytes {
            let l = bodyLine(i, k)
            lines.append(l)
            n += l.utf8.count + 1
            k += 1
        }
        return lines.joined(separator: "\n")
    }

    /// `count` memory rows, bodies from 1 KB to 15 KB (dch's cap is 16 KB): about 1.6 MB of NDJSON for 200.
    static func memoryRows(_ count: Int = 200) -> [[String: Any]] {
        (0..<count).map { (i: Int) -> [String: Any] in
            var m: [String: Any] = [:]
            m["id"] = "note-\(i)"
            m["title"] = i % 9 == 0 ? "Café rules № \(i)" : "Uses the staging API \(i)"
            m["note"] = i % 4 == 0 ? NSNull() as Any : "said in chapter \(i % 40)" as Any
            m["kind"] = ["user", "feedback", "project", "reference"][i % 4]
            m["scope"] = i % 3 == 0 ? "user" : "project"
            m["updated"] = "2026-11-\(10 + i % 18)T09:\(10 + i % 49):00Z"
            m["path"] = "/Users/example/.claude/projects/api/memory/note-\(i).md"
            m["session"] = i % 10 == 0 ? "wrote" as Any : i % 10 == 1 ? "loaded" as Any : NSNull() as Any
            m["chapter"] = NSNull()
            m["body"] = body(i, bytes: 1024 + (i &* 7919 % 15) * 1024)
            if i % 50 == 49 { m["cut"] = true }
            return ["memory": m]
        }
    }

    /// `count` task rows with multi-KB descriptions.
    static func taskRows(_ count: Int = 300) -> [[String: Any]] {
        (0..<count).map { (i: Int) -> [String: Any] in
            var t: [String: Any] = [:]
            t["id"] = "\(i + 1)"
            t["title"] = i % 7 == 0 ? "Ship the café flag — step \(i)" : "Make the decode cheap, step \(i)"
            t["status"] = ["active", "pending", "done", "done", "dropped"][i % 5]
            t["label"] = "in_progress"
            t["note"] = "from chapter \(i % 30)"
            t["description"] = body(i, bytes: 512 + (i &* 104_729 % 8) * 512)
            t["created"] = "2026-11-12T08:00:00Z"
            t["updated"] = "2026-11-\(10 + i % 18)T09:00:00.250Z"
            t["chapter"] = "f5:\(i)"
            t["blocked_by"] = i % 3 == 0 ? ["\(i)"] : [String]()
            t["url"] = "https://example.com/issues/\(i)"
            t["group"] = "Group \(i % 4)"
            return ["task": t]
        }
    }

    static func ndjson(_ header: String, _ rows: [[String: Any]]) -> Data {
        var out = Data(header.utf8)
        for r in rows {
            out.append(0x0A)
            out.append(try! JSONSerialization.data(withJSONObject: r))
        }
        out.append(contentsOf: Array("\n{\"done\":true,\"count\":\(rows.count),\"dropped\":0}\n".utf8))
        return out
    }

    static let memoryHeader = #"{"schema":1,"block":"memory","source":"claude","title":null,"partial":false}"#
    static let tasksHeader = #"{"schema":1,"block":"tasks","source":"claude","title":null,"partial":false}"#

    /// Strings that reach every branch of the old rule: controls, CR LF, bidi, zero width, blank braille, marks past the
    /// cap (also split by a dropped scalar or a line break), flags, emoji with modifiers, private use, unassigned, DEL.
    static let tricky: [String] = [
        "", " ", "~", "plain words", "a\r\nb", "\r\n\r\n", "\n", "\n\n x \n", "tab\there", "\u{7F}del", "\u{85}next line",
        "\u{202E}bidi\u{202C}", "nb\u{00A0}sp", "z\u{200D}w\u{200B}j", "blank\u{2800}braille", "line\u{2028}para\u{2029}end",
        "e\u{0301}\u{0302}\u{0303}\u{0304}\u{0305}", "e\u{0301}\u{200B}\u{0302}\u{0303}\u{0304}", "e\u{0301}\u{0302}\n\u{0303}\u{0304}",
        "e\u{0301}\u{0302}\u{0303}\r\n\u{0304}", "\u{0301}\u{0302}\u{0303}\u{0304}lead", "\u{20DD}\u{20DD}\u{20DD}\u{20DD}enclosing",
        "🇺🇸🇧🇬", "👍🏽 ok", "❤\u{FE0F}", "\u{E000}private", "\u{0378}unassigned", "ㅤ\u{3164}filler", "中文字符 and ASCII",
        "Café — “quoted” → done", String(repeating: "é", count: 70), String(repeating: "a", count: 200),
        String(repeating: "👍🏽", count: 50), "a\u{1}b\u{1F}c", "\u{FEFF}bom",
    ]

    static let maxes = [-1, 0, 1, 3, 32, 40, 120, 160, 300, 2048, Int.max]

    /// A deterministic mix of every kind of scalar above, for the fuzz rows.
    static func fuzz(_ n: Int) -> [String] {
        let pool: [Unicode.Scalar] = ["a", "Z", " ", "~", "\n", "\r", "\t", "\u{7F}", "\u{85}", "\u{A0}", "\u{301}", "\u{302}",
                                      "\u{20DD}", "\u{200B}", "\u{200D}", "\u{202E}", "\u{2028}", "\u{2800}", "\u{3164}", "\u{FE0F}",
                                      "\u{E000}", "\u{378}", "é", "中", "\u{1F1FA}", "\u{1F1F8}", "\u{1F44D}", "\u{1F3FD}", "—"]
        var seed: UInt64 = 2553
        func next() -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33)
        }
        return (0..<n).map { _ in
            var v = String.UnicodeScalarView()
            for _ in 0..<(next() % 40) { v.append(pool[next() % pool.count]) }
            return String(v)
        }
    }

    // MARK: rows

    /// The text is the same as the old rule's, byte for byte, for every tricky and fuzzed string, every cap.
    /// Red under every mutant that keeps an unseen scalar, drops a kept one or counts marks across a line break.
    func testShownAndCleanBodyMatchTheOldRuleByteForByte() {
        for s in Self.tricky + Self.fuzz(3000) {
            for m in Self.maxes { same(OutsideText.shown(s, max: m), Self.oldShown(s, max: m), "shown \(s.unicodeScalars.map(\.value)) max \(m)") }
            let new = XrayMemory.cleanBody(s), old = Self.oldCleanBody(s)
            same(new.text, old.text, "cleanBody \(s.unicodeScalars.map(\.value))")
            XCTAssertEqual(new.cut, old.cut)
        }
        // the 16 KB cut, a grapheme on the edge and a CR LF on it too
        for tail in ["\u{1F1FA}\u{1F1F8}z", "e\u{0301}\u{0302}\u{0303}z", "\r\nz", "\u{202E}zz"] {
            for pad in [XrayMemory.maxBody - 4, XrayMemory.maxBody - 1, XrayMemory.maxBody] {
                let s = String(repeating: "a", count: pad) + tail
                let new = XrayMemory.cleanBody(s), old = Self.oldCleanBody(s)
                same(new.text, old.text, "cut at \(pad)")
                XCTAssertEqual(new.cut, old.cut)
            }
        }
    }

    /// Printable ASCII is returned as it is: no walk, no lookup, no Character count. Red when the all-ASCII shortcut goes
    /// (passes 1) or the byte-fit cap goes (counts 1).
    func testPrintableASCIIIsNotWalked() {
        var w = OutsideText.Work()
        let line = String(repeating: "Run the tests first. ", count: 50)
        let shownLine = OutsideText.shown(line, max: 2048, work: &w)
        XCTAssertTrue(shownLine == line)
        XCTAssertEqual(w, OutsideText.Work())
        let body = Array(repeating: line, count: 10).joined(separator: "\n")   // 10.5 KB: under cleanBody's 16 KB cap
        let cleaned = XrayMemory.cleanBody(body, work: &w)
        XCTAssertTrue(cleaned.text == body)
        XCTAssertEqual(w, OutsideText.Work(), "a body's line breaks are kept by the shortcut too")
    }

    /// A body with some non-ASCII is walked once (not once per line) and only those scalars take a lookup. Red when the
    /// per-scalar ASCII path goes (lookups = every scalar) or "\n" leaves it (lookups count the breaks, and the breaks go).
    func testOnlyTheOtherScalarsOfABodyTakeALookupInOneWalk() {
        let body = (0..<300).map { Self.bodyLine(7, $0) }.joined(separator: "\n")
        var w = OutsideText.Work()
        let r = XrayMemory.cleanBody(body, work: &w)
        same(r.text, Self.oldCleanBody(body).text, "the same text")
        XCTAssertGreaterThan(body.unicodeScalars.count, 20_000)
        XCTAssertEqual(w, OutsideText.Work(lookups: Self.others(body, newlines: true), passes: 1, counts: 0))
        XCTAssertLessThan(w.lookups * 20, body.unicodeScalars.count, "a small share of the scalars")
    }

    /// A cap is checked on the UTF-8 length first: a Character count only when the bytes do not fit. Red when the byte
    /// check goes (a count for every string).
    func testACapThatFitsByBytesCountsNoCharacters() {
        var w = OutsideText.Work()
        _ = OutsideText.shown("Café — ok", max: 40, work: &w)
        XCTAssertEqual(w.counts, 0)
        let accents = String(repeating: "é", count: 70)   // 140 bytes, 70 Characters
        let fits = OutsideText.shown(accents, max: 120, work: &w)
        XCTAssertTrue(fits == accents, "fits by Characters")
        XCTAssertEqual(w.counts, 1)
        let cut = OutsideText.shown(accents, max: 40, work: &w)
        XCTAssertEqual(cut.count, 40, "cut with its ellipsis")
        XCTAssertEqual(w.counts, 2)
    }

    /// The realistic memory answer (200 rows, 1-15 KB bodies): every row's text is the old rule's, and the parse's
    /// lookups are exactly the non-ASCII scalars of its fields, each body walked once at most and no Character counted:
    /// per-scalar table work is gone from the ASCII bulk.
    func testRealisticMemoryAnswerCostsOnlyItsNonASCIIScalars() throws {
        let rows = Self.memoryRows()
        let data = Self.ndjson(Self.memoryHeader, rows)
        XCTAssertGreaterThan(data.count, 1_000_000)
        var w = OutsideText.Work()
        let m = XrayMemory.parse(data, work: &w)
        XCTAssertEqual(m.items.count, rows.count)
        XCTAssertFalse(m.partial)
        var lookups = 0, passes = 0
        for (row, item) in zip(rows, m.items) {
            let r = try XCTUnwrap(row["memory"] as? [String: Any])
            let got: [(String, Int, String?)] = [("id", 64, item.id), ("title", 120, item.title), ("note", 120, item.note),
                                                 ("kind", 40, item.kindWord), ("scope", 40, item.scopeWord),
                                                 ("session", 40, item.sessionWord)]
            for (k, max, value) in got {
                guard let s = r[k] as? String else { XCTAssertTrue(value == nil, "\(k) null"); continue }
                let o = Self.others(s, newlines: false)
                (lookups, passes) = (lookups + o, passes + (o > 0 ? 1 : 0))
                same(value ?? "", Self.oldShown(s, max: max), "\(k) of \(item.id)")
            }
            let b = try XCTUnwrap(r["body"] as? String)
            let o = Self.others(b, newlines: true)
            (lookups, passes) = (lookups + o, passes + (o > 0 ? 1 : 0))
            let old = Self.oldCleanBody(b)
            same(item.body ?? "", old.text, "body of \(item.id)")
            XCTAssertEqual(item.cut, (r["cut"] as? Bool ?? false) || old.cut)
        }
        XCTAssertEqual(w, OutsideText.Work(lookups: lookups, passes: passes, counts: 0))
        XCTAssertLessThan(w.lookups * 20, data.count, "a small share of the answer's bytes")
    }

    /// The same for a realistic tasks answer (300 rows with descriptions), through XrayTasks.Cache's work.
    func testRealisticTasksAnswerCostsOnlyItsNonASCIIScalars() throws {
        let rows = Self.taskRows()
        let data = Self.ndjson(Self.tasksHeader, rows)
        var cache = XrayTasks.Cache()
        let t = XrayTasks.parse(data.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }, reusing: &cache)
        XCTAssertEqual(t.tasks.count, rows.count)
        XCTAssertTrue(XrayTasks.parse(data) == t, "the same parse without the cache")
        var lookups = 0, passes = 0
        for (row, task) in zip(rows, t.tasks) {
            let r = try XCTUnwrap(row["task"] as? [String: Any])
            for k in ["label", "id", "title", "note", "url", "group"] {
                let s = try XCTUnwrap(r[k] as? String), o = Self.others(s, newlines: false)
                (lookups, passes) = (lookups + o, passes + (o > 0 ? 1 : 0))
            }
            for b in r["blocked_by"] as? [String] ?? [] { lookups += Self.others(b, newlines: false) }
            let d = try XCTUnwrap(r["description"] as? String)
            let o = Self.others(d, newlines: true)
            (lookups, passes) = (lookups + o, passes + (o > 0 ? 1 : 0))
            let title = try XCTUnwrap(r["title"] as? String)
            same(task.title, Self.oldShown(title, max: XrayTasks.titleMax), "title of \(task.id)")
            same(task.description ?? "", Self.oldCleanBody(d).text, "description of \(task.id)")
        }
        XCTAssertEqual(cache.work, OutsideText.Work(lookups: lookups, passes: passes, counts: 0))
    }
}
