import AppKit
import SwiftUI

/// #3497: the window of the ways to an address. The window of Process Lab opens it, holds it and ends it with itself:
/// closed and opened again it still has its search, a question that stands, and its list.
@MainActor
final class ProcessLabPathsWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabPathsWindow")
    static let title = "Ways to an Address", frameName = "ProsperProcessLabPathsWindow"

    let model: ProcessLabPaths
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = []

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabPathsWindow.frameName)
        if !window.setFrameUsingName(ProcessLabPathsWindow.frameName) { window.centerOnScreen() }
    }

    init(_ model: ProcessLabPaths) { self.model = model }

    static func live(_ lab: ProcessLabModel) -> ProcessLabPathsWindow {
        let model = ProcessLabPaths(session: lab.session, own: lab.own, memory: ProcessLabPathsMemory(load: { Preferences.processLabPathChoices }, save: { Preferences.processLabPathChoices = $0 }))
        connect(model, lab.kept)
        return ProcessLabPathsWindow(model)
    }

    static func connect(_ model: ProcessLabPaths, _ kept: KeptTableModel) {
        model.keep = { [weak kept] in kept?.add($0).count ?? 0 }
        model.room = { [weak kept] in kept.map { ($0.list.limits.rows - $0.list.count, $0.list.limits.rows) } ?? (0, 0) }
    }

    /// Opens the window, or brings the open one to the front.
    func show() {
        if let window { return present(window) }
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
    }

    /// With the window of Process Lab: nothing of it is left.
    func end() {
        window?.close()
        model.close()
    }

    private func look() { if let window { model.isVisible = !isCovered(window) } }

    private func closed() {
        guard let window else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        model.isVisible = false
        self.window = nil
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    static func build(_ model: ProcessLabPaths) -> NSWindow {
        // keepsViews: a new theme or size leaves the tables, their selection and their place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabPathsView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onEscape = { [weak model] in model?.cancel() }
        window.title = title                // never a text of the program
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        window.isExcludedFromWindowsMenu = true
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabPathsView.usualSize(scale: s))
        window.contentMinSize = ProcessLabPathsView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}
