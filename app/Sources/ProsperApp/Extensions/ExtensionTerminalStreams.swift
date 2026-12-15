import Darwin
import Foundation
import os
import ProsperExtensionKit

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
// its own (the session ended) closes its stream with one audit line. 4b (#2662): active mode, the focus gate, input,
// resize and the held size.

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

    /// Why a stream closed, as its audit line says it.
    enum Ending: String, Sendable {
        case extensionExited = "extension exited"
        case grantRevoked = "grant revoked"
        case reattachFailed = "reattach failed"
        /// The client exited on its own: the session ended or dch quit.
        case sessionEnded = "session ended"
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
        return AgentTerminalSpawn(exe: r.exe, args: ["--passive", key.name, "--pid", String(pid)], env: r.env,
                                  cols: r.cols, rows: r.rows)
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
        let cols: Int
        let rows: Int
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

    init(grants: ExtensionGrantStore, audit: ExtensionAuditLog?, pusher: ExtensionTerminalPusher,
         sessions: ExtensionTerminalSessions, spawn: @escaping Spawner = ExtensionTerminalStreams.liveSpawn,
         signal: @escaping Signaller = ExtensionTerminalStreams.liveSignal,
         schedule: @escaping Schedule = ExtensionTerminalStreams.liveSchedule,
         wait: @escaping Schedule = ExtensionTerminalStreams.liveSchedule,
         attachRequest: @escaping AttachRequest = ExtensionTerminalStreams.liveAttachRequest,
         shim: @escaping @Sendable () -> DchShimBackend? = ExtensionTerminalStreams.liveShim,
         dchVersion: @escaping @Sendable (String) -> [Int]? = ExtensionTerminalStreams.liveVersion,
         toggle: @escaping Toggle = ExtensionTerminalStreams.liveToggle,
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         center: NotificationCenter? = .default) {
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
        self.now = now
        self.center = center
        // The user revoked terminal.read (the switch, Revoke all, uninstall, untrust): that extension's streams close.
        revokeObserver = center?.addObserver(forName: ExtensionGrantStore.didRevoke, object: nil, queue: nil) { [weak self] note in
            guard let id = note.userInfo?["id"] as? String,
                  let names = note.userInfo?["grants"] as? [String], names.contains(Grant.terminalRead.rawValue) else { return }
            self?.close(extension: id, .grantRevoked)
        }
    }

    deinit {
        if let revokeObserver { center?.removeObserver(revokeObserver) }
    }

    /// The dispatch's handler for terminal.ack (the connection-free op).
    func handlers() -> [Op: ExtensionXPCDispatch.Handler] {
        let streams = self
        return [.terminalAck: { request, holder in streams.ack(request, holder) }]
    }

    /// The dispatch's connection handler for terminal.attach: a stream's pushes go to the connection it was opened on.
    func connectionHandlers() -> [Op: ExtensionXPCDispatch.ConnectionHandler] {
        let streams = self
        return [.terminalAttach: { request, holder, connection in await streams.attach(request, holder, connection: connection) }]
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

    // MARK: terminal.attach

    static let attachArgsMessage = "terminal.attach needs {session, cols, rows, mode}: a session name, cols and rows 1...1000, mode passive or active"
    static let activeMessage = "terminal.attach mode active comes in a later Prosper (phase 4b); attach passive"
    static let noPassiveMessage = "this session's dch cannot attach passive"

    /// `terminal.attach{session, cols, rows, mode}` -> `{stream, cols, rows}` or a typed error, in this order: the
    /// arguments (failed), mode active (unsupported, 4b), a live local session of that name (not_found), a remote one
    /// (unsupported), its scope (out_of_scope), one attach per extension and session every 2 s, the per-extension then
    /// per-app cap (all three rate_limited), then the spawn (failed) and its passive toggle (unsupported: no passive
    /// here, or the toggle did not exit 0). The grant itself was checked by the dispatch. Every refusal writes one audit line.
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
        guard mode == "passive" else { return refused(.unsupported, Self.activeMessage) }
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
                                 cols: cols, rows: rows)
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
        Self.log.notice("terminal stream \(id, privacy: .public) attached passive for \(holder.id, privacy: .public)")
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
        let live: Bool = lock.withLock {
            guard streams[id]?.client === client else { return false }
            streams[id]?.passive = true
            streams[id]?.announced = true
            pumpLocked(id)
            return true
        }
        // Not the stream's any more: whoever took it away (a close) ended it, or it exited; else it is ended here.
        guard live else { end(client); return .gone }
        return .live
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
                    streams[id] = s
                    return nil
                }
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
        lock.withLock {
            nextReattach += 1
            let n = nextReattach
            reattaches[n] = Task { [weak self] in
                await self?.reattach(id)
                self?.reattachDone(n)
            }
        }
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
        close({ $0.connection == connection }, .extensionExited)
    }

    /// Every stream of extension `id` closes the same way (terminal.read revoked).
    func close(extension id: String, _ why: Ending) {
        close({ $0.ext == id }, why)
    }

    private func close(_ match: (TermStream) -> Bool, _ why: Ending) {
        let gone: [TermStream] = lock.withLock {
            let hit = streams.values.filter(match)
            for s in hit { streams[s.id] = nil }
            return hit.sorted { $0.id < $1.id }
        }
        guard !gone.isEmpty else { return }
        for s in gone { if let c = s.client { end(c) } }
        for ext in Set(gone.map(\.ext)).sorted() {
            let names = gone.filter { $0.ext == ext }.map(\.session)
            audit?.append(ext: ext, grant: Grant.terminalRead.rawValue, op: Self.detachedOp,
                          session: names.count == 1 ? names.first : nil, outcome: "ok", detail: .reason(why.rawValue))
        }
        Self.log.notice("terminal streams closed: \(gone.count) (\(why.rawValue, privacy: .public))")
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
