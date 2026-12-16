import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1786 (#1778 R5): the sidebar's rows are Equatable and drawn with `.equatable()`, so a session switch evaluates only
/// the two rows whose selection changed; every value a row draws still redraws it (a stale row is worse than a slow one).
/// Counted by row bodies (AgentSidebarRowView.bodyProbe), never timed. Offscreen: a never-shown window, a fake terminal.
extension AgentWindowD1Tests {

    /// Runs `body` with the row-body probe recording each evaluated row's title; the probe is cleared after.
    /// #2696: `tag` (a rig's rowTag): only titles that start with it are kept, the tag cut off, so `take` returns the
    /// rig's own row names. The probe is one static for the whole process: a sibling test's host that is still alive
    /// (an AX cache, an autorelease pool not yet drained) draws its rows into it on a theme store publish, as CI's
    /// "api", "api" did in the stray row. nil: every title (the older callers).
    @MainActor
    func withRowBodies(tag: String? = nil, _ body: (_ take: () -> [String]) throws -> Void) rethrows {
        var seen: [String] = []
        AgentSidebarRowView.bodyProbe = { title in
            guard let tag else { return seen.append(title) }
            if title.hasPrefix(tag) { seen.append(String(title.dropFirst(tag.count))) }
        }
        defer { AgentSidebarRowView.bodyProbe = nil }
        try body { defer { seen = [] }; return seen }
    }

    /// #2602 (CI flake): every sidebar row and pane body observes ThemeStore.shared itself (their liveTheme, which no `==`
    /// sees), so one store publish re-runs them all. An earlier row leaves such a publish pending: a theme select's asset
    /// Task hops back to the main actor later and assigns `images` even when there are none (ThemeStore.select), and on a
    /// loaded runner it lands inside the next counting row (s2 -> s6 drew all six rows after the retheme rows). Runs
    /// `attempt` (which builds its own rig) up to `tries` times while counting the publishes of `publishers`; an attempt
    /// that saw one is dropped and redone, and only the kept attempt's `checks` run. The last attempt is kept whatever it
    /// saw, so a row is never weaker than one plain run. Returns the attempt number kept (1-based). `publishers` nil: the
    /// theme store's alone.
    @MainActor
    @discardableResult
    func quietAttempt(_ publishers: [ObservableObjectPublisher]? = nil, tries: Int = 3,
                      _ attempt: (_ n: Int) throws -> [() -> Void]) rethrows -> Int {
        final class Count { var n = 0 }
        let watched = publishers ?? [ThemeStore.shared.objectWillChange]
        var n = 0
        while true {
            n += 1
            let seen = Count()
            let subs = watched.map { $0.sink { _ in seen.n += 1 } }
            let checks = try withExtendedLifetime(subs) { try attempt(n) }   // counting until the attempt returns
            if seen.n == 0 || n >= tries {
                if n > 1 { print("#2602 quietAttempt: kept attempt \(n) of \(tries) (\(seen.n) publish(es) in it)") }
                checks.forEach { $0() }
                return n
            }
        }
    }

    /// #2696: a tag no other rig shares (a fresh one per rig), put in front of each row's title through its alias.
    func rowTag() -> String { "t\(UUID().uuidString.prefix(8))-" }

    /// A rig row: `name` (its key, what live(_:) finds) titled `tag + name` through its alias ("" tag: the bare name).
    @MainActor
    func rigSession(_ name: String, _ state: AgentState, ago: TimeInterval, tag: String) -> AgentSession {
        session(name, state, ago: ago, alias: tag.isEmpty ? "" : tag + name)
    }

    /// The real sidebar hosted offscreen over `names` (idle, no group), the model visible; closed by the caller's defer.
    /// `tag`: see rowTag (#2696).
    @MainActor
    func rowRig(_ names: [String], tag: String = "") -> (AgentIslandStore, AgentWindowModel, NSWindow, () -> Void) {
        let st = store(names.enumerated().map { rigSession($1, .idle, ago: Double($0 + 1) * 10, tag: tag) })
        let m = windowModel(st)
        _ = fakeTerminal(m)
        m.setVisible(true)
        let (win, host) = AXTreeSupport.hosted(AgentSidebarView(model: m), CGSize(width: 320, height: 600))
        let spin: () -> Void = {
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        return (st, m, win, spin)
    }

    /// The counting row: each switch evaluates exactly the old and the new selected rows' bodies (at base: every realized
    /// row, 6 per switch in lag1778a's probe: the row's openPR closure made every row unequal).
    @MainActor
    func testSessionSwitchRedrawsOnlyTheTwoRowsWhoseSelectionChanged() {
        sessionSwitchRow(strayAt: nil)
    }

    /// #2602: CI's s2 -> s6 failure made on purpose: a theme store publish (what a theme select's late asset Task sends)
    /// in the first attempt's s2 -> s6 switch redraws all six rows, and that attempt is dropped; the second keeps the rule.
    @MainActor
    func testSessionSwitchRowRedoesTheAttemptAStrayThemePublishReached() {
        let (kept, stray) = sessionSwitchRow(strayAt: 1)
        XCTAssertEqual(kept, 2, "the attempt the stray publish reached is redone")
        XCTAssertEqual(Set(stray), ["s1", "s2", "s3", "s4", "s5", "s6"], "the stray publish redraws every row (CI's failure): \(stray)")
    }

    /// #2696 (CI: the stray row drew [s1..s6, "api", "api"]): another rig's host still alive (held here on purpose, an
    /// "api" sidebar like testARowsPRChipOpensThroughItsModel's) draws its rows into the same process-wide probe on a
    /// theme store publish, and a foreign title handed to the probe directly is dropped too: the recorder counts only
    /// its own rig's rows. The unfiltered titles show the foreign host did draw (the row is not vacuous).
    @MainActor
    func testRowBodiesCountOnlyTheRigsOwnRows() {
        withCachePrefs {
            let (_, fm, fwin, fspin) = rowRig(["api"], tag: rowTag())   // the sibling's host, its own tag
            defer { fwin.contentView = nil; fwin.close(); fm.close() }
            fm.click(live("api"))
            fspin()
            let tag = rowTag()
            let (_, m, win, spin) = rowRig(["s1", "s2"], tag: tag)
            defer { win.contentView = nil; win.close(); m.close() }
            var all: [String] = []
            withRowBodies(tag: tag) { take in
                let counted = AgentSidebarRowView.bodyProbe
                AgentSidebarRowView.bodyProbe = { all.append($0); counted?($0) }
                m.click(live("s1"))
                spin()
                _ = take()
                AgentSidebarRowView.bodyProbe?("api")   // a foreign name straight into the recorder
                XCTAssertEqual(take(), [], "a foreign title is not counted")
                all = []
                ThemeStore.shared.objectWillChange.send()   // what reaches every live row (the stray row's publish)
                spin()
                fspin()
                let mine = take()
                XCTAssertTrue(all.contains { $0.hasSuffix("-api") }, "the foreign host drew on the publish: \(all)")
                XCTAssertEqual(Set(mine), ["s1", "s2"], "only this rig's rows, the tag cut off: \(mine)")
                XCTAssertFalse(mine.contains { $0.hasSuffix("api") }, "no foreign row counted: \(mine)")
            }
            XCTAssertFalse(win.isVisible || fwin.isVisible, "never shown")
        }
    }

    /// The counting row's body (#2602: a fresh rig per attempt; an attempt a theme store publish reached is redone,
    /// quietAttempt). `strayAt`: the attempt whose s2 -> s6 switch also gets a theme store publish (nil: none). Returns
    /// the attempt kept and the bodies the stray step drew.
    @MainActor
    @discardableResult
    func sessionSwitchRow(strayAt: Int?) -> (kept: Int, stray: [String]) {
        var stray: [String] = []
        var kept = 0
        withCachePrefs {
            kept = quietAttempt { attempt in
                let names = ["s1", "s2", "s3", "s4", "s5", "s6"], tag = rowTag()   // #2696: a fresh tag per attempt
                let (_, m, win, spin) = rowRig(names, tag: tag)
                defer { win.contentView = nil; win.close(); m.close() }
                var checks: [() -> Void] = []
                withRowBodies(tag: tag) { take in
                    m.click(live("s1"))
                    spin()
                    _ = take()   // the first draw (and whatever selection the model started with)
                    var prev = "s1"
                    for n in ["s4", "s2", "s6", "s1"] {
                        m.click(live(n))
                        let strayHere = attempt == strayAt && n == "s6"
                        if strayHere { ThemeStore.shared.objectWillChange.send() }
                        spin()
                        XCTAssertEqual(m.selection, live(n))
                        let bodies = take(), p = prev
                        if strayHere { stray = bodies }
                        checks.append {
                            XCTAssertEqual(Set(bodies), [p, n], "only the old and the new selection redraw: \(p) -> \(n) (attempt \(attempt))")
                            XCTAssertEqual(bodies.count, 2, "one body each: \(p) -> \(n), drew \(bodies) (attempt \(attempt))")
                        }
                        prev = n
                    }
                }
                XCTAssertFalse(win.isVisible, "never shown")
                return checks
            }
        }
        return (kept, stray)
    }

    /// #2602: quietAttempt keeps the first attempt no watched publish reached and runs only its checks; a publish in
    /// every attempt keeps the last (never fewer checks than one plain run); a publisher not watched changes nothing.
    @MainActor
    func testQuietAttemptRedoesOnlyAnAttemptAPublishReached() {
        let p = ObservableObjectPublisher(), other = ObservableObjectPublisher()
        var ran: [Int] = []
        XCTAssertEqual(quietAttempt([p]) { n in [{ ran.append(n) }] }, 1, "a quiet attempt is kept")
        XCTAssertEqual(ran, [1])
        ran = []
        XCTAssertEqual(quietAttempt([p]) { n in
            if n == 1 { p.send() }
            return [{ ran.append(n) }]
        }, 2, "a publish in the first attempt: the second is kept")
        XCTAssertEqual(ran, [2], "only the kept attempt's checks run")
        ran = []
        XCTAssertEqual(quietAttempt([p], tries: 3) { n in
            p.send()
            return [{ ran.append(n) }]
        }, 3, "a publish in every attempt: the last is kept")
        XCTAssertEqual(ran, [3])
        ran = []
        XCTAssertEqual(quietAttempt([p]) { n in
            other.send()
            return [{ ran.append(n) }]
        }, 1, "an unwatched publisher")
        XCTAssertEqual(ran, [1])
        ran = []
        XCTAssertEqual(quietAttempt { n in
            if n == 1 { ThemeStore.shared.objectWillChange.send() }
            return [{ ran.append(n) }]
        }, 2, "nil watches the theme store")
        XCTAssertEqual(ran, [2])
    }

    /// Every drawn change still redraws its row through the equality: a state change (title line, detail, age), a new
    /// number (a session added above shifts them), Row details (every row), the UI size (the row's own liveTheme, which
    /// `==` does not see), and an unchanged publish redraws none.
    @MainActor
    func testEveryDrawnChangeStillRedrawsItsRow() {
        withRethemeStore {
            withCachePrefs {
                let tag = rowTag()   // #2696: only this rig's rows are counted
                let (st, m, win, spin) = rowRig(["s1", "s2", "s3"], tag: tag)
                defer { win.contentView = nil; win.close(); m.close() }
                withRowBodies(tag: tag) { take in
                    m.click(live("s1"))
                    spin()
                    _ = take()
                    st.sessions = st.sessions   // an equal publish: no row changed
                    spin()
                    XCTAssertEqual(take(), [], "an equal publish redraws no row")

                    st.sessions = st.sessions.map { $0.key.name == "s2" ? rigSession("s2", .blocked, ago: 20, tag: tag) : $0 }
                    spin()
                    XCTAssertTrue(take().contains("s2"), "s2's state change redraws s2")

                    // #2094 (QA r2094r4 n1): a change in place (s3 stays in Sessions, oldest, same number) redraws it:
                    // its row slot is the same view, so only the slot's `l.row == r.row` lets the new row through.
                    st.sessions = st.sessions.map { $0.key.name == "s3" ? rigSession("s3", .idle, ago: 300, tag: tag) : $0 }
                    spin()
                    XCTAssertTrue(take().contains("s3"), "s3's age change in place redraws s3")

                    st.sessions = [rigSession("s0", .idle, ago: 1, tag: tag)] + st.sessions   // numbers shift by one
                    spin()
                    // s2 (Needs you, number 1) keeps its number; s1 and s3 move down one.
                    XCTAssertTrue(Set(["s1", "s3"]).isSubset(of: Set(take())), "a shifted number redraws its row")

                    var d = st.details
                    d.state.toggle()
                    st.details = d
                    spin()
                    XCTAssertTrue(Set(["s0", "s1", "s2", "s3"]).isSubset(of: Set(take())), "Row details redraw every row")

                    ThemeStore.shared.setScale(0.85)
                    spin()
                    XCTAssertTrue(Set(["s0", "s1", "s2", "s3"]).isSubset(of: Set(take())), "the UI size redraws every row")
                }
            }
        }
    }

    /// The equality itself: equal inputs compare equal (so a row can be skipped), and a change to each input the row
    /// draws compares unequal. AgentSidebar.Row's == is synthesized over all its stored fields; a few are pinned here.
    @MainActor
    func testEveryRowInputBreaksEquality() {
        let row = AgentSidebar.row(session("api", .idle, ago: 30), details: .all, now: Self.now)
        let m = windowModel(store([]))
        defer { m.close() }
        let tip = AgentMiniTip()
        let base = AgentSidebarRowView(row: row, selected: false, number: 1, inView: false, model: m, mini: false, show: .all,
                                       tip: tip)
        XCTAssertTrue(base == AgentSidebarRowView(row: row, selected: false, number: 1, inView: false, model: m, mini: false,
                                                  show: .all, tip: tip), "equal inputs: equal (the row can be skipped)")
        func with(_ f: (inout AgentSidebarRowView) -> Void) -> AgentSidebarRowView { var v = base; f(&v); return v }
        func rowWith(_ f: (inout AgentSidebar.Row) -> Void) -> AgentSidebarRowView { var r = row; f(&r); return base.withRow(r) }
        let other = windowModel(nil)
        defer { other.close() }
        var noState = AgentIslandRowDetails.all
        noState.state = false
        var noShortcut = AgentIslandRowDetails.all
        noShortcut.shortcut = false
        let inks = AgentSidebarRowView.Inks(primary: .red, quiet: .gray, blue: .blue, blocked: .orange, mark: .green,
                                            badges: ThemeRuntime.palette)
        let changed: [(String, AgentSidebarRowView)] = [
            ("title", base.withRow(AgentSidebar.row(session("web", .idle, ago: 30), details: .all, now: Self.now))),
            ("state", base.withRow(AgentSidebar.row(session("api", .blocked, ago: 30), details: .all, now: Self.now))),
            ("age", rowWith { $0.age = "9h" }),
            ("open PR count", rowWith { $0.prCount = 3 }),
            ("PR links", rowWith { $0.prLinks = [AgentIsland.PRChip(label: "repo#1", title: "t", url: nil)] }),
            ("agents", rowWith { $0.agents = 2 }),
            ("merged", rowWith { $0.merged = 4 }),
            ("host", rowWith { $0.host = "box" }),
            ("remote", rowWith { $0.remote = AgentSidebar.Remote(host: "box", name: "api", alias: "", stale: false, cwd: nil) }),
            ("model slot", rowWith { $0.modelSlot.toggle() }),
            ("model", rowWith { $0.model = "Opus 4.7" }),
            ("effort", rowWith { $0.effort = "high" }),
            ("session", rowWith { $0.session = nil }),
            ("selected", with { $0 = AgentSidebarRowView(row: row, selected: true, number: 1, model: m, tip: tip) }),
            ("number", with { $0.number = 2 }),
            ("no number", with { $0.number = nil }),
            ("in view", with { $0.inView = true }),
            ("mini", with { $0.mini = true }),
            ("inks", with { $0.inks = inks }),
            ("Row details: state", with { $0.show = noState }),
            ("Row details: shortcut", with { $0.show = noShortcut }),
            ("tip", with { $0.tip = AgentMiniTip() }),
            ("no tip", with { $0.tip = nil }),
            ("model (another window)", with { $0.model = other }),
        ]
        for (name, v) in changed { XCTAssertFalse(base == v, "a change to \(name) redraws the row") }
    }

    /// The PR chip's click moved from a closure to the row's model (#1786): the sidebar row's "Open pull request" action
    /// still opens through the window model's openURL seam (a recorder; nothing opens). Read through this process's own
    /// accessibility tree of a never-shown window; no event.
    @MainActor
    func testARowsPRChipOpensThroughItsModel() {
        withCachePrefs {
            let pr = DchSessionMeta.PR(url: "https://github.com/acme/api/pull/12", repo: "acme/api", num: 12, title: "t")
            let st = store([session("api", .idle, ago: 10, meta: DchSessionMeta(openPRs: [pr], merged: 0))])
            let m = windowModel(st)
            _ = fakeTerminal(m)
            m.setVisible(true)
            var opened: [String] = []
            m.openURL = { opened.append($0.absoluteString) }
            let restore = AXTreeSupport.axOn()
            defer { restore() }
            let (win, host) = AXTreeSupport.hosted(AgentSidebarView(model: m), CGSize(width: 320, height: 600))
            defer { win.contentView = nil; win.close(); m.close() }
            var actions: [NSAccessibilityCustomAction] = []
            let end = Date().addingTimeInterval(5)
            while actions.isEmpty && Date() < end {
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                actions = rowActions(host).filter { $0.name.hasPrefix("Open pull request") }
            }
            XCTAssertEqual(actions.count, 1, "the row's one PR action: \(actions.map(\.name))")
            for a in actions { XCTAssertTrue(a.handler?() ?? false, a.name) }
            XCTAssertEqual(opened, ["https://github.com/acme/api/pull/12"], "through the model's openURL seam, once")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// Every custom accessibility action under `host`, each name once (a wrapper can repeat its button's).
    func rowActions(_ host: NSView) -> [NSAccessibilityCustomAction] {
        var out: [NSAccessibilityCustomAction] = []
        func walk(_ e: Any, depth: Int) {
            guard depth < 60, let o = e as? NSObject else { return }
            if o.responds(to: Selector(("accessibilityCustomActions"))) {
                out += o.value(forKey: "accessibilityCustomActions") as? [NSAccessibilityCustomAction] ?? []
            }
            for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { walk(k, depth: depth + 1) }
        }
        walk(host, depth: 0)
        return out.reduce(into: []) { acc, a in if !acc.contains(where: { $0.name == a.name }) { acc.append(a) } }
    }
}

private extension AgentSidebarRowView {
    /// The same inputs over another row.
    func withRow(_ r: AgentSidebar.Row) -> AgentSidebarRowView {
        AgentSidebarRowView(row: r, selected: selected, number: number, inView: inView, model: model, mini: mini, show: show,
                            tip: tip)
    }
}
