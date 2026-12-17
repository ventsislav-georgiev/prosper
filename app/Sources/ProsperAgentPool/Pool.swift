import Foundation
import ProsperDCH
import ProsperEngineKernel

/// #2714 (docs/prosper-as-library.md 2.2, "AgentPool"): one account of a pool's status, label-level. The same row
/// host.ccpool.status() answers today (AgentPoolService.statusJSON): a label, a state and, for a limited or held
/// account, when it comes back. Never a token, a Keychain id, a header value or a usage figure.
public struct PoolAccount: Sendable, Equatable {
    /// The status answer's states: `active` (the account new requests use), `ready`, `limited` (benched until
    /// `until`), `held` (put aside by the person until `until`) and `refused` (signed out or its token refused).
    public enum State: String, Sendable {
        case active, ready, limited, held, refused
    }

    public let label: String
    public let state: State
    /// Epoch seconds when a limited or held account comes back; nil in the other states.
    public let until: Int?

    package init(label: String, state: State, until: Int?) {
        (self.label, self.state, self.until) = (label, state, until)
    }
}

/// #2714 (2.2): a pool's status, as host.ccpool.status() answers it: whether the proxy runs, its port (the bound one
/// while running, else the configured one), the current account's label and every account alphabetically.
public struct PoolStatus: Sendable, Equatable {
    public let running: Bool
    public let port: UInt16
    public let current: String?
    public let accounts: [PoolAccount]

    package init(running: Bool, port: UInt16, current: String?, accounts: [PoolAccount]) {
        (self.running, self.port, self.current, self.accounts) = (running, port, current, accounts)
    }
}

/// #2714 (2.2): a host's account pool, a facade over today's AgentPoolRuntime (main-actor isolated, as the runtime
/// is: the 2.2 sketch's actor is this main-actor class). A host gets it as `engine.agentPool` when its engine started
/// `.agentPool`, or builds one itself. Its own folder, port and Keychain service come from its PoolConfig (OQ-251: it
/// never shares Prosper.app's pool); only the owner of 2.5 runs one.
@MainActor
public final class Pool {
    package let runtime: AgentPoolRuntime
    /// The env a new session gets (today's AgentPoolSessionEnv rule): while the pane's toggle is on (unset reads on),
    /// the proxy runs and the pool lists an account, a Claude session's ANTHROPIC_BASE_URL points at this pool (a
    /// Codex one gets its provider flags' env); otherwise the env is left as it is. Read live at each call, from any
    /// thread. The engine hands it to its session actions; a host may hand it to its own DCH spawns.
    public nonisolated let routing: SessionEnvContributor

    /// A pool on `config`, unstarted, with `host`'s defaults store for its switches. Under XCTest its secrets are in
    /// memory: a test never reaches the Keychain through it.
    public convenience init(config: PoolConfig, host: EngineHost) {
        let secrets: AgentPoolSecrets = NSClassFromString("XCTestCase") == nil
            ? AgentPoolKeychainSecrets(service: config.keychainService) : AgentPoolMemorySecrets()
        let made = AgentPoolRuntime.build(config, secrets: secrets, defaults: host.defaults)
        made.roleChanged(EngineOwnerGate.shared.role)
        self.init(runtime: made)
    }

    package init(runtime: AgentPoolRuntime) {
        self.runtime = runtime
        routing = runtime.routing.contributor
    }

    /// Starts the proxy (it binds once the pool lists an account; a client-mode pool routes to a ccpool that answers
    /// on its port). Returns when the first settle is done.
    public func start() async {
        await runtime.setLive(true)?.value
    }

    /// Stops the proxy (after any start in flight), waiting on main at most 2 s; nothing binds again until start().
    public func quit() {
        runtime.quit()
    }

    /// Labels and states only (PoolStatus).
    public var status: PoolStatus { runtime.service.poolStatus() }
}
