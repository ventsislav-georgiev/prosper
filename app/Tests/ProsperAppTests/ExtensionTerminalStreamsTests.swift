@testable import ProsperExtensions
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool
import ProsperTerminal
@testable import ProsperDCH

/// #2630 4a: passive terminal streams (docs/extension-api-v2.md section 5) through the dispatch, with an injected
/// spawner (a fake pty child with a fake pid and a byte source the row feeds), a recording passive toggle, a recording
/// signaller and a held schedule. The attach request is the live one (AgentTerminalSpawn.backendAttach) with the rig's
/// shim. No dch, shim or other process is ever spawned, and no real pid is ever signalled.
@MainActor
final class ExtensionTerminalStreamsTests: XCTestCase {
    private let ext = "com.example.board"
    private nonisolated static let fixed = Date(timeIntervalSince1970: 1_800_000_000)   // read from the Sendable now closure
    private nonisolated static let dir = "/Users/example/.dch-sockets"
    private nonisolated static let chunk = ProsperExtensionLimits.terminalOutputChunkMaxBytes
    private nonisolated static let unacked = ProsperExtensionLimits.terminalUnackedMaxBytes
    private nonisolated static let buffer = ProsperExtensionLimits.terminalBufferMaxBytes
    /// #2662 n1: made-up peer pids (never a process): the extension app on connection 7, another app on 8, Prosper.
    nonisolated static let appPid: pid_t = 4242
    nonisolated static let otherPid: pid_t = 5150
    nonisolated static let prosperPid: pid_t = 6060

    /// A spawned client that is never a process: its pid is made up and only the rig's recorder ever "signals" it.
    final class FakeChild: AgentTerminalChild, @unchecked Sendable {
        let pid: pid_t
        let io: AgentTerminalIO
        private let lock = NSLock()
        private var _runs = 0
        private var _terminates = 0
        /// Bytes the pty gives as soon as the client runs (dch's attach redraw), before anyone waits for them.
        let greeting: [UInt8]
        init(pid: pid_t, io: AgentTerminalIO, greeting: [UInt8] = []) { self.pid = pid; self.io = io; self.greeting = greeting }
        var clientPid: pid_t? { pid }
        var runs: Int { lock.withLock { _runs } }
        var terminates: Int { lock.withLock { _terminates } }
        func run() {
            lock.withLock { _runs += 1 }
            if !greeting.isEmpty { io.output(greeting) }
        }
        private var _written: [UInt8] = []
        private var _resizes: [ExtensionTerminalStreams.Size] = []
        /// #2662: what went to the pty, and every size it was given, in order.
        var written: [UInt8] { lock.withLock { _written } }
        var resizes: [ExtensionTerminalStreams.Size] { lock.withLock { _resizes } }
        func write(_ bytes: [UInt8]) { lock.withLock { _written.append(contentsOf: bytes) } }
        func resize(cols: Int, rows: Int) { lock.withLock { _resizes.append(.init(cols: cols, rows: rows)) } }
        func redraw() {}
        func terminate() { lock.withLock { _terminates += 1 } }
        /// The pty read `bytes`.
        func feed(_ bytes: [UInt8]) { io.output(bytes) }
        func feed(_ count: Int, _ byte: UInt8 = 0x41) { io.output([UInt8](repeating: byte, count: count)) }
    }

    struct Sig: Equatable { let pid: pid_t; let sig: Int32 }
    struct Pushed { let event: Event; let data: JSONValue; let connection: UInt64 }

    /// The pusher, the spawner, the signaller and the schedule the streams get.
    final class Rig: ExtensionTerminalPusher, ExtensionTerminalSessions, @unchecked Sendable {
        private let lock = NSLock()
        private var _pushes: [Pushed] = []
        private var _spawns: [AgentTerminalSpawn] = []
        private var _children: [FakeChild] = []
        private var _greeting: [UInt8] = []
        /// What each new client's pty gives as soon as it runs.
        var greeting: [UInt8] {
            get { lock.withLock { _greeting } }
            set { lock.withLock { _greeting = newValue } }
        }
        private var _signals: [Sig] = []
        private var _scheduled: [(TimeInterval, @Sendable () -> Void)] = []
        var targets: [String: ExtensionTerminalTarget] = [
            "api": ExtensionTerminalTarget(key: AgentSessionKey(dir: ExtensionTerminalStreamsTests.dir, name: "api"),
                                           subject: GrantSession(name: "api", groups: ["web"])),
            "api-qa": ExtensionTerminalTarget(key: AgentSessionKey(dir: ExtensionTerminalStreamsTests.dir, name: "api-qa"),
                                              subject: GrantSession(name: "api-qa")),
            "api-remote": ExtensionTerminalTarget(key: AgentTerminalSpawn.remoteKey(host: "box", name: "api-remote"),
                                                  subject: GrantSession(name: "api-remote")),
        ]

        var pushes: [Pushed] { lock.withLock { _pushes } }
        var spawns: [AgentTerminalSpawn] { lock.withLock { _spawns } }
        var children: [FakeChild] { lock.withLock { _children } }
        var signals: [Sig] { lock.withLock { _signals } }
        var scheduled: [TimeInterval] { lock.withLock { _scheduled.map(\.0) } }

        func push(_ event: Event, data: JSONValue, to connection: UInt64) -> Bool {
            lock.withLock { _pushes.append(Pushed(event: event, data: data, connection: connection)) }
            return true
        }
        func session(named name: String) async -> ExtensionTerminalTarget? { lock.withLock { targets[name] } }

        func spawn(_ r: AgentTerminalSpawn, _ io: AgentTerminalIO) -> AgentTerminalChild {
            lock.withLock {
                _spawns.append(r)
                let c = FakeChild(pid: pid_t(70_001 + _children.count), io: io, greeting: _greeting)
                _children.append(c)
                return c
            }
        }
        func signal(_ pid: pid_t, _ sig: Int32) {
            lock.withLock {
                _signals.append(Sig(pid: pid, sig: sig))
                _events.append("sig \(sig)")
            }
        }

        // The passive toggle: recorded, never run. `status` is its exit (nil: timed out); `during` runs inside it.
        private var _toggles: [AgentTerminalSpawn] = []
        private var _status: Int32? = 0
        private var _during: (@Sendable (Rig) -> Void)?
        private var _shim: DchShimBackend?
        private var _version: [Int]? = [1, 130, 0]
        var toggles: [AgentTerminalSpawn] { lock.withLock { _toggles } }
        var status: Int32? {
            get { lock.withLock { _status } }
            set { lock.withLock { _status = newValue } }
        }
        var during: (@Sendable (Rig) -> Void)? {
            get { lock.withLock { _during } }
            set { lock.withLock { _during = newValue } }
        }
        var shim: DchShimBackend? {
            get { lock.withLock { _shim } }
            set { lock.withLock { _shim = newValue } }
        }
        var version: [Int]? {
            get { lock.withLock { _version } }
            set { lock.withLock { _version = newValue } }
        }
        /// Exits answered first, one per toggle run, before `status`.
        private var _statuses: [Int32?] = []
        var statuses: [Int32?] {
            get { lock.withLock { _statuses } }
            set { lock.withLock { _statuses = newValue } }
        }
        func toggle(_ r: AgentTerminalSpawn) async -> Int32? {
            let (hook, exit): ((@Sendable (Rig) -> Void)?, Int32?) = lock.withLock {
                _toggles.append(r)
                _events.append("toggle \(r.args.first ?? "")")
                let exit = _statuses.isEmpty ? _status : _statuses.removeFirst()
                return (_during, exit)
            }
            hook?(self)
            return exit
        }

        // The wait seam (first-output bound, retry spacing): recorded; run at once unless `holdWaits`.
        private var _waits: [TimeInterval] = []
        private var _heldWaits: [@Sendable () -> Void] = []
        private var _holdWaits = false
        var waits: [TimeInterval] { lock.withLock { _waits } }
        var holdWaits: Bool {
            get { lock.withLock { _holdWaits } }
            set { lock.withLock { _holdWaits = newValue } }
        }
        func wait(_ s: TimeInterval, _ block: @escaping @Sendable () -> Void) {
            let now: (@Sendable () -> Void)? = lock.withLock {
                _waits.append(s)
                if _holdWaits { _heldWaits.append(block); return nil }
                return block
            }
            now?()
        }
        /// Runs every held wait (its bound passed).
        func fireWaits() {
            let blocks = lock.withLock { defer { _heldWaits = [] }; return _heldWaits }
            for b in blocks { b() }
        }
        // The rate gate's clock: `clock`, then `tick` later on each read (10 s by default, so rows that attach the
        // same session again are never rate limited; the rate row sets 0).
        private var _clock: TimeInterval = 1000
        private var _tick: TimeInterval = 10
        var clock: TimeInterval {
            get { lock.withLock { _clock } }
            set { lock.withLock { _clock = newValue } }
        }
        var tick: TimeInterval {
            get { lock.withLock { _tick } }
            set { lock.withLock { _tick = newValue } }
        }
        func now() -> TimeInterval { lock.withLock { defer { _clock += _tick }; return _clock } }

        func schedule(_ s: TimeInterval, _ block: @escaping @Sendable () -> Void) { lock.withLock { _scheduled.append((s, block)) } }
        /// Runs every held block (the 1 s SIGKILL checks).
        func runScheduled() {
            let blocks = lock.withLock { defer { _scheduled = [] }; return _scheduled.map(\.1) }
            for b in blocks { b() }
        }
        // #2662: the run-loop turn seam: held until `runTurns`. The let-go seam is recorded; `events` keeps toggles,
        // signals and let-gos in one order.
        private var _turns: [@Sendable () -> Void] = []
        private var _letGos: [String] = []
        private var _events: [String] = []
        var turns: Int { lock.withLock { _turns.count } }
        var letGos: [String] { lock.withLock { _letGos } }
        var events: [String] { lock.withLock { _events } }
        func letGo(_ key: AgentSessionKey) {
            lock.withLock {
                _letGos.append(key.name)
                _events.append("letgo \(key.name)")
            }
        }
        func event(_ e: String) { lock.withLock { _events.append(e) } }
        // #2662 n1: the frontmost reader: the pid it answers (the extension app on connection 7 unless a row moves it).
        private var _front: pid_t? = ExtensionTerminalStreamsTests.appPid
        var front: pid_t? {
            get { lock.withLock { _front } }
            set { lock.withLock { _front = newValue } }
        }
        func turn(_ block: @escaping @Sendable () -> Void) { lock.withLock { _turns.append(block) } }
        /// Runs the turn's blocks (the next run-loop turn came).
        func runTurns() {
            let blocks = lock.withLock { defer { _turns = [] }; return _turns }
            for b in blocks { b() }
        }

        func outputs(_ stream: String) -> [Pushed] {
            pushes.filter { $0.event == .terminalOutput && $0.data["stream"]?.stringValue == stream }
        }
    }

    struct Fixture {
        let streams: ExtensionTerminalStreams
        let dispatch: ExtensionXPCDispatch
        let store: ExtensionGrantStore
        let audit: ExtensionAuditLog
        let rig: Rig
        let center: NotificationCenter
    }

    /// `front`: what the frontmost reader answers (read once, at init: #2662 n5).
    private func fixture(grant: Bool = true, write: Bool = false, front: pid_t? = ExtensionTerminalStreamsTests.appPid) -> Fixture {
        let center = NotificationCenter()
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-terminal"), center: center)
        let audit = ExtensionAuditLog(directory: tempDir(), now: { Self.fixed })
        let rig = Rig()
        rig.front = front
        let streams = ExtensionTerminalStreams(
            grants: store, audit: audit, pusher: rig, sessions: rig,
            spawn: { r, io in rig.spawn(r, io) },
            signal: { pid, sig in rig.signal(pid, sig) },
            schedule: { s, block in rig.schedule(s, block) },
            wait: { s, block in rig.wait(s, block) },
            shim: { rig.shim },
            dchVersion: { _ in rig.version },
            toggle: { r in await rig.toggle(r) },
            turn: { block in rig.turn(block) },
            letGo: { key in rig.letGo(key) },
            now: { rig.now() },
            center: center,
            frontmost: { rig.front },
            workspace: center,
            own: Self.prosperPid)
        // #2662 n1: each connection's peer, as ExtensionXPCHost's accept records it (9 has none)
        streams.connectionOpened(7, peer: Self.appPid)
        streams.connectionOpened(8, peer: Self.otherPid)
        let d = ExtensionXPCDispatch(grants: store, audit: audit, handlers: streams.handlers(),
                                     connectionHandlers: streams.connectionHandlers())
        if grant {
            for id in [ext, "com.example.other", "com.example.third"] {
                XCTAssertTrue(store.setGrant(holder(id), .terminalRead, true))
            }
        }
        if write { XCTAssertTrue(store.setGrant(holder(), .terminalWrite, true)) }
        return Fixture(streams: streams, dispatch: d, store: store, audit: audit, rig: rig, center: center)
    }

    private func holder(_ id: String? = nil) -> GrantHolder {
        GrantHolder(id: id ?? ext, trusted: true, isSystem: false, requested: [.terminalRead, .terminalWrite])
    }

    private func attachArgs(_ session: String = "api", cols: Int = 120, rows: Int = 40, mode: String = "passive") -> JSONValue {
        .object(["session": .string(session), "cols": .int(cols), "rows": .int(rows), "mode": .string(mode)])
    }

    private func attach(_ f: Fixture, _ args: JSONValue? = nil, holder h: GrantHolder? = nil,
                        connection: UInt64 = 7) async -> Reply.Outcome {
        let request = Request(id: "r1", op: .terminalAttach, args: args ?? attachArgs())
        return await f.dispatch.outcome(request, holder: h ?? holder(), connection: connection)
    }

    private func ack(_ f: Fixture, _ stream: String, _ bytes: Int, holder h: GrantHolder? = nil) async -> Reply.Outcome {
        let request = Request(id: "r2", op: .terminalAck, args: .object(["stream": .string(stream), "bytes": .int(bytes)]))
        return await f.dispatch.outcome(request, holder: h ?? holder(), connection: 7)
    }

    private func code(_ o: Reply.Outcome) -> ErrorCode? {
        if case .failure(let e) = o { return e.code }
        return nil
    }

    private func message(_ o: Reply.Outcome) -> String {
        if case .failure(let e) = o { return e.message }
        return ""
    }

    private func streamID(_ o: Reply.Outcome) -> String? {
        if case .success(let v) = o { return v["stream"]?.stringValue }
        return nil
    }

    /// An attach that must succeed: its stream id ("" when it did not, after a failure is recorded).
    private func attached(_ f: Fixture, _ session: String = "api", holder h: GrantHolder? = nil, connection: UInt64 = 7,
                          file: StaticString = #filePath, line: UInt = #line) async -> String {
        let o = await attach(f, attachArgs(session), holder: h, connection: connection)
        guard let id = streamID(o) else {
            XCTFail("attach failed: \(message(o))", file: file, line: line)
            return ""
        }
        return id
    }

    private func bytes(_ p: Pushed) -> [UInt8] {
        guard let s = p.data["data"]?.stringValue, let d = Data(base64Encoded: s) else { return [] }
        return [UInt8](d)
    }

    // MARK: attach

    func testAttachRefusedWithoutTheGrantWritesOneAuditLine() async {
        let f = fixture(grant: false)
        let o = await attach(f)
        XCTAssertEqual(code(o), .notGranted)
        XCTAssertEqual(f.rig.spawns.count, 0, "nothing spawned without terminal.read")
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, 1, "one audit line for the refused attach")
        XCTAssertEqual(lines.last?.op, "terminal.attach")
        XCTAssertEqual(lines.last?.outcome, "refused")
        XCTAssertEqual(lines.last?.grant, "terminal.read")
    }

    func testAttachOutsideTheGrantsScopeIsRefused() async {
        let f = fixture()
        XCTAssertTrue(f.store.setScope(holder(), .terminalRead, .names(["api-qa"])))
        let o = await attach(f, attachArgs("api"))
        XCTAssertEqual(code(o), .outOfScope)
        XCTAssertEqual(f.rig.spawns.count, 0)
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.detail, "out_of_scope")
        XCTAssertEqual(lines.last?.session, "api")
        // the session the scope names attaches
        let inScope = await attach(f, attachArgs("api-qa"))
        XCTAssertNotNil(streamID(inScope))
    }

    /// #2662: mode active needs terminal.write beside terminal.read (refused before any spawn, with its audit line);
    /// with it the stream attaches and starts passive, exactly as a passive one does.
    func testActiveNeedsTerminalWrite() async {
        let f = fixture()
        let o = await attach(f, attachArgs(mode: "active"))
        XCTAssertEqual(code(o), .notGranted)
        XCTAssertTrue(message(o).contains("terminal.write"), message(o))
        XCTAssertEqual(f.rig.spawns.count, 0)
        let line = f.audit.read(ext: ext, limit: 10).last
        XCTAssertEqual(line?.grant, "terminal.write")
        XCTAssertEqual(line?.outcome, "refused")
        let passive = await attach(f)
        XCTAssertNotNil(streamID(passive), "passive needs terminal.read only")

        let g = fixture(write: true)
        let id = streamID(await attach(g, attachArgs(mode: "active"))) ?? ""
        XCTAssertFalse(id.isEmpty)
        let pid = g.rig.children.last.map { String($0.pid) } ?? ""
        XCTAssertEqual(g.rig.toggles.map(\.args), [["--passive", "api", "--pid", pid]], "it starts passive")
        XCTAssertFalse(g.streams.isActive(id))
        XCTAssertEqual(g.rig.turns, 0, "nothing flips before the extension says focused")
    }

    /// #2662: a terminal.write scope that leaves the session out refuses the active attach (out_of_scope).
    func testActiveAttachOutsideTheWriteScopeIsRefused() async {
        let f = fixture(write: true)
        XCTAssertTrue(f.store.setScope(holder(), .terminalWrite, .names(["api-qa"])))
        let o = await attach(f, attachArgs(mode: "active"))
        XCTAssertEqual(code(o), .outOfScope)
        XCTAssertEqual(f.rig.spawns.count, 0)
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, 1, "one audit line for a refused active attach, not the dispatch's second")
        XCTAssertEqual(lines.last?.detail, "out_of_scope")
        let inScope = await attach(f, attachArgs("api-qa", mode: "active"))
        XCTAssertNotNil(streamID(inScope))
    }

    func testAttachArgumentsAreChecked() async {
        let f = fixture()
        for bad in [attachArgs(cols: 0), attachArgs(rows: 1001), attachArgs(mode: "loud"), attachArgs("")] {
            let o = await attach(f, bad)
            XCTAssertEqual(code(o), .failed)
        }
        let unknown = await attach(f, attachArgs("nope"))
        XCTAssertEqual(code(unknown), .notFound)
        let remote = await attach(f, attachArgs("api-remote"))
        XCTAssertEqual(code(remote), .unsupported)
        XCTAssertEqual(f.rig.spawns.count, 0)
    }

    /// dch has no attach-time passive: the plain attach runs, then `--passive NAME --pid PID` flips that client, with
    /// the attach's binary and socket dir.
    func testAttachSpawnsThePlainDchAttachAndTogglesItsPidPassive() async {
        let f = fixture()
        let o = await attach(f, attachArgs(cols: 132, rows: 43))
        guard case .success(let v) = o else { return XCTFail("attach failed: \(message(o))") }
        let id = v["stream"]?.stringValue ?? ""
        XCTAssertFalse(id.isEmpty)
        XCTAssertEqual(v["cols"]?.intValue, 132)
        XCTAssertEqual(v["rows"]?.intValue, 43)
        XCTAssertEqual(f.rig.spawns.count, 1)
        let r = f.rig.spawns.last
        XCTAssertEqual(r?.exe, DchCommand.dchPath)
        XCTAssertEqual(r?.args, ["-E", "-a", "api"], "the Agents window's own attach, no attach-time flag")
        XCTAssertEqual(r?.env["DCH_SOCKET_DIR"], Self.dir)
        XCTAssertEqual(r?.cols, 132)
        XCTAssertEqual(r?.rows, 43)
        XCTAssertEqual(f.rig.children.last?.runs, 1, "the client runs once its stream holds it")
        XCTAssertEqual(f.streams.pid(of: id), f.rig.children.last?.pid)
        let pid = f.rig.children.last.map { String($0.pid) } ?? ""
        XCTAssertEqual(f.rig.toggles.count, 1)
        XCTAssertEqual(f.rig.toggles.last?.args, ["--passive", "api", "--pid", pid])
        XCTAssertEqual(f.rig.toggles.last?.exe, DchCommand.dchPath)
        XCTAssertEqual(f.rig.toggles.last?.env["DCH_SOCKET_DIR"], Self.dir)
        XCTAssertTrue(f.rig.signals.isEmpty)
    }

    /// #2494/#2495: with a dch shim the attach is the shim's `attach NAME` and the toggle its `passive NAME --pid PID`,
    /// both on the shim's binary, only when its info lists passive and active (dch's version gate never applies).
    func testAShimAttachesAndTogglesThroughItsOwnBinaryOnlyWhenItOffersBoth() async {
        let f = fixture()
        f.rig.shim = DchShimBackend(path: "/Users/example/shim", handshake: SessionBackendTests.info(["passive", "active"]))
        let id = await attached(f)
        XCTAssertEqual(f.rig.spawns.last?.exe, "/Users/example/shim")
        XCTAssertEqual(f.rig.spawns.last?.args, ["attach", "api"])
        XCTAssertEqual(f.rig.spawns.last?.env["DCH_SOCKET_DIR"], Self.dir)
        let pid = f.rig.children.last.map { String($0.pid) } ?? ""
        XCTAssertEqual(f.rig.toggles.last?.exe, "/Users/example/shim")
        XCTAssertEqual(f.rig.toggles.last?.args, ["passive", "api", "--pid", pid])
        XCTAssertEqual(f.rig.toggles.last?.env["DCH_SOCKET_DIR"], Self.dir)
        XCTAssertNotNil(f.streams.pid(of: id))

        for verbs in [["passive"], ["active"], []] as [Set<String>] {
            let g = fixture()
            g.rig.shim = DchShimBackend(path: "/Users/example/shim", handshake: SessionBackendTests.info(verbs))
            let o = await attach(g)
            XCTAssertEqual(code(o), .unsupported, "\(verbs)")
            XCTAssertEqual(message(o), ExtensionTerminalStreams.noPassiveMessage)
            XCTAssertEqual(g.rig.toggles.count, 0, "\(verbs): nothing runs, never dch's --passive")
            XCTAssertEqual(g.rig.signals, g.rig.children.map { Sig(pid: $0.pid, sig: SIGTERM) }, "its client is ended")
            XCTAssertEqual(g.rig.children.count, 1)
            XCTAssertEqual(g.streams.count, 0)
        }
    }

    /// No passive here (dch older than 1.130.0, or no version): the client spawned is ended by its pid, TERM then KILL,
    /// and the attach is unsupported with its one audit line.
    func testNoPassiveSupportEndsTheClientAndRefusesUnsupported() async {
        for version in [[1, 129, 9], nil] as [[Int]?] {
            let f = fixture()
            f.rig.version = version
            let o = await attach(f)
            XCTAssertEqual(code(o), .unsupported)
            XCTAssertEqual(message(o), ExtensionTerminalStreams.noPassiveMessage)
            XCTAssertEqual(f.rig.toggles.count, 0)
            let pid = f.rig.children.last?.pid ?? 0
            XCTAssertEqual(f.rig.children.count, 1)
            XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM)])
            f.rig.runScheduled()
            XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM), Sig(pid: pid, sig: SIGKILL)])
            XCTAssertEqual(f.streams.count, 0)
            XCTAssertTrue(f.rig.pushes.isEmpty, "no byte went out")
            let lines = f.audit.read(ext: ext, limit: 10)
            XCTAssertEqual(lines.count, 1)
            XCTAssertEqual(lines.last?.detail, "unsupported")
        }
    }

    /// Three toggles that exit non-zero (250 ms apart), or one that times out (never run again): the same as no
    /// passive at all, the client ended by its pid.
    func testAToggleThatFailsThriceOrTimesOutEndsTheClientAndRefusesUnsupported() async {
        for (status, runs) in [(1, 3), (nil, 1)] as [(Int32?, Int)] {
            let f = fixture()
            f.rig.status = status
            let o = await attach(f)
            XCTAssertEqual(code(o), .unsupported, "\(String(describing: status))")
            XCTAssertEqual(message(o), ExtensionTerminalStreams.noPassiveMessage)
            XCTAssertEqual(f.rig.toggles.count, runs)
            XCTAssertEqual(f.rig.waits, [2] + Array(repeating: 0.25, count: runs - 1), "the first-output bound, then the spacing")
            let pid = f.rig.children.last?.pid ?? 0
            XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM)])
            XCTAssertEqual(f.streams.count, 0)
        }
    }

    /// Non-zero, non-zero, then 0: live after three toggle runs of the same pid.
    func testAToggleThatFailsTwiceThenExits0GoesLive() async {
        let f = fixture()
        f.rig.statuses = [1, 1]
        let id = await attached(f)
        let pid = f.rig.children.last.map { String($0.pid) } ?? ""
        XCTAssertEqual(f.rig.toggles.count, 3)
        XCTAssertTrue(f.rig.toggles.allSatisfy { $0.args == ["--passive", "api", "--pid", pid] })
        XCTAssertEqual(f.rig.waits, [2, 0.25, 0.25])
        XCTAssertTrue(f.rig.signals.isEmpty)
        f.rig.children.last?.feed(5)
        XCTAssertEqual(f.rig.outputs(id).map { bytes($0).count }, [5])
    }

    /// Polls `done` on main for up to 2 s.
    private func until(_ done: () -> Bool) async {
        for _ in 0..<400 where !done() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    /// The toggle waits for the client's first output (it is registered then), not the 2 s bound.
    func testTheToggleDoesNotRunBeforeTheClientsFirstOutput() async {
        let f = fixture()
        f.rig.holdWaits = true
        let d = f.dispatch, h = holder(), request = Request(id: "r1", op: .terminalAttach, args: attachArgs())
        let task = Task { await d.outcome(request, holder: h, connection: 7) }
        await until { f.rig.waits.count == 1 }
        XCTAssertEqual(f.rig.waits, [2], "waiting on the first output, bounded at 2 s")
        XCTAssertEqual(f.rig.toggles.count, 0, "no toggle before the first output")
        f.rig.children.last?.feed(5)
        await until { f.rig.toggles.count == 1 }
        XCTAssertEqual(f.rig.toggles.count, 1, "the first output lets the toggle run")
        f.rig.fireWaits()   // the bound passing afterwards changes nothing (and frees a stuck attach under a mutant)
        let o = await task.value
        XCTAssertNotNil(streamID(o))
        XCTAssertEqual(f.rig.toggles.count, 1)
        let sent = f.rig.outputs(streamID(o) ?? "").map { p in bytes(p).count }
        XCTAssertEqual(sent, [5], "the waiting bytes go out once passive")
    }

    /// Output that came before the wait began (the redraw as the client ran) lets the toggle run at once: no bound is
    /// even scheduled.
    func testOutputBeforeTheWaitLetsTheToggleRunAtOnce() async {
        let f = fixture()
        f.rig.holdWaits = true
        f.rig.greeting = [0x1B, 0x5B, 0x48]
        let d = f.dispatch, h = holder(), request = Request(id: "r1", op: .terminalAttach, args: attachArgs())
        let task = Task { await d.outcome(request, holder: h, connection: 7) }
        await until { f.rig.toggles.count == 1 }
        XCTAssertEqual(f.rig.toggles.count, 1)
        XCTAssertTrue(f.rig.waits.isEmpty, "no wait: the client had already given output")
        f.rig.fireWaits()   // frees a stuck attach under a mutant
        let o = await task.value
        let sent = f.rig.outputs(streamID(o) ?? "").map { p in bytes(p).count }
        XCTAssertEqual(sent, [3], "the redraw goes out once passive")
    }

    /// No output within the 2 s bound: the toggle still runs, once.
    func testNoOutputWithinTheBoundStillTogglesOnce() async {
        let f = fixture()
        f.rig.holdWaits = true
        let d = f.dispatch, h = holder(), request = Request(id: "r1", op: .terminalAttach, args: attachArgs())
        let task = Task { await d.outcome(request, holder: h, connection: 7) }
        await until { f.rig.waits.count == 1 }
        XCTAssertEqual(f.rig.toggles.count, 0)
        f.rig.fireWaits()   // 2 s passed with no output
        await until { f.rig.toggles.count == 1 }
        XCTAssertEqual(f.rig.toggles.count, 1)
        f.rig.children.last?.feed(1)   // frees a stuck attach under a mutant
        let o = await task.value
        XCTAssertNotNil(streamID(o))
        XCTAssertEqual(f.rig.toggles.count, 1, "once")
    }

    /// Bytes read before the toggle exits 0 wait; they go out once the client is passive.
    func testNoByteGoesOutBeforeTheClientIsPassive() async {
        let f = fixture()
        f.rig.during = { rig in
            rig.children.last?.feed(5)
            XCTAssertTrue(rig.pushes.isEmpty, "nothing pushed while the client is still active")
        }
        let id = await attached(f)
        XCTAssertEqual(f.rig.outputs(id).map { bytes($0).count }, [5], "sent once passive")
    }

    /// The session ends while the toggle runs (which then fails): the client is reaped, so nothing is signalled, the
    /// attach answers failed, and its refusal is the only audit line.
    func testAClientThatExitsDuringTheToggleIsNeverSignalled() async {
        let f = fixture()
        f.rig.status = 1
        f.rig.during = { rig in _ = rig.children.last?.io.exit(0) }
        let o = await attach(f)
        XCTAssertEqual(code(o), .failed)
        XCTAssertEqual(message(o), "the stream closed while it attached")
        f.rig.runScheduled()
        XCTAssertTrue(f.rig.signals.isEmpty, "a reaped pid is never signalled")
        XCTAssertEqual(f.streams.count, 0)
        let lines = f.audit.read(ext: ext, limit: 10)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.op, "terminal.attach")
    }

    /// The connection ends while the toggle runs: the close ends the client (one SIGTERM, one SIGKILL check), the
    /// attach answers failed and leaves no stream, whatever the toggle answers.
    func testAConnectionThatEndsDuringTheToggleEndsTheClientOnce() async {
        for status in [0, 1] as [Int32] {
            let f = fixture()
            let streams = f.streams
            f.rig.status = status
            f.rig.during = { _ in streams.connectionEnded(7) }
            let o = await attach(f)
            XCTAssertEqual(code(o), .failed, "toggle exit \(status)")
            XCTAssertEqual(f.streams.count, 0)
            let pid = f.rig.children.last?.pid ?? 0
            XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM)], "ended once, by the close")
            XCTAssertEqual(f.rig.scheduled, [1])
            XCTAssertTrue(f.rig.pushes.isEmpty)
            XCTAssertEqual(f.rig.toggles.count, 1, "no retry once the stream is gone")
        }
    }

    /// The connection ends while the toggle waits for the first output: the close ends the client, the attach then
    /// finds its stream gone and ends nothing twice; every client spawned was signalled, once.
    func testACloseDuringTheToggleWaitLeavesNoUnsignalledClient() async {
        let f = fixture()
        f.rig.holdWaits = true
        let d = f.dispatch, h = holder(), request = Request(id: "r1", op: .terminalAttach, args: attachArgs())
        let task = Task { await d.outcome(request, holder: h, connection: 7) }
        await until { f.rig.waits.count == 1 }
        XCTAssertEqual(f.rig.waits, [2], "waiting on the first output")
        f.streams.connectionEnded(7)
        let pid = f.rig.children.last?.pid ?? 0
        XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM)], "the close ends the client")
        f.rig.fireWaits()   // the bound passes: the attach goes on and finds its stream gone
        let o = await task.value
        XCTAssertEqual(code(o), .failed)
        XCTAssertEqual(f.streams.count, 0)
        XCTAssertEqual(f.rig.toggles.count, 0, "no toggle for a closed stream")
        XCTAssertEqual(f.rig.children.count, 1)
        XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM)], "ended once, not again by the attach")
        XCTAssertEqual(f.rig.scheduled, [1])
        f.rig.runScheduled()
        XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM), Sig(pid: pid, sig: SIGKILL)])
    }

    /// A client that exited (reaped: its pid may be another process's) is never signalled, whether its toggle then
    /// exits 0 (the attach finds the stream gone) or not.
    func testAnExitedClientGetsNoSignal() async {
        for status in [0, 1] as [Int32] {
            let f = fixture()
            f.rig.status = status
            f.rig.during = { rig in _ = rig.children.last?.io.exit(0) }
            let o = await attach(f)
            XCTAssertEqual(code(o), .failed, "toggle exit \(status)")
            f.rig.runScheduled()
            XCTAssertTrue(f.rig.signals.isEmpty, "toggle exit \(status): no signal to an exited client")
            XCTAssertTrue(f.rig.scheduled.isEmpty, "toggle exit \(status): no SIGKILL check either")
            XCTAssertEqual(f.streams.count, 0)
        }
    }

    // MARK: output

    func testOutputIsChunkedAtTheSDKChunkSize() async {
        let f = fixture()
        let id = await attached(f)
        let sent = (0..<(Self.chunk * 2 + 100)).map { UInt8($0 % 251) }
        f.rig.children.last?.feed(sent)
        let out = f.rig.outputs(id)
        XCTAssertEqual(out.map { bytes($0).count }, [Self.chunk, Self.chunk, 100])
        XCTAssertEqual(out.flatMap { bytes($0) }, sent, "the bytes arrive whole and in order")
        XCTAssertTrue(out.allSatisfy { $0.connection == 7 }, "pushed to the connection the stream was opened on")
    }

    func testSeqIsMonotonicWithNoGaps() async {
        let f = fixture()
        let id = await attached(f)
        let child = f.rig.children.last
        child?.feed(10)
        child?.feed(Self.chunk + 1)
        child?.feed(3)
        let seqs = f.rig.outputs(id).compactMap { $0.data["seq"]?.intValue }
        XCTAssertEqual(seqs, Array(1...4))
    }

    // MARK: backpressure

    func testCreditStopsAtTheUnackedCapAndAckResumes() async {
        let f = fixture()
        let id = await attached(f)
        // 100 bytes first, so the cap falls inside a chunk: the last chunk before it is cut to the credit left
        let sent = (0..<(Self.unacked + 100)).map { UInt8($0 % 253) }
        f.rig.children.last?.feed(Array(sent[0..<100]))
        f.rig.children.last?.feed(Array(sent[100...]))
        let total = f.rig.outputs(id).reduce(0) { $0 + bytes($1).count }
        XCTAssertEqual(total, Self.unacked, "never more than the unacked cap in flight")
        XCTAssertEqual(f.streams.unacked(of: id), Self.unacked)
        XCTAssertEqual(f.streams.buffered(of: id), 100)
        let before = f.rig.outputs(id).count
        let o = await ack(f, id, 40)
        guard case .success(let v) = o else { return XCTFail("ack failed: \(message(o))") }
        XCTAssertEqual(f.rig.outputs(id).count, before + 1, "the ack sends what waited, as far as it credits")
        XCTAssertEqual(f.rig.outputs(id).last.map { bytes($0).count }, 40)
        XCTAssertEqual(v["unacked"]?.intValue, Self.unacked)
        XCTAssertEqual(f.streams.buffered(of: id), 60)
        _ = await ack(f, id, 100)
        XCTAssertEqual(f.streams.buffered(of: id), 0)
        XCTAssertTrue(f.rig.outputs(id).flatMap { bytes($0) } == sent, "every byte once, in order, across the credit stop")
    }

    func testAckOverTheUnackedBytesOrOfAnotherExtensionIsRefused() async {
        let f = fixture()
        let id = await attached(f)
        f.rig.children.last?.feed(50)
        let over = await ack(f, id, 51)
        XCTAssertEqual(code(over), .failed)
        XCTAssertEqual(f.streams.unacked(of: id), 50)
        let other = await ack(f, id, 10, holder: holder("com.example.other"))
        XCTAssertEqual(code(other), .notFound)
        XCTAssertEqual(f.streams.unacked(of: id), 50)
        let zero = await ack(f, id, 0)
        XCTAssertEqual(code(zero), .failed)
    }

    func testBufferOverflowSendsResyncAndReattachesPassive() async {
        let f = fixture()
        let id = await attached(f)
        guard let first = f.rig.children.last else { return XCTFail("no client") }
        first.feed(Self.unacked)          // all in flight, none acked
        first.feed(Self.buffer)           // exactly the buffer: kept
        XCTAssertEqual(f.streams.buffered(of: id), Self.buffer)
        XCTAssertEqual(f.rig.spawns.count, 1)
        XCTAssertFalse(f.rig.pushes.contains { $0.event == .terminalResync })
        first.feed(1)                     // past it: dropped, resync, reattach
        await f.streams.reattachesSettled()
        let resyncs = f.rig.pushes.filter { $0.event == .terminalResync }
        XCTAssertEqual(resyncs.count, 1)
        XCTAssertEqual(resyncs.last?.data["stream"]?.stringValue, id)
        XCTAssertEqual(f.streams.buffered(of: id), 0, "the buffer was dropped")
        XCTAssertEqual(f.rig.spawns.count, 2, "reattached")
        XCTAssertEqual(f.rig.spawns.last?.args, ["-E", "-a", "api"], "the plain attach again, so dch redraws")
        XCTAssertEqual(f.rig.signals, [Sig(pid: first.pid, sig: SIGTERM)], "the old client is ended by its pid")
        let second = f.rig.children.last
        XCTAssertEqual(f.streams.pid(of: id), second?.pid)
        XCTAssertEqual(f.rig.toggles.count, 2)
        XCTAssertEqual(f.rig.toggles.last?.args, ["--passive", "api", "--pid", second.map { String($0.pid) } ?? ""],
                       "the new client is toggled passive by its own pid")
        first.feed(7)                     // the old client's last bytes are read and dropped
        XCTAssertEqual(f.streams.buffered(of: id), 0)
        second?.feed(5)
        XCTAssertEqual(f.streams.buffered(of: id), 5, "the new client feeds the same stream")
    }

    /// The reattach's toggle fails: the new client is ended too and the stream closes with one audit line.
    func testAReattachWhoseToggleFailsClosesTheStream() async {
        let f = fixture()
        let id = await attached(f)
        guard let first = f.rig.children.last else { return XCTFail("no client") }
        f.rig.status = 1
        first.feed(Self.unacked)
        first.feed(Self.buffer + 1)
        await f.streams.reattachesSettled()
        XCTAssertEqual(f.rig.spawns.count, 2)
        XCTAssertEqual(f.rig.toggles.count, 4, "1 for the first client, 3 runs for the second")
        let second = f.rig.children.last?.pid ?? 0
        XCTAssertEqual(f.rig.signals, [Sig(pid: first.pid, sig: SIGTERM), Sig(pid: second, sig: SIGTERM)])
        XCTAssertEqual(f.streams.count, 0)
        let lines = f.audit.read(ext: ext, limit: 10).filter { $0.op == "terminal.detached" }
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.detail, "reattach failed")
        let late = await ack(f, id, 1)
        XCTAssertEqual(code(late), .notFound)
    }

    /// More than the buffer before the toggle exits 0: none of it went out, so nothing is sent while the client is
    /// still active. #2662 r4: that drop took dch's attach redraw, so the bytes after it are mid-stream: once live, the
    /// stream drops them, sends terminal.resync and reattaches once (the new client's redraw comes first).
    func testR4ADropDuringTheFirstAttachStartsAFreshClientBeforeTheReplyWithNoResync() async {
        let f = fixture()
        let streams = f.streams, over = Self.buffer + 1
        f.rig.during = { rig in
            rig.during = nil   // once: the reattach's toggle feeds nothing more
            rig.children.last?.feed(over)
            rig.children.last?.feed(9)   // mid-stream: the redraw went with the drop
            XCTAssertTrue(rig.pushes.isEmpty, "no resync and no output while the client is still active")
            XCTAssertEqual(streams.count, 1)
        }
        let id = await attached(f)   // the reply arrives
        XCTAssertFalse(id.isEmpty)
        XCTAssertEqual(f.rig.spawns.count, 2, "a fresh client before the reply")
        await f.streams.reattachesSettled()
        guard let first = f.rig.children.first, let second = f.rig.children.last else { return XCTFail("no client") }
        XCTAssertFalse(f.rig.pushes.contains { $0.event == .terminalResync }, "no push for a stream not yet announced (q1689)")
        XCTAssertTrue(f.rig.outputs(id).isEmpty, "none of the mid-stream bytes went out")
        XCTAssertEqual(f.rig.spawns.count, 2, "replaced once")
        XCTAssertEqual(f.rig.signals, [Sig(pid: first.pid, sig: SIGTERM)], "the first client is ended by its pid")
        XCTAssertEqual(f.rig.toggles.last?.args, ["--passive", "api", "--pid", String(second.pid)])
        XCTAssertEqual(f.streams.pid(of: id), second.pid)
        second.feed(5)
        XCTAssertEqual(f.rig.outputs(id).map { bytes($0).count }, [5], "the new client's bytes go out")

        // An announced stream (an overflow reattach) whose new client loses its redraw: resync and one more reattach.
        let g = fixture()
        let known = await attached(g)
        guard let live = g.rig.children.last else { return XCTFail("no client") }
        g.rig.during = { rig in
            rig.during = nil
            rig.children.last?.feed(over)
        }
        live.feed(Self.unacked)
        live.feed(Self.buffer + 1)        // overflow while live: resync 1, reattach; its client drops the redraw
        await g.streams.reattachesSettled()
        XCTAssertEqual(g.rig.pushes.filter { $0.event == .terminalResync }.count, 2, "the overflow's, then r4's")
        XCTAssertEqual(g.rig.spawns.count, 3)
        XCTAssertEqual(g.streams.pid(of: known), g.rig.children.last?.pid)
    }

    /// #2662 r4: the reattach's client loses its redraw too: no second reattach (once), it goes live as it is.
    func testR4ReattachesOnlyOnce() async {
        let f = fixture()
        let over = Self.buffer + 1
        // the first three clients' redraws are dropped (bounded, so a looping mutant ends and fails, never hangs)
        f.rig.during = { rig in if rig.toggles.count <= 3 { rig.children.last?.feed(over) } }
        let id = await attached(f)
        await f.streams.reattachesSettled()
        XCTAssertEqual(f.rig.spawns.count, 2, "one fresh client, not a loop")
        XCTAssertFalse(f.rig.pushes.contains { $0.event == .terminalResync })
        XCTAssertEqual(f.streams.pid(of: id), f.rig.children.last?.pid)
        f.rig.during = nil
        f.rig.children.last?.feed(3)
        XCTAssertEqual(f.rig.outputs(id).map { bytes($0).count }, [3])
    }

    // MARK: active mode (#2662)

    private func send(_ f: Fixture, _ op: Op, _ args: [String: JSONValue], holder h: GrantHolder? = nil) async -> Reply.Outcome {
        await f.dispatch.outcome(Request(id: "r3", op: op, args: .object(args)), holder: h ?? holder(), connection: 7)
    }

    private func input(_ f: Fixture, _ stream: String, _ data: [UInt8]) async -> Reply.Outcome {
        await send(f, .terminalInput, ["stream": .string(stream), "data": .string(Data(data).base64EncodedString())])
    }

    private func focus(_ f: Fixture, _ stream: String, _ focused: Bool) async -> Reply.Outcome {
        await send(f, .terminalFocus, ["stream": .string(stream), "focused": .bool(focused)])
    }

    private func resize(_ f: Fixture, _ stream: String, cols: Int, rows: Int) async -> Reply.Outcome {
        await send(f, .terminalResize, ["stream": .string(stream), "cols": .int(cols), "rows": .int(rows)])
    }

    private func dropLines(_ f: Fixture) -> Int {
        f.audit.read(ext: ext, limit: 50).filter { $0.op == "terminal.input" && $0.outcome == "dropped" }.count
    }

    /// An active-mode stream, focused and flipped active (the turn run, the flip chain settled).
    private func activeStream(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) async -> String {
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        XCTAssertFalse(id.isEmpty, "the active attach failed", file: file, line: line)
        _ = await focus(f, id, true)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        let on = f.streams.isActive(id)
        XCTAssertTrue(on, "not active", file: file, line: line)
        return id
    }

    /// The gate: focus true flips the client active on the next turn (the same toggle, `--active`); focus false stops
    /// input at once and flips it passive on the next turn. A passive-mode stream takes no focus.
    func testTheFocusGateFlipsActiveAndBack() async {
        let f = fixture(write: true)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        let pid = f.rig.children.last.map { String($0.pid) } ?? ""
        let on = await focus(f, id, true)
        XCTAssertEqual(on, .success(.object(["stream": .string(id), "focused": .bool(true)])))
        XCTAssertEqual(f.rig.turns, 1, "the flip waits for the next turn")
        XCTAssertEqual(f.rig.toggles.count, 1)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertEqual(f.rig.toggles.last?.args, ["--active", "api", "--pid", pid])
        XCTAssertEqual(f.rig.toggles.last?.env["DCH_SOCKET_DIR"], Self.dir)
        XCTAssertTrue(f.streams.isActive(id))
        XCTAssertEqual(f.rig.children.last?.resizes.last, .init(cols: 120, rows: 40), "dch takes the active size")

        _ = await focus(f, id, false)
        XCTAssertFalse(f.streams.isActive(id), "input stops at once")
        XCTAssertEqual(f.rig.turns, 1)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertEqual(f.rig.toggles.last?.args, ["--passive", "api", "--pid", pid])
        XCTAssertEqual(f.rig.toggles.count, 3)
        XCTAssertTrue(f.rig.signals.isEmpty)

        let passive = await attached(f, "api-qa")
        let refused = await focus(f, passive, true)
        XCTAssertEqual(code(refused), .failed, "focus is for an active-mode stream")
        XCTAssertEqual(f.rig.turns, 0)
        let other = await send(f, .terminalFocus, ["stream": .string(id), "focused": .bool(true)],
                               holder: holder("com.example.other"))
        XCTAssertEqual(code(other), .notFound)
    }

    /// A shim's toggle pair: `active NAME --pid PID` after its `passive`.
    func testAShimStreamGoesActiveThroughItsOwnVerb() async {
        let f = fixture(write: true)
        f.rig.shim = DchShimBackend(path: "/Users/example/shim", handshake: SessionBackendTests.info(["passive", "active"]))
        _ = await activeStream(f)
        let pid = f.rig.children.last.map { String($0.pid) } ?? ""
        XCTAssertEqual(f.rig.toggles.last?.exe, "/Users/example/shim")
        XCTAssertEqual(f.rig.toggles.last?.args, ["active", "api", "--pid", pid])
    }

    /// An active toggle that does not exit 0 leaves the stream taking no input.
    func testAFailedActiveToggleTakesNoInput() async {
        let f = fixture(write: true)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        f.rig.status = 1
        _ = await focus(f, id, true)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertFalse(f.streams.isActive(id))
        _ = await input(f, id, [0x61])
        XCTAssertEqual(f.rig.children.last?.written, [])
    }

    /// Input while not active is dropped, one audit line per burst: the first drop after a write or a flip.
    func testInputDroppedWhilePassiveWithOneAuditLinePerBurst() async {
        let f = fixture(write: true)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        for byte in [UInt8(0x61), 0x62, 0x63] {
            let o = await input(f, id, [byte])
            XCTAssertEqual(o, .success(.object(["stream": .string(id), "written": .int(0), "dropped": .bool(true)])))
        }
        XCTAssertEqual(f.rig.children.last?.written, [], "nothing reached the pty")
        XCTAssertEqual(dropLines(f), 1, "one line for the burst")
        let line = f.audit.read(ext: ext, limit: 50).last { $0.op == "terminal.input" }
        XCTAssertEqual(line?.outcome, "dropped")
        XCTAssertEqual(line?.grant, "terminal.write")
        XCTAssertEqual(line?.session, "api")
        // the gate opened and closed again before any toggle ran (no write between): a new burst
        _ = await focus(f, id, true)
        _ = await focus(f, id, false)
        _ = await input(f, id, [0x64])
        _ = await input(f, id, [0x65])
        XCTAssertEqual(dropLines(f), 2, "the first drop after a flip writes its line")
        f.rig.runTurns()
        await f.streams.flipsSettled()
        // another extension's input never reaches this stream
        XCTAssertTrue(f.store.setGrant(holder("com.example.other"), .terminalWrite, true))
        let foreign = await send(f, .terminalInput, ["stream": .string(id), "data": .string("YQ==")],
                                 holder: holder("com.example.other"))
        XCTAssertEqual(code(foreign), .notFound)

        _ = await focus(f, id, true)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        let o = await input(f, id, [0x6C, 0x73, 0x0D])
        XCTAssertEqual(o, .success(.object(["stream": .string(id), "written": .int(3)])))
        XCTAssertEqual(f.rig.children.last?.written, [0x6C, 0x73, 0x0D])
        XCTAssertEqual(dropLines(f), 2, "a write writes no drop line")

        _ = await focus(f, id, false)
        _ = await input(f, id, [0x71])
        _ = await input(f, id, [0x72])
        XCTAssertEqual(dropLines(f), 3, "a new burst after the flip: one more line")
        XCTAssertEqual(f.rig.children.last?.written, [0x6C, 0x73, 0x0D])
        let passive = await attached(f, "api-qa")
        _ = await input(f, passive, [0x61])
        XCTAssertEqual(f.rig.children.last?.written, [], "a passive-mode stream never takes input")
    }

    func testInputIsCappedAt64KiBPerMessage() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        let max = ProsperExtensionLimits.terminalInputMaxBytes
        let ok = await input(f, id, [UInt8](repeating: 0x61, count: max))
        XCTAssertEqual(ok, .success(.object(["stream": .string(id), "written": .int(max)])))
        let over = await input(f, id, [UInt8](repeating: 0x61, count: max + 1))
        XCTAssertEqual(code(over), .failed)
        XCTAssertEqual(f.rig.children.last?.written.count, max, "the oversized message wrote nothing")
        let empty = await send(f, .terminalInput, ["stream": .string(id), "data": .string("")])
        XCTAssertEqual(code(empty), .failed)
        let missing = await input(f, "t99", [0x61])
        XCTAssertEqual(code(missing), .notFound)
    }

    func testInputIsRateLimitedAt1MiBPerSecond() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        f.rig.tick = 0
        f.rig.clock = 5000
        let max = ProsperExtensionLimits.terminalInputMaxBytes
        let n = ProsperExtensionLimits.terminalInputMaxBytesPerSecond / max
        for _ in 0..<n {
            let o = await input(f, id, [UInt8](repeating: 0x61, count: max))
            XCTAssertNil(code(o))
        }
        let over = await input(f, id, [0x61])
        XCTAssertEqual(code(over), .rateLimited, "past 1 MiB within the second")
        XCTAssertEqual(f.rig.children.last?.written.count, n * max)
        f.rig.clock = 5000.99
        let early = await input(f, id, [0x61])
        XCTAssertEqual(code(early), .rateLimited)
        f.rig.clock = 5001
        let later = await input(f, id, [0x61])
        XCTAssertNil(code(later), "a second later")
        XCTAssertEqual(f.rig.children.last?.written.count, n * max + 1)
    }

    func testResizeIsAppliedAndOutOfRangeRefused() async {
        let f = fixture()
        let id = await attached(f)
        let o = await resize(f, id, cols: 100, rows: 30)
        XCTAssertEqual(o, .success(.object(["stream": .string(id), "cols": .int(100), "rows": .int(30)])))
        XCTAssertEqual(f.rig.children.last?.resizes, [.init(cols: 100, rows: 30)], "applied to the pty at once")
        for (c, r) in [(0, 30), (100, 0), (1001, 30), (100, 1001)] {
            let bad = await resize(f, id, cols: c, rows: r)
            XCTAssertEqual(code(bad), .failed, "\(c)x\(r)")
        }
        let edges = await resize(f, id, cols: 1000, rows: 1)
        XCTAssertNil(code(edges))
        XCTAssertEqual(f.rig.children.last?.resizes.count, 2, "the refused sizes reached no pty")
        let other = await send(f, .terminalResize, ["stream": .string(id), "cols": .int(80), "rows": .int(24)],
                               holder: holder("com.example.other"))
        XCTAssertEqual(code(other), .notFound)
        // a reattach spawns at the size the extension last gave
        guard let first = f.rig.children.last else { return XCTFail("no client") }
        first.feed(Self.unacked)
        first.feed(Self.buffer + 1)
        await f.streams.reattachesSettled()
        XCTAssertEqual(f.rig.spawns.last?.cols, 1000)
        XCTAssertEqual(f.rig.spawns.last?.rows, 1)
    }

    /// Revoking terminal.write: input stops at once and the client flips passive on the next turn; the stream stays
    /// (terminal.read still holds).
    func testRevokeOfTerminalWriteFlipsPassiveWithinOneTurn() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        let pid = f.rig.children.last.map { String($0.pid) } ?? ""
        XCTAssertTrue(f.store.revoke(ext, .terminalWrite))
        XCTAssertFalse(f.streams.isActive(id), "no input from the revoke on")
        XCTAssertEqual(f.rig.turns, 1)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertEqual(f.rig.toggles.last?.args, ["--passive", "api", "--pid", pid])
        XCTAssertEqual(f.streams.count, 1)
        XCTAssertTrue(f.rig.signals.isEmpty)
        let late = await input(f, id, [0x61])
        XCTAssertEqual(code(late), .notGranted)
        XCTAssertEqual(f.rig.children.last?.written, [])
    }

    /// Held size: an active client that goes passive tells the Agents window (letGo, after its passive toggle exits 0),
    /// so the user's pane re-sends its size; an active client replaced after an overflow does too. A stream that was
    /// never active posts nothing.
    func testLetGoIsPostedWhenAnActiveClientGoesPassive() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        XCTAssertEqual(f.rig.letGos, [], "going active posts nothing")
        _ = await focus(f, id, false)
        XCTAssertEqual(f.rig.letGos, [], "not before the passive toggle")
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertEqual(f.rig.events.suffix(2), ["toggle --passive", "letgo api"])
        XCTAssertEqual(f.rig.letGos, ["api"])

        let g = fixture(write: true)
        _ = await attached(g)
        g.streams.connectionEnded(7)
        await g.streams.reattachesSettled()
        XCTAssertEqual(g.rig.letGos, [], "a passive stream holds no size")

        let h = fixture(write: true)
        _ = await activeStream(h)
        guard let old = h.rig.children.last else { return XCTFail("no client") }
        old.feed(Self.unacked)
        old.feed(Self.buffer + 1)
        await h.streams.reattachesSettled()
        XCTAssertEqual(h.rig.letGos, ["api"], "the replaced active client lets go")
        XCTAssertEqual(h.rig.spawns.count, 2)
    }

    /// Section 5's close order for an active client: the passive toggle first, then TERM (KILL 1 s later), then the
    /// let-go. A passive stream's close signals at once, with no toggle.
    func testCloseOfAnActiveClientTogglesPassiveThenTermThenLetsGo() async {
        let f = fixture(write: true)
        _ = await activeStream(f)
        guard let child = f.rig.children.last else { return XCTFail("no client") }
        let toggles = f.rig.toggles.count
        f.streams.connectionEnded(7)
        await f.streams.reattachesSettled()
        XCTAssertEqual(f.rig.toggles.count, toggles + 1)
        XCTAssertEqual(f.rig.toggles.last?.args, ["--passive", "api", "--pid", String(child.pid)])
        XCTAssertEqual(Array(f.rig.events.suffix(3)), ["toggle --passive", "sig \(SIGTERM)", "letgo api"])
        f.rig.runScheduled()
        XCTAssertEqual(f.rig.signals, [Sig(pid: child.pid, sig: SIGTERM), Sig(pid: child.pid, sig: SIGKILL)])
        XCTAssertEqual(f.streams.count, 0)
        // the toggle timing out (nil) still ends the client
        let g = fixture(write: true)
        _ = await activeStream(g)
        g.rig.status = nil
        g.streams.connectionEnded(7)
        await g.streams.reattachesSettled()
        XCTAssertEqual(g.rig.signals.map(\.sig), [SIGTERM])
    }

    /// A passive toggle that does not exit 0 would leave the client active: the stream closes instead.
    func testAFailedPassiveFlipEndsTheClient() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        f.rig.status = 1
        _ = await focus(f, id, false)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertEqual(f.streams.count, 0)
        XCTAssertEqual(f.rig.signals.map(\.sig), [SIGTERM])
        XCTAssertEqual(f.audit.read(ext: ext, limit: 20).last { $0.op == "terminal.detached" }?.detail, "passive toggle failed")
    }

    // MARK: the host's own frontmost check (#2662 n1, n5: the front comes from the notifications, never the reader)

    /// This test process's pid: the peer a row's connection 10 records, and the pid its note's fake app names.
    nonisolated static let selfPid: pid_t = ProcessInfo.processInfo.processIdentifier

    /// #2678: a running app that is never asked anything but its pid, so a note names exactly the pid the row means.
    /// NSRunningApplication.current is not used: until the test process checks in with LaunchServices (an earlier
    /// row in the same run touching NSApplication.shared) its processIdentifier is -1, so a filtered run named no peer.
    private final class FakeApp: NSRunningApplication, @unchecked Sendable {
        private let pid: pid_t
        init(pid: pid_t) { self.pid = pid; super.init() }
        override var processIdentifier: pid_t { pid }
    }

    /// The fake app with pid `pid`, for a note to name.
    private func app(_ pid: pid_t) -> NSRunningApplication { FakeApp(pid: pid) }

    /// NSWorkspace's didActivateApplication on the rig's center, naming `app` in its userInfo the way NSWorkspace does
    /// (nil: a note with no userInfo). The reader is left as it was: the host must take the pid from the note.
    private func activate(_ f: Fixture, _ app: NSRunningApplication?) {
        f.center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                      userInfo: app.map { [NSWorkspace.applicationUserInfoKey: $0] as [AnyHashable: Any] })
    }

    /// Prosper's own didResignActive / didBecomeActive on the rig's center.
    private func prosper(_ f: Fixture, _ name: Notification.Name) {
        f.center.post(name: name, object: nil)
    }

    private func okInputLines(_ f: Fixture) -> [ExtensionAuditLog.Entry] {
        f.audit.read(ext: ext, limit: 50).filter { $0.op == "terminal.input" && $0.outcome == "ok" }
    }

    /// focused:true from an extension whose app is not frontmost stays passive: no flip, input dropped.
    func testAFocusClaimWhileItsAppIsNotFrontmostStaysPassive() async {
        let f = fixture(write: true, front: Self.prosperPid)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        let on = await focus(f, id, true)
        XCTAssertEqual(on, .success(.object(["stream": .string(id), "focused": .bool(true)])), "the claim itself is taken")
        XCTAssertEqual(f.rig.turns, 0, "no flip while another app is frontmost")
        XCTAssertFalse(f.streams.isActive(id))
        let o = await input(f, id, [0x61])
        XCTAssertEqual(o, .success(.object(["stream": .string(id), "written": .int(0), "dropped": .bool(true)])))
        XCTAssertEqual(f.rig.children.last?.written, [])
        XCTAssertEqual(f.rig.toggles.count, 1, "only the attach's passive toggle ran")
        // nothing frontmost at all, and a connection with no recorded peer: still shut (nil never matches nil)
        let g = fixture(write: true, front: nil)
        let none = streamID(await attach(g, attachArgs(mode: "active"), connection: 9)) ?? ""
        _ = await focus(g, none, true)
        XCTAssertEqual(g.rig.turns, 0, "no recorded peer: never active")
    }

    /// n5: an activation note naming the extension's app opens the gate (with the focus claim and the grant), though
    /// the reader answers another pid: the pid is the note's. Without a focus claim the note alone opens nothing.
    func testAnActivationNoteNamingTheExtensionsAppOpensTheGate() async {
        let f = fixture(write: true, front: Self.prosperPid)
        f.streams.connectionOpened(10, peer: Self.selfPid)
        let id = streamID(await attach(f, attachArgs(mode: "active"), connection: 10)) ?? ""
        let pid = f.rig.children.last.map { String($0.pid) } ?? ""
        _ = await focus(f, id, true)
        XCTAssertEqual(f.rig.turns, 0)
        activate(f, app(Self.selfPid))
        XCTAssertEqual(f.rig.front, Self.prosperPid, "the reader still answers another pid")
        XCTAssertEqual(f.rig.turns, 1, "the note's app is the extension's: the gate opens")
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertTrue(f.streams.isActive(id))
        XCTAssertEqual(f.rig.toggles.last?.args, ["--active", "api", "--pid", pid])
        // without a focus claim the front alone opens nothing
        let g = fixture(write: true, front: Self.prosperPid)
        g.streams.connectionOpened(10, peer: Self.selfPid)
        let quiet = streamID(await attach(g, attachArgs(mode: "active"), connection: 10)) ?? ""
        activate(g, app(Self.selfPid))
        XCTAssertEqual(g.rig.turns, 0)
        XCTAssertFalse(g.streams.isActive(quiet))
        // without the write grant neither
        let h = fixture(write: true, front: Self.prosperPid)
        h.streams.connectionOpened(10, peer: Self.selfPid)
        let held = streamID(await attach(h, attachArgs(mode: "active"), connection: 10)) ?? ""
        _ = await focus(h, held, true)
        XCTAssertTrue(h.store.setGrant(holder(), .terminalWrite, false))
        activate(h, app(Self.selfPid))
        XCTAssertFalse(h.streams.isActive(held), "no terminal.write: shut")
        XCTAssertEqual(h.rig.turns, 0, "no terminal.write: no flip")
    }

    /// n5: switching from the extension's app to app B: the note names B while the reader still answers the
    /// extension's pid (frontmostApplication lags the note). The gate shuts at the note, input stops at once and the
    /// passive toggle runs on the next turn.
    func testAnActivationNoteNamingAnotherAppClosesTheGateWhileTheReaderLags() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        let pid = f.rig.children.last.map { String($0.pid) } ?? ""
        activate(f, app(Self.otherPid))
        XCTAssertEqual(f.rig.front, Self.appPid, "the reader still answers the extension's pid")
        XCTAssertFalse(f.streams.isActive(id), "input stops at the note")
        let late = await input(f, id, [0x61])
        XCTAssertEqual(late, .success(.object(["stream": .string(id), "written": .int(0), "dropped": .bool(true)])))
        XCTAssertEqual(f.rig.turns, 1)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertEqual(f.rig.toggles.last?.args, ["--passive", "api", "--pid", pid])
        XCTAssertEqual(f.rig.letGos, ["api"])
    }

    /// n5: a didActivateApplication note that names no app shuts the gate (fail closed), whatever the reader says.
    func testAnActivationNoteWithNoAppClosesTheGate() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        activate(f, nil)
        XCTAssertFalse(f.streams.isActive(id), "no app in the note: nothing known in front")
        XCTAssertEqual(f.rig.turns, 1)
        // a userInfo whose value is no NSRunningApplication names no app either
        let g = fixture(write: true)
        let other = await activeStream(g)
        g.center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                      userInfo: [NSWorkspace.applicationUserInfoKey: "com.example.app"] as [AnyHashable: Any])
        XCTAssertFalse(g.streams.isActive(other))
    }

    /// n5: Prosper resigning active while Prosper's own pid is in front clears the front (nothing known until the next
    /// didActivateApplication). The gate stays shut; the reader is not asked.
    func testProspersResignActiveClearsItsOwnFront() async {
        let f = fixture(write: true, front: Self.prosperPid)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        _ = await focus(f, id, true)
        XCTAssertEqual(f.streams.currentFront, Self.prosperPid, "Prosper's own pid in front")
        f.rig.front = Self.appPid
        prosper(f, ExtensionTerminalStreams.appResignedActive)
        XCTAssertTrue(f.streams.currentFront == nil, "didResignActive clears Prosper's own front")
        XCTAssertFalse(f.streams.isActive(id))
        XCTAssertEqual(f.rig.turns, 0)
        f.streams.firstFront(Self.appPid)
        XCTAssertTrue(f.streams.currentFront == nil, "the resign is a noted front: a late first read never replaces it")
        // becomeActive, then resign: shut, the front nil
        let g = fixture(write: true)
        let on = await activeStream(g)
        prosper(g, ExtensionTerminalStreams.appBecameActive)
        XCTAssertFalse(g.streams.isActive(on))
        g.rig.runTurns()
        await g.streams.flipsSettled()
        prosper(g, ExtensionTerminalStreams.appResignedActive)
        XCTAssertTrue(g.streams.currentFront == nil)
        XCTAssertFalse(g.streams.isActive(on))
    }

    /// n5: Prosper's resign and NSWorkspace's activation come from two centers in no set order. When the extension's
    /// activation lands first, the resign keeps it: the gate stays open. Resign first, then the activation: open.
    func testAResignNeverWipesAnActivationThatLandedFirst() async {
        let f = fixture(write: true, front: Self.prosperPid)
        f.streams.connectionOpened(10, peer: Self.selfPid)
        let id = streamID(await attach(f, attachArgs(mode: "active"), connection: 10)) ?? ""
        _ = await focus(f, id, true)
        activate(f, app(Self.selfPid))
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertTrue(f.streams.isActive(id), "the activation opened the gate")
        prosper(f, ExtensionTerminalStreams.appResignedActive)
        XCTAssertTrue(f.streams.isActive(id), "a late resign keeps the extension's front")
        XCTAssertEqual(f.streams.currentFront, Self.selfPid)
        XCTAssertEqual(f.rig.turns, 0)
        // resign first, then the activation: open
        let g = fixture(write: true, front: Self.prosperPid)
        g.streams.connectionOpened(10, peer: Self.selfPid)
        let other = streamID(await attach(g, attachArgs(mode: "active"), connection: 10)) ?? ""
        _ = await focus(g, other, true)
        prosper(g, ExtensionTerminalStreams.appResignedActive)
        XCTAssertTrue(g.streams.currentFront == nil)
        activate(g, app(Self.selfPid))
        XCTAssertEqual(g.rig.turns, 1)
        g.rig.runTurns()
        await g.streams.flipsSettled()
        XCTAssertTrue(g.streams.isActive(other))
    }

    /// n5: Prosper becoming active puts Prosper's own pid in front, never an extension's peer: the gate shuts.
    func testProspersBecomeActiveClosesTheGate() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        prosper(f, ExtensionTerminalStreams.appBecameActive)
        XCTAssertFalse(f.streams.isActive(id), "didBecomeActive shuts the gate")
        XCTAssertEqual(f.streams.currentFront, Self.prosperPid, "Prosper's own pid (the injected `own`)")
        XCTAssertEqual(f.rig.turns, 1)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertEqual(f.rig.toggles.last?.args.first, "--passive")
        XCTAssertEqual(ExtensionTerminalStreams.ownPid, ProcessInfo.processInfo.processIdentifier)
    }

    /// n5: the reader's first answer (made late when the streams are built off main) opens a waiting gate, but never
    /// overwrites a front a notification already set.
    func testTheFirstReadNeverOverwritesANotedFront() async {
        let f = fixture(write: true, front: nil)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        _ = await focus(f, id, true)
        XCTAssertEqual(f.rig.turns, 0)
        f.streams.firstFront(Self.appPid)
        XCTAssertEqual(f.rig.turns, 1, "the late first read opens the gate")
        // a note landed first: the late read is dropped
        let g = fixture(write: true)
        let on = await activeStream(g)
        activate(g, nil)
        g.rig.runTurns()
        await g.streams.flipsSettled()
        g.streams.firstFront(Self.appPid)
        XCTAssertFalse(g.streams.isActive(on))
        XCTAssertEqual(g.rig.turns, 0, "the noted front stands")
    }

    /// Another app frontmost (here the peer of another extension's connection) never opens this stream's gate.
    func testADifferentAppsPidFrontmostStaysPassive() async {
        let f = fixture(write: true, front: Self.otherPid)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        _ = await focus(f, id, true)
        XCTAssertEqual(f.rig.turns, 0)
        XCTAssertFalse(f.streams.isActive(id))
        // a peer pid that is no process (-1) is never recorded, even when the reader answers the same
        let g = fixture(write: true, front: -1)
        g.streams.connectionOpened(9, peer: -1)
        let bad = streamID(await attach(g, attachArgs(mode: "active"), connection: 9)) ?? ""
        _ = await focus(g, bad, true)
        XCTAssertEqual(g.rig.turns, 0, "a pid below 1 is not a peer")
        // a connection that ended forgets its peer
        let h = fixture(write: true)
        h.streams.connectionEnded(7)
        let after = streamID(await attach(h, attachArgs(mode: "active"))) ?? ""
        _ = await focus(h, after, true)
        XCTAssertEqual(h.rig.turns, 0, "the ended connection's peer is gone")
    }

    /// The reader and the names the live host uses: AppKit's own notification names, and under XCTest neither the
    /// workspace center nor NSWorkspace is read.
    func testTheLiveFrontmostSeamsReadNothingUnderXCTest() {
        XCTAssertEqual(ExtensionTerminalStreams.appResignedActive, NSApplication.didResignActiveNotification)
        XCTAssertEqual(ExtensionTerminalStreams.appBecameActive, NSApplication.didBecomeActiveNotification)
        XCTAssertTrue(ExtensionTerminalStreams.liveWorkspaceCenter == nil)
        XCTAssertTrue(ExtensionTerminalStreams.liveFrontmost() == nil)
    }

    /// ExtensionXPCHost's accept records each connection's peer pid for the streams (XPC glue no row can drive).
    func testTheAcceptRecordsThePeerPid() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/ProsperApp/Extensions/ExtensionXPCService.swift")
        let text = try String(contentsOf: src, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {"))
        let end = try XCTUnwrap(text.range(of: "c.invalidationHandler", range: start.upperBound..<text.endIndex))
        let body = String(text[start.upperBound..<end.lowerBound])
        XCTAssertTrue(body.contains("terminals?.connectionOpened(pushID, peer: c.processIdentifier)"))
    }

    // MARK: audit and close (#2662 n2, r1, r2)

    /// An extension typing into a session leaves one ok line per active period: two inputs give one; passive, active
    /// again and another input give a second.
    func testAWrittenInputWritesOneOkLinePerActivePeriod() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        _ = await input(f, id, [0x61])
        _ = await input(f, id, [0x62])
        XCTAssertEqual(f.rig.children.last?.written, [0x61, 0x62])
        XCTAssertEqual(okInputLines(f).count, 1, "one line for the active period, none per keystroke")
        XCTAssertEqual(okInputLines(f).last?.grant, "terminal.write")
        XCTAssertEqual(okInputLines(f).last?.session, "api")
        _ = await focus(f, id, false)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        _ = await focus(f, id, true)
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertTrue(f.streams.isActive(id))
        XCTAssertEqual(okInputLines(f).count, 1, "going active alone writes none")
        _ = await input(f, id, [0x63])
        XCTAssertEqual(okInputLines(f).count, 2, "a new active period: a second line")
        XCTAssertEqual(dropLines(f), 0)
    }

    /// A close while the active toggle runs (the gate held, its exit not in) ends the client and lets the pane take
    /// its size back.
    func testACloseWhileTheActiveToggleRunsLetsGo() async {
        let f = fixture(write: true)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        _ = await focus(f, id, true)
        let streams = f.streams
        f.rig.during = { rig in
            guard rig.toggles.last?.args.first == "--active" else { return }
            streams.connectionEnded(7)
        }
        f.rig.runTurns()
        await f.streams.flipsSettled()
        await f.streams.reattachesSettled()
        XCTAssertEqual(f.streams.count, 0)
        XCTAssertEqual(f.rig.signals.map(\.sig), [SIGTERM])
        XCTAssertEqual(f.rig.letGos, ["api"], "the extension's size is let go")
    }

    /// QA r2: a write ends a drop burst on its own: drops while the active toggle runs (line 1), the toggle exits 0,
    /// a write, then an overflow takes the client away with no gate change: the next drop writes a second line.
    func testAWriteBetweenTwoDropBurstsGivesTwoLines() async {
        let f = fixture(write: true)
        let id = streamID(await attach(f, attachArgs(mode: "active"))) ?? ""
        _ = await focus(f, id, true)
        _ = await input(f, id, [0x61])
        _ = await input(f, id, [0x62])
        XCTAssertEqual(dropLines(f), 1, "the drops before the toggle exits: one burst")
        f.rig.runTurns()
        await f.streams.flipsSettled()
        XCTAssertEqual(dropLines(f), 1, "the toggle exiting 0 is no new burst")
        let w = await input(f, id, [0x63])
        XCTAssertEqual(w, .success(.object(["stream": .string(id), "written": .int(1)])))
        guard let old = f.rig.children.last else { return XCTFail("no client") }
        f.rig.holdWaits = true   // the reattach waits for its client's first output
        let waits = f.rig.waits.count
        old.feed(Self.unacked)
        old.feed(Self.buffer + 1)
        _ = await input(f, id, [0x64])
        XCTAssertEqual(dropLines(f), 2, "the first drop after a write writes its line")
        await until { f.rig.waits.count > waits }
        f.rig.holdWaits = false
        f.rig.fireWaits()
        await f.streams.reattachesSettled()
    }

    // MARK: limits

    /// One attach per extension and session every 2 s: the second, at once, is rate_limited before any spawn, with its
    /// one audit line. Another session or another extension has its own slot; 2 s later the session attaches again.
    func testTwoQuickAttachesToTheSameSessionGiveOneSpawnAndRateLimited() async {
        let f = fixture()
        f.rig.tick = 0
        f.rig.clock = 1000
        _ = await attached(f)
        let again = await attach(f)
        XCTAssertEqual(code(again), .rateLimited)
        XCTAssertEqual(f.rig.spawns.count, 1, "no spawn past the rate")
        let last = f.audit.read(ext: ext, limit: 10).last
        XCTAssertEqual(last?.op, "terminal.attach")
        XCTAssertEqual(last?.outcome, "refused")
        XCTAssertEqual(last?.detail, "rate_limited")
        _ = await attached(f, "api-qa")
        _ = await attached(f, holder: holder("com.example.other"), connection: 8)
        XCTAssertEqual(f.rig.spawns.count, 3, "another session, another extension: their own slots")
        f.rig.clock = 1001.9
        let early = await attach(f)
        XCTAssertEqual(code(early), .rateLimited, "1.9 s later")
        XCTAssertEqual(f.rig.spawns.count, 3)
        f.rig.clock = 1002
        let later = await attach(f)
        XCTAssertNotNil(streamID(later), "2 s later: \(message(later))")
        XCTAssertEqual(f.rig.spawns.count, 4)
    }

    func testStreamCapsPerExtensionAndPerApp() async {
        let f = fixture()
        for _ in 0..<ProsperExtensionLimits.terminalStreamsPerExtension { _ = await attached(f) }
        let ninth = await attach(f)
        XCTAssertEqual(code(ninth), .rateLimited)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 20).last?.outcome, "refused")
        let other = holder("com.example.other"), third = holder("com.example.third")
        let room = ProsperExtensionLimits.terminalStreamsPerApp - ProsperExtensionLimits.terminalStreamsPerExtension
        for _ in 0..<room { _ = await attached(f, holder: other, connection: 8) }
        XCTAssertEqual(f.streams.count, ProsperExtensionLimits.terminalStreamsPerApp)
        let over = await attach(f, holder: third, connection: 9)
        XCTAssertEqual(code(over), .rateLimited)
        XCTAssertEqual(f.audit.read(ext: "com.example.third", limit: 5).count, 1, "one audit line for the refused attach")
        XCTAssertEqual(f.rig.spawns.count, ProsperExtensionLimits.terminalStreamsPerApp)
    }

    // MARK: detach (#2674)

    private func detach(_ f: Fixture, _ stream: String, holder h: GrantHolder? = nil,
                        connection: UInt64 = 7) async -> Reply.Outcome {
        let request = Request(id: "r4", op: .terminalDetach, args: .object(["stream": .string(stream)]))
        return await f.dispatch.outcome(request, holder: h ?? holder(), connection: connection)
    }

    private func detachedLines(_ f: Fixture, _ id: String? = nil) -> [ExtensionAuditLog.Entry] {
        f.audit.read(ext: id ?? ext, limit: 50).filter { $0.op == "terminal.detached" }
    }

    /// A detach frees its slot in the per-extension cap at once: with 8 streams the 9th attach is refused, after one
    /// detach it works. The detached client gets SIGTERM then SIGKILL by its recorded pid (no other client is signalled),
    /// and one `terminal.detached` line ("extension detached", its session) is written.
    func testDetachFreesItsSlotSoTheNinthAttachWorks() async {
        let f = fixture()
        var ids: [String] = []
        for _ in 0..<ProsperExtensionLimits.terminalStreamsPerExtension { ids.append(await attached(f)) }
        let ninth = await attach(f)
        XCTAssertEqual(code(ninth), .rateLimited, "the cap is full")
        guard let first = ids.first, let pid = f.streams.pid(of: first) else { return XCTFail("no first stream") }
        let o = await detach(f, first)
        XCTAssertEqual(o, .success(.object(["detached": .bool(true)])))
        XCTAssertEqual(f.streams.count, ProsperExtensionLimits.terminalStreamsPerExtension - 1, "its slot is free at once")
        XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM)], "only the detached client, SIGTERM first")
        XCTAssertEqual(f.rig.scheduled, [1], "SIGKILL 1 s later")
        f.rig.runScheduled()
        XCTAssertEqual(f.rig.signals, [Sig(pid: pid, sig: SIGTERM), Sig(pid: pid, sig: SIGKILL)])
        let lines = detachedLines(f)
        XCTAssertEqual(lines.count, 1, "one audit line per detach")
        XCTAssertEqual(lines.last?.detail, "extension detached")
        XCTAssertEqual(lines.last?.session, "api")
        XCTAssertEqual(lines.last?.grant, Grant.terminalRead.rawValue)
        let again = await attach(f)
        XCTAssertNotNil(streamID(again), "the 9th attach after a detach: \(message(again))")
        XCTAssertEqual(f.streams.count, ProsperExtensionLimits.terminalStreamsPerExtension)
    }

    /// Output the detached client still gives is never pushed, and the stream answers not_found from then on.
    func testOutputAfterDetachIsNotDelivered() async {
        let f = fixture()
        let id = await attached(f)
        guard let child = f.rig.children.last else { return XCTFail("no client") }
        child.feed([0x41, 0x42])
        XCTAssertEqual(f.rig.outputs(id).count, 1, "live output goes out")
        _ = await detach(f, id)
        child.feed([0x43, 0x44])
        child.feed(Self.chunk)
        XCTAssertEqual(f.rig.outputs(id).count, 1, "nothing after the detach")
        XCTAssertTrue(f.streams.buffered(of: id) == nil, "nothing held for it either")
        let late = await ack(f, id, 1)
        XCTAssertEqual(code(late), .notFound)
    }

    /// An active stream detached closes as a connection's end closes it (the passive toggle first, then TERM, then the
    /// let-go, so the user's pane takes its size back), input and focus answer not_found, and the connection stays: a
    /// new active stream on it still goes active (its peer is still recorded).
    func testDetachingAnActiveStreamReleasesItLikeAConnectionEnd() async {
        let f = fixture(write: true)
        let id = await activeStream(f)
        guard let child = f.rig.children.last else { return XCTFail("no client") }
        let toggles = f.rig.toggles.count
        let o = await detach(f, id)
        XCTAssertEqual(o, .success(.object(["detached": .bool(true)])))
        await f.streams.reattachesSettled()
        XCTAssertEqual(f.rig.toggles.count, toggles + 1)
        XCTAssertEqual(f.rig.toggles.last?.args, ["--passive", "api", "--pid", String(child.pid)])
        XCTAssertEqual(Array(f.rig.events.suffix(3)), ["toggle --passive", "sig \(SIGTERM)", "letgo api"])
        XCTAssertEqual(f.rig.letGos, ["api"])
        XCTAssertFalse(f.streams.isActive(id))
        let typed = await input(f, id, [0x61])
        XCTAssertEqual(code(typed), .notFound)
        XCTAssertTrue(child.written.isEmpty, "no input reaches the detached client")
        let focused = await focus(f, id, true)
        XCTAssertEqual(code(focused), .notFound)
        XCTAssertEqual(f.rig.turns, 0, "no flip queued for it")
        let next = await activeStream(f)
        XCTAssertNotEqual(next, id)
        XCTAssertTrue(f.streams.isActive(next), "the connection still serves")
    }

    /// Only a stream this connection attached: another extension's stream, this extension's stream on another
    /// connection and an unknown id are not_found, and none of them is touched (no signal, no line, its output still
    /// goes out).
    func testAnotherConnectionsStreamIsNotFoundAndUntouched() async {
        let f = fixture()
        let theirs = await attached(f, holder: holder("com.example.other"), connection: 8)
        let mineElsewhere = await attached(f, "api-qa", connection: 9)
        let o = await detach(f, theirs)
        XCTAssertEqual(code(o), .notFound, "another extension's stream")
        let viaTheirs = await detach(f, theirs, holder: holder("com.example.other"), connection: 7)
        XCTAssertEqual(code(viaTheirs), .notFound, "its own extension, but not the connection that attached it")
        let elsewhere = await detach(f, mineElsewhere)
        XCTAssertEqual(code(elsewhere), .notFound, "this extension's stream on another connection")
        let unknown = await detach(f, "t99")
        XCTAssertEqual(code(unknown), .notFound)
        XCTAssertEqual(f.streams.count, 2)
        XCTAssertTrue(f.rig.signals.isEmpty, "nothing signalled")
        XCTAssertTrue(f.rig.scheduled.isEmpty)
        XCTAssertTrue(detachedLines(f).isEmpty && detachedLines(f, "com.example.other").isEmpty, "no line")
        f.rig.children.first?.feed([0x41])
        XCTAssertEqual(f.rig.outputs(theirs).count, 1, "their output still goes out")
        let own = await detach(f, theirs, holder: holder("com.example.other"), connection: 8)
        XCTAssertEqual(own, .success(.object(["detached": .bool(true)])), "its own connection detaches it")
    }

    /// A second detach of the same stream is not_found and signals nothing more; a detach with no stream id is failed,
    /// and an extension without terminal.read is not_granted (nothing closes either way).
    func testDetachTwiceIsNotFoundAndArgsAndGrantAreChecked() async {
        let f = fixture()
        let id = await attached(f)
        let kept = await attached(f, "api-qa")
        let none = await send(f, .terminalDetach, [:])
        XCTAssertEqual(code(none), .failed)
        let empty = await detach(f, "")
        XCTAssertEqual(code(empty), .failed)
        let ungranted = await detach(f, id, holder: holder("com.example.none"))
        XCTAssertEqual(code(ungranted), .notGranted)
        XCTAssertEqual(f.streams.count, 2, "nothing closed")
        XCTAssertTrue(f.rig.signals.isEmpty)
        let once = await detach(f, id)
        XCTAssertEqual(once, .success(.object(["detached": .bool(true)])))
        let twice = await detach(f, id)
        XCTAssertEqual(code(twice), .notFound)
        XCTAssertEqual(f.rig.signals.count, 1, "one SIGTERM, from the first detach")
        XCTAssertEqual(detachedLines(f).count, 1)
        XCTAssertEqual(f.streams.count, 1)
        XCTAssertTrue(f.streams.pid(of: kept) != nil, "the other stream stays")
    }

    // MARK: death

    func testConnectionEndSendsTermThenKillToTheRecordedPidsOnly() async {
        let f = fixture()
        let a = await attached(f, connection: 7)
        let b = await attached(f, "api-qa", connection: 7)
        let kept = await attached(f, connection: 8)
        let pa = f.streams.pid(of: a), pb = f.streams.pid(of: b), pk = f.streams.pid(of: kept)
        XCTAssertTrue(pa != nil && pb != nil && pk != nil)
        f.streams.connectionEnded(7)
        XCTAssertEqual(Set(f.rig.signals.map(\.pid)), Set([pa, pb].compactMap { $0 }))
        XCTAssertTrue(f.rig.signals.allSatisfy { $0.sig == SIGTERM }, "SIGTERM first")
        XCTAssertEqual(f.rig.scheduled, [1, 1], "SIGKILL 1 s later")
        f.rig.runScheduled()
        let kills = f.rig.signals.filter { $0.sig == SIGKILL }
        XCTAssertEqual(Set(kills.map(\.pid)), Set([pa, pb].compactMap { $0 }))
        XCTAssertEqual(f.rig.signals.count, 4, "nothing else signalled")
        XCTAssertFalse(f.rig.signals.contains { $0.pid == pk }, "the other connection's client is untouched")
        XCTAssertTrue(f.rig.children.allSatisfy { $0.terminates == 0 }, "no SIGHUP through the child")
        XCTAssertEqual(f.streams.count, 1)
        XCTAssertEqual(f.streams.pid(of: kept), pk)
        let lines = f.audit.read(ext: ext, limit: 10).filter { $0.op == "terminal.detached" }
        XCTAssertEqual(lines.count, 1, "one audit line")
        XCTAssertEqual(lines.last?.detail, "extension exited")
        let late = await ack(f, a, 1)
        XCTAssertEqual(code(late), .notFound, "a closed stream is gone")
    }

    /// The connection's invalidation cancels its requests first: an attach still running then never leaves a stream.
    func testAnAttachCancelledByItsConnectionsEndLeavesNoStream() async {
        let f = fixture()
        let d = f.dispatch, h = holder(), request = Request(id: "r1", op: .terminalAttach, args: attachArgs())
        let task = Task { await d.outcome(request, holder: h, connection: 7) }
        task.cancel()
        let o = await task.value
        XCTAssertEqual(code(o), .failed)
        XCTAssertEqual(f.streams.count, 0)
        XCTAssertEqual(f.rig.signals.map(\.sig), [SIGTERM], "its client is ended by its pid")
        XCTAssertEqual(f.rig.signals.map(\.pid), f.rig.children.map(\.pid))
    }

    func testKillIsSkippedWhenTheClientExitedAfterTerm() async {
        let f = fixture()
        let id = await attached(f)
        f.streams.connectionEnded(7)
        XCTAssertEqual(f.rig.signals.map(\.sig), [SIGTERM])
        f.rig.children.last?.io.exit(0)   // reaped: its pid may be another process's by now
        f.rig.runScheduled()
        XCTAssertEqual(f.rig.signals.map(\.sig), [SIGTERM], "no SIGKILL to a reaped pid")
        XCTAssertNil(f.streams.pid(of: id))
    }

    func testRevokeClosesThatExtensionsStreamsWithTermThenKill() async {
        let f = fixture()
        let mine = await attached(f)
        let theirs = await attached(f, holder: holder("com.example.other"), connection: 8)
        let pm = f.streams.pid(of: mine), pt = f.streams.pid(of: theirs)
        XCTAssertTrue(f.store.revoke(ext, .terminalRead))
        XCTAssertEqual(f.rig.signals, [pm.map { Sig(pid: $0, sig: SIGTERM) }].compactMap { $0 })
        f.rig.runScheduled()
        XCTAssertEqual(f.rig.signals.map(\.sig), [SIGTERM, SIGKILL])
        XCTAssertFalse(f.rig.signals.contains { $0.pid == pt })
        XCTAssertNil(f.streams.pid(of: mine))
        XCTAssertEqual(f.streams.pid(of: theirs), pt)
        let lines = f.audit.read(ext: ext, limit: 10).filter { $0.op == "terminal.detached" }
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.detail, "grant revoked")
        XCTAssertEqual(lines.last?.session, "api")
    }

    func testAnotherGrantsRevokeLeavesTheStreams() async {
        let f = fixture()
        let id = await attached(f)
        let h = GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.terminalRead, .feedSessions])
        XCTAssertTrue(f.store.setGrant(h, .feedSessions, true))
        XCTAssertTrue(f.store.revoke(ext, .feedSessions))
        XCTAssertTrue(f.rig.signals.isEmpty)
        XCTAssertNotNil(f.streams.pid(of: id))
    }

    /// The session ended (its client exited on its own): the stream closes with one "session ended" line, so the
    /// extension's next ack is not_found with a reason in the log.
    func testAClientThatExitsOnItsOwnFreesItsStreamWithASessionEndedLine() async {
        let f = fixture()
        let id = await attached(f)
        f.rig.children.last?.io.exit(0)
        XCTAssertEqual(f.streams.count, 0)
        XCTAssertNil(f.streams.pid(of: id))
        f.rig.runScheduled()
        XCTAssertTrue(f.rig.signals.isEmpty, "nothing to signal: it is gone")
        let lines = f.audit.read(ext: ext, limit: 10).filter { $0.op == "terminal.detached" }
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.last?.detail, "session ended")
        XCTAssertEqual(lines.last?.session, "api")
        XCTAssertEqual(lines.last?.outcome, "ok")
        let late = await ack(f, id, 1)
        XCTAssertEqual(code(late), .notFound)
    }

    // MARK: wiring

    final class Sink: ExtensionPushSink, @unchecked Sendable {
        private let lock = NSLock()
        private var _got: [Push] = []
        var got: [Push] { lock.withLock { _got } }
        func push(_ envelope: Data) {
            guard case .push(let p)? = try? Envelope.decode(envelope) else { return }
            lock.withLock { _got.append(p) }
        }
    }

    final class NoSources: ExtensionFeedSources, @unchecked Sendable {
        func sessionRows() -> [JSONValue] { [] }
        func questions() -> [String: [Question]] { [:] }
        func poolStatus() -> CCPoolStatus? { nil }
    }

    /// The hub's push hook: in call order on the connection's own queue, each with the connection's next seq.
    func testHubPushKeepsCallOrderOnItsConnection() {
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-terminal-hub"), center: NotificationCenter())
        let inPlace: ExtensionFeedHub.PushRun = { _, block in block() }
        let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: NoSources(), grants: store), pushRun: inPlace)
        let sink = Sink()
        let id = hub.register(record: ext, sink: sink)
        XCTAssertTrue(hub.push(.terminalOutput, data: .object(["seq": .int(1)]), to: id))
        XCTAssertTrue(hub.push(.terminalResync, data: .object(["stream": .string("t1")]), to: id))
        XCTAssertTrue(hub.push(.terminalOutput, data: .object(["seq": .int(2)]), to: id))
        XCTAssertEqual(sink.got.map(\.seq), [1, 2, 3])
        XCTAssertEqual(sink.got.map(\.event), [.terminalOutput, .terminalResync, .terminalOutput])
        hub.unregister(id)
        XCTAssertFalse(hub.push(.terminalOutput, data: .null, to: id), "a gone connection takes no push")
    }

    func testDispatchFeedsRegistersTheTerminalOps() {
        let f = fixture()
        let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: NoSources(), grants: f.store))
        let d = ExtensionXPCDispatch.feeds(grants: f.store, audit: nil, hub: hub, terminals: f.streams)
        XCTAssertNotNil(d.handlers[.terminalAck])
        XCTAssertNotNil(d.connectionHandlers[.terminalAttach])
        XCTAssertNotNil(d.connectionHandlers[.subscribe])
        let none = ExtensionXPCDispatch.feeds(grants: f.store, audit: nil, hub: hub)
        XCTAssertNil(none.connectionHandlers[.terminalAttach])
    }
}
