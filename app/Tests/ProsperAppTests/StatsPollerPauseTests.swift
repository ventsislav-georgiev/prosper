import ProsperClipboard
import XCTest

@testable import ProsperApp
@testable import StatsCore

/// #186: while the display sleeps or the screen is locked the poller must stop
/// ticking (no samples, no deliveries), and resuming must deliver a fresh sample
/// at once rather than waiting a full interval.
final class StatsPollerPauseTests: XCTestCase {

    func testPausedPollerStopsTickingAndResumePollsImmediately() {
        var cfg = StatsPoller.Config()
        cfg.baseInterval = 0.25
        cfg.activeInterval = 0.25
        let deliver = DispatchQueue(label: "test.stats.deliver")
        let poller = StatsPoller(modules: [.memory], config: cfg, deliverQueue: deliver)
        let lock = NSLock()
        var count = 0
        var waiter: XCTestExpectation?
        poller.onSnapshot = { _ in
            lock.withLock { count += 1; waiter?.fulfill(); waiter = nil }
        }
        defer { poller.stop() }

        let first = expectation(description: "first tick")
        lock.withLock { waiter = first }
        poller.start()
        wait(for: [first], timeout: 2)

        poller.setPaused(true)
        _ = poller.history("memory")   // queue.sync: the pause has been applied
        deliver.sync {}                // drain deliveries already in flight
        lock.withLock { count = 0 }
        let samplesAtPause = poller.history("memory").count

        Thread.sleep(forTimeInterval: 0.6)   // ~2.5 intervals
        XCTAssertEqual(lock.withLock { count }, 0, "a paused poller must not deliver")
        XCTAssertEqual(poller.history("memory").count, samplesAtPause, "no samples while paused")

        let resumed = expectation(description: "poll on resume")
        lock.withLock { waiter = resumed }
        poller.setPaused(false)
        wait(for: [resumed], timeout: 0.2)   // shorter than one interval: the immediate poll
    }

    /// Replays notifications by name through the same table the controller observes,
    /// so dropping or flipping a wake/unlock mapping fails here.
    private func gate(after names: [String]) -> ScreenGate {
        var g = ScreenGate()
        for n in names {
            guard let e = ScreenGate.notifications.first(where: { $0.0.rawValue == n })?.1 else {
                XCTFail("controller does not observe \(n)"); return g
            }
            g.apply(e)
        }
        return g
    }

    func testUnlockAndWakeResume() {
        XCTAssertTrue(gate(after: ["com.apple.screenIsLocked"]).hidden)
        XCTAssertFalse(gate(after: ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"]).hidden,
                       "unlock must resume")
        let sleep = NSWorkspace.screensDidSleepNotification.rawValue
        let wake = NSWorkspace.screensDidWakeNotification.rawValue
        XCTAssertTrue(gate(after: [sleep]).hidden)
        XCTAssertFalse(gate(after: [sleep, wake]).hidden, "wake must resume")
        XCTAssertTrue(gate(after: [sleep, "com.apple.screenIsLocked", wake]).hidden, "still locked")
    }

    /// #217: a missed unlock/wake left the poller paused until the next lock cycle.
    func testPopoverOpenClearsStalePauseAndNextLockStillPauses() {
        var g = gate(after: [NSWorkspace.screensDidSleepNotification.rawValue, "com.apple.screenIsLocked"])
        // wake + unlock never arrive
        g.apply(.popoverShown)
        XCTAssertFalse(g.hidden, "opening the popover must clear a stale pause")
        g.apply(.lock)
        XCTAssertTrue(g.hidden, "the next real lock still pauses")
        g.apply(.unlock)
        XCTAssertFalse(g.hidden)
    }
}

extension StatsPollerPauseTests {
    /// #233: lock/unlock are only posted on the distributed center, sleep/wake only on NSWorkspace's.
    func testEachNotificationObservedOnItsCenter() {
        let expected: [String: ScreenGate.Center] = [
            NSWorkspace.screensDidSleepNotification.rawValue: .workspace,
            NSWorkspace.screensDidWakeNotification.rawValue: .workspace,
            "com.apple.screenIsLocked": .distributed,
            "com.apple.screenIsUnlocked": .distributed,
        ]
        XCTAssertEqual(ScreenGate.notifications.count, expected.count)
        for (name, event) in ScreenGate.notifications {
            XCTAssertEqual(ScreenGate.center(for: event), expected[name.rawValue], name.rawValue)
        }
    }

    /// #233: the popover delegate reconcile — shown clears a stale pause, closed leaves it.
    func testPopoverReconcileClearsOnlyWhenShown() {
        var g = ScreenGate()
        g.apply(.sleep); g.apply(.lock)
        g.reconcile(popoverShown: false)
        XCTAssertTrue(g.hidden, "a closed popover must not clear the pause")
        g.reconcile(popoverShown: true)
        XCTAssertFalse(g.hidden, "a shown popover clears a stale pause")
    }

    /// #3011: without `-n` nettop looks up the names of addresses and a reading takes 5 s instead of 1 s. `-P` (per
    /// process), `-d` and `-L 2` (the second block is a delta) are what `parse` relies on. Starts nothing.
    func testNettopArgumentsSkipNameLookups() {
        let args = NetProcessReader.arguments
        for flag in ["-n", "-P", "-d"] { XCTAssertTrue(args.contains(flag), "\(flag) missing: \(args)") }
        XCTAssertTrue(args.joined(separator: " ").contains("-L 2 "), "two samples: \(args)")
    }
}
