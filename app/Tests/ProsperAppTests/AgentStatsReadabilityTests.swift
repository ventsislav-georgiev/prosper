import SwiftUI
import XCTest
@testable import ProsperApp

/// #2349: the Stats view's readability, on the pure parts that decide it: each section's header and order (R1), a hint
/// on every metric (R4), no all-dash column (R5), and the session titles the window model passes in (from #2348 G5).
/// A fake runner only; no window shown, no kit command, no event posted.
@MainActor
final class AgentStatsReadabilityTests: XCTestCase {
    func doc(_ json: String = AgentStatsTests.fixture) throws -> AgentStatsDoc { try AgentStatsDoc.decode(Data(json.utf8)) }

    static let levels: [AgentStatsLevel] = [.overview, .group(.named("Alpha")), .group(.named("Beta")), .group(.ungrouped),
                                            .session(.named("Alpha"), "api"), .session(nil, "gone")]

    // MARK: R1 sections

    func testEachLevelsSectionsHaveHeadersInPageOrder() throws {
        let d = try doc()
        func titles(_ l: AgentStatsLevel) -> [String] { AgentStatsTable.sections(d, l).map { AgentStatsTable.sectionTitle($0, l) } }
        XCTAssertEqual(titles(.overview), ["Groups", "Weekly resets", "Workers by tier", "Waste"])
        XCTAssertEqual(titles(.group(.named("Alpha"))), ["Sessions", "Weekly resets", "Waste"])
        XCTAssertEqual(titles(.session(.named("Alpha"), "api")), ["Account mix", "Workers by tier", "Waste"])
        XCTAssertEqual(titles(.session(nil, "gone")), ["Session"], "a session not in the document: one card saying so")
        XCTAssertEqual([AgentStatsTable.summaryTitle, AgentStatsTable.burnTitle], ["Summary", "Burn"], "the two blocks above them")
        XCTAssertEqual(AgentStatsView.contentMaxWidth, 960, "the content column's widest at UI scale 1")
    }

    // MARK: R4 hints

    /// Every title the view draws for a metric has one plain sentence: the table's column headers, every KPI tile any
    /// level shows (both fixtures, QA return with and without QA spend), every waste line, every section header, the
    /// workers list's headers and charts, and the row's share bar.
    func testEveryColumnTileWasteLineAndSectionHasAHint() throws {
        var titles = Set(AgentStatsColumn.allCases.map(\.title))
        for json in [AgentStatsTests.fixture, AgentStatsTests.weekFixture] {
            let d = try doc(json)
            for l in Self.levels {
                titles.formUnion(AgentStatsTable.kpis(d, l).map(\.title))
                titles.formUnion(AgentStatsTable.waste(d, l).map(\.title))
                titles.formUnion(AgentStatsTable.sections(d, l).map { AgentStatsTable.sectionTitle($0, l) })
            }
        }
        titles.formUnion([AgentStatsTable.summaryTitle, AgentStatsTable.burnTitle, AgentStatsHints.shareBar, "Spend", "Reviews"])
        titles.formUnion(AgentStatsWorkers.listHeaders.map(AgentStatsWorkers.hintKey))
        XCTAssertTrue(titles.isSuperset(of: ["Week used", "Week used (all accounts)", "Points per entry", "Entries closed", "QA return",
                                             "Cache rewrites after idle gaps", "Courtesy-only messages", "Workers past 200k peak context"]),
                      "the fixtures reach every tile and waste line")
        for t in titles.sorted() {
            let h = AgentStatsHints.of(t) ?? ""
            XCTAssertFalse(h.isEmpty, "no hint for \(t)")
            XCTAssertTrue(h.hasSuffix(".") && h.first?.isUppercase == true, "one plain sentence: \(t)")
        }
        // the entry's own list, by name
        for t in ["Points", "Week used", "Of capacity", "Pts / entry", "Compactions", "Idle rewrites", "Closed", "PRs merged",
                  AgentStatsHints.shareBar, "Burn", "Waste"] {
            XCTAssertNotNil(AgentStatsHints.of(t), t)
        }
        // n2: the Workers-by-tier Spend header and chart title carry the worker-only hint, not the table's Spend one
        XCTAssertEqual(AgentStatsWorkers.hintKey("Spend"), "Worker spend")
        XCTAssertEqual(AgentStatsWorkers.hintKey("Reviews"), "Reviews")
        XCTAssertEqual(AgentStatsHints.of(AgentStatsWorkers.hintKey("Spend")), "Cost in dollars at list price of the workers at this tier.")
        XCTAssertNotEqual(AgentStatsHints.of("Spend"), AgentStatsHints.of(AgentStatsWorkers.hintKey("Spend")))
        XCTAssertNil(AgentStatsHints.of("acct-a"), "an account label is not a metric")
    }

    // MARK: R5 empty columns

    func testAColumnEveryRowLacksIsHiddenAndSaidOnce() throws {
        let d = try doc()
        // Beta's one session and Ungrouped's one have no ledger project: Closed, PRs merged and Pts / entry are all dashes
        for l: AgentStatsLevel in [.group(.named("Beta")), .group(.ungrouped)] {
            let rows = AgentStatsTable.children(d, l)
            XCTAssertEqual(AgentStatsTableView.columns(rows), [.points, .spend, .capacityShare, .compactions, .rewrites], "\(l)")
            XCTAssertEqual(AgentStatsTableView.hiddenColumns(rows), [.closed, .prs, .perClosed])
            XCTAssertEqual(AgentStatsTableView.hiddenNote(rows),
                           "Closed, PRs merged, Pts / entry not shown: no session here is linked to a ledger project.")
        }
        // one row with a number keeps the column, dashes in the others
        let alpha = AgentStatsTable.children(d, .group(.named("Alpha")))
        XCTAssertEqual(AgentStatsTableView.columns(alpha), AgentStatsTableView.numberColumns)
        XCTAssertEqual(AgentStatsTableView.hiddenColumns(alpha), [])
        XCTAssertTrue(AgentStatsTableView.hiddenNote([]) == nil)
        XCTAssertTrue(AgentStatsTableView.hiddenNote(alpha) == nil)
        XCTAssertEqual(AgentStatsTableView.columns(AgentStatsTable.children(d, .overview)), AgentStatsTableView.numberColumns)
        // no rows: every column stays, nothing to explain
        XCTAssertEqual(AgentStatsTableView.columns([]), AgentStatsTableView.numberColumns)
        XCTAssertEqual(AgentStatsTableView.hiddenColumns([]), [])
        // a non-ledger column empty everywhere: its own reason; QA return is opt-in and never listed
        let bare = [AgentStatsRow(id: "s:a", name: "api", points: 1, spend: 2, closed: 1), AgentStatsRow(id: "s:b", name: "web", points: 3)]
        XCTAssertEqual(AgentStatsTableView.columns(bare), [.points, .spend, .closed])
        XCTAssertEqual(AgentStatsTableView.hiddenColumns(bare), [.prs, .perClosed, .capacityShare, .compactions, .rewrites])
        // Closed shows (api closed 1) but nobody has Pts / entry: its own reason; PRs merged is only generic
        XCTAssertEqual(AgentStatsTableView.hiddenNote(bare),
                       "Pts / entry not shown: no entry closed in this window. "
                       + "PRs merged, Of capacity, Compactions, Idle rewrites not shown: no row has a value in this window.")
        // Closed shows with a Pts / entry too, only PRs merged empty: generic, never "no session is linked"
        let noPrs = [AgentStatsRow(id: "s:a", name: "api", points: 1, spend: 2, closed: 1, perClosed: 4)]
        XCTAssertEqual(AgentStatsTableView.hiddenNote(noPrs),
                       "PRs merged, Of capacity, Compactions, Idle rewrites not shown: no row has a value in this window.")
        // nothing linked: Closed is hidden too, so the three ledger columns say so
        let unlinked = [AgentStatsRow(id: "s:a", name: "api", points: 1, spend: 2, capacityShare: 0.1, compactions: 1, rewrites: 0.5)]
        XCTAssertEqual(AgentStatsTableView.hiddenNote(unlinked),
                       "Closed, PRs merged, Pts / entry not shown: no session here is linked to a ledger project.")
        // a group linked to a project that closed nothing and merged nothing: Closed shows as 0
        let zero = [AgentStatsRow(id: "s:a", name: "api", points: 1, spend: 2, closed: 0, prs: 0, capacityShare: 0.1, compactions: 1, rewrites: 0.5)]
        XCTAssertEqual(AgentStatsTableView.hiddenNote(zero), "Pts / entry not shown: no entry closed in this window.")
        let qa = [AgentStatsRow(id: "g:0", name: "Alpha", points: 1, qaReturn: 30)]
        XCTAssertTrue(AgentStatsTableView.columns(qa).contains(.qaReturn))
        XCTAssertFalse(AgentStatsTableView.hiddenColumns(bare + qa).contains(.qaReturn))
    }

    /// The cells follow the shown columns: each column's text is its own number (a hidden column takes no cell).
    func testEachCellShowsItsOwnColumnsNumber() {
        let r = AgentStatsRow(id: "s:a", name: "api", points: 12, spend: 3.5, closed: 2, prs: 1, perClosed: 6, capacityShare: 0.25,
                              compactions: 4, rewrites: 0.5, qaReturn: 30)
        XCTAssertEqual(AgentStatsTableView.numberColumns.map { AgentStatsTableView.cellText($0, r) },
                       ["12.0", "$3.50", "2", "1", "6.0", "25%", "4", "$0.50"])
        XCTAssertEqual(AgentStatsTableView.cellText(.qaReturn, r), "30.0")
        XCTAssertTrue(AgentStatsTableView.cellText(.prs, AgentStatsRow(id: "x", name: "x")) == nil, "nil: the dash")
        // sort reads the same per-column number
        XCTAssertEqual(AgentStatsColumn.allCases.map { $0.value(r) }, [nil, 12, 3.5, 2, 1, 6, 0.25, 30, 4, 0.5])
    }

    // MARK: titles (#2348 G5's wiring)

    func testOpenStatsShowsTheAppTitleForASessionKeyedByItsClaudeId() throws {
        let w = AgentWindowD1Tests()
        let id = "0b7c2f3e-1111-2222-3333-444455556666"
        let titled = w.session("api", .idle, alias: "api-qa", path: "/Users/example/t.jsonl")   // its Claude id: `id`
        let m = w.windowModel(w.store([titled]))
        defer { m.close() }
        m.setVisible(true)
        m.statsBins = { [] }
        m.openStats()
        let st = try XCTUnwrap(m.stats)
        XCTAssertEqual(st.titles, [id: "api-qa"])
        XCTAssertEqual(st.displayName(id), "api-qa", "the stats name is the Claude id: the app title shows")
        XCTAssertEqual(st.displayName("web"), "web")
        XCTAssertEqual(st.level.crumbs(named: st.displayName).map(\.title), ["All sessions"])
        m.openStats(.session(.ungrouped, id))
        XCTAssertEqual(m.stats?.level.crumbs(named: m.stats?.displayName ?? { $0 }).last?.title, "api-qa", "the crumb too")
    }
}
