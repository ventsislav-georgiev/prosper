import AppKit
import ProcessMemoryCore
import SwiftUI

// #3603: the row of searches above the results, and all that a person does with a tab. Only this row, the menus and the keys make, close, bring
// back or name one: no script, agent or command does.

/// The tab whose name is typed, and what stands in the field. It is the name only when the person presses Return.
struct ProcessLabTabNaming {
    let tab: ProcessLabTab
    var text: String
}

extension ProcessLabModel {
    /// A new one on screen, its field with the keys. With eight the session says why not.
    func pressNewTab() {
        naming = nil
        if session.addTab() != nil { giveKeysSoon() }
    }

    func pressClose(_ tab: ProcessLabTab) {
        naming = nil
        session.close(tab: tab)
    }

    /// Or why it cannot, in the line above the results.
    func pressReopen() {
        naming = nil
        session.reopen()
    }

    func pressShow(_ tab: ProcessLabTab) {
        if naming?.tab !== tab { naming = nil }
        session.show(tab: tab)
    }

    /// The next one, or the one before, round and round. false: there is no other.
    func turnTab(back: Bool) -> Bool {
        let tabs = session.tabs
        guard sheet == nil, tabs.count > 1, let place = tabs.firstIndex(where: { $0 === session.shown }) else { return false }
        leaveNaming(takesKeys: true)        // also where the next one is the one that is given a name
        pressShow(tabs[(place + (back ? tabs.count - 1 : 1)) % tabs.count])
        return true
    }

    // MARK: its name

    /// "Rename…" once more while it is typed: what was typed stays.
    func beginNaming(_ tab: ProcessLabTab) {
        if naming?.tab !== tab { naming = ProcessLabTabNaming(tab: tab, text: tab.name) }
    }
    /// Escape, or the keys went somewhere else: the name stays as it was.
    func leaveNaming(takesKeys: Bool = false) {
        guard naming != nil else { return }
        naming = nil
        if takesKeys { giveKeysSoon() }
    }
    func keepName() {
        guard let new = naming else { return }
        leaveNaming(takesKeys: true)
        // Pressed without a change it is still the name that says the kind.
        if new.text != new.tab.name { session.rename(new.tab, to: new.text) }
    }

    // MARK: the keys

    /// Command-T and Shift-Command-T, each once however long they are held.
    func keyOfTabs(_ event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.type == .keyDown, held == .command || held == [.command, .shift],
              (event.typedWithoutOption ?? event.charactersIgnoringModifiers)?.lowercased() == "t" else { return false }
        if !event.isARepeat, sheet == nil { if held == .command { pressNewTab() } else { pressReopen() } }
        return true
    }

    /// Command-W. false: the window closes. Held down it closes one tab, and never the window after the last but one.
    func keyClosesTab(isRepeat: Bool) -> Bool {
        if isRepeat { return true }
        guard session.tabs.count > 1 else { return false }
        if sheet == nil { pressClose(session.shown) }
        return true
    }

    // MARK: VoiceOver

    /// Once for each search that ends while another tab is on screen, and not while nobody sees the window: the dot says it then.
    func tellEnd(of tab: ProcessLabTab) { if isVisible { announceTab("\(tab.name) has ended: \(tab.state)") } }
    /// All tabs have the same fields on screen. A switch in the same turn as a key that was typed would leave what was typed in them where the
    /// other tab holds the text it had: nothing is drawn again for a text that is as it was.
    func fillFields(of tab: ProcessLabTab) {
        for (control, field) in fields {
            guard let view = field.view, case .field(let text, _) = ProcessLabItem(control, tab.panel).form, view.stringValue != text else { continue }
            view.stringValue = text
        }
    }
}

/// How the menu of a tab stands.
struct ProcessLabTabMenu: Equatable {
    enum Verb { case new, rename, cancel, close, reopen }
    let canCancel: Bool, canClose: Bool, whyNotAdd: String?, whyNotReopen: String?
    @MainActor init(_ session: ProcessLabSession, _ look: ProcessLabTabLook) {
        (canCancel, canClose, whyNotAdd, whyNotReopen) = (look.canCancel, look.canClose, session.whyNotAddTab, session.whyNotReopen)
    }
}
extension ProcessLabModel {
    func run(_ verb: ProcessLabTabMenu.Verb, _ tab: ProcessLabTab) {
        switch verb {
        case .new: pressNewTab()
        case .rename: beginNaming(tab)
        case .cancel: session.cancelSearch(of: tab)
        case .close: pressClose(tab)
        case .reopen: pressReopen()
        }
    }
}

/// All tabs are equally wide, and nothing scrolls. Not there with one tab.
struct ProcessLabTabRow: View {
    static let new = "New Tab", close = "Close Tab", reopen = "Reopen Closed Tab", rename = "Rename\u{2026}", cancel = "Cancel Search"
    static let voice = "Searches", fieldVoice = "Name of the tab"
    /// In points of the usual text size.
    nonisolated static let height = 24.0, widest = 180.0, button = 28.0
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession
    let room: CGFloat

    /// What it takes from the results.
    static func height(_ session: ProcessLabSession) -> Double { session.tabs.count > 1 ? height : 0 }
    nonisolated static func wide(_ room: CGFloat, _ count: Int, scale: CGFloat) -> CGFloat {
        max(0, min(widest * scale, ((room - button * scale) / CGFloat(max(count, 1))).rounded(.down)))
    }

    var body: some View {
        let why = session.whyNotAddTab, wide = Self.wide(room, session.tabs.count, scale: ThemeRuntime.scale)
        HStack(spacing: 0) {
            ForEach(session.tabs, id: \.number) { tab in ProcessLabTabCell(model: model, session: session, tab: tab).frame(width: wide) }
            Button { [weak model] in model?.pressNewTab() } label: {
                Image(systemName: "plus").font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary)
                    .frame(width: sz(Self.button), height: sz(Self.height)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(why != nil)
            .help(why ?? "\(Self.new) (\u{2318}T)").accessibilityLabel(Self.new).accessibilityHint(why ?? "")
            Spacer(minLength: 0)
        }
        .frame(height: sz(Self.height))
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1).allowsHitTesting(false) }
        .accessibilityElement(children: .contain).accessibilityLabel(Self.voice)
    }
}

/// One tab. It follows its own search, also while another one is on screen: the session tells only of the one that is.
struct ProcessLabTabCell: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    // Which tab is shown, and which is given a name: a cell is handed the same three objects each time, so it is not drawn again by the row.
    @ObservedObject var model: ProcessLabModel
    @ObservedObject var session: ProcessLabSession
    @ObservedObject var tab: ProcessLabTab

    var body: some View {
        let look = session.look(of: tab)
        Group { if model.naming?.tab === tab { field } else { face(look) } }
            .frame(maxWidth: .infinity).frame(height: sz(ProcessLabTabRow.height))
            .background(look.isShown ? Neon.card : .clear)
            .overlay(alignment: .top) {
                Rectangle().fill(ThemeRuntime.increaseContrast ? Neon.stroke : Neon.blue).frame(height: look.isShown ? sz(2) : 0).allowsHitTesting(false)
            }
            .overlay(alignment: .trailing) { Rectangle().fill(Neon.stroke).frame(width: 1).allowsHitTesting(false) }
            .stableContextMenu("process-lab-tab", entries: ProcessLabTabMenu(session, look), run: { [weak model, weak tab] (verb: ProcessLabTabMenu.Verb) in
                if let tab { model?.run(verb, tab) }
            }) { look, run in
                Button(ProcessLabTabRow.rename) { run(.rename) }
                Button(ProcessLabTabRow.cancel) { run(.cancel) }.disabled(!look.canCancel)
                Button(ProcessLabTabRow.close) { run(.close) }.keyboardShortcut("w").disabled(!look.canClose)
                Divider()
                Button(ProcessLabTabRow.new) { run(.new) }.keyboardShortcut("t").disabled(look.whyNotAdd != nil).help(look.whyNotAdd ?? "")
                Button(ProcessLabTabRow.reopen) { run(.reopen) }.keyboardShortcut("t", modifiers: [.command, .shift]).disabled(look.whyNotReopen != nil).help(look.whyNotReopen ?? "")
            }
    }

    /// The whole name, which the tab can cut.
    static func tip(_ look: ProcessLabTabLook) -> String { "\(look.name)\n\(look.hint)\nNext tab: \u{2303}\u{21E5}" }

    private func face(_ look: ProcessLabTabLook) -> some View {
        HStack(spacing: 0) {
            Button { [weak model, weak tab] in if let tab { model?.pressShow(tab) } } label: {
                HStack(spacing: sz(3)) {
                    // Its place is kept, so that no name moves.
                    dot(look.dot).frame(width: sz(6), height: sz(6))
                    ZStack(alignment: .leading) {
                        Text(verbatim: look.name).font(Neon.font(12, weight: .semibold)).hidden()
                        Text(verbatim: look.name).font(Neon.font(12, weight: look.isShown ? .semibold : .regular)).foregroundStyle(look.isShown ? Neon.textPrimary : Neon.textSecondary)
                    }
                    .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, sz(4)).frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture(count: 2).onEnded { [weak model, weak tab] in if let tab { model?.beginNaming(tab) } })
            .help(Self.tip(look))
            Button { [weak model, weak tab] in if let tab { model?.pressClose(tab) } } label: {
                Image(systemName: "xmark").font(Neon.font(8, weight: .semibold)).foregroundStyle(look.isShown ? Neon.textPrimary : Neon.textSecondary)
                    .frame(width: sz(16), height: sz(16)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(.trailing, sz(2))
            .help("\(ProcessLabTabRow.close) (\u{2318}W)")
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(look.name).accessibilityValue(look.state)
        .accessibilityAddTraits(look.isShown ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { [weak model, weak tab] in if let tab { model?.pressShow(tab) } }
        .accessibilityActions {
            Button("Close") { [weak model, weak tab] in if let tab { model?.pressClose(tab) } }
            Button("Rename") { [weak model, weak tab] in if let tab { model?.beginNaming(tab) } }
            if look.canCancel { Button(ProcessLabTabRow.cancel) { [weak session, weak tab] in if let tab { session?.cancelSearch(of: tab) } } }
        }
    }

    /// A ring while it searches, full when it ended and nobody has seen it: the two differ without their color.
    @ViewBuilder private func dot(_ dot: ProcessLabTabLook.Dot?) -> some View {
        let ink = ThemeRuntime.increaseContrast ? Neon.textPrimary : Neon.blue
        switch dot {
        case .searching: Circle().strokeBorder(ink, lineWidth: sz(1.5))
        case .done: Circle().fill(ink)
        case nil: Color.clear
        }
    }

    private var field: some View {
        ScaledTextField(placeholder: "", text: Binding(get: { [weak model] in model?.naming?.text ?? "" }, set: { [weak model] in model?.naming?.text = $0 }),
                        onSubmit: { [weak model] in model?.keepName() }, fontSize: 12, plain: true, ground: Neon.cardHi, focusOnAppear: true,
                        onCancel: { [weak model] in model?.leaveNaming(takesKeys: true) }, onEndEditing: { [weak model, weak tab] in if model?.naming?.tab === tab { model?.leaveNaming() } }, voice: ProcessLabTabRow.fieldVoice)
            .padding(.horizontal, sz(4)).frame(height: sz(19))
            .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
            .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
            .padding(.horizontal, sz(3))
    }
}
