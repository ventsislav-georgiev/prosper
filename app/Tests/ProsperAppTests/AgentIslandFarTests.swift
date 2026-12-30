import AppKit
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel

/// #3300: the sessions of other Macs in the island. Fakes only: the list's version, child, calls, clock and delays are seams
/// (AgentWindowRemoteFollowTests.Rig), the controller's panel is bare and never ordered; no dch, no monitor, no window shown.
@MainActor
final class AgentIslandFarTests: XCTestCase {
    typealias Remote = AgentSidebar.Remote
    typealias Lister = AgentWindowRemoteRowsTests.Lister
    typealias Follows = AgentWindowRemoteFollowTests.Rig
    static let farKey = AgentSessionKey(dir: "@studio", name: "api")

    override func setUp() async throws {
        let saved = (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed, ThemeRuntime.scale)
        _ = ThemeStore.shared
        ThemeRuntime.scale = 1
        (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed) = (true, true)
        addTeardownBlock { @MainActor in
            (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed, ThemeRuntime.scale) = saved
        }
    }

    // MARK: The rig

    static func row(_ name: String, _ state: String? = "idle", host: String = "studio", activity: Int = 1_767_000_060, stale: Bool = false, more: String = "") -> String {
        #"{"name":"\#(name)","alias":"","host":"\#(host)","state":\#(state.map { "\"\($0)\"" } ?? "null"),"stale":\#(stale),"activity":\#(activity)\#(more)}"#
    }

    static func line(_ rows: [String], host: String = "studio") -> String {
        #"{"sessions":["# + rows.joined(separator: ",") + #"],"hosts":[{"host":"\#(host)","stale":false}]}"# + "\n"
    }

    static func remote(_ name: String, _ state: AgentState? = .idle, host: String = "studio", stale: Bool = false) -> Remote {
        Remote(host: host, name: name, alias: "", stale: stale, cwd: nil, state: state)
    }

    func local(_ name: String, _ state: AgentState = .idle, activity: TimeInterval = 1_767_000_000) -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: "/tmp/dch-test", name: name), alias: "", activity: activity, state: state, agents: 0)
    }

    final class Rig {
        let c: AgentIslandController, l: AgentRemoteSessions, f: Follows
        var gave: [[AgentSession]] = []
        init(_ c: AgentIslandController, _ l: AgentRemoteSessions, _ f: Follows) { (self.c, self.l, self.f) = (c, l, f) }
    }

    func rig(_ version: [Int] = [1, 305, 0], lister: Lister = .init(nil)) throws -> (r: Rig, store: AgentIslandStore) {
        let f = Follows(), l = AgentRemoteSessions()
        l.remoteRun = { args, _ in lister.run(args) }
        l.remoteHistoryRun = { _, _ in nil }
        l.remoteClock = { f.clock }
        l.remoteFollowVersion = { version }
        l.remoteFollowStart = { args, _, data, exit in
            let child = AgentWindowRemoteFollowTests.FakeFollow(args, data, exit)
            f.follows.append(child)
            return child
        }
        l.remoteAfter = { delay, work in f.delays.append(delay); f.pending.append(work) }
        let c = AgentIslandController(remotes: l), r = Rig(c, l, f)
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.after = { _, _ in }
        c.monitorClicks = { _ in nil }
        c.monitorOwnClicks = { _ in "local" }
        c.removeMonitor = { _ in }
        c.currentGeometry = { AgentIslandControllerTests.geometry }
        c.pollEvery = 3600
        c.makePoller = { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }) }
        c.onSessions = { [weak r] in if let s = $0 { r?.gave.append(s) } }
        c.orderPanelFront = { _ in }
        c.planUsage = { _, _ in nil }
        let panel = AgentIslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        let deadline = Date().addingTimeInterval(5)
        while r.gave.isEmpty, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertFalse(r.gave.isEmpty, "the launch tick applied")
        c.panel = panel
        return (r, try XCTUnwrap(c.store))
    }

    /// This Mac's rows, put in by hand. The empty list of the launch tick still waits for the first opening (`deferred`) and
    /// would take them away then: opened and closed once before.
    private func put(_ here: [AgentSession], _ r: Rig, _ st: AgentIslandStore) {
        st.sessions = here
        r.c.setExpanded(true)
        r.c.setExpanded(false)
        XCTAssertNil(r.c.deferred)
        st.sessions = here
    }

    private func window(_ remotes: AgentRemoteSessions) -> AgentWindowModel {
        let m = AgentWindowModel(remotes: remotes)
        m.now = { AgentWindowD1Tests.now }
        m.openSession = { _ in }
        m.resume = { _ in }
        m.onVisible = { _ in }
        m.ageInterval = 3600
        m.bind(AgentIslandStore(geometry: AgentWindowD1Tests.geometry))
        m.setVisible(true)
        return m
    }

    private func names(_ st: AgentIslandStore) -> [String] { st.far.rows.map(\.name) }

    /// A store of its own with these rows, counted.
    func store(_ here: [AgentSession], _ there: [Remote], groups: [SessionGroup] = [], tabs: Bool = true, blocks: Bool = false) -> AgentIslandStore {
        let st = AgentIslandStore(geometry: AgentIslandControllerTests.geometry)
        st.groupTabs = tabs
        st.agentBlocks = blocks
        st.sort = .name
        st.sessionGroups = groups
        st.sessions = here
        st.far = AgentIslandFar(rows: there, counted: true)
        return st
    }

    // MARK: When the list runs

    func testSwitchedOffWhileTheChildStartsNothingComes() throws {
        let (r, st) = try rig()
        let f = try XCTUnwrap(r.f.follows.last)
        XCTAssertEqual(r.f.follows.count, 1, "the island alone starts it")
        AgentIslandPane.otherMacsToggled(false, r.c)
        XCTAssertEqual(f.stops, 1, "at once")
        f.send(Self.line([Self.row("api", "blocked")]))
        XCTAssertEqual(names(st), [])
        XCTAssertFalse(st.showsIsland)
        r.c.wantFarAgain()
        XCTAssertEqual(r.f.follows.count, 1, "a late tick asks for nothing")
        AgentIslandPane.otherMacsToggled(true, r.c)
        XCTAssertEqual(r.f.follows.count, 2)
        try XCTUnwrap(r.f.follows.last).send(Self.line([Self.row("api", "blocked")]))
        XCTAssertEqual(names(st), ["api"])
        AgentIslandPane.otherMacsToggled(false, r.c)
        XCTAssertEqual(names(st), [], "off: the rows go too")
        XCTAssertEqual(st.summary.total, 0)
    }

    func testAChildThatEndsEarlyIsStartedAgainForTheIslandAlone() throws {
        let (r, st) = try rig()
        let line = Self.line([Self.row("api", "blocked")])
        let f = try XCTUnwrap(r.f.follows.last)
        f.send(line)
        XCTAssertEqual(st.summary.blocked, 1)
        f.exit(1)
        XCTAssertEqual(names(st), ["api"], "still drawn")
        XCTAssertEqual(st.summary.blocked, 0, "and not counted: nobody says it now")
        XCTAssertEqual(r.f.pending.count, 1)
        r.f.pending.last?()
        XCTAssertEqual(r.f.follows.count, 2)
        XCTAssertEqual(st.summary.blocked, 0, "started is not said")
        try XCTUnwrap(r.f.follows.last).send(line)
        XCTAssertEqual(st.summary.blocked, 1, "the same list again counts")
    }

    func testTheWindowClosesTheChildStaysAndTheIslandStopsIt() throws {
        let (r, st) = try rig()
        let m = window(r.l)
        XCTAssertEqual(r.f.follows.count, 1, "one child for both")
        let f = try XCTUnwrap(r.f.follows.last)
        m.setVisible(false)
        XCTAssertEqual(f.stops, 0)
        f.send(Self.line([Self.row("api", "blocked")]))
        XCTAssertEqual(st.summary.blocked, 1, "a far Needs input lights the ear with the window closed")
        r.c.extLive = false
        r.c.reload()
        XCTAssertEqual(f.stops, 1, "the island went off")
        XCTAssertTrue(r.c.store == nil)
        XCTAssertFalse(r.c.farWanted)
        m.close()
    }

    func testAfterALockTheKeptRowsAreDrawnAndCountedOnceTheNewChildSpoke() throws {
        let (r, st) = try rig()
        let line = Self.line([Self.row("api", "blocked")])
        let f = try XCTUnwrap(r.f.follows.last)
        f.send(line)
        XCTAssertTrue(st.showsIsland, "with far sessions only")
        r.c.screenChanged(.sleep)
        XCTAssertEqual(f.stops, 1, "dark: at once")
        r.c.screenChanged(.wake)
        XCTAssertEqual(r.f.follows.count, 2)
        XCTAssertEqual(names(st), ["api"], "drawn at once")
        XCTAssertEqual(st.summary.total, 0)
        XCTAssertTrue(st.showsIsland)
        XCTAssertFalse(st.isBlocked(try XCTUnwrap(st.drawnRows.first)))
        try XCTUnwrap(r.f.follows.last).send(line)
        XCTAssertEqual(st.summary.blocked, 1)
        XCTAssertEqual(st.summary.total, 1)
    }

    /// A window built while nobody wants the list empties it (AgentRemoteSessions.join). The island does not want it only
    /// while dark or switched off, and reads it anew when that ends.
    func testAWindowBuiltAnewWhileTheIslandDoesNotWantIsNoStaleIsland() throws {
        let (r, st) = try rig()
        try XCTUnwrap(r.f.follows.last).send(Self.line([Self.row("api", "blocked")]))
        r.c.screenChanged(.sleep)
        let m = window(r.l)
        XCTAssertEqual(r.l.remoteSessions.count, 0, "emptied for it")
        r.c.screenChanged(.wake)
        XCTAssertEqual(names(st), [], "not the row from before the lock")
        try XCTUnwrap(r.f.follows.last).send(Self.line([Self.row("web")]))
        XCTAssertEqual(names(st), ["web"])
        XCTAssertEqual(st.summary.total, 1)
        m.close()
    }

    func testAPersonWithOneMacRunsNoChildUntilAListNamesAnother() throws {
        Preferences.agentIslandOtherMacListed = false
        let (r, st) = try rig()
        XCTAssertEqual(r.f.follows.count, 0)
        XCTAssertFalse(r.c.farTick.due, "no work on its tick")
        r.c.screenChanged(.sleep)
        r.c.screenChanged(.wake)
        AgentIslandPane.otherMacsToggled(true, r.c)
        XCTAssertEqual(r.f.follows.count, 0)
        let m = window(r.l)
        let f = try XCTUnwrap(r.f.follows.last)
        f.send(#"{"sessions":[],"hosts":[]}"# + "\n")
        XCTAssertFalse(Preferences.agentIslandOtherMacListed)
        f.send(Self.line([Self.row("api")]))
        XCTAssertTrue(Preferences.agentIslandOtherMacListed)
        XCTAssertEqual(names(st), ["api"])
        m.close()
        XCTAssertEqual(f.stops, 0, "the island wants it from now on")
        f.send(#"{"sessions":[],"hosts":[]}"# + "\n")
        XCTAssertTrue(Preferences.agentIslandOtherMacListed, "never cleared by itself")
    }

    func testAnOlderDchIsAskedOnTheIslandsOwnTicks() throws {
        let lister = Lister(Self.line([Self.row("api", "blocked")]))
        let (r, st) = try rig([1, 61, 0], lister: lister)
        XCTAssertEqual(lister.calls.count, 1)
        XCTAssertEqual(st.summary.blocked, 1, "a call's answer counts")
        XCTAssertTrue(r.c.farTick.due)
        r.c.wantFarAgain()
        XCTAssertEqual(lister.calls.count, 1, "spaced")
        r.f.clock += AgentRemoteSessions.remoteEvery
        r.c.wantFarAgain()
        XCTAssertEqual(lister.calls.count, 2)
        r.c.screenChanged(.sleep)
        XCTAssertFalse(r.c.farTick.due)
        r.f.clock += 100
        r.c.wantFarAgain()
        XCTAssertEqual(lister.calls.count, 2)
        r.c.screenChanged(.wake)
        XCTAssertEqual(st.summary.blocked, 1)
        let follow = try rig().r
        XCTAssertFalse(follow.c.farTick.due, "a follow child: nothing on main per tick")
    }

    // MARK: What the island reads

    func testAgesWhileCollapsedPublishNothing() throws {
        let (r, st) = try rig()
        let f = try XCTUnwrap(r.f.follows.last)
        f.send(Self.line([Self.row("api"), Self.row("web")]))
        var published = 0
        let sink = st.objectWillChange.sink { published += 1 }
        defer { sink.cancel() }
        f.send(Self.line([Self.row("api", activity: 1_767_000_090), Self.row("web")]))
        XCTAssertEqual(published, 0, "an age")
        f.send(Self.line([Self.row("api", more: #","cwd":"/Users/example/api""#), Self.row("web")]))
        XCTAssertEqual(published, 0, "a folder: the collapsed island draws none")
        f.send(Self.line([Self.row("api", "blocked"), Self.row("web")]))
        XCTAssertGreaterThan(published, 0)
        r.c.setExpanded(true)
        XCTAssertEqual(st.far.rows.first?.state, .blocked)
        published = 0
        f.send(Self.line([Self.row("api", "blocked", activity: 1_767_000_120), Self.row("web")]))
        XCTAssertGreaterThan(published, 0, "open: ages are drawn")
        r.c.setExpanded(false)
        f.send(Self.line([Self.row("api", "blocked", more: #","cwd":"/Users/example/new""#), Self.row("web")]))
        r.c.setExpanded(true)
        XCTAssertEqual(st.far.rows.first?.cwd, "/Users/example/new", "an opening reads what was passed over")
    }

    func testAStaleHostIsDrawnAndNotCounted() {
        let st = store([local("api", .working)], [Self.remote("api", .blocked, stale: true), Self.remote("web", .blocked), Self.remote("tmp", nil)])
        XCTAssertEqual(st.drawnRows.count, 4)
        XCTAssertEqual(st.summary.blocked, 1, "the one that answers")
        XCTAssertEqual(st.summary.total, 3, "one with no state said is one of the total")
        st.far = AgentIslandFar(rows: [Self.remote("api", .blocked, stale: true)], counted: true)
        XCTAssertEqual(st.summary.blocked, 0)
        st.sessions = []
        XCTAssertTrue(st.showsIsland)
        st.far = AgentIslandFar(rows: [Self.remote("tmp", nil)], counted: true)
        XCTAssertTrue(AgentIsland.islandAccessibilityLabel(st.summary, history: 0).contains("1 session"),
                      AgentIsland.islandAccessibilityLabel(st.summary, history: 0))
    }

    // MARK: The one rule

    func testNoCommandForAllAndNoReaderOfSessionsMeetsAFarOne() throws {
        let (r, st) = try rig()
        put([local("api", .working)], r, st)
        let gave = r.gave.count, before = try json(st)
        try XCTUnwrap(r.f.follows.last).send(Self.line([Self.row("api", "blocked"), Self.row("web", "working")]))
        XCTAssertEqual(names(st).sorted(), ["api", "web"])
        r.c.setExpanded(true)
        XCTAssertEqual(st.sessions.map(\.key), [local("api").key])
        for global in [true, false] {
            XCTAssertFalse(st.stopTargets(global: global).stop.contains { $0.key.dir.hasPrefix("@") })
            XCTAssertEqual(st.killTargets(global: global).kill.map(\.key), [local("api").key])
            XCTAssertTrue(st.hasFar(global: global), "the question says: on this Mac")
        }
        XCTAssertFalse(st.messageTargets.contains { $0.key.dir.hasPrefix("@") })
        XCTAssertFalse(st.messageAllTargets.rows.contains { $0.key.dir.hasPrefix("@") })
        XCTAssertEqual(st.visible.map(\.key), [local("api").key], "what the cards are read for")
        XCTAssertEqual(r.gave.count, gave, "publish() gives nothing for a far row")
        XCTAssertEqual(try json(st), before, "sessions.list")
        st.sessions = []
        XCTAssertEqual(st.killTargets(global: true).kill.count, 0, "far ones alone: nothing to end")
    }

    private func json(_ st: AgentIslandStore) throws -> ControlJSON {
        let saved = (ControlSessions.model, ControlSessions.islandStore)
        defer { (ControlSessions.model, ControlSessions.islandStore) = saved }
        ControlSessions.model = { nil }
        ControlSessions.islandStore = { st }
        return try ControlSessions.list()
    }

    func testTheSameNameHereAndThereIsTwoRowsAndTwoKeys() throws {
        let st = store([local("api", .working)], [Self.remote("api", .blocked)])
        st.notices[local("api").key] = "Sent"
        var opened: [String] = []
        let v = AgentIslandView(store: st, onRow: { opened.append("here " + $0.name) }, onFar: { opened.append("\($0.host) \($0.name)") })
        XCTAssertEqual(Set(v.lines.map(\.id)), [local("api").key, Self.farKey])
        XCTAssertEqual(v.lines.count, 2)
        for l in v.lines {
            switch l {
            case .here(let r): r.open()
            case .far(let r): r.open()
            }
        }
        XCTAssertEqual(opened.sorted(), ["here api", "studio api"])
        XCTAssertTrue(st.notices[Self.farKey] == nil)
        XCTAssertEqual(AgentIslandView.farMenu.map(\.title), ["Open in Agent Sessions"])
    }

    // MARK: Order and place

    private static func inGroup(_ r: Remote, _ g: AgentSidebar.Remote.InGroup) -> Remote { var r = r; r.group = g; return r }

    func testFarRowsStandInThisMacsTabsByOneSort() {
        let ops = SessionGroup(id: "g-ops", name: "OPS", pattern: "^ops")
        let there = [Self.inGroup(Self.remote("b"), .ungrouped), Self.inGroup(Self.remote("deploy"), .named("OPS")),
                     Self.inGroup(Self.remote("d"), .named("Night")), Self.remote("ops-far")]
        let st = store([local("a"), local("c"), local("ops-1")], there, groups: [ops])
        XCTAssertEqual(st.drawnRows.map(\.title), ["a", "b", "c", "d", "ops-far"], "no tab for Night; its name's pattern is not tried on it")
        XCTAssertEqual(st.split.shown(st.farPlaces).map(\.group.name), ["OPS"])
        XCTAssertEqual(st.rowHeights.count, 5)
        st.groupTab = "g-ops"
        XCTAssertEqual(st.drawnRows.map(\.title), ["deploy", "ops-1"])
        XCTAssertEqual(st.visible.map(\.name), ["ops-1"])
        st.sessions = [local("a")]
        XCTAssertEqual(st.groupTab, "g-ops", "a far session keeps its tab")
        XCTAssertEqual(st.drawnRows.map(\.title), ["deploy"])
        XCTAssertEqual(st.killTargets(global: false).kill.map(\.name), [], "the tab has none of this Mac's")
        st.far = AgentIslandFar()
        XCTAssertTrue(st.groupTab == nil)
    }

    func testABlockStandsUnderItsAgentOfItsOwnMac() throws {
        let list = try XCTUnwrap(AgentRemoteList.parse(Data(Self.line([Self.row("web"), Self.row("api"), Self.row("run-1", "working", more: Self.block)]).utf8)))
        XCTAssertTrue(list.rows.contains { $0.block != nil }, "control: dch's word for a block")
        let st = store([local("api"), local("b")], list.rows, blocks: true)
        let drawn = st.drawnRows
        XCTAssertEqual(drawn.count, 5)
        let at = try XCTUnwrap(drawn.firstIndex { $0.block != nil })
        XCTAssertGreaterThan(at, 0)
        if at > 0 { XCTAssertEqual(drawn[at - 1].liveKey, Self.farKey) }
        XCTAssertEqual(st.farPlaces.count(nil), 3)
        st.agentBlocks = false
        st.sessionGroups = []
        XCTAssertTrue(st.drawnRows.allSatisfy { $0.block == nil }, "the preview off: ordinary rows")
    }
    private static let block = #","block":{"type":"review","title":"","beside":"api"}"#

    func testTheKeyboardsJumpGoesToTheFirstWaitingRowAsDrawn() throws {
        let (r, st) = try rig()
        st.sort = .name
        put([local("a", .idle), local("web", .blocked)], r, st)
        let f = try XCTUnwrap(r.f.follows.last)
        let line = Self.line([Self.row("api", "blocked"), Self.row("zed")])
        f.send(line)
        XCTAssertTrue(r.c.openFocused())
        XCTAssertEqual(st.focusKey, Self.farKey, "before web")
        XCTAssertEqual(AgentIslandView(store: st).lines.map(\.id.name), ["a", "api", "web", "zed"])
        r.c.setExpanded(false)
        f.exit(1)
        XCTAssertTrue(r.c.openFocused())
        XCTAssertEqual(st.focusKey, local("web").key, "a kept row says nothing of now")
    }

    // MARK: The row

    private func whole(_ r: Remote, show: AgentIslandRowDetails = .all) -> AgentIslandFarRow {
        let light = AgentSidebar.Row(id: .remote(host: r.host, name: r.name), title: r.title, state: r.state, detail: "", age: "", prs: [], remote: r)
        return AgentIslandFarRow(light: light, now: AgentIslandControllerTests.now, show: show, action: {})
    }

    func testTheRowSaysItsMacInItsWordsAndItsTooltip() throws {
        let r = Remote(host: "studio.local", name: "api", alias: "", stale: false, cwd: "/Users/example/api", state: .blocked)
        let row = whole(r)
        XCTAssertTrue(row.words.hasPrefix("api, "), row.words)
        XCTAssertTrue(row.words.contains("Needs input"), row.words)
        XCTAssertTrue(row.words.hasSuffix("On studio.local"), row.words)
        XCTAssertTrue(row.help.contains("/Users/example/api"), row.help)
        let tree = AXTreeSupport.tree(row.frame(width: 360), CGSize(width: 360, height: 60)) { $0.contains { $0.named(row.words) } }
        XCTAssertTrue(tree.contains { $0.named(row.words) }, "one element with its words")
    }

    func testPRChipsAreReadAndNeverALink() throws {
        let more = #","meta_epoch":1767000030,"meta":{"prs":{"open_total":1,"merged":3,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}]}}"#
        let list = try XCTUnwrap(AgentRemoteList.parse(Data(Self.line([Self.row("api", more: more)]).utf8)))
        let r = try XCTUnwrap(list.rows.first), row = whole(r)
        let chips = AgentIslandFarRow.chips(row.row, show: .all).chips
        XCTAssertEqual(chips.count, 1)
        XCTAssertTrue(chips.allSatisfy { $0.url == nil })
        XCTAssertEqual(store([], [r]).rowHeights, [AgentIslandGeometry.prRowHeight])
        XCTAssertEqual(NSHostingView(rootView: row.frame(width: 360)).fittingSize.height, AgentIslandGeometry.prRowHeight, accuracy: 1)
        XCTAssertEqual(NSHostingView(rootView: whole(Self.remote("web")).frame(width: 360)).fittingSize.height, AgentIslandGeometry.rowHeight, accuracy: 1)
    }

    /// sec-1 on #3300: the words of a chip come from the other Mac: nothing in them turns the line round, hides or stacks up.
    func testAPRsWordsAreCleanedAndItsNumberStays() throws {
        let bad = "evil\u{202E}owner/a\u{200B}pi" + String(repeating: "\u{0301}", count: 9) + "\u{2028}x"
        let pr = DchSessionMeta.PR(url: "no address", repo: bad, num: 7, title: "Fix\u{202E} the\u{0007} log\n" + String(repeating: "o", count: 300))
        let chip = try XCTUnwrap(AgentIsland.prChip(pr))
        for one in [chip.full, chip.cut] {
            for text in [one.label, one.title, one.fullName] {
                XCTAssertFalse(text.unicodeScalars.contains { OutsideText.isUnseen($0) }, text.debugDescription)
                XCTAssertEqual(OutsideText.capMarks(text), text)
            }
            XCTAssertTrue(one.label.hasSuffix("#7"), one.label)
            XCTAssertTrue(one.fullName.hasSuffix("#7"), one.fullName)
            XCTAssertEqual(one.title.count, AgentIsland.maxTitleChars)
        }
        XCTAssertTrue(chip.full.label.hasPrefix("a"), chip.full.label)
        XCTAssertTrue(chip.full.fullName.hasPrefix("evilowner/a"), chip.full.fullName)
        let long = try XCTUnwrap(AgentIsland.prChip(.init(url: "", repo: "o/" + String(repeating: "r", count: 400), num: 12, title: "")))
        XCTAssertTrue(long.full.label.hasSuffix("#12") && long.cut.label.hasSuffix("#12"), "a cut never takes the number")
        XCTAssertLessThan(long.full.label.count, 170)
    }

    func testTheListsHeightAndScrollCountFarRows() {
        let few = store([local("a")], []), more = store([local("a")], [Self.remote("b"), Self.remote("c")])
        few.expanded = true
        more.expanded = true
        XCTAssertEqual(more.rowHeights.count, 3)
        XCTAssertEqual(more.size.height - few.size.height, 2 * AgentIslandGeometry.rowHeight, accuracy: 0.5)
        let many = store([local("a")], (0..<40).map { Self.remote("far-\($0)") })
        XCTAssertTrue(many.geometry.listScrolls(rows: many.rowHeights, cards: 0, tabs: false))
    }

    // MARK: The click

    func testAClickOpensItInTheWindowAsItsNoticeDoes() throws {
        let (r, st) = try rig()
        try XCTUnwrap(r.f.follows.last).send(Self.line([Self.row("api", "blocked")]))
        r.c.setExpanded(true)
        let m = window(r.l)
        defer { m.close() }
        _ = AgentWindowD1Tests().fakeTerminal(m)
        let saved = (ControlSessions.model, ControlSessions.showForPerson, ControlSessions.say)
        defer { (ControlSessions.model, ControlSessions.showForPerson, ControlSessions.say) = saved }
        var shown = 0, said: [String] = []
        ControlSessions.model = { m }
        ControlSessions.showForPerson = { shown += 1; return m }
        ControlSessions.say = { said.append($0) }
        r.c.jump(far: try XCTUnwrap(st.far.rows.first))
        XCTAssertEqual(shown, 1)
        XCTAssertEqual(m.selection, .remote(host: "studio", name: "api"))
        XCTAssertFalse(st.expanded, "closed, as after a local row's")
        XCTAssertEqual(said, [])
    }

    // MARK: Pictures

    /// Skipped unless PROSPER_ISLAND_FAR_PNG_DIR names a folder: the open island with rows of both, and the ears.
    func testPictures() throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_ISLAND_FAR_PNG_DIR"].map({ URL(fileURLWithPath: $0) }) else {
            throw XCTSkip("#3300 pictures: set PROSPER_ISLAND_FAR_PNG_DIR")
        }
        let follows = Preferences.agentIslandFollowsTheme
        defer { Preferences.agentIslandFollowsTheme = follows }
        let now = Int(Date().timeIntervalSince1970)
        let more = #","model":"Opus 5.6","effort":"high","agents":2,"questions":1,"meta_epoch":1767000030,"meta":{"prs":{"open_total":1,"merged":3,"open":[{"url":"https://github.com/example/api/pull/7","title":"Add rate limits"}]}}"#
        let list = try XCTUnwrap(AgentRemoteList.parse(Data(Self.line([
            Self.row("api", "blocked", activity: now - 40), Self.row("release notes", "working", activity: now - 300, more: more),
            Self.row("a session with a rather long name that has to be cut", "idle", activity: now - 900),
            Self.row("old-box", "idle", host: "laptop", activity: now - 9000, stale: true)]).utf8)))
        for theme in [false, true] {
            Preferences.agentIslandFollowsTheme = theme
            for open in [true, false] {
                let one = AgentSession(key: local("api").key, alias: "", activity: TimeInterval(now - 60), state: .working, agents: 2)
                var two = local("web", .idle, activity: TimeInterval(now - 600))
                two.questions = 1
                let st = store([one, two], list.rows)
                st.expanded = open
                let size = st.size
                let rep = try AgentWindowD1Tests().render(AgentIslandView(store: st), size: size, dark: true, margin: 0)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: dir.appendingPathComponent("island-\(open ? "open" : "ears")-\(theme ? "theme" : "usual").png"))
            }
        }
    }
}
