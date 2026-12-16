import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #2077 (phase 1, measure only): the main-thread time of the Agent Sessions window's pane and X-ray drawer operations,
/// from the action to the frame's layout and display. Each op runs 5 warm-up times, then 50 timed times; a run is the
/// action, `layoutSubtreeIfNeeded()`, `displayIfNeeded()` plus a CATransaction flush on the content view, and one zero-length
/// run loop pass with a second layout and display (work the action queued on the main queue). The terminal's GPU draw is
/// not measurable here (never-shown window). Offscreen only: the window is built by AgentsWindow.makeWindow with no
/// autosave and never shown, ordered in or made key; no event is built or posted; the dch reads go through fakes (an open's
/// read parks until it is cancelled, so the drawer's first frame is the placeholder's; data is applied by the op that
/// times it); the terminal spawns a FakeChild. Heavy only (PROSPER_HEAVY_TESTS=1). No budget asserts (CI machines differ):
/// a gross guard of 1 s p95 per op (Self.grossGuard). Prints "PERF <op> p50 .. p95 .. max .." lines and a split per phase.
@MainActor
final class AgentPanePerfTests: XCTestCase {
    private let d1 = AgentWindowD1Tests()
    static let warm = 5, runs = 50
    /// A regression to seconds only: on a loaded Mac p95 reached 126 ms (release) and 495 ms (debug) on today's code (#2077 runs 2, 3).
    static let grossGuard = 1000.0
    static let names = ["api", "api-qa", "web", "web-qa", "docs", "docs-qa", "ops", "ops-qa", "cli", "cli-qa", "db", "db-qa"]

    func key(_ n: String) -> AgentSessionKey { AgentSessionKey(dir: "/tmp/dch-test", name: n) }

    /// 12 sessions: 2 blocked (Needs you), the rest in Sessions and two groups (QA: "-qa$", Docs: "^doc"); some with
    /// subagents, shells and open PRs; 10 history records.
    func store() -> AgentIslandStore {
        let pr = { (n: Int) in DchSessionMeta.PR(url: "https://github.com/acme/repo/pull/\(n)", repo: "acme/repo", num: n, title: "t") }
        let sessions = Self.names.enumerated().map { i, n in
            var s = d1.session(n, i % 6 == 1 ? .blocked : i % 3 == 0 ? .working : .idle, ago: TimeInterval(60 * (i + 1)),
                               agents: i % 4 == 0 ? 3 : 0, meta: i % 3 == 2 ? DchSessionMeta(openPRs: (1...(i % 5 + 1)).map(pr), merged: i) : nil)
            if i % 2 == 0 { s.shells = (1...2).map { DchShell(id: "\($0)", pid: $0, started: 0, command: "make test") } }
            s.cwd = "/Users/example/\(n)"
            s.agent = "claude"   // #2196: the drawer opens for agent sessions only
            return s
        }
        let st = d1.store(sessions, history: (1...10).map { d1.record("old-\($0)") })
        st.sessionGroups = [SessionGroup(id: "qa", name: "QA", pattern: "-qa$"), SessionGroup(id: "docs", name: "Docs", pattern: "^doc")]
        return st
    }

    /// Big answers: 60 tasks, 300 chapters (with responses), 20 memory items.
    static let tasks: (Int32, Data) = (0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.header] + (1...60).map {
        #"{"task":{"id":"\#($0)","title":"Task number \#($0) with a longer title","status":"\#($0 % 3 == 0 ? "done" : "pending")","label":"pending","note":"a note","created":"2026-11-16T09:00:00Z","updated":"2026-11-16T11:00:00Z","blocked_by":[]}}"#
    } + [#"{"done":true,"count":60,"dropped":0}"#]))
    static let memory: (Int32, Data) = (0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.memory[0]] + (1...20).map {
        #"{"memory":{"id":"m\#($0)","title":"Memory item \#($0)","kind":"feedback","scope":"user","path":"/Users/example/m\#($0).md","session":null}}"#
    } + [#"{"done":true,"count":20,"dropped":0}"#]))
    static let chapters: (Int32, Data) = (0, Data((#"{"schema":1,"session":"api","session_id":"0b1f6a52-4c1e-4d7a-9a51-2f6d8c3e7a10","live":true,"corpus":"claude","reason":null,"available":true,"chapters":["#
        + (1...300).map { #"{"anchor":"f3a41c:\#($0 * 100)","offset":\#($0 * 100),"i":\#($0),"at":\#(1794304860 + $0),"title":"Prompt number \#($0): please look at the parser and fix the failing row","kind":"prompt","partial":false,"error":false,"response":"Done: fixed the parser row \#($0) and reran the suite","tools":"Bash \#($0 % 7)"}"# }.joined(separator: ",")
        + #"],"chapters_evicted":false,"refs":[],"dropped_keys":0}"#).utf8))

    struct Samples {
        var total: [Double] = [], model: [Double] = [], layout: [Double] = [], display: [Double] = [], tail: [Double] = []
        static func pct(_ v: [Double], _ p: Double) -> Double {
            let s = v.sorted()
            guard !s.isEmpty else { return 0 }
            return s[min(s.count - 1, Int((Double(s.count) * p).rounded(.up)) - 1)]
        }
    }

    static func ms(_ body: () -> Void) -> Double {
        let c = ContinuousClock(), t = c.now
        body()
        let d = c.now - t
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Lets queued work land outside the timed part (debounced refreshes, the panel's parked reads starting).
    func settle(_ v: NSView) {
        for _ in 0..<3 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            v.layoutSubtreeIfNeeded()
            v.displayIfNeeded()
        }
    }

    /// `op`'s run i, timed with the view's update; `before`/`after` untimed (setup and undo of the op).
    @discardableResult
    func measure(_ name: String, _ v: NSView, model: AgentWindowModel? = nil, before: (Int) -> Void = { _ in },
                 after: (Int) -> Void = { _ in }, _ op: (Int) -> Void) -> Samples {
        var s = Samples()
        for i in 0..<(Self.warm + Self.runs) {
            before(i)
            settle(v)
            let m = Self.ms { op(i) }
            let l = Self.ms { v.layoutSubtreeIfNeeded() }
            let d = Self.ms { v.displayIfNeeded(); CATransaction.flush() }
            let t = Self.ms {
                RunLoop.current.run(until: Date())
                v.layoutSubtreeIfNeeded()
                v.displayIfNeeded()
                CATransaction.flush()
            }
            after(i)
            guard i >= Self.warm else { continue }
            s.total.append(m + l + d + t); s.model.append(m); s.layout.append(l); s.display.append(d); s.tail.append(t)
        }
        let f = { (x: Double) in String(format: "%.2f", x) }
        let p = Samples.pct
        print("PERF \(name) p50 \(f(p(s.total, 0.5))) p95 \(f(p(s.total, 0.95))) max \(f(s.total.max() ?? 0)) ms | p50 split: "
              + "action \(f(p(s.model, 0.5))) layout \(f(p(s.layout, 0.5))) display \(f(p(s.display, 0.5))) tail \(f(p(s.tail, 0.5)))"
              + " | p95 split: action \(f(p(s.model, 0.95))) layout \(f(p(s.layout, 0.95))) display \(f(p(s.display, 0.95))) tail \(f(p(s.tail, 0.95)))")
        XCTAssertLessThan(p(s.total, 0.95), Self.grossGuard, "\(name): a gross regression (p95 over \(Self.grossGuard) ms)")
        // Hotspot split (untimed): the sidebar rows' body evaluations per run (AgentSidebarRowView.bodyProbe).
        // #2124: and the pane tree's (area root, pane columns), the X-ray drawer's and dock's, and the model's paneArea
        // changes and the follow() runs they cost (`model` given)
        var bodies = 0, area = 0, columns = 0
        AgentSidebarRowView.bodyProbe = { _ in bodies += 1 }
        AgentPaneArea.areaProbe = { area += 1 }
        AgentPaneArea.bodyProbe = { _ in columns += 1 }
        XrayPaneProbe.bodies = [:]
        defer { AgentSidebarRowView.bodyProbe = nil; AgentPaneArea.areaProbe = nil; AgentPaneArea.bodyProbe = nil; XrayPaneProbe.bodies = nil }
        let changes = model?.paneAreaChanges ?? 0, follows = model?.paneAreaFollows ?? 0
        for i in 0..<10 { before(i); settle(v); op(i); v.layoutSubtreeIfNeeded(); settle(v); after(i) }
        let xray = { (k: String) in Double((XrayPaneProbe.bodies ?? [:]).filter { $0.key.hasPrefix(k + " ") }.values.reduce(0, +)) / 10 }
        print("PERF-COUNT \(name): sidebar row bodies per run \(Double(bodies) / 10)")
        print("PERF-COUNT \(name): per run (before, op, after): area bodies \(Double(area) / 10) pane columns \(Double(columns) / 10)"
              + " xray drawer \(xray("drawer")) dock \(xray("dock")) button \(xray("button"))"
              + " tab strips \(Double(XrayPaneProbe.bodies?["strip"] ?? 0) / 10)"   // #2124
              + (model.map { " paneArea changes \(Double($0.paneAreaChanges - changes) / 10) follows \(Double($0.paneAreaFollows - follows) / 10)" } ?? ""))
        return s
    }

    /// The window on the 12-session store, 1600x900 at scale 1 (#2124 r6: `width` wide), the gate on, the X-ray seams
    /// faked; all put back after.
    func rig(panes: Int, width: CGFloat = 1600, _ body: (AgentWindowModel, AgentsNSWindow, NSView) throws -> Void) throws {
        try requireHeavyTests()
        let d = Preferences.defaults, keys = ["agentWindowStyle", "xrayBottomTab", "xrayBottomFraction", "xrayDocked"]
        XCTAssertFalse(d === UserDefaults.standard, "a private defaults store")
        let saved = keys.map { d.object(forKey: $0) }
        let theme = (ThemeRuntime.scale, ThemeRuntime.opacity, ThemeRuntime.frost), gate = AgentPaneLayout.splitsEnabled
        let seams = (XrayPanels.dch, XrayPanels.run, XrayPanels.model, XrayPanels.window, XrayPanels.chaptersRead, XrayPanels.keepRows)
        let drawerOpen = XrayPanels.shared.drawerOpen
        defer {
            for (k, v) in zip(keys, saved) { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
            (ThemeRuntime.scale, ThemeRuntime.opacity, ThemeRuntime.frost) = theme
            AgentPaneLayout.splitsEnabled = gate
            XrayPanels.shared.open = [:]
            (XrayPanels.dch, XrayPanels.run, XrayPanels.model, XrayPanels.window, XrayPanels.chaptersRead, XrayPanels.keepRows) = seams
            XrayPanels.shared.drawerOpen = drawerOpen
        }
        XrayPanels.shared.drawerOpen = false   // #2144, #2263: these rows open the drawer themselves (the default opens it)
        (ThemeRuntime.scale, ThemeRuntime.opacity, ThemeRuntime.frost) = (1, 1, false)
        AgentPaneLayout.splitsEnabled = true
        let m = d1.windowModel(store())
        defer { m.close() }
        m.terminal.request = { AgentTerminalSpawn.local($0, cols: $1, rows: $2, dch: "/opt/example/bin/dch", env: [:]) }
        m.terminal.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        m.setVisible(true)
        m.select(.live(key("api")))
        if panes > 1 { m.adopt(d1.paneLayout(Self.names.prefix(panes).map { d1.paneTarget($0) })) }
        XrayPanels.dch = XrayPanelTasksTests.gate([1, 171, 0])
        // An open's read parks until its panel stops (cancel): the drawer draws its placeholder; ops apply data themselves.
        XrayPanels.run = { _, _, _ in try? await Task.sleep(for: .seconds(3600)); return (-1, Data()) }
        XrayPanels.model = { [weak m] _ in m }
        XrayPanels.chaptersRead = XrayPanels.fromDch
        XrayPanels.keepRows = { false }
        let win = AgentsWindow.makeWindow(m, autosave: nil)
        defer { XrayPanels.shared.open = [:]; win.contentViewController = nil; win.close() }   // QA R2077 n1: close it too
        XrayPanels.window = { [weak win] _ in win }
        win.setContentSize(NSSize(width: width, height: 900))
        let v = try XCTUnwrap(win.contentView)
        settle(v)
        XCTAssertEqual(m.layout.panes.count, panes, "the fixture's panes")
        try body(m, win, v)
        XCTAssertFalse(win.isVisible, "never shown")
    }

    func ids(_ m: AgentWindowModel) -> [AgentSidebar.RowID] { Self.names.map { .live(key($0)) } }

    /// #2135 (untimed, from `after`): the shown view's new surfaces and the host views freed over a row's runs (warm-up,
    /// timed and the bodies count): a switch back to a kept session builds none and frees none. "freed" stays 0 here: the
    /// runs share the test's autorelease pool, which holds every dropped view to the test's end (an app's event drains it).
    @MainActor final class Tally {
        let surfaces = NSHashTable<AnyObject>.weakObjects(), views = NSHashTable<AnyObject>.weakObjects()
        var built = 0, seen = 0, runs = 0
        func after(_ m: AgentWindowModel) {
            runs += 1
            guard let v = m.terminal.view else { return }
            if !views.contains(v) { views.add(v); seen += 1 }
            if let s = v.surface, !surfaces.contains(s) { surfaces.add(s); built += 1 }
        }
        var line: String { "surfaces built \(built) views made \(seen) freed \(seen - views.allObjects.count) over \(runs) runs" }
    }

    /// Op 1: a sidebar click on another session (one pane), and the keyboard's next/previous.
    func testSessionSwitchOnePane() throws {
        try rig(panes: 1) { m, _, v in
            let ids = ids(m)
            let cold = Tally()
            measure("agents.switch click (1 pane)", v, after: { _ in cold.after(m) }) { i in m.select(ids[(i + 1) % ids.count]) }
            // #2135: attribution (untimed): a cold click keeps the shown session only when it is live (#1790), else detaches it
            print("PERF-COUNT agents.switch click (1 pane): phase \(m.terminal.phase) kept \(m.terminal.keptKeys.count) \(cold.line)")
            // #2135: the same click within 4 sessions (shown + 3 kept, #1790 keptCap): each comes back whole, no surface rebuild
            let warm = Tally()
            measure("agents.switch click warm (1 pane, 4 sessions)", v, after: { _ in warm.after(m) }) { i in m.select(ids[(i + 1) % 4]) }
            print("PERF-COUNT agents.switch click warm (1 pane, 4 sessions): phase \(m.terminal.phase) kept \(m.terminal.keptKeys.count) \(warm.line)")
            measure("agents.switch key down/up (1 pane)", v) { i in m.move((i / 8) % 2 == 0 ? 1 : -1) }
            XCTAssertEqual(m.layout.panes.count, 1)
        }
    }

    /// Op 1 and 3: on a 3-pane layout, a click on a session another pane shows (that pane takes the focus), with the drawer
    /// closed, then open (the drawer follows the focus: xrayFollow).
    func testSessionSwitchThreePanesAndDrawerFollow() throws {
        try rig(panes: 3) { m, win, v in
            let shown = Self.names.prefix(3).map { AgentSidebar.RowID.live(key($0)) }
            measure("agents.switch focus pane (3 panes, drawer closed)", v) { i in m.select(shown[(i + 1) % 3]) }
            XCTAssertEqual(m.layout.panes.count, 3, "a shown session focuses its pane, no park")
            XCTAssertTrue(win.toggleXray())
            settle(v)
            measure("xray.follow focus pane (3 panes, drawer open)", v, model: m) { i in m.select(shown[(i + 1) % 3]) }
            XCTAssertTrue(XrayPanels.shared.open[m.layout.focused] != nil, "the drawer followed the focus")
            measure("agents.switch click unshown session (3 panes, drawer open)", v) { i in m.select(ids(m)[3 + i % 9]) }
        }
    }

    /// Op 2: on 2 panes (3 columns at 1600 pt leave no room for a 4th), split the focused pane (2 -> 3), close it
    /// (3 -> 2); Open to the Side (2 -> 3) and close.
    func testPaneOpenAndClose() throws {
        try rig(panes: 2) { m, _, v in
            measure("agents.paneOpen split (2->3)", v, after: { _ in
                XCTAssertEqual(m.layout.panes.count, 3, "split, not refused")
                if m.layout.panes.count == 3 { m.perform(.closePane); self.settle(v) }
            }) { _ in XCTAssertTrue(m.perform(.split(.columns))) }
            measure("agents.paneClose (3->2)", v, before: { _ in
                if m.layout.panes.count == 2 { m.perform(.split(.columns)); self.settle(v) }
            }) { _ in XCTAssertTrue(m.perform(.closePane)) }
            XCTAssertEqual(m.layout.panes.count, 2)
            measure("agents.paneOpen open to the side (2->3)", v, after: { _ in
                XCTAssertEqual(m.layout.panes.count, 3, "opened to the side, not refused")
                if m.layout.panes.count == 3 { m.perform(.closePane); self.settle(v) }
            }) { i in m.openToTheSide(.live(self.key(Self.names[3 + i % 9]))) }
            XCTAssertEqual(m.layout.panes.count, 2)
        }
    }

    /// Op 3: the drawer opens (first frame: the placeholder, the reads parked) and closes, on 1 and 3 panes; and a re-open
    /// that draws the kept rows on its first frame (#1976).
    func testDrawerOpenAndClose() throws {
        for panes in [1, 3] {
            try rig(panes: panes) { m, win, v in
                measure("xray.open (\(panes) pane, placeholder)", v, model: m, after: { _ in win.toggleXray(); self.settle(v) }) { _ in
                    XCTAssertTrue(win.toggleXray())
                }
                measure("xray.close (\(panes) pane)", v, model: m, before: { _ in win.toggleXray(); self.settle(v) }) { _ in
                    XCTAssertTrue(win.toggleXray())
                }
                XCTAssertTrue(XrayPanels.shared.open.isEmpty)
                guard panes == 3 else { return }
                XrayPanels.keepRows = { true }
                XCTAssertTrue(win.toggleXray())
                XrayPanels.shared.open[m.layout.focused]?.apply(tasks: Self.tasks, memory: Self.memory, chapters: Self.chapters)
                win.toggleXray()   // closed: its rows are kept for the next open
                settle(v)
                measure("xray.open (3 panes, kept rows: 60 tasks, 300 prompts)", v, model: m, after: { _ in win.toggleXray(); self.settle(v) }) { _ in
                    XCTAssertTrue(win.toggleXray())
                }
            }
        }
    }

    /// #2124 r6 calibration: where the 3-pane close and the 1-pane open go outside the drawer. The same open and close as
    /// testDrawerOpenAndClose, docked (the product default) and overlay (no room made: the panes and terminals keep their
    /// frames), at 1600 pt and at 2200 pt (3 panes still tile beside the docked drawer: no too-small crossing). Untimed
    /// first: the pane area and the panes shown closed and open, the terminal host views in the window and how many of
    /// them one close keeps, re-adds, and keeps at a new size.
    /// Opt-in (PROSPER_CALIBRATION=1, #2279): too slow for the nightly heavy budget.
    func testDrawerDockCalibration() throws {
        try requireHeavyTests()
        try requireCalibrationRuns()
        func hosts(_ v: NSView) -> [AgentTerminalHostView] {
            (v as? AgentTerminalHostView).map { [$0] } ?? v.subviews.flatMap(hosts)
        }
        let docked = XrayPanels.shared.docked
        defer { XrayPanels.shared.docked = docked }
        for (panes, width) in [(3, 1600.0), (3, 2200.0), (1, 1600.0)] {
            for dock in [true, false] {
                try rig(panes: panes, width: width) { m, win, v in
                    XrayPanels.shared.docked = dock
                    settle(v)
                    let name = "\(panes) pane, \(Int(width)) pt, \(dock ? "docked" : "overlay")"
                    let closed = (m.paneArea.size, m.shownPanes.count)
                    XCTAssertTrue(win.toggleXray())
                    settle(v)
                    let open = (m.paneArea.size, m.shownPanes.count, hosts(v)), sizes = open.2.map(\.frame.size)
                    let changes = m.paneAreaChanges
                    XCTAssertTrue(win.toggleXray())
                    settle(v)
                    let after = hosts(v)
                    let kept = after.filter { a in open.2.contains { $0 === a } }.count
                    // (host, open size, closed size) of each host the close kept and resized
                    let both = zip(open.2, sizes).filter { h, s in after.contains { $0 === h } && h.frame.size != s }.map { ($0, $1, $0.frame.size) }
                    print("PERF-COUNT xray dock (\(name)): pane area closed \(closed.0) shown \(closed.1), open \(open.0) shown \(open.1);"
                          + " one close: paneArea changes \(m.paneAreaChanges - changes), terminal hosts \(open.2.count) -> \(after.count)"
                          + " (kept \(kept), re-added \(after.count - kept)), kept and resized \(both.count)")
                    XCTAssertTrue(XrayPanels.shared.open.isEmpty)
                    // the terminal views' own resize, the pane tree untouched: each kept host set to its open, then its
                    // closed size (what a docked toggle does to it), put back to its closed size after
                    if !both.isEmpty {
                        measure("xray dock: \(both.count) terminal hosts resized alone (\(name))", v) { i in
                            for (h, o, c) in both { h.setFrameSize(i % 2 == 0 ? o : c) }
                        }
                        for (h, _, c) in both { h.setFrameSize(c) }
                        settle(v)
                    }
                    measure("xray.open (\(name))", v, model: m, after: { _ in win.toggleXray(); self.settle(v) }) { _ in
                        XCTAssertTrue(win.toggleXray())
                    }
                    measure("xray.close (\(name))", v, model: m, before: { _ in win.toggleXray(); self.settle(v) }) { _ in
                        XCTAssertTrue(win.toggleXray())
                    }
                    XCTAssertTrue(XrayPanels.shared.open.isEmpty)
                }
            }
        }
    }

    /// Op 4: the drawer's tab strip (each tab the big answers give) and the bottom pane's tabs.
    func testDrawerTabSwitch() throws {
        try rig(panes: 3) { m, win, v in
            XCTAssertTrue(win.toggleXray())
            let p = try XCTUnwrap(XrayPanels.shared.open[m.layout.focused])
            p.apply(tasks: Self.tasks, memory: Self.memory, chapters: Self.chapters)
            settle(v)
            let tabs = p.tabs
            XCTAssertTrue(tabs.count >= 3, "\(tabs)")
            measure("xray.tab (\(tabs.map(\.rawValue).joined(separator: "/")))", v) { i in p.select(tabs[(i + 1) % tabs.count]) }
            for t in tabs {
                measure("xray.tab -> \(t.rawValue)", v, before: { _ in p.select(tabs.first { $0 != t } ?? t) }) { _ in p.select(t) }
            }
            let bottom = XrayBottomTab.allCases
            measure("xray.bottomTab", v) { i in XrayBottomPane.shared.show(bottom[(i + 1) % bottom.count]) }
        }
    }

    /// Calibration: the forced layout and display with nothing changed. Split: the drawer's view alone (XrayPanelView in a
    /// never-shown window at the drawer's size) for a tab switch and an apply, against the same ops in the whole window.
    func testCalibrationAndDrawerAlone() throws {
        try rig(panes: 3) { _, _, v in measure("noop (3 panes, whole window)", v) { _ in } }
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        p.apply(tasks: Self.tasks, memory: Self.memory, chapters: Self.chapters)
        let win = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 440, height: 860), styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Themed(keepsViews: true) { XrayPanelView(panel: p) })
        host.frame = CGRect(x: 0, y: 0, width: 440, height: 860)
        win.contentView = host
        defer { win.contentView = nil; win.close(); p.stop() }   // QA R2077 n1
        settle(host)
        let tabs = p.tabs
        measure("xray.tab alone (drawer view only)", host) { i in p.select(tabs[(i + 1) % tabs.count]) }
        p.select(.prompts)
        measure("xray.apply alone, Prompts (drawer view only)", host, before: { _ in
            p.apply(tasks: (1, Data()), memory: (1, Data()), chapters: (1, Data()))
        }) { _ in p.apply(tasks: Self.tasks, memory: Self.memory, chapters: Self.chapters) }
        XCTAssertFalse(win.isVisible)
    }

    /// #2124 r3 calibration: a pane's X-ray content while its `open` entry is set (the Slot tells it, as XrayDrawer is told).
    struct OpenHost<C: View>: View {
        @ObservedObject var slot: XrayPanels.Slot
        let pane: UUID
        @ViewBuilder let content: (XrayPanelModel) -> C
        var body: some View { if let p = XrayPanels.shared.open[pane] { content(p) } }
    }

    /// #2124 r3 calibration: the drawer's open and close hosted alone (an NSHostingView at the window row's 1600x900, no
    /// terminal, no pane tree), and its parts alone: nothing, XrayPanelView, XrayBottomView, the drawer; placeholder (not
    /// read) and kept rows (60 tasks on Tasks). Then 40 plain button rows with and without an empty `.help("")` (what each
    /// unblocked XrayTaskRowView carries). Against "xray.open (1 pane, placeholder)" in testDrawerOpenAndClose.
    /// Opt-in (PROSPER_CALIBRATION=1, #2279): too slow for the nightly heavy budget.
    func testDrawerOpenAloneCalibration() throws {
        try requireHeavyTests()
        try requireCalibrationRuns()
        let pane = UUID(), target = XrayTarget(name: "api", dir: "/tmp/dch-test"), size = CGSize(width: 1600, height: 900)
        let w = XrayDrawerWidth.width(stored: XrayDrawerWidth.shared.points, offered: size.width)
        let open = XrayPanels.shared.open
        defer { XrayPanels.shared.open = open }
        XrayPanels.shared.open = [:]
        func row<V: View>(_ name: String, kept: Bool = false, _ content: @escaping (XrayPanelModel) -> V) {
            let host = NSHostingView(rootView: Themed(keepsViews: true) {
                OpenHost(slot: XrayPanels.shared.slot(pane), pane: pane, content: content).frame(width: size.width, height: size.height)
            })
            let win = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            host.frame = CGRect(origin: .zero, size: size)
            win.contentView = host
            defer { XrayPanels.shared.open[pane] = nil; win.contentView = nil; win.close() }
            settle(host)
            var next: XrayPanelModel?
            measure("xray.open alone: \(name)", host, before: { _ in
                let p = XrayPanelModel(target: target, tab: .tasks)
                p.now = { XrayPanelTasksTests.now }
                if kept { p.apply(tasks: Self.tasks, memory: Self.memory, chapters: Self.chapters); XrayTaskFoldTests.unfold(p) }   // #2240: all 60 drawn
                next = p
            }, after: { _ in XrayPanels.shared.open[pane] = nil; self.settle(host) }) { _ in XrayPanels.shared.open[pane] = next }
            XCTAssertFalse(win.isVisible, "never shown")
        }
        row("nothing (harness)") { _ in Color.clear }
        for kept in [false, true] {
            let k = kept ? "kept rows: 60 tasks" : "placeholder"
            row("XrayPanelView (\(k))", kept: kept) { XrayPanelView(panel: $0).frame(width: w) }
            row("XrayBottomView (\(k))", kept: kept) { XrayBottomView(panel: $0, target: target, store: AgentIslandController.shared.store, total: size.height).frame(width: w) }
            row("XrayDrawer (\(k))", kept: kept) { _ in XrayDrawer(pane: pane, target: target) }
            // #2124 r4: XrayBottomView's parts alone: the 5-button strip, the handle, the default tab's list
            let bottom = { (p: XrayPanelModel) in
                XrayBottomView(panel: p, target: target, store: AgentIslandController.shared.store, total: size.height)
            }
            row("XrayBottomView strip (\(k))", kept: kept) { bottom($0).strip.frame(width: w) }
            if !kept {   // what the 5 Buttons cost over their labels: the same capsule strip of 5 plain Texts
                row("XrayBottomView strip as 5 Texts, no Buttons (\(k))") { _ in
                    HStack(spacing: 0) {
                        ForEach(XrayBottomTab.allCases, id: \.self) {
                            Text(verbatim: $0.rawValue).font(Neon.font(10.5, weight: .medium)).padding(.horizontal, sz(8)).padding(.vertical, sz(3))
                        }
                    }
                    .padding(sz(2)).overlay(Capsule().stroke(XrayInk.stroke, lineWidth: 1)).fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, sz(10)).frame(width: w)
                }
            }
            row("XrayBottomView handle (\(k))", kept: kept) { bottom($0).handle.frame(width: w) }
            let store = AgentIslandController.shared.store, tab = XrayBottomPane.shared.tab
            row("XrayBottomView list \(tab.rawValue), store \(store == nil ? "nil" : "set") (\(k))", kept: kept) { _ in
                Group {   // XrayBottomView's own branch for the Agents/Shells/PRs tabs
                    if let store { XrayBottomSession(store: store, target: target, tab: tab) } else { XrayBottomLists.body(tab, nil, now: 0) }
                }.frame(width: w)
            }
        }
        for help in [false, true] {
            row("40 button rows\(help ? " + .help(\"\")" : "")") { _ in
                VStack(spacing: 0) {
                    ForEach(0..<40, id: \.self) { i in
                        let b = Button {} label: { Text(verbatim: "Task number \(i) with a longer title").frame(height: 22) }.buttonStyle(.plain)
                        if help { b.help("") } else { b }
                    }
                }.frame(width: w)
            }
        }
        // #2124 r5: the kept Tasks rows' parts: 36 rows (the drawer's visible count) as XrayTaskRowView, as the list draws
        // it (+ XrayScrollRow), as a copy of its body (TaskRowShape), and the copy with one part left out each
        let n = 36
        struct Line: Identifiable { let id: String, row: XrayTaskRow }
        func rows(_ p: XrayPanelModel) -> [Line] {
            Array(p.taskLines.compactMap { l in l.task.map { Line(id: l.id, row: XrayTaskRow($0, now: XrayPanelTasksTests.now)) } }.prefix(n))
        }
        func list<V: View>(_ name: String, _ cell: @escaping (XrayPanelModel, String, XrayTaskRow) -> V) {
            row("\(n) task rows: \(name)", kept: true) { p in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) { ForEach(rows(p)) { cell(p, $0.id, $0.row) } }
                }.padding(sz(10)).frame(width: w)
            }
        }
        list("XrayTaskRowView") { p, _, r in XrayTaskRowView(row: r, cols: p.taskCols) {} }
        list("XrayTaskRowView + XrayScrollRow (the list's cell)") { p, id, r in
            XrayTaskRowView(row: r, cols: p.taskCols) {}.modifier(XrayScrollRow(panel: p, id: id, tab: .tasks))
        }
        list("TaskRowShape, all parts (a copy)") { p, _, r in ThemedShape(shape: TaskRowShape(row: r, cols: p.taskCols, drop: [])) }
        list("TaskRowShape without theme observer") { p, _, r in TaskRowShape(row: r, cols: p.taskCols, drop: []) }
        for part in TaskRowShape.Part.allCases {
            list("TaskRowShape without \(part.rawValue)") { p, _, r in ThemedShape(shape: TaskRowShape(row: r, cols: p.taskCols, drop: [part])) }
        }
        list("TaskRowShape title only") { p, _, r in TaskRowShape(row: r, cols: p.taskCols, drop: Set(TaskRowShape.Part.allCases)) }
        list("one Text per row") { _, _, r in Text(verbatim: r.title).frame(height: sz(XrayText.rowHeight)) }
        // the row model the list builds per body (XrayPanelView.taskList), 60 tasks: work per row, not layout
        let p = XrayPanelModel(target: target, tab: .tasks)
        p.apply(tasks: Self.tasks, memory: Self.memory, chapters: Self.chapters)
        XrayTaskFoldTests.unfold(p)   // #2240: Pending and Done are folded by default
        defer { p.stop() }
        let tasks = p.taskLines.compactMap(\.task)
        XCTAssertTrue(tasks.count >= n, "\(tasks.count) tasks shown")
        let inits = (0..<Self.runs).map { _ in Self.ms { for t in tasks { _ = XrayTaskRow(t, now: XrayPanelTasksTests.now) } } }
        print(String(format: "PERF XrayTaskRow init x%d (the shown tasks) p50 %.3f p95 %.3f ms", tasks.count, Samples.pct(inits, 0.5), Samples.pct(inits, 0.95)))
    }

    /// #2124 r5 calibration: XrayTaskRowView's theme observer (#891) around the copy of its body.
    struct ThemedShape: View {
        @ObservedObject var liveTheme = ThemeStore.shared
        let shape: TaskRowShape
        var body: some View { shape }
    }

    /// #2124 r5 calibration: XrayTaskRowView's body as its parts (a copy; `drop` leaves parts out). Keep in step with
    /// XrayPanel.swift's XrayTaskRowView.rowButton.
    struct TaskRowShape: View {
        enum Part: String, CaseIterable { case button, mark, id, link, label, age, probes, help, frame }
        let row: XrayTaskRow, cols: XrayTaskCols, drop: Set<Part>

        struct On<M: ViewModifier>: ViewModifier {
            let on: Bool, m: M
            func body(content: Content) -> some View { if on { content.modifier(m) } else { content } }
        }
        func probe(_ kind: String) -> On<AgentPaneProbe> { On(on: !drop.contains(.probes), m: AgentPaneProbe(kind: kind)) }

        var body: some View {
            Group {
                if drop.contains(.button) { cells } else { Button {} label: { cells }.buttonStyle(.plain) }
            }
            .modifier(On(on: !drop.contains(.help), m: HelpText(text: row.blocked ?? "")))
            .accessibilityLabel(row.spoken)
        }
        struct HelpText: ViewModifier {
            let text: String
            func body(content: Content) -> some View { content.help(text) }
        }
        struct RowFrame: ViewModifier {
            func body(content: Content) -> some View { content.frame(height: sz(XrayText.rowHeight)).contentShape(Rectangle()) }
        }

        var cells: some View {
            HStack(spacing: sz(6)) {
                if !drop.contains(.mark) { Image(systemName: row.mark).foregroundStyle(XrayInk.textSecondary) }
                if !drop.contains(.id) { XrayCol(text: row.id, widest: cols.id, trailing: true).foregroundStyle(XrayInk.textSecondary) }
                if !drop.contains(.link) {
                    Image(systemName: "link").font(Neon.font(XrayText.small)).foregroundStyle(XrayInk.textSecondary).opacity(0.6)
                        .opacity(row.blocked == nil ? 0 : 1).modifier(probe(row.blocked == nil ? "xrayNotBlocked" : "xrayBlocked"))
                }
                Text(verbatim: row.title).foregroundStyle(XrayInk.textPrimary).lineLimit(1).truncationMode(.tail)
                    .layoutPriority(1).modifier(probe("xrayTitle"))
                Spacer(minLength: sz(4))
                if !drop.contains(.label) {
                    XrayCol(text: row.label, widest: cols.label).foregroundStyle(XrayInk.textSecondary).modifier(probe("xrayStatus"))
                }
                if !drop.contains(.age) {
                    XrayCol(text: row.age, widest: cols.age, trailing: true).foregroundStyle(XrayInk.textSecondary).modifier(probe("xrayAge"))
                }
            }
            .font(Neon.font(XrayText.row))
            .modifier(On(on: !drop.contains(.frame), m: RowFrame()))
        }
    }

    /// Op 5: an answer applied to an open drawer (the main-thread part: parse in take*, publish, layout), the big answers
    /// on Tasks and on Prompts; the parse alone for the split.
    func testDrawerApply() throws {
        try rig(panes: 3) { m, win, v in
            for tab in [XrayTab.tasks, .prompts] {
                var p: XrayPanelModel?
                measure("xray.apply (\(tab.rawValue) shown; 60 tasks, 20 memory, 300 prompts)", v, before: { _ in
                    if let p = XrayPanels.shared.open[m.layout.focused] { p.close() }
                    XCTAssertTrue(win.toggleXray(on: tab))
                    p = XrayPanels.shared.open[m.layout.focused]
                }) { _ in p?.apply(tasks: Self.tasks, memory: Self.memory, chapters: Self.chapters) }
                XCTAssertTrue(p?.loaded == true && p?.tab == tab)
                // #2091: what the main thread does for a read's answer now: the parse ran off main (readBoth), the take here
                let parsed = [XrayPanelModel.parse(.tasks, Self.tasks), XrayPanelModel.parse(.memory, Self.memory),
                              XrayPanelModel.parse(.chapters, Self.chapters)]
                measure("xray.apply main thread only, pre-parsed (\(tab.rawValue) shown)", v, before: { _ in
                    if let p = XrayPanels.shared.open[m.layout.focused] { p.close() }
                    XCTAssertTrue(win.toggleXray(on: tab))
                    p = XrayPanels.shared.open[m.layout.focused]
                }) { _ in p?.apply(parsed) }
                XCTAssertTrue(p?.loaded == true && p?.tab == tab)
            }
            var parse = [Double]()
            for _ in 0..<Self.runs {
                parse.append(Self.ms {
                    _ = XrayTasks.parse(Self.tasks.1); _ = XrayMemory.parse(Self.memory.1); _ = XrayChapters.parse(Self.chapters.1)
                })
            }
            print(String(format: "PERF xray.apply parse only p50 %.2f p95 %.2f ms", Samples.pct(parse, 0.5), Samples.pct(parse, 0.95)))
            var one = [Double]()   // #2091: the parse the reads run off main (one JSON decode for the chapters' four reads)
            for _ in 0..<Self.runs {
                one.append(Self.ms {
                    _ = XrayPanelModel.parse(.tasks, Self.tasks); _ = XrayPanelModel.parse(.memory, Self.memory)
                    _ = XrayPanelModel.parse(.chapters, Self.chapters)
                })
            }
            print(String(format: "PERF xray.apply off-main parse (XrayPanelModel.parse) p50 %.2f p95 %.2f ms", Samples.pct(one, 0.5), Samples.pct(one, 0.95)))
        }
    }
}
