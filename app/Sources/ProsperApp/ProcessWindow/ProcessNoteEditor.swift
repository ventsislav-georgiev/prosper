import AppKit
import Combine
import StatsCore
import SwiftUI

/// #3095: the comment in the window of one program. The text lives here while it is not saved, also while another page is on
/// screen. Saved on leaving the field, on Command-S, on another page, when the window closes and when Prosper quits.
@MainActor
final class ProcessNoteEditor: ObservableObject {
    static let noPath = "macOS does not tell this program's file, so there is nothing a comment could be kept for."
    static let kept = "The arguments are kept with the comment, in a file on this Mac. They can hold passwords."
    static let noArguments = "Not possible: macOS does not tell the arguments of this program."
    static let longArguments = "Not possible: the arguments of this program are too long to be kept."
    static let taken = "Not saved: there already is a comment for this program with any arguments. Empty that one first."
    static let onceMore = " Close the window once more to give the text up."
    /// #3169
    static let onceMoreCut = " Close the window once more to keep only its beginning."
    static let elsewhere = "This comment was changed elsewhere meanwhile. Yours takes its place when it is saved; Revert shows the other one."

    typealias Ask = @MainActor () async -> ProcessDetailAnswer<ProcessArguments>

    @Published private(set) var text = ""
    @Published private(set) var isOnly = false
    @Published private(set) var message: String?
    /// The arguments are being read: which entry is meant is not known yet, or a tick waits.
    @Published private(set) var isAsking = false
    @Published private(set) var path: String?

    let store: ProcessNoteStore
    private let ask: Ask
    /// What stands in the store for this program.
    private var saved: ProcessNote?
    private var arguments: [String]?
    /// Another program since (exec), while the text of the one before could not be saved.
    private var next: String??
    private var isWarned = false, isStopped = false
    private var round = 0
    private var watches: [AnyCancellable] = []
    /// #3169: another text came while this one is typed. It is said until the text is saved or reverted.
    private var isOther = false
    /// #3169: a text that an input method still composes is taken as it stands. The field sets it.
    var settle: (() -> Void)?

    init(store: ProcessNoteStore, path: String?, quitting: NotificationCenter = .default, ask: @escaping Ask) {
        (self.store, self.path, self.ask) = (store, path, ask)
        store.changes.sink { [weak self] in MainActor.assumeIsolated { self?.look() } }.store(in: &watches)
        quitting.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.keepWhatFits() } }.store(in: &watches)
        look()
    }

    /// #3169: also with the old text typed again while another one is kept: it takes the other's place, and Revert is there.
    var isDirty: Bool { isOther || text != (saved?.comment ?? "") || isOnly != (saved?.key.arguments != nil) }
    /// Nothing can be typed before it is known which entry it belongs to.
    var canType: Bool { path != nil && !(isAsking && saved == nil && text.isEmpty) }

    /// Nothing is refused: what is too much stays in the field, and the line under it counts it (#3169).
    func type(_ new: String) {
        guard new != text, !isStopped else { return }
        text = new
        (message, isWarned) = (said(ProcessNoteStore.tooMany(new)), false)
    }

    func tick(_ on: Bool) {
        guard path != nil, !isAsking, !isStopped else { return }
        (message, isWarned) = (said(nil), false)
        guard on else { return isOnly = false }
        if arguments != nil { return isOnly = true }
        read { [weak self] why in
            guard let self else { return }
            if let why { message = said(why) } else { isOnly = true }
        }
    }

    func revert() {
        settle?()
        (message, isWarned, isOther) = (nil, false, false)
        showSaved()
        follow()
        look()              // what others wrote meanwhile
    }

    private func showSaved() { (text, isOnly) = (saved?.comment ?? "", saved?.key.arguments != nil) }

    /// false: not saved; the text stays, and `message` says why.
    @discardableResult
    func save() -> Bool {
        settle?()
        guard isDirty, let path else { return true }
        let comment = text.contains { !$0.isWhitespace } ? text : ""
        guard comment.count <= ProcessNoteStore.mostCharacters else { return fail(ProcessNoteStore.tooLong(comment.count)) }
        // One character can be made of any number of signs.
        guard comment.utf8.count <= ProcessNoteStore.mostCharacters * 16 else { return fail(ProcessNoteStore.tooMuch) }
        let key = ProcessNote.Key(path: path, arguments: isOnly ? arguments : nil), old = saved
        let why = store.change { notes in
            var new = notes.note(key) ?? ProcessNote(key)
            if let old, old.key != key, var from = notes.note(old.key) {
                if key.arguments == nil {
                    // Back to any arguments: the entry with them goes, and its colour comes along.
                    if !new.comment.isEmpty { return Self.taken }
                    new.highlight = new.highlight ?? from.highlight
                    new.isCollapsed = new.isCollapsed || from.isCollapsed
                    notes.remove(from.key)
                } else {
                    // The comment moves; the colour stays for the others too, and this one looks as before.
                    if notes.note(key) == nil { (new.highlight, new.isCollapsed) = (from.highlight, from.isCollapsed) }
                    from.comment = ""
                    notes.set(from)
                }
            }
            new.comment = comment
            notes.set(new)
            return nil
        }
        if let why { return fail(why) }
        saved = store.notes.note(key)
        showSaved()
        (message, isWarned, isOther) = (nil, false, false)
        follow()
        return true
    }

    /// #3169: the last moment of the text, when nobody reads a message any more: of one that is too long the beginning is kept.
    private func keepWhatFits() {
        guard !save(), ProcessNoteStore.tooMany(text) != nil else { return }
        let beginning = ProcessNoteStore.fitting(text)
        guard beginning.contains(where: { !$0.isWhitespace }) else { return }       // it would take away the comment that is kept
        text = beginning
        save()
    }

    /// Before the window closes. A text that cannot be saved keeps it open once, so that the person sees why.
    func mayClose() -> Bool {
        if save() || isWarned { return true }
        isWarned = true
        message = (message ?? "") + (ProcessNoteStore.tooMany(text) == nil ? Self.onceMore : Self.onceMoreCut)
        return false
    }

    /// The process runs another program now. The text belongs to the one before.
    func move(to new: String?) {
        guard new != path || next != nil else { return }
        next = .some(new)
        if save() { follow() }
    }

    func stop() {
        guard !isStopped else { return }
        keepWhatFits()
        isStopped = true
        (watches, settle) = ([], nil)
        (text, arguments, saved) = ("", nil, nil)
    }

    private func fail(_ why: String) -> Bool {
        if let line = said(why), message?.hasPrefix(line) != true { message = line }
        return false
    }

    /// The line under the field.
    private func said(_ why: String?) -> String? {
        let all = [isOther ? Self.elsewhere : nil, why].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: " ")
    }

    private func follow() {
        guard let new = next else { return }
        next = nil
        guard new != path else { return }
        round += 1
        (path, arguments, saved, text, isOnly, isAsking, message, isOther) = (new, nil, nil, "", false, false, nil, false)
        look()
    }

    /// What the store has now. A text that is not saved is left alone, and it is said when another one came meanwhile (#3169).
    private func look() {
        guard !isStopped, let path else { return }
        guard !isDirty else {
            let now = store.notes.note(saved?.key ?? .init(path: path, arguments: isOnly ? arguments : nil))?.comment ?? ""
            let other = now != saved?.comment ?? "" && now != text
            if other != isOther {
                isOther = other
                message = said(ProcessNoteStore.tooMany(text))
            }
            return
        }
        if arguments == nil, store.notes.needsArguments(path) {
            guard !isAsking else { return }
            read { [weak self] _ in if let self, !isDirty { take() } }
        } else {
            take()
        }
    }

    private func take() {
        saved = path.flatMap { store.notes.match($0, arguments) }
        showSaved()
    }

    private func read(_ then: @escaping @MainActor (_ why: String?) -> Void) {
        isAsking = true
        let round = round, ask = ask
        Task { [weak self] in
            let answer = await ask()
            guard let self, !isStopped, round == self.round else { return }     // closed, or another program since
            isAsking = false
            guard let found = answer.value, !found.isCut else { return then(Self.noArguments) }
            guard found.list.reduce(0, { $0 + $1.utf8.count + 1 }) <= ProcessNoteStore.mostArgumentBytes else { return then(Self.longArguments) }
            arguments = found.list
            then(nil)
        }
    }
}

/// The last group of the page General.
struct ProcessNoteGroup: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var editor: ProcessNoteEditor
    @ObservedObject var store: ProcessNoteStore

    init(editor: ProcessNoteEditor) {
        self.editor = editor
        store = editor.store
    }

    var body: some View {
        ProcessFramedGroup(title: "Comment") {
            if editor.path == nil {
                line(ProcessNoteEditor.noPath)
            } else {
                ProcessNoteBox(editor: editor, height: 72) { [weak editor] in editor?.save() }
                HStack(spacing: sz(8)) {
                    Toggle(isOn: Binding(get: { editor.isOnly }, set: { editor.tick($0) })) {
                        Text("Only with these arguments").font(Neon.font(11)).foregroundStyle(Neon.textPrimary)
                    }
                    .toggleStyle(.checkbox).disabled(editor.isAsking)
                    .help("Off: the comment is for this program's file, whatever its arguments are")
                    Spacer(minLength: 0)
                    if editor.isDirty {
                        ProcessSmallButton(title: "Revert", hint: "Back to the comment as it was saved", isOn: true) { editor.revert() }
                    }
                }
                .frame(height: sz(20))
                if editor.isOnly { line(ProcessNoteEditor.kept) }
            }
            if let message = editor.message { line(message, isStrong: true) }
            if let problem = store.problem { line(problem, isStrong: true) }
        }
    }

    private func line(_ text: String, isStrong: Bool = false) -> some View {
        Text(verbatim: text).font(Neon.font(11)).foregroundStyle(isStrong ? Neon.textPrimary : Neon.textSecondary)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The field with its frame.
struct ProcessNoteBox: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var editor: ProcessNoteEditor
    let height: CGFloat
    let onLeave: () -> Void

    var body: some View {
        ProcessNoteField(text: editor.text, canType: editor.canType, generation: liveTheme.generation, onType: { [weak editor] in editor?.type($0) },
                         onLeave: onLeave, onMake: { [weak editor] view in editor?.settle = { [weak view] in view?.settle() } })
            .frame(height: sz(height))
            .background(Rectangle().fill(Neon.card))
            .overlay(Rectangle().strokeBorder(Neon.stroke, lineWidth: 1))
    }
}

/// Several lines of plain text: nothing in it becomes a link or another sign. Tab goes on to the next control.
struct ProcessNoteField: NSViewRepresentable {
    let text: String, canType: Bool
    let generation: Int
    let onType: (String) -> Void, onLeave: () -> Void, onMake: (ProcessNoteTextView) -> Void

    final class Coordinator: NSObject, NSTextViewDelegate {
        var onType: (String) -> Void = { _ in }
        func textDidChange(_ note: Notification) { if let view = note.object as? NSTextView { onType(view.string) } }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        // Not TextKit 2: there macOS tells nobody that Undo has changed the text.
        let scroll = NSScrollView(), view = ProcessNoteTextView(usingTextLayoutManager: false)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textContainerInset = NSSize(width: 0, height: 3)
        view.setAccessibilityLabel("Comment")
        view.delegate = context.coordinator
        onMake(view)
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? ProcessNoteTextView else { return }
        context.coordinator.onType = onType
        view.onLeave = onLeave
        view.isEditable = canType
        view.font = .systemFont(ofSize: sz(12))
        view.textColor = NSColor(Neon.textPrimary)
        view.insertionPointColor = NSColor(Neon.textPrimary)
        // What an input method still composes is not the model's yet.
        if view.string != text, !view.hasMarkedText() {
            view.string = text
            if let storage = view.textStorage { view.undoManager?.removeAllActions(withTarget: storage) }
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.onType = { _ in }
        let view = scroll.documentView as? ProcessNoteTextView
        view?.onLeave = {}
        view?.string = ""
    }
}

final class ProcessNoteTextView: NSTextView {
    var onLeave: () -> Void = {}

    /// #3169: what an input method still composes stays as it stands, and the input method forgets it.
    func settle() {
        guard hasMarkedText() else { return }
        unmarkText()
        if window?.isKeyWindow == true { inputContext?.discardMarkedText() }        // it composes for the window with the keys only
        didChangeText()
    }

    override func resignFirstResponder() -> Bool {
        settle()
        let isLeft = super.resignFirstResponder()
        if isLeft { onLeave() }
        return isLeft
    }

    /// What can be undone belongs to the window and outlives this view; macOS throws when the text it names is gone.
    override func viewWillMove(toWindow new: NSWindow?) {
        if new !== window, let textStorage { undoManager?.removeAllActions(withTarget: textStorage) }
        super.viewWillMove(toWindow: new)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard ProcessNSTableView.isCommand("s", event) else { return super.performKeyEquivalent(with: event) }
        if !event.isARepeat { onLeave() }
        return true
    }

    // #3169: an input method that is still composing has had the key first, and it is not for the window.
    override func insertTab(_ sender: Any?) { if !hasMarkedText() { window?.selectNextKeyView(self) } }
    override func insertBacktab(_ sender: Any?) { if !hasMarkedText() { window?.selectPreviousKeyView(self) } }
}
