import AppKit
import Carbon
import Foundation
import ProsperCore

/// A rebindable key combination: a virtual key code plus a Carbon modifier mask
/// (kVK_* / cmdKey|optionKey|controlKey|shiftKey), with a cached display string.
struct KeyCombo: Codable, Equatable, Hashable, Sendable {
    var keyCode: UInt32
    var carbonModifiers: UInt32
    var display: String
}

extension KeyCombo {
    /// #2578: a default from ProsperCore's `SettingsKeys.Defaults` (the same three fields).
    init(_ stored: SettingsKeys.HotKey) {
        self.init(keyCode: stored.keyCode, carbonModifiers: stored.carbonModifiers, display: stored.display)
    }
}

/// A user-defined global shortcut that opens the command runner pre-seeded with
/// a given activation `prefix`, so pressing it jumps straight into a command /
/// extension without typing its prefix (e.g. prefix "o " → open-app; ">" →
/// shell). An empty prefix opens the runner blank. `label` is shown in Settings.
struct CustomShortcut: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var combo: KeyCombo
    var prefix: String
    var label: String

    init(id: UUID = UUID(), combo: KeyCombo, prefix: String, label: String) {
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
struct AppShortcut: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    /// Bundle id ("com.apple.Safari") or absolute `.app` path — the same identifier
    /// convention the key-mapping rows store (`app.bundleId ?? app.url.path`).
    var target: String
    var combo: KeyCombo
    /// Display name captured at bind time, so Settings and the hotkey-conflict
    /// notification can name the app without waiting on an `AppIndex` rebuild.
    var name: String

    init(id: UUID = UUID(), target: String, combo: KeyCombo, name: String) {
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
    static let hotKeyIdBase: UInt32 = 200

    /// Hard cap on registered app shortcuts, so an id can never reach 300 and
    /// silently hijack an extension's keybinding.
    static let maxRegistered = 100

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
    static func registrations(_ list: [AppShortcut]) -> [(id: UInt32, shortcut: AppShortcut)] {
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
    static func duplicateComboIDs(_ list: [AppShortcut]) -> Set<UUID> {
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
    var label: String {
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
    var spokenLabel: String {
        guard carbonModifiers != 0 || keyCode != 0 else { return "Unset" }
        var words: [String] = []
        if carbonModifiers & UInt32(controlKey) != 0 { words.append("Control") }
        if carbonModifiers & UInt32(optionKey) != 0 { words.append("Option") }
        if carbonModifiers & UInt32(shiftKey) != 0 { words.append("Shift") }
        if carbonModifiers & UInt32(cmdKey) != 0 { words.append("Command") }
        words.append(KeyCombo.keyNames[Int(keyCode)]?.words ?? KeyCombo.keyGlyph(Int(keyCode)))
        return words.joined(separator: " ")
    }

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
    static let keyNames: [Int: (glyph: String, words: String)] = [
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
    var chord: KeyCombo {
        KeyCombo(keyCode: keyCode, carbonModifiers: carbonModifiers, display: "")
    }
}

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

/// A combo that is recorded but intentionally empty — the action is disabled
/// until the user records a key for it. Registration skips any combo with no
/// modifier, so an unset combo never fires.
let unsetKeyCombo = KeyCombo(keyCode: 0, carbonModifiers: 0, display: "Unset")

extension KeyCombo {
    /// Parse a manifest keybinding string ("cmd+alt+ctrl+l", "shift+f5",
    /// "cmd+space") into a KeyCombo. nil on an unknown key token. Modifier aliases:
    /// cmd/command/⌘, alt/opt/option/⌥, ctrl/control/⌃, shift/⇧. Powers
    /// `[[contributes.keybindings]]` (host API plan §C).
    static func parse(_ string: String) -> KeyCombo? {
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
    var specString: String? {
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
    static let codeToName: [Int: String] = nameTable(keyCodeTable.map { ($0.key, $0.value) })

    /// The names that win for a key with two. Dictionary order is seeded per process, so
    /// plain first-wins named Return "enter" on some launches and "return" on others.
    static let preferredKeyNames: Set<String> = ["return", "delete", "escape"]

    /// Code → name over `pairs`, the same result in any order of `pairs`.
    static func nameTable(_ pairs: [(name: String, code: Int)]) -> [Int: String] {
        Dictionary(pairs.map { ($0.code, $0.name) },
                   uniquingKeysWith: { a, b in preferredKeyNames.contains(a) ? a : b })
    }

    /// Single printable ASCII char for a virtual keycode (layout-independent), or nil
    /// for keys with no character (space, arrows, F-keys, return…). Lets a synthetic
    /// key event be stamped with the char a menu key-equivalent matches on, so e.g. ⌘W
    /// closes a window even under a non-Latin layout. See KeyInjector.stroke.
    static func asciiChar(forKeyCode code: UInt32) -> String? {
        guard let name = codeToName[Int(code)], name.count == 1 else { return nil }
        return name
    }

    /// Menu key-equivalent for this combo: the printable char NSMenuItem matches/
    /// displays. nil for an unset combo or a key with no single char (so the caller
    /// clears the equivalent rather than show a bogus one). Space maps to " " so the
    /// menu renders it; AppKit shows it as the ␣ glyph.
    var menuKeyEquivalent: String? {
        guard self != unsetKeyCombo else { return nil }
        if keyCode == UInt32(kVK_Space) { return " " }
        return KeyCombo.asciiChar(forKeyCode: keyCode)
    }

    /// Carbon modifier mask translated to AppKit flags for `keyEquivalentModifierMask`.
    var menuModifierMask: NSEvent.ModifierFlags {
        var mask: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(cmdKey) != 0 { mask.insert(.command) }
        if carbonModifiers & UInt32(optionKey) != 0 { mask.insert(.option) }
        if carbonModifiers & UInt32(controlKey) != 0 { mask.insert(.control) }
        if carbonModifiers & UInt32(shiftKey) != 0 { mask.insert(.shift) }
        return mask
    }

    /// #2522: `menuModifierMask`'s inverse: AppKit flags to the Carbon mask (Command, Option, Control, Shift only).
    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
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
    static func menuCharacter(forKeyCode keyCode: UInt32) -> String? {
        if let c = asciiChar(forKeyCode: keyCode) { return c }
        return functionKeyCharacters[Int(keyCode)].flatMap { UnicodeScalar($0) }.map { String(Character($0)) }
    }

    /// #2522 F1: a menu item's key equivalent as a chord: the character to a key code (case-insensitive, through
    /// `keyCodeTable`, else the function-key characters), the mask to Carbon; an uppercase letter implies Shift (AppKit's
    /// rule for "C" with ⌘ is ⇧⌘C). nil: no equivalent, or a character no key code is known for (a shifted symbol).
    static func menuChord(keyEquivalent key: String, mask: NSEvent.ModifierFlags) -> KeyCombo? {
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

    static let functionKeyCharacters: [Int: UInt32] = [
        kVK_LeftArrow: 0xF702, kVK_RightArrow: 0xF703, kVK_UpArrow: 0xF700, kVK_DownArrow: 0xF701,
        kVK_Home: 0xF729, kVK_End: 0xF72B, kVK_PageUp: 0xF72C, kVK_PageDown: 0xF72D, kVK_ForwardDelete: 0xF728,
        kVK_Return: 0x0D, kVK_Tab: 0x09, kVK_Space: 0x20, kVK_Delete: 0x08, kVK_Escape: 0x1B,
        kVK_F1: 0xF704, kVK_F2: 0xF705, kVK_F3: 0xF706, kVK_F4: 0xF707, kVK_F5: 0xF708, kVK_F6: 0xF709,
        kVK_F7: 0xF70A, kVK_F8: 0xF70B, kVK_F9: 0xF70C, kVK_F10: 0xF70D, kVK_F11: 0xF70E, kVK_F12: 0xF70F,
    ]

    static let keyCodeTable: [String: Int] = [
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
enum ShortcutAction: String, CaseIterable, Sendable {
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

    var title: String {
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
        }
    }

    /// Stable Carbon hot-key id used when (re)registering.
    var hotKeyId: UInt32 {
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
        }
    }

    /// The extension that owns this fixed shortcut, if any. When that extension is
    /// disabled the shortcut is neither registered nor shown in Settings — so an
    /// extension-provided trigger comes and goes with the extension instead of
    /// lingering as a dead hardcoded binding. Translate is a Lua system extension
    /// (com.prosper.translate); its ⌥L opens that extension's runner mode.
    var owningExtensionID: String? {
        switch self {
        case .translate: return "com.prosper.translate"
        case .menuBarToggleHidden: return "com.prosper.menubar"
        case .calendarTogglePopup: return "com.prosper.calendar"
        // #858: the Agent Sessions window reads the island's store, so it goes with the island.
        // #1536: the island it opens is the extension's own.
        case .agentSessions, .agentIsland: return "com.prosper.agentisland"
        default: return nil
        }
    }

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

    /// Window-management actions; grouped so the Settings UI can list them apart
    /// from the app/launcher shortcuts.
    var isWindowManagement: Bool {
        switch self {
        case .windowLeftHalf, .windowRightHalf, .windowTopHalf, .windowBottomHalf,
             .windowMaximize, .windowCenter:
            return true
        default:
            return false
        }
    }

    var defaultCombo: KeyCombo {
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
        case .agentIsland:
            // #1536 (OQ-95): opt-in; the launcher's Open Agent Island command is the always-available trigger.
            return unsetKeyCombo
        }
    }
}

extension ShortcutAction {
    /// #1177: a default nobody chose never takes a key from a binding the person made. Only
    /// Open Agent Sessions stands down, and only with nothing saved (`saved` false) and its chord
    /// in `held` (`ShortcutStore.heldChords`); then it is not registered and raises no notice.
    /// Every other action, and a saved choice, registers as before (first claim wins).
    static func defaultStandsDown(_ action: ShortcutAction, saved: Bool, combo: KeyCombo,
                                  held: Set<KeyCombo>) -> Bool {
        action == .agentSessions && !saved && held.contains(combo.chord)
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
    static func drawerRefusal(_ combo: KeyCombo, for chord: AgentsDrawerChord,
                              windowChords: [(title: String, chord: KeyCombo)],
                              menuChords: [(title: String, chord: KeyCombo)]) -> String? {
        guard combo.carbonModifiers != 0 else { return nil }
        guard combo.carbonModifiers & UInt32(cmdKey) != 0 else {
            return "\(combo.label) needs Command (\u{2318}) to work in the Agents window."
        }
        let c = combo.chord
        func taken(_ owner: String) -> String { "\(combo.label) is already used by \u{201C}\(owner)\u{201D}." }
        if let o = AgentsDrawerChord.allCases.first(where: { $0 != chord && drawerCombo(for: $0).chord == c }) {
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

    var title: String {
        switch self {
        case .context: return "Toggle Context"
        case .activity: return "Toggle Activity"
        case .both: return "Toggle Context and Activity"
        }
    }

    var defaultCombo: KeyCombo {
        let mods = UInt32(cmdKey | shiftKey)
        switch self {
        case .context: return KeyCombo(keyCode: UInt32(kVK_ANSI_X), carbonModifiers: mods, display: "\u{21E7}\u{2318}X")
        case .activity: return KeyCombo(keyCode: UInt32(kVK_ANSI_Z), carbonModifiers: mods, display: "\u{21E7}\u{2318}Z")
        case .both: return KeyCombo(keyCode: UInt32(kVK_ANSI_Grave), carbonModifiers: mods, display: "\u{21E7}\u{2318}`")
        }
    }

    /// Edit > Redo's chord: whichever drawer chord holds it leaves it to a text field or view.
    static let redoChord = KeyCombo(keyCode: UInt32(kVK_ANSI_Z), carbonModifiers: UInt32(cmdKey | shiftKey), display: "")
}
