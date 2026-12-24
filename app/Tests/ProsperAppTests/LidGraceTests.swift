import XCTest
@testable import ProsperHelperProtocol

/// #2872: the lid helper's grace, the third holder of `disablesleep`. The value stays at 1 across an app
/// update or a helper restart, for a bounded time, and then goes to 0 unless a client claims it.
/// Fakes only: the value, the clock, the power source and the timer are this file's; no pmset, no helper.
final class LidGraceTests: XCTestCase {

    private final class Fake {
        var system: Bool?
        var writes: [Bool] = []
        var writeWorks = true
        var mains: Bool
        var time = ContinuousClock.now
        /// The one-shot check the core asked for; nil when none is armed.
        var checkDue: ContinuousClock.Instant?
        var exits = 0
        private(set) var core: LidHelperCore!

        init(system: Bool?, mains: Bool = false) {
            self.system = system
            self.mains = mains
            core = LidHelperCore(
                apply: { [unowned self] on in
                    self.writes.append(on)
                    if self.writeWorks { self.system = on }
                    return self.writeWorks
                },
                read: { [unowned self] in self.system },
                now: { [unowned self] in self.time },
                onMains: { [unowned self] in self.mains },
                graceTimer: { [unowned self] seconds in
                    self.checkDue = seconds.map { self.time + .seconds($0) }
                },
                onIdle: { [unowned self] in self.exits += 1 })
        }

        /// Time passes; the armed checks fire as main.swift's timer does. Returns what the last one
        /// answered (true: main.swift arms the idle exit), nil when none fired.
        @discardableResult
        func pass(_ seconds: Int) -> Bool? {
            let end = time + .seconds(seconds)
            var last: Bool?
            while let due = checkDue, due <= end {
                time = due
                checkDue = nil
                last = core.graceCheck()
            }
            time = end
            return last
        }
    }

    private let tokA = NSObject(), tokB = NSObject()
    private var a: ObjectIdentifier { ObjectIdentifier(tokA) }
    private var b: ObjectIdentifier { ObjectIdentifier(tokB) }

    private let fourHours = 4 * 3600

    /// A helper that started, found 1 and holds it in the grace.
    private func started(mains: Bool = false) -> Fake {
        let f = Fake(system: true, mains: mains)
        f.core.reclaimAtStartup()
        return f
    }

    /// A helper whose only client `a` had the lid override on and went away.
    private func clientGone(mains: Bool = false) -> Fake {
        let f = Fake(system: false, mains: mains)
        f.core.connectionOpened(a)
        XCTAssertTrue(f.core.setOverride(true))
        XCTAssertTrue(f.core.connectionClosed(a))
        return f
    }

    // MARK: - The start

    func testStartWithOneAndNoClaimGoesToZeroAfterTheGrace() {
        let f = started()
        XCTAssertTrue(f.core.graceOn)
        f.pass(119)
        XCTAssertEqual(f.system, true)
        XCTAssertEqual(f.pass(1), true, "over with no client: the idle exit is armed")
        XCTAssertEqual(f.system, false)
        XCTAssertEqual(f.writes, [false])
        XCTAssertFalse(f.core.graceOn)
        XCTAssertNil(f.checkDue)
    }

    func testStartWithOneAndAClaimAtFiveSecondsStays() {
        let f = started()
        f.pass(5)
        f.core.connectionOpened(a)
        XCTAssertTrue(f.core.setOverride(true))
        XCTAssertFalse(f.core.graceOn)
        XCTAssertNil(f.checkDue, "a claim drops the check")
        XCTAssertNil(f.pass(2 * fourHours))
        XCTAssertEqual(f.system, true)
        XCTAssertEqual(f.writes, [], "the value already was 1")
    }

    func testStartWithZeroHasNoGraceAndWritesNothing() {
        let f = Fake(system: false)
        f.core.reclaimAtStartup()
        XCTAssertFalse(f.core.graceOn)
        XCTAssertNil(f.checkDue)
        XCTAssertEqual(f.writes, [])
        f.core.idleFired()
        XCTAssertEqual(f.exits, 1)
    }

    func testStartWithAnUnreadableValueForcesZeroAtOnce() {
        let f = Fake(system: nil)
        f.core.reclaimAtStartup()
        XCTAssertFalse(f.core.graceOn)
        XCTAssertEqual(f.writes, [false])
    }

    func testAnExplicitOffInTheGraceActsAtOnce() {
        for f in [started(mains: true), clientGone(mains: true)] {
            f.pass(5)
            f.writes = []
            f.core.connectionOpened(b)
            XCTAssertTrue(f.core.setOverride(false))
            XCTAssertEqual(f.system, false)
            XCTAssertEqual(f.writes, [false])
            XCTAssertFalse(f.core.graceOn)
            XCTAssertNil(f.checkDue)
        }
    }

    // MARK: - The last client goes

    func testClientGoneAndBackInFiveSecondsNeverWritesZero() {
        let f = clientGone()
        XCTAssertTrue(f.core.graceOn)
        XCTAssertFalse(f.core.overrideOn)
        f.pass(5)
        f.core.connectionOpened(b)
        XCTAssertTrue(f.core.setOverride(true))
        f.pass(fourHours)
        XCTAssertTrue(f.core.overrideOn)
        XCTAssertEqual(f.system, true)
        XCTAssertEqual(f.writes, [true], "only the first claim's edge")
    }

    func testClientGoneForGoodGoesToZeroAfterTheGrace() {
        let f = clientGone()
        f.pass(119)
        XCTAssertEqual(f.system, true)
        f.pass(1)
        XCTAssertEqual(f.system, false)
        XCTAssertEqual(f.writes, [true, false])
    }

    func testADoubledCloseNeitherRestartsNorEndsTheGrace() {
        let f = clientGone()
        f.pass(60)
        XCTAssertFalse(f.core.connectionClosed(a))
        XCTAssertTrue(f.core.graceOn)
        XCTAssertEqual(f.system, true)
        f.pass(60)
        XCTAssertEqual(f.system, false)
    }

    func testTwoClientsTheGraceBeginsWithTheLastClose() {
        let f = Fake(system: false)
        f.core.connectionOpened(a)
        f.core.connectionOpened(b)
        _ = f.core.setOverride(true)
        XCTAssertFalse(f.core.connectionClosed(a))
        XCTAssertFalse(f.core.graceOn)
        XCTAssertTrue(f.core.connectionClosed(b))
        XCTAssertTrue(f.core.graceOn)
        XCTAssertEqual(f.system, true)
    }

    func testAClientThatNeverClaimsNeitherRestartsNorEndsTheGrace() {
        let f = clientGone()
        f.pass(30)
        f.core.connectionOpened(b)
        f.pass(30)
        XCTAssertTrue(f.core.graceOn)
        XCTAssertTrue(f.core.connectionClosed(b))
        XCTAssertTrue(f.core.graceOn)
        f.pass(59)
        XCTAssertEqual(f.system, true)
        f.pass(1)
        XCTAssertEqual(f.system, false, "120 s from the first close, not from the second")
    }

    func testAConnectedClientThatNeverClaimsLosesTheValueByTheClock() {
        let f = started()
        f.core.connectionOpened(a)
        XCTAssertEqual(f.pass(120), false, "over, but a client is there: no idle exit")
        XCTAssertFalse(f.core.graceOn)
        XCTAssertEqual(f.system, false)
    }

    // MARK: - Beside the remote hold

    func testTheRemoteHoldKeepsTheValueWhenTheGraceEnds() {
        let f = Fake(system: false)
        f.core.connectionOpened(a)
        _ = f.core.setOverride(true)
        _ = f.core.setRemoteHold(true)
        _ = f.core.connectionClosed(a)
        f.pass(120)
        XCTAssertFalse(f.core.graceOn)
        XCTAssertEqual(f.system, true)
        XCTAssertTrue(f.core.setRemoteHold(false))      // its own time ends later
        XCTAssertEqual(f.system, false)
        XCTAssertEqual(f.writes, [true, false])
    }

    func testEveryRemoteReleaseInTheGraceLeavesTheValue() {
        // The soft release is also what the end of the remote hold's time calls.
        let releases: [(LidHelperCore) -> Bool] = [{ $0.setRemoteHold(false) }, { $0.clearRemoteHold() }]
        for release in releases {
            for f in [started(), clientGone()] {
                f.writes = []
                XCTAssertTrue(f.core.setRemoteHold(true))
                f.pass(30)
                XCTAssertTrue(release(f.core))
                XCTAssertFalse(f.core.remoteHoldOn)
                XCTAssertTrue(f.core.graceOn)
                XCTAssertEqual(f.system, true)
                XCTAssertEqual(f.writes, [])
                f.pass(90)
                XCTAssertEqual(f.system, false, "a remote call neither ends nor restarts the grace")
            }
        }
    }

    func testAPromoteInTheGraceOutlivesItAndLidOpenReleasesIt() {
        let f = started()
        XCTAssertTrue(f.core.promoteRemoteHold())
        f.pass(120)
        XCTAssertFalse(f.core.graceOn)
        XCTAssertEqual(f.system, true)
        XCTAssertTrue(f.core.clearRemoteHold())
        XCTAssertEqual(f.system, false)
    }

    func testSleepNowInTheGraceClearsEverythingAtOnce() {
        for f in [started(mains: true), clientGone(mains: true)] {
            _ = f.core.promoteRemoteHold()
            f.pass(5)
            f.core.releaseAll()
            XCTAssertEqual(f.system, false)
            XCTAssertFalse(f.core.graceOn)
            XCTAssertFalse(f.core.remoteHoldOn)
            XCTAssertFalse(f.core.remoteHoldSticky)
            XCTAssertNil(f.checkDue)
        }
    }

    // MARK: - The length

    func testOnMainsItGoesOnForFourHours() {
        XCTAssertEqual(LidHelperCore.graceCheckSeconds, 120)
        XCTAssertEqual(LidHelperCore.graceMainsSeconds, fourHours)
        for f in [started(mains: true), clientGone(mains: true)] {
            f.pass(fourHours - 1)
            XCTAssertTrue(f.core.graceOn)
            XCTAssertEqual(f.system, true)
            f.pass(1)
            XCTAssertFalse(f.core.graceOn)
            XCTAssertEqual(f.system, false)
        }
    }

    func testMainsThenBatteryEndsAtTheNextCheck() {
        let f = started(mains: true)
        f.pass(3600)
        f.mains = false
        f.pass(119)
        XCTAssertEqual(f.system, true)
        f.pass(1)
        XCTAssertEqual(f.system, false)
    }

    // MARK: - The idle exit

    func testTheIdleRuleWaitsForTheGraceThenExits() {
        for f in [started(mains: true), clientGone(mains: true)] {
            f.pass(10)
            f.core.idleFired()
            XCTAssertEqual(f.exits, 0)
            XCTAssertEqual(f.system, true)
            XCTAssertEqual(f.pass(fourHours), true, "its end arms the idle exit again")
            f.core.idleFired()
            XCTAssertEqual(f.exits, 1)
            XCTAssertEqual(f.system, false)
        }
    }

    func testTheIdleRuleLeavesARemoteHoldAloneInTheGrace() {
        let f = clientGone()
        _ = f.core.setRemoteHold(true)
        f.core.idleFired()
        XCTAssertTrue(f.core.remoteHoldOn)
        XCTAssertEqual(f.exits, 0)
    }

    // MARK: - A pmset that fails

    func testAFailedWriteAtTheEndKeepsTheGraceAndIsTriedAgain() {
        let f = started()
        f.writeWorks = false
        XCTAssertEqual(f.pass(120), false)
        XCTAssertTrue(f.core.graceOn, "ending here would leave 1 with no owner")
        f.core.idleFired()
        XCTAssertEqual(f.exits, 0)
        f.writeWorks = true
        XCTAssertEqual(f.pass(120), true)
        XCTAssertEqual(f.system, false)
        XCTAssertEqual(f.writes, [false, false])
    }

    func testAFailedOffOrSleepNowLeavesTheCheckArmed() {
        for call in [{ _ = $0.setOverride(false) }, { $0.releaseAll() }] as [(LidHelperCore) -> Void] {
            let f = started()
            f.writeWorks = false
            call(f.core)
            XCTAssertTrue(f.core.graceOn)
            f.writeWorks = true
            f.pass(120)
            XCTAssertEqual(f.system, false)
        }
    }

    func testACheckWithNoGraceDoesNothing() {
        let f = Fake(system: true)
        XCTAssertFalse(f.core.graceCheck())
        XCTAssertEqual(f.writes, [])
        XCTAssertNil(f.checkDue)
    }

    // MARK: - The wiring, a source scan: main.swift is read as text, never run

    func testTheHelperWiresTheGrace() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperHelper/main.swift")
        let s = try String(contentsOf: url, encoding: .utf8)
        for text in ["onMains: RemoteWakeObserver.onAC",
                     "graceTimer: { [weak self] in self?.setGraceTimer_locked($0) }",
                     "SlackTimer.make(queue: q, delay: TimeInterval(seconds)) {",
                     "LidGraceFile(path: LidGraceFile.systemPath, binary: LidGraceFile.thisBinaryName(),",
                     "storedGrace: graceFile.load, storeGrace: graceFile.keep,",
                     "let over = self.core.graceCheck()",
                     "if over { self.armIdleExit_locked() }",
                     "self.core.releaseAll()\n            let ok = Helper.sleepNowPmset()"] {
            XCTAssertEqual(s.components(separatedBy: text).count, 2, text)
        }
        // The idle timer asks remote wake, then the grace, and only then the fan latch.
        let order = ["if self.remoteWake.isResident { return }", "if self.core.graceOn { return }", "self.fanCore.idleMayExit("]
            .map { s.range(of: $0)?.lowerBound }
        XCTAssertFalse(order.contains { $0 == nil })
        XCTAssertEqual(order.compactMap { $0 }, order.compactMap { $0 }.sorted())
    }
}
