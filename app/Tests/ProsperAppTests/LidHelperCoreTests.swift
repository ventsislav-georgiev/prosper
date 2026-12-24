import XCTest
@testable import ProsperHelperProtocol

/// Covers the safety-critical daemon logic without root/launchd: the override is
/// given up when the last client drops (crash safety; the grace it passes to is in
/// LidGraceTests), idle-exit fires only when no client remains, and `setOverride`
/// tracks state only on a successful apply.
final class LidHelperCoreTests: XCTestCase {

    /// Records every `apply(_:)` call and lets a test force success/failure.
    private final class Spy {
        var calls: [Bool] = []
        var result = true
        var idleExits = 0
        func apply(_ on: Bool) -> Bool { calls.append(on); return result }
        func onIdle() { idleExits += 1 }
    }

    private func make(_ spy: Spy) -> LidHelperCore {
        LidHelperCore(apply: spy.apply, onIdle: spy.onIdle)
    }

    /// Distinct, stable connection identities (kept alive so ObjectIdentifiers
    /// can't be reused by a fresh allocation at the same address).
    private let tokA = NSObject(), tokB = NSObject()
    private var a: ObjectIdentifier { ObjectIdentifier(tokA) }
    private var b: ObjectIdentifier { ObjectIdentifier(tokB) }

    func testLastCloseWhileOnPassesTheOverrideToTheGrace() {
        let spy = Spy()
        let core = make(spy)
        core.connectionOpened(a)
        XCTAssertTrue(core.setOverride(true))
        XCTAssertTrue(core.overrideOn)

        XCTAssertTrue(core.connectionClosed(a))          // last client → arm idle
        XCTAssertFalse(core.overrideOn)                 // override cleared
        XCTAssertEqual(spy.calls, [true])               // the value stays…
        XCTAssertTrue(core.graceCheck())
        XCTAssertEqual(spy.calls, [true, false])        // …until the grace is over
    }

    func testLastCloseWhileOffDoesNotApply() {
        let spy = Spy()
        let core = make(spy)
        core.connectionOpened(a)
        XCTAssertTrue(core.connectionClosed(a))          // arm idle
        XCTAssertEqual(spy.calls, [])                   // never touched pmset
    }

    func testNonLastCloseKeepsOverride() {
        let spy = Spy()
        let core = make(spy)
        core.connectionOpened(a)
        core.connectionOpened(b)
        _ = core.setOverride(true)

        XCTAssertFalse(core.connectionClosed(a))         // one client remains
        XCTAssertTrue(core.overrideOn)                  // override held
        XCTAssertEqual(core.connections, 1)
        XCTAssertEqual(spy.calls, [true])               // no reset yet
    }

    func testFailedApplyDoesNotTrackState() {
        let spy = Spy()
        spy.result = false
        let core = make(spy)
        core.connectionOpened(a)
        XCTAssertFalse(core.setOverride(true))          // pmset failed
        XCTAssertFalse(core.overrideOn)                 // not claimed as held

        _ = core.connectionClosed(a)
        XCTAssertEqual(spy.calls, [true])               // no spurious reset(false)
    }

    func testReclaimAtStartupForcesOff() {
        let spy = Spy()
        let core = make(spy)
        core.reclaimAtStartup()
        XCTAssertEqual(spy.calls, [false])              // forced disablesleep=0
        XCTAssertFalse(core.overrideOn)

        // A client that still wants it on re-applies cleanly afterwards.
        core.connectionOpened(a)
        XCTAssertTrue(core.setOverride(true))
        XCTAssertTrue(core.overrideOn)
        XCTAssertEqual(spy.calls, [false, true])
    }

    func testIdleFiresOnlyWhenNoClients() {
        let spy = Spy()
        let core = make(spy)
        core.connectionOpened(a)
        core.idleFired()
        XCTAssertEqual(spy.idleExits, 0)                // client present → stay alive

        _ = core.connectionClosed(a)
        core.idleFired()
        XCTAssertEqual(spy.idleExits, 1)                // no clients → exit
    }

    func testSpuriousCloseIsANoOp() {
        let spy = Spy()
        let core = make(spy)
        XCTAssertFalse(core.connectionClosed(a))        // unknown id → no-op, no idle re-arm
        XCTAssertEqual(core.connections, 0)
        XCTAssertEqual(spy.calls, [])
    }

    func testDuplicateCloseDoesNotReleaseOtherClientsOverride() {
        // NSXPCConnection fires BOTH interruption and invalidation for one dying
        // connection. With a bare counter the double-decrement zeroed the count and
        // released the OTHER client's live override; identity dedupe must hold it.
        let spy = Spy()
        let core = make(spy)
        core.connectionOpened(a)                        // fan connection
        core.connectionOpened(b)                        // lid connection, holds override
        _ = core.setOverride(true)

        XCTAssertFalse(core.connectionClosed(a))        // interruption fires…
        XCTAssertFalse(core.connectionClosed(a))        // …then invalidation, same conn
        XCTAssertEqual(core.connections, 1)             // lid client still counted
        XCTAssertTrue(core.overrideOn)                  // override survives
        XCTAssertEqual(spy.calls, [true])               // sleep never re-enabled

        XCTAssertTrue(core.connectionClosed(b))         // real last close still gives it up
        XCTAssertFalse(core.overrideOn)
        XCTAssertTrue(core.graceOn)
        XCTAssertTrue(core.graceCheck())
        XCTAssertEqual(spy.calls, [true, false])
    }

    // MARK: - remote-session hold (OR'd with the lid override at the pmset layer)

    func testRemoteHoldKeepsSleepDisabledWithoutLidOverride() {
        let spy = Spy()
        let core = make(spy)
        XCTAssertTrue(core.setRemoteHold(true))
        XCTAssertTrue(core.remoteHoldOn)
        XCTAssertFalse(core.overrideOn)
        XCTAssertEqual(spy.calls, [true])               // remote alone disables sleep
    }

    func testRemoteHoldSurvivesConnectionClose() {
        let spy = Spy()
        let core = make(spy)
        _ = core.setRemoteHold(true)                    // [true]
        core.connectionOpened(a)
        _ = core.setOverride(true)                      // still true (OR), [true,true]

        XCTAssertTrue(core.connectionClosed(a))          // last lid client drops
        XCTAssertFalse(core.overrideOn)                 // lid override cleared
        XCTAssertTrue(core.remoteHoldOn)                // remote hold untouched
        XCTAssertTrue(core.graceCheck())                // the grace ends: OR(false, true) = true
        XCTAssertEqual(spy.calls, [true, true, true])   // never false → Mac stays awake
    }

    func testReleasingOneSourceKeepsOtherHeld() {
        let spy = Spy()
        let core = make(spy)
        core.connectionOpened(a)
        _ = core.setOverride(true)                      // [true]
        _ = core.setRemoteHold(true)                    // OR still true, [true,true]
        _ = core.setRemoteHold(false)                   // lid still holds → OR true, [..,true]
        XCTAssertTrue(core.overrideOn)
        XCTAssertFalse(core.remoteHoldOn)
        XCTAssertEqual(spy.calls.last, true)            // never re-enabled sleep
    }

    func testReleaseAllClearsRemoteHold() {
        let spy = Spy()
        let core = make(spy)
        _ = core.setRemoteHold(true)
        core.releaseAll()
        XCTAssertFalse(core.remoteHoldOn)
        XCTAssertFalse(core.overrideOn)
        XCTAssertEqual(spy.calls.last, false)
    }

    // MARK: - sticky remote hold (remote-wake promote → persist until explicit sleep)

    func testPromoteRemoteHoldIsStickyAndSurvivesSoftRelease() {
        let spy = Spy()
        let core = make(spy)
        XCTAssertTrue(core.promoteRemoteHold())         // [true]
        XCTAssertTrue(core.remoteHoldOn)
        XCTAssertTrue(core.remoteHoldSticky)

        // Heartbeat soft release (session idle / TTL lapse) must NOT drop a sticky hold.
        XCTAssertTrue(core.setRemoteHold(false))        // ignored, no pmset call
        XCTAssertTrue(core.remoteHoldOn)
        XCTAssertTrue(core.remoteHoldSticky)
        XCTAssertEqual(spy.calls, [true])               // sleep never re-enabled
    }

    func testClearRemoteHoldReleasesStickyHold() {
        let spy = Spy()
        let core = make(spy)
        _ = core.promoteRemoteHold()                    // [true]
        XCTAssertTrue(core.clearRemoteHold())           // lid open → hard release, [true,false]
        XCTAssertFalse(core.remoteHoldOn)
        XCTAssertFalse(core.remoteHoldSticky)
        XCTAssertEqual(spy.calls, [true, false])
    }

    func testClearRemoteHoldKeepsLidOverride() {
        let spy = Spy()
        let core = make(spy)
        core.connectionOpened(a)
        _ = core.setOverride(true)                      // [true]
        _ = core.promoteRemoteHold()                    // OR still true, [true,true]
        XCTAssertTrue(core.clearRemoteHold())           // lid override keeps OR true, [..,true]
        XCTAssertTrue(core.overrideOn)
        XCTAssertFalse(core.remoteHoldOn)
        XCTAssertFalse(core.remoteHoldSticky)
        XCTAssertEqual(spy.calls.last, true)            // sleep never re-enabled
    }

    func testReleaseAllClearsStickyHold() {
        let spy = Spy()
        let core = make(spy)
        _ = core.promoteRemoteHold()
        core.releaseAll()                               // explicit sleep path
        XCTAssertFalse(core.remoteHoldSticky)
        XCTAssertFalse(core.remoteHoldOn)
        XCTAssertEqual(spy.calls.last, false)
    }

    func testStickyClearedThenNormalSoftReleaseWorksAgain() {
        let spy = Spy()
        let core = make(spy)
        _ = core.promoteRemoteHold()                    // [true] sticky
        _ = core.clearRemoteHold()                      // [true,false] sticky cleared
        // A fresh transient hold (lid closed again, session active) is now soft-releasable.
        XCTAssertTrue(core.setRemoteHold(true))         // [..,true]
        XCTAssertFalse(core.remoteHoldSticky)
        XCTAssertTrue(core.setRemoteHold(false))        // honored now, [..,false]
        XCTAssertFalse(core.remoteHoldOn)
        XCTAssertEqual(spy.calls, [true, false, true, false])
    }

    func testDemoteStickyHoldKeepsHoldButAllowsSoftRelease() {
        // Remote wake disarmed while a sticky promote hold is live: the hold must
        // survive the demote (a session may be mid-command) but become TTL/heartbeat
        // governed — a later soft release (idle / TTL) now actually releases.
        let spy = Spy()
        let core = make(spy)
        _ = core.promoteRemoteHold()                    // sticky, [true]
        core.demoteStickyHold()
        XCTAssertTrue(core.remoteHoldOn)                // still held, no pmset churn
        XCTAssertFalse(core.remoteHoldSticky)
        XCTAssertEqual(spy.calls, [true])

        XCTAssertTrue(core.setRemoteHold(false))        // TTL/idle release now honored
        XCTAssertFalse(core.remoteHoldOn)
        XCTAssertEqual(spy.calls, [true, false])
    }

    func testIdleExitClearsOrphanedRemoteHold() {
        let spy = Spy()
        let core = make(spy)
        _ = core.promoteRemoteHold()                    // sticky, [true]
        // Remote wake toggled off (daemon no longer resident), no clients → idle fires.
        core.idleFired()
        XCTAssertEqual(spy.idleExits, 1)                // still exits
        XCTAssertFalse(core.remoteHoldOn)               // but NOT orphaned awake
        XCTAssertFalse(core.remoteHoldSticky)
        XCTAssertEqual(spy.calls, [true, false])        // pmset reset before exit
    }

    func testIdleExitWithoutHoldDoesNotTouchPmset() {
        let spy = Spy()
        let core = make(spy)
        core.idleFired()                                // nothing held → no spurious pmset call
        XCTAssertEqual(spy.idleExits, 1)
        XCTAssertEqual(spy.calls, [])
    }

    // MARK: - #767 J15: pmset only on an edge, re-read from the system

    /// A fake `disablesleep` the core reads back: apply() writes it, a test can
    /// flip it behind the core's back (the user or another app running pmset).
    private final class SystemSpy {
        var calls: [Bool] = []
        var system: Bool? = false
        func apply(_ on: Bool) -> Bool { calls.append(on); system = on; return true }
        func read() -> Bool? { system }
    }

    private func make(_ spy: SystemSpy) -> LidHelperCore {
        LidHelperCore(apply: spy.apply, read: spy.read, onIdle: {})
    }

    func testHeartbeatSpawnsPmsetOnlyOnTheEdge() {
        let spy = SystemSpy()
        let core = make(spy)
        for _ in 0..<5 { XCTAssertTrue(core.setRemoteHold(true)) }   // five beats
        XCTAssertTrue(core.remoteHoldOn)
        XCTAssertEqual(spy.calls, [true], "one spawn for the edge, none for the refreshes")
        XCTAssertTrue(core.setRemoteHold(false))
        XCTAssertEqual(spy.calls, [true, false])
        XCTAssertFalse(core.remoteHoldOn)
    }

    func testExternalClearIsReassertedOnTheNextBeat() {
        // Someone ran `pmset -a disablesleep 0` while our hold is on. An in-memory
        // "applied == want" would skip forever; the read-back re-asserts.
        let spy = SystemSpy()
        let core = make(spy)
        _ = core.setRemoteHold(true)
        spy.system = false
        XCTAssertTrue(core.setRemoteHold(true))
        XCTAssertEqual(spy.calls, [true, true])
    }

    func testUnreadableSystemStateAlwaysApplies() {
        // nil read (key missing, IOKit failed) falls back to the pre-#767 behavior.
        let spy = SystemSpy()
        spy.system = nil
        let core = LidHelperCore(apply: { spy.calls.append($0); return true }, read: { nil }, onIdle: {})
        _ = core.setRemoteHold(true)
        _ = core.setRemoteHold(true)
        XCTAssertEqual(spy.calls, [true, true])
    }

    func testUnreadableSystemStateStillReleases() {
        // QA #598 INFO-6: a nil read must never count as "already 0" — a release
        // that skipped `pmset disablesleep 0` would leave the Mac unable to sleep.
        var calls: [Bool] = []
        let core = LidHelperCore(apply: { calls.append($0); return true }, read: { nil }, onIdle: {})
        _ = core.setRemoteHold(true)
        _ = core.setRemoteHold(false)
        XCTAssertEqual(calls, [true, false])
        XCTAssertFalse(core.remoteHoldOn)
    }

    func testReleaseWhileLidOverrideHoldsSpawnsNothing() {
        // OR semantics with the skip: dropping the remote hold under a live lid
        // override wants 1, the system has 1 → no spawn, override still held.
        let spy = SystemSpy()
        let core = make(spy)
        core.connectionOpened(a)
        _ = core.setOverride(true)
        _ = core.setRemoteHold(true)
        _ = core.setRemoteHold(false)
        XCTAssertEqual(spy.calls, [true])
        XCTAssertTrue(core.overrideOn)
        XCTAssertFalse(core.remoteHoldOn)
    }

    /// Hot-path budget: the daemon serializes every connection/method event
    /// through the core, so a transition must be effectively free — no allocation,
    /// no locking. 1M open+set+close cycles under 500ms is ~500ns/cycle, a
    /// regression guard (an accidental per-call alloc or lock lands 10-100x over),
    /// not a micro-benchmark. Measured on a DEBUG build (no optimization); release
    /// is several times faster, and the real op (XPC + pmset) dwarfs this anyway.
    func testTransitionThroughputUnderBudget() throws {
        try requireHeavyTests()
        // No-op apply: measure the core's transitions, not a recording spy whose
        // array growth would dominate the timing.
        let core = LidHelperCore(apply: { _ in true }, onIdle: {})
        let iterations = 1_000_000
        let start = DispatchTime.now()
        for _ in 0..<iterations {
            core.connectionOpened(a)
            _ = core.setOverride(true)
            _ = core.connectionClosed(a)
        }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        XCTAssertLessThan(ms, 500, "core transitions too slow: \(ms)ms for \(iterations) cycles")
    }
}
