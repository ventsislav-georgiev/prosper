import AppKit
import ProsperControl
import ProsperTerminal
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2848: a session's browser pane in the Agent Sessions window's layouts: saved, opened, closed and shown, no page in it.
/// Every row runs on the window model's own seams (AgentWindowD1Tests' fakes): no dch, fake terminal clients, windows never
/// shown or made key, no event posted; layouts save to a private in-memory suite.
final class AgentWebPaneTests: XCTestCase {
    let base = AgentWindowD1Tests()

    private func web(_ name: String) -> PaneTarget { .web(dir: "/tmp/dch-test", name: name) }

    /// Each pane's session name; a browser pane's with a star, an empty pane "-".
    private func names(_ l: PaneLayout) -> [String] {
        l.panes.map {
            switch $0.target {
            case let .session(_, n)?: n
            case let .web(_, n)?: n + "*"
            default: "-"
            }
        }
    }

    @MainActor
    private func webPane(_ m: AgentWindowModel, _ name: String = "api") throws -> UUID {
        try XCTUnwrap(m.layout.panes.first { $0.target == web(name) }?.id)
    }

    /// A visible model (the flag only, no window) on a private suite, `shown` side by side with the first focused; the
    /// sessions are `shown` and `more`. Its clients are attached.
    @MainActor
    private func model(_ shown: [String], more: [String] = ["db"], area: CGRect = AgentWindowD1Tests.wideArea)
        -> (m: AgentWindowModel, log: AgentWindowD1Tests.SplitTerminalLog) {
        let st = base.store((shown + more).map { base.session($0, .idle) })
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 46, 1])   // the form's gate (never run)
        let m = base.windowModel(st, layouts: base.layoutSuite())
        let log = base.splitTerminals(m)
        m.paneArea = area
        m.adopt(base.paneLayout(shown.map(base.paneTarget)))
        m.setVisible(true)
        base.endRests(log)
        return (m, log)
    }

    /// The browser pane of `name`, opened; the call's own handle.
    @MainActor @discardableResult
    private func open(_ m: AgentWindowModel, _ name: String = "api") throws -> AgentWindowModel.BesidePane {
        try XCTUnwrap(try m.openWebPane(of: base.paneKey(name)).get())
    }

    /// Every session webPaneGone was called with.
    @MainActor private final class Gone {
        var keys: [String] = []
        init(_ m: AgentWindowModel) { m.webPaneGone = { [weak self] in self?.keys.append($0.name) } }
    }

    /// What an open or a refusal must not move.
    private struct State: Equatable {
        let layout: PaneLayout, recent: [UUID], parked: PaneLayout?, saved: PaneLayoutStore?, writes: Int
        let selection: AgentSidebar.RowID?, keyFocus: PaneKeys.KeyFocus, refusal: PaneRefusal?
        @MainActor init(_ m: AgentWindowModel) {
            layout = m.layout; recent = m.layout.recent; parked = m.parked; saved = m.layouts; writes = m.layoutWrites
            selection = m.selection; keyFocus = m.keyFocus; refusal = m.paneRefusal
        }
    }

    // MARK: - Saved

    /// The pane as a Prosper from before #2848 reads it (Pane.init(from:) then: these keys and no other).
    private struct OldPane: Decodable {
        struct Local: Decodable { var dir: String; var name: String }
        struct Record: Decodable { var dir: String; var id: String }
        struct Remote: Decodable { var host: String; var name: String }
        enum Key: String, CodingKey { case pane, session, history, remote }
        let id: UUID
        let empty: Bool
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            id = try c.decode(UUID.self, forKey: .pane)
            empty = (try? c.decode(Local.self, forKey: .session)) == nil && (try? c.decode(Record.self, forKey: .history)) == nil
                && (try? c.decode(Remote.self, forKey: .remote)) == nil
        }
    }

    /// Its own key with the folder and the name only; read back the same; an empty pane to an older Prosper.
    func testSavedUnderItsOwnKeyAndEmptyToAnOlderProsper() throws {
        let pane = Pane(id: UUID(), target: web("api")), data = try JSONEncoder().encode(pane)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["pane", "web"])
        XCTAssertEqual(json["web"] as? [String: String], ["dir": "/tmp/dch-test", "name": "api"])
        XCTAssertEqual(try JSONDecoder().decode(Pane.self, from: data), pane)
        let old = try JSONDecoder().decode(OldPane.self, from: data)
        XCTAssertEqual(old.id, pane.id)
        XCTAssertTrue(old.empty, "an older Prosper shows an empty pane")
        let session = try JSONEncoder().encode(Pane(id: UUID(), target: base.paneTarget("api")))
        XCTAssertFalse(try JSONDecoder().decode(OldPane.self, from: session).empty, "control: it reads a session")
    }

    /// The saved layouts with a browser pane: the blob's version and every other field as without one, no repair.
    func testTheLayoutsBlobKeepsItsVersion() throws {
        func top(_ d: Data) throws -> NSDictionary {
            var j = try XCTUnwrap(try JSONSerialization.jsonObject(with: d) as? [String: Any])
            j["layouts"] = nil
            return j as NSDictionary
        }
        let l = base.paneLayout([base.paneTarget("api"), web("api")])
        let plain = PaneLayout(id: l.id, name: nil, tree: base.paneLayout([base.paneTarget("api")]).tree, focused: l.focused, zoomed: nil)
        let data = try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode()
        XCTAssertEqual(try top(data), try top(PaneLayoutStore(layouts: [plain], active: l.id, mru: [l.id]).encode()))
        let back = PaneLayoutStore.decode(data)
        XCTAssertEqual(back.store.activeLayout, l)
        XCTAssertTrue(back.repairs.isEmpty)
        XCTAssertFalse(back.needsBackup)
        XCTAssertEqual(back.store.webOwners, [base.paneKey("api")])
    }

    /// The next start: the pane is there, for its session, whether that one still runs or not.
    @MainActor
    func testThePaneIsThereAfterARestart() throws {
        try base.withPaneMenu(true) {
            let l = base.paneLayout([base.paneTarget("api"), web("api"), web("old")]), d = base.layoutSuite()
            d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
            let m = base.windowModel(base.store([base.session("api", .idle)]), layouts: d)
            _ = base.splitTerminals(m)
            let gone = Gone(m)
            m.setVisible(true)
            defer { m.close() }
            XCTAssertEqual(names(m.layout), ["api", "api*", "old*"])
            for (n, title) in [("api", "api browser"), ("old", "old browser")] {
                let p = try webPane(m, n)
                guard case let .web(k)? = m.runtimes[p]?.content else { return XCTFail("\(n): not a browser pane") }
                XCTAssertEqual(k, base.paneKey(n))
                XCTAssertEqual(AgentPaneArea(model: m, scrolls: false).title(p), title)
            }
            XCTAssertEqual(gone.keys, [])
        }
    }

    // MARK: - One per session

    /// The session and its browser pane are two in one layout; a second browser pane of the session is not made, and one in
    /// a saved blob is emptied.
    func testASessionAndItsBrowserPaneAreTwo() throws {
        let api = base.paneTarget("api")
        XCTAssertNotEqual(api.identity, web("api").identity)
        XCTAssertEqual(api.identity, PaneTarget.history(dir: "/tmp/dch-test", id: "api", seen: nil).identity, "control: these are one")
        let l = base.paneLayout([api, web("api")])
        XCTAssertEqual(l.pane(showing: api), l.panes.first?.id)
        XCTAssertEqual(l.pane(showing: web("api")), l.panes.last?.id)
        XCTAssertNil(AgentWindowModel.rowID(web("api")), "no sidebar row stands for it")
        let two = base.paneLayout([web("api"), api, web("api")])
        let back = PaneLayoutStore.decode(try PaneLayoutStore(layouts: [two], active: two.id, mru: [two.id]).encode()).store
        XCTAssertEqual(back.activeLayout?.panes.filter { $0.target == web("api") }.count, 1)
        XCTAssertEqual(back.activeLayout?.panes.filter { $0.target == api }.count, 1)
    }

    /// Four clients is the cap (11.3): a browser pane counts for none.
    @MainActor
    func testItTakesNoTerminalClientsPlace() throws {
        try base.withPaneMenu(true) {
            let (m, log) = model(["a", "b", "c", "d"], area: AgentWindowD1Tests.tallArea)
            defer { m.close() }
            try open(m, "a")
            m.focusPane(try webPane(m, "a"))
            base.endRests(log)
            XCTAssertEqual(m.connectPanes, [])
            XCTAssertEqual(log.spawned.sorted(), ["a", "b", "c", "d"], "each attached once")
            for n in ["a", "b", "c", "d"] { XCTAssertEqual(try base.runtime(m, n).terminal?.key?.name, n) }
        }
    }

    // MARK: - Open

    /// From a layout and from the single-pane view: right after its session, saved, nothing else moved and no client made;
    /// asked again it is there already. The undo is the state before.
    @MainActor
    func testOpensBesideItsSessionAndUndoTakesItBack() throws {
        for single in [false, true] {
            try base.withPaneMenu(true) {
                let (m, log) = model(["api", "web"])
                defer { m.close() }
                m.focusPane(try base.paneID(m, "web"))
                m.focusPane(try base.paneID(m, "api"))
                if single { m.select(.live(base.paneKey("db"))) }
                base.endRests(log)
                XCTAssertEqual(m.parked != nil, single)
                m.keyFocus = .sidebar
                let name = single ? "db" : "api", was = State(m), spawned = log.spawned, terminal = m.terminal
                let b = try open(m, name)
                base.endRests(log)
                XCTAssertEqual(names(m.layout), single ? ["db", "db*"] : ["api", "api*", "web"])
                XCTAssertEqual(try webPane(m, name), b.pane)
                XCTAssertTrue(m.parked == nil, "a layout")
                XCTAssertEqual(m.layouts?.activeLayout, m.layout, "saved")
                XCTAssertEqual(m.layout.focused, was.layout.focused)
                XCTAssertEqual(m.selection, was.selection)
                XCTAssertEqual(m.keyFocus, was.keyFocus)
                XCTAssertEqual(log.spawned, spawned, "no client")
                XCTAssertTrue(m.terminal === terminal)
                let now = State(m)
                XCTAssertTrue(try m.openWebPane(of: base.paneKey(name)).get() == nil, "there already")
                XCTAssertEqual(State(m), now)
                XCTAssertFalse(m.closeBeside(b, showing: base.paneKey(name)), "not the session's own pane")
                XCTAssertFalse(m.closeBeside(b, webOf: base.paneKey("web")), "nor another session's")
                XCTAssertEqual(State(m), now)
                XCTAssertTrue(m.closeBeside(b, webOf: base.paneKey(name)))
                XCTAssertEqual(m.layout, was.layout)
                XCTAssertEqual(m.parked, was.parked)
                XCTAssertEqual(m.layouts, was.saved)
                XCTAssertEqual(m.selection, was.selection)
                XCTAssertEqual(log.spawned, spawned)
                XCTAssertTrue(m.terminal === terminal)
            }
        }
    }

    /// openBeside's refusals, each with nothing changed, the notice line included.
    @MainActor
    func testEveryRefusalChangesNothing() throws {
        func expect(_ why: AgentWindowModel.BesideRefusal, _ m: AgentWindowModel, _ name: String = "api", line: UInt = #line) {
            let was = State(m)
            switch m.openWebPane(of: base.paneKey(name)) {
            case let .failure(r): XCTAssertEqual(r, why, line: line)
            case .success: XCTFail("\(why): opened", line: line)
            }
            XCTAssertEqual(State(m), was, why.rawValue, line: line)
        }
        let small = CGRect(x: 0, y: 0, width: 400, height: 300)
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            defer { m.close() }
            expect(.besideNotShown, m, "db")
            m.openNewSession()
            XCTAssertTrue(m.newSession != nil, "the form is open")
            expect(.formOpen, m)
            m.cancelNewSession()
            XCTAssertTrue(m.perform(.zoom))
            expect(.zoomed, m)
            XCTAssertTrue(m.perform(.zoom))
            AgentPaneLayout.splitsEnabled = false
            expect(.splitsOff, m)
            AgentPaneLayout.splitsEnabled = true
            m.paneArea = small
            expect(.noRoom, m)
            m.paneArea = AgentWindowD1Tests.wideArea
            try open(m)
            m.paneArea = small
            expect(.noRoom, m)   // in the layout, not drawn
        }
        base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            defer { m.close() }
            let first = m.layout.id
            for _ in 0..<PaneLayoutStore.maxLayouts { m.newLayout() }
            XCTAssertEqual(m.layouts?.layouts.count, PaneLayoutStore.maxLayouts)
            XCTAssertTrue(m.switchLayout(first) == nil)
            m.select(.live(base.paneKey("db")))
            XCTAssertTrue(m.parked != nil, "the single-pane view")
            expect(.layoutCap, m, "db")
        }
        base.withPaneMenu(true) {
            let (m, _) = model(["a1", "a2", "a3", "a4", "a5", "a6"])
            expect(.paneCap, m, "a1")
            m.close()
            expect(.windowClosed, m, "a1")
        }
    }

    // MARK: - The keys

    /// The keys in api's terminal stay there while its browser pane opens and closes, and its client is the same one. The
    /// browser pane focused: no terminal has them, and it has none to give them to.
    @MainActor
    func testTheKeysStayInTheTerminalThroughOpenAndClose() throws {
        try base.withPaneMenu(true) {
            let l = base.paneLayout([base.paneTarget("api"), base.paneTarget("web")]), d = base.layoutSuite()
            d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
            let m = base.windowModel(base.store(["api", "web"].map { base.session($0, .idle) }), layouts: d)
            let log = base.splitTerminals(m)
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
            for undo in [true, false] {
                let b = try open(m)
                base.paneFocusDrain(host)
                XCTAssertTrue(win.firstResponder === api, "open")
                XCTAssertTrue(undo ? m.closeBeside(b, webOf: base.paneKey("api")) : m.closeWebPane(of: base.paneKey("api")))
                base.paneFocusDrain(host)
                XCTAssertTrue(win.firstResponder === api, "closed")
                XCTAssertEqual(names(m.layout), ["api", "web"])
            }
            try open(m)
            m.focusPane(try webPane(m))
            base.paneFocusDrain(host)
            XCTAssertFalse(win.firstResponder is AgentTerminalHostView, "no terminal has the keys")
            XCTAssertFalse(m.focusSelection())
            XCTAssertEqual(log.spawned.filter { $0 == "api" }.count, 1, "never attached again")
            XCTAssertFalse(win.isVisible, "never shown")
            XCTAssertFalse(win.isKeyWindow, "never key")
        }
    }

    /// A focus api's terminal still waits to take is dropped when the browser pane is focused: it never lands later.
    @MainActor
    func testAPendingFocusIsDroppedWhenTheBrowserPaneIsFocused() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            defer { m.close() }
            try open(m)
            let api = try XCTUnwrap(try base.runtime(m, "api").terminal)
            XCTAssertTrue(m.focusSelection())
            XCTAssertTrue(api.focusPending, "premise: no view yet")
            m.focusPane(try webPane(m))
            XCTAssertFalse(api.focusPending)
        }
    }

    /// Focused, it is no session: no row, no record, nothing for the card keys to start.
    @MainActor
    func testFocusedItIsNoSession() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            defer { m.close() }
            try open(m)
            m.focusPane(try webPane(m))
            XCTAssertNil(m.selection)
            XCTAssertTrue(m.selectedRow == nil)
            for verb in [AgentWindowVerb.resume, .resumeNoMessage] {
                XCTAssertFalse(m.runEmptyPaneKey(verb))
                XCTAssertFalse(m.runShownRecordPill(verb))
            }
            XCTAssertTrue(m.newSession == nil, "no form")
            XCTAssertTrue(m.shellLoading == nil, "no shell")
            XCTAssertEqual(names(m.layout), ["api", "api*", "web"])
        }
    }

    // MARK: - The pages' end

    /// Every way the pane goes calls webPaneGone once, for its session.
    @MainActor
    func testEveryWayItGoesIsToldOnce() throws {
        let api = base.paneKey("api"), db = base.paneKey("db")
        let ways: [(String, @MainActor (AgentWindowModel, AgentWindowModel.BesidePane) throws -> Void)] = [
            ("Close Pane", { m, b in m.closePane(b.pane) }),
            ("the last page", { m, _ in XCTAssertTrue(m.closeWebPane(of: api)) }),
            ("the last page, zoomed", { m, b in
                m.focusPane(b.pane)
                XCTAssertTrue(m.perform(.zoom))
                XCTAssertTrue(m.closeWebPane(of: api))
                XCTAssertTrue(m.layout.zoomed == nil)
            }),
            ("undo", { m, b in XCTAssertTrue(m.closeBeside(b, webOf: api)) }),
            ("another session in it", { m, b in m.choose(.live(db), into: b.pane) }),
            ("the shown layout deleted", { m, _ in
                let id = m.layout.id
                XCTAssertTrue(m.newLayout() == nil)
                XCTAssertTrue(m.switchLayout(id) == nil)
                XCTAssertTrue(m.deleteLayout(id) == nil)
            }),
            ("the shown layout deleted, the pane zoomed", { m, b in
                let id = m.layout.id
                XCTAssertTrue(m.newLayout() == nil)
                XCTAssertTrue(m.switchLayout(id) == nil)
                m.focusPane(b.pane)
                XCTAssertTrue(m.perform(.zoom))
                XCTAssertTrue(m.deleteLayout(id) == nil)
            }),
            ("another layout deleted", { m, _ in
                let id = m.layout.id
                XCTAssertTrue(m.newLayout() == nil)
                XCTAssertTrue(m.deleteLayout(id) == nil)
            }),
            ("the last page, in another layout", { m, _ in
                XCTAssertTrue(m.newLayout() == nil)
                XCTAssertTrue(m.closeWebPane(of: api))
            }),
            ("the last page, under the single-pane view", { m, _ in
                m.select(.live(db))
                XCTAssertTrue(m.parked != nil, "the single-pane view")
                XCTAssertTrue(m.closeWebPane(of: api))
                XCTAssertEqual(m.parked.map(self.names), ["api", "web"])
                XCTAssertEqual(self.names(m.layout), ["db"])
            }),
        ]
        for (what, go) in ways {
            try base.withPaneMenu(true) {
                let (m, _) = model(["api", "web"])
                defer { m.close() }
                let gone = Gone(m), b = try open(m)
                XCTAssertEqual(gone.keys, [], what)
                try go(m, b)
                XCTAssertEqual(gone.keys, ["api"], what)
                XCTAssertEqual(m.layouts?.webOwners, [], what)
                XCTAssertFalse(m.closeWebPane(of: api), "\(what): gone already")
                XCTAssertEqual(gone.keys, ["api"], what)
            }
        }
    }

    /// The pane stays through these, so the pages do.
    @MainActor
    func testNothingElseEndsThePages() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            let gone = Gone(m), st = try XCTUnwrap(m.store), b = try open(m), id = m.layout.id
            let steps: [(String, () throws -> Void)] = [
                ("focus", { m.focusPane(b.pane) }),
                ("zoom", { XCTAssertTrue(m.perform(.zoom)) }),
                ("unzoom", { XCTAssertTrue(m.perform(.zoom)) }),
                ("another layout", { XCTAssertTrue(m.newLayout() == nil) }),
                ("back", { XCTAssertTrue(m.switchLayout(id) == nil) }),
                ("the single-pane view", { m.select(.live(self.base.paneKey("db"))) }),
                ("back from it", { m.select(.live(self.base.paneKey("web"))) }),
                ("swapped", { XCTAssertTrue(m.move(b.pane, into: try self.base.paneID(m, "web"), zone: .centre)) }),
                ("hidden", { m.setVisible(false) }),
                ("shown", { m.setVisible(true) }),
                ("its session ended", { st.sessions = st.sessions.filter { $0.name != "api" } }),
                ("the island off", { m.focusPane(try self.webPane(m)); m.bind(nil) }),
                ("the island on", { m.bind(st) }),
                ("the window closed", { m.close() }),
            ]
            for (what, step) in steps {
                try step()
                XCTAssertEqual(gone.keys, [], what)
                XCTAssertEqual(m.layouts?.webOwners, [base.paneKey("api")], what)
            }
            XCTAssertTrue(names(m.layout).contains("api*"))
            XCTAssertFalse(m.closeWebPane(of: base.paneKey("api")), "the window is closed: a late call changes nothing")
            XCTAssertEqual(gone.keys, [])
        }
    }

    /// In two layouts: the pages stay while one of them has the pane. The last page closes both panes, told once.
    @MainActor
    func testThePaneInTwoLayouts() throws {
        for lastPage in [false, true] {
            try base.withPaneMenu(true) {
                let (m, _) = model(["api", "web"])
                defer { m.close() }
                try open(m)
                let gone = Gone(m), first = m.layout.id
                XCTAssertTrue(m.duplicateLayout(first) == nil)
                let second = m.layout.id
                XCTAssertNotEqual(first, second)
                if lastPage {
                    XCTAssertTrue(m.closeWebPane(of: base.paneKey("api")))
                    XCTAssertEqual(m.layouts?.layouts.map(names).filter { $0.count > 1 }, [["api", "web"], ["api", "web"]])
                    XCTAssertEqual(names(m.layout), ["api", "web"])
                } else {
                    XCTAssertTrue(m.deleteLayout(first) == nil)
                    XCTAssertEqual(gone.keys, [], "the other layout has it")
                    XCTAssertTrue(m.newLayout() == nil)
                    XCTAssertTrue(m.deleteLayout(second) == nil)
                }
                XCTAssertEqual(gone.keys, ["api"])
            }
        }
    }

    /// Two sessions' browser panes in one deleted layout: each told once.
    @MainActor
    func testEachSessionIsTold() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            defer { m.close() }
            try open(m)
            try open(m, "web")
            let gone = Gone(m), id = m.layout.id
            XCTAssertTrue(m.newLayout() == nil)
            XCTAssertTrue(m.deleteLayout(id) == nil)
            XCTAssertEqual(gone.keys.sorted(), ["api", "web"])
        }
    }

    /// The owner that closes the pane again from the call changes nothing, wherever the pane was.
    @MainActor
    func testClosingItAgainFromTheCallDoesNothing() throws {
        for elsewhere in [false, true] {
            try base.withPaneMenu(true) {
                let (m, _) = model(["api", "web"])
                defer { m.close() }
                let b = try open(m), id = m.layout.id
                var calls = 0, again = 0
                m.webPaneGone = { [weak m] k in
                    calls += 1
                    if m?.closeWebPane(of: k) == true { again += 1 }
                }
                XCTAssertTrue(m.newLayout() == nil)
                let count = try XCTUnwrap(m.layouts?.layouts.count)
                if elsewhere { XCTAssertTrue(m.deleteLayout(id) == nil) } else {
                    XCTAssertTrue(m.switchLayout(id) == nil)
                    m.closePane(b.pane)
                    XCTAssertEqual(names(m.layout), ["api", "web"])
                }
                XCTAssertEqual(calls, 1)
                XCTAssertEqual(again, 0)
                XCTAssertEqual(m.layouts?.layouts.count, elsewhere ? count - 1 : count)
                XCTAssertEqual(m.layouts?.activeLayout, m.layout)
            }
        }
    }

    /// The last page gone moves the focus only when the pane had it. No pane, or the New session form open in it: false,
    /// nothing changed.
    @MainActor
    func testTheLastPageMovesNoFocusUnlessThePaneHadIt() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            defer { m.close() }
            let api = base.paneKey("api"), none = State(m)
            XCTAssertFalse(m.closeWebPane(of: api), "no pane")
            XCTAssertEqual(State(m), none)
            try open(m)
            m.focusPane(try base.paneID(m, "web"))
            XCTAssertTrue(m.closeWebPane(of: api))
            XCTAssertEqual(m.layout.focused, try base.paneID(m, "web"))
            XCTAssertEqual(m.selection, .live(base.paneKey("web")))
            try open(m)
            XCTAssertTrue(m.perform(.zoom))
            XCTAssertTrue(m.closeWebPane(of: api))
            XCTAssertEqual(m.layout.zoomed, try base.paneID(m, "web"), "a zoom on another pane stays")
            XCTAssertTrue(m.perform(.zoom))
            try open(m)
            m.focusPane(try webPane(m))
            m.openNewSession()
            XCTAssertTrue(m.newSession != nil, "the form is open")
            let form = State(m)
            XCTAssertFalse(m.closeWebPane(of: api), "the form is in it")
            XCTAssertEqual(State(m), form)
            m.cancelNewSession()
            XCTAssertTrue(m.closeWebPane(of: api))
            XCTAssertNotNil(m.selection, "a session's pane has the focus")
            XCTAssertEqual(names(m.layout), ["api", "web"])
        }
    }

    /// The island off emptied the focused browser pane in memory only; its last page goes then: it does not come back.
    @MainActor
    func testTheLastPageWhileTheIslandIsOff() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api", "web"])
            defer { m.close() }
            let st = try XCTUnwrap(m.store), b = try open(m), gone = Gone(m)
            m.focusPane(b.pane)
            m.bind(nil)
            XCTAssertTrue(m.closeWebPane(of: base.paneKey("api")))
            XCTAssertEqual(gone.keys, ["api"])
            m.bind(st)
            XCTAssertEqual(m.layouts?.webOwners, [])
            XCTAssertFalse(names(m.layout).contains("api*"))
            XCTAssertEqual(gone.keys, ["api"])
        }
    }

    // MARK: - One pane left

    /// Close Pane on the session beside it: the browser pane alone keeps its layout. Close Pane on the browser pane beside
    /// its session: the layout goes and the session is shown on its own, as with any two panes.
    @MainActor
    func testOnePaneLeft() throws {
        for closeSession in [true, false] {
            try base.withPaneMenu(true) {
                let (m, _) = model(["api"])
                defer { m.close() }
                let id = m.layout.id, b = try open(m), gone = Gone(m)
                XCTAssertTrue(m.newLayout() == nil)
                XCTAssertTrue(m.switchLayout(id) == nil)
                let count = try XCTUnwrap(m.layouts?.layouts.count)
                m.closePane(closeSession ? try base.paneID(m, "api") : b.pane)
                XCTAssertEqual(m.layouts?.layouts.contains { $0.id == id }, closeSession)
                XCTAssertEqual(m.layouts?.layouts.count, closeSession ? count : count - 1)
                XCTAssertEqual(names(m.layout), closeSession ? ["api*"] : ["api"])
                XCTAssertEqual(gone.keys, closeSession ? [] : ["api"])
                guard closeSession else { return XCTAssertEqual(m.selection, .live(base.paneKey("api"))) }
                XCTAssertEqual(m.layouts?.activeLayout, m.layout, "saved")
                XCTAssertTrue(m.closeWebPane(of: base.paneKey("api")))
                XCTAssertEqual(names(m.layout), ["-"], "an only pane goes empty")
                XCTAssertEqual(gone.keys, ["api"])
            }
        }
    }

    /// The last page gone beside its session alone: the session is shown on its own in the pane it is in, its client kept.
    @MainActor
    func testTheLastPageBesideItsSessionKeepsItsClient() throws {
        try base.withPaneMenu(true) {
            let (m, log) = model(["api"])
            defer { m.close() }
            let id = m.layout.id, pane = m.layout.focused
            try open(m)
            XCTAssertTrue(m.newLayout() == nil)
            XCTAssertTrue(m.switchLayout(id) == nil)
            base.endRests(log)
            let spawned = log.spawned, live = m.terminal
            XCTAssertTrue(m.closeWebPane(of: base.paneKey("api")))
            base.endRests(log)
            XCTAssertEqual(m.layouts?.layouts.contains { $0.id == id }, false, "no layout of one session")
            XCTAssertEqual(names(m.layout), ["api"])
            XCTAssertEqual(m.layout.focused, pane)
            XCTAssertTrue(m.parked != nil, "the single-pane view")
            XCTAssertTrue(m.terminal === live)
            XCTAssertEqual(log.spawned, spawned, "not attached again")
        }
    }

    // MARK: - Names and moves

    /// A rename (the session's alias) shows in the pane's title and the layout's own name; ended, its name stays. ctl
    /// layouts.list counts the pane and has that name.
    @MainActor
    func testItsTitleFollowsItsSession() throws {
        try base.withPaneMenu(true) {
            let (m, _) = model(["api"])
            let was = ControlSessions.model
            ControlSessions.model = { m }
            defer { ControlSessions.model = was; m.close() }
            let p = try open(m).pane, st = try XCTUnwrap(m.store)
            @MainActor func check(_ title: String, line: UInt = #line) throws {
                XCTAssertEqual(AgentPaneArea(model: m, scrolls: false).title(p), title, line: line)
                let row = try XCTUnwrap(m.layoutRows?.first { $0.active }, line: line)
                XCTAssertTrue(row.name.contains(title), row.name, line: line)
                guard case .object(let o) = try ControlLayouts.list(), case .array(let a)? = o["layouts"],
                      case .object(let r)? = a.first(where: { if case .object(let r) = $0 { r["active"] == .bool(true) } else { false } })
                else { return XCTFail("no list", line: line) }
                XCTAssertEqual(r["name"], .string(row.name), line: line)
                XCTAssertEqual(r["panes"], .number(2), line: line)
                XCTAssertTrue(m.layout.panes.contains { $0.id == p && $0.target == web("api") }, line: line)
            }
            try check("api browser")
            st.sessions = [base.session("api", .idle, alias: "Docs")]
            try check("Docs browser")
            st.sessions = []
            try check("api browser")
        }
    }

    /// Dragged by its header: onto a session it swaps, onto an edge it moves there, onto an empty pane it fills it. Alone it
    /// does not drag; onto itself nothing.
    @MainActor
    func testItIsDraggedAsAnyPane() throws {
        try base.withPaneMenu(true) {
            let rows: [(String, PaneDropZone, [String])] = [
                ("web", .centre, ["api", "web", "api*"]), ("web", .edge(.right), ["api", "web", "api*"]), ("-", .centre, ["api", "web", "api*"]),
            ]
            for (onto, zone, want) in rows {
                let (m, _) = model(["api", "web"])
                defer { m.close() }
                let p = try open(m).pane, gone = Gone(m)
                if onto == "-" {
                    m.adopt(try m.layout.split(try base.paneID(m, "web"), side: .right, target: nil, moving: nil, minimum: m.paneMinimum,
                                               in: AgentWindowD1Tests.wideArea).get())
                }
                let to = try XCTUnwrap(m.layout.panes.first { $0.target == (onto == "-" ? nil : base.paneTarget(onto)) }?.id)
                let token = try XCTUnwrap(m.paneDragToken(p), "it drags")
                XCTAssertTrue(m.dropChanges(token, into: to, zone: zone), "\(onto) \(zone)")
                XCTAssertFalse(m.dropChanges(token, into: p, zone: .centre), "onto itself")
                XCTAssertTrue(m.move(p, into: to, zone: zone))
                XCTAssertEqual(names(m.layout), want, "\(onto) \(zone)")
                XCTAssertEqual(m.webOwner(m.layout.focused), base.paneKey("api"), "it has the focus where it landed")
                XCTAssertEqual(gone.keys, [])
            }
            let l = base.paneLayout([web("api")])
            let m = base.windowModel(base.store([base.session("api", .idle)]), layouts: base.layoutSuite())
            defer { m.close() }
            m.adopt(l)
            XCTAssertNil(m.paneDragToken(l.focused), "alone")
        }
    }

    // MARK: - The view

    /// Focused or not it is drawn as the browser pane, with the header every pane among several has.
    @MainActor
    func testItIsDrawnFocusedOrNot() throws {
        XCTAssertEqual(AgentWebPane.emptyTitle, "No pages open")
        XCTAssertEqual(AgentWebPane.emptyDetail, "Pages Claude opens in this session show up here.")
        try base.withPaneMenu(true) {
            for focused in [false, true] {
                let (m, _) = model(["api"])
                defer { m.close() }
                let p = try open(m).pane
                if focused { m.focusPane(p) }
                var seen: [String: [UUID: CGRect]] = [:]
                AgentPaneArea.probe = { seen[$0, default: [:]][$1] = $2 }
                defer { AgentPaneArea.probe = nil }
                let (win, host) = base.focusWindow(m)
                defer { win.close() }
                base.settle(host)
                XCTAssertEqual(seen["web"].map { Array($0.keys) }, [p], "focused \(focused)")
                XCTAssertTrue(seen["header"]?[p] != nil, "focused \(focused)")
                let pane = try XCTUnwrap(seen["pane"]?[p]), drawn = try XCTUnwrap(seen["web"]?[p])
                XCTAssertTrue(pane.insetBy(dx: -1, dy: -1).contains(drawn), "\(drawn) in \(pane)")
                XCTAssertFalse(win.isVisible, "never shown")
            }
        }
    }
}
