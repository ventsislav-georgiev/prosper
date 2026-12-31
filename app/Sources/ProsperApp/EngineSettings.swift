import Foundation
import ProsperEngineKernel
import ProsperCore

/// #2652: the engine's typed setting reads. #2681 (docs/prosper-as-library.md section 3 step 5): the store itself (the
/// struct, `current` and the key names) is in the kernel, ProsperEngineKernel/EngineSettingsStore.swift. These reads
/// stay here because their value types (MCPServer, HookRule, SessionGroup, PaneLayoutStore, XrayTab, RunnerPlacement,
/// QuickSelectModifier and more) are ProsperApp types.
extension EngineSettings {
    /// #1997 agentIslandCodexCommand: #2644 moved to the kernel (EngineSettingsStore.swift), which the pool reads.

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

    // #2690: isolateRemoteSessions and sessionBackendPath are ProsperDCH's reads (DchBackends.swift), which DchCommand
    // and SessionBackends make.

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

    /// #3312: each group's name by id in the dch config Prosper last wrote (any thread); unset reads none.
    var agentIslandDchGroupNames: [String: String] {
        store.dictionary(forKey: Key.agentIslandDchGroupNames) as? [String: String] ?? [:]
    }

    /// #3384: the same with the steps begun and not ended (any thread); unset reads none.
    var agentIslandDchGroupPlaces: DchGroupRename.Places {
        .init(names: agentIslandDchGroupNames, tried: store.dictionary(forKey: Key.agentIslandDchGroupTried) as? [String: String] ?? [:])
    }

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
    /// #3364: whether the person ever set them; until then another Mac's groups turn them on (AgentIslandController.groupTabsOn).
    var agentIslandSidekickTabsStored: Bool { store.object(forKey: Key.agentIslandSidekickTabs) != nil }

    /// #2106: Hide empty groups; off when unset.
    var agentIslandHideEmptyGroups: Bool { store.bool(forKey: Key.agentIslandHideEmptyGroups) }

    /// #2790: the preview switch: Agent Sessions draws a block under its agent; off when unset.
    var agentBlocks: Bool { store.bool(forKey: Key.agentBlocks) }

    /// #606: what New session runs, as typed; "" = unset (inferred, else claude).
    var agentIslandNewSessionCommand: String { store.string(forKey: Key.agentIslandNewSessionCommand) ?? "" }

    /// #751: Always allow permission prompts; off when unset.
    var agentIslandAutoAllow: Bool { store.bool(forKey: Key.agentIslandAutoAllow) }

    /// #1452: the island's inks follow the theme; off when unset.
    var agentIslandFollowsTheme: Bool { store.bool(forKey: Key.agentIslandFollowsTheme) }

    /// #1552: the island's plan usage line; on when unset.
    var agentIslandShowPlanUsage: Bool { store.object(forKey: Key.agentIslandShowPlanUsage) as? Bool ?? true }

    /// #3300: the island shows the sessions of other Macs; on when unset.
    var agentIslandOtherMacs: Bool { store.object(forKey: Key.agentIslandOtherMacs) as? Bool ?? true }
    /// #3300: another Mac was listed on this one at least once.
    var agentIslandOtherMacListed: Bool { store.bool(forKey: Key.agentIslandOtherMacListed) }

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

    /// #1808 agentControlEnabled: #2646 moved to the kernel (EngineSettingsStore.swift), which ProsperControl reads.

    /// #2079: "Record performance diagnostics" (PerfRecorder). Off by default.
    var perfDiagnosticsEnabled: Bool { store.bool(forKey: Key.perfDiagnosticsEnabled) }

    /// #3353: "Show a card for each change" (ControlChanges.record). On when unset; ctl cannot set it.
    var agentChangeCards: Bool { store.object(forKey: Key.agentChangeCards) as? Bool ?? true }

    /// #2791: "Browser pane for Claude": web.* and its panes (AgentWebPages). Off by default; ctl cannot set it.
    var agentBrowserPane: Bool { store.bool(forKey: Key.agentBrowserPane) }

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

    /// #2701 clipboardHistoryMaxItems: moved to ProsperClipboard (ClipboardServices.swift), which the store's cap reads.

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

    /// #3440: the item of the Process Inspector in the menu bar; off until the person turns it on.
    var processInspectorMenuBar: Bool { store.object(forKey: Key.processInspectorMenuBar) as? Bool ?? false }

    /// #3229: the engine of Search Online in the Process Inspector; unset or unknown reads as DuckDuckGo.
    var processInspectorSearchEngine: ProcessSearchEngine {
        ProcessSearchEngine(rawValue: store.string(forKey: Key.processInspectorSearchEngine) ?? "") ?? .usual
    }

    /// The layout gap range (px) a stored value is clamped to.
    static let layoutGapRange: ClosedRange<Double> = 0...40

    /// Breathing room (px) between layout zones and the screen edge; 8 when unset.
    var layoutGap: CGFloat {
        let v = store.object(forKey: Key.layoutGap) as? Double ?? 8
        return CGFloat(min(max(v, Self.layoutGapRange.lowerBound), Self.layoutGapRange.upperBound))
    }

    // #2757 (D6): xrayGithubLookups is the kernel's (EngineSettingsStore.swift), so the engine's xray.ref reads it.

    // MARK: The X-ray drawer (#2652 slice 5: AgentWindow/Xray*.swift)

    /// #2041: the X-ray drawer and its cards follow the theme; off when unset, the Agent Island's dark look.
    var xrayFollowsTheme: Bool { store.bool(forKey: Key.xrayFollowsTheme) }

    /// #1815: X-ray's Prompts hides other agent sessions' messages; on unless set off.
    var xrayHideAgentMessages: Bool { store.object(forKey: Key.xrayHideAgentMessages) as? Bool ?? true }

    /// #2055: the X-ray drawer docks beside the terminal, which makes room for it; on unless set off (off: over it, #1351).
    var xrayDocked: Bool { store.object(forKey: Key.xrayDocked) as? Bool ?? true }

    /// #2457: where the X-ray drawer sits; right (the default, #2055's docked or over) unless set to another case.
    var xrayPlacement: XrayPlacement { XrayPlacement(rawValue: store.string(forKey: Key.xrayPlacement) ?? "") ?? .right }

    /// #2483: where one band sits: its own key while set, else xrayPlacement (both bands' value: a Mac from before #2483
    /// keeps its drawer where it was, both bands together). An unknown value reads as unset.
    func xrayBandPlacement(_ band: XrayBand) -> XrayPlacement {
        store.string(forKey: band == .top ? Key.xrayPlacementTop : Key.xrayPlacementBottom).flatMap(XrayPlacement.init(rawValue:))
            ?? xrayPlacement
    }

    /// #2457: the drawer band hidden from the header's menu; nil (both shown) unless set to a case.
    var xrayHiddenBand: XrayBand? { store.string(forKey: Key.xrayHiddenBand).flatMap(XrayBand.init(rawValue:)) }

    /// #2457: the sidebar dock's height as a fraction of the sidebar, nil when unset (the default 1/3). Outside data:
    /// anything but a finite number reads as unset; the dock clamps the rest (XraySidebarDock.height).
    var xraySidebarFraction: Double? { splitFraction(Key.xraySidebarFraction) }

    /// #2458: the pane area's bottom dock's height as a fraction of the pane area, nil when unset (the default 1/3); read
    /// and clamped as xraySidebarFraction (XraySplit.height).
    var xrayDockBottomFraction: Double? { splitFraction(Key.xrayDockBottomFraction) }

    /// #2521: a band's Quake height as a fraction of the pane's height, nil when unset (the default 40%); read and clamped
    /// as xraySidebarFraction (XraySplit.height).
    func xrayQuakeFraction(_ band: XrayBand) -> Double? {
        splitFraction(band == .top ? Key.xrayQuakeFractionTop : Key.xrayQuakeFractionBottom)
    }

    /// #2458: an XraySplit's stored fraction: anything but a finite number (a Bool, a string) reads as unset.
    private func splitFraction(_ key: String) -> Double? {
        guard let n = store.object(forKey: key) as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    /// #2263: the X-ray drawer is open or closed for the whole Agent Sessions window, whichever session it shows. Unset (the
    /// first read after #2263): seeded from the dropped "open with new sessions" setting (on unless set off, #2144), and that
    /// key and #2239's per-session store are removed, once. Like migrateXrayTabs, the seed writes the store it reads (the
    /// host's), as Preferences' getter did in the app's.
    var xrayDrawerOpen: Bool {
        if let v = store.object(forKey: Key.xrayDrawerOpen) as? Bool { return v }
        let v = store.object(forKey: Key.xrayOpenWithNewSessions) as? Bool ?? true
        store.set(v, forKey: Key.xrayDrawerOpen)
        store.removeObject(forKey: Key.xrayOpenWithNewSessions)
        store.removeObject(forKey: Key.xrayRemembered)
        return v
    }

    /// #1473: the X-ray drawer's width in points at UI scale 1.0, nil when unset (the default). Outside data (another build
    /// or a hand edit): anything but a finite positive number reads as unset; the drawer clamps the rest.
    var xrayDrawerWidth: Double? { drawerWidth(Key.xrayDrawerWidth) }

    /// #2486: one band's drawer width: the top's is xrayDrawerWidth; the bottom's its own key while set, else the top's
    /// (a Mac from before #2486 keeps one width). Read as xrayDrawerWidth (outside data checked); nil when unset.
    func xrayBandWidth(_ band: XrayBand) -> Double? {
        band == .top ? xrayDrawerWidth : drawerWidth(Key.xrayDrawerWidthBottom) ?? xrayDrawerWidth
    }

    /// #2486: the band's own width is stored (the top's: xrayDrawerWidth; the bottom's: its own key, a valid value).
    func xrayBandWidthSet(_ band: XrayBand) -> Bool {
        drawerWidth(band == .top ? Key.xrayDrawerWidth : Key.xrayDrawerWidthBottom) != nil
    }

    /// #1473: a stored drawer width: anything but a finite positive number (a Bool, a string) reads as unset.
    private func drawerWidth(_ key: String) -> Double? {
        guard let n = store.object(forKey: key) as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite, n.doubleValue > 0 else { return nil }
        return n.doubleValue
    }

    /// #2066: the drawer's bottom pane height as a fraction of the drawer, nil when unset (the default 0.4). Outside data:
    /// anything but a finite number reads as unset; a number is clamped to 0...1 (0: folded to its strip).
    var xrayBottomFraction: Double? {
        guard let n = store.object(forKey: Key.xrayBottomFraction) as? NSNumber,
              CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return min(max(n.doubleValue, 0), 1)
    }

    /// #2332: the drawer's top half folded to its tab strip; false unless set to a Bool true.
    var xrayTopCollapsed: Bool { store.object(forKey: Key.xrayTopCollapsed) as? Bool ?? false }

    /// #2066: the bottom pane's chosen tab (#2145: PRs unless set, also for any other value; migrateXrayTabs first).
    var xrayBottomTab: XrayBottomTab {
        migrateXrayTabs(); return XrayBottomTab(rawValue: store.string(forKey: Key.xrayBottomTab) ?? "") ?? .prs
    }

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
