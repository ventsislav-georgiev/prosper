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
/// memory when unused. A connection that drops with the override on (a crash, an
/// update) starts the daemon's grace (#2872): 120 s on battery, 4 hours on mains,
/// then it resets the setting, so the lid is never left wedged awake.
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

    nonisolated static let cacheKey = "prosper.lidHelper.enabled"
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
        let v = (system.status() == .enabled)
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
        let v = (system.status() != .requiresApproval)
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
    nonisolated static let registeredVersionKey = "prosper.lidHelper.registeredVersion"
    /// internal (not private) for the rows that store it.
    nonisolated static var currentVersion: String {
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

    /// Everything #2871 asks of the system, so a row can answer for it: no row calls the real SMAppService, the
    /// helper or a real pause.
    struct System: Sendable {
        var status: @Sendable () -> SMAppService.Status
        var register: @Sendable () throws -> Void
        /// Its completion says the old helper has been reaped: only then is register() safe (SMAppService.h).
        var unregister: @Sendable (_ done: @escaping @Sendable ((any Error)?) -> Void) -> Void
        /// Blocks for the unregister's completion, at most this many seconds. False: it never came.
        var wait: @Sendable (DispatchSemaphore, TimeInterval) -> Bool
        var pause: @Sendable (TimeInterval) async -> Void
        var now: @Sendable () -> TimeInterval
        /// The system's `disablesleep` now, nil when unreadable. Needs no root.
        var sleepDisabled: @Sendable () -> Bool?
        /// A closed lid hides a modal nobody can answer, and the modal stops the main actor's work.
        var lidClosed: @Sendable () -> Bool
        var claimLid: @MainActor @Sendable () async -> Bool
        /// The override's off, on the open connection or a new one. True: the helper confirmed it.
        var claimOff: @MainActor @Sendable () async -> Bool
        var sendRemoteWake: @MainActor @Sendable (RemoteWakeConfig) async -> Bool
        /// Sends the off without waiting; the closure runs on its answer or error. False: no open connection, nothing sent.
        var sendLidOff: @MainActor @Sendable (_ answered: @escaping @Sendable () -> Void) -> Bool

        static let live = System(
            status: { service.status },
            register: { try service.register() },
            unregister: { done in service.unregister(completionHandler: done) },
            wait: { $0.wait(timeout: .now() + $1) == .success },
            pause: { try? await Task.sleep(for: .seconds($0)) },
            now: { Date().timeIntervalSinceReferenceDate },
            sleepDisabled: { readSleepDisabled() },
            lidClosed: { SystemInfo.lidClosed() == true },
            claimLid: { await pushLidOn() },
            claimOff: { await pushOff() },
            sendRemoteWake: { await pushRemoteWake($0) },
            sendLidOff: { pushLidOff($0) })
    }
    nonisolated(unsafe) static var system = System.live

    /// "SleepDisabled" of IOPMCopySystemPowerSettings, as the helper reads it (the function is exported by IOKit and
    /// declared only in a private header, hence dlsym).
    nonisolated private static func readSleepDisabled() -> Bool? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, "IOPMCopySystemPowerSettings")
        else { return nil }
        let copy = unsafeBitCast(symbol, to: (@convention(c) () -> Unmanaged<CFDictionary>?).self)
        guard let d = copy()?.takeRetainedValue() as? [String: Any] else { return nil }
        return (d["SleepDisabled"] as? NSNumber)?.boolValue
    }

    /// One registration, then what follows from it: a refused one starts the line of tries, and every one that ends
    /// enabled claims what is wanted, whoever asked for it (fan, remote wake, Settings, migration, launch). OFF-MAIN ONLY.
    nonisolated static func registerIfNeeded() -> RegisterOutcome {
        let (outcome, due) = registerLock.withLock { attempt() }
        storeCache(outcome == .enabled)
        switch outcome {
        case .needsApproval where !due || !hasUnclaimed: finishLine("gave up because of approval")
        case .failed, .needsApproval: startLine(atOnce: false)
        case .enabled: if hasUnclaimed { startLine(atOnce: true) } else { finishLine("registered") }
        }
        return outcome
    }

    // MARK: - What is wanted, and what the running helper has confirmed (#2871)

    /// What the last caller asked for, kept also when that call failed. A helper that starts begins with nothing, so
    /// each registration clears both `claimed` flags.
    private struct Want: Sendable {
        var lid = false
        var wake: RemoteWakeConfig?
        var lidClaimed = false
        var wakeClaimed = false
        /// An off the helper has not confirmed while the system still has sleep disabled. A helper that starts and
        /// finds that, or whose client goes, keeps it for hours, so the off must still arrive.
        var offOwed = false
        var unclaimed: Bool { (lid && !lidClaimed) || (wake != nil && !wakeClaimed) || offOwed }
    }
    nonisolated private static let want = OSAllocatedUnfairLock(initialState: Want())
    nonisolated private static var hasUnclaimed: Bool { want.withLock { $0.unclaimed } }
    /// The lid override is asked for, whether or not the helper has it yet.
    nonisolated static var overrideWanted: Bool { want.withLock { $0.lid } }

    /// On the apply chain, so it is ordered with every set(true) and set(false) and reads what is wanted when it runs.
    /// False: something wanted is still unclaimed (also while the sleep latch holds the override back).
    nonisolated private static func claim() async -> Bool {
        await withCheckedContinuation { done in enqueueApply { done.resume(returning: await claimNow()) } }
    }

    private static func claimNow() async -> Bool {
        let w = want.withLock { $0 }
        if w.lid, !w.lidClaimed, !isSleepSuppressed() {
            let ok = await claimLid()
            log.notice("lid override claimed after registration: \(ok, privacy: .public)")
        }
        if w.offOwed {
            if system.sleepDisabled() != true {
                want.withLock { $0.offOwed = false }   // released without us
            } else {
                let ok = await claimOff()
                log.notice("lid override off delivered late: \(ok, privacy: .public)")
            }
        }
        if let wake = w.wake, !w.wakeClaimed {
            let ok = await sendRemoteWake(wake)
            log.notice("remote wake claimed after registration: \(ok, privacy: .public)")
        }
        return !hasUnclaimed
    }

    private static func claimLid() async -> Bool {
        let ok = await system.claimLid()
        if ok { holdsLidOverride = true }
        want.withLock { $0.lidClaimed = ok }
        return ok
    }

    private static func claimOff() async -> Bool {
        let ok = await system.claimOff()
        if ok { want.withLock { $0.offOwed = false } }
        return ok
    }

    private static func sendRemoteWake(_ config: RemoteWakeConfig) async -> Bool {
        let resident = await system.sendRemoteWake(config)
        remoteWakeEnabled = resident
        want.withLock { $0.wakeClaimed = resident }
        return resident
    }

    /// The helper went away while the app lives (killed, crashed, restarted): its next start holds nothing. Claimed
    /// again after a pause, never at once, so a helper that keeps dying makes no tight loop.
    nonisolated static func connectionLost() {
        let wanted = want.withLock { w in w.lidClaimed = false; w.wakeClaimed = false; return w.lid || w.offOwed }
        if wanted { startLine(atOnce: false) }
    }

    // MARK: - The one line of tries (#2871)

    nonisolated static let pauses: [TimeInterval] = [1, 2, 5, 10, 30, 60, 300]
    private struct Line: Sendable {
        var task: Task<Void, Never>?
        var id = 0
        var step = 0        // index of the next pause
        var tries = 0
        var began: TimeInterval?
        var endedAt: TimeInterval?
        /// A line that begins soon after the last one ended goes on with its pauses, so a crash loop slows down, but
        /// from 10 s at most: well inside the 120 s a helper without a client keeps the value.
        mutating func begin(_ now: TimeInterval) {
            guard began == nil else { return }
            began = now
            if let endedAt, (0..<300).contains(now - endedAt) { step = min(step, 3) } else { step = 0 }
        }
    }
    nonisolated private static let line = OSAllocatedUnfairLock(initialState: Line())

    /// Never two lines: a live one is left alone, or (`atOnce`: something succeeded) replaced by one that claims now.
    nonisolated private static func startLine(atOnce: Bool) {
        let now = system.now()
        line.withLock { l in
            if l.task != nil, !atOnce { return }
            l.task?.cancel()
            l.begin(now)
            l.id &+= 1
            let id = l.id
            l.task = Task.detached(priority: .userInitiated) { await runLine(id, pauseFirst: !atOnce) }
        }
    }

    nonisolated private static func runLine(_ id: Int, pauseFirst: Bool) async {
        var pausing = pauseFirst
        while true {
            if pausing {
                let seconds: TimeInterval? = line.withLock { l in
                    guard l.id == id else { return nil }
                    defer { l.step = min(l.step + 1, pauses.count - 1) }
                    return pauses[l.step]
                }
                guard let seconds else { return }
                await system.pause(seconds)   // no lock and no place in the apply chain is held here
            }
            pausing = true
            guard line.withLock({ $0.id == id }) else { return }
            let (outcome, due) = registerLock.withLock { attempt() }
            guard line.withLock({ $0.id == id }) else { return }
            storeCache(outcome == .enabled)
            switch outcome {
            case .needsApproval where !due || !hasUnclaimed: return finishLine("gave up because of approval", id: id)
            case .failed, .needsApproval: continue
            case .enabled: if await claim() { return finishLine("registered", id: id) }
            }
        }
    }

    /// `id`: the line that ends itself; nil: another caller's result ended whatever line there is.
    nonisolated private static func finishLine(_ how: String, id: Int? = nil) {
        let now = system.now()
        line.withLock { l in
            if let id, id != l.id { return }
            l.task?.cancel()
            l.task = nil
            l.id &+= 1
            let tries = l.tries, seconds = Int(min(max(now - (l.began ?? now), 0), 1e9))
            if tries > 0 {
                log.notice("lid helper \(how, privacy: .public) after \(tries, privacy: .public) tries in \(seconds, privacy: .public) s")
            }
            l.tries = 0
            l.began = nil
            l.endedAt = now
        }
    }

    /// The screen was unlocked: one try now, besides the timed ones. Nothing when no line waits.
    nonisolated static func retryNow() {
        guard line.withLock({ $0.task != nil }) else { return }
        Task.detached(priority: .userInitiated) { _ = registerIfNeeded() }
    }

    /// For the rows: no line, nothing wanted.
    static func resetForTests() {
        line.withLock { l in
            let id = l.id
            l.task?.cancel()
            l = Line()
            l.id = id &+ 1
        }
        want.withLock { $0 = Want() }
        holdsLidOverride = false
        remoteWakeEnabled = false
    }

    // MARK: - One attempt

    /// Stored in place of the version when a lost registration of this very version is refused: it stays due, in later
    /// tries and after a relaunch, until macOS takes it.
    nonisolated static let versionRefused = "refused"

    /// The blocking SMAppService registration logic, under `registerLock`. Pure status/register IPC — no UI.
    /// `due`: the helper was there and must be registered again. The tries then go on also when the status reads
    /// requiresApproval, because register() gives the same error for a refusal of the moment as for a missing
    /// approval. Not due, and so left alone: this version waits for approval or was switched off in System Settings,
    /// or the helper was never there.
    nonisolated private static func attempt() -> (outcome: RegisterOutcome, due: Bool) {
        // launchd refuses a quarantined daemon plist; proceed anyway (the user may
        // have cleared it another way) but make a failed strip visible.
        let strip = QuarantineStripper.waitForStrip()
        if !strip.isClean { log.error("registering with quarantine still present: \(String(describing: strip), privacy: .public)") }
        // Stale-registration self-heal: enabled but registered under a different app
        // version means a Sparkle in-place update swapped the daemon binary out from
        // under launchd's pinned registration → EX_CONFIG crash-loop, both features
        // dead. Drop it and force a fresh register so launchd re-pins to this binary.
        // We do NOT re-read status after unregister() to route — SMAppService status
        // can lag the unregister, and a stale .enabled read would make us record the
        // new version + return enabled WITHOUT re-registering, killing the daemon for
        // good. So the drift path always calls forceRegister.
        let before = system.status()
        let stored = Preferences.defaults.string(forKey: registeredVersionKey)
        if before == .enabled, stored == currentVersion { return (.enabled, false) }
        let due = stored != nil && (stored != currentVersion || before != .requiresApproval)
        if before == .requiresApproval, !due { return (.needsApproval, false) }
        if before == .enabled { unregisterAndWait() }
        let outcome = forceRegister(before)
        if due, outcome != .enabled, stored == currentVersion {
            Preferences.defaults.set(versionRefused, forKey: registeredVersionKey)
        }
        return (outcome, due)
    }

    /// #2871: register() right after the synchronous unregister() was refused ("Operation not permitted") and the
    /// helper was gone. SMAppService.h: safe to register again once the completion handler has been invoked.
    nonisolated private static func unregisterAndWait() {
        let done = DispatchSemaphore(value: 0)
        system.unregister { error in
            if let error = error as NSError? {
                log.error("lid helper unregister: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
            }
            done.signal()
        }
        if !system.wait(done, 30) { log.error("lid helper unregister: no completion in 30 s, registering anyway") }
    }

    /// register() + classify the resulting status. Records the registered version on
    /// success so the drift check above stays quiet until the next update.
    nonisolated private static func forceRegister(_ before: SMAppService.Status) -> RegisterOutcome {
        want.withLock { $0.lidClaimed = false; $0.wakeClaimed = false }   // the helper this starts holds nothing
        let now = system.now()
        let n = line.withLock { l in l.begin(now); l.tries += 1; return l.tries }
        do {
            try system.register()
        } catch {
            let after = system.status(), e = error as NSError
            log.error("lid helper try \(n, privacy: .public): status \(before.rawValue, privacy: .public) -> \(after.rawValue, privacy: .public), \(e.domain, privacy: .public) \(e.code, privacy: .public)")
            // SMAppService.h: register() also throws for a service the person has not approved. Any other throw is a
            // refusal, whatever the status says: it can lag an unregister.
            return after == .requiresApproval ? .needsApproval : .failed
        }
        Task { @MainActor in FanControlHelper.helperMayHaveChanged() }   // entry 1208: a new registration may change which helper answers
        let after = system.status()
        log.notice("lid helper try \(n, privacy: .public): status \(before.rawValue, privacy: .public) -> \(after.rawValue, privacy: .public)")
        switch after {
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
            // Never behind a closed lid (#2871): nobody can answer it, and it would hold the main actor until then.
            if presentModal, !system.lidClosed() { HelperApproval.presentNeedsApproval(feature: feature) }
        case .failed:
            storeCache(false)
        }
        return outcome
    }

    // MARK: - Legacy label migration (one-time, on launch)

    nonisolated static let labelMigratedKey = "prosper.helper.labelMigrated"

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
    /// NEVER registers anything for a user who never had the helper: no registered
    /// version is stored and the cached flag is false for them (no smd IPC), so we
    /// return before touching SMAppService. An item that is registered is re-pinned; one
    /// that WAS registered and that macOS no longer knows (#2871: an update's refused
    /// register) comes back. An enabled-then-disabled user keeps their registration
    /// (disable doesn't unregister) so it's re-pinned harmlessly and the daemon just
    /// idle-exits. A `.requiresApproval` item of this very version is left for the
    /// explicit toggle path to surface (the person switched it off); one stored under
    /// another version is tried again (see `attempt`). This call never opens Login Items — it
    /// drives `registerIfNeeded` directly, not `ensureRegistered`, so the rare
    /// re-approval case stays silent at launch and surfaces on next settings/toggle.
    @discardableResult
    nonisolated static func healStaleRegistrationOnLaunch() -> Task<Void, Never>? {
        // Let the label migration own the first post-upgrade launch: it re-pins under
        // the new label, and heal's `isEnabled`→`refreshEnabled()` against the not-yet-
        // registered new label would otherwise race-clobber the cache the migration
        // reads. Once migrated (set only after a successful re-pin), heal resumes.
        guard Preferences.defaults.bool(forKey: labelMigratedKey) else { return nil }
        // Never had the helper → no IPC, no registration. The stored version counts besides the cached flag: a refused
        // register sets the flag to false and leaves the version (#2871).
        guard Preferences.defaults.string(forKey: registeredVersionKey) != nil
                || Preferences.defaults.bool(forKey: cacheKey) else { return nil }
        return Task.detached(priority: .utility) {
            // version match → no-op, also when switched off in System Settings; drift → unregister+register; gone → register
            _ = registerIfNeeded()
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
        let clear: @Sendable () -> Void = { Task { @MainActor in if connection === conn { connection = nil; connectionLost() } } }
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
            want.withLock { $0.lid = true; $0.offOwed = false }
            guard await ensureRegistered(feature: "Keep awake with the lid closed") else { return false }
            let ok = await claimLid()
            if !ok { startLine(atOnce: false) }   // registered, yet the helper did not take it: claimed again after a pause
            return ok
        } else {
            want.withLock { $0.lid = false; $0.lidClaimed = false; $0.offOwed = true }
            holdsLidOverride = false
            if connection == nil {
                if system.sleepDisabled() != true {   // already off
                    want.withLock { $0.offOwed = false }
                    return true
                }
                // Nobody to tell, and the system still has sleep disabled (#2871). A helper that is registered is asked
                // at once; one that was lost gets the off from the line of tries. One that was never there is not
                // registered for an off.
                let (registered, known) = await Task.detached(priority: .userInitiated) {
                    let stored = Preferences.defaults.string(forKey: registeredVersionKey)
                    return (stored == currentVersion && system.status() == .enabled, stored != nil)
                }.value
                if !registered {
                    log.error("lid override off: no helper and the system still has sleep disabled")
                    if known { startLine(atOnce: false) }
                    return false
                }
            }
            let ok = await claimOff()
            if !ok { startLine(atOnce: false) }
            return ok
        }
    }

    /// System.claimLid's live form: the override's XPC, on the open connection or a new one.
    private static func pushLidOn() async -> Bool {
        let c = connection ?? makeConnection()
        connection = c
        let ok = await call(c, on: true)
        if !ok {
            // XPC error: the connection may be dead. Drop it so the next
            // attempt builds a fresh one instead of reusing a corpse (the
            // invalidation handler may not have fired yet).
            c.invalidate()
            if connection === c { connection = nil }
        }
        return ok
    }

    /// The end of the app (#2871). On the person's own Quit the held override's off must arrive: without it the helper
    /// keeps the value for its grace, hours on mains power. Sent here and waited for on the main thread, 2 s at most:
    /// the app exits before the apply chain or the main actor runs again. Any other end sends nothing.
    static func releaseLidAtQuit(personQuit: Bool) {
        guard personQuit, holdsLidOverride else { return }
        let done = DispatchSemaphore(value: 0)
        guard system.sendLidOff({ done.signal() }) else { return }
        want.withLock { $0.lid = false; $0.lidClaimed = false }
        holdsLidOverride = false
        if !system.wait(done, 2) { log.error("lid override off at quit: no answer in 2 s") }
    }

    /// System.sendLidOff's live form. `answered` runs on the connection's own queue, never on main.
    private static func pushLidOff(_ answered: @escaping @Sendable () -> Void) -> Bool {
        guard let c = connection else { return false }
        let proxy = c.remoteObjectProxyWithErrorHandler { @Sendable err in
            Self.log.error("lid override off at quit failed: \(err.localizedDescription, privacy: .public)")
            answered()
        } as? ProsperHelperProtocol
        guard let proxy else { return false }
        proxy.setLidSleepDisabled(false) { @Sendable ok in
            Self.log.notice("lid override off at quit: \(ok, privacy: .public)")
            answered()
        }
        return true
    }

    /// System.claimOff's live form.
    private static func pushOff() async -> Bool {
        let c = connection ?? makeConnection()
        connection = c
        let ok = await call(c, on: false)
        // Keep the connection alive if remote-wake or a live session still needs it.
        if !remoteWakeEnabled && !holdsRemoteSession {
            c.invalidate()
            if connection === c { connection = nil }
        }
        return ok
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
        want.withLock { $0.wake = config.enabled ? config : nil; $0.wakeClaimed = false }
        if config.enabled {
            guard await ensureRegistered(feature: "Remote wake") else { return false }
        }
        let resident = await sendRemoteWake(config)
        if config.enabled, !resident { startLine(atOnce: false) }
        return resident
    }

    /// System.sendRemoteWake's live form.
    private static func pushRemoteWake(_ config: RemoteWakeConfig) async -> Bool {
        let c = connection ?? makeConnection()
        connection = c
        let resident = await callRemoteWake(c, json: config.jsonString())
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
    nonisolated(unsafe) private(set) static var holdsLidOverride = false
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
        // The person asked for sleep: no later try claims it back. Done, it released every holder.
        want.withLock { $0.lid = false; $0.lidClaimed = false; if ok { $0.offOwed = false } }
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
