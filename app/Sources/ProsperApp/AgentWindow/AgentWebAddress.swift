import AppKit
import ProsperDCH
import SwiftUI

/// #2853: the globe in the header of a session's pane; there with the menu's items for the browser pane, and it runs the same.
/// #2792: one press opens the pane, shows it or hides it. #3352: with a dot while Claude uses a page of the session that is in no
/// pane on screen; a larger one, amber, when a page there waits for the person.
struct AgentWebButton: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var holder = AgentWebPages.shared.holder
    @Environment(\.agentPaneID) private var pane
    @Environment(\.agentPaneModel) private var model
    let press: AgentWebPages.Press
    let run: (AgentPaneVerb) -> Void

    static let help = "Open a browser pane", showHelp = "Show the browser pane", hideHelp = "Hide the browser pane"
    static let awayHelp = "Show the browser pane. Claude is using a page you do not see"
    static let waitsHelp = "Show the browser pane. A page there waits for you"
    static var width: CGFloat { sz(22) }

    static func of(_ panes: [AgentWindowMenuEntry], _ run: @escaping (AgentPaneVerb) -> Void) -> AgentWebButton? {
        func has(_ verb: AgentPaneVerb) -> Bool { panes.contains { if case .pane(_, _, verb) = $0 { true } else { false } } }
        let press: AgentWebPages.Press? = if has(.webHide) { .hide } else if has(.webShow) { .show } else if has(.web) { .open } else { nil }
        return press.map { AgentWebButton(press: $0, run: run) }
    }

    enum Mark { case none, away, waits }

    private var mark: Mark {
        guard press != .hide, !holder.away.isEmpty || !holder.waiting.isEmpty, let pane, let model, let key = AgentWindowControls.webKey(model, pane: pane) else { return .none }
        return press == .show && holder.waiting.contains(key) ? .waits : holder.away.contains(key) ? .away : .none
    }

    static func words(_ press: AgentWebPages.Press, _ mark: Mark) -> String {
        switch (press, mark) {
        case (.hide, _): hideHelp
        case (_, .waits): waitsHelp
        case (_, .away): awayHelp
        case (.show, .none): showHelp
        case (.open, .none): help
        }
    }

    var body: some View {
        let mark = mark, help = Self.words(press, mark), side = sz(mark == .waits ? 7 : 5)
        let colour = mark == .none ? Neon.textSecondary : mark == .away ? Neon.blue : AgentSidebarRowView.amberInk
        Button { run(press == .hide ? .webHide : press == .show || mark != .none ? .webShow : .web) } label: {
            Image(systemName: AgentMenuSymbol.web).font(Neon.font(11, weight: .medium)).foregroundStyle(colour)
                .frame(width: Self.width, height: sz(18))
                .overlay(alignment: .topTrailing) { if mark != .none { Circle().fill(colour).frame(width: side, height: side).padding(sz(1)) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// #2853: the address of a page of the person, or of a draft, as a text field of the window. Not typing it shows `text`;
/// typing, the whole address. What is typed is the person's until Return, Escape or a click elsewhere.
struct AgentWebAddressField: NSViewRepresentable {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let pages: AgentWebPages
    /// The draft's id, which its page keeps, so the field stays the same one through Return.
    let field: UUID
    let text: String
    /// Changes when the person asks for the keyboard here (AgentWebPages.askDraft).
    let asks: Int

    static let placeholder = "Type an address"

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> AgentWebAddressTextField {
        let f = AgentWebAddressTextField(string: text)
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.usesSingleLineMode = true
        f.lineBreakMode = .byTruncatingMiddle
        f.placeholderString = Self.placeholder
        f.setAccessibilityLabel("Address")
        f.delegate = context.coordinator
        f.whole = { [weak pages, field] in pages?.wholeAddress(field) ?? "" }
        f.wanted = { [weak pages, field] in pages?.takesKeys(field) == true }
        return f
    }

    func updateNSView(_ f: AgentWebAddressTextField, context: Context) {
        let c = context.coordinator, asked = c.parent.asks != asks
        c.parent = self
        f.font = NSFont.systemFont(ofSize: sz(11))
        f.textColor = NSColor(Neon.textPrimary)
        if f.currentEditor() == nil, f.stringValue != text { f.stringValue = text }
        if asked { f.claim() }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AgentWebAddressField
        /// How often the text changed: a page that loads takes the keyboard only from the text it was asked with.
        private var edits = 0
        init(_ parent: AgentWebAddressField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let f = note.object as? NSTextField else { return }
            edits += 1
            parent.pages.typed(f.stringValue, in: parent.field)
        }

        func controlTextDidEndEditing(_ note: Notification) {
            (note.object as? NSTextField)?.stringValue = parent.pages.shownAddress(parent.field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let was = edits
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.pages.submit(textView.string, in: parent.field) { [weak self, weak control] in
                    control?.currentEditor() != nil && self?.edits == was
                }
            case #selector(NSResponder.cancelOperation(_:)): parent.pages.escape(parent.field)
            // The next key view can be another pane's terminal.
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)): parent.pages.leave(parent.field)
            default: return false
            }
            return true
        }
    }
}

final class AgentWebAddressTextField: NSTextField {
    /// What is there to type over.
    var whole: () -> String = { "" }
    /// Whether the person asked for the keyboard here; asked once.
    var wanted: () -> Bool = { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        claim()
    }

    /// On the next turn: this can be the middle of an update.
    func claim() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, self.wanted(), self.currentEditor() == nil else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    override func becomeFirstResponder() -> Bool {
        stringValue = whole()
        return super.becomeFirstResponder()   // selects all
    }

    /// The first click selects all, as in a browser; the next ones place the caret.
    override func mouseDown(with event: NSEvent) {
        if currentEditor() == nil { window?.makeFirstResponder(self) } else { super.mouseDown(with: event) }
    }
}
