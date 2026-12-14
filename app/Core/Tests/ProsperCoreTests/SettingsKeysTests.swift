import XCTest
@testable import ProsperCore

/// #2578 (Windows C5): the settings catalog both shells read. Every key string and default is written out literally:
/// the Mac has stored under these names since they shipped, so a changed string would lose that setting for every
/// user, and a changed default would change a fresh install. Values only: no defaults store, no file, no UI.
final class SettingsKeysTests: XCTestCase {

    func testKeyStringsAreTheOnesTheMacStores() {
        XCTAssertEqual(SettingsKeys.clipboardHistoryEnabled, "clipboardHistoryEnabled")
        XCTAssertEqual(SettingsKeys.clipboardHistoryMaxItems, "clipboardHistoryMaxItems")
        XCTAssertEqual(SettingsKeys.snippetsEnabled, "snippetsEnabled")
        XCTAssertEqual(SettingsKeys.snippetsAutoExpand, "snippetsAutoExpand")
        XCTAssertEqual(SettingsKeys.snippetsExpandOnWordBoundary, "snippetsExpandOnWordBoundary")
        XCTAssertEqual(SettingsKeys.snippetsRestoreClipboard, "snippetsRestoreClipboard")
        XCTAssertEqual(SettingsKeys.snippetsIgnoredBundleIds, "snippetsIgnoredBundleIds")
        XCTAssertEqual(SettingsKeys.emojiSuggestionsEnabled, "emojiSuggestionsEnabled")
        XCTAssertEqual(SettingsKeys.emojiSkinTone, "emojiSkinTone")
        XCTAssertEqual(SettingsKeys.emojiGender, "emojiGender")
    }

    func testHotKeyKeysAreTheShortcutStoreOnes() {
        XCTAssertEqual(SettingsKeys.shortcut("agentSessions"), "shortcut.agentSessions")
        XCTAssertEqual(SettingsKeys.launcherHotKey, "shortcut.runner")
        XCTAssertEqual(SettingsKeys.launcherAltHotKey, "shortcut.runnerSpace")
        XCTAssertEqual(SettingsKeys.clipboardHotKey, "shortcut.clipboard")
    }

    func testDefaults() {
        XCTAssertEqual(SettingsKeys.Defaults.clipboardHistoryEnabled, true)
        XCTAssertEqual(SettingsKeys.Defaults.clipboardHistoryMaxItems, 500)
        XCTAssertEqual(SettingsKeys.Defaults.clipboardHistoryMaxRange, 10...5000)
        XCTAssertTrue(SettingsKeys.Defaults.clipboardHistoryMaxRange.contains(SettingsKeys.Defaults.clipboardHistoryMaxItems))
        XCTAssertEqual(SettingsKeys.Defaults.snippetsEnabled, true)
        XCTAssertEqual(SettingsKeys.Defaults.snippetsAutoExpand, false)
        XCTAssertEqual(SettingsKeys.Defaults.snippetsExpandOnWordBoundary, false)
        XCTAssertEqual(SettingsKeys.Defaults.snippetsRestoreClipboard, true)
        XCTAssertEqual(SettingsKeys.Defaults.snippetsIgnoredBundleIds,
                       ["com.bitwarden.desktop", "com.apple.Passwords", "org.keepassxc.keepassxc",
                        "com.raycast.macos", "com.runningwithcrows.alfred", "com.apple.Spotlight"])
        XCTAssertEqual(SettingsKeys.Defaults.emojiSuggestionsEnabled, true)
        XCTAssertEqual(SettingsKeys.Defaults.emojiSkinTone, .none)
        XCTAssertEqual(SettingsKeys.Defaults.emojiGender, .male)
    }

    /// Carbon's cmdKey, shiftKey, optionKey, controlKey (Events.h).
    func testCarbonModifierBits() {
        XCTAssertEqual(SettingsKeys.CarbonModifier.command, 256)
        XCTAssertEqual(SettingsKeys.CarbonModifier.shift, 512)
        XCTAssertEqual(SettingsKeys.CarbonModifier.option, 2048)
        XCTAssertEqual(SettingsKeys.CarbonModifier.control, 4096)
    }

    /// The Mac's values: kVK_Space 49, kVK_ANSI_A 0; cmdKey 256, optionKey 2048, optionKey|shiftKey 2560.
    func testHotKeyDefaultsAreTheMacOnes() {
        XCTAssertEqual(SettingsKeys.Defaults.launcherHotKey,
                       SettingsKeys.HotKey(keyCode: 49, carbonModifiers: 256, display: "⌘Space"))
        XCTAssertEqual(SettingsKeys.Defaults.launcherAltHotKey,
                       SettingsKeys.HotKey(keyCode: 49, carbonModifiers: 2048, display: "⌥Space"))
        XCTAssertEqual(SettingsKeys.Defaults.clipboardHotKey,
                       SettingsKeys.HotKey(keyCode: 0, carbonModifiers: 2560, display: "⇧⌥A"))
    }

    /// The stored value is the JSON of the Mac's `KeyCombo`: a combo the Mac wrote decodes here, and one written
    /// here carries the same three field names.
    func testHotKeyJSONIsTheMacKeyComboShape() throws {
        let mac = Data(#"{"keyCode":0,"carbonModifiers":2560,"display":"⇧⌥A"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(SettingsKeys.HotKey.self, from: mac), SettingsKeys.Defaults.clipboardHotKey)

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let written = try encoder.encode(SettingsKeys.Defaults.launcherAltHotKey)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: written) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["keyCode", "carbonModifiers", "display"])
        XCTAssertEqual(object["keyCode"] as? Int, 49)
        XCTAssertEqual(object["carbonModifiers"] as? Int, 2048)
        XCTAssertEqual(object["display"] as? String, "⌥Space")
    }
}
