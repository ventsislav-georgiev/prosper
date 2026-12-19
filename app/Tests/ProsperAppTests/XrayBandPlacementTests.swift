import AppKit
import Carbon
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperDCH
import ProsperShortcuts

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

    /// #2488 (operator 2026-12-08: "simplify these names and remove the repetion"): per band (top first) a disabled header
    /// (its name, its tabs as help), Show (ticked while shown), then Right, Bottom, Left, Sidebar (the stored one checked);
    /// no band's text repeated on its items. Mutant 2483-menu-band-checked (a band's checkmark on the other band's
    /// placement) fails the checks; mutant 2488-menu-show-checked (Show ticked while hidden) fails them too.
    func testXrayBandPlacementMenuItemsPerBand() {
        let items = XrayDrawerMenuItem.items(top: .left, bottom: .sidebar, hidden: .top)
        XCTAssertEqual(items.map(\.title), ["Context", "Show", "Right", "Bottom", "Left", "Sidebar", "Quake",
                                            "Activity", "Show", "Right", "Bottom", "Left", "Sidebar", "Quake"])
        XCTAssertEqual(items.map(\.checked), [false, false, false, false, true, false, false, false, true, false, false, false, true, false])
        XCTAssertEqual(items.map(\.enabled), [false, true, true, true, true, true, true, false, true, true, true, true, true, true],
                       "every item enabled but the headers: the last band's hide closes the drawer")
        XCTAssertEqual(items.filter { $0.verb == nil }.map(\.band), [.top, .bottom], "one header per band")
        XCTAssertEqual(items.compactMap(\.help), ["Tasks \u{00B7} Memory \u{00B7} Prompts \u{00B7} Search \u{00B7} Refs",
                                                  "PRs \u{00B7} Questions \u{00B7} Schedules \u{00B7} Agents \u{00B7} Shells"],
                       "the tabs on the headers alone")
        XCTAssertEqual(items.first { $0.title == "Right" }?.verb, .placeBand(.top, .right))
        XCTAssertEqual(items.first { $0.band == .bottom && $0.title == "Show" }?.verb, .toggle(.bottom))
        XCTAssertEqual(items.last?.verb, .placeBand(.bottom, .quake))   // #2521: Quake last
        XCTAssertEqual(Set(items.map(\.id)).count, items.count, "ids unique")
        XCTAssertFalse(items.contains { $0.verb != nil && ($0.title.contains("Context") || $0.title.contains("Activity")
                                                          || $0.title.contains("band") || $0.title.contains("Dock")) },
                       "no band name or dock word repeated on the items")
        XCTAssertEqual(XrayDrawerMenuItem.items(top: .right, bottom: .right, hidden: nil).filter { $0.title == "Show" }.map(\.checked),
                       [true, true])
    }

    /// #2488: the bands are named Context and Activity (the tabs keep theirs); each band's key in its help.
    func testXrayBandNamesAndKeys() {
        XCTAssertEqual(XrayBand.allCases.map(\.name), ["Context", "Activity"])
        XCTAssertEqual(XrayBand.allCases.map { $0.shortcut ?? "" },
                       ["\u{21E7}\u{2318}X, \u{21E7}\u{2318}` for both bands", "\u{21E7}\u{2318}Z, \u{21E7}\u{2318}` for both bands"])
        XCTAssertEqual(XrayLayoutRow.rows(top: .right, bottom: .right, hidden: nil).map(\.band.name), ["Context", "Activity"])
    }

    /// #2488: a band's key from the drawer and the hidden band: closed opens with the band alone; shown with the other
    /// hides; the last shown closes; hidden shows. Mutant 2488-key-last-hides (the last band's key hides instead of
    /// closing) fails "the last band shown: closes".
    func testXrayBandKeyStep() {
        for b in XrayBand.allCases {
            for h in [nil, XrayBand.top, .bottom] {
                XCTAssertEqual(XrayBandKeyStep.of(b, drawerOpen: false, hidden: h), .openAlone, "closed: \(b) \(String(describing: h))")
            }
            XCTAssertEqual(XrayBandKeyStep.of(b, drawerOpen: true, hidden: nil), .hide, "both shown: \(b) hides")
            XCTAssertEqual(XrayBandKeyStep.of(b, drawerOpen: true, hidden: b.other), .close, "the last band shown: closes")
            XCTAssertEqual(XrayBandKeyStep.of(b, drawerOpen: true, hidden: b), .show, "hidden: \(b) shows")
        }
    }

    /// #2488: the X's help names its band and that band's key; the drawer's X (both bands) no key. Mutant
    /// 2488-x-help-band (the help names the top's key for both) fails "Activity's key".
    func testXrayCloseButtonHelpNamesTheBandAndItsKey() {
        XCTAssertEqual(XrayCloseButton.help(.top, hidden: nil), "Hide Context (\u{21E7}\u{2318}X, \u{21E7}\u{2318}` for both bands)")
        XCTAssertEqual(XrayCloseButton.help(.bottom, hidden: nil), "Hide Activity (\u{21E7}\u{2318}Z, \u{21E7}\u{2318}` for both bands)", "Activity's key")
        XCTAssertEqual(XrayCloseButton.help(.bottom, hidden: .top), "Close X-ray (\u{21E7}\u{2318}Z, \u{21E7}\u{2318}` for both bands)", "the last band shown")
        XCTAssertEqual(XrayCloseButton.help(.top, hidden: .bottom), "Close X-ray (\u{21E7}\u{2318}X, \u{21E7}\u{2318}` for both bands)")
        XCTAssertEqual(XrayCloseButton.help(nil, hidden: nil), "Close X-ray (\u{21E7}\u{2318}`)", "#2533: the both-bands key, the default")
    }

    /// #2524: the help names the STORED keys, read at render time: a rebind of each band's key and of the both-bands key
    /// changes the text with no relaunch; an unset key drops out (never a blank glyph). Raw defaults objects are put back
    /// (absent stays absent). Mutants in scripts/mutants/lists/2524.json.
    func testXrayBandHelpFollowsTheStoredDrawerKeys() {
        let raw = AgentsDrawerChord.allCases.map { (ShortcutStore.drawerKey($0), Preferences.defaults.object(forKey: ShortcutStore.drawerKey($0))) }
        defer { for (k, v) in raw { if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) } } }
        for c in AgentsDrawerChord.allCases { ShortcutStore.resetDrawerCombo(c) }
        let mods = UInt32(cmdKey | controlKey)
        XCTAssertEqual(XrayBand.top.shortcut, "\u{21E7}\u{2318}X, \u{21E7}\u{2318}` for both bands", "control: the defaults")
        // the Context band's key rebound (Control-Command-K): only the Context text changes
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 40, carbonModifiers: mods, display: ""), for: .context)
        XCTAssertEqual(XrayBand.top.shortcut, "\u{2303}\u{2318}K, \u{21E7}\u{2318}` for both bands", "stored label read: Context")
        XCTAssertEqual(XrayBand.bottom.shortcut, "\u{21E7}\u{2318}Z, \u{21E7}\u{2318}` for both bands", "Activity unchanged")
        XCTAssertEqual(XrayCloseButton.help(.top, hidden: nil), "Hide Context (\u{2303}\u{2318}K, \u{21E7}\u{2318}` for both bands)")
        // the Activity band's key rebound
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 38, carbonModifiers: mods, display: ""), for: .activity)
        XCTAssertEqual(XrayBand.bottom.shortcut, "\u{2303}\u{2318}J, \u{21E7}\u{2318}` for both bands", "stored label read: Activity")
        XCTAssertEqual(XrayCloseButton.help(.bottom, hidden: .top), "Close X-ray (\u{2303}\u{2318}J, \u{21E7}\u{2318}` for both bands)")
        // the both-bands key rebound: named in both bands' text
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 37, carbonModifiers: mods, display: ""), for: .both)
        XCTAssertEqual(XrayBand.top.shortcut, "\u{2303}\u{2318}K, \u{2303}\u{2318}L for both bands", "both-bands key named, stored")
        XCTAssertEqual(XrayBand.bottom.shortcut, "\u{2303}\u{2318}J, \u{2303}\u{2318}L for both bands")
        // the both-bands key cleared: drops out
        ShortcutStore.setDrawerCombo(unsetKeyCombo, for: .both)
        XCTAssertEqual(XrayBand.top.shortcut, "\u{2303}\u{2318}K", "unset both-bands key dropped")
        XCTAssertEqual(XrayCloseButton.help(.bottom, hidden: nil), "Hide Activity (\u{2303}\u{2318}J)")
        // a band's own key cleared: drops out, the both-bands key stays
        ShortcutStore.resetDrawerCombo(.both)
        ShortcutStore.setDrawerCombo(unsetKeyCombo, for: .context)
        XCTAssertEqual(XrayBand.top.shortcut, "\u{21E7}\u{2318}` for both bands", "unset band key dropped")
        // everything cleared: no parentheses, no blank glyph
        ShortcutStore.setDrawerCombo(unsetKeyCombo, for: .both)
        XCTAssertTrue(XrayBand.top.shortcut == nil, "nothing set: no text")
        XCTAssertEqual(XrayCloseButton.help(.top, hidden: nil), "Hide Context")
        XCTAssertEqual(XrayCloseButton.help(.top, hidden: .bottom), "Close X-ray")
    }

    /// #2533 (n2): the drawer's X with both bands shown names the STORED both-bands key (the chord that closes it from that
    /// state), read at render time; unset: no key, no parentheses. Mutant 2533-close-fixed (the nil-band help is the fixed
    /// "Close X-ray") fails the default and rebound rows. Mutants in scripts/mutants/lists/2533.json.
    func testXrayCloseButtonBothBandsHelpNamesTheStoredBothKey() {
        let raw = AgentsDrawerChord.allCases.map { (ShortcutStore.drawerKey($0), Preferences.defaults.object(forKey: ShortcutStore.drawerKey($0))) }
        defer { for (k, v) in raw { if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) } } }
        for c in AgentsDrawerChord.allCases { ShortcutStore.resetDrawerCombo(c) }
        XCTAssertEqual(XrayCloseButton.help(nil, hidden: nil), "Close X-ray (\u{21E7}\u{2318}`)", "the default both-bands key")
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 37, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .both)
        XCTAssertEqual(XrayCloseButton.help(nil, hidden: nil), "Close X-ray (\u{2303}\u{2318}L)", "rebound: the stored key")
        // the Context key rebound does not leak into the both-bands X
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .context)
        XCTAssertEqual(XrayCloseButton.help(nil, hidden: nil), "Close X-ray (\u{2303}\u{2318}L)", "only the both-bands key")
        ShortcutStore.setDrawerCombo(unsetKeyCombo, for: .both)
        XCTAssertEqual(XrayCloseButton.help(nil, hidden: nil), "Close X-ray", "unset: no key, no parentheses")
    }

    /// #2533 (n1): the pane X-ray button's tooltip names the STORED Context key, read at each call; unset: no key. Mutant
    /// 2533-pane-fixed (the fixed "X-ray (shift-command-X)") fails the rebound and unset rows.
    func testAgentXrayButtonHelpNamesTheStoredContextKey() {
        let raw = AgentsDrawerChord.allCases.map { (ShortcutStore.drawerKey($0), Preferences.defaults.object(forKey: ShortcutStore.drawerKey($0))) }
        defer { for (k, v) in raw { if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) } } }
        for c in AgentsDrawerChord.allCases { ShortcutStore.resetDrawerCombo(c) }
        XCTAssertEqual(AgentXrayButton.help, "X-ray (\u{21E7}\u{2318}X)", "the default Context key")
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 40, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .context)
        XCTAssertEqual(AgentXrayButton.help, "X-ray (\u{2303}\u{2318}K)", "rebound: the stored key")
        // the Activity and both-bands keys are not the pane button's
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 38, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .activity)
        ShortcutStore.setDrawerCombo(KeyCombo(keyCode: 37, carbonModifiers: UInt32(cmdKey | controlKey), display: ""), for: .both)
        XCTAssertEqual(AgentXrayButton.help, "X-ray (\u{2303}\u{2318}K)", "only the Context key")
        ShortcutStore.setDrawerCombo(unsetKeyCombo, for: .context)
        XCTAssertEqual(AgentXrayButton.help, "X-ray", "unset: no key, no parentheses")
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

    // MARK: - #2486 (phase 2)

    /// The ⌄ button's popover: a row per band (top first), shown unless hidden, its four docks in the operator's order
    /// (Right, Left, Bottom, Sidebar), its own stored one checked. Mutant 2486-popover-checked (a row checks the other
    /// band's placement) fails "PRs: Sidebar checked".
    func testXrayLayoutPopoverRowsPerBand() {
        let rows = XrayLayoutRow.rows(top: .left, bottom: .sidebar, hidden: .top)
        XCTAssertEqual(rows.map(\.band), [.top, .bottom])
        XCTAssertEqual(rows.map(\.shown), [false, true], "the hidden band's switch is off")
        XCTAssertEqual(rows.first?.docks.map(\.placement), [.right, .left, .bottom, .sidebar, .quake])   // #2521
        XCTAssertEqual(rows.first?.docks.map(\.checked), [false, true, false, false, false], "Tasks: Left checked")
        XCTAssertEqual(rows.last?.docks.map(\.checked), [false, false, false, true, false], "PRs: Sidebar checked")
        XCTAssertEqual(XrayLayoutRow.rows(top: .right, bottom: .right, hidden: nil).map(\.shown), [true, true])
        XCTAssertEqual(XrayPlacement.allCases.map(\.short), ["Right", "Bottom", "Left", "Sidebar", "Quake"])
    }

    /// A pick in the popover applies at once through the menu's path and keeps it open (a dock, a band's hide or show);
    /// only hiding the last band shown closes the drawer, and that pick alone reports the popover closed. QA n1: hiding
    /// the band whose header holds the button reports it closed too (it would float on a hidden header). Mutant
    /// 2486-popover-dismiss (apply reports closed for every toggle) fails "a hide keeps it open"; mutant
    /// 2486-popover-anchor (the anchor ignored) fails "its own header's band hidden: dismissed".
    func testXrayLayoutPopoverPickKeepsItOpen() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        for k in XrayPlacementTests.keys { Preferences.defaults.removeObject(forKey: k) }
        final class Closed { var n = 0 }
        let p = XrayPanels.shared, b = XrayBottomPane(), closed = Closed()
        p.placement = .right
        XCTAssertTrue(XrayLayoutRow.apply(.placeBand(.bottom, .left), bottom: b, close: { closed.n += 1 }), "a dock keeps it open")
        XCTAssertEqual(p.bottomPlacement, .left, "applied at once")
        XCTAssertEqual(p.topPlacement, .right)
        XCTAssertTrue(XrayLayoutRow.apply(.toggle(.bottom), bottom: b, close: { closed.n += 1 }), "a hide keeps it open")
        XCTAssertEqual(b.hiddenBand, .bottom)
        XCTAssertTrue(XrayLayoutRow.apply(.toggle(.bottom), bottom: b, close: { closed.n += 1 }), "a show keeps it open")
        XCTAssertTrue(b.hiddenBand == nil)
        XCTAssertTrue(XrayLayoutRow.apply(.toggle(.top), bottom: b, close: { closed.n += 1 }))
        XCTAssertEqual(closed.n, 0, "no close while one band shows")
        XCTAssertFalse(XrayLayoutRow.apply(.toggle(.bottom), bottom: b, close: { closed.n += 1 }), "the last band: closed")
        XCTAssertEqual(closed.n, 1, "the drawer closed")
        XCTAssertEqual(b.hiddenBand, .top, "the bottom stays shown for the next open")
        b.setHidden(.top, false)
        XCTAssertTrue(XrayLayoutRow.apply(.toggle(.bottom), bottom: b, anchor: .top, close: { closed.n += 1 }),
                      "the Tasks header's popover: hiding PRs keeps it open")
        b.setHidden(.bottom, false)
        XCTAssertFalse(XrayLayoutRow.apply(.toggle(.top), bottom: b, anchor: .top, close: { closed.n += 1 }),
                       "its own header's band hidden: dismissed")
        XCTAssertEqual(b.hiddenBand, .top, "the band is hidden all the same")
        XCTAssertEqual(closed.n, 1, "the drawer stays open")
    }

    /// A band's own X hides that band alone; the last band shown closes the drawer; the drawer's X (both bands in it)
    /// closes it. Mutant 2486-x-closes (press closes for every band) fails "the PRs X hides the PRs band".
    func testXrayCloseButtonHidesItsBandOnly() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        for k in XrayPlacementTests.keys { Preferences.defaults.removeObject(forKey: k) }
        final class Closed { var n = 0 }
        let b = XrayBottomPane(), closed = Closed()
        XCTAssertFalse(XrayCloseButton.closes(.bottom, hidden: nil))
        XCTAssertTrue(XrayCloseButton.closes(.bottom, hidden: .top), "the last band shown")
        XCTAssertTrue(XrayCloseButton.closes(nil, hidden: nil), "the drawer's X")
        XrayCloseButton.press(.bottom, bottom: b, close: { closed.n += 1 })
        XCTAssertEqual(b.hiddenBand, .bottom, "the PRs X hides the PRs band")
        XCTAssertEqual(closed.n, 0, "the drawer stays")
        XrayCloseButton.press(.top, bottom: b, close: { closed.n += 1 })
        XCTAssertEqual(closed.n, 1, "the last band's X closes the drawer")
        XCTAssertEqual(b.hiddenBand, .bottom)
        b.setHidden(.bottom, false)
        XrayCloseButton.press(.top, bottom: b, close: { closed.n += 1 })
        XCTAssertEqual(b.hiddenBand, .top, "the Tasks X hides the Tasks band")
        XrayCloseButton.press(nil, bottom: b, close: { closed.n += 1 })
        XCTAssertEqual(closed.n, 2, "the drawer's X closes")
    }

    /// One width per band: a Mac with only the shared width reads it for both; each band's drag writes its own key;
    /// a top write while apart pins a bottom never set; the bottom's reset stores the standard; outside data on the
    /// bottom's key reads as unset. Mutant 2486-width-shared-key (the bottom writes the shared key) fails "the bottom's own
    /// key"; mutant 2486-width-pin (no pin) fails "pinned"; mutant 2486-pin-stale (the pin takes the shared key's value,
    /// QA F1) fails "pinned: the width it shows".
    func testXrayDrawerWidthPerBand() {
        let restore = XrayPlacementTests.saved()
        let d = Preferences.defaults, legacy = d.object(forKey: "xrayDrawerWidth")
        defer {
            restore()
            if let legacy { d.set(legacy, forKey: "xrayDrawerWidth") } else { d.removeObject(forKey: "xrayDrawerWidth") }
        }
        for k in XrayPlacementTests.keys + ["xrayDrawerWidth"] { d.removeObject(forKey: k) }
        d.set(560.0, forKey: "xrayDrawerWidth")
        XCTAssertEqual(XrayDrawerWidth(.bottom).points, 560, accuracy: 0.001, "unset: the shared width, nothing moves")
        XCTAssertEqual(XrayDrawerWidth(.top).points, 560, accuracy: 0.001)
        let bw = XrayDrawerWidth(.bottom)
        bw.dragged(by: 100, offered: 2000, scale: 1)
        bw.ended()
        XCTAssertEqual(d.double(forKey: "xrayDrawerWidthBottom"), 460, accuracy: 0.001, "the bottom's own key")
        XCTAssertEqual(d.double(forKey: "xrayDrawerWidth"), 560, accuracy: 0.001, "the top's untouched")
        let tw = XrayDrawerWidth(.top)
        tw.dragged(by: -40, offered: 2000, scale: 1)
        tw.ended()
        XCTAssertEqual(d.double(forKey: "xrayDrawerWidth"), 600, accuracy: 0.001, "the top's own key")
        XCTAssertEqual(XrayDrawerWidth(.bottom).points, 460, accuracy: 0.001, "the bottom keeps its own")

        d.removeObject(forKey: "xrayDrawerWidthBottom")
        XrayPanels.shared.placement = .right
        XrayPanels.shared.place(.left, band: .top)
        XCTAssertTrue(XrayBottomPane.shared.apart, "control: apart")
        let shown = XrayDrawerWidth(.bottom), top = XrayDrawerWidth(.top, bottom: shown)
        XCTAssertEqual(shown.points, 600, accuracy: 0.001, "control: the PRs drawer shows 600")
        d.set(640.0, forKey: "xrayDrawerWidth")   // the shared key no longer what the PRs drawer shows
        top.dragged(by: 100, offered: 2000, scale: 1)
        top.ended()
        XCTAssertEqual(d.double(forKey: "xrayDrawerWidthBottom"), 600, accuracy: 0.001, "pinned: the width it shows")
        XCTAssertEqual(shown.points, 600, accuracy: 0.001, "the PRs drawer unchanged")
        XCTAssertEqual(d.double(forKey: "xrayDrawerWidth"), 500, accuracy: 0.001, "control: the Tasks width written")
        bw.reset()
        XCTAssertEqual(d.double(forKey: "xrayDrawerWidthBottom"), Double(XrayDrawerWidth.standard), accuracy: 0.001,
                       "the bottom's reset: the standard, not the top's")
        for bad: Any in ["wide", true, -5.0, Double.nan] {
            d.set(bad, forKey: "xrayDrawerWidthBottom")
            XCTAssertEqual(Preferences.xrayBandWidth(.bottom) ?? 0, 500, accuracy: 0.001, "\(bad) reads as unset: the shared width")
        }
    }

    /// Each side drawer takes its own band's width (the apart one the bottom's, the primary the top's, or the bottom's
    /// while the top is hidden and the bands are drawn apart; QA F1: one stacked drawer always the top's) and the dock
    /// makes each side's room from it. Mutant 2486-room-one-width (room ignores bottomWidth) fails "the right room from
    /// the PRs width"; 2486-hidden-stacked (the bottom's whenever the top is hidden) fails "stacked, Tasks hidden";
    /// 2486-hidden-apart (the top's whenever the top is hidden) fails "apart, Tasks hidden"; 2486-hidden-apart-sites
    /// (`topHiddenApart` without the sites compared) fails "stacked, Tasks hidden".
    func testXrayDrawerWidthRoomPerSide() {
        let sides = XrayBandSites(top: .left, bottom: .right)
        let of = { (t: XrayPlacement, b: XrayPlacement, h: XrayBand?) in
            XrayBandSites.of(top: t, bottom: b, hidden: h, sidebarFull: true)
        }
        XCTAssertEqual(sides.widthBand(at: .left), .top)
        XCTAssertEqual(sides.widthBand(at: .right), .bottom, "the apart drawer: the PRs width")
        XCTAssertEqual(of(.left, .right, .top).widthBand(at: .right), .bottom, "apart, Tasks hidden: the PRs drawer's own")
        XCTAssertEqual(of(.right, .right, nil).widthBand(at: .right), .top, "stacked: the Tasks width")
        XCTAssertEqual(of(.right, .right, .top).widthBand(at: .right), .top, "stacked, Tasks hidden: the Tasks width")
        XCTAssertEqual(of(.right, .right, .bottom).widthBand(at: .right), .top, "stacked, PRs hidden: the Tasks width")
        XCTAssertEqual(of(.left, .right, .bottom).widthBand(at: .left), .top, "apart, PRs hidden: the Tasks drawer's own")
        let size = CGSize(width: 2000, height: 900)
        let r = XrayDock.room(sides, open: true, docked: true, width: 480, bottomWidth: 340, split: XraySplit.standard, size: size)
        let left = XrayDock.inset(open: true, docked: true, settled: 480, offered: 1000)
        let right = XrayDock.inset(open: true, docked: true, settled: 340, offered: 1000)
        XCTAssertNotEqual(left, right, accuracy: 1, "control: the two widths differ as drawn")
        XCTAssertEqual(r.leading, left, accuracy: 0.5, "the left room from the Tasks width")
        XCTAssertEqual(r.trailing, right, accuracy: 0.5, "the right room from the PRs width")
        XCTAssertEqual(XrayDrawerWidth.of(.bottom) === XrayDrawerWidth.bottomBand && XrayDrawerWidth.of(.top) === XrayDrawerWidth.shared, true)
    }

    /// QA F1 (q1373): nothing stored (both 480); a Tasks resize to 600 with the bands together moves the PRs width with it
    /// (in memory; its key stays unset, so the next launch reads the same); hiding Tasks in the one stacked drawer, and
    /// showing it again, keeps the drawer's width and room; apart after that, the PRs drawer shows the followed width;
    /// the first Tasks resize while apart pins the width it shows; once set, the PRs width no longer follows. Mutant
    /// 2486-follow-off (no follow) fails "the PRs width follows"; 2486-pin-apart-flip (pin and follow swapped) fails "the
    /// PRs width follows"; 2486-follow-gate (the bottom's own key ignored) fails "set: the PRs width keeps its own".
    func testXrayDrawerWidthBottomFollowsTopUntilSet() {
        let restore = XrayPlacementTests.saved()
        let d = Preferences.defaults, legacy = d.object(forKey: "xrayDrawerWidth")
        defer {
            restore()
            if let legacy { d.set(legacy, forKey: "xrayDrawerWidth") } else { d.removeObject(forKey: "xrayDrawerWidth") }
        }
        for k in XrayPlacementTests.keys + ["xrayDrawerWidth"] { d.removeObject(forKey: k) }
        let p = XrayPanels.shared
        p.placement = .right
        XCTAssertFalse(XrayBottomPane.shared.apart, "control: together")
        let bw = XrayDrawerWidth(.bottom), tw = XrayDrawerWidth(.top, bottom: bw)
        XCTAssertEqual(bw.points, XrayDrawerWidth.standard, accuracy: 0.001, "control: nothing stored")
        tw.dragged(by: -120, offered: 2000, scale: 1)
        tw.ended()
        XCTAssertEqual(tw.points, 600, accuracy: 0.001, "control: the Tasks width")
        XCTAssertEqual(bw.points, 600, accuracy: 0.001, "the PRs width follows")
        XCTAssertTrue(d.object(forKey: "xrayDrawerWidthBottom") == nil, "its key stays unset")
        XCTAssertEqual(Preferences.xrayBandWidth(.bottom) ?? 0, 600, accuracy: 0.001, "the next launch reads the same")
        tw.reset()
        XCTAssertEqual(bw.points, XrayDrawerWidth.standard, accuracy: 0.001, "a Tasks reset: followed too")
        tw.dragged(by: -120, offered: 2000, scale: 1)
        tw.ended()

        // the one stacked drawer: its width band and its room, Tasks shown, hidden, shown again (a stale PRs width: 340)
        let size = CGSize(width: 2000, height: 900)
        let rooms = [nil, XrayBand.top, nil].map { h -> CGFloat in
            let s = XrayBandSites.of(top: .right, bottom: .right, hidden: h, sidebarFull: true)
            XCTAssertEqual(s.widthBand(at: s.primary ?? .left), .top, "stacked: the Tasks width (\(String(describing: h)))")
            return XrayDock.room(s, open: true, docked: true, width: tw.settled, bottomWidth: 340, split: XraySplit.standard,
                                 size: size).trailing
        }
        XCTAssertEqual(rooms.first ?? 0, XrayDock.inset(open: true, docked: true, settled: 600, offered: 2000), accuracy: 0.5,
                       "control: the room from the Tasks width")
        XCTAssertEqual(Set(rooms).count, 1, "hiding and showing Tasks keeps the room")

        p.place(.left, band: .bottom)
        XCTAssertTrue(XrayBottomPane.shared.apart, "control: apart")
        let apart = XrayBandSites.of(top: p.topPlacement, bottom: p.bottomPlacement, hidden: nil, sidebarFull: true)
        XCTAssertEqual(apart.widthBand(at: .left), .bottom, "control: the PRs drawer takes the bottom's")
        XCTAssertEqual(bw.points, 600, accuracy: 0.001, "apart: the PRs drawer shows the followed width")
        tw.dragged(by: 100, offered: 2000, scale: 1)
        tw.ended()
        XCTAssertEqual(d.double(forKey: "xrayDrawerWidthBottom"), 600, accuracy: 0.001, "pinned: the width it shows")
        XCTAssertEqual(bw.points, 600, accuracy: 0.001, "the PRs drawer keeps it")
        p.place(.right, band: .bottom)
        XCTAssertFalse(XrayBottomPane.shared.apart, "control: together again")
        tw.dragged(by: -200, offered: 2000, scale: 1)
        tw.ended()
        XCTAssertEqual(bw.points, 600, accuracy: 0.001, "set: the PRs width keeps its own")
    }

    /// n1: a band placed in the sidebar while the window shows no Full sidebar is drawn right, stacked with the other:
    /// together, as plain stacked (the fold buttons there, folds honoured, a drag to the strip folds); the Full sidebar
    /// back, apart again. Mutant 2486-apart-stored (apart from the stored placements again) fails "fallback: together".
    func testXrayBandPlacementFallbackStackedFoldsAsStacked() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        for k in XrayPlacementTests.keys { Preferences.defaults.removeObject(forKey: k) }
        let p = XrayPanels.shared, b = XrayBottomPane()
        p.place(.right, band: nil, bottom: b)
        p.setSidebarFull(false, bottom: b)
        p.place(.sidebar, band: .top, bottom: b)
        XCTAssertEqual(p.topPlacement, .sidebar, "control: stored apart")
        XCTAssertFalse(b.apart, "fallback: together")
        b.fold(top: false, true)
        XCTAssertTrue(b.collapsed, "the bottom folds as stacked")
        b.reset()
        b.dragged(by: 10_000, in: 600)
        b.ended()
        XCTAssertTrue(b.collapsed, "a drag to the strip folds (no snap back)")
        XCTAssertEqual(b.drawn(b.fraction, in: 600), XrayBottomPane.strip, accuracy: 0.5, "the strip alone")
        p.setSidebarFull(true, bottom: b)
        XCTAssertTrue(b.apart, "the Full sidebar: apart")
        XCTAssertFalse(b.collapsed, "apart: unfolded")
    }

    /// n2: saved() puts each band back on its own placement (a run begun apart ends apart). Mutant 2486-saved-one (the
    /// restore sets both to the top's) fails "the bottom back on its own".
    func testXrayPlacementSavedRestoresEachBand() {
        let outer = XrayPlacementTests.saved()
        defer { outer() }
        let p = XrayPanels.shared
        p.place(.left, band: .top)
        p.place(.right, band: .bottom)
        let restore = XrayPlacementTests.saved()
        p.placement = .bottom
        restore()
        XCTAssertEqual(p.topPlacement, .left)
        XCTAssertEqual(p.bottomPlacement, .right, "the bottom back on its own")
    }

    /// n3: placing a band where it already is (and stored) publishes nothing. Mutant 2486-place-republish (no early
    /// return) fails "no publish".
    func testXrayPlaceUnchangedPublishesNothing() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        let p = XrayPanels.shared
        p.placement = .left   // both left, stored as the one value
        final class Count { var n = 0 }
        let c = Count()
        let sub = p.objectWillChange.sink { _ in c.n += 1 }
        defer { sub.cancel() }
        p.place(.left, band: .top)
        p.place(.left, band: .bottom)
        p.placement = .left
        XCTAssertEqual(c.n, 0, "no publish for an unchanged placement")
        p.place(.right, band: .bottom)
        XCTAssertGreaterThan(c.n, 0, "control: a change publishes")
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
