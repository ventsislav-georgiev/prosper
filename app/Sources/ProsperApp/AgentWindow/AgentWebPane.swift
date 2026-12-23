import SwiftUI

/// #2848: a session's browser pane: the header (its drag moves the pane) over the empty state. The pages, their tabs and
/// the page itself come with #2791; until then nothing in it takes the keys. The refused split's notice is over its top
/// while it is focused, as on the empty pane.
struct AgentWebPane: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let model: AgentWindowModel
    let pane: UUID
    let title: String
    let focused: Bool
    /// Several panes: the one-line header, as every pane among several has (9.2).
    let compact: Bool

    static let emptyTitle = "No pages open"
    static let emptyDetail = "Pages Claude opens in this session show up here."

    var body: some View {
        VStack(spacing: 0) {
            if compact {
                AgentCompactHeader(title: title).modifier(AgentPaneProbe(kind: "header"))
                    .modifier(AgentRowDrag(token: model.paneDragToken(pane)))
                Rectangle().fill(Neon.stroke).frame(height: 1)
            }
            AgentEmptyState(icon: "globe", title: Self.emptyTitle, detail: Self.emptyDetail) {
                AgentPanePlaceholder.closePill(AgentPanePlaceholder.close(model, pane: pane), key: focused ? "⌘W" : nil)
                    .padding(.top, sz(4))
            }
            .modifier(AgentPaneProbe(kind: "web"))
            .overlay(alignment: .top) {
                if focused { AgentDetailView(model: model, transcript: model.transcript, compact: compact).paneRefusalLine }
            }
        }
    }
}
