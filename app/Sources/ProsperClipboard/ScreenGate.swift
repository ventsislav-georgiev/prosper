import AppKit

/// #186/#217: whether anyone can see the widgets. Pure, so the pause decision —
/// including the self-heal on popover open — is testable without AppKit.
package struct ScreenGate: Equatable {
    package enum Event { case sleep, wake, lock, unlock, popoverShown }
    /// The notifications that drive the gate (the controller observes exactly these).
    package static let notifications: [(Notification.Name, Event)] = [
        (NSWorkspace.screensDidSleepNotification, .sleep),
        (NSWorkspace.screensDidWakeNotification, .wake),
        (Notification.Name("com.apple.screenIsLocked"), .lock),
        (Notification.Name("com.apple.screenIsUnlocked"), .unlock),
    ]
    package enum Center { case workspace, distributed }
    /// Lock/unlock exist only as distributed notifications; sleep/wake are NSWorkspace's.
    package static func center(for e: Event) -> Center { e == .lock || e == .unlock ? .distributed : .workspace }
    package var displayAsleep = false
    package var screenLocked = false
    package var hidden: Bool { displayAsleep || screenLocked }

    /// #2701: explicit, so the app (StatsController, AgentIslandController) builds one across the module line.
    package init(displayAsleep: Bool = false, screenLocked: Bool = false) {
        self.displayAsleep = displayAsleep
        self.screenLocked = screenLocked
    }

    /// #2808: the screen as it is now, for a class that starts observing: the notifications only tell what changes
    /// later. Two reads of window-server state; neither needs a permission or shows a prompt. A Mac with no display is not
    /// asleep: no wake would ever clear it.
    package static func current() -> ScreenGate {
        let display = CGMainDisplayID()
        return reading(session: CGSessionCopyCurrentDictionary() as? [String: Any],
                       displayAsleep: display != kCGNullDirectDisplay && CGDisplayIsAsleep(display) != 0)
    }

    /// The gate from the raw values. No session dictionary, or one without the key (macOS leaves it out while
    /// unlocked), is not locked.
    package static func reading(session: [String: Any]?, displayAsleep: Bool) -> ScreenGate {
        ScreenGate(displayAsleep: displayAsleep, screenLocked: session?["CGSSessionScreenIsLocked"] as? Bool ?? false)
    }

    /// What each observing class reads by default: `current()` in the app, a visible screen under XCTest (the suite also
    /// runs on a locked Mac). Read it after the observers are registered, in the same main-thread turn: a change before
    /// the read is in it, a later one arrives as its notification.
    package static func atStart(underTest: Bool = NSClassFromString("XCTestCase") != nil,
                                read: () -> ScreenGate = { ScreenGate.current() }) -> ScreenGate {
        underTest ? ScreenGate() : read()
    }

    /// Popover delegate reconcile: only a shown popover clears a stale pause.
    package mutating func reconcile(popoverShown: Bool) { if popoverShown { apply(.popoverShown) } }

    package mutating func apply(_ e: Event) {
        switch e {
        case .sleep: displayAsleep = true
        case .wake: displayAsleep = false
        case .lock: screenLocked = true
        case .unlock: screenLocked = false
        // A missed wake/unlock (fast user switch, login-window round trip) would
        // otherwise freeze the values until the next lock cycle; a click on our
        // menu-bar item can only happen on a lit, unlocked screen.
        case .popoverShown: displayAsleep = false; screenLocked = false
        }
    }
}
