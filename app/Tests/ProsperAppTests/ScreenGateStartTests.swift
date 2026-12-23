import AppKit
import ProsperClipboard
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import StatsCore

/// #2808: a Prosper that starts behind the lock screen or on a sleeping display starts paused. Each row runs over the
/// three classes that watch the screen: the clipboard timer, the System Stats poller and Agent Island's dch follow
/// child. The centers are private, the screen is a value the row picks and the child is a fake: no row reads the real
/// screen, starts a dch or shows a window.
@MainActor
final class ScreenGateStartTests: XCTestCase {
    override func setUp() { super.setUp(); installFeedUntilTeardown() }

    private enum Kind: CaseIterable { case clipboard, stats, island }

    /// A started class: its gate, and whether its work (the timer, the poller, the child) runs now.
    private struct Subject {
        let screen: @MainActor () -> ScreenGate
        let running: @MainActor () -> Bool
    }

    /// Delivers like the real centers: a change posted while main is busy reaches, a turn later, only an observer that
    /// was registered when it was posted.
    private final class LateCenter: NotificationCenter, @unchecked Sendable {
        private var names: Set<Notification.Name> = []

        override func addObserver(forName name: NSNotification.Name?, object obj: Any?, queue: OperationQueue?,
                                  using block: @escaping @Sendable (Notification) -> Void) -> any NSObjectProtocol {
            if let name { names.insert(name) }
            return super.addObserver(forName: name, object: obj, queue: queue, using: block)
        }

        func postLate(_ e: ScreenGate.Event) {
            guard let name = ScreenGateStartTests.name(e), names.contains(name) else { return }
            DispatchQueue.main.async { self.post(name: name, object: nil) }
        }
    }

    private nonisolated static func name(_ e: ScreenGate.Event) -> Notification.Name? {
        ScreenGate.notifications.first { $0.1 == e }?.0
    }

    private let locked = ScreenGate(screenLocked: true)
    private let asleep = ScreenGate(displayAsleep: true)
    private let both = ScreenGate(displayAsleep: true, screenLocked: true)

    /// Starts one class as launch does (built, then started in the same turn); `during` runs inside its screen read.
    private func start(_ kind: Kind, _ center: LateCenter, at gate: ScreenGate,
                       during: @escaping @MainActor () -> Void = {}) -> Subject {
        let now: @MainActor () -> ScreenGate = { during(); return gate }
        switch kind {
        case .clipboard:
            let m = ClipboardMonitor(workspaceCenter: center, distributedCenter: center, screenNow: now)
            m.captureHistory = false
            addTeardownBlock { @MainActor in m.stop() }
            m.start()
            return Subject(screen: { m.screen }, running: { m.timer != nil })
        case .stats:
            let c = StatsController(screenCenter: { _ in center }, screenNow: now)
            addTeardownBlock { @MainActor in c.poller?.stop() }
            c.startPoller(for: [.memory])
            return Subject(screen: { c.screen }, running: { c.poller?.ticking == true })
        case .island:
            let (c, r) = island(center)
            c.screenNow = now
            c.extLive = true
            c.reload()
            return Subject(screen: { c.screen }, running: { Self.follows(c, r) })
        }
    }

    private func island(_ center: LateCenter) -> (AgentIslandController, AgentIslandFollowTests.Rig) {
        let dir = tempDir(), r = AgentIslandFollowTests.Rig(), path = dir.path
        FileManager.default.createFile(atPath: dir.appendingPathComponent("a.sock").path, contents: nil)
        let g = AgentIslandGeometry.make(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32),
            topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32), safeTop: 32)
        let c = AgentIslandController()
        c.screenCenter = { _ in center }
        c.showsPanel = false
        c.center = NotificationCenter()
        c.touchFonts = {}
        c.autoAllowOn = { false }
        c.monitorClicks = { _ in nil }
        c.currentGeometry = { g }
        c.pollEvery = 3600   // the rows tick it themselves
        c.makePoller = { AgentIslandFollowTests.poller(path, r, stream: false) }
        addTeardownBlock { @MainActor in c.extLive = false; c.reload() }
        return (c, r)
    }

    /// One tick now, then whether the newest child is live.
    private static func follows(_ c: AgentIslandController, _ r: AgentIslandFollowTests.Rig) -> Bool {
        c.feed.refresh()
        return c.queue.sync { r.starts.last.map { $0.child.stops == 0 } ?? false }
    }

    private func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }

    private func post(_ e: ScreenGate.Event, on center: LateCenter) {
        center.postLate(e)
        settle()
    }

    // MARK: The read

    func testTheRawValuesDecide() {
        let key = "CGSSessionScreenIsLocked"
        XCTAssertEqual(ScreenGate.reading(session: [key: kCFBooleanTrue as Any], displayAsleep: false), locked)
        XCTAssertEqual(ScreenGate.reading(session: [key: kCFBooleanFalse as Any], displayAsleep: false), ScreenGate())
        XCTAssertEqual(ScreenGate.reading(session: ["kCGSSessionOnConsoleKey": true], displayAsleep: false), ScreenGate(),
                       "no key: not locked")
        XCTAssertEqual(ScreenGate.reading(session: nil, displayAsleep: false), ScreenGate(), "no session: not locked")
        XCTAssertEqual(ScreenGate.reading(session: nil, displayAsleep: true), asleep)
        XCTAssertEqual(ScreenGate.reading(session: [key: kCFBooleanTrue as Any], displayAsleep: true), both)
    }

    /// The suite also runs on a locked Mac: the default is a visible screen here and the read in the app.
    func testTheDefaultReadsTheScreenOnlyOutsideXCTest() {
        var reads = 0
        XCTAssertEqual(ScreenGate.atStart(read: { reads += 1; return both }), ScreenGate())
        XCTAssertEqual(reads, 0, "under XCTest the screen is not read")
        XCTAssertEqual(ScreenGate.atStart(underTest: false, read: { reads += 1; return both }), both)
        XCTAssertEqual(reads, 1)
    }

    /// Each class defaults to `atStart`, and nothing outside ScreenGate asks for the real read.
    func testTheThreeClassesDefaultToAtStart() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources", isDirectory: true)
        for f in ["ProsperClipboard/ClipboardMonitor.swift", "ProsperApp/SystemStats/StatsController.swift",
                  "ProsperApp/AgentIsland/AgentIslandController.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(f), encoding: .utf8)
            XCTAssertTrue(text.contains("() -> ScreenGate = { ScreenGate.atStart() }"), f)
            XCTAssertFalse(text.contains("ScreenGate.current()"), f)
        }
    }

    // MARK: The three classes

    func testStartedLockedOrAsleepWaitsForTheUnlockOrTheWake() {
        for kind in Kind.allCases {
            for (gate, clears) in [(locked, ScreenGate.Event.unlock), (asleep, .wake)] {
                let center = LateCenter(), s = start(kind, center, at: gate)
                XCTAssertEqual(s.screen(), gate, "\(kind)")
                XCTAssertFalse(s.running(), "\(kind): started hidden, before the \(clears)")
                settle()
                XCTAssertFalse(s.running(), "\(kind): still hidden a turn later")
                post(clears, on: center)
                XCTAssertFalse(s.screen().hidden, "\(kind)")
                XCTAssertTrue(s.running(), "\(kind): runs on the \(clears)")
            }
        }
    }

    func testStartedVisibleRunsAtOnce() {
        for kind in Kind.allCases {
            let center = LateCenter(), s = start(kind, center, at: ScreenGate())
            XCTAssertTrue(s.running(), "\(kind): visible")
            post(.lock, on: center)
            XCTAssertFalse(s.running(), "\(kind): the lock pauses it")
            post(.unlock, on: center)
            XCTAssertTrue(s.running(), "\(kind): the unlock resumes it")
        }
    }

    func testStartedLockedAndAsleepShowsOnTheUnlockNotOnTheWake() {
        for kind in Kind.allCases {
            let center = LateCenter(), s = start(kind, center, at: both)
            post(.wake, on: center)
            XCTAssertEqual(s.screen(), locked, "\(kind)")
            XCTAssertFalse(s.running(), "\(kind): a lit lock screen is still hidden")
            post(.unlock, on: center)
            XCTAssertTrue(s.running(), "\(kind)")
        }
    }

    /// The observers are on before the read, so a change right after it is not lost.
    func testAChangeDuringTheStartIsNotLost() {
        for kind in Kind.allCases {
            let locks = LateCenter()
            let a = start(kind, locks, at: ScreenGate(), during: { locks.postLate(.lock) })
            settle()
            XCTAssertEqual(a.screen(), locked, "\(kind): locked during the start")
            XCTAssertFalse(a.running(), "\(kind): paused by that lock")

            let unlocks = LateCenter()
            let b = start(kind, unlocks, at: locked, during: { unlocks.postLate(.unlock) })
            settle()
            XCTAssertFalse(b.screen().hidden, "\(kind): unlocked during the start")
            XCTAssertTrue(b.running(), "\(kind): resumed by that unlock")
        }
    }

    /// The island turned off observes nothing, so it keeps no lock; turned on again it reads the screen afresh.
    func testTheIslandTurnedOnAgainReadsTheScreenAgain() {
        let center = LateCenter(), (c, r) = island(center), behindLock = locked
        c.screenNow = { behindLock }
        c.extLive = true
        c.reload()
        XCTAssertEqual(c.screen, locked)
        c.extLive = false
        c.reload()
        XCTAssertEqual(c.screen, ScreenGate(), "off: no lock is kept")

        c.screenNow = { ScreenGate() }   // unlocked while nothing observed
        c.extLive = true
        c.reload()
        XCTAssertTrue(Self.follows(c, r), "on again, unlocked")
        c.extLive = false
        c.reload()

        c.screenNow = { behindLock }   // locked while nothing observed
        c.extLive = true
        c.reload()
        XCTAssertFalse(Self.follows(c, r), "on again behind the lock screen")
        XCTAssertEqual(r.starts.count, 1, "the hidden build started no child")
    }
}
