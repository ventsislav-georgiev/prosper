import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2205 (operator 2026-11-30: "is it expected the drawer panes to still not show the prosper hand tracing loading
/// animation center of the pane while they load?"): every drawer pane with no rows that is still reading draws ONE
/// ProsperTraceLoader centred in the pane, read as "Reading…", and none once its rows or final line came. Hosted in
/// never-shown windows; the loader views are counted in the hosting view's subview tree. Fakes only, no dch, no event.
@MainActor
final class XrayDrawerLoaderTests: XCTestCase {
    /// #2225: a hidden subtree is skipped. A lazy SwiftUI stack (NeonScroll's LazyVStack) keeps a swapped-out
    /// representable's AppKitPlatformViewHost under the document view, hidden with alpha 0: not drawn, and the loader
    /// in it runs no animation (restart() stops on a hidden ancestor). Counting it read as a loader next to the answer.
    static func loaders(in v: NSView) -> [ProsperTraceLoaderView] {
        guard !v.isHidden else { return [] }
        return (v as? ProsperTraceLoaderView).map { [$0] } ?? v.subviews.flatMap { loaders(in: $0) }
    }

    /// Lays `host` out until it holds `want` loaders (5 s ceiling, one run-loop pump per pass), then returns them.
    static func loaders(_ host: NSView, want: Int) -> [ProsperTraceLoaderView] {
        var found: [ProsperTraceLoaderView] = []
        let deadline = Date().addingTimeInterval(5)
        repeat {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            found = loaders(in: host)
        } while found.count != want && Date() < deadline
        return found
    }

    /// The loader is centred across `area` (host coordinates): its middle on the area's middle in x, and in y within a
    /// sixth of the area's height (the caption under it moves the pair's middle by a few points). Never top-left.
    static func assertCentred(_ l: ProsperTraceLoaderView?, in area: CGRect, of host: NSView, _ what: String) {
        guard let l else { return XCTFail("\(what): no loader") }
        let f = l.convert(l.bounds, to: host)
        XCTAssertGreaterThan(f.width, 0, "\(what): laid out")
        XCTAssertLessThanOrEqual(abs(f.midX - area.midX), 1.5, "\(what): centred in x: \(f) in \(area)")
        XCTAssertLessThanOrEqual(abs(f.midY - area.midY), area.height / 6, "\(what): centred in y: \(f) in \(area)")
    }

    static func readsReading(_ host: NSView) -> Bool {
        AXTreeSupport.poll(host) { $0.contains { $0.names.contains(XrayPanelModel.reading) } }.contains { $0.names.contains(XrayPanelModel.reading) }
    }

    /// The bottom Agents, Shells and PRs before the island's first listing: one loader centred in the pane, spoken
    /// "Reading…"; none after the listing. Red at TIP (XrayLoadingLine top-left, no loader); mutants 2205-session-line,
    /// 2205-pane-no-a11y and 2205-pane-topleading fail here.
    func testBottomSessionListsDrawOneCentredLoaderUntilTheFirstListing() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        let t = XrayTarget(name: "api", dir: XrayBottomPaneTests.dir)
        let size = CGSize(width: 480, height: 120)   // near the bottom pane's smallest
        for tab in [XrayBottomTab.prs, .agents, .shells] {
            let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: t, tab: tab), size)
            defer { win.contentView = nil; win.close() }
            XCTAssertFalse(store.listed)
            let l = Self.loaders(host, want: 1)
            XCTAssertEqual(l.count, 1, "\(tab): one loader while reading")
            Self.assertCentred(l.first, in: host.bounds, of: host, "\(tab)")
            XCTAssertTrue(Self.readsReading(host), "\(tab): spoken Reading…")
            XCTAssertFalse(win.isVisible, "never shown")
        }
        var empty = XrayBottomPaneTests.session()
        (empty.subagents, empty.shells, empty.meta) = ([], [], DchSessionMeta(openPRs: []))
        store.sessions = [empty]
        for tab in [XrayBottomTab.prs, .agents, .shells] {
            let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: t, tab: tab), size)
            defer { win.contentView = nil; win.close() }
            XCTAssertEqual(Self.loaders(host, want: 0).count, 0, "\(tab): the listing came: no loader")
        }
    }

    /// The same pane going from reading to listed in place: the loader leaves the tree (its animation stops with it).
    func testBottomSessionLoaderLeavesTheTreeAtTheListing() {
        _ = ThemeStore.shared
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: XrayTarget(name: "api", dir: XrayBottomPaneTests.dir), tab: .prs),
                                               CGSize(width: 480, height: 240))
        defer { win.contentView = nil; win.close() }
        XCTAssertEqual(Self.loaders(host, want: 1).count, 1)
        store.sessions = [XrayBottomPaneTests.session()]
        XCTAssertEqual(Self.loaders(host, want: 0).count, 0, "rows came: the loader is gone")
    }

    /// The bottom Questions (XrayPanelView only:) while the panel reads: one centred loader; its "No …" after the answer.
    /// Red at TIP; mutant 2205-only-line fails here.
    func testBottomQuestionsDrawOneLoaderUntilTheAnswer() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        defer { p.stop() }
        let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p, only: .questions), CGSize(width: 480, height: 120))
        defer { win.contentView = nil; win.close() }
        XCTAssertTrue(p.loading(.questions))
        let l = Self.loaders(host, want: 1)
        XCTAssertEqual(l.count, 1, "one loader while reading")
        Self.assertCentred(l.first, in: host.bounds, of: host, "questions")
        XCTAssertTrue(Self.readsReading(host))
        p.takeQuestions((0, XrayPanelTasksTests.ndjson([XrayQuestionsTabTests.header, #"{"done":true,"count":0,"dropped":0}"#])))
        p.answeredAll()
        XCTAssertFalse(p.loading(.questions), "control: answered")
        XCTAssertEqual(Self.loaders(host, want: 0).count, 0, "answered: no loader")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// The top tabs: before the open's reads (not loaded) and, once loaded, the shown tab still reading: one loader
    /// centred below the header, never two; none after its answer. Red at TIP; mutants 2205-content-line (first half)
    /// and 2205-empty-line (second half) fail here.
    func testTopDrawerDrawsOneLoaderWhileTheShownTabReads() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        p.now = { XrayPanelTasksTests.now }
        defer { p.stop() }
        let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p), CGSize(width: 440, height: 600))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(p.loaded)
        let first = Self.loaders(host, want: 1)
        XCTAssertEqual(first.count, 1, "not loaded: one loader")
        // centred in x across the drawer; in y below the header row, so only "not at the top" is checked
        if let l = first.first {
            let f = l.convert(l.bounds, to: host)
            XCTAssertLessThanOrEqual(abs(f.midX - host.bounds.midX), 1.5, "centred in x: \(f)")
            XCTAssertGreaterThan(min(f.minY, host.bounds.height - f.maxY), host.bounds.height / 4, "away from both edges: \(f)")
        }
        XCTAssertTrue(Self.readsReading(host))
        p.takeMemory((0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)))
        p.answeredAll()
        XCTAssertTrue(p.loaded && p.loading(.tasks) && p.tab == .tasks, "control: loaded, the shown Tasks still reading")
        XCTAssertEqual(Self.loaders(host, want: 1).count, 1, "loaded, Tasks reading: one loader")
        p.select(.memory)
        XCTAssertEqual(Self.loaders(host, want: 0).count, 0, "Memory has rows: no loader")
        p.select(.tasks)
        XCTAssertEqual(Self.loaders(host, want: 1).count, 1, "back on Tasks: one loader, never two")
        p.take((0, XrayPanelTasksTests.ndjson([XrayPanelTasksTests.header, #"{"done":true,"count":0,"dropped":0}"#])))
        XCTAssertEqual(Self.loaders(host, want: 0).count, 0, "Tasks answered: no loader")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// The ref card's body before its --ref read answered: one loader centred where the list goes, spoken "Reading…";
    /// none once the context came. Red at TIP (a faint "Reading…" line); mutant 2205-ref-line fails here.
    func testRefCardBodyDrawsOneLoaderUntilItsContext() throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = XrayPanelModel(target: XrayRefRunTests.local, tab: .refs)
        p.home = "/Users/example"
        defer { p.stop() }
        let r = try XCTUnwrap(XrayRefs.parse(XrayRefsParseTests.object(refs: XrayRefPopoverTests.refs)))
        let e = try XCTUnwrap(r.entries.first { $0.text == "#12" })
        let v = XrayRefPopover(panel: p, entry: e, complete: true)
            .environment(\.agentPaneID, UUID()).coordinateSpace(.named(agentPaneAreaSpace))
        let (win, host) = AXTreeSupport.hosted(v, XrayRefPopover.size)
        defer { win.contentView = nil; win.close() }
        XCTAssertTrue(p.refContext == nil && p.refNote == nil)
        let l = Self.loaders(host, want: 1)
        XCTAssertEqual(l.count, 1, "reading: one loader")
        if let f = l.first.map({ $0.convert($0.bounds, to: host) }) {
            XCTAssertLessThanOrEqual(abs(f.midX - host.bounds.midX), 1.5, "centred in x: \(f)")
        }
        XCTAssertTrue(Self.readsReading(host))
        p.refContext = XrayRefTurnTests.context([XrayRefTurnTests.mention(turn: 1, offset: 10)])
        XCTAssertEqual(Self.loaders(host, want: 0).count, 0, "the context came: no loader")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2211 (QA v960 INFO 2): two kept tabs both reading, the second shown: the shown one draws the loader and the hidden
    /// kept one (opacity 0 does not stop a CA animation) its plain line: exactly ONE loader, in both orders. Path to a
    /// hidden reading kept tab: init puts the opened tab in visitedTabs (XrayPanel.swift:505), finishOpen keeps it
    /// (:640), select adds the shown one (:410); keptTabs (:1118) lists both; Tasks and Memory are sourced, so answeredAll
    /// leaves both loading. Red with `if lines == [reading]` (no `on &&`): two loaders; mutant 2205-empty-hidden.
    func testTwoKeptTabsBothReadingDrawOneLoader() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let p = XrayPanelModel(target: XrayChaptersTests.local, tab: .tasks)
        defer { p.stop() }
        let (win, host) = AXTreeSupport.hosted(XrayPanelView(panel: p), CGSize(width: 440, height: 600))
        defer { win.contentView = nil; win.close() }
        p.answeredAll()
        XCTAssertTrue(p.loaded && p.loading(.tasks) && p.loading(.memory), "control: loaded, Tasks and Memory both reading")
        XCTAssertEqual(Self.loaders(host, want: 1).count, 1, "Tasks shown: one loader")
        p.select(.memory)
        XCTAssertTrue(p.keptTabs.contains(.tasks) && p.keptTabs.contains(.memory) && p.tab == .memory, "control: both kept, Memory shown")
        XCTAssertEqual(Self.loaders(host, want: 1).count, 1, "Memory shown, Tasks kept hidden: one loader, never two")
        p.select(.tasks)
        XCTAssertEqual(Self.loaders(host, want: 1).count, 1, "back on Tasks: one loader")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2211 (operator #2205 ruling): an extension ref card's body while its handler call runs: one loader centred where
    /// the rows go, spoken "Reading…"; none once the answer came, which shows the card's title. Red at TIP (a faint
    /// "Reading…" line in the scroll view, no loader); mutant 2211-ext-line fails here.
    func testExtensionCardDrawsOneLoaderWhileItReads() async throws {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let lane = XrayExtensionCardTests.Lane()
        lane.hold = true
        let calls = XrayExtensionCalls()
        calls.call = { await lane.call($0, $1, $2) }
        calls.version = { 1 }
        calls.sleep = { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) }   // the race cancels it
        let card = XrayExtensionCard(try XrayExtensionCardTests.match(try XrayExtensionCardTests.rule("ACME-{n}"), "ACME-1"),
                                     calls: calls, dir: nil, session: "api")
        let p = XrayPanelModel(target: XrayRefRunTests.local, tab: .refs)
        defer { p.stop() }
        let r = try XCTUnwrap(XrayRefs.parse(XrayRefsParseTests.object(refs: XrayRefPopoverTests.refs)))
        let e = try XCTUnwrap(r.entries.first { $0.text == "#12" })
        let (win, host) = AXTreeSupport.hosted(XrayExtensionBlock(card: card, panel: p, entry: e, pasteboard: .withUniqueName()),
                                               XrayRefPopover.size)
        defer { win.contentView = nil; win.close() }
        XCTAssertTrue(card.outcome == nil, "control: reading")
        let l = Self.loaders(host, want: 1)
        XCTAssertEqual(l.count, 1, "reading: one loader")
        if let f = l.first.map({ $0.convert($0.bounds, to: host) }) {
            XCTAssertLessThanOrEqual(abs(f.midX - host.bounds.midX), 1.5, "centred in x: \(f)")
            XCTAssertGreaterThan(min(f.minY, host.bounds.height - f.maxY), host.bounds.height / 6, "away from both edges: \(f)")
        }
        XCTAssertTrue(Self.readsReading(host), "spoken Reading…")
        let end = Date().addingTimeInterval(5)
        while lane.waiting.isEmpty, Date() < end { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(lane.waiting.count, 1, "control: the call is in flight")
        lane.release()
        await card.task?.value
        XCTAssertTrue(card.outcome != nil, "control: answered")
        XCTAssertEqual(Self.loaders(host, want: 0).count, 0, "answered: no loader")
        // #2246: an absence (a poll for "Reading…" ran to 5 s): the loader is drawn only while card.outcome is nil, and
        // outcome is set once (XrayExtensionCard's task, already ended above) and never cleared, so nothing can bring it back.
        let title = { (t: [AXTreeNode]) in t.contains { $0.names.contains("Login retries") } }
        let reading = { (t: [AXTreeNode]) in t.contains { $0.names.contains(XrayPanelModel.reading) } }
        let answered = AXTreeSupport.poll(host, until: AXTreeSupport.absence(shown: title, wrong: reading))
        XCTAssertTrue(title(answered), "answered: the card's title")
        XCTAssertFalse(reading(answered), "answered: no Reading…")
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// #2225: the count is of drawn loaders. A loader under a hidden ancestor (what a lazy stack keeps of a swapped-out
    /// loader), or hidden itself, is not counted; a shown one beside it is. Mutant 2225-hidden-counted fails here.
    func testAHiddenLoaderIsNotCounted() {
        _ = ThemeStore.shared
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let kept = NSView(frame: root.bounds)
        kept.isHidden = true
        kept.addSubview(ProsperTraceLoaderView(frame: CGRect(x: 0, y: 0, width: 32, height: 32)))
        let selfHidden = ProsperTraceLoaderView(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
        selfHidden.isHidden = true
        let shown = ProsperTraceLoaderView(frame: CGRect(x: 40, y: 0, width: 32, height: 32))
        for v in [kept, selfHidden, shown] { root.addSubview(v) }
        let found = Self.loaders(in: root)
        XCTAssertEqual(found.count, 1, "only the shown loader")
        XCTAssertTrue(found.first === shown)
    }
}

/// #2207 (operator 2026-11-30: "move the count of merged prs in a footer of that tab"): the merged count is a footer
/// pinned to the PRs tab's bottom edge, outside the scrolling rows; none with no merged PR. #2204 QA n1: the opener in
/// the environment is Equatable, so a divider drag runs no list body. Never-shown windows, AX frames (y up, the window
/// at the screen origin: the pane's bottom edge is y 0). Fakes only.
@MainActor
final class XrayBottomFooterTests: XCTestCase {
    static let keys = ["xrayBottomFraction", "xrayBottomTab"]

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

    static func session(open: Int, merged: Int) -> AgentSession {
        var s = XrayBottomPaneTests.session()
        s.meta = DchSessionMeta(openPRs: (0..<open).map {
            DchSessionMeta.PR(url: "https://github.com/acme/repo/pull/\($0 + 1)", repo: "acme/repo", num: $0 + 1, title: "PR \($0 + 1)")
        }, merged: merged)
        return s
    }

    func tree(_ s: AgentSession, height: CGFloat, until want: String) -> (tree: [AXTreeNode], pixel: CGFloat) {
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        store.sessions = [s]
        let (win, host) = AXTreeSupport.hosted(XrayBottomSession(store: store, target: XrayTarget(name: "api", dir: XrayBottomPaneTests.dir), tab: .prs),
                                               CGSize(width: 480, height: height))
        defer { win.contentView = nil; win.close() }
        XCTAssertFalse(win.isVisible, "never shown")
        let t = AXTreeSupport.poll(host) { $0.contains { $0.names.contains { $0.contains(want) } } }
        return (t, 1)
    }

    /// Two open rows and 3 merged: "3 merged pull requests" read once, at the pane's bottom edge and below the last row;
    /// 40 open rows (they scroll) keep it at the bottom edge inside the pane. Red at TIP (the count was a list line after
    /// the rows, off the pane with 40); mutant 2207-footer-hidden fails here.
    func testMergedCountIsAFooterPinnedToThePaneBottom() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let words = "3 merged pull requests"
        for (open, height) in [(2, CGFloat(240)), (40, CGFloat(240))] {
            let (t, px) = tree(Self.session(open: open, merged: 3), height: height, until: words)
            let footer = t.filter { $0.names.contains { $0.contains("merged pull request") } }
            XCTAssertEqual(footer.count, 1, "\(open) open: the count is read once: \(t.map(\.names))")
            guard let f = footer.first?.frame else { continue }
            XCTAssertLessThanOrEqual(f.minY, sz(XrayText.rowHeight) / 2 + px, "\(open) open: at the pane's bottom edge: \(f)")
            XCTAssertGreaterThanOrEqual(f.minY, -px, "\(open) open: inside the pane: \(f)")
            XCTAssertLessThanOrEqual(f.maxY, height, "\(open) open: inside the pane: \(f)")
            if open == 2, let last = t.first(where: { $0.names.contains { $0.contains("repo#2") } })?.frame {
                XCTAssertLessThanOrEqual(f.maxY, last.minY + px, "below the last row: \(f) under \(last)")
            }
        }
        // only merged ones: the empty line and the footer, each once
        let (t, _) = tree(Self.session(open: 0, merged: 1), height: 240, until: "1 merged pull request")
        XCTAssertTrue(t.contains { $0.reads(XrayBottomPRs.noneOpen) }, "\(t.map(\.names))")
        XCTAssertEqual(t.filter { $0.names.contains { $0.contains("merged pull request") } }.count, 1, "the footer, read once")
        XCTAssertFalse(t.contains { $0.names.contains { $0.contains(" \u{00B7} ") } }, "no longer joined to the empty line")
    }

    /// merged 0: no footer, the rows or "No pull requests" alone. Mutant 2207-footer-always fails here.
    func testNoFooterWithNoMergedPR() {
        _ = ThemeStore.shared
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        for open in [2, 0] {
            let want = open == 0 ? XrayBottomPRs.empty : "repo#2"
            let (t, _) = tree(Self.session(open: open, merged: 0), height: 240, until: want)
            XCTAssertTrue(t.contains { $0.names.contains { $0.contains(want) } }, "drawn: \(t.map(\.names))")
            XCTAssertFalse(t.contains { $0.names.contains { $0.contains("merged pull request") } }, "\(open) open, 0 merged: no footer")
        }
    }

    /// #2204 QA n1: divider drag ticks over the PRs tab (rows shown, a panel set: the opener in the environment) run no
    /// XrayBottomList body. Red with the closure opener (a new one per XrayBottomView body); mutant 2204-opener-eq-false.
    func testDividerDragTicksRunNoBottomListBody() {
        _ = ThemeStore.shared
        withClearedKeys {
            let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
            store.sessions = [XrayBottomPaneTests.session()]
            let t = XrayTarget(name: "api", dir: XrayBottomPaneTests.dir)
            let panel = XrayPanelModel(target: t, tab: .tasks)
            defer { panel.stop() }
            var bodies = 0
            XrayBottomList.bodyProbe = { bodies += 1 }
            defer { XrayBottomList.bodyProbe = nil }
            let b = XrayBottomPane.shared, saved = b.tab
            defer { b.tab = saved; b.reset() }
            b.reset()
            b.tab = .prs
            let (win, host) = AXTreeSupport.hosted(XrayBottomView(bottom: b, panel: panel, target: t, store: store, total: 600),
                                                   CGSize(width: 480, height: 600))
            defer { win.contentView = nil; win.close() }
            func settle() { for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() } }
            settle()
            XCTAssertGreaterThan(bodies, 0, "drawn")
            let first = bodies
            for i in 1...6 {
                b.dragged(by: CGFloat(i * 6), in: 600)
                settle()
            }
            XCTAssertTrue(b.dragging, "control: a drag is under way")
            XCTAssertEqual(bodies, first, "drag ticks: no list body")
            XCTAssertFalse(win.isVisible, "never shown")
        }
    }
}
