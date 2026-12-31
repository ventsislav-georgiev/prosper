import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3191: a session of another Mac stands where the same session would stand if it were local: Needs you, Sessions, its
/// group, a block under its agent, in the same order. Fakes only (AgentWindowRemoteRowsTests' model: a JSON fixture, a
/// recording spawn; the group menu's controller hands its argv to a recorder); no window shown, no pasteboard, no host.
@MainActor
final class AgentSidebarRemotePlacesTests: XCTestCase {
    typealias Remote = AgentSidebar.Remote
    typealias Host = AgentRemoteList.Host
    private let base = AgentWindowRemoteRowsTests()
    private let menus = AgentWindowSidebarMenuTests()
    private static let now = AgentWindowD1Tests.now
    private static let foldKey = "agentWindowCollapsedSections"
    private static let ops = [SessionGroup(id: "g-ops", name: "Ops", pattern: "-ops$"), SessionGroup(id: "g-empty", name: "Empty", pattern: "^zzz")]

    override func setUp() {
        super.setUp()
        let saved = Preferences.defaults.object(forKey: Self.foldKey)
        addTeardownBlock {
            if let saved { Preferences.defaults.set(saved, forKey: Self.foldKey) } else { Preferences.defaults.removeObject(forKey: Self.foldKey) }
        }
        Preferences.defaults.removeObject(forKey: Self.foldKey)
    }

    private func far(_ name: String, _ host: String = "host-a", _ state: AgentState? = .idle, _ group: Remote.InGroup = .ungrouped,
                     ago: TimeInterval? = 60, stale: Bool = false, beside: String? = nil, blockTitle: String = "", alias: String = "") -> Remote {
        var r = Remote(host: host, name: name, alias: alias, stale: stale, cwd: nil, state: stale ? nil : state, agent: .claude)
        r.activity = ago.map { Self.now - $0 }
        r.group = group
        r.block = beside.flatMap { DchListRow.Block(type: "review", title: blockTitle, beside: $0) }
        return r
    }

    private func here(_ name: String, _ state: AgentState = .idle, ago: TimeInterval = 60) -> AgentSession {
        var s = base.session(name, state)
        s.activity = Self.now - ago
        return s
    }

    private func build(_ local: [AgentSession] = [], _ remote: [Remote], hosts: [Host] = [], groups: [SessionGroup] = [],
                       sort: AgentIslandSort = .name, hide: Bool = false, blocks: Bool = true, tabs: Bool = true,
                       now: TimeInterval = now) -> [AgentSidebar.Section] {
        AgentSidebar.sections(sessions: local, history: [], sort: sort, groups: groups, details: .all, now: now, remote: remote,
                              remoteHosts: hosts, hideEmptyGroups: hide, blocks: blocks, groupTabs: tabs)
    }

    /// "Sessions: api a/api >a/view": a remote row with its host's last letter, a child marked with ">".
    private func drawn(_ sections: [AgentSidebar.Section]) -> [String] {
        sections.map { s in
            "\(s.id): " + s.rows.map { r in
                (r.block == nil ? "" : ">") + (r.remote.map { "\($0.host.suffix(1))/\($0.name)" } ?? r.session?.name ?? r.title)
            }.joined(separator: " ")
        }
    }

    private func group(_ name: String, _ color: String? = nil, id: String? = nil) -> AgentRemoteList.Group {
        AgentRemoteList.Group(id: id, name: name, color: color)
    }

    private static func json(_ name: String, _ rest: String, host: String = "host-a") -> String {
        #"{"name":"\#(name)","alias":"","host":"\#(host)","stale":false,"cwd":null\#(rest)}"#
    }

    private func again(_ m: AgentWindowModel, _ log: AgentWindowRemoteRowsTests.Log) {
        log.clock += AgentWindowModel.remoteIdleMax
        m.refresh()
    }

    // MARK: 1. The section

    func testTheSectionOfARowByItsHostsWordAndItsState() throws {
        let words: [(String, String)] = [(#","group":"OPS""#, "group:g-ops"), (#","group":"Night""#, "farGroup:night"), (#","group":null"#, "Sessions"),
                                         (#","group":"History""#, "Sessions"), ("", "Other machines"), (#","group":7"#, "Other machines")]
        let states: [(String, String?)] = [(#","state":"idle""#, nil), (#","state":"working""#, nil), ("", nil),
                                           (#","state":"blocked","stale":true"#, nil),
                                           (#","state":"blocked""#, "Needs you"), (#","state":"done""#, "Needs you")]
        for (word, place) in words {
            for (state, waits) in states {
                // "x-ops": this Mac's pattern would take it, and is never tried on it.
                let line = #"[{"name":"x-ops","alias":"","host":"host-a","cwd":null\#(state)\#(word)}]"#
                let rows = try XCTUnwrap(AgentRemoteList.parse(Data(line.utf8))?.rows), secs = build([], rows, groups: Self.ops)
                XCTAssertEqual(rows.count, 1, line)
                XCTAssertEqual(secs.filter { !$0.rows.isEmpty }.map(\.id), [waits ?? place], line)
                let off = build([], rows, groups: [], tabs: false)
                XCTAssertEqual(off.map(\.id), [waits ?? (place == "Other machines" ? place : "Sessions")], "no groups on this Mac: \(line)")
            }
        }
        XCTAssertEqual(drawn(build([], [far("api", "host-a", .idle, .named("Night"))], groups: [])), ["farGroup:night: a/api"],
                       "group tabs on with no group here: the other Mac's still shows")
    }

    func testTheOrderOfTheSectionsAndNoRemoteRowIsTodaysList() {
        let local = [here("api"), here("x-ops"), here("ask", .blocked)]
        let hosts = [Host(host: "host-b", stale: false, groups: [group("Zed"), group("Night"), group("Bare")]),
                     Host(host: "host-a", stale: false, groups: [group("Night"), group("Alone")])]
        let rows = [far("n", "host-b", .idle, .named("Night")), far("z", "host-b", .idle, .named("Zed")), far("l", "host-b", .idle, .named("Late")),
                    far("a", "host-a", .idle, .named("Alone")), far("old", "host-b", .idle, .notSaid), far("free")]
        XCTAssertEqual(drawn(build(local, rows, hosts: hosts, groups: Self.ops)),
                       ["Needs you: ask", "Sessions: api a/free", "group:g-ops: x-ops", "group:g-empty: ", "farGroup:night: b/n", "farGroup:alone: a/a",
                        "farGroup:zed: b/z", "farGroup:late: b/l", "Other machines: b/old"], "Bare holds nothing: not shown")
        XCTAssertEqual(build(local, [], hosts: hosts, groups: Self.ops), build(local, [], groups: Self.ops), "hosts alone draw nothing")
        XCTAssertEqual(drawn(build(local, [], hosts: hosts, groups: Self.ops)), ["Needs you: ask", "Sessions: api", "group:g-ops: x-ops", "group:g-empty: "])
    }

    // MARK: 2. One name in several places

    func testANameHereAndOnOtherMacsIsThisMacsSection() throws {
        let hosts = [Host(host: "host-a", stale: false, groups: [group("OPS", "#111111", id: "g-ops")]),
                     Host(host: "host-b", stale: false, groups: [group("ops", "#222222")])]
        let secs = build([here("x-ops")], [far("a", "host-a", .idle, .named("OPS")), far("b", "host-b", .idle, .named(" ops"))], hosts: hosts, groups: Self.ops)
        XCTAssertEqual(drawn(secs), ["group:g-ops: a/a b/b x-ops", "group:g-empty: "])
        let s = try XCTUnwrap(secs.first)
        XCTAssertEqual(s.title, "Ops")
        XCTAssertTrue(s.farColor == nil)
        XCTAssertEqual(AgentSidebar.groupColor(s, ["g-ops": "#333333"]), Color(hex: "#333333"))
        XCTAssertEqual(AgentWindowModel.groupDropTarget(s), "group:g-ops")
        XCTAssertEqual(AgentSidebar.groupSessions(s)?.map(\.name), ["x-ops"], "its menu's rows")
    }

    func testAGroupOfTwoOtherMacsTakesTheFirstHostsNameAndColourWhoeverAnswersFirst() throws {
        let hosts = [Host(host: "host-a", stale: false, groups: [group("Night")]), Host(host: "host-b", stale: false, groups: [group("NIGHT", "#222222")]),
                     Host(host: "host-c", stale: false, groups: [group("night", "#333333")])]
        let rows = [far("a", "host-a", .idle, .named("Night")), far("b", "host-b", .idle, .named("NIGHT")), far("c", "host-c", .idle, .named("night"))]
        for (h, r) in [(hosts, rows), (hosts.reversed(), rows.reversed()), ([hosts[2], hosts[0], hosts[1]], rows)] {
            let secs = build([], r, hosts: h), s = try XCTUnwrap(secs.first)
            XCTAssertEqual(drawn(secs), ["farGroup:night: a/a b/b c/c"])
            XCTAssertEqual(s.title, "Night")
            XCTAssertEqual(s.farColor, "#222222", "the first host that sent one")
            XCTAssertEqual(AgentSidebar.groupColor(s, ["night": "#444444"]), Color(hex: "#222222"))
        }
        let plain = try XCTUnwrap(build([], rows).first)
        XCTAssertTrue(plain.farColor == nil && AgentSidebar.groupColor(plain, [:]) == nil, "no host said its groups: the accent tick")
    }

    /// No menu, no drop target, no rename field; it folds, by its name, and is there without a row only while its field is open (#3379).
    func testAGroupOnlyOtherMacsHaveHasNoMenuAndNoDropAndFolds() throws {
        let s = try XCTUnwrap(build([], [far("a", "host-a", .idle, .named("Night"))]).first)
        XCTAssertTrue(AgentSidebar.groupSessions(s) == nil)
        XCTAssertTrue(AgentWindowModel.groupDropTarget(s) == nil)
        XCTAssertFalse(AgentSidebar.holdsFar(s) || s.id.hasPrefix("group:"))
        XCTAssertTrue(AgentSidebar.folds(s.id) && AgentSidebar.drawsHeader(s, items: 1))
        XCTAssertTrue(AgentSidebar.drawsHeader(s, items: 0), "#3379: its header while its field is open")
        XCTAssertFalse(build([], []).contains { AgentSidebar.isFarGroup($0.id) }, "no row: no section")
        let (m, _, _) = base.model(.init("[\(Self.json("api", #","group":"Night""#))]"), sessions: [])
        defer { m.close() }
        m.toggleCollapsed("farGroup:night")
        XCTAssertTrue(m.isCollapsed("farGroup:night"))
        XCTAssertEqual(Preferences.agentWindowCollapsedSections, ["farGroup:night"])
        XCTAssertEqual(m.numberedIDs, [], "folded: not numbered")
        for i in 100..<170 { m.setCollapsed("farGroup:\(i)", true) }
        m.setCollapsed("farGroup:0", true)
        let kept = Preferences.agentWindowCollapsedSections
        XCTAssertEqual(kept.count, 64)
        XCTAssertTrue(kept.contains("farGroup:0") && kept.contains("farGroup:169") && kept.contains("farGroup:night"), "the new one stays, the first by name go")
        XCTAssertFalse(kept.contains("farGroup:100"))
    }

    // MARK: 3. The group's menu

    /// Restart, Stop and End of a group with other Macs' sessions in it, one of them a local session's namesake: each asks
    /// about and runs on this Mac's alone, and says so.
    func testTheGroupMenuNeverActsOnASessionOfAnotherMac() throws {
        let far = [("api-qa", "host-a"), ("far-qa", "host-a"), ("web-qa", "host-b"), ("z", "host-b")]
            .map { Self.json($0.0, #","state":"idle","group":"QA""#, host: $0.1) }.joined(separator: ",")
        let (m, st, _) = base.model(.init("[\(far)]"), sessions: ["api", "api-qa", "web-qa"].map { here($0) })
        defer { m.close() }
        st.controlDch = menus.bin([1, 74, 0])
        st.sessionGroups = [SessionGroup(id: "qa", name: "QA", pattern: "-qa$")]
        let rec = AgentWindowSidebarMenuTests.Launches(), c = menus.controller(st, rec)
        m.island = { c }
        m.refresh()
        let s = try XCTUnwrap(m.sections.first { $0.id == "group:qa" })
        XCTAssertEqual(drawn([s]), ["group:qa: api-qa web-qa a/api-qa a/far-qa b/web-qa b/z"], "newest first; no time said: last")
        let rows = try XCTUnwrap(AgentSidebar.groupSessions(s)), mine = Set(["api-qa", "web-qa"].map { here($0).key })
        XCTAssertEqual(Set(rows.map(\.key)), mine)
        for (verb, question, calls) in [
            (AgentSidebarVerb.stopAll, "Stop 2 sessions on this Mac in QA?", 1),
            (.killAll, "End 2 sessions on this Mac in QA? No pause message first.", 2),
            (.restartAll(force: false), "Restart stale agents in 2 sessions on this Mac in QA? Each pauses for up to minutes.", 2),
            (.restartAll(force: true), "Restart every agent, busy ones too, in 2 sessions on this Mac in QA? Each pauses for up to minutes.", 2)] {
            rec.lock.withLock { rec.all = [] }
            m.runGroup(verb, name: "QA", rows: rows)
            XCTAssertEqual(AgentWindowControls.storeQuestion(st)?.text, question)
            XCTAssertEqual(st.asked.keys, mine, question)
            m.answerStoreQuestion(true)
            menus.settle { rec.args.count >= calls && rows.allSatisfy { !c.runner.hasJob($0.key) } }
            menus.settle { !c.runner.hasJob(AgentSessionKey(dir: AgentWindowRemoteRowsTests.dir, name: "")) }
            XCTAssertEqual(rec.args.count, calls, question)
            let words = rec.args.flatMap { $0 }
            XCTAssertEqual(words.filter { !$0.hasPrefix("-") }.sorted(), ["api-qa", "web-qa"], "each once: \(words)")
        }
        // The same menu with no other Mac's row in the group: today's words.
        m.runGroup(.stopAll, name: "Sessions", rows: rows)
        XCTAssertEqual(AgentWindowControls.storeQuestion(st)?.text, "Stop 2 sessions in Sessions?")
        m.answerStoreQuestion(false)
        // And a group that holds only other Macs' sessions: nothing to act on.
        st.sessions = [here("api")]
        let only = try XCTUnwrap(m.sections.first { $0.id == "group:qa" }), none = try XCTUnwrap(AgentSidebar.groupSessions(only))
        XCTAssertEqual(only.rows.count, 4)
        XCTAssertEqual(none.count, 0)
        let titles = menus.titles(AgentWindowControls.groupMenu(store: st, rows: none, name: "QA"))
        XCTAssertFalse(titles.contains { $0.hasPrefix("Stop") || $0.hasPrefix("Restart") || $0.hasPrefix("End") }, "\(titles)")
        rec.lock.withLock { rec.all = [] }
        m.runGroup(.restartAll(force: true), name: "QA", rows: none)
        XCTAssertTrue(AgentWindowControls.storeQuestion(st) == nil, "nothing is asked")
        XCTAssertEqual(rec.args.count, 0)
    }

    func testTheHeaderSaysOnThisMacOnlyWhereOthersStand() {
        for (on, help, delete) in [(true, "Restart, stop or end the sessions on this Mac in QA",
                                    "Delete QA on this Mac? This Mac's sessions in it go back to automatic placement."),
                                   (false, "Restart, stop or end the sessions in QA", "Delete QA? Sessions in it go back to automatic placement.")] {
            XCTAssertEqual(AgentSectionHeader(title: "QA", count: 1, onThisMac: on).menuHelp, help)
            XCTAssertEqual(AgentWindowControls.deleteGroupQuestion("QA", onThisMac: on), delete)
        }
    }

    // MARK: 4. Hide empty groups

    func testHideEmptyGroupsShowsAGroupOfThisMacThatHoldsOnlyRemoteRows() {
        let rows = [far("a", "host-a", .idle, .named("Empty"))]
        XCTAssertEqual(drawn(build([here("api")], rows, groups: Self.ops, hide: true)), ["Sessions: api", "group:g-empty: a/a"])
        XCTAssertEqual(drawn(build([here("api")], [], groups: Self.ops, hide: true)), ["Sessions: api"])
        XCTAssertEqual(drawn(build([here("api")], [far("a", "host-a", .blocked, .named("Empty"))], groups: Self.ops, hide: true)),
                       ["Needs you: a/a", "Sessions: api"], "it waits in Needs you: the group is empty")
    }

    // MARK: 5. Blocks

    func testABlockStandsUnderItsAgentOfTheSameHostOnly() throws {
        let view = far("view", "host-b", .idle, .named("Night"), beside: "api", blockTitle: "Changes")
        let b = far("api", "host-b", .idle, .named("Ops"))
        XCTAssertEqual(drawn(build([here("api")], [far("api"), b, view], groups: Self.ops)),
                       ["Sessions: api a/api", "group:g-ops: b/api >b/view", "group:g-empty: "])
        XCTAssertEqual(drawn(build([here("api")], [far("api"), view])), ["Sessions: api a/api", "farGroup:night: b/view"],
                       "its agent is not listed: an ordinary row, never under a namesake")
        XCTAssertEqual(drawn(build([], [b, view], blocks: false)), ["farGroup:night: b/view", "farGroup:ops: b/api"], "the switch off")
        XCTAssertEqual(drawn(build([], [far("api", "host-b", .idle, .notSaid), view])), ["Other machines: b/api >b/view"])
        XCTAssertEqual(drawn(build([], [far("api", "host-b", .blocked), view])), ["Needs you: b/api >b/view"])
        XCTAssertEqual(drawn(build([], [far("v2", "host-b", beside: "view"), view])), ["Sessions: b/v2", "farGroup:night: b/view"], "a block is no agent")
        let child = try XCTUnwrap(build([], [far("api", "host-b", alias: "API"), view]).first?.rows.last)
        XCTAssertEqual(child.title, "Changes")
        XCTAssertEqual(child.hostName, "host-b")
        XCTAssertEqual(child.age, "1m")
        XCTAssertEqual(child.block, AgentSidebar.BlockChild(type: "review", agent: "API", own: false))
        XCTAssertEqual(build([], [b, far("view", "host-b", beside: "api", blockTitle: "Changes", alias: "Mine")]).first?.rows.last?.title, "Mine", "a rename wins")
    }

    func testARemoteBlockThatWaitsMarksItsSectionAndCommandJReachesIt() {
        for (state, waits) in [(AgentState.blocked, true), (.done, false), (.idle, false)] {
            let secs = build([here("web")], [far("api"), far("view", "host-a", state, beside: "api")])
            XCTAssertEqual(secs.map(\.blockWaits), [waits], "\(state)")
        }
    }

    // MARK: 6. The drag

    func testADragOfARemoteSessionLightsNoGroupAlsoFromAPaneWhoseRowIsNotListed() throws {
        let gate = AgentPaneLayout.splitsEnabled
        AgentPaneLayout.splitsEnabled = true
        defer { AgentPaneLayout.splitsEnabled = gate }
        let lister = AgentWindowRemoteRowsTests.Lister("[\(Self.json("api", #","group":"Work""#))]")
        let (m, st, log) = base.model(lister, sessions: [here("api"), here("remote(")])
        defer { m.close() }
        st.sessionGroups = [SessionGroup(id: "w1", name: "Work", pattern: "zzz")]
        m.setCollapsed("group:w1", true)
        var timers = 0
        m.groupUnfoldAfter = { _, _ in timers += 1 }
        func drag(_ token: String?, lights: Bool, _ why: String) throws {
            timers = 0
            let src = AgentRowDragSourceView()
            src.token = try XCTUnwrap(token, why)
            src.started(m.dragHints)
            m.groupDropOver("group:w1")
            XCTAssertTrue(m.dragHints.active, "the panes still take it: \(why)")
            XCTAssertEqual(m.dragHints.groupless, !lights, why)
            XCTAssertEqual(m.dragHints.group, lights ? "group:w1" : nil, why)
            XCTAssertEqual(timers, lights ? 1 : 0, why)
            src.ended()
        }
        let remote = AgentSidebar.RowID.remote(host: "host-a", name: "api")
        XCTAssertEqual(m.row(remote)?.remote?.name, "api")
        try drag(AgentWindowModel.dragToken(remote), lights: false, "its row")
        for name in ["api", "remote("] { try drag(AgentWindowModel.dragToken(.live(here(name).key)), lights: true, "a local row, \(name)") }
        m.click(remote)
        lister.answer("[]")
        again(m, log)
        XCTAssertTrue(m.row(remote) == nil, "its row is gone, its pane stays")
        try drag(m.paneDragToken(m.layout.focused), lights: false, "the pane's header")
    }

    // MARK: 7. The numbers

    func testTheNumberKeysCountRemoteRowsInTheOrderDrawn() {
        let list = [Self.json("b", #","state":"idle","group":null"#), Self.json("n", #","state":"idle","group":"Night""#),
                    Self.json("o", ""), Self.json("w", #","state":"done","group":null"#)].joined(separator: ",")
        let (m, st, _) = base.model(.init("[\(list)]"), sessions: ["a", "c"].map { here($0) })
        defer { m.close() }
        st.sort = .name
        m.refresh()
        XCTAssertEqual(drawn(m.sections), ["Needs you: a/w", "Sessions: a a/b c", "farGroup:night: a/n", "Other machines: a/o"])
        XCTAssertEqual(m.numberedIDs, m.sections.flatMap(\.rows).map(\.id))
        XCTAssertTrue(m.selectNumbered(3))
        XCTAssertEqual(m.selection, .remote(host: "host-a", name: "b"))
        XCTAssertTrue(m.selectNumbered(4))
        XCTAssertEqual(m.selection, .live(here("c").key))
        XCTAssertEqual(m.needs, [AgentSessionKey(dir: "@host-a", name: "w"): .done])
        XCTAssertEqual(m.nextNeedingYou(agent: false), .remote(host: "host-a", name: "w"), "Command-J reaches a done one")
        // Group tabs off on this Mac: the same list, no group.
        let builds = m.sectionBuilds
        st.groupTabs = false
        m.refresh()
        XCTAssertEqual(m.sectionBuilds, builds + 1)
        XCTAssertEqual(drawn(m.sections), ["Needs you: a/w", "Sessions: a a/b c a/n", "Other machines: a/o"])
    }

    // MARK: 8. One order, and new ages

    func testBothOrdersMixTheMacs() {
        let local = [here("a10", .idle, ago: 50), here("b", .working, ago: 9), here("a2", .idle, ago: 300)]
        let rows = [far("a2", "host-b", .idle, ago: 100), far("a2", "host-a", .idle, ago: nil), far("c", "host-a", .working, ago: 5),
                    far("d", "host-a", nil, ago: 1), far("e", "host-a", ago: 1, stale: true), far("a3", "host-a", .idle, ago: 300)]
        XCTAssertEqual(drawn(build(local, rows, sort: .name)), ["Sessions: a2 a/a2 b/a2 a/a3 a10 b a/c a/d a/e"])
        XCTAssertEqual(drawn(build(local, rows, sort: .activity)), ["Sessions: a/c b a10 b/a2 a2 a/a3 a/a2 a/d a/e"],
                       "no time: last in its state; no state: after idle")
        let waiting = [far("x", "host-a", .blocked, ago: 5), far("y", "host-a", .blocked, ago: nil), far("z", "host-a", .done, ago: 1)]
        for sort in AgentIslandSort.allCases {
            XCTAssertEqual(drawn(build([here("p", .blocked, ago: 9), here("q", .done, ago: 3)], waiting, sort: sort)), ["Needs you: a/x p a/y a/z q"])
        }
    }

    func testNewTimesAgeAndOrderTheRowsAsABuildDoes() throws {
        func list(_ t: [TimeInterval]) -> ([AgentSession], [Remote]) {
            ([here("api", .idle, ago: t[0]), here("ask", .blocked, ago: t[1]), here("x-ops", .idle, ago: t[2])],
             [far("api", "host-a", .idle, ago: t[3]), far("ask", "host-a", .blocked, ago: t[4]), far("ops", "host-a", .idle, .named("Ops"), ago: t[5]),
              far("n1", "host-a", .idle, .named("Night"), ago: t[6]), far("n2", "host-b", .idle, .named("Night"), ago: t[7]),
              far("o1", "host-a", .idle, .notSaid, ago: t[8]), far("o2", "host-a", .idle, .notSaid, ago: t[9]),
              far("view", "host-a", .blocked, beside: "api", blockTitle: "Changes")])
        }
        let hosts = [Host(host: "host-b", stale: false, groups: [group("Night", "#222222")])]
        let a = list([60, 60, 60, 120, 120, 120, 60, 120, 60, 120]), b = list([600, 600, 600, 60, 60, 60, 600, 60, 600, 60])
        for sort in AgentIslandSort.allCases {
            func fresh(_ l: ([AgentSession], [Remote]), now: TimeInterval = Self.now) -> [AgentSidebar.Section] {
                build(l.0, l.1, hosts: hosts, groups: Self.ops, sort: sort, now: now)
            }
            let old = fresh(a), want = fresh(b)
            XCTAssertEqual(drawn(old) == drawn(want), false, "control: Needs you at least turns (\(sort))")
            XCTAssertEqual(try XCTUnwrap(AgentSidebar.reaged(old, sessions: b.0, remote: b.1, sort: sort, now: Self.now)), want, "\(sort)")
            XCTAssertEqual(try XCTUnwrap(AgentSidebar.reaged(old, sessions: a.0, remote: a.1, sort: sort, now: Self.now + 3600)),
                           fresh(a, now: Self.now + 3600), "the clock alone (\(sort))")
            XCTAssertTrue(AgentSidebar.reaged(old, sessions: b.0, remote: Array(b.1.dropFirst()), sort: sort, now: Self.now) == nil, "a row is gone: build")
        }
        XCTAssertEqual(drawn(build(b.0, b.1, hosts: hosts, groups: Self.ops, sort: .activity)).last, "Other machines: a/o1 a/o2", "host, then name, as before")
    }
}
