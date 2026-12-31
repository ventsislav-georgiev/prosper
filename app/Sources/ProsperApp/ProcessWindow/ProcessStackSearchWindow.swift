import AppKit
import StatsCore
import SwiftUI

/// #3235: the window "Search Stacks", one at a time. Other programs chosen in the main list take the place of those before. It
/// exists only while the Process Inspector's extension is on, and stays when the main window closes.
@MainActor
final class ProcessStackSearchWindow {
    static let title = "Search Stacks"
    static let menuTitle = title + "\u{2026}"
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processStackSearchWindow")
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 900 * scale, height: 520 * scale) }
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 800 * scale, height: 320 * scale) }
    private static let frameName = "ProsperProcessStackSearchWindow"

    var extLive = false { didSet { if !extLive { window?.close() } } }
    private(set) var window: ProcessStuckNSWindow?
    private(set) var model: ProcessStackSearch?
    private var observers: [NSObjectProtocol] = []

    /// The looks and their line are those of the windows Why Is It Stuck: at most two at once in the app.
    let stuck: ProcessStuckWindows
    init(_ stuck: ProcessStuckWindows) { self.stuck = stuck }

    /// Selects a program in the main window, opened if need be. The answer: why not, or nil; what comes later goes to the closure.
    var goToProgram: (Int32, @escaping (String) -> Void) -> String? = { _, _ in "the main window is not there" }
    var goToThread: (ProcessRow, UInt64) -> String? = { _, _ in nil }

    // Seams: a row orders no window front and touches no saved frame.
    lazy var makeModel: () -> ProcessStackSearch = { [unowned self] in
        let model = ProcessStackSearch(sampler: stuck.sampler, line: stuck.line, ownPID: stuck.ownPID,
                                       layout: Preferences.processInspectorList("stacks"), keep: { Preferences.keepProcessInspectorList("stacks", $0) })
        model.list.sets.use(.live("stacks"))        // #3238
        return model
    }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(ProcessStackSearchWindow.frameName)
        if !window.setFrameUsingName(ProcessStackSearchWindow.frameName) { window.centerOnScreen() }
    }

    /// Why these cannot be searched, or nil.
    static func refusal(_ count: Int) -> String? { count == 0 ? "Search Stacks: select one or more programs first" : count > ProcessStackSearch.most ? ProcessStackSearch.tooMany : nil }

    /// Opens the window, or brings the open one to the front, and looks at these programs. The answer: why not, or nil.
    @discardableResult
    func open(_ rows: [ProcessRow]) -> String? {
        guard extLive else { return "The Process Inspector is off." }
        if let why = Self.refusal(rows.count) { return why }
        if let window, let model {
            present(window)
            model.begin(rows)
            return nil
        }
        let model = makeModel(), window = Self.build(model)
        model.goToProgram = { [weak self] in self?.goToProgram($0, $1) }
        model.goToThread = { [weak self] in self?.goToThread($0, $1) }
        model.reveal = { [weak self] in self?.stuck.reveal($0) }
        model.announce = { text in
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
        }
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
            guard let self, let model = self.model else { return }
            let now = isCovered($0)
            if now != model.isCovered { model.isCovered = now }
        }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed($0) }
        present(window)
        window.makeFirstResponder(window.field.view)        // what to look for can be typed at once
        model.begin(rows)
        return nil
    }

    /// Keep on Top was turned on or off in the main window.
    func follow(onTop: Bool) { window?.keep(onTop: onTop) }

    private func closed(_ window: NSWindow) {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        model?.close()
        (self.window, model) = (nil, nil)
        DockPolicy.windowDidHide(window)
        window.setFrameAutosaveName("")         // frees the name for a window opened before this one is gone
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ProcessStackSearch) -> ProcessStuckNSWindow {
        let place = ProcessStuckField()
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessStackSearchView(model: model, field: place) })
        hosting.sizingOptions = []
        let window = ProcessStuckNSWindow(contentViewController: hosting)
        window.field = place
        window.onRefresh = { [weak model] in model?.again() }
        window.isAsking = { [weak model] in model.map { $0.list.sets.panel != nil } ?? false }       // #3238
        window.onEscape = { [weak model] in model?.escape() ?? false }
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        let s = ThemeRuntime.scale
        window.setContentSize(usualSize(scale: s))
        window.contentMinSize = contentMinSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.contentView?.layoutSubtreeIfNeeded()         // the search field is made
        return window
    }
}

// MARK: - The ways in

extension ProcessActions {
    func openStacks(_ ids: [ProcessIdentity]) {
        let rows = known(ids)
        guard !isStopped, let first = rows.first, let why = stacks?(rows) else { return }
        tell(first.id, why)
    }

    /// In the menu of a row. nil: there is no such window here.
    func stacksItem(_ ids: [ProcessIdentity]) -> NSMenuItem? {
        guard stacks != nil else { return nil }
        let why = ProcessStackSearchWindow.refusal(ids.count)
        let item = ProcessMenuItem(title: ProcessStackSearchWindow.menuTitle) { [weak self] in self?.openStacks(ids) }
        item.isEnabled = why == nil
        item.toolTip = why ?? "Looks at each of the selected programs for a second and finds a function, a library or a thread in their stacks"
        return item
    }
}

// MARK: - The view

struct ProcessStackSearchView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessStackSearch
    let field: ProcessStuckField
    @State private var view = ProcessMenuPlace()

    var body: some View {
        VStack(spacing: 0) {
            searchLine
            PlainListView(list: model.list, instead: nil, status: "", isBare: true)
            if let notice = model.notice { line(notice) }
            bar
        }
        .overlay { ProcessSetLayers(lists: [model.list]) }
        .background(SettingsBackground())
    }

    private var searchLine: some View {
        HStack(spacing: sz(6)) {
            if model.isLooking { ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: sz(14), height: sz(14)).accessibilityHidden(true) }
            // Verbatim: the names are data, not markup.
            Text(verbatim: model.said).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textSecondary)
                .lineLimit(1).truncationMode(.middle).help(Text(verbatim: model.said)).frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: model.count).monospacedDigit().font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(1).truncationMode(.tail)
                .help(Text(verbatim: model.count)).layoutPriority(1)
            HStack(spacing: sz(5)) {
                Image(systemName: "magnifyingglass").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).accessibilityHidden(true)
                ScaledTextField(placeholder: "Search these stacks", text: $model.search, fontSize: 11, plain: true, ground: Neon.cardHi,
                                onDown: { [weak model] in model?.list.focusTable?() },
                                onMake: { [field] view in
                                    view.setAccessibilityLabel("Search the stacks of these programs")
                                    field.view = view
                                })
                    .help("Functions, libraries and names of threads, in all chosen programs (\u{2318}F). Escape empties it.")
            }
            .padding(.horizontal, sz(6)).frame(width: sz(200), height: sz(20))
            .background(RoundedRectangle(cornerRadius: sz(4)).fill(Neon.cardHi))
            .overlay(RoundedRectangle(cornerRadius: sz(4)).stroke(Neon.stroke, lineWidth: 1))
        }
        .padding(.leading, sz(10)).padding(.trailing, sz(6)).padding(.vertical, sz(4))
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text).font(Neon.font(11)).foregroundStyle(Neon.textPrimary).lineLimit(3).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: text))
            .padding(.horizontal, sz(8)).padding(.vertical, sz(3)).frame(maxWidth: .infinity, minHeight: sz(24), alignment: .leading)
            .background(Neon.card)
            .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }

    private var bar: some View {
        HStack(spacing: sz(8)) {
            ProcessButton(title: "View") {
                let menu = model.viewMenu()
                if let view = view.view { menu.popUp(positioning: menu.items.last, at: NSPoint(x: 0, y: view.bounds.maxY), in: view) }
            }
            .background(ProcessMenuAnchor(place: view)).help("What this window shows")
            ProcessButton(title: "Expand All") { model.list.setAllOpen(true) }.help("Open every program and thread")
            ProcessButton(title: "Collapse All") { model.list.setAllOpen(false) }.help("Show the programs alone")
            Spacer(minLength: 0)
            ProcessButton(title: "Stop", isOn: model.isLooking) { model.stop() }.help("Look at no more programs; what was found stays")
            ProcessButton(title: "Look Again", isOn: !model.isLooking) { model.again() }.help(ProcessStackSearch.lookTip)
            ProcessButton(title: "Close") { view.view?.window?.performClose(nil) }.help("Close this window (Escape)")
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
