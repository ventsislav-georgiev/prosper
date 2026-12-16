import AppKit
import ProsperDCH
import ProsperEngineKernel
import GhosttyKit   // #2482: ghostty_surface_read_text for the one-read viewport (readViewport)
import GhosttyTerminal
import os
import SwiftUI
import UniformTypeIdentifiers

// #822 P1: the Agent Sessions window's live terminal. Prosper runs the same dch client
// Ghostty runs (`dch -E -a <name>`) in its own pty (PtyChild) and draws it with libghostty
// (GhosttyTerminal's AppTerminalView over the host-managed InMemoryTerminalSession). The
// renderer sits behind AgentTerminalScreen so SwiftTerm (plan B) can replace it. One
// controller per detail pane (no window-wide singleton), so a split pane hosts its own.

// MARK: - Seams

/// What the controller runs: a PtyChild in the app; tests hand in /bin/cat or a fake.
protocol AgentTerminalChild: AnyObject, Sendable {
    func run()
    func write(_ bytes: [UInt8])
    func resize(cols: Int, rows: Int)
    func redraw()
    func terminate()
    /// #1793: the spawned client's pid; nil for a fake that has none (then no `--passive` runs).
    var clientPid: pid_t? { get }
}

extension AgentTerminalChild {
    var clientPid: pid_t? { nil }
}

extension PtyChild: AgentTerminalChild {}

/// One attach's command line.
struct AgentTerminalSpawn: Equatable {
    let exe: String
    let args: [String]
    let env: [String: String]
    let cols: Int
    let rows: Int

    /// `-E -a <name>`: attach only (never create or resurrect), no detach key. The key's dir always
    /// goes in DCH_SOCKET_DIR, so an isolated session is never confused with a same-named default one.
    static func local(_ key: AgentSessionKey, cols: Int, rows: Int, dch: String = DchCommand.dchPath,
                      env: [String: String] = DchCommand.childEnv()) -> AgentTerminalSpawn {
        var env = env
        env["DCH_SOCKET_DIR"] = key.dir
        return AgentTerminalSpawn(exe: dch, args: ["-E", "-a", key.name], env: env, cols: cols, rows: rows)
    }

    /// #836: a remote session's terminal key: its host behind "@" in the dir slot (AgentPaneLayout.resolve's own form),
    /// never an absolute path, so no local socket dir can be one.
    static func remoteKey(host: String, name: String) -> AgentSessionKey { AgentSessionKey(dir: "@" + host, name: name) }

    /// The host of a remote key; nil for a local one.
    static func remoteHost(_ key: AgentSessionKey) -> String? { key.dir.hasPrefix("@") ? String(key.dir.dropFirst()) : nil }

    /// #836 (b): `-E --host <host> -a <name>`: attach only, no detach key, on that host (dch's README "Remote hosts" at
    /// v1.74.0: `--host` is the unambiguous form; `-a host:name` would attach a local session of that exact name).
    /// No DCH_SOCKET_DIR: no local socket is involved.
    static func remote(host: String, name: String, cols: Int, rows: Int, dch: String = DchCommand.dchPath,
                       env: [String: String] = DchCommand.childEnv()) -> AgentTerminalSpawn {
        AgentTerminalSpawn(exe: dch, args: ["-E", "--host", host, "-a", name], env: env, cols: cols, rows: rows)
    }

    /// The attach for `key`: remote for a remote key, else local.
    static func attach(_ key: AgentSessionKey, cols: Int, rows: Int, dch: String = DchCommand.dchPath,
                       env: [String: String] = DchCommand.childEnv()) -> AgentTerminalSpawn {
        if let h = remoteHost(key) { return remote(host: h, name: key.name, cols: cols, rows: rows, dch: dch, env: env) }
        return local(key, cols: cols, rows: rows, dch: dch, env: env)
    }

    /// #2494: the window's attach through the session backend: a local key with a dch shim set is the shim's
    /// `attach NAME` (attach only, on this pty, DCH_SOCKET_DIR = the key's dir); else `attach` above, dch's argv.
    /// A remote key is dch's own feature (`--host`), so it always runs dch.
    static func backendAttach(_ key: AgentSessionKey, cols: Int, rows: Int, shim: DchShimBackend? = SessionBackends.shim) -> AgentTerminalSpawn {
        guard remoteHost(key) == nil, let shim else { return attach(key, cols: cols, rows: rows) }
        let s = shim.attach(key, create: nil, force: false, scrollback: nil)
        return AgentTerminalSpawn(exe: s.path, args: s.args, env: s.env, cols: cols, rows: rows)
    }

    /// `--scrollback n` after the attach arguments (nil: unchanged). dch >= 1.40.0 then sends up to n rows
    /// of history before the screen; an older master ignores it without a word, an older client would not know it.
    /// #2494: a dch shim's `attach` (interface 1.0 has no scrollback) is never given it; dch's argv starts with "-E".
    func scrollback(_ n: Int?) -> AgentTerminalSpawn {
        guard let n, args.first != "attach" else { return self }
        return AgentTerminalSpawn(exe: exe, args: args + ["--scrollback", String(n)], env: env, cols: cols, rows: rows)
    }
}

/// The child's callbacks; both run on its pump thread.
struct AgentTerminalIO: Sendable {
    let output: @Sendable ([UInt8]) -> Void
    let exit: @Sendable (Int32) -> Void
}

/// The renderer's callbacks. Any thread: libghostty calls write off main.
struct AgentTerminalScreenEvents: Sendable {
    let write: @Sendable (Data) -> Void
    /// The grid the renderer now parses at; the client starts once it is the view's.
    let resize: @Sendable (_ cols: Int, _ rows: Int) -> Void
    let backlog: @Sendable (Bool) -> Void
}

/// The renderer seam (libghostty today, SwiftTerm as plan B): bytes in, one screen per attach.
@MainActor
protocol AgentTerminalScreen: AnyObject {
    func feed(_ bytes: [UInt8])
}

/// libghostty's host-managed backend. Its parser runs on its own queue; past 4 MiB unparsed it
/// reports a backlog and the controller stops draining until it falls to 1 MiB.
@MainActor
final class AgentGhosttyScreen: AgentTerminalScreen {
    let session: InMemoryTerminalSession
    /// #1615: the surfaces this screen went into. A second is a fresh, empty grid on a session the first one parsed.
    var mounts = 0

    init(_ events: AgentTerminalScreenEvents) {
        session = InMemoryTerminalSession(write: events.write,
                                          resize: { events.resize(Int($0.columns), Int($0.rows)) })
        session.setOutputBacklogHandler(highWater: 4 << 20, lowWater: 1 << 20, events.backlog)
    }

    func feed(_ bytes: [UInt8]) { session.receive(Data(bytes)) }
}

// MARK: - Output and input plumbing

/// The pump-to-main hand-off: the pump appends, main drains everything at once with at most one
/// drain block in flight. Past `cap` unfed bytes the pump waits, so the pty stops being read, the
/// dch client blocks and the master (OUT_CAP) is the bound. `close` wakes a waiting pump for good.
/// #2362 (stalls R3): at most one drain per `frame` while output streams. A burst after a quiet frame drains at
/// once; one inside the frame of the last take waits out the rest of it (`delay`), and what arrives meanwhile joins it.
final class AgentTerminalInbox: @unchecked Sendable {
    static let cap = 1 << 20
    /// One display frame at 60 Hz.
    static let displayFrame: TimeInterval = 1.0 / 60
    private let cond = NSCondition()
    private var buffer: [UInt8] = []
    private var scheduled = false
    private var closed = false
    private let frameNs: UInt64
    private let now: @Sendable () -> UInt64
    /// When a take last handed bytes to main (`now` ns); nil: never.
    private var lastTake: UInt64?

    init(frame: TimeInterval = AgentTerminalInbox.displayFrame, now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        frameNs = frame > 0 && frame.isFinite ? UInt64((min(frame, 60) * 1e9).rounded()) : 0
        self.now = now
    }

    /// How long the drain a put just scheduled waits: 0 unless the last take is under a frame old.
    func delay() -> TimeInterval {
        cond.lock()
        defer { cond.unlock() }
        guard let last = lastTake else { return 0 }
        let t = now()
        let elapsed = t >= last ? t - last : 0
        return elapsed >= frameNs ? 0 : Double(frameNs - elapsed) / 1e9
    }

    /// True when the caller must schedule a drain (none in flight).
    func put(_ bytes: [UInt8]) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        while !closed, buffer.count >= Self.cap { cond.wait() }
        guard !closed else { return false }
        buffer += bytes
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    func take() -> [UInt8] {
        cond.lock()
        defer { cond.unlock() }
        let out = buffer
        buffer = []
        scheduled = false
        if !out.isEmpty { lastTake = now() }
        cond.broadcast()
        return out
    }

    /// The drain left the bytes (the renderer is backlogged); the next put or the backlog's end drains.
    func unschedule() { cond.withLock { scheduled = false } }

    func close() {
        cond.lock()
        closed = true
        buffer = []
        cond.broadcast()
        cond.unlock()
    }

    var count: Int { cond.withLock { buffer.count } }
}

/// The pty write path. libghostty's write callback arrives off main and paste arrives on main, so
/// every write goes through one serial queue (PtyChild.write itself is unlocked).
final class AgentTerminalWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: AgentTerminalChild?
    private let queue = DispatchQueue(label: "eu.illegible.prosper.agent-terminal.write")

    var child: AgentTerminalChild? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// #2058: keys typed into a starting session's pane before its client exists; nil: not holding. Queue-only.
    private var held: [UInt8]?
    /// shortcut: a start that takes longer than 64 KiB of typing drops the rest; upgrade if a start ever waits that long.
    static let heldCap = 64 * 1024

    func send(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        queue.async {
            guard var h = self.held else { self.child?.write(bytes); return }
            h += bytes.prefix(max(0, Self.heldCap - h.count))
            self.held = h
        }
    }

    /// #2058: from now every send waits (in order) until `release()`.
    func hold() { queue.async { if self.held == nil { self.held = [] } } }

    /// #2058: the held keys to the child, in order, before any later send.
    func release() {
        queue.async {
            guard let h = self.held else { return }
            self.held = nil
            if !h.isEmpty { self.child?.write(h) }
        }
    }

    /// Waits for every queued write (tests).
    func flush() { queue.sync {} }
}

// MARK: - The controller

/// One pane's terminal: attach conditions come from the window model (`attach`), the grid size
/// from the view (`gridChanged`). Never spawns anything under XCTest unless a test hands in `spawn`.
@MainActor
final class AgentTerminalController: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// A fresh screen; the client starts once the grid size is known.
        case attaching
        case live
        /// The session is gone.
        case ended
        /// The client left while the session lives on (a detach-all, the master's OUT_CAP drop).
        case detached(String)
        case failed(String)
    }

    @Published private(set) var phase = Phase.idle {
        didSet {   // #2662: a live pane hears an extension client's let-go (extensionLetGo)
            guard phase == .live else { return }
            _ = Self.letGoObserver
            Self.shownLive.add(self)
        }
    }
    /// The current attach's screen; nil while nothing is attached.
    @Published private(set) var screen: AgentTerminalScreen?
    /// False from an attach until its first bytes are fed (or `revealAfter`): the pane shows only
    /// the background meanwhile, never a half-drawn frame.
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
    /// The find bar (⌘F).
    @Published private(set) var findOpen = false
    @Published var findText = ""
    @Published private(set) var findTotal: Int?
    @Published private(set) var findSelected: Int?

    private(set) var key: AgentSessionKey?
    /// #2058: a session the window is starting: its pane shows blank and takes keys at once; no client until `launched`.
    private(set) var launching: AgentSessionKey?
    /// #836: the attached session is on another machine.
    var remoteHost: String? { key.flatMap(AgentTerminalSpawn.remoteHost) }
    /// #1330 (R836-q1): a remote attach takes the session from the device holding it (dch exit 5 there), so one starts
    /// only for the key the human armed (a click, a key, Attach); Reconnect is retry() on it. Any other attach or a
    /// detach (hide, the row gone, the New session form) drops it.
    private(set) var armed: AgentSessionKey?
    /// #1330: a remote session shown but not attached: its card offers Attach.
    @Published private(set) var held: AgentSessionKey?
    static let heldText = "Attaching takes this session over from the other device using it"
    /// The view's grid, and the size the pty last got.
    private(set) var grid: (cols: Int, rows: Int)?
    private(set) var sentSize: (cols: Int, rows: Int)?
    /// The grid the current screen last reported from its parser (libghostty's IO thread runs the
    /// resize just after it reports). The client starts only once this equals `grid`, so dch's attach
    /// replay is parsed at the size it was drawn for.
    private(set) var screenGrid: (cols: Int, rows: Int)?
    /// `screenWait` ran out on this screen: start at the view's grid without its report.
    private var screenWaitOver = false
    private var child: AgentTerminalChild?
    private var inbox: AgentTerminalInbox?
    /// #1782: one per attach, so a kept screen's late writes (a query's answer) never reach the shown session's client.
    private(set) var writer = AgentTerminalWriter()
    /// One automatic reattach per attach (an exit 0 while the session is live).
    private var reattached = false
    /// #896 (dch ask 4): automatic reconnects of a remote attach since the human's last pick or Reconnect, or since an
    /// attach that settled; at most `reconnectBackoff.count`.
    private var reconnects = 0
    /// #896: a reconnect is scheduled (the card says so).
    @Published private(set) var reconnecting = false
    /// #896 (dch ask 1): the session's pty size and attached clients from the store's `--ls-json`; the window model feeds it.
    @Published var sessionPty: AgentSessionPty?
    private(set) var generation = 0
    /// #1782: the attach generation the current screen began at: its resize and backlog events carry it (a kept screen
    /// shown again keeps its own while `generation` moves on and drops the timers of the attach before).
    private var screenGeneration = 0
    private var resizeGeneration = 0
    private var backlogged = false
    /// The view is in a live resize: the size goes out once, at its end.
    var liveResizing = false
    /// The dch client re-sends its size on focus-in itself (DEC 1004, dch >= 1.39.0); older clients
    /// need the rows-1 jiggle. Off until the client's version is known.
    private(set) var focusJiggle = false
    /// This attach's client version: probed (`versionKnown`, the answer may be nil) or not yet.
    private var version: [Int]?
    private var versionKnown = false
    /// A byte of this attach reached the screen (no quiet-attach redraw then).
    private var fed = false
    weak var view: AgentTerminalHostView?

    static let resizeDebounce: TimeInterval = 0.15
    static let revealAfter: TimeInterval = 0.3
    /// #2142: under the loader the reveal waits for the first bytes (a shell prompts at once); this caps a quiet one.
    static let loadingRevealAfter: TimeInterval = 2
    nonisolated static let fadeFor: CFTimeInterval = 0.15
    /// The longest the client waits for the screen to report the view's grid; then it starts anyway.
    static let screenWait: TimeInterval = 0.5
    static let noticeFor: TimeInterval = 2
    static let focusResizeDch = [1, 39, 0]
    /// `dch -a <name> --scrollback N`: client flag and master side since dch 1.40.0 (one commit).
    static let scrollbackDch = [1, 40, 0]
    static let scrollbackRows = 2000
    /// An attach that fed no byte by then gets one redraw (a quiet program repaints).
    static let quietRedrawAfter: TimeInterval = 0.7
    /// #896 (dch ask 4): the delays before each automatic reconnect after a lost link; past the last, the card's Reconnect.
    static let reconnectBackoff: [TimeInterval] = [1, 2, 4, 8, 16]
    /// #896: a remote attach that stays up this long starts the backoff over.
    static let reconnectSettled: TimeInterval = 30
    static let sizedElsewhereText = "Sized for another window"
    /// #1782 (operator 2026-11-20, "Keep last 4 attached"): the sessions a pane keeps attached, the shown one included, so
    /// a switch back swaps the surface in with no new client and no replay. The one cap for the whole feature.
    static let keptSessions = 4
    /// #1793: dch 1.130.0's `--passive|--active`, DchCommand.passiveDch (#2642 2c: moved there; this name forwards).
    nonisolated static let passiveDch = DchCommand.passiveDch

    // Seams.
    /// #1782: rows that test one attach at a time set 0 or 1 (every switch detaches, as before).
    var keptCap = AgentTerminalController.keptSessions
    /// #1790: every terminal of this one's window (the model wires it): `keptCap` counts their kept clients together.
    var keptPeers: (() -> [AgentTerminalController])?
    /// #1793: one short `dch --passive|--active` per keep or restore, run in order on a utility queue, never on main and
    /// never awaited; never under XCTest (rows record it here). #1799: the second argument gets dch's exit status off main
    /// (nil: timed out).
    var passiveToggle: (AgentTerminalSpawn, @escaping @Sendable (Int32?) -> Void) -> Void = AgentTerminalController.runPassiveToggle
    /// #2495: the dch shim a kept pane goes passive through (`passive|active NAME --pid PID` when its `info` lists both;
    /// else nothing runs and the pane detaches on switch as with an old dch); nil: dch's version gate.
    var passiveShim: () -> DchShimBackend? = { SessionBackends.shim }
    var spawn: (AgentTerminalSpawn, AgentTerminalIO) throws -> AgentTerminalChild = AgentTerminalController.realSpawn
    var makeScreen: (AgentTerminalScreenEvents) -> AgentTerminalScreen = { AgentGhosttyScreen($0) }
    var request: (AgentSessionKey, Int, Int) -> AgentTerminalSpawn = { AgentTerminalSpawn.backendAttach($0, cols: $1, rows: $2) }
    /// The store still lists the session (an exit 0 then means it was detached, not ended).
    var isLive: (AgentSessionKey) -> Bool = { _ in false }
    var after: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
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
    /// #1719: where a file link's disk check runs: off main, so a stat that blocks (a first look into a TCC-guarded
    /// folder waits for the consent answer, an iCloud folder for its download) holds a utility thread, never the UI.
    /// Rows run it inline.
    var fileCheck: (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .userInitiated).async(execute: $0) }
    /// #1730: bumped by every file-link open(); a check that finishes after a newer click shows nothing.
    private var fileLinkGeneration = 0
    /// #1357 (P9): a prosper-xray link (OSC 8) to the window's ref card, the key checked against this session's refs.
    var openRefLink: @MainActor (URL, NSWindow?, AgentSessionKey?) -> Void = {
        XrayRefLink.openTerminalLink($0, $1 as? AgentsNSWindow, key: $2)
    }
    /// The client binary's version, probed off main (cached per path and mtime). Nil under XCTest: the
    /// probe runs before the spawn now, and a row never runs a real `dch --version`.
    var clientVersion: @Sendable (String) -> [Int]? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion($0) : nil
    }
    /// #2170: that probe's cached answer, read on main without a child (a stat, as dchPath's own); a hit starts the
    /// attach without the probe's round trip. Nil under XCTest and on a miss (then the probe runs).
    var knownVersion: (String) -> [Int]? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.cachedVersion($0) : nil
    }
    /// Where that probe runs: off main in the app (a cache miss runs `dch --version`, up to 4 s); under
    /// XCTest on main at once, so a fake's answer is in before the grid. A row that wants it late sets this.
    var probeOffMain = NSClassFromString("XCTestCase") == nil
    /// QA #681 INFO-4: the session's socket is on disk. dch's master unlinks it at exit (atexit(unlink_socket), master.c:4234 at dch v1.49.0, :4333 at v1.58.0, the bundled tag)
    /// before its clients read EOF, so an exit 0 with the socket gone is an end even while the store (polled
    /// about once a second) still lists the session.
    var socketExists: (AgentSessionKey) -> Bool = {
        FileManager.default.fileExists(atPath: ($0.dir as NSString).appendingPathComponent($0.name + ".sock"))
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

    enum SpawnError: Error, CustomStringConvertible {
        case underTests
        var description: String { "no real dch under XCTest" }
    }

    nonisolated static func realSpawn(_ r: AgentTerminalSpawn, _ io: AgentTerminalIO) throws -> AgentTerminalChild {
        // Tests never run a real dch: a test that wants a pty hands in its own spawn.
        guard NSClassFromString("XCTestCase") == nil else { throw SpawnError.underTests }
        return try PtyChild(exe: r.exe, args: r.args, env: r.env, cols: r.cols, rows: r.rows,
                            onOutput: io.output, onExit: io.exit)
    }

    /// #1790: what attach(nil) does with the clients. end: the shown and every kept one end (the window torn down, the
    /// pane gone). detach: the shown one detaches, the kept stay (the form, History, a row not live, park, a remote hold).
    /// keep: the shown one is kept too (the window hidden or occluded, an unfocused pane's switch).
    enum Leave { case end, detach, keep }

    /// Attach to `key`, or detach (nil). The window model calls this from follow(): visible, a live
    /// session selected, and its mode Terminal. The same key again changes nothing.
    func attach(_ key: AgentSessionKey?, leave: Leave = .end) {
        defer { followFocus() }   // #1559: the same key too (another pane's focus may have come back to this one)
        if key == nil, leave == .end { dropKept() }   // #1790: before the guard: a hidden window's are kept with no key
        if held != nil { held = nil }
        if key != armed { armed = nil }
        if key != launching { launching = nil }
        guard key != self.key else { return }
        focusPending = false   // #845: a focus asked for on another session never lands on this one
        // #1782: a kept session comes back as it was; the one shown now is kept if it can be, else detached as before.
        let back = key.flatMap { k in kept.firstIndex { $0.key == k } }.map { kept.remove(at: $0) }
        if key != nil || leave == .keep, keptCap > 1 { keepShown() } else { detach() }
        self.key = key
        reattached = false
        reconnects = 0
        sessionPty = nil   // #896: the last session's size never shows on this one
        closeFind(refocus: false)   // QA #694 INFO-1: the find bar goes with the session, the keys stay put
        guard let key else { phase = .idle; return }
        if let back { return restore(back) }
        Self.dropKept(key, except: self)   // #1477: one client per session: another pane's kept one goes first
        begin()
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
        launching = k
        attach(k, leave: .detach)
        revealed = true
        writer.hold()
    }

    /// #2058: dch started the session: its client may attach now.
    func launched(_ k: AgentSessionKey) {
        guard launching == k else { return }
        launching = nil
        start()
    }

    // MARK: #1782 kept sessions

    /// A session attached but not shown: its client, inbox, screen and host view (libghostty's surface lives in the
    /// view, out of any window: no display link, no frames, no resize). Its bytes wait in the inbox unparsed.
    private struct Kept {
        let key: AgentSessionKey
        let child: AgentTerminalChild
        let inbox: AgentTerminalInbox
        let writer: AgentTerminalWriter
        let screen: AgentTerminalScreen
        let view: AgentTerminalHostView?
        let screenGeneration: Int
        let grid: (cols: Int, rows: Int)?
        let sentSize: (cols: Int, rows: Int)?
        let version: [Int]?
        let focusJiggle: Bool
        let fed: Bool
        /// #1790: when it was kept (keptTick): the oldest across the window's panes ends first.
        let at: Int
    }
    /// Oldest first; at most `keptCap` - 1 (the shown one is the cap's last).
    private var kept: [Kept] = []
    var keptKeys: [AgentSessionKey] { kept.map(\.key) }
    /// The bytes the kept sessions hold unparsed (each inbox stops its pump at AgentTerminalInbox.cap).
    var keptInboxBytes: Int { kept.reduce(0) { $0 + $1.inbox.count } }
    /// Main-thread drains that reached a kept inbox: one per keep at most (the inbox stays scheduled, so no more hops).
    private(set) var keptDrains = 0
    /// #2362: the inbox's coalescing window (a test widens it to hold a drain back for sure).
    var drainFrame = AgentTerminalInbox.displayFrame
    /// #1793: the `dch --passive|--active` processes asked for (at most one per keep or restore; none below dch 1.130.0).
    private(set) var passiveToggles = 0
    private static var keptTick = 0
    /// The view the pane shows: this attach's. A kept session brings its own back, surface and all.
    private var host: AgentTerminalHostView?
    /// Controllers holding kept sessions (a session kept in one pane goes when another pane attaches it).
    private static let keepers = NSHashTable<AgentTerminalController>.weakObjects()

    /// The view for the pane (AgentTerminalHostSlot): made once per attach that needs a fresh surface.
    func hostView() -> AgentTerminalHostView {
        if let host { return host }
        let v = AgentTerminalHostView(frame: .zero)
        host = v
        return v
    }

    /// The shown attach goes into `kept` when it is a live local client (a remote one would hold the other device's
    /// session); otherwise it detaches. Past `keptCap` attached the oldest kept client ends (exactly one per switch).
    private func keepShown() {
        guard let key, remoteHost == nil, phase == .live, let child, let inbox, let screen else { return detach() }
        generation += 1   // this attach's timers end here
        reconnecting = false
        host?.marks.follow = nil   // #1559: the X-ray follow is the shown session's only
        host?.owner = nil   // no clipboard, link, grid or focus call from a kept surface reaches the controller
        kept.append(Kept(key: key, child: child, inbox: inbox, writer: writer, screen: screen, view: host,
                         screenGeneration: screenGeneration, grid: grid, sentSize: sentSize, version: version,
                         focusJiggle: focusJiggle, fed: fed, at: Self.keptTick))
        setPassive(true, key: key, child: child, version: version)
        Self.keptTick += 1
        Self.keepers.add(self)
        writer = AgentTerminalWriter()   // #1889: the kept entry owns the old one; a later detach() must never unwire it
        self.child = nil
        self.inbox = nil
        self.screen = nil
        if view === host { view = nil }   // a view the controller does not own (rows hand one in) stays
        host = nil
        sentSize = nil
        screenGeneration = 0
        phase = .idle
        // #1790: one cap for the window (operator: shown + 3 kept): the oldest kept client of any of its panes ends first.
        var peers = keptPeers?() ?? []
        if !peers.contains(where: { $0 === self }) { peers.append(self) }
        while peers.reduce(0, { $0 + $1.kept.count }) > keptCap - 1,
              let c = peers.filter({ !$0.kept.isEmpty }).min(by: { $0.kept[0].at < $1.kept[0].at }) {
            c.release(c.kept.removeFirst(), exited: false)
        }
    }

    /// A kept session shown again: its screen, client and surface as they were, then what arrived meanwhile.
    private func restore(_ k: Kept) {
        if k.writer.child !== k.child {   // #1889: the screen's keys go to this writer only; unwired they vanish
            Self.log.notice("restore \(k.key.name, privacy: .public) pid \(k.child.clientPid ?? -1, privacy: .public): its writer has no client, keys are dropped")
        }
        setPassive(false, key: k.key, child: k.child, version: k.version)   // #1793/#1803/#1806: focus-in once --active exits 0
        generation += 1   // the timers of the attach before end
        screenGeneration = k.screenGeneration
        child = k.child
        inbox = k.inbox
        writer = k.writer
        screen = k.screen
        host = k.view
        k.view?.owner = self
        if let v = k.view { view = v }
        grid = k.grid
        sentSize = k.sentSize
        version = k.version
        versionKnown = true
        focusJiggle = k.focusJiggle
        fed = k.fed
        backlogged = false
        screenWaitOver = true
        reconnecting = false
        phase = .live
        revealed = true
        drain(k.inbox)
    }

    /// #1793: a kept client goes passive, a restored one active again, when its client is dch >= 1.130.0 (the version
    /// probed for this attach; unknown or older: nothing runs, as before). #1799: dch takes the size of an active client
    /// only at its next focus-in or resize, and the view's focus-in reaches the master while the client is still passive,
    /// so once `--active` exits 0 one main hop runs activated() if that client is still the shown one.
    private func setPassive(_ on: Bool, key: AgentSessionKey, child: AgentTerminalChild, version: [Int]?) {
        if let shim = passiveShim() {
            guard let pid = child.clientPid, shim.offers("passive"), shim.offers("active") else { return }
            let r = request(key, 1, 1)   // the attach's env (DCH_SOCKET_DIR = the key's dir)
            passiveToggles = passiveToggles + 1   // (written apart from dch's branch below, whose mutant anchors stay unique)
            passiveToggle(AgentTerminalSpawn(exe: shim.path, args: [on ? "passive" : "active", key.name, "--pid", String(pid)],
                                             env: r.env, cols: r.cols, rows: r.rows)) { [weak self] status in
                if on || status != 0 { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.activated(child) } }
            }
            return
        }
        guard let pid = child.clientPid, let version,
              DchCommand.gate(.init(path: DchCommand.dchPath, version: version), masters: [], minimum: Self.passiveDch).isOK
        else { return }
        let r = request(key, 1, 1)   // the attach's binary and env (DCH_SOCKET_DIR = the key's dir)
        passiveToggles += 1
        passiveToggle(AgentTerminalSpawn(exe: r.exe, args: [on ? "--passive" : "--active", key.name, "--pid", String(pid)],
                                         env: r.env, cols: r.cols, rows: r.rows)) { [weak self] status in
            guard !on, status == 0 else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.activated(child) } }
        }
    }

    /// #1799/#1803: `--active` exited 0 for the still-shown client (a client kept or switched away meanwhile: nothing).
    /// dch >= 1.135.0 drops the focus reports of a passive client, so the view's focus-in at the restore never reached the
    /// program; libghostty sends it again now the client is active (only with libghostty focus), and the client (>= 1.39.0,
    /// DEC 1004) re-sends its size on it. #1806: no rows-1 redraw here: it shifted the screen up and back on every switch.
    /// Unfocused, the size goes with the next focus-in.
    private func activated(_ c: AgentTerminalChild) {
        guard child === c else { return }
        view?.refocusSurface()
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
        guard k == key, phase == .live, remoteHost == nil, let child else { return }
        sizeResends += 1
        activated(child)
    }

    nonisolated private static let passiveQueue = DispatchQueue(label: "eu.illegible.prosper.dch-passive", qos: .utility)
    nonisolated private static let log = EngineHost.current.log.logger(category: "agent-terminal")

    /// One bounded dch call on a serial queue (a keep then a restore of the same client stay in order). A failure (no
    /// session, no such client, an older master, a timeout) logs its one reason line and changes nothing.
    nonisolated static func runPassiveToggle(_ r: AgentTerminalSpawn, done: @escaping @Sendable (Int32?) -> Void) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        passiveQueue.async {
            let out = DchCommand.bounded(DchCommand.islandTimeout) { onPid, onExit in
                DchCommand.runCapturingBoth(args: r.args, env: r.env, path: r.exe, onPid: onPid, onExit: onExit)
            }
            done(out?.status)
            guard out?.status != 0 else { return }
            let why = out.map { $0.err.split(separator: "\n").first.map(String.init) ?? "exit \($0.status)" } ?? "timed out"
            log.notice("dch \(r.args.first ?? "", privacy: .public): \(why, privacy: .public)")
        }
    }

    private func release(_ k: Kept, exited: Bool) {
        k.inbox.close()
        k.writer.child = nil
        if !exited { k.child.terminate() }
    }

    /// Every kept client ends (the window torn down, the pane went).
    private func dropKept() {
        while !kept.isEmpty { release(kept.removeFirst(), exited: false) }
    }

    private static func dropKept(_ key: AgentSessionKey, except owner: AgentTerminalController) {
        for c in keepers.allObjects where c !== owner {
            if let i = c.kept.firstIndex(where: { $0.key == key }) { c.release(c.kept.remove(at: i), exited: false) }
        }
    }

    /// #1559 (X-T a): pane focus. The window's focused pane holds its session's follow (XrayFollows.focus), whose
    /// refs mark the grid and answer a Cmd-click; no session or gate B off holds none (the window's follow is detached).
    /// #1568 (X-R a): a remote session's too, keyed "host:name" (XrayRefLink.target). The terminal that held the window's focus before loses its marks (blur). An unfocused pane changes
    /// nothing: its attach after the rest must not take the focused pane's follow. No view or window yet: nothing
    /// (viewDidMoveToWindow asks again).
    func followFocus() {
        guard paneFocused(), let view, let w = view.window else { return }
        let id = ObjectIdentifier(w)
        let target = XrayRefLink.decorate() ? key.flatMap(XrayRefLink.target) : nil
        if let old = Self.focusHolders[id]?.terminal, old !== self { old.view?.marks.follow = nil }
        Self.focusHolders[id] = FocusHolder(terminal: self)
        view.marks.follow = focusFollow(target, id)
    }

    /// #1330: the human's pick of remote `key`: the next attach to it starts.
    func arm(_ key: AgentSessionKey) { armed = key }

    /// #1330: remote `key` focused but not armed: nothing attached, the card with Attach.
    func hold(_ key: AgentSessionKey) {
        if self.key != nil { attach(nil, leave: .detach) }
        armed = nil
        if held != key { held = key }
    }

    /// #1330: the card's Attach.
    func attachHeld() {
        guard let k = held else { return }
        arm(k)
        attach(k)
    }

    /// Retry or Reattach from the overlay.
    func retry() {
        guard key != nil, child == nil else { return }
        reattached = false
        reconnects = 0
        begin()
    }

    /// A fresh screen; the client starts once it parses at the view's grid (see gridChanged).
    private func begin() {
        generation += 1
        let gen = generation
        screenGeneration = gen
        let writer = AgentTerminalWriter()
        self.writer = writer
        reconnecting = false
        backlogged = false
        sentSize = nil
        screenGrid = nil
        screenWaitOver = false
        version = nil
        versionKnown = false
        fed = false
        let events = AgentTerminalScreenEvents(
            write: { [writer] in writer.send([UInt8]($0)) },
            resize: { [weak self] cols, rows in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.gridChanged(cols: cols, rows: rows, generation: gen) } }
            },
            backlog: { [weak self] on in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.backlogChanged(on, generation: gen) } }
            })
        screen = makeScreen(events)
        phase = .attaching
        if loading != nil, loading != key { loading = nil }   // #2142: the loader is its own shell's only (no publish when none)
        revealed = false
        after(loading == nil ? Self.revealAfter : Self.loadingRevealAfter) { [weak self] in
            if self?.generation == gen { self?.revealed = true }
        }
        // A report that never comes, or never matches (rounding, a grid that kept moving), must not
        // leave the pane on "attaching".
        after(Self.screenWait) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.screenWaitOver = true
            self.start()
        }
        // The client's version decides the scrollback flag; a probe not cached yet is waited for at most screenWait.
        let probe = clientVersion, path = DchCommand.dchPath
        if let v = knownVersion(path) {
            versionProbed(v, generation: gen)   // #2170: already probed at this mtime: no round trip, no wait
        } else if probeOffMain {
            // Runs on a utility queue; the answer runs on main and is dropped for a later attach.
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let v = probe(path)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.versionProbed(v, generation: gen) } }
            }
        } else {
            versionProbed(probe(path), generation: gen)
        }
        if grid != nil { start() }
    }

    private func versionProbed(_ v: [Int]?, generation gen: Int) {
        guard gen == generation else { return }
        version = v
        versionKnown = true
        focusJiggle = v.map { !DchCommand.isAtLeast($0, Self.focusResizeDch) } ?? false
        start()
    }

    private func start() {
        guard let key, key != launching, let grid, child == nil, phase == .attaching,
              screenWaitOver || (versionKnown && screenGrid.map({ $0 == grid }) == true) else { return }
        let box = AgentTerminalInbox(frame: drainFrame)
        inbox = box
        // Every attach asks again, a re-attach too: it always has a fresh screen (no history kept to repeat).
        let asks = version.map { DchCommand.isAtLeast($0, Self.scrollbackDch) } ?? false
        let req = request(key, grid.cols, grid.rows).scrollback(asks ? Self.scrollbackRows : nil)
        do {
            let c = try spawn(req, Self.io(box, owner: self))
            child = c
            writer.child = c
            writer.release()   // #2058: the keys typed while it started, first
            sentSize = grid
            phase = .live
            c.run()
            if focusPending { focus() }   // #845: a click while it attached lands now
            let gen = generation
            // Runs on main (the `after` seam); only this attach's child, only if it fed nothing.
            after(Self.quietRedrawAfter) { [weak self] in
                guard let self, self.generation == gen, !self.fed else { return }
                self.child?.redraw()
            }
            if remoteHost != nil {
                after(Self.reconnectSettled) { [weak self] in
                    guard let self, self.generation == gen, self.child != nil else { return }
                    self.reconnects = 0
                }
            }
        } catch {
            inbox = nil
            box.close()
            phase = .failed(Self.failure(error))
        }
    }

    /// QA #681 INFO-7: a spawn error as a sentence (it read "Couldn't open the terminal: forkFailed").
    nonisolated static func failure(_ error: Error) -> String {
        error is PtyChild.PtyError
            ? "Couldn't open the terminal: the Mac couldn't start a new process. Close some apps and retry."
            : "Couldn't open the terminal."
    }

    /// Built outside the main actor: these closures run on the pump thread (a closure formed in
    /// @MainActor code would be main-isolated and trap there).
    nonisolated static func io(_ box: AgentTerminalInbox, owner: AgentTerminalController) -> AgentTerminalIO {
        AgentTerminalIO(
            output: { [weak owner] bytes in
                guard box.put(bytes) else { return }
                let wait = box.delay()   // #2362: one main hop per frame while it streams, none held for a lone burst
                guard wait > 0 else { return DispatchQueue.main.async { MainActor.assumeIsolated { owner?.drain(box) } } }
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { MainActor.assumeIsolated { owner?.drain(box) } }
            },
            exit: { [weak owner] code in
                DispatchQueue.main.async { MainActor.assumeIsolated { owner?.childExited(code, box) } }
            })
    }

    /// Feeds everything the pump has handed over, unless the renderer is backlogged.
    func drain(_ box: AgentTerminalInbox) {
        guard box === inbox, let screen else {
            // #1782: a kept session's bytes wait unparsed until it is shown; the drain stays scheduled, so its pump
            // hands over without another main hop, and stops at the inbox cap (then the master's OUT_CAP drops it).
            if kept.contains(where: { $0.inbox === box }) { keptDrains += 1 } else { _ = box.take() }
            return
        }
        if backlogged { return box.unschedule() }
        let bytes = box.take()
        guard !bytes.isEmpty else { return }
        let perfOp = Perf.begin("term.drain")   // #2359: measurement only (the whole drain, steps included)
        defer { Perf.end("term.drain", perfOp) }
        // #2482: each step is its own floored op too, so a slow drain names the step it spent its time in
        let feedOp = Perf.begin("term.drain.feed")
        screen.feed(bytes)
        Perf.end("term.drain.feed", feedOp)
        let marksOp = Perf.begin("term.drain.marks")
        view?.marks.output()   // #1559, #1628: marks whose text changed off now, all placed again once output rests
        Perf.end("term.drain.marks", marksOp)
        fed = true
        // #2482: set on the drain that reveals only: @Published publishes every set, equal or not, so each drain of a
        // revealed pane ran its observers again (AgentTerminalPane's body and its representable's update, once per frame
        // while output streams)
        guard !revealed else { return }
        let revealOp = Perf.begin("term.drain.reveal")
        revealed = true
        Perf.end("term.drain.reveal", revealOp)
    }

    private func backlogChanged(_ on: Bool, generation gen: Int) {
        guard gen == screenGeneration else { return }
        backlogged = on
        if !on, let inbox { drain(inbox) }
    }

    /// The view's grid (cols x rows, `gen` nil) or the screen's report of the grid its parser now runs
    /// at (`gen`). The client starts once the two agree, or `screenWait` after the screen began.
    /// #844: dch adopts the spawn size at attach and replays its screen drawn for it (dch v1.57.0: the client's
    /// MSG_ATTACH + MSG_REDRAW, attach.c:883-893; the master's MSG_REDRAW resizes, then queue_replay, master.c:3953-3982,
    /// :2418-2443); parsed at the new surface's creation grid (46x16 for
    /// 720x420 pt on 2x) that replay came out wrapped and torn.
    /// The screen's report never sizes the pty: it trails the view's (46x16 after 101x26).
    /// Later view grids reach the pty after a 150 ms trailing debounce, or once at the end of a live
    /// resize (one WINCH, one re-render).
    func gridChanged(cols: Int, rows: Int, generation gen: Int? = nil) {
        guard cols > 0, rows > 0, gen.map({ $0 == screenGeneration }) ?? true else { return }
        guard gen == nil else {
            screenGrid = (cols, rows)
            return start()
        }
        grid = (cols, rows)
        guard child != nil else { return start() }
        resizeGeneration += 1
        guard !liveResizing else { return }
        let rg = resizeGeneration
        after(Self.resizeDebounce) { [weak self] in
            guard let self, self.resizeGeneration == rg else { return }
            self.pushSize()
        }
    }

    func liveResizeStarted() { liveResizing = true }

    func liveResizeEnded() {
        liveResizing = false
        resizeGeneration += 1
        pushSize()
    }

    private func pushSize() {
        guard let child, let grid, sentSize.map({ $0 != grid }) ?? true else { return }
        sentSize = grid
        child.resize(cols: grid.cols, rows: grid.rows)
    }

    /// The terminal became first responder in the key window: the session takes this pane's size
    /// again. A >= 1.39 client does it itself on the focus event; an older one gets the jiggle.
    func focusIn() {
        guard let child, focusJiggle else { return }
        child.redraw()
    }

    /// #896 (dch ask 1): "Sized for another window": a local session another client holds at a size other than this pane's.
    var sizedElsewhere: Bool {
        guard remoteHost == nil, phase == .live, child != nil, let grid, let p = sessionPty, p.clients > 1 else { return false }
        return p.cols != grid.cols || p.rows != grid.rows
    }

    /// #896: Fit here. The session takes this pane's size by the focus-in path: the jiggle makes the dch client re-send
    /// its winsize (a same-size TIOCSWINSZ sends no SIGWINCH). The chip hides until the next list says otherwise.
    func fitHere() {
        guard sizedElsewhere, let child else { return }
        sessionPty = nil
        child.redraw()
    }

    /// Raw bytes to the program (an image-only paste's ^V).
    func input(_ bytes: [UInt8]) {
        guard child != nil || (launching != nil && launching == key) else { return }   // #2058: held until it starts
        writer.send(bytes)
    }

    private func childExited(_ code: Int32, _ box: AgentTerminalInbox) {
        // #2362: a drain held for the frame may still be pending: the tail reaches this screen before the exit's effects.
        if box === inbox { drain(box) }
        guard box === inbox, let key else {
            // #1782: a kept client that ended (the session ended, or it was detached) is dropped; showing it attaches anew.
            if let i = kept.firstIndex(where: { $0.inbox === box }) { release(kept.remove(at: i), exited: true) }
            return
        }
        child = nil
        writer.child = nil
        inbox = nil
        // dch's `-a host:name` exit codes (remote.h:47-53 at v1.99.0): 0 ended or detached, 1 lost, 4 refused, 5 taken.
        if let host = remoteHost {
            switch code {
            case 0: phase = .ended
            case 4: phase = .failed("\(OutsideText.shown(host)) refused the attach")   // #1330 (R836-q2)
            case 5: phase = .detached("Opened on another device")
            default: phase = .failed("Lost the connection to \(OutsideText.shown(host))")
            }
            revealed = true
            // #896 (dch ask 4): only a lost link retries by itself ("a retry may work"); refused, taken, ended and
            // detached never do, nor any other code.
            if code == 1 { reconnectLater() }
            return
        }
        // INFO-4: the store's list trails the socket, so a stale "live" never flashes "Couldn't attach".
        let live = isLive(key) && socketExists(key)
        switch code {
        case 0 where live && !reattached:
            reattached = true
            show("Reattached")
            return begin()   // a fresh screen: background until its first bytes
        case 0:
            phase = live ? .detached("Detached elsewhere") : .ended
        case 4:
            phase = .failed("dch refused the attach")
        case 5:
            phase = .detached("Opened on another device")
        default:
            phase = live ? .failed("Couldn't attach (dch exited \(code))") : .ended
        }
        revealed = true   // the card shows over the background
    }

    /// #896: the next automatic reconnect after its backoff, unless the cap is spent. A pick, Reconnect, a detach or
    /// another attach in between moves `generation` and drops it.
    private func reconnectLater() {
        guard reconnects < Self.reconnectBackoff.count else { return }
        let gen = generation, k = key
        let delay = Self.reconnectBackoff[reconnects]
        reconnects += 1
        reconnecting = true
        after(delay) { [weak self] in
            guard let self, self.generation == gen, self.key == k, self.child == nil else { return }
            self.begin()
        }
    }

    func show(_ text: String) {   // #1952: the command pill's "Copied" too
        notice = text
        after(Self.noticeFor) { [weak self] in if self?.notice == text { self?.notice = nil } }
    }

    /// Hidden, deselected, switched to Transcript, closed: the client goes (SIGHUP, then SIGKILL).
    func detach() {
        generation += 1
        reconnecting = false
        inbox?.close()
        inbox = nil
        child?.terminate()
        child = nil
        writer.child = nil
        screen = nil
        sentSize = nil
        screenGeneration = 0
        if phase != .idle { phase = .idle }
    }

    /// #1615: `s` went into a second surface: SwiftUI remade the pane's view (a focus switch between two layout panes
    /// swaps each pane's branch, AgentPaneArea.pane), and the new surface's grid starts empty while dch sends only new
    /// output, so both panes drew nothing but the cursor. A fresh attach has dch replay the screen and scrollback into a
    /// fresh screen. Only a screen that was fed (an unfed one lost nothing, and two views over one fresh screen never loop),
    /// on the next main turn (the call comes from inside a view update), and only while `s` is still this attach's
    /// screen with its client running: a parked or ended pane has no client to replay.
    func remount(_ s: AgentTerminalScreen) {
        guard fed else { return }
        after(0) { [weak self] in
            guard let self, self.key != nil, self.screen === s, self.child != nil else { return }
            self.detach()
            self.begin()
        }
    }

    /// #1477 (11.2 "detached, last frame kept"): zoomed away, too small, over the cap of attached clients or the same
    /// session's second pane: the client goes as in a detach, the screen (its last frame) stays; the next attach
    /// replaces it with a fresh one.
    func park() {
        guard key != nil else { return }
        let kept = screen
        attach(nil, leave: .detach)
        screen = kept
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
    /// (#1719: its disk check off main, fileCheck);
    /// #1357: a prosper-xray link to the ref card (a local session's only); never any other file or an app.
    func open(_ link: String) {
        if let url = URL(string: link), let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
            openURL(url)
            return
        }
        if let url = URL(string: link), url.scheme?.lowercased() == XrayRefLink.scheme {
            if remoteHost == nil { openRefLink(url, view?.window, key) }
            return
        }
        // A remote row's paths are another machine's: never open one here, not even an absolute one (same-named local file).
        guard remoteHost == nil else { return }
        // #2484: the session folder first, then the session's own file refs and its transcript's latest cwd; the first
        // viewable one opens. None: a visible "Not found" in the pane's notice, never a silent no-op.
        let files = AgentTerminalFileLink.candidates(link, cwd: key.flatMap(cwd), home: homeDirectory(),
                                                     refs: AgentTerminalFileLink.filePaths(xrayRefs(self)),
                                                     transcriptCwd: key.flatMap(transcriptCwd))
        let missing = "Not found: " + OutsideText.shown(AgentTerminalFileLink.cleaned(link) ?? link, max: 80)
        fileLinkGeneration &+= 1
        let gen = fileLinkGeneration
        fileCheck { [weak self] in
            let file = files.first(where: AgentTerminalFileLink.isViewable)
            // #1730: checks finish in any order; only the newest click's file (or notice) shows (read on main, in the hop).
            let show: @Sendable () -> Void = { MainActor.assumeIsolated {
                guard let self, self.fileLinkGeneration == gen else { return }
                if let file { self.showFile(file) } else { self.show(missing) }
            } }
            if Thread.isMainThread { show() } else { DispatchQueue.main.async(execute: show) }   // inline: rows
        }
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
    func commandK() {
        clearAction(view)
        guard phase == .live, child != nil, let key, !key.name.isEmpty, !key.name.hasPrefix("-"), let dch = XrayPanels.dch() else { return }
        let target: XrayTarget
        if let h = remoteHost {
            target = XrayTarget(name: "\(h):\(key.name)", dir: nil)
        } else {
            let own = XrayTarget(name: key.name, dir: key.dir), f = view?.marks.follow
            target = XrayTarget(name: (f?.target == own ? f?.state?.corpus?.sessionID : nil) ?? key.name, dir: key.dir)
        }
        let run = XrayPanels.shared.requests.run(for: target, cold: XrayPanels.run), args = target.args("clear"), env = target.env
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
    nonisolated static func pasteText(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter {
            ($0.value >= 0x20 && $0.value != 0x7f && !(0x80...0x9f).contains($0.value)) || $0 == "\t" || $0 == "\n" || $0 == "\r"
        }))
    }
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

// MARK: - The view

/// libghostty's clipboard confirmation (its init is internal), as the host view uses it.
@MainActor protocol AgentClipboardRequest {
    var kind: TerminalClipboardRequestKind { get }
    var contents: String { get }
    func respond(allow: Bool)
}
extension TerminalClipboardConfirmationRequest: AgentClipboardRequest {}

/// GhosttyTerminal's AppKit view with Prosper's seams: copy, paste and OSC 52 through the
/// Pasteboard seam (libghostty's own clipboard paths are turned off in `AgentTerminalLook`), links
/// through the controller's openURL, find, focus and live resize to the controller.
final class AgentTerminalHostView: AppTerminalView, TerminalSurfaceLifecycleDelegate,
    TerminalSurfaceClipboardConfirmationDelegate, TerminalSurfaceOpenURLDelegate, TerminalSurfaceSearchDelegate,
    TerminalSurfaceGridResizeDelegate, TerminalSurfaceFocusDelegate {
    weak var owner: AgentTerminalController?
    /// Public only through the lifecycle delegate.
    private(set) var surface: TerminalSurface?
    /// #2482: the screen `surface` draws (the one installed when it attached); readViewport reads only that one.
    private weak var surfaceScreen: AgentGhosttyScreen?
    /// #2482: the one-read attempts readViewport made (each one take of the surface's renderer lock), and those that fell
    /// back to the per-row read (rows count them).
    private(set) var viewportReads = 0
    private(set) var viewportFallbacks = 0
    var pasteboard: () -> NSPasteboard = { Pasteboard.general }
    /// The ghostty app; tests hand in their own and drop it (its config file goes with it).
    var look: () -> TerminalController = { AgentTerminalLook.controller }
    private weak var installed: AgentGhosttyScreen?
    private var wanted: AgentGhosttyScreen?

    override init(frame: NSRect) {
        super.init(frame: frame)
        delegate = self
        registerForDraggedTypes(registeredDraggedTypes + [.agentRow])   // #1492: libghostty's own types and a row's
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Terminal")
        marks.frame = bounds   // #1559: over the whole grid, hitTest nil; it never sizes the view or the pty
        marks.host = self
        addSubview(marks)
    }

    /// #1559 (X-T a): the ref marks over the grid (XrayGridMarks.swift).
    let marks = XrayGridMarksView(frame: .zero)

    /// #2326 (QA v1099 INFO-3): while Stats covers its window the terminal leaves the accessibility tree outright (no
    /// element, no children, hidden), not by SwiftUI's opacity 0 alone; it comes back as Stats closes.
    var statsHidden: Bool { (window as? AgentsNSWindow)?.model?.stats != nil }
    override func isAccessibilityElement() -> Bool { !statsHidden && super.isAccessibilityElement() }
    override func isAccessibilityHidden() -> Bool { statsHidden || super.isAccessibilityHidden() }
    override func accessibilityChildren() -> [Any]? { statsHidden ? [] : super.accessibilityChildren() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Shows `screen` (a new attach rebuilds the surface: a fresh grid). Waits for a window, so a view
    /// rendered without one (an offscreen hosting view) never starts libghostty.
    func show(_ screen: AgentGhosttyScreen?) {
        wanted = screen
        guard let window, let screen, screen !== installed else { return }
        AgentTerminalLook.backing = window.backingScaleFactor   // #2065: the 1x thickening of the screen it opens on
        AgentTerminalLook.refresh(look())
        installed = screen
        screen.mounts += 1
        viewportText = { [weak self, weak screen] in MainActor.assumeIsolated { screen.flatMap { self?.readViewport($0) } } }
        // The backend first: a controller set while the options still name `.exec` (the default)
        // would build a surface that runs a login shell.
        fontShown = AgentTerminalController.fontSize
        configuration = TerminalSurfaceOptions(backend: .inMemory(screen.session),
                                               fontSize: Float(AgentTerminalController.fontSize), context: .window)
        if controller !== look() { controller = look() }
        if screen.mounts > 1 { owner?.remount(screen) }
    }

    /// #891: the theme generation and the font size this view last took (nil before its first update).
    private var themed: Int?
    private(set) var fontShown: Double?

    /// #891: a theme, accent, appearance or UI-size change on the open window, from updateNSView. The surface stays (no
    /// new configuration, no attach, no detach): an installed one re-takes the look's colours (the reconfigure show
    /// runs), and a changed font size (12 x scale unless the user zoomed) goes as one "set_font_size", the action
    /// Command-plus sends, so libghostty resizes the grid through its normal resize path, once. The first call only
    /// records; nothing installed: no colours (the next show reads them).
    func retheme(_ generation: Int = ThemeStore.shared.generation) {
        defer { themed = generation }
        if fontShown == nil { fontShown = AgentTerminalController.fontSize }
        guard let last = themed, last != generation else { return }
        if installed != nil { AgentTerminalLook.refresh(look()) }
        let size = AgentTerminalController.fontSize
        guard size != fontShown else { return }
        fontShown = size
        owner?.fontAction(self, "set_font_size:\(Float(size))")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // #1559: the focused pane's follow starts with its terminal in a window, so refs are there before the first
        // Cmd-click (it replaces #1357's ref cache read, which needed the session's transcript)
        owner?.followFocus()
        show(wanted)
        if owner?.focusPending == true { owner?.focus() }
        // #2058: back in the window it left with the keys, in the same pass, while nothing else took them: they stay here.
        // #2272: or moved by a slot's hold holding them, however many turns its new slot took to reach the window.
        // #2272 r2: the root hosting view holding them is nobody either: SwiftUI parks its focus there (the X-ray drawer's
        // .focusable(), or none) when the start's form field leaves a key window. A field editor or another view keeps them.
        if let w = window, keysLeft == ObjectIdentifier(w) || keysCarried,
           w.firstResponder === w || w.firstResponder === w.contentView, (w as? AgentsNSWindow)?.sidebarFocused != true {
            AgentsNSWindow.focus(self)
        }
        keysLeft = nil
        keysCarried = false
    }

    /// #2272: a slot's hold moved this view, holding the keys, into a slot not yet in a window (SwiftUI builds the row's
    /// slot before it inserts it): the keys come back when it lands, unless something took them meanwhile. No turn limit.
    var keysCarried = false

    /// #2058: the window this view left as its first responder: a SwiftUI branch flip (a started session's pane to its
    /// landed row's) re-parents it into a new slot, which drops the keys. Kept for that one pass only. An identity, not a
    /// weak ref: a closing window's views leave it while it deallocates, and a weak ref to it then aborts.
    private var keysLeft: ObjectIdentifier?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow !== window, let w = window, w.firstResponder === self else { return }
        keysLeft = ObjectIdentifier(w)
        DispatchQueue.main.async { [weak self] in self?.keysLeft = nil }   // a form shown meanwhile never gets them back later
    }

    /// #2065: a move to a screen of another scale (Retina to a 1x display and back). The wrapper re-applies the content
    /// scale and the pixel grid itself (AppTerminalView+Lifecycle viewDidChangeBackingProperties); this follows the 1x
    /// thickening, one reconfigure of the shared app when it flips (the other panes see it flipped already).
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let b = window?.backingScaleFactor else { return }
        let flips = AgentTerminalLook.thicken(b) != AgentTerminalLook.thicken(AgentTerminalLook.backing)
        AgentTerminalLook.backing = b
        if flips { AgentTerminalLook.refresh(look()) }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()   // the wrapper hands libghostty focus true here, key window or not
        if ok, window?.isKeyWindow == true { owner?.focusIn() }
        if !libghosttyFocus(responder: ok) { unfocusSurface() }   // #1656: a window that is not key, or not the focused pane
        return ok
    }

    /// #1656 (operator 2026-11-19): libghostty focus (a solid blinking cursor; without it Ghostty's hollow, steady box)
    /// exactly while the window is key, this is its focused pane and this view is the first responder. The wrapper sends
    /// it on first responder in and out and on the window's key change (AppTerminalView+Lifecycle.swift); this view adds
    /// the two it misses: a first responder in a window that is not key, and a new surface (libghostty starts focused).
    private func libghosttyFocus(responder: Bool) -> Bool {
        responder && window?.isKeyWindow == true && owner?.paneFocused() != false
    }

    /// #1656: focus false through the wrapper's own call (its resign hook runs core.setFocus(false); NSView's answers yes
    /// and changes nothing): the responder chain, the grid and the pty stay as they are.
    /// Hosted through the wrapper's TerminalViewRepresentable instead, this would also flip its FocusState (QA R1656 n3).
    /// #1813: through the wrapper's window-key handler (core.setFocus(false) only), as refocusSurface since #1805: the
    /// NSView resign on a view that stays first responder in a key window is beta.43's typing bug. The handler ignores
    /// the window, so a view with none goes the same way. Handler missing (a wrapper update): the old resign, so the pane
    /// still loses its solid caret; the #1813 row then goes red.
    private func unfocusSurface() {
        guard responds(to: Self.resignKey) else {
            surfaceResigns += 1
            _ = super.resignFirstResponder()
            return
        }
        _ = perform(Self.resignKey, with: Notification(name: NSWindow.didResignKeyNotification, object: window))
    }
    /// #1805: NSView resigns run by unfocusSurface (rows: a refocus runs none; #1813: nor an unfocus).
    private(set) var surfaceResigns = 0

    /// #1803: a focus false then true, so libghostty writes the program its focus-out then focus-in itself; only while the
    /// surface holds libghostty focus (#1656). The responder chain stays.
    /// #1805: through the wrapper's window-key handlers (core.setFocus only), the pair an app switch sends. beta.43 ran the
    /// NSView resign and become on the first responder itself, outside makeFirstResponder; typing then stopped reaching
    /// every session until an app switch. Handlers missing (a wrapper update): no re-send rather than the old pair.
    func refocusSurface() {
        guard libghosttyFocus(responder: window?.firstResponder === self), let window,
              responds(to: Self.resignKey), responds(to: Self.becomeKey) else { return }
        _ = perform(Self.resignKey, with: Notification(name: NSWindow.didResignKeyNotification, object: window))
        _ = perform(Self.becomeKey, with: Notification(name: NSWindow.didBecomeKeyNotification, object: window))
    }
    /// AppTerminalView+Lifecycle.swift's @objc observers (internal to GhosttyTerminal, so by name).
    static let resignKey = Selector(("windowDidResignKey:")), becomeKey = Selector(("windowDidBecomeKey:"))

    func terminalDidChangeFocus(_ focused: Bool) { owner?.focusSent?(focused) }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        owner?.liveResizeStarted()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        owner?.liveResizeEnded()
    }

    /// #1477: the mouse path a pane's wheel takes (libghostty's `sendMouseScroll`); rows record it.
    var mouseWheel: ((NSEvent) -> Void)?

    /// #1644 (operator 2026-11-19): the wheel scrolls the pane under the pointer, focused or not, and never moves focus
    /// (was #1477 7.6: an unfocused pane's became scroll_page_lines, which left a program's own scrolling still). Its
    /// point goes to libghostty first: an unfocused pane's moves never reach it (mouseMoved below), so after a focus
    /// switch the wheel went to a stale point and did nothing until the mouse moved. In ?1002/?1003 that move also
    /// writes one motion report at the wheel point (the operator's rule: the wheel reports to that program).
    override func scrollWheel(with event: NSEvent) {
        marks.hideCommand()   // #1952: a scroll moves the rows under the command pill
        super.mouseMoved(with: event)
        if let mouseWheel { mouseWheel(event) } else { super.scrollWheel(with: event) }
    }

    /// R1477b-m1 (7.6): an unfocused pane's buttons, motion and exit never reach libghostty: GhosttyTerminal's
    /// AppTerminalView+Input.swift sends a mouse report (?1000-?1003) and its right and other downs make the view first
    /// responder. The window's first-click rule (AgentsNSWindow.sendEvent) already swallows a focusing down; this is the
    /// second guard. No owner, or the focused pane: libghostty as before.
    private var unfocused: Bool { owner?.paneFocused() == false }
    override func rightMouseDown(with event: NSEvent) { if !unfocused { super.rightMouseDown(with: event) } }
    override func rightMouseUp(with event: NSEvent) { if !unfocused { super.rightMouseUp(with: event) } }
    override func rightMouseDragged(with event: NSEvent) { if !unfocused { super.rightMouseDragged(with: event) } }
    override func otherMouseDown(with event: NSEvent) { if !unfocused { super.otherMouseDown(with: event) } }
    override func otherMouseUp(with event: NSEvent) { if !unfocused { super.otherMouseUp(with: event) } }
    override func otherMouseDragged(with event: NSEvent) { if !unfocused { super.otherMouseDragged(with: event) } }
    override func mouseMoved(with event: NSEvent) { if !unfocused { super.mouseMoved(with: event) } }
    override func mouseDragged(with event: NSEvent) { if !unfocused, !pinnedDown { super.mouseDragged(with: event) } }
    override func mouseExited(with event: NSEvent) { if !unfocused { super.mouseExited(with: event) } }

    /// #1566 (spec 5.7): Command-K in the focused pane (the window's first responder: a key equivalent visits every
    /// view) is the owner's clear; every other key equivalent goes to libghostty as before.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, window?.firstResponder === self, let owner,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command],
           AgentsNSWindow.chordLetter(event) == "k" {
            owner.commandK()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// #1568: a plain Esc while a card is up closes it (XrayGridMarksView.escape) and goes no further; with no card it
    /// goes on to libghostty and the pty as before.
    override func keyDown(with event: NSEvent) {
        XrayRecaps.shared.dismiss()   // #1625/#1630: any keystroke into the terminal ends the recap strip, an Esc that closes a card too
        if event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty, marks.escape() {
            return
        }
        passedKey?(event)
        super.keyDown(with: event)
    }

    /// Tests: each key handed on to libghostty (keyDown); nil in the product.
    var passedKey: ((NSEvent) -> Void)?

    // MARK: #1357 (P9): a Cmd-click on a ref on the grid

    /// The grid as libghostty last laid it out (terminalDidResize): a click's cell.
    var gridMetrics: TerminalGridMetrics?
    /// The viewport's text, one line per row (rows hand in their own).
    var viewportText: () -> String? = { nil }
    /// The card for the ref at a cell; rows record it.
    var openRef: @MainActor (NSWindow?, AgentSessionKey, String, Int) -> Bool = {
        XrayRefLink.openOnGrid($0 as? AgentsNSWindow, key: $1, line: $2, column: $3)
    }
    /// The padding the pane's config applies (window-padding-x and -y, points; padding balance off): the grid's top-left
    /// when the surface cannot say (no surface yet, and the marks' underlines).
    static let gridOrigin = CGPoint(x: AgentTerminalLook.paddingX, y: AgentTerminalLook.paddingY)
    /// Tests: the cell under a top-left point instead of the surface's; nil in the product (#1682).
    var cellAt: ((CGPoint) -> (col: Int, row: Int)?)?

    /// #1682: the cell under a top-left point as libghostty's surface maps it (its own padding, whatever the config
    /// said); nil before the surface has a first frame. viewportCell flips y itself (surface top-left from view y).
    func surfaceCell(at p: CGPoint) -> (col: Int, row: Int)? {
        guard p.x.isFinite, p.y.isFinite, bounds.height.isFinite,
              let c = viewportCell(at: NSPoint(x: p.x, y: bounds.height - p.y)) else { return nil }
        return (c.column, c.row)
    }

    /// The cell (column, row) under a top-left point, nil off the grid. Every value is checked before Int() (an event's).
    static func cell(at p: CGPoint, _ g: TerminalGridMetrics, scale: CGFloat,
                     origin: CGPoint = gridOrigin) -> (col: Int, row: Int)? {
        guard scale > 0, g.cellWidthPixels > 0, g.cellHeightPixels > 0 else { return nil }
        let x = (p.x - origin.x) / (CGFloat(g.cellWidthPixels) / scale)
        let y = (p.y - origin.y) / (CGFloat(g.cellHeightPixels) / scale)
        guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < CGFloat(g.columns), y < CGFloat(g.rows) else { return nil }
        return (Int(x), Int(y))
    }

    /// A Cmd-click on the focused pane: the ref under it opens its card. The click still goes on to libghostty and the
    /// program (operator 2026-11-10, spec X-T mutant 10: Prosper takes no click); an unfocused pane's down never gets here.
    /// #1701 (operator 2026-11-20: "when i use cmd, you know it is intentional, so clicking will keep the xray window
    /// open, instead of opening me a link"): a Cmd-down on a mark pins its card and goes no further, nor does its up or
    /// drag, so libghostty opens no link (it opens on the up) and the program gets no click. Elsewhere as before.
    /// #1724 (operator 2026-11-20): while the program reports the mouse (Claude Code) libghostty gives a Cmd click to the
    /// program and links only with Shift; a Cmd-down (no Shift) on a link Prosper sees (capturedLink) opens it here and
    /// goes no further, the same as a pin. Every other click goes on as before.
    /// #1901 (operator 2026-11-23): Cmd+Shift on a mark that is a link opens the link: with Shift held Prosper takes no part
    /// (no pin, no refClick, no link read): the down and its up go to libghostty, which takes the click from a program that
    /// reports the mouse (Shift) and opens an OSC 8 or URL link on the up through open_url (terminalDidRequestOpenURL, open).
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), !event.modifierFlags.contains(.shift), !unfocused {
            let p = convert(event.locationInWindow, from: nil)
            let q = CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y)
            if let k = marks.mark(at: q)?.key, marks.hover.click(k) {
                pinnedDown = true
                return
            }
            if let link = capturedLink(at: q) {
                pinnedDown = true
                owner?.open(link.text)
                return
            }
            refClick(at: q)
        }
        passedClick?(event)
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if pinnedDown { pinnedDown = false; return }
        passedClick?(event)
        super.mouseUp(with: event)
    }

    /// #1701: the down pinned a card (#1724: or opened a link); its up and drags stop here.
    private(set) var pinnedDown = false
    /// Tests: each left down and up handed on to libghostty; nil in the product.
    var passedClick: ((NSEvent) -> Void)?

    /// Command pressed or released over the focused pane (the first responder gets flagsChanged): #1724's link underline
    /// follows it (#1926: no card hover). Then libghostty as before.
    override func flagsChanged(with event: NSEvent) {
        marks.command(event.modifierFlags.contains(.command))
        super.flagsChanged(with: event)
    }

    /// #1724: the program has mouse reporting on (libghostty's surface); rows hand in their own.
    lazy var mouseCaptured: @MainActor () -> Bool = { [weak self] in self?.surface?.isMouseCaptured ?? false }
    /// #1724: viewport reads for a link (counted by rows: one per cell the Command pointer enters, never one per move).
    private(set) var linkReads = 0

    /// #1724: the link-shaped token under a top-left point while the program reports the mouse; nil otherwise (no
    /// capture, the unfocused pane, no grid, or no link there), so libghostty's own links stay as they are. By shape only:
    /// a path is checked on disk only when clicked (open, off main). A remote session's path is never a link here.
    func capturedLink(at p: CGPoint) -> AgentTerminalFileLink.Token? {
        guard !unfocused, mouseCaptured(), let c = gridCell(at: p) else { return nil }
        linkReads += 1
        let lines = (viewportText() ?? "").components(separatedBy: "\n")
        guard c.row < lines.count, let t = AgentTerminalFileLink.token(atColumn: c.col, in: lines[c.row]) else { return nil }
        let web = ["http://", "https://", "mailto:"].contains { t.text.lowercased().hasPrefix($0) }
        return web || owner?.remoteHost == nil ? t : nil
    }

    /// The grid cell under a top-left point: the rows' seam, else libghostty's surface (#1682), else the config padding.
    func gridCell(at p: CGPoint) -> (col: Int, row: Int)? {
        guard let g = gridMetrics else { return nil }
        if let cellAt { return cellAt(p) }
        return surfaceCell(at: p) ?? Self.cell(at: p, g, scale: window?.backingScaleFactor ?? 2)
    }

    /// The ref under top-left point `p` of the session's grid opens its card (#1568: a remote row's too). False: gate B
    /// off, no grid yet, off the grid, or no ref there.
    @discardableResult
    func refClick(at p: CGPoint) -> Bool {
        guard XrayRefLink.decorate(), let owner, let key = owner.key, let c = gridCell(at: p) else { return false }
        let lines = (viewportText() ?? "").components(separatedBy: "\n")
        guard c.row < lines.count else { return false }
        return openRef(window, key, lines[c.row], c.col)
    }

    // MARK: #1492 (QA m1): a sidebar row dragged over the terminal

    /// The window model and pane this terminal is drawn in (AgentPaneArea's environment); nil outside a pane.
    weak var dropModel: AgentWindowModel?
    var dropPane: UUID?
    /// Tests: each drop handed on to libghostty's own drop (it pastes); nil in the product.
    var pastedDrop: ((any NSDraggingInfo) -> Void)?

    /// A row's drag over a terminal in a pane: the model, the pane and the point in the terminal's top-left space. Nil
    /// (any other drag, or no pane): libghostty's drop as before (files, links, text and images paste).
    private func rowDrop(_ s: any NSDraggingInfo) -> (AgentWindowModel, UUID, CGPoint)? {
        guard let m = dropModel, let pane = dropPane, s.draggingPasteboard.availableType(from: [.agentRow]) != nil
        else { return nil }
        let p = convert(s.draggingLocation, from: nil)
        return (m, pane, CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height - p.y))
    }

    /// The row's token on the drag's pasteboard ("" none).
    private func rowToken(_ s: any NSDraggingInfo) -> String {
        s.draggingPasteboard.data(forType: .agentRow).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// #2275: a zone whose drop changes nothing is refused ([]): no indicator, no drop cursor.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard case let (m, pane, p)? = rowDrop(sender) else { return super.draggingEntered(sender) }
        return m.dropOver(pane, at: p, in: bounds.size, token: rowToken(sender)) ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard case let (m, pane, p)? = rowDrop(sender) else { return super.draggingUpdated(sender) }
        return m.dropOver(pane, at: p, in: bounds.size, token: rowToken(sender)) ? .copy : []
    }

    /// Only this pane's indicator goes. No super: libghostty keeps no drag state and NSView need not implement it.
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if let dropPane { dropModel?.dropExit(dropPane) }
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if case let (m, pane, p)? = rowDrop(sender) {
            return m.drop(rowToken(sender), into: pane, at: p, in: bounds.size)
        }
        pastedDrop?(sender)
        return super.performDragOperation(sender)
    }

    // MARK: Pasteboard (⌘C/⌘V/⌘A arrive through the Edit menu)

    @IBAction override func copy(_ sender: Any?) {
        guard let text = surface?.readSelection(), !text.isEmpty else { return }
        let pb = pasteboard()
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    /// Text goes in sanitized (bracketed when the program asked); an image with no text sends ^V,
    /// so a local Claude Code reads the Mac clipboard itself, as it does under Ghostty.
    /// QA #681 INFO-6 (decided: left as is): no multi-line paste confirm. Ghostty asks before a paste with a
    /// new line into a program without bracketed paste; Prosper's terminal hosts Claude Code and login
    /// shells, which set 2004, so `surface.paste(text:)` sends without libghostty's paste protection.
    @IBAction override func paste(_ sender: Any?) {
        let pb = pasteboard()
        if let text = pb.string(forType: .string) {
            let clean = AgentTerminalController.pasteText(text)
            if !clean.isEmpty { surface?.paste(text: clean) }
        } else if pb.canReadItem(withDataConformingToTypes: [UTType.image.identifier]) {
            owner?.input([0x16])
        }
    }

    // MARK: Delegates

    func terminalDidAttachSurface(_ surface: TerminalSurface) {
        self.surface = surface
        surfaceScreen = installed
        surfaceStarted()
    }

    /// #1656: a new surface starts focused (beta.31's never-focused split pane drew the solid cursor): off unless the rule
    /// holds. Window rows on fake clients get no surface, so they call this where the wrapper's attach would.
    func surfaceStarted() {
        if !libghosttyFocus(responder: window?.firstResponder === self) { unfocusSurface() }
    }
    func terminalDidDetachSurface() { surface = nil; surfaceScreen = nil }

    /// The grid as laid out, on main right after the surface took its pixel size: the only size the pty
    /// gets. The in-memory session's own report (IO thread) trails it on every new surface (720x420 pt
    /// on 2x: 46x16, then 101x26 ~25 ms later); the client starts once that report reaches this grid.
    func terminalDidResize(_ size: TerminalGridMetrics) {
        gridMetrics = size
        marks.output(resized: true)   // #1559: new cells: the marks go and settle again
        owner?.gridChanged(cols: Int(size.columns), rows: Int(size.rows))
    }

    /// clipboard-write = ask routes every OSC 52 write here: it lands on the Pasteboard seam and the
    /// library is told no, so it never writes the system pasteboard itself. Reads are denied, and so is
    /// a paste-protection request (`.paste`; Prosper's own paste never asks, see paste(_:)).
    /// OQ-66: a write lands only while the controller says the session is being viewed.
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        confirmClipboard(request)
    }

    /// The answer to every clipboard request, behind a protocol so a test can hand in a recorder.
    func confirmClipboard(_ request: some AgentClipboardRequest) {
        if request.kind == .osc52Write, !request.contents.isEmpty, owner?.clipboardWriteAllowed() == true {
            let pb = pasteboard()
            pb.clearContents()
            pb.setString(request.contents, forType: .string)
        }
        request.respond(allow: false)
    }

    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) { owner?.open(url) }

    func terminalDidStartSearch(needle: String?) {}
    func terminalDidEndSearch() {}
    func terminalDidUpdateSearchTotal(_ total: Int?) { owner?.searchTotal(total) }
    func terminalDidUpdateSearchSelected(_ selected: Int?) { owner?.searchSelected(selected) }

    // MARK: VoiceOver (parity row 26: the visible screen as the value)

    override func accessibilityValue() -> Any? { installed?.session.readViewportText() }

    // MARK: #2482: the viewport in one read

    /// The viewport as `InMemoryTerminalSession.readViewportText` gives it (one line per viewport row, a soft-wrapped
    /// row still its own line, joined with "\n"), in ONE ghostty_surface_read_text when it can. readViewportText reads
    /// row by row, each read a take of the surface's renderer lock, so a drain's marks pass (XrayGridMarksView.output)
    /// waited behind the renderer and the parser once per row (term.drain.marks p95 41 ms). One read over the viewport
    /// (bytes captured in testTheViewportIsOneReadAndMatchesTheRowByRowRead) ends each row with "\n" but a soft-wrapped
    /// row, which it joins to the next: so exactly `rows` lines means no row was joined and line i is row i; any other
    /// count (a soft wrap on screen) takes the per-row read. Main only: TerminalSurface frees its handle on main.
    /// The per-row read also answers when the surface is not `screen`'s (a switch before the new surface attached) or
    /// its handle is gone.
    func readViewport(_ screen: AgentGhosttyScreen) -> String? {
        guard screen === installed, screen === surfaceScreen, let surface, let s = Self.handle(surface) else {
            return screen.session.readViewportText()
        }
        let size = ghostty_surface_size(s)
        guard size.columns > 0, size.rows > 0 else { return "" }
        let rows = Int(size.rows)
        let sel = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT,
                                          x: UInt32(size.columns) - 1, y: UInt32(size.rows) - 1),
            rectangle: true)
        var out = ghostty_text_s()
        viewportReads += 1
        guard ghostty_surface_read_text(s, sel, &out) else { viewportFallbacks += 1; return screen.session.readViewportText() }   // never nil: no text would drop every mark
        defer { ghostty_surface_free_text(s, &out) }
        let count = Int(exactly: out.text_len) ?? 0
        let text = out.text.map { String(decoding: UnsafeRawBufferPointer(start: $0, count: count), as: UTF8.self) } ?? ""
        var lines = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") { lines.removeLast() }   // the last row's own newline (none when it soft-wraps below)
        guard lines.count == rows else {   // a soft-wrapped row joined its neighbour: not one line per row
            viewportFallbacks += 1
            return screen.session.readViewportText()
        }
        return lines.joined(separator: "\n")
    }

    /// The surface's ghostty handle, nil once freed. GhosttyTerminal keeps it internal (TerminalSurface.rawValue), so its
    /// stored `surface` is read by reflection. shortcut: reflection on the pinned package's private field; upgrade to a
    /// one-read readViewportText in the libghostty-spm fork at its next bump (a renamed field turns
    /// AgentTerminalTests.testTheViewportIsOneReadAndMatchesTheRowByRowRead red; the per-row read still answers).
    static func handle(_ surface: TerminalSurface) -> ghostty_surface_t? {
        Mirror(reflecting: surface).children.first { $0.label == "surface" }?.value as? ghostty_surface_t
    }
}

/// #2518: gettext's LANGUAGE for the shells under Prosper. libghostty-spm's TerminalLocaleEnvironment lists every
/// preferred language ("en_US.UTF-8:bg_BG.UTF-8" for en-US then bg-BG); English is the source language and ships no
/// catalog, so gettext falls through to the next one and git prints Bulgarian. An English-first list keeps only its
/// first entry; any other first language keeps the whole list.
enum TerminalLanguage {
    /// The LANGUAGE to set after the runtime init, nil to leave it as it is. Nil when it was already set before
    /// (the user's own, or a later make()), when it is unset, when it is one entry, or when the first is not English.
    static func fixed(before: String?, after: String?) -> String? {
        guard before == nil, let after else { return nil }
        let names = after.split(separator: ":", omittingEmptySubsequences: false)
        guard names.count > 1, let first = names.first, isEnglish(first) else { return nil }
        return String(first)
    }

    /// A gettext locale name's language part ("en" in en_US.UTF-8, en.UTF-8, en@latin) is "en".
    static func isEnglish(_ name: Substring) -> Bool {
        name.prefix { $0 != "_" && $0 != "." && $0 != "@" } == "en"
    }
}

/// The ghostty app and its config: Prosper's background, text and palette colours (#1754), libghostty's own
/// font (what Ghostty draws), no key bindings inside libghostty but Ghostty's macOS text ones (the window owns Cmd
/// keys, the view's Edit-menu actions own Cmd-C/V/A), OSC 52 reads denied and writes asked (see the view).
@MainActor
enum AgentTerminalLook {
    static let controller: TerminalController = make()

    /// #2065: the backing scale of the window the terminals were last shown in. Under 2x (a non-Retina display) macOS
    /// draws no font smoothing and Ghostty's thin default strokes read faint, so the config adds font-thicken there;
    /// Retina keeps Ghostty's default (no line at all).
    /// shortcut: one value for the one ghostty app; terminals in two windows on screens of different scale share the
    /// last one's; per-window config would need a ghostty app per window.
    static var backing: CGFloat = 2
    static func thicken(_ backing: CGFloat) -> Bool { backing < 2 }

    /// #1376: Ghostty's macOS default keybinds that only send text to the program (line kill, line start and end, word
    /// back and forward), kept after `keybind = clear`; its others (copy, paste, new window...) would bypass the window.
    static let textKeybinds = [
        "super+backspace=text:\\x15", "super+arrow_left=text:\\x01", "super+arrow_right=text:\\x05",
        "alt+arrow_left=esc:b", "alt+arrow_right=esc:f",
    ]

    /// A ghostty app on Prosper's config, its generated config file already gone (QA #681 INFO-10).
    /// #1456: `colours` nil reads the Settings choice (and the user's file); a row hands in its own.
    static func make(colours: [(key: String, value: String)]? = nil) -> TerminalController {
        // #2518: the first controller runs libghostty's runtime init, which sets LANG and LANGUAGE in this process
        // (every preferred language) when Prosper was started without LANG; every terminal, dch master and runner
        // shell spawned later inherits them. An English-first list is cut to its English entry (TerminalLanguage).
        let languageBefore = getenv("LANGUAGE").map { String(cString: $0) }
        let c = TerminalController(configuration: configuration, theme: theme())
        if let language = TerminalLanguage.fixed(before: languageBefore,
                                                 after: getenv("LANGUAGE").map { String(cString: $0) }) {
            setenv("LANGUAGE", language, 1)
        }
        dropConfigFile(c)
        refresh(c, colours: colours)
        return c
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

    /// window-padding-x and -y in points: the fallback grid origin of a Cmd-click (#1682) and the marks' origin.
    static let paddingX = 4, paddingY = 2

    static var configuration: TerminalConfiguration { configuration(colours: []) }

    static func configuration(colours: [(key: String, value: String)]) -> TerminalConfiguration {
        TerminalConfiguration(startingFrom: .default) {
            // #1456: the user's colour lines first, so every Prosper line below comes later and wins.
            for c in colours { $0.withCustom(c.key, c.value) }
            $0.withCustom("keybind", "clear")
            for bind in textKeybinds { $0.withCustom("keybind", bind) }
            $0.withCustom("clipboard-read", "deny")
            $0.withCustom("clipboard-write", "ask")
            // QA #681 INFO-2: the default primary-paste reads the system pasteboard straight through
            // GhosttyTerminal (its selection clipboard is the general one), past the Pasteboard seam.
            $0.withCustom("middle-click-action", "ignore")
            $0.withCustom("copy-on-select", "false")
            $0.withCustom("macos-option-as-alt", "false")
            // Ghostty.app doubles precise (trackpad) deltas in its own view; the package passes them at 1x. Discrete wheels keep the default 3.
            $0.withCustom("mouse-scroll-multiplier", "precision:2")
            $0.withWindowPaddingX(paddingX)
            $0.withWindowPaddingY(paddingY)
        }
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
        guard colours.isEmpty else { return TerminalTheme() }
        let look = vivid(appearance)
        let colours = TerminalConfiguration {
            $0.withBackground(look.background)
            $0.withForeground(look.foreground)
            for (i, c) in look.palette.enumerated() { $0.withPalette(i, color: c) }
            $0.withCustom("window-colorspace", "display-p3")
        }
        return TerminalTheme(light: colours, dark: colours)
    }

    /// A theme switch (or a "Terminal colours" change) since the last attach: a reconfigure, no rebuild; each load's
    /// new config file is dropped before the next one is written.
    /// #1456: Prosper's own config stays the base; the user's colours ride on an overlay with Prosper's lines repeated after
    /// them. A line libghostty refuses rolls the whole overlay back (TerminalController: any diagnostic fails a load), and
    /// the theme then keeps Prosper's colours: never a config without Prosper's keys and clipboard rules.
    static func refresh(_ c: TerminalController, colours: [(key: String, value: String)]? = nil) {
        let colours = colours ?? userColours()
        let base = colours.isEmpty ? TerminalConfiguration() : configuration(colours: colours)
        // #2065: 1x only. #2075: faint (SGR 2) text's half-alpha thin strokes read too faint on 1x: 0.75. No minimum-contrast:
        // it snaps every cell under the ratio to white or black (borders, ANSI blue), not only the faint text (QA R2075 n1).
        let overlay = thicken(backing) ? base.fontThicken(true).custom("faint-opacity", "0.75") : base
        if c.setTerminalConfiguration(overlay) { dropConfigFile(c) }
        if c.setTheme(theme(colours: c.terminalConfiguration == overlay ? colours : [])) { dropConfigFile(c) }
    }

    /// QA #681 INFO-10: GhosttyTerminal writes each config it loads to $TMPDIR/<bundle id>/ghostty-config-
    /// <uuid>.conf and removes it only when the controller goes, which the app's never does.
    /// ghostty_config_load_file has parsed it by now (TerminalController+Config.swift prepareConfig), and
    /// a later reconfigure writes a fresh one, so it goes at once. Only this controller's own file, found
    /// by its stored property: nil when a GhosttyTerminal bump renames it (the INFO-10 test then fails).
    @discardableResult
    static func dropConfigFile(_ c: TerminalController) -> URL? {
        let url = Mirror(reflecting: c).children.first { $0.label == "managedConfigURL" }?.value as? URL
        if let url { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

/// #1782: the pane's place for its terminal: the controller's current host view, swapped in whole when a kept session
/// comes back (its surface, grid and scrollback with it). A view swapped out leaves the window, so libghostty stops its
/// display link; the keys follow the swap when the old view had them.
final class AgentTerminalHostSlot: NSView {
    func hold(_ v: AgentTerminalHostView) {
        guard v.superview !== self else { return }
        // #2272: the keys of the view shown here before, or of `v` itself moving in from another slot (a started pane's
        // terminal re-parented into its landed row's slot).
        let keys = subviews.contains { window?.firstResponder === $0 } || v.window.map { $0.firstResponder === v } == true
        v.keysCarried = false   // #2272 r2 (QA v1053 INFO 1): a carry whose slot never landed ends with the next hold
        subviews.forEach { $0.removeFromSuperview() }
        v.frame = bounds
        v.autoresizingMask = [.width, .height]
        addSubview(v)
        if keys { if let w = window { w.makeFirstResponder(v) } else { v.keysCarried = true } }
    }

    /// #2124 (QA n1): a kept pane's slot is AppKit-hidden: out of the key-view loop, first responder, hit testing and
    /// cursor rects (SwiftUI's opacity 0 only fades a wrapper). Hiding one that holds the keys hands them to `focused`
    /// (the focused pane's terminal) when it is shown in this window, else to none; a responder outside the slot keeps
    /// them. Shown again, nothing takes the keys by itself.
    func keep(hidden: Bool, focused: NSView?) {
        guard hidden != isHidden else { return }
        if hidden, let w = window, let r = w.firstResponder as? NSView, r === self || r.isDescendant(of: self) {
            let next = focused.flatMap { $0.window === w && !$0.isDescendant(of: self) && !$0.isHiddenOrHasHiddenAncestor ? $0 : nil }
            w.makeFirstResponder(next)
        }
        isHidden = hidden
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
                    if let n = controller.notice {
                        Text(n).font(Neon.font(10.5, weight: .medium)).foregroundStyle(Neon.textSecondary)
                            .padding(.horizontal, sz(8)).padding(.vertical, sz(3))
                            .background(Capsule().fill(Neon.card))
                    }
                }
                .padding(sz(8))
            }
    }

    /// Why nothing is attached, with the way out. (A held row never gets here: it shows Transcript.)
    @ViewBuilder var card: some View {
        switch controller.phase {
        case .idle where controller.held != nil:
            AgentTerminalCard(icon: "desktopcomputer", text: AgentTerminalController.heldText) {
                AgentPillButton(title: "Attach", icon: "arrow.right.circle", tint: Neon.blue) { controller.attachHeld() }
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

    var count: String {
        guard !controller.findText.isEmpty, let total = controller.findTotal else { return " " }
        guard total > 0 else { return "No matches" }
        return controller.findSelected.map { "\($0 + 1) of \(total)" } ?? "\(total)"
    }

    var body: some View {
        HStack(spacing: sz(6)) {
            Image(systemName: "magnifyingglass").font(Neon.font(10.5)).foregroundStyle(Neon.textSecondary)
            // #1450: our own field (a SwiftUI TextField could keep the last UI scale's height).
            ScaledTextField(placeholder: "Find", text: $controller.findText, onSubmit: { controller.findNext() },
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
