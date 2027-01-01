import AppKit
import StatsCore
import SwiftUI

/// #3094: one tab of the Process Inspector: a name, which is kept, and its view. A new tab is a new line in `all`.
@MainActor
struct ProcessTab {
    let name: String
    let view: @MainActor (ProcessInspectorModel) -> AnyView

    static let processes = ProcessTab(name: "Processes") { AnyView(ProcessListTab(model: $0).onDisappear { [weak model = $0] in model?.keysToTheOpenTab() }) }
    /// #3148
    static let services: ProcessTab = ProcessTab(name: ProcessServicesLive.name) { AnyView(ProcessServicesTab(live: $0.frame.services, model: $0)) }
    /// #3374
    static let network: ProcessTab = ProcessTab(name: ProcessNetworkLive.name) { AnyView(ProcessNetworkTab(live: $0.frame.network, model: $0)) }
    /// #3661
    static let disk: ProcessTab = ProcessTab(name: ProcessDiskLive.name) { AnyView(ProcessDiskTab(live: $0.frame.disk, model: $0)) }
    static let all: [ProcessTab] = tabs(hasDisk: ProcessDiskLive.feedOfApp != nil)
    static func tabs(hasDisk: Bool) -> [ProcessTab] { [processes, services, network] + (hasDisk ? [disk] : []) }
}

/// #3094: what stands around the table: which rows are shown, the open tab, keep on top, and who gets the keys next.
/// One per model. Without `goLive` it saves nothing and opens nothing.
@MainActor
final class ProcessFrame: ObservableObject {
    struct Settings: Equatable {
        var showsToolbar = true, showsStatusBar = true, isOnTop = false
        /// A name that is no tab (yet, or any more) is the first tab; it stays kept until another one is chosen.
        var tab = ""
        /// #3133: the small graphs of the toolbar that are switched off, by name.
        var graphsOff: Set<String> = []
        /// #3429: those of `ProcessToolGraph.extras` that are switched on.
        var graphsOn: Set<String> = []
        /// #3124: the rules of the View menu for the list, and what the status bar shows.
        var hides: Set<ProcessHideRule> = [], scrollsToNew = false
        var fields = ProcessStatusField.usual
        /// #3170: the buttons of the toolbar by name, with separators, and which of them have a text.
        var tools = ProcessToolList.usual, toolLabels = ProcessToolLabels.selected
        /// #3170: of the whole window, in percent.
        var opacity = Settings.opaque
        /// #3196: of the tree: see `ProcessTreeOption`.
        var sortsChildren = false, sortsRoots = false, foldsAtStart = false, sumsClosed = true
        /// #3361: see `ProcessGraphStyle`.
        var hasClassicGraphs = false
        /// #3238: the search box stands in its row; and the window opens with the keys in it.
        var hasSearchBox = true, startsInSearch = false
        /// #3233: the tip of a name has the arguments of its program.
        var tipsArguments = false
        /// #3543: the tabs by name as the person put them; empty: the usual order. See `ProcessTabOrder`.
        var tabOrder: [String] = []
        /// #3543: see `ProcessEndRule`, `ProcessMarkTime` and `ProcessInspectorModel.isBold`.
        var asksToEnd = true, markSeconds = ProcessMarkTime.usual, boldKinds: Set<ProcessRowKind> = []
        /// #3569: see `ProcessGraphSwitch`.
        var graphsHaveText = true, graphsHavePeak = true, graphsAreFixed = false
        /// #3569: the numbers of the whole Mac under the titles of the columns.
        var hasHeaderTotals = true

        static let opaque = 100, opacities = [100, 90, 80, 70, 60, 50, 40, 30, 20, 10]
        /// To the nearest one of the menu. What is not from 10 to 100 is opaque.
        static func opacity(stored: Any?) -> Int {
            guard let stored = stored as? Int, (10...opaque).contains(stored) else { return opaque }
            return (stored + 5) / 10 * 10
        }
    }
    /// Where Tab stops: the toolbar, or the menu row while the toolbar is hidden; the search field; the table.
    enum Stop: CaseIterable { case bar, search, table }

    @Published private(set) var settings = Settings() { didSet { if settings.showsToolbar != oldValue.showsToolbar { onGraphs?() } } }
    /// #3238: Command-F has brought the box, which is switched off.
    @Published fileprivate(set) var isSearchBrought = false
    var showsSearch: Bool { settings.hasSearchBox || isSearchBrought }
    /// Makes the views of what has just changed; the window sets it.
    var layOut: () -> Void = {}
    let numbers = ProcessStatusNumbers()
    var usualTabs: [ProcessTab] = ProcessTab.all
    /// #3543: in the order of the person.
    var tabs: [ProcessTab] {
        get { ProcessTabOrder.shown(usualTabs.map(\.name), settings.tabOrder).compactMap { name in usualTabs.first { $0.name == name } } }
        set { usualTabs = newValue }
    }
    /// #3543: puts a tab that is being dragged back; false: there is none. The row sets it.
    var cancelTabDrag: (() -> Bool)?
    /// #3148: what the tab Services shows, and whether it is the open one: then nothing acts on the programs of the hidden tab.
    let services: ProcessServicesLive = ProcessServicesLive()
    var isOnServices: Bool { tab.name == ProcessTab.services.name }
    /// #3374
    let network = ProcessNetworkLive()
    var isOnNetwork: Bool { tab.name == ProcessTab.network.name }
    /// The list of the open tab; nil: it is the tab Processes.
    var otherList: PlainList? { isOnServices ? services.list : isOnNetwork ? network.list : isOnDisk ? disk.list : nil }
    /// #3661
    let disk = ProcessDiskLive()
    var isOnDisk: Bool { tab.name == ProcessTab.disk.name }
    /// What the search field says on a tab with a list of its own.
    var searchWords: ServiceSearchField.Words { isOnNetwork ? .network : isOnDisk ? .disk : .services }
    /// Without a chosen one it is the first of the usual order: another tab dragged to the front does not open itself.
    var tab: ProcessTab { usualTabs.first { $0.name == settings.tab } ?? usualTabs.first ?? .processes }

    var keep: (Settings) -> Void = { _ in }
    var openSettings: () -> Void = {}
    /// #3100: System Information at this page; nil: where it was left. The window sets it.
    var openSystem: (String?) -> Void = { _ in }
    /// #3169: Comments and Highlights. The window sets it.
    var openNotes: () -> Void = {}
    /// #3234: Windows. The window sets it.
    var openWindows: () -> Void = {}
    /// #3430: Process Log. The window sets it.
    var openLog: () -> Void = {}
    /// #3375: Find Open Files. The window sets it.
    var openFindFiles: () -> Void = {}
    /// #3180, #3181: the window of this tool for this address. The answer: why not, or nil.
    var openNet: ProcessNetTool.Open = { _, _ in nil }
    /// #3184: the Whois window of an address or a name; likewise.
    var openWhois: (NetTarget) -> String? = { _ in nil }
    /// #3170: opens it, and says why it could not, or nil. `goLive` sets it.
    var openActivityMonitor: (@escaping @MainActor @Sendable (String?) -> Void) -> Void = { _ in }
    /// #3170
    let toolState = ProcessToolState()
    /// #3133: the history for the toolbar's graphs, asked for when one of them is on screen. The window sets it.
    var system: () -> SystemReading? = { nil }
    /// #3133: the history has a new sample; the toolbar sets it.
    var onSample: (() -> Void)?
    /// #3160: the small graphs that have a place on screen, by name; the toolbar sets it.
    var graphsShown: Set<String> = [] { didSet { if graphsShown != oldValue { onGraphs?() } } }
    /// #3429: other graphs have a place on screen, or the toolbar came or went. The window sets it.
    var onGraphs: (() -> Void)?
    /// #3429: what the history has to read for them beside the usual.
    var graphParts: Set<MacPart> { settings.showsToolbar && graphsShown.contains(ProcessToolGraph.gpu) ? [.gpu] : [] }
    let hover = ProcessHover()
    /// #3202: the facts of all programs. The window sets the one of the app before its views are made; without it there is none.
    var helper = ProcessHelperSwitch()
    /// #3561: likewise; without the one of the app the menu has no entry.
    var memory = ProcessMemoryDesk()
    /// #3150
    let finder = ProcessWindowFinder()
    /// #3167
    var saver = ProcessListSaver.shared
    /// Under this view.
    var popUp: (NSMenu, NSView) -> Void = { _, _ in }
    /// macOS's own "Keyboard navigation" is on: Tab then stops at every button, and the system has the order.
    var systemHasTab: () -> Bool = { false }
    /// #3124: a mouse button is down.
    var isPressed: () -> Bool = { false }
    /// The window sets both. `setOnTop` hears the kept value at once.
    var close: () -> Void = {}
    /// #3538: the window fills the screen; in or out of that. The window sets both.
    var isFull: () -> Bool = { false }, turnFull: () -> Void = {}
    var setOnTop: ((Bool) -> Void)? { didSet { setOnTop?(settings.isOnTop) } }
    /// #3170: likewise, for the main window alone.
    var setOpacity: ((Int) -> Void)? { didSet { setOpacity?(settings.opacity) } }
    /// Give the keys to the row of menus, or to the toolbar; the rows set them.
    var focusMenus: (() -> Void)?, focusTools: (() -> Void)?
    /// #3170: the toolbar has nothing for the arrows to stand on: it may be empty, or all of it grey.
    var toolsAreIdle: () -> Bool = { false }

    /// The app's window: the kept settings, the Settings pane, menus on screen.
    func goLive() {
        settings = Preferences.processInspectorFrame
        ProcessGraphStyle.take(settings)
        ProcessMarkTime.set(settings.markSeconds)
        keep = { Preferences.processInspectorFrame = $0 }
        openSettings = {
            LiveExtensionHostServices.shared.openSettings(extensionID: "com.prosper.processinspector", sectionID: "processinspector", anchor: nil)
        }
        popUp = { menu, view in menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view) }
        systemHasTab = { NSApp?.isFullKeyboardAccessEnabled ?? false }
        openActivityMonitor = { ProcessActivityMonitor.open($0) }
        services.goLive()
        network.goLive()        // #3374
        disk.goLive()           // #3661
        finder.seams = .live()
        isPressed = { NSEvent.pressedMouseButtons != 0 }
    }

    func stop() {
        finder.stop()
        services.stop()
        network.stop()
        disk.stop()
        keep = { _ in }
        openSettings = {}
        (openSystem, openNotes, openWindows, openFindFiles, openNet, openWhois) = ({ _ in }, {}, {}, {}, { _, _ in nil }, { _ in nil })
        openLog = {}
        popUp = { _, _ in }
        close = {}
        (isFull, turnFull) = ({ false }, {})
        layOut = {}
        (setOnTop, focusMenus, focusTools, cancelTabDrag) = (nil, nil, nil, nil)
        (setOpacity, openActivityMonitor, toolsAreIdle) = (nil, { _ in }, { false })
        (system, onSample, onGraphs, graphsShown) = ({ nil }, nil, nil, [])
        hover.clear()
        numbers.take(ProcessTotals())
        numbers.take(processes: nil)
        numbers.take(ProcessListNumbers())
    }

    func change(_ edit: (inout Settings) -> Void) {
        var new = settings
        edit(&new)
        guard new != settings else { return }
        let wasOnTop = settings.isOnTop, wasOpaque = settings.opacity, old = tab.name
        settings = new
        keep(new)
        ProcessGraphStyle.take(new)
        ProcessMarkTime.set(new.markSeconds)
        if tab.name != old {
            services.look()
            network.look()
            disk.look()
        }
        if new.isOnTop != wasOnTop { setOnTop?(new.isOnTop) }
        if new.opacity != wasOpaque { setOpacity?(new.opacity) }
    }

    /// Control-Tab and Shift-Control-Tab, round and round.
    func turnTab(back: Bool) {
        guard tabs.count > 1, let place = tabs.firstIndex(where: { $0.name == tab.name }) else { return }
        let next = tabs[(place + (back ? tabs.count - 1 : 1)) % tabs.count].name
        change { $0.tab = next }
    }
}

extension ProcessInspectorModel {
    /// Tab in one of the stops. false: the system has the order.
    func tab(from stop: ProcessFrame.Stop, back: Bool) -> Bool {
        guard !frame.systemHasTab(), !isAsking else { return false }
        let stops: [ProcessFrame.Stop] = frame.showsSearch ? [.bar, .search, .table] : [.bar, .table]       // #3238
        guard let place = stops.firstIndex(of: stop) else { return false }
        switch stops[(place + (back ? stops.count - 1 : 1)) % stops.count] {
        case .search: focusField?()
        case .table: focusTable?(false)
        case .bar: if frame.settings.showsToolbar, !frame.toolsAreIdle() { frame.focusTools?() } else { frame.focusMenus?() }
        }
        return true
    }

    // MARK: the search box (#3238)

    /// Command-F: the box gets the keys, and comes for this time when it is switched off.
    func find() {
        guard !isAsking else { return }
        if !frame.showsSearch { frame.isSearchBrought = true }
        frame.layOut()
        if let focusField { return focusField() }
        DispatchQueue.main.async { [weak self] in
            guard let self, !isAsking, frame.showsSearch else { return }
            frame.layOut()
            focusField?()
        }
    }

    /// Escape in the empty box: the keys go back to the table, and a box that is switched off goes away.
    func leaveSearch() { if frame.settings.hasSearchBox { focusTable?(false) } else { putSearchAway() } }

    /// The box is the same on every tab, so none keeps a search that nobody can see.
    private func putSearchAway() {
        focusTable?(false)
        type("")
        (frame.services.list.filter, frame.network.list.filter, frame.disk.list.filter) = ("", "", "")
        frame.isSearchBrought = false
        if !frame.showsSearch { focusField = nil }
    }

    func turnSearchBox() {
        let isOn = !frame.settings.hasSearchBox
        frame.change { $0.hasSearchBox = isOn }
        if isOn { frame.isSearchBrought = false } else { putSearchAway() }
        announce("Search Box, \(isOn ? "on" : "off")")
    }
}

/// #3094: the Process Inspector's window. Control-Tab is taken before AppKit moves the keys to another view with it.
final class ProcessNSWindow: ProcessFullScreenWindow {
    var onTurnTab: ((_ back: Bool) -> Void)?
    /// #3100: Command-I. By its letter, not its key: on Dvorak that key is C.
    var onSystem: (() -> Void)?
    /// #3167: Command-S.
    var onSave: (() -> Void)?
    /// #3375: Shift-Command-F.
    var onFindFiles: (() -> Void)?
    /// #3538: a question or a panel in the window has Escape first.
    var isAsking: () -> Bool = { false }
    /// #3543: Escape while a tab is dragged, before all others; false: none is.
    var onEscapeDrag: (() -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
           event.characters?.lowercased() == "i" || event.charactersIgnoringModifiers?.lowercased() == "i", let onSystem {
            if !event.isARepeat { onSystem() }
            return true
        }
        if let onFindFiles, event.type == .keyDown, event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .shift],
           event.characters?.lowercased() == "f" || event.charactersIgnoringModifiers?.lowercased() == "f" {
            if !event.isARepeat { onFindFiles() }
            return true
        }
        if let onSave, ProcessNSTableView.isCommand("s", event) {
            if !event.isARepeat { onSave() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 48, let onTurnTab {
            let held = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if held == .control || held == [.control, .shift] { return onTurnTab(held.contains(.shift)) }
        }
        if event.type == .keyDown, event.keyCode == 53, onEscapeDrag?() == true { return }
        if full.takesEscape(event, isAsking: isAsking()) { return }
        super.sendEvent(event)
    }
}
