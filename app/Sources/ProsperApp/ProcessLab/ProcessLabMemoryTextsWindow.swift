import AppKit
import SwiftUI

/// #3530: the window of the texts in the memory. The window of Process Lab opens it, holds it and closes it.
@MainActor
final class ProcessLabMemoryTextsWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabMemoryTextsWindow")
    static let title = "Texts in Memory", frameName = "ProsperProcessLabMemoryTextsWindow"

    let model: ProcessLabMemoryTexts
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = []
    var onClose: () -> Void = {}

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabMemoryTextsWindow.frameName)
        if !window.setFrameUsingName(ProcessLabMemoryTextsWindow.frameName) { window.centerOnScreen() }
    }

    init(_ model: ProcessLabMemoryTexts) { self.model = model }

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

    private func look() { if let window { model.isVisible = !isCovered(window) } }

    private func closed() {
        guard let window else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        model.close()
        self.window = nil
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
        onClose()
    }

    static func build(_ model: ProcessLabMemoryTexts) -> NSWindow {
        // keepsViews: a new theme or size leaves the tables, their selection and their place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabMemoryTextsView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak model, weak window] event in
            guard ProcessNSTableView.isCommand("f", event), let model else { return false }
            if let field = model.field?.view { window?.makeFirstResponder(field) }
            return true
        }
        window.title = title                // never a text of the program
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabMemoryTextsView.usualSize(scale: s))
        window.contentMinSize = ProcessLabMemoryTextsView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}
