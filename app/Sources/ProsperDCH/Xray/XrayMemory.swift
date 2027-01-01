import Foundation
import ProsperEngineKernel

// #2755 (X-ray phase 2): moved whole from ProsperApp/AgentWindow, `package` added, the text otherwise unchanged.

/// One session's memories and instruction files as `dch --xray <n> --memory --json` prints them (NDJSON: a header
/// without session keys, memory rows, a done line). Every string is outside data. Dates and line limits are XrayTasks'.
package struct XrayMemory: Equatable {
    package enum Kind: String, Equatable { case user, feedback, project, reference, instructions }
    package enum Scope: String, Equatable { case managed, user, project }
    package enum Session: String, Equatable { case wrote, loaded }

    package struct Item: Equatable {
        package var id: String
        package var title: String
        package var note: String?
        /// nil for null and for a word Prosper does not know; kindWord then holds the cleaned word (nil only for null).
        package var kind: Kind?
        package var kindWord: String?
        package var scope: Scope?
        package var scopeWord: String?
        package var updated: Date?
        /// Kept raw for a later open; never opened here and never shown.
        package var path: String
        package var session: Session?
        package var sessionWord: String?
        package var chapter: String?          // an anchor: checked by XrayReader.anchorOK before any use, never shown
        /// Cleaned, newlines kept (see cleanBody). nil when dch sent null (over 1 MB, symlink, not a regular file).
        package var body: String?
        /// dch cut the body, or the 16 KB cap here did.
        package var cut: Bool
    }

    package struct Group: Equatable {
        package var title: String
        package var items: [Item]

        /// #2755: spelled out (a package type's memberwise init is internal); the panel's filter builds one.
        package init(title: String, items: [Item]) { (self.title, self.items) = (title, items) }
    }

    package var source: String?
    package var title: String?
    /// The header's partial flag, or no done line (the output was cut).
    package var partial: Bool
    package var headerWarn: String?
    package var doneWarn: String?
    package var droppedCount: Int
    /// #2183 (dch #783, README "Complete or not"): the whole list as dch knows it, an empty one included: the header's
    /// partial false and a done line. The done line's dropped (lines dch skipped, rows past its cap) and its warn (a
    /// command's 5 s or 32 MB stop) are stable per run and never make a list not final. A header with no "partial" key
    /// (an older dch) reads false, as before: final.
    package var final: Bool { !partial }
    /// Lines left out here: over 64 KB, past the row limit, or not valid JSON for any line kind.
    package var skippedLines: Int
    package var items: [Item]

    package static let maxBody = XrayBody.maxBody   // #2712

    /// Count = every row (dch's own rule).
    package var count: Int { items.count }

    /// This session (any session word, newest first), Memories, Instructions (load order = dch's order); empty groups left out.
    package var groups: [Group] {
        let mine = items.enumerated().filter { $0.element.sessionWord != nil }.sorted { a, b in
            switch (a.element.updated, b.element.updated) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.offset < b.offset
            }
        }.map(\.element)
        let rest = items.filter { $0.sessionWord == nil }
        return [Group(title: "This session", items: mine),
                Group(title: "Memories", items: rest.filter { $0.kind != .instructions }),
                Group(title: "Instructions", items: rest.filter { $0.kind == .instructions })].filter { !$0.items.isEmpty }
    }

    // MARK: wire

    private struct Header: Decodable {
        let schema: Int
        let source: String?
        let title: String?
        let partial: Bool?
        let warn: String?
    }

    private struct Row: Decodable {
        struct M: Decodable {
            let id: String?
            let title: String?
            let note: String?
            let kind: String?
            let scope: String?
            let updated: String?
            let path: String?
            let session: String?
            let chapter: String?
            let body: String?
            let cut: Bool?
        }
        let memory: M
    }

    private struct DoneLine: Decodable {
        let done: Bool
        let count: Int?
        let dropped: Int?
        let warn: String?
    }

    /// #2712: XrayBody.cleanBody (ProsperDCH, where a task's description is cleaned too): OutsideText.shown's rule with the
    /// line breaks kept, then at most 16 KB of UTF-8, cut on a Character.
    package static func cleanBody(_ raw: String) -> (text: String, cut: Bool) { XrayBody.cleanBody(raw) }

    /// #2553: cleanBody, its cost added to `work` (XrayBody.cleanBody(_:work:)).
    package static func cleanBody(_ raw: String, work: inout OutsideText.Work) -> (text: String, cut: Bool) {
        XrayBody.cleanBody(raw, work: &work)
    }

    private static func item(_ m: Row.M, _ w: inout OutsideText.Work) -> Item {
        func shown(_ s: String, _ max: Int) -> String { OutsideText.shown(s, max: max, work: &w) }
        let body = m.body.map { cleanBody($0, work: &w) }
        return Item(id: shown(m.id ?? "", 64), title: shown(m.title ?? "", 120),
                    note: m.note.map { shown($0, 120) },
                    kind: m.kind.flatMap(Kind.init(rawValue:)), kindWord: m.kind.map { shown($0, 40) },
                    scope: m.scope.flatMap(Scope.init(rawValue:)), scopeWord: m.scope.map { shown($0, 40) },
                    updated: XrayTasks.date(m.updated), path: m.path ?? "",
                    session: m.session.flatMap(Session.init(rawValue:)), sessionWord: m.session.map { shown($0, 40) },
                    chapter: m.chapter, body: body?.text, cut: (m.cut ?? false) || (body?.cut ?? false))
    }

    /// The parse: bytes in, never throws; a bad line is counted and skipped.
    package static func parse(_ data: Data) -> XrayMemory {
        var w = OutsideText.Work()
        return parse(data, work: &w)
    }

    /// #2553: the parse, its cleaning cost added to `work` (the rows that prove the cut).
    package static func parse(_ data: Data, work w: inout OutsideText.Work) -> XrayMemory {
        var r = XrayMemory(source: nil, title: nil, partial: true, headerWarn: nil, doneWarn: nil, droppedCount: 0,
                           skippedLines: 0, items: [])
        var sawDone = false, headerPartial = false, rows = 0
        let dec = JSONDecoder()
        for line in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            if line.count > XrayTasks.maxLine { r.skippedLines += 1; continue }
            if let row = try? JSONDepth.decode(Row.self, from: line, with: dec) {
                rows += 1
                if rows > XrayTasks.maxRows { r.skippedLines += 1 } else { r.items.append(item(row.memory, &w)) }
            } else if let d = try? JSONDepth.decode(DoneLine.self, from: line, with: dec), d.done {
                sawDone = true
                r.droppedCount = max(0, d.dropped ?? 0)
                r.doneWarn = d.warn.map { OutsideText.shown($0, max: 160) }
            } else if let h = try? JSONDepth.decode(Header.self, from: line, with: dec) {
                r.source = h.source.map { OutsideText.shown($0, max: 40) }
                r.title = h.title.map { OutsideText.shown($0, max: 120) }
                headerPartial = h.partial ?? false
                r.headerWarn = h.warn.map { OutsideText.shown($0, max: 160) }
            } else { r.skippedLines += 1 }
        }
        r.partial = headerPartial || !sawDone
        return r
    }
}
