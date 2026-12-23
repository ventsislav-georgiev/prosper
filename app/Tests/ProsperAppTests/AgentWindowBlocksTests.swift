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
