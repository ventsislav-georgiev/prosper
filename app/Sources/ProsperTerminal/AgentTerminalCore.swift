import Foundation
import os
import ProsperDCH
import ProsperEngineKernel

// #2698 (docs/prosper-as-library.md section 3 step 6, phase 6b): one pane's attach, its phases, the back-pressured drain
// and the kept sessions, moved out of ProsperApp's AgentTerminalController (AgentWindow/AgentTerminal.swift) as a
// Foundation-only core the app's controller owns and drives. The renderer is reached through AgentTerminalScreen (the
// app's AgentGhosttyScreen is libghostty); the pane's host view is an opaque `AnyObject` the app hands in and gets back
// through `keeping` and `restoring`. What the app keeps: the ObservableObject and its @Published mirrors (`published`),
// the loader, focus, find, links, the clipboard rule, X-ray marks and the libghostty host view (phase 6c).

// MARK: - The renderer seam

/// The renderer's callbacks. Any thread: libghostty calls write off main.
package struct AgentTerminalScreenEvents: Sendable {
    package let write: @Sendable (Data) -> Void
    /// The grid the renderer now parses at; the client starts once it is the view's.
    package let resize: @Sendable (_ cols: Int, _ rows: Int) -> Void
    package let backlog: @Sendable (Bool) -> Void

    /// The memberwise init, spelled out for `package` access.
    package init(write: @escaping @Sendable (Data) -> Void, resize: @escaping @Sendable (_ cols: Int, _ rows: Int) -> Void,
                 backlog: @escaping @Sendable (Bool) -> Void) {
        (self.write, self.resize, self.backlog) = (write, resize, backlog)
    }
}

/// The renderer seam (libghostty today, SwiftTerm as plan B): bytes in, one screen per attach.
@MainActor
package protocol AgentTerminalScreen: AnyObject {
    func feed(_ bytes: [UInt8])
}

// MARK: - The core

/// One pane's attach: attach conditions come from the app's controller (`attach`), the grid size from the view
/// (`gridChanged`). Never spawns anything under XCTest unless a test hands in `spawn`.
@MainActor
package final class AgentTerminalCore {
    package enum Phase: Equatable {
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

    /// The state the app's controller republishes (@Published there): one call per set, equal or not, as before.
    package enum Published { case phase, screen, revealed, reconnecting }

    /// #1790: what attach(nil) does with the clients. end: the shown and every kept one end (the window torn down, the
    /// pane gone). detach: the shown one detaches, the kept stay (the form, History, a row not live, park, a remote hold).
    /// keep: the shown one is kept too (the window hidden or occluded, an unfocused pane's switch).
    package enum Leave { case end, detach, keep }

    package enum SpawnError: Error, CustomStringConvertible {
        case underTests
        package var description: String { "no real dch under XCTest" }
    }

    package init(makeScreen: @escaping (AgentTerminalScreenEvents) -> AgentTerminalScreen) {
        self.makeScreen = makeScreen
    }

    package private(set) var phase = Phase.idle { didSet { published(.phase) } }
    /// The current attach's screen; nil while nothing is attached.
    package var screen: AgentTerminalScreen? { didSet { published(.screen) } }
    /// False from an attach until its first bytes are fed (or `revealAfter`): the pane shows only
    /// the background meanwhile, never a half-drawn frame.
    package var revealed = false { didSet { published(.revealed) } }
    /// #896: a reconnect is scheduled (the card says so).
    package private(set) var reconnecting = false { didSet { published(.reconnecting) } }

    package private(set) var key: AgentSessionKey?
    /// #2058: a session the window is starting: its pane shows blank and takes keys at once; no client until `launched`.
    package var launching: AgentSessionKey?
    /// #836: the attached session is on another machine.
    package var remoteHost: String? { key.flatMap(AgentTerminalSpawn.remoteHost) }
    /// The view's grid, and the size the pty last got.
    package private(set) var grid: (cols: Int, rows: Int)?
    package private(set) var sentSize: (cols: Int, rows: Int)?
    /// The grid the current screen last reported from its parser (libghostty's IO thread runs the
    /// resize just after it reports). The client starts only once this equals `grid`, so dch's attach
    /// replay is parsed at the size it was drawn for.
    package private(set) var screenGrid: (cols: Int, rows: Int)?
    /// `screenWait` ran out on this screen: start at the view's grid without its report.
    private var screenWaitOver = false
    package private(set) var child: AgentTerminalChild?
    private var inbox: AgentTerminalInbox?
    /// #1782: one per attach, so a kept screen's late writes (a query's answer) never reach the shown session's client.
    package private(set) var writer = AgentTerminalWriter()
    /// One automatic reattach per attach (an exit 0 while the session is live).
    private var reattached = false
    /// #896 (dch ask 4): automatic reconnects of a remote attach since the human's last pick or Reconnect, or since an
    /// attach that settled; at most `reconnectBackoff.count`.
    private var reconnects = 0
    package private(set) var generation = 0
    /// #1782: the attach generation the current screen began at: its resize and backlog events carry it (a kept screen
    /// shown again keeps its own while `generation` moves on and drops the timers of the attach before).
    private var screenGeneration = 0
    private var resizeGeneration = 0
    private var backlogged = false
    /// The view is in a live resize: the size goes out once, at its end.
    package var liveResizing = false
    /// The dch client re-sends its size on focus-in itself (DEC 1004, dch >= 1.39.0); older clients
    /// need the rows-1 jiggle. Off until the client's version is known.
    package private(set) var focusJiggle = false
    /// This attach's client version: probed (`versionKnown`, the answer may be nil) or not yet.
    private var version: [Int]?
    private var versionKnown = false
    /// A byte of this attach reached the screen (no quiet-attach redraw then).
    private var fed = false

    package static let resizeDebounce: TimeInterval = 0.15
    package static let revealAfter: TimeInterval = 0.3
    /// #2142: under the loader the reveal waits for the first bytes (a shell prompts at once); this caps a quiet one.
    package static let loadingRevealAfter: TimeInterval = 2
    /// The longest the client waits for the screen to report the view's grid; then it starts anyway.
    package static let screenWait: TimeInterval = 0.5
    package static let focusResizeDch = [1, 39, 0]
    /// `dch -a <name> --scrollback N`: client flag and master side since dch 1.40.0 (one commit).
    package static let scrollbackDch = [1, 40, 0]
    package static let scrollbackRows = 2000
    /// An attach that fed no byte by then gets one redraw (a quiet program repaints).
    package static let quietRedrawAfter: TimeInterval = 0.7
    /// #896 (dch ask 4): the delays before each automatic reconnect after a lost link; past the last, the card's Reconnect.
    package static let reconnectBackoff: [TimeInterval] = [1, 2, 4, 8, 16]
    /// #896: a remote attach that stays up this long starts the backoff over.
    package static let reconnectSettled: TimeInterval = 30
    /// #1782 (operator 2026-11-20, "Keep last 4 attached"): the sessions a pane keeps attached, the shown one included, so
    /// a switch back swaps the surface in with no new client and no replay. The one cap for the whole feature.
    package static let keptSessions = 4
    /// #1793: dch 1.130.0's `--passive|--active`, DchCommand.passiveDch (#2642 2c: moved there; this name forwards).
    nonisolated package static let passiveDch = DchCommand.passiveDch

    // Seams.
    /// #1782: rows that test one attach at a time set 0 or 1 (every switch detaches, as before).
    package var keptCap = AgentTerminalCore.keptSessions
    /// #1790: every terminal of this one's window (the model wires it): `keptCap` counts their kept clients together.
    package var keptPeers: (() -> [AgentTerminalCore])?
    /// #1793: one short `dch --passive|--active` per keep or restore, run in order on a utility queue, never on main and
    /// never awaited; never under XCTest (rows record it here). #1799: the second argument gets dch's exit status off main
    /// (nil: timed out).
    package var passiveToggle: (AgentTerminalSpawn, @escaping @Sendable (Int32?) -> Void) -> Void = AgentTerminalCore.runPassiveToggle
    /// #2495: the dch shim a kept pane goes passive through (`passive|active NAME --pid PID` when its `info` lists both;
    /// else nothing runs and the pane detaches on switch as with an old dch); nil: dch's version gate.
    package var passiveShim: () -> DchShimBackend? = { SessionBackends.shim }
    package var spawn: (AgentTerminalSpawn, AgentTerminalIO) throws -> AgentTerminalChild = AgentTerminalCore.realSpawn
    /// The renderer for each attach (the app's libghostty screen; rows hand in a fake).
    package var makeScreen: (AgentTerminalScreenEvents) -> AgentTerminalScreen
    package var request: (AgentSessionKey, Int, Int) -> AgentTerminalSpawn = { AgentTerminalSpawn.backendAttach($0, cols: $1, rows: $2) }
    /// The store still lists the session (an exit 0 then means it was detached, not ended).
    package var isLive: (AgentSessionKey) -> Bool = { _ in false }
    package var after: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
    }
    /// The client binary's version, probed off main (cached per path and mtime). Nil under XCTest: the
    /// probe runs before the spawn now, and a row never runs a real `dch --version`.
    package var clientVersion: @Sendable (String) -> [Int]? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion($0) : nil
    }
    /// #2170: that probe's cached answer, read on main without a child (a stat, as dchPath's own); a hit starts the
    /// attach without the probe's round trip. Nil under XCTest and on a miss (then the probe runs).
    package var knownVersion: (String) -> [Int]? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.cachedVersion($0) : nil
    }
    /// Where that probe runs: off main in the app (a cache miss runs `dch --version`, up to 4 s); under
    /// XCTest on main at once, so a fake's answer is in before the grid. A row that wants it late sets this.
    package var probeOffMain = NSClassFromString("XCTestCase") == nil
    /// QA #681 INFO-4: the session's socket is on disk. dch's master unlinks it at exit (atexit(unlink_socket), master.c:4234 at dch v1.49.0, :4333 at v1.58.0, the bundled tag)
    /// before its clients read EOF, so an exit 0 with the socket gone is an end even while the store (polled
    /// about once a second) still lists the session.
    package var socketExists: (AgentSessionKey) -> Bool = {
        FileManager.default.fileExists(atPath: ($0.dir as NSString).appendingPathComponent($0.name + ".sock"))
    }

    // The app's hooks (its controller sets them; the defaults do nothing). All run on main.
    /// One of `Published` was set: the controller copies it into its @Published mirror.
    package var published: (Published) -> Void = { _ in }
    /// begin(), before the reveal timer: the app drops a loader that is not this session's and answers the reveal wait.
    package var beginning: () -> TimeInterval = { AgentTerminalCore.revealAfter }
    /// start(): the client is live (a focus asked for while it attached lands now).
    package var wentLive: () -> Void = {}
    /// A drain fed bytes to the screen (the X-ray marks follow the output).
    package var drained: () -> Void = {}
    /// A notice for a moment ("Reattached").
    package var notice: (String) -> Void = { _ in }
    /// The shown attach is kept: its host view (`host`) leaves the controller (no clipboard, link, grid or focus call).
    package var keeping: (AnyObject?) -> Void = { _ in }
    /// A kept attach is shown again: its host view (now `host`) is the controller's again.
    package var restoring: (AnyObject?) -> Void = { _ in }
    /// #1799: the shown client is active again: libghostty's focus pair re-sends its size.
    package var refocus: () -> Void = {}

    nonisolated package static func realSpawn(_ r: AgentTerminalSpawn, _ io: AgentTerminalIO) throws -> AgentTerminalChild {
        // Tests never run a real dch: a test that wants a pty hands in its own spawn.
        guard NSClassFromString("XCTestCase") == nil else { throw SpawnError.underTests }
        return try PtyChild(exe: r.exe, args: r.args, env: r.env, cols: r.cols, rows: r.rows,
                            onOutput: io.output, onExit: io.exit)
    }

    /// Attach to `key`, or detach (nil). The same key again changes nothing. `cleared` runs after a window teardown's
    /// kept clients end (the app drops its hold and arm), `switched` once the key changed, before the new attach starts.
    package func attach(_ key: AgentSessionKey?, leave: Leave, cleared: () -> Void = {}, switched: () -> Void = {}) {
        if key == nil, leave == .end { dropKept() }   // #1790: before the guard: a hidden window's are kept with no key
        cleared()
        if key != launching { launching = nil }
        guard key != self.key else { return }
        // #1782: a kept session comes back as it was; the one shown now is kept if it can be, else detached as before.
        let back = key.flatMap { k in kept.firstIndex { $0.key == k } }.map { kept.remove(at: $0) }
        if key != nil || leave == .keep, keptCap > 1 { keepShown() } else { detach() }
        self.key = key
        reattached = false
        reconnects = 0
        switched()
        guard let key else { phase = .idle; return }
        if let back { return restore(back) }
        Self.dropKept(key, except: self)   // #1477: one client per session: another pane's kept one goes first
        begin()
    }

    /// #2058: dch started the session: its client may attach now.
    package func launched(_ k: AgentSessionKey) {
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
        let view: AnyObject?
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
    package var keptKeys: [AgentSessionKey] { kept.map(\.key) }
    /// The bytes the kept sessions hold unparsed (each inbox stops its pump at AgentTerminalInbox.cap).
    package var keptInboxBytes: Int { kept.reduce(0) { $0 + $1.inbox.count } }
    /// Main-thread drains that reached a kept inbox: one per keep at most (the inbox stays scheduled, so no more hops).
    package private(set) var keptDrains = 0
    /// #2362: the inbox's coalescing window (a test widens it to hold a drain back for sure).
    package var drainFrame = AgentTerminalInbox.displayFrame
    /// #1793: the `dch --passive|--active` processes asked for (at most one per keep or restore; none below dch 1.130.0).
    package private(set) var passiveToggles = 0
    private static var keptTick = 0
    /// The view the pane shows: this attach's (the app's host view). A kept session brings its own back, surface and all.
    package var host: AnyObject?
    /// Cores holding kept sessions (a session kept in one pane goes when another pane attaches it).
    private static let keepers = NSHashTable<AgentTerminalCore>.weakObjects()

    /// The shown attach goes into `kept` when it is a live local client (a remote one would hold the other device's
    /// session); otherwise it detaches. Past `keptCap` attached the oldest kept client ends (exactly one per switch).
    private func keepShown() {
        guard let key, remoteHost == nil, phase == .live, let child, let inbox, let screen else { return detach() }
        generation += 1   // this attach's timers end here
        reconnecting = false
        keeping(host)   // #1559: the X-ray follow is the shown session's only; no call from a kept surface reaches the app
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
        restoring(k.view)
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
        let args = [on ? "--passive" : "--active", key.name, "--pid", String(pid)]
        // #3298: said for this call too, whatever env the attach (`request`) has
        passiveToggle(AgentTerminalSpawn(exe: r.exe, args: args, env: DchHere.env(r.env, dir: key.dir, args: args),
                                         cols: r.cols, rows: r.rows)) { [weak self] status in
            guard !on, status == 0 else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.activated(child) } }
        }
    }

    /// #1799/#1803: `--active` exited 0 for the still-shown client (a client kept or switched away meanwhile: nothing).
    /// dch >= 1.135.0 drops the focus reports of a passive client, so the view's focus-in at the restore never reached the
    /// program; libghostty sends it again now the client is active (only with libghostty focus), and the client (>= 1.39.0,
    /// DEC 1004) re-sends its size on it. #1806: no rows-1 redraw here: it shifted the screen up and back on every switch.
    /// Unfocused, the size goes with the next focus-in.
    package func activated(_ c: AgentTerminalChild) {
        guard child === c else { return }
        refocus()
    }

    nonisolated private static let passiveQueue = DispatchQueue(label: "eu.illegible.prosper.dch-passive", qos: .utility)
    nonisolated private static let log = EngineHost.current.log.logger(category: "agent-terminal")

    /// One bounded dch call on a serial queue (a keep then a restore of the same client stay in order). A failure (no
    /// session, no such client, an older master, a timeout) logs its one reason line and changes nothing.
    nonisolated package static func runPassiveToggle(_ r: AgentTerminalSpawn, done: @escaping @Sendable (Int32?) -> Void) {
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

    private static func dropKept(_ key: AgentSessionKey, except owner: AgentTerminalCore) {
        for c in keepers.allObjects where c !== owner {
            if let i = c.kept.firstIndex(where: { $0.key == key }) { c.release(c.kept.remove(at: i), exited: false) }
        }
    }

    // MARK: The attach and its phases

    /// Retry or Reattach from the overlay.
    package func retry() {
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
        let wait = beginning()   // #2142: the loader is its own shell's only (no publish when none)
        revealed = false
        after(wait) { [weak self] in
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
            wentLive()   // #845: a click while it attached lands now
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
    nonisolated package static func failure(_ error: Error) -> String {
        error is PtyChild.PtyError
            ? "Couldn't open the terminal: the Mac couldn't start a new process. Close some apps and retry."
            : "Couldn't open the terminal."
    }

    /// Built outside the main actor: these closures run on the pump thread (a closure formed in
    /// @MainActor code would be main-isolated and trap there).
    nonisolated package static func io(_ box: AgentTerminalInbox, owner: AgentTerminalCore) -> AgentTerminalIO {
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

    // MARK: The back-pressured drain

    /// Feeds everything the pump has handed over, unless the renderer is backlogged.
    package func drain(_ box: AgentTerminalInbox) {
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
        drained()   // #1559, #1628: marks whose text changed off now, all placed again once output rests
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
    package func gridChanged(cols: Int, rows: Int, generation gen: Int? = nil) {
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

    package func liveResizeStarted() { liveResizing = true }

    package func liveResizeEnded() {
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
    package func focusIn() {
        guard let child, focusJiggle else { return }
        child.redraw()
    }

    /// Raw bytes to the program (an image-only paste's ^V).
    package func input(_ bytes: [UInt8]) {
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
            notice("Reattached")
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

    /// Hidden, deselected, switched to Transcript, closed: the client goes (SIGHUP, then SIGKILL).
    package func detach() {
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

    /// #3308: `k`, whose screen this is, ended on its Mac: the client goes if it is still there, the last picture stays.
    /// False, nothing done: no byte of it was ever drawn.
    package func end(as k: AgentSessionKey) -> Bool {
        if let inbox { drain(inbox) }   // the tail the exit would have brought
        guard screen != nil, fed else { return false }
        generation += 1   // no reconnect, no timer of this attach
        reconnecting = false
        inbox?.close()
        inbox = nil
        child?.terminate()
        child = nil
        writer.child = nil
        key = k   // a parked screen has none
        phase = .ended
        revealed = true
        return true
    }

    /// #1615: `s` went into a second surface: SwiftUI remade the pane's view (a focus switch between two layout panes
    /// swaps each pane's branch, AgentPaneArea.pane), and the new surface's grid starts empty while dch sends only new
    /// output, so both panes drew nothing but the cursor. A fresh attach has dch replay the screen and scrollback into a
    /// fresh screen. Only a screen that was fed (an unfed one lost nothing, and two views over one fresh screen never loop),
    /// on the next main turn (the call comes from inside a view update), and only while `s` is still this attach's
    /// screen with its client running: a parked or ended pane has no client to replay.
    package func remount(_ s: AgentTerminalScreen) {
        guard fed else { return }
        after(0) { [weak self] in
            guard let self, self.key != nil, self.screen === s, self.child != nil else { return }
            self.detach()
            self.begin()
        }
    }
}
