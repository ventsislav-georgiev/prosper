import AppKit
import ApplicationServices
import Carbon
import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Network
import notify
import ProsperExtensionsMac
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

/// #2750: the pmset lid half of the per-extension resource registry; the power-assertion half moved to
/// ProsperExtensionsMac (ExtensionResources). Tracks which extensions hold the pmset lid override, keyed by
/// extension id, so the host can tear it down when an extension is disabled, reset, or the app quits.
/// Thread-safe (lock-guarded).
final class ExtensionLidResources: @unchecked Sendable {

    static let shared = ExtensionLidResources()

    private let lock = NSLock()
    /// Extensions that currently hold the pmset disable-lid-sleep override.
    private var lidSleepDisabledBy: Set<String> = []
    /// #1550: the generation whose take holds each key ("extID\u{1}lid"); see release(_:owner:).
    private var owners: [String: Int] = [:]

    private static func key(_ extID: String, _ name: String) -> String { "\(extID)\u{1}\(name)" }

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

    /// Release the lid record owned by one extension. Returns whether the pmset lid
    /// override was held (so the caller can run the `pmset -a disablesleep 0` reset).
    @discardableResult
    func releaseAll(extID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        for k in owners.keys where k.hasPrefix("\(extID)\u{1}") { owners[k] = nil }
        let hadLid = lidSleepDisabledBy.remove(extID) != nil
        return hadLid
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
        if !locked { LidSleepHelper.retryNow() }   // #2871: a locked screen may be why macOS refused the helper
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
