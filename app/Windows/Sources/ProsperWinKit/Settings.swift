// settings.json (#2579, W10; docs/windows-app-design.md section 4 "Settings" and "Data folder", section 6 row W10):
// the Windows shell's settings, local (not roaming), in `<data folder>\settings.json`, named by C5's `SettingsKeys`
// with its defaults for anything absent.
//
//   - One JSON object. Each key is the Mac's key string (`SettingsKeys`); a hotkey is the Mac's `KeyCombo` JSON as an
//     object, {"keyCode": 49, "carbonModifiers": 2048, "display": "Alt+Space"} (a kVK key code and a Carbon mask;
//     `WindowsHotKey.resolve` maps it). Unknown keys are left alone.
//   - Read at launch and on change: the shell polls `reloadIfChanged()` on a timer; a change of the file's bytes
//     decodes it again. A value of the wrong type reads as its default and is reported; a file that is not a JSON
//     object (a half-written save) keeps the settings read before it and is reported once.
//   - Written once, at first launch (`createIfMissing`, synchronously): a document with every key at its Windows
//     value, so "Open settings file" opens something to edit. Nothing else writes it, so nothing is pending at
//     WM_ENDSESSION (QA q1578: start at login is the registry, written at the click).
//
// Plain Foundation: the rows run on the Mac and on the runner over temp folders.
import Foundation
import ProsperCore

/// The values settings.json holds. Every field has `SettingsKeys.Defaults`' value until the file says otherwise.
public struct WindowsSettings: Equatable, Sendable {
    public var clipboardHistoryEnabled = SettingsKeys.Defaults.clipboardHistoryEnabled
    public var clipboardHistoryMaxItems = SettingsKeys.Defaults.clipboardHistoryMaxItems
    public var snippetsEnabled = SettingsKeys.Defaults.snippetsEnabled
    public var snippetsAutoExpand = SettingsKeys.Defaults.snippetsAutoExpand
    public var snippetsExpandOnWordBoundary = SettingsKeys.Defaults.snippetsExpandOnWordBoundary
    public var snippetsRestoreClipboard = SettingsKeys.Defaults.snippetsRestoreClipboard
    /// Exe names where expansion is off; nil (absent) is Windows' own list (`SecureFocus.defaultIgnoredExes`), never
    /// the Mac's bundle ids.
    public var snippetsIgnoredExes: [String]?
    public var emojiSuggestionsEnabled = SettingsKeys.Defaults.emojiSuggestionsEnabled
    public var emojiSkinTone = SettingsKeys.Defaults.emojiSkinTone
    public var emojiGender = SettingsKeys.Defaults.emojiGender
    /// `shortcut.runner`; nil (absent) is Windows' default, Alt+Space.
    public var launcherHotKey: SettingsKeys.HotKey?
    /// `shortcut.clipboard`; nil (absent) is Windows' default, Alt+Shift+V.
    public var clipboardHotKey: SettingsKeys.HotKey?

    public init() {}

    /// The combos written into a new settings.json: Windows' defaults spelled the Mac's way (option = Alt), so they
    /// map back to Alt+Space and Alt+Shift+V.
    public static let launcherHotKeyDefault = SettingsKeys.HotKey(
        keyCode: 0x31, carbonModifiers: SettingsKeys.CarbonModifier.option, display: "Alt+Space")
    public static let clipboardHotKeyDefault = SettingsKeys.HotKey(
        keyCode: 0x09, carbonModifiers: SettingsKeys.CarbonModifier.option | SettingsKeys.CarbonModifier.shift,
        display: "Alt+Shift+V")

    /// Decodes a settings.json object. Absent keys keep their defaults; a present key of the wrong type, or a number
    /// that is not a whole number, keeps its default and adds a line to `problems`.
    public static func decode(_ object: [String: Any]) -> (settings: WindowsSettings, problems: [String]) {
        var settings = WindowsSettings()
        var problems: [String] = []
        func bool(_ key: String, _ apply: (Bool) -> Void) {
            guard let value = object[key] else { return }
            if let flag = SettingsJSON.bool(value) { apply(flag) } else { problems.append(Self.problem(key, "true or false")) }
        }
        bool(SettingsKeys.clipboardHistoryEnabled) { settings.clipboardHistoryEnabled = $0 }
        bool(SettingsKeys.snippetsEnabled) { settings.snippetsEnabled = $0 }
        bool(SettingsKeys.snippetsAutoExpand) { settings.snippetsAutoExpand = $0 }
        bool(SettingsKeys.snippetsExpandOnWordBoundary) { settings.snippetsExpandOnWordBoundary = $0 }
        bool(SettingsKeys.snippetsRestoreClipboard) { settings.snippetsRestoreClipboard = $0 }
        bool(SettingsKeys.emojiSuggestionsEnabled) { settings.emojiSuggestionsEnabled = $0 }

        if let value = object[SettingsKeys.clipboardHistoryMaxItems] {
            // A whole number in Int's range first (a JSON number is a Double: 1e300 or 2.5 would trap or truncate in
            // Int(_:)), then clamped like the Mac's read.
            if let count = SettingsJSON.integer(value) {
                let range = SettingsKeys.Defaults.clipboardHistoryMaxRange
                settings.clipboardHistoryMaxItems = min(max(count, range.lowerBound), range.upperBound)
            } else {
                problems.append(Self.problem(SettingsKeys.clipboardHistoryMaxItems, "a whole number"))
            }
        }
        if let value = object[SettingsKeys.snippetsIgnoredBundleIds] {
            if let names = value as? [Any], let strings = SettingsJSON.strings(names) {
                settings.snippetsIgnoredExes = strings
            } else {
                problems.append(Self.problem(SettingsKeys.snippetsIgnoredBundleIds, "a list of exe names"))
            }
        }
        if let value = object[SettingsKeys.emojiSkinTone] {
            if let raw = value as? String, let tone = EmojiSkinTone(rawValue: raw) {
                settings.emojiSkinTone = tone
            } else {
                problems.append(Self.problem(SettingsKeys.emojiSkinTone, "a skin tone name"))
            }
        }
        if let value = object[SettingsKeys.emojiGender] {
            if let raw = value as? String, let gender = EmojiGender(rawValue: raw) {
                settings.emojiGender = gender
            } else {
                problems.append(Self.problem(SettingsKeys.emojiGender, "a gender name"))
            }
        }
        func hotKey(_ key: String) -> SettingsKeys.HotKey? {
            guard let value = object[key] else { return nil }
            if let combo = SettingsJSON.hotKey(value) { return combo }
            problems.append(Self.problem(key, "{\"keyCode\": 0-65535, \"carbonModifiers\": 0-65535}"))
            return nil
        }
        settings.launcherHotKey = hotKey(SettingsKeys.launcherHotKey)
        settings.clipboardHotKey = hotKey(SettingsKeys.clipboardHotKey)
        return (settings, problems)
    }

    /// The document a new settings.json holds: every key at its Windows value.
    public static func defaultDocument() -> [String: Any] {
        let defaults = WindowsSettings()
        func combo(_ hotKey: SettingsKeys.HotKey) -> [String: Any] {
            ["keyCode": Int(hotKey.keyCode), "carbonModifiers": Int(hotKey.carbonModifiers), "display": hotKey.display]
        }
        return [
            SettingsKeys.clipboardHistoryEnabled: defaults.clipboardHistoryEnabled,
            SettingsKeys.clipboardHistoryMaxItems: defaults.clipboardHistoryMaxItems,
            SettingsKeys.snippetsEnabled: defaults.snippetsEnabled,
            SettingsKeys.snippetsAutoExpand: defaults.snippetsAutoExpand,
            SettingsKeys.snippetsExpandOnWordBoundary: defaults.snippetsExpandOnWordBoundary,
            SettingsKeys.snippetsRestoreClipboard: defaults.snippetsRestoreClipboard,
            SettingsKeys.emojiSuggestionsEnabled: defaults.emojiSuggestionsEnabled,
            SettingsKeys.emojiSkinTone: defaults.emojiSkinTone.rawValue,
            SettingsKeys.emojiGender: defaults.emojiGender.rawValue,
            SettingsKeys.launcherHotKey: combo(launcherHotKeyDefault),
            SettingsKeys.clipboardHotKey: combo(clipboardHotKeyDefault),
        ]
    }

    /// The snippet expander's preferences: expansion runs when snippets are on and auto-expand is on (the Mac's
    /// `snippetsEnabled && snippetsAutoExpand`), the word-boundary switch, and the ignore list (Windows' own exe names
    /// unless the file has one). Read at launch.
    @MainActor
    public var snippetPreferences: WindowsSnippetPreferences {
        WindowsSnippetPreferences(autoExpandActive: snippetsEnabled && snippetsAutoExpand,
                                  expandOnWordBoundary: snippetsExpandOnWordBoundary,
                                  ignoredExes: snippetsIgnoredExes ?? SecureFocus.defaultIgnoredExes)
    }

    /// The Windows hotkeys for the launcher and the clipboard history list (`WindowsHotKey.resolve`: nothing stored
    /// or the Mac's default gives Windows' default; an unmappable combo gives it too, with a problem).
    public var resolvedHotKeys: (launcher: WindowsHotKey, clipboardHistory: WindowsHotKey, problems: [String]) {
        let launcher = WindowsHotKey.resolve(stored: launcherHotKey, macDefault: SettingsKeys.Defaults.launcherHotKey,
                                             windowsDefault: .launcherDefault, label: "Launcher")
        let history = WindowsHotKey.resolve(stored: clipboardHotKey, macDefault: SettingsKeys.Defaults.clipboardHotKey,
                                            windowsDefault: .clipboardHistoryDefault, label: "Clipboard history")
        return (launcher.hotKey, history.hotKey, [launcher.problem, history.problem].compactMap { $0 })
    }

    static func problem(_ key: String, _ expected: String) -> String {
        "settings.json: \(key) is not \(expected); using the default"
    }
}

/// JSONSerialization's values read strictly: a Bool is only `true`/`false` (never the number 1), a number only a
/// number (never a Bool).
enum SettingsJSON {
    static func isBool(_ value: Any) -> Bool {
        #if canImport(Darwin)
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        // corelibs: a JSON true/false is an NSNumber made from a Bool (objCType "c") or a Swift Bool.
        if type(of: value) == Bool.self { return true }
        guard let number = value as? NSNumber else { return false }
        return String(cString: number.objCType) == "c"
        #endif
    }

    static func bool(_ value: Any) -> Bool? {
        guard isBool(value) else { return nil }
        if let flag = value as? Bool { return flag }
        return (value as? NSNumber)?.boolValue
    }

    /// A whole number in Int's range; nil for a Bool, a fraction, NaN, an infinity or a value past Int's range
    /// (Int(exactly:) refuses each of them, where Int(_:) would trap or truncate).
    static func integer(_ value: Any) -> Int? {
        guard !isBool(value) else { return nil }
        let double: Double
        if let number = value as? NSNumber {
            double = number.doubleValue
        } else if let whole = value as? Int {
            double = Double(whole)
        } else if let fraction = value as? Double {
            double = fraction
        } else {
            return nil
        }
        return Int(exactly: double)
    }

    static func strings(_ values: [Any]) -> [String]? {
        var strings: [String] = []
        for value in values {
            guard let string = value as? String else { return nil }
            strings.append(string)
        }
        return strings
    }

    /// The Mac's KeyCombo object: keyCode and carbonModifiers whole numbers in 0...0xFFFF (both are 16-bit on the
    /// Mac), display optional.
    static func hotKey(_ value: Any) -> SettingsKeys.HotKey? {
        guard let object = value as? [String: Any],
              let keyCodeValue = object["keyCode"], let keyCode = integer(keyCodeValue), (0...0xFFFF).contains(keyCode),
              let modifiersValue = object["carbonModifiers"], let modifiers = integer(modifiersValue),
              (0...0xFFFF).contains(modifiers) else { return nil }
        let display = object["display"] as? String ?? ""
        return SettingsKeys.HotKey(keyCode: UInt32(keyCode), carbonModifiers: UInt32(modifiers), display: display)
    }
}

/// settings.json on disk: the last good `settings`, re-read when the file's bytes change. On the main actor, the loop
/// thread's (the shell reads it at launch and from its timer).
@MainActor
public final class WindowsSettingsFile {
    public let url: URL
    public private(set) var settings = WindowsSettings()
    /// Where problems are told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }
    /// The bytes last read; nil when the file was missing (or never read).
    private var lastBytes: Data?
    private var everRead = false

    public init(url: URL) {
        self.url = url
    }

    /// Reads the file when its bytes differ from the last read (always on the first call). True when `settings`
    /// changed. Missing: the defaults. Not a JSON object: the settings read before stay, reported. Each problem is
    /// reported once per distinct content.
    @discardableResult
    public func reloadIfChanged() -> Bool {
        let bytes = try? Data(contentsOf: url)
        if everRead, bytes == lastBytes { return false }
        everRead = true
        lastBytes = bytes
        let before = settings
        guard let bytes else {
            settings = WindowsSettings()
            return settings != before
        }
        guard let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            report("settings.json: not a JSON object; keeping the settings read before it")
            return false
        }
        let decoded = WindowsSettings.decode(object)
        for problem in decoded.problems { report(problem) }
        settings = decoded.settings
        return settings != before
    }

    /// First launch: writes `WindowsSettings.defaultDocument()` when no file is there (an existing file, valid or
    /// not, is never replaced). True when it wrote; a failed write is reported.
    @discardableResult
    public func createIfMissing() -> Bool {
        guard !FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            let data = try JSONSerialization.data(withJSONObject: WindowsSettings.defaultDocument(),
                                                  options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return true
        } catch {
            report("settings.json: writing the default file failed: \(error)")
            return false
        }
    }
}
