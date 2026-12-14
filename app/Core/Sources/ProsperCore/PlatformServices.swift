import Foundation

// Platform-service seams (#2557). ProsperCore holds the logic every platform
// shares; what only an OS can do sits behind these protocols, and each app shell
// implements them (the Mac app in ProsperApp; a Windows shell later, #2561).
// Each phase adds the protocol its moved code needs (snippets #2559, clipboard
// #2560), designed against that code, not ahead of it.

/// Preferences store: the launcher settings the core reads, current on every read (Mac: `Preferences`).
public protocol LauncherPreferences: Sendable {
    var emojiSuggestionsEnabled: Bool { get }
    var emojiGender: EmojiGender { get }
    var emojiSkinTone: EmojiSkinTone { get }
}

/// Extension host: the installed-extension registry the router asks before its native answer (Mac: ExtensionRegistry).
@MainActor
public protocol CommandExtensionHost: AnyObject, Sendable {
    /// Whether extension `extensionID` is installed, enabled and trusted.
    func extensionIsLive(_ extensionID: String) -> Bool
    /// A command's answer on the main-thread lane, or nil when it declines or is missing.
    func invokeSync(commandID: String, query: String) -> String?
    /// A command's answer on the off-main lane (it may call network or model host APIs).
    func invokeAsync(commandID: String, query: String) async -> String?
    /// #2559: an extension-contributed snippet placeholder's value (`{name…}`, `raw` its whole body), or nil.
    func resolvePlaceholder(name: String, raw: String) -> String?
}

// MARK: - Snippets (#2559)

/// The snippet switches the expander reads on every typed key, current on every read
/// (Mac: `Preferences` and the registry's cached Snippets-extension switch).
@MainActor
public protocol SnippetPreferences {
    /// Inline auto-expansion is on (the Snippets extension is live and the user's toggles allow it).
    var autoExpandActive: Bool { get }
    /// A keyword fires only after a trailing delimiter, at a word boundary (else at once).
    var expandOnWordBoundary: Bool { get }
    /// The user turned expansion off in the app with this bundle id.
    func ignoresApp(_ bundleId: String) -> Bool
}

/// The keywords the expander matches and the snippets behind their ids (Mac: `SnippetStore`, the
/// phones' sets and the macOS Text Replacements, merged).
@MainActor
public protocol SnippetLibrary {
    /// Moves whenever `keywords()` would answer differently.
    var changeToken: Int { get }
    /// Every auto-expanding trigger, paired with its snippet id.
    func keywords() -> [(trigger: String, id: String)]
    /// The snippet behind a matched id.
    func snippet(id: String) -> SnippetHit?
    /// A saved snippet by name (a hotkey's insert, a rich body's executor).
    func snippet(named name: String) -> SnippetHit?
    /// A source read outside the store (Mac: Text Replacements) is due its periodic re-read.
    var sourcesStale: Bool { get }
    /// Re-reads those sources; a change moves `changeToken`.
    func rereadSources()
}

/// The key capture and injection the expander drives (Mac: the shared CGEvent tap's key codes,
/// posted key events and the pasteboard).
@MainActor
public protocol SnippetKeyboard {
    /// The key code that erases the last typed character.
    var backspaceKeyCode: Int64 { get }
    /// Key codes that move the caret (return, tab, arrows, home/end, page keys): the typed buffer restarts.
    var caretMoveKeyCodes: Set<Int64> { get }
    /// Runs `work` after the key being handled has been answered (Mac: after the tap callback).
    func afterKey(_ work: @escaping @MainActor @Sendable () -> Void)
    /// Erases `backspaces` characters, types or pastes `text` (none when empty), then moves the caret left `leftArrows`.
    func insertPlain(backspaces: Int, text: String, leftArrows: Int, bundleId: String?)
    /// Resolves a rich body against `context`, then erases `backspaces`, pastes it and places the caret;
    /// nothing at all when the body does not decode.
    func insertRich(body: String, context: PlaceholderContext, backspaces: Int)
    /// A rich body's plain text, where its placeholders and `{argument}` fields are read.
    nonisolated func plainText(rich body: String) -> String
}

// MARK: - Clipboard (#2560)

// The clipboard's one platform seam is its sealing key: `ClipboardCrypto.KeySource`, a throwing closure the app
// supplies (Mac: `ClipboardCrypto.deviceKey`, the DatabaseKey file's secret through `ClipboardCrypto.key(secret:)`,
// a random per-process key under XCTest). No protocol: the moved code calls nothing else of the platform's.
//
// #2562: ClipboardStore takes the rest as init closures, still no protocol: `keySource` (no default: the app passes
// its device key), `maxItems` (the retention cap, read on every use; Mac: `Preferences.clipboardHistoryMaxItems`) and
// `measurePersist` (Mac: the Perf op "clip.persist"). An image arrives as PNG bytes and its point size
// (`addImage(pngData:width:height:)`); a debounced store's quit flush is the app's call to `flush()` (Mac: on
// `NSApplication.willTerminateNotification`). The pasteboard copy, the store's folder and `shared` stay in the app.
