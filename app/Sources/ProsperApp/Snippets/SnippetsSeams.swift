import Foundation
import ProsperCore
import ProsperSnippets

// #2702 (docs/prosper-as-library.md section 3 step 12, part 12c): the app halves of ProsperSnippets' seams. The snippet
// keyboard, library and expander, rich snippets, the phones' sets and the Text Replacements read moved to ProsperSnippets;
// the typed preferences, the extension registry, the tap's after-callback queue, the fill-in panel and the phone frame cap
// stay here and reach the target through `MacSnippetHost`.

/// #2702: `install()` runs at launch (AppDelegate, right after ClipboardSeams.install()) and in the rows that need the
/// app's values; `Saved` puts back what a row replaced.
@MainActor
enum SnippetsSeams {
    /// The app's preferences, registry, tap queue, fill-in panel and phone cap, each read at the call.
    static func install() {
        MacSnippetHost.enabled = { Preferences.snippetsEnabled }
        MacSnippetHost.autoExpand = { Preferences.snippetsAutoExpand }
        MacSnippetHost.expandOnWordBoundary = { Preferences.snippetsExpandOnWordBoundary }
        MacSnippetHost.ignoredBundleIds = { Preferences.snippetsIgnoredBundleIds }
        MacSnippetHost.compatInsertion = { Preferences.usesCompatInsertion(forBundleId: $0) }
        MacSnippetHost.restoreClipboard = { Preferences.snippetsRestoreClipboard }
        MacSnippetHost.textReplacements = { Preferences.snippetsTextReplacements }
        MacSnippetHost.phonePutCap = DchLibraryOps.fileCap
        MacSnippetHost.extensionLive = { CommandRouter.registry?.snippetsLive }
        MacSnippetHost.extensionHost = CommandRouter.extensionHost
        MacSnippetHost.afterTap = { AutocompleteEngine.afterTap($0) }
        MacSnippetHost.presentFillIn = { title, fields, done in
            SnippetFillInPanel.shared.present(title: title, fields: fields, done: done)
        }
        MacSnippetHost.revealFillIn = { SnippetFillInPanel.shared.reveal() }
    }

    /// The seams as they were, for a row's tearDown.
    @MainActor struct Saved {
        let enabled = MacSnippetHost.enabled
        let autoExpand = MacSnippetHost.autoExpand
        let expandOnWordBoundary = MacSnippetHost.expandOnWordBoundary
        let ignoredBundleIds = MacSnippetHost.ignoredBundleIds
        let compatInsertion = MacSnippetHost.compatInsertion
        let restoreClipboard = MacSnippetHost.restoreClipboard
        let textReplacements = MacSnippetHost.textReplacements
        let phonePutCap = MacSnippetHost.phonePutCap
        let extensionLive = MacSnippetHost.extensionLive
        let extensionHost = MacSnippetHost.extensionHost
        let afterTap = MacSnippetHost.afterTap
        let presentFillIn = MacSnippetHost.presentFillIn
        let revealFillIn = MacSnippetHost.revealFillIn

        func restore() {
            MacSnippetHost.enabled = enabled
            MacSnippetHost.autoExpand = autoExpand
            MacSnippetHost.expandOnWordBoundary = expandOnWordBoundary
            MacSnippetHost.ignoredBundleIds = ignoredBundleIds
            MacSnippetHost.compatInsertion = compatInsertion
            MacSnippetHost.restoreClipboard = restoreClipboard
            MacSnippetHost.textReplacements = textReplacements
            MacSnippetHost.phonePutCap = phonePutCap
            MacSnippetHost.extensionLive = extensionLive
            MacSnippetHost.extensionHost = extensionHost
            MacSnippetHost.afterTap = afterTap
            MacSnippetHost.presentFillIn = presentFillIn
            MacSnippetHost.revealFillIn = revealFillIn
        }
    }
}
