import AppKit
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #2360 (stalls R1): the island's 1 s apply. Lists that pile up behind a busy main thread land once (one apply, one
/// store publish, one sidebar refresh), and an unchanged frame is not set again on the panel. Counter seams, not
/// timings: the panel's frameSets, the window model's refreshes, the controller's onSessions calls. Never on screen:
/// a bare never-ordered panel (orderPanelFront is a recorder), no dch (the poller lists nothing), no monitor.
@MainActor
final class AgentIslandControllerTests: XCTestCase {
    static let geometry = AgentWindowD1Tests.geometry
    static let now: TimeInterval = 1_800_000_000

    func session(_ name: String, ago: TimeInterval) -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: "/tmp/dch-test", name: name), alias: "", activity: Self.now - ago,
                     state: .working, agents: 0)
    }

    @MainActor final class Rig {
        let c = AgentIslandController()
        let panel = AgentIslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: true)
        var applies = 0, fronts = 0
        var geometry = AgentIslandControllerTests.geometry
    }

    /// The controller on seams, its first (empty) tick landed, the bare panel set in.
    func rig() -> Rig {
        let r = Rig()
        let c = r.c
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.after = { _, _ in }
        c.monitorClicks = { _ in nil }
        c.currentGeometry = { [weak r] in r?.geometry }
        c.pollEvery = 3600
        c.makePoller = { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }) }
        c.onSessions = { [weak r] in if $0 != nil { r?.applies += 1 } }
        c.orderPanelFront = { [weak r] _ in r?.fronts += 1 }
        r.panel.isReleasedWhenClosed = false
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        c.extLive = true
        c.reload()
        waitUntil("the launch tick applied") { r.applies == 1 }
        c.panel = r.panel
        return r
    }

    func waitUntil(_ what: String, _ ok: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !ok(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(ok(), what)
    }

    /// Lets every main-queue block queued so far run (a second hop, if a mutant made one).
    func settle() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    }

    /// A visible window model bound to the island's store, its terminal on recorders; its visibility is the island's
    /// windowWatching, as AgentsWindow wires it.
    func watchingWindow(_ c: AgentIslandController) throws -> AgentWindowModel {
        let m = AgentWindowModel()
        m.now = { Self.now }
        m.openSession = { _ in }
        m.resume = { _ in }
        m.onVisible = { [weak c] in c?.windowWatching = $0 }
        m.ageInterval = 3600
        m.onNewRuntime = { r in
            r.transcript.offMain = { $0() }
            r.transcript.makeWatch = { _, _ in NSObject() }
            r.transcript.tickInterval = 3600
        }
        m.runtimes.values.forEach(m.onNewRuntime)
        m.terminal.request = { AgentTerminalSpawn.local($0, cols: $1, rows: $2, dch: "/opt/example/bin/dch", env: [:]) }
        m.terminal.spawn = { _, _ in AgentTerminalTests.FakeChild() }
        m.terminal.makeScreen = { AgentTerminalTests.FakeScreen($0) }
        m.terminal.after = { _, _ in }
        m.terminal.clientVersion = { _ in [1, 40, 0] }
        m.bind(try XCTUnwrap(c.store))
        addTeardownBlock { @MainActor in m.close() }
        m.setVisible(true)
        XCTAssertTrue(c.windowWatching, "the window watches: the activity-only shortcut is off, every list is applied")
        return m
    }

    /// The entry's row. One session working, the Agents window watching, the island collapsed: two lists where only
    /// activity moved reach the hop before main runs. Before #2360: two applies, two sidebar refreshes and two
    /// setFrame(display: true) of an unchanged frame. Now: one apply of the newer list, one refresh, no setFrame.
    func testTwoActivityOnlyListsLandAsOneApplyAndAnUnchangedFrameIsNotSetAgain() throws {
        let r = rig(), c = r.c
        let m = try watchingWindow(c)
        let hop = try XCTUnwrap(c.hop)

        hop.send([session("api", ago: 30)], [])
        waitUntil("the first list applied") { r.applies == 2 }
        XCTAssertEqual(c.store?.sessions.count, 1)
        XCTAssertGreaterThan(r.panel.frameSets, 0, "the first list places the panel (the row lays it out)")
        XCTAssertGreaterThanOrEqual(r.fronts, 1, "ordered in through the seam, never for real")
        settle()   // the window's own first work (its History read) lands outside the measured part
        let (sets, refreshes, applies) = (r.panel.frameSets, m.refreshes, r.applies)

        // Only activity moved (a working session's output), the frame the same.
        hop.send([session("api", ago: 29)], [])
        hop.send([session("api", ago: 28)], [])
        waitUntil("the lists applied") { r.applies > applies }
        settle()
        XCTAssertEqual(r.applies - applies, 1, "one apply for both lists (was 2)")
        XCTAssertEqual(m.refreshes - refreshes, 1, "one sidebar refresh (was 2)")
        XCTAssertEqual(r.panel.frameSets - sets, 0, "an unchanged frame is not set again (was 2)")
        XCTAssertEqual(c.store?.sessions.first?.activity, Self.now - 28, "the newer list is the one applied")

        // A third, later list: its own hop again (nothing stays parked).
        hop.send([session("api", ago: 27)], [])
        waitUntil("a later list applies") { r.applies - applies == 2 }
        XCTAssertEqual(r.panel.frameSets - sets, 0)
        XCTAssertEqual(c.store?.sessions.first?.activity, Self.now - 27)
    }

    /// A changed frame is still set, once: another screen geometry, and a panel AppKit moved since the last set.
    func testAChangedOrMovedFrameIsSetAgain() throws {
        let r = rig(), c = r.c
        _ = try watchingWindow(c)
        let hop = try XCTUnwrap(c.hop)
        hop.send([session("api", ago: 30)], [])
        waitUntil("the first list applied") { r.applies == 2 }
        settle()
        let placed = r.panel.frame
        var sets = r.panel.frameSets
        XCTAssertGreaterThan(sets, 0)

        // The panel moved under the island (a display change AppKit applied): the same asked frame is set again.
        r.panel.setFrameOrigin(NSPoint(x: placed.minX + 40, y: placed.minY))
        sets = r.panel.frameSets
        hop.send([session("api", ago: 29)], [])
        waitUntil("applied") { r.applies == 3 }
        XCTAssertEqual(r.panel.frameSets - sets, 1, "a moved panel is put back")
        XCTAssertEqual(r.panel.frame, placed)

        // Another screen: the geometry, so the frame, changes.
        r.geometry = AgentIslandGeometry.make(
            frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), visibleFrame: CGRect(x: 0, y: 0, width: 1728, height: 1085),
            topLeft: CGRect(x: 0, y: 1085, width: 760, height: 32), topRight: CGRect(x: 968, y: 1085, width: 760, height: 32),
            safeTop: 32)
        sets = r.panel.frameSets
        hop.send([session("api", ago: 28)], [])
        waitUntil("applied") { r.applies == 4 }
        XCTAssertEqual(r.panel.frameSets - sets, 1, "a new frame is set once")
        XCTAssertNotEqual(r.panel.frame, placed)
    }

    /// The hop alone: the newest list lands once, after every waiting list's `before` (in order); a list after the
    /// landing takes a hop of its own.
    func testTheHopLandsTheNewestListOnceAfterEveryBefore() {
        @MainActor final class Log { var lines: [String] = [] }
        let log = Log()
        let hop = AgentIslandListHop { sessions, dirs in log.lines.append("land \(sessions.map(\.key.name)) \(dirs)") }
        hop.send([session("a", ago: 1)], ["/d1"], before: { log.lines.append("before 1") })
        hop.send([session("b", ago: 1)], ["/d2"])
        hop.send([session("c", ago: 1)], ["/d3"], before: { log.lines.append("before 3") })
        XCTAssertEqual(log.lines, [], "nothing lands before main runs")
        settle()
        XCTAssertEqual(log.lines, ["before 1", "before 3", "land [\"c\"] [\"/d3\"]"])
        hop.send([session("d", ago: 1)], [])
        settle()
        XCTAssertEqual(log.lines.count, 4)
        XCTAssertEqual(log.lines.last, "land [\"d\"] []")
    }

    /// #2502: the deferred apply (#768: only activity moved and nobody sees it, here the display asleep under a shown
    /// Agents window) gives the list to Live status and the watch stream (onSessions) and never reaches the sidebar: no
    /// store publish, so no refresh and no build. Awake again, an activity-only list goes in and re-ages the rows
    /// (#1634): one refresh, no build. Counters, not timings.
    func testADeferredApplyNeverRefreshesTheSidebarAndAnActivityOnlyListNeverBuildsIt() throws {
        let r = rig(), c = r.c
        let m = try watchingWindow(c)
        let hop = try XCTUnwrap(c.hop)
        hop.send([session("api", ago: 30), session("web", ago: 60)], [])
        waitUntil("the first list applied") { r.applies == 2 }
        settle()
        XCTAssertEqual(m.rows.filter { $0.session != nil }.count, 2)

        c.screenChanged(.sleep)
        let (refreshes, builds, applies) = (m.refreshes, m.sectionBuilds, r.applies)
        hop.send([session("api", ago: 29), session("web", ago: 59)], [])
        waitUntil("the deferred list reached onSessions") { r.applies > applies }
        settle()
        XCTAssertEqual(r.applies - applies, 1, "Live status and the watch stream still get the list (#768)")
        XCTAssertEqual(c.store?.sessions.first?.activity, Self.now - 30, "held back: the store keeps its list")
        XCTAssertEqual(m.refreshes - refreshes, 0, "the deferred apply refreshes no sidebar")
        XCTAssertEqual(m.sectionBuilds - builds, 0, "and builds none")

        c.screenChanged(.wake)
        hop.send([session("api", ago: 28), session("web", ago: 58)], [])
        waitUntil("the awake list applied") { r.applies - applies == 2 }
        settle()
        XCTAssertEqual(c.store?.sessions.first?.activity, Self.now - 28, "awake and watched: the list goes in")
        XCTAssertGreaterThanOrEqual(m.refreshes - refreshes, 1, "the shown sidebar takes it")
        XCTAssertEqual(m.sectionBuilds - builds, 0, "only activity moved, the order kept: the rows are re-aged, never built")
        // #1634: no age moved (ages read to the minute), so the rows were not republished: same rows, same order.
        XCTAssertEqual(m.rows.compactMap(\.session).map(\.key.name), ["api", "web"], "the rows kept, in their order")
    }

    /// #2502: under the `.activity` sort an activity-only list can reorder the rows (an older working session printed):
    /// #2509: that case re-sorts the re-aged rows and builds nothing; its rows are a full build's (newest first).
    func testAnActivityOnlyListThatReordersTheRowsBuildsNothing() throws {
        let r = rig(), c = r.c
        let m = try watchingWindow(c)
        let hop = try XCTUnwrap(c.hop)
        hop.send([session("api", ago: 30), session("web", ago: 60)], [])
        waitUntil("the first list applied") { r.applies == 2 }
        settle()
        c.store?.sort = .activity   // the sort that reads activity (`.name` never reorders on it)
        settle()
        let (builds, applies) = (m.sectionBuilds, r.applies)
        hop.send([session("api", ago: 30), session("web", ago: 10)], [])
        waitUntil("applied") { r.applies > applies }
        settle()
        XCTAssertEqual(m.sectionBuilds - builds, 0, "a reorder re-sorts, it builds nothing (#2509)")
        XCTAssertEqual(m.rows.compactMap(\.session).map(\.key.name), ["web", "api"], "newest activity first")
    }
}
