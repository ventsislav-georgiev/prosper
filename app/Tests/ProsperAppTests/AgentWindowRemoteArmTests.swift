import AppKit
@testable import ProsperEngineKernel
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #1330 (R836-q1): a remote attach takes the session from the device holding it (dch exit 5 there), so it starts only
/// from the human: a click, ⌘J, Return, Attach or Reconnect (#3178: never a step through the list). A window show, a restored target, a row dropped and
/// listed again or the New session form closing shows the Attach card instead. (R836-q2): host, name and alias are
/// outside text, drawn through OutsideText.shown; argv keeps them raw. Fakes only (AgentWindowRemoteRowsTests' model:
/// a fake remote list, a recording spawn); no dch, no host, no window shown.
final class AgentWindowRemoteArmTests: XCTestCase {
    typealias Lister = AgentWindowRemoteRowsTests.Lister
    let rows = Rows()
    static let wideArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)

    /// #1477 b3: AgentWindowRemoteRowsTests' model with every pane terminal on its recorders. With splits on each pane has
    /// its own controller (made on first need), so a layout's new pane would otherwise get one that never spawns a fake.
    struct Rows {
        let base = AgentWindowRemoteRowsTests()
        @MainActor func session(_ name: String, _ state: AgentState = .idle) -> AgentSession { base.session(name, state) }
        @MainActor func spin(until done: () -> Bool) { base.spin(until: done) }
        @MainActor
        func model(_ lister: Lister, sessions: [AgentSession],
                   layouts: UserDefaults? = nil) -> (AgentWindowModel, AgentIslandStore, AgentWindowRemoteRowsTests.Log) {
            let (m, store, log) = base.model(lister, sessions: sessions, layouts: layouts)
            let first = m.terminal
            m.paneAfter = { _, _ in }   // an unfocused pane's rest is never run here
            m.makeTerminal = {
                let t = AgentTerminalController()
                t.request = first.request
                t.spawn = first.spawn
                t.makeScreen = { [weak t] events in
                    if let t, let g = t.grid { t.gridChanged(cols: g.cols, rows: g.rows, generation: t.generation) }
                    return AgentTerminalTests.FakeScreen(events)
                }
                t.after = { _, _ in }
                t.clientVersion = first.clientVersion
                t.gridChanged(cols: 80, rows: 24)
                return t
            }
            return (m, store, log)
        }
    }
    static let api = AgentSidebar.RowID.remote(host: "host-a", name: "api")
    static let apiKey = AgentTerminalSpawn.remoteKey(host: "host-a", name: "api")
    static let apiArgs = ["-E", "--host", "host-a", "-a", "api", "--scrollback", "2000"]

    // MARK: (a) hide and show

    @MainActor
    func testShowingTheWindowAgainShowsAttachAndNeverAttachesARemoteRow() throws {
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [])
        defer { m.close() }
        m.click(Self.api)
        XCTAssertEqual(log.spawns.count, 1)
        XCTAssertEqual(log.spawns.last?.args, Self.apiArgs)
        m.setVisible(false)
        XCTAssertEqual(log.children.last?.terminated, 1, "hidden: detached")
        m.setVisible(true)
        XCTAssertEqual(log.spawns.count, 1, "a show never takes the session from the other device")
        XCTAssertEqual(m.terminal.held, Self.apiKey, "the card with Attach")
        XCTAssertEqual(m.terminal.phase, .idle)
        XCTAssertTrue(m.terminal.screen == nil)
        // Another refresh keeps it held.
        m.refresh()
        XCTAssertEqual(log.spawns.count, 1)
        // Attach: exactly one.
        m.terminal.attachHeld()
        XCTAssertEqual(log.spawns.count, 2)
        XCTAssertEqual(log.spawns.last?.args, Self.apiArgs)
        XCTAssertTrue(m.terminal.held == nil)
        m.refresh()
        XCTAssertEqual(log.spawns.count, 2, "the next refresh keeps the one attach")
    }

    // MARK: (c) dropped and listed again

    @MainActor
    func testARemoteRowDroppedAndListedAgainNeverAttachesByItself() throws {
        let lister = Lister(AgentWindowRemoteRowsTests.fixture)
        let (m, _, log) = rows.model(lister, sessions: [])
        defer { m.close() }
        m.click(Self.api)
        XCTAssertEqual(log.spawns.count, 1)
        // host-a goes (offline past its stale minutes), then comes back.
        lister.answer(#"[{"name":"build","alias":"","host":"host-b","state":"idle","stale":false,"cwd":null}]"#)
        log.clock += AgentWindowModel.remoteEvery
        m.refresh()
        XCTAssertTrue(m.row(Self.api) == nil)
        XCTAssertEqual(log.children.last?.terminated, 1)
        lister.answer(AgentWindowRemoteRowsTests.fixture)
        log.clock += AgentWindowModel.remoteEvery
        m.refresh()
        XCTAssertTrue(m.row(Self.api) != nil)
        XCTAssertEqual(log.spawns.count, 1, "a re-listed row never takes the session by itself")
        XCTAssertEqual(m.terminal.held, Self.apiKey)
        m.click(Self.api)
        XCTAssertEqual(log.spawns.count, 2, "a click: exactly one")
    }

    // MARK: (b) a restored layout's remote target

    @MainActor
    func testARestoredRemoteTargetWaitsForAClick() throws {
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [])
        defer { m.close() }
        m.adopt(PaneLayout.single(.remote(host: "host-a", name: "api")))
        XCTAssertEqual(log.spawns.count, 0, "a restored target never attaches")
        XCTAssertEqual(m.terminal.held, Self.apiKey)
        m.refresh()
        XCTAssertEqual(m.selection, Self.api)
        XCTAssertEqual(log.spawns.count, 0)
        m.click(Self.api)
        XCTAssertEqual(log.spawns.count, 1)
        XCTAssertEqual(log.spawns.last?.args, Self.apiArgs)
    }

    /// #1477 b3: the same in a split: the remote target in the unfocused pane, a local session focused. A click on the
    /// remote row focuses its pane (rule 1) and starts exactly one attach, in that pane's terminal.
    @MainActor
    func testARestoredRemoteTargetInAnUnfocusedPaneWaitsForAClick() throws {
        XCTAssertTrue(AgentPaneLayout.splitsEnabled)
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [rows.session("web")])
        defer { m.close() }
        m.paneArea = Self.wideArea
        let local = Pane(id: UUID(), target: .session(dir: AgentWindowRemoteRowsTests.dir, name: "web"))
        let remote = Pane(id: UUID(), target: .remote(host: "host-a", name: "api"))
        m.adopt(PaneLayout(id: UUID(), name: nil, tree: .split(.columns, ratio: 0.5, .leaf(local), .leaf(remote)),
                           focused: local.id, zoomed: nil))
        m.refresh()
        let n = log.spawns.count   // the focused local "web" may have attached
        XCTAssertFalse(log.spawns.contains { $0.args == Self.apiArgs }, "a restored target never attaches")
        m.click(Self.api)
        XCTAssertEqual(m.layout.focused, remote.id, "the click focuses the remote target's pane")
        XCTAssertEqual(log.spawns.count, n + 1, "a click: exactly one attach")
        XCTAssertEqual(log.spawns.last?.args, Self.apiArgs)
        XCTAssertEqual(m.terminal.key, Self.apiKey, "in the focused pane's own terminal")
        m.refresh()
        XCTAssertEqual(log.spawns.count, n + 1, "the next refresh keeps the one attach")
    }

    // MARK: (d) the New session form closing over it

    @MainActor
    func testClosingTheNewSessionFormOverARemoteRowNeverAttaches() throws {
        let pref = "agentIslandNewSessionCommand"
        let saved = Preferences.defaults.object(forKey: pref)
        defer { Preferences.defaults.set(saved, forKey: pref) }
        Preferences.agentIslandNewSessionCommand = "claude"
        let (m, store, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [rows.session("web")])
        defer { m.close() }
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 74, 0])
        let island = AgentIslandController()
        island.chooseFolder = { _ in XCTFail("no chooser here") }
        m.island = { island }
        m.home = "/Users/example"
        m.click(Self.api)
        XCTAssertEqual(log.spawns.last?.args, Self.apiArgs)
        let n = log.spawns.count   // the first fill may have attached the local "web" before
        m.openNewSession()
        XCTAssertTrue(m.newSession != nil)
        XCTAssertEqual(log.children.last?.terminated, 1, "the form covers the pane: detached")
        m.cancelNewSession()
        XCTAssertEqual(log.spawns.count, n, "closing the form never takes the session")
        XCTAssertEqual(m.terminal.held, Self.apiKey)
    }

    // MARK: a step, Return and Reconnect

    @MainActor
    func testAStepAttachesNothingAndReturnAndReconnectEachStartExactlyOneAttach() throws {
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [])
        defer { m.close() }
        XCTAssertTrue(m.selection == nil)
        m.move(1)   // from none: the first row, host-a's api
        XCTAssertEqual(m.selection, Self.api)
        XCTAssertEqual(log.spawns.count, 0, "#3178: a step only shows it")
        XCTAssertEqual(m.terminal.held, Self.apiKey)
        XCTAssertTrue(AgentsNSWindow.handle(key(36), m), "Return in the sidebar")
        XCTAssertEqual(log.spawns.count, 1)
        log.ios.last?.exit(1)
        rows.spin { m.terminal.phase != .live }
        XCTAssertEqual(m.terminal.phase, .failed("Lost the connection to host-a"))
        m.refresh()
        XCTAssertEqual(log.spawns.count, 1, "#896: a re-list never retries; the backoff does (this rig's clock never runs)")
        m.terminal.retry()   // Reconnect
        XCTAssertEqual(log.spawns.count, 2)
    }

    // MARK: R836-q2: shown through OutsideText, argv raw

    @MainActor
    func testRemoteHostNameAndAliasAreShownThroughOutsideTextAndArgvKeepsThemRaw() throws {
        // A right-to-left override in the host, five combining acute accents on the alias (dch \u-escapes them in
        // its JSON; they decode back).
        let json = #"""
        [{"name":"api","alias":"qa\u0301\u0301\u0301\u0301\u0301","host":"host-\u202ea","state":"idle","stale":false,"cwd":null}]
        """#
        let rawHost = "host-\u{202E}a"
        let (m, _, log) = rows.model(Lister(json), sessions: [])
        defer { m.close() }
        let id = AgentSidebar.RowID.remote(host: rawHost, name: "api")
        let row = try XCTUnwrap(m.row(id), "the id keeps the raw host")
        XCTAssertEqual(row.title, "qa\u{301}\u{301}\u{301}", "marks capped at three")
        XCTAssertEqual(row.remote?.host, rawHost)
        XCTAssertEqual(AgentSidebarRowView.hostLabel(rawHost), "host-a", "the override dropped from the host label")
        m.click(id)
        XCTAssertEqual(log.spawns.last?.args, ["-E", "--host", rawHost, "-a", "api", "--scrollback", "2000"],
                       "argv carries the raw host")
        log.ios.last?.exit(4)
        rows.spin { m.terminal.phase != .live }
        XCTAssertEqual(m.terminal.phase, .failed("host-a refused the attach"), "the card's host shown, not raw")
        // #1324's remote History row title.
        let history = #"""
        [{"name":"docs","alias":"d\u202eocs","cwd":"/Users/example/docs","ended":1799999500,"end":"stopped","file":"docs","host":"host-a","stale":false}]
        """#
        let rec = try XCTUnwrap(AgentSidebar.parseRemoteHistory(Data(history.utf8))?.first)
        XCTAssertEqual(AgentSidebar.row(rec.record, now: AgentWindowD1Tests.now, stale: false, action: nil).title, "docs")
    }

    /// R1330-s1: the failed Resume text of a remote record holds the remote name and another machine's dch text.
    @MainActor
    func testARemoteRowsFailedResumeDetailIsShownThroughOutsideText() throws {
        let history = #"""
        [{"name":"do\u202ecs","alias":"","cwd":"/Users/example/docs","ended":1799999500,"end":"exit 1","file":"docs","host":"host-a","stale":false}]
        """#
        let rec = try XCTUnwrap(AgentSidebar.parseRemoteHistory(Data(history.utf8))?.first)
        let failed = "dch: do\u{202E}cs: no such file\u{202E}"
        let row = AgentSidebar.row(rec.record, now: AgentWindowD1Tests.now, stale: false, action: failed)
        XCTAssertEqual(row.detail, "dch: docs: no such file", "the override dropped from the detail")
        // The stored text (what the pane's refusal line draws) is the shown text.
        let (m, _, _) = rows.model(Lister("[]"), sessions: [])
        defer { m.close() }
        let res = AgentIsland.actionResult(status: 1, output: Data("dch: do\u{202E}cs: boom\u{202E}\n".utf8))
        let raw = AgentIsland.rowText(res, name: "docs", .resume)
        XCTAssertTrue(raw.contains("\u{202E}"), "the fake result carries the override: \(raw.count)")
        m.remoteResumed(rec.record.id, name: "docs", arg: "docs", res)
        XCTAssertEqual(m.remoteResumeText[rec.record.id], OutsideText.shown(raw))
        XCTAssertTrue(m.remoteResumeText[rec.record.id]?.contains("\u{202E}") == false)
    }

    /// #2813: a cancelled remote Resume names the limit that ended it (its silence limit is 11 minutes, not the local 5),
    /// or the result the host gave before.
    @MainActor
    func testACancelledRemoteResumeNamesItsOwnLimitOrItsResult() throws {
        let history = #"""
        [{"name":"docs","alias":"","cwd":"/Users/example/docs","ended":1799999500,"end":"exit 1","file":"docs","host":"host-a","stale":false}]
        """#
        let rec = try XCTUnwrap(AgentSidebar.parseRemoteHistory(Data(history.utf8))?.first)
        let (m, _, _) = rows.model(Lister("[]"), sessions: [])
        defer { m.close() }
        func text(_ cause: DchCancelCause, _ out: String = "") -> String? {
            var res = AgentIsland.actionResult(status: 143, output: Data(out.utf8), stopped: true)
            res.cancelledBy = cause
            m.remoteResumed(rec.record.id, name: "docs", arg: "docs.json", res)
            return m.remoteResumeText[rec.record.id]
        }
        XCTAssertEqual(text(.silence(AgentWindowModel.remoteReviveBound)), "Resume cancelled: no answer in 11m")
        XCTAssertEqual(text(.ceiling(DchActionRunner.ceiling)), "Resume cancelled after 1 h")
        XCTAssertEqual(text(.ceiling(DchActionRunner.ceiling), #"{"name":"docs.json","result":"ok","reason":"","detail":"","session_id":""}"# + "\n"),
                       "Resumed")
    }

    // MARK: #902 remote panes in splits (spec 15 C; 11.2's remote column, 11.3, R2.4, R6.4, R6.11)

    /// #902: the local "web" focused, the listed remote "api" beside it (a restored layout: nothing picked).
    @MainActor
    func remoteSplit(_ m: AgentWindowModel) -> (local: Pane, remote: Pane) {
        m.paneArea = Self.wideArea
        let local = Pane(id: UUID(), target: .session(dir: AgentWindowRemoteRowsTests.dir, name: "web"))
        let remote = Pane(id: UUID(), target: .remote(host: "host-a", name: "api"))
        m.adopt(PaneLayout(id: UUID(), name: nil, tree: .split(.columns, ratio: 0.5, .leaf(local), .leaf(remote)),
                           focused: local.id, zoomed: nil))
        m.refresh()
        return (local, remote)
    }

    /// Attaches to host-a's "api" (the local panes' spawns are not counted).
    @MainActor
    func apiSpawns(_ log: AgentWindowRemoteRowsTests.Log) -> Int { log.spawns.filter { $0.args == Self.apiArgs }.count }

    /// 11.2 "visible, shown, unfocused" (R2.4): a listed remote pane nobody picked is the remote session with Connect, never
    /// "isn't running" and never an attach; a re-show and an unzoom: 0 more.
    @MainActor
    func testAnUnfocusedRemotePaneShowsConnectAndNeverAttachesByItself() throws {
        XCTAssertTrue(AgentPaneLayout.splitsEnabled)
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [rows.session("web")])
        defer { m.close() }
        let (_, remote) = remoteSplit(m)
        XCTAssertEqual(m.paneRemote(remote.id)?.name, "api", "the listed remote session draws, not a placeholder")
        XCTAssertTrue(m.connectPanes.contains(remote.id), "Connect")
        XCTAssertEqual(apiSpawns(log), 0)
        m.setVisible(false)
        m.setVisible(true)
        m.refresh()
        XCTAssertEqual(apiSpawns(log), 0, "a re-show: 0")
        XCTAssertTrue(m.connectPanes.contains(remote.id))
        m.adopt(m.layout.toggleZoom())   // the local pane zoomed: the remote one hidden
        XCTAssertFalse(m.connectPanes.contains(remote.id), "hidden: no card")
        m.adopt(m.layout.toggleZoom())
        XCTAssertEqual(apiSpawns(log), 0, "an unzoom: 0")
        XCTAssertTrue(m.connectPanes.contains(remote.id))
    }

    /// 11.2: a plain focus of a restored remote pane keeps #1330's Attach card; Connect is the human's pick: exactly one
    /// attach, in that pane's own terminal. R6.4's remote part: dch leaves a remote row's size out, so no Fit here chip.
    @MainActor
    func testConnectOnAnUnfocusedRemotePaneAttachesItExactlyOnce() throws {
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [rows.session("web")])
        defer { m.close() }
        let (local, remote) = remoteSplit(m)
        m.focusPane(remote.id)
        XCTAssertEqual(apiSpawns(log), 0, "a focus alone: the Attach card (#1330)")
        XCTAssertEqual(m.terminal.held, Self.apiKey)
        m.focusPane(local.id)
        XCTAssertEqual(apiSpawns(log), 0)
        m.connectPane(remote.id)
        XCTAssertEqual(m.layout.focused, remote.id, "Connect focuses the pane")
        XCTAssertEqual(apiSpawns(log), 1, "Connect: exactly one attach")
        XCTAssertEqual(m.terminal.key, Self.apiKey)
        XCTAssertFalse(m.connectPanes.contains(remote.id))
        m.refresh()
        XCTAssertEqual(apiSpawns(log), 1, "the next refresh keeps the one attach")
        XCTAssertEqual(m.terminal.phase, .live)
        m.terminal.sessionPty = AgentSessionPty(cols: 1, rows: 1, clients: 2)
        XCTAssertFalse(m.terminal.sizedElsewhere, "a remote pane never shows Fit here")
    }

    /// 11.2: picked since it was last shown, an unfocused remote pane keeps its client (focus away and back: the same
    /// one); zoomed away it detaches and the pick goes, so the unzoom shows Connect and attaches nothing.
    @MainActor
    func testAPickedRemotePaneStaysAttachedUnfocusedUntilItIsHidden() throws {
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [rows.session("web")])
        defer { m.close() }
        let (local, remote) = remoteSplit(m)
        m.click(Self.api)
        XCTAssertEqual(m.layout.focused, remote.id)
        XCTAssertEqual(apiSpawns(log), 1)
        let t = m.terminal
        let child = try XCTUnwrap(log.children.last)
        m.focusPane(local.id)
        XCTAssertEqual(t.key, Self.apiKey, "picked since it was last shown: still attached")
        XCTAssertEqual(child.terminated, 0)
        XCTAssertFalse(m.connectPanes.contains(remote.id))
        m.focusPane(remote.id)
        XCTAssertEqual(apiSpawns(log), 1, "focus back: the same client")
        m.focusPane(local.id)
        m.adopt(m.layout.toggleZoom())
        XCTAssertTrue(t.key == nil, "zoomed away: detached")
        XCTAssertEqual(child.terminated, 1)
        m.adopt(m.layout.toggleZoom())
        XCTAssertEqual(apiSpawns(log), 1, "an unzoom never reattaches a remote pane")
        XCTAssertTrue(m.connectPanes.contains(remote.id))
    }

    /// 11.3: an attached remote pane counts in the cap of 4 clients; over it, it detaches like a local pane and its pick
    /// goes (Connect, 0 spawns after).
    @MainActor
    func testAnAttachedRemotePaneCountsInTheCapOfFour() throws {
        XCTAssertEqual(AgentWindowModel.attachCap, 4)
        let names = ["web", "w2", "w3", "w4"]
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: names.map { rows.session($0) })
        defer { m.close() }
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 3000)
        let targets: [PaneTarget?] = [PaneTarget.remote(host: "host-a", name: "api")] + names.map {
            PaneTarget.session(dir: AgentWindowRemoteRowsTests.dir, name: $0)
        }
        let l = AgentWindowD1Tests().paneLayout(targets)
        m.adopt(l)
        m.refresh()
        func pane(_ i: Int) -> UUID { l.order[i] }   // 0 the remote pane, 1...4 web, w2, w3, w4
        XCTAssertEqual(l.order.count, 5)
        XCTAssertEqual(m.layout.focused, pane(0))
        XCTAssertEqual(apiSpawns(log), 0, "a restored focus never attaches")
        m.click(Self.api)
        XCTAssertEqual(apiSpawns(log), 1)
        let t = m.terminal
        let child = try XCTUnwrap(log.children.last)
        m.focusPane(pane(1))
        XCTAssertEqual(t.key, Self.apiKey, "the remote pane (focused last) is one of the 4")
        XCTAssertEqual(m.connectPanes, [pane(4)], "web, the remote pane, w2, w3: w4 over the cap")
        m.focusPane(pane(2))
        m.focusPane(pane(3))
        XCTAssertEqual(t.key, Self.apiKey)
        m.focusPane(pane(4))
        XCTAssertTrue(t.key == nil, "least recently focused: over the cap")
        XCTAssertEqual(child.terminated, 1)
        XCTAssertEqual(m.connectPanes, [pane(0)])
        m.focusPane(pane(3))
        XCTAssertEqual(apiSpawns(log), 1, "its pick went with the client: no attach by itself")
        XCTAssertTrue(m.connectPanes.contains(pane(0)))
    }

    /// R6.11 (QA R6.5, INFO-10): after dch exit 5 the pane shows "Opened on another device" (Take back) and spawns 0
    /// times on its own across a focus, an unzoom and a window re-show; Take back (retry) is exactly one.
    @MainActor
    func testATakenRemotePaneNeverAttachesByItself() throws {
        let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [rows.session("web")])
        defer { m.close() }
        let (local, remote) = remoteSplit(m)
        m.connectPane(remote.id)
        XCTAssertEqual(apiSpawns(log), 1)
        let t = m.terminal
        log.ios.last?.exit(5)
        rows.spin { t.phase == .detached("Opened on another device") }
        XCTAssertEqual(t.phase, .detached("Opened on another device"))
        m.focusPane(local.id)
        m.focusPane(remote.id)
        XCTAssertEqual(apiSpawns(log), 1, "a focus: 0")
        m.focusPane(local.id)
        m.adopt(m.layout.toggleZoom())
        m.adopt(m.layout.toggleZoom())
        XCTAssertEqual(apiSpawns(log), 1, "an unzoom: 0")
        m.focusPane(remote.id)
        m.setVisible(false)
        m.setVisible(true)
        m.refresh()
        XCTAssertEqual(apiSpawns(log), 1, "a re-show: 0")
        m.terminal.attachHeld()
        XCTAssertEqual(apiSpawns(log), 2, "the human's Attach: exactly one")
    }

    // MARK: #3178 a step shows, Return attaches

    /// host-a's "api" and "db", both blocked: they stand in Needs you after a local blocked one.
    static let blocked = #"[{"name":"api","alias":"","host":"host-a","state":"blocked","stale":false,"cwd":null},{"name":"db","alias":"","host":"host-a","state":"blocked","stale":false,"cwd":null}]"#
    static let db = AgentSidebar.RowID.remote(host: "host-a", name: "db")
    static let dbKey = AgentTerminalSpawn.remoteKey(host: "host-a", name: "db")
    static func local(_ name: String) -> AgentSidebar.RowID { .live(AgentSessionKey(dir: AgentWindowRemoteRowsTests.dir, name: name)) }

    @MainActor
    func remoteSpawns(_ log: AgentWindowRemoteRowsTests.Log) -> Int { log.spawns.filter { $0.args.contains("--host") }.count }

    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], held: Bool = false) -> NSEvent {
        let chars = code == 76 ? "\u{3}" : "\r"
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                characters: chars, charactersIgnoringModifiers: chars, isARepeat: held, keyCode: code)!
    }

    /// A never-shown window on `m`, the panes holding the keys.
    @MainActor
    func window(_ m: AgentWindowModel) -> AgentsNSWindow {
        let win = AgentsNSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.raise = { _ in }
        win.model = m
        m.keyFocus = .pane
        return win
    }

    @MainActor
    func testSteppingDownAndUpTheListAttachesNoRemoteSession() throws {
        let (m, _, log) = rows.model(Lister(Self.blocked), sessions: [rows.session("api", .blocked), rows.session("here")])
        defer { m.close() }
        let ids = [Self.local("api"), Self.api, Self.db, Self.local("here")]
        XCTAssertEqual(m.navigableIDs, ids, "premise: the remote ones on the way")
        m.click(Self.local("api"))
        let down = Array(ids.dropFirst()), up = Array(ids.dropLast().reversed())
        for (id, step) in down.map({ ($0, 1) }) + up.map({ ($0, -1) }) {
            m.move(step)
            XCTAssertEqual(m.selection, id)
            XCTAssertEqual(remoteSpawns(log), 0, "\(id), \(step)")
            if id == Self.api || id == Self.db {
                XCTAssertEqual(m.terminal.held, id == Self.api ? Self.apiKey : Self.dbKey, "its Attach card")
                XCTAssertEqual(m.terminal.phase, .idle)
            }
        }
        XCTAssertEqual(m.terminal.phase, .live, "the local one")
        XCTAssertEqual(log.spawns.count, 2, "each local one kept its client on the way, as on any switch")
        XCTAssertEqual(log.children.map(\.terminated), [0, 0])
        // A click after the step: one. A step at the end that stays on the row leaves it attached; a step away detaches it.
        m.move(1)
        m.click(Self.api)
        XCTAssertEqual(remoteSpawns(log), 1)
        m.move(-1)
        XCTAssertEqual(log.children.last?.terminated, 1, "stepped away: detached")
        m.move(1)
        XCTAssertEqual(remoteSpawns(log), 1)
        XCTAssertEqual(m.terminal.held, Self.apiKey)
    }

    @MainActor
    func testAStepAtTheEndOfTheListLeavesAnAttachedSessionAttached() throws {
        let (m, _, log) = rows.model(Lister(Self.blocked), sessions: [])
        defer { m.close() }
        m.click(Self.db)
        XCTAssertEqual(remoteSpawns(log), 1)
        m.move(1)
        XCTAssertEqual(m.selection, Self.db)
        XCTAssertEqual(m.terminal.key, Self.dbKey)
        XCTAssertEqual(remoteSpawns(log), 1)
        XCTAssertEqual(log.children.last?.terminated, 0)
    }

    @MainActor
    func testReturnInTheSidebarAndInThePaneEachAttachTheShownSessionOnce() throws {
        for code: UInt16 in [36, 76] {
            let (m, _, log) = rows.model(Lister(Self.blocked), sessions: [])
            let win = window(m)
            defer { win.close(); m.close() }
            // The sidebar's.
            m.move(1)
            XCTAssertTrue(AgentsNSWindow.handle(key(code, held: true), m))
            XCTAssertEqual(remoteSpawns(log), 0, "\(code): a held key's repeat")
            XCTAssertTrue(AgentsNSWindow.handle(key(code), m))
            XCTAssertEqual(remoteSpawns(log), 1, "\(code)")
            XCTAssertEqual(m.terminal.key, Self.apiKey)
            XCTAssertTrue(m.terminal.focusPending, "\(code): the keys go into it")
            XCTAssertTrue(AgentsNSWindow.handle(key(code), m))
            XCTAssertEqual(remoteSpawns(log), 1, "\(code): attached, no second")
            // The pane's, through the window.
            m.move(1)
            XCTAssertEqual(m.terminal.held, Self.dbKey)
            XCTAssertTrue(win.responderKind == .other && !win.sidebarFocused, "premise")
            _ = win.performKeyEquivalent(with: key(code, .shift))
            _ = win.performKeyEquivalent(with: key(code, held: true))
            XCTAssertEqual(remoteSpawns(log), 1, "\(code): Shift-Return and a repeat")
            XCTAssertTrue(win.performKeyEquivalent(with: key(code)))
            XCTAssertEqual(remoteSpawns(log), 2, "\(code)")
            XCTAssertEqual(m.terminal.key, Self.dbKey)
            _ = win.performKeyEquivalent(with: key(code))
            XCTAssertEqual(remoteSpawns(log), 2, "\(code): attached, no second")
        }
    }

    @MainActor
    func testReturnAttachesNothingUnderTheFormARenameOrForAnAgent() throws {
        let pref = "agentIslandNewSessionCommand"
        let saved = Preferences.defaults.object(forKey: pref)
        defer { Preferences.defaults.set(saved, forKey: pref) }
        Preferences.agentIslandNewSessionCommand = "claude"
        let (m, store, log) = rows.model(Lister(Self.blocked), sessions: [], layouts: AgentWindowD1Tests().layoutSuite())
        let win = window(m)
        defer { win.close(); m.close() }
        store.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 74, 0])
        let island = AgentIslandController()
        island.chooseFolder = { _ in XCTFail("no chooser here") }
        m.island = { island }
        m.home = "/Users/example"
        m.move(1)
        XCTAssertEqual(m.terminal.held, Self.apiKey)
        XCTAssertFalse(m.keepingKeys { m.attachShown() }, "an agent")
        XCTAssertEqual(m.terminal.held, Self.apiKey)
        m.keepingKeys { m.select(Self.db) }
        XCTAssertEqual(m.terminal.held, Self.dbKey, "an agent's undo goes back to a row that was only shown")
        m.keepingKeys { m.select(Self.api) }
        XCTAssertEqual(m.terminal.held, Self.apiKey)
        XCTAssertEqual(remoteSpawns(log), 0)
        m.beginLayoutRename(m.layout.id)
        XCTAssertTrue(m.typingName, "premise")
        _ = win.performKeyEquivalent(with: key(36))
        XCTAssertFalse(m.attachShown(), "a name field")
        m.endLayoutRename(m.layout.id, nil)
        m.openNewSession()
        XCTAssertTrue(m.newSession != nil)
        _ = win.performKeyEquivalent(with: key(36))
        XCTAssertFalse(m.attachShown(), "the form")
        XCTAssertEqual(remoteSpawns(log), 0)
        m.cancelNewSession()
        XCTAssertTrue(m.attachShown())
        XCTAssertEqual(remoteSpawns(log), 1)
    }

    /// PaneLayout.walk's step: the focused pane goes down the list beside a pane with a local session.
    @MainActor
    func testSteppingInOneOfTwoPanesAttachesNoRemoteSession() throws {
        XCTAssertTrue(AgentPaneLayout.splitsEnabled)
        let (m, _, log) = rows.model(Lister(Self.blocked), sessions: [rows.session("api", .blocked), rows.session("here")])
        defer { m.close() }
        m.paneArea = Self.wideArea
        m.adopt(AgentWindowD1Tests().paneLayout(["api", "here"].map { .session(dir: AgentWindowRemoteRowsTests.dir, name: $0) }))
        for (step, id) in [(1, Self.api), (1, Self.db), (1, Self.db), (-1, Self.api), (-1, Self.local("api"))] {
            m.move(step)
            XCTAssertEqual(m.selection, id)
            XCTAssertEqual(remoteSpawns(log), 0, "\(id)")
        }
        m.move(1)
        XCTAssertTrue(AgentsNSWindow.handle(key(36), m))
        XCTAssertEqual(remoteSpawns(log), 1)
        XCTAssertEqual(m.terminal.key, Self.apiKey)
    }

    // MARK: #3178 the jump to a session that needs you

    /// The remote blocked one comes first and no pane shows it: the agent's jump goes to the local one in the other pane.
    @MainActor
    func testAnAgentsJumpPassesARemoteSessionNoPaneShows() throws {
        let (m, _, log) = rows.model(Lister(Self.blocked), sessions: [rows.session("web"), rows.session("here", .done)])
        let win = window(m)
        defer { win.close(); m.close() }
        m.paneArea = Self.wideArea
        m.adopt(AgentWindowD1Tests().paneLayout(["web", "here"].map { .session(dir: AgentWindowRemoteRowsTests.dir, name: $0) }))
        m.keyFocus = .sidebar
        XCTAssertEqual(m.nextNeedingYou(), Self.api, "the person's")
        // They type in a field of the pane (its find bar): the jump stays in this layout, so the field does too.
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        win.contentView?.addSubview(field)
        XCTAssertTrue(win.makeFirstResponder(field))
        XCTAssertTrue(m.typesInPaneField, "premise")
        XCTAssertFalse(m.jumpEndsTyping)
        XCTAssertTrue(m.keepingKeys { m.nextNeedsYou() })
        XCTAssertEqual(m.selection, Self.local("here"))
        XCTAssertEqual(remoteSpawns(log), 0)
        XCTAssertTrue(m.keyFocus == .sidebar, "the keys stay")
        // One that a pane shows is still a stop, and is not attached.
        m.adopt(AgentWindowD1Tests().paneLayout([.session(dir: AgentWindowRemoteRowsTests.dir, name: "web"), .remote(host: "host-a", name: "db")]))
        XCTAssertTrue(m.keepingKeys { m.nextNeedsYou() })
        XCTAssertEqual(m.selection, Self.db)
        XCTAssertEqual(m.terminal.held, Self.dbKey)
        XCTAssertEqual(remoteSpawns(log), 0)
    }

    @MainActor
    func testThePersonsJumpAttachesARemoteSessionThatStandsInAnotherPane() throws {
        let one = Self.blocked.replacingOccurrences(of: #""name":"db","alias":"","host":"host-a","state":"blocked""#, with: #""name":"db","alias":"","host":"host-a","state":"idle""#)
        let (m, _, log) = rows.model(Lister(one), sessions: [rows.session("web")])
        defer { m.close() }
        let (local, remote) = remoteSplit(m)
        XCTAssertTrue(m.nextNeedsYou())
        XCTAssertEqual(m.layout.focused, remote.id)
        XCTAssertEqual(apiSpawns(log), 1, "not attached there: as a click")
        XCTAssertEqual(m.terminal.key, Self.apiKey)
        m.focusPane(local.id)
        XCTAssertTrue(m.nextNeedsYou())
        XCTAssertEqual(m.layout.focused, remote.id)
        XCTAssertEqual(apiSpawns(log), 1, "attached there: only the focus moves")
        XCTAssertEqual(log.children.last?.terminated, 0)
    }

    /// The same for a pane of another layout: the person's jump attaches it, an agent's only shows it.
    @MainActor
    func testAJumpToARemoteSessionInAnotherLayout() throws {
        for isAgent in [true, false] {
            let base = AgentWindowD1Tests(), d = base.layoutSuite()
            let a = base.paneLayout([.session(dir: AgentWindowRemoteRowsTests.dir, name: "web")])
            let b = base.paneLayout([.session(dir: AgentWindowRemoteRowsTests.dir, name: "here"), .remote(host: "host-a", name: "api")])
            d.set(try PaneLayoutStore(layouts: [a, b], active: a.id, mru: [a.id]).encode(), forKey: "agentWindowLayouts")
            let (m, _, log) = rows.model(Lister(AgentWindowRemoteRowsTests.fixture), sessions: [rows.session("web"), rows.session("here")], layouts: d)
            defer { m.close() }
            m.paneArea = Self.wideArea
            XCTAssertEqual(m.layout.id, a.id, "premise")
            XCTAssertTrue(isAgent ? m.keepingKeys { m.nextNeedsYou() } : m.nextNeedsYou())
            XCTAssertEqual(m.layout.id, b.id)
            XCTAssertEqual(m.selection, Self.api)
            XCTAssertEqual(apiSpawns(log), isAgent ? 0 : 1, "agent \(isAgent)")
        }
    }
}
