import Foundation
import ProsperDCH
import ProsperEngineKernel

/// X-ray's version gate: the tabs read `dch --xray <n> --tasks --json`, which dch 1.78.0 added.
enum XrayTabs {
    static let minimumDch = [1, 78, 0]

    /// The one compare the tree uses (DchCommand.gate); no master is consulted, the host's answer decides for a remote.
    static func gate(_ dch: DchCommand.Binary?) -> DchCommand.Gate {
        DchCommand.gate(dch, masters: [], minimum: minimumDch)
    }

    /// #2496 (Q2): with a dch shim X-ray is its optional `xray` verb: the shim's path when `info` lists it, else nil: the
    /// panel, its bands, keys, recap and ref cards are off and no process runs (never dch, never the shim). The forms'
    /// version gates stay the bundled dch's (`probed`). No shim: XrayTabs.gate, as before.
    /// #2642 2c: moved here from XrayPanels (an AppKit file), which forwards.
    static func gate(_ probed: DchCommand.Binary?, shim: DchShimBackend?) -> String? {
        if let shim { return shim.offers("xray") ? shim.path : nil }
        if case .ok(let path) = XrayTabs.gate(probed) { return path }
        return nil
    }
}

/// One session's task list as dch prints it (NDJSON: a header, task rows, a done line). Every string is outside data.
struct XrayTasks: Equatable {
    enum Status: String, Equatable { case active, pending, done, dropped }

    struct Task: Equatable {
        var id: String
        var title: String
        var status: Status
        /// The source's own word (in_progress, PARKED ...), kept when the status was one Prosper does not know.
        var label: String
        var active: String?
        var note: String?
        /// #2129 (dch 1.211.0): the whole description (cleaned, newlines kept, 16 KB); nil: null or no key (older dch).
        var description: String?
        /// dch cut the description (its text ends with an ellipsis), or the 16 KB cap here did.
        var descriptionCut = false
        var created: Date?
        var updated: Date?
        var chapter: String?          // an anchor: checked by DchCtl.anchorOK before any use, never shown
        var createdChapter: String?
        var blockedBy: [String]
        var url: String?              // display form (cleaned, capped): shown, never opened
        /// #1351 (QA R1349-i1): the url as dch sent it, the one Open checks (http/https only) and opens.
        var rawURL: String?
        var group: String?
        /// #2024 (dch 1.189.0): an OPEN question's suggested answers (at most 8) and recommendation, shown (60 visible
        /// characters on a chip, the whole in the field); the asker is a session name, compared only, never shown or run.
        var options: [String] = []
        var recommended: String? = nil
        var asker: String? = nil
    }

    struct Group: Equatable {
        var title: String
        var tasks: [Task]
    }

    /// #1351 (QA R1349-i2): the header's schema; the panel has a Tasks tab only for 1. nil: no header.
    var schema: Int?
    var source: String?
    var sessionTitle: String?
    /// The header's partial flag, or no done line (the output was cut).
    var partial: Bool
    var headerWarn: String?
    var doneWarn: String?
    /// dch's own dropped count from the done line.
    var droppedCount: Int
    /// #2183 (dch #783, README "Complete or not"): the whole list as dch knows it, an empty one included: the header's
    /// partial false and a done line. The done line's dropped (lines dch skipped, rows past its cap) and its warn (a
    /// command's 5 s or 32 MB stop) are stable per run and never make a list not final. A header with no "partial" key
    /// (an older dch) reads false, as before: final.
    var final: Bool { !partial }
    /// #2268 (dch 1.243.0): dch's warn that the session's tasks_command failed (its exit, a signal, the 5 s wall, a cap,
    /// no valid row), on the header (no command row: dch's built-in list or none) or the done line (the command's rows,
    /// cut short); nil: none. dch exits 0 then, so this warn is the only sign the list is not the command's.
    var commandWarn: String? { [headerWarn, doneWarn].lazy.compactMap { $0 }.first { $0.hasPrefix("tasks_command:") } }
    /// Lines left out here: over 64 KB, past 50000 rows, or not valid JSON for any line kind.
    var skippedLines: Int
    var tasks: [Task]
    /// #2024: the --questions header's "answer":true (an answer_command is set where the read ran); absent: false.
    var answerable = false

    static let maxLine = 64 * 1024
    static let maxRows = 50_000

    /// Count = open tasks, active + pending (dch's own rule).
    var open: Int { tasks.filter { $0.status == .active || $0.status == .pending }.count }

    /// In progress, Pending, Done (newest first), Dropped only when any.
    var groups: [Group] {
        func of(_ s: Status) -> [Task] { tasks.filter { $0.status == s } }
        let done = of(.done).enumerated().sorted { a, b in
            switch (a.element.updated ?? a.element.created, b.element.updated ?? b.element.created) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
        var out = [Group(title: "In progress", tasks: of(.active)), Group(title: "Pending", tasks: of(.pending)),
                   Group(title: "Done", tasks: done)]
        if !of(.dropped).isEmpty { out.append(Group(title: "Dropped", tasks: of(.dropped))) }
        return out
    }

    /// #1974: a questions list (dch --questions): Open (active and pending) first, then Answered (done, newest first),
    /// Dropped only when any.
    var questionGroups: [Group] {
        let g = groups   // always In progress, Pending, Done, then Dropped when any
        return [Group(title: "Open", tasks: g[0].tasks + g[1].tasks), Group(title: "Answered", tasks: g[2].tasks)] + g.dropFirst(3)
    }

    // MARK: wire

    private struct Header: Decodable {
        let schema: Int
        let source: String?
        let title: String?
        let partial: Bool?
        let warn: String?
        let answer: Bool?   // #2024
    }

    private struct Row: Decodable {
        struct T: Decodable {
            let id: String?
            let title: String?
            let status: String?
            let label: String?
            let active: String?
            let note: String?
            let description: String?   // #2129
            let cut: Bool?
            let created: String?
            let updated: String?
            let chapter: String?
            let created_chapter: String?
            let blocked_by: [String]?
            let url: String?
            let group: String?
            let options: [String]?   // #2024 (dch 1.189.0, OPEN rows only)
            let recommended: String?
            let asker: String?
        }
        // #1974: a questions read's rows say "question" where a tasks read's say "task" (the same fields)
        let task: T?
        let question: T?
    }

    private struct DoneLine: Decodable {
        let done: Bool
        let count: Int?
        let dropped: Int?
        let warn: String?
    }

    // Built once and shared: parse runs per poll and a row has two dates. A Sendable value, not an
    // ISO8601DateFormatter (not documented thread-safe; Tasks and Questions now parse at once, off main). "+02:00" needs .colon.
    private static let plainISO = Date.ISO8601FormatStyle(timeZoneSeparator: .colon)
    static let fractionalISO = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: true)

    static func date(_ s: String?) -> Date? {   // a non-ISO value reads as null
        guard let s else { return nil }
        // #1787: both styles stay: a '.' routes to the fractional style, the one that formats and accepts the fraction on
        // every Foundation. The plain style also parses one on the current Foundation; macOS 15 is unverified.
        return try? (s.contains(".") ? fractionalISO : plainISO).parse(s)
    }

    /// #1787: a follow's parsed rows by their line bytes, from its last parse (rows no longer sent drop out), so a build
    /// decodes and dates only the rows that changed. `parses`: rows decoded so far (each one task's date parse).
    struct Cache {
        var rows: [Data: Task] = [:]
        var parses = 0
        /// #2553: the rows' cleaning cost so far (OutsideText.Work), for the rows that prove the cut.
        var work = OutsideText.Work()
    }

    /// #2296: a question's title shows whole in the answer box (rows draw one line and cut it themselves).
    static let titleMax = 500

    private static func task(_ t: Row.T, _ w: inout OutsideText.Work) -> Task {
        func shown(_ s: String, _ max: Int) -> String { OutsideText.shown(s, max: max, work: &w) }   // #2553: its cost counted
        let label = shown(t.label ?? "", 40)
        // a blank description (spaces, newlines only) is none: the card shows the note
        let desc = t.description.map { XrayMemory.cleanBody($0, work: &w) }.flatMap { $0.text.allSatisfy(\.isWhitespace) ? nil : $0 }
        return Task(id: shown(t.id ?? "", 32), title: shown(t.title ?? "", titleMax),
                    status: Status(rawValue: t.status ?? "") ?? .pending, label: label,
                    active: t.active.map { shown($0, 120) }, note: t.note.map { shown($0, 120) },
                    description: desc?.text, descriptionCut: (t.cut ?? false) || (desc?.cut ?? false),
                    created: date(t.created), updated: date(t.updated), chapter: t.chapter, createdChapter: t.created_chapter,
                    blockedBy: (t.blocked_by ?? []).map { shown($0, 32) },
                    url: t.url.map { shown($0, 2048) }, rawURL: t.url, group: t.group.map { shown($0, 120) },
                    // #2024: dch cuts each at 300 bytes; the same cap here (an older or other source may not)
                    options: (t.options ?? []).prefix(8).map { shown($0, 300) }.filter { !$0.isEmpty },
                    recommended: t.recommended.map { shown($0, 300) }.flatMap { $0.isEmpty ? nil : $0 },
                    asker: t.asker.flatMap { $0.utf8.count <= 64 ? $0 : nil })
    }

    /// The parse: bytes in, never throws; a bad line is counted and skipped.
    static func parse(_ data: Data) -> XrayTasks {
        var cache = Cache()
        return parse(data.split(separator: 0x0A, omittingEmptySubsequences: true), reusing: &cache)
    }

    /// #1787: the same parse over the lines in hand; a row line byte-equal to one in `cache` is not decoded again.
    static func parse(_ lines: [Data], reusing cache: inout Cache) -> XrayTasks {
        var kept: [Data: Task] = [:]
        defer { cache.rows = kept }
        var r = XrayTasks(schema: nil, source: nil, sessionTitle: nil, partial: true, headerWarn: nil, doneWarn: nil, droppedCount: 0,
                          skippedLines: 0, tasks: [])
        var sawDone = false, headerPartial = false, rows = 0
        let dec = JSONDecoder()
        func add(_ row: Row.T, _ line: Data) {
            rows += 1
            if rows > maxRows { r.skippedLines += 1 } else {
                let t = task(row, &cache.work)
                cache.parses &+= 1   // a counter only: wrapping is harmless
                r.tasks.append(t); kept[line] = t
            }
        }
        for line in lines where !line.isEmpty {
            if line.count > maxLine { r.skippedLines += 1; continue }
            if let t = kept[line] ?? cache.rows[line] {
                rows += 1
                if rows > maxRows { r.skippedLines += 1 } else { r.tasks.append(t); kept[line] = t }
            } else if let row = try? dec.decode(Row.self, from: line), let t = row.task ?? row.question {
                add(t, line)
            } else if let d = try? dec.decode(DoneLine.self, from: line), d.done {
                sawDone = true
                r.droppedCount = max(0, d.dropped ?? 0)
                r.doneWarn = d.warn.map { OutsideText.shown($0, max: 160) }
            } else if let h = try? dec.decode(Header.self, from: line) {
                r.schema = h.schema
                r.source = h.source.map { OutsideText.shown($0, max: 40) }
                r.sessionTitle = h.title.map { OutsideText.shown($0, max: 120) }
                headerPartial = h.partial ?? false
                r.headerWarn = h.warn.map { OutsideText.shown($0, max: 160) }
                r.answerable = h.answer == true
            } else if let t = try? dec.decode(Row.T.self, from: line), t.id != nil {
                add(t, line)   // #1974: a bare row (no "task" or "question" around it), known by its id
            } else { r.skippedLines += 1 }
        }
        r.partial = headerPartial || !sawDone
        return r
    }
}

/// #1815: one line of the Tasks list as drawn: a group's header ("Pending 30") or one of its tasks, under an id unique in
/// the whole list (XrayPanelModel.taskLines).
struct XrayTaskLine: Identifiable, Equatable {
    let id: String
    let header: String?
    let task: XrayTasks.Task?
    /// #2232: a header drawn as a disclosure: true expanded, false collapsed; nil a plain header or a row.
    var fold: Bool? = nil
    /// #2240: a disclosure header's group title (its click's XrayFold); nil otherwise.
    var group: String? = nil
}

/// #2240: a list group that folds behind its header (#2232's Answered, generalised): its tab's list and its title.
struct XrayFold: Hashable {
    let tab: XrayTab
    let title: String
    init(_ tab: XrayTab, _ title: String) { (self.tab, self.title) = (tab, title) }

    /// The groups that fold, open by default or not (operator 2026-11-30: "make pending and done collapsed by default,
    /// only inprogress to be expanded by default": Dropped too; #2232: Answered collapsed). Kept for the drawer's run, never in defaults.
    static let groups: [XrayFold: Bool] = [XrayFold(.questions, "Answered"): false, XrayFold(.tasks, "In progress"): true,
                                           XrayFold(.tasks, "Pending"): false, XrayFold(.tasks, "Done"): false,
                                           XrayFold(.tasks, "Dropped"): false]
}
