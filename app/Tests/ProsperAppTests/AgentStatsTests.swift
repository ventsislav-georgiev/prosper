import AppKit
import ProsperTerminal
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2303: the Stats view's decode, navigation, group membership, sort, kit argv and loader, and one hosted window row.
/// A fake runner only: no kit command runs; the window is never shown and no event is posted.
@MainActor
final class AgentStatsTests: XCTestCase {
    /// The shape kit lib/spend/stats.py prints (schema 1): `total()` for totals, each group and each session (inline,
    /// after name/found/ledger_project); a group without a ledger project has null outputs; NaN rounds to null.
    nonisolated static let fixture = #"""
    {
     "schema": 1,
     "window": {"since": "2026-11-25T10:00:00+02:00", "until": "2026-12-02T10:00:00+02:00"},
     "totals": {"points": {"total": 42.5, "by_day": [{"day": "2026-12-01", "points": 30.0}, {"day": "2026-12-02", "points": 12.5}],
                "by_hour": [{"hour": "2026-12-02 09:00", "points": 12.5}], "by_account": {"acct-a": 40.0, "unlabeled-1": 2.5}},
                "spend_usd": {"main": 100.0, "workers": 23.5},
                "output": {"entries_closed": 5, "prs_merged": 4, "points_per_closed_entry": 8.5},
                "workers": [{"tier": "?", "count": 0, "usd": 0.0, "reviews": {"pass": 1, "fail": 0}},
                            {"tier": "haiku", "count": 1, "usd": null, "reviews": {"pass": 0, "fail": 0}},
                            {"tier": "opus/medium", "count": 3, "usd": 20.0, "reviews": {"pass": 2, "fail": 1}},
                            {"tier": "sonnet/low", "count": 2, "usd": 3.5, "reviews": {"pass": 0, "fail": 2}}],
                "waste": {"compactions": {"count": 2, "median_s": 30.0, "p90_s": 50.0}, "cache_expiry_rewrites_usd": 1.25,
                          "workers_over_200k": 1, "ack_messages": 7}},
     "groups": [
      {"name": "Alpha", "members": ["api", "web"], "totals": {"points": {"total": 30.0, "by_day": [{"day": "2026-12-01", "points": 30.0}],
        "by_hour": [], "by_account": {"acct-a": 30.0}}, "spend_usd": {"main": 80.0, "workers": 20.0},
        "output": {"entries_closed": 4, "prs_merged": 3, "points_per_closed_entry": 7.5}, "workers": [],
        "waste": {"compactions": {"count": 0, "median_s": null, "p90_s": null}, "cache_expiry_rewrites_usd": 0.0, "workers_over_200k": 0, "ack_messages": 0}}},
      {"name": "Beta", "members": ["ops"], "totals": {"points": {"total": 2.0, "by_day": [], "by_hour": [], "by_account": {}},
        "spend_usd": {"main": 5.0, "workers": 0.0},
        "output": {"entries_closed": null, "prs_merged": null, "points_per_closed_entry": null}, "workers": [],
        "waste": {"compactions": {"count": 0, "median_s": null, "p90_s": null}, "cache_expiry_rewrites_usd": 0.0, "workers_over_200k": 0, "ack_messages": 0}}}
     ],
     "sessions": {
      "api": {"name": "api", "found": true, "ledger_project": "acme", "points": {"total": 20.0, "by_day": [{"day": "2026-12-01", "points": 20.0}],
        "by_hour": [], "by_account": {"acct-a": 20.0}}, "spend_usd": {"main": 50.0, "workers": 20.0},
        "output": {"entries_closed": 3, "prs_merged": 2, "points_per_closed_entry": 6.6667},
        "workers": [{"tier": "opus/medium", "count": 3, "usd": 20.0, "reviews": {"pass": 2, "fail": 1}}],
        "waste": {"compactions": {"count": 2, "median_s": 30.0, "p90_s": 50.0}, "cache_expiry_rewrites_usd": 1.25, "workers_over_200k": 1, "ack_messages": 7}},
      "web": {"name": "web", "found": true, "ledger_project": null, "points": {"total": 10.0, "by_day": [{"day": "2026-12-01", "points": 10.0}],
        "by_hour": [], "by_account": {"acct-a": 10.0}}, "spend_usd": {"main": 30.0, "workers": 0.0},
        "output": {"entries_closed": null, "prs_merged": null, "points_per_closed_entry": null}, "workers": [],
        "waste": {"compactions": {"count": 0, "median_s": null, "p90_s": null}, "cache_expiry_rewrites_usd": 0.0, "workers_over_200k": 0, "ack_messages": 0}},
      "ops": {"name": "ops", "found": false, "ledger_project": null, "points": {"total": 2.0, "by_day": [], "by_hour": [], "by_account": {}},
        "spend_usd": {"main": 5.0, "workers": 0.0},
        "output": {"entries_closed": null, "prs_merged": null, "points_per_closed_entry": null}, "workers": [],
        "waste": {"compactions": {"count": 0, "median_s": null, "p90_s": null}, "cache_expiry_rewrites_usd": 0.0, "workers_over_200k": 0, "ack_messages": 0}},
      "solo": {"name": "solo", "found": true, "ledger_project": null, "points": {"total": 9.0, "by_day": [{"day": "2026-12-02", "points": 9.0}],
        "by_hour": [], "by_account": {"acct-a": 9.0}}, "spend_usd": {"main": 15.0, "workers": 0.0},
        "output": {"entries_closed": null, "prs_merged": null, "points_per_closed_entry": null}, "workers": [],
        "waste": {"compactions": {"count": 0, "median_s": null, "p90_s": null}, "cache_expiry_rewrites_usd": 0.0, "workers_over_200k": 0, "ack_messages": 0}}
     },
     "ungrouped": ["solo"],
     "unattributed": {"points": 1.5},
     "capacity": {"account_weeks": 2, "week_points_used": 120.0, "resets": [{"label": "acct-a", "at": "2026-12-05T10:00:00+02:00"}, {"label": "unlabeled-1", "at": null}]}
    }
    """#

    func doc() throws -> AgentStatsDoc { try AgentStatsDoc.decode(Data(Self.fixture.utf8)) }

    final class FakeRunner: AgentStatsRunning, @unchecked Sendable {
        var answer: Result<Data, Error>
        var argvs: [[String]] = []
        init(_ answer: Result<Data, Error>) { self.answer = answer }
        func run(_ argv: [String]) async throws -> Data {
            argvs.append(argv)
            return try answer.get()
        }
    }

    func waitLoaded(_ m: AgentStatsModel) async {
        for _ in 0..<200 where m.phase == .loading { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    // MARK: decode

    func testDecodesStatsPyShape() throws {
        let d = try doc()
        XCTAssertEqual(d.schema, 1)
        XCTAssertEqual(d.totals.points.total, 42.5)
        XCTAssertEqual(d.totals.spendUsd.total, 123.5)
        XCTAssertEqual(d.totals.output.entriesClosed, 5)
        XCTAssertEqual(d.totals.points.byAccount["unlabeled-1"], 2.5)
        XCTAssertEqual(d.groups.map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(d.groups[0].members, ["api", "web"])
        XCTAssertNil(d.groups[1].totals.output.pointsPerClosedEntry, "no ledger project: null outputs")
        let api = try XCTUnwrap(d.sessions["api"])
        XCTAssertEqual(api.ledgerProject, "acme")
        XCTAssertEqual(api.totals.points.total, 20, "a session's total() keys sit inline beside its name")
        XCTAssertEqual(api.totals.workers.first?.reviews, .init(pass: 2, fail: 1))
        XCTAssertEqual(api.totals.waste.compactions.medianS, 30)
        XCTAssertFalse(try XCTUnwrap(d.sessions["ops"]).found)
        XCTAssertEqual(d.ungrouped, ["solo"])
        XCTAssertEqual(d.unattributed.points, 1.5)
        XCTAssertEqual(d.capacity.accountWeeks, 2)
        XCTAssertEqual(d.capacity.resets.map(\.at), ["2026-12-05T10:00:00+02:00", nil])
    }

    func testOtherSchemaIsRefused() {
        let two = Self.fixture.replacingOccurrences(of: #""schema": 1"#, with: #""schema": 2"#)
        XCTAssertThrowsError(try AgentStatsDoc.decode(Data(two.utf8))) {
            XCTAssertEqual($0 as? AgentStatsDoc.DecodeError, .schema(2))
        }
    }

    func testKPIsLeaveOutWhatTheDocumentLacks() throws {
        let d = try doc()
        XCTAssertEqual(AgentStatsTable.kpis(d, .overview).map(\.title),
                       ["Week used", "Points", "Spend", "Entries closed", "PRs merged", "Points per entry"])
        XCTAssertEqual(AgentStatsTable.kpis(d, .group(.named("Beta"))).map(\.title), ["Week used (all accounts)", "Points", "Spend"],
                       "null outputs: left out; #2304: a group shows the week used beside its points; n2: as all accounts'")
        XCTAssertEqual(AgentStatsTable.kpis(d, .session(nil, "api")).first?.title, "Points", "a session: no capacity block")
        XCTAssertEqual(AgentStatsTable.kpis(d, .group(.ungrouped)), [], "no totals for Ungrouped: nothing invented")
        XCTAssertEqual(AgentStatsTable.kpis(d, .overview).first?.value, "120")
    }

    // MARK: phase 2 (#2304)

    func testDecodesWorkersByTier() throws {
        let w = try doc().totals.workers
        XCTAssertEqual(w.map(\.tier), ["?", "haiku", "opus/medium", "sonnet/low"], "stats.py's tiers() order")
        XCTAssertEqual(w.map(\.count), [0, 1, 3, 2])
        XCTAssertEqual(w.map(\.usd), [0, nil, 20, 3.5], "a non-finite usd rounds to null")
        XCTAssertEqual(w[3].reviews, .init(pass: 0, fail: 2))
        XCTAssertEqual(w[0].reviews, .init(pass: 1, fail: 0), "a review of a tier with no run in the window")
    }

    func testWhatEachLevelShows() throws {
        let d = try doc()
        let levels: [AgentStatsLevel] = [.overview, .group(.named("Alpha")), .group(.ungrouped), .session(.named("Alpha"), "api")]
        XCTAssertEqual(levels.map(AgentStatsTable.showsCapacity), [true, true, true, false],
                       "the group comparison and a group: capacity share and resets")
        XCTAssertEqual(levels.map(AgentStatsTable.showsTiers), [true, false, false, true], "the overview and a session: tier charts")
        XCTAssertTrue(AgentStatsTableView.numberColumns.contains(.capacityShare))
        XCTAssertEqual(levels.map { !AgentStatsTable.waste(d, $0).isEmpty }, [true, true, false, true],
                       "#2305: waste at every level with totals")
    }

    /// h1: a level holds each section once, each from its own totals: a session's Workers are its tiers, never the
    /// overview's beside them; Waste likewise.
    func testEachLevelHoldsEachSectionOnceFromItsOwnTotals() throws {
        let d = try doc()
        typealias S = AgentStatsTable.Section
        func ids(_ l: AgentStatsLevel) -> [String] { AgentStatsTable.sections(d, l).map(\.id) }
        let api = try XCTUnwrap(d.sessions["api"]).totals
        let session = AgentStatsLevel.session(.named("Alpha"), "api")
        XCTAssertEqual(ids(session), ["accounts", "workers", "waste"], "one Workers, one Waste")
        let sec = AgentStatsTable.sections(d, session)
        XCTAssertEqual(sec.filter { if case .workers = $0 { true } else { false } }, [S.workers(api)], "the session's tiers")
        XCTAssertNotEqual(api.workers, d.totals.workers, "precondition: the overview's tiers differ")
        XCTAssertEqual(sec.last, .waste(AgentStatsTable.waste(d, session)))
        XCTAssertEqual(AgentStatsTable.waste(d, session)[0].value, "2 \u{00B7} median 30 s \u{00B7} p90 50 s")
        XCTAssertEqual(ids(.overview), ["table", "resets", "workers", "waste"])
        XCTAssertEqual(AgentStatsTable.sections(d, .overview)[2], .workers(d.totals))
        XCTAssertEqual(ids(.group(.named("Alpha"))), ["table", "resets", "waste"])
        XCTAssertEqual(AgentStatsTable.sections(d, .group(.named("Alpha"))).last, .waste(AgentStatsTable.waste(d, .group(.named("Alpha")))))
        XCTAssertEqual(ids(.group(.ungrouped)), ["table", "resets"], "no totals: no waste")
        XCTAssertEqual(ids(.session(nil, "gone")), ["none"], "a session the document lacks: no overview numbers in its place")
        for l in [AgentStatsLevel.overview, .group(.named("Alpha")), .group(.ungrouped), session] {
            XCTAssertEqual(Set(ids(l)).count, ids(l).count, "no id twice in one scroll layout: \(l)")
        }
    }

    func testTierChartSeries() throws {
        let d = try doc()
        XCTAssertEqual(AgentStatsTable.tierSpend(d.totals), [.init(tier: "opus/medium", series: "Spend", value: 20),
                                                             .init(tier: "sonnet/low", series: "Spend", value: 3.5)],
                       "no spend (reviews only) or null spend: no bar")
        XCTAssertEqual(AgentStatsTable.tierReviews(d.totals), [.init(tier: "?", series: "Pass", value: 1),
                                                               .init(tier: "opus/medium", series: "Pass", value: 2),
                                                               .init(tier: "opus/medium", series: "Fail", value: 1),
                                                               .init(tier: "sonnet/low", series: "Fail", value: 2)])
        let api = try XCTUnwrap(d.sessions["api"]).totals
        XCTAssertEqual(AgentStatsTable.tierSpend(api).map(\.value), [20], "a session's own tiers")
        XCTAssertEqual(AgentStatsTable.tierReviews(try XCTUnwrap(d.sessions["web"]).totals), [], "no workers: no bars")
    }

    func testCapacityShareAndResetsAsRead() throws {
        let d = try doc()   // 2 account-weeks: 200 points of capacity
        let over = AgentStatsTable.children(d, .overview)
        XCTAssertEqual(over.map(\.capacityShare), [0.15, 0.01, nil, 0.0075], "Alpha 30, Beta 2, Ungrouped none, Unattributed 1.5")
        XCTAssertEqual(AgentStatsTable.children(d, .group(.named("Alpha"))).map(\.capacityShare), [0.1, 0.05])
        XCTAssertEqual(AgentStatsTable.children(d, .group(.ungrouped)).map(\.capacityShare), [0.045])
        let none = AgentStatsDoc.Capacity(accountWeeks: 0, weekPointsUsed: nil, resets: [])
        XCTAssertNil(AgentStatsTable.share(5, none), "no capacity: no share")
        XCTAssertNil(AgentStatsTable.share(nil, d.capacity))
        let r = AgentStatsTable.resets(d, timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(r.map(\.label), ["acct-a", "unlabeled-1"])
        XCTAssertEqual(r.map(\.at), ["Sat 5 Dec, 08:00", "no reading"])
        let g = AgentStatsTable.kpis(d, .group(.named("Alpha")))
        XCTAssertEqual(g.first, .init(title: "Week used (all accounts)", value: "120", detail: "of 200 this reset week (2 account-weeks)"))
        XCTAssertEqual(g[1].detail, "whole window \u{00B7} 15% of one week's capacity")
        var s = AgentStatsSort()
        s.click(.capacityShare)
        XCTAssertEqual(s.apply(over).map(\.name), ["Alpha", "Beta", "Ungrouped", "Unattributed"], "blanks and dimmed last")
        XCTAssertEqual(AgentStatsTable.percent(0.0075), "1%")
    }

    // MARK: exact capacity points (#2423)

    private func docWithCapacity(_ cap: String) throws -> AgentStatsDoc {
        let old = #""capacity": {"account_weeks": 2, "#
        XCTAssertTrue(Self.fixture.contains(old))
        return try AgentStatsDoc.decode(Data(Self.fixture.replacingOccurrences(of: old, with: #""capacity": {"# + cap + ", ").utf8))
    }

    func testCapacityPointsReplaceTheRoundedAccountWeeks() throws {
        let d = try docWithCapacity(#""account_weeks": 3, "capacity_points": 277.0"#)
        XCTAssertEqual(d.capacity.capacityPoints, 277)
        XCTAssertEqual(AgentStatsTable.share(138.5, d.capacity), 0.5, "277, not 300")
        let k = AgentStatsTable.kpis(d, .overview).first
        XCTAssertEqual(k?.detail, "of 277 this reset week (3 account-weeks)")
        XCTAssertEqual(k?.value, "120")
    }

    func testAnOlderKitWithoutCapacityPointsKeepsAccountWeeksTimes100() throws {
        let d = try doc()
        XCTAssertTrue(d.capacity.capacityPoints == nil)
        XCTAssertEqual(d.capacity.points, 200)
        XCTAssertEqual(AgentStatsTable.kpis(d, .overview).first?.detail, "of 200 this reset week (2 account-weeks)")
    }

    func testOneSmallSeatRoundingToZeroAccountWeeksStillHasAShare() throws {
        let d = try docWithCapacity(#""account_weeks": 0, "capacity_points": 15.4"#)
        XCTAssertEqual(AgentStatsTable.share(7.7, d.capacity), 0.5)
        XCTAssertEqual(AgentStatsTable.kpis(d, .overview).first?.detail, "of 15.4 this reset week", "no (0 account-weeks)")
    }

    // MARK: QA return and week points (#2323)

    /// The fixture as a kit with #2322 prints it: each group's qa_return() keys beside its totals. Alpha: 20 points in
    /// the current reset week (30 in the window), $10 of QA, 3 defects; Beta: no QA member, so no rate.
    static let weekFixture = fixture
        .replacingOccurrences(of: #"{"name": "Alpha", "members": ["api", "web"], "#, with: #"{"name": "Alpha", "members": ["api", "web"], "week_points": 20.0, "qa_spend": 10.0, "qa_share": 0.1, "defects": {"count": 3, "fail_reviews": 1, "qa_findings": 2}, "defects_per_100_usd_qa": 30.0, "#)
        .replacingOccurrences(of: #"{"name": "Beta", "members": ["ops"], "#, with: #"{"name": "Beta", "members": ["ops"], "week_points": 1.0, "qa_spend": 0.0, "qa_share": 0.0, "defects": {"count": 2, "fail_reviews": 2, "qa_findings": 0}, "defects_per_100_usd_qa": null, "#)

    func testDecodesQAReturnKeysAndAnOlderKitWithout() throws {
        XCTAssertNotEqual(Self.weekFixture, Self.fixture)
        let g = try AgentStatsDoc.decode(Data(Self.weekFixture.utf8)).groups
        XCTAssertEqual(g.map(\.weekPoints), [20, 1])
        XCTAssertEqual(g.map(\.qaSpend), [10, 0])
        XCTAssertEqual(g.map(\.qaShare), [0.1, 0])
        XCTAssertEqual(g[0].defects, .init(count: 3, failReviews: 1, qaFindings: 2))
        XCTAssertEqual(g.map(\.defectsPer100UsdQa), [30, nil], "no QA spend: null rate")
        let old = try doc().groups   // the fixture without the keys: an older kit
        XCTAssertEqual(old.map(\.weekPoints), [nil, nil])
        XCTAssertEqual(old.map(\.defects), [nil, nil])
        XCTAssertEqual(old.map(\.qaSpend) + old.map(\.qaShare) + old.map(\.defectsPer100UsdQa), [nil, nil, nil, nil, nil, nil])
    }

    func testQAReturnAtTheGroupComparisonAndAGroup() throws {
        let d = try AgentStatsDoc.decode(Data(Self.weekFixture.utf8))
        let over = AgentStatsTable.children(d, .overview)
        XCTAssertEqual(over.map(\.qaReturn), [30, nil, nil, nil], "Alpha's rate; Beta has no QA spend; Ungrouped and Unattributed none")
        let cols = AgentStatsTableView.columns(over)
        XCTAssertEqual(cols, [.points, .spend, .closed, .prs, .perClosed, .capacityShare, .qaReturn, .compactions, .rewrites])
        XCTAssertEqual(AgentStatsColumn.qaReturn.title, "QA return")
        XCTAssertEqual(over.map(AgentStatsTableView.qaReturnText), ["30.0", nil, nil, nil], "nil: the cell's dash, never 0")
        XCTAssertEqual(AgentStatsTableView.qaReturnLabel(over[0]), "QA return 30.0 defects per 100 dollars of QA")
        XCTAssertEqual(AgentStatsTableView.qaReturnLabel(over[1]), "QA return none")
        var s = AgentStatsSort()
        s.click(.qaReturn)
        XCTAssertEqual(s.apply(over).map(\.name), ["Alpha", "Beta", "Ungrouped", "Unattributed"])
        XCTAssertEqual(AgentStatsTable.kpis(d, .group(.named("Alpha"))).last,
                       .init(title: "QA return", value: "30.0", detail: "defects / $100 QA (3 defects, $10.00) \u{00B7} 10% of spend"))
        XCTAssertEqual(AgentStatsTable.kpis(d, .group(.named("Beta"))).last, .init(title: "QA return", value: "2 defects", detail: "no QA spend"))
        XCTAssertFalse(AgentStatsTable.kpis(d, .overview).map(\.title).contains("QA return"), "the overview compares groups in the table")
        XCTAssertFalse(AgentStatsTable.kpis(d, .session(.named("Alpha"), "api")).map(\.title).contains("QA return"))
        XCTAssertEqual(AgentStatsTableView.columns(AgentStatsTable.children(d, .group(.named("Alpha")))), AgentStatsTableView.numberColumns,
                       "sessions carry no QA return: no column of dashes")
        // an older kit: no column, no KPI, the table and strip as before
        let old = try doc()
        XCTAssertEqual(AgentStatsTableView.columns(AgentStatsTable.children(old, .overview)), AgentStatsTableView.numberColumns)
        XCTAssertEqual(AgentStatsTable.kpis(old, .group(.named("Alpha"))).map(\.title),
                       ["Week used (all accounts)", "Points", "Spend", "Entries closed", "PRs merged", "Points per entry"])
    }

    func testCapacityShareFromWeekPointsElseTheWindow() throws {
        let d = try AgentStatsDoc.decode(Data(Self.weekFixture.utf8))   // 200 points of capacity
        XCTAssertEqual(AgentStatsTable.children(d, .overview).map(\.capacityShare), [0.1, 0.005, nil, nil],
                       "Alpha 20 and Beta 1 week points, not 30 and 2 in the window; Unattributed carries no week split: a dash, not its window points")
        XCTAssertEqual(AgentStatsTable.children(d, .group(.named("Alpha"))).map(\.capacityShare), [0.1, 0.05], "sessions: the window")
        XCTAssertEqual(AgentStatsTable.kpis(d, .group(.named("Alpha")))[1], .init(title: "Points", value: "30.0", detail: "20.0 this week \u{00B7} 10% of capacity"))
        let old = try doc()   // an older kit: the window's points, as before
        XCTAssertEqual(AgentStatsTable.children(old, .overview).map(\.capacityShare), [0.15, 0.01, nil, 0.0075])
        XCTAssertEqual(AgentStatsTable.kpis(old, .group(.named("Alpha")))[1].detail, "whole window \u{00B7} 15% of one week's capacity")
    }

    // MARK: phase 3 (#2305)

    func testWasteAtEachLevelAsRead() throws {
        let d = try doc()
        func lines(_ l: AgentStatsLevel) -> [String] { AgentStatsTable.waste(d, l).map { $0.title + ": " + $0.value } }
        XCTAssertEqual(lines(.overview), ["Compactions: 2 \u{00B7} median 30 s \u{00B7} p90 50 s",
                                          "Cache rewrites after idle gaps: $1.25 \u{00B7} 1.0% of spend",
                                          "Workers past 200k peak context: 1",
                                          "Courtesy-only messages: 7"], "1.25 of 123.5 spend")
        XCTAssertEqual(lines(.group(.named("Alpha"))), ["Compactions: 0", "Cache rewrites after idle gaps: $0.00 \u{00B7} 0.0% of spend",
                                                       "Workers past 200k peak context: 0", "Courtesy-only messages: 0"],
                       "null durations: left out, not shown as 0 s")
        XCTAssertEqual(lines(.session(.named("Alpha"), "api"))[1], "Cache rewrites after idle gaps: $1.25 \u{00B7} 1.8% of spend",
                       "the session's own spend (70)")
        XCTAssertEqual(lines(.session(nil, "web"))[0], "Compactions: 0")
        XCTAssertEqual(lines(.group(.ungrouped)), [], "no totals for Ungrouped: no waste invented")
        XCTAssertEqual(lines(.session(nil, "gone")), [], "a session the document lacks")
    }

    func testWasteNullsAreNotZeros() throws {
        let nulls = Self.fixture
            .replacingOccurrences(of: "\"p90_s\": 50.0}, \"cache_expiry_rewrites_usd\": 1.25,\n",
                                  with: "\"p90_s\": null}, \"cache_expiry_rewrites_usd\": null,\n")
            .replacingOccurrences(of: #""spend_usd": {"main": 100.0, "workers": 23.5}"#, with: #""spend_usd": {"main": null, "workers": 23.5}"#)
            .replacingOccurrences(of: #""spend_usd": {"main": 50.0, "workers": 20.0}"#, with: #""spend_usd": {"main": 0.0, "workers": 0.0}"#)
        XCTAssertNotEqual(nulls, Self.fixture)
        let d = try AgentStatsDoc.decode(Data(nulls.utf8))
        XCTAssertNil(d.totals.waste.cacheExpiryRewritesUsd)
        let over = AgentStatsTable.waste(d, .overview).map(\.value)
        XCTAssertEqual(over[0], "2 \u{00B7} median 30 s", "a null p90: left out")
        XCTAssertEqual(over[1], "\u{2014}", "a null USD: a dash, no share")
        XCTAssertEqual(AgentStatsTable.waste(d, .session(nil, "api"))[1].value, "$1.25", "zero spend: no share of it")
        XCTAssertNil(AgentStatsTable.children(d, .overview).first { $0.name == "Ungrouped" }?.rewrites)
    }

    func testComparisonCarriesWasteColumns() throws {
        let d = try doc()
        XCTAssertEqual(AgentStatsTableView.numberColumns.suffix(2), [.compactions, .rewrites])
        let over = AgentStatsTable.children(d, .overview)
        XCTAssertEqual(over.map(\.compactions), [0, 0, nil, nil], "Alpha, Beta, Ungrouped and Unattributed: none read")
        XCTAssertEqual(over.map(\.rewrites), [0, 0, nil, nil])
        let alpha = AgentStatsTable.children(d, .group(.named("Alpha")))
        XCTAssertEqual(alpha.map(\.compactions), [2, 0])
        XCTAssertEqual(alpha.map(\.rewrites), [1.25, 0])
        var s = AgentStatsSort()
        s.click(.rewrites)
        let rows = alpha + [AgentStatsRow(id: "s:blank", name: "blank", note: "no activity")]
        XCTAssertEqual(s.apply(rows).map(\.name), ["api", "web", "blank"], "highest first, a blank last")
        s.click(.rewrites)
        XCTAssertEqual(s.apply(rows).map(\.name), ["web", "api", "blank"], "lowest first, the blank still last")
        s.click(.compactions)
        XCTAssertEqual(s.apply(rows).map(\.name), ["api", "web", "blank"])
        XCTAssertEqual(AgentStatsTable.percentFine(0.25), "25%")
    }

    // MARK: waste share of spend and the capacity projection (#2325)

    /// The fixture as kit #2324 prints it: compactions, past-200k worker and ack-message dollars in the totals and in
    /// "api" (Alpha, Beta and the other sessions keep the older shape), and each account's projection.
    static let usdFixture = fixture
        .replacingOccurrences(of: #"{"count": 2, "median_s": 30.0, "p90_s": 50.0}"#, with: #"{"count": 2, "median_s": 30.0, "p90_s": 50.0, "usd": 1.5}"#)
        .replacingOccurrences(of: #""workers_over_200k": 1, "ack_messages": 7}"#,
                              with: #""workers_over_200k": 1, "ack_messages": 7, "workers_over_200k_usd": 2.0, "ack_messages_usd": 0.25}"#)
        .replacingOccurrences(of: #"{"label": "unlabeled-1", "at": null}]}"#, with: #"{"label": "unlabeled-1", "at": null}], "projection": [{"label": "acct-a", "projected_points_at_reset": 140.0, "exhausts_at": "2026-12-04T10:00:00+02:00"}, {"label": "unlabeled-1", "projected_points_at_reset": null, "exhausts_at": null}]}"#)

    func testDecodesWasteUSDAndProjectionAndAnOlderKitWithout() throws {
        let d = try AgentStatsDoc.decode(Data(Self.usdFixture.utf8))
        XCTAssertEqual(d.totals.waste.compactions.usd, 1.5)
        XCTAssertEqual(d.totals.waste.workersOver200kUsd, 2.0)
        XCTAssertEqual(d.totals.waste.ackMessagesUsd, 0.25)
        XCTAssertEqual(d.sessions["api"]?.totals.waste.compactions.usd, 1.5)
        XCTAssertNil(d.groups[0].totals.waste.compactions.usd, "a key the kit left out: nil, never 0")
        XCTAssertEqual(d.capacity.projection, [.init(label: "acct-a", projectedPointsAtReset: 140, exhaustsAt: "2026-12-04T10:00:00+02:00"),
                                               .init(label: "unlabeled-1", projectedPointsAtReset: nil, exhaustsAt: nil)])
        let old = try doc()
        XCTAssertEqual(old.schema, 1)
        XCTAssertNil(old.totals.waste.compactions.usd)
        XCTAssertNil(old.totals.waste.workersOver200kUsd)
        XCTAssertNil(old.totals.waste.ackMessagesUsd)
        XCTAssertNil(old.capacity.projection)
    }

    func testWasteUSDAsAShareOfSpend() throws {
        let d = try AgentStatsDoc.decode(Data(Self.usdFixture.utf8))
        func lines(_ d: AgentStatsDoc, _ l: AgentStatsLevel) -> [String] { AgentStatsTable.waste(d, l).map(\.value) }
        XCTAssertEqual(lines(d, .overview), ["2 \u{00B7} median 30 s \u{00B7} p90 50 s \u{00B7} $1.50 \u{00B7} 1.2% of spend",
                                             "$1.25 \u{00B7} 1.0% of spend",
                                             "1 \u{00B7} $2.00 \u{00B7} 1.6% of spend",
                                             "7 \u{00B7} $0.25 \u{00B7} 0.2% of spend"], "of 123.5 spend")
        XCTAssertEqual(lines(d, .session(nil, "api"))[0], "2 \u{00B7} median 30 s \u{00B7} p90 50 s \u{00B7} $1.50 \u{00B7} 2.1% of spend",
                       "the session's own spend (70)")
        XCTAssertEqual(lines(d, .group(.named("Alpha"))), ["0", "$0.00 \u{00B7} 0.0% of spend", "0", "0"], "no USD key: nothing extra, no 0%")
        let zero = Self.usdFixture.replacingOccurrences(of: #""spend_usd": {"main": 50.0, "workers": 20.0}"#, with: #""spend_usd": {"main": 0.0, "workers": 0.0}"#)
        XCTAssertNotEqual(zero, Self.usdFixture)
        XCTAssertEqual(lines(try AgentStatsDoc.decode(Data(zero.utf8)), .session(nil, "api"))[2], "1 \u{00B7} $2.00", "zero spend: the dollars, no share")
        // the comparison's Compactions cell
        let alpha = AgentStatsTable.children(d, .group(.named("Alpha")))
        XCTAssertEqual(alpha.map(\.compactionsShare), [1.5 / 70, nil])
        XCTAssertEqual(alpha.map(AgentStatsTableView.compactionsText), ["2 \u{00B7} 2.1%", "0"])
        XCTAssertEqual(AgentStatsTable.children(d, .overview).map(AgentStatsTableView.compactionsText), ["0", "0", nil, nil],
                       "groups without the key, Ungrouped and Unattributed: as before")
        XCTAssertEqual(alpha.map(AgentStatsTableView.compactionsLabel), ["2 compactions, 2.1% of spend", "0 compactions"])
        var one = alpha[0]; one.compactions = 1
        XCTAssertEqual(AgentStatsTableView.compactionsLabel(one), "1 compaction, 2.1% of spend")
        XCTAssertEqual(AgentStatsTable.children(d, .overview).map(AgentStatsTableView.compactionsLabel), ["0 compactions", "0 compactions", nil, nil])
        // an older kit: every line and cell as before
        let old = try doc()
        XCTAssertEqual(lines(old, .overview), ["2 \u{00B7} median 30 s \u{00B7} p90 50 s", "$1.25 \u{00B7} 1.0% of spend", "1", "7"])
        XCTAssertEqual(AgentStatsTable.children(old, .group(.named("Alpha"))).map(AgentStatsTableView.compactionsText), ["2", "0"])
        XCTAssertEqual(AgentStatsTable.children(old, .group(.named("Alpha"))).map(AgentStatsTableView.compactionsLabel), ["2 compactions", "0 compactions"])
    }

    func testProjectionLabelledAndHiddenEarlyInTheWeekOrWhenAbsent() throws {
        let utc = TimeZone(identifier: "UTC")!
        let d = try AgentStatsDoc.decode(Data(Self.usdFixture.utf8))   // until Wed 2 Dec 10:00 +02, reset Sat 5 Dec: 4 days in
        XCTAssertEqual(AgentStatsTable.resets(d, timeZone: utc).map(\.at),
                       ["Sat 5 Dec, 08:00 \u{00B7} projected 140 at reset, runs out ~Fri 4 Dec, 08:00", "no reading"],
                       "a null projection: nothing")
        let under = Self.usdFixture.replacingOccurrences(of: #", "exhausts_at": "2026-12-04T10:00:00+02:00""#, with: #", "exhausts_at": null"#)
            .replacingOccurrences(of: #""projected_points_at_reset": 140.0"#, with: #""projected_points_at_reset": 70.0"#)
        XCTAssertEqual(AgentStatsTable.resets(try AgentStatsDoc.decode(Data(under.utf8)), timeZone: utc)[0].at,
                       "Sat 5 Dec, 08:00 \u{00B7} projected 70.0 at reset", "no crossing before the reset: no run-out time")
        // the early-week rule: under a day between the week's start (reset - 7 d) and the window's end hides it
        func at(_ reset: String) throws -> String {
            let s = Self.usdFixture.replacingOccurrences(of: #"{"label": "acct-a", "at": "2026-12-05T10:00:00+02:00"}"#,
                                                         with: #"{"label": "acct-a", "at": "\#(reset)"}"#)
            XCTAssertNotEqual(s, Self.usdFixture)
            return AgentStatsTable.resets(try AgentStatsDoc.decode(Data(s.utf8)), timeZone: utc)[0].at
        }
        XCTAssertEqual(try at("2026-12-09T09:00:00+02:00"), "Wed 9 Dec, 07:00", "an hour into the week: hidden")
        XCTAssertEqual(try at("2026-12-08T10:00:01+02:00"), "Tue 8 Dec, 08:00", "a second short of a day: hidden")
        XCTAssertEqual(try at("2026-12-08T10:00:00+02:00"),
                       "Tue 8 Dec, 08:00 \u{00B7} projected 140 at reset, runs out ~Fri 4 Dec, 08:00", "a full day in: shown")
        // absent: an older kit's resets exactly as before
        XCTAssertEqual(AgentStatsTable.resets(try doc(), timeZone: utc).map(\.at), ["Sat 5 Dec, 08:00", "no reading"])
    }

    // MARK: navigation

    func testLevelsBackAndCrumbs() {
        let s = AgentStatsLevel.session(.named("Alpha"), "api")
        XCTAssertEqual(s.parent, .group(.named("Alpha")))
        XCTAssertEqual(AgentStatsLevel.group(.named("Alpha")).parent, .overview)
        XCTAssertNil(AgentStatsLevel.overview.parent)
        XCTAssertEqual(AgentStatsLevel.session(nil, "api").parent, .overview)
        XCTAssertEqual(s.crumbs.map(\.title), ["All sessions", "Alpha", "api"])
        XCTAssertEqual(s.crumbs.map(\.level), [.overview, .group(.named("Alpha")), s])
        XCTAssertEqual(AgentStatsLevel.group(.ungrouped).crumbs.map(\.title), ["All sessions", "Ungrouped"])
    }

    /// #2372: Stats opened before the launch restore found no tool; when the bins change it opens again at its level with
    /// the tool. With its tool, or with no bin yet, it stays the same model.
    func testKitBinsChangedReopensAStatsViewThatFoundNoTool() throws {
        let w = AgentWindowD1Tests()
        let m = w.windowModel(w.store([]))
        defer { m.close() }
        m.statsRunner = FakeRunner(.success(Data(Self.fixture.utf8)))
        let bin = tempDir().appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let tool = bin.appendingPathComponent(AgentStatsRequest.tool)
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        m.kitBinsChanged()
        XCTAssertTrue(m.stats == nil, "closed: nothing opens")
        m.statsBins = { [] }
        m.openStats(.group(.ungrouped))
        let before = try XCTUnwrap(m.stats)
        XCTAssertTrue(before.tool == nil)
        m.kitBinsChanged()
        XCTAssertTrue(m.stats === before, "no bin yet: the same model")
        m.statsBins = { [bin.path] }
        m.kitBinsChanged()
        let after = try XCTUnwrap(m.stats)
        XCTAssertFalse(after === before, "opened again")
        XCTAssertEqual(after.tool, tool.path)
        XCTAssertEqual(after.level, .group(.ungrouped), "at its level")
        m.kitBinsChanged()
        XCTAssertTrue(m.stats === after, "with its tool: the same model")
        m.closeStats()
    }

    func testDrillBackEscAndBreadcrumbJumps() async throws {
        let w = AgentWindowD1Tests()
        let m = w.windowModel(w.store([]))
        defer { m.close() }
        m.statsBins = { [] }
        m.openStats()
        let st = try XCTUnwrap(m.stats)
        XCTAssertEqual(st.phase, .failed(AgentStatsModel.noTool), "no kit bin: a plain reason")
        let fake = FakeRunner(.success(Data(Self.fixture.utf8)))   // a found tool's model, as openStats builds it
        let stats = AgentStatsModel(level: .overview, groups: [], tool: "/kit/bin/spend-report.py", runner: fake)
        stats.load()
        await waitLoaded(stats)
        XCTAssertEqual(stats.rows.map(\.name), ["Alpha", "Beta", "Ungrouped", "Unattributed"])
        stats.move(1)   // down: the first row
        XCTAssertTrue(stats.perform(.drill))
        XCTAssertEqual(stats.level, .group(.named("Alpha")))
        XCTAssertTrue(stats.perform(.down))
        XCTAssertTrue(stats.perform(.drill))
        XCTAssertEqual(stats.level, .session(.named("Alpha"), "api"), "points first: api above web")
        stats.open(stats.level.crumbs[0].level)   // the breadcrumb's "All sessions"
        XCTAssertEqual(stats.level, .overview)
        XCTAssertEqual(stats.selection[.overview], "g:0", "the overview kept its selection")
        stats.open(.session(.named("Alpha"), "web"))
        stats.open(stats.level.crumbs[1].level)   // its group
        XCTAssertEqual(stats.level, .group(.named("Alpha")))
        stats.open(.session(.named("Alpha"), "web"))
        XCTAssertTrue(stats.perform(.back), "Esc at a session: its group")
        XCTAssertEqual(stats.level, .group(.named("Alpha")))
        XCTAssertTrue(stats.perform(.back), "Esc at a group: the overview")
        XCTAssertEqual(stats.level, .overview)
        XCTAssertFalse(stats.perform(.back), "Esc at the overview: close")
        // the window model: Esc at the overview closes Stats
        XCTAssertTrue(m.statsKey(.back))
        XCTAssertNil(m.stats)
        XCTAssertFalse(m.statsKey(.back), "closed: not a Stats key")
    }

    func testKeys() {
        XCTAssertEqual(AgentStatsKey.of(keyCode: 53, flags: [], chars: "\u{1b}"), .back)
        XCTAssertEqual(AgentStatsKey.of(keyCode: 33, flags: .command, chars: "["), .back)
        XCTAssertEqual(AgentStatsKey.of(keyCode: 126, flags: [], chars: nil), .up)
        XCTAssertEqual(AgentStatsKey.of(keyCode: 125, flags: [], chars: nil), .down)
        XCTAssertEqual(AgentStatsKey.of(keyCode: 36, flags: [], chars: "\r"), .drill)
        XCTAssertNil(AgentStatsKey.of(keyCode: 53, flags: .command, chars: nil))
        XCTAssertNil(AgentStatsKey.of(keyCode: 0, flags: [], chars: "a"))
    }

    // MARK: membership

    func testGroupsFollowTheSidebarIncludingAManualMove() {
        var a = AgentWindowD1Tests().session("alpha-1", .idle)
        a.harness = "api"
        var moved = AgentWindowD1Tests().session("alpha-2", .idle)
        moved.harness = "web"
        moved.group = "Beta"   // matches Alpha's pattern, moved to Beta by hand
        var noTitle = AgentWindowD1Tests().session("alpha-3", .idle, path: "/t/x.jsonl")
        noTitle.harness = ""
        let shell = AgentWindowD1Tests().session("alpha-4", .idle)   // no Claude: nothing to pass
        let groups = [SessionGroup(id: "a", name: "Alpha", pattern: "^alpha"), SessionGroup(id: "b", name: "Beta", pattern: "^beta")]
        let g = AgentStatsRequest.groups(sessions: [a, moved, noTitle, shell], groups: groups)
        XCTAssertEqual(g.map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(g[0].members, ["api", "0b7c2f3e-1111-2222-3333-444455556666"], "the harness title, else the Claude id")
        XCTAssertEqual(g[1].members, ["web"], "the manual move wins over the pattern")
    }

    func testOpenStatsFromARowPassesTheSidebarsGroups() throws {
        let w = AgentWindowD1Tests()
        var a = w.session("alpha-1", .idle)
        a.harness = "api"
        var moved = w.session("alpha-2", .idle)
        moved.harness = "web"
        moved.group = "Beta"
        let store = w.store([a, moved])
        store.sessionGroups = [SessionGroup(id: "a", name: "Alpha", pattern: "^alpha"), SessionGroup(id: "b", name: "Beta", pattern: "^zz")]
        let m = w.windowModel(store)
        defer { m.close() }
        m.setVisible(true)
        m.statsBins = { [] }
        m.openStats(session: moved)
        let st = try XCTUnwrap(m.stats)
        XCTAssertEqual(st.level, .session(.named("Beta"), "web"))
        XCTAssertEqual(st.groups.map(\.name), ["Alpha", "Beta"])
        XCTAssertEqual(st.groups.map(\.members), [["api"], ["web"]])
        m.runGroup(.stats, name: "Alpha", rows: [a])
        XCTAssertEqual(m.stats?.level, .group(.named("Alpha")), "a group's menu: its level")
        m.runSidebar(.stats)
        XCTAssertEqual(m.stats?.level, .overview, "the list's \u{22EF}: the overview")
        XCTAssertTrue(AgentWindowControls.groupMenu(store: store, rows: [a], name: "Alpha").contains(
            .item("Stats", enabled: true, checked: nil, verb: .stats)))
    }

    // MARK: sort

    func testSortOrder() throws {
        let rows = [
            AgentStatsRow(id: "u", name: "Ungrouped", dimmed: true),
            AgentStatsRow(id: "b", name: "b", points: 5, spend: 1),
            AgentStatsRow(id: "n", name: "n", points: nil, spend: 9),
            AgentStatsRow(id: "a", name: "a", points: 9, spend: 2),
            AgentStatsRow(id: "x", name: "Unattributed", points: 99, dimmed: true),
        ]
        var s = AgentStatsSort()
        XCTAssertEqual(s.apply(rows).map(\.id), ["a", "b", "n", "u", "x"], "points, highest first; nil last; dimmed at the bottom")
        s.click(.points)
        XCTAssertEqual(s.apply(rows).map(\.id), ["b", "a", "n", "u", "x"], "flipped: lowest first, nil still last")
        s.click(.spend)
        XCTAssertEqual(s.apply(rows).map(\.id), ["n", "a", "b", "u", "x"])
        s.click(.name)
        XCTAssertEqual(s.apply(rows).map(\.id), ["a", "b", "n", "u", "x"], "name: A to Z first")
    }

    // MARK: argv

    func testCommandLine() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_796_212_800)   // 2026-12-02 12:00 UTC
        let groups: [(name: String, members: [String])] = [("Alpha", ["api", "web"]), ("-dash", []), ("a=b", ["x"]), ("Beta", ["o,ps", "ok"])]
        XCTAssertEqual(AgentStatsRequest.argv(tool: "/k/bin/spend-report.py", groups: groups, window: .week, now: now, calendar: cal),
                       ["/k/bin/spend-report.py", "stats", "--group=Alpha=api,web", "--group=-dash=", "--group=Beta=ok",
                        "--since", "7d", "--json"])
        XCTAssertEqual(AgentStatsRequest.argv(tool: "/t", groups: [], window: .today, now: now, calendar: cal),
                       ["/t", "stats", "--since", "2026-12-02 00:00", "--json"])
        XCTAssertEqual(AgentStatsWindow.month.since(now: now), "30d")
        XCTAssertEqual(AgentStatsRequest.toolPath(bins: ["/a", "/b"], executable: { $0 == "/b/spend-report.py" }), "/b/spend-report.py")
        XCTAssertNil(AgentStatsRequest.toolPath(bins: ["/a"], executable: { _ in false }))
    }

    // MARK: loader

    /// INFO-2: stats.py keys a group by `name.strip()`; a sidebar name with spaces around it finds its totals.
    func testGroupNamesTrimmedAsStatsPyDoes() throws {
        let d = try doc()
        XCTAssertEqual(AgentStatsRequest.kitName(" \tAlpha\n\u{1F}"), "Alpha", "Python's strip() also drops 0x1C-0x1F")
        XCTAssertEqual(AgentStatsRequest.kitName("A b"), "A b")
        let l = AgentStatsLevel.group(.named("  Alpha "))
        XCTAssertEqual(AgentStatsTable.totals(d, l)?.points.total, 30)
        XCTAssertEqual(AgentStatsTable.children(d, l).map(\.name), ["api", "web"])
        XCTAssertEqual(Set(AgentStatsTable.burn(d, l, hourly: false).map(\.part)), ["api", "web"])
        XCTAssertEqual(AgentStatsRequest.argv(tool: "t", groups: [("\n ", ["a"]), (" Beta", ["ops"])], window: .week, now: Date()),
                       ["t", "stats", "--group= Beta=ops", "--since", "7d", "--json"], "a name stats.py would refuse is left out")
    }

    /// A runner that runs until cancelled and counts its starts and cancels (as AgentStatsProcessRunner's onCancel).
    final class HangingRunner: AgentStatsRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var counts = (started: 0, cancelled: 0)
        var started: Int { lock.withLock { counts.started } }
        var cancelled: Int { lock.withLock { counts.cancelled } }
        func run(_ argv: [String]) async throws -> Data {
            lock.withLock { counts.started += 1 }
            return try await withTaskCancellationHandler {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return Data()
            } onCancel: { [self] in lock.withLock { counts.cancelled += 1 } }
        }
    }

    /// n3: a superseded load and stop() reach the runner, so the child is terminated, not left running.
    func testStopAndNewerLoadCancelTheRunner() async {
        let fake = HangingRunner()
        let m = AgentStatsModel(level: .overview, groups: [], tool: "/k/spend-report.py", runner: fake)
        func until(_ ok: () -> Bool) async { for _ in 0..<400 where !ok() { try? await Task.sleep(nanoseconds: 5_000_000) } }
        m.load()
        await until { fake.started == 1 }
        m.setWindow(.month)
        await until { fake.started == 2 && fake.cancelled == 1 }
        XCTAssertEqual(fake.cancelled, 1, "a newer load cancels the older run")
        m.stop()
        await until { fake.cancelled == 2 }
        XCTAssertEqual(fake.started, 2)
        XCTAssertEqual(fake.cancelled, 2, "stop() cancels the run")
        XCTAssertEqual(m.phase, .loading, "a cancelled run shows no answer")
    }

    func testLoaderRunsOnceAndReportsAFailure() async {
        let fake = FakeRunner(.failure(AgentStatsFailure(reason: "ledger locked")))
        let m = AgentStatsModel(level: .overview, groups: [("Alpha", ["api"])], tool: "/k/spend-report.py", runner: fake)
        m.load()
        XCTAssertEqual(m.phase, .loading, "nothing shown as final before the call returns")
        XCTAssertEqual(m.rows, [])
        await waitLoaded(m)
        XCTAssertEqual(m.phase, .failed("spend-report.py failed: ledger locked"))
        XCTAssertEqual(fake.argvs, [["/k/spend-report.py", "stats", "--group=Alpha=api", "--since", "7d", "--json"]])
        fake.answer = .success(Data(Self.fixture.utf8))
        m.setWindow(.month)
        await waitLoaded(m)
        if case .loaded = m.phase {} else { XCTFail("loaded: \(m.phase)") }
        XCTAssertEqual(fake.argvs.last?.suffix(3), ["--since", "30d", "--json"])
    }

    // MARK: hosted

    /// One hosted root view, never shown: Stats covers the window with the panes at their width and the keys taken from the
    /// hidden terminal; Escape at the overview (performKeyEquivalent, called directly) closes it and gives the keys back.
    func testOpeningStatsCoversTheWindowKeepsPaneWidthsTakesKeysAndEscCloses() throws {
        // Full mode, not hidden (XCTest's scratch defaults; restored after)
        let (mode, hidden) = (Preferences.agentSidebarMode, Preferences.agentWindowSidebarHidden)
        defer { (Preferences.agentSidebarMode, Preferences.agentWindowSidebarHidden) = (mode, hidden) }
        (Preferences.agentSidebarMode, Preferences.agentWindowSidebarHidden) = (.full, false)
        let w = AgentWindowD1Tests()
        let m = w.windowModel(w.store([w.session("api", .idle)]))
        m.setVisible(true)
        defer { m.close() }
        XCTAssertTrue(m.sidebarShown && m.sidebarMode == .full, "precondition: Full's column")
        m.statsBins = { [] }   // no tool: a failed phase, no call
        // the root view hosted as AgentSidebarWidthTests hosts it; the Agent Sessions window (no content) takes the key
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                                 backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        defer { win.close() }
        win.model = m
        let hostWin = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless],
                               backing: .buffered, defer: true)
        hostWin.isReleasedWhenClosed = false
        defer { hostWin.contentView = nil; hostWin.close() }
        // the probes before the host: its first body runs as it joins the window
        var columns = 0, statsBodies = 0
        AgentSidebarContent.bodyProbe = { if $0 == "column" { columns += 1 } }
        AgentStatsView.bodyProbe = { statsBodies += 1 }
        defer { AgentSidebarContent.bodyProbe = nil; AgentStatsView.bodyProbe = nil }
        let host = NSHostingView(rootView: AgentWindowRootView(model: m, scrolls: false))
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        hostWin.contentView = host
        w.settle(host)
        XCTAssertGreaterThan(columns, 0, "closed: the sidebar draws")
        XCTAssertEqual(statsBodies, 0, "closed: no Stats body")
        let paneWidth = m.paneArea.width
        XCTAssertGreaterThan(paneWidth, 0, "precondition: the pane area was measured")
        // the keys: a stand-in for the focused terminal holds them in the Agent Sessions window
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        let standIn = KeysStandIn(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        content.addSubview(standIn)
        win.contentView = content
        XCTAssertTrue(win.makeFirstResponder(standIn))
        m.statsKeysWindow = { [weak win] in win }
        m.openStats()
        w.settle(host)
        XCTAssertGreaterThan(statsBodies, 0, "open: the Stats view draws")
        XCTAssertEqual(m.paneArea.width, paneWidth, "open: the hidden panes keep their width (no pty resize)")
        XCTAssertFalse(win.firstResponder === standIn, "open: the hidden terminal has no keys (no Paste into it)")
        let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        XCTAssertTrue(win.performKeyEquivalent(with: esc))
        XCTAssertNil(m.stats, "Esc at the overview closes Stats")
        XCTAssertTrue(win.firstResponder === standIn, "closed: the keys are back where they were")
        w.settle(host)
        XCTAssertEqual(m.paneArea.width, paneWidth, "closed: the same width")
        // a click elsewhere while open keeps its place: the keys are not taken back from it
        let other = KeysStandIn(frame: CGRect(x: 0, y: 200, width: 100, height: 100))
        content.addSubview(other)
        m.openStats()
        XCTAssertTrue(win.makeFirstResponder(other))
        m.closeStats()
        XCTAssertTrue(win.firstResponder === other, "not stranded: left alone")
        win.contentView = nil
        XCTAssertFalse(win.isVisible || hostWin.isVisible, "never shown")
    }

    final class KeysStandIn: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// #2326: a stand-in control that records the keys it gets; its Tab and Shift-Tab move the keys along its own
    /// next / previous view, standing for AppKit's key view loop (which an unshown window does not run).
    final class KeysRecorder: NSView {
        var keys: [UInt16] = []
        var next: NSView?
        weak var previous: NSView?
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            keys.append(event.keyCode)
            guard event.keyCode == 48, let to = event.modifierFlags.contains(.shift) ? previous : next else { return }
            window?.makeFirstResponder(to)
        }
    }

    static func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }

    static func again(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = [], _ type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars, isARepeat: type == .keyDown, keyCode: code)!
    }

    /// #2969: Command-[ closes what `open` opened; held on, it moves no pane focus and types nothing, by either way a key comes,
    /// also when Command is let go first. No keyUp comes for it, so a new press works at once, and so do its repeats.
    static func checkHeldCommandBracket(_ win: AgentsNSWindow, _ m: AgentWindowModel, _ owner: KeysRecorder, _ open: () -> Void,
                                        line: UInt = #line) {
        let a = Pane(id: UUID(), target: nil), b = Pane(id: UUID(), target: nil)
        m.adopt(PaneLayout(id: UUID(), name: nil, tree: .split(.columns, ratio: 0.5, .leaf(a), .leaf(b)), focused: b.id, zoomed: nil))
        m.keyFocus = .pane
        func close() {
            XCTAssertTrue(win.makeFirstResponder(owner), line: line)
            open()
            XCTAssertTrue(m.covered, "open", line: line)
            XCTAssertTrue(win.performKeyEquivalent(with: key(33, "[", .command)), line: line)
            XCTAssertFalse(m.covered, "Command-[ closes", line: line)
            XCTAssertTrue(win.firstResponder === owner, "the keys are back", line: line)
        }
        close()
        for _ in 0..<3 { XCTAssertTrue(win.performKeyEquivalent(with: again(33, "[", .command)), "a repeat is taken", line: line) }
        win.sendEvent(again(33, "[", .command))
        XCTAssertTrue(win.lastPerformed == nil, "the repeats run no pane key", line: line)
        XCTAssertEqual(m.layout.focused, b.id, "the pane focus stays", line: line)
        win.sendEvent(again(33, "["))
        XCTAssertEqual(owner.keys, [], "Command let go first: the rest of the hold types nothing", line: line)
        XCTAssertTrue(win.performKeyEquivalent(with: key(33, "[", .command)), line: line)
        XCTAssertEqual(m.layout.focused, a.id, "pressed anew, with no keyUp before: the previous pane", line: line)
        XCTAssertTrue(win.performKeyEquivalent(with: again(33, "[", .command)), line: line)
        XCTAssertEqual(m.layout.focused, b.id, "and its repeats go on, as before", line: line)
        close()
        win.sendEvent(key(33, "["))
        win.sendEvent(again(33, "["))
        XCTAssertEqual(owner.keys, [33, 33], "a plain [ pressed and held next is typed", line: line)
        close()
        win.sendEvent(again(33, "[", [], .keyUp))
        XCTAssertTrue(win.heldConfirmKey == nil, "Command let go first: a keyUp comes, and ends the hold", line: line)
    }

    /// #2969: Escape and Command-[ held on after they closed Stats do nothing more; Escape held from a group's level stops there too.
    func testAKeyHeldOnAfterItClosedStatsDoesNothingMore() {
        let w = AgentWindowD1Tests()
        let m = w.windowModel(w.store([w.session("api", .idle)]))
        m.setVisible(true)
        defer { m.close() }
        m.statsBins = { [] }
        m.statsAXPost = { _, _ in }
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                                 backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        defer { win.contentView = nil; win.close() }
        win.model = m
        let content = NSView(), owner = KeysRecorder(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        content.addSubview(owner)
        win.contentView = content
        m.statsKeysWindow = { [weak win] in win }
        XCTAssertTrue(win.makeFirstResponder(owner))
        m.openStats(.group(.named("Alpha")))
        win.sendEvent(Self.key(53, "\u{1b}"))
        XCTAssertEqual(m.stats?.level, .overview, "one level back")
        XCTAssertTrue(win.heldConfirmKey == nil, "still open: nothing is held")
        win.sendEvent(Self.again(53, "\u{1b}"))
        XCTAssertTrue(m.stats == nil, "held on: closed")
        XCTAssertTrue(win.firstResponder === owner)
        win.sendEvent(Self.again(53, "\u{1b}"))
        XCTAssertTrue(win.performKeyEquivalent(with: Self.again(53, "\u{1b}")))
        XCTAssertEqual(owner.keys, [], "Escape held on does not reach who has the keys now")
        win.sendEvent(Self.again(53, "\u{1b}", [], .keyUp))
        win.sendEvent(Self.key(53, "\u{1b}"))
        XCTAssertEqual(owner.keys, [53], "let go and pressed again it does")
        owner.keys = []
        Self.checkHeldCommandBracket(win, m, owner) { m.openStats() }
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2326 (QA v1099 INFO-1): under Stats, Tab and Shift-Tab move the key view among its controls and Space reaches the
    /// focused one (sendEvent, called directly, never shown); any other plain key is dropped, a hidden terminal (or a view
    /// inside one) gets no key at all, and a Tab that would land in it leaves the keys with nobody.
    func testStatsTabAndSpaceReachItsControlsAndNoKeyReachesAHiddenTerminal() {
        let w = AgentWindowD1Tests()
        let m = w.windowModel(w.store([w.session("api", .idle)]))
        m.setVisible(true)
        defer { m.close() }
        m.statsBins = { [] }
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                                 backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        defer { win.contentView = nil; win.close() }
        win.model = m
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        let a = KeysRecorder(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        let b = KeysRecorder(frame: CGRect(x: 0, y: 50, width: 100, height: 40))
        let term = AgentTerminalHostView.make(frame: CGRect(x: 300, y: 0, width: 300, height: 200))
        let inTerm = KeysRecorder(frame: CGRect(x: 0, y: 0, width: 100, height: 40))
        term.addSubview(inTerm)
        [a, b, term].forEach(content.addSubview)
        win.contentView = content
        (a.next, b.previous, b.next) = (b, a, inTerm)
        m.statsKeysWindow = { [weak win] in win }
        m.openStats()
        XCTAssertNotNil(m.stats)
        let (tab, shiftTab, space, letter) = (Self.key(48, "\t"), Self.key(48, "\t", .shift), Self.key(49, " "), Self.key(0, "a"))
        XCTAssertTrue(win.makeFirstResponder(a))
        win.sendEvent(space)
        XCTAssertEqual(a.keys, [49], "Space reaches the focused Stats control")
        win.sendEvent(letter)
        win.sendEvent(Self.key(49, " ", .option))
        XCTAssertEqual(a.keys, [49], "a plain key Stats does not use is dropped")
        win.sendEvent(tab)
        XCTAssertEqual(a.keys, [49, 48], "Tab reaches the focused control")
        XCTAssertTrue(win.firstResponder === b, "Tab moves to the next Stats control")
        win.sendEvent(shiftTab)
        XCTAssertTrue(win.firstResponder === a, "Shift-Tab moves back")
        win.sendEvent(tab)
        win.sendEvent(tab)
        XCTAssertFalse(win.firstResponder === inTerm, "a Tab into a hidden terminal does not leave the keys there")
        XCTAssertTrue(win.firstResponder == nil || win.firstResponder === win)
        // a hidden terminal that holds the keys anyway gets none of them
        XCTAssertTrue(win.makeFirstResponder(inTerm))
        [space, tab, shiftTab, letter].forEach(win.sendEvent)
        XCTAssertEqual(inTerm.keys, [], "no key reaches a view in a hidden terminal")
        XCTAssertTrue(win.firstResponder === inTerm)
        m.closeStats()
        win.sendEvent(letter)
        XCTAssertEqual(inTerm.keys, [0], "closed: the keys reach it again")
    }

    /// #2326 (QA h1): under Stats the hidden split (the sidebar and the panes, one hosting view with Stats) is disabled, so
    /// SwiftUI keyboard focus (Tab with keyboard navigation on) reaches none of its buttons and Space presses none unseen;
    /// enabled again once Stats closes. Read from the split's own environment (AgentWindowRootView.enabledProbe) in a window
    /// never shown. Opening and closing each tell assistive apps the layout changed (QA INFO-3), on the keys' window.
    func testStatsTakesTheHiddenSplitOutOfKeyboardFocusAndTellsAccessibility() {
        let w = AgentWindowD1Tests()
        let m = w.windowModel(w.store([w.session("api", .idle)]))
        m.setVisible(true)
        defer { m.close() }
        m.statsBins = { [] }
        var enabled: [Bool] = []
        AgentWindowRootView.enabledProbe = { enabled.append($0) }
        defer { AgentWindowRootView.enabledProbe = nil }
        var statsEnabled: [Bool] = []   // #2342 (QA n1): Stats itself, overlaid after the split's .disabled
        AgentStatsView.enabledProbe = { statsEnabled.append($0) }
        defer { AgentStatsView.enabledProbe = nil }
        var posts: [(NSWindow, NSAccessibility.Notification)] = []
        m.statsAXPost = { posts.append(($0, $1)) }
        let hostWin = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.borderless],
                               backing: .buffered, defer: true)
        hostWin.isReleasedWhenClosed = false
        defer { hostWin.contentView = nil; hostWin.close() }
        m.statsKeysWindow = { [weak hostWin] in hostWin }
        let host = NSHostingView(rootView: AgentWindowRootView(model: m, scrolls: false))
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        hostWin.contentView = host
        w.settle(host)
        XCTAssertEqual(enabled.last, true, "closed: the sidebar and panes are enabled")
        let paneWidth = m.paneArea.width
        m.openStats()
        w.settle(host)
        XCTAssertEqual(enabled.last, false, "open: the hidden sidebar and panes are disabled (out of keyboard focus)")
        XCTAssertFalse(statsEnabled.isEmpty, "open: Stats is built")
        XCTAssertEqual(Set(statsEnabled), [true], "open: Stats itself stays enabled (its picker and buttons work)")
        XCTAssertEqual(m.paneArea.width, paneWidth, "open: disabled, not resized (no pty resize)")
        XCTAssertEqual(posts.count, 1, "open: one layout-changed notice")
        XCTAssertTrue(posts.first?.0 === hostWin && posts.first?.1 == .layoutChanged)
        m.openStats(.overview)   // a level change while open: no new notice
        m.closeStats()
        w.settle(host)
        XCTAssertEqual(enabled.last, true, "closed again: enabled")
        XCTAssertEqual(posts.count, 2, "close: one more layout-changed notice")
        XCTAssertTrue(posts.last?.0 === hostWin && posts.last?.1 == .layoutChanged)
        XCTAssertFalse(hostWin.isVisible, "never shown")
    }

    /// #2342 (QA v1121 INFO-2): the New session prompt editor (an NSTextView, which SwiftUI's .disabled does not reach)
    /// leaves the key-view loop while Stats hides it and comes back once Stats closes, its text, selection and editability
    /// as they were; a click's or Stats' own makeFirstResponder still takes it.
    func testStatsTakesTheHiddenPromptEditorOutOfTheKeyViewLoop() throws {
        let w = AgentWindowD1Tests()
        let command = Preferences.agentIslandNewSessionCommand   // the XCTest in-memory store; put back after
        defer { Preferences.agentIslandNewSessionCommand = command }
        Preferences.agentIslandNewSessionCommand = "claude"   // typed: no login-shell probe
        // no session: the focused pane shows the form (no terminal column); a dch that passes the resume gate (fake, never run)
        let m = w.newSessionModel(w.store([]), AgentWindowD1Tests.SpawnCalls())
        m.setVisible(true)
        defer { m.close() }
        m.statsBins = { [] }
        m.statsAXPost = { _, _ in }
        let hostWin = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless],
                               backing: .buffered, defer: true)
        hostWin.isReleasedWhenClosed = false
        defer { hostWin.contentView = nil; hostWin.close() }
        m.statsKeysWindow = { [weak hostWin] in hostWin }
        let host = NSHostingView(rootView: AgentWindowRootView(model: m, scrolls: false))
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        hostWin.contentView = host
        m.openNewSession()
        m.setNewSessionPrompt("hello there")
        XCTAssertNotNil(m.newSession, "the form is open")
        w.settle(host)
        let tv = try XCTUnwrap(w.focusViews(host, AgentComposerTextView.self).first, "the prompt editor")
        tv.setSelectedRange(NSRange(location: 2, length: 3))
        let editable = tv.isEditable, selectable = tv.isSelectable
        XCTAssertTrue(tv.canBecomeKeyView, "closed: in the key-view loop")
        m.openStats()
        w.settle(host)
        XCTAssertFalse(tv.canBecomeKeyView, "open: the hidden editor is out of the key-view loop")
        XCTAssertTrue(tv.acceptsFirstResponder, "open: still takes the keys when given them (Stats' close gives them back first)")
        m.closeStats()
        w.settle(host)
        XCTAssertTrue(tv.canBecomeKeyView, "closed again: back in the key-view loop")
        XCTAssertEqual(tv.string, "hello there")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 2, length: 3))
        XCTAssertEqual(tv.isEditable, editable)
        XCTAssertEqual(tv.isSelectable, selectable)
        XCTAssertFalse(hostWin.isVisible, "never shown")
    }

    /// #2326 (QA v1099 INFO-3): under Stats a terminal pane leaves the accessibility tree by its own AppKit properties (hidden,
    /// no element, no children), not by opacity, and comes back once Stats closes. The properties, not a live walk: an AX
    /// walk of a window never shown finds nothing (the SwiftUI host and this AppKit tree alike), so it would pass vacuously.
    func testStatsTakesTheHiddenTerminalsOutOfTheAccessibilityTree() {
        let w = AgentWindowD1Tests()
        let m = w.windowModel(w.store([w.session("api", .idle)]))
        m.setVisible(true)
        defer { m.close() }
        m.statsBins = { [] }
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled],
                                 backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        defer { win.contentView = nil; win.close() }
        win.model = m
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        let pane = NSView(frame: CGRect(x: 300, y: 0, width: 600, height: 600))
        let term = AgentTerminalHostView.make(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        pane.addSubview(term)
        content.addSubview(pane)
        win.contentView = content
        m.statsKeysWindow = { [weak win] in win }
        let element = term.isAccessibilityElement(), children = term.accessibilityChildren()?.count ?? 0
        XCTAssertFalse(term.isAccessibilityHidden(), "closed: not hidden")
        m.openStats()
        XCTAssertTrue(term.isAccessibilityHidden(), "open: the hidden terminal is hidden from accessibility")
        XCTAssertFalse(term.isAccessibilityElement(), "open: no element")
        XCTAssertEqual(term.accessibilityChildren()?.count ?? 0, 0, "open: nothing under it is exposed")
        m.closeStats()
        XCTAssertFalse(term.isAccessibilityHidden(), "closed again: back in the tree")
        XCTAssertEqual(term.isAccessibilityElement(), element)
        XCTAssertEqual(term.accessibilityChildren()?.count ?? 0, children)
    }
}

/// The live runner's cancel paths, against a local `/bin/sleep 30` only.
final class AgentStatsProcessRunnerCancelTests: XCTestCase {
    private let argv = ["/bin/sleep", "30"]

    /// Runs `body` and fails if it does not throw within `limit`; a regression fails instead of hanging the suite.
    private func assertThrowsSoon(_ limit: TimeInterval, _ task: Task<Data, Error>, file: StaticString = #filePath, line: UInt = #line) async {
        let start = Date()
        let watchdog = Task { try await Task.sleep(nanoseconds: UInt64(limit * 3 * 1e9)); task.cancel() }
        defer { watchdog.cancel() }
        do {
            _ = try await task.value
            XCTFail("expected a throw", file: file, line: line)
        } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(start), limit, file: file, line: line)
    }

    func testCancelledBeforeStartNeverLaunches() async {
        let runner = AgentStatsProcessRunner(), argv = argv
        let task = Task<Data, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.run(argv)
        }
        await assertThrowsSoon(2, task)
    }

    func testCancelledMidFlightTerminates() async throws {
        let runner = AgentStatsProcessRunner(), argv = argv
        let task = Task<Data, Error> { try await runner.run(argv) }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        await assertThrowsSoon(2, task)
    }
}
