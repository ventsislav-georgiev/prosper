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
}
