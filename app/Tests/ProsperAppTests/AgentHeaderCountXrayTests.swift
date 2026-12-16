import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2066 (operator 2026-11-27: "drop the popups"): the pane header's agents, shells and open PRs count groups open the
/// window's one drawer for that pane's session, at their bottom tab, unfolded; buttons for VoiceOver with the count words
/// as the value; plain counts with the X-ray gate closed. Fakes only: a fake dch gate and runner, never-shown windows, no
/// event posted (the click is the action the button runs).
extension AgentWindowD1Tests {
    /// The bottom pane's keys cleared in the scratch defaults and its shared state put back after.
    @MainActor
    func withBottomPane(_ body: () throws -> Void) rethrows {
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        let keys = XrayBottomPaneTests.keys, saved = keys.map { Preferences.defaults.object(forKey: $0) }
        let b = XrayBottomPane.shared, tab = b.tab
        defer {
            b.tab = tab
            b.reset()
            for (k, v) in zip(keys, saved) { Preferences.defaults.set(v, forKey: k) }
        }
        try body()
    }

    /// Red at TIP (no xrayCountClicked). Mutant count-click-no-tab (the show call dropped) fails the tab and unfold lines.
    /// A click on web's shells group focuses web, opens the drawer for web's session, on Shells; a second click (agents,
    /// the bottom pane folded meanwhile) keeps it open (no toggle), on Agents, unfolded; PRs likewise.
    @MainActor
    func testXrayCountGroupClickOpensTheDrawerAtItsTab() throws {
        try withBottomPane {
            try xrayButtonSeams([1, 78, 0]) { _ in
                try xrayButtonSplit { m, win, api, web in
                    let panels = XrayPanels.shared, b = XrayBottomPane.shared
                    b.tab = .agents
                    XCTAssertEqual(m.layout.focused, api, "control: api focused")
                    AgentsNSWindow.xrayCountClicked(.shells, pane: web, in: win)
                    XCTAssertEqual(m.layout.focused, web, "the click focuses its own pane")
                    XCTAssertEqual(panels.open[web]?.target.name, "web", "the drawer opens for web's session")
                    XCTAssertTrue(panels.open[api] == nil, "one drawer per window")
                    XCTAssertEqual(b.tab, .shells, "at the Shells tab")
                    b.dragged(by: 10_000, in: 600)
                    b.ended()
                    XCTAssertTrue(b.collapsed, "control: folded")
                    AgentsNSWindow.xrayCountClicked(.agents, pane: web, in: win)
                    XCTAssertEqual(panels.open[web]?.target.name, "web", "an open drawer stays open (no toggle)")
                    XCTAssertEqual(b.tab, .agents)
                    XCTAssertFalse(b.collapsed, "unfolded")
                    AgentsNSWindow.xrayCountClicked(.prs, pane: web, in: win)
                    XCTAssertEqual(panels.open[web]?.target.name, "web")
                    XCTAssertEqual(b.tab, .prs)
                    AgentsNSWindow.xrayCountClicked(.shells, pane: api, in: nil)
                    XCTAssertEqual(b.tab, .prs, "no window: nothing")
                }
            }
            try xrayButtonSeams(nil) { _ in
                try xrayButtonSplit { _, win, _, web in
                    XrayBottomPane.shared.tab = .agents
                    AgentsNSWindow.xrayCountClicked(.shells, pane: web, in: win)
                    XCTAssertTrue(XrayPanels.shared.open.isEmpty, "gate closed: no drawer")
                    XCTAssertEqual(XrayBottomPane.shared.tab, .agents, "and no tab change")
                }
            }
        }
    }

    /// #2228 (operator 2026-11-27: each count icon opens the drawer at its tab; #2051-#2053 filled the tabs, so QA R2066a
    /// F1's hold is over): with the gate open the header's agents and shells groups are "Show subagents"/"Show shells"
    /// buttons, their words the value; merged stays a plain count; with the gate closed all are plain. Red at TIP (the
    /// header passed no `show`: plain counts). Mutant 2228-header-unwired (the header's `show:` dropped) fails it.
    @MainActor
    func testHeaderCountGroupsAreButtonsOnlyWithTheGateOpen() throws {
        _ = ThemeStore.shared   // #1510
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1.0
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let s = session("api", .idle, agent: "claude")
        let m = windowModel(store([s]))
        m.setVisible(true)
        defer { m.close() }
        m.select(.live(s.key))
        var row = try XCTUnwrap(m.selectedRow)
        row.agents = 2
        row.shells = [DchShell(id: "1", pid: 1, started: 0, command: "make")]
        row.merged = 3
        row.prCount = 1
        let pane = m.layout.focused
        func tree() -> [AXTreeNode] {
            let header = AgentSessionHeader(row: row, session: s, cwd: nil, open: {}, xrayPane: pane)
            let (win, host) = AXTreeSupport.hosted(header.frame(width: 900, height: 60, alignment: .top), CGSize(width: 900, height: 60))
            defer { win.contentView = nil; win.close() }
            host.layoutSubtreeIfNeeded()
            let t = AXTreeSupport.poll(host) { $0.contains { $0.reads("3 merged pull requests") } }
            XCTAssertFalse(win.isVisible, "never shown")
            return t
        }
        let groups = [("Show subagents", "2 agents"), ("Show shells", "1 running shell")]
        try xrayButtonSeams([1, 78, 0]) { _ in
            let t = tree()
            for (label, words) in groups {
                let b = t.filter { $0.label == label && !$0.ignored }
                XCTAssertEqual(b.count, 1, "gate open: one \(label) button in \(t.map(\.names))")
                XCTAssertEqual(b.first?.role, "AXButton", label)
                XCTAssertEqual(b.first?.value, words, "\(label): its words the value")
            }
            XCTAssertTrue(t.contains { $0.reads("3 merged pull requests") && $0.role != "AXButton" }, "merged: a plain count")
            XCTAssertFalse(t.contains { $0.label == "Show pull requests" }, "the header draws no open PRs group (AgentRowSymbolsTests)")
        }
        try xrayButtonSeams(nil) { _ in
            let t = tree()
            for (label, words) in groups {
                XCTAssertFalse(t.contains { $0.label == label && !$0.ignored }, "gate closed: no \(label) button")
                XCTAssertTrue(t.contains { $0.reads(words) && $0.role != "AXButton" }, "gate closed: \(words) as a plain count")
            }
        }
    }

    /// Red at TIP (AgentCountGroups has no `show`). With `show` an open PRs group is a "Show pull requests" button that
    /// runs show(.prs), its words the value; without `show` (the sidebar rows) every group stays a plain count.
    @MainActor
    func testXrayCountGroupOpenPRsIsAButtonOnlyWithShow() {
        _ = ThemeStore.shared   // #1510
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        func tree(_ show: (@MainActor (XrayBottomTab) -> Void)?) -> [AXTreeNode] {
            let v = AgentCountGroups(counts: [(.open, 1), (.merged, 2)], size: 11, show: show)
            let (win, host) = AXTreeSupport.hosted(v.frame(width: 300, height: 30), CGSize(width: 300, height: 30))
            defer { win.contentView = nil; win.close() }
            let t = AXTreeSupport.poll(host) { $0.contains { $0.reads("2 merged pull requests") } }
            XCTAssertFalse(win.isVisible, "never shown")
            return t
        }
        let with = tree { _ in }
        let b = with.filter { $0.label == "Show pull requests" && !$0.ignored }
        XCTAssertEqual(b.count, 1, "\(with.map(\.names))")
        XCTAssertEqual(b.first?.role, "AXButton")
        XCTAssertEqual(b.first?.value, "1 open pull request")
        XCTAssertEqual(XrayBottomTab(.open), .prs, "the group's tab")
        XCTAssertTrue(XrayBottomTab(.merged) == nil, "merged opens nothing")
        let without = tree(nil)
        XCTAssertFalse(without.contains { $0.role == "AXButton" }, "the sidebar's groups: no button")
        XCTAssertTrue(without.contains { $0.reads("1 open pull request") })
    }

    /// #2228: the closure the pane header builds for its agents, shells and open PRs groups (AgentSessionHeader.countClick)
    /// focuses its pane and opens that pane's drawer at the group's tab, unfolded; no pane or the gate closed: no closure.
    /// Red at TIP (no countClick). Mutant 2228-header-tab-fixed (the closure always opens Questions) fails the tab lines.
    @MainActor
    func testHeaderCountClosureOpensEachTab() throws {
        try withBottomPane {
            let b = XrayBottomPane.shared
            try xrayButtonSeams([1, 78, 0]) { _ in
                try xrayButtonSplit { m, win, api, web in
                    let panels = XrayPanels.shared, row = try XCTUnwrap(m.selectedRow)
                    b.tab = .questions
                    XCTAssertEqual(m.layout.focused, api, "control: api focused")
                    let click = try XCTUnwrap(AgentSessionHeader.countClick(row, pane: web, window: { _ in win }), "gate open: buttons")
                    click(.shells)
                    XCTAssertEqual(m.layout.focused, web, "the click focuses its own pane")
                    let open = panels.open[web]
                    XCTAssertEqual(open?.target.name, "web", "the drawer opens for web's session")
                    XCTAssertEqual(b.tab, .shells, "at Shells")
                    b.dragged(by: 10_000, in: 600)
                    b.ended()
                    XCTAssertTrue(b.collapsed, "control: folded")
                    click(.agents)
                    XCTAssertTrue(open != nil && panels.open[web] === open, "an open drawer stays open (no toggle)")
                    XCTAssertEqual(b.tab, .agents, "at Agents")
                    XCTAssertFalse(b.collapsed, "unfolded")
                    click(.prs)
                    XCTAssertEqual(b.tab, .prs, "at PRs")
                    XCTAssertTrue(AgentSessionHeader.countClick(row, pane: nil) == nil, "no pane: plain counts")
                    panels.open = [:]
                }
            }
            try xrayButtonSeams(nil) { _ in
                try xrayButtonSplit { m, _, _, web in
                    let row = try XCTUnwrap(m.selectedRow)
                    XCTAssertTrue(AgentSessionHeader.countClick(row, pane: web) == nil, "gate closed: plain counts")
                }
            }
        }
    }

    /// #2228 (operator 2026-11-30: "clicking agents or shells does nothing"): a sidebar row's count group click
    /// (AgentSidebarRowView.countClick, the row built with its window's model) puts the row's session in view as the row's
    /// click does (web's pane takes the focus) and opens that pane's drawer at the group's tab, unfolded; again on an open
    /// drawer: the same drawer, the new tab. Gate closed: the click is the row's click alone (web selected, its pane
    /// focused) and opens no drawer (review R2228a: never a dead click). Red at TIP (no countClick). Mutant
    /// 2228-sidebar-no-select (model.click dropped) fails both focus lines.
    @MainActor
    func testSidebarCountClickOpensTheDrawerAtItsTab() throws {
        try withBottomPane {
            let b = XrayBottomPane.shared
            try xrayButtonSeams([1, 78, 0]) { _ in
                try xrayButtonSplit { m, win, api, web in
                    let panels = XrayPanels.shared
                    let row = try XCTUnwrap(m.rows.first { $0.session?.key.name == "web" }, "web's sidebar row")
                    b.tab = .questions
                    XCTAssertEqual(m.layout.focused, api, "control: api focused")
                    let click = try XCTUnwrap(AgentSidebarRowView.countClick(row, model: m), "a button")
                    click(.shells)
                    XCTAssertEqual(m.layout.focused, web, "the pane showing the row's session takes the focus")
                    let open = panels.open[web]
                    XCTAssertEqual(open?.target.name, "web", "the drawer opens for web's session")
                    XCTAssertTrue(panels.open[api] == nil, "one drawer per window")
                    XCTAssertEqual(b.tab, .shells, "at Shells")
                    b.dragged(by: 10_000, in: 600)
                    b.ended()
                    XCTAssertTrue(b.collapsed, "control: folded")
                    click(.agents)
                    XCTAssertTrue(open != nil && panels.open[web] === open, "an open drawer stays open (no toggle)")
                    XCTAssertEqual(b.tab, .agents, "at Agents")
                    XCTAssertFalse(b.collapsed, "unfolded")
                    click(.prs)
                    XCTAssertEqual(b.tab, .prs, "at PRs")
                    panels.open = [:]
                }
            }
            try xrayButtonSeams(nil) { _ in
                try xrayButtonSplit { m, win, api, web in
                    let row = try XCTUnwrap(m.rows.first { $0.session?.key.name == "web" })
                    b.tab = .questions
                    let click = try XCTUnwrap(AgentSidebarRowView.countClick(row, model: m))
                    XCTAssertEqual(m.layout.focused, api, "control: api focused")
                    click(.agents)
                    XCTAssertEqual(m.layout.focused, web, "gate closed: the row's click still selects web (its pane focused)")
                    XCTAssertEqual(m.selectedRow?.session?.key.name, "web", "gate closed: web selected")
                    XCTAssertTrue(XrayPanels.shared.open.isEmpty, "gate closed: no drawer")
                    XCTAssertEqual(b.tab, .questions, "and no tab change")
                }
            }
        }
    }

    /// #2228: the sidebar row is one AX element (children ignored), so its count groups' buttons are its actions, named
    /// "Show <words> in X-ray", one per group with a tab (merged has none), the open PRs from the row's count; a row with
    /// no model (the island's) has none; pressing one runs the click (web's drawer at Shells). The drawn groups are buttons
    /// ("Show shells", its words the value) with a model, plain counts without. Red at TIP (no actions, no buttons).
    /// Mutant 2228-sidebar-actions-empty fails the actions line; 2228-sidebar-row-unwired (the detail line's `show:`
    /// dropped) fails the drawn button lines.
    @MainActor
    func testSidebarRowCountActionsNameEachTab() throws {
        _ = ThemeStore.shared   // #1510
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        try withBottomPane {
            try xrayButtonSeams([1, 78, 0]) { _ in
                try xrayButtonSplit { m, _, _, web in
                    var row = try XCTUnwrap(m.rows.first { $0.session?.key.name == "web" })
                    row.agents = 2
                    row.shells = [DchShell(id: "1", pid: 1, started: 0, command: "make")]
                    row.merged = 3
                    row.prCount = 1
                    let names = ["Show 2 agents in X-ray", "Show 1 running shell in X-ray", "Show 1 open pull request in X-ray"]
                    XCTAssertEqual(Set(AgentSidebarRowView.countTabs(row).map(\.name)), Set(names))
                    XCTAssertEqual(AgentSidebarRowView.countTabs(row).first { $0.name == names[1] }?.tab, .shells)
                    XCTAssertEqual(AgentSidebarRowView.countTabs(row).first { $0.name == names[2] }?.tab, .prs)
                    @MainActor func actions(_ v: AgentSidebarRowView) -> [NSAccessibilityCustomAction] {
                        let (w, host) = AXTreeSupport.hosted(v.frame(width: 320, height: 60), CGSize(width: 320, height: 60))
                        defer { w.contentView = nil; w.close() }
                        var got: [NSAccessibilityCustomAction] = []
                        let end = Date().addingTimeInterval(5)
                        while got.isEmpty && Date() < end {
                            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                            got = rowActions(host).filter { $0.name.hasSuffix(" in X-ray") }
                        }
                        XCTAssertFalse(w.isVisible, "never shown")
                        return got
                    }
                    let with = actions(AgentSidebarRowView(row: row, selected: false, model: m))
                    XCTAssertEqual(Set(with.map(\.name)), Set(names), "the row's actions")
                    XCTAssertTrue(actions(AgentSidebarRowView(row: row, selected: false)).isEmpty, "no model: no actions")
                    // The drawn groups (the row's detail line hosted alone, outside the row's one element): buttons with a model.
                    @MainActor func drawn(_ v: AgentSidebarRowView) -> [AXTreeNode] {
                        let (w, host) = AXTreeSupport.hosted(v.detailLine([], open: row.prCount).frame(width: 320, height: 30),
                                                             CGSize(width: 320, height: 30))
                        defer { w.contentView = nil; w.close() }
                        let t = AXTreeSupport.poll(host) { $0.contains { $0.reads("3 merged pull requests") } }
                        XCTAssertFalse(w.isVisible, "never shown")
                        return t
                    }
                    let t = drawn(AgentSidebarRowView(row: row, selected: false, model: m))
                    for (label, words) in [("Show subagents", "2 agents"), ("Show shells", "1 running shell"), ("Show pull requests", "1 open pull request")] {
                        let b = t.filter { $0.label == label && !$0.ignored }
                        XCTAssertEqual(b.count, 1, "the drawn \(label) button in \(t.map(\.names))")
                        XCTAssertEqual(b.first?.role, "AXButton", label)
                        XCTAssertEqual(b.first?.value, words, label)
                    }
                    XCTAssertTrue(t.contains { $0.reads("3 merged pull requests") && $0.role != "AXButton" }, "merged: a plain count")
                    XCTAssertFalse(drawn(AgentSidebarRowView(row: row, selected: false)).contains { $0.role == "AXButton" }, "no model: plain counts")
                    let shells = with.first { $0.name == names[1] }
                    _ = shells?.handler?()
                    XCTAssertEqual(XrayPanels.shared.open[web]?.target.name, "web", "the action opens web's drawer")
                    XCTAssertEqual(XrayBottomPane.shared.tab, .shells, "at Shells")
                    XrayPanels.shared.open = [:]
                }
            }
        }
    }

    /// #2196 kept: a shell's row and a shell pane's header draw plain counts (no closure); xrayCountClicked's own guard
    /// stays (testShellPaneOpenPathsDoNothingAndTheKeyPassesThrough). Mutant 2228-sidebar-shell-wired (the shell guard
    /// dropped) fails the sidebar line.
    @MainActor
    func testShellCountGroupsStayPlain() throws {
        try xrayButtonSeams([1, 78, 0]) { fake in
            try shellPaneSplit { m, win, _, web in
                m.focusPane(web)
                let row = try XCTUnwrap(m.selectedRow)
                XCTAssertTrue(XrayTarget.shell(row), "control: web is a shell")
                XCTAssertTrue(AgentSidebarRowView.countClick(row, model: m) == nil, "the shell's row: plain counts")
                XCTAssertTrue(AgentSessionHeader.countClick(row, pane: web, window: { _ in win }) == nil, "the shell's header: plain counts")
                XCTAssertTrue(AgentSidebarRowView(row: row, selected: false, model: m).countShow == nil, "the row draws no button")
                XCTAssertTrue(XrayPanels.shared.open.isEmpty, "no drawer")
                XCTAssertTrue(fake.calls.isEmpty, "no X-ray read ran")
            }
        }
    }
}
