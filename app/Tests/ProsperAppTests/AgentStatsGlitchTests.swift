import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2348: the Stats view's glitches, each on the pure function that decides it: the burn chart's capped key (G1, G3, G4)
/// and time order (G2), a session's shown name (G5), Ungrouped's totals (G6), one key per tier (G7, G9) with its
/// verdicts (G8's view side), the two capacity numbers' wording (G10). A fake runner only; no window, no kit command.
@MainActor
final class AgentStatsGlitchTests: XCTestCase {
    /// A session in AgentStatsTests.fixture's shape with these days (and no workers unless given).
    static func session(_ n: String, days: [(String, Double)], workers: String = "[]") -> String {
        let total = days.map(\.1).reduce(0, +)
        let byDay = days.map { #"{"day": "\#($0.0)", "points": \#($0.1)}"# }.joined(separator: ", ")
        return #"""
        "\#(n)": {"name": "\#(n)", "found": true, "ledger_project": null, "points": {"total": \#(total), "by_day": [\#(byDay)],
          "by_hour": [], "by_account": {"acct-a": \#(total)}}, "spend_usd": {"main": 1.0, "workers": 0.0},
          "output": {"entries_closed": null, "prs_merged": null, "points_per_closed_entry": null}, "workers": \#(workers),
          "waste": {"compactions": {"count": 0, "median_s": null, "p90_s": null}, "cache_expiry_rewrites_usd": 0.0, "workers_over_200k": 0, "ack_messages": 0}},
        """#
    }

    /// The fixture with extra sessions in front of "solo" and the given ungrouped list (and optional extra top keys).
    static func doc(adding sessions: [String], ungrouped: [String], top: String = "") throws -> AgentStatsDoc {
        let names = ungrouped.map { "\"\($0)\"" }.joined(separator: ", ")
        var json = AgentStatsTests.fixture
        for (a, b) in [(#""solo": {"name": "solo""#, sessions.joined() + #""solo": {"name": "solo""#),
                       (#""ungrouped": ["solo"],"#, #""ungrouped": [\#(names)],"# + top)] {
            XCTAssertEqual(json.components(separatedBy: a).count, 2, "fixture anchor: " + a)
            json = json.replacingOccurrences(of: a, with: b)
        }
        return try AgentStatsDoc.decode(Data(json.utf8))
    }

    // MARK: G2 burn days in time order

    func testBurnDaysAreInTimeOrderAcrossSessionsAndAYearEnd() throws {
        let d = try Self.doc(adding: [Self.session("a1", days: [("2026-12-02", 3)]),
                                      Self.session("b2", days: [("2026-11-30", 2), ("2026-12-03", 4)])],
                             ungrouped: ["a1", "b2", "solo"])
        let bars = AgentStatsTable.burn(d, .group(.ungrouped), hourly: false)
        XCTAssertEqual(bars.map(\.x), ["11-30", "12-02", "12-02", "12-03"], "each session's first day used to set the axis order")
        XCTAssertEqual(bars.map(\.part), ["b2", "a1", "solo", "b2"], "one day keeps its parts' order")
        let y = try Self.doc(adding: [Self.session("a1", days: [("2027-01-01", 1)]), Self.session("b2", days: [("2026-12-31", 1)])],
                             ungrouped: ["a1", "b2"])
        XCTAssertEqual(AgentStatsTable.burn(y, .group(.ungrouped), hourly: false).map(\.x), ["12-31", "01-01"],
                       "sorted on the full day, not its month-day")
        XCTAssertEqual(AgentStatsTable.burn(try AgentStatsDoc.decode(Data(AgentStatsTests.fixture.utf8)), .overview, hourly: false).map(\.x), ["12-01"],
                       "a group view as before")
    }

    // MARK: G1 the burn chart's key

    func testBurnSeriesKeysAtMostEightPartsAndSumsTheRestAsOther() {
        // 12 parts: p0 burns most; p10 and p11 tie and go by name
        var bars: [AgentStatsTable.BurnBar] = []
        for x in ["11-30", "12-01"] {
            for i in 0..<12 { bars.append((x, "p\(i)", Double(20 - min(i, 10)), "s:p\(i)")) }
        }
        let s = AgentStatsTable.burnSeries(bars)
        XCTAssertEqual(s.parts, ["p0", "p1", "p2", "p3", "p4", "p5", "p6", "p7", "Other"])
        XCTAssertEqual(s.bars.filter { $0.part == "Other" }.map(\.x), ["11-30", "12-01"], "one Other bar per time")
        XCTAssertEqual(s.bars.filter { $0.part == "Other" }.map(\.points), [43, 43], "p8..p11: 12 + 11 + 10 + 10")
        XCTAssertEqual(s.bars.map(\.points).reduce(0, +), bars.map(\.points).reduce(0, +), "no point lost")
        XCTAssertEqual(s.bars.map(\.x), s.bars.map(\.x).sorted(), "time order kept")
        XCTAssertEqual(AgentStatsTable.burnSeries(Array(bars.prefix(8))).parts, ["p0", "p1", "p2", "p3", "p4", "p5", "p6", "p7"],
                       "eight parts: no Other")
        XCTAssertEqual(AgentStatsTable.burnSeries(Array(bars.prefix(8))).bars.count, 8)
        let tie: [AgentStatsTable.BurnBar] = [("12-01", "zeta", 1, "s:zeta"), ("12-01", "alpha", 1, "s:alpha")]
        XCTAssertEqual(AgentStatsTable.burnSeries(tie).parts, ["alpha", "zeta"], "ties by name")
    }

    /// The screenshot's level: 98 ungrouped sessions key nine colours, none repeated, Other grey.
    func testANinetyEightSessionDrillInKeysNineColours() throws {
        let names = (0..<98).map { String(format: "s%02d", $0) }
        let d = try Self.doc(adding: names.enumerated().map { i, n in Self.session(n, days: [("2026-12-0\(1 + i % 3)", Double(i + 1))]) },
                             ungrouped: names)
        let s = AgentStatsTable.burnSeries(AgentStatsTable.burn(d, .group(.ungrouped), hourly: false))
        XCTAssertEqual(s.parts.count, 9)
        XCTAssertEqual(s.parts.first, "s97", "the most points first")
        XCTAssertEqual(s.parts.last, "Other")
        XCTAssertEqual(Set(s.bars.map(\.id)), Set(s.ids), "every bar's colour is in the key")
        let c = AgentStatsBurnChart.colours(s.ids)
        XCTAssertEqual(c.count, 9)
        XCTAssertEqual(Set(c.dropLast()).count, 8, "no colour repeats among the parts")
        XCTAssertEqual(c.last, .gray)
    }

    // MARK: #2355 series keyed by row id

    /// Two sessions that show the same name (same title, or the same first 8 characters of a UUID) stay two series.
    func testSameShownNameStaysTwoSeriesWithTwoColours() throws {
        let a = "00000000-0000-4000-8000-000000000001", b = "00000000-0000-4000-8000-0000000000ff"
        let d = try Self.doc(adding: [Self.session(a, days: [("2026-12-01", 5)]), Self.session(b, days: [("2026-12-01", 3)])],
                             ungrouped: [a, b])
        // same title for both
        var titled = AgentStatsTable.burnSeries(AgentStatsTable.burn(d, .group(.ungrouped), hourly: false, name: { _ in "api" }))
        XCTAssertEqual(titled.parts, ["api", "api"], "two key entries, the same label")
        XCTAssertEqual(titled.ids, ["s:" + a, "s:" + b])
        XCTAssertEqual(titled.bars.count, 2)
        XCTAssertEqual(Set(titled.bars.map(\.id)).count, 2)
        XCTAssertTrue(Set(AgentStatsBurnChart.colours(titled.ids)).count == 2, "two colours")
        // no titles: both show "00000000" plus an ellipsis
        titled = AgentStatsTable.burnSeries(AgentStatsTable.burn(d, .group(.ungrouped), hourly: false,
                                                                 name: { AgentStatsTable.displayName($0, titles: [:]) }))
        XCTAssertEqual(titled.parts, ["00000000\u{2026}", "00000000\u{2026}"])
        XCTAssertEqual(titled.ids.count, 2)
    }

    /// The fold keys by id too: nine same-label sessions give eight series and Other, no point lost.
    func testSameLabelSeriesFoldIntoOtherByRowId() {
        var bars: [AgentStatsTable.BurnBar] = []
        for i in 0..<10 { bars.append(("12-01", "api", Double(20 - i), "s:\(i)")) }
        let s = AgentStatsTable.burnSeries(bars)
        XCTAssertEqual(s.ids, (0..<8).map { "s:\($0)" } + [AgentStatsTable.otherID])
        XCTAssertEqual(s.parts.count, 9)
        XCTAssertEqual(s.bars.filter { $0.id == AgentStatsTable.otherID }.map(\.points), [12 + 11])
        XCTAssertEqual(s.bars.map(\.points).reduce(0, +), bars.map(\.points).reduce(0, +))
    }

    /// The overview keys two groups with one name apart, by index.
    func testGroupsAreKeyedByIndex() throws {
        let d = try AgentStatsDoc.decode(Data(AgentStatsTests.fixture.utf8))
        let ids = AgentStatsTable.burn(d, .overview, hourly: false).map(\.id)
        XCTAssertTrue(ids.allSatisfy { $0.hasPrefix("g:") }, "a group's series is its row id")
    }

    // MARK: G5 shown names

    func testAUUIDNameShowsItsTitleElseAShortId() throws {
        let id = "00000000-0000-4000-8000-000000000001", other = "00000000-0000-4000-8000-0000000000ff"
        XCTAssertEqual(AgentStatsTable.displayName(id, titles: [id: "api"]), "api")
        XCTAssertEqual(AgentStatsTable.displayName(other, titles: [id: "api"]), "00000000\u{2026}")
        XCTAssertEqual(AgentStatsTable.displayName("api-qa", titles: [:]), "api-qa", "a name, as written")
        XCTAssertEqual(AgentStatsTable.displayName("00000000-zz", titles: [:]), "00000000-zz", "not a UUID: as written")

        var a = AgentSession(key: AgentSessionKey(dir: "/Users/example/sock", name: "api"), alias: "", activity: 1, state: .idle, agents: 0)
        a.claudeSessionID = id
        var b = AgentSession(key: AgentSessionKey(dir: "/Users/example/sock", name: "web"), alias: "Web app", activity: 1, state: .idle, agents: 0)
        b.claudeSessionID = other
        let c = AgentSession(key: AgentSessionKey(dir: "/Users/example/sock", name: "ops"), alias: "", activity: 1, state: .idle, agents: 0)
        XCTAssertEqual(AgentStatsRequest.titles(sessions: [a, b, c]), [id: "api", other: "Web app"], "no Claude id: none")

        let d = try Self.doc(adding: [Self.session(id, days: [("2026-12-01", 5)]), Self.session(other, days: [("2026-12-02", 1)])],
                             ungrouped: [id, other, "solo"])
        let m = AgentStatsModel(level: .group(.ungrouped), groups: [], tool: "/x/spend-report.py",
                                runner: AgentStatsTests.FakeRunner(.success(Data())), titles: [id: "api"])
        XCTAssertEqual(AgentStatsTable.children(d, .group(.ungrouped), name: m.displayName).map(\.name), ["api", "00000000\u{2026}", "solo"])
        XCTAssertEqual(AgentStatsTable.children(d, .group(.ungrouped), name: m.displayName).map(\.target),
                       [.session(.ungrouped, id), .session(.ungrouped, other), .session(.ungrouped, "solo")], "drills by the document's name")
        XCTAssertEqual(Set(AgentStatsTable.burn(d, .group(.ungrouped), hourly: false, name: m.displayName).map(\.part)),
                       ["api", "00000000\u{2026}", "solo"])
        XCTAssertEqual(AgentStatsLevel.session(.ungrouped, id).crumbs(named: m.displayName).map(\.title), ["All sessions", "Ungrouped", "api"])
    }

    // MARK: G6 Ungrouped's totals

    static let ungroupedTotals = #""ungrouped_totals": {"points": {"total": 9.0, "by_day": [{"day": "2026-12-02", "points": 9.0}], "by_hour": [], "by_account": {"acct-a": 9.0}}, "spend_usd": {"main": 15.0, "workers": 2.0}, "output": {"entries_closed": 1, "prs_merged": 1, "points_per_closed_entry": 9.0}, "workers": [], "waste": {"compactions": {"count": 3, "median_s": null, "p90_s": null}, "cache_expiry_rewrites_usd": 0.5, "workers_over_200k": 0, "ack_messages": 0}},"#

    func testTheUngroupedRowCarriesItsTotals() throws {
        let d = try Self.doc(adding: [], ungrouped: ["solo"], top: Self.ungroupedTotals)
        XCTAssertEqual(d.ungroupedTotals?.points.total, 9)
        let u = try XCTUnwrap(AgentStatsTable.children(d, .overview).first { $0.id == "ungrouped" })
        XCTAssertEqual(u.points, 9)
        XCTAssertEqual(u.spend, 17)
        XCTAssertEqual(u.closed, 1)
        XCTAssertEqual(u.compactions, 3)
        XCTAssertEqual(u.rewrites, 0.5)
        XCTAssertEqual(u.capacityShare, 0.045, "window points of 200")
        XCTAssertTrue(u.dimmed)
        XCTAssertEqual(u.note, "1 session")
        XCTAssertEqual(u.target, .group(.ungrouped))
        XCTAssertEqual(AgentStatsSort().apply(AgentStatsTable.children(d, .overview)).map(\.name),
                       ["Alpha", "Beta", "Ungrouped", "Unattributed"], "still dimmed and last")
        XCTAssertEqual(AgentStatsTable.kpis(d, .group(.ungrouped)).map(\.title).prefix(3), ["Week used (all accounts)", "Points", "Spend"])
        XCTAssertFalse(AgentStatsTable.waste(d, .group(.ungrouped)).isEmpty, "its waste too")

        // beside week-based groups its window points are no comparable share (as Unattributed's)
        let weekly = AgentStatsTests.fixture
            .replacingOccurrences(of: #""members": ["ops"], "#, with: #""members": ["ops"], "week_points": 1.0, "#)
            .replacingOccurrences(of: #""ungrouped": ["solo"],"#, with: #""ungrouped": ["solo"],"# + Self.ungroupedTotals)
        let w = try AgentStatsDoc.decode(Data(weekly.utf8))
        XCTAssertTrue(AgentStatsTable.children(w, .overview).first { $0.id == "ungrouped" }?.capacityShare == nil)
        XCTAssertEqual(AgentStatsTable.children(w, .overview).first { $0.id == "ungrouped" }?.points, 9)

        let old = try AgentStatsDoc.decode(Data(AgentStatsTests.fixture.utf8))   // an older kit: no ungrouped_totals, the count only
        XCTAssertTrue(old.ungroupedTotals == nil)
        XCTAssertTrue(AgentStatsTable.children(old, .overview).first { $0.id == "ungrouped" }?.points == nil)
    }

    // MARK: G7, G8, G9 tiers

    func testTierKeyIsOneSpellingPerTier() {
        let rows: [(String, String)] = [
            ("claude-opus-5-5/low", "opus/low"), ("opus-5.5/low", "opus/low"), ("opus/low", "opus/low"),
            ("opus/10", "opus"), ("Opus-5.5/Medium", "opus/medium"), ("sonnet/medium", "sonnet/medium"),
            ("claude-sonnet-4-5-20250929/high", "sonnet/high"), ("haiku", "haiku"), ("claude-haiku-4-5", "haiku"),
            ("opus/xhigh", "opus/xhigh"), ("fable-1/max", "fable/max"),
            ("claude-code-guide", "claude-code-guide"), ("web-fetch", "web-fetch"), ("?", "?"), ("main", "main"),
            ("opusx/low", "opusx/low"), ("general-purpose", "general-purpose"),
        ]
        for (raw, key) in rows { XCTAssertEqual(AgentStatsTable.tierKey(raw), key, raw) }
        XCTAssertTrue(rows.map { AgentStatsTable.tierKey($0.0) }.allSatisfy { $0.count <= 17 }, "G9: model tiers are short keys")
    }

    func testTiersMergeAcrossSpellingsWithTheirVerdicts() throws {
        let workers = #"""
        [{"tier": "claude-opus-5-5/low", "count": 2, "usd": 1.5, "reviews": {"pass": 0, "fail": 0}},
         {"tier": "haiku", "count": 1, "usd": null, "reviews": {"pass": 0, "fail": 0}},
         {"tier": "opus-5.5/low", "count": 1, "usd": 0.5, "reviews": {"pass": 1, "fail": 0}},
         {"tier": "opus/10", "count": 1, "usd": 2.0, "reviews": {"pass": 0, "fail": 0}},
         {"tier": "opus/low", "count": 0, "usd": 0.0, "reviews": {"pass": 2, "fail": 1}},
         {"tier": "claude-haiku-4-5", "count": 1, "usd": 0.25, "reviews": {"pass": 0, "fail": 0}},
         {"tier": "web-fetch", "count": 1, "usd": 0.1, "reviews": {"pass": 0, "fail": 0}}]
        """#
        let d = try Self.doc(adding: [Self.session("api-qa", days: [("2026-12-01", 1)], workers: workers)], ungrouped: ["api-qa", "solo"])
        let t = try XCTUnwrap(d.sessions["api-qa"]).totals
        let w = AgentStatsTable.workers(t)
        XCTAssertEqual(w.map(\.tier), ["haiku", "opus", "opus/low", "web-fetch"])
        let low = try XCTUnwrap(w.first { $0.tier == "opus/low" })
        XCTAssertEqual(low.count, 3)
        XCTAssertEqual(low.usd, 2.0)
        XCTAssertEqual(low.reviews, .init(pass: 3, fail: 1), "the verdicts of every spelling")
        XCTAssertTrue(w.first { $0.tier == "haiku" }?.usd == nil, "a null spend part: null, never zero")
        XCTAssertEqual(w.first { $0.tier == "haiku" }?.count, 2)
        XCTAssertEqual(AgentStatsTable.tierSpend(t).map(\.tier), ["opus", "opus/low", "web-fetch"])
        XCTAssertEqual(AgentStatsTable.tierReviews(t), [.init(tier: "opus/low", series: "Pass", value: 3),
                                                       .init(tier: "opus/low", series: "Fail", value: 1)])

        let big = #"[{"tier": "opus/low", "count": 9223372036854775807, "usd": 1.0, "reviews": {"pass": 0, "fail": 0}}, {"tier": "opus-5.5/low", "count": 1, "usd": 1.0, "reviews": {"pass": 0, "fail": 0}}]"#
        let o = try Self.doc(adding: [Self.session("api-qa", days: [("2026-12-01", 1)], workers: big)], ungrouped: ["api-qa", "solo"])
        XCTAssertEqual(AgentStatsTable.workers(try XCTUnwrap(o.sessions["api-qa"]).totals).first?.count, Int.max, "an overflow stops at Int.max")
    }

    // MARK: G10 the two capacity numbers

    func testWeekUsedAndWindowPointsSayWhatEachCounts() throws {
        let k = AgentStatsTable.kpis(try AgentStatsDoc.decode(Data(AgentStatsTests.fixture.utf8)), .overview)
        XCTAssertEqual(k.first, .init(title: "Week used", value: "120", detail: "of 200 this reset week (2 account-weeks)"))
        XCTAssertEqual(k.dropFirst().first, .init(title: "Points", value: "42.5", detail: "whole window \u{00B7} 21% of one week's capacity"))
    }
}
