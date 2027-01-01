import AppKit
import Combine
import ProcessMemoryCore
import SwiftUI

/// #3443: what is typed for a new name, or for the one an address has already. Return keeps it, Escape does not.
@MainActor
final class ProcessLabNameForm: ObservableObject {
    @Published var name: String { didSet { if name != oldValue { refusal = nil } } }
    @Published var address: String { didSet { if address != oldValue { refusal = nil } } }
    @Published var note: String { didSet { if note != oldValue { refusal = nil } } }
    @Published private(set) var refusal: String?
    @Published private(set) var isKeeping = false
    /// The address of the row it began at; nil: it is typed.
    let fixed: UInt64?
    /// #3529: the program that was open then, by its number and its start: an address means nothing in another one. Nil: none was.
    private let run: OwnNameRun?
    /// This address has a name: it is changed.
    let known: OwnNameID?
    /// #3504: it was opened to write a note: the name can stay empty, and with no note and no name nothing is left.
    let isForNote: Bool
    /// What the place means for it.
    @Published private(set) var about: String?
    private let hadNote: Bool
    private var watch: AnyCancellable?
    var onClose: () -> Void = {}
    private let own: ProcessLabOwnNames

    init(_ own: ProcessLabOwnNames, at fixed: UInt64? = nil, wish: String = "", isForNote: Bool = false) {
        (self.own, self.fixed, self.isForNote, run) = (own, fixed, isForNote, own.program)
        known = fixed.flatMap { isForNote ? own.names.noteID(at: $0) : own.names.names(at: $0).first }
        let old = known.flatMap { own.names[$0] }
        name = old?.name ?? (isForNote ? "" : fixed.map { own.proposal(for: $0, wish) } ?? "")
        note = old?.note ?? ""
        address = ""
        hadNote = !OwnName.isBlank(old?.note ?? "")
        about = about(own.names)
        // The files of the program can come while the sheet is open.
        watch = own.$names.dropFirst().sink { [weak self] names in
            guard let self, case let new = about(names), new != about else { return }
            about = new
        }
    }

    static let onlyThisRun = "This run only: it goes when the program starts anew, and no file keeps it."
    private func about(_ names: OwnNames) -> String? {
        let mark = known.flatMap { names[$0]?.place.mark } ?? fixed.flatMap { names.mark(at: $0) }
        return mark == .thisRun ? Self.onlyThisRun : nil
    }

    var title: String { isForNote ? (hadNote ? "Edit Note" : "Write a Note") : known == nil ? "New Name" : "Change Name" }
    /// While typing: what the rule has against the name, else how it has to be typed later.
    var hint: (text: String, isWrong: Bool)? {
        if let refusal { return (refusal, true) }
        guard !name.isEmpty, !(OwnName.isBlank(name) && (isForNote || !OwnName.isBlank(note))) else { return nil }
        do throws(OwnNameRefusal) {
            let rule = try OwnNameRule(name)
            if let other = own.names.id(of: rule.name), other != known { throw .taken }
            return OwnNamesWords.hint(rule).map { ($0, false) }
        } catch { return (OwnNamesWords.refusal(error, locale: own.locale), true) }
    }

    /// Only then the program is asked for its files, without which no place can be told.
    func isSeen(_ isSeen: Bool) { own.set(.sheet, isVisible: isSeen) }

    func keep() async {
        guard !isKeeping else { return }
        let isEmpty = OwnName.isBlank(name) && OwnName.isBlank(note)
        if isForNote, isEmpty, known == nil { return onClose() }
        isKeeping = true
        let why: OwnNameRefusal? = if let known, isForNote, isEmpty { await own.delete([known], in: run) }
            else if let known { await own.change(known, name: name, note: note, in: run) }
            else if let fixed { await own.add(name, at: fixed, note: note, in: run) }
            else { await own.add(name, at: address, note: note, in: run) }
        isKeeping = false
        if let why { refusal = OwnNamesWords.refusal(why, locale: own.locale) } else { onClose() }
    }
}

struct ProcessLabNameFormView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var form: ProcessLabNameForm
    nonisolated static func size(scale: CGFloat) -> NSSize { NSSize(width: 440 * scale, height: 290 * scale) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(8)) {
            Text(form.title).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary)
            ProcessLabLabelled("Name") {
                field("Name", form.name, isFirst: !form.isForNote) { [weak form] in form?.name = $0 }
            }
            ProcessLabLabelled("Address") {
                if let fixed = form.fixed {
                    Text(verbatim: PlaceText.hex(fixed)).monospacedDigit().font(Neon.font(12)).foregroundStyle(Neon.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
                } else { field("Address", form.address) { [weak form] in form?.address = $0 } }
            }
            ProcessLabLabelled("Note") {
                ProcessLabNoteText(form: form, generation: liveTheme.generation).frame(maxWidth: .infinity).frame(height: sz(78))
                    .clipShape(RoundedRectangle(cornerRadius: sz(4))).overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
                    .help("Option-Return begins a new line")
            }
            Group {
                if let hint = form.hint, hint.isWrong { ProcessLabWrong(text: hint.text) } else {
                    Text(verbatim: form.hint?.text ?? form.about ?? (form.fixed == nil ? AddressWords.hint : "")).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, sz(ProcessLabPanelView.labels) + sz(8))
            Spacer(minLength: 0)
            HStack(spacing: sz(8)) {
                Spacer()
                ProcessButton(title: "Cancel") { [weak form] in form?.onClose() }.help("Keeps nothing (Escape)")
                ProcessButton(title: form.isForNote ? "Keep Note" : "Keep Name", isOn: !form.isKeeping) { [weak form] in Task { await form?.keep() } }
                    .help(form.isForNote ? "Keeps the note; an empty one is deleted (Return)" : "Gives this address this name (Return)")
            }
        }
        .padding(sz(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    private func field(_ voice: String, _ text: String, isFirst: Bool = false, set: @escaping (String) -> Void) -> some View {
        ProcessLabField(prompt: "", voice: voice, text: text, set: set, enter: { [weak form] in Task { await form?.keep() } }, escape: { [weak form] in form?.onClose() },
                        // A moment later: while it is made it is in no window.
                        made: { made in if isFirst { DispatchQueue.main.async { [weak made] in made?.window?.makeFirstResponder(made) } } })
    }
}

/// #3504: a note can have lines. Return keeps, Option-Return begins a line, Tab goes on. Plain text: nothing in it can be clicked.
struct ProcessLabNoteText: NSViewRepresentable {
    let form: ProcessLabNameForm, generation: Int

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let undo = UndoManager()
        weak var form: ProcessLabNameForm?
        func undoManager(for view: NSTextView) -> UndoManager? { undo }
        func textDidChange(_ notification: Notification) { if let view = notification.object as? NSTextView { form?.note = view.string } }

        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)):
                let form = form
                Task { await form?.keep() }
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)): view.insertText("\n", replacementRange: view.selectedRange())
            case #selector(NSResponder.insertTab(_:)): view.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): view.window?.selectPreviousKeyView(nil)
            case #selector(NSResponder.cancelOperation(_:)): form?.onClose()
            default: return false
            }
            return true
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        context.coordinator.form = form
        ProcessLabNotesText.plain(view)
        view.setAccessibilityLabel("Note")
        view.string = form.note
        view.delegate = context.coordinator
        look(view)
        // A moment later: while it is made it is in no window.
        if form.isForNote {
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                view.window?.makeFirstResponder(view)
                view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
            }
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) { (scroll.documentView as? NSTextView).map(look) }

    private func look(_ view: NSTextView) {
        view.font = .systemFont(ofSize: sz(12))
        (view.textColor, view.insertionPointColor, view.backgroundColor) = (NSColor(Neon.textPrimary), NSColor(Neon.textPrimary), NSColor(Neon.cardHi))
    }
}

/// The sheet of the form, for each window that has rows with an address.
final class ProcessLabNameWindow: NSWindow {
    let form: ProcessLabNameForm

    init(_ form: ProcessLabNameForm) {
        self.form = form
        super.init(contentRect: NSRect(origin: .zero, size: ProcessLabNameFormView.size(scale: ThemeRuntime.scale)), styleMask: [.titled], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isRestorable = false            // it holds a name and an address
        isExcludedFromWindowsMenu = true
        title = form.title
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabNameFormView(form: form) })
        hosting.sizingOptions = []
        contentViewController = hosting
        setContentSize(ProcessLabNameFormView.size(scale: ThemeRuntime.scale))
        form.onClose = { [weak self] in self?.leave() }
        form.isSeen(true)
    }

    override func cancelOperation(_ sender: Any?) { leave() }
    private func leave() {
        form.isSeen(false)
        if let sheetParent { sheetParent.endSheet(self) }
        orderOut(nil)
    }
}

extension ProcessLabOwnNames {
    /// "Name This Address…" of a row.
    func sheet(for address: UInt64, _ wish: String) -> NSWindow { ProcessLabNameWindow(ProcessLabNameForm(self, at: address, wish: wish)) }
    /// #3504: "Write a Note…" of a line.
    func noteSheet(for address: UInt64) -> NSWindow { ProcessLabNameWindow(ProcessLabNameForm(self, at: address, isForNote: true)) }
    func sheetForNew() -> NSWindow { ProcessLabNameWindow(ProcessLabNameForm(self)) }
}

/// The entry in the menus of the tables. `address` nil: not one row, or one without an address.
@MainActor
func processLabNameItem(_ address: UInt64?, isOn: Bool = true, run: @escaping (UInt64) -> Void) -> NSMenuItem {
    let item = ProcessMenuItem(title: "Name This Address\u{2026}") { if let address { run(address) } }
    item.isEnabled = address != nil && isOn
    item.toolTip = item.isEnabled ? "Gives this address a name of your own" : "Select one row with an address"
    return item
}
