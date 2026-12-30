import ProsperExtensions
import AppKit
import ProsperDCH
import Darwin
import Foundation
import os
import ProsperExtensionKit
import ProsperTerminal

// #2630 4a: docs/extension-api-v2.md section 5, terminal attach, PASSIVE streams only. `terminal.attach{session, cols,
// rows, mode}` behind `terminal.read` spawns the Agents window's own attach (AgentTerminalSpawn.backendAttach: a dch
// shim's `attach NAME`, else `dch -E -a <name>`) on a pty the host owns. dch has no attach-time passive: once the client
// runs and has given its first output (it is registered with the master; at most 2 s), the passive toggle (run up to 3
// times, 250 ms apart, while it exits non-zero) flips that pid (`dch --passive NAME --pid PID`, dch >= 1.130.0, or the shim's `passive NAME
// --pid PID` when it offers passive and active, as AgentTerminalController.setPassive does), and only an exit 0 makes the
// stream live; otherwise the client is ended and the attach is `unsupported`, so a read-only stream never stays an active
// client that sizes the user's session. Its output goes to the extension as `terminal.output{stream, seq, data}`
// through the connection's own push queue (ExtensionFeedHub.push), in chunks of at most the SDK's chunk size, with
// credit backpressure (`terminal.ack{stream, bytes}`). The pty is always read: past the SDK's buffer the host drops what
// it holds, sends `terminal.resync{stream}` and reattaches (and toggles) passive so dch redraws (before the client is
// passive nothing went out, so it only drops the buffer). One attach per extension and session every 2 s. When the
// connection ends or the user revokes `terminal.read`, every stream it holds closes and only each recorded client pid
// gets SIGTERM (once, and never after it exited), then SIGKILL 1 s later when it has not exited; a client that exits on
// its own (the session ended) closes its stream with one audit line.
//
// #2662 4b: ACTIVE mode. `terminal.attach` with mode "active" needs terminal.write too (ExtensionXPCDispatch
// .requiredGrants) and starts passive exactly as above. The stream is flipped active (the same toggle with the verb
// flipped: `--active NAME --pid PID`, or the shim's `active`) only while all of these hold: the extension said
// `terminal.focus{stream, focused:true}` (its scene window is key), Prosper itself sees the extension's app frontmost
// (the attaching connection's peer pid is the frontmost application's pid: section 3, Focus), terminal.write is still
// granted, and the stream is live (its passive toggle exited 0 and it holds a client). Every active-mode stream is
// checked again whenever an app activates (NSWorkspace) and when Prosper itself resigns or becomes active. When any
// stops holding, input is dropped at once and the passive toggle starts on the next run-loop turn (the `turn` seam).
// `terminal.input{stream, data}` is written to the pty only while active, with one ok audit line for the first written
// input of each active period; else dropped with one audit line per dropped burst; 64 KiB per message, 1 MiB/s per stream.
// `terminal.resize{stream, cols, rows}` is applied to the pty at once. Held size (section 5, as Atrium's heldSize is
// described there): when an active client goes passive or ends, the `letGo` seam posts
// AgentTerminalController.extensionLetGo and the pane showing that session re-sends its own size. A close flips an
// active client passive first, then TERM, then KILL. QA r4: an overflow before the passive toggle dropped dch's attach
// redraw: before the attach replies the client is replaced once (no push for a stream the extension does not know);
// a known stream gets `terminal.resync{stream}` and one reattach.
//
// #2674: `terminal.detach{stream}` closes one stream of the asking connection the way the connection's end closes all of
// them (`close`), so a closed pane frees its slot without ending the connection.

/// The scope subject and the dch key of the live session an attach names.
struct ExtensionTerminalTarget: Sendable, Equatable {
    let key: AgentSessionKey
    let subject: GrantSession
}

/// Where an attach finds its session; rows fake it.
protocol ExtensionTerminalSessions: Sendable {
    /// The one live session named exactly `name`; nil: none (or two with that name in different socket dirs).
    func session(named name: String) async -> ExtensionTerminalTarget?
}

/// The live sessions: the island store's rows (the key and its socket dir), scoped by the feeds' group of that name.
struct LiveExtensionTerminalSessions: ExtensionTerminalSessions {
    let feeds: ExtensionFeeds

    func session(named name: String) async -> ExtensionTerminalTarget? {
        let key: AgentSessionKey? = await MainActor.run {
            guard let st = try? ControlSessions.store() else { return nil }
            let hits = st.sessions.filter { $0.name == name }
            guard hits.count == 1 else { return nil }
            return hits.first?.key
        }
        guard let key else { return nil }
        return ExtensionTerminalTarget(key: key, subject: feeds.session(named: name, rows: feeds.rows()))
    }
}

/// How a stream's pushes reach its connection: the feed hub's serial per-connection queue (ExtensionFeedHub.push).
protocol ExtensionTerminalPusher: Sendable {
    /// Queues one push on connection `connection` after every earlier one; false: the connection is gone.
    @discardableResult
    func push(_ event: Event, data: JSONValue, to connection: UInt64) -> Bool
}

extension ExtensionFeedHub: ExtensionTerminalPusher {}

/// Every extension terminal stream (section 5). Thread-safe: one lock over the table; pushes are queued under it, so
/// a stream's seq order is its push order. Spawning and signalling run outside the lock.
final class ExtensionTerminalStreams: @unchecked Sendable {
    typealias Spawner = @Sendable (AgentTerminalSpawn, AgentTerminalIO) throws -> AgentTerminalChild
    typealias Signaller = @Sendable (pid_t, Int32) -> Void
    typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    /// One bounded passive toggle run: its exit status, nil when it timed out or could not run.
    typealias Toggle = @Sendable (AgentTerminalSpawn) async -> Int32?
    typealias AttachRequest = @Sendable (AgentSessionKey, Int, Int, DchShimBackend?) -> AgentTerminalSpawn
    /// #2662: runs a block on the next run-loop turn (the passive flip after the focus gate closes).
    typealias Turn = @Sendable (@escaping @Sendable () -> Void) -> Void
    /// #2662: a pty size.
    struct Size: Sendable, Equatable { let cols: Int; let rows: Int }
    /// #2662: tells the Agents window an extension client of this session stopped being active (it went passive or
    /// ended), so the pane showing it re-sends its own size: dch follows an active client's size only at its next
    /// focus-in or resize (AgentTerminalController.activated, #1799).
    typealias LetGo = @Sendable (AgentSessionKey) -> Void
    /// #2662 n1: the frontmost application's pid (nil: none known). Read once, at init only: after that the front comes
    /// from the notifications themselves (n5: frontmostApplication lags didActivateApplication, #431).
    typealias Frontmost = @Sendable () -> pid_t?

    static let chunkMax = ProsperExtensionLimits.terminalOutputChunkMaxBytes
    static let unackedMax = ProsperExtensionLimits.terminalUnackedMaxBytes
    static let bufferMax = ProsperExtensionLimits.terminalBufferMaxBytes
    static let sizeRange = ProsperExtensionLimits.terminalSizeRange
    static let perExtension = ProsperExtensionLimits.terminalStreamsPerExtension
    static let perApp = ProsperExtensionLimits.terminalStreamsPerApp
    /// Section 5: SIGKILL this long after the SIGTERM, when the client has not exited.
    static let killAfter: TimeInterval = 1
    /// The toggle waits for the client's first output (dch's attach redraw: the client is registered with the master,
    /// so `--pid` finds it), at most this long.
    static let registerWait: TimeInterval = 2
    /// A toggle that exits non-zero runs again this much later, up to `toggleTries` runs in all.
    static let toggleRetry: TimeInterval = 0.25
    static let toggleTries = 3
    /// One attach per extension and session this often: until its toggle exits 0 a client is active at the
    /// extension's size, so an attach and end loop would resize the user's session over and over.
    static let attachInterval: TimeInterval = 2
    static let detachedOp = "terminal.detached"
    /// #2662: input limits (section 5).
    static let inputMax = ProsperExtensionLimits.terminalInputMaxBytes
    static let inputPerSecond = ProsperExtensionLimits.terminalInputMaxBytesPerSecond
    static let inputOp = "terminal.input"

    /// Why a stream closed, as its audit line says it.
    enum Ending: String, Sendable {
        case extensionExited = "extension exited"
        case grantRevoked = "grant revoked"
        case reattachFailed = "reattach failed"
        /// The client exited on its own: the session ended or dch quit.
        case sessionEnded = "session ended"
        /// #2662: an active stream's passive toggle did not exit 0: the client is ended rather than left active.
        case passiveFailed = "passive toggle failed"
        /// #2674: the extension said `terminal.detach{stream}` (its pane closed) on the connection that attached it.
        case extensionDetached = "extension detached"
    }

    /// The live spawn: PtyChild through AgentTerminal's own, which refuses under XCTest (rows hand in a fake).
    static let liveSpawn: Spawner = { request, io in try AgentTerminalController.realSpawn(request, io) }
    static let liveSignal: Signaller = { pid, sig in _ = Darwin.kill(pid, sig) }
    static let liveSchedule: Schedule = { seconds, block in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: block)
    }

    /// The Agents window's attach through the session backend (AgentTerminalSpawn.backendAttach): a dch shim's
    /// `attach NAME`, else dch's `-E -a NAME`; DCH_SOCKET_DIR = the key's dir either way.
    static let liveAttachRequest: AttachRequest = { key, cols, rows, shim in
        AgentTerminalSpawn.backendAttach(key, cols: cols, rows: rows, shim: shim)
    }
    static let liveShim: @Sendable () -> DchShimBackend? = { SessionBackends.shim }
    /// dch's version (probed, cached per path and mtime, bounded); nil under XCTest (a row never runs dch).
    static let liveVersion: @Sendable (String) -> [Int]? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion($0) : nil
    }
    /// AgentTerminalController.runPassiveToggle (one bounded call on its serial queue), awaited. Under XCTest that
    /// runs nothing and never answers, so this answers nil itself there (rows hand in their own toggle).
    static let liveToggle: Toggle = { request in
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        return await withCheckedContinuation { (done: CheckedContinuation<Int32?, Never>) in
            AgentTerminalController.runPassiveToggle(request) { status in done.resume(returning: status) }
        }
    }

    /// The toggle that turns client `pid` of `key` passive (docs/session-backend.md, passive / active), with the
    /// attach's env (DCH_SOCKET_DIR = the key's dir), as AgentTerminalController.setPassive builds it: a dch shim's
    /// `passive NAME --pid PID` only when its info lists both passive and active; with no shim, dch's
    /// `--passive NAME --pid PID` on the attach's binary only when dch is >= 1.130.0. nil: no passive for this session.
    static func passiveToggle(_ key: AgentSessionKey, pid: pid_t, attach r: AgentTerminalSpawn, shim: DchShimBackend?,
                              dchVersion: (String) -> [Int]?) -> AgentTerminalSpawn? {
        if let shim {
            guard shim.offers("passive"), shim.offers("active") else { return nil }
            return AgentTerminalSpawn(exe: shim.path, args: ["passive", key.name, "--pid", String(pid)], env: r.env,
                                      cols: r.cols, rows: r.rows)
        }
        guard let v = dchVersion(DchCommand.dchPath),
              DchCommand.gate(.init(path: DchCommand.dchPath, version: v), masters: [], minimum: DchCommand.passiveDch).isOK
        else { return nil }
        let args = ["--passive", key.name, "--pid", String(pid)]
        return AgentTerminalSpawn(exe: r.exe, args: args, env: DchHere.env(r.env, dir: key.dir, args: args),   // #3298
                                  cols: r.cols, rows: r.rows)
    }

    /// #2662: the toggle that turns the same client active again: `passiveToggle`'s own request (same binary, env and
    /// pid) with the verb flipped, dch's `--active` or the shim's `active` (AgentTerminalController.setPassive's pair).
    static func activeToggle(of passive: AgentTerminalSpawn) -> AgentTerminalSpawn {
        let verb = passive.args.first == "passive" ? "active" : "--active"
        return AgentTerminalSpawn(exe: passive.exe, args: [verb] + passive.args.dropFirst(), env: passive.env,
                                  cols: passive.cols, rows: passive.rows)
    }

    /// #2662: the next main run-loop turn.
    static let liveTurn: Turn = { block in DispatchQueue.main.async(execute: block) }
    /// #2662: AgentTerminalController.extensionLetGo on the default center (the controller showing that key re-sends
    /// its size); rows hand in a recorder.
    static let liveLetGo: LetGo = { key in
        NotificationCenter.default.post(name: AgentTerminalController.extensionLetGo, object: nil,
                                        userInfo: ["dir": key.dir, "name": key.name])
    }
    /// #2662 n1: NSWorkspace's frontmost application, read on main only (off main it answers nil: not frontmost, so
    /// the gate stays shut until the next activation, which is posted on main). Under XCTest it never reads
    /// NSWorkspace and answers nil (rows hand in their own reader).
    static let liveFrontmost: Frontmost = {
        guard NSClassFromString("XCTestCase") == nil, Thread.isMainThread else { return nil }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
    /// #2662 n1: NSApplication.didResignActiveNotification and didBecomeActiveNotification by their values, readable
    /// off the main actor (a row checks they are the same names).
    static let appResignedActive = Notification.Name("NSApplicationDidResignActiveNotification")
    static let appBecameActive = Notification.Name("NSApplicationDidBecomeActiveNotification")
    /// #2662 n1: where NSWorkspace posts didActivateApplication; none under XCTest (rows hand in their own center).
    static var liveWorkspaceCenter: NotificationCenter? {
        NSClassFromString("XCTestCase") == nil ? NSWorkspace.shared.notificationCenter : nil
    }

    /// One spawned dch client: its recorded pid, and whether it has exited (reaped; its pid may be reused after).
    final class Client: @unchecked Sendable {
        let pid: pid_t
        let child: AgentTerminalChild
        private let lock = NSLock()
        private var _exited = false   // guarded by `lock`
        var exited: Bool {
            get { lock.withLock { _exited } }
            set { lock.withLock { _exited = newValue } }
        }
        private var _ended = false    // guarded by `lock`
        init(pid: pid_t, child: AgentTerminalChild) { self.pid = pid; self.child = child }

        /// True the first time only: the caller ends the client (a close and a start that lost it may both try).
        func markEnded() -> Bool {
            lock.withLock {
                guard !_ended else { return false }
                _ended = true
                return true
            }
        }

        private var _sawOutput = false                               // guarded by `lock`
        private var _waiter: CheckedContinuation<Void, Never>?       // guarded by `lock`

        /// The client's pty gave its first bytes: a `firstOutput` wait ends (once).
        func noteOutput() {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                guard !_sawOutput else { return nil }
                _sawOutput = true
                defer { _waiter = nil }
                return _waiter
            }
            waiter?.resume()
        }

        /// Returns at the client's first output, or `bound` later on `timer`, whichever comes first. Each path takes
        /// the waiter under the lock, so it is resumed exactly once.
        func firstOutput(within bound: TimeInterval, timer: Schedule) async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    guard !_sawOutput else { return true }
                    _waiter = c
                    return false
                }
                if now { return c.resume() }
                timer(bound) { self.boundPassed() }
            }
        }

        private func boundPassed() {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                defer { _waiter = nil }
                return _waiter
            }
            waiter?.resume()
        }
    }

    /// The bytes read and not yet sent, oldest first.
    struct ByteQueue {
        private var bytes: [UInt8] = []
        private var head = 0
        var count: Int { bytes.count - head }
        mutating func append(_ b: [UInt8]) { bytes.append(contentsOf: b) }
        mutating func removeAll() { bytes = []; head = 0 }
        /// The first `n` bytes (n <= count), taken off the queue.
        mutating func take(_ n: Int) -> [UInt8] {
            let out = Array(bytes[head..<(head + n)])
            head += n
            if head == bytes.count {
                bytes = []; head = 0
            } else if head >= ExtensionTerminalStreams.chunkMax * 4, head * 2 >= bytes.count {
                bytes.removeFirst(head); head = 0
            }
            return out
        }
    }

    private struct TermStream {
        let id: String
        let ext: String
        let connection: UInt64
        let session: String
        let key: AgentSessionKey
        /// #2662: the extension's size (terminal.resize changes it; a reattach spawns at it).
        var cols: Int
        var rows: Int
        /// #2662: the extension's grants, read again whenever the focus gate is checked.
        var holder: GrantHolder
        /// #2662: attached with mode "active".
        var wantsActive = false
        /// #2662: the extension's last terminal.focus{focused}.
        var focused = false
        /// #2662: the focus gate's last answer: a flip toward it is queued or done.
        var target = false
        /// #2662: the active toggle exited 0 for the client held now and no passive toggle has run since.
        var activeAtDch = false
        /// #2662: the passive toggle of the client held now (the active one is built from it).
        var passiveFlip: AgentTerminalSpawn?
        /// #2662: a dropped input burst already wrote its audit line (cleared by a write or a gate change).
        var dropAudited = false
        /// #2662 n2: this active period's first written input already wrote its ok line (cleared by each flip active).
        var writeAudited = false
        /// #2662 n1: the pid of the process on the other end of the connection that attached (nil: none recorded, so
        /// the stream never goes active). The gate holds only while it is the frontmost application's.
        var peer: pid_t?
        /// #2662: the 1 s input rate window: its start and the bytes taken in it.
        var rateStart: TimeInterval = -1
        var rateBytes = 0
        /// #2662 r4: an overflow before the passive toggle exited 0 dropped dch's attach redraw.
        var redrawLost = false
        /// #2662 r4: the client now is the one reattach a lost redraw gets (a second loss does not reattach again).
        var redrawRetry = false
        /// nil while the first spawn or a reattach runs.
        var client: Client?
        /// The client's passive toggle exited 0: its bytes may go out. Until then they wait in `buffer`.
        var passive = false
        /// The attach answered with this stream: the extension knows it, so its end is audited.
        var announced = false
        var seq = 0
        var unacked = 0
        var buffer = ByteQueue()
    }

    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "extensions-terminal")

    let grants: ExtensionGrantStore
    let audit: ExtensionAuditLog?
    private let pusher: ExtensionTerminalPusher
    private let sessions: ExtensionTerminalSessions
    private let spawn: Spawner
    private let signal: Signaller
    private let schedule: Schedule
    /// The first-output bound and the toggle retry spacing (rows hold or fire these themselves).
    private let wait: Schedule
    private let attachRequest: AttachRequest
    private let shim: @Sendable () -> DchShimBackend?
    private let dchVersion: @Sendable (String) -> [Int]?
    private let toggle: Toggle
    private let turn: Turn
    private let letGo: LetGo
    /// #2662: every active and passive flip runs on this one chain, in the order the gate asked for them.
    private var lastFlip: Task<Void, Never>?                 // guarded by `lock`
    private let lock = NSLock()
    private var streams: [String: TermStream] = [:]   // guarded by `lock`
    private var nextID = 0                        // guarded by `lock`
    /// The overflow reattaches still running, by a running number (each removes itself when done).
    private var reattaches: [Int: Task<Void, Never>] = [:]   // guarded by `lock`
    private var nextReattach = 0                             // guarded by `lock`
    private struct RateKey: Hashable { let ext: String; let session: String }
    /// The last attach that passed the rate gate, per extension and session (pruned past attachInterval on each check).
    private var lastAttach: [RateKey: TimeInterval] = [:]    // guarded by `lock`
    private let now: @Sendable () -> TimeInterval
    private let center: NotificationCenter?
    private var revokeObserver: NSObjectProtocol?
    /// #2662 n1: the frontmost reader (its first answer only), the front pid, and each live connection's peer pid.
    private let frontmost: Frontmost
    private var front: pid_t?                               // guarded by `lock`
    /// n5: a notification set `front`; the init read (late when made off main) never overwrites it. Guarded by `lock`.
    private var frontNoted = false
    /// n5: Prosper's own pid (the front after didBecomeActive); a seam so rows can keep it apart from the test process.
    private let own: pid_t
    private var peers: [UInt64: pid_t] = [:]                 // guarded by `lock`
    private let workspace: NotificationCenter?
    private var activationObservers: [(NotificationCenter, NSObjectProtocol)] = []

    init(grants: ExtensionGrantStore, audit: ExtensionAuditLog?, pusher: ExtensionTerminalPusher,
         sessions: ExtensionTerminalSessions, spawn: @escaping Spawner = ExtensionTerminalStreams.liveSpawn,
         signal: @escaping Signaller = ExtensionTerminalStreams.liveSignal,
         schedule: @escaping Schedule = ExtensionTerminalStreams.liveSchedule,
         wait: @escaping Schedule = ExtensionTerminalStreams.liveSchedule,
         attachRequest: @escaping AttachRequest = ExtensionTerminalStreams.liveAttachRequest,
         shim: @escaping @Sendable () -> DchShimBackend? = ExtensionTerminalStreams.liveShim,
         dchVersion: @escaping @Sendable (String) -> [Int]? = ExtensionTerminalStreams.liveVersion,
         toggle: @escaping Toggle = ExtensionTerminalStreams.liveToggle,
         turn: @escaping Turn = ExtensionTerminalStreams.liveTurn,
         letGo: @escaping LetGo = ExtensionTerminalStreams.liveLetGo,
         now:@escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         center: NotificationCenter? = .default,
         frontmost: @escaping Frontmost = ExtensionTerminalStreams.liveFrontmost,
         workspace: NotificationCenter? = ExtensionTerminalStreams.liveWorkspaceCenter,
         own: pid_t = ExtensionTerminalStreams.ownPid) {
        self.grants = grants
        self.audit = audit
        self.pusher = pusher
        self.sessions = sessions
        self.spawn = spawn
        self.signal = signal
        self.schedule = schedule
        self.wait = wait
        self.attachRequest = attachRequest
        self.shim = shim
        self.dchVersion = dchVersion
        self.toggle = toggle
        self.turn = turn
        self.letGo = letGo
        self.now = now
        self.center = center
        self.frontmost = frontmost
        self.workspace = workspace
        self.own = own
        // The user revoked terminal.read (the switch, Revoke all, uninstall, untrust): that extension's streams close.
        // #2662: terminal.write alone: its active streams go passive (input stops now, the toggle next turn).
        revokeObserver = center?.addObserver(forName: ExtensionGrantStore.didRevoke, object: nil, queue: nil) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String, let names = note.userInfo?["grants"] as? [String] else { return }
            if names.contains(Grant.terminalRead.rawValue) {
                self?.close(extension: id, .grantRevoked)
            } else if names.contains(Grant.terminalWrite.rawValue) {
                self?.regate(extension: id)
            }
        }
        // #2662 n1: any app activating (another app, the extension's own, Prosper) and Prosper resigning or becoming
        // active: the front is set from the notification and every active-mode stream's gate is checked again.
        // n5: never by reading frontmostApplication here, which lags the notification (#431): switching away from the
        // extension's app could read its pid again and leave the gate open while another app is in front.
        var observed: [(NotificationCenter, NSObjectProtocol)] = []
        if let workspace {
            observed.append((workspace, workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                              object: nil, queue: nil) { [weak self] note in
                // the activated app, from the note itself; none named: nothing is known to be in front (fail closed)
                self?.frontChanged(pid: ExtensionTerminalStreams.activatedPid(note))
            }))
        }
        if let center {
            // Prosper resigned: nothing known in front until the next didActivateApplication lands (only while the
            // front is still Prosper's own: `prosperResigned`)
            observed.append((center, center.addObserver(forName: Self.appResignedActive, object: nil, queue: nil) { [weak self] _ in
                self?.prosperResigned()
            }))
            // Prosper itself in front: its own pid, which is never an extension's peer, so every gate shuts
            observed.append((center, center.addObserver(forName: Self.appBecameActive, object: nil, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.frontChanged(pid: self.own)
            }))
        }
        activationObservers = observed
        // The first answer, the only read of the reader: at once on main (rows, the app's launch wiring), else on the
        // next main turn (shut until then). A notification that landed first wins over it.
        if Thread.isMainThread {
            firstFront(frontmost())
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.firstFront(self.frontmost())
            }
        }
    }

    /// #2662 n5: the pid of the app a didActivateApplication note names (NSWorkspace.applicationUserInfoKey), nil when
    /// it names none.
    static func activatedPid(_ note: Notification) -> pid_t? {
        (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
    }
    /// #2662 n5: Prosper's own pid (the front while Prosper is active; the default of `own`).
    static let ownPid: pid_t = ProcessInfo.processInfo.processIdentifier

    /// #2662 n5: Prosper resigned active. The front becomes nil only while it is still Prosper's own pid: any other value
    /// came from an activation note that landed first (NSWorkspace's center and Prosper's are not ordered), and stays.
    /// No gate changes here: Prosper's pid is never a peer, so every gate is already shut while it is in front.
    private func prosperResigned() {
        lock.withLock {
            guard front == own else { return }
            front = nil
            frontNoted = true
        }
    }

    /// The front pid, for rows.
    var currentFront: pid_t? { lock.withLock { front } }

    /// The reader's first answer, kept unless a notification already set the front (internal for rows: the off-main
    /// init's late read is this call on the next main turn).
    func firstFront(_ pid: pid_t?) {
        let ids: [String]? = lock.withLock {
            guard !frontNoted else { return nil }
            front = pid
            return streams.values.filter(\.wantsActive).map(\.id)
        }
        for s in (ids ?? []).sorted() { regate(s) }
    }

    deinit {
        if let revokeObserver { center?.removeObserver(revokeObserver) }
        for (c, o) in activationObservers { c.removeObserver(o) }
    }

    /// The dispatch's handlers for terminal.ack and (#2662) terminal.input, terminal.focus and terminal.resize (the
    /// connection-free ops).
    func handlers() -> [Op: ExtensionXPCDispatch.Handler] {
        let streams = self
        return [.terminalAck: { request, holder in streams.ack(request, holder) },
                .terminalInput: { request, holder in streams.input(request, holder) },
                .terminalFocus: { request, holder in streams.focus(request, holder) },
                .terminalResize: { request, holder in streams.resize(request, holder) }]
    }

    /// The dispatch's connection handlers for terminal.attach (a stream's pushes go to the connection it was opened on)
    /// and (#2674) terminal.detach (only a stream that connection attached).
    func connectionHandlers() -> [Op: ExtensionXPCDispatch.ConnectionHandler] {
        let streams = self
        return [.terminalAttach: { request, holder, connection in await streams.attach(request, holder, connection: connection) },
                .terminalDetach: { request, _, connection in streams.detach(request, connection: connection) }]
    }

    // MARK: rows

    var count: Int { lock.withLock { streams.count } }
    func pid(of stream: String) -> pid_t? { lock.withLock { streams[stream]?.client?.pid } }
    func unacked(of stream: String) -> Int? { lock.withLock { streams[stream]?.unacked } }
    func buffered(of stream: String) -> Int? { lock.withLock { streams[stream]?.buffer.count } }
    /// Waits for every overflow reattach running now (and any it leads to) to finish.
    func reattachesSettled() async {
        while let task = lock.withLock({ reattaches.values.first }) { await task.value }
    }
    /// #2662: whether the stream takes input now (the gate held and the active toggle exited 0).
    func isActive(_ stream: String) -> Bool { lock.withLock { streams[stream].map { $0.target && $0.activeAtDch } ?? false } }
    /// #2662: waits for every flip queued now (and any queued while it waits) to finish.
    func flipsSettled() async {
        var seen: Task<Void, Never>?
        while let task = lock.withLock({ lastFlip }), task != seen {
            await task.value
            seen = task
        }
    }

    // MARK: terminal.attach

    static let attachArgsMessage = "terminal.attach needs {session, cols, rows, mode}: a session name, cols and rows 1...1000, mode passive or active"
    static let noPassiveMessage = "this session's dch cannot attach passive"

    /// `terminal.attach{session, cols, rows, mode}` -> `{stream, cols, rows}` or a typed error, in this order: the
    /// arguments (failed), a live local session of that name (not_found), a remote one (unsupported), its terminal.read
    /// scope and (#2662, mode active) its terminal.write scope (out_of_scope), one attach per extension and session every 2 s, the per-extension then
    /// per-app cap (all three rate_limited), then the spawn (failed) and its passive toggle (unsupported: no passive
    /// here, or the toggle did not exit 0). The grants themselves were checked by the dispatch (terminal.write too for
    /// mode active). Every refusal writes one audit line. An active stream starts passive; the focus gate flips it.
    func attach(_ request: Request, _ holder: GrantHolder, connection: UInt64) async -> Reply.Outcome {
        let op = request.op.rawValue, a = request.args
        guard let session = a["session"]?.stringValue, !session.isEmpty,
              let cols = a["cols"]?.intValue, Self.sizeRange.contains(cols),
              let rows = a["rows"]?.intValue, Self.sizeRange.contains(rows),
              let mode = a["mode"]?.stringValue, mode == "passive" || mode == "active" else {
            return refuse(holder, op, session: a["session"]?.stringValue, .failed, Self.attachArgsMessage)
        }
        func refused(_ code: ErrorCode, _ message: String) -> Reply.Outcome {
            refuse(holder, op, session: session, code, message)
        }
        let active = mode == "active"
        guard let target = await sessions.session(named: session) else {
            return refused(.notFound, "no live session has that name")
        }
        guard AgentTerminalSpawn.remoteHost(target.key) == nil else {
            return refused(.unsupported, "a remote session's terminal is not attachable yet")
        }
        let scope: GrantScope = holder.isSystem ? .all : grants.scope(holder.id, .terminalRead)
        guard scope.covers(target.subject) else {
            return refused(.outOfScope, "the session is outside the grant's scope")
        }
        if active, !holder.isSystem, !grants.scope(holder.id, .terminalWrite).covers(target.subject) {
            return refused(.outOfScope, "the session is outside terminal.write's scope")
        }
        // The slot is taken before the spawn, so two attaches racing never pass a cap (or the rate) together.
        let t = now(), rateKey = RateKey(ext: holder.id, session: session)
        let reserved: Result<String, ReplyError> = lock.withLock {
            lastAttach = lastAttach.filter { t - $0.value < Self.attachInterval }
            guard lastAttach[rateKey] == nil else {
                return .failure(ReplyError(code: .rateLimited, message: "at most one terminal.attach per session every 2 s"))
            }
            guard streams.values.filter({ $0.ext == holder.id }).count < Self.perExtension else {
                return .failure(ReplyError(code: .rateLimited, message: "at most \(Self.perExtension) terminal streams per extension"))
            }
            guard streams.count < Self.perApp else {
                return .failure(ReplyError(code: .rateLimited, message: "at most \(Self.perApp) extension terminal streams in all"))
            }
            lastAttach[rateKey] = t
            nextID += 1
            let id = "t\(nextID)"
            streams[id] = TermStream(id: id, ext: holder.id, connection: connection, session: session, key: target.key,
                                 cols: cols, rows: rows, holder: holder, wantsActive: active, peer: peers[connection])
            return .success(id)
        }
        let id: String
        switch reserved {
        case .failure(let e): return refused(e.code, e.message)
        case .success(let s): id = s
        }
        let started = await start(id)
        guard started == .live else {
            // Whatever client the stream still holds goes with it (end() signals a client once, an exited one never).
            let removed = lock.withLock { streams.removeValue(forKey: id) }
            if let c = removed?.client { end(c) }
            switch started {
            case .noPassive: return refused(.unsupported, Self.noPassiveMessage)
            case .gone: return refused(.failed, "the stream closed while it attached")
            case .live, .failed: return refused(.failed, "the terminal client did not start")
            }
        }
        // The connection ended while this attach ran (its invalidation cancels the request before it closes the
        // connection's streams): a stream reserved after that close would outlive it, so it closes here.
        if Task.isCancelled {
            close({ $0.id == id }, .extensionExited)
            return .failure(ReplyError(code: .failed, message: "the connection ended"))
        }
        Self.log.notice("terminal stream \(id, privacy: .public) attached \(mode, privacy: .public) for \(holder.id, privacy: .public)")
        return .success(.object(["stream": .string(id), "cols": .int(cols), "rows": .int(rows)]))
    }

    /// How a start ended.
    enum Started: Sendable, Equatable {
        /// The client runs and is passive: its bytes go out.
        case live
        /// The spawn threw or the client has no pid.
        case failed
        /// No passive for this session (a shim without passive and active, or dch older than 1.130.0), or the toggle
        /// exited non-zero or timed out: the client was ended.
        case noPassive
        /// The stream closed (or its client exited) while it started: the client, when it still runs, was ended.
        case gone
    }

    /// Spawns stream `id`'s client (the backend's plain attach), runs it, and toggles that pid passive; only an exit 0
    /// makes the stream live. Any other end leaves the stream with no client.
    private func start(_ id: String) async -> Started {
        guard let s = lock.withLock({ streams[id] }) else { return .gone }
        let shim = self.shim()   // one read: the attach and its toggle go to the same backend
        let request = attachRequest(s.key, s.cols, s.rows, shim)
        let holder = ClientBox()
        let io = AgentTerminalIO(
            output: { [weak self] bytes in
                guard let self, let c = holder.client else { return }
                self.received(bytes, stream: id, from: c)
            },
            exit: { [weak self] _ in
                guard let self, let c = holder.client else { return }
                self.exited(c, stream: id)
            })
        guard let child = try? spawn(request, io) else { return .failed }
        guard let pid = child.clientPid, pid > 1 else { return .failed }
        let client = Client(pid: pid, child: child)
        holder.client = client
        let kept: Bool = lock.withLock {
            guard streams[id] != nil, streams[id]?.client == nil else { return false }
            streams[id]?.client = client
            streams[id]?.passive = false
            // #2662: a new client starts passive; the gate flips it once it is live.
            streams[id]?.target = false
            streams[id]?.activeAtDch = false
            streams[id]?.passiveFlip = nil
            return true
        }
        guard kept else {
            end(client)
            return .gone
        }
        child.run()
        // dch has no attach-time passive: the toggle flips this running client by its pid (AgentTerminalController
        // .setPassive's form). Its bytes wait in the buffer until that exits 0.
        let flip = Self.passiveToggle(s.key, pid: pid, attach: request, shim: shim, dchVersion: dchVersion)
        var status: Int32?
        if let flip {
            // Right after the spawn the client may not be registered yet (`--pid` would find no client): wait for its
            // first output, at most registerWait, and run a toggle that exits non-zero again, toggleRetry apart.
            await client.firstOutput(within: Self.registerWait, timer: wait)
            for run in 0..<Self.toggleTries {
                if run > 0 { await pause(Self.toggleRetry) }
                // A stream closed, or a client gone, meanwhile: no further run (the check below answers .gone).
                guard lock.withLock({ streams[id]?.client === client }) else { break }
                status = await toggle(flip)
                // 0 is done; nil (timed out, already bounded at 4 s) is not run again.
                guard let exit = status, exit != 0 else { break }
            }
        }
        guard status == 0 else {
            // Ended here only while the stream still holds it: a close meanwhile already ended it, an exit reaped it.
            let held: Bool = lock.withLock {
                guard streams[id]?.client === client else { return false }
                streams[id]?.client = nil
                return true
            }
            // Not held any more: whoever took it ended it (end() is once) or it exited (end() skips it); otherwise it
            // is ended here, so no path leaves an unsignalled active client.
            guard held else { end(client); return .gone }
            end(client)
            let why = flip == nil ? "no passive here" : status.map { "exit \($0)" } ?? "timed out"
            Self.log.notice("terminal stream \(id, privacy: .public): the passive toggle failed (\(why, privacy: .public))")
            return .noPassive
        }
        enum Live { case lost, live, resync, restart }
        let live: Live = lock.withLock {
            guard var s = streams[id], s.client === client else { return .lost }
            // #2662 r4: an overflow before this toggle exited 0 dropped dch's attach redraw, so what waits is
            // mid-stream. Once (not again for the client that brings): a fresh client for a clean redraw.
            let redraw = s.redrawLost && !s.redrawRetry
            s.redrawRetry = redraw
            s.redrawLost = false
            if redraw {
                s.buffer.removeAll()
                s.client = nil
                // The extension does not know a stream its attach has not answered yet: no push for it (q1689). The
                // attach starts the fresh client itself before it replies; only a known stream is resynced.
                guard s.announced else {
                    streams[id] = s
                    return .restart
                }
                streams[id] = s
                pusher.push(.terminalResync, data: .object(["stream": .string(id)]), to: s.connection)
                return .resync
            }
            s.passive = true
            s.announced = true
            s.passiveFlip = flip
            streams[id] = s
            pumpLocked(id)
            return .live
        }
        // Not the stream's any more: whoever took it away (a close) ended it, or it exited; else it is ended here.
        guard live != .lost else { end(client); return .gone }
        if live == .restart {
            Self.log.notice("terminal stream \(id, privacy: .public) lost its attach redraw before its reply: a fresh client")
            end(client)
            return await start(id)
        }
        if live == .resync {
            Self.log.notice("terminal stream \(id, privacy: .public) lost its attach redraw: resync and reattach")
            end(client)
            reattachLater(id)
        } else {
            regate(id)   // #2662: a reattached active stream whose gate still holds goes active again
        }
        return .live
    }

    /// The reattach runs on its own task, never on the pty read or the attach that found it needed.
    private func reattachLater(_ id: String) {
        track { [weak self] in await self?.reattach(id) }
    }

    /// Runs `body` on its own task, kept until done (reattachesSettled waits for it: reattaches and #2662's closes of
    /// an active client).
    private func track(_ body: @escaping @Sendable () async -> Void) {
        lock.withLock {
            nextReattach += 1
            let n = nextReattach
            reattaches[n] = Task { [weak self] in
                await body()
                self?.reattachDone(n)
            }
        }
    }

    /// `seconds` on the wait seam.
    private func pause(_ seconds: TimeInterval) async {
        let wait = self.wait
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in wait(seconds) { c.resume() } }
    }

    /// Set once, before the client runs, so its callbacks find the client they came from.
    private final class ClientBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _client: Client?
        var client: Client? {
            get { lock.withLock { _client } }
            set { lock.withLock { _client = newValue } }
        }
    }

    // MARK: output and backpressure

    /// Bytes read from `client`'s pty. Never blocks the read: they go into the stream's buffer and out as far as the
    /// credit allows. A client that is no longer the stream's (a reattach replaced it, the stream closed) is drained
    /// and dropped. Past the buffer cap the buffer is dropped; on a passive stream resync is sent and the stream
    /// reattached passive too.
    private func received(_ bytes: [UInt8], stream id: String, from client: Client) {
        guard !bytes.isEmpty else { return }
        client.noteOutput()   // the client is registered: its toggle may run
        let overflowed: Client? = lock.withLock {
            guard var s = streams[id], s.client === client else { return nil }
            s.buffer.append(bytes)
            if s.buffer.count > Self.bufferMax {
                s.buffer.removeAll()
                // Not passive yet (its toggle, or a reattach's, still runs): none of it went out, so there is nothing
                // to resync and no reattach; the client stays and the drop is all.
                guard s.passive else {
                    s.redrawLost = true   // #2662 r4: dch's attach redraw went with it
                    streams[id] = s
                    return nil
                }
                // #2662: the new client starts passive; an active one ending here lets the user's pane size back.
                if s.activeAtDch { letGo(s.key) }
                s.target = false
                s.activeAtDch = false
                s.client = nil
                streams[id] = s
                pusher.push(.terminalResync, data: .object(["stream": .string(id)]), to: s.connection)
                return client
            }
            streams[id] = s
            pumpLocked(id)
            return nil
        }
        guard let old = overflowed else { return }
        Self.log.notice("terminal stream \(id, privacy: .public) over its buffer: resync and reattach")
        end(old)
        // The pty read never waits on the toggle: the reattach runs on its own task.
        reattachLater(id)
    }

    /// A new client for stream `id` after an overflow, toggled passive like the first. Anything but live closes the
    /// stream with one audit line (a stream already gone writes none).
    private func reattach(_ id: String) async {
        let started = await start(id)
        guard started != .live else { return }
        let gone = lock.withLock { streams.removeValue(forKey: id) }
        if let gone {
            if let c = gone.client { end(c) }
            audit?.append(ext: gone.ext, grant: Grant.terminalRead.rawValue, op: Self.detachedOp, session: gone.session,
                          outcome: "ok", detail: .reason(Ending.reattachFailed.rawValue))
        }
    }

    private func reattachDone(_ n: Int) {
        _ = lock.withLock { reattaches.removeValue(forKey: n) }
    }

    /// Sends what the credit allows: chunks of at most chunkMax, never more than unackedMax unacknowledged.
    private func pumpLocked(_ id: String) {
        guard var s = streams[id], s.passive else { return }
        while s.buffer.count > 0, s.unacked < Self.unackedMax {
            let n = min(Self.chunkMax, Self.unackedMax - s.unacked, s.buffer.count)
            let chunk = s.buffer.take(n)
            s.seq += 1
            s.unacked += n
            pusher.push(.terminalOutput, data: .object(["stream": .string(id), "seq": .int(s.seq),
                                                        "data": .string(Data(chunk).base64EncodedString())]),
                        to: s.connection)
        }
        streams[id] = s
    }

    static let ackArgsMessage = "terminal.ack needs {stream, bytes}: a stream id and a positive byte count"

    /// `terminal.ack{stream, bytes}` -> `{stream, unacked}`: credits the stream and sends what that allows. A stream
    /// this extension does not hold is not_found; more bytes than are unacknowledged is failed.
    func ack(_ request: Request, _ holder: GrantHolder) -> Reply.Outcome {
        guard let id = request.args["stream"]?.stringValue, let bytes = request.args["bytes"]?.intValue, bytes >= 1 else {
            return .failure(ReplyError(code: .failed, message: Self.ackArgsMessage))
        }
        return lock.withLock {
            guard let s = streams[id], s.ext == holder.id else {
                return .failure(ReplyError(code: .notFound, message: "no such terminal stream"))
            }
            guard bytes <= s.unacked else {
                return .failure(ReplyError(code: .failed, message: "the ack is over the \(s.unacked) unacknowledged bytes"))
            }
            streams[id]?.unacked = s.unacked - bytes
            pumpLocked(id)
            return .success(.object(["stream": .string(id), "unacked": .int(streams[id]?.unacked ?? 0)]))
        }
    }

    // MARK: active mode (#2662)

    /// Checks the focus gate of every stream of extension `id` again (terminal.write was revoked).
    func regate(extension id: String) {
        let ids = lock.withLock { streams.values.filter { $0.ext == id }.map(\.id) }
        for s in ids.sorted() { regate(s) }
    }

    /// #2662 n1: an application activated, or Prosper resigned or became active: the front becomes `pid` (from the
    /// notification, n5) and every active-mode stream's gate is checked again (one that lost the front closes its
    /// input now, its toggle next turn).
    private func frontChanged(pid: pid_t?) {
        let ids = lock.withLock {
            front = pid
            frontNoted = true
            return streams.values.filter(\.wantsActive).map(\.id)
        }
        for s in ids.sorted() { regate(s) }
    }

    /// Checks stream `id`'s focus gate: active only while it was attached active, the extension said focused, it is
    /// live (passive toggle done, a client held) and terminal.write is still granted. A change takes effect for input
    /// at once (closing stops it here); the toggle that follows it starts on the next turn, on the flip chain.
    private func regate(_ id: String) {
        guard let holder = lock.withLock({ streams[id]?.holder }) else { return }
        // Read outside the table lock: the grant store posts its revoke from inside its own calls.
        let write = grants.isGranted(holder, .terminalWrite)
        let flip: Bool? = lock.withLock {
            guard var s = streams[id] else { return nil }
            // n1: Prosper's own check that the extension's app is frontmost (section 3, Focus), beside its claim
            let frontmost = s.peer != nil && s.peer == front
            let open = s.wantsActive && s.focused && frontmost && s.passive && s.client != nil && write
            guard open != s.target else { return nil }
            s.target = open
            s.dropAudited = false
            streams[id] = s
            return open
        }
        guard let on = flip else { return }
        turn { [weak self] in self?.queueFlip(id, on) }
    }

    /// Queues one flip of stream `id` after every earlier one.
    private func queueFlip(_ id: String, _ on: Bool) {
        lock.withLock {
            let previous = lastFlip
            lastFlip = Task { [weak self] in
                await previous?.value
                await self?.flip(id, on)
            }
        }
    }

    /// Runs the active (`on`) or passive toggle of stream `id`'s client, when the gate still asks for it. Active: once
    /// it exits 0 the stream takes input and its own size goes to the pty (dch takes an active client's size at its
    /// next resize). Passive: once it exits 0 the Agents window is told (letGo) so the user's pane re-sends its size;
    /// one that does not exit 0 ends the client, so it never stays active.
    private func flip(_ id: String, _ on: Bool) async {
        guard let s = lock.withLock({ streams[id] }), s.target == on, s.activeAtDch != on, let client = s.client,
              let passive = s.passiveFlip else { return }
        if on {
            let status = await toggle(Self.activeToggle(of: passive))
            let size: Size? = lock.withLock {
                guard status == 0, streams[id]?.client === client else { return nil }
                streams[id]?.activeAtDch = true
                // n2: a new active period: its first written input writes the ok line (a drop burst ends at a write
                // or a gate change, not here)
                streams[id]?.writeAudited = false
                return streams[id].map { Size(cols: $0.cols, rows: $0.rows) }
            }
            guard let size else {
                Self.log.notice("terminal stream \(id, privacy: .public): the active toggle failed")
                return
            }
            client.child.resize(cols: size.cols, rows: size.rows)
            // The gate closed while the toggle ran: the passive flip it queued runs next on the chain.
            return
        }
        let status = await toggle(passive)
        let failed: Bool? = lock.withLock {
            guard streams[id]?.client === client else { return nil }
            if status == 0 {
                streams[id]?.activeAtDch = false
                return false
            }
            return true
        }
        if failed == false { letGo(s.key) }
        // ended at once: a second passive toggle before the TERM would only fail again
        if failed == true { close({ $0.id == id }, .passiveFailed, toggleFirst: false) }
    }

    static let inputArgsMessage = "terminal.input needs {stream, data}: a stream id and base64 bytes"

    /// `terminal.input{stream, data}` -> `{stream, written}`: base64 bytes for the client's pty, at most 64 KiB
    /// (failed) and 1 MiB/s per stream (rate_limited; dropped input counts too). terminal.write was checked by the
    /// dispatch, and its revoke closes the gate. Written only while the stream is active, the first write of each
    /// active period with one ok audit line; otherwise dropped (`written: 0, dropped: true`) with one audit line for
    /// the burst (the first drop after a write or a gate change). A stream this extension does not hold is not_found.
    func input(_ request: Request, _ holder: GrantHolder) -> Reply.Outcome {
        guard let id = request.args["stream"]?.stringValue, let text = request.args["data"]?.stringValue,
              let data = Data(base64Encoded: text), !data.isEmpty else {
            return .failure(ReplyError(code: .failed, message: Self.inputArgsMessage))
        }
        guard data.count <= Self.inputMax else {
            return .failure(ReplyError(code: .failed, message: "terminal.input is at most \(Self.inputMax) bytes a message"))
        }
        let t = now()
        enum Take { case missing, limited, write(Client, audit: Bool, session: String), drop(audit: Bool, session: String) }
        let take: Take = lock.withLock {
            guard var s = streams[id], s.ext == holder.id else { return .missing }
            if s.rateStart < 0 || t - s.rateStart >= 1 || t < s.rateStart {
                s.rateStart = t
                s.rateBytes = 0
            }
            guard s.rateBytes + data.count <= Self.inputPerSecond else { return .limited }
            s.rateBytes += data.count
            if s.target, s.activeAtDch, let c = s.client {
                s.dropAudited = false
                let first = !s.writeAudited
                s.writeAudited = true
                streams[id] = s
                return .write(c, audit: first, session: s.session)
            }
            let first = !s.dropAudited
            s.dropAudited = true
            streams[id] = s
            return .drop(audit: first, session: s.session)
        }
        switch take {
        case .missing:
            return .failure(ReplyError(code: .notFound, message: "no such terminal stream"))
        case .limited:
            return .failure(ReplyError(code: .rateLimited, message: "at most \(Self.inputPerSecond) input bytes a second per stream"))
        case .write(let c, let first, let session):
            c.child.write([UInt8](data))
            // n2: the extension typed into the session: one ok line per active period, never per keystroke
            if first {
                audit?.append(ext: holder.id, grant: Grant.terminalWrite.rawValue, op: Self.inputOp, session: session,
                              outcome: "ok")
            }
            return .success(.object(["stream": .string(id), "written": .int(data.count)]))
        case .drop(let first, let session):
            if first {
                audit?.append(ext: holder.id, grant: Grant.terminalWrite.rawValue, op: Self.inputOp, session: session,
                              outcome: "dropped", detail: .reason("not active"))
            }
            return .success(.object(["stream": .string(id), "written": .int(0), "dropped": .bool(true)]))
        }
    }

    static let focusArgsMessage = "terminal.focus needs {stream, focused}: a stream id and true or false"

    /// `terminal.focus{stream, focused}` -> `{stream, focused}`: the extension's scene window became key (true) or
    /// stopped being key (false). Only a stream attached active takes it (failed otherwise); the gate is checked again.
    func focus(_ request: Request, _ holder: GrantHolder) -> Reply.Outcome {
        guard let id = request.args["stream"]?.stringValue, let focused = request.args["focused"]?.boolValue else {
            return .failure(ReplyError(code: .failed, message: Self.focusArgsMessage))
        }
        let found: ReplyError? = lock.withLock {
            guard let s = streams[id], s.ext == holder.id else {
                return ReplyError(code: .notFound, message: "no such terminal stream")
            }
            guard s.wantsActive else {
                return ReplyError(code: .failed, message: "terminal.focus is for a stream attached with mode active")
            }
            streams[id]?.focused = focused
            return nil
        }
        if let found { return .failure(found) }
        regate(id)
        return .success(.object(["stream": .string(id), "focused": .bool(focused)]))
    }

    static let resizeArgsMessage = "terminal.resize needs {stream, cols, rows}: a stream id, cols and rows 1...1000"

    /// `terminal.resize{stream, cols, rows}` -> `{stream, cols, rows}`: applied to the client's pty at once (a passive
    /// client's size changes nothing the session sees) and kept for a reattach.
    func resize(_ request: Request, _ holder: GrantHolder) -> Reply.Outcome {
        guard let id = request.args["stream"]?.stringValue,
              let cols = request.args["cols"]?.intValue, Self.sizeRange.contains(cols),
              let rows = request.args["rows"]?.intValue, Self.sizeRange.contains(rows) else {
            return .failure(ReplyError(code: .failed, message: Self.resizeArgsMessage))
        }
        let client: Result<Client?, ReplyError> = lock.withLock {
            guard let s = streams[id], s.ext == holder.id else {
                return .failure(ReplyError(code: .notFound, message: "no such terminal stream"))
            }
            streams[id]?.cols = cols
            streams[id]?.rows = rows
            return .success(s.client)
        }
        switch client {
        case .failure(let e): return .failure(e)
        case .success(let c): c?.child.resize(cols: cols, rows: rows)
        }
        return .success(.object(["stream": .string(id), "cols": .int(cols), "rows": .int(rows)]))
    }

    // MARK: death

    /// `client` exited (reaped). The stream it served, when it still does, closes: the session ended or dch quit. A
    /// stream the extension knows writes one `terminal.detached` line, so its next ack's not_found has a reason in the
    /// log (an attach still running answers its own refusal instead).
    private func exited(_ client: Client, stream id: String) {
        client.exited = true
        let ended: TermStream? = lock.withLock {
            guard let s = streams[id], s.client === client else { return nil }
            streams[id] = nil
            return s
        }
        guard let ended, ended.announced else { return }
        audit?.append(ext: ended.ext, grant: Grant.terminalRead.rawValue, op: Self.detachedOp, session: ended.session,
                      outcome: "ok", detail: .reason(Ending.sessionEnded.rawValue))
        Self.log.notice("terminal stream \(id, privacy: .public) closed: its client exited")
    }

    /// The XPC connection `connection` ended (ConnectionService's invalidation path): its streams close, each
    /// recorded client pid gets SIGTERM then SIGKILL 1 s later, and one audit line per extension.
    func connectionEnded(_ connection: UInt64) {
        _ = lock.withLock { peers.removeValue(forKey: connection) }
        close({ $0.connection == connection }, .extensionExited)
    }

    static let detachArgsMessage = "terminal.detach needs {stream}: a stream id"

    /// #2674: `terminal.detach{stream}` -> `{detached: true}`: the extension closed the pane showing stream `stream`.
    /// It closes exactly as a connection's end closes each of its streams (`close`): out of the table at once (its
    /// output is dropped from then on and its slot in the per-extension and per-app caps is free), an active client
    /// flipped passive first, then TERM and KILL by its recorded pid, the user's pane told to take its size back, one
    /// `terminal.detached` audit line ("extension detached"). Only a stream attached on this same connection: another
    /// connection's (another extension's, or this one's other connection) and an unknown or already closed id are
    /// not_found, and nothing of theirs is touched. terminal.read was checked by the dispatch.
    func detach(_ request: Request, connection: UInt64) -> Reply.Outcome {
        guard let id = request.args["stream"]?.stringValue, !id.isEmpty else {
            return .failure(ReplyError(code: .failed, message: Self.detachArgsMessage))
        }
        guard close({ $0.id == id && $0.connection == connection }, .extensionDetached) > 0 else {
            return .failure(ReplyError(code: .notFound, message: "no such terminal stream"))
        }
        Self.log.notice("terminal stream \(id, privacy: .public) detached by its extension")
        return .success(.object(["detached": .bool(true)]))
    }

    /// #2662 n1: the XPC connection `connection` was accepted from process `pid` (NSXPCConnection.processIdentifier,
    /// ExtensionXPCHost's accept). A stream it attaches goes active only while that pid is the frontmost application's.
    func connectionOpened(_ connection: UInt64, peer pid: pid_t) {
        guard pid > 0 else { return }
        lock.withLock { peers[connection] = pid }
    }

    /// Every stream of extension `id` closes the same way (terminal.read revoked).
    func close(extension id: String, _ why: Ending) {
        close({ $0.ext == id }, why)
    }

    /// Closes every stream `match` picks; returns how many it closed (#2674: detach answers not_found on 0).
    @discardableResult
    private func close(_ match: (TermStream) -> Bool, _ why: Ending, toggleFirst: Bool = true) -> Int {
        let gone: [TermStream] = lock.withLock {
            let hit = streams.values.filter(match)
            for s in hit { streams[s.id] = nil }
            return hit.sorted { $0.id < $1.id }
        }
        guard !gone.isEmpty else { return 0 }
        for s in gone {
            guard let c = s.client else { continue }
            // #2662, section 5: an active client is flipped passive first (one toggle, bounded by the toggle itself:
            // AgentTerminalController.runPassiveToggle's DchCommand.bounded; its answer is not waited for past that),
            // then TERM, then KILL; the user's pane is told to take its size back.
            guard s.activeAtDch, let passive = s.passiveFlip else {
                end(c)
                // r1: the active toggle may be running (the gate held, its exit not in yet): the pane takes its size back
                if s.target { letGo(s.key) }
                continue
            }
            let key = s.key
            guard toggleFirst else { end(c); letGo(key); continue }
            track { [weak self] in
                _ = await self?.toggle(passive)
                self?.end(c)
                self?.letGo(key)
            }
        }
        for ext in Set(gone.map(\.ext)).sorted() {
            let names = gone.filter { $0.ext == ext }.map(\.session)
            audit?.append(ext: ext, grant: Grant.terminalRead.rawValue, op: Self.detachedOp,
                          session: names.count == 1 ? names.first : nil, outcome: "ok", detail: .reason(why.rawValue))
        }
        Self.log.notice("terminal streams closed: \(gone.count) (\(why.rawValue, privacy: .public))")
        return gone.count
    }

    /// SIGTERM to `client`'s recorded pid, then SIGKILL `killAfter` later unless it exited meanwhile. Only that pid:
    /// never 0, 1 or a negative (a group), never a pattern; never a client that exited (reaped: its pid may be another
    /// process's now); and each client once, whichever paths reach it.
    private func end(_ client: Client) {
        let pid = client.pid
        guard pid > 1 else { return }
        guard !client.exited else { return }
        guard client.markEnded() else { return }
        let signal = self.signal
        signal(pid, SIGTERM)
        schedule(Self.killAfter) {
            guard !client.exited else { return }
            signal(pid, SIGKILL)
        }
    }

    /// A refusal: its one audit line (the code as the reason) and the error.
    private func refuse(_ holder: GrantHolder, _ op: String, session: String?, _ code: ErrorCode,
                        _ message: String) -> Reply.Outcome {
        audit?.append(ext: holder.id, grant: Grant.terminalRead.rawValue, op: op, session: session, outcome: "refused",
                      detail: .reason(code.rawValue))
        return .failure(ReplyError(code: code, message: message))
    }
}
