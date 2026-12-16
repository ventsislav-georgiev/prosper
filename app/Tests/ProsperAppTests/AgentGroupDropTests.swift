import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2149 (operator: "when i drag and drop a session to another group, switch its group, right now dragging and dropping a
/// session works only in the panes"): a row (or a session pane's header) dropped on a sidebar group or the plain Sessions
/// section moves it through the Move to group menu's setGroup; the hovered target lights as a whole; the list scrolls near
/// its edges; a folded group unfolds after a short hover. Offscreen only: never-shown windows, the model's drop API and
/// the drag source's callbacks called directly; no drag session is ever started, no event posted, no real dch.
extension AgentWindowD1Tests {

    /// Sessions "api" (no group), "web" (Work, by hand), "api-qa" (QA, dch's pattern placement), "old-dch" (a dch
    /// before 1.196: no group key, so no Move to group), on a dch that sets groups; the moves recorded.
    @MainActor
    func groupDropRig() -> (AgentIslandStore, AgentWindowModel, Moves) {
        func s(_ name: String, _ group: String?, _ manual: String?) -> AgentSession {
            var x = session(name, .idle, ago: 30)
            x.group = group
            x.groupManual = manual
            return x
        }
        let st = store([s("api", "", ""), s("web", "Work", "work"), s("api-qa", "QA", ""), s("old-dch", nil, nil)])
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 196, 0])
        st.sessionGroups = [SessionGroup(id: "w1", name: "Work", pattern: "zzz"), SessionGroup(id: "qa", name: "QA", pattern: "-qa$"),
                            SessionGroup(id: "dash", name: "-x", pattern: "")]
        st.storedGroupCount = 3
        let m = windowModel(st)
        let moves = Moves()
        m.setGroup = { s, g, first in moves.all.append((s.name, g, first)) }
        m.setVisible(true)   // sections and rows are built by refresh(), which runs while the window shows
        return (st, m, moves)
    }
    final class Moves { var all: [(name: String, group: String?, configFirst: Bool)] = [] }

    /// Red at base: no groupDrop (compile error). A drop on a group moves the row there with the menu's call; Sessions
    /// is Automatic (the menu's --auto) for a row set by hand. Mutants 2149-drop-no-move and 2149-sessions-not-auto fail it.
    @MainActor
    func testGroupDropMovesToTheGroupAndSessionsIsAutomatic() throws {
        let (_, m, moves) = groupDropRig()
        defer { m.close() }
        XCTAssertEqual(m.sections.map(\.id), ["Sessions", "group:w1", "group:qa", "group:dash"], "control: the sections")
        XCTAssertEqual(m.sections.compactMap(AgentWindowModel.groupDropTarget), ["Sessions", "group:w1", "group:qa", "group:dash"])
        XCTAssertTrue(m.groupDrop(try dropToken("api"), onto: "group:w1"))
        XCTAssertTrue(moves.all.last.map { $0 == ("api", "Work", false) } == true, "api to Work: \(moves.all)")
        XCTAssertTrue(m.groupDrop(try dropToken("api-qa"), onto: "group:w1"), "a row placed by pattern moves too")
        XCTAssertTrue(moves.all.last.map { $0.name == "api-qa" && $0.group == "Work" } == true)
        XCTAssertTrue(m.groupDrop(try dropToken("web"), onto: "group:qa"))
        XCTAssertTrue(moves.all.last.map { $0.name == "web" && $0.group == "QA" } == true)
        XCTAssertTrue(m.groupDrop(try dropToken("web"), onto: "Sessions"), "Sessions clears a group set by hand")
        XCTAssertTrue(moves.all.last.map { $0.name == "web" && $0.group == nil } == true, "Automatic: \(moves.all)")
        XCTAssertEqual(moves.all.count, 4)
        XCTAssertEqual(AgentIsland.groupSetArgs("web", nil), ["--group-set", "web", "--auto", "--json"], "which dch gets as --auto")
    }

    /// Red at base: compile error. Its own group, Sessions for an Automatic row, a row with no Move to group (a dch
    /// before 1.196), an older control dch, a group the menu disables (a dash name), an empty pane's token or other text,
    /// and a section that is no target: nothing moves. Mutants 2149-own-group-moves, 2149-menu-rule-skipped,
    /// 2149-auto-row-to-sessions and 2149-dash-group-moves fail it.
    @MainActor
    func testGroupDropRefusesWhatTheMenuRefusesAndItsOwnGroup() throws {
        let (st, m, moves) = groupDropRig()
        defer { m.close() }
        XCTAssertFalse(m.groupDrop(try dropToken("web"), onto: "group:w1"), "its own group (set by hand)")
        XCTAssertFalse(m.groupDrop(try dropToken("api-qa"), onto: "group:qa"), "its own group (by pattern)")
        XCTAssertFalse(m.groupDrop(try dropToken("api"), onto: "Sessions"), "already Automatic")
        XCTAssertFalse(m.groupDrop(try dropToken("api"), onto: "group:dash"), "the menu's item is off for a dash name")
        let old = try XCTUnwrap(st.sessions.first { $0.key.name == "old-dch" })
        XCTAssertEqual(AgentWindowControls.moveToGroupMenu(old, store: st), [], "control: no Move to group for it")
        XCTAssertFalse(m.groupDrop(try dropToken("old-dch"), onto: "group:w1"), "no Move to group: no drop")
        XCTAssertFalse(m.groupDrop(AgentWindowModel.emptyPaneToken(UUID()), onto: "group:w1"), "an empty pane's token")
        XCTAssertFalse(m.groupDrop("api", onto: "group:w1"), "other text")
        XCTAssertFalse(m.groupDrop(try dropToken("api"), onto: "History"), "no such target")
        XCTAssertEqual(moves.all.count, 0, "nothing moved: \(moves.all)")
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 195, 0])
        XCTAssertFalse(m.groupDrop(try dropToken("api"), onto: "group:w1"), "a control dch that cannot set groups")
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 196, 0])
        XCTAssertTrue(m.groupDrop(try dropToken("api"), onto: "group:w1"), "control: the same drop moves on 1.196")
        XCTAssertEqual(moves.all.count, 1)
        m.close()
        XCTAssertFalse(m.groupDrop(try dropToken("api"), onto: "group:qa"), "a closed window")
    }

    /// Red at base: compile error. A session pane's header drags its row's token, so its drop on a group is the row's
    /// (the menu's move for that session); an empty pane's own token matches no row.
    @MainActor
    func testGroupDropOfASessionPaneHeaderIsItsRowsMove() throws {
        try withPaneMenu(true) {
            let (_, m, moves) = groupDropRig()
            defer { m.close() }
            m.select(dropKey("api"))
            let token = try XCTUnwrap(m.paneDragToken(m.layout.focused), "the session pane's header drags")
            XCTAssertEqual(token, try dropToken("api"), "its row's token")
            XCTAssertTrue(m.groupDrop(token, onto: "group:qa"))
            XCTAssertTrue(moves.all.last.map { $0.name == "api" && $0.group == "QA" } == true)
        }
    }

    /// Red at base: compile error. The drop keeps the selection and the pane's session: the moved row stays selected in
    /// its new section. Mutant 2149-drop-clears-selection fails it.
    @MainActor
    func testGroupDropKeepsTheSelectionAndThePane() throws {
        let (st, m, _) = groupDropRig()
        defer { m.close() }
        m.setGroup = { s, g, _ in   // dch's answer: the row's group as the island reads it back
            st.sessions = st.sessions.map { var x = $0; if x.key == s.key { x.group = g ?? ""; x.groupManual = g ?? "" }; return x }
        }
        let api = dropKey("api")
        m.select(api)
        let target = m.layout.panes.first { $0.id == m.layout.focused }?.target
        XCTAssertTrue(target != nil, "control: the pane shows api")
        XCTAssertTrue(m.groupDrop(try dropToken("api"), onto: "group:w1"))
        let end = Date().addingTimeInterval(2)
        while !(m.sections.first { $0.id == "group:w1" }?.rows.contains { $0.id == api } ?? false) && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(m.sections.first { $0.id == "group:w1" }?.rows.contains { $0.id == api } == true, "control: moved to Work")
        XCTAssertEqual(m.selection, api, "still selected")
        XCTAssertTrue(m.layout.panes.first { $0.id == m.layout.focused }?.target == target, "the pane keeps its session")
    }

    /// Red at base: compile error (no group hover, no AgentGroupDropLight). The hovered target lights as a whole (its
    /// header and every row), one at a time; #2148's quiet marks stay on the groups; the list body and its row slots are
    /// not re-run by a hover change; the list's auto-scroll anchor is found. Mutants 2149-light-every-target,
    /// 2149-hover-not-cleared and 2149-end-keeps-group fail it.
    @MainActor
    func testGroupDropHoverLightsOneTargetWithoutTheListBody() throws {
        final class Seen { var lit: [String: Int] = [:], drawn: [String: Int] = [:], marks: [String: Bool] = [:] }
        // One body per light per hints change: Sessions has its header and 2 rows (api, old-dch), Work its header and web.
        let seen = Seen()
        AgentGroupDropLight.probe = { section, lit in
            seen.drawn[section, default: 0] += 1
            if lit { seen.lit[section, default: 0] += 1 }
        }
        AgentGroupDropHint.probe = { seen.marks[$0] = $1 }
        defer { AgentGroupDropLight.probe = nil; AgentGroupDropHint.probe = nil }
        let (_, m, _) = groupDropRig()
        defer { m.close() }
        m.setVisible(true)
        let width = AgentWindowModel.fullSidebarWidth
        let (win, host) = AXTreeSupport.hosted(AgentSidebarView(model: m).frame(width: width, height: 900), CGSize(width: width, height: 900))
        defer { win.contentView = nil; win.close() }
        let spin = { for _ in 0..<6 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
        spin()
        XCTAssertEqual(Set(seen.drawn.keys), ["Sessions", "group:w1", "group:qa", "group:dash"], "a light on every target")
        XCTAssertEqual(seen.lit, [:], "none lit before a drag")
        let mid = NSPoint(x: width / 2, y: 450)
        XCTAssertTrue(AgentSidebarAutoScroll.list(at: mid, in: win) != nil, "the sidebar's list is found for the auto-scroll")
        withListBodies { take in
            _ = take()
            m.dragHints.begin()
            spin()
            seen.lit = [:]
            m.groupDropOver("group:w1")
            spin()
            XCTAssertEqual(seen.lit, ["group:w1": 2], "Work's header and its row lit, nothing else")
            XCTAssertTrue(seen.marks.count == 3 && seen.marks.values.allSatisfy { $0 }, "every group keeps its quiet mark")
            seen.lit = [:]
            m.groupDropOver("group:w1")
            m.groupDropOver("Sessions")
            spin()
            XCTAssertEqual(seen.lit, ["Sessions": 3], "the next target lit as a whole")
            XCTAssertEqual(m.dragHints.group, "Sessions")
            m.groupDropExit("group:w1")
            XCTAssertEqual(m.dragHints.group, "Sessions", "another target's exit leaves it")
            m.groupDropExit("Sessions")
            XCTAssertTrue(m.dragHints.group == nil, "its own exit clears it")
            m.groupDropOver("group:qa")
            m.dragHints.end()
            XCTAssertTrue(m.dragHints.group == nil, "the drag's end clears it")
            spin()
            let b = take()
            XCTAssertEqual(b.list, 0, "a hover change never re-runs the list body")
            XCTAssertEqual(b.slots, [], "nor any row slot")
        }
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// Red at base: compile error. A folded group unfolds after groupUnfoldDelay of hover (an injected clock: the delay is
    /// recorded, the work run by hand), not before, not when the drag left it or moved on, and stays unfolded after the
    /// drop. Mutants 2149-unfold-at-once, 2149-unfold-stale and 2149-unfold-no-delay fail it.
    @MainActor
    func testGroupDropFoldedGroupUnfoldsAfterTheHoverDelay() throws {
        let saved = Preferences.agentWindowCollapsedSections
        defer { Preferences.agentWindowCollapsedSections = saved }
        let (_, m, moves) = groupDropRig()
        defer { m.close() }
        var timers: [(delay: TimeInterval, work: @MainActor () -> Void)] = []
        m.groupUnfoldAfter = { timers.append(($0, $1)) }
        m.setCollapsed("group:w1", true)
        m.setCollapsed("group:qa", true)
        m.setCollapsed("Sessions", false)
        m.dragHints.begin()
        m.groupDropOver("Sessions")
        XCTAssertEqual(timers.count, 0, "an open section sets no timer")
        m.groupDropOver("group:w1")
        XCTAssertEqual(timers.count, 1)
        XCTAssertEqual(timers.last?.delay, AgentWindowModel.groupUnfoldDelay)
        XCTAssertEqual(AgentWindowModel.groupUnfoldDelay, 0.6, accuracy: 0.05, "about 0.6 s")
        m.groupDropOver("group:w1")
        XCTAssertEqual(timers.count, 1, "a hover update on the same group sets no second timer")
        XCTAssertTrue(m.isCollapsed("group:w1"), "not before the delay")
        timers.last?.work()
        XCTAssertFalse(m.isCollapsed("group:w1"), "unfolded after it")
        // Left before the delay: stays folded. Moved on and back: only the newest timer unfolds.
        m.groupDropOver("group:qa")
        let left = try XCTUnwrap(timers.last)
        m.groupDropExit("group:qa")
        left.work()
        XCTAssertTrue(m.isCollapsed("group:qa"), "the drag left it first")
        m.groupDropOver("group:qa")
        let first = try XCTUnwrap(timers.last)
        m.groupDropOver("Sessions")
        m.groupDropOver("group:qa")
        let second = try XCTUnwrap(timers.last)
        first.work()
        XCTAssertTrue(m.isCollapsed("group:qa"), "an older hover's timer does nothing")
        second.work()
        XCTAssertFalse(m.isCollapsed("group:qa"), "the newest does")
        XCTAssertTrue(m.groupDrop(try dropToken("api"), onto: "group:qa"))
        m.dragHints.end()
        XCTAssertFalse(m.isCollapsed("group:qa"), "stays unfolded after the drop")
        XCTAssertEqual(moves.all.count, 1)
        // A drag that ended before the delay: stays folded.
        m.setCollapsed("group:w1", true)
        m.dragHints.begin()
        m.groupDropOver("group:w1")
        let ended = try XCTUnwrap(timers.last)
        m.dragHints.end()
        ended.work()
        XCTAssertTrue(m.isCollapsed("group:w1"), "the drag ended first")
    }

    /// An offscreen scroll view (a flipped 2000 pt document in 400 pt) with the sidebar's anchor, in a never-shown window.
    @MainActor
    func autoScrollRig() -> (NSWindow, NSScrollView) {
        final class Doc: NSView { override var isFlipped: Bool { true } }
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        let sv = NSScrollView(frame: root.bounds)
        sv.hasVerticalScroller = false
        sv.automaticallyAdjustsContentInsets = false
        let doc = Doc(frame: NSRect(x: 0, y: 0, width: 300, height: 2000))
        sv.documentView = doc
        doc.addSubview(AgentSidebarScrollAnchor.Anchor(frame: NSRect(x: 0, y: 0, width: 1, height: 1)))
        root.addSubview(sv)
        win.contentView = root
        sv.tile()
        return (win, sv)
    }

    /// Red at base: compile error (no auto-scroll). In the bottom band the list scrolls down at `speed` points a second
    /// whatever the step rate (one 0.1 s step = two 0.05 s steps), a stall counts 0.1 s at most, it stops at the end
    /// (clamped), out of the band, over no list and at the drag's end; the top band scrolls up. Steps are counted.
    /// Mutants 2149-scroll-per-frame, 2149-scroll-no-stop-at-end and 2149-scroll-ignores-band fail it.
    @MainActor
    func testGroupDropAutoScrollSpeedAndStops() throws {
        let saved = (ThemeRuntime.scale, AgentSidebarAutoScroll.ticks)
        defer { ThemeRuntime.scale = saved.0; AgentSidebarAutoScroll.ticks = saved.1 }
        ThemeRuntime.scale = 1
        AgentSidebarAutoScroll.ticks = false
        let (win, sv) = autoScrollRig()
        defer { win.contentView = nil; win.close() }
        let y = { sv.contentView.bounds.origin.y }
        let a = AgentSidebarAutoScroll()
        XCTAssertTrue(AgentSidebarAutoScroll.list(at: NSPoint(x: 150, y: 200), in: win) === sv, "control: the anchor's list")
        a.update(at: NSPoint(x: 150, y: 200), in: win)
        XCTAssertEqual(a.direction, 0, "the middle: still")
        a.update(at: NSPoint(x: 150, y: 10), in: win)   // window y grows up: 10 is the bottom band
        XCTAssertEqual(a.direction, 1, "the bottom band: down")
        let t0 = ProcessInfo.processInfo.systemUptime   // update stamped the start just now
        a.step(now: t0 + 0.1)
        let one = y()
        XCTAssertEqual(one, AgentSidebarAutoScroll.speed * 0.1, accuracy: AgentSidebarAutoScroll.speed * 0.02, "speed x time")
        a.step(now: t0 + 0.15)
        a.step(now: t0 + 0.2)
        XCTAssertEqual(y() - one, AgentSidebarAutoScroll.speed * 0.1, accuracy: 0.5, "two half steps = one whole")
        a.step(now: t0 + 5.2)
        XCTAssertEqual(y() - one, AgentSidebarAutoScroll.speed * 0.2, accuracy: 0.5, "a stall counts 0.1 s at most")
        XCTAssertEqual(a.steps, 4)
        var n = 0, t = t0 + 5.2
        while a.direction != 0 && n < 1000 { t += 0.05; a.step(now: t); n += 1 }
        XCTAssertEqual(y(), 1600, accuracy: 0.5, "at the end")
        XCTAssertEqual(a.direction, 0, "stopped at the end")
        XCTAssertLessThan(n, 1000)
        let steps = a.steps
        a.step(now: t + 1)
        XCTAssertEqual(a.steps, steps, "no work once stopped")
        // The top band scrolls up; leaving the band, leaving the list and the drag's end stop it.
        a.update(at: NSPoint(x: 150, y: 395), in: win)
        XCTAssertEqual(a.direction, -1, "the top band: up")
        a.step(now: ProcessInfo.processInfo.systemUptime + 0.1)
        XCTAssertLessThan(y(), 1600, "scrolled up")
        a.update(at: NSPoint(x: 150, y: 200), in: win)
        XCTAssertEqual(a.direction, 0, "out of the band: stopped")
        a.update(at: NSPoint(x: 150, y: 10), in: win)
        a.update(at: NSPoint(x: 900, y: 10), in: win)
        XCTAssertEqual(a.direction, 0, "off the list: stopped")
        let src = AgentRowDragSourceView()
        src.autoScroll.update(at: NSPoint(x: 150, y: 10), in: win)
        XCTAssertEqual(src.autoScroll.direction, 1, "control: the source's scroll runs")
        src.ended()
        XCTAssertEqual(src.autoScroll.direction, 0, "the drag's end stops it")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// Red at base: begin() started the hints before AppKit's session and nothing ended them when the session was
    /// refused (QA #2148 n3). A refused session (nil or a throw) ends the hints at once; an accepted one keeps them.
    /// Mutant 2149-refused-keeps-hints fails it.
    @MainActor
    func testGroupDropRefusedDragSessionEndsTheHints() throws {
        struct Refused: Error {}
        let saved = AgentRowDragSourceView.beginSession
        defer { AgentRowDragSourceView.beginSession = saved }
        let hints = AgentDragHints()
        let e = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: NSPoint(x: 5, y: 5), modifierFlags: [],
                                                 timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        for (why, start) in [("nil", { () throws -> NSDraggingSession? in nil }), ("throws", { () throws -> NSDraggingSession? in throw Refused() })] {
            AgentRowDragSourceView.beginSession = { _, _, _ in try start() }
            let src = AgentRowDragSourceView(frame: NSRect(x: 0, y: 0, width: 120, height: 20))   // AppKit refuses a zero drag frame
            src.token = try dropToken("api")
            src.begin(e, hints: hints)
            XCTAssertFalse(hints.active, "refused (\(why)): the hints end at once")
            XCTAssertTrue(AgentRowDragSourceView.live == nil, "nothing held (\(why))")
        }
        var calls = 0
        AgentRowDragSourceView.beginSession = { _, _, _ in calls += 1; return NSDraggingSession() }   // a bare session: nothing starts
        let src = AgentRowDragSourceView(frame: NSRect(x: 0, y: 0, width: 120, height: 20))
        src.token = try dropToken("api")
        src.begin(e, hints: hints)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(hints.active, "control: an accepted session keeps them to its end")
        src.ended()
        XCTAssertFalse(hints.active)
    }

    /// The operator's render (PROSPER_RENDER_DIR): the sidebar mid-drag at scale 1 with Work lit (QA quietly marked).
    @MainActor
    func testGroupDropRender() throws {
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        ThemeRuntime.scale = 1
        let (_, m, _) = groupDropRig()
        defer { m.close() }
        m.setVisible(true)
        let size = CGSize(width: AgentWindowModel.fullSidebarWidth, height: 520)
        let off = try render(AgentSidebarView(model: m).frame(width: size.width, height: size.height), size: size, dark: true)
        m.dragHints.begin()
        m.groupDropOver("group:w1")
        let on = try render(AgentSidebarView(model: m).frame(width: size.width, height: size.height), size: size, dark: true)
        try save(on, "group-drop-work-lit")
        m.dragHints.end()
        XCTAssertNotEqual(on.representation(using: .png, properties: [:]), off.representation(using: .png, properties: [:]),
                          "the light draws")
    }
}
