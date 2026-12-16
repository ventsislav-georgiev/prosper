import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp

/// #2125: the sidebar column, its content, the title row, the two strips and the mode switch take the values they draw
/// (Equatable, drawn with .equatable()), so a session switch evaluates none of their bodies; every value one of them
/// draws still redraws it (a stale count, mode switch or strip is worse than a slow one). Counted by bodies
/// (AgentSidebarContent.bodyProbe), never timed. Offscreen: a never-shown window, a fake terminal.
extension AgentWindowD1Tests {

    /// Runs `body` with the cut views' body probe recording each evaluated view's name; the probe is cleared after.
    @MainActor
    func withCutBodies(_ body: (_ take: () -> [String]) throws -> Void) rethrows {
        var seen: [String] = []
        AgentSidebarContent.bodyProbe = { seen.append($0) }
        defer { AgentSidebarContent.bodyProbe = nil }
        try body { defer { seen = [] }; return seen }
    }

    /// The real sidebar column (the column, the shell, the content) hosted offscreen over `names` (idle, no group).
    @MainActor
    /// `tag`: see rowTag (#2696, QA q1757: a row count sees only its own rig's rows).
    func columnRig(_ names: [String], tag: String = "") -> (AgentIslandStore, AgentWindowModel, NSWindow, () -> Void) {
        let st = store(names.enumerated().map { rigSession($1, .idle, ago: Double($0 + 1) * 10, tag: tag) })
        let m = windowModel(st)
        _ = fakeTerminal(m)
        m.setVisible(true)
        let (win, host) = AXTreeSupport.hosted(AgentSidebarColumn(model: m, width: m.sidebarWidth),
                                               CGSize(width: 320, height: 600))
        let spin: () -> Void = {
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        return (st, m, win, spin)
    }

    /// The counting row: each session switch evaluates none of the bodies #2125 cut (at base every one of them observed
    /// the model and re-ran on every publish), and the switch still reaches the two rows whose selection changed.
    @MainActor
    func testSessionSwitchEvaluatesNoCutSidebarBody() {
        withCachePrefs {
            let tag = rowTag()   // #2696: only this rig's rows are counted
            let (_, m, win, spin) = columnRig(["s1", "s2", "s3", "s4", "s5", "s6"], tag: tag)
            defer { win.contentView = nil; win.close(); m.close() }
            withCutBodies { cut in
                withRowBodies(tag: tag) { rows in
                    m.click(live("s1"))
                    spin()
                    _ = cut()   // the first draw happened at hosting, before the probe; what the first click drew
                    _ = rows()
                    var prev = "s1"
                    for n in ["s4", "s2", "s6", "s1"] {
                        m.click(live(n))
                        spin()
                        XCTAssertEqual(m.selection, live(n))
                        XCTAssertEqual(cut(), [], "a switch evaluates no cut body: \(prev) -> \(n)")
                        XCTAssertEqual(Set(rows()), [prev, n], "the switch still redraws the two rows: \(prev) -> \(n)")
                        prev = n
                    }
                    m.objectWillChange.send()   // a bare publish: nothing drawn changed
                    spin()
                    XCTAssertEqual(cut(), [], "a bare publish evaluates no cut body")
                    m.setSidebarMode(.mini)   // the probe is live: a drawn change still reaches the cut bodies
                    spin()
                    let mini = Set(cut())
                    XCTAssertTrue(mini.isSuperset(of: ["column", "content", "title row", "mode switch"]), "Mini: \(mini)")
                    m.setSidebarMode(.full)
                }
            }
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// Every drawn value still redraws its view through the equalities: the count (a state change), the sidebar mode
    /// (the column, the title row, the mode switch), the Always allow strip appearing and going, the New group strip
    /// appearing, each typed key and going, and the UI size (the views' own liveTheme, which `==` does not see).
    @MainActor
    func testEveryDrawnValueStillRedrawsItsCutView() {
        let k = "agentIslandAutoAllow", saved = Preferences.defaults.object(forKey: k)
        defer { Preferences.defaults.set(saved, forKey: k) }
        Preferences.agentIslandAutoAllow = false
        withRethemeStore {
            withCachePrefs {
                let (st, m, win, spin) = columnRig(["s1", "s2", "s3"])
                defer { win.contentView = nil; win.close(); m.close() }
                withCutBodies { take in
                    m.click(live("s1"))
                    spin()
                    _ = take()

                    st.sessions = st.sessions.map { $0.key.name == "s2" ? session("s2", .working, ago: 20) : $0 }
                    spin()
                    XCTAssertTrue(take().contains("title row"), "a state change redraws the count")

                    m.runSidebar(.autoAllow)
                    XCTAssertTrue(m.askingAlwaysAllow)
                    spin()
                    XCTAssertTrue(take().contains("always allow"), "the Always allow question redraws its strip")
                    m.answerAlwaysAllow(false)
                    spin()
                    XCTAssertTrue(take().contains("always allow"), "the answer takes the strip away")

                    m.newGroup = AgentWindowModel.NewGroupAsk()
                    spin()
                    XCTAssertTrue(take().contains("new group"), "New group… redraws its strip")
                    m.newGroup?.name = "g"
                    spin()
                    XCTAssertTrue(take().contains("new group"), "a typed key redraws the strip")
                    m.newGroup = nil
                    spin()
                    XCTAssertTrue(take().contains("new group"), "the strip goes")

                    m.setSidebarMode(.mini)
                    spin()
                    let mini = Set(take())
                    XCTAssertTrue(mini.isSuperset(of: ["column", "title row", "mode switch"]), "Mini redraws them: \(mini)")
                    m.setSidebarMode(.full)
                    spin()
                    let full = Set(take())
                    XCTAssertTrue(full.isSuperset(of: ["column", "title row", "mode switch"]), "Full redraws them: \(full)")

                    ThemeStore.shared.setScale(0.85)
                    spin()
                    let scaled = Set(take())
                    XCTAssertTrue(scaled.isSuperset(of: ["column", "content", "title row", "always allow", "new group",
                                                         "mode switch", "new session buttons"]),
                                  "the UI size redraws every cut view: \(scaled)")
                }
            }
        }
    }

    /// The equalities themselves: equal inputs compare equal (so a view can be skipped), and a change to each value a
    /// view draws compares unequal.
    @MainActor
    func testEveryCutViewInputBreaksEquality() {
        let st = store([session("api", .idle, ago: 30), session("web", .working, ago: 20)])
        let m = windowModel(st)
        _ = fakeTerminal(m)
        m.setVisible(true)   // the sections are built for a visible window
        let other = windowModel(nil)
        defer { m.close(); other.close() }

        // The column.
        typealias Column = AgentSidebarColumn.Drawn
        let col = Column(model: m, width: m.sidebarWidth, mode: .full, band: false)
        XCTAssertTrue(col == Column(model: m, width: m.sidebarWidth, mode: .full, band: false), "equal: the column skips")
        for (name, v) in [("mode", Column(model: m, width: m.sidebarWidth, mode: .mini, band: false)),
                          ("band", Column(model: m, width: m.sidebarWidth, mode: .full, band: true)),
                          ("model", Column(model: other, width: other.sidebarWidth, mode: .full, band: false))] {
            XCTAssertFalse(col == v, "a change to the column's \(name) redraws it")
        }

        // The title row.
        let title = AgentSidebarTitleRow.Inputs(m)
        XCTAssertEqual(title.count?.count, 2, "both live rows counted")
        XCTAssertTrue(title == AgentSidebarTitleRow.Inputs(m))
        var noStore = title; noStore.store = nil
        var mini = title; mini.mini = true
        var noCount = title; noCount.count = nil
        var state = title; state.count = title.count.map { $0.map { .init(state: .blocked, agents: $0.agents) } }
        var agents = title; agents.count = title.count.map { $0.map { .init(state: $0.state, agents: $0.agents + 1) } }
        var fewer = title; fewer.count = title.count.map { Array($0.dropLast()) }
        for (name, v) in [("store", noStore), ("mini", mini), ("no count", noCount), ("a row's state", state),
                          ("a row's sub-agents", agents), ("a row gone", fewer)] {
            XCTAssertFalse(title == v, "a change to the title row's \(name) breaks its inputs")
            XCTAssertFalse(AgentSidebarTitleRow.Drawn(model: m, inputs: title) == AgentSidebarTitleRow.Drawn(model: m, inputs: v),
                           "a change to the title row's \(name) redraws it")
        }
        XCTAssertTrue(AgentSidebarTitleRow.Drawn(model: m, inputs: title) == AgentSidebarTitleRow.Drawn(model: m, inputs: title))
        XCTAssertFalse(AgentSidebarTitleRow.Drawn(model: m, inputs: title)
                       == AgentSidebarTitleRow.Drawn(model: other, inputs: title), "another window's model")

        // The mode switch and the two strips.
        typealias Mode = AgentSidebarModeSwitch.Drawn
        XCTAssertTrue(Mode(model: m, mode: .full) == Mode(model: m, mode: .full))
        XCTAssertFalse(Mode(model: m, mode: .full) == Mode(model: m, mode: .slide), "the mode")
        XCTAssertFalse(Mode(model: m, mode: .full) == Mode(model: other, mode: .full), "the model")
        typealias Allow = AgentAlwaysAllowStrip.Drawn
        XCTAssertTrue(Allow(model: m, asking: true) == Allow(model: m, asking: true))
        XCTAssertFalse(Allow(model: m, asking: false) == Allow(model: m, asking: true), "the question")
        XCTAssertFalse(Allow(model: m, asking: true) == Allow(model: other, asking: true), "the model")
        typealias Group = AgentNewGroupStrip.Drawn
        let ask = AgentWindowModel.NewGroupAsk(session: nil, name: "g", refused: nil)
        XCTAssertTrue(Group(model: m, ask: ask) == Group(model: m, ask: ask))
        var named = ask; named.name = "gr"
        var refused = ask; refused.refused = "taken"
        var forRow = ask; forRow.session = st.sessions.first
        for (name, v) in [("no ask", nil), ("name", named), ("refusal", refused), ("session", forRow)] {
            XCTAssertFalse(Group(model: m, ask: ask) == Group(model: m, ask: v), "a change to the ask's \(name) redraws it")
        }
        XCTAssertFalse(Group(model: m, ask: ask) == Group(model: other, ask: ask), "the model")

        // The content: each of its own inputs, and the nested title row's and list's.
        typealias Content = AgentSidebarContent
        let inputs = Content.Inputs(m, show: .all)
        XCTAssertTrue(Content(model: m, inputs: inputs) == Content(model: m, inputs: Content.Inputs(m, show: .all)))
        var noState = AgentIslandRowDetails.all
        noState.state = false
        var c = [(String, Content.Inputs)]()
        func with(_ name: String, _ f: (inout Content.Inputs) -> Void) { var i = inputs; f(&i); c.append((name, i)) }
        with("title row") { $0.title = mini }
        with("always allow") { $0.askingAlwaysAllow.toggle() }
        with("new group") { $0.newGroup = ask }
        with("store on") { $0.hasStore.toggle() }
        with("no sections") { $0.noSections.toggle() }
        with("list (Row details)") { $0.list = AgentSidebarList.Inputs(m, show: noState) }
        with("mode") { $0.mode = .slide }
        for (name, v) in c { XCTAssertFalse(Content(model: m, inputs: inputs) == Content(model: m, inputs: v), "content's \(name)") }
        XCTAssertFalse(Content(model: m, inputs: inputs) == Content(model: other, inputs: inputs), "content's model")
    }
}
