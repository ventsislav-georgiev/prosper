import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2124 (OQ-220): too small (3.4), the panes the area drew stay mounted, hidden (AgentPaneKeptSizes): growing back shows
/// the same views, no host re-made; while hidden they are no accessibility element and take no hit. Offscreen only: the
/// root view in a borderless window that is never ordered in, resized by its frame; no event is built or posted (the hit
/// test is NSView.hitTest called with literal points); the accessibility flags go on this process only and are put back.
/// Filter: 'AgentWindowD1Tests/testPaneKept'.
extension AgentWindowD1Tests {
    static let keptNames = ["api", "web", "db"]
    static let keptWide = CGSize(width: 1600, height: 900)
    /// Three columns of 880 pt are under 300 pt each: too small.
    @MainActor static var keptNarrow: CGSize { CGSize(width: AgentWindowModel.fullSidebarWidth + 1 + 880, height: 700) }

    /// Three panes (api focused, first in tree order: the hidden ones are drawn after it), hosted at the wide size.
    @MainActor
    func keptRig(_ body: (AgentWindowModel, NSWindow, NSView) throws -> Void) throws {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1.0
        try withTreeGate(true) {
            let m = windowModel(store(Self.keptNames.map { session($0, .idle) }))
            _ = fakeTerminal(m)
            m.setVisible(true)
            defer { m.close() }
            m.select(.live(paneKey("api")))
            m.adopt(paneLayout(Self.keptNames.map { paneTarget($0) }))
            m.adopt(try m.layout.focus(try XCTUnwrap(m.layout.order.first)).get())
            let win = NSWindow(contentRect: CGRect(origin: .zero, size: Self.keptWide), styleMask: [.borderless], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            defer { win.contentView = nil; win.close() }
            let host = NSHostingView(rootView: AgentWindowRootView(model: m, scrolls: false))
            host.frame = CGRect(origin: .zero, size: Self.keptWide)
            win.contentView = host
            settle(host)
            try body(m, win, host)
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    @MainActor
    func keptResize(_ win: NSWindow, _ host: NSView, _ size: CGSize) {
        win.setContentSize(size)
        host.frame = CGRect(origin: .zero, size: size)
        settle(host)
    }

    /// Each pane's terminal host view, by pane (its controller's).
    @MainActor
    func keptHosts(_ m: AgentWindowModel, _ host: NSView) -> [UUID: AgentTerminalHostView] {
        let views = focusViews(host, AgentTerminalHostView.self)
        var out: [UUID: AgentTerminalHostView] = [:]
        for id in m.layout.order {
            guard let c = id == m.layout.focused ? m.terminal : m.runtimes[id]?.terminal else { continue }
            if let v = views.first(where: { $0.owner === c }) { out[id] = v }
        }
        return out
    }

    /// Wide, too small, wide: every pane's terminal host view is the same object throughout (none re-made, none dropped).
    @MainActor
    func testPaneKeptViewsSurviveATooSmallRoundTrip() throws {
        try keptRig { m, win, host in
            let wide = keptHosts(m, host)
            XCTAssertEqual(wide.count, 3, "a host per pane, tiled")
            XCTAssertEqual(m.shownPanes.count, 3)
            keptResize(win, host, Self.keptNarrow)
            XCTAssertEqual(m.shownPanes, [m.layout.focused], "too small: the focused pane alone is shown")
            let narrow = keptHosts(m, host)
            for (id, v) in wide { XCTAssertTrue(narrow[id] === v, "too small: pane \(id)'s host kept mounted") }
            keptResize(win, host, Self.keptWide)
            XCTAssertEqual(m.shownPanes.count, 3)
            let back = keptHosts(m, host)
            for (id, v) in wide { XCTAssertTrue(back[id] === v, "grown back: pane \(id)'s host is the same view") }
        }
    }

    /// Too small: no hidden pane's view is an accessibility element (its header's title button "web" / "db" and its "More"
    /// menu are read only while it is shown); the focused pane's are; grown back, all three are read again.
    @MainActor
    func testPaneKeptHiddenPanesAreNotInTheAccessibilityTree() throws {
        let restoreAX = bandAXOn()
        defer { restoreAX() }
        try keptRig { m, win, host in
            // read until `want` holds (bounded at 5 s, no fixed wait)
            @MainActor func tree(_ want: ([(names: [String], frame: CGRect)]) -> Bool) -> [(names: [String], frame: CGRect)] {
                let ceiling = Date().addingTimeInterval(5)
                var t: [(names: [String], frame: CGRect)] = []
                repeat { settle(host); t = []; bandAX(host, &t) } while !want(t) && Date() < ceiling
                return t
            }
            let shown = { (t: [(names: [String], frame: CGRect)]) in Self.keptNames.allSatisfy { self.bandCount(t, $0) == 1 } }
            let wide = tree(shown)
            for n in Self.keptNames { XCTAssertEqual(bandCount(wide, n), 1, "tiled: \(n)'s header is read") }
            XCTAssertEqual(bandCount(wide, "More"), 4, "tiled: each pane's More and the band's")
            keptResize(win, host, Self.keptNarrow)
            XCTAssertEqual(keptHosts(m, host).count, 3, "too small: the hidden panes are still mounted")
            let small = tree { t in self.bandCount(t, "web") == 0 && self.bandCount(t, "db") == 0 && self.bandCount(t, "api") == 1 }
            XCTAssertEqual(bandCount(small, "api"), 1, "too small: the focused pane's header is read")
            XCTAssertEqual(bandCount(small, "web"), 0, "too small: a hidden pane is no element")
            XCTAssertEqual(bandCount(small, "db"), 0, "too small: a hidden pane is no element")
            XCTAssertEqual(bandCount(small, "More"), 2, "too small: the focused pane's More and the band's")
            keptResize(win, host, Self.keptWide)
            let back = tree(shown)
            for n in Self.keptNames { XCTAssertEqual(bandCount(back, n), 1, "grown back: \(n)'s header is read again") }
        }
    }

    /// Too small: a point anywhere in the window never hits a hidden pane's view (drawn after the focused pane, over
    /// it). Control: tiled, the same probe hits each unfocused pane's terminal at its middle.
    @MainActor
    func testPaneKeptHiddenPaneTakesNoHit() throws {
        try keptRig { m, win, host in
            for (id, h) in keptHosts(m, host) where id != m.layout.focused {
                let p = h.convert(CGPoint(x: h.bounds.midX, y: h.bounds.midY), to: host.superview)
                XCTAssertTrue(host.hitTest(p) === h, "control: tiled, the probe hits an unfocused terminal")
            }
            keptResize(win, host, Self.keptNarrow)
            let hosts = keptHosts(m, host), focused = m.layout.focused
            XCTAssertEqual(hosts.count, 3, "the hidden hosts are mounted")
            let hidden = hosts.filter { $0.key != focused }.map(\.value)
            var probes = 0
            for x in stride(from: 1.0, to: Self.keptNarrow.width, by: 10) {
                for y in stride(from: 1.0, to: Self.keptNarrow.height, by: 10) {
                    guard let v = host.hitTest(CGPoint(x: x, y: y)) else { continue }
                    probes += 1
                    for h in hidden { XCTAssertFalse(v === h || v.isDescendant(of: h), "(\(x), \(y)) hit a hidden pane") }
                }
            }
            XCTAssertGreaterThan(probes, 1000)
        }
    }
}
