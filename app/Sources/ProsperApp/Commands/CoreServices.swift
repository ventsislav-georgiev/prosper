import ProsperExtensions
import ProsperClipboard
import AppKit
import Foundation
import ProsperCore
import ProsperLauncher

// The Mac side of ProsperCore's seams (#2557): the emoji preferences and the
// extension registry as the router's `CommandExtensionHost`. The core never reads
// `Preferences` or the registry itself. #2686: the shared FrecencyStore and
// CurrencyService moved to ProsperLauncher (LauncherShared.swift); this file sets
// the Launcher's seams to the app's viewer and board at launch.

/// #2686: the app halves of ProsperLauncher's seams. `install()` runs at launch (AppDelegate) and in the rows that
/// exercise the viewer or the board; `Saved` puts back what a row replaced.
@MainActor
enum LauncherSeams {
    /// The text viewer's rule and intake, the app's board and its document rule, as the launcher reaches them.
    static func install() {
        FileActions.viewText = { url, viewable in
            guard viewable || TextViewerRouting.isDocument(url) else { return false }
            TextViewerIntake.shared.receive(url)
            return true
        }
        FileActions.copyBoard = { Pasteboard.general }
        FileSearchEngine.documentRule = { url, types in TextViewerRouting.isDocument(url, typesWithoutExtension: types) }
    }

    /// The three seams as they were, for a row's tearDown.
    @MainActor struct Saved {
        let viewText = FileActions.viewText
        let copyBoard = FileActions.copyBoard
        let documentRule = FileSearchEngine.documentRule

        func restore() {
            FileActions.viewText = viewText
            FileActions.copyBoard = copyBoard
            FileSearchEngine.documentRule = documentRule
        }
    }
}

extension QuickdirStore {
    /// One activation prefix per configured quickdir that has a non-empty prefix,
    /// each locking the runner into that quickdir's browse listing. Fed to
    /// `ExtensionRegistry.dynamicModeProvider`. #2686: stays in the app (it builds
    /// the registry's type) while the store moved to ProsperLauncher.
    @MainActor
    static func modeSpecs() -> [ExtensionRegistry.ModeTriggerSpec] {
        all().compactMap { cfg in
            let p = cfg.prefix.trimmingCharacters(in: .whitespaces)
            guard !p.isEmpty else { return nil }
            return ExtensionRegistry.ModeTriggerSpec(
                prefix: p + " ",
                commandID: "quickdirs.run",
                title: cfg.name,
                icon: "folder",
                arg: cfg.name)
        }
    }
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
    public func extensionIsLive(_ extensionID: String) -> Bool {   // #2760: public, the registry is (a public type, a public protocol)
        record(id: extensionID)?.isLive ?? false
    }
}
