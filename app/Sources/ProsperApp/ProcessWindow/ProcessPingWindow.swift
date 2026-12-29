import AppKit
import StatsCore
import SwiftUI

/// #3180: one window for each address. They exist only while the Process Inspector's extension is on, and stay when its main window
/// closes. A window pings from its opening to its closing, also behind others.
@MainActor
final class ProcessPingWindows {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processPingWindow")
    static let most = 20
    static let full = "\(most) Ping windows are open. Close one first."
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 530 * scale, height: 300 * scale) }
    static func usualSize(scale: CGFloat) -> NSSize { NSSize(width: 600 * scale, height: 380 * scale) }

    private struct Entry {
        let window: ProcessDetailNSWindow, model: ProcessPingModel
        var observers: [NSObjectProtocol] = []
    }

    var extLive = false { didSet { if !extLive { for entry in entries { entry.window.close() } } } }
    private var entries: [Entry] = []
    private weak var newest: NSWindow?
    var count: Int { entries.count }
    func window(_ address: NetAddress) -> ProcessDetailNSWindow? { entries.first { $0.model.found.used == address }?.window }
    func model(_ address: NetAddress) -> ProcessPingModel? { entries.first { $0.model.found.used == address }?.model }

    // Seams: a row orders no window front, touches no saved frame and reaches no network.
    var tools = ProcessNetTools()
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var rememberFrame: (_ window: NSWindow, _ beside: NSWindow?) -> Void = { window, beside in
        if !window.setFrameUsingName(ProcessPingWindows.frameName) { window.centerOnScreen() }
        guard let beside else { return }
        window.cascadeTopLeft(from: window.cascadeTopLeft(from: NSPoint(x: beside.frame.minX, y: beside.frame.maxY)))
    }
    /// One place for all of them; no address is in it.
    var keepFrame: (NSWindow) -> Void = { $0.saveFrame(usingName: ProcessPingWindows.frameName) }
    private static let frameName = "ProsperProcessPingWindow"

    /// Opens the window of this address and starts, or brings the open one to the front. The answer: why not, or nil.
    @discardableResult
    func open(_ found: NetFound) -> String? {
        guard extLive else { return "The Process Inspector is off." }
        if let window = window(found.used) {
            present(window)
            return nil
        }
        guard entries.count < Self.most else { return Self.full }
        let model = ProcessPingModel(found, ping: tools.ping), window = Self.build(model)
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

    /// Keep on Top was turned on or off in the main window.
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

    private static func build(_ model: ProcessPingModel) -> ProcessDetailNSWindow {
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessPingView(model: model) })
        hosting.sizingOptions = []
        let window = ProcessDetailNSWindow(contentViewController: hosting)
        window.title = model.title
        window.isRestorable = false             // macOS would write the title, with the address, into a file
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

/// The heading, the graph, which takes all growth, the numbers and the buttons.
struct ProcessPingView: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessPingModel

    static let how = "One ping every second, with \(NetPing.contentBytes) bytes."

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: sz(4)) {
                words(model.whom, 14, isStrong: true, hint: model.found.sentence)
                words(Self.how, 12, hint: Self.how)
                words(model.status, 12, hint: model.status)
            }
            .padding(.horizontal, sz(10)).padding(.vertical, sz(8))
            .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1) }
            VStack(spacing: sz(3)) {
                GeometryReader { space in
                    ProcessFramedGroup(title: model.graph.title, trailing: model.graph.edge(width: space.size.width - 2 * sz(10))) {
                        ProcessGraph(data: model.graph).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                ProcessPingFigures(columns: model.numbers.columns)
            }
            .padding(sz(10))
            ProcessPingBar(model: model)
        }
        .background(SettingsBackground())
    }

    /// Verbatim: a name is data, not markup.
    private func words(_ text: String, _ size: CGFloat, isStrong: Bool = false, hint: String) -> some View {
        Text(verbatim: text).font(Neon.font(size, weight: isStrong ? .semibold : .regular)).foregroundStyle(Neon.textPrimary)
            .lineLimit(1).truncationMode(isStrong ? .middle : .tail).help(Text(verbatim: hint)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ProcessPingFigures: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let columns: [[ProcessPingNumbers.Line]]

    var body: some View {
        ProcessFramedGroup(title: "Ping statistics") {
            HStack(alignment: .top, spacing: sz(12)) {
                ForEach(columns.indices, id: \.self) { place in
                    VStack(spacing: 0) { ForEach(columns[place], id: \.title) { row($0, isWide: place == 2) } }
                }
            }
        }
    }

    private func row(_ line: ProcessPingNumbers.Line, isWide: Bool) -> some View {
        HStack(spacing: sz(6)) {
            Text(verbatim: line.title + ":").font(Neon.font(11)).foregroundStyle(Neon.textSecondary).lineLimit(1)
                .frame(width: sz(isWide ? 88 : 62), alignment: .leading).accessibilityHidden(true)            // the value says it
            ProcessValue(title: line.title, text: line.text, isPlain: true, hint: line.hint)
        }
        .frame(height: sz(18))
    }
}

struct ProcessPingBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var model: ProcessPingModel
    @State private var place = ProcessMenuPlace()

    var body: some View {
        HStack(spacing: sz(8)) {
            switch model.state {
            case .running: ProcessButton(title: "Pause") { model.turn() }.help("Stop pinging. The numbers stay")
            case .paused: ProcessButton(title: "Go On") { model.turn() }.help("Ping again. The numbers go on")
            case .failed: ProcessButton(title: "Try Again") { model.turn() }.help("Ping again. The numbers go on")
            }
            ProcessButton(title: "Copy") { model.copy() }.help("Copy the numbers as text")
            Spacer(minLength: 0)
            ProcessButton(title: "Close") { place.view?.window?.performClose(nil) }.help("Close this window and stop pinging (Escape)")
                .background(ProcessMenuAnchor(place: place))
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(6))
        .background(Neon.card)
        .overlay(alignment: .top) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }
}
