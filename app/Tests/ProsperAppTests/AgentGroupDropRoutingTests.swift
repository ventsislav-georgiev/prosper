import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import ProsperApp

/// #2274 (operator: "trying to drag a session to a group does not work"): a row's AppKit drag reaches the sidebar's
/// SwiftUI drop targets (each registered for public.data and public.item) and its dropped token loads. Offscreen only:
/// the sidebar hosted in a never-shown window, a fake NSDraggingInfo on a uniquely named scratch pasteboard (released at
/// the end) handed to SwiftUI's own drop views; no drag session, no posted event, no real dch.
extension AgentWindowD1Tests {
    /// The sidebar of groupDropRig hosted at 600 points high, its drop views (every view registered for a dragged type)
    /// and a scratch pasteboard holding row "api"'s drag item; `body` gets them.
    @MainActor
    func groupDropRouting(_ body: (AgentWindowModel, Moves, [NSView], NSPasteboard) throws -> Void) throws {
        let (_, m, moves) = groupDropRig()
        defer { m.close() }
        let width = AgentWindowModel.fullSidebarWidth, size = CGSize(width: width, height: 600)
        let (win, host) = AXTreeSupport.hosted(AgentSidebarView(model: m).frame(width: width, height: 600), size)
        defer { win.close() }
        var views: [NSView] = []
        func find(_ v: NSView) { if !v.registeredDraggedTypes.isEmpty { views.append(v) }; v.subviews.forEach(find) }
        let end = Date().addingTimeInterval(5)
        repeat {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            views = []
            find(host)
        } while views.count < 8 && Date() < end   // 4 headers, 4 rows
        let pb = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.groupdrop.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([AgentRowDragSourceView.pasteboardItem(try dropToken("api"))]))
        try body(m, moves, views, pb)
    }

    /// The first of `views` (the list's top to bottom) whose drag entered lights `section`; entered and exited once each.
    @MainActor
    func groupDropView(_ m: AgentWindowModel, _ views: [NSView], _ pb: NSPasteboard, _ section: String) -> NSView? {
        views.first { v in
            let r = v.convert(v.bounds, to: nil), d = PaneDropRoutingDrag(pb, at: NSPoint(x: r.midX, y: r.midY))
            defer { v.draggingExited(d) }
            return v.draggingEntered(d) == .copy && m.dragHints.group == section
        }
    }

    /// Row `name`'s drag (its own pasteboard item, as AgentRowDragSourceView writes it) dropped on `v`: AppKit's match
    /// of the pasteboard to the view's registered types, then SwiftUI's entered, updated and perform; the load settles.
    @MainActor
    func groupDropRoute(_ name: String, onto v: NSView, _ pb: NSPasteboard) throws -> Bool {
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([AgentRowDragSourceView.pasteboardItem(try dropToken(name))]))
        guard pb.availableType(from: v.registeredDraggedTypes) != nil else { return false }   // AppKit sends nothing
        let r = v.convert(v.bounds, to: nil), d = PaneDropRoutingDrag(pb, at: NSPoint(x: r.midX, y: r.midY))
        guard v.draggingEntered(d) == .copy, v.draggingUpdated(d) == .copy, v.performDragOperation(d) else { return false }
        for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return true
    }

    /// Red at base (xg2274a/red-base.log): the row's type "eu.illegible.prosper.agent-row" was declared nowhere, so it
    /// conformed to nothing: the pasteboard offered no type a SwiftUI drop view registers (AppKit never calls it) and,
    /// handed in anyway, the token never loaded (no move). Mutant 2274-undeclared-type fails it.
    @MainActor
    func testGroupDropRoutingARowsDragReachesASidebarGroup() throws {
        try groupDropRouting { m, moves, views, pb in
            XCTAssertGreaterThanOrEqual(views.count, 8, "control: the headers and rows are drop views")
            let work = try XCTUnwrap(groupDropView(m, views, pb, "group:w1"), "Work's header lights")
            let qa = try XCTUnwrap(views.last { v in groupDropView(m, [v], pb, "group:qa") != nil }, "QA's row lights")
            XCTAssertFalse(work === qa)
            XCTAssertTrue(try groupDropRoute("api", onto: work, pb), "an ungrouped row's drop on Work is taken")
            XCTAssertTrue(moves.all.last.map { $0 == ("api", "Work", false) } == true, "api to Work: \(moves.all)")
            XCTAssertTrue(try groupDropRoute("web", onto: qa, pb), "a grouped row's drop on QA's row is taken")
            XCTAssertTrue(moves.all.last.map { $0 == ("web", "QA", false) } == true, "web (Work) to QA: \(moves.all)")
            XCTAssertEqual(moves.all.count, 2)
            XCTAssertTrue(try groupDropRoute("web", onto: work, pb), "control: its own group's drop is delivered")
            XCTAssertEqual(moves.all.count, 2, "its own group: nothing moves: \(moves.all)")
            XCTAssertTrue(m.dragHints.group == nil, "no light after the drops")
        }
    }

    /// #2295 (operator: "if i move my mouse on that gap the group regions disappear"): a group's header and its rows are
    /// one drop region with one light. Their drop views abut (the list's spacing between two rows belongs to one of
    /// them), a drag at the middle of the space between Work's header and its row is taken by Work's drop view and lights
    /// Work, and the drawn light covers every pixel row from the header's top to the row's bottom. Red at base
    /// (xg2295a/red-base.log): a gap of the list's spacing between the two drop views, no drop view at its middle and two
    /// boxes with unlit pixel rows between them.
    @MainActor
    func testGroupDropTargetIsOneRegionWithNoGapBetweenRows() throws {
        let motion = AgentWindowModel.reduceMotion
        AgentWindowModel.reduceMotion = { true }   // the light shows at once (no fade)
        defer { AgentWindowModel.reduceMotion = motion }
        try groupDropRouting { m, _, views, pb in
            let host = try XCTUnwrap(views.first?.window?.contentView)
            // Work's pieces (its header, its row "web"), top to bottom in the host's coordinates.
            let work = views.filter { groupDropView(m, [$0], pb, "group:w1") != nil }
                .map { host.convert($0.convert($0.bounds, to: nil), from: nil) }
                .sorted { host.isFlipped ? $0.minY < $1.minY : $0.maxY > $1.maxY }
            XCTAssertEqual(work.count, 2, "control: Work's header and its row: \(work)")
            guard work.count == 2 else { return }
            let (a, b) = (work[0], work[1])
            let gap = host.isFlipped ? b.minY - a.maxY : a.minY - b.maxY
            XCTAssertEqual(gap, 0, accuracy: 0.5, "the two drop views abut: \(a) \(b)")
            // Halfway between the header's drop view and the row's: the middle of the list's spacing between them.
            let half = AgentSidebarList.spacing / 2
            let midY = host.isFlipped ? (a.maxY + b.minY) / 2 : (a.minY + b.maxY) / 2
            let mid = host.convert(NSPoint(x: a.midX, y: midY), to: nil)
            let over = views.filter { $0.convert($0.bounds, to: nil).contains(mid) }
            XCTAssertFalse(over.isEmpty, "a drop view at the space's middle")
            if let v = over.first {
                let d = PaneDropRoutingDrag(pb, at: mid)
                XCTAssertEqual(v.draggingEntered(d), .copy)
                XCTAssertEqual(m.dragHints.group, "group:w1", "the space between Work's rows lights Work")
                v.draggingExited(d)
            }
            // Drawn: lit against unlit, every pixel row of Work's region differs (a gap would draw as the unlit list).
            @MainActor func render() throws -> NSBitmapImageRep {
                for _ in 0..<6 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                return rep
            }
            let off = try render()
            m.dragHints.begin()
            m.groupDropOver("group:w1")
            let on = try render()
            m.dragHints.end()
            let scale = CGFloat(on.pixelsWide) / host.bounds.width
            let x = Int(a.midX * scale)   // the light lies over the content: lit differs from unlit wherever it is
            let top = host.isFlipped ? a.minY + half : host.bounds.height - a.maxY + half
            let bottom = host.isFlipped ? b.maxY - half : host.bounds.height - b.minY - half
            var unlit: [Int] = []
            for y in Int((top * scale).rounded(.up))..<Int((bottom * scale).rounded(.down)) {
                guard let p = on.colorAt(x: x, y: y), let q = off.colorAt(x: x, y: y) else { unlit.append(y); continue }
                let delta = abs(p.redComponent - q.redComponent) + abs(p.greenComponent - q.greenComponent)
                    + abs(p.blueComponent - q.blueComponent)
                if delta < 0.02 { unlit.append(y) }
            }
            XCTAssertGreaterThan(bottom - top, 20, "control: a header and a row")
            XCTAssertEqual(unlit, [], "Work's light has no unlit pixel row between its top and its bottom")
        }
    }

    /// Red at base: the type conformed to nothing (no public.data). Still no text: no text field or other app reads it.
    @MainActor
    func testGroupDropRoutingRowTypeIsDataNeverText() throws {
        let pb = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.grouptype.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([AgentRowDragSourceView.pasteboardItem(try dropToken("api"))]))
        XCTAssertEqual(pb.availableType(from: [NSPasteboard.PasteboardType(UTType.data.identifier)]), .agentRow,
                       "a drop view registered for public.data matches it")
        XCTAssertTrue(UTType(NSPasteboard.PasteboardType.agentRow.rawValue)?.conforms(to: .data) == true,
                      "by its identifier alone, in any process")
        XCTAssertTrue(pb.availableType(from: [.string, NSPasteboard.PasteboardType(UTType.text.identifier)]) == nil, "no text")
        XCTAssertFalse(UTType.agentRow.conforms(to: .text))
        XCTAssertEqual(pb.data(forType: .agentRow).map { String(decoding: $0, as: UTF8.self) }, try dropToken("api"))
    }
}
