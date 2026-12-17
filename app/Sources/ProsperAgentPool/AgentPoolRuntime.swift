import CCPoolKeeperCore
import Combine
import ProsperDCH
import ProsperEngineKernel
import Foundation

/// #871 P2b-1, spec 3.2: the proxy runs while the bundled ccpool extension is live AND the pool
/// lists an account. Every start, stop and restart runs on one serial queue, and each one reads
/// the wanted state when it runs, so the last event wins in whatever order the callers' tasks
/// reach the queue.
///
/// Isolation: none. The closures handed to `queue` are formed here, in nonisolated code, never in
/// @MainActor code (errata C7, the beta.1 Agent Island trap).
package final class AgentPoolLifecycle: @unchecked Sendable {
    package let service: AgentPoolService
    private let queue = DispatchQueue(label: "com.prosper.ccpool.lifecycle")
    private let lock = NSLock()
    private var _live = false
    private var _relaunching = false

    package init(service: AgentPoolService) { self.service = service }

    /// #1676: Sparkle said it relaunches the app (an update): the stop at quit leaves the port keeper holding the port.
    package var relaunching: Bool {
        get { lock.withLock { _relaunching } }
        set { lock.withLock { _relaunching = newValue } }
    }

    /// The extension's live flag, as AppDelegate last pushed it.
    package var live: Bool {
        get { lock.withLock { _live } }
        set { lock.withLock { _live = newValue } }
    }

    package var shouldRun: Bool { live && service.store.hasAccounts }

    /// #2700 (F3): whether a settle probes at all. Prosper: `shouldRun`, as before. A client-mode host probes (and routes
    /// to a ccpool holder) while live, accounts or none; start() binds a free port only with one (bindsFreePort).
    package var shouldProbe: Bool { live && (service.config.clientMode || service.store.hasAccounts) }

    /// Start or stop to match `shouldRun`; `restart` also restarts a running listener. Blocks up to
    /// a few seconds (port probe + bind): only ever called on `queue`.
    @discardableResult
    private func settleNow(restart: Bool) -> AgentPoolService.Status {
        guard shouldProbe else {
            if service.status != .stopped { service.stop() }
            // #1676: ccpool off, or a quit that is not an update's relaunch: the keeper closes the port and exits.
            if !relaunching { service.config.keeper?.exit() }
            return service.status
        }
        // #2700: a client-mode host that now follows the owner lock (or lost its last account) stops its proxy; the start
        // below re-probes and binds nothing.
        if !service.bindsFreePort, case .running = service.status { service.stop() }
        // #1672 (R1665e n7): a toggle-off or quit queued behind a retry is seen per tick, before any bind.
        // #2700: shouldProbe (Prosper: shouldRun); a client with no account still probes, and start() binds only with one.
        if restart { return service.restart(stillWanted: { [self] in shouldProbe }) }
        if case .running = service.status { return service.status }
        // A port another program holds is probed again on each event (an add, an enable, a click):
        // one GET of the health path, never a retry loop (the bind retry is for a free port only).
        return service.start(bindRetry: AgentPoolService.timeWaitRetry, stillWanted: { [self] in shouldProbe })
    }

    /// Queue one settle and wait for it, off the caller's thread.
    package func settle(restart: Bool = false) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                settleNow(restart: restart)
                watchHolder()
                done.resume()
            }
        }
    }

    /// #2700 (2.6 (c), section 3 step 8): the ccpool pid that held the port at the last settle (from its health answer),
    /// watched for its exit. Read and written on `queue` only.
    private var watched: (pid: pid_t, cancel: @Sendable () -> Void)?

    /// #2700: when another ccpool holds the port under a known pid, its exit settles again (one more probe: a free port
    /// starts), so a standalone ccpool or a plugin pool that quits does not leave this pool stopped until the next
    /// event. Any other status ends the watch. One watch at a time; the same pid is not watched twice. On `queue`.
    private func watchHolder() {
        watchHolderExit()
        armReprobe()
    }

    /// #2700 (QA q1774): the pid whose watch last fired. It is not watched again until the status leaves
    /// .heldByAgentPool or names another pid: a pid that is no live local process (a forwarded or containerized ccpool
    /// reporting its own namespace pid) fires at once, and re-watching it would probe back to back. On `queue` only.
    private var fired: pid_t?

    private func watchHolderExit() {
        var pid: pid_t?
        if case .heldByAgentPool(let p?) = service.status, p > 1, p != Int(getpid()) { pid = pid_t(exactly: p) }
        if pid != fired { fired = nil }
        if pid != nil, pid == fired { pid = nil }
        guard pid != watched?.pid else { return }
        watched?.cancel()
        watched = nil
        // The take-over's own checks (AgentPoolService.takeOver): only a process of this user that listens on the port is
        // watched; anything else waits for the 10 s re-probe (armed while .heldByAgentPool).
        guard let pid, service.config.ownedByUser(pid), service.config.listensOn(pid, service.config.port) else { return }
        let cancel = service.config.watchExit(pid) { [weak self] in self?.holderExited(pid) }
        watched = (pid, cancel)
    }

    private func holderExited(_ pid: pid_t) {
        queue.async { [self] in
            guard watched?.pid == pid else { return }
            watched?.cancel()
            watched = nil
            fired = pid
            service.logger.note(nil, "the ccpool that held the port exited; probing again")
            settleNow(restart: false)
            watchHolder()
            service.onStatusChange?()
        }
    }

    /// #2700: the slow re-probe (the #1640/#2651 timer slack policy: up to 10 % late, so macOS can coalesce it).
    package static let reprobeInterval: TimeInterval = 10
    package static let reprobeTolerance: TimeInterval = reprobeInterval / 10

    /// #2700: the armed re-probe's cancel. Read and written on `queue` only.
    private var reprobe: (@Sendable () -> Void)?

    /// #2700 (F1, F2): while another ccpool holds the port (any mode: a holder that stops its proxy but lives on ends no
    /// pid watch), or while a client-mode host that may not bind (a follower, or no account) sits stopped or held by
    /// another program, a settle runs every `reprobeInterval`. Not live, running, failed: none.
    private var wantsReprobe: Bool {
        guard shouldProbe else { return false }
        switch service.status {
        case .heldByAgentPool: return true
        case .stopped, .heldByOther: return service.config.clientMode && !service.bindsFreePort
        case .running, .failed: return false
        }
    }

    /// #2700: arm or disarm the re-probe to match `wantsReprobe`; one timer at a time. On `queue`.
    private func armReprobe() {
        guard wantsReprobe else {
            reprobe?()
            reprobe = nil
            return
        }
        guard reprobe == nil else { return }
        reprobe = service.config.every(Self.reprobeInterval, Self.reprobeTolerance) { [weak self] in self?.reprobeTick() }
    }

    /// #2700: one tick: the existing settle (one probe), then the same watch bookkeeping. Logs and redraws only when the
    /// status changes.
    private func reprobeTick() {
        queue.async { [self] in
            guard reprobe != nil else { return }
            let before = service.status
            service.quietRepeats = true
            settleNow(restart: false)
            service.quietRepeats = false
            watchHolder()
            if service.status != before { service.onStatusChange?() }
        }
    }

    /// #1660: "Stop ccpool and start" on the same queue as every start and stop; only while the proxy
    /// should run (otherwise a settle, which never signals). `pid` nil: whichever ccpool holds the port (#1665).
    package func takeOver(pid: Int?) async -> AgentPoolService.TakeOver {
        await withCheckedContinuation { (done: CheckedContinuation<AgentPoolService.TakeOver, Never>) in
            queue.async { [self] in
                let result: AgentPoolService.TakeOver = shouldRun ? service.takeOver(pid: pid, stillWanted: { [self] in shouldRun }) : .started(settleNow(restart: false))
                watchHolder()
                done.resume(returning: result)
            }
        }
    }

    /// #1190 INFO-1: the app quits. Not live any more, and a stop queued behind any start or restart
    /// in flight, so a listener that start publishes late is stopped too. Blocks the caller (main, at
    /// quit) up to `timeout`; false when that ran out (a start still in its probe or bind): the stop
    /// stays queued and runs when that start returns, if the process is still alive.
    @discardableResult
    package func quit(timeout: TimeInterval) -> Bool {
        live = false
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            settleNow(restart: false)
            watchHolder()
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success
    }
}

/// #871 P2b-1: the one owner of the production ccpool objects: the store (state.json, 0600 in a
/// 0700 directory), the Keychain secrets, the proxy service, its life cycle and the pane model.
///
/// The app's instance (`shared`) is built by the first push of a live extension and never before:
/// a disabled extension builds nothing, opens no file, touches no Keychain item and binds nothing.
/// Under XCTest `production()` builds nothing at all; tests build their own instance on a temp
/// directory, memory secrets and an ephemeral port.
///
/// Isolation: @MainActor (AppDelegate and Settings use it). It hands no closure to a queue: the
/// blocking work goes through the model's detached tasks and `AgentPoolLifecycle`.
@MainActor
package final class AgentPoolRuntime {
    package let store: AgentPoolStore
    package let secrets: AgentPoolSecrets
    package let service: AgentPoolService
    package let lifecycle: AgentPoolLifecycle
    package let model: AgentPoolPaneModel
    /// P2b-2: the person's toggle as the pane writes it (the model's defaults), readable off main.
    private let routeOn: @Sendable () -> Bool
    /// #2009: "Start new Codex sessions through the pool", stored beside it.
    private let codexRouteOn: @Sendable () -> Bool
    /// #1890: the session's inherited ANTHROPIC_BASE_URL (AgentPool.InheritedBaseURL); always nil without a probe (XCTest).
    private let inherited: @Sendable (_ wait: Bool) -> String?
    /// #1892: Prosper's own ANTHROPIC_BASE_URL, read once at init (the spawn env's source).
    private let own: @Sendable () -> String?
    private var relaunchObserver: NSObjectProtocol?

    package init(directory: URL, secrets: AgentPoolSecrets, config: AgentPoolServiceConfig, vaultURL: URL,
         defaults: UserDefaults = EngineHost.current.defaults, probeBase: URL = AgentPoolService.productionUpstream,
         logger: AgentPoolLogger = AgentPoolOSLog(), trash: @escaping AgentPoolVaultImport.Trash = AgentPoolVaultImport.moveToTrash,
         launcherPath: String? = nil, baseURLProbe: AgentPool.InheritedBaseURL.Probe? = AgentPool.InheritedBaseURL.live) {
        store = AgentPoolStore(directory: directory, logger: logger)
        self.secrets = secrets
        config.exhaustedThreshold = AgentPoolPaneModel.exhaustedValue(in: defaults)
        service = AgentPoolService(config: config, store: store, secrets: secrets, logger: logger)
        lifecycle = AgentPoolLifecycle(service: service)
        let made = AgentPoolPaneModel(store: store, secrets: secrets, service: service, logger: logger, defaults: defaults,
                                   probeBase: probeBase, vaultURL: vaultURL, trash: trash, launcherPath: launcherPath,
                                   lifecycle: lifecycle)
        model = made
        // #1890: a background probe that lands redraws the pane line and the form's hint (both watch the model).
        let processValue = AgentPool.processBaseURL()
        let found = baseURLProbe.map { probe in
            AgentPool.InheritedBaseURL(probe: probe, process: processValue) { [weak made] in
                DispatchQueue.main.async { MainActor.assumeIsolated { made?.objectWillChange.send() } }
            }
        }
        found?.start() // #1891: probe now, off main, so no spawn waits for the login shell
        let read: @Sendable (_ wait: Bool) -> String? = { found?.read(wait: $0) }
        inherited = read
        made.inheritedBaseURL = read
        let ownRead: @Sendable () -> String? = { processValue }
        own = ownRead
        made.ownBaseURL = ownRead
        // UserDefaults is thread-safe; held the way Preferences.defaults is.
        nonisolated(unsafe) let routeDefaults = defaults
        routeOn = { AgentPoolPaneModel.routeValue(in: routeDefaults) }
        codexRouteOn = { AgentPoolPaneModel.codexRouteValue(in: routeDefaults) }
        // #2039: stale login scratch folders of an earlier quit or crash, off main.
        let loginRoot = directory.appendingPathComponent("codex-login", isDirectory: true)
        DispatchQueue.global(qos: .utility).async { CodexLogin.sweep(root: loginRoot) }
    }

    /// Launch, enable and disable: the proxy follows the extension (and the account list).
    @discardableResult
    package func setLive(_ live: Bool) -> Task<Void, Never>? {
        lifecycle.live = live
        return model.reconcileProxy()
    }

    /// P2b-2: what new Agent Sessions route on (AgentIslandController.sessionEnvContributors, the New session
    /// form's hint): the pane's toggle, this proxy's status and this pool's accounts, read at each call.
    package var routing: AgentPool.Routing { service.routing(on: routeOn, inherited: inherited, own: own, codexOn: codexRouteOn) }

    /// The app quits: the stop runs on the life cycle's queue, after any start in flight (#1190
    /// INFO-1), and no queued start binds again. Waits at most `timeout` on main; past it the
    /// published listener is stopped here as before and the queued stop catches a late one.
    package func quit(timeout: TimeInterval = 2) {
        if !lifecycle.quit(timeout: timeout) { service.stop() }
    }

    /// #1665: prosper://ccpool/takeover (AppDelegate's prosper switch), for a person away from the pane. The pane
    /// button's own path (model.takeOverProxy, on the life cycle's queue): a free port starts, a recognized ccpool
    /// holder is taken over, another program's port is left alone (start logs it), a running proxy stays as it is.
    /// Only while the proxy should run (the extension live, an account in the pool). No window, no activation.
    @discardableResult
    /// #2012: prosper://agentpool/… and its alias prosper://ccpool/… (one release) both come here; the log names the one used.
    package static func openLink(_ url: URL, runtime: AgentPoolRuntime? = shared) -> Task<Void, Never>? {
        let link = "prosper://\(url.host == "ccpool" ? "ccpool" : "agentpool")"
        guard url.path == "/takeover" else {
            AgentPoolOSLog().note(nil, "\(link): unknown path; nothing done")
            return nil
        }
        guard let runtime else {
            AgentPoolOSLog().note(nil, "\(link)/takeover: the Agent Account Pool extension is off; nothing done")
            return nil
        }
        guard runtime.lifecycle.shouldRun else {
            runtime.service.logger.note(nil, "\(link)/takeover: the extension is off or the pool has no account; nothing done")
            return nil
        }
        runtime.service.logger.note(nil, "\(link)/takeover")
        return runtime.model.takeOverProxy(pid: nil)
    }

    // MARK: The app's instance

    /// Built by the first live push (AppDelegate), kept for the life of the process.
    package private(set) static var shared: AgentPoolRuntime?

    /// #2031: the Codex --revive/--restart rule with this instance's routing; none built: the rule with no pool words.
    package static var reviveCodexFlags: CodexReviveFlags {
        if let shared { return shared.routing.reviveCodexFlags }
        return { argvs in AgentPool.codexReviveFlags(argvs, words: []) }
    }

    /// AppDelegate's push of the extension's live flag, at launch and on every enable/disable.
    /// #915: and host.ccpool.status() reads this instance's service from then on (the off answer while none is built).
    package static func setExtensionLive(_ live: Bool) {
        push(live, into: &shared, build: { production(productionConfig()) })
        statusSink(AgentPoolService.statusSource(shared?.service))
    }

    // MARK: The host's seams (#2644): inert until the host sets them at launch (Prosper: installProsper()).

    /// The pool the first live push builds; nil (the default): none is built.
    package static var productionConfig: @MainActor () -> PoolConfig? = { nil }
    /// Where host.ccpool.status() reads from: handed this instance's answer (or the off answer) on every push.
    package static var statusSink: @MainActor (_ source: @escaping @Sendable () -> String) -> Void = { _ in }
    /// The notification an update's relaunch posts (Prosper: Sparkle's); nil: no relaunch keeps the port.
    package static var relaunchNotification: Notification.Name?

    /// #1190 INFO-5 (b): the push, on a slot a test owns. The first live push builds; a push while
    /// nothing is built and the extension is off builds nothing.
    /// #1219 (R1205-2): each instance push() builds, sent on main right after it is stored (an open New session form
    /// attaches its hint to it). Main-actor isolated, as push() is.
    package static let built = PassthroughSubject<AgentPoolRuntime, Never>()

    @discardableResult
    package static func push(_ live: Bool, into slot: inout AgentPoolRuntime?, build: () -> AgentPoolRuntime?) -> Task<Void, Never>? {
        if slot == nil, live, let made = build() {
            slot = made
            built.send(made)
        }
        return slot?.setLive(live)
    }

    /// The production objects, or nil under XCTest: no test run builds them, reads the real
    /// Application Support store, or reaches the Keychain through them.
    /// #2644: `pool` is the host's PoolConfig (Prosper's: PoolConfig.prosper()); nil: nothing is built.
    package static func production(_ pool: PoolConfig?) -> AgentPoolRuntime? {
        guard NSClassFromString("XCTestCase") == nil, let pool else { return nil }
        let made = build(pool, secrets: AgentPoolKeychainSecrets(service: pool.keychainService))
        // #1676: an update's relaunch keeps the port (the keeper holds it until the new app fetches it). Kept for the
        // process's life, like the instance. @Sendable: Sparkle may post off main.
        if let relaunch = relaunchNotification {
            made.relaunchObserver = NotificationCenter.default.addObserver(forName: relaunch, object: nil,
                                                                           queue: nil) { @Sendable [lifecycle = made.lifecycle] _ in lifecycle.relaunching = true }
        }
        // #2700: a client-mode host built while it follows the owner lock binds nothing from its first start.
        made.roleChanged(EngineOwnerGate.shared.role)
        return made
    }

    /// #2714: the objects of `pool` with `secrets`, unstarted, as production(_:) builds them (it adds Sparkle's relaunch
    /// notice and the owner lock's role); a library host's Pool(config:host:) builds through here too, with its own
    /// defaults store. No XCTest guard of its own: the caller picks the secrets (Pool: memory ones under XCTest).
    package static func build(_ pool: PoolConfig, secrets: AgentPoolSecrets,
                              defaults: UserDefaults = EngineHost.current.defaults) -> AgentPoolRuntime {
        var config = AgentPoolServiceConfig()
        config.port = pool.port
        config.clientMode = pool.clientMode
        config.keeper = keeperLink(pool)
        return AgentPoolRuntime(directory: pool.directory, secrets: secrets, config: config,
                                vaultURL: AgentPoolVaultImport.vaultURL(home: FileManager.default.homeDirectoryForCurrentUser,
                                                                   environment: ProcessInfo.processInfo.environment),
                                defaults: defaults, launcherPath: pool.launcherPath)
    }

    /// #2700: the port keeper link of `pool`: only for a host whose peer identity is the one the keeper admits
    /// (PortKeeper.appIdentifier); none (nil, or another identity the keeper would refuse) runs without a keeper.
    /// #2639: the keeper comes from the host (Prosper: the engine host's tools, the app bundle's copy).
    package static func keeperLink(_ pool: PoolConfig, team: String? = PortKeeper.systemOwnTeam) -> AgentPoolKeeperLink? {
        guard pool.keeperPeerIdentity == PoolConfig.keeperAppIdentifier else { return nil }
        let keeperDir = pool.directory.appendingPathComponent("keeper", isDirectory: true)
        return AgentPoolKeeperLink(directory: keeperDir, port: pool.port,
                                   spawner: AgentPoolKeeperLink.posixSpawn(executable: pool.keeperPath, directory: keeperDir, port: pool.port),
                                   team: team)
    }

    /// #2700 (OQ-251): the hand-over. A client-mode host (PoolConfig.clientMode) wires its owner lock's onRoleChange here:
    /// as a follower (Prosper.app took the lock) its pool stops, binds nothing and routes to the proxy that answers; as
    /// the owner (or with no lock, nil) it may bind again. nil when nothing changes or the extension is not live.
    /// Prosper's own pool is not part of the owner lock (2.5): outside client mode this does nothing.
    @discardableResult
    package func roleChanged(_ role: EngineRole?) -> Task<Void, Never>? {
        guard service.config.clientMode else { return nil }
        let follower: Bool
        if case .follower = role { follower = true } else { follower = false }
        guard service.yieldsPort != follower else { return nil }
        service.yieldsPort = follower
        service.logger.note(nil, follower ? "engine follower: the pool hands its port over" : "engine owner: the pool may bind")
        return lifecycle.live ? model.reconcileProxy() : nil
    }

    /// #915 (spec 3.5): the shipped launcher, inside the bundled ccpool extension in Contents/Resources/extensions
    /// (scripts/bundle.sh copies Resources/extensions there; ExtensionRegistry.bundledSystemDir finds it). nil when
    /// the app has no bundled extensions dir (a bare `swift run`): the pane then names bin/ccpool-launch relatively.
    /// #2639: production() reads ToolLocator.poolLauncher, which EngineHostTests holds equal to this rule.
    package static func launcherPath(extensionsDir: URL?) -> String? {
        extensionsDir?.appending(path: "ccpool/bin/ccpool-launch").path
    }
}

/// #915 (spec 3.5): host.ccpool.status(), label-level. The keys are running, port, current (absent when none) and
/// accounts, each {label, state, until (absent unless limited or held)}: never a token, a Keychain id, a header value,
/// a usage figure or a pin. Reads the lock-guarded status and store only, so it answers on any thread.
extension AgentPoolService {
    /// What host.ccpool.status() reads: this service, or the off answer (not running, the default port, no accounts)
    /// while nothing is built. Formed here, in nonisolated code, never in @MainActor code (errata C7): any thread calls it.
    package static func statusSource(_ service: AgentPoolService?) -> @Sendable () -> String {
        { service?.statusJSON() ?? statusJSON(running: false, port: defaultPort, state: nil, now: 0) }
    }

    package func statusJSON(now: Double = Date().timeIntervalSince1970) -> String {
        if case .running(let port) = status { return Self.statusJSON(running: true, port: port, state: store.snapshot, now: now) }
        return Self.statusJSON(running: false, port: config.port, state: store.snapshot, now: now)
    }

    /// #2644: the answer when the status cannot be encoded (the host's off answer; Prosper's extension host API has the same bytes).
    package static let offJSON = #"{"accounts":[],"port":0,"running":false}"#

    package static func statusJSON(running: Bool, port: UInt16, state: AgentPoolState?, now: Double) -> String {
        var obj: [String: Any] = ["running": running, "port": Int(port)]
        if let current = state?.current { obj["current"] = current }
        // #1838: alphabetical, as the pane lists them; `order` is only the membership list.
        obj["accounts"] = accounts(state, now: now).map(row)
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return offJSON }
        return String(decoding: data, as: UTF8.self)
    }

    /// One account of the status answer, {label, state, until}; nil for a label the state does not hold.
    /// #1674: the loopback hold / clear answer is this same row.
    /// #2714: the JSON row is the typed one (Pool.status reads the same PoolAccount), so the two answers cannot drift.
    package static func statusRow(label: String, state: AgentPoolState?, now: Double) -> [String: Any]? {
        account(label: label, state: state, now: now).map(row)
    }

    /// #2714: one PoolAccount as the status answer's row: {label, state} plus `until` when it has one.
    package static func row(_ account: PoolAccount) -> [String: Any] {
        var row: [String: Any] = ["label": account.label, "state": account.state.rawValue]
        if let until = account.until { row["until"] = until }
        return row
    }

    /// #2714: the status answer's accounts, alphabetical (#1838), each label-level.
    package static func accounts(_ state: AgentPoolState?, now: Double) -> [PoolAccount] {
        (state?.order ?? []).sorted(by: AgentPoolCore.labelFirst).compactMap { account(label: $0, state: state, now: now) }
    }

    /// One account of the status answer (label, state, until); nil for a label the state does not hold.
    /// #2714: typed; statusRow is this as JSON.
    package static func account(label: String, state: AgentPoolState?, now: Double) -> PoolAccount? {
        guard let account = state?.accounts[label] else { return nil }
        // The Refresh-only states (rejected, unverified) live in the pane model, not the store: never reached here.
        let row = AgentPoolPaneModel.rowState(label: label, account: account, current: state?.current, now: now,
                                           rejected: [], unverified: [])
        switch row {
        case .active: return PoolAccount(label: label, state: .active, until: nil)
        case .ready, .rejected, .unverified: return PoolAccount(label: label, state: .ready, until: nil)
        case .limited(let until, _): return PoolAccount(label: label, state: .limited, until: until)
        case .held(let until): return PoolAccount(label: label, state: .held, until: until)
        case .refused, .signedOut: return PoolAccount(label: label, state: .refused, until: nil)
        }
    }

    /// #2714 (docs 2.2): Pool.status, the same answer as statusJSON(now:) typed: the bound port while running, else the
    /// configured one.
    package func poolStatus(now: Double = Date().timeIntervalSince1970) -> PoolStatus {
        let state = store.snapshot
        let accounts = Self.accounts(state, now: now)
        if case .running(let port) = status {
            return PoolStatus(running: true, port: port, current: state.current, accounts: accounts)
        }
        return PoolStatus(running: false, port: config.port, current: state.current, accounts: accounts)
    }
}
