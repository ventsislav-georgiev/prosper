import Foundation
import ProsperCore

/// #2652 (docs/prosper-as-library.md section 2.4, step 1c): the engine's settings reader. The engine folders read a
/// setting here, from the host's store (`EngineHost.current.defaults`), instead of through a `Preferences.<accessor>`,
/// which reads the app's own store. Prosper's host passes Preferences.defaults, so every read returns what it did before.
///
/// One source per setting: the key name and the read rule (the value when the key is unset) live here, and the
/// Preferences accessor for the same setting reads through this type and keeps only its setter (trim, remove when
/// empty). Each engine folder's slice adds the settings it reads; EngineHostTests.testNoEngineFolderUsesAPreferencesAccessor
/// pins which folders are done (AgentPool, Server, Harness, SessionBackend, AgentIsland, Control, AgentWindow but its Xray files so far) and the counts left in the others.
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
        // #2652 slice 4: the AgentWindow folder's settings (its Xray files are slice 5's).
        static let agentWindowCollapsedSections = "agentWindowCollapsedSections"   // #828
        static let agentWindowClipboardWrites = "agentWindowClipboardWrites"   // OQ-66
        static let agentWindowTerminalFontSize = "agentWindowTerminalFontSize"   // #895
        static let agentWindowNewSessionFolder = "agentWindowNewSessionFolder"   // #847
        static let agentWindowNewSessionStart = "agentWindowNewSessionStart"   // #2526
        static let agentWindowNewSessionFixedFolder = "agentWindowNewSessionFixedFolder"   // #2526
        static let agentWindowLayouts = "agentWindowLayouts"   // #831
        static let agentWindowSidebarHidden = "agentWindowSidebarHidden"   // #831
        static let agentWindowStyle = "agentWindowStyle"   // #1378
        static let agentWindowRoundedCorners = "agentWindowRoundedCorners"   // #1378
        static let agentWindowKeepsLastScreen = "agentWindowKeepsLastScreen"   // #2546
        static let agentSidebarMode = "agentSidebarMode"   // #1379
        static let agentSidebarWidth = "agentSidebarWidth"   // #1923
        static let agentTerminalColours = "agentTerminalColours"   // #1456
        static let xrayLastTab = "xrayLastTab"   // #1463
        static let xrayBottomTab = "xrayBottomTab"   // #2145: written by xrayLastTab's migration
        // #2652 slice 6: the Control folder's settings (ctl's settings table, its agent-control gate, perf, sensors, X-ray).
        static let agentControlEnabled = "agentControlEnabled"   // #1808
        static let perfDiagnosticsEnabled = "perfDiagnosticsEnabled"   // #2079
        static let launchAtLogin = "launchAtLogin"
        static let showMenuBarIcon = "showMenuBarIcon"
        static let showDockIcon = "showDockIcon"
        static let runnerPlacement = "runnerPlacement"
        static let quickSelectModifier = "quickSelectModifier"
        static let clipboardHistoryMaxItems = SettingsKeys.clipboardHistoryMaxItems
        static let useClipboardContext = "useClipboardContext"
        static let liveStatusEnabled = "liveStatusEnabled"   // #523
        static let autocompleteEnabled = "autocompleteEnabled"
        static let agentEnabled = "agentEnabled"
        static let hyperKeyEnabled = "hyperKeyEnabled"
        static let doubleTapQuitEnabled = "doubleTapQuitEnabled"
        static let finderF2RenameEnabled = "finderF2RenameEnabled"
        static let finderCutPasteEnabled = "finderCutPasteEnabled"
        static let finderPasteImageEnabled = "finderPasteImageEnabled"
        static let menuBarIconSize = "menuBarIconSize"
        static let uiScale = "prosper.uiScale"
        static let uiOpacity = "prosper.uiOpacity"
        static let uiFrost = "prosper.uiFrost"
        static let completionsEnabledByDefault = "completionsEnabledByDefault"
        static let showAccessoryButton = "showAccessoryButton"
        static let dismissOverlaysOnClick = "dismissOverlaysOnClick"
        static let completionLength = "completionLength"
        static let midlineCompletionsEnabled = "midlineCompletionsEnabled"
        static let emojiSuggestionsEnabled = SettingsKeys.emojiSuggestionsEnabled
        static let suppressOnTypo = "suppressOnTypo"
        static let showSuggestedFixes = "showSuggestedFixes"
        static let trailingSpaceAfterWordAccept = "trailingSpaceAfterWordAccept"
        static let emojiSkinTone = SettingsKeys.emojiSkinTone
        static let emojiGender = SettingsKeys.emojiGender
        static let useScreenshotContext = "useScreenshotContext"
        static let useOCRContext = "useOCRContext"
        static let improveAppearanceFromScreenshot = "improveAppearanceFromScreenshot"
        static let collectTypingHistory = "collectTypingHistory"
        static let personalizeWordChoice = "personalizeWordChoice"
        static let agentNetworkAccess = "agentNetworkAccess"
        static let analyticsEnabled = "analyticsEnabled"
        static let automaticUpdateChecks = "automaticUpdateChecks"
        static let allowBetaUpdates = "allowBetaUpdates"
        static let systemStatsEnabled = "systemStatsEnabled"
        static let statsRefreshInterval = "statsRefreshInterval"
        static let statsSensorsInterval = "statsSensorsInterval"
        static let sensorsHeadlineSensor = "sensorsHeadlineSensor"
        static let mixerEnabled = "mixerEnabled"
        static let mixerIconEnabled = "mixerIconEnabled"
        static let dragSnapEnabled = "dragSnapEnabled"
        static let dragSnapModifier = "dragSnapModifier"
        static let dragSnapEdgeMargin = "dragSnapEdgeMargin"
        static let dragSnapCornerSize = "dragSnapCornerSize"
        static let snapMode = "snapMode"
        static let layoutGap = "layoutGap"
        static let xrayGithubLookups = "xrayGithubLookups"   // #1623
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

    // MARK: Agent Sessions window (#2652 slice 4)

    /// #828: the sidebar sections collapsed in the Agent Sessions window; unset reads as none. #1759: a stored "Sidekicks"
    /// (the title before groups) reads as the Sidekicks group's fold key; the next fold write stores the key instead.
    var agentWindowCollapsedSections: Set<String> {
        Set((store.stringArray(forKey: Key.agentWindowCollapsedSections) ?? [])
            .map { $0 == "Sidekicks" ? AgentSidebar.groupFold(SessionGroup.sidekicksID) : $0 })
    }

    /// OQ-66: Agent Sessions' "Let sessions set the clipboard while you're viewing them"; on when unset.
    var agentWindowClipboardWrites: Bool { store.object(forKey: Key.agentWindowClipboardWrites) as? Bool ?? true }

    /// #895: the Agent Sessions terminal's text size in points, nil when unset (today's 12 x the UI scale). The stored value is
    /// outside data (another build or a hand edit): anything but a finite positive number reads as unset, the rest is clamped
    /// to 8...32 pt.
    static let agentWindowTerminalFontRange = 8.0...32.0
    var agentWindowTerminalFontSize: Double? {
        guard let n = store.object(forKey: Key.agentWindowTerminalFontSize) as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite, n.doubleValue > 0 else { return nil }
        return min(max(n.doubleValue, Self.agentWindowTerminalFontRange.lowerBound), Self.agentWindowTerminalFontRange.upperBound)
    }

    /// #847: the folder the window's last new session or shell started in; unset reads as nil.
    var agentWindowNewSessionFolder: String? { store.string(forKey: Key.agentWindowNewSessionFolder) }

    /// #2526: where a new session or shell starts; unset or unknown reads as the focused session's folder.
    var agentWindowNewSessionStart: AgentNewSession.StartFolder {
        AgentNewSession.StartFolder(rawValue: store.string(forKey: Key.agentWindowNewSessionStart) ?? "") ?? .focused
    }

    /// #2526: This folder's path (Choose…); unset reads as nil (home).
    var agentWindowNewSessionFixedFolder: String? { store.string(forKey: Key.agentWindowNewSessionFixedFolder) }

    /// #831 (8.2): the window's layouts. The blob goes to decode() as read: decode refuses one over its size or nesting
    /// cap, and a corrupt one reads as the default store. Preferences.setAgentWindowLayouts writes it.
    var agentWindowLayouts: PaneLayoutStore { PaneLayoutStore.decode(store.data(forKey: Key.agentWindowLayouts)).store }

    /// #831 (7.2): the Agent Sessions window's sidebar hidden (⌃⌘S); unset reads as shown.
    var agentWindowSidebarHidden: Bool { store.bool(forKey: Key.agentWindowSidebarHidden) }

    /// #1378: the Agent Sessions window's style; unset or unknown reads as Borderless (#1478; a stored choice wins).
    var agentWindowStyle: AgentWindowStyle {
        AgentWindowStyle(rawValue: store.string(forKey: Key.agentWindowStyle) ?? "") ?? .borderless
    }

    /// #2546: the Agent Sessions window reopens on the screen it was last on (the autosave frame as it is); off when unset:
    /// it opens on the screen under the pointer (AgentsWindow.followPointer).
    var agentWindowKeepsLastScreen: Bool { store.object(forKey: Key.agentWindowKeepsLastScreen) as? Bool ?? false }

    /// #1379: the Agent Sessions sidebar's mode; unset or unknown reads as Full.
    var agentSidebarMode: AgentSidebarMode { AgentSidebarMode(rawValue: store.string(forKey: Key.agentSidebarMode) ?? "") ?? .full }

    /// #1378: Borderless's rounded corners; off (square) when unset (#1478; a stored choice wins).
    var agentWindowRoundedCorners: Bool { store.object(forKey: Key.agentWindowRoundedCorners) as? Bool ?? false }

    /// #1456: Agent Sessions' "Terminal colours": "ghostty" (My Ghostty theme) or "prosper"; unset or unknown reads as Prosper.
    var agentTerminalColours: String { store.string(forKey: Key.agentTerminalColours) == "ghostty" ? "ghostty" : "prosper" }

    /// #1923: the Agent Sessions Full sidebar's width in points at UI scale 1.0, nil when unset (the minimum). Outside data:
    /// anything but a finite positive number reads as unset; AgentSidebarWidth clamps the rest.
    var agentSidebarWidth: Double? {
        guard let n = store.object(forKey: Key.agentSidebarWidth) as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite, n.doubleValue > 0 else { return nil }
        return n.doubleValue
    }

    /// #1463: the X-ray tab the person chose last; unset or unknown reads as Tasks (#2145: the first tab, was Prompts).
    /// #2145: a top tab only (migrateXrayTabs moves a stored Questions or Schedules to the bottom pane).
    var xrayLastTab: XrayTab {
        migrateXrayTabs(); return XrayTab(rawValue: store.string(forKey: Key.xrayLastTab) ?? "")?.route.top ?? .tasks
    }

    /// #2145: a last tab of Questions or Schedules (stored before they moved down) becomes the bottom pane's tab, and the
    /// top's Tasks; once, as the value is rewritten. The one write in this reader: the read it belongs to rewrites the
    /// value it reads, in the store it reads (the host's), as Preferences' did in the app's.
    func migrateXrayTabs() {
        guard let raw = store.string(forKey: Key.xrayLastTab), let t = XrayTab(rawValue: raw), let b = XrayBottomTab(t) else { return }
        store.set(b.rawValue, forKey: Key.xrayBottomTab)
        store.set(XrayTab.tasks.rawValue, forKey: Key.xrayLastTab)
    }

    // MARK: The Control folder (#2652 slice 6): ctl's settings table and the settings ctl's commands read

    /// #1808: "Let agents control Prosper". Off makes every state-changing `ctl` command refuse; reads still work.
    /// Absent key → on (operator ruling: allowed by default).
    var agentControlEnabled: Bool { store.object(forKey: Key.agentControlEnabled) as? Bool ?? true }

    /// #2079: "Record performance diagnostics" (PerfRecorder). Off by default.
    var perfDiagnosticsEnabled: Bool { store.bool(forKey: Key.perfDiagnosticsEnabled) }

    /// Login item intent (LaunchAtLogin owns the registration); on when unset.
    var launchAtLogin: Bool {
        if store.object(forKey: Key.launchAtLogin) == nil { return true }
        return store.bool(forKey: Key.launchAtLogin)
    }

    /// The menu-bar status icon; on when unset.
    var showMenuBarIcon: Bool {
        if store.object(forKey: Key.showMenuBarIcon) == nil { return true }
        return store.bool(forKey: Key.showMenuBarIcon)
    }

    /// A temporary Dock icon while a Prosper window is on screen; on when unset.
    var showDockIcon: Bool {
        if store.object(forKey: Key.showDockIcon) == nil { return true }
        return store.bool(forKey: Key.showDockIcon)
    }

    /// Which screen the command runner and Clipboard History open on; unset or unknown reads as the cursor's screen.
    var runnerPlacement: RunnerPlacement { RunnerPlacement(rawValue: store.string(forKey: Key.runnerPlacement) ?? "") ?? .cursorScreen }

    /// Modifier for the numbered quick-select shortcuts; unset or unknown reads as Command.
    var quickSelectModifier: QuickSelectModifier {
        guard let raw = store.string(forKey: Key.quickSelectModifier),
              let value = QuickSelectModifier(rawValue: raw) else { return .command }
        return value
    }

    /// Max retained unpinned clipboard entries; unset reads 500, a stored value is clamped to the history range.
    var clipboardHistoryMaxItems: Int {
        let range = SettingsKeys.Defaults.clipboardHistoryMaxRange
        if store.object(forKey: Key.clipboardHistoryMaxItems) == nil { return SettingsKeys.Defaults.clipboardHistoryMaxItems }
        let v = store.integer(forKey: Key.clipboardHistoryMaxItems)
        return min(max(v, range.lowerBound), range.upperBound)
    }

    /// Clipboard text as completion context; off when unset.
    var useClipboardContext: Bool { store.bool(forKey: Key.useClipboardContext) }

    /// #523 "Live status on iPhone"; on when unset.
    var liveStatusEnabled: Bool { store.object(forKey: Key.liveStatusEnabled) as? Bool ?? true }

    /// Inline autocomplete; off when unset.
    var autocompleteEnabled: Bool {
        if store.object(forKey: Key.autocompleteEnabled) == nil { return false }
        return store.bool(forKey: Key.autocompleteEnabled)
    }

    /// The coding agent; off when unset (opt-in).
    var agentEnabled: Bool {
        if store.object(forKey: Key.agentEnabled) == nil { return false }
        return store.bool(forKey: Key.agentEnabled)
    }

    /// Caps Lock as a hyper key; off when unset (it installs a global hidutil mapping).
    var hyperKeyEnabled: Bool {
        if store.object(forKey: Key.hyperKeyEnabled) == nil { return false }
        return store.bool(forKey: Key.hyperKeyEnabled)
    }

    /// Double-press Command-Q to quit; off when unset.
    var doubleTapQuitEnabled: Bool {
        if store.object(forKey: Key.doubleTapQuitEnabled) == nil { return false }
        return store.bool(forKey: Key.doubleTapQuitEnabled)
    }

    /// F2 renames the Finder selection; off when unset.
    var finderF2RenameEnabled: Bool {
        if store.object(forKey: Key.finderF2RenameEnabled) == nil { return false }
        return store.bool(forKey: Key.finderF2RenameEnabled)
    }

    /// Command-X then Command-V moves Finder files; off when unset.
    var finderCutPasteEnabled: Bool {
        if store.object(forKey: Key.finderCutPasteEnabled) == nil { return false }
        return store.bool(forKey: Key.finderCutPasteEnabled)
    }

    /// Command-V in Finder saves a copied image as a PNG; off when unset.
    var finderPasteImageEnabled: Bool {
        if store.object(forKey: Key.finderPasteImageEnabled) == nil { return false }
        return store.bool(forKey: Key.finderPasteImageEnabled)
    }

    /// #102: the menu-bar icon size; unset or unknown reads as medium.
    var menuBarIconSize: MenuBarIconSize { MenuBarIconSize(rawValue: store.string(forKey: Key.menuBarIconSize) ?? "") ?? .medium }

    /// The UI Size and Transparency ranges a stored value is clamped to.
    static let uiScaleRange: ClosedRange<Double> = 0.7...1.45
    static let uiOpacityRange: ClosedRange<Double> = 0.35...1.0

    /// Global UI size multiplier; unset reads 1.0, a stored value is clamped to uiScaleRange.
    var uiScale: Double {
        // `object(forKey:)` so an unset default reads as 1.0, not 0.0.
        guard store.object(forKey: Key.uiScale) != nil else { return 1.0 }
        return min(max(store.double(forKey: Key.uiScale), Self.uiScaleRange.lowerBound), Self.uiScaleRange.upperBound)
    }

    /// Global window opacity; unset reads 0.9, a stored value is clamped to uiOpacityRange.
    var uiOpacity: Double {
        guard store.object(forKey: Key.uiOpacity) != nil else { return 0.9 }
        return min(max(store.double(forKey: Key.uiOpacity), Self.uiOpacityRange.lowerBound), Self.uiOpacityRange.upperBound)
    }

    /// Frosted-glass window backgrounds; off when unset.
    var uiFrost: Bool { store.bool(forKey: Key.uiFrost) }

    /// Completions on in every app (off: per-app opt-in); on when unset.
    var completionsEnabledByDefault: Bool {
        if store.object(forKey: Key.completionsEnabledByDefault) == nil { return true }
        return store.bool(forKey: Key.completionsEnabledByDefault)
    }

    /// The floating accessory button near the active text field; on when unset.
    var showAccessoryButton: Bool {
        if store.object(forKey: Key.showAccessoryButton) == nil { return true }
        return store.bool(forKey: Key.showAccessoryButton)
    }

    /// A mouse click hides the ghost text and accessory button; on when unset.
    var dismissOverlaysOnClick: Bool {
        if store.object(forKey: Key.dismissOverlaysOnClick) == nil { return true }
        return store.bool(forKey: Key.dismissOverlaysOnClick)
    }

    /// Max length band for inline completions; unset or unknown reads as medium.
    var completionLength: CompletionLength {
        guard let raw = store.string(forKey: Key.completionLength),
              let value = CompletionLength(rawValue: raw) else { return .medium }
        return value
    }

    /// Mid-line completions; on when unset.
    var midlineCompletionsEnabled: Bool {
        if store.object(forKey: Key.midlineCompletionsEnabled) == nil { return true }
        return store.bool(forKey: Key.midlineCompletionsEnabled)
    }

    /// `:name` emoji completions; unset reads the shared catalog's value (on).
    var emojiSuggestionsEnabled: Bool {
        if store.object(forKey: Key.emojiSuggestionsEnabled) == nil { return SettingsKeys.Defaults.emojiSuggestionsEnabled }
        return store.bool(forKey: Key.emojiSuggestionsEnabled)
    }

    /// No completion when a typo is suspected; off when unset.
    var suppressOnTypo: Bool { store.bool(forKey: Key.suppressOnTypo) }

    /// Suspected typos struck through with a fix beside them; on when unset.
    var showSuggestedFixes: Bool {
        if store.object(forKey: Key.showSuggestedFixes) == nil { return true }
        return store.bool(forKey: Key.showSuggestedFixes)
    }

    /// A space after accepting the last word with Tab; off when unset.
    var trailingSpaceAfterWordAccept: Bool { store.bool(forKey: Key.trailingSpaceAfterWordAccept) }

    /// Preferred emoji skin tone; unset or unknown reads the shared catalog's value.
    var emojiSkinTone: EmojiSkinTone {
        guard let raw = store.string(forKey: Key.emojiSkinTone),
              let v = EmojiSkinTone(rawValue: raw) else { return SettingsKeys.Defaults.emojiSkinTone }
        return v
    }

    /// Preferred emoji gender; unset or unknown reads the shared catalog's value.
    var emojiGender: EmojiGender {
        guard let raw = store.string(forKey: Key.emojiGender),
              let v = EmojiGender(rawValue: raw) else { return SettingsKeys.Defaults.emojiGender }
        return v
    }

    /// A screenshot around the caret as model context; on when unset.
    var useScreenshotContext: Bool {
        if store.object(forKey: Key.useScreenshotContext) == nil { return true }
        return store.bool(forKey: Key.useScreenshotContext)
    }

    /// On-screen text (OCR) as model context; on when unset.
    var useOCRContext: Bool {
        if store.object(forKey: Key.useOCRContext) == nil { return true }
        return store.bool(forKey: Key.useOCRContext)
    }

    /// Ghost text colours sampled near the caret; on when unset.
    var improveAppearanceFromScreenshot: Bool {
        if store.object(forKey: Key.improveAppearanceFromScreenshot) == nil { return true }
        return store.bool(forKey: Key.improveAppearanceFromScreenshot)
    }

    /// Accepted completions recorded for personalization; on when unset.
    var collectTypingHistory: Bool {
        if store.object(forKey: Key.collectTypingHistory) == nil { return true }
        return store.bool(forKey: Key.collectTypingHistory)
    }

    /// Word-choice personalization strength (0...1); 0.5 when unset.
    var personalizeWordChoice: Double {
        if store.object(forKey: Key.personalizeWordChoice) == nil { return 0.5 }
        return store.double(forKey: Key.personalizeWordChoice)
    }

    /// The sandboxed coding agent may reach the network; off when unset.
    var agentNetworkAccess: Bool { store.bool(forKey: Key.agentNetworkAccess) }

    /// Anonymous usage analytics; on when unset.
    var analyticsEnabled: Bool {
        if store.object(forKey: Key.analyticsEnabled) == nil { return true }
        return store.bool(forKey: Key.analyticsEnabled)
    }

    /// Automatic update checks; on when unset.
    var automaticUpdateChecks: Bool {
        if store.object(forKey: Key.automaticUpdateChecks) == nil { return true }
        return store.bool(forKey: Key.automaticUpdateChecks)
    }

    /// Beta (pre-release) updates; off when unset.
    var allowBetaUpdates: Bool { store.bool(forKey: Key.allowBetaUpdates) } // absent → false

    /// System Stats; off when unset.
    var systemStatsEnabled: Bool {
        if store.object(forKey: Key.systemStatsEnabled) == nil { return false }
        return store.bool(forKey: Key.systemStatsEnabled)
    }

    /// System Stats' fast sampling period in seconds; 5 when unset (#769), clamped 1...10.
    var statsRefreshInterval: Double {
        let v = store.object(forKey: Key.statsRefreshInterval) as? Double ?? 5.0
        return Swift.min(10, Swift.max(1, v))
    }

    /// System Stats' sensors sampling period in seconds; 10 when unset (#769), clamped 1...10.
    var statsSensorsInterval: Double {
        let v = store.object(forKey: Key.statsSensorsInterval) as? Double ?? 10.0
        return Swift.min(10, Swift.max(1, v))
    }

    /// The temperature sensor pinned as the Sensors headline, by name; nil (auto) when unset.
    var sensorsHeadlineSensor: String? { store.string(forKey: Key.sensorsHeadlineSensor) }

    /// The per-app volume mixer; off when unset.
    var mixerEnabled: Bool {
        if store.object(forKey: Key.mixerEnabled) == nil { return false }
        return store.bool(forKey: Key.mixerEnabled)
    }

    /// The mixer's menu-bar item; on when unset.
    var mixerIconEnabled: Bool {
        if store.object(forKey: Key.mixerIconEnabled) == nil { return true }
        return store.bool(forKey: Key.mixerIconEnabled)
    }

    /// Drag-to-snap; on when unset.
    var dragSnapEnabled: Bool { store.object(forKey: Key.dragSnapEnabled) as? Bool ?? true }

    /// The modifier a drag needs before it snaps; unset or unknown reads as none.
    var dragSnapModifier: DragSnapModifier { DragSnapModifier(rawValue: store.string(forKey: Key.dragSnapModifier) ?? "") ?? .none }

    /// The snap edge margin and corner size ranges (px) a stored value is clamped to.
    static let dragSnapEdgeMarginRange: ClosedRange<Double> = 4...40
    static let dragSnapCornerSizeRange: ClosedRange<Double> = 30...160

    /// How far in from a screen edge (px) the cursor triggers an edge snap; 8 when unset.
    var dragSnapEdgeMargin: CGFloat {
        let v = store.object(forKey: Key.dragSnapEdgeMargin) as? Double ?? 8
        return CGFloat(min(max(v, Self.dragSnapEdgeMarginRange.lowerBound), Self.dragSnapEdgeMarginRange.upperBound))
    }

    /// Side length (px) of the corner squares that snap to quarters; 70 when unset.
    var dragSnapCornerSize: CGFloat {
        let v = store.object(forKey: Key.dragSnapCornerSize) as? Double ?? 70
        return CGFloat(min(max(v, Self.dragSnapCornerSizeRange.lowerBound), Self.dragSnapCornerSizeRange.upperBound))
    }

    /// Drag-to-snap behaviour; unset or unknown reads as edges.
    var snapMode: SnapMode { SnapMode(rawValue: store.string(forKey: Key.snapMode) ?? "") ?? .edges }

    /// The layout gap range (px) a stored value is clamped to.
    static let layoutGapRange: ClosedRange<Double> = 0...40

    /// Breathing room (px) between layout zones and the screen edge; 8 when unset.
    var layoutGap: CGFloat {
        let v = store.object(forKey: Key.layoutGap) as? Double ?? 8
        return CGFloat(min(max(v, Self.layoutGapRange.lowerBound), Self.layoutGapRange.upperBound))
    }

    /// #1623: X-ray ref reads may look issues and pull requests up through gh; on unless set off.
    var xrayGithubLookups: Bool { store.object(forKey: Key.xrayGithubLookups) as? Bool ?? true }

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
