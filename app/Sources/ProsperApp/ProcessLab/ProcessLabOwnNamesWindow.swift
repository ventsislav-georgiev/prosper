import AppKit
import ProcessMemoryCore
import SwiftUI

/// #3443: from top to bottom: the acts, the filter, what could not be read of the file, the names, and why the chosen ones are greyed.
struct ProcessLabOwnNamesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var list: ProcessLabOwnNamesList
    @ObservedObject var own: ProcessLabOwnNames
    let showNew: () -> Void
    static let filterVoice = "Filter your names"
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 920 * scale, height: 480 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 640 * scale, height: 320 * scale) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                ProcessLabField(prompt: "Filter", voice: Self.filterVoice, text: list.filter, set: { [weak list] in list?.filter = $0 }, enter: { [weak list] in list?.focusTable?() },
                                escape: { [weak list] in list?.filter = "" }, made: { [weak list] in list?.filterField = .init($0) })
                    .frame(minWidth: sz(120))
                    .help("Shows the names with all these words in any column (\u{2318}F). Escape empties it.")
                Text(verbatim: list.count).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).fixedSize()
                ProcessButton(title: "New\u{2026}", action: showNew).help("Gives an address that you type a name (\u{2318}N)")
                ProcessButton(title: "Undo", isOn: list.undoTitle != nil) { [weak own] in Task { await own?.step(back: true) } }.help(list.undoTitle ?? "Nothing to undo").accessibilityLabel(list.undoTitle ?? "Undo")
                ProcessButton(title: "Redo", isOn: list.redoTitle != nil) { [weak own] in Task { await own?.step(back: false) } }.help(list.redoTitle ?? "Nothing to redo").accessibilityLabel(list.redoTitle ?? "Redo")
                ProcessButton(title: "Delete All", isOn: own.names.count > 0) { [weak list] in Task { await list?.deleteAll() } }.help("Deletes every name, also those the filter hides. Undo brings them back.")
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
            ProcessLabUnreadNames(own: own)
            border
            ProcessLabOwnNamesTableView(list: list, own: own, generation: liveTheme.generation)
                .overlay {
                    if let instead = list.instead {
                        Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
            if list.problem != nil || list.why != nil {
                border
                HStack(alignment: .firstTextBaseline, spacing: sz(8)) {
                    ProcessLabWrong(text: list.problem ?? list.why?.text ?? "").frame(maxWidth: .infinity, alignment: .leading)
                    if list.problem == nil, list.why?.help == .useItHere {
                        ProcessButton(title: "Use It Here") { [weak list] in Task { await list?.confirm() } }.help("Says that the probable place is right. The name then counts for the version that is loaded now.")
                    }
                }
                .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
            }
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }
}

/// The entries of the file that could not be read. #3454: to have seen them here is no answer; the save asks.
struct ProcessLabUnreadNames: View {
    @ObservedObject var own: ProcessLabOwnNames
    static let will = "The next save leaves them out.", asks = "You are asked before a save leaves them out."

    var body: some View {
        if let words = own.unreadWords {
            let lines = own.unreadLines()
            VStack(alignment: .leading, spacing: sz(2)) {
                ProcessLabWrong(text: "\(words) \(own.isUnreadSeen ? Self.will : Self.asks)")
                ForEach(Array(lines.prefix(3).enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).padding(.leading, sz(16))
                }
                if lines.count > 3 { Text(verbatim: "\u{2026}").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).padding(.leading, sz(16)) }
            }
            .help(lines.joined(separator: "\n"))
            .padding(.horizontal, sz(10)).padding(.vertical, sz(5)).frame(maxWidth: .infinity, alignment: .leading).background(Neon.card)
        }
    }
}

/// Undo and Redo of the window are those of the names, except while a text is typed.
final class ProcessLabNamesUndo: UndoManager {
    weak var own: ProcessLabOwnNames?
    var isTyping: () -> Bool = { false }

    override var canUndo: Bool { isTyping() ? super.canUndo : own?.names.undoAct != nil }
    override var canRedo: Bool { isTyping() ? super.canRedo : own?.names.redoAct != nil }
    override var undoActionName: String { isTyping() ? super.undoActionName : own?.names.undoAct.map { OwnNamesWords.act($0, locale: own?.locale ?? .current) } ?? "" }
    override var redoActionName: String { isTyping() ? super.redoActionName : own?.names.redoAct.map { OwnNamesWords.act($0, locale: own?.locale ?? .current) } ?? "" }
    override var undoMenuItemTitle: String { isTyping() ? super.undoMenuItemTitle : undoMenuTitle(forUndoActionName: undoActionName) }
    override var redoMenuItemTitle: String { isTyping() ? super.redoMenuItemTitle : redoMenuTitle(forUndoActionName: redoActionName) }
    override func undo() { if isTyping() { super.undo() } else { step(back: true) } }
    override func redo() { if isTyping() { super.redo() } else { step(back: false) } }
    private func step(back: Bool) {
        guard back ? canUndo : canRedo, let own else { return }
        Task { await own.step(back: back) }
    }
}

/// The window of the own names. The window of Process Lab opens it, holds it and closes it.
@MainActor
final class ProcessLabOwnNamesWindow: NSObject, NSWindowDelegate {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabOwnNamesWindow")
    static let title = "Names for Addresses", frameName = "ProsperProcessLabOwnNamesWindow"

    let list: ProcessLabOwnNamesList
    let undo = ProcessLabNamesUndo()
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = [], change: AnyObject?
    var onClose: () -> Void = {}

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var begin: (_ sheet: NSWindow, _ over: NSWindow) -> Void = { $1.beginSheet($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabOwnNamesWindow.frameName)
        if !window.setFrameUsingName(ProcessLabOwnNamesWindow.frameName) { window.centerOnScreen() }
    }

    init(_ list: ProcessLabOwnNamesList) { self.list = list }

    /// Opens the window, or brings the open one to the front.
    func show() {
        if let window { return present(window) }
        let window = build()
        rememberFrame(window)
        window.clampToContentMinSize()
        self.window = window
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor () -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in MainActor.assumeIsolated { run() } })
        }
        watch(NSWindow.didChangeOcclusionStateNotification) { [weak self] in self?.look() }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed() }
        change = list.own.$names.dropFirst().sink { [weak self] _ in DispatchQueue.main.async { self?.list.arrange() } }
        list.arrange()
        present(window)
        look()
    }

    func close() { window?.close() }

    private func look() { if let window { list.own.set(.names, isVisible: !isCovered(window)) } }

    private func closed() {
        guard let window else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        (observers, change) = ([], nil)
        list.own.set(.names, isVisible: false)
        self.window = nil
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
        onClose()
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undo }

    private func showNew() { if let window { begin(list.own.sheetForNew(), window) } }

    /// Those that work wherever the keys are in the window.
    func key(_ event: NSEvent) -> Bool {
        if ProcessNSTableView.isCommand("f", event) {
            if let field = list.filterField?.view { window?.makeFirstResponder(field) }
            return true
        }
        guard ProcessNSTableView.isCommand("n", event) else { return false }
        if !event.isARepeat { showNew() }
        return true
    }

    private func build() -> NSWindow {
        // keepsViews: a new theme or size leaves the table, its selection and its place alone.
        let list = list
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabOwnNamesView(list: list, own: list.own, showNew: { [weak self] in self?.showNew() }) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak self] in self?.key($0) ?? false }
        window.title = Self.title           // never a name
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = Self.themedIdentifier
        window.delegate = self
        undo.own = list.own
        undo.isTyping = { [weak window] in window?.firstResponder is NSTextView }
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabOwnNamesView.usualSize(scale: s))
        window.contentMinSize = ProcessLabOwnNamesView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}
