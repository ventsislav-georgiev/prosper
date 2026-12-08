import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2483 (phase 1): each drawer band has its own placement. Pure rows on the model (the migration, the fallbacks per
/// band, hide and show per band, both hidden is closing, the menu items, the rooms of two sites); the layout rows are in
/// the XrayRemoteChipTests extension below. Offscreen only: the XCTest scratch defaults, put back after; no menu opened.
@MainActor
final class XrayBandPlacementTests: XCTestCase {
    override func setUp() {
        super.setUp()
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
    }

    /// A Mac from before #2483 (only xrayPlacement stored): both bands read it, so nothing moves; a band's own key wins;
    /// an unknown value reads as unset; nil removes the key. Mutant 2483-migration (a band with no key reads right) fails
    /// "both bands take the stored placement".
    func testXrayBandPlacementMigrationAndRoundTrip() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        let d = Preferences.defaults
        for k in XrayPlacementTests.keys { d.removeObject(forKey: k) }
        d.set("left", forKey: "xrayPlacement")
        XCTAssertEqual(Preferences.xrayBandPlacement(.top), .left, "both bands take the stored placement")
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .left)
        Preferences.setXrayBandPlacement(.bottom, .sidebar)
        XCTAssertEqual(d.string(forKey: "xrayPlacementBottom"), "sidebar", "the band's own key")
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .sidebar)
        XCTAssertEqual(Preferences.xrayBandPlacement(.top), .left, "the other band keeps the shared value")
        d.set("middle", forKey: "xrayPlacementTop")
        XCTAssertEqual(Preferences.xrayBandPlacement(.top), .left, "an unknown value reads as unset")
        Preferences.setXrayBandPlacement(.bottom, nil)
        XCTAssertTrue(d.object(forKey: "xrayPlacementBottom") == nil, "nil removes the key")
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .left)
        d.removeObject(forKey: "xrayPlacement")
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .right, "nothing stored: right")
    }

    /// One band placed alone is stored under its key and moves only that band; the bands apart, the bottom pane knows it;
    /// both placed at once (the header drag, `placement =`) is the one shared value again; the docks' copy of the hidden
    /// band follows the shared pane. Mutant 2483-place-both-keys (the both-bands set keeps the bands' keys) fails "the
    /// bands' keys removed"; mutant 2483-hidden-mirror (no copy) fails "the docks' copy".
    func testXrayBandPlacementPlaceOneBandThenBoth() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        let p = XrayPanels.shared, b = XrayBottomPane.shared, d = Preferences.defaults
        p.placement = .right
        XCTAssertFalse(b.apart, "control: together")
        XrayDrawerMenuItem.run(.placeBand(.bottom, .left))
        XCTAssertEqual(p.topPlacement, .right, "the top stays")
        XCTAssertEqual(p.bottomPlacement, .left)
        XCTAssertEqual(p.bandPlacement(.bottom), .left)
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .left, "stored")
        XCTAssertTrue(b.apart, "the bands are apart")
        b.setHidden(.bottom, true)
        XCTAssertEqual(p.hiddenBand, .bottom, "the docks' copy of the hidden band")
        b.setHidden(.bottom, false)
        XCTAssertTrue(p.hiddenBand == nil)
        XrayDrawerMenuItem.run(.placeBand(.top, .left))
        XCTAssertFalse(b.apart, "the same placement: together again")
        p.placement = .bottom
        XCTAssertEqual(p.topPlacement, .bottom)
        XCTAssertEqual(p.bottomPlacement, .bottom)
        XCTAssertTrue(d.object(forKey: "xrayPlacementTop") == nil && d.object(forKey: "xrayPlacementBottom") == nil,
                      "the bands' keys removed")
        XCTAssertEqual(Preferences.xrayPlacement, .bottom, "the one shared value")
    }

    /// The fallbacks apply per band (a sidebar without the Full sidebar: right; a bottom site too short: right); two bands
    /// on one site are one drawer (no apart slot); a hidden band has no site. Mutant 2483-sites-apart (apart ignores the
    /// top's site) fails "stacked".
    func testXrayBandPlacementSitesFallbacksPerBand() {
        let of = { (t: XrayPlacement, b: XrayPlacement, h: XrayBand?, full: Bool, height: CGFloat) in
            XrayBandSites.of(top: t, bottom: b, hidden: h, sidebarFull: full, height: height)
        }
        var s = of(.sidebar, .right, nil, false, .infinity)
        XCTAssertEqual(s, XrayBandSites(top: .right, bottom: .right), "no Full sidebar: the top falls back right")
        XCTAssertTrue(s.apart == nil, "stacked: one drawer")
        XCTAssertEqual(s.main, [.right])
        s = of(.sidebar, .right, nil, true, .infinity)
        XCTAssertEqual(s.primary, .sidebar)
        XCTAssertEqual(s.apart, .right)
        XCTAssertEqual(s.main, [.right], "the sidebar's dock is not a pane-area site")
        s = of(.right, .bottom, nil, true, 100)
        XCTAssertEqual(s, XrayBandSites(top: .right, bottom: .right), "too short for the bottom: right, stacked")
        s = of(.left, .bottom, nil, true, 900)
        XCTAssertEqual(s.main, [.left, .bottom])
        s = of(.left, .right, .top, true, 900)
        XCTAssertTrue(s.top == nil, "hidden: no site")
        XCTAssertEqual(s.primary, .right, "the primary slot takes the bottom band's site")
        XCTAssertTrue(s.apart == nil)
        s = of(.left, .right, .bottom, true, 900)
        XCTAssertEqual(s.main, [.left], "a hidden bottom builds no second drawer")
        XCTAssertEqual(XrayDrawer.alone(of(.left, .right, nil, true, 900), at: .left, hidden: nil), .bottom, "apart: the top alone")
        XCTAssertTrue(XrayDrawer.alone(of(.left, .left, nil, true, 900), at: .left, hidden: nil) == nil, "together: both")
        XCTAssertEqual(XrayDrawer.alone(of(.left, .left, .top, true, 900), at: .left, hidden: .top), .top)
        XCTAssertEqual(XraySidebarDock.slot(of(.sidebar, .right, nil, true, 900)), false, "the sidebar hosts the primary")
        XCTAssertEqual(XraySidebarDock.slot(of(.right, .sidebar, nil, true, 900)), true, "the sidebar hosts the apart one")
        XCTAssertTrue(XraySidebarDock.slot(of(.right, .left, nil, true, 900)) == nil, "no sidebar site: no dock")
    }

    /// Each band hides on its own; hiding the last band shown closes the drawer (the panel's close) and leaves that band
    /// shown for the next open; the model never holds both hidden. Mutant 2483-last-hide-close (run hides instead of
    /// closing) fails "closed".
    func testXrayBandPlacementHidePerBandAndBothHiddenCloses() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        for k in XrayPlacementTests.keys { Preferences.defaults.removeObject(forKey: k) }
        final class Closed { var n = 0 }
        let b = XrayBottomPane(), closed = Closed()
        XrayDrawerMenuItem.run(.toggle(.bottom), bottom: b, close: { closed.n += 1 })
        XCTAssertEqual(b.hiddenBand, .bottom, "the bottom hidden on its own")
        XCTAssertEqual(closed.n, 0)
        XrayDrawerMenuItem.run(.toggle(.top), bottom: b, close: { closed.n += 1 })
        XCTAssertEqual(closed.n, 1, "the last band hidden: closed")
        XCTAssertEqual(b.hiddenBand, .bottom, "the top stays shown for the next open")
        XrayDrawerMenuItem.run(.toggle(.bottom), bottom: b, close: { closed.n += 1 })
        XCTAssertTrue(b.hiddenBand == nil, "shown again")
        XrayDrawerMenuItem.run(.toggle(.top), bottom: b, close: { closed.n += 1 })
        XCTAssertEqual(b.hiddenBand, .top, "the top hidden on its own")
        XCTAssertEqual(closed.n, 1, "no close while one band shows")
    }

    /// The menu: per band (top first) its four dock choices, its stored one checked, then its box; every item enabled.
    /// Mutant 2483-menu-band-checked (a band's checkmark on the other band's placement) fails the checks.
    func testXrayBandPlacementMenuItemsPerBand() {
        let top = "Show Tasks \u{00B7} Memory \u{00B7} Prompts \u{00B7} Search \u{00B7} Refs"
        let bottom = "Show PRs \u{00B7} Questions \u{00B7} Schedules \u{00B7} Agents \u{00B7} Shells"
        let items = XrayDrawerMenuItem.items(top: .left, bottom: .sidebar, hidden: .top)
        XCTAssertEqual(items.map(\.title), ["Tasks band: Dock Right", "Tasks band: Dock at Bottom", "Tasks band: Dock Left",
                                            "Tasks band: Dock in Sidebar", top, "PRs band: Dock Right", "PRs band: Dock at Bottom",
                                            "PRs band: Dock Left", "PRs band: Dock in Sidebar", bottom])
        XCTAssertEqual(items.map(\.checked), [false, false, true, false, false, false, false, false, true, true])
        XCTAssertTrue(items.allSatisfy(\.enabled), "every item enabled: the last band's hide closes the drawer")
        XCTAssertEqual(items.first?.verb, .placeBand(.top, .right))
        XCTAssertEqual(items.last?.verb, .toggle(.bottom))
        XCTAssertEqual(Set(items.map(\.id)).count, items.count, "ids unique")
    }

    /// Apart, neither band folds (each fills its own drawer): the stored folds draw unfolded and their tabs count as shown
    /// (the polls run for what is drawn), then come back when the bands are together. Mutant 2483-apart-fold (topCollapsed
    /// ignores apart) fails "apart: the top shows".
    func testXrayBandPlacementApartNeverFolds() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        for k in XrayPlacementTests.keys { Preferences.defaults.removeObject(forKey: k) }
        let b = XrayBottomPane()
        b.fold(top: true, true)
        XCTAssertTrue(b.topCollapsed, "control: the top folded")
        b.setApart(true)
        XCTAssertFalse(b.topCollapsed, "apart: unfolded")
        XCTAssertTrue(b.topShown, "apart: the top shows")
        b.setApart(false)
        XCTAssertTrue(b.topCollapsed, "together: the stored fold again")
        b.fold(top: false, true)
        XCTAssertTrue(b.collapsed && b.shown == nil, "control: the bottom folded")
        b.setApart(true)
        XCTAssertFalse(b.collapsed, "apart: unfolded")
        XCTAssertEqual(b.shown, b.tab, "apart: the bottom's tab shows")
        XCTAssertEqual(b.drawn(b.fraction, in: 600), XrayBottomPane.height(XrayBottomPane.standard, in: 600), accuracy: 0.5,
                       "apart yet stacked (a fallback): the standard share, not a strip")
    }

    /// Two pane-area sites at once: each its own room (left and right: each in half the width; a side and the bottom: the
    /// side's width and the bottom's height); the bottom drawer sits between the side rooms; a closed drawer makes none.
    /// Mutant 2483-room-second-site (room keeps the first site only) fails "right too".
    func testXrayBandPlacementRoomsOfTwoSites() {
        let size = CGSize(width: 1200, height: 900)
        let room = { (s: XrayBandSites, open: Bool) in
            XrayDock.room(s, open: open, docked: true, width: 480, split: XraySplit.standard, size: size)
        }
        let half = XrayDock.inset(open: true, docked: true, settled: 480, offered: 600)
        let sides = room(XrayBandSites(top: .left, bottom: .right), true)
        XCTAssertEqual(sides.leading, half, accuracy: 0.5, "left: in half the width")
        XCTAssertEqual(sides.trailing, half, accuracy: 0.5, "right too")
        XCTAssertEqual(sides.bottom, 0)
        let full = XrayDock.inset(open: true, docked: true, settled: 480, offered: 1200)
        let corner = room(XrayBandSites(top: .right, bottom: .bottom), true)
        XCTAssertEqual(corner.trailing, full, accuracy: 0.5, "one side: the whole width offered")
        XCTAssertEqual(corner.bottom, XraySplit.height(XraySplit.standard, in: 900), accuracy: 0.5, "and the bottom's height")
        XCTAssertEqual(room(XrayBandSites(top: .right, bottom: .bottom), false), XrayRoom(), "closed: no room")
        XCTAssertEqual(room(XrayBandSites(top: .sidebar, bottom: .left), true), XrayRoom(edge: .leading, length: full),
                       "the sidebar's band takes no pane-area room")
        XCTAssertEqual(room(XrayBandSites(top: .right, bottom: .right), true), XrayRoom(edge: .trailing, length: full), "stacked: one room")
        let r = CGRect(x: 300, y: 30, width: 1000, height: 800)
        XCTAssertEqual(XrayRoom(leading: 100, trailing: 200, bottom: 300).inset(r), CGRect(x: 400, y: 30, width: 700, height: 500))
        let bottomPad = XrayDock.drawerInsets(.bottom, sites: XrayBandSites(top: .right, bottom: .bottom), room: corner, width: 1200)
        XCTAssertEqual(bottomPad.trailing, corner.trailing, "the bottom drawer ends at the right room")
        XCTAssertEqual(bottomPad.leading, 0)
        let rightPad = XrayDock.drawerInsets(.right, sites: XrayBandSites(top: .left, bottom: .right), room: sides, width: 1200)
        XCTAssertEqual(rightPad.leading, 600, "both sides: the right drawer in its half")
        XCTAssertEqual(XrayDock.drawerInsets(.right, sites: XrayBandSites(top: .right, bottom: .bottom), room: corner, width: 1200).leading, 0)
    }
}

extension XrayRemoteChipTests {
    /// #2483: the bands on two sites of the pane area at once (left and right, then right and the bottom, then the bottom
    /// band in the sidebar): each band's drawer on its edge, the terminal between them, the same terminal view throughout.
    /// The pane under a Full sidebar (xraySidebarFull). Mutant 2483-dock-one-drawer (XrayDrawers draws the primary slot
    /// only) fails "the bottom band on the right".
    func testXrayBandPlacementTwoSitesAtOnce() async throws {
        let restore = XrayPlacementTests.saved()
        defer { restore(); AgentPaneArea.probe = nil }
        XrayPanels.shared.placement = .right
        try await withDocked(true) {
            try await withSeams([1, 78, 0], FakeRun()) {
                try await window { win, m in
                    final class Seen { var term: CGRect?; var top: CGRect?; var bottom: CGRect? }
                    let seen = Seen()
                    AgentPaneArea.probe = { k, _, r in
                        switch k {
                        case "terminal": seen.term = r
                        case "xray-top": seen.top = r
                        case "xray-bottom": seen.bottom = r
                        default: break
                        }
                    }
                    let host = NSHostingView(rootView: AgentDetailView(model: m, transcript: m.transcript, scrolls: false)
                        .environment(\.agentPaneID, m.layout.focused).environment(\.xraySidebarFull, true)
                        .coordinateSpace(.named(agentPaneAreaSpace)).frame(width: 1000, height: 600))
                    host.frame = CGRect(x: 0, y: 0, width: 1000, height: 600)
                    win.contentView = host
                    defer { AgentPaneArea.probe = nil; win.contentView = nil }
                    Self.layOut(host, until: { seen.term != nil && m.terminal.view != nil })
                    XCTAssertTrue(win.toggleXray(), "the drawer opens")
                    Self.layOut(host, until: { (seen.term?.width ?? 1000) < 999 })
                    let (view, box) = Self.terminalViews(m)
                    XCTAssertTrue(view != nil && box != nil, "control: the terminal is mounted")
                    let tall = seen.term?.height ?? 0

                    XrayDrawerMenuItem.run(.placeBand(.top, .left))
                    Self.layOut(host, until: { (seen.term?.minX ?? 0) > 1 && (seen.term?.maxX ?? 1000) < 999
                        && (seen.top?.maxX ?? 999) <= (seen.term?.minX ?? 0) + 1 })
                    XCTAssertGreaterThan(seen.term?.minX ?? 0, 1, "left + right: a room on the leading side")
                    XCTAssertLessThan(seen.term?.maxX ?? 1000, 999, "and on the trailing side")
                    XCTAssertEqual(seen.top?.maxX ?? -9, seen.term?.minX ?? 0, accuracy: 1, "the top band on the left, beside the terminal")
                    XCTAssertEqual(seen.bottom?.minX ?? -9, seen.term?.maxX ?? 0, accuracy: 1, "the bottom band on the right")
                    XCTAssertEqual(seen.bottom?.height ?? 0, tall, accuracy: 1, "alone: the drawer's whole height")
                    XCTAssertTrue(Self.terminalViews(m).0 === view && Self.terminalViews(m).1 === box, "left + right: the same terminal view")

                    XrayPanels.shared.place(.right, band: .top)
                    XrayPanels.shared.place(.bottom, band: .bottom)
                    Self.layOut(host, until: { (seen.term?.height ?? 600) < tall - 50 && (seen.term?.minX ?? 9) < 1
                        && abs((seen.bottom?.minY ?? 0) - (seen.term?.maxY ?? -9)) < 1 })
                    XCTAssertLessThan(seen.term?.height ?? 600, tall - 50, "right + bottom: room under the terminal")
                    XCTAssertEqual(seen.bottom?.minY ?? 0, seen.term?.maxY ?? -9, accuracy: 1, "the bottom band under the terminal")
                    XCTAssertEqual(seen.bottom?.maxX ?? 0, seen.term?.maxX ?? -9, accuracy: 1, "it ends at the right drawer's room")
                    XCTAssertEqual(seen.top?.minX ?? 0, seen.term?.maxX ?? -9, accuracy: 1, "the top band on the right")
                    XCTAssertEqual(seen.top?.height ?? 0, tall, accuracy: 1, "the side drawer's full height")
                    XCTAssertTrue(Self.terminalViews(m).0 === view && Self.terminalViews(m).1 === box, "right + bottom: the same terminal view")

                    XrayPanels.shared.place(.sidebar, band: .bottom)
                    Self.layOut(host, until: { abs((seen.term?.height ?? 0) - tall) < 1 })
                    seen.bottom = nil
                    Self.pump(host)
                    XCTAssertEqual(seen.term?.height ?? 0, tall, accuracy: 1, "the bottom band in the sidebar: the full height")
                    XCTAssertTrue(seen.bottom == nil, "the pane area builds no bottom band")
                    XCTAssertTrue(Self.terminalViews(m).0 === view && Self.terminalViews(m).1 === box, "the same terminal view")
                }
            }
        }
    }

    /// #2483: the sidebar's dock draws only the band placed there, at the dock's whole size: the bottom band alone when
    /// it is the one in the sidebar, the top band alone when the bottom is elsewhere. Mutant 2483-sidebar-slot (the dock
    /// always draws the primary slot) fails "the bottom band alone".
    func testXrayBandPlacementSidebarDockDrawsItsBandOnly() async throws {
        let restore = XrayPlacementTests.saved()
        defer { restore(); AgentPaneArea.probe = nil }
        Preferences.xraySidebarFraction = nil
        XraySplit.sidebar.reset()
        try await withSeams([1, 78, 0], FakeRun()) {
            try await window { win, m in
                final class Seen { var drawer: CGRect?; var top: CGRect?; var bottom: CGRect? }
                let seen = Seen()
                AgentPaneArea.probe = { k, _, r in
                    switch k {
                    case "xray": seen.drawer = r
                    case "xray-top": seen.top = r
                    case "xray-bottom": seen.bottom = r
                    default: break
                    }
                }
                XCTAssertTrue(win.toggleXray(), "the drawer opens")
                let pane = m.layout.focused, target = XrayTarget.of(m.selectedRow)
                XrayPanels.shared.placement = .right
                XrayPanels.shared.place(.sidebar, band: .bottom)
                let host = NSHostingView(rootView: VStack(spacing: 0) {
                    Color.clear.frame(maxHeight: .infinity)
                    XraySidebarDock(pane: pane, target: target, total: 600)
                }.environment(\.agentPaneID, pane).coordinateSpace(.named(agentPaneAreaSpace)).frame(width: 290, height: 600))
                host.frame = CGRect(x: 0, y: 0, width: 290, height: 600)
                win.contentView = host
                defer { AgentPaneArea.probe = nil; win.contentView = nil }
                Self.layOut(host, until: { seen.drawer != nil && seen.bottom != nil })
                Self.pump(host)
                let d = try XCTUnwrap(seen.drawer, "the dock draws")
                XCTAssertEqual(d.height, 200, accuracy: 1, "a third of the sidebar")
                XCTAssertTrue(seen.top == nil, "the bottom band alone: no top band built")
                XCTAssertEqual(seen.bottom?.height ?? 0, d.height, accuracy: 0.5, "the bottom band fills the dock")
                XrayPanels.shared.placement = .right
                XrayPanels.shared.place(.sidebar, band: .top)
                Self.layOut(host, until: { seen.top != nil })
                seen.bottom = nil
                Self.pump(host)
                XCTAssertEqual(seen.top?.height ?? 0, d.height, accuracy: 0.5, "the top band fills the dock")
                XCTAssertTrue(seen.bottom == nil, "the bottom band is on the right: not here")
            }
        }
    }
}
