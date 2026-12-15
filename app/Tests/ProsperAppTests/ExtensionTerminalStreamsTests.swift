import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp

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
        func write(_ bytes: [UInt8]) {}
        func resize(cols: Int, rows: Int) {}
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
        func signal(_ pid: pid_t, _ sig: Int32) { lock.withLock { _signals.append(Sig(pid: pid, sig: sig)) } }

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
    }

    private func fixture(grant: Bool = true) -> Fixture {
        let center = NotificationCenter()
        let store = ExtensionGrantStore(defaults: scratchDefaults("ext-terminal"), center: center)
        let audit = ExtensionAuditLog(directory: tempDir(), now: { Self.fixed })
        let rig = Rig()
        let streams = ExtensionTerminalStreams(
            grants: store, audit: audit, pusher: rig, sessions: rig,
            spawn: { r, io in rig.spawn(r, io) },
            signal: { pid, sig in rig.signal(pid, sig) },
            schedule: { s, block in rig.schedule(s, block) },
            wait: { s, block in rig.wait(s, block) },
            shim: { rig.shim },
            dchVersion: { _ in rig.version },
            toggle: { r in await rig.toggle(r) },
            now: { rig.now() },
            center: center)
        let d = ExtensionXPCDispatch(grants: store, audit: audit, handlers: streams.handlers(),
                                     connectionHandlers: streams.connectionHandlers())
        if grant {
            for id in [ext, "com.example.other", "com.example.third"] {
                XCTAssertTrue(store.setGrant(holder(id), .terminalRead, true))
            }
        }
        return Fixture(streams: streams, dispatch: d, store: store, audit: audit, rig: rig)
    }

    private func holder(_ id: String? = nil) -> GrantHolder {
        GrantHolder(id: id ?? ext, trusted: true, isSystem: false, requested: [.terminalRead])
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

    func testActiveModeIsUnsupportedInThisPhase() async {
        let f = fixture()
        let o = await attach(f, attachArgs(mode: "active"))
        XCTAssertEqual(code(o), .unsupported)
        XCTAssertTrue(message(o).contains("later"), message(o))
        XCTAssertEqual(f.rig.spawns.count, 0)
        XCTAssertEqual(f.audit.read(ext: ext, limit: 10).last?.detail, "unsupported")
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

    /// More than the buffer before the toggle exits 0: none of it went out, so the buffer is only dropped. No resync
    /// for a stream the extension was never told about, no reattach, the client stays, and the stream goes live.
    func testAnOverflowBeforeTheClientIsPassiveOnlyDropsTheBuffer() async {
        let f = fixture()
        let streams = f.streams, over = Self.buffer + 1
        f.rig.during = { rig in
            rig.during = nil   // once: a reattach's toggle (under a mutant) feeds nothing more
            rig.children.last?.feed(over)
            XCTAssertTrue(rig.pushes.isEmpty, "no resync and no output while the client is still active")
            XCTAssertEqual(streams.count, 1)
        }
        let id = await attached(f)
        await f.streams.reattachesSettled()
        XCTAssertEqual(f.rig.spawns.count, 1, "one spawn: no reattach")
        XCTAssertFalse(f.rig.pushes.contains { $0.event == .terminalResync }, "no resync")
        XCTAssertTrue(f.rig.signals.isEmpty, "the client stays")
        XCTAssertEqual(f.rig.toggles.count, 1)
        XCTAssertEqual(f.streams.pid(of: id), f.rig.children.last?.pid)
        XCTAssertEqual(f.streams.buffered(of: id), 0, "the buffer was dropped")
        XCTAssertTrue(f.rig.outputs(id).isEmpty, "none of the dropped bytes went out")
        f.rig.children.last?.feed(5)
        XCTAssertEqual(f.rig.outputs(id).map { bytes($0).count }, [5], "the stream is live")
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
