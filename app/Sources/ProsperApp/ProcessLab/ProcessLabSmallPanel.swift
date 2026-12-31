import AppKit
import SwiftUI

/// #3468: a small panel over other windows with the ticked rows of the kept list. The window of Process Lab opens it, holds it and
/// closes it with itself.
@MainActor
final class ProcessLabSmallPanel {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabSmallPanel")
    static let title = "Small Panel", tick = "In the Small Panel", frameName = "ProsperProcessLabSmallPanel"

    let model: ProcessLabSmallPanelModel
    private(set) var window: NSPanel?
    var onClose: () -> Void = {}
    private var observers: [any NSObjectProtocol] = []

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    /// In front, and the keys stay where they are.
    var present: (NSWindow) -> Void = { $0.orderFrontRegardless() }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabSmallPanel.frameName)
        if !window.setFrameUsingName(ProcessLabSmallPanel.frameName) { window.centerOnScreen() }
    }

    init(_ model: ProcessLabSmallPanelModel) { self.model = model }

    /// Opens the panel, or brings the open one to the front.
    func show() {
        if let window { return present(window) }
        let window = Self.build(model)
        rememberFrame(window)
        window.clampToContentMinSize()
        self.window = window
        model.onGone = { [weak self] in self?.close() }
        model.onLeaveField = { [weak window] in window?.makeFirstResponder(nil) }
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
        model.stop()
        self.window = nil
        window.setFrameAutosaveName("")         // frees the name for a panel opened before this one is gone
        DispatchQueue.main.async { window.contentView = nil }
        onClose()
    }

    static func build(_ model: ProcessLabSmallPanelModel) -> NSPanel {
        let s = ThemeRuntime.scale
        let window = ProcessLabFloatingPanel(contentRect: NSRect(origin: .zero, size: ProcessLabSmallPanelView.usualSize(scale: s)),
                                             styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: true)
        // keepsViews: a new theme or size leaves the lines and what is typed alone.
        let hosting = ProcessLabFirstClickView(rootView: Themed(keepsViews: true) { ProcessLabSmallPanelView(model: model) })
        hosting.sizingOptions = []
        window.contentView = hosting
        window.title = title                // never a text of the program
        window.identifier = themedIdentifier
        window.titlebarAppearsTransparent = true
        window.isExcludedFromWindowsMenu = true
        window.isFloatingPanel = true
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true        // only a click on a field takes the keys
        window.contentMinSize = ProcessLabSmallPanelView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}

/// Lies over another program and leaves it the active one.
final class ProcessLabFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard ProcessNSTableView.isCommand("w", event) else { return super.performKeyEquivalent(with: event) }
        if !event.isARepeat { close() }
        return true
    }
}

/// The first click counts, and one beside a field leaves the keys where they are.
private final class ProcessLabFirstClickView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}
