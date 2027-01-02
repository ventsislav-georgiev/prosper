import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2131: the sidebar scrolls to the selection only when its row is not wholly inside the list's visible area (SwiftUI's
/// onScrollTargetVisibilityChange at threshold 1, kept on the model). Wholly visible is judged here independently, by the
/// rows' and the scroll area's accessibility frames. Counted by scrollProbe calls, never timed. Offscreen, never shown.
extension AgentWindowD1Tests {

    /// The rows' and the scroll area's frames as an AX client reads them (flags on for the walk only).
    @MainActor
    func sidebarFrames(_ host: NSView, _ names: [String]) -> (area: CGRect, rows: [String: CGRect]) {
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let t = AXTreeSupport.poll(host) { $0.contains { $0.role == NSAccessibility.Role.scrollArea.rawValue } }
        let area = t.first { $0.role == NSAccessibility.Role.scrollArea.rawValue }?.frame ?? .zero
        var rows: [String: CGRect] = [:]
        for n in names {
            let hit = t.filter { !$0.ignored && $0.frame.height > 0 && $0.names.contains { $0.hasPrefix(n + ", ") } }
            if let f = hit.max(by: { $0.frame.height < $1.frame.height })?.frame { rows[n] = f }
        }
        return (area, rows)
    }

    /// The selected row's item in its section (the scroll target).
    @MainActor
    func sidebarItem(_ m: AgentWindowModel, _ name: String) -> AgentSidebarList.ItemID? { AgentSidebarList.item(live(name), m) }

    /// A switch to a wholly visible row (a click, as on a pane focus switch) issues no scroll; the rows SwiftUI calls
    /// wholly visible are the ones whose frames are inside the scroll area. At the base every switch scrolled
    /// (AgentsWindow.swift: proxy.scrollTo(item) on every selection change).
    @MainActor
    func testSidebarSwitchToAWhollyVisibleRowScrollsNowhere() {
        withCachePrefs {
            let names = (1...40).map { "s\($0)" }
            let (_, m, win, spin) = rowRig(names)
            defer { win.contentView = nil; win.close(); m.close(); AgentSidebarList.scrollProbe = nil }
            var scrolled: [AgentSidebarList.ItemID] = []
            AgentSidebarList.scrollProbe = { scrolled.append($0) }
            spin()
            let host = win.contentView ?? NSView()
            let f = sidebarFrames(host, names)
            let shown = names.filter { f.rows[$0].map { f.area.insetBy(dx: 0, dy: 1).contains($0) } ?? false }
            XCTAssertGreaterThan(shown.count, 3, "several rows wholly on screen: \(f.area) \(f.rows.count)")
            for n in shown {
                XCTAssertTrue(sidebarItem(m, n).map { m.sidebarFullyVisible.contains($0) } ?? false,
                              "\(n) is wholly visible and SwiftUI says so: \(m.sidebarFullyVisible.count)")
            }
            for n in shown.prefix(4) + shown.reversed().prefix(2) {
                scrolled = []
                m.click(live(n))
                spin()
                XCTAssertEqual(m.selection, live(n))
                XCTAssertEqual(scrolled.count, 0, "a switch to the wholly visible \(n) scrolls nowhere: \(scrolled)")
            }
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// A switch to a row cut by the scroll area's bottom edge still scrolls, and the row ends wholly visible. At the
    /// threshold SwiftUI defaults to (half) the row would count as visible and stay cut.
    @MainActor
    func testSidebarSwitchToAPartlyVisibleRowScrollsItIntoView() {
        withCachePrefs {
            let names = (1...40).map { "s\($0)" }
            let (_, m, win, spin) = rowRig(names)
            defer { win.contentView = nil; win.close(); m.close(); AgentSidebarList.scrollProbe = nil }
            var scrolled: [AgentSidebarList.ItemID] = []
            AgentSidebarList.scrollProbe = { scrolled.append($0) }
            let host = win.contentView ?? NSView()
            // A height where some row is cut by the edge but more than half of it shows (above SwiftUI's default 0.5).
            var cut: String?
            for h in stride(from: 600, through: 720, by: 4) where cut == nil {
                win.setContentSize(CGSize(width: 320, height: h))
                host.frame = CGRect(x: 0, y: 0, width: 320, height: h)
                spin()
                let f = sidebarFrames(host, names)
                cut = names.first { n in
                    guard let r = f.rows[n] else { return false }
                    return r.intersects(f.area) && r.intersection(f.area).height > r.height * 0.6 && !f.area.insetBy(dx: 0, dy: -3).contains(r)   // #3656: up to 5 % short is whole
                }
            }
            guard let n = cut else { return XCTFail("no height left a row mostly shown but cut by the edge") }
            XCTAssertFalse(sidebarItem(m, n).map { m.sidebarFullyVisible.contains($0) } ?? true, "a cut row is not wholly visible")
            scrolled = []
            m.click(live(n))
            spin()
            XCTAssertEqual(scrolled.count, 1, "a switch to the cut \(n) scrolls: \(scrolled)")
            XCTAssertTrue(scrolled.last == sidebarItem(m, n), "to its item: \(scrolled)")
            let after = sidebarFrames(host, names)
            XCTAssertTrue(after.rows[n].map { after.area.insetBy(dx: 0, dy: -1).contains($0) } ?? false, "\(n) ends wholly visible: \(String(describing: after.rows[n])) in \(after.area)")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// A switch to a row off screen (the last of 40, by click and by the keyboard's step) scrolls and the row ends
    /// wholly visible; back at the first row, now scrolled away, it scrolls again (a set that only grew would skip it).
    @MainActor
    func testSidebarSwitchToAnOffScreenRowScrollsItIntoView() {
        withCachePrefs {
            let names = (1...40).map { "s\($0)" }
            let (_, m, win, spin) = rowRig(names)
            defer { win.contentView = nil; win.close(); m.close(); AgentSidebarList.scrollProbe = nil }
            var scrolled: [AgentSidebarList.ItemID] = []
            AgentSidebarList.scrollProbe = { scrolled.append($0) }
            let host = win.contentView ?? NSView()
            spin()
            let order = m.sections.flatMap(\.rows).compactMap { r in names.first { live($0) == r.id } }
            guard let first = order.first, let last = order.last, order.count == names.count else {
                return XCTFail("the 40 rows are listed: \(order.count)")
            }
            m.click(live(first))
            spin()
            scrolled = []
            m.click(live(last))
            spin()
            XCTAssertEqual(scrolled.count, 1, "a switch to the off-screen \(last) scrolls: \(scrolled)")
            var f = sidebarFrames(host, names)
            XCTAssertTrue(f.rows[last].map { f.area.insetBy(dx: 0, dy: -1).contains($0) } ?? false, "\(last) ends wholly visible")
            XCTAssertFalse(f.rows[first].map { f.area.contains($0) } ?? false, "\(first) is scrolled away")
            scrolled = []
            m.click(live(first))
            spin()
            XCTAssertEqual(scrolled.count, 1, "back to the scrolled-away \(first): one scroll: \(scrolled)")
            f = sidebarFrames(host, names)
            XCTAssertTrue(f.rows[first].map { f.area.insetBy(dx: 0, dy: -1).contains($0) } ?? false, "\(first) ends wholly visible")
            scrolled = []
            m.move(100)   // the keyboard's step past the end: the last row, off screen again
            spin()
            XCTAssertEqual(m.selection, live(last))
            XCTAssertEqual(scrolled.count, 1, "a keyboard step to the off-screen \(last) scrolls: \(scrolled)")
            f = sidebarFrames(host, names)
            XCTAssertTrue(f.rows[last].map { f.area.insetBy(dx: 0, dy: -1).contains($0) } ?? false, "\(last) ends wholly visible after the step")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// The header's folder text equals NSString.abbreviatingWithTildeInPath for every kind of path: home itself, under
    /// home, home's siblings (not abbreviated), doubled and trailing slashes, the root, relative and non-home paths.
    func testHeaderTildeEqualsNSStringForEveryPathShape() {
        let h = NSHomeDirectory()
        let table = [h, h + "/", h + "//", h + "/sub", h + "/sub/", h + "/sub//", h + "//sub", h + "/a/b c/d", h + "/./sub",
                     h + "/../x", h + "-other", h + "-other/sub", h + "x", h + "x/sub", String(h.dropLast()), "/" + h,
                     String(h.dropFirst()), "/", "//", "", "/tmp", "/tmp/", "/Users/example/proj", "rel/path", "rel/",
                     "~", "~/x", h + "/ünï/çødé", h + "/sub/" + h]
        for p in table {
            XCTAssertEqual(AgentSessionHeader.tilde(p), (p as NSString).abbreviatingWithTildeInPath, "path \(p)")
        }
        XCTAssertEqual(AgentSessionHeader.tilde(h), "~")
        XCTAssertEqual(AgentSessionHeader.tilde(h + "/sub"), "~/sub")
        XCTAssertEqual(AgentSessionHeader.tilde(h + "-other"), h + "-other")
    }
}
