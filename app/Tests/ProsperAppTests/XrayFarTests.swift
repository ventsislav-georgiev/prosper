import AppKit
import ProsperEngineKernel
import ProsperTerminal
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3288: X-ray and the header of a session of another Mac: its pull requests, a search group's click, the home folder its
/// paths are shortened by, a reference link in its terminal, the number of its todos. Beside it always a session of this Mac
/// and one of a third Mac with the same name. Fakes only: a JSON list, a recording terminal, a fake dch, windows never shown.
@MainActor
final class XrayFarTests: XCTestCase {
    typealias Lister = AgentWindowRemoteRowsTests.Lister
    typealias Remote = AgentSidebar.Remote
    typealias Group = XraySearch.Group
    private let base = AgentWindowRemoteRowsTests()

    private static let far = XrayTarget(host: "studio.local", name: "api")!, third = XrayTarget(host: "mini", name: "api")!
    private static let here = XrayTarget(name: "api", dir: AgentWindowRemoteRowsTests.dir)
    private static let farID = AgentSidebar.RowID.remote(host: "studio.local", name: "api")

    /// `prs` as dch sends them for one open list and a merged count.
    private static func meta(_ open: String, merged: Int = 3) -> String {
        #"{"prs":{"open":[\#(open)],"open_total":2,"merged":\#(merged)}}"#
    }
    private static let two = #"{"url":"https://github.com/acme/repo/pull/12","repo":"acme/repo","num":12,"title":"Fix it","ci":"fail","review":"approved"},{"url":"https://github.com/acme/web/pull/7","repo":"acme/web","num":7,"title":"Add it","ci":"pass"}"#
    private static func row(_ host: String, _ name: String = "api", meta: String? = nil, stale: Bool = false, activity: Int = 5,
                            cwd: String = "/Users/other/api") -> String {
        #"{"name":"\#(name)","alias":"","host":"\#(host)","state":"idle","stale":\#(stale),"activity":\#(activity),"cwd":"\#(cwd)""#
            + (meta.map { #","meta":\#($0)"# } ?? "") + "}"
    }
    private static func list(_ rows: String...) -> String { "[" + rows.joined(separator: ",") + "]" }
    private static let thirdRow = row("mini", meta: meta(#"{"url":"https://github.com/acme/third/pull/1","repo":"acme/third","num":1,"title":"Third"}"#, merged: 0))
    private static var both: String { list(row("studio.local", meta: meta(two)), row("studio.local", "web"), thirdRow) }

    override func setUp() async throws {
        let saved = (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale, XrayPanels.model, XrayPanels.window, XrayFarTodos.on)
        _ = ThemeStore.shared
        (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (true, 1)
        addTeardownBlock { @MainActor in
            (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale, XrayPanels.model, XrayPanels.window, XrayFarTodos.on) = saved
            XrayPanels.shared.open = [:]
        }
    }

    private struct Rig {
        let m: AgentWindowModel, lister: Lister, log: AgentWindowRemoteRowsTests.Log
        /// The next list, as the window asks for it.
        @MainActor func says(_ json: String) {
            lister.answer(json)
            log.clock += AgentWindowModel.remoteEvery
            m.refresh()
        }
    }

    private func rig(_ json: String? = nil) -> Rig {
        let lister = Lister(json ?? Self.both)
        var local = base.session("api")
        local.cwd = "/Users/example/api"
        local.meta = DchSessionMeta(openPRs: [.init(url: "https://github.com/acme/here/pull/3", repo: "acme/here", num: 3, title: "Here")])
        let (m, _, log) = base.model(lister, sessions: [local])
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        return Rig(m: m, lister: lister, log: log)
    }

    /// A panel of `target` wired to `m` as the open one of its focused pane.
    private func panel(_ target: XrayTarget, _ m: AgentWindowModel) -> XrayPanelModel {
        XrayPanels.model = { [weak m] _ in m }
        XrayPanels.window = { _ in nil }
        let p = XrayPanelModel(target: target, tab: .search)
        XrayPanels.shared.wire(p, m.layout.focused)
        return p
    }

    // MARK: R32, pull requests

    func testTheListIsALocalOnesFromTheRowsMeta() throws {
        let r = rig()
        defer { r.m.close() }
        let remote = try XCTUnwrap(r.m.farNow(Self.far))
        var twin = base.session("twin")
        twin.meta = remote.meta
        let f = XrayBottomPRs(far: remote), l = XrayBottomPRs(twin)
        XCTAssertEqual(f.lines, l.lines)
        XCTAssertEqual(f.lines?.map(\.title), l.lines?.map(\.title))
        XCTAssertEqual(f.lines?.map(\.copy), ["acme/repo#12", "acme/web#7"])
        XCTAssertEqual(f.lines?.first?.badges, [.ci(.fail), .review(.approved)])
        XCTAssertEqual(f.lines?.map(\.url?.absoluteString), ["https://github.com/acme/repo/pull/12", "https://github.com/acme/web/pull/7"])
        XCTAssertEqual([f.merged, l.merged], [3, 3])
        XCTAssertTrue(f.refresh == nil, "the Refresh is this Mac's kit's")
        XCTAssertEqual(XrayBottomPRs(far: r.m.farNow(Self.third)).lines?.map(\.copy), ["acme/third#1"], "a third Mac's own")
        XCTAssertTrue(r.m.farNow(Self.here) == nil, "this Mac's session is no far one")
        XCTAssertEqual(XrayBottomLists.session(r.m.store?.sessions ?? [], Self.here)?.meta?.openPRs.map(\.num), [3])
        XCTAssertTrue(XrayBottomLists.session(r.m.store?.sessions ?? [], Self.far) == nil, "Agents and Shells stay as they are")
    }

    func testNothingSaidNoneAndGoneEachHaveTheirWords() throws {
        let r = rig(Self.list(Self.row("studio.local"), Self.row("mini", meta: #"{"prs":{"open":[],"merged":0}}"#)))
        defer { r.m.close() }
        let silent = XrayBottomPRs(far: try XCTUnwrap(r.m.farNow(Self.far)))
        XCTAssertTrue(silent.lines == nil)
        XCTAssertEqual(silent.unknownText, XrayBottomPRs.unreported, "a local one's words")
        XCTAssertEqual(XrayBottomPRs(far: r.m.farNow(Self.third)).lines, [])
        r.says(Self.list(Self.thirdRow))
        let gone = XrayBottomPRs(far: r.m.farNow(Self.far))
        XCTAssertTrue(gone.lines == nil)
        XCTAssertEqual(gone.unknownText, XrayBottomPRs.gone)
        XCTAssertFalse(gone.unknownText.contains("not known here"))
    }

    func testAStaleRowsAreQuiet() throws {
        let r = rig(Self.list(Self.row("studio.local", meta: Self.meta(Self.two), stale: true), Self.thirdRow))
        defer { r.m.close() }
        let lines = try XCTUnwrap(XrayBottomPRs(far: r.m.farNow(Self.far)).lines)
        XCTAssertEqual(lines.map(\.quiet), [true, true])
        XCTAssertEqual(lines.map(\.label), ["Stale", "Stale"])
        XCTAssertEqual(lines.map(\.axValue), ["Stale", "Stale"])
        XCTAssertEqual(lines.first?.badges, [.ci(.fail), .review(.approved)], "what it was")
        XCTAssertEqual(XrayBottomPRs(far: r.m.farNow(Self.third)).lines?.map(\.quiet), [false])
        var here = base.session("api")
        here.meta = DchSessionMeta(openPRs: [.init(url: "", repo: "acme/here", num: 3, title: "")])
        XCTAssertEqual(XrayBottomPRs(here).lines?.map(\.axValue), [""], "a local row is as it was")
    }

    func testALinkOpensOnlyWhenItIsAPullRequestsOwn() throws {
        let odd = #"{"url":"https://example.org/acme/repo/pull/12","repo":"acme/repo","num":12,"title":"x"},{"url":"file:///Users/example/x","repo":"acme/web","num":7,"title":"y"}"#
        let r = rig(Self.list(Self.row("studio.local", meta: Self.meta(odd))))
        defer { r.m.close() }
        let lines = try XCTUnwrap(XrayBottomPRs(far: r.m.farNow(Self.far)).lines)
        XCTAssertEqual(lines.map(\.copy), ["acme/repo#12", "acme/web#7"], "listed, as a local one")
        XCTAssertEqual(lines.map { $0.url == nil }, [true, true], "and no link")

        let p = panel(Self.far, r.m)
        var opened: [String] = []
        p.openURL = { opened.append($0.absoluteString) }
        XrayBottomOpener(panel: p)(try XCTUnwrap(URL(string: "https://github.com/acme/repo/pull/12")))
        XCTAssertEqual(opened, ["https://github.com/acme/repo/pull/12"])
    }

    /// The tab as the drawer mounts it, and what a publish of the window costs.
    func testTheTabDrawsTheRowsAndAPublishThatLeavesThemAloneRunsNoListBody() throws {
        let r = rig(), pane = XrayBottomPane.shared, was = (pane.tab, Preferences.xrayBottomFraction)
        defer { r.m.close(); pane.tab = was.0; Preferences.xrayBottomFraction = was.1 }
        pane.tab = .prs
        if pane.collapsed { pane.reset() }
        var bodies = 0
        XrayBottomLists.bodyProbe = { if $0 == "prs" { bodies += 1 } }
        defer { XrayBottomLists.bodyProbe = nil }
        let ax = AXTreeSupport.axOn()
        defer { ax() }
        let store = try XCTUnwrap(r.m.store)
        let (win, host) = AXTreeSupport.hosted(XrayBottomView(target: Self.far, store: store, total: 400, alone: true, far: r.m), CGSize(width: 560, height: 400))
        defer { win.contentView = nil; win.close() }
        func reads(_ word: String) -> Bool { AXTreeSupport.poll(host) { $0.contains { $0.named(word) } }.contains { $0.named(word) } }
        func settle() { for _ in 0..<3 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() } }
        XCTAssertTrue(reads("Pull requests, 2 open"), "the tab's number")
        XCTAssertGreaterThan(bodies, 0, "drawn")
        // On a loaded Mac the first drawing comes in parts: until it stands still.
        var drawn = 0
        for _ in 0..<50 where drawn != bodies {
            drawn = bodies
            for _ in 0..<5 { settle() }
        }
        let first = bodies, calls = r.lister.calls.count
        r.says(Self.list(Self.row("studio.local", meta: Self.meta(Self.two), activity: 9), Self.thirdRow))
        settle()
        r.m.objectWillChange.send()
        settle()
        XCTAssertEqual(bodies, first, "a new age, another row gone, a bare publish: no list body")
        XCTAssertEqual(r.lister.calls.count, calls + 1, "the window's own list alone")
        r.says(Self.list(Self.row("studio.local", meta: Self.meta(#"{"url":"https://github.com/acme/repo/pull/12","repo":"acme/repo","num":12,"title":"Fix it","ci":"pass"}"#)), Self.thirdRow))
        settle()
        XCTAssertGreaterThan(bodies, first, "a new state is drawn")
        XCTAssertTrue(reads("Pull requests, 1 open"))
        r.says(Self.list(Self.thirdRow))
        XCTAssertTrue(reads(XrayBottomPRs.gone), "it left the list while the panel was open")
    }

    // MARK: R37, a search group

    private static func group(_ name: String, id: String? = nil) -> Group {
        Group(session: name, sessionID: id, lastActive: nil, hits: [], more: false)
    }

    func testAGroupOpensThatMacsSessionToTheSide() throws {
        let r = rig(Self.list(Self.row("studio.local"), Self.row("studio.local", "web"), Self.row("mini"), Self.row("mini", "web")))
        defer { r.m.close() }
        r.m.click(Self.farID)
        let p = panel(Self.far, r.m), calls = r.lister.calls.count
        XCTAssertTrue(p.openSession(Self.group("web", id: "s-1")))
        XCTAssertEqual(r.m.layout.panes.map(\.target), [.remote(host: "studio.local", name: "api"), .remote(host: "studio.local", name: "web")])
        XCTAssertEqual(r.m.selection, .remote(host: "studio.local", name: "web"))
        XCTAssertEqual(r.lister.calls.count, calls, "no call of its own")
        // The pane shows another session by now: the group is still the panel's own Mac's.
        r.m.click(.live(AgentWindowRemoteRowsTests.localKey))
        XCTAssertTrue(p.openSession(Self.group("api")))
        XCTAssertEqual(r.m.selection, Self.farID)
    }

    func testAGroupThatIsNotListedThereOpensNothing() {
        let r = rig(Self.list(Self.row("studio.local"), Self.row("mini"), Self.row("mini", "web")))
        defer { r.m.close() }
        r.m.click(Self.farID)
        let p = panel(Self.far, r.m), was = r.m.layout
        XCTAssertFalse(p.openSession(Self.group("web")), "a third Mac's")
        r.says(Self.list(Self.row("mini"), Self.row("mini", "web")))
        let after = r.m.selection
        XCTAssertFalse(p.openSession(Self.group("api")), "this Mac's and a third one's namesake")
        XCTAssertEqual(r.m.selection, after)
        XCTAssertEqual(r.m.layout.panes.count, was.panes.count)
    }

    /// An id of a record that ended on that Mac is the record's; the live session that took its name is another.
    func testAnEndedSessionsIDIsNeverTheLiveNamesake() throws {
        let live = AgentSidebar.row(Remote(host: "studio.local", name: "web", alias: "", stale: false, cwd: nil))
        func ended(_ host: String) throws -> AgentSidebar.Row {
            let json = #"[{"name":"web","host":"\#(host)","file":"web.1.json","agent":{"kind":"claude","session_id":"s-9"}}]"#
            var row = AgentSidebar.row(try XCTUnwrap(AgentSidebar.parseRemoteHistory(Data(json.utf8))?.first).record, now: 0)
            row.host = host
            return row
        }
        let there = try ended("studio.local"), other = try ended("mini")
        guard there.record?.agent?.sessionID == "s-9" else { return XCTFail("control: the record's id") }
        XCTAssertTrue(XraySearch.row(Self.group("web", id: "s-9"), on: "studio.local", in: [live, there]) == there.id)
        XCTAssertTrue(XraySearch.row(Self.group("web", id: "s-9"), on: "studio.local", in: [other, live]) == live.id, "a third Mac's record")
        XCTAssertTrue(XraySearch.row(Self.group("web", id: "s-1"), on: "studio.local", in: [there, live]) == live.id)
    }

    // MARK: R38, the home folder

    func testTheHomeIsReadOffTheFolder() {
        for (folder, home) in [("/Users/other/api", "/Users/other"), ("/Users/other", "/Users/other"), ("/home/dev/x/y", "/home/dev"),
                               ("/root", "/root"), ("/root/x", "/root")] {
            XCTAssertEqual(XrayTarget.home(ofFolder: folder), home, folder)
        }
        for folder in ["", "/", "/Users", "/Users/", "/Users//api", "/Users/Shared/api", "/Users/../x", "/Users/a/../b", "/Users/./x", "Users/other/api",
                       "other", "~/api", "/opt/api", "/rooted", "/Users/oth\u{1B}er/api", "/Users/other/a\npi", "/Users/ot\u{202E}her"] {
            XCTAssertTrue(XrayTarget.home(ofFolder: folder) == nil, folder.debugDescription)
        }
    }

    func testAFarPanelsPathsAreShortenedByItsOwnHome() throws {
        let r = rig()
        defer { r.m.close() }
        let p = panel(Self.far, r.m), mine = NSHomeDirectory()
        XCTAssertEqual(p.home, "/Users/other", "its pane need not be the selected one")
        XCTAssertEqual(XrayMemoryRow.shortPath("/Users/other/.claude/CLAUDE.md", home: p.home, cwd: nil), "~/.claude/CLAUDE.md")
        XCTAssertEqual(XrayMemoryRow.shortPath(mine + "/x.md", home: p.home, cwd: nil), mine + "/x.md", "this Mac's home is no home there")
        XCTAssertEqual(panel(Self.here, r.m).home, mine, "a local one as before")
        r.says(Self.list(Self.row("studio.local", cwd: mine + "/api"), Self.thirdRow))
        XCTAssertEqual(p.home, mine.hasPrefix("/Users/") ? mine : p.home, "the same user name there: as today")
        for cwd in ["", "api", "/Users"] {
            r.says(Self.list(Self.row("studio.local", cwd: cwd), Self.thirdRow))
            XCTAssertEqual(p.home, "", "\(cwd): the path in full")
        }
        XCTAssertEqual(XrayMemoryRow.shortPath("/Users/other/x.md", home: "", cwd: nil), "/Users/other/x.md")
        r.says(Self.list(Self.thirdRow))
        XCTAssertEqual(p.home, "", "no longer listed; never the third Mac's")
    }

    // MARK: R39, a reference link

    func testAReferenceLinkOpensTheCardOfThatSessionByItsOwnRefs() async throws {
        let marks = XrayRemoteMarksTests()
        let old = XrayPanels.probed
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 99, 0])
        defer { XrayPanels.probed = old }
        try await marks.withSeams { fake in
            let r = marks.rig()
            let (w, m) = marks.windowed(r)
            withExtendedLifetime((w, m)) {
                let pane = m.layout.focused, panel = XrayPanelModel(target: marks.target, tab: .refs)
                XrayPanels.shared.open[pane] = panel
                defer { XrayPanels.shared.open[pane] = nil; r.t.attach(nil) }
                var others: [String] = []
                r.t.openURL = { others.append("\($0)") }
                r.t.showFile = { others.append("\($0)") }
                r.t.open("prosper-xray://ref?k=issue%3A%2312")
                XCTAssertTrue(panel.refCard == nil, "its references are not read yet")
                fake.send(fake.args.count, XrayGridMarksTests.snapshot())
                for bad in ["prosper-xray://ref?k=issue%3A%2399", "prosper-xray://card?k=issue%3A%2312", "prosper-xray://ref?k=issue%3A%2312&x=1", "prosper-xray://ref?k="] {
                    r.t.open(bad)
                    XCTAssertTrue(panel.refCard == nil, bad)
                }
                for key in [AgentSessionKey(dir: "/Users/example/dch", name: "api"), AgentSessionKey(dir: "@mini", name: "api")] {
                    XrayRefLink.openTerminalLink(URL(string: "prosper-xray://ref?k=issue%3A%2312")!, w, key: key)
                    XCTAssertTrue(panel.refCard == nil, "\(key.dir): another session of that name")
                }
                r.t.open("prosper-xray://ref?k=issue%3A%2312")
                XCTAssertEqual(panel.refCard?.key, "issue:#12")
                XCTAssertEqual(others, [])
            }
        }
    }

    // MARK: R40, the number of todos

    private func tasks(_ s: [XrayTasks.Status], partial: Bool = false, schema: Int? = 1) -> XrayTasks {
        XrayTasks(schema: schema, source: "claude", sessionTitle: nil, partial: partial, headerWarn: nil, doneWarn: nil, droppedCount: 0,
                  skippedLines: 0, tasks: s.enumerated().map { .init(id: "\($0.offset)", title: "t", status: $0.element, label: "", blockedBy: []) })
    }

    private func remote(_ host: String = "studio.local", stale: Bool = false) -> Remote {
        Remote(host: host, name: "api", alias: "", stale: stale, cwd: nil)
    }

    func testTheNumberIsAWholeListsAsALocalChips() {
        XrayFarTodos.on = { true }
        let c = XrayFarTodos()
        c.took(Self.far, tasks([.done, .active, .pending, .dropped]))
        XCTAssertEqual(c.shown(remote())?.label, "Todos 1/3")
        XCTAssertTrue(c.shown(remote("mini")) == nil, "a third Mac's")
        XCTAssertTrue(c.shown(remote(stale: true)) == nil, "it was of then")
        c.took(Self.here, tasks([.active]))
        XCTAssertEqual(c.counts.count, 1, "this Mac's sessions are not told")
        for none in [tasks([.active], partial: true), tasks([.active], schema: 2), tasks([.done]), tasks([]), nil] {
            c.took(Self.far, tasks([.active]))
            XCTAssertNotNil(c.shown(remote()))
            c.took(Self.far, none)
            XCTAssertTrue(c.shown(remote()) == nil)
        }
        for i in 0...XrayFarTodos.limit { c.took(XrayTarget(host: "h\(i)", name: "api")!, tasks([.active])) }
        XCTAssertEqual(c.counts.count, XrayFarTodos.limit)
        XCTAssertTrue(c.counts[XrayTarget(host: "h0", name: "api")!] == nil, "the oldest goes")
    }

    func testASessionThatLeavesItsListLosesItsNumber() {
        XrayFarTodos.on = { true }
        let c = XrayFarTodos()
        for t in [Self.far, Self.third] { c.took(t, tasks([.active])) }
        c.listed([], hosts: [])
        c.listed([], hosts: [.init(host: "studio.local", stale: true, groups: nil)])
        XCTAssertEqual(c.counts.count, 2, "a Mac that has not answered says nothing")
        c.listed([remote("mini")], hosts: [.init(host: "studio.local", stale: false, groups: nil)])
        XCTAssertEqual(Array(c.counts.keys), [Self.third])
    }

    /// The panel's own read and the follow tell it; the header asks nothing.
    func testTheHeaderShowsWhatXrayReadAndStartsNoCall() async throws {
        XrayFarTodos.on = { true }
        let chip = XrayRemoteChipTests(), fake = XrayPanelTasksTests.FakeRun()
        let target = XrayTarget(host: "example-host", name: "api")!
        defer { XrayFarTodos.shared.took(target, nil) }
        XCTAssertTrue(XrayFarTodos.shared.counts[target] == nil, "control")
        try await chip.withSeams([1, 78, 0], fake) {
            try await chip.window { win, m in
                let r = try XCTUnwrap(m.selectedRow?.remote), row = try XCTUnwrap(m.selectedRow)
                @MainActor func names(_ remote: Remote) -> [String] {
                    let ax = AXTreeSupport.axOn()
                    defer { ax() }
                    let (w, host) = AXTreeSupport.hosted(AgentRemoteHeader(row: row, remote: remote, pane: UUID()).frame(width: 700), CGSize(width: 700, height: 60))
                    defer { w.contentView = nil; w.close() }
                    return AXTreeSupport.poll(host) { $0.contains { $0.label.contains(AgentRemoteHeader.todosOpens) } }.filter { !$0.ignored }
                        .map(\.label).filter { $0.contains(AgentRemoteHeader.todosOpens) }
                }
                XCTAssertEqual(Set(names(r)), [AgentRemoteHeader.todosOpens], "not read: no number")
                XCTAssertEqual(fake.calls.count, 0, "and nothing is read for it")
                AgentRemoteHeader.todosTapped(in: win, clear: {}) { XCTFail("a Tasks tab: no reason") }
                await XrayPanels.shared.open[m.layout.focused]?.reading?.value
                let calls = fake.calls.count
                XCTAssertEqual(Set(names(r)), ["Todos 1/4, " + AgentRemoteHeader.todosOpens])
                XCTAssertEqual(Set(names(r.asStale)), [AgentRemoteHeader.todosOpens])
                XCTAssertEqual(fake.calls.count, calls, "drawing it reads nothing")
            }
        }
    }

    func testTheFollowTellsTheNumberToo() async throws {
        XrayFarTodos.on = { true }
        let marks = XrayRemoteMarksTests(), old = XrayPanels.probed, okay = XrayPanels.followTasksOK
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 99, 0])
        XrayPanels.followTasksOK = { true }
        defer { XrayPanels.probed = old; XrayPanels.followTasksOK = okay; XrayFarTodos.shared.took(marks.target, nil) }
        try await marks.withSeams { fake in
            let f = try XCTUnwrap(XrayPanels.shared.follows.attach(marks.target, dch: "/fake/dch"))
            let lines = [XrayPanelTasksTests.header] + XrayPanelTasksTests.rows + [XrayPanelTasksTests.done]
            fake.send(1, XrayGridMarksTests.snapshot())
            for l in lines { fake.send(1, l) }
            XCTAssertNotNil(f.state?.tasks, "control: the block landed")
            XCTAssertEqual(XrayFarTodos.shared.counts[marks.target]?.label, "Todos 1/4")
        }
    }

    /// The hidden measure of the title line keeps the room the button takes, at every size.
    func testTheTitleLineMakesRoomForTheNumber() {
        XrayFarTodos.on = { true }
        defer { XrayFarTodos.shared.took(Self.far, nil) }
        for scale: CGFloat in [0.7, 1, 1.4] {
            ThemeRuntime.scale = scale
            XrayFarTodos.shared.took(Self.far, nil)
            XCTAssertEqual(NSHostingView(rootView: AgentFarTodosRoom(remote: remote())).fittingSize.width, sz(14), accuracy: 1)
            XrayFarTodos.shared.took(Self.far, tasks(Array(repeating: .done, count: 88) + Array(repeating: .active, count: 40)))
            let room = NSHostingView(rootView: AgentFarTodosRoom(remote: remote())).fittingSize.width
            let face = NSHostingView(rootView: AgentFarTodosFace(count: XrayFarTodos.shared.shown(remote()))).fittingSize.width
            XCTAssertGreaterThan(face, sz(50))
            XCTAssertGreaterThanOrEqual(room, face)
        }
    }
}
