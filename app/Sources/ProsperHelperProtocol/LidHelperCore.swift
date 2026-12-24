import Foundation

/// Pure, dependency-free state machine behind the lid-sleep daemon. No threading,
/// no XPC, no process control: the daemon serializes every call on its private
/// queue and injects `apply` (the privileged `pmset` toggle), `onIdle` (process
/// exit) and the clock, power source and timer of the grace. Pulled out of the
/// executable target precisely so the safety-critical rule — never awake for good
/// without an owner: when the last client drops or crashes, or the daemon itself
/// restarts, the value stays for a bounded grace (`graceCheck`) and then goes back —
/// is unit-testable without root or launchd.
///
/// Not thread-safe by design; the caller owns serialization.
// ponytail: lives in the shared contract lib (the only SwiftPM target a test can
// import) so the daemon's risk logic gets coverage; the app links it unused.
public final class LidHelperCore {
    private let apply: (Bool) -> Bool
    private let onIdle: () -> Void

    /// Identities of the currently open client connections. Identity-based (not a
    /// bare counter) because NSXPCConnection fires BOTH its interruption handler
    /// AND its invalidation handler for the same dying connection — a bare counter
    /// double-decrements, and with two clients open (the app holds SEPARATE lid and
    /// fan connections) one connection's double-close would zero the count and
    /// release the OTHER client's live override. Duplicate closes are no-ops here.
    private var openConnections = Set<ObjectIdentifier>()
    public var connections: Int { openConnections.count }
    /// Whether the lid (clamshell) sleep override source is currently held.
    public private(set) var overrideOn = false
    /// Whether the remote-session keep-awake source is currently held. Independent
    /// of `overrideOn`; the effective `disablesleep` is the OR of these two and the grace.
    public private(set) var remoteHoldOn = false
    /// Whether the current remote hold is STICKY — set by a remote-wake promote.
    /// A sticky hold must survive the heartbeat TTL expiry AND a session-idle soft
    /// release (`setRemoteHold(false)`); it ends only on a hard release — the user
    /// opening the lid (`clearRemoteHold`), an explicit sleep (`releaseAll`) —
    /// or a demote to TTL-governed (`demoteStickyHold`, when remote-wake itself is
    /// disarmed). This is the rule "once the Mac is woken remotely it stays awake
    /// until the user explicitly sleeps it".
    public private(set) var remoteHoldSticky = false

    /// The system's CURRENT `disablesleep` (nil = unreadable). Read on every apply
    /// so a value someone else flipped is re-asserted on the next beat; an
    /// in-memory "last applied" would skip forever after an external clear.
    private let read: () -> Bool?

    /// How long a remote-session keep-awake hold survives without a refresh. The
    /// app heartbeats every `KeepAwakePolicy.heartbeatSeconds` (30 s) while the hold
    /// is confirmed — a 4× margin; older apps beat every 10 s. Shared here so a test
    /// pins the beat against it: two missed or late beats must still fit. The TTL
    /// is the fail-safe that lets the Mac sleep when Prosper dies.
    public static let remoteHoldTTLSeconds = 120

    /// #2872, the third holder: when the current grace began, nil while none runs. It
    /// keeps the value at 1 across an app update or a daemon restart, where a moment at
    /// 0 lets a Mac with a closed lid sleep and nobody away from it can wake it. It
    /// begins when the last client goes with the lid override on, or when the daemon
    /// starts and finds 1. Only `setOverride` and `releaseAll` end it early: a client
    /// that merely connects, or a remote-session or fan call, claims nothing.
    private var graceBegan: ContinuousClock.Instant?
    public var graceOn: Bool { graceBegan != nil }
    /// The grace is checked this often. On battery (or an unreadable power source) the
    /// first check ends it.
    public static let graceCheckSeconds = 120
    /// On mains power it goes on this long: time to repair a failed update.
    public static let graceMainsSeconds = 4 * 3600
    private let now: () -> ContinuousClock.Instant
    private let onMains: () -> Bool
    /// Seconds: call `graceCheck` once, that far from now. nil: drop that call.
    private let graceTimer: (Int?) -> Void
    /// #2875: when the battery time of the grace began, kept outside the process (LidGraceFile).
    private let storedGrace: () -> StoredGrace
    /// true: it begins now. false: forget it.
    private let storeGrace: (Bool) -> Void

    public init(apply: @escaping (Bool) -> Bool,
                read: @escaping () -> Bool? = { nil },
                now: @escaping () -> ContinuousClock.Instant = { .now },
                onMains: @escaping () -> Bool = { false },
                graceTimer: @escaping (Int?) -> Void = { _ in },
                storedGrace: @escaping () -> StoredGrace = { .missing },
                storeGrace: @escaping (Bool) -> Void = { _ in },
                onIdle: @escaping () -> Void) {
        self.apply = apply
        self.read = read
        self.now = now
        self.onMains = onMains
        self.graceTimer = graceTimer
        self.storedGrace = storedGrace
        self.storeGrace = storeGrace
        self.onIdle = onIdle
    }

    /// Push the OR of the three holders to pmset: the lid override, the remote-session
    /// hold and the grace. Sleep is only re-enabled when NONE holds. The caller commits
    /// a source's flag only on a successful apply. Skips the spawn when the system
    /// already holds the wanted value (#767: the 10 s heartbeat spawned a root pmset
    /// every beat).
    @discardableResult
    private func applyEffective(lid: Bool, remote: Bool, grace: Bool) -> Bool {
        let want = lid || remote || grace
        if read() == want { return true }
        return apply(want)
    }

    private func beginGrace() {
        graceBegan = now()
        storeGrace(true)
        graceTimer(Self.graceCheckSeconds)
    }

    private func endGrace() {
        guard graceOn else { return }
        graceBegan = nil
        storeGrace(false)
        graceTimer(nil)
    }

    /// The grace's timer fired. Goes on while the Mac is on mains power and
    /// `graceMainsSeconds` have not passed; otherwise ends, and the value goes to 0
    /// unless the remote hold still wants it. A failed pmset keeps the grace and is
    /// tried again at the next check, or the Mac would stay awake with no owner.
    /// Returns true when it ended with no client → caller arms idle-exit.
    public func graceCheck() -> Bool {
        guard let began = graceBegan else { return false }
        if onMains(), now() - began < .seconds(Self.graceMainsSeconds) {
            storeGrace(true)   // the battery time counts from the last look that saw mains
            graceTimer(Self.graceCheckSeconds)
            return false
        }
        guard applyEffective(lid: overrideOn, remote: remoteHoldOn, grace: false) else {
            graceTimer(Self.graceCheckSeconds)
            return false
        }
        endGrace()
        return connections == 0
    }

    /// A client connected. Caller must cancel any pending idle-exit timer.
    public func connectionOpened(_ id: ObjectIdentifier) {
        openConnections.insert(id)
    }

    /// A client disconnected (clean OR crash). When the last client drops, the LID
    /// override passes to the grace: the value stays for an app that comes back (an
    /// update), and a crashed app still never leaves the lid wedged disabled. The
    /// remote-session hold is NOT touched here — it isn't tied to a client (the
    /// daemon is resident with zero clients during the poll loop) and has its own
    /// timed expiry. Returns true when no clients remain → caller arms idle-exit.
    /// A duplicate close for an already-removed id (interruption + invalidation
    /// both firing) is a pure no-op — it must not re-arm idle-exit either.
    @discardableResult
    public func connectionClosed(_ id: ObjectIdentifier) -> Bool {
        guard openConnections.remove(id) != nil else { return false }
        guard openConnections.isEmpty else { return false }
        if overrideOn {
            overrideOn = false
            beginGrace()
        }
        return true
    }

    /// Daemon cold-start: no source is held yet. A value of 1 was left by a killed or
    /// replaced daemon, whose client may be on its way back, so it gets the grace and
    /// then goes to 0 unless claimed. Any other value, or an unreadable one, is forced
    /// to 0 at once.
    ///
    /// #2875: launchd restarts a crashed daemon without a limit. On mains each start has
    /// the whole grace. On battery a start goes on from the stored time, so all restarts of
    /// one binary share `graceCheckSeconds`; a stored time that is over or unreadable ends
    /// the grace at once. A client can claim after that as at any time.
    public func reclaimAtStartup() {
        overrideOn = false
        remoteHoldOn = false
        remoteHoldSticky = false
        if read() == true { resumeGrace(); return }
        _ = applyEffective(lid: false, remote: false, grace: false)
        storeGrace(false)   // left by a daemon killed between its 0 and its own removal
    }

    private func resumeGrace() {
        let stored: StoredGrace = onMains() ? .missing : storedGrace()
        if stored == .missing { beginGrace(); return }
        graceBegan = now()
        if case .began(let ago) = stored, (0..<Self.graceCheckSeconds).contains(ago) {
            graceTimer(Self.graceCheckSeconds - ago)
        } else {
            _ = graceCheck()   // to 0 now; a failed pmset is tried again by its timer
        }
    }

    /// Explicit "sleep now": every holder OFF at once, the grace included.
    public func releaseAll() {
        let ok = applyEffective(lid: false, remote: false, grace: false)
        overrideOn = false
        remoteHoldOn = false
        remoteHoldSticky = false
        if ok { endGrace() }   // after a failed pmset its timer tries again
    }

    /// Apply the lid override on explicit request. Tracks state only when the
    /// privileged op reports success. Returns whether it took effect. Either way it
    /// ends the grace: on, the client owns the value again; off acts at once.
    @discardableResult
    public func setOverride(_ on: Bool) -> Bool {
        // Before the claim holds: a daemon killed between the two must not leave a time
        // that a later start counts against this client.
        if on { storeGrace(false) }
        let ok = applyEffective(lid: on, remote: remoteHoldOn, grace: false)
        if ok {
            overrideOn = on
            endGrace()
        }
        return ok
    }

    /// Apply the transient remote-session keep-awake hold (the live-session
    /// heartbeat). Same OR semantics as `setOverride`. `false` is a SOFT release —
    /// ignored while a sticky promote hold is in effect, so a session going idle
    /// (or its TTL lapsing) can't drop a Mac that was remote-woken and is meant to
    /// stay awake until an explicit sleep. `true` never downgrades stickiness.
    /// Tracks state only on a successful apply.
    @discardableResult
    public func setRemoteHold(_ on: Bool) -> Bool {
        if !on && remoteHoldSticky { return true }   // soft release ignored while sticky
        let ok = applyEffective(lid: overrideOn, remote: on, grace: graceOn)
        if ok { remoteHoldOn = on }
        return ok
    }

    /// Hold sleep open STICKILY for a remote-wake-promoted session. Unlike
    /// `setRemoteHold(true)` this persists past the heartbeat TTL and a session-idle
    /// soft release — only `clearRemoteHold` (lid opened) or `releaseAll`
    /// (explicit sleep) releases it. Tracks state only on a successful apply.
    @discardableResult
    public func promoteRemoteHold() -> Bool {
        let ok = applyEffective(lid: overrideOn, remote: true, grace: graceOn)
        if ok { remoteHoldOn = true; remoteHoldSticky = true }
        return ok
    }

    /// Downgrade a sticky promote hold to a plain transient one, WITHOUT releasing
    /// it. For remote-wake being disarmed: the sticky rule ("stay awake until an
    /// explicit sleep") belongs to the remote-wake feature, so turning the feature
    /// off hands the hold back to the heartbeat/TTL — a live session keeps the Mac
    /// awake, an abandoned one lapses within the TTL instead of holding forever
    /// (the daemon can stay resident on a lid client, so the orphan idle-exit
    /// safety net never fires in that state). No pmset call — state is unchanged.
    public func demoteStickyHold() {
        remoteHoldSticky = false
    }

    /// Hard release of the remote-session hold regardless of stickiness — the lid
    /// was opened (the user is physically present), so the clamshell keep-awake is
    /// meaningless and must reset. Leaves the lid override and the grace untouched
    /// (OR semantics).
    @discardableResult
    public func clearRemoteHold() -> Bool {
        remoteHoldSticky = false
        let ok = applyEffective(lid: overrideOn, remote: false, grace: graceOn)
        if ok { remoteHoldOn = false }
        return ok
    }

    /// Idle-exit timer fired: exit via `onIdle` only if no client reconnected in
    /// the window. A late reconnect leaves `connections > 0` and we stay alive.
    /// Never during the grace: only this process can end it. Its end arms the
    /// idle-exit again (`graceCheck`).
    public func idleFired() {
        guard connections == 0, !graceOn else { return }
        // The daemon only reaches here with NO clients and (per its resident guard)
        // NO remote-wake session live. A `remoteHoldOn` still set is therefore
        // ORPHANED — once we exit, `disablesleep=1` outlives the daemon with nothing
        // left to release it: no client reconnects to drop it, and remote-wake-off
        // won't relaunch us to `reclaimAtStartup`. So the Mac would stay awake
        // forever, mislabeled "held by a remote session". Clear it before exiting.
        if remoteHoldOn {
            _ = applyEffective(lid: false, remote: false, grace: false)
            remoteHoldOn = false
            remoteHoldSticky = false
        }
        onIdle()
    }

    /// Idle-exit timer fired but the daemon stays (#981: fan trip latch set). Only
    /// the orphan clear of `idleFired`, under the same no-client check so a client
    /// that connected in the window keeps its hold; never calls `onIdle`.
    public func idleStayed() {
        guard connections == 0 else { return }
        if remoteHoldOn { _ = clearRemoteHold() }
    }
}
