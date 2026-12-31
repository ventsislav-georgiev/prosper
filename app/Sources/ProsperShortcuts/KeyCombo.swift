import AppKit
import Carbon
import Foundation
import ProsperCore

// #2683 (docs/prosper-as-library.md section 3 step 7): the shortcut model, split out of ProsperApp/Shortcuts.swift.
// ShortcutStore, ActivationTarget and ShortcutAction.isAvailable stay there: they read Preferences, the extension
// registry, ExtensionShortcut and the Agents window's Go menu, all ProsperApp's.

/// A rebindable key combination: a virtual key code plus a Carbon modifier mask
/// (kVK_* / cmdKey|optionKey|controlKey|shiftKey), with a cached display string.
///
/// #2706 (docs 2.2): public, with its three stored fields and the init, so a host builds and stores its own combos.
/// `display` is the name the builder gave it, as Prosper stores it today (the recorder writes the glyphs of the current
/// layout). Everything else on it stays `package`.
public struct KeyCombo: Codable, Equatable, Hashable, Sendable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32
    public var display: String

    /// The memberwise init, spelled out: a synthesized one is internal, and ProsperApp and hosts build combos.
    public init(keyCode: UInt32, carbonModifiers: UInt32, display: String) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.display = display
    }
}

extension KeyCombo {
    /// #2578: a default from ProsperCore's `SettingsKeys.Defaults` (the same three fields).
    package init(_ stored: SettingsKeys.HotKey) {
        self.init(keyCode: stored.keyCode, carbonModifiers: stored.carbonModifiers, display: stored.display)
    }
}

/// A user-defined global shortcut that opens the command runner pre-seeded with
/// a given activation `prefix`, so pressing it jumps straight into a command /
/// extension without typing its prefix (e.g. prefix "o " → open-app; ">" →
/// shell). An empty prefix opens the runner blank. `label` is shown in Settings.
package struct CustomShortcut: Codable, Equatable, Sendable, Identifiable {
    package var id: UUID
    package var combo: KeyCombo
    package var prefix: String
    package var label: String

    package init(id: UUID = UUID(), combo: KeyCombo, prefix: String, label: String) {
        self.id = id
        self.combo = combo
        self.prefix = prefix
        self.label = label
    }
}

/// A global hotkey that launches or focuses one specific app (⌘⇧D → DBeaver).
/// Unlike `CustomShortcut`, which opens the runner seeded with a prefix, this fires
/// the app directly — no visible runner, nothing to type. Rides Carbon
/// `RegisterEventHotKey` like every other Prosper hotkey, so unlike the
/// `ShortcutRulesStore` `launchApp` rules (which ride the shared CGEvent tap) it
/// needs no Accessibility permission.
package struct AppShortcut: Codable, Equatable, Sendable, Identifiable {
    package var id: UUID
    /// Bundle id ("com.apple.Safari") or absolute `.app` path — the same identifier
    /// convention the key-mapping rows store (`app.bundleId ?? app.url.path`).
    package var target: String
    package var combo: KeyCombo
    /// Display name captured at bind time, so Settings and the hotkey-conflict
    /// notification can name the app without waiting on an `AppIndex` rebuild.
    package var name: String

    package init(id: UUID = UUID(), target: String, combo: KeyCombo, name: String) {
        self.id = id
        self.target = target
        self.combo = combo
        self.name = name
    }
}

extension AppShortcut {
    /// Base Carbon hot-key id for app shortcuts. Ids run 200…299, wedged between the
    /// custom-shortcut range (100+) and the extension-keybinding range (300+) in
    /// `AppDelegate.registerHotKeys`.
    package static let hotKeyIdBase: UInt32 = 200

    /// Hard cap on registered app shortcuts, so an id can never reach 300 and
    /// silently hijack an extension's keybinding.
    package static let maxRegistered = 100

    /// The subset of `list` that should actually claim a hotkey, each paired with its
    /// Carbon id. Pure so the skip rules are unit-testable without Carbon or UI —
    /// same rationale as `AppDelegate.needKeyTap`. Skips:
    ///   - an unset / half-recorded combo (no modifier): registering a bare key would
    ///     swallow ordinary typing,
    ///   - an empty target (a row added in Settings before an app was picked),
    ///   - a combo already claimed by an earlier entry: only the first registration
    ///     of a chord ever fires, so handing the runner-up a hotkey would claim an id
    ///     for something dead and contradict what `duplicateComboIDs` tells the user,
    ///   - anything past `maxRegistered`, to keep ids inside 200…299.
    package static func registrations(_ list: [AppShortcut]) -> [(id: UInt32, shortcut: AppShortcut)] {
        var claimed: Set<KeyCombo> = []
        return list
            .filter { sc in
                guard sc.combo.carbonModifiers != 0, !sc.target.isEmpty else { return false }
                return claimed.insert(sc.combo.chord).inserted
            }
            .prefix(maxRegistered)
            .enumerated()
            .map { (hotKeyIdBase + UInt32($0.offset), $0.element) }
    }

    /// Ids of shortcuts whose combo is shared with another entry in `list`. macOS
    /// gives a combo to whoever registers first, so a duplicate silently never
    /// fires; Settings marks these rather than letting them look bound.
    package static func duplicateComboIDs(_ list: [AppShortcut]) -> Set<UUID> {
        var seen: [KeyCombo: [UUID]] = [:]
        for sc in list where sc.combo.carbonModifiers != 0 {
            seen[sc.combo.chord, default: []].append(sc.id)
        }
        return Set(seen.values.filter { $0.count > 1 }.flatMap { $0 })
    }
}

extension KeyCombo {
    /// The user-visible label for this combo, derived from `keyCode` +
    /// `carbonModifiers` at render time rather than trusted from the stored
    /// `display` string — see `display`'s doc comment: that field disagrees
    /// depending on who built the combo (glyphs from the recorder/defaults, raw
    /// manifest source text like "cmd+alt+ctrl+k" from `parse`). Modifiers render
    /// in macOS order — ⌃⌥⇧⌘ — followed by the key's glyph or name. "Unset" for
    /// the sentinel unset combo, or any other bare no-modifier/no-key combo.
    package var label: String {
        guard carbonModifiers != 0 || keyCode != 0 else { return "Unset" }
        var s = ""
        if carbonModifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if carbonModifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if carbonModifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if carbonModifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        s += KeyCombo.keyGlyph(Int(keyCode))
        return s
    }

    /// The combo in words, for VoiceOver: "Control Option Shift Command Page Up", in the
    /// same macOS modifier order as `label`. "Unset" for the unset combo. Letters, digits
    /// and F-keys read as their label does; every key in `keyNames` reads its words.
    package var spokenLabel: String {
        guard carbonModifiers != 0 || keyCode != 0 else { return "Unset" }
        var words: [String] = []
        if carbonModifiers & UInt32(controlKey) != 0 { words.append("Control") }
        if carbonModifiers & UInt32(optionKey) != 0 { words.append("Option") }
        if carbonModifiers & UInt32(shiftKey) != 0 { words.append("Shift") }
        if carbonModifiers & UInt32(cmdKey) != 0 { words.append("Command") }
        words.append(KeyCombo.keyNames[Int(keyCode)]?.words ?? KeyCombo.keyGlyph(Int(keyCode)))
        return words.joined(separator: " ")
    }

    /// #3450: no keys yet, where the A key alone (code 0) is a choice too.
    package static let none = KeyCombo(keyCode: .max, carbonModifiers: 0, display: "")
    /// `label` and `spokenLabel` where a key alone can be chosen.
    package var anyLabel: String { self == .none ? "Unset" : self.chord == unsetKeyCombo.chord ? KeyCombo.keyGlyph(0) : label }
    package var anySpokenLabel: String { self == .none ? "Unset" : self.chord == unsetKeyCombo.chord ? KeyCombo.keyGlyph(0) : spokenLabel }

    /// Glyph/name for a bare key code, layout-independent — no NSEvent chars
    /// needed, unlike the old `RecorderView.keyName`. Special keys get their
    /// macOS glyph; everything else falls back to `codeToName` (already covers
    /// letters, digits, F1–F20, and punctuation), uppercased.
    private static func keyGlyph(_ code: Int) -> String {
        if let glyph = keyNames[code]?.glyph { return glyph }
        if let name = codeToName[code] { return name.uppercased() }
        return "Key\(code)"
    }

    /// Drawn glyph and spoken words per special key. The drawn label only: `parse`,
    /// `specString` and the hotkey registration go through `keyCodeTable`, which this
    /// does not touch, so Home still searches as "home" through the spec string.
    package static let keyNames: [Int: (glyph: String, words: String)] = [
        kVK_Space: ("Space", "Space"),
        kVK_Return: ("↩", "Return"),
        kVK_Tab: ("⇥", "Tab"),
        kVK_Delete: ("⌫", "Delete"),
        kVK_ForwardDelete: ("⌦", "Forward Delete"),
        kVK_Escape: ("⎋", "Escape"),
        kVK_LeftArrow: ("←", "Left Arrow"),
        kVK_RightArrow: ("→", "Right Arrow"),
        kVK_UpArrow: ("↑", "Up Arrow"),
        kVK_DownArrow: ("↓", "Down Arrow"),
        // #876: "PAGEDOWN" with four modifiers needed 8 pt to fit the 96 pt key-rule field.
        kVK_PageUp: ("⇞", "Page Up"),
        kVK_PageDown: ("⇟", "Page Down"),
        // #890: the glyphs macOS menus draw; these read HOME, END, Key76, Key71 before.
        kVK_Home: ("↖", "Home"),
        kVK_End: ("↘", "End"),
        kVK_ANSI_KeypadEnter: ("⌤", "Keypad Enter"),
        kVK_ANSI_KeypadClear: ("⌧", "Clear"),
        kVK_Help: ("Help", "Help"),
        // Keypad keys draw as "Pad" + the cap: a bare "1" would read the same as the top-row 1.
        kVK_ANSI_Keypad0: ("Pad0", "Keypad 0"), kVK_ANSI_Keypad1: ("Pad1", "Keypad 1"),
        kVK_ANSI_Keypad2: ("Pad2", "Keypad 2"), kVK_ANSI_Keypad3: ("Pad3", "Keypad 3"),
        kVK_ANSI_Keypad4: ("Pad4", "Keypad 4"), kVK_ANSI_Keypad5: ("Pad5", "Keypad 5"),
        kVK_ANSI_Keypad6: ("Pad6", "Keypad 6"), kVK_ANSI_Keypad7: ("Pad7", "Keypad 7"),
        kVK_ANSI_Keypad8: ("Pad8", "Keypad 8"), kVK_ANSI_Keypad9: ("Pad9", "Keypad 9"),
        kVK_ANSI_KeypadDecimal: ("Pad.", "Keypad Decimal"),
        kVK_ANSI_KeypadMultiply: ("Pad*", "Keypad Multiply"),
        kVK_ANSI_KeypadPlus: ("Pad+", "Keypad Plus"),
        kVK_ANSI_KeypadMinus: ("Pad-", "Keypad Minus"),
        kVK_ANSI_KeypadDivide: ("Pad/", "Keypad Divide"),
        kVK_ANSI_KeypadEquals: ("Pad=", "Keypad Equals"),
        kVK_ISO_Section: ("§", "Section"),
        kVK_JIS_Yen: ("¥", "Yen"),
        kVK_JIS_Underscore: ("_", "Underscore"),
        kVK_JIS_KeypadComma: ("Pad,", "Keypad Comma"),
        kVK_JIS_Eisu: ("英数", "Eisu"),
        kVK_JIS_Kana: ("かな", "Kana"),
    ]

    /// The combo stripped to what macOS actually arbitrates on. `display` is a label
    /// ("⌘⇧D") that two identical chords can disagree about — recorded on a different
    /// keyboard layout, or synced from a Mac with another one — so equality/hashing
    /// for "is this chord taken?" has to ignore it.
    package var chord: KeyCombo {
        KeyCombo(keyCode: keyCode, carbonModifiers: carbonModifiers, display: "")
    }
}

/// A combo that is recorded but intentionally empty — the action is disabled
/// until the user records a key for it. Registration skips any combo with no
/// modifier, so an unset combo never fires.
package let unsetKeyCombo = KeyCombo(keyCode: 0, carbonModifiers: 0, display: "Unset")

extension KeyCombo {
    /// Parse a manifest keybinding string ("cmd+alt+ctrl+l", "shift+f5",
    /// "cmd+space") into a KeyCombo. nil on an unknown key token. Modifier aliases:
    /// cmd/command/⌘, alt/opt/option/⌥, ctrl/control/⌃, shift/⇧. Powers
    /// `[[contributes.keybindings]]` (host API plan §C).
    package static func parse(_ string: String) -> KeyCombo? {
        let tokens = string.split(separator: "+").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }.filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        var mods: UInt32 = 0
        var keyToken: String?
        for t in tokens {
            switch t {
            case "cmd", "command", "⌘": mods |= UInt32(cmdKey)
            case "alt", "opt", "option", "⌥": mods |= UInt32(optionKey)
            case "ctrl", "control", "⌃": mods |= UInt32(controlKey)
            case "shift", "⇧": mods |= UInt32(shiftKey)
            default: keyToken = t // last non-modifier token is the key
            }
        }
        guard let keyToken, let code = keyCode(forName: keyToken) else { return nil }
        return KeyCombo(keyCode: code, carbonModifiers: mods, display: string)
    }

    /// Key-name → virtual keycode for the common keys a keybinding uses.
    private static func keyCode(forName name: String) -> UInt32? {
        Self.keyCodeTable[name].map(UInt32.init)
    }

    /// A canonical, re-parseable spec ("cmd+alt+q") built from the keyCode + modifier
    /// mask — the inverse of `parse`. `display` is for humans (⌘Q) and is NOT
    /// re-parseable, so the shortcut store serializes via this instead. Returns nil
    /// for an unset/unknown key (so a half-recorded combo isn't stored as a rule).
    package var specString: String? {
        guard let name = Self.codeToName[Int(keyCode)] else { return nil }
        var parts: [String] = []
        if carbonModifiers & UInt32(cmdKey) != 0 { parts.append("cmd") }
        if carbonModifiers & UInt32(optionKey) != 0 { parts.append("alt") }
        if carbonModifiers & UInt32(controlKey) != 0 { parts.append("ctrl") }
        if carbonModifiers & UInt32(shiftKey) != 0 { parts.append("shift") }
        parts.append(name)
        return parts.joined(separator: "+")
    }

    /// One name per key code, the same in every process. A key with two names in
    /// `keyCodeTable` (return/enter, delete/backspace, escape/esc) is named by the one
    /// in `preferredKeyNames`; `parse` still accepts both (#880).
    package static let codeToName: [Int: String] = nameTable(keyCodeTable.map { ($0.key, $0.value) })

    /// The names that win for a key with two. Dictionary order is seeded per process, so
    /// plain first-wins named Return "enter" on some launches and "return" on others.
    package static let preferredKeyNames: Set<String> = ["return", "delete", "escape"]

    /// Code → name over `pairs`, the same result in any order of `pairs`.
    package static func nameTable(_ pairs: [(name: String, code: Int)]) -> [Int: String] {
        Dictionary(pairs.map { ($0.code, $0.name) },
                   uniquingKeysWith: { a, b in preferredKeyNames.contains(a) ? a : b })
    }

    /// Single printable ASCII char for a virtual keycode (layout-independent), or nil
    /// for keys with no character (space, arrows, F-keys, return…). Lets a synthetic
    /// key event be stamped with the char a menu key-equivalent matches on, so e.g. ⌘W
    /// closes a window even under a non-Latin layout. See KeyInjector.stroke.
    package static func asciiChar(forKeyCode code: UInt32) -> String? {
        guard let name = codeToName[Int(code)], name.count == 1 else { return nil }
        return name
    }

    /// Menu key-equivalent for this combo: the printable char NSMenuItem matches/
    /// displays. nil for an unset combo or a key with no single char (so the caller
    /// clears the equivalent rather than show a bogus one). Space maps to " " so the
    /// menu renders it; AppKit shows it as the ␣ glyph.
    package var menuKeyEquivalent: String? {
        guard self != unsetKeyCombo else { return nil }
        if keyCode == UInt32(kVK_Space) { return " " }
        return KeyCombo.asciiChar(forKeyCode: keyCode)
    }

    /// Carbon modifier mask translated to AppKit flags for `keyEquivalentModifierMask`.
    package var menuModifierMask: NSEvent.ModifierFlags {
        var mask: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(cmdKey) != 0 { mask.insert(.command) }
        if carbonModifiers & UInt32(optionKey) != 0 { mask.insert(.option) }
        if carbonModifiers & UInt32(controlKey) != 0 { mask.insert(.control) }
        if carbonModifiers & UInt32(shiftKey) != 0 { mask.insert(.shift) }
        return mask
    }

    /// #2522: `menuModifierMask`'s inverse: AppKit flags to the Carbon mask (Command, Option, Control, Shift only).
    package static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var mods = 0
        if flags.contains(.command) { mods |= cmdKey }
        if flags.contains(.option) { mods |= optionKey }
        if flags.contains(.control) { mods |= controlKey }
        if flags.contains(.shift) { mods |= shiftKey }
        return UInt32(mods)
    }

    /// #2522: the character a menu item and a built key-down carry for `keyCode`: the key's own (layout-independent,
    /// `asciiChar`), else the function-key character AppKit uses for it; nil: neither (the Agents window's Go menu then
    /// lists a rebound drawer chord without a key).
    package static func menuCharacter(forKeyCode keyCode: UInt32) -> String? {
        if let c = asciiChar(forKeyCode: keyCode) { return c }
        return functionKeyCharacters[Int(keyCode)].flatMap { UnicodeScalar($0) }.map { String(Character($0)) }
    }

    /// #2522 F1: a menu item's key equivalent as a chord: the character to a key code (case-insensitive, through
    /// `keyCodeTable`, else the function-key characters), the mask to Carbon; an uppercase letter implies Shift (AppKit's
    /// rule for "C" with ⌘ is ⇧⌘C). nil: no equivalent, or a character no key code is known for (a shifted symbol).
    package static func menuChord(keyEquivalent key: String, mask: NSEvent.ModifierFlags) -> KeyCombo? {
        guard key.count == 1 else { return nil }
        var mods = carbonModifiers(mask)
        let lower = key.lowercased()
        if lower != key { mods |= UInt32(shiftKey) }
        let code: Int
        if let c = keyCodeTable[lower] { code = c }
        else if let s = key.unicodeScalars.first, let c = functionKeyCharacters.first(where: { $0.value == s.value })?.key { code = c }
        else { return nil }
        return KeyCombo(keyCode: UInt32(code), carbonModifiers: mods, display: "")
    }

    package static let functionKeyCharacters: [Int: UInt32] = [
        kVK_LeftArrow: 0xF702, kVK_RightArrow: 0xF703, kVK_UpArrow: 0xF700, kVK_DownArrow: 0xF701,
        kVK_Home: 0xF729, kVK_End: 0xF72B, kVK_PageUp: 0xF72C, kVK_PageDown: 0xF72D, kVK_ForwardDelete: 0xF728,
        kVK_Return: 0x0D, kVK_Tab: 0x09, kVK_Space: 0x20, kVK_Delete: 0x08, kVK_Escape: 0x1B,
        kVK_F1: 0xF704, kVK_F2: 0xF705, kVK_F3: 0xF706, kVK_F4: 0xF707, kVK_F5: 0xF708, kVK_F6: 0xF709,
        kVK_F7: 0xF70A, kVK_F8: 0xF70B, kVK_F9: 0xF70C, kVK_F10: 0xF70D, kVK_F11: 0xF70E, kVK_F12: 0xF70F,
    ]

    package static let keyCodeTable: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
        "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
        "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
        "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
        "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5,
        "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10,
        "f11": kVK_F11, "f12": kVK_F12, "f13": kVK_F13, "f14": kVK_F14,
        "f15": kVK_F15, "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18,
        "f19": kVK_F19, "f20": kVK_F20,
        "space": kVK_Space, "return": kVK_Return, "enter": kVK_Return,
        "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon,
        "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        "`": kVK_ANSI_Grave,
    ]
}

/// The user-rebindable global actions. Every trigger here — including the two
/// runner triggers that open the universal launcher (⌥Space, ⌥\\) — is
/// rebindable and can be cleared from Settings, so none are hard-wired anymore.
package enum ShortcutAction: String, CaseIterable, Sendable {
    case runner
    case runnerSpace
    case runnerBackslash
    case translate
    case settings
    case clipboard
    case agent
    case toggleAutocomplete
    case windowLeftHalf
    case windowRightHalf
    case windowTopHalf
    case windowBottomHalf
    case windowMaximize
    case windowCenter
    case menuBarToggleHidden
    case calendarTogglePopup
    case mixerCycleOutput
    case mixerToggleMicMute
    case copyScreenText
    case pickColor
    case agentSessions
    case agentIsland
    case sessionsMode
    case processInspector
    case processLab

    package var title: String {
        switch self {
        case .runner: return "Open Command Runner"
        case .runnerSpace: return "Open Command Runner (alt 1)"
        case .runnerBackslash: return "Open Command Runner (alt 2)"
        case .translate: return "Open Translate"
        case .settings: return "Open Settings"
        case .clipboard: return "Open Clipboard History"
        case .agent: return "Open Coding Agent"
        case .toggleAutocomplete: return "Toggle Inline Autocomplete"
        case .windowLeftHalf: return "Window: Left Half"
        case .windowRightHalf: return "Window: Right Half"
        case .windowTopHalf: return "Window: Top Half"
        case .windowBottomHalf: return "Window: Bottom Half"
        case .windowMaximize: return "Window: Maximize"
        case .windowCenter: return "Window: Center"
        case .menuBarToggleHidden: return "Menu Bar: Reveal/Hide Section"
        case .calendarTogglePopup: return "Calendar: Toggle Calendar"
        case .mixerCycleOutput: return "Volume Mixer: Next Sound Output"
        case .mixerToggleMicMute: return "Volume Mixer: Mute Every Microphone"
        case .copyScreenText: return "Screen: Copy Text from Region"
        case .pickColor: return "Screen: Pick Color"
        case .agentSessions: return "Open Agent Sessions"
        case .agentIsland: return "Open Agent Island"
        case .sessionsMode: return "Open Sessions Mode"
        case .processInspector: return "Open Process Inspector"
        case .processLab: return "Open Process Lab"
        }
    }

    /// Stable Carbon hot-key id used when (re)registering.
    package var hotKeyId: UInt32 {
        switch self {
        case .runner: return 1
        case .runnerSpace: return 2
        case .runnerBackslash: return 3
        case .clipboard: return 4
        case .agent: return 5
        case .windowLeftHalf: return 6
        case .windowRightHalf: return 7
        case .windowMaximize: return 8
        case .windowCenter: return 9
        case .windowTopHalf: return 10
        case .windowBottomHalf: return 11
        case .settings: return 12
        case .translate: return 13
        case .toggleAutocomplete: return 14
        case .menuBarToggleHidden: return 15
        case .calendarTogglePopup: return 16
        case .mixerCycleOutput: return 17
        case .copyScreenText: return 18
        case .pickColor: return 19
        case .mixerToggleMicMute: return 20
        case .agentSessions: return 21
        case .agentIsland: return 22
        case .sessionsMode: return 23
        case .processInspector: return 24
        case .processLab: return 25
        }
    }

    /// The extension that owns this fixed shortcut, if any. When that extension is
    /// disabled the shortcut is neither registered nor shown in Settings — so an
    /// extension-provided trigger comes and goes with the extension instead of
    /// lingering as a dead hardcoded binding. Translate is a Lua system extension
    /// (com.prosper.translate); its ⌥L opens that extension's runner mode.
    package var owningExtensionID: String? {
        switch self {
        case .translate: return "com.prosper.translate"
        case .menuBarToggleHidden: return "com.prosper.menubar"
        case .calendarTogglePopup: return "com.prosper.calendar"
        // #858: the Agent Sessions window reads the island's store, so it goes with the island.
        // #1536: the island it opens is the extension's own.
        // #2886: the launcher's Sessions mode reads that store too, and only says so while it is off.
        case .agentSessions, .agentIsland, .sessionsMode: return "com.prosper.agentisland"
        // #3021: its window belongs to the extension.
        case .processInspector: return "com.prosper.processinspector"
        case .processLab: return "com.prosper.processlab"   // #3210
        default: return nil
        }
    }


    /// Window-management actions; grouped so the Settings UI can list them apart
    /// from the app/launcher shortcuts.
    package var isWindowManagement: Bool {
        switch self {
        case .windowLeftHalf, .windowRightHalf, .windowTopHalf, .windowBottomHalf,
             .windowMaximize, .windowCenter:
            return true
        default:
            return false
        }
    }

    package var defaultCombo: KeyCombo {
        switch self {
        case .runner:
            return KeyCombo(SettingsKeys.Defaults.launcherHotKey)   // #2578: ⌘Space
        case .runnerSpace:
            return KeyCombo(SettingsKeys.Defaults.launcherAltHotKey)   // #2578: ⌥Space
        case .runnerBackslash:
            // No default — a spare alt slot the user can bind if they want a third.
            return unsetKeyCombo
        case .translate:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_L), carbonModifiers: UInt32(optionKey), display: "⌥L")
        case .settings:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_Backslash), carbonModifiers: UInt32(optionKey), display: "⌥\\")
        case .clipboard:
            return KeyCombo(SettingsKeys.Defaults.clipboardHotKey)   // #2578: ⇧⌥A
        case .agent:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_G), carbonModifiers: UInt32(optionKey), display: "⌥G")
        case .toggleAutocomplete:
            // Opt-in: no default combo, so it never collides out of the box.
            return unsetKeyCombo
        case .windowLeftHalf:
            return KeyCombo(keyCode: UInt32(kVK_LeftArrow), carbonModifiers: UInt32(controlKey | optionKey), display: "⌃⌥←")
        case .windowRightHalf:
            return KeyCombo(keyCode: UInt32(kVK_RightArrow), carbonModifiers: UInt32(controlKey | optionKey), display: "⌃⌥→")
        case .windowTopHalf:
            return KeyCombo(keyCode: UInt32(kVK_UpArrow), carbonModifiers: UInt32(controlKey | optionKey), display: "⌃⌥↑")
        case .windowBottomHalf:
            return KeyCombo(keyCode: UInt32(kVK_DownArrow), carbonModifiers: UInt32(controlKey | optionKey), display: "⌃⌥↓")
        case .windowMaximize:
            return KeyCombo(keyCode: UInt32(kVK_Return), carbonModifiers: UInt32(controlKey | optionKey), display: "⌃⌥↩")
        case .windowCenter:
            return KeyCombo(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(controlKey | optionKey), display: "⌃⌥C")
        case .menuBarToggleHidden:
            // Opt-in: no default combo so it never collides out of the box. The
            // chevron in the menu bar is the always-available trigger.
            return unsetKeyCombo
        case .calendarTogglePopup:
            // Opt-in: no default combo — the menu-bar icon is the always-available
            // trigger; rebind from the extension's Settings page.
            return unsetKeyCombo
        case .mixerCycleOutput:
            // Opt-in: cycling outputs behind a key the user did not choose is a
            // surprise, and the mixer panel already switches output by hand.
            return unsetKeyCombo
        case .mixerToggleMicMute:
            // Opt-in for the same reason: silencing every microphone from a key
            // nobody picked is the last thing to do by surprise.
            return unsetKeyCombo
        case .copyScreenText, .pickColor:
            // Opt-in: the runner (`:ocr` / `:color`) is the always-available trigger.
            return unsetKeyCombo
        case .agentSessions:
            // #1177: ⇧⌥S, the same shape as Clipboard History's ⇧⌥A. A saved choice, cleared included, still wins.
            return KeyCombo(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: UInt32(optionKey | shiftKey), display: "⇧⌥S")
        case .sessionsMode:
            // #2886: opt-in; the launcher's Sessions entry and its "s " prefix are there without a key.
            return unsetKeyCombo
        case .agentIsland:
            // #1536 (OQ-95): opt-in; the launcher's Open Agent Island command is the always-available trigger.
            return unsetKeyCombo
        case .processInspector:
            // #3466: ⇧⌥⌫, registered only while the extension is on. A saved choice, cleared included, still wins.
            return KeyCombo(keyCode: UInt32(kVK_Delete), carbonModifiers: UInt32(optionKey | shiftKey), display: "⇧⌥⌫")
        case .processLab:
            // #3210: opt-in; the launcher's Process Lab entry is there without a key.
            return unsetKeyCombo
        }
    }
}

extension ShortcutAction {
    /// #1177: a default nobody chose never takes a key from a binding the person made. Only
    /// Open Agent Sessions and Open Process Inspector (#3466) stand down, and only with nothing saved (`saved` false) and its chord
    /// in `held` (`ShortcutStore.heldChords`); then it is not registered and raises no notice.
    /// Every other action, and a saved choice, registers as before (first claim wins).
    package static func defaultStandsDown(_ action: ShortcutAction, saved: Bool, combo: KeyCombo,
                                  held: Set<KeyCombo>) -> Bool {
        (action == .agentSessions || action == .processInspector) && !saved && held.contains(combo.chord)
    }
}
