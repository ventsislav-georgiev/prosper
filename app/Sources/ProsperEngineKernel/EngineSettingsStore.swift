import Foundation
import ProsperCore

/// #2652 (docs/prosper-as-library.md section 2.4, step 1c): the engine's settings reader. The engine folders read a
/// setting here, from the host's store (`EngineHost.current.defaults`), instead of through a `Preferences.<accessor>`,
/// which reads the app's own store. Prosper's host passes Preferences.defaults, so every read returns what it did before.
///
/// One source per setting: the key name and the read rule (the value when the key is unset) live here, and the
/// Preferences accessor for the same setting reads through this type and keeps only its setter (trim, remove when
/// empty). Each engine folder's slice adds the settings it reads; EngineHostTests.testNoEngineFolderUsesAPreferencesAccessor
/// holds every engine folder to its named write sites (all moved since slice 5, the AgentWindow folder's X-ray files).
/// Writes stay on Preferences: the guard lists the engine's few write sites by name.
///
/// #2681 (section 3 step 5): the kernel's settings store, moved from ProsperApp/EngineSettings.swift. Foundation and
/// ProsperCore's SettingsKeys only. The typed reads whose value types are ProsperApp's stay there, as an extension.
package struct EngineSettings {
    /// The store read. Not Sendable (UserDefaults is not marked so); build one where it is read.
    package let store: UserDefaults

    package init(store: UserDefaults) { self.store = store }

    /// The host's store, read when asked: a host that swaps `EngineHost.current.defaults` is seen by the next read.
    package static var current: EngineSettings { EngineSettings(store: EngineHost.current.defaults) }

    /// The key names, the same strings Preferences' accessors used before #2652.
    package enum Key {
        package static let agentIslandCodexCommand = "agentIslandCodexCommand"   // #1997
        // #2652 slice 2: the Server, Harness and SessionBackend folders' settings.
        package static let agentModel = "agentModel"
        package static let agentPersona = "agentPersona"
        package static let agentMCPServers = "agentMCPServers"
        package static let agentHooks = "agentHooks"
        package static let agentWritableRoots = "agentWritableRoots"
        package static let agentTemperature = "agentTemperature"
        package static let agentTopP = "agentTopP"
        package static let remoteTerminalEnabled = "remoteTerminalEnabled"
        package static let isolateRemoteSessions = "isolateRemoteSessions"
        package static let sessionBackendPath = "sessionBackendPath"   // #2494
        package static let clipboardHistoryEnabled = SettingsKeys.clipboardHistoryEnabled
        package static let clipboardSyncWithPhone = "clipboardSyncWithPhone"   // #617
        package static let runCommandsFromPhone = "runCommandsFromPhone"   // #619
        package static let remoteAllowWhenTailscaleDown = "remoteAllowWhenTailscaleDown"   // #777
        package static let agentIslandDefaultModel = "agentIslandDefaultModel"   // #1228
        package static let agentIslandDefaultEffort = "agentIslandDefaultEffort"   // #1454
        package static let agentIslandSidekickPattern = "agentIslandSidekickPattern"   // #571
        package static let agentIslandSidekickPatternUpdated = "agentIslandSidekickPatternUpdated"   // #760
        package static let agentIslandSessionGroups = "agentIslandSessionGroups"   // #1757
        package static let agentIslandSessionGroupsUpdated = "agentIslandSessionGroupsUpdated"   // #1756
        package static let agentIslandSessionGroupAutoColors = "agentIslandSessionGroupAutoColors"   // #2061
        // #2652 slice 3: the AgentIsland folder's settings.
        package static let agentIslandSessions = "agentIslandSessions"   // #474
        package static let agentIslandClick = "agentIslandClick"   // #500
        package static let agentIslandTerminal = "agentIslandTerminal"   // #500
        package static let agentIslandShowAgents = "agentIslandShowAgents"   // #534
        package static let agentIslandShowShells = "agentIslandShowShells"   // #1558
        package static let agentIslandShowQuestions = "agentIslandShowQuestions"   // #2138
        package static let agentIslandShowOpenPRs = "agentIslandShowOpenPRs"
        package static let agentIslandShowMerged = "agentIslandShowMerged"
        package static let agentIslandShowModel = "agentIslandShowModel"   // #1455
        package static let agentIslandShowEffort = "agentIslandShowEffort"
        package static let agentIslandShowState = "agentIslandShowState"
        package static let agentIslandShowAge = "agentIslandShowAge"
        package static let agentIslandShowShortcut = "agentIslandShowShortcut"
        package static let agentIslandSort = "agentIslandSort"   // #571
        package static let agentIslandSidekickTabs = "agentIslandSidekickTabs"   // #571
        package static let agentIslandHideEmptyGroups = "agentIslandHideEmptyGroups"   // #2106
        package static let agentBlocks = "agentBlocks"   // #2790
        package static let agentIslandDchGroupsAdoptChecked = "agentIslandDchGroupsAdoptChecked"   // #1788
        package static let agentIslandDchGroupNames = "agentIslandDchGroupNames"   // #3312
        package static let agentIslandDchGroupTried = "agentIslandDchGroupTried"   // #3384
        package static let agentIslandNewSessionCommand = "agentIslandNewSessionCommand"   // #606
        package static let agentIslandAutoAllow = "agentIslandAutoAllow"   // #751
        package static let agentIslandFollowsTheme = "agentIslandFollowsTheme"   // #1452
        package static let agentIslandShowPlanUsage = "agentIslandShowPlanUsage"   // #1552
        package static let agentIslandOtherMacs = "agentIslandOtherMacs"   // #3300
        package static let agentIslandOtherMacListed = "agentIslandOtherMacListed"   // #3300
        // #2652 slice 4: the AgentWindow folder's settings (its Xray files are slice 5's).
        package static let agentWindowCollapsedSections = "agentWindowCollapsedSections"   // #828
        package static let agentWindowClipboardWrites = "agentWindowClipboardWrites"   // OQ-66
        package static let agentWindowTerminalFontSize = "agentWindowTerminalFontSize"   // #895
        package static let agentWindowNewSessionFolder = "agentWindowNewSessionFolder"   // #847
        package static let agentWindowNewSessionStart = "agentWindowNewSessionStart"   // #2526
        package static let agentWindowNewSessionFixedFolder = "agentWindowNewSessionFixedFolder"   // #2526
        package static let agentWindowLayouts = "agentWindowLayouts"   // #831
        package static let agentWindowSidebarHidden = "agentWindowSidebarHidden"   // #831
        package static let agentWindowStyle = "agentWindowStyle"   // #1378
        package static let agentWindowRoundedCorners = "agentWindowRoundedCorners"   // #1378
        package static let agentWindowKeepsLastScreen = "agentWindowKeepsLastScreen"   // #2546
        package static let agentSidebarMode = "agentSidebarMode"   // #1379
        package static let agentSidebarWidth = "agentSidebarWidth"   // #1923
        package static let agentTerminalColours = "agentTerminalColours"   // #1456
        package static let xrayLastTab = "xrayLastTab"   // #1463
        package static let xrayBottomTab = "xrayBottomTab"   // #2145: written by xrayLastTab's migration
        // #2652 slice 6: the Control folder's settings (ctl's settings table, its agent-control gate, perf, sensors, X-ray).
        package static let agentControlEnabled = "agentControlEnabled"   // #1808
        package static let perfDiagnosticsEnabled = "perfDiagnosticsEnabled"   // #2079
        package static let agentChangeCards = "agentChangeCards"   // #3353
        package static let agentBrowserPane = "agentBrowserPane"   // #2791
        package static let phoneSignIn = "phoneSignIn"   // #3253
        package static let phoneSignInLimits = "phoneSignInLimits"   // #3253: times and counts, no setting
        package static let launchAtLogin = "launchAtLogin"
        package static let showMenuBarIcon = "showMenuBarIcon"
        package static let showDockIcon = "showDockIcon"
        package static let runnerPlacement = "runnerPlacement"
        package static let quickSelectModifier = "quickSelectModifier"
        package static let clipboardHistoryMaxItems = SettingsKeys.clipboardHistoryMaxItems
        package static let useClipboardContext = "useClipboardContext"
        package static let liveStatusEnabled = "liveStatusEnabled"   // #523
        package static let autocompleteEnabled = "autocompleteEnabled"
        package static let agentEnabled = "agentEnabled"
        package static let hyperKeyEnabled = "hyperKeyEnabled"
        package static let doubleTapQuitEnabled = "doubleTapQuitEnabled"
        package static let finderF2RenameEnabled = "finderF2RenameEnabled"
        package static let finderCutPasteEnabled = "finderCutPasteEnabled"
        package static let finderPasteImageEnabled = "finderPasteImageEnabled"
        package static let menuBarIconSize = "menuBarIconSize"
        package static let uiScale = "prosper.uiScale"
        package static let uiOpacity = "prosper.uiOpacity"
        package static let uiFrost = "prosper.uiFrost"
        package static let completionsEnabledByDefault = "completionsEnabledByDefault"
        package static let showAccessoryButton = "showAccessoryButton"
        package static let dismissOverlaysOnClick = "dismissOverlaysOnClick"
        package static let completionLength = "completionLength"
        package static let midlineCompletionsEnabled = "midlineCompletionsEnabled"
        package static let emojiSuggestionsEnabled = SettingsKeys.emojiSuggestionsEnabled
        package static let suppressOnTypo = "suppressOnTypo"
        package static let showSuggestedFixes = "showSuggestedFixes"
        package static let trailingSpaceAfterWordAccept = "trailingSpaceAfterWordAccept"
        package static let emojiSkinTone = SettingsKeys.emojiSkinTone
        package static let emojiGender = SettingsKeys.emojiGender
        package static let useScreenshotContext = "useScreenshotContext"
        package static let useOCRContext = "useOCRContext"
        package static let improveAppearanceFromScreenshot = "improveAppearanceFromScreenshot"
        package static let collectTypingHistory = "collectTypingHistory"
        package static let personalizeWordChoice = "personalizeWordChoice"
        package static let agentNetworkAccess = "agentNetworkAccess"
        package static let analyticsEnabled = "analyticsEnabled"
        package static let automaticUpdateChecks = "automaticUpdateChecks"
        package static let allowBetaUpdates = "allowBetaUpdates"
        package static let systemStatsEnabled = "systemStatsEnabled"
        package static let statsRefreshInterval = "statsRefreshInterval"
        package static let statsSensorsInterval = "statsSensorsInterval"
        package static let sensorsHeadlineSensor = "sensorsHeadlineSensor"
        package static let mixerEnabled = "mixerEnabled"
        package static let mixerIconEnabled = "mixerIconEnabled"
        package static let dragSnapEnabled = "dragSnapEnabled"
        package static let dragSnapModifier = "dragSnapModifier"
        package static let dragSnapEdgeMargin = "dragSnapEdgeMargin"
        package static let dragSnapCornerSize = "dragSnapCornerSize"
        package static let snapMode = "snapMode"
        package static let layoutGap = "layoutGap"
        package static let processInspectorSearchEngine = "processInspectorSearchEngine"   // #3229
        package static let processInspectorMenuBar = "processInspectorMenuBar"   // #3440
        package static let xrayGithubLookups = "xrayGithubLookups"   // #1623
        // #2652 slice 5: the AgentWindow folder's X-ray files' settings (the drawer's look, placement, sizes and folds).
        package static let xrayFollowsTheme = "xrayFollowsTheme"   // #2041
        package static let xrayHideAgentMessages = "xrayHideAgentMessages"   // #1815
        package static let xrayDocked = "xrayDocked"   // #2055
        package static let xrayPlacement = "xrayPlacement"   // #2457
        package static let xrayPlacementTop = "xrayPlacementTop"   // #2483
        package static let xrayPlacementBottom = "xrayPlacementBottom"   // #2483
        package static let xrayHiddenBand = "xrayHiddenBand"   // #2457
        package static let xraySidebarFraction = "xraySidebarFraction"   // #2457
        package static let xrayDockBottomFraction = "xrayDockBottomFraction"   // #2458
        package static let xrayQuakeFractionTop = "xrayQuakeFractionTop"   // #2521
        package static let xrayQuakeFractionBottom = "xrayQuakeFractionBottom"   // #2521
        package static let xrayDrawerOpen = "xrayDrawerOpen"   // #2263
        package static let xrayOpenWithNewSessions = "xrayOpenWithNewSessions"   // #2263: read once by xrayDrawerOpen's seed
        package static let xrayRemembered = "xrayRemembered"   // #2263: removed by xrayDrawerOpen's seed
        package static let xrayDrawerWidth = "xrayDrawerWidth"   // #1473
        package static let xrayDrawerWidthBottom = "xrayDrawerWidthBottom"   // #2486
        package static let xrayBottomFraction = "xrayBottomFraction"   // #2066
        package static let xrayTopCollapsed = "xrayTopCollapsed"   // #2332
    }
}

extension EngineSettings {
    /// #1997: the Codex command words the New session form, sessions.new agent codex and the pool's Codex login run,
    /// as stored (trimmed by Preferences' setter). "" = unset: the caller runs plain `codex`.
    /// #2644: here (a String read) so the account pool component reads it without the app.
    package var agentIslandCodexCommand: String { store.string(forKey: Key.agentIslandCodexCommand) ?? "" }

    /// #1808: "Let agents control Prosper". Off makes every state-changing `ctl` command refuse; reads still work.
    /// Absent key → on (operator ruling: allowed by default).
    /// #2646: here (a Bool read) so ProsperControl's registry checks it without the app.
    package var agentControlEnabled: Bool { store.object(forKey: Key.agentControlEnabled) as? Bool ?? true }

    /// #3253: whether an agent may ask the phone for a sign-in. Off unless set. It counts only with a confirmed iPhone (#3255).
    /// Here so ProsperWebBlock reads it without the app.
    package var phoneSignIn: Bool { store.bool(forKey: Key.phoneSignIn) }

    /// #1623: X-ray ref reads may look issues and pull requests up through gh; on unless set off.
    /// #2757 (D6): here (a Bool read) so the engine's xray.ref reads it without the app.
    package var xrayGithubLookups: Bool { store.object(forKey: Key.xrayGithubLookups) as? Bool ?? true }
}
