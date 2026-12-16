import AppKit
import ProsperTerminal
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2294 (operator: api | web | Empty, api's pane dragged onto the empty pane's centre gave Empty | web | api, and api
/// drew nothing until dragged again): a centre drop of a session onto an EMPTY pane fills it: the session moves there and
/// its old pane closes. A centre drop on a session pane still swaps, and the title switcher's pick still swaps.
/// Fakes only: the drops go to the model's own methods; the hosted row is a never-shown window on recorder terminals.
extension AgentWindowD1Tests {
    /// Red at base: the drop swapped (["", "web", "api"], three panes). Pane header and sidebar row carry one token, and
    /// the drop by row id (drop(_:into:zone:)) is the same path.
    @MainActor
    func testPaneEmptyFillCentreDropMovesTheSessionAndClosesItsPane() throws {
        for byRow in [false, true] {
            try paneSwitcherModel(["api", "web"], targets: ["api", "web", nil]) { m, panes in
                let a = try XCTUnwrap(panes.first), e = try XCTUnwrap(panes.last)
                m.paneArea = Self.wideArea
                let token = try XCTUnwrap(m.paneDragToken(a), "control: api's header drags")
                XCTAssertEqual(token, try dropToken("api"), "control: the pane header carries the row's token")
                XCTAssertTrue(m.dropChanges(token, into: e, zone: .centre), "the verdict: the drop changes the layout")
                XCTAssertTrue(m.dropOver(e, at: CGPoint(x: 500, y: 400), in: Self.dropPane, token: token), "the hint is drawn")
                XCTAssertTrue(m.dropHover?.pane == e && m.dropHover?.zone == .centre, "the centre of the empty pane lit")
                if byRow {
                    XCTAssertTrue(m.drop(dropKey("api"), into: e, zone: .centre))
                } else {
                    XCTAssertTrue(m.drop(token, into: e, at: CGPoint(x: 500, y: 400), in: Self.dropPane))
                }
                XCTAssertEqual(m.layout.panes.map { paneSwitcherName(m, $0.id) }, ["web", "api"], "the empty pane filled")
                XCTAssertFalse(m.layout.order.contains(a), "api's old pane closed")
                XCTAssertEqual(m.layout.order.last, e, "api is in the empty pane's slot")
                XCTAssertEqual(m.layout.focused, e, "the pane under the drop has the focus")
                XCTAssertEqual(m.selectedRow?.title, "api", "the selection follows, as a sidebar click")
                XCTAssertTrue(m.dropHover == nil && m.paneRefusal == nil, "no indicator, no refusal")
                XCTAssertNil(m.runtimes[a], "the closed pane's runtime is freed (its client ends)")
            }
        }
    }

    /// Kept: a centre drop on a pane that shows a session still swaps, and the title switcher's pick of a session shown
    /// elsewhere into an empty pane still swaps (only the drop fills). Mutant fill-always (put replaced by fill in choose)
    /// turns the switcher row red; fill-closes-on-session-pane turns the swap row red.
    @MainActor
    func testPaneEmptyFillSessionCentreStillSwapsAndTheSwitcherStillSwaps() throws {
        try paneSwitcherModel(["api", "web"], targets: ["api", "web"]) { m, panes in
            let a = try XCTUnwrap(panes.first), w = try XCTUnwrap(panes.last)
            m.paneArea = Self.wideArea
            let token = try XCTUnwrap(m.paneDragToken(a))
            XCTAssertTrue(m.dropChanges(token, into: w, zone: .centre))
            XCTAssertTrue(m.drop(token, into: w, at: CGPoint(x: 500, y: 400), in: Self.dropPane))
            XCTAssertEqual(m.layout.order, [a, w], "no pane added or closed")
            XCTAssertEqual(m.layout.panes.map { paneSwitcherName(m, $0.id) }, ["web", "api"], "the two swapped")
            XCTAssertEqual(m.layout.focused, w, "the pane under the drop has the focus")
        }
        try paneSwitcherModel(["api", "web"], targets: ["api", "web", nil]) { m, panes in
            let e = try XCTUnwrap(panes.last)
            m.choose(dropKey("api"), into: e)
            XCTAssertEqual(m.layout.panes.map { paneSwitcherName(m, $0.id) }, ["", "web", "api"], "the switcher swaps")
        }
    }

    /// The pure verb: fill on an empty pane moves and closes; on a session pane, an unshown target or its own pane it is put.
    @MainActor
    func testPaneEmptyFillLayoutVerb() throws {
        let api = PaneTarget.session(dir: "/tmp/dch-test", name: "api"), web = PaneTarget.session(dir: "/tmp/dch-test", name: "web")
        let l = paneLayout([api, web, nil])
        let (a, w, e) = (l.order[0], l.order[1], l.order[2])
        let filled = try l.fill(api, in: e).get()
        XCTAssertEqual(filled.order, [w, e])
        XCTAssertEqual(filled.panes.map(\.target), [web, api])
        XCTAssertEqual(try l.fill(api, in: w).get(), try l.put(api, in: w).get(), "a session pane: the swap")
        let other = PaneTarget.session(dir: "/tmp/dch-test", name: "docs")
        XCTAssertEqual(try l.fill(other, in: e).get(), try l.put(other, in: e).get(), "a session shown nowhere: put")
        XCTAssertEqual(try l.fill(api, in: a).get(), l, "its own pane: unchanged")
    }

    /// The blank pane: the moved session's terminal view is mounted in the hosted window after the drop (its slot holds
    /// it, in the window), and after the title switcher's swap into an empty pane too.
    @MainActor
    func testPaneEmptyFillMovedTerminalIsMounted() {
        for viaSwitcher in [false, true] {
            let (_, m, win, spin) = paneBodyRig([paneTarget("api"), paneTarget("web"), nil])
            defer { win.contentView = nil; win.close(); m.close() }
            let ids = m.layout.order
            guard ids.count == 3, let a = ids.first, let e = ids.last else { return XCTFail("three panes") }
            m.focusPane(e)
            spin()
            if viaSwitcher {
                m.choose(paneRowID("api"), into: e)
            } else {
                XCTAssertTrue(m.drop(AgentWindowModel.dragToken(paneRowID("api")) ?? "", into: e, at: CGPoint(x: 500, y: 400),
                                     in: Self.dropPane))
            }
            spin()
            let label = viaSwitcher ? "switcher" : "drop"
            XCTAssertEqual(m.layout.focused, e, "\(label): the filled pane focused")
            if !viaSwitcher { XCTAssertFalse(m.layout.order.contains(a), "drop: api's old pane closed") }
            XCTAssertEqual(m.terminal.key?.name, "api", "\(label): the focused pane's terminal attached api")
            let v = m.terminal.view
            XCTAssertNotNil(v, "\(label): a host view")
            XCTAssertTrue(v?.window === win, "\(label): the moved terminal's view is in the window (drawn)")
            XCTAssertTrue(v?.superview is AgentTerminalHostSlot, "\(label): held by its pane's slot")
        }
    }
}
