import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperDCH
import ProsperTerminal

/// #2196 (operator 2026-11-30: "the whole new right sidebar is only for agentic sessions from claude and codex only"): a
/// shell pane (a live session AgentKind.of names no agent for) has no X-ray: no header button, no menu item, the key
/// passes through, every other open path does nothing, and a focus move from an open drawer to a shell pane hides it
/// (it comes back on the next agent pane). Fakes only: a fake dch gate and runner, never-shown windows, no event posted.
extension AgentWindowD1Tests {
    /// Two live panes, "api" (a Claude) focused and "web" (`webAgent`: "" a shell), on an offscreen AgentsNSWindow.
    @MainActor
    func shellPaneSplit(webAgent: String? = "", _ body: (AgentWindowModel, AgentsNSWindow, UUID, UUID) throws -> Void) throws {
        let gate = AgentPaneLayout.splitsEnabled
        defer { AgentPaneLayout.splitsEnabled = gate }
        AgentPaneLayout.splitsEnabled = true
        let m = windowModel(store([session("api", .idle, agent: "claude"), session("web", .idle, agent: webAgent)]))
        m.terminal.request = { AgentTerminalSpawn.local($0, cols: $1, rows: $2, dch: "/opt/example/bin/dch", env: [:]) }
        m.terminal.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        m.setVisible(true)
        defer { m.close() }
        m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
        let api = try XCTUnwrap(m.layout.order.first), web = try XCTUnwrap(m.layout.order.last)
        if m.layout.focused != api { m.focusPane(api) }
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 1200, height: 600), styleMask: [.titled],
                                 backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        defer { win.close() }
        win.model = m
        win.cards = FakeCardPresenter()
        XrayPanels.model = { [weak m] _ in m }
        XrayPanels.window = { [weak win] _ in win }
        try body(m, win, api, web)
        XCTAssertFalse(win.isVisible, "never shown")
    }

    @MainActor
    func shellRow(_ agent: String?, claudeID: String? = nil) -> AgentSidebar.Row {
        var s = session("api", .idle, agent: agent)
        s.claudeSessionID = claudeID
        return AgentSidebar.row(s, details: .all, now: Self.now)
    }

    /// Red at base (no XrayTarget.shell; a shell row had a target). Mutant xray-shell-target-kept (the guard in
    /// XrayTarget.of dropped) fails the "shell: no target" lines; xray-shell-record-kept fails the record line.
    @MainActor
    func testShellPaneHasNoXrayTargetAndClaudeAndCodexDo() {
        for (agent, id, why) in [("", nil, "dch says neither"), (nil, nil, "an older dch, no Claude id")] as [(String?, String?, String)] {
            XCTAssertTrue(XrayTarget.shell(shellRow(agent, claudeID: id)), why)
            XCTAssertTrue(XrayTarget.of(shellRow(agent, claudeID: id), version: [1, 200, 0]) == nil, "shell: no target (\(why))")
        }
        for (agent, id, why) in [("claude", nil, "claude"), ("codex", nil, "codex"), (nil, "0b7c2f3e", "a Claude id")] as [(String?, String?, String)] {
            XCTAssertFalse(XrayTarget.shell(shellRow(agent, claudeID: id)), why)
            XCTAssertEqual(XrayTarget.of(shellRow(agent, claudeID: id), version: [1, 200, 0])?.name, "api", why)
        }
        XCTAssertFalse(XrayTarget.shell(nil), "no row: not a shell (the empty pane keeps its disabled button)")
        XCTAssertFalse(XrayTarget.shell(XrayRemoteTabsTests.remoteRow), "a remote row names no agent: not judged")
        // A Claude started in the shell: the next list says so, and the rebuilt row has X-ray.
        XCTAssertTrue(XrayTarget.shell(shellRow("")) && !XrayTarget.shell(shellRow("claude")), "the agent decides, row by row")
        var shellRecord = XrayHistoryRecordTests.record()
        shellRecord.agent = nil
        let gate = XrayHistoryRecordTests.gate
        XCTAssertTrue(XrayTarget.of(XrayHistoryRecordTests.historyRow(shellRecord), version: gate) == nil, "an ended shell's record")
        var codexRecord = shellRecord
        codexRecord.codex = DchHistoryRecord.Codex(threadID: "t-1")
        XCTAssertNotNil(XrayTarget.of(XrayHistoryRecordTests.historyRow(codexRecord), version: gate), "a Codex record")
        XCTAssertNotNil(XrayTarget.of(XrayHistoryRecordTests.historyRow(), version: gate), "a Claude record")
    }

    /// Red at base (the shell header drew the button, disabled). Mutant xray-shell-compact-button fails the compact
    /// lines; xray-shell-session-button fails the full header's.
    @MainActor
    func testShellPaneHeaderDrawsNoXrayButtonAndAgentPanesDo() throws {
        _ = ThemeStore.shared   // #1510
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1.0
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let pane = UUID()
        try xrayButtonSeams([1, 78, 0]) { _ in
            for (agent, shown) in [("", false), ("claude", true), ("codex", true)] {
                let s = session("api", .idle, agent: agent)
                let row = AgentSidebar.row(s, details: .all, now: Self.now)
                let compact = AgentCompactHeader.of(row, s, cwd: nil, ended: false, store: nil, ask: { _ in }, open: {}, xrayPane: pane)
                XCTAssertEqual(compact.xray != nil, shown, "compact header, agent \"\(agent)\"")
                let header = AgentSessionHeader(row: row, session: s, cwd: nil, open: {}, xrayPane: pane)
                let (win, host) = AXTreeSupport.hosted(header.frame(width: 900, height: 60, alignment: .top), CGSize(width: 900, height: 60))
                defer { win.contentView = nil; win.close() }
                host.layoutSubtreeIfNeeded()
                let t = AXTreeSupport.poll(host) { nodes in
                    nodes.contains { $0.named(AgentXrayButton.label) } || (!shown && nodes.contains { $0.role == "AXButton" })
                }
                XCTAssertEqual(t.contains { $0.named(AgentXrayButton.label) && !$0.ignored }, shown,
                               "session header, agent \"\(agent)\": \(t.map(\.names))")
                XCTAssertFalse(win.isVisible, "never shown")
            }
        }
    }

    /// Red at base (the key opened nothing yet returned true; the count click and the follow reached toggleXray with a
    /// target). Mutant xray-shell-key-swallowed (toggleXray's shell guard dropped) fails the key line.
    @MainActor
    func testShellPaneOpenPathsDoNothingAndTheKeyPassesThrough() throws {
        try xrayButtonSeams([1, 78, 0]) { fake in
            XrayPanels.shared.drawerOpen = true   // #2263: a restore would open any session's drawer (put back by the seams)
            try shellPaneSplit { m, win, _, web in
                let panels = XrayPanels.shared
                m.focusPane(web)
                XCTAssertTrue(panels.open.isEmpty, "a focus move to the shell opens nothing")
                let row = try XCTUnwrap(m.selectedRow)
                XCTAssertTrue(XrayTarget.shell(row), "control: web is a shell")
                XCTAssertFalse(win.perform(.xray(.top)), "Shift-Command-X passes through")
                XCTAssertFalse(win.perform(.xray(.bottom)), "#2488: Shift-Command-Z too")
                XCTAssertTrue(AgentsNSWindow.xrayItem(m) == nil, "no \"...\" item")
                AgentsNSWindow.xrayChosen(pane: web)
                AgentsNSWindow.xrayClicked(pane: web, in: win)
                AgentsNSWindow.xrayCountClicked(.questions, pane: web, in: win)
                XCTAssertTrue(AgentSessionHeader.questionsClick(row, pane: web, window: { _ in win }) == nil, "a plain count")
                XCTAssertFalse(win.toggleXray(on: .refs), "the recap's Refs")
                var listed = 0
                win.todosChipTapped(listOpen: false) { listed += 1 }
                XCTAssertEqual(listed, 1, "the Todos chip keeps its list")
                win.xrayShown()
                XCTAssertTrue(panels.open.isEmpty, "no path opened a drawer")
                XCTAssertTrue(fake.calls.isEmpty, "no X-ray read ran")
                XCTAssertTrue(panels.drawerOpen, "#2263: the shell flipped nothing")
            }
        }
    }

    /// Red at base (the drawer followed to the shell, a "Shell · mentions only" read). Mutant xray-shell-follow-retargets
    /// (the hide line dropped) fails the "hidden" lines; xray-shell-hidden-dropped (the carry branch dropped) fails the
    /// "comes back" lines.
    @MainActor
    func testFocusOnAShellPaneHidesTheDrawerAndTheNextAgentPaneTakesIt() throws {
        try xrayButtonSeams([1, 78, 0]) { _ in
            try shellPaneSplit { m, win, api, web in
                let panels = XrayPanels.shared
                XCTAssertTrue(win.toggleXray(on: .tasks))
                XCTAssertEqual(panels.open[api]?.tab, .tasks, "control: api's drawer")
                m.focusPane(web)
                win.xrayFollow(from: api)
                XCTAssertTrue(panels.open.isEmpty, "the shell pane takes no drawer")
                XCTAssertEqual(win.xrayHidden, .tasks, "hidden, on its tab")
                m.focusPane(api)
                win.xrayFollow(from: web)
                XCTAssertEqual(panels.open[api]?.target.name, "api", "it comes back for the agent pane")
                XCTAssertEqual(panels.open[api]?.tab, .tasks, "on the same tab")
                XCTAssertTrue(win.xrayHidden == nil, "nothing left hidden")
            }
        }
    }
}
