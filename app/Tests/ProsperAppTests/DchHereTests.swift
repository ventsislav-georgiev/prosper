import Foundation
import ProsperControl
import ProsperEngineKernel
import ProsperTerminal
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngine

/// #3298: a dch call about a session or record of this Mac whose name has ":" carries DCH_NO_REMOTE=1, so dch never takes
/// "mini:api" for session api on the Mac mini; no other call does, and none whose env a new session may inherit.
/// Fakes at the runner seams only: no dch, no process, no network.
@MainActor
final class DchHereTests: XCTestCase {
    nonisolated static let dir = "/Users/example/.dch-test", name = "mini:api"

    /// One recorded run.
    struct Call: Sendable { let args: [String], env: [String: String] }

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [Call] = []
        func add(_ args: [String], _ env: [String: String]) { lock.withLock { all.append(Call(args: args, env: env)) } }
        var calls: [Call] { lock.withLock { all } }
    }

    private var probed: DchCommand.Binary?

    override func setUp() async throws { probed = XrayPanels.probed }

    override func tearDown() async throws {
        XrayPanels.probed = probed
        DchCommand.callStandIn = nil
        SessionBackends.pathOverride = nil
        SessionBackends.resetCache()
    }

    nonisolated static func marked(_ env: [String: String]) -> Bool { env["DCH_NO_REMOTE"] == "1" }

    private func key(_ name: String, dir: String = DchHereTests.dir) -> AgentSessionKey { AgentSessionKey(dir: dir, name: name) }

    private func row(_ name: String) -> SessionRow { SessionRow(session(name)) }

    private func session(_ name: String, dir: String = DchHereTests.dir) -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: dir, name: name), alias: "", activity: 0, state: .idle, agents: 0)
    }

    /// Stands in for every backend's, Remote Terminal's and XrayReader's run.
    private func standIn(_ log: Log) {
        DchCommand.callStandIn = { _, args, env in log.add(args, env); return (Data(), "", 0) }
    }

    /// The runner's launches for `jobs`, in order.
    private func launched(_ jobs: [(key: AgentSessionKey, args: [String])]) -> [Call] {
        let log = Log()
        let runner = DchActionRunner(launch: { _, args, env, _, _, _ in log.add(args, env); return (0, Data()) }, signal: { _ in })
        for j in jobs {
            let done = DispatchSemaphore(value: 0)
            XCTAssertTrue(runner.start(j.key, path: "/fake/dch", args: j.args, env: { ["A": "b"] }, done: { _ in done.signal() }))
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        }
        return log.calls
    }

    // MARK: the rule

    func testOnlyANameWithAColonIsMarked() {
        for n in [Self.name, ":", "api:", ":api", "a:b:c", "a:\u{301}b"] {
            XCTAssertEqual(DchHere.env(["A": "b"], names: [n]), ["A": "b", "DCH_NO_REMOTE": "1"], n)
        }
        for names in [[], ["api"], ["api", "api-qa"], ["a\u{FF1A}b"]] {
            XCTAssertEqual(DchHere.env(["A": "b"], names: names), ["A": "b"], "\(names)")
        }
        XCTAssertEqual(DchHere.env([:], names: ["api", Self.name]), ["DCH_NO_REMOTE": "1"], "any of a list")
        XCTAssertEqual(DchHere.env(["DCH_NO_REMOTE": "yes"], names: ["api"]), ["DCH_NO_REMOTE": "yes"], "the app's own stays")
    }

    func testAnXrayTargetOfThisMacWithAColonStaysHere() throws {
        let here = XrayTarget(name: Self.name, dir: Self.dir)
        XCTAssertTrue(Self.marked(here.env))
        XCTAssertEqual(here.env["DCH_SOCKET_DIR"], Self.dir)
        XCTAssertTrue(Self.marked(XrayTarget(name: Self.name, dir: Self.dir, record: true).env), "a History record too")
        XCTAssertTrue(Self.marked(here.refCall(["--json"], version: [1, 306, 0], lookups: false).env))
        XCTAssertFalse(Self.marked(XrayTarget(name: "api", dir: Self.dir).env))
        XCTAssertFalse(Self.marked(try XCTUnwrap(XrayTarget(host: "mini", name: "api")).env))
        XCTAssertFalse(Self.marked(try XCTUnwrap(XrayTarget(host: "mini", name: "a:b")).env), "another Mac's name may have one")
    }

    // MARK: every call

    /// Every call that names a session of this Mac, by the seam it reaches: marked for "mini:api", not for "api".
    func testEveryCallAboutASessionOfThisMacIsMarked() throws {
        for n in [Self.name, "api"] {
            let log = Log()
            standIn(log)
            let version: @Sendable () -> [Int]? = { [1, 306, 0] }
            let backend = DchBackend(path: "/fake/dch"), k = key(n)
            // the engine host's calls
            _ = SessionActions(backend: backend, dir: Self.dir, version: version).answer(session: row(n), qid: "OQ-7", text: "9090")
            let x = XrayReader(backend: backend, version: version)
            _ = x.refs(session: row(n))
            _ = x.search(session: row(n), text: "login")
            _ = x.questions(session: row(n))
            // the backend's verbs
            _ = backend.kill(k)
            _ = backend.rename(k, alias: "web")
            _ = backend.read(k, ansi: true, cursor: true)
            _ = backend.send(k, text: "y")
            _ = backend.keys(k, ["Enter"])
            _ = backend.say(k, text: "go on")
            _ = backend.status(k)
            // the phone's (its cursor read says nothing here, so the plain read follows)
            DchCommand.kill(n)
            _ = DchCommand.setAlias(n, alias: "web")
            _ = DchCommand.readScreen(n)
            // the island's prompt reads and keys
            let io = AgentPromptIO.live(run: { log.add($0, $1); return Data() }, say: { log.add($0, $1); return Data() },
                                        noMirror: { log.add($0, $1); return false }, shim: { nil }, send: { log.add($0, $1); return ("", 0) })
            _ = io.read(k)
            _ = io.status(k)
            io.send(k, "1")
            io.keys(k, ["Enter"])
            _ = io.say(k, "go on")
            _ = io.noMirror(k)
            // ctl's and the extensions' screen
            let read = ControlSessionsRead.readCall(k, extra: ["--recent", "5"], shimmed: false)
            log.add(read.args, read.env)
            // the extensions' stream
            let attach = AgentTerminalSpawn.local(k, cols: 80, rows: 24, dch: "/fake/dch", env: [:])
            let flip = try XCTUnwrap(ExtensionTerminalStreams.passiveToggle(k, pid: 4242, attach: attach, shim: nil, dchVersion: { _ in [1, 306, 0] }))
            log.add(flip.args, flip.env)
            // the runner's verbs: the island, the runner's panel (SessionTalkRunner) and the phone (DchControlOps)
            let jobs = [AgentIsland.stopArgs([n]), AgentIsland.messageArgs([n], "go on"), AgentIsland.pinArgs([n], pin: true),
                        AgentIsland.pinArgs([n], pin: false), AgentIsland.forgetArgs([n]), AgentIsland.killArgs(n),
                        AgentIsland.renameArgs(n, "web", current: ""), AgentIsland.groupSetArgs(n, "web")].compactMap { $0 }
            let ran = launched(jobs.map { (k, $0) })
            XCTAssertEqual(ran.map(\.args), jobs)

            let calls = log.calls + ran
            XCTAssertEqual(calls.map { $0.args.first ?? "" },
                           ["--xray", "--xray", "--xray", "--xray", "-k", "-m", "--read", "--send", "--keys", "--say", "--status",
                            "-k", "-m", "--read", "--read", "--read", "--status", "--send", "--keys", "--say", "--read", "--read", "--passive",
                            "--stop", "--say", "--pin", "--unpin", "--forget", "-k", "-m", "--group-set"])
            for c in calls {
                XCTAssertTrue(c.args.contains(n), "\(c.args)")
                XCTAssertEqual(Self.marked(c.env), n == Self.name, "\(c.args)")
            }
        }
    }

    /// The Agents window's kept client: `--passive` and `--active` are marked, its attach is not.
    func testAKeptClientsToggleIsMarkedAndItsAttachIsNot() {
        let rig = AgentTerminalTests.Rig(version: [1, 306, 0], keep: AgentTerminalController.keptSessions)
        var runs: [AgentTerminalSpawn] = []
        rig.c.passiveToggle = { r, _ in runs.append(r) }
        rig.c.attach(key(Self.name))
        rig.grid(100, 30)
        rig.c.attach(key("api"))
        rig.c.attach(key(Self.name))
        XCTAssertEqual(runs.map { $0.args.prefix(2) }, [["--passive", Self.name], ["--passive", "api"], ["--active", Self.name]])
        XCTAssertEqual(runs.map { Self.marked($0.env) }, [true, false, true])
        XCTAssertEqual(rig.requests.map { Self.marked($0.env) }, [false, false])
        rig.c.attach(nil)
    }

    /// The engine port's reads: "mini:api" goes through the run that carries an env; every other one as before, also
    /// another Mac's session, which an older dch gets as "host:name".
    func testTheEnginesReadsAreMarked() async throws {
        let list = [session(Self.name), session("api"), session("qa", dir: "@box")]
        let d = tempDir()
        let host = EngineHost(storageRoot: d, tools: ToolLocator.located(resources: d, bundle: d, extensions: nil),
                              defaults: scratchDefaults("dch-here"), log: ProsperEngineLog())
        let e = Engine(host: host, components: [.dch], dchSeams: .host,
                       makePoller: { AgentIslandPoller(dirs: { [Self.dir] }, list: { _, _ in list }, listOnly: { true }) })
        try await e.start()
        let plain = Log(), carried = Log()
        var r = ControlRegistry()
        DCHControl.register(&r, port: EngineDCHControlPort(
            state: e.controlState, run: { _, args, _, _ in plain.add(args, [:]); return (0, Data()) }, version: { _ in [1, 305, 1] },
            refRun: { _, args, env, _ in carried.add(args, env); return (0, Data()) }, lookups: { true }))
        func call(_ cmd: String, _ args: [String: ControlJSON]) async -> ControlReply {
            await r.reply(to: (try? JSONEncoder().encode(ControlRequest(cmd: cmd, args: args))) ?? Data())
        }
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if case .object(let o)? = await call("sessions.list", [:]).result, case .array(let rows)? = o["sessions"], rows.count == list.count { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        for n in [Self.name, "api"] {
            _ = await call("sessions.screen", ["name": .string(n)])
            _ = await call("xray.tasks", ["session": .string(n)])
            _ = await call("xray.search", ["session": .string(n), "query": .string("login")])
        }
        _ = await call("xray.tasks", ["session": .string("qa")])
        await e.stop()
        XCTAssertEqual(carried.calls.map { $0.args.prefix(2) }, [["--read", Self.name], ["--xray", Self.name], ["--xray", Self.name]])
        XCTAssertEqual(carried.calls.map { Self.marked($0.env) }, [true, true, true])
        XCTAssertEqual(carried.calls.map { $0.env["DCH_SOCKET_DIR"] }, [Self.dir, Self.dir, Self.dir])
        XCTAssertEqual(plain.calls.map { $0.args.prefix(2) }, [["--read", "api"], ["--xray", "api"], ["--xray", "api"], ["--xray", "box:qa"]])
    }

    /// The window's local reader is one process for many sessions and keeps the env it began with: names with ":" have
    /// their own, whichever asks first.
    func testTheLocalReaderOfNamesWithAColonIsItsOwn() async {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 306, 0])
        let log = Log(), r = XrayRequests()
        r.shimmed = { false }
        r.spawn = { _, args, env in log.add(args, env); return XrayLocalReaderTests.LocalChild(reply: XrayLocalReaderTests.echo) }
        for n in ["api", Self.name, "api-qa", "studio:web"] {
            let t = XrayTarget(name: n, dir: Self.dir)
            let got = await r.run(for: t, cold: { _, _, _ in (9, Data()) })("/fake/dch", t.args("tasks", dch: [1, 306, 0]), t.env)
            XCTAssertEqual(got.status, 0, "\(n): asked warm")
        }
        XCTAssertEqual(log.calls.map { Self.marked($0.env) }, [false, true], "one reader for each kind")
        XCTAssertEqual(r.locals.count, 2)
        for l in r.locals.values { await l.close() }
    }

    // MARK: never

    /// A new session may inherit the env of these: never marked, whatever the name.
    func testNoCallWhoseEnvASessionInheritsIsMarked() throws {
        let k = key(Self.name)
        let jobs = [["--spawn", Self.name, "--", "claude"], ["--revive", Self.name, "--json"], try XCTUnwrap(AgentIsland.restartArgs(Self.name)),
                    try XCTUnwrap(AgentIsland.followArgs(Self.name)), AgentIsland.reviveAllArgs, AgentIsland.restartAllArgs]
        let ran = launched(jobs.map { (k, $0) })
        XCTAssertEqual(ran.map(\.args), jobs)
        for c in ran { XCTAssertEqual(c.env, ["A": "b"], "\(c.args)") }

        let backend = DchBackend(path: "/fake/dch"), actions = SessionActions(backend: backend, dir: Self.dir, version: { nil })
        for s in [backend.spawn(k, argv: ["claude"], group: nil), backend.attach(k, create: nil, force: false, scrollback: nil),
                  backend.attach(k, create: ["claude"], force: true, scrollback: nil), actions.attach(session: row(Self.name))] {
            XCTAssertTrue(s.args.contains(Self.name))
            XCTAssertFalse(Self.marked(s.env), "\(s.args)")
        }
        XCTAssertFalse(Self.marked(AgentTerminalSpawn.attach(k, cols: 80, rows: 24, dch: "/fake/dch", env: [:]).env))
    }

    func testAListIsMarkedForAnyOfItsNamesAndNoOtherWord() throws {
        let dirJob = key("")
        let rows: [(key: AgentSessionKey, args: [String], marked: Bool)] = [
            (dirJob, try XCTUnwrap(AgentIsland.stopArgs(["api", Self.name])), true),
            (dirJob, try XCTUnwrap(AgentIsland.messageArgs(["api", "web", Self.name], "hi")), true),
            (dirJob, try XCTUnwrap(AgentIsland.messageArgs(["api", "web"], "see mini:api")), false),
            (key("api"), ["-m", "api", "now: api"], false),
            (key("api"), try XCTUnwrap(AgentIsland.groupSetArgs("api", "a:b")), false),
            (dirJob, AgentIsland.forgetAllArgs, false),
            (key("a:b", dir: "@mini"), ["--stop", "a:b", "--json"], false),
            (key("api"), ["--host", "mini", "--stop", "a:b", "--json"], false),
        ]
        let ran = launched(rows.map { ($0.key, $0.args) })
        XCTAssertEqual(ran.map(\.args), rows.map(\.args))
        for (c, r) in zip(ran, rows) { XCTAssertEqual(Self.marked(c.env), r.marked, "\(c.args)") }
    }

    /// With a dch shim nothing changes. Its handshake is put in the cache by hand: the file never runs.
    func testAShimGetsNoVariable() async throws {
        let path = tempDir().appendingPathComponent("shim").path
        FileManager.default.createFile(atPath: path, contents: Data("#!/bin/sh\nexit 1\n".utf8), attributes: [.posixPermissions: 0o755])
        let info = try XCTUnwrap(BackendInfo.parse(Data(#"{"interface":"1.0","name":"x","version":"1","verbs":["list","xray"]}"#.utf8)))
        await withCheckedContinuation { c in
            DispatchQueue.global().async { _ = SessionBackends.backend(at: path, probe: { _ in info }); c.resume() }
        }
        XCTAssertTrue(Self.marked(XrayTarget(name: Self.name, dir: Self.dir).env))
        SessionBackends.pathOverride = path
        XCTAssertTrue(SessionBackends.shim != nil)
        XCTAssertFalse(Self.marked(XrayTarget(name: Self.name, dir: Self.dir).env))
        XCTAssertFalse(launched([(key(Self.name), ["stop", Self.name])]).contains { Self.marked($0.env) })
    }
}
