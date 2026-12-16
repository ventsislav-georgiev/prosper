import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2125 (item 2): AgentPaneTerminalColumn and AgentUnfocusedPane take the model's values they draw (Inputs, compared by
/// `==`, drawn with .equatable() by AgentPaneArea) instead of observing the whole model, so a session switch or a pane
/// open or close evaluates only the panes whose drawn values changed; every value a pane draws still redraws it (a stale
/// header, focus ring or menu is worse than a slow one). Counted by bodies (AgentPaneArea.bodyProbe), never timed.
/// Offscreen: a never-shown borderless window; every pane terminal on recorders (splitTerminals), no dch.
extension AgentWindowD1Tests {

    /// Runs `body` with the pane body probe recording each evaluated pane; the probe is cleared after.
    @MainActor
    func withPaneBodies(_ body: (_ take: () -> [UUID]) throws -> Void) rethrows {
        var seen: [UUID] = []
        AgentPaneArea.bodyProbe = { seen.append($0) }
        defer { AgentPaneArea.bodyProbe = nil }
        try body { defer { seen = [] }; return seen }
    }

    func paneRowID(_ n: String) -> AgentSidebar.RowID { .live(AgentSessionKey(dir: "/tmp/dch-test", name: n)) }

    /// The real pane area over `targets` (gate on), hosted at the wide area in a never-shown window.
    @MainActor
    func paneBodyRig(_ targets: [PaneTarget?], sessions: [String] = ["api", "web", "docs", "ops"])
        -> (AgentIslandStore, AgentWindowModel, NSWindow, () -> Void) {
        let st = store(sessions.enumerated().map { session($1, .idle, ago: Double($0 + 1) * 10) })
        let m = windowModel(st)
        _ = splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.adopt(paneLayout(targets))
        m.setVisible(true)
        let (win, host) = AXTreeSupport.hosted(AgentPaneArea(model: m, scrolls: false), AgentWindowD1Tests.wideArea.size)
        let spin: () -> Void = {
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        spin()
        return (st, m, win, spin)
    }

    /// The counting row: on api | web | (empty), a session switch evaluates only the panes whose focus or session changed
    /// (at base every pane observed the model and re-ran on every publish), a bare publish none, and a split and a close
    /// no surviving pane but the ones whose focus moved.
    @MainActor
    func testPaneSwitchAndOpenCloseEvaluateOnlyChangedPanes() {
        paneSwitchRow(strayAt: nil)
    }

    /// #2602: CI's failure made on purpose: a theme store publish (what a theme select's late asset Task sends) in the first
    /// attempt's first switch redraws all three panes, the empty one too, and that attempt is dropped; the second keeps the rule.
    @MainActor
    func testPaneSwitchRowRedoesTheAttemptAStrayThemePublishReached() {
        let (kept, stray, all) = paneSwitchRow(strayAt: 1)
        XCTAssertEqual(kept, 2, "the attempt the stray publish reached is redone")
        XCTAssertEqual(all.count, 3)
        XCTAssertEqual(stray, all, "the stray publish redraws every pane (CI's failure)")
    }

    /// The counting row's body (#2602: a fresh rig per attempt; an attempt a theme store publish reached is redone,
    /// quietAttempt; the body counts are checked for the kept attempt only, the model's own answers in every attempt).
    /// `strayAt`: the attempt whose first switch also gets a theme store publish (nil: none). Returns the attempt kept, the
    /// panes the stray step drew and the stray attempt's panes.
    @MainActor
    @discardableResult
    func paneSwitchRow(strayAt: Int?) -> (kept: Int, stray: Set<UUID>, all: Set<UUID>) {
        var stray = Set<UUID>(), all = Set<UUID>(), kept = 0
        withPaneMenu(true) {
            kept = quietAttempt { attempt in
                let (_, m, win, spin) = paneBodyRig([paneTarget("api"), paneTarget("web"), nil])
                defer { win.contentView = nil; win.close(); m.close() }
                let ids = m.layout.order
                XCTAssertEqual(ids.count, 3, "three panes")
                guard ids.count == 3, let empty = ids.last else { return [] }
                var checks: [() -> Void] = []
                let tag = "attempt \(attempt)"
                withPaneBodies { take in
                    var prev = m.layout.focused
                    for (i, n) in ["web", "api", "web"].enumerated() {
                        m.select(paneRowID(n))
                        let strayHere = attempt == strayAt && i == 0
                        if strayHere { ThemeStore.shared.objectWillChange.send() }
                        spin()
                        let now = m.layout.focused, p = prev, drawn = Set(take())
                        if strayHere { (stray, all) = (drawn, Set(ids)) }
                        XCTAssertNotEqual(now, prev, "a shown session focuses its pane: \(n)")
                        checks.append { XCTAssertEqual(drawn, [p, now], "only the old and the new focus redraw: \(n) (\(tag))") }
                        prev = now
                    }
                    m.select(paneRowID("docs"))   // an unshown session goes into the focused pane
                    spin()
                    let docs = Set(take()), p = prev
                    checks.append { XCTAssertEqual(docs, [p], "only the focused pane redraws for a new session in it (\(tag))") }
                    m.objectWillChange.send()   // a bare publish: nothing drawn changed
                    spin()
                    let bare = take()
                    checks.append { XCTAssertEqual(bare, [], "a bare publish evaluates no pane body (\(tag))") }
                    XCTAssertTrue(m.layout.order.contains(empty), "the empty pane is still there")

                    let before = m.layout.focused, survivors = Set(m.layout.order)
                    XCTAssertTrue(m.perform(.split(.columns)), "split, not refused")
                    spin()
                    let split = Set(take()).intersection(survivors), splitFocus = m.layout.focused
                    XCTAssertEqual(m.layout.order.count, 4)
                    checks.append {
                        XCTAssertTrue(split.isSubset(of: [before, splitFocus]), "a split redraws no other survivor: \(split) (\(tag))")
                        XCTAssertTrue(split.contains(before), "the pane that lost the focus redraws (probe live) (\(tag))")
                    }

                    let closing = m.layout.focused, left = Set(m.layout.order).subtracting([closing])
                    XCTAssertTrue(m.perform(.closePane), "close the new pane")
                    spin()
                    let closed = Set(take()).intersection(left), closeFocus = m.layout.focused
                    checks.append {
                        XCTAssertTrue(closed.isSubset(of: [closeFocus]), "a close redraws only the pane that took the focus: \(closed) (\(tag))")
                    }
                }
                XCTAssertFalse(win.isVisible, "never shown")
                return checks
            }
        }
        return (kept, stray, all)
    }

    /// Every drawn value still redraws its pane through the equalities: the session's state in an unfocused pane, the
    /// rename field on the focused one, a zoom and an unzoom (the header goes full and back), and the UI size (the
    /// panes' own liveTheme, which `==` does not see).
    @MainActor
    func testEveryDrawnPaneValueStillRedrawsItsPane() {
        withRethemeStore {
            withPaneMenu(true) {
                let (st, m, win, spin) = paneBodyRig([paneTarget("api"), paneTarget("web"), nil])
                defer { win.contentView = nil; win.close(); m.close() }
                let ids = m.layout.order
                guard ids.count == 3, let api = ids.first else { return XCTFail("three panes") }
                let web = ids[ids.index(after: ids.startIndex)], empty = ids.last ?? api
                withPaneBodies { take in
                    XCTAssertEqual(m.layout.focused, api)
                    st.sessions = st.sessions.map { $0.key.name == "web" ? session("web", .working, ago: 20) : $0 }
                    spin()
                    XCTAssertTrue(take().contains(web), "a state change redraws the unfocused pane that shows it")

                    m.openRenameField(AgentRenameEdit(key: AgentSessionKey(dir: "/tmp/dch-test", name: "api"), text: "a"))
                    spin()
                    XCTAssertTrue(take().contains(api), "the rename field redraws the focused pane")
                    // Rename chosen again on the open field (ask(.rename) puts in a new edit): the swap item is gone
                    // already, so only the rename input moves.
                    m.openRenameField(AgentRenameEdit(key: AgentSessionKey(dir: "/tmp/dch-test", name: "api"), text: "b"))
                    spin()
                    XCTAssertTrue(take().contains(api), "a new edit on the open rename field redraws the focused pane")

                    XCTAssertTrue(m.perform(.zoom), "zoom")
                    spin()
                    XCTAssertTrue(take().contains(api), "zoomed: the focused pane redraws (its header goes full)")
                    XCTAssertTrue(m.perform(.zoom), "unzoom")
                    spin()
                    XCTAssertTrue(take().contains(api), "unzoomed: it redraws again")

                    ThemeStore.shared.setScale(0.85)
                    spin()
                    XCTAssertTrue(Set(take()).isSuperset(of: [api, web, empty]), "the UI size redraws every pane")
                }
                XCTAssertFalse(win.isVisible, "never shown")
            }
        }
    }

    /// The equalities themselves: a pane built twice from the same model compares equal (so it can be skipped); a model
    /// change it draws compares unequal; and each input changed alone compares unequal.
    @MainActor
    func testEveryPaneViewInputBreaksEquality() {
        withPaneMenu(true) {
            let st = store([session("api", .idle, ago: 30), session("web", .idle, ago: 20)])
            let m = windowModel(st)
            defer { m.close() }
            _ = splitTerminals(m)
            m.paneArea = AgentWindowD1Tests.wideArea
            m.adopt(paneLayout([paneTarget("api"), paneTarget("web"), nil]))
            m.setVisible(true)
            let ids = m.layout.order
            guard ids.count == 3, let api = ids.first, let empty = ids.last else { return XCTFail("three panes") }
            let web = ids[ids.index(after: ids.startIndex)]
            @MainActor func col(_ id: UUID) -> AgentPaneTerminalColumn? {
                let f = id == m.layout.focused
                guard let r = m.runtimes[id], let s = AgentPaneTerminalColumn.shown(m, r, focused: f) else { return nil }
                return AgentPaneTerminalColumn(model: m, runtime: r, transcript: r.transcript, shown: s, focused: f,
                                               scrolls: false, compact: true)
            }
            @MainActor func unf(_ id: UUID) -> AgentUnfocusedPane? {
                guard let r = m.runtimes[id] else { return nil }
                return AgentUnfocusedPane(model: m, runtime: r, transcript: r.transcript, interaction: m.interaction, scrolls: false)
            }
            guard let w0 = col(web), let a0 = col(api), let e0 = unf(empty) else { return XCTFail("the three pane views") }
            XCTAssertTrue(col(web) == w0 && col(api) == a0 && unf(empty) == e0, "built twice from one model: equal")

            m.focusPane(web)
            XCTAssertFalse(col(web) == w0, "the focus flag (and its X-ray item, pane count) breaks the new focus")
            XCTAssertFalse(col(api) == a0, "and the old one")
            m.focusPane(empty)
            XCTAssertFalse(unf(empty) == e0, "the empty pane's focus (its key pane count) breaks it")
            m.focusPane(api)
            guard let w1 = col(web) else { return XCTFail("web") }
            st.sessions = st.sessions.map { $0.key.name == "web" ? session("web", .working, ago: 20) : $0 }
            XCTAssertFalse(col(web) == w1, "the session's state breaks its pane")
            guard let a1 = col(api) else { return XCTFail("api") }
            m.openRenameField(AgentRenameEdit(key: AgentSessionKey(dir: "/tmp/dch-test", name: "api"), text: "a"))
            XCTAssertFalse(col(api) == a1, "the rename field breaks the focused pane")
            // The first edit also drops the pane's Swap Session item (menu); a second edit on the same key moves rename alone.
            guard let a2 = col(api)?.inputs else { return XCTFail("api") }
            m.openRenameField(AgentRenameEdit(key: AgentSessionKey(dir: "/tmp/dch-test", name: "api"), text: "b"))
            guard var a3 = col(api)?.inputs else { return XCTFail("api") }
            XCTAssertNotEqual(a3, a2, "a new edit on the open rename field breaks the focused pane")
            a3.rename = a2.rename
            XCTAssertEqual(a3, a2, "and only through its rename input")

            guard let c = col(web)?.inputs, let u = unf(empty)?.inputs, let row = m.rows.first else { return XCTFail("inputs") }
            XCTAssertEqual(c, c)
            let other = ObjectIdentifier(st)
            let target = XrayTarget(name: "elsewhere", dir: nil)
            let colChanges: [(String, (inout AgentPaneTerminalColumn.Inputs) -> Void)] = [
                ("shown", { $0.shown = .remote(row, AgentSidebar.Remote(host: "h", name: "n", alias: "", stale: false, cwd: nil)) }),
                ("focused", { $0.focused.toggle() }), ("scrolls", { $0.scrolls.toggle() }), ("compact", { $0.compact.toggle() }),
                ("objects", { $0.objects.append(other) }), ("menu", { $0.menu.append(.divider) }),
                ("keyPanes", { $0.keyPanes = 99 }), ("drag", { $0.drag = "elsewhere" }), ("kept", { $0.kept.toggle() }),
                ("connect", { $0.connect.toggle() }), ("xray", { $0.xray = target }), ("notice", { $0.notice = "refused" }),
                ("rename", { $0.rename = other }),
                ("unsent", { $0.unsent = AgentWindowModel.UnsentFirst(key: AgentSessionKey(dir: "/tmp/dch-test", name: "x"), text: "t") }),
                ("store", { $0.store.toggle() }),
            ]
            for (name, change) in colChanges {
                var x = c
                change(&x)
                XCTAssertNotEqual(x, c, "column input \(name) breaks equality")
            }
            let unfChanges: [(String, (inout AgentUnfocusedPane.Inputs) -> Void)] = [
                ("scrolls", { $0.scrolls.toggle() }), ("objects", { $0.objects.append(other) }), ("live", { $0.live = row }),
                ("remote", { $0.remote = AgentSidebar.Remote(host: "h", name: "n", alias: "", stale: false, cwd: nil) }),
                ("remoteRow", { $0.remoteRow = row }), ("history", { $0.history = row }), ("menu", { $0.menu.append(.divider) }),
                ("keyPanes", { $0.keyPanes = 99 }), ("drag", { $0.drag = "elsewhere" }), ("kept", { $0.kept = other }),
                ("connect", { $0.connect.toggle() }), ("xray", { $0.xray = target }), ("many", { $0.many.toggle() }),
                ("gate", { $0.gate = .refused("no") }), ("loading", { $0.loading.toggle() }),   // #2142
            ]
            for (name, change) in unfChanges {
                var x = u
                change(&x)
                XCTAssertNotEqual(x, u, "unfocused input \(name) breaks equality")
            }
        }
    }
}
