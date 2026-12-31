import ProsperClipboard
import ProsperControl
import Foundation
import ProsperDCH
import ProsperEngineKernel
import ProsperCore

/// #1810: one user-facing setting as the control channel sees it. Value and write go through the real store
/// (Preferences, ThemeStore, SettingsHooks), never a copy; `set == nil` means the Settings control has side
/// effects the channel cannot repeat exactly, so the setting is readable here but changed only in Settings.
/// Secrets (Keychain items, tokens, the sync encryption key, ccpool secrets) are never declared here.
struct ControlSetting {
    enum Kind {
        case bool
        case number(ClosedRange<Double>, integer: Bool)
        case choice([String])
        /// Free text, trimmed. `refusal` says why a value is not taken (nil: it is); `summary` says what is.
        case text(summary: String, refusal: @Sendable (String) -> String?)
    }

    let key: String
    let title: String
    let section: String
    let kind: Kind
    let defaultValue: ControlJSON
    let get: @MainActor () -> ControlJSON
    let set: (@MainActor (ControlJSON) -> Void)?
    /// #2790: what the setting does, for one with no control in Settings; nil: its title says it.
    var summary: String? = nil

    var typeName: String {
        switch kind {
        case .bool: "boolean"
        case .number(_, let integer): integer ? "integer" : "number"
        case .choice: "string"
        case .text: "text"
        }
    }

    /// The value in the setting's own form, or an error naming what it accepts.
    func checked(_ v: ControlJSON) throws -> ControlJSON {
        switch (kind, v) {
        case (.bool, .bool): return v
        case (.number(let r, let integer), .number(let n)):
            guard n.isFinite, r.contains(n) else { throw ControlError("\(key) must be between \(r.lowerBound) and \(r.upperBound)") }
            guard !integer || n == n.rounded() else { throw ControlError("\(key) must be a whole number") }
            return v
        case (.choice(let allowed), .string(let s)):
            guard allowed.contains(s) else { throw ControlError("\(key) must be one of \(allowed.map { $0.isEmpty ? "\"\"" : $0 }.joined(separator: ", "))") }
            return v
        case (.text(_, let refusal), .string(let s)):
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if let why = refusal(t) { throw ControlError("\(key): \(why)") }
            return .string(t)
        default:
            throw ControlError("\(key) must be \(typeName), got \(v.typeName)")
        }
    }

    @MainActor var row: ControlJSON {
        var o: [String: ControlJSON] = [
            "key": .string(key), "title": .string(title), "section": .string(section), "type": .string(typeName),
            "value": get(), "default": defaultValue, "writable": .bool(set != nil),
        ]
        if let summary { o["summary"] = .string(summary) }
        switch kind {
        case .bool: break
        case .number(let r, _): o["min"] = .number(r.lowerBound); o["max"] = .number(r.upperBound)
        case .choice(let allowed): o["allowed"] = .array(allowed.map { .string($0) })
        case .text(let summary, _): o["summary"] = .string(summary)
        }
        return .object(o)
    }
}

extension ControlSetting {
    static func bool(_ key: String, _ title: String, _ section: String, _ def: Bool, summary: String? = nil,
                     get: @escaping @MainActor () -> Bool, set: (@MainActor (Bool) -> Void)?) -> ControlSetting {
        var write: (@MainActor (ControlJSON) -> Void)?
        if let set { write = { v in if case .bool(let b) = v { set(b) } } }
        return ControlSetting(key: key, title: title, section: section, kind: .bool, defaultValue: .bool(def),
                              get: { .bool(get()) }, set: write, summary: summary)
    }

    static func number(_ key: String, _ title: String, _ section: String, _ def: Double, _ range: ClosedRange<Double>,
                       integer: Bool = false, get: @escaping @MainActor () -> Double,
                       set: (@MainActor (Double) -> Void)?) -> ControlSetting {
        var write: (@MainActor (ControlJSON) -> Void)?
        if let set { write = { v in if case .number(let n) = v { set(n) } } }
        return ControlSetting(key: key, title: title, section: section, kind: .number(range, integer: integer), defaultValue: .number(def),
                              get: { .number(get()) }, set: write)
    }

    /// Allowed values come from the store's own enum, so a new case shows up here without an edit.
    static func choice<E: RawRepresentable & CaseIterable>(_ key: String, _ title: String, _ section: String, _ def: E,
                                                          get: @escaping @MainActor () -> E,
                                                          set: (@MainActor (E) -> Void)?) -> ControlSetting where E.RawValue == String {
        var write: (@MainActor (ControlJSON) -> Void)?
        if let set { write = { v in if case .string(let r) = v, let e = E(rawValue: r) { set(e) } } }
        return ControlSetting(key: key, title: title, section: section, kind: .choice(E.allCases.map(\.rawValue)),
                              defaultValue: .string(def.rawValue), get: { .string(get().rawValue) }, set: write)
    }
}

/// #1810: settings.schema / settings.get / settings.set over the real stores. Built on demand per call: no
/// observers, no cache, nothing runs while no agent asks.
enum ControlSettings {
    /// Settings pane labels (from `nativeSettingsIndex`) that are not a value this channel exposes, each with why.
    /// ControlSettingsTests fails for a pane control that is neither a schema title nor listed here.
    static let notSettings: [String: String] = [
        "Accessibility": "permission status, granted in System Settings",
        "Screen Recording": "permission status, granted in System Settings",
        "Notifications": "permission status, granted in System Settings",
        "System Audio Recording": "permission status, granted in System Settings",
        "Enabled in System Settings but still not trusted?": "a repair button",
        "Prosper Remote": "a link to the iPhone app",
        "Pair iPhone": "the Mac's key (#3272): shown on screen only, and only a person in Settings makes a new one",
        "New key: pair your iPhone again": "a line about the Mac's key (#3272), gone once a person has seen the new code",
        "Stored entries": "a count",
        "Status": "account status readout",
        "Status refreshes by": "account status readout",
        "Sign out": "an account action",
        "Delete account": "an account action",
        "Buy me a coffee": "a link",
        "GitHub Sponsors": "a link",
        "Sync my settings across devices": "needs sign-in and the encryption key; changed in Settings only",
        "Encryption key": "secret: never readable",
        "Last sync": "a readout",
        "Last sent": "a readout",
        "Next send": "a readout",
        "Send now": "an action (actions.run)",
        "Mute every microphone": "live device state, not a stored setting (actions.run)",
        "Next sound output": "a shortcut row; the outputs list is device state",
        "Nothing hidden": "an empty-list placeholder",
        "Alert output": "a system device choice, not a Prosper setting",
        "Preferred input": "a device id that exists only while that microphone is attached",
        "Number alignment": "a per-stat layout list, edited in Settings",
        "Add a meter": "a list of meters in their order (#3440), edited in Settings",
        "Let agents control Prosper": "the agent-control switch itself (#1808): a person changes it in Settings",
        "Show a card for each change": "what the person sees of the agents' changes (#3353): only a person turns it off, in Settings",
        AgentSignIns.setting: "lets agents ask the iPhone for a sign-in (#3255): only a person turns it on, in Settings, and no command reads or writes it",
        "Prosper Remote messages": "lets messages from the phone into sessions (#2776): a person changes it in Settings",
        "New programs": "notices of the Process Inspector (#3442): only a person turns them on, in Settings",
        "Ended programs": "notices of the Process Inspector (#3442): only a person turns them on, in Settings",
        "New services": "notices of the Process Inspector (#3442): only a person turns them on, in Settings",
        "Removed services": "notices of the Process Inspector (#3442): only a person turns them on, in Settings",
        "Sound with a notice": "goes with the notices of the Process Inspector (#3442)",
        "Default session": "a free-text session name for those messages: changed in Settings or on the phone",
    ]

    @MainActor static func all() -> [ControlSetting] {
        let hooks = SettingsHooks.shared
        let theme = ThemeStore.shared
        var r: [ControlSetting] = []
        // General
        r.append(contentsOf: [
            .bool("launchAtLogin", "Launch at login", "General", true, get: { EngineSettings.current.launchAtLogin }, set: nil),
            .bool("showMenuBarIcon", "Show menu bar icon", "General", true, get: { EngineSettings.current.showMenuBarIcon }, set: nil),
            .bool("showDockIcon", "Show Dock icon while a window is open", "General", true, get: { EngineSettings.current.showDockIcon }, set: nil),
            .choice("runnerPlacement", "Panel placement", "General", RunnerPlacement.cursorScreen,
                    get: { EngineSettings.current.runnerPlacement }, set: { Preferences.runnerPlacement = $0 }),
            .choice("quickSelectModifier", "Quick-select modifier", "General", QuickSelectModifier.command,
                    get: { EngineSettings.current.quickSelectModifier }, set: { Preferences.quickSelectModifier = $0 }),
            .bool(SettingsKeys.clipboardHistoryEnabled, "Enable clipboard history", "General", SettingsKeys.Defaults.clipboardHistoryEnabled,
                  get: { EngineSettings.current.clipboardHistoryEnabled }, set: nil),
            .number(SettingsKeys.clipboardHistoryMaxItems, "History size", "General",
                    Double(SettingsKeys.Defaults.clipboardHistoryMaxItems),
                    Double(SettingsKeys.Defaults.clipboardHistoryMaxRange.lowerBound)...Double(SettingsKeys.Defaults.clipboardHistoryMaxRange.upperBound),
                    integer: true, get: { Double(EngineSettings.current.clipboardHistoryMaxItems) }, set: nil),
            .bool("useClipboardContext", "Use clipboard text as completion context", "General", false,
                  get: { EngineSettings.current.useClipboardContext }, set: { Preferences.useClipboardContext = $0 }),
            .bool("remoteTerminalEnabled", "Serve sessions over Tailscale", "General", false, get: { EngineSettings.current.remoteTerminalEnabled }, set: nil),
            .bool("isolateRemoteSessions", "Isolate sessions", "General", false,
                  get: { EngineSettings.current.isolateRemoteSessions }, set: nil),
            .bool("liveStatusEnabled", "Live status on iPhone", "General", true, get: { EngineSettings.current.liveStatusEnabled }, set: nil),
            .bool("clipboardSyncWithPhone", "Sync clipboard history with iPhone", "General", false,
                  get: { EngineSettings.current.clipboardSyncWithPhone }, set: nil),
            .bool("runCommandsFromPhone", "Run commands from iPhone", "General", false,
                  get: { EngineSettings.current.runCommandsFromPhone }, set: nil),
            .bool("remoteAllowWhenTailscaleDown", "Allow when Tailscale isn't answering", "General", false,
                  get: { EngineSettings.current.remoteAllowWhenTailscaleDown }, set: nil),
            .bool("autocompleteEnabled", "Inline autocomplete", "General", false,
                  get: { EngineSettings.current.autocompleteEnabled }, set: { Preferences.autocompleteEnabled = $0; hooks.onAutocompleteChanged?($0) }),
            .bool("agentEnabled", "Coding agent", "General", false,
                  get: { EngineSettings.current.agentEnabled }, set: { Preferences.agentEnabled = $0 }),
            .bool("perfDiagnosticsEnabled", "Record performance diagnostics", "General", false,
                  get: { EngineSettings.current.perfDiagnosticsEnabled },
                  set: { Preferences.perfDiagnosticsEnabled = $0; PerfRecorder.shared.apply() }),
            // #2791: no set: web pages for agents are the person's to allow, so an agent cannot turn them on for itself.
            .bool("agentBrowserPane", AgentWebPages.setting, "General", false,
                  summary: "web.* and the browser pane beside a session; only a person turns it on, in Settings",
                  get: { EngineSettings.current.agentBrowserPane }, set: nil),
        ] as [ControlSetting])
        // Shortcuts
        r.append(contentsOf: [
            .bool("hyperKeyEnabled", "Hold Caps Lock as a hyper key", "Shortcuts", false,
                  get: { EngineSettings.current.hyperKeyEnabled }, set: { Preferences.hyperKeyEnabled = $0; hooks.onHyperKeyChanged?($0) }),
            .bool("doubleTapQuitEnabled", "Require a double-tap of \u{2318}Q to quit", "Shortcuts", false,
                  get: { EngineSettings.current.doubleTapQuitEnabled }, set: { Preferences.doubleTapQuitEnabled = $0; ShortcutRulesStore.shared.apply() }),
            .bool("finderF2RenameEnabled", "Press F2 to rename the selected file", "Shortcuts", false,
                  get: { EngineSettings.current.finderF2RenameEnabled }, set: { Preferences.finderF2RenameEnabled = $0; ShortcutRulesStore.shared.apply() }),
            .bool("finderCutPasteEnabled", "Press \u{2318}X then \u{2318}V to move files", "Shortcuts", false,
                  get: { EngineSettings.current.finderCutPasteEnabled }, set: { Preferences.finderCutPasteEnabled = $0; hooks.onFinderCutPasteChanged?($0) }),
            .bool("finderPasteImageEnabled", "Press \u{2318}V to save a copied image as a PNG file", "Shortcuts", false,
                  get: { EngineSettings.current.finderPasteImageEnabled }, set: { Preferences.finderPasteImageEnabled = $0; hooks.onFinderCutPasteChanged?($0) }),
        ] as [ControlSetting])
        // Appearance: written through ThemeStore so the live palette follows, read from its persisted value.
        r.append(contentsOf: [
            ControlSetting(key: "theme", title: "Theme", section: "Appearance", kind: .choice(theme.available.map(\.id)),
                           defaultValue: .string(ThemeDescriptor.builtInID), get: { .string(theme.activeID) },
                           set: { if case .string(let id) = $0 { theme.select(id: id) } }),
            .choice("menuBarIconSize", "Menu bar icon size", "Appearance", MenuBarIconSize.medium,
                    get: { EngineSettings.current.menuBarIconSize }, set: { theme.setMenuBarIconSize($0) }),
            .number("prosper.uiScale", "UI Size", "Appearance", 1.0, EngineSettings.uiScaleRange,
                    get: { EngineSettings.current.uiScale }, set: { theme.setScale(CGFloat($0)) }),
            .number("prosper.uiOpacity", "Transparency", "Appearance", 0.9, EngineSettings.uiOpacityRange,
                    get: { EngineSettings.current.uiOpacity }, set: { theme.setOpacity(CGFloat($0)) }),
            .bool("prosper.uiFrost", "Frost", "Appearance", false, get: { EngineSettings.current.uiFrost }, set: { theme.setFrost($0) }),
        ] as [ControlSetting])
        // Completions
        r.append(contentsOf: [
            .bool("completionsEnabledByDefault", "Enable completions by default (off \u{21D2} per-app opt-in)", "Completions", true,
                  get: { EngineSettings.current.completionsEnabledByDefault }, set: { Preferences.completionsEnabledByDefault = $0 }),
            .bool("showAccessoryButton", "Show accessory button near the active text field", "Completions", true,
                  get: { EngineSettings.current.showAccessoryButton }, set: { Preferences.showAccessoryButton = $0 }),
            .bool("dismissOverlaysOnClick", "Hide ghost text and accessory button on mouse click", "Completions", true,
                  get: { EngineSettings.current.dismissOverlaysOnClick }, set: { Preferences.dismissOverlaysOnClick = $0 }),
            .choice("completionLength", "Length", "Completions", CompletionLength.medium,
                    get: { EngineSettings.current.completionLength }, set: { Preferences.completionLength = $0 }),
            .bool("midlineCompletionsEnabled", "Mid-line completions (suggest with text after the caret)", "Completions", true,
                  get: { EngineSettings.current.midlineCompletionsEnabled }, set: { Preferences.midlineCompletionsEnabled = $0 }),
            .bool(SettingsKeys.emojiSuggestionsEnabled, "Emoji suggestions (:name inline + in the command runner)", "Completions", SettingsKeys.Defaults.emojiSuggestionsEnabled,
                  get: { EngineSettings.current.emojiSuggestionsEnabled }, set: { Preferences.emojiSuggestionsEnabled = $0 }),
            .bool("suppressOnTypo", "Don't complete when a typo is suspected", "Completions", false,
                  get: { EngineSettings.current.suppressOnTypo }, set: { Preferences.suppressOnTypo = $0 }),
            .bool("showSuggestedFixes", "Show suggested fixes (strike typo, propose correction)", "Completions", true,
                  get: { EngineSettings.current.showSuggestedFixes }, set: { Preferences.showSuggestedFixes = $0 }),
            .bool("trailingSpaceAfterWordAccept", "Add a space after accepting the last word (Tab)", "Completions", false,
                  get: { EngineSettings.current.trailingSpaceAfterWordAccept }, set: { Preferences.trailingSpaceAfterWordAccept = $0 }),
            .choice(SettingsKeys.emojiSkinTone, "Emoji skin tone", "Completions", SettingsKeys.Defaults.emojiSkinTone,
                    get: { EngineSettings.current.emojiSkinTone }, set: { Preferences.emojiSkinTone = $0 }),
            .choice(SettingsKeys.emojiGender, "Emoji gender", "Completions", SettingsKeys.Defaults.emojiGender,
                    get: { EngineSettings.current.emojiGender }, set: { Preferences.emojiGender = $0 }),
        ] as [ControlSetting])
        // Context
        r.append(contentsOf: [
            .bool("useScreenshotContext", "Use screenshots for context (multimodal)", "Context", true,
                  get: { EngineSettings.current.useScreenshotContext }, set: nil),
            .bool("useOCRContext", "Read on-screen text for context (OCR)", "Context", true,
                  get: { EngineSettings.current.useOCRContext }, set: nil),
            .bool("improveAppearanceFromScreenshot", "Use screenshots to improve suggestion appearance", "Context", true,
                  get: { EngineSettings.current.improveAppearanceFromScreenshot }, set: { Preferences.improveAppearanceFromScreenshot = $0 }),
        ] as [ControlSetting])
        // Personalization
        r.append(contentsOf: [
            .bool("collectTypingHistory", "Collect accepted completions for personalization", "Personalization", true,
                  get: { EngineSettings.current.collectTypingHistory }, set: nil),
            .number("personalizeWordChoice", "Word-choice personalization", "Personalization", 0.5, 0...1,
                    get: { EngineSettings.current.personalizeWordChoice }, set: { Preferences.personalizeWordChoice = $0 }),
        ] as [ControlSetting])
        // Coding agent
        r.append(contentsOf: [
            .number("agentTemperature", "Temperature", "Model", 0.7, 0...2,
                    get: { EngineSettings.current.agentTemperature }, set: { Preferences.agentTemperature = $0 }),
            .number("agentTopP", "Top-p", "Model", 1.0, 0.1...1,
                    get: { EngineSettings.current.agentTopP }, set: { Preferences.agentTopP = $0 }),
            .bool("agentNetworkAccess", "Allow network access", "Permissions", false, get: { EngineSettings.current.agentNetworkAccess }, set: nil),
        ] as [ControlSetting])
        // Analytics, About
        r.append(contentsOf: [
            .bool("analyticsEnabled", "Share anonymous usage analytics", "Analytics", true, get: { EngineSettings.current.analyticsEnabled }, set: nil),
            .bool("automaticUpdateChecks", "Automatically check for updates", "About", true,
                  get: { EngineSettings.current.automaticUpdateChecks }, set: nil),
            .bool("allowBetaUpdates", "Receive beta (pre-release) updates", "About", false, get: { EngineSettings.current.allowBetaUpdates }, set: nil),
            .bool(TraceLog.key, "Verbose troubleshooting log", "About", false,
                  get: { Preferences.defaults.bool(forKey: TraceLog.key) }, set: nil),
        ] as [ControlSetting])
        // System Stats, Volume Mixer
        r.append(contentsOf: [
            .bool("systemStatsEnabled", "Show System Stats", "System Stats", false, get: { EngineSettings.current.systemStatsEnabled }, set: nil),
            .number("statsRefreshInterval", "Update interval", "System Stats", 5, 1...10,
                    get: { EngineSettings.current.statsRefreshInterval }, set: nil),
            .number("statsSensorsInterval", "Sensors interval", "System Stats", 10, 1...10,
                    get: { EngineSettings.current.statsSensorsInterval }, set: nil),
            .bool("mixerEnabled", "Enable volume mixer", "Volume Mixer", false, get: { EngineSettings.current.mixerEnabled }, set: nil),
            .bool("mixerIconEnabled", "Show Volume Mixer", "Volume Mixer", true, get: { EngineSettings.current.mixerIconEnabled }, set: nil),
            .bool(MixerDefaultsKey.hideInactiveApps, "Hide inactive apps", "Volume Mixer", true,
                  get: { Preferences.defaults.object(forKey: MixerDefaultsKey.hideInactiveApps) as? Bool ?? true },
                  set: { Preferences.defaults.set($0, forKey: MixerDefaultsKey.hideInactiveApps) }),
        ] as [ControlSetting])
        // Window snapping
        r.append(contentsOf: [
            .bool("dragSnapEnabled", "Enable drag-to-snap", "Windows", true, get: { EngineSettings.current.dragSnapEnabled }, set: nil),
            .choice("dragSnapModifier", "Snap modifier", "Windows", DragSnapModifier.none,
                    get: { EngineSettings.current.dragSnapModifier }, set: { Preferences.dragSnapModifier = $0 }),
            .number("dragSnapEdgeMargin", "Edge sensitivity", "Windows", 8, EngineSettings.dragSnapEdgeMarginRange,
                    get: { Double(EngineSettings.current.dragSnapEdgeMargin) }, set: { Preferences.dragSnapEdgeMargin = CGFloat($0) }),
            .number("dragSnapCornerSize", "Corner size", "Windows", 70, EngineSettings.dragSnapCornerSizeRange,
                    get: { Double(EngineSettings.current.dragSnapCornerSize) }, set: { Preferences.dragSnapCornerSize = CGFloat($0) }),
            .choice("snapMode", "Snap mode", "Windows", SnapMode.edges, get: { EngineSettings.current.snapMode }, set: { Preferences.snapMode = $0 }),
            .number("layoutGap", "Gap", "Windows", 8, EngineSettings.layoutGapRange,
                    get: { Double(EngineSettings.current.layoutGap) }, set: { Preferences.layoutGap = CGFloat($0) }),
        ] as [ControlSetting])
        // #3229: the choice only; no command searches.
        r.append(.choice("processInspectorSearchEngine", "Search engine", "Process Inspector", ProcessSearchEngine.usual,
                         get: { EngineSettings.current.processInspectorSearchEngine }, set: { Preferences.processInspectorSearchEngine = $0 }))
        // #3440: only the person puts an item into the menu bar.
        r.append(.bool("processInspectorMenuBar", "Show in the menu bar", "Process Inspector", false,
                       get: { EngineSettings.current.processInspectorMenuBar }, set: nil))
        // Agent Island: what a new Agent Session runs on.
        r.append(contentsOf: [
            ControlSetting(key: "agentIslandDefaultModel", title: "Default model", section: "Agent Island",
                           kind: .text(summary: "A model name or alias: up to \(AgentIsland.modelMax) of A-Z a-z 0-9 . _ : - [ ], not starting with -. Empty: Claude Code's own default.",
                                       refusal: { $0.isEmpty ? nil : AgentIsland.modelRefusal($0) }),
                           defaultValue: .string(""), get: { .string(EngineSettings.current.agentIslandDefaultModel) },
                           set: { if case .string(let m) = $0 { setDefaultModel(m) } }),
            ControlSetting(key: "agentIslandDefaultEffort", title: "Default effort", section: "Agent Island",
                           kind: .choice([""] + AgentIsland.effortLevels), defaultValue: .string(""),
                           get: { .string(EngineSettings.current.agentIslandDefaultEffort) },
                           set: { if case .string(let e) = $0 { setDefaultEffort(e) } }),
            .bool("agentIslandOtherMacs", "Sessions of other Macs", "Agent Island", true,
                  get: { EngineSettings.current.agentIslandOtherMacs }, set: { AgentIslandPane.otherMacsToggled($0) }),   // #3300
            // #2790: a preview, so no control in Settings.
            .bool("agentBlocks", "Blocks under their agent", "Agent Sessions", false,
                  summary: "Preview: draw blocks under their agent in Agent Sessions.",
                  get: { EngineSettings.current.agentBlocks },
                  set: { Preferences.agentBlocks = $0; AgentIslandController.shared.rowDetailsChanged() }),
        ] as [ControlSetting])
        return r
    }

    /// #2804: the pane's own commit, so there is one rule and the island's rows redraw at once. `checked` passes only
    /// values it stores as given, so one it refuses or trims is an old value Undo puts back: that is written as it was.
    @MainActor private static func setDefaultModel(_ m: String) {
        _ = AgentIslandPane.commitModel(m)
        guard EngineSettings.current.agentIslandDefaultModel != m else { return }
        Preferences.agentIslandDefaultModel = m
        AgentIslandController.shared.rowDetailsChanged()
    }

    /// The same for the effort: commitEffort saves nothing outside the levels.
    @MainActor private static func setDefaultEffort(_ e: String) {
        AgentIslandPane.commitEffort(e)
        guard EngineSettings.current.agentIslandDefaultEffort != e else { return }
        Preferences.agentIslandDefaultEffort = e
        AgentIslandController.shared.rowDetailsChanged()
    }

    @MainActor static func setting(_ key: String) throws -> ControlSetting {
        guard let s = all().first(where: { $0.key == key }) else { throw ControlError("unknown setting '\(key)' (settings.schema lists them)") }
        return s
    }

    /// Validates every value first, then writes them all; the undo writes the old values back in reverse.
    @MainActor static func apply(_ values: [String: ControlJSON]) throws -> ControlChange {
        guard !values.isEmpty else { throw ControlError("values is empty") }
        var writes: [(ControlSetting, ControlJSON, ControlJSON)] = []
        for key in values.keys.sorted() {
            let s = try setting(key)
            guard s.set != nil else { throw ControlError("\(key) is changed in Settings only") }
            let v = try s.checked(values[key]!)
            writes.append((s, v, s.get()))
        }
        let done = writes // a let: the undo closure is Sendable and cannot capture a var
        for (s, new, _) in done { s.set?(new) }
        let summary: String = done.map { w -> String in "\(w.0.title) to \(describe(w.1))" }.joined(separator: ", ")
        let now: [String: ControlJSON] = Dictionary(uniqueKeysWithValues: done.map { w -> (String, ControlJSON) in (w.0.key, w.0.get()) })
        return ControlChange(summary: summary, result: .object(now), verb: "set to " + done.map { describe($0.1) }.joined(separator: ", "),
                             object: done.map { $0.0.title }.joined(separator: ", ")) {
            for (s, _, old) in done.reversed() { s.set?(old) }
        }
    }

    private static func describe(_ v: ControlJSON) -> String {
        switch v {
        case .bool(let b): b ? "on" : "off"
        case .number(let n): n == n.rounded() && abs(n) < 1e15 ? String(Int(n)) : String(n)
        case .string(let s): s.isEmpty ? "empty" : s
        default: v.typeName
        }
    }
}

extension ControlRegistry {
    /// #1810: settings.schema, settings.get, settings.set. The supervisor adds `ControlRegistry.registerSettings(&r)`
    /// to `standard()` on landing.
    static func registerSettings(_ r: inout ControlRegistry) {
        r.register(ControlCommand(name: "settings.schema",
                                  summary: "Every user-facing setting: key, title, section, type, allowed values or range, current value, default, writable.",
                                  args: [:], mutates: false) { _, _ in
            .object(["settings": .array(ControlSettings.all().map { s -> ControlJSON in s.row })])
        })
        r.register(ControlCommand(name: "settings.get", summary: "One setting's current value.",
                                  args: ["key": ControlArg(type: "string", required: true, summary: "a key from settings.schema")],
                                  mutates: false) { _, args in
            guard case .string(let key)? = args["key"] else { throw ControlError("missing argument 'key' for settings.get") }
            let value = try ControlSettings.setting(key).get()
            return .object(["key": .string(key), "value": value])
        })
        r.register(.change(name: "settings.set",
                           summary: "Change one or more settings: {\"values\": {\"<key>\": <value>, ...}}. All are checked before any is written; Undo restores them.",
                           args: ["values": ControlArg(type: "object", required: true, summary: "key to new value, keys from settings.schema")]) { _, args in
            guard case .object(let values)? = args["values"] else { throw ControlError("missing argument 'values' for settings.set") }
            return try ControlSettings.apply(values)
        })
    }
}
