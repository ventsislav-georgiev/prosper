import AppKit
import ApplicationServices
import Carbon
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Network
import notify
import ProsperHelperProtocol
import os
import Synchronization

/// Native backings for the "ambient system" host APIs an extension uses to rebuild
/// the user's Hammerspoon openlid/sleep/power behaviour: power assertions
/// (caffeinate), battery, network reachability, and screen/lid state — plus the
/// per-extension resource registry that keeps those native resources alive WITHOUT
/// a resident Lua VM and resets them on disable/quit/crash.
///
/// See .omc/plans/hammerspoon-parity-host-api.md §H/§I/§J/§K and §2.3. All state
/// here is process-global host state; extensions stay stateless and reach it
/// through `host.caffeinate` / `host.battery` / `host.network` / `host.screen`.

// MARK: - Per-extension native resource registry (§2.3)

/// Tracks live native resources (power assertions, the pmset lid override) keyed by
/// extension id, so the host can keep them alive with no VM and tear them ALL down
/// when an extension is disabled, reset, or the app quits — a wedged "disable sleep"
/// can never outlive its owner. Thread-safe (lock-guarded).
final class ExtensionResources: @unchecked Sendable {

    static let shared = ExtensionResources()

    private let lock = NSLock()
    /// IOPMAssertion ids keyed by "extID\u{1}assertionKey".
    private var assertions: [String: IOPMAssertionID] = [:]
    /// Extensions that currently hold the pmset disable-lid-sleep override.
    private var lidSleepDisabledBy: Set<String> = []
    /// #1550: the generation whose take holds each key ("extID\u{1}assert.<kind>", "extID\u{1}lid"); see release(_:owner:).
    private var owners: [String: Int] = [:]
    private let log = Logger(subsystem: "com.prosper.app", category: "ext-resources")
    /// Seams (#1550 rows pass fakes): IOPMAssertionCreateWithName and IOPMAssertionRelease.
    private let createAssertion: (CFString, CFString) -> IOPMAssertionID?
    private let releaseAssertion: (IOPMAssertionID) -> Void

    init(createAssertion: @escaping (CFString, CFString) -> IOPMAssertionID? = { type, reason in
            var id: IOPMAssertionID = 0
            let r = IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &id)
            return r == kIOReturnSuccess ? id : nil
         },
         releaseAssertion: @escaping (IOPMAssertionID) -> Void = { _ = IOPMAssertionRelease($0) }) {
        self.createAssertion = createAssertion
        self.releaseAssertion = releaseAssertion
    }

    private static func key(_ extID: String, _ name: String) -> String { "\(extID)\u{1}\(name)" }

    // MARK: Power assertions (IOPMAssertionCreateWithName)

    /// Create or release a named idle-sleep assertion for an extension. `kind` is
    /// "display" (PreventUserIdleDisplaySleep) or "system"
    /// (PreventUserIdleSystemSleep). Idempotent per (extID, kind). #1550: an `owner` on records it with the
    /// hold (a held one changes owner); an `owner` off releases only while that owner still holds it.
    func setAssertion(extID: String, kind: String, on: Bool, owner: Int? = nil) {
        let assertionType = (kind == "system"
            ? kIOPMAssertionTypePreventUserIdleSystemSleep
            : kIOPMAssertionTypePreventUserIdleDisplaySleep) as CFString
        let k = Self.key(extID, "assert.\(kind)")
        lock.lock(); defer { lock.unlock() }
        if on {
            owners[k] = owner
            guard assertions[k] == nil else { return }
            let reason = "Prosper extension \(extID)" as CFString
            if let id = createAssertion(assertionType, reason) { assertions[k] = id }
            else { log.error("IOPMAssertionCreateWithName failed for \(extID, privacy: .public)") }
        } else {
            guard ownedLocked(k, owner) else { return }
            if let id = assertions[k] { releaseAssertion(id); assertions[k] = nil }
        }
    }

    func holdsAssertion(extID: String, kind: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return assertions[Self.key(extID, "assert.\(kind)")] != nil
    }

    /// #1550: a release with no owner always acts (and clears the owner); one with an owner acts only while that
    /// owner holds the key, so a retired call's undo leaves a live generation's take of the same key alone.
    private func ownedLocked(_ k: String, _ owner: Int?) -> Bool {
        if let owner, owners[k] != owner { return false }
        owners[k] = nil
        return true
    }

    // MARK: pmset lid-sleep override (tracked so it always gets reset)

    /// Record/clear that an extension holds the pmset disable-lid-sleep override.
    /// The actual `pmset -a disablesleep` shell call is done by the caller (it needs
    /// the privileged shell lane); this only tracks ownership for teardown.
    func setLidSleepDisabled(extID: String, on: Bool, owner: Int? = nil) {
        lock.lock(); defer { lock.unlock() }
        let k = Self.key(extID, "lid")
        if on { owners[k] = owner; lidSleepDisabledBy.insert(extID) }
        else if ownedLocked(k, owner) { lidSleepDisabledBy.remove(extID) }
    }

    /// #1550: whether a release with `owner` would act now (see ownedLocked); the lid undo asks before its XPC.
    func ownsLidSleepDisabled(extID: String, owner: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return owners[Self.key(extID, "lid")] == owner
    }

    func holdsLidSleepDisabled(extID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return lidSleepDisabledBy.contains(extID)
    }

    // MARK: Teardown

    /// Release every resource owned by one extension. Returns whether the pmset lid
    /// override was held (so the caller can run the `pmset -a disablesleep 0` reset).
    @discardableResult
    func releaseAll(extID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        for (k, id) in assertions where k.hasPrefix("\(extID)\u{1}") {
            releaseAssertion(id); assertions[k] = nil
        }
        for k in owners.keys where k.hasPrefix("\(extID)\u{1}") { owners[k] = nil }
        let hadLid = lidSleepDisabledBy.remove(extID) != nil
        return hadLid
    }
}

// MARK: - System reads (battery / network / screen / lid)

enum SystemInfo {

    /// "AC Power" | "Battery Power" | "" (desktop / unknown).
    static func powerSource() -> String {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return "" }
        let raw = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() as String?
        switch raw {
        case kIOPMACPowerKey: return "AC Power"
        case kIOPMBatteryPowerKey: return "Battery Power"
        default: return raw ?? ""
        }
    }

    /// Battery charge 0–100, or nil when there is no battery.
    static func batteryPercentage() -> Int? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for src in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any],
                  let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            return Int((Double(cur) / Double(max) * 100).rounded())
        }
        return nil
    }

    /// One-shot read of (source, percentage) from a SINGLE IOPS blob copy. The
    /// battery hot path (fireBattery) uses this instead of powerSource() +
    /// batteryPercentage(), which would copy the IOPS info blob twice per
    /// notification. pct is -1 when there is no battery (desktop / AC-only).
    static func powerSnapshot() -> (source: String, pct: Int) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return ("", -1) }
        let raw = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() as String?
        let source: String
        switch raw {
        case kIOPMACPowerKey: source = "AC Power"
        case kIOPMBatteryPowerKey: source = "Battery Power"
        default: source = raw ?? ""
        }
        var pct = -1
        if let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for src in sources {
                guard let desc = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? [String: Any],
                      let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                      let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0
                else { continue }
                pct = Int((Double(cur) / Double(max) * 100).rounded())
                break
            }
        }
        return (source, pct)
    }

    /// All screens as top-left global frames; `main` flags the primary.
    static func screensJSON() -> String {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let arr = NSScreen.screens.map { s -> [String: Any] in
            let f = s.frame
            return [
                "x": Double(f.origin.x),
                "y": Double(primaryHeight - f.origin.y - f.height),
                "w": Double(f.width), "h": Double(f.height),
                "main": s == NSScreen.main,
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }

    /// Default route up? The last path the app-wide `NetworkRoute.shared` monitor saw.
    /// Fail-open: before its first update it reports reachable, so a missing answer
    /// never fires "no network" behavior. Thread-safe, synchronous, one atomic load.
    /// Note this is the ROUTE, not the interface list: Tailscale's utun keeps its
    /// 100.x address when the physical network drops, so interface presence cannot
    /// detect a network loss.
    static func networkReachable() -> Bool { NetworkRoute.shared.reachable }

    /// Clamshell (lid) closed? Reads IOKit `AppleClamshellState`. nil when the key
    /// is unavailable (desktops). Cheap enough to poll, but the watcher below makes
    /// polling unnecessary.
    static func lidClosed() -> Bool? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let prop = IORegistryEntryCreateCFProperty(
            entry, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        else { return nil }
        return (prop.takeRetainedValue() as? Bool)
    }
}

/// Default-route state from an NWPathMonitor (replaces SCNetworkReachability on
/// 0.0.0.0, deprecated in macOS 14.4): `.satisfied` is the old `.reachable` without
/// `.connectionRequired`. The monitor runs on its own utility queue; readers on any
/// thread get the last path with one atomic load, never a wait.
final class NetworkRoute: @unchecked Sendable {  // state is one Atomic; the rest is immutable
    /// The one app-wide monitor behind `SystemInfo.networkReachable()`, started on
    /// first use.
    static let shared = NetworkRoute()

    /// 0 = no path seen yet, 1 = down, 2 = up.
    private let state = Atomic<UInt8>(0)
    private let onChange: (@Sendable (Bool) -> Void)?
    private let monitor: NWPathMonitor?

    /// `onChange` runs on the monitor's queue, only when reachability flips; the
    /// first path only seeds the state (SCNetworkReachability never called back on
    /// schedule either). `monitoring: false` is the test seam: feed `update` by hand.
    init(monitoring: Bool = true, onChange: (@Sendable (Bool) -> Void)? = nil) {
        self.onChange = onChange
        monitor = monitoring ? NWPathMonitor() : nil
        monitor?.pathUpdateHandler = { [weak self] path in self?.update(path.status) }
        monitor?.start(queue: DispatchQueue(label: "prosper.network-route", qos: .utility))
    }

    /// Fail-open: true until the first path arrives.
    var reachable: Bool { state.load(ordering: .acquiring) != 1 }

    func update(_ status: NWPath.Status) {
        let now: UInt8 = status == .satisfied ? 2 : 1
        let was = state.exchange(now, ordering: .acquiringAndReleasing)
        if was != 0, was != now { onChange?(now == 2) }
    }
}

// MARK: - App control (§G) / scripting (§P) / keyboard input source (§F)

/// The frontmost app's identity (name / bundle id / pid), cached so reading it is
/// a memory hit instead of a synchronous LaunchServices XPC.
///
/// Why this exists: `NSRunningApplication.localizedName` goes through
/// `_LSCopyApplicationInformation`, which blocks in
/// `xpc_connection_send_message_with_reply_sync`. A Lua eventtap calls
/// `host.apps.frontmost()` on EVERY keystroke, from inside the CGEventTap callback
/// on the main thread — a live sample of the running app caught 8 of 9 samples
/// parked in `mach_msg2_trap` under exactly that chain. An overrunning tap is
/// disabled by the window server, which drops keystrokes system-wide, so this is
/// the same hazard class the 0.25s AX bound in `windowCount` guards against.
///
/// Invalidation: the identity can only change when another app activates, which is
/// exactly `NSWorkspace.didActivateApplicationNotification` — and the note carries
/// the new `NSRunningApplication`, so the one `localizedName` read happens there,
/// off the hot path. It fires for Prosper's own activation too (see
/// `MenuBarController`, which has to filter our bundle id out of the same
/// notification), so self-focus does not strand a stale value.
///
/// Threading: the workspace observer is delivered on the main queue and the tap
/// callback reads on the main thread (`LiveExtensionHostServices.mainSync`), so the
/// state is single-threaded — @MainActor is the whole synchronization story, no lock.
@MainActor
final class FrontmostApp {

    struct Identity: Equatable {
        let name: String
        let bundleID: String
        let pid: Int

        init(name: String, bundleID: String, pid: Int) {
            self.name = name
            self.bundleID = bundleID
            self.pid = pid
        }

        /// Reads `localizedName` — only call where blocking is acceptable.
        init(_ app: NSRunningApplication) {
            self.init(name: app.localizedName ?? "",
                      bundleID: app.bundleIdentifier ?? "",
                      pid: Int(app.processIdentifier))
        }
    }

    static let shared = FrontmostApp()

    private var cached: Identity?
    private let read: @MainActor () -> Identity?

    /// `center` / `read` are seams for tests; production observes NSWorkspace.
    /// The observer is registered BEFORE the first read, so an activation can never
    /// slip between populating the cache and starting to watch for changes.
    init(center: NotificationCenter = NSWorkspace.shared.notificationCenter,
         read: @escaping @MainActor () -> Identity? = {
             NSWorkspace.shared.frontmostApplication.map(Identity.init)
         }) {
        self.read = read
        center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            else { return }
            MainActor.assumeIsolated { self?.update(Identity(app)) }
        }
    }

    /// The cached identity, populated on first read. A nil read (no frontmost app)
    /// is deliberately NOT cached, so the answer can still arrive on a later call.
    var current: Identity? {
        if let cached { return cached }
        cached = read()
        return cached
    }

    /// Replace the cached identity. The activation observer is the only production
    /// caller; tests drive it directly.
    func update(_ identity: Identity) { cached = identity }
}

/// Running-app control + frontmost/window reads via NSWorkspace + Accessibility.
@MainActor
enum AppControl {

    private static func match(_ s: String) -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications
        return apps.first { $0.bundleIdentifier == s }
            ?? apps.first { $0.localizedName?.caseInsensitiveCompare(s) == .orderedSame }
    }

    /// Launch the app if not running, else activate it. Accepts a bundle id or a
    /// localized name (path / .app name fall back to `open`).
    ///
    /// Always routes through `NSWorkspace.openApplication` (LaunchServices), even
    /// for a running app, instead of `NSRunningApplication.activate`. Reason:
    /// `activate` is ignored when WE (Prosper) are a background app and a third
    /// app is frontmost — macOS's focus-stealing guard — so a hotkey-triggered
    /// `launchOrFocus("Ghostty")` did NOTHING unless Prosper itself was frontmost.
    /// LaunchServices performs the activation on our behalf and is not subject to
    /// that restriction, so it focuses a running instance from the background too.
    /// The app bundle `nameOrBundleID` points at, if this Mac has one: the running
    /// instance's bundle, else LaunchServices' answer for a bundle id, else a path.
    /// `nil` means only the by-name last resort in `launchOrFocus` could still find
    /// it — which is also the signal callers use to decide an app shortcut synced
    /// from another Mac has nothing to launch here.
    static func resolvedBundleURL(_ nameOrBundleID: String) -> URL? {
        let ws = NSWorkspace.shared
        if let running = match(nameOrBundleID)?.bundleURL { return running }
        if nameOrBundleID.contains("."),
           let byID = ws.urlForApplication(withBundleIdentifier: nameOrBundleID) { return byID }
        let p = (nameOrBundleID as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        return nil
    }

    static func launchOrFocus(_ nameOrBundleID: String) {
        let ws = NSWorkspace.shared
        guard let url = resolvedBundleURL(nameOrBundleID) else {
            // Last resort: LaunchServices by display name. `open -a` is the
            // non-deprecated stand-in for launchApplication(_:) (no URL API takes a name).
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-a", nameOrBundleID])
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true // launch if needed AND bring frontmost (works from background)
        ws.openApplication(at: url, configuration: cfg)
    }

    /// `{ name, bundleID, pid }` of the frontmost app, or `{}` when there is none.
    /// Served from `FrontmostApp.shared` — an eventtap extension calls this on every
    /// keystroke inside the CGEventTap callback, where the LaunchServices XPC behind
    /// `localizedName` is fatal (see `FrontmostApp`).
    static func frontmostJSON() -> String {
        guard let app = FrontmostApp.shared.current else { return "{}" }
        return json([
            "name": app.name,
            "bundleID": app.bundleID,
            "pid": app.pid,
        ])
    }

    static func hide(bundleID: String) { match(bundleID)?.hide() }

    /// AX window count for the app. Requires Accessibility; 0 when unavailable.
    /// Bounds the cross-process AX call to 0.25s: the default timeout is ~6s, and a
    /// hung target app would otherwise stall the caller that long — fatal if a config
    /// ever calls this from an eventtap (synchronous, on the CGEvent-tap main thread).
    // ponytail: kAXWindowsAttribute counts standard windows incl. minimized ones, so
    // hideAppIfNoWindows treats a minimize-to-Dock like an open window. Matches the
    // common Hammerspoon idiom; filter on AXMinimized per-window if that distinction
    // ever matters.
    static func windowCount(bundleID: String) -> Int {
        guard let app = match(bundleID) else { return 0 }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return 0 }
        return windows.count
    }

    private static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}

/// AppleScript / JXA execution (§P). Privileged — same trust domain as host.shell.
enum Scripting {
    /// Run an AppleScript source string. Returns JSON { ok, output, error }.
    static func runAppleScript(_ source: String) -> String {
        let result = run(source)
        let obj: [String: Any] = ["ok": result.ok, "output": result.output, "error": result.error]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return #"{"ok":false}"# }
        return s
    }

    /// Run an AppleScript IN THIS PROCESS, keeping the AppleScript error number so
    /// callers can tell a specific failure (a name collision, a declined Automation
    /// consent at -1743/-1744) apart from a generic one. Blocks the calling thread
    /// until the target app replies — call it off-main.
    static func run(_ source: String) -> (ok: Bool, output: String, error: String, errorNumber: Int?) {
        var errorInfo: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&errorInfo)
        if let err = errorInfo {
            return (false, "",
                    (err[NSAppleScript.errorMessage] as? String) ?? "script error",
                    err[NSAppleScript.errorNumber] as? Int)
        }
        return (true, result?.stringValue ?? "", "", nil)
    }

    /// True when this app may script `bundleID`. Undetermined → shows the system
    /// prompt (attributed to this app); granted → returns at once; denied → false
    /// without nagging. Sending the events in-process rather than via `osascript`
    /// is what attributes the Automation consent to Prosper itself, so it survives
    /// updates and is re-requested if it was lost.
    ///
    /// From vorssaint-utils `Sources/Vorssaint/Services/ShellSupport.swift`
    /// (`AppleScriptRunner.consentToAutomate`, GPL-3.0, Copyright (C) 2026
    /// Vorssaint); `askUser` is threaded through so a Settings row can READ the
    /// grant without popping a dialog at the user mid-scroll.
    ///
    /// Blocks while the prompt is up — call it off-main.
    static func consentToAutomate(bundleID: String, askUser: Bool = true) -> Bool {
        var target = AEAddressDesc()
        let created = bundleID.withCString { ptr in
            AECreateDesc(typeApplicationBundleID, ptr, bundleID.utf8.count, &target)
        }
        guard created == noErr else { return false }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, askUser) == noErr
    }
}

/// Persisted (default level) so a reverted layout can be diagnosed after the fact:
/// /usr/bin/log show --last 1h --predicate 'process == "ProsperApp" AND subsystem == "eu.illegible.prosper" AND category == "inputswitch"'
private let inputSwitchLog = Logger(subsystem: "eu.illegible.prosper", category: "inputswitch")

/// Keyboard input source via Carbon TIS (§F). Reads are open; set is privileged.
enum KeyboardSource {
    static func currentSourceID() -> String {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return "" }
        return id(of: src) ?? ""
    }

    static func layoutsJSON() -> String {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return "[]" }
        // Only selectable sources: TISCreateInputSourceList(_, false) returns ALL
        // installed sources incl. ones disabled in System Settings. Offering an
        // unselectable source in the picker makes setSource fail forever — the
        // hot path then retries the failing select on every focus change.
        let arr = list.compactMap { src -> [String: String]? in
            guard isSelectable(src), let i = id(of: src) else { return nil }
            return ["id": i, "name": name(of: src) ?? i]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let s = String(data: data, encoding: .utf8) else { return "[]" }
        return s
    }

    // Bumped on every setSource AND every app activation (main thread only). A
    // scheduled re-assert checks this to drop itself once a newer set or a focus
    // change has happened — so a delayed re-apply for app A never clobbers app B.
    nonisolated(unsafe) private static var setGeneration = 0

    /// Focus moved: pending re-asserts belong to the previous app. Called from
    /// `SystemEventWatchers.emitAppActivated` for every activation (#431).
    static func supersedeReasserts() { setGeneration += 1 }

    /// Test seams for the TIS read/select inside setSource and its re-asserts —
    /// tests must never touch the real input source.
    nonisolated(unsafe) static var readCurrent: () -> String = currentSourceID
    nonisolated(unsafe) static var select: (String) -> Bool = selectSource

    static func setSource(_ wantedID: String) -> Bool {
        setGeneration += 1
        let gen = setGeneration
        let before = readCurrent()
        let ok = select(wantedID)
        inputSwitchLog.log("set gen=\(gen) want=\(wantedID, privacy: .public) was=\(before, privacy: .public) ok=\(ok)")
        // macOS keeps a per-app remembered input source and restores it
        // ASYNCHRONOUSLY up to ~1s after the app activates — clobbering the set we
        // just did, so the layout flips to the right one then reverts a moment
        // later. Re-assert at a few points until it sticks. Each re-apply is
        // guarded by the generation, which a newer setSource OR any app activation
        // advances (`supersedeReasserts`), and is a no-op once the current source
        // already matches, so steady state is free. The activation bump covers
        // on_app skipping set_source for the next app (no override/default, or
        // already matching), which would otherwise leave a stale re-assert armed.
        // NOT `frontmostApplication`: it lags didActivateApplication (#431 probe:
        // Slack's activation arrived while it still named Ghostty), so a pid captured
        // here could be the PREVIOUS app — both re-asserts then stood down and
        // macOS's clobber stuck, leaving Slack on the default layout.
        for delay in [0.25, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard gen == setGeneration else {
                    inputSwitchLog.log("reassert gen=\(gen) +\(delay)s dropped (now \(setGeneration))")
                    return
                }
                let now = readCurrent()
                if now == wantedID {
                    inputSwitchLog.log("reassert gen=\(gen) +\(delay)s matching \(now, privacy: .public)")
                } else {
                    let ok = select(wantedID)
                    inputSwitchLog.log("reassert gen=\(gen) +\(delay)s selected \(wantedID, privacy: .public) was=\(now, privacy: .public) ok=\(ok)")
                }
            }
        }
        return ok
    }

    private static func selectSource(_ wantedID: String) -> Bool {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return false }
        for src in list where id(of: src) == wantedID {
            return TISSelectInputSource(src) == noErr
        }
        return false
    }

    // TISSelectInputSource succeeds only when the source is BOTH select-capable
    // (type allows it — input-mode parents etc. are not) AND enabled in System
    // Settings. Filtering on only one lets a disabled source into the picker, which
    // then fails to select forever on the hot path. Require both.
    private static func isSelectable(_ src: TISInputSource) -> Bool {
        boolProp(src, kTISPropertyInputSourceIsSelectCapable) && boolProp(src, kTISPropertyInputSourceIsEnabled)
    }
    private static func boolProp(_ src: TISInputSource, _ key: CFString) -> Bool {
        guard let ptr = TISGetInputSourceProperty(src, key) else { return false }
        return Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue() == kCFBooleanTrue
    }
    private static func id(of src: TISInputSource) -> String? {
        property(src, kTISPropertyInputSourceID)
    }
    private static func name(of src: TISInputSource) -> String? {
        property(src, kTISPropertyLocalizedName)
    }
    private static func property(_ src: TISInputSource, _ key: CFString) -> String? {
        guard let ptr = TISGetInputSourceProperty(src, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }
}

/// URL handling + default-browser control (§O). Reads open; open/set privileged.
enum URLServices {
    /// Open a URL, optionally in a specific browser (bundle id). Returns false on a
    /// malformed URL or when the target app can't be resolved.
    @discardableResult
    static func open(_ urlString: String, bundleID: String?) -> Bool {
        guard let url = URL(string: normalizeScheme(urlString)) else { return false }
        let ws = NSWorkspace.shared
        if let appURL = openTarget(for: url, bundleID: bundleID) {
            noteOpened(urlString)
            // #2477: called from the Lua lane too; the hand-off observes workspace activation on main.
            Task { @MainActor in LinkHandoff.live.deliver(url, to: appURL) }
            return true
        }
        let opened = ws.open(url)
        if opened { noteOpened(urlString) }
        return opened
    }

    /// #2479: links handed to a browser, keyed by normalized string, so OpenedLinkRouter can tell a
    /// listener that opened the link but answered late from one that never opened it. Reached from the
    /// Lua lane and main, so under a lock. shortcut: capped by clearing, links the router never
    /// consumes (palette opens) only ever fill it slowly.
    private static let openedLinks = OSAllocatedUnfairLock(initialState: Set<String>())
    static func noteOpened(_ urlString: String) {
        let key = normalizeScheme(urlString)
        openedLinks.withLock { if $0.count >= 256 { $0.removeAll() }; $0.insert(key) }
    }
    static func forgetOpened(_ urlString: String) {
        let key = normalizeScheme(urlString)
        _ = openedLinks.withLock { $0.remove(key) }
    }
    /// True once if `urlString` was opened since the last forget/take.
    static func takeOpened(_ urlString: String) -> Bool {
        let key = normalizeScheme(urlString)
        return openedLinks.withLock { $0.remove(key) != nil }
    }

    /// The app to open `url` with; nil = let macOS pick its default. The requested
    /// browser when installed. Otherwise the default — unless that is Prosper itself
    /// (it is whenever Prosper is the default browser): handing the link to it would
    /// come straight back as url.open, route to the same missing browser, and loop
    /// forever. Then Safari. Resolution closures are the test seam.
    static func openTarget(
        for url: URL, bundleID: String?,
        appFor: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        defaultAppID: (URL) -> String? = {
            NSWorkspace.shared.urlForApplication(toOpen: $0).flatMap { Bundle(url: $0)?.bundleIdentifier }
        },
        selfIDs: Set<String> = OpenedLinkRouter.selfBundleIDs
    ) -> URL? {
        // A self id is never a target (a rule or fallback naming this app, e.g. a fork's own id, would loop).
        if let bundleID, !selfIDs.contains(bundleID), let app = appFor(bundleID) { return app }
        guard let id = defaultAppID(url), selfIDs.contains(id) else { return nil }
        return appFor(OpenedLinkRouter.safeFallback)
    }

    /// A scheme-less link (e.g. "github.com") parses into a URL with `scheme == nil`,
    /// which NSWorkspace silently refuses to open. Prepend https:// so bare domains
    /// behave like every browser's address bar.
    /// ponytail: only the no-scheme case is rewritten; "localhost:3000" parses
    /// "localhost" AS a scheme and is left as-is. Widen if that bites someone.
    static func normalizeScheme(_ urlString: String) -> String {
        let trimmed = urlString.trimmingCharacters(in: .whitespaces)
        if URL(string: trimmed)?.scheme == nil, !trimmed.isEmpty {
            return "https://" + trimmed
        }
        return urlString
    }

    /// Bundle id of the browser macOS would ACTUALLY launch for an http(s) URL, "" if
    /// none. Resolves the concrete app (NSWorkspace.urlForApplication) rather than
    /// reading the recorded handler string — LaunchServices can hold a dangling
    /// handler id (e.g. a stale/duplicate bundle) that no longer resolves to a real
    /// browser; the old LSCopyDefaultHandlerForURLScheme returned that ghost id and
    /// made "is Prosper default?" report a false positive. urlForApplication returns
    /// what would truly open, so a broken registration honestly reads as not-default.
    static func defaultBrowserBundleID() -> String {
        guard let url = URL(string: "https://example.com"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: url),
              let id = Bundle(url: appURL)?.bundleIdentifier else { return "" }
        return id
    }

    /// Make `bundleID` the default http+https handler. Returns true if both succeed.
    @discardableResult
    static func setDefaultBrowser(_ bundleID: String) -> Bool {
        let http = LSSetDefaultHandlerForURLScheme("http" as CFString, bundleID as CFString)
        let https = LSSetDefaultHandlerForURLScheme("https" as CFString, bundleID as CFString)
        return http == noErr && https == noErr
    }
}

/// #2477: hands a link to a browser that is already running only once that browser is the active
/// app. When a link reaches Prosper (the runner palette activated it, and LaunchServices activates
/// the default browser for the GURL hop) Prosper is frontmost; NSWorkspace.open(withApplicationAt:)
/// activates the browser and delivers the URL asynchronously, in no fixed order. A browser that
/// handles the URL before its activation lands has no main window and opens a NEW window instead
/// of a tab in the window the user was in. So: activate first, open after the activation (or a
/// short timeout, so a refused activation never drops the link). Closures are the test seam.
@MainActor
struct LinkHandoff {
    /// The pid of the frontmost app, nil when none.
    var frontmostPID: () -> pid_t?
    /// The pid of a running app at this bundle URL, nil when it is not running (then the open launches it).
    var runningPID: (_ appURL: URL) -> pid_t?
    /// Activates `pid` and runs `then` once it is active or the wait timed out; exactly once.
    var activateThen: (_ pid: pid_t, _ then: @escaping @MainActor () -> Void) -> Void
    var open: (_ url: URL, _ appURL: URL, _ configuration: NSWorkspace.OpenConfiguration) -> Void

    /// Upper bound on the wait for the browser's activation.
    static let activationTimeout: TimeInterval = 0.3

    func deliver(_ url: URL, to appURL: URL) {
        let open = self.open
        let configuration = NSWorkspace.OpenConfiguration() // activates = true: the browser ends up in front
        guard let pid = runningPID(appURL), pid != frontmostPID() else {
            open(url, appURL, configuration) // not running (a launch) or already active: no race
            return
        }
        activateThen(pid) { open(url, appURL, configuration) }
    }

    /// The live wait, its effects as parameters (the test seam). A refused activation (`activate`
    /// returns false: Prosper is not active, e.g. a GURL from another app) opens at once, no timer.
    static func wait(_ pid: pid_t, _ then: @escaping @MainActor () -> Void,
                     activate: (pid_t) -> Bool,
                     observe: (pid_t, @escaping @MainActor () -> Void) -> () -> Void,
                     after: (TimeInterval, @escaping @MainActor () -> Void) -> Void) {
        let once = OnceAction(then)
        // Observe before activating, so an activation that lands at once is not missed.
        once.cleanup = observe(pid) { once.fire() }
        if !activate(pid) { once.fire(); return }
        after(activationTimeout) { once.fire() }
    }

    static let live = LinkHandoff(
        frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        runningPID: { appURL in
            guard let id = Bundle(url: appURL)?.bundleIdentifier else { return nil }
            return NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .first { !$0.isTerminated }?.processIdentifier
        },
        activateThen: { pid, then in
            LinkHandoff.wait(pid, then,
                 activate: { NSRunningApplication(processIdentifier: $0)?.activate() ?? false },
                 observe: { pid, onActive in
                     let center = NSWorkspace.shared.notificationCenter
                     let token = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                    object: nil, queue: .main) { note in
                         let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                         guard activated?.processIdentifier == pid else { return }
                         MainActor.assumeIsolated { onActive() }
                     }
                     return { center.removeObserver(token) }
                 },
                 after: { delay, body in
                     DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { body() } }
                 })
        },
        open: { url, appURL, configuration in
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
        })
}

/// Runs its action on the first `fire()` only (activation and timeout both fire; the link opens once).
@MainActor
final class OnceAction {
    private var action: (@MainActor () -> Void)?
    var cleanup: (() -> Void)?
    init(_ action: @escaping @MainActor () -> Void) { self.action = action }
    func fire() {
        guard let run = action else { return }
        action = nil
        cleanup?()
        cleanup = nil
        run()
    }
}

/// Every link Prosper receives as the default browser goes through here: a GURL
/// event, an opened .html file (odoc -> application(_:open:), as a file:// URL), or
/// either one arriving at a cold launch. Never drops a link: every `url.open`
/// listener is asked in turn, and when none answers "handled" (no listener, a
/// listener that declined, returned nothing, threw or ran out of budget) Prosper
/// opens it itself, once, in the dispatcher's saved fallback browser, else Safari,
/// never Prosper (that would bounce the link straight back here forever).
@MainActor
final class OpenedLinkRouter {
    /// The id that is this app: the running bundle's (a dev build or a fork signs
    /// under another id), the shipped one only when the bundle has none.
    nonisolated static let selfBundleIDs = selfIDs(running: Bundle.main.bundleIdentifier)
    nonisolated static func selfIDs(running: String?) -> Set<String> { [running ?? "eu.illegible.prosper"] }
    nonisolated static let safeFallback = "com.apple.Safari"
    /// The one answer that keeps the fallback closed; anything else, nil or a throw is "not handled".
    nonisolated static let handledAnswer = "handled"

    /// One `url.open` listener: asked with the payload JSON, answers its handler's result.
    typealias Listener = @MainActor (_ payloadJSON: String) async throws -> String?
    private let listeners: () -> [Listener]
    private let fallbackBrowser: () -> String?
    /// Native open seam; tests replace it so nothing is ever opened.
    private let open: (_ url: String, _ bundleID: String) -> Void
    private let selfIDs: Set<String>
    /// Links delivered before the extensions are loaded (a cold launch by a link or
    /// file arrives before applicationDidFinishLaunching). nil once `ready()` ran.
    private var pending: [String]? = []

    init(listeners: @escaping () -> [Listener],
         fallbackBrowser: @escaping () -> String?,
         open: @escaping (_ url: String, _ bundleID: String) -> Void = { URLServices.open($0, bundleID: $1) },
         selfIDs: Set<String> = OpenedLinkRouter.selfBundleIDs) {
        self.listeners = listeners
        self.selfIDs = selfIDs
        self.fallbackBrowser = fallbackBrowser
        self.open = open
    }

    /// Returns the delivery task (nil while queued or with no listener: then it is
    /// already done); the app ignores it, tests await it.
    @discardableResult
    func receive(_ urlString: String) -> Task<Void, Never>? {
        if pending != nil { pending?.append(urlString); return nil }
        let asked = listeners()
        guard !asked.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["url": urlString]),
              let payload = String(data: data, encoding: .utf8) else {
            openFallback(urlString)
            return nil
        }
        URLServices.forgetOpened(urlString)
        return Task { @MainActor in
            var handled = false
            // In order, each one asked even after an earlier one erred or handled (the event stays a broadcast).
            for listener in asked {
                do {
                    if try await listener(payload) == Self.handledAnswer { handled = true }
                } catch {
                    continue // an error is not handled: the fallback below still opens
                }
            }
            // #2479: a listener that opened the link but answered after its budget came back nil.
            let openedMeanwhile = URLServices.takeOpened(urlString)
            if !handled && !openedMeanwhile { openFallback(urlString) }
        }
    }

    private func openFallback(_ urlString: String) {
        var browser = fallbackBrowser() ?? ""
        if browser.isEmpty || selfIDs.contains(browser) { browser = Self.safeFallback }
        open(urlString, browser)
    }

    /// Extensions are loaded: deliver anything that arrived before, in order.
    @discardableResult
    func ready() -> [Task<Void, Never>] {
        let queued = pending ?? []
        pending = nil
        return queued.compactMap { receive($0) }
    }
}

// MARK: - Power edge dedup

/// Collapses repeated, identical power readings to a single edge. Both the IOPS
/// run-loop source and the notify(3) `…powersources.source` key fire repeatedly
/// with unchanged readings; without this an instant key floods openlid's Lua
/// handler (the storm that hung the app in v2.114.0). Pure value type → unit
/// tested in isolation, no IOKit needed. The decision is the battery hot path's
/// guard, so it must stay sub-µs.
struct PowerEdgeFilter {
    private var lastSource: String?
    private var lastPct: Int?

    /// True exactly when (source, pct) differs from the last accepted reading.
    /// Mutates the stored last-reading on a true result.
    mutating func shouldEmit(source: String, pct: Int) -> Bool {
        guard source != lastSource || pct != lastPct else { return false }
        lastSource = source
        lastPct = pct
        return true
    }
}

// MARK: - Native watchers → registry events

/// Owns the live native watchers (battery, network, wake, lid) and forwards each
/// transition to the extension registry as a broadcast event. Started lazily by the
/// app only while at least one enabled extension subscribes to the relevant event,
/// so a machine with no power-aware extension pays nothing.
@MainActor
final class SystemEventWatchers {

    /// Emits (eventName, payloadJSON) for the registry to broadcast. Set by the app.
    var emit: ((String, String) -> Void)?

    /// Cheap live gate consulted ONLY for the high-frequency `app.activated` event
    /// (fires on every focus/Cmd-Tab) before its JSON payload is built — returns
    /// false when no enabled extension subscribes, skipping the allocation entirely.
    /// nil = always emit (tests / unset). Rare hardware events aren't gated.
    var shouldEmit: ((String) -> Bool)?

    private var runLoopSource: CFRunLoopSource?
    private var powerNotifyToken: Int32 = -1  // NOTIFY_TOKEN_INVALID
    private var powerEdge = PowerEdgeFilter()
    private var networkRoute: NetworkRoute?
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var lockObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var activateObserver: NSObjectProtocol?
    private var lastLidClosed: Bool?
    private var pmNotifyPort: IONotificationPortRef?
    private var pmInterest: io_object_t = 0
    private var started = false

    /// Start watchers (idempotent). Call after the registry is wired; safe to call
    /// again after extensions toggle — it only starts once.
    func start() {
        guard !started else { return }
        started = true
        startBattery()
        startNetwork()
        startWakeAndScreen()
        startAppActivation()
    }

    // Frontmost-app changes via NSWorkspace activation notifications.
    private func startAppActivation() {
        let wc = NSWorkspace.shared.notificationCenter
        activateObserver = wc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated {
                self?.emitAppActivated(bundleID: app.bundleIdentifier ?? "",
                                       name: app.localizedName ?? "",
                                       pid: Int(app.processIdentifier))
            }
        }
    }

    /// Forward an app activation, skipping the JSON payload build when nothing
    /// subscribes. Extracted from the NSWorkspace observer so the gate is testable.
    func emitAppActivated(bundleID: String, name: String, pid: Int) {
        KeyboardSource.supersedeReasserts() // before the gate: HyperKey's cycle re-asserts too
        guard shouldEmit?("app.activated") ?? true else { return }
        emit?("app.activated", Self.json(["bundleID": bundleID, "name": name, "pid": pid]))
    }

    /// Forwards a screen lock/unlock edge. Extracted from the distributed-notification
    /// observers so the payload is testable without actually locking the screen.
    /// Same `{ "<state>": bool }` shape as `lid.changed`.
    func emitScreenLocked(_ locked: Bool) {
        emit?("screen.locked", Self.json(["locked": locked]))
    }

    // Battery / power-source changes via IOPSNotificationCreateRunLoopSource.
    private func startBattery() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<SystemEventWatchers>.fromOpaque(ctx).takeUnretainedValue()
            // Source is added to the MAIN run loop → callback is already on the
            // main thread; assumeIsolated avoids a per-event Task allocation.
            MainActor.assumeIsolated { me.fireBattery() }
        }, ctx)?.takeRetainedValue() else { return }
        runLoopSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)

        // IOPSNotificationCreateRunLoopSource is coalesced with the battery
        // time-remaining recompute, so AC plug/unplug edges arrive seconds late.
        // This notify(3) key fires the instant the adapter state flips. Both
        // sources funnel into fireBattery, which edge-dedups — so a chatty key
        // can never flood the Lua VM (the bug that sank the first attempt).
        // ponytail: token leaked for app lifetime (singleton, like the other
        // watchers here); add a teardown only if this class ever gets a stop().
        notify_register_dispatch("com.apple.system.powersources.source",
                                 &powerNotifyToken, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fireBattery() }
        }
    }

    private func fireBattery() {
        let snap = SystemInfo.powerSnapshot()  // one IOPS blob copy, not two
        // Only broadcast on a real edge; a chatty notify key cannot flood the VM.
        guard powerEdge.shouldEmit(source: snap.source, pct: snap.pct) else { return }
        emit?("battery.changed", Self.json(["powerSource": snap.source, "percentage": snap.pct]))
    }

    // Default-route reachability edges. The monitor lives as long as this
    // singleton (no stop(), like the other watchers here); main is touched only
    // to deliver an edge.
    private func startNetwork() {
        networkRoute = NetworkRoute { [weak self] reachable in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.emitNetworkChanged(reachable) } }
        }
    }

    /// Same `{ "reachable": bool }` payload as before; split out so it is testable.
    func emitNetworkChanged(_ reachable: Bool) {
        emit?("network.changed", Self.json(["reachable": reachable]))
    }

    // Wake (NSWorkspace) + screen-change (drives lid transitions natively, replacing
    // Hammerspoon's 2 s clamshell poll).
    private func startWakeAndScreen() {
        let wc = NSWorkspace.shared.notificationCenter
        wakeObserver = wc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.emit?("system.wake", "{}") }
        }
        // Mirror of wake. `willSleep` is posted before the machine goes down, so a
        // handler gets its (short) chance to run; nothing is guaranteed to finish.
        sleepObserver = wc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.emit?("system.sleep", "{}") }
        }
        // Screen lock/unlock exists only as a DISTRIBUTED notification — there is no
        // NSWorkspace or other public equivalent. Undocumented but stable for a
        // decade; the failure mode if Apple ever drops it is "the event never fires",
        // never a crash.
        let dnc = DistributedNotificationCenter.default()
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            lockObservers.append(dnc.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.emitScreenLocked(locked) }
            })
        }
        lastLidClosed = SystemInfo.lidClosed()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkLid() }
        }
        startClamshellWatch()
    }

    /// Real clamshell edges straight from IOPMrootDomain. The screen-parameters
    /// notification above only fires when the DISPLAY LIST changes — closing the lid
    /// with no external display attached (and the keep-awake override holding the Mac
    /// up) never changed it, so `lid.changed` was simply never emitted and the
    /// lock-on-lid-close action silently didn't run. Any general-interest message is
    /// re-checked (they're rare); `checkLid` dedups, so extra wakeups cost nothing.
    private func startClamshellWatch() {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return }
        defer { IOObjectRelease(root) }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        pmNotifyPort = port
        IONotificationPortSetDispatchQueue(port, .main)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { ctx, _, _, _ in
            guard let ctx else { return }
            let me = Unmanaged<SystemEventWatchers>.fromOpaque(ctx).takeUnretainedValue()
            MainActor.assumeIsolated { me.checkLidNowAndSettled() }
        }, ctx, &pmInterest)
    }

    /// Check immediately, then once more after the power stack settles: the message
    /// can beat the `AppleClamshellState` registry update, and a missed edge has no
    /// second chance (nothing else fires). The re-check is a no-op on the common path.
    private func checkLidNowAndSettled() {
        checkLid()
        SlackTimer.onMain(after: 1) { [weak self] in
            MainActor.assumeIsolated { self?.checkLid() }
        }
    }

    private func checkLid() {
        let closed = SystemInfo.lidClosed()
        guard closed != lastLidClosed, let closed else { return }
        lastLidClosed = closed
        // Opening the lid means the user is physically present — hard-release any
        // remote-session keep-awake hold (a clamshell-only concept, incl. a sticky
        // remote-wake promote hold) so normal power management resumes. Routed
        // through the apply chain so it can't reorder against an in-flight
        // lid / remote-wake op.
        if !closed {
            LidSleepHelper.enqueueApply { _ = await LidSleepHelper.clearRemoteSession() }
        }
        emit?("lid.changed", Self.json(["closed": closed]))
    }

    private static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}
