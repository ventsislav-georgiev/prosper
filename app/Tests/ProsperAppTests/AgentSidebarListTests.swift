import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2094: a session switch never re-walks the sidebar's list (AgentSidebarList is Equatable on what it draws and no longer
/// reads the selection); the old and the new row learn their flag through their own objects (AgentSidebarRowFlags), and
/// the scroll to the selection still runs (AgentSidebarView's onChange, outside the list). Counted by bodies and calls, never timed. Offscreen.
extension AgentWindowD1Tests {

    /// Runs `body` with the list's and the row slots' body probes recording; both are cleared after.
    @MainActor
    func withListBodies(_ body: (_ take: () -> (list: Int, slots: [String])) throws -> Void) rethrows {
        var list = 0, slots: [String] = []
        AgentSidebarList.bodyProbe = { list += 1 }
        AgentSidebarRowSlot.bodyProbe = { slots.append($0) }
        defer { AgentSidebarList.bodyProbe = nil; AgentSidebarRowSlot.bodyProbe = nil }
        try body { defer { list = 0; slots = [] }; return (list, slots) }
    }

    /// The counting row: each switch evaluates no list body and exactly the old and the new row slots (at the base the
    /// container body ran once per publish: it read `model.selection` for every row and for its scroll onChange). An equal
    /// publish walks nothing; a real list change (a state) still redraws the list.
    @MainActor
    func testSidebarListSessionSwitchWalksNoListAndTwoSlots() {
        withCachePrefs {
            let names = ["s1", "s2", "s3", "s4", "s5", "s6"]
            let (st, m, win, spin) = rowRig(names)
            defer { win.contentView = nil; win.close(); m.close() }
            withListBodies { take in
                m.click(live("s1"))
                spin()
                _ = take()   // the first draw
                var prev = "s1"
                for n in ["s4", "s2", "s6", "s1"] {
                    m.click(live(n))
                    spin()
                    XCTAssertEqual(m.selection, live(n))
                    let b = take()
                    XCTAssertEqual(b.list, 0, "a switch never walks the list: \(prev) -> \(n)")
                    XCTAssertEqual(Set(b.slots), [prev, n], "only the old and the new slots: \(prev) -> \(n)")
                    XCTAssertEqual(b.slots.count, 2, "one body each: \(prev) -> \(n), drew \(b.slots)")
                    prev = n
                }
                m.objectWillChange.send()   // a bare publish
                spin()
                let bare = take()
                XCTAssertEqual(bare.list, 0, "a bare publish walks no list")
                XCTAssertEqual(bare.slots, [], "a bare publish redraws no slot")
                st.sessions = st.sessions.map { $0.key.name == "s2" ? session("s2", .blocked, ago: 20) : $0 }
                spin()
                XCTAssertGreaterThan(take().list, 0, "a state change still redraws the list (the probe is live)")
            }
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// The scroll to the selection still happens on a keyboard switch to a row off screen (40 rows in 600 pt, a step
    /// past the end to the last one), to the new row's item in its section.
    @MainActor
    func testSidebarListKeyboardSwitchStillScrollsToTheSelection() {
        withCachePrefs {
            let (_, m, win, spin) = rowRig((1...40).map { "s\($0)" })
            defer { win.contentView = nil; win.close(); m.close(); AgentSidebarList.scrollProbe = nil }
            var scrolled: [AgentSidebarList.ItemID] = []
            AgentSidebarList.scrollProbe = { scrolled.append($0) }
            m.click(live("s1"))
            spin()
            scrolled = []
            m.move(100)
            spin()
            let next = m.selection
            XCTAssertTrue(next != nil && next != live("s1"), "the step moved the selection")
            let section = m.sections.first { $0.rows.contains { $0.id == next } }?.id
            XCTAssertEqual(scrolled.count, 1, "one scroll per switch to an off-screen row")
            XCTAssertTrue(scrolled.last == AgentSidebarList.ItemID(section: section ?? "-", row: next ?? live("-")),
                          "scrolled to the new selection's item: \(scrolled)")
            m.objectWillChange.send()
            spin()
            XCTAssertEqual(scrolled.count, 1, "a publish that keeps the selection scrolls nowhere")
        }
    }

    /// The flags mirror the model: the selected flag follows `selection`, the in-view flag `inViewRows` (a zoom empties
    /// it); a change sets only the rows whose flag changed.
    @MainActor
    func testSidebarListRowFlagsMirrorSelectionAndInView() {
        withTreeGate(true) {
            let m = windowModel(store([session("api", .idle), session("web", .idle), session("db", .idle)]))
            defer { m.close() }
            let api = AgentSidebar.RowID.live(paneKey("api")), web = AgentSidebar.RowID.live(paneKey("web"))
            let db = AgentSidebar.RowID.live(paneKey("db"))
            let fa = m.rowFlags.flag(api), fw = m.rowFlags.flag(web), fd = m.rowFlags.flag(db)
            var dbSends = 0
            let dbSink = fd.objectWillChange.sink { dbSends += 1 }
            defer { dbSink.cancel() }
            m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
            m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
            XCTAssertEqual(m.inViewRows, [web])
            XCTAssertTrue(fa.selected == (m.selection == api) && fw.selected == (m.selection == web), "selected follows")
            XCTAssertEqual(fw.inView, m.inViewRows.contains(web))
            XCTAssertEqual(fa.inView, m.inViewRows.contains(api))
            XCTAssertTrue(m.perform(.zoom))
            XCTAssertEqual(m.inViewRows, [])
            XCTAssertFalse(fa.inView || fw.inView, "zoomed: no row in view")
            XCTAssertTrue(m.perform(.zoom))
            XCTAssertEqual(fw.inView || fa.inView, true, "unzoomed: the other pane's row is back")
            XCTAssertEqual(dbSends, 0, "a row no change reached is never told")
            XCTAssertFalse(fd.selected || fd.inView)
            XCTAssertTrue(m.rowFlags.flag(api) === fa, "one object per row")
        }
    }
}
