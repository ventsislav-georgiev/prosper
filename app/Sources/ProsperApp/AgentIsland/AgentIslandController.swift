import ProsperClipboard
// Owns Agent Island (#474) end to end: the borderless non-activating panel over
// the notch, the 1 s stat poll on a utility queue (dch is forked only when the
// gate in AgentIslandModel says so), expand/collapse, the row-click jump, and
// (#475) the prompt cards of blocked sessions and their answer clicks.
// Gated by the com.prosper.agentisland system extension (ships default-disabled)
// exactly like CalendarBarController: AppDelegate sets `extLive` at launch and
// on every extension toggle, and `reload()` builds or tears everything down — a
// disabled install has no panel, no timer and never forks dch.

import AppKit
import ProsperAgentPool
import ProsperDCH
import ProsperEngineKernel
import os
import ProsperHelperProtocol
import SwiftUI

/// Key only while expanded (Escape needs it); collapsed it never takes focus.
final class AgentIslandPanel: NSPanel {
    // A helper panel, never one of the user's windows: kept out of the Window menu (#1738).
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backing, defer: flag)
        isExcludedFromWindowsMenu = true
    }
    var keyable = false
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { keyable }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }
    /// #2360: setFrame calls (layout's and AppKit's own), the rows' counter seam.
    private(set) var frameSets = 0
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        frameSets += 1
        super.setFrame(frameRect, display: flag)
    }
}

/// The app is never active behind the island, so the first click must count.
private final class FirstClickHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// #2644: SessionEnvContributor, ReviveEnvFlags, CodexReviveFlags and SessionArgvContributor are DCH's env port now
// (ProsperDCH/SessionEnvContributor.swift).

/// #1185 (b1): the seed socket dirs the poll does not list, scanned by AgentDirScanner's rule (one stat per dir per
/// tick, a readdir only when its mtime moved). A dch client's own files move the mtime too, so only the .sock set
/// counts. Runs on the controller's poll queue only (hence unchecked Sendable).
final class AgentSeedScan: @unchecked Sendable {
    private let scanner: AgentDirScanner
    private var seen: [String: Set<String>]?
    init(scanner: AgentDirScanner = AgentDirScanner()) { self.scanner = scanner }

    /// Whether the .sock set of `dirs` moved since the last call; the first call only records it (reload syncs once).
    func moved(_ dirs: [String]) -> Bool {
        let now = scanner.socks(dirs)
        defer { seen = now }
        return seen.map { $0 != now } ?? false
    }
}

@MainActor
final class AgentIslandController {
    static let shared = AgentIslandController(remotes: .shared)
    /// #3300: the list of the other Macs' sessions, the one the Agents window reads; a test's is its own.
    let remotes: AgentRemoteSessions
    /// #3300 (AgentIslandFar.swift): the switch is on; the island wants the list; the poller's tick asks again.
    var farOn = false, farWanted = false
    let farTick = AgentIslandFarTick()
    /// #3285 (AgentIslandFarCard.swift): their screens read, their answers on the way.
    let farReads = AgentIslandFarReads()

    /// Whether the extension is enabled + trusted. Set by AppDelegate.
    var extLive = false

    var store: AgentIslandStore?
    /// Internal for #1112's tests, which set a never-shown panel after expanding; only makePanel sets it in the app.
    var panel: AgentIslandPanel?
    /// #2642: the session feed (the poller, its timer and hop, the overlays, the last list); the controller observes it.
    let feed = SessionFeed()
    var timer: DispatchSourceTimer? { feed.timer }
    /// #2360: the one main hop the poll queue's lists take to apply; internal for the rows (they send through it).
    var hop: AgentIslandListHop? { feed.hop }
    /// #2360: the frame layout() last asked of the panel and the frame the panel then had. Both again: no setFrame.
    private var panelPlaced: (asked: NSRect, got: NSRect)?
    /// #2360 seam: orders the island panel in. Tests pass a recorder: a test never orders a window front.
    var orderPanelFront: @MainActor (NSWindow) -> Void = { $0.orderFrontRegardless() }
    private(set) var outsideClick: Any?
    /// #1112: while expanded, the local click monitor and the key-window and menu-tracking observers (on `center`).
    private(set) var ownClick: Any?
    private(set) var focusObservers: [NSObjectProtocol] = []
    /// #1112: menus tracking now (the "⋯" and row menus are NSMenus). Nothing new closes the island meanwhile.
    private(set) var menusTracking = 0
    private(set) var screenObserver: NSObjectProtocol?
    /// #768: display sleep and screen lock (the same notifications Stats pauses on).
    private var sleepObservers: [(NSObjectProtocol, NotificationCenter)] = []
    /// QA #607 INFO-4 seam: the center each screen event is observed on. Under XCTest
    /// a private one, so no test registers a real workspace or distributed observer.
    var screenCenter: @MainActor (ScreenGate.Event) -> NotificationCenter = { e in
        if NSClassFromString("XCTestCase") != nil { return AgentIslandController.testScreenCenter }
        return ScreenGate.center(for: e) == .distributed
            ? DistributedNotificationCenter.default() : NSWorkspace.shared.notificationCenter
    }
    static let testScreenCenter = NotificationCenter()
    /// #2808 seam: the screen when the island starts observing it (a visible one under XCTest).
    var screenNow: @MainActor () -> ScreenGate = { ScreenGate.atStart() }
    private(set) var screen = ScreenGate()
    /// #768: the newest list when only its activity moved while collapsed or
    /// unseen: published, but not in the store until the island opens or shows again.
    private(set) var deferred: [AgentSession]?
    /// #581: layout()'s last decision (the panel shown or ordered out); tests read it.
    private(set) var shown = false
    /// #475: the activity each blocked session's screen was last read at, and a
    /// per-session generation (never reset) so a late read never revives an
    /// answered card.
    private var readAt: [AgentSessionKey: TimeInterval] = [:]
    private var cardGen: [AgentSessionKey: Int] = [:]
    /// Keys whose answer is still on the queue: no second send, no re-added card.
    /// #1314 (R990-n1): mirrored as the runner's hold, here only, so every start() caller (the phone's too) sees it.
    private var inFlight: Set<AgentSessionKey> = [] {
        didSet {
            for k in oldValue.subtracting(inFlight) { runner.release(k) }
            for k in inFlight.subtracting(oldValue) { runner.hold(k) }
        }
    }
    /// The poll queue (the feed's): the controller's own off-main reads and dch checks run on it too.
    nonisolated var queue: DispatchQueue { feed.queue }
    /// Test seams (#478, #475): the poller reload() starts, the dch IO, and
    /// showsPanel = false so layout() never builds or orders the panel.
    var makePoller: () -> AgentIslandPoller = { AgentIslandPoller() }
    /// The poll timer's period; tests set a long one, so only an explicit refresh ticks.
    var pollEvery: TimeInterval = 1
    /// #1384 (R1369-s2): never the real dch under XCTest (a row that reaches the default gets dch-lite: an empty
    /// read, no mirror, no reply), the shape of XrayPanels.run's guard.
    var io: AgentPromptIO = NSClassFromString("XCTestCase") == nil ? .live : .lite
    var showsPanel = true
    /// More seams (#477): the screen geometry, the center the screen observer
    /// lives on, the outside-click monitor (tests never install a real global
    /// one), the row-click walk, and the main-thread font warm-up.
    var currentGeometry: @MainActor () -> AgentIslandGeometry? = { AgentIslandGeometry.current() }
    var center = NotificationCenter.default
    var monitorClicks: (@escaping @MainActor () -> Void) -> Any? = { onClick in
        NSEvent.addGlobalMonitorForEvents(matching: AgentIslandController.clickMask) { _ in
            MainActor.assumeIsolated { onClick() }
        }
    }
    /// #1112: a global monitor is never sent this app's own events (NSEvent.h), so a click in Settings,
    /// Agent Sessions or any other Prosper window comes through a local one. The handler gets the
    /// clicked window and the click in screen points. Inert under XCTest: no test installs a real
    /// monitor; tests pass a fake and call the handler.
    var monitorOwnClicks: @MainActor (@escaping @MainActor (NSWindow?, NSPoint?) -> Void) -> Any? = { onClick in
        NSClassFromString("XCTestCase") != nil ? nil
            : NSEvent.addLocalMonitorForEvents(matching: AgentIslandController.clickMask,
                                               handler: AgentIslandController.passThrough(onClick))
    }
    var removeMonitor: (Any) -> Void = { NSEvent.removeMonitor($0) }
    /// Mouse downs only: a drag's dragged and up events never close the island.
    nonisolated static let clickMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
    /// #1112: the local monitor's block. It hands every event on unchanged: closing the island never
    /// swallows the click the other window was meant to get.
    static func passThrough(_ onClick: @escaping @MainActor (NSWindow?, NSPoint?) -> Void) -> (NSEvent) -> NSEvent? {
        { e in
            MainActor.assumeIsolated {
                let w = e.window
                onClick(w, w?.convertPoint(toScreen: e.locationInWindow))
            }
            return e
        }
    }
    var jumpTarget: @MainActor (AgentSessionKey) -> AgentJumpTarget = { key in
        AgentIsland.jumpTarget(
            clients: AgentIsland.clientPIDs(key), info: AgentIsland.procInfo,
            isRegularApp: { NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular },
            ourPID: getpid())
    }
    var touchFonts: @MainActor () -> Void = { _ = AgentIslandGeometry.cardFonts }
    /// #500 seams: the click setting, the chosen terminal, and the launcher
    /// (tests record; no test starts a terminal).
    var clickAction: @MainActor () -> AgentIslandClick = { AgentIslandClick(raw: EngineSettings.current.agentIslandClick) }
    /// #1736 seam: the Agent Sessions window shown with that session selected (its sidebar's own select); false when the
    /// window has no model to select in (the click then falls back to the terminal path). Tests record; none shows a window.
    var showInSessions: @MainActor (AgentSessionKey) -> Bool = { key in
        AgentsWindow.shared.show()
        guard let model = AgentsWindow.shared.model else { return false }
        AgentIslandController.select(key, in: model)
        return true
    }
    /// #1741: the island click's selection, as a sidebar click does it (select, then the keys: #845). The sidebar's own
    /// choose() lives in AgentsWindow.swift, so this repeats its two calls on the model.
    static func select(_ key: AgentSessionKey, in model: AgentWindowModel) {
        model.select(.live(key))
        model.focusSelection()
    }
    var terminal: @MainActor () -> AgentTerminal = {
        AgentTerminal.resolve(raw: EngineSettings.current.agentIslandTerminal, installed: AgentTerminal.isInstalled)
    }
    var launchTerminal: @MainActor (AgentTerminal, AgentTerminal.Launch, @escaping @Sendable (Bool) -> Void) -> Void
        = { AgentTerminalLauncher.launch($0, $1, done: $2) }
    /// The .app jump: raise the session's window, activate its app (AX and Launch Services).
    var focusApp: @MainActor (pid_t, [String]) -> Void = { pid, needles in
        AgentIslandController.raiseWindow(pid: pid, matching: needles)
        AgentIslandController.activate(pid)
    }
    /// #505 seam: send Ghostty's new-tab or new-window event; `done` gets noErr or the AE error.
    var sendGhostty: @MainActor (NSAppleEventDescriptor, @escaping @Sendable (OSStatus) -> Void) -> Void
        = { GhosttyEventSender.send($0, done: $1) }
    /// Automation denied (-1743): the rest of the run opens Ghostty by script.
    private(set) var ghosttyDenied = false
    /// Sessions whose terminal is still launching: a double click opens one window.
    private var opening: Set<AgentSessionKey> = []
    /// #744 (QA #572 INFO-1): rows a Kill started on since their last other job: a
    /// Stop or Restart it cut through leaves the row's text to the Kill. #749 (QA #572
    /// INFO-R4): the value is that job's last text held back ("" none), for a Kill that fails.
    /// #750 (QA #576 INFO-4): from the row's running text when the Kill started.
    private(set) var killedRows: [AgentSessionKey: String] = [:]
    /// #523: every published list, on main, and nil when the island stops.
    /// LiveStatusPublisher listens (set by AppDelegate; tests leave it nil).
    var onSessions: (@MainActor ([AgentSession]?) -> Void)?
    /// #765: every rowDetailsChanged, a sidekick pattern edit or adopt among them (the watch stream).
    var onRowDetails: (@MainActor () -> Void)?
    /// #797: the Agents window is open and visible. It reads the store, so a list
    /// where only activity moved goes in as while expanded, not held back.
    /// #829 G0b: and one History read on the edge to visible, so the window never opens on a stale History.
    var windowWatching = false {
        didSet {
            if windowWatching { flushDeferred() }
            if windowWatching, !oldValue { refreshHistory() }
            if !windowWatching, store?.planLimitsInSidebar == true { closePlanLimits() }   // #2202: its popover goes with the window
        }
    }
    /// #797: the store was built or dropped (the Agents window rebinds).
    var onStoreChanged: (@MainActor () -> Void)?
    /// #578 seams: the control binary (probed and cached), the history read
    /// with it, the dirs to read (the poller's), and the long-verb runner.
    /// Under XCTest the default finds no binary even unstubbed, so a test that
    /// expands a controller never runs a real dch (no history, Resume refused).
    var controlDch: @Sendable () -> DchCommand.Binary? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.controlDch() : nil
    }
    var readHistory: @Sendable (_ dch: String, _ dirs: [String]) -> [DchHistoryRecord] = { dch, dirs in
        AgentIsland.history(dirs: dirs) { DchCommand.runIsland(args: $0, env: $1, path: dch) }
    }
    var historyDirs: @MainActor () -> [String] = { AgentIsland.liveSocketDirs() }
    /// #2670: whether an extension wants History kept fresh (a mode (b) connection is open; never under XCTest, where no
    /// host is built). Rows set it.
    var extensionsWantHistory: @MainActor () -> Bool = { ExtensionFeedIslandHistory.shared.isWanted }
    /// #2495: the dch shim the history and every action go through (nil: the bundled dch), read off main with the history.
    var actionShim: @Sendable () -> DchShimBackend? = { SessionBackends.shim }
    /// #606 seam: the live sessions' dch records, read off main. Under XCTest
    /// the default reads none, so no test reads the operator's records.
    var readLiveRecords: @Sendable ([AgentSession]) -> [DchHistoryRecord] = {
        NSClassFromString("XCTestCase") == nil ? AgentIsland.liveRecords($0) : []
    }
    /// #720 seams: the socket dirs whose live sessions seed the held Claude ids (none
    /// under XCTest), and their listing.
    var seedDirs: @Sendable () -> [String] = {
        NSClassFromString("XCTestCase") == nil ? AgentIsland.seedSocketDirs() : []
    }
    var listSessions: @Sendable ([String]) -> [AgentSession] = { AgentIsland.listed(dirs: $0) }   // #2494: a dch shim's list when set
    /// A control verb's env for one dir, built on the runner's thread (QA #445 M1:
    /// the user's PATH, not launchd's). Under XCTest no login shell runs: the
    /// fallback dirs only.
    var controlEnv: @Sendable (_ dir: String) -> [String: String] = { dir in
        AgentIsland.controlEnv(dir: dir, login: NSClassFromString("XCTestCase") == nil ? LoginPath.read() : nil)
    }
    /// #991 (R1314-n3): a swap moves inFlight's holds along (released in the old runner, held in the new),
    /// so none is left behind in DchActionRunner.shared by a test that swaps it mid-action.
    var runner = DchActionRunner.shared {
        didSet { for k in inFlight { oldValue.release(k); runner.hold(k) } }
    }
    /// spec 6.1: the contributors of the next --spawn's env, asked on main at each spawn (the ccpool runtime is
    /// built by its extension's first live push). The pool's routing comes first (no runtime: none), then the
    /// kit PATH contributor: the validated live kits' bins (KitRuntimes.shared; none while it is unset, as under XCTest).
    var sessionEnvContributors: @MainActor () -> [SessionEnvContributor] = {
        (AgentPoolRuntime.shared.map { [$0.routing.contributor] } ?? [])
            + [KitSessionEnv.contributor { [bins = KitRuntimes.shared?.liveBins() ?? []] in bins }]   // after the pool; #1423: read on main here, used off main
    }
    /// #3595: whether a new session with this command and env goes through the pool, asked on main at each start and run on the
    /// runner's queue. No runtime: nobody says so.
    var poolRoutes: @MainActor () -> AgentRouteNote.Routes? = { AgentPoolRuntime.shared?.routing.routes }
    /// #1499: the pool's --revive --env/--unset flags for a record's command (dch 1.94.0), asked on main at each Resume
    /// and run on the runner's queue like a contributor. No runtime: none.
    var reviveEnvFlags: @MainActor () -> ReviveEnvFlags? = { AgentPoolRuntime.shared?.routing.reviveFlags }
    /// #2031: Codex records' --revive/--restart words (dch 1.189.0), asked on main at each Resume or Restart and run on the
    /// runner's queue. No runtime: the same rule without pool words (a pool record: the drop; its own provider or plain: none).
    var reviveCodexFlags: @MainActor () -> CodexReviveFlags = { AgentIslandController.poolCodexFlags() }
    /// #2031: the pool's rule for the control server too (DchControlOps.codexFlags), so the pool runtime stays named here only (the pool guard test reads comments too).
    static func poolCodexFlags() -> CodexReviveFlags { AgentPoolRuntime.reviveCodexFlags }
    /// #2009: the argv contributors of the next --spawn, asked on main at each spawn and run on the runner's queue (the
    /// pool's Codex routing; no runtime: none). --revive takes no argv: a Resume gets none.
    var sessionArgvContributors: @MainActor () -> [SessionArgvContributor] = { AgentPoolRuntime.shared.map { [$0.routing.argvContributor] } ?? [] }
    /// #1684: the live kits' bins for a Resume's `--env PATH=`, read on main like the spawn's (none while KitRuntimes is unset, as under XCTest).
    var reviveKitBins: @MainActor () -> [String] = { KitRuntimes.shared?.liveBins() ?? [] }
    /// #1537 (OQ-95): the plan usage line's source, read on main when the island opens and on each shown tick. No runtime
    /// (the ccpool extension off, or under XCTest): none.
    /// #2011: `harness` is the focused session's (planHarness).
    var planUsage: @MainActor (_ now: Double, _ harness: String) -> AgentPlanUsage? = { AgentPoolRuntime.shared?.planUsage(now: $0, harness: $1) }
    /// #1898: every pool account's limits for the line's popover, read on main when it opens and when the line's own value
    /// changes while it is open. No runtime: none.
    var planLimits: @MainActor (_ now: Double) -> AgentPlanLimits? = { AgentPoolRuntime.shared?.planLimits(now: $0) }
    /// #1898: the popover's link: Settings at the Account pool pane, through the host's opener (nil under XCTest: nothing).
    var openPoolSettings: @MainActor () -> Void = { LiveExtensionHostServices.shared.settingsOpener?(AgentPlanLimits.settingsPane) }
    /// #1898: how many times the popover's value was read (open, then one per change of the line while open).
    private(set) var planLimitsReads = 0
    var planClick = PopoverClick()
    /// #1899: the last hour's usage record samples per account and claim for the popover's pace; the runtime reads the files
    /// off main. Read once per open of the popover; no runtime: none.
    var planPace: @MainActor (_ now: Double) async -> [String: [String: [AgentPlanLimits.PaceSample]]] = {
        await AgentPoolRuntime.shared?.planPace(now: $0) ?? [:]
    }
    /// #1899: how many times the pace samples were read (once per open of the popover).
    private(set) var planPaceReads = 0
    private var paceSamples: [String: [String: [AgentPlanLimits.PaceSample]]]?
    private var paceTask: Task<Void, Never>?
    /// #579 seam: the folder chooser for New session (NSOpenPanel, directories
    /// only); `done` gets the path, nil when cancelled. Tests never show a real one.
    /// #1096 3: `done.prompt` is the panel's button word, the caller's own.
    var chooseFolder: @MainActor (FolderAsk) -> Void = { done in
        AgentIslandController.openFolderPanel(done)
    }
    /// #1096 3: one chooser ask: the button word and the answer (`ask(path)`; nil: cancelled).
    struct FolderAsk: Sendable {
        /// The window's form only fills its Folder field; the island's "Choose folder\u{2026}" starts a session at once.
        static let choose = "Choose", start = "Start"
        let prompt: String
        let done: @MainActor @Sendable (String?) -> Void
        @MainActor func callAsFunction(_ path: String?) { done(path) }
    }
    /// #910 seam: opens the Agent Sessions window with the new-session form. Tests replace it; none shows a window.
    /// The window builds on show (no store: its form refuses silently, as for Command-N).
    var showNewSessionForm: @MainActor () -> Void = {
        AgentsWindow.shared.show()
        AgentsWindow.shared.model?.openNewSession()
    }
    /// #579 seam: shows the header "⋯" menu at the mouse. Tests record it; none
    /// opens a real menu.
    var popUpMenu: @MainActor (NSMenu) -> Void = { $0.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil) }

    init(remotes: AgentRemoteSessions? = nil) { self.remotes = remotes ?? AgentRemoteSessions() }

    /// Idempotent — launch, every extension toggle and every screen change.
    func reload() {
        Preferences.removeRetiredRowDetailKeys()   // #762
        touchFonts()   // build the card fonts on main, before any queue work
        guard extLive else { teardown(); return }
        // #477 L4: observe before the geometry guard, so a screen that appears
        // after a screenless reload still builds the island.
        if screenObserver == nil {
            screenObserver = center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload(); self?.layout() }
            }
        }
        if sleepObservers.isEmpty {
            for (name, event) in ScreenGate.notifications {
                let c = screenCenter(event)
                sleepObservers.append((c.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.screenChanged(event) }
                }, c))
            }
            screen = screenNow()   // #2808: after the observers, before feed.start takes `hidden`
        }
        guard timer == nil, let geometry = currentGeometry() else { return }
        store = AgentIslandStore(geometry: geometry, details: EngineSettings.current.agentIslandRowDetails,
                                 sort: EngineSettings.current.agentIslandSort)
        store?.groupColors = Preferences.sessionGroupColors()   // #2061: before the groups, whose publish the window reads it on
        store?.hideEmptyGroups = EngineSettings.current.agentIslandHideEmptyGroups   // #2106: the same
        store?.agentBlocks = EngineSettings.current.agentBlocks   // #2790: the same
        store?.sessionGroups = shownGroups
        store?.storedGroupCount = EngineSettings.current.agentIslandSessionGroups.filter { !$0.isOff }.count   // #2062, #2070 n8
        store?.groupTabs = groupTabsOn
        onStoreChanged?()
        remotes.join(self, as: .island)   // #3300: after the window took the new store
        followFar()
        // #2642: each list the feed lands (a tick's, a follow line's, a forced refresh's) comes here once, in order.
        feed.onList = { [weak self] sessions, _ in self?.apply(sessions) }
        // #3279: before the first read below, whose own failure may be the one answered later.
        DchCommand.onLateAnswer { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.answeredLate() } }
        }
        feed.start(makePoller(), hidden: screen.hidden, every: pollEvery, onTick: ticks())
        // #581: once per build, so the island can show with history and no live
        // session (after a reboot). A read only, never --revive.
        refreshHistory()
        syncDchConfig()   // #781: once per build of the island
    }

    /// #768: a display sleep, wake, lock or unlock. The poller backs off to the
    /// hidden backstop; a list held back while unseen goes in once the island shows.
    func screenChanged(_ e: ScreenGate.Event) {
        screen.apply(e)
        pushHidden()
        if !screen.hidden, store?.expanded == true { flushDeferred() }
    }

    private func pushHidden() {
        feed.setHidden(screen.hidden)
        followFar()   // #3300
    }

    private func flushDeferred() {
        guard let d = deferred, let store else { return }
        deferred = nil
        store.sessions = d
        refreshCards()
        layout()
    }

    /// QA #606 INFO-6: the dirs the list on `store`/`deferred` was read from (Remote Terminal's cache follows them).
    var listedDirs: [String] { feed.listedDirs }

    /// #2642: the feed's landed list (overlays applied; the feed's land() opens island.apply and its overlay step,
    /// a tick that raced teardown never gets here: the feed stops with it).
    private func apply(_ listed: [AgentSession]) {
        guard let store else { return }
        let sessions = byPatterns(listed)   // #3364
        // #2451: each step is its own floored op, island.apply.<step>, so a slow apply names its step in the field.
        // The layout step is island.layout.
        var cur: (name: StaticString, op: PerfOp)?
        func step(_ name: StaticString?) {
            if let c = cur { Perf.end(c.name, c.op) }
            cur = name.map { ($0, Perf.begin($0)) }
        }
        defer { step(nil) }
        // #768: only ages moved and nobody sees them (collapsed, or the display
        // asleep or locked): Live status and the watch stream still get the list,
        // the store, cards and panel do not.
        if !(store.expanded || windowWatching) || screen.hidden, AgentIsland.onlyActivityMoved(sessions, store.sessions) {
            step("island.apply.deferred")
            deferred = sessions
            recheckHuman()   // #791: a print on a row left to the human is all that moved
            onSessions?(published(sessions))
            return
        }
        deferred = nil
        step("island.apply.planUsage")
        readPlanUsage()
        step("island.apply.storeSessions")
        let was = Set(store.sessions.map(\.key))
        store.sessions = sessions
        step("island.apply.reprobe")
        reprobeIfStale()
        step("island.apply.follow")
        followBundledDch(sessions)   // #2378
        step("island.apply.autoAllow")
        checkAutoAllow()   // #751: decided before the list is published
        step("island.apply.publish")
        publish()
        step("island.apply.filters")
        let live = Set(sessions.map(\.key))
        store.notices = store.notices.filter { live.contains($0.key) || $0.key.remoteHost != nil }   // #3283: that one goes by its time
        // #580: a session that ended (a Stop) takes its row's text with it, so a
        // later session of that name starts clean.
        if store.actions.contains(where: { !$0.key.name.isEmpty && !live.contains($0.key) }) {
            store.actions = store.actions.filter { $0.key.name.isEmpty || live.contains($0.key) || runner.isBusy($0.key) }
        }
        killedRows = killedRows.filter { live.contains($0.key) || runner.isBusy($0.key) }
        step("island.apply.history")
        // #581: the last session gone: one history read, so its record can keep the
        // island. On that edge only, never per tick.
        // ponytail: with no history yet the collapsed ear hides for the ~100 ms the
        // read takes, then shows; keep the island up meanwhile if that ever flickers.
        // #829 G0b: while the window watches, any session leaving (it ended by itself, or a
        // terminal killed it) is that edge too, so its record reaches the window's History.
        // #1320 (QA #535 INFO c): the island's own History tab open is that edge too (its Resume interrupted count).
        // #2670: an extension connection open is that edge too (sessions.history and sessions.history.changed).
        if !was.isEmpty, sessions.isEmpty || (windowWatching || store.historyTab || extensionsWantHistory()) && !was.isSubset(of: live) { refreshHistory() }
        step("island.apply.cards")
        refreshCards()
        step(nil)
        let layoutOp = Perf.begin("island.layout")
        layout()
        Perf.end("island.layout", layoutOp)
    }

    /// #534: a Settings row-detail toggle; #571: the sort, the sidekick tabs
    /// toggle or pattern. Redraws the island and resizes the panel at once (a
    /// row losing its PR line is 48 pt again, a tab change shows other rows);
    /// no animation.
    func rowDetailsChanged() {
        syncDchConfigSoon()   // #781: the pattern or the tabs may have changed
        onRowDetails?()
        guard let store else { return }
        store.details = EngineSettings.current.agentIslandRowDetails
        store.sort = EngineSettings.current.agentIslandSort
        store.groupColors = Preferences.sessionGroupColors()   // #2061: before the groups, whose publish the window reads it on
        store.hideEmptyGroups = EngineSettings.current.agentIslandHideEmptyGroups   // #2106: the same
        store.agentBlocks = EngineSettings.current.agentBlocks   // #2790: the same
        store.groupTabs = groupTabsOn   // #3191: the same
        let groups = shownGroups
        placeRenamed(groups)   // #3312: before the groups, so no publish has the new names over rows that name the old ones
        placeByPatterns()   // #3364
        store.sessionGroups = groups
        store.storedGroupCount = EngineSettings.current.agentIslandSessionGroups.filter { !$0.isOff }.count   // #2062, #2070 n8
        refreshCards()
        layout()
    }

    /// #571, #1757: the groups the store splits by; none while the tabs are off. #2062: a manual-only
    /// group (no pattern) is kept: its tab, its Move to group item, its `group = <name> =` line; a blank Sidekicks (isOff) is
    /// left out, as before #2062. Read on a Settings or phone change only (Preferences decodes the list).
    /// #3364: or while another Mac's groups turn the tabs on and each list comes (byPatterns).
    var shownGroups: [SessionGroup] { groupTabsOn ? Self.storedGroups : [] }
    /// Those dch's config gets: the same, but none while the tabs are on by another Mac's groups alone (AgentIslandFar.swift).
    var dchGroups: [SessionGroup] {
        let s = EngineSettings.current
        return (s.agentIslandSidekickTabsStored ? s.agentIslandSidekickTabs : dchHasGroups) ? Self.storedGroups : []
    }
    private static var storedGroups: [SessionGroup] { EngineSettings.current.agentIslandSessionGroups.filter { !$0.isOff } }

    /// #3364: the person put a session into a group here with the tabs never set (`givesDchGroups`).
    var dchGroupsGiven = false
    /// The rows listed already, by `byPatterns`: the groups came, or changed.
    func placeByPatterns() {
        guard let store else { return }
        if let d = deferred { deferred = byPatterns(d) }
        let rows = byPatterns(store.sessions)
        if rows != store.sessions { store.sessions = rows }
    }

    /// #571: a Sessions or group tab click (#1759: the group's id; nil: Sessions). Only the shown rows get cards.
    func showGroup(_ id: String?) {
        guard let store else { return }
        store.historyTab = false
        store.confirmingClear = false   // #605: History's question goes with its tab
        store.groupTab = id
        refreshCards()
        layout()
    }

    /// #578: the History tab click.
    func showHistory() {
        guard let store, !store.history.isEmpty else { return }
        store.historyTab = true
        refreshCards()
        layout()
        refreshHistory()  // #585: count a session that ended while open
    }

    // MARK: - History and Resume (#578)

    /// Reads `--history --json` with the control binary: once when the island is
    /// built (#581), on open and after an action, never on the poll timer. A
    /// binary under 1.24.0 (#580) reads none (no tab).
    func refreshHistory() {
        guard store != nil else { return }
        let dirs = historyDirs(), probe = controlDch, read = readHistory
        let live = readLiveRecords, sessions = store?.sessions ?? [], seed = seedDirs, list = listSessions, shimSeam = actionShim
        queue.async { [weak self] in
            // #2495: with a dch shim its `history` per dir (none when not offered) and no record file is read (held: none).
            if let shim = shimSeam() {
                let records = AgentIsland.newestFirst(dirs.flatMap { shim.history(dir: $0) ?? [] })
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.setHistory(records, nil, [], shim: shim) } }
                return
            }
            let dch = probe()
            let records = dch.map { DchCommand.isAtLeast($0.version, AgentIsland.controlMinimum) ? read($0.path, dirs) : [] } ?? []
            // #719: the Claude ids dch 1.28.2's --revive --all holds; never read below it.
            // #720 (QA #535 M-1): also the sessions of a socket dir the view does not list.
            let held = dch.map { DchCommand.isAtLeast($0.version, AgentIsland.reviveFileMinimum) } == true
                ? Set(live(sessions + list(seed().filter { !dirs.contains($0) })).compactMap { $0.agent?.sessionID }.filter { !$0.isEmpty })
                : []
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.setHistory(records, dch, held) } }
        }
    }

    /// #2965: History for a caller that has to know whether it was read: asked as refreshHistory asks, but nil when there is
    /// no shim and no control binary, or when one dir gave no answer or one that is not a list of records. Made on the main
    /// actor, where the dirs are read; the reading itself waits for dch, so it runs off it.
    func historyReader() -> @Sendable () -> [DchHistoryRecord]? {
        let dirs = historyDirs(), probe = controlDch, run = runDch, shimSeam = actionShim
        return {
            let one: (String) -> [DchHistoryRecord]?
            if let shim = shimSeam() {
                one = { shim.history(dir: $0) }
            } else if let dch = probe(), DchCommand.isAtLeast(dch.version, AgentIsland.controlMinimum) {
                one = { dir in
                    guard let data = run(dch.path, ["--history", "--json"], AgentIsland.listEnv(dir: dir)),
                          JSONDepth.object(data) is [[String: Any]] else { return nil }
                    return AgentIsland.parseHistory(data, dir: dir)
                }
            } else {
                return nil
            }
            var all: [DchHistoryRecord] = []
            for dir in dirs {
                guard let records = one(dir) else { return nil }
                all += records
            }
            return AgentIsland.newestFirst(all)
        }
    }

    /// #1460: a live master newer than the cached control binary (a dch installed or
    /// upgraded since the last read) probes again (cached per path and mtime, so cheap);
    /// a newer binary re-reads History with it, so the controls follow the newest dch.
    /// No cached binary yet: the build's own read sets it.
    private func reprobeIfStale() {
        guard let store, !reprobing, let have = store.controlDch?.version,
              store.sessions.contains(where: { !DchCommand.isAtLeast(have, DchCommand.masterVersion($0.version)) }) else { return }
        reprobing = true
        let probe = controlDch
        queue.async { [weak self] in
            let dch = probe()
            DispatchQueue.main.async { MainActor.assumeIsolated {
                self?.reprobing = false
                if let dch, !DchCommand.isAtLeast(have, dch.version) { self?.refreshHistory() }
            } }
        }
    }
    private var reprobing = false

    private func setHistory(_ records: [DchHistoryRecord], _ dch: DchCommand.Binary?, _ held: Set<String>, shim: DchShimBackend? = nil) {
        guard let store else { return }
        store.controlDch = dch
        store.shim = shim
        refreshFarCards()   // #3285: the first dch known, or another one
        store.liveSIDs = held
        store.history = records
        ExtensionFeedIslandHistory.shared.record(records)   // #2670: sessions.history reads this copy
        if store.unpinnedCount == 0 { store.confirmingClear = false }   // #627 I4: no "Clear 0 unpinned?"
        // A record gone (revived) takes its status with it; running ones, the --all
        // lines and #579's live rows (a Restart result) stay.
        let recordKeys = Set(records.map(\.id)), live = Set(store.sessions.map(\.key))
        store.historyActions = store.historyActions.filter { recordKeys.contains($0.key) || runner.isBusy($0.key) }
        store.actions = store.actions.filter { $0.key.name.isEmpty || live.contains($0.key) || runner.isBusy($0.key) }
        layout()
    }

    /// A History row's click. A name that is live now revives under the first
    /// free `<name>-N`. A busy row refuses (the runner never queues).
    /// #669: `noMessage` is the row's Resume (no message), on its own 1.27.0 gate.
    /// #908: false when nothing started.
    /// #2786: `launch`, ctl's model and effort; ControlSessions.launch checked them and the dch.
    /// #1935: `failed` runs on main when the job ends and the row does not read "Resumed…" (an error, a cancel).
    @discardableResult
    func resume(_ r: DchHistoryRecord, noMessage: Bool = false, launch: AgentIsland.ClaudeLaunch = .init(), failed: (@MainActor @Sendable () -> Void)? = nil) -> Bool {
        guard let store, case .ok(let dch) = noMessage ? store.reviveNoMessageGate : store.resumeGate else { return false }
        let live = Set(store.sessions.filter { $0.key.dir == r.key.dir }.map(\.name))
        let records = Set(store.history.filter { $0.key.dir == r.key.dir && $0.key != r.key }.map(\.name))
        // #714: the row's own id (an aside record's is its file); dch's lines carry the name.
        let key = r.id, name = r.name, verb: AgentIsland.Verb = noMessage ? .resumeNoMessage : .resume
        // #719: `<file>.json` from dch 1.28.2. #1340: the argument reviveArgs passes (#1320's plain target too).
        let exact = store.reviveFileGate.isOK, arg = r.recordArg(exact: exact, taken: live.union(records))
        // #1311: the --as name's row is busy too while the job runs.
        let alias = AgentIsland.reviveAs(r, live: live, records: records).map { AgentSessionKey(dir: r.key.dir, name: $0) }
        // #1219 step 2 (OQ-135 A): dch hands --revive's env to the revived command, so a local record resumes with a
        // new session's env for its command (the pool's routing among the contributors); another machine's record does not.
        let command = AgentWindowModel.isRemote(r) ? nil : r.argv
        let args = AgentIsland.reviveArgs(r, live: live, records: records, noMessage: noMessage, exact: exact, launch: launch)
        // #1499: dch runs a login shell for --revive and takes its env, so an rc file's ANTHROPIC_* would win over the
        // routing above; 1.94.0's --env/--unset apply after it. Local only (dch refuses host:name); built on the runner's queue.
        var prepare: (@Sendable () -> (args: [String]?, out: Data))?
        if let command, let args, store.shim != nil || store.controlDch.map({ DchCommand.isAtLeast($0.version, AgentIsland.reviveEnvMinimum) }) == true {   // #2495: the shim's revive takes --env/--unset
            let flags = reviveEnvFlags(), bins = reviveKitBins(), env = controlEnv, dir = r.key.dir
            // #1684: PATH goes the way a spawn builds it (control env + kit bins appended), after the pool's flags.
            // #2031: a Codex record always gets the drop (plus the pool's words while routing is on), from dch 1.189.0.
            let codex: CodexReviveFlags? = (r.codex != nil || AgentIsland.isInteractiveCodex(r.argv))
                && store.controlDch.map({ DchCommand.isAtLeast($0.version, AgentIsland.codexReviveMinimum) }) == true ? reviveCodexFlags() : nil
            if flags != nil || !bins.isEmpty || codex != nil {
                prepare = { (args + (flags?(command) ?? []) + KitSessionEnv.reviveFlags(kitBins: bins, env: env(dir)) + (codex?([command]) ?? []), Data()) }
            }
        }
        let route = AgentRouteNote(poolRoutes()), began = AgentSessionKey(dir: r.key.dir, name: alias?.name ?? name)   // #3595
        return run(key, alias: alias, dch: dch, args: args,
                   running: AgentIsland.resumingText, spawn: command, route: route,
                   history: true, onLine: { [weak self] in self?.rowLine($0, key: key, name: name, history: true) },
                   prepare: prepare) { [weak self] res in
            // #716 L-3: dch names a no_history line after the argument (an aside file; #719 `<file>.json`).
            let named = DchControlOps.renamed(res, arg, to: name)
            let text = AgentIsland.rowText(named, name: name, verb)
            self?.store?.historyActions[key] = AgentIsland.byHand(text, r)
            if !text.hasPrefix("Resumed") { failed?() }
            if text.hasPrefix("Resumed") { route.worked(began) }
            self?.refreshHistory()
        }
    }

    /// The Resume interrupted button, and nothing else: `--revive --all` in each dir
    /// with history. Never on launch, a timer or a reconnect — after a reboot
    /// every session reads "vanished" and would qualify. #669: `noMessage` is its "(no message)".
    func resumeCrashed(noMessage: Bool = false) {
        guard let store, case .ok(let dch) = noMessage ? store.reviveNoMessageGate : store.resumeGate else { return }
        let verb: AgentIsland.Verb = noMessage ? .resumeNoMessage : .resume
        for dir in Set(store.history.map(\.key.dir)).sorted() {
            let key = AgentSessionKey(dir: dir, name: "")
            run(key, dch: dch, args: noMessage ? AgentIsland.reviveAllNoMessageArgs : AgentIsland.reviveAllArgs,
                running: AgentIsland.resumingText,
                onLine: { [weak self] in self?.dirLine($0, dir: dir, verb) }) { [weak self] r in
                self?.dirDone(dir, AgentIsland.tally(r, verb, title: verb.rawValue, empty: "nothing to resume"))
                self?.refreshHistory()
            }
        }
    }

    // MARK: - Pin, Remove and Clear unpinned (#605)

    /// A History row's pin toggle: `--pin`, or `--unpin` on a pinned record.
    func pin(_ r: DchHistoryRecord) {
        edit(r, args: AgentIsland.pinArgs(editTargets(r, forget: false), pin: !r.pinned), r.pinned ? .unpin : .pin)
    }

    /// #2452: a live row's Pin in History or Unpin from History: `--pin|--unpin <name> --json` on the session's key, in its
    /// dir's control env (Stop's routing), on History's edit gate. A busy row or a name dch would read as a flag runs
    /// nothing. A failure goes on the dir's status line as a History pin's does; a success is kept for the key
    /// (store.livePins), then History is re-read.
    func pin(live s: AgentSession) {
        guard let store, case .ok(let dch) = store.historyEditGate else { return }
        let key = s.key, pin = !store.livePinned(key)
        run(key, dch: dch, args: AgentIsland.pinArgs([s.name], pin: pin), running: nil) { [weak self] res in
            if let failed = AgentIsland.editFailure(res, name: key.name, pin ? .pin : .unpin) {
                self?.store?.actions[AgentSessionKey(dir: key.dir, name: "")] = failed
            } else {
                self?.store?.livePins[key] = pin
            }
            self?.refreshHistory()
        }
    }

    /// A History row's X: `--forget <name>` at once, no -f; a pinned row has none.
    func remove(_ r: DchHistoryRecord) {
        guard !r.pinned else { return }
        edit(r, args: AgentIsland.forgetArgs(editTargets(r, forget: true)), .remove)
    }

    /// #714: `<file>.json` (one record each) once the control dch is 1.28.1.
    /// #743: the row's record and every older one of its name it folds.
    private func editTargets(_ r: DchHistoryRecord, forget: Bool) -> [String] {
        let history = store?.history ?? [], dir = r.key.dir
        let taken = Set(((store?.sessions ?? []).map(\.key) + history.map(\.key)).filter { $0.dir == dir }.map(\.name))
        return AgentIsland.editTargets(r, older: AgentIsland.older(r, in: history),
                                       exact: store?.recordFileGate.isOK == true, forget: forget, taken: taken)
    }

    /// One edit in the record's dir on the row's key (a busy row refuses); a
    /// failure goes on the dir's status line, then History is re-read.
    private func edit(_ r: DchHistoryRecord, args: [String]?, _ verb: AgentIsland.Verb) {
        guard let store, case .ok(let dch) = store.historyEditGate else { return }
        let dir = r.key.dir, name = r.name, bare = args == AgentIsland.forgetArgs([name])
        run(r.id, dch: dch, args: args, running: nil) { [weak self] res in
            if let failed = AgentIsland.editFailure(res, name: name, verb, bare: bare) {
                self?.store?.actions[AgentSessionKey(dir: dir, name: "")] = failed
            }
            self?.refreshHistory()
        }
    }

    /// The History header's Clear unpinned: only asks (the inline line).
    func askClearUnpinned() {
        guard let store, store.clearUnpinnedButton != nil else { return }
        store.dropQuestions()
        store.confirmingClear = true
        layout()
    }

    /// The inline answer. Clear runs `--forget --all` once per History dir; Cancel runs nothing.
    func confirmClearUnpinned(_ yes: Bool) {
        guard let store, store.confirmingClear else { return }
        store.confirmingClear = false
        guard yes, case .ok(let dch) = store.historyEditGate else { return layout() }
        for dir in Set(store.history.map(\.key.dir)).sorted() {
            run(AgentSessionKey(dir: dir, name: ""), dch: dch, args: AgentIsland.forgetAllArgs,
                running: AgentIsland.clearingText) { [weak self] r in
                self?.dirDone(dir, AgentIsland.tally(r, .clear, title: "Clear unpinned", empty: "nothing to clear"))
                self?.refreshHistory()
            }
        }
        layout()
    }

    /// One long verb on the runner with the control env (QA #445 M1), plus
    /// spawnEnv's strip and the session env contributors for --spawn (`spawn`: the
    /// person's command; #1219: a local single Resume's record command too; nil: any other verb). `running` shows in the row meanwhile (a
    /// History row's with `history`); `onLine` and `done` run on main. A busy
    /// key refuses: false, nothing shown; so does nil args (#627: a name dch would read as a flag).
    /// #744: `yields` (a Stop or Restart) lets a `kill` run beside it; any other job
    /// starting hands its rows' text back from an earlier Kill.
    @discardableResult
    private func run(_ key: AgentSessionKey, alias: AgentSessionKey? = nil, rows: [String] = [], dch: String, args: [String]?, running: String?, cwd: String? = nil,
                     bound: TimeInterval? = nil, spawn: [String]? = nil, route: AgentRouteNote? = nil, history: Bool = false,
                     yields: Bool = false, kill: Bool = false,
                     onLine: (@MainActor @Sendable (String) -> Void)? = nil,
                     prepare: (@Sendable () -> (args: [String]?, out: Data))? = nil,
                     done: @escaping @MainActor @Sendable (DchActionResult) -> Void) -> Bool {
        guard var args else { return false }
        // #2495: with a dch shim every action runs in its uniform form (actArgs; prepare's argv too) and reads back as
        // dch's (normalized); an argv the shim has no form for runs nothing. Without one the dch argv runs as before.
        var prepare = prepare
        let shimmed = store?.shim != nil, killed = args.first == "-k" ? args.last : nil
        if let shim = store?.shim {
            guard let a = shim.actArgs(args) else { return false }
            args = a
            prepare = prepare.map { p in { @Sendable () -> (args: [String]?, out: Data) in
                let r = p()
                return (r.args.flatMap { shim.actArgs($0) }, r.out)
            } }
        }
        // The contributor list is read on main now; each contributor reads the toggle itself when it runs, so a toggle turned off before then holds.
        let env = controlEnv, contributors = spawn == nil ? [] : sessionEnvContributors()
        var hook: (@Sendable (String) -> Void)?
        if let onLine { hook = { line in DispatchQueue.main.async { MainActor.assumeIsolated { onLine(line) } } } }
        let started = runner.start(key, alias: alias, rows: rows, path: dch, args: args, cwd: cwd, bound: bound, yields: yields, kill: kill,
                                   env: {
                                       guard let spawn else { return env(key.dir) }
                                       let out = Self.spawnEnv(env(key.dir), argv: spawn, contributors)
                                       route?.look(spawn, out)   // #3595
                                       return out
                                   },
                                   onLine: hook, prepare: prepare) { [weak self] r in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.store != nil else { return }
                    done(shimmed ? DchShimBackend.normalized(r, kill: killed) : r)
                    self.layout()
                }
            }
        }
        guard started else { return false }
        if kill {
            // #750 (QA #576 INFO-4): a running text up now is held, so a dir job's result for
            // the row (shown only over one, dirLine) is held as well.
            let now = store?.actions[key] ?? ""
            killedRows[key] = AgentIsland.runningTexts.contains(now) ? now : ""
        } else {
            killedRows = killedRows.filter { $0.key != key && !(key.name.isEmpty && $0.key.dir == key.dir) }
        }
        if let running {
            if history { store?.historyActions[key] = running } else { store?.actions[key] = running }
        }
        layout()
        return true
    }

    // MARK: - --json progress (#580)

    /// A one-row job's line: a phase is the row's running text; the result
    /// comes with `done`. Both lists refresh after a Resume: the history in
    /// `done`, the sessions on the poller's next tick.
    private func rowLine(_ line: String, key: AgentSessionKey, name: String? = nil, history: Bool = false) {
        guard let store, let o = AgentIsland.jsonLine(line), o.name == name ?? key.name, let t = AgentIsland.phaseText(o) else { return }
        if history { store.historyActions[key] = t } else { store.holderNames[key] = o.holderName; setRow(key, t) }
        layout()
    }

    /// A dir job's line, on its row (a live session; a record for Resume
    /// crashed): a phase is the running text; a result shows where a phase or
    /// the job's own running text is up, when it failed, or when dch 1.24.1
    /// skipped a claude typed into the shell (in_shell). The master pass is
    /// Restart all's summary only.
    /// #584: `only`, the names the job asked about; a line for any other is ignored.
    private func dirLine(_ line: String, dir: String, _ verb: AgentIsland.Verb, only: Set<String>? = nil) {
        guard let store, let o = AgentIsland.jsonLine(line), only?.contains(o.name) ?? true else { return }
        let history = verb == .resume || verb == .resumeNoMessage
        var key = AgentSessionKey(dir: dir, name: o.name), record: DchHistoryRecord?, named = false
        if history {
            // #719 L-1: dch 1.28.2 names a skip's record, "(record <file>)": that row, always shown.
            if let file = AgentIsland.recordFile(o), let r = store.history.first(where: { $0.key.dir == dir && $0.file == file }) {
                record = r
                named = true
            } else {
                // #714: a line names no aside file. #716 L-1: the row of the name's newest
                // record --all takes (dch skips a stopped one; #719 a held Claude id), else the name's newest.
                let mine = store.history.filter { $0.key == key }, taken = store.reviveAllTaken, sid = o.sessionID ?? ""
                // #720 (QA #535 L-4): a final names its Claude id (dch's rv_say); from 1.28.2 no two
                // taken records of a dir share one, so it lands on its own row, and shows there.
                // #1993: a Codex record's final names its thread (rv_say: the Claude id, else the Codex thread).
                if !sid.isEmpty, let r = mine.first(where: { taken.contains($0.id) && ($0.agent?.sessionID == sid || $0.codex?.threadID == sid) }) {
                    record = r
                    named = true
                } else {
                    record = mine.first { taken.contains($0.id) } ?? mine.first
                }
            }
            guard let r = record else { return }
            key = r.id
        } else {
            guard store.sessions.contains(where: { $0.key == key }) else { return }
        }
        let now = history ? store.historyActions[key] : killedRows[key] ?? store.actions[key]   // #750: under a Kill, the held text
        let text: String
        if let t = AgentIsland.phaseText(o) {
            text = t
        } else if o.isFinal, named || o.failed || o.reason == "in_shell" || AgentIsland.runningTexts.contains(now ?? "") {
            text = AgentIsland.byHand(AgentIsland.finalText(o, verb), record)
        } else { return }
        if history { store.historyActions[key] = text } else { store.holderNames[key] = o.holderName; setRow(key, text) }
        layout()
    }

    /// QA #572 INFO-1: a Stop's or Restart's row text, unless a Kill cut through it:
    /// then the row keeps the Kill's outcome, and the text is held for a Kill that fails.
    private func setRow(_ key: AgentSessionKey, _ text: String) {
        if killedRows[key] != nil { killedRows[key] = text } else { store?.actions[key] = text; noteInfo(key) }
    }

    /// A dir job's end: the summary on the dir line; a row left on a running
    /// text (dch paused it but never reported on it again) is cleared.
    private func dirDone(_ dir: String, _ summary: String) {
        guard let store else { return }
        store.actions[AgentSessionKey(dir: dir, name: "")] = summary
        let running = AgentIsland.runningTexts
        func stale(_ e: (key: AgentSessionKey, value: String)) -> Bool { e.key.dir == dir && running.contains(e.value) }
        store.actions = store.actions.filter { !stale($0) || $0.key.name.isEmpty }
        store.historyActions = store.historyActions.filter { !stale($0) }
    }

    // MARK: - Restart and New session (#579)

    /// A row's Restart agent: `--restart <name> --include-agents -f`, even when
    /// current. A busy row refuses. Its result (a skip included) is the row's text.
    /// #829: false when nothing started; with `sayBusy` (the window's call) a busy row says so
    /// (refuseBusy). The island's own call stays silent, as before.
    @discardableResult
    /// #2060: `force` false: a group's Restart stale agents (only the session's stale agents restart).
    func restart(_ s: AgentSession, sayBusy: Bool = false, force: Bool = true, launch: AgentIsland.ClaudeLaunch = .init()) -> Bool {
        guard let store, case .ok(let dch) = store.restartGate, let args = AgentIsland.restartArgs(s.name, force: force, launch: launch) else { return false }
        let key = s.key
        // #990 (QA #665 INFO-3): an answer, key sequence or Always allow check in flight holds the session: refused, never queued.
        if inFlight.contains(key) {
            if sayBusy { refuseBusy(key, AgentIsland.restartBusyText) }
            return false
        }
        // #2031: a Codex row's restart carries the same words as its Resume: its LIVE record's argv decides (store.history holds
        // ended sessions only); none: plain codex. The record is read in `prepare`, on the runner's queue.
        var prepare: (@Sendable () -> (args: [String]?, out: Data))?
        if AgentIsland.runsCodex(s, records: []), store.controlDch.map({ DchCommand.isAtLeast($0.version, AgentIsland.codexReviveMinimum) }) == true {
            let flags = reviveCodexFlags(), read = readLiveRecords
            prepare = { (args + flags([read([s]).first { $0.key == key }?.argv ?? ["codex"]]), Data()) }
        }
        let started = run(key, dch: dch, args: args, running: AgentIsland.restartingText,
                          bound: DchActionRunner.restartBound, yields: true, onLine: { [weak self] in self?.rowLine($0, key: key) },
                          prepare: prepare) {
            [weak self] r in
            self?.setRow(key, AgentIsland.rowText(r, name: key.name, .restart))
        }
        if !started, sayBusy { refuseBusy(key, AgentIsland.restartBusyText) }
        return started
    }

    /// #829: a Restart or Stop a busy row refused: the row says so, but only over nothing or
    /// another refusal, or over "Allowed automatically" (#927: the click is the newer fact). A running text says what runs (and the window's input lock reads it);
    /// an outcome ("Killed") outlives the refusal. Goes once the job that refused it ends.
    private func refuseBusy(_ key: AgentSessionKey, _ text: String) {
        if let now = store?.actions[key], ![AgentIsland.restartBusyText, AgentIsland.stopBusyText, AgentIsland.killBusyText,
                                            AgentIsland.renameBusyText, AgentIsland.messageBusyText, AgentIsland.groupSetBusyText,
                                            AgentIsland.autoAllowedText, AgentIsland.notInFrontText].contains(now) {
            return
        }
        store?.actions[key] = text
        clearRefusal(key, text)
    }

    // MARK: - Stop (#580)

    /// A row's Stop: `--stop <name> --json`, only on a master at 1.24.0 or
    /// later. A busy row (or its dir under an "all" job) refuses. The ended
    /// session shows in History after one re-read.
    /// #829: false when nothing started; with `sayBusy` (the window's call) a busy row says so.
    @discardableResult
    func stop(_ s: AgentSession, sayBusy: Bool = false) -> Bool {
        guard let store, case .ok(let dch) = store.stopGate, store.canStop(s),
              let args = AgentIsland.stopArgs([s.name]) else { return false }
        let key = s.key
        if inFlight.contains(key) {   // #990: as restart()
            if sayBusy { refuseBusy(key, AgentIsland.stopBusyText) }
            return false
        }
        let started = run(key, dch: dch, args: args, running: AgentIsland.stoppingText,
                          bound: DchActionRunner.restartBound, yields: true, onLine: { [weak self] in self?.rowLine($0, key: key) }) {
            [weak self] r in
            self?.setRow(key, AgentIsland.rowText(r, name: key.name, .stop))
            self?.refreshHistory()
        }
        if !started, sayBusy { refuseBusy(key, AgentIsland.stopBusyText) }
        return started
    }

    // MARK: - Message (#584)

    /// A row's Message…: the composer in the control line, for this row (any other question goes).
    /// Only while open (the panel is key then), on the base gate, for a live row dch can name; a busy
    /// row (a job, or a window action in flight) refuses here and says so, before anything is typed.
    func askMessage(_ s: AgentSession) {
        guard let store, store.expanded, store.verbGate("say").isOK, AgentIsland.passable(s.name),   // #2507
              store.sessions.contains(where: { $0.key == s.key }) else { return }
        if runner.isBusy(s.key) || inFlight.contains(s.key) { return refuseBusy(s.key, AgentIsland.messageBusyText) }
        store.dropQuestions()
        store.ask([s], skipped: 0, global: true)
        store.messageDraft = ""
        layout()
    }

    /// The "⋯" menu's Message all in <tab>…: the composer for the shown tab's live rows, fixed now.
    func askMessageAll() {
        guard let store, store.expanded, store.verbGate("say").isOK else { return }   // #2507
        let t = store.messageAllTargets
        guard !t.rows.isEmpty else { return }
        store.dropQuestions()
        store.ask(t.rows, skipped: t.skipped, global: false)
        store.messageDraft = ""
        layout()
    }

    /// Cancel or Esc: the composer closes and its draft goes.
    func cancelMessage() {
        guard let store, store.messageDraft != nil else { return }
        store.dropQuestions()
        layout()
    }

    /// The panel's Esc: the composer first, else the island collapses.
    func escape() {
        if store?.messageDraft != nil { cancelMessage() } else { setExpanded(false) }
    }

    /// Send or Enter: `--say <names…> --json -- <text>` on the composer's rows still live, the text one argv
    /// element. A row's Message is a job on the row's key; Message all one job per dir under the dir-wide key,
    /// like Stop all, so a dir with any job running (or a row with a window action in flight) is refused whole
    /// and says so. The composer closes; the text goes nowhere but dch's argv.
    /// #584 r2: in the job, before the say, the window's screen guard reads each name (messageScreens): a
    /// refused one is left out of the say and reads as skipped in the window's words. The job's hold (its
    /// key in the runner, its running text, which the window's input lock reads) covers the reads and the say.
    /// A gate that fell while the composer was open closes it and says why on its rows' line.
    func sendMessage() {
        guard let store, let draft = store.messageDraft, let text = AgentIsland.messageText(draft) else { return }
        let rows = store.messageTargets, all = store.asked.tab != nil, io = io
        let tabRows = all ? store.sessionTab.sessions : []
        store.dropQuestions()
        // #1104 (QA #836 INFO-5): a text past the cap closes the composer and says so, as a fallen gate does.
        let long = text.utf8.count > AgentIsland.messageCap
        // #1953 (dch #629): a leading "!" runs a shell command; one session at a time, never a group (dch refuses it with --all)
        let shell = AgentWindowDriver.isShell(text) && (all || rows.count > 1)
        // #2495 (QA n1): a dch shim without `say` refuses in its gate's words, never the busy text.
        // #2507: under a shim, `say` alone (not revive); without one, resumeGate as before.
        let sayGate = store.verbGate("say")
        guard !long, !shell, case .ok(let dch) = sayGate else {
            let why = long ? AgentIsland.messageTooLongText : shell ? AgentIsland.messageShellGroupText
                : store.shim == nil ? "Controls \(sayGate.refusal ?? "")" : "Controls say \(AgentIsland.shimRefusal)"
            for s in rows { store.actions[all ? AgentSessionKey(dir: s.key.dir, name: "") : s.key] = why }
            return layout()
        }
        // #2495 (QA n1): a shim's say takes one name: one job per row, each with its own row text.
        let perDir = all && store.shim == nil
        let jobs = store.shim != nil ? rows.map { ($0.key.dir, [$0]) }
            : Dictionary(grouping: rows, by: \.key.dir).sorted(by: { $0.key < $1.key }).map { ($0.key, $0.value) }
        for (dir, group) in jobs {
            let names = group.map(\.name), only = Set(names)
            let dashed = tabRows.filter { $0.key.dir == dir && !AgentIsland.passable($0.name) }.count
            let key = perDir ? AgentSessionKey(dir: dir, name: "") : group[0].key
            let line: (@MainActor @Sendable (String) -> Void)? = { [weak self] in self?.dirLine($0, dir: dir, .message, only: only) }
            let read = readLiveRecords
            let screens: @Sendable () -> (args: [String]?, out: Data) = {
                // #1994: the rows' own dch records, read on the job's thread like the screens. #1996: only the rows
                // whose list gave no `agent` (an older dch); none, no read.
                let unsaid = group.filter { $0.agent == nil }
                let records = unsaid.isEmpty ? [] : read(unsaid)
                let codex = Set(group.filter { AgentIsland.runsCodex($0, records: records) }.map(\.name))
                let g = AgentIsland.messageScreens(io, dir: dir, names: names, codex: codex)
                return (g.names.isEmpty ? nil : AgentIsland.messageArgs(g.names, text), g.out)
            }
            var started = false
            if !group.contains(where: { inFlight.contains($0.key) }) {
                started = run(key, dch: dch, args: AgentIsland.messageArgs(names, text), running: AgentIsland.sendingText,
                              bound: DchActionRunner.messageBound, onLine: perDir ? line : nil, prepare: screens) { [weak self] r in
                    if perDir { self?.dirDone(dir, AgentIsland.messageTally(r, names: names, dashed: dashed)) } else {
                        self?.setRow(key, AgentIsland.rowText(r, name: key.name, .message))
                    }
                }
            }
            if !started {
                // #1104 (QA #836 INFO-3): the dir line too: never over a running text ("Stopping…"), cleared once free.
                refuseBusy(key, AgentIsland.messageBusyText)
            } else if perDir {
                for s in group { store.actions[s.key] = AgentIsland.sendingText }
            }
        }
        layout()
    }

    // MARK: - Rename (#829 G4)

    /// The window's Rename: `dch -m <name> <alias>` on the row's key with its dir's control env
    /// (never DchConnection.setAlias, which is pinned to Remote Terminal's dir). Live sessions
    /// only; no version gate (-m predates every supported dch). A failure is the row's text; the
    /// alias sidecar's new stamp makes the poller list the dir again. False: nothing ran
    /// (not live, no dch, the text unchanged, or a busy row, which says so).
    @discardableResult
    func rename(_ s: AgentSession, alias: String) -> Bool {
        // #2495 (F4): with a dch shim its path; run() sends `rename NAME -- ALIAS` (actArgs, DchShimBackend.rename's form).
        guard let store, let dch = store.shim?.path ?? store.controlDch?.path,
              let live = store.sessions.first(where: { $0.key == s.key }),
              let args = AgentIsland.renameArgs(live.name, alias, current: live.alias) else { return false }
        let key = live.key, name = live.name, sent = args[2]
        let started = run(key, dch: dch, args: args, running: nil) { [weak self] r in
            guard let self, let store = self.store else { return }
            if let failed = AgentIsland.renameFailure(r, name: name) {
                store.actions[key] = failed
            } else {
                if store.actions[key]?.hasPrefix("Couldn't rename ") == true {
                    store.actions[key] = nil   // an earlier failure's line goes with the rename that worked
                }
                // QA #693 INFO-3: the title, the field's prefill and its unchanged check read the new alias now,
                // not after the poller's next list (up to the 2 s gate floor plus the list). `was`: the alias the
                // listing still shows (an earlier rename's, when one is still shown over it).
                guard let i = store.sessions.firstIndex(where: { $0.key == key }) else { return self.refreshList() }
                let was = self.sentAliases[key]?.was ?? store.sessions[i].alias
                self.sentAliases[key] = sent == was ? nil : AgentIsland.SentAlias(alias: sent, was: was)
                store.sessions[i].alias = sent
            }
            self.refreshList()
        }
        if !started { refuseBusy(key, AgentIsland.renameBusyText) }
        return started
    }

    /// #2062: Move to group / Automatic (by name): `dch --group-set <name> <group>|--auto --json` on the row's key with its
    /// dir's control env, as rename runs. A failure is the row's line (AgentIsland.groupSetFailure), never retried; any
    /// answer asks the poller for a list now (forced: dch's `.group` file is no sidecar the poll gate stats).
    /// #2105: the row moves under its target at once (a local placement, `movedGroups`); a failure puts it back, and the
    /// list read after the answer (or any list that places it elsewhere) wins.
    /// False: nothing ran (not live, no dch, a name dch reads as a flag, or a busy row, which says so).
    /// `configFirst` (New group…, the group just stored): dch's config is written now through syncDchConfig, the debounced
    /// write dropped, and the job's `prepare` waits on `queue` (serial: that write is queued before it) before the launch.
    @discardableResult
    func setGroup(_ s: AgentSession, group: String?, configFirst: Bool = false) -> Bool {
        guard let store, let dch = store.shim.map({ $0.offers("group-set") ? $0.path : nil }) ?? store.controlDch?.path,   // #2495
              let live = store.sessions.first(where: { $0.key == s.key }),
              let args = AgentIsland.groupSetArgs(live.name, group) else { return false }
        let key = live.key, q = queue
        // r3: a manual-only target (dch #721) that dch answers no_group: an older dch skipped its line.
        let manual = group.map { g in
            store.sessionGroups.contains { $0.isManual && SessionGroup.nameKey($0.name) == SessionGroup.nameKey(g) }
        } ?? false
        var prepare: (@Sendable () -> (args: [String]?, out: Data))?
        let gives = givesDchGroups(for: group)
        if let ended = endOpenGroupSwap() {   // #3384: it writes the config first too
            prepare = { ended(); return (args, Data()) }
        } else if gives || configFirst {
            dchConfigGen += 1   // the pending debounced write stands down: this one writes the same list
            syncDchConfig()
            prepare = { q.sync {}; return (args, Data()) }
        }
        // Automatic: the group the patterns give the row (split's rule on the live row, its alias included).
        var auto = live
        auto.group = nil
        let to = AgentIsland.MovedGroup(
            to: (group ?? AgentIsland.split([auto], groups: store.sessionGroups).groups.first { !$0.sessions.isEmpty }?.group.name ?? "",
                 group ?? ""),
            was: (live.group, live.groupManual))
        let started = run(key, dch: dch, args: args, running: nil, prepare: prepare) { [weak self] r in
            guard let self, let store = self.store else { return }
            if let failed = AgentIsland.groupSetFailure(r, manual: manual) {
                store.actions[key] = failed
                // Back where it was, unless a list has placed it since (that list's place stands).
                if self.movedGroups.removeValue(forKey: key) != nil, let i = store.sessions.firstIndex(where: { $0.key == key }),
                   store.sessions[i].group == to.to.group, store.sessions[i].groupManual == to.to.manual {
                    store.sessions[i] = AgentIsland.placed(store.sessions[i], to.was)
                }
            } else if store.actions[key].map(AgentIsland.isGroupSetFailure) == true {
                store.actions[key] = nil   // an earlier move's failure goes with the move that worked
            }
            // The list read after dch's answer wins: the local move goes just before it is applied.
            self.refreshList(force: true) { [weak self] in self?.movedGroups[key] = nil }
        }
        if !started { refuseBusy(key, AgentIsland.groupSetBusyText) }
        else if let i = store.sessions.firstIndex(where: { $0.key == key }) {
            movedGroups[key] = to
            renamedRows.remove(key)   // #3312: this move's own end drops it
            store.sessions[i] = AgentIsland.placed(store.sessions[i], to.to)   // one publish, not one per field
        }
        return started
    }

    /// #2105: the moves setGroup placed, until the list after dch's answer (the feed's overlay).
    private var movedGroups: [AgentSessionKey: AgentIsland.MovedGroup] {
        get { feed.movedGroups }
        set { feed.movedGroups = newValue }
    }

    /// #3312: the rows of a group renamed here, whose overlay lasts until dch's config has the new name.
    private var renamedRows: Set<AgentSessionKey> = []

    /// #3312: dch names each row's group, by hand or by pattern, so between a rename's save and dch's config having it those
    /// rows would stand in the main list. They go along at once, through setGroup's overlay. Only the case: nothing jumps.
    private func placeRenamed(_ groups: [SessionGroup]) {
        guard let store else { return }
        var names = [String: String]()
        for g in groups {
            guard let was = store.sessionGroups.first(where: { $0.id == g.id }) else { continue }
            let key = SessionGroup.nameKey(was.name)
            if key != SessionGroup.nameKey(g.name) { names[key] = g.name }
        }
        guard !names.isEmpty else { return }
        func now(_ name: String?) -> String? { name.map { names[SessionGroup.nameKey($0)] ?? $0 } }
        var moves = [AgentSessionKey: AgentIsland.MovedGroup]()
        func along(_ list: [AgentSession]) -> [AgentSession] {
            list.map { s in
                let to = (group: now(s.group), manual: now(s.groupManual))
                guard to != (s.group, s.groupManual) else { return s }
                // A second rename before the write: dch still lists the first name.
                moves[s.key] = AgentIsland.MovedGroup(to: to, was: movedGroups[s.key]?.was ?? (s.group, s.groupManual))
                return AgentIsland.placed(s, to)
            }
        }
        let rows = along(store.sessions), held = deferred.map(along)
        guard !moves.isEmpty else { return }
        movedGroups.merge(moves) { $1 }
        renamedRows.formUnion(moves.keys)
        if held != nil { deferred = held }   // #768: the list kept while nobody looks
        store.sessions = rows   // one publish
    }

    /// #3312: dch's config has these names (id to name) now, and its answers are in: a renamed row's overlay goes, but for a
    /// group renamed again meanwhile, which dch lists under the name just written until the next sync. Then a list now.
    private func groupsRenamed(_ wrote: [String: String]) {
        guard let store else { return }
        func listed(_ name: String?) -> String? {
            name.map { n in store.sessionGroups.first { SessionGroup.nameKey($0.name) == SessionGroup.nameKey(n) }.flatMap { wrote[$0.id] } ?? n }
        }
        renamedRows = renamedRows.filter { key in
            guard let m = movedGroups[key] else { return false }
            let was = (group: listed(m.to.group), manual: listed(m.to.manual)), again = was != m.to
            movedGroups[key] = again ? AgentIsland.MovedGroup(to: m.to, was: was) : nil
            return again
        }
        refreshList(force: true)
    }

    /// QA #693 INFO-3: the aliases renames set, until the poller lists them (the feed's overlay).
    private var sentAliases: [AgentSessionKey: AgentIsland.SentAlias] {
        get { feed.sentAliases }
        set { feed.sentAliases = newValue }
    }

    /// One poller tick now, not on the next second: the list (and the window's title) shows the
    /// new alias as soon as the poll gate lets it fetch. #2105 `force` (Move to group, one per user action, never on the
    /// timer): lists past the gate and always applies; `before` runs on main just before that list (no poller: at once).
    private func refreshList(force: Bool = false, before: (@MainActor @Sendable () -> Void)? = nil) {
        feed.refresh(force: force, before: before)
    }

    /// #2796: a list read now, past the gate; `done` once it is in the store. Not told while dch does not answer.
    func freshList(_ done: @escaping @MainActor @Sendable () -> Void) {
        refreshList(force: true) { DispatchQueue.main.async { MainActor.assumeIsolated { done() } } }
    }

    /// The "⋯" menu's Stop all in <tab>, or (#744 `global`) Stop all: only asks (the inline line).
    /// QA #572 F2: the rows are fixed now; the answer acts on no other row.
    /// #2060: `group`, a group header's name and its rows: the question and its answer reach those rows only.
    func askStopAll(global: Bool = false, group: (name: String, rows: [AgentSession])? = nil, onThisMac: Bool = false) {
        guard let store, store.stopGate.isOK else { return }   // #2512: Stop's own gate (restartGate for dch, as before)
        let t = store.stopTargets(global: global, in: group?.rows)
        guard !t.stop.isEmpty else { return }
        store.dropQuestions()
        store.ask(t.stop, skipped: t.skipped, dashed: t.dashed, global: global, group: group?.name,
                  onThisMac: onThisMac || group == nil && store.hasFar(global: global))   // #3300
        store.confirmingStopAll = true
        layout()
    }

    /// The inline answer. Stop runs on the asked rows still live; Cancel runs nothing.
    func confirmStopAll(_ yes: Bool) {
        guard let store, store.confirmingStopAll else { return }
        store.confirmingStopAll = false
        if yes { stopAll() } else { layout() }
    }

    /// The asked rows (the shown tab's or, #744, every tab's stoppable ones) by name, never `--all`: one job per
    /// dir under the dir-wide key, like Restart all, so a dir with any job
    /// running is refused whole. Each row shows "Stopping…", then its result;
    /// the dir gets "N stopped, N failed, N skipped".
    private func stopAll() {
        guard let store, case .ok(let dch) = store.stopGate else { return }
        let byDir = Dictionary(grouping: store.stopAllTargets, by: \.key.dir)
        for (dir, all) in byDir.sorted(by: { $0.key < $1.key }) {
            let key = AgentSessionKey(dir: dir, name: "")
            // #1314: a session a window action holds is skipped, and the dir line says so in Stop's busy words.
            let rows = all.filter { !inFlight.contains($0.key) }, held = all.filter { inFlight.contains($0.key) }.map(\.name)
            let busy = held.isEmpty ? nil : held.joined(separator: ", ") + ": " + AgentIsland.stopBusyText
            guard !rows.isEmpty else { store.actions[key] = busy; continue }
            let started = run(key, rows: rows.map(\.name), dch: dch, args: AgentIsland.stopArgs(rows.map(\.name)), running: AgentIsland.stoppingText,
                              bound: DchActionRunner.restartBound, yields: true, onLine: { [weak self] in self?.dirLine($0, dir: dir, .stop) }) {
                [weak self] r in
                guard let self else { return }
                // #749 (QA #572 INFO-R5): a row a Kill cut through counts as killed, as the row reads.
                // #750 (QA #576 INFO-2): only a Kill that worked before this job ended (r.killed).
                self.dirDone(dir, [AgentIsland.tally(r, .stop, title: "Stop all", empty: "nothing stopped"), busy].compactMap { $0 }.joined(separator: "; "))
                self.refreshHistory()
            }
            if started { for s in rows { store.actions[s.key] = AgentIsland.stoppingText } }
        }
        layout()
    }

    // MARK: - Kill (#744)

    /// A row's Kill: only asks (the inline "Kill <name>?" line). Base gate only:
    /// dch -k needs no newer flag and works on any master.
    func askKill(_ s: AgentSession) {
        guard let store, store.verbGate("kill").isOK, AgentIsland.killArgs(s.name) != nil,   // #2507
              store.sessions.contains(where: { $0.key == s.key }) else { return }
        store.dropQuestions()
        store.confirmingKill = s.key
        layout()
    }

    /// The inline answer: Kill runs `dch -k <name>` on the row, if still live; Cancel runs nothing.
    /// QA #572 INFO-1: it cuts through the row's Stop or Restart; any other job (or a Kill
    /// already running) refuses it, and the row says so unless it reads "Killing…".
    func confirmKill(_ yes: Bool) {
        guard let store, store.confirmingKill != nil else { return }
        let target = store.killTarget
        store.confirmingKill = nil
        guard yes, let target, store.verbGate("kill").isOK else { return layout() }
        kill(target)
    }

    /// #829 G3: one row's Kill with no question state of the island's (the window asks its
    /// own): `dch -k <name>` on the row if it is still live. It cuts through the row's Stop or
    /// Restart; any other job refuses it, and the row says so. False: nothing started.
    @discardableResult
    func kill(_ s: AgentSession) -> Bool {
        guard let store, case .ok(let dch) = store.verbGate("kill"), AgentIsland.killArgs(s.name) != nil,
              let live = store.sessions.first(where: { $0.key == s.key }) else { return false }
        let started = killRow(live, dch: dch, done: { _ in })
        if !started { refuseKill(live.key) }
        layout()
        return started
    }

    /// A Kill a busy row refused: the row says so, unless it reads "Killing…" (a Kill
    /// already runs there).
    private func refuseKill(_ key: AgentSessionKey) {
        guard store?.actions[key] != AgentIsland.killingText else { return }
        store?.actions[key] = AgentIsland.killBusyText
        clearRefusal(key, AgentIsland.killBusyText)
    }

    /// #749 (QA #572 INFO-R2): the refusal goes once the job that refused it ended, which
    /// may be one the island does not show (the phone's, a History row's, a New session).
    /// Checked each second while the row still says it; jobs are bounded, so is this.
    /// #750 (QA #576 INFO-1): busy as a Kill sees it; a Stop or Restart since would not refuse one.
    /// #829: `text` is the refusal shown (a Kill's, or a Restart's or Stop's: busy as any job sees it).
    /// #991 (QA #576 INFO-6): one chain per key: a second refusal restarts the 1 s wait, the older chain ends.
    private func clearRefusal(_ key: AgentSessionKey, _ text: String, chain: Int? = nil) {
        let id: Int
        if let chain {
            id = chain
        } else {
            refusalSeq += 1
            id = refusalSeq
            refusalChain[key] = id
        }
        SlackTimer.onMain(after: 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.refusalChain[key] == id else { return }
                guard let store = self.store, store.actions[key] == text else {
                    self.refusalChain[key] = nil
                    return
                }
                let kill = text == AgentIsland.killBusyText
                if kill ? self.runner.isKillBusy(key) : self.runner.isBusy(key) { return self.clearRefusal(key, text, chain: id) }   // #750 (QA #576 INFO-1)
                self.refusalChain[key] = nil
                store.actions[key] = nil
                self.layout()
            }
        }
    }

    /// #991: the live clearRefusal chain's id per key; an older chain sees another and ends.
    private var refusalChain: [AgentSessionKey: Int] = [:], refusalSeq = 0

    /// `dch -k <name>` with its dir's control env, on the row's key, beside a Stop or
    /// Restart there (else a busy row refuses: false). "Killing…", then "Killed" or why
    /// not, and (`refresh`) one History re-read; the row itself goes on the poller's
    /// next tick. `done` gets dch's result.
    @discardableResult
    private func killRow(_ s: AgentSession, dch: String, refresh: Bool = true,
                         done: @escaping @MainActor @Sendable (DchActionResult) -> Void) -> Bool {
        let key = s.key
        return run(key, dch: dch, args: AgentIsland.killArgs(s.name), running: AgentIsland.killingText, kill: true) { [weak self] r in
            guard let self else { return }
            let text = AgentIsland.killText(r)
            if AgentIsland.killed(r) || AgentIsland.killGone(r) {
                self.store?.actions[key] = text
                self.noteInfo(key)
            } else {
                // #749 (QA #572 INFO-R4): a failed or cancelled Kill hands the row back to the Stop
                // or Restart it cut through: a result of theirs held back shows first; a phase (or
                // none) leaves the Kill's text, until their next line.
                let held = self.killedRows.removeValue(forKey: key) ?? ""
                self.store?.actions[key] = held.isEmpty || AgentIsland.runningTexts.contains(held) ? text : "\(held); \(text)"
            }
            if refresh { self.refreshHistory() }
            done(r)
        }
    }

    /// The "⋯" menu's Kill all in <tab>, or Kill all (`global`): only asks.
    /// QA #572 F1: the rows are fixed now; the answer acts on no other row.
    func askKillAll(global: Bool = false, group: (name: String, rows: [AgentSession])? = nil, onThisMac: Bool = false) {
        guard let store, store.verbGate("kill").isOK else { return }   // #2507
        let t = store.killTargets(global: global, in: group?.rows)
        guard !t.kill.isEmpty else { return }
        store.dropQuestions()
        store.ask(t.kill, skipped: t.skipped, global: global, group: group?.name,
                  onThisMac: onThisMac || group == nil && store.hasFar(global: global))   // #3300
        store.confirmingKillAll = true
        layout()
    }

    /// The inline answer. Kill runs on the asked rows still live; Cancel runs nothing.
    func confirmKillAll(_ yes: Bool) {
        guard let store, store.confirmingKillAll else { return }
        store.confirmingKillAll = false
        if yes { killAll() } else { layout() }
    }

    /// The asked rows by name, never `-kl` (it kills every session in the dir, listed
    /// or not). dch -k takes one name, so one call per row on the row's key, with its
    /// dir's env; a row running a job Kill may not cut through is left alone (busy) and
    /// says so, as under its own Kill (#749).
    /// Each dir gets "N killed, N already ended, N failed, N busy" once its last call
    /// is back, unless a dir-wide job's text is up there (QA #572 INFO-2: the rows say
    /// their own). One History re-read once every call is back (INFO-3).
    private func killAll() {
        guard let store, case .ok(let dch) = store.verbGate("kill") else { return }
        let all = KillTally(left: 0)
        for (dir, rows) in Dictionary(grouping: store.killAllTargets, by: \.key.dir).sorted(by: { $0.key < $1.key }) {
            let tally = KillTally(left: rows.count), dirKey = AgentSessionKey(dir: dir, name: "")
            let finish = { @MainActor @Sendable [weak self] in
                guard tally.left == 0, let self else { return }
                guard self.runner.hasJob(dirKey) else {
                    self.store?.actions[dirKey] = tally.line
                    return
                }
                // #991 (QA #576 INFO-5): beside a dir job a Kill ran: the tally once it ends, unless its
                // own end wrote the dir line (the island's Stop or Restart all counts the kills itself).
                if tally.busy < rows.count { self.killTallyAfter(dirKey, tally.line, over: self.store?.actions[dirKey]) }
            }
            for s in rows {
                let started = killRow(s, dch: dch, refresh: false) { [weak self] r in
                    tally.count(r)
                    tally.left -= 1
                    finish()
                    all.left -= 1
                    if all.left == 0 { self?.refreshHistory() }
                }
                if started {
                    all.left += 1
                } else {
                    tally.busy += 1
                    tally.left -= 1
                    refuseKill(s.key)   // #749 (QA #572 INFO-R3): as the row's own Kill, under any job
                }
            }
            finish()
        }
        layout()
    }

    /// One Kill all dir's count (or every dir's calls left), on main.
    /// #991 (QA #576 INFO-5): Kill all's dir tally once the dir job beside it (the phone's Stop or Restart
    /// all, which writes no dir line here) ended, checked each second; jobs are bounded, so is this.
    /// `over`: the dir line then; a line written since (the island's own job's summary) stays.
    private func killTallyAfter(_ dirKey: AgentSessionKey, _ line: String, over: String?) {
        SlackTimer.onMain(after: 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let store = self.store, store.actions[dirKey] == over else { return }
                if self.runner.hasJob(dirKey) { return self.killTallyAfter(dirKey, line, over: over) }
                store.actions[dirKey] = line
                self.layout()
            }
        }
    }

    @MainActor private final class KillTally {
        var left: Int, killed = 0, gone = 0, failed = 0, busy = 0
        init(left: Int) { self.left = left }
        func count(_ r: DchActionResult) {
            if AgentIsland.killed(r) { killed += 1 } else if AgentIsland.killGone(r) { gone += 1 } else { failed += 1 }
        }
        var line: String { AgentIsland.killTally(killed: killed, gone: gone, failed: failed, busy: busy) }
    }

    /// The header "⋯".
    func showControlsMenu() {
        guard store != nil else { return }
        popUpMenu(makeControlsMenu())
    }

    /// New session ▸ recent folders, Choose folder…; Restart stale agents, Restart all agents (force);
    /// Stop all in <tab>, Stop all, Kill all in <tab>, Kill all (#744). Off,
    /// with the gate's reason under them, while the gate refuses.
    /// #897: the "..." items' gates, shared by the island's menu and the window's sidebar "..." (one rule, two menus).
    /// `on`: the base gate (resumeGate), never New session's (#2803); `needs`: Restart's and Stop's dch hint; no store: no live session.
    /// #2507: `create`, `killOn`, `say`: New session's, Kill's and Message all's own gates (store.verbGate).
    /// #2512: `restartOn`, `stopOn`: Restart's and Stop's (store.restartOn, stopOn); `stopNeeds`: Stop's own hint
    /// (store.stopNeeds, the same as `needs` for dch). Without a shim both gates are `on`, as before.
    struct ControlGates: Equatable {
        let on: Bool
        var create = false, killOn = false, say = false, restartOn = false, stopOn = false
        let needs: String?
        var stopNeeds: String? = nil
        let live: Bool
        let stopTab: Bool, stopAll: Bool, killTab: Bool, killAll: Bool
        /// Restart stale agents and Restart all agents (force): off with history only (#580 addendum 2: and below 1.24.1).
        var restart: Bool { restartOn && needs == nil && live }
        func stop(global: Bool) -> Bool { stopOn && stopNeeds == nil && (global ? stopAll : stopTab) }
        func kill(global: Bool) -> Bool { killOn && (global ? killAll : killTab) }
    }

    static func controlGates(_ store: AgentIslandStore?) -> ControlGates {
        ControlGates(on: store?.controlsMenu.refused == nil, create: store?.verbGate("create").isOK ?? true,
                     killOn: store?.verbGate("kill").isOK ?? true, say: store?.verbGate("say").isOK ?? true,
                     restartOn: store?.restartOn ?? true, stopOn: store?.stopOn ?? true,   // #2512
                     needs: store?.restartNeeds, stopNeeds: store?.stopNeeds, live: !(store?.sessions.isEmpty ?? true),
                     stopTab: !(store?.stopTargets(global: false).stop.isEmpty ?? true),
                     stopAll: !(store?.stopTargets(global: true).stop.isEmpty ?? true),
                     killTab: !(store?.killTargets(global: false).kill.isEmpty ?? true),
                     killAll: !(store?.killTargets(global: true).kill.isEmpty ?? true))
    }

    func makeControlsMenu() -> NSMenu {
        let store = self.store, m = store?.controlsMenu ?? .init(recent: [], refused: nil), g = Self.controlGates(store)
        let menu = NSMenu(), sub = NSMenu()
        menu.autoenablesItems = false
        sub.autoenablesItems = false
        for f in m.recent {
            sub.addItem(AgentIslandMenuItem((f as NSString).abbreviatingWithTildeInPath) { [weak self] in self?.newSession(in: f) })
        }
        if !m.recent.isEmpty { sub.addItem(.separator()) }
        sub.addItem(AgentIslandMenuItem(AgentIsland.chooseFolderLabel) { [weak self] in self?.chooseNewSessionFolder() })
        sub.addItem(.separator())
        sub.addItem(AgentIslandMenuItem(AgentIsland.newSessionFormLabel, enabled: g.create) { [weak self] in self?.openNewSessionForm() })
        let new = AgentIslandMenuItem(AgentIsland.newSessionLabel, enabled: g.create)
        new.submenu = sub
        menu.addItem(new)
        // Restart all only reaches live sessions: off with history only.
        // #580 addendum 2: both off under a 1.24.0 control dch, reading "(needs dch 1.24.1)".
        let needs = g.needs
        menu.addItem(AgentIslandMenuItem(AgentIsland.label(AgentIsland.restartAllLabel, needs: needs), enabled: g.restart) {
            [weak self] in self?.askRestartAll()
        })
        menu.addItem(AgentIslandMenuItem(AgentIsland.label(AgentIsland.restartAllForceLabel, needs: needs), enabled: g.restart) {
            [weak self] in self?.askRestartAll(force: true)
        })
        // #580: the shown tab's sessions; off when none of them can stop.
        let tab = store?.sessionTab.label ?? "Sessions"
        menu.addItem(AgentIslandMenuItem(AgentIsland.label(AgentIsland.stopAllLabel(tab: tab), needs: g.stopNeeds),
                                         enabled: g.stop(global: false)) { [weak self] in self?.askStopAll() })
        // #744: every tab's; then the non-graceful Kill all, per tab and every tab (base gate only).
        menu.addItem(AgentIslandMenuItem(AgentIsland.label(AgentIsland.stopAllGlobalLabel, needs: g.stopNeeds),
                                         enabled: g.stop(global: true)) { [weak self] in self?.askStopAll(global: true) })
        menu.addItem(AgentIslandMenuItem(AgentIsland.killAllLabel(tab: tab), enabled: g.kill(global: false)) {
            [weak self] in self?.askKillAll()
        })
        menu.addItem(AgentIslandMenuItem(AgentIsland.killAllGlobalLabel, enabled: g.kill(global: true)) {
            [weak self] in self?.askKillAll(global: true)
        })
        // #584: the shown tab's live sessions, by name; the base gate only (dch answers an old master itself).
        menu.addItem(AgentIslandMenuItem(AgentIsland.messageAllLabel(tab: tab),
                                         enabled: g.say && !(store?.messageAllTargets.rows.isEmpty ?? true)) {
            [weak self] in self?.askMessageAll()
        })
        if let why = m.refused {
            menu.addItem(.separator())
            menu.addItem(AgentIslandMenuItem(AgentIsland.controlsNote(why, shim: store?.shim != nil, restartOn: g.restartOn,
                                                                      stopOn: g.stopOn), enabled: false))   // #2510, #2512
        }
        return menu
    }

    /// The "⋯" menu's Restart stale agents, or (#700) Restart all agents (force):
    /// only asks (the inline line); one restart question at a time.
    /// #2060: `group`, a group header's name and its rows: the answer restarts those rows by name, never `--all`.
    func askRestartAll(force: Bool = false, group: (name: String, rows: [AgentSession])? = nil, onThisMac: Bool = false) {
        guard let store, store.restartGate.isOK, !store.sessions.isEmpty, group?.rows.isEmpty != true else { return }
        store.dropQuestions()
        if let group { store.ask(group.rows, skipped: 0, global: false, group: group.name, onThisMac: onThisMac) }
        store.restartAllForce = force
        store.confirmingRestartAll = true
        layout()
    }

    /// The inline answer. Restart runs Restart all; Cancel runs nothing.
    func confirmRestartAll(_ yes: Bool) {
        guard let store, store.confirmingRestartAll else { return }
        store.confirmingRestartAll = false
        if yes { restartAll(force: store.restartAllForce) } else { layout() }
    }

    /// `--restart --all --include-agents --json` (no -f: stale agents only; #700:
    /// `force` adds -f), one job per dir with a live session under the dir-wide key.
    /// A row shows dch's phases once it reaches it ("Pausing…"), then its result;
    /// the dir gets the summary.
    private func restartAll(force: Bool) {
        guard let store, case .ok(let dch) = store.restartGate else { return }
        // #2060: a group's: each asked row still live, by name (`--all` would reach the dir's other sessions).
        if store.asked.group {
            for s in store.sessions where store.asked.keys.contains(s.key) { restart(s, sayBusy: true, force: force) }
            return layout()
        }
        // #2495: a dch shim's restart has no `--all`: every live row by name.
        if store.shim != nil {
            for s in store.sessions { restart(s, sayBusy: true, force: force) }
            return layout()
        }
        for dir in Set(store.sessions.map(\.key.dir)).sorted() {
            let key = AgentSessionKey(dir: dir, name: "")
            // #1314: --all restarts every row: one a window action holds refuses the dir, which says so.
            let rows = store.sessions.filter { $0.key.dir == dir }
            if rows.contains(where: { inFlight.contains($0.key) }) {
                store.actions[key] = AgentIsland.restartBusyText
                continue
            }
            // #2031: the dir's live records (read in `prepare`, on the runner's queue, only with a Codex row on dch 1.189.0).
            let all = force ? AgentIsland.restartAllForceArgs : AgentIsland.restartAllArgs, version = store.controlDch?.version
            let flags = reviveCodexFlags(), read = readLiveRecords
            run(key, rows: rows.map(\.name), dch: dch, args: all,
                running: force ? AgentIsland.restartAllForceRunningText : AgentIsland.restartAllRunningText,
                bound: DchActionRunner.restartBound, yields: true, onLine: { [weak self] in self?.dirLine($0, dir: dir, .restart) },
                prepare: { (AgentIsland.withCodexRestartFlags(all, rows: rows, records: read(rows), dch: version, flags: flags), Data()) }) {
                [weak self] r in self?.dirDone(dir, AgentIsland.restartAllSummary(r))
            }
        }
    }

    /// New session in `folder`: `--spawn <name> <command>` with the Process cwd
    /// set to it, into the island's first socket dir (it shows on the next tick).
    /// #606: the command is the setting's, else inferred first (off main).
    func newSession(in folder: String) {
        guard store?.verbGate("create").isOK == true else { return }   // #2507
        // #1228: the Default model, read when it starts (on main: newSessionCommand's `done`); Restart/Resume never pass here.
        newSessionCommand { [weak self] command in
            self?.spawn(in: folder, command: AgentIsland.withModel(command, model: EngineSettings.current.agentIslandDefaultModel,
                                                                    effort: EngineSettings.current.agentIslandDefaultEffort))
        }
    }

    /// spec 6.1: a --spawn's env: spawnEnv's strip, then each contributor in order. Pure; runs on the runner's queue.
    nonisolated static func spawnEnv(_ env: [String: String], argv: [String],
                                     _ contributors: [SessionEnvContributor]) -> [String: String] {
        contributors.reduce(AgentIsland.spawnEnv(env)) { $1(argv, $0) }
    }

    /// #847: the socket dir a new session goes to.
    func spawnDir() -> String { historyDirs().first ?? DchCommand.defaultSocketDir }

    /// The one --spawn (#847: the island's New session, the window's form and quick shell). `name` nil:
    /// the folder's free name; given, it must pass the form's shape rule. nil: nothing runs (the gate
    /// refuses, a bad name, the key busy); else the session's key, and `done` later gets the key on
    /// success or the failure text, which also goes to the dir-wide line.
    @discardableResult
    func spawn(in folder: String, command: [String], name: String? = nil, group: String? = nil,
               done: (@MainActor @Sendable (AgentSessionKey?, String?) -> Void)? = nil) -> AgentSessionKey? {
        // #2494: with a dch shim set, its `create NAME [--group G] --cwd FOLDER -- ARGV` (no dch version gate); else dch's --spawn.
        let shim = spawnShim()
        guard let store, case .ok(let dch) = shim.map({ DchCommand.Gate.ok($0.path) }) ?? store.verbGate("create") else { return nil }
        let dir = spawnDir()
        if let name, name.isEmpty || name.contains(where: \.isWhitespace) || AgentNewSession.nameError(name, taken: [], dir: dir) != nil {
            return nil
        }
        let taken = AgentIsland.spawnTaken(dir: dir, sessions: store.sessions, history: store.history)
        // QA #713 INFO-3: the island's automatic name fits dch's room in `dir` too.
        let picked = name ?? AgentNewSession.autoName(folder: folder, taken: taken, dir: dir)
        let args = shim != nil ? AgentIsland.shimCreateArgs(picked, command: command, group: group, cwd: folder)
            : AgentIsland.newSessionArgs(folder: folder, command: command, taken: taken, name: picked, group: group)
        let key = AgentSessionKey(dir: dir, name: picked)
        // #2009: the argv contributors run on the runner's queue, under the job's hold; none: the args as built.
        let argvContributors = sessionArgvContributors()
        let viaShim = shim != nil
        let gives = givesDchGroups(for: group), q = queue   // #3364: as setGroup's `configFirst`
        if gives {
            dchConfigGen += 1
            syncDchConfig()
        }
        let prepare: (@Sendable () -> (args: [String]?, out: Data))? = argvContributors.isEmpty && !gives ? nil : { @Sendable () -> (args: [String]?, out: Data) in
            if gives { q.sync {} }
            let argv = argvContributors.reduce(command) { $1($0) }
            return (viaShim ? AgentIsland.shimCreateArgs(key.name, command: argv, group: group, cwd: folder)
                : AgentIsland.newSessionArgs(folder: folder, command: argv, taken: taken, name: key.name, group: group), Data())
        }
        // #3384: a swap of group names that is half way ends before the session stands in one of them.
        let ended = group == nil ? nil : endOpenGroupSwap()
        let first = ended.map { e -> @Sendable () -> (args: [String]?, out: Data) in { e(); return prepare?() ?? (args, Data()) } } ?? prepare
        let route = AgentRouteNote(poolRoutes())   // #3595
        let started = run(key, dch: dch, args: args, running: nil, cwd: folder, spawn: command, route: route, prepare: first) { [weak self] r in
            guard let store = self?.store else { return }
            // #2494: a shim's failure is its error object's message (else code, else exit), never the raw JSON.
            let failed = viaShim ? (r.status == 0 ? nil : "New session failed: " + DchShimBackend.failureText(r.text, status: r.status))
                : AgentIsland.spawnText(r, name: key.name)
            if let failed { store.actions[AgentSessionKey(dir: dir, name: "")] = failed } else { route.worked(key) }
            done?(failed == nil ? key : nil, failed)
            // #2142: list now, not on the next tick past the gate's 2 s floor: the window lands the row at once
            if failed == nil { self?.refreshList(force: true) }
        }
        return started ? key : nil
    }

    /// #606: New session's command to `done`, on main: the setting as typed;
    /// unset, inferred off main from the live sessions' records and the history
    /// already read, and stored when a real source gave it. Nothing found: `claude`,
    /// not stored. Settings asks too, when its field appears.
    func newSessionCommand(_ done: @escaping @MainActor ([String]) -> Void) {
        let typed = AgentIsland.shellWords(EngineSettings.current.agentIslandNewSessionCommand)
        guard typed.isEmpty else { done(typed); return }
        let sessions = store?.sessions ?? [], history = store?.history ?? [], read = readLiveRecords
        queue.async {
            let inferred = AgentIsland.inferredCommand(live: read(sessions), history: history)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let inferred, EngineSettings.current.agentIslandNewSessionCommand.isEmpty {
                        Preferences.agentIslandNewSessionCommand = AgentIsland.shellLine(inferred)
                    }
                    done(inferred ?? ["claude"])
                }
            }
        }
    }

    /// "Choose folder…": the island collapses, then the chooser; a folder spawns.
    func chooseNewSessionFolder() {
        guard let store, store.verbGate("create").isOK else { return }
        setExpanded(false)
        chooseFolder(FolderAsk(prompt: FolderAsk.start) { [weak self] path in
            if let path { self?.newSession(in: path) }
        })
    }

    /// #910 "New session\u{2026}": the island collapses, then the window's form (it starts nothing itself).
    func openNewSessionForm() {
        guard let store, store.verbGate("create").isOK else { return }
        setExpanded(false)
        showNewSessionForm()
    }

    /// The live chooser: directories only, after activating the app (an
    /// LSUIElement app's panel would open behind the front app). Non-modal.
    private static func openFolderPanel(_ done: FolderAsk) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = done.prompt   // #1096 3: the caller's word (FolderAsk.choose fills a field, .start starts)
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { resp in
            MainActor.assumeIsolated { done(resp == .OK ? panel.url?.path : nil) }
        }
    }

    /// Size the panel to the island so nothing outside it eats clicks. #581: an
    /// open island never closes itself (a Resume's re-read can land before the
    /// tick shows the revived session); a collapsed one hides with nothing to
    /// show: no session and no history.
    func layout() {
        guard let store else { return }
        shown = store.expanded || store.showsIsland
        guard showsPanel else { return }
        if let g = currentGeometry(), g != store.geometry { store.geometry = g }
        guard shown else { panel?.orderOut(nil); return }
        let panel = self.panel ?? makePanel(store)
        // #2360 (stalls R1): an unchanged frame is not set again (it forced a display of the panel on every tick); a
        // frame the panel no longer has (another panel, AppKit moved it) is.
        let frame = store.geometry.frame(store.size)
        if panelPlaced.map({ $0.asked != frame || $0.got != panel.frame }) ?? true {
            panel.setFrame(frame, display: true)
            panelPlaced = (frame, panel.frame)
        }
        if !panel.isVisible { orderPanelFront(panel) }
    }

    private func makePanel(_ store: AgentIslandStore) -> AgentIslandPanel {
        let p = AgentIslandPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovable = false
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        // Above the menu bar (24) and status items, below menus (101).
        p.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.onEscape = { [weak self] in self?.escape() }
        let host = FirstClickHostingView(rootView: AgentIslandView(
            store: store,
            onToggle: { [weak self] in self?.setExpanded(!(self?.store?.expanded ?? true)) },
            onRow: { [weak self] in self?.jump($0) },
            onFar: { [weak self] in self?.jump(far: $0) },
            onAnswer: { [weak self] in self?.answer($0, $1, $2) },
            onFarAnswer: { [weak self] in self?.answer(far: $0, $1, $2) },
            onFarAgain: { [weak self] in self?.readAgain(far: $0) },
            onTab: { [weak self] in self?.showGroup($0) },
            onHistory: { [weak self] in self?.showHistory() },
            onResume: { [weak self] in self?.resume($0) },
            onResumeAll: { [weak self] in self?.resumeCrashed() },
            onResumeNoMessage: { [weak self] in self?.resume($0, noMessage: true) },
            onResumeAllNoMessage: { [weak self] in self?.resumeCrashed(noMessage: true) },
            onRestart: { [weak self] in self?.restart($0) },
            onControls: { [weak self] in self?.showControlsMenu() },
            onAgentsWindow: { [weak self] in self?.setExpanded(false); AgentsWindow.shared.show() },
            onPlanLimits: { [weak self] in self?.showPlanLimits($0) },
            onPoolSettings: { [weak self] in self?.setExpanded(false); self?.openPoolSettings() },
            onConfirmRestartAll: { [weak self] in self?.confirmRestartAll($0) },
            onStop: { [weak self] in self?.stop($0) },

            onConfirmStopAll: { [weak self] in self?.confirmStopAll($0) },
            onKill: { [weak self] in self?.askKill($0) },
            onConfirmKill: { [weak self] in self?.confirmKill($0) },
            onConfirmKillAll: { [weak self] in self?.confirmKillAll($0) },
            onPin: { [weak self] in self?.pin($0) },
            onPinLive: { [weak self] in self?.pin(live: $0) },
            onRemove: { [weak self] in self?.remove($0) },
            onClearUnpinned: { [weak self] in self?.askClearUnpinned() },
            onConfirmClear: { [weak self] in self?.confirmClearUnpinned($0) },
            onMessage: { [weak self] in self?.askMessage($0) },
            onSendMessage: { [weak self] in self?.sendMessage() },
            onCancelMessage: { [weak self] in self?.cancelMessage() }))
        host.sizingOptions = []
        p.contentView = host
        panel = p
        return p
    }

    /// #2034: the line's agent mark (the row marker's AgentKind) when its harness is not the focused row's; internal for the rows.
    static func marked(_ u: AgentPlanUsage, line: String, focused: String) -> AgentPlanUsage {
        var u = u
        u.other = line == focused ? nil : (line == "codex" ? .codex : .claude)
        return u
    }

    /// #1537: the plan usage line, re-read with the clock now (a value past its reset drops); assigned only on a change.
    func readPlanUsage() {   // internal for #1898's rows
        guard let store else { return }
        let now = Date().timeIntervalSince1970
        // #1552: off, never read. A harness with no current account yet (Codex before its pool) keeps Claude's line, not none.
        // #1999: and with no Claude account at all, the Codex line (a Codex-only pool still shows its limits).
        // Not lazy.compactMap.first: on an Array it reads the winning harness twice (startIndex, then subscript).
        var u: AgentPlanUsage? = nil
        if EngineSettings.current.agentIslandShowPlanUsage { for h in planHarness == "claude" ? ["claude", "codex"] : ["codex", "claude"] { if let v = planUsage(now, h) { u = Self.marked(v, line: h, focused: planHarness); break } } }
        guard store.planUsage != u else { return }
        store.planUsage = u
        // #1898: the line's value moved (the pool published a sample or a reset): an open popover re-reads; no line, no popover.
        if store.planLimits != nil { if u == nil { closePlanLimits() } else { readPlanLimits() } }
    }

    /// #2011: the line's harness: the focused row's ("codex" by AgentIsland.runsCodex, no record read on main); no focused
    /// row, or one not running Codex: "claude".
    var planHarness: String {
        guard let key = store?.focusKey, let s = store?.sessions.first(where: { $0.key == key }) else { return "claude" }
        return AgentIsland.runsCodex(s, records: []) ? "codex" : "claude"
    }

    /// #1898: the plan usage line's popover opens (read now) or closes. Only while the line is drawn.
    /// #2202: `sidebar`: the Agents window sidebar's line (drawn while the window shows, the island open or not); the popover
    /// is anchored to the line that opened it, so a click on the other line moves it there (one open at a time).
    func showPlanLimits(_ on: Bool, sidebar: Bool = false) {
        guard let store else { return }
        // #3225: the click that closed the popover of this line does not open it again.
        let line = sidebar ? "sidebar" : "island"
        if !on, store.planLimits != nil, store.planLimitsInSidebar == sidebar { planClick.closes(line) }
        if on, planClick.closed(line) { return }
        guard on, sidebar ? windowWatching : store.expanded, store.planUsage != nil else {
            // #2202 QA n1: a close is its caller's only while that line owns the popover: the island's late onClose (its
            // NSPopover finishing after the click that opened the sidebar's) leaves the sidebar's open. An open's refusal closes.
            if on || store.planLimitsInSidebar == sidebar { closePlanLimits() }
            return
        }
        if store.planLimitsInSidebar != sidebar { store.planLimitsInSidebar = sidebar }
        readPlanLimits()
    }

    private func readPlanLimits() {
        planLimitsReads += 1
        let now = Date().timeIntervalSince1970
        let l = planLimits(now)
        if let s = paceSamples { store?.planLimits = l?.withPace(s, now: now) } else { store?.planLimits = l }
        // #1899: the pace's samples are read once per open, off main; a re-read while open reuses them.
        guard l != nil, paceSamples == nil, paceTask == nil else { return }
        planPaceReads += 1
        paceTask = Task { @MainActor [weak self] in
            guard let s = await self?.planPace(now), !Task.isCancelled, let self else { return }
            self.paceTask = nil
            self.paceSamples = s
            if let cur = self.store?.planLimits { self.store?.planLimits = cur.withPace(s, now: Date().timeIntervalSince1970) }
        }
    }

    /// #1898/#1899: the popover closes; its pace read in flight is dropped and the next open reads afresh.
    private func closePlanLimits() {
        store?.planLimits = nil
        if store?.planLimitsInSidebar == true { store?.planLimitsInSidebar = false }   // #2202: the next open picks its line
        paceTask?.cancel()
        paceTask = nil
        paceSamples = nil
    }

    /// Only the panel's own view expands it, so a nil panel (tests) just skips the window work.
    func setExpanded(_ on: Bool) {
        guard let store, store.expanded != on, !on || store.showsIsland else { return }
        store.expanded = on
        // QA #607 INFO-1: only a lit, unlocked screen takes a click: a missed wake or
        // unlock clears here (Stats does the same on popover open).
        if on, screen.hidden { screen.apply(.popoverShown); pushHidden() }
        if on { takeFar(laysOut: false) }   // #3300: what the collapsed island passed over; laid out below
        if on, let d = deferred { deferred = nil; store.sessions = d }   // #768
        // #581: nothing live: open on History.
        if on, store.sessions.isEmpty, store.far.rows.isEmpty, !store.history.isEmpty { store.historyTab = true }
        if on { readPlanUsage() }   // #1537: before layout(), the line's row counts in the size
        if !on {
            if !store.planLimitsInSidebar { closePlanLimits() }   // #1898: the popover goes with the island (#2202: not the sidebar's)
            store.focusKey = nil   // #1536: the next open picks its own
            store.notices = [:]; store.cards = [:]; readAt = [:]
            store.dropQuestions()
            store.actions = store.actions.filter { runner.isBusy($0.key) }   // a running one keeps its "Resuming…"
            store.historyActions = store.historyActions.filter { runner.isBusy($0.key) }
        }
        refreshCards()
        if on { refreshHistory() }
        panel?.keyable = on
        layout()
        if on {
            panel?.makeKey()
            outsideClick = monitorClicks { [weak self] in
                // macOS 27 reports clicks on our own windows here too: keep those.
                guard let self, let f = self.panel?.frame, !f.contains(NSEvent.mouseLocation),
                      !(self.panel?.childWindows ?? []).contains(where: { $0.frame.contains(NSEvent.mouseLocation) }) else { return }   // #1898
                self.setExpanded(false)
            }
            watchOwnWindows()
        } else {
            unwatch()
            // Hand key focus back: out and straight back in, no animation.
            if let panel, panel.isKeyWindow { panel.orderOut(nil); layout() }
        }
    }

    /// #1581 (OQ-95): the optional global shortcut toggles: an open island closes, a closed one opens as `openFocused`.
    func toggleFocused() {
        if store?.expanded == true { setExpanded(false) } else { openFocused() }
    }

    /// #1536 (OQ-95): the launcher's Open Agent Island command and its optional shortcut. Opens the island
    /// expanded (setExpanded's gates hold: nothing live and no history keeps it hidden) and focuses the first
    /// session that needs input in drawn order, Sessions then each group in list order (its tab is shown), else the first
    /// session drawn. False only with no store (the extension off or untrusted), so the caller can open Settings.
    @discardableResult
    func openFocused() -> Bool {
        guard let store else { return false }
        setExpanded(true)
        let all = store.everyRow   // #3300: the other Macs' too, as drawn
        guard store.expanded, let hit = all.first(where: { store.isBlocked($0.row) }) ?? all.first else { return true }
        store.historyTab = false
        store.groupTab = hit.group
        store.focusKey = hit.row.liveKey
        readPlanUsage()   // #2011: the line follows the focused row's harness
        refreshCards()   // the tab may have changed: read the shown tab's blocked screens
        return true
    }

    /// #1112: the open island also closes when the user turns to another Prosper window: a mouse down in
    /// it (the local monitor) or it taking key (typing there). Armed after makeKey, so the panel taking
    /// key never counts, and the window it took key from only resigns (not observed).
    private func watchOwnWindows() {
        ownClick = monitorOwnClicks { [weak self] w, p in self?.turnedAway(to: w, at: p) }
        focusObservers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] n in
                let w = n.object as? NSWindow
                MainActor.assumeIsolated { self?.keyTaken(by: w) }
            },
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.menusTracking += 1 }
            },
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.menuEnded() }
            },
        ]
    }

    /// 584's draft: a window that takes key with no click (a hotkey panel, one that opens itself) never
    /// drops an unsent message; a click elsewhere still closes the island and drops it.
    private func keyTaken(by w: NSWindow?) {
        guard store?.messageDraft == nil else { return }
        turnedAway(to: w, at: nil)
    }

    private func menuEnded() { menusTracking = max(0, menusTracking - 1) }   // an end whose begin came before expand

    /// #1112: a mouse down at `p` (screen) in `window`, or `window` taking key (p nil). Closes the island
    /// unless a menu tracks, the window is the panel, or the click lands inside the panel's frame (a
    /// see-through corner of the island over the window below).
    func turnedAway(to window: NSWindow?, at p: NSPoint?) {
        // R995-1112c: menusTracking counts every NSMenu of the app (a Settings popup too); it can only keep the island open longer.
        // #1898: the plan limits popover is a child window of the panel: a click or key there is the island's own.
        guard menusTracking == 0, let window, window !== panel, panel == nil || window.parent !== panel else { return }
        if let p, panel?.frame.contains(p) == true { return }
        setExpanded(false)
    }

    /// Every monitor and observer the open island holds, off (collapse and teardown).
    private func unwatch() {
        for m in [outsideClick, ownClick].compactMap({ $0 }) { removeMonitor(m) }
        outsideClick = nil
        ownClick = nil
        for o in focusObservers { center.removeObserver(o) }
        focusObservers = []
        menusTracking = 0
    }

    // MARK: - Prompt cards (#475)

    /// While expanded, re-read a blocked session's screen whenever its output
    /// moved since the last read (activity is the .act mtime); drop the cards of
    /// rows that are no longer blocked. #571: shown rows only, so a session under
    /// the other tab is never read.
    func refreshCards() {
        refreshFarCards()   // #3285: the other Macs', on their own
        guard let store, store.expanded else { return }
        let blocked = store.visible.filter { $0.state == .blocked }
        let keys = Set(blocked.map(\.key))
        store.cards = store.cards.filter { keys.contains($0.key) }
        for k in readAt.keys where !keys.contains(k) { _ = bump(k) }   // a read still queued is stale
        readAt = readAt.filter { keys.contains($0.key) }
        for s in blocked where readAt[s.key] != s.activity && !inFlight.contains(s.key) {
            readAt[s.key] = s.activity
            let key = s.key, gen = bump(key), io = io
            queue.async { [weak self] in
                let card = AgentPrompt.card(screen: io.read(key))
                _ = AgentIslandGeometry.cardHeight(card)   // measure here, main only hashes
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.setCard(card, key, gen) } }
            }
        }
    }

    /// The buttons go at once, so a second click can never queue a second key;
    /// the guard re-reads and sends at most the one digit; a key in flight sends nothing.
    func answer(_ s: AgentSession, _ p: AgentPrompt, _ o: AgentPromptOption) {
        // #1135: dch lists its Claude as not in front (suspended, in the background): the digit would go to a shell.
        if notInFront(s.key) { return refuseBusy(s.key, AgentIsland.notInFrontText) }
        guard let gen = beginHuman(s, p) else {
            // #927 (QA #755 INFO-4): a check or another action holds the session: nothing is sent, the row says so.
            if inFlight.contains(s.key) { refuseBusy(s.key, Self.answerBusyText) }
            return
        }
        let key = s.key, io = io, at = clickAt(key)
        queue.async { [weak self] in
            let r = AgentPrompt.answer(key, digit: o.digit, expected: p, io: io)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inFlight.remove(key)
                    if r == .dropped {   // #1171
                        self.setRow(key, AgentWindowText.notDelivered)
                        if let at { self.recheckStaleClick(key, p, at) }   // #1436: the card comes back as after .changed
                        return
                    }
                    // sent: the next poll shows the new state; #1436: an earlier drop's line is stale now
                    if r == .sent { self.dropNotDelivered(key) }
                    guard r == .changed else { return }
                    self.setCard(.changed, key, gen)
                    if let at { self.recheckStaleClick(key, p, at) }
                }
            }
        }
    }

    /// The `at` of the hold beginHuman just left (nil: Always allow holds nothing here).
    private func clickAt(_ key: AgentSessionKey) -> Date? {
        if case .human(_, _, let at) = autoAllow[key] { return at }
        return nil
    }

    /// QA #622 INFO-2: a click on a stale card sent nothing (the screen no longer showed its
    /// prompt): the prompt printed before the click (C) went unread, as the click took the row's
    /// activity then as seen. Untouched since the click: read once more (after the poll floor);
    /// C gets its own full check, while the clicked prompt (a re-wrap too) or none stays the human's.
    private func recheckStaleClick(_ key: AgentSessionKey, _ p: AgentPrompt, _ at: Date) {
        guard case .human(let left, _, let t) = autoAllow[key], left == p, t == at else { return }
        autoAllow[key] = .human(left: p, seen: -1, at: at)   // -1: no row's activity, so it reads
        recheckHuman()
    }

    /// #798: the Agents window acting on a session (an answer, a key sequence, a message, an
    /// interrupt) is the human's click, on the island click's own path: one action per session
    /// at a time (none while an island click or an Always allow check holds it), the card goes,
    /// and a prompt it answers is left to the human (#791/#794). `run` gets the dch IO off main
    /// (never on the poll queue: a sequence may take seconds); `done` gets its result on main.
    /// False: something else holds the session (or the island is off), nothing ran.
    @discardableResult
    func humanAction<R: Sendable>(_ s: AgentSession, prompt: AgentPrompt?,
                                  run: @escaping @Sendable (AgentPromptIO) -> R,
                                  done: @escaping @MainActor @Sendable (R) -> Void) -> Bool {
        guard beginHuman(s, prompt) != nil else { return false }
        let key = s.key, io = io, at = clickAt(key)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = run(io)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.inFlight.remove(key)
                    // #990 (QA #644 INFO-1): the window's stale answer (its one caller) rechecks as answer() does.
                    if let prompt, let at, (r as? AgentWindowOutcome) == .failed(AgentWindowText.changed) {
                        self?.recheckStaleClick(key, prompt, at)
                    }
                    done(r)
                }
            }
        }
        return true
    }

    /// #798: an island click, a window action or an Always allow check holds the session, or
    /// Always allow is still deciding its prompt (checking, answered, left to dch): the window
    /// shows no buttons, as the island shows no card.
    func heldByAutoAllow(_ key: AgentSessionKey) -> Bool {
        if inFlight.contains(key) { return true }
        guard let a = autoAllow[key] else { return false }
        if case .human = a { return false }
        return true
    }

    // MARK: - First message (#847 D2)

    /// #847 D2.1: attempts `firstStep` apart until `firstWait` after the call; `firstPause` and `firstClock` are
    /// test seams (no real wait).
    nonisolated static let firstWait: TimeInterval = 90
    nonisolated static let firstStep: TimeInterval = 2
    var firstPause: @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    var firstClock: @Sendable () -> Date = { Date() }
    /// #847 D2.3: a first message that was not sent, for the window to seed as that session's draft. Never persisted.
    private(set) var unsentFirst: [AgentSessionKey: String] = [:]
    /// #3384: the socket each was typed for: a session made anew under the name has another one (DchFollows.key).
    private var unsentSocket: [AgentSessionKey: DchFollows.Key] = [:]
    var sessionSocket: (AgentSessionKey) -> DchFollows.Key = { DchFollows.key(device: "", dir: $0.dir, name: $0.name) }

    func dropUnsentFirst(_ key: AgentSessionKey) { (unsentFirst[key], unsentSocket[key]) = (nil, nil) }

    /// #3384: drops the message when another session has its name now; true: dropped. No socket to compare, then or now: kept.
    func dropOldUnsentFirst(_ key: AgentSessionKey) -> Bool {
        guard unsentFirst[key] != nil, let was = unsentSocket[key], was.path.isEmpty else { return false }
        let now = sessionSocket(key)
        guard now.path.isEmpty, now != was else { return false }
        dropUnsentFirst(key)
        return true
    }

    /// #847 D2.1: types a new session's first message with `--say` (the window composer's verb, reply mapping and
    /// prompt check), off main, then runs `then` on main either way. Not through beginHuman (D2.2): no live row
    /// is needed and no card is cleared. #1384 (R1369-s1): the key is held in inFlight only around each round's read
    /// and say (claimed and released on main), never across a wait, so Stop, Restart and the answer buttons work
    /// between rounds; a round whose key is held elsewhere or has a runner job just waits. A blank text: no call.
    /// #1877: `then` gets firstRun's outcome: nil when sent (or a blank text, nothing to send), else the reason shown.
    /// #1992: `codex`, the session runs Codex's TUI (AgentIsland.isInteractiveCodex): firstRun skips Claude's screen check.
    func sayFirst(_ key: AgentSessionKey, _ text: String, codex: Bool = false,
                  then: (@MainActor (_ notSent: String?) -> Void)? = nil) {
        guard let message = AgentWindowDriver.message(text) else { then?(nil); return }
        store?.actions[key] = AgentIsland.firstSendingText
        let io = io, pause = firstPause, clock = firstClock, socket = sessionSocket(key)
        // Called by firstRun's queue; main.sync is safe, main never waits on that queue (the Task awaits a continuation).
        let claim: @Sendable () -> Bool = { [weak self] in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    guard let self else { return true }
                    guard !self.inFlight.contains(key), !self.runner.isBusy(key) else { return false }
                    self.inFlight.insert(key)
                    return true
                }
            }
        }
        let release: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.sync { MainActor.assumeIsolated { _ = self?.inFlight.remove(key) } }
        }
        Task { @MainActor [weak self] in
            let why = await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    c.resume(returning: Self.firstRun(key, message, codex: codex, io: io, pause: pause, clock: clock,
                                                           claim: claim, release: release))
                }
            }
            if let self {
                if let why {
                    (unsentFirst[key], unsentSocket[key]) = (text, socket)
                    store?.actions[key] = AgentWindowText.firstNotSent(why)
                } else if store?.actions[key] == AgentIsland.firstSendingText {
                    store?.actions[key] = nil
                }
            }
            then?(why)
        }
    }

    /// One first message's attempts; nil when sent, else the window's reason. A round that typed nothing (a
    /// prompt or empty screen on the read, or dch skipped not_claude / no_screen / prompt) waits for the next one;
    /// anything else ends it: a skipped draft (never type over one) and every failed or missing reply, with NO
    /// retry (the text may sit in the composer or have gone out). dch-lite (an empty read, no mirror) fails at once.
    /// #1992: `codex`: refusal() reads Claude's screen (its "❯" composer and caret rows), so a Codex read is checked only
    /// for being empty (waits); dch's --say is the authority there (skipped prompt or draft below Codex's composer).
    nonisolated static func firstRun(_ key: AgentSessionKey, _ text: String, codex: Bool = false, io: AgentPromptIO,
                                     pause: (TimeInterval) -> Void, clock: () -> Date,
                                     claim: () -> Bool, release: () -> Void) -> String? {
        let start = clock()
        var last = AgentWindowText.unconfirmed
        while true {
            // #1384: `claim` (main) takes the key for this round only; false (held elsewhere, or a runner job) = a waiting round.
            if claim() {
                var end: String??   // nil: this round waits
                let shown = io.read(key)
                if shown.isEmpty, io.noMirror(key) {
                    end = .some(AgentWindowText.noScreen)
                } else if let why = codex ? (shown.isEmpty ? AgentWindowText.unconfirmed : nil) : AgentWindowDriver.refusal(shown) {
                    last = why
                } else {
                    let reply = AgentWindowDriver.sayReply(io.say(key, text))
                    if let why = AgentWindowDriver.sayFailure(reply, shell: AgentWindowDriver.isShell(text)) {
                        if reply?.result == "skipped", ["not_claude", "no_screen", "prompt"].contains(reply?.reason) { last = why } else { end = .some(why) }
                    } else {
                        end = .some(nil)
                    }
                }
                release()
                if let end { return end }
            }
            if clock().timeIntervalSince(start) >= firstWait { return last }
            pause(firstStep)
        }
    }

    /// The click's bookkeeping, on main; nil when the session is already in flight.
    /// #1321 (QA r1244 INFO-1): nil too for an action with no prompt (the window's message or Esc) while a job
    /// runs on the session (a Restart or Stop, the phone's too): dch types its pause, /exit and resume into
    /// that composer. An answer to a prompt still goes: the pause waits on it, and dch never types over one.
    private func beginHuman(_ s: AgentSession, _ p: AgentPrompt?) -> Int? {
        guard let store, p != nil || !runner.isBusy(s.key), inFlight.insert(s.key).inserted else { return nil }
        store.cards[s.key] = nil
        // QA #620 INFO-1: the prompt a human clicks is the human's: a re-read still seeing it (or one
        // in flight) never checks it, and the next prompt is a fresh check.
        // QA #620 INFO-2: from any state: a pending verify (.answered) or stand-down (.dch) timer
        // finds its state gone and does nothing, so it never types "1" after the human's answer;
        // the dropped hold goes out as Needs input now (what that timer did on finding the click).
        if let was = autoAllow[s.key] {
            autoAllow[s.key] = .human(left: p, seen: activity(s.key), at: now())
            if case .human = was {} else { publish() }
        }
        let gen = bump(s.key)
        layout()
        return gen
    }

    private func setCard(_ card: AgentCard, _ key: AgentSessionKey, _ gen: Int) {
        guard cardGen[key] == gen, let store, store.expanded else { return }
        store.cards[key] = card
        layout()
    }

    private func bump(_ key: AgentSessionKey) -> Int {
        cardGen[key, default: 0] += 1
        return cardGen[key]!
    }

    // MARK: - Always allow (#751)

    /// #751 seams: the setting, the loop guard's clock, and the re-read timer.
    /// #754: Sendable, so the queue reads it again right before the send.
    var autoAllowOn: @Sendable () -> Bool = { EngineSettings.current.agentIslandAutoAllow }
    var now: @MainActor () -> Date = { Date() }
    var after: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void = { delay, fire in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { fire() } }
    }
    /// #927: a card click refused while the session is held, worded like AgentIsland.messageBusyText.
    static let answerBusyText = "Answer not sent: another job is running"
    /// #1135: the newest list says the session's Claude is not the foreground job (false; nil keeps today's rule).
    func notInFront(_ key: AgentSessionKey) -> Bool {
        store?.sessions.first { $0.key == key }?.claudeForeground == false
    }
    /// The same prompt back this soon after its answer is the human's (the loop guard).
    static let loopWindow: TimeInterval = 30
    /// #1315 (QA #581 INFO-4): the loop guard keeps every prompt answered in the last `loopWindow`, at most this
    /// many per session, so A/B/A/B stops at the second A. Checks start at most once per poll floor (2 s), so 30 s
    /// holds about 15 answers: the cap only bounds memory, the window is the rule.
    static let loopMemory = 16
    /// An answered session still listed blocked has its screen read again this soon.
    static let verifyDelay: TimeInterval = 2
    /// #792: how long a prompt left to dch's own auto-allow waits for its answer before the
    /// normal Needs input goes out (a DCH_NO_DETECT master, a hook or ask prompt dch refuses, a
    /// non-permission prompt). dch answers at most 2 s (its AA_MAX_MS, = verifyDelay) into the
    /// prompt's output, which began before this check saw it blocked; the answer's output is
    /// then re-listed at most AgentPollGate.floor after the last list, on a 1 s tick.
    static let standDownWait: TimeInterval = verifyDelay + AgentPollGate.floor + 1
    private static let log = EngineHost.current.log.logger(category: "agentisland")

    /// #792: a `--build` that timed out is asked again only this long after (QA #614 INFO-3: each
    /// ask holds the poll queue up to DchCommand.islandTimeout); meanwhile Prosper answers.
    static let dchBuildRetry: TimeInterval = 300

    /// `dch`: left to dch's auto-allow (#792), with the row's `auto_allowed` when it was.
    /// `human` (#791): the prompt it was left with (nil: none read), the row's activity at that read
    /// and when the read began; a different prompt on a later read gets a check of its own.
    private enum AutoAllowState: Equatable {
        case checking, answered, dch(DchAutoAllowed?)
        case human(left: AgentPrompt?, seen: TimeInterval, at: Date)
    }
    /// One blocked stretch of a session; dropped once the row is not blocked.
    private var autoAllow: [AgentSessionKey: AutoAllowState] = [:]
    /// The prompts answered per session, oldest first, and when: the loop guard (`loopWindow`, `loopMemory`).
    private var allowed: [AgentSessionKey: [(prompt: AgentPrompt, at: Date)]] = [:]
    /// QA #581 INFO-3: the live re-read timer per session; an older one is a no-op.
    private var rereadGen: [AgentSessionKey: Int] = [:]
    /// #927: the last gen handed out, controller-wide, so a pruned key's next gen never matches an old timer.
    private var rereadSeq = 0
    /// #755: the keys whose inFlight is an Always allow check, not an island click;
    /// true once an off-toggle orphaned it and an on-toggle took it back.
    private var checks: [AgentSessionKey: Bool] = [:]
    /// #792: each session's dch `auto_allowed` at the last check, so a new one shows once.
    private var dchSeen: [AgentSessionKey: DchAutoAllowed?] = [:]
    /// #792 seam: one call of the installed dch (`--build`, `--config`); nil = timed out. Only
    /// reached through controlDch, which finds no binary under XCTest.
    var runDch: @Sendable (_ path: String, _ args: [String], _ env: [String: String]) -> Data? = {
        DchCommand.runIsland(args: $1, env: $2, path: $0)
    }
    /// #2378 seams: the dch Prosper ships (Contents/Resources/dch, trusted and probed; nil under XCTest, so no test
    /// runs a real dch), and one master restart with it, bounded as the island's Restart (it waits on dch's own work).
    var bundledDch: @Sendable () -> DchCommand.Binary? = {
        guard NSClassFromString("XCTestCase") == nil, let p = EngineHost.current.tools.dch?.path,   // #2639: the host's dch
              !DchCommand.trusted([p], home: NSHomeDirectory()).isEmpty, let v = DchCommand.probedVersion(p) else { return nil }
        return DchCommand.Binary(path: p, version: v)
    }
    /// #2494: the dch shim New session creates through (nil: dch's --spawn under the control gate).
    var spawnShim: @MainActor () -> DchShimBackend? = { SessionBackends.shim }
    /// #2494 (Q1): whether the session backend is the bundled dch; a dch shim never gets the master move.
    var backendIsDefault: @MainActor () -> Bool = { SessionBackends.current.isDefault }
    /// #2641 seam: whether this process is the session owner for one kind of owner-only work (the master move, the dch
    /// config write, Always allow). EngineOwnerGate: true before the lock started (so under XCTest); a follower logs each
    /// kind once. Read on main and, right before an automatic send, on `queue`.
    var engineOwner: @Sendable (EngineOwnerWork) -> Bool = { EngineOwnerGate.shared.allows($0) }
    var runFollow: @Sendable (_ path: String, _ args: [String], _ env: [String: String]) -> Data? = {
        DchCommand.runIsland(args: $1, env: $2, path: $0, timeout: DchActionRunner.restartBound)
    }
    /// #2378: the follow target once probed (followTarget; outer nil: not yet), each session tried at a version, the first list seen.
    private var followBin: DchCommand.Binary??
    private var followTried: [AgentSessionKey: [Int]] = [:]
    private let followQueue = DispatchQueue(label: "dch.follow", qos: .utility)

    /// #2378: every local master older than the dch Prosper ships moves onto it (masters only; agents keep running).
    /// Probes the bundled and control binaries once (off main) for followTarget, then runs followJobs' restarts with it off the poll queue and logs dch's
    /// master lines (a master that could not move says why there). A row tried at this version is not tried again.
    /// #2641: the session owner only (internal for the gate's row).
    func followBundledDch(_ sessions: [AgentSession]) {
        guard !sessions.isEmpty, backendIsDefault(), engineOwner(.masterMove) else { return }
        guard let bin = followBin else {
            followBin = .some(nil)   // probing; a list meanwhile waits for the answer
            let probe = bundledDch, control = controlDch
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let b = AgentIsland.followTarget(control: control(), bundled: probe())
                DispatchQueue.main.async { MainActor.assumeIsolated {
                    guard let self else { return }
                    self.followBin = .some(b)
                    if b == nil { Self.log.notice("dch follow: no bundled dch") }
                    self.followBundledDch(self.store?.sessions ?? [])
                } }
            }
            return
        }
        guard let bin else { return }
        let env = controlEnv, run = runFollow, v = DchCommand.versionString(bin.version), log = Self.log
        for job in AgentIsland.followJobs(sessions, bundled: bin.version, tried: followTried) {
            for n in job.names { followTried[AgentSessionKey(dir: job.dir, name: n)] = bin.version }
            log.notice("dch follow: \(job.args.joined(separator: " "), privacy: .public) from dch \(job.from, privacy: .public) onto dch \(v, privacy: .public)")
            followQueue.async {   // #2379: one at a time, in job order (each restart re-snapshots every live follow of that session)
                let out = run(bin.path, job.args, DchHere.env(env(job.dir), dir: job.dir, args: job.args)).map { String(decoding: $0, as: UTF8.self) }   // #3304
                guard let out else { return log.notice("dch follow: \(job.args.joined(separator: " "), privacy: .public) timed out") }
                for o in out.split(separator: "\n").compactMap({ AgentIsland.jsonLine(String($0)) }) where o.isMaster {
                    log.notice("dch follow: \(o.name, privacy: .public) \(o.result ?? "", privacy: .public) \(o.detail ?? "", privacy: .public)")
                }
            }
        }
    }

    /// #792: `--build` per installed binary and version ("<path>@1.29.2": "full"), nil = timed out at `at`.
    private let dchBuilds = OSAllocatedUnfairLock<[String: (build: String?, at: Date)]>(initialState: [:])

    /// `--build` of a binary through the `dchBuilds` cache; the returned closure runs on `queue` (it forks).
    nonisolated private static func buildProbe(_ builds: OSAllocatedUnfairLock<[String: (build: String?, at: Date)]>,
                                               run: @escaping @Sendable (String, [String], [String: String]) -> Data?,
                                               env: [String: String], t: Date,
                                               retry: TimeInterval) -> @Sendable (DchCommand.Binary) -> String? {
        { bin in
            let k = "\(bin.path)@\(DchCommand.versionString(bin.version))"
            // QA #614 INFO-3: a timeout is kept `retry` s, so a hung dch stalls the poll once per window.
            if let hit = builds.withLock({ $0[k] }), hit.build != nil || t.timeIntervalSince(hit.at) < retry {
                return hit.build
            }
            let b = run(bin.path, ["--build"], env).map {
                String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            builds.withLock { $0[k] = (b, t) }
            return b
        }
    }

    /// #781 rider seam: whether a list of the session's dir read now still names one Claude Code in its row. (#1135: and in front).
    /// Called on `queue` right before an automatic send (a fork, bounded by DchCommand.islandTimeout; a timeout
    /// lists nothing, so nothing is typed). Under XCTest true, so no row runs a real dch; rows swap it.
    var claudeNow: @Sendable (AgentSessionKey) -> Bool = { key in
        NSClassFromString("XCTestCase") != nil || AgentIsland.listed(dirs: [key.dir]).contains {
            $0.key == key && $0.claudeReading
        }
    }

    /// #781 seam: the dch config file Prosper writes, by dch's own path rule over Prosper's environment (the one
    /// `dch --config` gets in DchAutoAllowGate). Called on main. nil under XCTest: no row reaches a real config.
    var dchConfigPath: @Sendable () -> String? = {
        NSClassFromString("XCTestCase") == nil ? DchConfigWriter.defaultPath(env: ProcessInfo.processInfo.environment) : nil
    }

    /// #781: Always allow and the sidekick pattern into dch's config, at start and on every toggle, pattern or
    /// tabs change. auto_allow is true only with the toggle on and the installed dch at 1.30.0+ with the full
    /// build; then DchAutoAllowGate reads it back and the island stands down. Below the gate, or lite, false
    /// is written, so the island stays the only engine; toggle off writes false without asking dch. Toggle on with
    /// no dch found or a --build that timed out, or no path: nothing is written. The values are read here on main; the probes and the write run on `queue`, serial,
    /// so the writes land in call order.
    /// #1172: true also waits while a master in Prosper's socket dirs runs dch 1.29.x, reports a version that is not
    /// plain X.Y.Z, or a dir's `--ls-json` times out or does not parse (DchConfigWriter.holdsTrue): false is written
    /// meanwhile, and checkAutoAllow syncs again when the newest list's masters move in or out of that set.
    func syncDchConfig() {
        // #2641: the session owner only, the file and a shim's config-set alike (two writers overwrite each other's lines).
        let asked = renameAsks   // #3311: every edit they wait for is in the list read below
        renameAsks = []
        dchConfigWaits = false   // #3379
        let tell: @Sendable ([String: Int]) -> Void = { moved in for a in asked { a.moved(moved[a.id] ?? 0) } }
        guard engineOwner(.dchConfig) else { return tell([:]) }
        // #2495: with a dch shim its `config-set` carries the same values, only the keys its `config_keys` lists (F3; no dch
        // config file is read or written, the file's group lines are never adopted); the rest is not sent (Settings says so).
        let shimSeam = actionShim
        if shimSeam() != nil {   // on main: never probes (SessionBackends.backend(at:)); the queue reads it again with its handshake
            let toggle = autoAllowOn(), groups = dchGroups
            let pattern = DchConfigWriter.sidekickValue(groups.first { !$0.isManual }?.pattern ?? "")
            let lines = DchConfigWriter.groupValues(groups), colors = DchConfigWriter.colorValues(groups, colors: Preferences.sessionGroupColors())
            queue.async {
                defer { tell([:]) }   // #3311: a shim has no rename: nothing moves
                guard let shim = shimSeam() else { return }
                DchConfigWriter.shimSet(shim, autoAllow: toggle, pattern: pattern, groups: lines, colors: colors)
            }
            return
        }
        guard let path = dchConfigPath() else { return tell([:]) }
        let toggle = autoAllowOn(), groups = dchGroups, pattern = DchConfigWriter.sidekickValue(groups.first { !$0.isManual }?.pattern ?? "")   // #2062: an older dch's one pattern
        let lines = DchConfigWriter.groupValues(groups)
        let colors = DchConfigWriter.colorValues(groups, colors: Preferences.sessionGroupColors())   // #2061
        let probe = controlDch, run = runDch, builds = dchBuilds, t = now(), retry = Self.dchBuildRetry, dirs = seedDirs
        // #1788: adopt only on the first check; after it the file's lines are Prosper's last write, not the user's.
        let adopt = !EngineSettings.current.agentIslandSessionGroupsStored && !EngineSettings.current.agentIslandDchGroupsAdoptChecked
        let replaced = groupsReplaced, owner = engineOwner, logRenames = groupRenamesFailed
        queue.async { [weak self] in
            // #3311: told on every way out, once the config is written: 0 for a rename dch did not do.
            var moved: [String: Int] = [:]
            defer { tell(moved) }
            // #3312: the groups renamed since the config was last written (read here: an earlier sync on this queue has
            // stored its names). An adopting sync has no stored list, so it renames none.
            // #3384: with the step an earlier sync began, when nobody knows how it ended.
            let before = EngineSettings.current.agentIslandDchGroupPlaces
            var places = before
            let renames = adopt ? [] : DchGroupRename.plan(before, groups)
            var answers: [DchGroupRename.Answer] = []   // #3360: read by `wrote`
            // #1766: the lines this dch gets, after one read of the file's own group lines (only for a dch that reads
            // them). While the list is unstored, the file's valid lines are adopted on main and kept here (the next
            // sync writes them from the stored list); none valid: the migrated Sidekicks group as before. A stored
            // list replacing different lines logs one line.
            let owned: (DchCommand.Binary?) -> [String]? = { bin in
                guard let g = DchConfigWriter.groupLines(lines, dch: bin) else { return nil }
                // #3312: dch renames its own lines and the by-hand files before the write below, which would leave it no
                // line of the old name. A dch before the verb: the write alone. The owner gone since: nothing here, the new
                // owner's sync has the same names to compare. A failure changes nothing: the rest runs, the write follows.
                if !renames.isEmpty, let bin, DchCommand.isAtLeast(bin.version, DchGroupRename.minimum) {
                    guard owner(.dchConfig) else { return nil }
                    let socketDirs = dirs()
                    let own = before.isOpen   // #3360: a swap that failed half way in an earlier sync
                    // #3384: stored before each step, with what the one before came to: a Prosper that ends in between goes on there.
                    answers = DchGroupRename.runAll(renames, own: own) {
                        places.begin($0)
                        Self.storeGroupPlaces(places)
                        let a = DchGroupRename.run($0, dch: bin.path, config: path, dirs: socketDirs, own: own, call: run)
                        places.end($0, a)
                        return a
                    }
                    if let line = DchGroupRename.failureLine(answers) { logRenames(line) }
                    for a in asked { moved[a.id] = DchGroupRename.moved(renames, answers, of: before.names[a.id]) }
                }
                let had = DchConfigWriter.fileGroupValues(path: path)
                if adopt {
                    // #1780: exactly Prosper's own lines (the migrated Sidekicks line): adopt and log nothing.
                    // #2061 r2 (QA n12): the file's group_color lines come in as the adopted groups' picks.
                    let found = had == g ? [] : DchConfigWriter.adoptable(had, colors: DchConfigWriter.fileGroupValues(path: path, key: "group_color"))
                    // #1779: lines dropped as refused (or all of them, for Sidekicks) log once, like a replaced list.
                    if had != g, found.count < had.count { replaced(had, found.isEmpty ? g : DchConfigWriter.groupValues(found)) }
                    // #1788: the hop flags this one check whatever it found (none found included).
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.adoptDchGroups(found) } }
                    guard found.isEmpty else { return nil }
                } else if !had.isEmpty, had != g {
                    replaced(had, g)
                }
                return g
            }
            // #3312: the names the config has now, stored once its group lines are written (whatever the renames came to).
            // #3360: but for a swap left half way: the names its sessions really have.
            let wrote: ([String]?) -> Void = { g in
                guard g != nil else { return }
                let names = DchGroupRename.names(groups)
                Self.storeGroupPlaces(DchGroupRename.remember(before, places, groups, renames, answers))
                guard !renames.isEmpty else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.groupsRenamed(names) } }
            }
            // #781 r2: false needs neither version nor build, so turning the toggle off always reaches the file.
            // #1757: group lines only for a dch that reads them; with none found the file keeps its own.
            // #1765: the off value lands first, before the probe (which may fork dch --version); the group lines
            // follow in a second write once the probe says dch reads them (.unchanged when equal).
            guard toggle else {
                DchConfigWriter.write(path: path, autoAllow: false, pattern: pattern, groups: nil)
                if let g = owned(probe()) {
                    DchConfigWriter.write(path: path, autoAllow: false, pattern: pattern, groups: g, colors: colors)
                    wrote(g)
                }
                return
            }
            guard let bin = probe() else { return }
            let build = Self.buildProbe(builds, run: run, env: AgentIsland.listEnv(dir: DchCommand.defaultSocketDir),
                                        t: t, retry: retry)
            guard var allow = DchConfigWriter.autoAllow(toggle: toggle, dch: bin, build: build) else { return }
            // #1172: a 1.29.x master would act on true and answer hook and ask prompts; each dir listed now, on this queue.
            if allow, DchConfigWriter.holdsTrue(DchConfigWriter.masters(dirs().map {
                run(bin.path, ["--ls-json"], AgentIsland.listEnv(dir: $0))
            })) { allow = false }
            let g = owned(bin)
            DchConfigWriter.write(path: path, autoAllow: allow, pattern: pattern, groups: g, colors: colors)
            wrote(g)
        }
    }

    /// #3384: the one place that stores them; on `queue`.
    nonisolated private static func storeGroupPlaces(_ p: DchGroupRename.Places) { Preferences.agentIslandDchGroupPlaces = p }

    /// #3384: a session is about to be put into a group by hand, or to start in one. A swap of names that is half way would take it
    /// along later, so it is ended first: tried once more now, and what still fails is forgotten, for from here on what the person
    /// chose counts. nil: none is half way. The returned one waits for that, on any thread but main.
    func endOpenGroupSwap() -> (@Sendable () -> Void)? {
        guard EngineSettings.current.agentIslandDchGroupPlaces.isOpen, engineOwner(.dchConfig) else { return nil }
        dchConfigGen += 1   // the settle stands down: this one writes the same list
        syncDchConfig()
        let q = queue, names = DchGroupRename.names(dchGroups)
        return { q.sync { if EngineSettings.current.agentIslandDchGroupPlaces.isOpen { Self.storeGroupPlaces(.init(names: names)) } } }
    }

    /// #1766 seam: the one log line of a stored list replacing different group lines (had, written); called on `queue`.
    var groupsReplaced: @Sendable ([String], [String]) -> Void = { DchConfigWriter.logReplaced($0, $1) }

    /// #3312 seam: the one log line of a sync whose group renames did not all work; called on `queue`.
    var groupRenamesFailed: @Sendable (String) -> Void = { DchConfigWriter.logRenames($0) }

    /// #1766: the dch file's groups become the stored list as a Settings save would store it (the stamps move as an
    /// edit, so the phone adopts the Mac's), unless a list was stored meanwhile; then the regroup and the next write.
    /// #1788: the first hop sets the checked flag whatever it carries (empty: nothing adopted); a later hop, queued by
    /// a sync captured before that flag landed, adopts nothing.
    func adoptDchGroups(_ list: [SessionGroup]) {
        guard !EngineSettings.current.agentIslandDchGroupsAdoptChecked else { return }
        Preferences.agentIslandDchGroupsAdoptChecked = true
        guard !list.isEmpty, !EngineSettings.current.agentIslandSessionGroupsStored else { return }
        Preferences.editSessionGroups(list, now: now())
        rowDetailsChanged()
    }

    /// #1172: a Settings or phone change of the pattern, the tabs or the sort writes dch's config once, `dchConfigSettle`
    /// after the last of a burst (a typed pattern), not once per keystroke. The timer is the `after` seam (main).
    /// shortcut: a quit inside the window loses that write until the next start's reload() writes it.
    private var dchConfigGen = 0
    /// #3311: who waits for the next sync's renames. Asked on main just before the save of the new name, so the sync that takes
    /// them has read that name; several renames of one group before it are one, and each asker gets its count.
    private var renameAsks: [(id: String, moved: @Sendable (Int) -> Void)] = []
    func whenGroupRenamed(_ id: String, _ moved: @escaping @Sendable (Int) -> Void) { renameAsks.append((id, moved)) }
    static let dchConfigSettle: TimeInterval = 1
    func syncDchConfigSoon() {
        guard dchConfigPath() != nil else {   // no sync comes: nobody waits for one
            let asked = renameAsks
            renameAsks = []
            return asked.forEach { $0.moved(0) }
        }
        dchConfigGen += 1
        dchConfigWaits = true
        let gen = dchConfigGen
        after(Self.dchConfigSettle) { [weak self] in
            guard let self, self.dchConfigGen == gen else { return }
            self.syncDchConfig()
        }
    }

    /// #3379: a change is stored that no sync has read yet.
    private var dchConfigWaits = false
    /// #3379: `done` once dch's config was written with the groups stored by now, or could not be: a write that waits for its
    /// settle time is made at once, and `queue` is serial, so what it still writes comes first.
    func whenDchConfigWritten(_ done: @escaping @Sendable () -> Void) {
        if dchConfigWaits {
            dchConfigGen += 1   // the settle stands down: this one writes the same list
            syncDchConfig()
        }
        queue.async(execute: done)
    }

    /// #3279: dch or the dch shim answered after a kept failure: the values that failure skipped go to its config and the
    /// history is read again (setHistory moves the row menus' shim and control binary), once each. One run at a time: an
    /// answer that comes while a run's work is still on `queue` makes one more run after it, however many came. With the
    /// island off (store nil) nothing runs; its next reload() does both.
    private var lateRun = false, lateAgain = false
    private func answeredLate() {
        guard store != nil else { return }
        guard !lateRun else {
            lateAgain = true
            return
        }
        lateRun = true
        dchConfigGen += 1   // a settle still waiting (syncDchConfigSoon) would send the same values a second time
        syncDchConfig()
        refreshHistory()
        // `queue` is serial and both put their work on it above, so this comes after them, and after setHistory's hop.
        queue.async { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                let again = self.lateAgain
                (self.lateRun, self.lateAgain) = (false, false)
                if again { self.answeredLate() }
            } }
        }
    }
    /// #1172: whether the newest list held true back (DchConfigWriter.holdsTrue over its versions); nil before a list.
    private var listHold: Bool?
    /// #791: the rows left to the human whose screen is being read again.
    private var rereading: Set<AgentSessionKey> = []
    /// #935: the rows dch names one live Claude Code in (`claude_session_id`, the Agents window's
    /// transcript mapping), from the newest list; the queue reads it again right before a send.
    private let claudeKeys = OSAllocatedUnfairLock<Set<AgentSessionKey>>(initialState: [])

    /// #1185 (b1) seam: the poll's scan of the seed socket dirs it does not list (a Mac-only or Remote-only view);
    /// rows put in one with a counting readdir.
    var seedScan = AgentSeedScan()

    /// #1185: one poll tick's seed scan, run on `queue` with the dirs that tick listed. Only a moved .sock set of the
    /// unlisted seed dirs checks again (on main), and that sync forks; an idle tick forks nothing.
    func seedTick() -> @Sendable ([String]) -> Void {
        let scan = seedScan, seeds = seedDirs
        return { [weak self] listed in
            guard scan.moved(seeds().filter { !listed.contains($0) }) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.checkAutoAllow(seedMoved: true) } }
        }
    }

    /// Every list change, before it is published: a session that just went blocked
    /// gets one check, any tab, expanded or not. Off: nothing is read or held.
    /// #1185: `seedMoved`, the poll tick's seed scan saw a session come or go in a seed dir the poll does not list.
    func checkAutoAllow(seedMoved: Bool = false) {
        guard let store else { return }
        for s in store.sessions where s.state != .blocked { dropNotDelivered(s.key) }   // #1436: answered in the terminal
        // #935: no id (another program, two Claudes, an older dch, no list yet) is not Claude Code.
        // #1133: nor is a row kept from an earlier list while both list forms fail (not fresh).
        // #1135: nor is one dch lists as not in front (claude_foreground false: a shell reads the keys).
        let claude = Set(store.sessions.filter(\.claudeReading).map(\.key))
        // QA #849 INFO-5: before the setting's guard, so a check an off-toggle orphaned reads a fresh set at its
        // send when the setting is back on before autoAllowChanged runs here.
        claudeKeys.withLock { $0 = claude }
        // #1172: a 1.29.x (or unreadable) master came or went: dch's config again (the sync reads the dirs itself).
        let hold = DchConfigWriter.holdsTrue(store.sessions.map(\.version))
        if seedMoved || listHold.map({ $0 != hold }) == true { syncDchConfig() }
        listHold = hold
        guard autoAllowOn() else { autoAllow = [:]; dchSeen = [:]; return }   // nothing held: published as is
        showDchAnswers(store.sessions)
        // #2802: a startup question (`prompt`) is never checked or held: it is the person's, its Needs input goes out
        // with this list, and an earlier answer's note on the row is stale.
        for s in store.sessions where s.prompt != nil { dropAllowedNote(s.key) }
        let blocked = Set(store.sessions.filter { $0.state == .blocked && $0.prompt == nil }.map(\.key))
        autoAllow = autoAllow.filter { blocked.contains($0.key) }
        // #927 (QA #755 INFO-5): a timer with no hold is a no-op (gens are never reused); the loop guard keeps
        // a listed row's entry and any still inside its window.
        rereadGen = rereadGen.filter { autoAllow[$0.key] != nil }
        let listed = Set(store.sessions.map(\.key)), t = now()
        allowed = allowed.filter { listed.contains($0.key) || $0.value.last.map { t.timeIntervalSince($0.at) < Self.loopWindow } == true }
        for key in blocked where autoAllow[key] == nil { startAutoAllow(key, answered: false) }   // #935: it asks claudeKeys
        recheckHuman()
    }

    /// #791: a row left to the human that printed since its last read (its activity moved: a
    /// queued prompt replacing the one left, or a countdown tick) has its screen read once more,
    /// at most once per poll floor (a timer covers a print inside it), never while a read, a check
    /// or a click is in flight. A row that does not print costs no fork.
    func recheckHuman() {
        guard autoAllowOn() else { return }
        for s in deferred ?? store?.sessions ?? [] where s.state == .blocked {
            guard case .human(_, let seen, let at) = autoAllow[s.key], s.activity != seen,
                  !inFlight.contains(s.key), !rereading.contains(s.key) else { continue }
            let wait = AgentPollGate.floor - now().timeIntervalSince(at)
            if wait > 0 { after(wait) { [weak self] in self?.recheckHuman() }; continue }
            let key = s.key, io = io, was = autoAllow[key], act = s.activity, t = now()
            rereading.insert(key)
            queue.async { [weak self] in
                let screen = io.read(key)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.reread(key, was, screen, act, t) } }
            }
        }
    }

    /// The re-read, on main. The prompt left to the human stays the human's (its countdown ticking,
    /// or the same prompt re-wrapped at another width: sameIdentity, QA #620 F1), as does no prompt,
    /// and any prompt while none was read before
    /// (left by a stand-down or a click): fail safe, nothing more is forked. A different prompt gets
    /// the full check on this screen (gate, #790 refusals, loop guard, the #475 re-read).
    private func reread(_ key: AgentSessionKey, _ was: AutoAllowState?, _ screen: String, _ act: TimeInterval, _ t: Date) {
        rereading.remove(key)
        guard autoAllow[key] == was, case .human(let left, _, _) = was, !inFlight.contains(key) else { return }
        let p = AgentPrompt.parse(screen)
        guard let p, let left, !p.sameIdentity(left) else {
            autoAllow[key] = .human(left: left ?? p, seen: act, at: t)
            return recheckHuman()   // printed again meanwhile
        }
        startAutoAllow(key, answered: false, screen: (screen, act))
    }

    /// #792: a row whose dch `auto_allowed` moved since the last check: dch answered its
    /// prompt, so it reads "Allowed automatically". A row first seen shows nothing.
    private func showDchAnswers(_ sessions: [AgentSession]) {
        for s in sessions {
            guard let a = s.autoAllowed, let was = dchSeen[s.key], was != a else { continue }
            Self.log.info("dch auto-allow answered in \(s.key.name, privacy: .public): \(a.title, privacy: .private)")
            noteAllowed(s.key)
        }
        dchSeen = Dictionary(sessions.map { ($0.key, $0.autoAllowed) }, uniquingKeysWith: { a, _ in a })
    }

    /// #1315 (QA #581 INFO-7): "Allowed automatically" goes only over no text or its own, so a finished
    /// "Restart failed: ..." stays; never while the row's job runs.
    private func noteAllowed(_ key: AgentSessionKey) {
        guard !runner.isBusy(key), [nil, AgentIsland.autoAllowedText].contains(store?.actions[key]) else { return }
        store?.actions[key] = AgentIsland.autoAllowedText
        armNote(key, AgentIsland.autoAllowedText, notice: false)
    }

    /// #1727, #1733: an info line hides by itself; one timer per set, and only its own text goes (a newer text, an error line, stays).
    /// `notice`: the row's inline notice (store.notices) instead of its action text (store.actions); each has its own chain.
    private func armNote(_ key: AgentSessionKey, _ text: String, notice: Bool) {
        noteSeq += 1
        let id = noteSeq
        if notice { noticeChain[key] = id } else { noteChain[key] = id }
        noteAfter(Self.noteLife) { [weak self] in
            guard let self, (notice ? self.noticeChain[key] : self.noteChain[key]) == id else { return }
            if notice { self.noticeChain[key] = nil } else { self.noteChain[key] = nil }
            guard (notice ? self.store?.notices[key] : self.store?.actions[key]) == text else { return }
            if notice { self.store?.notices[key] = nil } else { self.store?.actions[key] = nil }
            self.layout()
        }
    }

    /// #1733: the row's action text just set is an info note (AgentIsland.infoNotes): it hides like "Allowed automatically"; any other text is an error or a count and stays.
    private func noteInfo(_ key: AgentSessionKey) {
        if let t = store?.actions[key], AgentIsland.infoNotes.contains(t) { armNote(key, t, notice: false) }
    }

    /// #1733: an inline notice ("Attach command copied", ...) is always info.
    private func setNotice(_ key: AgentSessionKey, _ text: String) {
        store?.notices[key] = text
        armNote(key, text, notice: true)
    }

    /// #1727: how long an info note ("Allowed automatically") stays; the seam is the row tests' clock.
    static let noteLife: TimeInterval = 10
    var noteAfter: @MainActor (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> Void = { delay, fire in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { fire() } }
    }
    private var noteChain: [AgentSessionKey: Int] = [:], noticeChain: [AgentSessionKey: Int] = [:], noteSeq = 0

    /// #1436: a dropped answer's line goes once the session reads input again; any other text stays.
    private func dropNotDelivered(_ key: AgentSessionKey) {
        if store?.actions[key] == AgentWindowText.notDelivered { store?.actions[key] = nil }
    }

    /// #1315 (QA #581 INFO-7): the row is left to the human on a prompt: an earlier answer's note is stale.
    private func dropAllowedNote(_ key: AgentSessionKey) {
        if store?.actions[key] == AgentIsland.autoAllowedText { store?.actions[key] = nil }
    }

    /// QA #581 F3: the setting toggled (Settings): off drops every hold and
    /// publishes at once; on checks the sessions blocked now.
    /// #755 INFO-2: a dropped hold shows its card at once.
    func autoAllowChanged() {
        syncDchConfig()   // #781
        checkAutoAllow()
        publish()
        refreshCards()
        layout()
    }

    /// #2641: this process became the session owner (a follower promoted): the master move check runs once on the newest
    /// list, then what a toggle runs (the dch config, the blocked rows' checks, the cards). With the island not built
    /// (store nil, as at launch, where the lock starts first) nothing: its reload does all of it.
    func engineOwnerPromoted() {
        guard let store else { return }
        followBundledDch(store.sessions)
        autoAllowChanged()
    }

    /// The row's activity now (the held-back list's when collapsed).
    private func activity(_ key: AgentSessionKey) -> TimeInterval {
        (deferred ?? store?.sessions)?.first { $0.key == key }?.activity ?? 0
    }

    /// `screen`: #791's re-read, the screen this check decides on and the row's activity then.
    /// `retaken` (#927): the re-check of a taken-back verify: sends behind a fresh check's gates, but tells a
    /// prompt that went (no prompt, dch not blocked) from the human's, as the verify does.
    private func startAutoAllow(_ key: AgentSessionKey, answered: Bool, screen: (text: String, act: TimeInterval)? = nil,
                                retaken: Bool = false) {
        guard autoAllowOn() else { return autoAllowChanged() }   // QA #581 F3: switched off meanwhile
        // #2641: every way in (a fresh check, a re-read, the verify) passes here: a follower answers nothing, as with the
        // setting off. A row held until now is let go (Needs input and its card); the owner's island answers it.
        guard engineOwner(.promptAnswer) else {
            guard autoAllow[key] != nil else { return }
            autoAllow[key] = nil
            dropAllowedNote(key)
            publish()
            refreshCards()
            return layout()
        }
        // #935 (QA #849 INFO-2): every way in asks first. A session the newest list names no Claude Code in is
        // never checked or held: its card and Needs input, as with the setting off; one held until now
        // (a re-read, the verify, a stand-down, a taken-back re-run) is left to the human.
        guard claudeKeys.withLock({ $0.contains(key) }) else {
            guard autoAllow[key] != nil else { return }
            autoAllow[key] = .human(left: nil, seen: activity(key), at: now())
            dropAllowedNote(key)
            publish()
            refreshCards()
            return layout()
        }
        // An island click is answering it: the human's.
        guard inFlight.insert(key).inserted else {
            // #755 INFO-1: our own check, orphaned by an off-toggle: held again, its result counts.
            if checks[key] != nil { checks[key] = true; autoAllow[key] = .checking; return }
            autoAllow[key] = .human(left: nil, seen: activity(key), at: now())
            if answered { publish() }
            return
        }
        autoAllow[key] = .checking
        checks[key] = false
        // QA #620 INFO-1: no card, and no click, while the check holds the row: one drawn for a
        // replacing prompt goes, a card read in flight is dropped; refreshCards reads it again after.
        store?.cards[key] = nil
        readAt[key] = nil
        _ = bump(key)
        let io = io, t = now(), on = autoAllowOn, claude = claudeKeys, act = screen?.act ?? activity(key), retry = Self.dchBuildRetry
        // #935: every automatic send (a fresh check, a re-read, the verify) asks this last, right before the key:
        // a session whose newest list no longer names a Claude Code is left to the human.
        // #781 rider: and a list of its dir read now, on this queue, must still name one (the newest poll is up to 2 s old).
        let relist = claudeNow
        let owner = engineOwner   // #2641: a yield while the check is on the queue stops the send
        let isOn: @Sendable () -> Bool = { on() && owner(.promptAnswer) && claude.withLock { $0.contains(key) } && relist(key) }
        let recent = (allowed[key] ?? []).filter { t.timeIntervalSince($0.at) < Self.loopWindow }.map(\.prompt)
        // #792: a fresh blocked stretch only; the re-read after Prosper's own answer stays Prosper's.
        let master = answered ? "" : store?.sessions.first { $0.key == key }?.version ?? ""
        let probe = controlDch, run = runDch, builds = dchBuilds, path = dchConfigPath(), shimSeam = actionShim
        queue.async { [weak self] in
            let env = AgentIsland.listEnv(dir: key.dir)
            // #2495 (F3): a dch shim answers the prompt itself only when its `config_keys` lists auto_allow (it was told the
            // toggle): Prosper stands down, as for dch's own auto-allow. Any other shim, `config-set` or not, leaves it to Prosper.
            let dch = shimSeam().map { $0.answersPrompts } ?? DchAutoAllowGate.answers(master: master, dch: probe,
                                               build: Self.buildProbe(builds, run: run, env: env, t: t, retry: retry),
                                               config: { bin in run(bin.path, ["--config"], env).map { String(decoding: $0, as: UTF8.self) } },
                                               timedOut: { DchConfigWriter.mayAllow(path: path) })
            let s = dch ? nil : screen?.text ?? io.read(key), read = s.flatMap(AgentPrompt.parse)
            // #1315: autoAllow parses this same screen, so a recent prompt that matches it is the one to refuse.
            let last = read.flatMap { p in recent.first { p.sameIdentity($0) } }
            let r = s.map { AgentPrompt.autoAllow(key, io: io, notAgain: last, answered: answered || retaken, isOn: isOn, screen: $0) } ?? .dch
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.autoAllowed(key, r, read, act, t, answered: answered, retaken: retaken) } }
        }
    }

    /// The check's result, on main. Answered: held, and read again after
    /// `verifyDelay` while still listed blocked. Anything else: the normal Needs
    /// input goes out now. `read`, `act`, `t`: the prompt it read, the row's activity and the
    /// time when it began (#791: what a later re-read compares against).
    private func autoAllowed(_ key: AgentSessionKey, _ r: AgentAutoAllow, _ read: AgentPrompt?,
                             _ act: TimeInterval, _ t: Date, answered: Bool, retaken: Bool) {
        inFlight.remove(key)
        // #755 INFO-1: a taken-back check may have read the setting while it was off: check again.
        if checks.removeValue(forKey: key) == true, r == .human, autoAllow[key] == .checking {
            return startAutoAllow(key, answered: false, retaken: answered || retaken)
        }
        if case .allowed(let p) = r {
            let n = now()
            allowed[key] = Array(((allowed[key] ?? []).filter { n.timeIntervalSince($0.at) < Self.loopWindow } + [(prompt: p, at: n)])
                .suffix(Self.loopMemory))
            // QA #581 INFO-1: with the head off the screen the title is a command line.
            Self.log.info("Always allow answered Yes in \(key.name, privacy: .public): \(p.title, privacy: .private)")
            noteAllowed(key)
        }
        // QA #581 F2: the check held the key, so refreshCards skipped it; read the card now.
        // #754 INFO-R2: also when the hold is already gone (switched off meanwhile).
        // #755 INFO-2: and after a Yes whose hold is gone: it may not have taken.
        if r == .human || r == .gone || autoAllow[key] != .checking { refreshCards() }
        guard autoAllow[key] == .checking else { return layout() }   // not blocked any more
        if r == .human {
            autoAllow[key] = .human(left: read, seen: act, at: t)
            dropAllowedNote(key)
            publish()
            recheckHuman()   // #791: printed while it was checked
        } else if r == .dch {
            standDown(key)
        } else {
            autoAllow[key] = .answered
            rereadSeq += 1
            let gen = rereadSeq
            rereadGen[key] = gen
            // #927 (QA #755 INFO-2): a re-check that found the answer taken is held as the verify holds it, then, still
            // listed blocked, left to the human (its Needs input); it is never read or answered again here.
            let human = retaken && r == .gone
            after(Self.verifyDelay) { [weak self] in
                guard let self, self.rereadGen[key] == gen, self.autoAllow[key] == .answered else { return }
                guard human else { return self.startAutoAllow(key, answered: true) }
                self.autoAllow[key] = .human(left: nil, seen: self.activity(key), at: self.now())
                self.dropAllowedNote(key)
                self.publish()
                self.refreshCards()
                self.layout()
            }
        }
        layout()
    }

    /// #792: dch answers this prompt, Prosper sends nothing. Held (no Needs input) until the
    /// row leaves blocked (checkAutoAllow drops the hold) or `standDownWait` runs out: with
    /// dch's `auto_allowed` moved (it answered, and a new prompt is up) the next one is
    /// checked; with no answer from dch, the normal Needs input goes out.
    private func standDown(_ key: AgentSessionKey) {
        let seen = store?.sessions.first { $0.key == key }?.autoAllowed
        autoAllow[key] = .dch(seen)
        rereadSeq += 1
        let gen = rereadSeq
        rereadGen[key] = gen
        after(Self.standDownWait) { [weak self] in
            guard let self, self.rereadGen[key] == gen, self.autoAllow[key] == .dch(seen) else { return }
            if self.store?.sessions.first(where: { $0.key == key })?.autoAllowed != seen {
                return self.startAutoAllow(key, answered: false)
            }
            self.autoAllow[key] = .human(left: nil, seen: self.activity(key), at: self.now())
            self.dropAllowedNote(key)
            self.publish()
            self.refreshCards()
            self.layout()
        }
    }

    /// The list for the phone (LiveStatusPublisher): a session being checked or
    /// answered reads working, so its Needs input never posts.
    func published(_ sessions: [AgentSession]) -> [AgentSession] {
        sessions.map { s in
            guard s.state == .blocked, let a = autoAllow[s.key] else { return s }
            if case .human = a { return s }
            return Self.answering(s)
        }
    }

    /// A blocked session the island is answering, as published: the session itself (#3188: a copy, so no field is lost),
    /// working. Pure, so a row pins the fields it keeps.
    nonisolated static func answering(_ s: AgentSession) -> AgentSession {
        var c = s
        c.state = .working
        c.wireState = "working"   // QA #606 INFO-1a: deliberate, the cached list says it too
        // #3188: both say why the session is blocked, which is untrue of a working row. `programStatus` stays: it is the
        // program's own last report, not this row's state, and no reader of a published session asks for it.
        c.prompt = nil
        c.stateReason = nil
        return c
    }

    private func publish() {
        if let store { onSessions?(published(deferred ?? store.sessions)) }
        onHoldChanged?()
    }

    /// #798: told whenever a hold may have changed (publish), so the Agents window reads a
    /// prompt once Always allow leaves it to the human.
    var onHoldChanged: (@MainActor () -> Void)?

    // MARK: - Jump

    /// #1736: `fromWindow` is the window's own Open in terminal, which must not come back to the window.
    func jump(_ s: AgentSession, fromWindow: Bool = false) {
        guard let store else { return }
        var click = clickAction()
        if let host = s.key.remoteHost {   // #3283: no window of this Mac is its own; the rest as below
            guard AgentSidebar.remoteOK(host), AgentSidebar.remoteOK(s.name) else { return }
            return click == .copy ? copyAttach(s, notice: "Attach command copied") : open(s)
        }
        if click == .sessions {
            // Every island row is a live row of the window's sidebar (same store), so only a missing window model falls through.
            if !fromWindow, showInSessions(s.key) { return setExpanded(false) }
            click = .open
        }
        switch jumpTarget(s.key) {
        case .app(let pid):
            setExpanded(false)
            focusApp(pid, [s.title, s.name])
        case _ where click == .open:
            // #500: no local terminal window, so open one attached to the session.
            open(s)
        case .attachedElsewhere where store.notices[s.key] == nil:
            // Not jumpable; say so instead of silently copying. A second click copies.
            setNotice(s.key, "Attached in tmux/ssh, click to copy attach command")
        case .attachedElsewhere, .notAttached:
            copyAttach(s, notice: "Attach command copied")
        }
    }

    private func copyAttach(_ s: AgentSession, notice: String) {
        let pb = Pasteboard.general
        pb.clearContents()
        pb.setString(AgentIsland.attachCommand(s.key, defaultDir: DchCommand.defaultSocketDir), forType: .string)
        setNotice(s.key, notice)
    }

    /// Collapses once the terminal is up; a failed open copies instead and says so.
    /// #505: Ghostty first gets its Apple Event (one Automation consent, no
    /// per-click prompt); a failure falls back to the script, which shows
    /// Ghostty's own prompt (a timeout copies, see openInGhostty).
    private func open(_ s: AgentSession) {
        guard opening.insert(s.key).inserted else { return }
        let t = terminal()
        guard t == .ghostty, !ghosttyDenied else { return launch(s, t) }
        openInGhostty(s, tab: true)
    }

    /// #527: a new tab first (Ghostty makes a window when it has none). Ghostty
    /// refusing the tab (non-native fullscreen: -10000) tries a new window. Not up
    /// in time (-600) or no handler (-1708) go to the script as before: a second
    /// event would wait again or fail the same way. #529: a timeout (-1712) may
    /// still have opened the tab, so it opens nothing more and copies instead.
    /// #545: a -1708 here is an undeclared command; the sender maps a declared one to noErr.
    private func openInGhostty(_ s: AgentSession, tab: Bool) {
        let dch = DchCommand.dchPath
        let event = tab ? AgentIsland.ghosttyNewTab(s.key, dch: dch) : AgentIsland.ghosttyNewWindow(s.key, dch: dch)
        sendGhostty(event) { [weak self] status in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if status == noErr { return self.opened(s, .ghostty, ok: true) }
                    if status == errAEEventNotPermitted { self.ghosttyDenied = true }
                    // Torn down meanwhile: no fallback opens anything; opened() only clears `opening`.
                    guard self.store != nil else { return self.opened(s, .ghostty, ok: false) }
                    if status == errAETimeout {
                        self.opening.remove(s.key)
                        return self.copyAttach(s, notice: "Ghostty didn't answer, attach command copied")
                    }
                    let toScript = [errAEEventNotPermitted, procNotFound, errAEEventNotHandled]
                    if tab, !toScript.map(OSStatus.init).contains(status) { return self.openInGhostty(s, tab: false) }
                    self.launch(s, .ghostty)
                }
            }
        }
    }

    private func launch(_ s: AgentSession, _ t: AgentTerminal) {
        launchTerminal(t, t.launch(AgentIsland.attachArgv(s.key, dch: DchCommand.dchPath))) { [weak self] ok in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.opened(s, t, ok: ok) } }
        }
    }

    private func opened(_ s: AgentSession, _ t: AgentTerminal, ok: Bool) {
        opening.remove(s.key)
        guard store != nil else { return }   // torn down meanwhile
        if ok { setExpanded(false) } else {
            copyAttach(s, notice: "Couldn't open \(t.label), attach command copied")
        }
    }

    /// A non-activating panel's app is never active, and macOS 14+ cooperative
    /// activation ignores `activate()` from it; a Launch Services open does not.
    private static func activate(_ pid: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        guard let url = app.bundleURL else { app.activate(); return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, error in
            if error != nil { DispatchQueue.main.async { app.activate() } }
        }
    }

    /// Best effort: terminals title windows after the program (Claude sets
    /// "✳ <task>"), so a miss just leaves the app's front window.
    private static func raiseWindow(pid: pid_t, matching needles: [String]) {
        guard AXIsProcessTrusted() else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
              let windows = ref as? [AXUIElement] else { return }
        let lowered = needles.filter { !$0.isEmpty }.map { $0.lowercased() }
        for w in windows {
            // #477 L1: the timeout is per element (the app's does not carry over to
            // its windows), and a timed-out read means a hung app: stop asking it.
            AXUIElementSetMessagingTimeout(w, 0.25)
            var t: CFTypeRef?
            let read = AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &t)
            if read == .cannotComplete { return }
            guard read == .success,
                  let title = (t as? String)?.lowercased(),
                  lowered.contains(where: title.contains) else { continue }
            AXUIElementPerformAction(w, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
            return
        }
    }

    private func teardown() {
        if timer != nil { onSessions?(nil) }
        feed.stop()   // #2642: the timer, the follow children, the hop and the rename overlay (QA #699 INFO-3)
        unwatch()
        if let o = screenObserver { center.removeObserver(o) }
        screenObserver = nil
        for (o, c) in sleepObservers { c.removeObserver(o) }
        sleepObservers = []
        panelPlaced = nil
        deferred = nil
        screen = ScreenGate()   // nothing observes it now, so it must not keep a lock; reload() reads it again (#2808)
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        let had = store != nil
        store = nil
        if had { onStoreChanged?() }
        (farOn, farWanted, farTick.due) = (false, false, false)   // #3300
        refreshFarCards()   // #3285: no store: their reads end
        remotes.leave(self, as: .island)
        autoAllow = [:]
        dchSeen = [:]
        shown = false
    }
}

/// #579: a menu item that runs a closure (the "⋯" menu has no responder chain
/// to target). `enabled: false` is a plain line (the gate's reason).
final class AgentIslandMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, enabled: Bool = true, run: @escaping () -> Void = {}) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("not from a nib") }

    @objc private func fire() { run() }
}

/// #500: the live launcher behind AgentIslandController.launchTerminal.
enum AgentTerminalLauncher {
    /// `done` runs on any thread. Nonisolated, so its closures are too (a
    /// main-inferred closure called off main traps under Swift 6).
    nonisolated static func launch(_ t: AgentTerminal, _ launch: AgentTerminal.Launch,
                                   done: @escaping @Sendable (Bool) -> Void) {
        // Belt and braces: a test that forgot the seam never starts a real terminal.
        guard NSClassFromString("XCTestCase") == nil,
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: t.bundleID) else {
            done(false); return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        switch launch {
        case .arguments(let args):
            cfg.createsNewApplicationInstance = true
            cfg.arguments = args
            NSWorkspace.shared.openApplication(at: app, configuration: cfg) { @Sendable _, error in done(error == nil) }
        case .script(let text):
            // A subdir: the $TMPDIR root is huge and slow to create in.
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("prosper-attach", isDirectory: true)
            let file = dir.appendingPathComponent("\(UUID().uuidString).command")
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data(text.utf8).write(to: file)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            } catch { done(false); return }
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: cfg) { @Sendable _, error in
                if error != nil { try? FileManager.default.removeItem(at: file) }
                done(error == nil)
            }
        }
    }
}

/// #505: the live sender behind AgentIslandController.sendGhostty.
enum GhosttyEventSender {
    /// `done` runs on a background queue: noErr once the window is up, else the
    /// AE error (-600 not running, -1743 denied, -1708 no dictionary, -1712 timeout).
    /// #545: -1708 for a command the installed sdef declares is noErr (see opened).
    nonisolated static func send(_ event: NSAppleEventDescriptor, done: @escaping @Sendable (OSStatus) -> Void) {
        // Belt and braces: a test that forgot the seam never sends a real Apple Event.
        guard NSClassFromString("XCTestCase") == nil else { done(OSStatus(procNotFound)); return }
        nonisolated(unsafe) let event = event   // built for this send, touched only on the queue
        DispatchQueue.global(qos: .userInitiated).async {
            let status = opened(deliver(attempt: { attempt(event) }, launch: activateGhostty,
                                        sleep: { Thread.sleep(forTimeInterval: $0) }),
                                declared: { declares(installedSdef(), event) })
            // Cooperative activation may ignore Ghostty's own activate: bring it
            // forward through Launch Services, as the script path does.
            if status == noErr { activateGhostty() }
            done(status)
        }
    }

    /// Ghostty not running (-600): launch it once, then retry every 0.5 s for up
    /// to 8 s while it is still starting (-600). #545: only -600, an undelivered
    /// event; any other status (-1708 included) was delivered, and a resend repeats
    /// its side effect (16 tabs). Pure over its seams (tests drive it).
    nonisolated static func deliver(attempt: () -> OSStatus, launch: () -> Void,
                                    sleep: (TimeInterval) -> Void) -> OSStatus {
        var status = attempt()
        guard status == procNotFound else { return status }
        launch()
        for _ in 0..<16 where status == procNotFound {
            sleep(0.5)
            status = attempt()
        }
        return status
    }

    /// #545: a -1708 to a command Ghostty's dictionary declares means the handler
    /// ran and then threw building its reply (the tab is open): treat it as noErr.
    /// `declared` is asked only for a -1708.
    nonisolated static func opened(_ status: OSStatus, declared: () -> Bool) -> OSStatus {
        status == errAEEventNotHandled && declared() ? noErr : status
    }

    /// #545: whether the sdef text declares the event's command (code="GhstNTab").
    nonisolated static func declares(_ sdef: String, _ event: NSAppleEventDescriptor) -> Bool {
        let code = [event.eventClass, event.eventID].map {
            String(decoding: withUnsafeBytes(of: $0.bigEndian) { Array($0) }, as: UTF8.self)
        }.joined()
        return sdef.contains("code=\"\(code)\"")
    }

    /// #545: the installed Ghostty's sdef (Info.plist OSAScriptingDefinition), or ""
    /// with none. Plain file reads, no Bundle cache, so an updated Ghostty counts.
    private nonisolated static func installedSdef() -> String {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AgentTerminal.ghostty.bundleID),
              let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let name = info["OSAScriptingDefinition"] as? String else { return "" }
        let url = app.appendingPathComponent("Contents/Resources").appendingPathComponent(name)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// The one-time Automation consent alert blocks this queue (never main) until
    /// answered; the send itself is bounded.
    private nonisolated static func attempt(_ event: NSAppleEventDescriptor) -> OSStatus {
        let target = event.attributeDescriptor(forKeyword: keyAddressAttr)
        let status = AEDeterminePermissionToAutomateTarget(target?.aeDesc, event.eventClass, event.eventID, true)
        guard status == noErr else { return status }
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 5)
            return reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? noErr
        } catch { return OSStatus((error as NSError).code) }
    }

    /// Launches Ghostty (its own startup window included) or brings it forward:
    /// the running instance, no arguments, never `-e`.
    private nonisolated static func activateGhostty() {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AgentTerminal.ghostty.bundleID) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: cfg, completionHandler: nil)
    }
}

extension AgentPromptIO {
    /// #1384: dch-lite as XCTest sees it: an empty read, no mirror, no reply (the default io of a test's controller).
    static let lite = AgentPromptIO(read: { _ in "" }, status: { _ in "" }, send: { _, _ in }, noMirror: { _ in true })

    /// Every call runs with DCH_SOCKET_DIR = the session's own dir, never the
    /// Remote Terminal env. `--read` is the plain visible screen; `--send` types
    /// its text as raw bytes with no Enter, after "--" (QA #629 F1: else dch parses a
    /// leading "-" as its own flag, and "-kl" kills every session). Each call is bounded
    /// (#477): a timed-out read or status is empty, so a card reads as changed and nothing is sent.
    static let live = live(run: { DchCommand.runIsland(args: $0, env: $1) ?? Data() }, send: liveSend)

    /// `run` gets the argv and env; tests pass a recorder. #1171: `send` (no default, so no test reaches a real
    /// dch) runs `--send` and hands back dch's stderr and exit status; nil when it timed out.
    static func live(run: @escaping @Sendable ([String], [String: String]) -> Data,
                     say: @escaping @Sendable ([String], [String: String]) -> Data = liveSay,
                     noMirror: @escaping @Sendable ([String], [String: String]) -> Bool = liveNoMirror,
                     shim: @escaping @Sendable () -> DchShimBackend? = { SessionBackends.shim },
                     send: @escaping @Sendable ([String], [String: String]) -> (err: String, status: Int32)?) -> AgentPromptIO {
        @Sendable func env(_ args: [String], _ key: AgentSessionKey) -> [String: String] {
            DchHere.env(AgentIsland.listEnv(dir: key.dir), dir: key.dir, args: args)   // #3298
        }
        @Sendable func dch(_ args: [String], _ key: AgentSessionKey) -> String {
            String(decoding: run(args, env(args, key)), as: UTF8.self)
        }
        // #1171: dch 1.64.0+ exits 1 with "input dropped" on stderr when the program is not reading; a timeout is delivered, as before.
        @Sendable func typed(_ key: AgentSessionKey, _ text: String) -> Bool {
            if let s = shim() { return s.send(key, text: text) }   // #2494: `send NAME -- TEXT`; not_reading is dropped
            let args = ["--send", key.name, "--", text]
            guard let r = send(args, env(args, key)) else { return true }
            return !(r.status == 1 && r.err.contains("input dropped"))
        }
        return AgentPromptIO(
            // #2494: with a dch shim set each verb is its uniform form (read's "screen", status's "state"); else dch's argv.
            read: { key in shim().map { String(decoding: $0.read(key, ansi: false, cursor: false)?.screen ?? Data(), as: UTF8.self) } ?? dch(["--read", key.name], key) },
            status: { key in shim().map { $0.status(key) ?? "" } ?? dch(["--status", key.name], key) },
            send: { _ = typed($0, $1) },
            keys: { key, k in if let s = shim() { _ = s.keys(key, k) } else { _ = dch(["--keys", key.name] + k, key) } },
            say: { key, text in
                if let s = shim() { return String(decoding: s.say(key, text: text) ?? Data(), as: UTF8.self) }
                let args = ["--say", key.name, "--json", "--", text]
                return String(decoding: say(args, env(args, key)), as: UTF8.self)
            },
            noMirror: { key in shim().map { $0.read(key, ansi: false, cursor: false)?.noMirror ?? false }
                ?? noMirror(["--read", key.name], env(["--read", key.name], key)) },
            checkedSend: typed)
    }

    /// #1171: one `--send`, bounded as every island call; its stderr and status, nil when it timed out.
    static func liveSend(_ args: [String], _ env: [String: String]) -> (err: String, status: Int32)? {
        let path = DchCommand.dchPath   // on the caller's thread
        return DchCommand.bounded(DchCommand.islandTimeout) { onPid, onExit in
            let r = DchCommand.runCapturingBoth(args: args, env: env, path: path, onPid: onPid, onExit: onExit)
            return (r.err, r.status)
        }
    }

    /// QA #651 INFO-2: dch's `--read` exits 3 when the session has no terminal mirror; a
    /// timed-out or failed call is not that (the caller then fails closed as unconfirmed).
    static func liveNoMirror(_ args: [String], _ env: [String: String]) -> Bool {
        let path = DchCommand.dchPath   // on the caller's thread
        return DchCommand.bounded(DchCommand.islandTimeout) { onPid, onExit in
            Data(DchCommand.runCapturingBoth(args: args, env: env, path: path, onPid: onPid, onExit: onExit).status == 3 ? [1] : [])
        } == Data([1])
    }

    /// #798: `--say` waits up to 30 s for the paste to land, then re-presses Enter up to 5 times
    /// 5 s apart (dch's DCH_AGENT_LAND_MS and retry), so it gets more than the island's 4 s.
    static let sayTimeout: TimeInterval = DchCommand.sayTimeout   // #2690: ProsperDCH's (70), which the backends read

    static func liveSay(_ args: [String], _ env: [String: String]) -> Data {
        let path = DchCommand.dchPath   // on the caller's thread
        return DchCommand.bounded(sayTimeout) { onPid, onExit in
            DchCommand.runCapturingBoth(args: args, env: env, path: path, onPid: onPid, onExit: onExit).out
        } ?? Data()
    }
}

/// #792: whether dch's own auto-allow answers a row's prompts, so Always allow stands down.
/// Only when dch clearly does: the row's master at 1.29.0+ (older ones never auto-allow;
/// standing down on one that cannot leaves the prompt to the human after the wait, never two
/// engines), the installed dch at 1.29.2+ (its normalised `--config` listing is the verified
/// one), the installed build "full" (lite never auto-allows; asked only past the version,
/// since older dch exits 1 on --build), and that listing has exactly "auto_allow = true".
/// Anything else (off, unreadable, an older or lite dch, none): Prosper answers.
/// #1172: a `--config` that timed out asks `timedOut` (the file read the way dch reads it,
/// DchConfigWriter.mayAllow), so a file that says true is never answered by both.
enum DchAutoAllowGate {
    static let masterMinimum = [1, 29, 0]
    static let installedMinimum = [1, 29, 2]

    static func answers(master: String, dch: () -> DchCommand.Binary?, build: (DchCommand.Binary) -> String?,
                        config: (DchCommand.Binary) -> String?, timedOut: () -> Bool = { false }) -> Bool {
        guard DchCommand.isAtLeast(DchCommand.masterVersion(master), masterMinimum), let bin = dch(),
              DchCommand.isAtLeast(bin.version, installedMinimum), build(bin) == "full" else { return false }
        guard let text = config(bin) else { return timedOut() }
        // Line 1 is the config's path; bools are normalised to true/false (never the raw "yes").
        return text.split(separator: "\n").dropFirst().contains("auto_allow = true")
    }
}
