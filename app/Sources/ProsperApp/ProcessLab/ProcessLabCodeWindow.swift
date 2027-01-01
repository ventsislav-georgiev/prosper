import AppKit
import SwiftUI

/// #3481: the window of the code of the opened program. The window of Process Lab opens it, holds it and closes it.
@MainActor
final class ProcessLabCodeWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabCodeWindow")
    static let title = "Code", frameName = "ProsperProcessLabCodeWindow", showTitle = "Show Code Here"

    let model: ProcessLabCode
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = []
    var onClose: () -> Void = {}
    /// #3525: the small window that finds instructions, one for this window.
    private(set) var finder: ProcessLabCodeFindWindow?

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabCodeWindow.frameName)
        if !window.setFrameUsingName(ProcessLabCodeWindow.frameName) { window.centerOnScreen() }
    }

    var makeFinder: (ProcessLabCodeFind) -> ProcessLabCodeFindWindow = { ProcessLabCodeFindWindow($0) }
    /// Brings the first one to sight under the second one, which keeps the keys.
    var order: (NSWindow, NSWindow) -> Void = { window, over in
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.order(.below, relativeTo: over.windowNumber)
    }

    init(_ model: ProcessLabCode) {
        self.model = model
        model.showFind = { [weak self] in self?.showFinder() }
        model.raise = { [weak self] in if let self, let window, let over = finder?.window { order(window, over) } }
    }

    static func live(_ lab: ProcessLabModel) -> ProcessLabCodeWindow {
        ProcessLabCodeWindow(ProcessLabCode(session: lab.session, own: lab.own, widths: Preferences.processLabCodeWidths, keepWidths: { Preferences.processLabCodeWidths = $0 }))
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

    func close() { window?.close() }

    private func showFinder() {
        guard window != nil else { return }
        if let finder { return finder.show() }
        let new = makeFinder(model.openFind())
        new.onClose = { [weak self] in
            self?.finder = nil
            self?.model.closeFind()
        }
        finder = new
        new.show()
    }

    private func look() { if let window { model.isVisible = !isCovered(window) } }

    private func closed() {
        guard let window else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        finder?.close()
        model.close()
        self.window = nil
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
        onClose()
    }

    static func build(_ model: ProcessLabCode) -> NSWindow {
        // keepsViews: a new theme or size leaves the lines, their selection and their place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabCodeView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak model] in model?.key($0) ?? false }
        window.title = title                // never a text of the program
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        window.isExcludedFromWindowsMenu = true
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabCodeView.usualSize(scale: s))
        window.contentMinSize = ProcessLabCodeView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}
