import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2138: dch 1.217's `--ls-json` `questions` (dch #755: the session's pending questions_command rows; the key left out with
/// no questions_command or before dch's first background run): decoded in DchListRow, passed to the phone in listPayload,
/// drawn as an open questions count group after the shells group. Fakes only: no dch, never-shown windows, no event posted.
final class SessionQuestionsCountTests: XCTestCase {

    func row(_ value: String?) -> DchListRow? {
        let q = value.map { #","questions":\#($0)"# } ?? ""
        return DchCommand.parseListJSON(Data(#"[{"name":"api","alias":"","activity_epoch":1,"state":"idle","agents":0\#(q)}]"#.utf8)).first
    }

    func session(questions: Int?, shells: [DchShell] = []) -> AgentSession {
        var s = AgentSession(key: AgentSessionKey(dir: "/Users/example/.dch", name: "api"), alias: "", activity: 0,
                             state: .working, agents: 1, meta: DchSessionMeta(openPRs: [], merged: 2))
        s.questions = questions
        s.shells = shells
        return s
    }

    func questionsOff() -> AgentIslandRowDetails {
        var d = AgentIslandRowDetails.all
        d.questions = false
        return d
    }

    // MARK: Parse

    /// Red at TIP (no DchListRow.questions). A whole number >= 0 only, capped at maxQuestions; anything else is nil.
    func testParseTable() {
        let table: [(String, String?, Int?)] = [
            ("int", "3", 3), ("zero", "0", 0), ("absent", nil, nil), ("negative", "-1", nil), ("bool", "true", nil),
            ("false", "false", nil), ("string", #""3""#, nil), ("float", "1.5", nil), ("whole float", "2.0", nil), ("huge", "100000000", DchListRow.maxQuestions),
            ("huge float", "1e30", nil), ("null", "null", nil), ("array", "[1]", nil),
        ]
        for (name, value, want) in table {
            let r = row(value)
            XCTAssertTrue(r != nil, "\(name): the row stays")
            XCTAssertTrue(r?.questions == want, "\(name): \(String(describing: r?.questions)) != \(String(describing: want))")
        }
        XCTAssertEqual(DchListRow.maxQuestions, 9_999)
    }

    // MARK: Phone

    func payload(_ rows: [DchListRow], limit: Int = DchFrame.maxListFrame) -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: DchFrame.listPayload(rows, limit: limit))) as? [[String: Any]] ?? []
    }

    /// Red at TIP (listPayload sends no "questions"). 0 and 3 go out as whole numbers; nil leaves the key out.
    func testListPayloadSendsTheCountExactlyWhenKnown() {
        func r(_ q: Int?) -> DchListRow {
            var r = DchListRow(name: "api", alias: "", activityEpoch: 0, state: "idle", agents: 0)
            r.questions = q
            return r
        }
        XCTAssertTrue(payload([r(0)]).first?["questions"] as? Int == 0, "0 is sent")
        XCTAssertTrue(payload([r(3)]).first?["questions"] as? Int == 3, "3 is sent")
        XCTAssertTrue(payload([r(nil)]).first?.keys.contains("questions") == false, "nil leaves the key out")
        XCTAssertTrue(String(decoding: DchFrame.listPayload([r(3)]), as: UTF8.self).contains(#""questions":3"#), "a whole number")
        XCTAssertEqual(String(decoding: DchFrame.listPayload([r(nil)]), as: UTF8.self), #"[{"name":"api","state":"idle"}]"#,
                       "no key: the frame is the old bytes")
    }

    /// #2138 (supervisor scope): "shells" is the parsed list's length whenever dch sent the key ([] sends 0); nil leaves it out.
    func testListPayloadSendsTheShellsCountAboveZero() {
        func r(_ n: Int?) -> DchListRow {
            var r = DchListRow(name: "api", alias: "", activityEpoch: 0, state: "idle", agents: 0)
            r.shells = n.map { k in (0..<k).map { DchShell(id: "\($0)", pid: $0 + 1, started: 0, command: "make") } }
            return r
        }
        XCTAssertTrue(payload([r(nil)]).first?.keys.contains("shells") == false, "nil: no key")
        XCTAssertTrue(payload([r(0)]).first?["shells"] as? Int == 0, "[]: 0")
        XCTAssertTrue(payload([r(1)]).first?["shells"] as? Int == 1, "one shell")
        XCTAssertTrue(payload([r(3)]).first?["shells"] as? Int == 3, "three shells")
        XCTAssertTrue(String(decoding: DchFrame.listPayload([r(3)]), as: UTF8.self).contains(#""shells":3"#), "a whole number")
        let parsed = DchCommand.parseListJSON(Data(#"[{"name":"api","state":"idle","shells":[{"id":"b1","pid":7,"started":1,"command":"make"}]}]"#.utf8))
        XCTAssertTrue(payload(parsed).first?["shells"] as? Int == 1, "from dch's --ls-json row")
        var s = session(questions: nil, shells: [DchShell(id: "1", pid: 1, started: 0, command: "make")])
        s.alias = ""
        let cached = DchWatchHub.cache(island: [s], dirs: ["/Users/example/.dch"], remote: "/Users/example/.dch")?.rows ?? []
        XCTAssertTrue(payload(cached).first?["shells"] as? Int == 1, "the island's cached list too")
        let none = DchWatchHub.cache(island: [session(questions: nil)], dirs: ["/Users/example/.dch"], remote: "/Users/example/.dch")?.rows ?? []
        XCTAssertTrue(payload(none).first?.keys.contains("shells") == false, "a cached session with no shells: no key (as a fork with no key)")
    }

    /// #1136's frame limit: "harness" is dropped, "questions" never.
    func testFrameLimitKeepsQuestions() {
        var r = DchListRow(name: "api", alias: "a", activityEpoch: 0, state: "idle", agents: 0, harness: "the harness title")
        r.questions = 2
        let p = payload([r], limit: 0)
        XCTAssertTrue(p.first?["harness"] == nil, "control: harness dropped")
        XCTAssertTrue(p.first?["questions"] as? Int == 2, "questions kept")
    }

    /// The island's cached list (the phone's list without a fork) carries the session's count: 0, 3, nil.
    func testIslandCacheCarriesTheCount() {
        for q in [0, 3, nil] as [Int?] {
            let rows = DchWatchHub.cache(island: [session(questions: q)], dirs: ["/Users/example/.dch"], remote: "/Users/example/.dch")?.rows
            XCTAssertTrue(rows?.first?.questions == q, "\(String(describing: q))")
        }
    }

    /// AgentIsland.list carries dch's count to the session; a Text Viewer editor session gets none. A fake runner.
    @MainActor
    func testIslandListCarriesTheCountAndAnEditSessionGetsNone() throws {
        let edit = TerminalEditor.sessionName(path: "/Users/example/notes.md")
        let json = "[{\"name\":\"\(edit)\",\"alias\":\"\",\"activity_epoch\":1,\"state\":\"working\",\"agents\":0,\"questions\":4},"
            + "{\"name\":\"api\",\"alias\":\"\",\"activity_epoch\":1,\"state\":\"working\",\"agents\":0,\"questions\":4}]"
        let list = AgentIsland.list(dirs: ["/Users/example/.dch"]) { _, _ in Data(json.utf8) }
        XCTAssertTrue(try XCTUnwrap(list.first { $0.key.name == edit }).questions == nil, "an editor session: none")
        XCTAssertTrue(try XCTUnwrap(list.first { $0.key.name == "api" }).questions == 4)
    }

    func testAnsweringKeepsTheCount() {
        XCTAssertTrue(AgentIslandController.answering(session(questions: 5)).questions == 5)
    }

    // MARK: The row

    func testCountWordsAndSymbol() {
        XCTAssertEqual(AgentSidebar.Count.questions.words(1), "1 open question")
        XCTAssertEqual(AgentSidebar.Count.questions.words(2), "2 open questions")
        XCTAssertEqual(AgentSidebar.Count.questions.symbol, "questionmark.bubble")
        XCTAssertTrue(NSImage(systemSymbolName: "questionmark.bubble", accessibilityDescription: nil) != nil)
    }

    /// Red at TIP. The group goes after shells, before merged; its words reach VoiceOver (countWords) and the island's label.
    @MainActor
    func testRowDrawsTheGroupAfterShells() {
        let shells = [DchShell(id: "1", pid: 1, started: 0, command: "make")]
        let r = AgentSidebar.row(session(questions: 2, shells: shells), details: .all, now: 0)
        XCTAssertEqual(r.counts.map { $0.0 }, [.agents, .shells, .questions, .merged])
        XCTAssertEqual(r.counts.map { $0.1 }, [1, 1, 2, 2])
        XCTAssertTrue(r.countWords.contains("2 open questions"), "\(r.countWords)")
        let card = AgentIslandRow.sidebarRow(session(questions: 2), show: .all, now: 0, notice: "Attach command copied")
        XCTAssertEqual(card.counts.map { $0.0 }, [.agents, .questions, .merged], "the island card with a notice")
        let label = AgentIslandRow.accessibilityLabel(session(questions: 1), now: 0, show: .all)
        XCTAssertTrue(label.contains("1 agent, 1 open question, 2 merged pull requests"), label)
    }

    /// 0 and nil draw nothing; the Row details switch off hides it (the count still on the session).
    @MainActor
    func testZeroNilAndSwitchOffDrawNothing() {
        for q in [0, nil] as [Int?] {
            let r = AgentSidebar.row(session(questions: q), details: .all, now: 0)
            XCTAssertEqual(r.counts.map { $0.0 }, [.agents, .merged], "\(String(describing: q))")
            XCTAssertFalse(r.countWords.contains { $0.contains("question") })
            XCTAssertFalse(AgentIslandRow.accessibilityLabel(session(questions: q), now: 0, show: .all).contains("question"))
        }
        let off = AgentSidebar.row(session(questions: 3), details: questionsOff(), now: 0)
        XCTAssertEqual(off.counts.map { $0.0 }, [.agents, .merged], "switch off")
        XCTAssertEqual(off.questions, 0)
        XCTAssertFalse(AgentIslandRow.accessibilityLabel(session(questions: 3), now: 0, show: questionsOff()).contains("question"))
        XCTAssertTrue(AgentIslandRowDetails().questions, "on by default")
    }

    /// A changed count breaks the row's == (it redraws); the same count keeps it (no redraw).
    @MainActor
    func testEqualityFollowsTheCount() {
        let a = AgentSidebar.row(session(questions: 1), details: .all, now: 0)
        let b = AgentSidebar.row(session(questions: 2), details: .all, now: 0)
        let a2 = AgentSidebar.row(session(questions: 1), details: .all, now: 0)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, a2)
        XCTAssertFalse(AgentSidebarRowView(row: a, selected: false) == AgentSidebarRowView(row: b, selected: false), "the row view redraws")
        XCTAssertTrue(AgentSidebarRowView(row: a, selected: false) == AgentSidebarRowView(row: a2, selected: false), "and not when unchanged")
        let section = { (r: AgentSidebar.Row) in [AgentSidebar.Section(title: "Live", rows: [r])] }
        XCTAssertNotEqual(section(a), section(b), "the list's sections (AgentSidebarList.Inputs) change too")
    }

    /// The sidebar row draws the group with its words as the AX label, in its own ink (orange, or textPrimary where it misses 3:1).
    @MainActor
    func testSidebarGroupReadsItsWordsInItsInk() throws {
        _ = ThemeStore.shared   // #1510
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX(); AgentCountGroups.tintProbe = nil }
        final class Box { var tints: [AgentSidebar.Count: Color?] = [:] }
        let box = Box()
        AgentCountGroups.tintProbe = { c, t in box.tints[c] = t }
        let row = AgentSidebar.row(session(questions: 3), details: .all, now: 0)
        let v = AgentSidebarRowView(row: row, selected: false).frame(width: 320, height: 60)
        let (win, host) = AXTreeSupport.hosted(v, CGSize(width: 320, height: 60))
        defer { win.contentView = nil; win.close() }
        // The row is one AX element: its label reads the group's words in drawn order.
        let t = AXTreeSupport.poll(host) { $0.contains { $0.label.contains("3 open questions") } }
        XCTAssertFalse(win.isVisible, "never shown")
        XCTAssertTrue(t.contains { $0.label.contains("1 agent, 3 open questions, 2 merged pull requests") }, "\(t.map(\.names))")
        XCTAssertFalse(t.contains { $0.label == AgentCountGroups.showQuestions }, "the sidebar's group is no button")
        // The group alone (as the island card hosts it) is its own element named by its words.
        let g = AgentCountGroups(counts: row.counts, size: 11).frame(width: 300, height: 30)
        let (gw, gh) = AXTreeSupport.hosted(g, CGSize(width: 300, height: 30))
        defer { gw.contentView = nil; gw.close() }
        let gt = AXTreeSupport.poll(gh) { $0.contains { $0.reads("3 open questions") } }
        XCTAssertTrue(gt.contains { $0.reads("3 open questions") && $0.role != "AXButton" }, "\(gt.map(\.names))")
        // The ink, as AgentCountOutlineTests reads it: the row's detail line rendered once (the bare group above draws untinted).
        box.tints = [:]
        _ = try XCTUnwrap(ImageRenderer(content: AgentSidebarRowView(row: row, selected: false).detailLine([])).cgImage)
        let tint = box.tints[.questions] ?? nil
        XCTAssertTrue(tint.map { $0 == AgentSidebarRowView.questionsInk } == true, "the questions ink")
        XCTAssertTrue(AgentCountGroups.tint(.questions, ownCard: true) == AgentSidebarRowView.orange, "the island's card: fixed orange")
    }

    // MARK: Preferences

    func testRowDetailsSwitchIsStoredPerMac() {
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        let key = "agentIslandShowQuestions", saved = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(saved, forKey: key) }
        Preferences.defaults.removeObject(forKey: key)
        XCTAssertTrue(Preferences.agentIslandRowDetails.questions, "unset reads on")
        var d = Preferences.agentIslandRowDetails
        d.questions = false
        Preferences.agentIslandRowDetails = d
        XCTAssertTrue(Preferences.defaults.object(forKey: key) as? Bool == false)
        XCTAssertFalse(Preferences.agentIslandRowDetails.questions)
        XCTAssertTrue(AgentIslandRowDetailsSection.toggles.contains { $0.label == "Questions" && $0.path == \.questions })
    }
}

extension AgentRowSelectedTextTests {
    /// #2138: the questions ink follows shellsInk's rule (orange where it clears 3:1 over the sidebar, else textPrimary), and
    /// clears 3:1 over the sidebar and the selected row on every theme. Prints the lowest ratio as QINK2138-FACT.
    func testQuestionsInkClearsThreeToOneOnEveryTheme() throws {
        var pairs = 0, lowest = Double.infinity
        try onEveryTheme { d, p in
            let orange = ThemeRuntime.contrastRatio(AgentSidebarRowView.orange, p.sidebar) >= 3
            XCTAssertTrue(rgba(AgentSidebarRowView.questionsInk) == rgba(orange ? AgentSidebarRowView.orange : p.textPrimary), "\(d.title): orange or textPrimary")
            XCTAssertTrue(rgba(AgentCountGroups.tint(.questions, ownCard: true) ?? .clear) == rgba(AgentSidebarRowView.orange), "\(d.title): the island's card keeps the orange")
            let side = rgba(p.sidebar)
            for selected in [false, true] {
                let bg = selected ? over(side, p.blue, 0.14) : side
                let ratio = ThemeRuntime.contrastRatio(AgentSidebarRowView.questionsInk, Color(nsColor: ns((bg.r, bg.g, bg.b, 1))))
                XCTAssertGreaterThanOrEqual(ratio, 3, "\(d.title) selected \(selected): \(ratio):1")
                lowest = min(lowest, ratio)
                pairs += 1
            }
        }
        print("QINK2138-FACT lowest questions ink ratio: \(lowest)")
        XCTAssertEqual(pairs, 22 * 2)
    }
}

extension AgentWindowD1Tests {
    /// Red at TIP (no xrayQuestionsClicked). #2145: the click opens web's drawer on Tasks with the bottom pane unfolded at
    /// Questions and focuses web; on an open drawer at another top tab it switches only the bottom pane and stays open (no
    /// toggle, the top tab kept); no window or the gate closed: nothing. Red with XrayBottomTab(.questions) nil (mutant
    /// 2145-questions-count-nil: the click does nothing). The header's own closure: testHeaderQuestionsClosureOpensTheBottomPane.
    @MainActor
    func testQuestionsGroupClickOpensTheQuestionsTab() throws {
        XCTAssertEqual(XrayBottomTab(AgentSidebar.Count.questions), .questions, "the group's tab: the bottom pane's Questions")
        let lastTab = Preferences.xrayLastTab
        defer { Preferences.xrayLastTab = lastTab }
        Preferences.xrayLastTab = .tasks
        try withBottomPane {
            let b = XrayBottomPane.shared
            try xrayButtonSeams([1, 78, 0]) { _ in
                try xrayButtonSplit { m, win, api, web in
                    let panels = XrayPanels.shared
                    b.tab = .prs
                    b.dragged(by: 10_000, in: 600)
                    b.ended()
                    XCTAssertTrue(b.collapsed, "control: folded")
                    XCTAssertEqual(m.layout.focused, api, "control: api focused")
                    AgentsNSWindow.xrayCountClicked(.questions, pane: web, in: win)
                    XCTAssertEqual(m.layout.focused, web, "the click focuses its own pane")
                    XCTAssertEqual(panels.open[web]?.target.name, "web", "the drawer opens for web's session")
                    XCTAssertEqual(panels.open[web]?.tab, .tasks, "the top on Tasks")
                    XCTAssertEqual(b.tab, .questions, "the bottom pane at Questions")
                    XCTAssertFalse(b.collapsed, "unfolded")
                    let open = panels.open[web]
                    open?.tab = .memory
                    b.tab = .prs
                    AgentsNSWindow.xrayCountClicked(.questions, pane: web, in: win)
                    XCTAssertTrue(panels.open[web] === open, "an open drawer stays open (the same panel)")
                    XCTAssertEqual(panels.open[web]?.tab, .memory, "the top tab kept")
                    XCTAssertEqual(b.tab, .questions, "switched to Questions below")
                    b.tab = .prs
                    AgentsNSWindow.xrayCountClicked(.questions, pane: web, in: nil)
                    XCTAssertEqual(b.tab, .prs, "no window: nothing")
                    panels.open = [:]
                }
            }
            try xrayButtonSeams(nil) { _ in
                try xrayButtonSplit { _, win, _, web in
                    AgentsNSWindow.xrayCountClicked(.questions, pane: web, in: win)
                    XCTAssertTrue(XrayPanels.shared.open.isEmpty, "gate closed: no drawer")
                }
            }
        }
    }

    /// #2145 F2: the closure the pane header builds for its questions group (AgentSessionHeader.questionsClick) focuses
    /// its pane, opens the drawer on Tasks with the bottom pane at Questions and, pressed again, keeps the same drawer;
    /// no pane or the gate closed: no closure (a plain count). Red with the closure pointed back at a toggle (mutant
    /// 2145-header-questions-toggles: api's drawer, web never focused).
    @MainActor
    func testHeaderQuestionsClosureOpensTheBottomPane() throws {
        let lastTab = Preferences.xrayLastTab
        defer { Preferences.xrayLastTab = lastTab }
        Preferences.xrayLastTab = .tasks
        try withBottomPane {
            let b = XrayBottomPane.shared
            try xrayButtonSeams([1, 78, 0]) { _ in
                try xrayButtonSplit { m, win, api, web in
                    let panels = XrayPanels.shared, row = try XCTUnwrap(m.selectedRow)
                    b.tab = .prs
                    XCTAssertEqual(m.layout.focused, api, "control: api focused")
                    let click = try XCTUnwrap(AgentSessionHeader.questionsClick(row, pane: web, window: { _ in win }), "gate open: a button")
                    click()
                    XCTAssertEqual(m.layout.focused, web, "the click focuses its own pane")
                    let open = panels.open[web]
                    XCTAssertEqual(open?.target.name, "web", "the drawer opens for web's session")
                    XCTAssertEqual(open?.tab, .tasks, "the top on Tasks")
                    XCTAssertEqual(b.tab, .questions, "the bottom pane at Questions")
                    XCTAssertFalse(b.collapsed, "unfolded")
                    b.tab = .prs
                    click()
                    XCTAssertTrue(open != nil && panels.open[web] === open, "pressed again: the same drawer stays open")
                    XCTAssertEqual(b.tab, .questions, "at Questions again")
                    XCTAssertTrue(AgentSessionHeader.questionsClick(row, pane: nil) == nil, "no pane: a plain count")
                    panels.open = [:]
                }
            }
            try xrayButtonSeams(nil) { _ in
                try xrayButtonSplit { m, _, _, web in
                    let row = try XCTUnwrap(m.selectedRow)
                    XCTAssertTrue(AgentSessionHeader.questionsClick(row, pane: web) == nil, "gate closed: a plain count")
                }
            }
        }
    }

    /// The pane header's questions group is a "Show questions" button (its words the value) with the gate open, a plain
    /// count with it closed; the other groups stay as they are (testHeaderCountGroupsArePlainWithTheGateOpen).
    @MainActor
    func testHeaderQuestionsGroupIsAButtonOnlyWithTheGateOpen() throws {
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
        row.questions = 2
        let pane = m.layout.focused
        func tree() -> [AXTreeNode] {
            let header = AgentSessionHeader(row: row, session: s, cwd: nil, open: {}, xrayPane: pane)
            let (win, host) = AXTreeSupport.hosted(header.frame(width: 900, height: 60, alignment: .top), CGSize(width: 900, height: 60))
            defer { win.contentView = nil; win.close() }
            host.layoutSubtreeIfNeeded()
            let t = AXTreeSupport.poll(host) { $0.contains { $0.reads("2 open questions") || $0.value == "2 open questions" } }
            XCTAssertFalse(win.isVisible, "never shown")
            return t
        }
        try xrayButtonSeams([1, 78, 0]) { _ in
            let t = tree()
            let b = t.filter { $0.label == AgentCountGroups.showQuestions && !$0.ignored }
            XCTAssertEqual(b.count, 1, "\(t.map(\.names))")
            XCTAssertEqual(b.first?.role, "AXButton")
            XCTAssertEqual(b.first?.value, "2 open questions")
        }
        try xrayButtonSeams(nil) { _ in
            let t = tree()
            XCTAssertFalse(t.contains { $0.label == AgentCountGroups.showQuestions && !$0.ignored }, "gate closed: no button")
            XCTAssertTrue(t.contains { $0.reads("2 open questions") && $0.role != "AXButton" }, "gate closed: a plain count")
        }
    }
}
