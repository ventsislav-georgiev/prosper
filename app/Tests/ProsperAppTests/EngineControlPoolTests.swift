import Foundation
import XCTest
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
@testable import ProsperAgentPool
@testable import ProsperApp

/// #2739 (the ctl plan's phase 5): the Agent Account Pool's commands are defined once in
/// ProsperEngine/Control/AgentPoolControl.swift. The engines here take the host's DCH seams (`.host`, a poller over
/// closures: no dch runs, no socket dir is read) and a pool built by `makePool` on the row's temp folder: memory secrets,
/// port 0, a loopback upstream nothing answers, never Prosper's folder, Keychain or the real home.
final class EngineControlPoolTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let names = ["ccpool.hold", "ccpool.pin", "ccpool.release", "ccpool.status", "ccpool.usage",
                                "pool.hold", "pool.pin", "pool.release", "pool.status", "pool.usage"]
    private static let mutating = ["pool.hold", "pool.release", "ccpool.hold", "ccpool.release"]

    // MARK: Fakes

    /// A change log that names "perf-1" as "Perf" and keeps each record with its sender and undo.
    @MainActor final class FakeLog: ControlChangeLog {
        var records: [(command: String, sender: String?, summary: String)] = []
        var undos: [@MainActor () -> Void] = []
        func sender(for session: String) -> String? { session == "perf-1" ? "Perf" : nil }
        func record(command: String, change: ControlChange, sender: String?) {
            records.append((command, sender, change.summary))
            if let u = change.undo { undos.append(u) }
        }
    }

    /// A port that counts its reads and refuses each.
    final class CountingPort: AgentPoolControlPort, @unchecked Sendable {
        private let lock = NSLock()
        private var _reads = 0
        var reads: Int { lock.withLock { _reads } }
        @MainActor func model() async throws -> AgentPoolPaneModel {
            lock.withLock { _reads += 1 }
            throw ControlError("the port was read")
        }
    }

    // MARK: Helpers

    private func host() -> (EngineHost, URL) {
        let d = tempDir()
        return (EngineHost(storageRoot: d, tools: ToolLocator.located(resources: d, bundle: d, extensions: nil),
                           defaults: scratchDefaults("engine-control-pool"), log: ProsperEngineLog()), d)
    }

    /// A pool on `dir`, memory secrets, a scratch defaults store and an ephemeral port (no keeper, no Keychain).
    @MainActor private func memoryPool(_ dir: URL) -> Pool {
        var cfg = AgentPoolServiceConfig()
        cfg.port = 0
        cfg.upstream = URL(string: "http://127.0.0.1:9")!
        return Pool(runtime: AgentPoolRuntime(directory: dir.appendingPathComponent("agentpool"), secrets: AgentPoolMemorySecrets(),
                                              config: cfg, vaultURL: dir.appendingPathComponent("vault-file"),
                                              defaults: scratchDefaults("engine-control-pool-pane"),
                                              probeBase: cfg.upstream, logger: AgentPoolCapturingLogger(), trash: { _ in },
                                              baseURLProbe: nil))
    }

    /// An engine listing DCH and the pool, whose makePool hands back `pool` (built on its temp folder).
    private func engine(_ pool: Pool, components: [EngineComponent] = [.dch, .agentPool]) -> (Engine, URL) {
        let (host, dir) = host()
        let config = PoolConfig(directory: dir.appendingPathComponent("agentpool"), port: 0, keychainService: "example.engine.pool",
                                keeperPath: dir.appendingPathComponent("keeper").path, launcherPath: nil)
        let e = Engine(host: host, components: components, dchSeams: .host,
                       makePoller: { AgentIslandPoller(dirs: { [] }, list: { _, _ in [] }, listOnly: { true }) },
                       pool: config, makePool: { _, _ in pool })
        return (e, dir)
    }

    /// A started engine over a pool on a temp folder with the accounts alpha and bravo, and its registry.
    @MainActor
    private func started() async throws -> (Engine, Pool, ControlRegistry) {
        let pool = memoryPool(tempDir())
        let (e, _) = engine(pool)
        try await e.start()
        addTeardownBlock { await e.stop() }   // the pool is quit even when a row fails midway (stop() runs once more)
        let published = await e.agentPool
        XCTAssertTrue(published === pool, "the engine started the row's pool")
        for l in ["alpha", "bravo"] { _ = try pool.runtime.store.addAccount(label: l, token: "tok-\(l)", secrets: pool.runtime.secrets) }
        var r = ControlRegistry()
        e.registerControlCommands(into: &r)
        return (e, pool, r)
    }

    private static func call(_ r: ControlRegistry, _ cmd: String, _ args: [String: ControlJSON] = [:], from: String? = nil) async -> ControlReply {
        await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args, from: from)))
    }

    private func labels(_ reply: ControlReply) -> [String] {
        guard case .object(let o)? = reply.result, case .array(let rows)? = o["accounts"] else { return [] }
        return rows.compactMap { if case .object(let r) = $0, case .string(let l)? = r["label"] { return l } else { return nil } }
    }

    // MARK: Registration

    /// #2740 (phase 6): a host's registry, built with the public API only (registerDescribe, the engine's
    /// registerControlCommands, one command of its own), answers describe with the engine's commands of both groups,
    /// its own and describe, in process (no socket); the host's own command runs. A host command registered before the
    /// engine's of the same name is the one kept.
    @MainActor
    func testAHostRegistryServesTheEnginesCommandsAndItsOwn() async {
        var r = ControlRegistry()
        ControlRegistry.registerDescribe(&r)
        engine(memoryPool(tempDir())).0.registerControlCommands(into: &r)
        r.register(ControlCommand(name: "sample.hello", summary: "Say hello from the host.", args: [:], mutates: false) { _, _ in .string("hello") })
        let registry = r
        let all = await Self.call(registry, "describe")
        guard case .object(let o)? = all.result, case .array(let rows)? = o["commands"] else { return XCTFail("\(all)") }
        let names = rows.compactMap { if case .object(let e) = $0, case .string(let n)? = e["name"] { return n } else { return nil } }
        XCTAssertEqual(names, (["describe", "sample.hello"] + DCHControl.names + DCHControlSessions.names + Self.names).sorted())
        let one = await Self.call(registry, "describe", ["command": .string("sample.hello")])
        XCTAssertEqual(one.ok, true, "\(one)")
        let hello = await Self.call(registry, "sample.hello")
        XCTAssertEqual(hello.result, .string("hello"))

        var own = ControlRegistry()
        own.register(ControlCommand(name: "pool.status", summary: "The host's own.", args: [:], mutates: false) { _, _ in .string("host") })
        engine(memoryPool(tempDir())).0.registerControlCommands(into: &own)
        let kept = own
        let status = await Self.call(kept, "pool.status")
        XCTAssertEqual(status.result, .string("host"), "the host's command registered first is kept")
        XCTAssertEqual(kept.commands.count, DCHControl.names.count + DCHControlSessions.names.count + Self.names.count)
    }

    /// The golden row for the names: an engine listing the pool registers exactly the ten pool names (every ccpool.*
    /// alias kept), each described as Prosper's standard() describes it (the alias summaries from poolSummary); one
    /// that does not list the pool registers none of them.
    @MainActor
    func testAnEngineListingThePoolRegistersThePoolCommandsAsProsperDescribesThem() throws {
        XCTAssertEqual(AgentPoolControlCommands.names.sorted(), Self.names)
        var r = ControlRegistry()
        engine(memoryPool(tempDir())).0.registerControlCommands(into: &r)
        XCTAssertEqual(r.commands.keys.filter { $0.hasPrefix("pool.") || $0.hasPrefix("ccpool.") }.sorted(), Self.names)
        let standard = ControlRegistry.standard()
        for n in Self.names { XCTAssertEqual(try r.describe(command: n), try standard.describe(command: n), n) }
        XCTAssertEqual(r.commands["ccpool.hold"]?.summary, "Alias of pool.hold; removed after the next release.")
        XCTAssertEqual(Self.names.filter { r.commands[$0]?.mutates == true }, ["ccpool.hold", "ccpool.release", "pool.hold", "pool.release"])
        var dchOnly = ControlRegistry()
        engine(memoryPool(tempDir()), components: [.dch]).0.registerControlCommands(into: &dchOnly)
        XCTAssertEqual(dchOnly.commands.keys.filter { Self.names.contains($0) }, [], "no pool, no pool commands")
    }

    /// No file under PA:Control registers a pool name (standard() takes them from AgentPoolControlCommands.register).
    func testNoAppControlFileRegistersAPoolName() throws {
        let folder = Self.appDir.appendingPathComponent("Sources/ProsperApp/Control", isDirectory: true)
        let files = EngineTargetTests.swiftFiles(under: folder)
        XCTAssertTrue(files.count > 10, "the folder was read")
        var found: [String] = []
        for f in files {
            let text = try String(contentsOf: folder.appendingPathComponent(f), encoding: .utf8)
            for n in ["status", "usage", "pin", "hold", "release"] where text.contains("\\(p).\(n)\"") || text.contains("name: \"pool.\(n)\"") {
                found.append("\(f): \(n)")
            }
        }
        XCTAssertEqual(found, [])
    }

    // MARK: The engine's port

    /// Before start() each pool command answers "agentPool is not started"; the sync run is never the path.
    @MainActor
    func testACommandBeforeStartAnswersNotStarted() async throws {
        var r = ControlRegistry()
        engine(memoryPool(tempDir())).0.registerControlCommands(into: &r)
        let status = await Self.call(r, "pool.status")
        XCTAssertEqual(status, .failure("agentPool is not started"))
        let hold = await Self.call(r, "pool.hold", ["label": .string("alpha"), "hours": .number(1)])
        XCTAssertEqual(hold, .failure("agentPool is not started"))
        XCTAssertThrowsError(try r.commands["pool.status"]?.run(r, [:]), "the sync run refuses: the read hops in runAsync")
    }

    /// pool.status (and its alias) over the started engine's pool, built by makePool on a temp folder: the accounts,
    /// alphabetically, with their states; after stop(), "agentPool is not started".
    @MainActor
    func testPoolStatusReadsTheStartedEnginesPool() async throws {
        let (e, _, r) = try await started()
        let status = await Self.call(r, "pool.status")
        XCTAssertTrue(status.ok, status.error ?? "")
        XCTAssertEqual(labels(status), ["alpha", "bravo"])
        let alias = await Self.call(r, "ccpool.status")
        XCTAssertEqual(alias.result, status.result, "the alias answers as pool.status")
        let pin = await Self.call(r, "pool.pin", ["session": .string("api")])
        XCTAssertEqual(pin.result, .object(["pinned": .bool(false)]))
        await e.stop()
        let after = await Self.call(r, "pool.status")
        XCTAssertEqual(after, .failure("agentPool is not started"))
    }

    /// pool.hold and pool.release over the engine's pool record once each through the change log, with the sender;
    /// their undos put the account back.
    @MainActor
    func testHoldAndReleaseRecordAndUndoThroughTheChangeLog() async throws {
        let (e, pool, base) = try await started()
        var r = base
        let log = FakeLog()
        r.changeLog = log
        let store = pool.runtime.store
        let held = await Self.call(r, "pool.hold", ["label": .string("alpha"), "hours": .number(2)], from: "perf-1")
        XCTAssertEqual(held, ControlReply(ok: true, result: .string("alpha"), error: nil))
        XCTAssertTrue(store.snapshot.accounts["alpha"]?.held != nil, "held in the pool's store")
        XCTAssertEqual(log.records.last?.command, "pool.hold")
        XCTAssertEqual(log.records.last?.sender, "Perf")
        XCTAssertEqual(log.undos.count, 1, "hold offers its undo")
        log.undos.last?()
        XCTAssertTrue(store.snapshot.accounts["alpha"]?.held == nil, "undo of hold releases")

        _ = await Self.call(r, "ccpool.hold", ["label": .string("bravo"), "hours": .number(1)])
        let freed = await Self.call(r, "pool.release", ["label": .string("bravo")], from: "nobody")
        XCTAssertEqual(freed, ControlReply(ok: true, result: .string("bravo"), error: nil))
        XCTAssertTrue(store.snapshot.accounts["bravo"]?.held == nil)
        XCTAssertEqual(log.records.map(\.command), ["pool.hold", "ccpool.hold", "pool.release"])
        XCTAssertTrue(log.records.last?.sender == nil, "an unknown caller has no sender")
        XCTAssertEqual(log.undos.count, 3)
        log.undos.last?()
        XCTAssertTrue(store.snapshot.accounts["bravo"]?.held != nil, "undo of release puts the hold back")
        await e.stop()
    }

    /// The off switch refuses each pool change before its port is read; nothing is recorded; the reads still answer.
    @MainActor
    func testTheOffSwitchRefusesEachPoolChange() async {
        Preferences.agentControlEnabled = false
        defer { Preferences.defaults.removeObject(forKey: Preferences.agentControlKey) }
        let port = CountingPort(), log = FakeLog()
        var r = ControlRegistry()
        AgentPoolControlCommands.register(&r, port: port)
        r.changeLog = log
        for n in Self.mutating {
            let reply = await Self.call(r, n, ["label": .string("alpha"), "hours": .number(1)].filter { n.hasSuffix("hold") || $0.key == "label" })
            XCTAssertEqual(reply, .failure(r.offMessage), n)
        }
        XCTAssertEqual(port.reads, 0, "no port read")
        XCTAssertEqual(log.records.count, 0)
        let status = await Self.call(r, "pool.status")
        XCTAssertEqual(status, .failure("the port was read"), "a read is not a change")
        XCTAssertEqual(port.reads, 1)
    }
}
