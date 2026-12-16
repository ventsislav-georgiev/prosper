import Foundation
import ProsperCore

// #2702 (docs/prosper-as-library.md section 3 step 12, part 12c): what the moved snippet services read from the app.
// The keyboard, library and expander moved to ProsperSnippets; the app's typed preferences, the extension registry, the
// tap's after-callback queue, the fill-in panel and the phone frame cap stay in ProsperApp, and reach the target through
// the seams below. `SnippetsSeams.install()` (ProsperApp) sets them at launch. Until then every seam is inert: expansion
// is off, no Text Replacements read, no fill-in panel, no after-tap work, and no phone set is ever accepted.

package enum MacSnippetHost {
    /// `Preferences.snippetsEnabled`. Inert: off.
    nonisolated(unsafe) package static var enabled: @Sendable () -> Bool = { false }
    /// `Preferences.snippetsAutoExpand`. Inert: off.
    nonisolated(unsafe) package static var autoExpand: @Sendable () -> Bool = { false }
    /// `Preferences.snippetsExpandOnWordBoundary`. Inert: off.
    nonisolated(unsafe) package static var expandOnWordBoundary: @Sendable () -> Bool = { false }
    /// `Preferences.snippetsIgnoredBundleIds`. Inert: none.
    nonisolated(unsafe) package static var ignoredBundleIds: @Sendable () -> Set<String> = { [] }
    /// `Preferences.usesCompatInsertion(forBundleId:)`. Inert: never.
    nonisolated(unsafe) package static var compatInsertion: @Sendable (String?) -> Bool = { _ in false }
    /// `Preferences.snippetsRestoreClipboard`. Inert: on (the setting's own default), so a paste puts the user's
    /// clipboard back.
    nonisolated(unsafe) package static var restoreClipboard: @Sendable () -> Bool = { true }
    /// `Preferences.snippetsTextReplacements`. Inert: off (no NSSpellChecker read).
    nonisolated(unsafe) package static var textReplacements: @Sendable () -> Bool = { false }
    /// `DchLibraryOps.fileCap`, the most a phone's 0x2c put may carry. Inert: 0, so every put is refused.
    nonisolated(unsafe) package static var phonePutCap: Int = 0

    /// The Snippets extension is live (`CommandRouter.registry?.snippetsLive`); nil: no registry, ungated by it.
    @MainActor package static var extensionLive: () -> Bool? = { nil }
    /// The router's registry as the expander's extension host (`CommandRouter.extensionHost`). Inert: none.
    @MainActor package static var extensionHost: CommandRouterCore.HostProvider = { nil }
    /// Runs keystroke work after the shared tap's callback returned (`AutocompleteEngine.afterTap`). Inert: dropped.
    @MainActor package static var afterTap: (@escaping @MainActor @Sendable () -> Void) -> Void = { _ in }
    /// The fill-in panel (`SnippetFillInPanel.shared.present`). Inert: answered as cancelled, no panel.
    @MainActor package static var presentFillIn: (_ title: String, _ fields: [ArgumentSpec],
                                                  _ done: @escaping @MainActor ([String: String]?) -> Void) -> Void
        = { _, _, done in done(nil) }
    /// Brings the open fill-in panel forward (`SnippetFillInPanel.shared.reveal()`). Inert: nothing.
    @MainActor package static var revealFillIn: () -> Void = {}
}
