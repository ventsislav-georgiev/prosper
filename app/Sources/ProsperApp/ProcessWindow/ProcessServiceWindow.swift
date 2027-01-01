import AppKit
import StatsCore
import SwiftUI

// #3155: Properties of one service, in a window of its own. Read only, but for the buttons of the tab Services.

/// One for each service. They exist only while the Process Inspector's extension is on, and stay when its main window closes.
@MainActor
final class ServiceWindows {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processServiceWindow")
    static let most = 20
    static let full = "\(most) windows are open for single services. Close one first."
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 520 * scale, height: 300 * scale) }
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 640 * scale, height: 520 * scale) }

    private struct Entry {
        let window: ProcessDetailNSWindow, model: ServiceWindowModel
        var observers: [NSObjectProtocol] = []
    }

    let book = ServiceBook()
    var extLive = false { didSet { if !extLive { for entry in entries { entry.window.close() } } } }
    private var entries: [Entry] = []
    private weak var newest: NSWindow?
    var count: Int { entries.count }
    func window(_ job: LaunchJob) -> ProcessDetailNSWindow? { entries.first { $0.model.job.isSame(job) }?.window }
    func model(_ job: LaunchJob) -> ServiceWindowModel? { entries.first { $0.model.job.isSame(job) }?.model }

    // Seams: a row orders no window front and touches no saved frame.
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var rememberFrame: (_ window: NSWindow, _ beside: NSWindow?) -> Void = { window, beside in
        if !window.setFrameUsingName(ServiceWindows.frameName) { window.centerOnScreen() }
        guard let beside else { return }
        window.cascadeTopLeft(from: window.cascadeTopLeft(from: NSPoint(x: beside.frame.minX, y: beside.frame.maxY)))
    }
    var keepFrame: (NSWindow) -> Void = { $0.saveFrame(usingName: ServiceWindows.frameName) }
    private static let frameName = "ProsperProcessServiceWindow"

    /// Opens the window of this service, or brings the open one to the front. The answer: why not, or nil.
    @discardableResult
    func open(_ job: LaunchJob) -> String? { open(job, item: nil) }

    /// #3651: a login item that is no job. Its id stands for the label, so no window of a service is taken for it.
    func open(_ item: LoginItem) -> String? { open(Self.standIn(item), item: item) }
    static func standIn(_ item: LoginItem) -> LaunchJob { item.standIn }

    private func open(_ job: LaunchJob, item: LoginItem?) -> String? {
        guard extLive else { return "The Process Inspector is off." }
        if let window = window(job) {
            present(window)
            return nil
        }
        guard entries.count < Self.most else { return Self.full }
        let model = ServiceWindowModel(job, item: item, book: book), window = Self.build(model)
        model.onTitle = { [weak window] in window?.title = $0 }
        rememberFrame(window, newest)
        window.clampToContentMinSize()
        newest = window
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor (NSWindow) -> Void) -> NSObjectProtocol {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { run(window) } }
            }
        }
        entries.append(Entry(window: window, model: model, observers: [
            watch(NSWindow.didEndLiveResizeNotification) { [weak self] in self?.keepFrame($0) },
            watch(NSWindow.willCloseNotification) { [weak self] in self?.closed($0) },
        ]))
        window.keep(onTop: isOnTop())
        present(window)
        window.makeFirstResponder(nil)
        model.start()
        return nil
    }

    /// #3166: Keep on Top was turned on or off in the main window.
    func follow(onTop: Bool) { for entry in entries { entry.window.keep(onTop: onTop) } }

    private func closed(_ window: NSWindow) {
        guard let place = entries.firstIndex(where: { $0.window === window }) else { return }
        let entry = entries.remove(at: place)
        for observer in entry.observers { NotificationCenter.default.removeObserver(observer) }
        keepFrame(window)
        entry.model.stop()
        DockPolicy.windowDidHide(window)
        DispatchQueue.main.async { window.contentViewController = nil }
    }

    private static func build(_ model: ServiceWindowModel) -> ProcessDetailNSWindow {
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ServiceWindowView(model: model, actions: model.actions) })
        hosting.sizingOptions = []
        let window = ProcessDetailNSWindow(contentViewController: hosting)
        window.onRefresh = { [weak model] in model?.refresh() }
        window.onEscape = { [weak model] in model?.actions.cancel() ?? false }
        window.isAsking = { [weak model] in model?.actions.question != nil }
        window.title = model.title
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

// MARK: - The view

struct ServiceWindowView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ServiceWindowModel
    /// The buttons go grey while one is at work.
    @ObservedObject var actions: ServiceActions

    var body: some View {
        VStack(spacing: 0) {
            head
            ScrollView(.vertical) {
                VStack(spacing: sz(8)) {
                    ForEach(model.content.groups, id: \.title) { group in
                        ProcessFramedGroup(title: group.title) {
                            VStack(spacing: 0) { ForEach(group.lines.indices, id: \.self) { row(group.lines[$0]) } }
                        }
                    }
                }
                .padding(sz(10))
            }
            .frame(maxHeight: .infinity)
            ServiceResults(actions: actions, job: { [weak model] _ in model?.job })
            ServiceWindowBar(model: model)
        }
        .overlay { ServiceQuestionLayer(actions: actions) }
        .background(SettingsBackground())
    }

    private var head: some View {
        VStack(alignment: .leading, spacing: sz(6)) {
            words(model.content.name, 14, isStrong: true, lines: 1)
            words(model.content.sentence, 12, isStrong: false, lines: 3)
            if model.isLate { words("macOS did not answer in time. This is what was known before; \u{2318}R tries again.", 12, isStrong: false, lines: 2) }
            if model.item == nil { ServiceWindowButtons(model: model, actions: actions) }
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(8))
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }

    /// Verbatim: a label is data, not markup.
    private func words(_ text: String, _ size: CGFloat, isStrong: Bool, lines: Int) -> some View {
        Text(verbatim: text).font(Neon.font(size, weight: isStrong ? .semibold : .regular)).foregroundStyle(Neon.textPrimary)
            .lineLimit(lines).truncationMode(isStrong ? .middle : .tail).help(Text(verbatim: text)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func row(_ line: ServiceContent.Line) -> some View {
        HStack(spacing: sz(6)) {
            Text(verbatim: line.title + ":").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1)
                .frame(width: sz(84), alignment: .leading).accessibilityHidden(true)            // the value says it
            ProcessValue(title: line.title, text: line.text, isPlain: true, isPath: line.act != nil, hint: line.hint)
            if let act = line.act {
                let isOn = act == .file ? model.content.file != nil : model.content.program != nil
                Button { model.show(act) } label: {
                    Image(systemName: "folder").font(Neon.font(11)).foregroundStyle(Neon.textPrimary).frame(width: sz(24), height: sz(18)).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!isOn)
                .help(isOn ? "Show in Finder" : "Show in Finder is not possible: it is not told where this file is")
                .accessibilityLabel(act == .file ? "Show the file in Finder" : "Show the program in Finder")
            }
        }
        .frame(height: sz(18))
        if line.isArguments {
            ProcessTextBox(title: "Arguments, one on each line", text: model.content.arguments.joined(separator: "\n"), generation: liveTheme.generation)
                .overlay(Rectangle().strokeBorder(Neon.stroke, lineWidth: 1))
                .padding(.vertical, sz(2))
        }
    }
}

struct ServiceWindowButtons: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ServiceWindowModel
    @ObservedObject var actions: ServiceActions

    var body: some View {
        HStack(spacing: sz(6)) {
            ForEach(LaunchAction.allCases, id: \.self) { action in
                let why = model.obstacle(action)
                ProcessButton(title: action.verb + (action.asks ? "\u{2026}" : ""), isOn: why == nil) { model.ask(action) }
                    .help(why.map { "\(action.verb) is not possible: \($0)" } ?? action.hint)
            }
        }
    }
}

struct ServiceWindowBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ServiceWindowModel
    @State private var place = ProcessMenuPlace()

    var body: some View {
        let isRunning = model.gone == nil && model.job.pid != nil
        HStack(spacing: sz(8)) {
            if model.hasItem { ProcessButton(title: LoginItemWords.settings) { model.openSettings() }.help(LoginItemWords.settingsHint) }
            ProcessButton(title: "Go to Program", isOn: isRunning) { model.goToProgram() }
                .help(isRunning ? "Show its program in the main window" : "Go to Program is not possible: \(model.item == nil ? "it does not run" : "it is no service of launchd")")
            ProcessButton(title: "Copy All") { model.copyAll() }.help("Copy what this window says, without the arguments")
            Spacer(minLength: 0)
            ProcessButton(title: "Close") { place.view?.window?.performClose(nil) }.help("Close this window (Escape)")
                .background(ProcessMenuAnchor(place: place))
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
