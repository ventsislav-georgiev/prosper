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
}
