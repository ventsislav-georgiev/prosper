import ProsperSnippets
import ProsperClipboard
import Foundation
import ProsperDCH
import ProsperEngineKernel
import os
import AppKit
import ProsperCore
import ProsperShortcuts

/// Max length band for inline completions, mapped to a token budget.
enum CompletionLength: String, CaseIterable {
    case short
    case medium
    case long

    /// Target number of words to generate. The inline suggestion is accepted
    /// word-by-word (Tab), so a shorter target shows up faster and the user walks
    /// through it; this is the primary latency lever (decode cost is ~linear in
    /// tokens). The word cap is enforced during streaming in `MLXEngine`.
    var maxWords: Int {
        switch self {
        case .short: return 3   // next 1-3 words
        case .medium: return 5  // next 3-5 words
        case .long: return 7    // next 5-7 words
        }
    }

    /// Hard ceiling on generated tokens — a safety bound above the expected word
    /// count (tokens != words). The word cap is the real limiter; this just caps
    /// the worst case if a "word" runs long or no boundary is hit.
    var maxTokens: Int {
        switch self {
        case .short: return 24
        case .medium: return 48
        case .long: return 72
        }
    }

    var title: String {
        switch self {
        case .short: return "Short (1-3 words)"
        case .medium: return "Medium (3-5 words)"
        case .long: return "Long (5-7 words)"
        }
    }
}

/// Modifier key for the numbered quick-select shortcuts — clipboard history
/// rows (⌘1…⌘0) and the top runner results (⌘1…⌘5). User-configurable.
enum QuickSelectModifier: String, CaseIterable {
    case command
    case control

    var glyph: String { self == .command ? "\u{2318}" : "\u{2303}" }   // ⌘ / ⌃
    var title: String { self == .command ? "Command (⌘)" : "Control (⌃)" }
}

/// Pure, keyboard-layout-coupled mapping for the numbered quick-select shortcuts.
/// Lives here (not in the AppKit panels) so it is unit-testable without an event
/// loop, and so the clipboard panel (⌘1…⌘0) and the runner (⌘1…⌘5) share ONE
/// keycode table instead of duplicating it. Hot path: called once per keyDown
/// while a panel is open — keep it a branch-only switch (no allocation, no I/O).
enum QuickSelect {
    /// How many of the top runner results get a numbered shortcut + badge. The
    /// handler guard and both badge views read this so they can't drift apart.
    /// (The clipboard panel exposes all ten visible slots and caps in `visibleSlots`.)
    static let runnerTopCount = 5

    /// ANSI US top-row digit key codes → 0-based slot: 1→0 … 9→8, 0→9.
    /// Returns nil for non-digit keys. Callers cap the range (clipboard keeps all
    /// ten; the runner ignores slots ≥ 5).
    static func slot(forKeyCode keyCode: UInt16) -> Int? {
        switch keyCode {
        case 18: return 0  // 1
        case 19: return 1  // 2
        case 20: return 2  // 3
        case 21: return 3  // 4
        case 23: return 4  // 5
        case 22: return 5  // 6
        case 26: return 6  // 7
        case 28: return 7  // 8
        case 25: return 8  // 9
        case 29: return 9  // 0
        default: return nil
        }
    }

    /// True when `flags` carry exactly `expected` among the real modifiers
    /// (command/control/option/shift) — so ⌘1 matches but ⌘⌥1 does not — while
    /// ignoring Caps Lock / fn / numeric-pad bits (those must not block the
    /// shortcut). Used by both panels' keyDown paths.
    static func modifierMatches(_ flags: NSEvent.ModifierFlags,
                                expected: NSEvent.ModifierFlags) -> Bool {
        flags.intersection([.command, .control, .option, .shift]) == expected
    }
}

// EmojiSkinTone / EmojiGender live in ProsperCore's Emoji.swift (#2557).

/// Selected menu-bar icon source (Settings → Appearance → Menu Bar Icon).
/// `.vulcan` (#102) is the default for an absent/unrecognized stored value —
/// `.sfSymbol` and the Vulcan `.emoji` preset render as a TEMPLATE image,
/// auto-tinting white-on-dark / dark-on-light like every built-in status
/// item; any OTHER custom `.emoji` renders full color instead (a colored
/// glyph collapses to a solid silhouette under template tinting — see
/// `MenuBarController.templateImage()` for the actual rendering, kept out of
/// this file so this enum stays AppKit-free and headlessly testable).
/// `.prosper` (the bundled/theme icon, full color) is still explicitly
/// selectable and still round-trips — it's just no longer what an absent
/// stored value falls back to.
enum MenuBarIconChoice: Equatable, Hashable {
    case prosper
    case sfSymbol(String)
    case emoji(String)

    /// A handful of tasteful, distinct SF Symbols for the "macOS-native" row.
    static let sfSymbolOptions: [String] = ["sparkles", "bolt.fill", "command", "terminal", "cpu"]

    /// One hand, vulcan salute — the "matches native coloring" preset the user
    /// asked for by name. #102: promoted to THE default (absent/unrecognized
    /// stored value falls back here — see `init(stored:)`), same as picking
    /// this swatch explicitly; still just another selectable `.emoji` otherwise.
    static let vulcanEmoji = "\u{1F596}"
    static let vulcan = MenuBarIconChoice.emoji(vulcanEmoji)

    private static let sfPrefix = "sf:"
    private static let emojiPrefix = "emoji:"
    private static let prosperStored = "prosper"

    /// Round-trips through `UserDefaults` as a single plain string — no JSON,
    /// same "one key, encoded string" idiom as `dragSnapStyle`/`runnerPlacement`.
    var stored: String {
        switch self {
        case .prosper: return Self.prosperStored
        case .sfSymbol(let name): return Self.sfPrefix + name
        case .emoji(let value): return Self.emojiPrefix + value
        }
    }

    /// #102: an absent key reads as `""` (see `Preferences.menuBarIconChoice`),
    /// and any string that isn't one of the three recognized encodings
    /// (`"prosper"`, `sf:`-prefixed, `emoji:`-prefixed) is garbage — both fall
    /// back to `.vulcan`, the new default, matching exactly what
    /// `ThemeStore.setMenuBarIconChoice(.vulcan)` persists when the user
    /// clicks the Vulcan swatch. `"prosper"` is checked explicitly (not just
    /// swallowed by the fallback) so an EXPLICIT `.prosper` choice still
    /// round-trips instead of silently becoming Vulcan.
    init(stored: String) {
        if let name = stored.droppingPrefix(Self.sfPrefix) {
            self = .sfSymbol(name)
        } else if let value = stored.droppingPrefix(Self.emojiPrefix) {
            self = .emoji(value)
        } else if stored == Self.prosperStored {
            self = .prosper
        } else {
            self = .vulcan
        }
    }

    /// Loosely: exactly one grapheme cluster carrying Unicode's `isEmoji`
    /// property, excluding bare ASCII (digits/`#`/`*` satisfy `isEmoji` too —
    /// they're valid in keycap sequences — but typed alone they're just a
    /// digit, not a picture). A pure heuristic, not a full emoji-grammar
    /// parser, matching what someone actually pastes/types into the field;
    /// anything else is graceful-fallback garbage (see `templateImage()`).
    static func isValidEmoji(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, let only = trimmed.first, !only.isASCII else { return false }
        return only.unicodeScalars.contains { $0.properties.isEmoji }
    }
}

/// Selected menu-bar icon SIZE (Settings → Appearance → Menu Bar Icon).
/// `.medium` (#102) is the default for an absent/unrecognized stored value.
/// `.large` still resolves to the fixed `NSStatusBar.system.thickness` sizing
/// exactly (today's pre-#092 sizing, byte-identical) and is still explicitly
/// selectable — it's just no longer what an absent stored value falls back
/// to. The point-size mapping lives on this enum in `MenuBarController.swift`
/// (needs no AppKit types, but keeping rendering concerns together matches
/// `MenuBarIconChoice`'s split of "pure enum here, rendering there").
enum MenuBarIconSize: String, CaseIterable {
    case small, medium, large

    var title: String {
        switch self {
        case .small: return "Small"
        case .medium: return "Medium"
        case .large: return "Large"
        }
    }
}

private extension String {
    func droppingPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}

/// Centralized UserDefaults-backed preferences.
enum Preferences {
    /// The app's one UserDefaults store; every ProsperApp `.standard` reader goes through it.
    /// Under XCTest it is an in-memory per-process store named `scratchSuitePath` instead of the
    /// real `com.apple.dt.xctest.tool` domain, so a test run never writes the user's real
    /// defaults, two concurrent `swift test` runs never share state, and no write goes through
    /// CFPreferences (#535, see `XCTestDefaults`).
    /// #2643: AppDefaults.store (ProsperEngineKernel), the same store EngineHost defaults to.
    nonisolated(unsafe) static let defaults: UserDefaults = AppDefaults.store

    /// The XCTest store's name (#535: no plist is written there any more). In the small
    /// `prosper-test-defaults` dir (no longer shared with the tests' `scratchDefaults`, which is in memory), not
    /// the $TMPDIR root: a path suite rewrites its plist synchronously on every `set` (temp
    /// file + rename beside it), on every keystroke via `AnalyticsStore.bumpUsage`. A create or
    /// rename in the root measured 30-100 ms on 2026-10-10 with ~2.1M entries there; QA #120's
    /// search-budget regression did not reproduce with this path reverted to the root on
    /// 2026-10-10, so that cost is not a confirmed cause. The subdirectory keeps the suite
    /// independent of the root's state either way (#339).
    static let scratchSuitePath: String = AppDefaults.scratchSuitePath

    private enum Keys {
        static let autocompleteEnabled = EngineSettings.Key.autocompleteEnabled
        static let agentEnabled = EngineSettings.Key.agentEnabled
        static let systemStatsEnabled = EngineSettings.Key.systemStatsEnabled
        static let mixerEnabled = EngineSettings.Key.mixerEnabled
        static let mixerIconEnabled = EngineSettings.Key.mixerIconEnabled
        static let mixerPreferredInputDevice = "mixerPreferredInputDevice"
        static let doubleTapQuitEnabled = EngineSettings.Key.doubleTapQuitEnabled
        static let finderF2RenameEnabled = EngineSettings.Key.finderF2RenameEnabled
        static let finderCutPasteEnabled = EngineSettings.Key.finderCutPasteEnabled
        static let finderPasteImageEnabled = EngineSettings.Key.finderPasteImageEnabled
        static let hyperKeyEnabled = EngineSettings.Key.hyperKeyEnabled
        static let hyperKeyModifiers = "hyperKeyModifiers"
        static let hyperKeySoloAction = "hyperKeySoloAction"
        static let fanManualEnabled = "fanManualEnabled"
        static let fanManualConsent = "fanManualConsent"
        static let fanTargets = "fanTargets"
        static let fanHoldUnlock = "fanHoldUnlock"
        // Entry 981: the helper's overheat latch refused this Mac's speed; per Mac, not in SyncedKeys.
        static let fanTripHeld = "fanTripHeld"
        static let processInspectorInterval = "processInspectorInterval"
        static let processLabKeptHeight = "processLabKeptHeight"
        static let processLabCodeWidths = "processLabCodeWidths"
        static let processLabScripts = "processLabScripts"
        // #3497: of this Mac, so not in SyncedKeys.
        static let processLabPathChoices = "processLabPathChoices"
        // #3444: paths of this Mac, so not in SyncedKeys.
        static let processLabRecentLists = "processLabRecentLists"
        static let processLabOwnTypes = "processLabOwnTypes"
        static let processLabPracticeTold = "processLabPracticeTold"
        static let processInspectorColumns = "processInspectorColumns"
        static let processInspectorColumnSets = "processInspectorColumnSets"
        static let processInspectorColumnWidths = "processInspectorColumnWidths"
        static let processInspectorPage = "processInspectorPage"
        static let processInspectorStatistics = "processInspectorStatistics"
        static let processInspectorLists = "processInspectorLists"
        static let processInspectorToolbar = "processInspectorToolbar"
        static let processInspectorStatusBar = "processInspectorStatusBar"
        static let processInspectorOnTop = "processInspectorOnTop"
        static let processInspectorTab = "processInspectorTab"
        static let processInspectorGraphsOff = "processInspectorGraphsOff"
        static let processInspectorGraphsOn = "processInspectorGraphsOn"
        static let processInspectorHides = "processInspectorHides"
        static let processInspectorScrollsToNew = "processInspectorScrollsToNew"
        static let processInspectorSortsChildren = "processInspectorSortsChildren"
        static let processInspectorSortsRoots = "processInspectorSortsRoots"
        static let processInspectorFoldsAtStart = "processInspectorFoldsAtStart"
        static let processInspectorSumsClosed = "processInspectorSumsClosed"
        static let processInspectorClassicGraphs = "processInspectorClassicGraphs"
        static let processInspectorStatusFields = "processInspectorStatusFields"
        static let processInspectorSearchBox = "processInspectorSearchBox"
        static let processInspectorStartsInSearch = "processInspectorStartsInSearch"
        static let processInspectorTipsArguments = "processInspectorTipsArguments"
        static let processInspectorTabOrder = "processInspectorTabOrder"
        static let processInspectorAsksToEnd = "processInspectorAsksToEnd"
        static let processInspectorMarkSeconds = "processInspectorMarkSeconds"
        static let processInspectorBoldKinds = "processInspectorBoldKinds"
        static let processInspectorGraphText = "processInspectorGraphText"
        static let processInspectorGraphPeak = "processInspectorGraphPeak"
        static let processInspectorGraphFixed = "processInspectorGraphFixed"
        static let processInspectorHeaderTotals = "processInspectorHeaderTotals"
        static let processInspectorListSets = "processInspectorListSets"
        static let processInspectorTools = "processInspectorTools"
        static let processInspectorToolLabels = "processInspectorToolLabels"
        static let processInspectorOpacity = "processInspectorOpacity"
        static let processInspectorColoursOff = "processInspectorColoursOff"
        static let processInspectorSaveKind = "processInspectorSaveKind"
        static let processInspectorSmall = "processInspectorSmall"
        static let processInspectorSystemPage = "processInspectorSystemPage"
        static let processInspectorSystemCores = "processInspectorSystemCores"
        static let processInspectorSystemOrder = "processInspectorSystemOrder"
        static let processInspectorSystemInterval = "processInspectorSystemInterval"
        static let processInspectorHelper = "processInspectorHelper"
        static let processInspectorMemory = "processInspectorMemory"
        static let processInspectorNotices = "processInspectorNotices"
        static let processInspectorKnownServices = "processInspectorKnownServices"
        static let processInspectorSearchEngine = EngineSettings.Key.processInspectorSearchEngine
        static let processInspectorMenuBar = EngineSettings.Key.processInspectorMenuBar
        static let processInspectorMenuBarMeters = "processInspectorMenuBarMeters"
        static let statsRefreshInterval = EngineSettings.Key.statsRefreshInterval
        static let statsSensorsInterval = EngineSettings.Key.statsSensorsInterval
        static let sensorsHeadlineSensor = EngineSettings.Key.sensorsHeadlineSensor
        static let sensorsNamedOrder = "sensorsNamedOrder"
        static let dragSnapEnabled = EngineSettings.Key.dragSnapEnabled
        static let dragSnapStyle = "dragSnapStyle"
        static let dragSnapModifier = EngineSettings.Key.dragSnapModifier
        static let dragSnapEdgeMargin = EngineSettings.Key.dragSnapEdgeMargin
        static let dragSnapCornerSize = EngineSettings.Key.dragSnapCornerSize
        static let dragSnapIgnoredBundleIds = "dragSnapIgnoredBundleIds"
        /// One list per mouse scope — see `MouseScope`.
        static func mouseExceptions(_ scope: String) -> String { "mouseExceptions_\(scope)" }
        static let mouseScrollInvertVertical = "mouseScrollInvertVertical"
        static let mouseScrollInvertHorizontal = "mouseScrollInvertHorizontal"
        static let mouseSideButtonNavigation = "mouseSideButtonNavigation"
        static let runnerPlacement = EngineSettings.Key.runnerPlacement
        static let snapMode = EngineSettings.Key.snapMode
        static let layoutGap = EngineSettings.Key.layoutGap
        static let layoutStoreJSON = "layoutStoreJSON"
        static let layoutStoreBackupJSON = "layoutStoreBackupJSON"   // newer-schema blob preserved on downgrade
        static let menuBarStoreJSON = "menuBarStoreJSON"
        static let menuBarStoreBackupJSON = "menuBarStoreBackupJSON"
        static let uiScale = EngineSettings.Key.uiScale
        static let uiOpacity = EngineSettings.Key.uiOpacity
        static let uiFrost = EngineSettings.Key.uiFrost
        static let coreModel = "coreModel"
        static let launchAtLogin = EngineSettings.Key.launchAtLogin
        static let completionLength = EngineSettings.Key.completionLength
        static let customInstructions = "customInstructions"
        static let userName = "userName"
        static let userLanguages = "userLanguages"
        static let voiceStyle = "voiceStyle"
        static let disabledBundleIds = "disabledBundleIds"
        static let disableTabBundleIds = "disableTabBundleIds"
        static let quickSelectModifier = EngineSettings.Key.quickSelectModifier
        static let clipboardHistoryEnabled = EngineSettings.Key.clipboardHistoryEnabled
        static let clipboardHistoryMaxItems = EngineSettings.Key.clipboardHistoryMaxItems
        static let completionsEnabledByDefault = EngineSettings.Key.completionsEnabledByDefault
        static let enabledBundleIds = "enabledBundleIds"
        static let useClipboardContext = EngineSettings.Key.useClipboardContext
        static let midlineCompletionsEnabled = EngineSettings.Key.midlineCompletionsEnabled
        static let emojiSuggestionsEnabled = EngineSettings.Key.emojiSuggestionsEnabled
        static let suppressOnTypo = EngineSettings.Key.suppressOnTypo
        static let collectTypingHistory = EngineSettings.Key.collectTypingHistory
        static let personalizeWordChoice = EngineSettings.Key.personalizeWordChoice
        static let disabledDomains = "disabledDomains"
        static let automaticUpdateChecks = EngineSettings.Key.automaticUpdateChecks
        static let allowBetaUpdates = EngineSettings.Key.allowBetaUpdates
        static let useScreenshotContext = EngineSettings.Key.useScreenshotContext
        static let improveAppearanceFromScreenshot = EngineSettings.Key.improveAppearanceFromScreenshot
        static let useOCRContext = EngineSettings.Key.useOCRContext
        static let showMenuBarIcon = EngineSettings.Key.showMenuBarIcon
        static let menuBarIconChoice = "menuBarIconChoice"
        static let menuBarIconSize = EngineSettings.Key.menuBarIconSize
        static let showDockIcon = EngineSettings.Key.showDockIcon
        static let showAccessoryButton = EngineSettings.Key.showAccessoryButton
        static let dismissOverlaysOnClick = EngineSettings.Key.dismissOverlaysOnClick
        static let trailingSpaceAfterWordAccept = EngineSettings.Key.trailingSpaceAfterWordAccept
        static let showSuggestedFixes = EngineSettings.Key.showSuggestedFixes
        static let emojiSkinTone = EngineSettings.Key.emojiSkinTone
        static let emojiGender = EngineSettings.Key.emojiGender
        static let improveCompatBundleIds = "improveCompatBundleIds"
        static let perAppCustomInstructions = "perAppCustomInstructions"
        static let modelDirMigrated = "modelDirMigrated"
        static let inlineKVBits = "inlineKVBits"
        static let agentKVBits = "agentKVBits"
        static let speculativeDecodingEnabled = "speculativeDecodingEnabled"
        static let guidedScriptDecoding = "guidedScriptDecoding"
        static let nBestCandidates = "nBestCandidates"
        static let ocrCaretAnchoring = "ocrCaretAnchoring"
        static let ngramPersonalization = "ngramPersonalization"
        static let draftModelId = "draftModelId"
        static let numDraftTokens = "numDraftTokens"
        static let appOverridesMigrated = "appOverridesMigrated"
        static let enhancedUIHelped = "enhancedUIHelped"
        // Coding-agent model (separate ladder from the inline `coreModel`). See
        // AgentModelRegistry.swift.
        static let agentModel = EngineSettings.Key.agentModel
        static let agentWorkingDirectory = "agentWorkingDirectory"
        // Remote Terminal (DchTerm): serve dch sessions over Tailscale.
        static let remoteTerminalEnabled = EngineSettings.Key.remoteTerminalEnabled
        static let isolateRemoteSessions = EngineSettings.Key.isolateRemoteSessions
        // #2494: Settings › Agent Sessions › "dch shim" (a path); empty = the bundled dch.
        static let sessionBackendPath = EngineSettings.Key.sessionBackendPath
        // #617: serve and accept clipboard history over Remote Terminal. Per Mac.
        static let clipboardSyncWithPhone = EngineSettings.Key.clipboardSyncWithPhone
        // #619: run allowlisted palette commands from the iPhone. Per Mac.
        static let runCommandsFromPhone = EngineSettings.Key.runCommandsFromPhone
        // #777: let a peer in when Tailscale isn't answering. Per Mac.
        static let remoteAllowWhenTailscaleDown = EngineSettings.Key.remoteAllowWhenTailscaleDown
        // #523: post dch session states to the Worker for the iPhone Live Activity.
        static let liveStatusEnabled = EngineSettings.Key.liveStatusEnabled
        // #523: POST /activate succeeded for this Mac on the signed-in account.
        static let liveStatusActivated = "liveStatusActivated"
        // #532: the last live status seq sent; per Mac, so not in SyncedKeys.
        static let liveStatusSeq = "liveStatusSeq"
        // Agent Island (#474): which socket dirs it lists while isolation is on.
        static let agentIslandSessions = EngineSettings.Key.agentIslandSessions
        // #500: what a row click does (AgentIslandClick) and the terminal it opens (AgentTerminal).
        static let agentIslandClick = EngineSettings.Key.agentIslandClick
        static let agentIslandTerminal = EngineSettings.Key.agentIslandTerminal
        // #534: the row details the island draws (AgentIslandRowDetails); per Mac,
        // so not in SyncedKeys.
        static let agentIslandShowAgents = EngineSettings.Key.agentIslandShowAgents
        static let agentIslandShowShells = EngineSettings.Key.agentIslandShowShells   // #1558
        static let agentIslandShowQuestions = EngineSettings.Key.agentIslandShowQuestions   // #2138
        static let agentIslandShowOpenPRs = EngineSettings.Key.agentIslandShowOpenPRs
        static let agentIslandShowMerged = EngineSettings.Key.agentIslandShowMerged
        // #1455: the rest of the row's parts; per Mac too.
        static let agentIslandShowModel = EngineSettings.Key.agentIslandShowModel
        static let agentIslandShowEffort = EngineSettings.Key.agentIslandShowEffort
        static let agentIslandShowState = EngineSettings.Key.agentIslandShowState
        static let agentIslandShowAge = EngineSettings.Key.agentIslandShowAge
        static let agentIslandShowShortcut = EngineSettings.Key.agentIslandShowShortcut
        // #571: the list order (AgentIslandSort) and the Sessions / Sidekicks
        // tabs; per Mac, so not in SyncedKeys.
        static let agentIslandSort = EngineSettings.Key.agentIslandSort
        static let agentIslandSidekickTabs = EngineSettings.Key.agentIslandSidekickTabs
        static let agentIslandSidekickPattern = EngineSettings.Key.agentIslandSidekickPattern
        static let agentIslandSidekickPatternUpdated = EngineSettings.Key.agentIslandSidekickPatternUpdated
        static let agentIslandSessionGroups = EngineSettings.Key.agentIslandSessionGroups   // #1757: JSON [SessionGroup], per Mac
        static let agentIslandHideEmptyGroups = EngineSettings.Key.agentIslandHideEmptyGroups   // #2106: Bool, per Mac
        static let agentBlocks = EngineSettings.Key.agentBlocks   // #2790: Bool, per Mac
        static let agentIslandSessionGroupsUpdated = EngineSettings.Key.agentIslandSessionGroupsUpdated   // #1756: ms, per Mac
        static let agentIslandDchGroupsAdoptChecked = EngineSettings.Key.agentIslandDchGroupsAdoptChecked   // #1788: Bool, per Mac
        static let agentIslandDchGroupNames = EngineSettings.Key.agentIslandDchGroupNames   // #3312: [id: name], per Mac
        static let agentIslandDchGroupTried = EngineSettings.Key.agentIslandDchGroupTried   // #3384: [id: name], per Mac
        static let agentIslandSessionGroupAutoColors = EngineSettings.Key.agentIslandSessionGroupAutoColors   // #2061: [id: "#RRGGBB"], per Mac
        static let agentIslandNewSessionCommand = EngineSettings.Key.agentIslandNewSessionCommand   // #606
        static let agentIslandCodexCommand = EngineSettings.Key.agentIslandCodexCommand   // #1997; #2652: one name, the engine reader's
        static let agentIslandDefaultModel = EngineSettings.Key.agentIslandDefaultModel   // #1228, per Mac
        static let agentIslandDefaultEffort = EngineSettings.Key.agentIslandDefaultEffort   // #1454, per Mac
        // #1820: agentIslandSidekickSuffix and agentIslandSidekickPrompt (#847) are no longer read; a stored value stays.
        static let agentIslandAutoAllow = EngineSettings.Key.agentIslandAutoAllow   // #751, per Mac
        static let agentIslandFollowsTheme = EngineSettings.Key.agentIslandFollowsTheme   // #1452, per Mac
        static let agentIslandShowPlanUsage = EngineSettings.Key.agentIslandShowPlanUsage   // #1552, per Mac
        static let agentIslandOtherMacs = EngineSettings.Key.agentIslandOtherMacs   // #3300, per Mac
        static let agentIslandOtherMacListed = EngineSettings.Key.agentIslandOtherMacListed   // #3300, per Mac
        static let xrayFollowsTheme = EngineSettings.Key.xrayFollowsTheme   // #2041, per Mac
        // #828: the Agent Sessions window's collapsed sidebar sections (titles); per Mac, not in SyncedKeys.
        static let agentWindowCollapsedSections = EngineSettings.Key.agentWindowCollapsedSections
        // OQ-66: a session's terminal may set the clipboard (OSC 52) while you view it; per Mac, not in SyncedKeys.
        static let agentWindowClipboardWrites = EngineSettings.Key.agentWindowClipboardWrites
        // #1109 (R7): Settings › Text Viewer's Edit with and editor command; per Mac, not in SyncedKeys, written only by TextViewerPane.
        static let textViewerEditWith = "textViewerEditWith"
        static let textViewerEditorCommand = "textViewerEditorCommand"
        // #2329: the viewer drops its 760-pt reading column (text wraps at the window width); per Mac, not in SyncedKeys.
        static let textViewerFullWidth = "textViewerFullWidth"
        // #895: the Agent Sessions terminal's text size in points (Command-plus, Command-minus, Command-0); per Mac, not in SyncedKeys.
        static let agentWindowTerminalFontSize = EngineSettings.Key.agentWindowTerminalFontSize
        // #847: the folder the window's last new session started in (expanded path); per Mac, not in SyncedKeys.
        static let agentWindowNewSessionFolder = EngineSettings.Key.agentWindowNewSessionFolder
        // #2526: Settings › Agent Sessions › "New sessions start in" (AgentNewSession.StartFolder) and This folder's path
        // (expanded); per Mac, not in SyncedKeys.
        static let agentWindowNewSessionStart = EngineSettings.Key.agentWindowNewSessionStart
        static let agentWindowNewSessionFixedFolder = EngineSettings.Key.agentWindowNewSessionFixedFolder
        // #831 (spec 8.2): the window's pane layouts (PaneLayoutStore's blob); the bytes of a blob with a newer "v",
        // kept before this build writes; the bytes of a blob that did not decode, kept the same way in a key of its own
        // so neither case overwrites the other; the hidden sidebar (7.2). Per Mac (socket dirs and names are this
        // Mac's), not in SyncedKeys.
        static let agentWindowLayouts = EngineSettings.Key.agentWindowLayouts
        static let agentWindowLayoutsBackup = "agentWindowLayoutsBackup"
        static let agentWindowLayoutsCorrupt = "agentWindowLayoutsCorrupt"
        static let agentWindowSidebarHidden = EngineSettings.Key.agentWindowSidebarHidden
        // #1378: the Agent Sessions window's style (AgentWindowStyle) and Borderless's rounded corners; per Mac, not in SyncedKeys.
        static let agentWindowStyle = EngineSettings.Key.agentWindowStyle
        static let agentWindowRoundedCorners = EngineSettings.Key.agentWindowRoundedCorners
        // #2546: the Agent Sessions window reopens on the screen it was last on (off: the pointer's); per Mac, not in SyncedKeys.
        static let agentWindowKeepsLastScreen = EngineSettings.Key.agentWindowKeepsLastScreen
        // #1379: the Agent Sessions sidebar's mode (AgentSidebarMode); per Mac, not in SyncedKeys.
        static let agentSidebarMode = EngineSettings.Key.agentSidebarMode
        // #1456 (OQ-153): the Agent Sessions terminal's colours, "prosper" or "ghostty" (the user's own); per Mac, not in SyncedKeys.
        static let agentTerminalColours = EngineSettings.Key.agentTerminalColours
        // #1463: the X-ray window's last chosen tab (XrayTab raw value); per Mac, not in SyncedKeys.
        static let xrayLastTab = EngineSettings.Key.xrayLastTab
        // #1473: the X-ray drawer's width in points at UI scale 1.0, shared by every pane; per Mac, not in SyncedKeys.
        static let xrayDrawerWidth = EngineSettings.Key.xrayDrawerWidth
        // #2486: the bottom band's own drawer width (the top's is xrayDrawerWidth); unset: xrayDrawerWidth. Per Mac, not in SyncedKeys.
        static let xrayDrawerWidthBottom = EngineSettings.Key.xrayDrawerWidthBottom
        // #2066: the X-ray drawer's bottom pane height as a fraction of the drawer (0: folded to its strip), and its tab; per Mac, not in SyncedKeys.
        static let xrayBottomFraction = EngineSettings.Key.xrayBottomFraction
        static let xrayBottomTab = EngineSettings.Key.xrayBottomTab
        // #2332: the X-ray drawer's top half (its X-ray tabs) folded to its strip; per Mac, not in SyncedKeys.
        static let xrayTopCollapsed = EngineSettings.Key.xrayTopCollapsed
        // #2055: whether the X-ray drawer docks beside the terminal (the terminal makes room); on unless set off; per Mac, not in SyncedKeys.
        static let xrayDocked = EngineSettings.Key.xrayDocked
        // #2457: where the X-ray drawer sits (XrayPlacement raw value: right, bottom, left, sidebar, quake), the band hidden (XrayBand raw value:
        // top, bottom; unset: both shown) and the sidebar dock's height as a fraction of the sidebar; per Mac, not in SyncedKeys.
        static let xrayPlacement = EngineSettings.Key.xrayPlacement
        static let xrayHiddenBand = EngineSettings.Key.xrayHiddenBand
        // #2483: each band's own placement; unset: xrayPlacement (both bands). Per Mac, not in SyncedKeys.
        static let xrayPlacementTop = EngineSettings.Key.xrayPlacementTop
        static let xrayPlacementBottom = EngineSettings.Key.xrayPlacementBottom
        static let xraySidebarFraction = EngineSettings.Key.xraySidebarFraction
        // #2458: the pane area's bottom dock's height as a fraction of the pane area; per Mac, not in SyncedKeys.
        static let xrayDockBottomFraction = EngineSettings.Key.xrayDockBottomFraction
        // #2521: each band's Quake height as a fraction of the pane's height; per Mac, not in SyncedKeys.
        static let xrayQuakeFractionTop = EngineSettings.Key.xrayQuakeFractionTop
        static let xrayQuakeFractionBottom = EngineSettings.Key.xrayQuakeFractionBottom
        // #2263: whether the Agent Sessions window's X-ray drawer is open, one value for every session; per Mac, not in SyncedKeys.
        static let xrayDrawerOpen = EngineSettings.Key.xrayDrawerOpen
        // #2263: gone (#2055's "open with new sessions" setting, #2239's per-session choices); read once by xrayDrawerOpen's seed, then removed.
        static let xrayOpenWithNewSessions = EngineSettings.Key.xrayOpenWithNewSessions
        static let xrayRemembered = EngineSettings.Key.xrayRemembered
        // #1923: the Agent Sessions Full sidebar's dragged width in points at UI scale 1.0; per Mac, not in SyncedKeys.
        static let agentSidebarWidth = EngineSettings.Key.agentSidebarWidth
        // #1623: whether an X-ray ref read may look an issue or PR up through the user's gh login (dch 1.111.0+); on unless set off; per Mac, not in SyncedKeys.
        static let xrayGithubLookups = EngineSettings.Key.xrayGithubLookups
        // #1815: whether X-ray's Prompts hides other agent sessions' messages; on unless set off; per Mac, not in SyncedKeys.
        static let xrayHideAgentMessages = EngineSettings.Key.xrayHideAgentMessages
        // MCP servers for the coding agent (JSON-encoded [MCPServer]). Rendered into
        // codex config.toml at harness spawn. See MCPServer.swift.
        static let agentMCPServers = EngineSettings.Key.agentMCPServers
        // Lifecycle hooks for the coding agent (JSON-encoded [HookRule]). Rendered into
        // codex config.toml at harness spawn. See HookRule.swift.
        static let agentHooks = EngineSettings.Key.agentHooks
        // Selected persona id (system-prompt preset). See AgentPersonaStore.swift.
        static let agentPersona = EngineSettings.Key.agentPersona
        // Permissions (F4). Bypass = codex never-approve + danger-full-access ("YOLO").
        static let agentBypassAll = "agentBypassAll"
        // #232: set once Bypass is per device (pre-#232 builds synced it, see agentBypassAll).
        static let agentBypassLocal = "agentBypassLocal"
        static let agentApprovalPolicy = "agentApprovalPolicy"   // ApprovalPolicy raw
        // Dev override (#168): run a Homebrew/PATH codex instead of the pinned release.
        // `defaults write eu.illegible.prosper agentAllowPathCodex -bool true`; not synced.
        static let agentAllowPathCodex = "agentAllowPathCodex"
        // #3337: the switch that hides the macOS protection notice, and what was there before. All are per device:
        // never in `SyncedKeys`, never under a synced prefix, never in settings.set.
        static let protectionNoticeHidden = "protectionNoticeHidden"
        static let protectionNoticeJournal = "protectionNoticeJournal"
        /// #3338: a person pressed Allow. Before that nothing looks at the two settings of macOS, not even for existence.
        static let protectionNoticeAllowed = "protectionNoticeAllowed"
        static let agentNetworkAccess = EngineSettings.Key.agentNetworkAccess
        static let agentWritableRoots = EngineSettings.Key.agentWritableRoots     // extra sandbox roots
        // Sampling for the coding agent. Read per-request by the LLM server (no
        // harness respawn needed), overriding whatever codex sends.
        static let agentTemperature = EngineSettings.Key.agentTemperature
        static let agentTopP = EngineSettings.Key.agentTopP
        // WS6 — On-device LoRA personalization (all OFF / inert by default).
        static let loraEnabled = "loraEnabled"
        static let loraServingActive = "loraServingActive"
        static let loraRank = "loraRank"
        static let loraNumLayers = "loraNumLayers"
        static let loraIterations = "loraIterations"
        static let loraMinSamples = "loraMinSamples"
        static let loraABMinSamples = "loraABMinSamples"
        static let loraLastTrained = "loraLastTrained"
        static let loraAdapterShown = "loraAdapterShown"
        static let loraAdapterAccepted = "loraAdapterAccepted"
        static let loraBaselineShown = "loraBaselineShown"
        static let loraBaselineAccepted = "loraBaselineAccepted"
        // Opt-out usage analytics (Aptabase). On by default; see Analytics/.
        static let analyticsEnabled = EngineSettings.Key.analyticsEnabled
        // Snippets (text-expansion library + inline auto-expansion). See Snippets/.
        static let snippetsEnabled = SettingsKeys.snippetsEnabled
        static let snippetsAutoExpand = SettingsKeys.snippetsAutoExpand
        static let snippetsExpandOnWordBoundary = SettingsKeys.snippetsExpandOnWordBoundary
        static let snippetsRestoreClipboard = SettingsKeys.snippetsRestoreClipboard
        static let snippetsTextReplacements = "snippetsTextReplacements"
        static let snippetsIgnoredBundleIds = SettingsKeys.snippetsIgnoredBundleIds
    }

    /// Bundle ids where inline snippet auto-expansion is suppressed by default.
    /// Prosper's own surfaces + password managers + launchers, mirroring the
    /// autocomplete denylist intent (text expansion in a password field or a
    /// command palette is unwanted / unsafe).
    /// #2578: the list lives in ProsperCore's `SettingsKeys.Defaults`.
    static let defaultSnippetsIgnoredBundleIds: Set<String> = SettingsKeys.Defaults.snippetsIgnoredBundleIds

    /// Gemma 4 E2B instruct, uniform 6-bit (~4.7 GB). NOT in the picker (QAT-only
    /// menu); retained as a revert fallback for installs that already downloaded it.
    static let defaultModelId = "mlx-community/gemma-4-e2b-it-6bit"

    /// QAT model ladder (the ONLY checkpoints offered in the picker). All are
    /// quantization-aware-trained Gemma 4 (E2B = effective ~2B, E4B = effective ~4B)
    /// and load natively on mlx-swift-lm 3.32.3 (no local patch): the checkpoints are
    /// heterogeneous (per-layer) quant AND omit K/V proj+norm on KV-shared layers;
    /// upstream's Gemma 4 text model uses a quantizable `Linear` for the per-layer
    /// projection, allocates K/V proj+norm only on non-shared layers, and `sanitize`
    /// drops the redundant shared-layer K/V weights uniform checkpoints still ship.
    /// Within a base, more bits = sharper output + larger download/RAM; bigger base
    /// = smarter at every bit width. Sizes are total safetensors on disk. The 12B
    /// (dense) and 26B-A4B (MoE) bases are offered too for high-RAM Macs. The dense
    /// **31B**, the `-assistant-*` finetune, and experimental dtypes
    /// (mxfp4/nvfp4/bf16) remain excluded as unfit for the on-device inline hot path.
    static let qatE2B4Id = "mlx-community/gemma-4-E2B-it-qat-4bit"  // ~4.3 GB
    static let qatE2B6Id = "mlx-community/gemma-4-E2B-it-qat-6bit"  // ~5.1 GB
    static let qatE2B8Id = "mlx-community/gemma-4-E2B-it-qat-8bit"  // ~5.9 GB
    static let qatE4B4Id = "mlx-community/gemma-4-E4B-it-qat-4bit"  // ~6.8 GB
    static let qatE4B6Id = "mlx-community/gemma-4-E4B-it-qat-6bit"  // ~7.8 GB
    static let qatE4B8Id = "mlx-community/gemma-4-E4B-it-qat-8bit"  // ~8.9 GB
    // Heavier full-size Gemma 4 QAT, offered for high-RAM Macs that want sharper
    // completions; the inline hot-path tradeoff is download/RAM and (for the dense
    // 12B) latency. Both load through LLMModelFactory on mlx-swift-lm 3.32.3:
    // - 12B: `model_type: gemma4_unified` (dense, encoder-free vision), registered
    //   to the text `Gemma4Model`, whose `sanitize` drops the `vision_embedder`
    //   weights. The checkpoint ships those vision weights, so its download is a
    //   bit larger than a text-only 12B.
    // - 26B-A4B: MoE, 128 experts with ~4B active per token, so it runs closer to E4B
    //   speed than its size suggests. `Gemma4TextModel` builds the router and
    //   SwitchGLU experts from `enable_moe_block` / `num_experts` / `top_k_experts`.
    // Sizes are Hugging Face safetensors totals (decimal GB, 2026-10-14).
    static let qat12B4Id = "mlx-community/gemma-4-12B-it-qat-4bit"        // ~11.0 GB
    static let qat12B6Id = "mlx-community/gemma-4-12B-it-qat-6bit"        // ~11.9 GB
    static let qat12B8Id = "mlx-community/gemma-4-12B-it-qat-8bit"        // ~12.7 GB
    static let qat26B4Id = "mlx-community/gemma-4-26B-A4B-it-qat-4bit"    // ~15.6 GB · MoE 4B active
    static let qat26B6Id = "mlx-community/gemma-4-26B-A4B-it-qat-6bit"    // ~21.8 GB · MoE 4B active
    static let qat26B8Id = "mlx-community/gemma-4-26B-A4B-it-qat-8bit"    // ~28 GB · MoE 4B active

    /// Recommended default: Gemma 4 E4B, **QAT 8-bit** (~8.9 GB) — the sharpest
    /// E-series option and the best fit for the inline hot path on a typical Mac.
    /// This is the `coreModel` fallback so a fresh install runs it; users can step
    /// down the ladder to trade quality for RAM/speed, or up to 12B/26B-A4B on a
    /// high-RAM Mac.
    static let recommendedModelId = qatE4B8Id

    /// Every picker-offered model, ordered by base (E2B, E4B, 12B, 26B-A4B), then by
    /// bits within a base. Drives the AI Model picker and the revert-target search.
    static let selectableModelIds: [String] = selectableModels.map(\.id)

    // MARK: - Inline model RAM gate (#435)

    /// Download size per picker row, decimal GB (Hugging Face safetensors totals). The one
    /// table both the RAM gate and the picker's "N GB+ RAM" text read, so they cannot disagree.
    static let selectableModels: [(id: String, gb: Double)] = [
        (qatE2B4Id, 4.33), (qatE2B6Id, 5.10), (qatE2B8Id, 5.87),
        (qatE4B4Id, 6.80), (qatE4B6Id, 7.84), (qatE4B8Id, 8.88),
        (qat12B4Id, 10.99), (qat12B6Id, 11.85), (qat12B8Id, 12.72),
        (qat26B4Id, 15.61), (qat26B6Id, 21.78), (qat26B8Id, 27.95),
    ]

    /// RAM a row needs, by the agent catalog's rule (ModelCatalog `asAgentModels`): resident
    /// ≈ download × 1.15, plus 2 GB headroom, floor 8; rounded up to the next Apple RAM tier
    /// so the label reads a Mac you can buy. The gate compares this same number.
    static func ramTierGB(sizeGB: Double) -> Int {
        let minRAM = max(8, Int((sizeGB * 1.15).rounded(.up)) + 2)
        return [8, 16, 18, 24, 32, 36, 48, 64, 96, 128, 192, 256, 512].first { $0 >= minRAM } ?? minRAM
    }

    /// Whether a picker row fits `physicalGB` (AgentModelRegistry's decimal GB, so a 16 GB Mac
    /// reads 17 and still misses an "18 GB+" row). Ids outside the table (legacy, "") fit.
    static func modelFits(_ id: String, physicalGB: Int = AgentModelRegistry.physicalMemoryGB,
                          models: [(id: String, gb: Double)] = selectableModels) -> Bool {
        guard let gb = models.first(where: { $0.id == id })?.gb else { return true }
        return ramTierGB(sizeGB: gb) <= physicalGB
    }

    /// The largest row that fits `physicalGB` and is strictly smaller than `belowGB`; nil when none.
    static func largestFittingModel(physicalGB: Int, belowGB: Double = .infinity,
                                    models: [(id: String, gb: Double)] = selectableModels) -> String? {
        models.filter { $0.gb < belowGB && modelFits($0.id, physicalGB: physicalGB, models: models) }
            .max { $0.gb < $1.gb }?.id
    }

    /// The one read-side gate for `coreModel`: an id that fits reads as itself, one that does
    /// not as the largest row that does, or "" (no automatic load) when none fits. Always
    /// lands on a fitting id, so resolving twice changes nothing.
    static func resolveModelId(_ id: String, physicalGB: Int = AgentModelRegistry.physicalMemoryGB,
                               models: [(id: String, gb: Double)] = selectableModels) -> String {
        guard !modelFits(id, physicalGB: physicalGB, models: models),
              let gb = models.first(where: { $0.id == id })?.gb else { return id }
        return largestFittingModel(physicalGB: physicalGB, belowGB: gb, models: models) ?? ""
    }

    /// Stored ids already logged by the `coreModel` gate, so a read in a hot path logs once.
    private static let loggedModelResolution = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Launch crash-loop guard (#435): UserDefaults key naming the model whose launch-time
    /// load is in flight. Set before that load, cleared only after its first successful eval.
    static let modelLoadMarkerKey = "modelLoadInFlight"

    /// Called right before the launch-time load of `id`. A marker still naming `id` means the
    /// previous launch died in that load (jetsam or a Metal abort, which no Swift guard
    /// catches): returns the model to use instead, the largest smaller row that fits and is
    /// already on disk ("" when none, so no download ever starts from here), and the caller
    /// skips this launch's load. Otherwise arms the marker and returns nil. Each fallback is
    /// strictly smaller, so repeated deaths end at "".
    static func launchLoadFallback(for id: String, physicalGB: Int = AgentModelRegistry.physicalMemoryGB,
                                   defaults: UserDefaults = Preferences.defaults,
                                   isOnDisk: (String) -> Bool = { ModelFiles.isModelDownloaded($0) }) -> String? {
        if defaults.string(forKey: modelLoadMarkerKey) == id {
            let gb = selectableModels.first { $0.id == id }?.gb ?? 0
            return largestFittingModel(physicalGB: physicalGB, belowGB: gb,
                                       models: selectableModels.filter { isOnDisk($0.id) }) ?? ""
        }
        defaults.set(id, forKey: modelLoadMarkerKey)
        return nil
    }

    /// Launch path of the crash-loop guard: `launchLoadFallback`, then the fallback goes to the
    /// per-Mac override (OQ-38), never the synced coreModel; "" also drops to no model locally.
    /// Returns the fallback (nil = no death, load as usual); the caller does the UI.
    static func applyLaunchFallback(for id: String, physicalGB: Int = AgentModelRegistry.physicalMemoryGB,
                                    defaults: UserDefaults = Preferences.defaults,
                                    isOnDisk: (String) -> Bool = { ModelFiles.isModelDownloaded($0) }) -> String? {
        guard let fallback = launchLoadFallback(for: id, physicalGB: physicalGB, defaults: defaults, isOnDisk: isOnDisk)
        else { return nil }
        defaults.set(fallback, forKey: coreModelOverrideKey) // not synced (OQ-38)
        if fallback.isEmpty { dropToNoModel(local: true, defaults: defaults) }
        return fallback
    }

    /// Preference writes of "no model": coreModel "" (same as the setter: override removed, synced
    /// key "") unless `local` (the caller already wrote the per-Mac override), and inline
    /// completions off, since they cannot run without weights.
    static func dropToNoModel(local: Bool = false, defaults: UserDefaults = Preferences.defaults) {
        if !local {
            defaults.removeObject(forKey: coreModelOverrideKey)
            defaults.set("", forKey: Keys.coreModel)
        }
        defaults.set(false, forKey: Keys.autocompleteEnabled)
    }

    /// Clears the marker once `id` ran its first successful eval (MLXEngine.evalSucceeded).
    /// Never call it before that.
    static func modelLoadSucceeded(_ id: String, defaults: UserDefaults = Preferences.defaults) {
        if defaults.string(forKey: modelLoadMarkerKey) == id { defaults.removeObject(forKey: modelLoadMarkerKey) }
    }

    /// Lightest uniform option, NOT in the picker (QAT-only menu). Gemma 4 E2B,
    /// uniform **4-bit** (~3.6 GB). Still used as the speculative-decoding draft
    /// (`defaultDraftModelId`) and as a revert fallback for legacy installs.
    static let liteModelId = "mlx-community/gemma-4-e2b-it-4bit"

    /// Uniform E4B 6-bit, NOT in the picker (QAT-only menu). Retained as a revert
    /// fallback for installs that already downloaded it.
    static let alternateModelId = "mlx-community/gemma-4-e4b-it-6bit"

    // MARK: - Speculative decoding (WS2)

    /// Default draft model for speculative decoding (WS2). The draft proposes
    /// `numDraftTokens` cheap tokens per round; the main (verifier) model accepts or
    /// rejects them in a single forward pass. The library's `SpeculativeTokenIterator`
    /// owns the accept/verify loop — we only supply both models.
    ///
    /// TOKENIZER-MATCH REQUIREMENT (critical): the draft and main models MUST share
    /// the **exact same tokenizer**, or `SpeculativeTokenIterator` decode throws /
    /// produces garbage — the verifier maps the draft's token ids onto its own logits,
    /// so the id↔piece mapping must be identical. We default the draft to the uniform
    /// **4-bit** Gemma 4 E2B (`gemma-4-e2b-it-4bit`, the smallest published
    /// Gemma-4-family MLX checkpoint). Its `tokenizer.json` is byte-identical (same
    /// LFS oid `cc8d3a0c…`, checked 2026-10) to the recommended main
    /// (`recommendedModelId`, E4B QAT 8-bit) and the other E2B/E4B QAT rows, so the
    /// pairing is tokenizer-compatible (cross-family choices like Gemma 3 do NOT
    /// share Gemma 4's tokenizer and would break). If the user changes
    /// `coreModel`, they must pick a draft from the **same model family/tokenizer**.
    static let defaultDraftModelId = "mlx-community/gemma-4-e2b-it-4bit"

    /// Whether speculative decoding is used for inline completions (WS2). **Off by
    /// default** so the shipped behavior is unchanged. When on AND the draft model is
    /// loaded, the inline path runs the speculative iterator; otherwise it transparently
    /// falls back to the single-model `generateInline`.
    ///
    /// MEMORY COST: enabling this loads a SECOND model resident alongside the main
    /// model, materially raising RSS (a 4-bit E2B draft is hundreds of MB on top of the
    /// 6-bit main weights). The 384 MB GPU buffer-cache cap (`configureMemoryLimits`)
    /// is unchanged, but the draft's weights live in *active* memory, not the cache.
    static var speculativeDecodingEnabled: Bool {
        get { defaults.bool(forKey: Keys.speculativeDecodingEnabled) } // absent → false
        set { defaults.set(newValue, forKey: Keys.speculativeDecodingEnabled) }
    }

    /// Guided inline decoding (B1): constrain the inline decoder to in-script tokens
    /// via `RequiredScriptLogitProcessor`, so cross-script garbage / wrong-language
    /// bursts can't be generated instead of being rejected post-hoc. Default OFF —
    /// opt-in and live-tuned against the corpus; the coarse script mask can't
    /// separate sister languages (Bulgarian vs. Russian), so the dictionary gate
    /// stays. Absent → false.
    static var guidedScriptDecoding: Bool {
        get { defaults.bool(forKey: Keys.guidedScriptDecoding) }
        set { defaults.set(newValue, forKey: Keys.guidedScriptDecoding) }
    }

    /// N-best inline candidates (B2): number of continuations the pause-fire generates
    /// per request. The best (by average log-probability) is shown; the rest are kept
    /// in a `CandidateBuffer` so a diverging keystroke can swap to an alternate with no
    /// model round trip. `1` (default / absent) = today's single-candidate behavior.
    /// Clamped to [1, 5]; each extra candidate is one more decode (prefill is shared).
    static var nBestCandidates: Int {
        get { let v = defaults.integer(forKey: Keys.nBestCandidates); return v == 0 ? 1 : min(max(v, 1), 5) }
        set { defaults.set(min(max(newValue, 1), 5), forKey: Keys.nBestCandidates) }
    }

    /// OCR caret anchoring (A3, tier 4): when AX + text-marker + glyph-mirror all fail
    /// to place the caret (terminals/TUIs), screenshot near the field and anchor the
    /// ghost at the OCR'd caret glyph box. Default OFF — needs Screen Recording
    /// permission and the normalized→screen transform is live-calibrated. Absent → false.
    static var ocrCaretAnchoring: Bool {
        get { defaults.bool(forKey: Keys.ocrCaretAnchoring) }
        set { defaults.set(newValue, forKey: Keys.ocrCaretAnchoring) }
    }

    /// N-gram personalization (B5, NB): bias inline decode toward the user's own
    /// next-token habits via a background-trained `NgramModel` (logit bias, never
    /// prompt few-shot). Default OFF — opt-in and live-tuned; the training pipeline
    /// and `maxOrder`/`strength` constants are unrecovered. Absent → false.
    static var ngramPersonalization: Bool {
        get { defaults.bool(forKey: Keys.ngramPersonalization) }
        set { defaults.set(newValue, forKey: Keys.ngramPersonalization) }
    }

    /// Hugging Face MLX model id of the draft model. Defaults to `defaultDraftModelId`.
    /// MUST share the main model's tokenizer (see `defaultDraftModelId`).
    static var draftModelId: String {
        get { defaults.string(forKey: Keys.draftModelId) ?? defaultDraftModelId }
        set { defaults.set(newValue, forKey: Keys.draftModelId) }
    }

    // MARK: - Drag-to-snap window management

    /// Master switch for Rectangle-style drag-to-edge window snapping. Defaults ON —
    /// it's a headline feature and still gated by Accessibility trust before any
    /// monitor starts. Absent key → treated as on.
    static var dragSnapEnabled: Bool {
        get { EngineSettings(store: defaults).dragSnapEnabled }
        set { defaults.set(newValue, forKey: Keys.dragSnapEnabled) }
    }

    /// #1808: "Let agents control Prosper". Off makes every state-changing `ctl` command refuse; reads still work.
    /// Absent key → on (operator ruling: allowed by default).
    static let agentControlKey = EngineSettings.Key.agentControlEnabled
    static var agentControlEnabled: Bool {
        get { EngineSettings(store: defaults).agentControlEnabled }
        set { defaults.set(newValue, forKey: agentControlKey) }
    }

    /// #3353: "Show a card for each change", written by its switch in Settings alone; per Mac, not in SyncedKeys.
    static let agentChangeCardsKey = EngineSettings.Key.agentChangeCards

    /// #2791: "Browser pane for Claude", written by its switch in Settings alone; per Mac, not in SyncedKeys.
    static let agentBrowserPaneKey = EngineSettings.Key.agentBrowserPane

    /// #2079: "Record performance diagnostics" (PerfRecorder). Off by default.
    static let perfDiagnosticsKey = EngineSettings.Key.perfDiagnosticsEnabled
    static var perfDiagnosticsEnabled: Bool {
        get { EngineSettings(store: defaults).perfDiagnosticsEnabled }
        set { defaults.set(newValue, forKey: perfDiagnosticsKey) }
    }

    /// Footprint preview look: flat (default, Rectangle-parity translucent fill —
    /// lighter to draw) or vibrancy (blur + theme accent, the richer default).
    /// Stored as a raw string; absence ⇒ vibrancy.
    static var dragSnapStyle: FootprintWindow.Style {
        get { defaults.string(forKey: Keys.dragSnapStyle) == "flat" ? .flat : .vibrancy }
        set { defaults.set(newValue == .vibrancy ? "vibrancy" : "flat", forKey: Keys.dragSnapStyle) }
    }

    /// Global UI size multiplier (Appearance → UI Size). Default 1.0 = unchanged.
    /// Clamped so a stale/garbage default can never blow the layout up or collapse it.
    static let uiScaleRange = EngineSettings.uiScaleRange
    static var uiScale: Double {
        get { EngineSettings(store: defaults).uiScale }
        set { defaults.set(min(max(newValue, uiScaleRange.lowerBound), uiScaleRange.upperBound), forKey: Keys.uiScale) }
    }

    /// Global window opacity (Appearance → Transparency). Default 0.9 = a slight
    /// see-through so windows sit on the desktop instead of reading as opaque slabs.
    static let uiOpacityRange = EngineSettings.uiOpacityRange
    static var uiOpacity: Double {
        get { EngineSettings(store: defaults).uiOpacity }
        set { defaults.set(min(max(newValue, uiOpacityRange.lowerBound), uiOpacityRange.upperBound), forKey: Keys.uiOpacity) }
    }

    /// Frosted-glass window backgrounds (Appearance → Frost). When on, panels and
    /// windows blur the desktop behind them (`.behindWindow` visual effect) instead
    /// of just fading. Default false. Disabled at runtime when system "Reduce
    /// transparency" is on (see `ThemeStore.effectiveFrost`).
    static var uiFrost: Bool {
        get { EngineSettings(store: defaults).uiFrost }
        set { defaults.set(newValue, forKey: Keys.uiFrost) }
    }

    /// Selected menu-bar icon (Settings → Appearance → Menu Bar Icon). #102:
    /// default `.vulcan` for a fresh install AND an existing install with no
    /// stored value (or a corrupted one) — `MenuBarIconChoice(stored:)` maps
    /// the absent-key `""` the same way it maps any unrecognized string.
    /// An explicit stored `.prosper` (or any other choice) still round-trips.
    static var menuBarIconChoice: MenuBarIconChoice {
        get { MenuBarIconChoice(stored: defaults.string(forKey: Keys.menuBarIconChoice) ?? "") }
        set { defaults.set(newValue.stored, forKey: Keys.menuBarIconChoice) }
    }

    /// Selected menu-bar icon size. #102: default `.medium` for a fresh
    /// install AND an existing install with no stored value (or a corrupted
    /// one). An explicit stored size still round-trips.
    static var menuBarIconSize: MenuBarIconSize {
        get { EngineSettings(store: defaults).menuBarIconSize }
        set { defaults.set(newValue.rawValue, forKey: Keys.menuBarIconSize) }
    }

    /// Which screen the command runner and Clipboard History open on. Default
    /// `.cursorScreen` (follow the pointer, like Raycast/Ditto).
    static var runnerPlacement: RunnerPlacement {
        get { EngineSettings(store: defaults).runnerPlacement }
        set { defaults.set(newValue.rawValue, forKey: Keys.runnerPlacement) }
    }

    /// Optional modifier required during a drag before it will snap. Default `.none`.
    static var dragSnapModifier: DragSnapModifier {
        get { EngineSettings(store: defaults).dragSnapModifier }
        set { defaults.set(newValue.rawValue, forKey: Keys.dragSnapModifier) }
    }

    static let dragSnapEdgeMarginRange = EngineSettings.dragSnapEdgeMarginRange
    static let dragSnapCornerSizeRange = EngineSettings.dragSnapCornerSizeRange

    /// How far in from a screen edge (px) the cursor triggers an edge snap. Default 8.
    static var dragSnapEdgeMargin: CGFloat {
        get { EngineSettings(store: defaults).dragSnapEdgeMargin }
        set { defaults.set(Double(newValue), forKey: Keys.dragSnapEdgeMargin) }
    }

    /// Side length (px) of the corner squares that snap to quarters. Default 70.
    static var dragSnapCornerSize: CGFloat {
        get { EngineSettings(store: defaults).dragSnapCornerSize }
        set { defaults.set(Double(newValue), forKey: Keys.dragSnapCornerSize) }
    }

    /// Bundle ids of apps that misbehave with AX-driven resize; drag-snap skips them.
    /// Seeded with the usual offenders; user-editable in Settings.
    static let dragSnapDefaultIgnoredBundleIds = [
        "com.mathworks.matlab",
        "com.adobe.illustrator",
        "com.adobe.AfterEffects",
        "com.adobe.Photoshop",
    ]
    static var dragSnapIgnoredBundleIds: [String] {
        get { defaults.object(forKey: Keys.dragSnapIgnoredBundleIds) as? [String] ?? dragSnapDefaultIgnoredBundleIds }
        set { defaults.set(newValue, forKey: Keys.dragSnapIgnoredBundleIds) }
    }

    /// Bundle ids the mouse module leaves alone, one list per scope. Empty by
    /// default — every list empty is what makes the event hot path free.
    static func mouseExceptions(_ scope: MouseScope) -> [String] {
        defaults.object(forKey: Keys.mouseExceptions(scope.rawValue)) as? [String] ?? []
    }
    static func setMouseExceptions(_ ids: [String], for scope: MouseScope) {
        defaults.set(ids, forKey: Keys.mouseExceptions(scope.rawValue))
    }

    /// Scroll inversion, per axis — only wheels are touched, never a trackpad.
    /// Vertical defaults ON so enabling the (opt-in, ships-off) Mouse extension
    /// actually does something; horizontal is the rare one, so it defaults off.
    static var mouseScrollInvertVertical: Bool {
        get { defaults.object(forKey: Keys.mouseScrollInvertVertical) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.mouseScrollInvertVertical) }
    }
    static var mouseScrollInvertHorizontal: Bool {
        get { defaults.bool(forKey: Keys.mouseScrollInvertHorizontal) }
        set { defaults.set(newValue, forKey: Keys.mouseScrollInvertHorizontal) }
    }

    /// Side buttons (thumb buttons 4/5 on the mouse, 3/4 to CoreGraphics) drive
    /// Back/Forward. Defaults ON for the same reason vertical inversion does —
    /// the Mouse extension itself is opt-in and ships disabled, so this toggle
    /// only ever reaches someone who already switched the module on.
    static var mouseSideButtonNavigation: Bool {
        get { defaults.object(forKey: Keys.mouseSideButtonNavigation) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.mouseSideButtonNavigation) }
    }

    /// Drag-to-snap behavior: classic edges/corners (default) or drop-into-zone of
    /// the active custom layout. Absence ⇒ `.edges` (unchanged shipping behavior).
    static var snapMode: SnapMode {
        get { EngineSettings(store: defaults).snapMode }
        set { defaults.set(newValue.rawValue, forKey: Keys.snapMode) }
    }

    static let layoutGapRange = EngineSettings.layoutGapRange

    /// Breathing room (px) between layout zones and the screen edge. Default 8.
    static var layoutGap: CGFloat {
        get { EngineSettings(store: defaults).layoutGap }
        set { defaults.set(Double(newValue), forKey: Keys.layoutGap) }
    }

    /// Persisted custom-layout store. Decode failure or a schema mismatch
    /// (corrupt blob, future version) falls back to built-ins rather than wiping
    /// the feature — a bad read resets to defaults until the next save.
    static var layoutStore: LayoutStore {
        get {
            guard let data = defaults.data(forKey: Keys.layoutStoreJSON),
                  let store = try? JSONDecoder().decode(LayoutStore.self, from: data),
                  store.schemaVersion == LayoutStore.currentSchema else {
                return .builtins
            }
            return store
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            // Data-loss guard: if the stored blob is from a NEWER schema (e.g. a beta
            // build that ran on this machine), this build can't read it and the read
            // path silently falls back to built-ins — overwriting it here would
            // destroy layouts a future/other build owns. Stash the raw bytes once so
            // it can be migrated back, then overwrite. Same-schema saves skip this.
            if let old = defaults.data(forKey: Keys.layoutStoreJSON),
               let v = try? JSONDecoder().decode(SchemaProbe.self, from: old),
               v.schemaVersion > LayoutStore.currentSchema {
                defaults.set(old, forKey: Keys.layoutStoreBackupJSON)
            }
            defaults.set(data, forKey: Keys.layoutStoreJSON)
        }
    }

    /// Menu Bar Management settings (spacing, reveal/hide, chevron). Same
    /// downgrade-safe JSON-in-UserDefaults pattern as `layoutStore`: a corrupt or
    /// newer-schema blob falls back to defaults rather than wiping the feature.
    static var menuBarStore: MenuBarStore {
        get {
            guard let data = defaults.data(forKey: Keys.menuBarStoreJSON),
                  let store = try? JSONDecoder().decode(MenuBarStore.self, from: data),
                  store.schemaVersion == MenuBarStore.currentSchema else {
                return .default
            }
            return store
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            if let old = defaults.data(forKey: Keys.menuBarStoreJSON),
               let v = try? JSONDecoder().decode(SchemaProbe.self, from: old),
               v.schemaVersion > MenuBarStore.currentSchema {
                defaults.set(old, forKey: Keys.menuBarStoreBackupJSON)
            }
            defaults.set(data, forKey: Keys.menuBarStoreJSON)
        }
    }

    /// Cleanup of state nothing reads any more: the removed ordering engine's saved
    /// order and its backup (#132), and macOS's position and visibility memory for the
    /// removed second divider (#398). Nothing is carried over: icons that sat left of that
    /// divider now belong to the hidden section. A no-op once the keys are gone.
    static func migrateMenuBarOrderStore() {
        for key in menuBarCleanupKeys {
            defaults.removeObject(forKey: key)
        }
    }

    /// Dead keys removed on every launch by migrateMenuBarOrderStore. Pinned by
    /// MenuBarTests.testMenuBarCleanupRemovesExactlyTheFourDeadKeys.
    static let menuBarCleanupKeys: [String] = [
        "menuBarOrderStoreJSON", "menuBarOrderStoreBackupJSON",
        "NSStatusItem Preferred Position ProsperMenuBarAlwaysHiddenSeparator",
        "NSStatusItem Visible ProsperMenuBarAlwaysHiddenSeparator",
    ]

    /// Minimal envelope to read just `schemaVersion` from a stored blob without
    /// decoding the whole (possibly newer, unknown-shaped) store.
    private struct SchemaProbe: Decodable { var schemaVersion: Int }

    /// Number of tokens the draft model proposes per speculation round. Library
    /// default is 2; small values suit short inline completions where the per-round
    /// verify overhead dominates. `<= 0` falls back to the library default (2).
    static var numDraftTokens: Int {
        get {
            let v = defaults.integer(forKey: Keys.numDraftTokens)
            return v > 0 ? v : 2
        }
        set { defaults.set(newValue, forKey: Keys.numDraftTokens) }
    }

    // Legacy connection constants retained only for the no-op CoreBridge.initialize
    // compatibility shim. The MLX engine has no host/timeout configuration.
    static let coreHost = "http://127.0.0.1:11434"
    static let coreTimeoutMs = 60_000

    /// Bundle ids where inline autocomplete is fully suppressed by default.
    /// Password managers + editors/IDEs (Tab is semantically critical) + system
    /// surfaces where ghost text is unwanted. See docs/FEATURES.md (security).
    static let defaultDisabledBundleIds: Set<String> = [
        "com.bitwarden.desktop",
        "com.apple.Passwords",        // macOS 15+ Passwords app
        "org.keepassxc.keepassxc",
        "com.google.android.studio",
        "com.apple.dt.Xcode",
        "com.apple.finder",
        "com.apple.Preview",
        "com.apple.iCal",             // Calendar
        "com.apple.systempreferences", // System Settings
        // Code editors — Tab/inline completion is semantically owned by the editor.
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "dev.zed.Zed",
        "com.sublimetext.4",
        "com.jetbrains.intellij",
        // Command runners / launchers — own their own list UI and key handling.
        "com.raycast.macos",
        "com.runningwithcrows.alfred",
        "com.apple.Spotlight",
    ]

    /// Hugging Face MLX model id used by MLXEngine. Defaults to `recommendedModelId`.
    /// Read through the RAM gate (#435): a row this Mac cannot hold reads as the largest
    /// one it can. Not written back: coreModel syncs between Macs, like agentModel.
    static var coreModel: String {
        get {
            let stored = defaults.string(forKey: coreModelOverrideKey)
                ?? defaults.string(forKey: Keys.coreModel) ?? recommendedModelId
            let id = resolveModelId(stored)
            if id != stored, loggedModelResolution.withLock({ $0.insert(stored).inserted }) {
                NSLog("prosper: model %@ needs more RAM than this Mac has (%d GB), using %@",
                      stored, AgentModelRegistry.physicalMemoryGB, id.isEmpty ? "none" : id)
            }
            return id
        }
        set {
            defaults.removeObject(forKey: coreModelOverrideKey) // a user pick ends the step-down
            defaults.set(newValue, forKey: Keys.coreModel)
        }
    }

    /// Per-Mac model the launch fallback steps down to (OQ-38). Not in `SyncedKeys`, so one
    /// Mac's launch death leaves the user's other Macs alone. Absent = unset, "" = no model.
    static let coreModelOverrideKey = "coreModelLocalOverride"

    /// Model id used by the coding agent (a SEPARATE checkpoint from the inline
    /// `coreModel` — bigger, tool-calling-capable, loaded only while an agent run
    /// is active; see ModelResidencyCoordinator). Defaults to
    /// `AgentModelRegistry.defaultId` for this Mac's RAM (#332). The set of selectable ids lives in
    /// `AgentModelRegistry.models` so adding a model is a one-row change there.
    static var agentModel: String {
        // Self-heal via AgentModelRegistry.canonicalId (shared with model(for:)), never written back (#68, #256);
        // #2652: the read rule is the engine reader's.
        get { EngineSettings(store: defaults).agentModel }
        set { defaults.set(newValue, forKey: Keys.agentModel) }
    }

    /// Last working directory chosen for the coding agent. Defaults to the user's
    /// home — the app's `currentDirectoryPath` is `/` when launched as a bundle,
    /// where every command lands outside the sandbox's writable roots.
    static var agentWorkingDirectory: String {
        get { defaults.string(forKey: Keys.agentWorkingDirectory) ?? NSHomeDirectory() }
        set { defaults.set(newValue, forKey: Keys.agentWorkingDirectory) }
    }

    /// Serve dch terminal sessions to the DchTerm app over Tailscale. Off by
    /// default — the server only binds (to the Tailscale interface) when enabled.
    static var remoteTerminalEnabled: Bool {
        get { EngineSettings(store: defaults).remoteTerminalEnabled }
        set { defaults.set(newValue, forKey: Keys.remoteTerminalEnabled) }
    }

    /// Run app-served sessions in a private socket dir (DCH_SOCKET_DIR) so they
    /// do NOT appear in / share with standalone `dch`. Off = shared (the default
    /// the user asked for: terminal-started and app-started sessions intermix).
    static var isolateRemoteSessions: Bool {
        get { EngineSettings(store: defaults).isolateRemoteSessions }
        set { defaults.set(newValue, forKey: Keys.isolateRemoteSessions) }
    }

    /// #2494 (#2489 Q1): the dch shim executable; empty (the default) is the bundled dch. Read through
    /// SessionBackends.configuredPath, which refuses a path that fails its trust check.
    static var sessionBackendPath: String {
        get { EngineSettings(store: defaults).sessionBackendPath }
        set { defaults.set(newValue, forKey: Keys.sessionBackendPath) }
    }

    /// #617 "Sync clipboard history with iPhone". Off by default (absent = off).
    static var clipboardSyncWithPhone: Bool {
        get { EngineSettings(store: defaults).clipboardSyncWithPhone }
        set { defaults.set(newValue, forKey: Keys.clipboardSyncWithPhone) }
    }

    /// #619 "Run commands from iPhone". Off by default (absent = off).
    static var runCommandsFromPhone: Bool {
        get { EngineSettings(store: defaults).runCommandsFromPhone }
        set { defaults.set(newValue, forKey: Keys.runCommandsFromPhone) }
    }

    /// #777 "Allow when Tailscale isn't answering". Off by default (absent = off): a peer is
    /// refused while Tailscale can't be asked. On lets it in; every answer Tailscale gives
    /// (another user, a tagged device, a device it can't vouch for) is still refused.
    static var remoteAllowWhenTailscaleDown: Bool {
        get { EngineSettings(store: defaults).remoteAllowWhenTailscaleDown }
        set { defaults.set(newValue, forKey: Keys.remoteAllowWhenTailscaleDown) }
    }

    /// #617's gate: the phone's clipboard ops exist only while history AND the toggle are on.
    static var clipboardSyncActive: Bool { EngineSettings(store: defaults).clipboardSyncActive }

    /// #523 "Live status on iPhone". Absent key = on: it only posts while signed in
    /// and activated, and the operator asked for it on by default.
    static var liveStatusEnabled: Bool {
        get { EngineSettings(store: defaults).liveStatusEnabled }
        set { defaults.set(newValue, forKey: Keys.liveStatusEnabled) }
    }

    /// #523: this Mac is an activated device of the signed-in account. Set by a
    /// successful POST /activate or a device list holding it; cleared by sign-out and
    /// by a device list without it. Persisted so a launch with no network still knows.
    static var liveStatusActivated: Bool {
        get { defaults.bool(forKey: Keys.liveStatusActivated) }
        set { defaults.set(newValue, forKey: Keys.liveStatusActivated) }
    }

    /// #532: the last seq LiveStatusPublisher sent (ms), so a relaunch after a fast
    /// clock is fixed still posts above what the Worker stored. 0 = none.
    static var liveStatusSeq: Int64 {
        get { (defaults.object(forKey: Keys.liveStatusSeq) as? NSNumber)?.int64Value ?? 0 }
        set { defaults.set(newValue, forKey: Keys.liveStatusSeq) }
    }

    /// Agent Island's "Show sessions" raw value (`AgentIslandSource`); unset or
    /// unknown reads as all sessions. Only matters while isolation is on.
    static var agentIslandSessions: String? {
        get { EngineSettings(store: defaults).agentIslandSessions }
        set { defaults.set(newValue, forKey: Keys.agentIslandSessions) }
    }

    /// Agent Island's row-click raw value (`AgentIslandClick`); unset reads as sessions (#1736).
    static var agentIslandClick: String? {
        get { EngineSettings(store: defaults).agentIslandClick }
        set { defaults.set(newValue, forKey: Keys.agentIslandClick) }
    }

    /// #828: the sidebar sections collapsed in the Agent Sessions window; unset reads as none. #1759: a stored "Sidekicks"
    /// (the title before groups) reads as the Sidekicks group's fold key; the next fold write stores the key instead.
    static var agentWindowCollapsedSections: Set<String> {
        get { EngineSettings(store: defaults).agentWindowCollapsedSections }
        set { defaults.set(newValue.sorted(), forKey: Keys.agentWindowCollapsedSections) }
    }

    /// #847: the folder the window's last new session or shell started in; unset reads as nil.
    static var agentWindowNewSessionFolder: String? {
        get { EngineSettings(store: defaults).agentWindowNewSessionFolder }
        set { defaults.set(newValue, forKey: Keys.agentWindowNewSessionFolder) }
    }

    /// #2526: where a new session or shell starts; unset or unknown reads as the focused session's folder.
    static var agentWindowNewSessionStart: AgentNewSession.StartFolder {
        get { EngineSettings(store: defaults).agentWindowNewSessionStart }
        set { defaults.set(newValue.rawValue, forKey: Keys.agentWindowNewSessionStart) }
    }

    /// #2526: This folder's path (Choose…); unset reads as nil (home).
    static var agentWindowNewSessionFixedFolder: String? {
        get { EngineSettings(store: defaults).agentWindowNewSessionFixedFolder }
        set { defaults.set(newValue, forKey: Keys.agentWindowNewSessionFixedFolder) }
    }

    /// #831 (8.2): the Agent Sessions window's layouts. The window neither loads nor saves them before phase B1.
    static var agentWindowLayouts: PaneLayoutStore {
        get { agentWindowLayouts(in: defaults) }
        set { setAgentWindowLayouts(newValue, in: defaults) }
    }

    /// The blob goes to decode() as read: decode refuses one over its size or nesting cap, and a corrupt one reads as
    /// the default store. `d` is a seam for tests (a private suite); the app passes `defaults`.
    static func agentWindowLayouts(in d: UserDefaults) -> PaneLayoutStore {
        EngineSettings(store: d).agentWindowLayouts
    }

    /// Writes the blob. Before that, a stored blob decode() asks to keep is copied: one with a newer "v" to
    /// `agentWindowLayoutsBackup` (8.2), any other (corrupt, over a cap) to `agentWindowLayoutsCorrupt`, so a corrupt
    /// blob never overwrites a newer version's copy, nor the other way round (entry 898 item c). Each key holds the
    /// latest copy of its case. A copy keeps at most `PaneLayoutStore.maxBlobBytes` (1 MiB) bytes, the prefix; the rest
    /// is dropped (no blob this build writes comes near it; a newer "v" over the cap reads as corrupt). A store that
    /// cannot encode writes nothing.
    static func setAgentWindowLayouts(_ store: PaneLayoutStore, in d: UserDefaults) {
        guard let data = try? store.encode() else { return }
        if let old = d.data(forKey: Keys.agentWindowLayouts), PaneLayoutStore.decode(old).needsBackup {
            let key = PaneLayoutStore.isNewer(old) ? Keys.agentWindowLayoutsBackup : Keys.agentWindowLayoutsCorrupt
            d.set(Data(old.prefix(PaneLayoutStore.maxBlobBytes)), forKey: key)
        }
        d.set(data, forKey: Keys.agentWindowLayouts)
    }

    /// #831 (7.2): the Agent Sessions window's sidebar hidden (⌃⌘S); unset reads as shown. Nothing reads it before B2.
    static var agentWindowSidebarHidden: Bool {
        get { EngineSettings(store: defaults).agentWindowSidebarHidden }
        set { defaults.set(newValue, forKey: Keys.agentWindowSidebarHidden) }
    }

    /// #1378: the Agent Sessions window's style; unset or unknown reads as Borderless (#1478; a stored choice wins).
    static var agentWindowStyle: AgentWindowStyle {
        get { EngineSettings(store: defaults).agentWindowStyle }
        set { defaults.set(newValue.rawValue, forKey: Keys.agentWindowStyle) }
    }

    /// #2546: the Agent Sessions window reopens on the screen it was last on (the autosave frame as it is); off when unset:
    /// it opens on the screen under the pointer (AgentsWindow.followPointer).
    static var agentWindowKeepsLastScreen: Bool {
        get { EngineSettings(store: defaults).agentWindowKeepsLastScreen }
        set { defaults.set(newValue, forKey: Keys.agentWindowKeepsLastScreen) }
    }

    /// #1379: the Agent Sessions sidebar's mode; unset or unknown reads as Full.
    static var agentSidebarMode: AgentSidebarMode {
        get { EngineSettings(store: defaults).agentSidebarMode }
        set { defaults.set(newValue.rawValue, forKey: Keys.agentSidebarMode) }
    }

    /// #1378: Borderless's rounded corners; off (square) when unset (#1478; a stored choice wins).
    static var agentWindowRoundedCorners: Bool {
        get { EngineSettings(store: defaults).agentWindowRoundedCorners }
        set { defaults.set(newValue, forKey: Keys.agentWindowRoundedCorners) }
    }

    /// Agent Island's terminal raw value (`AgentTerminal`); unset or uninstalled
    /// reads as Ghostty when installed, else Terminal.
    static var agentIslandTerminal: String? {
        get { EngineSettings(store: defaults).agentIslandTerminal }
        set { defaults.set(newValue, forKey: Keys.agentIslandTerminal) }
    }

    /// #534: Agent Island's row details. An unset key reads as
    /// `AgentIslandRowDetails()`'s default; a set writes only the keys that
    /// changed, so an untouched toggle keeps following the default.
    static var agentIslandRowDetails: AgentIslandRowDetails {
        get { EngineSettings(store: defaults).agentIslandRowDetails }   // #2652: the engine reader's rule
        set {
            let old = agentIslandRowDetails
            func put(_ new: Bool, _ was: Bool, _ key: String) { if new != was { defaults.set(new, forKey: key) } }
            put(newValue.agents, old.agents, Keys.agentIslandShowAgents)
            put(newValue.openPRs, old.openPRs, Keys.agentIslandShowOpenPRs)
            put(newValue.merged, old.merged, Keys.agentIslandShowMerged)
            put(newValue.model, old.model, Keys.agentIslandShowModel)
            put(newValue.effort, old.effort, Keys.agentIslandShowEffort)
            put(newValue.state, old.state, Keys.agentIslandShowState)
            put(newValue.age, old.age, Keys.agentIslandShowAge)
            put(newValue.shortcut, old.shortcut, Keys.agentIslandShowShortcut)
            put(newValue.shells, old.shells, Keys.agentIslandShowShells)
            put(newValue.questions, old.questions, Keys.agentIslandShowQuestions)
        }
    }

    /// #762: the removed row details' keys (Tasks done, In progress, Queued,
    /// Session name). Removed by AgentIslandController.reload(), so at launch;
    /// a read first, so once they are gone it writes nothing.
    static let retiredRowDetailKeys = ["agentIslandShowTasksDone", "agentIslandShowInProgress",
                                       "agentIslandShowQueued", "agentIslandShowSessionName"]

    static func removeRetiredRowDetailKeys() {
        for key in retiredRowDetailKeys where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
        }
    }

    /// #571: Agent Island's sort; unset or unknown reads as last activity.
    static var agentIslandSort: AgentIslandSort {
        get { EngineSettings(store: defaults).agentIslandSort }
        set { defaults.set(newValue.rawValue, forKey: Keys.agentIslandSort) }
    }

    /// #571: the Sessions / Sidekicks tabs; off when unset.
    static var agentIslandSidekickTabs: Bool {
        get { EngineSettings(store: defaults).agentIslandSidekickTabs }
        set { defaults.set(newValue, forKey: Keys.agentIslandSidekickTabs) }
    }

    /// #2106: Settings > Session list > Hide empty groups: the sidebar leaves out a group with no sessions; off when unset
    /// (operator 2026-11-28: every group shows, so its "\u{22EF}" can start a session in it).
    static var agentIslandHideEmptyGroups: Bool {
        get { EngineSettings(store: defaults).agentIslandHideEmptyGroups }
        set { defaults.set(newValue, forKey: Keys.agentIslandHideEmptyGroups) }
    }

    /// #2790: the preview switch (settings.set only, no control in Settings): Agent Sessions draws a block under its agent.
    static var agentBlocks: Bool {
        get { EngineSettings(store: defaults).agentBlocks }
        set { defaults.set(newValue, forKey: Keys.agentBlocks) }
    }

    /// #1757: the session groups in order. Until a list is stored it reads as the one Sidekicks group with the #571
    /// pattern key (unset: "-qa", prosper-ios's default; empty kept: no split), so a read migrates nothing and the
    /// `agentIslandSidekickPatternUpdated` stamp stays the phone sync's. A stored list that does not decode reads the
    /// same way. Stored and read through SessionGroup.normalized (at most 8, valid names).
    static var agentIslandSessionGroups: [SessionGroup] {
        get { EngineSettings(store: defaults).agentIslandSessionGroups }   // #2652: the engine reader's rule
        set { defaults.set(try? JSONEncoder().encode(SessionGroup.normalized(newValue)), forKey: Keys.agentIslandSessionGroups) }
    }

    /// #2061: each stored group's colour by id (SessionGroup.colors). The Automatic groups' colours are stored the first
    /// time they are handed out, so a later delete or move never repaints them; a removed group's entry goes. Called on a
    /// list change only (the island's regroup and its dch config write), never per draw.
    static func sessionGroupColors() -> [String: String] {
        let list = agentIslandSessionGroups, kept = sessionGroupAutoColors
        let all = SessionGroup.colors(list, auto: kept)
        let auto = all.filter { id, _ in list.contains { $0.id == id && $0.color == nil } }
        if auto != kept { defaults.set(auto, forKey: Keys.agentIslandSessionGroupAutoColors) }
        return all
    }

    /// #2061 r2: the stored Automatic colours, read only (any thread): groupsSync's JSON reads them off main.
    static var sessionGroupAutoColors: [String: String] { EngineSettings(store: defaults).sessionGroupAutoColors }

    /// #1766: whether a list is stored; until then the getter reads the migrated Sidekicks group.
    static var agentIslandSessionGroupsStored: Bool { EngineSettings(store: defaults).agentIslandSessionGroupsStored }

    /// #1788: the dch file's group lines were checked for adoption once (the first sync with a dch that reads them),
    /// whatever that found; after it the file holds Prosper's own lines, never the user's. Per Mac.
    static var agentIslandDchGroupsAdoptChecked: Bool {
        get { EngineSettings(store: defaults).agentIslandDchGroupsAdoptChecked }
        set { defaults.set(newValue, forKey: Keys.agentIslandDchGroupsAdoptChecked) }
    }

    /// #3312: each group's name by id in the dch config Prosper last wrote: an id with another name now is a rename dch has
    /// yet to be told, also after a restart between the save and the write. Any thread (the config queue). Per Mac.
    static var agentIslandDchGroupNames: [String: String] {
        get { EngineSettings(store: defaults).agentIslandDchGroupNames }
        set { defaults.set(newValue, forKey: Keys.agentIslandDchGroupNames) }
    }

    /// #3384: those names with the step that was begun and has no known end, stored before each step (any thread). Per Mac.
    static var agentIslandDchGroupPlaces: DchGroupRename.Places {
        get { EngineSettings(store: defaults).agentIslandDchGroupPlaces }
        set {
            let had = agentIslandDchGroupPlaces
            if newValue.names != had.names { agentIslandDchGroupNames = newValue.names }
            guard newValue.tried != had.tried else { return }
            if newValue.tried.isEmpty { defaults.removeObject(forKey: Keys.agentIslandDchGroupTried) }
            else { defaults.set(newValue.tried, forKey: Keys.agentIslandDchGroupTried) }
        }
    }

    /// #2069: the group 0x2d and the one-pattern field stand for: the first that is not manual-only. A blank Sidekicks
    /// (isOff) counts here, so clearing it keeps the pointer; syncDchConfig picks from the isOff-filtered list instead.
    /// #2652: the rule lives in EngineSettings with the getter that reads it.
    private static func legacyIndex(_ list: [SessionGroup]) -> Int? { EngineSettings.legacyIndex(list) }

    /// #2069 round 2 (QA R2069a F1, n10a): the 0x2d writes that are refused, in the 0x2d error reply.
    static let legacyClearRefused = EngineSettings.legacyClearRefused
    static let legacySidekicksNameTaken = EngineSettings.legacySidekicksNameTaken

    /// #2069 round 2: why a legacy (0x2d) write of `pattern` may not land, nil when it may (EngineSettings.legacyRefusal;
    /// the setter below asks it before it stores).
    static func legacyRefusal(_ pattern: String) -> String? { EngineSettings(store: defaults).legacyRefusal(pattern) }

    /// #571, #1757: the first non-manual group's pattern ("" with none; #2069): Settings' one field (until #1758) and the
    /// phone's 0x2d. Set before a list is stored, it is the #571 key itself; after, it edits that group, and with none a
    /// non-empty pattern (the phone's adopt) adds the Sidekicks group back. A write legacyRefusal refuses stores nothing
    /// (0x2d answers it with an error first; editSessionGroups stores its whole list right after).
    static var agentIslandSidekickPattern: String {
        get { EngineSettings(store: defaults).agentIslandSidekickPattern }
        set {
            guard defaults.object(forKey: Keys.agentIslandSessionGroups) != nil else {
                return defaults.set(newValue, forKey: Keys.agentIslandSidekickPattern)
            }
            guard legacyRefusal(newValue) == nil else { return }
            var list = agentIslandSessionGroups
            if let i = legacyIndex(list) { list[i].pattern = newValue } else if !newValue.isEmpty {
                list.append(SessionGroup(id: SessionGroup.sidekicksID, name: "Sidekicks", pattern: newValue))
            }
            agentIslandSessionGroups = list
        }
    }

    /// #760: ms since epoch of the pattern's last edit here, or the adopted phone's;
    /// unset reads 0 (never edited). Per Mac; the phone syncs it over sidekickSync.
    static var agentIslandSidekickPatternUpdated: Int64 {
        get { EngineSettings(store: defaults).agentIslandSidekickPatternUpdated }
        set { defaults.set(NSNumber(value: newValue), forKey: Keys.agentIslandSidekickPatternUpdated) }
    }

    /// #760: a Settings edit stores the pattern raw and stamps now, or one past the stored
    /// stamp when that is later (a phone clock ahead must not make Mac edits lose, QA #597
    /// INFO-1), saturating at Int64.max so a max stamp ties (Mac keeps) instead of wrapping (INFO-9).
    /// The field echoing the stored value (an adopt it follows) is no edit: nothing written, nothing
    /// re-stamped.
    static func editSidekickPattern(_ pattern: String, now: Date = Date()) {
        guard pattern != agentIslandSidekickPattern else { return }
        let stamp = editStamp(now: now, after: agentIslandSidekickPatternUpdated)
        agentIslandSidekickPattern = pattern
        agentIslandSidekickPatternUpdated = stamp
    }

    /// #760: now in ms, or one past `after` when that is later, saturating at Int64.max (QA #597 INFO-1, INFO-9).
    static func editStamp(now: Date, after: Int64) -> Int64 {
        max(Int64((now.timeIntervalSince1970 * 1000).rounded()), after.addingReportingOverflow(1).overflow ? .max : after + 1)
    }

    /// #760: a phone's winning pattern and its stamp, both verbatim. #1756: it edits group 0, so the groups stamp moves
    /// to it too (never back: a later groups edit keeps winning). #1777 (QA n95): when it rewrites group 0 under a groups
    /// stamp at or past `updated`, the groups stamp moves as an edit (editStamp after both), so the phone re-reads 0x2f.
    static func adoptSidekickPattern(_ pattern: String, updated: Int64, now: Date = Date()) {
        let groups = agentIslandSessionGroupsUpdated, changed = pattern != agentIslandSidekickPattern
        agentIslandSidekickPattern = pattern
        agentIslandSidekickPatternUpdated = updated
        agentIslandSessionGroupsUpdated = changed && groups >= updated ? editStamp(now: now, after: groups) : max(groups, updated)
    }

    /// #1756: ms since epoch of the groups list's last save here, or the adopted phone's; the phone's 0x2f syncs it.
    /// Unset (no list saved since #1756) it reads the sidekick stamp, which stamped the one pattern before. Per Mac.
    static var agentIslandSessionGroupsUpdated: Int64 {
        get { EngineSettings(store: defaults).agentIslandSessionGroupsUpdated }
        set { defaults.set(NSNumber(value: newValue), forKey: Keys.agentIslandSessionGroupsUpdated) }
    }

    /// #1756: a Settings save of the list: group 0's pattern through editSidekickPattern (0x2d's stamp moves only when
    /// it changed), then the list, stamped as an edit.
    static func editSessionGroups(_ list: [SessionGroup], now: Date = Date()) {
        editSidekickPattern(legacyIndex(list).map { list[$0].pattern } ?? "", now: now)
        let stamp = editStamp(now: now, after: agentIslandSessionGroupsUpdated)
        agentIslandSessionGroups = list
        agentIslandSessionGroupsUpdated = stamp
    }

    /// #1756: a phone's winning list and its stamp, verbatim (0x2f). #1777 (QA b1): when group 0's pattern changes, the
    /// sidekick stamp moves to max(itself, updated), else an older 0x2d write would win against the newer list.
    ///
    /// Invariant (#1777): after any edit or adopt, 0x2d's (pattern, stamp) and 0x2f's (groups, stamp) never disagree under
    /// one stamp: a change of group 0 moves the sidekick stamp to >= the groups stamp it came with, and a 0x2d adopt that
    /// rewrites group 0 moves the groups stamp (adoptSidekickPattern), so the phone re-reads.
    static func adoptSessionGroups(_ list: [SessionGroup], updated: Int64, automatic: Set<String> = []) {
        let pattern = agentIslandSidekickPattern, stored = agentIslandSessionGroups
        // #2061: a phone group without a colour (r2: or with one DchGroupsOps.phonePicks read as Automatic) keeps the
        // colour picked here when it keeps its id, unless the phone set it Automatic (#2061 r3: `automatic`, by id).
        agentIslandSessionGroups = list.map { g in
            var g = g
            if g.color == nil, !automatic.contains(g.id) { g.color = stored.first { $0.id == g.id }?.color }
            return g
        }
        agentIslandSessionGroupsUpdated = updated
        if agentIslandSidekickPattern != pattern { agentIslandSidekickPatternUpdated = max(agentIslandSidekickPatternUpdated, updated) }
    }

    /// #606: what New session runs, as typed; "" = unset (inferred, else claude).
    /// Stored trimmed; empty removes the key.
    static var agentIslandNewSessionCommand: String {
        get { EngineSettings(store: defaults).agentIslandNewSessionCommand }
        set {
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty { defaults.removeObject(forKey: Keys.agentIslandNewSessionCommand) }
            else { defaults.set(v, forKey: Keys.agentIslandNewSessionCommand) }
        }
    }

    /// #1997: what the New session form's Codex pick and sessions.new agent codex run; "" = unset (codex).
    /// Stored trimmed; empty removes the key.
    static var agentIslandCodexCommand: String {
        get { EngineSettings(store: defaults).agentIslandCodexCommand }   // #2652: one read rule, the engine reader's
        set {
            let v = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty { defaults.removeObject(forKey: Keys.agentIslandCodexCommand) }
            else { defaults.set(v, forKey: Keys.agentIslandCodexCommand) }
        }
    }

    /// #1228: the model a new Claude session starts with; "" = Claude Code's own default (the key removed).
    /// Saved through AgentIslandPane.commitModel (refused values never reach it); AgentIsland.withModel re-checks it.
    static var agentIslandDefaultModel: String {
        get { EngineSettings(store: defaults).agentIslandDefaultModel }
        set {
            if newValue.isEmpty { defaults.removeObject(forKey: Keys.agentIslandDefaultModel) }
            else { defaults.set(newValue, forKey: Keys.agentIslandDefaultModel) }
        }
    }

    /// #1454: the effort a new Claude session starts with; "" = Claude Code's own (the key removed). AgentIsland.withModel
    /// adds it only when it is one of AgentIsland.effortLevels (the key can be written from outside).
    static var agentIslandDefaultEffort: String {
        get { EngineSettings(store: defaults).agentIslandDefaultEffort }
        set {
            if newValue.isEmpty { defaults.removeObject(forKey: Keys.agentIslandDefaultEffort) }
            else { defaults.set(newValue, forKey: Keys.agentIslandDefaultEffort) }
        }
    }


    /// #1456: Agent Sessions' "Terminal colours": "ghostty" (My Ghostty theme) or "prosper"; unset or unknown reads as Prosper.
    static var agentTerminalColours: String {
        get { EngineSettings(store: defaults).agentTerminalColours }
        set { defaults.set(newValue, forKey: Keys.agentTerminalColours) }
    }

    /// #1463: the X-ray tab the person chose last; unset or unknown reads as Tasks (#2145: the first tab, was Prompts).
    /// #2145: a top tab only (migrateXrayTabs moves a stored Questions or Schedules to the bottom pane).
    static var xrayLastTab: XrayTab {
        get { EngineSettings(store: defaults).xrayLastTab }
        set { defaults.set(newValue.route.top.rawValue, forKey: Keys.xrayLastTab) }
    }

    /// #2145: a last tab of Questions or Schedules (stored before they moved down) becomes the bottom pane's tab, and the
    /// top's Tasks; once, as the value is rewritten.
    static func migrateXrayTabs() { EngineSettings(store: defaults).migrateXrayTabs() }

    /// #1815: X-ray's Prompts hides other agent sessions' messages; on unless set off.
    static var xrayHideAgentMessages: Bool {
        get { EngineSettings(store: defaults).xrayHideAgentMessages }
        set { defaults.set(newValue, forKey: Keys.xrayHideAgentMessages) }
    }

    /// #1623: X-ray ref reads may look issues and pull requests up through gh; on unless set off.
    static var xrayGithubLookups: Bool {
        get { EngineSettings(store: defaults).xrayGithubLookups }
        set { defaults.set(newValue, forKey: Keys.xrayGithubLookups) }
    }

    /// #1923: the Agent Sessions Full sidebar's width in points at UI scale 1.0, nil when unset (the minimum). Outside data:
    /// anything but a finite positive number reads as unset; AgentSidebarWidth clamps the rest. nil removes the key.
    static var agentSidebarWidth: Double? {
        get { EngineSettings(store: defaults).agentSidebarWidth }
        set {
            if let newValue { defaults.set(newValue, forKey: Keys.agentSidebarWidth) }
            else { defaults.removeObject(forKey: Keys.agentSidebarWidth) }
        }
    }

    /// #2055: the X-ray drawer docks beside the terminal, which makes room for it; on unless set off (off: over it, #1351).
    static var xrayDocked: Bool {
        get { EngineSettings(store: defaults).xrayDocked }
        set { defaults.set(newValue, forKey: Keys.xrayDocked) }
    }

    /// #2457: where the X-ray drawer sits; right (the default, #2055's docked or over) unless set to another case.
    static var xrayPlacement: XrayPlacement {
        get { EngineSettings(store: defaults).xrayPlacement }
        set {
            if newValue == .right { defaults.removeObject(forKey: Keys.xrayPlacement) }
            else { defaults.set(newValue.rawValue, forKey: Keys.xrayPlacement) }
        }
    }

    /// #2483: where one band sits: its own key while set, else xrayPlacement (both bands' value: a Mac from before #2483
    /// keeps its drawer where it was, both bands together). An unknown value reads as unset. nil removes the band's key.
    static func xrayBandPlacement(_ band: XrayBand) -> XrayPlacement { EngineSettings(store: defaults).xrayBandPlacement(band) }

    static func setXrayBandPlacement(_ band: XrayBand, _ p: XrayPlacement?) {
        let key = band == .top ? Keys.xrayPlacementTop : Keys.xrayPlacementBottom
        if let p { defaults.set(p.rawValue, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    /// #2457: the drawer band hidden from the header's menu; nil (both shown) unless set to a case. At most one: the type
    /// holds one. nil removes the key.
    static var xrayHiddenBand: XrayBand? {
        get { EngineSettings(store: defaults).xrayHiddenBand }
        set {
            if let newValue { defaults.set(newValue.rawValue, forKey: Keys.xrayHiddenBand) }
            else { defaults.removeObject(forKey: Keys.xrayHiddenBand) }
        }
    }

    /// #2457: the sidebar dock's height as a fraction of the sidebar, nil when unset (the default 1/3). Outside data:
    /// anything but a finite number reads as unset; the dock clamps the rest (XraySidebarDock.height). nil removes the key.
    static var xraySidebarFraction: Double? {
        get { EngineSettings(store: defaults).xraySidebarFraction }
        set { setSplitFraction(newValue, Keys.xraySidebarFraction) }
    }

    /// #2458: the pane area's bottom dock's height as a fraction of the pane area, nil when unset (the default 1/3); read
    /// and clamped as xraySidebarFraction (XraySplit.height). nil removes the key.
    static var xrayDockBottomFraction: Double? {
        get { EngineSettings(store: defaults).xrayDockBottomFraction }
        set { setSplitFraction(newValue, Keys.xrayDockBottomFraction) }
    }

    /// #2521: a band's Quake height as a fraction of the pane's height, nil when unset (the default 40%); read and clamped
    /// as xraySidebarFraction (XraySplit.height). nil removes the key.
    static func xrayQuakeFraction(_ band: XrayBand) -> Double? { EngineSettings(store: defaults).xrayQuakeFraction(band) }

    static func setXrayQuakeFraction(_ band: XrayBand, _ v: Double?) {
        setSplitFraction(v, band == .top ? Keys.xrayQuakeFractionTop : Keys.xrayQuakeFractionBottom)
    }

    private static func setSplitFraction(_ v: Double?, _ key: String) {
        if let v { defaults.set(v, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    /// #2263: the X-ray drawer is open or closed for the whole Agent Sessions window, whichever session it shows. Unset (the
    /// first read after #2263): seeded from the dropped "open with new sessions" setting (on unless set off, #2144), and that
    /// key and #2239's per-session store are removed, once.
    static var xrayDrawerOpen: Bool {
        get { EngineSettings(store: defaults).xrayDrawerOpen }
        set { defaults.set(newValue, forKey: Keys.xrayDrawerOpen) }
    }

    /// #1473: the X-ray drawer's width in points at UI scale 1.0, nil when unset (the default). Outside data (another build
    /// or a hand edit): anything but a finite positive number reads as unset; the drawer clamps the rest. nil removes the key.
    static var xrayDrawerWidth: Double? {
        get { EngineSettings(store: defaults).xrayDrawerWidth }
        set {
            if let newValue { defaults.set(newValue, forKey: Keys.xrayDrawerWidth) }
            else { defaults.removeObject(forKey: Keys.xrayDrawerWidth) }
        }
    }

    /// #2486: one band's drawer width: the top's is xrayDrawerWidth; the bottom's its own key while set, else the top's
    /// (a Mac from before #2486 keeps one width). Read as xrayDrawerWidth (outside data checked); nil when unset.
    static func xrayBandWidth(_ band: XrayBand) -> Double? { EngineSettings(store: defaults).xrayBandWidth(band) }

    /// #2486: the band's own width is stored (the top's: xrayDrawerWidth; the bottom's: its own key, a valid value).
    static func xrayBandWidthSet(_ band: XrayBand) -> Bool { EngineSettings(store: defaults).xrayBandWidthSet(band) }

    /// #2486: one band's width written; nil removes that band's key.
    static func setXrayBandWidth(_ band: XrayBand, _ v: Double?) {
        let key = band == .top ? Keys.xrayDrawerWidth : Keys.xrayDrawerWidthBottom
        if let v { defaults.set(v, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    /// #2066: the drawer's bottom pane height as a fraction of the drawer, nil when unset (the default 0.4). Outside data:
    /// anything but a finite number reads as unset; a number is clamped to 0...1 (0: folded to its strip). nil removes the key.
    static var xrayBottomFraction: Double? {
        get { EngineSettings(store: defaults).xrayBottomFraction }
        set {
            if let newValue { defaults.set(newValue, forKey: Keys.xrayBottomFraction) }
            else { defaults.removeObject(forKey: Keys.xrayBottomFraction) }
        }
    }

    /// #2332: the drawer's top half folded to its tab strip; false unless set to a Bool true. false removes the key.
    static var xrayTopCollapsed: Bool {
        get { EngineSettings(store: defaults).xrayTopCollapsed }
        set {
            if newValue { defaults.set(true, forKey: Keys.xrayTopCollapsed) }
            else { defaults.removeObject(forKey: Keys.xrayTopCollapsed) }
        }
    }

    /// #2066: the bottom pane's chosen tab (#2145: PRs unless set, also for any other value).
    static var xrayBottomTab: XrayBottomTab {
        get { EngineSettings(store: defaults).xrayBottomTab }
        set { defaults.set(newValue.rawValue, forKey: Keys.xrayBottomTab) }
    }

    /// #1109: "builtin" (the default, also for any other value) or "terminal".
    static let textViewerEditWithTerminal = "terminal"
    static var textViewerEditWith: String {
        get { defaults.string(forKey: Keys.textViewerEditWith) ?? "builtin" }
        set { defaults.set(newValue, forKey: Keys.textViewerEditWith) }
    }

    /// #1109: the terminal editor's command, run as a program (R7: as trusted as the shell profile); "" = detected.
    static var textViewerEditorCommand: String {
        get { defaults.string(forKey: Keys.textViewerEditorCommand) ?? "" }
        set {
            let t = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { defaults.removeObject(forKey: Keys.textViewerEditorCommand) } else { defaults.set(t, forKey: Keys.textViewerEditorCommand) }
        }
    }

    /// #2329: the Text Viewer's Full Width (header and View menu): no reading column, the text wraps at the window width.
    static var textViewerFullWidth: Bool {
        get { defaults.bool(forKey: Keys.textViewerFullWidth) }   // absent: the column
        set { defaults.set(newValue, forKey: Keys.textViewerFullWidth) }
    }

    /// OQ-66: Agent Sessions' "Let sessions set the clipboard while you're viewing them"; on when unset.
    static var agentWindowClipboardWrites: Bool {
        get { EngineSettings(store: defaults).agentWindowClipboardWrites }
        set { defaults.set(newValue, forKey: Keys.agentWindowClipboardWrites) }
    }

    /// #895: the Agent Sessions terminal's text size in points, nil when unset (today's 12 x the UI scale). The stored value is
    /// outside data (another build or a hand edit): anything but a finite positive number reads as unset, the rest is clamped
    /// to 8...32 pt. nil removes the key.
    static let agentWindowTerminalFontRange = EngineSettings.agentWindowTerminalFontRange
    static var agentWindowTerminalFontSize: Double? {
        get { EngineSettings(store: defaults).agentWindowTerminalFontSize }
        set {
            if let newValue { defaults.set(newValue, forKey: Keys.agentWindowTerminalFontSize) }
            else { defaults.removeObject(forKey: Keys.agentWindowTerminalFontSize) }
        }
    }

    /// #751: Always allow permission prompts; off when unset.
    static var agentIslandAutoAllow: Bool {
        get { EngineSettings(store: defaults).agentIslandAutoAllow }
        set { defaults.set(newValue, forKey: Keys.agentIslandAutoAllow) }
    }

    /// #1452: Agent Island's inks follow the theme (#1375); off when unset, the island's own colours.
    static var agentIslandFollowsTheme: Bool {
        get { EngineSettings(store: defaults).agentIslandFollowsTheme }
        set { defaults.set(newValue, forKey: Keys.agentIslandFollowsTheme) }
    }

    /// #2041: the X-ray drawer and its cards follow the theme; off when unset, the Agent Island's dark look.
    static var xrayFollowsTheme: Bool {
        get { EngineSettings(store: defaults).xrayFollowsTheme }
        set { defaults.set(newValue, forKey: Keys.xrayFollowsTheme) }
    }

    /// #3300: the island shows the sessions of other Macs; on when unset.
    static var agentIslandOtherMacs: Bool {
        get { EngineSettings(store: defaults).agentIslandOtherMacs }
        set { defaults.set(newValue, forKey: Keys.agentIslandOtherMacs) }
    }

    /// #3300: set when a list first names another Mac, never cleared by itself: without it the island starts no list of its own.
    static var agentIslandOtherMacListed: Bool {
        get { EngineSettings(store: defaults).agentIslandOtherMacListed }
        set { defaults.set(newValue, forKey: Keys.agentIslandOtherMacListed) }
    }

    /// #1552: the island's plan usage line (#1537); on when unset.
    static var agentIslandShowPlanUsage: Bool {
        get { EngineSettings(store: defaults).agentIslandShowPlanUsage }
        set { defaults.set(newValue, forKey: Keys.agentIslandShowPlanUsage) }
    }

    /// MCP servers configured for the coding agent. Stored JSON-encoded; an unreadable
    /// or absent value reads as an empty list (no MCP servers, the default).
    static var mcpServers: [MCPServer] {
        get { EngineSettings(store: defaults).mcpServers }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Keys.agentMCPServers) }
    }

    /// Lifecycle hooks configured for the coding agent. Stored JSON-encoded; an
    /// unreadable or absent value reads as an empty list (no hooks, the default).
    static var hooks: [HookRule] {
        get { EngineSettings(store: defaults).hooks }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Keys.agentHooks) }
    }

    /// Selected agent persona id (system-prompt preset). Defaults to the built-in
    /// "build" persona. The chat header can override per session by writing this.
    static var agentPersona: String {
        get { EngineSettings(store: defaults).agentPersona }
        set { defaults.set(newValue, forKey: Keys.agentPersona) }
    }

    /// Sampling temperature for the coding agent (0 = deterministic). Defaults to
    /// 0.7. Read per-request by the LLM server, so changes apply on the next turn.
    static var agentTemperature: Double {
        get { EngineSettings(store: defaults).agentTemperature }
        set { defaults.set(newValue, forKey: Keys.agentTemperature) }
    }

    /// Nucleus-sampling top-p for the coding agent. Defaults to 1.0 (off).
    static var agentTopP: Double {
        get { EngineSettings(store: defaults).agentTopP }
        set { defaults.set(newValue, forKey: Keys.agentTopP) }
    }

    /// Hide the macOS 27.3 protection notice (#3337). Off by default, per device, only a person changes it.
    static var protectionNoticeHidden: Bool {
        get { defaults.bool(forKey: Keys.protectionNoticeHidden) }
        set { defaults.set(newValue, forKey: Keys.protectionNoticeHidden) }
    }

    /// A `ProtectionNoticeJournal`. It holds app ids: never log it, never put it in a report.
    static var protectionNoticeJournal: Data? {
        get { defaults.data(forKey: Keys.protectionNoticeJournal) }
        set { defaults.set(newValue, forKey: Keys.protectionNoticeJournal) }
    }

    /// Set only by the person's press (#3339's button, `ProtectionNotice.allow()`). Per device, like the two above: not
    /// synced, not in settings.set.
    static var protectionNoticeAllowed: Bool {
        get { defaults.bool(forKey: Keys.protectionNoticeAllowed) }
        set { defaults.set(newValue, forKey: Keys.protectionNoticeAllowed) }
    }

    /// Bypass-all ("YOLO") permission mode: no approvals + full filesystem access.
    /// Per device: not in `SyncedKeys` (#232).
    static var agentBypassAll: Bool {
        get { agentBypassLocal(defaults) }
        set {
            defaults.set(true, forKey: Keys.agentBypassLocal)
            defaults.set(newValue, forKey: Keys.agentBypassAll)
        }
    }

    /// Builds before #232 synced Bypass, and a value that arrived by sync cannot be
    /// told from one set on this Mac, so every device starts at off once.
    static func agentBypassLocal(_ d: UserDefaults) -> Bool {
        if d.bool(forKey: Keys.agentBypassLocal) { return d.bool(forKey: Keys.agentBypassAll) }
        d.set(true, forKey: Keys.agentBypassLocal)
        if d.bool(forKey: Keys.agentBypassAll) {
            d.set(false, forKey: Keys.agentBypassAll)
            Logger(subsystem: "com.prosper.app", category: "Preferences")
                .notice("Bypass reset to off: it is per device from now on")
        }
        return false
    }

    /// codex approval policy when NOT bypassing. Defaults to on-request.
    static var agentApprovalPolicy: String {
        get {
            let v = defaults.string(forKey: Keys.agentApprovalPolicy) ?? "on-request"
            if v == "on-failure" { return "on-request" }     // codex ≥0.162 dropped `on-failure`
            return v == "unless-trusted" ? "untrusted" : v   // legacy rename: codex dropped `unless-trusted`
        }
        set { defaults.set(newValue, forKey: Keys.agentApprovalPolicy) }
    }

    /// Dev override: prefer a Homebrew/PATH codex over the pinned one. Off by default.
    static var agentAllowPathCodex: Bool { defaults.bool(forKey: Keys.agentAllowPathCodex) }

    /// Allow the sandboxed agent to reach the network (workspace-write mode).
    static var agentNetworkAccess: Bool {
        get { EngineSettings(store: defaults).agentNetworkAccess }
        set { defaults.set(newValue, forKey: Keys.agentNetworkAccess) }
    }

    /// Extra writable folders granted on top of the working directory (the granular
    /// permission allowlist). Stored as plain paths.
    static var agentWritableRoots: [String] {
        get { EngineSettings(store: defaults).agentWritableRoots }
        set { defaults.set(newValue, forKey: Keys.agentWritableRoots) }
    }

    /// KV-cache quantization bits for the inline decode path (WS1 memory/speed
    /// lever). `0` = off (full-precision cache, the proven default). Valid library
    /// values are 4 or 8; anything else than {4,8} other than 0 is treated as off.
    static var inlineKVBits: Int {
        get {
            let v = defaults.integer(forKey: Keys.inlineKVBits)
            return (v == 4 || v == 8) ? v : 0
        }
        set { defaults.set(newValue, forKey: Keys.inlineKVBits) }
    }

    /// KV-cache quantization bits for the agent chat path. Agent contexts run
    /// 30–100k tokens where fp16 KV is multi-GB and decode is bandwidth-bound;
    /// 8-bit halves it with negligible quality loss, so unlike the inline path
    /// the default is ON (8). Set 0 to disable, 4 for maximum savings.
    static var agentKVBits: Int {
        get {
            guard defaults.object(forKey: Keys.agentKVBits) != nil else { return 8 }
            let v = defaults.integer(forKey: Keys.agentKVBits)
            return (v == 4 || v == 8) ? v : 0
        }
        set { defaults.set(newValue, forKey: Keys.agentKVBits) }
    }

    static var autocompleteEnabled: Bool {
        get { EngineSettings(store: defaults).autocompleteEnabled }
        set { defaults.set(newValue, forKey: Keys.autocompleteEnabled) }
    }

    /// Whether the coding agent is enabled. When off, its Settings category and
    /// the menu-bar "Coding Agent…" item are hidden. Defaults off so a fresh
    /// install is opt-in.
    static var agentEnabled: Bool {
        get { EngineSettings(store: defaults).agentEnabled }
        set { defaults.set(newValue, forKey: Keys.agentEnabled) }
    }

    /// Whether the System Stats menu-bar monitors are enabled. Off by default —
    /// the whole feature (status items + poller) stays torn down until opted in.
    static var systemStatsEnabled: Bool {
        get { EngineSettings(store: defaults).systemStatsEnabled }
        set { defaults.set(newValue, forKey: Keys.systemStatsEnabled) }
    }

    /// Require a double-press of ⌘Q to quit the frontmost app. On, a built-in
    /// `double_tap` rule for cmd+q is fed to the shared key-rule engine by
    /// `ShortcutRulesStore.apply()`. Absent reads as off (plain ⌘Q passthrough).
    static var doubleTapQuitEnabled: Bool {
        get { EngineSettings(store: defaults).doubleTapQuitEnabled }
        set { defaults.set(newValue, forKey: Keys.doubleTapQuitEnabled) }
    }

    /// Press F2 in Finder to rename the selection (the Windows habit). On, a built-in
    /// `f2 → return` remap scoped to `com.apple.finder` is fed to the shared key-rule
    /// engine by `ShortcutRulesStore.apply()`. Absent reads as off.
    static var finderF2RenameEnabled: Bool {
        get { EngineSettings(store: defaults).finderF2RenameEnabled }
        set { defaults.set(newValue, forKey: Keys.finderF2RenameEnabled) }
    }

    /// ⌘X marks the Finder selection and ⌘V moves it into the front window (the
    /// Windows habit — Finder itself only offers ⌘C then ⌥⌘V). Unlike the F2
    /// remap this one rides the shared keystroke tap and scripts Finder, so it
    /// needs Accessibility AND Automation permission. Absent reads as off.
    static var finderCutPasteEnabled: Bool {
        get { EngineSettings(store: defaults).finderCutPasteEnabled }
        set { defaults.set(newValue, forKey: Keys.finderCutPasteEnabled) }
    }

    /// ⌘V in Finder writes an image on the clipboard out as a PNG file. Rides the
    /// same tap and the same Automation grant as the move above, and is only
    /// consulted when no cut is pending and the pasteboard holds no file URL.
    /// Absent reads as off.
    static var finderPasteImageEnabled: Bool {
        get { EngineSettings(store: defaults).finderPasteImageEnabled }
        set { defaults.set(newValue, forKey: Keys.finderPasteImageEnabled) }
    }

    /// Remap Caps Lock to a hyper key (hold = modifiers, tap = lone action). Off by
    /// default — it installs a global `hidutil` mapping, so it must be opted into.
    static var hyperKeyEnabled: Bool {
        get { EngineSettings(store: defaults).hyperKeyEnabled }
        set { defaults.set(newValue, forKey: Keys.hyperKeyEnabled) }
    }

    /// `HyperMods` bitmask unioned onto whatever key is pressed while Caps Lock is
    /// held. Defaults to ⌃⌥⌘⇧. An empty (or absent) mask reads as the default —
    /// a hyper key with no modifiers would swallow Caps Lock and do nothing.
    static var hyperKeyModifiers: Int {
        get {
            let raw = defaults.integer(forKey: Keys.hyperKeyModifiers)
            return raw == 0 ? HyperMods.all : raw
        }
        set { defaults.set(newValue == 0 ? HyperMods.all : newValue, forKey: Keys.hyperKeyModifiers) }
    }

    /// What a lone tap of the hyper key does. Defaults to Escape — the Caps→Esc
    /// remap is the reason most people reach for this feature.
    static var hyperKeySoloAction: HyperSoloAction {
        get {
            guard let raw = defaults.string(forKey: Keys.hyperKeySoloAction),
                  let value = HyperSoloAction(rawValue: raw) else { return .escape }
            return value
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.hyperKeySoloAction) }
    }

    /// Master switch for the per-app volume mixer. Absent reads as off.
    static var mixerEnabled: Bool {
        get { EngineSettings(store: defaults).mixerEnabled }
        set { defaults.set(newValue, forKey: Keys.mixerEnabled) }
    }

    /// Whether the mixer also shows its menu-bar item. Independent of the master
    /// switch above: the engine keeps running with the icon hidden. Absent reads
    /// as on, so everyone who had the old single toggle enabled keeps the icon.
    static var mixerIconEnabled: Bool {
        get { EngineSettings(store: defaults).mixerIconEnabled }
        set { defaults.set(newValue, forKey: Keys.mixerIconEnabled) }
    }

    /// UID of the microphone the mixer re-selects whenever it is present. Absent
    /// means whatever the system picked wins, and nothing is re-asserted.
    static var mixerPreferredInputDeviceUID: String? {
        get { defaults.string(forKey: Keys.mixerPreferredInputDevice) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Keys.mixerPreferredInputDevice)
            } else {
                defaults.removeObject(forKey: Keys.mixerPreferredInputDevice)
            }
        }
    }

    /// #3400: the height of the kept list in the window of Process Lab, by dragging its border. No Settings pane has it. nil: never moved.
    static var processLabKeptHeight: Double? {
        get { (defaults.object(forKey: Keys.processLabKeptHeight) as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        set { defaults.set(newValue, forKey: Keys.processLabKeptHeight) }
    }

    /// #3481: the widths of the columns in the window of the code, by dragging their edges. No Settings pane has them.
    static var processLabCodeWidths: [String: Double] {
        get { (defaults.dictionary(forKey: Keys.processLabCodeWidths) as? [String: Double] ?? [:]).filter { $0.value.isFinite && $0.value > 0 } }
        set { defaults.set(newValue, forKey: Keys.processLabCodeWidths) }
    }

    /// #3546: the window for scripts: its divider, the help, the size of its text, and the file name of the chosen script. No Settings pane has it.
    static var processLabScripts: [String: Any] {
        get { defaults.dictionary(forKey: Keys.processLabScripts) ?? [:] }
        set { defaults.set(newValue, forKey: Keys.processLabScripts) }
    }

    /// #3497: the options of the last search for ways in Process Lab, for each program under a sum over its name. No address and no
    /// offset. No Settings pane has them.
    static var processLabPathChoices: [Data] {
        get { defaults.array(forKey: Keys.processLabPathChoices) as? [Data] ?? [] }
        set { defaults.set(newValue, forKey: Keys.processLabPathChoices) }
    }

    /// #3444: the paths of the lists of Process Lab opened or saved last, the newest first. Of this Mac only; no Settings pane has it.
    static var processLabRecentLists: [String] {
        get { defaults.stringArray(forKey: Keys.processLabRecentLists) ?? [] }
        set { defaults.set(newValue, forKey: Keys.processLabRecentLists) }
    }

    /// #3573: the value types a person made in Process Lab, as the text of `OwnTypesKept`, which also bounds it. Only its sheet writes it; no
    /// Settings pane has it. What somebody else put there is given as text too, so that it is not taken for nothing.
    static var processLabOwnTypes: String? {
        get { defaults.string(forKey: Keys.processLabOwnTypes) ?? defaults.object(forKey: Keys.processLabOwnTypes).map { String(describing: $0) } }
        set { defaults.set(newValue, forKey: Keys.processLabOwnTypes) }
    }

    /// #3558: the short text before the first start of the practice program was read. No Settings pane has it.
    static var processLabPracticeTold: Bool {
        get { defaults.bool(forKey: Keys.processLabPracticeTold) }
        set { defaults.set(newValue, forKey: Keys.processLabPracticeTold) }
    }

    /// #3025: the Process Inspector's refresh interval, chosen in its window; milliseconds. No Settings pane has it.
    static var processInspectorInterval: ProcessInterval {
        get { ProcessInterval(stored: defaults.object(forKey: Keys.processInspectorInterval)) }
        set { defaults.set(newValue.rawValue, forKey: Keys.processInspectorInterval) }
    }

    /// #3202: that the person turned on the facts of all programs, and which version registered the helper. It turns nothing on: macOS
    /// and the helper say what is on. No Settings pane, no control channel and no sync has it.
    static var processInspectorHelper: ProcessHelperSwitch.Kept? {
        get { ProcessHelperSwitch.Kept(stored: defaults.object(forKey: Keys.processInspectorHelper)) }
        set {
            if let newValue { defaults.set(newValue.stored, forKey: Keys.processInspectorHelper) } else { defaults.removeObject(forKey: Keys.processInspectorHelper) }
        }
    }

    /// #3561: the switch of Memory Contents in the Process Inspector. Off at first. It opens nothing: the person is asked for each program.
    /// No Settings pane, no control channel and no sync has it.
    static var processInspectorMemory: Bool {
        get { defaults.bool(forKey: Keys.processInspectorMemory) }
        set { defaults.set(newValue, forKey: Keys.processInspectorMemory) }
    }

    /// #3442: which notices of programs and services come, and their rules. Per Mac; no control channel has them.
    static var processInspectorNotices: ProcessNoticeChoice {
        get { ProcessNoticeChoice(stored: defaults.object(forKey: Keys.processInspectorNotices)) }
        set { defaults.set(newValue.stored, forKey: Keys.processInspectorNotices) }
    }
    /// #3442: the files of the launchd folders with their labels, as they were last. nil: no notice of services is wanted.
    static var processInspectorKnownServices: ProcessNoticeServices.Known? {
        get { ProcessNoticeServices.Known(stored: defaults.object(forKey: Keys.processInspectorKnownServices)) }
        set {
            if let newValue { defaults.set(newValue.stored, forKey: Keys.processInspectorKnownServices) } else { defaults.removeObject(forKey: Keys.processInspectorKnownServices) }
        }
    }

    /// #3229: where Search Online of the Process Inspector sends a program's name.
    static var processInspectorSearchEngine: ProcessSearchEngine {
        get { EngineSettings(store: defaults).processInspectorSearchEngine }
        set { defaults.set(newValue.rawValue, forKey: Keys.processInspectorSearchEngine) }
    }

    /// #3440: the item of the Process Inspector in the menu bar, and its meters from left to right.
    static var processInspectorMenuBar: ProcessMenuBarChoice {
        get {
            ProcessMenuBarChoice(isOn: EngineSettings(store: defaults).processInspectorMenuBar,
                                 meters: ProcessMenuBarChoice.meters(stored: defaults.object(forKey: Keys.processInspectorMenuBarMeters)))
        }
        set {
            defaults.set(newValue.isOn, forKey: Keys.processInspectorMenuBar)
            defaults.set(newValue.meters.map(\.stored), forKey: Keys.processInspectorMenuBarMeters)
        }
    }

    /// #3087: the columns of the Process Inspector's table in their order, chosen in its window. No Settings pane has it.
    static var processInspectorColumns: [ProcessColumn] {
        get { ProcessColumn.shown(stored: defaults.object(forKey: Keys.processInspectorColumns)) }
        set { defaults.set(newValue.map(\.rawValue), forKey: Keys.processInspectorColumns) }
    }

    /// #3230: the widths of its columns that the person changed, by the names of the columns. No Settings pane has it.
    static var processInspectorColumnWidths: [String: Double] {
        get { ProcessColumnWidths.known(defaults.object(forKey: Keys.processInspectorColumnWidths)) }
        set { defaults.set(newValue, forKey: Keys.processInspectorColumnWidths) }
    }

    /// #3090: the sets of columns the person has kept under a name, in the order they were made. No Settings pane has it.
    static var processInspectorColumnSets: [ProcessColumnSet] {
        get { ProcessColumnSet.sets(stored: defaults.object(forKey: Keys.processInspectorColumnSets)) }
        set { defaults.set(newValue.map(\.kept), forKey: Keys.processInspectorColumnSets) }
    }

    /// #3122: the page shown last in the window of a single program. No Settings pane has it.
    static var processInspectorPage: ProcessPage {
        get { ProcessPage(stored: defaults.object(forKey: Keys.processInspectorPage)) }
        set { defaults.set(newValue.rawValue, forKey: Keys.processInspectorPage) }
    }

    /// #3441: the small window of the menu bar item: its section, size, place, pin and "Refresh Automatically". No Settings pane has it.
    static var processInspectorSmall: ProcessSmallLayout {
        get { ProcessSmallLayout(stored: defaults.object(forKey: Keys.processInspectorSmall)) }
        set { defaults.set(newValue.kept, forKey: Keys.processInspectorSmall) }
    }

    /// #3100: the name of the section shown last in System Information; "": the summary. No Settings pane has it.
    static var processInspectorSystemPage: String {
        get { defaults.object(forKey: Keys.processInspectorSystemPage) as? String ?? "" }
        set { defaults.set(newValue, forKey: Keys.processInspectorSystemPage) }
    }

    /// #3147: the names of the sections of System Information as the person put them; empty: the usual order. No Settings pane has it.
    static var processInspectorSystemOrder: [String] {
        get { defaults.object(forKey: Keys.processInspectorSystemOrder) as? [String] ?? [] }
        set { defaults.set(newValue, forKey: Keys.processInspectorSystemOrder) }
    }

    /// #3429: how often System Information reads the Mac. No Settings pane has it.
    static var processInspectorSystemInterval: ProcessInterval {
        get { ProcessInterval(stored: defaults.object(forKey: Keys.processInspectorSystemInterval), usual: SystemRefresh.usual) }
        set { defaults.set(newValue.rawValue, forKey: Keys.processInspectorSystemInterval) }
    }

    /// #3138: one graph per core on the CPU page of System Information. No Settings pane has it.
    static var processInspectorSystemCores: Bool {
        get { defaults.object(forKey: Keys.processInspectorSystemCores) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Keys.processInspectorSystemCores) }
    }

    /// #3128: sort, folded groups and column widths of the Statistics page. No Settings pane has it.
    static var processInspectorStatistics: ProcessStatisticsLayout {
        get { ProcessStatisticsLayout(stored: defaults.object(forKey: Keys.processInspectorStatistics)) }
        set { defaults.set(newValue.kept, forKey: Keys.processInspectorStatistics) }
    }

    /// #3129: columns, widths and sort of the lists in the window of one program, by the name of the page. No Settings pane has it.
    static func processInspectorList(_ page: String) -> PlainListLayout {
        PlainListLayout(stored: defaults.dictionary(forKey: Keys.processInspectorLists)?[page])
    }
    static func keepProcessInspectorList(_ page: String, _ layout: PlainListLayout) {
        var all = defaults.dictionary(forKey: Keys.processInspectorLists) ?? [:]
        all[page] = layout.kept
        defaults.set(all, forKey: Keys.processInspectorLists)
    }

    /// #3238: the sets of columns of the other lists, by the name of the list. Beside `processInspectorLists`, which an older
    /// Prosper writes anew without what it does not know. No Settings pane has it.
    static func processInspectorSets(of list: String) -> [ProcessColumnSet] {
        ProcessColumnSet.sets(stored: defaults.dictionary(forKey: Keys.processInspectorListSets)?[list])
    }
    static func keepProcessInspectorSets(of list: String, _ sets: [ProcessColumnSet]) {
        var all = defaults.dictionary(forKey: Keys.processInspectorListSets) ?? [:]
        all[list] = sets.isEmpty ? nil : sets.map(\.kept)
        defaults.set(all, forKey: Keys.processInspectorListSets)
    }

    /// #3094: what the Process Inspector shows around its table, chosen in its View menu. No Settings pane has it.
    static var processInspectorFrame: ProcessFrame.Settings {
        get {
            ProcessFrame.Settings(showsToolbar: defaults.object(forKey: Keys.processInspectorToolbar) as? Bool ?? true,
                                  showsStatusBar: defaults.object(forKey: Keys.processInspectorStatusBar) as? Bool ?? true,
                                  isOnTop: defaults.object(forKey: Keys.processInspectorOnTop) as? Bool ?? false,
                                  tab: defaults.object(forKey: Keys.processInspectorTab) as? String ?? "",
                                  graphsOff: ProcessToolGraph.off(stored: defaults.object(forKey: Keys.processInspectorGraphsOff)),
                                  graphsOn: ProcessToolGraph.on(stored: defaults.object(forKey: Keys.processInspectorGraphsOn)),
                                  hides: ProcessHideRule.on(stored: defaults.object(forKey: Keys.processInspectorHides)),
                                  scrollsToNew: defaults.object(forKey: Keys.processInspectorScrollsToNew) as? Bool ?? false,
                                  fields: ProcessStatusField.on(stored: defaults.object(forKey: Keys.processInspectorStatusFields)),
                                  tools: ProcessToolList.names(stored: defaults.object(forKey: Keys.processInspectorTools)),
                                  toolLabels: (defaults.object(forKey: Keys.processInspectorToolLabels) as? String).flatMap(ProcessToolLabels.init) ?? .selected,
                                  opacity: ProcessFrame.Settings.opacity(stored: defaults.object(forKey: Keys.processInspectorOpacity)),
                                  sortsChildren: defaults.object(forKey: Keys.processInspectorSortsChildren) as? Bool ?? false,
                                  sortsRoots: defaults.object(forKey: Keys.processInspectorSortsRoots) as? Bool ?? false,
                                  foldsAtStart: defaults.object(forKey: Keys.processInspectorFoldsAtStart) as? Bool ?? false,
                                  sumsClosed: defaults.object(forKey: Keys.processInspectorSumsClosed) as? Bool ?? true,
                                  hasClassicGraphs: defaults.object(forKey: Keys.processInspectorClassicGraphs) as? Bool ?? false,
                                  hasSearchBox: defaults.object(forKey: Keys.processInspectorSearchBox) as? Bool ?? true,
                                  startsInSearch: defaults.object(forKey: Keys.processInspectorStartsInSearch) as? Bool ?? false,
                                  tipsArguments: defaults.object(forKey: Keys.processInspectorTipsArguments) as? Bool ?? false,
                                  tabOrder: ProcessTabOrder.names(stored: defaults.object(forKey: Keys.processInspectorTabOrder)),
                                  asksToEnd: defaults.object(forKey: Keys.processInspectorAsksToEnd) as? Bool ?? true,
                                  markSeconds: ProcessMarkTime.known(defaults.object(forKey: Keys.processInspectorMarkSeconds)),
                                  boldKinds: ProcessRowKind.bold(stored: defaults.object(forKey: Keys.processInspectorBoldKinds)),
                                  graphsHaveText: defaults.object(forKey: Keys.processInspectorGraphText) as? Bool ?? true,
                                  graphsHavePeak: defaults.object(forKey: Keys.processInspectorGraphPeak) as? Bool ?? true,
                                  graphsAreFixed: defaults.object(forKey: Keys.processInspectorGraphFixed) as? Bool ?? false,
                                  hasHeaderTotals: defaults.object(forKey: Keys.processInspectorHeaderTotals) as? Bool ?? true)
        }
        set {
            defaults.set(newValue.showsToolbar, forKey: Keys.processInspectorToolbar)
            defaults.set(newValue.showsStatusBar, forKey: Keys.processInspectorStatusBar)
            defaults.set(newValue.isOnTop, forKey: Keys.processInspectorOnTop)
            defaults.set(newValue.tab, forKey: Keys.processInspectorTab)
            defaults.set(newValue.graphsOff.sorted(), forKey: Keys.processInspectorGraphsOff)
            defaults.set(newValue.graphsOn.sorted(), forKey: Keys.processInspectorGraphsOn)
            defaults.set(newValue.hides.map(\.rawValue).sorted(), forKey: Keys.processInspectorHides)
            defaults.set(newValue.scrollsToNew, forKey: Keys.processInspectorScrollsToNew)
            defaults.set(newValue.fields.map(\.rawValue).sorted(), forKey: Keys.processInspectorStatusFields)
            if let tools = ProcessToolList.kept(newValue.tools) {
                defaults.set(tools, forKey: Keys.processInspectorTools)
            } else {
                defaults.removeObject(forKey: Keys.processInspectorTools)
            }
            defaults.set(newValue.toolLabels.rawValue, forKey: Keys.processInspectorToolLabels)
            defaults.set(newValue.opacity, forKey: Keys.processInspectorOpacity)
            defaults.set(newValue.sortsChildren, forKey: Keys.processInspectorSortsChildren)
            defaults.set(newValue.sortsRoots, forKey: Keys.processInspectorSortsRoots)
            defaults.set(newValue.foldsAtStart, forKey: Keys.processInspectorFoldsAtStart)
            defaults.set(newValue.sumsClosed, forKey: Keys.processInspectorSumsClosed)
            defaults.set(newValue.hasClassicGraphs, forKey: Keys.processInspectorClassicGraphs)
            defaults.set(newValue.hasSearchBox, forKey: Keys.processInspectorSearchBox)
            defaults.set(newValue.startsInSearch, forKey: Keys.processInspectorStartsInSearch)
            defaults.set(newValue.tipsArguments, forKey: Keys.processInspectorTipsArguments)
            defaults.set(newValue.tabOrder, forKey: Keys.processInspectorTabOrder)
            defaults.set(newValue.asksToEnd, forKey: Keys.processInspectorAsksToEnd)
            defaults.set(newValue.markSeconds, forKey: Keys.processInspectorMarkSeconds)
            defaults.set(newValue.boldKinds.map(\.rawValue).sorted(), forKey: Keys.processInspectorBoldKinds)
            defaults.set(newValue.graphsHaveText, forKey: Keys.processInspectorGraphText)
            defaults.set(newValue.graphsHavePeak, forKey: Keys.processInspectorGraphPeak)
            defaults.set(newValue.graphsAreFixed, forKey: Keys.processInspectorGraphFixed)
            defaults.set(newValue.hasHeaderTotals, forKey: Keys.processInspectorHeaderTotals)
        }
    }

    /// #3167: the kind of file that a list was saved as last. No Settings pane has it.
    static var processInspectorSaveKind: ProcessListKind {
        get { defaults.string(forKey: Keys.processInspectorSaveKind).flatMap(ProcessListKind.init) ?? .text }
        set { defaults.set(newValue.rawValue, forKey: Keys.processInspectorSaveKind) }
    }

    /// #3091: the row colours of the Process Inspector that are switched off, in its window. No Settings pane has it.
    static var processInspectorColoursOff: Set<ProcessRowKind> {
        get { ProcessRowKind.off(stored: defaults.object(forKey: Keys.processInspectorColoursOff)) }
        set { defaults.set(newValue.map(\.rawValue).sorted(), forKey: Keys.processInspectorColoursOff) }
    }

    /// Base sampling period (seconds) for every System Stats module. Higher = less
    /// CPU. Default 5s (#769, was 3s; a saved choice stays — the default is this getter's
    /// fallback, nothing is registered, so only users with no saved value move). The poller tiers off this: fast metrics
    /// (CPU/RAM/Net/GPU) sample at this rate, temps/power at `statsSensorsInterval`,
    /// battery far slower — so one knob scales the whole cost profile. Clamped 1…10s.
    static var statsRefreshInterval: Double {
        get { EngineSettings(store: defaults).statsRefreshInterval }
        set { defaults.set(Swift.min(10, Swift.max(1, newValue)), forKey: Keys.statsRefreshInterval) }
    }

    /// Sampling period (seconds) for the slow metrics (temps + power). SMC/IOReport
    /// reads are the priciest tick work, so they default to a lazy 10s (#769, was 5s); users who want
    /// livelier temps can lower it. Effective cadence rounds to a multiple of
    /// `statsRefreshInterval` and can never be faster than it. Clamped 1…10s.
    static var statsSensorsInterval: Double {
        get { EngineSettings(store: defaults).statsSensorsInterval }
        set { defaults.set(Swift.min(10, Swift.max(1, newValue)), forKey: Keys.statsSensorsInterval) }
    }

    /// Whether the user has opted into MANUAL fan control. Default OFF — fan writes
    /// go to thermal hardware as root, so nothing touches a fan until this is
    /// explicitly enabled (with a confirmation prompt). Turning it off resets every
    /// fan to OS thermal control.
    static var fanManualEnabled: Bool {
        get { defaults.bool(forKey: Keys.fanManualEnabled) }   // absent → false
        set { defaults.set(newValue, forKey: Keys.fanManualEnabled) }
    }

    /// One-time acknowledgement that the user understands manual fan control writes
    /// hardware as root and can overheat. Once granted, re-engaging manual (e.g.
    /// after toggling back to Automatic) goes straight to the unlock instead of
    /// re-showing the risk prompt every time — consent persists, the per-engage
    /// hardware safety (the thermalmonitord unlock handoff, reset-on-sleep) does not
    /// depend on it.
    static var fanManualConsent: Bool {
        get { defaults.bool(forKey: Keys.fanManualConsent) }   // absent → false
        set { defaults.set(newValue, forKey: Keys.fanManualConsent) }
    }

    /// Saved per-fan manual target RPM, keyed by SMC fan index. Re-applied on launch
    /// and after wake (the daemon never persists fan state — NO save-state on its
    /// side — so the app is the single owner of intent). Stored as a [String: Double]
    /// dictionary in UserDefaults.
    static var fanTargets: [Int: Double] {
        get {
            let raw = defaults.dictionary(forKey: Keys.fanTargets) as? [String: Double] ?? [:]
            // #1223: one unusable saved speed, or one non-canonical key (#393: "1", "01" and "+1" all parse to
            // 1 and would trap uniqueKeysWithValues), is damage: no targets at all, never a split with that fan
            // on macOS and the others pinned. Readers see no targets: a re-apply engages nothing, and on its next
            // tick the recovery turns manual off and hands every fan back, pinned or not (R1223-3), unless an
            // engage is in flight (it saves new targets or hands back itself). The raw value is not rewritten.
            guard raw.values.allSatisfy(FanRPM.usable),
                  raw.keys.allSatisfy({ Int($0).map(String.init) == $0 }) else { return [:] }
            return Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in
                Int(k).flatMap { String($0) == k ? ($0, v) : nil }
            })
        }
        set {
            let raw = Dictionary(uniqueKeysWithValues: newValue.map { (String($0.key), $0.value) })
            defaults.set(raw, forKey: Keys.fanTargets)
        }
    }

    /// Opt-in fast manual re-engage: switching fans back to Automatic keeps the
    /// M1–M4 fan-controller unlock (`Ftst=1`) so the next manual engage skips the
    /// ~8 s thermalmonitord yield. Default OFF — the held unlock suppresses part of
    /// the OS's fan reclaim while it stands, so it's a deliberate trade the user
    /// makes; the daemon supervises it like a manual pin and fully releases it on
    /// app quit/crash, sleep, disable, and daemon cold start.
    static var fanHoldUnlock: Bool {
        get { defaults.bool(forKey: Keys.fanHoldUnlock) }   // absent → false
        set { defaults.set(newValue, forKey: Keys.fanHoldUnlock) }
    }

    /// Entry 981 (OQ-142 b): the helper's overheat latch refused a manual speed, and the app has not read the Mac
    /// below the helper's re-arm line since. The latch itself lives only in the helper's memory, so a relaunch holds
    /// the saved speed on this instead (`FanControlHelper.launchTripHold`). Cleared by that reading and by Automatic.
    static var fanTripHeld: Bool {
        get { defaults.bool(forKey: Keys.fanTripHeld) }   // absent → false
        set { defaults.set(newValue, forKey: Keys.fanTripHeld) }
    }

    /// Temperature list order in the Sensors popup. true (default) → the curated
    /// named order the sensors resolve in (CPU efficiency/performance cores, GPU,
    /// memory, misc — exelban-style); false → hottest first.
    static var sensorsNamedOrder: Bool {
        get { defaults.object(forKey: Keys.sensorsNamedOrder) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Keys.sensorsNamedOrder) }
    }

    /// Name of the temperature sensor the user pinned as the Sensors headline (menu
    /// bar + popup big readout). nil → auto-pick the hottest live sensor (skipping
    /// static calibration references). Stored by sensor name; an absent/renamed
    /// sensor falls back to auto.
    static var sensorsHeadlineSensor: String? {
        get { EngineSettings(store: defaults).sensorsHeadlineSensor }
        set {
            if let v = newValue { defaults.set(v, forKey: Keys.sensorsHeadlineSensor) }
            else { defaults.removeObject(forKey: Keys.sensorsHeadlineSensor) }
        }
    }

    /// Whether Prosper registers as a login item (SMAppService). The actual
    /// registration state is owned by `LaunchAtLogin`; this mirrors user intent.
    static var launchAtLogin: Bool {
        get { EngineSettings(store: defaults).launchAtLogin }
        set { defaults.set(newValue, forKey: Keys.launchAtLogin) }
    }

    /// Max length band for inline completions. Defaults to medium.
    static var completionLength: CompletionLength {
        get { EngineSettings(store: defaults).completionLength }
        set { defaults.set(newValue.rawValue, forKey: Keys.completionLength) }
    }

    /// Modifier for the numbered quick-select shortcuts. Defaults to Command.
    static var quickSelectModifier: QuickSelectModifier {
        get { EngineSettings(store: defaults).quickSelectModifier }
        set { defaults.set(newValue.rawValue, forKey: Keys.quickSelectModifier) }
    }

    /// Free-form user instructions appended to the completion system prompt
    /// (tone, language, style). Empty by default.
    static var customInstructions: String {
        get { defaults.string(forKey: Keys.customInstructions) ?? "" }
        set { defaults.set(newValue, forKey: Keys.customInstructions) }
    }

    /// The user's name, woven into the completion system prompt so the model
    /// continues text in the first person where appropriate. Optional; `""`
    /// means unset and contributes nothing. See `structuredPersonaBlock`.
    static var userName: String {
        get { defaults.string(forKey: Keys.userName) ?? "" }
        set { defaults.set(newValue, forKey: Keys.userName) }
    }

    /// The language(s) the user writes in (e.g. "English, Bulgarian"), used to
    /// steer the completion toward the right language/spelling. Optional; `""`
    /// means unset. Free-form so the user can phrase it naturally.
    static var userLanguages: String {
        get { defaults.string(forKey: Keys.userLanguages) ?? "" }
        set { defaults.set(newValue, forKey: Keys.userLanguages) }
    }

    /// The user's preferred voice/tone (e.g. "friendly, professional, concise"),
    /// used to bias the completion's register. Optional; `""` means unset.
    static var voiceStyle: String {
        get { defaults.string(forKey: Keys.voiceStyle) ?? "" }
        set { defaults.set(newValue, forKey: Keys.voiceStyle) }
    }

    /// A short, structured persona snippet rendered from the *set* personalization
    /// fields (`userName`, `userLanguages`, `voiceStyle`) only — each unset field
    /// is silently skipped. Prepended (ahead of the free-form `customInstructions`
    /// / per-app text) to the addendum that augments the completion system prompt.
    ///
    /// Returns `""` when every field is unset, so the common no-persona path leaves
    /// the system prompt byte-identical to before. Sentences are space-joined into
    /// one compact line, e.g. `"The user's name is Vince. They write in English,
    /// Bulgarian. Preferred voice: concise."`.
    static var structuredPersonaBlock: String {
        var parts: [String] = []
        let name = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { parts.append("The user's name is \(name).") }
        let langs = userLanguages.trimmingCharacters(in: .whitespacesAndNewlines)
        if !langs.isEmpty { parts.append("They write in \(langs).") }
        let voice = voiceStyle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !voice.isEmpty { parts.append("Preferred voice: \(voice).") }
        return parts.joined(separator: " ")
    }

    /// Bundle ids where autocomplete is suppressed. Seeded with the secure
    /// defaults on first read so users start protected; editable thereafter.
    static var disabledBundleIds: Set<String> {
        get {
            if let stored = defaults.array(forKey: Keys.disabledBundleIds) as? [String] {
                return Set(stored)
            }
            return defaultDisabledBundleIds
        }
        set { defaults.set(Array(newValue), forKey: Keys.disabledBundleIds) }
    }

    /// Bundle ids where the Tab key is never swallowed (suggestions may still
    /// show; accept only via →). Empty by default.
    static var disableTabBundleIds: Set<String> {
        get {
            let stored = defaults.array(forKey: Keys.disableTabBundleIds) as? [String] ?? []
            return Set(stored)
        }
        set { defaults.set(Array(newValue), forKey: Keys.disableTabBundleIds) }
    }

    /// Whether inline completions are enabled by default across all apps. When
    /// off, completions show only in apps explicitly added to `enabledBundleIds`
    /// (per-app opt-in). Defaults to true.
    static var completionsEnabledByDefault: Bool {
        get { EngineSettings(store: defaults).completionsEnabledByDefault }
        set { defaults.set(newValue, forKey: Keys.completionsEnabledByDefault) }
    }

    /// Bundle ids explicitly opted in when `completionsEnabledByDefault` is off.
    static var enabledBundleIds: Set<String> {
        get {
            let stored = defaults.array(forKey: Keys.enabledBundleIds) as? [String] ?? []
            return Set(stored)
        }
        set { defaults.set(Array(newValue), forKey: Keys.enabledBundleIds) }
    }

    /// Whether clipboard text is included as context in the completion prompt.
    static var useClipboardContext: Bool {
        get { EngineSettings(store: defaults).useClipboardContext }
        set { defaults.set(newValue, forKey: Keys.useClipboardContext) }
    }

    /// Whether completions are offered when text exists after the caret
    /// (mid-line). When off, suggestions show only at end-of-line. Default true.
    static var midlineCompletionsEnabled: Bool {
        get { EngineSettings(store: defaults).midlineCompletionsEnabled }
        set { defaults.set(newValue, forKey: Keys.midlineCompletionsEnabled) }
    }

    /// Whether typing `:name` offers an emoji completion. Default true.
    static var emojiSuggestionsEnabled: Bool {
        get { EngineSettings(store: defaults).emojiSuggestionsEnabled }
        set { defaults.set(newValue, forKey: Keys.emojiSuggestionsEnabled) }
    }

    /// Append a space after accepting the FINAL word of a suggestion with Tab, so
    /// the user can keep typing the next word without pressing Space themselves.
    /// Default false (matches the raw insertion behavior).
    static var trailingSpaceAfterWordAccept: Bool {
        get { EngineSettings(store: defaults).trailingSpaceAfterWordAccept }
        set { defaults.set(newValue, forKey: Keys.trailingSpaceAfterWordAccept) }
    }

    /// Whether to suppress completions when the word at the caret looks
    /// misspelled (NSSpellChecker). Default false.
    static var suppressOnTypo: Bool {
        get { EngineSettings(store: defaults).suppressOnTypo }
        set { defaults.set(newValue, forKey: Keys.suppressOnTypo) }
    }

    /// True if autocomplete should be suppressed for the given bundle id.
    static func isAutocompleteDisabled(forBundleId bundleId: String?) -> Bool {
        guard let bundleId else { return false }
        if disabledBundleIds.contains(bundleId) { return true }
        // Per-app opt-in mode: suppress everywhere except explicitly enabled apps.
        if !completionsEnabledByDefault && !enabledBundleIds.contains(bundleId) {
            return true
        }
        return false
    }

    /// True if Tab must not be swallowed for the given bundle id.
    static func isTabDisabled(forBundleId bundleId: String?) -> Bool {
        guard let bundleId else { return false }
        return disableTabBundleIds.contains(bundleId)
    }

    /// Whether to record accepted completions to the local (GRDB) typing-history
    /// store for word-choice personalization. **On by default** (local-only store;
    /// "Delete All" in Settings clears it).
    static var collectTypingHistory: Bool {
        get { EngineSettings(store: defaults).collectTypingHistory }
        set { defaults.set(newValue, forKey: Keys.collectTypingHistory) }
    }

    /// How strongly to bias completions toward the user's frequent words
    /// (0 = off … 1 = max). Default 0.5. Only used when `collectTypingHistory` is on.
    static var personalizeWordChoice: Double {
        get { EngineSettings(store: defaults).personalizeWordChoice }
        set { defaults.set(newValue, forKey: Keys.personalizeWordChoice) }
    }

    /// Browser hosts (e.g. `bank.com`) where inline completions are suppressed.
    /// Matched as a suffix so `bank.com` also covers `secure.bank.com`.
    static var disabledDomains: Set<String> {
        get {
            let stored = defaults.array(forKey: Keys.disabledDomains) as? [String] ?? []
            return Set(stored)
        }
        set { defaults.set(Array(newValue), forKey: Keys.disabledDomains) }
    }

    /// True if the given browser host is in the disabled-domains list (suffix match).
    static func isDomainDisabled(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        for d in disabledDomains {
            let dom = d.lowercased()
            if host == dom || host.hasSuffix("." + dom) { return true }
        }
        return false
    }

    /// Whether Sparkle checks for updates automatically in the background.
    /// Default true (matches the reference app); user-controllable in Settings → About.
    static var automaticUpdateChecks: Bool {
        get { EngineSettings(store: defaults).automaticUpdateChecks }
        set { defaults.set(newValue, forKey: Keys.automaticUpdateChecks) }
    }

    /// Whether the updater also accepts pre-release (beta) builds. Default **false**
    /// — users track the stable channel. When true, Sparkle is allowed the `beta`
    /// appcast channel (see `AppUpdater`/`UpdaterChannelDelegate`), so it picks up
    /// the highest of stable *or* beta. User-controllable in Settings → About.
    static var allowBetaUpdates: Bool {
        get { EngineSettings(store: defaults).allowBetaUpdates }
        set { defaults.set(newValue, forKey: Keys.allowBetaUpdates) }
    }

    /// Clipboard history capture. **On by default** (concealed/transient types are
    /// always skipped; disable in Settings → General).
    static var clipboardHistoryEnabled: Bool {
        get { EngineSettings(store: defaults).clipboardHistoryEnabled }   // #2652: ProsperCore's default, the engine reader's rule
        set { defaults.set(newValue, forKey: Keys.clipboardHistoryEnabled) }
    }

    /// Max retained *unpinned* clipboard entries; oldest evicted beyond this.
    /// **Defaults to 500.** Clamped to a sane range so a stray value can't make
    /// the store unbounded or empty. Pinned entries are exempt from the cap.
    static let clipboardHistoryMaxRange = SettingsKeys.Defaults.clipboardHistoryMaxRange
    static var clipboardHistoryMaxItems: Int {
        get { EngineSettings(store: defaults).clipboardHistoryMaxItems }
        set {
            let clamped = min(max(newValue, clipboardHistoryMaxRange.lowerBound),
                              clipboardHistoryMaxRange.upperBound)
            defaults.set(clamped, forKey: Keys.clipboardHistoryMaxItems)
        }
    }

    // MARK: - Snippets

    /// Master switch for the Snippets feature (library + palette + expansion).
    /// **On by default**; the library/palette are passive, and inline expansion is
    /// additionally gated by `snippetsAutoExpand` (off by default).
    static var snippetsEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.snippetsEnabled) == nil { return SettingsKeys.Defaults.snippetsEnabled }
            return defaults.bool(forKey: Keys.snippetsEnabled)
        }
        set { defaults.set(newValue, forKey: Keys.snippetsEnabled) }
    }

    /// Whether typing a snippet keyword auto-expands it in place, system-wide.
    /// **Off by default** (Alfred parity — opt-in).
    static var snippetsAutoExpand: Bool {
        get {
            if defaults.object(forKey: Keys.snippetsAutoExpand) == nil { return SettingsKeys.Defaults.snippetsAutoExpand }
            return defaults.bool(forKey: Keys.snippetsAutoExpand)
        }
        set { defaults.set(newValue, forKey: Keys.snippetsAutoExpand) }
    }

    /// When true a keyword fires only after a trailing word-boundary delimiter
    /// (Alfred bare-keyword style). **Off by default** (immediate, Raycast style).
    static var snippetsExpandOnWordBoundary: Bool {
        get {
            if defaults.object(forKey: Keys.snippetsExpandOnWordBoundary) == nil {
                return SettingsKeys.Defaults.snippetsExpandOnWordBoundary
            }
            return defaults.bool(forKey: Keys.snippetsExpandOnWordBoundary)
        }
        set { defaults.set(newValue, forKey: Keys.snippetsExpandOnWordBoundary) }
    }

    /// Whether the prior clipboard is restored after a paste-based expansion.
    /// **On by default.**
    static var snippetsRestoreClipboard: Bool {
        get {
            if defaults.object(forKey: Keys.snippetsRestoreClipboard) == nil { return SettingsKeys.Defaults.snippetsRestoreClipboard }
            return defaults.bool(forKey: Keys.snippetsRestoreClipboard)
        }
        set { defaults.set(newValue, forKey: Keys.snippetsRestoreClipboard) }
    }

    /// #732: macOS Text Replacements join snippet search and expansion (read-only). **On by default.**
    /// A change bumps the snippet token so the expander rebuilds its keywords.
    static var snippetsTextReplacements: Bool {
        get {
            if defaults.object(forKey: Keys.snippetsTextReplacements) == nil { return true }
            return defaults.bool(forKey: Keys.snippetsTextReplacements)
        }
        set {
            defaults.set(newValue, forKey: Keys.snippetsTextReplacements)
            SnippetStore.touch()
        }
    }

    /// Bundle ids where inline snippet expansion is suppressed. Seeded with the
    /// secure defaults on first read; editable thereafter.
    static var snippetsIgnoredBundleIds: Set<String> {
        get {
            if let stored = defaults.array(forKey: Keys.snippetsIgnoredBundleIds) as? [String] {
                return Set(stored)
            }
            return defaultSnippetsIgnoredBundleIds
        }
        set { defaults.set(Array(newValue), forKey: Keys.snippetsIgnoredBundleIds) }
    }

    // MARK: - Vision / screenshot context

    /// Whether a screenshot of the region around the caret is fed to the model as
    /// extra context (multimodal gemma4 path). **Off by default** (privacy +
    /// requires Screen Recording permission + heavier inference).
    static var useScreenshotContext: Bool {
        get { EngineSettings(store: defaults).useScreenshotContext }
        set { defaults.set(newValue, forKey: Keys.useScreenshotContext) }
    }

    /// Whether to sample colors near the caret so the ghost text blends with the
    /// host UI (light/dark adaptation). **On by default** (degrades to nil without
    /// Screen Recording permission).
    static var improveAppearanceFromScreenshot: Bool {
        get { EngineSettings(store: defaults).improveAppearanceFromScreenshot }
        set { defaults.set(newValue, forKey: Keys.improveAppearanceFromScreenshot) }
    }

    /// Whether on-screen text near the caret is recognized (Vision/ANE OCR) and fed
    /// to the text model as extra context. Recovers context in Electron/Chromium
    /// apps (Slack, Notion, VS Code) where the Accessibility API exposes little.
    /// Cheaper than the multimodal image path and works with the text-only model.
    /// **Off by default** (privacy + requires Screen Recording permission).
    static var useOCRContext: Bool {
        get { EngineSettings(store: defaults).useOCRContext }
        set { defaults.set(newValue, forKey: Keys.useOCRContext) }
    }

    // MARK: - UI toggles

    /// Whether the menu-bar status icon is shown. Default true. When off the app
    /// keeps running headless (still reachable via hotkeys).
    static var showMenuBarIcon: Bool {
        get { EngineSettings(store: defaults).showMenuBarIcon }
        set { defaults.set(newValue, forKey: Keys.showMenuBarIcon) }
    }

    /// Whether a temporary Dock icon (and Cmd-Tab entry) appears while a Prosper
    /// window is on screen, so backgrounded windows can be switched back to.
    /// Default true. When off the app stays a pure `.accessory` agent (no Dock
    /// tile, not in Cmd-Tab) even with a window open.
    static var showDockIcon: Bool {
        get { EngineSettings(store: defaults).showDockIcon }
        set { defaults.set(newValue, forKey: Keys.showDockIcon) }
    }

    /// Whether a small floating accessory button appears near the active text
    /// field for quick access to the menu. **On by default.**
    static var showAccessoryButton: Bool {
        get { EngineSettings(store: defaults).showAccessoryButton }
        set { defaults.set(newValue, forKey: Keys.showAccessoryButton) }
    }

    /// Whether a left mouse click anywhere dismisses the ghost suggestion and
    /// the accessory indicator immediately (the click is about to move focus or
    /// the caret). **On by default.**
    static var dismissOverlaysOnClick: Bool {
        get { EngineSettings(store: defaults).dismissOverlaysOnClick }
        set { defaults.set(newValue, forKey: Keys.dismissOverlaysOnClick) }
    }

    /// Whether suspected typos at the caret are shown struck-through with a
    /// suggested fix beside them (accept replaces the word). **On by default.**
    static var showSuggestedFixes: Bool {
        get { EngineSettings(store: defaults).showSuggestedFixes }
        set { defaults.set(newValue, forKey: Keys.showSuggestedFixes) }
    }

    // MARK: - Emoji presentation

    /// Preferred skin tone applied to skin-tone-capable emoji. Default `.none`.
    static var emojiSkinTone: EmojiSkinTone {
        get { EngineSettings(store: defaults).emojiSkinTone }
        set { defaults.set(newValue.rawValue, forKey: Keys.emojiSkinTone) }
    }

    /// Preferred gender for gendered emoji. Default `.male`.
    static var emojiGender: EmojiGender {
        get { EngineSettings(store: defaults).emojiGender }
        set { defaults.set(newValue.rawValue, forKey: Keys.emojiGender) }
    }

    // MARK: - Per-app overrides

    /// Bundle ids that use the alternate (clipboard-paste) insertion path for
    /// accepted completions, for apps that mishandle synthesized unicode typing.
    static var improveCompatBundleIds: Set<String> {
        get {
            let stored = defaults.array(forKey: Keys.improveCompatBundleIds) as? [String] ?? []
            return Set(stored)
        }
        set { defaults.set(Array(newValue), forKey: Keys.improveCompatBundleIds) }
    }

    /// True if the given bundle id should use the compatibility insertion path.
    static func usesCompatInsertion(forBundleId bundleId: String?) -> Bool {
        guard let bundleId else { return false }
        return improveCompatBundleIds.contains(bundleId)
    }

    /// Per-app custom-instruction addenda (bundle id → text), supplementing the
    /// global `customInstructions`.
    static var perAppCustomInstructions: [String: String] {
        get { defaults.dictionary(forKey: Keys.perAppCustomInstructions) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Keys.perAppCustomInstructions) }
    }

    /// Effective custom instructions for a bundle id: global text plus any
    /// per-app addendum (both trimmed; joined with a blank line).
    static func effectiveCustomInstructions(forBundleId bundleId: String?) -> String {
        let global = customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bundleId,
              let perApp = perAppCustomInstructions[bundleId]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !perApp.isEmpty else { return global }
        return global.isEmpty ? perApp : global + "\n\n" + perApp
    }

    // MARK: - Migration flags

    /// True once the one-time migration of ~/Documents/huggingface into
    /// ~/.config/prosper/hf has been attempted. See `ModelPaths.bootstrap()`.
    static var modelDirMigrated: Bool {
        get { defaults.bool(forKey: Keys.modelDirMigrated) }
        set { defaults.set(newValue, forKey: Keys.modelDirMigrated) }
    }

    /// True once the legacy scattered per-app prefs (`perAppCustomInstructions`,
    /// `disabledBundleIds`/`enabledBundleIds`, `disableTabBundleIds`) have been
    /// migrated into the consolidated `AppOverrideStore` (WS3). The legacy accessors
    /// keep working as fallback reads (see `AppOverrideResolver`), so nothing breaks
    /// if migration is skipped or partial.
    static var appOverridesMigrated: Bool {
        get { defaults.bool(forKey: Keys.appOverridesMigrated) }
        set { defaults.set(newValue, forKey: Keys.appOverridesMigrated) }
    }

    /// Per-app "enhanced UI helped" feedback signal (WS4). Maps a bundle id to
    /// `true` once forcing `AXEnhancedUserInterface` / `AXManualAccessibility` on
    /// that app was followed by a successful caret resolution. One boolean per
    /// bundle id, written by `AXEnhancedUI.recordCaretOutcome`; consumed by a
    /// future Settings hint ("forcing enhanced UI likely helped here"). Read-only
    /// signal — it never gates behavior.
    static var enhancedUIHelped: [String: Bool] {
        get { defaults.dictionary(forKey: Keys.enhancedUIHelped) as? [String: Bool] ?? [:] }
        set { defaults.set(newValue, forKey: Keys.enhancedUIHelped) }
    }

    // MARK: - On-device LoRA personalization (WS6)

    /// Master switch for on-device LoRA *training* (WS6). **Off by default.** When
    /// off, no training data is fed to a trainer and `LoRATrainer.train()` returns
    /// `.skipped`. Collection of training samples is gated separately on
    /// `collectTypingHistory` (samples are stored regardless of this flag, so a
    /// later opt-in can train on already-collected accepted completions).
    static var loraEnabled: Bool {
        get { defaults.bool(forKey: Keys.loraEnabled) } // absent → false
        set { defaults.set(newValue, forKey: Keys.loraEnabled) }
    }

    /// Whether a trained LoRA adapter is *served* at inference (WS6). **Off by
    /// default.** When off, `MLXEngine` never loads the adapter and inference is
    /// byte-identical to the base model. Flipped off automatically by the A/B
    /// auto-disable guard when the adapter underperforms the baseline.
    static var loraServingActive: Bool {
        get { defaults.bool(forKey: Keys.loraServingActive) } // absent → false
        set { defaults.set(newValue, forKey: Keys.loraServingActive) }
    }

    /// LoRA rank (adapter bottleneck width). Default 8. `<= 0` falls back to 8.
    static var loraRank: Int {
        get { let v = defaults.integer(forKey: Keys.loraRank); return v > 0 ? v : 8 }
        set { defaults.set(newValue, forKey: Keys.loraRank) }
    }

    /// Number of top transformer layers to attach LoRA to. Default 8. `<= 0` → 8.
    static var loraNumLayers: Int {
        get { let v = defaults.integer(forKey: Keys.loraNumLayers); return v > 0 ? v : 8 }
        set { defaults.set(newValue, forKey: Keys.loraNumLayers) }
    }

    /// Training iterations per `LoRATrainer.train()` run. Default 200. `<= 0` → 200.
    static var loraIterations: Int {
        get { let v = defaults.integer(forKey: Keys.loraIterations); return v > 0 ? v : 200 }
        set { defaults.set(newValue, forKey: Keys.loraIterations) }
    }

    /// Minimum accepted-sample count required before training runs. Default 50.
    /// `<= 0` → 50.
    static var loraMinSamples: Int {
        get { let v = defaults.integer(forKey: Keys.loraMinSamples); return v > 0 ? v : 50 }
        set { defaults.set(newValue, forKey: Keys.loraMinSamples) }
    }

    /// Minimum per-arm shown count before the A/B auto-disable guard can act.
    /// Default 100. `<= 0` → 100.
    static var loraABMinSamples: Int {
        get { let v = defaults.integer(forKey: Keys.loraABMinSamples); return v > 0 ? v : 100 }
        set { defaults.set(newValue, forKey: Keys.loraABMinSamples) }
    }

    /// Timestamp of the last successful LoRA training run, or nil if never trained.
    static var loraLastTrained: Date? {
        get { defaults.object(forKey: Keys.loraLastTrained) as? Date }
        set { defaults.set(newValue, forKey: Keys.loraLastTrained) }
    }

    /// A/B rolling counters: completions shown / accepted while the adapter was
    /// active (`adapter`) vs. while it was inactive / base model (`baseline`).
    /// Used by `LoRAEvaluator` to auto-disable an adapter that underperforms.
    static var loraAdapterShown: Int {
        get { defaults.integer(forKey: Keys.loraAdapterShown) }
        set { defaults.set(newValue, forKey: Keys.loraAdapterShown) }
    }
    static var loraAdapterAccepted: Int {
        get { defaults.integer(forKey: Keys.loraAdapterAccepted) }
        set { defaults.set(newValue, forKey: Keys.loraAdapterAccepted) }
    }
    static var loraBaselineShown: Int {
        get { defaults.integer(forKey: Keys.loraBaselineShown) }
        set { defaults.set(newValue, forKey: Keys.loraBaselineShown) }
    }
    static var loraBaselineAccepted: Int {
        get { defaults.integer(forKey: Keys.loraBaselineAccepted) }
        set { defaults.set(newValue, forKey: Keys.loraBaselineAccepted) }
    }

    // MARK: - Analytics (opt-out)

    /// Whether anonymous, opt-out usage analytics are sent (Aptabase). **On by
    /// default** — the user can disable it in Settings → Analytics, which also shows
    /// the exact payload. Only counters/booleans + an anonymous id are sent; never
    /// PII. See Analytics/AnalyticsService.swift.
    static var analyticsEnabled: Bool {
        get { EngineSettings(store: defaults).analyticsEnabled }
        set { defaults.set(newValue, forKey: Keys.analyticsEnabled) }
    }

    /// Sanitizes a Hugging Face model id into a single safe path component for the
    /// per-model adapter directory (mirrors the `models--…` blob-dir convention but
    /// flat). E.g. `mlx-community/gemma-4-e2b-it-6bit` → `mlx-community--gemma-4-e2b-it-6bit`.
    static func sanitizedModelId(_ id: String) -> String {
        id.replacingOccurrences(of: "/", with: "--")
    }
}
