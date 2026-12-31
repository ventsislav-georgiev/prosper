import AppKit
import ProsperEngineKernel
import SwiftUI

/// #3234: the window "Windows", one at a time. It exists only while the Process Inspector's extension is on, and stays when the
/// main window closes.
@MainActor
final class ProcessWindowListWindow {
    static let title = "Windows"
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.windowListWindow")
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 860 * scale, height: 480 * scale) }
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 520 * scale, height: 300 * scale) }
    private static let frameName = "ProsperWindowListWindow"

    var extLive = false { didSet { if !extLive { window?.close() } } }
    private(set) var window: ProcessDetailNSWindow?
    private(set) var model: ProcessWindowList?
    /// Selects a process in the main window, opened if need be. The answer: why not, or nil; what comes later goes to the closure.
    var goToProcess: (Int32, @escaping (String) -> Void) -> String? = { _, _ in "the main window is not there" }
    private var observers: [NSObjectProtocol] = []

    // Seams: a row orders no window front and touches no saved frame. Until `goLive` nothing of this Mac is read.
    var makeModel: () -> ProcessWindowList = { ProcessWindowList(reader: MacWindowReader()) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessWindowListWindow.frameName)
        if !window.setFrameUsingName(ProcessWindowListWindow.frameName) { window.centerOnScreen() }
    }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }

    /// The app's own: the windows of this Mac, read by the book of the main window (#3369).
    func goLive(_ book: ProcessWindowBook) {
        makeModel = {
            let model = ProcessWindowList(book: book, layout: Preferences.processInspectorList("windows"), keep: { Preferences.keepProcessInspectorList("windows", $0) })
            model.list.sets.use(.live("windows"))       // #3238
            model.access = .live()
            // The same as the button in Settings: only when it is pressed.
            model.openPermission = {
                if !VisionContext.hasScreenRecordingPermission() { VisionContext.requestScreenRecordingPermission() }
                PermissionsManager.openScreenRecordingSettings()
            }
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
        model.goToProcess = { [weak self] in self?.goToProcess($0, $1) }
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
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ProcessWindowList) -> ProcessDetailNSWindow {
        // keepsViews: a new theme or size leaves the list, its selection and its place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessWindowListView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessDetailNSWindow(contentViewController: hosting)
        window.isAsking = { [weak model] in model.map { $0.list.sets.panel != nil } ?? false }       // #3238
        window.onEscape = { [weak model] in model?.list.clearFilter() ?? false }
        window.onRefresh = { [weak model] in model?.refresh() }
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

struct ProcessWindowListView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessWindowList

    var body: some View {
        VStack(spacing: 0) {
            PlainListView(list: model.list, instead: nil, status: model.status,
                          refresh: .init(isReading: false, isOn: true, hint: "Reads the windows now (\u{2318}R). While this window can be seen they are read every two seconds.") { [weak model] in model?.refresh() })
            if model.lacksTitles {
                line(ProcessWindowList.noTitles) {
                    ProcessSmallButton(title: "Open", hint: "Opens Screen Recording in System Settings. macOS may ask first, and may want Prosper to be started again", isOn: true) { [weak model] in model?.openPermission() }
                }
            }
            if let said = model.said { line(said) { EmptyView() } }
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
