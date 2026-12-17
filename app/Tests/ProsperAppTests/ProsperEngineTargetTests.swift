import Foundation
import XCTest
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel

/// #2691 (docs/prosper-as-library.md section 2.2 and section 3 step 5, phase 5d): ProsperEngine is the umbrella, an
/// internal target over the kernel and the components linked today. Engine(host:components:) starts only what it is
/// given. The rows build their host in a temp folder with a scratch defaults store; never Application Support, never the
/// app's defaults, never a real dch (the dch path is a file name in the temp folder that nothing runs). Every row puts
/// ProsperDCH's six seams back as it found them (setUp and tearDown).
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
        func restore() {
            AgentIslandPoller.liveDirs = liveDirs
            AgentIslandPoller.listSessions = listSessions
            AgentIslandPoller.parseFollowLine = parseFollowLine
            AgentIslandPoller.pruneFeeds = pruneFeeds
            DchCommand.transportCheck = transportCheck
            DchBackend.naming = naming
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

    /// A host's own seams: liveDirs answers the sentinel dir and pruneFeeds counts into `seen`; the four host-set seams
    /// answer values the library would never give.
    private func setHostSeams(_ seen: Seen) {
        AgentIslandPoller.liveDirs = { [Self.sentinelDir] }
        AgentIslandPoller.pruneFeeds = { _ in seen.prune() }
        AgentIslandPoller.listSessions = { _, _ in [] }
        AgentIslandPoller.parseFollowLine = { _, _, previous in previous }
        DchCommand.transportCheck = { true }
        DchBackend.naming = { argv, name in argv + ["--host-named", name] }
    }

    /// The four host-set seams still answer as setHostSeams set them.
    private func assertHostSetSeamsUntouched(_ why: String) {
        XCTAssertTrue(DchCommand.transportCheck(), why)
        XCTAssertEqual(DchBackend.naming(["claude"], "api"), ["claude", "--host-named", "api"], why)
        XCTAssertEqual(AgentIslandPoller.parseFollowLine(Data(), "/Users/example/d", [])?.count, 0, why)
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
        XCTAssertEqual(String(target.1), #""ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger", "ProsperTerminal", "ProsperAgentPool", "ProsperLauncher", "ProsperClipboard", "ProsperSnippets""#)
        let app = try XCTUnwrap(pkg.firstMatch(of: /\.executableTarget\(\s*name: "ProsperApp",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(app.1.contains(#""ProsperEngine","#), "ProsperApp depends on the umbrella")
        let tests = try XCTUnwrap(pkg.firstMatch(of: /\.testTarget\(\s*name: "ProsperAppTests",\s*dependencies: \[([^\]]*)\]/))
        XCTAssertTrue(tests.1.contains(#""ProsperEngine","#), "the rows import the umbrella")
        XCTAssertFalse(pkg.contains("products:") || pkg.contains(".library("), "no product yet")
        XCTAssertEqual(EngineTargetTests.swiftFiles(under: Self.umbrellaDir), ["Engine.swift"])
    }

    /// #2704: the umbrella's public declarations, exactly (docs 2.2's Engine, EngineComponent and EngineError).
    static let publicAPI = ["enum EngineComponent", "enum EngineError", "var description", "actor Engine", "var sessionFeed",
                            "init", "var role", "func start", "func stop"]

    /// The umbrella imports Foundation, the kernel and the components only, names no AppKit type, and declares `public`
    /// only the host API (#2704; nothing `open`).
    func testTheUmbrellaImportsNoUIAndDeclaresOnlyTheHostAPIPublic() throws {
        let allowed: Set<String> = ["Foundation", "ProsperEngineKernel", "ProsperDCH", "ProsperShortcuts", "ProsperLedger",
                                    "ProsperTerminal", "ProsperAgentPool", "ProsperLauncher", "ProsperClipboard", "ProsperSnippets"]
        let ui = /\b(NSApp|NSApplication|NSWorkspace|NSScreen|NSWindow|NSView|NSPasteboard|NSEvent|NSMenu|NSAlert|AgentIsland|ProsperDCHWiring)\b/
        let text = Self.code(try String(contentsOf: Self.umbrellaDir.appendingPathComponent("Engine.swift"), encoding: .utf8))
        var imports: [String] = [], seen = 0
        for m in text.matches(of: /(?m)^\s*(?:@\w+\s+)*import\s+(?:(?:class|struct|enum|func|var|protocol)\s+)?([\w.]+)/) {
            seen += 1
            if !allowed.contains(String(m.1)) { imports.append(String(m.1)) }
        }
        XCTAssertTrue(seen >= 2, "the imports were read")
        XCTAssertEqual(imports, [], "the umbrella builds without AppKit, SwiftUI or ProsperApp")
        XCTAssertEqual(text.matches(of: ui).map { String($0.1) }, [], "no UI or app type in the umbrella")
        XCTAssertTrue(text.matches(of: /\bpackage\s+(?:static\s+|private\(set\)\s+|nonisolated\s+)?(?:let|var|func|init|struct|enum|actor)\b/).count > 10,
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
        let engine = Engine(host: host, components: [.dch, .agentPool])
        let error = await startError(engine)
        XCTAssertEqual(error, .unavailable(.agentPool, reason: "not in this engine yet"))
        let started = await engine.started, dch = await engine.dch
        XCTAssertEqual(started, [])
        XCTAssertTrue(dch == nil)
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "no seam changed")
        XCTAssertEqual(EngineComponent.allCases.filter(\.isAvailable), [.dch, .terminal, .shortcuts, .ledger])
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
        await engine.stop()
        XCTAssertEqual(AgentIslandPoller.liveDirs(), [Self.sentinelDir], "stop puts liveDirs back")
        AgentIslandPoller.pruneFeeds(["/Users/example/kept"])
        XCTAssertEqual(seen.prunes, 1, "stop puts pruneFeeds back")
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
        AgentIslandPoller.pruneFeeds([])
        XCTAssertEqual(seen.prunes, 1)
        assertHostSetSeamsUntouched("host mode")
        await engine.stop()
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
    func testAStopWhileTheFeedStartsLeavesNoFeed() async throws {
        let (host, _) = fakeHost()
        let seen = Seen()
        setHostSeams(seen)
        let box = EngineBox()
        let stopped = DispatchSemaphore(value: 0)
        let engine = inert(host, [.dch], makePoller: {
            // On main, inside start(): stop() runs now on the engine (start() is suspended there) and needs no main.
            let engine = box.engine
            Task.detached { await engine?.stop(); stopped.signal() }
            _ = stopped.wait(timeout: .now() + 10)
            return AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }, listOnly: { false })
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
    }

    /// The engine the poller seam reaches back to.
    private final class EngineBox: @unchecked Sendable {
        var engine: Engine?
    }
}
