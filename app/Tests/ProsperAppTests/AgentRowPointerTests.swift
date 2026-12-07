import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2462: a sidebar row's hover fill and the mark on the row a right-click menu is open for. The menu's begin and end are
/// posted on a private NotificationCenter (no menu is shown, no event is posted); the pointer is driven through the row's
/// own hover seam. Offscreen.
@MainActor
final class AgentRowPointerTests: XCTestCase {

    private func rig() -> (NotificationCenter, AgentRowMenuMarks, AgentRowPointer, AgentRowPointer) {
        let c = NotificationCenter()
        let marks = AgentRowMenuMarks(center: c)
        return (c, marks, AgentRowPointer(marks: marks), AgentRowPointer(marks: marks))
    }

    private func begin(_ c: NotificationCenter, _ menu: AnyObject) { c.post(name: NSMenu.didBeginTrackingNotification, object: menu) }
    private func end(_ c: NotificationCenter, _ menu: AnyObject) { c.post(name: NSMenu.didEndTrackingNotification, object: menu) }

    /// Every (selected, hovered, menu-open) combination: selected draws nothing of its own (its fill wins), the menu's row
    /// the quiet fill and the accent edge, a hovered row the quiet fill alone, under the selected fill's 0.14.
    func testLookForEverySelectedHoveredMenuOpenCombination() {
        for s in [false, true] {
            for h in [false, true] {
                for m in [false, true] {
                    let l = AgentRowPointerFill.look(selected: s, hovered: h, menuOpen: m)
                    let want: (Double, Double) = s ? (0, 0) : m ? (0.07, 0.6) : h ? (0.07, 0) : (0, 0)
                    XCTAssertEqual(l.fill, want.0, "selected \(s) hovered \(h) menu \(m)")
                    XCTAssertEqual(l.edge, want.1, "selected \(s) hovered \(h) menu \(m)")
                }
            }
        }
        XCTAssertLessThan(AgentRowPointerFill.look(selected: false, hovered: true, menuOpen: false).fill, 0.14,
                          "hover is quieter than the selected fill")
    }

    /// The menu opens over row a: a is marked, b is not; the pointer leaving a to choose an item keeps the mark; the
    /// menu's end (Escape, an item chosen, a click away) clears it.
    func testMarkIsSetOnBeginKeptWhileThePointerLeavesAndClearedOnEnd() {
        let (c, _, a, b) = rig()
        a.hover(true)
        XCTAssertTrue(a.hovered)
        XCTAssertFalse(b.hovered, "hover is per row")
        let menu = NSObject()
        begin(c, menu)
        XCTAssertTrue(a.menuOpen)
        XCTAssertFalse(b.menuOpen, "another row is unaffected")
        a.hover(false)
        b.hover(true)
        XCTAssertFalse(a.hovered)
        XCTAssertTrue(a.menuOpen, "the pointer left the row to choose an item: still marked")
        XCTAssertFalse(b.menuOpen)
        end(c, menu)
        XCTAssertFalse(a.menuOpen, "the menu closed: no mark")
        XCTAssertFalse(b.menuOpen)
    }

    /// Any root menu's end clears the mark, so a row is never left marked if the end comes for another menu object.
    func testAnyRootMenuEndClearsTheMark() {
        let (c, _, a, _) = rig()
        a.hover(true)
        begin(c, NSObject())
        XCTAssertTrue(a.menuOpen)
        end(c, NSObject())
        XCTAssertFalse(a.menuOpen)
    }

    /// A submenu's begin marks nothing and its end keeps the mark; the marked menu's own end clears it.
    func testSubmenuBeginAndEndLeaveTheMark() {
        let (_, marks, a, _) = rig()
        a.hover(true)
        let root = NSObject(), sub = NSObject()
        marks.began(menu: ObjectIdentifier(sub), root: false)
        XCTAssertFalse(a.menuOpen, "a submenu alone marks nothing")
        marks.began(menu: ObjectIdentifier(root), root: true)
        XCTAssertTrue(a.menuOpen)
        marks.began(menu: ObjectIdentifier(sub), root: false)
        marks.ended(menu: ObjectIdentifier(sub), root: false)
        XCTAssertTrue(a.menuOpen, "a submenu closing keeps the row marked")
        marks.ended(menu: ObjectIdentifier(root), root: false)
        XCTAssertFalse(a.menuOpen, "the marked menu's end clears it")
    }

    /// No row under the pointer: a menu marks nothing. A row's exit never clears another row's hover.
    func testNoRowUnderThePointerMarksNothingAndAnExitIsPerRow() {
        let (c, _, a, b) = rig()
        a.hover(true)
        a.hover(false)
        begin(c, NSObject())
        XCTAssertFalse(a.menuOpen)
        XCTAssertFalse(b.menuOpen)
        b.hover(true)
        a.hover(false)   // a late exit of a row the pointer already left
        begin(c, NSObject())
        XCTAssertTrue(b.menuOpen, "b is still the row under the pointer")
        XCTAssertFalse(a.menuOpen)
    }

    /// A second menu begins with no end for the first: the old row's mark moves to the new row.
    func testANewMenuMovesTheMark() {
        let (c, _, a, b) = rig()
        a.hover(true)
        begin(c, NSObject())
        a.hover(false)
        b.hover(true)
        begin(c, NSObject())
        XCTAssertFalse(a.menuOpen)
        XCTAssertTrue(b.menuOpen)
    }

    /// The hover publishes only on a change (a repeated enter redraws nothing).
    func testHoverPublishesOnlyOnAChange() {
        let (_, _, a, _) = rig()
        var n = 0
        let sub = a.objectWillChange.sink { n += 1 }
        defer { sub.cancel() }
        a.hover(true)
        a.hover(true)
        XCTAssertEqual(n, 1)
        a.hover(false)
        XCTAssertEqual(n, 2)
    }

    /// The fill hosts offscreen in every state (light and dark), with no window shown.
    func testFillHostsOffscreenInEveryState() {
        let (c, _, a, _) = rig()
        for dark in [false, true] {
            for selected in [false, true] {
                let host = NSHostingView(rootView: AgentRowPointerFill(pointer: a, selected: selected)
                    .frame(width: 200, height: 40))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
                a.hover(true)
                begin(c, NSObject())
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.fittingSize.width, 200, accuracy: 0.5)
                end(c, NSObject())
                a.hover(false)
                host.layoutSubtreeIfNeeded()
                XCTAssertFalse(a.menuOpen)
            }
        }
    }

    /// The slot wires both: the fill behind the row view, the hover on the row's button (source read: a hover cannot be
    /// sent offscreen without an event).
    func testTheSidebarRowSlotWiresTheFillAndTheHover() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/AgentWindow/AgentsWindow.swift")
        let src = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(src.range(of: "struct AgentSidebarRowSlot: View, Equatable {"))
        let stop = try XCTUnwrap(src.range(of: "final class AgentRowPointer: ObservableObject {", range: start.upperBound..<src.endIndex))
        let slot = String(src[start.upperBound..<stop.lowerBound])
        XCTAssertTrue(slot.contains("@State private var pointer = AgentRowPointer()"))
        XCTAssertTrue(slot.contains(".background(AgentRowPointerFill(pointer: pointer, selected: flag.selected))"))
        XCTAssertTrue(slot.contains(".onHover { pointer.hover($0) }"))
    }

    /// #2467: a hover enter/exit on the slot's own pointer does not re-run the slot body (the fill alone redraws).
    func testAHoverDoesNotReRunTheSlotBody() {
        let d1 = AgentWindowD1Tests()
        let m = d1.windowModel(d1.store([d1.session("api", .idle, ago: 60, agents: 0)]))
        m.setVisible(true)
        defer { m.close() }
        guard let row = m.sections.first?.rows.first else { return XCTFail("no row") }
        var held: AgentRowPointer?
        AgentSidebarRowSlot.pointerProbe = { held = $0 }
        defer { AgentSidebarRowSlot.pointerProbe = nil }
        let host = NSHostingView(rootView: AgentSidebarRowSlot(flag: m.rowFlags.flag(row.id), row: row, number: nil,
                                                               mini: false, show: .all, model: m).frame(width: 240, height: 60))
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 60)
        func settle() { for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() } }
        settle()
        XCTAssertGreaterThan(AgentSidebarRowSlot.bodyCalls, 0)
        guard let p = held else { return XCTFail("no pointer") }
        let before = AgentSidebarRowSlot.bodyCalls
        p.hover(true); settle()
        XCTAssertTrue(p.hovered)
        p.hover(false); settle()
        XCTAssertEqual(AgentSidebarRowSlot.bodyCalls, before, "a hover re-ran the slot body")
    }
}
