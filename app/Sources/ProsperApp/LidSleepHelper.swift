import ProsperExtensionsMac
import Foundation
import ServiceManagement
import ProsperHelperProtocol
import os

/// Client for the privileged lid-sleep helper daemon (`ProsperHelper`). It is
/// what makes "keep awake with the lid closed" work with NO sudoers entry: the
/// daemon flips `pmset -a disablesleep` as root, and this type registers it via
/// SMAppService and drives it over XPC.
///
/// Everything here is LAZY and opt-in. Nothing is registered at app launch — the
/// daemon is installed only the first time the openlid extension actually asks to
/// disable lid sleep (`set_disable_lid_sleep(true)`). If that never happens (user
/// disabled openlid, or never toggled it on), no background item is ever created.
/// The connection's lifetime mirrors the override: turning it off tears the
/// connection down, the daemon resets the setting and idle-exits → zero resident
/// memory when unused. A crash drops the connection, so the daemon never leaves
/// the lid wedged awake.
///
/// THREADING: every `SMAppService` call here (`.status`, `.register()`) is a
/// SYNCHRONOUS IPC to `smd` that can block for many seconds when the service
/// database is busy or the item awaits approval. Those calls must NEVER run on
/// the main thread or the Lua VM thread — doing so froze the whole app (settings
/// spinner stuck, openlid toast/shortcut dead). So: status reads are served from
/// a persisted cache (`isEnabled`, instant + non-blocking, refreshed off-main),
/// and registration runs on a detached background task.
@MainActor
enum LidSleepHelper {
    nonisolated private static let log = Logger(subsystem: "eu.illegible.prosper", category: "lidhelper")
    private static var connection: NSXPCConnection?

    // nonisolated: stateless (a fresh SMAppService each call, touches no shared
    // mutable state), so it can run on any background thread.
    nonisolated private static var service: SMAppService {
        SMAppService.daemon(plistName: "\(helperLabel).plist")
    }

    // MARK: - Cached status (never blocks the caller)

    nonisolated private static let cacheKey = "prosper.lidHelper.enabled"
    nonisolated private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cacheLoaded = false
    nonisolated(unsafe) private static var cachedEnabled = false
    nonisolated(unsafe) private static var refreshInFlight = false

    /// Whether the background item is approved + enabled. Drives the openlid
    /// settings "Background Helper" permission row.
    ///
    /// Returns the last-known value INSTANTLY (persisted across launches) and kicks
    /// a single background refresh of the real `smd` status. It never blocks — the
    /// `.status` IPC that used to stall the settings row for ~a minute now happens
    /// off-main, and the row reads the cache. A first-ever launch reads `false`
    /// until the first refresh lands; the Re-check button forces a fresh read.
    nonisolated static var isEnabled: Bool {
        cacheLock.lock()
        if !cacheLoaded {
            cachedEnabled = Preferences.defaults.bool(forKey: cacheKey)
            cacheLoaded = true
        }
        let value = cachedEnabled
        let kick = !refreshInFlight
        if kick { refreshInFlight = true }
        cacheLock.unlock()
        if kick { Task.detached(priority: .utility) { _ = refreshEnabled() } }
        return value
    }

    /// Blocking `SMAppService.status` read. OFF-MAIN ONLY. Updates + persists the
    /// cache. Returns the fresh value.
    @discardableResult
    nonisolated static func refreshEnabled() -> Bool {
        let v = (service.status == .enabled)
        storeCache(v)
        return v
    }

    // MARK: - Settings permission row ("anything for the user to do?")

    /// Drives the openlid "Background Helper" permission badge. "Granted" here means
    /// the USER has nothing to do in System Settings — which is every status EXCEPT
    /// `.requiresApproval`. Rationale: registration is lazy and auto-enables on
    /// `register()` (no approval prompt) on a properly signed build, and it happens
    /// on demand the moment lid-sleep / remote-wake is switched on — so a not-yet-
    /// registered helper needs no user action and must read as granted, not "Open".
    /// The ONLY actionable state is a pending Login-Items approval. Distinct from
    /// `isEnabled` (the residency flag that gates re-pin/heal): a helper can be
    /// "granted" (nothing to do) while not yet enabled/registered.
    ///
    /// Instant + non-blocking, mirroring `isEnabled`: returns the persisted value and
    /// kicks one off-main refresh. Defaults to `true` (optimistic — don't nag before
    /// the first probe lands); the refresh flips it to false only if an approval is
    /// genuinely pending.
    nonisolated static var permissionResolved: Bool {
        cacheLock.lock()
        if !approvalCacheLoaded {
            approvalOK = Preferences.defaults.object(forKey: approvalCacheKey) as? Bool ?? true
            approvalCacheLoaded = true
        }
        let value = approvalOK
        let kick = !approvalRefreshInFlight
        if kick { approvalRefreshInFlight = true }
        cacheLock.unlock()
        if kick { Task.detached(priority: .utility) { _ = refreshPermissionResolved() } }
        return value
    }

    /// Blocking authoritative read for `permissionResolved`. OFF-MAIN ONLY.
    @discardableResult
    nonisolated static func refreshPermissionResolved() -> Bool {
        let v = (service.status != .requiresApproval)
        cacheLock.lock()
        approvalOK = v; approvalCacheLoaded = true; approvalRefreshInFlight = false
        cacheLock.unlock()
        Preferences.defaults.set(v, forKey: approvalCacheKey)
        return v
    }

    nonisolated private static let approvalCacheKey = "prosper.lidHelper.permissionResolved"
    nonisolated(unsafe) private static var approvalCacheLoaded = false
    nonisolated(unsafe) private static var approvalOK = true
    nonisolated(unsafe) private static var approvalRefreshInFlight = false

    nonisolated private static func storeCache(_ v: Bool) {
        cacheLock.lock()
        cachedEnabled = v
        cacheLoaded = true
        refreshInFlight = false
        cacheLock.unlock()
        Preferences.defaults.set(v, forKey: cacheKey)
    }

    // MARK: - Registration (off-main)

    enum RegisterOutcome: Sendable {
        case enabled, needsApproval, failed
        var migrationResult: HelperMigration.RegisterResult {
            switch self {
            case .enabled: return .enabled
            case .needsApproval: return .needsApproval
            case .failed: return .failed
            }
        }
    }

    // SMAppService pins the daemon registration to the bundle version present at
    // register() time. A Sparkle in-place update swaps the binary but NOT the
    // registration → launchd refuses to spawn the new daemon (exits EX_CONFIG 78,
    // KeepAlive crash-loops it) and every XPC call dies silently. status stays
    // .enabled, so we'd otherwise never re-register. Track the version we last
    // registered and force a fresh unregister+register on drift.
    nonisolated private static let registeredVersionKey = "prosper.lidHelper.registeredVersion"
    nonisolated private static var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? ""
    }
    // Serialize registration: launch-heal, openlid on_launch re-arm, the settings
    // Re-check button, and a feature toggle can all call registerIfNeeded() on
    // separate detached tasks at once. Without this they'd race unregister()+
    // register() on the same item — the loser's register() throws "already
    // registered" → .failed → spurious Login Items popup + cache flicker. The lock
    // makes the second caller re-read the now-healed status (version already stored)
    // and no-op. ponytail: held across the blocking smd IPC (rare, off-main).
    /// internal (not private) only so the test can hold it and prove sharedRegistration does not wait on it.
    nonisolated static let registerLock = NSLock()

    /// The blocking SMAppService registration logic. OFF-MAIN ONLY (run via the
    /// detached task in `ensureRegistered`). Pure status/register IPC — no UI.
    nonisolated private static func registerIfNeeded() -> RegisterOutcome {
        registerLock.lock()
        defer { registerLock.unlock() }
        // launchd refuses a quarantined daemon plist; proceed anyway (the user may
        // have cleared it another way) but make a failed strip visible.
        let strip = QuarantineStripper.waitForStrip()
        if !strip.isClean { log.error("registering with quarantine still present: \(String(describing: strip), privacy: .public)") }
        let svc = service
        // Stale-registration self-heal: enabled but registered under a different app
        // version means a Sparkle in-place update swapped the daemon binary out from
        // under launchd's pinned registration → EX_CONFIG crash-loop, both features
        // dead. Drop it and force a fresh register so launchd re-pins to this binary.
        // We do NOT re-read status after unregister() to route — SMAppService status
        // can lag the unregister, and a stale .enabled read would make us record the
        // new version + return enabled WITHOUT re-registering, killing the daemon for
        // good. So the drift path always calls forceRegister.
        if svc.status == .enabled,
           Preferences.defaults.string(forKey: registeredVersionKey) != currentVersion {
            try? svc.unregister()
            return forceRegister(svc)
        }
        switch svc.status {
        case .enabled:
            Preferences.defaults.set(currentVersion, forKey: registeredVersionKey)
            return .enabled
        case .requiresApproval:
            return .needsApproval
        default:
            return forceRegister(svc)
        }
    }

    /// register() + classify the resulting status. Records the registered version on
    /// success so the drift check above stays quiet until the next update.
    nonisolated private static func forceRegister(_ svc: SMAppService) -> RegisterOutcome {
        do {
            try svc.register()
        } catch {
            // ponytail: a drift unregister that hasn't landed yet can make this throw
            // "already registered"; we return .failed and retry on the next launch/toggle
            // rather than thrash. The daemon stays as-is (crash-looping but registered).
            log.error("lid helper register failed: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
        Task { @MainActor in FanControlHelper.helperMayHaveChanged() }   // entry 1208: a new registration may change which helper answers
        switch svc.status {
        case .enabled:
            Preferences.defaults.set(currentVersion, forKey: registeredVersionKey)
            return .enabled
        case .requiresApproval: return .needsApproval
        default: return .failed
        }
    }

    // Single-flight for the async callers: N concurrent ensureRegistered calls share
    // ONE detached registration, so a wedged smd pins one pool thread, not one per
    // retry. Its own lock (never held across IPC) — registerLock is held for the
    // whole smd round-trip. The sync entry points (migration, heal) still call
    // registerIfNeeded() directly and serialize on registerLock as before.
    /// internal (not private) only so the test can hold it and prove callers serialize on it.
    nonisolated static let inFlightLock = NSLock()
    nonisolated(unsafe) private static var inFlight: Task<RegisterOutcome, Never>?
    /// Test seam: the blocking registration the shared task runs.
    nonisolated(unsafe) static var registration: @Sendable () -> RegisterOutcome = { registerIfNeeded() }

    nonisolated static func sharedRegistration() -> Task<RegisterOutcome, Never> {
        inFlightLock.withLock {
            if let t = inFlight { return t }
            let t = Task.detached(priority: .userInitiated) {
                let outcome = registration()
                inFlightLock.withLock { inFlight = nil }
                return outcome
            }
            inFlight = t
            return t
        }
    }

    /// Register the daemon if needed, running the blocking SMAppService work on a
    /// background task so a slow `smd` cannot freeze the app. Returns true once
    /// enabled. When macOS needs the user to OK the background item, presents the
    /// approval modal (`HelperApproval`, which guides them to Login Items) and
    /// returns false. `feature` is the human label shown in that modal. Called from
    /// `setDisabled(true)`, the remote-wake / sleep-now / fan paths, and the settings
    /// permission row's Open button — always on explicit action or launch re-apply.
    @discardableResult
    static func ensureRegistered(feature: String = "This feature", presentModal: Bool = true) async -> Bool {
        await ensureRegisteredOutcome(feature: feature, presentModal: presentModal) == .enabled
    }

    /// `ensureRegistered` keeping `.needsApproval` apart from `.failed`: the phone's fan
    /// commands name the Login Items fix instead of showing the modal (#728).
    static func ensureRegisteredOutcome(feature: String, presentModal: Bool) async -> RegisterOutcome {
        let outcome = await sharedRegistration().value
        switch outcome {
        case .enabled:
            storeCache(true)
        case .needsApproval:
            storeCache(false)
            // The settings "Background Helper → Open" row opens Login Items itself, so
            // it suppresses the modal (presentModal: false) to avoid double-prompting.
            if presentModal { HelperApproval.presentNeedsApproval(feature: feature) }
        case .failed:
            storeCache(false)
        }
        return outcome
    }

    // MARK: - Legacy label migration (one-time, on launch)

    nonisolated private static let labelMigratedKey = "prosper.helper.labelMigrated"

    /// v2.96–v2.11x registered the daemon under the legacy label `…lidhelper`. The
    /// label is now the generic `…helper`, and the bundle no longer ships the old
    /// plist, so that SMAppService item is orphaned (launchd can't spawn it). Drop
    /// it once; if lid-sleep was enabled, register the NEW item so the override keeps
    /// working across the upgrade with no user action. Off-main (blocking smd IPC),
    /// guarded by a one-shot flag. Idempotent and safe for never-enabled users (the
    /// legacy item just isn't registered → unregister is a no-op).
    nonisolated static func migrateLegacyLabelOnLaunch() {
        guard !Preferences.defaults.bool(forKey: labelMigratedKey) else { return }
        // Snapshot the legacy enabled flag SYNCHRONOUSLY, before spawning any task —
        // a concurrent `isEnabled`→`refreshEnabled()` (heal, settings) would otherwise
        // flip `cacheKey` to false against the not-yet-registered new label and we'd
        // skip the re-pin, silently killing the override for an upgrading user.
        let wasEnabled = Preferences.defaults.bool(forKey: cacheKey)
        Task.detached(priority: .utility) {
            let legacy = SMAppService.daemon(plistName: "\(legacyHelperLabel).plist")
            if legacy.status != .notRegistered { try? await legacy.unregister() }
            // Re-pin under the new label so an existing lid-sleep user doesn't silently
            // lose the override on upgrade. The new label is a DISTINCT Login-Items item,
            // so if macOS makes the user re-approve it, guide them with the modal instead
            // of failing silently (openlid may not re-arm on launch). The branching
            // (cache, modal, when to mark migrated) lives in the pure HelperMigration.plan.
            let result = wasEnabled ? registerIfNeeded().migrationResult : nil
            let plan = HelperMigration.plan(wasEnabled: wasEnabled, result: result)
            if let cache = plan.cacheEnabled { storeCache(cache) }
            if plan.showApprovalModal {
                await MainActor.run {
                    HelperApproval.presentNeedsApproval(feature: "Keep awake with the lid closed")
                }
            }
            // markMigrated == false on a failed re-pin → next launch retries (the legacy
            // unregister is idempotent, so retrying is safe).
            if plan.markMigrated { Preferences.defaults.set(true, forKey: labelMigratedKey) }
        }
    }

    /// Heal a stale post-update daemon registration at app launch, regardless of
    /// which (if any) feature is re-applied this session. on_launch re-arms lid
    /// sleep — which heals via `ensureRegistered` — but NOT remote-wake, so a
    /// remote-wake-only user would otherwise never self-heal after a Sparkle update
    /// (stale registration → launchd EX_CONFIG crash-loop, both features dead).
    ///
    /// NEVER registers anything for a user who hasn't enabled lid-sleep or
    /// remote-wake: the cached `isEnabled` flag is false for them (instant, no smd
    /// IPC) so we return before touching SMAppService. We only ever re-pin an item
    /// that is ALREADY registered (`.enabled`); an enabled-then-disabled user keeps
    /// their registration (disable doesn't unregister) so it's re-pinned harmlessly
    /// and the daemon just idle-exits. A `.requiresApproval` item is left for the
    /// explicit toggle path to surface. This call never opens Login Items — it
    /// drives `registerIfNeeded` directly, not `ensureRegistered`, so the rare
    /// re-approval case stays silent at launch and surfaces on next settings/toggle.
    nonisolated static func healStaleRegistrationOnLaunch() {
        // Let the label migration own the first post-upgrade launch: it re-pins under
        // the new label, and heal's `isEnabled`→`refreshEnabled()` against the not-yet-
        // registered new label would otherwise race-clobber the cache the migration
        // reads. Once migrated (set only after a successful re-pin), heal resumes.
        guard Preferences.defaults.bool(forKey: labelMigratedKey) else { return }
        guard isEnabled else { return }   // cached: false for never-enabled → no IPC, no registration
        Task.detached(priority: .utility) {
            guard service.status == .enabled else { return }   // real status; skip pending-approval / removed
            _ = registerIfNeeded()   // version match → no-op; drift → unregister+register
        }
    }

    // MARK: - Serial apply chain (order-preserving, non-blocking, drops nothing)

    nonisolated private static let chainLock = NSLock()
    nonisolated(unsafe) private static var applyChain: Task<Void, Never> = Task {}

    /// Enqueue a lid-override apply. The chain is appended SYNCHRONOUSLY on the
    /// caller's thread (the single-threaded Lua VM → strict call order), and each op
    /// awaits the previous one, so set(true)/set(false) apply in exactly the order
    /// issued and NONE are dropped. This replaced a last-writer-wins coalescer that
    /// could silently drop a pending set(true) when any set(false) followed it
    /// (launch stale-reset, teardown, a quick unplug/replug) — which left the Mac
    /// sleeping on lid close despite the override being "on". Returns immediately;
    /// the VM never blocks on the privileged XPC / SMAppService IPC.
    nonisolated static func enqueueApply(_ op: @escaping @Sendable () async -> Void) {
        chainLock.lock()
        let prev = applyChain
        applyChain = Task { await prev.value; await op() }
        chainLock.unlock()
    }

    /// The extension host's lid-override set/release (#1549). A test seam: rows swap in a fake so the live
    /// caffeinateSetDisableLidSleep and resetResources run with no XPC or pmset. The app keeps setDisabled.
    nonisolated(unsafe) static var applyExtensionOverride: @Sendable (Bool) async -> Bool = { await LidSleepHelper.setDisabled($0) }

    private static func makeConnection() -> NSXPCConnection {
        let c = NSXPCConnection(machServiceName: helperMachServiceName, options: .privileged)
        c.remoteObjectInterface = NSXPCInterface(with: ProsperHelperProtocol.self)
        // @Sendable: XPC calls it on its own queue, never inferred MainActor (#477).
        // c is only compared by identity, on main.
        nonisolated(unsafe) let conn = c
        let clear: @Sendable () -> Void = { Task { @MainActor in if connection === conn { connection = nil } } }
        c.invalidationHandler = clear
        c.interruptionHandler = clear
        c.resume()
        return c
    }

    /// Set the clamshell-sleep override. `on == true` lazily registers + launches
    /// the daemon and opens the connection; `on == false` clears it and tears the
    /// connection down (daemon resets + idle-exits). Returns whether it took effect.
    @discardableResult
    static func setDisabled(_ on: Bool) async -> Bool {
        if on {
            if isSleepSuppressed() {
                TraceLog.emit("setDisabled(true) suppressed: sleep requested — holding sleep open until full wake")
                return false
            }
            guard await ensureRegistered(feature: "Keep awake with the lid closed") else { return false }
            let c = connection ?? makeConnection()
            connection = c
            let ok = await call(c, on: true)
            if ok {
                holdsLidOverride = true
            } else {
                // XPC error: the connection may be dead. Drop it so the next
                // attempt builds a fresh one instead of reusing a corpse (the
                // invalidation handler may not have fired yet).
                c.invalidate()
                if connection === c { connection = nil }
            }
            return ok
        } else {
            holdsLidOverride = false
            guard let c = connection else { return true } // already off
            let ok = await call(c, on: false)
            // Keep the connection alive if remote-wake or a live session still needs it.
            if !remoteWakeEnabled && !holdsRemoteSession {
                c.invalidate()
                connection = nil
            }
            return ok
        }
    }

    private static func call(_ c: NSXPCConnection, on: Bool) async -> Bool {
        await withCheckedContinuation { cont in
            let once = ResumeOnce(cont)
            // @Sendable strips @MainActor isolation from these handlers. They run on
            // NSXPCConnection's private dispatch queue; without it they'd inherit the
            // enum's @MainActor isolation and SIGTRAP on Swift's executor check
            // (`dispatch_assert_queue`) when XPC calls them off-main. `once` is the
            // only captured state and is thread-safe.
            let proxy = c.remoteObjectProxyWithErrorHandler { @Sendable err in
                Self.log.error("lid helper set(\(on)) failed: \(err.localizedDescription, privacy: .public)")
                once.resume(false)
            } as? ProsperHelperProtocol
            guard let proxy else { once.resume(false); return }
            once.armTimeout()
            proxy.setLidSleepDisabled(on) { @Sendable ok in once.resume(ok) }
        }
    }

    /// Resume a checked continuation exactly once, with a hard timeout. A daemon that
    /// has idle-exited (or is mid-relaunch, or speaks an older protocol missing the
    /// called selector) may invoke NEITHER the reply block NOR the error handler — the
    /// `await` would then hang forever and, because these calls run on the serial
    /// `enqueueApply` chain, wedge every later op (re-toggle dead, meta never written).
    /// ponytail: 6s ceiling; bump only if a real daemon legitimately replies slower.
    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var cont: CheckedContinuation<Bool, Never>?
        init(_ c: CheckedContinuation<Bool, Never>) { cont = c }
        func resume(_ v: Bool) {
            lock.lock(); let c = done ? nil : cont; done = true; cont = nil; lock.unlock()
            c?.resume(returning: v)
        }
        func armTimeout() {
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) { [weak self] in self?.resume(false) }
        }
    }

    // MARK: - Remote wake

    /// Push the remote-wake config to the daemon (JSON of a sanitized
    /// `RemoteWakeConfig`). Enabling lazily registers + launches the daemon exactly
    /// like the lid override; disabling sends the disabled config so the daemon
    /// stops polling and idle-exits (no connection teardown needed — the daemon owns
    /// its own residency). Returns whether remote-wake is now resident.
    @discardableResult
    static func setRemoteWake(_ config: RemoteWakeConfig) async -> Bool {
        if config.enabled {
            guard await ensureRegistered(feature: "Remote wake") else { return false }
        }
        let c = connection ?? makeConnection()
        connection = c
        let resident = await callRemoteWake(c, json: config.jsonString())
        remoteWakeEnabled = resident
        // When remote-wake is off AND no lid override holds the connection, drop it
        // so we don't pin a corpse; the daemon idle-exits on its side.
        if !resident && !holdsLidOverride && !holdsRemoteSession {
            c.invalidate()
            if connection === c { connection = nil }
        }
        return resident
    }

    /// Connection-lifetime bookkeeping: the daemon stays resident if EITHER feature
    /// needs it, so turning one off must not tear down a connection the other uses.
    nonisolated(unsafe) private static var holdsLidOverride = false
    nonisolated(unsafe) private static var remoteWakeEnabled = false
    nonisolated(unsafe) private static var holdsRemoteSession = false

    // MARK: - Sleep suppression latch
    //
    // `prosper://sleep` (and "Sleep this Mac now") must actually put the Mac to sleep
    // and KEEP it asleep. But the moment it sleeps, two paths race to re-enable
    // disablesleep: a DchTerm client reconnecting over Tailscale on a brief wake
    // (→ setRemoteSessionActive(true)) and OpenLid's "keep awake while plugged in"
    // rule re-firing on a power/wake event (→ setDisabled(true)). Either one promotes
    // the dark wake to a full wake and the Mac stays reachable — the reported "briefly
    // disconnects then accessible again". While this latch is set, both enabling paths
    // are dropped (disabling always flows). Remote wake is a different XPC method and
    // is NOT gated, so the Mac stays remotely wakeable. Cleared on the next genuine
    // full wake (SleepControl observes NSWorkspace.didWakeNotification) — dark wakes
    // for the poll don't post it, so the Mac keeps re-sleeping until the user (or a
    // remote /wake) really brings it up.
    nonisolated(unsafe) private static var sleepSuppressed = false
    nonisolated private static let suppressLock = NSLock()

    nonisolated static func beginSleepSuppression() {
        suppressLock.lock(); sleepSuppressed = true; suppressLock.unlock()
    }
    nonisolated static func endSleepSuppression() {
        suppressLock.lock(); sleepSuppressed = false; suppressLock.unlock()
    }
    nonisolated private static func isSleepSuppressed() -> Bool {
        suppressLock.lock(); defer { suppressLock.unlock() }; return sleepSuppressed
    }

    /// Hold/release the remote-session keep-awake while a dch session is live. Reuses
    /// the connection remote-wake already keeps open — if no daemon connection exists
    /// (remote-wake off), this is a no-op: keep-awake only matters once the wake path
    /// is in use, and we never spin up the privileged daemon just for this. The
    /// daemon auto-expires the hold, so `true` must be re-sent as a heartbeat by the
    /// caller; `false` releases at once.
    @discardableResult
    static func setRemoteSessionActive(_ on: Bool) async -> Bool {
        // Release always clears the flag, even if the daemon is unreachable, so a
        // later teardown isn't pinned open by a stale hold we can't actually release.
        if !on { holdsRemoteSession = false }
        // A client reconnecting on a brief wake must NOT re-hold the Mac awake after a
        // sleep command — that's the loop that kept it reachable. Drop the hold; the
        // latch clears on the next full wake.
        if on && isSleepSuppressed() {
            TraceLog.emit("setRemoteSessionActive(true) suppressed: sleep requested")
            return false
        }
        // The remote-session keep-awake exists only to defeat CLAMSHELL sleep, so it
        // makes sense only with the lid closed. If the lid is definitively open (user
        // physically present) don't hold — the lid-open observer hard-releases any
        // existing hold. `nil` (no clamshell key: desktop / external-display Mac) is
        // NOT "open" — allow the hold there so keep-awake still works.
        if on && SystemInfo.lidClosed() == false {
            TraceLog.emit("setRemoteSessionActive(true) skipped: lid open")
            return false
        }
        // Reuse the daemon connection remote-wake / lid already keeps open. Rebuild it
        // if it dropped — an XPC connection can be interrupted across a sleep/wake, so
        // after a remote wake the heartbeat would otherwise find `connection == nil`,
        // no-op, and let the daemon's bootstrap hold lapse → Mac sleeps mid-session.
        // Gate the rebuild on another feature keeping the daemon resident so keep-awake
        // never launches (or registers) the privileged daemon on its own.
        let c: NSXPCConnection
        if let existing = connection {
            c = existing
        } else if on && (remoteWakeEnabled || holdsLidOverride) {
            c = makeConnection()
            connection = c
            TraceLog.emit("setRemoteSessionActive: rebuilt dropped XPC connection (remoteWake=\(remoteWakeEnabled) lid=\(holdsLidOverride))")
        } else {
            TraceLog.emit("setRemoteSessionActive(\(on)): no daemon connection and none should be resident — no-op")
            return false
        }
        if on { holdsRemoteSession = true }
        let ok = await callRemoteSession(c, on: on)
        TraceLog.emit("setRemoteSessionActive(\(on)) → daemon ok=\(ok)")
        // Releasing: drop the connection only if nothing else needs the daemon.
        if !on && !remoteWakeEnabled && !holdsLidOverride {
            c.invalidate()
            if connection === c { connection = nil }
        }
        return ok
    }

    private static func callRemoteSession(_ c: NSXPCConnection, on: Bool) async -> Bool {
        await withCheckedContinuation { cont in
            let once = ResumeOnce(cont)
            let proxy = c.remoteObjectProxyWithErrorHandler { @Sendable err in
                Self.log.error("remote session set(\(on)) failed: \(err.localizedDescription, privacy: .public)")
                once.resume(false)
            } as? ProsperHelperProtocol
            guard let proxy else { once.resume(false); return }
            once.armTimeout()
            proxy.setRemoteSessionActive(on) { @Sendable ok in once.resume(ok) }
        }
    }

    /// Hard-release the daemon's remote-session hold (the lid was opened). Clears a
    /// sticky promote hold that `setRemoteSessionActive(false)` would ignore. Reuses
    /// the resident connection; a no-op when no daemon connection exists (nothing
    /// holds → nothing to release) — never spins the privileged daemon up just for
    /// this. Routed through `enqueueApply` by the caller to keep order with lid /
    /// remote-wake ops.
    @discardableResult
    static func clearRemoteSession() async -> Bool {
        holdsRemoteSession = false
        guard let c = connection else { return true }
        let ok = await callClearRemoteSession(c)
        TraceLog.emit("clearRemoteSession (lid open) → daemon ok=\(ok)")
        // Drop the connection only if nothing else needs the daemon.
        if !remoteWakeEnabled && !holdsLidOverride {
            c.invalidate()
            if connection === c { connection = nil }
        }
        return ok
    }

    private static func callClearRemoteSession(_ c: NSXPCConnection) async -> Bool {
        await withCheckedContinuation { cont in
            let once = ResumeOnce(cont)
            let proxy = c.remoteObjectProxyWithErrorHandler { @Sendable err in
                Self.log.error("clearRemoteSession failed: \(err.localizedDescription, privacy: .public)")
                once.resume(false)
            } as? ProsperHelperProtocol
            guard let proxy else { once.resume(false); return }
            once.armTimeout()
            proxy.clearRemoteSession { @Sendable ok in once.resume(ok) }
        }
    }

    /// Tell the daemon to clear every `disablesleep` writer and sleep, as root.
    /// Unlike the keep-awake heartbeat (which must NEVER spin up the privileged
    /// daemon on its own), this is an explicit user command, so it registers +
    /// launches + rebuilds the connection unconditionally — the whole point is to
    /// reach the daemon even when no connection is currently held (the case that
    /// made the app-side release no-op and left the Mac awake). Returns whether the
    /// sleep was issued.
    @discardableResult
    static func sleepNow() async -> Bool {
        guard await ensureRegistered(feature: "Sleep now") else { return false }
        let c = connection ?? makeConnection()
        connection = c
        let ok = await callSleepNow(c)
        // The daemon reclaimed both writers; mirror that locally so a later teardown
        // isn't pinned open by a stale flag.
        holdsLidOverride = false
        holdsRemoteSession = false
        // Same connection hygiene as every other release path: with no feature
        // needing the daemon, drop the connection so the daemon can idle-exit
        // instead of staying pinned resident across the sleep by our open conn.
        if !remoteWakeEnabled {
            c.invalidate()
            if connection === c { connection = nil }
        }
        return ok
    }

    private static func callSleepNow(_ c: NSXPCConnection) async -> Bool {
        await withCheckedContinuation { cont in
            let once = ResumeOnce(cont)
            let proxy = c.remoteObjectProxyWithErrorHandler { @Sendable err in
                Self.log.error("sleepNow failed: \(err.localizedDescription, privacy: .public)")
                once.resume(false)
            } as? ProsperHelperProtocol
            guard let proxy else { once.resume(false); return }
            once.armTimeout()
            proxy.sleepNow { @Sendable ok in once.resume(ok) }
        }
    }

    private static func callRemoteWake(_ c: NSXPCConnection, json: String) async -> Bool {
        await withCheckedContinuation { cont in
            let once = ResumeOnce(cont)
            // @Sendable: same reason as `call(_:on:)` — these fire on the connection's
            // own queue and must not inherit @MainActor isolation.
            let proxy = c.remoteObjectProxyWithErrorHandler { @Sendable err in
                Self.log.error("remote wake set failed: \(err.localizedDescription, privacy: .public)")
                once.resume(false)
            } as? ProsperHelperProtocol
            guard let proxy else { once.resume(false); return }
            once.armTimeout()
            proxy.setRemoteWake(json) { @Sendable resident in once.resume(resident) }
        }
    }
}
