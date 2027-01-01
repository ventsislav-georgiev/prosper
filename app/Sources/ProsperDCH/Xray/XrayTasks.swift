import Foundation
import ProsperEngineKernel

// #2712 (docs/prosper-as-library.md section 3 step 9b4): X-ray's task and question parse, moved whole from ProsperApp
// (AgentWindow/XrayTasks.swift) so XrayReader.questions(session:) reads with it; package access, the app's uses and
// memberwise inits unchanged. XrayFold (a drawer fold of an app tab) stayed in ProsperApp (XrayFold.swift); XrayBody is
// XrayMemory.cleanBody's rule, which XrayMemory forwards to.

/// X-ray's version gate: the tabs read `dch --xray <n> --tasks --json`, which dch 1.78.0 added.
package enum XrayTabs {
    package static let minimumDch = [1, 78, 0]

    /// The one compare the tree uses (DchCommand.gate); no master is consulted, the host's answer decides for a remote.
    package static func gate(_ dch: DchCommand.Binary?) -> DchCommand.Gate {
        DchCommand.gate(dch, masters: [], minimum: minimumDch)
    }

    /// #2496 (Q2): with a dch shim X-ray is its optional `xray` verb: the shim's path when `info` lists it, else nil: the
    /// panel, its bands, keys, recap and ref cards are off and no process runs (never dch, never the shim). The forms'
    /// version gates stay the bundled dch's (`probed`). No shim: XrayTabs.gate, as before.
    /// #2642 2c: moved here from XrayPanels (an AppKit file), which forwards.
    package static func gate(_ probed: DchCommand.Binary?, shim: DchShimBackend?) -> String? {
        if let shim { return shim.offers("xray") ? shim.path : nil }
        if case .ok(let path) = XrayTabs.gate(probed) { return path }
        return nil
    }
}

/// #2712: a body's cleaning (XrayMemory.cleanBody, which forwards; a task's description uses it too).
package enum XrayBody {
    package static let maxBody = 16 * 1024

    /// OutsideText.shown's rule with the line breaks kept: every other control scalar (a CR, a tab), a bidi or unseen
    /// scalar goes, each line's marks capped on their own (one walk since #2553, below). Then at most 16 KB of UTF-8, cut on a
    /// Character (#1381, QA r1297: a flag or a letter with its marks is kept whole or dropped whole).
    package static func cleanBody(_ raw: String) -> (text: String, cut: Bool) {
        var w = OutsideText.Work()
        return cleanBody(raw, work: &w)
    }

    /// #2553: cleanBody, its cost added to `work`. One walk of the body (OutsideText.clean, newlines kept), not a shown
    /// per line: the same text (the old split was on every U+000A, the CR of a CR LF included, each line's marks counted
    /// on their own) without a string per line, a join or a Character count of each line.
    package static func cleanBody(_ raw: String, work: inout OutsideText.Work) -> (text: String, cut: Bool) {
        let text = OutsideText.clean(raw, newlines: true, work: &work)
        guard text.utf8.count > maxBody else { return (text, false) }
        var out = "", bytes = 0
        for c in text {
            bytes += c.utf8.count
            if bytes > maxBody { break }
            out.append(c)
        }
        return (out, true)
    }
}

/// One session's task list as dch prints it (NDJSON: a header, task rows, a done line). Every string is outside data.
package struct XrayTasks: Equatable {
    package enum Status: String, Equatable { case active, pending, done, dropped }

    package struct Task: Equatable {
        package var id: String
        package var title: String
        package var status: Status
        /// The source's own word (in_progress, PARKED ...), kept when the status was one Prosper does not know.
        package var label: String
        package var active: String?
        package var note: String?
        /// #2129 (dch 1.211.0): the whole description (cleaned, newlines kept, 16 KB); nil: null or no key (older dch).
        package var description: String?
        /// dch cut the description (its text ends with an ellipsis), or the 16 KB cap here did.
        package var descriptionCut = false
        package var created: Date?
        package var updated: Date?
        package var chapter: String?          // an anchor: checked by DchCtl.anchorOK before any use, never shown
        package var createdChapter: String?
        package var blockedBy: [String]
        package var url: String?              // display form (cleaned, capped): shown, never opened
        /// #1351 (QA R1349-i1): the url as dch sent it, the one Open checks (http/https only) and opens.
        package var rawURL: String?
        package var group: String?
        /// #2024 (dch 1.189.0): an OPEN question's suggested answers (at most 8) and recommendation, shown (60 visible
        /// characters on a chip, the whole in the field); the asker is a session name, compared only, never shown or run.
        package var options: [String] = []
        package var recommended: String? = nil
        package var asker: String? = nil

        /// #2712: the memberwise init at package access (app code and tests build tasks), its defaults as before.
        package init(id: String, title: String, status: Status, label: String, active: String? = nil, note: String? = nil,
                     description: String? = nil, descriptionCut: Bool = false, created: Date? = nil, updated: Date? = nil,
                     chapter: String? = nil, createdChapter: String? = nil, blockedBy: [String], url: String? = nil,
                     rawURL: String? = nil, group: String? = nil, options: [String] = [], recommended: String? = nil,
                     asker: String? = nil) {
            (self.id, self.title, self.status, self.label, self.active, self.note) = (id, title, status, label, active, note)
            (self.description, self.descriptionCut, self.created, self.updated) = (description, descriptionCut, created, updated)
            (self.chapter, self.createdChapter, self.blockedBy, self.url) = (chapter, createdChapter, blockedBy, url)
            (self.rawURL, self.group, self.options, self.recommended, self.asker) = (rawURL, group, options, recommended, asker)
        }
    }

    package struct Group: Equatable {
        package var title: String
        package var tasks: [Task]

        package init(title: String, tasks: [Task]) { (self.title, self.tasks) = (title, tasks) }
    }

    /// #1351 (QA R1349-i2): the header's schema; the panel has a Tasks tab only for 1. nil: no header.
    package var schema: Int?
    package var source: String?
    package var sessionTitle: String?
    /// The header's partial flag, or no done line (the output was cut).
    package var partial: Bool
    package var headerWarn: String?
    package var doneWarn: String?
    /// dch's own dropped count from the done line.
    package var droppedCount: Int
    /// #2183 (dch #783, README "Complete or not"): the whole list as dch knows it, an empty one included: the header's
    /// partial false and a done line. The done line's dropped (lines dch skipped, rows past its cap) and its warn (a
    /// command's 5 s or 32 MB stop) are stable per run and never make a list not final. A header with no "partial" key
    /// (an older dch) reads false, as before: final.
    package var final: Bool { !partial }
    /// #2268 (dch 1.243.0): dch's warn that the session's tasks_command failed (its exit, a signal, the 5 s wall, a cap,
    /// no valid row), on the header (no command row: dch's built-in list or none) or the done line (the command's rows,
    /// cut short); nil: none. dch exits 0 then, so this warn is the only sign the list is not the command's.
    package var commandWarn: String? { [headerWarn, doneWarn].lazy.compactMap { $0 }.first { $0.hasPrefix("tasks_command:") } }
    /// Lines left out here: over 64 KB, past 50000 rows, or not valid JSON for any line kind.
    package var skippedLines: Int
    package var tasks: [Task]
    /// #2024: the --questions header's "answer":true (an answer_command is set where the read ran); absent: false.
    package var answerable = false

    /// #2712: the memberwise init at package access (tests build lists), its default as before.
    package init(schema: Int?, source: String?, sessionTitle: String?, partial: Bool, headerWarn: String?, doneWarn: String?,
                 droppedCount: Int, skippedLines: Int, tasks: [Task], answerable: Bool = false) {
        (self.schema, self.source, self.sessionTitle, self.partial) = (schema, source, sessionTitle, partial)
        (self.headerWarn, self.doneWarn, self.droppedCount) = (headerWarn, doneWarn, droppedCount)
        (self.skippedLines, self.tasks, self.answerable) = (skippedLines, tasks, answerable)
    }

    package static let maxLine = 64 * 1024
    package static let maxRows = 50_000

    /// Count = open tasks, active + pending (dch's own rule).
    package var open: Int { tasks.filter { $0.status == .active || $0.status == .pending }.count }

    /// In progress, Pending, Done (newest first), Dropped only when any.
    package var groups: [Group] {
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
    package var questionGroups: [Group] {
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
    package static let fractionalISO = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: true)

    package static func date(_ s: String?) -> Date? {   // a non-ISO value reads as null
        guard let s else { return nil }
        // #1787: both styles stay: a '.' routes to the fractional style, the one that formats and accepts the fraction on
        // every Foundation. The plain style also parses one on the current Foundation; macOS 15 is unverified.
        return try? (s.contains(".") ? fractionalISO : plainISO).parse(s)
    }

    /// #1787: a follow's parsed rows by their line bytes, from its last parse (rows no longer sent drop out), so a build
    /// decodes and dates only the rows that changed. `parses`: rows decoded so far (each one task's date parse).
    package struct Cache {
        package var rows: [Data: Task] = [:]
        package var parses = 0
        /// #2553: the rows' cleaning cost so far (OutsideText.Work), for the rows that prove the cut.
        package var work = OutsideText.Work()

        package init() {}
    }

    /// #2296: a question's title shows whole in the answer box (rows draw one line and cut it themselves).
    package static let titleMax = 500

    private static func task(_ t: Row.T, _ w: inout OutsideText.Work) -> Task {
        func shown(_ s: String, _ max: Int) -> String { OutsideText.shown(s, max: max, work: &w) }   // #2553: its cost counted
        let label = shown(t.label ?? "", 40)
        // a blank description (spaces, newlines only) is none: the card shows the note
        let desc = t.description.map { XrayBody.cleanBody($0, work: &w) }.flatMap { $0.text.allSatisfy(\.isWhitespace) ? nil : $0 }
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
    package static func parse(_ data: Data) -> XrayTasks {
        var cache = Cache()
        return parse(data.split(separator: 0x0A, omittingEmptySubsequences: true), reusing: &cache)
    }

    /// #1787: the same parse over the lines in hand; a row line byte-equal to one in `cache` is not decoded again.
    package static func parse(_ lines: [Data], reusing cache: inout Cache) -> XrayTasks {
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
            } else if let row = try? JSONDepth.decode(Row.self, from: line, with: dec), let t = row.task ?? row.question {
                add(t, line)
            } else if let d = try? JSONDepth.decode(DoneLine.self, from: line, with: dec), d.done {
                sawDone = true
                r.droppedCount = max(0, d.dropped ?? 0)
                r.doneWarn = d.warn.map { OutsideText.shown($0, max: 160) }
            } else if let h = try? JSONDepth.decode(Header.self, from: line, with: dec) {
                r.schema = h.schema
                r.source = h.source.map { OutsideText.shown($0, max: 40) }
                r.sessionTitle = h.title.map { OutsideText.shown($0, max: 120) }
                headerPartial = h.partial ?? false
                r.headerWarn = h.warn.map { OutsideText.shown($0, max: 160) }
                r.answerable = h.answer == true
            } else if let t = try? JSONDepth.decode(Row.T.self, from: line, with: dec), t.id != nil {
                add(t, line)   // #1974: a bare row (no "task" or "question" around it), known by its id
            } else { r.skippedLines += 1 }
        }
        r.partial = headerPartial || !sawDone
        return r
    }
}

/// #1815: one line of the Tasks list as drawn: a group's header ("Pending 30") or one of its tasks, under an id unique in
/// the whole list (XrayPanelModel.taskLines).
package struct XrayTaskLine: Identifiable, Equatable {
    package let id: String
    package let header: String?
    package let task: XrayTasks.Task?
    /// #2232: a header drawn as a disclosure: true expanded, false collapsed; nil a plain header or a row.
    package var fold: Bool? = nil
    /// #2240: a disclosure header's group title (its click's XrayFold); nil otherwise.
    package var group: String? = nil

    package init(id: String, header: String?, task: XrayTasks.Task?, fold: Bool? = nil, group: String? = nil) {
        (self.id, self.header, self.task, self.fold, self.group) = (id, header, task, fold, group)
    }
}
