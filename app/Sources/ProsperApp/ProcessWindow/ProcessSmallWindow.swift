import AppKit
import StatsCore
import SwiftUI

/// #3441: the small window below the menu bar item, one at a time, built on open and torn down on close. It exists only while the
/// Process Inspector's extension is on.
@MainActor
final class ProcessSmallWindow {
    static var shared: ProcessSmallWindow { ProcessInspectorWindow.shared.small }
    static let gap: CGFloat = 4, margin: CGFloat = 8

    var extLive = false { didSet { if !extLive { close() } } }
    private(set) var panel: ProcessSmallPanel?
    private(set) var model: ProcessSmallModel?
    /// Where the item stands on the screen: a click on it is the item's own, which closes the window through `open`.
    private var anchor: NSRect?
    private var observers: [NSObjectProtocol] = [], unwatch: (() -> Void)?
    private var isPlacing = false
    private weak var main: ProcessInspectorWindow?

    // Seams: a row orders no window front, watches no click, keeps nothing and reads nothing of this Mac.
    lazy var makeModel: () -> ProcessSmallModel = { [weak self] in
        let model = ProcessSmallModel(source: .live(self?.main?.details.helper.source ?? .none), history: self?.main?.history, machine: self?.main?.machine ?? SystemMachine(),
                                      layout: Preferences.processInspectorSmall, keep: { Preferences.processInspectorSmall = $0 },
                                      interval: { Preferences.processInspectorInterval.time })
        model.actions.windows = .live()
        model.actions.engine = { Preferences.processInspectorSearchEngine }
        return model
    }
    var present: (NSPanel) -> Void = {
        $0.orderFrontRegardless()
        $0.makeKey()
    }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
    var screens: () -> [NSRect] = { NSScreen.screens.map(\.visibleFrame) }
    /// Calls the block with the place of each click that is not in a window of Prosper; gives back what stops it. A click in another
    /// window of Prosper comes with that window.
    var watchClicks: (@escaping @MainActor (NSPoint, NSWindow?) -> Void) -> () -> Void = { tell in
        let kinds: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        @MainActor func place(_ event: NSEvent) -> NSPoint { event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow }
        let others = NSEvent.addGlobalMonitorForEvents(matching: kinds) { event in
            nonisolated(unsafe) let event = event       // AppKit calls it on the main thread
            MainActor.assumeIsolated { tell(place(event), nil) }
        }
        let own = NSEvent.addLocalMonitorForEvents(matching: kinds) { event in
            nonisolated(unsafe) let event = event
            MainActor.assumeIsolated { tell(place(event), event.window) }
            return event
        }
        return { for monitor in [others, own] { if let monitor { NSEvent.removeMonitor(monitor) } } }
    }

    /// What it needs of the main window, which may be closed.
    func join(_ main: ProcessInspectorWindow) { self.main = main }

    /// Opens the window below the item, or closes the open one. Without a section it is the one that was shown last.
    @discardableResult
    func open(from button: NSStatusBarButton, section: ProcessSmallSection? = nil) -> Bool {
        let place = button.window.map { $0.convertToScreen(button.convert(button.bounds, to: nil)) }
        return open(under: place, section: section)
    }

    /// A click on the item (#3440). true: that was all, also when it closed the window.
    func clicked(_ button: NSStatusBarButton, _ section: ProcessMenuBarSection) -> Bool {
        guard extLive else { return false }
        open(from: button, section: ProcessSmallSection(rawValue: section.rawValue))
        return true
    }

    /// false: it was open and is closed now, or the extension is off.
    @discardableResult
    func open(under anchor: NSRect?, section: ProcessSmallSection? = nil) -> Bool {
        guard extLive else { return false }
        if panel != nil {
            close()
            return false
        }
        let model = makeModel()
        connect(model)
        if let section { model.turn(to: section) }
        let panel = Self.build(model)
        (self.panel, self.model, self.anchor) = (panel, model, anchor)
        panel.onKey = { [weak self] in self?.take($0) ?? false }
        place(panel, model.layout)
        applyPin()
        watch(panel)
        present(panel)
        model.start()
        return true
    }

    func close() { panel?.close() }

    private func connect(_ model: ProcessSmallModel) {
        model.isFed = { [weak self] in self?.main?.model.map { !$0.refresh.isPaused && !$0.isCovered } ?? false }
        model.askMain = { [weak self] in self?.main?.model?.refreshNow() }
        model.goTo = { [weak self] ids in
            guard let main = self?.main else { return "the Process Inspector is off" }
            return main.goToPrograms(ids)
        }
        model.onPin = { [weak self] in self?.togglePin() }
        model.onGone = { [weak self] in if self?.model?.layout.isPinned == false { self?.close() } }
        let actions = model.actions
        actions.properties = { [weak self] in self?.main?.details.open($0, $1) }
        actions.stuck = { [weak self] in self?.main?.details.stuck.open($0) }
        actions.stacks = { [weak self] in self?.main?.stacks.open($0) }
        actions.lab = { [weak self, weak actions] row in self?.main?.lab?.item(row) { actions?.tell(row.id, $0) } }
        // These two know only what the open main window has read.
        actions.service = { [weak self] in self?.main?.model?.actions.service?($0) }
        actions.noteItems = { [weak self] in self?.main?.model?.actions.noteItems?($0) ?? [] }
        actions.announce = { text in
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
        }
    }

    // MARK: with the main window's readings

    var wanted: ProcessReads { model?.wanted ?? [] }
    func take(_ rows: [ProcessRow], _ totals: ProcessTotals) { model?.take(rows, totals) }

    // MARK: where it stands

    /// Below the item, its middle under the item's, inside the screen.
    static func frame(_ size: CGSize, under anchor: NSRect, in screen: NSRect) -> NSRect {
        let top = min(anchor.minY - gap, screen.maxY), height = min(size.height, max(top - screen.minY, 0))
        let x = max(screen.minX + margin, min(anchor.midX - size.width / 2, screen.maxX - margin - size.width))
        return NSRect(x: x.rounded(), y: (top - height).rounded(), width: size.width, height: height)
    }
    /// Where the pinned one was left, moved in; nil: that screen is gone.
    static func frame(_ size: CGSize, at place: CGPoint, on screens: [NSRect]) -> NSRect? {
        var frame = NSRect(origin: place, size: size)
        guard let screen = screens.first(where: { $0.contains(NSPoint(x: frame.midX, y: frame.midY)) }) else { return nil }
        frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
        frame.origin.y = max(screen.minY, min(frame.minY, screen.maxY - frame.height))
        return frame
    }

    private func place(_ panel: NSPanel, _ layout: ProcessSmallLayout) {
        isPlacing = true
        defer { isPlacing = false }
        let scale = ThemeRuntime.scale, screens = screens()
        let size = CGSize(width: (layout.size.width * scale).rounded(), height: (layout.size.height * scale).rounded())
        let kept = layout.isPinned ? layout.place.flatMap { Self.frame(size, at: $0, on: screens) } : nil
        let screen = anchor.flatMap { item in screens.first { $0.minX <= item.midX && item.midX <= $0.maxX && $0.minY <= item.maxY } } ?? screens.first
        if let kept {
            panel.setFrame(kept, display: false)
        } else if let screen {
            let under = anchor ?? NSRect(x: screen.midX, y: screen.maxY, width: 0, height: 0)
            panel.setFrame(Self.frame(size, under: under, in: screen), display: false)
        }
    }

    private func keepPlace() {
        guard !isPlacing, let panel, let model else { return }
        let scale = max(ThemeRuntime.scale, 0.1)
        model.keep(size: CGSize(width: panel.frame.width / scale, height: panel.frame.height / scale), place: model.layout.isPinned ? panel.frame.origin : nil)
    }

    func togglePin() {
        guard let model else { return }
        model.setPinned(!model.layout.isPinned)
        applyPin()
        keepPlace()
    }

    private func applyPin() {
        guard let panel, let model else { return }
        let isPinned = model.layout.isPinned
        panel.isMovable = isPinned
        panel.isMovableByWindowBackground = isPinned
        panel.level = isPinned ? .floating : .popUpMenu
        panel.collectionBehavior = isPinned ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.transient, .fullScreenAuxiliary, .ignoresCycle]
    }

    // MARK: what closes it

    /// Not while it is pinned, nor while a program that was asked to restart is awaited: closed, it would not open it again.
    private var staysOpen: Bool { model.map { $0.layout.isPinned || !$0.actions.restarting.isEmpty } ?? true }

    func clicked(at point: NSPoint, in window: NSWindow?) {
        guard let panel, !staysOpen, model?.isInMenu == false, window !== panel, anchor?.contains(point) != true else { return }
        close()
    }

    private func watch(_ panel: NSPanel) {
        func watch(_ name: Notification.Name, _ object: Any?, _ run: @escaping @MainActor () -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { _ in MainActor.assumeIsolated { run() } })
        }
        watch(NSWindow.willCloseNotification, panel) { [weak self] in self?.closed() }
        watch(NSWindow.didChangeOcclusionStateNotification, panel) { [weak self] in
            guard let self, let panel = self.panel else { return }
            model?.isCovered = isCovered(panel)
        }
        watch(NSWindow.didMoveNotification, panel) { [weak self] in if self?.model?.layout.isPinned == true { self?.keepPlace() } }
        watch(NSWindow.didEndLiveResizeNotification, panel) { [weak self] in self?.keepPlace() }
        // Any menu: that of a row, and the two of the bar.
        watch(NSMenu.didBeginTrackingNotification, nil) { [weak self] in self?.model?.isInMenu = true }
        watch(NSMenu.didEndTrackingNotification, nil) { [weak self] in self?.model?.isInMenu = false }
        unwatch = watchClicks { [weak self] in self?.clicked(at: $0, in: $1) }
    }

    private func closed() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        unwatch?()
        model?.stop()
        let gone = panel
        gone?.onKey = nil
        (observers, unwatch, panel, model, anchor) = ([], nil, nil, nil, nil)
        DispatchQueue.main.async { gone?.contentViewController = nil }
    }

    // MARK: keys

    /// true: the key is used. While a question is open it has the keys, all but Command-W.
    func take(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let model else { return false }
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if ProcessNSTableView.isCommand("w", event) {
            if !event.isARepeat { close() }
            return true
        }
        guard model.actions.question == nil else { return false }
        if ProcessNSTableView.isCommand("r", event) {
            if !event.isARepeat { model.refresh() }
            return true
        }
        switch (event.keyCode, held) {
        case (53, []):
            if !model.layout.isPinned, !event.isARepeat { close() }
            return true
        case (125, []): model.move(by: 1)
        case (126, []): model.move(by: -1)
        case (36, []), (76, []): if !event.isARepeat { model.goToProcess() }
        case (36, .command), (76, .command): if !event.isARepeat { model.showInFinder() }
        case (51, .command), (51, [.command, .option]): if !event.isARepeat { model.end(force: held.contains(.option)) }
        default: return false
        }
        return true
    }

    private static func build(_ model: ProcessSmallModel) -> ProcessSmallPanel {
        // keepsViews: a new theme or size leaves the list and its place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) {
            ProcessSmallView(model: model, actions: model.actions, pin: { model.onPin() })
        })
        hosting.sizingOptions = []
        let panel = ProcessSmallPanel(contentRect: NSRect(origin: .zero, size: ProcessSmallLayout.usualSize),
                                      styleMask: [.titled, .resizable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isExcludedFromWindowsMenu = true
        panel.contentViewController = hosting
        panel.title = "Process Inspector"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { panel.standardWindowButton(kind)?.isHidden = true }
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        let scale = ThemeRuntime.scale
        panel.minSize = NSSize(width: ProcessSmallLayout.leastSize.width * scale, height: ProcessSmallLayout.leastSize.height * scale)
        SettingsWindow.applyWindowOpacity(panel)
        return panel
    }
}

/// Takes the keys without making Prosper the active program.
final class ProcessSmallPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool { onKey?(event) == true || super.performKeyEquivalent(with: event) }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, onKey?(event) == true { return }
        super.sendEvent(event)
    }
}
