import Foundation

/// #2570 (C3): the day section a History row is listed under. The order of the cases is the order the list draws
/// them. Titles are the shell's (the Mac's `ClipboardPanel` names them), so the core's output never depends on the
/// host's language.
public enum ClipboardHistorySection: Sendable, Equatable, Hashable, CaseIterable {
    case pinned
    case today
    case yesterday
    case previous7
    case previous30
    case older
}

/// #2570 (C3): the clipboard History list as both shells draw it, over plain `[ClipboardItem]` (no store, no view):
/// the query and kind filter, the day sections, the order the rows are drawn in, the kind-filter cycle and the
/// selection after the rows change or a row is deleted. Moved from the Mac's `ClipboardPanel.swift`; the day sections
/// take `now` and the `Calendar` from the caller (the Mac passes `Date()` and `Calendar.current`), so they are the same
/// on every host for the same inputs.
public enum ClipboardHistoryModel {

    /// One section of the list: its rows in the order given.
    public struct Group: Identifiable, Sendable, Equatable {
        public var id: ClipboardHistorySection { section }
        public let section: ClipboardHistorySection
        public var items: [ClipboardItem]

        public init(section: ClipboardHistorySection, items: [ClipboardItem]) {
            self.section = section
            self.items = items
        }
    }

    /// The rows the query and the kind filter keep, in the order given. The query is trimmed of whitespace and
    /// newlines and matched without case against the preview, the title and the file name; an empty query keeps
    /// every row of the kind; `kind` nil keeps every kind.
    public static func filter(_ items: [ClipboardItem], query: String, kind: ClipboardKind?) -> [ClipboardItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items.filter { item in
            if let kind, item.kind != kind { return false }
            guard !q.isEmpty else { return true }
            return item.preview.lowercased().contains(q)
                || (item.title?.lowercased().contains(q) ?? false)
                || (item.fileName?.lowercased().contains(q) ?? false)
        }
    }

    /// The rows by section, in draw order, empty sections left out; within a section the rows keep the order given.
    /// Pinned rows go under Pinned whatever their date. Others: the calendar day of `now` is Today, the day before
    /// is Yesterday; then fewer than 7 whole days (`calendar`'s day count from the row's date to `now`) is Previous 7
    /// Days, fewer than 30 is Previous 30 Days, the rest is Older. A row dated after `now` on a later day counts zero or
    /// negative days, so it lands in Previous 7 Days, as on the Mac before the move.
    public static func sections(_ items: [ClipboardItem], now: Date, calendar cal: Calendar) -> [Group] {
        let startOfToday = cal.startOfDay(for: now)
        let startOfYesterday = cal.date(byAdding: .day, value: -1, to: startOfToday)
        var pinned: [ClipboardItem] = []
        var today: [ClipboardItem] = []
        var yesterday: [ClipboardItem] = []
        var prev7: [ClipboardItem] = []
        var prev30: [ClipboardItem] = []
        var older: [ClipboardItem] = []

        for item in items {
            if item.pinned {
                pinned.append(item)
                continue
            }
            let days = cal.dateComponents([.day], from: item.createdAt, to: now).day ?? 0
            if cal.isDate(item.createdAt, inSameDayAs: startOfToday) {
                today.append(item)
            } else if let startOfYesterday, cal.isDate(item.createdAt, inSameDayAs: startOfYesterday) {
                yesterday.append(item)
            } else if days < 7 {
                prev7.append(item)
            } else if days < 30 {
                prev30.append(item)
            } else {
                older.append(item)
            }
        }

        var groups: [Group] = []
        if !pinned.isEmpty { groups.append(.init(section: .pinned, items: pinned)) }
        if !today.isEmpty { groups.append(.init(section: .today, items: today)) }
        if !yesterday.isEmpty { groups.append(.init(section: .yesterday, items: yesterday)) }
        if !prev7.isEmpty { groups.append(.init(section: .previous7, items: prev7)) }
        if !prev30.isEmpty { groups.append(.init(section: .previous30, items: prev30)) }
        if !older.isEmpty { groups.append(.init(section: .older, items: older)) }
        return groups
    }

    /// The row ids in the order the list draws them (pinned, then the date sections).
    public static func visualOrder(_ items: [ClipboardItem], now: Date, calendar: Calendar) -> [UUID] {
        sections(items, now: now, calendar: calendar).flatMap { $0.items.map(\.id) }
    }

    /// The kind filter's cycle (Mac: Cmd-P): all, text, link, email, color, image, file, then all again.
    public static let filterCycle: [ClipboardKind?] = [nil, .text, .link, .email, .color, .image, .file]

    /// The kind filter after `current` in `filterCycle`.
    public static func nextFilter(after current: ClipboardKind?) -> ClipboardKind? {
        let order = filterCycle
        let i = order.firstIndex(of: current) ?? 0
        return order[(i + 1) % order.count]
    }

    /// #632: the selection after the History rows changed. A selection still listed stays;
    /// a gone one moves to the next row still listed after it, else the last, else nil.
    /// `old` is the previous row order; `new` the rows now listed, in the same order.
    public static func reselect(_ selected: UUID?, old: [UUID], new: [UUID]) -> UUID? {
        guard let selected, !new.contains(selected) else { return selected }
        if let i = old.firstIndex(of: selected), let next = old[(i + 1)...].first(where: new.contains) {
            return next
        }
        return new.last
    }

    /// #1066: the selection after deleting `id` from the listed rows `ids`: the next row,
    /// else the row above (the last row deleted), else nil.
    public static func afterDelete(_ id: UUID, in ids: [UUID]) -> UUID? {
        reselect(id, old: ids, new: ids.filter { $0 != id })
    }
}
