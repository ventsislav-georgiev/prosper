// settings.json (#2579, W10; docs/windows-app-design.md section 4 "Settings" and "Data folder", section 6 row W10):
// the Windows shell's settings, local (not roaming), in `<data folder>\settings.json`, named by C5's `SettingsKeys`
// with its defaults for anything absent.
//
//   - One JSON object. Each key is the Mac's key string (`SettingsKeys`); a hotkey is the Mac's `KeyCombo` JSON as an
//     object, {"keyCode": 49, "carbonModifiers": 2048, "display": "Alt+Space"} (a kVK key code and a Carbon mask;
//     `WindowsHotKey.resolve` maps it). Unknown keys are left alone.
//   - Read at launch and on change: the shell polls `reloadIfChanged()` on a timer; a change of the file's bytes
//     decodes it again. A value of the wrong type reads as its default and is reported; a file that is not a JSON
//     object (a half-written save) keeps the settings read before it and is reported once. #2608 (QA q1608 n3): so
//     does a file that exists but cannot be read (an editor holding it without share-read); only a missing file is
//     the defaults. #2609 (QA q1609 n1): the clipboard history cap never falls back to the default once a valid cap
//     was read in this run: an absent or invalid cap key, or a missing file, keeps the last valid cap (a fallback
//     would trim the history). #2610 (QA q1610 n1): before any valid cap in this run (a bad edit, then a restart),
//     the cap is the stored history's size clamped to 10...5000 when above the default (`keepStoredHistory`).
//   - Live (#2608): the hotkeys rebind, the clipboard history cap trims the store and the launcher's emoji keys
//     apply (`WindowsLiveSettings.apply`); the other keys apply at the next start, and a change of one is logged by
//     name (`WindowsSettings.restartKeys`, QA q1608 n4).
//   - Written once, at first launch (`createIfMissing`, synchronously, #2608 n5: atomically): a document with every
//     key at its Windows value, so "Open settings file" opens something to edit. Nothing else writes it, so nothing
//     is pending at WM_ENDSESSION (QA q1578: start at login is the registry, written at the click).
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
    /// #2614: `allowBetaUpdatesKey`; true reads the beta feed (betas and stables), false the stable feed. Its default
    /// is the running build's channel (`init(allowBetaUpdates:)`), not a constant.
    public var allowBetaUpdates: Bool

    /// The defaults, with `allowBetaUpdates` the running build's (`UpdaterConfig.betaDefault`).
    public init(allowBetaUpdates: Bool = false) {
        self.allowBetaUpdates = allowBetaUpdates
    }

    /// #2614: the Mac's key string (app/Sources/ProsperApp/Preferences.swift `allowBetaUpdates`, app-only there).
    public static let allowBetaUpdatesKey = "allowBetaUpdates"

    /// The combos written into a new settings.json: Windows' defaults spelled the Mac's way (option = Alt), so they
    /// map back to Alt+Space and Alt+Shift+V.
    public static let launcherHotKeyDefault = SettingsKeys.HotKey(
        keyCode: 0x31, carbonModifiers: SettingsKeys.CarbonModifier.option, display: "Alt+Space")
    public static let clipboardHotKeyDefault = SettingsKeys.HotKey(
        keyCode: 0x09, carbonModifiers: SettingsKeys.CarbonModifier.option | SettingsKeys.CarbonModifier.shift,
        display: "Alt+Shift+V")

    /// Decodes a settings.json object. Absent keys keep their defaults; a present key of the wrong type, or a number
    /// that is not a whole number, keeps its default and adds a line to `problems`. #2609 (QA q1609 n1): the clipboard
    /// history cap is the exception: absent or invalid, it is `capFallback` (the last valid cap read in this run; the
    /// default before any), never the default over a cap the user set, which would trim the history.
    /// #2614: `allowBetaDefault` is the running build's default for an absent or invalid `allowBetaUpdatesKey`.
    public static func decode(_ object: [String: Any], capFallback: Int = SettingsKeys.Defaults.clipboardHistoryMaxItems,
                              allowBetaDefault: Bool = false)
        -> (settings: WindowsSettings, problems: [String]) {
        var settings = WindowsSettings(allowBetaUpdates: allowBetaDefault)
        settings.clipboardHistoryMaxItems = capFallback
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
        bool(allowBetaUpdatesKey) { settings.allowBetaUpdates = $0 }

        if object[SettingsKeys.clipboardHistoryMaxItems] != nil {
            if let cap = validCap(in: object) {
                settings.clipboardHistoryMaxItems = cap
            } else {
                problems.append("settings.json: \(SettingsKeys.clipboardHistoryMaxItems) is not a whole number; "
                                + "keeping the history cap at \(capFallback)")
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

    /// The history cap `object` holds, clamped like the Mac's read; nil when the key is absent or not a whole number
    /// in Int's range (a JSON number is a Double: 1e300 or 2.5 would trap or truncate in Int(_:)).
    static func validCap(in object: [String: Any]) -> Int? {
        guard let value = object[SettingsKeys.clipboardHistoryMaxItems], let count = SettingsJSON.integer(value)
        else { return nil }
        return clampedCap(count)
    }

    /// `count` inside `SettingsKeys.Defaults.clipboardHistoryMaxRange` (10...5000).
    static func clampedCap(_ count: Int) -> Int {
        let range = SettingsKeys.Defaults.clipboardHistoryMaxRange
        return min(max(count, range.lowerBound), range.upperBound)
    }

    /// The document a new settings.json holds: every key at its Windows value (#2614: `allowBetaUpdates` the running
    /// build's).
    public static func defaultDocument(allowBetaUpdates: Bool = false) -> [String: Any] {
        let defaults = WindowsSettings(allowBetaUpdates: allowBetaUpdates)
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
            allowBetaUpdatesKey: defaults.allowBetaUpdates,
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

    /// #2608 (QA q1608 n1): the launcher's emoji preferences from the file (the launcher's model reads them on every
    /// query; `WindowsLiveSettings.apply` sets them again after a change).
    public var launcherPreferences: WindowsLauncherPreferences {
        WindowsLauncherPreferences(emojiSuggestionsEnabled: emojiSuggestionsEnabled, emojiGender: emojiGender,
                                   emojiSkinTone: emojiSkinTone)
    }

    /// #2608 (QA q1608 n4): the keys whose change between `old` and `new` applies only at the next start (the
    /// clipboard listener and the snippet hook are started from them; #2614: WinSparkle takes its feed before init), in
    /// settings.json's spelling. The hotkeys, the history cap and the emoji keys apply live and are never listed.
    public static func restartKeys(from old: WindowsSettings, to new: WindowsSettings) -> [String] {
        var keys: [String] = []
        if old.clipboardHistoryEnabled != new.clipboardHistoryEnabled { keys.append(SettingsKeys.clipboardHistoryEnabled) }
        if old.snippetsEnabled != new.snippetsEnabled { keys.append(SettingsKeys.snippetsEnabled) }
        if old.snippetsAutoExpand != new.snippetsAutoExpand { keys.append(SettingsKeys.snippetsAutoExpand) }
        if old.snippetsExpandOnWordBoundary != new.snippetsExpandOnWordBoundary {
            keys.append(SettingsKeys.snippetsExpandOnWordBoundary)
        }
        if old.snippetsRestoreClipboard != new.snippetsRestoreClipboard { keys.append(SettingsKeys.snippetsRestoreClipboard) }
        if old.snippetsIgnoredExes != new.snippetsIgnoredExes { keys.append(SettingsKeys.snippetsIgnoredBundleIds) }
        if old.allowBetaUpdates != new.allowBetaUpdates { keys.append(allowBetaUpdatesKey) }
        return keys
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
    /// #2614: `allowBetaUpdates` when the file does not say (absent, invalid, no file): the running build's channel.
    public let allowBetaDefault: Bool
    public private(set) var settings: WindowsSettings
    /// Where problems are told (main.swift: stderr).
    public var report: (String) -> Void = { _ in }
    /// What one read of the file found.
    private enum Read: Equatable {
        case missing
        /// #2608 (QA q1608 n3): the file is there but reading it failed (held without share-read, a folder).
        case unreadable
        case bytes(Data)
    }

    /// The last read; nil before the first.
    private var lastRead: Read?
    /// #2610 (QA q1610 n1): a read in this run held a valid history cap (the file's cap is then the user's; before
    /// one, the cap is a fallback that `keepStoredHistory` may raise to the stored history's size).
    public private(set) var capWasRead = false

    /// `allowBetaDefault`: `UpdaterConfig.betaDefault(versionFile:)` in the shell (true on a pre-release build).
    public init(url: URL, allowBetaDefault: Bool = false) {
        self.url = url
        self.allowBetaDefault = allowBetaDefault
        settings = WindowsSettings(allowBetaUpdates: allowBetaDefault)
    }

    /// Reads the file when what a read finds differs from the last one (always on the first call). True when
    /// `settings` changed. Missing: the defaults, the cap kept (#2609). #2608 (QA q1608 n3): there but unreadable, or not a JSON object:
    /// the settings read before stay, reported. Each problem is reported once per distinct content.
    @discardableResult
    public func reloadIfChanged() -> Bool {
        let read: Read
        if let bytes = try? Data(contentsOf: url) {
            read = .bytes(bytes)
        } else {
            // Asked after the failed read: a file deleted in between reads as missing, never as unreadable.
            read = FileManager.default.fileExists(atPath: url.path) ? .unreadable : .missing
        }
        if read == lastRead { return false }
        lastRead = read
        let before = settings
        let bytes: Data
        switch read {
        case .missing:
            // #2609 (QA q1609 n1): the defaults, but the cap stays the last valid one (a poll inside a save's
            // delete+rename gap, or a deleted file, must not trim the history to the default).
            var fresh = WindowsSettings(allowBetaUpdates: allowBetaDefault)
            fresh.clipboardHistoryMaxItems = before.clipboardHistoryMaxItems
            settings = fresh
            return settings != before
        case .unreadable:
            report("settings.json: the file could not be read; keeping the settings read before it")
            return false
        case .bytes(let data):
            bytes = data
        }
        guard let object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            report("settings.json: not a JSON object; keeping the settings read before it")
            return false
        }
        // #2609: `settings`' cap only ever changes to a valid cap read from the file, so it is the last valid one.
        // #2610: or, before any, the stored history's size (`keepStoredHistory`), so a bad cap keeps that too.
        let decoded = WindowsSettings.decode(object, capFallback: before.clipboardHistoryMaxItems,
                                             allowBetaDefault: allowBetaDefault)
        for problem in decoded.problems { report(problem) }
        if WindowsSettings.validCap(in: object) != nil { capWasRead = true }
        settings = decoded.settings
        return settings != before
    }

    /// #2610 (QA q1610 n1): the clipboard store's history at start, `unpinnedRows` rows, is never trimmed by a
    /// fallback cap. Before any valid cap was read in this run (the key quoted, absent or out of Int's range, the file
    /// missing or unreadable), the cap becomes the stored size clamped to 10...5000 when that is above the current
    /// (default) cap, and that is reported. A valid cap read before is the user's and stays, a lower one included.
    /// True when it raised the cap. `ClipboardListener.makeStore` calls it after the store loaded and again from a deferred load (#2612).
    @discardableResult
    public func keepStoredHistory(unpinnedRows: Int) -> Bool {
        guard !capWasRead else { return false }
        let kept = WindowsSettings.clampedCap(unpinnedRows)
        guard kept > settings.clipboardHistoryMaxItems else { return false }
        settings.clipboardHistoryMaxItems = kept
        report("settings.json: no valid \(SettingsKeys.clipboardHistoryMaxItems) read yet; keeping the \(kept) stored "
               + "clipboard rows as the history cap until one is")
        return true
    }

    /// First launch: writes `WindowsSettings.defaultDocument()` when no file is there (an existing file, valid or
    /// not, is never replaced). True when it wrote; a failed write is reported. #2608 (QA q1608 n5): written atomically
    /// (a temporary file renamed over the name), so the 2 s poll never reads a half-written default document.
    /// #2614: `allowBetaUpdates` is written at the running build's value (`allowBetaDefault`).
    @discardableResult
    public func createIfMissing() -> Bool {
        guard !FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try write(WindowsSettings.defaultDocument(allowBetaUpdates: allowBetaDefault))
            return true
        } catch {
            report("settings.json: writing the default file failed: \(error)")
            return false
        }
    }

    /// #2614 (QA q1615 n1): once at launch, after `createIfMissing`. A pre-release build (`allowBetaDefault`) adds
    /// `"allowBetaUpdates": true` to an existing file without the key, every other key and value kept (the document is
    /// rewritten pretty-printed with sorted keys, atomically as `createIfMissing` writes), so the first stable a beta
    /// tester takes reads true and keeps the beta feed. Never writes on a stable build, over a present key (any value,
    /// a quoted or invalid one too: it reads as the decode rules say), or a file that is missing, unreadable or not a
    /// JSON object (#2608: those keep their own handling). True when it wrote; a failed write is reported.
    @discardableResult
    public func keepBetaChannel() -> Bool {
        guard allowBetaDefault else { return false }
        guard let bytes = try? Data(contentsOf: url),
              var object = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              object[WindowsSettings.allowBetaUpdatesKey] == nil else { return false }
        object[WindowsSettings.allowBetaUpdatesKey] = true
        do {
            try write(object)
            report("settings.json: \(WindowsSettings.allowBetaUpdatesKey) added as true (a pre-release build), so a later "
                   + "stable build stays on the beta feed")
            return true
        } catch {
            report("settings.json: adding \(WindowsSettings.allowBetaUpdatesKey) failed: \(error)")
            return false
        }
    }

    /// `object` as settings.json, pretty-printed with sorted keys. #2608 (QA q1608 n5): atomically (a temporary file
    /// renamed over the name), so the 2 s poll never reads a half-written document.
    private func write(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}

extension WindowsSettingsFile {
    /// #2608 (QA q1608 n1): the clipboard store's cap, read from the file's current settings each time the store asks
    /// (it asks on every insert and in `applyMaxItemsChange`), so the cap from settings.json bounds the store.
    /// #2609: with this file object gone, the last cap it gave, never the default.
    public func maxItemsSource() -> () -> Int {
        var last = settings.clipboardHistoryMaxItems
        return { [weak self] in
            if let self { last = self.settings.clipboardHistoryMaxItems }
            return last
        }
    }
}

/// #2608: what a settings.json change applies while Prosper runs (the hotkeys are `bindHotKeys`' in main.swift).
@MainActor
public enum WindowsLiveSettings {
    /// Applies `new` (read after `old`) to the running services, on the main actor (the shell calls it from the loop
    /// thread's settings timer): the clipboard history cap trims `store` now (the oldest unpinned rows past a lowered
    /// cap go, with their blobs; pinned rows stay; the store's cap closure is `WindowsSettingsFile.maxItemsSource`, so
    /// it already reads `new`), and the launcher's emoji preferences are set.
    /// Returns the log line naming the changed keys that apply only at the next start, nil when there are none.
    public static func apply(from old: WindowsSettings, to new: WindowsSettings, store: ClipboardStore?,
                             launcher: LauncherModel?) -> String? {
        // Unconditional: a cap that did not drop evicts nothing (the store applies it on every insert already). #2609:
        // the cap only drops on a valid lower cap in the file; an absent, invalid or missing one keeps the last.
        store?.applyMaxItemsChange()
        launcher?.preferences = new.launcherPreferences
        let restart = WindowsSettings.restartKeys(from: old, to: new)
        guard !restart.isEmpty else { return nil }
        return "settings.json: \(restart.joined(separator: ", ")) apply at the next start of Prosper"
    }
}
