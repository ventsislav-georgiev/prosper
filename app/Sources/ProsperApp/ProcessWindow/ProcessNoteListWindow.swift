import AppKit
import Combine
import ProsperEngineKernel
import StatsCore
import SwiftUI

/// #3169: the window "Comments and Highlights", one at a time. It exists only while the Process Inspector's extension is on, and
/// stays when the main window closes.
@MainActor
final class ProcessNoteWindow {
    static let title = "Comments and Highlights"
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.commentsAndHighlightsWindow")
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 860 * scale, height: 460 * scale) }
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 520 * scale, height: 300 * scale) }
    private static let frameName = "ProsperCommentsAndHighlightsWindow"

    var extLive = false { didSet { if !extLive { window?.close() } } }
    private(set) var window: ProcessNoteNSWindow?
    private(set) var model: ProcessNoteList?
    /// Selects a program in the main window, opened if need be. The answer: why not, or nil; what comes later goes to the closure.
    var goToProgram: (Int32, @escaping (String) -> Void) -> String? = { _, _ in "the main window is not there" }
    /// #3183: why Always in Background does not work now, or nil.
    var trouble = Just<String?>(nil).eraseToAnyPublisher()
    private var observers: [NSObjectProtocol] = []

    // Seams: a row orders no window front and touches no saved frame. Until `goLive` nothing of this Mac is read.
    var makeModel: () -> ProcessNoteList = { ProcessNoteList(store: .live) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessNoteWindow.frameName)
        if !window.setFrameUsingName(ProcessNoteWindow.frameName) { window.centerOnScreen() }
    }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }

    /// The app's own: the person's entries, the programs of this Mac and the Finder.
    func goLive() {
        makeModel = {
            let details = ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }
            let model = ProcessNoteList(store: .live, layout: Preferences.processInspectorList("notes"), keep: { Preferences.keepProcessInspectorList("notes", $0) }, read: {
                await ProcessDetailWork.kernel {
                    var table = ProcessTable()
                    return table.read()
                }
            }, arguments: details.arguments)
            model.list.sets.use(.live("notes"))         // #3238
            model.reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
            model.announce = {
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.low.rawValue])
            }
            return model
        }
    }

    /// Opens the window or brings the open one to the front. false: the extension is off, nothing is built.
    @discardableResult
    func open() -> Bool {
        guard extLive else { return false }
        if let window {
            present(window)
            return true
        }
        let model = makeModel()
        model.goToProgram = { [weak self] in self?.goToProgram($0, $1) }
        model.follow(trouble: trouble)
        let window = Self.build(model)
        rememberFrame(window)
        window.clampToContentMinSize()
        window.keep(onTop: isOnTop())
        (self.window, self.model) = (window, model)
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor (NSWindow) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { run(window) } }
            })
        }
        watch(NSWindow.didBecomeKeyNotification) { [weak self] _ in self?.model?.readPrograms() }
        watch(NSWindow.didResignKeyNotification) { [weak self] _ in self?.model?.show(arguments: false) }      // #3171
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed($0) }
        model.readPrograms()
        present(window)
        return true
    }

    /// Keep on Top was turned on or off in the main window.
    func follow(onTop: Bool) { window?.keep(onTop: onTop) }

    private func closed(_ window: NSWindow) {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        model?.stop()
        (self.window, model) = (nil, nil)
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ProcessNoteList) -> ProcessNoteNSWindow {
        // keepsViews: a new theme or size leaves the list, its selection and its place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessNoteListView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessNoteNSWindow(contentViewController: hosting)
        window.isAsking = { [weak model] in model.map { $0.list.sets.panel != nil } ?? false }       // #3238
        window.onEscape = { [weak model] in model?.list.clearFilter() ?? false }
        window.onUndo = { [weak model] in model?.undo() ?? false }
        window.mayClose = { [weak model] in model?.mayClose() ?? true }            // #3171
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(usualSize(scale: s))
        window.contentMinSize = contentMinSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        return window
    }
}

/// The keys of a program's own window, and Command-Z. In the filter that is for what was typed there.
final class ProcessNoteNSWindow: ProcessDetailNSWindow {
    /// false: there was nothing to take back.
    var onUndo: () -> Bool = { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ProcessNSTableView.isCommand("z", event), !(firstResponder is NSText), event.isARepeat || onUndo() { return true }
        return super.performKeyEquivalent(with: event)
    }
}

struct ProcessNoteListView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessNoteList
    @ObservedObject var store: ProcessNoteStore

    init(model: ProcessNoteList) {
        self.model = model
        store = model.store
    }

    var body: some View {
        VStack(spacing: 0) {
            ProcessNoteSplit(model: model)
            if let problem = store.problem { line(problem) }
            if let trouble = model.trouble { line(trouble) }
            if let said = model.said { line(said) }
            if let undo = model.undoLine {
                line(undo, canUndo: true)
            }
        }
        .overlay { ProcessSetLayers(lists: [model.list]) }
        .background(SettingsBackground())
    }

    private func line(_ text: String, canUndo: Bool = false) -> some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(text)
            if canUndo { ProcessSmallButton(title: "Undo", hint: "Brings back what was removed last (\u{2318}Z)", isOn: true) { [weak model] in model?.undo() } }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, sz(8)).padding(.vertical, sz(3)).frame(maxWidth: .infinity, minHeight: sz(24), alignment: .leading)
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
