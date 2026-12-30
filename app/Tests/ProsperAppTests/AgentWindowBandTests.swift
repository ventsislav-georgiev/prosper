import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #831 B1 step 5b (spec 9.1, 13, 14.2 R1.4 without the Mixed rows): the window-level band over the pane area. Offscreen
/// only: every view is hosted in a window never ordered in, no event is posted, no menu opens. The band is shown only while the split gate is on (#1224,
/// AgentWindowBand.shown): every row saves the gate, sets it and puts it back in a defer.
extension AgentWindowD1Tests {
    final class BandProbeBox { var seen: [String: CGRect] = [:] }
    /// The window's minimum before #1925 (640 x 420 at 1.0, plus #1470's chip growth): the band rows' narrowest layout.
    @MainActor static func oldMin(_ s: CGFloat) -> CGSize { CGSize(width: 640 * s + AgentWindowModel.digitColumnExtra(at: s), height: 420 * s) }

    /// Every band part's frame by kind ("band", "layout", "sidebar", "all"; no "chip" since #3351, no "picker" since #1471),
    /// from a fresh never-shown window at `size`, on the pixel grid of `backing` (nil: the screen's). The probe closure runs
    /// on the main actor (SwiftUI layout).
    @MainActor
    func bandSnapshot(_ m: AgentWindowModel, _ size: CGSize, backing: CGFloat? = nil) -> [String: CGRect] {
        bandSnapshot(of: AgentWindowRootView(model: m, scrolls: false), size, backing: backing)
    }

    /// The same for any view with the band in it.
    @MainActor
    func bandSnapshot<V: View>(of view: V, _ size: CGSize, backing: CGFloat? = nil) -> [String: CGRect] {
        let box = BandProbeBox()
        AgentWindowBand.probe = { kind, r in box.seen[kind] = r }
        defer { AgentWindowBand.probe = nil }
        let win = BandFixedBackingWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        win.fixedBacking = backing
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        win.contentView = host
        settle(host)
        XCTAssertFalse(win.isVisible, "never on screen")
        win.contentView = nil
        win.close()
        return box.seen
    }

    /// Fixed slots (operator, 2026-11-09; 9.1; R1.4): at 0.7, 0.85 and 1.0, at the minimum window and a wide one, the band
    /// is one row of 30·s over the pane area (the area is the column less it), and every slot's frame is the same for each
    /// session state and with no session at all. Sizes from the scale alone: the layout, button and All slots at their set
    /// widths, the All slot at the trailing edge (#1471: no detail-level picker after it). #3351: no chip slot, and the band
    /// is there for the hidden sidebar's button only. Every slot is there at both sizes. A click on the band is in no pane.
    @MainActor
    func testAgentWindowBandHoldsEverySlotAtEveryScaleWidthAndState() throws {
        let saved = ThemeRuntime.scale, gate = AgentPaneLayout.splitsEnabled
        defer { ThemeRuntime.scale = saved; AgentPaneLayout.splitsEnabled = gate }
        AgentPaneLayout.splitsEnabled = true
        let screen = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true).backingScaleFactor
        print("#1253 band: this machine's backing scale \(screen); the row lays out at 1x and 2x whatever it is")
        for scale: CGFloat in [0.7, 0.85, 1.0] {
            ThemeRuntime.scale = scale
            let st = store([session("api", .idle)])
            let m = windowModel(st)
            m.setVisible(true)
            defer { m.close() }
            m.select(.live(paneKey("api")))
            bandSidebarHidden(m)   // #3351: the band's one reason
            let empty = windowModel(store([]))
            empty.setVisible(true)
            defer { empty.close() }
            bandSidebarHidden(empty)
            let sizes = [("min", Self.oldMin(scale)), ("wide", CGSize(width: 1600, height: 900))]
            // #1253: on the 1x pixel grid of CI's runner and the 2x of a Retina Mac, whatever this machine's screen.
            for (label, size, px) in sizes.flatMap({ s in [CGFloat(1), 2].map { (s.0, s.1, $0) } }) {
                let tag = "\(label) \(scale) \(Int(px))x"
                st.sessions = [session("api", .idle)]
                let base = bandSnapshot(m, size, backing: px)
                XCTAssertEqual(ThemeRuntime.scale, scale, "#1512: the snapshot kept the scale (\(tag))")
                let band = try XCTUnwrap(base["band"], tag)
                let f = { (k: String) in base[k].map { "\($0.minX)...\($0.maxX) w \($0.width)" } ?? "none" }
                print("#1253 band \(tag): band.width \(band.width) all \(f("all")) layout \(f("layout"))"
                      + " sidebar \(f("sidebar")) want all.maxX \(band.width - sz(16))")
                XCTAssertEqual(band.height, AgentWindowBand.height, accuracy: 1 / px, "one row of 30·s (\(tag))")
                XCTAssertEqual(band.width, size.width, accuracy: 1 / px, "over the whole pane column (\(tag))")
                XCTAssertEqual(m.paneArea.height, size.height - AgentWindowBand.height, accuracy: 1 / px, "the area under it (\(tag))")
                let all = try XCTUnwrap(base["all"], tag)
                XCTAssertEqual(all.width, AgentWindowBand.allWidth, accuracy: 1 / px, "the All slot keeps its room (\(tag))")
                // #1253: one device pixel, the edge snaps to the grid. #1471: the All slot is last now (no picker).
                XCTAssertEqual(all.maxX, band.width - sz(16), accuracy: 1 / px, "the All slot at the trailing edge (\(tag))")
                XCTAssertTrue(base["picker"] == nil, "#1471: no detail-level picker slot (\(tag))")
                XCTAssertEqual(try XCTUnwrap(base["layout"], tag).width, AgentWindowBand.layoutWidth, accuracy: 1 / px, "layout slot (\(tag))")
                XCTAssertEqual(try XCTUnwrap(base["sidebar"], tag).width, AgentWindowBand.sidebarWidth, accuracy: 1 / px, "button slot (\(tag))")
                XCTAssertEqual(Set(base.keys), ["band", "layout", "sidebar", "all"], "#3351: every slot and no chip (\(tag))")
                func same(_ s: [String: CGRect], _ why: String) {
                    XCTAssertEqual(Set(s.keys), Set(base.keys), "the same slots (\(why), \(tag))")
                    for k in base.keys { assertSame(s[k], base[k], "\(k) (\(why), \(tag))") }
                }
                for state in [AgentState.working, .blocked, .done] {
                    st.sessions = [session("api", state)]
                    same(bandSnapshot(m, size, backing: px), "\(state)")
                }
                st.sessions = [session("api", .idle)]
                same(bandSnapshot(empty, size, backing: px), "no session")
            }
            // 7.2: the band is in no pane: a click there leaves the keys; a click under it is the pane's.
            let size = CGSize(width: 1600, height: 900), x: CGFloat = 50
            m.keyFocus = .sidebar
            XCTAssertFalse(m.mouseDown(at: CGPoint(x: x, y: AgentWindowBand.height / 2), in: size))
            XCTAssertEqual(m.keyFocus, .sidebar, "a band click changes no key focus (\(scale))")
            XCTAssertFalse(m.mouseDown(at: CGPoint(x: x, y: AgentWindowBand.height + 50), in: size))
            XCTAssertEqual(m.keyFocus, .pane, "the pane under the band (\(scale))")
        }
    }

    /// 9.1's narrow tiers, the band alone swept from wide to narrow at 0.7, 0.85 and 1.0: the layout slot gives way, once;
    /// the button and the All slot never go (#1471: the picker and its narrower tiers are gone; #3351: the chip slot too).
    /// Narrower than any window: the hidden sidebar's band has the whole window.
    @MainActor
    func testAgentWindowBandGivesWayTheLayoutSlotNeverTheButtonOrTheAllSlot() throws {
        let saved = ThemeRuntime.scale, gate = AgentPaneLayout.splitsEnabled
        defer { ThemeRuntime.scale = saved; AgentPaneLayout.splitsEnabled = gate }
        AgentPaneLayout.splitsEnabled = true
        for scale: CGFloat in [0.7, 0.85, 1.0] {
            ThemeRuntime.scale = scale
            let m = windowModel(store([session("api", .idle)]))
            m.setVisible(true)
            defer { m.close() }
            m.select(.live(paneKey("api")))
            var steps: [Bool] = []
            for w in stride(from: 480 * scale, through: 220 * scale, by: -10 * scale) {
                let s = bandSnapshot(of: AgentWindowBand(model: m), CGSize(width: w, height: AgentWindowBand.height))
                let tag = "\(w) at \(scale)"
                XCTAssertEqual(ThemeRuntime.scale, scale, "#1512: the snapshot kept the scale (\(tag))")
                let band = CGRect(x: 0, y: 0, width: w, height: AgentWindowBand.height).insetBy(dx: -1, dy: -1)
                for k in ["sidebar", "all"] { XCTAssertTrue(band.contains(try XCTUnwrap(s[k], "\(k) never goes (\(tag))")), "\(k) in the band (\(tag))") }
                let layout = s["layout"] != nil
                if steps.last != layout { steps.append(layout) }
            }
            XCTAssertEqual(steps, [true, false], "the layout slot goes once and never comes back at \(scale)")
        }
    }

    /// Turns this process's accessibility tree on, as an AX client's attribute write would; the closure puts both
    /// attributes back as read (the R1137-1 rule). Main actor, called from a row's defer.
    @MainActor
    func bandAXOn() -> @MainActor () -> Void { AXTreeSupport.axOn() }

    /// The accessibility tree of `view` hosted at `size` in a never-shown borderless window, read until every name in
    /// `until` is there (bounded at 5 s, no fixed wait), and the window's frame on the screen (bottom-left origin).
    @MainActor
    func bandTree<V: View>(_ view: V, _ size: CGSize, until: [String]) -> (tree: [(names: [String], frame: CGRect)], screen: CGRect) {
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        defer { win.contentView = nil; win.close() }
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        win.contentView = host
        var tree: [(names: [String], frame: CGRect)] = []
        func ready() -> Bool { until.allSatisfy { n in tree.contains { $0.names.contains(n) } } }
        let ceiling = Date().addingTimeInterval(5)
        repeat {
            settle(host)
            tree = []
            bandAX(host, &tree)
        } while !ready() && Date() < ceiling
        XCTAssertFalse(win.isVisible, "never shown")
        return (tree, win.convertToScreen(CGRect(origin: .zero, size: size)))
    }

    /// How many elements of `tree` read `name`.
    func bandCount(_ tree: [(names: [String], frame: CGRect)], _ name: String) -> Int {
        tree.filter { $0.names.contains(name) }.count
    }

    /// 13 and 9.1 on the real accessibility tree of the root view in a never-shown window, the split gate on: nothing in
    /// the band's row is read but its button (the empty layout and All slots add no element; #3351: the band is there for
    /// the hidden sidebar only) and, #1471, no detail-level button is read anywhere in the window.
    @MainActor
    func testAgentWindowBandReadsNothingAndNoPickerIsLeft() throws {
        let restoreAX = bandAXOn()
        let saved = ThemeRuntime.scale, gate = AgentPaneLayout.splitsEnabled
        defer { ThemeRuntime.scale = saved; AgentPaneLayout.splitsEnabled = gate; restoreAX() }
        ThemeRuntime.scale = 1.0
        AgentPaneLayout.splitsEnabled = true
        let m = windowModel(store([session("api", .idle)]))
        m.setVisible(true)
        defer { m.close() }
        m.select(.live(paneKey("api")))
        bandSidebarHidden(m)
        let size = CGSize(width: 1600, height: 900)
        let (tree, screen) = bandTree(AgentWindowRootView(model: m, scrolls: false), size, until: ["Session actions", "Show sidebar"])
        XCTAssertTrue(tree.contains { $0.names.contains("Session actions") }, "the header was read")
        for n in ["Focused view", "Default view", "Verbose view"] {
            XCTAssertEqual(bandCount(tree, n), 0, "#1471: \"\(n)\" is never read")
        }
        // The band's row in screen coordinates (bottom-left origin): the window's top 30·s.
        let row = CGRect(x: screen.minX, y: screen.maxY - AgentWindowBand.height, width: size.width, height: AgentWindowBand.height)
        let inBand = tree.filter { !$0.names.isEmpty && $0.frame.width > 0 && row.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        XCTAssertEqual(Set(inBand.flatMap(\.names)), ["Show sidebar"], "nothing but the button is read in the band")
    }

    /// #1470 a2: the full sidebar's width at the current scale: TIP's sz(290), plus how much wider the full row's chip
    /// column (all 18 chips) is than the nine Command chips', measured from the chip views as the product does
    /// (AgentWindowModel.digitColumnExtra). The pane area starts 1 pt (the line) right of it.
    @MainActor
    func measuredSidebarWidth() -> CGFloat {
        let w = AgentSidebarRowView.idealWidths(AgentSidebarRowView.digitColumn, AgentSidebarRowView.miniDigitColumn)
        XCTAssertEqual(w.count, 2, "the chip columns were measured")
        let extra = max(0, (w.first ?? 0) - (w.last ?? 0))
        XCTAssertGreaterThan(extra, 0, "#1470: the 18 chips' column is wider than the nine's")
        return sz(290) + extra
    }

    /// #1224 (the supervisor's decision, 2026-11-14): with the split gate off (the product) the window is the parent's.
    /// No band is laid out (no probe frame at all); the pane area is the whole column (paneAreaFrame and the size the
    /// view writes; a click in the top 30 points is the pane's, as before); #1471: no detail-level picker anywhere, and the
    /// window reads no picker button.
    /// At UI scale 1.0 in a 1600 x 900 content; the column's left edge from measuredSidebarWidth (#1470 a2).
    @MainActor
    func testAgentWindowGateOffHasNoBandAndNoPicker() throws {
        let restoreAX = bandAXOn()
        let saved = ThemeRuntime.scale, gate = AgentPaneLayout.splitsEnabled
        defer { ThemeRuntime.scale = saved; AgentPaneLayout.splitsEnabled = gate; restoreAX() }
        ThemeRuntime.scale = 1.0
        AgentPaneLayout.splitsEnabled = false
        XCTAssertFalse(AgentWindowBand.shown, "one gate: the split gate")
        let a = session("api", .idle)
        let m = windowModel(store([a]))
        m.setVisible(true)
        defer { m.close() }
        m.select(.live(paneKey("api")))
        let size = CGSize(width: 1600, height: 900)
        let seen = bandSnapshot(m, size)
        XCTAssertTrue(seen.isEmpty, "no band and no band slot is laid out: \(seen.keys)")
        let lead = measuredSidebarWidth() + 1
        XCTAssertEqual(m.paneAreaFrame(in: size), CGRect(x: lead, y: 0, width: 1600 - lead, height: 900), "the parent's pane area")
        XCTAssertEqual(m.paneArea.width, 1600 - lead, accuracy: 0.5, "the view's pane area: the whole column")
        XCTAssertEqual(m.paneArea.height, 900, accuracy: 0.5, "the view's pane area: the whole height")
        m.keyFocus = .sidebar
        XCTAssertFalse(m.mouseDown(at: CGPoint(x: 341, y: 15), in: size))
        XCTAssertEqual(m.keyFocus, .pane, "a click in the top 30 points is the pane's, as before")
        let tree = bandTree(AgentWindowRootView(model: m, scrolls: false), size, until: ["Session actions"]).tree
        XCTAssertTrue(tree.contains { $0.names.contains("Session actions") }, "the header was read")
        for n in ["Focused view", "Default view", "Verbose view"] {
            XCTAssertEqual(bandCount(tree, n), 0, "#1471: \"\(n)\" is never read: every pane is a terminal, no picker")
        }
    }

    /// #1224: with the split gate on the band is laid out (one row of 30 points at 1.0 over the column) and
    /// the pane area starts under it (paneAreaFrame and the size the view writes); #1471: no picker slot.
    @MainActor
    func testAgentWindowGateOnTheBandIsLaidOutWithNoPicker() throws {
        let pixel = AXTreeSupport.devicePixel   // CI backs at 1x (a pixel is 1 pt there, 0.5 pt at 2x): never a literal 0.5
        let restoreAX = bandAXOn()
        let saved = ThemeRuntime.scale, gate = AgentPaneLayout.splitsEnabled
        defer { ThemeRuntime.scale = saved; AgentPaneLayout.splitsEnabled = gate; restoreAX() }
        ThemeRuntime.scale = 1.0
        AgentPaneLayout.splitsEnabled = true
        XCTAssertTrue(AgentWindowBand.shown, "one gate: the split gate")
        let a = session("api", .idle)
        let m = windowModel(store([a]))
        m.setVisible(true)
        defer { m.close() }
        m.select(.live(paneKey("api")))
        bandSidebarHidden(m)
        let size = CGSize(width: 1600, height: 900)
        let seen = bandSnapshot(m, size)
        let band = try XCTUnwrap(seen["band"], "the band is laid out")
        XCTAssertEqual(band.width, 1600, accuracy: pixel)
        XCTAssertEqual(band.height, 30, accuracy: pixel)
        XCTAssertTrue(seen["picker"] == nil, "#1471: no picker slot in the band")
        XCTAssertEqual(m.paneAreaFrame(in: size), CGRect(x: 0, y: 30, width: 1600, height: 870), "the pane area under the band")
        XCTAssertEqual(m.paneArea.height, 870, accuracy: 0.5, "the view's pane area: the column less the band")
    }

    /// #3351: the band's one reason: the sidebar hidden, on this model only (the preference is put back at once).
    @MainActor
    func bandSidebarHidden(_ m: AgentWindowModel) {
        let d = Preferences.defaults, saved = d.object(forKey: Self.sidebarKey)
        defer { if let saved { d.set(saved, forKey: Self.sidebarKey) } else { d.removeObject(forKey: Self.sidebarKey) } }
        if m.sidebarShown { m.toggleSidebar() }
        XCTAssertTrue(!m.sidebarShown && AgentWindowBand.shows(m), "the sidebar hidden, the band shows")
    }

    /// An AX client's walk: the names it is shown (AXDescription, AXTitle, AXValue; none for an ignored node) and the frame.
    @MainActor
    func bandAX(_ e: Any, _ out: inout [(names: [String], frame: CGRect)], depth: Int = 0) {
        guard depth < 40, let o = e as? NSObject else { return }
        func text(_ key: String) -> String {
            guard o.responds(to: Selector(key)) else { return "" }
            let v = o.value(forKey: key)
            return (v as? String) ?? (v as? NSAttributedString)?.string ?? ""
        }
        let ignored = !NSAccessibility.unignoredChildren(from: [o]).contains { ($0 as AnyObject) === o }
        let frame = o.responds(to: Selector(("accessibilityFrame")))
            ? (o.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero : .zero
        let names = ignored ? [] : ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].map(text).filter { !$0.isEmpty }
        out.append((names, frame))
        for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { bandAX(k, &out, depth: depth + 1) }
    }
}

/// A window whose backing scale can be pinned (see KeyMappingRowLayoutTests): SwiftUI snaps the hosted views to it.
private final class BandFixedBackingWindow: NSWindow {
    var fixedBacking: CGFloat?
    override var backingScaleFactor: CGFloat { fixedBacking ?? super.backingScaleFactor }
}
