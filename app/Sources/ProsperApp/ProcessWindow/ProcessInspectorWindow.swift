import AppKit
import ProsperShortcuts
import SwiftUI

/// #3021: the Process Inspector's own window, one at a time, built on open and torn down on close as
/// `MarketplaceWindow` is: a closed window leaves no view, model, timer or watch behind. It exists only
/// while its extension is on (`extLive`); turning the extension off closes it.
@MainActor
final class ProcessInspectorWindow {
    static let shared = ProcessInspectorWindow()
    /// AppDelegate.applyThemedWindowSizing finds the open window by this.
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processInspectorWindow")
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 560 * scale, height: 360 * scale) }

    /// com.prosper.processinspector is on and trusted; AppDelegate sets it at launch and at each change.
    var extLive = false { didSet { if !extLive { window?.close() } } }

    private(set) var window: NSWindow?
    private var closeObserver: NSObjectProtocol?

    // Seams: a row orders no window front and touches no saved frame.
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { win in
        win.setFrameAutosaveName("ProsperProcessInspectorWindow")
        if !win.setFrameUsingName("ProsperProcessInspectorWindow") { win.centerOnScreen() }
    }

    /// Opens the window, or brings the open one to the front. false: the extension is off, nothing is built
    /// (a hotkey press or a runner row may still arrive after it was turned off).
    @discardableResult
    func show() -> Bool {
        guard extLive else { return false }
        if let window {
            present(window)
            return true
        }
        let win = Self.build()
        rememberFrame(win)
        win.clampToContentMinSize()
        window = win
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self, weak win] _ in
            MainActor.assumeIsolated {
                guard let self, let win else { return }
                if let obs = self.closeObserver { NotificationCenter.default.removeObserver(obs) }
                self.closeObserver = nil
                self.window = nil
                DockPolicy.windowDidHide(win)
                win.setFrameAutosaveName("")   // frees the name for a window opened before this one is gone
                DispatchQueue.main.async { win.contentViewController = nil }
            }
        }
        present(win)
        return true
    }

    /// The shortcut follows WindowToggle's rule, as every other window's does: a focused window closes.
    func toggleFromShortcut() {
        WindowToggle.apply(window, open: { show() }, focus: { show() }, close: { window?.close() })
    }

    private static func build() -> NSWindow {
        let hosting = NSHostingController(rootView: Themed { ProcessInspectorView() })
        hosting.sizingOptions = []   // #1933: the window's size and minimum are set below, not by SwiftUI
        let win = MarketplaceClosableWindow(contentViewController: hosting)   // closes on Command-W
        win.title = "Process Inspector"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.titlebarAppearsTransparent = true
        win.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        win.setContentSize(NSSize(width: 980 * s, height: 640 * s))
        win.contentMinSize = contentMinSize(scale: s)
        SettingsWindow.applyWindowOpacity(win)
        win.isReleasedWhenClosed = false
        return win
    }
}

/// #3021: a placeholder; the list of processes comes with a later step.
struct ProcessInspectorView: View {
    static let placeholder = "The list of running programs will appear here."

    var body: some View {
        Text(Self.placeholder)
            .font(Neon.font(13))
            .foregroundStyle(Neon.textSecondary)
            .multilineTextAlignment(.center)
            .padding(sz(24))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(SettingsBackground())
    }
}

/// #3021: Settings › Process Inspector, under the manifest's header: the shortcut, and nothing more.
struct ProcessInspectorPane: View {
    static let subtitle = "Opens the window, or closes it when it is in front. Off until you record one."
    var body: some View { ActionShortcutSection(action: .processInspector, subtitle: Self.subtitle) }
}
