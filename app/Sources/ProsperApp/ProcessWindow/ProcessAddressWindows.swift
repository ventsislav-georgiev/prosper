import AppKit
import StatsCore
import SwiftUI

/// #3180: what a window about one address shows, from its opening to its closing. #3184: or about one name.
@MainActor
protocol ProcessAddressModel: AnyObject {
    /// What it is opened with, and what of that no other window has.
    associatedtype Asked
    associatedtype Key: Equatable
    static func key(_ asked: Asked) -> Key
    var title: String { get }
    func start()
    func stop()
}

extension NetFound {
    /// "example.com (192.0.2.10)"
    var whom: String { name.map { "\($0) (\(used.text))" } ?? used.text }
}

/// #3180, #3181: the windows of one network tool, one for each address or name. They exist only while the Process Inspector's extension is
/// on, and stay when its main window closes. A window works from its opening to its closing, also behind others.
@MainActor
class ProcessAddressWindows<Model: ProcessAddressModel> {
    struct Kind {
        let identifier: NSUserInterfaceItemIdentifier
        /// Said when there are `most` already.
        let full: String
        /// One place for all of them; no address is in it.
        let frameName: String
        let minSize: (CGFloat) -> NSSize, usualSize: (CGFloat) -> NSSize
        let make: (Model.Asked, ProcessNetTools) -> Model, view: (Model) -> AnyView
    }
    private struct Entry {
        let key: Model.Key, window: ProcessDetailNSWindow, model: Model
        var observers: [NSObjectProtocol] = []
    }
    static var most: Int { 20 }

    private let kind: Kind
    var extLive = false { didSet { if !extLive { for entry in entries { entry.window.close() } } } }
    private var entries: [Entry] = []
    private weak var newest: NSWindow?
    var count: Int { entries.count }
    func window(_ key: Model.Key) -> ProcessDetailNSWindow? { entries.first { $0.key == key }?.window }
    func model(_ key: Model.Key) -> Model? { entries.first { $0.key == key }?.model }

    // Seams: a row orders no window front, touches no saved frame and reaches no network.
    var tools = ProcessNetTools()
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }
    var rememberFrame: (_ window: NSWindow, _ beside: NSWindow?) -> Void
    var keepFrame: (NSWindow) -> Void

    init(_ kind: Kind) {
        self.kind = kind
        let name = kind.frameName
        rememberFrame = { window, beside in
            if !window.setFrameUsingName(name) { window.centerOnScreen() }
            guard let beside else { return }
            window.cascadeTopLeft(from: window.cascadeTopLeft(from: NSPoint(x: beside.frame.minX, y: beside.frame.maxY)))
        }
        keepFrame = { $0.saveFrame(usingName: name) }
    }

    /// What else a new window needs.
    func prepare(_ window: ProcessDetailNSWindow, _ model: Model) {}

    /// Opens the window of this address and starts, or brings the open one to the front. The answer: why not, or nil.
    @discardableResult
    func open(_ asked: Model.Asked) -> String? {
        guard extLive else { return "The Process Inspector is off." }
        let key = Model.key(asked)
        if let window = window(key) {
            present(window)
            return nil
        }
        guard entries.count < Self.most else { return kind.full }
        let model = kind.make(asked, tools), window = build(model)
        prepare(window, model)
        rememberFrame(window, newest)
        window.clampToContentMinSize()
        newest = window
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor (NSWindow) -> Void) -> NSObjectProtocol {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { run(window) } }
            }
        }
        entries.append(Entry(key: key, window: window, model: model, observers: [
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

    private func build(_ model: Model) -> ProcessDetailNSWindow {
        let view = kind.view
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { view(model) })
        hosting.sizingOptions = []
        let window = ProcessDetailNSWindow(contentViewController: hosting)
        window.title = model.title
        window.isRestorable = false             // macOS would write the title, with the address, into a file
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = kind.identifier
        let s = ThemeRuntime.scale
        window.setContentSize(kind.usualSize(s))
        window.contentMinSize = kind.minSize(s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        return window
    }
}

/// Whom, how, and how it stands now: over the graph, the table and the answer.
struct ProcessAddressHeader: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let whom: String, hint: String, how: String, status: String

    init(whom: String, hint: String, how: String, status: String) { (self.whom, self.hint, self.how, self.status) = (whom, hint, how, status) }
    init(found: NetFound, how: String, status: String) { self.init(whom: found.whom, hint: found.sentence, how: how, status: status) }

    var body: some View {
        VStack(alignment: .leading, spacing: sz(4)) {
            words(whom, 14, isStrong: true, hint: hint)
            words(how, 12, hint: how)
            words(status, 12, hint: status)
        }
        .padding(.horizontal, sz(10)).padding(.vertical, sz(8))
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.stroke).frame(height: 1) }
    }

    /// Verbatim: a name is data, not markup.
    private func words(_ text: String, _ size: CGFloat, isStrong: Bool = false, hint: String) -> some View {
        Text(verbatim: text).font(Neon.font(size, weight: isStrong ? .semibold : .regular)).foregroundStyle(Neon.textPrimary)
            .lineLimit(1).truncationMode(isStrong ? .middle : .tail).help(Text(verbatim: hint)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
