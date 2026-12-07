import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp

#if DEBUG
/// #900 (#831 B2 step 6b2e; spec 3.4, 7.2, 8.1; R900-4b-1, R900-4b-2, R900-6b1-3): what the split work costs a window.
/// The three geometry probes attach no observer while nil; the too-small tier is a published value written only on a
/// change and only with the split gate on; the menus' dry runs per body pass do not grow with the sidebar's rows and are
/// none with the gate off. Offscreen only: every view is hosted in a borderless window that is never ordered in; no
/// event is built or posted; no menu is opened (counts come from the model's DEBUG counter); the accessibility flags go
/// on this process only (AXTreeSupport) and back. The split gate and the UI scale are saved, set and restored in a
/// defer. Sessions are fakes. Every closure here runs on the main actor (the sinks fire on the writer's thread, the
/// probes from SwiftUI's layout). Filter: 'AgentWindowD1Tests/testPaneCost'.
extension AgentWindowD1Tests {
    /// The root view of `m`, hosted at `size` in a never-shown window; `body` gets the host; the window is torn down after.
    @MainActor
    func paneCostHosted(_ m: AgentWindowModel, _ size: CGSize, _ body: (NSHostingView<AgentWindowRootView>) -> Void) {
        let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered,
                           defer: true)
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentWindowRootView(model: m, scrolls: false))
        host.frame = CGRect(origin: .zero, size: size)
        win.contentView = host
        defer { win.contentView = nil; win.close() }
        body(host)
        XCTAssertFalse(win.isVisible, "never on screen")
    }

    // MARK: Item 1 (R900-4b-2): no observer while a probe is nil

    /// With every probe nil (the product), the window's sidebar rows, band and panes run no geometry callback, gate off
    /// and on, through hosting and a resize; with the row probe set the same window does (the counter is live).
    @MainActor
    func testPaneCostNoProbeObserverWhileTheProbesAreNil() {
        let saved = ThemeRuntime.scale
        let restoreModes = transcriptMode(["api", "web"])
        defer { ThemeRuntime.scale = saved; restoreModes(); AgentSidebarRowView.probe = nil }
        ThemeRuntime.scale = 1.0
        XCTAssertTrue(AgentSidebarRowView.probe == nil && AgentWindowBand.probe == nil && AgentPaneArea.probe == nil)
        for on in [false, true] {
            withTreeGate(on) {
                let m = windowModel(store([session("api", .idle), session("web", .idle)]))
                defer { m.close() }
                m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
                m.setVisible(true)
                let before = agentProbeCallbacks
                paneCostHosted(m, CGSize(width: 1600, height: 900)) { host in
                    settle(host)
                    host.frame = CGRect(x: 0, y: 0, width: 1400, height: 800)
                    settle(host)
                }
                XCTAssertEqual(agentProbeCallbacks, before, "no probe set: no geometry callback (gate \(on))")
            }
        }
        withTreeGate(false) {
            let m = windowModel(store([session("api", .idle)]))
            defer { m.close() }
            m.setVisible(true)
            let box = PaneProbeBox()
            AgentSidebarRowView.probe = { kind, title, r in box.seen["\(kind) \(title)"] = r }   // before the view
            let before = agentProbeCallbacks
            paneCostHosted(m, CGSize(width: 1600, height: 900)) { host in settle(host) }
            AgentSidebarRowView.probe = nil
            XCTAssertTrue(box.seen["title api"] != nil, "the row probe set before the view is built: the title reports")
            XCTAssertGreaterThan(agentProbeCallbacks, before, "and the counter sees it")
        }
    }

    // MARK: Item 2 (R900-4b-1): the too-small tier

    /// Gate on, A | B: a resize across the too-small line flips the tier once and publishes once, and the "in view" rows
    /// follow; a resize that stays on one side writes nothing; back across, once more. A layout change that crosses the
    /// line moves the stored tier too, so the next resize back is seen. Gate off: the same resizes write nothing.
    @MainActor
    func testPaneCostTierFlipsOnceAcrossTheLineAndNeverWithTheGateOff() {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1.0
        let web = AgentSidebar.RowID.live(paneKey("web"))
        let big = CGRect(x: 0, y: 0, width: 3000, height: 1000), big2 = CGRect(x: 0, y: 0, width: 2800, height: 900)
        let small = CGRect(x: 0, y: 0, width: 400, height: 300), small2 = CGRect(x: 0, y: 0, width: 420, height: 320)
        for on in [true, false] {
            withTreeGate(on) {
                let m = windowModel(store([session("api", .idle), session("web", .idle)]))
                defer { m.close() }
                m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
                m.paneArea = big
                XCTAssertFalse(m.paneTooSmall)
                var sends = 0
                let sink = m.objectWillChange.sink { _ in sends += 1 }
                defer { sink.cancel() }
                let changes = m.paneAreaChanges
                m.paneArea = small
                XCTAssertEqual(m.paneTooSmall, on, "too small (gate \(on))")
                XCTAssertEqual(sends, on ? 1 : 0, "across the line: one publish, gate on only")
                XCTAssertEqual(m.inViewRows, [], "too small: none in view")
                m.paneArea = small2
                XCTAssertEqual(sends, on ? 1 : 0, "still too small: nothing written")
                m.paneArea = big
                XCTAssertFalse(m.paneTooSmall)
                XCTAssertEqual(sends, on ? 2 : 0, "back across: one more publish, gate on only")
                XCTAssertEqual(m.inViewRows, on ? [web] : [], "the glyph rows follow")
                m.paneArea = big2
                XCTAssertEqual(sends, on ? 2 : 0, "still fits: nothing written")
                XCTAssertEqual(m.paneAreaChanges, changes + 4, "every size reached the model")
            }
        }
        withTreeGate(true) {
            let m = windowModel(store([session("api", .idle), session("web", .idle)]))
            defer { m.close() }
            m.paneArea = CGRect(x: 0, y: 0, width: 500, height: 600)
            XCTAssertFalse(m.paneTooSmall, "one pane is never too small")
            m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
            XCTAssertTrue(m.paneTooSmall, "two panes of 250 points: the layout's change moved the tier")
            var sends = 0
            let sink = m.objectWillChange.sink { _ in sends += 1 }
            defer { sink.cancel() }
            m.paneArea = big
            XCTAssertFalse(m.paneTooSmall)
            XCTAssertEqual(sends, 1, "the resize back across the line is seen")
        }
    }

    /// #1697 (QA n37): a fresh model's pane area is unmeasured (.zero) until the view's first pass; a layout adopted then
    /// is not too small, so the first pass draws no band (no 30 pt jump when a layout opens). Measured, the tier works.
    @MainActor
    func testPaneCostUnmeasuredAreaIsNotTooSmallAndDrawsNoBand() {
        let names = ["api", "web", "db"]
        let restoreModes = transcriptMode(names)
        defer { restoreModes() }
        withTreeGate(true) {
            let m = windowModel(store(names.map { session($0, .idle) }))
            m.setVisible(true)
            defer { m.close() }
            XCTAssertEqual(m.paneArea, .zero, "unmeasured")
            m.adopt(paneLayout(names.map { paneTarget($0) }))
            XCTAssertFalse(m.paneTooSmall, "an unmeasured area is not too small")
            XCTAssertFalse(AgentWindowBand.shows(m), "no band for it")
            XCTAssertTrue(bandSnapshot(m, CGSize(width: 1600, height: 900)).isEmpty, "the first pass draws no band")
            m.paneArea = CGRect(x: 0, y: 0, width: 400, height: 300)
            XCTAssertTrue(m.paneTooSmall, "measured too small: the tier is set")
        }
    }

    /// #1698 (QA R1697 n35): the band the too-small tier raises takes 30 pt from the pane area; the tier is measured
    /// without it, so a pane column that fits two rows without the band tiles every pane after growing from too small
    /// (the window, hosted offscreen and never shown, settles with no band), and stepping the column down and back up
    /// flips the tier at the same height both ways, each step settled after one re-measure (no loop).
    @MainActor
    func testPaneCostTooSmallTierIgnoresItsOwnBandNoHysteresis() {
        let saved = ThemeRuntime.scale
        let restoreModes = transcriptMode(["api", "web"])
        defer { ThemeRuntime.scale = saved; restoreModes() }
        ThemeRuntime.scale = 1.0
        withTreeGate(true) {
            let m = windowModel(store([session("api", .idle), session("web", .idle)]))
            m.setVisible(true)
            defer { m.close() }
            m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
            let width: CGFloat = 1000, minH = m.paneMinimum.height, band = AgentWindowBand.height
            @MainActor func fits(_ h: CGFloat) -> Bool {
                if case .tiled = m.layout.frames(in: CGRect(x: 0, y: 0, width: width, height: h), minimum: m.paneMinimum, splitsEnabled: true) { true } else { false }
            }
            // What the view does: it measures the pane column less the band when the band shows.
            @MainActor func feed(_ column: CGFloat) {
                m.paneArea = CGRect(x: 0, y: 0, width: width, height: column - (AgentWindowBand.shows(m) ? band : 0))
            }
            // Row 2: down then up across the line; the tier is the band-less fit at every height, both ways.
            let down = Array(stride(from: minH + 40, through: minH - 40, by: -5)), up = Array(down.reversed())
            var flips: [CGFloat] = [], prev = false
            for h in down + up {
                feed(h); feed(h)   // the measure, then the re-measure after the band came or went
                let tier = m.paneTooSmall, changes = m.paneAreaChanges
                feed(h)
                XCTAssertEqual(m.paneAreaChanges, changes, "settled after one re-measure at \(h)")
                XCTAssertEqual(m.paneTooSmall, tier, "no loop at \(h)")
                XCTAssertEqual(tier, !fits(h), "the tier is the band-less fit at \(h)")
                XCTAssertEqual(AgentWindowBand.shows(m), tier, "the band follows the tier at \(h)")
                if tier != prev { flips.append(h); prev = tier }
            }
            XCTAssertEqual(flips.count, 2, "one flip down, one flip up: \(flips)")
            XCTAssertEqual(flips.first.map { $0 + 5 }, flips.last, "the same line both ways: \(flips)")
            // Row 1, drawn: too small, then the window grows to a column inside the band's strip.
            feed(minH - 40); feed(minH - 40)
            XCTAssertTrue(m.paneTooSmall && AgentWindowBand.shows(m), "too small, the band is up")
            let column = minH + band / 2
            XCTAssertTrue(fits(column) && !fits(column - band), "the column is inside the strip")
            let size = CGSize(width: AgentWindowModel.fullSidebarWidth + 1 + width, height: column)
            let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: AgentWindowRootView(model: m, scrolls: false))
            host.frame = CGRect(origin: .zero, size: size)
            win.contentView = host
            for _ in 0..<3 { settle(host) }
            XCTAssertFalse(win.isVisible, "never on screen")
            win.contentView = nil
            win.close()
            XCTAssertFalse(m.paneTooSmall, "grown into the strip: not too small")
            XCTAssertFalse(AgentWindowBand.shows(m), "no band")
            XCTAssertEqual(m.paneArea.height, column, "the panes have the whole column")
            XCTAssertEqual(m.paneFrames(in: m.paneArea).count, 2, "every pane tiled")
        }
    }

    /// #1699 (QA R1698 n38): the tier's lift of its own band applies only when the band is up for no other reason. Full
    /// mode with the sidebar hidden (the glyph's band is up whatever the tier says): a pane column inside the 30 pt
    /// strip, which fits only without the band, is really 30 pt short, so the tier stays on and the band stays.
    @MainActor
    func testPaneCostTooSmallTierIsNotLiftedWhenTheGlyphBandIsUp() throws {
        let restoreModes = transcriptMode(["api", "web"])
        defer { restoreModes() }
        try withSidebarRow(gate: true) {
            Preferences.agentWindowSidebarHidden = true   // the in-memory test defaults; put back by the row
            let m = windowModel(store([session("api", .idle), session("web", .idle)]))
            m.setVisible(true)
            defer { m.close() }
            m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
            XCTAssertTrue(m.sidebarMode == .full && !m.sidebarShown, "Full mode, sidebar hidden")
            XCTAssertTrue(AgentWindowBand.showsBesidesTier(m) && AgentWindowBand.shows(m), "the glyph's band is up")
            let width: CGFloat = 1000, band = AgentWindowBand.height
            @MainActor func fits(_ h: CGFloat) -> Bool {
                if case .tiled = m.layout.frames(in: CGRect(x: 0, y: 0, width: width, height: h), minimum: m.paneMinimum, splitsEnabled: true) { true } else { false }
            }
            let column = m.paneMinimum.height + band / 2
            XCTAssertTrue(fits(column) && !fits(column - band), "the column is inside the strip")
            // The view feeds the column less the band. The tier is read before the lift, so the second feed (a new size,
            // still inside the strip: paneArea syncs only on a change) is the one that would lift it to fit.
            let changes = m.paneAreaChanges
            for (i, h) in [column - band, column - band + 1].enumerated() {
                m.paneArea = CGRect(x: 0, y: 0, width: width, height: h)
                XCTAssertEqual(m.paneAreaChanges, changes + i + 1, "feed \(i + 1) reached the tier")
                XCTAssertTrue(!fits(h) && fits(h + band), "\(h) is inside the strip")
                XCTAssertTrue(m.paneTooSmall, "the pane area at \(h) is short: too small, not lifted")
                XCTAssertTrue(AgentWindowBand.shows(m), "the band stays at \(h)")
            }
        }
    }

    /// The drawn check, through the window's own sidebar (never shown): gate on with A | B the other pane's row has the
    /// glyph and reads "in view"; a window resize that only crosses the too-small line redraws the row (the label loses
    /// "in view") with no other change of the model, and every frame the probes report after keeps its place (the slot,
    /// the title). Gate off: no slot or glyph ever, no "in view", and the tier is never written.
    @MainActor
    func testPaneCostResizeAcrossTheLineRedrawsTheSidebarGlyphInPlace() {
        let saved = ThemeRuntime.scale
        let restoreModes = transcriptMode(["api", "web"])
        let restoreAX = AXTreeSupport.axOn()
        defer { ThemeRuntime.scale = saved; restoreModes(); restoreAX(); AgentSidebarRowView.probe = nil }
        ThemeRuntime.scale = 1.0
        for on in [true, false] {
            withTreeGate(on) {
                let m = windowModel(store([session("api", .idle), session("web", .idle)]))
                defer { m.close() }
                m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
                let wide = CGSize(width: 1600, height: 900), narrow = CGSize(width: 750, height: 900)
                m.paneArea = zoomViewArea(wide)
                m.setVisible(true)
                let box = PaneProbeBox()
                AgentSidebarRowView.probe = { kind, title, r in box.seen["\(kind) \(title)"] = r }   // before the view
                paneCostHosted(m, wide) { host in
                    func webLabels(_ t: [AXTreeNode]) -> [String] { t.map(\.label).filter { $0.hasPrefix("web") } }
                    let before = AXTreeSupport.poll(host) { t in
                        on ? webLabels(t).contains { $0.contains("in view") } : !webLabels(t).isEmpty
                    }
                    XCTAssertEqual(webLabels(before).contains { $0.contains("in view") }, on, "before (gate \(on))")
                    XCTAssertFalse(m.paneTooSmall)
                    let drawn = box.seen
                    XCTAssertTrue(drawn["title web"] != nil, "the row drawn: \(drawn.keys.sorted())")
                    XCTAssertEqual(drawn["glyph web"] != nil, on, "the glyph slot, gate on only")
                    box.seen = [:]
                    var sends = 0
                    let sink = m.objectWillChange.sink { _ in sends += 1 }
                    defer { sink.cancel() }
                    host.frame = CGRect(origin: .zero, size: narrow)
                    let after = AXTreeSupport.poll(host) { t in
                        !webLabels(t).isEmpty && !webLabels(t).contains { $0.contains("in view") }
                    }
                    XCTAssertFalse(webLabels(after).isEmpty, "the row is still drawn")
                    XCTAssertFalse(webLabels(after).contains { $0.contains("in view") }, "too small: not in view (gate \(on))")
                    XCTAssertEqual(m.paneTooSmall, on, "the tier, gate on only")
                    XCTAssertEqual(sends, on ? 1 : 0, "the tier's publish alone")
                    for (k, r) in box.seen where k.hasSuffix(" web") {
                        let was = drawn[k] ?? drawn[k.replacingOccurrences(of: "slot ", with: "glyph ")]
                        XCTAssertTrue(was.map { abs($0.minX - r.minX) < 0.5 && abs($0.width - r.width) < 0.5 } ?? false,
                                      "\(k) keeps its place: \(String(describing: was)) -> \(r)")
                    }
                    XCTAssertTrue((Array(drawn.keys) + Array(box.seen.keys)).allSatisfy {
                        on || (!$0.hasPrefix("slot") && !$0.hasPrefix("glyph"))
                    }, "gate off: no slot")
                }
                AgentSidebarRowView.probe = nil
            }
        }
    }

    // MARK: Item 3 (R900-6b1-3, the header menus): dry runs per body pass

    /// The model's dry runs (showing, splitting) while the root view of a window with `extra` more idle sessions than
    /// api and web (A | B) is hosted tall enough to build every row, then in one more body pass (a publish that changes
    /// nothing). No menu is opened: SwiftUI builds what it builds and the counter says how many ran.
    @MainActor
    func paneCostDryRuns(extra: Int, gate on: Bool) -> (rows: Int, hosting: Int, pass: Int, snapshots: Int) {
        var out = (rows: 0, hosting: -1, pass: -1, snapshots: -1)
        let names = ["api", "web"] + (0..<max(0, extra)).map { "s\($0)" }
        let restoreModes = transcriptMode(["api", "web"])
        defer { restoreModes() }
        withTreeGate(on) {
            let m = windowModel(store(names.map { session($0, .idle) }))
            defer { m.close() }
            m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
            let size = CGSize(width: 1600, height: 4000)
            m.paneArea = zoomViewArea(size)
            m.setVisible(true)
            out.rows = m.sections.flatMap(\.rows).count
            let start = m.dryRuns, snaps = AgentRowMenu.snapshotCalls
            paneCostHosted(m, size) { host in
                settle(host)
                out.hosting = m.dryRuns - start
                let mid = m.dryRuns
                m.objectWillChange.send()   // one more body pass of the sidebar and the headers; nothing changed
                settle(host)
                out.pass = m.dryRuns - mid
                out.snapshots = AgentRowMenu.snapshotCalls - snaps   // hosting and the extra pass: no row builds its menu
            }
        }
        return out
    }

    /// Gate off: no dry run at all, hosting or passing. Gate on: one body pass costs the same with 50 rows as with 10
    /// (the rows' menus add nothing per pass). The measured counts are printed for the report.
    @MainActor
    func testPaneCostMenuDryRunsDoNotGrowWithTheRowsAndAreNoneWithTheGateOff() {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1.0
        let off = paneCostDryRuns(extra: 48, gate: false)
        let on10 = paneCostDryRuns(extra: 8, gate: true)
        let on50 = paneCostDryRuns(extra: 48, gate: true)
        print("PANE COST COUNT gate off 50 rows: \(off); gate on 10 rows: \(on10); gate on 50 rows: \(on50)")
        XCTAssertEqual(off.rows, 50)
        XCTAssertEqual(on10.rows, 10)
        XCTAssertEqual(on50.rows, 50)
        XCTAssertEqual(off.hosting, 0, "gate off: no dry run while the window is built")
        XCTAssertEqual(off.pass, 0, "gate off: no dry run per body pass")
        XCTAssertGreaterThanOrEqual(on50.pass, 0)
        XCTAssertEqual(on50.snapshots, 0, "a body pass of the sidebar builds no row menu snapshot (#2473)")
        XCTAssertEqual(on10.snapshots, 0)
        XCTAssertEqual(on50.pass, on10.pass, "gate on: a body pass costs the same with 50 rows as with 10")
    }

    // MARK: #2168: a static probe hears only the rig's own tree

    final class ProbedWidth: ObservableObject {
        @Published var w: CGFloat
        init(_ w: CGFloat) { self.w = w }
    }

    /// One probed part `width.w` wide in the row's coordinate space; the width is observed, so a change lays it out again.
    struct ProbedPart: View {
        @ObservedObject var width: ProbedWidth
        var body: some View {
            Color.clear.frame(width: width.w, height: 10).modifier(AgentSidebarRowProbe(kind: "part", title: "x"))
                .frame(width: 400, height: 40, alignment: .topLeading).coordinateSpace(.named(agentSidebarRowSpace))
        }
    }

    /// #2168 (QA Rf552137b n1, the #2142 CI reds): a first rig sets the row probe and hosts a window; a second rig sets the
    /// probe again and hosts its own; the first window stays alive and lays out again at a new width. The second rig hears
    /// its own window only; the old window's observer did run (the callback counter moved) and its frame is dropped. Red
    /// at the parent (the probe was one global closure: "w 300" reaches the second rig's box). Never on screen.
    @MainActor
    func testPaneCostAnOldWindowNeverReportsIntoALaterRigsProbe() {
        defer { AgentSidebarRowView.probe = nil }
        func rig(_ w: CGFloat) -> (width: ProbedWidth, box: PaneProbeBox, win: NSWindow, host: NSView) {
            let width = ProbedWidth(w), box = PaneProbeBox()
            AgentSidebarRowView.probe = { _, _, r in box.seen["w \(Int(r.width))"] = r }
            let (win, host) = AXTreeSupport.hosted(ProbedPart(width: width), CGSize(width: 400, height: 40))
            for _ in 0..<3 { settle(host) }
            return (width, box, win, host)
        }
        let old = rig(100)
        defer { old.win.contentView = nil; old.win.close() }
        XCTAssertEqual(Set(old.box.seen.keys), ["w 100"], "the first rig hears its window")
        let new = rig(200)
        defer { new.win.contentView = nil; new.win.close() }
        XCTAssertEqual(Set(new.box.seen.keys), ["w 200"], "the second rig hears its window")
        let before = agentProbeCallbacks
        old.width.w = 300   // the old window, alive, lays out again
        for _ in 0..<3 { settle(old.host); settle(new.host) }
        XCTAssertGreaterThan(agentProbeCallbacks, before, "premise: the old window laid out again and its observer ran")
        XCTAssertEqual(Set(new.box.seen.keys), ["w 200"], "the old window's frame is dropped: \(new.box.seen.keys.sorted())")
        XCTAssertFalse(old.win.isVisible || new.win.isVisible, "never on screen")
    }

    /// One part `width.w` wide plus, while `extra.w` > 0, a second part that many points wide: shown after the probe was set,
    /// it builds a fresh observer in a tree that already exists.
    struct ProbedPair: View {
        @ObservedObject var width: ProbedWidth
        @ObservedObject var extra: ProbedWidth
        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(width: width.w, height: 10).modifier(AgentSidebarRowProbe(kind: "part", title: "x"))
                if extra.w > 0 { Color.clear.frame(width: extra.w, height: 10).modifier(AgentSidebarRowProbe(kind: "part", title: "y")) }
            }
            .frame(width: 400, height: 40, alignment: .topLeading).coordinateSpace(.named(agentSidebarRowSpace))
        }
    }

    /// #2238 (#2235 left 1): two earlier rigs stay alive while a later rig sets the row probe. (a) The probed rig's window
    /// lays out again before the later rig's window exists; (b) a window built while no probe was set shows a new part
    /// after the later rig hosts its own, so a fresh observer is built in a tree that was never stamped. The later rig
    /// hears only its own window both times. Red at the parent: (a) AgentsWindow.swift `return s == generation || root ===
    /// newest` (the old window is still the newest tree: "w 300" reaches the box); (b) `stamp(root, anchor.born)` stamps the
    /// unstamped old tree with the new generation ("w 50" reaches the box). Never on screen.
    @MainActor
    func testPaneCostAnEarlierRigsTreeNeverReportsIntoALaterRigWhateverTheOrder() {
        defer { AgentSidebarRowView.probe = nil }
        func host(_ w: CGFloat) -> (width: ProbedWidth, extra: ProbedWidth, win: NSWindow, host: NSView) {
            let width = ProbedWidth(w), extra = ProbedWidth(0)
            let (win, host) = AXTreeSupport.hosted(ProbedPair(width: width, extra: extra), CGSize(width: 400, height: 40))
            for _ in 0..<3 { settle(host) }
            return (width, extra, win, host)
        }
        AgentSidebarRowView.probe = nil
        let quiet = host(70)   // built while no probe is set: no observer, never reported
        defer { quiet.win.contentView = nil; quiet.win.close() }
        let first = PaneProbeBox()
        AgentSidebarRowView.probe = { _, _, r in first.seen["w \(Int(r.width))"] = r }
        let probed = host(100)
        defer { probed.win.contentView = nil; probed.win.close() }
        XCTAssertEqual(Set(first.seen.keys), ["w 100"], "premise: the first rig hears its window")

        let box = PaneProbeBox()
        AgentSidebarRowView.probe = { _, _, r in box.seen["w \(Int(r.width))"] = r }
        var before = agentProbeCallbacks
        probed.width.w = 300   // (a) the earlier window lays out again before the later rig's window exists
        for _ in 0..<3 { settle(probed.host) }
        XCTAssertGreaterThan(agentProbeCallbacks, before, "premise: the earlier window's observer ran")
        XCTAssertTrue(box.seen.isEmpty, "(a) nothing from an earlier window: \(box.seen.keys.sorted())")

        let mine = host(200)
        defer { mine.win.contentView = nil; mine.win.close() }
        XCTAssertEqual(Set(box.seen.keys), ["w 200"], "the later rig hears its window: \(box.seen.keys.sorted())")
        before = agentProbeCallbacks
        quiet.extra.w = 50   // (b) a fresh observer in a tree built before the probe was set
        probed.extra.w = 60   // and one in the earlier probed tree
        for _ in 0..<3 { settle(quiet.host); settle(probed.host); settle(mine.host) }
        XCTAssertGreaterThan(agentProbeCallbacks, before, "premise: the fresh observers ran")
        XCTAssertEqual(Set(box.seen.keys), ["w 200"], "(b) only the later rig's own frame: \(box.seen.keys.sorted())")
        XCTAssertFalse(quiet.win.isVisible || probed.win.isVisible || mine.win.isVisible, "never on screen")
    }
}
#endif
