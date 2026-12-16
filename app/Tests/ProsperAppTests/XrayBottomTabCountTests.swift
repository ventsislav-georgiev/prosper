import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2241 (operator 2026-11-30: "pending prs do not have a count on the tab, which is inconsistent with all others"): the
/// bottom strip's PRs, Agents and Shells tabs carry the count of the rows their list shows, as Questions and Schedules do;
/// a known empty list counts 0 ("Questions 0"), an unknown one (#2200) shows the name alone; the merged footer is never
/// counted. Offscreen only: views are hosted in never-shown windows; the store is a fresh AgentIslandStore; no dch runs.
@MainActor
final class XrayBottomTabCountTests: XCTestCase {
    static let keys = ["xrayBottomFraction", "xrayBottomTab"]
    static let sessionTabs: [XrayBottomTab] = [.prs, .agents, .shells]

    /// Runs `body` at UI scale 1.0 with the bottom pane's keys cleared in the scratch defaults, put back after.
    func withClearedKeys(_ body: () throws -> Void) rethrows {
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        let saved = Self.keys.map { Preferences.defaults.object(forKey: $0) }
        let scale = ThemeRuntime.scale
        defer {
            for (k, v) in zip(Self.keys, saved) { Preferences.defaults.set(v, forKey: k) }
            ThemeRuntime.scale = scale
        }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
        ThemeRuntime.scale = 1.0
        try body()
    }

    func titles(_ s: AgentSession?) -> [String] {
        Self.sessionTabs.map { XrayBottomTitles.title($0, count: XrayBottomTitles.count($0, s)) }
    }

    func spoken(_ s: AgentSession?) -> [String] {
        Self.sessionTabs.map { XrayBottomTitles.spoken($0, count: XrayBottomTitles.count($0, s)) }
    }

    /// Red at TIP (no count). Mutants 2241-agents-all-states, 2241-prs-unlabelled and 2241-spoken-bare fail here: the
    /// fixture's 3 live subagents (1 done is not listed), 2 shells, 2 open PRs (3 merged are the footer); each count is
    /// the number of rows its list builds.
    func testKnownListsCountTheirRows() {
        let s = XrayBottomPaneTests.session()
        XCTAssertEqual(titles(s), ["PRs 2", "Agents 3", "Shells 2"])
        XCTAssertEqual(spoken(s), ["Pull requests, 2 open", "Agents, 3 running", "Shells, 2 running"])
        XCTAssertEqual(XrayBottomTitles.count(.agents, s), XrayBottomAgents(s, now: XrayBottomPaneTests.now).lines?.count)
        XCTAssertEqual(XrayBottomTitles.count(.shells, s), XrayBottomShells(s, now: XrayBottomPaneTests.now).lines?.count)
        XCTAssertEqual(XrayBottomTitles.count(.prs, s), XrayBottomPRs(s).lines?.count)
        XCTAssertTrue(XrayBottomTitles.count(.questions, s) == nil && XrayBottomTitles.count(.schedules, s) == nil,
                      "the panel's tabs keep the panel's count")
    }

    /// Red at TIP. Mutants 2241-prs-merged and 2241-prs-unlabelled fail here: 141 merged PRs are the footer, never the
    /// count, and an open PR the list cannot label (no pull URL, no number) is no row and no count.
    func testPRsCountNeverTheMergedFooterNorAnUnlistedPR() {
        var s = XrayBottomPaneTests.session()
        s.meta = DchSessionMeta(openPRs: [
            DchSessionMeta.PR(url: "https://github.com/acme/repo/pull/12", repo: "acme/repo", num: 12, title: "PR 12"),
            DchSessionMeta.PR(url: "https://example.com/x", repo: "", num: nil, title: "no label"),
        ], merged: 141)
        XCTAssertEqual(XrayBottomPRs(s).lines?.count, 1, "control: the list shows one row")
        XCTAssertEqual(XrayBottomTitles.title(.prs, count: XrayBottomTitles.count(.prs, s)), "PRs 1")
        XCTAssertEqual(XrayBottomTitles.spoken(.prs, count: XrayBottomTitles.count(.prs, s)), "Pull requests, 1 open")
        s.meta = DchSessionMeta(openPRs: [], merged: 141)
        XCTAssertEqual(XrayBottomTitles.title(.prs, count: XrayBottomTitles.count(.prs, s)), "PRs 0", "only merged: none open")
    }

    /// Red at TIP. Mutant 2241-zero-hidden fails here: a known empty list counts 0, as "Questions 0" and "Schedules 0".
    func testKnownEmptyListsCountZero() {
        var s = XrayBottomPaneTests.session()
        (s.subagents, s.shells, s.meta) = ([DchSubagent(state: "done", id: "a0")], [], DchSessionMeta(openPRs: [], merged: 3))
        XCTAssertEqual(titles(s), ["PRs 0", "Agents 0", "Shells 0"])
        XCTAssertEqual(spoken(s), ["Pull requests, 0 open", "Agents, 0 running", "Shells, 0 running"])
    }

    /// Red with the guards reverted. Mutants 2241-unknown-zero and 2241-prs-unknown-zero fail here (#2200): no session
    /// (a remote row, a History record), no `subagents` from dch, no meta, or a meta without a `prs` object: the name
    /// alone, never 0.
    func testUnknownListsShowTheNameAlone() {
        XCTAssertEqual(titles(nil), ["PRs", "Agents", "Shells"])
        XCTAssertEqual(spoken(nil), ["Pull requests", "Agents", "Shells"])
        var s = XrayBottomPaneTests.session()
        s.subagents = nil
        s.meta = nil
        XCTAssertEqual(titles(s), ["PRs", "Agents", "Shells 2"])
        s.meta = DchSessionMeta(openPRs: [], merged: 5, hasPRs: false)
        XCTAssertEqual(titles(s).first, "PRs", "#2200: no prs object")
        XCTAssertEqual(spoken(s).first, "Pull requests")
    }

    /// Red at TIP. Mutant 2241-no-session-title fails here: the strip, hosted with the store, reads each count through
    /// VoiceOver; a remote target (no live local session) reads the names alone; a store publish that changes the shells
    /// moves the Shells count and builds the strip itself no more (the title's own observer redraws it, as Questions').
    func testStripReadsTheCountsAndAPublishRedrawsOnlyTheTitles() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        try withClearedKeys {
            let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
            store.sessions = [XrayBottomPaneTests.session()]
            let b = XrayBottomPane.shared, saved = b.tab
            defer { b.tab = saved; b.reset(); XrayBottomTitles.probe = nil }
            b.reset()
            b.tab = .questions
            let remote = XrayTarget(name: "host:api", dir: nil)
            do {
                let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, target: remote, store: store, total: 600),
                                                       CGSize(width: 480, height: 600))
                defer { win.contentView = nil; win.close() }
                let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads("Shells") } }
                for name in ["Pull requests", "Agents", "Shells"] { XCTAssertTrue(tree.contains { $0.reads(name) }, "\(name): \(tree.map(\.names))") }
                XCTAssertFalse(win.isVisible, "never shown")
            }
            var log: [String] = []
            XrayBottomTitles.probe = { log.append($0) }
            let t = XrayTarget(name: "api", dir: XrayBottomPaneTests.dir)
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, target: t, store: store, total: 600), CGSize(width: 480, height: 600))
            defer { win.contentView = nil; win.close() }
            let want = ["Pull requests, 2 open", "Agents, 3 running", "Shells, 2 running"]
            let tree = AXTreeSupport.poll(host) { n in want.allSatisfy { w in n.contains { $0.reads(w) } } }
            for w in want { XCTAssertTrue(tree.contains { $0.reads(w) }, "\(w): \(tree.map(\.names))") }
            func settle() { for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() } }
            settle()
            let strips = log.filter { $0 == "strip" }.count, shells = log.filter { $0 == "Shells" }.count
            XCTAssertGreaterThan(strips, 0, "drawn")
            var one = XrayBottomPaneTests.session()
            one.shells = Array(one.shells.prefix(1))
            store.sessions = [one]
            let after = AXTreeSupport.poll(host) { $0.contains { $0.reads("Shells, 1 running") } }
            XCTAssertTrue(after.contains { $0.reads("Shells, 1 running") }, "\(after.map(\.names))")
            settle()
            XCTAssertEqual(log.filter { $0 == "strip" }.count, strips, "a store publish builds no strip")
            XCTAssertGreaterThan(log.filter { $0 == "Shells" }.count, shells, "the Shells title redrew")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }
}
