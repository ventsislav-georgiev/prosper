import AppKit
import StatsCore
import SwiftUI

/// #3100: the window "System Information", one at a time. It exists only while the Process Inspector's extension is on.
@MainActor
final class SystemInfoWindow {
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.systemInformationWindow")
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 645 * scale, height: 464 * scale) }
    private static let frameName = "ProsperSystemInformationWindow"

    var extLive = false { didSet { if !extLive { window?.close() } } }
    private(set) var window: SystemInfoNSWindow?
    private(set) var model: SystemInfoModel?
    /// #3133: who led at each reading of the main window's list, and what opens such a program.
    var leaders: ProcessLeaderHistory?, openLeader: ProcessLeaderOpen?
    /// #3578: opens the window of an adapter.
    var openAdapter: SystemAdapterOpen?
    /// #3677: for the button of the page Memory.
    var caches: () -> SystemCaches = { SystemCaches() }
    private var observers: [NSObjectProtocol] = []

    // Seams: a row orders no window front, touches no saved frame and reads nothing of this Mac.
    var makeModel: () -> SystemInfoModel = {
        let speed = CPUSpeedReader()
        return SystemInfoModel(history: .shared, machine: SystemMachine(.current), read: SystemDetail.live(speed), page: Preferences.processInspectorSystemPage,
                        keep: { Preferences.processInspectorSystemPage = $0 }, isPerCore: Preferences.processInspectorSystemCores,
                        keepPerCore: { Preferences.processInspectorSystemCores = $0 },
                        order: Preferences.processInspectorSystemOrder, keepOrder: { Preferences.processInspectorSystemOrder = $0 },
                        health: NVMeSMART.readStartDisk, interval: Preferences.processInspectorSystemInterval,
                        keepInterval: { Preferences.processInspectorSystemInterval = $0 }, paced: { speed.expect(every: $0) })
    }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) || $0.isMiniaturized }
    var present: (NSWindow) -> Void = { DockPolicy.present($0) }
    var rememberFrame: (NSWindow) -> Void = { window in
        window.setFrameAutosaveName(SystemInfoWindow.frameName)
        if !window.setFrameUsingName(SystemInfoWindow.frameName) { window.centerOnScreen() }
    }
    var isOnTop: () -> Bool = { Preferences.processInspectorFrame.isOnTop }

    /// Opens the window or brings the open one to the front, at `page` or, without one, where it was left. false: the
    /// extension is off, nothing is built.
    @discardableResult
    func open(_ page: String? = nil) -> Bool {
        guard extLive else { return false }
        if let window {
            if let page { model?.turn(to: page) }
            present(window)
            return true
        }
        let model = makeModel()
        (model.leaders, model.openLeader, model.openAdapter) = (leaders, openLeader, openAdapter)
        model.caches = caches()
        let window = Self.build(model)
        if let page { model.turn(to: page) }
        rememberFrame(window)
        window.clampToContentMinSize()
        window.keep(onTop: isOnTop())
        (self.window, self.model) = (window, model)
        func watch(_ name: Notification.Name, _ run: @escaping @MainActor (NSWindow) -> Void) {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated { if let window { run(window) } }
            })
        }
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
            watch(name) { [weak self] in self?.model?.isCovered = self?.isCovered($0) ?? true }
        }
        watch(NSWindow.willCloseNotification) { [weak self] in self?.closed($0) }
        present(window)
        model.start()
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
        DispatchQueue.main.async {
            window.contentViewController = nil
            if !window.titlebarAccessoryViewControllers.isEmpty { window.removeTitlebarAccessoryViewController(at: 0) }
        }
    }

    private static func build(_ model: SystemInfoModel) -> SystemInfoNSWindow {
        // keepsViews: a new theme or size leaves the keyboard's place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { SystemInfoView(model: model) })
        hosting.sizingOptions = []
        let window = SystemInfoNSWindow(contentViewController: hosting)
        window.model = model
        window.title = "System Information"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.titlebarAppearsTransparent = true
        window.identifier = themedIdentifier
        window.collectionBehavior.insert(.fullScreenPrimary)        // #3538
        window.full.watch(window)
        let s = ThemeRuntime.scale
        window.setContentSize(NSSize(width: 900 * s, height: 590 * s))
        window.contentMinSize = contentMinSize(scale: s)
        SettingsWindow.applyWindowOpacity(window)
        window.isReleasedWhenClosed = false
        window.addTitlebarAccessoryViewController(SystemRefreshBar.accessory(model))
        return window
    }
}

/// #3100: a graph of the summary or a row of the left column: up and down go from one to the next.
@MainActor
protocol SystemStop: NSView {
    var name: String { get }
}

/// #3100: the window's keys. Escape and Command-W close it, 1 to 9 open a section, Command-[ and Backspace go back, up and
/// down go through the sections, Tab through every graph. #3138: S turns the graphs of the cores on and off, up and down go
/// from one of them to the next; #3141: for Tab they are one stop. #3429: Command-R and Command-P, as in the main window.
/// #3538: Control-Command-F and F11 fill the screen, and there Escape leaves that first.
final class SystemInfoNSWindow: ProcessFullScreenWindow {
    weak var model: SystemInfoModel?
    /// The keys 1 to 9 of the upper row, also on a keyboard whose digits need Shift.
    private static let digits: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, take(event) { return }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option],
           event.keyCode == 126 || event.keyCode == 125, moveChosen(by: event.keyCode == 126 ? -1 : 1) { return true }
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.keyCode == 33 || event.charactersIgnoringModifiers == "[" { return back() }
        // Held down each counts once.
        if ProcessNSTableView.isCommand("r", event), let model {
            if !event.isARepeat { model.refreshNow() }
            return true
        }
        if ProcessNSTableView.isCommand("p", event), let model {
            if !event.isARepeat { model.togglePause() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    private func take(_ event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 48, held.isEmpty || held == .shift { return goOn(in: tabStops, by: held == .shift ? -1 : 1, isRound: true) }
        guard held.isEmpty else { return false }
        switch event.keyCode {
        case 125 where firstResponder is SystemAdapterLinesView, 126 where firstResponder is SystemAdapterLinesView:       // #3578
            (firstResponder as? SystemAdapterLinesView)?.move(by: event.keyCode == 126 ? -1 : 1)
            return true
        case 126: return goOn(in: likeFocus, by: -1, isRound: false)
        case 125: return goOn(in: likeFocus, by: 1, isRound: false)
        case 53:
            // #3147: during a drag it ends only that.
            if let drag = model?.drag, drag.now != nil { model?.cancelDrag() } else if !full.takesEscape(event, isAsking: false), !event.isARepeat { performClose(nil) }
            return true
        case 51:
            if !event.isARepeat { _ = back() }
            return true
        case 115, 116, 119, 121: return scroll(event.keyCode)
        case _ where isCoresKey(event): return turnCores(event)
        default:
            let place = event.charactersIgnoringModifiers.flatMap { Int($0) } ?? Self.digits.firstIndex(of: event.keyCode).map { $0 + 1 }
            guard let model, let place, (1...9).contains(place) else { return false }
            let sections = model.shown
            if place <= sections.count { turn(to: sections[place - 1].name) }
            return true
        }
    }

    /// #3147: the section the keys stand on, else that of the page. false: there is none.
    private func moveChosen(by step: Int) -> Bool {
        guard let model else { return false }
        let focused = (firstResponder as? any SystemMovable)?.name, names = model.shown.map(\.name)
        guard let name = [focused, model.page].compactMap({ $0 }).first(where: names.contains) else { return false }
        if model.move(name, by: step), focused != nil {
            DispatchQueue.main.async { [weak self] in
                self?.contentView?.layoutSubtreeIfNeeded()
                self?.focus(focused)
            }
        }
        return true
    }

    /// S, or the key in its place where the keyboard writes no Latin letters.
    private func isCoresKey(_ event: NSEvent) -> Bool {
        guard model?.page == SystemSection.cpu.name else { return false }
        let text = event.charactersIgnoringModifiers?.lowercased() ?? ""
        return text == "s" || event.keyCode == 1 && !text.allSatisfy(\.isASCII)
    }

    /// The graph the keys stood on is gone then: they go on at the row of the page.
    private func turnCores(_ event: NSEvent) -> Bool {
        guard !event.isARepeat, let model, model.turnCores(), firstResponder is ProcessGraphView, !(firstResponder is any SystemStop) else { return true }
        turn(to: model.page)
        return true
    }

    /// #3137: the page's table, if it is longer than its room. The keys stand on no line of it, so these move it from anywhere.
    private func scroll(_ code: UInt16) -> Bool {
        func first(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.reduce(nil) { $0 ?? first($1) } }
        guard let scroll = contentView.flatMap(first), let document = scroll.documentView else { return false }
        let clip = scroll.contentView, page = clip.bounds.height, most = max(0, document.frame.height - page)
        let wanted = switch code {
        case 115: CGFloat(0)
        case 119: most
        case 116: clip.bounds.minY - page
        default: clip.bounds.minY + page
        }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(wanted, 0), most)))
        scroll.reflectScrolledClipView(clip)
        return true
    }

    private func back() -> Bool {
        guard let model, model.page != nil else { return false }
        turn(to: nil)
        return true
    }

    /// From the keyboard: the keys go on where the page is, and back in the summary to the graph it came from.
    func turn(to name: String?) {
        model?.turn(to: name)
        DispatchQueue.main.async { [weak self] in
            guard let self, let model = self.model else { return }
            contentView?.layoutSubtreeIfNeeded()
            focus(model.page ?? model.previous)
        }
    }

    private func focus(_ name: String?) {
        let marks = stops.compactMap { $0 as? any SystemStop }
        if let stop = marks.first(where: { $0.name == name }) ?? marks.first { makeFirstResponder(stop) }
    }

    /// What up and down go through: the graphs of the cores from one of them, else the sections.
    private var likeFocus: [NSView] {
        firstResponder is SystemCoreView ? stops.filter { $0 is SystemCoreView } : stops.filter { $0 is any SystemStop }
    }

    /// #3141: what Tab goes through: every stop, but of the cores only one.
    private var tabStops: [NSView] {
        let stops = self.stops
        let cell = stops.lazy.compactMap { $0.superview as? SystemCoreGridView }.first?.tabCell
        return stops.filter { !($0 is SystemCoreView) || $0 === cell }
    }

    /// Everything the keys can stand on: the left column from top to bottom, then the page line by line.
    private var stops: [NSView] {
        func all(_ view: NSView) -> [NSView] {
            if view is any SystemStop || view is ProcessGraphView || view is SystemSwitchView || view is SystemCachesButton || view is SystemAdapterLinesView { return view.acceptsFirstResponder ? [view] : [] }
            return view.subviews.flatMap(all)
        }
        guard let contentView else { return [] }
        return all(contentView).map { view in
            let frame = view.convert(view.bounds, to: nil)
            return (view, [view is SystemRowView ? 0 : 1, -frame.maxY.rounded(), frame.minX] as [CGFloat])
        }.sorted { $0.1.lexicographicallyPrecedes($1.1) }.map(\.0)
    }

    private func goOn(in stops: [NSView], by step: Int, isRound: Bool) -> Bool {
        guard !stops.isEmpty else { return false }
        guard let at = stops.firstIndex(where: { $0 === firstResponder }) else {
            focus(model?.page)
            return true
        }
        let next = isRound ? (at + step + stops.count) % stops.count : min(max(at + step, 0), stops.count - 1)
        return makeFirstResponder(stops[next])
    }
}
