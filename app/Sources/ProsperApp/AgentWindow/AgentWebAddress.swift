import AppKit
import ProsperDCH
import SwiftUI

/// #2853: the globe in the header of a session's pane; there with the menu's Open Browser Pane, and it runs the same.
/// #3352: with a dot while Claude uses a page of the session that is in no pane on screen; the press then brings that pane back.
struct AgentWebButton: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var holder = AgentWebPages.shared.holder
    @Environment(\.agentPaneID) private var pane
    @Environment(\.agentPaneModel) private var model
    let open: () -> Void

    static let help = "Open a browser pane"
    static let awayHelp = "Claude is using a page you do not see"
    static var width: CGFloat { sz(22) }

    static func of(_ panes: [AgentWindowMenuEntry], _ run: @escaping (AgentPaneVerb) -> Void) -> AgentWebButton? {
        panes.contains { if case .pane(_, _, .web) = $0 { true } else { false } } ? AgentWebButton { run(.web) } : nil
    }

    /// The session of the pane, while the mark is on.
    private var away: (key: AgentSessionKey, pane: UUID, model: AgentWindowModel)? {
        guard !holder.away.isEmpty, let pane, let model, case let .session(dir, name)? = model.layout.panes.first(where: { $0.id == pane })?.target else { return nil }
        let key = AgentSessionKey(dir: dir, name: name)
        return holder.away.contains(key) ? (key, pane, model) : nil
    }

    var body: some View {
        let away = away, help = away == nil ? Self.help : Self.awayHelp
        Button { if let away { AgentWebPages.shared.bringBack(away.key, in: away.model, from: away.pane) } else { open() } } label: {
            Image(systemName: AgentMenuSymbol.web).font(Neon.font(11, weight: .medium)).foregroundStyle(away == nil ? Neon.textSecondary : Neon.blue)
                .frame(width: Self.width, height: sz(18))
                .overlay(alignment: .topTrailing) { if away != nil { Circle().fill(Neon.blue).frame(width: sz(5), height: sz(5)).padding(sz(2)) } }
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
