import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2202: the island's plan usage line at the right of the Agent Sessions sidebar's mode switch. Offscreen only: views are
/// hosted in windows that are never shown, ordered in or made key; nothing is pressed (a press would present the popover),
/// the open path is AgentIslandPlanLimitsTests' controller row. The mode lives in Preferences.defaults (the private test
/// store); AgentSidebarModeTests' row wrapper saves and puts it back.
@MainActor
final class AgentSidebarPlanLineTests: XCTestCase {
    private let modes = AgentSidebarModeTests()
    private let d1 = AgentWindowD1Tests()
    private let now: Double = 1_800_000_000

    private func usage() throws -> AgentPlanUsage {
        try XCTUnwrap(AgentPlanUsage(util: ["five_hour": 0.15, "seven_day": 0.99], at: now, reset: [:], now: now))
    }

    private func lines(_ t: [AXTreeNode], _ u: AgentPlanUsage) -> [AXTreeNode] {
        t.filter { !$0.ignored && $0.role == "AXButton" && $0.label == u.help() }
    }

    /// The sidebar's line reads the island's words, and its spoken label and help are the island line's own.
    func testLineReadsTheIslandsWordsLabelAndHelp() throws {
        let u = try usage()
        XCTAssertEqual(u.text, "5h 15% \u{00B7} week 99%")
        let words = AXTreeSupport.tree(AgentSidebarPlanLine.label(u), CGSize(width: 300, height: 30)) { t in t.contains { $0.reads(u.text) } }
        XCTAssertTrue(words.contains { $0.reads(u.text) }, "the drawn words: \(words.map { "\($0.role) \($0.names)" })")
        let store = d1.store([d1.session("api", .idle)], history: [d1.record("work")])
        store.planUsage = u
        let m = d1.windowModel(store)
        defer { m.close() }
        let ours = lines(AXTreeSupport.tree(AgentSidebarPlanLine(store: store, model: m), CGSize(width: 300, height: 30)) { !lines($0, u).isEmpty }, u)
        let island = lines(AXTreeSupport.tree(AgentIslandView(store: store).tabRow, CGSize(width: 600, height: 30)) { !lines($0, u).isEmpty }, u)
        XCTAssertEqual(ours.count, 1, "one line button")
        XCTAssertEqual(island.count, 1, "the island's line button")
        XCTAssertEqual(ours.first?.help, AgentIslandView.planLineHelp(u))
        XCTAssertEqual(ours.first?.help, island.first?.help, "the island's help")
        XCTAssertEqual(ours.first?.label, island.first?.label, "the island's spoken label")
    }

    /// No data (the island draws no line): nothing drawn; the line follows the store's value as it comes and goes.
    func testNoLineWithNoDataAndItFollowsTheStore() throws {
        let u = try usage()
        let store = d1.store([d1.session("api", .idle)])
        XCTAssertTrue(store.planUsage == nil)
        let m = d1.windowModel(store)
        defer { m.close() }
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let (win, host) = AXTreeSupport.hosted(HStack { Text(verbatim: "marker"); AgentSidebarPlanLine(store: store, model: m) },
                                               CGSize(width: 300, height: 30))
        defer { win.close() }
        let none = AXTreeSupport.poll(host) { t in t.contains { $0.reads("marker") } }
        XCTAssertTrue(none.contains { $0.reads("marker") }, "the row was drawn")
        XCTAssertFalse(none.contains { !$0.ignored && $0.role == "AXButton" }, "no data: no line")
        store.planUsage = u
        XCTAssertEqual(lines(AXTreeSupport.poll(host) { !lines($0, u).isEmpty }, u).count, 1, "the store's line arrived: drawn")
        store.planUsage = nil
        let gone = AXTreeSupport.poll(host) { t in !t.contains { !$0.ignored && $0.role == "AXButton" } }
        XCTAssertFalse(gone.contains { !$0.ignored && $0.role == "AXButton" }, "the line went: not drawn")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// Full: the line sits on the mode switch's row, right-aligned inside the sidebar; Mini's rail has no room: the switch
    /// alone, its three segments whole.
    func testFullDrawsItOnTheSwitchRowMiniDoesNot() throws {
        let u = try usage()
        try modes.withModeRow {
            for mode in [AgentSidebarMode.full, .mini] {
                Preferences.agentSidebarMode = mode
                let store = d1.store([d1.session("api", .working)])
                store.planUsage = u
                let m = d1.windowModel(store)
                defer { m.close() }
                m.setVisible(true)
                let win = AgentWindowStyleTests.makeStandardWindow(m)
                defer { win.contentViewController = nil }
                modes.settle(win)
                let restore = AXTreeSupport.axOn()
                defer { restore() }
                let host = try XCTUnwrap(win.contentView)
                let segments: ([AXTreeNode]) -> [AXTreeNode] = { t in
                    t.filter { !$0.ignored && $0.role == "AXButton" && AgentSidebarModeSwitchTests.labels.contains($0.label) }
                }
                let tree = AXTreeSupport.poll(host) { segments($0).count >= 3 && (mode == .mini || !lines($0, u).isEmpty) }
                XCTAssertEqual(segments(tree).count, 3, "\(mode): the switch whole")
                let line = lines(tree, u)
                if mode == .mini {
                    XCTAssertTrue(line.isEmpty, "Mini's rail: no line")
                    continue
                }
                let l = try XCTUnwrap(line.first, "Full: the line")
                let frame = win.frame, pixel = AXTreeSupport.devicePixel(of: win)
                let rightmost = segments(tree).map(\.frame.maxX).max() ?? .infinity
                XCTAssertGreaterThan(l.frame.minX, rightmost, "right of the switch")
                XCTAssertEqual(l.frame.maxX - frame.minX, AgentWindowModel.fullSidebarWidth - sz(14), accuracy: pixel + 1,
                               "right-aligned in the sidebar")
                let row = segments(tree).first?.frame ?? .zero
                XCTAssertTrue(l.frame.midY > row.minY && l.frame.midY < row.maxY, "on the switch's row: \(l.frame) \(row)")
            }
        }
    }
}
