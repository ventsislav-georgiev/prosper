import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2790: a block (a dch session spawned with --block) drawn as a child row right under its agent, behind the
/// Preferences.agentBlocks switch. Fakes only: sessions built outright, stores and models never bound to a dch, views
/// hosted in windows that are never shown.
@MainActor
final class AgentWindowBlocksTests: XCTestCase {
    private let d1 = AgentWindowD1Tests()
    private static let now = AgentWindowD1Tests.now
    private static let qa = [SessionGroup(id: "g-qa", name: "QA", pattern: "-qa$")]

    private func block(_ name: String, of beside: String, _ state: AgentState = .idle, title: String = "", type: String = "review",
                       ago: TimeInterval = 60, dir: String = "/tmp/dch-test") -> AgentSession {
        var s = d1.session(name, state, ago: ago, dir: dir)
        s.block = DchListRow.Block(type: type, title: title, beside: beside)
        return s
    }

    private func build(_ s: [AgentSession], sort: AgentIslandSort = .name, groups: [SessionGroup] = [],
                       history: [DchHistoryRecord] = [], on: Bool = true) -> [AgentSidebar.Section] {
        AgentSidebar.sections(sessions: s, history: history, sort: sort, groups: groups, details: .all, now: Self.now, blocks: on)
    }

    /// "Sessions: api > api-view, web": each section's rows by session name, a child marked with ">".
    private func drawn(_ secs: [AgentSidebar.Section]) -> [String] {
        secs.map { s in "\(s.id): " + s.rows.map { ($0.block == nil ? "" : ">") + ($0.session?.name ?? $0.title) }.joined(separator: " ") }
    }

    private func keep(_ key: String) {
        let saved = Preferences.defaults.object(forKey: key)
        addTeardownBlock {
            if let saved { Preferences.defaults.set(saved, forKey: key) } else { Preferences.defaults.removeObject(forKey: key) }
        }
    }

    // MARK: Where the row is

    func testOffABlockIsAnOrdinaryRowEverywhere() {
        let blocks = [d1.session("web", .idle), d1.session("api", .done), block("api-view", of: "api", title: "Changes"), block("z-qa", of: "api")]
        let plain = blocks.map { var s = $0; s.block = nil; return s }
        let off = build(blocks, groups: Self.qa, on: false)
        XCTAssertEqual(drawn(off), ["Needs you: api", "Sessions: api-view web", "group:g-qa: z-qa"])
        XCTAssertEqual(off.map { $0.rows.map(\.title) }, build(plain, groups: Self.qa, on: false).map { $0.rows.map(\.title) })
        XCTAssertTrue(off.flatMap(\.rows).allSatisfy { $0.block == nil })
        XCTAssertEqual(build(plain, groups: Self.qa, on: true), build(plain, groups: Self.qa, on: false), "on, with no block: as off")
    }

    func testABlockSitsRightUnderItsAgentInWhateverSectionThatIs() {
        for (state, want) in [(AgentState.idle, ["Sessions: api >api-a2 >api-a10 web"]),
                              (.blocked, ["Needs you: api >api-a2 >api-a10", "Sessions: web"])] {
            let secs = build([d1.session("web", .idle), block("api-a10", of: "api"), block("api-a2", of: "api"), d1.session("api", state)])
            XCTAssertEqual(drawn(secs), want)
        }
        let grouped = build([d1.session("web", .idle), d1.session("api-qa", .idle), block("view", of: "api-qa")], groups: Self.qa)
        XCTAssertEqual(drawn(grouped), ["Sessions: web", "group:g-qa: api-qa >view"])
    }

    /// The agent's place comes from the agent alone, the block's own state is only shown on its row.
    func testABlockNeverMovesItsAgent() {
        for state in [AgentState.idle, .working, .done, .blocked] {
            let secs = build([d1.session("api", .idle, ago: 100), d1.session("web", .idle, ago: 50), block("view", of: "api", state, ago: 1)],
                             sort: .activity)
            XCTAssertEqual(drawn(secs), ["Sessions: web api >view"], "\(state)")
            XCTAssertEqual(secs.first?.rows.last?.state, state)
            XCTAssertEqual(secs.first?.rows.last?.detail, state.label)
        }
    }

    func testABlockWithNoAgentIsAnOrdinaryRow() {
        let web = d1.session("web", .idle)
        for (why, s) in [("no beside", block("view", of: "")), ("not listed", block("view", of: "gone")), ("itself", block("view", of: "view"))] {
            XCTAssertEqual(drawn(build([s, web])), ["Sessions: view web"], why)
        }
        XCTAssertEqual(drawn(build([block("view", of: "gone", .done), block("view-qa", of: "gone"), web], groups: Self.qa)),
                       ["Needs you: view", "Sessions: web", "group:g-qa: view-qa"], "its own state and group place it")
        // A block that names a block: an ordinary row; the named one still has its agent.
        XCTAssertEqual(drawn(build([d1.session("api", .idle), block("view", of: "api"), block("view2", of: "view")])),
                       ["Sessions: api >view view2"])
    }

    func testTwoDirsWithTheSameNameKeepTheirOwnBlocks() {
        let secs = build([d1.session("api", .idle, dir: "/tmp/one"), d1.session("api", .done, dir: "/tmp/two"),
                          block("view", of: "api", dir: "/tmp/two"), block("alone", of: "api", dir: "/tmp/three")])
        XCTAssertEqual(drawn(secs), ["Needs you: api >view", "Sessions: alone api"])
        XCTAssertEqual(secs.first?.rows.last?.session?.key.dir, "/tmp/two")
    }

    /// A child is live: a record of its name stays out of History, as for any live session.
    func testAChildsNameIsNotInHistory() {
        let secs = build([d1.session("api", .idle), block("view", of: "api")], history: [d1.record("view"), d1.record("old")])
        XCTAssertEqual(drawn(secs), ["Sessions: api >view", "History: old"])
    }

    // MARK: Re-aged rows

    func testAReorderKeepsEachAgentsBlocksBehindIt() throws {
        func list(api: TimeInterval, web: TimeInterval, view: TimeInterval) -> [AgentSession] {
            [d1.session("api", .idle, ago: api), d1.session("web", .idle, ago: web), block("view", of: "api", ago: view), block("a-view", of: "api", ago: 200)]
        }
        let before = build(list(api: 60, web: 120, view: 600), sort: .activity)
        XCTAssertEqual(drawn(before), ["Sessions: api >a-view >view web"])
        let after = list(api: 300, web: 120, view: 5)
        let aged = try XCTUnwrap(AgentSidebar.reaged(before, sessions: after, sort: .activity, now: Self.now))
        XCTAssertEqual(drawn(aged), ["Sessions: web api >a-view >view"])
        XCTAssertEqual(aged, build(after, sort: .activity), "a re-age is a full build's rows, the children's ages too")
        // Only a block's activity moved: nothing turns.
        let quiet = list(api: 60, web: 120, view: 1)
        XCTAssertEqual(try XCTUnwrap(AgentSidebar.reaged(before, sessions: quiet, sort: .activity, now: Self.now)), build(quiet, sort: .activity))
        XCTAssertTrue(AgentSidebar.reaged(before, sessions: quiet.filter { $0.name != "view" }, sort: .activity, now: Self.now) == nil,
                      "a child that is gone: build afresh")
    }

    // MARK: The window model: lifecycle, the switch, numbers, menus

    private func model(_ sessions: [AgentSession], groups: [SessionGroup] = [], on: Bool = true) -> (AgentWindowModel, AgentIslandStore) {
        let store = d1.store(sessions)
        store.sort = .name
        store.sessionGroups = groups
        store.agentBlocks = on
        let m = d1.windowModel(store)
        m.setVisible(true)
        addTeardownBlock { @MainActor in m.close() }
        return (m, store)
    }

    func testTheAgentEndsComesBackAndTheBlockEnds() {
        let api = d1.session("api", .idle), web = d1.session("web", .idle), view = block("view", of: "api")
        let (m, store) = model([api, web, view])
        XCTAssertEqual(drawn(m.sections), ["Sessions: api >view web"])
        store.sessions = [web, view]
        XCTAssertEqual(drawn(m.sections), ["Sessions: view web"], "its agent ended: the block stays listed")
        store.sessions = [api, web, view]
        XCTAssertEqual(drawn(m.sections), ["Sessions: api >view web"], "the agent is back under the same name")
        store.sessions = [api, web]
        XCTAssertEqual(drawn(m.sections), ["Sessions: api web"], "the block ended")
    }

    func testTheSwitchChangesTheListedRowsLiveAndKeepsTheSelection() {
        let (m, store) = model([d1.session("api", .idle), d1.session("b", .idle), block("view", of: "api")], on: false)
        XCTAssertEqual(drawn(m.sections), ["Sessions: api b view"])
        let view = AgentSidebar.RowID.live(AgentSessionKey(dir: "/tmp/dch-test", name: "view"))
        m.click(view)
        for (on, want) in [(true, "Sessions: api >view b"), (false, "Sessions: api b view")] {
            store.agentBlocks = on
            store.sessionGroups = store.sessionGroups   // the controller's order: the flag, then the groups' publish
            XCTAssertEqual(drawn(m.sections), [want])
            XCTAssertEqual(m.selection, view)
        }
    }

    func testAChildIsNumberedAndWalkedInDrawnOrder() {
        let (m, _) = model([d1.session("api", .idle), d1.session("b", .idle), block("view", of: "api")])
        let ids = ["api", "view", "b"].map { AgentSidebar.RowID.live(AgentSessionKey(dir: "/tmp/dch-test", name: $0)) }
        XCTAssertEqual(m.numberedIDs, ids)
        XCTAssertEqual(m.navigableIDs, ids)
        XCTAssertTrue(m.selectNumbered(2))
        XCTAssertEqual(m.selection, ids.dropFirst().first)
    }

    /// The group's menu reaches a child only when the group is the child's own: never a block its agent brought in.
    func testAGroupsMenuReachesNoBlockItsAgentBroughtIn() {
        let s = [d1.session("api-qa", .idle), block("view", of: "api-qa"), block("own-qa", of: "api-qa"), block("asks-qa", of: "api-qa", .blocked)]
        func menu(_ on: Bool) -> [String]? {
            build(s, groups: Self.qa, on: on).first { $0.id == "group:g-qa" }.flatMap(AgentSidebar.groupSessions)?.map(\.name)
        }
        XCTAssertEqual(drawn(build(s, groups: Self.qa)), ["group:g-qa: api-qa >asks-qa >own-qa >view"])
        XCTAssertEqual(menu(true), ["api-qa", "own-qa"])
        XCTAssertEqual(menu(false), ["api-qa", "own-qa"], "the same sessions as with the switch off")
    }

    /// The jump to the next session that needs you reads each row's own state: an idle block under a waiting agent is
    /// never its answer, a waiting block under an idle agent is.
    func testTheNeedsYouJumpReadsTheBlocksOwnState() {
        func next(_ s: [AgentSession]) -> String? {
            let (m, _) = model(s)
            m.click(.live(AgentSessionKey(dir: "/tmp/dch-test", name: "api")))
            guard case .live(let k)? = m.nextNeedingYou() else { return nil }
            return k.name
        }
        XCTAssertTrue(next([d1.session("api", .done), block("view", of: "api")]) == nil)
        XCTAssertEqual(next([d1.session("api", .idle), block("view", of: "api", .blocked)]), "view")
        XCTAssertEqual(next([d1.session("api", .idle), block("view", of: "api", .done), d1.session("web", .blocked)]), "web", "blocked first")
        XCTAssertTrue(next([d1.session("api", .idle), d1.session("web", .idle)]) == nil)
    }

    func testTheSwitchIsOffByDefaultAndReachesTheStore() throws {
        keep("agentBlocks")
        Preferences.defaults.removeObject(forKey: "agentBlocks")
        XCTAssertFalse(Preferences.agentBlocks)
        let c = AgentIslandController()
        c.showsPanel = false
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        XCTAssertFalse(store.agentBlocks)
        c.store = store
        Preferences.agentBlocks = true
        XCTAssertTrue(Preferences.defaults.bool(forKey: "agentBlocks"))
        c.rowDetailsChanged()
        XCTAssertTrue(store.agentBlocks)
        Preferences.agentBlocks = false
        c.rowDetailsChanged()
        XCTAssertFalse(store.agentBlocks)
    }

    func testTheSettingIsAWritablePreviewWithNoControlInSettings() throws {
        keep("agentBlocks")
        Preferences.agentBlocks = false
        let s = try ControlSettings.setting("agentBlocks")
        guard case .object(let row) = s.row else { return XCTFail("no row") }
        XCTAssertEqual(row["summary"], .string("Preview: draw blocks under their agent in Agent Sessions."))
        XCTAssertEqual(row["default"], .bool(false))
        XCTAssertFalse(nativeSettingsIndex.flatMap(\.keywords).contains(s.title))
        let island = AgentIslandController.shared, saved = island.store
        defer { island.store = saved }
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        island.store = store
        let change = try ControlSettings.apply(["agentBlocks": .bool(true)])
        XCTAssertTrue(Preferences.agentBlocks)
        XCTAssertTrue(store.agentBlocks, "the open window follows at once")
        change.undo?()
        XCTAssertFalse(Preferences.agentBlocks)
        XCTAssertFalse(store.agentBlocks)
    }

    // MARK: The row

    private func rows(_ b: AgentSession, agent: AgentSession) -> [AgentSidebar.Row] { build([agent, b]).flatMap(\.rows) }

    func testTheChildRowsTextAndSlots() throws {
        var b = block("view", of: "api", .working, title: "Changes")
        b.transcriptPath = "/tmp/t.jsonl"
        b.model = "claude-opus-4-7"
        b.agent = "claude"
        b.questions = 2
        b.meta = DchSessionMeta(openPRs: [DchSessionMeta.PR(url: "https://github.com/acme/api/pull/1", repo: "acme/api", num: 1, title: "t")], merged: 3)
        let r = try XCTUnwrap(rows(b, agent: d1.session("api", .idle, alias: "The API")).last)
        XCTAssertEqual(r.title, "Changes")
        XCTAssertEqual(r.detail, "Working")
        XCTAssertFalse(r.modelSlot)
        XCTAssertTrue(r.model == nil && r.agentKind == nil && r.prs.isEmpty && r.prLinks.isEmpty && r.prCount == 0 && r.counts.isEmpty)
        XCTAssertEqual(r.session?.key.name, "view")
        XCTAssertEqual(AgentSidebarRowView(row: r, selected: false).accessibilityWords.components(separatedBy: ", ").prefix(5),
                       ["Block", "review", "of The API", "Changes", "Working"])
        XCTAssertEqual(rows(block("view", of: "api"), agent: d1.session("api", .idle)).last?.title, "view", "no title: the session's")
    }

    func testTheBlocksSymbolStandsWhereTheAgentsMarkerDoes() {
        let symbol = "square.split.2x1"
        XCTAssertTrue(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil)
        for state in [AgentState.idle, .working, .done] {
            XCTAssertEqual(AgentGlyph.mark(state, kind: nil, block: true), .symbol(symbol), "\(state)")
        }
        XCTAssertEqual(AgentGlyph.mark(.blocked, kind: nil, block: true), AgentGlyph.mark(.blocked, kind: .codex), "waiting: as an agent's")
        XCTAssertEqual(AgentGlyph.mark(.idle, kind: nil), .text(AgentState.idle.glyph), "no block: as before")
    }

    /// Full mode: one step in, the same height; Mini: the row as any other.
    func testTheChildIsIndentedInFullOnlyAndNoTaller() throws {
        let all = rows(block("view", of: "api"), agent: d1.session("api", .idle))
        let agent = try XCTUnwrap(all.first), child = try XCTUnwrap(all.last)
        XCTAssertTrue(child.block != nil)
        let host = AgentRowModelEffortTests()
        let a = host.hosted1345(agent, number: 1, width: 274, backing: 2), c = host.hosted1345(child, number: 2, width: 274, backing: 2)
        let ax = try XCTUnwrap(a.frames["block"]?.minX), cx = try XCTUnwrap(c.frames["block"]?.minX)
        XCTAssertEqual(cx - ax, sz(14), accuracy: 0.5)
        XCTAssertEqual(c.height, a.height)
        func mini(_ r: AgentSidebar.Row) -> CGSize { NSHostingView(rootView: AgentSidebarRowView(row: r, selected: false, mini: true).frame(width: 120)).fittingSize }
        XCTAssertEqual(mini(child), mini(agent))
        XCTAssertEqual(miniName(child), miniName(agent), accuracy: 0.5)
    }

    /// Mini's name x: where the name starts in the rail.
    private func miniName(_ r: AgentSidebar.Row) -> CGFloat {
        final class Box { var x: [String: CGFloat] = [:] }
        let box = Box()
        AgentSidebarRowView.probe = { kind, _, rect in box.x[kind] = rect.minX }
        defer { AgentSidebarRowView.probe = nil }
        let host = NSHostingView(rootView: AgentSidebarRowView(row: r, selected: false, mini: true).frame(width: 120))
        host.frame = CGRect(x: 0, y: 0, width: 120, height: 40)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)   // never shown
        win.isReleasedWhenClosed = false
        defer { win.contentView = nil; win.close() }
        win.contentView = host
        let end = Date().addingTimeInterval(5)
        repeat { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) } while box.x["miniName"] == nil && Date() < end
        XCTAssertTrue(box.x["miniName"] != nil, "the probe saw the name")
        return box.x["miniName"] ?? -1
    }

    // MARK: #2811: a rename shows, no Move to group, a waiting block in a folded section

    private static let foldKey = "agentWindowCollapsedSections"
    private func id(_ name: String) -> AgentSidebar.RowID { .live(AgentSessionKey(dir: "/tmp/dch-test", name: name)) }

    func testARenameBeatsTheBlocksTitle() {
        for (alias, title, want) in [("Mine", "Changes", "Mine"), ("Mine", "", "Mine"), ("", "Changes", "Changes"), ("", "", "view")] {
            var b = block("view", of: "api", title: title)
            b.alias = alias
            XCTAssertEqual(rows(b, agent: d1.session("api", .idle)).last?.title, want, "alias '\(alias)', title '\(title)'")
        }
        // The window: the row every pane title reads, and the title switcher's list, live on a rename and on its clearing.
        let api = d1.session("api", .idle), view = block("view", of: "api", title: "Changes")
        let (m, store) = model([api, view])
        m.click(id("view"))
        for (alias, want) in [("", "Changes"), ("Mine", "Mine"), ("", "Changes")] {
            var b = view
            b.alias = alias
            store.sessions = [api, b]
            XCTAssertEqual(m.row(id("view"))?.title, want)
            XCTAssertEqual(m.selectedRow?.title, want)
            XCTAssertEqual(m.switcherRows(for: m.layout.focused).last?.row.title, want)
        }
    }

    /// QA q1971: dch's own list, where an empty alias is filled with the Claude or Codex session's name: no rename.
    func testAHarnessNameIsNoRename() throws {
        for (alias, title, want) in [("", "Changes", "Changes"), ("Mine", "Changes", "Mine"), ("", "", "Fix the build")] {
            let json = """
            [{"name":"view","alias":"\(alias)","harness":"Fix the build","activity_epoch":1,"state":"idle",
              "block":{"type":"review","title":"\(title)","beside":"api"}}]
            """
            let row = try XCTUnwrap(DchCommand.parseListJSON(Data(json.utf8)).first)
            let s = DchListMapping.session(row, dir: "/tmp/dch-test")
            XCTAssertEqual(s.harness, "Fix the build")
            XCTAssertEqual(rows(s, agent: d1.session("api", .idle)).last?.title, want, "alias '\(alias)', title '\(title)'")
        }
    }

    /// api (its block "view"), "alone" (a block with no listed agent) and an empty group, on a dch that sets groups.
    private func groupRig(on: Bool = true) -> (AgentWindowModel, AgentIslandStore) {
        let all = [d1.session("api", .idle), block("view", of: "api"), block("alone", of: "gone")].map { var s = $0; s.group = ""; s.groupManual = ""; return s }
        let (m, store) = model(all, groups: [SessionGroup(id: "w1", name: "Work", pattern: "zzz")], on: on)
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 196, 0])
        return (m, store)
    }

    func testMoveToGroupIsNotOfferedOnAChildOnly() throws {
        for (on, name, offered) in [(true, "view", false), (true, "alone", true), (true, "api", true), (false, "view", true)] {
            let why = "\(name), switch \(on)"
            let (m, store) = groupRig(on: on)
            var moves: [String] = []
            m.setGroup = { s, g, _ in moves.append("\(s.name) \(g ?? "-")") }
            let row = try XCTUnwrap(m.row(id(name)), why), s = try XCTUnwrap(row.session, why)
            let snap = AgentRowMenu.snapshot(row, store: store, model: m)
            XCTAssertEqual(snap.move, offered ? AgentWindowControls.moveToGroupMenu(s, store: store) : [], why)
            XCTAssertFalse(AgentWindowControls.moveToGroupMenu(s, store: store).isEmpty, "control: the session itself could move (\(why))")
            XCTAssertEqual(snap.entries, AgentWindowControls.withCopyCwd(AgentWindowControls.rowMenu(s, store: store, in: m), cwd: s.cwd),
                           "the other items stay (\(why))")
            XCTAssertEqual(m.groupDrop(try XCTUnwrap(AgentWindowModel.dragToken(row.id)), onto: "group:w1"), offered, why)
            XCTAssertEqual(moves, offered ? ["\(name) Work"] : [], why)
        }
    }

    /// The drag of a child marks and lights no group and unfolds none; another row's does, also right after a child's.
    func testAChildsDragOffersNoGroup() throws {
        keep(Self.foldKey)
        Preferences.defaults.removeObject(forKey: Self.foldKey)
        let (m, _) = groupRig()
        m.setCollapsed("group:w1", true)
        var timers = 0
        m.groupUnfoldAfter = { _, _ in timers += 1 }
        final class Seen { var on: Bool? }
        let seen = Seen()
        AgentGroupDropHint.probe = { seen.on = $1 }
        defer { AgentGroupDropHint.probe = nil }
        for (name, offered) in [("view", false), ("api", true), ("view", false), ("alone", true)] {
            let src = AgentRowDragSourceView()
            src.token = try XCTUnwrap(AgentWindowModel.dragToken(id(name)))
            timers = 0
            src.started(m.dragHints)
            m.groupDropOver("group:w1")
            XCTAssertTrue(m.dragHints.active, "the panes still take it (\(name))")
            XCTAssertEqual(m.dragHints.group, offered ? "group:w1" : nil, name)
            XCTAssertEqual(timers, offered ? 1 : 0, name)
            seen.on = nil
            let (win, host) = AXTreeSupport.hosted(AgentGroupDropHint(hints: m.dragHints, title: "Work"), CGSize(width: 100, height: 20))
            host.layoutSubtreeIfNeeded()
            let end = Date().addingTimeInterval(5)
            while seen.on == nil && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
            win.contentView = nil
            win.close()
            XCTAssertEqual(seen.on, offered, "the header's mark (\(name))")
            src.ended()
            XCTAssertFalse(m.dragHints.groupless || m.dragHints.active, "nothing left after the drag (\(name))")
        }
    }

    func testOnlyABlockedChildMarksItsSection() throws {
        func waits(_ s: [AgentSession], on: Bool = true) -> [String] { build(s, groups: Self.qa, on: on).filter(\.blockWaits).map(\.id) }
        let api = d1.session("api", .idle), qa = d1.session("api-qa", .idle)
        XCTAssertEqual(waits([api, qa, block("view", of: "api", .blocked)]), ["Sessions"], "its section alone")
        XCTAssertEqual(waits([api, qa, block("view", of: "api-qa", .blocked)]), ["group:g-qa"])
        for state in [AgentState.done, .working, .idle] { XCTAssertEqual(waits([api, block("view", of: "api", state)]), [], "\(state)") }
        XCTAssertEqual(waits([api, d1.session("web", .blocked), block("view", of: "gone", .blocked)]), [], "ordinary rows: in Needs you")
        XCTAssertEqual(waits([api, block("view", of: "api", .blocked)], on: false), [], "the switch off")
        // Only activity moved: the mark stays, as a full build has it.
        let before = [api, block("view", of: "api", .blocked, ago: 60)], after = [api, block("view", of: "api", .blocked, ago: 5)]
        XCTAssertEqual(try XCTUnwrap(AgentSidebar.reaged(build(before), sessions: after, sort: .name, now: Self.now)), build(after))
    }

    /// Folded with a waiting block: the blocked mark in its colour and the words, at the same height; else as before.
    func testTheFoldedHeaderShowsAWaitingBlock() throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let size = CGSize(width: 274, height: 40), canvas = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1)
        let ink = try XCTUnwrap(NSColor(agentGlyphColor(.blocked)).usingColorSpace(.sRGB))
        let isInk: (NSColor) -> Bool = {
            abs($0.redComponent - ink.redComponent) < 0.12 && abs($0.greenComponent - ink.greenComponent) < 0.12 && abs($0.blueComponent - ink.blueComponent) < 0.12
        }
        func header(_ folded: Bool, _ waits: Bool) -> AgentSectionHeader {
            AgentSectionHeader(title: "Sessions", count: 2, collapsed: folded, toggle: {}, blockWaits: waits)
        }
        for s: CGFloat in [1.0, 0.7] {
            ThemeRuntime.scale = s
            let plain = NSHostingView(rootView: header(true, false).frame(width: size.width)).fittingSize.height
            for (folded, waits, words) in [(true, true, "Sessions, 2, a block needs you"), (true, false, "Sessions, 2"),
                                           (false, true, "Sessions, 2"), (false, false, "Sessions, 2")] {
                let h = header(folded, waits), why = "folded \(folded), waits \(waits), scale \(s)"
                XCTAssertEqual(h.words, words, why)
                XCTAssertEqual(NSHostingView(rootView: h.frame(width: size.width)).fittingSize.height, plain, accuracy: 0.01, why)
                let rep = try d1.renderOver(h, size: size, canvas: canvas, dark: true, backing: 2)
                let drawn = d1.band(rep, isInk, in: CGRect(origin: .zero, size: size), size: size)
                if folded, waits { XCTAssertGreaterThan(drawn, 0, why) } else { XCTAssertEqual(drawn, 0, why) }
            }
        }
    }

    /// The list hands its header the section's answer: what VoiceOver reads there, folded and unfolded.
    func testTheListsFoldedHeaderSaysABlockNeedsYou() {
        keep(Self.foldKey)
        Preferences.defaults.removeObject(forKey: Self.foldKey)
        let (m, _) = model([d1.session("api", .idle), block("view", of: "api", .blocked)])
        func reads(_ want: String, not wrong: String) {
            let t = AXTreeSupport.tree(AgentSidebarList(model: m, list: .init(m, show: AgentIslandRowDetails())), CGSize(width: 274, height: 400)) {
                $0.contains { $0.named(want) }
            }
            XCTAssertTrue(t.contains { $0.named(want) }, "\(t.flatMap(\.names))")
            XCTAssertFalse(t.contains { $0.named(wrong) })
        }
        reads("Sessions, 2", not: "Sessions, 2, a block needs you")
        m.setCollapsed("Sessions", true)
        reads("Sessions, 2, a block needs you", not: "Sessions, 2")
    }

    /// Command-J into a folded section opens it, stored as a header click stores it; an open one writes nothing, and an
    /// agent's jump (keepingKeys) leaves every fold.
    func testCommandJUnfoldsTheSectionItJumpsInto() {
        keep(Self.foldKey)
        let gate = AgentPaneLayout.splitsEnabled
        AgentPaneLayout.splitsEnabled = true
        defer { AgentPaneLayout.splitsEnabled = gate }
        func rig(_ folds: [String]) -> AgentWindowModel {
            Preferences.defaults.removeObject(forKey: Self.foldKey)
            let (m, _) = model([d1.session("web", .idle), d1.session("api-qa", .idle), block("view", of: "api-qa", .blocked)], groups: Self.qa)
            m.click(id("web"))
            for f in folds { m.setCollapsed(f, true) }
            return m
        }
        let m = rig(["Sessions", "group:g-qa"])
        XCTAssertTrue(m.nextNeedsYou())
        XCTAssertFalse(m.isCollapsed("group:g-qa"))
        XCTAssertEqual(Preferences.agentWindowCollapsedSections, ["Sessions"], "stored; the other fold stays")
        XCTAssertEqual(m.selection, id("view"))
        XCTAssertTrue(m.navigableIDs.contains(id("api-qa")), "its rows show")

        let open = rig([])
        XCTAssertTrue(open.nextNeedsYou())
        XCTAssertEqual(open.selection, id("view"))
        XCTAssertTrue(Preferences.defaults.object(forKey: Self.foldKey) == nil, "an open section: nothing stored")

        let agent = rig(["group:g-qa"])
        _ = agent.keepingKeys { agent.nextNeedsYou() }
        XCTAssertEqual(Preferences.agentWindowCollapsedSections, ["group:g-qa"], "an agent's jump moves no fold")
    }

    /// The island draws every session as before: a block is no child there.
    func testTheIslandsRowIsUnchanged() {
        var plain = block("view", of: "api", title: "Changes")
        let r = AgentIslandRow.sidebarRow(plain, show: .all, now: Self.now, notice: nil)
        plain.block = nil
        XCTAssertEqual(r.title, "view")
        XCTAssertTrue(r.block == nil)
        XCTAssertEqual(AgentIslandRow.accessibilityLabel(plain, now: Self.now, show: .all),
                       AgentIslandRow.accessibilityLabel(block("view", of: "api", title: "Changes"), now: Self.now, show: .all))
    }
}
