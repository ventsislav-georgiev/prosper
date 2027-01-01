import SwiftUI
import ProsperDCH
import ProsperEngineKernel

// #2014 (dch #685/#686, 1.188.0): X-ray's Schedules tab: a session's crons, its /loop wake-up and Codex heartbeats, from
// the follow's schedules block (`dch --xray <n> --follow ... --schedules --json`; no read of its own, no timer: the
// countdowns move with the panel's ticker). dch README "--schedules": a header ("block":"schedules", live, partial,
// warn), {"schedule":{...}} rows in dch's order (pending crons soonest first, the wake-up, the rest), a done line.

/// One session's schedules as dch prints them. Every string is outside data.
struct XraySchedules: Equatable {
    enum Kind: String, Equatable { case cron, wakeup, heartbeat }

    struct Schedule: Equatable {
        var id: String
        var kind: Kind
        /// dch's word (pending, fired, deleted, expired, ended); a pending row of a header with live:false reads "ended".
        var status: String
        var recurring: Bool
        var durable: Bool
        var cron: String?
        var human: String?
        var prompt: String?
        var next: Date?
        var expires: Date?
        var fires: Int
        /// dch 1.235.0: the prompt was cut at 8 KiB (`"cut":true`); the card ends it "\n…" unless the 400-character cap already ended it "…".
        var cut = false
        /// dch 1.235.0: seconds Claude Code's delay puts `next` after the plain cron time (`human`); nil from an older dch.
        var jitter: Int? = nil

        var pending: Bool { status == "pending" }
    }

    static let empty = "No scheduled runs"
    var schema: Int?
    /// "claude", "codex", or "none" (a shell: no tab).
    var source: String?
    var live: Bool
    /// The header's partial flag, or no done line. #2183: not partial is the whole list (dch #783); a header with no
    /// "partial" key (an older dch) reads false, as before: final.
    var partial: Bool
    var warn: String?
    var schedules: [Schedule]

    /// The tab's count: the pending rows.
    var pendingCount: Int { schedules.filter(\.pending).count }
    /// The /loop marker: a pending wake-up.
    var loopActive: Bool { schedules.contains { $0.kind == .wakeup && $0.pending } }

    /// #2180 (operator: "show only the ones that are still running and will execute again"): the rows the tab lists, dch's order,
    /// by the status as DRAWN at `now` (pending after both Mac derivations: ended, expired). The one filter; the tab count reads it too, /loop stays raw.
    func shown(now: Date) -> [Schedule] { schedules.filter { XrayScheduleRow($0, now: now).status == "pending" } }

    // MARK: wire

    private struct Header: Decodable {
        let schema: Int
        let block: String?
        let source: String?
        let live: Bool?
        let partial: Bool?
        let warn: String?
    }

    private struct Row: Decodable {
        struct S: Decodable {
            let id: String?
            let kind: String?
            let status: String?
            let recurring: Bool?
            let durable: Bool?
            let cron: String?
            let human: String?
            let prompt: String?
            let next: String?
            let expires: String?
            let fires: Int?
            let cut: Bool?
            let jitter_s: Lenient?
        }
        /// An outside number of any shape: a non-number reads nil rather than dropping the row.
        struct Lenient: Decodable {
            let v: Double?
            init(from d: Decoder) throws { v = try? d.singleValueContainer().decode(Double.self) }
        }
        let schedule: S
    }

    /// A prompt as the card shows it: each line cleaned, blank lines dropped, joined with "\n", at most 400 characters ("…" past that).
    static func promptText(_ p: String) -> String {
        let lines = p.split(whereSeparator: \.isNewline).map { OutsideText.shown(String($0), max: 400) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let t = lines.joined(separator: "\n")
        return t.count <= 400 ? t : String(t.prefix(399)) + "…"
    }

    private struct DoneLine: Decodable { let done: Bool }

    /// The parse: the block's lines in, never throws; a bad line or a row of an unknown kind is skipped. dch caps the
    /// block at 5000 rows; the follow's maxBlockRows bounds what reaches here.
    static func parse(_ lines: [Data]) -> XraySchedules {
        var r = XraySchedules(schema: nil, source: nil, live: true, partial: true, warn: nil, schedules: [])
        var sawDone = false, headerPartial = false
        let dec = JSONDecoder()
        for line in lines where !line.isEmpty && line.count <= XrayTasks.maxLine {
            if let row = try? JSONDepth.decode(Row.self, from: line, with: dec) {
                let s = row.schedule
                guard let id = s.id, let kind = Kind(rawValue: s.kind ?? "") else { continue }
                r.schedules.append(Schedule(
                    id: OutsideText.shown(id, max: 64), kind: kind, status: OutsideText.shown(s.status ?? "", max: 20),
                    recurring: s.recurring ?? false, durable: s.durable ?? false,
                    cron: s.cron.map { OutsideText.shown($0, max: 64) }, human: s.human.map { OutsideText.shown($0, max: 64) },
                    prompt: s.prompt.map(promptText),   // QA #2167 n1: the card shows it whole; the row cuts it to its first line
                    next: XrayTasks.date(s.next), expires: XrayTasks.date(s.expires), fires: max(0, s.fires ?? 0),
                    cut: s.cut ?? false, jitter: s.jitter_s?.v.flatMap { $0.isFinite && $0 >= 0 ? Int(min($0, 31_536_000)) : nil }))
            } else if let d = try? JSONDepth.decode(DoneLine.self, from: line, with: dec), d.done {
                sawDone = true
            } else if let h = try? JSONDepth.decode(Header.self, from: line, with: dec) {
                r.schema = h.schema
                r.source = h.source.map { OutsideText.shown($0, max: 40) }
                r.live = h.live ?? true
                headerPartial = h.partial ?? false
                r.warn = h.warn.map { OutsideText.shown($0, max: 160) }
            }
        }
        r.partial = headerPartial || !sawDone
        // dch README: the agent gone (live:false), its pending session crons and wake-up read "ended" (a durable cron outlives the
        // session and stays pending); held here too in case a row's own delta came before the block that says so
        if !r.live { for i in r.schedules.indices where r.schedules[i].pending && !r.schedules[i].durable { r.schedules[i].status = "ended" } }
        return r
    }
}

/// #2014: one Schedules row as drawn, at `now`.
struct XrayScheduleRow: Equatable {
    let id: String
    let mark: String
    let kind: String
    let what: String
    let status: String
    let flags: String
    let prompt: String
    let countdown: String?

    init(_ s: XraySchedules.Schedule, now: Date) {
        id = s.id
        (mark, kind) = switch s.kind {
        case .cron: ("clock.arrow.circlepath", "cron")
        case .wakeup: ("alarm", "wake-up")
        case .heartbeat: ("heart", "heartbeat")
        }
        what = s.human ?? s.cron ?? ""
        // dch README: "a client ... turns a row expired at `expires` itself"
        status = s.pending && s.recurring && s.expires.map { $0 <= now } == true ? "expired" : s.status
        flags = [s.recurring ? "recurring" : nil, s.durable ? "durable" : nil].compactMap { $0 }.joined(separator: ", ")
        prompt = s.prompt.flatMap { XraySchedules.promptText($0).split(separator: "\n").first.map { OutsideText.shown(String($0), max: 200) } } ?? ""
        countdown = status == "pending" ? (s.next ?? s.expires).map { Self.countdown($0, now: now) } : nil
    }

    /// "in 1m 30s" under an hour, "in 2h 5m", "in 3d 4h"; "due" once it passed (dch sends nothing as time goes).
    static func countdown(_ at: Date, now: Date) -> String {
        let d = at.timeIntervalSince(now)
        guard d > 0 else { return "due" }
        let s = Int(min(d, 1e9).rounded(.up))   // bounded before Int(: a far-future date never traps
        if s < 60 { return "in \(s)s" }
        if s < 3600 { return "in \(s / 60)m" + (s % 60 > 0 ? " \(s % 60)s" : "") }
        if s < 86400 { return "in \(s / 3600)h \(s % 3600 / 60)m" }
        return "in \(s / 86400)d \(s % 86400 / 3600)h"
    }

    var spoken: String {
        [kind, what, status, flags, prompt, countdown ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

extension XrayPanelModel {
    /// #2014: a block shows as a tab for an agent's session (schema 1, a Claude or Codex source; a shell has none).
    /// #2035: and at least one row (dch hides the tab for none, as tasksTab does for no tasks).
    static func schedulesTab(_ s: XraySchedules) -> XraySchedules? { s.schema == 1 && s.source != "none" && !s.schedules.isEmpty ? s : nil }

    /// #2180: the placeholder while a block is held (schedulesTab keeps one with rows) and none of its rows is pending now.
    func schedulesEmptyText(now: Date) -> String? { schedules.map { $0.shown(now: now).isEmpty ? XraySchedules.empty : nil } ?? nil }

    /// #2182: off the Schedules tab its title ("Schedules N", always drawn) still drops when a listed recurring row
    /// expires (shown(now:)): one redraw at the earliest such expiry, worked out once per block; never a per-second clock.
    func schedulesExpiryTick() {
        let t = now()
        if schedulesExpiry == nil {
            schedulesExpiry = schedules?.shown(now: t).compactMap { $0.recurring ? $0.expires : nil }.min() ?? .distantFuture
        }
        guard let e = schedulesExpiry, t >= e else { return }
        schedulesExpiry = nil
        schedulesRedraws &+= 1
        objectWillChange.send()
    }

    /// #2014: the countdowns' clock: the second while a pending row is due within the hour, else the minute.
    func scheduleClock() -> Int {
        let t = now().timeIntervalSince1970
        let soon = schedules?.schedules.contains { s in
            s.pending && (s.next ?? s.expires).map { 0 < $0.timeIntervalSince1970 - t && $0.timeIntervalSince1970 - t < 3600 } == true   // #2035: an overdue row reads "due" for good
        } == true
        return Int(max(-1e12, min(soon ? t : t / 60, 1e12)).rounded(.down)) * (soon ? 1 : 60)
    }

    /// #2014: the ticker's (each second) while Schedules shows: one redraw when the countdowns' clock moved, none else.
    func schedulesTick() {
        let c = scheduleClock()
        if c != schedulesClock { schedulesClock = c; schedulesRedraws &+= 1; objectWillChange.send() }
    }
}

extension XrayPanelView {
    /// #2014: the Schedules list, in dch's order; a delta replaces its row in place.
    var schedulesTab: some View {
        let now = panel.now(), all = panel.schedules?.shown(now: now) ?? [], rows = all.map { XrayScheduleRow($0, now: now) }
        return VStack(alignment: .leading, spacing: sz(4)) {
            if let n = panel.schedulesNote { faint(n) }   // #2035: a block with no rows has no tab, so no empty text
            if let e = panel.schedulesEmptyText(now: now) { XrayBottomEmpty(text: e) }   // #2180: every row inactive
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(zip(XrayScrollAnchor.unique(rows.map { "s:" + $0.id }), rows.indices).map { ($0, $1) }, id: \.0) { id, i in
                        XrayScheduleRowView(row: rows[i]) { panel.openScheduleCard(all[i]) }.modifier(XrayScrollRow(panel: panel, id: id, tab: .schedules))
                    }
                }
                .scrollTargetLayout()
            }
            // #2259 (QA n1): the follow ended; #2396: in the fixed footer
            footerBar(.schedules, (panel.schedules?.warn.map { [$0] } ?? []) + panel.staleLine(.schedules))
        }
        .padding(sz(10))
    }
}

struct XrayScheduleRowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let row: XrayScheduleRow
    let open: () -> Void

    var body: some View {
        Button(action: open) {
        HStack(spacing: sz(6)) {
            Image(systemName: row.mark).foregroundStyle(XrayInk.textSecondary)
            Text(verbatim: row.what).foregroundStyle(XrayInk.textSecondary).lineLimit(1).fixedSize()
            Text(verbatim: row.prompt).foregroundStyle(XrayInk.textPrimary).lineLimit(1).truncationMode(.tail).layoutPriority(1)
            Spacer(minLength: sz(4))
            if !row.flags.isEmpty { Text(verbatim: row.flags).foregroundStyle(XrayInk.textSecondary).lineLimit(1).fixedSize() }
            Text(verbatim: row.status).foregroundStyle(XrayInk.textSecondary).lineLimit(1).fixedSize()
            if let c = row.countdown { Text(verbatim: c).monospacedDigit().foregroundStyle(XrayInk.textSecondary).lineLimit(1).fixedSize() }
        }
        .font(Neon.font(XrayText.row))
        .frame(height: sz(XrayText.rowHeight))
        .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.spoken)
    }
}

extension XrayPanelModel {
    /// #2167: Return or a click on a schedule row: its card.
    func openScheduleCard(_ s: XraySchedules.Schedule) {
        present(AnyView(XrayScheduleCard(schedule: s, now: now())), XrayScheduleCard.size)
    }
}

/// #2167: the schedule card: the row's facts in full, as the memory card lists its fields.
struct XrayScheduleCard: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let schedule: XraySchedules.Schedule
    let now: Date

    static let size = CGSize(width: 380, height: 300)

    /// A moment as "2026-01-02 15:04" (local time), with the row's countdown when it has one.
    static func when(_ d: Date?, countdown: String? = nil) -> String? {
        guard let d else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: d) + (countdown.map { " (\($0))" } ?? "")
    }

    /// " · runs about 20 min later" for a delay of a minute or more, "about 1 h 30 min" from 90 minutes; nothing under 60 s or for nil.
    static func later(_ jitter: Int?) -> String {
        guard let j = jitter, j >= 60 else { return "" }
        let m = j / 60
        return " · runs about " + (m < 90 ? "\(m) min" : "\(m / 60) h" + (m % 60 > 0 ? " \(m % 60) min" : "")) + " later"
    }

    /// The labelled fields, in order; a field with no value is left out.
    static func fields(_ s: XraySchedules.Schedule, now: Date) -> [(label: String, value: String)] {
        let r = XrayScheduleRow(s, now: now)
        let pairs: [(String, String?)] = [
            ("Prompt", s.prompt.map { p in let t = XraySchedules.promptText(p); return t + (s.cut && !t.hasSuffix("…") ? "\n…" : "") }), ("Kind", r.kind), ("Status", r.status),
            ("Schedule", s.human ?? s.cron), ("Recurring", s.recurring ? "yes" : "no"), ("Durable", s.durable ? "yes" : "no"),
            ("Next", when(s.next, countdown: r.countdown).map { $0 + later(s.jitter) }), ("Expires", when(s.expires)), ("Fires", String(s.fires)),
        ]
        return pairs.compactMap { p -> (label: String, value: String)? in
            guard let v = p.1, !v.isEmpty else { return nil }
            return (p.0, v)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            ForEach(Array(Self.fields(schedule, now: now).enumerated()), id: \.offset) { _, f in
                HStack(alignment: .firstTextBaseline, spacing: sz(6)) {
                    Text(verbatim: f.label).font(Neon.font(10, weight: .medium)).foregroundStyle(XrayInk.textSecondary)
                    Text(verbatim: f.value).font(Neon.font(11)).foregroundStyle(XrayInk.textPrimary).lineLimit(f.label == "Prompt" ? 6 : 1).truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(f.label): \(f.value)")
            }
        }
        .padding(sz(12))
        .accessibilityLabel("Schedule: \(XrayScheduleRow(schedule, now: now).spoken)")
    }
}
