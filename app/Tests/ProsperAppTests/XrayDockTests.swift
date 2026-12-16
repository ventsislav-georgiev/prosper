import Combine
import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #2055 (phase A): the X-ray drawer docks beside the terminal, which makes room (the default; overlay is a setting), the
/// terminal resizes once per drag, a session newly shown can open with its drawer, and each session keeps its drawer's
/// state. Offscreen only: never-shown windows, the fake dch gate and runner, the drag through the width model's pure seam
/// (no event built or posted), the settings in the XCTest scratch defaults, put back after.
extension XrayRemoteChipTests {
    /// Runs `body` with XrayPanels.docked at `docked` and the drawer width model between drags, both put back.
    func withDocked(_ docked: Bool, _ body: () async throws -> Void) async rethrows {
        let restore = Self.dockSaved()
        defer { restore() }
        XrayPanels.shared.docked = docked
        try await body()
    }

    /// XrayPanels.docked and the drawer width model as they are now; the closure puts them back (#2068: sync rows too).
    static func dockSaved() -> @MainActor () -> Void {
        let (saved, points) = (XrayPanels.shared.docked, XrayDrawerWidth.shared.points)
        let key = Preferences.defaults.object(forKey: "xrayDrawerWidth")
        return {
            XrayPanels.shared.docked = saved
            let w = XrayDrawerWidth.shared, s = ThemeRuntime.scale
            w.reset()   // back to the standard, then a drag by the difference (the model's own seam) to the saved width
            if points != XrayDrawerWidth.standard { w.dragged(by: (XrayDrawerWidth.standard - points) * s, offered: 1e6); w.ended() }
            Preferences.defaults.set(key, forKey: "xrayDrawerWidth")
        }
    }

    /// The remote branch of AgentDetailView (AgentsWindow.swift, the mount site under AgentRemoteHeader) at 800 x 500 with
    /// the drawer open; `each` sees every terminal probe frame; returns the host once both are laid out.
    func dockHost(_ win: AgentsNSWindow, _ m: AgentWindowModel, terminal each: @escaping (CGRect) -> Void,
                  xray: @escaping (CGRect) -> Void) -> NSView {
        AgentPaneArea.probe = { k, _, r in
            if k == "terminal" { each(r) } else if k == "xray" { xray(r) }
        }
        let host = NSHostingView(rootView: AgentDetailView(model: m, transcript: m.transcript, scrolls: false)
            .environment(\.agentPaneID, m.layout.focused).coordinateSpace(.named(agentPaneAreaSpace)).frame(width: 800, height: 500))
        host.frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        win.contentView = host
        return host
    }

    /// Red at 00fefbad (AgentsWindow.swift:2644, the drawer an `.overlay` over the terminal: the terminal keeps 800 wide
    /// under it). Docked: the terminal is the pane's width less the drawer's and ends where the drawer starts; overlay
    /// (the setting off): the terminal keeps the whole width under the drawer, as before. Mutant dock-forced-overlay.
    func testXrayDockTerminalMakesRoomAndOverlayKeepsTheFullWidth() async throws {
        defer { AgentPaneArea.probe = nil }
        for docked in [true, false] {
            try await withDocked(docked) {
                try await withSeams([1, 78, 0], FakeRun()) {
                    try await window { win, m in
                        final class Seen { var term: CGRect?; var drawer: CGRect? }
                        let seen = Seen()
                        let host = dockHost(win, m, terminal: { seen.term = $0 }, xray: { seen.drawer = $0 })
                        defer { AgentPaneArea.probe = nil; win.contentView = nil }
                        Self.layOut(host, until: { seen.term != nil })
                        XCTAssertTrue(win.toggleXray(), "the drawer opens")
                        Self.layOut(host, until: { seen.drawer != nil && (docked ? (seen.term?.width ?? 800) < 799 : true) })
                        let t = try XCTUnwrap(seen.term), d = try XCTUnwrap(seen.drawer, "the drawer is drawn")
                        let want = XrayDrawerWidth.width(stored: XrayDrawerWidth.shared.settled, offered: 800)
                        XCTAssertEqual(d.width, want, accuracy: 1, "the drawer's width")
                        if docked {
                            XCTAssertEqual(t.width, 800 - d.width, accuracy: 1, "docked: the terminal makes room")
                            XCTAssertLessThanOrEqual(t.maxX, d.minX + 1, "docked: no overlap")
                        } else {
                            XCTAssertEqual(t.width, 800, accuracy: 1, "overlay: the terminal keeps the full width")
                            XCTAssertGreaterThan(t.maxX, d.minX + 1, "overlay: the drawer is over it")
                        }
                    }
                }
            }
        }
    }

    /// Red with the room made for the live width (mutant dock-resize-per-tick: XrayDrawerWidth.settled returns `points`):
    /// ten drag ticks on the drawer's edge, docked, move the terminal's frame zero times; the drag's end moves it once, to
    /// the new room.
    func testXrayDockDragResizesTheTerminalOnceAtItsEnd() async throws {
        defer { AgentPaneArea.probe = nil }
        try await withDocked(true) {
            try await withSeams([1, 78, 0], FakeRun()) {
                try await window { win, m in
                    final class Seen { var widths: [CGFloat] = []; var drawer: CGRect? }
                    let seen = Seen()
                    let host = dockHost(win, m, terminal: { r in
                        if seen.widths.last.map({ abs($0 - r.width) > 0.5 }) ?? true { seen.widths.append(r.width) }
                    }, xray: { seen.drawer = $0 })
                    defer { AgentPaneArea.probe = nil; win.contentView = nil }
                    XrayDrawerWidth.shared.reset()   // the standard 480 (withDocked puts the width back)
                    XCTAssertTrue(win.toggleXray())
                    Self.layOut(host, until: { seen.drawer != nil && (seen.widths.last ?? 800) < 799 })
                    let before = seen.widths.count, start = try XCTUnwrap(seen.drawer).width
                    for i in 1...10 {
                        XrayDrawerWidth.shared.dragged(by: CGFloat(4 * i), offered: 800)   // narrower by 4 pt a tick (480 is 60% of 800: the widest)
                        Self.pump(host)
                    }
                    XCTAssertLessThan(seen.drawer?.width ?? 1000, start - 20, "control: the drawer previews the drag")
                    XCTAssertEqual(seen.widths.count, before, "no terminal resize during the drag: \(seen.widths)")
                    XrayDrawerWidth.shared.ended()
                    let end = XrayDrawerWidth.width(stored: XrayDrawerWidth.shared.points, offered: 800)
                    Self.layOut(host, until: { abs((seen.widths.last ?? 0) - (800 - end)) < 1 })
                    XCTAssertEqual(seen.widths.count, before + 1, "one resize at the drag's end: \(seen.widths)")
                    XCTAssertEqual(seen.widths.last ?? 0, 800 - end, accuracy: 1, "to the new room")
                }
            }
        }
    }

    /// Red at 46e5c1ab (XrayPanel.swift:1149, `start` not @Published): ended() only cleared `start`, so `settled` moved
    /// (the drag's start width to the new points) with no objectWillChange and a docked terminal never re-read it.
    /// Mutant dock-end-not-published.
    func testXrayDockDragEndPublishesTheSettledWidth() async throws {
        try await withDocked(true) {
            let w = XrayDrawerWidth()
            w.reset()   // the standard 480 whatever the scratch defaults hold, so the drag below moves it (withDocked puts the key back)
            var sent = 0
            let sub = w.objectWillChange.sink { sent += 1 }
            defer { sub.cancel() }
            w.dragged(by: 0, offered: 1000)
            let from = w.settled
            for i in 1...3 { w.dragged(by: CGFloat(20 * i), offered: 1000) }
            XCTAssertEqual(w.settled, from, "control: settled holds the start width during the drag")
            let before = sent
            w.ended()
            XCTAssertGreaterThan(sent, before, "ended() publishes: settled changes with it")
            XCTAssertEqual(w.settled, w.points, "settled is the new points once the drag is over")
            XCTAssertNotEqual(w.settled, from, "the width did change")
            w.dragged(by: 40, offered: 1000)   // a drag in flight, then a reset: start clears before points moves
            w.reset()
            XCTAssertEqual(w.settled, XrayDrawerWidth.standard, "reset() leaves settled at the new points")
            XCTAssertFalse(w.dragging, "reset() ends the drag")
        }
    }

    /// Three layout passes with the run loop turned between them; synchronous, as RunLoop.run is unavailable in an async test.
    static func pump(_ host: NSView) {
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// The pure room: docked and open, the drawn width; closed or overlay, none (XrayDrawerWidth.width's bounds).
    func testXrayDockInsetIsTheDrawnWidthOnlyWhenDockedAndOpen() {
        XCTAssertEqual(XrayDock.inset(open: true, docked: true, settled: 480, offered: 1200, scale: 1), 480)
        XCTAssertEqual(XrayDock.inset(open: true, docked: true, settled: 480, offered: 600, scale: 1), 360, "at most 60% of the pane")
        XCTAssertEqual(XrayDock.inset(open: true, docked: true, settled: 480, offered: 400, scale: 1), 240,
                       "a narrow pane: the drawer's 300 minimum is wider, the terminal keeps 40%")
        XCTAssertEqual(XrayDock.inset(open: false, docked: true, settled: 480, offered: 1200, scale: 1), 0, "closed: no room")
        XCTAssertEqual(XrayDock.inset(open: true, docked: false, settled: 480, offered: 1200, scale: 1), 0, "overlay: no room")
    }
}

extension AgentWindowD1Tests {
    /// One pane on an offscreen AgentsNSWindow (never shown) holding "api", "web" and the shell "sh", the X-ray seams on
    /// fakes; the window's drawer state starts at `drawerOpen` and is put back after (xrayButtonSeams).
    @MainActor
    func xrayDockWindow(drawerOpen: Bool, _ body: (AgentWindowModel, AgentsNSWindow, AgentSession, AgentSession) throws -> Void) throws {
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        try xrayButtonSeams([1, 78, 0]) { _ in
            XrayPanels.shared.drawerOpen = drawerOpen
            let api = session("api", .idle, agent: "claude"), web = session("web", .idle, agent: "claude")
            let m = windowModel(store([api, web, session("sh", .idle, agent: "")]))
            m.setVisible(true)
            defer { m.close() }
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
    }

    /// #2263 (operator: "when i open it, for it to stay open while switching sessions, and when i close it, for it to stay
    /// closed"): one state for the window. Opened on api, web opens too; closed by its own X on web, api stays closed;
    /// opened by the key on web, api opens. The shell "sh" shows none and flips nothing: the next session takes the state.
    /// Mutant 2263-per-session (xrayShown reads a per-session value again) fails the "web too" line.
    @MainActor
    func testXrayDockTheDrawerStateIsOneForTheWindow() throws {
        try xrayDockWindow(drawerOpen: false) { m, win, api, web in
            let panels = XrayPanels.shared, pane = m.layout.focused
            let sh = AgentSessionKey(dir: api.key.dir, name: "sh")
            m.select(.live(api.key))
            win.xrayShown()
            XCTAssertTrue(panels.open[pane] == nil, "control: closed")
            XCTAssertTrue(win.toggleXray())
            XCTAssertEqual(panels.open[pane]?.target.name, "api")
            m.select(.live(web.key))
            win.xrayShown()
            XCTAssertEqual(panels.open[pane]?.target.name, "web", "opened on api: web too")
            m.select(.live(sh))
            win.xrayShown()
            XCTAssertTrue(panels.open[pane] == nil, "a shell shows no drawer")
            XCTAssertTrue(panels.drawerOpen, "the shell flipped nothing")
            m.select(.live(api.key))
            win.xrayShown()
            XCTAssertEqual(panels.open[pane]?.target.name, "api", "back from the shell: open")
            m.select(.live(web.key))
            win.xrayShown()
            panels.open[pane]?.close()   // the panel's own X, on web
            m.select(.live(api.key))
            win.xrayShown()
            XCTAssertTrue(panels.open[pane] == nil, "closed on web: api stays closed")
            m.select(.live(sh))
            win.xrayShown()
            m.select(.live(web.key))
            win.xrayShown()
            XCTAssertTrue(panels.open[pane] == nil, "web, through the shell: still closed")
            XCTAssertTrue(win.toggleXray(), "the key opens it on web")
            m.select(.live(api.key))
            win.xrayShown()
            XCTAssertEqual(panels.open[pane]?.target.name, "api", "opened on web: api too")
        }
    }

    /// #2263 (review r1): a focus move is a switch too. Open: focus leaves the shell pane (no drawer there) for the agent
    /// pane and the drawer opens on it. Closed: the same moves open nothing. Through the model (makeWindow's wiring).
    /// Mutant 2263-focus-no-fallback (followXray's fallback dropped) fails the "opens there" line.
    @MainActor
    func testXrayDockAFocusMoveFromAPaneWithNoDrawerTakesTheWindowState() throws {
        for on in [true, false] {
            try xrayButtonSeams([1, 78, 0]) { _ in
                try shellPaneSplit { m, win, api, web in
                    let panels = XrayPanels.shared
                    panels.drawerOpen = on
                    m.xrayShownChanged = { [weak win] in win?.followXray($0, $1) }   // #2092: makeWindow's wiring
                    m.focusPane(web)
                    XCTAssertTrue(panels.open.isEmpty, "the shell pane shows none, state \(on)")
                    XCTAssertEqual(panels.drawerOpen, on, "the shell flipped nothing")
                    m.focusPane(api)
                    XCTAssertEqual(panels.open[api]?.target.name, on ? "api" : nil, "focus on the agent pane: opens there iff open (\(on))")
                    XCTAssertTrue(panels.open[web] == nil)
                }
            }
        }
    }

    /// The state decides every session shown, never seen ones too (#2144: the default is open, XrayRememberedTests).
    @MainActor
    func testXrayDockAShownSessionTakesTheWindowState() throws {
        for on in [true, false] {
            try xrayDockWindow(drawerOpen: on) { m, win, api, web in
                let panels = XrayPanels.shared, pane = m.layout.focused
                for s in [web, api] {
                    m.select(.live(s.key))
                    win.xrayShown()
                    XCTAssertEqual(panels.open[pane]?.target.name, on ? s.key.name : nil, "\(s.key.name), state \(on)")
                }
                XCTAssertTrue(panels.docked, "control: docked by default")
            }
        }
    }

    /// #2068: the terminal on fakes (no dch, no screen) and AgentPaneArea hosted in the never-shown `win` at `size`, over a
    /// window-move view, so a point no view of the area takes is told apart (AppKit's hitTest, no event).
    @MainActor
    func xrayDockArea(_ m: AgentWindowModel, _ win: AgentsNSWindow, _ size: CGSize) -> NSView {
        m.terminal.request = { AgentTerminalSpawn.local($0, cols: $1, rows: $2, dch: "/opt/example/bin/dch", env: [:]) }
        m.terminal.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        m.terminal.makeScreen = { AgentTerminalTests.FakeScreen($0) }
        m.terminal.after = { _, _ in }
        let host = NSHostingView(rootView: ZStack { AgentWindowDragArea(); AgentPaneArea(model: m, scrolls: false) }
            .frame(width: size.width, height: size.height))
        win.setContentSize(size)
        host.frame = CGRect(origin: .zero, size: size)
        win.contentView = host
        return host
    }

    /// #2068 (supervisor gap, QA R2055a): the area's onChange sees only later changes, so the session focused when the
    /// window first shows kept a closed drawer whatever the window's drawer state (#2263). #2366: the model tells that
    /// first session through xrayShownChanged (red with makeWindow's wiring of it gone, mutant dock-first-not-applied).
    /// The model's first selection lands at setVisible(true) on a window AgentsWindow.makeWindow built (never shown).
    @MainActor
    func testXrayDockTheSessionTheWindowOpensOnTakesItsDrawerState() throws {
        // #2263: the window's drawer state, open or closed
        for open in [true, false] {
            try xrayButtonSeams([1, 78, 0]) { _ in
                let api = session("api", .idle, agent: "claude"), why = "drawer state \(open)"
                XrayPanels.shared.drawerOpen = open
                let m = windowModel(store([api]))
                defer { m.close() }
                m.terminal.spawn = { _, _ in AgentTerminalTests.FakeChild() }
                m.terminal.makeScreen = { AgentTerminalTests.FakeScreen($0) }
                let win = AgentsWindow.makeWindow(m, autosave: nil)
                defer { win.close() }
                win.cards = FakeCardPresenter()
                XrayPanels.model = { [weak m] _ in m }
                XrayPanels.window = { [weak win] _ in win }
                XCTAssertTrue(XrayPanels.shared.open.isEmpty, "control: nothing open before the window shows")
                m.setVisible(true)
                if m.selection == nil { m.select(.live(api.key)) }   // the first fill's pick, else the person's: either lands first
                XCTAssertEqual(m.selection, .live(api.key), "control: the window shows api")
                XCTAssertEqual(XrayPanels.shared.open[m.layout.focused]?.target.name, open ? "api" : nil, why)
                XCTAssertFalse(win.isVisible, "never shown")
            }
        }
    }

    /// #2068 round 2 (QA R2068a n1): the first window after launch shows its session before warm's probe lands (probed nil,
    /// the gate closed): toggleXray refused, and the first session's tell is spent. Red without publish's post (mutant
    /// dock-gate-open-not-applied, XrayPanel.swift publish): the drawer, open for the window (#2263), stays closed once the
    /// gate opens. Controls: a nil or below-gate publish opens nothing; a later publish (each window open probes again)
    /// leaves the drawer the person closed closed.
    @MainActor
    func testXrayDockTheGateOpeningLateAppliesTheOpeningSessionsDrawerState() throws {
        let saved = XrayPanels.probed
        defer { XrayPanels.probed = saved }
        try xrayButtonSeams([1, 78, 0]) { _ in
            XrayPanels.dch = { if case .ok(let path) = XrayTabs.gate(XrayPanels.probed) { path } else { nil } }   // the product's
            XrayPanels.probed = nil
            let api = session("api", .idle, agent: "claude")
            XrayPanels.shared.drawerOpen = true
            let m = windowModel(store([api]))
            defer { m.close() }
            m.terminal.spawn = { _, _ in AgentTerminalTests.FakeChild() }
            m.terminal.makeScreen = { AgentTerminalTests.FakeScreen($0) }
            let win = AgentsWindow.makeWindow(m, autosave: nil)
            defer { win.close() }
            win.cards = FakeCardPresenter()
            XrayPanels.model = { [weak m] _ in m }
            XrayPanels.window = { [weak win] _ in win }
            m.setVisible(true)
            if m.selection == nil { m.select(.live(api.key)) }
            XCTAssertEqual(m.selection, .live(api.key), "control: the window shows api")
            XCTAssertTrue(XrayPanels.shared.open.isEmpty, "control: the gate closed, the drawer refused")
            XrayPanels.publish(nil)
            XrayPanels.publish(DchCommand.Binary(path: "/fake/dch", version: [1, 77, 0]))
            XCTAssertTrue(XrayPanels.shared.open.isEmpty, "no binary, then one below the gate: still closed")
            XrayPanels.publish(DchCommand.Binary(path: "/fake/dch", version: [1, 78, 0]))   // what warm's Task does
            XCTAssertEqual(XrayPanels.shared.open[m.layout.focused]?.target.name, "api", "the gate opened: api's drawer opens")
            XCTAssertTrue(win.toggleXray(), "the person closes it")
            XCTAssertTrue(XrayPanels.shared.open.isEmpty, "control: closed")
            XrayPanels.publish(DchCommand.Binary(path: "/fake/dch", version: [1, 78, 0]))   // the next window open's probe
            XCTAssertTrue(XrayPanels.shared.open.isEmpty, "a later publish leaves the drawer the person closed")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// #2068 n1 (QA R2055a): two columns ("api" focused, "web"), the drawer docked open on api, AgentPaneArea hosted. 1400
    /// wide (the standard 480 drawer): both panes are drawn and end where the room starts. 700 wide: the area left holds
    /// one column, yet compact is the 700-wide window's (two columns fit), so the window's one drawer is drawn in the room.
    /// Either way the drawer fills the room and a click there lands on it, not through to the window-move view. Red with
    /// the compact size read without the room (mutant dock-compact-no-room, AgentsWindow.swift:3003): at 700 the pane is
    /// not compact, draws a drawer inside itself, and the room is empty.
    @MainActor
    func testXrayDockSplitLayoutPanesEndAtTheRoomAndTheDrawerTakesTheClicks() throws {
        let restore = XrayRemoteChipTests.dockSaved()
        defer { restore(); AgentPaneArea.probe = nil }
        XrayPanels.shared.docked = true
        XrayDrawerWidth.shared.reset()   // the standard 480 (restore puts the width back)
        try xrayButtonSeams([1, 78, 0]) { _ in try xrayButtonSplit { m, win, api, _ in
            for width in [1400, 700] as [CGFloat] {
                final class Seen { var panes: [UUID: CGRect] = [:]; var drawer: CGRect? }
                let seen = Seen(), size = CGSize(width: width, height: 600)
                AgentPaneArea.probe = { k, p, r in if k == "pane" { seen.panes[p] = r } else if k == "xray" { seen.drawer = r } }
                defer { AgentPaneArea.probe = nil; win.contentView = nil }
                XCTAssertTrue(AgentPaneArea.compact(m, size), "control: two columns fit \(width)")
                if XrayPanels.shared.open[api] == nil { XCTAssertTrue(win.toggleXray(), "the drawer opens on api") }
                let room = XrayDock.inset(open: true, docked: true, settled: XrayDrawerWidth.shared.settled, offered: width)
                let host = xrayDockArea(m, win, size)
                XrayRemoteChipTests.layOut(host, until: { !seen.panes.isEmpty && abs((seen.drawer?.maxX ?? 0) - width) < 1 })
                let d = try XCTUnwrap(seen.drawer, "\(width): the drawer is drawn")
                XCTAssertEqual(d.minX, width - room, accuracy: 1, "\(width): the drawer starts where the room does")
                XCTAssertEqual(d.maxX, width, accuracy: 1, "\(width): and fills it to the window's edge")
                // the panes drawn now: a pane hidden once the room took its width keeps its last (first-pass) probe in `seen`
                let drawn = AgentPaneArea.drawn(m, in: CGRect(x: 0, y: 0, width: width - room, height: 600)).keys
                let ends = drawn.compactMap { seen.panes[$0]?.maxX }
                XCTAssertEqual(ends.count, width == 1400 ? 2 : 1, "\(width): both columns drawn at 1400, the focused one at 700")
                XCTAssertLessThanOrEqual(ends.max() ?? .infinity, width - room + 1, "\(width): the panes end at the room: \(ends)")
                let p = CGPoint(x: width - room / 2, y: 300), v = host.hitTest(host.superview.map { host.convert(p, to: $0) } ?? p)
                XCTAssertTrue(v != nil && !(v is AgentWindowDragView), "\(width): a click in the room: \(String(describing: v))")
            }
        } }
    }

    /// #2458: two columns, the window's one drawer docked left, then at the bottom. Left: the drawer at the area's leading
    /// edge, the room's width, the panes start where it ends; the bottom: the area's full width under the panes, 1/3 of its
    /// height, the panes end where it starts. The model's room follows (paneAreaFrame takes it off). r2: the probe's rects
    /// are in agentPaneAreaSpace, which moves with the site's offset, so the left placement is also read in the window:
    /// each probe's hidden anchor view (AgentProbeReport) sits at its content's frame in the host, and a click in the room
    /// lands in the drawer. Mutant 2458-left-offset (the site not offset by the leading room) fails "left, window: ...".
    /// #2472 (QA q1338 n1): and right, the trailing room: a click in the drawer is in no pane.
    @MainActor
    func testXrayDockSplitLayoutLeftAndBottomPlacements() throws {
        let restore = XrayRemoteChipTests.dockSaved(), placed = XrayPlacementTests.saved()
        defer { placed(); restore(); AgentPaneArea.probe = nil }
        XrayPanels.shared.docked = true
        XrayDrawerWidth.shared.reset()
        XraySplit.bottom.reset()
        try xrayButtonSeams([1, 78, 0]) { _ in try xrayButtonSplit { m, win, api, _ in
            final class Seen { var panes: [UUID: CGRect] = [:]; var drawer: CGRect? }
            let seen = Seen(), size = CGSize(width: 1400, height: 600)
            AgentPaneArea.probe = { k, p, r in if k == "pane" { seen.panes[p] = r } else if k == "xray" { seen.drawer = r } }
            defer { AgentPaneArea.probe = nil; win.contentView = nil }
            XCTAssertTrue(AgentPaneArea.compact(m, size), "control: two columns fit")
            if XrayPanels.shared.open[api] == nil { XCTAssertTrue(win.toggleXray(), "the drawer opens on api") }
            XrayPanels.shared.placement = .left
            let room = XrayDock.inset(open: true, docked: true, settled: XrayDrawerWidth.shared.settled, offered: size.width)
            let host = xrayDockArea(m, win, size)
            let lead = { seen.panes.values.map(\.minX).min() ?? -1 }, trail = { seen.panes.values.map(\.maxX).max() ?? -1 }
            XrayRemoteChipTests.layOut(host, until: { abs((seen.drawer?.maxX ?? -9) - lead()) < 1 && seen.panes.count == 2 })
            let l = try XCTUnwrap(seen.drawer, "left: the drawer is drawn")
            XCTAssertEqual(l.width, room, accuracy: 1, "left: the drawer's width")
            XCTAssertEqual(l.height, size.height, accuracy: 1, "left, docked: the full height")
            XCTAssertEqual(l.maxX, lead(), accuracy: 1, "left: the panes start where the drawer ends")
            XCTAssertEqual(trail() - l.minX, size.width, accuracy: 1, "left: drawer and panes fill the area")
            XCTAssertEqual(m.xrayRoom, XrayRoom(edge: .leading, length: room), "the model's room")
            // r2: where the drawer and the panes land in the window (the host is the area, at the window's origin)
            var anchors: [CGRect] = []
            func walk(_ v: NSView) {
                if v is AgentProbeOwner.Anchor { anchors.append(v.convert(v.bounds, to: host)) }
                v.subviews.forEach(walk)
            }
            walk(host)
            let at = { (r: CGRect) in anchors.filter { abs($0.width - r.width) < 0.5 && abs($0.height - r.height) < 0.5 } }
            let wd = try XCTUnwrap(at(l).first, "left, window: the drawer's anchor (\(anchors))")
            let wp = anchors.filter { a in seen.panes.values.contains { at($0).contains(a) } }
            print("#2458 r2 left, window: drawer \(wd), panes \(wp), room \(room)")
            XCTAssertEqual(wd.minX, 0, accuracy: 1, "left, window: the drawer at the area's leading edge")
            XCTAssertEqual(wd.width, room, accuracy: 1, "left, window: the drawer's width")
            XCTAssertEqual(Set(wp.map(\.minX)).count, 2, "left, window: both panes' columns")   // a pane holds two anchors of its size
            XCTAssertEqual(wp.map(\.minX).min() ?? -1, wd.maxX, accuracy: 1, "left, window: the panes start at the drawer's end")
            XCTAssertLessThanOrEqual(wp.map(\.maxX).max() ?? .infinity, size.width + 1, "left, window: nothing beyond the area's trailing edge")
            XCTAssertEqual(wp.map(\.maxX).max() ?? -1, size.width, accuracy: 1, "left, window: the panes reach the trailing edge")
            let p = CGPoint(x: room / 2, y: 300), v = host.hitTest(host.superview.map { host.convert(p, to: $0) } ?? p)
            XCTAssertTrue(v != nil && !(v is AgentWindowDragView), "left, window: a click in the room is the drawer's: \(String(describing: v))")
            XrayPanels.shared.placement = .bottom
            let h = XraySplit.height(XraySplit.bottom.settled, in: size.height)
            let low = { seen.panes.values.map(\.maxY).max() ?? -1 }
            XrayRemoteChipTests.layOut(host, until: { (seen.drawer?.width ?? 0) > size.width - 1 && abs((seen.drawer?.minY ?? 0) - low()) < 1 })
            let b = try XCTUnwrap(seen.drawer, "bottom: the drawer is drawn")
            XCTAssertEqual(b.width, size.width, accuracy: 1, "bottom: the area's full width")
            XCTAssertEqual(b.height, h, accuracy: 1, "bottom: 1/3 of the area")
            XCTAssertEqual(b.minY, low(), accuracy: 1, "bottom: the panes end where the drawer starts")
            XCTAssertEqual(b.maxY - (seen.panes.values.map(\.minY).min() ?? 0), size.height, accuracy: 1, "bottom: the full height")
            XCTAssertEqual(trail() - lead(), size.width, accuracy: 1, "bottom: the panes take the full width")
            XCTAssertEqual(m.xrayRoom, XrayRoom(edge: .bottom, length: h), "the model's room")
            let with = try XCTUnwrap(m.paneAreaFrame(in: size))
            m.xrayRoom = XrayRoom()
            let without = try XCTUnwrap(m.paneAreaFrame(in: size))
            m.xrayRoom = XrayRoom(edge: .bottom, length: h)
            XCTAssertEqual(with.height, without.height - h, accuracy: 0.5, "a click in the drawer is in no pane")
            XCTAssertEqual(with.width, without.width, accuracy: 0.5)
            // #2472 (QA q1338 n1): docked right, the room is on the trailing edge: a click in the drawer is in no pane
            XrayPanels.shared.placement = .right
            XrayRemoteChipTests.layOut(host, until: { m.xrayRoom.edge == .trailing && abs((seen.drawer?.minX ?? 0) - trail()) < 1 })
            XCTAssertEqual(m.xrayRoom, XrayRoom(edge: .trailing, length: room), "right: the model's room")
            let rightWith = try XCTUnwrap(m.paneAreaFrame(in: size))
            m.xrayRoom = XrayRoom()
            let rightWithout = try XCTUnwrap(m.paneAreaFrame(in: size))
            m.xrayRoom = XrayRoom(edge: .trailing, length: room)
            XCTAssertEqual(rightWith.minX, rightWithout.minX, accuracy: 0.5, "right: the panes keep their leading edge")
            XCTAssertEqual(rightWith.width, rightWithout.width - room, accuracy: 0.5, "right: less the drawer's width")
            XCTAssertEqual(rightWith.height, rightWithout.height, accuracy: 0.5)
            let inDrawer = CGPoint(x: rightWithout.maxX - room / 2, y: rightWithout.midY)
            XCTAssertTrue(rightWithout.contains(inDrawer) && !rightWith.contains(inDrawer), "right: a click in the drawer is in no pane")
            XCTAssertFalse(m.mouseDown(at: inDrawer, in: size), "right: the click rule leaves it to the drawer")
        } }
    }

    /// #2068 n2 (QA R2055a): the session changed THROUGH THE MODEL (the sidebar's pick), never a direct xrayShown call: the
    /// window's followXray (#2092: told by the model, wired here as makeWindow wires it) applies the window's state (#2263).
    /// Red with followXray's `else { xrayShown() }` gone (mutant dock-onchange-unwired): api's panel stays open over web.
    @MainActor
    func testXrayDockASessionChangeThroughTheModelTakesItsDrawerState() throws {
        try xrayDockWindow(drawerOpen: false) { m, win, api, web in
            let panels = XrayPanels.shared, pane = m.layout.focused
            m.select(.live(api.key))
            let host = xrayDockArea(m, win, CGSize(width: 1200, height: 600))
            defer { win.contentView = nil }
            XrayRemoteChipTests.layOut(host, until: { AgentsNSWindow.window(of: pane) === win })
            XCTAssertTrue(AgentsNSWindow.window(of: pane) === win, "control: the area's anchors find this window")
            m.xrayShownChanged = { [weak win] in win?.followXray($0, $1) }   // #2092: makeWindow's wiring
            XCTAssertTrue(win.toggleXray())
            XCTAssertEqual(panels.open[pane]?.target.name, "api")
            m.select(.live(web.key))
            XrayRemoteChipTests.layOut(host, until: { panels.open[pane]?.target.name == "web" })
            XCTAssertEqual(panels.open[pane]?.target.name, "web", "web takes the open drawer")
            XCTAssertTrue(win.toggleXray(), "the person closes it on web")
            m.select(.live(api.key))
            XrayRemoteChipTests.layOut(host, until: { m.selection == .live(api.key) })   // the follow is the model's: already done
            XCTAssertTrue(panels.open[pane] == nil, "back on api: closed")
        }
    }
}
