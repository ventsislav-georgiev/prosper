import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2451: the Agents window's sidebar refresh at the field's scale (19 live sessions with PR lines and merged counts,
/// 28 History records, one session group, the window shown). A full sidebar build measured every live row's PR chips
/// (CoreText) and looked up its merged count's SF Symbol image (NSImage) for a budget that is unbounded, so the answer
/// never depended on a width. Rows count the work (AgentIsland.measures), never time; the benchmark row prints its
/// timings for the report. Fakes only: the store, the list call and the clock are seams; no dch, no window shown.
final class AgentSidebarRefreshCostTests: XCTestCase {
    static let dir = AgentWindowRemoteRowsTests.dir
    static let now = AgentWindowD1Tests.now
    /// The steps refresh records as their own floored ops, in the order they run, then the whole op.
    /// #2509: an activity-only refresh (the age tick) records the re-age step after build's checks; a full build does not.
    static let order = ["build", "reage", "settle", "follow", "land"].map { "sidebar.refresh.\($0)" } + ["sidebar.refresh"]
    static let steps = Set(order.dropLast())

    static func pr(_ repo: String, _ num: Int) -> DchSessionMeta.PR {
        .init(url: "https://github.com/\(repo)/pull/\(num)", repo: repo, num: num, title: "Change \(num)")
    }

    /// Session i of the field's list: states in turn, 0 to 3 open PRs, a merged count on most.
    static func session(_ i: Int, state: AgentState? = nil, ago: TimeInterval = 0, alias: String = "",
                        prs extra: Int = 0) -> AgentSession {
        let states: [AgentState] = [.working, .idle, .done, .blocked]
        let prs = (0..<(i % 4 + extra)).map { pr("example/service-\(i)", 100 + $0) }
        let meta = DchSessionMeta(openPRs: prs, merged: i % 5 == 0 ? nil : 10 * i)
        return AgentSession(key: AgentSessionKey(dir: dir, name: "api-\(i)"), alias: alias, activity: now - 60 * Double(i) - ago,
                            state: state ?? states[i % 4], agents: i % 3, meta: meta, version: "1.80.0")
    }

    static func list(_ n: Int = 19) -> [AgentSession] { (1...n).map { session($0) } }

    static func history() -> [DchHistoryRecord] {
        (1...28).map { i in
            var r = DchHistoryRecord(key: AgentSessionKey(dir: dir, name: "old-\(i)"), ended: now - 600 * Double(i), end: "exit 0")
            r.cwd = "/Users/example/old-\(i)"
            return r
        }
    }

    @MainActor
    func model() -> (AgentWindowModel, AgentIslandStore) {
        let (m, store, _) = AgentWindowRemoteRowsTests().model(AgentWindowRemoteRowsTests.Lister(nil), sessions: Self.list())
        store.sessionGroups = [SessionGroup(id: "g1", name: "Group 1", pattern: "api-1*")]
        store.history = Self.history()
        return (m, store)
    }

    static var measures: Int { AgentIsland.measures.withLock { $0 } }

    /// (a) an unbounded budget gives what the measuring path gives for a budget nothing reaches, and measures nothing.
    func testUnboundedPRChipsMeasureNothingAndMatchTheMeasuredAnswer() {
        let long = String(repeating: "r", count: 40)
        for n in [0, 1, 2, 3, 4, 7] {
            for merged in [nil, 3, 100_000] as [Int?] {
                let prs = (0..<n).map { Self.pr($0 % 2 == 0 ? "example/\(long)" : "example/web", 10 + $0) }
                let meta = DchSessionMeta(openPRs: prs + [.init(url: "", repo: "", num: nil, title: "no label")], merged: merged)
                let measured = AgentIsland.prChips(meta, budget: 1e12)
                let before = Self.measures
                let unbounded = AgentIsland.prChips(meta, budget: .infinity)
                XCTAssertEqual(Self.measures, before, "\(n) PRs, merged \(String(describing: merged)): nothing measured")
                XCTAssertEqual(unbounded.chips, measured.chips, "\(n) PRs: the same chips")
                XCTAssertEqual(unbounded.more, measured.more, "\(n) PRs: the same overflow")
                XCTAssertEqual(unbounded.chips.count, min(n, AgentIsland.maxPRChips))
            }
        }
        // A bounded budget still measures (the island's cards).
        let before = Self.measures
        _ = AgentIsland.prChips(DchSessionMeta(openPRs: [Self.pr("example/web", 1)], merged: 2))
        XCTAssertGreaterThan(Self.measures, before)
    }

    /// (b) a count's symbol slot is looked up once per kind, then read back unchanged.
    func testSymbolWidthIsLookedUpOncePerKind() {
        for c in AgentSidebar.Count.allCases {
            let first = AgentIsland.symbolWidth(c)
            let before = Self.measures
            for _ in 0..<20 { XCTAssertEqual(AgentIsland.symbolWidth(c), first, "\(c)") }
            XCTAssertEqual(Self.measures, before, "\(c): no lookup after the first")
            XCTAssertGreaterThan(first, 0)
        }
    }

    /// (c) at the field's scale, every kind of publish a real list makes (a state, a title, an activity tick, a PR, a new
    /// session, an end) refreshes the shown sidebar with no chip measure and no symbol lookup; the rows are a full build's.
    /// Prints the timings of each publish and of each path for the report (never asserted: a loaded machine varies).
    @MainActor
    func testFieldScaleRefreshMeasuresNothing() {
        let (m, store) = model()
        defer { m.close() }
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> String { String(format: "%.3f", Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1e3) }
        XCTAssertEqual(m.rows.count, 19 + 28, "the field's rows")
        var l = Self.list()
        func publish(_ why: String, builds: Bool) {
            let (before, b0) = (Self.measures, m.sectionBuilds)
            let t = clock.measure { store.sessions = l }
            print("#2451 bench publish \(why): \(ms(t)) ms, builds +\(m.sectionBuilds - b0)")
            XCTAssertEqual(Self.measures, before, "\(why): no chip measure, no symbol lookup")
            XCTAssertEqual(m.sectionBuilds - b0, builds ? 1 : 0, why)
            let full = AgentSidebar.sections(sessions: l, history: store.history, sort: store.sort, groups: store.sessionGroups,
                                             details: store.details, now: Self.now)
            XCTAssertTrue(m.sections == full, "\(why): a full build's rows")
        }
        l[2] = Self.session(3, state: .working); publish("state", builds: true)   // api-3 was blocked
        l[4] = Self.session(5, alias: "renamed"); publish("title", builds: true)
        l = l.enumerated().map { i, s in i == 0 ? s : Self.session(i + 1, state: s.state, ago: -1, alias: s.alias) }
        publish("activity", builds: false)
        // #2509: an older session prints and moves ahead of its state's others: re-sorted, no build, a build's rows.
        l[10] = Self.session(11, state: l[10].state, ago: -600, alias: l[10].alias); publish("reorder", builds: false)
        l[6] = Self.session(7, prs: 1); publish("pr", builds: true)
        l.append(Self.session(20)); publish("new session", builds: true)
        l.removeFirst(); publish("ended", builds: true)
        // The paths alone, 50 times each, at the same scale.
        let s = Self.list(), h = Self.history(), g = store.sessionGroups, d = store.details
        let build = clock.measure {
            for _ in 0..<50 { _ = AgentSidebar.sections(sessions: s, history: h, sort: .activity, groups: g, details: d, now: Self.now) }
        }
        let built = AgentSidebar.sections(sessions: s, history: h, sort: .activity, groups: g, details: d, now: Self.now)
        let reage = clock.measure { for _ in 0..<50 { _ = AgentSidebar.reaged(built, sessions: s, sort: .activity, now: Self.now) } }
        let compare = clock.measure { for _ in 0..<50 { _ = built == AgentSidebar.reaged(built, sessions: s, sort: .activity, now: Self.now + 1) } }
        // What the parent paid per build: each live row's chips measured, and its merged symbol looked up afresh.
        let measured = clock.measure {
            for _ in 0..<50 { for x in s { _ = AgentIsland.prChips(x.meta, budget: 1e12) } }
        }
        let size = CTFontGetSize(AgentIslandGeometry.chipFont)
        let symbols = clock.measure {
            for _ in 0..<50 {
                for _ in s {
                    _ = NSImage(systemSymbolName: AgentSidebar.Count.merged.symbol, accessibilityDescription: nil)?
                        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .medium))?.size.width
                }
            }
        }
        let refresh = clock.measure { for _ in 0..<50 { m.refresh() } }
        print("#2451 bench per call (avg of 50): sections \(ms(build / 50)) ms, reaged \(ms(reage / 50)) ms, "
              + "reaged+compare \(ms(compare / 50)) ms, refresh (age tick) \(ms(refresh / 50)) ms, "
              + "parent chip measures for 19 rows \(ms(measured / 50)) ms, parent symbol lookups for 19 rows \(ms(symbols / 50)) ms")
    }

    /// (d) one refresh records its steps as their own ops, in the order they run, inside sidebar.refresh; every step is a
    /// floored op with a reportable name.
    @MainActor
    func testRefreshRecordsItsStepsInOrder() {
        XCTAssertTrue(Self.steps.isSubset(of: PerfRecorder.flooredOps))
        XCTAssertEqual(PerfRecorder.flooredOps.filter { $0.hasPrefix("sidebar.refresh.") }, Self.steps)
        XCTAssertTrue(Self.order.allSatisfy(PerfDiagnostics.isOpName))
        let (m, store) = model()
        defer { m.close() }
        let perf = PerfStore(dir: tempDir())
        PerfRecorder.sink = perf
        PerfRecorder.floorForTests = 0
        defer { PerfRecorder.sink = nil; PerfRecorder.floorForTests = nil }
        func names() -> [String] {
            perf.flush()
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: perf.dir.path)) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
            return files.flatMap { f -> [String] in
                let text = (try? String(contentsOf: perf.dir.appending(path: f), encoding: .utf8)) ?? ""
                return text.split(separator: "\n").compactMap { line in
                    let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                    guard o?["type"] as? String == "op", let n = o?["op"] as? String, n.hasPrefix("sidebar.refresh") else { return nil }
                    return n
                }
            }
        }
        m.refresh()
        XCTAssertEqual(names(), Self.order, "the age tick: the re-age path")
        // #2509: a state change builds: its refresh records every step but the re-age.
        var l = Self.list()
        l[2] = Self.session(3, state: .working)
        let builds = m.sectionBuilds
        store.sessions = l
        XCTAssertEqual(m.sectionBuilds, builds + 1)
        XCTAssertEqual(names(), Self.order + Self.order.filter { $0 != "sidebar.refresh.reage" }, "a build records no re-age step")
    }
}
