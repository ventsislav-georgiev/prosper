import AppKit
import SwiftUI

/// #3490: a window for each file, shown as if it were memory. The window of Process Lab opens them, holds them and closes them. No
/// program needs to be open.
@MainActor
final class ProcessLabFileBytesWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabFileBytesWindow")
    static let menuTitle = "Open File\u{2026}", frameName = "ProsperProcessLabFileBytesWindow"

    let model: ProcessLabFileBytes
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = []
    var onClose: () -> Void = {}

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        if !window.setFrameUsingName(ProcessLabFileBytesWindow.frameName) { window.centerOnScreen() }
        // Only one window at a time can have the name: a further one stands a step beside it.
        if !window.setFrameAutosaveName(ProcessLabFileBytesWindow.frameName) {
            window.cascadeTopLeft(from: window.cascadeTopLeft(from: NSPoint(x: window.frame.minX, y: window.frame.maxY)))
        }
    }

    init(_ model: ProcessLabFileBytes) { self.model = model }

    /// Opens the window and the file, or brings the open one to the front. A file that could not be opened is tried again.
    func show() {
        if let window {
            if model.isRefused { model.open() }
            return present(window)
        }
        let window = Self.build(model)
        rememberFrame(window)
        model.undoManager = { [weak window] in window?.undoManager }
        model.onTitle = { [weak model, weak window] in if let model, let window { window.title = model.title } }
        window.clampToContentMinSize()
        self.window = window
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor () -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in MainActor.assumeIsolated { run() } })
        }
        watch(NSWindow.didChangeOcclusionStateNotification) { [weak self] in self?.look() }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed() }
        model.open()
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
        window.setFrameAutosaveName("")         // frees the name for the next one
        DispatchQueue.main.async { window.contentViewController = nil }
        onClose()
    }

    static func build(_ model: ProcessLabFileBytes) -> NSWindow {
        // keepsViews: a new theme or size leaves the bytes, their selection and their place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabFileBytesView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak model, weak window] event in
            model?.key(event, isTyping: window?.firstResponder is NSText) ?? false
        }
        window.title = model.title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabBytesView.usualSize(scale: s))
        window.contentMinSize = ProcessLabBytesView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its bytes
        return window
    }
}

/// The windows of the files, one for each.
@MainActor
final class ProcessLabFileBytesWindows {
    private(set) var all: [ProcessLabFileBytesWindow] = []
    var make: (_ path: String, Locale) -> ProcessLabFileBytesWindow = { ProcessLabFileBytesWindow(ProcessLabFileBytes(path: $0, locale: $1)) }

    func open(_ url: URL, locale: Locale) {
        guard url.isFileURL else { return }
        let path = url.standardizedFileURL.path
        if let old = all.first(where: { $0.model.path == path }) { return old.show() }
        let new = make(path, locale)
        new.model.onOpenFile = { [weak self] in self?.open($0, locale: locale) }
        // The same file by another way to it, as over a link: known once it is open.
        new.model.isElsewhere = { [weak self, weak new] id in
            guard let old = self?.all.first(where: { $0 !== new && $0.model.reader?.id == id }) else { return false }
            old.show()
            DispatchQueue.main.async { new?.close() }
            return true
        }
        new.onClose = { [weak self, weak new] in self?.all.removeAll { $0 === new } }
        all.append(new)
        new.show()
    }
    func close() { for window in all { window.close() } }
}
