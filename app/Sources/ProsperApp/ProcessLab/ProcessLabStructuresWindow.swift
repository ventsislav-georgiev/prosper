import AppKit
import SwiftUI

/// #3453: the window of structures. The window of Process Lab opens it, holds it and ends it with itself:
/// closed and opened again it still has its structures and addresses.
@MainActor
final class ProcessLabStructuresWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabStructuresWindow")
    static let title = "Structures", frameName = "ProsperProcessLabStructuresWindow"

    let model: ProcessLabStructures
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = []

    // Seams, as those of the window of Process Lab.
    var isKey: (NSWindow) -> Bool = { $0.isKeyWindow && NSApp.isActive }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabStructuresWindow.frameName)
        if !window.setFrameUsingName(ProcessLabStructuresWindow.frameName) { window.centerOnScreen() }
    }

    init(_ model: ProcessLabStructures) { self.model = model }

    static func live(_ lab: ProcessLabModel) -> ProcessLabStructuresWindow {
        let model = ProcessLabStructures(session: lab.session)
        model.libraries = { [weak lab] in lab?.libraries }
        model.keep = { [weak lab] in lab?.kept.add($0).isEmpty == false }
        return ProcessLabStructuresWindow(model)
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
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] { watch(name) { [weak self] in self?.look() } }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed() }
        present(window)
        look()
    }

    /// With the window of Process Lab: nothing of it is left.
    func end() {
        window?.close()
        model.close()
    }

    private func look() {
        guard let window else { return }
        model.isFront = isKey(window)
        model.isVisible = !isCovered(window)
    }

    private func closed() {
        guard let window else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        (model.isVisible, model.isFront) = (false, false)
        self.window = nil
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    static func build(_ model: ProcessLabStructures) -> NSWindow {
        // keepsViews: a new theme or size leaves the tables, their selection and their place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabStructuresView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak model, weak window] event in
            // A field that is typed in has its own undo.
            guard let model, !(window?.firstResponder is NSText) else { return false }
            let isBack = event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .shift]
            if ProcessNSTableView.isCommand("z", event) { model.undo() } else if isBack, event.charactersIgnoringModifiers?.lowercased() == "z" { model.redo() } else { return false }
            return true
        }
        window.title = title                // never a text of the program
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabStructuresView.usualSize(scale: s))
        window.contentMinSize = ProcessLabStructuresView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}
