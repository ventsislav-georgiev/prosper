import Foundation
import ProsperCore
import XCTest
@testable import ProsperWinKit

/// #2579 (W10): settings.json over temp folders; nothing touches the real %LOCALAPPDATA%\Prosper.
@MainActor
final class WindowsSettingsTests: XCTestCase {
    nonisolated(unsafe) private var bound: TestBound?
    nonisolated override func setUp() {
        super.setUp()
        bound = TestBound.arm(name)
    }
    nonisolated override func tearDown() {
        bound?.cancel()
        bound = nil
        super.tearDown()
    }

    func testThisClassRunsUnderTheBound() {
        assertRunsUnderTheBound { bound }
    }

    private func file(_ json: String?, _ label: String = #function) throws -> (WindowsSettingsFile, [String]) {
        let url = try tempFolder(label).appendingPathComponent("settings.json")
        if let json { try Data(json.utf8).write(to: url) }
        return (WindowsSettingsFile(url: url), [])
    }

    private func reload(_ file: WindowsSettingsFile) -> (changed: Bool, reports: [String]) {
        var reports: [String] = []
        file.report = { reports.append($0) }
        let changed = file.reloadIfChanged()
        return (changed, reports)
    }

    func testMissingFileReadsAsTheDefaults() throws {
        let (settings, _) = try file(nil)
        let result = reload(settings)
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.reports, [])
        XCTAssertEqual(settings.settings, WindowsSettings())
        XCTAssertEqual(settings.settings.clipboardHistoryMaxItems, 500)
        XCTAssertTrue(settings.settings.launcherHotKey == nil)
    }

    /// Every key by the Mac's name, each read into its field.
    func testEveryKeyIsReadByItsMacName() throws {
        let (settings, _) = try file("""
        {"clipboardHistoryEnabled": false, "clipboardHistoryMaxItems": 42, "snippetsEnabled": false,
         "snippetsAutoExpand": true, "snippetsExpandOnWordBoundary": true, "snippetsRestoreClipboard": false,
         "snippetsIgnoredBundleIds": ["keepass.exe"], "emojiSuggestionsEnabled": false, "emojiSkinTone": "\(EmojiSkinTone.allCases.last!.rawValue)",
         "emojiGender": "\(EmojiGender.female.rawValue)",
         "shortcut.runner": {"keyCode": 49, "carbonModifiers": 4096, "display": "x"},
         "shortcut.clipboard": {"keyCode": 9, "carbonModifiers": 2560},
         "somethingElse": 1}
        """)
        let result = reload(settings)
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.reports, [])
        let s = settings.settings
        XCTAssertFalse(s.clipboardHistoryEnabled)
        XCTAssertEqual(s.clipboardHistoryMaxItems, 42)
        XCTAssertFalse(s.snippetsEnabled)
        XCTAssertTrue(s.snippetsAutoExpand)
        XCTAssertTrue(s.snippetsExpandOnWordBoundary)
        XCTAssertFalse(s.snippetsRestoreClipboard)
        XCTAssertEqual(s.snippetsIgnoredExes, ["keepass.exe"])
        XCTAssertFalse(s.emojiSuggestionsEnabled)
        XCTAssertEqual(s.emojiSkinTone, EmojiSkinTone.allCases.last)
        XCTAssertEqual(s.emojiGender, .female)
        XCTAssertEqual(s.launcherHotKey, SettingsKeys.HotKey(keyCode: 49, carbonModifiers: 4096, display: "x"))
        XCTAssertEqual(s.clipboardHotKey, SettingsKeys.HotKey(keyCode: 9, carbonModifiers: 2560, display: ""))
        let hotKeys = s.resolvedHotKeys
        XCTAssertEqual(hotKeys.launcher.display, "Ctrl+Space")
        XCTAssertEqual(hotKeys.clipboardHistory.display, "Alt+Shift+V")
        XCTAssertEqual(hotKeys.problems, [])
    }

    /// A value of the wrong type keeps its default and is reported by key; a number is not a Bool and a Bool is not a
    /// number.
    func testWrongTypesKeepTheDefaultAndAreReported() throws {
        let (settings, _) = try file("""
        {"clipboardHistoryEnabled": 0, "clipboardHistoryMaxItems": true, "snippetsEnabled": "no",
         "snippetsIgnoredBundleIds": ["a.exe", 3], "emojiSkinTone": "purple", "emojiGender": 1,
         "shortcut.runner": {"keyCode": "49", "carbonModifiers": 2048}}
        """)
        let result = reload(settings)
        XCTAssertEqual(settings.settings, WindowsSettings())
        for key in ["clipboardHistoryEnabled", "clipboardHistoryMaxItems", "snippetsEnabled", "snippetsIgnoredBundleIds",
                    "emojiSkinTone", "emojiGender", "shortcut.runner"] {
            XCTAssertEqual(result.reports.filter { $0.hasPrefix("settings.json: \(key) is not") }.count, 1, key)
        }
        XCTAssertEqual(result.reports.count, 7)
    }

    /// The max is clamped like the Mac's; a fraction, a huge number and a negative zero-size are not trusted into Int.
    func testMaxItemsIsAWholeNumberClampedToTheMacRange() throws {
        let cases: [(String, Int, Bool)] = [("3", 10, false), ("99999", 5000, false), ("700", 700, false),
                                            ("2.5", 500, true), ("1e300", 500, true), ("-1e300", 500, true)]
        for (json, expected, reported) in cases {
            let (settings, _) = try file("{\"clipboardHistoryMaxItems\": \(json)}", "max\(json)")
            let result = reload(settings)
            XCTAssertEqual(settings.settings.clipboardHistoryMaxItems, expected, json)
            XCTAssertEqual(!result.reports.isEmpty, reported, json)
        }
    }

    /// A hotkey's numbers must be whole and within 0...0xFFFF before they become UInt32.
    func testHotKeyNumbersOutOfRangeAreRefused() throws {
        for combo in [#"{"keyCode": -1, "carbonModifiers": 2048}"#, #"{"keyCode": 65536, "carbonModifiers": 2048}"#,
                      #"{"keyCode": 49, "carbonModifiers": 70000}"#, #"{"keyCode": 49}"#, #"{"keyCode": 1.5, "carbonModifiers": 2048}"#,
                      #""Alt+Space""#] {
            let (settings, _) = try file("{\"shortcut.runner\": \(combo)}", "hk\(combo.count)\(combo.hashValue)")
            let result = reload(settings)
            XCTAssertTrue(settings.settings.launcherHotKey == nil, combo)
            XCTAssertEqual(result.reports.count, 1, combo)
        }
    }

    /// An unmappable stored combo falls back to the Windows default and says so (round 1); the Mac's default stored
    /// gives the Windows default silently.
    func testUnmappableHotKeyFallsBackAndIsReported() {
        var settings = WindowsSettings()
        settings.launcherHotKey = SettingsKeys.HotKey(keyCode: 0x3F, carbonModifiers: SettingsKeys.CarbonModifier.option,
                                                      display: "fn")  // kVK_Function: no VK
        settings.clipboardHotKey = SettingsKeys.Defaults.clipboardHotKey
        let resolved = settings.resolvedHotKeys
        XCTAssertEqual(resolved.launcher, .launcherDefault)
        XCTAssertEqual(resolved.clipboardHistory, .clipboardHistoryDefault)
        XCTAssertEqual(resolved.problems.count, 1)
        XCTAssertTrue(resolved.problems.first?.hasPrefix("hotkey Launcher:") == true)
    }

    /// A half-written file keeps what was read before and is reported once per content; the next good save applies.
    func testInvalidJSONKeepsThePreviousSettings() throws {
        let (settings, _) = try file(#"{"clipboardHistoryMaxItems": 42}"#)
        XCTAssertTrue(reload(settings).changed)
        try Data(#"{"clipboardHistoryMaxItems": 4"#.utf8).write(to: settings.url)
        let broken = reload(settings)
        XCTAssertFalse(broken.changed)
        XCTAssertEqual(broken.reports.count, 1)
        XCTAssertEqual(settings.settings.clipboardHistoryMaxItems, 42)
        XCTAssertEqual(reload(settings).reports, [], "the same broken bytes are not read or reported again")
        try Data(#"[1, 2]"#.utf8).write(to: settings.url)
        XCTAssertEqual(reload(settings).reports.count, 1, "an array is not a settings object")
        XCTAssertEqual(settings.settings.clipboardHistoryMaxItems, 42)
        try Data(#"{"clipboardHistoryMaxItems": 43}"#.utf8).write(to: settings.url)
        XCTAssertTrue(reload(settings).changed)
        XCTAssertEqual(settings.settings.clipboardHistoryMaxItems, 43)
    }

    /// Read on change only: the same bytes are not decoded again; a save with new values is; a deleted file is the
    /// defaults.
    func testReloadIfChangedFollowsTheBytes() throws {
        let (settings, _) = try file(#"{"snippetsAutoExpand": true}"#)
        XCTAssertTrue(reload(settings).changed)
        XCTAssertFalse(reload(settings).changed)
        try Data(#"{"snippetsAutoExpand": true }"#.utf8).write(to: settings.url)
        XCTAssertFalse(reload(settings).changed, "new bytes with the same values: read, nothing changed")
        try Data(#"{"snippetsAutoExpand": false}"#.utf8).write(to: settings.url)
        XCTAssertTrue(reload(settings).changed)
        XCTAssertFalse(settings.settings.snippetsAutoExpand)
        try Data(#"{"snippetsAutoExpand": true}"#.utf8).write(to: settings.url)
        XCTAssertTrue(reload(settings).changed)
        try FileManager.default.removeItem(at: settings.url)
        XCTAssertTrue(reload(settings).changed)
        XCTAssertEqual(settings.settings, WindowsSettings())
    }

    /// First launch writes every key at its Windows value: read back, it is the defaults with Windows' own hotkeys,
    /// which resolve to Alt+Space and Alt+Shift+V. An existing file is never replaced.
    func testCreateIfMissingWritesTheWindowsDefaultsOnce() throws {
        let dir = try tempFolder()
        let url = dir.appendingPathComponent("Prosper", isDirectory: true).appendingPathComponent("settings.json")
        let settings = WindowsSettingsFile(url: url)
        XCTAssertTrue(settings.createIfMissing())
        let result = reload(settings)
        XCTAssertEqual(result.reports, [])
        var expected = WindowsSettings()
        expected.launcherHotKey = WindowsSettings.launcherHotKeyDefault
        expected.clipboardHotKey = WindowsSettings.clipboardHotKeyDefault
        XCTAssertEqual(settings.settings, expected)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(object?.count, 12)
        XCTAssertTrue(object?["allowBetaUpdates"].flatMap(SettingsJSON.bool) == false, "a release build's channel")
        let resolved = settings.settings.resolvedHotKeys
        XCTAssertEqual(resolved.launcher, .launcherDefault)
        XCTAssertEqual(resolved.clipboardHistory, .clipboardHistoryDefault)
        XCTAssertEqual(resolved.problems, [])

        try Data(#"{"clipboardHistoryMaxItems": 42"#.utf8).write(to: url)
        XCTAssertFalse(settings.createIfMissing(), "a broken file is the user's: not replaced")
        XCTAssertEqual(try Data(contentsOf: url), Data(#"{"clipboardHistoryMaxItems": 42"#.utf8))
    }

    // MARK: - #2614 (QA q1615 n1): "allowBetaUpdates", the updater's feed

    private func betaFile(_ json: String?, beta: Bool, _ label: String = #function) throws -> WindowsSettingsFile {
        let url = try tempFolder(label).appendingPathComponent("settings.json")
        if let json { try Data(json.utf8).write(to: url) }
        return WindowsSettingsFile(url: url, allowBetaDefault: beta)
    }

    /// The key is the Mac's string; absent (no file, or a file without it) it is the running build's channel, passed
    /// in: true on a pre-release, false on a release.
    func testAllowBetaUpdatesDefaultsToTheBuildsChannel() throws {
        XCTAssertEqual(WindowsSettings.allowBetaUpdatesKey, "allowBetaUpdates")
        XCTAssertFalse(WindowsSettings().allowBetaUpdates)
        XCTAssertTrue(WindowsSettings(allowBetaUpdates: true).allowBetaUpdates)
        for beta in [true, false] {
            XCTAssertEqual(WindowsSettings.decode([:], allowBetaDefault: beta).settings.allowBetaUpdates, beta)
            let missing = try betaFile(nil, beta: beta, "missing\(beta)")
            XCTAssertEqual(missing.allowBetaDefault, beta)
            XCTAssertEqual(missing.settings.allowBetaUpdates, beta, "before the first read")
            XCTAssertEqual(reload(missing).reports, [])
            XCTAssertEqual(missing.settings.allowBetaUpdates, beta, "no file")
            let absent = try betaFile(#"{"snippetsEnabled": false}"#, beta: beta, "absent\(beta)")
            XCTAssertEqual(reload(absent).reports, [])
            XCTAssertEqual(absent.settings.allowBetaUpdates, beta, "a file without the key")
            XCTAssertFalse(absent.settings.snippetsEnabled)
            // A file deleted after a read is the defaults again: the build's channel.
            let deleted = try betaFile(#"{"allowBetaUpdates": \#(!beta)}"#, beta: beta, "deleted\(beta)")
            XCTAssertEqual(reload(deleted).reports, [])
            XCTAssertEqual(deleted.settings.allowBetaUpdates, !beta)
            try FileManager.default.removeItem(at: deleted.url)
            XCTAssertTrue(reload(deleted).changed)
            XCTAssertEqual(deleted.settings.allowBetaUpdates, beta, "a deleted file")
        }
    }

    /// true and false are read on either build; a value of the wrong type (a quoted "true", the number 1, null, a list)
    /// is the build's default, reported by key like the other keys.
    func testAllowBetaUpdatesReadsABoolAndAWrongTypeAsTheDefault() throws {
        for beta in [true, false] {
            for (json, expected) in [("true", true), ("false", false)] {
                let file = try betaFile(#"{"allowBetaUpdates": \#(json)}"#, beta: beta, "bool\(beta)\(json)")
                let result = reload(file)
                XCTAssertEqual(result.reports, [], json)
                XCTAssertEqual(file.settings.allowBetaUpdates, expected, "\(json) on beta \(beta)")
            }
            for json in [#""true""#, #""false""#, "1", "0", "null", "[true]"] {
                let file = try betaFile(#"{"allowBetaUpdates": \#(json)}"#, beta: beta, "wrong\(beta)\(json.count)\(json.hashValue)")
                let result = reload(file)
                XCTAssertEqual(result.reports, ["settings.json: allowBetaUpdates is not true or false; using the default"], json)
                XCTAssertEqual(file.settings.allowBetaUpdates, beta, "\(json) on beta \(beta)")
            }
        }
    }

    /// First launch writes the running build's channel; a later stable on that file (a beta tester's) keeps true.
    func testCreateIfMissingWritesTheBuildsChannel() throws {
        for beta in [true, false] {
            let file = try betaFile(nil, beta: beta, "create\(beta)")
            XCTAssertTrue(file.createIfMissing())
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any]
            XCTAssertTrue(object?["allowBetaUpdates"].flatMap(SettingsJSON.bool) == beta, "written \(beta)")
            XCTAssertEqual(object?.count, 12)
            XCTAssertEqual(reload(file).reports, [])
            XCTAssertEqual(file.settings.allowBetaUpdates, beta)
            // The next build of the other channel reads what the file says, not its own default.
            let next = WindowsSettingsFile(url: file.url, allowBetaDefault: !beta)
            XCTAssertFalse(next.createIfMissing())
            XCTAssertEqual(reload(next).reports, [])
            XCTAssertEqual(next.settings.allowBetaUpdates, beta, "a \(beta ? "stable" : "beta") after the first launch")
        }
    }

    /// The brief's (a): a beta tester's existing settings.json without the key, on a pre-release: the key becomes
    /// true, every other key and value survives, and the first stable then reads true.
    func testAPrereleaseAddsTheKeyToAnExistingFile() throws {
        let json = #"{"clipboardHistoryMaxItems": 42, "snippetsEnabled": false, "emojiGender": "female", "#
            + #""shortcut.runner": {"keyCode": 49, "carbonModifiers": 4096, "display": "x"}, "somethingElse": [1, "a"]}"#
        let file = try betaFile(json, beta: true)
        var reports: [String] = []
        file.report = { reports.append($0) }
        XCTAssertTrue(file.keepBetaChannel())
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.first?.hasPrefix("settings.json: allowBetaUpdates added as true") == true, "\(reports)")
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any]
        XCTAssertEqual(written?.count, 6)
        XCTAssertTrue(written?["allowBetaUpdates"].flatMap(SettingsJSON.bool) == true)
        let before = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
        XCTAssertEqual(before.count, 5)
        // Each value compared as its JSON text (sorted keys), the same on Foundation and corelibs.
        func text(_ value: Any?) throws -> Data? {
            guard let value else { return nil }
            return try JSONSerialization.data(withJSONObject: ["v": value], options: [.sortedKeys])
        }
        for (key, value) in before {
            XCTAssertEqual(try text(written?[key]), try text(value), key)
        }
        XCTAssertFalse(file.keepBetaChannel(), "written once: the key is there now")
        XCTAssertEqual(reports.count, 1)

        let stable = WindowsSettingsFile(url: file.url, allowBetaDefault: false)
        XCTAssertEqual(reload(stable).reports, [])
        XCTAssertTrue(stable.settings.allowBetaUpdates, "the first stable left the beta feed")
        XCTAssertEqual(stable.settings.clipboardHistoryMaxItems, 42)
        XCTAssertFalse(stable.settings.snippetsEnabled)
        XCTAssertEqual(stable.settings.emojiGender, .female)
        XCTAssertEqual(stable.settings.launcherHotKey, SettingsKeys.HotKey(keyCode: 49, carbonModifiers: 4096, display: "x"))
    }

    /// The brief's (b): the same file on a stable build is never written (same bytes) and reads false.
    func testAStableNeverWritesTheKey() throws {
        let json = #"{"clipboardHistoryMaxItems": 42, "snippetsEnabled": false}"#
        let file = try betaFile(json, beta: false)
        var reports: [String] = []
        file.report = { reports.append($0) }
        XCTAssertFalse(file.keepBetaChannel())
        XCTAssertEqual(try Data(contentsOf: file.url), Data(json.utf8))
        XCTAssertEqual(reports, [])
        XCTAssertEqual(reload(file).reports, [])
        XCTAssertFalse(file.settings.allowBetaUpdates)
    }

    /// The brief's (c): a present key is never overwritten on a pre-release, whatever it holds: false stays false, a
    /// quoted or invalid value stays in the file and reads as the default, reported (the decode rules). A file that is
    /// not a JSON object, an unreadable one (a folder at its name) or none is never written either (#2608).
    func testAPrereleaseNeverOverwritesAPresentKeyOrABadFile() throws {
        for (json, expected, reported) in [(#"{"allowBetaUpdates": false}"#, false, false),
                                           (#"{"allowBetaUpdates": "false"}"#, true, true),
                                           (#"{"allowBetaUpdates": 0}"#, true, true),
                                           (#"{"allowBetaUpdates": null}"#, true, true)] {
            let file = try betaFile(json, beta: true, "present\(json.count)\(json.hashValue)")
            XCTAssertFalse(file.keepBetaChannel(), json)
            XCTAssertEqual(try Data(contentsOf: file.url), Data(json.utf8), json)
            let result = reload(file)
            XCTAssertEqual(result.reports.count, reported ? 1 : 0, json)
            XCTAssertEqual(file.settings.allowBetaUpdates, expected, json)
        }
        for json in [#"{"clipboardHistoryMaxItems": 4"#, "[1, 2]", ""] {
            let file = try betaFile(json, beta: true, "bad\(json.count)")
            XCTAssertFalse(file.keepBetaChannel(), json)
            XCTAssertEqual(try Data(contentsOf: file.url), Data(json.utf8), json)
        }
        let folder = try betaFile(nil, beta: true, "folder")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: false)
        XCTAssertFalse(folder.keepBetaChannel())
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        let none = try betaFile(nil, beta: true, "none")
        XCTAssertFalse(none.keepBetaChannel())
        XCTAssertFalse(FileManager.default.fileExists(atPath: none.url.path), "keepBetaChannel created the file")
    }

    /// The snippet expander's preferences from the file: expansion needs both switches; the ignore list is Windows'
    /// own unless the file has one.
    @MainActor
    func testSnippetPreferencesFollowTheSettings() {
        var settings = WindowsSettings()
        XCTAssertEqual(settings.snippetPreferences.autoExpandActive,
                       SettingsKeys.Defaults.snippetsEnabled && SettingsKeys.Defaults.snippetsAutoExpand)
        XCTAssertEqual(settings.snippetPreferences.ignoredExes, SecureFocus.defaultIgnoredExes)
        settings.snippetsAutoExpand = true
        XCTAssertTrue(settings.snippetPreferences.autoExpandActive)
        settings.snippetsEnabled = false
        XCTAssertFalse(settings.snippetPreferences.autoExpandActive)
        settings.snippetsExpandOnWordBoundary = true
        settings.snippetsIgnoredExes = ["x.exe"]
        XCTAssertTrue(settings.snippetPreferences.expandOnWordBoundary)
        XCTAssertEqual(settings.snippetPreferences.ignoredExes, ["x.exe"])
    }
}

/// #2579: settings.json changes rebind only what changed; a refused combo shows in the tray title (QA q1583 n3).
@MainActor
final class HotKeySettingsTests: XCTestCase {
    nonisolated(unsafe) private var bound: TestBound?
    nonisolated override func setUp() {
        super.setUp()
        bound = TestBound.arm(name)
    }
    nonisolated override func tearDown() {
        bound?.cancel()
        bound = nil
        super.tearDown()
    }

    func testThisClassRunsUnderTheBound() {
        assertRunsUnderTheBound { bound }
    }

    func testBindIfChangedLeavesAnUnchangedComboRegistered() {
        let system = HotKeyRegistryTests.FakeSystem()
        let registry = HotKeyRegistry(system: system)
        XCTAssertTrue(registry.bindIfChanged(id: 1, hotKey: .launcherDefault, label: "Launcher") {})
        XCTAssertTrue(registry.bindIfChanged(id: 1, hotKey: .launcherDefault, label: "Launcher") {})
        XCTAssertEqual(system.calls, ["register 1 mods=0x4001 vk=0x20"])
        let ctrlSpace = WindowsHotKey(modifiers: WindowsHotKey.Modifier.control, virtualKey: 0x20)
        XCTAssertTrue(registry.bindIfChanged(id: 1, hotKey: ctrlSpace, label: "Launcher") {})
        XCTAssertEqual(system.calls, ["register 1 mods=0x4001 vk=0x20", "unregister 1", "register 1 mods=0x4002 vk=0x20"])
    }

    /// A combo refused before is tried again on the next reload (the other app may have quit).
    func testBindIfChangedRetriesARefusedCombo() {
        let system = HotKeyRegistryTests.FakeSystem()
        let registry = HotKeyRegistry(system: system)
        system.registerError = HotKeyRegistry.errorAlreadyRegistered
        XCTAssertFalse(registry.bindIfChanged(id: 1, hotKey: .launcherDefault, label: "Launcher") {})
        system.registerError = nil
        XCTAssertTrue(registry.bindIfChanged(id: 1, hotKey: .launcherDefault, label: "Launcher") {})
        XCTAssertEqual(system.calls.filter { $0.hasPrefix("register") }.count, 2)
    }

    /// The tray item's title: the combo while bound; "taken by another app" after 1409 (PowerToys Run on Alt+Space);
    /// the error after another refusal; cleared by a later bind.
    func testMenuTitleShowsTheHotKeyState() {
        let system = HotKeyRegistryTests.FakeSystem()
        let registry = HotKeyRegistry(system: system)
        XCTAssertEqual(registry.menuTitle(id: 1, title: "Launcher"), "Launcher")
        system.registerError = HotKeyRegistry.errorAlreadyRegistered
        registry.bind(id: 1, hotKey: .launcherDefault, label: "Launcher") {}
        XCTAssertEqual(registry.menuTitle(id: 1, title: "Launcher"), "Launcher (Alt+Space is taken by another app)")
        system.registerError = 5
        registry.bind(id: 1, hotKey: .launcherDefault, label: "Launcher") {}
        XCTAssertEqual(registry.menuTitle(id: 1, title: "Launcher"), "Launcher (Alt+Space unavailable, error 5)")
        system.registerError = nil
        registry.bind(id: 1, hotKey: .launcherDefault, label: "Launcher") {}
        XCTAssertEqual(registry.menuTitle(id: 1, title: "Launcher"), "Launcher\tAlt+Space")
        registry.unbind(id: 1)
        XCTAssertEqual(registry.menuTitle(id: 1, title: "Launcher"), "Launcher")
        system.registerError = HotKeyRegistry.errorAlreadyRegistered
        registry.bind(id: 1, hotKey: .launcherDefault, label: "Launcher") {}
        registry.unbind(id: 1)
        XCTAssertEqual(registry.menuTitle(id: 1, title: "Launcher"), "Launcher", "unbind clears a refusal")
    }
}

/// #2579: start at login over a fake Run key; the one real-registry row is Windows-only, under a test value name.
final class LoginItemTests: XCTestCase {
    final class FakeRunKey: RunKey {
        var values: [String: String] = [:]
        var readError: UInt32?
        var writeError: UInt32?
        var deleteError: UInt32?
        var calls: [String] = []

        func read(name: String) -> RunKeyRead {
            if let readError { return .failed(readError) }
            return values[name].map { .value($0) } ?? .missing
        }

        func write(name: String, value: String) -> UInt32? {
            calls.append("write \(name)")
            if let writeError { return writeError }
            values[name] = value
            return nil
        }

        func delete(name: String) -> UInt32? {
            calls.append("delete \(name)")
            if let deleteError { return deleteError }
            values[name] = nil
            return nil
        }
    }

    let exe = #"C:\Users\example\AppData\Local\Programs\Prosper\Prosper.exe"#
    private var bound: TestBound?

    override func setUp() {
        super.setUp()
        bound = TestBound.arm(name)
    }

    override func tearDown() {
        bound?.cancel()
        bound = nil
        super.tearDown()
    }

    func testThisClassRunsUnderTheBound() {
        assertRunsUnderTheBound { bound }
    }

    func testTheRunValueIsTheQuotedExeWithBackground() {
        XCTAssertEqual(LoginItem.command(exePath: exe), "\"\(exe)\" --background")
        XCTAssertEqual(LoginItem.valueName, "Prosper")
    }

    func testToggleWritesThenDeletesTheValue() {
        let key = FakeRunKey()
        let item = LoginItem(key: key, exePath: exe)
        XCTAssertEqual(item.state, .off)
        XCTAssertFalse(item.isEnabled)
        XCTAssertTrue(item.toggle())
        XCTAssertEqual(key.values, ["Prosper": "\"\(exe)\" --background"])
        XCTAssertEqual(item.state, .on)
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(item.toggle())
        XCTAssertEqual(key.values, [:])
        XCTAssertEqual(key.calls, ["write Prosper", "delete Prosper"])
    }

    /// A value that starts another Prosper (another install folder) shows checked; the click turns it off.
    func testAnotherCommandReadsAsOnAndTheClickDeletesIt() {
        let key = FakeRunKey()
        key.values["Prosper"] = #""D:\old\Prosper.exe" --background"#
        let item = LoginItem(key: key, exePath: exe)
        XCTAssertEqual(item.state, .otherCommand(#""D:\old\Prosper.exe" --background"#))
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(item.toggle())
        XCTAssertEqual(key.calls, ["delete Prosper"])
        XCTAssertTrue(item.toggle())
        XCTAssertEqual(item.state, .on)
    }

    /// A refused write or delete is reported and returns false; an unreadable key reads unchecked.
    func testFailuresAreReported() {
        let key = FakeRunKey()
        let item = LoginItem(key: key, exePath: exe)
        var reports: [String] = []
        item.report = { reports.append($0) }
        key.writeError = 5
        XCTAssertFalse(item.setEnabled(true))
        key.deleteError = 5
        XCTAssertFalse(item.setEnabled(false))
        XCTAssertEqual(reports, ["start at login: writing the Run value failed, error 5",
                                 "start at login: deleting the Run value failed, error 5"])
        key.readError = 5
        XCTAssertEqual(item.state, .unknown(5))
        XCTAssertFalse(item.isEnabled)
    }

    #if os(Windows)
    /// The real HKCU Run key under a test value name only (design section 6 row W10): written, read back, deleted, read
    /// missing; deleting it again is a success.
    func testWin32RunKeyRoundTripsUnderATestName() {
        let name = "ProsperTest-\(Foundation.UUID().uuidString.prefix(8))"
        let key = Win32RunKey()
        addTeardownBlock { _ = key.delete(name: name) }
        let item = LoginItem(key: key, name: name, exePath: exe)
        XCTAssertEqual(item.state, .off)
        XCTAssertTrue(item.setEnabled(true))
        XCTAssertEqual(key.read(name: name), .value("\"\(exe)\" --background"))
        XCTAssertEqual(item.state, .on)
        XCTAssertTrue(item.setEnabled(false))
        XCTAssertEqual(key.read(name: name), .missing)
        XCTAssertTrue(key.delete(name: name) == nil)
        XCTAssertTrue(Win32RunKey.exePath()?.lowercased().hasSuffix(".exe") == true)
    }
    #endif
}

/// #2579 (QA q1583 n1): the currency rate cache is a file in the data folder, not UserDefaults.standard.
final class CurrencyCacheTests: XCTestCase {
    private var bound: TestBound?

    override func setUp() {
        super.setUp()
        bound = TestBound.arm(name)
    }

    override func tearDown() {
        bound?.cancel()
        bound = nil
        super.tearDown()
    }

    func testThisClassRunsUnderTheBound() {
        assertRunsUnderTheBound { bound }
    }

    /// The calls CurrencyService makes (string, dictionary, set of a String, a [String: Double] and a Date) round-trip
    /// through the file into a second instance; a set of nil removes the key from the file. No UserDefaults is read
    /// or written here (#2579 r1: no corelibs defaults code in these rows).
    func testTheServicesValuesRoundTripThroughTheFile() throws {
        let folder = DataFolder(parent: try tempFolder())
        let url = folder.currencyCacheFile
        XCTAssertEqual(url.lastPathComponent, "currency-rates.json")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "Prosper")
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let store: any CurrencyRateStore = CurrencyRateFile(file: url)
        store.set("2026-12-15", forKey: "fxRatesDay")
        store.set(["EUR": 0.5, "BGN": 1.9], forKey: "fxRates")
        store.set(when, forKey: "fxRatesFetchedAt")
        XCTAssertEqual(store.string(forKey: "fxRatesDay"), "2026-12-15")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        let reread = CurrencyRateFile(file: url)
        XCTAssertEqual(reread.string(forKey: "fxRatesDay"), "2026-12-15")
        XCTAssertEqual(reread.dictionary(forKey: "fxRates") as? [String: Double], ["EUR": 0.5, "BGN": 1.9])
        XCTAssertEqual(reread.object(forKey: "fxRatesFetchedAt") as? Date, when)
        XCTAssertTrue(reread.string(forKey: "fxRates") == nil, "a dictionary is not a string")
        XCTAssertTrue(reread.dictionary(forKey: "fxRatesDay") == nil, "a string is not a dictionary")

        reread.set(nil, forKey: "fxRatesDay")
        let third = CurrencyRateFile(file: url)
        XCTAssertTrue(third.string(forKey: "fxRatesDay") == nil)
        XCTAssertEqual(third.object(forKey: "fxRatesFetchedAt") as? Date, when)
        XCTAssertEqual(third.dictionary(forKey: "fxRates") as? [String: Double], ["EUR": 0.5, "BGN": 1.9])
    }

    /// A file that does not decode starts empty and is reported; a type the file does not keep is reported, not saved.
    func testBadFileAndUnkeptTypesAreReported() throws {
        let url = try tempFolder().appendingPathComponent("currency-rates.json")
        try Data("not json".utf8).write(to: url)
        var reports: [String] = []
        let cache = CurrencyRateFile(file: url, report: { reports.append($0) })
        XCTAssertEqual(reports.count, 1)
        cache.set([1, 2], forKey: "list")
        XCTAssertEqual(reports.count, 2)
        XCTAssertTrue(cache.object(forKey: "list") == nil)
        cache.set(1.5, forKey: "number")
        XCTAssertEqual(reports.count, 3, "a number is not a type the service stores")
        XCTAssertTrue(cache.object(forKey: "number") == nil)
        XCTAssertEqual(try Data(contentsOf: url), Data("not json".utf8), "nothing kept was set: the file is untouched")
        cache.set("2026-12-15", forKey: "fxRatesDay")
        XCTAssertEqual(reports.count, 3)
        XCTAssertEqual(CurrencyRateFile(file: url).string(forKey: "fxRatesDay"), "2026-12-15", "a good set replaces it")
    }

    /// A write that fails (the folder's place is taken by a file) is reported; the value is still served from memory.
    func testAFailedWriteIsReported() throws {
        let blocker = try tempFolder().appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        var reports: [String] = []
        let cache = CurrencyRateFile(file: blocker.appendingPathComponent("currency-rates.json"),
                                     report: { reports.append($0) })
        XCTAssertEqual(reports, [], "a missing file is an empty cache, not a problem")
        cache.set("2026-12-15", forKey: "fxRatesDay")
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.first?.hasPrefix("currency cache: writing currency-rates.json failed") == true)
        XCTAssertEqual(cache.string(forKey: "fxRatesDay"), "2026-12-15")
    }

    /// main.swift gives the launcher's CurrencyService the file store, never UserDefaults (Windows-only code, so its
    /// source is checked; the checkout is CRLF on Windows).
    func testTheShellNoLongerUsesStandardDefaultsForTheRateCache() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources").appendingPathComponent("ProsperWin")
            .appendingPathComponent("main.swift")
        let lines = try String(contentsOf: source, encoding: .utf8).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(lines.filter { $0.contains("CurrencyService(") },
                       ["currency = CurrencyService(store: CurrencyRateFile(file: folder.currencyCacheFile, report: report))"])
        XCTAssertEqual(lines.filter { $0.hasPrefix("let") && $0.contains(".standard") }, [])
        XCTAssertEqual(lines.filter { $0.contains("UserDefaults(") }, [])
    }
}

/// #2579: the per-test bound itself, over a recording `expire` and a short bound.
final class TestBoundTests: XCTestCase {
    /// An expired bound hands `expire` one line naming the test and the bound.
    func testAnExpiredBoundNamesTheTest() {
        let lines = ReportBox()
        let fired = DispatchSemaphore(value: 0)
        let bound = TestBound(name: "-[Example testHangs]", seconds: 0.05) {
            lines.append($0)
            fired.signal()
        }
        XCTAssertEqual(fired.wait(timeout: .now() + 10), .success, "the bound never expired")
        XCTAssertEqual(lines.values, ["TEST BOUND: -[Example testHangs] still running after 0.05 s; ending the test process\n"])
        XCTAssertFalse(bound.isCancelled)
    }

    /// A bound cancelled before its time never calls `expire`.
    func testACancelledBoundNeverExpires() {
        let lines = ReportBox()
        let bound = TestBound(name: "-[Example testFinishes]", seconds: 0.05) { lines.append($0) }
        bound.cancel()
        XCTAssertTrue(bound.isCancelled)
        let later = DispatchSemaphore(value: 0)
        XCTAssertEqual(later.wait(timeout: .now() + 0.5), .timedOut)
        XCTAssertEqual(lines.values, [])
    }

    /// The production bound: a minute, under the test's name.
    func testArmGivesTheProductionBound() {
        let bound = TestBound.arm("-[Example testArm]")
        defer { bound.cancel() }
        XCTAssertEqual(bound.name, "-[Example testArm]")
        XCTAssertEqual(bound.seconds, 60)
        XCTAssertFalse(bound.isCancelled)
    }
}

final class ReportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ value: String) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }
    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
