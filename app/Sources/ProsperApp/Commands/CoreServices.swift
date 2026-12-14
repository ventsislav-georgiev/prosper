import Foundation
import ProsperCore

// The Mac side of ProsperCore's seams (#2557): the shared instances backed by
// `Preferences.defaults`, the emoji preferences, and the extension registry as
// the router's `CommandExtensionHost`. The core never reads `Preferences` or the
// registry itself.

extension FrecencyStore {
    static let shared = FrecencyStore(defaults: Preferences.defaults, pathState: FrecencyStore.livePathState)
}

extension CurrencyService {
    static let shared = CurrencyService(defaults: Preferences.defaults)
}

/// The launcher settings the core reads, straight from `Preferences` on every read.
struct MacLauncherPreferences: LauncherPreferences {
    var emojiSuggestionsEnabled: Bool { Preferences.emojiSuggestionsEnabled }
    var emojiGender: EmojiGender { Preferences.emojiGender }
    var emojiSkinTone: EmojiSkinTone { Preferences.emojiSkinTone }
}

/// The app's emoji lookups, styled with the user's `Preferences`.
extension Emoji {
    static func styled(name: String, emoji: String) -> String {
        styled(name: name, emoji: emoji, gender: Preferences.emojiGender, skinTone: Preferences.emojiSkinTone)
    }

    static func best(forPrefix prefix: String) -> (name: String, emoji: String)? {
        best(forPrefix: prefix, gender: Preferences.emojiGender, skinTone: Preferences.emojiSkinTone)
    }

    static func matches(forPrefix prefix: String, limit: Int = 8) -> [(name: String, emoji: String)] {
        matches(forPrefix: prefix, limit: limit, gender: Preferences.emojiGender,
                skinTone: Preferences.emojiSkinTone)
    }
}

extension ExtensionRegistry: CommandExtensionHost {
    func extensionIsLive(_ extensionID: String) -> Bool {
        record(id: extensionID)?.isLive ?? false
    }
}
