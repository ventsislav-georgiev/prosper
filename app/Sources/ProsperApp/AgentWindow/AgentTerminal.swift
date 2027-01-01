import ProsperClipboard
import AppKit
import ProsperDCH
import ProsperEngineKernel
import ProsperTerminal
import GhosttyTerminal
import os
import SwiftUI

// #822 P1: the Agent Sessions window's live terminal. Prosper runs the same dch client
// Ghostty runs (`dch -E -a <name>`) in its own pty (PtyChild) and draws it with libghostty
// (GhosttyTerminal's AppTerminalView over the host-managed InMemoryTerminalSession). The
// renderer sits behind AgentTerminalScreen so SwiftTerm (plan B) can replace it. One
// controller per detail pane (no window-wide singleton), so a split pane hosts its own.
// #2682 (phase 6a): PtyChild, the child seam, the attach argv, the inbox and the writer are ProsperTerminal's
// (Sources/ProsperTerminal); the renderer and the controller stay here.
// #2698 (phase 6b): the screen seam (AgentTerminalScreen, its events), the attach, its phases, the back-pressured drain
// and the kept sessions are ProsperTerminal's AgentTerminalCore; the controller here owns one and republishes it. The
// libghostty screen, the host view and the look stayed here until phase 6c.
// #2697 (phase 6c): the libghostty screen (AgentGhosttyScreen), the host view and its slot, and the look (TerminalLook)
// are ProsperTerminal's (Sources/ProsperTerminal/AgentTerminalHostView.swift, TerminalLook.swift). Prosper fills the
// view's hooks (AgentTerminalHostView.make below) and the look (AgentTerminalLook); the controller, the SwiftUI pane, card
// and find bar stay here.


// MARK: - The controller

/// One pane's terminal, as the window shows it. #2698 (phase 6b): the attach, its phases, the back-pressured drain and
/// the kept sessions are `core`'s (ProsperTerminal's AgentTerminalCore); this ObservableObject republishes its state
/// (@Published mirrors set through `core.published`), wires its hooks to the view, and keeps what is the app's: the
/// loader and fade, the remote hold and arm, focus, find, links, the clipboard rule, font zoom and the X-ray marks.
/// Never spawns anything under XCTest unless a test hands in `spawn`.
@MainActor
final class AgentTerminalController: ObservableObject {
    typealias Phase = AgentTerminalCore.Phase
    /// #1790: what attach(nil) does with the clients (AgentTerminalCore.Leave).
    typealias Leave = AgentTerminalCore.Leave
    typealias SpawnError = AgentTerminalCore.SpawnError

    /// The attach, its phases, the drain and the kept sessions.
    let core = AgentTerminalCore(makeScreen: { AgentGhosttyScreen($0) })

    init() {
        core.published = { [weak self] p in
            guard let self else { return }
            switch p {
            case .phase: phase = core.phase
            case .screen: screen = core.screen
            case .revealed: revealed = core.revealed
            case .reconnecting: reconnecting = core.reconnecting
            }
        }
        core.beginning = { [weak self] in
            guard let self else { return Self.revealAfter }
            if loading != nil, loading != key { loading = nil }   // #2142: the loader is its own shell's only (no publish when none)
            return loading == nil ? Self.revealAfter : Self.loadingRevealAfter
        }
        core.wentLive = { [weak self] in
            guard let self else { return }
            if focusPending { focus() }   // #845: a click while it attached lands now
        }
        core.drained = { [weak self] in self?.view?.marks.output() }
        core.notice = { [weak self] in self?.show($0) }
        core.keeping = { [weak self] kept in
            guard let self else { return }
            let host = kept as? AgentTerminalHostView
            host?.marks.follow = nil   // #1559: the X-ray follow is the shown session's only
            host?.owner = nil   // no clipboard, link, grid or focus call from a kept surface reaches the controller
            if view === host { view = nil }   // a view the controller does not own (rows hand one in) stays
        }
        core.restoring = { [weak self] back in
            guard let self else { return }
            let v = back as? AgentTerminalHostView
            v?.owner = self
            if let v { view = v }
        }
        core.refocus = { [weak self] in self?.view?.refocusSurface() }
        images.line = { [weak self] text in
            guard let self else { return }
            imageLine = text
            if let text { announce(text) }
        }
        images.paste = { [weak self] text in   // #3309
            guard let self else { return false }
            return view?.pastePaths(text, on: core.screen) ?? false
        }
    }

    @Published private(set) var phase = Phase.idle {
        didSet {   // #2662: a live pane hears an extension client's let-go (extensionLetGo)
            guard phase == .live else { return }
            _ = Self.letGoObserver
            Self.shownLive.add(self)
        }
    }
    /// The current attach's screen; nil while nothing is attached (core.screen's mirror).
    @Published private(set) var screen: AgentTerminalScreen?
    /// False from an attach until its first bytes are fed (or `revealAfter`): the pane shows only
    /// the background meanwhile, never a half-drawn frame (core.revealed's mirror).
    @Published private(set) var revealed = false {
        // #2142: a quick shell's loader goes at its first drawn bytes, and the terminal fades in under it
        didSet { if revealed, !oldValue, loading != nil { loading = nil; fadeIn() } }
    }
    /// #2142: the quick shell this pane's New shell started: the loader shows over the cover until it reveals.
    @Published var loading: AgentSessionKey?
    /// #2142: fades run (one per loader reveal); Reduce Motion is the workspace's, a seam for rows.
    private(set) var fadeIns = 0
    var reduceMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// "Reattached", for a moment.
    @Published private(set) var notice: String?
    /// #3173: an image pasted or dropped here on its way to the other Mac, and the line about it.
    private(set) lazy var images = RemoteImageSender(core: core)
    @Published private(set) var imageLine: String?
    /// VoiceOver hears the line. Rows record it; under XCTest nothing is posted.
    var announce: (String) -> Void = { text in
        guard NSClassFromString("XCTestCase") == nil else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
    /// The find bar (⌘F).
    @Published private(set) var findOpen = false
    @Published var findText = ""
    @Published private(set) var findTotal: Int?
    @Published private(set) var findSelected: Int?

    var key: AgentSessionKey? { core.key }
    /// #2058: a session the window is starting: its pane shows blank and takes keys at once; no client until `launched`.
    var launching: AgentSessionKey? { core.launching }
    /// #836: the attached session is on another machine.
    var remoteHost: String? { core.remoteHost }
    /// #1330 (R836-q1): a remote attach takes the session from the device holding it (dch exit 5 there), so one starts
    /// only for the key the human armed (a click, ⌘J, Return, Attach; #3178: never a step
    /// through the list); Reconnect is retry() on it. Any other attach or a detach (hide, the row gone, the New session form) drops it.
    private(set) var armed: AgentSessionKey?
    /// #1330: a remote session shown but not attached: its card offers Attach.
    @Published private(set) var held: AgentSessionKey?
    static let heldText = "Attaching takes this session over from the other device using it"
    /// The view's grid, and the size the pty last got.
    var grid: (cols: Int, rows: Int)? { core.grid }
    var sentSize: (cols: Int, rows: Int)? { core.sentSize }
    /// The grid the current screen last reported from its parser.
    var screenGrid: (cols: Int, rows: Int)? { core.screenGrid }
    /// #1782: one per attach, so a kept screen's late writes (a query's answer) never reach the shown session's client.
    var writer: AgentTerminalWriter { core.writer }
    /// #896: a reconnect is scheduled (the card says so; core.reconnecting's mirror).
    @Published private(set) var reconnecting = false
    /// #896 (dch ask 1): the session's pty size and attached clients from the store's `--ls-json`; the window model feeds it.
    @Published var sessionPty: AgentSessionPty?
    var generation: Int { core.generation }
    /// The view is in a live resize: the size goes out once, at its end.
    var liveResizing: Bool {
        get { core.liveResizing }
        set { core.liveResizing = newValue }
    }
    /// Older dch clients need the rows-1 jiggle on focus-in (AgentTerminalCore.focusJiggle).
    var focusJiggle: Bool { core.focusJiggle }
    weak var view: AgentTerminalHostView?

    static let resizeDebounce = AgentTerminalCore.resizeDebounce
    static let revealAfter = AgentTerminalCore.revealAfter
    /// #2142: under the loader the reveal waits for the first bytes (a shell prompts at once); this caps a quiet one.
    static let loadingRevealAfter = AgentTerminalCore.loadingRevealAfter
    nonisolated static let fadeFor: CFTimeInterval = 0.15
    /// The longest the client waits for the screen to report the view's grid; then it starts anyway.
    static let screenWait = AgentTerminalCore.screenWait
    static let noticeFor: TimeInterval = 2
    static let focusResizeDch = AgentTerminalCore.focusResizeDch
    static let scrollbackDch = AgentTerminalCore.scrollbackDch
    static let scrollbackRows = AgentTerminalCore.scrollbackRows
    static let quietRedrawAfter = AgentTerminalCore.quietRedrawAfter
    static let reconnectBackoff = AgentTerminalCore.reconnectBackoff
    static let reconnectSettled = AgentTerminalCore.reconnectSettled
    static let sizedElsewhereText = "Sized for another window"
    /// #1782: the sessions a pane keeps attached, the shown one included (AgentTerminalCore.keptSessions).
    static let keptSessions = AgentTerminalCore.keptSessions
    /// #1793: dch 1.130.0's `--passive|--active`, DchCommand.passiveDch (#2642 2c: moved there; this name forwards).
    nonisolated static let passiveDch = AgentTerminalCore.passiveDch

    // Seams. The core's forward to it (AgentTerminalCore names what each does).
    var keptCap: Int {
        get { core.keptCap }
        set { core.keptCap = newValue }
    }
    /// #1790: every terminal of this one's window (the model wires it): `keptCap` counts their kept clients together.
    var keptPeers: (() -> [AgentTerminalController])? {
        didSet { core.keptPeers = keptPeers.map { peers in { peers().map { $0.core } } } }
    }
    var passiveToggle: (AgentTerminalSpawn, @escaping @Sendable (Int32?) -> Void) -> Void {
        get { core.passiveToggle }
        set { core.passiveToggle = newValue }
    }
    var passiveShim: () -> DchShimBackend? {
        get { core.passiveShim }
        set { core.passiveShim = newValue }
    }
    var spawn: (AgentTerminalSpawn, AgentTerminalIO) throws -> AgentTerminalChild {
        get { core.spawn }
        set { core.spawn = newValue }
    }
    var makeScreen: (AgentTerminalScreenEvents) -> AgentTerminalScreen {
        get { core.makeScreen }
        set { core.makeScreen = newValue }
    }
    var request: (AgentSessionKey, Int, Int) -> AgentTerminalSpawn {
        get { core.request }
        set { core.request = newValue }
    }
    var isLive: (AgentSessionKey) -> Bool {
        get { core.isLive }
        set { core.isLive = newValue }
    }
    var after: (TimeInterval, @escaping @MainActor () -> Void) -> Void {
        get { core.after }
        set { core.after = newValue }
    }
    var clientVersion: @Sendable (String) -> [Int]? {
        get { core.clientVersion }
        set { core.clientVersion = newValue }
    }
    var knownVersion: (String) -> [Int]? {
        get { core.knownVersion }
        set { core.knownVersion = newValue }
    }
    var probeOffMain: Bool {
        get { core.probeOffMain }
        set { core.probeOffMain = newValue }
    }
    var socketExists: (AgentSessionKey) -> Bool {
        get { core.socketExists }
        set { core.socketExists = newValue }
    }
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// #1480: a file link opens in the Text Viewer (the intake), relative to the session's folder.
    var cwd: (AgentSessionKey) -> String? = { _ in nil }
    var homeDirectory: () -> String = { NSHomeDirectory() }
    /// #2484: a relative link the session folder misses: the session's X-ray refs (its own follow's only) and its
    /// transcript's latest cwd. Rows answer.
    var xrayRefs: @MainActor (AgentTerminalController) -> XrayRefs? = { $0.ownRefs() }
    var transcriptCwd: (AgentSessionKey) -> String? = { _ in nil }
    var showFile: @MainActor (URL) -> Void = { TextViewerIntake.shared.receive($0) }
    /// #3340: a path the viewer does not take, shown in Finder; nothing here opens a document or starts a program. None
    /// under XCTest.
    var showInFinder: @MainActor (AgentTerminalFileLink.InFinder) -> Void = {
        guard NSClassFromString("XCTestCase") == nil else { return }
        switch $0 {
        // Rooted at a folder: its own window, nothing selected.
        case .folder(let url): NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
        case .selected(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
    /// #1719: where a file link's disk check runs: off main, so a stat that blocks (a first look into a TCC-guarded
    /// folder waits for the consent answer, an iCloud folder for its download) holds a utility thread, never the UI.
    /// Rows run it inline.
    var fileCheck: (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) }
    /// #3292: how a file of session `key`'s Mac is asked for (the window model answers), and its window.
    var farFileCall: @MainActor (AgentSessionKey) -> Result<AgentWindowModel.FarCall, AgentWindowModel.FarRefusal> = { _ in
        .failure(.init(words: AgentWindowText.notRunning))
    }
    var showFarFile: @MainActor (TextViewerFar) -> Void = { TextViewerWindows.shared.open($0) }
    private let farReader = AgentFarFileReader()
    /// The longest its line stays while the answer is out: another call to that Mac first, the path, then each ref.
    static let farReadingFor = AgentFarFile.limit * TimeInterval(AgentFarFileReader.maxRefs + 2)
    /// #1730: bumped by every file-link open(); a check that finishes after a newer click shows nothing.
    private var fileLinkGeneration = 0
    /// #1357 (P9): a prosper-xray link (OSC 8) to the window's ref card, the key checked against this session's refs.
    var openRefLink: @MainActor (URL, NSWindow?, AgentSessionKey?) -> Void = {
        XrayRefLink.openTerminalLink($0, $1 as? AgentsNSWindow, key: $2)
    }
    /// OQ-66: the session is the window's selection (the window model answers; until it does, none is).
    var isSelected: (AgentSessionKey) -> Bool = { _ in false }
    /// OQ-66: the pane's window as it is now; nil with no window (closed, or the view not in one).
    var windowState: @MainActor (NSWindow?) -> AgentTerminalWindowState? = { $0.map(AgentTerminalWindowState.init) }
    /// OQ-66: Settings › Agent Island › "Let sessions set the clipboard while you're viewing them".
    var clipboardWrites: () -> Bool = { EngineSettings.current.agentWindowClipboardWrites }
    /// #895: a font binding action for the surface, the call find makes (rows record it). Runs on main.
    var fontAction: @MainActor (AgentTerminalHostView?, String) -> Void = { _ = $0?.surface?.performBindingAction($1) }
    /// #1566: Command-K's local clear: libghostty's own clear_screen action (`keybind = clear` dropped its super+k).
    /// Rows record it. Runs on main.
    var clearAction: @MainActor (AgentTerminalHostView?) -> Void = { _ = $0?.surface?.performBindingAction("clear_screen") }
    /// #1477 (7.6): this terminal is its window's focused pane (the window model answers for a pane's; the window's is).
    var paneFocused: () -> Bool = { true }
    /// #1953: the command pill's Run for session `key`: why it is off now (nil: it may run), and the run, which hands each
    /// notice back. The window model answers (AgentWindowInteraction.runOff / run); until it does, Run is off.
    var runOff: (AgentSessionKey?) -> String? = { _ in AgentWindowText.notRunning }
    var run: (AgentSessionKey?, String, @escaping @MainActor (String) -> Void) -> Void = { _, _, _ in }
    /// #2393: session `key`'s Claude Code transcript (the pill's command source); nil: none (the screen join alone).
    var transcriptPath: (AgentSessionKey?) -> String? = { _ in nil }
    /// #1656 rows: every focus the wrapper hands libghostty for this terminal's surface (core.setFocus tells the view).
    var focusSent: ((Bool) -> Void)?
    /// #1559 (X-T a): the window's focused pane's follow for `target` (nil: none held); rows hand in a fake.
    var focusFollow: @MainActor (XrayTarget?, ObjectIdentifier) -> XrayFollow? = {
        XrayPanels.shared.follows.focus($0, window: $1, dch: $0 == nil ? nil : XrayPanels.dch())
    }
    /// #1559: the terminal that holds each window's pane focus (its marks go when another takes it).
    private struct FocusHolder { weak var terminal: AgentTerminalController? }
    private static var focusHolders: [ObjectIdentifier: FocusHolder] = [:]

    nonisolated static func realSpawn(_ r: AgentTerminalSpawn, _ io: AgentTerminalIO) throws -> AgentTerminalChild {
        try AgentTerminalCore.realSpawn(r, io)
    }

    /// Attach to `key`, or detach (nil). The window model calls this from follow(): visible, a live
    /// session selected, and its mode Terminal. The same key again changes nothing.
    func attach(_ key: AgentSessionKey?, leave: Leave = .end) {
        defer { followFocus() }   // #1559: the same key too (another pane's focus may have come back to this one)
        if key == nil, leave == .end { images.drop() }   // #3173: the pane or its window goes; a switch keeps it going
        core.attach(key, leave: leave, cleared: {
            if held != nil { held = nil }
            if key != armed { armed = nil }
        }, switched: {
            picture = false   // #3308
            focusPending = false   // #845: a focus asked for on another session never lands on this one
            sessionPty = nil   // #896: the last session's size never shows on this one
            closeFind(refocus: false)   // QA #694 INFO-1: the find bar goes with the session, the keys stay put
            farReader.cancel()   // #3292
        })
        images.sessionChanged()   // #3173
    }

    /// #2142: the terminal fades in from 0 over `fadeFor` (Reduce Motion: shown at once).
    private func fadeIn() {
        fadeIns += 1
        guard let layer = view?.layer else { return }
        Self.fade(layer, reduceMotion: reduceMotion())
    }

    nonisolated static let fadeKey = "reveal"
    nonisolated static func fade(_ layer: CALayer, reduceMotion: Bool) {
        layer.removeAnimation(forKey: fadeKey)
        layer.opacity = 1
        guard !reduceMotion else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 0; a.toValue = 1
        a.duration = fadeFor
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(a, forKey: fadeKey)
    }

    /// #2058: the New session form's Start, before dch answers: a fresh screen shown at once (a new session has no stale
    /// screen to hide) whose keys wait for the client, which starts at `launched`.
    func attachLaunching(_ k: AgentSessionKey) {
        guard key != k else { return }
        core.launching = k
        attach(k, leave: .detach)
        core.revealed = true
        writer.hold()
    }

    /// #2058: dch started the session: its client may attach now.
    func launched(_ k: AgentSessionKey) { core.launched(k) }

    // MARK: #1782 kept sessions (AgentTerminalCore)

    var keptKeys: [AgentSessionKey] { core.keptKeys }
    /// The bytes the kept sessions hold unparsed (each inbox stops its pump at AgentTerminalInbox.cap).
    var keptInboxBytes: Int { core.keptInboxBytes }
    /// Main-thread drains that reached a kept inbox: one per keep at most (the inbox stays scheduled, so no more hops).
    var keptDrains: Int { core.keptDrains }
    /// #2362: the inbox's coalescing window (a test widens it to hold a drain back for sure).
    var drainFrame: TimeInterval {
        get { core.drainFrame }
        set { core.drainFrame = newValue }
    }
    /// #1793: the `dch --passive|--active` processes asked for (at most one per keep or restore; none below dch 1.130.0).
    var passiveToggles: Int { core.passiveToggles }

    /// The view for the pane (AgentTerminalHostSlot): made once per attach that needs a fresh surface. A kept session
    /// brings its own back (core.host), surface and all.
    func hostView() -> AgentTerminalHostView {
        if let host = core.host as? AgentTerminalHostView { return host }
        let v = AgentTerminalHostView.make(frame: .zero)
        core.host = v
        return v
    }

    /// #2662: an extension's terminal client of a session stopped being active (it went passive or ended). dch follows
    /// an active client's size only at its next focus-in or resize (#1799), so the session would keep the extension's
    /// size until the user clicks the pane. userInfo: "dir" and "name" (the AgentSessionKey). Posted by
    /// ExtensionTerminalStreams.liveLetGo from any thread; observed on main.
    nonisolated static let extensionLetGo = Notification.Name("AgentTerminalController.extensionLetGo")
    /// The controllers that showed a live client (weak); the let-go observer looks for the key among them.
    private static let shownLive = NSHashTable<AgentTerminalController>.weakObjects()
    private static let letGoObserver: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: extensionLetGo, object: nil, queue: .main) { note in
        guard let dir = note.userInfo?["dir"] as? String, let name = note.userInfo?["name"] as? String else { return }
        let key = AgentSessionKey(dir: dir, name: name)
        MainActor.assumeIsolated {
            for c in shownLive.allObjects { c.extensionLetGo(key) }
        }
    }
    /// #2662: size re-sends run by extensionLetGo (rows).
    private(set) var sizeResends = 0

    /// #2662: this pane shows `k` with its live local client (the shown one is active; a kept one is passive and not
    /// `child`): it re-sends its size as a restore does (activated: libghostty's focus pair, the client's DEC 1004
    /// answer carries the size). Any other key, phase or a remote session: nothing.
    func extensionLetGo(_ k: AgentSessionKey) {
        guard k == key, phase == .live, remoteHost == nil, let child = core.child else { return }
        sizeResends += 1
        core.activated(child)
    }

    /// One bounded dch call on a serial queue (AgentTerminalCore.runPassiveToggle).
    nonisolated static func runPassiveToggle(_ r: AgentTerminalSpawn, done: @escaping @Sendable (Int32?) -> Void) {
        AgentTerminalCore.runPassiveToggle(r, done: done)
    }

    /// #1559 (X-T a): pane focus. The window's focused pane holds its session's follow (XrayFollows.focus), whose
    /// refs mark the grid and answer a Cmd-click; no session or gate B off holds none (the window's follow is detached).
    /// #1568 (X-R a): a remote session's too, keyed "host:name" (XrayRefLink.target). The terminal that held the window's focus before loses its marks (blur). An unfocused pane changes
    /// nothing: its attach after the rest must not take the focused pane's follow. No view or window yet: nothing
    /// (viewDidMoveToWindow asks again).
    func followFocus() {
        guard paneFocused(), let view, let w = view.window else { return }
        let id = ObjectIdentifier(w)
        let target = XrayRefLink.decorate() && !picture ? key.flatMap(XrayRefLink.target) : nil
        if let old = Self.focusHolders[id]?.terminal, old !== self { old.view?.marks.follow = nil }
        Self.focusHolders[id] = FocusHolder(terminal: self)
        view.marks.follow = focusFollow(target, id)
    }

    /// #1330: the human's pick of remote `key`: the next attach to it starts.
    func arm(_ key: AgentSessionKey) { armed = key }

    /// #1330: remote `key` focused but not armed: nothing attached, the card with Attach.
    func hold(_ key: AgentSessionKey) {
        // #3178: .keep: a step from a local session keeps its client, as any switch does (#1790; a remote one always detaches).
        if self.key != nil { attach(nil, leave: .keep) }
        armed = nil
        if held != key { held = key }
    }

    /// #1330: the card's Attach; #3178: and Return's (AgentWindowModel.attachShown).
    func attachHeld() {
        guard let k = held else { return }
        arm(k)
        attach(k)
    }

    /// Retry or Reattach from the overlay.
    func retry() { core.retry() }

    /// Feeds everything the pump has handed over, unless the renderer is backlogged (AgentTerminalCore.drain).
    func drain(_ box: AgentTerminalInbox) { core.drain(box) }

    /// The view's grid (cols x rows, `gen` nil) or the screen's report of it (AgentTerminalCore.gridChanged).
    func gridChanged(cols: Int, rows: Int, generation gen: Int? = nil) { core.gridChanged(cols: cols, rows: rows, generation: gen) }

    func liveResizeStarted() { core.liveResizeStarted() }

    func liveResizeEnded() { core.liveResizeEnded() }

    /// The terminal became first responder in the key window: the session takes this pane's size
    /// again. A >= 1.39 client does it itself on the focus event; an older one gets the jiggle.
    func focusIn() { core.focusIn() }

    /// #896 (dch ask 1): "Sized for another window": a local session another client holds at a size other than this pane's.
    var sizedElsewhere: Bool {
        guard remoteHost == nil, phase == .live, core.child != nil, let grid, let p = sessionPty, p.clients > 1 else { return false }
        return p.cols != grid.cols || p.rows != grid.rows
    }

    /// #896: Fit here. The session takes this pane's size by the focus-in path: the jiggle makes the dch client re-send
    /// its winsize (a same-size TIOCSWINSZ sends no SIGWINCH). The chip hides until the next list says otherwise.
    func fitHere() {
        guard sizedElsewhere, let child = core.child else { return }
        sessionPty = nil
        child.redraw()
    }

    /// Raw bytes to the program (an image-only paste's ^V).
    func input(_ bytes: [UInt8]) { core.input(bytes) }

    /// #3173: AgentTerminalHostOwner's.
    func sendImage(_ image: RemoteImage.Source) { images.start(image) }
    func stopImage() -> Bool { images.stop() }
    /// #3309: AgentTerminalHostOwner's.
    func sendFiles(_ files: RemoteFiles.Source) { images.start(files) }
    /// #3280: another Mac's name as its rows show it (the window model answers).
    var macName: (String) -> String = { AgentSidebar.shortHost($0) }
    /// #3295: another Mac's newest entry in the list of hosts (the window model answers).
    var remoteEntry: @MainActor (String) -> AgentRemoteList.Host? = { _ in nil }
    /// #3346: there is none only because the window is out of sight (the window model answers); for its documents alone.
    var remoteHidden: @MainActor () -> Bool = { false }

    /// #3280: a line with something to read: it stays as long as an image's last word, and VoiceOver hears it.
    func say(_ text: String) {
        show(text, for: RemoteImageSender.wordsFor)
        announce(text)
    }

    func show(_ text: String, for time: TimeInterval = AgentTerminalController.noticeFor) {   // #1952: the command pill's "Copied" too
        notice = text
        after(time) { [weak self] in if self?.notice == text { self?.notice = nil } }
    }

    /// Hidden, deselected, switched to Transcript, closed: the client goes (SIGHUP, then SIGKILL).
    func detach() { images.drop(); farReader.cancel(); core.detach() }

    /// #1615: `s` went into a second surface: a fresh attach has dch replay the screen (AgentTerminalCore.remount).
    func remount(_ s: AgentTerminalScreen) { core.remount(s) }

    /// #1477 (11.2 "detached, last frame kept"): zoomed away, too small, over the cap of attached clients or the same
    /// session's second pane: the client goes as in a detach, the screen (its last frame) stays; the next attach
    /// replaces it with a fresh one.
    func park() {
        guard key != nil else { return }
        let kept = screen, was = key
        attach(nil, leave: .detach)
        core.screen = kept
        parked = was
    }

    /// #3308: whose screen `park` left; read only while there is one and no key.
    private var parked: AgentSessionKey?
    /// #3308: it shows the last picture of a session of another Mac that ended: no X-ray follow goes there for it.
    private var picture = false

    /// #3308: session `k` of another Mac ended: its last picture stays, with no client and nothing armed, so a new session
    /// of that name never comes into it. False: this terminal holds no picture of `k`.
    func keepPicture(of k: AgentSessionKey) -> Bool {
        guard (key ?? (screen == nil ? nil : parked)) == k, core.end(as: k) else { return false }
        images.drop()
        armed = nil
        if held != nil { held = nil }
        picture = true
        followFocus()
        return true
    }

    /// OQ-66 (operator, 2026-11-10): a program sets the clipboard (OSC 52) only while someone is looking
    /// at this session: the pane attached, the session selected, and its window on screen, not minimized
    /// and not fully covered (occlusionState has .visible). Off in Settings: never.
    func clipboardWriteAllowed() -> Bool {
        guard clipboardWrites(), phase == .live, let key, isSelected(key),
              let w = windowState(view?.window) else { return false }
        return w.onScreen && !w.miniaturized && w.occlusionVisible
    }

    // MARK: Links and find

    /// ⌘-click on a URL or an OSC 8 link: web and mail links to openURL; a text file to the Text Viewer
    /// (#1719: its disk check off main, fileCheck); #3340: a folder's window in Finder, any other file or an app only
    /// selected there;
    /// #1357: a prosper-xray link to the ref card (#3288: another Mac's session's too, by its own refs).
    func open(_ link: String) {
        if let url = URL(string: link), let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
            // #3280: localhost in a session of another Mac is that Mac's.
            guard let remoteHost else { return openURL(url) }
            // #3295: a lookup may come between: another session here by then, or none, opens nothing.
            let place = RemoteWebLink.Place(mac: macName, entry: remoteEntry, isOpen: { [weak self, was = key] in was != nil && self?.key == was })
            RemoteWebLink.open(url, on: remoteHost, at: place, openURL: openURL, say: { [weak self] in self?.say($0) })
            return
        }
        if let url = URL(string: link), url.scheme?.lowercased() == XrayRefLink.scheme {
            openRefLink(url, view?.window, key)
            return
        }
        // A remote row's paths are another machine's: never open one here, not even an absolute one (same-named local file).
        if let remoteHost { return openFar(link, on: remoteHost) }
        // #2484: the session folder first, then the session's own file refs and its transcript's latest cwd; the first
        // viewable one opens. None: a visible "Not found" in the pane's notice, never a silent no-op.
        let files = AgentTerminalFileLink.candidates(link, cwd: key.flatMap(cwd), home: homeDirectory(),
                                                     refs: AgentTerminalFileLink.filePaths(xrayRefs(self)),
                                                     transcriptCwd: key.flatMap(transcriptCwd))
        let name = OutsideText.shown(AgentTerminalFileLink.cleaned(link) ?? link, max: 80)
        fileLinkGeneration &+= 1
        let gen = fileLinkGeneration
        fileCheck { [weak self] in
            let file = files.first(where: AgentTerminalFileLink.isViewable)
            let other = file == nil ? AgentTerminalFileLink.other(files) : nil   // #3340
            // #1730: checks finish in any order; only the newest click's file (or notice) shows (read on main, in the hop).
            let show: @Sendable () -> Void = { MainActor.assumeIsolated {
                guard let self, self.fileLinkGeneration == gen else { return }
                if let file { return self.showFile(file) }
                switch other {
                case .inFinder(let it)?: self.showInFinder(it)
                case .odd?: self.show("Not a file or folder: " + name)
                case nil: self.show("Not found: " + name)
                }
            } }
            if Thread.isMainThread { show() } else { DispatchQueue.main.async(execute: show) }   // inline: rows
        }
    }

    /// #3292: a file link in a session of another Mac: read there, shown read-only here. An answer for a session no longer
    /// shown opens and says nothing.
    private func openFar(_ link: String, on host: String) {
        guard let was = key else { return }
        let files = AgentFarFiles(host: host, mac: macName(host), entry: remoteEntry, isHidden: remoteHidden) { [farFileCall] in farFileCall(was) }
        var line: String?
        farReader.open(AgentTerminalFileLink.farPath(link), clicked: AgentTerminalFileLink.cleaned(link) ?? link,
                       refs: AgentTerminalFileLink.farRefs(link, refs: AgentTerminalFileLink.filePaths(xrayRefs(self))), in: files, tell: .init(
            reading: { [weak self] text in
                if let text { self?.show(text, for: Self.farReadingFor) } else if let line, self?.notice == line { self?.notice = nil }
                line = text
            },
            failed: { [weak self] in self?.say($0) },
            show: { [weak self] in if self?.key == was { self?.showFarFile($0) } }))
    }

    /// #2484: this session's X-ray refs: the view's follow (the focused pane's) when it is this session's, else none.
    func ownRefs() -> XrayRefs? {
        guard let key, let f = view?.marks.follow, f.target == XrayRefLink.target(key) else { return nil }
        return f.state?.refs
    }

    func openFind() {
        guard screen != nil else { return }
        findOpen = true
        focusPending = false   // QA #694 INFO-2: the find field has the keys; going live takes none
        if !findText.isEmpty { search(findText) }
    }

    func search(_ text: String) {
        let needle = text.replacingOccurrences(of: "\n", with: " ")
        _ = view?.surface?.performBindingAction(needle.isEmpty ? "end_search" : "search:\(needle)")
        if needle.isEmpty { findTotal = nil; findSelected = nil }
    }

    func findNext(_ forward: Bool = true) {
        guard findOpen else { return openFind() }
        _ = view?.surface?.performBindingAction(forward ? "navigate_search:next" : "navigate_search:previous")
    }

    func closeFind(refocus: Bool = true) {
        guard findOpen else { return }
        findOpen = false
        findTotal = nil
        findSelected = nil
        _ = view?.surface?.performBindingAction("end_search")
        if refocus { focus() }
    }

    /// #895: the size a new surface is shown with: the stored one (checked and clamped by EngineSettings), else today's.
    static var fontSize: Double { EngineSettings.current.agentWindowTerminalFontSize ?? Double(12 * ThemeRuntime.scale) }

    /// #895: Command-plus (+1), Command-minus (-1), Command-0 (0, back to today's size: the key is removed). One write
    /// and one action, or nothing at a limit or with nothing to reset. "set_font_size", not "reset_font_size": Ghostty
    /// resets to its config's size, not to the size the surface was made with.
    func zoomFont(_ step: Int) {
        let range = EngineSettings.agentWindowTerminalFontRange
        let now = Self.fontSize
        if step == 0 {
            let had = EngineSettings.current.agentWindowTerminalFontSize != nil
            Preferences.agentWindowTerminalFontSize = nil   // a garbage value (read as unset) goes too
            guard had else { return }   // the surface is at today's size already
        } else {
            let next = min(max(now + Double(step.signum()), range.lowerBound), range.upperBound)
            guard next != now else { return }
            Preferences.agentWindowTerminalFontSize = next
        }
        fontAction(view, "set_font_size:\(Float(Self.fontSize))")
    }

    /// #1566 (spec 5.7, dch README v1.99.0:1527-1552): Command-K. The local clear always; then, for a live attach
    /// only, one `dch --xray <n> --clear --json` through XrayPanels.run, never a byte to the pty (dch clears its ring
    /// and mirror over the control socket). Local: <n> is the session_id of the focused pane's follow snapshot when
    /// it is this session's, else the name (dch matches a live ring's session_id first, then a name). Remote: the
    /// clear is a request on the warm host:name connection (XrayRequests; busy or a failed dial runs it cold). An
    /// ended, detached, failed or History pane, or no X-ray gate: the local clear alone.
    /// #3281: refused whole (nothing cleared, one line said) while an older dch could take a session of this Mac for it.
    func commandK() {
        let far = remoteHost.flatMap { h in key.flatMap { XrayTarget(host: h, name: $0.name) } }
        let sends = phase == .live && core.child != nil && XrayPanels.dch() != nil
        if sends, let far, let why = XrayPanels.namesakeRefusal(far) { return say(why) }
        clearAction(view)
        guard phase == .live, core.child != nil, let key, !key.name.isEmpty, !key.name.hasPrefix("-"), let dch = XrayPanels.dch() else { return }
        let target: XrayTarget
        if remoteHost != nil {
            guard let far else { return }
            target = far
        } else {
            let own = XrayTarget(name: key.name, dir: key.dir), f = view?.marks.follow
            target = XrayTarget(name: (f?.target == own ? f?.state?.corpus?.sessionID : nil) ?? key.name, dir: key.dir)
        }
        let run = XrayPanels.shared.requests.run(for: target, cold: XrayPanels.run), args = target.args("clear", dch: XrayPanels.hostVersion), env = target.env
        Task { _ = await run(dch, args, env) }
    }

    func searchTotal(_ n: Int?) { findTotal = n }
    func searchSelected(_ n: Int?) { findSelected = n }

    /// A focus asked for before the view was in a window (a toggle builds it on the next pass), or
    /// (#845) before the client was live. Dropped by an attach to another session, and (QA #694
    /// INFO-2) when the human takes the keys elsewhere first (dropPendingFocus, ⌘F).
    private(set) var focusPending = false

    func dropPendingFocus() { focusPending = false }

    /// Moves the keyboard into the terminal (⌘T, the toggle, a row click, Return or Right on a sidebar row,
    /// closing find). Only the first responder within this window: it never orders a window front or makes
    /// it key. #845: only a live client takes input; until then the keys stay where they are.
    func focus() {
        guard phase == .live || (launching != nil && launching == key), let view, view.window != nil else {   // #2058
            focusPending = true
            return
        }
        focusPending = false
        AgentsNSWindow.focus(view)
    }

    /// Paste text with the phone's rules (TerminalMath.pasteBytes): TAB, LF, CR and printable text
    /// only. Every ESC goes, so a copied ESC[201~ cannot end a bracketed paste early; other C0 and
    /// the C1 controls go too. DEL goes as well (the phone keeps it): a program reads it as Backspace.
    /// libghostty adds the bracketed-paste marks when the program set 2004.
    /// #2697: the rule is the host view's (AgentTerminalHostView.pasteText); this name forwards.
    nonisolated static func pasteText(_ s: String) -> String { AgentTerminalHostView.pasteText(s) }
}

/// OQ-66: the pane's window, read when an OSC 52 write arrives.
struct AgentTerminalWindowState: Equatable {
    /// Ordered in (closed or ordered out: false).
    var onScreen: Bool
    var miniaturized: Bool
    /// occlusionState contains .visible: some of it shows (another window, Space or a hidden app: false).
    var occlusionVisible: Bool

    init(onScreen: Bool, miniaturized: Bool, occlusionVisible: Bool) {
        self.onScreen = onScreen
        self.miniaturized = miniaturized
        self.occlusionVisible = occlusionVisible
    }

    @MainActor init(_ w: NSWindow) {
        self.init(onScreen: w.isVisible, miniaturized: w.isMiniaturized, occlusionVisible: w.occlusionState.contains(.visible))
    }
}

/// #2697 (phase 6c): Prosper's fill of ProsperTerminal's TerminalLook: its vivid colours (#1754) by its own theme's
/// appearance, or the colour lines of the user's own Ghostty config (Settings' "Terminal colours", #1456). The ghostty
/// app, its config rules and the 1x thickening are TerminalLook's; these names forward to it for the app's call sites.
@MainActor
enum AgentTerminalLook {
    static let controller: TerminalController = make()

    /// #2065: TerminalLook.backing (the backing scale the terminals were last shown in).
    static var backing: CGFloat {
        get { TerminalLook.backing }
        set { TerminalLook.backing = newValue }
    }
    static func thicken(_ backing: CGFloat) -> Bool { TerminalLook.thicken(backing) }
    static let textKeybinds = TerminalLook.textKeybinds
    static let paddingX = TerminalLook.paddingX, paddingY = TerminalLook.paddingY

    /// Prosper's look: `colours` (the user's lines; none: Prosper's vivid palette for `appearance`).
    static func look(colours: [(key: String, value: String)],
                     appearance: ThemeAppearance = ThemeStore.shared.appearance) -> TerminalLook {
        let v = vivid(appearance)
        return TerminalLook(background: v.background, foreground: v.foreground, palette: v.palette,
                            colourSpace: "display-p3", lines: colours)
    }

    /// The look a show or a retheme applies: Settings' colours and the theme's appearance as they are now.
    static func current() -> TerminalLook { look(colours: userColours()) }

    /// A ghostty app on Prosper's look, its generated config file already gone (QA #681 INFO-10).
    /// #1456: `colours` nil reads the Settings choice (and the user's file); a row hands in its own.
    static func make(colours: [(key: String, value: String)]? = nil) -> TerminalController {
        TerminalLook.make(look(colours: colours ?? userColours()))
    }

    /// #1456 (OQ-153): Settings' "Terminal colours": none for Prosper, else the colour lines kept from the user's own
    /// Ghostty config (GhosttyUserColours: colours only, checked). Read in the app at each make and refresh.
    /// QA r1418 m1: a `theme` is resolved here (user themes folder, then Ghostty.app's), never handed to libghostty;
    /// light:A,dark:B follows Prosper's own theme appearance, as the terminal does.
    static func userColours(choice: String = EngineSettings.current.agentTerminalColours,
                            files: @autoclosure () -> [URL] = GhosttyUserColours.files(
                                home: FileManager.default.homeDirectoryForCurrentUser,
                                xdgConfigHome: ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]),
                            themeDirs: @autoclosure () -> [URL] = GhosttyUserColours.themeDirs(
                                home: FileManager.default.homeDirectoryForCurrentUser,
                                xdgConfigHome: ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]),
                            appearance: @autoclosure () -> ThemeAppearance = ThemeStore.shared.appearance) -> [(key: String, value: String)] {
        choice == "ghostty" ? GhosttyUserColours.read(files(), themeDirs: themeDirs(), appearance: appearance()) : []
    }

    static var configuration: TerminalConfiguration { configuration(colours: []) }

    static func configuration(colours: [(key: String, value: String)]) -> TerminalConfiguration {
        TerminalLook.configuration(TerminalLook(lines: colours))
    }

    /// #1754 (operator: "Make the Prosper look vivid"): Prosper's terminal colours, the same for every Prosper theme of
    /// an appearance: a pure background and text pair and a saturated 16-colour palette, each of 1-15 at least 4.5:1 on
    /// its background (AgentTerminalColoursTests). A light theme keeps a light (white) background on the same principle.
    static func vivid(_ appearance: ThemeAppearance) -> (background: String, foreground: String, palette: [String]) {
        appearance == .light
            ? ("#ffffff", "#000000", ["#000000", "#c41a16", "#007a1f", "#8a5a00", "#0040dd", "#a3009f", "#006f80", "#4d4d4d",
                                      "#595959", "#d70015", "#00862b", "#9c6200", "#0050e0", "#c000c0", "#007a8a", "#262626"])
            : ("#000000", "#ffffff", ["#000000", "#ff453a", "#32d74b", "#ffd60a", "#0a84ff", "#ff4fd8", "#40d8ff", "#e6e6e6",
                                      "#767676", "#ff6961", "#5af78e", "#fff066", "#5ca8ff", "#ff77ff", "#70f0ff", "#ffffff"])
    }

    /// Prosper's palette follows its own theme's appearance, not the system's: both variants are the same.
    /// #1456: with the user's colour lines there is no theme, so Prosper's colours never cover them.
    /// #1754: drawn as Display P3 (Ghostty's window-colorspace), in the theme so "My Ghostty theme" keeps its own.
    static func theme(colours: [(key: String, value: String)] = [],
                      appearance: ThemeAppearance = ThemeStore.shared.appearance) -> TerminalTheme {
        TerminalLook.theme(look(colours: colours, appearance: appearance))
    }

    /// A theme switch (or a "Terminal colours" change) since the last attach (TerminalLook.refresh).
    static func refresh(_ c: TerminalController, colours: [(key: String, value: String)]? = nil) {
        TerminalLook.refresh(c, look(colours: colours ?? userColours()))
    }

    @discardableResult
    static func dropConfigFile(_ c: TerminalController) -> URL? { TerminalLook.dropConfigFile(c) }
}

/// #2697 (phase 6c): the host view is ProsperTerminal's; Prosper fills its hooks here, and these names keep the app's
/// call sites (owner, marks, dropModel, retheme()).
extension AgentTerminalHostView {
    /// The pane's terminal view with every Prosper hook filled: the X-ray ref marks over the grid, rows of the sidebar as
    /// drops, the Pasteboard seam, Prosper's look and font size, the Agents window's focus and chord rules, X-ray refs.
    static func make(frame: NSRect) -> AgentTerminalHostView {
        let v = AgentTerminalHostView(frame: frame, overlay: XrayGridMarksView(frame: .zero))
        v.acceptRows(.agentRow)
        v.pasteboard = { Pasteboard.general }
        v.look = { AgentTerminalLook.controller }
        v.currentLook = { AgentTerminalLook.current() }
        v.fontPoints = { AgentTerminalController.fontSize }
        v.coveredBy = { ($0 as? AgentsNSWindow)?.model?.covered == true }
        v.keysElsewhere = { ($0 as? AgentsNSWindow)?.sidebarFocused == true }
        v.takeKeys = { AgentsNSWindow.focus($0) }
        v.chordLetter = { AgentsNSWindow.chordLetter($0) }
        v.keyTyped = { XrayRecaps.shared.dismiss() }   // #1625/#1630: any keystroke into the terminal ends the recap strip
        v.refsShown = { XrayRefLink.decorate() }
        v.openRef = { XrayRefLink.openOnGrid($0 as? AgentsNSWindow, key: $1, line: $2, column: $3) }
        v.linkToken = { AgentTerminalFileLink.token(atColumn: $0, in: $1) }
        return v
    }

    var owner: AgentTerminalController? {
        get { hostOwner as? AgentTerminalController }
        set { hostOwner = newValue }
    }

    /// #1559 (X-T a): the ref marks over the grid (XrayGridMarks.swift). Every app view is made by make(frame:).
    var marks: XrayGridMarksView { overlay as! XrayGridMarksView }

    /// #1492: the window model and pane this terminal is drawn in (AgentPaneArea's environment); nil outside a pane.
    var dropModel: AgentWindowModel? {
        get { dropTarget as? AgentWindowModel }
        set { dropTarget = newValue }
    }

    /// #891: from updateNSView, at the theme store's generation.
    func retheme() { retheme(ThemeStore.shared.generation) }
}

/// #2697: what the host view calls on its pane's controller.
extension AgentTerminalController: AgentTerminalHostOwner {}

/// #2697: the window model takes a sidebar row dropped on a terminal.
extension AgentWindowModel: AgentTerminalRowDrop {}

/// #2697: the X-ray ref marks are the host view's overlay.
extension XrayGridMarksView: AgentTerminalHostOverlay {
    func attach(to host: AgentTerminalHostView) { self.host = host }

    /// #1701: a Command-down on a mark pins its card.
    func pin(at p: CGPoint) -> Bool {
        guard let k = mark(at: p)?.key else { return false }
        return hover.click(k)
    }
}

// MARK: - SwiftUI

struct AgentTerminalRepresentable: NSViewRepresentable {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let controller: AgentTerminalController
    let screen: AgentTerminalScreen?
    @Environment(\.agentPaneKept) private var kept   // #2124 (QA n1): read here so a change updates the slot

    func makeNSView(context: Context) -> AgentTerminalHostSlot {
        let slot = AgentTerminalHostSlot(frame: .zero)
        updateNSView(slot, context: context)
        return slot
    }

    func updateNSView(_ slot: AgentTerminalHostSlot, context: Context) {
        let v = Self.mount(controller, in: slot)
        v.dropModel = context.environment.agentPaneModel   // #1492
        v.dropPane = context.environment.agentPaneID
        v.show(screen as? AgentGhosttyScreen)
        v.retheme()   // #891: no rebuild on a theme change: the live surface re-themes here
        // #2124 (QA n1): kept mounted while too small: AppKit-hidden, the keys handed to the focused pane's terminal
        slot.keep(hidden: kept, focused: kept ? context.environment.agentPaneModel?.focusedRuntime?.terminal?.view : nil)
    }

    /// The controller's host view into the pane's slot. #1917: owner and view are set before the hold, so a fresh view
    /// (a switch to a session the pane had not kept, #1782) finds its controller in viewDidMoveToWindow and takes the
    /// focused pane's X-ray follow (marks, Cmd-click); set after it, that call found no owner and the view had none.
    static func mount(_ controller: AgentTerminalController, in slot: AgentTerminalHostSlot) -> AgentTerminalHostView {
        let v = controller.hostView()
        v.owner = controller
        controller.view = v
        slot.hold(v)
        return v
    }
}

/// The Terminal mode's pane: the terminal to the window's bottom, with the state over it (never
/// beside or under it, so its frame changes only with the window or the mode).
struct AgentTerminalPane: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var controller: AgentTerminalController
    let open: () -> Void

    var body: some View {
        AgentTerminalRepresentable(controller: controller, screen: controller.screen)
            .background(Neon.bgBottom)
            .overlay {
                if !controller.revealed || controller.screen == nil {
                    ZStack {   // #2142: a quick shell's loader over the cover until its first bytes
                        Neon.bgBottom
                        if controller.loading != nil { ProsperTraceLoader().frame(width: sz(56), height: sz(56)) }
                    }
                    .allowsHitTesting(false)
                }
            }
            .overlay { card }
            .overlay(alignment: .topTrailing) {
                VStack(alignment: .trailing, spacing: sz(6)) {
                    if controller.findOpen { AgentTerminalFindBar(controller: controller) }
                    if controller.sizedElsewhere {   // #896 (dch ask 1)
                        HStack(spacing: sz(6)) {
                            Text(AgentTerminalController.sizedElsewhereText).foregroundStyle(Neon.textSecondary)
                            Button("Fit here") { controller.fitHere() }.buttonStyle(.plain).foregroundStyle(Neon.blue)
                                .help("Resize the session to this pane")
                        }
                        .font(Neon.font(10.5, weight: .medium))
                        .padding(.horizontal, sz(8)).padding(.vertical, sz(3))
                        .background(Capsule().fill(Neon.card))
                    }
                    if let n = controller.notice { notice(n) }
                    if let n = controller.imageLine { notice(n) }   // #3173
                }
                .padding(sz(8))
            }
    }

    /// A quiet line over the grid; it takes no click. A long one wraps (#3173), one line looks like a capsule.
    private func notice(_ text: String) -> some View {
        Text(text).font(Neon.font(10.5, weight: .medium)).foregroundStyle(Neon.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, sz(8)).padding(.vertical, sz(3))
            .background(RoundedRectangle(cornerRadius: sz(9)).fill(Neon.card))
            .allowsHitTesting(false)
    }

    /// Why nothing is attached, with the way out. (A held row never gets here: it shows Transcript.)
    @ViewBuilder var card: some View {
        switch controller.phase {
        case .idle where controller.held != nil:
            AgentTerminalCard(icon: "desktopcomputer", text: AgentTerminalController.heldText) {
                AgentPillButton(title: "Attach", icon: "arrow.right.circle", tint: Neon.blue, key: "↩") { controller.attachHeld() }
            }
        case .idle, .attaching, .live:
            EmptyView()
        case .ended:
            AgentTerminalCard(icon: "stop.circle", text: "Session ended")
        case .detached(let why):
            AgentTerminalCard(icon: "rectangle.portrait.and.arrow.right", text: why) {
                // #902 (R6.11, 9.3): a remote exit 5 (taken by another device) is the one remote .detached: Take back
                AgentPillButton(title: controller.remoteHost != nil ? "Take back" : "Reattach", icon: "arrow.clockwise",
                                tint: Neon.blue) { controller.retry() }
            }
        case .failed(let why) where controller.remoteHost != nil:
            // #896: a lost link retries by itself a few times (the card says so); Reconnect is now. No Open in terminal:
            // there is no local session.
            AgentTerminalCard(icon: "exclamationmark.triangle.fill", text: controller.reconnecting ? why + ". Reconnecting…" : why) {
                AgentPillButton(title: "Reconnect", icon: "arrow.clockwise", tint: Neon.blue) { controller.retry() }
            }
        case .failed(let why):
            AgentTerminalCard(icon: "exclamationmark.triangle.fill", text: why) {
                AgentPillButton(title: "Retry", icon: "arrow.clockwise", tint: Neon.blue) { controller.retry() }
                OpenInTerminalButton(action: open, compact: true)
            }
        }
    }
}

struct AgentTerminalCard<Buttons: View>: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    let icon: String
    let text: String
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(spacing: sz(10)) {
            Image(systemName: icon).font(Neon.font(20)).foregroundStyle(Neon.textSecondary)
            Text(text).font(Neon.font(12.5, weight: .medium)).foregroundStyle(Neon.textPrimary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: sz(8)) { buttons }
        }
        .padding(sz(18))
        .background(RoundedRectangle(cornerRadius: sz(10)).fill(Neon.card))
        .overlay(RoundedRectangle(cornerRadius: sz(10)).stroke(Neon.stroke, lineWidth: 1))
    }
}

extension AgentTerminalCard where Buttons == EmptyView {
    init(icon: String, text: String) { self.init(icon: icon, text: text) { EmptyView() } }
}

/// ⌘F: the needle, the match count, previous / next (⇧⌘G / ⌘G, Return) and close (Esc).
struct AgentTerminalFindBar: View {
    @ObservedObject var liveTheme = ThemeStore.shared   // #891: re-themes in place (Themed keepsViews)
    @ObservedObject var controller: AgentTerminalController
    static let placeholder = "Find"

    var count: String {
        guard !controller.findText.isEmpty, let total = controller.findTotal else { return " " }
        guard total > 0 else { return "No matches" }
        return controller.findSelected.map { "\($0 + 1) of \(total)" } ?? "\(total)"
    }

    var body: some View {
        HStack(spacing: sz(6)) {
            Image(systemName: "magnifyingglass").font(Neon.font(10.5)).foregroundStyle(Neon.textSecondary)
            // #1450: our own field (a SwiftUI TextField could keep the last UI scale's height).
            ScaledTextField(placeholder: Self.placeholder, text: $controller.findText, onSubmit: { controller.findNext() },
                            fontSize: 11.5, plain: true, focusOnAppear: true, onCancel: { controller.closeFind() })
                .frame(width: sz(160))
                .accessibilityLabel("Find")
                .onChange(of: controller.findText) { _, t in controller.search(t) }
            ZStack(alignment: .trailing) {   // the widest count's slot, so a count never moves the buttons
                Text("No matches").hidden()
                Text(count).foregroundStyle(Neon.textSecondary)
            }
            .font(Neon.font(10.5).monospacedDigit()).fixedSize()
            Button { controller.findNext(false) } label: { Image(systemName: "chevron.up") }
                .help("Previous (⇧⌘G)").accessibilityLabel("Previous match")   // QA #681 INFO-7: not "Go Up"
            Button { controller.findNext() } label: { Image(systemName: "chevron.down") }
                .help("Next (⌘G)").accessibilityLabel("Next match")
            Button { controller.closeFind() } label: { Image(systemName: "xmark") }
                .help("Close (Esc)").accessibilityLabel("Close find")
        }
        .buttonStyle(.plain).font(Neon.font(10.5, weight: .semibold)).foregroundStyle(Neon.textPrimary)
        .padding(.horizontal, sz(8)).padding(.vertical, sz(5))
        .background(RoundedRectangle(cornerRadius: sz(7)).fill(Neon.card))
        .overlay(RoundedRectangle(cornerRadius: sz(7)).stroke(Neon.stroke, lineWidth: 1))
    }
}
