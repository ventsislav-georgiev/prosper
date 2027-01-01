import AppKit
import SwiftUI

/// #3525: from top to bottom: what to look for and where, the instructions found, and what became of it.
struct ProcessLabCodeFindView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLabCodeFind
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 640 * scale, height: 380 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 460 * scale, height: 260 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(6)) {
                ProcessLabCodeFindText(model: model, generation: liveTheme.generation).frame(maxWidth: .infinity).frame(height: sz(58))
                    .clipShape(RoundedRectangle(cornerRadius: sz(4))).overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
                    .help(Text(verbatim: ProcessLabCodeFind.hint + "\nReturn finds, Option-Return begins a new line."))
                HStack(spacing: sz(8)) {
                    Picker("", selection: $model.place) { ForEach(ProcessLabCodeFind.Place.allCases, id: \.self) { Text($0.title).tag($0) } }
                        .pickerStyle(.segmented).labelsHidden().fixedSize().accessibilityLabel("Where to look")
                        .help("The code of the library the code window stands in, or from the top of its view to the end of the region. Code of no library: its region.")
                    Spacer(minLength: 0)
                    if model.isRunning {
                        ProcessButton(title: "Stop") { [weak model] in model?.stop() }.help("Ends the search and keeps what was found (Escape)")
                    } else {
                        ProcessButton(title: "Find", isOn: !model.isOver) { [weak model] in model?.find() }.help("Looks for it (Return)")
                    }
                }
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(8)).background(Neon.card)
            Rectangle().fill(Neon.stroke).frame(height: 1)
            ProcessLabRowsView(source: model, turn: model.rowsTurn, generation: liveTheme.generation, more: model.rowsMore)
                .overlay {
                    if let instead = model.instead {
                        Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
            if let words = model.words { line(words) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(SettingsBackground())
    }

    private func line(_ words: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
            Group {
                if model.isWrong { ProcessLabWrong(text: words) } else {
                    Text(verbatim: words).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: words))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: model.countWords).monospacedDigit().font(Neon.font(11, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
        }.padding(.horizontal, sz(10)).padding(.vertical, sz(5)).background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}

/// Return finds, Option-Return begins a line, Tab goes on.
struct ProcessLabCodeFindText: NSViewRepresentable {
    let model: ProcessLabCodeFind, generation: Int
    static let voice = "Instructions to find, one in each line"

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let undo = UndoManager()
        weak var model: ProcessLabCodeFind?
        func undoManager(for view: NSTextView) -> UndoManager? { undo }
        func textDidChange(_ notification: Notification) { if let view = notification.object as? NSTextView { model?.text = view.string } }

        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)): model?.find()
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), #selector(NSResponder.insertLineBreak(_:)): view.insertText("\n", replacementRange: view.selectedRange())
            case #selector(NSResponder.insertTab(_:)): view.window?.selectNextKeyView(nil)
            case #selector(NSResponder.insertBacktab(_:)): view.window?.selectPreviousKeyView(nil)
            case #selector(NSResponder.cancelOperation(_:)): model?.stop()
            default: return false
            }
            return true
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        context.coordinator.model = model
        ProcessLabNotesText.plain(view)
        (view.isContinuousSpellCheckingEnabled, view.isAutomaticSpellingCorrectionEnabled) = (false, false)
        view.setAccessibilityLabel(Self.voice)
        view.string = model.text
        view.delegate = context.coordinator
        model.field = view
        look(view)
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) { (scroll.documentView as? NSTextView).map(look) }

    private func look(_ view: NSTextView) {
        view.font = .monospacedSystemFont(ofSize: sz(12), weight: .regular)
        (view.textColor, view.insertionPointColor, view.backgroundColor) = (NSColor(Neon.textPrimary), NSColor(Neon.textPrimary), NSColor(Neon.cardHi))
    }
}

/// #3525: the small window beside that of the code, which opens it, holds it and closes it. It stays while one goes from hit to hit.
@MainActor
final class ProcessLabCodeFindWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabCodeFindWindow")
    static let frameName = "ProsperProcessLabCodeFindWindow"

    let model: ProcessLabCodeFind
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = []
    var onClose: () -> Void = {}

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabCodeFindWindow.frameName)
        if !window.setFrameUsingName(ProcessLabCodeFindWindow.frameName) { window.centerOnScreen() }
    }

    init(_ model: ProcessLabCodeFind) { self.model = model }

    /// Opens the window, or brings the open one to the front. The text has the keys.
    func show() {
        if let window {
            present(window)
            return focus()
        }
        let window = Self.build(model)
        rememberFrame(window)
        window.clampToContentMinSize()
        self.window = window
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor () -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in MainActor.assumeIsolated { run() } })
        }
        watch(NSWindow.didChangeOcclusionStateNotification) { [weak self] in self?.look() }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed() }
        present(window)
        look()
        // A moment later: while it is made it is in no window.
        DispatchQueue.main.async { [weak self] in self?.focus() }
    }

    func close() { window?.close() }

    private func look() { if let window { model.isVisible = !isCovered(window) } }
    private func focus() { Self.focus(model) }
    private static func focus(_ model: ProcessLabCodeFind) {
        guard let view = model.field as? NSTextView else { return }
        view.window?.makeFirstResponder(view)
        view.selectAll(nil)
    }

    private func closed() {
        guard let window else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        model.clear()
        self.window = nil
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
        onClose()
    }

    static func build(_ model: ProcessLabCodeFind) -> NSWindow {
        // keepsViews: a new theme or size leaves the text, the rows and their place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabCodeFindView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak model] event in
            guard let model else { return false }
            guard ProcessNSTableView.isCommand("f", event) else { return model.key(event) }
            if !event.isARepeat { focus(model) }
            return true
        }
        window.onEscape = { [weak model] in model?.stop() }
        window.title = ProcessLabCodeFind.title         // never a text of the program
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        window.isExcludedFromWindowsMenu = true
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabCodeFindView.usualSize(scale: s))
        window.contentMinSize = ProcessLabCodeFindView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}
