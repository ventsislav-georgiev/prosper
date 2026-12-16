import AppKit
import ProsperTerminal
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2275 (operator: "trying to drag a pane shows regions to drop it in the same pane, all which does not do anything"):
/// a zone whose drop would change nothing shows no hint and is refused; every zone that moves, swaps or splits stays.
/// Fakes only: the model's own methods, the terminal view's AppKit drop with a fake NSDraggingInfo on a uniquely named
/// scratch pasteboard (released at the end), the pane area hosted in a never-shown window; no drag session, no event.
extension AgentWindowD1Tests {
    /// The five zones of Self.dropPane and a point inside each.
    static let noOpZones: [(String, CGPoint, PaneDropZone)] = [("centre", CGPoint(x: 500, y: 400), .centre),
                                                               ("left", CGPoint(x: 10, y: 400), .edge(.left)),
                                                               ("right", CGPoint(x: 990, y: 400), .edge(.right)),
                                                               ("up", CGPoint(x: 500, y: 10), .edge(.up)),
                                                               ("down", CGPoint(x: 500, y: 790), .edge(.down))]

    /// `token` dragged over every zone of `pane`: true where the hint lit and the drop was taken (the layout restored
    /// after each taken drop by re-adopting `start`), keyed by zone name.
    @MainActor
    func noOpDropTable(_ m: AgentWindowModel, _ token: String, over pane: UUID) -> [String: Bool] {
        let start = m.layout
        var out: [String: Bool] = [:]
        for (name, at, zone) in Self.noOpZones {
            let accepted = m.dropOver(pane, at: at, in: Self.dropPane, token: token)
            let lit = m.dropHover.map { $0.pane == pane && $0.zone == zone } ?? false
            XCTAssertEqual(accepted, lit, "\(name): the hint shows exactly when the zone is accepted")
            XCTAssertEqual(m.dropChanges(token, into: pane, zone: zone), accepted, "\(name): one predicate")
            let before = m.layout
            let taken = m.drop(token, into: pane, at: at, in: Self.dropPane)
            XCTAssertEqual(taken, accepted, "\(name): the drop is refused exactly where the hint is")
            if !taken { XCTAssertTrue(m.layout == before, "\(name): a refused drop changes nothing, the focus too") }
            XCTAssertTrue(m.dropHover == nil, "\(name): no indicator after")
            out[name] = accepted
            m.adopt(start)
        }
        return out
    }

    /// Red at base (no dropOver token, no dropChanges: compile error; before that every zone lit and was taken). "api"'s
    /// pane header over its own pane: every zone a no-op; over "web"'s pane: the centre swaps, the right, up and down edges
    /// move it, the left edge (api is already left of web, same ratio) is a no-op. A sidebar row is the same token.
    /// Mutants 2275-no-guard-over, 2275-no-guard-drop, 2275-looks-ignores-target, 2275-looks-ignores-ratio fail it.
    @MainActor
    func testPaneNoOpDropOwnPaneAndItsPlaceAreRefused() throws {
        try paneSwitcherModel(["api", "web", "db"], targets: ["api", "web"]) { m, panes in
            let a = try XCTUnwrap(panes.first), b = try XCTUnwrap(panes.last)
            m.paneArea = Self.wideArea
            let token = try XCTUnwrap(m.paneDragToken(a))
            XCTAssertEqual(token, try dropToken("api"), "control: the header drags its row's token, as the sidebar row")
            let none = Dictionary(uniqueKeysWithValues: Self.noOpZones.map { ($0.0, false) })
            XCTAssertEqual(noOpDropTable(m, token, over: a), none, "its own pane: nothing lights, nothing is taken")
            XCTAssertFalse(m.dropChangesAny(token, into: a), "its own pane draws no zones")
            XCTAssertEqual(noOpDropTable(m, token, over: b),
                           ["centre": true, "left": false, "right": true, "up": true, "down": true],
                           "web's pane: every real move and the swap stay; its left edge would put api back")
            XCTAssertTrue(m.dropChangesAny(token, into: b))
            // A real move still lands: api to web's right edge.
            XCTAssertTrue(m.drop(token, into: b, at: CGPoint(x: 990, y: 400), in: Self.dropPane))
            XCTAssertEqual(m.layout.panes.map { paneSwitcherName(m, $0.id) }, ["web", "api"], "moved right of web")
            // A sidebar row not shown anywhere: every zone of either pane changes something.
            let db = try dropToken("db")
            m.adopt(paneLayout([paneTarget("api"), paneTarget("web")]))
            let all = Dictionary(uniqueKeysWithValues: Self.noOpZones.map { ($0.0, true) })
            for p in m.layout.order { XCTAssertEqual(noOpDropTable(m, db, over: p), all, "db over a pane") }
            // Uneven columns: api back to web's left edge re-splits at half, a change the person sees (mutant
            // 2275-looks-ignores-ratio).
            let pa = Pane(id: UUID(), target: paneTarget("api")), pw = Pane(id: UUID(), target: paneTarget("web"))
            m.adopt(PaneLayout(id: UUID(), name: nil, tree: .split(.columns, ratio: 0.7, .leaf(pa), .leaf(pw)), focused: pa.id, zoomed: nil))
            XCTAssertTrue(m.dropChanges(token, into: pw.id, zone: .edge(.left)), "0.7 to 0.5 is a change")
            XCTAssertFalse(m.dropChanges(token, into: pa.id, zone: .edge(.right)), "control: its own pane still none")
            // An unknown token (or none) is shown as before: the drop decides.
            XCTAssertTrue(m.dropOver(a, at: CGPoint(x: 500, y: 400), in: Self.dropPane))
            XCTAssertTrue(m.dropChanges("nothing", into: a, zone: .centre))
            m.dropExit(a)
        }
    }

    /// Red at base (compile error, then every zone taken). An empty pane dragged over itself: no zone; over another
    /// empty pane: the centre (nothing to swap) is a no-op, the edges move it. A sidebar row not shown anywhere is never a
    /// no-op on an empty pane. Mutant 2275-empty-centre-changes fails it.
    @MainActor
    func testPaneNoOpDropEmptyPanes() throws {
        try paneSwitcherModel(["api", "web"], targets: ["api", nil, nil]) { m, panes in
            let e1 = panes[1], e2 = panes[2]
            m.paneArea = Self.wideArea
            let token = try XCTUnwrap(m.paneDragToken(e1))
            XCTAssertEqual(noOpDropTable(m, token, over: e1).values.filter { $0 }.count, 0, "its own pane: none")
            let other = noOpDropTable(m, token, over: e2)
            XCTAssertEqual(other, ["centre": false, "left": false, "right": false, "up": true, "down": true],
                           "two empty panes: no swap, and either side of e2 leaves two empty columns; above or below moves it")
            XCTAssertEqual(noOpDropTable(m, token, over: panes[0])["centre"], true, "the centre of api's pane swaps")
            let web = try dropToken("web")
            for p in [e1, e2] {
                XCTAssertEqual(noOpDropTable(m, web, over: p).values.filter { !$0 }.count, 0, "a row on an empty pane")
            }
        }
    }

    /// Red at base: the terminal answered .copy on every zone. Over its own pane's terminal a pane's drag is refused
    /// ([]), no indicator, performDragOperation false; over another pane's terminal it is a copy and lands.
    /// Mutant 2275-terminal-always-copy fails it.
    @MainActor
    func testPaneNoOpDropTerminalRefusesItsOwnPane() throws {
        try paneSwitcherModel(["api", "web"], targets: ["api", "web"]) { m, panes in
            let a = try XCTUnwrap(panes.first), b = try XCTUnwrap(panes.last)
            m.paneArea = Self.wideArea
            try paneDropRoutingHost(m, pane: a) { host, pb, pasted in
                XCTAssertTrue(pb.setData(Data(try dropToken("api").utf8), forType: .agentRow))
                for at in [NSPoint(x: 500, y: 400), NSPoint(x: 990, y: 400), NSPoint(x: 500, y: 790)] {
                    let d = PaneDropRoutingDrag(pb, at: at)
                    XCTAssertEqual(host.draggingEntered(d), [], "its own pane: refused")
                    XCTAssertEqual(host.draggingUpdated(d), [], "still refused")
                    XCTAssertTrue(m.dropHover == nil, "no indicator")
                    XCTAssertFalse(host.performDragOperation(d), "no drop")
                }
                XCTAssertEqual(pasted(), 0, "never pasted")
                XCTAssertEqual(m.layout.panes.map { paneSwitcherName(m, $0.id) }, ["api", "web"])
            }
            try paneDropRoutingHost(m, pane: b) { host, pb, _ in
                XCTAssertTrue(pb.setData(Data(try dropToken("api").utf8), forType: .agentRow))
                let d = PaneDropRoutingDrag(pb, at: NSPoint(x: 500, y: 400))
                XCTAssertEqual(host.draggingEntered(d), .copy, "web's pane: a copy")
                XCTAssertEqual(m.dropHover?.pane, b)
                XCTAssertTrue(host.performDragOperation(d), "the swap lands")
                XCTAssertEqual(m.layout.panes.map { paneSwitcherName(m, $0.id) }, ["web", "api"])
            }
        }
    }

    /// Red at base: every pane drew its zones from the drag's start. With "api"'s pane dragged, its own pane draws no
    /// zones and "web"'s does; a sidebar row not shown draws them on both. Mutant 2275-hints-ignore-token fails it.
    @MainActor
    func testPaneNoOpDropHintLayerSkipsTheDraggedPane() throws {
        final class Seen { var hints: Set<UUID> = [] }
        defer { AgentPaneArea.probe = nil }
        try withPaneMenu(true) {
            for (name, both) in [("api", false), ("docs", true)] {   // a fresh rig and probe each: reports are once per view
                let seen = Seen()
                AgentPaneArea.probe = { kind, pane, _ in if kind == "hints" { seen.hints.insert(pane) } }
                let (_, m, win, spin) = paneBodyRig([paneTarget("api"), paneTarget("web")])
                defer { win.contentView = nil; win.close(); m.close() }
                let a = try XCTUnwrap(m.layout.order.first), b = try XCTUnwrap(m.layout.order.last)
                let src = AgentRowDragSourceView()
                src.token = try XCTUnwrap(AgentWindowModel.dragToken(paneRowID(name)))
                src.started(m.dragHints)
                spin()
                XCTAssertEqual(seen.hints, both ? [a, b] : [b], "\(name): the panes that draw zones")
                src.ended()
                spin()
                XCTAssertFalse(win.isVisible, "never shown")
            }
        }
    }

    /// QA v1056 INFO 1 (#2274): a sidebar row's AppKit drag reaches an EMPTY pane's SwiftUI drop view (AgentPaneArea's
    /// onDrop) and its session lands in that pane; that pane's own drag over it is refused (mutant 2275-delegate-always-copy). Hosted in a never-shown window; the drop view's own entered, updated
    /// and perform; a private named pasteboard released at the end.
    @MainActor
    func testPaneNoOpDropRowLandsOnAnEmptyPanesSwiftUIDrop() throws {
        try withPaneMenu(true) {
            let (_, m, win, spin) = paneBodyRig([paneTarget("api"), nil])
            defer { win.contentView = nil; win.close(); m.close() }
            let e = try XCTUnwrap(m.layout.order.last)
            guard case let .tiled(f) = m.layout.frames(in: Self.wideArea, minimum: .zero, splitsEnabled: true),
                  let r = f[e] else { return XCTFail("control: tiled") }
            let at = NSPoint(x: r.midX, y: Self.wideArea.height - r.midY)   // AppKit's y up
            let host = try XCTUnwrap(win.contentView)
            var views: [NSView] = []
            func find(_ v: NSView) {
                if !v.registeredDraggedTypes.isEmpty, !(v is AgentTerminalHostView) { views.append(v) }
                v.subviews.forEach(find)
            }
            find(host)
            let pb = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.emptypanedrop.\(UUID().uuidString)"))
            defer { pb.releaseGlobally() }
            pb.clearContents()
            let token = try XCTUnwrap(AgentWindowModel.dragToken(paneRowID("web")))
            XCTAssertTrue(pb.writeObjects([AgentRowDragSourceView.pasteboardItem(token)]))
            let d = PaneDropRoutingDrag(pb, at: at)
            let v = try XCTUnwrap(views.first { v in
                guard pb.availableType(from: v.registeredDraggedTypes) != nil, v.convert(v.bounds, to: nil).contains(at) else { return false }
                let ok = v.draggingEntered(d) == .copy && m.dropHover?.pane == e
                if !ok { v.draggingExited(d) }
                return ok
            }, "the empty pane's drop view takes the row: \(views.count) drop views")
            XCTAssertEqual(m.dropHover?.zone, .centre, "its centre lights")
            // #2275: the empty pane's own header drag over it (the in-app drag in flight): refused, no hint.
            let own = AgentRowDragSourceView()
            own.token = AgentWindowModel.emptyPaneToken(e)
            own.started(m.dragHints)
            XCTAssertEqual(v.draggingUpdated(d), [], "its own pane: SwiftUI's .forbidden, no drop")
            XCTAssertTrue(m.dropHover == nil, "no hint on its own pane")
            own.ended()
            XCTAssertEqual(v.draggingUpdated(d), .copy)
            XCTAssertTrue(v.performDragOperation(d), "taken")
            for _ in 0..<10 { spin() }
            XCTAssertEqual(paneSwitcherName(m, e), "web", "the row's session lands in the empty pane")
            XCTAssertEqual(paneSwitcherName(m, m.layout.order.first), "api", "the other pane keeps its own")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// #2282: the verdicts of one drag are computed once per (token, pane, zone), dropped by a layout change and by the
    /// drag's end, and a drop never reads them. Mutants 2282-no-clear-layout, 2282-no-clear-end, 2282-key-ignores-zone.
    @MainActor
    func testPaneNoOpDropVerdictsAreMemoisedPerDrag() throws {
        try paneSwitcherModel(["api", "web", "db"], targets: ["api", "web"]) { m, panes in
            let a = try XCTUnwrap(panes.first), b = try XCTUnwrap(panes.last)
            m.paneArea = Self.wideArea
            let token = try XCTUnwrap(m.paneDragToken(a))
            m.dragHints.begin()
            let c0 = m.dropVerdictComputes
            for _ in 0..<3 {
                XCTAssertTrue(m.dropChanges(token, into: b, zone: .centre))
                XCTAssertTrue(m.dropChanges(token, into: b, zone: .edge(.right)))
                XCTAssertFalse(m.dropChanges(token, into: b, zone: .edge(.left)), "its place")
            }
            XCTAssertEqual(m.dropVerdictComputes - c0, 3, "one computation per zone, not per call")
            _ = m.dropChangesAny(token, into: b)
            XCTAssertEqual(m.dropVerdictComputes - c0, 3, "the any-zone scan stops at the centre's memoised verdict")
            // A resize mid-drag (mutant 2282-no-clear-area): the split's room is an input of the verdict. 500 wide
            // holds no two columns (minimum 300 each), so splitting b's left edge is refused (counts as a change); the
            // memoised "its place" must not be served.
            let layoutBefore = m.layout
            let wide = m.dropVerdictComputes
            m.paneArea = CGRect(x: 0, y: 0, width: 500, height: 1000)
            XCTAssertEqual(m.layout, layoutBefore, "control: the resize leaves the layout alone")
            XCTAssertTrue(m.dropChanges(token, into: b, zone: .edge(.left)), "no room for two columns: recomputed, not served")
            XCTAssertEqual(m.dropVerdictComputes - wide, 1, "recomputed after a resize")
            m.paneArea = Self.wideArea
            XCTAssertFalse(m.dropChanges(token, into: b, zone: .edge(.left)), "room again: its place")
            XCTAssertEqual(m.dropVerdictComputes - wide, 2, "recomputed after the resize back")
            // A layout change that keeps the pane ids: recomputed, with the new answer (api now right of web, so the
            // left edge of web's pane moves it).
            let before = m.dropVerdictComputes
            let pb = try XCTUnwrap(m.layout.panes.first { $0.id == b }), pa = try XCTUnwrap(m.layout.panes.first { $0.id == a })
            m.adopt(PaneLayout(id: m.layout.id, name: nil, tree: .split(.columns, ratio: 0.5, .leaf(pb), .leaf(pa)), focused: b, zoomed: nil))
            XCTAssertTrue(m.dropChanges(token, into: b, zone: .edge(.left)), "recomputed after a layout change")
            XCTAssertEqual(m.dropVerdictComputes - before, 1)
            _ = m.dropChanges(token, into: b, zone: .edge(.left))
            XCTAssertEqual(m.dropVerdictComputes - before, 1, "and served again")
            let nb = b
            // The drag's end.
            m.dragHints.end()
            m.dragHints.begin()
            _ = m.dropChanges(token, into: nb, zone: .edge(.left))
            XCTAssertEqual(m.dropVerdictComputes - before, 2, "recomputed after the drag ended")
            // A drop decides afresh, memo or not.
            let n = m.dropVerdictComputes
            _ = m.drop(token, into: nb, at: CGPoint(x: 10, y: 400), in: Self.dropPane)
            XCTAssertEqual(m.dropVerdictComputes - n, 1, "drop computes its own verdict")
            m.dragHints.end()
            // Off a drag nothing is kept.
            let off = m.dropVerdictComputes
            _ = m.dropChanges(token, into: b, zone: .centre); _ = m.dropChanges(token, into: b, zone: .centre)
            XCTAssertEqual(m.dropVerdictComputes - off, 2, "no drag, no memo")
        }
    }
}
