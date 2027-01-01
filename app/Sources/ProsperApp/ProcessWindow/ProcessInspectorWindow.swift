import AppKit
import Combine
import ProsperEngineKernel
import ProsperShortcuts
import ServiceManagement
import StatsCore
import SwiftUI

/// #3021: the Process Inspector's own window, one at a time, built on open and torn down on close as
/// `MarketplaceWindow` is: a closed window leaves no view, model, timer or watch behind. It exists only
/// while its extension is on (`extLive`); turning the extension off closes it.
@MainActor
final class ProcessInspectorWindow {
    static let shared: ProcessInspectorWindow = {
        let shared = ProcessInspectorWindow()
        shared.history = .shared
        shared.details.services.book.make = { (ProcessServicesLive.newReader(), ProcessServicesLive.live().doer) }
        shared.details.services.book.makeItems = { ProcessServicesLive.loginItems() }
        shared.details.services.book.openSettings = { SMAppService.openSystemSettingsLoginItems() }
        shared.details.services.book.reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        shared.details.stuck.reveal = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        shared.details.sessions.tools = .live()
        shared.notes.goLive()
        shared.windowBook.goLive()
        shared.windowList.goLive(shared.windowBook)
        shared.log.goLive()
        shared.ended.goLive()
        shared.fileFinder.goLive()
        shared.background.goLive()
        shared.notices.goLive()
        shared.pings.tools = .live()
        shared.traces.tools = .live()
        shared.whois.tools = .live()
        shared.adapters.goLive()
        shared.details.allFacts.goLive()
        shared.details.memory.use(.live(), isOffered: ProcessLabGate.isOffered, isOn: Preferences.processInspectorMemory)       // #3561
        if shared.details.memory.isOffered { Task.detached(priority: .utility) { SaveMemoryRun.sweep() } }        // #3563
        shared.lab = .shared
        return shared
    }()
    /// AppDelegate.applyThemedWindowSizing finds the open window by this.
    static let themedIdentifier = NSUserInterfaceItemIdentifier("prosper.processInspectorWindow")
    static func contentMinSize(scale: CGFloat) -> NSSize { NSSize(width: 560 * scale, height: 360 * scale) }

    /// com.prosper.processinspector is on and trusted; AppDelegate sets it at launch and at each change.
    var extLive = false {
        didSet {
            details.extLive = extLive
            system.extLive = extLive
            notes.extLive = extLive
            windowList.extLive = extLive
            log.extLive = extLive
            ended.extLive = extLive
            fileFinder.extLive = extLive
            background.extLive = extLive
            notices.extLive = extLive
            pings.extLive = extLive
            traces.extLive = extLive
            whois.extLive = extLive
            adapters.extLive = extLive
            small.extLive = extLive          // #3441
            stacks.extLive = extLive
            if !extLive { window?.close() }
            details.allFacts.setLive(extLive)
            if !extLive { leaders.removeAll() }
            if !extLive { (awaited, noticed) = (nil, nil) }
            if !extLive { ControlProcesses.macTools.kept.withLock { $0 = nil } }       // #3456
            if !extLive { ProcessServicesLive.liveItems = nil }       // #3658
        }
    }
    /// #3122: the windows of single programs. They stay when this one closes, and read for themselves then.
    let details: ProcessDetailWindows
    /// #3100: the window System Information. It stays when this one closes.
    let system = SystemInfoWindow()

    /// #3569: a switch of the graphs, from any window. The main window has the settings while it is open.
    func turn(_ one: ProcessGraphSwitch) {
        if let model { return model.frame.change { $0[keyPath: one.path].toggle() } }
        var kept = Preferences.processInspectorFrame
        kept[keyPath: one.path].toggle()
        Preferences.processInspectorFrame = kept
        ProcessGraphStyle.take(kept)
    }
    /// #3169: the window Comments and Highlights. It stays when this one closes.
    let notes = ProcessNoteWindow()
    /// #3234: the window Windows, with every window of the Mac. It stays when this one closes.
    let windowList = ProcessWindowListWindow()
    /// #3430: the window Process Log with the log itself, and the small windows of ended programs. They stay when this one closes.
    let log = ProcessLogWindow(), ended = ProcessEndedWindows()
    /// #3369: the titles of the windows and the apps that take no events: one reading for this window, the list of windows and
    /// the windows of single programs.
    let windowBook: ProcessWindowBook
    /// #3375: the window Find Open Files. It stays when this one closes.
    let fileFinder = ProcessFileFinderWindow()
    /// #3168: the programs that are always in the background, also while no window is open.
    let background = ProcessBackgroundKeeper()
    /// #3442: notices of programs and services, also while no window is open. They hear of programs from the log.
    private(set) lazy var notices = ProcessNotices(log.book)
    /// #3180: the Ping windows. They stay when this one closes.
    let pings = ProcessPingWindows()
    /// #3181: the Traceroute windows; likewise.
    let traces = ProcessTraceWindows()
    /// #3184: the Whois windows; likewise.
    let whois = ProcessWhoisWindows()
    /// #3578: the windows of single network adapters; likewise.
    let adapters = SystemAdapterWindows()
    /// #3235: the window Search Stacks; likewise.
    let stacks: ProcessStackSearchWindow
    func openNet(_ tool: ProcessNetTool, _ found: NetFound) -> String? {
        switch tool {
        case .ping: pings.open(found)
        case .trace: traces.open(found)
        case .whois: whois.open(.address(found.used))
        }
    }
    /// #3441: the small window of the menu bar item. It stays when this one closes, and reads for itself then.
    let small = ProcessSmallWindow()
    /// #3210: for "Open in Process Lab". nil, as in a row's own window: there is no such entry.
    var lab: ProcessLabGate?
    /// #3100: held while this window can be seen, so that System Information opens with full graphs. nil, as in a row's own window: none.
    var history: MacHistory?
    /// #3133: who led at each reading of the list. It stays when the window closes; only a reading of the list adds to it.
    let leaders = ProcessLeaderHistory()
    private var token: MacHistory.Token?, heldParts: Set<MacPart> = []
    private func holdHistory(_ isSeen: Bool) {
        if !isSeen { token?.release() }
        // #3429: the GPU is read only while its graph is on screen. The new token is there before the old one goes: no gap.
        let parts = model?.frame.graphParts ?? []
        token = !isSeen ? nil : token != nil && parts == heldParts ? token
            : history?.hold(parts) { [weak self] in self?.model?.frame.onSample?() }
        heldParts = parts
        if !isSeen { model?.frame.hover.clear() }
    }

    init(details: ProcessDetailWindows = ProcessDetailWindows()) {
        self.details = details
        windowBook = details.windowBook
        stacks = ProcessStackSearchWindow(details.stuck)
        stacks.goToThread = { [weak details] in details?.open($0, thread: $1) }
        details.allFacts.tell = { [weak self] in self?.model?.announce($0) }
        details.allFacts.isWanted = { [weak self] in self.map { $0.window != nil || $0.details.count > 0 } ?? false }
        details.hasMain = { [weak self] in self?.model != nil }
        small.join(self)            // #3441
        system.leaders = leaders
        system.caches = { [allFacts = details.allFacts] in SystemCaches(allFacts) }       // #3677
        system.openLeader = { [weak self] in self?.open($0) }
        system.openAdapter = { [weak self] in _ = self?.adapters.open(SystemAdapterAsked(id: $0.id, name: $0.ownName)) }
        details.services.book.tab = { [weak self] in self?.model?.frame.services }
        details.services.book.goToProgram = { [weak self] in self?.goToProgram($0, $1) }
        notes.goToProgram = { [weak self] in self?.goToProgram($0, $1) }
        windowList.goToProcess = { [weak self] in self?.goToProgram($0, $1) }
        log.openEntry = { [weak self] in self?.open($0) }
        log.present = { [weak self] in self?.present($0) }
        ended.present = { [weak self] in self?.present($0) }
        notices.open = { [weak self] in self?.open($0) }
        stacks.goToProgram = { [weak self] in self?.goToProgram($0, $1) }
        fileFinder.goToProcess = { [weak self] in self?.goToProgram($0, $1) }
        fileFinder.openProperties = { [weak self] in self?.open($0.id, named: $0.name) }
        notes.trouble = background.$trouble.eraseToAnyPublisher()
        details.openNet = { [weak self] in self?.openNet($0, $1) }
        traces.openNet = { [weak self] in self?.openNet($0, $1) }
        details.startMainGPU = { [weak self] in self?.model?.startGPU() }
        details.sessions.isWanted = { [weak self] in self.map { $0.model?.wantsSessions == true || $0.details.showsSession } ?? false }
        details.sessions.onAnswer = { [weak self] in
            self?.model?.sessionsChanged()
            self?.details.takeSessions()
        }
        details.isFed = { [weak self] in self?.model.map { !$0.refresh.isPaused && !$0.isCovered } ?? false }
    }

    /// #3155: the process that a service window asked for while this window was closed: chosen after the first reading.
    private var awaited: (pid: Int32, tell: (String) -> Void)?
    private func goToProgram(_ pid: Int32, _ tell: @escaping (String) -> Void) -> String? {
        if let model, let window {
            if let why = model.goToProgram(pid) { return why }
            present(window)
            return nil
        }
        guard show() else { return "the Process Inspector is off" }
        awaited = (pid, tell)
        return nil
    }
    /// #3441: from the small window: an app with its helpers. All of them are chosen, those that are still there.
    func goToPrograms(_ ids: [ProcessIdentity]) -> String? {
        if let model, let window {
            if let why = model.goToPrograms(ids) { return why }
            present(window)
            return nil
        }
        guard show() else { return "the Process Inspector is off" }
        awaitedGroup = ids
        return nil
    }
    private var awaitedGroup: [ProcessIdentity]?
    private func goToAwaitedGroup() {
        guard let ids = awaitedGroup else { return }
        awaitedGroup = nil
        DispatchQueue.main.async { [weak self] in _ = self?.model?.goToPrograms(ids) }
    }
    private func goToAwaited() {
        guard let (pid, tell) = awaited else { return }
        awaited = nil
        // The rows are put in order right after this.
        DispatchQueue.main.async { [weak self] in if let why = self?.model?.goToProgram(pid) { tell("Go to Program: \(why)") } }
    }

    /// #3155: what the menu of a process has for its service. It knows only what was read before.
    private func serviceItem(_ row: ProcessRow) -> NSMenuItem? {
        guard let model, let job = details.services.book.service(of: row) else { return nil }
        let id = row.id
        return ServiceMenu.item(job, .init(
            actions: model.frame.services.actions,
            goTo: { [weak model] in model?.frame.services.goTo($0) },
            open: { [weak self] in self?.details.services.open($0) },
            tell: { [weak model] in model?.actions.tell(id, $0) }))
    }

    /// #3133: for the graphs of the toolbar, which show only the newest.
    private func reading() -> SystemReading? {
        guard let history else { return nil }
        var reading = SystemReading(machine: machine)
        reading.take(history.samples(), leaders, last: ProcessToolGraph.samples)
        return reading
    }

    /// #3133: opens the window of the program that led, also while this window is closed: that one program is read once.
    /// The answer: why not, or nil.
    func open(_ leader: ProcessLeader) -> String? { open(leader.id, named: leader.name) }
    private func open(_ id: ProcessIdentity, named name: String) -> String? {
        switch look(id) {
        case .there(let row, let parent) where row.id == id && row.state != .zombie: return details.open(row, [row] + [parent].compactMap { $0 })
        case .there, .ended: return openEnded(id, named: name)
        case .failed: return "\(ProcessText.shown(name)) could not be read"
        }
    }

    /// #3430: the program of a line of the log: its own window while it runs, else what is known of it. Its number may be another one's now.
    private func open(_ entry: ProcessLogEntry) -> String? {
        guard let id = entry.id else { return "it ended before Prosper could ask macOS who it was" }
        if entry.kind != .ended {
            switch look(id) {
            case .there(let row, let parent) where row.id == id && row.state != .zombie: return details.open(row, [row] + [parent].compactMap { $0 })
            case .there, .ended: break
            case .failed: return "macOS did not answer"
            }
        }
        return openEnded(id, entry: entry)
    }

    /// #3430: the small window of a program that has ended, with all that the log, the list and `entry` know of it.
    private func openEnded(_ id: ProcessIdentity, named name: String? = nil, row: ProcessRow? = nil, entry: ProcessLogEntry? = nil) -> String? {
        ended.open(ProcessEnded(id: id, name: name, row: row, entry: entry, end: log.book.end(of: id)))
    }

    // MARK: a click on a notice (#3442)

    /// The program of a notice, until a reading of the list has it. `left`: so many readings more; one may have begun before.
    private var noticed: (id: ProcessIdentity, name: String, left: Int)?

    private func open(_ target: ProcessNoticeTarget) {
        switch target {
        case .program(let id, let name):
            // Its number may be another one's now.
            switch look(id) {
            case .there(let now, _) where now.id == id && now.state != .zombie: goTo(id, name)
            case .there, .ended: _ = openEnded(id, named: name)
            case .failed: if show() { model?.actions.tell(id, "\(name): macOS did not answer") }
            }
        case .ended(let id, let name): _ = openEnded(id, named: name)
        case .log: log.open()
        case .service(let path, let label):
            guard show(), let model else { return }
            let job = LaunchJob.asked(path: path, label: label, isOfMac: path.hasPrefix("/Library/LaunchDaemons/"))
            if let why = model.frame.services.goTo(job) { model.frame.services.actions.tell(job.id, "\(label): \(why)") }
        case .services: if show() { model?.frame.change { $0.tab = ProcessServicesLive.name } }
        }
    }

    private func goTo(_ id: ProcessIdentity, _ name: String) {
        let wasOpen = model != nil
        guard show(), let model else { return }
        if wasOpen, model.goToProgram(id.pid, id) == nil { return }
        noticed = (id, name, 2)
        if wasOpen { model.refreshNow() }
    }
    private func goToNoticed(_ rows: [ProcessRow]) {
        guard let (id, name, left) = noticed else { return }
        guard rows.contains(where: { $0.id == id }) || left <= 1 else {
            noticed = (id, name, left - 1)
            model?.refreshNow()
            return
        }
        noticed = nil
        // The rows are put in order right after this.
        DispatchQueue.main.async { [weak self] in
            guard let self, let model, let why = model.goToProgram(id.pid, id) else { return }
            if case .there(let now, _) = look(id), now.id == id, now.state != .zombie { model.actions.tell(id, "\(name): \(why)") } else { _ = openEnded(id, named: name) }
        }
    }

    private(set) var window: NSWindow?
    /// The open window's reader; none while no window is open.
    private(set) var model: ProcessInspectorModel?
    private var closeObserver: NSObjectProtocol?
    private var coverObserver: NSObjectProtocol?

    // Seams: a row orders no window front, touches no saved frame and reads no real process.
    lazy var machine = SystemMachine(.current)
    var look: (ProcessIdentity) -> ProcessLook = ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }.look
    lazy var makeModel: () -> ProcessInspectorModel = { [helper = details.helper.source, flows = details.flows] in
        let model = ProcessInspectorModel(flows: flows, helper: helper, makers: .live, interval: Preferences.processInspectorInterval, keep: { Preferences.processInspectorInterval = $0 },
                              columns: Preferences.processInspectorColumns, keepColumns: { Preferences.processInspectorColumns = $0 },
                              sets: Preferences.processInspectorColumnSets, keepSets: { Preferences.processInspectorColumnSets = $0 },
                              notes: .live, readArguments: ProcessDetailSource.live { try? BoundedFileRead.data(URL(fileURLWithPath: $0), maxBytes: $1) }.arguments,
                              coloursOff: Preferences.processInspectorColoursOff, keepColours: { Preferences.processInspectorColoursOff = $0 })
        model.frame.goLive()
        model.frame.network.others = SocketListBook(helper)     // #3650
        model.takeKeptLook()
        model.argumentBook = ProcessArgumentBook(.live)     // #3233
        model.actions.windows = .live()
        model.actions.engine = { Preferences.processInspectorSearchEngine }
        return model
    }
    var isCovered: (NSWindow) -> Bool = { !$0.occlusionState.contains(.visible) }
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
        defer { details.allFacts.look() }
        if let window {
            present(window)
            return true
        }
        let model = makeModel()
        model.frame.helper = details.allFacts
        details.lendOthers(model.actions)
        model.frame.services.actions.root = .live(details.allFacts)       // #3679
        model.frame.memory = details.memory
        model.history = details.history
        model.onReading = { [weak self, weak model] in
            if let model { self?.details.take($0, isCovered: model.isCovered, interval: model.refresh.interval.time) }
            self?.details.services.book.readFirst()
            if let model { self?.details.services.book.serve(model, $0) }   // #3232
            if let model { self?.windowBook.serve(model) }      // #3369
            self?.notes.model?.take($0)
            self?.log.book.take($0)        // #3430
            if let model { self?.small.take($0, model.totals) }     // #3441
            self?.goToAwaited()
            self?.goToAwaitedGroup()        // #3441
            self?.goToNoticed($0)          // #3442
        }
        model.actions.service = { [weak self] in self?.serviceItem($0) }
        model.backgroundRefusal = { [weak self] row in self.flatMap { $0.background.refusal(row) } }        // #3183
        model.frame.services.onAnswer = { [weak self] in self?.details.services.book.take($0, began: $1, at: $2) }
        model.frame.services.openProperties = { [weak self] in self?.details.services.open($0) }
        model.frame.services.openItem = { [weak self] in self?.details.services.open($0) }     // #3651
        model.frame.services.onUnseen = { [weak self] in self?.details.services.book.changed() }
        model.frame.services.known = { [weak self] id in self?.details.services.book.last?.jobs.first { $0.id == id } }
        model.leaders = leaders
        model.sessions = details.sessions
        model.windowBook = windowBook
        model.services = { [weak self] in self?.details.services.book.programs }
        model.alsoReads = { [weak self] in
            var reads: ProcessReads = self?.details.showsGPU == true ? [.gpu, .network] : []
            if self?.details.showsSession == true { reads.insert(.sessions) }
            reads.formUnion(self?.small.wanted ?? [])       // #3441
            return reads
        }
        model.frame.system = { [weak self] in self?.reading() }
        model.frame.onGraphs = { [weak self] in if let self, token != nil { holdHistory(true) } }
        model.actions.properties = { [weak self] in self?.details.open($0, $1) }
        model.actions.ended = { [weak self, weak model] id in
            guard let self, let row = model?.marks.ended[id]?.row else { return nil }
            return openEnded(id, row: row)
        }
        model.actions.stuck = { [weak self] in self?.details.stuck.open($0) }
        model.actions.stacks = { [weak self] in self?.stacks.open($0) }
        model.actions.lab = { [weak self, weak model] row in self?.lab?.item(row) { model?.actions.tell(row.id, $0) } }
        let win = Self.build(model)
        rememberFrame(win)
        win.clampToContentMinSize()
        window = win
        self.model = model
        log.follow(isMainOpen: true)
        details.services.book.isDue = true
        model.frame.close = { [weak win] in win?.close() }
        model.frame.isFull = { [weak win] in win?.full.isFull == true }
        model.frame.turnFull = { [weak win] in win?.full.turn() }
        model.frame.finder.window = win
        model.frame.setOnTop = { [weak self, weak win] in
            self?.system.follow(onTop: $0)
            self?.details.follow(onTop: $0)
            self?.notes.follow(onTop: $0)
            self?.windowList.follow(onTop: $0)
            self?.log.follow(onTop: $0)
            self?.ended.follow(onTop: $0)
            self?.fileFinder.follow(onTop: $0)
            self?.pings.follow(onTop: $0)
            self?.traces.follow(onTop: $0)
            self?.whois.follow(onTop: $0)
            self?.adapters.follow(onTop: $0)
            self?.stacks.follow(onTop: $0)
            win?.keep(onTop: $0)   // last: whatever macOS does with the order at a new level, this window is in use
        }
        model.frame.setOpacity = { [weak win] in win?.alphaValue = CGFloat($0) / 100 }
        model.frame.openSystem = { [weak self] in self?.system.open($0) }
        model.frame.openNotes = { [weak self] in self?.notes.open() }
        model.frame.openWindows = { [weak self] in self?.windowList.open() }
        model.frame.openLog = { [weak self] in self?.log.open() }
        model.frame.openFindFiles = { [weak self] in self?.fileFinder.open() }
        model.frame.openNet = { [weak self] in self?.openNet($0, $1) }
        model.frame.openWhois = { [weak self] in self?.whois.open($0) }
        model.choice.address.lookUp = { [weak self] in self?.pings.tools.lookUp($0, $1) ?? {} }
        win.onSystem = { [weak model] in if let model { ProcessCommand.systemInfo(nil).run(in: model) } }
        win.onSave = { [weak model] in if let model { ProcessCommand.save.run(in: model) } }
        win.onFindFiles = { [weak model] in if let model { ProcessCommand.findFiles.run(in: model) } }
        coverObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: win, queue: .main
        ) { [weak self, weak win] _ in
            MainActor.assumeIsolated {
                guard let self, let win else { return }
                self.model?.isCovered = self.isCovered(win)
                self.holdHistory(!self.isCovered(win))
            }
        }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: win, queue: .main
        ) { [weak self, weak win] _ in
            MainActor.assumeIsolated {
                guard let self, let win else { return }
                if let obs = self.closeObserver { NotificationCenter.default.removeObserver(obs) }
                self.closeObserver = nil
                if let obs = self.coverObserver { NotificationCenter.default.removeObserver(obs) }
                self.coverObserver = nil
                self.holdHistory(false)
                self.model?.stop()
                if let model = self.model { self.details.services.book.leave(model) }       // #3232
                self.model = nil
                self.window = nil
                self.log.follow(isMainOpen: false)
                self.awaited = nil
                self.awaitedGroup = nil
                self.noticed = nil
                self.details.services.book.rest()
                self.details.sessions.settle()
                self.details.history.freeAllNotHeld()
                DockPolicy.windowDidHide(win)
                win.setFrameAutosaveName("")   // frees the name for a window opened before this one is gone
                DispatchQueue.main.async { win.contentViewController = nil }
            }
        }
        model.frame.layOut = { [weak win] in win?.contentView?.layoutSubtreeIfNeeded() }        // #3238
        if model.frame.settings.startsInSearch { model.find() }      // before the window can be seen: the first key typed is for it
        present(win)
        self.model?.start()
        holdHistory(true)
        return true
    }

    /// The shortcut follows WindowToggle's rule, as every other window's does: a focused window closes.
    func toggleFromShortcut() {
        WindowToggle.apply(window, open: { show() }, focus: { show() }, close: { window?.close() })
    }

    private static func build(_ model: ProcessInspectorModel) -> ProcessNSWindow {
        // keepsViews: a new theme or size leaves the table, its selection and its scroll place alone.
        let hosting = NSHostingController(rootView: Themed(keepsViews: true) { ProcessInspectorView(model: model) })
        hosting.sizingOptions = []   // #1933: the window's size and minimum are set below, not by SwiftUI
        let win = ProcessNSWindow(contentViewController: hosting)   // closes on Command-W
        win.onTurnTab = { [weak model] back in if model?.isAsking == false { model?.frame.turnTab(back: back) } }
        win.title = "Process Inspector"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.titlebarAppearsTransparent = true
        win.identifier = themedIdentifier
        win.collectionBehavior.insert(.fullScreenPrimary)       // #3538
        win.full.watch(win)
        win.isAsking = { [weak model] in model?.isAsking == true }
        win.onEscapeDrag = { [weak model] in model?.frame.cancelTabDrag?() == true }        // #3543
        let s = ThemeRuntime.scale
        win.setContentSize(NSSize(width: 980 * s, height: 640 * s))
        win.contentMinSize = contentMinSize(scale: s)
        SettingsWindow.applyWindowOpacity(win)
        win.isReleasedWhenClosed = false
        return win
    }
}

/// #3094: from top to bottom: menus, toolbar, tabs, the open tab, the details card and what could not be ended, status bar.
struct ProcessInspectorView: View {
    let model: ProcessInspectorModel
    @ObservedObject private var frame: ProcessFrame

    init(model: ProcessInspectorModel) {
        self.model = model
        _frame = ObservedObject(wrappedValue: model.frame)
    }
    private var behind: ProcessBehindPanel { ProcessBehindPanel(choice: model.choice) }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                ProcessMenuRow(model: model, frame: frame)
                if frame.settings.showsToolbar { ProcessToolbar(model: model, actions: model.actions, frame: frame) }
                ProcessTabRow(model: model, frame: frame)
            }
            .modifier(behind)
            frame.tab.view(model)
                .id(frame.tab.name)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // #3148: they are about programs of the tab Processes, and have buttons.
            if frame.otherList == nil {
                ProcessCard(actions: model.actions).modifier(behind)
                ProcessEndResults(actions: model.actions).modifier(behind)
            }
            // #3155: on both tabs: the menu of a process starts and stops services too.
            Group {
                ServiceResults(actions: frame.services.actions, job: { [weak model] in model?.frame.services.known($0) }).modifier(behind)
            }
            if frame.settings.showsStatusBar { ProcessStatusBar(model: model).modifier(behind) }
        }
        .overlay { ProcessHoverLayer(hover: frame.hover) }
        .overlay { ProcessQuestionLayer(actions: model.actions) }
        .overlay { ServiceQuestionLayer(actions: frame.services.actions) }
        .overlay { ProcessColumnLayer(choice: model.choice) }
        .background(SettingsBackground())
    }
}

extension NSWindow {
    /// #3166: Keep on Top, for every window of the Process Inspector: when it opens and when the switch turns. Only the
    /// level: nothing is ordered to the front and no window takes the keys.
    /// #3538: a window that can fill the screen sets it itself, for in full screen it is the usual one.
    func keep(onTop: Bool) { if let window = self as? ProcessFullScreenWindow { window.full.isOnTop = onTop } else { level = onTop ? .floating : .normal } }
}

/// #3021: Settings › Process Inspector, under the manifest's header: the shortcut, and nothing more.
struct ProcessInspectorPane: View {
    static let subtitle = "Opens the window, or closes it when it is in front. The default key stays off while another shortcut of yours uses it."
    @State private var engine = Preferences.processInspectorSearchEngine

    var body: some View {
        ActionShortcutSection(action: .processInspector, subtitle: Self.subtitle)
        // #3229: read when a program's menu opens, so a change applies to the next one.
        NeonSection("Search Online", footer: "Only when you choose Search Online in a program's menu, and only the program's name.") {
            NeonRow("Search engine", subtitle: "Your browser opens with the program's name in quotation marks.") {
                Picker("", selection: $engine) {
                    ForEach(ProcessSearchEngine.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize().accessibilityLabel("Search engine")
            }
        }
        .onChange(of: engine) { _, new in Preferences.processInspectorSearchEngine = new }
    }
}
