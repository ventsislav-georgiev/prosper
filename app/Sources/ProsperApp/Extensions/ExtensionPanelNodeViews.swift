import ProsperExtensions
import SwiftUI
import ProsperDCH

// #2621: the panel node kinds and the board, drawn with the theme's tokens. Every string is data: Text(verbatim:), or
// an AttributedString built by PanelMarkdown for a text node that asked for markdown.

/// The link opener a panel's views use; set by ExtensionPanelTreeView. nil (a view outside a panel): links do nothing.
private struct PanelLinkOpenerKey: EnvironmentKey { static var defaultValue: ((URL) -> Void)? { nil } }

extension EnvironmentValues {
    var panelLinkOpener: ((URL) -> Void)? {
        get { self[PanelLinkOpenerKey.self] }
        set { self[PanelLinkOpenerKey.self] = newValue }
    }
}

// MARK: - Tokens to the theme

enum PanelLook {
    static func spacing(_ s: PanelSpacing) -> CGFloat {
        switch s {
        case .none: return 0
        case .small: return sz(4)
        case .medium: return sz(8)
        case .large: return sz(16)
        }
    }

    /// The tone's colour: the theme's secondary text, green, the needs-input amber, or the danger magenta.
    static func tone(_ t: PanelTone) -> Color {
        switch t {
        case .neutral: return Neon.textSecondary
        case .positive: return Neon.terminal
        case .warning: return agentStateColor(.blocked)
        case .critical: return Neon.magenta
        }
    }

    static func agentState(_ s: PanelState) -> AgentState {
        switch s {
        case .idle: return .idle
        case .working: return .working
        case .blocked: return .blocked
        case .done: return .done
        }
    }

    /// A session's accent: one of the theme's accents, picked by a stable hash of its name (FNV-1a, so the same name
    /// gets the same colour on every launch, which Swift's own hashValue does not promise).
    static func accentIndex(_ name: String, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in name.utf8 { h = (h ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return Int(h % UInt64(count))
    }

    static func accent(_ name: String) -> Color {
        let accents = [Neon.blue, Neon.magenta, Neon.terminal, Neon.indigo, Neon.blueBright]
        return accents[accentIndex(name, count: accents.count)]
    }

    static func stage(_ s: PanelStageState) -> (symbol: String, color: Color) {
        switch s {
        case .pending: return ("circle", Neon.textSecondary)
        case .active: return ("circle.inset.filled", Neon.blue)
        case .passed: return ("checkmark.circle.fill", Neon.terminal)
        case .failed: return ("xmark.circle.fill", Neon.magenta)
        }
    }
}

// MARK: - The panel's root

/// #2621: a panel's tree: a v1 list, detail or grid through ExtensionRenderedView, or a board. Markdown links and link
/// nodes open only http(s), through `openLink`.
struct ExtensionPanelTreeView: View {
    let tree: ExtensionPanelTree
    let onAction: (_ id: String, _ value: String?, _ formValues: [String: String]) -> Void
    var openLink: (URL) -> Void = { PanelLinks.openLive($0) }

    var body: some View {
        content
            .environment(\.panelLinkOpener, openLink)
            .environment(\.openURL, OpenURLAction { url in
                guard PanelLinks.allowed(url) else { return .discarded }
                openLink(url)
                return .handled
            })
    }

    @ViewBuilder
    private var content: some View {
        switch tree {
        case .view(let node):
            ExtensionRenderedView(node: node, onAction: onAction)
        case .board(let board):
            BoardRender(board: board, actions: PanelActions(onAction: onAction, openLink: openLink))
                .background(SettingsBackground().ignoresSafeArea())
                .tint(Neon.blue)
        }
    }
}

// MARK: - Board

struct BoardRender: View {
    let board: BoardNode
    let actions: PanelActions

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title = board.title {
                Text(verbatim: title)
                    .font(Neon.font(11, weight: .bold))
                    .textCase(.uppercase)
                    .tracking(1.2)
                    .foregroundColor(Neon.textSecondary)
                    .padding(.horizontal, sz(16))
                    .padding(.top, sz(14))
            }
            GeometryReader { geo in
                let gap = sz(8)
                let cw = max(0, (geo.size.width - gap * CGFloat(board.cols - 1)) / CGFloat(board.cols))
                let ch = max(0, (geo.size.height - gap * CGFloat(board.rows - 1)) / CGFloat(board.rows))
                ZStack(alignment: .topLeading) {
                    ForEach(Array(board.cells.enumerated()), id: \.offset) { _, cell in
                        BoardCellView(cell: cell, actions: actions)
                            .frame(width: cw * CGFloat(cell.w) + gap * CGFloat(cell.w - 1),
                                   height: ch * CGFloat(cell.h) + gap * CGFloat(cell.h - 1))
                            .offset(x: (cw + gap) * CGFloat(cell.x), y: (ch + gap) * CGFloat(cell.y))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            }
            .padding(sz(12))
        }
        .frame(minWidth: sz(200), minHeight: sz(160))
    }
}

private struct BoardCellView: View {
    let cell: BoardCell
    let actions: PanelActions

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            if let title = cell.title {
                Text(verbatim: title)
                    .font(Neon.font(10, weight: .semibold, design: .rounded))
                    .textCase(.uppercase)
                    .tracking(1)
                    .foregroundColor(Neon.textSecondary)
                    .lineLimit(1)
            }
            if let child = cell.child {
                ScrollView { PanelNodeView(node: child, actions: actions).frame(maxWidth: .infinity, alignment: .leading) }
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(sz(10))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: sz(10), style: .continuous)
                .fill(Neon.card)
                .overlay(RoundedRectangle(cornerRadius: sz(10), style: .continuous).strokeBorder(Neon.stroke, lineWidth: 1)))
    }
}

// MARK: - Nodes

/// #2621: one panel node and, for a container, its children.
struct PanelNodeView: View {
    let node: PanelNode
    let actions: PanelActions

    var body: some View {
        switch node {
        case .stack(let n):
            if n.axis == .horizontal {
                HStack(alignment: .center, spacing: PanelLook.spacing(n.spacing)) { children(n.children) }
            } else {
                VStack(alignment: .leading, spacing: PanelLook.spacing(n.spacing)) { children(n.children) }
            }
        case .text(let n):
            PanelTextView(node: n)
        case .value(let n):
            VStack(alignment: .leading, spacing: sz(2)) {
                Text(verbatim: n.value)
                    .font(Neon.font(22, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundColor(n.tone == .neutral ? Neon.textPrimary : PanelLook.tone(n.tone))
                if let label = n.label {
                    Text(verbatim: label).font(Neon.font(.caption)).foregroundColor(Neon.textSecondary)
                }
            }
        case .meta(let n):
            Text(verbatim: n.text).font(Neon.font(.caption)).foregroundColor(Neon.textSecondary)
        case .header(let n):
            VStack(alignment: .leading, spacing: sz(2)) {
                Text(verbatim: n.title).font(Neon.font(.headline)).foregroundColor(Neon.textPrimary)
                if let sub = n.subtitle {
                    Text(verbatim: sub).font(Neon.font(.subheadline)).foregroundColor(Neon.textSecondary)
                }
            }
        case .card(let n):
            PanelCardView(node: n, actions: actions)
        case .session(let n):
            HStack(spacing: sz(6)) {
                Circle().fill(PanelLook.accent(n.name)).frame(width: sz(8), height: sz(8))
                Text(verbatim: n.name).font(Neon.font(13, weight: .medium)).foregroundColor(Neon.textPrimary)
                if let state = n.state {
                    let s = PanelLook.agentState(state)
                    Text(verbatim: s.label).font(Neon.font(.caption)).foregroundColor(agentStateColor(s))
                }
                if let detail = n.detail {
                    Text(verbatim: detail).font(Neon.font(.caption)).foregroundColor(Neon.textSecondary).lineLimit(1)
                }
            }
        case .badge(let n):
            Text(verbatim: n.text)
                .font(Neon.font(10, weight: .semibold))
                .foregroundColor(n.tone == .neutral ? Neon.textPrimary : PanelLook.tone(n.tone))
                .padding(.horizontal, sz(6))
                .padding(.vertical, sz(2))
                .background(Capsule().fill(PanelLook.tone(n.tone).opacity(0.16)))
        case .state(let n):
            let s = PanelLook.agentState(n.state)
            HStack(spacing: sz(4)) {
                Text(verbatim: s.glyph).foregroundColor(agentStateColor(s))
                Text(verbatim: n.label ?? s.label).font(Neon.font(.caption)).foregroundColor(Neon.textPrimary)
            }
        case .status(let n):
            HStack(spacing: sz(6)) {
                Circle().fill(PanelLook.tone(n.tone)).frame(width: sz(6), height: sz(6))
                Text(verbatim: n.text).font(Neon.font(.caption)).foregroundColor(Neon.textPrimary)
            }
        case .link(let n):
            Button { actions.open(n.url) } label: {
                Text(verbatim: n.title).underline().foregroundColor(Neon.blueBright)
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: n.url.absoluteString))
        case .empty(let n):
            VStack(spacing: sz(6)) {
                Image(systemName: "tray").font(Neon.font(22)).foregroundColor(Neon.textSecondary)
                if let title = n.title {
                    Text(verbatim: title).font(Neon.font(.headline)).foregroundColor(Neon.textPrimary)
                }
                if let text = n.text {
                    Text(verbatim: text).font(Neon.font(.caption)).foregroundColor(Neon.textSecondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(sz(12))
        case .divider:
            Rectangle().fill(Neon.stroke).frame(height: 1).frame(maxWidth: .infinity)
        case .disclosure(let n):
            PanelDisclosureView(node: n, actions: actions)
        case .gate(let n):
            VStack(alignment: .leading, spacing: sz(4)) {
                if let title = n.title {
                    Text(verbatim: title).font(Neon.font(.caption, weight: .semibold)).foregroundColor(Neon.textSecondary)
                }
                XrayChipFlow(spacing: sz(6)) {
                    ForEach(Array(n.stages.enumerated()), id: \.offset) { _, stage in
                        let look = PanelLook.stage(stage.state)
                        HStack(spacing: sz(3)) {
                            Image(systemName: look.symbol).foregroundColor(look.color)
                            Text(verbatim: stage.title).font(Neon.font(.caption)).foregroundColor(Neon.textPrimary)
                        }
                    }
                }
            }
        case .button(let n):
            Button { actions.press(n) } label: {
                Text(verbatim: n.title)
                    .foregroundColor(n.tone == .neutral ? Neon.blueBright : PanelLook.tone(n.tone))
            }
            .buttonStyle(.borderless)
        case .detail(let n):
            Grid(alignment: .leading, horizontalSpacing: sz(12), verticalSpacing: sz(4)) {
                ForEach(Array(n.rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        Text(verbatim: row.label).font(Neon.font(.caption)).foregroundColor(Neon.textSecondary)
                        Text(verbatim: row.value).font(Neon.font(.caption)).foregroundColor(Neon.textPrimary)
                            .textSelection(.enabled)
                    }
                }
            }
        case .flow(let n):
            XrayChipFlow(spacing: PanelLook.spacing(n.spacing)) { children(n.children) }
        }
    }

    private func children(_ nodes: [PanelNode]) -> some View {
        ForEach(Array(nodes.enumerated()), id: \.offset) { _, child in PanelNodeView(node: child, actions: actions) }
    }
}

/// #2621: a text node: Text(verbatim:) unless it asked for markdown.
struct PanelTextView: View {
    let node: PanelText

    var body: some View {
        switch node.content {
        case .plain(let s):
            Text(verbatim: s).foregroundColor(Neon.textPrimary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .rich(let a):
            Text(a).foregroundColor(Neon.textPrimary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct PanelCardView: View {
    let node: PanelCard
    let actions: PanelActions

    var body: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            if let title = node.title {
                Text(verbatim: title).font(Neon.font(13, weight: .semibold)).foregroundColor(Neon.textPrimary)
            }
            ForEach(Array(node.children.enumerated()), id: \.offset) { _, child in
                PanelNodeView(node: child, actions: actions)
            }
        }
        .padding(sz(10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: sz(8), style: .continuous)
                .fill(fill)
                .overlay(RoundedRectangle(cornerRadius: sz(8), style: .continuous).strokeBorder(edge, lineWidth: 1)))
        .overlay(alignment: .leading) {
            if let accent = node.accent {
                RoundedRectangle(cornerRadius: sz(2)).fill(PanelLook.accent(accent)).frame(width: sz(3))
                    .padding(.vertical, sz(6))
            }
        }
    }

    private var fill: Color {
        switch node.emphasis {
        case .subtle: return .clear
        case .normal: return Neon.card
        case .strong: return Neon.cardHi
        }
    }

    private var edge: Color { node.tone == .neutral ? Neon.stroke : PanelLook.tone(node.tone) }
}

private struct PanelDisclosureView: View {
    let node: PanelDisclosure
    let actions: PanelActions
    @State private var open: Bool

    init(node: PanelDisclosure, actions: PanelActions) {
        self.node = node
        self.actions = actions
        _open = State(initialValue: node.expanded)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: sz(6)) {
                ForEach(Array(node.children.enumerated()), id: \.offset) { _, child in
                    PanelNodeView(node: child, actions: actions)
                }
            }
        } label: {
            Text(verbatim: node.title).font(Neon.font(13, weight: .medium)).foregroundColor(Neon.textPrimary)
        }
    }
}

/// #2621: the panel nodes a v1 list row, grid tile or detail carries; nothing when it carries none. Used by the v1
/// renderer, so a link opens only inside a panel (the environment's opener).
struct PanelInlineNodes: View {
    let nodes: [PanelNode]
    let onAction: (_ id: String, _ value: String?, _ formValues: [String: String]) -> Void
    @Environment(\.panelLinkOpener) private var openLink

    var body: some View {
        if !nodes.isEmpty {
            let actions = PanelActions(onAction: onAction, openLink: openLink ?? { _ in })
            VStack(alignment: .leading, spacing: sz(6)) {
                ForEach(Array(nodes.enumerated()), id: \.offset) { _, n in PanelNodeView(node: n, actions: actions) }
            }
        }
    }
}
