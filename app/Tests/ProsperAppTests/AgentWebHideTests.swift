import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2792: a browser pane out of the tree, and back at its place. The rows with a page on the real engine are in AgentWebHolderTests.
@MainActor final class AgentWebHideTests: XCTestCase {
    private let base = AgentWindowD1Tests()
    private var restore: (() -> Void)?
    private var shown: AgentWindowModel?
    private var models: [AgentWindowModel] = []

    override func setUp() async throws {
        let was = (AgentWebPages.shared, AgentPaneLayout.splitsEnabled, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore)
        restore = {
            (AgentWebPages.shared, AgentPaneLayout.splitsEnabled) = (was.0, was.1)
            (ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore) = (was.2, was.3, was.4)
        }
        AgentPaneLayout.splitsEnabled = true
        AgentWebPages.shared = AgentWebPages()
        AgentWebPages.shared.isOn = { true }
        AgentWebPages.shared.listedDirs = { ["/tmp/dch-test"] }
        ControlSessions.model = { [unowned self] in self.shown }
        ControlSessions.windowOpen = { [unowned self] in self.shown != nil }
        ControlSessions.islandStore = { [unowned self] in self.shown?.store }
    }

    override func tearDown() async throws {
        models.forEach { $0.close() }
        restore?()
        (restore, shown, models) = (nil, nil, [])
    }

    // MARK: the rig

    private static let small = CGSize(width: 100, height: 100), area = AgentWindowD1Tests.wideArea
    private let web = PaneTarget.web(dir: "/tmp/dch-test", name: "api")
    private func pane(_ t: PaneTarget) -> Pane { Pane(id: UUID(), target: t) }

    private func layout(_ tree: PaneNode, focused: PaneTarget? = nil) throws -> PaneLayout {
        let focus = tree.panes.first { $0.target == (focused ?? base.paneTarget("api")) }
        return PaneLayout(id: UUID(), name: nil, tree: tree, focused: try XCTUnwrap(focus).id, zoomed: nil)
    }

    private func model(_ l: PaneLayout, layouts: UserDefaults? = nil) -> AgentWindowModel {
        let st = base.store(["api", "db", "qa"].map { base.session($0, .idle) }), m = base.windowModel(st, layouts: layouts ?? base.layoutSuite())
        _ = base.splitTerminals(m)
        m.paneArea = Self.area
        m.adopt(l)
        m.setVisible(true)
        shown = m
        models.append(m)
        AgentWebPages.shared.attach(m)
        return m
    }

    private func columns() throws -> PaneLayout { try layout(.split(.columns, ratio: 0.3, .leaf(pane(base.paneTarget("api"))), .leaf(pane(web)))) }

    // MARK: the layout

    func testHideAndShowGiveTheSameTreeBack() throws {
        let api = PaneNode.leaf(pane(base.paneTarget("api"))), db = PaneNode.leaf(pane(base.paneTarget("db"))), qa = PaneNode.leaf(pane(base.paneTarget("qa")))
        let w = PaneNode.leaf(pane(web))
        let trees: [PaneNode] = [
            .split(.columns, ratio: 0.3, api, w), .split(.columns, ratio: 0.7, w, api), .split(.rows, ratio: 0.4, api, w), .split(.rows, ratio: 0.6, w, api),
            .split(.columns, ratio: 0.35, .split(.rows, ratio: 0.6, api, .split(.columns, ratio: 0.45, w, db)), qa),
            .split(.columns, ratio: 0.35, .split(.rows, ratio: 0.6, api, db), .split(.rows, ratio: 0.2, qa, w)),
            .split(.rows, ratio: 0.25, w, .split(.columns, ratio: 0.5, api, .split(.rows, ratio: 0.5, db, qa))),
        ]
        for (i, tree) in trees.enumerated() {
            for focused in [base.paneTarget("api"), web] {
                let l = try layout(tree, focused: focused), out = try XCTUnwrap(l.hiding(web))
                XCTAssertTrue(out.pane(showing: web) == nil && out.hides(web), "\(i)")
                XCTAssertEqual(out.panes.count, l.panes.count - 1, "\(i)")
                XCTAssertEqual(out.focused, l.pane(showing: base.paneTarget("api")), "\(i)")
                let back = try out.showing(web, minimum: Self.small, in: Self.area).get()
                XCTAssertEqual(back.tree, tree, "\(i)")
                XCTAssertEqual(back.focused, out.focused, "\(i)")
                XCTAssertTrue(back.hidden.isEmpty, "\(i)")
            }
        }
    }

    /// Its neighbour split: beside both parts. Closed: beside the session. No room at its place: beside the session, or refused.
    func testShownAgainAfterItsNeighbourChanged() throws {
        let l = try columns(), api = l.focused, id = try XCTUnwrap(l.pane(showing: web)), out = try XCTUnwrap(l.hiding(web))
        let more = try out.beside(api, target: base.paneTarget("db"), minimum: Self.small, in: Self.area).get()
        let there = try more.showing(web, minimum: Self.small, in: Self.area).get()
        XCTAssertEqual(there.panes.count, 3)
        XCTAssertEqual(there.tree.sibling(of: id)?.panes.map(\.id), [api], "the panes it was beside, not the new one")

        let db = pane(base.paneTarget("db"))
        let nested = try layout(.split(.columns, ratio: 0.5, .leaf(pane(base.paneTarget("api"))), .split(.rows, ratio: 0.3, .leaf(db), .leaf(pane(web)))))
        let webID = try XCTUnwrap(nested.pane(showing: web)), alone = try XCTUnwrap(nested.hiding(web)).close(db.id).get()
        let beside = try alone.showing(web, minimum: Self.small, in: Self.area).get()
        XCTAssertEqual(beside.pane(showing: web), webID, "the same pane")
        XCTAssertEqual(beside.tree.sibling(of: webID)?.panes.map(\.id), [nested.focused])

        // A row of 0.3 of 200 pt is too low, so it opens beside the session; at 150 x 150 there is no room for two.
        let flat = CGRect(x: 0, y: 0, width: 3000, height: 200), hidden = try XCTUnwrap(nested.hiding(web))
        let besides = try hidden.showing(web, minimum: Self.small, in: flat).get()
        XCTAssertEqual(besides.tree.sibling(of: webID)?.panes.map(\.id), [nested.focused])
        guard case .failure(.noRoom) = out.showing(web, minimum: Self.small, in: CGRect(x: 0, y: 0, width: 150, height: 150)) else { return XCTFail("room") }
    }

    func testWhatNeverHides() throws {
        XCTAssertTrue(try layout(.leaf(pane(web)), focused: web).hiding(web) == nil, "the last pane")
        XCTAssertTrue(try layout(.split(.columns, ratio: 0.5, .leaf(pane(web)), .leaf(pane(base.paneTarget("db")))), focused: web).hiding(web) == nil, "without its session")
        XCTAssertTrue(try columns().hiding(base.paneTarget("api")) == nil, "a session")
    }

    func testTheZoom() throws {
        var l = try layout(.split(.columns, ratio: 0.3, .leaf(pane(base.paneTarget("api"))), .split(.rows, ratio: 0.5, .leaf(pane(web)), .leaf(pane(base.paneTarget("db"))))))
        let db = try XCTUnwrap(l.pane(showing: base.paneTarget("db")))
        (l.zoomed, l.focused) = (db, db)
        let other = try XCTUnwrap(l.hiding(web))
        XCTAssertEqual([other.zoomed, other.focused], [db, db], "another pane's stays")
        XCTAssertTrue(try other.showing(web, minimum: Self.small, in: Self.area).get().zoomed == nil, "showing ends it")
        let id = try XCTUnwrap(l.pane(showing: web))
        (l.zoomed, l.focused) = (id, id)
        let own = try XCTUnwrap(l.hiding(web))
        XCTAssertTrue(own.zoomed == nil)
        XCTAssertEqual(own.focused, l.pane(showing: base.paneTarget("api")))
    }

    // MARK: saved

    func testSavedAndReadAgain() throws {
        let l = try columns(), out = try XCTUnwrap(l.hiding(web))
        func json(_ l: PaneLayout) throws -> [String: Any] { try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(l)) as? [String: Any]) }
        func read(_ j: [String: Any]) throws -> PaneLayout { try JSONDecoder().decode(PaneLayout.self, from: JSONSerialization.data(withJSONObject: j)) }
        XCTAssertTrue(try json(l)["hidden"] == nil, "as an older Prosper wrote it")
        XCTAssertEqual(try read(json(l)), l)
        XCTAssertEqual(try read(json(out)), out)
        XCTAssertTrue(try read(json(out)).repaired().repairs.isEmpty)
        var j = try json(out)
        let good = try XCTUnwrap((j["hidden"] as? [[String: Any]])?.first)
        j["hidden"] = [["axis": "sideways"], good, 7] as [Any]
        XCTAssertEqual(try read(j), out, "only the broken ones go")
        j["hidden"] = "no list"
        XCTAssertTrue(try read(j).hidden.isEmpty)
    }

    func testRepaired() throws {
        let l = try columns(), out = try XCTUnwrap(l.hiding(web)), h = try XCTUnwrap(out.hidden.first)
        func kept(_ all: [HiddenPane], in l: PaneLayout) -> [HiddenPane] {
            var l = l
            l.hidden = all
            let (fixed, repairs) = l.repaired()
            XCTAssertEqual(repairs, fixed.hidden == all ? [] : [.hiddenPane])
            return fixed.hidden
        }
        func with(_ change: (inout HiddenPane) -> Void) -> HiddenPane { var c = h; change(&c); return c }
        XCTAssertEqual(kept([h], in: out), [h])
        XCTAssertEqual(kept([h, with { $0.pane = pane(web) }], in: out), [h], "doubled")
        XCTAssertEqual(kept([h], in: l), [], "in the tree too")
        XCTAssertEqual(kept([with { $0.pane = Pane(id: out.focused, target: web) }], in: out), [], "the id of another pane")
        XCTAssertEqual(kept([with { $0.pane.target = base.paneTarget("db") }], in: out), [], "no browser pane")
        XCTAssertEqual(kept([with { $0.pane.target = nil }], in: out), [])
        XCTAssertEqual(kept([with { $0.pane.target = .web(dir: "/tmp/dch-test", name: "db") }], in: out), [], "its session has no pane here")
        XCTAssertEqual(kept([with { $0.ratio = 40 }], in: out).map(\.ratio), [PaneLayout.clampRatio(40)])
        XCTAssertEqual(kept([with { $0.beside = (0..<500).map { _ in UUID() } }], in: out).map(\.beside.count), [PaneLayout.maxPanes])
    }

    func testTheCopyHasItsOwn() throws {
        let l = try columns(), out = try XCTUnwrap(l.hiding(web)), copy = out.duplicated(name: "two")
        XCTAssertNotEqual(copy.hidden.first?.pane.id, out.hidden.first?.pane.id)
        let back = try copy.showing(web, minimum: Self.small, in: Self.area).get()
        guard case let .split(.columns, ratio, .leaf(a), .leaf(b)) = back.tree else { return XCTFail("\(back.tree)") }
        XCTAssertEqual(ratio, 0.3)
        XCTAssertEqual([a.target, b.target], [base.paneTarget("api"), web])
        XCTAssertNotEqual(out, l)
    }

    // MARK: the window

    /// Nothing is told that the pane went, the save has it, and a new window reads it hidden.
    func testHiddenInTheWindowAndAfterARestart() throws {
        let suite = base.layoutSuite(), l = try columns(), m = model(l, layouts: suite)
        var gone: [String] = []
        m.webPaneGone = { gone.append($0.name) }
        XCTAssertTrue(m.hideWebPane(of: base.paneKey("api")))
        XCTAssertFalse(m.hideWebPane(of: base.paneKey("api")), "twice")
        XCTAssertEqual(m.keyFocus, .pane)
        XCTAssertEqual(m.layout.focused, l.focused)
        XCTAssertEqual(m.layouts?.webOwners, [base.paneKey("api")])
        XCTAssertEqual(gone, [])
        let saved = try XCTUnwrap(base.savedLayouts(suite).activeLayout)
        XCTAssertTrue(saved.hides(web))
        XCTAssertEqual(try saved.showing(web, minimum: Self.small, in: Self.area).get().tree, l.tree)
        XCTAssertTrue(try m.openWebPane(of: base.paneKey("api")).get() == nil, "no new pane")
        XCTAssertEqual(m.layout.tree, l.tree)
        m.hideWebPane(of: base.paneKey("api"))
        XCTAssertTrue(m.closeWebPane(of: base.paneKey("api")), "Claude closed its last page")
        XCTAssertEqual(gone, ["api"])
        XCTAssertFalse(m.hidesWebPane(of: base.paneKey("api")))
    }

    func testNoAgentShowsIt() throws {
        let m = model(try columns())
        m.hideWebPane(of: base.paneKey("api"))
        let was = m.layout
        XCTAssertTrue(try m.openWebPane(of: base.paneKey("api"), byAgent: true).get() == nil)
        XCTAssertEqual(m.layout, was)
        m.paneArea = CGRect(x: 0, y: 0, width: 10, height: 10)
        XCTAssertTrue(try m.openWebPane(of: base.paneKey("api"), byAgent: true).get() == nil, "no room is no reason")
        guard case .failure(.noRoom) = m.openWebPane(of: base.paneKey("api")) else { return XCTFail("the person is told") }
        XCTAssertEqual(m.layout, was)
    }

    /// Another layout keeps it, and a switch there and back.
    func testTwoLayouts() throws {
        let m = model(try columns()), first = m.layout.id
        var gone: [String] = []
        m.webPaneGone = { gone.append($0.name) }
        m.hideWebPane(of: base.paneKey("api"))
        XCTAssertTrue(m.newLayout() == nil)
        XCTAssertNotEqual(m.layout.id, first)
        XCTAssertTrue(m.hidesWebPane(of: base.paneKey("api")))
        XCTAssertEqual(gone, [])
        XCTAssertTrue(m.switchLayout(first) == nil)
        XCTAssertTrue(m.layout.hides(web))
        XCTAssertTrue(m.newLayout() == nil)
        XCTAssertTrue(m.deleteLayout(first) == nil)
        XCTAssertEqual(gone, ["api"], "with its layout, as a shown one")
    }

    /// The session's pane closed: the pages stay, as a shown pane's do; the next open leaves one pane.
    func testItsSessionsPaneCloses() throws {
        let m = model(try layout(.split(.columns, ratio: 0.5, .split(.columns, ratio: 0.5, .leaf(pane(base.paneTarget("api"))), .leaf(pane(web))), .leaf(pane(base.paneTarget("db"))))))
        var gone: [String] = []
        m.webPaneGone = { gone.append($0.name) }
        m.hideWebPane(of: base.paneKey("api"))
        m.closePane(m.layout.focused)
        XCTAssertEqual(gone, [])
        XCTAssertTrue(m.hidesWebPane(of: base.paneKey("api")))
        XCTAssertTrue(m.layout.repaired().layout.hidden.isEmpty, "at the next start")
    }

    /// Hidden in a layout its session left, then opened in another: only the new pane is left, so its close ends the pages.
    func testOpenedElsewhereTheHiddenOneIsForgotten() throws {
        let m = model(try layout(.split(.columns, ratio: 0.5, .split(.columns, ratio: 0.5, .leaf(pane(base.paneTarget("api"))), .leaf(pane(web))), .leaf(pane(base.paneTarget("db"))))))
        var gone: [String] = []
        m.webPaneGone = { gone.append($0.name) }
        let first = m.layout.id
        m.hideWebPane(of: base.paneKey("api"))
        m.closePane(m.layout.focused)
        XCTAssertEqual(m.layouts?.layouts.first { $0.id == first }?.hides(web), true)
        XCTAssertTrue(m.newLayout() == nil)
        var l = m.layout
        l.tree = .leaf(Pane(id: l.focused, target: base.paneTarget("api")))
        m.adopt(l)
        XCTAssertFalse(try m.openWebPane(of: base.paneKey("api")).get() == nil, "a new pane")
        XCTAssertEqual(m.layouts?.layouts.first { $0.id == first }?.hides(web), false)
        XCTAssertEqual(gone, [])
        XCTAssertTrue(m.closeWebPane(of: base.paneKey("api")))
        XCTAssertEqual(gone, ["api"])
    }

    // MARK: the globe, the menus and the key

    private func items(_ m: AgentWindowModel, _ t: PaneTarget) throws -> [AgentPaneVerb] {
        AgentWindowControls.webMenu(m, pane: try XCTUnwrap(m.layout.pane(showing: t))).compactMap { if case let .pane(_, _, verb) = $0 { verb } else { nil } }
    }

    func testTheThreePressesAndTheirWords() throws {
        let m = model(try layout(.leaf(pane(base.paneTarget("api"))))), api = m.layout.focused, pages = AgentWebPages.shared
        func globe() -> AgentWebButton? { AgentWebButton.of(AgentWindowControls.paneMenu(m, pane: api)) { AgentWindowControls.runPane($0, pane: api, in: m) } }
        func press() throws { let g = try XCTUnwrap(globe()); g.run(g.press == .hide ? .webHide : g.press == .show ? .webShow : .web) }
        XCTAssertEqual(try items(m, base.paneTarget("api")), [.web])
        XCTAssertEqual(globe()?.press, .open)
        try press()
        XCTAssertEqual(m.layout.panes.count, 2)
        let draft = try XCTUnwrap(pages.drafts[base.paneKey("api")]), tree = m.layout.tree
        pages.typed("exam", in: draft.id)
        XCTAssertEqual(try items(m, base.paneTarget("api")), [.web, .webHide])
        XCTAssertEqual(try items(m, web), [.webHide], "in the browser pane too")
        XCTAssertEqual(globe()?.press, .hide)
        try press()
        XCTAssertEqual(m.layout.panes.map(\.id), [api])
        XCTAssertEqual(try items(m, base.paneTarget("api")), [.web, .webShow])
        XCTAssertEqual(globe()?.press, .show)
        XCTAssertEqual(pages.drafts[base.paneKey("api")], draft, "it survives")
        m.store?.sessions = []
        XCTAssertEqual(try items(m, base.paneTarget("api")), [.webShow], "it ended: still in reach")
        try press()
        XCTAssertEqual(m.layout.tree, tree)
        XCTAssertEqual(m.layout.focused, api)
        XCTAssertEqual(pages.drafts[base.paneKey("api")], draft)
        XCTAssertEqual(pages.shownAddress(draft.id), "exam", "what was typed is still there")
        let words = AgentWebButton.words
        XCTAssertEqual([words(.open, .none), words(.show, .none), words(.hide, .none)], ["Open a browser pane", "Show the browser pane", "Hide the browser pane"])
        XCTAssertEqual([words(.show, .away), words(.show, .waits)], ["Show the browser pane. Claude is using a page you do not see", "Show the browser pane. A page there waits for you"])
        XCTAssertEqual([AgentWindowControls.webHideLabel, AgentWindowControls.webShowLabel], ["Hide Browser Pane", "Show Browser Pane"])
    }

    func testTheKeyActsOnTheFocusedSessionOrItsBrowserPane() throws {
        let l = try columns(), m = model(l), pages = AgentWebPages.shared
        pages.toggle(in: m)
        XCTAssertTrue(m.layout.hides(web))
        pages.toggle(in: m)
        XCTAssertEqual(m.layout.tree, l.tree)
        m.focusPane(try XCTUnwrap(m.layout.pane(showing: web)))
        pages.toggle(in: m)
        XCTAssertTrue(m.layout.hides(web))
        XCTAssertEqual(m.layout.focused, l.focused)
        m.adopt(try layout(.leaf(pane(web)), focused: web))
        let was = m.layout
        pages.toggle(in: m)
        XCTAssertEqual(m.layout, was, "the last pane stays")
        m.adopt(.single())
        pages.toggle(in: m)
        XCTAssertEqual(m.layout.panes.count, 1, "an empty pane has none")
    }

    func testTheKeyIsFreeAndRefusedWhenTaken() throws {
        func reset() { AgentsDrawerChord.allCases.forEach { ShortcutStore.resetDrawerCombo($0) } }
        reset()
        defer { reset() }
        let mods: NSEvent.ModifierFlags = [.command, .option], combo = AgentsDrawerChord.webToggle.defaultCombo
        func route(_ key: String, _ code: UInt16, form: Bool = false) throws -> AgentsNSWindow.KeyRoute {
            AgentsNSWindow.route(try XCTUnwrap(AgentsNSWindow.keyEvent(key, mods, code)), responder: .terminal, sidebarFocused: false, terminalMode: true, renaming: false, form: form)
        }
        XCTAssertEqual(try route("l", 37), .webToggle)
        XCTAssertEqual(try route("l", 35), .webToggle, "by its letter (Dvorak)")
        XCTAssertEqual(try route("\u{434}", 37), .webToggle, "by its key where Option gives no Latin letter")
        XCTAssertEqual(try route("n", 37), .pass, "another letter on that key")
        XCTAssertEqual(try route("l", 37, form: true), .swallow)
        let w = AgentsNSWindow.windowChords
        XCTAssertTrue(ShortcutStore.drawerRefusal(combo, for: .webToggle, windowChords: w, menuChords: []) == nil, "nothing has it")
        XCTAssertFalse(ShortcutStore.drawerRefusal(combo, for: .both, windowChords: w, menuChords: []) == nil, "taken")
        XCTAssertEqual(AgentGoMenu.entries(splits: true).compactMap { $0 }.first { $0.title == "Hide or Show Browser Pane" }?.key, "l")
        AgentWebPages.shared.isOn = { false }
        XCTAssertEqual(try route("l", 37), .pass, "off")
    }
}
