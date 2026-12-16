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
final class AgentPoolLifecycle: @unchecked Sendable {
    let service: AgentPoolService
    private let queue = DispatchQueue(label: "com.prosper.ccpool.lifecycle")
    private let lock = NSLock()
    private var _live = false
    private var _relaunching = false

    init(service: AgentPoolService) { self.service = service }

    /// #1676: Sparkle said it relaunches the app (an update): the stop at quit leaves the port keeper holding the port.
    var relaunching: Bool {
        get { lock.withLock { _relaunching } }
        set { lock.withLock { _relaunching = newValue } }
    }

    /// The extension's live flag, as AppDelegate last pushed it.
    var live: Bool {
        get { lock.withLock { _live } }
        set { lock.withLock { _live = newValue } }
    }

    var shouldRun: Bool { live && service.store.hasAccounts }

    /// Start or stop to match `shouldRun`; `restart` also restarts a running listener. Blocks up to
    /// a few seconds (port probe + bind): only ever called on `queue`.
    @discardableResult
    private func settleNow(restart: Bool) -> AgentPoolService.Status {
        guard shouldRun else {
            if service.status != .stopped { service.stop() }
            // #1676: ccpool off, or a quit that is not an update's relaunch: the keeper closes the port and exits.
            if !relaunching { service.config.keeper?.exit() }
            return service.status
        }
        // #1672 (R1665e n7): a toggle-off or quit queued behind a retry is seen per tick, before any bind.
        if restart { return service.restart(stillWanted: { [self] in shouldRun }) }
        if case .running = service.status { return service.status }
        // A port another program holds is probed again on each event (an add, an enable, a click):
        // one GET of the health path, never a retry loop (the bind retry is for a free port only).
        return service.start(bindRetry: AgentPoolService.timeWaitRetry, stillWanted: { [self] in shouldRun })
    }

    /// Queue one settle and wait for it, off the caller's thread.
    func settle(restart: Bool = false) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                settleNow(restart: restart)
                done.resume()
            }
        }
    }

    /// #1660: "Stop ccpool and start" on the same queue as every start and stop; only while the proxy
    /// should run (otherwise a settle, which never signals). `pid` nil: whichever ccpool holds the port (#1665).
    func takeOver(pid: Int?) async -> AgentPoolService.TakeOver {
        await withCheckedContinuation { (done: CheckedContinuation<AgentPoolService.TakeOver, Never>) in
            queue.async { [self] in
                done.resume(returning: shouldRun ? service.takeOver(pid: pid, stillWanted: { [self] in shouldRun }) : .started(settleNow(restart: false)))
            }
        }
    }

    /// #1190 INFO-1: the app quits. Not live any more, and a stop queued behind any start or restart
    /// in flight, so a listener that start publishes late is stopped too. Blocks the caller (main, at
    /// quit) up to `timeout`; false when that ran out (a start still in its probe or bind): the stop
    /// stays queued and runs when that start returns, if the process is still alive.
    @discardableResult
    func quit(timeout: TimeInterval) -> Bool {
        live = false
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            settleNow(restart: false)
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
final class AgentPoolRuntime {
    let store: AgentPoolStore
    let secrets: AgentPoolSecrets
    let service: AgentPoolService
    let lifecycle: AgentPoolLifecycle
    let model: AgentPoolPaneModel
    /// P2b-2: the person's toggle as the pane writes it (the model's defaults), readable off main.
    private let routeOn: @Sendable () -> Bool
    /// #2009: "Start new Codex sessions through the pool", stored beside it.
    private let codexRouteOn: @Sendable () -> Bool
    /// #1890: the session's inherited ANTHROPIC_BASE_URL (AgentPool.InheritedBaseURL); always nil without a probe (XCTest).
    private let inherited: @Sendable (_ wait: Bool) -> String?
    /// #1892: Prosper's own ANTHROPIC_BASE_URL, read once at init (the spawn env's source).
    private let own: @Sendable () -> String?
    private var relaunchObserver: NSObjectProtocol?

    init(directory: URL, secrets: AgentPoolSecrets, config: AgentPoolServiceConfig, vaultURL: URL,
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
    func setLive(_ live: Bool) -> Task<Void, Never>? {
        lifecycle.live = live
        return model.reconcileProxy()
    }

    /// P2b-2: what new Agent Sessions route on (AgentIslandController.sessionEnvContributors, the New session
    /// form's hint): the pane's toggle, this proxy's status and this pool's accounts, read at each call.
    var routing: AgentPool.Routing { service.routing(on: routeOn, inherited: inherited, own: own, codexOn: codexRouteOn) }

    /// #1537: the Agent Island's plan usage line: the current account's last usage sample (relayed replies or a
    /// Refresh) and its reset stamps, as a plain island value. nil without a current account or a sample.
    /// #2011: `harness`'s current account (the focused session's harness; the island passes claude when unknown).
    func planUsage(now: Double, harness: String = ClaudeHarness.id) -> AgentPlanUsage? {
        let st = store.snapshot
        guard let label = st.currents[harness], let account = st.accounts[label], account.harness == harness,
              let sample = store.usageSample(label),
              var u = AgentPlanUsage(util: sample.util, at: sample.at, reset: account.reset, now: now) else { return nil }
        u.plan = Self.planTitles[harness] ?? harness
        // #2203: the pooled free figures (planLimits' pool cells: AgentPoolCore.headroom over the same LiveAccounts) and each
        // account, from the same memory the tick already reads: one pass over the harness's accounts, no file, no network.
        var live: [AgentPoolCore.LiveAccount] = []
        for l in st.order {
            guard let acct = st.accounts[l], acct.harness == harness else { continue }
            let s = l == label ? sample : store.usageSample(l)
            live.append(.init(util: s?.util ?? [:], reset: acct.reset, spent: acct.cooldown, at: s?.at ?? now))
            u.accounts.append(.init(label: l, isCurrent: l == label, util: s?.util ?? [:], at: s?.at, reset: acct.reset,
                                    cooldown: acct.cooldown, claims: Self.lineClaims, now: now, harness: harness))
        }
        u.accounts = AgentPlanLimits.sorted(u.accounts)
        u.sessionPool = AgentPoolCore.headroom(live, claim: "five_hour", at: now)
        u.weekPool = AgentPoolCore.headroom(live, claim: "seven_day", at: now)
        return u
    }

    /// #2203: the line's two windows, in its words, for the help's account rows.
    static let lineClaims: [(claim: String, name: String)] = [("five_hour", "5h"), ("seven_day", "week")]

    /// #2011: the island's harnesses in group order, with their titles.
    static let planHarnesses: [any PoolHarness] = [ClaudeHarness(), AgentPoolCodexHarness()]
    static let planTitles = [ClaudeHarness.id: "Claude", AgentPoolCodexHarness.id: "Codex"]

    /// #2011: a claim's popover word in `harness`'s display (Codex: "5h", "week", "<n>d" as its pane says).
    nonisolated static func claimName(_ claim: String, harness: any PoolHarness) -> String {
        harness.id == AgentPoolCodexHarness.id ? AgentPoolCodexHarness.displayName(claim) : harness.display[claim] ?? claim
    }

    /// #1898: the island's limits popover (read only): every account's limits under the line's stale rule, its earliest
    /// cooldown in force and its sample's age, plus the pool's free share over those same fresh values in the pane's words.
    /// Memory only (the snapshot and the samples): no file, no network.
    /// #2011: one group per harness that has accounts (one pass over the snapshot), each with its own display and current.
    func planLimits(now: Double) -> AgentPlanLimits {
        let st = store.snapshot
        var live: [String: [AgentPoolCore.LiveAccount]] = [:]
        var accounts: [String: [AgentPlanLimits.Account]] = [:]
        for label in st.order {
            guard let acct = st.accounts[label],
                  let h = Self.planHarnesses.first(where: { $0.id == acct.harness }) else { continue }   // an unknown harness: not drawn
            let sample = store.usageSample(label)
            let extra = (sample?.util.keys).map { $0.filter { !h.displayOrder.contains($0) }.sorted() } ?? []
            accounts[h.id, default: []].append(.init(label: label, isCurrent: st.currents[h.id] == label, util: sample?.util ?? [:],
                                                     at: sample?.at, reset: acct.reset, cooldown: acct.cooldown,
                                                     claims: (h.displayOrder + extra).map { ($0, Self.claimName($0, harness: h)) },
                                                     now: now, harness: h.id))
            // #1907: the whole sample and its epoch; headroom applies the stale rule itself (a stale claim has rolled over).
            live[h.id, default: []].append(.init(util: sample?.util ?? [:], reset: acct.reset, spent: acct.cooldown, at: sample?.at ?? now))
        }
        return AgentPlanLimits(groups: Self.planHarnesses.compactMap { h in
            guard let list = accounts[h.id] else { return nil }
            // poolText names a cell by Claude's display; a cell carrying the harness's own word reads the same for Claude.
            let cells = AgentPoolCore.poolCells(live[h.id] ?? [], now: now).map { var c = $0; c.claim = Self.claimName(c.claim, harness: h); return c }
            return .init(harness: h.id, title: Self.planTitles[h.id] ?? h.id, pool: AgentPoolPaneModel.poolText(cells, timeZone: model.timeZone),
                         accounts: list)
        })
    }

    /// #1899: the last hour's usage record samples per account label and claim, for the popover's pace. The day files are read
    /// and decoded off main (the reader's own caps); only the directory and the id -> label map are read here.
    func planPace(now: Double) async -> [String: [String: [AgentPlanLimits.PaceSample]]] {
        let dir = store.usageDirectory
        let labels = AgentPoolUsageStatsModel.labels(store.snapshot)
        return await Task.detached { Self.paceSamples(AgentPoolUsageReader.readNow(directory: dir, range: .hour, now: now).rows, labels: labels) }.value
    }

    /// Pure: rows of accounts still in the pool, every claim with both a use and a reset.
    nonisolated static func paceSamples(_ rows: [AgentPoolUsageEntry], labels: [String: String]) -> [String: [String: [AgentPlanLimits.PaceSample]]] {
        var out: [String: [String: [AgentPlanLimits.PaceSample]]] = [:]
        for row in rows {
            guard let label = labels[row.acct] else { continue }
            for (claim, c) in row.lim {
                guard let u = c.u, let r = c.r else { continue }
                out[label, default: [:]][claim, default: []].append(.init(t: row.t, u: u, r: r))
            }
        }
        return out
    }

    /// The app quits: the stop runs on the life cycle's queue, after any start in flight (#1190
    /// INFO-1), and no queued start binds again. Waits at most `timeout` on main; past it the
    /// published listener is stopped here as before and the queued stop catches a late one.
    func quit(timeout: TimeInterval = 2) {
        if !lifecycle.quit(timeout: timeout) { service.stop() }
    }

    /// #1665: prosper://ccpool/takeover (AppDelegate's prosper switch), for a person away from the pane. The pane
    /// button's own path (model.takeOverProxy, on the life cycle's queue): a free port starts, a recognized ccpool
    /// holder is taken over, another program's port is left alone (start logs it), a running proxy stays as it is.
    /// Only while the proxy should run (the extension live, an account in the pool). No window, no activation.
    @discardableResult
    /// #2012: prosper://agentpool/… and its alias prosper://ccpool/… (one release) both come here; the log names the one used.
    static func openLink(_ url: URL, runtime: AgentPoolRuntime? = shared) -> Task<Void, Never>? {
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
    private(set) static var shared: AgentPoolRuntime?

    /// #2031: the Codex --revive/--restart rule with this instance's routing; none built: the rule with no pool words.
    static var reviveCodexFlags: CodexReviveFlags {
        if let shared { return shared.routing.reviveCodexFlags }
        return { argvs in AgentPool.codexReviveFlags(argvs, words: []) }
    }

    /// AppDelegate's push of the extension's live flag, at launch and on every enable/disable.
    /// #915: and host.ccpool.status() reads this instance's service from then on (the off answer while none is built).
    static func setExtensionLive(_ live: Bool) {
        push(live, into: &shared, build: { production(productionConfig()) })
        statusSink(AgentPoolService.statusSource(shared?.service))
    }

    // MARK: The host's seams (#2644): inert until the host sets them at launch (Prosper: installProsper()).

    /// The pool the first live push builds; nil (the default): none is built.
    static var productionConfig: @MainActor () -> PoolConfig? = { nil }
    /// Where host.ccpool.status() reads from: handed this instance's answer (or the off answer) on every push.
    static var statusSink: @MainActor (_ source: @escaping @Sendable () -> String) -> Void = { _ in }
    /// The notification an update's relaunch posts (Prosper: Sparkle's); nil: no relaunch keeps the port.
    static var relaunchNotification: Notification.Name?

    /// #1190 INFO-5 (b): the push, on a slot a test owns. The first live push builds; a push while
    /// nothing is built and the extension is off builds nothing.
    /// #1219 (R1205-2): each instance push() builds, sent on main right after it is stored (an open New session form
    /// attaches its hint to it). Main-actor isolated, as push() is.
    static let built = PassthroughSubject<AgentPoolRuntime, Never>()

    @discardableResult
    static func push(_ live: Bool, into slot: inout AgentPoolRuntime?, build: () -> AgentPoolRuntime?) -> Task<Void, Never>? {
        if slot == nil, live, let made = build() {
            slot = made
            built.send(made)
        }
        return slot?.setLive(live)
    }

    /// The production objects, or nil under XCTest: no test run builds them, reads the real
    /// Application Support store, or reaches the Keychain through them.
    /// #2644: `pool` is the host's PoolConfig (Prosper's: PoolConfig.prosper()); nil: nothing is built.
    static func production(_ pool: PoolConfig?) -> AgentPoolRuntime? {
        guard NSClassFromString("XCTestCase") == nil, let pool else { return nil }
        var config = AgentPoolServiceConfig()
        config.port = pool.port
        let keeperDir = pool.directory.appendingPathComponent("keeper", isDirectory: true)
        // #2639: the keeper and the launcher come from the host (Prosper: the engine host's tools, the app bundle's copies).
        let keeperExe = pool.keeperPath
        config.keeper = AgentPoolKeeperLink(directory: keeperDir, port: config.port,
                                         spawner: AgentPoolKeeperLink.posixSpawn(executable: keeperExe, directory: keeperDir, port: config.port))
        let made = AgentPoolRuntime(directory: pool.directory, secrets: AgentPoolKeychainSecrets(service: pool.keychainService),
                                 config: config,
                                 vaultURL: AgentPoolVaultImport.vaultURL(home: FileManager.default.homeDirectoryForCurrentUser,
                                                                    environment: ProcessInfo.processInfo.environment),
                                 launcherPath: pool.launcherPath)
        // #1676: an update's relaunch keeps the port (the keeper holds it until the new app fetches it). Kept for the
        // process's life, like the instance. @Sendable: Sparkle may post off main.
        if let relaunch = relaunchNotification {
            made.relaunchObserver = NotificationCenter.default.addObserver(forName: relaunch, object: nil,
                                                                           queue: nil) { @Sendable [lifecycle = made.lifecycle] _ in lifecycle.relaunching = true }
        }
        return made
    }

    /// #915 (spec 3.5): the shipped launcher, inside the bundled ccpool extension in Contents/Resources/extensions
    /// (scripts/bundle.sh copies Resources/extensions there; ExtensionRegistry.bundledSystemDir finds it). nil when
    /// the app has no bundled extensions dir (a bare `swift run`): the pane then names bin/ccpool-launch relatively.
    /// #2639: production() reads ToolLocator.poolLauncher, which EngineHostTests holds equal to this rule.
    static func launcherPath(extensionsDir: URL?) -> String? {
        extensionsDir?.appending(path: "ccpool/bin/ccpool-launch").path
    }
}

/// #915 (spec 3.5): host.ccpool.status(), label-level. The keys are running, port, current (absent when none) and
/// accounts, each {label, state, until (absent unless limited or held)}: never a token, a Keychain id, a header value,
/// a usage figure or a pin. Reads the lock-guarded status and store only, so it answers on any thread.
extension AgentPoolService {
    /// What host.ccpool.status() reads: this service, or the off answer (not running, the default port, no accounts)
    /// while nothing is built. Formed here, in nonisolated code, never in @MainActor code (errata C7): any thread calls it.
    static func statusSource(_ service: AgentPoolService?) -> @Sendable () -> String {
        { service?.statusJSON() ?? statusJSON(running: false, port: defaultPort, state: nil, now: 0) }
    }

    func statusJSON(now: Double = Date().timeIntervalSince1970) -> String {
        if case .running(let port) = status { return Self.statusJSON(running: true, port: port, state: store.snapshot, now: now) }
        return Self.statusJSON(running: false, port: config.port, state: store.snapshot, now: now)
    }

    /// #2644: the answer when the status cannot be encoded (the host's off answer; Prosper's extension host API has the same bytes).
    static let offJSON = #"{"accounts":[],"port":0,"running":false}"#

    static func statusJSON(running: Bool, port: UInt16, state: AgentPoolState?, now: Double) -> String {
        var obj: [String: Any] = ["running": running, "port": Int(port)]
        if let current = state?.current { obj["current"] = current }
        // #1838: alphabetical, as the pane lists them; `order` is only the membership list.
        obj["accounts"] = (state?.order ?? []).sorted(by: AgentPoolCore.labelFirst).compactMap { statusRow(label: $0, state: state, now: now) }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return offJSON }
        return String(decoding: data, as: UTF8.self)
    }

    /// One account of the status answer, {label, state, until}; nil for a label the state does not hold.
    /// #1674: the loopback hold / clear answer is this same row.
    static func statusRow(label: String, state: AgentPoolState?, now: Double) -> [String: Any]? {
        guard let account = state?.accounts[label] else { return nil }
        // The Refresh-only states (rejected, unverified) live in the pane model, not the store: never reached here.
        let row = AgentPoolPaneModel.rowState(label: label, account: account, current: state?.current, now: now,
                                           rejected: [], unverified: [])
        switch row {
        case .active: return ["label": label, "state": "active"]
        case .ready, .rejected, .unverified: return ["label": label, "state": "ready"]
        case .limited(let until, _): return ["label": label, "state": "limited", "until": until]
        case .held(let until): return ["label": label, "state": "held", "until": until]
        case .refused, .signedOut: return ["label": label, "state": "refused"]
        }
    }
}
