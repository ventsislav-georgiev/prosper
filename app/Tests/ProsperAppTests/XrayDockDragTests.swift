import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2459 (drawer docking, phase C): a drag of the drawer's header docks it. The zone function is pure; the drag is driven
/// by the gesture's own handlers (changed, ended, cancel), never by posted events; the indicator layer is hosted offscreen
/// (no window shown). Every setting in the XCTest scratch defaults, put back after (XrayPlacementTests.saved).
@MainActor
final class XrayDockDragTests: XCTestCase {
    /// A sidebar 290 wide beside a pane area 800 x 600: edge zones 200 wide (left, right) and 150 tall (bottom).
    let site = CGRect(x: 300, y: 0, width: 800, height: 600)
    let sidebar = CGRect(x: 0, y: 0, width: 290, height: 600)

    final class Box { var on = true }

    /// Each edge's zone, the sidebar's lower third, nil in the middle, at the top, in the sidebar's upper part and outside.
    /// Mutants 2459-zone-right, -left, -bottom, -sidebar (a branch dropped or wrong) fail their line here.
    func testXrayDockZoneEachEdgeAndNilElsewhere() {
        func z(_ x: CGFloat, _ y: CGFloat) -> XrayPlacement? { XrayDockDrag.zone(at: CGPoint(x: x, y: y), in: site, sidebar: sidebar) }
        XCTAssertEqual(z(1090, 300), .right)
        XCTAssertEqual(z(310, 300), .left)
        XCTAssertEqual(z(700, 590), .bottom)
        XCTAssertEqual(z(100, 550), .sidebar, "the sidebar's lower third")
        XCTAssertTrue(z(700, 300) == nil, "the site's middle")
        XCTAssertTrue(z(700, 10) == nil, "the site's top edge is no zone")
        XCTAssertTrue(z(100, 100) == nil, "the sidebar's upper part")
        XCTAssertTrue(z(100, 390) == nil, "just above the sidebar zone (600 - 200)")
        XCTAssertTrue(z(2000, 300) == nil, "outside, right")
        XCTAssertTrue(z(-10, 550) == nil, "outside, left of the sidebar")
        XCTAssertTrue(z(1090, 700) == nil, "below the window's content")
        XCTAssertTrue(XrayDockDrag.zone(at: CGPoint(x: 10, y: 10), in: .zero, sidebar: nil) == nil, "an empty site")
        XCTAssertEqual(XrayDockDrag.zones(site: site, sidebar: sidebar), [.right, .bottom, .left, .sidebar], "all four offered")
    }

    /// In a corner the edge nearer by its zone's depth wins; on the diagonal (a tie) the side edge wins over the bottom.
    /// Mutant 2459-zone-tie (a tie goes to the later edge: `<=`) fails "tie".
    func testXrayDockZoneCornerTieRule() {
        func z(_ x: CGFloat, _ y: CGFloat) -> XrayPlacement? { XrayDockDrag.zone(at: CGPoint(x: x, y: y), in: site, sidebar: sidebar) }
        // halfway into both zones: right 100/200, bottom 75/150
        XCTAssertEqual(z(1000, 525), .right, "tie, bottom right: the side edge")
        XCTAssertEqual(z(400, 525), .left, "tie, bottom left: the side edge")
        XCTAssertEqual(z(1000, 560), .bottom, "deeper in the bottom (40/150 < 100/200)")
        XCTAssertEqual(z(1080, 525), .right, "deeper in the right (20/200 < 75/150)")
    }

    /// No Full sidebar (nil): no sidebar zone, its lower part is outside every zone. The model's drag reads the sidebar's
    /// frame only while the Full sidebar shows. Mutant 2459-sidebar-always (the frame read whatever sidebarFull) fails "hidden".
    func testXrayDockSidebarZoneAbsentWhenTheSidebarIsHidden() {
        XCTAssertTrue(XrayDockDrag.zone(at: CGPoint(x: 100, y: 550), in: site, sidebar: nil) == nil)
        XCTAssertEqual(XrayDockDrag.zones(site: site, sidebar: nil), [.right, .bottom, .left])
        let full = Box()
        let d = XrayDockDrag { full.on }
        d.sidebarFrame = sidebar
        XCTAssertEqual(d.sidebar, sidebar, "Full: the frame")
        full.on = false
        XCTAssertTrue(d.sidebar == nil, "hidden (or Mini, Slide): none")
    }

    /// A site too short for the bottom dock (XraySplit.fits) offers no bottom zone: its strip is nil, its corners the sides'.
    /// Mutant 2459-bottom-fits (the fits check dropped) fails "too short".
    func testXrayDockBottomZoneAbsentWhenTheSiteIsTooShort() {
        let short = CGRect(x: 300, y: 0, width: 800, height: 2 * XraySplit.minimum - 1)
        XCTAssertFalse(XraySplit.fits(short.height), "control: too short")
        let bottomMiddle = CGPoint(x: 700, y: short.maxY - 2)
        XCTAssertTrue(XrayDockDrag.zone(at: bottomMiddle, in: short, sidebar: nil) == nil, "too short: no bottom zone")
        XCTAssertEqual(XrayDockDrag.zone(at: CGPoint(x: short.maxX - 150, y: short.maxY - 2), in: short, sidebar: nil), .right,
                       "the corner goes to the side")
        XCTAssertEqual(XrayDockDrag.zones(site: short, sidebar: nil), [.right, .left])
        let tall = CGRect(x: 300, y: 0, width: 800, height: 2 * XraySplit.minimum)
        XCTAssertEqual(XrayDockDrag.zone(at: CGPoint(x: 700, y: tall.maxY - 2), in: tall, sidebar: nil), .bottom, "control: fits")
    }

    /// A drop on a zone places the drawer through the header menu's own path (XrayDrawerMenuItem.run, the stored setting
    /// with it); a drop elsewhere and an Esc'd drag change nothing; the next drag works again. Mutants 2459-apply-direct
    /// (the drop sets the placement without run), 2459-apply-none and 2459-cancel-ignored fail here.
    func testXrayDockDropAppliesThroughTheMenuPathAndEscCancels() {
        let restore = XrayPlacementTests.saved()
        defer { restore(); XrayDrawerMenuItem.runProbe = nil }
        final class Ran { var verbs: [XrayDrawerMenuItem.Verb] = [] }
        let ran = Ran()
        XrayDrawerMenuItem.runProbe = { ran.verbs.append($0) }
        XrayPanels.shared.placement = .right
        let d = XrayDockDrag { true }
        (d.site, d.sidebarFrame) = (site, sidebar)

        d.changed(CGPoint(x: 1000, y: 300))   // the header lifts in the right zone
        XCTAssertEqual(d.hover, .right)
        d.changed(CGPoint(x: 700, y: 590))
        XCTAssertEqual(d.hover, .bottom, "the lit zone follows the point")
        d.ended(CGPoint(x: 700, y: 590))
        XCTAssertEqual(ran.verbs, [.place(.bottom)], "through the menu's run")
        XCTAssertEqual(XrayPanels.shared.placement, .bottom)
        XCTAssertEqual(Preferences.xrayPlacement, .bottom, "stored as the menu stores it")
        XCTAssertTrue(d.point == nil, "the drag is over")

        d.changed(CGPoint(x: 700, y: 300))
        d.ended(CGPoint(x: 700, y: 300))   // the middle: nothing
        XCTAssertEqual(ran.verbs.count, 1, "a drop on no zone runs nothing")
        XCTAssertEqual(XrayPanels.shared.placement, .bottom)

        XCTAssertFalse(d.cancel(), "no drag: Esc is not taken")
        d.changed(CGPoint(x: 100, y: 550))
        XCTAssertEqual(d.hover, .sidebar)
        XCTAssertTrue(d.cancel(), "Esc mid-drag is taken")
        XCTAssertTrue(d.point == nil, "the zones go away")
        d.changed(CGPoint(x: 100, y: 560))   // the same drag goes on after the Esc
        XCTAssertTrue(d.point == nil, "an Esc'd drag shows no zones")
        d.ended(CGPoint(x: 100, y: 560))
        XCTAssertEqual(ran.verbs.count, 1, "an Esc'd drag places nothing")
        XCTAssertEqual(XrayPanels.shared.placement, .bottom)

        d.changed(CGPoint(x: 310, y: 300))   // the next drag works
        d.ended(CGPoint(x: 310, y: 300))
        XCTAssertEqual(ran.verbs.last, .place(.left))
        XCTAssertEqual(XrayPanels.shared.placement, .left)
    }

    /// The window's Esc rule: a plain Esc is taken only while a drag is on; a modified Esc or another key never.
    /// The events are built, never posted. Mutant 2459-esc-any-key (the key code check dropped) fails "another key".
    func testXrayDockEscKeyCancelsOnlyALiveDrag() throws {
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                           context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                                           keyCode: code))
        }
        let d = XrayDockDrag()
        XCTAssertFalse(AgentsNSWindow.cancelsXrayDrag(try key(53), d), "no drag")
        XCTAssertFalse(AgentsNSWindow.cancelsXrayDrag(try key(53), nil), "no window drag")
        d.changed(CGPoint(x: 1, y: 1))
        XCTAssertFalse(AgentsNSWindow.cancelsXrayDrag(try key(12), d), "another key")
        XCTAssertFalse(AgentsNSWindow.cancelsXrayDrag(try key(53, .command), d), "a modified Esc")
        XCTAssertTrue(d.point != nil, "control: still dragging")
        XCTAssertTrue(AgentsNSWindow.cancelsXrayDrag(try key(53), d), "Esc")
        XCTAssertTrue(d.point == nil)
    }

    /// The indicator layer, hosted offscreen, draws exactly the zones offered with the one under the drag lit; none
    /// without a drag. Mutant 2459-hints-all (the layer draws every case, unfiltered) fails "hidden sidebar, short site".
    func testXrayDockHintLayerShowsExactlyTheHonouredZones() {
        final class Seen { var calls: [([XrayPlacement], XrayPlacement?)] = [] }
        let seen = Seen()
        XrayDockHintLayer.probe = { seen.calls.append(($0, $1)) }
        defer { XrayDockHintLayer.probe = nil }
        let full = Box()
        let d = XrayDockDrag { full.on }
        (d.site, d.sidebarFrame) = (site, sidebar)
        let host = NSHostingView(rootView: XrayDockHintLayer(drag: d).frame(width: 1100, height: 600))
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 600)
        // never ordered front, never key: an offscreen window so the host lays out its graph
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.contentView = host
        defer { win.contentView = nil; win.close() }
        func layOut(_ seconds: TimeInterval = 5, until done: () -> Bool) {
            let deadline = Date().addingTimeInterval(seconds)
            repeat {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            } while !done() && Date() < deadline
        }
        layOut(0.3) { false }
        XCTAssertTrue(seen.calls.isEmpty, "no drag: no zones")

        d.changed(CGPoint(x: 1090, y: 300))
        layOut { !seen.calls.isEmpty }
        XCTAssertEqual(seen.calls.last?.0, [.right, .bottom, .left, .sidebar], "all four offered")
        XCTAssertEqual(seen.calls.last?.1, .right, "the right one lit")
        d.cancel()   // Esc: the zones go; its gesture still ends at the mouse-up (nothing placed)
        d.ended(CGPoint(x: 1090, y: 300))

        full.on = false
        d.site = CGRect(x: 300, y: 0, width: 800, height: 2 * XraySplit.minimum - 1)
        seen.calls.removeAll()
        d.changed(CGPoint(x: 310, y: 10))
        layOut { !seen.calls.isEmpty }
        XCTAssertEqual(seen.calls.last?.0, [.right, .left], "hidden sidebar, short site: the sides alone")
        XCTAssertEqual(seen.calls.last?.1, .left)
        d.ended(CGPoint(x: 700, y: 10))   // the middle: placed nowhere (no shared state touched)
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2472 (QA q1340): the header left the tree mid-drag (no onEnded comes): reset() ends the drag without placing, the
    /// zones go out, an Esc'd drag's flag goes too, and the next drag places normally. Mutant 2472-reset-noop fails here.
    func testXrayDockDragResetEndsADragWhoseHeaderLeft() {
        let restore = XrayPlacementTests.saved()
        defer { restore(); XrayDrawerMenuItem.runProbe = nil }
        final class Ran { var verbs: [XrayDrawerMenuItem.Verb] = [] }
        let ran = Ran()
        XrayDrawerMenuItem.runProbe = { ran.verbs.append($0) }
        XrayPanels.shared.placement = .right
        let d = XrayDockDrag { true }
        (d.site, d.sidebarFrame) = (site, sidebar)
        d.changed(CGPoint(x: 700, y: 590))
        XCTAssertEqual(d.hover, .bottom, "control: a drag is on")
        d.reset()
        XCTAssertTrue(d.point == nil, "the zones go out")
        XCTAssertTrue(ran.verbs.isEmpty, "nothing placed")
        d.changed(CGPoint(x: 700, y: 590))
        XCTAssertTrue(d.cancel(), "Esc mid-drag")
        d.reset()   // the header goes before the Esc'd drag's end
        d.changed(CGPoint(x: 310, y: 300))   // the next drag is honoured
        XCTAssertEqual(d.hover, .left, "the next drag shows its zones")
        d.ended(CGPoint(x: 310, y: 300))
        XCTAssertEqual(ran.verbs, [.place(.left)], "and places")
        XCTAssertEqual(XrayPanels.shared.placement, .left)
    }

    /// #2472 (QA q1340): the window's drag reads its model weakly: after the model is gone (a hint pass or a gesture end
    /// during the window's close) the sidebar rule reads false, never traps. The unowned mutant traps: DESCRIBED ONLY.
    func testXrayDockDragOutlivesItsModel() {
        var m: AgentWindowModel? = AgentWindowModel(lastLive: AgentLastLiveHome(), layouts: nil)
        let drag = m?.xrayDrag
        weak var gone = m
        m = nil
        guard gone == nil else { return XCTFail("control: the model is freed") }
        XCTAssertFalse(drag?.sidebarFull() ?? true, "no model: no sidebar zone")
        XCTAssertTrue(drag?.sidebar == nil)
    }
}
