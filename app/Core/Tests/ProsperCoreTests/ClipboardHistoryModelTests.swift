import Foundation
import XCTest
@testable import ProsperCore

/// #2570 (C3): the clipboard History list model in ProsperCore, over plain items (no store, no pasteboard, no UI), on
/// every platform the core builds for. The calendar is a fixed Gregorian one in a fixed-offset time zone with the POSIX
/// locale, and `now` is a fixed instant, so the sections do not depend on the host's clock, zone or language. The Mac
/// panel's wiring (titles, the Cmd-P cycle, the visual order of real store rows) is the app's
/// ClipboardReceivingPanelTests.
final class ClipboardHistoryModelTests: XCTestCase {

    /// Gregorian, UTC+02:00 with no daylight saving, POSIX locale.
    private func calendar(offsetHours: Int = 2) throws -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: offsetHours * 3600))
        cal.locale = Locale(identifier: "en_US_POSIX")
        return cal
    }

    private func at(_ cal: Calendar, _ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int = 0) throws -> Date {
        try XCTUnwrap(cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s)))
    }

    private func item(_ preview: String, kind: ClipboardKind = .text, at date: Date = Date(timeIntervalSince1970: 0),
                      pinned: Bool = false, title: String? = nil, fileName: String? = nil) -> ClipboardItem {
        ClipboardItem(id: UUID(), kind: kind, createdAt: date, preview: preview, byteCount: preview.utf8.count,
                      blobFile: nil, sourcePath: nil, fileName: fileName, pinned: pinned, title: title)
    }

    private func layout(_ groups: [ClipboardHistoryModel.Group]) -> [ClipboardHistorySection: [String]] {
        Dictionary(uniqueKeysWithValues: groups.map { ($0.section, $0.items.map(\.preview)) })
    }

    // MARK: - Sections

    /// Just past midnight: a row 40 minutes old is Yesterday, not Today; the first minute of the day before is still
    /// Yesterday and the last minute of the day before that is Previous 7 Days.
    func testSectionsAcrossMidnight() throws {
        let cal = try calendar()
        let now = try at(cal, 2026, 12, 14, 0, 30)
        let rows = [
            item("today-early", at: try at(cal, 2026, 12, 14, 0, 10)),
            item("today-later", at: try at(cal, 2026, 12, 14, 23, 59)),
            item("yesterday-late", at: try at(cal, 2026, 12, 13, 23, 50)),
            item("yesterday-first", at: try at(cal, 2026, 12, 13, 0, 0)),
            item("two-days", at: try at(cal, 2026, 12, 12, 23, 59)),
        ]
        let groups = ClipboardHistoryModel.sections(rows, now: now, calendar: cal)
        XCTAssertEqual(groups.map(\.section), [.today, .yesterday, .previous7])
        XCTAssertEqual(layout(groups)[.today], ["today-early", "today-later"], "the whole calendar day of now")
        XCTAssertEqual(layout(groups)[.yesterday], ["yesterday-late", "yesterday-first"], "the day before, row order kept")
        XCTAssertEqual(layout(groups)[.previous7], ["two-days"])
    }

    /// The 7- and 30-day edges count whole days from the row to now: one second short of 7 days is Previous 7 Days,
    /// exactly 7 is Previous 30 Days; one second short of 30 days is Previous 30 Days, exactly 30 is Older.
    func testSectionsAcrossTheWeekAndMonthBoundaries() throws {
        let cal = try calendar()
        let now = try at(cal, 2026, 12, 14, 12, 0)
        let rows = [
            item("week-minus-1s", at: try at(cal, 2026, 12, 7, 12, 0, 1)),
            item("week", at: try at(cal, 2026, 12, 7, 12, 0)),
            item("month-minus-1s", at: try at(cal, 2026, 11, 14, 12, 0, 1)),
            item("month", at: try at(cal, 2026, 11, 14, 12, 0)),
            item("year", at: try at(cal, 2025, 12, 14, 12, 0)),
        ]
        let groups = ClipboardHistoryModel.sections(rows, now: now, calendar: cal)
        XCTAssertEqual(groups.map(\.section), [.previous7, .previous30, .older])
        XCTAssertEqual(layout(groups)[.previous7], ["week-minus-1s"])
        XCTAssertEqual(layout(groups)[.previous30], ["week", "month-minus-1s"])
        XCTAssertEqual(layout(groups)[.older], ["month", "year"])
    }

    /// Pinned rows lead whatever their date; the sections come in draw order whatever the input order; an empty
    /// section is left out; a row dated a later day than now counts negative days and lands in Previous 7 Days.
    func testPinnedFirstDrawOrderAndEmptySectionsLeftOut() throws {
        let cal = try calendar()
        let now = try at(cal, 2026, 12, 14, 12, 0)
        let rows = [
            item("old", at: try at(cal, 2026, 1, 1, 12, 0)),
            item("pinned-old", at: try at(cal, 2020, 1, 1, 0, 0), pinned: true),
            item("today", at: try at(cal, 2026, 12, 14, 9, 0)),
            item("tomorrow", at: try at(cal, 2026, 12, 15, 9, 0)),
            item("pinned-today", at: try at(cal, 2026, 12, 14, 8, 0), pinned: true),
        ]
        let groups = ClipboardHistoryModel.sections(rows, now: now, calendar: cal)
        XCTAssertEqual(groups.map(\.section), [.pinned, .today, .previous7, .older], "no Yesterday, no Previous 30")
        XCTAssertEqual(layout(groups)[.pinned], ["pinned-old", "pinned-today"])
        XCTAssertEqual(layout(groups)[.previous7], ["tomorrow"])
        XCTAssertEqual(groups.first?.id, .pinned)
        XCTAssertTrue(ClipboardHistoryModel.sections([], now: now, calendar: cal).isEmpty)
    }

    /// Every section, each in its place, in the case order.
    func testAllSixSectionsInCaseOrder() throws {
        let cal = try calendar()
        let now = try at(cal, 2026, 12, 14, 12, 0)
        let rows = [
            item("older", at: try at(cal, 2026, 10, 1, 12, 0)),
            item("p30", at: try at(cal, 2026, 12, 1, 12, 0)),
            item("p7", at: try at(cal, 2026, 12, 10, 12, 0)),
            item("yesterday", at: try at(cal, 2026, 12, 13, 12, 0)),
            item("today", at: try at(cal, 2026, 12, 14, 11, 0)),
            item("pinned", at: try at(cal, 2026, 12, 14, 11, 0), pinned: true),
        ]
        let groups = ClipboardHistoryModel.sections(rows, now: now, calendar: cal)
        XCTAssertEqual(groups.map(\.section), ClipboardHistorySection.allCases)
        XCTAssertEqual(groups.map { $0.items.map(\.preview) },
                       [["pinned"], ["today"], ["yesterday"], ["p7"], ["p30"], ["older"]])
    }

    /// The day comes from the injected calendar's time zone, not the host's: the same instant is Today at UTC+02:00
    /// and Yesterday at UTC.
    func testTheInjectedTimeZoneDecidesTheDay() throws {
        let utc = try calendar(offsetHours: 0)
        let now = try at(utc, 2026, 12, 14, 1, 0)
        let row = item("late", at: try at(utc, 2026, 12, 13, 23, 30))
        XCTAssertEqual(ClipboardHistoryModel.sections([row], now: now, calendar: utc).map(\.section), [.yesterday])
        XCTAssertEqual(ClipboardHistoryModel.sections([row], now: now, calendar: try calendar()).map(\.section), [.today])
    }

    // MARK: - Visual order

    /// The ids in draw order: pinned, then the date sections, the order inside each section kept.
    func testVisualOrderIsTheSectionsFlattened() throws {
        let cal = try calendar()
        let now = try at(cal, 2026, 12, 14, 12, 0)
        let older = item("older", at: try at(cal, 2026, 1, 1, 12, 0))
        let today1 = item("today1", at: try at(cal, 2026, 12, 14, 11, 0))
        let pinned = item("pinned", at: try at(cal, 2026, 1, 1, 12, 0), pinned: true)
        let yesterday = item("yesterday", at: try at(cal, 2026, 12, 13, 11, 0))
        let today2 = item("today2", at: try at(cal, 2026, 12, 14, 10, 0))
        let order = ClipboardHistoryModel.visualOrder([older, today1, pinned, yesterday, today2], now: now, calendar: cal)
        XCTAssertEqual(order, [pinned.id, today1.id, today2.id, yesterday.id, older.id])
        XCTAssertTrue(ClipboardHistoryModel.visualOrder([], now: now, calendar: cal).isEmpty)
    }

    // MARK: - Query and kind filter

    /// The query matches the preview, the title and the file name without case, trimmed of whitespace and newlines;
    /// order is kept.
    func testQueryMatchesPreviewTitleAndFileNameWithoutCase() {
        let a = item("Hello World")
        let b = item("nothing here", title: "Greeting HELLO")
        let c = item("photo", kind: .file, fileName: "hello.PNG")
        let d = item("unrelated")
        let rows = [a, b, c, d]
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: "hello", kind: nil).map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: "  HeLLo \n", kind: nil).map(\.id), [a.id, b.id, c.id],
                       "trimmed, any case")
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: ".png", kind: nil).map(\.id), [c.id], "file name only")
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: "greeting", kind: nil).map(\.id), [b.id], "title only")
        XCTAssertTrue(ClipboardHistoryModel.filter(rows, query: "absent", kind: nil).isEmpty)
        XCTAssertEqual(ClipboardHistoryModel.filter([item("ÄRGER")], query: "ärger", kind: nil).count, 1,
                       "non-ASCII letters match without case too")
    }

    /// An empty or blank query keeps every row; the kind filter keeps only its kind, with or without a query.
    func testKindFilterAndBlankQuery() {
        let t = item("text one")
        let l = item("https://example.com/one", kind: .link)
        let e = item("someone@example.com", kind: .email)
        let t2 = item("text two")
        let rows = [t, l, e, t2]
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: "", kind: nil).map(\.id), rows.map(\.id))
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: " \n\t", kind: nil).map(\.id), rows.map(\.id), "blank")
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: "", kind: .text).map(\.id), [t.id, t2.id])
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: "one", kind: .text).map(\.id), [t.id], "kind and query")
        XCTAssertEqual(ClipboardHistoryModel.filter(rows, query: "one", kind: .link).map(\.id), [l.id])
        XCTAssertTrue(ClipboardHistoryModel.filter(rows, query: "", kind: .image).isEmpty)
    }

    // MARK: - Filter cycle

    /// all, text, link, email, color, image, file, then all again.
    func testFilterCycleOrder() {
        XCTAssertEqual(ClipboardHistoryModel.filterCycle, [nil, .text, .link, .email, .color, .image, .file])
        var seen: [ClipboardKind?] = []
        var f: ClipboardKind? = nil
        for _ in 0..<7 {
            f = ClipboardHistoryModel.nextFilter(after: f)
            seen.append(f)
        }
        XCTAssertEqual(seen, [.text, .link, .email, .color, .image, .file, nil], "seven steps come back to all")
        XCTAssertEqual(Set(ClipboardHistoryModel.filterCycle.compactMap { $0 }), Set(ClipboardKind.allCases),
                       "every kind is on the cycle")
    }

    // MARK: - Selection

    /// After the kind filter changes, a selection the filter keeps stays, a dropped one moves to the next kept row,
    /// else the last kept row, else nothing.
    func testReselectAfterAFilterChange() {
        let a = item("a"), b = item("b", kind: .link), c = item("c"), d = item("d", kind: .link)
        let old = [a, b, c, d].map(\.id)
        let text = ClipboardHistoryModel.filter([a, b, c, d], query: "", kind: .text).map(\.id)
        XCTAssertEqual(ClipboardHistoryModel.reselect(b.id, old: old, new: text), c.id, "dropped: the next kept row")
        XCTAssertEqual(ClipboardHistoryModel.reselect(d.id, old: old, new: text), c.id, "dropped last: the last kept row")
        XCTAssertEqual(ClipboardHistoryModel.reselect(a.id, old: old, new: text), a.id, "kept: unchanged")
        let none = ClipboardHistoryModel.filter([a, b, c, d], query: "", kind: .image).map(\.id)
        XCTAssertTrue(ClipboardHistoryModel.reselect(a.id, old: old, new: none) == nil, "nothing kept: no selection")
        XCTAssertTrue(ClipboardHistoryModel.reselect(nil, old: old, new: text) == nil, "no selection stays none")
        XCTAssertEqual(ClipboardHistoryModel.reselect(b.id, old: [], new: text), c.id, "unknown old order: the last row")
        XCTAssertEqual(ClipboardHistoryModel.reselect(a.id, old: old, new: [d.id]), d.id, "skips rows gone with it")
    }

    /// Deleting the selected row selects the next row, else the one above, else nothing.
    func testAfterDeleteNextPreviousEmpty() {
        let (a, b, c) = (UUID(), UUID(), UUID())
        XCTAssertEqual(ClipboardHistoryModel.afterDelete(b, in: [a, b, c]), c, "middle: the next")
        XCTAssertEqual(ClipboardHistoryModel.afterDelete(a, in: [a, b, c]), b, "first: the new first")
        XCTAssertEqual(ClipboardHistoryModel.afterDelete(c, in: [a, b, c]), b, "last: the row above")
        XCTAssertTrue(ClipboardHistoryModel.afterDelete(a, in: [a]) == nil, "only row: nothing")
        XCTAssertTrue(ClipboardHistoryModel.afterDelete(a, in: []) == nil, "empty list: nothing")
    }
}
