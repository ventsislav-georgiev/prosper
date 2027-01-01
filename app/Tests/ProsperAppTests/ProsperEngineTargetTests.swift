import Foundation
import XCTest
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
import ProsperLedger
@testable import ProsperAgentPool

/// #2691 (docs/prosper-as-library.md section 2.2 and section 3 step 5, phase 5d): ProsperEngine is the umbrella, an
/// internal target over the kernel and the components linked today. Engine(host:components:) starts only what it is
/// given. The rows build their host in a temp folder with a scratch defaults store; never Application Support, never the
/// app's defaults, never a real dch (the dch path is a file name in the temp folder that nothing runs, or, #2708, a fake
/// dch script there that prints a fixed list). Every row puts ProsperDCH's seven seams (#2708: dchPathOverride too)
/// back as it found them (setUp and tearDown).
final class ProsperEngineTargetTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let umbrellaDir = appDir.appendingPathComponent("Sources/ProsperEngine", isDirectory: true)

    /// Comments and string literals out, so a doc line naming AppKit is not an import.
    private static func code(_ text: String) -> String {
        text.replacing(#//\*[\s\S]*?\*//#, with: "").replacing(#///[^\n]*/#, with: "")
            .replacing(#/"(?:\\.|[^"\\\n])*"/#, with: "\"\"")
    }

    // MARK: The six DCH seams, saved and put back around every row

    private struct Seams {
        let liveDirs = AgentIslandPoller.liveDirs, listSessions = AgentIslandPoller.listSessions
        let parseFollowLine = AgentIslandPoller.parseFollowLine, pruneFeeds = AgentIslandPoller.pruneFeeds
        let transportCheck = DchCommand.transportCheck, naming = DchBackend.naming
        let dchPathOverride = DchCommand.dchPathOverride   // #2708: a `.library` engine sets it to the host's dch
        func restore() {
            AgentIslandPoller.liveDirs = liveDirs
            AgentIslandPoller.listSessions = listSessions
            AgentIslandPoller.parseFollowLine = parseFollowLine
            AgentIslandPoller.pruneFeeds = pruneFeeds
            DchCommand.transportCheck = transportCheck
            DchBackend.naming = naming
            DchCommand.dchPathOverride = dchPathOverride
        }
    }
    private var saved: Seams?

    override func setUp() {
        super.setUp()
        saved = Seams()
    }

    override func tearDown() {
        saved?.restore()
        saved = nil
        super.tearDown()
    }

    /// What a seam recorder saw, from any thread.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var _prunes = 0
        var prunes: Int { lock.withLock { _prunes } }
        func prune() { lock.withLock { _prunes += 1 } }
    }

    private static let sentinelDir = "/Users/example/host-dir"

    /// #2708: the dch path a host had set before the engine (a test seam in Prosper.app).
    private static let hostDchPath = "/Users/example/host-dch"

    /// A host's own seams: liveDirs answers the sentinel dir and pruneFeeds counts into `seen`; the list seams, the dch
    /// path and the two host-set seams answer values the library would never give.
    private func setHostSeams(_ seen: Seen) {
        AgentIslandPoller.liveDirs = { [Self.sentinelDir] }
        AgentIslandPoller.pruneFeeds = { _ in seen.prune() }
        AgentIslandPoller.listSessions = { _, _ in [AgentSession(key: AgentSessionKey(dir: Self.sentinelDir, name: "host"),
                                                                 alias: "", activity: 0, state: .idle, agents: 0)] }
        AgentIslandPoller.parseFollowLine = { _, _, previous in previous }
        DchCommand.transportCheck = { true }
        DchBackend.naming = { argv, name in argv + ["--host-named", name] }
        DchCommand.dchPathOverride = Self.hostDchPath
    }

    /// The two host-set seams still answer as setHostSeams set them (#2708: the list seams are the library's now).
    private func assertHostSetSeamsUntouched(_ why: String) {
        XCTAssertTrue(DchCommand.transportCheck(), why)
        XCTAssertEqual(DchBackend.naming(["claude"], "api"), ["claude", "--host-named", "api"], why)
    }

    /// #2708: the list seams and the dch path answer as setHostSeams set them.
    private func assertHostListSeams(_ why: String) {
        XCTAssertEqual(AgentIslandPoller.listSessions([], []).map(\.name), ["host"], why)
        XCTAssertEqual(AgentIslandPoller.parseFollowLine(Data(), "/Users/example/d", [])?.count, 0, why)
        XCTAssertEqual(DchCommand.dchPathOverride, Self.hostDchPath, why)
    }

    /// A fake host in this row's temp folder: storage there, a scratch defaults store, and `dch` named in it (or none).
    private func fakeHost(dch: Bool = true) -> (EngineHost, URL) {
        let dir = tempDir()
        let tools = ToolLocator.located(resources: dch ? dir : nil, bundle: dir, extensions: nil)
        return (EngineHost(storageRoot: dir, tools: tools, defaults: scratchDefaults("engine"), log: ProsperEngineLog()), dir)
    }

    /// #2704: an engine whose DCH feed polls no socket dir and lists nothing (no real dch dir is read; the poller starts
    /// no follow child under XCTest).
    private func inert(_ host: EngineHost, _ components: [EngineComponent], dchSeams: EngineDCHSeams = .library,
                       makePoller: (@Sendable () -> AgentIslandPoller)? = nil) -> Engine {
        Engine(host: host, components: components, dchSeams: dchSeams,
               makePoller: makePoller ?? { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }, listOnly: { false }) })
    }

    /// start()'s error, nil when it started.
    private func startError(_ engine: Engine) async -> EngineError? {
        do { try await engine.start(); return nil } catch let e as EngineError { return e } catch { XCTFail("\(error)"); return nil }
    }

    // MARK: The target

    /// Package.swift: the umbrella depends on exactly the kernel and the components (#2644: ProsperAgentPool too), ProsperApp and the tests
    /// depend on it, and the package still has no product.
    func testTheUmbrellaDependsOnTheKernelAndTheComponents() throws {
        let pkg = try String(contentsOf: Self.appDir.appendingPathComponent("Package.swift"), encoding: .utf8)
        let target = try XCTUnwrap(pkg.firstMatch(of: /\.target\(\s*name: "ProsperEngine",\s*dependencies: \[([^\]]*)\]\s*\)/))
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger", "ProsperTerminal", "ProsperAgentPool", "ProsperLauncher", "ProsperClipboard", "ProsperSnippets", "ProsperControl""#)   // #2736: ProsperControl
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperEngine","#), "ProsperApp depends on the umbrella")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperEngine","#), "the rows import the umbrella")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
        XCTAssertEqual(EngineTargetTests.swiftFiles(under: Self.umbrellaDir).sorted(),
                       ["AgentPoolControl+Replies.swift", "AgentPoolControl.swift", "DCHControl+XrayReads.swift", "DCHControl.swift", "DCHControlSessions.swift", "Engine.swift"])   // #2736: Control/; #2738: DCHControlSessions; #2756: DCHControl+XrayReads; #2739: AgentPoolControl
    }

    /// #2704: the umbrella's public declarations, exactly (docs 2.2's Engine, EngineComponent and EngineError).
    static let publicAPI = ["enum EngineComponent", "enum EngineError", "var description", "actor Engine", "var sessionFeed",
                            "var sessionActions", "var agentPool", "var promptReader", "var xrayReader", "var transcriptReader",   // #2709
                            "var ledger",   // #2742
                            "init", "var role", "func start", "func stop",
                            "func registerControlCommands"]   // #2740: a host serves Prosper's ctl commands

    /// The umbrella imports Foundation, the kernel and the components only, names no AppKit type, and declares `public`
    /// only the host API (#2704; nothing `open`).
    func testTheUmbrellaImportsNoUIAndDeclaresOnlyTheHostAPIPublic() throws {
        let allowed: Set<String> = ["Foundation", "ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger",
                                    "ProsperTerminal", "ProsperAgentPool", "ProsperLauncher", "ProsperClipboard", "ProsperSnippets",
                                    "ProsperControl"]   // #2736
        let ui = /\b(NSApp|NSApplication|NSWorkspace|NSScreen|NSWindow|NSView|NSPasteboard|NSEvent|NSMenu|NSAlert|AgentIsland|ProsperDCHWiring)\b/.wordBoundaryKind(.simple)
        let text = Self.code(try String(contentsOf: Self.umbrellaDir.appendingPathComponent("Engine.swift"), encoding: .utf8))
        // #2736: Control/DCHControl.swift is held to the same imports, no UI name and nothing public (#2740: the ports stay package, OQ-257).
        let control = Self.code(try String(contentsOf: Self.umbrellaDir.appendingPathComponent("Control/DCHControl.swift"), encoding: .utf8))
        XCTAssertEqual(EngineTargetTests.publicDeclarations(control), [], "DCHControl stays package (#2740: a host gets it through registerControlCommands)")
        XCTAssertEqual(control.matches(of: ui).map { String($0.1) }, [], "no UI or app type in DCHControl")
        let controlImports = ImportScan.modules(in: control)
        XCTAssertEqual(controlImports.count, 4, "DCHControl's imports were read")
        XCTAssertEqual(controlImports.filter { !allowed.contains($0) }, [], "DCHControl imports the kernel, DCH and ProsperControl only")
        // #2738: Control/DCHControlSessions.swift too.
        let sessions = Self.code(try String(contentsOf: Self.umbrellaDir.appendingPathComponent("Control/DCHControlSessions.swift"), encoding: .utf8))
        XCTAssertEqual(EngineTargetTests.publicDeclarations(sessions), [], "DCHControlSessions stays package (#2740: a host gets it through registerControlCommands)")
        XCTAssertEqual(sessions.matches(of: ui).map { String($0.1) }, [], "no UI or app type in DCHControlSessions")
        let sessionImports = ImportScan.modules(in: sessions)
        XCTAssertEqual(sessionImports.count, 4, "DCHControlSessions' imports were read")
        XCTAssertEqual(sessionImports.filter { !allowed.contains($0) }, [], "DCHControlSessions imports the kernel, DCH and ProsperControl only")
        // #2756: Control/DCHControl+XrayReads.swift too.
        let reads = Self.code(try String(contentsOf: Self.umbrellaDir.appendingPathComponent("Control/DCHControl+XrayReads.swift"), encoding: .utf8))
        XCTAssertEqual(EngineTargetTests.publicDeclarations(reads), [], "DCHControl+XrayReads stays package (#2740: a host gets it through registerControlCommands)")
        XCTAssertEqual(reads.matches(of: ui).map { String($0.1) }, [], "no UI or app type in DCHControl+XrayReads")
        let readImports = ImportScan.modules(in: reads)
        XCTAssertEqual(readImports.count, 4, "DCHControl+XrayReads' imports were read")
        XCTAssertEqual(readImports.filter { !allowed.contains($0) }, [], "DCHControl+XrayReads imports the kernel, DCH and ProsperControl only")
        // #2739: Control/AgentPoolControl.swift and AgentPoolControl+Replies.swift too (the kernel, the pool, ProsperControl).
        for file in ["AgentPoolControl.swift", "AgentPoolControl+Replies.swift"] {
            let pool = Self.code(try String(contentsOf: Self.umbrellaDir.appendingPathComponent("Control/\(file)"), encoding: .utf8))
            XCTAssertEqual(EngineTargetTests.publicDeclarations(pool), [], "\(file) stays package (#2740: a host gets it through registerControlCommands)")
            XCTAssertEqual(pool.matches(of: ui).map { String($0.1) }, [], "no UI or app type in \(file)")
            let poolImports = ImportScan.modules(in: pool)
            XCTAssertEqual(poolImports.count, 4, "\(file)'s imports were read")
            XCTAssertEqual(poolImports.filter { !allowed.contains($0) }, [], "\(file) imports the kernel, the pool and ProsperControl only")
        }
        var imports: [String] = [], seen = 0
        for name in ImportScan.modules(in: text) {
            seen += 1
            if !allowed.contains(name) { imports.append(name) }
        }
        XCTAssertTrue(seen >= 2, "the imports were read")
        XCTAssertEqual(imports, [], "the umbrella builds without AppKit, SwiftUI or ProsperApp")
        XCTAssertEqual(text.matches(of: ui).map { String($0.1) }, [], "no UI or app type in the umbrella")
        XCTAssertTrue(text.matches(of: /\bpackage\s+(?:static\s+|private\(set\)\s+|nonisolated\s+)?(?:let|var|func|init|struct|enum|actor)\b/.wordBoundaryKind(.simple)).count > 10,
                      "the guard read the declarations")
        XCTAssertEqual(EngineTargetTests.publicDeclarations(text), Self.publicAPI, "public: the host API only")
        XCTAssertEqual(EngineTargetTests.publicDeclarations(text).filter { $0.hasPrefix("open ") }, [], "nothing open")
    }

    /// The comment strip drops `//` line comments too, not only `///` doc lines (#2691: it was #////…/#).
    func testTheCommentStripDropsLineComments() {
        XCTAssertEqual(Self.code("let a = 1 // public var b\n/// public var c\nlet d = \"x\""), "let a = 1 \n\nlet d = \"\"")
    }

    // MARK: Start rules

    /// A listed component whose dependency is not listed fails start() with the pair named, before anything starts.
    func testAMissingDependencyFailsStartAndStartsNothing() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let pool = Engine(host: host, components: [.ledger, .agentPool])
        let poolError = await startError(pool)
        XCTAssertEqual(poolError, .missingDependency(.agentPool, needs: .dch))
        let snippets = Engine(host: host, components: [.dch, .snippets])
        let snippetsError = await startError(snippets)
        XCTAssertEqual(snippetsError, .missingDependency(.snippets, needs: .shortcuts))
        let poolStarted = await pool.started, snippetsStarted = await snippets.started, dch = await snippets.dch
        XCTAssertEqual(poolStarted, [])
        XCTAssertEqual(snippetsStarted, [])
        XCTAssertTrue(dch == nil, "DCH did not start")
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "no seam changed")
        XCTAssertEqual(EngineError.missingDependency(.agentPool, needs: .dch).description, "agentPool needs dch, which was not listed")
    }

    /// A component this engine does not hold yet fails start() as unavailable, its dependency met, and nothing starts.
    func testAComponentNotInTheEngineYetFailsStart() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        // #2714: `.agentPool` is in the engine now; `.launcher` is not yet.
        let engine = Engine(host: host, components: [.dch, .launcher])
        let error = await startError(engine)
        XCTAssertEqual(error, .unavailable(.launcher, reason: "not in this engine yet"))
        let started = await engine.started, dch = await engine.dch
        XCTAssertEqual(started, [])
        XCTAssertTrue(dch == nil)
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "no seam changed")
        XCTAssertEqual(EngineComponent.allCases.filter(\.isAvailable), [.dch, .terminal, .shortcuts, .agentPool, .ledger])
    }

    // MARK: #2714: the account pool

    /// A pool on a temp folder, memory secrets, a scratch defaults store and an ephemeral port (no keeper, no Keychain).
    @MainActor private static func memoryPool(_ dir: URL, defaults: UserDefaults) -> Pool {
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        return Pool(runtime: AgentPoolRuntime(directory: dir.appendingPathComponent("agentpool"), secrets: AgentPoolMemorySecrets(),
                                              config: cfg, vaultURL: dir.appendingPathComponent("vault-file"), defaults: defaults,
                                              probeBase: cfg.upstream, logger: AgentPoolCapturingLogger(), trash: { _ in },
                                              baseURLProbe: nil))
    }

    /// The host's config, never Prosper's: its own folder, port 0 and Keychain service (OQ-251).
    private func poolConfig(_ dir: URL) -> PoolConfig {
        PoolConfig(directory: dir.appendingPathComponent("agentpool"), port: 0, keychainService: "example.engine.pool",
                   keeperPath: dir.appendingPathComponent("keeper").path, launcherPath: nil)
    }

    /// start() builds the host's pool from its config, starts it, publishes it as `agentPool` and hands its routing to
    /// the session actions; stop() quits it and drops it.
    @MainActor
    func testTheEngineStartsTheHostsPoolAndStopQuitsIt() async throws {
        let (host, dir) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let pool = Self.memoryPool(dir, defaults: scratchDefaults("engine-pool"))
        let config = poolConfig(dir)
        let asked = Seen()
        let engine = Engine(host: host, components: [.dch, .agentPool], dchSeams: .library,
                            makePoller: { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }, listOnly: { false }) },
                            pool: config, makePool: { given, _ in
                                if given == config { asked.prune() }
                                return pool
                            })
        do { try await engine.start() } catch { XCTFail("start() threw \(error)") }
        XCTAssertEqual(asked.prunes, 1, "built once, from the host's config")
        let published = await engine.agentPool
        XCTAssertTrue(published === pool, "engine.agentPool is the pool start() built")
        XCTAssertTrue(pool.runtime.lifecycle.live, "start() started it")
        let actions = await engine.sessionActions
        XCTAssertEqual(actions?.contributors.count, 1, "the pool's routing is the new sessions' env contributor")
        await engine.stop()
        let dropped = await engine.agentPool
        XCTAssertTrue(dropped == nil, "nil after stop()")
        XCTAssertFalse(pool.runtime.lifecycle.live, "stop() quit it")
    }

    /// QA q1794 r1: the pools an engine's makePool seam built, in order, and how many of the earlier ones were live
    /// (started and not quit) when each was built. Main-actor, as makePool is.
    @MainActor private final class PoolBuilds {
        var pools: [Pool] = []
        var liveAtBuild: [Int] = []
        let defaults: UserDefaults
        var stoppedDuringBuild = false
        var live: Int { pools.filter { $0.runtime.lifecycle.live }.count }
        init(defaults: UserDefaults) { self.defaults = defaults }
    }

    /// A client-mode pool on `dir`'s folder with memory secrets and no account: it binds nothing (a client with no
    /// account leaves a free port free), and its one settle per start asks `probe` about the fake port 1 (never dialed:
    /// the probe seam answers), so a row can hold that start in flight. No keeper, no Keychain, never port 8790.
    @MainActor private static func probedPool(_ dir: URL, defaults: UserDefaults,
                                              probe: @escaping @Sendable () -> AgentPoolPortProbe.Result) -> Pool {
        var cfg = AgentPoolServiceConfig()
        cfg.port = 1
        cfg.clientMode = true
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        cfg.portProbe = { _, _ in probe() }
        return Pool(runtime: AgentPoolRuntime(directory: dir.appendingPathComponent("agentpool"), secrets: AgentPoolMemorySecrets(),
                                              config: cfg, vaultURL: dir.appendingPathComponent("vault-file"), defaults: defaults,
                                              probeBase: cfg.upstream, logger: AgentPoolCapturingLogger(), trash: { _ in },
                                              baseURLProbe: nil))
    }

    /// QA q1794 r1 (and n1): a stop() and then a start() while the first start() is still inside its pool's start never
    /// leave two pools live on one config. stop() takes the pool still starting and quits it, so the second start() builds
    /// its pool only after that quit; the first start() then neither publishes its pool nor quits it again.
    @MainActor
    func testAStopAndAStartDuringThePoolStartNeverLeaveTwoPoolsLive() async throws {
        let (host, dir) = fakeHost()
        setHostSeams(Seen())
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let builds = PoolBuilds(defaults: scratchDefaults("engine-pool-race"))
        let holding: @Sendable () -> AgentPoolPortProbe.Result = {
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
            return .free
        }
        let free: @Sendable () -> AgentPoolPortProbe.Result = { .free }
        let makePool: @MainActor @Sendable (PoolConfig, EngineHost) -> Pool = { _, _ in
            // Every build is on the same folder (one config); only the first one's start is held.
            let first = builds.pools.isEmpty
            builds.liveAtBuild.append(builds.live)
            let pool = Self.probedPool(dir, defaults: builds.defaults, probe: first ? holding : free)
            builds.pools.append(pool)
            return pool
        }
        let engine = Engine(host: host, components: [.dch, .agentPool], dchSeams: .library,
                            makePoller: { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }, listOnly: { false }) },
                            pool: poolConfig(dir), makePool: makePool)
        let firstStart = Task { () async throws -> Void in try await engine.start() }
        let held = await Self.waited(entered, seconds: 5)
        XCTAssertTrue(held, "the first start() is inside its pool's start")
        await engine.stop()
        XCTAssertEqual(builds.pools.count, 1)
        XCTAssertTrue(builds.pools.first.map { !$0.runtime.lifecycle.live } ?? false,
                      "stop() took the pool still starting and quit it")
        do { try await engine.start() } catch { XCTFail("the second start() threw \(error)") }
        release.signal()
        _ = await firstStart.result
        XCTAssertEqual(builds.pools.count, 2, "the second start() built its own pool")
        XCTAssertEqual(builds.liveAtBuild, [0, 0], "no earlier pool was live when the next one was built")
        let published = await engine.agentPool
        XCTAssertTrue(published != nil && published === builds.pools.last, "engine.agentPool is the second start()'s pool")
        XCTAssertTrue(builds.pools.first.map { !$0.runtime.lifecycle.live } ?? false, "the first pool stays quit")
        XCTAssertEqual(builds.live, 1, "one live pool")
        await engine.stop()
        XCTAssertEqual(builds.live, 0, "stop() quit the second pool")
    }

    /// QA q1794 r1: a stop() that runs while start() is still building its pool on main never sees that pool; start()
    /// then never starts it and publishes nothing.
    @MainActor
    func testAStopDuringThePoolBuildLeavesThatPoolUnstarted() async throws {
        let (host, dir) = fakeHost()
        setHostSeams(Seen())
        let builds = PoolBuilds(defaults: scratchDefaults("engine-pool-build"))
        let box = EngineBox()
        let stopped = DispatchSemaphore(value: 0)
        let engine = Engine(host: host, components: [.dch, .agentPool], dchSeams: .library,
                            makePoller: { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }, listOnly: { false }) },
                            pool: poolConfig(dir), makePool: { _, _ in
                                // The engine's actor is free while start() waits for this build on main: stop() runs now.
                                let engine = box.engine
                                Task.detached { await engine?.stop(); stopped.signal() }
                                builds.stoppedDuringBuild = stopped.wait(timeout: .now() + 5) == .success
                                let pool = Self.probedPool(dir, defaults: builds.defaults, probe: { .free })
                                builds.pools.append(pool)
                                return pool
                            })
        box.engine = engine
        do { try await engine.start() } catch { XCTFail("start() threw \(error)") }
        XCTAssertTrue(builds.stoppedDuringBuild, "stop() ran during the build")
        XCTAssertEqual(builds.pools.count, 1)
        XCTAssertEqual(builds.live, 0, "the pool a stop() passed by is never started")
        let published = await engine.agentPool, started = await engine.started
        XCTAssertTrue(published == nil, "nothing published")
        XCTAssertEqual(started, [])
        await engine.stop()
        box.engine = nil
    }

    /// `.agentPool` without the host's PoolConfig refuses to start, before anything starts; DCH alone has no pool and
    /// no contributor.
    func testTheAgentPoolNeedsTheHostsConfigAndDCHAloneHasNone() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch, .agentPool])
        let error = await startError(engine)
        XCTAssertEqual(error, .unavailable(.agentPool, reason: "the host gave no PoolConfig"))
        let started = await engine.started, pool = await engine.agentPool
        XCTAssertEqual(started, [])
        XCTAssertTrue(pool == nil)
        assertHostListSeams("no seam changed")
        let dchOnly = inert(host, [.dch])
        let dchError = await startError(dchOnly)
        XCTAssertTrue(dchError == nil)
        let none = await dchOnly.agentPool, actions = await dchOnly.sessionActions
        XCTAssertTrue(none == nil, "DCH alone: no pool")
        XCTAssertEqual(actions?.contributors.count, 0, "DCH alone: no contributor")
        await dchOnly.stop()
    }

    /// DCH needs the host's dch tool: without one start() fails and nothing starts.
    func testDCHWithoutADchToolIsUnavailable() async throws {
        let (host, _) = fakeHost(dch: false)
        let seen = Seen()
        setHostSeams(seen)
        let engine = Engine(host: host, components: [.ledger, .dch])
        let error = await startError(engine)
        XCTAssertEqual(error, .unavailable(.dch, reason: "the host names no dch tool"))
        let started = await engine.started
        XCTAssertEqual(started, [])
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "no seam changed")
    }

    /// Only what is listed starts: Ledger alone builds no DCH handle and leaves the DCH seams; DCH and Terminal start
    /// those two and DCH's handle is the host's dch.
    func testOnlyTheListedComponentsStart() async throws {
        let (host, dir) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let ledger = Engine(host: host, components: [.ledger])
        try await ledger.start()
        let ledgerStarted = await ledger.started, ledgerDCH = await ledger.dch, ledgerFeed = await ledger.sessionFeed
        XCTAssertEqual(ledgerStarted, [.ledger])
        XCTAssertTrue(ledgerDCH == nil, "DCH was not listed")
        XCTAssertTrue(ledgerFeed == nil, "#2704: no DCH, no session feed")
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "no DCH: no seam changed")
        await ledger.stop()

        let engine = inert(host, [.dch, .terminal])
        try await engine.start()
        let started = await engine.started, dch = await engine.dch
        XCTAssertEqual(started, [.dch, .terminal])
        XCTAssertEqual(dch?.path, dir.appendingPathComponent("dch").path)
        await engine.stop()
        let after = await engine.started, afterDCH = await engine.dch
        XCTAssertEqual(after, [])
        XCTAssertTrue(afterDCH == nil, "stop drops the handle")
    }

    /// #2742: `ledger` is nil without `.ledger` and before start(), the Ledger component's reader once `.ledger` started,
    /// and nil again after stop(), which ends the reader's change streams (each stops its live watch).
    func testTheLedgerIsThereOnlyWhileLedgerIsStarted() async throws {
        let (host, dir) = fakeHost()
        setHostSeams(Seen())
        let none = Engine(host: host, components: [.terminal])
        try await none.start()
        let without = await none.ledger
        XCTAssertTrue(without == nil, "not listed: no ledger")
        await none.stop()

        let engine = Engine(host: host, components: [.ledger])
        let before = await engine.ledger
        XCTAssertTrue(before == nil, "not started yet")
        try await engine.start()
        let started = await engine.ledger
        let ledger = try XCTUnwrap(started, "#2742: .ledger started, so the reader is there")
        XCTAssertTrue(ledger.questions(at: dir.appendingPathComponent("none.sqlite3").path) == nil, "no file: nil")
        let stream = ledger.changes(at: dir.appendingPathComponent("ledger.sqlite3").path)
        let ended = expectation(description: "stop() ended the change stream")
        let consumer = Task {
            for await _ in stream {}
            ended.fulfill()
        }
        defer { consumer.cancel() }
        await engine.stop()
        await fulfillment(of: [ended], timeout: 30)
        let after = await engine.ledger
        XCTAssertTrue(after == nil, "stop() drops the reader")
    }

    /// A listed component is kept once, in the host's order.
    func testListedComponentsAreKeptOnceInOrder() {
        let (host, _) = fakeHost()
        let engine = Engine(host: host, components: [.ledger, .dch, .ledger, .terminal, .dch])
        XCTAssertEqual(engine.components, [.ledger, .dch, .terminal])
    }

    // MARK: The DCH seams

    /// `.library` (the default): start() installs liveDirs (dch's default socket dir) and a prune that does nothing,
    /// leaves the four host-set seams, and stop() puts the two back; a second stop changes nothing.
    func testLibraryDefaultsAreInstalledAndStopPutsTheSeamsBack() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch])
        try await engine.start()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [DchCommand.defaultSocketDir])
        AgentIslandPoller.pruneFeeds(["/Users/example/kept"])
        XCTAssertEqual(seen.prunes, 0, "the library prune does nothing")
        assertHostSetSeamsUntouched("the engine never writes a host-set seam")
        // #2708: the library list and follow parse, and the host's dch as the binary every dch call runs.
        XCTAssertEqual(DchCommand.dchPathOverride, host.tools.dch?.path, "the host's dch")
        XCTAssertEqual(DchCommand.dchPath, host.tools.dch?.path)
        XCTAssertTrue(AgentIslandPoller.parseFollowLine(Data(), "/Users/example/d", []) == nil, "the library's: a bad line")
        let line = Data(#"[{"name":"api","alias":"","activity_epoch":1,"state":"working","agents":0}]"#.utf8)
        XCTAssertEqual(AgentIslandPoller.parseFollowLine(line, "/Users/example/d", [])?.map(\.name), ["api"])
        XCTAssertEqual(AgentIslandPoller.listSessions([], []).count, 0, "the library's: no dir, no rows and no dch run")
        await engine.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "stop puts liveDirs back")
        AgentIslandPoller.pruneFeeds(["/Users/example/kept"])
        XCTAssertEqual(seen.prunes, 1, "stop puts pruneFeeds back")
        assertHostListSeams("stop puts the list seams and the dch path back")
        AgentIslandPoller.liveDirs = { ["/Users/example/later"] }
        await engine.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), ["/Users/example/later"], "a second stop puts nothing back")
    }

    /// `.host`: the host set the seams (Prosper.app's ProsperDCHWiring) and the engine leaves every one.
    func testAHostThatSetsTheSeamsKeepsThem() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch], dchSeams: .host)
        try await engine.start()
        let dch = await engine.dch
        XCTAssertTrue(dch != nil)
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir])
        // #2707: counted from here: the feed's own first tick (scheduled at .now() on the poll queue) also calls the
        // host's pruneFeeds, and may land before this line (seen 2 of 2 runs here).
        let prunes = seen.prunes
        AgentIslandPoller.pruneFeeds([])
        XCTAssertTrue(seen.prunes > prunes, "pruneFeeds is still the host's")
        assertHostSetSeamsUntouched("host mode")
        assertHostListSeams("host mode: the list seams and the dch path are the host's")
        await engine.stop()
        assertHostListSeams("host mode: stop changes nothing")
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir])
    }

    /// A second start() while started does nothing: stop() still puts back what the first one found.
    func testASecondStartKeepsTheFirstSavedSeams() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch])
        try await engine.start()
        try await engine.start()
        await engine.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "the host's own dirs, not the library's")
        assertHostListSeams("the host's list seams and dch path, not the library's")
    }

    /// The role is the owner gate's, which the owner lock sets; nil before the lock has started.
    func testTheRoleIsTheOwnerGates() {
        let (host, _) = fakeHost()
        let gate = EngineOwnerGate(skipped: { _, _ in })
        let engine = Engine(host: host, components: [], dchSeams: .library, gate: gate)
        XCTAssertTrue(engine.role == nil)
        gate.set(.follower(ownerPID: 4242))
        XCTAssertEqual(engine.role, .follower(ownerPID: 4242))
        gate.set(.owner)
        XCTAssertEqual(engine.role, .owner)
    }

    // MARK: #2704 one engine per process (QA q1761 n2)

    /// A host's engine (the public init, always `.library`) cannot start while another `.library` engine runs: start()
    /// throws anotherEngineRunning and changes nothing. Stopped out of order, the seams are put back once, to the
    /// host's own values; after the first one stopped, the second starts.
    func testASecondLibraryEngineFailsWhileOneRunsAndTheSeamsComeBackOnce() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let first = inert(host, [.dch])
        try await first.start()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [DchCommand.defaultSocketDir])
        let second = Engine(host: host, components: [.ledger])
        let refused = await startError(second)
        XCTAssertEqual(refused, .anotherEngineRunning)
        let secondStarted = await second.started
        XCTAssertEqual(secondStarted, [], "a refused start starts nothing")
        XCTAssertEqual(EngineError.anotherEngineRunning.description, "another engine is running in this process; stop it first")
        await second.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [DchCommand.defaultSocketDir], "the refused engine puts nothing back")
        let stillHeld = await startError(Engine(host: host, components: [.ledger]))
        XCTAssertEqual(stillHeld, .anotherEngineRunning, "the refused engine's stop frees nothing: the first still runs")
        await first.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "the first stop puts the host's seams back")
        await second.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "stopped out of order, nothing more is put back")
        await first.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "exactly once")
        let again = await startError(second)
        XCTAssertTrue(again == nil, "the slot is free once the first stopped")
        await second.stop()
        let third = Engine(host: host, components: [.ledger])
        let thirdError = await startError(third)
        XCTAssertTrue(thirdError == nil, "stop() freed the slot")
        await third.stop()
    }

    /// Prosper.app's engine (`.host`) never takes the slot: it starts beside a `.library` one, and one starts beside it.
    func testAHostEngineNeverCountsAsTheLibraryEngine() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let app = inert(host, [.dch], dchSeams: .host)
        try await app.start()
        let library = Engine(host: host, components: [.ledger])
        let libraryError = await startError(library)
        XCTAssertTrue(libraryError == nil, "a .host engine holds no slot")
        let app2 = inert(host, [.ledger], dchSeams: .host)
        let app2Error = await startError(app2)
        XCTAssertTrue(app2Error == nil, "a .host engine needs no slot")
        await library.stop()
        await app2.stop()
        await app.stop()
    }

    /// An engine with nothing listed stays unstarted after start(), so a second start() claims again: its own slot.
    func testAnEngineStartsAgainOverItsOwnSlot() async throws {
        let (host, _) = fakeHost()
        let engine = Engine(host: host, components: [])
        let first = await startError(engine), second = await startError(engine)
        XCTAssertTrue(first == nil && second == nil, "its own slot is not another engine's")
        await engine.stop()
        let other = Engine(host: host, components: [])
        let otherError = await startError(other)
        XCTAssertTrue(otherError == nil)
        await other.stop()
    }

    /// An engine the host dropped without stop() frees the slot (its deinit). The probe is an object of another size, so
    /// it cannot reuse the dropped engine's address (an engine claims its own slot again).
    func testADroppedEngineFreesTheSlot() async throws {
        let (host, _) = fakeHost()
        let probe = NSObject()
        do {
            let dropped = Engine(host: host, components: [.ledger])
            try await dropped.start()
            XCTAssertFalse(EngineDCHDefaults.claim(ObjectIdentifier(probe)), "the running engine holds the slot")
        }
        let freed = EngineDCHDefaults.claim(ObjectIdentifier(probe))
        EngineDCHDefaults.release(ObjectIdentifier(probe))
        XCTAssertTrue(freed, "the dropped engine's slot was freed")
    }

    // MARK: #2704 the session feed

    /// DCH starts the session feed (running, empty until a list lands); stop() ends it and drops it.
    func testDCHStartsTheSessionFeedAndStopEndsIt() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.sessionFeed
        let feed = try XCTUnwrap(started)
        let running = await MainActor.run { feed.timer != nil }
        XCTAssertTrue(running, "the feed's poller runs")
        let current = await MainActor.run { feed.current }
        XCTAssertEqual(current, [])
        await engine.stop()
        let after = await engine.sessionFeed
        XCTAssertTrue(after == nil, "stop drops the feed")
        let stopped = await MainActor.run { feed.timer == nil }
        XCTAssertTrue(stopped, "stop stops the feed")
    }

    /// A stop() that runs while start() is still starting the feed on main leaves no feed running or published.
    /// #2725: the feed a stop() overtook is never started at all. SessionFeed.start hands the poller its stream at once
    /// (on the feed's poll queue, timer or not), so the poller this row built keeps a nil stream only when the feed never
    /// started. The prune count alone missed it: the overtaken feed is dropped when start() returns, and its timer goes
    /// with it before its first tick.
    /// The stream is read off its queue: unmutated nothing ever writes it; under a mutant the write is two intervals old
    /// (formally unsynchronized, a TSan run would flag it), and the dropped feed's queue is gone, so there is no cleaner read.
    func testAStopWhileTheFeedStartsLeavesNoFeed() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let box = EngineBox(), made = PollerBox()
        let stopped = DispatchSemaphore(value: 0)
        let engine = inert(host, [.dch], makePoller: {
            // On main, inside start(): stop() runs now on the engine (start() is suspended there) and needs no main.
            let engine = box.engine
            Task.detached { await engine?.stop(); stopped.signal() }
            _ = stopped.wait(timeout: .now() + 10)
            let poller = AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }, listOnly: { false })
            made.set(poller)
            return poller
        })
        box.engine = engine
        try await engine.start()
        let feed = await engine.sessionFeed, started = await engine.started
        XCTAssertTrue(feed == nil, "the feed a stop() overtook is never published")
        XCTAssertEqual(started, [])
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "the stop put the seams back")
        let other = Engine(host: host, components: [.ledger])
        let otherError = await startError(other)
        XCTAssertTrue(otherError == nil, "the stop freed the slot")
        await other.stop()
        // #2710: the overtaken feed never started, so no tick of it reaches the host's prune the stop put back.
        try await Task.sleep(nanoseconds: UInt64(Engine.pollEvery * 2 * 1_000_000_000))
        XCTAssertEqual(seen.prunes, 0, "no feed tick after the stop")
        // #2725: the stop ran before the start (the poller seam waited for it), so the poller was built and never handed
        // to a feed. A started feed sets its stream on the poll queue at once; two intervals later it would be set.
        XCTAssertEqual(made.count, 1, "start() built one poller")
        XCTAssertTrue(made.poller.map { $0.stream == nil } ?? false, "the overtaken feed never started its poller")
    }

    /// #2725: the poller a makePoller seam built, kept for the row to read after start() dropped its feed.
    private final class PollerBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _poller: AgentIslandPoller?
        private var _count = 0
        var poller: AgentIslandPoller? { lock.withLock { _poller } }
        var count: Int { lock.withLock { _count } }
        func set(_ poller: AgentIslandPoller) { lock.withLock { _poller = poller; _count += 1 } }
    }

    /// #2710 (QA q1786 n1): stop() stops the feed and drains its poll queue BEFORE it puts the host's seams back. A tick
    /// in flight when stop() is called (held in its dirs read, right before its prune) runs the library's prune, never
    /// the host's, and once stop() has returned no tick reaches a host seam over three tick intervals.
    func testStopLetsNoFeedTickReachTheRestoredSeams() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let (engine, inTick) = heldTickEngine(host)
        try await engine.start()
        let ticking = await Self.waited(inTick, seconds: 10)
        XCTAssertTrue(ticking, "the feed's first tick is in flight")
        await engine.stop()
        XCTAssertEqual(seen.prunes, 0, "the tick in flight was drained before the seams went back")
        try await Task.sleep(nanoseconds: UInt64(Engine.pollEvery * 3 * 1_000_000_000))
        XCTAssertEqual(seen.prunes, 0, "no tick reaches the host's prune after stop()")
        AgentIslandPoller.pruneFeeds([])
        XCTAssertEqual(seen.prunes, 1, "the host's prune is back")
    }

    /// #2710: a start() called while a stop() still drains its feed waits for that stop to put the seams back, so it
    /// saves the host's seams (not the library's) and its own stop() puts the host's back.
    func testAStartDuringAStopsDrainSavesTheHostsSeams() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let (engine, inTick) = heldTickEngine(host)
        try await engine.start()
        let ticking = await Self.waited(inTick, seconds: 10)
        XCTAssertTrue(ticking, "the feed's first tick is in flight")
        async let stopped: Void = engine.stop()
        try await Task.sleep(nanoseconds: 100_000_000)   // the stop is draining the 300 ms tick now
        try await engine.start()
        await stopped
        await engine.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "the host's dirs, not the library's")
        assertHostListSeams("the restart saved the host's seams")
    }

    /// #2710: a second stop() while the first still drains its feed waits for it, so the slot is freed only once the
    /// seams are back: another engine started right after it saves, and puts back, the host's seams.
    func testASecondStopWaitsForTheFirstsDrain() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let (engine, inTick) = heldTickEngine(host)
        try await engine.start()
        let ticking = await Self.waited(inTick, seconds: 10)
        XCTAssertTrue(ticking, "the feed's first tick is in flight")
        async let first: Void = engine.stop()
        try await Task.sleep(nanoseconds: 100_000_000)   // the first stop is draining the 300 ms tick now
        await engine.stop()
        let other = inert(host, [.dch])
        let otherError = await startError(other)
        XCTAssertTrue(otherError == nil, "the slot is free once the second stop returned")
        await first
        await other.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "the host's dirs, not the library's")
        assertHostListSeams("the other engine saved the host's seams")
    }

    /// An engine whose feed ticks hold 300 ms in their dirs read (right before the prune), signalling `inTick` as each
    /// one starts. Its poller lists nothing and reads no socket dir.
    private func heldTickEngine(_ host: EngineHost) -> (Engine, DispatchSemaphore) {
        let inTick = DispatchSemaphore(value: 0)
        let engine = inert(host, [.dch], makePoller: {
            AgentIslandPoller(dirs: { inTick.signal(); Thread.sleep(forTimeInterval: 0.3); return [] },
                              list: { _, _ in [] }, listOnly: { false })
        })
        return (engine, inTick)
    }

    /// True when `semaphore` is signalled within `seconds` (waited on a global queue, never on the test's executor).
    private static func waited(_ semaphore: DispatchSemaphore, seconds: Double) async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global().async { done.resume(returning: semaphore.wait(timeout: .now() + seconds) == .success) }
        }
    }

    /// The engine the poller seam reaches back to.
    private final class EngineBox: @unchecked Sendable {
        var engine: Engine?
    }

    // MARK: #2708 a host engine lists real sessions

    /// The fake dch's list: dch's `--ls-json` shape, a transcript path and session id included (the library drops them).
    private static let fakeList = """
    [{"name":"api","alias":"","harness":"Fix the login flow","activity_epoch":1700000000,"state":"working","agents":1,
      "version":"1.240.0","cwd":"/Users/example/api","agent":"claude","group":"backend","questions":2,
      "claude_session_id":"0123abcd-0123-4abc-8def-0123456789ab",
      "transcript_path":"/Users/example/.claude/projects/-Users-example-api/0123abcd-0123-4abc-8def-0123456789ab.jsonl",
      "cols":120,"rows":40,"clients":1},
     {"name":"api-qa","alias":"QA","activity_epoch":1700000200,"state":"blocked","agents":0,"version":"1.240.0"}]
    """

    /// A fake dch at the host's dch path (`dir/dch`): `--ls-json` with DCH_SOCKET_DIR set to `socketDir` prints
    /// fakeList, anything else prints nothing and exits 2. Never a real dch.
    private func writeFakeDch(in dir: URL, socketDir: String) throws {
        let list = dir.appendingPathComponent("list.json")
        try Data(Self.fakeList.utf8).write(to: list)
        let script = """
        #!/bin/sh
        if [ "$1" = "--ls-json" ] && [ "$DCH_SOCKET_DIR" = '\(socketDir)' ]; then exec /bin/cat '\(list.path)'; fi
        exit 2
        """
        let dch = dir.appendingPathComponent("dch")
        try Data(script.utf8).write(to: dch)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dch.path)
    }

    /// The first non-empty list `stream` yields within `seconds`, nil when none came. The reading task is cancelled by
    /// the deadline itself (an AsyncStream iteration ends on cancellation).
    private func firstNonEmpty(_ stream: AsyncStream<[SessionRow]>, within seconds: Double) async -> [SessionRow]? {
        let reader = Task { () -> [SessionRow]? in
            for await rows in stream where !rows.isEmpty { return rows }
            return nil
        }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            reader.cancel()
        }
        let got = await reader.value
        deadline.cancel()
        return got
    }

    /// A `.library` engine over a fake dch (host.tools.dch): its feed lists the fake's sessions through the library
    /// mapping, in `current` and on `rows`; no transcript path or session id reaches them; stop() puts the list seams
    /// and the dch path back.
    func testALibraryEngineListsTheHostsDchSessions() async throws {
        let (host, dir) = fakeHost()
        let socketDir = dir.appendingPathComponent("sockets", isDirectory: true).path
        try writeFakeDch(in: dir, socketDir: socketDir)
        let seen = Seen()
        setHostSeams(seen)
        // The library's own list (the default `list`, AgentIslandPoller.listSessions); only the dirs and the list-only
        // tick are pinned (no socket file to stat, no follow child).
        let engine = inert(host, [.dch], makePoller: { AgentIslandPoller(dirs: { [socketDir] }, listOnly: { true }) })
        try await engine.start()
        let started = await engine.sessionFeed
        let feed = try XCTUnwrap(started)
        let stream = await MainActor.run { feed.rows }
        let rows = await firstNonEmpty(stream, within: 20)
        XCTAssertEqual(rows?.map(\.name), ["api-qa", "api"], "the fake dch's sessions, sorted by state")
        XCTAssertEqual(rows?.map(\.dir), [socketDir, socketDir])
        XCTAssertEqual(rows?.last?.title, "Fix the login flow")
        XCTAssertEqual(rows?.last?.questions, 2)
        XCTAssertEqual(rows?.last?.group, "backend")
        XCTAssertTrue(rows?.last?.model == nil, "model and effort stay Prosper's")
        let current = await MainActor.run { feed.current }
        XCTAssertEqual(current, rows, "current holds the landed list")
        let sessions = await MainActor.run { feed.sessions }
        XCTAssertEqual(sessions.count, 2)
        XCTAssertTrue(sessions.allSatisfy { $0.transcriptPath == nil && $0.claudeSessionID == nil },
                      "no transcript path or session id behind a host's rows")
        XCTAssertTrue(sessions.allSatisfy { $0.pty == nil }, "no pty read in the library")
        await engine.stop()
        assertHostListSeams("stop puts the list seams and the dch path back")
    }

    /// #2708: ToolLocator.poolKeeper is optional; `.agentPool` refuses to start without one, before anything starts.
    func testTheAgentPoolRefusesAHostWithNoPoolKeeper() async throws {
        let (located, dir) = fakeHost()
        XCTAssertTrue(located.tools.poolKeeper != nil, "Prosper's layout names its keeper")
        let tools = ToolLocator(dch: located.tools.dch)
        XCTAssertTrue(tools.poolKeeper == nil, "a DCH-only host names none")
        let host = EngineHost(storageRoot: dir, tools: tools, defaults: scratchDefaults("engine-nokeeper"), log: ProsperEngineLog())
        let seen = Seen()
        setHostSeams(seen)
        let engine = Engine(host: host, components: [.dch, .agentPool])
        let error = await startError(engine)
        XCTAssertEqual(error, .unavailable(.agentPool, reason: "the host names no poolKeeper tool"))
        let started = await engine.started, dch = await engine.dch
        XCTAssertEqual(started, [])
        XCTAssertTrue(dch == nil)
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "no seam changed")
        assertHostListSeams("no seam changed")
        let dchOnly = inert(host, [.dch])
        let dchError = await startError(dchOnly)
        XCTAssertTrue(dchError == nil, "DCH alone needs no keeper")
        await dchOnly.stop()
    }

    // MARK: #2707: SessionActions and PromptReader over the host's dch

    /// #2707: a fake dch at the host's dch path (fakeHost names `dir/dch`): each call appends one line to `calls.log`
    /// ("ARGV|sock=DCH_SOCKET_DIR|pwd=DIR|claude=CLAUDECODE"), `--read` prints `screen.txt`, `--status` prints
    /// `status.txt`; every call exits 0. Never a real dch.
    private func writeActionDch(in dir: URL) throws -> (log: URL, screen: URL, status: URL) {
        let log = dir.appendingPathComponent("calls.log"), screen = dir.appendingPathComponent("screen.txt")
        let status = dir.appendingPathComponent("status.txt")
        try Data().write(to: log)
        try Data("blocked\n".utf8).write(to: status)
        let script = """
        #!/bin/sh
        echo "$*|sock=$DCH_SOCKET_DIR|pwd=$(pwd -P)|claude=$CLAUDECODE" >> '\(log.path)'
        if [ "$1" = "--read" ]; then exec /bin/cat '\(screen.path)'; fi
        if [ "$1" = "--status" ]; then exec /bin/cat '\(status.path)'; fi
        if [ "$2" = "api-fail" ]; then exit 1; fi
        exit 0
        """
        let dch = dir.appendingPathComponent("dch")
        try Data(script.utf8).write(to: dch)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dch.path)
        return (log, screen, status)
    }

    /// The fake's call lines so far.
    private func calls(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// A row the way the feed gives it: `name` in `dir`.
    private func row(_ name: String, dir: String) -> SessionRow {
        SessionRow(AgentSession(key: AgentSessionKey(dir: dir, name: name), alias: "", activity: 0, state: .blocked, agents: 1))
    }

    /// Claude Code's Bash permission dialog (the island's fixture); `command` is the line the dialog asks about.
    private static func bashScreen(_ command: String = "rm -rf .build && swift build -c release") -> String {
        """
        ⏺ I will clean the build tree and rebuild.

        ──────────────────────────────────────────────────────────────────────────────────────────
         Bash command

           \(command)
           Clean and rebuild the release products

         Do you want to proceed?
         ❯ 1. Yes
           2. Yes, and don't ask again for rm commands in /Users/example/proj
           3. No, and tell Claude what to do differently (esc)
        """
    }

    /// Claude Code's Edit dialog: option 2 switches the permission mode (shift+tab).
    private static let editScreen = """
    ──────────────────────────────────────────────────────────────────────────────────────────
     Edit file
     Do you want to make this edit to Parser.swift?
     ❯ 1. Yes
       2. Yes, allow all edits during this session (shift+tab)
       3. No, and tell Claude what to do differently (esc)
    """

    /// An AskUserQuestion form with the caret on `caret` (5 is its "Type something." row).
    private static func askScreen(caret: Int) -> String {
        let rows = ["Production", "Staging", "Local only", "Preview", "Type something."].enumerated().map { i, label in
            "\(i + 1 == caret ? "❯" : " ") \(i + 1). \(label)"
        }
        return """
        ──────────────────────────────────────────────────────────────────────────────────────────
         ←  ☐ Target  ✔ Submit  →

        Which deployment target?

        \(rows.joined(separator: "\n"))
        ──────────────────────────────────────────────────────────────────────────────────────────
          6. Chat about this

        Enter to select · ↑/↓ to navigate · Esc to cancel
        """
    }

    /// start(), stop() and attach() run the host's dch (host.tools.dch) with today's argv: `--spawn NAME --group G --
    /// HARNESS` (the host-set naming applied) in the feed's socket dir, cwd the given folder, no Claude Code identity in
    /// its env; `-k NAME` in the row's dir; attach gives `-E -a NAME` (and `--scrollback N`) without running anything. A
    /// name dch would read as a flag, an empty name or an empty harness runs nothing. After stop() there are no actions.
    func testSessionActionsRunTheHostsDchArgv() async throws {
        let (host, dir) = fakeHost()
        let fake = try writeActionDch(in: dir)
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.sessionActions
        let actions = try XCTUnwrap(started)
        let dch = dir.appendingPathComponent("dch").path
        XCTAssertEqual(actions.backend.path, dch, "the host's dch")
        let work = dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        XCTAssertTrue(actions.start(name: "api", cwd: work.path, harness: ["claude"], group: "backend"))
        let spawn = calls(fake.log).last ?? ""
        XCTAssertTrue(spawn.hasPrefix("--spawn api --group backend -- claude --host-named api|sock=\(DchCommand.defaultSocketDir)|"),
                      spawn)
        XCTAssertTrue(spawn.contains("/work|claude="), "cwd is the given folder: \(spawn)")
        XCTAssertTrue(spawn.hasSuffix("|claude="), "no Claude Code identity in the new session's env: \(spawn)")
        XCTAssertTrue(actions.start(name: "api-qa", cwd: work.path, harness: ["codex", "--full-auto"]))
        XCTAssertTrue((calls(fake.log).last ?? "").hasPrefix("--spawn api-qa -- codex --full-auto --host-named api-qa|"),
                      "no group: no --group")
        // The contributors run on the new session's env, after the strip, given the harness argv (spec 6.1).
        let routed = SessionActions(backend: actions.backend, dir: "/Users/example/sockets",
                                    contributors: [{ argv, env in env.merging(["CLAUDECODE": "routed-" + argv.joined()]) { $1 } }])
        XCTAssertTrue(routed.start(name: "api", cwd: work.path, harness: ["claude"]))
        let contributed = calls(fake.log).last ?? ""
        XCTAssertTrue(contributed.hasPrefix("--spawn api -- claude --host-named api|sock=/Users/example/sockets|"), contributed)
        XCTAssertTrue(contributed.hasSuffix("|claude=routed-claude"), "the contributor's env reached dch: \(contributed)")
        XCTAssertFalse(actions.start(name: "api-fail", cwd: work.path, harness: ["claude"]), "dch said it failed (exit 1)")
        let before = calls(fake.log).count
        XCTAssertFalse(actions.start(name: "-k", cwd: work.path, harness: ["claude"]), "a flag-like name")
        XCTAssertFalse(actions.start(name: "", cwd: work.path, harness: ["claude"]), "an empty name")
        for n in ["mini:api", "a:\u{301}b"] { XCTAssertFalse(actions.start(name: n, cwd: work.path, harness: ["claude"]), "#3304: \(n)") }
        XCTAssertFalse(actions.start(name: "api", cwd: work.path, harness: []), "an empty harness")
        // #2710 (QA q1785 n2): a group dch would not keep (DchGroupName.validName).
        XCTAssertFalse(actions.start(name: "api", cwd: work.path, harness: ["claude"], group: "Sessions"), "a dch tab's name")
        XCTAssertFalse(actions.start(name: "api", cwd: work.path, harness: ["claude"], group: "a=b"), "an =")
        XCTAssertFalse(actions.start(name: "api", cwd: work.path, harness: ["claude"], group: " "), "empty once trimmed")
        XCTAssertEqual(calls(fake.log).count, before, "a refused start runs nothing")

        let sockets = dir.appendingPathComponent("sockets").path
        let api = row("api", dir: sockets)
        XCTAssertEqual(actions.stop(session: api), true)
        XCTAssertTrue((calls(fake.log).last ?? "").hasPrefix("-k api|sock=\(sockets)|"), calls(fake.log).last ?? "")

        let attach = actions.attach(session: api)
        XCTAssertEqual(attach.path, dch)
        XCTAssertEqual(attach.args, ["-E", "-a", "api"])
        XCTAssertEqual(attach.env["DCH_SOCKET_DIR"], sockets)
        XCTAssertEqual(actions.attach(session: api, mode: .scrollback(lines: 200)).args, ["-E", "-a", "api", "--scrollback", "200"])
        XCTAssertEqual(actions.attach(session: api, mode: .scrollback(lines: 0)).args, ["-E", "-a", "api"], "0 rows: a plain attach")
        XCTAssertEqual(calls(fake.log).count, before + 1, "attach runs nothing")

        await engine.stop()
        let after = await engine.sessionActions, reader = await engine.promptReader
        XCTAssertTrue(after == nil && reader == nil, "stopped: no actions, no reader")
    }

    /// The new session's env: the Claude Code identity stripped first, then each contributor in order, given the argv.
    func testANewSessionsEnvIsStrippedThenContributed() {
        let env = ["PATH": "/p", "CLAUDECODE": "1", "CLAUDE_CODE_ENTRYPOINT": "cli", "CLAUDE_PID": "9", "CLAUDE_EFFORT": "high",
                   "CLAUDE_CONFIG_DIR": "/Users/example/.c"]
        XCTAssertEqual(SessionActions.stripIdentity(env), ["PATH": "/p", "CLAUDE_CONFIG_DIR": "/Users/example/.c"])
        let first: SessionEnvContributor = { argv, env in env.merging(["A": argv.joined(separator: " ")]) { $1 } }
        let second: SessionEnvContributor = { _, env in env.merging(["A": (env["A"] ?? "") + "+", "B": env["CLAUDECODE"] ?? "-"]) { $1 } }
        XCTAssertEqual(SessionActions.spawnEnv(env, argv: ["claude", "-c"], [first, second]),
                       ["PATH": "/p", "CLAUDE_CONFIG_DIR": "/Users/example/.c", "A": "claude -c+", "B": "-"])
    }

    /// pending() reads the screen through the host's dch and gives the question, the labels and an id; the same dialog
    /// gives the same id, another one another id. answer() types the option's digit only when the re-read is the same
    /// dialog and dch says blocked: a screen changed in between, a session no longer blocked, an option out of range
    /// and the card's refusals (a mode change, hidden characters, the caret on a typed-text row) send nothing.
    func testPromptReaderAnswersOnlyAnUnchangedPrompt() async throws {
        let (host, dir) = fakeHost()
        let fake = try writeActionDch(in: dir)
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.promptReader
        let reader = try XCTUnwrap(started)
        let sockets = dir.appendingPathComponent("sockets").path
        let api = row("api", dir: sockets)
        let sends = { self.calls(fake.log).filter { $0.hasPrefix("--send ") } }

        try Data(Self.bashScreen().utf8).write(to: fake.screen)
        let prompt = try XCTUnwrap(reader.pending(session: api))
        XCTAssertEqual(prompt.question, "Do you want to proceed?")
        XCTAssertEqual(prompt.options.count, 3)
        XCTAssertEqual(prompt.options.first, "Yes")
        XCTAssertTrue(prompt.options.last?.hasPrefix("No, and tell Claude") == true)
        XCTAssertEqual(prompt.session, api)
        XCTAssertTrue((calls(fake.log).last ?? "").hasPrefix("--read api|sock=\(sockets)|"), "read in the row's dir")
        XCTAssertEqual(reader.pending(session: api)?.id, prompt.id, "the same dialog: the same id")

        // Unchanged and blocked: the digit, through the host's dch.
        XCTAssertTrue(reader.answer(prompt, option: 1))
        XCTAssertTrue((sends().last ?? "").hasPrefix("--send api -- 1|sock=\(sockets)|"), sends().last ?? "")
        XCTAssertEqual(sends().count, 1)

        // The screen changed between the read and the answer: nothing is typed.
        try Data(Self.bashScreen("rm -rf / --no-preserve-root").utf8).write(to: fake.screen)
        XCTAssertFalse(reader.answer(prompt, option: 1), "another command: another dialog")
        XCTAssertTrue(reader.pending(session: api)?.id != prompt.id, "another dialog: another id")
        try Data("⏺ Done.\n".utf8).write(to: fake.screen)
        XCTAssertFalse(reader.answer(prompt, option: 1), "no prompt any more")
        XCTAssertTrue(reader.pending(session: api) == nil, "no prompt: nil")
        XCTAssertEqual(sends().count, 1, "a changed screen sends nothing")

        // The same screen, but dch no longer says blocked.
        try Data(Self.bashScreen().utf8).write(to: fake.screen)
        try Data("working\n".utf8).write(to: fake.status)
        XCTAssertFalse(reader.answer(prompt, option: 1), "not blocked")
        try Data("blocked\n".utf8).write(to: fake.status)
        XCTAssertFalse(reader.answer(prompt, option: 0), "option 0")
        XCTAssertFalse(reader.answer(prompt, option: 4), "no option 4")
        XCTAssertEqual(sends().count, 1)

        // A mode change is never answered; that dialog's "No" is.
        try Data(Self.editScreen.utf8).write(to: fake.screen)
        let edit = try XCTUnwrap(reader.pending(session: api))
        XCTAssertFalse(reader.answer(edit, option: 2), "a mode change")
        XCTAssertEqual(sends().count, 1)
        XCTAssertTrue(reader.answer(edit, option: 3), "No is always allowed")
        XCTAssertTrue((sends().last ?? "").hasPrefix("--send api -- 3|"))

        // Hidden characters: only a "No" option answers.
        try Data(Self.bashScreen("rm -rf .build\u{200B} && swift build").utf8).write(to: fake.screen)
        let hidden = try XCTUnwrap(reader.pending(session: api))
        XCTAssertFalse(reader.answer(hidden, option: 1), "a hidden character")
        XCTAssertEqual(sends().count, 2)

        // The re-read's caret on a question form's Other row: a digit would be typed as text there.
        try Data(Self.askScreen(caret: 5).utf8).write(to: fake.screen)
        let other = try XCTUnwrap(reader.pending(session: api))
        XCTAssertFalse(reader.answer(other, option: 1), "the caret on Type something.")
        try Data(Self.askScreen(caret: 1).utf8).write(to: fake.screen)
        let ask = try XCTUnwrap(reader.pending(session: api))
        XCTAssertTrue(reader.answer(ask, option: 2), "the caret on an option")
        XCTAssertTrue((sends().last ?? "").hasPrefix("--send api -- 2|"))
        XCTAssertEqual(sends().count, 3)
        await engine.stop()
    }

    /// The card's refusals that need no layout (PromptReader.allowed): "Chat about this" never; a "No" option always;
    /// any other only with no mode change, no hidden character and the dialog's head on screen.
    func testTheReaderRefusesWhatTheCardRefuses() {
        let yes = AgentPromptOption(digit: 1, label: "Yes", hint: nil)
        let mode = AgentPromptOption(digit: 2, label: "Yes, allow all edits during this session", hint: "shift+tab")
        let no = AgentPromptOption(digit: 3, label: "No, and tell Claude what to do differently", hint: "esc")
        let chat = AgentPromptOption(digit: 4, label: "Chat about this", hint: nil)
        let plain = AgentPrompt(question: "Do you want to proceed?", context: ["Bash command", "swift build"],
                                options: [yes, mode, no, chat])
        XCTAssertEqual([yes, mode, no, chat].map { PromptReader.allowed($0, in: plain) }, [true, false, true, false])
        let offTop = AgentPrompt(question: plain.question, context: plain.context, options: plain.options, topFound: false)
        XCTAssertEqual([yes, no].map { PromptReader.allowed($0, in: offTop) }, [false, true], "head off screen: only No")
        let hidden = AgentPrompt(question: plain.question, context: ["swift\u{202E} build"], options: plain.options)
        XCTAssertEqual([yes, no].map { PromptReader.allowed($0, in: hidden) }, [false, true], "hidden character: only No")
    }

    /// Codex's exec approval (tests/fake_codex_tui.py's dialog): option 1 has the letter "y", option 2 only "(esc)".
    private static let codexScreen = [">_ OpenAI Codex (v0.167.2)", "", "Would you like to run the following command?", "",
                                      "$ rm -rf build", "", "› 1. Yes, proceed (y)",
                                      "  2. No, and tell Codex what to do differently (esc)", "",
                                      "  Press enter to confirm or esc to cancel"].joined(separator: "\n")

    /// #2710 (QA q1785 r1, n1): a plan approval is refused whole, its "No…" rows included, as the card answers none
    /// (#823; "No, refine with Ultraplan" would start a cloud session); so are an option outside 1...9 and a preview
    /// form; none of them runs dch. A Codex prompt types its option's letter, never the digit; an option with no
    /// letter is refused.
    func testTheReaderRefusesAPlanAndTypesACodexLetter() async throws {
        let (host, dir) = fakeHost()
        let fake = try writeActionDch(in: dir)
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.promptReader
        let reader = try XCTUnwrap(started)
        let api = row("api", dir: dir.appendingPathComponent("sockets").path)
        let sends = { self.calls(fake.log).filter { $0.hasPrefix("--send ") } }

        let rows = ["Yes, and use auto mode", "Yes, manually approve edits", "No, refine with Ultraplan in a cloud session",
                    "Tell Claude what to change"]
        try Data(AgentWindowInteractionTests.planScreen(caret: 1, rows: rows).utf8).write(to: fake.screen)
        let plan = try XCTUnwrap(reader.pending(session: api))
        XCTAssertEqual(plan.options.count, rows.count)
        XCTAssertTrue(plan.options.contains("No, refine with Ultraplan in a cloud session"))
        let beforePlan = calls(fake.log).count
        for option in 1...rows.count { XCTAssertFalse(reader.answer(plan, option: option), "plan option \(option)") }
        XCTAssertEqual(calls(fake.log).count, beforePlan, "a plan prompt runs no dch, its No rows included")

        // Refused before the re-read: an option numbered 10 and a preview form (a digit there only moves the focus).
        try Data(Self.bashScreen().utf8).write(to: fake.screen)
        let bash = try XCTUnwrap(AgentPrompt.parse(Self.bashScreen()))
        let ten = AgentPrompt(question: bash.question, context: bash.context,
                              options: bash.options + [AgentPromptOption(digit: 10, label: "Yes, ten", hint: nil)])
        let preview = AgentPrompt(question: bash.question, context: bash.context, options: bash.options,
                                  preview: ["The preview's line"])
        let beforeRefused = calls(fake.log).count
        XCTAssertFalse(reader.answer(SessionPrompt(session: api, prompt: ten), option: 10), "option 10")
        XCTAssertFalse(reader.answer(SessionPrompt(session: api, prompt: preview), option: 1), "a preview form")
        XCTAssertEqual(calls(fake.log).count, beforeRefused, "refused before the re-read: no dch run")

        // Codex: the letter, not the digit; "(esc)" has none.
        try Data(Self.codexScreen.utf8).write(to: fake.screen)
        let codex = try XCTUnwrap(reader.pending(session: api))
        XCTAssertEqual(codex.options.count, 2)
        XCTAssertFalse(reader.answer(codex, option: 2), "a Codex option without a letter")
        XCTAssertEqual(sends().count, 0)
        XCTAssertTrue(reader.answer(codex, option: 1))
        XCTAssertTrue((sends().last ?? "").hasPrefix("--send api -- y|"), sends().last ?? "")
        XCTAssertEqual(sends().count, 1)
        await engine.stop()
    }

    /// #2713 (QA q1789 n1): a plan whose head scrolled off and whose approve rows were renamed is no plan to isPlan,
    /// yet any prompt carrying a plan-only row (AgentPlanPrompt.row == .no, e.g. Ultraplan) is refused whole with no
    /// dch run. A plan with its head and approve rows but no "No" row is still refused (isPlan). An ordinary
    /// permission prompt's "No" is no plan-only row and is still answered.
    func testTheReaderRefusesAPlanOnlyRowWithoutThePlansHead() async throws {
        let (host, dir) = fakeHost()
        let fake = try writeActionDch(in: dir)
        let seen = Seen()
        setHostSeams(seen)
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.promptReader
        let reader = try XCTUnwrap(started)
        let api = row("api", dir: dir.appendingPathComponent("sockets").path)
        let sends = { self.calls(fake.log).filter { $0.hasPrefix("--send ") } }

        let ultra = AgentPromptOption(digit: 3, label: "No, refine with Ultraplan in a cloud session", hint: nil)
        let headless = AgentPrompt(question: "Proceed?", context: ["Some plan step"],
                                   options: [AgentPromptOption(digit: 1, label: "Yes, go ahead", hint: nil),
                                             AgentPromptOption(digit: 2, label: "Yes, edit by hand", hint: nil), ultra])
        XCTAssertFalse(AgentPlanPrompt.isPlan(headless), "no head, renamed approve rows: isPlan misses it")
        XCTAssertEqual(AgentPlanPrompt.row(ultra), .no)
        let headed = AgentPrompt(question: "Proceed?", context: [AgentPlanPrompt.title],
                                 options: AgentPlanPrompt.approve.enumerated().map {
                                     AgentPromptOption(digit: $0.offset + 1, label: $0.element, hint: nil) })
        XCTAssertTrue(AgentPlanPrompt.isPlan(headed))
        XCTAssertFalse(headed.options.contains { AgentPlanPrompt.row($0) == .no }, "only isPlan refuses this one")
        // QA q1791 r1: a headed plan whose one row is neither a mode change nor plan-only: only isPlan refuses it, so
        // without that check it would reach the re-read (a dch --read).
        let plain = AgentPrompt(question: "Proceed?", context: [AgentPlanPrompt.title],
                                options: [AgentPromptOption(digit: 1, label: "Yes, go ahead", hint: nil)])
        XCTAssertTrue(AgentPlanPrompt.isPlan(plain))
        XCTAssertTrue(PromptReader.allowed(plain.options[0], in: plain), "the per-option rule lets it through")
        try Data(Self.bashScreen().utf8).write(to: fake.screen)
        let before = calls(fake.log).count
        for option in 1...3 {
            XCTAssertFalse(reader.answer(SessionPrompt(session: api, prompt: headless), option: option), "row \(option)")
            XCTAssertFalse(reader.answer(SessionPrompt(session: api, prompt: headed), option: option), "plan \(option)")
        }
        XCTAssertFalse(reader.answer(SessionPrompt(session: api, prompt: plain), option: 1), "headed plain plan")
        XCTAssertEqual(calls(fake.log).count, before, "refused before the re-read: no dch run")

        // An ordinary permission prompt's "No" is no plan-only row and is answered.
        let bash = try XCTUnwrap(reader.pending(session: api))
        XCTAssertTrue(bash.prompt.options.allSatisfy { AgentPlanPrompt.row($0) != .no })
        XCTAssertNotEqual(AgentPlanPrompt.row(AgentPromptOption(digit: 1, label: "No", hint: "esc")), .no)
        XCTAssertTrue(reader.answer(bash, option: 3), "No, and tell Claude what to do differently")
        XCTAssertTrue((sends().last ?? "").hasPrefix("--send api -- 3|"), sends().last ?? "")
        XCTAssertEqual(sends().count, 1)
        await engine.stop()
    }

    /// The prompt id ignores the auto-block countdown (as sameDialog does) and changes with an option's detail.
    func testThePromptIdFollowsTheDialogIdentity() throws {
        let p = try XCTUnwrap(AgentPrompt.parse(Self.bashScreen()))
        let api = row("api", dir: "/Users/example/sockets")
        let id = SessionPrompt(session: api, prompt: p).id
        XCTAssertEqual(id, SessionPrompt.id(p), "a pure function of the prompt")
        XCTAssertFalse(id.isEmpty)
        let tick = { (t: String) in AgentPrompt(question: p.question, context: p.context + ["⚠ Claude Code will automatically block this request in \(t), to avoid holding up an unattended session"], options: p.options) }
        XCTAssertEqual(SessionPrompt.id(tick("4:59")), SessionPrompt.id(tick("4:58")), "the countdown is masked")
        var detailed = p.options
        if let last = detailed.popLast() { detailed.append(AgentPromptOption(digit: last.digit, label: last.label, hint: last.hint, detail: ["more"])) }
        XCTAssertNotEqual(SessionPrompt.id(AgentPrompt(question: p.question, context: p.context, options: detailed)), id,
                          "an option's detail is part of the identity")
    }

    // MARK: #2709: the X-ray reader, the PR reader and answer

    /// dch's chapters object with five refs: a pull, a file (a path), a term, a ticket and a shape Prosper does not know.
    private static let refsJSON = """
    {"schema":1,"chapters":[],"session_id":"00000000-0000-0000-0000-000000000000","refs":[
    {"key":"pull:o/r#41","shape":"pull","text":"o/r#41","count":2,"last_offset":900,"title":"Fix login"},
    {"key":"file:/Users/example/api/main.swift","shape":"file","text":"main.swift","count":5,"last_offset":950},
    {"key":"term:MAX_ROWS","shape":"term","text":"MAX_ROWS","count":9,"last_offset":990},
    {"key":"ticket:PROJ-7","shape":"ticket","text":"PROJ-7","count":1,"last_offset":100},
    {"key":"x:thing","shape":"widget","text":"thing","count":1,"last_offset":50}]}
    """

    /// dch's scoped search object: this session's group (a cut snippet, a tool hit), then another session's.
    private static let searchJSON = """
    {"schema":1,"partial":true,"why":"time","sessions":[
    {"session":"api","session_id":"aaaa","hits":[{"who":"user","at":1795046400,"snippet":"\\u2026 the login test fails"},
    {"who":"tool","tool":"Bash","snippet":"swift test"}],"more":false},
    {"session":"api-qa","session_id":"bbbb","hits":[{"who":"assistant","snippet":"login fixed"}],"more":true}]}
    """

    /// dch's `--ls-json` rows: `api` with a PR record (a GitHub pull, another host's link, a row with no label), `api-qa`
    /// with a meta but no PR record, `api-empty` with an empty record, `api-none` with no meta.
    private static let listJSON = """
    [{"name":"api","state":"idle","meta":{"prs":{"open":[
    {"url":"https://github.com/o/r/pull/41","repo":"o/r","num":41,"title":"Fix login"},
    {"url":"https://example.com/o/other/7","repo":"o/other","num":7,"title":"Elsewhere"},
    {"url":"","repo":"","title":"No number"}]}}},
    {"name":"api-qa","state":"idle","meta":{"note":"x"}},
    {"name":"api-empty","state":"idle","meta":{"prs":{"open":[]}}},
    {"name":"api-none","state":"idle"}]
    """

    /// A fake dch for the readers: `--version` says `version` (never logged); every other call logs its argv, socket dir
    /// and stdin (newlines as "~", read only when an argument is "-"), then answers: `--ls-json` the list, `--search` the
    /// search object, `--answer` exit 5 for OQ-9 (no such question) and 0 otherwise, any other `--xray` the refs object;
    /// a session named api-fail prints the same answer and exits 1.
    private func writeReaderDch(in dir: URL, version: String = "1.300.0") throws -> URL {
        let log = dir.appendingPathComponent("calls.log")
        let refs = dir.appendingPathComponent("refs.json"), search = dir.appendingPathComponent("search.json")
        let list = dir.appendingPathComponent("list.json")
        try Data().write(to: log)
        try Data(Self.refsJSON.utf8).write(to: refs)
        try Data(Self.searchJSON.utf8).write(to: search)
        try Data(Self.listJSON.utf8).write(to: list)
        let script = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then echo "dch \(version)"; exit 0; fi
        in=""
        case " $* " in *" - "*) in=$(/bin/cat | /usr/bin/tr '\\n' '~') ;; esac
        echo "$*|sock=$DCH_SOCKET_DIR|stdin=$in" >> '\(log.path)'
        code=0
        if [ "$2" = "api-fail" ]; then code=1; fi
        if [ "$1" = "--ls-json" ]; then /bin/cat '\(list.path)'; exit 0; fi
        if [ "$3" = "--search" ]; then /bin/cat '\(search.path)'; exit $code; fi
        if [ "$3" = "--answer" ]; then if [ "$4" = "OQ-9" ]; then exit 5; fi; echo '{"answered":true}'; exit $code; fi
        if [ "$1" = "--xray" ]; then /bin/cat '\(refs.path)'; exit $code; fi
        exit 0
        """
        let dch = dir.appendingPathComponent("dch")
        try Data(script.utf8).write(to: dch)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dch.path)
        return log
    }

    /// refs() and search() run the host's dch in the row's socket dir (`--xray NAME --json`; `--xray NAME --search -
    /// [--scope project] --json` with the text on stdin) and give dch's refs (file refs left out, dch's order) and hits
    /// (cleaned, no session id). Refused with nothing run: a query dch refuses, a flag-like name, a dch below the form's
    /// version (1.78.0 refs, 1.84.0 search, 1.110.0 a project search) or of unknown version. A failed read is nil.
    func testXrayReaderReadsRefsAndSearchesThroughTheHostsDch() async throws {
        let (host, dir) = fakeHost()
        let log = try writeReaderDch(in: dir)
        setHostSeams(Seen())
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.xrayReader
        let reader = try XCTUnwrap(started)
        XCTAssertEqual(reader.backend.path, dir.appendingPathComponent("dch").path, "the host's dch")
        let sockets = dir.appendingPathComponent("sockets").path
        let api = row("api", dir: sockets)

        // Refs: dch's order (latest mention first, terms last), the file ref out, an unknown shape kept with no kind.
        let refs = try XCTUnwrap(reader.refs(session: api))
        XCTAssertEqual(refs.map(\.text), ["o/r#41", "PROJ-7", "thing", "MAX_ROWS"])
        XCTAssertEqual(refs.map(\.kind), ["pull", "ticket", "", "term"])
        XCTAssertEqual(refs.first?.title, "Fix login")
        XCTAssertEqual(refs.map(\.count), [2, 1, 1, 9])
        XCTAssertEqual(calls(log).last, "--xray api --json|sock=\(sockets)|stdin=", "one read in the row's dir, no stdin")

        // Search: the text on stdin, never in argv; the scope only when asked.
        let found = try XCTUnwrap(reader.search(session: api, text: "login test"))
        XCTAssertEqual(calls(log).last, "--xray api --search - --json|sock=\(sockets)|stdin=login test~")
        XCTAssertEqual(found.hits.count, 2)
        XCTAssertEqual(found.hits.first?.snippet, "the login test fails", "the leading cut mark is not text")
        XCTAssertEqual(found.hits.first?.who, "user")
        XCTAssertEqual(found.hits.first?.at, Date(timeIntervalSince1970: 1795046400))
        XCTAssertEqual(found.hits.last?.tool, "Bash")
        XCTAssertTrue(found.partial)
        let project = try XCTUnwrap(reader.search(session: api, text: "login test", scope: .project))
        XCTAssertEqual(calls(log).last, "--xray api --search - --scope project --json|sock=\(sockets)|stdin=login test~")
        XCTAssertEqual(project.others.map(\.session), ["api-qa"])
        XCTAssertEqual(project.others.first?.hits.first?.snippet, "login fixed")
        XCTAssertEqual(project.others.first?.more, true)

        // A failed read (exit 1, whatever it printed) is nil.
        XCTAssertTrue(reader.refs(session: row("api-fail", dir: sockets)) == nil, "refs: exit 1")
        XCTAssertTrue(reader.search(session: row("api-fail", dir: sockets), text: "login") == nil, "search: exit 1")

        // Refused before dch: nothing runs.
        let before = calls(log).count
        XCTAssertTrue(reader.search(session: api, text: "x") == nil, "a one-byte query")
        XCTAssertTrue(reader.search(session: api, text: "log\u{7}in") == nil, "a control character")
        XCTAssertTrue(reader.refs(session: row("-k", dir: sockets)) == nil, "a flag-like name")
        XCTAssertTrue(reader.search(session: row("-k", dir: sockets), text: "login") == nil, "a flag-like name")
        let unknown = XrayReader(backend: reader.backend, version: { nil })
        XCTAssertTrue(unknown.refs(session: api) == nil, "an unknown dch")
        XCTAssertTrue(unknown.search(session: api, text: "login") == nil, "an unknown dch")
        let old = XrayReader(backend: reader.backend, version: { [1, 77, 9] })
        XCTAssertTrue(old.refs(session: api) == nil, "below 1.78.0")
        let noStdin = XrayReader(backend: reader.backend, version: { [1, 83, 0] })
        XCTAssertTrue(noStdin.search(session: api, text: "login") == nil, "below 1.84.0 dch would search for \"-\"")
        XCTAssertEqual(calls(log).count, before, "a refused read runs nothing")
        let unscoped = XrayReader(backend: reader.backend, version: { [1, 109, 0] })
        XCTAssertTrue(unscoped.search(session: api, text: "login", scope: .project) == nil, "below 1.110.0: no project scope")
        XCTAssertEqual(calls(log).count, before, "a refused project search runs nothing")
        XCTAssertTrue(unscoped.search(session: api, text: "login") != nil, "a session search runs there")
        XCTAssertTrue(noStdin.refs(session: api) != nil, "refs run from 1.78.0")

        await engine.stop()
        let after = await engine.xrayReader, prs = await engine.transcriptReader
        XCTAssertTrue(after == nil && prs == nil, "stopped: no readers")
    }

    // MARK: #2712: the X-ray reader's questions

    /// `dch --xray NAME --questions --json` answers by session name: `api` an open pending question with options, an
    /// active one with a description, an answered and a dropped one; `api-empty` none; `api-none` dch's failure line
    /// (no rows, source none, a warn); `api-stale` and `api-refresh` that line on a kept (stale, refreshing) answer;
    /// `api-stale1` a "stale" that is not a boolean; `api-v2` another schema; `api-junk` no header.
    private static let questionsByName: [String: String] = [
        "api": """
        {"schema":1,"source":"command","answer":true,"partial":false}
        {"question":{"id":"OQ-1","title":"Ship it?","status":"pending","label":"OPEN","options":["yes","no"],"recommended":"yes","asker":"api-qa"}}
        {"question":{"id":"OQ-2","title":"Short","description":"The whole\\nquestion","status":"active","label":"OPEN"}}
        {"question":{"id":"OQ-3","title":"Answered one","status":"done","label":"ANSWERED"}}
        {"question":{"id":"OQ-4","title":"Dropped one","status":"dropped","label":"DROPPED"}}
        {"done":true,"count":4}
        """,
        "api-empty": "{\"schema\":1,\"source\":\"command\"}\n{\"done\":true,\"count\":0}",
        "api-none": "{\"schema\":1,\"source\":\"none\",\"warn\":\"questions_command: exit 1\"}\n{\"done\":true,\"count\":0}",
        "api-stale": "{\"schema\":1,\"source\":\"none\",\"warn\":\"questions_command: exit 1\",\"stale\":true,\"age\":30}\n{\"done\":true}",
        "api-refresh": "{\"schema\":1,\"source\":\"none\",\"warn\":\"questions_command: exit 1\",\"refreshing\":true}\n{\"done\":true}",
        "api-stale1": "{\"schema\":1,\"source\":\"none\",\"warn\":\"questions_command: exit 1\",\"stale\":1}\n{\"done\":true}",
        "api-v2": "{\"schema\":2,\"source\":\"command\"}\n{\"done\":true}",
        "api-junk": "not json\n",
    ]

    /// A fake dch for questions(): `--version` says `version`; every other call logs its argv and socket dir, then prints
    /// the session's questions file (`api-fail` prints api's and exits 1).
    private func writeQuestionsDch(in dir: URL, version: String = "1.300.0") throws -> URL {
        let log = dir.appendingPathComponent("calls.log")
        try Data().write(to: log)
        for (name, text) in Self.questionsByName {
            try Data(text.utf8).write(to: dir.appendingPathComponent("q-\(name).json"))
        }
        try Data((Self.questionsByName["api"] ?? "").utf8).write(to: dir.appendingPathComponent("q-api-fail.json"))
        let script = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then echo "dch \(version)"; exit 0; fi
        echo "$*|sock=$DCH_SOCKET_DIR" >> '\(log.path)'
        code=0
        if [ "$2" = "api-fail" ]; then code=1; fi
        if [ "$1" = "--xray" ] && [ "$3" = "--questions" ]; then /bin/cat '\(dir.path)/q-'"$2"'.json'; exit $code; fi
        exit 0
        """
        let dch = dir.appendingPathComponent("dch")
        try Data(script.utf8).write(to: dch)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dch.path)
        return log
    }

    /// questions() runs `--xray NAME --questions --json` in the row's socket dir and gives the open questions (active
    /// first, then pending), each with dch's qid, its description or else its title, its options and recommendation;
    /// [] when none is open. nil: exit non-zero, no header, another schema, dch's failure line on a fresh answer (a
    /// stale or refreshing one is an empty answer). Refused with nothing run: a flag-like name, a dch below 1.171.0 or
    /// of unknown version.
    func testXrayReaderListsTheSessionsOpenQuestions() async throws {
        let (host, dir) = fakeHost()
        let log = try writeQuestionsDch(in: dir)
        setHostSeams(Seen())
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.xrayReader
        let reader = try XCTUnwrap(started)
        let sockets = dir.appendingPathComponent("sockets").path
        let api = row("api", dir: sockets)

        let open = try XCTUnwrap(reader.questions(session: api))
        XCTAssertEqual(calls(log).last, "--xray api --questions --json|sock=\(sockets)", "one read in the row's dir")
        XCTAssertEqual(open.map(\.id), ["OQ-2", "OQ-1"], "open only: active, then pending; answered and dropped left out")
        XCTAssertEqual(open.first, XrayQuestion(id: "OQ-2", text: "The whole\nquestion", options: [], recommended: nil))
        XCTAssertEqual(open.last, XrayQuestion(id: "OQ-1", text: "Ship it?", options: ["yes", "no"], recommended: "yes"))

        XCTAssertEqual(reader.questions(session: row("api-empty", dir: sockets))?.count, 0, "none open: []")
        XCTAssertEqual(reader.questions(session: row("api-stale", dir: sockets))?.count, 0, "a stale kept answer")
        XCTAssertEqual(reader.questions(session: row("api-refresh", dir: sockets))?.count, 0, "a refreshing kept answer")
        XCTAssertTrue(reader.questions(session: row("api-none", dir: sockets)) == nil, "dch's failure line")
        XCTAssertTrue(reader.questions(session: row("api-stale1", dir: sockets)) == nil, "a stale that is not a boolean")
        XCTAssertTrue(reader.questions(session: row("api-v2", dir: sockets)) == nil, "another schema")
        XCTAssertTrue(reader.questions(session: row("api-junk", dir: sockets)) == nil, "no header")
        XCTAssertTrue(reader.questions(session: row("api-fail", dir: sockets)) == nil, "exit 1")

        let before = calls(log).count
        XCTAssertTrue(reader.questions(session: row("-k", dir: sockets)) == nil, "a flag-like name")
        XCTAssertTrue(XrayReader(backend: reader.backend, version: { nil }).questions(session: api) == nil, "an unknown dch")
        XCTAssertTrue(XrayReader(backend: reader.backend, version: { [1, 170, 9] }).questions(session: api) == nil, "below 1.171.0")
        XCTAssertEqual(calls(log).count, before, "a refused read runs nothing")
        XCTAssertTrue(XrayReader(backend: reader.backend, version: { [1, 171, 0] }).questions(session: api) != nil, "from 1.171.0")
        await engine.stop()
    }

    /// prs() lists the session's open PRs from dch's record on its `--ls-json` row (in the row's dir): the label and,
    /// only for a GitHub pull link, the URL; a record row with no label is left out. [] for an empty record; nil when
    /// dch keeps no record for it (no `prs`, no meta) or does not list it.
    func testTranscriptReaderListsTheSessionsPRsFromDch() async throws {
        let (host, dir) = fakeHost()
        let log = try writeReaderDch(in: dir)
        setHostSeams(Seen())
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.transcriptReader
        let reader = try XCTUnwrap(started)
        let sockets = dir.appendingPathComponent("sockets").path

        let prs = try XCTUnwrap(reader.prs(session: row("api", dir: sockets)))
        XCTAssertEqual(prs.map(\.label), ["r#41", "other#7"])
        XCTAssertEqual(prs.map { $0.url?.absoluteString }, ["https://github.com/o/r/pull/41", nil], "only a GitHub pull is a URL")
        XCTAssertEqual(calls(log).last, "--ls-json|sock=\(sockets)|stdin=", "dch's list in the row's dir")
        XCTAssertEqual(reader.prs(session: row("api-empty", dir: sockets))?.count, 0, "an empty record: none")
        XCTAssertTrue(reader.prs(session: row("api-qa", dir: sockets)) == nil, "a meta with no PR record: unknown")
        XCTAssertTrue(reader.prs(session: row("api-none", dir: sockets)) == nil, "no meta: unknown")
        XCTAssertTrue(reader.prs(session: row("ghost", dir: sockets)) == nil, "not listed: unknown")
        await engine.stop()
    }

    /// answer() runs `--xray NAME --answer QID - --json` (no --notify) in the row's dir with the trimmed text on stdin
    /// and says whether dch answered (exit 0; 5 is not). Refused with nothing run: a qid dch does not take, an empty or
    /// hidden-character or over-long text, a flag-like name, a dch below 1.189.0 or of unknown version.
    func testAnswerRunsTheAnswerArgvAndRefusesWhatXrayRefuses() async throws {
        let (host, dir) = fakeHost()
        let log = try writeReaderDch(in: dir)
        setHostSeams(Seen())
        let engine = inert(host, [.dch])
        try await engine.start()
        let started = await engine.sessionActions
        let actions = try XCTUnwrap(started)
        let sockets = dir.appendingPathComponent("sockets").path
        let api = row("api", dir: sockets)

        XCTAssertTrue(actions.answer(session: api, qid: "OQ-7", text: "  Ship it\nthen tag  \n"))
        XCTAssertEqual(calls(log).last, "--xray api --answer OQ-7 - --json|sock=\(sockets)|stdin=Ship it~then tag",
                       "the answer argv, no --notify, the trimmed text on stdin")
        XCTAssertFalse(actions.answer(session: api, qid: "OQ-9", text: "Ship it"), "dch exit 5: not answered")
        XCTAssertEqual(calls(log).last, "--xray api --answer OQ-9 - --json|sock=\(sockets)|stdin=Ship it")

        let before = calls(log).count
        XCTAssertFalse(actions.answer(session: api, qid: "-k", text: "Ship it"), "a flag-like qid")
        XCTAssertFalse(actions.answer(session: api, qid: "OQ 7", text: "Ship it"), "a space in the qid")
        XCTAssertFalse(actions.answer(session: api, qid: "", text: "Ship it"), "no qid")
        XCTAssertFalse(actions.answer(session: api, qid: "OQ-7", text: " \n\t "), "an empty answer")
        XCTAssertFalse(actions.answer(session: api, qid: "OQ-7", text: "Ship\u{0}it"), "a hidden character")
        XCTAssertFalse(actions.answer(session: api, qid: "OQ-7", text: String(repeating: "z", count: 4001)), "over 4000 bytes")
        XCTAssertFalse(actions.answer(session: row("-k", dir: sockets), qid: "OQ-7", text: "Ship it"), "a flag-like name")
        let old = SessionActions(backend: actions.backend, dir: actions.dir, version: { [1, 188, 9] })
        XCTAssertFalse(old.answer(session: api, qid: "OQ-7", text: "Ship it"), "below 1.189.0")
        let unknown = SessionActions(backend: actions.backend, dir: actions.dir, version: { nil })
        XCTAssertFalse(unknown.answer(session: api, qid: "OQ-7", text: "Ship it"), "an unknown dch")
        XCTAssertEqual(calls(log).count, before, "a refused answer runs nothing")
        let gate = SessionActions(backend: actions.backend, dir: actions.dir, version: { [1, 189, 0] })
        XCTAssertTrue(gate.answer(session: api, qid: "OQ-7", text: "Ship it"), "1.189.0 answers")
        await engine.stop()
    }
}
