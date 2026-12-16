import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #2691 (docs/prosper-as-library.md section 2.2 and section 3 step 5, phase 5d): what a host can ask the engine to
/// start. Every component of 2.1 has a case; only the ones the umbrella links today are available (`isAvailable`).
package enum EngineComponent: String, CaseIterable, Sendable {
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
    package var isAvailable: Bool {
        switch self {
        case .dch, .terminal, .shortcuts, .ledger: return true
        default: return false
        }
    }
}

/// #2691 (2.2): why start() refused. Nothing is started when it throws. The grant and per-component cases of 2.2
/// (`notGranted`, `notStarted`) come with the grant checker and `start(_:)` (2.6).
package enum EngineError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A listed component needs another that was not listed.
    case missingDependency(EngineComponent, needs: EngineComponent)
    /// A listed component this engine cannot start (not in it yet, or the host gave it no tool).
    case unavailable(EngineComponent, reason: String)

    package var description: String {
        switch self {
        case .missingDependency(let c, let needs): return "\(c.rawValue) needs \(needs.rawValue), which was not listed"
        case .unavailable(let c, let reason): return "\(c.rawValue) is unavailable: \(reason)"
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
/// - `AgentIslandPoller.listSessions` and `parseFollowLine`: HOST-SET. The row-to-session mapping is ProsperApp's
///   (AgentIsland.listed, AgentIsland.followed: the model and effort, transcript, count and feed readers). Unset, the
///   poller lists no sessions and a follow line keeps the dir's rows.
/// - `DchCommand.transportCheck`: HOST-SET. The route and Tailscale reads are ProsperApp's. Unset: no remote transport,
///   so no remote sessions.
/// - `DchBackend.naming`: HOST-SET. AgentIsland.naming (a Claude program gets `--name NAME`) is ProsperApp's. Unset: a
///   spawn's argv is left as it is.
package enum EngineDCHDefaults {
    /// The two seams install() replaces, as they were. The four host-set seams are never written by the engine.
    package struct Saved: Sendable {
        let liveDirs: @Sendable () -> [String]
        let pruneFeeds: @Sendable ([String]) -> Void
    }

    /// Installs the library defaults; returns what the seams held before.
    package static func install() -> Saved {
        let saved = Saved(liveDirs: AgentIslandPoller.liveDirs, pruneFeeds: AgentIslandPoller.pruneFeeds)
        AgentIslandPoller.liveDirs = { [DchCommand.defaultSocketDir] }
        AgentIslandPoller.pruneFeeds = { _ in }
        return saved
    }

    /// Puts the two seams back as `saved` holds them.
    package static func restore(_ saved: Saved) {
        AgentIslandPoller.liveDirs = saved.liveDirs
        AgentIslandPoller.pruneFeeds = saved.pruneFeeds
    }
}

/// #2691 (2.2): the engine a host builds with its context and the components it wants. start() checks the list and
/// starts only those; a component that is linked but not listed builds nothing. Minimal on purpose: no per-component
/// start or stop, no component states and no pause yet (2.6 adds them).
package actor Engine {
    package nonisolated let host: EngineHost
    /// The components the host listed, in its order, each once.
    package nonisolated let components: [EngineComponent]
    private let dchSeams: EngineDCHSeams
    private let gate: EngineOwnerGate

    /// The components start() started; empty before it and after stop().
    package private(set) var started: Set<EngineComponent> = []
    /// The dch session backend (the SessionBackend port over the host's dch), nil when DCH was not started.
    package private(set) var dch: DchBackend?
    /// The seams start() replaced (`.library` only), put back by stop().
    private var savedSeams: EngineDCHDefaults.Saved?

    /// `gate` carries the owner lock's role (EngineOwnerLock sets it); the host starts its lock as today.
    package init(host: EngineHost, components: [EngineComponent], dchSeams: EngineDCHSeams = .library,
                 gate: EngineOwnerGate = .shared) {
        self.host = host
        var seen = Set<EngineComponent>()
        self.components = components.filter { seen.insert($0).inserted }
        self.dchSeams = dchSeams
        self.gate = gate
    }

    /// The owner lock's role (2.5); nil until the host's lock has started.
    package nonisolated var role: EngineRole? { gate.role }

    /// Starts the listed components, once (a second call while started does nothing; stop() first). Every check runs
    /// before anything starts, so a throw leaves nothing started and no seam changed.
    package func start() async throws {
        guard started.isEmpty else { return }
        let listed = Set(components)
        for c in components {
            if let need = c.dependencies.first(where: { !listed.contains($0) }) {
                throw EngineError.missingDependency(c, needs: need)
            }
        }
        if let c = components.first(where: { !$0.isAvailable }) {
            throw EngineError.unavailable(c, reason: "not in this engine yet")
        }
        var backend: DchBackend?
        if listed.contains(.dch) {
            guard let tool = host.tools.dch else { throw EngineError.unavailable(.dch, reason: "the host names no dch tool") }
            backend = DchBackend(path: tool.path)
        }
        // Started from here on: nothing below throws.
        if backend != nil, dchSeams == .library { savedSeams = EngineDCHDefaults.install() }
        dch = backend
        started = listed
    }

    /// Stops what start() started and puts back the seams it replaced.
    package func stop() async {
        if let saved = savedSeams { EngineDCHDefaults.restore(saved) }
        savedSeams = nil
        dch = nil
        started = []
    }
}
