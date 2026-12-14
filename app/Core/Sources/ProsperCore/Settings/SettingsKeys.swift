import Foundation

/// #2578 (Windows C5): the settings both shells read, by the same names: the Windows v1 subset of the Mac's
/// `Preferences` keys (app/Sources/ProsperApp/Preferences.swift) and the hotkey keys of `ShortcutStore`
/// (app/Sources/ProsperApp/Shortcuts.swift), with their default values. The Mac reads its keys and defaults from here,
/// so every string is the one the Mac has always stored under: a changed string would lose that setting for every
/// user (`SettingsKeysTests` pins each one literally). Keys the Windows v1 does not use stay in `Preferences`.
public enum SettingsKeys {
    // MARK: Clipboard history

    /// Capture on or off (Bool).
    public static let clipboardHistoryEnabled = "clipboardHistoryEnabled"
    /// Max retained unpinned entries (Int), clamped to `Defaults.clipboardHistoryMaxRange` on read and write.
    public static let clipboardHistoryMaxItems = "clipboardHistoryMaxItems"

    // MARK: Snippets

    /// Master switch for the Snippets feature (Bool).
    public static let snippetsEnabled = "snippetsEnabled"
    /// Typing a keyword expands it in place, system-wide (Bool).
    public static let snippetsAutoExpand = "snippetsAutoExpand"
    /// A keyword fires only after a trailing word-boundary delimiter (Bool).
    public static let snippetsExpandOnWordBoundary = "snippetsExpandOnWordBoundary"
    /// The prior clipboard is restored after a paste-based expansion (Bool).
    public static let snippetsRestoreClipboard = "snippetsRestoreClipboard"
    /// Apps where expansion is suppressed ([String]; Mac: bundle ids).
    public static let snippetsIgnoredBundleIds = "snippetsIgnoredBundleIds"

    // MARK: Emoji (the launcher's `LauncherPreferences`)

    /// Typing `:name` offers an emoji answer (Bool).
    public static let emojiSuggestionsEnabled = "emojiSuggestionsEnabled"
    /// `EmojiSkinTone.rawValue` (String).
    public static let emojiSkinTone = "emojiSkinTone"
    /// `EmojiGender.rawValue` (String).
    public static let emojiGender = "emojiGender"

    // MARK: Hotkeys

    /// The key a rebindable action's combo is stored under (Mac: `ShortcutStore`, every `ShortcutAction`): the
    /// JSON of a `HotKey` (the Mac's `KeyCombo`) as Data. `action` is the Mac's `ShortcutAction.rawValue`.
    public static func shortcut(_ action: String) -> String { "shortcut.\(action)" }
    /// Open Command Runner (Mac `ShortcutAction.runner`).
    public static let launcherHotKey = shortcut("runner")
    /// Open Command Runner, alt 1 (Mac `ShortcutAction.runnerSpace`).
    public static let launcherAltHotKey = shortcut("runnerSpace")
    /// Open Clipboard History (Mac `ShortcutAction.clipboard`).
    public static let clipboardHotKey = shortcut("clipboard")

    /// A stored hotkey, field for field the Mac's `KeyCombo` (same names, so the JSON the Mac writes decodes here):
    /// `keyCode` is a macOS virtual key code (kVK_*, the ANSI key position), `carbonModifiers` a Carbon mask
    /// (cmdKey 0x100, shiftKey 0x200, optionKey 0x800, controlKey 0x1000), `display` the cached glyph label.
    /// A shell on another OS maps both numbers to its own key and modifier codes.
    public struct HotKey: Codable, Equatable, Hashable, Sendable {
        public var keyCode: UInt32
        public var carbonModifiers: UInt32
        public var display: String

        public init(keyCode: UInt32, carbonModifiers: UInt32, display: String) {
            self.keyCode = keyCode
            self.carbonModifiers = carbonModifiers
            self.display = display
        }
    }

    /// Carbon modifier bits, the values of Carbon's `cmdKey`, `shiftKey`, `optionKey` and `controlKey`
    /// (Events.h), which the core cannot import.
    public enum CarbonModifier {
        public static let command: UInt32 = 0x0100
        public static let shift: UInt32 = 0x0200
        public static let option: UInt32 = 0x0800
        public static let control: UInt32 = 0x1000
    }

    /// The value each key reads as when nothing is stored.
    public enum Defaults {
        public static let clipboardHistoryEnabled = true
        public static let clipboardHistoryMaxItems = 500
        /// A stored value outside it is clamped, so a stray value can not make the store unbounded or empty.
        public static let clipboardHistoryMaxRange = 10...5000

        public static let snippetsEnabled = true
        public static let snippetsAutoExpand = false
        public static let snippetsExpandOnWordBoundary = false
        public static let snippetsRestoreClipboard = true
        /// Mac bundle ids where expansion is suppressed until the user edits the list: Prosper's own surfaces,
        /// password managers and launchers (text expansion in a password field or a command palette is unwanted).
        /// Mac only in content: a Windows shell seeds its own list of exe names.
        public static let snippetsIgnoredBundleIds: Set<String> = [
            "com.bitwarden.desktop",
            "com.apple.Passwords",
            "org.keepassxc.keepassxc",
            "com.raycast.macos",
            "com.runningwithcrows.alfred",
            "com.apple.Spotlight",
        ]

        public static let emojiSuggestionsEnabled = true
        public static let emojiSkinTone: EmojiSkinTone = .none
        public static let emojiGender: EmojiGender = .male

        /// Cmd+Space (kVK_Space 0x31).
        public static let launcherHotKey = HotKey(keyCode: 0x31, carbonModifiers: CarbonModifier.command,
                                                  display: "⌘Space")
        /// Option+Space (kVK_Space 0x31).
        public static let launcherAltHotKey = HotKey(keyCode: 0x31, carbonModifiers: CarbonModifier.option,
                                                     display: "⌥Space")
        /// Shift+Option+A (kVK_ANSI_A 0x00).
        public static let clipboardHotKey = HotKey(keyCode: 0x00,
                                                   carbonModifiers: CarbonModifier.option | CarbonModifier.shift,
                                                   display: "⇧⌥A")
    }
}
