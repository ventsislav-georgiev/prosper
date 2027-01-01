import AppKit
import Combine
import SwiftUI

/// #3546: the window for the scripts of the person. The window of Process Lab opens it, holds it and closes it. No command, tool
/// or extension comes here: its only way in is the menu of the lab's bar.
@MainActor
final class ProcessLabScriptsWindow: NSObject, NSWindowDelegate {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabScriptsWindow")
    static let title = "Scripts", frameName = "ProsperProcessLabScriptsWindow"

    let scripts: ProcessLabScripts
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = [], program: AnyCancellable?
    /// #3592: what scripts wrote, while the window is seen.
    private var changes: ProcessLabChanges?, wrote: AnyCancellable?
    var onClose: () -> Void = {}

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var isKey: (NSWindow) -> Bool = { $0.isKeyWindow }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabScriptsWindow.frameName)
        if !window.setFrameUsingName(ProcessLabScriptsWindow.frameName) { window.centerOnScreen() }
    }

    init(_ scripts: ProcessLabScripts, _ session: ProcessLabSession) {
        self.scripts = scripts
        super.init()
        program = session.$state.sink { [weak scripts] state in scripts?.follow(isOpen: state == .open) }
    }

    /// The scripts of this Mac, each with a runner of its own for the program that is open in `lab`. What a script asks is asked here.
    static func live(_ lab: ProcessLabModel) -> ProcessLabScriptsWindow { ProcessLabScriptsWindow(.live(lab), lab) }

    /// For scripts whose runners work on the program of `lab`.
    convenience init(_ scripts: ProcessLabScripts, _ lab: ProcessLabModel) {
        self.init(scripts, lab.session)
        changes = lab.session.changes
        wrote = lab.session.changes.$turn.dropFirst().sink { [weak scripts] _ in scripts?.wrote() }
        lab.scripts.asker = ProcessLabScriptSheet { [weak self] in self?.window }
    }

    /// Opens the window, or brings the open one to the front.
    func show() {
        if let window { return present(window) }
        let window = build()
        rememberFrame(window)
        window.clampToContentMinSize()
        self.window = window
        func watch(_ name: Notification.Name) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.look() } })
        }
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] { watch(name) }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.closed() }
        })
        present(window)
        look()
    }

    func close() { window?.close() }

    private func look() {
        guard let window else { return }
        let isSeen = !isCovered(window)
        scripts.isVisible = isSeen
        changes?.isSeen(by: self, isSeen)
        scripts.isInFront = isSeen && isKey(window)
    }

    private func closed() {
        guard let window else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        changes?.isSeen(by: self, false)
        (observers, program, wrote) = ([], nil, nil)
        scripts.close()
        self.window = nil
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
        onClose()
    }

    /// Wherever the keys are in the window.
    func key(_ event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.type == .keyDown, held.contains(.command), !held.contains(.control) else { return false }
        let isReturn = event.keyCode == 36 || event.keyCode == 76, sign = event.typedWithoutOption ?? event.charactersIgnoringModifiers?.lowercased() ?? ""
        switch (sign, held.subtracting(.command)) {
        case (_, []) where isReturn: if !event.isARepeat { scripts.run() }
        case (".", []): scripts.stop()
        case ("n", []): if !event.isARepeat { scripts.add() }
        case ("+", []), ("=", []), ("+", .shift), ("=", .shift): scripts.size(by: 1)
        case ("-", []): scripts.size(by: -1)
        case ("0", []): scripts.size(by: nil)
        case ("f", []): find(.showFindInterface)
        case ("f", .option): find(.showReplaceInterface)
        case ("g", []): find(.nextMatch)
        case ("g", .shift): find(.previousMatch)
        default: return false
        }
        return true
    }
    /// A seam: a row opens no find bar.
    lazy var find: (NSTextFinder.Action) -> Void = { [weak self] action in
        guard let window = self?.window, let pane = Self.pane(in: window.contentView) else { return }
        window.makeFirstResponder(pane.view)
        pane.view.find(action)
    }
    private static func pane(in view: NSView?) -> ProcessLabScriptsPane? {
        guard let view else { return nil }
        return view as? ProcessLabScriptsPane ?? view.subviews.lazy.compactMap { pane(in: $0) }.first
    }

    /// Of the list; the text has its own steps.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { scripts.undo }

    private func build() -> NSWindow {
        // keepsViews: a new theme or size leaves the text, its steps and its place alone.
        let scripts = scripts
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabScriptsView(scripts: scripts) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak self] in self?.key($0) ?? false }
        window.mayClose = { [weak scripts] in scripts?.mayClose() ?? true }
        window.title = Self.title           // never the name of a script
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = Self.themedIdentifier
        window.isExcludedFromWindowsMenu = true
        window.delegate = self
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabScriptsView.usualSize(scale: s))
        window.contentMinSize = ProcessLabScriptsView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}
