import Foundation
import ProsperControl
import ProsperAgentPool
import ProsperEngine

/// #1843, #1862: the agent-control pool commands (pool.* and their ccpool.* aliases). #2739: they are defined once in
/// ProsperEngine/Control/AgentPoolControl.swift, and their replies built there over a pane model
/// (AgentPoolControl+Replies.swift); this is Prosper's side: the port standard() registers them with, over the running
/// app's pane model, and the hold and release the rows call with that model. Labels only, as before.
@MainActor
enum AgentPoolControl {
    /// Seam: the running app's pane model; nil while ccpool is off (never built). Rows put a rig's model here.
    static var model: () -> AgentPoolPaneModel? = { AgentPoolRuntime.shared?.model }

    static let off = "the Agent Account Pool is off"
    static let badSession = AgentPoolControlCommands.badSession
    static let badSince = AgentPoolControlCommands.badSince
    static let badHours = AgentPoolControlCommands.badHours
    nonisolated static let maxHours = AgentPoolControlCommands.maxHours

    /// Prosper's port: the commands read the pane model the `model` seam gives, or refuse with `off`.
    struct Port: AgentPoolControlPort {
        @MainActor func model() async throws -> AgentPoolPaneModel { try AgentPoolControl.loaded() }
    }

    static func loaded() throws -> AgentPoolPaneModel {
        guard let m = model() else { throw ControlError(off) }
        return m
    }

    /// The rows' direct calls (the registry's path is the engine's registerHold over `Port`): hours are checked before
    /// the model is read, as before the move.
    static func hold(label: String, hours: Double) throws -> ControlChange {
        guard AgentPoolControlCommands.validHours(hours) else { throw ControlError(badHours) }
        return try AgentPoolControlCommands.hold(try loaded(), label: label, hours: hours)
    }

    static func release(label: String) throws -> ControlChange {
        try AgentPoolControlCommands.release(try loaded(), label: label)
    }
}

extension ControlRegistry {
    /// #2739: the pool's commands (were registerAgentPool and registerAgentPoolHold, PA:Control/ControlAgentPool.swift),
    /// defined in ProsperEngine and served by Prosper's port; wired in ControlRegistry.standard().
    static func registerAgentPool(_ r: inout ControlRegistry) {
        AgentPoolControlCommands.register(&r, port: AgentPoolControl.Port())
    }
}
