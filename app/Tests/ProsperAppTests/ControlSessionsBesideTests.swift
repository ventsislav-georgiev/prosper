import AppKit
import ProsperControl
import ProsperEngine
import ProsperTerminal
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2789: ctl layout.beside opens a session's pane beside another's and moves nothing else. Every row runs on the window
/// model's own seams (AgentWindowD1Tests' fakes): no dch, fake terminal clients, windows never shown or made key; layouts
/// save to a private suite. ControlSessions' seams are set per row and put back after it; the show seams must never run.
final class ControlSessionsBesideTests: XCTestCase {
    let base = AgentWindowD1Tests()

    @MainActor private final class Notices {
        var titles: [String] = []
        let changes = ControlChanges()
        init() { changes.present = { [weak self] c, _, _ in self?.titles.append(c.title) } }
    }

    @MainActor
    private func withSeams(_ m: AgentWindowModel?, store: AgentIslandStore? = nil, open: Bool = true, _ body: () throws -> Void) rethrows {
        let saved = (ControlSessions.model, ControlSessions.islandStore, ControlSessions.windowOpen)
        let shows = (ControlSessions.showWindow, ControlSessions.showForPerson)
        defer {
            (ControlSessions.model, ControlSessions.islandStore, ControlSessions.windowOpen) = saved
            (ControlSessions.showWindow, ControlSessions.showForPerson) = shows
        }
        ControlSessions.model = { m }
        ControlSessions.islandStore = { store }
        ControlSessions.windowOpen = { open }
        ControlSessions.showWindow = { XCTFail("layout.beside never shows the window"); return nil }
        ControlSessions.showForPerson = { XCTFail("layout.beside never shows the window"); return nil }
        try body()
    }

    /// A visible model (the flag only, no window) on a private suite, `shown` side by side with the first focused; the
    /// sessions are `shown` and `more`. `attach` false in an async row: endRests waits for a main-queue turn, which cannot
    /// come while the row's own main-actor job runs.
    @MainActor
    private func model(_ shown: [String], more: [String] = ["db"], area: CGRect = AgentWindowD1Tests.wideArea,
                       attach: Bool = true) -> (m: AgentWindowModel, log: AgentWindowD1Tests.SplitTerminalLog) {
        let st = base.store((shown + more).map { base.session($0, .idle) })
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 46, 1])   // the form's gate (never run)
        let m = base.windowModel(st, layouts: base.layoutSuite())
        let log = base.splitTerminals(m)
        m.paneArea = area
        m.adopt(base.paneLayout(shown.map(base.paneTarget)))
        m.setVisible(true)
        if attach { base.endRests(log) }
        return (m, log)
    }

    @MainActor
    private func beside(_ session: String, _ other: String, _ changes: ControlChanges = ControlChanges()) throws
        -> (result: ControlJSON, change: ControlChange?) {
        try ControlSessions.beside(["session": .string(session), "beside": .string(other)], changes: changes)
    }

    private func answer(_ shown: Bool, _ reason: String? = nil) -> ControlJSON {
        .object(["shown": .bool(shown), "reason": reason.map { .string($0) } ?? .null])
    }

    @MainActor
    private func names(_ l: PaneLayout) -> [String] {
        l.panes.map { if case let .session(_, n)? = $0.target { n } else { "-" } }
    }

    /// What must not move: the layout (with the recency, which == leaves out), the parked and the saved layouts, the row and
    /// the keys' side.
    private struct State: Equatable {
        let layout: PaneLayout, recent: [UUID], parked: PaneLayout?, parkedRecent: [UUID]?, saved: PaneLayoutStore?
        var writes: Int
        let selection: AgentSidebar.RowID?, keyFocus: PaneKeys.KeyFocus, refusal: PaneRefusal?
        @MainActor init(_ m: AgentWindowModel) {
            layout = m.layout; recent = m.layout.recent; parked = m.parked; parkedRecent = m.parked?.recent; saved = m.layouts; writes = m.layoutWrites
            selection = m.selection; keyFocus = m.keyFocus; refusal = m.paneRefusal
        }
    }

    // MARK: - The pane

    /// `beside` focused and not focused: the new pane comes right after it, saved, attached; the focused pane, the
    /// recency, the row and the keys' side are as before, also once the new terminal attached.
    @MainActor
    func testOpensThePaneAndLeavesFocusAndSelection() throws {
        try base.withPaneMenu(true) {
            for (other, want) in [("api", ["api", "db", "web"]), ("web", ["api", "web", "db"])] {
                let (m, log) = model(["api", "web"])
                defer { m.close() }
                m.focusPane(try base.paneID(m, "web"))
                m.focusPane(try base.paneID(m, "api"))
                m.keyFocus = .sidebar
                let was = State(m)
                XCTAssertEqual(was.recent.count, 2, "both panes were focused")
                try withSeams(m) {
                    let r = try beside("db", other)
                    XCTAssertEqual(r.result, answer(true), other)
                    XCTAssertEqual(r.change?.summary, "db beside \(other)")
                    XCTAssertEqual(r.change?.result, answer(true))
                }
                base.endRests(log)
                XCTAssertEqual(names(m.layout), want, "right after \(other)")
                XCTAssertEqual(m.layout.focused, was.layout.focused, other)
                XCTAssertEqual(m.layout.recent, was.recent, other)
                XCTAssertEqual(m.selection, was.selection, other)
                XCTAssertEqual(m.keyFocus, was.keyFocus, other)
                XCTAssertTrue(m.layouts?.activeLayout == m.layout, "saved")
                XCTAssertEqual(try base.runtime(m, "db").terminal?.key?.name, "db", "the new pane attached")
            }
        }
    }

    /// The new pane goes along the longer side of `beside`'s pane, never the focused one's: here the two differ.
    @MainActor
    func testSplitsAlongTheLongerSideOfTheBesidePane() throws {
        func axis(_ n: PaneNode, _ t: PaneTarget) -> PaneNode.Axis? {
            guard case let .split(x, _, a, b) = n else { return nil }
            if case let .leaf(p) = b, p.target == t { return x }
            return axis(a, t) ?? axis(b, t)
        }
        let db = base.paneTarget("db"), least = CGSize(width: 300, height: 200)
        let a = Pane(id: UUID(), target: base.paneTarget("api")), w = Pane(id: UUID(), target: base.paneTarget("web"))
        let l = PaneLayout(id: UUID(), name: nil, tree: .split(.columns, ratio: 0.2, .leaf(a), .leaf(w)), focused: a.id, zoomed: nil)
        // 3000 x 1000: api is 600 x 1000 (tall), web 2400 x 1000 (wide).
        let area = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        let wide = try l.beside(w.id, target: db, minimum: least, in: area).get()
        XCTAssertEqual(axis(wide.tree, db), .columns)
        XCTAssertEqual(names(wide), ["api", "web", "db"])
        let tall = try l.beside(a.id, target: db, minimum: least, in: area).get()
        XCTAssertEqual(axis(tall.tree, db), .rows)
        XCTAssertEqual(names(tall), ["api", "db", "web"])
        XCTAssertEqual(wide.focused, a.id)
        XCTAssertEqual(tall.focused, a.id)
    }

    /// Four attached clients is the cap (11.3): the new pane waits on Connect, and none of the four loses its client.
    @MainActor
    func testANewPaneOverTheClientCapTakesNoOtherPanesClient() throws {
        try base.withPaneMenu(true) {
            let (m, log) = model(["a", "b", "c", "d"], more: ["e"], area: AgentWindowD1Tests.tallArea)
            defer { m.close() }
            XCTAssertEqual(log.spawned.sorted(), ["a", "b", "c", "d"])
            try withSeams(m) { XCTAssertEqual(try beside("e", "a").result, answer(true)) }
            base.endRests(log)
            XCTAssertEqual(m.connectPanes, [try base.paneID(m, "e")])
            for n in ["a", "b", "c", "d"] { XCTAssertEqual(try base.runtime(m, n).terminal?.key?.name, n) }
        }
    }

    // MARK: - The keys

    /// The window's real root view, never shown: `shown` side by side, the first focused. `single`: then api, outside
    /// them, picked: the single-pane view.
    @MainActor
    private func windowModel(_ shown: [String], single: Bool = false) throws -> (AgentWindowModel, AgentWindowD1Tests.SplitTerminalLog) {
        let l = base.paneLayout(shown.map(base.paneTarget)), d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        let m = base.windowModel(base.store((shown + ["db"] + (single ? ["api"] : [])).map { base.session($0, .idle) }), layouts: d)
        let log = base.splitTerminals(m)
        if single {
            m.setVisible(true)
            m.select(.live(base.paneKey("api")))
            XCTAssertTrue(m.parked != nil, "the single-pane view")
        }
        return (m, log)
    }

    /// The keys in api's terminal stay there when a pane opens beside it, or beside another pane, and once the new
    /// pane's terminal is live in the window; the undo leaves them too.
    @MainActor
    func testTheFirstResponderStaysThroughTheNewTerminalsAttach() throws {
        try base.withPaneMenu(true) {
            for (saved, single, other) in [(["api"], false, "api"), (["api", "web"], false, "web"), (["web", "ops"], true, "api")] {
                let (m, log) = try windowModel(saved, single: single), shown = names(m.layout)
                m.setVisible(true)
                defer { m.close() }
                let (win, host) = base.focusWindow(m)
                defer { win.close() }
                base.endRests(log)
                base.paneFocusSettle(host) { m.terminal.phase == .live && m.terminal.view?.window === win }
                let api = try XCTUnwrap(m.terminal.view)
                XCTAssertTrue(m.focusSelection())
                base.paneFocusSettle(host) { win.firstResponder === api }
                XCTAssertTrue(win.firstResponder === api, "the keys in api's terminal")
                try withSeams(m) {
                    let r = try beside("db", other)
                    XCTAssertEqual(r.result, answer(true))
                    base.paneFocusSettle(host) { log.rests.isEmpty == false }
                    base.endRests(log)
                    let db = try base.runtime(m, "db")
                    base.paneFocusSettle(host) { db.terminal?.phase == .live && db.terminal?.view?.window === win }
                    XCTAssertTrue(db.terminal?.view?.window === win, "the new terminal is live in the window")
                    base.paneFocusDrain(host)
                    XCTAssertTrue(win.firstResponder === api, "beside \(other)")
                    XCTAssertTrue(m.terminal.view === api)
                    XCTAssertTrue(m.parked == nil, "a layout now")
                    r.change?.undo?()
                    base.paneFocusDrain(host)
                    XCTAssertEqual(names(m.layout), shown)
                    XCTAssertTrue(win.firstResponder === api, "after the undo")
                    XCTAssertTrue(m.terminal.view === api)
                    XCTAssertEqual(m.parked != nil, single)
                    XCTAssertEqual(log.spawned.filter { $0 == "api" }.count, 1, "never attached again")
                }
                XCTAssertFalse(win.isVisible, "never shown")
                XCTAssertFalse(win.isKeyWindow, "never key")
            }
        }
    }

    /// A focus asked for before api's terminal could take it stays api's: the new pane has none pending, and when the
    /// views come up the keys land in api's terminal, not in the new one.
    @MainActor
    func testAPendingFocusLandsInTheFocusedPaneNotTheNewOne() throws {
        for single in [false, true] { try base.withPaneMenu(true) {
            let (m, log) = try windowModel(single ? ["web", "ops"] : ["api"], single: single)
            m.paneArea = CGRect(x: 0, y: 0, width: 700, height: 600)
            m.setVisible(true)
            defer { m.close() }
            XCTAssertTrue(m.focusSelection())
            XCTAssertTrue(m.terminal.focusPending, "no view yet: pending")
            try withSeams(m) { XCTAssertEqual(try beside("db", "api").result, answer(true)) }
            XCTAssertTrue(m.terminal.focusPending, "still api's")
            base.endRests(log)
            let db = try base.runtime(m, "db")
            XCTAssertEqual(db.terminal?.focusPending, false)
            let (win, host) = base.focusWindow(m)
            defer { win.close() }
            base.endRests(log)
            base.paneFocusSettle(host) { m.terminal.view.map { win.firstResponder === $0 } == true && db.terminal?.view?.window === win }
            base.paneFocusDrain(host)
            let api = try XCTUnwrap(m.terminal.view)
            XCTAssertEqual(m.terminal.key?.name, "api")
            XCTAssertTrue(win.firstResponder === api)
            XCTAssertFalse(win.isVisible, "never shown")
        } }
    }

    // MARK: - shown: false

    /// Each reason, with nothing changed on screen, in the saved layouts or in the notice line, and no change to log.
    @MainActor
    func testEveryRefusalAnswersItsReasonAndChangesNothing() throws {
        func expect(_ reason: String, _ m: AgentWindowModel, _ s: String = "db", _ other: String = "api",
                               open: Bool = true, line: UInt = #line) throws {
            let was = State(m)
            try withSeams(m, open: open) {
                let r = try beside(s, other)
                XCTAssertEqual(r.result, answer(false, reason), line: line)
                XCTAssertTrue(r.change == nil, "nothing to log", line: line)
            }
            XCTAssertEqual(State(m), was, reason, line: line)
        }
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"], more: ["db", "db2"])
            defer { m.close() }
            try expect("window-closed", m, open: false)
            try expect("beside-not-shown", m, "db", "db2")
            m.openNewSession()
            XCTAssertTrue(m.newSession != nil, "the form is open")
            try expect("form-open", m)
            XCTAssertTrue(m.newSession != nil, "the form stays open")
            m.cancelNewSession()
            XCTAssertTrue(m.perform(.zoom))
            try expect("zoomed", m)
            try expect("zoomed", m, "web")
            XCTAssertTrue(m.perform(.zoom))
            AgentPaneLayout.splitsEnabled = false
            try expect("splits-off", m)
            AgentPaneLayout.splitsEnabled = true
            // Too small for its two panes: no third, and web, in the layout but not drawn, is not on screen either.
            m.paneArea = CGRect(x: 0, y: 0, width: 400, height: 300)
            try expect("no-room", m)
            try expect("no-room", m, "web")
            m.paneArea = AgentWindowD1Tests.wideArea
            // The single-pane view: the parked layout's panes are not on screen, and the one pane may have no room to split.
            m.select(.live(base.paneKey("db")))
            XCTAssertTrue(m.parked != nil, "the single-pane view")
            try expect("beside-not-shown", m, "db2", "api")
            m.paneArea = CGRect(x: 0, y: 0, width: 400, height: 300)
            try expect("no-room", m, "db2", "db")
        }
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"], more: ["db", "db2"])
            defer { m.close() }
            let first = m.layout.id
            for _ in 0..<7 { XCTAssertTrue(m.newLayout() == nil) }   // the suite's first layout and api + web are two
            XCTAssertTrue(m.switchLayout(first) == nil)
            m.select(.live(base.paneKey("db")))
            XCTAssertTrue(m.parked != nil, "the single-pane view")
            XCTAssertEqual(m.layouts?.layouts.count, 9)
            try expect("layout-cap", m, "db2", "db")
            XCTAssertTrue(m.paneRefusal == nil, "no notice")
        }
        try base.withPaneMenu(true) {
            let (m, _) = model(["a1", "a2", "a3", "a4", "a5", "a6"])
            defer { m.close() }
            try expect("pane-cap", m, "db", "a1")
            m.close()
            try expect("window-closed", m, "db", "a1")
        }
        try withSeams(nil, store: base.store([base.session("api", .idle), base.session("db", .idle)])) {
            XCTAssertEqual(try beside("db", "api").result, answer(false, "window-closed"), "never opened")
        }
    }

    /// The default seam reads the real window, never opened under the tests: closed.
    @MainActor
    func testTheWindowOpenSeamReadsTheAgentSessionsWindow() {
        XCTAssertFalse(AgentsWindow.shared.isOpen, "precondition")
        XCTAssertFalse(ControlSessions.windowOpen())
    }

    /// On screen already: shown, nothing moved, nothing logged, wherever `beside` is.
    @MainActor
    func testASessionAlreadyShownChangesNothing() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            defer { m.close() }
            let was = State(m)
            try withSeams(m) {
                for other in ["api", "db"] {
                    let r = try beside("web", other)
                    XCTAssertEqual(r.result, answer(true), other)
                    XCTAssertTrue(r.change == nil, other)
                }
            }
            XCTAssertEqual(State(m), was)
        }
    }

    /// Names are resolved as layout.set's: unknown, ambiguous and one session twice are errors, window or not.
    @MainActor
    func testBadNamesAreErrors() throws {
        let st = base.store([base.session("api", .idle, alias: "Same"), base.session("web", .idle, alias: "Same"), base.session("db", .idle)])
        try withSeams(nil, store: st) {
            for (s, o) in [("nope", "api"), ("db", "nope"), ("Same", "db"), ("db", "Same")] {
                XCTAssertThrowsError(try beside(s, o), "\(s) \(o)")
            }
            XCTAssertThrowsError(try beside("api", "api")) {
                XCTAssertEqual(($0 as? ControlError)?.message, "session and beside are the same session")
            }
        }
        try withSeams(nil) {
            XCTAssertThrowsError(try beside("db", "api")) { XCTAssertEqual(($0 as? ControlError)?.message, ControlSessions.islandOff) }
        }
    }

    // MARK: - Undo

    /// #2876: the person closed the pane: `ctl log` does not say that the undo did it.
    @MainActor
    func testTheUndoOfAPaneThatIsGoneIsRefused() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api"])
            defer { m.close() }
            let n = Notices()
            try withSeams(m) {
                let change = try XCTUnwrap(try beside("db", "api", n.changes).change)
                m.closePane(try base.paneID(m, "db"))
                XCTAssertFalse(LoggedUndo(change).run())
                XCTAssertEqual(n.titles, ["db: pane not closed"])
            }
        }
    }

    /// Undo closes the pane and nothing else, a one-pane layout staying a layout; a pane the person focused since hands
    /// the focus back. Nothing is said.
    @MainActor
    func testUndoClosesThePaneItOpened() throws {
        try base.withPaneMenu(true) {
            for shown in [["api"], ["api", "web"]] {
                let (m, _) = model(shown)
                defer { m.close() }
                let was = State(m), n = Notices()
                try withSeams(m) {
                    try beside("db", "api", n.changes).change?.undo?()
                    XCTAssertEqual(m.layout, was.layout)
                    XCTAssertEqual(m.layouts, was.saved)
                    XCTAssertEqual(m.selection, was.selection)
                    let again = try beside("db", "api", n.changes).change
                    m.focusPane(try base.paneID(m, "db"))
                    again?.undo?()
                    XCTAssertEqual(m.layout, was.layout, "the focus went back to api")
                }
                XCTAssertEqual(n.titles, [])
            }
        }
    }

    /// #2807: the person zoomed after the call. A zoom on another pane stays through the undo, and stays on the focused
    /// pane (7.4); with one pane left, or the closed pane itself zoomed, there is no zoom. Close Pane still unzooms (7.3):
    /// AgentPaneLayoutTests.testSplitOrCloseWhileZoomedUnzoomsFirst.
    @MainActor
    func testUndoKeepsAZoomOnAnotherPane() throws {
        let rows: [(shown: [String], zoom: String, kept: Bool, focus: String)] = [
            (["api", "web"], "web", true, "web"),
            (["api", "web"], "api", true, "api"),
            (["api"], "api", false, "api"),
            (["api", "web"], "db", false, "api"),
        ]
        try base.withPaneMenu(true) {
            for r in rows {
                let why = "\(r.shown), \(r.zoom) zoomed"
                let (m, _) = model(r.shown)
                defer { m.close() }
                let was = m.layout, n = Notices()
                try withSeams(m) {
                    let undo = try XCTUnwrap(try beside("db", "api", n.changes).change?.undo)
                    let zoomed = try base.paneID(m, r.zoom)
                    m.focusPane(zoomed)
                    XCTAssertTrue(m.perform(.zoom), why)
                    XCTAssertEqual(m.layout.zoomed, zoomed, why)
                    undo()
                    XCTAssertEqual(m.layout.tree, was.tree, why)
                    XCTAssertEqual(m.layout.zoomed, r.kept ? zoomed : nil, why)
                    XCTAssertEqual(m.layout.focused, try base.paneID(m, r.focus), why)
                    XCTAssertEqual(m.layouts?.layouts.first { $0.id == was.id }, m.layout, "\(why): saved as shown")
                }
                XCTAssertEqual(n.titles, [], why)
            }
        }
    }

    /// The pane shows another session, is gone, holds an open New session form or is in a layout left since: undo changes
    /// nothing and says so.
    @MainActor
    func testUndoAfterThePaneWasChangedChangesNothingAndSaysSo() throws {
        let ops = base.paneKey("ops")
        let person: [(String, @MainActor (AgentWindowModel, UUID) -> Void)] = [
            ("another session", { m, p in m.choose(.live(ops), into: p) }),
            ("closed", { m, p in m.perform(.closePane, pane: p) }),
            ("form", { m, p in m.focusPane(p); m.openNewSession(); XCTAssertTrue(m.newSession != nil) }),
            ("another layout", { m, _ in XCTAssertTrue(m.newLayout() == nil) }),
        ]
        try base.withPaneMenu(true) {
            for (what, act) in person {
                let (m, _) = model(["api", "web"], more: ["db", "ops"])
                defer { m.close() }
                let n = Notices()
                try withSeams(m) {
                    let undo = try XCTUnwrap(try beside("db", "api", n.changes).change?.undo)
                    act(m, try base.paneID(m, "db"))
                    let was = State(m), form = m.newSession != nil
                    undo()
                    XCTAssertEqual(State(m), was, what)
                    XCTAssertEqual(m.newSession != nil, form, what)
                }
                XCTAssertEqual(n.titles, ["db: pane not closed"], what)
                m.cancelNewSession()
            }
        }
    }

    // MARK: - The single-pane view

    /// A model whose layout of api and web is parked under the single-pane view of db; ops is in no pane.
    @MainActor
    private func singleView() throws -> (m: AgentWindowModel, log: AgentWindowD1Tests.SplitTerminalLog) {
        let (m, log) = model(["api", "web"], more: ["db", "ops"])
        m.focusPane(try base.paneID(m, "web"))
        m.focusPane(try base.paneID(m, "api"))
        m.select(.live(base.paneKey("db")))
        base.endRests(log)
        XCTAssertEqual(names(m.layout), ["db"])
        XCTAssertEqual(m.parked.map(names), ["api", "web"])
        XCTAssertEqual(m.parked?.recent.count, 2, "both its panes were focused")
        return (m, log)
    }

    /// From the single-pane view: the view and the new pane are a new saved layout, the parked one stays as it was, nothing
    /// else moves and db's client is the same one. Undo is the state before, whole, so twelve rounds never meet the 9.
    @MainActor
    func testFromTheSinglePaneViewMakesALayoutAndUndoTakesItBack() throws {
        try base.withPaneMenu(true) {
            let (m, log) = try singleView()
            defer { m.close() }
            m.keyFocus = .sidebar
            let was = State(m), db = m.terminal, n = Notices(), saved = try XCTUnwrap(m.layouts?.layouts)
            try withSeams(m) {
                for i in 0..<12 {
                    let session = i % 2 == 0 ? "ops" : "web"   // web: in the parked layout only, so not on screen
                    let r = try beside(session, "db", n.changes)
                    XCTAssertEqual(r.result, answer(true), session)
                    base.endRests(log)
                    XCTAssertEqual(names(m.layout), ["db", session])
                    XCTAssertTrue(m.parked == nil, "a layout now")
                    XCTAssertEqual(m.layouts?.layouts, saved + [m.layout], "the new one saved, the parked one as it was")
                    XCTAssertTrue(m.layouts?.activeLayout == m.layout)
                    XCTAssertEqual(m.layout.focused, was.layout.focused)
                    XCTAssertEqual(m.layout.recent, was.recent)
                    XCTAssertEqual(m.selection, was.selection)
                    XCTAssertEqual(m.keyFocus, was.keyFocus)
                    XCTAssertEqual(try base.runtime(m, session).terminal?.key?.name, session, "the new pane attached")
                    r.change?.undo?()
                    var now = State(m)
                    now.writes = was.writes
                    XCTAssertEqual(now, was, "round \(i)")
                    XCTAssertTrue(m.terminal === db)
                }
            }
            XCTAssertEqual(log.spawned.filter { $0 == "db" }.count, 1, "db's client is the one it had")
            XCTAssertEqual(n.titles, [])
        }
    }

    /// Undo still takes the layout back when only the focus moved, when the person went to another layout and came back
    /// (the earlier one is the active one again, not the last visited), and when that one was renamed since (it is parked under its new name).
    @MainActor
    func testUndoFromTheSinglePaneViewAfterHarmlessMoves() throws {
        let person: [(String, @MainActor (AgentWindowModel, UUID, UUID) -> Void)] = [
            ("focus", { m, p, _ in m.focusPane(p) }),
            ("away and back", { m, _, home in
                let made = m.layout.id
                XCTAssertTrue(m.switchLayout(home) == nil)
                XCTAssertTrue(m.switchLayout(made) == nil)
            }),
            ("away to a new one and back", { m, _, _ in
                let made = m.layout.id
                XCTAssertTrue(m.newLayout() == nil)
                XCTAssertTrue(m.switchLayout(made) == nil)
            }),
            ("renamed", { m, _, home in XCTAssertTrue(m.renameLayout(home, to: "Work") == nil) }),
        ]
        try base.withPaneMenu(true) {
            for (what, act) in person {
                let (m, _) = try singleView()
                defer { m.close() }
                let was = State(m), n = Notices(), home = try XCTUnwrap(m.parked), saved = try XCTUnwrap(m.layouts?.layouts.map(\.id))
                try withSeams(m) {
                    let undo = try XCTUnwrap(try beside("ops", "db", n.changes).change?.undo)
                    act(m, try base.paneID(m, "ops"), home.id)
                    undo()
                }
                XCTAssertEqual(m.layout, was.layout, what)
                XCTAssertEqual(m.selection, was.selection, what)
                XCTAssertEqual(m.parked?.id, home.id, what)
                XCTAssertEqual(m.parked?.name, what == "renamed" ? "Work" : nil, what)
                XCTAssertEqual(m.layouts?.layouts.prefix(saved.count).map(\.id), saved, what)
                XCTAssertEqual(m.layouts?.layouts.count, saved.count + (what == "away to a new one and back" ? 1 : 0), "\(what): the made one is gone")
                XCTAssertFalse(m.layouts?.layouts.contains { $0.id == was.layout.id } ?? true, what)
                XCTAssertTrue(m.layouts?.activeLayout == m.parked, what)
                XCTAssertEqual(n.titles, [], what)
            }
        }
    }

    /// The person changed the layout the call made, left it, is renaming it or deleted the earlier one: undo changes
    /// nothing and says so.
    @MainActor
    func testUndoFromTheSinglePaneViewAfterAChangeChangesNothingAndSaysSo() throws {
        let web = base.paneKey("web"), size = AgentWindowD1Tests.wideArea.size
        let person: [(String, @MainActor (AgentWindowModel, UUID) -> Void)] = [
            ("another pane", { m, _ in XCTAssertTrue(m.perform(.split(.columns))) }),
            ("name", { m, _ in XCTAssertTrue(m.renameLayout(m.layout.id, to: "Mine") == nil) }),
            ("split", { m, _ in m.nudge([], up: true, in: size) }),
            ("target", { m, _ in m.choose(.live(web), into: m.layout.focused) }),
            ("zoom", { m, _ in XCTAssertTrue(m.perform(.zoom)) }),
            ("earlier layout active", { m, home in XCTAssertTrue(m.switchLayout(home) == nil) }),
            ("renaming", { m, _ in m.beginLayoutRename(m.layout.id) }),
            ("earlier layout deleted", { m, home in XCTAssertTrue(m.deleteLayout(home) == nil) }),
        ]
        try base.withPaneMenu(true) {
            for (what, act) in person {
                let (m, _) = try singleView()
                defer { m.close() }
                let n = Notices(), home = try XCTUnwrap(m.parked)
                try withSeams(m) {
                    let undo = try XCTUnwrap(try beside("ops", "db", n.changes).change?.undo), made = State(m)
                    act(m, home.id)
                    let was = State(m), renaming = m.layoutRenaming
                    XCTAssertTrue(was != made || renaming != nil, "\(what): the person's change took")
                    undo()
                    XCTAssertEqual(State(m), was, what)
                    XCTAssertEqual(m.layoutRenaming, renaming, what)
                }
                XCTAssertEqual(n.titles, ["ops: pane not closed"], what)
            }
        }
    }

    // MARK: - #3642: the shell has ended

    /// The list no longer has `name`, then History has its end: the store's two publishes, in their order.
    @MainActor
    private func end(_ m: AgentWindowModel, _ name: String, _ end: String = "killed", lived: TimeInterval = 600,
                     _ edit: (inout DchHistoryRecord) -> Void = { _ in }) {
        m.store?.sessions.removeAll { $0.key == base.paneKey(name) }
        var r = base.record(name, ago: 0)
        r.end = end
        r.started = r.ended - lived
        edit(&r)
        m.store?.history.insert(r, at: 0)
    }

    /// However it ended, its pane goes once History says so, and all else is as before the call. The focus of the ended
    /// shell itself goes on to the pane beside it, as with Close Pane.
    @MainActor
    func testAShellsPaneClosesWhenTheShellHasEnded() throws {
        try base.withPaneMenu(true) {
            for how in ["exit 0", "exit 1", "killed", "stopped", "signal 15 from 42 /bin/zsh"] {
                for focused in [false, true] {
                    let (m, _) = model(["api", "web"]), why = "\(how), focused \(focused)"
                    defer { m.close() }
                    m.focusPane(try base.paneID(m, "web"))
                    m.focusPane(try base.paneID(m, "api"))
                    m.keyFocus = .sidebar
                    var was = State(m)
                    try withSeams(m) { XCTAssertEqual(try beside("db", focused ? "api" : "web").result, answer(true), why) }
                    if focused { m.focusPane(try base.paneID(m, "db")); m.keyFocus = .sidebar }
                    m.store?.sessions.removeAll { $0.key == base.paneKey("db") }
                    XCTAssertEqual(names(m.layout), focused ? ["api", "db", "web"] : ["api", "web", "db"], "\(why): not before its end is known")
                    end(m, "db", how)
                    was.writes = m.layoutWrites
                    XCTAssertEqual(State(m), was, why)
                }
            }
        }
    }

    /// From the single-pane view: the layout of the call goes with the pane, also when its panes were sized or zoomed. One
    /// the person named stays, with the pane that is left.
    @MainActor
    func testTheLayoutTheCallMadeGoesWithTheShell() throws {
        let size = AgentWindowD1Tests.wideArea.size
        let person: [(String, Bool, @MainActor (AgentWindowModel) -> Void)] = [
            ("nothing", true, { _ in }),
            ("size", true, { m in m.nudge([], up: true, in: size) }),
            ("zoom", true, { m in XCTAssertTrue(m.perform(.zoom)) }),
            ("name", false, { m in XCTAssertTrue(m.renameLayout(m.layout.id, to: "Mine") == nil) }),
        ]
        try base.withPaneMenu(true) {
            for (what, goes, act) in person {
                let (m, _) = try singleView()
                defer { m.close() }
                var was = State(m)
                try withSeams(m) { XCTAssertEqual(try beside("ops", "db").result, answer(true), what) }
                let made = State(m)
                act(m)
                XCTAssertEqual(State(m) != made, what != "nothing", "\(what): the person's change took")
                end(m, "ops")
                XCTAssertEqual(names(m.layout), ["db"], what)
                XCTAssertEqual(m.parked == nil, !goes, what)
                if goes {
                    was.writes = m.layoutWrites
                    XCTAssertEqual(State(m), was, what)
                } else {
                    XCTAssertEqual(m.layouts?.activeLayout?.name, "Mine")
                    XCTAssertEqual(m.layout.focused, was.layout.focused)
                }
            }
        }
    }

    /// The card stays: in a pane the person opened, for an agent, after a failure at once, and for the last pane.
    @MainActor
    func testEveryOtherPaneKeepsItsCard() throws {
        let agents: [(String, (inout DchHistoryRecord) -> Void)] = [
            ("claude in it", { $0.agent = DchHistoryRecord.Agent(kind: "claude") }),
            ("codex in it", { $0.codex = DchHistoryRecord.Codex(threadID: "t") }),
            ("started as claude", { $0.argv = ["claude"] }),
            ("started as codex", { $0.argv = ["codex"] }),
        ]
        try base.withPaneMenu(true) {
            for (what, edit) in agents {
                let (m, _) = model(["api", "web"])
                defer { m.close() }
                try withSeams(m) { XCTAssertEqual(try beside("db", "api").result, answer(true), what) }
                end(m, "db", "killed", edit)
                XCTAssertEqual(names(m.layout), ["api", "db", "web"], what)
            }
            for (how, lived, stays) in [("exit 127", 1.0, true), ("signal 9", 2, true), ("exit 127", 3, false), ("exit 0", 1, false), ("killed", 1, false)] {
                let (m, _) = model(["api", "web"])
                defer { m.close() }
                try withSeams(m) { XCTAssertEqual(try beside("db", "api").result, answer(true)) }
                end(m, "db", how, lived: lived)
                XCTAssertEqual(names(m.layout), stays ? ["api", "db", "web"] : ["api", "web"], "\(how) after \(lived) s")
            }
            let (own, _) = model(["api"])
            defer { own.close() }
            own.select(.live(base.paneKey("db")), placement: .side)
            XCTAssertEqual(names(own.layout), ["api", "db"])
            try withSeams(own) { XCTAssertEqual(try beside("db", "api").result, answer(true), "shown already") }
            end(own, "db")
            XCTAssertEqual(names(own.layout), ["api", "db"], "the person's")

            let (last, _) = model(["api"])
            defer { last.close() }
            try withSeams(last) { XCTAssertEqual(try beside("db", "api").result, answer(true)) }
            last.closePane(try base.paneID(last, "api"))
            end(last, "db")
            XCTAssertEqual(names(last.layout), ["db"], "the last pane")
            XCTAssertTrue(last.perform(.split(.columns)))
            last.refresh()
            XCTAssertEqual(last.layout.panes.count, 2, "nor later")
        }
    }

    /// The pane shows another session by now: it stays, also once that one has ended.
    @MainActor
    func testARetargetedPaneStays() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"], more: ["db", "ops"])
            defer { m.close() }
            try withSeams(m) { XCTAssertEqual(try beside("db", "api").result, answer(true)) }
            m.choose(.live(base.paneKey("ops")), into: try base.paneID(m, "db"))
            end(m, "db")
            XCTAssertEqual(names(m.layout), ["api", "ops", "web"])
            end(m, "ops")
            XCTAssertEqual(names(m.layout), ["api", "ops", "web"])
        }
    }

    @MainActor
    func testOfTwoShellsOnlyTheEndedOnesPaneCloses() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api"], more: ["db", "ops"])
            defer { m.close() }
            try withSeams(m) {
                XCTAssertEqual(try beside("db", "api").result, answer(true))
                XCTAssertEqual(try beside("ops", "db").result, answer(true))
            }
            end(m, "db")
            XCTAssertEqual(names(m.layout), ["api", "ops"])
            end(m, "ops")
            XCTAssertEqual(names(m.layout), ["api"])
        }
    }

    /// Ended before the call: an error, as for any name that is not listed. A list that is empty for a moment beside the
    /// record of an earlier session of the name is no end.
    @MainActor
    func testAnEndBeforeTheCallIsAnErrorAndAnOldRecordIsNoEnd() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api"])
            defer { m.close() }
            end(m, "db")
            let was = State(m)
            try withSeams(m, store: m.store) { XCTAssertThrowsError(try beside("db", "api")) }
            XCTAssertEqual(State(m), was)

            let (n, _) = model(["api"])
            defer { n.close() }
            n.store?.history = [base.record("db")]
            try withSeams(n) { XCTAssertEqual(try beside("db", "api").result, answer(true)) }
            let all = try XCTUnwrap(n.store?.sessions)
            n.store?.sessions = []
            XCTAssertEqual(names(n.layout), ["api", "db"])
            n.store?.sessions = all
            end(n, "db")
            XCTAssertEqual(names(n.layout), ["api"])
        }
    }

    /// The form open in the pane, its layout being renamed or not on screen: the pane stays, and goes with the next refresh
    /// after that.
    @MainActor
    func testTheCloseWaitsForThePerson() throws {
        let person: [(String, @MainActor (AgentWindowModel, UUID) -> Void, @MainActor (AgentWindowModel, UUID) -> Void)] = [
            ("form", { m, p in m.focusPane(p); m.openNewSession(); XCTAssertTrue(m.newSession != nil) }, { m, _ in m.cancelNewSession() }),
            ("renaming", { m, _ in m.beginLayoutRename(m.layout.id); XCTAssertTrue(m.layoutRenaming != nil) },
             { m, _ in m.endLayoutRename(m.layout.id, nil) }),
            ("another layout", { m, _ in XCTAssertTrue(m.newLayout() == nil) }, { m, home in XCTAssertTrue(m.switchLayout(home) == nil) }),
        ]
        try base.withPaneMenu(true) {
            for (what, begin, over) in person {
                let (m, _) = model(["api", "web"])
                defer { m.close() }
                let home = m.layout.id
                try withSeams(m) { XCTAssertEqual(try beside("db", "api").result, answer(true), what) }
                begin(m, try base.paneID(m, "db"))
                end(m, "db")
                let held = m.layouts?.layouts.first { $0.id == home }
                XCTAssertEqual(held.map(names), ["api", "db", "web"], what)
                over(m, home)
                m.refresh()
                XCTAssertEqual(names(m.layout), ["api", "web"], what)
            }
        }
    }

    /// The keys in api's terminal stay there. A field of the panes holds the close back; a field of the sidebar keeps the
    /// keys through it, also when the ended shell had the focus.
    @MainActor
    func testTheKeysStayWhenAShellsPaneCloses() throws {
        enum Keys: CaseIterable { case terminal, paneField, sidebarField }
        try base.withPaneMenu(true) {
            for keys in Keys.allCases {
                let (m, log) = try windowModel(["api"])
                m.setVisible(true)
                defer { m.close() }
                let (win, host) = base.focusWindow(m)
                defer { win.close() }
                base.endRests(log)
                base.paneFocusSettle(host) { m.terminal.phase == .live && m.terminal.view?.window === win }
                try withSeams(m) { XCTAssertEqual(try beside("db", "api").result, answer(true), "\(keys)") }
                base.endRests(log)
                let holds: NSResponder
                switch keys {
                case .terminal:
                    let api = try XCTUnwrap(m.terminal.view)
                    XCTAssertTrue(m.focusSelection())
                    base.paneFocusSettle(host) { win.firstResponder === api }
                    holds = api
                case .paneField, .sidebarField:
                    if keys == .sidebarField { m.focusPane(try base.paneID(m, "db")) }
                    base.paneFocusDrain(host)
                    m.dropPendingFocus()
                    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
                    if keys == .sidebarField { field.placeholderString = AgentHistoryFilterField.placeholder }
                    host.addSubview(field)
                    XCTAssertTrue(win.makeFirstResponder(field))
                    holds = try XCTUnwrap(win.firstResponder)
                    XCTAssertEqual(m.typesInPaneField, keys == .paneField, "premise")
                }
                XCTAssertTrue(win.firstResponder === holds, "\(keys): premise")
                end(m, "db")
                base.paneFocusDrain(host)
                XCTAssertTrue(win.firstResponder === holds, "\(keys): \(String(describing: win.firstResponder))")
                XCTAssertEqual(names(m.layout), keys == .paneField ? ["api", "db"] : ["api"], "\(keys)")
                if keys == .paneField {
                    XCTAssertTrue(win.makeFirstResponder(nil))
                    m.refresh()
                    XCTAssertEqual(names(m.layout), ["api"], "typed no more")
                }
                XCTAssertFalse(win.isVisible || win.isKeyWindow, "never shown")
            }
        }
    }

    // MARK: - The wire

    /// Over reply(): refused while the switch is off with nothing changed; on, one log line for the pane made and none for
    /// a call that changed nothing; the log's undo closes the pane.
    @MainActor
    func testOverTheWireTheSwitchTheLogAndTheUndo() async throws {
        let saved = (ControlSessions.model, ControlSessions.windowOpen, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        defer {
            (ControlSessions.model, ControlSessions.windowOpen, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = saved
            Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        }
        (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (true, 1)
        let (m, _) = model(["api", "web"], attach: false)
        defer { m.close() }
        ControlSessions.model = { m }
        ControlSessions.windowOpen = { true }
        let n = Notices()
        var reg = ControlRegistry.standard()
        reg.changes = n.changes
        let line = Data(#"{"cmd":"layout.beside","args":{"session":"db","beside":"api"}}"#.utf8), was = State(m)
        Preferences.agentControlEnabled = false
        let off = await reg.reply(to: line)
        XCTAssertEqual(off, .failure("agent control is off in Settings"))
        XCTAssertEqual(State(m), was)
        Preferences.agentControlEnabled = true
        let made = await reg.reply(to: line)
        XCTAssertEqual(made.result, answer(true))
        let again = await reg.reply(to: line)
        XCTAssertEqual(again.result, answer(true), "already shown")
        XCTAssertEqual(n.changes.entries.map(\.summary), ["db beside api"], "one change, one line")
        XCTAssertEqual(n.changes.entries.map(\.command), ["layout.beside"])
        XCTAssertEqual(n.titles, ["db opened beside api"])
        XCTAssertTrue(n.changes.undo(try XCTUnwrap(n.changes.entries.last?.id)))
        XCTAssertEqual(m.layout, was.layout)
    }
}
