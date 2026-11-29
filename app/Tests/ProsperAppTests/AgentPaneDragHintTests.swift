import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2148 (operator: "i want the center one to be smaller ... when drag starts, to show some drop zones ... visually
/// indicate that groups are also a drop zone ... handle when user makes changes like presses cmd+d while dragging or
/// scrolling the sidebar"): the middle-third centre, the hints from the drag's start to its end on every pane and group
/// header, the AppKit drag whose end always fires. Offscreen only: never-shown windows, built NSEvents handed to the
/// pure rowDrag (never posted, never sent to a window), the drag source's end callback called directly with a bare
/// NSDraggingSession; no drag session is ever started.
extension AgentWindowD1Tests {

    /// Red at base: the band was min(side/4, sz(100)), so the centre was (100, 100, w-200, h-200) on a large pane.
    /// Mutants 2148-band-quarter and 2148-band-capped fail it.
    @MainActor
    func testPaneDragHintZoneTableIsTheMiddleThirdOnEveryShape() {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        let shapes: [(String, CGSize)] = [("small", CGSize(width: 90, height: 60)), ("square", CGSize(width: 1000, height: 1000)),
                                          ("wide", CGSize(width: 3000, height: 600)), ("tall", CGSize(width: 500, height: 2400))]
        for scale: CGFloat in [0.7, 1.0] {
            ThemeRuntime.scale = scale
            for (name, s) in shapes {
                let w = s.width / 3, h = s.height / 3
                let why = "\(name) at \(scale)"
                func near(_ a: CGRect, _ b: CGRect) -> Bool {   // the inset's w - 2w/3 is w/3 to the last bit only
                    [(a.minX, b.minX), (a.minY, b.minY), (a.width, b.width), (a.height, b.height)].allSatisfy { abs($0 - $1) < 1e-9 }
                }
                let c = PaneLayout.dropRect(.centre, in: s), l = PaneLayout.dropRect(.edge(.left), in: s)
                let d = PaneLayout.dropRect(.edge(.down), in: s)
                XCTAssertTrue(near(c, CGRect(x: w, y: h, width: w, height: h)), "the middle third: \(why): \(c)")
                XCTAssertTrue(near(l, CGRect(x: 0, y: 0, width: w, height: s.height)), "\(why): \(l)")
                XCTAssertTrue(near(d, CGRect(x: 0, y: s.height - h, width: s.width, height: h)), "\(why): \(d)")
                let at = { (x: CGFloat, y: CGFloat) in PaneLayout.dropZone(at: CGPoint(x: x, y: y), in: s) }
                let inside: CGFloat = 0.01, out: CGFloat = 0.01
                XCTAssertEqual(at(w * (1 + inside), h * (1 + inside)), .centre, "the centre's top-left corner, inside: \(why)")
                XCTAssertEqual(at(2 * w * (1 - inside / 2), 2 * h * (1 - inside / 2)), .centre, "its bottom-right, inside: \(why)")
                XCTAssertEqual(at(w * (1 - out), s.height / 2), .edge(.left), "just left of it: \(why)")
                XCTAssertEqual(at(s.width - w * (1 - out), s.height / 2), .edge(.right), "just right of it: \(why)")
                XCTAssertEqual(at(s.width / 2, h * (1 - out)), .edge(.up), "just above it: \(why)")
                XCTAssertEqual(at(s.width / 2, s.height - h * (1 - out)), .edge(.down), "just below it: \(why)")
            }
        }
    }

    /// Red at base: no AgentRowDragSourceView or AgentDragHints (SwiftUI's onDrag had no end, so a drop on nothing, an
    /// Esc or a drop outside left nothing to clear). Every end path clears the hints, the drop on a pane included; the
    /// source outlives its row. Mutants 2148-end-keeps-active and 2148-end-keeps-hover fail it.
    @MainActor
    func testPaneDragHintSourceStartsAndEndsOnEveryPath() throws {
        try paneSwitcherModel(["api", "web", "db"], targets: ["api", "web"]) { m, panes in
            let b = try XCTUnwrap(panes.last)
            let hints = m.dragHints
            let session = NSDraggingSession()   // a bare session: the source reads nothing from it
            // (path, how the drag ends) for: a drop on a pane, Esc, a drop on nothing / outside / another app.
            for path in ["drop on a pane", "cancel", "outside"] {
                let src = AgentRowDragSourceView()
                src.token = try dropToken("db")
                XCTAssertFalse(hints.active, "control: no drag yet (\(path))")
                src.started(hints)
                XCTAssertTrue(hints.active, "the hints from the drag's start (\(path))")
                m.dropOver(b, at: CGPoint(x: 990, y: 400), in: Self.dropPane)
                XCTAssertEqual(m.dropHover?.zone, .edge(.right), "the hovered zone (\(path))")
                switch path {
                case "drop on a pane":
                    XCTAssertTrue(m.drop(try dropToken("db"), into: b, at: CGPoint(x: 500, y: 400), in: Self.dropPane))
                    XCTAssertTrue(m.dropHover == nil, "the drop clears the hover")
                    XCTAssertTrue(hints.active, "the hints stay until the session ends")
                    src.draggingSession(session, endedAt: .zero, operation: .copy)
                case "cancel":
                    src.draggingSession(session, endedAt: .zero, operation: [])
                default:
                    m.dropExit(b)
                    src.draggingSession(session, endedAt: NSPoint(x: -500, y: -500), operation: [])
                }
                XCTAssertFalse(hints.active, "no hints after the end (\(path))")
                XCTAssertTrue(m.dropHover == nil, "no hover after the end (\(path))")
                XCTAssertTrue(AgentRowDragSourceView.live == nil, "nothing held after the end (\(path))")
            }
            // The dragged session's row goes mid-drag: its source is held by the drag and still ends it.
            do {
                let src = AgentRowDragSourceView()
                src.token = try dropToken("db")
                src.started(hints)
            }
            m.dropOver(b, at: CGPoint(x: 500, y: 400), in: Self.dropPane)
            let held = try XCTUnwrap(AgentRowDragSourceView.live, "the drag holds its source")
            held.draggingSession(session, endedAt: .zero, operation: [])
            XCTAssertFalse(hints.active, "ended with its row gone")
            XCTAssertTrue(m.dropHover == nil && AgentRowDragSourceView.live == nil)
            // QA s1, i1 kept: a copy inside Prosper only, the row type only.
            let src = AgentRowDragSourceView()
            XCTAssertEqual(src.draggingSession(session, sourceOperationMaskFor: .withinApplication), .copy)
            XCTAssertEqual(src.draggingSession(session, sourceOperationMaskFor: .outsideApplication), [], "no other app takes a row")
            let item = AgentRowDragSourceView.pasteboardItem(try dropToken("api"))
            XCTAssertEqual(item.types, [.agentRow], "Prosper's own type only, never text")
            XCTAssertEqual(item.data(forType: .agentRow).map { String(decoding: $0, as: UTF8.self) }, try dropToken("api"))
        }
    }

    /// Built left-mouse events at `p` (window coordinates) for the pure rowDrag; never posted or sent.
    @MainActor
    func dragHintEvent(_ type: NSEvent.EventType, _ p: NSPoint, _ win: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber,
                                         context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
    }

    /// Red at base: no AgentsNSWindow.rowDrag (the drag was SwiftUI's). A down on a row's source arms it, a move under
    /// the slop stays a click, past it the drag starts once; an up disarms (the click is the row's); a down off any
    /// source, or on the window's move area, arms nothing. Mutants 2148-no-slop, 2148-up-keeps-armed and
    /// 2148-drag-area-arms fail it.
    @MainActor
    func testPaneDragHintWindowStartsTheDragOnlyPastTheSlop() throws {
        let size = CGSize(width: 300, height: 200)
        let row = Color.gray.frame(width: 200, height: 40).modifier(AgentRowDrag(token: "api"))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        let (win, host) = AXTreeSupport.hosted(row, size)
        defer { win.contentView = nil; win.close() }
        func mounted() -> AgentRowDragSourceView? { AgentRowDragSourceView.sources.allObjects.first { $0.window === win } }
        for _ in 0..<50 where mounted() == nil {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        let source = try XCTUnwrap(mounted(), "control: the row's source is in the window")
        XCTAssertTrue(source.hitTest(NSPoint(x: 10, y: 10)) == nil, "the source takes no hits: the row's click is the row's")
        let on = NSPoint(x: 100, y: size.height - 20), off = NSPoint(x: 250, y: 50)   // AppKit's y up: the row is on top
        var pending: (source: AgentRowDragSourceView, at: NSPoint)?
        func send(_ t: NSEvent.EventType, _ p: NSPoint) throws -> AgentRowDragSourceView? {
            AgentsNSWindow.rowDrag(try dragHintEvent(t, p, win), pending: &pending, in: win)
        }
        XCTAssertTrue(try send(.leftMouseDown, on) == nil)
        XCTAssertTrue(pending?.source === source, "a down on the row arms its source")
        XCTAssertTrue(try send(.leftMouseDragged, NSPoint(x: on.x + 2, y: on.y)) == nil, "under the slop: still a click")
        XCTAssertTrue(try send(.leftMouseDragged, NSPoint(x: on.x + 3, y: on.y)) === source, "past it: the drag starts")
        XCTAssertTrue(try send(.leftMouseDragged, NSPoint(x: on.x + 30, y: on.y)) == nil, "once")
        XCTAssertTrue(try send(.leftMouseUp, on) == nil)
        XCTAssertTrue(try send(.leftMouseDown, on) == nil)
        XCTAssertTrue(try send(.leftMouseUp, on) == nil)
        XCTAssertTrue(pending == nil, "an up disarms: the click stays the row's")
        XCTAssertTrue(try send(.leftMouseDragged, NSPoint(x: on.x + 30, y: on.y)) == nil, "no drag after a click")
        XCTAssertTrue(try send(.leftMouseDown, off) == nil)
        XCTAssertTrue(pending == nil, "a down off the row arms nothing: \(off) vs " + AgentRowDragSourceView.sources.allObjects
            .filter { $0.window === win }.map { "\($0.convert($0.bounds, to: nil)) visible \($0.convert($0.visibleRect, to: nil))" }
            .joined(separator: "; "))
        XCTAssertTrue(try send(.leftMouseDragged, NSPoint(x: off.x + 30, y: off.y)) == nil)
        XCTAssertFalse(win.isVisible, "never shown")

        // #1914 kept: a source over the window's move area (its gap draws nothing) leaves the window move alone.
        let gap = ZStack { AgentWindowDragArea(); Color.clear.frame(width: 200, height: 40).modifier(AgentRowDrag(token: "api")) }
        let (win2, host2) = AXTreeSupport.hosted(gap, size)
        defer { win2.contentView = nil; win2.close() }
        func dragView(_ v: NSView) -> Bool { v is AgentWindowDragView || v.subviews.contains(where: dragView) }
        for _ in 0..<50 where !dragView(host2) || !AgentRowDragSourceView.sources.allObjects.contains(where: { $0.window === win2 }) {
            host2.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        let mid = NSPoint(x: size.width / 2, y: size.height / 2)
        XCTAssertTrue(AgentRowDragSourceView.under(mid, in: win2) != nil, "control: a source under the point")
        XCTAssertTrue(AgentsNSWindow.rowDrag(try dragHintEvent(.leftMouseDown, mid, win2), pending: &pending, in: win2) == nil)
        XCTAssertTrue(pending == nil, "the move area keeps its press")
    }

    /// Red at base: dropHover was @Published on the model, so every hover change re-ran the pane tree's root
    /// (AgentPaneArea's body), and no pane drew hints. From the drag's start every pane's hint layer covers its live
    /// frame, after a ⌘D split (the new pane too) and a close; a hover change re-runs the hint layers only.
    /// Mutants 2148-hover-on-model, 2148-hints-always-off fail it.
    @MainActor
    func testPaneDragHintLayersFollowTheLiveLayoutAndSkipThePaneTree() throws {
        final class Seen { var hints: [UUID: CGRect] = [:], panes: [UUID: CGRect] = [:], areas = 0, layers = 0 }
        let seen = Seen()
        AgentPaneArea.probe = { kind, pane, r in
            if kind == "hints" { seen.hints[pane] = r } else if kind == "pane" { seen.panes[pane] = r }
        }
        AgentPaneArea.areaProbe = { seen.areas += 1 }
        AgentDropHintLayer.bodyProbe = { _ in seen.layers += 1 }
        defer { AgentPaneArea.probe = nil; AgentPaneArea.areaProbe = nil; AgentDropHintLayer.bodyProbe = nil }
        try withPaneMenu(true) {
            let (_, m, win, spin) = paneBodyRig([paneTarget("api"), paneTarget("web")])
            defer { win.contentView = nil; win.close(); m.close() }
            XCTAssertTrue(seen.hints.isEmpty, "no hints before a drag")
            @MainActor func covers(_ why: String) {
                let order = m.layout.order
                XCTAssertEqual(Set(seen.hints.keys).intersection(order).count, order.count, "every pane: \(why)")
                for id in order { assertSame(seen.hints[id], seen.panes[id], "the pane's live frame: \(why)") }
            }
            try withPaneBodies { take in
                _ = take()
                m.dragHints.begin()
                spin()
                covers("the drag's start")
                XCTAssertEqual(take(), [], "the start redraws no pane")
                let a = try XCTUnwrap(m.layout.order.first), size = try XCTUnwrap(seen.panes[a]).size
                seen.areas = 0; seen.layers = 0
                for p in [CGPoint(x: 5, y: size.height / 2), CGPoint(x: size.width / 2, y: size.height / 2),
                          CGPoint(x: size.width - 5, y: size.height / 2), CGPoint(x: size.width / 2, y: 5)] {
                    m.dropOver(a, at: p, in: size)
                    spin()
                }
                m.dropExit(a)
                spin()
                XCTAssertGreaterThan(seen.layers, 0, "the hint layers follow the hover")
                XCTAssertEqual(seen.areas, 0, "the pane tree's root is not re-run by a hover change")
                XCTAssertEqual(take(), [], "nor any pane")
                // ⌘D mid-drag: the new pane has hints too, the old ones follow their new frames.
                XCTAssertTrue(m.perform(.split(.columns)), "the split")
                spin()
                XCTAssertEqual(m.layout.order.count, 3, "control: three panes")
                covers("after a split")
                m.closePane(m.layout.focused)
                spin()
                XCTAssertEqual(m.layout.order.count, 2, "control: two panes")
                covers("after a close")
                m.dragHints.end()
                spin()
                XCTAssertFalse(m.dragHints.active)
            }
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// Red at base: no AgentGroupDropHint. Every group header (and only a group's) is marked while a row is dragged and
    /// unmarked after. Mutant 2148-group-hint-every-section and 2148-group-hint-stuck fail it.
    @MainActor
    func testPaneDragHintGroupHeadersAreMarkedDuringTheDragOnly() throws {
        final class Seen { var last: [String: Bool] = [:] }
        let seen = Seen()
        AgentGroupDropHint.probe = { seen.last[$0] = $1 }
        defer { AgentGroupDropHint.probe = nil }
        let st = store(["api", "api-qa", "web", "docs"].enumerated().map { session($1, .idle, ago: Double($0 + 1) * 10) })
        st.sessionGroups = [SessionGroup(id: "qa", name: "QA", pattern: "-qa$"), SessionGroup(id: "docs", name: "Docs", pattern: "^doc")]
        let m = windowModel(st)
        defer { m.close() }
        m.setVisible(true)
        let groups = Set(m.sections.filter { AgentSidebar.groupSessions($0) != nil }.map(\.title))
        XCTAssertEqual(groups.count, 2, "control: two group sections")
        let width = AgentWindowModel.fullSidebarWidth
        let (win, host) = AXTreeSupport.hosted(AgentSidebarView(model: m).frame(width: width, height: 900), CGSize(width: width, height: 900))
        defer { win.contentView = nil; win.close() }
        let spin = { for _ in 0..<6 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
        spin()
        XCTAssertEqual(Set(seen.last.keys), groups, "a mark on every group header and no other")
        XCTAssertTrue(seen.last.values.allSatisfy { !$0 }, "off before a drag")
        m.dragHints.begin()
        spin()
        XCTAssertTrue(seen.last.values.allSatisfy { $0 } && seen.last.count == groups.count, "on during the drag")
        m.dragHints.end()
        spin()
        XCTAssertTrue(seen.last.values.allSatisfy { !$0 }, "off after")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// The operator's render (PROSPER_RENDER_DIR): a 2-pane window mid-drag at scale 1, the right edge of pane 2 hovered,
    /// the group headers marked; and the same window with no drag. The control: the hints draw.
    @MainActor
    func testPaneDragHintRender() throws {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1
        try withPaneMenu(true) {
            let st = store(["api", "api-qa", "web", "docs"].enumerated().map { session($1, .idle, ago: Double($0 + 1) * 10) })
            st.sessionGroups = [SessionGroup(id: "qa", name: "QA", pattern: "-qa$"), SessionGroup(id: "docs", name: "Docs", pattern: "^doc")]
            let m = windowModel(st)
            defer { m.close() }
            _ = splitTerminals(m)
            let size = CGSize(width: 1200, height: 720)
            m.paneArea = CGRect(x: 0, y: 0, width: size.width - AgentWindowModel.fullSidebarWidth - 1, height: size.height)
            m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
            m.setVisible(true)
            let off = try render(AgentWindowRootView(model: m, scrolls: false), size: size, dark: true)
            try save(off, "drag-hints-off")
            m.dragHints.begin()
            let b = try XCTUnwrap(m.layout.order.last)
            m.dropOver(b, at: CGPoint(x: 500, y: 300), in: CGSize(width: 520, height: 720))
            XCTAssertEqual(m.dropHover?.zone, .edge(.right), "control: the right edge hovered")
            let on = try render(AgentWindowRootView(model: m, scrolls: false), size: size, dark: true)
            try save(on, "drag-hints-on")
            m.dragHints.end()
            XCTAssertNotEqual(on.representation(using: .png, properties: [:]), off.representation(using: .png, properties: [:]),
                              "the hints draw")
        }
    }
}
