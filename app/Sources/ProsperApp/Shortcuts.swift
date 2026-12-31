import ProsperExtensions
import AppKit
import Carbon
import Foundation
import ProsperShortcuts
import ProsperCore

extension Notification.Name {
    /// Posted when app shortcuts are edited OUTSIDE the Settings window (today: the
    /// runner's Assign Shortcut…). The Settings window and its model are cached for
    /// the app's lifetime, so without this its list would keep showing a stale copy.
    static let appShortcutsChangedExternally = Notification.Name("appShortcutsChangedExternally")
    /// Same shape as `appShortcutsChangedExternally`, for `ShortcutStore.extensionShortcuts()`
    /// — posted when the runner's ⌘⇧K binds a quicklink/quickdir/snippet row
    /// directly. An open Settings window needs a sibling observer next to its
    /// existing `appShortcutsChangedExternally` one (re-reading
    /// `ShortcutStore.extensionShortcuts()` into `extensionShortcuts`) to pick
    /// this up live — see RunnerPanel.presentAssignShortcut.
    static let extensionShortcutsChangedExternally = Notification.Name("extensionShortcutsChangedExternally")
}

/// A pickable target the user can bind a custom shortcut to. The `prefix` is the
/// exact runner-input prefix that routes to it (see `CommandRouter`). Built-in
/// targets are listed here; migrated Lua extensions can contribute more later.
struct ActivationTarget: Identifiable, Sendable, Equatable, Hashable {
    var label: String
    var prefix: String
    var id: String { label }

    static let builtins: [ActivationTarget] = [
        ActivationTarget(label: "Open App", prefix: "o "),
        ActivationTarget(label: "Run Shell Command", prefix: "> "),
        ActivationTarget(label: "Quicklinks", prefix: "ql "),
        ActivationTarget(label: "Emoji Picker", prefix: ":"),
        ActivationTarget(label: "Blank Runner", prefix: ""),
    ]

    /// Every bindable target: a blank runner plus one entry per runner-mode trigger
    /// contributed by an enabled extension (manifest `prefix` + dynamic quickdir
    /// triggers — see `ExtensionRegistry.modeTriggers`). So binding a shortcut to
    /// "Bookmarks", "Translate", a quickdir, etc. works out of the box for any
    /// extension that offers a trigger, with no host edits. Built-ins not covered
    /// by a trigger (e.g. Emoji) are appended so nothing regresses.
    @MainActor
    static func allTargets(registry: ExtensionRegistry?) -> [ActivationTarget] {
        var out: [ActivationTarget] = [ActivationTarget(label: "Blank Runner", prefix: "")]
        var seenPrefix: Set<String> = [""]
        var seenCommand: Set<String> = []

        // One entry per command, not per prefix: a command that registers several
        // prefixes (e.g. Translate's "l "/"t ") would otherwise show up multiple
        // times under the same label. modeTriggers() is longest-prefix-first, so
        // the canonical (most specific) prefix is the one kept.
        var triggers: [(label: String, prefix: String, ext: String)] = []
        for t in registry?.modeTriggers() ?? [] where !t.prefix.isEmpty {
            guard seenCommand.insert(t.commandID).inserted,
                  seenPrefix.insert(t.prefix).inserted else { continue }
            triggers.append((t.title, t.prefix, t.extensionTitle))
        }
        // Disambiguate genuinely distinct commands that share a title (several
        // "Run Shell" commands from different extensions) by appending the
        // contributing extension's name, so the picker text says which is which.
        let titleCounts = triggers.reduce(into: [String: Int]()) { $0[$1.label, default: 0] += 1 }
        for tr in triggers {
            let label = (titleCounts[tr.label] ?? 0) > 1 && !tr.ext.isEmpty
                ? "\(tr.label) · \(tr.ext)" : tr.label
            out.append(ActivationTarget(label: label, prefix: tr.prefix))
        }
        for b in builtins where ownerLive(b.prefix, registry) && seenPrefix.insert(b.prefix).inserted { out.append(b) }
        return out
    }

    /// #985: a built-in whose prefix an extension's manifest declares (Open App, Run Shell
    /// Command, Quicklinks) is offered only while that extension is live; one no manifest
    /// declares (Emoji Picker, Blank Runner) or with no registry (tests) always is.
    @MainActor
    private static func ownerLive(_ prefix: String, _ registry: ExtensionRegistry?) -> Bool {
        let owners = (registry?.records ?? []).filter { r in
            r.manifest.contributes?.allCommands.contains { $0.allPrefixes.contains(prefix) } ?? false
        }
        return owners.isEmpty || owners.contains { $0.isLive }
    }
}

extension ShortcutAction {
    /// False only when this shortcut belongs to an extension that's currently
    /// disabled. Used to gate both global registration and the Settings listing.
    @MainActor
    func isAvailable(registry: ExtensionRegistry?) -> Bool {
        // Both mixer shortcuts drive the mixer service, which only keeps its
        // device list live while the mixer is on — so the binding is hidden and
        // left unregistered rather than firing into a stopped service. They
        // follow the master switch, not the menu-bar icon toggle.
        if self == .mixerCycleOutput || self == .mixerToggleMicMute {
            return Preferences.mixerEnabled
        }
        guard let ext = owningExtensionID else { return true }
        return registry?.record(id: ext)?.enabled ?? false
    }
}

/// Persists per-action key combos in UserDefaults (JSON), falling back to the
/// built-in defaults. Pure value layer — registration lives in AppDelegate.
enum ShortcutStore {
    private static var defaults: UserDefaults { Preferences.defaults }
    private static func key(_ action: ShortcutAction) -> String { SettingsKeys.shortcut(action.rawValue) }

    /// #2531: the built-in actions `registerHotKeys` actually registered on its last run. The status menu shows a
    /// key glyph for an action whose chord can stand down (Open Agent Sessions) only while it is in here, so a glyph
    /// never claims a key the app did not take. Empty until the first registration.
    @MainActor static var registeredBuiltIns: Set<ShortcutAction> = []

    /// #2532: the actions whose hotkey the system accepted (`GlobalHotKey.isRegistered`); a combo another app already
    /// holds is left out. Pure, so the decision is testable without `RegisterEventHotKey`.
    static func registeredActions(_ results: [(action: ShortcutAction, isRegistered: Bool)]) -> Set<ShortcutAction> {
        Set(results.filter { $0.isRegistered }.map(\.action))
    }

    /// #3450: what the hotkeys are for that the system gave to `registerHotKeys` on its last run, by their keys.
    @MainActor static var takenKeys: [KeyCombo: String] = [:]

    static func combo(for action: ShortcutAction) -> KeyCombo {
        savedCombo(for: action) ?? action.defaultCombo
    }

    /// The person's own saved choice, a clear (`unsetKeyCombo`) included; nil when nothing
    /// decodable is saved, which is exactly when `combo(for:)` falls back to the default.
    static func savedCombo(for action: ShortcutAction) -> KeyCombo? {
        guard let data = defaults.data(forKey: key(action)) else { return nil }
        return try? JSONDecoder().decode(KeyCombo.self, from: data)
    }

    /// #1177: the chords the person's own bindings would claim at registration: a SAVED built-in
    /// choice on an available action, a recorded custom shortcut (the registered prefix), an app
    /// shortcut that would register, the extension registrations (manifest keybindings and the
    /// person's extension shortcuts) and the key rules (`keyRuleChords`). Defaults nobody chose are not in it.
    /// The closures are non-escaping and run synchronously on the caller's actor (main, in registerHotKeys).
    static func heldChords(isAvailable: (ShortcutAction) -> Bool,
                           appResolves: (String) -> Bool,
                           extensionCombos: [KeyCombo],
                           ruleTriggers: [String],
                           extensionRuleChords: Set<KeyCombo> = []) -> Set<KeyCombo> {
        var held = Set(ShortcutAction.allCases.filter(isAvailable).compactMap { savedCombo(for: $0) }.map(\.chord))
        held.formUnion(customShortcuts().filter { $0.combo.carbonModifiers != 0 }
            .prefix(GlobalHotKey.customMaxRegistered).map(\.combo.chord))
        held.formUnion(AppShortcut.registrations(appShortcuts())
            .filter { appResolves($0.shortcut.target) }.map { $0.shortcut.combo.chord })
        held.formUnion(extensionCombos.map(\.chord))
        held.formUnion(keyRuleChords(ruleTriggers: ruleTriggers, extensionRuleChords: extensionRuleChords))
        return held.filter { $0.carbonModifiers != 0 }
    }

    /// #1189: the hotkey chords key rules hold: enabled native rule triggers (`ruleTriggers`) and the keyboard
    /// chords an extension loaded (`ExtensionKeyRules.extensionKeyboardChords`). A media key or a bare key holds none.
    static func keyRuleChords(ruleTriggers: [String], extensionRuleChords: Set<KeyCombo>) -> Set<KeyCombo> {
        Set(ruleTriggers.compactMap { KeyCombo.parse($0)?.chord }).union(extensionRuleChords.map(\.chord))
            .filter { $0.carbonModifiers != 0 }
    }

    /// #1189: the built-in hotkeys `registerHotKeys` registers, in `wanted` order, decided before any
    /// `GlobalHotKey` exists: an available action whose combo has a modifier, unless its default stands down
    /// (`ShortcutAction.defaultStandsDown`). `payload` (the handler there) rides along untouched.
    static func builtInRegistrations<Payload>(_ wanted: [(action: ShortcutAction, payload: Payload)],
                                              isAvailable: (ShortcutAction) -> Bool,
                                              held: Set<KeyCombo>)
        -> [(action: ShortcutAction, combo: KeyCombo, payload: Payload)] {
        wanted.compactMap { entry -> (action: ShortcutAction, combo: KeyCombo, payload: Payload)? in
            // An extension-owned shortcut (e.g. Translate's ⌥L) is skipped while its extension is disabled.
            guard isAvailable(entry.action) else { return nil }
            let combo = ShortcutStore.combo(for: entry.action)
            // Unset / cleared: never register a bare key.
            guard combo.carbonModifiers != 0 else { return nil }
            guard !ShortcutAction.defaultStandsDown(entry.action, saved: savedCombo(for: entry.action) != nil,
                                                    combo: combo, held: held) else { return nil }
            return (entry.action, combo, entry.payload)
        }
    }

    static func setCombo(_ combo: KeyCombo, for action: ShortcutAction) {
        guard let data = try? JSONEncoder().encode(combo) else { return }
        defaults.set(data, forKey: key(action))
    }

    static func reset(_ action: ShortcutAction) {
        defaults.removeObject(forKey: key(action))
    }

    // MARK: - User-defined custom shortcuts

    private static let customKey = "shortcut.custom"

    /// All user-defined custom shortcuts (empty by default).
    static func customShortcuts() -> [CustomShortcut] {
        guard let data = defaults.data(forKey: customKey),
              let list = try? JSONDecoder().decode([CustomShortcut].self, from: data) else {
            return []
        }
        return list
    }

    static func setCustomShortcuts(_ list: [CustomShortcut]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: customKey)
    }

    // MARK: - App shortcuts (hotkey → launch/focus one app)

    /// The `shortcut.` prefix is load-bearing: `SyncCoordinator.SyncedKeys.prefixes`
    /// syncs it wholesale, so app shortcuts carry across devices with no allowlist
    /// entry to maintain (and `AppDelegate.reapplyAfterSync` re-registers them).
    /// Internal (not private) so `AppShortcutTests` asserts against THIS constant:
    /// the sync coverage it proves hangs off the literal, and a rename would
    /// otherwise silently strand every user's shortcuts with the test still green.
    static let appsKey = "shortcut.apps"

    /// All user-defined app shortcuts (empty by default).
    static func appShortcuts() -> [AppShortcut] {
        guard let data = defaults.data(forKey: appsKey) else { return [] }
        guard let list = try? JSONDecoder().decode([AppShortcut].self, from: data) else {
            // Absent and corrupt both have to return empty, but they are not the same
            // event: a corrupt blob means the next Settings write silently replaces
            // real shortcuts with nothing. Nothing here can recover them, so at least
            // leave a trace instead of a mystery.
            NSLog("prosper: shortcut.apps failed to decode (%d bytes) — treating as empty", data.count)
            return []
        }
        return list
    }

    static func setAppShortcuts(_ list: [AppShortcut]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: appsKey)
    }

    // MARK: - Extension shortcuts (hotkey → run one extension command directly)

    /// Both keys keep the `shortcut.` prefix so `SyncCoordinator.SyncedKeys.prefixes`
    /// carries them across devices alongside the app/custom shortcuts.
    static let extensionsKey = "shortcut.extensions"
    static let extensionKeybindingsKey = "shortcut.extensionKeybindings"

    /// All user-bound extension shortcuts (empty by default).
    static func extensionShortcuts() -> [ExtensionShortcut] {
        guard let data = defaults.data(forKey: extensionsKey) else { return [] }
        guard let list = try? JSONDecoder().decode([ExtensionShortcut].self, from: data) else {
            NSLog("prosper: %@ failed to decode (%d bytes) — treating as empty",
                  extensionsKey, data.count)
            return []
        }
        return list
    }

    static func setExtensionShortcuts(_ list: [ExtensionShortcut]) {
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: extensionsKey)
    }

    /// User overrides of extension-declared default keybindings
    /// (`[[contributes.keybindings]]`), keyed by command id. An entry equal to
    /// `unsetKeyCombo` is a deliberate "off" — that is how clearing a manifest
    /// default persists, since removing the entry would restore the default.
    static func extensionKeybindings() -> [String: KeyCombo] {
        guard let data = defaults.data(forKey: extensionKeybindingsKey),
              let map = try? JSONDecoder().decode([String: KeyCombo].self, from: data)
        else { return [:] }
        return map
    }

    static func setExtensionKeybinding(_ combo: KeyCombo?, for commandID: String) {
        var map = extensionKeybindings()
        if let combo { map[commandID] = combo } else { map.removeValue(forKey: commandID) }
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: extensionKeybindingsKey)
    }

    // MARK: - #2522 the Agents window's drawer chords (window keys, never global hotkeys)

    /// `shortcut.` prefix: synced with the rest (SyncCoordinator.SyncedKeys.prefixes).
    static func drawerKey(_ chord: AgentsDrawerChord) -> String { "shortcut.agentsDrawer.\(chord.rawValue)" }

    /// The chord's combo: the saved choice (a clear included), else its default.
    static func drawerCombo(for chord: AgentsDrawerChord) -> KeyCombo {
        savedDrawerCombo(for: chord) ?? chord.defaultCombo
    }

    static func savedDrawerCombo(for chord: AgentsDrawerChord) -> KeyCombo? {
        guard let data = defaults.data(forKey: drawerKey(chord)) else { return nil }
        return try? JSONDecoder().decode(KeyCombo.self, from: data)
    }

    static func setDrawerCombo(_ combo: KeyCombo, for chord: AgentsDrawerChord) {
        guard let data = try? JSONEncoder().encode(combo) else { return }
        defaults.set(data, forKey: drawerKey(chord))
    }

    static func resetDrawerCombo(_ chord: AgentsDrawerChord) {
        defaults.removeObject(forKey: drawerKey(chord))
    }

    /// #2522: why `combo` cannot be `chord`'s, naming what holds it; nil: it can. An unset combo (a clear) is always
    /// allowed. A chord needs Command (the window reads its keys as key equivalents). Taken: another drawer chord, a key
    /// of the Agents window itself (`windowChords`, AgentsNSWindow.windowChords), a built-in Prosper shortcut, a runner,
    /// app or extension shortcut the person bound, or an extension keybinding override.
    @MainActor static func drawerRefusal(_ combo: KeyCombo, for chord: AgentsDrawerChord,
                              windowChords: [(title: String, chord: KeyCombo)],
                              menuChords: [(title: String, chord: KeyCombo)]) -> String? {
        guard combo.carbonModifiers != 0 else { return nil }
        guard combo.carbonModifiers & UInt32(cmdKey) != 0 else {
            return "\(combo.label) needs Command (\u{2318}) to work in the Agents window."
        }
        let c = combo.chord
        func taken(_ owner: String) -> String { "\(combo.label) is already used by \u{201C}\(owner)\u{201D}." }
        // #2861: a chord that does nothing now (the browser pane off) holds no key
        if let o = AgentsDrawerChord.allCases.first(where: { $0 != chord && AgentsNSWindow.isLive($0) && drawerCombo(for: $0).chord == c }) {
            return taken(o.title)
        }
        if let w = windowChords.first(where: { $0.chord == c }) { return taken("Agents window: \(w.title)") }
        // #2522 F1: the window reads its keys before the main menu, so a chord on Copy or Quit would take that key over
        // Edit > Redo's ⇧⌘Z is shared by design (#2488): drawerRoute passes it to a text responder
        if c != AgentsDrawerChord.redoChord, let m = menuChords.first(where: { $0.chord.chord == c }) { return taken(m.title) }
        if let a = ShortcutAction.allCases.first(where: { self.combo(for: $0).chord == c }) { return taken(a.title) }
        if let s = customShortcuts().first(where: { $0.combo.chord == c }) {
            return taken(s.label.isEmpty ? "Blank Runner" : s.label)
        }
        if let s = appShortcuts().first(where: { $0.combo.chord == c }) { return taken(s.name.isEmpty ? s.target : s.name) }
        if let s = extensionShortcuts().first(where: { $0.combo.chord == c }) { return taken(s.label) }
        if let id = extensionKeybindings().first(where: { $0.value.chord == c })?.key { return taken(id) }
        return nil
    }

    /// #2522 F1: every key equivalent in `menu` (the app's main menu; submenus walked), titled "<Menu> > <Item>". The
    /// Agents window's Go menu items for the drawer chords are left out (action AgentGoMenu.pick and a key that is a
    /// drawer chord's): they list the chord, they do not hold it. Pure: tests hand it a built menu, never NSApp's.
    @MainActor static func menuChords(from menu: NSMenu) -> [(title: String, chord: KeyCombo)] {
        let drawer = AgentsDrawerChord.allCases.map { drawerCombo(for: $0).chord }
        var out: [(title: String, chord: KeyCombo)] = []
        func walk(_ m: NSMenu, _ path: [String]) {
            for item in m.items {
                if let sub = item.submenu {
                    walk(sub, path + [sub.title.isEmpty ? item.title : sub.title])
                    continue
                }
                guard let k = KeyCombo.menuChord(keyEquivalent: item.keyEquivalent, mask: item.keyEquivalentModifierMask)
                else { continue }
                if item.action == #selector(AgentGoMenu.pick(_:)), drawer.contains(k.chord) { continue }
                out.append(((path + [item.title]).joined(separator: " > "), k))
            }
        }
        walk(menu, [])
        return out
    }

    /// #2522 (operator 2026-12-10): Settings' "Reset All Shortcuts to Defaults…": every built-in shortcut (each
    /// ShortcutAction and each Agents window drawer chord) back to its default, and every override of an extension's
    /// default keybinding dropped (supervisor ruling 2026-12-10: everything that has a default). What the person made is
    /// kept: runner, app and extension shortcuts.
    static func resetAllBuiltIns() {
        for a in ShortcutAction.allCases { reset(a) }
        for c in AgentsDrawerChord.allCases { resetDrawerCombo(c) }
        dropKeybindingOverrides()   // #2522: the manifest defaults again
    }

    /// No override left: every extension keybinding is its manifest default again.
    private static func dropKeybindingOverrides() {
        defaults.removeObject(forKey: extensionKeybindingsKey)
    }
}

/// #2522: the Agents window's X-ray drawer keys (operator 2026-12-10: "these should be allowed to change if user prefers
/// others"). Window keys read by AgentsNSWindow's route at each key down, not Carbon hotkeys (no hotKeyId).
enum AgentsDrawerChord: String, CaseIterable, Sendable {
    /// The Context band (Tasks, Memory, ...): Shift-Command-X.
    case context
    /// The Activity band (PRs, Questions, ...): Shift-Command-Z.
    case activity
    /// Both bands at once: Shift-Command-` (kVK_ANSI_Grave, matched by key code: with Shift it types "~" on US).
    case both
    /// #2862: no drawer, but a key of the same window, kept, shown and refused as those: Open Browser Pane, Command-L. After
    /// them: a drawer chord the person put on its key before wins.
    case web
    /// #2888: the same for the bar under a page, Shift-Command-L. After them for the same reason.
    case ask
    /// #2792: the globe's press: hides the browser pane of the focused session, shows it again, or opens one. After them too.
    case webToggle

    var title: String {
        switch self {
        case .context: return "Toggle Context"
        case .activity: return "Toggle Activity"
        case .both: return "Toggle Context and Activity"
        case .web: return "Open Browser Pane"
        case .ask: return "Ask About This Page"
        case .webToggle: return "Hide or Show Browser Pane"
        }
    }

    var defaultCombo: KeyCombo {
        let mods = UInt32(cmdKey | shiftKey)
        switch self {
        case .context: return KeyCombo(keyCode: UInt32(kVK_ANSI_X), carbonModifiers: mods, display: "\u{21E7}\u{2318}X")
        case .activity: return KeyCombo(keyCode: UInt32(kVK_ANSI_Z), carbonModifiers: mods, display: "\u{21E7}\u{2318}Z")
        case .both: return KeyCombo(keyCode: UInt32(kVK_ANSI_Grave), carbonModifiers: mods, display: "\u{21E7}\u{2318}`")
        case .web: return KeyCombo(keyCode: UInt32(kVK_ANSI_L), carbonModifiers: UInt32(cmdKey), display: "\u{2318}L")
        case .ask: return KeyCombo(keyCode: UInt32(kVK_ANSI_L), carbonModifiers: mods, display: "\u{21E7}\u{2318}L")
        case .webToggle: return KeyCombo(keyCode: UInt32(kVK_ANSI_L), carbonModifiers: UInt32(cmdKey | optionKey), display: "\u{2325}\u{2318}L")
        }
    }

    /// Edit > Redo's chord: whichever drawer chord holds it leaves it to a text field or view.
    static let redoChord = KeyCombo(keyCode: UInt32(kVK_ANSI_Z), carbonModifiers: UInt32(cmdKey | shiftKey), display: "")
}
