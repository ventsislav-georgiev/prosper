import AppKit
import StatsCore
import SwiftUI

/// #3430: the window "Process Log", one at a time. It exists only while the Process Inspector's extension is on, and stays when
/// the main window closes.
@MainActor
final class ProcessLogWindow {
    static let title = "Process Log"
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLogWindow")
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 1_020 * scale, height: 480 * scale) }
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 520 * scale, height: 300 * scale) }
    private static let frameName = "ProsperProcessLogWindow"

    let book: ProcessLogBook
    init(_ book: ProcessLogBook = ProcessLogBook()) { self.book = book }

    var extLive = false {
        didSet {
            if extLive { book.isKept = isKept() }
            book.extLive = extLive
            if !extLive { window?.close() }
        }
    }
    private(set) var window: ProcessDetailNSWindow?
    private(set) var model: ProcessLogList?
    /// The window of this program, or what is known of it. The answer: why not, or nil.
    var openEntry: (ProcessLogEntry) -> String? = { _ in "the main window is not there" }
    private var observers: [NSObjectProtocol] = []

    // Seams: a row orders no window front and touches no saved frame. Until `goLive` nothing of this Mac is read.
    lazy var makeModel: () -> ProcessLogList = { [book] in ProcessLogList(book) }
    /// Whether the log goes on without a window, as it was kept.
    var isKept: () -> Bool = { false }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLogWindow.frameName)
        if !window.setFrameUsingName(ProcessLogWindow.frameName) { window.centerOnScreen() }
    }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }

    func goLive() {
        book.goLive()
        isKept = { Preferences.processInspectorList("log").turned.contains(ProcessLogList.keep) }
        makeModel = { [book] in
            let model = ProcessLogList(book, layout: Preferences.processInspectorList("log"), keep: { Preferences.keepProcessInspectorList("log", $0) })
            model.list.sets.use(.live("log"))           // #3238
            model.announce = {
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.low.rawValue])
            }
            return model
        }
    }

    /// The main window was opened or closed.
    func follow(isMainOpen: Bool) {
        book.isMainOpen = isMainOpen
        model?.mainChanged()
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
        model.open = { [weak self] in self?.openEntry($0) }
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
        watch(NSWindow.didChangeOcclusionStateNotification) { [weak self] in
            guard let self else { return }
            self.model?.isSeen = !isCovered($0)
        }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed($0) }
        book.isWindowOpen = true
        present(window)
        model.isSeen = true
        return true
    }

    /// Keep on Top was turned on or off in the main window.
    func follow(onTop: Bool) { window?.keep(onTop: onTop) }

    private func closed(_ window: NSWindow) {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        model?.stop()
        (self.window, model) = (nil, nil)
        book.isWindowOpen = false
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ProcessLogList) -> ProcessDetailNSWindow {
        // keepsViews: a new theme or size leaves the list, its selection and its place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLogView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessDetailNSWindow(contentViewController: hosting)
        window.isAsking = { [weak model] in model.map { $0.list.sets.panel != nil } ?? false }       // #3238
        window.onEscape = { [weak model] in model?.list.clearFilter() ?? false }
        window.title = title
        window.isRestorable = false             // what it shows is gone with Prosper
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

struct ProcessLogView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessLogList
    @State private var place = ProcessMenuPlace()

    var body: some View {
        VStack(spacing: 0) {
            PlainListView(list: model.list, instead: model.instead, status: model.status)
            if let said = model.said { line(said) { EmptyView() } }
            line(model.note) {
                ProcessSmallButton(title: "Clear", hint: "Empties the log. It goes on with what comes next", isOn: !model.isEmpty) { [weak model] in model?.clear() }
                ProcessSmallButton(title: "Save\u{2026}", hint: model.isEmpty ? ProcessListSaver.none : "Writes the lines that are shown to a text or CSV file (\u{2318}S)", isOn: !model.isEmpty) { [weak model] in
                    guard let list = model?.list, list.saver.isFree(place.view?.window) else { return }
                    list.save(in: place.view?.window)
                }
                .background(ProcessMenuAnchor(place: place))
            }
        }
        .overlay { ProcessSetLayers(lists: [model.list]) }
        .background(SettingsBackground())
    }

    private func line(_ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: sz(8)) {
            Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(text)
            Spacer(minLength: 0)
            button()
        }
        .padding(.horizontal, sz(8)).padding(.vertical, sz(3)).frame(maxWidth: .infinity, minHeight: sz(24), alignment: .leading)
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
