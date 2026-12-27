import Foundation
import ProsperAgentPool
import ProsperControl
import ProsperDCH
import ProsperEngineKernel
import ProsperLedger

/// #2691 (docs/prosper-as-library.md section 2.2 and section 3 step 5, phase 5d): what a host can ask the engine to
/// start. Every component of 2.1 has a case; only the ones the umbrella links today are available (`isAvailable`).
/// #2704: public (its cases); `dependencies` and `isAvailable` stay `package`.
public enum EngineComponent: String, CaseIterable, Sendable {
    case dch, terminal, shortcuts, agentPool, launcher, clipboard, snippets, ledger, control, extensions, stats

    /// The components this one needs started beside it (2.1's graph): AgentPool adds its routing env to DCH's new
    /// sessions, Snippets shares Shortcuts' event tap. Terminal attaches through the kernel's SessionBackend port, so it
    /// needs none at run time.
    package var dependencies: [EngineComponent] {
        switch self {
        case .agentPool: return [.dch]
        case .snippets: return [.shortcuts]
        default: return []
        }
    }

    /// In this engine today: its target is linked by the umbrella (Package.swift). The rest are still ProsperApp code.
    /// #2701: ProsperClipboard is linked, but `.clipboard` stays unavailable: outside XCTest its store seals under the
    /// device secret file's key, which only the app's DatabaseKey reads (ClipboardSeams.install() sets it at launch).
    /// #2702: ProsperSnippets is linked, but `.snippets` stays unavailable: its switches, the tap's after-callback queue
    /// and the fill-in panel come from the app (SnippetsSeams.install()); unset, the expander never expands.
    /// #2714: `.agentPool` too; it starts only with the host's PoolConfig (Engine(host:components:pool:)).
    package var isAvailable: Bool {
        switch self {
        case .dch, .terminal, .shortcuts, .ledger, .agentPool: return true
        default: return false
        }
    }
}

/// #2691 (2.2): why start() refused. Nothing is started when it throws. The grant and per-component cases of 2.2
/// (`notGranted`, `notStarted`) come with the grant checker and `start(_:)` (2.6).
public enum EngineError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A listed component needs another that was not listed.
    case missingDependency(EngineComponent, needs: EngineComponent)
    /// A listed component this engine cannot start (not in it yet, or the host gave it no tool).
    case unavailable(EngineComponent, reason: String)
    /// #2704 (QA q1761 n2): another engine a host built (`.library`) is running in this process. The DCH seams are
    /// process-wide, so one such engine at a time: stop the running one first. Prosper.app's own engine (`.host`) never
    /// counts and never fails this way.
    case anotherEngineRunning

    public var description: String {
        switch self {
        case .missingDependency(let c, let needs): return "\(c.rawValue) needs \(needs.rawValue), which was not listed"
        case .unavailable(let c, let reason): return "\(c.rawValue) is unavailable: \(reason)"
        case .anotherEngineRunning: return "another engine is running in this process; stop it first"
        }
    }
}

/// #2691: who sets ProsperDCH's process-wide seams (the poller's dirs, list, follow parse and feed prune, the remote
/// transport check, the spawn naming). `.library`: start() installs the library defaults (EngineDCHDefaults) and
/// stop() puts back what it found. `.host`: the host set them itself (Prosper.app: ProsperDCHWiring.install()), and the
/// engine leaves them alone.
package enum EngineDCHSeams: Sendable {
    case library, host
}

/// #2691: the DCH seam defaults for a host without Prosper.app. ProsperDCH's own defaults are inert (no dir, no rows,
/// no follow parse, no prune, no transport, no naming); the app's real ones are ProsperApp code. What the library can
/// give from ProsperDCH alone it installs; the rest the host must set before start():
/// - `AgentIslandPoller.liveDirs`: installed, dch's default socket dir (DchCommand.defaultSocketDir: DCH_SOCKET_DIR, else
///   dch's own default). Prosper.app lists the "Show sessions" pick instead (AgentIsland.liveSocketDirs).
/// - `AgentIslandPoller.pruneFeeds`: installed, nothing to prune (the extension feeds are ProsperApp's).
/// - `AgentIslandPoller.listSessions` and `parseFollowLine`: #2708: installed, the library mapping (DchListMapping:
///   dch's rows, the plain fields only). Prosper.app's (AgentIsland.listed, AgentIsland.followed) adds the model and
///   effort, transcript, count and feed readers, which stay ProsperApp's.
/// - `DchCommand.dchPathOverride`: #2708: installed, the host's dch (`host.tools.dch`), so the poller's list, its follow
///   children and their binary check all run the host's binary. One process-wide value, not a narrower seam: those
///   three sites read `DchCommand.dchPath` and must agree, and only one `.library` engine runs in a process.
/// - `DchCommand.transportCheck`: HOST-SET. The route and Tailscale reads are ProsperApp's. Unset: no remote transport,
///   so no remote sessions.
/// - `DchBackend.naming`: HOST-SET. AgentIsland.naming (a Claude program gets `--name NAME`) is ProsperApp's. Unset: a
///   spawn's argv is left as it is.
package enum EngineDCHDefaults {
    /// The seams install() replaces, as they were. The two host-set seams are never written by the engine.
    package struct Saved: Sendable {
        let liveDirs: @Sendable () -> [String]
        let pruneFeeds: @Sendable ([String]) -> Void
        let listSessions: @Sendable ([String], [AgentSession]) -> [AgentSession]
        let parseFollowLine: @Sendable (Data, String, [AgentSession]) -> [AgentSession]?
        let dchPathOverride: String?
    }

    /// Installs the library defaults, with `dchPath` (the host's dch) as the binary every dch call runs; returns what
    /// the seams held before.
    package static func install(dchPath: String) -> Saved {
        let saved = Saved(liveDirs: AgentIslandPoller.liveDirs, pruneFeeds: AgentIslandPoller.pruneFeeds,
                          listSessions: AgentIslandPoller.listSessions, parseFollowLine: AgentIslandPoller.parseFollowLine,
                          dchPathOverride: DchCommand.dchPathOverride)
        AgentIslandPoller.liveDirs = { [DchCommand.defaultSocketDir] }
        AgentIslandPoller.pruneFeeds = { _ in }
        AgentIslandPoller.listSessions = { dirs, previous in DchListMapping.listed(dirs: dirs, keeping: previous) }
        AgentIslandPoller.parseFollowLine = { line, dir, _ in DchListMapping.followed(line, dir: dir) }
        DchCommand.dchPathOverride = dchPath
        return saved
    }

    /// Puts the seams back as `saved` holds them.
    package static func restore(_ saved: Saved) {
        AgentIslandPoller.liveDirs = saved.liveDirs
        AgentIslandPoller.pruneFeeds = saved.pruneFeeds
        AgentIslandPoller.listSessions = saved.listSessions
        AgentIslandPoller.parseFollowLine = saved.parseFollowLine
        DchCommand.dchPathOverride = saved.dchPathOverride
    }

    /// #2704 (QA q1761 n2): the one `.library` engine running in this process, nil when none. Two such engines stopped
    /// out of order would each put back what it found, the second one the first one's library values, so a second one
    /// is refused at start() instead.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var running: ObjectIdentifier?   // under `lock` only

    /// Takes the process's one `.library` slot for `engine` (again, when it holds it already: a second start() of an
    /// engine with nothing listed); false when another engine holds it.
    package static func claim(_ engine: ObjectIdentifier) -> Bool {
        lock.withLock {
            guard running == nil || running == engine else { return false }
            running = engine
            return true
        }
    }

    /// Frees the slot when `engine` holds it (an engine that never claimed frees nothing).
    package static func release(_ engine: ObjectIdentifier) {
        lock.withLock {
            if running == engine { running = nil }
        }
    }
}

/// #2691 (2.2): the engine a host builds with its context and the components it wants. start() checks the list and
/// starts only those; a component that is linked but not listed builds nothing. Minimal on purpose: no per-component
/// start or stop, no component states and no pause yet (2.6 adds them).
/// #2704 (step 9b): public: init(host:components:), start(), stop(), role and sessionFeed. The rest stays `package`.
/// #2707 (step 9b2): sessionActions and promptReader too. #2709 (step 9b3): xrayReader and transcriptReader.
/// #2714 (step 9d2): agentPool, and init(host:components:pool:).
/// #2742 (step 14 phase 2b): ledger.
public actor Engine {
    package nonisolated let host: EngineHost
    /// The components the host listed, in its order, each once.
    package nonisolated let components: [EngineComponent]
    private let dchSeams: EngineDCHSeams
    private let gate: EngineOwnerGate
    /// #2704: the poller the DCH feed runs (a test's lists no real socket dir).
    private let makePoller: @Sendable () -> AgentIslandPoller

    /// The components start() started; empty before it and after stop().
    package private(set) var started: Set<EngineComponent> = []
    /// The dch session backend (the SessionBackend port over the host's dch), nil when DCH was not started.
    package private(set) var dch: DchBackend?
    /// #2736: the feed the DCH commands read (Control/DCHControl.swift), published and closed with sessionFeed.
    package nonisolated let controlState = EngineControlState()
    /// #2751 (plan #2745 phase 6a): the components running now, for a caller off the actor (the extension host's Mac
    /// layer answers its DCH and launcher rows only while their component runs). A snapshot written at the end of
    /// start() and stop() (the controlState pattern): a call racing stop() may see a component once more.
    package nonisolated var running: Set<EngineComponent> { runningState.value }
    /// #2751: the snapshot `running` reads, under its own lock.
    package nonisolated let runningState = EngineRunningState()
    /// #2704: DCH's typed accessor for a host (docs 2.2 `engine.dch`): the live session list, nil when DCH was not
    /// started (and after stop()).
    public private(set) var sessionFeed: SessionFeed?
    /// #2707 (docs 2.2): DCH's session actions (start, stop, attach) over the host's dch, nil when DCH was not started
    /// (and after stop()). A new session starts in the socket dir the feed lists (DchCommand.defaultSocketDir).
    /// #2714: with the pool's routing as its env contributor when the engine started `.agentPool`.
    public var sessionActions: SessionActions? {
        dch.map { SessionActions(backend: $0, dir: DchCommand.defaultSocketDir, contributors: agentPool.map { [$0.routing] } ?? []) }
    }
    /// #2714 (docs 2.2): the account pool, started, nil when `.agentPool` was not started (and after stop()).
    public private(set) var agentPool: Pool?
    /// #2714: the host's pool config, nil when it gave none (`.agentPool` then refuses to start).
    private let poolConfig: PoolConfig?
    /// #2714: builds the pool on main (a test's builds one on a temp folder, memory secrets and an ephemeral port).
    private let makePool: @MainActor @Sendable (PoolConfig, EngineHost) -> Pool
    /// #2707 (docs 2.2): DCH's prompt reader over the host's dch, nil when DCH was not started (and after stop()).
    public var promptReader: PromptReader? { dch.map { PromptReader(backend: $0) } }
    /// #2709 (docs 2.2): DCH's X-ray reader (refs, search) over the host's dch, nil when DCH was not started.
    public var xrayReader: XrayReader? { dch.map { XrayReader(backend: $0) } }
    /// #2709 (docs 2.2): a session's pull requests (labels and URLs) over the host's dch, nil when DCH was not started.
    public var transcriptReader: TranscriptReader? { dch.map { TranscriptReader(backend: $0) } }
    /// #2742 (docs 2.2, 2.6): the Ledger component's reader and change stream (on the live watcher), nil when `.ledger`
    /// was not started (and after stop(), which ends its change streams). The host passes its ledger path to each call.
    public private(set) var ledger: Ledger?
    /// The seams start() replaced (`.library` only), put back by stop().
    private var savedSeams: EngineDCHDefaults.Saved?
    /// #2704: bumped by every stop(), so a start() whose feed was still starting on main when stop() ran knows it.
    private var stops = 0
    /// #2710: the feed start() is starting on main, until start() is back from main; stop() cancels it.
    private var feedStart: FeedStart?
    /// #2710: the stop() still stopping the feed, putting the seams back and freeing the slot; a start() or another
    /// stop() waits for it, so neither runs while the seams are half put back.
    private var stopping: Task<Void, Never>?
    /// #2714 (QA q1794 r1): the pool start() is starting (set before its `await pool.start()`, cleared when start()
    /// publishes it). stop() takes it like agentPool and quits it, so the next start() waits that quit out (`stopping`)
    /// and never builds a second pool on the same config while this one still settles.
    private var poolStarting: Pool?

    /// #2704: how often the feed's poller ticks (the island's period).
    package static let pollEvery: TimeInterval = 1

    /// #2704: a host's engine. It always sets the DCH seams itself (`.library`), and only one such engine runs in a
    /// process at a time (EngineError.anotherEngineRunning).
    /// #2714: `pool` is the host's own pool (its folder, port and Keychain service, OQ-251), needed by `.agentPool`.
    public init(host: EngineHost, components: [EngineComponent], pool: PoolConfig? = nil) {
        self.init(host: host, components: components, dchSeams: .library, pool: pool)
    }

    /// `gate` carries the owner lock's role (EngineOwnerLock sets it); the host starts its lock as today.
    /// #2704: `dchSeams` has no default (a host's init is the public one, always `.library`).
    package init(host: EngineHost, components: [EngineComponent], dchSeams: EngineDCHSeams,
                 gate: EngineOwnerGate = .shared,
                 makePoller: @escaping @Sendable () -> AgentIslandPoller = { AgentIslandPoller() },
                 pool: PoolConfig? = nil,
                 makePool: @escaping @MainActor @Sendable (PoolConfig, EngineHost) -> Pool = { Pool(config: $0, host: $1) }) {
        self.host = host
        self.poolConfig = pool
        self.makePool = makePool
        var seen = Set<EngineComponent>()
        self.components = components.filter { seen.insert($0).inserted }
        self.dchSeams = dchSeams
        self.gate = gate
        self.makePoller = makePoller
    }

    /// #2704: an engine dropped without stop() frees the process's `.library` slot (its seams stay as they are).
    deinit {
        EngineDCHDefaults.release(ObjectIdentifier(self))
    }

    /// The owner lock's role (2.5); nil until the host's lock has started.
    public nonisolated var role: EngineRole? { gate.role }

    /// Starts the listed components, once (a second call while started does nothing; stop() first). Every check runs
    /// before anything starts, so a throw leaves nothing started and no seam changed.
    /// #2704: a `.library` engine fails with `anotherEngineRunning` while another one runs in this process.
    public func start() async throws {
        // #2751: at every exit, `running` takes what is started then (unchanged on a throw).
        defer { runningState.set(started) }
        // #2710: a stop() still draining its feed finishes first: its restore and release never land on this start's.
        while let s = stopping {
            await s.value
            if stopping == s { stopping = nil }
        }
        guard started.isEmpty else { return }
        let listed = Set(components)
        for c in components {
            if let need = c.dependencies.first(where: { !listed.contains($0) }) {
                throw EngineError.missingDependency(c, needs: need)
            }
        }
        // #2708: the pool runs the host's keeper; a host that names none (a DCH-only host) cannot start it.
        if listed.contains(.agentPool), host.tools.poolKeeper == nil {
            throw EngineError.unavailable(.agentPool, reason: "the host names no poolKeeper tool")
        }
        // #2714: the pool's folder, port and Keychain service are the host's own (OQ-251); the engine guesses none.
        if listed.contains(.agentPool), poolConfig == nil {
            throw EngineError.unavailable(.agentPool, reason: "the host gave no PoolConfig")
        }
        if let c = components.first(where: { !$0.isAvailable }) {
            throw EngineError.unavailable(c, reason: "not in this engine yet")
        }
        var backend: DchBackend?
        if listed.contains(.dch) {
            guard let tool = host.tools.dch else { throw EngineError.unavailable(.dch, reason: "the host names no dch tool") }
            backend = DchBackend(path: tool.path)
        }
        // #2704 (QA q1761 n2): one `.library` engine per process, taken after every check (a refused start holds nothing).
        if dchSeams == .library, !EngineDCHDefaults.claim(ObjectIdentifier(self)) { throw EngineError.anotherEngineRunning }
        // Started from here on: nothing below throws.
        // #2708: the library list runs the host's dch (the backend's path, host.tools.dch).
        if let backend, dchSeams == .library { savedSeams = EngineDCHDefaults.install(dchPath: backend.path) }
        dch = backend
        started = listed
        // #2742: the reader needs nothing from the host at start: the ledger path comes with each call.
        if listed.contains(.ledger) { ledger = Ledger() }
        guard backend != nil else { return }
        let stopsBefore = stops
        // #2714: the pool (it needs DCH, so a backend is here), built and started on main before the feed.
        if listed.contains(.agentPool), let config = poolConfig {
            let build = makePool, host = host
            let pool = await MainActor.run { build(config, host) }
            // QA q1794 r1: a stop() that ran during the build never saw this pool: it is never started.
            guard stops == stopsBefore else { return }
            poolStarting = pool
            await pool.start()
            // A stop() that ran during the start took it (poolStarting) and quits it in its `finishing`: not quit here.
            guard stops == stopsBefore else { return }
            poolStarting = nil
            agentPool = pool
        }
        // #2704: DCH's session feed, started on main (SessionFeed is main-actor).
        let make = makePoller, token = FeedStart()
        feedStart = token
        let feed = await MainActor.run { () -> SessionFeed in
            let feed = SessionFeed(), poller = make()
            // #2710: started under the token's lock, so a stop() that cancelled it first leaves it never started.
            token.start(feed) { feed.start(poller, hidden: false, every: Self.pollEvery, onTick: { _ in }) }
            return feed
        }
        if feedStart === token { feedStart = nil }
        // A stop() that ran while the feed started cancelled it (#2710): it never started, or that stop() stopped and
        // drained it. Either way it is never published.
        guard stops == stopsBefore else { return }
        sessionFeed = feed
        // #2736: the DCH commands' feed. No await since the guard above, so no stop() ran in between.
        controlState.publish(feed, stops: stopsBefore, dch: backend?.path, actions: sessionActions)   // #2738: and its actions
    }

    /// Stops what start() started and puts back the seams it replaced, once (a second stop() puts nothing back).
    /// #2704: frees the process's `.library` slot and stops the session feed.
    /// #2710 (QA q1786 n1): in that order: the feed stops and its poll queue drains (no tick in flight) BEFORE the seams
    /// go back and the slot is freed, so the feed never runs the host's restored list or prune seams after stop().
    public func stop() async {
        // #2751: at the end, `running` takes what is started then: empty, or what a start() that ran meanwhile started.
        defer { runningState.set(started) }
        stops += 1
        let feed = sessionFeed ?? feedStart?.cancel()
        let saved = savedSeams, me = ObjectIdentifier(self), prior = stopping
        // #2714 (QA q1794 r1): the published pool, or the one a start() is still starting (Pool.quit waits for its start).
        let pool = agentPool ?? poolStarting
        agentPool = nil
        poolStarting = nil
        // #2742: every change stream of the reader ends (each stops its watch), and the reader goes.
        ledger?.finish()
        ledger = nil
        savedSeams = nil
        feedStart = nil
        sessionFeed = nil
        dch = nil
        started = []
        let finishing = Task {
            await prior?.value
            // #2714: the pool first (it depends on DCH, 2.1): its proxy stops before the feed and the seams go.
            if let pool { await pool.quit() }
            if let feed { await Self.stopAndDrain(feed) }
            if let saved { EngineDCHDefaults.restore(saved) }
            EngineDCHDefaults.release(me)
        }
        stopping = finishing
        // #2736: the DCH commands answer "dch is not started" from here (a start() waits for `stopping`, so it publishes after).
        controlState.close(stops: stops)
        await finishing.value
        if stopping == finishing { stopping = nil }
    }

    /// #2710: stops `feed` on main (its timer cancelled: no tick starts after that), then waits for its serial poll
    /// queue to run what is already on it: a tick in flight, a refresh, the follow children's stop.
    private static func stopAndDrain(_ feed: SessionFeed) async {
        await MainActor.run { feed.stop() }
        let queue = feed.queue
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in queue.async { done.resume() } }
    }
}

/// #2710: start()'s feed while start() is on main starting it. Started and cancelled under one lock: a stop() in that
/// window either cancels it before it starts (none ever starts) or gets the started feed to stop and drain itself.
/// #2751: Engine.running's snapshot, read off the actor and written by start() and stop() under one lock. A test sets
/// it directly for a component no engine can start yet (`.launcher`).
package final class EngineRunningState: @unchecked Sendable {
    private let lock = NSLock()
    private var components: Set<EngineComponent> = []   // under `lock` only

    package init() {}

    package var value: Set<EngineComponent> { lock.withLock { components } }

    package func set(_ value: Set<EngineComponent>) {
        lock.withLock { components = value }
    }
}

private final class FeedStart: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false   // under `lock` only
    private var feed: SessionFeed?   // under `lock` only

    /// Runs `start` and keeps `feed`, unless cancelled first.
    func start(_ feed: SessionFeed, _ start: () -> Void) {
        lock.withLock {
            guard !cancelled else { return }
            start()
            self.feed = feed
        }
    }

    /// Cancels the start; the feed when it had started.
    func cancel() -> SessionFeed? {
        lock.withLock {
            cancelled = true
            return feed
        }
    }
}

/// #2736 (the ctl plan's phase 2): the ctl commands of the components this engine lists, registered by `components`
/// (a let), so a host builds its registry before or after start() with no await. A command run before start() or after
/// stop() answers "<component> is not started". #2740 (phase 6): public.
extension Engine {
    /// Registers into `r` the ctl commands of every component this engine lists, with Prosper's names, summaries,
    /// arguments and replies: `.dch` the session and X-ray commands (sessions.*, history.pin/unpin, xray.*), `.agentPool`
    /// the pool commands (pool.*, ccpool.*); a component with no commands adds none. The commands read this engine's
    /// started components, so a host serves Prosper's commands without writing any of them. It adds no `describe`
    /// (`ControlRegistry.registerDescribe`) and sets neither `changeLog` nor `offMessage`: with no change log a change
    /// still runs and replies, and nothing is recorded or undoable. A name already in `r` is kept (register refuses
    /// the engine's), so a host's own command registered first wins over the engine's of the same name.
    /// #3046: `.dch` also sets `sessionFolders`, the folder of its session list.
    public nonisolated func registerControlCommands(into r: inout ControlRegistry) {
        if components.contains(.dch) { DCHControl.register(&r, port: EngineDCHControlPort(state: controlState)) }
        if components.contains(.dch) { r.sessionFolders = { [DchCommand.defaultSocketDir] } }   // #3046: the folder its session list reads (installed liveDirs)
        // #2739: the pool's commands read `agentPool` (the existing accessor) with one hop in each command's runAsync.
        if components.contains(.agentPool) { AgentPoolControlCommands.register(&r, port: EngineAgentPoolControlPort(engine: self)) }
    }
}
