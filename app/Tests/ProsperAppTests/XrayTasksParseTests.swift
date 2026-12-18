import XCTest
@testable import ProsperApp
import ProsperDCH

final class XrayTasksParseTests: XCTestCase {
    private let header = #"{"schema":1,"session":"api","session_id":"s-1","source":"claude","title":"Example Org api","partial":false}"#
    private let done = #"{"done":true,"count":2,"dropped":0}"#

    private func parse(_ lines: [String]) -> XrayTasks { XrayTasks.parse(Data(lines.joined(separator: "\n").utf8)) }
    private func row(_ id: String, _ status: String, title: String = "t", label: String = "l", extra: String = "") -> String {
        #"{"task":{"id":"\#(id)","title":"\#(title)","status":"\#(status)","label":"\#(label)"\#(extra)}}"#
    }

    func testEveryField() {
        let r = parse([header, #"{"task":{"id":"7","title":"Fix acme/api retry","status":"active","label":"in_progress","active":"Fixing","note":"see acme/api#7","created":"2026-11-01T10:00:00Z","updated":"2026-11-02T11:30:00.500Z","chapter":"c3","created_chapter":"c1","blocked_by":["5","6"],"url":"https://example.org/acme/api/issues/7","group":"Backend"}}"#, done])
        XCTAssertEqual(r.source, "claude")
        XCTAssertEqual(r.sessionTitle, "Example Org api")
        XCTAssertFalse(r.partial)
        let t = r.tasks.first
        XCTAssertEqual(t?.id, "7"); XCTAssertEqual(t?.title, "Fix acme/api retry"); XCTAssertEqual(t?.status, .active)
        XCTAssertEqual(t?.label, "in_progress"); XCTAssertEqual(t?.active, "Fixing"); XCTAssertEqual(t?.note, "see acme/api#7")
        XCTAssertEqual(t?.created, Date(timeIntervalSince1970: 1_793_527_200))
        XCTAssertEqual(t?.updated, Date(timeIntervalSince1970: 1_793_619_000.5))
        XCTAssertEqual(t?.chapter, "c3"); XCTAssertEqual(t?.createdChapter, "c1")
        XCTAssertEqual(t?.blockedBy, ["5", "6"]); XCTAssertEqual(t?.url, "https://example.org/acme/api/issues/7")
        XCTAssertEqual(t?.group, "Backend")
        XCTAssertEqual(r.tasks.count, 1)
    }

    /// #1787 (lag1778a R6: 258 of 716 follow-queue samples in NSISO8601DateFormatter): with a cache, a parse decodes and
    /// dates only the rows whose bytes it has not seen, gives the same result as the whole parse, and keeps only the rows
    /// of its last parse. Red at base: no reusing parse (XrayTasks.swift:139 read every row of the block each time).
    func testACachedParseDecodesOnlyChangedRows() {
        let date = #","created":"2026-11-01T10:00:00Z","updated":"2026-11-02T11:30:00.500Z""#
        let one = [header, row("1", "pending", extra: date), row("2", "active", extra: date), row("3", "done", extra: date), done]
        var cache = XrayTasks.Cache()
        let lines = { (ls: [String]) in ls.map { Data($0.utf8) } }
        XCTAssertEqual(XrayTasks.parse(lines(one), reusing: &cache), parse(one))
        XCTAssertEqual(cache.parses, 3, "first parse: every row")
        XCTAssertEqual(cache.rows.count, 3)
        var two = one
        two[2] = row("2", "done", extra: date)
        XCTAssertEqual(XrayTasks.parse(lines(two), reusing: &cache), parse(two))
        XCTAssertEqual(cache.parses, 4, "one changed row: one row decoded and dated")
        XCTAssertEqual(cache.rows.count, 3, "the old bytes of row 2 are dropped")
        XCTAssertEqual(XrayTasks.parse(lines(two + [row("1", "pending", extra: date)]), reusing: &cache).tasks.map(\.id),
                       ["1", "2", "3", "1"], "a repeated row is kept twice and decoded none")
        XCTAssertEqual(cache.parses, 4)
        XCTAssertTrue(XrayTasks.date("2026-11-01T10:00:00+02:00") == Date(timeIntervalSince1970: 1_793_520_000))
        XCTAssertTrue(XrayTasks.date("v1.2") == nil, "a '.' that is no ISO date reads as null")
    }

    /// #2116: the date styles' accepted inputs (Z, an offset, fractional or not) and null for junk.
    func testDateInputs() {
        let t = Date(timeIntervalSince1970: 1_793_520_000)
        XCTAssertTrue(XrayTasks.date("2026-11-01T08:00:00Z") == t)
        XCTAssertTrue(XrayTasks.date("2026-11-01T10:00:00+02:00") == t)
        XCTAssertTrue(XrayTasks.date("2026-11-01T08:00:00.500Z") == t + 0.5)
        XCTAssertTrue(XrayTasks.date("2026-11-01T10:00:00.250+02:00") == t + 0.25)
        XCTAssertTrue(XrayTasks.date("yesterday") == nil && XrayTasks.date("") == nil && XrayTasks.date(nil) == nil)
    }

    /// Kills 2116 date-fractional-as-plain: the plain style formats without the fraction.
    func testFractionalStyleFormatsTheFraction() {
        let out = XrayTasks.fractionalISO.format(Date(timeIntervalSince1970: 1_793_520_000.5))
        XCTAssertTrue(out.contains(".500"), out)
    }

    /// #2116: Tasks and Questions parse at once off main: many concurrent date() calls all give the expected Date.
    func testDateIsSafeUnderConcurrency() async {
        let t = Date(timeIntervalSince1970: 1_793_520_000)
        let bad = await withTaskGroup(of: Int.self) { g -> Int in
            for k in 0..<8 {
                g.addTask {
                    var n = 0
                    for i in 0..<25 {
                        let s = (k + i) % 2 == 0 ? "2026-11-01T08:00:00Z" : "2026-11-01T08:00:00.500Z"
                        if XrayTasks.date(s) != ((k + i) % 2 == 0 ? t : t + 0.5) { n += 1 }
                    }
                    return n
                }
            }
            return await g.reduce(0, +)
        }
        XCTAssertEqual(bad, 0)
    }

    func testNulls() {
        let r = parse([#"{"schema":1,"session":"api","session_id":"s-1","source":"none","title":null,"partial":false}"#,
                       row("1", "pending", extra: #","active":null,"note":null,"created":null,"updated":"yesterday","chapter":null,"created_chapter":null,"blocked_by":[],"url":null,"group":null"#), done])
        XCTAssertTrue(r.sessionTitle == nil)
        let t = r.tasks.first
        XCTAssertTrue(t?.active == nil); XCTAssertTrue(t?.note == nil); XCTAssertTrue(t?.created == nil)
        XCTAssertTrue(t?.updated == nil)   // a non-ISO value reads as null
        XCTAssertTrue(t?.chapter == nil); XCTAssertTrue(t?.createdChapter == nil)
        XCTAssertEqual(t?.blockedBy, []); XCTAssertTrue(t?.url == nil); XCTAssertTrue(t?.group == nil)
    }

    func testQuestionMarkIdIsPending() {
        let r = parse([header, row("?3", "pending"), done])
        XCTAssertEqual(r.tasks.first?.id, "?3"); XCTAssertEqual(r.tasks.first?.status, .pending)
        XCTAssertEqual(r.open, 1)
    }

    func testUnknownStatusBecomesPendingWithLabelKept() {
        let r = parse([header, row("1", "parked", label: "PARKED"), done])
        XCTAssertEqual(r.tasks.first?.status, .pending); XCTAssertEqual(r.tasks.first?.label, "PARKED")
        XCTAssertEqual(r.open, 1)
    }

    func testNoDoneLineIsPartial() {
        XCTAssertTrue(parse([header, row("1", "active")]).partial)
        XCTAssertFalse(parse([header, row("1", "active"), done]).partial)
        XCTAssertTrue(parse([header.replacingOccurrences(of: #""partial":false"#, with: #""partial":true"#), done]).partial)
    }

    func testWarnOnHeaderAndOnDone() {
        let h = header.dropLast() + #","warn":"cut at 5 s"}"#
        let r = parse([String(h), #"{"done":true,"count":0,"dropped":2,"warn":"2 rows unreadable"}"#])
        XCTAssertEqual(r.headerWarn, "cut at 5 s"); XCTAssertEqual(r.doneWarn, "2 rows unreadable"); XCTAssertEqual(r.droppedCount, 2)
        XCTAssertTrue(parse([header, done]).headerWarn == nil)
    }

    func testLineOver64KBIsDropped() {
        let big = row("9", "active", title: String(repeating: "a", count: 70_000))
        let r = parse([header, big, row("1", "active"), done])
        XCTAssertEqual(r.tasks.map(\.id), ["1"]); XCTAssertEqual(r.skippedLines, 1)
        XCTAssertEqual(parse([header, "{not json", done]).skippedLines, 1)
    }

    func testBidiAndControlStrippedFromTitle() {
        let r = parse([header, row("1", "active", title: #"a\u202eb\u0007c\u200bd\u0000e"#), done])
        XCTAssertEqual(r.tasks.first?.title, "abcde")
    }

    func testCountIsActivePlusPending() {
        let r = parse([header, row("1", "active"), row("2", "pending"), row("3", "done"), row("4", "dropped"), done])
        XCTAssertEqual(r.open, 2)
    }

    func testGroupsAndOrder() {
        let u = { (d: String) in #","updated":"\#(d)""# }
        let r = parse([header, row("1", "done", extra: u("2026-11-01T00:00:00Z")), row("2", "pending"), row("3", "done", extra: u("2026-11-03T00:00:00Z")),
                       row("4", "active"), row("5", "done"), done])
        XCTAssertEqual(r.groups.map(\.title), ["In progress", "Pending", "Done"])
        XCTAssertEqual(r.groups.map { $0.tasks.map(\.id) }, [["4"], ["2"], ["3", "1", "5"]])
        let d = parse([header, row("6", "dropped"), done])
        XCTAssertEqual(d.groups.map(\.title), ["In progress", "Pending", "Done", "Dropped"])
        XCTAssertEqual(d.groups.last?.tasks.map(\.id), ["6"])
    }

    /// #1351 (QA R1349-i2, R1349-i1): the header's schema is kept for the panel's check; the url is kept raw beside its
    /// display form.
    func testSchemaKeptAndRawURLBesideTheDisplayForm() {
        let long = "https://example.org/" + String(repeating: "a", count: 2100)
        let r = parse([header, row("1", "pending", extra: #","url":"\#(long)""#), done])
        XCTAssertEqual(r.schema, 1)
        XCTAssertEqual(r.tasks.first?.rawURL, long, "raw: whole")
        XCTAssertNotEqual(r.tasks.first?.url, long, "display: capped")
        XCTAssertEqual(parse([#"{"schema":2,"source":"claude","partial":false}"#, done]).schema, 2)
        XCTAssertTrue(parse([row("1", "pending"), done]).schema == nil, "no header: nil")
    }

    // MARK: #2129 the description (dch 1.211.0)

    private func card(_ extra: String) -> XrayTasks.Task? { parse([header, row("1", "pending", extra: extra), done]).tasks.first }
    private func cardFields(_ t: XrayTasks.Task) -> [String: String] {
        Dictionary(XrayTaskCard.fields(t, now: Date()).map { ($0.label, $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    /// Red at base: Task has no description (the card showed the note, capped at 120).
    func testDescriptionIsKeptInFullWithItsNewlinesAndReplacesTheNote() throws {
        let long = String(repeating: "word ", count: 60)   // 300 characters: past the note's 120
        let t = try XCTUnwrap(card(#","note":"first line","description":"first line\n\#(long)\nlast","cut":null"#))
        XCTAssertEqual(t.description, "first line\n\(long)\nlast")
        XCTAssertFalse(t.descriptionCut)
        XCTAssertEqual(t.note, "first line")
        let f = cardFields(t)
        XCTAssertEqual(f["Description"], t.description)
        XCTAssertTrue(f["Note"] == nil, "the note is not repeated")
    }

    /// #2296 (operator: "show it in full, otherwise the person does not know what he is answering"): a 300-character
    /// title is kept whole for the answer box; red at 120.
    @MainActor func testLongTitleIsKeptWhole() throws {
        let long = String(repeating: "word ", count: 60).trimmingCharacters(in: .whitespaces)
        let t = try XCTUnwrap(parse([header, row("1", "pending", title: long), done]).tasks.first)
        XCTAssertEqual(t.title, long)
        XCTAssertEqual(XrayPanelModel.answerHeader(t).title, "Answer \(t.id): \(long)")
    }

    /// #2296: the cap is 500 characters: 500 whole, 501 cut to 499 and an ellipsis (not 120, not 1000).
    @MainActor func testTitleCapIsFiveHundred() throws {
        let at = String(repeating: "a", count: 500), over = String(repeating: "a", count: 501)
        XCTAssertEqual(XrayTasks.titleMax, 500)
        XCTAssertEqual(try XCTUnwrap(parse([header, row("1", "pending", title: at), done]).tasks.first).title, at)
        XCTAssertEqual(try XCTUnwrap(parse([header, row("1", "pending", title: over), done]).tasks.first).title,
                       String(repeating: "a", count: 499) + "\u{2026}")
    }

    func testCutDescriptionKeepsItsEllipsisAndFlag() throws {
        let t = try XCTUnwrap(card(#","description":"the start of it…","cut":true"#))
        XCTAssertEqual(t.description, "the start of it\u{2026}")
        XCTAssertTrue(t.descriptionCut)
    }

    func testNullAndMissingDescriptionKeepTheNote() throws {
        for extra in [#","note":"flaky","description":null"#, #","note":"flaky""#, #","note":"flaky","description":"""#,
                      #","note":"flaky","description":"  \n\n \t""#] {   // last: whitespace only (dch QA)
            let t = try XCTUnwrap(card(extra))
            XCTAssertTrue(t.description == nil || t.description == "", extra)
            let f = cardFields(t)
            XCTAssertEqual(f["Note"], "flaky", extra)
            XCTAssertTrue(f["Description"] == nil, extra)
        }
    }

    func testDescriptionIsCleanedAndCappedAt16KB() throws {
        let t = try XCTUnwrap(card(#","description":"a‮b\u0000c\n\#(String(repeating: "x", count: 20_000))""#))
        XCTAssertTrue(t.description?.hasPrefix("abc\nx") == true, "bidi and NUL dropped, the line break kept")
        XCTAssertEqual(t.description?.utf8.count, XrayMemory.maxBody)
        XCTAssertTrue(t.descriptionCut)
    }

    /// #2129 r2: a cut description says so on the card and in Copy, even when dch's text has no ellipsis.
    /// Red at round 1: the card showed the text alone (descriptionCut never shown).
    func testACutDescriptionIsMarkedOnTheCardAndInCopy() throws {
        let t = try XCTUnwrap(card(#","description":"the start of it","cut":true"#))
        XCTAssertEqual(cardFields(t)["Description"], "the start of it\n(cut at 16 KB)")
        XCTAssertTrue(XrayTaskCard.copyText(t, now: Date()).contains("Description: the start of it\n(cut at 16 KB)"))
    }

    /// cut:false (and no key) shows no mark. Red if the mark were added unconditionally.
    func testAWholeDescriptionHasNoCutMark() throws {
        for extra in [#","description":"all of it","cut":false"#, #","description":"all of it""#] {
            let t = try XCTUnwrap(card(extra))
            XCTAssertEqual(cardFields(t)["Description"], "all of it", extra)
            XCTAssertFalse(XrayTaskCard.copyText(t, now: Date()).contains(XrayTaskCard.cutMark), extra)
        }
    }

    /// The 16 KB cap here (dch sent no cut) marks it too. Red at round 1: no mark.
    func testTheLocalCapIsMarkedOnTheCard() throws {
        let t = try XCTUnwrap(card(#","description":"\#(String(repeating: "x", count: 20_000))""#))
        let shown = try XCTUnwrap(cardFields(t)["Description"])
        XCTAssertTrue(shown.hasSuffix("x\n" + XrayTaskCard.cutMark))
        XCTAssertEqual(shown.utf8.count, XrayMemory.maxBody + 1 + XrayTaskCard.cutMark.utf8.count)
        XCTAssertTrue(XrayTaskCard.copyText(t, now: Date()).hasSuffix("x\n" + XrayTaskCard.cutMark), "the description is the last field")
    }

    /// A follow delta that changes only the description is a changed line: it is decoded again, the rest is not.
    func testADeltaChangingOnlyTheDescriptionIsReparsed() {
        let a = row("1", "pending", extra: #","description":"one""#), b = row("1", "pending", extra: #","description":"two""#)
        var cache = XrayTasks.Cache()
        let lines = { (ls: [String]) in ls.map { Data($0.utf8) } }
        XCTAssertEqual(XrayTasks.parse(lines([header, a, row("2", "done"), done]), reusing: &cache).tasks.first?.description, "one")
        XCTAssertEqual(cache.parses, 2)
        let r = XrayTasks.parse(lines([header, b, row("2", "done"), done]), reusing: &cache)
        XCTAssertEqual(r.tasks.first?.description, "two")
        XCTAssertEqual(cache.parses, 3, "only the changed row")
    }
}
