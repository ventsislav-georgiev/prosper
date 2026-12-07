import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2457 (drawer docking, phase A): the drawer's placement (right, sidebar), the header menu's dock choices and band
/// checkboxes (never both bands hidden), the sidebar dock's height (1/3 unless dragged, clamped). Offscreen only: pure
/// seams and never-shown windows; every setting in the XCTest scratch defaults, put back after; no menu is opened.
@MainActor
final class XrayPlacementTests: XCTestCase {
    static let keys = ["xrayPlacement", "xrayHiddenBand", "xraySidebarFraction", "xrayBottomFraction", "xrayTopCollapsed"]

    /// The keys as they are now; the closure puts them back (and the shared models' state with them).
    static func saved() -> @MainActor () -> Void {
        let d = Preferences.defaults
        let values = keys.map { d.object(forKey: $0) }
        let (placement, hidden) = (XrayPanels.shared.placement, XrayBottomPane.shared.hiddenBand)
        return {
            XrayPanels.shared.placement = placement
            for b in XrayBand.allCases { XrayBottomPane.shared.setHidden(b, false) }
            if let h = hidden { XrayBottomPane.shared.setHidden(h, true) }
            for (k, v) in zip(keys, values) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
        }
    }

    override func setUp() {
        super.setUp()
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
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
        XCTAssertEqual(XraySidebarSplit().fraction, 0.5)
        Preferences.xraySidebarFraction = nil
        XCTAssertEqual(XraySidebarSplit().fraction, XraySidebarSplit.standard)
    }

    /// The menu: the two dock choices (the stored one checked), a divider's worth of order, then the two band boxes,
    /// worded as the bands are drawn; the last band shown is disabled. Mutant 2457-menu-last-band-enabled fails "disabled".
    func testXrayPlacementMenuItemsCheckmarksAndTheLastBandDisabled() {
        let top = "Show Tasks \u{00B7} Memory \u{00B7} Prompts \u{00B7} Search \u{00B7} Refs"
        let bottom = "Show PRs \u{00B7} Questions \u{00B7} Schedules \u{00B7} Agents \u{00B7} Shells"
        for p in XrayPlacement.allCases {
            let items = XrayDrawerMenuItem.items(placement: p, hidden: nil)
            XCTAssertEqual(items.map(\.title), ["Dock Right", "Dock in Sidebar", top, bottom])
            XCTAssertEqual(items.map(\.checked), [p == .right, p == .sidebar, true, true], "\(p)")
            XCTAssertEqual(items.map(\.enabled), [true, true, true, true], "\(p): both shown: either may hide")
        }
        let topHidden = XrayDrawerMenuItem.items(placement: .sidebar, hidden: .top)
        XCTAssertEqual(topHidden.map(\.checked), [false, true, false, true])
        XCTAssertEqual(topHidden.map(\.enabled), [true, true, true, false], "the bottom is the last shown: disabled")
        let bottomHidden = XrayDrawerMenuItem.items(placement: .right, hidden: .bottom)
        XCTAssertEqual(bottomHidden.map(\.checked), [true, false, true, false])
        XCTAssertEqual(bottomHidden.map(\.enabled), [true, true, false, true], "the top is the last shown: disabled")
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

    /// The menu's dock choice sets the placement, stored; the sidebar placement is drawn only with the Full sidebar.
    /// Mutant 2457-placement-switch (drawn ignores sidebarFull) fails the "hidden sidebar" line.
    func testXrayPlacementMenuSetsThePlacementAndTheSidebarNeedsFull() {
        let restore = Self.saved()
        defer { restore() }
        XrayDrawerMenuItem.run(.place(.sidebar))
        XCTAssertEqual(XrayPanels.shared.placement, .sidebar)
        XCTAssertEqual(Preferences.xrayPlacement, .sidebar, "stored")
        XrayDrawerMenuItem.run(.place(.right))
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
        let h = { (f: CGFloat, t: CGFloat) in XraySidebarSplit.height(f, in: t, minimum: 120) }
        XCTAssertEqual(XraySidebarSplit.standard, 1.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(h(XraySidebarSplit.standard, 900), 300, accuracy: 0.01, "1/3 by default")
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
        let s = XraySidebarSplit(), total: CGFloat = sz(900)
        let from = XraySidebarSplit.height(s.fraction, in: total)
        s.dragged(by: -sz(150), in: total)
        XCTAssertEqual(XraySidebarSplit.height(s.fraction, in: total), from + sz(150), accuracy: 0.5, "up: taller")
        XCTAssertTrue(Preferences.xraySidebarFraction == nil, "not stored during the drag")
        s.dragged(by: sz(5000), in: total)
        XCTAssertEqual(XraySidebarSplit.height(s.fraction, in: total), XraySidebarSplit.minimum, accuracy: 0.5, "clamped")
        s.ended()
        XCTAssertEqual(Preferences.xraySidebarFraction ?? 0, Double(s.fraction), accuracy: 1e-9, "stored at the end")
        s.reset()
        XCTAssertEqual(s.fraction, XraySidebarSplit.standard)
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
        XraySidebarSplit.shared.reset()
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
}
