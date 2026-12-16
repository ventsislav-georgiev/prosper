import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2422: the sidebar History's inline filter: the match (AgentIsland.historyMatches), the sections it builds (filtered
/// before the cap, the header's "N of M", an empty filtered History), and the real list drawn offscreen (the count, the
/// "No match" line, the rows above History never moving). No window shown, no real dch, no key or mouse event.
final class AgentSidebarHistoryFilterTests: XCTestCase {
    static let now: TimeInterval = 1_800_000_000
    static let dir = "/tmp/dch-test"

    /// The `i`th newest record (History is newest first), named "s00"..., in /Users/example/<name>.
    func record(_ i: Int, cwd: String? = nil, alias: String = "", dir: String = dir) -> DchHistoryRecord {
        var r = DchHistoryRecord(key: AgentSessionKey(dir: dir, name: String(format: "s%02d", i)))
        r.alias = alias
        r.cwd = cwd ?? "/Users/example/" + r.key.name
        r.started = Self.now - 7200
        r.ended = Self.now - TimeInterval(60 * (i + 1))
        r.updated = r.ended
        r.end = "stopped"
        return r
    }

    /// 60 local records, more than historyCap; the two oldest live under a folder named "needle".
    func sixty() -> [DchHistoryRecord] {
        (0..<60).map { record($0, cwd: $0 >= 58 ? "/Users/example/needle/\($0)" : nil) }
    }

    func sections(_ history: [DchHistoryRecord], query: String, remote: [AgentSidebar.RemoteRecord] = [],
                  sessions: [AgentSession] = []) -> [AgentSidebar.Section] {
        AgentSidebar.sections(sessions: sessions, history: history, sort: .activity, groups: [], details: AgentIslandRowDetails(),
                              now: Self.now, remoteHistory: remote, historyQuery: query)
    }

    // MARK: The match

    /// Case and diacritics are ignored, on the title (an alias), the dch name, the folder and the host; nothing else matches.
    func testHistoryMatchesFoldsCaseAndDiacriticsOnEachField() {
        let r = record(1, cwd: "/Users/example/Projects/Repo", alias: "Café review")
        XCTAssertTrue(AgentIsland.historyMatches(r, host: nil, query: "cafe"), "diacritics: cafe finds Café")
        XCTAssertTrue(AgentIsland.historyMatches(r, host: nil, query: "CAFÉ REV"), "case")
        XCTAssertTrue(AgentIsland.historyMatches(r, host: nil, query: "s01"), "the dch name (the title is the alias)")
        XCTAssertTrue(AgentIsland.historyMatches(r, host: nil, query: "projects/repo"), "the folder, case ignored")
        XCTAssertTrue(AgentIsland.historyMatches(r, host: "build-box", query: "BUILD-B"), "the host")
        XCTAssertFalse(AgentIsland.historyMatches(r, host: nil, query: "build-b"), "no host: no host match")
        XCTAssertFalse(AgentIsland.historyMatches(r, host: "build-box", query: "zzz"), "no field holds it")
        XCTAssertTrue(AgentIsland.historyMatches(r, host: nil, query: ""), "empty: every record")
    }

    // MARK: The sections

    /// 60 records, the cap 50: unfiltered, the oldest two are not listed; filtered on their folder, both are, and the
    /// History's total is all 60 (each name's newest, uncapped). An empty query builds today's section (no total).
    func testFilterSearchesTheWholeHistoryBeforeTheCap() {
        XCTAssertLessThan(AgentIsland.historyCap, 60, "precondition: the cap is below 60")
        let plain = sections(sixty(), query: "").first { $0.id == "History" }
        XCTAssertEqual(plain?.rows.count, AgentIsland.historyCap)
        XCTAssertTrue(plain?.total == nil, "no filter: no total")
        XCTAssertFalse(plain?.rows.contains { $0.title == "s59" } ?? true, "precondition: s59 is past the cap")
        let found = sections(sixty(), query: "NEEDLE").first { $0.id == "History" }
        XCTAssertEqual(found?.rows.map(\.title).sorted(), ["s58", "s59"], "the old records past the cap are found")
        XCTAssertEqual(found?.total, 60)
        XCTAssertEqual(sections(sixty(), query: "  ").first { $0.id == "History" }?.total, nil, "blank: no filter")
    }

    /// A remote host's record matches by its host; the local ones do not, and the total counts both.
    func testRemoteRecordMatchesByHost() {
        let far = AgentSidebar.RemoteRecord(record: record(3, dir: "@build-box"), stale: false)
        let h = sections([record(1), record(2)], query: "build-box", remote: [far]).first { $0.id == "History" }
        XCTAssertEqual(h?.rows.count, 1)
        XCTAssertEqual(h?.rows.last?.host, "build-box")
        XCTAssertEqual(h?.total, 3)
    }

    /// Nothing matches: History stays, with no rows and its total (its header and "No match" are drawn); no History at all
    /// (no record) stays out while filtering.
    func testNoMatchKeepsAnEmptyHistorySection() {
        let h = sections(sixty(), query: "zzz").first { $0.id == "History" }
        XCTAssertEqual(h?.rows.count, 0)
        XCTAssertEqual(h?.total, 60)
        if let h { XCTAssertTrue(AgentSidebar.drawsHeader(h, items: 0), "its header is drawn") }
        XCTAssertFalse(sections([], query: "zzz").contains { $0.id == "History" })
    }

    /// The header's count: "N of M" while filtering, the count alone otherwise.
    func testHeaderCountReadsNOfMWhileFiltering() {
        XCTAssertEqual(AgentSectionHeader(title: "History", count: 2, total: 60).countText, "2 of 60")
        XCTAssertEqual(AgentSectionHeader(title: "History", count: 50).countText, "50")
    }

    // MARK: The model and the drawn list

    @MainActor
    func model(_ history: [DchHistoryRecord]) -> AgentWindowModel {
        let st = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        st.now = { Self.now }
        st.controlDch = nil
        st.sessions = [AgentSession(key: AgentSessionKey(dir: Self.dir, name: "api"), alias: "", activity: Self.now - 60,
                                    state: .idle, agents: 0, version: "1.30.0")]
        st.history = history
        let m = AgentWindowModel(lastLive: AgentLastLiveHome(), layouts: nil)
        m.now = { Self.now }
        m.onNewRuntime = { r in
            r.transcript.offMain = { $0() }
            r.transcript.makeWatch = { _, _ in NSObject() }
            r.transcript.tickInterval = 3600
        }
        m.runtimes.values.forEach(m.onNewRuntime)
        m.openSession = { _ in }
        m.onVisible = { _ in }
        m.ageInterval = 3600
        m.setCollapsed("History", false)   // the fold is a stored preference: no row inherits another's fold
        m.bind(st)
        m.remoteRun = { _, _ in Data("[]".utf8) }
        m.remoteHistoryRun = { _, _ in Data("[]".utf8) }
        m.setVisible(true)
        m.refresh()
        return m
    }

    /// The real sidebar list on `m`, hosted offscreen until `done`.
    @MainActor
    func tree(_ m: AgentWindowModel, until done: @escaping ([AXTreeNode]) -> Bool) -> [AXTreeNode] {
        AXTreeSupport.tree(AgentSidebarList(model: m, list: .init(m, show: AgentIslandRowDetails())),
                           CGSize(width: AgentWindowModel.fullSidebarWidth, height: 1600), until: done)
    }

    @MainActor
    func sessionsRowFrame(_ m: AgentWindowModel, _ tree: [AXTreeNode]) -> CGRect? {
        guard let row = m.sections.first(where: { $0.id == "Sessions" })?.rows.first else { return nil }
        let words = AgentSidebarRowView(row: row, selected: false).accessibilityWords
        return tree.first { !$0.ignored && $0.label.hasPrefix(words) }?.frame
    }

    /// The model's filter rebuilds the sections: "History, 2 of 60" on the drawn header while filtering, "History, 50"
    /// (the plain count) once the field is cancelled; the magnifier is drawn on the History header.
    @MainActor
    func testDrawnHeaderCountsMatchesOfTotal() {
        let m = model(sixty())
        defer { m.close() }
        m.toggleHistoryFilter()
        m.historyFilterTakesKeys = false   // nothing takes the keys offscreen
        m.filterHistory("needle")
        XCTAssertEqual(m.sections.first { $0.id == "History" }?.rows.count, 2)
        let filtered = tree(m) { t in t.contains { $0.reads("History, 2 of 60") } }
        XCTAssertTrue(filtered.contains { $0.reads("History, 2 of 60") }, "\(filtered.map(\.label).filter { $0.hasPrefix("History") })")
        XCTAssertTrue(filtered.contains { $0.reads("Filter History") }, "the magnifier and the field")
        m.cancelHistoryFilter()
        XCTAssertEqual(m.historyQuery, "")
        XCTAssertFalse(m.historyFilterOpen)
        let plain = tree(m) { t in t.contains { $0.reads("History, \(AgentIsland.historyCap)") } }
        XCTAssertTrue(plain.contains { $0.reads("History, \(AgentIsland.historyCap)") }, "the plain count")
    }

    /// Nothing matches: the History header stays ("0 of 60") with one "No match" line under it, and no History row.
    @MainActor
    func testDrawnNoMatchLine() {
        let m = model(sixty())
        defer { m.close() }
        m.filterHistory("zzz")
        let t = tree(m) { t in t.contains { $0.reads(AgentHistoryFilterField.noMatch) } }
        XCTAssertEqual(t.filter { $0.reads(AgentHistoryFilterField.noMatch) }.count, 1, "one No match line")
        XCTAssertTrue(t.contains { $0.reads("History, 0 of 60") })
    }

    /// The Sessions row above History keeps its frame when the field opens, filters to some, to none, and closes.
    @MainActor
    func testRowsAboveHistoryNeverMove() {
        let m = model(sixty())
        defer { m.close() }
        func frame() -> CGRect? {
            let t = tree(m) { t in self.sessionsRowFrame(m, t) != nil && t.contains { $0.named(prefix: "History, ") } }
            return sessionsRowFrame(m, t)
        }
        let before = frame()
        XCTAssertTrue(before != nil, "the Sessions row is drawn")
        m.toggleHistoryFilter()
        m.historyFilterTakesKeys = false
        XCTAssertTrue(m.historyFilterOpen)
        let open = frame()
        m.filterHistory("needle")
        let some = frame()
        m.filterHistory("zzz")
        let none = frame()
        m.cancelHistoryFilter()
        let closed = frame()
        // A legacy (always-shown) scroller, as on the CI runner, hides once the filter fits the list, widening every
        // row by exactly its width; overlay scrollers never take width.
        let scroller = NSScroller.preferredScrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        for (name, f) in [("open", open), ("some", some), ("none", none), ("closed", closed)] {
            guard let f, let before else { XCTFail("\(name): the Sessions row is drawn"); continue }
            XCTAssertEqual(f.origin, before.origin, "\(name): the Sessions row did not move")
            XCTAssertEqual(f.height, before.height, "\(name): the Sessions row kept its height")
            XCTAssertTrue([0, scroller].contains(f.width - before.width), "\(name): the Sessions row kept its width (\(before.width) → \(f.width))")
        }
    }

    // MARK: The way in: the magnifier, the field, Escape (the real list hosted offscreen, an AX press, no event)

    /// The History header's magnifier as an AX client reads it (a button "Filter History").
    func magnifiers(_ t: [AXTreeNode]) -> [AXTreeNode] {
        t.filter { !$0.ignored && $0.role == "AXButton" && $0.label == "Filter History" }
    }

    /// The filter field as an AX client reads it (a text field "Filter History").
    func fields(_ t: [AXTreeNode]) -> [AXTreeNode] {
        t.filter { !$0.ignored && $0.role == "AXTextField" && $0.label == AgentHistoryFilterField.placeholder }
    }

    /// The real sidebar list on `m` (its inputs as of now) in a borderless window that is never shown, the AX flags on
    /// for the call; `body` gets the hosting view.
    @MainActor
    func hosting(_ m: AgentWindowModel, _ body: (NSView) throws -> Void) rethrows {
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let (win, host) = AXTreeSupport.hosted(AgentSidebarList(model: m, list: .init(m, show: AgentIslandRowDetails())),
                                               CGSize(width: AgentWindowModel.fullSidebarWidth, height: 1600))
        defer { win.contentView = nil; win.close() }
        try body(host)
        XCTAssertFalse(win.isVisible, "never shown")
    }

    /// The first element under `e` with AX role `role` and label `label` that takes a press.
    @MainActor
    func pressable(_ e: Any, role: String, label: String, depth: Int = 0) -> NSObject? {
        guard depth < 60, let o = e as? NSObject else { return nil }
        func text(_ key: String) -> String? {
            guard o.responds(to: Selector(key)) else { return nil }
            let v = o.value(forKey: key)
            return (v as? String) ?? (v as? NSAttributedString)?.string
        }
        if text("accessibilityLabel") == label, text("accessibilityRole") == role,
           o.responds(to: NSSelectorFromString("accessibilityPerformPress")) { return o }
        for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] {
            if let found = pressable(k, role: role, label: label, depth: depth + 1) { return found }
        }
        return nil
    }

    /// An AX press on `o` (the action an AX client runs; no event is posted).
    @MainActor
    func press(_ o: NSObject) -> Bool {
        if let p = o as? NSAccessibilityProtocol { return p.accessibilityPerformPress() }
        _ = o.perform(NSSelectorFromString("accessibilityPerformPress"))
        return true
    }

    /// The filter field's NSTextField under `v` (its placeholder), as the list drew it.
    @MainActor
    func textField(_ v: NSView) -> NSTextField? {
        if let f = v as? NSTextField, f.placeholderString == AgentHistoryFilterField.placeholder { return f }
        for s in v.subviews { if let f = textField(s) { return f } }
        return nil
    }

    /// Only the expanded History header draws the magnifier (Sessions' header is drawn too and has none); the field is not
    /// drawn before it is asked for. History folded: no magnifier.
    @MainActor
    func testMagnifierIsOnTheExpandedHistoryHeaderOnly() {
        let m = model(sixty())
        defer { m.close() }
        let open = tree(m) { t in !self.magnifiers(t).isEmpty && t.contains { $0.reads("Sessions, 1") } }
        XCTAssertTrue(open.contains { $0.reads("Sessions, 1") }, "precondition: the Sessions header is drawn")
        XCTAssertTrue(open.contains { $0.reads("History, \(AgentIsland.historyCap)") }, "the History header is drawn")
        XCTAssertEqual(magnifiers(open).count, 1, "one magnifier, History's: \(open.filter { $0.role == "AXButton" }.map(\.label))")
        XCTAssertEqual(fields(open).count, 0, "no field before the magnifier")
        m.toggleCollapsed("History")
        defer { m.setCollapsed("History", false) }   // stored: unfolded again for the next row
        XCTAssertTrue(m.isCollapsed("History"))
        let folded = tree(m, until: AXTreeSupport.absence(shown: { t in t.contains { $0.reads("History, \(AgentIsland.historyCap)") } },
                                                          wrong: { !self.magnifiers($0).isEmpty }))
        XCTAssertTrue(folded.contains { $0.reads("History, \(AgentIsland.historyCap)") }, "the folded header is drawn")
        XCTAssertEqual(magnifiers(folded).count, 0, "History folded: no magnifier")
    }

    /// The way in: pressing the drawn magnifier opens the field (drawn, empty, the count plain); typing in it filters
    /// ("2 of 60"); pressing the magnifier again closes the field and clears the query.
    @MainActor
    func testPressingTheMagnifierOpensTheFieldAndAgainClosesIt() throws {
        let m = model(sixty())
        defer { m.close() }
        try hosting(m) { host in
            _ = AXTreeSupport.poll(host) { !self.magnifiers($0).isEmpty }
            XCTAssertFalse(m.isCollapsed("History"), "precondition: History expanded")
            let glass = try XCTUnwrap(pressable(host, role: "AXButton", label: "Filter History"), "the drawn magnifier")
            XCTAssertTrue(press(glass))
        }
        XCTAssertTrue(m.historyFilterOpen, "the magnifier opened the filter")
        XCTAssertTrue(m.historyFilterTakesKeys, "and asked for the keys")
        m.historyFilterTakesKeys = false   // nothing takes the keys offscreen
        try hosting(m) { host in
            let t = AXTreeSupport.poll(host) { self.fields($0).count == 1 }
            XCTAssertEqual(fields(t).count, 1, "the field is drawn under the header")
            XCTAssertTrue(t.contains { $0.reads("History, \(AgentIsland.historyCap)") }, "empty field: the plain count")
            let f = try XCTUnwrap(textField(host), "the field's text field")
            f.stringValue = "needle"
            f.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: f))
        }
        XCTAssertEqual(m.historyQuery, "needle", "typing filters")
        XCTAssertEqual(m.sections.first { $0.id == "History" }?.total, 60)
        try hosting(m) { host in
            let t = AXTreeSupport.poll(host) { t in t.contains { $0.reads("History, 2 of 60") } && !self.magnifiers(t).isEmpty }
            XCTAssertTrue(t.contains { $0.reads("History, 2 of 60") })
            let glass = try XCTUnwrap(pressable(host, role: "AXButton", label: "Filter History"), "the magnifier while filtering")
            XCTAssertTrue(press(glass))
        }
        XCTAssertFalse(m.historyFilterOpen, "the magnifier again closed the filter")
        XCTAssertEqual(m.historyQuery, "", "and cleared the query")
        hosting(m) { host in
            let t = AXTreeSupport.poll(host, until: AXTreeSupport.absence(
                shown: { t in t.contains { $0.reads("History, \(AgentIsland.historyCap)") } }, wrong: { !self.fields($0).isEmpty }))
            XCTAssertEqual(fields(t).count, 0, "the field is gone")
            XCTAssertTrue(t.contains { $0.reads("History, \(AgentIsland.historyCap)") }, "the plain count again")
        }
    }

    /// Escape in the drawn field (its delegate's cancelOperation, as AppKit sends it; no key event) closes it: hosted again,
    /// no field and the plain count.
    @MainActor
    func testEscapeInTheFieldClosesItAndTheCountIsPlain() throws {
        let m = model(sixty())
        defer { m.close() }
        m.toggleHistoryFilter()
        m.historyFilterTakesKeys = false
        m.filterHistory("needle")
        try hosting(m) { host in
            let t = AXTreeSupport.poll(host) { t in self.fields(t).count == 1 && t.contains { $0.reads("History, 2 of 60") } }
            XCTAssertEqual(fields(t).count, 1, "precondition: the field is drawn")
            XCTAssertTrue(t.contains { $0.reads("History, 2 of 60") })
            let f = try XCTUnwrap(textField(host), "the field's text field")
            XCTAssertEqual(f.stringValue, "needle", "the field shows the query")
            let escape = f.delegate?.control?(f, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
            XCTAssertEqual(escape, true, "the field handled Escape")
        }
        XCTAssertFalse(m.historyFilterOpen)
        XCTAssertEqual(m.historyQuery, "")
        hosting(m) { host in
            let t = AXTreeSupport.poll(host, until: AXTreeSupport.absence(
                shown: { t in t.contains { $0.reads("History, \(AgentIsland.historyCap)") } }, wrong: { !self.fields($0).isEmpty }))
            XCTAssertEqual(fields(t).count, 0, "the field is gone")
            XCTAssertTrue(t.contains { $0.reads("History, \(AgentIsland.historyCap)") }, "the plain count again")
            XCTAssertFalse(t.contains { $0.named(prefix: "History, 2 of") }, "no filtered count")
        }
    }

    // MARK: #2424: Mini draws no History filter

    /// Entering Mini cancels an open, typed filter (query cleared, field closed); leaving Mini needs nothing.
    @MainActor
    func testEnteringMiniCancelsTheHistoryFilter() {
        AgentSidebarModeTests().withModeRow {
            Preferences.agentSidebarMode = .full
            let m = model(sixty())
            defer { m.close() }
            m.toggleHistoryFilter()
            m.historyFilterTakesKeys = false
            m.filterHistory("needle")
            XCTAssertTrue(m.historyFilterOpen)
            XCTAssertEqual(m.historyQuery, "needle")
            m.setSidebarMode(.mini)
            XCTAssertEqual(m.historyQuery, "", "Mini: the query is cleared")
            XCTAssertFalse(m.historyFilterOpen, "Mini: the field is closed")
            XCTAssertEqual(m.sections.first { $0.id == "History" }?.total, nil, "the sections are unfiltered")
        }
    }

    /// The list's own guards: a model that starts in Mini (the saved mode) with the filter opened and a non-matching query
    /// (the cancel on entering Mini does not run) draws no field and no "No match" line.
    @MainActor
    func testMiniListDrawsNoFilterFieldAndNoMatchLine() {
        AgentSidebarModeTests().withModeRow {
            Preferences.agentSidebarMode = .mini
            let m = model(sixty())
            defer { m.close() }
            m.toggleHistoryFilter()
            m.historyFilterTakesKeys = false
            m.filterHistory("zzz")
            XCTAssertTrue(m.historyFilterOpen)
            XCTAssertEqual(m.sections.first { $0.id == "History" }?.total, 60, "precondition: filtering, nothing matches")
            let t = AXTreeSupport.tree(AgentSidebarList(model: m, list: .init(m, show: AgentIslandRowDetails())),
                                       CGSize(width: AgentWindowModel.miniSidebarWidth, height: 1600),
                                       until: AXTreeSupport.absence(shown: { t in t.contains { !$0.ignored } },
                                                                    wrong: { !self.fields($0).isEmpty || $0.contains { $0.reads(AgentHistoryFilterField.noMatch) } }))
            XCTAssertTrue(t.contains { !$0.ignored }, "precondition: the rail drew")
            XCTAssertEqual(fields(t).count, 0, "Mini: no filter field")
            XCTAssertFalse(t.contains { $0.reads(AgentHistoryFilterField.noMatch) }, "Mini: no No match line")
        }
    }
}
