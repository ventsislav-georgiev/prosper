import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2066: the X-ray drawer's bottom pane: a height fraction (default 0.5, #2201) remembered per Mac, clamped on read, stored once
/// at a drag's end, folded to its strip near the strip, reset by a double-click; the X-ray content above keeps 120 pt; the
/// tab remembered; each tab's empty line. Offscreen only: drags go through the model's pure seam (no event is built or
/// posted); the store is the XCTest scratch defaults; views are hosted in never-shown windows. No dch runs.
@MainActor
final class XrayBottomPaneTests: XCTestCase {
    static let keys = ["xrayBottomFraction", "xrayBottomTab"]

    /// Runs `body` at UI scale 1.0 with the two keys cleared in the scratch defaults, put back after.
    func withClearedKeys(_ body: () throws -> Void) rethrows {
        XCTAssertFalse(Preferences.defaults === UserDefaults.standard, "a private defaults store")
        let saved = Self.keys.map { Preferences.defaults.object(forKey: $0) }
        let scale = ThemeRuntime.scale
        defer {
            for (k, v) in zip(Self.keys, saved) { Preferences.defaults.set(v, forKey: k) }
            ThemeRuntime.scale = scale
        }
        for k in Self.keys { Preferences.defaults.removeObject(forKey: k) }
        ThemeRuntime.scale = 1.0
        try body()
    }

    /// Red at TIP (no XrayBottomPane, no key). Mutant bottom-clamp-removed (the getter returns the raw number) fails the
    /// 5 and -3 lines: a stored value is outside data and reads clamped to 0...1; a non-number or non-finite one as unset.
    func testFractionDefaultsAndStoredValuesReadClampedNeverTrap() {
        withClearedKeys {
            XCTAssertEqual(XrayBottomPane().fraction, 0.5, "unset: the default (#2201: 50/50)")
            Preferences.defaults.set(5.0, forKey: "xrayBottomFraction")
            XCTAssertEqual(Preferences.xrayBottomFraction ?? -1, 1, accuracy: 0.0001, "over 1: clamped")
            XCTAssertLessThanOrEqual(XrayBottomPane().fraction, 1)
            Preferences.defaults.set(-3.0, forKey: "xrayBottomFraction")
            XCTAssertEqual(Preferences.xrayBottomFraction ?? -1, 0, accuracy: 0.0001, "negative: clamped (folded)")
            XCTAssertTrue(XrayBottomPane().collapsed)
            Preferences.defaults.set(0.25, forKey: "xrayBottomFraction")
            XCTAssertEqual(XrayBottomPane().fraction, 0.25, accuracy: 0.0001, "in range: as stored")
            let bad: [Any] = [Double.nan, Double.infinity, -Double.infinity, "0.5", true]
            for b in bad {
                Preferences.defaults.set(b, forKey: "xrayBottomFraction")
                XCTAssertTrue(Preferences.xrayBottomFraction == nil, "\(b) reads as unset")
                XCTAssertEqual(XrayBottomPane().fraction, 0.5, "\(b): the default")
            }
        }
    }

    /// Red at TIP. Mutant bottom-floor-dropped (height ignores `total - floor`) fails every line: whatever the fraction
    /// and the drawer's height, the X-ray content above keeps 120 pt (scaled); the pane is at least its strip where it fits.
    func testContentAboveKeepsItsFloorAtSmallDrawerHeights() {
        withClearedKeys {
            for scale: CGFloat in [0.7, 1.0, 1.3] {
                ThemeRuntime.scale = scale
                for (f, total): (CGFloat, CGFloat) in [(0.9, 200), (1, 1000), (0.4, 140), (0.6, 300), (0, 130)] {
                    let h = XrayBottomPane.height(f, in: total)
                    XCTAssertGreaterThanOrEqual(total - h, min(total, 120 * scale) - 0.001, "content floor: \(f) of \(total) at \(scale)")
                    XCTAssertGreaterThanOrEqual(h, 0)
                }
                XCTAssertEqual(XrayBottomPane.height(0.4, in: 1000), 400, accuracy: 0.001, "a tall drawer: the fraction")
                XCTAssertEqual(XrayBottomPane.height(0, in: 1000), 32 * scale, accuracy: 0.001, "folded: the strip")
            }
        }
    }

    /// Red at TIP. A drag previews (the content's `settled` stays) and stores once, at its end; a double-click resets to
    /// the default and removes the key.
    func testDragStoresOnceAtItsEndAndDoubleClickResets() {
        withClearedKeys {
            let b = XrayBottomPane()
            for i in 1...10 {
                b.dragged(by: CGFloat(-10 * i), in: 1000)   // up 10 pt a tick: taller
                XCTAssertTrue(Preferences.defaults.object(forKey: "xrayBottomFraction") == nil, "nothing stored mid-drag (tick \(i))")
                XCTAssertEqual(b.settled, 0.5, accuracy: 0.0001, "the content's room stays put mid-drag (tick \(i))")
                XCTAssertTrue(b.dragging)
            }
            XCTAssertEqual(b.fraction, 0.6, accuracy: 0.0001, "the preview: 500 + 100 of 1000")
            b.ended()
            XCTAssertFalse(b.dragging)
            XCTAssertEqual(b.settled, 0.6, accuracy: 0.0001, "settled at the end")
            XCTAssertEqual(Preferences.xrayBottomFraction ?? 0, 0.6, accuracy: 0.0001, "stored at the end")
            XCTAssertEqual(XrayBottomPane().fraction, 0.6, accuracy: 0.0001, "read back by a new pane")
            b.dragged(by: -10_000, in: 1000)
            b.ended()
            XCTAssertEqual(XrayBottomPane.height(b.fraction, in: 1000), 880, accuracy: 0.001, "dragged past the top: the floor stops it")
            b.reset()
            XCTAssertEqual(b.fraction, 0.5)
            XCTAssertTrue(Preferences.defaults.object(forKey: "xrayBottomFraction") == nil, "reset removes the key")
        }
    }

    /// Red at TIP. Mutant bottom-no-collapse (the snap to 0 dropped) fails the folded lines: a drag that ends within the
    /// snap of the strip folds the pane to its strip, stored; a header count group's show unfolds it to the default.
    func testDraggingDownToTheStripFoldsAndShowUnfolds() {
        withClearedKeys {
            let b = XrayBottomPane()
            b.dragged(by: 400, in: 1000)   // 500 to 100: above the snap, not folded
            XCTAssertFalse(b.collapsed, "control: 100 pt stays a pane")
            b.dragged(by: 458, in: 1000)   // 500 to 42: within the strip's 32 + the 24 pt snap
            b.ended()
            XCTAssertTrue(b.collapsed, "folded to its strip")
            XCTAssertEqual(XrayBottomPane.height(b.fraction, in: 1000), 32, accuracy: 0.001, "drawn as the strip")
            XCTAssertEqual(Preferences.xrayBottomFraction ?? -1, 0, accuracy: 0.0001, "the fold is stored")
            XCTAssertTrue(XrayBottomPane().collapsed, "a new drawer opens folded")
            b.show(.shells)
            XCTAssertFalse(b.collapsed, "a count group unfolds it")
            XCTAssertEqual(b.fraction, 0.5, accuracy: 0.0001)
            XCTAssertEqual(b.tab, .shells)
        }
    }

    /// Red at TIP. Mutant bottom-tab-not-stored (the didSet's write dropped) fails the read-back line: the tab is stored
    /// once chosen and read back by a new drawer; unset or unknown reads PRs (#2145).
    func testSelectedTabIsRememberedPerMac() {
        withClearedKeys {
            XCTAssertEqual(XrayBottomPane().tab, .prs, "default (#2145: PRs, the first tab)")
            let b = XrayBottomPane()
            b.tab = .shells
            XCTAssertEqual(Preferences.defaults.string(forKey: "xrayBottomTab"), "Shells")
            XCTAssertEqual(XrayBottomPane().tab, .shells, "read back on a new drawer")
            Preferences.defaults.set("Nope", forKey: "xrayBottomTab")
            XCTAssertEqual(XrayBottomPane().tab, .prs, "unknown: PRs (#2145)")
        }
    }

    /// Red at TIP (no bottom pane). Each tab's body draws its one empty line (the drawn view, read through AX in a
    /// never-shown window); folded, no body.
    func testEachTabShowsItsEmptyLine() throws {
        _ = ThemeStore.shared   // #1510: warm before the scale is pinned
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        try withClearedKeys {
            // #2146: no store: each list says it does not know
            let lines: [(XrayBottomTab, String)] = [(.agents, XrayBottomAgents.unknown), (.shells, XrayBottomShells.unknown),
                                                     (.prs, XrayBottomPRs.unknown)]
            let b = XrayBottomPane.shared
            let saved = b.tab
            defer { b.tab = saved; b.reset() }
            b.reset()
            for (tab, line) in lines {
                b.tab = tab
                let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, total: 600), CGSize(width: 480, height: 600))
                defer { win.contentView = nil; win.close() }
                let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads(line) } }
                XCTAssertTrue(tree.contains { $0.reads(line) }, "\(tab): \(line) in \(tree.map(\.names))")
                XCTAssertEqual(lines.filter { l in tree.contains { $0.reads(l.1) } }.count, 1, "\(tab): only its own line")
                XCTAssertTrue(tree.contains { $0.reads(tab.spoken) && $0.selected }, "\(tab): its strip button reads selected")
                XCTAssertFalse(win.isVisible, "never shown")
            }
            b.dragged(by: 1000, in: 600)
            b.ended()
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, total: 600), CGSize(width: 480, height: 600))
            defer { win.contentView = nil; win.close() }
            let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads("Agents") } }
            XCTAssertFalse(tree.contains { n in lines.contains { n.reads($0.1) } }, "folded: the strip only")
        }
    }

    // MARK: - #2146: the lists

    static let dir = "/Users/example/.dch"
    static let now: TimeInterval = 10_000

    /// "api" with 2 running subagents, 1 background one owning a shell, 1 done; 2 shells; 2 open PRs and 3 merged.
    static func session(alias: String = "", activity: TimeInterval = 0) -> AgentSession {
        var s = AgentSession(key: AgentSessionKey(dir: dir, name: "api"), alias: alias, activity: activity, state: .working, agents: 3)
        s.subagents = [DchSubagent(state: "running", id: "a1", type: "worker-opus-medium", description: "Fix the parser", started: 9_000),
                       DchSubagent(state: "done", id: "a0", type: "Explore", description: "Look around", started: 8_000),
                       DchSubagent(state: "background", id: "a2", type: "worker-sonnet", description: "Watch CI", started: 9_500),
                       DchSubagent(state: "running", id: "a3", type: "", description: "", started: nil)]
        s.shells = [DchShell(id: "b1", pid: 41, started: 9_880, command: "npm test", agent: .some("a2"), description: "Run tests", background: true),
                    DchShell(id: "b2", pid: 42, started: 6_400, command: "tail -f log")]
        let pr = { (n: Int) in DchSessionMeta.PR(url: "https://github.com/acme/repo/pull/\(n)", repo: "acme/repo", num: n, title: "PR \(n)") }
        s.meta = DchSessionMeta(openPRs: [pr(12), pr(7)], merged: 3)
        return s
    }

    /// Red at TIP (placeholders, no lines). Mutant agents-all-states (`live` filter dropped) and agents-order (the sort
    /// flipped) fail here: the live ones oldest started first, as the Claude Code HUD (#2418; an unknown start last), background labelled with its shells, the
    /// finished as a count, and as many lines as the header's robot count reads (AgentSidebar.row's agents).
    func testAgentsListsLiveSubagentsOldestStartedFirst() {
        let s = Self.session()
        let a = XrayBottomAgents(s, now: Self.now)
        XCTAssertEqual(a.lines?.map(\.title), ["worker-opus-medium", "worker-sonnet", "agent"])
        XCTAssertEqual(a.lines?.map(\.label), [nil, "background · 1 running shell", nil])
        XCTAssertEqual(a.lines?.map(\.age), ["16m", "8m", nil])
        XCTAssertEqual(a.lines?.first?.detail, "Fix the parser")
        XCTAssertEqual(a.finished, 1)
        let header = AgentSidebar.row(s, details: .all, now: Self.now).agents
        XCTAssertEqual(a.lines?.count, header, "the header's robot count")
        XCTAssertEqual(Set(a.lines?.map(\.id) ?? []).count, 3, "unique row ids")
        var none = s
        none.subagents = []
        XCTAssertEqual(XrayBottomAgents(none, now: Self.now).lines, [])
        none.subagents = nil
        XCTAssertTrue(XrayBottomAgents(none, now: Self.now).lines == nil, "unknown")
        XCTAssertTrue(XrayBottomAgents(nil, now: Self.now).lines == nil, "no session: unknown")
    }

    /// #2418: ties keep dch's order, and several unknown starts keep it too, after every known start. Mutants agents-order
    /// and agents-unknown-first fail here.
    func testAgentsTieAndUnknownStartKeepDchOrder() {
        var s = Self.session()
        s.subagents = [DchSubagent(state: "running", id: "u1", type: "u1", started: nil),
                       DchSubagent(state: "running", id: "t1", type: "t1", started: 500),
                       DchSubagent(state: "running", id: "u2", type: "u2", started: nil),
                       DchSubagent(state: "running", id: "t2", type: "t2", started: 500),
                       DchSubagent(state: "running", id: "e", type: "e", started: 100)]
        XCTAssertEqual(XrayBottomAgents(s, now: Self.now).lines?.map(\.title), ["e", "t1", "t2", "u1", "u2"])
    }

    /// Red at TIP. The shells in dch's order with their age and background label; none: []; no session: unknown.
    func testShellsListsTheSessionsShells() {
        let sh = XrayBottomShells(Self.session(), now: Self.now)
        XCTAssertEqual(sh.lines?.map(\.title), ["npm test", "tail -f log"])
        XCTAssertEqual(sh.lines?.map(\.label), ["background", nil])
        XCTAssertEqual(sh.lines?.map(\.age), ["2m", "1h"])
        XCTAssertEqual(sh.lines?.first?.detail, "Run tests")
        var none = Self.session()
        none.shells = []
        XCTAssertEqual(XrayBottomShells(none, now: Self.now).lines, [])
        XCTAssertTrue(XrayBottomShells(nil, now: Self.now).lines == nil)
    }

    /// Red at TIP. Mutant prs-merged-dropped (merged read as 0) fails: the open PRs as repo#N in the meta's order (#2265: no
    /// constant "open" label, the list holds open PRs only),
    /// then the merged count; no PRs: []; merged only: the "No open pull requests" line. #2200: a prs object with open []
    /// is the known empty list (was: meta nil, now unknown).
    func testPRsListOpenThenMerged() {
        let p = XrayBottomPRs(Self.session())
        XCTAssertEqual(p.lines?.map(\.title), ["repo#12", "repo#7"])
        XCTAssertEqual(p.lines?.map(\.label), [nil, nil])
        XCTAssertEqual(p.merged, 3)
        var none = Self.session()
        none.meta = DchSessionMeta(openPRs: [])
        XCTAssertEqual(XrayBottomPRs(none).lines, [])
        XCTAssertEqual(XrayBottomPRs(none).merged, 0)
        XCTAssertTrue(XrayBottomPRs(nil).lines == nil)
    }

    /// #2200 (operator: perf-1 with 10 open PRs read "No pull requests" while the kit's dch-bridge was off). Red at TIP on
    /// every unknown line (meta nil and a meta without `prs` gave [] and "No pull requests"). Mutants 2200-meta-nil-empty,
    /// 2200-no-prs-known and 2200-parse-always-known fail here; a `prs` object with open [] stays the known empty list.
    func testPRsWithoutAPRsObjectAreUnknownNeverNone() throws {
        var s = Self.session()
        s.meta = nil
        XCTAssertTrue(XrayBottomPRs(s).lines == nil, "no meta: unknown")
        XCTAssertEqual(XrayBottomPRs(s).unknownText, XrayBottomPRs.unreported)
        for json in [#"{}"#, #"{"tasks":[]}"#, #"{"prs":[]}"#, #"{"prs":null}"#] {
            let m = try XCTUnwrap(DchSessionMeta(json: try JSONSerialization.jsonObject(with: Data(json.utf8))), json)
            XCTAssertFalse(m.hasPRs, "\(json): no prs object")
            s.meta = m
            XCTAssertTrue(XrayBottomPRs(s).lines == nil, "\(json): unknown")
            XCTAssertEqual(XrayBottomPRs(s).unknownText, XrayBottomPRs.unreported, json)
        }
        for json in [#"{"prs":{"open":[]}}"#, #"{"prs":{}}"#, #"{"prs":{"open":[],"merged":0,"open_total":0}}"#] {
            let m = try XCTUnwrap(DchSessionMeta(json: try JSONSerialization.jsonObject(with: Data(json.utf8))), json)
            XCTAssertTrue(m.hasPRs, "\(json): a prs object")
            s.meta = m
            XCTAssertEqual(XrayBottomPRs(s).lines, [], "\(json): the known empty list")
        }
        XCTAssertEqual(XrayBottomPRs(nil).unknownText, XrayBottomPRs.unknown, "no session: not known here")
        XCTAssertFalse(XrayBottomPRs.unreported.hasPrefix("No"), "never a No … line while unknown")
        // the PR count icon: no open count at all (no 0) for an unknown list
        s.meta = nil
        XCTAssertFalse(XrayBottomPRs(s) == XrayBottomPRs(nil), "the unknown line is part of the body's equality")
        XCTAssertEqual(AgentSidebar.row(s, details: .all, now: Self.now).prCount, 0)
        XCTAssertFalse(AgentSidebar.row(s, details: .all, now: Self.now).countWords.contains { $0.contains("open pull request") })
    }

    /// #2200: drawn from the store: a live session with no meta reads the unreported line, never "No pull requests"; a
    /// prs object with open [] reads "No pull requests". Through AX in a never-shown window.
    func testPRsUnknownAndEmptyLinesDrawFromTheStore() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        let t = XrayTarget(name: "api", dir: Self.dir)
        for (meta, want, not) in [(nil, XrayBottomPRs.unreported, XrayBottomPRs.empty),
                                  (DchSessionMeta(openPRs: [], hasPRs: false), XrayBottomPRs.unreported, XrayBottomPRs.empty),
                                  (DchSessionMeta(openPRs: []), XrayBottomPRs.empty, XrayBottomPRs.unreported)] {
            var s = Self.session()
            s.meta = meta
            store.sessions = [s]
            let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: t, tab: .prs), CGSize(width: 480, height: 240))
            defer { win.contentView = nil; win.close() }
            let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads(want) } }
            XCTAssertTrue(tree.contains { $0.reads(want) }, "\(want) in \(tree.map(\.names))")
            XCTAssertFalse(tree.contains { $0.reads(not) }, "never \(not)")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// Red at TIP. Each body drawn from the store for the target: its rows (the background label, the merged line), its
    /// empty line, and a remote target's unknown line; read through AX in a never-shown window. PROSPER_RENDER_DIR set:
    /// each full body is also written there as a PNG at scale 1 (for a person; nothing is compared).
    func testEachListDrawsFromTheStore() throws {
        _ = ThemeStore.shared   // #1510
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        try withClearedKeys {
            let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
            store.sessions = [Self.session()]
            let t = XrayTarget(name: "api", dir: Self.dir)
            let full: [(XrayBottomTab, [String])] = [(.agents, ["worker-sonnet", "background · 1 running shell", "1 finished"]),
                                                     (.shells, ["npm test", "tail -f log", "background"]),
                                                     (.prs, ["repo#12", "3 merged pull requests"])]
            for (tab, texts) in full {
                let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: t, tab: tab), CGSize(width: 480, height: 240))
                defer { win.contentView = nil; win.close() }
                let tree = AXTreeSupport.poll(host) { n in texts.allSatisfy { x in n.contains { $0.names.contains { $0.contains(x) } } } }
                for x in texts { XCTAssertTrue(tree.contains { $0.names.contains { $0.contains(x) } }, "\(tab): \(x) in \(tree.map(\.names))") }
                if tab == .prs {   // #2265: no "open" label on a PR row
                    XCTAssertFalse(tree.contains { $0.names.contains { $0.range(of: #"\bopen\b"#, options: .regularExpression) != nil } },
                                   "\(tree.map(\.names))")
                }
                XCTAssertFalse(win.isVisible, "never shown")
                if let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] {
                    // the whole bottom pane (strip, divider, body on its surface) at this tab, as the drawer draws it
                    let b = XrayBottomPane.shared, saved = b.tab
                    defer { b.tab = saved; b.reset() }
                    b.reset()
                    b.tab = tab
                    let pane = XrayBottomView(bottom: b, target: t, store: store, total: 600)
                    let (w2, h2) = AXTreeSupport.hosted(pane, CGSize(width: 480, height: XrayBottomPane.height(b.fraction, in: 600)))
                    defer { w2.contentView = nil; w2.close() }
                    for _ in 0..<3 { h2.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
                    let rep = try XCTUnwrap(h2.bitmapImageRepForCachingDisplay(in: h2.bounds))
                    h2.cacheDisplay(in: h2.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("bottom-\(tab.rawValue).png"))
                }
            }
            var empty = Self.session()
            (empty.subagents, empty.shells, empty.meta) = ([], [], DchSessionMeta(openPRs: []))   // #2200: a known empty prs
            store.sessions = [empty]
            for (tab, line) in [(XrayBottomTab.agents, XrayBottomAgents.empty), (.shells, XrayBottomShells.empty), (.prs, XrayBottomPRs.empty)] {
                for target in [t, XrayTarget(name: "host:api", dir: nil)] {
                    let want = target.dir == nil ? [XrayBottomTab.agents: XrayBottomAgents.unknown, .shells: XrayBottomShells.unknown, .prs: XrayBottomPRs.unknown][tab] ?? "" : line
                    let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: target, tab: tab), CGSize(width: 480, height: 240))
                    defer { win.contentView = nil; win.close() }
                    let tree = AXTreeSupport.poll(host) { $0.contains { $0.reads(want) } }
                    XCTAssertTrue(tree.contains { $0.reads(want) }, "\(tab) \(target.name): \(want) in \(tree.map(\.names))")
                }
            }
        }
    }

    // MARK: - #2204: a PR row opens its pull request

    /// Every AX object under `host` whose label is `label` (KVC: a SwiftUI button's label can be an attributed string).
    func objects(_ host: NSView, label: String) -> [NSObject] {
        var out: [NSObject] = []
        func walk(_ e: Any, depth: Int) {
            guard depth < 60, let o = e as? NSObject else { return }
            if o.responds(to: Selector(("accessibilityLabel"))) {
                let v = o.value(forKey: "accessibilityLabel")
                if ((v as? String) ?? (v as? NSAttributedString)?.string) == label { out.append(o) }
            }
            for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { walk(k, depth: depth + 1) }
        }
        walk(host, depth: 0)
        return out
    }

    /// AX press (no event is built or posted): the hosted, never-shown view's own tree.
    func press(_ o: NSObject) -> Bool {
        let sel = NSSelectorFromString("accessibilityPerformPress")
        guard o.responds(to: sel) else { return false }
        if let p = o as? NSAccessibilityProtocol { return p.accessibilityPerformPress() }
        _ = o.perform(sel)
        return true
    }

    /// #2204 (operator: "clicking on a pr here does not open it in browser?"). Red at TIP (rows had no action). A row with
    /// an allowlisted pullURL is a button "Open repo#12 in the browser" whose help is the PR's title; a press calls the
    /// panel's openURL seam (a recorder; nothing opens) once with that URL. A non-github URL stays plain text (no button,
    /// nothing opened). Mutants 2204-no-url, 2204-any-url and 2204-no-a11y-label fail here.
    func testPRRowPressOpensItsPullURLThroughThePanelSeam() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        try withClearedKeys {
            let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
            var s = Self.session()
            s.meta = DchSessionMeta(openPRs: [
                DchSessionMeta.PR(url: "https://github.com/acme/repo/pull/12", repo: "acme/repo", num: 12, title: "Fix the parser"),
                DchSessionMeta.PR(url: "https://github.com.evil.example/acme/repo/pull/7", repo: "acme/repo", num: 7, title: "PR 7"),
            ], merged: 0)
            XCTAssertEqual(XrayBottomPRs(s).lines?.map(\.url?.absoluteString), ["https://github.com/acme/repo/pull/12", nil],
                           "only the allowlisted pullURL")
            store.sessions = [s]
            let t = XrayTarget(name: "api", dir: Self.dir)
            let panel = XrayPanelModel(target: t, tab: .tasks)
            defer { panel.stop() }
            var opened: [URL] = []
            panel.openURL = { opened.append($0) }
            let b = XrayBottomPane.shared, saved = b.tab
            defer { b.tab = saved; b.reset() }
            b.reset()
            b.tab = .prs
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, panel: panel, target: t, store: store, total: 600),
                                                   CGSize(width: 480, height: 600))
            defer { win.contentView = nil; win.close() }
            let open12 = "Open repo#12 in the browser"
            let tree = AXTreeSupport.poll(host) { n in n.contains { $0.reads(open12) } && n.contains { $0.names.contains { $0.contains("repo#7") } } }
            let button = try XCTUnwrap(tree.first { $0.reads(open12) }, "\(tree.map(\.names))")
            XCTAssertEqual(button.help, "Fix the parser", "the help is the PR's title")
            XCTAssertFalse(tree.contains { $0.names.contains { $0.hasPrefix("Open repo#7") } }, "a non-github url: no button")
            XCTAssertTrue(opened.isEmpty, "nothing opens before a press")
            let pressable = objects(host, label: open12).filter { $0.responds(to: NSSelectorFromString("accessibilityPerformPress")) }
            XCTAssertEqual(pressable.count, 1, "one pressable element for the row")
            if let o = pressable.first { XCTAssertTrue(press(o), "pressed") }
            for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/acme/repo/pull/12"], "through the panel's seam, once")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }

    /// #2204: with no opener (no panel: XrayBottomSession alone) a PR row stays the read-only line: no button, no seam.
    /// Mutant 2204-open-without-panel (the row ignores a missing opener) fails here.
    func testPRRowWithoutAnOpenerIsPlainText() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        store.sessions = [Self.session()]
        let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: XrayTarget(name: "api", dir: Self.dir), tab: .prs),
                                               CGSize(width: 480, height: 240))
        defer { win.contentView = nil; win.close() }
        let tree = AXTreeSupport.poll(host) { $0.contains { $0.names.contains { $0.contains("repo#12") } } }
        XCTAssertTrue(tree.contains { $0.names.contains { $0.contains("repo#12") } }, "drawn: \(tree.map(\.names))")
        XCTAssertFalse(tree.contains { $0.names.contains { $0.hasPrefix("Open repo#") } }, "no button without an opener")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// Red at TIP (no store input). Mutant agents-eq-false (the Equatable == always false) fails: a store publish that
    /// changes only the session's alias and activity, or another session, evaluates no list body; a subagent change does.
    func testListBodyRunsOnlyWhenItsLinesChange() throws {
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        store.sessions = [Self.session()]
        var bodies: [String] = []
        XrayBottomLists.bodyProbe = { bodies.append($0) }
        defer { XrayBottomLists.bodyProbe = nil }
        let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: XrayTarget(name: "api", dir: Self.dir), tab: .agents),
                                               CGSize(width: 480, height: 240))
        defer { win.contentView = nil; win.close() }
        func settle() { for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() } }
        settle()
        XCTAssertGreaterThan(bodies.count, 0, "drawn")
        let first = bodies.count
        // the ages are minutes: these publishes land within the same minute of every start
        store.sessions = [Self.session(alias: "renamed", activity: 5)]
        settle()
        store.sessions = [Self.session(alias: "renamed", activity: 6),
                          AgentSession(key: AgentSessionKey(dir: Self.dir, name: "web"), alias: "", activity: 1, state: .idle, agents: 0)]
        settle()
        XCTAssertEqual(bodies.count, first, "unrelated changes: no list body")
        var more = Self.session(alias: "renamed", activity: 6)
        more.subagents = (more.subagents ?? []) + [DchSubagent(state: "running", id: "a4", type: "Plan", started: 1)]
        store.sessions = [more]
        settle()
        XCTAssertGreaterThan(bodies.count, first, "a new subagent redraws the list")
        XCTAssertTrue(bodies.allSatisfy { $0 == "agents" })
    }

    /// QA R2066a n1, red at fd8165c5 (the 5 pt handle centred on the 1 pt line stuck 2 pt out of the clipped view): the
    /// divider handle's AX frame lies inside the bottom pane's bounds, so .clipped() takes none of its hit area.
    @MainActor
    func testDividerHandleLiesInsideThePaneClip() throws {
        _ = ThemeStore.shared   // #1510
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        try withClearedKeys {
            let b = XrayBottomPane.shared
            b.reset()
            defer { b.reset() }
            let h = XrayBottomPane.height(b.fraction, in: 600)
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, total: 600), CGSize(width: 480, height: h))
            defer { win.contentView = nil; win.close() }
            let tree = AXTreeSupport.poll(host) { $0.contains { $0.label == "X-ray bottom pane height" } }
            let handle = try XCTUnwrap(tree.first { $0.label == "X-ray bottom pane height" }, "\(tree.map(\.names))")
            let bounds = win.convertToScreen(host.convert(host.bounds, to: nil))
            XCTAssertGreaterThan(handle.frame.height, 0)
            XCTAssertTrue(bounds.insetBy(dx: -0.5, dy: -0.5).contains(handle.frame), "\(handle.frame) inside \(bounds)")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }
}
