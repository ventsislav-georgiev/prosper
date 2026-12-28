import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperDCH

/// #2457 (drawer docking, phase A): the drawer's placement (right, sidebar), the header menu's dock choices and band
/// checkboxes (never both bands hidden), the sidebar dock's height (1/3 unless dragged, clamped). Offscreen only: pure
/// seams and never-shown windows; every setting in the XCTest scratch defaults, put back after; no menu is opened.
@MainActor
final class XrayPlacementTests: XCTestCase {
    static let keys = ["xrayPlacement", "xrayHiddenBand", "xraySidebarFraction", "xrayBottomFraction", "xrayTopCollapsed",
                       "xrayDockBottomFraction", "xrayPlacementTop", "xrayPlacementBottom",   // #2483: the bands' own
                       "xrayDrawerWidthBottom"]   // #2486: the bottom band's width

    /// The keys as they are now; the closure puts them back (and the shared models' state with them). #2486 (n2): each
    /// band's own placement (a run begun apart ends apart) and the window's Full sidebar flag.
    static func saved() -> @MainActor () -> Void {
        let d = Preferences.defaults
        let values = keys.map { d.object(forKey: $0) }
        let p = XrayPanels.shared
        let (top, bottom, full, hidden) = (p.topPlacement, p.bottomPlacement, p.sidebarFull, XrayBottomPane.shared.hiddenBand)
        return {
            p.setSidebarFull(full)
            p.place(top, band: .top)
            p.place(bottom, band: .bottom)
            for b in XrayBand.allCases { XrayBottomPane.shared.setHidden(b, false) }
            if let h = hidden { XrayBottomPane.shared.setHidden(h, true) }
            for (k, v) in zip(keys, values) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
        }
    }

    override func setUp() {
        super.setUp()
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
    }

    /// The words of the dock choices. Mutant 2458 menu-title fails here.
    func testTheTitlesOfThePlacements() {
        XCTAssertEqual(XrayPlacement.allCases.map(\.title), ["Dock Right", "Dock at Bottom", "Dock Left", "Dock in Sidebar", "Drop Down over the Terminal (Quake)"])
        XCTAssertEqual(XrayPlacement.allCases.map(\.short), ["Right", "Bottom", "Left", "Sidebar", "Quake"])
    }

    /// The three settings round-trip; the defaults are right, both bands shown, no stored fraction; outside data reads as
    /// unset. Mutant 2457-placement-default (an unset key reads sidebar) fails the first line.
    func testXrayPlacementSettingsRoundTripThroughPreferences() {
        let restore = Self.saved()
        defer { restore() }
        let d = Preferences.defaults
        for k in Self.keys { d.removeObject(forKey: k) }
        XCTAssertEqual(Preferences.xrayPlacement, .right, "unset: right")
        Preferences.xrayPlacement = .sidebar
        XCTAssertEqual(Preferences.xrayPlacement, .sidebar)
        XCTAssertEqual(d.string(forKey: "xrayPlacement"), "sidebar")
        Preferences.xrayPlacement = .right
        XCTAssertTrue(d.object(forKey: "xrayPlacement") == nil, "right removes the key")
        d.set("bottom-left", forKey: "xrayPlacement")
        XCTAssertEqual(Preferences.xrayPlacement, .right, "an unknown value reads right")

        XCTAssertTrue(Preferences.xrayHiddenBand == nil, "unset: both bands shown")
        for b in XrayBand.allCases {
            Preferences.xrayHiddenBand = b
            XCTAssertEqual(Preferences.xrayHiddenBand, b)
        }
        Preferences.xrayHiddenBand = nil
        XCTAssertTrue(d.object(forKey: "xrayHiddenBand") == nil, "nil removes the key")
        d.set("both", forKey: "xrayHiddenBand")
        XCTAssertTrue(Preferences.xrayHiddenBand == nil, "an unknown value: both shown")

        XCTAssertTrue(Preferences.xraySidebarFraction == nil)
        Preferences.xraySidebarFraction = 0.5
        XCTAssertEqual(Preferences.xraySidebarFraction, 0.5)
        d.set(true, forKey: "xraySidebarFraction")
        XCTAssertTrue(Preferences.xraySidebarFraction == nil, "a Bool is not a fraction")
        d.set("0.4", forKey: "xraySidebarFraction")
        XCTAssertTrue(Preferences.xraySidebarFraction == nil, "a string is not a fraction")
        Preferences.xraySidebarFraction = nil
        XCTAssertTrue(d.object(forKey: "xraySidebarFraction") == nil)
    }

    /// The models read the stored values: a fresh pane model and split model take them.
    func testXrayPlacementModelsReadTheStoredValues() {
        let restore = Self.saved()
        defer { restore() }
        Preferences.xrayHiddenBand = .top
        Preferences.xrayBottomFraction = 0   // a stored fold of the only band shown reads unfolded
        let b = XrayBottomPane()
        XCTAssertEqual(b.hiddenBand, .top)
        XCTAssertFalse(b.collapsed, "the bottom fills the drawer, never folded")
        XCTAssertTrue(b.shown != nil, "its tab is shown")
        XCTAssertFalse(b.topShown)
        Preferences.xraySidebarFraction = 0.5
        XCTAssertEqual(XraySplit(.sidebar).fraction, 0.5)
        Preferences.xraySidebarFraction = nil
        XCTAssertEqual(XraySplit(.sidebar).fraction, XraySplit.standard)
    }

    /// #2458: the new placements and the bottom dock's height round-trip; the bottom split reads its own key, never the
    /// sidebar's. Mutant 2458-bottom-key (the bottom split reads the sidebar's key) fails "its own key".
    func testXrayPlacementBottomAndLeftRoundTripAndTheBottomFraction() {
        let restore = Self.saved()
        defer { restore() }
        let d = Preferences.defaults
        for k in Self.keys { d.removeObject(forKey: k) }
        for p in [XrayPlacement.bottom, .left] {
            Preferences.xrayPlacement = p
            XCTAssertEqual(Preferences.xrayPlacement, p)
            XCTAssertEqual(d.string(forKey: "xrayPlacement"), p.rawValue)
            XrayPanels.shared.placement = p   // #2490: the both-bands setter (the menu's Verb.place went)
            XCTAssertEqual(XrayPanels.shared.placement, p, "the setter sets it")
        }
        XCTAssertEqual(XrayPlacement.bottom.rawValue, "bottom")
        XCTAssertEqual(XrayPlacement.left.rawValue, "left")
        XCTAssertTrue(Preferences.xrayDockBottomFraction == nil, "unset")
        XCTAssertEqual(XraySplit(.bottom).fraction, XraySplit.standard, "unset: 1/3")
        Preferences.xrayDockBottomFraction = 0.45
        Preferences.xraySidebarFraction = 0.2
        XCTAssertEqual(XraySplit(.bottom).fraction, 0.45, accuracy: 1e-9, "its own key")
        XCTAssertEqual(XraySplit(.sidebar).fraction, 0.2, accuracy: 1e-9)
        d.set(true, forKey: "xrayDockBottomFraction")
        XCTAssertTrue(Preferences.xrayDockBottomFraction == nil, "a Bool is not a fraction")
        d.set("0.4", forKey: "xrayDockBottomFraction")
        XCTAssertTrue(Preferences.xrayDockBottomFraction == nil, "a string is not a fraction")
        Preferences.xrayDockBottomFraction = nil
        XCTAssertTrue(d.object(forKey: "xrayDockBottomFraction") == nil, "nil removes the key")
    }

    /// #2458: the bottom drag is stored once at its end in its own key, and the panes' room follows the settled fraction
    /// (the one from the drag's start) until then. Mutant 2458-bottom-settled (settled reads the live fraction) fails
    /// "the room waits".
    func testXrayPlacementBottomDragSettlesAtItsEnd() {
        let restore = Self.saved()
        defer { restore() }
        Preferences.xrayDockBottomFraction = nil
        Preferences.xraySidebarFraction = nil
        let s = XraySplit(.bottom), total: CGFloat = 900
        XCTAssertEqual(s.settled, XraySplit.standard, accuracy: 1e-9)
        s.dragged(by: -sz(100), in: total)
        XCTAssertGreaterThan(s.fraction, XraySplit.standard, "up: taller, live")
        XCTAssertEqual(s.settled, XraySplit.standard, accuracy: 1e-9, "the room waits for the drag's end")
        XCTAssertTrue(Preferences.xrayDockBottomFraction == nil, "not stored during the drag")
        s.ended()
        XCTAssertEqual(s.settled, s.fraction, "settled at the end")
        XCTAssertEqual(Preferences.xrayDockBottomFraction ?? 0, Double(s.fraction), accuracy: 1e-9, "stored at the end")
        XCTAssertTrue(Preferences.xraySidebarFraction == nil, "the sidebar's key untouched")
        s.reset()
        XCTAssertTrue(Preferences.xrayDockBottomFraction == nil, "reset removes the key")
    }

    /// #2458: drawn() for the new placements: left always (as right), bottom only in a site tall enough for the drawer's
    /// and the panes' minimum, else right (the stored choice kept); unknown height fits. Mutant 2458-bottom-fallback (fits
    /// always true) fails "too short".
    func testXrayPlacementDrawnFallbacks() {
        let m = XraySplit.minimum
        XCTAssertEqual(XrayPlacement.drawn(.left, sidebarFull: false, height: 10), .left)
        XCTAssertEqual(XrayPlacement.drawn(.left, sidebarFull: true), .left)
        XCTAssertEqual(XrayPlacement.drawn(.bottom, sidebarFull: false), .bottom, "unknown height: it fits")
        XCTAssertEqual(XrayPlacement.drawn(.bottom, sidebarFull: false, height: 2 * m), .bottom)
        XCTAssertEqual(XrayPlacement.drawn(.bottom, sidebarFull: true, height: 2 * m - 1), .right, "too short: right")
        XCTAssertEqual(XrayPlacement.drawn(.sidebar, sidebarFull: false, height: 900), .right)
        XCTAssertTrue(XraySplit.fits(.infinity))
        XCTAssertTrue(XraySplit.fits(.nan), "not finite: unknown")
        XCTAssertFalse(XraySplit.fits(239, minimum: 120))
        XCTAssertTrue(XraySplit.fits(240, minimum: 120))
        XCTAssertEqual(XrayPlacement.left.edge, .leading)
        XCTAssertEqual(XrayPlacement.right.edge, .trailing)
        XCTAssertEqual(XrayPlacement.bottom.edge, .bottom)
    }

    /// #2458: the room each placement takes: right and left the drawer's width on their edge (docked only), the bottom
    /// 1/3 of the site's height (always docked, clamped), the sidebar none; XrayRoom.inset takes it off a rect. Mutants
    /// 2458-bottom-docked (the bottom reads XrayPanels.docked) and 2458-room-leading (inset ignores a leading room).
    func testXrayPlacementRoomPerPlacement() {
        let size = CGSize(width: 1200, height: 900)
        let room = { (p: XrayPlacement, docked: Bool) in
            XrayDock.room(p, open: true, docked: docked, width: 480, split: XraySplit.standard, size: size)
        }
        XCTAssertEqual(room(.right, true).edge, .trailing)
        XCTAssertEqual(room(.left, true).edge, .leading)
        XCTAssertEqual(room(.left, true).length, room(.right, true).length, "left: right's width")
        XCTAssertEqual(room(.left, false).length, 0, "left over the panes: no room")
        XCTAssertEqual(room(.bottom, true).edge, .bottom)
        XCTAssertEqual(room(.bottom, true).length, XraySplit.height(XraySplit.standard, in: 900), accuracy: 0.01, "1/3")
        XCTAssertEqual(room(.bottom, false).length, room(.bottom, true).length, "the bottom is always docked")
        XCTAssertEqual(room(.sidebar, true).length, 0)
        XCTAssertEqual(XrayDock.room(.bottom, open: false, docked: true, width: 480, split: 0.5, size: size).length, 0, "closed")
        XCTAssertEqual(XrayDock.bottomInset(open: true, settled: 0.99, offered: 900), 900 - XraySplit.minimum, accuracy: 0.01,
                       "the panes keep the minimum")
        let r = CGRect(x: 300, y: 30, width: 1000, height: 800)
        XCTAssertEqual(XrayRoom(edge: .leading, length: 200).inset(r), CGRect(x: 500, y: 30, width: 800, height: 800))
        XCTAssertEqual(XrayRoom(edge: .trailing, length: 200).inset(r), CGRect(x: 300, y: 30, width: 800, height: 800))
        XCTAssertEqual(XrayRoom(edge: .bottom, length: 200).inset(r), CGRect(x: 300, y: 30, width: 1000, height: 600))
        XCTAssertEqual(XrayRoom().inset(r), r, "no room")
        XCTAssertEqual(XrayRoom(edge: .leading, length: 5000).inset(r).width, 0, "never negative")
    }

    /// The menu (#2483: per band, XrayBandPlacementTests pins the items): with the bands together, each band's dock choice
    /// on the shared placement is checked; a band's box ticked while it shows; the last band shown stays enabled (its hide
    /// closes the drawer, the model keeps it shown). Mutant 2457-menu-last-band-enabled (re-anchored by #2483: the last
    /// band's toggle does nothing instead of closing) fails "closes".
    func testXrayPlacementMenuItemsCheckmarksAndTheLastBandCloses() {
        for p in XrayPlacement.allCases {
            let items = XrayDrawerMenuItem.items(top: p, bottom: p, hidden: nil)
            // #2488: per band Show first, then the docks
            XCTAssertEqual(items.filter(\.checked).map(\.verb), [.toggle(.top), .placeBand(.top, p), .toggle(.bottom), .placeBand(.bottom, p)], "\(p)")
            XCTAssertTrue(items.filter { $0.verb != nil }.allSatisfy(\.enabled), "\(p): both shown: either may hide")
        }
        let topHidden = XrayDrawerMenuItem.items(top: .sidebar, bottom: .sidebar, hidden: .top)
        XCTAssertEqual(topHidden.filter { if case .toggle = $0.verb { return true } else { return false } }.map(\.checked), [false, true])
        XCTAssertTrue(topHidden.filter { $0.verb != nil }.allSatisfy(\.enabled), "the bottom is the last shown: enabled, its hide closes the drawer")
        let restore = Self.saved()
        defer { restore() }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
        final class Closed { var n = 0 }
        let b = XrayBottomPane(), closed = Closed()
        b.setHidden(.top, true)
        XrayDrawerMenuItem.run(.toggle(.bottom), bottom: b, close: { closed.n += 1 })
        XCTAssertEqual(closed.n, 1, "the last band's hide closes the drawer")
        XCTAssertEqual(b.hiddenBand, .top, "the bottom stays shown for the next open")
    }

    /// The band toggle: a hide is stored at once, the other band takes the whole height, never both hidden (the model
    /// refuses the last); a hide unfolds the band left. Mutant 2457-hide-guard (setHidden's guard dropped) fails
    /// "refused"; mutant 2457-drawn-hidden (drawn ignores the hidden band) fails the heights.
    func testXrayPlacementBandHideGuardAndHeights() {
        let restore = Self.saved()
        defer { restore() }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
        let b = XrayBottomPane()
        b.fold(top: false, true)
        XCTAssertTrue(b.collapsed, "control: the bottom folded")
        XrayDrawerMenuItem.run(.toggle(.top), bottom: b)
        XCTAssertEqual(b.hiddenBand, .top)
        XCTAssertEqual(Preferences.xrayHiddenBand, .top, "stored")
        XCTAssertFalse(b.collapsed, "hiding the top unfolds the bottom")
        XCTAssertEqual(b.drawn(b.fraction, in: 600), 600, "the bottom takes the whole drawer")
        b.setHidden(.bottom, true)
        XCTAssertEqual(b.hiddenBand, .top, "refused: the bottom is the last band shown")
        XCTAssertEqual(Preferences.xrayHiddenBand, .top)
        XrayDrawerMenuItem.run(.toggle(.top), bottom: b)
        XCTAssertTrue(b.hiddenBand == nil, "shown again")
        XCTAssertTrue(Preferences.xrayHiddenBand == nil)
        b.fold(top: true, true)
        XrayDrawerMenuItem.run(.toggle(.bottom), bottom: b)
        XCTAssertEqual(b.hiddenBand, .bottom)
        XCTAssertFalse(b.topCollapsed, "hiding the bottom unfolds the top")
        XCTAssertEqual(b.drawn(b.fraction, in: 600), 0, "the top takes the whole drawer")
        XCTAssertTrue(b.shown == nil, "a hidden bottom shows no tab (its polls stop)")
        b.setHidden(.top, true)
        XCTAssertEqual(b.hiddenBand, .bottom, "refused: the top is the last band shown")
        b.show(.prs)
        XCTAssertTrue(b.hiddenBand == nil, "a click on a bottom tab's count brings the band back")
    }

    /// #2465 (QA q1326 f1): showTop (a top tab's select, Cmd-F's unfoldTop) brings a hidden top band back; a hidden bottom is
    /// left alone. Mutant 2465-showtop-unhide (the un-hide removed) fails the first assertion.
    func testXrayPlacementShowTopUnhidesAHiddenTop() {
        let restore = Self.saved()
        defer { restore() }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
        let b = XrayBottomPane()
        b.setHidden(.top, true)
        XCTAssertEqual(b.hiddenBand, .top, "control: the top is hidden")
        XCTAssertFalse(b.topShown, "control: not shown")
        b.showTop()
        XCTAssertTrue(b.hiddenBand == nil, "the top is back")
        XCTAssertTrue(b.topShown)
        b.setHidden(.bottom, true)
        b.showTop()
        XCTAssertEqual(b.hiddenBand, .bottom, "a hidden bottom is not touched")
        XCTAssertTrue(b.topShown)
    }

    /// The placement setter (both bands; #2490: the menu's both-bands verb went) stores it; the sidebar placement is drawn
    /// only with the Full sidebar.
    /// Mutant 2457-placement-switch (drawn ignores sidebarFull) fails the "hidden sidebar" line.
    func testXrayPlacementMenuSetsThePlacementAndTheSidebarNeedsFull() {
        let restore = Self.saved()
        defer { restore() }
        XrayPanels.shared.placement = .sidebar
        XCTAssertEqual(XrayPanels.shared.placement, .sidebar)
        XCTAssertEqual(Preferences.xrayPlacement, .sidebar, "stored")
        XrayPanels.shared.placement = .right
        XCTAssertEqual(Preferences.xrayPlacement, .right)
        XCTAssertEqual(XrayPlacement.drawn(.sidebar, sidebarFull: true), .sidebar)
        XCTAssertEqual(XrayPlacement.drawn(.sidebar, sidebarFull: false), .right, "a hidden, Mini or sliding sidebar: right")
        XCTAssertEqual(XrayPlacement.drawn(.right, sidebarFull: true), .right)
        XCTAssertTrue(XraySidebarDock.shows(placement: .sidebar, open: XrayTarget(name: "api", dir: nil), target: XrayTarget(name: "api", dir: nil)))
        XCTAssertFalse(XraySidebarDock.shows(placement: .right, open: XrayTarget(name: "api", dir: nil), target: XrayTarget(name: "api", dir: nil)))
        XCTAssertFalse(XraySidebarDock.shows(placement: .sidebar, open: nil, target: XrayTarget(name: "api", dir: nil)), "closed: no dock")
    }

    /// The sidebar dock's height: 1/3 of the sidebar unless stored, clamped so the list and the dock each keep the minimum;
    /// too short for both: halves; outside numbers never trap. Mutants 2457-sidebar-default and 2457-sidebar-clamp.
    func testXrayPlacementSidebarHeightDefaultStoredAndClamped() {
        let h = { (f: CGFloat, t: CGFloat) in XraySplit.height(f, in: t, minimum: 120) }
        XCTAssertEqual(XraySplit.standard, 1.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(h(XraySplit.standard, 900), 300, accuracy: 0.01, "1/3 by default")
        XCTAssertEqual(h(0.5, 900), 450, accuracy: 0.01, "the stored fraction")
        XCTAssertEqual(h(0.01, 900), 120, "the dock keeps its minimum")
        XCTAssertEqual(h(0.99, 900), 780, "the list keeps its minimum")
        XCTAssertEqual(h(-3, 900), 120)
        XCTAssertEqual(h(.nan, 900), 300, accuracy: 0.01, "not finite: the default")
        XCTAssertEqual(h(0.5, 200), 100, "too short for both: halves")
        XCTAssertEqual(h(0.5, 0), 0)
        XCTAssertEqual(h(0.5, .infinity), 0)
    }

    /// A drag on the dock's divider moves it live and is stored once at its end, clamped; a double-click is 1/3 again.
    func testXrayPlacementSidebarDragStoresOnceAtItsEnd() {
        let restore = Self.saved()
        defer { restore() }
        Preferences.xraySidebarFraction = nil
        let s = XraySplit(.sidebar), total: CGFloat = sz(900)
        let from = XraySplit.height(s.fraction, in: total)
        s.dragged(by: -sz(150), in: total)
        XCTAssertEqual(XraySplit.height(s.fraction, in: total), from + sz(150), accuracy: 0.5, "up: taller")
        XCTAssertTrue(Preferences.xraySidebarFraction == nil, "not stored during the drag")
        s.dragged(by: sz(5000), in: total)
        XCTAssertEqual(XraySplit.height(s.fraction, in: total), XraySplit.minimum, accuracy: 0.5, "clamped")
        s.ended()
        XCTAssertEqual(Preferences.xraySidebarFraction ?? 0, Double(s.fraction), accuracy: 1e-9, "stored at the end")
        s.reset()
        XCTAssertEqual(s.fraction, XraySplit.standard)
        XCTAssertTrue(Preferences.xraySidebarFraction == nil, "reset removes the key")
    }
}

extension XrayRemoteChipTests {
    /// The pane's terminal view and the view SwiftUI holds it in (a remade representable is a new one).
    static func terminalViews(_ m: AgentWindowModel) -> (NSView?, NSView?) { (m.terminal.view, m.terminal.view?.superview) }

    /// #2457 (#1645): a placement change and a band toggle move the drawer and the room, never the terminal's view: the
    /// same terminal host and container before and after, the terminal at the full width in the sidebar placement (the
    /// right drawer draws nothing), back to the room on the right. The pane under a Full sidebar (xraySidebarFull).
    /// Mutant 2457-dock-inset-sidebar (XrayDock keeps the room in the sidebar placement) fails "full width".
    func testXrayPlacementMoveKeepsTheTerminalView() async throws {
        let restore = XrayPlacementTests.saved()
        defer { restore(); AgentPaneArea.probe = nil }
        XrayPanels.shared.placement = .right
        try await withDocked(true) {
            try await withSeams([1, 78, 0], FakeRun()) {
                try await window { win, m in
                    final class Seen { var term: CGRect?; var drawer: CGRect? }
                    let seen = Seen()
                    AgentPaneArea.probe = { k, _, r in
                        if k == "terminal" { seen.term = r } else if k == "xray" { seen.drawer = r }
                    }
                    let host = NSHostingView(rootView: AgentDetailView(model: m, transcript: m.transcript, scrolls: false)
                        .environment(\.agentPaneID, m.layout.focused).environment(\.xraySidebarFull, true)
                        .coordinateSpace(.named(agentPaneAreaSpace)).frame(width: 800, height: 500))
                    host.frame = CGRect(x: 0, y: 0, width: 800, height: 500)
                    win.contentView = host
                    defer { AgentPaneArea.probe = nil; win.contentView = nil }
                    Self.layOut(host, until: { seen.term != nil && m.terminal.view != nil })
                    XCTAssertTrue(win.toggleXray(), "the drawer opens")
                    Self.layOut(host, until: { (seen.term?.width ?? 800) < 799 })
                    XCTAssertLessThan(seen.term?.width ?? 800, 799, "control: right, docked: the terminal makes room")
                    let (view, box) = Self.terminalViews(m)
                    XCTAssertTrue(view != nil && box != nil, "control: the terminal is mounted")
                    XrayPanels.shared.placement = .sidebar
                    Self.layOut(host, until: { (seen.term?.width ?? 0) > 799 })
                    XCTAssertEqual(seen.term?.width ?? 0, 800, accuracy: 1, "sidebar: the terminal takes the full width")
                    XCTAssertTrue(Self.terminalViews(m).0 === view && Self.terminalViews(m).1 === box, "sidebar: the same terminal view")
                    XrayBottomPane.shared.setHidden(.top, true)
                    Self.pump(host)
                    XCTAssertTrue(Self.terminalViews(m).0 === view && Self.terminalViews(m).1 === box, "a band hidden: the same terminal view")
                    XrayBottomPane.shared.setHidden(.top, false)
                    XrayPanels.shared.placement = .right
                    Self.layOut(host, until: { (seen.term?.width ?? 800) < 799 })
                    XCTAssertLessThan(seen.term?.width ?? 800, 799, "right again: the room again")
                    XCTAssertTrue(Self.terminalViews(m).0 === view && Self.terminalViews(m).1 === box, "right again: the same terminal view")
                    // #2458: the bottom (the full width, shorter) and the left (the room on the leading side): the same view
                    let tall = seen.term?.height ?? 0
                    XrayPanels.shared.placement = .bottom
                    Self.layOut(host, until: { (seen.term?.width ?? 0) > 799 && (seen.term?.height ?? 500) < tall - 50 })
                    XCTAssertEqual(seen.term?.width ?? 0, 800, accuracy: 1, "bottom: the terminal takes the full width")
                    XCTAssertLessThan(seen.term?.height ?? 500, tall - 50, "bottom: the terminal makes room under it")
                    XCTAssertEqual(seen.drawer?.width ?? 0, 800, accuracy: 1, "bottom: the drawer's full width")
                    XCTAssertEqual(seen.drawer?.minY ?? 0, seen.term?.maxY ?? -9, accuracy: 1, "bottom: under the terminal")
                    XCTAssertTrue(Self.terminalViews(m).0 === view && Self.terminalViews(m).1 === box, "bottom: the same terminal view")
                    XrayPanels.shared.placement = .left
                    Self.layOut(host, until: { (seen.term?.width ?? 800) < 799 && (seen.term?.minX ?? 0) > 1 })
                    XCTAssertGreaterThan(seen.term?.minX ?? 0, 1, "left: the room on the leading side")
                    XCTAssertEqual(seen.term?.height ?? 0, tall, accuracy: 1, "left: the full height again")
                    XCTAssertEqual(seen.drawer?.maxX ?? -9, seen.term?.minX ?? 0, accuracy: 1, "left: beside the terminal")
                    XCTAssertTrue(Self.terminalViews(m).0 === view && Self.terminalViews(m).1 === box, "left: the same terminal view")
                    XCTAssertTrue(view?.window === win, "still in the window")
                }
            }
        }
    }

    /// #2457: the sidebar dock draws the open drawer at the sidebar's width and 1/3 of its height by default, nothing in
    /// the right placement. Mutant 2457-sidebar-default (standard 1/2) fails the height.
    func testXrayPlacementSidebarDockDrawsAThirdOfTheSidebar() async throws {
        let restore = XrayPlacementTests.saved()
        defer { restore(); AgentPaneArea.probe = nil }
        Preferences.xraySidebarFraction = nil
        XraySplit.sidebar.reset()
        try await withSeams([1, 78, 0], FakeRun()) {
            try await window { win, m in
                final class Seen { var drawer: CGRect? }
                let seen = Seen()
                AgentPaneArea.probe = { k, _, r in if k == "xray" { seen.drawer = r } }
                XCTAssertTrue(win.toggleXray(), "the drawer opens")
                let pane = m.layout.focused, target = XrayTarget.of(m.selectedRow)
                XCTAssertTrue(target != nil, "control: a target")
                XrayPanels.shared.placement = .right
                let host = NSHostingView(rootView: VStack(spacing: 0) {
                    Color.clear.frame(maxHeight: .infinity)
                    XraySidebarDock(pane: pane, target: target, total: 600)
                }.coordinateSpace(.named(agentPaneAreaSpace)).frame(width: 290, height: 600))
                host.frame = CGRect(x: 0, y: 0, width: 290, height: 600)
                win.contentView = host
                defer { AgentPaneArea.probe = nil; win.contentView = nil }
                Self.pump(host)
                XCTAssertTrue(seen.drawer == nil, "right: the sidebar dock draws nothing")
                XrayPanels.shared.placement = .sidebar
                Self.layOut(host, until: { seen.drawer != nil })
                let d = try XCTUnwrap(seen.drawer, "sidebar: the drawer is drawn")
                XCTAssertEqual(d.height, 200, accuracy: 1, "a third of the sidebar")
                XCTAssertEqual(d.width, 290, accuracy: 1, "the sidebar's width")
                XCTAssertEqual(d.maxY, 600, accuracy: 1, "at its bottom")
            }
        }
    }

    /// #2475: the drawer in `placement` with `hidden` hidden, hosted offscreen (the sidebar's dock for the sidebar, the
    /// main area's drawer for the others), laid out until the drawer and the shown band's frames are read: (drawer, top
    /// band, bottom band), each nil when not drawn.
    func hiddenBandFrames(_ placement: XrayPlacement, _ hidden: XrayBand, _ win: AgentsNSWindow, _ m: AgentWindowModel)
        -> (CGRect?, CGRect?, CGRect?) {
        final class Seen { var drawer: CGRect?; var top: CGRect?; var bottom: CGRect? }
        let seen = Seen(), pane = m.layout.focused, target = XrayTarget.of(m.selectedRow)
        AgentPaneArea.probe = { k, _, r in
            switch k {
            case "xray": seen.drawer = r
            case "xray-top": seen.top = r
            case "xray-bottom": seen.bottom = r
            default: break
            }
        }
        XrayPanels.shared.placement = placement
        XrayBottomPane.shared.setHidden(hidden, true)
        let site = placement == .sidebar
            ? AnyView(XraySidebarDock(pane: pane, target: target, total: 600))
            : AnyView(XrayDrawer(pane: pane, target: target))
        let host = NSHostingView(rootView: site.environment(\.agentPaneID, pane)
            .coordinateSpace(.named(agentPaneAreaSpace)).frame(width: 290, height: 600))
        host.frame = CGRect(x: 0, y: 0, width: 290, height: 600)
        win.contentView = host
        defer { AgentPaneArea.probe = nil; win.contentView = nil }
        let shown = { hidden == .top ? seen.bottom : seen.top }
        Self.layOut(host, until: { seen.drawer != nil && shown() != nil && abs((shown()?.minY ?? -9) - (seen.drawer?.minY ?? 0)) < 0.5 })
        Self.pump(host)
        return (seen.drawer, seen.top, seen.bottom)
    }

    /// #2475 (operator 2026-12-08, sidebar dock): with the top band hidden, the bottom band takes the whole drawer in every
    /// placement: its top at the drawer's top (no empty band above it), its height the drawer's. Red at 36d25bd3 in the
    /// sidebar, right and left (the hidden top was padded to nothing, its minimum height overflowed the drawer, which
    /// centred it and pushed the bottom band down); the bottom placement (bands side by side) was right already.
    func testXrayPlacementHiddenTopBottomBandFillsTheDrawer() async throws {
        let restore = XrayPlacementTests.saved()
        defer { restore(); AgentPaneArea.probe = nil }
        XraySplit.sidebar.reset()
        XraySplit.bottom.reset()
        try await withDocked(true) {
            try await withSeams([1, 78, 0], FakeRun()) {
                try await window { win, m in
                    XCTAssertTrue(win.toggleXray(), "the drawer opens")
                    for placement in [XrayPlacement.sidebar, .right, .left, .bottom] {
                        let (drawer, _, band) = hiddenBandFrames(placement, .top, win, m)
                        let d = try XCTUnwrap(drawer, "\(placement): the drawer is drawn")
                        let b = try XCTUnwrap(band, "\(placement): the bottom band is drawn")
                        XCTAssertGreaterThan(d.height, 100, "\(placement): control, a drawer of some height")
                        XCTAssertEqual(b.minY, d.minY, accuracy: 0.5, "\(placement): the bottom band starts at the drawer's top")
                        XCTAssertEqual(b.height, d.height, accuracy: 0.5, "\(placement): and is the drawer's height")
                        // #2476: past the drawer's bottom, the band's list thinks it fits and cannot scroll to its last rows
                        XCTAssertEqual(b.maxY, d.maxY, accuracy: 0.5, "\(placement): the bottom band ends at the drawer's bottom")
                        XCTAssertEqual(b.minX, d.minX, accuracy: 0.5, "\(placement): from the drawer's leading edge")
                        XCTAssertEqual(b.width, d.width, accuracy: 0.5, "\(placement): the drawer's width")
                        XrayBottomPane.shared.setHidden(.top, false)
                    }
                }
            }
        }
    }

    /// #2475: with the bottom band hidden, the top band takes the whole drawer in every placement, and no bottom band is
    /// drawn. Green at 36d25bd3 too (the bottom's drawn height is 0 there, so the top is not padded): kept as the pair of
    /// the hidden-top row so a fix of one band cannot break the other.
    func testXrayPlacementHiddenBottomTopBandFillsTheDrawer() async throws {
        let restore = XrayPlacementTests.saved()
        defer { restore(); AgentPaneArea.probe = nil }
        XraySplit.sidebar.reset()
        XraySplit.bottom.reset()
        try await withDocked(true) {
            try await withSeams([1, 78, 0], FakeRun()) {
                try await window { win, m in
                    XCTAssertTrue(win.toggleXray(), "the drawer opens")
                    for placement in [XrayPlacement.sidebar, .right, .left, .bottom] {
                        let (drawer, top, band) = hiddenBandFrames(placement, .bottom, win, m)
                        let d = try XCTUnwrap(drawer, "\(placement): the drawer is drawn")
                        let t = try XCTUnwrap(top, "\(placement): the top band is drawn")
                        XCTAssertGreaterThan(d.height, 100, "\(placement): control, a drawer of some height")
                        XCTAssertTrue(band == nil, "\(placement): no bottom band")
                        XCTAssertEqual(t.minY, d.minY, accuracy: 0.5, "\(placement): the top band starts at the drawer's top")
                        XCTAssertEqual(t.height, d.height, accuracy: 0.5, "\(placement): and is the drawer's height")
                        XCTAssertEqual(t.width, d.width, accuracy: 0.5, "\(placement): the drawer's width")
                        XrayBottomPane.shared.setHidden(.bottom, false)
                    }
                }
            }
        }
    }
}
