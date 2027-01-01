import AppKit
import SwiftUI

/// #3503: the window of the own changes. The window of Process Lab opens it, holds it and closes it.
@MainActor
final class ProcessLabChangesWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processLabChangesWindow")
    static let title = "Changes", frameName = "ProsperProcessLabChangesWindow"

    let list: ProcessLabChangesList
    private(set) var window: NSWindow?
    private var observers: [any NSObjectProtocol] = []
    var onClose: () -> Void = {}

    // Seams, as those of the window of Process Lab.
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessLabChangesWindow.frameName)
        if !window.setFrameUsingName(ProcessLabChangesWindow.frameName) { window.centerOnScreen() }
    }

    init(_ list: ProcessLabChangesList) { self.list = list }

    /// Opens the window, or brings the open one to the front.
    func show() {
        if let window { return present(window) }
        let window = Self.build(list)
        rememberFrame(window)
        window.clampToContentMinSize()
        self.window = window
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor () -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { _ in MainActor.assumeIsolated { run() } })
        }
        watch(NSWindow.didChangeOcclusionStateNotification) { [weak self] in self?.look() }
        // Option can be let go in another window.
        watch(NSWindow.didResignKeyNotification) { [weak self] in self?.list.isHex = false }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed() }
        present(window)
        look()
    }

    func close() { window?.close() }

    private func look() { if let window { list.isVisible = !isCovered(window) } }

    private func closed() {
        guard let window else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        list.close()
        self.window = nil
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
        onClose()
    }

    static func build(_ list: ProcessLabChangesList) -> NSWindow {
        // keepsViews: a new theme or size leaves the table, its selection and its place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessLabChangesView(list: list) })
        hosting.sizingOptions = []
        let window = ProcessLabNSWindow(contentViewController: hosting)   // closes on Command-W
        window.onKey = { [weak list, weak window] event in
            guard ProcessNSTableView.isCommand("f", event), let list else { return false }
            if let field = list.filterField?.view { window?.makeFirstResponder(field) }
            return true
        }
        window.onFlags = { [weak list] in list?.isHex = $0.contains(.option) }
        window.onEscape = { [weak list] in list?.answer(false) }
        window.title = title                // never a text of the program
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(ProcessLabChangesView.usualSize(scale: s))
        window.contentMinSize = ProcessLabChangesView.smallestSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.isRestorable = false         // macOS saves none of its texts
        return window
    }
}

/// From top to bottom: the program and the filter, the changes, what became of the last Put Back, and the buttons.
struct ProcessLabChangesView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var list: ProcessLabChangesList
    @ObservedObject var session: ProcessLabSession
    static let filterVoice = "Filter the changes by address, name or value"
    static let putBack = "Put Back", anyway = "Put Back Anyway", all = "Put Back All"
    static let putBackHint = "Writes the values from before the selected changes, where what you wrote still lies there. A held value is let go first."
    nonisolated static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 860 * scale, height: 480 * scale) }
    nonisolated static func smallestSize(scale: CGFloat) -> NSSize { NSSize(width: 800 * scale, height: 300 * scale) }

    init(list: ProcessLabChangesList) { (self.list, session) = (list, list.session) }

    var body: some View {
        VStack(spacing: 0) {
            top
            border
            ProcessLabChangesTable(list: list, rowsTurn: list.rowsTurn, textTurn: list.textTurn, generation: liveTheme.generation)
                .overlay {
                    if let instead = list.instead {
                        Text(verbatim: instead).font(Neon.font(12)).foregroundStyle(Neon.textPrimary).multilineTextAlignment(.center).padding(sz(20)).allowsHitTesting(false)
                    }
                }
            border
            bottom
        }
        .background(SettingsBackground())
    }

    private var border: some View { Rectangle().fill(Neon.stroke).frame(height: 1) }

    private var program: String {
        guard let program = session.program else { return ProcessLabView.none }
        let name = ProcessText.shown(program.name)
        return name.isEmpty ? "Without a name" : name
    }

    private var top: some View {
        HStack(spacing: sz(10)) {
            Text(verbatim: program).font(Neon.font(13, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            ProcessLabField(prompt: "Filter by address, name or value", voice: Self.filterVoice, text: list.filter, set: { [weak list] in list?.filter = $0 },
                            escape: { [weak list] in list?.filter = "" }, made: { [weak list] field in list?.filterField = .init(field) })
                .frame(width: sz(280))
                .help("Shows the changes with all these words (\u{2318}F). Escape empties it.")
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6)).background(Neon.card)
    }

    private func words(_ text: String) -> some View {
        Text(verbatim: text).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).help(text)
    }

    private var bottom: some View {
        HStack(spacing: sz(8)) {
            if let asked = list.asked {
                words(asked.text)
                ProcessButton(title: "Cancel") { [weak list] in list?.answer(false) }.help("Changes nothing")
                if let shown = asked.shown {
                    ProcessButton(title: shown) { [weak list] in list?.answer(true, onlyShown: true) }.help("Leaves those that the filter hides as they are")
                }
                ProcessButton(title: asked.all, isMarked: true) { [weak list] in list?.answer(true) }.help("Writes them now")
            } else {
                words(list.note ?? (list.acts.isEmpty ? " " : list.sum))
                if !list.left.isEmpty {
                    ProcessButton(title: Self.anyway, isOn: list.whyNot == nil && !list.isSifting) { [weak list] in list?.putBackAnyway() }.help("Writes the values from before over those that are there now")
                }
                ProcessButton(title: Self.putBack, isOn: list.whyNotChosen == nil) { [weak list] in list?.putBack() }
                    .help(list.whyNotChosen ?? Self.putBackHint)
                ProcessButton(title: Self.all + "\u{2026}", isOn: list.whyNot == nil && !list.acts.isEmpty) { [weak list] in list?.askForAll() }
                    .help(list.whyNot ?? "Asks first, and says how many they are")
            }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(5)).frame(minHeight: sz(32)).background(Neon.card)
    }
}
