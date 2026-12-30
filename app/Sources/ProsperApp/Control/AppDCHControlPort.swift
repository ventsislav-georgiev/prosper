import Foundation
import ProsperControl
import ProsperEngine

/// #2736 (the ctl plan's phase 2, OQ-257): Prosper's DCH port. DCH's commands are defined once (ProsperEngine's
/// DCHControl); this port runs each through the app's own code path, one for one, so Prosper's replies and side
/// effects do not change: the store is the island's (or the Agent Sessions window's), the pane the window's layout,
/// the X-ray reads the drawer's gate, warm runner and parsers (ControlXrayReads).
struct AppDCHControlPort: DCHControlPort {
    @MainActor func list() throws -> ControlJSON { try ControlSessions.list() }

    @MainActor func get(_ args: [String: ControlJSON]) throws -> ControlJSON { try ControlSessionsRead.get(args) }

    @MainActor func transcript(_ args: [String: ControlJSON]) async throws -> ControlJSON {
        try await ControlSessionsRead.transcript(args)
    }

    @MainActor func xray(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        switch command {
        case "xray.chapters": return try await ControlXrayReads.chapters(args)
        case "xray.tasks": return try await ControlXrayReads.tasks(args)
        case "xray.memory": return try await ControlXrayReads.memory(args)
        case "xray.recap": return try await ControlXrayReads.recap(args)
        default: throw ControlError("unknown X-ray read \(command)")
        }
    }

    /// #2737: the island store's publisher (ControlSessionsRead.wait), unchanged.
    @MainActor func wait(_ args: [String: ControlJSON]) async throws -> ControlJSON { try await ControlSessionsRead.wait(args) }

    /// #2737: readScreen (the bounded `dch --read`, XrayPanels.runBounded), unchanged.
    @MainActor func screen(_ args: [String: ControlJSON]) async throws -> ControlJSON { try await ControlSessionsRead.screen(args) }

    /// #2737: the drawer's gate, its warm `--requests` runner and probed version (ControlXray.search), unchanged.
    @MainActor func search(_ args: [String: ControlJSON]) async throws -> ControlJSON { try await ControlXray.search(args) }

    /// #2737: the warm runner, the light read and the Agents window's ref cache (ControlXray.ref), unchanged.
    @MainActor func ref(_ args: [String: ControlJSON]) async throws -> ControlJSON { try await ControlXray.ref(args) }

    /// #3287: the same reads for a session of another Mac (ControlFar).
    @MainActor func far(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON { try await ControlFar.answer(command, args) }

    /// #3341: rename, stop and restart of a session of another Mac, as its row in the window runs them (ControlFar.change).
    @MainActor func farChange(_ command: String, _ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange {
        try await ControlFar.change(command, args, registry.changes)
    }

    // #2738: the session lifecycle and talk commands (DCHControlSessions), each the app's path unchanged.

    /// The New session form filled and started (ControlSessions.new); a failure after the reply is a notice in the
    /// registry's change log. Synchronous on main as before (the form's start is fire-and-forget); awaited only because
    /// the engine's port awaits its dch run.
    @MainActor func new(_ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange {
        try ControlSessions.new(args, changes: registry.changes)
    }

    /// The confirm strip's gate (AgentWindowControls.notRun), then the model's or the controller's stop (ControlSessions.run),
    /// synchronous on main as before (Prosper's stopSession is fire-and-forget).
    @MainActor func stop(_ args: [String: ControlJSON]) async throws -> ControlChange { try ControlSessions.run(.stop, args) }

    /// The confirm strip's gate, then the model's or the controller's restart (ControlSessions.run).
    @MainActor func restart(_ args: [String: ControlJSON]) throws -> ControlChange { try ControlSessions.run(.restart, args) }

    /// The History rows the window keeps (ControlSessions.history).
    @MainActor func history() throws -> ControlJSON { try ControlSessions.history() }

    /// The composer's send through the controller's humanAction and the window's driver over the island's io
    /// (ControlSessionsTalk.say).
    @MainActor func say(_ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange {
        try await ControlSessionsTalk.say(args, changes: registry.changes)
    }

    /// The window's Esc through humanAction (ControlSessionsTalk.interrupt).
    @MainActor func interrupt(_ args: [String: ControlJSON], _ registry: ControlRegistry) throws -> ControlChange {
        try ControlSessionsTalk.interrupt(args, changes: registry.changes)
    }

    /// The island's card, else a screen read over the island's io (ControlSessionsTalk.prompt).
    @MainActor func prompt(_ args: [String: ControlJSON]) throws -> ControlJSON { try ControlSessionsTalk.prompt(args) }

    // #2758: the edit commands (DCHControlSessions.registerEdits), each the app's path unchanged.

    /// The window's Rename (the model's renameSession, else the island controller's `dch -m`; the alias it sets is the
    /// island's sent alias) through ControlSessionsEdit.renameSession, synchronous on main as before (dch answers
    /// later); awaited only because the engine's port awaits its dch run.
    @MainActor func rename(_ args: [String: ControlJSON]) async throws -> ControlChange { try ControlSessionsEdit.renameSession(args) }

    /// The window's Model and Effort menu items (ControlSessionsEdit.switchSession).
    @MainActor func switchSession(_ args: [String: ControlJSON], model: Bool) throws -> ControlChange {
        try ControlSessionsEdit.switchSession(args, model: model)
    }

    /// The History row's pin toggle on the History menu's gate (ControlSessionGroups.pin).
    @MainActor func pin(_ args: [String: ControlJSON], pinned: Bool) throws -> ControlChange {
        try ControlSessionGroups.pin(args, pinned: pinned)
    }
}
