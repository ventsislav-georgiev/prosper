import AppKit
import ProsperDCH
import ProsperWebBlock
import SwiftUI

/// #2848: a session's browser pane: the header (its drag moves the pane) over the pages Claude opened (#2791, AgentWebPages):
/// a row of tabs, a line about the page in front, and the page. No page: the empty state. #2853: the pages the person opened
/// too, and the draft of a new one: the line has the buttons and the address to type in, and what went wrong is under it. The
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
    @Environment(\.agentPaneWords) private var words
    /// #3351: zoomed or too small it keeps the header, with the words.
    private var headed: Bool { compact || words != nil }

    static let emptyTitle = "No pages open"
    static let emptyDetail = "Pages Claude opens in this session show up here."
    static let endedText = "session ended"
    static let draftTitle = "New page"
    static let draftDetail = "Type an address and press Return. Claude does not see a page you open here."
    static let newHelp = "New page"
    static let usingText = "Claude is using this page"
    static let unsharedText = "Claude cannot see this page"
    static let noticeSymbol = "exclamationmark.bubble"

    /// #3224: in our words; what the page itself said is never in the line.
    static func text(of notice: WebNotice) -> String {
        switch notice {
        case .message: "This page showed a message. It was closed."
        case .question: "This page asked a question. The answer was no."
        case .download: "This page has a file to download. Prosper did not download it."
        case .signIn: "This sign-in was stopped. Start it again from the product."
        }
    }

    /// #3224: what Claude did last; the name is the page's, already cleaned and cut, and in quotation marks: it is not our word.
    static func text(of act: WebAct) -> String {
        let isNamed = !act.name.isEmpty
        let did = switch act.verb {
        case .clicked: "Claude clicked"
        case .typed: isNamed ? "Claude typed in" : "Claude typed"
        case .pressed: "Claude pressed a key"
        case .set: isNamed ? "Claude set" : "Claude set a field"
        }
        return isNamed && act.verb != .pressed ? "\(did) \u{201C}\(act.name)\u{201D}" : did
    }
    static let takenText = "You have this page", takenSymbol = "hand.raised.fill"
    static let takenSpoken = "You have this page. Claude waits until you give it back."
    static let pointsText = "Claude points at something", pointsSymbol = "cursorarrow.rays"
    static let unloadedText = "Unloaded to save memory", unloadedSymbol = "moon.zzz", openAgain = "Open Again", reload = "Reload"
    static let strictHelp = "Strict turns on WebKit's lockdown (no WebRTC, slower, fewer features) the next time this page is opened and for new pages of this session, not for the page on screen."
    /// A page the person has not shared: the engine keeps its choice from the session, or an agent would learn of the page.
    static let strictHereHelp = "Strict turns on WebKit's lockdown (no WebRTC, slower, fewer features) the next time this page is opened, not for the page on screen. It counts for this page alone."

    var body: some View {
        VStack(spacing: 0) {
            if headed {
                AgentCompactHeader(title: ended ? "\(title), \(Self.endedText)" : title, menu: menu).modifier(AgentPaneProbe(kind: "header"))
                    .modifier(AgentRowDrag(token: model.paneDragToken(pane)))
                Rectangle().fill(Neon.stroke).frame(height: 1)
            }
            Group {
                let mine = pages.pages[session] ?? AgentWebPages.Pages(), draft = pages.drafts[session]
                if draft != nil || mine.shown != nil { page(pages.front(session), of: mine, draft) } else { empty }
            }
            .modifier(AgentPaneProbe(kind: "web"))
            .overlay(alignment: .top) {
                if focused { AgentDetailView(model: model, transcript: model.transcript, compact: compact).paneRefusalLine }
            }
        }
    }

    /// #2792: the pane's own items, as a session of another Mac has them.
    private var menu: AgentSessionMenuButton {
        AgentSessionMenuButton(store: nil, session: nil, ask: { _ in }, panes: AgentWindowControls.paneMenu(model, pane: pane),
                               pane: { [model, pane] in AgentWindowControls.runPane($0, pane: pane, in: model) }, keyPanes: focused ? model.layout.panes.count : nil)
    }

    private var empty: some View {
        AgentEmptyState(icon: "globe", title: Self.emptyTitle, detail: Self.emptyDetail) {
            AgentPanePlaceholder.closePill(AgentPanePlaceholder.close(model, pane: pane), key: focused ? "⌘W" : nil)
                .padding(.top, sz(4))
        }
    }

    /// `tab` nil: the draft is in front.
    private func page(_ tab: AgentWebPages.Tab?, of mine: AgentWebPages.Pages, _ draft: AgentWebPages.Draft?) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: sz(2)) {
                        ForEach(mine.tabs) { t in
                            tabButton(t.title, t, front: t.id == tab?.id, select: { pages.select(t.id) }, close: { pages.close(t.id) })
                        }
                        if draft != nil {
                            tabButton(Self.draftTitle, nil, front: tab == nil, select: { pages.draft(for: session, in: model, from: pane) },
                                      close: { pages.closeDraft(session) })
                        }
                    }
                    .padding(.horizontal, sz(6))
                }
                if pages.offers(session) {
                    iconButton("plus", Self.newHelp) { pages.draft(for: session, in: model, from: pane) }.padding(.trailing, sz(6))
                }
            }
            .frame(height: sz(26))
            .modifier(AgentPaneProbe(kind: "webTabs"))
            Rectangle().fill(Neon.stroke).frame(height: 1)
            AgentWebLine(pages: pages, tab: tab, draft: draft, ended: ended && !headed)
            if let said = tab.map(\.sentence) ?? draft?.said {
                Text(verbatim: said).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, sz(10)).padding(.bottom, sz(5))
                    .modifier(AgentPaneProbe(kind: "webSaid"))
            }
            Rectangle().fill(Neon.stroke).frame(height: 1)
            AgentWebAskStack {
                ZStack {
                    AgentWebPageHost(pages: pages, tabs: mine.tabs, front: tab?.phase == .page ? tab?.id : nil, kept: kept,
                                     picks: tab.flatMap { t in pages.asks[t.id]?.picks.map { (id: t.id, mode: $0) } },
                                     points: tab.flatMap { t in t.window == nil ? t.pointing.map { (id: t.id, told: $0) } : nil })
                    if let tab {
                        switch tab.phase {
                        case .page:
                            if tab.isEmptied {   // #3265
                                Text(AgentWebWindow.emptied).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(16))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(ZStack { Neon.bgTop; Neon.card }).modifier(AgentPaneProbe(kind: "webEmptied"))
                            }
                        case .loading: Text("Loading").font(Neon.font(12)).foregroundStyle(Neon.textSecondary)
                        case .failed: gone("The page did not load", tab)
                        case .crashed: gone("The page crashed", tab)
                        case .unloaded: gone(Self.unloadedText, tab)   // #2796
                        }
                    } else {
                        Text(Self.draftDetail).font(Neon.font(12)).foregroundStyle(Neon.textSecondary).multilineTextAlignment(.center).padding(sz(16))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .top) {
                    if !kept, let tab, tab.phase == .page, let window = tab.window {   // #3265: over all of the page, its question too
                        AgentWebWindowLine(window: window, back: { pages.windowBack(of: tab.id) }, close: { pages.closeWindow(of: tab.id) })
                    } else if !kept, let tab, tab.phase == .page, let question = tab.question {   // #3622
                        AgentWebQuestionBar(sentence: AgentWebQuestions.sentence(question), appears: { [questions = pages.questions] in questions.appears(question.number, $0) },
                                            answer: { pages.answer(question, $0, of: tab.id) }).id(question.number)
                    }
                }
                if let tab, let ask = pages.asks[tab.id], ask.isOpen { AgentWebAskBar(pages: pages, tab: tab, ask: ask).id(tab.id) }   // #2879
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// `tab` nil: the draft's.
    private func tabButton(_ title: String, _ tab: AgentWebPages.Tab?, front: Bool, select: @escaping () -> Void, close: @escaping () -> Void) -> some View {
        HStack(spacing: sz(4)) {
            Button(action: select) {
                HStack(spacing: sz(4)) {
                    if let tab, tab.isUsed { Image(systemName: "sparkles").foregroundStyle(Neon.blue).help(Self.usingText) }
                    if tab?.isTaken == true {   // #2952
                        Image(systemName: Self.takenSymbol).foregroundStyle(Neon.blue).help(Self.takenSpoken).modifier(AgentPaneProbe(kind: "webTakenMark"))
                    }
                    if !front, tab?.pointing != nil {   // #2954: in front the ring says it
                        Image(systemName: Self.pointsSymbol).foregroundStyle(Neon.blue).help(Self.pointsText).modifier(AgentPaneProbe(kind: "webPointMark"))
                    }
                    if !front, tab?.question != nil {   // #3622: in front the question itself is there
                        Image(systemName: AgentWebQuestions.symbol).foregroundStyle(Neon.blue).help(AgentWebQuestions.label).modifier(AgentPaneProbe(kind: "webQuestionMark"))
                    }
                    if tab?.isStrict == true { Image(systemName: "lock.fill").help("Strict") }
                    if tab?.unloaded != nil {   // #2796
                        Image(systemName: Self.unloadedSymbol).help(Self.unloadedText).modifier(AgentPaneProbe(kind: "webUnloadedMark"))
                    }
                    if tab?.isUnshared == true { Image(systemName: AgentMenuSymbol.unshared).help(Self.unsharedText) }   // #2862
                    Text(verbatim: title).lineLimit(1).truncationMode(.tail).frame(maxWidth: sz(150), alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: Self.spoken(title, tab, front: front)))
            .accessibilityAddTraits(front ? .isSelected : [])
            iconButton("xmark", "Close page", help: "Close this page", close)
        }
        .font(Neon.font(11, weight: front ? .semibold : .regular))
        .foregroundStyle(front ? Neon.textPrimary : Neon.textSecondary)
        .padding(.horizontal, sz(8))
        .frame(height: sz(26))
        .overlay(alignment: .bottom) { if front { Rectangle().fill(Neon.blue).frame(height: sz(2)) } }
        .stableContextMenu(Self.tabMenuID, entries: tab.map(AgentWebTabItem.of) ?? [], run: { (e: AgentWebTabItem) in
            if let tab { pages.choose(e, for: tab.id) }
        }) { es, run in
            ForEach(es) { e in
                switch e.verb {
                case .strict: Toggle(e.title, isOn: Binding(get: { e.on }, set: { _ in run(e) }))   // the check mark
                case .share, .ask, .giveBack, .allow, .endSignIn: Button(e.title) { run(e) }.disabled(!e.isEnabled)
                }
            }
        }
    }

    static let tabMenuID = "webTab"

    /// The tab's name for VoiceOver.
    static func spoken(_ title: String, _ tab: AgentWebPages.Tab?, front: Bool = true) -> String {
        if tab?.unloaded != nil { return "\(title), \(unloadedText)" }
        let name = tab?.isTaken == true ? "\(title), \(takenText)" : tab?.isUnshared == true ? "\(title), \(unsharedText)" : title
        if !front, tab?.question != nil { return "\(name), \(AgentWebQuestions.label)" }   // #3622
        return !front && tab?.pointing != nil ? "\(name), \(pointsText)" : name
    }

    private func iconButton(_ icon: String, _ label: String, help: String? = nil, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: icon).font(Neon.font(11)).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .foregroundStyle(Neon.textSecondary)
            .help(help ?? label)
            .accessibilityLabel(label)
    }

    /// The Strict switch of a tab: none before the engine has the block.
    static func strict(_ tab: AgentWebPages.Tab, _ pages: AgentWebPages) -> Binding<Bool>? {
        tab.opensStrict.map { on in Binding(get: { on }, set: { pages.setStrict($0, for: tab.id) }) }
    }

    private func gone(_ what: String, _ tab: AgentWebPages.Tab) -> some View {
        VStack(spacing: sz(10)) {
            Text(what).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            HStack(spacing: sz(8)) {
                if tab.phase == .unloaded { AgentPillButton(title: Self.openAgain, icon: "arrow.clockwise", tint: Neon.blue) { pages.openAgain(tab.id) } }
                if tab.phase == .crashed || tab.phase == .failed { AgentPillButton(title: Self.reload, icon: "arrow.clockwise", tint: Neon.blue) { pages.reload(tab.id) } }   // #3223
                AgentPillButton(title: "Close Page", icon: "xmark", tint: Neon.textSecondary) { pages.close(tab.id) }
            }
        }
    }
}

/// #2862: an item of a page's tab menu: Strict, which a narrow pane has no switch for, the bar to ask about the page (#2888), the
/// way back of a page the person has (#2952), and the sharing of a page the person opened.
struct AgentWebTabItem: Equatable, Identifiable {
    enum Verb { case strict, ask, share, giveBack, allow, endSignIn }
    let title: String
    let verb: Verb
    /// As it is now; a choice turns it over.
    let on: Bool
    var isEnabled = true
    var id: Verb { verb }

    static let strict = "Strict", ask = AgentsDrawerChord.ask.title + "\u{2026}", share = "Share with Claude", stop = "Stop Sharing"
    static let shareHelp = "Claude can read this page and act on it, wherever it goes, until you stop sharing"
    static let stopHelp = "Claude cannot see this page any more; a command that runs on it ends"
    static let endSignIn = "End Sign-in"   // #3255
    static let back = "Give Back to Claude", backHelp = "Give Back to Claude: it can read this page and act on it again"

    static func of(_ tab: AgentWebPages.Tab) -> [AgentWebTabItem] {
        let strict = tab.opensStrict.map { AgentWebTabItem(title: Self.strict, verb: .strict, on: $0) }
        return [strict, AgentWebTabItem(title: ask, verb: .ask, on: false, isEnabled: tab.phase == .page),
                tab.isTaken ? AgentWebTabItem(title: back, verb: .giveBack, on: false) : nil,
                tab.refusedHost == nil ? nil : AgentWebTabItem(title: AgentWebQuestions.allowAfterAll, verb: .allow, on: false), sharing(tab),
                tab.login == nil ? nil : AgentWebTabItem(title: endSignIn, verb: .endSignIn, on: false)].compactMap { $0 }
    }

    /// nil: an agent's page, or the engine does not have it yet.
    static func sharing(_ tab: AgentWebPages.Tab) -> AgentWebTabItem? {
        guard tab.field != nil, tab.sharing != nil else { return nil }
        return AgentWebTabItem(title: tab.isUnshared ? share : stop, verb: .share, on: !tab.isUnshared)
    }
}

/// The line over the page. #2853: for a page of the person and for a draft, back, forward, reload (stop while it loads) and the
/// address as a text field; for a page of an agent, the address as text. The address keeps `least` points: in a narrow pane the
/// note of the Strict switch goes first, then the blocked host, the sharing button, the other words, and the switch last (#2862). #2952: of a page
/// the person has, the words of Give Back to Claude go with the sharing button, "You have this page" with the other words, and
/// the button's icon never.
struct AgentWebLine: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let pages: AgentWebPages
    /// nil: the draft.
    let tab: AgentWebPages.Tab?
    let draft: AgentWebPages.Draft?
    /// Said here only when the pane has no header.
    let ended: Bool

    static var least: CGFloat { sz(160) }
    /// The address gives the lock its place: with it the line was wider than the narrowest pane, and #2952's icon has to fit too.
    /// #3265: what the line says of a window never goes, and the address that counts then is the window's.
    private var least: CGFloat { tab?.windowWords != nil ? sz(40) : tab?.isStrict == true ? Self.least - sz(24) : Self.least }

    /// Each has less than the one before.
    private enum Room: Int { case both, one, all, noNote, noBlocked, noShare, strictOnly }

    var body: some View {
        let field = tab == nil ? draft?.id : tab?.field
        HStack(spacing: sz(8)) {
            if let field {
                buttons
                lock
                AgentWebAddressField(pages: pages, field: field, text: pages.shownAddress(field), asks: (tab?.asks ?? draft?.asks) ?? 0)
                    .id(field)
                    .frame(minWidth: least, maxWidth: .infinity)
                    .modifier(AgentPaneProbe(kind: "webAddress"))
            } else {
                lock
                Text(verbatim: tab?.address ?? "").foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle)
                    .frame(minWidth: least, maxWidth: .infinity, alignment: .leading)
                    .modifier(AgentPaneProbe(kind: "webAddress"))
            }
            if let tab {
                ViewThatFits(in: .horizontal) {
                    if tab.notice != nil || tab.isUsed && tab.act != nil {   // #3224: both sentences, else the newer one
                        rest(tab, .both)
                        rest(tab, .one)
                    }
                    rest(tab, .all)
                    rest(tab, .noNote)
                    rest(tab, .noBlocked)
                    rest(tab, .noShare)
                    rest(tab, .strictOnly)
                    if tab.windowWords != nil {
                        HStack(spacing: sz(8)) {
                            windowWords(tab)
                            if tab.isTaken { back(tab, words: false) }
                        }
                    } else if tab.isTaken { back(tab, words: false) } else { Color.clear.frame(width: 0, height: 0) }
                }
                .layoutPriority(1)
                button("text.bubble", AgentWebAsk.help, on: tab.phase == .page) { pages.ask(tab.id) }   // #2879: never gives way
                    .modifier(AgentPaneProbe(kind: "webAskButton"))
            }
        }
        .font(Neon.font(11))
        .foregroundStyle(Neon.textSecondary)
        .padding(.horizontal, sz(10))
        .frame(height: sz(24))
        .modifier(AgentPaneProbe(kind: "webLine"))
    }

    @ViewBuilder private var lock: some View {
        if tab?.isStrict == true { Image(systemName: "lock.fill").help("Strict").accessibilityLabel("Strict") }
    }

    /// #3265: a page can draw a window with an address in itself, and then this is not there.
    @ViewBuilder private func windowWords(_ tab: AgentWebPages.Tab) -> some View {
        if let words = tab.windowWords { Text(words).foregroundStyle(Neon.textPrimary).lineLimit(1).modifier(AgentPaneProbe(kind: "webWindowWords")) }
    }

    @ViewBuilder private func rest(_ tab: AgentWebPages.Tab, _ room: Room) -> some View {
        HStack(spacing: sz(8)) {
            windowWords(tab)
            if room != .strictOnly, tab.field == nil, tab.isLoading { Text("Loading").lineLimit(1) }
            if room.rawValue < Room.noBlocked.rawValue, let blocked = tab.blocked {
                Text(verbatim: blocked).foregroundStyle(Neon.magenta).lineLimit(1).truncationMode(.middle).frame(maxWidth: sz(180)).help(blocked)
            }
            if room != .strictOnly, ended { Text(AgentWebPane.endedText).lineLimit(1) }
            if let notice = tab.notice {   // #3224
                let text = AgentWebPane.text(of: notice)
                HStack(spacing: sz(4)) {
                    Image(systemName: AgentWebPane.noticeSymbol).accessibilityHidden(room != .strictOnly).accessibilityLabel(text)
                    if room != .strictOnly { Text(text).lineLimit(1) }
                }
                .foregroundStyle(Neon.textPrimary).help(text)
                .modifier(AgentPaneProbe(kind: "webNotice"))
            }
            if tab.isUsed, room != .strictOnly {
                let act = room.rawValue < Room.all.rawValue ? tab.act : nil
                if room == .both || act == nil && tab.notice == nil { Text(AgentWebPane.usingText).foregroundStyle(Neon.blue).lineLimit(1) }
                if let act { Text(verbatim: AgentWebPane.text(of: act)).foregroundStyle(Neon.blue).lineLimit(1).modifier(AgentPaneProbe(kind: "webAct")) }
            }
            if tab.isTaken {
                if room != .strictOnly { Text(AgentWebPane.takenText).foregroundStyle(Neon.blue).lineLimit(1) }
                back(tab, words: room.rawValue < Room.noShare.rawValue)
            }
            if room.rawValue < Room.noShare.rawValue, let host = tab.refusedHost {   // #3622
                Button(AgentWebQuestions.allow) { pages.allow(tab.id) }.buttonStyle(.plain).foregroundStyle(Neon.textPrimary).lineLimit(1)
                    .help(AgentWebQuestions.allowHelp(host)).accessibilityLabel(AgentWebQuestions.allowAfterAll)
                    .modifier(AgentPaneProbe(kind: "webAllow"))
            }
            if room.rawValue < Room.noShare.rawValue, let item = AgentWebTabItem.sharing(tab) {
                Button(item.title) { pages.choose(item, for: tab.id) }.buttonStyle(.plain).foregroundStyle(Neon.textPrimary).lineLimit(1)
                    .help(item.on ? AgentWebTabItem.stopHelp : AgentWebTabItem.shareHelp)
            }
            if room.rawValue <= Room.all.rawValue, let note = tab.strictNote { Text(note).lineLimit(1) }
            if let strict = AgentWebPane.strict(tab, pages) {
                Toggle("Strict", isOn: strict).toggleStyle(.switch).controlSize(.mini).fixedSize().help(tab.isUnshared ? AgentWebPane.strictHereHelp : AgentWebPane.strictHelp)
            }
        }
    }

    /// #2952.
    private func back(_ tab: AgentWebPages.Tab, words: Bool) -> some View {
        Button { pages.giveBack(tab.id) } label: {
            HStack(spacing: sz(4)) {
                Image(systemName: "arrow.uturn.backward").frame(width: sz(16), height: sz(18))
                if words { Text(AgentWebTabItem.back).lineLimit(1) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(Neon.textPrimary)
        .help(AgentWebTabItem.backHelp)
        .accessibilityLabel(AgentWebTabItem.back)
        .modifier(AgentPaneProbe(kind: words ? "webGiveBack" : "webGiveBackIcon"))
    }

    @ViewBuilder private var buttons: some View {
        let id = tab?.id ?? ""
        button("chevron.left", "Back", on: tab?.moves?.canGoBack == true) { pages.step(id, back: true) }
        button("chevron.right", "Forward", on: tab?.moves?.canGoForward == true) { pages.step(id, back: false) }
        if tab?.isLoading == true {
            button("xmark", "Stop", on: true) { pages.stop(id) }
        } else {
            button("arrow.clockwise", AgentWebPane.reload, on: tab != nil) { pages.reload(id) }
        }
    }

    private func button(_ icon: String, _ label: String, on: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Image(systemName: icon).frame(width: sz(16), height: sz(18)).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .disabled(!on).opacity(on ? 1 : 0.45)
            .help(label)
            .accessibilityLabel(label)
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
    /// #2880: the page the person takes a part of, and the mode.
    let picks: (id: String, mode: UUID)?
    /// #2954: what an agent points at on the page in front.
    let points: (id: String, told: WebPointing)?

    func makeNSView(context: Context) -> AgentWebPageView {
        let view = AgentWebPageView()
        view.moved = { [weak pages] in pages?.looksSoon() }
        view.holder = pages.holder
        return view
    }

    func updateNSView(_ view: AgentWebPageView, context: Context) {
        view.refresh = kept ? nil : { [weak pages] in pages?.refresh() }
        view.ids = Set(tabs.map(\.id))
        view.show(tabs.compactMap { tab in pages.engine?.view(for: tab.id).map { (tab.id, $0) } }, front: kept ? nil : front)
        view.pick(kept ? nil : picks, of: pages)
        view.point(kept || front == nil || picks != nil ? nil : points, of: pages)
        view.windows(tabs.compactMap { tab in tab.window.flatMap { _ in pages.engine?.windowView(of: tab.id).map { (tab.id, $0) } } }, front: kept ? nil : front, of: pages)
    }

    static func dismantleNSView(_ view: AgentWebPageView, coordinator: ()) { view.end() }
}

final class AgentWebPageView: NSView {
    /// Asks the engine for the pages' state; nil: not while the pane is not drawn.
    var refresh: (() -> Void)? { didSet { poll() } }
    /// #2796: told when what the person sees of the pages may be other than before.
    var moved: (() -> Void)?
    /// Twice a second, only in a window on screen.
    private(set) var timer: Timer?
    private var occlusion: NSObjectProtocol?
    /// The rows' windows are never on screen.
    static var onScreen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }

    /// #2796: the view of a page is in front in a pane that is drawn, in a window on screen.
    static func isSeen(_ page: NSView?) -> Bool {
        guard let page, !page.isHiddenOrHasHiddenAncestor, page.superview is AgentWebPageView, let window = page.window, !window.isMiniaturized else { return false }
        return onScreen(window)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: the pages (#3352: some may be in the holder)

    /// Where a page goes that a session uses while nobody sees it.
    weak var holder: AgentWebHolder? { didSet { holder?.add(self) } }
    /// The blocks of the pane, those without a view yet too.
    var ids: Set<String> = []
    private struct Page {
        let id: String
        weak var view: NSView?
    }
    private var wanted: [Page] = [], front: String?
    /// The page that had the keyboard when the holder took it, and what had it right after.
    private weak var lent: NSView?, after: NSResponder?

    private var isPane: (NSView) -> Bool { { !($0 is AgentWebPickView || $0 is AgentWebPointView || $0 is AgentWebWindowView) } }
    /// The person sees this pane, as far as macOS tells.
    private var isOnScreen: Bool { window.map { !$0.isMiniaturized && Self.onScreen($0) } == true && !isHiddenOrHasHiddenAncestor }

    func wants(_ view: NSView) -> Bool { wanted.contains { $0.view === view } }
    /// In a window, with a place for the page of `id` once that has a view.
    func awaits(_ id: String) -> Bool { window != nil && ids.contains(id) }

    func show(_ pages: [(id: String, view: NSView)], front: String?) {
        (wanted, self.front) = (pages.map { Page(id: $0.id, view: $0.view) }, front)
        for old in subviews where isPane(old) && !wants(old) { old.removeFromSuperview() }
        arrange()
        holder?.soon()
    }

    /// Takes its pages, but for those in the holder that the person would not see here either. `back`: that one all the same.
    func arrange(back: NSView? = nil) {
        for page in wanted {
            guard let view = page.view else { continue }
            if holder?.has(view) == true, view !== back, page.id != front || !isOnScreen { continue }
            if view.isHidden != (page.id != front) { view.isHidden = page.id != front }
            if view.superview === self { continue }
            if !bounds.isEmpty { view.frame = bounds }
            if let over = subviews.first(where: { !isPane($0) }) { addSubview(view, positioned: .below, relativeTo: over) } else { addSubview(view) }
            if view === lent {
                if let window, let after, window.firstResponder === after, !view.isHidden { AgentWebKeys.back(to: view) }
                (lent, after) = (nil, nil)
            }
        }
        if !bounds.isEmpty { subviews.first(where: isPane).map { holder?.sized($0, bounds.size) } }
    }

    /// `body` puts `view` in the holder. The keyboard it had here comes back with it, unless something else has it by then.
    func lends(_ view: NSView, _ body: () -> Void) {
        let window = window, had = AgentWebKeys.page(of: window?.firstResponder).map { $0 === view } == true
        body()
        guard had else { return }
        (lent, after) = (view, window?.firstResponder)
        (view as? WebBlockView)?.staysFocused()
    }

    /// #2880: the view over the page in front.
    private var over: AgentWebPickView? { subviews.lazy.compactMap { $0 as? AgentWebPickView }.first }

    /// Puts it there or takes it away; after `show`.
    func pick(_ picks: (id: String, mode: UUID)?, of pages: AgentWebPages) {
        if let over, over.id != picks?.id { over.removeFromSuperview() }
        guard let picks else { return }
        let page = pages.engine?.view(for: picks.id).flatMap { $0.superview === self ? $0 : nil }
        if let over {
            over.mode = picks.mode
            return over.covers(page)
        }
        let new = AgentWebPickView(id: picks.id, mode: picks.mode, pages: pages)
        new.frame = bounds
        new.covers(page)
        addSubview(new)
    }

    /// #2954: the ring and the card over the page in front.
    private var pointer: AgentWebPointView? { subviews.lazy.compactMap { $0 as? AgentWebPointView }.first }

    /// As `pick`.
    func point(_ points: (id: String, told: WebPointing)?, of pages: AgentWebPages) {
        if let pointer, pointer.id != points?.id { pointer.removeFromSuperview() }
        guard let points else { return }
        if let pointer { return pointer.tells(points.told) }
        let new = AgentWebPointView(id: points.id, told: points.told, pages: pages)
        new.frame = bounds
        addSubview(new)
    }

    /// #3265: the sheets of the tabs whose page has a window; after `show`, `pick` and `point`, so nothing lies over the one in front.
    func windows(_ new: [(id: String, view: NSView)], front: String?, of pages: AgentWebPages) {
        let old = subviews.compactMap { $0 as? AgentWebWindowView }
        for sheet in old where !new.contains(where: { $0.id == sheet.id }) { sheet.goes() }
        for (id, view) in new {
            let sheet = old.first { $0.id == id } ?? AgentWebWindowView(id: id)
            sheet.ended = { [weak pages] in pages?.refresh() }
            if sheet.superview == nil {
                sheet.frame = bounds
                addSubview(sheet)
            }
            sheet.shows(view, over: pages.engine?.view(for: id).flatMap { $0.superview === self ? $0 : nil })
            if sheet.isHidden != (id != front) { sheet.isHidden = id != front }
        }
    }

    /// The pane is not drawn any more; the pages live on, in the holder or in no window. Another pane may have them already.
    func end() {
        refresh = nil
        (wanted, ids) = ([], [])
        for view in subviews where !isPane(view) || holder?.takes(view) != true { view.removeFromSuperview() }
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

    override func viewDidHide() { super.viewDidHide(); moved?(); holder?.soon() }
    override func viewDidUnhide() { super.viewDidUnhide(); moved?(); holder?.soon() }

    private func poll() {
        if holder != nil { arrange() }   // #3352: seen again, so the page in front is back at once
        holder?.soon()
        pointer?.poll()
        moved?()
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
