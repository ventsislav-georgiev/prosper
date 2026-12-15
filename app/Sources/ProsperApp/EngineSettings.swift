import Foundation
import ProsperCore

/// #2652 (docs/prosper-as-library.md section 2.4, step 1c): the engine's settings reader. The engine folders read a
/// setting here, from the host's store (`EngineHost.current.defaults`), instead of through a `Preferences.<accessor>`,
/// which reads the app's own store. Prosper's host passes Preferences.defaults, so every read returns what it did before.
///
/// One source per setting: the key name and the read rule (the value when the key is unset) live here, and the
/// Preferences accessor for the same setting reads through this type and keeps only its setter (trim, remove when
/// empty). Each engine folder's slice adds the settings it reads; EngineHostTests.testNoEngineFolderUsesAPreferencesAccessor
/// pins which folders are done (AgentPool, Server, Harness, SessionBackend, AgentIsland so far) and the counts left in the others.
/// Writes stay on Preferences: the guard lists the engine's few write sites by name.
struct EngineSettings {
    /// The store read. Not Sendable (UserDefaults is not marked so); build one where it is read.
    let store: UserDefaults

    init(store: UserDefaults) { self.store = store }

    /// The host's store, read when asked: a host that swaps `EngineHost.current.defaults` is seen by the next read.
    static var current: EngineSettings { EngineSettings(store: EngineHost.current.defaults) }

    /// The key names, the same strings Preferences' accessors used before #2652.
    enum Key {
        static let agentIslandCodexCommand = "agentIslandCodexCommand"   // #1997
        // #2652 slice 2: the Server, Harness and SessionBackend folders' settings.
        static let agentModel = "agentModel"
        static let agentPersona = "agentPersona"
        static let agentMCPServers = "agentMCPServers"
        static let agentHooks = "agentHooks"
        static let agentWritableRoots = "agentWritableRoots"
        static let agentTemperature = "agentTemperature"
        static let agentTopP = "agentTopP"
        static let remoteTerminalEnabled = "remoteTerminalEnabled"
        static let isolateRemoteSessions = "isolateRemoteSessions"
        static let sessionBackendPath = "sessionBackendPath"   // #2494
        static let clipboardHistoryEnabled = SettingsKeys.clipboardHistoryEnabled
        static let clipboardSyncWithPhone = "clipboardSyncWithPhone"   // #617
        static let runCommandsFromPhone = "runCommandsFromPhone"   // #619
        static let remoteAllowWhenTailscaleDown = "remoteAllowWhenTailscaleDown"   // #777
        static let agentIslandDefaultModel = "agentIslandDefaultModel"   // #1228
        static let agentIslandDefaultEffort = "agentIslandDefaultEffort"   // #1454
        static let agentIslandSidekickPattern = "agentIslandSidekickPattern"   // #571
        static let agentIslandSidekickPatternUpdated = "agentIslandSidekickPatternUpdated"   // #760
        static let agentIslandSessionGroups = "agentIslandSessionGroups"   // #1757
        static let agentIslandSessionGroupsUpdated = "agentIslandSessionGroupsUpdated"   // #1756
        static let agentIslandSessionGroupAutoColors = "agentIslandSessionGroupAutoColors"   // #2061
        // #2652 slice 3: the AgentIsland folder's settings.
        static let agentIslandSessions = "agentIslandSessions"   // #474
        static let agentIslandClick = "agentIslandClick"   // #500
        static let agentIslandTerminal = "agentIslandTerminal"   // #500
        static let agentIslandShowAgents = "agentIslandShowAgents"   // #534
        static let agentIslandShowShells = "agentIslandShowShells"   // #1558
        static let agentIslandShowQuestions = "agentIslandShowQuestions"   // #2138
        static let agentIslandShowOpenPRs = "agentIslandShowOpenPRs"
        static let agentIslandShowMerged = "agentIslandShowMerged"
        static let agentIslandShowModel = "agentIslandShowModel"   // #1455
        static let agentIslandShowEffort = "agentIslandShowEffort"
        static let agentIslandShowState = "agentIslandShowState"
        static let agentIslandShowAge = "agentIslandShowAge"
        static let agentIslandShowShortcut = "agentIslandShowShortcut"
        static let agentIslandSort = "agentIslandSort"   // #571
        static let agentIslandSidekickTabs = "agentIslandSidekickTabs"   // #571
        static let agentIslandHideEmptyGroups = "agentIslandHideEmptyGroups"   // #2106
        static let agentIslandDchGroupsAdoptChecked = "agentIslandDchGroupsAdoptChecked"   // #1788
        static let agentIslandNewSessionCommand = "agentIslandNewSessionCommand"   // #606
        static let agentIslandAutoAllow = "agentIslandAutoAllow"   // #751
        static let agentIslandFollowsTheme = "agentIslandFollowsTheme"   // #1452
        static let agentIslandShowPlanUsage = "agentIslandShowPlanUsage"   // #1552
    }

    /// #1997: the Codex command words the New session form, sessions.new agent codex and the pool's Codex login run,
    /// as stored (trimmed by Preferences' setter). "" = unset: the caller runs plain `codex`.
    var agentIslandCodexCommand: String { store.string(forKey: Key.agentIslandCodexCommand) ?? "" }

    // MARK: Coding agent (Harness, the LLM server)

    /// The coding agent's model id. Self-heals through AgentModelRegistry.canonicalId: a retired id reads as its
    /// replacement, an unknown one as this Mac's default; unset reads this Mac's default for its RAM (#332). Neither
    /// is written back (#68, #256: agentModel syncs between Macs, custom models do not).
    var agentModel: String {
        guard let stored = store.string(forKey: Key.agentModel) else {
            return AgentModelRegistry.defaultId(physicalMemoryGB: AgentModelRegistry.physicalMemoryGB)
        }
        return AgentModelRegistry.canonicalId(stored)
    }

    /// The selected persona id; unset reads the built-in "build" persona.
    var agentPersona: String { store.string(forKey: Key.agentPersona) ?? "build" }

    /// MCP servers for the coding agent, stored JSON-encoded; unreadable or unset reads as none.
    var mcpServers: [MCPServer] {
        guard let data = store.data(forKey: Key.agentMCPServers),
              let list = try? JSONDecoder().decode([MCPServer].self, from: data) else { return [] }
        return list
    }

    /// Lifecycle hooks for the coding agent, stored JSON-encoded; unreadable or unset reads as none.
    var hooks: [HookRule] {
        guard let data = store.data(forKey: Key.agentHooks),
              let list = try? JSONDecoder().decode([HookRule].self, from: data) else { return [] }
        return list
    }

    /// Extra writable folders on top of the working directory; unset reads as none.
    var agentWritableRoots: [String] { store.stringArray(forKey: Key.agentWritableRoots) ?? [] }

    /// Sampling temperature; unset (or not a number) reads 0.7.
    var agentTemperature: Double { store.object(forKey: Key.agentTemperature) as? Double ?? 0.7 }

    /// Nucleus-sampling top-p; unset (or not a number) reads 1.0 (off).
    var agentTopP: Double { store.object(forKey: Key.agentTopP) as? Double ?? 1.0 }

    // MARK: Remote Terminal (Server)

    /// Serve dch sessions over Tailscale; unset reads off.
    var remoteTerminalEnabled: Bool { store.bool(forKey: Key.remoteTerminalEnabled) }

    /// App-served sessions in a private socket dir; unset reads off (shared).
    var isolateRemoteSessions: Bool { store.bool(forKey: Key.isolateRemoteSessions) }

    /// #2494: the dch shim path as stored; "" (unset) is the bundled dch. SessionBackends.configuredPath checks it.
    var sessionBackendPath: String { store.string(forKey: Key.sessionBackendPath) ?? "" }

    /// Clipboard history capture; unset reads ProsperCore's default (on).
    var clipboardHistoryEnabled: Bool {
        if store.object(forKey: Key.clipboardHistoryEnabled) == nil { return SettingsKeys.Defaults.clipboardHistoryEnabled }
        return store.bool(forKey: Key.clipboardHistoryEnabled)
    }

    /// #617 "Sync clipboard history with iPhone"; unset reads off.
    var clipboardSyncWithPhone: Bool { store.bool(forKey: Key.clipboardSyncWithPhone) }

    /// #617's gate: the phone's clipboard ops exist only while history AND the toggle are on.
    var clipboardSyncActive: Bool { clipboardHistoryEnabled && clipboardSyncWithPhone }

    /// #619 "Run commands from iPhone"; unset reads off.
    var runCommandsFromPhone: Bool { store.bool(forKey: Key.runCommandsFromPhone) }

    /// #777 "Allow when Tailscale isn't answering"; unset reads off.
    var remoteAllowWhenTailscaleDown: Bool { store.bool(forKey: Key.remoteAllowWhenTailscaleDown) }

    /// #1228: the model a new Claude session starts with; "" (unset) = Claude Code's own default.
    var agentIslandDefaultModel: String { store.string(forKey: Key.agentIslandDefaultModel) ?? "" }

    /// #1454: the effort a new Claude session starts with; "" (unset) = Claude Code's own.
    var agentIslandDefaultEffort: String { store.string(forKey: Key.agentIslandDefaultEffort) ?? "" }

    // MARK: Session groups (the phone's 0x2d and 0x2f)

    /// #1757: the session groups in order. Until a list is stored it reads as the one Sidekicks group with the #571
    /// pattern key (unset: AgentIsland.sidekickDefault; empty kept: no split), so a read migrates nothing. A stored list
    /// that does not decode reads the same way. Read through SessionGroup.normalized (at most 8, valid names).
    var agentIslandSessionGroups: [SessionGroup] {
        if let d = store.data(forKey: Key.agentIslandSessionGroups),
           let list = try? JSONDecoder().decode([SessionGroup].self, from: d) { return SessionGroup.normalized(list) }
        return [SessionGroup(id: SessionGroup.sidekicksID, name: "Sidekicks",
                             pattern: store.string(forKey: Key.agentIslandSidekickPattern) ?? AgentIsland.sidekickDefault)]
    }

    /// #1766: whether a list is stored; until then agentIslandSessionGroups reads the migrated Sidekicks group.
    var agentIslandSessionGroupsStored: Bool { store.object(forKey: Key.agentIslandSessionGroups) != nil }

    /// #2069: the group 0x2d and the one-pattern field stand for: the first that is not manual-only. A blank Sidekicks
    /// (isOff) counts here, so clearing it keeps the pointer.
    static func legacyIndex(_ list: [SessionGroup]) -> Int? { list.firstIndex { !$0.isManual } }

    /// #571, #1757: the first non-manual group's pattern ("" with none; #2069).
    var agentIslandSidekickPattern: String {
        let l = agentIslandSessionGroups
        return Self.legacyIndex(l).map { l[$0].pattern } ?? ""
    }

    /// #760: ms since epoch of the pattern's last edit or adopt; unset reads 0 (never edited).
    var agentIslandSidekickPatternUpdated: Int64 {
        (store.object(forKey: Key.agentIslandSidekickPatternUpdated) as? NSNumber)?.int64Value ?? 0
    }

    /// #1756: ms since epoch of the groups list's last save or adopt; unset reads the sidekick stamp.
    var agentIslandSessionGroupsUpdated: Int64 {
        (store.object(forKey: Key.agentIslandSessionGroupsUpdated) as? NSNumber)?.int64Value ?? agentIslandSidekickPatternUpdated
    }

    /// #2061 r2: the stored Automatic colours by group id, read only (any thread); unset reads none.
    var sessionGroupAutoColors: [String: String] {
        store.dictionary(forKey: Key.agentIslandSessionGroupAutoColors) as? [String: String] ?? [:]
    }

    /// #1788: the dch file's group lines were checked for adoption once; unset reads false.
    var agentIslandDchGroupsAdoptChecked: Bool { store.bool(forKey: Key.agentIslandDchGroupsAdoptChecked) }

    // MARK: Agent Island (#2652 slice 3)

    /// #474: "Show sessions" raw value (AgentIslandSource); unset reads nil (all sessions).
    var agentIslandSessions: String? { store.string(forKey: Key.agentIslandSessions) }

    /// #500: the row-click raw value (AgentIslandClick); unset reads nil (sessions, #1736).
    var agentIslandClick: String? { store.string(forKey: Key.agentIslandClick) }

    /// #500: the terminal raw value (AgentTerminal); unset reads nil (AgentTerminal.resolve picks the fallback).
    var agentIslandTerminal: String? { store.string(forKey: Key.agentIslandTerminal) }

    /// #534: the row details. An unset key reads as AgentIslandRowDetails()'s default for that toggle.
    var agentIslandRowDetails: AgentIslandRowDetails {
        let d = AgentIslandRowDetails()
        func on(_ key: String, _ fallback: Bool) -> Bool { store.object(forKey: key) as? Bool ?? fallback }
        return AgentIslandRowDetails(
            agents: on(Key.agentIslandShowAgents, d.agents),
            openPRs: on(Key.agentIslandShowOpenPRs, d.openPRs),
            merged: on(Key.agentIslandShowMerged, d.merged),
            model: on(Key.agentIslandShowModel, d.model),
            effort: on(Key.agentIslandShowEffort, d.effort),
            state: on(Key.agentIslandShowState, d.state),
            age: on(Key.agentIslandShowAge, d.age),
            shortcut: on(Key.agentIslandShowShortcut, d.shortcut),
            shells: on(Key.agentIslandShowShells, d.shells),
            questions: on(Key.agentIslandShowQuestions, d.questions),
            // #1455: the rows compare against these (read here, so the pure functions never read the store).
            defaultModel: agentIslandDefaultModel,
            defaultEffort: agentIslandDefaultEffort)
    }

    /// #571: the sort; unset or unknown reads as name (#1913).
    var agentIslandSort: AgentIslandSort { AgentIslandSort(raw: store.string(forKey: Key.agentIslandSort)) }

    /// #571: the Sessions / Sidekicks tabs; off when unset.
    var agentIslandSidekickTabs: Bool { store.bool(forKey: Key.agentIslandSidekickTabs) }

    /// #2106: Hide empty groups; off when unset.
    var agentIslandHideEmptyGroups: Bool { store.bool(forKey: Key.agentIslandHideEmptyGroups) }

    /// #606: what New session runs, as typed; "" = unset (inferred, else claude).
    var agentIslandNewSessionCommand: String { store.string(forKey: Key.agentIslandNewSessionCommand) ?? "" }

    /// #751: Always allow permission prompts; off when unset.
    var agentIslandAutoAllow: Bool { store.bool(forKey: Key.agentIslandAutoAllow) }

    /// #1452: the island's inks follow the theme; off when unset.
    var agentIslandFollowsTheme: Bool { store.bool(forKey: Key.agentIslandFollowsTheme) }

    /// #1552: the island's plan usage line; on when unset.
    var agentIslandShowPlanUsage: Bool { store.object(forKey: Key.agentIslandShowPlanUsage) as? Bool ?? true }

    /// #2069 round 2 (QA R2069a F1, n10a): the 0x2d writes that are refused, in the 0x2d error reply.
    static let legacyClearRefused = "clear this group's pattern in Prosper's Settings: other groups have patterns"
    static let legacySidekicksNameTaken = "a manual-only group is named Sidekicks: rename it in Prosper's Settings to sync this pattern"

    /// #2069 round 2: why a legacy (0x2d) write of `pattern` may not land, nil when it may. F1: clearing the group
    /// legacyIndex points at, when it is not Sidekicks (which turns isOff and keeps the pointer) and a later group has a
    /// pattern, would move the pointer to that group, so the clearing phone's next read and edit land there. n10a: with no
    /// non-manual group the setter appends Sidekicks, which normalized drops when a manual group already has that name.
    func legacyRefusal(_ pattern: String) -> String? {
        guard agentIslandSessionGroupsStored else { return nil }
        let list = agentIslandSessionGroups
        guard let i = Self.legacyIndex(list) else {
            return !pattern.isEmpty && list.contains { SessionGroup.nameKey($0.name) == "sidekicks" } ? Self.legacySidekicksNameTaken : nil
        }
        let blank = pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return blank && list[i].id != SessionGroup.sidekicksID && list[(i + 1)...].contains { !$0.isManual } ? Self.legacyClearRefused : nil
    }
}
