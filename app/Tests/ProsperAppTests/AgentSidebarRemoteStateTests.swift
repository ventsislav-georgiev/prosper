import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3172: a session of another Mac in the sidebar: its state and agent as a local row draws them, the blocked ones in Needs
/// you, and its Mac as a small badge in the row's top right corner. Fakes only (AgentWindowRemoteRowsTests' model: a JSON
/// fixture, a recording spawn); views are hosted in windows that are never shown.
@MainActor
final class AgentSidebarRemoteStateTests: XCTestCase {
    typealias Remote = AgentSidebar.Remote
    let base = AgentWindowRemoteRowsTests()
    static let api = AgentSidebar.RowID.remote(host: "host-a", name: "api")
    static let now = AgentWindowD1Tests.now

    static func json(_ rest: String, name: String = "api") -> String {
        #"{"name":"\#(name)","alias":"","host":"host-a","stale":false,"cwd":null\#(rest)}"#
    }

    func parsed(_ rest: String) throws -> Remote {
        try XCTUnwrap(AgentRemoteList.parse(Data("[\(Self.json(rest))]".utf8))?.rows.first)
    }

    func remote(_ name: String = "api", host: String = "host-a", _ state: AgentState?, stale: Bool = false,
                agent: AgentSidebar.AgentKind? = .claude) -> Remote {
        Remote(host: host, name: name, alias: "", stale: stale, cwd: nil, state: state, agent: agent)
    }

    func remote(_ state: AgentState?, stale: Bool = false, agent: AgentSidebar.AgentKind? = .claude) -> Remote {
        remote("api", state, stale: stale, agent: agent)
    }

    func local(_ state: AgentState, title: String = "api") -> AgentSidebar.Row {
        AgentSidebar.row(base.session(title, state), details: .all, now: Self.now)
    }

    func atScales(_ scales: [CGFloat] = [0.7, 1, 1.4], _ body: (CGFloat) throws -> Void) rethrows {
        _ = ThemeStore.shared   // its first use seeds ThemeRuntime.scale: before the scale is set here
        let saved = ThemeRuntime.scale
        defer { ThemeRuntime.scale = saved }
        for s in scales { ThemeRuntime.scale = s; try body(s) }
    }

    /// The row's parts by probe kind, laid out `width` wide in a window that is never shown.
    func frames(_ row: AgentSidebar.Row, width: CGFloat) -> [String: CGRect] {
        final class Box { var seen: [String: CGRect] = [:] }
        let box = Box()
        AgentSidebarRowView.probe = { kind, _, rect in box.seen[kind] = rect }
        defer { AgentSidebarRowView.probe = nil }
        let (win, host) = AXTreeSupport.hosted(AgentSidebarRowView(row: row, selected: false, number: 4).frame(width: width),
                                               CGSize(width: width.rounded(.up), height: 80))
        defer { win.close() }
        let deadline = Date().addingTimeInterval(5)
        repeat {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        } while (box.seen["title"] == nil || box.seen["chipColumn"] == nil) && Date() < deadline
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        return box.seen
    }

    // MARK: 1. What dch says

    func testStateWordsAndAnyOtherWordIsUnknownNeverIdle() throws {
        let table: [(String, AgentState?)] = [
            (#","state":"working""#, .working), (#","state":"idle""#, .idle), (#","state":"blocked""#, .blocked),
            (#","state":"done""#, .done), (#","state":"""#, nil), (#","state":"paused""#, nil), (#","state":"Idle""#, nil),
            (#","state":3"#, nil), (#","state":null"#, nil), ("", nil)]
        for (rest, state) in table {
            let r = try parsed(rest), row = AgentSidebar.row(r)
            XCTAssertEqual(r.state, state, rest)
            XCTAssertEqual(row.state, state, rest)
            XCTAssertEqual(row.detail, state?.label ?? "", "a local row's very words: \(rest)")
        }
    }

    func testAgentWords() throws {
        let table: [(String, AgentSidebar.AgentKind?)] = [
            (#","agent":"claude""#, .claude), (#","agent":"codex""#, .codex), (#","agent":"other""#, nil),
            (#","agent":"""#, nil), (#","agent":1"#, nil), ("", nil)]
        for (rest, kind) in table {
            let row = AgentSidebar.row(try parsed(#","state":"working""# + rest))
            XCTAssertEqual(row.agentKind, kind, rest)
            XCTAssertEqual(AgentGlyph.mark(row.state, kind: row.agentKind) == .spinner, kind == .claude, "Claude's motion only: \(rest)")
        }
    }

    func testAStaleRowSaysStaleWithNoStateWhateverItWas() throws {
        let line = #"[{"name":"api","alias":"","host":"host-a","state":"working","agent":"claude","stale":true,"cwd":null}]"#
        let r = try XCTUnwrap(AgentRemoteList.parse(Data(line.utf8))?.rows.first), row = AgentSidebar.row(r)
        XCTAssertTrue(r.stale && r.state == nil && row.state == nil)
        XCTAssertEqual(row.detail, "Stale")
        XCTAssertFalse(AgentGlyph.mark(row.state, kind: row.agentKind) == .spinner, "no motion")
    }

    /// The row of a dch that sends neither: no words (never "Terminal only"), read aloud without an empty part.
    func testAnOlderDchsRowSaysNothingInTheStatesPlace() throws {
        let row = AgentSidebar.row(try parsed(""))
        XCTAssertTrue(row.state == nil && row.agentKind == nil)
        XCTAssertEqual(row.detail, "")
        XCTAssertEqual(AgentSidebarRowView(row: row, selected: false).accessibilityWords, "api, On host-a")
    }

    // MARK: A change of state

    func testAStateChangeAloneChangesThatRowAndTheSameAnswerNothing() throws {
        let web = Self.json(#","state":"idle""#, name: "web")
        func list(_ state: String) -> String { "[\(Self.json(#","state":"\#(state)","agent":"claude""#)),\(web)]" }
        let lister = AgentWindowRemoteRowsTests.Lister(list("idle"))
        let (m, _, log) = base.model(lister, sessions: [])
        defer { m.close() }
        let before = m.rows, builds = m.sectionBuilds
        lister.answer(list("working"))
        log.clock += AgentWindowModel.remoteIdleMax
        m.refresh()
        XCTAssertEqual(m.row(Self.api)?.state, .working)
        XCTAssertEqual(m.rows.filter { !before.contains($0) }.map(\.id), [Self.api], "that row alone")
        XCTAssertEqual(m.sectionBuilds, builds + 1)
        var published = 0
        let sink = m.objectWillChange.sink { published += 1 }
        defer { sink.cancel() }
        let calls = lister.calls.count
        log.clock += AgentWindowModel.remoteIdleMax
        m.refresh()
        XCTAssertEqual(lister.calls.count, calls + 1, "asked again")
        XCTAssertEqual(m.sectionBuilds, builds + 1, "the same answer: no build")
        XCTAssertEqual(published, 0, "and nothing redraws")
    }

    /// Selected and attached, the row goes to Needs you and back: the same pane, one attach in all, no detach.
    func testBlockedMovesToNeedsYouAndBackWithItsPaneAttached() throws {
        func list(_ state: String) -> String { "[\(Self.json(#","state":"\#(state)""#))]" }
        let lister = AgentWindowRemoteRowsTests.Lister(list("idle"))
        let (m, _, log) = base.model(lister, sessions: [])
        defer { m.close() }
        XCTAssertEqual(log.spawns.count, 0, "listed: nothing attaches")
        m.click(Self.api)
        XCTAssertEqual(log.spawns.count, 1, "the person's pick")
        let pane = m.layout.focused
        for (state, section) in [("blocked", AgentSidebar.needsYouTitle), ("working", AgentSidebar.otherMachinesTitle),
                                 ("blocked", AgentSidebar.needsYouTitle), ("done", AgentSidebar.needsYouTitle)] {
            lister.answer(list(state))
            log.clock += AgentWindowModel.remoteIdleMax
            m.refresh()
            XCTAssertEqual(m.sections.map(\.title), [section], state)
            XCTAssertEqual(m.selection, Self.api, state)
            XCTAssertEqual(m.layout.focused, pane, state)
            XCTAssertEqual(m.terminal.phase, .live, state)
            XCTAssertEqual(log.spawns.count, 1, "\(state): no attach")
            XCTAssertEqual(log.children.map(\.terminated), [0], "\(state): no detach")
        }
    }

    func testNeedsYouOrderIsLocalBlockedThenRemoteBlockedThenDone() {
        let locals = [base.session("done", .done), base.session("ask", .blocked), base.session("busy", .working)]
        let s = AgentSidebar.sections(sessions: locals, history: [], sort: .activity, groups: [], details: .all, now: Self.now,
                                      remote: [remote("z", host: "host-b", .blocked), remote("a", .blocked), remote("d", .done),
                                               remote("c", .working)])
        XCTAssertEqual(s.first?.rows.map(\.title), ["ask", "a", "z", "done", "d"], "#3191: a done one too, by the one order")
        XCTAssertEqual(s.last?.title, AgentSidebar.otherMachinesTitle)
        XCTAssertEqual(s.last?.rows.map(\.title), ["c"])
    }

    // MARK: 5. The window's counts and its jump

    func testTheWindowCountsRemoteSessionsAsLocalOnes() throws {
        let list = "[\(Self.json(#","state":"blocked""#)),\(Self.json(#","state":"working""#, name: "web")),\(Self.json("", name: "old"))]"
        let (m, _, log) = base.model(AgentWindowRemoteRowsTests.Lister(list), sessions: [base.session("here", .working)])
        defer { m.close() }
        let count = AgentSidebarTitleRow.Inputs(m).count ?? []
        XCTAssertEqual(AgentSidebarTitleRow.countText(count.map { ($0.state, $0.agents) }).long, "2 working, 1 needs input, 1 unknown")
        let api = AgentSessionKey(dir: "@host-a", name: "api"), web = AgentSessionKey(dir: "@host-a", name: "web")
        XCTAssertEqual(m.needs, [api: .blocked])
        XCTAssertEqual(m.working, [web, AgentSessionKey(dir: AgentWindowRemoteRowsTests.dir, name: "here")])
        XCTAssertEqual(AgentWindowModel.liveKey(.remote(host: "host-a", name: "web")), web)
        XCTAssertTrue(AgentWindowModel.liveKey(.history(dir: "@host-a", id: "web", seen: nil)) == nil)
        let stored = PaneLayout.single(.remote(host: "host-a", name: "api")), active = PaneLayout.single(nil)
        XCTAssertEqual(AgentWindowModel.attention(m.needs ?? [:], active: active, stored: [stored]).layouts, [stored.id: 1])
        // An agent's jump never puts it into a pane, so never attaches; the person's own does, once.
        let n = log.spawns.count
        XCTAssertEqual(m.nextNeedingYou(), Self.api)
        XCTAssertFalse(m.keepingKeys { m.nextNeedsYou() })
        XCTAssertEqual(log.spawns.count, n)
        XCTAssertTrue(m.nextNeedsYou())
        XCTAssertEqual(m.selection, Self.api)
        XCTAssertEqual(log.spawns.count, n + 1)
    }

    // MARK: 4. The badge

    func testBadgeNamesAreShortAndWholeWhereTwoMacsShareOne() {
        XCTAssertEqual(AgentSidebar.shortHost("studio.example.com"), "studio")
        XCTAssertEqual(AgentSidebar.shortHost("me@studio.local"), "studio")
        XCTAssertEqual(AgentSidebar.shortHost("192.0.2.7"), "192.0.2.7", "an address has no domain")
        XCTAssertEqual(AgentSidebar.shortHost("me@192.0.2.7"), "192.0.2.7")
        XCTAssertEqual(AgentSidebar.shortHost("fe80::a.b"), "fe80::a.b")
        XCTAssertEqual(AgentSidebar.shortHost("\u{202E}stu\u{2066}dio.local"), "studio", "outside text")
        XCTAssertEqual(AgentSidebar.shortHost(String(repeating: "a", count: 256)).count, 256)
        XCTAssertEqual(AgentSidebar.hostNames(["mini.office", "Mini.home", "studio.local"]),
                       ["mini.office": "mini.office", "Mini.home": "Mini.home", "studio.local": "studio"])
        let rows = AgentSidebar.sections(sessions: [], history: [], sort: .activity, groups: [], details: .all, now: Self.now,
                                         remote: [remote(host: "mini.office", .idle), remote(host: "mini.home", .blocked)]).flatMap(\.rows)
        XCTAssertEqual(rows.map(\.hostName), ["mini.home", "mini.office"], "across sections")
        XCTAssertEqual(rows.map(\.id), [.remote(host: "mini.home", name: "api"), .remote(host: "mini.office", name: "api")], "ids stay raw")
    }

    func testVoiceOverAndHelpSayTheWholeHost() {
        let r = AgentSidebar.row(remote(host: "studio.example.com", .blocked), names: ["studio.example.com": "studio"])
        XCTAssertEqual(AgentSidebarRowView(row: r, selected: false).accessibilityWords, "api, Needs input, Claude Code, On studio.example.com")
        XCTAssertEqual(AgentSidebarRowView.hostWords("stu\u{202E}dio.local"), "On studio.local")
        XCTAssertEqual(AgentSidebarRowView.hostWords(String(repeating: "a", count: 256)).count, 259)
        XCTAssertEqual(AgentSidebarRowView.hostWords("\u{202E}"), "On another Mac")
        XCTAssertTrue(AgentSidebarRowView(row: local(.idle), selected: false).hostWords == nil)
    }

    /// AgentRowBadgeTests holds the model badge's look to 4.5:1 on every theme, selected or not: this one is that look.
    func testTheBadgeWearsTheModelBadgesLook() {
        for selected in [false, true] {
            let a = AgentSidebarRowView.hostLook(selected: selected)
            let b = AgentSidebarRowView.badges(model: "Fable 9.2", effort: nil, selected: selected).first?.look
            XCTAssertTrue(a.text == b?.text && a.fill == b?.fill && a.opacity == b?.opacity, "\(selected)")
            XCTAssertTrue(a.text == (selected ? \ThemePalette.textPrimary : \ThemePalette.textSecondary), "\(selected)")
        }
    }

    func testARemoteRowIsAsHighAsALocalOneInEveryState() {
        let remotes = [remote(.working), remote(.idle), remote(.blocked), remote(.done), remote(nil, stale: true), remote(nil),
                       remote(nil, agent: nil), remote(host: String(repeating: "a", count: 256), .idle)]
        atScales { scale in
            for reduce in [false, true] {
                for width in [AgentWindowModel.fullSidebarWidth - sz(16), sz(420)] {
                    func height(_ r: AgentSidebar.Row) -> CGFloat {
                        NSHostingView(rootView: AgentSidebarRowView(row: r, selected: false, number: 4).frame(width: width)
                            .environment(\._accessibilityReduceMotion, reduce)).fittingSize.height
                    }
                    let want = height(local(.idle))
                    for r in remotes {
                        XCTAssertEqual(height(AgentSidebar.row(r)), want, accuracy: 0.01, "\(String(describing: r.state)) stale \(r.stale) at \(scale)")
                    }
                }
            }
        }
    }

    func testNothingOnLineOneMovesWhenTheStateChanges() {
        atScales([1]) { _ in
            let all = [remote(.working), remote(.idle), remote(.blocked), remote(nil), remote(nil, stale: true)].map {
                frames(AgentSidebar.row($0), width: AgentWindowModel.fullSidebarWidth - sz(16))
            }
            XCTAssertTrue(all.first?["hostName"] != nil && all.first?["title"] != nil, "probed")
            for f in all { XCTAssertTrue(f["hostName"] == all.first?["hostName"] && f["title"] == all.first?["title"], "\(f)") }
        }
    }

    /// The name shows only beside a whole title, 70 points at most; a long title gets the symbol alone, and with the model
    /// and effort badges both stay beside it: the symbol goes to line two (#3192) until all three fit.
    func testTheBadgeGivesWayToTheTitleAndNeverPassesItsWidth() throws {
        try atScales { scale in
            let width = AgentWindowModel.fullSidebarWidth - sz(16), long = String(repeating: "session-", count: 9)
            let mac = String(repeating: "a", count: 256)
            let short = frames(AgentSidebar.row(remote(host: mac, .idle)), width: width)
            let name = try XCTUnwrap(short["hostName"], "\(short.keys) at \(scale)")
            XCTAssertLessThanOrEqual(name.width, sz(70) + 1)
            XCTAssertGreaterThan(name.width, sz(60), "cut, not dropped")
            let f = frames(AgentSidebar.row(remote(long, host: mac, .idle)), width: width)
            let symbol = try XCTUnwrap(f["hostSymbol"], "\(f.keys) at \(scale)"), title = try XCTUnwrap(f["title"])
            XCTAssertLessThan(symbol.width, sz(24))
            XCTAssertLessThanOrEqual(title.maxX, symbol.minX)
            XCTAssertEqual(symbol.maxX, name.maxX, accuracy: 1, "one corner")
            var claude = AgentSidebar.row(remote(long, host: mac, .idle))
            claude.modelSlot = true; claude.model = "Fable 9.2"; claude.effort = "high"
            let g = frames(claude, width: width)
            // Up to scale 1 the symbol gives way at the usual width; at 1.4 the text is narrower for its size and all three
            // just fit (to about a point), so either is right there.
            let both = try XCTUnwrap(g["badges"], "\(g.keys) at \(scale)"), corner = try XCTUnwrap(g["hostSymbolTwo"] ?? g["hostSymbol"])
            if scale <= 1 { XCTAssertTrue(g["hostSymbolTwo"] != nil && g["hostSymbol"] == nil, "\(g.keys) at \(scale)") }
            if g["hostSymbol"] != nil { XCTAssertLessThanOrEqual(both.maxX, corner.minX + 0.5) } else {
                XCTAssertGreaterThan(corner.midY, both.maxY, "under them at \(scale)")
                XCTAssertEqual(both.maxX, corner.maxX, accuracy: 1, "one right edge at \(scale)")
            }
            XCTAssertEqual(corner.maxX, symbol.maxX, accuracy: 1)
            let w = frames(claude, width: sz(314))
            let badges = try XCTUnwrap(w["badges"], "\(w.keys) at \(scale)"), end = try XCTUnwrap(w["hostSymbol"])
            XCTAssertLessThanOrEqual(badges.maxX, end.minX + 0.5)
            XCTAssertEqual(end.maxX, try XCTUnwrap(w["block"]).maxX, accuracy: 1)
        }
    }

    // MARK: The header of a remote pane

    /// What an AX client reads of a remote pane's header `width` wide: the title's frame, the badge's frame, and the badge's
    /// tooltip (its AX help or its view's).
    func header(_ row: AgentSidebar.Row, width: CGFloat) throws -> (title: CGRect, badge: CGRect, helps: [String]) {
        let r = try XCTUnwrap(row.remote), words = AgentSidebarRowView.hostWords(r.host)
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let (win, host) = AXTreeSupport.hosted(AgentRemoteHeader(row: row, remote: r, pane: UUID()).frame(width: width),
                                               CGSize(width: width, height: sz(60)))
        defer { win.close() }
        let tree = AXTreeSupport.poll(host) { t in t.contains { $0.reads(words) } && t.contains { $0.reads(row.title) } }
        let badges = tree.filter { $0.reads(words) }
        XCTAssertEqual(badges.count, 1, "one element says the whole host: \(tree.map(\.names))")
        @MainActor func tips(_ v: NSView) -> [String] { [v.toolTip].compactMap { $0 } + v.subviews.flatMap { tips($0) } }
        return (try XCTUnwrap(tree.first { $0.reads(row.title) }).frame, try XCTUnwrap(badges.first).frame,
                tree.map(\.help).filter { !$0.isEmpty } + tips(host))
    }

    func testTheHeaderShowsTheRowsNameAndCutsALongHostAtItsOwnCap() throws {
        func rows(_ hosts: [String], title: String = "api") -> [AgentSidebar.Row] {
            AgentSidebar.sections(sessions: [], history: [], sort: .activity, groups: [], details: .all, now: Self.now,
                                  remote: hosts.map { remote(title, host: $0, .idle) }).flatMap(\.rows)
        }
        // The badge alone, read as the header's is: a view without a window may count other pixels per point.
        func ideal(_ name: String, _ host: String) throws -> CGFloat {
            let words = AgentSidebarRowView.hostWords(host), restore = AXTreeSupport.axOn()
            defer { restore() }
            let (win, view) = AXTreeSupport.hosted(AgentSidebarRowView.hostBadge(name, host: host, selected: false,
                                                                                 width: AgentSidebarRowView.hostHeaderWidth)
                .fixedSize().frame(width: sz(700), height: sz(60)), CGSize(width: sz(700), height: sz(60)))
            defer { win.close() }
            return try XCTUnwrap(AXTreeSupport.poll(view) { $0.contains { $0.reads(words) } }.first { $0.reads(words) }).frame.width
        }
        try atScales { scale in
            // The row's name: short where it is the only one, whole where two Macs share it.
            let one = try XCTUnwrap(rows(["mini.office"]).first), two = try XCTUnwrap(rows(["mini.home", "mini.office"]).last)
            XCTAssertEqual([one.hostName, two.hostName], ["mini", "mini.office"])
            let short = try header(one, width: sz(700)), whole = try header(two, width: sz(700))
            XCTAssertEqual(short.badge.width, try ideal("mini", "mini.office"), accuracy: 1.5, "at \(scale)")
            XCTAssertEqual(whole.badge.width, try ideal("mini.office", "mini.office"), accuracy: 1.5, "at \(scale)")
            XCTAssertGreaterThan(whole.badge.width, short.badge.width + sz(10), "control: the two names differ")
            XCTAssertTrue(short.helps.contains("On mini.office"), "the tooltip is whole: \(short.helps)")
            // 256 bytes: the badge at its cap, words whole, the title as with a short host.
            let mac = String(repeating: "a", count: 256)
            let long = try header(try XCTUnwrap(rows([mac]).first), width: sz(700))
            XCTAssertLessThanOrEqual(long.badge.width, sz(180) + 1, "at \(scale)")
            XCTAssertGreaterThan(long.badge.width, sz(165), "cut, not dropped, at \(scale)")
            XCTAssertTrue(long.helps.contains("On " + mac), "the tooltip is whole: \(long.helps.map(\.count))")
            XCTAssertEqual(long.title.width, short.title.width, accuracy: 1, "the title keeps its room at \(scale)")
            XCTAssertEqual(long.title.minX, short.title.minX, accuracy: 1)
            // A narrow pane and a long title too: both stay, side by side.
            let tight = try header(try XCTUnwrap(rows([mac], title: String(repeating: "session-", count: 9)).first), width: sz(420))
            XCTAssertGreaterThan(tight.title.width, sz(90), "the title is cut, not pushed out, at \(scale)")
            XCTAssertLessThanOrEqual(tight.title.maxX, tight.badge.minX + 1)
            XCTAssertLessThanOrEqual(tight.badge.width, sz(180) + 1)
        }
    }

    // MARK: A remote History row

    func testARemoteHistoryRowHasTheBadgeAndKeepsItsAgeAndText() throws {
        func record(_ dir: String, _ name: String) -> DchHistoryRecord {
            DchHistoryRecord(key: AgentSessionKey(dir: dir, name: name), cwd: "/Users/example/api", ended: Self.now - 600, end: "exit 1", file: name)
        }
        func far(_ host: String, _ name: String = "old") -> AgentSidebar.RemoteRecord { .init(record: record("@" + host, name), stale: false) }
        func rows(_ records: [AgentSidebar.RemoteRecord], live: [Remote] = []) -> [AgentSidebar.Row] {
            AgentSidebar.sections(sessions: [], history: [], sort: .name, groups: [], details: .all, now: Self.now, remote: live,
                                  remoteHistory: records).first { $0.title == "History" }?.rows ?? []
        }
        let here = AgentSidebar.row(record(AgentWindowRemoteRowsTests.dir, "old"), now: Self.now)
        let row = try XCTUnwrap(rows([far("studio.local")]).first)
        XCTAssertEqual(row.hostName, "studio")
        XCTAssertTrue(!here.age.isEmpty && !here.detail.isEmpty, "control")
        XCTAssertEqual([row.title, row.detail, row.age], [here.title, here.detail, here.age], "a local record's words")
        XCTAssertTrue(AgentSidebarRowView(row: row, selected: false).accessibilityWords.contains("On studio.local"))
        XCTAssertEqual(rows([far("mini.office"), far("mini.home", "web")]).compactMap(\.hostName).sorted(), ["mini.home", "mini.office"])
        XCTAssertEqual(rows([far("mini.office")], live: [remote("web", host: "mini.home", .idle)]).map(\.hostName), ["mini.office"],
                       "told apart from a live session's Mac")
        try atScales { scale in
            let width = AgentWindowModel.fullSidebarWidth - sz(16)
            let f = frames(row, width: width), l = frames(here, width: width)
            let badge = try XCTUnwrap(f["hostName"], "\(f.keys) at \(scale)"), title = try XCTUnwrap(f["title"])
            let age = try XCTUnwrap(f["age"]), block = try XCTUnwrap(f["block"])
            XCTAssertTrue(badge.midY >= title.minY && badge.midY <= title.maxY, "on line one at \(scale)")
            XCTAssertEqual(badge.maxX, block.maxX, accuracy: 1, "at \(scale)")
            XCTAssertGreaterThanOrEqual(age.minY, title.maxY, "the age under it at \(scale)")
            let localAge = try XCTUnwrap(l["age"]), localTitle = try XCTUnwrap(l["title"])
            for (a, b) in [(age.minX, localAge.minX), (age.minY, localAge.minY), (age.width, localAge.width),
                           (title.minX, localTitle.minX), (title.minY, localTitle.minY)] {
                XCTAssertEqual(a, b, accuracy: 0.01, "both where a local record has them at \(scale): \(f) \(l)")
            }
        }
    }

    // MARK: The follow stream

    /// The state comes in a line of the follow child, no list call: the row goes to Needs you with its pane as it was.
    func testAStateFromTheFollowStreamMovesTheRowAndLeavesItsPaneAlone() throws {
        func line(_ state: String) -> String { "[\(Self.json(#","state":"\#(state)","agent":"claude""#))]\n" }
        let lister = AgentWindowRemoteRowsTests.Lister(nil)
        let (m, _, log) = base.model(lister, sessions: [])
        defer { m.close() }
        var follows: [AgentWindowRemoteFollowTests.FakeFollow] = []
        m.setVisible(false)   // the client's version is asked once per showing
        m.remoteFollowVersion = { [1, 62, 0] }
        m.remoteFollowStart = { args, _, data, exit in
            let f = AgentWindowRemoteFollowTests.FakeFollow(args, data, exit)
            follows.append(f)
            return f
        }
        m.remoteAfter = { _, _ in }
        m.setVisible(true)
        let child = try XCTUnwrap(follows.last), calls = lister.calls.count
        child.send(line("working"))
        XCTAssertEqual(m.sections.map(\.title), [AgentSidebar.otherMachinesTitle])
        XCTAssertEqual(log.spawns.count, 0, "listed: nothing attaches")
        m.click(Self.api)
        XCTAssertEqual(log.spawns.count, 1, "the person's pick")
        let pane = m.layout.focused
        for (state, want, section) in [("blocked", AgentState.blocked, AgentSidebar.needsYouTitle),
                                       ("working", AgentState.working, AgentSidebar.otherMachinesTitle)] {
            child.send(line(state))
            XCTAssertEqual(m.row(Self.api)?.state, want)
            XCTAssertEqual(m.sections.map(\.title), [section], state)
            XCTAssertEqual((m.needs ?? [:]).count, state == "blocked" ? 1 : 0, state)
            XCTAssertEqual(m.selection, Self.api, state)
            XCTAssertEqual(m.layout.focused, pane, state)
            XCTAssertEqual(m.terminal.phase, .live, state)
            XCTAssertEqual(log.spawns.count, 1, "\(state): no attach")
            XCTAssertEqual(log.children.map(\.terminated), [0], "\(state): no detach")
        }
        let builds = m.sectionBuilds
        child.send(line("working"))
        XCTAssertEqual(m.sectionBuilds, builds, "the same line: no build")
        XCTAssertEqual(lister.calls.count, calls, "no list call")
        XCTAssertEqual(follows.count, 1)
    }

    // MARK: The look (only with PROSPER_RENDER_DIR set to a folder)

    func testRenderRemoteRowsForTheOperator() throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let saved = ThemeRuntime.palette
        defer { ThemeRuntime.palette = saved }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions")
        let light = ThemePalette.load(for: ThemeDescriptor(id: "test.3172.light", title: "theme-daylight", appearance: .light,
                                                           extensionID: "test.3172", jsonPath: themes.appendingPathComponent("theme-daylight/theme.json")))
        let names = ["studio.example.com": "studio", "build-machine-second-floor.example.com": "build-machine-second-floor"]
        func far(_ name: String, _ state: AgentState?, stale: Bool = false, host: String = "studio.example.com") -> AgentSidebar.Row {
            AgentSidebar.row(remote(name, host: host, state, stale: stale), names: names)
        }
        let rows = [local(.blocked, title: "api-local"), far("api", .blocked), local(.working, title: "web-local"), far("web", .working),
                    local(.idle, title: "docs-local"), far("docs", .idle), far("stale-one", nil, stale: true), far("unknown", nil),
                    far("a long session title that never fits its row", .working, host: "build-machine-second-floor.example.com"),
                    far("tools", .idle, host: "build-machine-second-floor.example.com")]
        let badged = rows.map { r -> AgentSidebar.Row in
            var r = r
            r.modelSlot = true; r.model = "Fable 9.2"; r.effort = "high"
            return r
        }
        try atScales([1]) { _ in
            let narrow = AgentWindowModel.fullSidebarWidth
            for (file, palette, list, width) in [("look-dark-rows", saved, rows, 380), ("look-light-rows", light, rows, 380),
                                                 ("look-dark-narrow", saved, rows, narrow), ("look-dark-badges", saved, badged, 420)]
                as [(String, ThemePalette, [AgentSidebar.Row], CGFloat)] {
                ThemeRuntime.palette = palette
                let view = VStack(spacing: sz(2)) {
                    ForEach(list.indices, id: \.self) { i in AgentSidebarRowView(row: list[i], selected: i == 3, number: i + 1) }
                }.padding(8).frame(width: width).background(Neon.sidebar)
                    .environment(\.colorScheme, file.contains("light") ? .light : .dark)
                let size = NSHostingView(rootView: view).fittingSize
                let (win, host) = AXTreeSupport.hosted(view, size)
                defer { win.close() }
                host.wantsLayer = true
                for _ in 0..<4 { host.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
                @MainActor func walk(_ v: NSView) {
                    if let s = v as? AgentSpinnerView, let ink = s.ink {
                        let steps = AgentSpinnerFrames.images(ink: ink, size: s.size, scale: 2)
                        s.glyphLayer.removeAllAnimations()
                        s.glyphLayer.contentsScale = 2
                        if let step = steps.dropFirst(4).first { s.glyphLayer.contents = step }
                    }
                    v.subviews.forEach(walk)
                }
                walk(host)
                let ctx = try XCTUnwrap(CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                ctx.translateBy(x: 0, y: size.height * 2)
                ctx.scaleBy(x: 2, y: -2)   // the hosting layers are flipped
                try XCTUnwrap(host.layer).render(in: ctx)
                try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(ctx.makeImage())).representation(using: .png, properties: [:]))
                    .write(to: URL(fileURLWithPath: dir).appendingPathComponent(file + ".png"))
            }
        }
    }
}
