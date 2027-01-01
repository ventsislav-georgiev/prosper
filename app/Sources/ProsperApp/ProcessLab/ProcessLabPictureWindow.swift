import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// #3502: the window of the picture of memory. The window of Process Lab opens it, holds it and closes it.
@MainActor
final class ProcessLabPictureWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabPictureWindow")
    static let title = "Memory as a Picture", frameName = "ProsperProcessLabPictureWindow", showTitle = "Show as a Picture"

    let model: ProcessLabPicture
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = []
    var onClose: () -> Void = {}

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabPictureWindow.frameName)
        if !window.setFrameUsingName(ProcessLabPictureWindow.frameName) { window.centerOnScreen() }
    }
    var askWhere: (NSWindow?, @escaping (URL?) -> Void) -> Void = { ProcessLabPictureWindow.askWhere($0, $1) }

    init(_ model: ProcessLabPicture) { self.model = model }

    static func live(_ lab: ProcessLabModel) -> ProcessLabPictureWindow {
        ProcessLabPictureWindow(ProcessLabPicture(session: lab.session, own: lab.own, libraries: { [weak lab] in lab?.libraries }))
    }

    /// Only on a window that is on screen: a sheet would bring it there. The name says nothing of the program.
    static func askWhere(_ window: NSWindow?, _ answer: @escaping (URL?) -> Void) {
        guard let window, window.isVisible else { return answer(nil) }
        let panel = NSSavePanel()
        (panel.allowedContentTypes, panel.nameFieldStringValue, panel.isExtensionHidden) = ([.png], "Memory.png", false)
        panel.beginSheetModal(for: window) { result in answer(result == .OK ? panel.url : nil) }
    }

    /// Opens the window, or brings the open one to the front.
    func show() {
        if let window { return present(window) }
        let window = Self.build(model)
        rememberFrame(window)
        window.clampToContentMinSize()
        self.window = window
        model.askWhere = { [weak self] answer in if let self { askWhere(self.window, answer) } else { answer(nil) } }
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

    static func build(_ model: ProcessLabPicture) -> NSWindow {
        // keepsViews: a new theme or size leaves the picture and its place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabPictureView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak model] in model?.key($0) ?? false }
        window.title = title                // never a text of the program
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        window.isExcludedFromWindowsMenu = true
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabPictureView.usualSize(scale: s))
        window.contentMinSize = ProcessLabPictureView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its dots
        return window
    }
}
