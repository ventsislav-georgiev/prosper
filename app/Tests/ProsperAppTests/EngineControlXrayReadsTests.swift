import Foundation
import XCTest
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
@testable import ProsperApp

/// #2756 (X-ray phase 3): xray.chapters, xray.tasks, xray.memory and xray.recap through the engine's port, against the
/// app's port for the same dch bytes. Both runs are fakes (never a dch, no process): the engine's a DCHControl.Run, the
/// app's XrayPanels.run (ControlXrayReadsTests' seams). The engine takes the host's seams and a poller over closures.
@MainActor
final class EngineControlXrayReadsTests: XCTestCase {
    nonisolated static let dir = "/Users/example/.dch-test"
    static let all = ["xray.chapters", "xray.tasks", "xray.memory", "xray.recap"]
    static let api: [String: ControlJSON] = ["session": .string("api")]

    /// One fake for both ports: the same answer, each port's argv and dir recorded. `stuck`: the run ignores
    /// cancellation for that many seconds (a read blocked in one syscall), then answers.
    final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(args: [String], dir: String)] = []
        private var appSeen: [[String]] = []
        private var running = 0
        var answer: (status: Int32, out: Data) = (0, Data())
        var stuck = 0.0
        var calls: [[String]] { lock.withLock { seen.map(\.args) } }
        var dirs: [String] { lock.withLock { seen.map(\.dir) } }
        var appCalls: [[String]] { lock.withLock { appSeen } }
        var live: Int { lock.withLock { running } }

        private func hold() async {
            let s = lock.withLock { running += 1; return stuck }
            if s > 0 {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + s) { c.resume() }
                }
            }
            lock.withLock { running -= 1 }
        }

        var run: DCHControl.Run {
            { [self] _, args, dir, _ in
                lock.withLock { seen.append((args, dir)) }
                await hold()
                return lock.withLock { answer }
            }
        }

        var appRun: XrayPanels.Run {
            { [self] _, args, _ in
                lock.withLock { appSeen.append(args) }
                await hold()
                return lock.withLock { answer }
            }
        }
    }

    /// Records where each parse ran (true: on main).
    final class Where: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [Bool] = []
        var onMain: [Bool] { lock.withLock { seen } }
        func add(_ main: Bool) { lock.withLock { seen.append(main) } }
    }

    var fake = Fake()
    let base = AgentWindowD1Tests()
    private var saved: (run: XrayPanels.Run, store: @MainActor () -> AgentIslandStore?, model: @MainActor () -> AgentWindowModel?,
                        sleep: @Sendable (Double) async -> Void, now: @Sendable () -> Date)?
    private var engines: [Engine] = []

    override func setUp() async throws {
        saved = (XrayPanels.run, ControlSessions.islandStore, ControlSessions.model, ControlXray.sleep, ControlXrayReads.now)
        fake = Fake()
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 113, 0])
        XrayPanels.run = fake.appRun
        var api = base.session("api", .idle, dir: Self.dir)
        api.cwd = "/Users/example/api"
        let st = base.store([api])
        ControlSessions.islandStore = { st }
        ControlSessions.model = { nil }
        ControlXrayReads.now = { Date(timeIntervalSince1970: 1794400000) }
    }

    override func tearDown() async throws {
        for e in engines { await e.stop() }
        engines = []
        if let s = saved { (XrayPanels.run, ControlSessions.islandStore, ControlSessions.model, ControlXray.sleep, ControlXrayReads.now) = s }
        XrayPanels.probed = nil
    }

    // MARK: helpers

    private func host() -> EngineHost {
        let d = tempDir()
        return EngineHost(storageRoot: d, tools: ToolLocator.located(resources: d, bundle: d, extensions: nil),
                          defaults: scratchDefaults("engine-xray-reads"), log: ProsperEngineLog())
    }

    private func session(_ name: String, dir: String = EngineControlXrayReadsTests.dir) -> AgentSession {
        var s = AgentSession(key: AgentSessionKey(dir: dir, name: name), alias: "", activity: 0, state: .idle, agents: 0)
        s.cwd = "/Users/example/api"
        return s
    }

    /// A started engine listing `sessions`, and a registry over its port with the fake's run, `version` and a fixed clock.
    private func engine(_ sessions: [AgentSession]? = nil, version: [Int]? = [1, 113, 0],
                        where w: Where? = nil) async throws -> ControlRegistry {
        let list = sessions ?? [session("api")]
        let e = Engine(host: host(), components: [.dch], dchSeams: .host,
                       makePoller: { AgentIslandPoller(dirs: { [Self.dir] }, list: { _, _ in list }, listOnly: { true }) })
        try await e.start()
        engines.append(e)
        var r = ControlRegistry()
        let form: @Sendable (String, XrayTarget, Date, [Int]?) -> DCHControl.XrayForm? = { c, t, since, version in
            guard let f = DCHControl.xrayForm(c, t, since: since, dch: version) else { return nil }
            guard let w else { return f }
            let parse = f.parse
            return (f.argv, f.failed, { data in w.add(Thread.isMainThread); return parse(data) })
        }
        DCHControl.register(&r, port: EngineDCHControlPort(state: e.controlState, run: fake.run, version: { _ in version },
                                                           now: { Date(timeIntervalSince1970: 1794400000) }, form: form))
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if case .object(let o)? = await call(r, "sessions.list").result, case .array(let rows)? = o["sessions"],
               rows.count == list.count { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return r
    }

    private func appRegistry() -> ControlRegistry {
        var r = ControlRegistry()
        DCHControl.registerXrayReads(&r, port: AppDCHControlPort())
        return r
    }

    private func call(_ r: ControlRegistry, _ cmd: String, _ args: [String: ControlJSON] = api) async -> ControlReply {
        await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args)))
    }

    private func bytes(_ r: ControlReply) -> Data {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return (try? e.encode(r)) ?? Data()
    }

    /// The engine's and the app's reply to `cmd` over the same answer, compared as bytes.
    private func same(_ engine: ControlRegistry, _ cmd: String, _ args: [String: ControlJSON] = api,
                      line: UInt = #line) async -> ControlReply {
        let mine = await call(engine, cmd, args), app = await call(appRegistry(), cmd, args)
        XCTAssertEqual(String(decoding: bytes(mine), as: UTF8.self), String(decoding: bytes(app), as: UTF8.self), cmd, line: line)
        return mine
    }

    // MARK: parity

    /// Each read's reply is the app's, byte for byte, for the same dch bytes (capped rows, snippets, cleaned text); its
    /// argv is the app's and it runs in the session's socket dir.
    func testEachReadAnswersTheAppsBytes() async throws {
        let r = try await engine()
        let fixtures: [(String, Data)] = [
            ("xray.chapters", ControlXrayReadsTests.chapters(25)), ("xray.tasks", ControlXrayReadsTests.tasks(25)),
            ("xray.memory", ControlXrayReadsTests.memory(25, body: String(repeating: "x", count: 1000))),
            ("xray.recap", ControlXrayReadsTests.recap(chapters: 3, refs: 25)),
            ("xray.chapters", Data(#"{"schema":1,"chapters":[{"i":1,"title":"a\u0007b‮c","response":"x\u001Fy"}]}"#.utf8)),
        ]
        for (cmd, data) in fixtures {
            fake.answer = (0, data)
            let reply = await same(r, cmd)
            XCTAssertTrue(reply.ok, "\(cmd): \(reply)")
        }
        fake.answer = (0, ControlXrayReadsTests.recap(chapters: 1, refs: 1))
        _ = await same(r, "xray.recap", ["session": .string("api"), "since": .number(1794300000.9)])
        XCTAssertEqual(fake.calls, fake.appCalls)
        XCTAssertEqual(fake.calls.last, ["--xray", "api", "--since", "1794300000", "--json"])
        XCTAssertEqual(fake.calls.first, ["--xray", "api", "--json"])
        XCTAssertEqual(Set(fake.dirs), [Self.dir])
        XCTAssertEqual(fake.calls.count, 6)
    }

    /// Exits read as the app reads them: 1 cannot read, 4/7 host unreachable, 6 refused, over the cap too large, a local
    /// -1 cannot read; exit 0 with bytes that do not parse is each read's own "sent no ...".
    func testExitsAnswerTheAppsTexts() async throws {
        let r = try await engine()
        for status in [1, 4, 6, 7, DchCommand.overCap, -1] as [Int32] {
            fake.answer = (status, Data("{}".utf8))
            let reply = await same(r, "xray.tasks")
            XCTAssertFalse(reply.ok, "\(status)")
        }
        fake.answer = (0, Data("not json".utf8))
        let texts = [DCHControl.noChapters, DCHControl.noTasks, DCHControl.noMemory, DCHControl.noRecap]
        for (cmd, text) in zip(Self.all, texts) {
            let reply = await same(r, cmd)
            XCTAssertEqual(reply.error, text, cmd)
        }
    }

    /// Tasks with a schema other than 1, and a memory read with no row and no done line, answer `failed`.
    func testOtherSchemaTasksAndAnEmptyPartialMemoryAreFailed() async throws {
        let r = try await engine()
        fake.answer = (0, Data("{\"schema\":2}\n{\"done\":true}".utf8))
        let tasks = await same(r, "xray.tasks")
        XCTAssertEqual(tasks.error, DCHControl.noTasks)
        fake.answer = (0, Data("{\"schema\":1}".utf8))
        let memory = await same(r, "xray.memory")
        XCTAssertEqual(memory.error, DCHControl.noMemory)
    }

    // MARK: refusals

    /// Red without the X-ray gate (2756 G-noGate): a dch under 1.78.0 says the app's refusal and runs nothing.
    func testADchBelowTheXrayMinimumIsRefusedWithNoRun() async throws {
        let r = try await engine(version: [1, 70, 0])
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 70, 0])
        let reply = await same(r, "xray.tasks")
        XCTAssertEqual(reply.error, "needs dch 1.78.0")
        XCTAssertEqual(fake.calls.count, 0)
    }

    /// Red without recap's own check (2756 G-noRecapCheck): dch 1.112.0 and no version at all answer recapNeeds, no run.
    func testRecapBelow1113OrWithNoVersionIsRefusedWithNoRun() async throws {
        let old = try await engine(version: [1, 112, 0])
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 112, 0])
        let a = await same(old, "xray.recap")
        XCTAssertEqual(a.error, DCHControl.recapNeeds)
        let none = try await engine(version: nil)
        XrayPanels.probed = nil
        let b = await same(none, "xray.recap")
        XCTAssertEqual(b.error, DCHControl.recapNeeds)
        XCTAssertEqual(fake.calls.count, 0)
    }

    /// Red without the target check (2756 G-noFlagCheck): a session named "-x" is refused by name with no dch run.
    func testAFlagNamedSessionIsRefusedWithNoRun() async throws {
        let r = try await engine([session("-x")])
        let reply = await call(r, "xray.memory", ["session": .string("-x")])
        XCTAssertEqual(reply.error, "-x has no X-ray (dch reads its name as a flag)")
        XCTAssertEqual(fake.calls.count, 0)
    }

    /// Before start() each read answers "dch is not started" and runs nothing.
    func testEachReadAnswersNotStartedBeforeStart() async {
        var r = ControlRegistry()
        DCHControl.register(&r, port: EngineDCHControlPort(state: EngineControlState(), run: fake.run, version: { _ in [1, 113, 0] }))
        for cmd in Self.all {
            let reply = await call(r, cmd)
            XCTAssertEqual(reply, .failure("dch is not started"), cmd)
        }
        XCTAssertEqual(fake.calls.count, 0)
    }

    // MARK: the run

    /// Red if a remote read runs outside the default socket dir (2756 G-remoteDir): "host:name" in argv, the default dir,
    /// and its -1 is "host unreachable".
    func testARemoteReadRunsHostNameInTheDefaultDir() async throws {
        let r = try await engine([session("api", dir: "@box")])
        fake.answer = (-1, Data())
        let reply = await call(r, "xray.tasks")
        XCTAssertEqual(reply.error, "host unreachable")
        XCTAssertEqual(fake.calls.last, ["--xray", "box:api", "--tasks", "--json"])
        XCTAssertEqual(fake.dirs.last, DchCommand.defaultSocketDir)
        XCTAssertEqual(fake.calls.count, 1)
    }

    /// Red if the engine parses on main (2756 G-parseOnMain): each read's parse runs off main.
    func testEachParseRunsOffMain() async throws {
        let w = Where()
        let r = try await engine(where: w)
        fake.answer = (0, ControlXrayReadsTests.tasks(2))
        let reply = await call(r, "xray.tasks")
        XCTAssertTrue(reply.ok, "\(reply)")
        XCTAssertEqual(w.onMain, [false])
    }

    /// Red if the app's read settles (2756 G-settles: `settles: true`): a run stuck 2 s past a 50 ms deadline answers
    /// the timeout text at once; the engine's deadline does the same at its 1 s timeout.
    func testAStuckReadAnswersAtItsDeadline() async throws {
        fake.stuck = 2
        ControlXray.sleep = { _ in try? await Task.sleep(nanoseconds: 50_000_000) }
        var start = Date()
        let app = await call(appRegistry(), "xray.memory", ["session": .string("api"), "timeout": .number(5)])
        XCTAssertEqual(app.error, DCHControl.timedOut("xray.memory", 5))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        let r = try await engine()
        start = Date()
        let mine = await call(r, "xray.memory", ["session": .string("api"), "timeout": .number(1)])
        XCTAssertEqual(mine.error, DCHControl.timedOut("xray.memory", 1))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.8)
        let end = Date().addingTimeInterval(4)
        while fake.live > 0, Date() < end { try await Task.sleep(nanoseconds: 50_000_000) }   // nothing outlives the row
        XCTAssertEqual(fake.live, 0)
    }
}
