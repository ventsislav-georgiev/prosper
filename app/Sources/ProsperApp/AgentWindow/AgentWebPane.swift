import AppKit
import ProsperDCH
import SwiftUI

/// #2848: a session's browser pane: the header (its drag moves the pane) over the pages Claude opened (#2791, AgentWebPages):
/// a row of tabs when there are several, a line about the page in front, and the page. No page: the empty state. The
/// refused split's notice is over its top while it is focused, as on the empty pane.
struct AgentWebPane: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var pages = AgentWebPages.shared
    let model: AgentWindowModel
    let pane: UUID
    let session: AgentSessionKey
    let title: String
    /// The session is not listed any more; its pages stay.
    let ended: Bool
    let focused: Bool
    /// Several panes: the one-line header, as every pane among several has (9.2).
    let compact: Bool
    @Environment(\.agentPaneKept) private var kept

    static let emptyTitle = "No pages open"
    static let emptyDetail = "Pages Claude opens in this session show up here."
    static let endedText = "session ended"
    static let usingText = "Claude is using this page"
    static let strictHelp = "Strict turns on WebKit's lockdown (no WebRTC, slower, fewer features) the next time this page is opened and for new pages of this session, not for the page on screen."

    var body: some View {
        VStack(spacing: 0) {
            if compact {
                AgentCompactHeader(title: ended ? "\(title), \(Self.endedText)" : title).modifier(AgentPaneProbe(kind: "header"))
                    .modifier(AgentRowDrag(token: model.paneDragToken(pane)))
                Rectangle().fill(Neon.stroke).frame(height: 1)
            }
            Group {
                if let mine = pages.pages[session], let tab = mine.shown { page(tab, of: mine) } else { empty }
            }
            .modifier(AgentPaneProbe(kind: "web"))
            .overlay(alignment: .top) {
                if focused { AgentDetailView(model: model, transcript: model.transcript, compact: compact).paneRefusalLine }
            }
        }
    }

    private var empty: some View {
        AgentEmptyState(icon: "globe", title: Self.emptyTitle, detail: Self.emptyDetail) {
            AgentPanePlaceholder.closePill(AgentPanePlaceholder.close(model, pane: pane), key: focused ? "⌘W" : nil)
                .padding(.top, sz(4))
        }
    }

    private func page(_ tab: AgentWebPages.Tab, of mine: AgentWebPages.Pages) -> some View {
        VStack(spacing: 0) {
            if mine.tabs.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: sz(2)) { ForEach(mine.tabs) { tabButton($0, front: $0.id == tab.id) } }
                        .padding(.horizontal, sz(6))
                }
                .frame(height: sz(26))
                .modifier(AgentPaneProbe(kind: "webTabs"))
                Rectangle().fill(Neon.stroke).frame(height: 1)
            }
            line(tab, alone: mine.tabs.count == 1)
            Rectangle().fill(Neon.stroke).frame(height: 1)
            ZStack {
                AgentWebPageHost(pages: pages, tabs: mine.tabs, front: tab.phase == .page ? tab.id : nil, kept: kept)
                switch tab.phase {
                case .page: EmptyView()
                case .loading: Text("Loading").font(Neon.font(12)).foregroundStyle(Neon.textSecondary)
                case .failed: gone("The page did not load", tab)
                case .crashed: gone("The page crashed", tab)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func tabButton(_ tab: AgentWebPages.Tab, front: Bool) -> some View {
        HStack(spacing: sz(4)) {
            Button { pages.select(tab.id) } label: {
                HStack(spacing: sz(4)) {
                    if tab.running > 0 { Image(systemName: "sparkles").foregroundStyle(Neon.blue).help(Self.usingText) }
                    if tab.isStrict { Image(systemName: "lock.fill").help("Strict") }
                    Text(verbatim: tab.title).lineLimit(1).truncationMode(.tail).frame(maxWidth: sz(150), alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: tab.title))
            .accessibilityAddTraits(front ? .isSelected : [])
            closeButton(tab)
        }
        .font(Neon.font(11, weight: front ? .semibold : .regular))
        .foregroundStyle(front ? Neon.textPrimary : Neon.textSecondary)
        .padding(.horizontal, sz(8))
        .frame(height: sz(26))
        .overlay(alignment: .bottom) { if front { Rectangle().fill(Neon.blue).frame(height: sz(2)) } }
    }

    /// Text only: the person cannot type an address.
    private func line(_ tab: AgentWebPages.Tab, alone: Bool) -> some View {
        HStack(spacing: sz(8)) {
            if tab.isStrict { Image(systemName: "lock.fill").help("Strict").accessibilityLabel("Strict") }
            Text(verbatim: tab.address).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
            if tab.isLoading { Text("Loading").lineLimit(1) }
            if let blocked = tab.blocked { Text(verbatim: blocked).foregroundStyle(Neon.magenta).lineLimit(1).truncationMode(.middle) }
            Spacer(minLength: 0)
            if ended, !compact { Text(Self.endedText).lineLimit(1) }
            if tab.running > 0 { Text(Self.usingText).foregroundStyle(Neon.blue).lineLimit(1) }
            if let note = tab.strictNote { Text(note).lineLimit(1) }
            if let strict = Self.strict(tab, pages) {
                Toggle("Strict", isOn: strict).toggleStyle(.switch).controlSize(.mini).fixedSize().help(Self.strictHelp)
            }
            if alone { closeButton(tab) }   // no tab row, and the last pane of a layout cannot be closed
        }
        .font(Neon.font(11))
        .foregroundStyle(Neon.textSecondary)
        .padding(.horizontal, sz(10))
        .frame(height: sz(24))
        .modifier(AgentPaneProbe(kind: "webLine"))
    }

    /// The Strict switch of a tab: none before the engine has the block.
    static func strict(_ tab: AgentWebPages.Tab, _ pages: AgentWebPages) -> Binding<Bool>? {
        tab.opensStrict.map { on in Binding(get: { on }, set: { pages.setStrict($0, for: tab.id) }) }
    }

    private func closeButton(_ tab: AgentWebPages.Tab) -> some View {
        Button { pages.close(tab.id) } label: { Image(systemName: "xmark").contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .help("Close this page")
            .accessibilityLabel("Close page")
    }

    private func gone(_ what: String, _ tab: AgentWebPages.Tab) -> some View {
        VStack(spacing: sz(10)) {
            Text(what).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            AgentPillButton(title: "Close Page", icon: "xmark", tint: Neon.textSecondary) { pages.close(tab.id) }
        }
    }
}

/// #2791: the pages of one pane. Each stays in the window, the ones behind hidden, so their clicks and keys go on.
struct AgentWebPageHost: NSViewRepresentable {
    let pages: AgentWebPages
    /// With what changed, so that a new view of a page comes in here.
    let tabs: [AgentWebPages.Tab]
    let front: String?
    /// The pane is mounted but not drawn: no page is in front then.
    let kept: Bool

    func makeNSView(context: Context) -> AgentWebPageView { AgentWebPageView() }

    func updateNSView(_ view: AgentWebPageView, context: Context) {
        view.refresh = kept ? nil : { [weak pages] in pages?.refresh() }
        view.show(tabs.compactMap { tab in pages.engine?.view(for: tab.id).map { (tab.id, $0) } }, front: kept ? nil : front)
    }

    static func dismantleNSView(_ view: AgentWebPageView, coordinator: ()) { view.end() }
}

final class AgentWebPageView: NSView {
    /// Asks the engine for the pages' state; nil: not while the pane is not drawn.
    var refresh: (() -> Void)? { didSet { poll() } }
    /// Twice a second, only in a window on screen.
    private(set) var timer: Timer?
    private var occlusion: NSObjectProtocol?
    /// The rows' windows are never on screen.
    static var onScreen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ pages: [(id: String, view: NSView)], front: String?) {
        for old in subviews where !pages.contains(where: { $0.view === old }) { old.removeFromSuperview() }
        for (id, view) in pages {
            if view.isHidden != (id != front) { view.isHidden = id != front }
            if view.superview === self { continue }
            if !bounds.isEmpty { view.frame = bounds }
            addSubview(view)
        }
    }

    /// The pane is not drawn any more; the pages live on, in no window. Another pane may have them already.
    func end() {
        refresh = nil
        subviews.forEach { $0.removeFromSuperview() }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        if !bounds.isEmpty { subviews.forEach { $0.frame = bounds } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = window.map {
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: $0, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.poll() }
            }
        }
        poll()
    }

    private func poll() {
        guard refresh != nil, let window, Self.onScreen(window) else {
            timer?.invalidate()
            timer = nil
            return
        }
        if timer != nil { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh?() } }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
