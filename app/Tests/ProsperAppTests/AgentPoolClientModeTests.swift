import CCPoolKeeperCore
import Darwin
import Foundation
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool
import ProsperEngineKernel

/// The exit-watch seam's recorder: no process is ever watched; `exit(_:)` fires the watch a row names.
final class AgentPoolExitWatches: @unchecked Sendable {
    private let lock = NSLock()
    private var _watched: [pid_t] = []
    private var _cancelled: [pid_t] = []
    private var fires: [pid_t: @Sendable () -> Void] = [:]
    var watched: [pid_t] { lock.withLock { _watched } }
    var cancelled: [pid_t] { lock.withLock { _cancelled } }
    private var _gone = false
    /// QA q1774: every pid watched is gone already, so the watch fires inside watch() (kqueue delivers ESRCH as NOTE_EXIT).
    var gone: Bool { get { lock.withLock { _gone } } set { lock.withLock { _gone = newValue } } }
    func watch(_ pid: pid_t, _ fire: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let now = lock.withLock { _watched.append(pid); fires[pid] = fire; return _gone }
        if now { fire() }
        return { [self] in lock.withLock { _cancelled.append(pid) } }
    }
    func exit(_ pid: pid_t) { lock.withLock { fires[pid] }?() }
}

/// The re-probe timer seam's recorder: no real timer; `fire()` runs the armed timer's closure once, as a tick would.
final class AgentPoolReprobeTimers: @unchecked Sendable {
    private let lock = NSLock()
    private var _armed: [(interval: TimeInterval, tolerance: TimeInterval)] = []
    private var _cancelled = 0
    private var live: (@Sendable () -> Void)?
    private var last: (@Sendable () -> Void)?
    var armed: Int { lock.withLock { _armed.count } }
    var cancelled: Int { lock.withLock { _cancelled } }
    var lastInterval: TimeInterval? { lock.withLock { _armed.last?.interval } }
    var lastTolerance: TimeInterval? { lock.withLock { _armed.last?.tolerance } }
    var isArmed: Bool { lock.withLock { live != nil } }
    func every(_ interval: TimeInterval, _ tolerance: TimeInterval, _ fire: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        lock.withLock { _armed.append((interval, tolerance)); live = fire; last = fire }
        return { [self] in lock.withLock { _cancelled += 1; live = nil } }
    }
    func fire() { lock.withLock { live }?() }
    /// A tick already in flight when its timer was cancelled: the last armed closure, cancelled or not.
    func fireStale() { lock.withLock { last }?() }
}

/// Counts the service's status-change hook (the pane's redraw).
final class AgentPoolHookCount: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func hit() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}

/// #2700 (docs/prosper-as-library.md 2.6 (c), section 3 step 8; OQ-251): the pool's client mode for a non-Prosper host,
/// Prosper's re-probe when the ccpool holder exits, the hand-over on the owner lock's role, and the keeper's peer identity.
/// The probe answers and the exit watch are fakes; no process is watched or signalled, no Keychain item is read. A row
/// that reaches the bind uses a free ephemeral loopback port (never the production one); the others bind nothing.
final class AgentPoolClientModeTests: XCTestCase {
    private let dead = URL(string: "http://127.0.0.1:9")!
    private let fakePort: UInt16 = 47_031

    /// A loopback port nothing listens on: bound by the kernel's pick, then closed at once.
    private func freePort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { XCTFail("socket"); return 0 }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        XCTAssertTrue(ok, "bind")
        return UInt16(bigEndian: addr.sin_port)
    }

    private func config(port: UInt16, probe: AgentPoolProbeScript, client: Bool, watches: AgentPoolExitWatches? = nil,
                        timers: AgentPoolReprobeTimers? = nil, owned: Bool = true, listens: Bool = true) -> AgentPoolServiceConfig {
        var cfg = AgentPoolServiceConfig()
        cfg.port = port
        cfg.upstream = dead
        cfg.portProbe = { _, _ in probe.next() }
        cfg.userPids = { [] }
        cfg.ownedByUser = { _ in false }
        cfg.signal = { _, _ in false }
        cfg.clientMode = client
        if let watches {
            // QA q1774: only a holder of this user that listens on the port is watched. The rows with an exit-watch
            // recorder name a local holder unless they say otherwise (the take-over's fake signal still refuses).
            cfg.ownedByUser = { _ in owned }
            cfg.listensOn = { _, _ in listens }
            cfg.parentPid = { _ in nil }
            cfg.watchExit = { watches.watch($0, $1) }
        }
        if let timers { cfg.every = { timers.every($0, $1, $2) } }
        return cfg
    }

    private func service(port: UInt16, probe: AgentPoolProbeScript, client: Bool, watches: AgentPoolExitWatches? = nil,
                         timers: AgentPoolReprobeTimers? = nil, logger: AgentPoolCapturingLogger = AgentPoolCapturingLogger(),
                         owned: Bool = true, listens: Bool = true) -> AgentPoolService {
        AgentPoolService(config: config(port: port, probe: probe, client: client, watches: watches, timers: timers,
                                        owned: owned, listens: listens),
                         store: AgentPoolStore(directory: tempDir("cm").appendingPathComponent("ccpool")),
                         secrets: AgentPoolMemorySecrets(), logger: logger)
    }

    private func routed(_ svc: AgentPoolService) -> AgentPool.EnvDelta {
        svc.routing(on: { true }).delta(["claude"], wait: false, env: nil)
    }

    private func until(_ deadline: TimeInterval = 5, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(deadline)
        while !done(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// A ccpool proxy answers: a client-mode pool binds nothing and its new Claude sessions go to that proxy, with no
    /// account of its own. Prosper's pool (not client mode) shows the same hold and routes nothing, as before.
    func testAProxyThatAnswersGetsTheSessionsAndNothingBinds() {
        let probe = AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python")])
        let client = service(port: fakePort, probe: probe, client: true)
        XCTAssertEqual(client.start(), .heldByAgentPool(pid: 4242))
        XCTAssertEqual(probe.calls, 1)
        XCTAssertFalse(client.store.hasAccounts)
        XCTAssertEqual(client.holderPort, fakePort)
        XCTAssertEqual(routed(client), AgentPool.EnvDelta(set: [AgentPool.baseURLKey: AgentPool.baseURL(port: fakePort)]))
        XCTAssertEqual(client.routing(on: { false }).delta(["claude"], wait: false, env: nil), AgentPool.EnvDelta(),
                       "the toggle off routes nothing")

        let prosper = service(port: fakePort, probe: AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python")]), client: false)
        XCTAssertEqual(prosper.start(), .heldByAgentPool(pid: 4242))
        XCTAssertTrue(prosper.holderPort == nil)
        XCTAssertEqual(routed(prosper), AgentPool.EnvDelta(), "Prosper routes only through a pool it runs")
    }

    /// Anything else answers (another program, or a keeper holding the port through a relaunch): the pool waits. It binds
    /// nothing and routes nothing.
    func testAForeignAnswerWaits() {
        let probe = AgentPoolProbeScript([.other])
        let client = service(port: fakePort, probe: probe, client: true)
        XCTAssertEqual(client.start(), .heldByOther)
        XCTAssertTrue(client.holderPort == nil)
        XCTAssertEqual(routed(client), AgentPool.EnvDelta())
    }

    /// Nothing answers: the pool binds as today. A follower (it yields the port) leaves the free port free.
    func testNothingAnsweringBindsUnlessTheHostFollows() throws {
        let port = freePort()
        let svc = service(port: port, probe: AgentPoolProbeScript([.free]), client: true)
        try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
        XCTAssertEqual(svc.start(), .running(port: port))
        svc.stop()

        let probe = AgentPoolProbeScript([.free])
        let follower = service(port: freePort(), probe: probe, client: true)
        try follower.store.addAccount(label: "api", token: "tok-api", secrets: follower.secrets)
        follower.yieldsPort = true
        XCTAssertEqual(follower.start(), .stopped, "a follower binds nothing")
        XCTAssertEqual(probe.calls, 1, "it still probed")
        XCTAssertEqual(routed(follower), AgentPool.EnvDelta())
    }

    /// Prosper's own pool: the ccpool that held the port is watched under the pid its health answer named (once, however
    /// many settles see it), and its exit probes again; a free port then starts. The watch ends with it.
    func testTheHoldersExitProbesAgainAndStarts() async throws {
        let port = freePort()
        let watches = AgentPoolExitWatches()
        let probe = AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python"), .ccpool(pid: 4242, impl: "python"), .free])
        let svc = service(port: port, probe: probe, client: false, watches: watches)
        try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
        let life = AgentPoolLifecycle(service: svc)
        life.live = true
        await life.settle()
        await life.settle()
        XCTAssertEqual(svc.status, .heldByAgentPool(pid: 4242))
        XCTAssertEqual(watches.watched, [4242], "one watch for the holder's pid")
        XCTAssertEqual(watches.cancelled, [])
        watches.exit(4242)
        try await until { svc.status == .running(port: port) }
        XCTAssertEqual(svc.status, .running(port: port), "the exit re-probed and the free port started")
        XCTAssertEqual(probe.calls, 3)
        XCTAssertEqual(watches.cancelled, [4242])
        XCTAssertTrue(life.quit(timeout: 5))
        XCTAssertEqual(svc.status, .stopped)
    }

    /// A holder that names no pid, or a status that is not a ccpool hold, is never watched.
    func testOnlyAKnownCcpoolPidIsWatched() async throws {
        let watches = AgentPoolExitWatches()
        let probe = AgentPoolProbeScript([.ccpool(pid: nil, impl: nil), .other, .ccpool(pid: 1, impl: nil)])
        let svc = service(port: fakePort, probe: probe, client: false, watches: watches)
        try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
        let life = AgentPoolLifecycle(service: svc)
        life.live = true
        await life.settle()
        XCTAssertEqual(svc.status, .heldByAgentPool(pid: nil))
        await life.settle()
        XCTAssertEqual(svc.status, .heldByOther)
        await life.settle()
        XCTAssertEqual(svc.status, .heldByAgentPool(pid: 1))
        XCTAssertEqual(watches.watched, [], "no pid, another program, or pid 1: no watch")
    }

    /// A watch the next settle ended (the holder changed) fires into nothing: no extra probe. The take-over's answer and
    /// the quit keep the watch current too.
    func testAnEndedWatchIsIgnoredAndTakeOverAndQuitKeepItCurrent() async throws {
        let watches = AgentPoolExitWatches()
        let probe = AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python"), .other])
        let svc = service(port: fakePort, probe: probe, client: false, watches: watches)
        try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
        let life = AgentPoolLifecycle(service: svc)
        life.live = true
        await life.settle()
        await life.settle()
        XCTAssertEqual(watches.cancelled, [4242], "another program now: the watch ended")
        watches.exit(4242)
        await life.settle()   // the same serial queue: runs after anything the stale exit queued
        XCTAssertEqual(probe.calls, 3, "the stale exit probed nothing")

        let watches2 = AgentPoolExitWatches()
        let svc2 = service(port: fakePort, probe: AgentPoolProbeScript([.ccpool(pid: 4343, impl: "python")]), client: false,
                           watches: watches2)
        try svc2.store.addAccount(label: "api", token: "tok-api", secrets: svc2.secrets)
        let life2 = AgentPoolLifecycle(service: svc2)
        life2.live = true
        _ = await life2.takeOver(pid: 4343)
        XCTAssertEqual(svc2.status, .heldByAgentPool(pid: 4343))
        XCTAssertEqual(watches2.watched, [4343], "the take-over's answer is watched")
        XCTAssertTrue(life2.quit(timeout: 5))
        XCTAssertEqual(watches2.cancelled, [4343], "the quit ends the watch")
    }

    /// QA q1774: a holder pid that is no live local process fires its watch at once. That is one more settle, not a
    /// loop: the fired pid is not watched again while the same pid holds the port (the 10 s re-probe covers it).
    func testAWatchThatFiresAtOnceSettlesOnceAndIsNotRewatched() async throws {
        let watches = AgentPoolExitWatches()
        watches.gone = true
        let log = AgentPoolCapturingLogger()
        let probe = AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python")])
        let svc = service(port: fakePort, probe: probe, client: false, watches: watches, logger: log)
        try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
        let life = AgentPoolLifecycle(service: svc)
        life.live = true
        await life.settle()
        await life.settle()   // the same serial queue: after the exit's settle
        await life.settle()
        XCTAssertEqual(svc.status, .heldByAgentPool(pid: 4242))
        XCTAssertEqual(log.lines.filter { $0.contains("exited; probing again") }.count, 1, "one extra settle, no loop")
        XCTAssertEqual(probe.calls, 4, "three settles and the exit's one")
        XCTAssertEqual(watches.watched, [4242], "the fired pid is not watched again")
        XCTAssertTrue(life.quit(timeout: 5))
    }

    /// QA q1774: as the take-over, only a ccpool of this user that listens on the port is watched.
    func testAHolderNotOwnedOrNotListeningIsNotWatched() async throws {
        for (owned, listens) in [(false, true), (true, false)] {
            let watches = AgentPoolExitWatches()
            let svc = service(port: fakePort, probe: AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python")]), client: false,
                              watches: watches, owned: owned, listens: listens)
            try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
            let life = AgentPoolLifecycle(service: svc)
            life.live = true
            await life.settle()
            XCTAssertEqual(svc.status, .heldByAgentPool(pid: 4242))
            XCTAssertEqual(watches.watched, [], "owned \(owned), listens \(listens): nothing is watched")
            XCTAssertTrue(life.quit(timeout: 5))
        }
    }

    /// The hand-over (OQ-251): a client-mode host's running pool stops when Prosper.app takes the owner lock, re-probes and
    /// routes to Prosper's proxy; promoted again (Prosper quit), it binds the free port. Prosper's pool ignores the role.
    @MainActor
    func testTheRoleChangeHandsThePortOver() async throws {
        let port = freePort()
        let probe = AgentPoolProbeScript([.free, .ccpool(pid: 77, impl: "prosper"), .free])
        let dir = tempDir("cm-rt")
        let rt = AgentPoolRuntime(directory: dir.appendingPathComponent("ccpool"), secrets: AgentPoolMemorySecrets(),
                                  config: config(port: port, probe: probe, client: true),
                                  vaultURL: dir.appendingPathComponent("old"), defaults: scratchDefaults("cm-rt"),
                                  probeBase: dead, logger: AgentPoolCapturingLogger(), baseURLProbe: nil)
        try rt.store.addAccount(label: "api", token: "tok-api", secrets: rt.secrets)
        XCTAssertTrue(rt.roleChanged(.owner) == nil, "nothing changed")
        await rt.setLive(true)?.value
        XCTAssertEqual(rt.service.status, .running(port: port))

        let yield = try XCTUnwrap(rt.roleChanged(.follower(ownerPID: 77)))
        await yield.value
        XCTAssertTrue(rt.service.yieldsPort)
        XCTAssertEqual(rt.service.status, .heldByAgentPool(pid: 77), "stopped, re-probed, Prosper's proxy holds the port")
        XCTAssertEqual(routed(rt.service), AgentPool.EnvDelta(set: [AgentPool.baseURLKey: AgentPool.baseURL(port: port)]))
        XCTAssertTrue(rt.roleChanged(.follower(ownerPID: 77)) == nil, "the same role again: nothing")

        let back = try XCTUnwrap(rt.roleChanged(.owner))
        await back.value
        XCTAssertFalse(rt.service.yieldsPort)
        XCTAssertEqual(rt.service.status, .running(port: port), "owner again: the free port binds")
        XCTAssertEqual(probe.calls, 3)
        rt.quit(timeout: 5)

        let prosper = AgentPoolRuntime(directory: dir.appendingPathComponent("p"), secrets: AgentPoolMemorySecrets(),
                                       config: config(port: fakePort, probe: AgentPoolProbeScript([.other]), client: false),
                                       vaultURL: dir.appendingPathComponent("old"), defaults: scratchDefaults("cm-rt-p"),
                                       probeBase: dead, logger: AgentPoolCapturingLogger(), baseURLProbe: nil)
        XCTAssertTrue(prosper.roleChanged(.follower(ownerPID: 77)) == nil)
        XCTAssertFalse(prosper.service.yieldsPort, "Prosper's pool is not part of the owner lock")
    }

    /// A client-mode host that is not live only records the role: no settle runs until the extension's live push.
    @MainActor
    func testARoleChangeBeforeTheLivePushSettlesNothing() {
        let probe = AgentPoolProbeScript([.free])
        let dir = tempDir("cm-off")
        let rt = AgentPoolRuntime(directory: dir.appendingPathComponent("ccpool"), secrets: AgentPoolMemorySecrets(),
                                  config: config(port: fakePort, probe: probe, client: true),
                                  vaultURL: dir.appendingPathComponent("old"), defaults: scratchDefaults("cm-off"),
                                  probeBase: dead, logger: AgentPoolCapturingLogger(), baseURLProbe: nil)
        XCTAssertTrue(rt.roleChanged(.follower(ownerPID: 77)) == nil)
        XCTAssertTrue(rt.service.yieldsPort)
        XCTAssertEqual(probe.calls, 0)
    }

    /// Prosper's config is unchanged but for the peer identity, which is today's PortKeeper.appIdentifier; it is not a
    /// client. The keeper link exists only for that identity (and a team); any other, or none, runs without a keeper.
    @MainActor
    func testProsperPassesTheKeepersIdentityAndOthersRunWithout() throws {
        var tools = EngineHost.current.tools
        tools.poolKeeper = URL(fileURLWithPath: "/Users/example/Prosper.app/Contents/MacOS/CCPoolKeeper")
        let root = URL(fileURLWithPath: "/Users/example/Library/Application Support/Prosper", isDirectory: true)
        let cfg = PoolConfig.prosper(host: EngineHost(storageRoot: root, tools: tools))
        XCTAssertEqual(cfg.keeperPeerIdentity, PortKeeper.appIdentifier)
        XCTAssertEqual(PoolConfig.keeperAppIdentifier, "eu.illegible.prosper")
        XCTAssertFalse(cfg.clientMode)

        let link = try XCTUnwrap(AgentPoolRuntime.keeperLink(cfg, team: "EXAMPLE123"))
        XCTAssertEqual(link.port, cfg.port)
        XCTAssertEqual(link.directory, cfg.directory.appendingPathComponent("keeper", isDirectory: true))
        XCTAssertTrue(AgentPoolRuntime.keeperLink(cfg, team: nil) == nil, "no team: no keeper")
        var other = cfg
        other.keeperPeerIdentity = nil
        XCTAssertTrue(AgentPoolRuntime.keeperLink(other, team: "EXAMPLE123") == nil, "nil: no keeper")
        other.keeperPeerIdentity = "com.example.host"
        XCTAssertTrue(AgentPoolRuntime.keeperLink(other, team: "EXAMPLE123") == nil, "an identity the keeper refuses: no keeper")
        let plain = PoolConfig(directory: root, port: fakePort, keychainService: "com.example.pool", keeperPath: "/Users/example/k",
                               launcherPath: nil)
        XCTAssertTrue(plain.keeperPeerIdentity == nil && !plain.clientMode, "a host's own config defaults to no keeper, no client")
    }

    // MARK: #2700 fix round: the slow re-probe (F1, F2) and the client's run gate (F3)

    /// F1 (OQ-251): Prosper's pool settled while a plugin's ccpool held the port. That host stops its proxy but lives on,
    /// so no exit fires: the slow re-probe (armed once, 10 s, 10 % slack) finds the port free and binds. A tick that sees
    /// the same holder logs nothing and redraws nothing; the bind disarms the re-probe.
    func testAHolderThatYieldsButLivesOnIsReprobedAndThePortBinds() async throws {
        let port = freePort()
        let watches = AgentPoolExitWatches(), timers = AgentPoolReprobeTimers(), log = AgentPoolCapturingLogger()
        let hook = AgentPoolHookCount()
        let probe = AgentPoolProbeScript([.ccpool(pid: 4242, impl: "prosper"), .ccpool(pid: 4242, impl: "prosper"),
                                          .ccpool(pid: 4242, impl: "prosper"), .free])
        let svc = service(port: port, probe: probe, client: false, watches: watches, timers: timers, logger: log)
        try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
        svc.onStatusChange = { hook.hit() }
        let life = AgentPoolLifecycle(service: svc)
        life.live = true
        await life.settle()
        await life.settle()
        XCTAssertEqual(svc.status, .heldByAgentPool(pid: 4242))
        XCTAssertEqual(timers.armed, 1, "one re-probe, however many settles see the holder")
        XCTAssertEqual(AgentPoolLifecycle.reprobeInterval, 10)
        XCTAssertEqual(timers.lastInterval, AgentPoolLifecycle.reprobeInterval)
        XCTAssertEqual(timers.lastTolerance, 1, "10 % slack")
        XCTAssertEqual(watches.watched, [4242], "the exit watch stays beside it")

        timers.fire()
        try await until { probe.calls == 3 }
        timers.fire()
        try await until { svc.status == .running(port: port) }
        try await until { !timers.isArmed }
        XCTAssertFalse(timers.isArmed, "the tick's own bookkeeping disarmed it")
        await life.settle()   // the same serial queue: runs after both ticks; a running pool probes nothing
        XCTAssertEqual(svc.status, .running(port: port), "the tick found the port free and bound it")
        XCTAssertEqual(probe.calls, 4)
        XCTAssertEqual(log.lines.filter { $0.contains("port held by another ccpool proxy") }.count, 2,
                       "the two settles log the hold; the tick that saw the same holder does not")
        XCTAssertEqual(hook.count, 1, "one redraw: the change to running")
        XCTAssertFalse(timers.isArmed, "running: disarmed")
        XCTAssertEqual(timers.cancelled, 1)
        XCTAssertEqual(watches.cancelled, [4242])
        XCTAssertTrue(life.quit(timeout: 5))
    }

    /// F2: a client-mode follower found the port free (Prosper's pool not bound yet) and sat stopped. A tick finds
    /// Prosper's proxy and routes new sessions to it; nothing binds here. Held, it keeps re-probing; the quit disarms.
    func testAStoppedFollowerFindsTheOwnersPoolOnATick() async throws {
        let port = freePort()
        let timers = AgentPoolReprobeTimers()
        let probe = AgentPoolProbeScript([.free, .ccpool(pid: 77, impl: "prosper")])
        let svc = service(port: port, probe: probe, client: true, timers: timers)
        try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
        svc.yieldsPort = true
        let life = AgentPoolLifecycle(service: svc)
        life.live = true
        await life.settle()
        XCTAssertEqual(svc.status, .stopped)
        XCTAssertEqual(routed(svc), AgentPool.EnvDelta())
        XCTAssertTrue(timers.isArmed, "a stopped follower re-probes")

        timers.fire()
        try await until { svc.status == .heldByAgentPool(pid: 77) }
        XCTAssertEqual(svc.status, .heldByAgentPool(pid: 77), "the tick found the owner's pool")
        XCTAssertEqual(routed(svc), AgentPool.EnvDelta(set: [AgentPool.baseURLKey: AgentPool.baseURL(port: port)]))
        await life.settle()
        XCTAssertTrue(timers.isArmed, "held: the re-probe stays")
        XCTAssertEqual(timers.armed, 1)
        XCTAssertTrue(life.quit(timeout: 5))
        XCTAssertFalse(timers.isArmed, "the quit disarms")
    }

    /// F3: a client-mode host with no account of its own probes all the same and routes to the ccpool that answers; a
    /// free port it leaves free (and keeps looking). Prosper's gate is unchanged: no account, no probe, no re-probe.
    func testAClientWithNoAccountProbesAndRoutesButNeverBinds() async throws {
        let port = freePort()
        let timers = AgentPoolReprobeTimers()
        let probe = AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python"), .free])
        let svc = service(port: port, probe: probe, client: true, timers: timers)
        let life = AgentPoolLifecycle(service: svc)
        life.live = true
        XCTAssertTrue(life.shouldProbe)
        XCTAssertFalse(life.shouldRun, "the bind gate still needs an account")
        await life.settle()
        XCTAssertEqual(probe.calls, 1)
        XCTAssertEqual(svc.status, .heldByAgentPool(pid: 4242))
        XCTAssertEqual(routed(svc), AgentPool.EnvDelta(set: [AgentPool.baseURLKey: AgentPool.baseURL(port: port)]))

        timers.fire()
        try await until { probe.calls == 2 }
        await life.settle()
        XCTAssertEqual(svc.status, .stopped, "a free port: nothing binds without an account")
        XCTAssertEqual(routed(svc), AgentPool.EnvDelta())
        XCTAssertTrue(timers.isArmed, "it keeps looking for a proxy to route to")
        XCTAssertTrue(life.quit(timeout: 5))

        let ptimers = AgentPoolReprobeTimers()
        let pprobe = AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python")])
        let prosper = service(port: fakePort, probe: pprobe, client: false, timers: ptimers)
        let plife = AgentPoolLifecycle(service: prosper)
        plife.live = true
        XCTAssertFalse(plife.shouldProbe)
        await plife.settle()
        XCTAssertEqual(pprobe.calls, 0, "Prosper with no account probes nothing")
        XCTAssertEqual(prosper.status, .stopped)
        XCTAssertEqual(ptimers.armed, 0)
    }

    /// The re-probe disarms on running and when not live; a client that loses its last account stops its proxy. A
    /// Prosper pool held by another program arms nothing, and a tick of a timer cancelled meanwhile probes nothing.
    func testTheReprobeDisarmsOnRunningAndNotLive() async throws {
        let port = freePort()
        let timers = AgentPoolReprobeTimers()
        let probe = AgentPoolProbeScript([.free])
        let svc = service(port: port, probe: probe, client: true, timers: timers)
        try svc.store.addAccount(label: "api", token: "tok-api", secrets: svc.secrets)
        svc.yieldsPort = true
        let life = AgentPoolLifecycle(service: svc)
        life.live = true
        await life.settle()
        XCTAssertEqual(svc.status, .stopped)
        XCTAssertTrue(timers.isArmed)
        svc.yieldsPort = false   // the owner again (its role change settles too; here the tick does it)
        timers.fire()
        try await until { svc.status == .running(port: port) }
        await life.settle()
        XCTAssertEqual(svc.status, .running(port: port))
        XCTAssertFalse(timers.isArmed, "running: disarmed")
        XCTAssertEqual(timers.cancelled, 1)

        _ = try svc.removeAccount(label: "api")
        await life.settle()
        XCTAssertEqual(svc.status, .stopped, "no account left: the client stops its proxy and binds nothing")
        XCTAssertTrue(timers.isArmed, "it re-probes for a proxy to route to")
        life.live = false
        await life.settle()
        XCTAssertFalse(timers.isArmed, "not live: disarmed")
        XCTAssertEqual(timers.cancelled, 2)

        let ptimers = AgentPoolReprobeTimers()
        let pprobe = AgentPoolProbeScript([.ccpool(pid: 4242, impl: "python"), .other])
        let prosper = service(port: fakePort, probe: pprobe, client: false, timers: ptimers)
        try prosper.store.addAccount(label: "api", token: "tok-api", secrets: prosper.secrets)
        let plife = AgentPoolLifecycle(service: prosper)
        plife.live = true
        await plife.settle()
        XCTAssertTrue(ptimers.isArmed)
        await plife.settle()
        XCTAssertEqual(prosper.status, .heldByOther)
        XCTAssertFalse(ptimers.isArmed, "Prosper held by another program: no re-probe")
        ptimers.fireStale()
        await plife.settle()   // after anything the stale tick queued
        XCTAssertEqual(pprobe.calls, 3, "the stale tick probed nothing")
        XCTAssertEqual(ptimers.armed, 1)
        XCTAssertTrue(plife.quit(timeout: 5))
    }
}
