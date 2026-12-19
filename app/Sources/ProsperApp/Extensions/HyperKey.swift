import ProsperExtensionsMac
import AppKit
import Foundation
import IOKit
import IOKit.hidsystem
import ProsperShortcuts

// #2683 (docs/prosper-as-library.md section 3 step 7): the hyper key's pure layers (HyperMods, HyperKeyState,
// HyperKeyMapping) are ProsperShortcuts' (HyperKeyState.swift). The live class stays here: it reads Preferences'
// hyper key settings and observes NSWorkspace's wake notification, both ProsperApp's.

// MARK: - Lifecycle

@MainActor
final class HyperKey {
    static let shared = HyperKey()

    /// Write-ahead ownership marker. Set BEFORE `hidutil --set` and cleared only
    /// AFTER the removal succeeds, so a crash (or a kill -9) mid-anything leaves it
    /// set — and the next launch knows a mapping out there is ours to clean up.
    /// A crash between the write and the `--set` leaves a marker with no mapping,
    /// which costs one harmless no-op removal.
    static let markerKey = "hyperKeyMappingApplied"

    /// Mapping installed and the state machine live. Only ever true while the shared
    /// keystroke tap is confirmed running — a mapping with no tap is a dead Caps Lock.
    private(set) var isActive = false

    /// Non-nil when another tool already remaps Caps Lock. The feature refuses to
    /// activate; Settings shows this.
    private(set) var conflict: String?

    private var state = HyperKeyState()
    private var wakeObserver: NSObjectProtocol?

    var flags: CGEventFlags { HyperMods.flags(Preferences.hyperKeyModifiers) }

    private init() {}

    // MARK: Reconciliation

    /// The single entry point. Called at launch, whenever the preference changes, and
    /// after every `reconcileKeyTap()` — `tapRunning` is the engine's real state, so
    /// the mapping is applied only once the tap that makes it usable is up, and torn
    /// down the moment it goes away.
    func reconcile(tapRunning: Bool) {
        let want = Preferences.hyperKeyEnabled && tapRunning
        if want {
            activate()
        } else {
            // Covers launch-with-marker-but-feature-off (crash recovery) as well as a
            // plain disable: a leftover marker means a mapping of ours is still live.
            deactivate(force: Preferences.defaults.bool(forKey: Self.markerKey))
        }
    }

    private func activate() {
        // A known conflict is sticky until the feature is toggled off and on again:
        // `reconcile` runs on every key-tap reconcile (extension rules, snippets,
        // eventtaps), and re-reading the table each time would spawn a `hidutil` per
        // unrelated settings change.
        guard !isActive, conflict == nil else { return }
        // #369: an unreadable table is not an empty one — setting ours over it would
        // skip the foreign check and drop another tool's entries. Transient, so no
        // `conflict`: the next reconcile retries, and the runner's backoff bounds its cost.
        guard let table = Self.currentTable() else {
            NSLog("prosper: hyper key — hidutil --get failed, mapping left untouched"); return
        }
        if let foreign = HyperKeyMapping.foreignCapsLockDestination(table) {
            let described = String(format: "0x%llX", foreign)
            conflict = described
            NSLog("prosper: hyper key refused — Caps Lock already remapped to %@ by another tool", described)
            return
        }
        // #384/#389: a failed install still arms the feature (the marker stays). The repair
        // path re-asserts the mapping on the next Caps Lock press and the wake observer on
        // wake; a feature left off would pass presses through and never retry.
        if !applyMapping(HyperKeyMapping.merged(into: table)) {
            NSLog("prosper: hyper key — hidutil --set failed, the next Caps Lock press retries")
        }
        state.reset()
        isActive = true
        // Re-assert after wake: `hidutil --set` reaches only the devices attached when
        // it ran, and a sleep/wake cycle re-enumerates them.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { return }
                self.state.reset()
                guard let table = Self.currentTable() else {
                    NSLog("prosper: hyper key — hidutil --get failed, mapping left untouched"); return
                }
                self.applyMapping(HyperKeyMapping.merged(into: table))
            }
        }
        NSLog("prosper: hyper key active (Caps Lock → F18, mods=%@)",
              HyperMods.glyphs(Preferences.hyperKeyModifiers))
    }

    private func deactivate(force: Bool) {
        conflict = nil   // cleared here so a re-enable re-reads the table and can refuse again
        guard isActive || force else { return }
        isActive = false
        state.reset()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        // On a failed --get or --set the marker stays: it is what makes the next launch recover the mapping.
        guard let table = Self.currentTable() else {
            NSLog("prosper: hyper key — hidutil --get failed, mapping left untouched"); return
        }
        guard Self.hidutil(["property", "--set", HyperKeyMapping.setJSON(HyperKeyMapping.removed(from: table))]) != nil else {
            NSLog("prosper: hyper key — hidutil --set removal failed, marker kept for the next launch"); return
        }
        Preferences.defaults.removeObject(forKey: Self.markerKey)
    }

    /// The live UserKeyMapping table, or nil when hidutil could not be read.
    nonisolated private static func currentTable() -> [HyperKeyMapping.Entry]? {
        hidutil(["property", "--get", "UserKeyMapping"]).map(HyperKeyMapping.parse)
    }

    /// Terminate path — `applicationWillTerminate`. Same as a disable; the marker
    /// clear is what tells the next launch there is nothing to recover.
    func clearMapping() {
        // #382: quit gets one attempt even inside the backoff — skipping it would leave
        // Caps Lock sending F18 with no tap. A hang re-arms the backoff, so this costs
        // at most one timeout (a hung --get stops before the --set).
        Self.hidutilBackoffUntil = nil
        deactivate(force: Preferences.defaults.bool(forKey: Self.markerKey))
    }

    /// False when the `--set` failed (nil from `hidutil()`).
    @discardableResult
    private func applyMapping(_ table: [HyperKeyMapping.Entry]) -> Bool {
        // Write-ahead: the marker goes down BEFORE the mapping so a crash between the
        // two can only ever over-report, never leave an orphan mapping behind.
        Preferences.defaults.set(true, forKey: Self.markerKey)
        Preferences.defaults.synchronize()
        return Self.hidutil(["property", "--set", HyperKeyMapping.setJSON(table)]) != nil
    }

    // MARK: Tap pre-pass

    /// Consulted by the shared keystroke tap BEFORE the chord is built. Returns
    /// `.pass` / `.swallow` / `.addModifiers`; the lone-tap action and the mapping
    /// repair are performed here and reported as `.swallow`, so the caller has three
    /// cases to handle and no MainActor work of its own.
    ///
    /// Hot path — one `isActive` check for every keystroke when the feature is off.
    func handleEvent(type: CGEventType, keyCode: Int64, flags: CGEventFlags, isRepeat: Bool) -> HyperKeyDecision {
        guard isActive else { return .pass }
        let now = DispatchTime.now().uptimeNanoseconds
        let input: HyperKeyInput
        switch type {
        case .flagsChanged:
            input = keyCode == HyperKeyState.capsLockKeyCode ? .realCapsLock : .otherModifier
        case .keyDown where keyCode == HyperKeyState.triggerKeyCode:
            let others = !flags.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift]).isEmpty
            input = .triggerDown(isRepeat: isRepeat, otherModifiers: others)
        case .keyUp where keyCode == HyperKeyState.triggerKeyCode:
            input = .triggerUp
        case .keyDown, .keyUp:
            input = .otherKey
        default:
            return .pass
        }

        switch state.decide(input, nowNanos: now) {
        case let .solo(isHold, repeated):
            if let effect = HyperKeyState.soloEffect(
                action: Preferences.hyperKeySoloAction, isHold: isHold, repeated: repeated) {
                perform(effect)
            }
            return .swallow
        case .repairMapping:
            // The real Caps Lock press already flipped the lock state before any
            // session tap could see it — un-flip it, then re-assert the mapping so
            // the newly-attached keyboard joins the party.
            Self.setCapsLock(false)
            guard let table = Self.currentTable() else {
                NSLog("prosper: hyper key — hidutil --get failed, mapping left untouched"); return .swallow
            }
            applyMapping(HyperKeyMapping.merged(into: table))
            return .swallow
        case let other:
            return other
        }
    }

    private func perform(_ effect: HyperSoloEffect) {
        switch effect {
        case .escape:
            KeyInjector.stroke(KeyChord(keyCode: 53))  // kVK_Escape
        case .toggleCapitals:
            Self.setCapsLock(!Self.capsLockState())
        case .switchInputSource:
            Self.switchInputSource()
        }
    }

    /// Cycle to the next enabled keyboard layout. Runs SYNCHRONOUSLY inside the tap
    /// callback on purpose — the keystroke after the tap is already on its way and
    /// must be typed in the new layout.
    ///
    /// Goes through `KeyboardSource` so "which sources are selectable" keeps exactly
    /// one definition (select-capable AND enabled), and so the switch shares the
    /// re-assert that survives macOS restoring the per-app remembered source.
    private static func switchInputSource() {
        let list = (try? JSONSerialization.jsonObject(with: Data(KeyboardSource.layoutsJSON().utf8)))
            as? [[String: String]]
        let ids = list?.compactMap { $0["id"] } ?? []
        guard let next = HyperKeyState.nextInputSourceID(
            in: ids, current: KeyboardSource.currentSourceID()) else { return }
        _ = KeyboardSource.setSource(next)
    }

    // MARK: Shell / IOKit

    /// Test seam: the executable `hidutil()` runs. Tests point it at /bin/sleep or
    /// /bin/echo — never at hidutil with a mapping argument.
    nonisolated(unsafe) static var hidutilURL = URL(fileURLWithPath: "/usr/bin/hidutil")
    /// Test seam: pid of the last child launched, so a test can prove it is gone.
    nonisolated(unsafe) static var lastHidutilPID: pid_t = 0
    /// Set for 60 s after a timeout: until then `hidutil()` answers nil without
    /// launching, so a hung hidutil costs one bounded stall a minute, not one per
    /// Caps Lock press. Test seam — tests reset it to nil.
    nonisolated(unsafe) static var hidutilBackoffUntil: Date?
    /// Test seam: runs after the deadline, right before the SIGTERM, so a test can hold
    /// the TERM until its child has installed a trap (#1084). A no-op in the app.
    nonisolated(unsafe) static var beforeHidutilTerm: @Sendable () -> Void = {}

    /// Runs on the main thread (launch reconcile, quit, wake, tap repair), so the
    /// wait is bounded: hidutil answers in milliseconds, and one that hangs is
    /// terminated, then SIGKILLed with its whole process group, and reported as nil
    /// rather than freezing quit.
    @discardableResult
    nonisolated static func hidutil(_ args: [String], timeout: TimeInterval = 5) -> String? {
        if let until = hidutilBackoffUntil {
            guard Date() >= until else {
                NSLog("prosper: hidutil backing off after a timeout (%@) — skipped", args.joined(separator: " "))
                return nil
            }
            hidutilBackoffUntil = nil
        }
        let process = Process()
        process.executableURL = hidutilURL
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            NSLog("prosper: hidutil failed to launch: %@", String(describing: error))
            return nil
        }
        lastHidutilPID = process.processIdentifier
        // readDataToEndOfFile blocks until the child closes stdout, so it reads off-thread.
        nonisolated(unsafe) var data = Data()
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            read.signal()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { usleep(10_000) }
        guard !process.isRunning else {
            NSLog("prosper: hidutil timed out after %.1fs (%@) — killed", timeout, args.joined(separator: " "))
            hidutilBackoffUntil = Date().addingTimeInterval(60)
            // The child leads its own process group (Foundation spawns it that way), so
            // signalling the group also reaches a grandchild that would hold the pipe open.
            let pid = process.processIdentifier
            beforeHidutilTerm()
            if pid > 1 { killpg(pid, SIGTERM) }
            let grace = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < grace { usleep(10_000) }
            if pid > 1 { killpg(pid, SIGKILL) }   // ESRCH when the group is already gone
            // Foundation reaps asynchronously; wait briefly so no zombie is left behind.
            let reap = Date().addingTimeInterval(1)
            while process.isRunning && Date() < reap { usleep(10_000) }
            return nil
        }
        // Exited: stdout closes with it unless a grandchild still holds it — don't wait that out.
        guard read.wait(timeout: .now() + 0.5) == .success else { return nil }
        // #382: a failed or empty --get is unreadable, not an empty table — parsing it
        // as one would make the following --set drop every other tool's entries.
        guard process.terminationStatus == 0 else {
            NSLog("prosper: hidutil exited %d (%@)", process.terminationStatus, args.joined(separator: " "))
            return nil
        }
        let out = String(data: data, encoding: .utf8)
        if args.contains("--get"), out?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            NSLog("prosper: hidutil --get printed nothing (%@)", args.joined(separator: " "))
            return nil
        }
        return out
    }

    private static func withHIDSystem<T>(_ body: (io_connect_t) -> T) -> T? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS
        else { return nil }
        defer { IOServiceClose(connect) }
        return body(connect)
    }

    static func capsLockState() -> Bool {
        withHIDSystem { connect in
            var on = false
            IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &on)
            return on
        } ?? false
    }

    static func setCapsLock(_ on: Bool) {
        _ = withHIDSystem { connect in
            IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), on)
        }
    }
}
