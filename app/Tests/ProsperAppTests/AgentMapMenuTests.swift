import AppKit
import Combine
import ProsperClipboard
import ProsperDCH
import SwiftUI
import XCTest
@testable import ProsperApp

// #3226: the row menu of the sidebar on a tile of the agents map. Its items are read as values from the menu's body, or as the
// NSMenu a hosted view hands out for a right-click that is never posted; no menu and no window is shown, and everything an item
// runs is the row's own. Of the life cycle rows, "failed rollback" and "foreign signer" do not apply: the map writes nothing and
// loads no code.

@MainActor
final class AgentMapMenuTests: XCTestCase {
    private let w = AgentWindowD1Tests()
    private let levels = [AgentMapLevel(harness: "claude", title: "Claude", free: 0.5, known: 1, accounts: 1, age: 60)]
    private static let reset = 1_000_000 + 4 * 3600

    private func key(_ name: String) -> AgentSessionKey { AgentSessionKey(dir: "/tmp/dch-test", name: name) }

    /// A Claude session of a dch that has groups.
    private func session(_ name: String, _ state: AgentState = .idle) -> AgentSession {
        var s = w.session(name, state, agent: "claude")
        s.group = ""
        s.cwd = "/Users/example/\(name)"
        return s
    }

    private func store(_ sessions: [AgentSession]) -> AgentIslandStore {
        let st = w.store(sessions)
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 196, 0])
        st.sessionGroups = [SessionGroup(id: "w1", name: "Work", pattern: "zzz")]
        return st
    }

    /// What the items of the menu ran, in order.
    private final class Ran { var all: [String] = [] }

    /// A visible window's model whose outside effects are written down, with its map's extension on.
    private func model(_ st: AgentIslandStore, _ ran: Ran = Ran(), closes: Bool = true) -> AgentWindowModel {
        let m = w.windowModel(st, opened: { ran.all.append("open \($0.key.name)") })
        _ = w.fakeTerminal(m)
        wire(m, ran)
        if closes { addTeardownBlock { @MainActor in m.close() } }
        return m
    }

    private func wire(_ m: AgentWindowModel, _ ran: Ran = Ran()) {
        m.makeMap = { [levels] in
            AgentMapModel(pool: {
                AgentMapPool(open: { AgentMapReader(read: { _, _ in Task { nil } }, close: {}) }, levels: { _ in levels }, limits: { h, now in
                    AgentPlanLimits(groups: [.init(harness: h, title: h.capitalized, pool: nil, accounts: [
                        .init(label: h, isCurrent: true, util: ["seven_day": 0.5], at: now, reset: ["seven_day": Self.reset], cooldown: [:],
                              claims: [("seven_day", "week")], now: now, harness: h)])])
                })
            }, power: MapPowerFake().power, now: { 1_000_000 }, after: { _, _ in AnyCancellable {} })
        }
        m.statsBins = { [] }
        m.statsAXPost = { _, _ in }
        m.pinLive = { ran.all.append("pin \($0.key.name)") }
        m.setGroup = { s, g, _ in ran.all.append("group \(s.key.name) \(g ?? "automatic")") }
        m.setVisible(true)
        m.setMapOn(true)
    }

    private func spin(_ turns: Int = 6) { for _ in 0..<turns { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }

    /// The views of a menu's body that hold its items and what they run.
    private struct Parts {
        var items: [AgentMenuEntries] = [], switches: [AgentSwitchMenus] = [], moves: [AgentSidebarMenuEntries] = [], dividers = 0
        var rows: [AgentRowMenu] = []
    }

    private func parts(_ body: Any) -> Parts {
        var p = Parts()
        func walk(_ v: Any, _ depth: Int) {
            if let x = v as? AgentRowMenu { p.rows.append(x); return }
            if let x = v as? AgentMenuEntries { p.items.append(x); return }
            if let x = v as? AgentSwitchMenus { p.switches.append(x); return }
            if let x = v as? AgentSidebarMenuEntries { p.moves.append(x); return }
            if v is Divider { p.dividers += 1; return }
            if depth < 12 { Mirror(reflecting: v).children.forEach { walk($0.value, depth + 1) } }
        }
        walk(body, 0)
        return p
    }

    /// The menu of `name`'s tile, as it is built at the right-click.
    private func tileMenu(_ m: AgentWindowModel, _ name: String) throws -> Parts {
        let row = try XCTUnwrap(parts(AgentMapTileMenu(key: key(name), sessions: m).body).rows.first, "the sidebar's own menu")
        XCTAssertEqual(row.id, .live(key(name)), "of its own session")
        XCTAssertTrue(row.model === m)
        return parts(row.body)
    }

    // MARK: M1, the same menu

    func testATileHasTheMenuOfItsRow() throws {
        let m = model(store([session("api"), session("web", .working)]))
        for name in ["api", "web"] {
            let row = parts(AgentRowMenu(id: .live(key(name)), model: m).body)
            m.openMap()
            let tile = try tileMenu(m, name)
            m.closeMap()
            XCTAssertGreaterThan(row.items.first?.entries.count ?? 0, 5, "precondition: a full menu")
            XCTAssertEqual(tile.items.map(\.entries), row.items.map(\.entries))
            XCTAssertEqual(tile.switches.map(\.menus), row.switches.map(\.menus))
            XCTAssertEqual(tile.switches.count, 1, "precondition: Model and Effort")
            XCTAssertEqual(tile.moves.map(\.entries), row.moves.map(\.entries))
            XCTAssertEqual(tile.moves.count, 1, "precondition: Move to group")
            XCTAssertEqual(tile.dividers, row.dividers)
        }
    }

    func testNoDrawOfTheMapBuildsAMenuAndNothingAboutItsHolderChanges() {
        let st = store([session("api"), session("web")]), m = model(st)
        let (win, host) = AXTreeSupport.hosted(AgentWindowRootView(model: m, scrolls: false).environment(\._accessibilityReduceMotion, true),
                                               CGSize(width: 1000, height: 640))
        defer { win.contentView = nil; win.close() }
        m.openMap()
        w.settle(host)
        let bodies = StableMenuProbe.bodies[AgentRowMenu.menuID, default: 0], snaps = AgentRowMenu.snapshotCalls
        XCTAssertGreaterThan(m.map?.size.width ?? 0, 0, "precondition: the map is drawn")
        st.sessions = [session("api", .working), session("web")]
        w.settle(host)
        m.map?.select(key("web"))
        w.settle(host)
        XCTAssertEqual(m.map?.shown.tiles.first?.state, .working, "precondition: drawn anew")
        XCTAssertEqual(StableMenuProbe.bodies[AgentRowMenu.menuID, default: 0], bodies)
        XCTAssertEqual(AgentRowMenu.snapshotCalls, snaps)
        XCTAssertEqual(Mirror(reflecting: AgentMapTileMenus(key: key("api"), sessions: m)).children.map { $0.label ?? "" }, ["key", "sessions"],
                       "equal at each draw, so that an open menu is left alone")
        XCTAssertFalse(win.isVisible)
    }

    // MARK: the menu the view hands out

    private func menu(_ host: NSView, _ at: CGPoint, _ type: NSEvent.EventType = .rightMouseDown, _ flags: NSEvent.ModifierFlags = []) throws -> NSMenu? {
        let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: host.convert(at, to: nil), modifierFlags: flags, timestamp: 0,
                                                 windowNumber: host.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        return host.menu(for: e)
    }

    private func titles(_ m: NSMenu) -> [String] { m.items.map { $0.isSeparatorItem ? "-" : $0.title + ($0.isEnabled ? "" : " (off)") } }

    func testARightClickAndAControlClickOnATileGiveItsMenuAndALevelHasNone() throws {
        let st = store([session("api"), session("web")]), m = model(st)
        m.select(.live(key("api")))
        m.openMap()
        let map = try XCTUnwrap(m.map)
        // The window's own content, so that the map has the sessions the window gives it.
        let (win, host) = AXTreeSupport.hosted(AgentWindowRootView(model: m, scrolls: false)
            .environment(\._accessibilityReduceMotion, true), CGSize(width: 1000, height: 640))
        let restore = AXTreeSupport.axOn()
        defer { restore(); win.contentView = nil; win.close() }
        func place(_ words: String) throws -> CGPoint {
            let node = try XCTUnwrap(AXTreeSupport.poll(host) { $0.contains { $0.reads(words) } }.first { $0.reads(words) }, words)
            let f = host.convert(win.convertFromScreen(node.frame), from: nil)
            return CGPoint(x: f.midX, y: f.midY)
        }
        let tile = try place(AgentMapWords.spoken(try XCTUnwrap(map.shown.tiles.last))), level = try place(AgentMapWords.spoken(levels[0]))
        let right = try XCTUnwrap(try menu(host, tile), "the tile's menu")
        right.update()
        spin()
        let said = titles(right)
        XCTAssertEqual(said.first, AgentWindowControls.openLabel)
        XCTAssertEqual(said.last, AgentWindowControls.statsLabel)
        XCTAssertEqual(map.selected, key("web"), "the tile is selected")
        XCTAssertEqual(m.selection, .live(key("api")), "and nothing else is")
        map.select(nil)
        let control = try XCTUnwrap(try menu(host, tile, .leftMouseDown, .control), "a Control-click")
        control.update()
        XCTAssertEqual(titles(control), said)
        XCTAssertTrue(m.map === map, "it opens no session")
        XCTAssertEqual(m.selection, .live(key("api")))
        let none = try menu(host, level)
        none?.update()
        XCTAssertTrue(none?.items.isEmpty ?? true, "a level has none")
        // Pressed as the menu would: Stats, of a session that ended meanwhile, then of one that is there.
        let sessions = st.sessions
        st.sessions = [session("api")]
        right.performActionForItem(at: right.numberOfItems - 1)
        spin()
        XCTAssertTrue(m.map === map && m.stats == nil, "ended: the map stays")
        st.sessions = sessions
        right.performActionForItem(at: right.numberOfItems - 1)
        spin()
        XCTAssertTrue(m.stats != nil && m.map == nil, "Stats in the map's place")
        XCTAssertFalse(win.isVisible)
    }

    // MARK: M3, its opening

    func testItsOpeningSelectsTheTileAndClosesTheLimits() throws {
        let m = model(store([session("api"), session("web")]))
        m.openMap()
        let map = try XCTUnwrap(m.map)
        map.select(key("api"))
        map.toggleLimits("claude")
        map.focusLevel("claude", true)
        XCTAssertTrue(map.limits != nil, "precondition: open")
        _ = AgentMapTileMenu(key: key("web"), sessions: m).body
        spin()
        XCTAssertTrue(map.limits == nil)
        XCTAssertEqual(map.selected, key("web"))
        XCTAssertTrue(map.levelInFocus == nil, "Return is for the tile now")
        map.menuOpens(key("gone"))
        XCTAssertEqual(map.selected, key("web"), "a tile that went meanwhile")
        m.closeMap()
        map.menuOpens(key("api"))
        XCTAssertTrue(map.selected == nil, "closed meanwhile: nothing")
    }

    // MARK: W1, entries that only act

    func testAnEntryThatOnlyActsRunsAndTheMapStays() throws {
        let ran = Ran(), m = model(store([session("api"), session("web")]), ran)
        m.select(.live(key("api")))
        m.openMap()
        let map = try XCTUnwrap(m.map), p = try tileMenu(m, "web")
        p.items.first?.open()
        p.items.first?.act(.pin)
        p.moves.first?.run(.moveToGroup("Work"))
        p.moves.first?.run(.moveToGroup(nil))
        XCTAssertEqual(ran.all, ["open web", "pin web", "group web Work", "group web automatic"])
        p.items.first?.copy()
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "/Users/example/web", "the tests' own pasteboard")
        XCTAssertTrue(m.map === map, "the map stays")
        let effort = try XCTUnwrap(p.switches.first?.menus.last?.items.first)
        p.switches.first?.act(.switchTo(effort.command))
        XCTAssertEqual(m.refusal?.id, .live(key("web")), "it ran: what it says stands on that session's line")
        XCTAssertTrue(m.map === map)
        XCTAssertTrue(m.confirming == nil && m.rowToShow == nil)
        XCTAssertEqual(ran.all.count, 4)
    }

    func testStatsTakesTheMapsPlace() throws {
        let m = model(store([session("api")]))
        m.openMap()
        m.fromRowMenu(key("api")) { m.openStats(session: session("api")) }
        XCTAssertTrue(m.stats != nil && m.map == nil)
    }

    func testTheKeysGoToTheSessionThatAnEntrySelectedUnderTheMap() throws {
        let m = model(store([session("api"), session("web")]))
        let owner = AgentStatsTests.KeysStandIn(frame: CGRect(x: 0, y: 0, width: 100, height: 100)), content = NSView()
        content.addSubview(owner)
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.model = m
        win.contentView = content
        m.statsKeysWindow = { [weak win] in win }
        defer { win.contentView = nil; win.close() }
        m.select(.live(key("api")))
        XCTAssertTrue(win.makeFirstResponder(owner))
        m.openMap()
        try tileMenu(m, "api").items.first?.open()
        m.closeMap()
        XCTAssertFalse(m.terminal.focusPending, "the same session: to who had them")
        XCTAssertTrue(win.firstResponder === owner)
        m.openMap()
        try tileMenu(m, "web").items.first?.open()
        m.closeMap()
        XCTAssertEqual(m.selection, .live(key("web")))
        XCTAssertTrue(m.terminal.focusPending, "its terminal gets them")
    }

    // MARK: W2, entries that ask or type

    func testAnEntryThatAsksClosesTheMapAndAsksAboutItsOwnSession() throws {
        for verb in [AgentWindowVerb.restart, .stop, .kill] {
            let ran = Ran(), m = model(store([session("api"), session("web")]), ran)
            m.select(.live(key("api")))
            m.openMap()
            try tileMenu(m, "web").items.first?.act(verb)
            XCTAssertTrue(m.map == nil, "\(verb): closed")
            XCTAssertEqual(m.confirming, AgentWindowConfirm(verb: verb, key: key("web")))
            XCTAssertEqual(m.selection, .live(key("web")), "its card stands over that session's pane")
            XCTAssertEqual(m.rowToShow, .live(key("web")), "its row is asked into view")
            XCTAssertEqual(ran.all, [], "nothing before the answer")
        }
    }

    func testRenameClosesTheMapAndItsFieldIsThatOfItsSession() throws {
        let m = model(store([session("api"), session("web")]))
        m.select(.live(key("api")))
        m.openMap()
        try tileMenu(m, "web").items.first?.act(.rename)
        XCTAssertTrue(m.map == nil)
        XCTAssertEqual(m.renaming, key("web"))
        XCTAssertEqual(m.selection, .live(key("web")))
        XCTAssertTrue(m.confirming == nil)
    }

    func testOpenToTheSideClosesTheMap() throws {
        try w.withSidebarRow(gate: true) {
            let m = model(store([session("api"), session("web")]), closes: false)
            defer { m.close() }
            m.paneArea = CGRect(x: 0, y: 0, width: 1600, height: 900)
            m.select(.live(key("api")))
            m.openMap()
            try tileMenu(m, "web").items.first?.side()
            XCTAssertTrue(m.map == nil)
            XCTAssertTrue(m.layout.panes.contains { $0.target == .session(dir: "/tmp/dch-test", name: "web") }, "its pane: \(m.layout.panes)")
        }
    }

    func testNewGroupShowsAHiddenSidebarAsItsFieldIsThere() throws {
        try w.withSidebarRow(gate: true) {
            Preferences.agentWindowSidebarHidden = true   // the in-memory test defaults; put back by the row
            let m = model(store([session("api"), session("web")]), closes: false)
            defer { m.close() }
            m.select(.live(key("api")))
            m.openMap()
            try tileMenu(m, "web").items.first?.act(.kill)
            XCTAssertFalse(m.sidebarShown, "a question over the pane needs no sidebar")
            XCTAssertTrue(m.rowToShow == nil, "and no row is drawn to scroll to")
            m.openMap()
            try tileMenu(m, "web").moves.first?.run(.newGroup)
            XCTAssertTrue(m.map == nil)
            XCTAssertEqual(m.newGroup?.session?.key, key("web"))
            XCTAssertTrue(m.sidebarShown)
            XCTAssertEqual(m.rowToShow, .live(key("web")))
        }
    }

    /// The sidebar itself, hosted: the row of a session that is not selected comes into view, out of a folded section too.
    func testItsRowIsUnfoldedAndScrolledTo() throws {
        try w.withCachePrefs {
            let (st, m, win, spin) = w.rowRig((1...40).map { "s\($0)" })
            defer { win.contentView = nil; win.close(); m.close(); AgentSidebarList.scrollProbe = nil }
            _ = st
            wire(m)
            spin()
            let rows = m.sections.flatMap { s in s.rows.map { (s.id, $0.id) } }
            let (section, last) = try XCTUnwrap(rows.last { if case .live = $0.1 { true } else { false } })
            guard case .live(let k) = last else { return }
            let item = try XCTUnwrap(AgentSidebarList.item(last, m))
            XCTAssertFalse(m.sidebarFullyVisible.contains(item), "precondition: out of view")
            m.setCollapsed(section, true)
            XCTAssertTrue(m.isCollapsed(section), "precondition: folded")
            let selected = m.selection
            var scrolled: [AgentSidebarList.ItemID] = []
            AgentSidebarList.scrollProbe = { scrolled.append($0) }
            m.openMap()
            m.fromRowMenu(k, uncovers: true) { m.newGroup = .init(session: st.sessions.first { $0.key == k }) }
            for _ in 0..<50 where !m.sidebarFullyVisible.contains(item) { spin() }
            XCTAssertFalse(m.isCollapsed(section))
            for _ in 0..<50 where m.rowToShow != nil { spin() }   // #3656: it waits until the row is in view
            let waits = m.rowToShow != nil, f = w.sidebarFrames(win.contentView ?? NSView(), [k.name])
            let said = "the row \(f.rows[k.name].map { "\($0)" } ?? "not drawn") in \(f.area), scrolled \(scrolled.count) times, still waiting: \(waits)"
            XCTAssertEqual(Set(scrolled), [item], said)
            XCTAssertLessThanOrEqual(scrolled.count, AgentRowAsk.most, said)
            XCTAssertTrue(m.sidebarFullyVisible.contains(item), "in view: \(said)")
            XCTAssertEqual(m.selection, selected, "New group selects nothing, as in the sidebar")
            XCTAssertTrue(m.rowToShow == nil, "done once")
        }
    }

    // MARK: M2, whose menu it is

    func testAMenuThatIsOpenWhileTheMapIsDrawnAnewStaysThatOfItsSession() throws {
        let st = store([session("api"), session("web"), session("docs")]), m = model(st)
        m.select(.live(key("api")))
        m.openMap()
        m.map?.select(key("docs"))
        let open = try tileMenu(m, "web")
        st.sessions = [session("docs", .working), session("web", .blocked), session("new")]
        XCTAssertEqual(m.map?.shown.tiles.count, 3, "precondition: drawn anew")
        open.items.first?.act(.stop)
        XCTAssertEqual(m.confirming, AgentWindowConfirm(verb: .stop, key: key("web")))
        XCTAssertEqual(m.selection, .live(key("web")))
    }

    func testAnEntryOfASessionThatEndedMeanwhileDoesNothing() throws {
        let st = store([session("api"), session("web")]), ran = Ran(), m = model(st, ran)
        m.select(.live(key("api")))
        m.openMap()
        let map = try XCTUnwrap(m.map), open = try tileMenu(m, "web")
        st.sessions = [session("api")]
        open.items.first?.open()
        open.items.first?.side()
        for verb in [AgentWindowVerb.kill, .rename, .pin] { open.items.first?.act(verb) }
        open.moves.first?.run(.moveToGroup("Work"))
        open.moves.first?.run(.newGroup)
        XCTAssertEqual(ran.all, [])
        XCTAssertTrue(m.map === map, "the map stays")
        XCTAssertTrue(m.confirming == nil && m.renaming == nil && m.newGroup == nil)
        XCTAssertEqual(m.selection, .live(key("api")))
    }

    // MARK: M5

    func testASessionOfAnotherMacHasNoTile() {
        let far = AgentSession(key: AgentSessionKey(dir: "@host-a", name: "api"), alias: "", activity: 0, state: .idle, agents: 0)
        XCTAssertEqual(AgentMapRow.list([far, session("web")], groups: []).map(\.key), [key("web")])
    }
}
