import Combine
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel

/// #3364: Group tabs never set on this Mac: another Mac's groups turn them on. The rig is AgentIslandFarTests' (a fake follow
/// child, a bare panel never ordered in); a hidden window model stands on the same store and list. dch's config is a file
/// in the row's own folder; the settings are the XCTest store's, put back after each row.
@MainActor
final class AgentFarGroupTabsTests: XCTestCase {
    private typealias Far = AgentIslandFarTests
    private typealias K = EngineSettings.Key
    private static let keys = [K.agentIslandSidekickTabs, K.agentIslandSessionGroups, "agentIslandSessionGroupsUpdated", "agentIslandSidekickPattern",
                               "agentIslandSidekickPatternUpdated", "agentIslandDchGroupsAdoptChecked", "agentIslandSessionGroupAutoColors",
                               K.agentIslandDchGroupNames, "agentIslandOtherMacs", "agentIslandOtherMacListed", K.agentIslandHideEmptyGroups]
    private static let dch = DchCommand.Binary(path: "/fake/dch", version: [1, 305, 0])
    private let base = AgentIslandFarTests()
    private var file = ""

    private static func dropKeys() { keys.forEach { Preferences.defaults.removeObject(forKey: $0) } }

    override func setUp() async throws {
        let saved = Self.keys.map { Preferences.defaults.object(forKey: $0) }
        addTeardownBlock { @MainActor in
            for (k, v) in zip(Self.keys, saved) {
                if let v { Preferences.defaults.set(v, forKey: k) } else { Preferences.defaults.removeObject(forKey: k) }
            }
        }
        fresh(nil)
        file = tempDir("farGroupTabs").appendingPathComponent("config").path
    }

    /// The settings of a Mac with two groups of its own; `tabs` nil: never set.
    private func fresh(_ tabs: Bool?) {
        Self.dropKeys()
        (Preferences.agentIslandOtherMacs, Preferences.agentIslandOtherMacListed) = (true, true)
        Preferences.agentIslandDchGroupsAdoptChecked = true
        Preferences.agentIslandSessionGroups = [SessionGroup(id: "sk", name: "Sidekicks", pattern: "-qa"), SessionGroup(id: "ops", name: "Ops", pattern: "")]
        if let tabs { Preferences.agentIslandSidekickTabs = tabs }
    }

    // MARK: The rig

    private final class Mac {
        let r: AgentIslandFarTests.Rig, st: AgentIslandStore, m: AgentWindowModel, rec: AgentSessionGroupMoveTests.Launches
        init(_ r: AgentIslandFarTests.Rig, _ st: AgentIslandStore, _ m: AgentWindowModel, _ rec: AgentSessionGroupMoveTests.Launches) {
            (self.r, self.st, self.m, self.rec) = (r, st, m, rec)
        }
    }

    /// The island and the window on one list, with the sessions "api" and "api-qa" here, which dch puts in no group.
    private func mac() throws -> Mac {
        let (r, st) = try base.rig()
        let c = r.c, rec = AgentSessionGroupMoveTests.Launches()
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        rec.configPath = file
        rec.output = #"{"name":"api","group":"Ops","result":"ok"}"# + "\n"
        let path = file, dch = Self.dch
        c.dchConfigPath = { path }
        c.engineOwner = { _ in true }
        c.actionShim = { nil }
        c.spawnShim = { nil }
        c.controlDch = { dch }
        c.controlEnv = { ["DCH_SOCKET_DIR": $0] }
        c.runDch = { _, _, _ in nil }
        c.historyDirs = { ["/tmp/dch-test"] }
        c.readHistory = { _, _ in [] }
        c.readLiveRecords = { _ in [] }
        c.seedDirs = { [] }
        c.listSessions = { _ in [] }
        c.sessionArgvContributors = { [] }
        c.sessionEnvContributors = { [] }
        c.runner = DchActionRunner(bound: 60, launch: { _, args, _, _, onPid, onOutput in
            let (status, out) = rec.lock.withLock {
                rec.all.append(args)
                if let p = rec.configPath { rec.configs.append((try? String(contentsOfFile: p, encoding: .utf8)) ?? "") }
                return (rec.status, Data(rec.output.utf8))
            }
            onPid(4242)
            onOutput(out)
            return (status, out)
        }, signal: { _ in })
        st.controlDch = dch
        st.sort = .name
        st.sessions = here   // the launch tick's empty list waits for the first opening, and an island with no row does not open
        c.setExpanded(true)
        c.setExpanded(false)
        st.sessions = here
        XCTAssertNil(c.deferred)
        let m = AgentWindowModel(remotes: r.l)
        m.now = { AgentWindowD1Tests.now }
        m.openSession = { _ in }
        m.resume = { _ in }
        m.onVisible = { _ in }
        m.ageInterval = 3600
        m.island = { c }
        m.bind(st)
        m.setVisible(true)
        addTeardownBlock { @MainActor in m.close() }
        return Mac(r, st, m, rec)
    }

    private var here: [AgentSession] {
        ["api", "api-qa"].map {
            AgentSession(key: AgentSessionKey(dir: "/tmp/dch-test", name: $0), alias: "", activity: 1_767_000_000, state: .idle, agents: 0,
                         group: "", groupManual: "")
        }
    }

    private func say(_ x: Mac, _ line: String) throws { try XCTUnwrap(x.r.f.follows.last).send(line) }

    private static func row(_ name: String, _ group: String?, stale: Bool = false) -> String {
        Far.row(name, stale: stale, more: #","group":\#(group.map { "\"\($0)\"" } ?? "null"),"group_manual":null"#)
    }
    private static let grouped = Far.line([row("web-qa", "SIDEKICKS"), row("web", "Night"), row("docs", nil)])
    private static let bare = Far.line([row("web-qa", nil), row("web", nil), row("docs", nil)])
    private static let silent = #"{"sessions":[],"hosts":[{"host":"studio","stale":true}]}"# + "\n"

    private func window(_ x: Mac) -> [String] {
        x.m.sections.map { s in "\(s.id): " + s.rows.map { ($0.remote == nil ? "" : "@") + ($0.remote?.name ?? $0.session?.name ?? "") }.joined(separator: " ") }
    }
    /// Sessions, then each tab the opened island has (a closed one takes no list that leaves its look as it is).
    private func island(_ x: Mac) -> [String] {
        x.r.c.setExpanded(true)
        defer { x.r.c.setExpanded(false) }
        func names(_ here: [AgentSession], _ i: Int?) -> String {
            (here.map(\.name) + x.st.farPlaces.rows(i).map { "@" + $0.name }).sorted().joined(separator: " ")
        }
        return ["Sessions: " + names(x.st.split.primary, nil)] + x.st.split.shown(x.st.farPlaces).map { "\($0.group.name): " + names($0.sessions, $0.at) }
    }

    private static let shownInWindow = ["Sessions: api @docs", "group:sk: api-qa @web-qa", "group:ops: ", "farGroup:night: @web"]
    private static let shownInIsland = ["Sessions: @docs @web api", "Sidekicks: @web-qa api-qa"]
    private static let plainInWindow = ["Sessions: api api-qa @docs @web @web-qa"]
    private static let plainInIsland = ["Sessions: @docs @web @web-qa api api-qa"]

    private func config() -> String { (try? String(contentsOfFile: file, encoding: .utf8)) ?? "" }

    /// All that waits on the config queue has run.
    private func drain(_ c: AgentIslandController) {
        let done = expectation(description: "the config queue")
        c.whenDchConfigWritten { done.fulfill() }
        wait(for: [done], timeout: 60)
    }

    private func until(_ what: String, _ ok: () -> Bool) {
        let end = Date().addingTimeInterval(60)
        while !ok(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(ok(), what)
    }

    private var stored: Any? { Preferences.defaults.object(forKey: K.agentIslandSidekickTabs) }

    // MARK: The three states

    func testNeverSetAnotherMacsGroupsShowInTheWindowAndTheIsland() throws {
        let x = try mac()
        XCTAssertEqual(window(x), ["Sessions: api api-qa"], "before the first list: today's look")
        try say(x, Self.bare)
        XCTAssertEqual(window(x), Self.plainInWindow, "no group there: today's look, with groups of this Mac's own")
        XCTAssertEqual(island(x), Self.plainInIsland)
        try say(x, Self.grouped)
        XCTAssertEqual(window(x), Self.shownInWindow, "Sidekicks of both Macs is one section")
        XCTAssertEqual(island(x), Self.shownInIsland)
        XCTAssertTrue(stored == nil)
    }

    func testOffByThePersonStaysOffAndOnStaysOn() throws {
        for tabs in [false, true] {
            fresh(tabs)
            let x = try mac()
            if tabs {   // dch has the groups then, and says so itself
                x.st.sessions = x.st.sessions.map { AgentIsland.placed($0, ($0.name == "api-qa" ? "Sidekicks" : "", "")) }
            }
            try say(x, Self.grouped)
            XCTAssertEqual(window(x), tabs ? Self.shownInWindow : Self.plainInWindow, "\(tabs)")
            XCTAssertEqual(island(x), tabs ? Self.shownInIsland : Self.plainInIsland, "\(tabs)")
            try say(x, Self.bare)
            XCTAssertEqual(x.st.groupTabs, tabs)
            XCTAssertEqual(x.st.sessionGroups.count, tabs ? 2 : 0)
        }
    }

    func testTheSwitchClickedWhileTheGroupsShow() throws {
        let x = try mac()
        try say(x, Self.grouped)
        Preferences.agentIslandSidekickTabs = false
        x.r.c.rowDetailsChanged()
        XCTAssertEqual(window(x), Self.plainInWindow, "off by the person")
        try say(x, Self.bare)
        try say(x, Self.grouped)
        XCTAssertEqual(window(x), Self.plainInWindow, "the next list changes nothing")
        Preferences.agentIslandSidekickTabs = true
        x.r.c.rowDetailsChanged()
        try say(x, Self.silent)
        XCTAssertTrue(x.st.groupTabs, "on by the person: no other Mac needed")
    }

    // MARK: No jump

    func testTheGroupsStayAsLongAsThatMacsSessionsAreListed() throws {
        let x = try mac()
        try say(x, Self.grouped)
        try say(x, #"{"sessions":["# + Self.row("web-qa", "SIDEKICKS", stale: true) + #"],"hosts":[{"host":"studio","stale":true}]}"# + "\n")
        XCTAssertTrue(x.st.groupTabs, "away for a moment")
        try say(x, Self.bare)
        XCTAssertEqual(window(x), ["Sessions: api @docs @web @web-qa", "group:sk: api-qa", "group:ops: "], "its last group went, its sessions did not")
        try say(x, Far.line([]))
        XCTAssertEqual(window(x), ["Sessions: api api-qa"], "none listed any more")
        XCTAssertEqual(island(x), ["Sessions: api api-qa"])
        try say(x, Self.grouped)
        XCTAssertEqual(window(x), Self.shownInWindow, "back")
        XCTAssertTrue(stored == nil)
    }

    /// A list begun anew: its first line can come before the other Mac was heard.
    func testANewListKeepsTheGroupsUntilThatMacWasHeardOrTheWaitIsOver() throws {
        let x = try mac()
        try say(x, Self.grouped)
        func again() {
            x.r.l.unwant(.window)
            x.r.l.unwant(.island)
            x.r.l.join(x.r.c, as: .island)   // nobody wants it: it begins from nothing
            XCTAssertTrue(x.r.l.remoteSessions.isEmpty)
            x.r.l.want(.island)
        }
        again()
        try say(x, Self.silent)
        XCTAssertTrue(x.st.groupTabs, "not heard yet")
        XCTAssertEqual(x.r.f.delays.last, AgentRemoteSessions.remoteHoldFor)
        try say(x, Self.grouped)
        x.r.f.pending.last?()
        XCTAssertTrue(x.st.groupTabs, "heard in time")
        again()
        try say(x, Self.silent)
        x.r.f.pending.last?()
        XCTAssertFalse(x.st.groupTabs, "the wait is over")
        XCTAssertEqual(x.st.sessionGroups, [])
        try say(x, Self.grouped)
        XCTAssertTrue(x.st.groupTabs)
        again()
        try say(x, Far.line([]))
        XCTAssertFalse(x.st.groupTabs, "it answers and has no session, as empty as what was shown")
    }

    /// #3491: with "Sessions of other Macs" the tabs go that only another Mac turned on, and nothing brings them back by itself.
    func testTheTabsGoAtOnceWithTheSwitchOfTheOtherMacs() throws {
        let x = try mac()
        x.m.close()             // the island alone wants the list
        try say(x, Self.grouped)
        XCTAssertTrue(x.st.groupTabs)
        let stopped = try XCTUnwrap(x.r.f.follows.last), changes = tabChanges(x)
        AgentIslandPane.otherMacsToggled(false, x.r.c)
        XCTAssertFalse(x.st.groupTabs || x.r.l.hasGroups)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(x.st.sessionGroups, [])
        XCTAssertEqual(island(x), ["Sessions: api api-qa"])
        stopped.send(Self.grouped)
        XCTAssertFalse(x.st.groupTabs, "a list of before")
        XCTAssertTrue(stored == nil)

        AgentIslandPane.otherMacsToggled(true, x.r.c)
        XCTAssertFalse(x.st.groupTabs, "as at the first time: with the first list")
        try say(x, Self.grouped)
        XCTAssertTrue(x.st.groupTabs)
        XCTAssertEqual(island(x), Self.shownInIsland)
    }

    private final class Changes {
        var count = 0
        var watch: AnyCancellable?
    }
    /// Counts each time the tabs are set anew from now on, also to what they were.
    private func tabChanges(_ x: Mac) -> Changes {
        let n = Changes()
        n.watch = x.st.$sessionGroups.dropFirst().sink { [weak n] _ in n?.count += 1 }
        return n
    }

    /// #3506: an open window lists the other Macs' sessions whatever the switch says, and its tabs belong to them.
    func testAnOpenWindowKeepsTheTabsUntilItCloses() throws {
        for closes in [true, false] {   // or is hidden only
            let x = try mac()
            try say(x, Self.grouped)
            let child = try XCTUnwrap(x.r.f.follows.last), changes = tabChanges(x)
            AgentIslandPane.otherMacsToggled(false, x.r.c)
            XCTAssertEqual(window(x), Self.shownInWindow)
            child.send(Self.grouped)
            child.send(Far.line([Self.row("web-qa", "SIDEKICKS"), Self.row("web", "Night"), Self.row("docs", nil), Self.row("more", nil)]))
            child.send(Self.grouped)
            XCTAssertEqual(window(x), Self.shownInWindow, "and after the next lists")
            XCTAssertTrue(x.st.groupTabs)
            XCTAssertEqual(changes.count, 0, "nothing went and came back")
            XCTAssertEqual(child.stops, 0)

            if closes { x.m.close() } else { x.m.setVisible(false) }
            XCTAssertEqual(child.stops, 1)
            XCTAssertFalse(x.st.groupTabs || x.r.l.hasGroups)
            XCTAssertEqual(x.st.sessionGroups, [])
            XCTAssertEqual(changes.count, 1, "once")
            XCTAssertEqual(island(x), ["Sessions: api api-qa"])
            child.send(Self.grouped)
            XCTAssertFalse(x.st.groupTabs || x.r.l.hasGroups, "a list of before")
            x.r.c.followFar()   // the screen went dark, say
            XCTAssertEqual(changes.count, 1)
            XCTAssertTrue(stored == nil)
            XCTAssertEqual(config(), "")
            if !closes {
                x.m.setVisible(true)
                XCTAssertEqual(window(x), Self.plainInWindow, "shown again: as at the first time, with the first list")
                try say(x, Self.grouped)
                XCTAssertEqual(window(x), Self.shownInWindow)
            }
            AgentIslandPane.otherMacsToggled(true, x.r.c)
        }
    }

    func testTheSwitchOnAgainBeforeTheWindowClosesChangesNothing() throws {
        let x = try mac()
        try say(x, Self.grouped)
        let changes = tabChanges(x)
        AgentIslandPane.otherMacsToggled(false, x.r.c)
        AgentIslandPane.otherMacsToggled(true, x.r.c)
        try say(x, Self.grouped)
        XCTAssertEqual(window(x), Self.shownInWindow)
        XCTAssertEqual(x.r.f.follows.count, 1, "one child all along")
        x.m.close()
        XCTAssertEqual(island(x), Self.shownInIsland)
        x.r.l.unwant(.island)   // a dark screen: nobody wants the list, and the switch is on
        XCTAssertTrue(x.st.groupTabs && x.r.l.hasGroups, "what was kept stays")
        XCTAssertEqual(changes.count, 0)
    }

    /// A command that waits for a session of another Mac (sessions.wait) wants the list as a window does.
    func testAFollowerKeepsTheTabsUntilItEnds() throws {
        let x = try mac()
        try say(x, Self.grouped)
        let changes = tabChanges(x), first = x.r.l.follow {}, second = x.r.l.follow {}
        x.m.close()
        AgentIslandPane.otherMacsToggled(false, x.r.c)
        try say(x, Self.grouped)
        first()
        try say(x, Self.grouped)
        XCTAssertTrue(x.st.groupTabs)
        XCTAssertEqual(changes.count, 0)
        second()
        XCTAssertFalse(x.st.groupTabs || x.r.l.hasGroups)
        XCTAssertEqual(changes.count, 1, "once")
        try say(x, Self.grouped)
        XCTAssertFalse(x.st.groupTabs, "a list of before")
    }

    /// An older dch is asked by calls: one that was under way at the switch has nothing to say afterwards.
    func testACallOfBeforeDoesNotBringThemBack() async {
        final class Calls: @unchecked Sendable {
            private let lock = NSLock()
            private var _begun = 0, _isHeld = true, _isBack = false
            var begun: Int { lock.withLock { _begun } }
            func letGo() { lock.withLock { _isHeld = false } }
            func run(_ first: Data, _ second: Data) -> Data {
                let number = lock.withLock { _begun += 1; return _begun }
                let end = Date().addingTimeInterval(60)
                while lock.withLock({ number == 1 ? _isHeld : !_isBack }), Date() < end { usleep(1_000) }
                if number == 1 { lock.withLock { _isBack = true } } else { usleep(50_000) }     // the first one's word reaches the main thread before
                return number == 1 ? first : second
            }
        }
        let calls = Calls(), l = AgentRemoteSessions(), first = Data(Self.grouped.utf8), second = Data(Self.bare.utf8)
        var clock = 100.0
        l.remoteOffMain = true
        l.remoteClock = { clock }
        l.remoteFollowVersion = { nil }
        l.remoteRun = { _, _ in calls.run(first, second) }
        l.want(.island)
        await eventually("the call") { calls.begun == 1 }
        l.groupsStay = false
        l.unwant(.island)
        clock += 60
        l.want(.island)
        await eventually("the next call") { calls.begun == 2 }
        calls.letGo()
        await eventually("its answer") { !l.remoteSessions.isEmpty && l.speaks }
        XCTAssertEqual(l.listsTaken, 1, "the answer of before is not taken")
        XCTAssertFalse(l.hasGroups)
        l.unwant(.island)
    }

    func testTabsThatThePersonSetStayWithoutTheOtherMacs() throws {
        fresh(true)
        let x = try mac()
        try say(x, Self.grouped)
        AgentIslandPane.otherMacsToggled(false, x.r.c)
        XCTAssertTrue(x.st.groupTabs)
        XCTAssertEqual(x.st.sessionGroups.map(\.name), ["Sidekicks", "Ops"])
    }

    /// #3491: sessions.groups.list says what is shown.
    func testTheCommandSaysThatTheTabsAreShown() throws {
        let x = try mac(), was = ControlSessions.model
        defer { ControlSessions.model = was }
        ControlSessions.model = { x.m }
        func tabs() -> ControlJSON? { if case .object(let all) = ControlSessionGroups.list() { all["tabs"] } else { nil } }
        XCTAssertEqual(tabs(), .bool(false))
        try say(x, Self.grouped)
        XCTAssertEqual(tabs(), .bool(true), "shown for another Mac")
        XCTAssertTrue(stored == nil)
        Preferences.agentIslandSidekickTabs = false
        x.r.c.rowDetailsChanged()
        XCTAssertEqual(tabs(), .bool(false), "off by the person")
        Preferences.agentIslandSidekickTabs = true
        x.r.c.rowDetailsChanged()
        XCTAssertEqual(tabs(), .bool(true))
    }

    // MARK: The menus

    func testTheMenusInTheThreeStates() throws {
        let off = AgentSidebarMenuEntry.item(AgentIsland.groupTabsOffText, enabled: false, checked: nil, verb: .newGroup)
        let on = AgentSidebarMenuEntry.item(AgentIsland.newGroupLabel, enabled: true, checked: nil, verb: .newGroup)
        var farMenus: [[AgentSidebarMenuEntry]] = []
        for (tabs, line, open) in [(nil, Self.grouped, true), (nil, Self.bare, false), (false, Self.grouped, false), (true, Self.bare, true)] as [(Bool?, String, Bool)] {
            fresh(tabs)
            let x = try mac(), why = "\(String(describing: tabs)) \(open)"
            try say(x, line)
            let s = try XCTUnwrap(x.st.sessions.first)
            guard case .submenu(_, _, let items)? = AgentWindowControls.moveToGroupMenu(s, store: x.st).first else { return XCTFail(why) }
            XCTAssertEqual(items.last, open ? on : off, why)
            XCTAssertEqual(items.contains(.item("Ops", enabled: true, checked: false, verb: .moveToGroup("Ops"))), open, why)
            XCTAssertEqual(AgentWindowControls.newGroupItem(x.st), open ? on : off, why)
            XCTAssertEqual(AgentNewSession.groupChoices(x.st).map(\.name), open ? ["Sidekicks", "Ops"] : [], why)
            if line == Self.grouped {
                let row = try XCTUnwrap(x.m.sections.flatMap(\.rows).first { $0.remote?.name == "web" })
                farMenus.append(x.m.farMoveMenu(row))
            }
        }
        XCTAssertEqual(farMenus.count, 2)
        XCTAssertEqual(farMenus.first, farMenus.last, "a session of another Mac: that Mac's groups, whatever the switch here says")
    }

    // MARK: What is written

    func testShowingTheGroupsWritesNothing() throws {
        let x = try mac()
        try "sort = name\n".write(toFile: file, atomically: true, encoding: .utf8)
        let before = Self.keys.map { Preferences.defaults.object(forKey: $0) as? NSObject }
        try say(x, Self.grouped)
        try say(x, Far.line([]))
        try say(x, Self.grouped)
        drain(x.r.c)
        XCTAssertEqual(config(), "sort = name\n")
        XCTAssertEqual(Self.keys.map { Preferences.defaults.object(forKey: $0) as? NSObject }, before)
        x.r.c.syncDchConfig()   // a start, or another setting's change
        drain(x.r.c)
        XCTAssertFalse(config().contains("group ="), config())
        XCTAssertTrue(stored == nil)
    }

    func testAMoveHereGivesDchTheGroupsFirstAndTheyStay() throws {
        let x = try mac()
        try say(x, Self.grouped)
        let s = try XCTUnwrap(x.st.sessions.first)
        XCTAssertTrue(x.r.c.setGroup(s, group: "Ops"))
        until("the move ran") { x.rec.args.count == 1 && !x.r.c.runner.isBusy(s.key) }
        XCTAssertEqual(x.rec.args.last, ["--group-set", "api", "Ops", "--json"])
        let had = x.rec.lock.withLock { x.rec.configs }.last ?? ""
        XCTAssertTrue(had.contains("group = Sidekicks = -qa\ngroup = Ops =\n"), had)
        XCTAssertTrue(stored == nil, "never set until the switch is clicked")
        // Restarted, with no other Mac listed: the moved session keeps its group.
        x.r.c.dchGroupsGiven = false
        try say(x, Far.line([]))
        XCTAssertFalse(x.st.groupTabs)
        x.r.c.syncDchConfig()
        drain(x.r.c)
        XCTAssertTrue(config().contains("group = Ops =\n"), config())
        Preferences.agentIslandSidekickTabs = false
        x.r.c.syncDchConfig()
        drain(x.r.c)
        XCTAssertFalse(config().contains("group ="), "off by the person: as before")
    }

    func testNewGroupAndANewSessionInAGroupGiveThemToo() throws {
        let x = try mac()
        try say(x, Self.grouped)
        let s = try XCTUnwrap(x.st.sessions.first)
        x.m.runMove(.newGroup, s)
        x.m.newGroup?.name = "Docs"
        x.m.answerNewGroup(true)
        until("the move ran") { x.rec.args.count == 1 && !x.r.c.runner.isBusy(s.key) }
        XCTAssertEqual(x.rec.args.last, ["--group-set", "api", "Docs", "--json"])
        XCTAssertTrue((x.rec.lock.withLock { x.rec.configs }.last ?? "").contains("group = Docs =\n"))
        XCTAssertEqual(x.st.sessionGroups.map(\.name), ["Sidekicks", "Ops", "Docs"])
        XCTAssertTrue(stored == nil)

        fresh(nil)
        try? FileManager.default.removeItem(atPath: file)
        let y = try mac()
        try say(y, Self.grouped)
        XCTAssertTrue(y.r.c.spawn(in: "/tmp", command: ["claude"], name: "new", group: "Ops") != nil)
        until("the start ran") { y.rec.args.count == 1 }
        XCTAssertTrue(y.rec.args.last?.contains("--group") == true, "\(y.rec.args)")
        XCTAssertTrue((y.rec.lock.withLock { y.rec.configs }.last ?? "").contains("group = Ops =\n"))
    }

    // MARK: A list of this Mac

    /// dch says no group of its own rows then: a new list stands by the patterns too, and one put in by hand stays there.
    func testANewListOfThisMacStandsByItsPatterns() throws {
        let x = try mac()
        try say(x, Self.grouped)
        var list = here
        list.append(AgentIsland.placed(AgentSession(key: AgentSessionKey(dir: "/tmp/dch-test", name: "new-qa"), alias: "", activity: 1_767_000_000,
                                                    state: .idle, agents: 0), ("Ops", "Ops")))
        x.r.c.setExpanded(true)
        x.r.c.feed.onList?(list, [])
        XCTAssertEqual(x.st.split.groups.map { $0.sessions.map(\.name) }, [["api-qa"], ["new-qa"]])
        XCTAssertEqual(x.st.split.primary.map(\.name), ["api"])
        x.r.c.setExpanded(false)
    }

    // MARK: Settings

    func testTheSettingsRowSaysWhyGroupsShow() {
        typealias S = AgentIslandListSection
        let c = AgentIslandController()
        XCTAssertEqual(S.tabsLine(on: false, shim: nil), S.farGroupsText)
        XCTAssertEqual(S.tabsLine(on: false, shim: "Note."), "Note. " + S.farGroupsText)
        XCTAssertTrue(S.tabsLine(on: true, shim: nil) == nil, "clicked on, before it is stored")
        XCTAssertFalse(S.groupsUsed(on: false, c), "no other Mac")
        let tree = AXTreeSupport.tree(S().frame(width: sz(560)).preferredColorScheme(.dark), CGSize(width: sz(560), height: sz(1200))) { t in
            t.contains { $0.reads(S.farGroupsText) }
        }
        XCTAssertTrue(tree.contains { $0.reads(S.farGroupsText) })
        XCTAssertTrue(stored == nil, "drawn, not set")
        XCTAssertFalse(Preferences.agentIslandSidekickTabs, "read as off")
        Preferences.agentIslandSidekickTabs = false
        XCTAssertEqual(stored as? Bool, false, "an off is stored, not taken for never set")
        XCTAssertTrue(S.tabsLine(on: false, shim: nil) == nil)
        XCTAssertFalse(S.groupsUsed(on: false, c))
    }

    func testTheGroupsSettingsAreOpenWhileOtherMacsGroupsShow() throws {
        let x = try mac()
        XCTAssertFalse(AgentIslandListSection.groupsUsed(on: false, x.r.c))
        try say(x, Self.grouped)
        XCTAssertTrue(AgentIslandListSection.groupsUsed(on: false, x.r.c))
        Preferences.agentIslandSidekickTabs = false
        XCTAssertFalse(AgentIslandListSection.groupsUsed(on: false, x.r.c))
    }
}
