import AppKit
import SwiftUI

// #2905: the agents map's keys while it covers the Agent Sessions window, and its one line in Settings.

/// What a key does while the map is open (AgentsNSWindow.statsKey takes it): Stats' own keys, plus left and right.
enum AgentMapKey: Equatable {
    case close, open, move(AgentMapArrow)

    static func of(keyCode: UInt16, flags: NSEvent.ModifierFlags, chars: String?) -> AgentMapKey? {
        switch AgentStatsKey.of(keyCode: keyCode, flags: flags, chars: chars) {
        case .back: return .close
        case .drill: return .open
        case .up: return .move(.up)
        case .down: return .move(.down)
        case nil: break
        }
        guard flags.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
        switch keyCode {
        case 123: return .move(.left)
        case 124: return .move(.right)
        default: return nil
        }
    }
}

/// The Agents map page in Settings: nothing to set. Its sessions are Agent Island's, so with that off it says so.
/// #2965: the page of Cleanup after agents too, with its own words.
struct AgentsMapPane: View {
    static let needsIsland = "The map needs Agent Island, which is off: its list of sessions comes from there."
    var text = needsIsland

    /// nil: Agent Island is on, and the page is its header alone.
    static func footer(islandLive: Bool, _ text: String = needsIsland) -> AnyView? { islandLive ? nil : AnyView(AgentsMapPane(text: text)) }

    var body: some View {
        NeonSection {
            Text(text).font(Neon.font(12)).foregroundStyle(Neon.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
