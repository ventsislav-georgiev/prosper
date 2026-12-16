import Combine
import ProsperEngineKernel
import Foundation

/// #871 P2a: everything the ccpool Settings pane shows and does, derived from the store, the
/// service status and the last Refresh report, against an injected clock.
///
/// Isolation: @MainActor (the pane's model). Every blocking or async step (the add-time probe,
/// Keychain writes, Refresh, the listener start/restart, the import) runs in `Task.detached` on
/// nonisolated statics: no closure formed here is handed to Network, URLSession, the store or a
/// queue unless it is @Sendable and nonisolated (errata C7). Results come back through
/// `await self?.…` on the main actor. The token typed into the pane lives in `tokenDraft` until
/// commit and in the detached add task's locals after; it is never logged, echoed, counted or
/// kept in any other property.
@MainActor
package final class AgentPoolPaneModel: ObservableObject {
    package nonisolated static let routeKey = "poolRoute.claude"
    /// #1890 (operator 2026-11-23): on by default. Never set: on; a stored choice (true or false) stands.
    package nonisolated static func routeValue(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: routeKey) == nil || defaults.bool(forKey: routeKey)
    }
    /// #2009: "Start new Codex sessions through the pool", stored like the Claude toggle: never set reads on.
    package nonisolated static let codexRouteKey = "poolRoute.codex"
    package nonisolated static func codexRouteValue(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: codexRouteKey) == nil || defaults.bool(forKey: codexRouteKey)
    }
    /// #1670: "Move off an account at", a Double 0.5...1.0 (1.0 = only when the account is spent).
    package nonisolated static let exhaustedKey = "poolExhaustedThreshold"
    package nonisolated static let exhaustedRange = 0.5...1.0
    /// A stored value as the proxy uses it: missing, non-finite or outside 0.5...1.0 reads as the default.
    package nonisolated static func exhaustedValue(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, exhaustedRange.contains(raw) else { return AgentPoolCore.exhaustedDefault }
        return raw
    }
    package nonisolated static func exhaustedValue(in defaults: UserDefaults) -> Double {
        exhaustedValue(defaults.object(forKey: exhaustedKey) as? Double)
    }

    package enum RowState: Equatable, Sendable {
        case active, ready
        case limited(until: Int, claims: [String])
        case held(until: Int)
        /// #1278: the account's token got a 401 (proxy or Refresh) at `since`; routing skips it.
        case refused(since: Int)
        /// #2007: a Codex account out of routing: its refresh token was refused or its login got a 401 it could not
        /// refresh past. Only a new sign-in brings it back.
        case signedOut(since: Int)
        case rejected
        /// The last check of this token could not answer (network error, no rate-limit headers).
        case unverified
    }

    package struct Row: Equatable, Identifiable {
        package var label: String
        package var state: RowState
        package var stateText: String
        package var usageText: String
        /// #1838: live sessions on this account (AgentPoolState.liveSessions); 0 when none.
        package var sessions = 0
        /// #2010: the account's harness id, and its credits text from the last Refresh (Codex; display only).
        package var harness = ClaudeHarness.id
        package var credits: String? = nil
        package var id: String { label }
    }

    package enum ImportPhase: Equatable {
        case idle
        case review(AgentPoolVaultImport.Plan)
        case imported(AgentPoolVaultImport.Outcome)
        case finished(String)
    }

    package let store: AgentPoolStore
    package let secrets: AgentPoolSecrets
    package let service: AgentPoolService
    package let logger: AgentPoolLogger
    package let defaults: UserDefaults
    package let clock: @Sendable () -> Double
    package let timeZone: TimeZone
    package let probeBase: URL
    package let vaultURL: URL
    package let trash: AgentPoolVaultImport.Trash
    package let launcherPath: String?
    /// P2b-1 (spec 3.2): starts and stops the proxy with the extension and the account list. nil
    /// for a model built without it (the P2a tests drive the service directly).
    package let lifecycle: AgentPoolLifecycle?

    @Published package var labelDraft = ""
    @Published package var tokenDraft = ""
    @Published package private(set) var busy = false
    /// Proxy starts, stops and restarts in flight (several events can queue one each).
    @Published private var proxyJobs = 0
    /// #1660: the ccpool pid the last "Stop ccpool and start" signalled (or refused to) that still holds the port.
    @Published package private(set) var stuckPid: Int?
    package var proxyBusy: Bool { proxyJobs > 0 }
    /// QA #739 INFO-8: whether the old vault exists, checked once per appearance and on Refresh,
    /// never per render.
    @Published package private(set) var vaultExists = false
    @Published package private(set) var refreshing = false
    @Published package var notice: String?
    /// The account whose actions are open.
    @Published package var selected: String?
    /// Remove asks first, in the pane: the label waiting for its confirm.
    @Published package private(set) var confirmingRemove: String?
    @Published package var renameDraft = ""
    @Published package var customHours = ""
    @Published package private(set) var report: AgentPoolUsage.Report?
    @Published package private(set) var rejected: Set<String> = []
    @Published package private(set) var unverified: Set<String> = []
    @Published package private(set) var importPhase: ImportPhase = .idle
    @Published package var importChoices: [String: AgentPoolVaultImport.Choice] = [:]
    /// #1484: the Usage history card's model; labels are today's, looked up from the Keychain id at each read.
    package lazy var usageStats = AgentPoolUsageStatsModel(directory: store.usageDirectory, clock: clock,
                                                labels: { [store] in AgentPoolUsageStatsModel.labels(store.snapshot) })

    package init(store: AgentPoolStore, secrets: AgentPoolSecrets, service: AgentPoolService, logger: AgentPoolLogger = AgentPoolOSLog(),
         defaults: UserDefaults = EngineHost.current.defaults,
         clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
         timeZone: TimeZone = .current, probeBase: URL = AgentPoolService.productionUpstream,
         vaultURL: URL, trash: @escaping AgentPoolVaultImport.Trash = AgentPoolVaultImport.moveToTrash,
         launcherPath: String? = nil, lifecycle: AgentPoolLifecycle? = nil) {
        self.store = store
        self.secrets = secrets
        self.service = service
        self.logger = logger
        self.defaults = defaults
        self.clock = clock
        self.timeZone = timeZone
        self.probeBase = probeBase
        self.vaultURL = vaultURL
        self.trash = trash
        self.launcherPath = launcherPath
        self.lifecycle = lifecycle
        store.onChange = Self.republisher(self)
        // #1219 (R1205-3): a listener lost after its start changes the status off main and tells nobody else.
        service.onStatusChange = Self.republisher(self)
    }

    /// QA #739 INFO-9: a state change made by the proxy (a limit, `current`) or by a hold reaches
    /// the visible pane at once instead of at the next 30 s tick. Formed in a nonisolated static,
    /// so the closure the store calls off main is never @MainActor (errata C7).
    package nonisolated static func republisher(_ model: AgentPoolPaneModel) -> @Sendable () -> Void {
        { [weak model] in
            guard let model else { return }
            Task { @MainActor in model.objectWillChange.send() }
        }
    }

    // MARK: Proxy row

    package var proxyRunning: Bool {
        if case .running = service.status { return true }
        return false
    }

    package var port: UInt16 {
        if case .running(let p) = service.status { return p }
        return service.config.port
    }

    package var proxyText: String {
        switch service.status {
        case .running(let p): return "Running on 127.0.0.1:\(p)"
        case .stopped: return "Stopped"
        case .heldByAgentPool(let pid?) where pid == stuckPid:
            return "ccpool (pid \(pid)) did not stop; quit it, then Start proxy."
        case .heldByAgentPool(let pid?) where pid == takeOverPid:
            return "Another ccpool proxy (pid \(pid)) holds port \(service.config.port). "
                + "Stop ccpool and start stops it and starts Prosper's proxy on the same port."
        case .heldByAgentPool(let pid):
            return "Another ccpool proxy\(pid.map { " (pid \($0))" } ?? "") holds port \(service.config.port). "
                + "Quit it, then Start proxy."
        case .heldByOther: return "Port \(service.config.port) is in use by another program"
        // QA #739 INFO-11: the service's fixed reason, never a raw system error text.
        case .failed(let why): return "Not running: \(why)"
        }
    }

    /// #1660: the ccpool pid "Stop ccpool and start" would signal: the held port's pid when the probe
    /// named one, never pid 1 or lower, never this process, never one that already did not stop.
    package var takeOverPid: Int? {
        guard case .heldByAgentPool(let pid?) = service.status, pid > 1, pid != Int(getpid()), pid != stuckPid else { return nil }
        return pid
    }

    /// The proxy button's title, also its accessibility label.
    package var proxyButtonTitle: String {
        proxyRunning ? "Restart proxy" : takeOverPid != nil ? "Stop ccpool and start" : "Start proxy"
    }

    /// The proxy button: restart, take over the port from another ccpool, or start.
    @discardableResult
    package func proxyButtonAction() -> Task<Void, Never> {
        if proxyRunning { return restartProxy() }
        if let pid = takeOverPid { return takeOverProxy(pid: pid) }
        return startProxy()
    }

    package var currentText: String { store.snapshot.current ?? "none yet" }

    /// The proxy row's second line: with no account the proxy does not run (spec 3.2). #1838: each session has its own
    /// account (AgentPoolCore.place); only requests without a session id (other clients) share `current` (AgentPoolCore.pick).
    package var proxySubtitle: String {
        guard store.hasAccounts else { return "Starts when the first account is added." }
        return "\(Self.spreadText(store.snapshot.liveSessions(now: clock())))\nOther clients: \(currentText)"
    }

    /// "3 sessions over 3 accounts"; a session with agents on two accounts counts once.
    package nonisolated static func spreadText(_ sessions: [String: Set<String>]) -> String {
        let n = sessions.values.reduce(into: Set<String>()) { $0.formUnion($1) }.count
        guard n > 0 else { return "No sessions yet: each new session gets the account with the most room." }
        return "\(count(n, "session")) over \(count(sessions.count, "account"))"
    }

    package nonisolated static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

    /// QA #734 INFO-4: state.json exists but could not be read; account changes are refused.
    package var storeProblem: String? { store.unreadable ? AgentPoolStore.unreadableNote : nil }

    // MARK: Accounts

    /// #1838: alphabetical by label (AgentPoolCore.labelFirst), never a hand order.
    package var rows: [Row] {
        let now = clock()
        let st = store.snapshot
        let sessions = st.liveSessions(now: now)
        return st.order.sorted(by: AgentPoolCore.labelFirst).compactMap { label in
            guard let acct = st.accounts[label] else { return nil }
            let state = Self.rowState(label: label, account: acct, current: st.current, now: now,
                                      rejected: rejected, unverified: unverified)
            return Row(label: label, state: state, stateText: Self.stateText(state, timeZone: timeZone),
                       usageText: Self.usageText(store.usageSample(label), reset: acct.reset, now: now, timeZone: timeZone),
                       sessions: sessions[label]?.count ?? 0, harness: acct.harness,
                       credits: report?.rows.last { $0.label == label }?.credits)
        }
    }

    package struct RowGroup: Equatable, Identifiable {
        /// nil: the pool lists one harness only, so no header (the look before #2010).
        package var title: String?
        package var rows: [Row]
        package var id: String { title ?? "" }
    }

    package nonisolated static let harnessTitles = [(ClaudeHarness.id, "Claude"), (AgentPoolCodexHarness.id, "Codex")]

    /// #2010: the rows grouped by harness, Claude first, each group under its harness's name; any other harness id
    /// under "Other". One group only: no header.
    package var rowGroups: [RowGroup] { Self.groups(rows) }

    package nonisolated static func groups(_ rows: [Row]) -> [RowGroup] {
        let known = Set(harnessTitles.map(\.0))
        let groups = (harnessTitles + [("", "Other")]).compactMap { id, title -> RowGroup? in
            let r = rows.filter { id.isEmpty ? !known.contains($0.harness) : $0.harness == id }
            return r.isEmpty ? nil : RowGroup(title: title, rows: r)
        }
        return groups.count > 1 ? groups : [RowGroup(title: nil, rows: rows)]
    }

    /// Precedence: a token out of routing, a rejected token, a hand hold, a limit, an unanswered check, current, ready.
    package nonisolated static func rowState(label: String, account: AgentPoolState.Account, current: String?, now: Double,
                                     rejected: Set<String>, unverified: Set<String>) -> RowState {
        if let since = account.refused { return account.harness == AgentPoolCodexHarness.id ? .signedOut(since: since) : .refused(since: since) }
        if rejected.contains(label) { return .rejected }
        if let h = account.held, Double(h) > now { return .held(until: h) }
        let live = account.cooldown.filter { Double($0.value) > now }
        if let until = live.values.min() {
            return .limited(until: until, claims: AgentPoolCore.displayOrder.filter { live[$0] != nil }
                + live.keys.filter { !AgentPoolCore.displayOrder.contains($0) }.sorted())
        }
        if unverified.contains(label) { return .unverified }
        return current == label ? .active : .ready
    }

    package nonisolated static let signedOutText = "Signed out: sign in again"

    package nonisolated static func stateText(_ s: RowState, timeZone: TimeZone) -> String {
        switch s {
        case .active: return "active"
        case .ready: return "ready"
        case .limited(let until, let claims):
            return "limited until \(timeText(until, timeZone: timeZone)) (\(claims.map { AgentPoolCore.display[$0] ?? $0 }.joined(separator: ", ")))"
        case .held(let until): return "held until \(timeText(until, timeZone: timeZone))"
        case .refused(let since): return "token rejected since \(timeText(since, timeZone: timeZone)), not routed"
        case .signedOut: return Self.signedOutText
        case .rejected: return "token rejected"
        case .unverified: return "not verified"
        }
    }

    package nonisolated static func timeText(_ epoch: Int, timeZone: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "EEE HH:mm"
        return f.string(from: Date(timeIntervalSince1970: Double(epoch)))
    }

    package nonisolated static func ageText(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86400 { return "\(s / 3600) h ago" }
        return "\(s / 86400) d ago"
    }

    /// "5h 42% (resets Tue 18:40) · week 10% · 3 min ago"; from proxy traffic or the last Refresh, whichever was last.
    /// A claim's reset shows only while it is ahead of now (the island's stale rule); none known: the bare cell.
    package nonisolated static func usageText(_ sample: AgentPoolUsageSample?, reset: [String: Int] = [:], now: Double,
                                      timeZone: TimeZone = .current) -> String {
        guard let sample else { return "no usage seen yet" }
        let known = AgentPoolCore.displayOrder.filter { sample.util[$0] != nil }
        let cells = (known + sample.util.keys.filter { !known.contains($0) }.sorted()).map { claim in
            "\(AgentPoolCore.display[claim] ?? claim) \(Int(((sample.util[claim] ?? 0) * 100).rounded()))%"
                + (reset[claim].flatMap { Double($0) > now ? " (resets \(timeText($0, timeZone: timeZone)))" : nil } ?? "")
        }
        return (cells + [ageText(now - sample.at)]).joined(separator: " · ")
    }

    /// B6: cooldowns on a claim no model reads would never take an account out.
    package var unreachableWarning: String? {
        let keys = AgentPoolCore.unreachableKeys(store.snapshot)
        guard !keys.isEmpty else { return nil }
        return "Cooldowns on limits no model reads never skip an account: \(keys.sorted().joined(separator: ", "))"
    }

    /// The pool headroom row of the last Refresh ("All" in the Python status).
    package var poolText: String? { report.flatMap { Self.poolText($0.pool, timeZone: timeZone) } }

    /// #1898: the words for pool cells, the pane's row and the Agent Island's limits popover alike.
    package nonisolated static func poolText(_ cells: [AgentPoolCore.PoolCell], timeZone: TimeZone) -> String? {
        guard !cells.isEmpty else { return nil }
        return cells.map { c in
            "\(AgentPoolCore.display[c.claim] ?? c.claim) \(Int((c.free * 100).rounded()))%"
                + (c.growsAt.map { " (more at \(timeText($0, timeZone: timeZone)))" } ?? "")
        }.joined(separator: " · ")
    }

    // MARK: Move-off threshold

    package var exhaustedThreshold: Double { Self.exhaustedValue(in: defaults) }

    /// The stepper's write: stored (bad values read as the default) and handed to the running service.
    package func setExhaustedThreshold(_ v: Double) {
        let ok = Self.exhaustedValue(v)
        objectWillChange.send()
        defaults.set(ok, forKey: Self.exhaustedKey)
        service.config.exhaustedThreshold = ok
    }

    // MARK: Agent Sessions toggle

    package var routeAgentSessions: Bool {
        get { Self.routeValue(in: defaults) }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Self.routeKey)
        }
    }

    /// What the toggle shows (QA #739 F1): off while the pool has no Claude account (#2009), the stored choice
    /// otherwise. Turning it on is refused while disabled, so a stored true survives an empty pool.
    package var routeToggleShown: Bool { store.hasClaudeAccounts && routeAgentSessions }

    /// The toggle's write (O2, QA #751 INFO-3): off is always stored; on only while `routeDisabledReason` is nil.
    package func setRouteAgentSessions(_ on: Bool) {
        // A refused on still republishes, so the switch redraws from the stored false.
        guard !on || routeDisabledReason == nil else { objectWillChange.send(); return }
        routeAgentSessions = on
    }

    /// #2009: the Codex toggle (shown only while the pool lists a Codex account, which P5 adds).
    package var routeCodexSessions: Bool {
        get { Self.codexRouteValue(in: defaults) }
        set {
            objectWillChange.send()
            defaults.set(newValue, forKey: Self.codexRouteKey)
        }
    }

    package var hasCodexAccounts: Bool { store.hasCodexAccounts }

    /// #2009: routed Codex sessions and no /codex request 10 minutes after the first of them (AgentPool.CodexReach).
    package var codexNotReaching: Bool { service.config.codexReach.silent }

    /// #1890: the session's inherited ANTHROPIC_BASE_URL as AgentPoolRuntime reads it (never waits here); none by default.
    package var inheritedBaseURL: @Sendable (_ wait: Bool) -> String? = { _ in nil }

    /// #1890: the foreign ANTHROPIC_BASE_URL new sessions would keep (so they are not routed); nil when there is none or
    /// it is this pool's own. Read on main at each redraw: a lock read, the login shell never runs here.
    /// #1892: Prosper's own ANTHROPIC_BASE_URL, checked too (the spawn env's source); none by default.
    package var ownBaseURL: @Sendable () -> String? = { nil }

    package var foreignBaseURL: String? {
        let base = AgentPool.baseURL(port: port)
        return AgentPool.foreignBaseURL(inheritedBaseURL(false), base: base) ?? AgentPool.foreignBaseURL(ownBaseURL(), base: base)
    }

    package var routeDisabledReason: String? {
        if !store.hasClaudeAccounts { return "Add an account first." }  // #2009: a Claude one (a Codex-only pool: none)
        if !proxyRunning { return "The proxy is not running." }
        return nil
    }

    // MARK: Terminal use

    package var terminalCommand: String { "ANTHROPIC_BASE_URL=\(AgentPool.baseURL(port: port)) claude" }

    package var launcherText: String {
        launcherPath.map { "Or run \($0), which checks the proxy first." }
            ?? "Or run bin/ccpool-launch from the extension folder, which checks the proxy first."
    }

    // MARK: Actions: accounts

    package enum AddResult: Equatable, Sendable { case added(verified: Bool), rejected, failed(String) }

    /// Commit: the token buffer is cleared before any work starts.
    @discardableResult
    package func addAccount() -> Task<Void, Never> {
        let label = labelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = tokenDraft
        tokenDraft = ""
        notice = nil
        busy = true
        let store = store, secrets = secrets, base = probeBase
        return Task.detached { [weak self] in
            let result = await Self.add(label: label, token: token, store: store, secrets: secrets, base: base)
            await self?.finishAdd(label, result)
        }
    }

    /// Validate by one probe (spec 3.4): 401/403 stores nothing; a probe that cannot answer stores
    /// the token "not verified". Error text names the label at most.
    package nonisolated static func add(label: String, token: String, store: AgentPoolStore, secrets: AgentPoolSecrets,
                                base: URL) async -> AddResult {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = AgentPoolStore.labelProblem(label) { return .failed(problem.description) }
        guard !token.isEmpty else { return .failed(AgentPoolStoreError.emptyToken.description) }
        guard !store.unreadable else { return .failed(AgentPoolStoreError.stateUnreadable.description) }
        guard store.read({ $0.accounts[label] == nil }) else { return .failed(AgentPoolStoreError.duplicateLabel.description) }
        let probe = await AgentPoolUsage.probe(token: token, base: base)
        if let s = probe?.status, s == 401 || s == 403 { return .rejected }
        let id: String
        do {
            id = try store.addAccount(label: label, token: token, secrets: secrets)
        } catch let e as AgentPoolStoreError {
            return .failed(e.description)
        } catch let e as AgentPoolSecretsError {
            return .failed("Agent Account Pool: \(e.description)")
        } catch {
            return .failed("Agent Account Pool: the account could not be stored")
        }
        // #1219 (R1205-1): by the new account's id: a rename right after the add keeps the sample on it.
        if let p = probe {
            // #1907: the probe's reply carries the reset headers a relayed reply does: recorded the same way, by id.
            let now = store.now
            store.mutate { st in if let owner = st.label(ofID: id) { st.recordResets(owner, limits: p.limits, now: now) } }
            store.recordUsage(id: id, limits: p.limits)
        }
        // A 3xx is never followed (QA #734 INFO-10) and says nothing about the token.
        return .added(verified: probe.map { $0.status < 300 || (400..<500).contains($0.status) } ?? false)
    }

    private func finishAdd(_ label: String, _ result: AddResult) {
        busy = false
        switch result {
        case .added(let verified):
            labelDraft = ""
            if verified { unverified.remove(label) } else { unverified.insert(label) }
            rejected.remove(label)
            notice = verified ? "Added \(label)." : "Added \(label), not verified: the check could not reach Anthropic."
            reconcileProxy()   // the first account starts the proxy
        case .rejected:
            notice = "Token rejected: \(label) was not added."
        case .failed(let why):
            notice = why
        }
    }

    // MARK: Actions: Codex accounts (#2008)

    @Published package var codexLabelDraft = ""
    /// The running device login's output, shown (CodexLogin.Lines); empty when none ran.
    @Published package private(set) var codexLines: [String] = []
    @Published package private(set) var codexLoginRunning = false
    /// R1: the import's warning is up; nothing is picked or read until its Continue.
    @Published package private(set) var codexImportWarning = false
    /// The folder of the last good import: its auth.json may be deleted, on that one click only.
    @Published package private(set) var codexImportedFolder: URL?
    /// Seams: the login child, the Codex command's words, the import's folder picker.
    package var codexRunner: CodexLogin.Runner = CodexLogin.processRunner
    package var codexCommand: @MainActor () -> [String] = {
        // New session's Codex command, as AgentNewSession reads it; #2652: from the host's store (EngineSettings).
        let c = EngineSettings.current.agentIslandCodexCommand
        // shortcut: split on spaces, no shell quoting; a wrapper path with spaces needs quoting support then.
        return (c.isEmpty ? "codex" : c).split(separator: " ").map(String.init)
    }
    package var pickCodexFolder: @MainActor (_ done: @escaping @MainActor (URL?) -> Void) -> Void = {
        AgentPoolPaneModel.folderPicker("Choose a CODEX_HOME folder (the one holding auth.json)", $0)
    }
    /// #2644: the host's folder chooser (Prosper: FolderPicker.choose, set by AgentPoolRuntime.installProsper()); the
    /// default chooses nothing (`done(nil)`), so the pool shows no UI of its own.
    package static var folderPicker: @MainActor (_ message: String, _ done: @escaping @MainActor (URL?) -> Void) -> Void = { _, done in done(nil) }
    /// Set by the warning's Continue and used up by the one import it allows (R1: nothing is read before the warning).
    private var codexImportAccepted = false
    private var codexHandle: CodexLogin.Handle?

    /// The label an empty field takes: the next free "codex-N".
    package var codexDefaultLabel: String { CodexLogin.defaultLabel(taken: Set(store.snapshot.accounts.keys)) }

    private func codexLabel() -> String {
        let typed = codexLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? codexDefaultLabel : typed
    }

    /// "Add Codex account…": Codex's device login in a scratch CODEX_HOME under the pool's own folder.
    @discardableResult
    package func addCodexAccount() -> Task<Void, Never>? {
        guard !busy else { return nil }
        let label = codexLabel()
        let command = codexCommand()
        let handle = CodexLogin.Handle()
        codexHandle = handle
        notice = nil
        codexLines = []
        codexImportedFolder = nil
        busy = true
        codexLoginRunning = true
        let store = store, secrets = secrets, logger = logger, runner = codexRunner
        let root = store.directory.appendingPathComponent("codex-login", isDirectory: true)
        let output = Self.codexOutput(self, handle: handle)
        return Task.detached { [weak self] in
            let outcome = await CodexLogin.signIn(label: label, command: command, scratchRoot: root, store: store,
                                                  secrets: secrets, logger: logger, runner: runner, handle: handle,
                                                  output: output)
            await self?.finishCodex(outcome, handle: handle)
        }
    }

    /// The login's text, split and cleaned off main (CodexLogin.Lines); the main actor only stores the lines. Formed in a
    /// nonisolated static, so the closure the pipe calls off main is never @MainActor (errata C7).
    package nonisolated static func codexOutput(_ model: AgentPoolPaneModel, handle: CodexLogin.Handle) -> @Sendable (String) -> Void {
        let lines = CodexLogin.Lines()
        return { [weak model] chunk in
            guard let model else { return }
            let shown = lines.feed(chunk)
            Task { @MainActor in if model.codexHandle === handle { model.codexLines = shown } }
        }
    }

    /// Cancel: the login child gets SIGTERM by its own pid; the scratch folder goes when it has exited.
    package func cancelCodexLogin() { codexHandle?.cancel() }

    /// "Import from a CODEX_HOME folder…", step one: the R1 warning only.
    package func requestCodexImport() {
        guard !busy else { return }
        notice = nil
        codexImportAccepted = false
        codexImportedFolder = nil
        codexImportWarning = true
    }

    package func dismissCodexImport() { codexImportWarning = false }

    /// Step two, the warning's Continue: pick the folder; the picker hands it to importCodex.
    package func continueCodexImport() {
        guard codexImportWarning, !busy else { return }
        codexImportWarning = false
        codexImportAccepted = true
        pickCodexFolder { [weak self] url in
            guard let self, let url else { self?.codexImportAccepted = false; return }
            self.importCodex(from: url)
        }
    }

    /// Imports `folder`'s auth.json off main, once per accepted warning.
    @discardableResult
    package func importCodex(from folder: URL) -> Task<Void, Never>? {
        guard codexImportAccepted, !busy else { return nil }
        codexImportAccepted = false
        let label = codexLabel()
        let handle = CodexLogin.Handle()
        codexHandle = handle
        busy = true
        let store = store, secrets = secrets, logger = logger
        return Task.detached { [weak self] in
            let outcome = CodexLogin.importFolder(folder, label: label, store: store, secrets: secrets, logger: logger)
            await self?.finishCodex(outcome, handle: handle, imported: folder)
        }
    }

    /// The offer after a good import: removes that folder's auth.json, nothing else.
    package func deleteImportedAuth() {
        guard let folder = codexImportedFolder else { return }
        codexImportedFolder = nil
        notice = CodexLogin.deleteAuth(in: folder) ? "Deleted auth.json in \(AgentPoolStore.shown(folder.path))."
            : "Could not delete auth.json in \(AgentPoolStore.shown(folder.path))."
    }

    package func keepImportedAuth() { codexImportedFolder = nil }

    private func finishCodex(_ outcome: CodexLogin.Outcome, handle: CodexLogin.Handle, imported: URL? = nil) {
        guard codexHandle === handle else { return }
        codexHandle = nil
        busy = false
        codexLoginRunning = false
        switch outcome {
        case .added(let label):
            codexLines = []   // #2164: the card goes back to its plain form
            codexLabelDraft = ""
            codexImportedFolder = imported
            notice = "Added \(label)."
            reconcileProxy()   // the first account starts the proxy
        case .failed(let why):
            notice = why
        case .cancelled:
            notice = "Codex login cancelled; nothing added."
            codexLines = []
        }
    }

    package func select(_ label: String?) {
        selected = selected == label ? nil : label
        renameDraft = selected ?? ""
        confirmingRemove = nil
    }

    /// The first step of Remove: asks, removes nothing.
    package func requestRemove(_ label: String) { confirmingRemove = label }

    package func cancelRemove() { confirmingRemove = nil }

    /// The confirm row's Remove: the Keychain item, the state entry and the upstream session go.
    @discardableResult
    package func confirmRemove() -> Task<Void, Never>? {
        // QA #739 INFO-10: one account change at a time; the confirm stays open until it is free.
        guard let label = confirmingRemove, !busy else { return nil }
        confirmingRemove = nil
        busy = true
        let service = service
        return Task.detached { [weak self] in
            let (failure, itemDeleted) = Self.remove(label, service: service)
            await self?.finishRemove(label, failure, itemDeleted: itemDeleted)
        }
    }

    /// `itemDeleted` false: the account is gone but its Keychain item stayed (P2a review carry 1).
    package nonisolated static func remove(_ label: String, service: AgentPoolService) -> (failure: String?, itemDeleted: Bool) {
        do { return (nil, try service.removeAccount(label: label)) } catch let e as AgentPoolStoreError {
            return (e.description, true)
        } catch let e as AgentPoolSecretsError {
            return ("Agent Account Pool: \(e.description)", true)
        } catch {
            return ("Agent Account Pool: \(label) could not be removed", true)
        }
    }

    private func finishRemove(_ label: String, _ failure: String?, itemDeleted: Bool) {
        busy = false
        if failure == nil {
            if selected == label { selected = nil }
            rejected.remove(label)
            unverified.remove(label)
            reconcileProxy()   // the last account stops the proxy
        }
        notice = failure ?? (itemDeleted ? "Removed \(label)."
            : "Removed \(label), but its Keychain item could not be deleted; it stays in the Keychain, listed nowhere.")
    }

    package func rename(_ label: String, to newLabel: String) {
        do {
            try store.renameAccount(label, to: newLabel, secrets: secrets)
            let to = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if rejected.remove(label) != nil { rejected.insert(to) }
            if unverified.remove(label) != nil { unverified.insert(to) }
            if selected == label { selected = to }
            notice = nil
        } catch {
            notice = "\(error)"
        }
        objectWillChange.send()
    }

    package func hold(_ label: String, hours: Double) {
        guard hours > 0, hours.isFinite else { notice = "Hold for a number of hours above zero."; return }
        let now = clock()
        store.mutate { $0.hold(label, hours: hours, now: now) }
        notice = nil
        objectWillChange.send()
    }

    package func holdCustom(_ label: String) {
        hold(label, hours: Double(customHours.trimmingCharacters(in: .whitespaces)) ?? 0)
    }

    /// Release = the Python `clear <label>`: every cooldown of that account, hold included.
    package func release(_ label: String) {
        store.mutate { $0.clear(label) }
        objectWillChange.send()
    }

    // MARK: Actions: usage and proxy

    /// B21: one tiny request per account, straight to Anthropic (never through the proxy).
    /// QA #751 INFO-1: a Refresh reads each token by id before its probe, so one in flight across a
    /// Replace would put the old token's verdict (and benches) on the new one. The two never overlap:
    /// Refresh waits while an import runs, and an import waits while a Refresh runs.
    @discardableResult
    package func refreshUsage() -> Task<Void, Never>? {
        guard !importRunning else { return nil }
        refreshing = true
        checkVault()
        let store = store, secrets = secrets, base = probeBase, logger = logger
        // #2010: each harness against its own base; Codex reads wham/usage through the service's token keeper.
        var codex = AgentPoolCodexHarness()
        codex.keeper = service.codexKeeper
        let runs: [(harness: any PoolHarness, base: URL)] = [(ClaudeHarness(), base), (codex, service.config.codexUpstream)]
        return Task.detached { [weak self] in
            let report = await AgentPoolUsage.refresh(store: store, secrets: secrets, runs: runs, logger: logger)
            await self?.finishRefresh(report)
        }
    }

    private func finishRefresh(_ r: AgentPoolUsage.Report) {
        refreshing = false
        report = r
        for row in r.rows {
            if let s = row.status, s == 401 || s == 403 {
                rejected.insert(row.label)
            } else if row.limits == nil {
                // Unknown is never healthy.
                rejected.remove(row.label)
                unverified.insert(row.label)
            } else {
                rejected.remove(row.label)
                unverified.remove(row.label)
            }
        }
    }

    /// "Restart proxy" off the main actor: the listener and in-flight relays are kept (#1672). With a
    /// life cycle it restarts only while the proxy should run (and stops it otherwise).
    @discardableResult
    package func restartProxy() -> Task<Void, Never> { proxyTask(restart: true) }

    /// "Start proxy". With a life cycle: start if the extension is live and the pool lists an account.
    @discardableResult
    package func startProxy() -> Task<Void, Never> { proxyTask(restart: false) }

    /// P2b-1: re-evaluate the life cycle after an event (the extension turned on or off, an account
    /// added or removed, an import). nil without a life cycle.
    @discardableResult
    package func reconcileProxy() -> Task<Void, Never>? {
        lifecycle == nil ? nil : proxyTask(restart: false)
    }

    /// start() blocks on the port probe and the bind (P1 review INFO d): never on main. The work
    /// runs in a detached task and, with a life cycle, on its serial queue.
    private func proxyTask(restart: Bool) -> Task<Void, Never> {
        proxyJobs += 1
        stuckPid = nil
        let service = service, lifecycle = lifecycle
        return Task.detached { [weak self] in
            if let lifecycle {
                await lifecycle.settle(restart: restart)
            } else if restart {
                service.restart()
            } else {
                service.start(bindRetry: AgentPoolService.timeWaitRetry)
            }
            await self?.finishProxy()
        }
    }

    private func finishProxy() { proxyJobs -= 1 }

    /// #1660 "Stop ccpool and start": the service re-probes, signals `pid` only if it still holds the
    /// port, waits for the port off main, then starts. With a life cycle, on its serial queue. `pid` nil
    /// (#1665, prosper://ccpool/takeover): whichever ccpool the service finds on the port.
    @discardableResult
    package func takeOverProxy(pid: Int?) -> Task<Void, Never> {
        proxyJobs += 1
        stuckPid = nil
        let service = service, lifecycle = lifecycle
        return Task.detached { [weak self] in
            let result: AgentPoolService.TakeOver
            if let lifecycle { result = await lifecycle.takeOver(pid: pid) } else { result = service.takeOver(pid: pid) }
            await self?.finishTakeOver(result)
        }
    }

    private func finishTakeOver(_ result: AgentPoolService.TakeOver) {
        switch result {
        case .didNotStop(let pid), .refused(let pid): stuckPid = pid
        case .started: break
        }
        finishProxy()
    }

    // MARK: Actions: import (spec 3.7)

    /// Shown only while there is an old vault, or an import in progress.
    package var importVisible: Bool { importPhase != .idle || vaultExists }

    /// One stat of the vault path: on appearance, on Refresh, after the Trash and on Done.
    package func checkVault() {
        let exists = FileManager.default.fileExists(atPath: vaultURL.path)
        if exists != vaultExists { vaultExists = exists }
    }

    /// An import is writing the pool (Refresh waits for it, INFO-1).
    package var importRunning: Bool {
        if case .review = importPhase { return busy }
        return false
    }

    package var canRunImport: Bool {
        guard case .review(let plan) = importPhase, !busy, !refreshing else { return false }
        return plan.conflicts.allSatisfy { importChoices[$0] != nil }
    }

    @discardableResult
    package func beginImport() -> Task<Void, Never> {
        busy = true
        notice = nil
        let vault = vaultURL, store = store
        return Task.detached { [weak self] in
            let result = Result { try AgentPoolVaultImport.inspect(vault: vault, store: store) }
                .mapError { ($0 as? AgentPoolVaultImport.ReadError) ?? .unreadable }
            await self?.finishInspect(result)
        }
    }

    private func finishInspect(_ r: Result<AgentPoolVaultImport.Plan, AgentPoolVaultImport.ReadError>) {
        busy = false
        switch r {
        case .success(let plan) where plan.labels.isEmpty: notice = "The old vault lists no accounts."
        case .success(let plan):
            importChoices = [:]
            importPhase = .review(plan)
        case .failure(let e): notice = e.description
        }
    }

    @discardableResult
    package func runImport() -> Task<Void, Never>? {
        guard canRunImport else { return nil }
        busy = true
        let vault = vaultURL, store = store, secrets = secrets, service = service, choices = importChoices, now = clock()
        return Task.detached { [weak self] in
            let result = Result { try AgentPoolVaultImport.run(vault: vault, store: store, secrets: secrets, choices: choices, now: now) }
                .mapError { ($0 as? AgentPoolVaultImport.ReadError) ?? .unreadable }
            if case .success(let o) = result { o.retiredIDs.forEach { service.upstream.drop(accountID: $0) } }
            await self?.finishRun(result)
        }
    }

    private func finishRun(_ r: Result<AgentPoolVaultImport.Outcome, AgentPoolVaultImport.ReadError>) {
        busy = false
        switch r {
        case .success(let o):
            // QA #739 F2: a replaced token is not the old one: its verdict goes (its usage went in run).
            for label in o.imported + o.replaced {
                rejected.remove(label)
                unverified.remove(label)
            }
            importPhase = .imported(o)
            reconcileProxy()   // an import into an empty pool starts the proxy
        case .failure(let e):
            importPhase = .idle
            notice = e.description
        }
    }

    /// Why "Move the old vault to the Trash" is not offered after this import, or nil when it is.
    /// B1: a link is never trashed (that would leave the plaintext it points to); the pane names
    /// the target. B2: an import with failures, or a kept label holding another token, keeps it.
    package var trashBlockedReason: String? {
        guard case .imported(let o) = importPhase else { return nil }
        // QA #751 INFO-6 (c): a link with accounts left behind says both.
        let reasons = [o.allHeld ? nil : "Not every account in the old vault is in the pool, so it stays where it is.",
                       o.vaultLink.map(Self.linkReason)].compactMap { $0 }
        return reasons.isEmpty ? nil : reasons.joined(separator: " ")
    }

    /// B1: why a vault that is a link stays. The target is an outside string: shown only after
    /// AgentPoolStore.shown drops invisible characters and caps its length (review INFO 2).
    package nonisolated static func linkReason(_ target: String) -> String {
        "The old vault is a link to \(AgentPoolStore.shown(target)). Prosper moves nothing: delete that file yourself once you no longer need it."
    }

    /// The last step: "Move the old vault to the Trash" (the default) or "Keep it". The Trash runs
    /// off main (QA #739 INFO-8); nil when nothing is left to wait for.
    @discardableResult
    package func finishImport(trash moveToTrash: Bool) -> Task<Void, Never>? {
        guard case .imported = importPhase, !busy else { return nil }
        if moveToTrash, let why = trashBlockedReason {
            importPhase = .finished(why)
            return nil
        }
        guard moveToTrash else {
            importPhase = .finished("Kept the old vault. The Homebrew ccpool keeps using it; it and Prosper never share state.")
            return nil
        }
        busy = true
        let vault = vaultURL, trash = trash, store = store, secrets = secrets
        return Task.detached { [weak self] in
            let text = Self.trashVault(vault, store: store, secrets: secrets, trash: trash)
            await self?.finishTrash(text)
        }
    }

    package nonisolated static let trashChangedReason = "The old vault changed after the import, so Prosper moved nothing; it stays where it is."

    /// Review INFO 1 + QA #751 INFO-6: decided again at the click, since the vault may have changed
    /// since the import read it. Only a regular file (not a link) with one name (a hard link would
    /// keep the plaintext under the other) whose every account the pool holds goes to the Trash.
    /// Blocking file I/O and Keychain reads: off main.
    package nonisolated static func trashVault(_ vault: URL, store: AgentPoolStore, secrets: AgentPoolSecrets,
                                       trash: AgentPoolVaultImport.Trash) -> String {
        var st = stat()
        guard lstat(vault.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              AgentPoolVaultImport.allHeld(vault: vault, store: store, secrets: secrets) else { return trashChangedReason }
        do {
            try trash(vault)
            return "Moved the old vault to the Trash."
        } catch {
            return "The old vault could not be moved to the Trash; it is still in place."
        }
    }

    private func finishTrash(_ text: String) {
        busy = false
        importPhase = .finished(text)
        checkVault()
    }

    package func dismissImport() {
        importPhase = .idle
        checkVault()
    }

    /// Lines summarising an import, labels only.
    package nonisolated static func summary(_ o: AgentPoolVaultImport.Outcome) -> [String] {
        var lines: [String] = []
        if !o.imported.isEmpty { lines.append("Imported: \(o.imported.joined(separator: ", "))") }
        if !o.replaced.isEmpty { lines.append("Replaced: \(o.replaced.joined(separator: ", "))") }
        if !o.skipped.isEmpty { lines.append("Skipped: \(o.skipped.joined(separator: ", "))") }
        if !o.undecided.isEmpty { lines.append("Already in the pool, left alone: \(o.undecided.joined(separator: ", "))") }
        lines += o.failures.map { "Not imported, \($0)" }
        lines += o.notes
        return lines
    }
}
