import Foundation

// Launcher value types shared by the router, the unified search and the app's
// runner UI. Moved verbatim from the app's Commands/SystemCommands.swift (#2557);
// `public` is the only change.

/// `:` meta commands.
public enum MetaCommand: String, Sendable {
    case quit
    case clearClipboard
    /// Opens the "Create Quicklink" dialog (Raycast parity). Reached via `ql new`
    /// / `ql create` in the runner; the UI handles it by presenting a form.
    case newQuicklink
    /// Opens Prosper's own Settings window. The runner is the one surface that is
    /// always reachable (⌘Space), so it must offer a way in: the ⌥\ hotkey can be
    /// rebound or cleared, and the menu-bar icon can be switched off — or tucked
    /// into Prosper's own hidden menu-bar section — leaving no other route.
    case openSettings
    /// Opens the volume mixer popover from its menu-bar item. No-op when the
    /// mixer is off — there is then no status item to anchor the popover to.
    case openVolumeMixer
    /// Drag a screen region, then copy whatever text (or barcode payload) it holds.
    case copyScreenText
    /// Pick a pixel colour anywhere on screen and copy its sRGB hex.
    case pickColor
    /// #1536 (OQ-95): open the Agent Island expanded, on the first session needing input.
    case openAgentIsland
    /// #3021: open the Process Inspector window. Listed only while its extension is on.
    case openProcessInspector
    /// #3100: open the window System Information, with the same extension.
    case openSystemInformation
    /// #3375: open the window Find Open Files, with the same extension.
    case openFindFiles
    /// #3210: open the window of Process Lab. Listed only while its extension is on.
    case openProcessLab

    public static func parse(_ input: String) -> MetaCommand? {
        let s = input.trimmingCharacters(in: .whitespaces).lowercased()
        switch s {
        case ":q", ":quit": return .quit
        case ":c", ":clear": return .clearClipboard
        case "ql new", "ql create", "ql add": return .newQuicklink
        // Colon-prefixed so they can't shadow an app search for "settings" /
        // "preferences" (System Settings.app must still win that).
        case ":s", ":settings", ":prefs", ":preferences": return .openSettings
        case ":v", ":volume", ":mixer": return .openVolumeMixer
        case ":ocr", ":text", ":scan": return .copyScreenText
        case ":color", ":pick": return .pickColor
        default: return nil
        }
    }

    public var label: String {
        switch self {
        case .quit: return "Quit Prosper"
        case .clearClipboard: return "Clear clipboard history"
        case .newQuicklink: return "Create Quicklink"
        case .openSettings: return "Open Prosper Settings"
        case .openVolumeMixer: return "Open Volume Mixer"
        case .copyScreenText: return "Copy Text from Screen"
        case .pickColor: return "Pick Color from Screen"
        case .openAgentIsland: return "Open Agent Island"
        case .openProcessInspector: return "Open Process Inspector"
        case .openSystemInformation: return "Open System Information"
        case .openFindFiles: return "Find Open Files"
        case .openProcessLab: return "Open Process Lab"
        }
    }
}

/// One saved quicklink surfaced to the runner UI: lookup name, target (URL /
/// path / deeplink, may contain `{query}`), and an optional description.
public struct QuicklinkHit: Sendable, Equatable, Identifiable {
    public let name: String
    public let target: String
    public let description: String
    public var id: String { name }

    public init(name: String, target: String, description: String) {
        self.name = name
        self.target = target
        self.description = description
    }
}
