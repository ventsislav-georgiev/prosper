import CoreGraphics
import Foundation
import IOKit.hid
import XCTest
import ProsperShortcuts

/// #2706 (docs/prosper-as-library.md section 2.2, "Shortcuts"): the component's public API, driven through its seams.
/// No row reaches RegisterEventHotKey, creates an event tap, posts an event or moves a window: `Shortcuts` gets a
/// recorder, `KeyTap` a fake tap and fake permission reads, `WindowActions` a recording performer. Every static seam a
/// row sets is saved and restored in the same row.
@MainActor
final class ShortcutsAPITests: XCTestCase {

    // MARK: Shortcuts

    private final class FakeHandle: ShortcutHandle {
        let isRegistered: Bool
        let keyCode: UInt32
        let modifiers: UInt32
        var unregisters = 0
        init(isRegistered: Bool, keyCode: UInt32, modifiers: UInt32) {
            self.isRegistered = isRegistered
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
        func unregister() { unregisters += 1 }
    }

    /// Plays Carbon: a chord already held in the process is refused, and so is any key code another app holds
    /// (`taken`).
    private final class Recorder {
        var claims: [(keyCode: UInt32, modifiers: UInt32, id: UInt32)] = []
        var handles: [FakeHandle] = []
        var actions: [UInt32: () -> Void] = [:]
        var taken: Set<UInt32> = []
        private var held: Set<[UInt32]> = []

        @MainActor func shortcuts() -> Shortcuts {
            Shortcuts { [self] keyCode, modifiers, id, action in
                claims.append((keyCode, modifiers, id))
                actions[id] = action
                let ok = !taken.contains(keyCode) && held.insert([keyCode, modifiers]).inserted
                let h = FakeHandle(isRegistered: ok, keyCode: keyCode, modifiers: modifiers)
                handles.append(h)
                return h
            }
        }
    }

    private let optionSpace = KeyCombo(keyCode: 49, carbonModifiers: 2048, display: "\u{2325}Space")
    private let commandShiftD = KeyCombo(keyCode: 2, carbonModifiers: 768, display: "\u{21E7}\u{2318}D")
    private let controlL = KeyCombo(keyCode: 37, carbonModifiers: 4096, display: "\u{2303}L")

    /// A registration claims the combo's key code and modifiers under an id in the host range, comes back with the
    /// host's id and combo, and a press runs the bound action.
    func testRegisterClaimsTheComboAndAPressRunsTheAction() {
        let rec = Recorder()
        let shortcuts = rec.shortcuts()
        var fired = 0
        let reg = shortcuts.register(optionSpace, id: ShortcutID("palette")) { fired += 1 }
        XCTAssertEqual(rec.claims.count, 1)
        XCTAssertEqual(rec.claims.first?.keyCode, 49)
        XCTAssertEqual(rec.claims.first?.modifiers, 2048)
        XCTAssertTrue((rec.claims.first?.id ?? 0) >= GlobalHotKey.hostIdBase, "the host range, past Prosper's own")
        XCTAssertEqual(reg.id, ShortcutID("palette"))
        XCTAssertEqual(reg.combo, optionSpace)
        XCTAssertTrue(reg.isRegistered)
        rec.actions[reg.hotKeyID]?()
        XCTAssertEqual(fired, 1)
    }

    /// Ids are handed out once per process: two registrations, even on two objects, never share a Carbon id.
    func testEveryRegistrationGetsItsOwnHotKeyId() {
        let rec = Recorder()
        let a = rec.shortcuts().register(optionSpace, id: ShortcutID("a")) {}
        let b = rec.shortcuts().register(controlL, id: ShortcutID("b")) {}
        XCTAssertNotEqual(a.hotKeyID, b.hotKeyID)
        XCTAssertEqual(Set(rec.claims.map(\.id)).count, 2)
    }

    /// unregister releases only that chord, once; a second unregister of the same registration is a no-op.
    func testUnregisterReleasesOnlyThatChord() {
        let rec = Recorder()
        let shortcuts = rec.shortcuts()
        let a = shortcuts.register(optionSpace, id: ShortcutID("a")) {}
        _ = shortcuts.register(controlL, id: ShortcutID("b")) {}
        shortcuts.unregister(a)
        shortcuts.unregister(a)
        XCTAssertEqual(rec.handles.map(\.unregisters), [1, 0])
    }

    /// conflicts(for:) lists the refused ids on that chord only (display ignored), in order; an accepted claim of the
    /// same chord is not a conflict; an unregistered one is gone.
    func testConflictsListsTheRefusedIdsOnTheChord() {
        let rec = Recorder()
        rec.taken = [2]
        let shortcuts = rec.shortcuts()
        XCTAssertTrue(shortcuts.register(optionSpace, id: ShortcutID("palette")) {}.isRegistered)
        let runner = shortcuts.register(optionSpace, id: ShortcutID("runner")) {}
        let db = shortcuts.register(commandShiftD, id: ShortcutID("db")) {}
        XCTAssertFalse(runner.isRegistered)
        XCTAssertFalse(db.isRegistered)
        let sameChord = KeyCombo(keyCode: 49, carbonModifiers: 2048, display: "opt+space")
        XCTAssertEqual(shortcuts.conflicts(for: sameChord), [ShortcutID("runner")])
        XCTAssertEqual(shortcuts.conflicts(for: commandShiftD), [ShortcutID("db")])
        XCTAssertEqual(shortcuts.conflicts(for: controlL), [])
        shortcuts.unregister(runner)
        XCTAssertEqual(shortcuts.conflicts(for: optionSpace), [])
    }

    // MARK: KeyCombo

    /// The public init and Codable keep the stored shape Prosper writes today: keyCode, carbonModifiers, display.
    func testKeyComboRoundTripsInItsStoredShape() throws {
        let data = try JSONEncoder().encode(commandShiftD)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys.sorted()
        XCTAssertEqual(keys, ["carbonModifiers", "display", "keyCode"])
        XCTAssertEqual(try JSONDecoder().decode(KeyCombo.self, from: data), commandShiftD)
    }

    // MARK: KeyTap

    private final class FakeTap: KeyTapHandle {
        var accepts = true
        var on = false
        var enables = 0
        var disables = 0
        var isEnabled: Bool { accepts && on }
        func enable() { enables += 1; on = true }
        func disable() { disables += 1; on = false }
    }

    /// What the fake tap factory made, and whether the next tap is accepted. A class, so the `@MainActor` seams
    /// capture a reference rather than a local `var`.
    private final class TapLog {
        var made: [(options: CGEventTapOptions, tap: FakeTap, route: KeyTap.Route)] = []
        var accepts = true
        var seen: [CGEventType] = []
    }

    /// Runs `body` with KeyTap's three seams set, and restores them.
    private func withTapSeams(trusted: Bool, listen: IOHIDAccessType, _ body: (TapLog) throws -> Void) rethrows {
        let savedAX = KeyTap.accessibilityTrusted, savedListen = KeyTap.listenAccess, savedMake = KeyTap.makeTap
        defer {
            KeyTap.accessibilityTrusted = savedAX
            KeyTap.listenAccess = savedListen
            KeyTap.makeTap = savedMake
        }
        let log = TapLog()
        KeyTap.accessibilityTrusted = { trusted }
        KeyTap.listenAccess = { listen }
        KeyTap.makeTap = { options, route in
            let tap = FakeTap()
            tap.accepts = log.accepts
            log.made.append((options, tap, route))
            return tap
        }
        try body(log)
    }

    /// Input Monitoring's three answers map one to one.
    func testThePermissionMapping() {
        XCTAssertEqual(PermissionState(listenAccess: kIOHIDAccessTypeGranted), .granted)
        XCTAssertEqual(PermissionState(listenAccess: kIOHIDAccessTypeDenied), .denied)
        XCTAssertEqual(PermissionState(listenAccess: kIOHIDAccessTypeUnknown), .unknown)
    }

    /// A filtering tap reads Accessibility, a listen-only one Input Monitoring, each from its own check.
    func testEachModeReadsItsOwnPermission() {
        withTapSeams(trusted: true, listen: kIOHIDAccessTypeDenied) { _ in
            XCTAssertEqual(KeyTap(mode: .filtering) { _, e in e }.permission, .granted)
            XCTAssertEqual(KeyTap(mode: .listenOnly) { _, e in e }.permission, .denied)
        }
        withTapSeams(trusted: false, listen: kIOHIDAccessTypeUnknown) { _ in
            XCTAssertEqual(KeyTap(mode: .filtering) { _, e in e }.permission, .denied)
            XCTAssertEqual(KeyTap(mode: .listenOnly) { _, e in e }.permission, .unknown)
        }
    }

    /// Without the permission start() creates no tap (so the system shows no prompt) and reports false.
    func testStartWithoutThePermissionCreatesNoTap() {
        withTapSeams(trusted: false, listen: kIOHIDAccessTypeUnknown) { log in
            XCTAssertFalse(KeyTap(mode: .filtering) { _, e in e }.start())
            XCTAssertFalse(KeyTap(mode: .listenOnly) { _, e in e }.start())
            XCTAssertEqual(log.made.count, 0)
        }
    }

    /// With the permission start() makes one tap with its mode's options and enables it; a second start re-enables
    /// the same tap, and stop() disables it.
    func testStartMakesOneTapWithTheModesOptions() {
        withTapSeams(trusted: true, listen: kIOHIDAccessTypeGranted) { log in
            let filtering = KeyTap(mode: .filtering) { _, e in e }
            XCTAssertTrue(filtering.start())
            XCTAssertTrue(filtering.isRunning)
            XCTAssertTrue(filtering.start())
            XCTAssertEqual(log.made.count, 1, "a restart reuses the tap")
            XCTAssertEqual(log.made.first?.options, .defaultTap)
            XCTAssertEqual(log.made.first?.tap.enables, 2)
            filtering.stop()
            XCTAssertFalse(filtering.isRunning)
            XCTAssertEqual(log.made.first?.tap.disables, 1)
            XCTAssertTrue(KeyTap(mode: .listenOnly) { _, e in e }.start())
            XCTAssertEqual(log.made.last?.options, .listenOnly)
        }
    }

    /// A tap the system refuses is not kept: start() reports false and the next call makes a new one.
    func testARefusedTapIsNotKept() {
        withTapSeams(trusted: true, listen: kIOHIDAccessTypeGranted) { log in
            let tap = KeyTap(mode: .filtering) { _, e in e }
            log.accepts = false
            XCTAssertFalse(tap.start())
            XCTAssertFalse(tap.isRunning)
            log.accepts = true
            XCTAssertTrue(tap.start())
            XCTAssertEqual(log.made.count, 2)
        }
    }

    /// The made tap routes each event to the host's handler: a filtering verdict is the handler's (nil swallows), a
    /// listen-only tap passes the event on whatever the handler returns, and a disabled tap is re-armed without
    /// reaching the handler.
    func testTheTapRoutesEventsToTheHandler() throws {
        let event = try XCTUnwrap(CGEvent(source: nil))
        try withTapSeams(trusted: true, listen: kIOHIDAccessTypeGranted) { log in
            let swallow = KeyTap(mode: .filtering) { type, _ in log.seen.append(type); return nil }
            XCTAssertTrue(swallow.start())
            let route = try XCTUnwrap(log.made.last?.route)
            XCTAssertTrue(route(.keyDown, event) {} == nil, "a filtering tap swallows on nil")
            XCTAssertEqual(log.seen, [.keyDown])
            let listen = KeyTap(mode: .listenOnly) { type, _ in log.seen.append(type); return nil }
            XCTAssertTrue(listen.start())
            let listenRoute = try XCTUnwrap(log.made.last?.route)
            XCTAssertTrue(listenRoute(.keyUp, event) {} === event, "a listen-only tap never swallows")
            XCTAssertEqual(log.seen, [.keyDown, .keyUp])
            var rearmed = 0
            XCTAssertTrue(route(.tapDisabledByTimeout, event) { rearmed += 1 } === event)
            XCTAssertTrue(route(.tapDisabledByUserInput, event) { rearmed += 1 } === event)
            XCTAssertEqual(rearmed, 2)
            XCTAssertEqual(log.seen, [.keyDown, .keyUp], "a re-arm is not an event for the host")
        }
    }

    /// A filtering handler that passes the event on is honoured.
    func testAFilteringTapPassesWhatTheHandlerReturns() throws {
        let event = try XCTUnwrap(CGEvent(source: nil))
        let verdict = KeyTap.route(.keyDown, event, mode: .filtering, handler: { _, e in e }, reenable: {})
        XCTAssertTrue(verdict === event)
    }

    // MARK: WindowActions

    /// perform hands the host's action to WindowManager unchanged (here a recorder: no real window moves).
    func testWindowActionsPerformForwardsTheAction() {
        let saved = WindowActions.performer
        defer { WindowActions.performer = saved }
        final class Done { var actions: [WindowAction] = [] }
        let done = Done()
        WindowActions.performer = { done.actions.append($0) }
        WindowActions.perform(.leftHalf)
        WindowActions.perform(.maximize)
        WindowActions.perform(.center)
        XCTAssertEqual(done.actions, [.leftHalf, .maximize, .center])
    }
}
