import Foundation
import ProsperAgentPool
import ProsperControl
import ProsperEngineKernel

// #2739 (docs/prosper-as-library.md section 3 step 13, the ctl plan's phase 5): the Agent Account Pool's ctl commands
// (pool.status, usage, pin, hold, release and their ccpool.* aliases) are defined here, once, and served by two ports.
// Prosper's `standard()` registers them with the app's port (PA:AgentPool/AgentPoolControl.swift), which hands over the
// running app's pane model (AgentPoolRuntime.shared?.model, through its `model` seam), so Prosper's replies, sender and
// Undo do not change; a host registers them through `Engine.registerControlCommands(into:)`, whose port reads the
// started engine's pool (`Engine.agentPool`) with one hop to the engine actor inside `runAsync`. Every command is
// awaited for that hop; each sync `run` refuses (the control channel calls runAsync). The replies are built once, in
// AgentPoolControl+Replies.swift, over the pool's own pane model (ProsperAgentPool). Everything here is `package` until
// phase 6 (#2740) opens it.

/// What the pool's ctl handlers read, filled by the engine (`EngineAgentPoolControlPort`) or by the app.
package protocol AgentPoolControlPort: Sendable {
    /// The pool's pane model the commands read and change, or the refusal: Prosper's "the Agent Account Pool is off"
    /// while its pool is off; the engine's "agentPool is not started" before start() and after stop().
    @MainActor func model() async throws -> AgentPoolPaneModel
}

package enum AgentPoolControlCommands {
    /// #2012: the Agent Account Pool's commands are pool.*; ccpool.* answers the same for one release.
    // shortcut: the ccpool.* aliases (here and in registerHold) are removed after the next release (#2012).
    package static let poolAliasPrefixes = ["pool", "ccpool"]

    /// Every name `register` owns (EngineControlPoolTests and the PA:Control source guard read it).
    package static let names = poolAliasPrefixes.flatMap { p in ["status", "usage", "pin", "hold", "release"].map { "\(p).\($0)" } }

    /// The summary for `prefix`: the command's own, or the alias line naming its pool.* command.
    package static func poolSummary(_ prefix: String, _ verb: String, _ summary: String) -> String {
        prefix == "pool" ? summary : "Alias of pool.\(verb); removed after the next release."
    }

    /// The pool's commands, each once, through `port`.
    package static func register(_ r: inout ControlRegistry, port: any AgentPoolControlPort) {
        registerReads(&r, port: port)
        registerHold(&r, port: port)
    }

    /// #1843: was ControlRegistry.registerAgentPool (PA:Control/ControlAgentPool.swift): pool.status, pool.usage and
    /// pool.pin, reads only and labels only; names, summaries and args moved as text (Fixtures/ctl-describe.json).
    package static func registerReads(_ r: inout ControlRegistry, port: any AgentPoolControlPort) {
        for p in poolAliasPrefixes {
            r.register(read(name: "\(p).status",
                            summary: poolSummary(p, "status", "The Agent Account Pool's proxy (running, stopped, busy, port held, failed; port), the current account for requests without a session, live sessions, and every account alphabetically: harness, state, sessions, held, benched, 5h/7d utilization percent and reset epoch. Labels only."),
                            args: [:]) { _ in try status(try await port.model()) })
            r.register(read(name: "\(p).usage",
                            summary: poolSummary(p, "usage", "Tokens through the Agent Account Pool per account label and per session (short id, the 50 biggest) since `since` (epoch seconds, default 24 h ago, at most 14 days)."),
                            args: ["since": ControlArg(type: "number", summary: "epoch seconds; default 24 h ago, at most 14 days ago")]) { args in
                let m = try await port.model()
                guard case .number(let s)? = args["since"] else { return try await usage(m, since: nil) }
                return try await usage(m, since: s)
            })
            r.register(read(name: "\(p).pin",
                            summary: poolSummary(p, "pin", "The account a session is pinned to (its main agent's, else its latest agent's) with that account's 5h/7d utilization, and each agent's pin; {\"pinned\": false} when none."),
                            args: ["session": ControlArg(type: "string", required: true, summary: "the Claude session id (1-128 of A-Z a-z 0-9 - _)")]) { args in
                guard case .string(let s)? = args["session"] else { throw ControlError(badSession) }
                // A bad id is refused before the pool is read (as before the move: no model, no store read).
                guard validSession(s) else { throw ControlError(badSession) }
                return try pin(try await port.model(), s)
            })
        }
    }

    /// #1862: was ControlRegistry.registerAgentPoolHold (PA:Control/ControlAgentPool.swift): pool.hold and pool.release
    /// (and their ccpool.* aliases) through the pane's own hold and release; text moved unchanged.
    package static func registerHold(_ r: inout ControlRegistry, port: any AgentPoolControlPort) {
        let label = ControlArg(type: "string", required: true, summary: "the account's label (pool.status)")
        for p in poolAliasPrefixes {
            r.register(awaited(name: "\(p).hold", summary: poolSummary(p, "hold", "Hold a pool account out of rotation for some hours, as the pane's Hold does. Undo releases it as it was."),
                               args: ["label": label,
                                      "hours": ControlArg(type: "number", required: true, summary: "above 0, at most 192")]) { a in
                guard case .string(let l)? = a["label"] else { throw ControlError("argument 'label' is empty") }
                guard case .number(let h)? = a["hours"] else { throw ControlError(badHours) }
                // Hours are checked before the pool is read, as before the move.
                guard validHours(h) else { throw ControlError(badHours) }
                return try hold(try await port.model(), label: l, hours: h)
            })
            r.register(awaited(name: "\(p).release", summary: poolSummary(p, "release", "Release a pool account: every limit and hold on it, as the pane's Release does. Undo puts them back."),
                               args: ["label": label]) { a in
                guard case .string(let l)? = a["label"] else { throw ControlError("argument 'label' is empty") }
                return try release(try await port.model(), label: l)
            })
        }
    }

    /// A read reply(to:) awaits (runAsync, for the engine's hop); the synchronous `run` is never called by the control
    /// channel; called directly it refuses.
    private static func read(name: String, summary: String, args: [String: ControlArg],
                             answer: @escaping @MainActor @Sendable (_ args: [String: ControlJSON]) async throws -> ControlJSON) -> ControlCommand {
        ControlCommand(name: name, summary: summary, args: args, mutates: false,
                       run: { _, _ in throw ControlError("\(name) reads the pool: send it through the control channel") },
                       runAsync: { _, a in try await answer(a) })
    }

    /// A state-changing command reply(to:) awaits: `apply`'s change is handed to the registry's change log once, with
    /// the sender, after it ran (as ControlCommand.change does for a synchronous one; the log keeps its undo).
    private static func awaited(name: String, summary: String, args: [String: ControlArg],
                                apply: @escaping @MainActor @Sendable (_ args: [String: ControlJSON]) async throws -> ControlChange) -> ControlCommand {
        ControlCommand(name: name, summary: summary, args: args, mutates: true,
                       run: { _, _ in throw ControlError("\(name) changes the pool: send it through the control channel") },
                       runAsync: { reg, a in
            let c = try await apply(a)
            reg.changeLog?.record(command: name, change: c, sender: reg.sender)
            return c.result
        })
    }
}

/// #2739: the engine's port: the started engine's pool (`Engine.agentPool`, read with one hop to the engine actor,
/// always inside a command's runAsync), its pane model; before start() and after stop(), "agentPool is not started".
/// Nothing here needs an app-only piece: the pane model, its store and the usage reader are ProsperAgentPool's.
package struct EngineAgentPoolControlPort: AgentPoolControlPort {
    package let engine: Engine

    package init(engine: Engine) { self.engine = engine }

    @MainActor package func model() async throws -> AgentPoolPaneModel {
        guard let pool = await engine.agentPool else { throw DCHControl.notStarted(.agentPool) }
        return pool.runtime.model
    }
}
