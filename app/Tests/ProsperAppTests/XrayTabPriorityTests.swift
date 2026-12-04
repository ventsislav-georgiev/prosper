import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2145 (operator 2026-11-29: "the order should be by priority of the user ... prs, questions, schedules, agents,
/// shells" and "tasks, memory, prompts, search, refs"): the top strip and the bottom pane's tabs in that order; Questions
/// and Schedules drawn in the bottom pane with their counts, their poll and countdowns only while shown there; a stored
/// Questions or Schedules tab moves to the bottom pane. Fakes only: scratch defaults, never-shown windows, no dch.
@MainActor
final class XrayTabPriorityTests: XCTestCase {
    static let keys = ["xrayLastTab", "xrayBottomTab", "xrayBottomFraction"]

    /// The three keys cleared in the scratch defaults and the shared bottom pane put back after.
    func withClearedKeys(_ body: () throws -> Void) rethrows {
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        let saved = Self.keys.map { Preferences.defaults.object(forKey: $0) }
        let b = XrayBottomPane.shared, tab = b.tab
        defer {
            b.tab = tab
            b.reset()
            for (k, v) in zip(Self.keys, saved) { Preferences.defaults.set(v, forKey: k) }
        }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
        try body()
    }

    /// XrayDrawerWidthTests.sevenTabs' panel: every tab with rows (Refs behind its gate, which the caller opens).
    static func sevenTabs() -> XrayPanelModel {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        p.fromDch = { true }
        p.apply(tasks: (0, XrayPanelTasksTests.tasksOut), memory: (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)),
                chapters: (0, XrayRefsParseTests.object(refs: XrayRefsTabTests.three)), refsOnly: false)
        p.searchable = true
        p.takeQuestions((0, XrayQuestionsTabTests.out))
        p.schedules = XraySchedules.parse(XrayFollowSchedulesTests.schedules([XrayFollowSchedulesTests.cron("c1")]).map { Data($0.utf8) })
        return p
    }

    /// Red at base: the strip drew Prompts, Refs, Search, Tasks, Questions, Memory, Schedules (XrayPanel.swift:17).
    func testTopStripOrder() {
        let gate = XrayPanels.refsTab
        defer { XrayPanels.refsTab = gate }
        XrayPanels.refsTab = { true }
        let p = Self.sevenTabs()
        XCTAssertEqual(XrayTabStrip.items(p).map(\.tab), [.tasks, .memory, .prompts, .search, .refs], "the drawn strip")
        XCTAssertTrue(p.has(.questions) && p.has(.schedules), "control: both have rows")
    }

    /// Red at base: Agents, Shells, PRs (XrayPanel.swift:1320), no Questions or Schedules. The drawn strip, read through AX.
    func testBottomStripOrder() throws {
        XCTAssertEqual(XrayBottomTab.allCases.map(\.rawValue), ["PRs", "Questions", "Schedules", "Agents", "Shells"])
        _ = ThemeStore.shared   // #1510
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        try withClearedKeys {
            let b = XrayBottomPane.shared
            b.reset()
            let spoken = XrayBottomTab.allCases.map(\.spoken)
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, total: 600), CGSize(width: 480, height: 600))
            defer { win.contentView = nil; win.close() }
            let tree = AXTreeSupport.poll(host) { t in spoken.allSatisfy { s in t.contains { $0.reads(s) } } }
            var drawn: [String] = []   // the first node reading each name, in tree order (a label repeated on a child counts once)
            for n in tree { if let s = spoken.first(where: { n.reads($0) }), !drawn.contains(s) { drawn.append(s) } }
            XCTAssertEqual(drawn, ["Pull requests", "Questions", "Schedules", "Agents", "Shells"])
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// Red at base (no Questions or Schedules bottom tab): each draws the panel's list with its count in the tab's title;
    /// the top strip has neither.
    func testQuestionsAndSchedulesDrawInTheBottomPane() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        try withClearedKeys {
            let p = Self.sevenTabs()
            XCTAssertFalse(XrayTabStrip.items(p).contains { $0.tab == .questions || $0.tab == .schedules }, "not on top")
            let b = XrayBottomPane.shared
            b.reset()
            for (tab, title, row) in [(XrayBottomTab.questions, "Questions, 2 open", "Which port?"), (.schedules, "Schedules, 1 pending", "check CI")] {
                b.tab = tab
                XCTAssertEqual(XrayBottomTitles.title(p, tab), tab == .questions ? "Questions 2" : "Schedules 1")
                let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, panel: p, total: 600), CGSize(width: 480, height: 600))
                defer { win.contentView = nil; win.close() }
                let tree = AXTreeSupport.poll(host) { t in t.contains { $0.reads(title) } && t.contains { $0.names.contains { $0.contains(row) } } }
                XCTAssertTrue(tree.contains { $0.reads(title) && $0.selected }, "\(tab): \(tree.map(\.names))")
                XCTAssertTrue(tree.contains { $0.names.contains { $0.contains(row) } }, "\(tab): its row is drawn")
            }
            XCTAssertEqual(XrayBottomTitles.title(nil, .questions), "Questions", "no panel: the name alone")
        }
    }

    /// The panel's `below` follows the shared bottom pane: its tab while unfolded, nil folded or on another tab.
    func testBelowFollowsTheBottomPane() {
        withClearedKeys {
            let b = XrayBottomPane.shared, p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
            b.show(.questions)
            XCTAssertEqual(p.below(), .questions)
            b.dragged(by: 10_000, in: 600)
            b.ended()
            XCTAssertTrue(p.below() == nil, "folded: not shown")
            b.show(.schedules)
            XCTAssertEqual(p.below(), .schedules)
            b.show(.prs)
            XCTAssertTrue(p.below() == nil, "PRs is not the panel's")
        }
    }

    /// The countdown ticker (schedulesTick) counts a redraw only while Schedules shows below. Red with `below ==
    /// .schedules` dropped from the tick (mutant 2145-sched-tick-always).
    func testScheduleCountdownTicksOnlyWhileShownBelow() {
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        let clock = XrayFollowTests.Clock()
        p.now = { clock.t }
        p.paneState = { (true, true) }
        p.schedules = XraySchedules.parse(XrayFollowSchedulesTests.schedules([XrayFollowSchedulesTests.wakeup(next: 90)]).map { Data($0.utf8) })
        var shown: XrayTab?
        p.below = { shown }
        p.bottomFolded = { false }   // #2392: a folded shared bottom pane polls Questions; not this row's case
        let r0 = p.schedulesRedraws
        for s in 1...5 { clock.t = XrayFollowSchedulesTests.base + TimeInterval(s); p.tick() }
        XCTAssertEqual(p.schedulesRedraws, r0, "not shown: no countdown redraw")
        shown = .schedules
        clock.t = XrayFollowSchedulesTests.base + 6; p.tick()
        XCTAssertEqual(p.schedulesRedraws, r0 + 1, "shown: the second moved")
        p.stop()
    }

    /// The stored-state table (scratch defaults): a stored top tab of Questions or Schedules opens the bottom pane at it
    /// and the top on Tasks (rewritten once); anything unknown reads the defaults, Tasks and PRs. Red at base: Prompts and
    /// Agents were the defaults and Questions stayed on top.
    func testStoredTabsMigrate() {
        let table: [(last: String?, bottom: String?, top: XrayTab, below: XrayBottomTab)] = [
            (nil, nil, .tasks, .prs),
            ("Questions", nil, .tasks, .questions),
            ("Schedules", "Agents", .tasks, .schedules),
            ("Memory", "Shells", .memory, .shells),
            ("Responses", "Bogus", .tasks, .prs),
            ("Prompts", "Questions", .prompts, .questions),
        ]
        for r in table {
            withClearedKeys {
                if let l = r.last { Preferences.defaults.set(l, forKey: "xrayLastTab") }
                if let b = r.bottom { Preferences.defaults.set(b, forKey: "xrayBottomTab") }
                XCTAssertEqual(XrayBottomPane().tab, r.below, "\(r)")   // a new drawer's bottom pane, read first
                XCTAssertEqual(Preferences.xrayLastTab, r.top, "\(r)")
                XCTAssertEqual(Preferences.xrayBottomTab, r.below, "\(r): read again")
                if r.last == "Questions" || r.last == "Schedules" {
                    XCTAssertEqual(Preferences.defaults.string(forKey: "xrayLastTab"), "Tasks", "rewritten once")
                }
            }
        }
        withClearedKeys {
            Preferences.xrayLastTab = .questions
            XCTAssertEqual(Preferences.defaults.string(forKey: "xrayLastTab"), "Tasks", "a bottom tab is never stored on top")
        }
    }

    /// A tab asked for by name: Questions and Schedules route to the bottom pane, the top on Tasks; a top one stays.
    func testRouteByName() {
        XCTAssertTrue(XrayTab.questions.route == (.tasks, .questions))
        XCTAssertTrue(XrayTab.schedules.route == (.tasks, .schedules))
        for t in XrayTab.allCases where t.top { XCTAssertTrue(t.route == (t, nil), "\(t)") }
        XCTAssertEqual(XrayPanelModel(target: XrayChaptersTests.local, tab: .schedules).tab, .tasks, "never a bottom tab on top")
    }
}

extension AgentWindowD1Tests {
    /// #2145: an open by name on Questions (the coming header questions group, a follow) opens the drawer on Tasks and
    /// the bottom pane at Questions, unfolded; the count group for Questions does too. Red with the toggleXray route
    /// dropped (mutant 2145-route-dropped): the panel's tab stays Questions and the bottom pane does not move.
    @MainActor
    func testXrayOpenOnQuestionsRoutesToTheBottomPane() throws {
        try withBottomPane {
            try xrayButtonSeams([1, 78, 0]) { _ in
                try xrayButtonSplit { m, win, _, web in
                    let panels = XrayPanels.shared, b = XrayBottomPane.shared
                    b.tab = .prs
                    b.dragged(by: 10_000, in: 600)
                    b.ended()
                    XCTAssertTrue(win.toggleXray(on: .questions))
                    XCTAssertEqual(panels.open[m.layout.focused]?.tab, .tasks, "the top on Tasks")
                    XCTAssertEqual(b.tab, .questions, "the bottom pane at Questions")
                    XCTAssertFalse(b.collapsed, "unfolded")
                    AgentsNSWindow.xrayCountClicked(.schedules, pane: web, in: win)
                    XCTAssertEqual(panels.open[web]?.target.name, "web")
                    XCTAssertEqual(b.tab, .schedules)
                    panels.open = [:]
                }
            }
        }
    }
}
