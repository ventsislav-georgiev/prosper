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

        d.changed(CGPoint(x: 1000, y: 300), band: .top)   // the header lifts in the right zone
        XCTAssertEqual(d.hover, .right)
        d.changed(CGPoint(x: 700, y: 590), band: .top)
        XCTAssertEqual(d.hover, .bottom, "the lit zone follows the point")
        d.ended(CGPoint(x: 700, y: 590), band: .top)
        XCTAssertEqual(ran.verbs, [.placeBand(.top, .bottom)], "through the menu's run, the Context band alone")
        XCTAssertEqual(XrayPanels.shared.placement, .bottom)
        XCTAssertEqual(Preferences.xrayBandPlacement(.top), .bottom, "stored as the menu stores it")
        XCTAssertTrue(d.point == nil, "the drag is over")

        d.changed(CGPoint(x: 700, y: 300), band: .top)
        d.ended(CGPoint(x: 700, y: 300), band: .top)   // the middle: nothing
        XCTAssertEqual(ran.verbs.count, 1, "a drop on no zone runs nothing")
        XCTAssertEqual(XrayPanels.shared.placement, .bottom)

        XCTAssertFalse(d.cancel(), "no drag: Esc is not taken")
        d.changed(CGPoint(x: 100, y: 550), band: .top)
        XCTAssertEqual(d.hover, .sidebar)
        XCTAssertTrue(d.cancel(), "Esc mid-drag is taken")
        XCTAssertTrue(d.point == nil, "the zones go away")
        d.changed(CGPoint(x: 100, y: 560), band: .top)   // the same drag goes on after the Esc
        XCTAssertTrue(d.point == nil, "an Esc'd drag shows no zones")
        d.ended(CGPoint(x: 100, y: 560), band: .top)
        XCTAssertEqual(ran.verbs.count, 1, "an Esc'd drag places nothing")
        XCTAssertEqual(XrayPanels.shared.placement, .bottom)

        d.changed(CGPoint(x: 310, y: 300), band: .top)   // the next drag works
        d.ended(CGPoint(x: 310, y: 300), band: .top)
        XCTAssertEqual(ran.verbs.last, .placeBand(.top, .left))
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
        d.changed(CGPoint(x: 1, y: 1), band: .top)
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

        d.changed(CGPoint(x: 1090, y: 300), band: .top)
        layOut { !seen.calls.isEmpty }
        XCTAssertEqual(seen.calls.last?.0, [.right, .bottom, .left, .sidebar], "all four offered")
        XCTAssertEqual(seen.calls.last?.1, .right, "the right one lit")
        d.cancel()   // Esc: the zones go; its gesture still ends at the mouse-up (nothing placed)
        d.ended(CGPoint(x: 1090, y: 300), band: .top)

        full.on = false
        d.site = CGRect(x: 300, y: 0, width: 800, height: 2 * XraySplit.minimum - 1)
        seen.calls.removeAll()
        d.changed(CGPoint(x: 310, y: 10), band: .top)
        layOut { !seen.calls.isEmpty }
        XCTAssertEqual(seen.calls.last?.0, [.right, .left], "hidden sidebar, short site: the sides alone")
        XCTAssertEqual(seen.calls.last?.1, .left)
        d.ended(CGPoint(x: 700, y: 10), band: .top)   // the middle: placed nowhere (no shared state touched)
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
        d.changed(CGPoint(x: 700, y: 590), band: .top)
        XCTAssertEqual(d.hover, .bottom, "control: a drag is on")
        d.reset()
        XCTAssertTrue(d.point == nil, "the zones go out")
        XCTAssertTrue(ran.verbs.isEmpty, "nothing placed")
        d.changed(CGPoint(x: 700, y: 590), band: .top)
        XCTAssertTrue(d.cancel(), "Esc mid-drag")
        d.reset()   // the header goes before the Esc'd drag's end
        d.changed(CGPoint(x: 310, y: 300), band: .top)   // the next drag is honoured
        XCTAssertEqual(d.hover, .left, "the next drag shows its zones")
        d.ended(CGPoint(x: 310, y: 300), band: .top)
        XCTAssertEqual(ran.verbs, [.placeBand(.top, .left)], "and places")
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

    // MARK: #2485 (operator 2026-12-08, phase 3): each band drags by its own header

    /// Which header drags which band: the Context header's clear layer (XrayPanelView.header) carries Context, the Activity
    /// strip's (XrayBottomView.strip) Activity; every clear layer names its band. Read from the source (no gesture can be
    /// driven without posted events). Mutant 2485-strip-drags-context (the strip's layer says .top) fails "Activity strip".
    func testXrayDockEachHeaderCarriesItsOwnBand() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/AgentWindow/XrayPanel.swift")
        let src = try String(contentsOf: url, encoding: .utf8)
        func body(_ start: String, _ end: String) throws -> String {
            let a = try XCTUnwrap(src.range(of: start), start)
            let b = try XCTUnwrap(src.range(of: end, range: a.upperBound..<src.endIndex), end)
            return String(src[a.upperBound..<b.lowerBound])
        }
        let header = try body("@ViewBuilder var header: some View {", "@ViewBuilder var content: some View {")
        let strip = try body("    var strip: some View {", "    var tabs: some View {")
        XCTAssertTrue(header.contains("XrayDrawerMenu(button: false, panel: panel, band: .top)"), "Context header")
        XCTAssertTrue(strip.contains("XrayDrawerMenu(button: false, panel: panel, band: .bottom)"), "Activity strip")
        XCTAssertEqual(src.components(separatedBy: "XrayDrawerMenu(button: false").count - 1, 2, "two clear layers, no more")
        XCTAssertTrue(src.contains(".modifier(XrayDockDragGesture(drag: dockDrag, band: band))"), "the layer's band rides the drag")
    }

    /// A drag places only the band it carries (.placeBand through the menu's run): the other band's stored placement stays.
    /// Activity dropped bottom leaves Context right; then Context dropped left leaves Activity bottom. Mutants
    /// 2485-drop-both (the drop places both bands) and 2485-drop-top (always the top band) fail here.
    func testXrayDockDropPlacesOnlyTheDraggedBand() {
        let restore = XrayPlacementTests.saved()
        defer { restore(); XrayDrawerMenuItem.runProbe = nil }
        final class Ran { var verbs: [XrayDrawerMenuItem.Verb] = [] }
        let ran = Ran()
        XrayDrawerMenuItem.runProbe = { ran.verbs.append($0) }
        let p = XrayPanels.shared
        p.place(.right, band: .top)
        p.place(.right, band: .bottom)
        let d = XrayDockDrag { true }
        (d.site, d.sidebarFrame) = (site, sidebar)

        d.changed(CGPoint(x: 700, y: 590), band: .bottom)
        XCTAssertEqual(d.band, .bottom, "the drag carries the Activity strip's band")
        d.ended(CGPoint(x: 700, y: 590), band: .bottom)
        XCTAssertEqual(ran.verbs, [.placeBand(.bottom, .bottom)])
        XCTAssertEqual(p.bottomPlacement, .bottom)
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .bottom, "stored per band")
        XCTAssertEqual(p.topPlacement, .right, "Context stays")
        XCTAssertEqual(Preferences.xrayBandPlacement(.top), .right, "Context's stored placement untouched")

        d.changed(CGPoint(x: 310, y: 300), band: .top)
        XCTAssertEqual(d.band, .top)
        d.ended(CGPoint(x: 310, y: 300), band: .top)
        XCTAssertEqual(ran.verbs.last, .placeBand(.top, .left))
        XCTAssertEqual(p.topPlacement, .left)
        XCTAssertEqual(p.bottomPlacement, .bottom, "Activity stays")
        XCTAssertEqual(Preferences.xrayBandPlacement(.bottom), .bottom)
    }

    /// Per band, a drop elsewhere and an Esc'd drag place nothing: neither band moves. Mutant 2459-cancel-ignored fails
    /// "Esc" here too.
    func testXrayDockElsewhereAndEscChangeNothingPerBand() {
        let restore = XrayPlacementTests.saved()
        defer { restore(); XrayDrawerMenuItem.runProbe = nil }
        final class Ran { var verbs: [XrayDrawerMenuItem.Verb] = [] }
        let ran = Ran()
        XrayDrawerMenuItem.runProbe = { ran.verbs.append($0) }
        let p = XrayPanels.shared
        p.place(.right, band: .top)
        p.place(.left, band: .bottom)
        let d = XrayDockDrag { true }
        (d.site, d.sidebarFrame) = (site, sidebar)
        for b in XrayBand.allCases {
            d.changed(CGPoint(x: 700, y: 300), band: b)
            d.ended(CGPoint(x: 700, y: 300), band: b)   // the middle
            d.changed(CGPoint(x: 700, y: 590), band: b)
            XCTAssertTrue(d.cancel(), "Esc \(b)")
            d.ended(CGPoint(x: 700, y: 590), band: b)
        }
        XCTAssertTrue(ran.verbs.isEmpty, "nothing run: \(ran.verbs)")
        XCTAssertEqual(p.topPlacement, .right)
        XCTAssertEqual(p.bottomPlacement, .left)
    }

    /// The preview is a pure function of (dragged band, zone, the other band's drawn site, the drawer's split): alone, the
    /// whole zone with the dragged band's name lit; the other drawn there, the zone split in the drawer's order (Context
    /// above Activity; in the bottom dock, where the bands sit side by side, Context left), both named, the dragged half
    /// lit. #2490 (QA q1379 n1): stacked at XrayBottomPane.height of the stored fraction (0.3 here, never 50/50), a fold
    /// at its strip; in the bottom dock XrayDrawer.bottomColumn's widths (half, a folded band's narrow column). Mutants
    /// 2485-preview-never-stacks, 2485-preview-lit-top, 2485-preview-bottom-vertical and 2490-preview-* fail here.
    func testXrayDockPreviewStacksOrStandsAlone() {
        let r = CGRect(x: 900, y: 0, width: 200, height: 600)
        func parts(_ band: XrayBand, _ zone: XrayPlacement, _ rect: CGRect, other: XrayPlacement?, fraction: CGFloat = 0.3,
                   topFold: Bool = false) -> [XrayDockPreview] {
            XrayDockPreview.parts(band: band, zone: zone, rect: rect, other: other, fraction: fraction, topFold: topFold)
        }
        XCTAssertEqual(parts(.bottom, .right, r, other: .left), [XrayDockPreview(band: .bottom, rect: r, lit: true)],
                       "the other elsewhere: alone")
        XCTAssertEqual(parts(.top, .right, r, other: nil), [XrayDockPreview(band: .top, rect: r, lit: true)],
                       "the other hidden: alone")
        let h = XrayBottomPane.height(0.3, in: 600)
        XCTAssertEqual(h, 180, accuracy: 1e-9, "control: 0.3 of 600, inside the strip and the floor")
        let upper = CGRect(x: 900, y: 0, width: 200, height: 420), lower = CGRect(x: 900, y: 420, width: 200, height: 180)
        XCTAssertEqual(parts(.bottom, .right, r, other: .right),
                       [XrayDockPreview(band: .top, rect: upper, lit: false), XrayDockPreview(band: .bottom, rect: lower, lit: true)],
                       "Activity onto Context: Activity's lower part, at the stored fraction, lit")
        XCTAssertEqual(parts(.top, .right, r, other: .right),
                       [XrayDockPreview(band: .top, rect: upper, lit: true), XrayDockPreview(band: .bottom, rect: lower, lit: false)],
                       "Context onto Activity: Context's upper part lit")
        XCTAssertEqual(parts(.top, .right, r, other: .right, fraction: 0.5).last?.rect.height, 300, "the standard split: halves")
        XCTAssertEqual(parts(.top, .right, r, other: .right, fraction: 0).last?.rect.height, XrayBottomPane.strip,
                       "Activity folded: its strip")
        XCTAssertEqual(parts(.bottom, .right, r, other: .right, topFold: true).first?.rect.height, XrayBottomPane.topStrip,
                       "Context folded: its strip, Activity the rest")
        let strip = CGRect(x: 300, y: 450, width: 800, height: 150)
        XCTAssertEqual(parts(.bottom, .bottom, strip, other: .bottom),
                       [XrayDockPreview(band: .top, rect: CGRect(x: 300, y: 450, width: 400, height: 150), lit: false),
                        XrayDockPreview(band: .bottom, rect: CGRect(x: 700, y: 450, width: 400, height: 150), lit: true)],
                       "the bottom dock: side by side, Context left, at its half (the fraction is the stacked drawer's)")
        let narrow = XrayDrawer.foldedColumn
        XCTAssertLessThan(narrow, 400, "control: the folded column is under half")
        XCTAssertEqual(parts(.top, .bottom, strip, other: .bottom, topFold: true).first?.rect.width, narrow,
                       "the bottom dock, Context folded: its narrow column")
        XCTAssertEqual(parts(.top, .bottom, strip, other: .bottom, fraction: 0).last?.rect.width, narrow,
                       "the bottom dock, Activity folded: its narrow column")
        XCTAssertEqual(parts(.top, .right, r, other: .right).map(\.band.name), ["Context", "Activity"], "both names")
    }

    /// #2490 (QA q1379 n1): the live preview reads XrayBottomPane's stored fraction and folds, as the drawer the drop
    /// stacks draws them: the bands then share a stored placement. The other's site a fallback (stored in the sidebar,
    /// drawn right) the drop stacks them: folds in force (#2491); in the Full sidebar it is alone; a short site's bottom
    /// fallback is the one apart left. Mutants 2490-live-fraction-ignored, 2490-live-apart-ignored, 2491-* fail here.
    func testXrayDockLivePreviewSplitsAtTheStoredFraction() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        let p = XrayPanels.shared
        for b in XrayBand.allCases { XrayBottomPane.shared.setHidden(b, false) }
        p.place(.left, band: .top)
        p.place(.right, band: .bottom)
        func pane(fraction: Double, topFold: Bool) -> XrayBottomPane {
            Preferences.xrayBottomFraction = fraction
            Preferences.xrayTopCollapsed = topFold
            return XrayBottomPane()
        }
        let stored = pane(fraction: 0.3, topFold: false), foldedBottom = pane(fraction: 0, topFold: false)
        let foldedTop = pane(fraction: 0.3, topFold: true)
        XCTAssertEqual(stored.fraction, 0.3, accuracy: 1e-9, "control: the stored fraction")
        XCTAssertTrue(foldedTop.topFold, "control: the top's stored fold")
        let full = Box()
        let d = XrayDockDrag { full.on }
        (d.site, d.sidebarFrame) = (site, sidebar)
        d.changed(CGPoint(x: 1090, y: 300), band: .top)   // Context over the right zone (900, 0, 200 x 600), Activity there
        let h = XrayBottomPane.height(0.3, in: 600)
        XCTAssertEqual(d.preview(bottom: stored)?.last?.rect, CGRect(x: 900, y: 600 - h, width: 200, height: h),
                       "Activity's part at the stored fraction")
        XCTAssertEqual(d.preview(bottom: foldedBottom)?.last?.rect.height, XrayBottomPane.strip, "a folded Activity: its strip")
        XCTAssertEqual(d.preview(bottom: foldedTop)?.first?.rect.height, XrayBottomPane.topStrip, "a folded Context: its strip")
        d.reset()

        p.place(.sidebar, band: .bottom)
        full.on = false   // #2491: no Full sidebar: Activity's sidebar is drawn right, so a drop right stacks (folds in force)
        d.changed(CGPoint(x: 1090, y: 300), band: .top)
        XCTAssertEqual(d.preview(bottom: stored)?.last?.rect.height, h, "stacked: the stored fraction")
        XCTAssertEqual(d.preview(bottom: foldedBottom)?.last?.rect.height, XrayBottomPane.strip, "stacked: a folded bottom keeps its strip")
        XCTAssertEqual(d.preview(bottom: foldedTop)?.first?.rect.height, XrayBottomPane.topStrip, "stacked: the top's fold is in force")
        d.reset()

        full.on = true   // the sidebar drawn as the sidebar: a drop right leaves Activity elsewhere, Context alone
        d.changed(CGPoint(x: 1090, y: 300), band: .top)
        XCTAssertEqual(d.preview(bottom: stored)?.count, 1, "Activity in the Full sidebar: alone")
        d.reset()

        // The only apart that can still reach a stack: the other's bottom dock falls back right on a short site (the drawn
        // rule with the site's height) while syncApart reads no height, so after the drop the bottom pane is apart.
        p.place(.bottom, band: .bottom)
        let short = CGRect(x: 300, y: 0, width: 800, height: 2 * XraySplit.minimum - 1)
        d.site = short
        d.changed(CGPoint(x: short.maxX - 10, y: short.midY), band: .top)
        let apartParts = d.preview(bottom: foldedBottom)
        XCTAssertEqual(apartParts?.count, 2, "control: Activity's bottom dock drawn right on a short site: stacks")
        XCTAssertEqual(apartParts?.last?.rect.height, XrayBottomPane.height(XrayBottomPane.standard, in: short.height),
                       "apart: a folded bottom draws at the standard split")
        XCTAssertEqual(d.preview(bottom: foldedTop)?.last?.rect.height ?? -1, XrayBottomPane.height(0.3, in: short.height),
                       accuracy: 1e-6, "apart: the top's fold is not in force")
        d.reset()
    }

    /// The live drag's preview reads the other band's drawn site (XrayBandSites.of, the drawers' rule): stored in the
    /// sidebar without the Full sidebar it is drawn right, so a drop right stacks; hidden, it never stacks. Mutant
    /// 2485-preview-own-site (the dragged band's own site read as the other's) fails "elsewhere".
    func testXrayDockLivePreviewReadsTheOtherBandsDrawnSite() {
        let restore = XrayPlacementTests.saved()
        defer { restore() }
        let p = XrayPanels.shared
        for b in XrayBand.allCases { XrayBottomPane.shared.setHidden(b, false) }
        p.place(.left, band: .top)
        p.place(.right, band: .bottom)
        let full = Box()
        let d = XrayDockDrag { full.on }
        (d.site, d.sidebarFrame) = (site, sidebar)
        XCTAssertTrue(d.preview() == nil, "no drag: no preview")
        d.changed(CGPoint(x: 1090, y: 300), band: .top)   // Context over the right zone, Activity drawn right
        XCTAssertEqual(d.preview()?.map(\.band), [.top, .bottom], "stacks with Activity")
        XCTAssertEqual(d.preview()?.first?.lit, true, "Context's half lit")
        d.changed(CGPoint(x: 310, y: 300), band: .bottom)   // Activity over the left zone, Context drawn left
        XCTAssertEqual(d.preview()?.map(\.lit), [false, true], "Activity's half lit")
        d.changed(CGPoint(x: 1090, y: 300), band: .bottom)   // Activity over its own zone, Context elsewhere
        XCTAssertEqual(d.preview()?.count, 1, "elsewhere: alone")
        d.reset()

        p.place(.sidebar, band: .bottom)
        full.on = false   // no Full sidebar: Activity's sidebar is drawn right
        d.changed(CGPoint(x: 1090, y: 300), band: .top)
        XCTAssertEqual(d.preview()?.count, 2, "drawn right (the sidebar's fallback): stacks")
        XrayBottomPane.shared.setHidden(.bottom, true)
        XCTAssertEqual(d.preview()?.count, 1, "Activity hidden: alone")
        d.reset()
    }

    /// The indicator layer draws the lit zone through the preview (offscreen host, never shown): the parts it reads are
    /// the drag's own. Mutant 2485-hints-no-preview (the layer reads no preview) fails here.
    func testXrayDockHintLayerDrawsThePreview() {
        let restore = XrayPlacementTests.saved()
        defer { restore(); XrayDockHintLayer.previewProbe = nil }
        final class Seen { var parts: [[XrayDockPreview]] = [] }
        let seen = Seen()
        XrayDockHintLayer.previewProbe = { seen.parts.append($0) }
        for b in XrayBand.allCases { XrayBottomPane.shared.setHidden(b, false) }
        XrayPanels.shared.place(.right, band: .top)
        XrayPanels.shared.place(.right, band: .bottom)
        let d = XrayDockDrag { true }
        (d.site, d.sidebarFrame) = (site, sidebar)
        let host = NSHostingView(rootView: XrayDockHintLayer(drag: d).frame(width: 1100, height: 600))
        host.frame = CGRect(x: 0, y: 0, width: 1100, height: 600)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.contentView = host
        defer { win.contentView = nil; win.close() }
        d.changed(CGPoint(x: 1090, y: 300), band: .bottom)
        let deadline = Date().addingTimeInterval(5)
        repeat {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        } while seen.parts.last?.isEmpty != false && Date() < deadline
        XCTAssertEqual(seen.parts.last?.map(\.band), [.top, .bottom], "the stack's two halves")
        XCTAssertEqual(seen.parts.last?.map(\.lit), [false, true], "Activity's half lit")
        d.reset()
        XCTAssertFalse(win.isVisible, "never shown")
    }
}
