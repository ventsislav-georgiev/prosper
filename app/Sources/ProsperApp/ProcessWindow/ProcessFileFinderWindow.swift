import AppKit
import StatsCore
import SwiftUI

/// #3375: the window "Find Open Files", one at a time. It exists only while the Process Inspector's extension is on, and stays
/// when the main window closes. With it goes all that was typed and found.
@MainActor
final class ProcessFileFinderWindow {
    static let title = "Find Open Files"
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.fileFinderWindow")
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 860 * scale, height: 480 * scale) }
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 520 * scale, height: 300 * scale) }
    private static let frameName = "ProsperFileFinderWindow"

    var extLive = false { didSet { if !extLive { window?.close() } } }
    private(set) var window: ProcessDetailNSWindow?
    private(set) var model: ProcessFileFinder?
    /// Selects a process in the main window, opened if need be. The answer: why not, or nil; what comes later goes to the closure.
    var goToProcess: (Int32, @escaping (String) -> Void) -> String? = { _, _ in "the main window is not there" }
    var openProperties: (ProcessFileSearchSource.Program) -> String? = { _ in "the main window is not there" }
    private var observers: [NSObjectProtocol] = []

    // Seams: a row orders no window front and touches no saved frame. Until `goLive` no program is read.
    var makeModel: () -> ProcessFileFinder = { ProcessFileFinder(source: ProcessFileSearchSource(programs: { nil })) }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessFileFinderWindow.frameName)
        if !window.setFrameUsingName(ProcessFileFinderWindow.frameName) { window.centerOnScreen() }
    }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }

    /// The app's own: the programs of this Mac.
    func goLive() {
        makeModel = {
            let model = ProcessFileFinder(source: .live, layout: Preferences.processInspectorList("open-files-search"), keep: { Preferences.keepProcessInspectorList("open-files-search", $0) })
            model.list.sets.use(.live("open-files-search"))     // #3238
            model.reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
            model.announce = {
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: $0, .priority: NSAccessibilityPriorityLevel.low.rawValue])
            }
            return model
        }
    }

    /// Opens the window or brings the open one to the front, with the keys in the field. false: the extension is off, nothing is built.
    @discardableResult
    func open() -> Bool {
        guard extLive else { return false }
        if let window {
            present(window)
            model?.list.focusField?()
            return true
        }
        let model = makeModel()
        model.goToProcess = { [weak self] in self?.goToProcess($0, $1) }
        model.openProperties = { [weak self] in self?.openProperties($0) }
        let window = Self.build(model)
        rememberFrame(window)
        window.clampToContentMinSize()
        window.keep(onTop: isOnTop())
        (self.window, self.model) = (window, model)
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor (NSWindow) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { run(window) } }
            })
        }
        watch(NSWindow.didChangeOcclusionStateNotification) { [weak self] in
            guard let self else { return }
            self.model?.isSeen = !isCovered($0)
        }
        watch(NSWindow.didBecomeKeyNotification) { [weak self] _ in self?.model?.lookForEnded() }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed($0) }
        present(window)
        return true
    }

    /// Keep on Top was turned on or off in the main window.
    func follow(onTop: Bool) { window?.keep(onTop: onTop) }

    private func closed(_ window: NSWindow) {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        model?.stop()
        (self.window, model) = (nil, nil)
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ProcessFileFinder) -> ProcessDetailNSWindow {
        // keepsViews: a new theme or size leaves the list, its selection and its place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessFileFinderView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessFileFinderNSWindow(contentViewController: hosting)
        window.isAsking = { [weak model] in model.map { $0.list.sets.panel != nil } ?? false }       // #3238
        window.onEscape = { [weak model] in model?.escape() ?? false }
        window.onRefresh = { [weak model] in model?.start() }
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(usualSize(scale: s))
        window.contentMinSize = contentMinSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        return window
    }
}

/// A file that is dropped on the field is for the window, which searches for it; the field alone would only take its name.
final class ProcessFileFinderNSWindow: ProcessDetailNSWindow {
    private final class Editor: NSTextView {
        override func updateDragTypeRegistration() { unregisterDraggedTypes() }
    }
    private var editor: Editor?

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        guard object is NSTextField else { return super.fieldEditor(createFlag, for: object) }
        if editor == nil, createFlag {
            editor = Editor(frame: .zero)
            editor?.isFieldEditor = true
        }
        return editor
    }
}

struct ProcessFileFinderView: View {
    static let placeholder = "Part of a path or name"
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessFileFinder

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: sz(8)) {
                if let problem = model.problem {
                    HStack(spacing: sz(4)) {
                        Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                        Text(problem.short).fixedSize()
                    }
                    .font(Neon.font(11)).foregroundStyle(Neon.textPrimary).help(Self.why(problem)).accessibilityElement(children: .ignore).accessibilityLabel(Self.why(problem))
                }
                field
                // As wide as the longer of its two words.
                ZStack {
                    ProcessButton(title: "Find") {}.hidden()
                    ProcessButton(title: "Stop") {}.hidden()
                    ProcessButton(title: model.isRunning ? "Stop" : "Find", isOn: model.isRunning || model.canStart) { [weak model] in
                        if model?.isRunning == true { model?.halt() } else { model?.start() }
                    }
                }
                .help(model.isRunning ? "Ends the search; what was found stays (Escape)" : "Searches the open files of all your programs (Return)")
            }
            .padding(.horizontal, sz(6)).padding(.vertical, sz(4))
            Rectangle().fill(Neon.stroke).frame(height: 1)
            PlainListView(list: model.list, instead: model.list.visible.isEmpty ? model.instead : nil, status: "", isBare: true)
            if let said = model.said { line(said, lines: 3) }
            line(model.status, lines: 1).monospacedDigit()
        }
        .overlay { ProcessSetLayers(lists: [model.list]) }
        .background(SettingsBackground())
        .dropDestination(for: URL.self) { [weak model] urls, _ in model?.drop(urls) ?? false }
    }

    static func why(_ problem: RowSearchProblem) -> String {
        problem == .slow ? "This pattern takes too long. The search was ended." : "This pattern is not a valid regular expression."
    }

    private var field: some View {
        HStack(spacing: sz(5)) {
            Image(systemName: "magnifyingglass").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).accessibilityHidden(true)
            ScaledTextField(placeholder: Self.placeholder, text: Binding(get: { model.search.text }, set: { model.type($0) }),
                            onSubmit: { [weak model] in model?.start() }, fontSize: 12, plain: true, ground: Neon.cardHi, focusOnAppear: true,
                            onDown: { [weak model] in model?.list.focusTable?() },
                            onMake: { [weak model] field in
                                field.setAccessibilityLabel("Name of the open file")
                                model?.list.focusField = { [weak field] in field.map { _ = $0.window?.makeFirstResponder($0) } }
                            })
                .frame(minWidth: sz(40), maxWidth: .infinity)
                .help("Finds files, folders, sockets, pipes and libraries whose path or name has this text (\u{2318}F)")
            if !model.search.modes.isEmpty {
                Text(ProcessSearchField.names(model.search.modes)).font(Neon.font(10.5, weight: .semibold)).foregroundStyle(Neon.textPrimary).lineLimit(1)
                    .fixedSize().accessibilityHidden(true)          // the menu says it
            }
            StableMenu("process.file-search", entries: model.search.modes, run: { [weak model] in model?.toggle($0) }) { on, run in
                ForEach(ProcessFileFinder.modes, id: \.self) { mode in
                    Toggle(mode.rawValue, isOn: Binding(get: { on.contains(mode) }, set: { _ in run(mode) }))
                }
            } label: { on in
                Image(systemName: on.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    .font(Neon.font(12)).foregroundStyle(on.isEmpty ? Neon.textSecondary : Neon.textPrimary)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Search options").accessibilityLabel("Search options").accessibilityValue(ProcessSearchField.spoken(model.search.modes))
        }
        .padding(.horizontal, sz(6)).frame(height: sz(21))
        .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
        .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
    }

    private func line(_ text: String, lines: Int) -> some View {
        Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(lines).help(text)
            .padding(.horizontal, sz(8)).padding(.vertical, sz(3)).frame(maxWidth: .infinity, minHeight: sz(20), alignment: .leading)
            .background(Neon.card)
            .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
