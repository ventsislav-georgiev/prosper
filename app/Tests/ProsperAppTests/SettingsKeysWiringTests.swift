import Carbon
import XCTest
@testable import ProsperApp
import ProsperCore

/// #2578 (Windows C5): the Mac reads the v1 settings' keys and defaults from ProsperCore's `SettingsKeys`. Each row
/// writes under the literal key the Mac has always used and reads it back through `Preferences` / `ShortcutStore`,
/// and with nothing stored gets the default. Every read and write goes to `Preferences.defaults`, the in-memory
/// `XCTestDefaults` scratch store under XCTest (asserted first); each key is put back as it was.
@MainActor
final class SettingsKeysWiringTests: XCTestCase {

    /// Sets (or, with nil, removes) `key` for this test only, on the scratch store only.
    private func put(_ value: Any?, _ key: String) {
        XCTAssertTrue(Preferences.defaults is XCTestDefaults, "never the app's or the operator's defaults")
        guard Preferences.defaults is XCTestDefaults else { return }
        let d = Preferences.defaults
        let old = d.object(forKey: key)
        if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
        addTeardownBlock {
            if let old { d.set(old, forKey: key) } else { d.removeObject(forKey: key) }
        }
    }

    func testNothingStoredReadsTheCoreDefaults() throws {
        try XCTSkipUnless(Preferences.defaults is XCTestDefaults)
        for key in ["clipboardHistoryEnabled", "clipboardHistoryMaxItems", "snippetsEnabled", "snippetsAutoExpand",
                    "snippetsExpandOnWordBoundary", "snippetsRestoreClipboard", "snippetsIgnoredBundleIds",
                    "emojiSuggestionsEnabled", "emojiSkinTone", "emojiGender"] {
            put(nil, key)
        }
        XCTAssertEqual(Preferences.clipboardHistoryEnabled, true)
        XCTAssertEqual(Preferences.clipboardHistoryMaxItems, 500)
        XCTAssertEqual(Preferences.clipboardHistoryMaxRange, 10...5000)
        XCTAssertEqual(Preferences.snippetsEnabled, true)
        XCTAssertEqual(Preferences.snippetsAutoExpand, false)
        XCTAssertEqual(Preferences.snippetsExpandOnWordBoundary, false)
        XCTAssertEqual(Preferences.snippetsRestoreClipboard, true)
        XCTAssertEqual(Preferences.snippetsIgnoredBundleIds, SettingsKeys.Defaults.snippetsIgnoredBundleIds)
        XCTAssertEqual(Preferences.defaultSnippetsIgnoredBundleIds, SettingsKeys.Defaults.snippetsIgnoredBundleIds)
        XCTAssertEqual(Preferences.emojiSuggestionsEnabled, true)
        XCTAssertEqual(Preferences.emojiSkinTone, .none)
        XCTAssertEqual(Preferences.emojiGender, .male)
    }

    /// A value stored under the literal key is what `Preferences` reads: the opposite of each default.
    func testStoredValuesAreReadUnderTheMacKeys() throws {
        try XCTSkipUnless(Preferences.defaults is XCTestDefaults)
        put(false, "clipboardHistoryEnabled")
        put(42, "clipboardHistoryMaxItems")
        put(false, "snippetsEnabled")
        put(true, "snippetsAutoExpand")
        put(true, "snippetsExpandOnWordBoundary")
        put(false, "snippetsRestoreClipboard")
        put(["com.example.editor"], "snippetsIgnoredBundleIds")
        put(false, "emojiSuggestionsEnabled")
        put("dark", "emojiSkinTone")
        put("female", "emojiGender")
        XCTAssertEqual(Preferences.clipboardHistoryEnabled, false)
        XCTAssertEqual(Preferences.clipboardHistoryMaxItems, 42)
        XCTAssertEqual(Preferences.snippetsEnabled, false)
        XCTAssertEqual(Preferences.snippetsAutoExpand, true)
        XCTAssertEqual(Preferences.snippetsExpandOnWordBoundary, true)
        XCTAssertEqual(Preferences.snippetsRestoreClipboard, false)
        XCTAssertEqual(Preferences.snippetsIgnoredBundleIds, ["com.example.editor"])
        XCTAssertEqual(Preferences.emojiSuggestionsEnabled, false)
        XCTAssertEqual(Preferences.emojiSkinTone, .dark)
        XCTAssertEqual(Preferences.emojiGender, .female)
    }

    /// A stored false still reads false for the two switches whose default is false (not the default's value).
    func testStoredFalseReadsFalse() throws {
        try XCTSkipUnless(Preferences.defaults is XCTestDefaults)
        put(false, "snippetsAutoExpand")
        put(false, "snippetsExpandOnWordBoundary")
        XCTAssertEqual(Preferences.snippetsAutoExpand, false)
        XCTAssertEqual(Preferences.snippetsExpandOnWordBoundary, false)
    }

    /// The max-items clamp uses the core range on read and on write.
    func testMaxItemsClampsToTheCoreRange() throws {
        try XCTSkipUnless(Preferences.defaults is XCTestDefaults)
        put(nil, "clipboardHistoryMaxItems")
        put(3, "clipboardHistoryMaxItems")
        XCTAssertEqual(Preferences.clipboardHistoryMaxItems, 10)
        Preferences.clipboardHistoryMaxItems = 99_999
        XCTAssertEqual(Preferences.defaults.integer(forKey: "clipboardHistoryMaxItems"), 5000)
    }

    /// The three v1 hotkeys: stored under "shortcut.<action>" as the KeyCombo JSON, defaulting to the core values.
    func testHotKeysUseTheCoreKeysAndDefaults() throws {
        try XCTSkipUnless(Preferences.defaults is XCTestDefaults)
        let cases: [(ShortcutAction, String, SettingsKeys.HotKey)] = [
            (.runner, "shortcut.runner", SettingsKeys.Defaults.launcherHotKey),
            (.runnerSpace, "shortcut.runnerSpace", SettingsKeys.Defaults.launcherAltHotKey),
            (.clipboard, "shortcut.clipboard", SettingsKeys.Defaults.clipboardHotKey),
        ]
        for (action, key, core) in cases {
            put(nil, key)
            let def = action.defaultCombo
            XCTAssertEqual(def, KeyCombo(keyCode: core.keyCode, carbonModifiers: core.carbonModifiers,
                                         display: core.display), action.rawValue)
            XCTAssertEqual(ShortcutStore.combo(for: action), def, "nothing stored: the default")
            let mine = KeyCombo(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(controlKey), display: "⌃K")
            ShortcutStore.setCombo(mine, for: action)
            let data = try XCTUnwrap(Preferences.defaults.data(forKey: key), "written under \(key)")
            XCTAssertEqual(try JSONDecoder().decode(SettingsKeys.HotKey.self, from: data),
                           SettingsKeys.HotKey(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(controlKey),
                                               display: "⌃K"),
                           "the Mac's stored JSON decodes as the core HotKey")
            XCTAssertEqual(ShortcutStore.combo(for: action), mine)
        }
    }

    /// The core's Carbon bits are Carbon's own.
    func testCoreCarbonModifiersMatchCarbon() {
        XCTAssertEqual(SettingsKeys.CarbonModifier.command, UInt32(cmdKey))
        XCTAssertEqual(SettingsKeys.CarbonModifier.shift, UInt32(shiftKey))
        XCTAssertEqual(SettingsKeys.CarbonModifier.option, UInt32(optionKey))
        XCTAssertEqual(SettingsKeys.CarbonModifier.control, UInt32(controlKey))
        XCTAssertEqual(SettingsKeys.Defaults.launcherHotKey.keyCode, UInt32(kVK_Space))
        XCTAssertEqual(SettingsKeys.Defaults.clipboardHotKey.keyCode, UInt32(kVK_ANSI_A))
    }
}
