import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2521 (operator 2026-12-10, Warp's Quake mode): a fifth drawer placement for Context and Activity that drops from the
/// top of the focused session's pane over it (never docked, whatever the Settings toggle says) and hides on a click away
/// or Esc. Pure rows on the models (no window shown, no event posted: the key event is built, never sent), the XCTest
/// scratch defaults put back after.
@MainActor
final class XrayQuakeTests: XCTestCase {
    static let keys = ["xrayQuakeFractionTop", "xrayQuakeFractionBottom"]

    override func setUp() {
        super.setUp()
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
    }

    /// The placements and the Quake keys as they are now; the closure puts them back.
    func saved() -> @MainActor () -> Void {
        let restore = XrayPlacementTests.saved(), d = Preferences.defaults
        let values = Self.keys.map { d.object(forKey: $0) }
        return {
            restore()
            for (k, v) in zip(Self.keys, values) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
        }
    }

    /// Quake is a dock button of both bands' rows in the layout popover (last) and an item of both bands' menus; it is
    /// drawn as stored (no fallback), on the top edge, and never a drop zone of the header drag. Mutant 2521-order (Quake
    /// left out of the popover's order) fails "both bands offer Quake".
    func testQuakeIsOfferedForBothBands() {
        let rows = XrayLayoutRow.rows(top: .quake, bottom: .right, hidden: nil)
        XCTAssertEqual(rows.map { $0.docks.contains { $0.placement == .quake } }, [true, true], "both bands offer Quake")
        XCTAssertEqual(rows.first?.docks.last?.placement, .quake, "last in the row")
        XCTAssertEqual(rows.first?.docks.first { $0.placement == .quake }?.checked, true, "Context: Quake checked")
        XCTAssertEqual(rows.last?.docks.first { $0.placement == .quake }?.checked, false)
        let items = XrayDrawerMenuItem.items(top: .right, bottom: .quake, hidden: nil)
        XCTAssertTrue(items.contains { $0.verb == .placeBand(.top, .quake) }, "Context's menu")
        XCTAssertTrue(items.contains { $0.verb == .placeBand(.bottom, .quake) && $0.checked }, "Activity's menu, checked")
        XCTAssertEqual(XrayPlacement.quake.short, "Quake")
        XCTAssertEqual(XrayPlacement.quake.edge, .top)
        XCTAssertEqual(XrayPlacement.drawn(.quake, sidebarFull: false, height: 10), .quake, "no fallback")
        let site = CGRect(x: 300, y: 30, width: 1000, height: 800)
        XCTAssertTrue(XrayDockDrag.rect(.quake, site: site, sidebar: nil) == nil, "no drop zone")
        XCTAssertFalse(XrayDockDrag.zones(site: site, sidebar: nil).contains(.quake))
    }

    /// An old stored placement decodes as before; "quake" decodes; an unknown value falls back as before (the shared
    /// value, then right).
    func testQuakeStoredPlacementDecodes() {
        let restore = saved()
        defer { restore() }
        let d = Preferences.defaults
        for k in XrayPlacementTests.keys { d.removeObject(forKey: k) }
        d.set("sidebar", forKey: "xrayPlacementTop")
        XCTAssertEqual(Preferences.xrayBandPlacement(.top), .sidebar, "an old value as before")
        Preferences.setXrayBandPlacement(.bottom, .quake)
        XCTAssertEqual(d.string(forKey: "xrayPlacementBottom"), "quake")
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .quake)
        d.set("dropdown", forKey: "xrayPlacementBottom")
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .right, "unknown: the shared value's fallback, right")
        Preferences.xrayPlacement = .quake
        XCTAssertEqual(Preferences.xrayPlacement, .quake, "the shared value round-trips")
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .quake, "unknown band value: the shared one")
    }

    /// Quake overlays the terminal with the Settings toggle on and off: not docked, no room, the content keeps its size.
    /// Right and Left still read the toggle; Bottom and the sidebar's stay docked. Mutant 2521-docked (Quake reads the
    /// toggle) fails "on: still over"; mutant 2521-room (Quake makes room as right does) fails "no room".
    func testQuakeOverlaysWithDockedOnAndOff() {
        for setting in [true, false] {
            XCTAssertFalse(XrayDrawer.docked(.quake, setting: setting, sidebar: false), setting ? "on: still over" : "off: over")
            XCTAssertEqual(XrayDrawer.docked(.right, setting: setting, sidebar: false), setting, "right reads the toggle")
            XCTAssertEqual(XrayDrawer.docked(.left, setting: setting, sidebar: false), setting, "left reads the toggle")
            XCTAssertTrue(XrayDrawer.docked(.bottom, setting: setting, sidebar: false), "the bottom always docked")
            XCTAssertTrue(XrayDrawer.docked(.sidebar, setting: setting, sidebar: true), "the sidebar's always docked")
            let size = CGSize(width: 1200, height: 800)
            XCTAssertEqual(XrayDock.room(.quake, open: true, docked: setting, width: 400, split: 0.4, size: size), XrayRoom(), "no room")
            XCTAssertEqual(XrayDock.room(XrayBandSites(top: .quake, bottom: .quake), open: true, docked: setting, width: 400,
                                         split: 0.4, size: size), XrayRoom(), "both bands in Quake: no room")
            let right = XrayDock.room(.right, open: true, docked: setting, width: 400, split: 0.4, size: size)
            XCTAssertEqual(right.trailing > 0, setting, "right: room only while docked")
            XCTAssertEqual(XrayRoom().length(at: .quake), 0)
        }
        // Quake beside a docked right drawer: the room is the right's alone, Quake spans the rest of the site's width
        let sites = XrayBandSites(top: .quake, bottom: .right)
        let room = XrayDock.room(sites, open: true, docked: true, width: 400, split: 0.4, size: CGSize(width: 1200, height: 800))
        XCTAssertTrue(room.trailing > 0 && room.leading == 0 && room.bottom == 0, "the right's room alone")
        let insets = XrayDock.drawerInsets(.quake, sites: sites, room: room, width: 1200)
        XCTAssertEqual(insets.trailing, room.trailing, "Quake leaves the docked right drawer uncovered")
        XCTAssertEqual(insets.leading, 0)
        XCTAssertEqual(insets.top, 0)
    }

    /// Which hide a click away asks for: every band shown is in Quake, the drawer closes; a band shown elsewhere stays and
    /// the Quake band is hidden; nothing in Quake, nothing. Mutant 2521-step-elsewhere (always close) fails "the other
    /// band stays".
    func testQuakeStepPerBands() {
        XCTAssertEqual(XrayQuake.step(XrayBandSites(top: .quake, bottom: .quake)), .close, "both in Quake: the drawer closes")
        XCTAssertEqual(XrayQuake.step(XrayBandSites(top: .quake, bottom: .right)), .hide(.top), "the other band stays")
        XCTAssertEqual(XrayQuake.step(XrayBandSites(top: .left, bottom: .quake)), .hide(.bottom))
        XCTAssertEqual(XrayQuake.step(XrayBandSites(top: nil, bottom: .quake)), .close, "the other hidden: the drawer closes")
        XCTAssertEqual(XrayQuake.step(XrayBandSites(top: .right, bottom: .bottom)), .nothing, "no Quake: nothing")
        XCTAssertEqual(XrayBandSites(top: .quake, bottom: .quake).quakeBand, .top, "one drawer: the top's height")
        XCTAssertEqual(XrayBandSites(top: .right, bottom: .quake).quakeBand, .bottom)
        XCTAssertEqual(XrayBandSites(top: nil, bottom: .quake).quakeBand, .bottom)
    }

    /// A click outside the drawn Quake hides it (both bands there: the drawer's close, the window's toggle off); inside,
    /// with the drawer closed, Quake not drawn or a point that is not finite: nothing. The window arms on the down and
    /// runs the hide after the up. Mutant 2521-away-inside (a click inside hides too) fails "inside: nothing"; mutant
    /// 2521-away-open (the closed drawer hides) fails "closed: nothing"; mutant 2521-click-up (the up does not report
    /// the armed down) fails "the up runs it".
    func testQuakeClickAwayHides() {
        let restore = saved()
        defer { restore() }
        let p = XrayPanels.shared, b = XrayBottomPane.shared
        for band in XrayBand.allCases { b.setHidden(band, false) }
        p.place(.quake, band: nil)
        let frame = CGRect(x: 300, y: 40, width: 900, height: 320)
        XCTAssertEqual(XrayQuake.away(at: CGPoint(x: 600, y: 600), frame: frame, open: true), .close, "a click in the terminal")
        XCTAssertEqual(XrayQuake.away(at: CGPoint(x: 100, y: 100), frame: frame, open: true), .close, "elsewhere in the window")
        XCTAssertEqual(XrayQuake.away(at: CGPoint(x: 600, y: 200), frame: frame, open: true), .nothing, "inside: nothing")
        XCTAssertEqual(XrayQuake.away(at: CGPoint(x: 600, y: 600), frame: frame, open: false), .nothing, "closed: nothing")
        XCTAssertEqual(XrayQuake.away(at: CGPoint(x: 600, y: 600), frame: nil, open: true), .nothing, "not drawn: nothing")
        XCTAssertEqual(XrayQuake.away(at: CGPoint(x: CGFloat.nan, y: 600), frame: frame, open: true), .nothing, "not finite")
        p.place(.right, band: .bottom)
        XCTAssertEqual(XrayQuake.away(at: CGPoint(x: 600, y: 600), frame: frame, open: true), .hide(.top), "Activity stays right")

        var armed = false
        XCTAssertFalse(AgentsNSWindow.quakeClick(.leftMouseDown, armed: &armed) { true }, "the down goes on")
        XCTAssertTrue(armed, "an outside down arms")
        XCTAssertFalse(AgentsNSWindow.quakeClick(.leftMouseDragged, armed: &armed) { false }, "a drag: nothing")
        XCTAssertTrue(armed, "a drag keeps it armed")
        XCTAssertTrue(AgentsNSWindow.quakeClick(.leftMouseUp, armed: &armed) { false }, "the up runs it")
        XCTAssertFalse(armed, "disarmed")
        XCTAssertFalse(AgentsNSWindow.quakeClick(.leftMouseUp, armed: &armed) { true }, "a second up: nothing")
        XCTAssertFalse(AgentsNSWindow.quakeClick(.leftMouseDown, armed: &armed) { false }, "an inside down")
        XCTAssertFalse(armed, "an inside down does not arm")
        XCTAssertFalse(AgentsNSWindow.quakeClick(.leftMouseUp, armed: &armed) { true }, "its up: nothing")
        XCTAssertFalse(AgentsNSWindow.quakeClick(.keyDown, armed: &armed) { true }, "a key: nothing")
        XCTAssertFalse(armed)

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))   // never in a window: window = screen base
        XCTAssertEqual(AgentsNSWindow.quakePoint(NSPoint(x: 100, y: 700), in: view), CGPoint(x: 100, y: 100), "top-left origin")
        XCTAssertTrue(AgentsNSWindow.quakePoint(.zero, in: nil) == nil, "no view: no point")
    }

    /// Esc with no modifier while the drawer holds the keys hides Quake; with a modifier, another key or the keys
    /// elsewhere it goes on. The event is built, never posted. Esc has no point: the hide is the drawn Quake's.
    /// Mutant 2521-escape-keys (Esc hides wherever the keys are) fails "the terminal keeps its Esc".
    func testQuakeEscapeHides() throws {
        func key(_ code: UInt16, _ mods: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0,
                                           context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                           isARepeat: false, keyCode: code))
        }
        XCTAssertTrue(AgentsNSWindow.quakeEscape(try key(53), drawerKeys: true), "Esc in the drawer")
        XCTAssertFalse(AgentsNSWindow.quakeEscape(try key(53), drawerKeys: false), "the terminal keeps its Esc")
        XCTAssertFalse(AgentsNSWindow.quakeEscape(try key(53, .shift), drawerKeys: true), "a modifier: goes on")
        XCTAssertFalse(AgentsNSWindow.quakeEscape(try key(36), drawerKeys: true), "Return: goes on")

        let restore = saved()
        defer { restore() }
        for band in XrayBand.allCases { XrayBottomPane.shared.setHidden(band, false) }
        XrayPanels.shared.place(.quake, band: nil)
        let frame = CGRect(x: 0, y: 0, width: 900, height: 320)
        XCTAssertEqual(XrayQuake.away(at: nil, frame: frame, open: true), .close, "Esc: the drawn Quake hides")
        XCTAssertEqual(XrayQuake.away(at: nil, frame: nil, open: true), .nothing, "Esc with no Quake drawn: nothing")
    }

    /// Hiding is the band's own off: a Quake band hidden beside a band shown elsewhere comes back through its band key's
    /// step (show) or the menu's toggle; the whole drawer closes through the drawer's own close, which the X-ray button or
    /// key opens again (openAlone / toggle on). Mutant 2521-run-hide (the hide closes the drawer) fails "no close".
    func testQuakeToggleShowsItAgain() {
        let restore = saved()
        defer { restore() }
        let p = XrayPanels.shared, b = XrayBottomPane.shared
        for band in XrayBand.allCases { b.setHidden(band, false) }
        p.place(.quake, band: .top)
        p.place(.right, band: .bottom)
        final class Count { var n = 0 }
        let closed = Count()
        XrayQuake.hide(.top).run(bottom: b) { closed.n += 1 }
        XCTAssertEqual(b.hiddenBand, .top, "Context hidden")
        XCTAssertEqual(closed.n, 0, "no close")
        XCTAssertEqual(XrayBandKeyStep.of(.top, drawerOpen: true, hidden: b.hiddenBand), .show, "its key shows it again")
        XrayDrawerMenuItem.run(.toggle(.top), bottom: b)
        XCTAssertTrue(b.hiddenBand == nil, "shown again")
        XrayQuake.close.run(bottom: b) { closed.n += 1 }
        XCTAssertEqual(closed.n, 1, "the drawer's own close")
        XCTAssertTrue(b.hiddenBand == nil, "no band hidden by a close: the next open shows Quake as it was")
        XCTAssertEqual(XrayBandKeyStep.of(.top, drawerOpen: false, hidden: b.hiddenBand), .openAlone, "the key opens it again")
        XCTAssertEqual(XrayQuake.away(at: CGPoint(x: 1, y: 900), frame: CGRect(x: 0, y: 0, width: 10, height: 10), open: false),
                       .nothing, "the button closed it first: the click's hide finds nothing (no double toggle)")
        XrayQuake.nothing.run(bottom: b) { closed.n += 1 }
        XCTAssertEqual(closed.n, 1, "nothing: nothing")
    }

    /// Quake's height is 40% unless dragged, remembered per band like the bottom dock's fraction: a drag is stored at its
    /// end, read by a new model, the other band's untouched; a double-click resets and removes the key; outside data
    /// reads as unset. Its handle is the lower edge: a drag down makes it taller. Mutant 2521-height-default (Quake starts
    /// at 1/3) fails "40% unless dragged"; mutant 2521-handle-down (the drag not inverted) fails "down: taller".
    func testQuakeHeightRoundTripsPerBand() {
        let restore = saved()
        defer { restore() }
        let d = Preferences.defaults
        for k in Self.keys { d.removeObject(forKey: k) }
        let top = XraySplit(.quake(.top))
        XCTAssertEqual(top.fraction, 0.4, accuracy: 1e-9, "40% unless dragged")
        XCTAssertEqual(XraySplit(.bottom).initial, XraySplit.standard, accuracy: 1e-9, "the bottom dock keeps 1/3")
        top.dragged(by: -100, in: 1000)
        XCTAssertTrue(Preferences.xrayQuakeFraction(.top) == nil, "not stored during the drag")
        top.ended()
        XCTAssertEqual(Preferences.xrayQuakeFraction(.top) ?? 0, 0.5, accuracy: 1e-9, "stored at the end")
        XCTAssertEqual(XraySplit(.quake(.top)).fraction, 0.5, accuracy: 1e-9, "a new model reads it")
        XCTAssertTrue(Preferences.xrayQuakeFraction(.bottom) == nil, "Activity's own, untouched")
        XCTAssertEqual(XraySplit(.quake(.bottom)).fraction, 0.4, accuracy: 1e-9)
        Preferences.setXrayQuakeFraction(.bottom, 0.25)
        XCTAssertEqual(d.object(forKey: "xrayQuakeFractionBottom") as? Double ?? 0, 0.25, accuracy: 1e-9, "its own key")
        XCTAssertEqual(Preferences.xrayQuakeFraction(.top) ?? 0, 0.5, accuracy: 1e-9, "Context's kept")
        d.set(true, forKey: "xrayQuakeFractionBottom")
        XCTAssertTrue(Preferences.xrayQuakeFraction(.bottom) == nil, "a Bool is not a fraction")
        d.set("0.3", forKey: "xrayQuakeFractionBottom")
        XCTAssertTrue(Preferences.xrayQuakeFraction(.bottom) == nil, "a string is not a fraction")
        top.reset()
        XCTAssertEqual(top.fraction, 0.4, accuracy: 1e-9, "reset: 40% again")
        XCTAssertTrue(d.object(forKey: "xrayQuakeFractionTop") == nil, "reset removes the key")
        XCTAssertEqual(XraySplitHandle.dy(30, down: true), -30, "down: taller")
        XCTAssertEqual(XraySplitHandle.dy(30, down: false), 30, "an upper edge: as before")
    }

    /// A card opened from Quake goes below it, centred on its anchor (screen coordinates, y up).
    func testQuakeCardGoesBelow() {
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000), window = CGRect(x: 100, y: 100, width: 1400, height: 800)
        let drawer = CGRect(x: 300, y: 560, width: 1200, height: 320), anchor = CGRect(x: 700, y: 700, width: 20, height: 20)
        let size = CGSize(width: 400, height: 300)
        let r = XrayCardPanelPresenter.frame(size: size, anchor: anchor, drawer: drawer, edge: .top, window: window, screen: screen)
        XCTAssertEqual(r.maxY, drawer.minY - XrayCardPanelPresenter.gap, accuracy: 0.5, "below the drawer")
        XCTAssertEqual(r.midX, anchor.midX, accuracy: 0.5, "centred on the anchor")
    }
}
