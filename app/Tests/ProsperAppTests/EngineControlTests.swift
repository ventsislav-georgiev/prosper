import Foundation
import XCTest
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
@testable import ProsperApp

/// #2736 (the ctl plan's phase 2): an Engine registers the ctl commands of the components it lists, defined once in
/// ProsperEngine/Control/DCHControl.swift. The engines here take the host's seams (`.host`: no ProsperDCH seam is
/// touched, no library slot taken) and a poller over closures, so no dch runs and no socket dir is read; the host's dch
/// is a file name in a temp folder that nothing runs.
final class EngineControlTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let dir = "/Users/example/dch"

    private func host() -> EngineHost {
        let d = tempDir()
        return EngineHost(storageRoot: d, tools: ToolLocator.located(resources: d, bundle: d, extensions: nil),
                          defaults: scratchDefaults("engine-control"), log: ProsperEngineLog())
    }

    /// An engine whose feed lists `sessions` (closures only).
    private func engine(_ components: [EngineComponent], sessions: [AgentSession] = []) -> Engine {
        Engine(host: host(), components: components, dchSeams: .host,
               // listOnly: no socket dir is scanned (the dir does not exist); the closure's rows are the list.
               makePoller: { AgentIslandPoller(dirs: { [Self.dir] }, list: { _, _ in sessions }, listOnly: { true }) })
    }

    private func session(_ name: String, cwd: String = "") -> AgentSession {
        var s = AgentSession(key: AgentSessionKey(dir: Self.dir, name: name), alias: "", activity: 0, state: .idle, agents: 0)
        s.cwd = cwd
        return s
    }

    private func call(_ r: ControlRegistry, _ cmd: String, _ args: [String: ControlJSON] = [:]) async -> ControlReply {
        await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args)))
    }

    private func names(_ reply: ControlReply) -> [String] {
        guard case .object(let o)? = reply.result, case .array(let rows)? = o["sessions"] else { return [] }
        return rows.compactMap { if case .object(let r) = $0, case .string(let n)? = r["name"] { return n } else { return nil } }
    }

    // MARK: Registration

    /// An engine that lists DCH registers exactly DCHControl's names; one that lists none registers none.
    func testAnEngineListingDCHRegistersExactlyTheDCHReads() {
        var withDCH = ControlRegistry()
        engine([.dch]).registerControlCommands(into: &withDCH)
        // #2738: plus DCHControlSessions' (EngineControlSessionsTests covers those).
        XCTAssertEqual(withDCH.commands.keys.filter { !DCHControlSessions.names.contains($0) }.sorted(),
                       ["sessions.get", "sessions.list", "sessions.screen", "sessions.transcript",
                        "sessions.wait", "xray.chapters", "xray.memory", "xray.recap",
                        "xray.ref", "xray.search", "xray.tasks"])
        XCTAssertEqual(withDCH.commands.keys.sorted(), (DCHControl.names + DCHControlSessions.names).sorted())
        XCTAssertTrue(DCHControl.names.allSatisfy { withDCH.commands[$0]?.mutates == false }, "phase 2 moves reads only")
        XCTAssertEqual(withDCH.sessionFolders(), [DchCommand.defaultSocketDir], "#3046: the folder of its session list")
        var none = ControlRegistry()
        engine([]).registerControlCommands(into: &none)
        XCTAssertEqual(none.commands.count, 0)
        var ledger = ControlRegistry()
        engine([.ledger, .terminal]).registerControlCommands(into: &ledger)
        XCTAssertEqual(ledger.commands.count, 0, "a component with no commands registers none")
    }

    /// The engine's commands carry Prosper's definitions: the same entries `standard()` describes.
    func testTheEngineDescribesTheMovedCommandsAsProsperDoes() throws {
        var r = ControlRegistry()
        engine([.dch]).registerControlCommands(into: &r)
        let standard = ControlRegistry.standard()
        for n in DCHControl.names { XCTAssertEqual(try r.describe(command: n), try standard.describe(command: n), n) }
    }

    // MARK: Before start, after stop

    /// Before start() every DCH command answers "dch is not started"; after stop() again.
    func testACommandBeforeStartAndAfterStopAnswersNotStarted() async throws {
        let e = engine([.dch], sessions: [session("api")])
        var r = ControlRegistry()
        e.registerControlCommands(into: &r)
        let before = await call(r, "sessions.list")
        XCTAssertEqual(before, .failure("dch is not started"))
        let get = await call(r, "sessions.get", ["name": .string("api")])
        XCTAssertEqual(get, .failure("dch is not started"))
        let tr = await call(r, "sessions.transcript", ["name": .string("api")])
        XCTAssertEqual(tr, .failure("dch is not started"))
        let x = await call(r, "xray.tasks", ["session": .string("api")])
        XCTAssertEqual(x, .failure("dch is not started"))
        try await e.start()
        let started = await call(r, "sessions.list")
        XCTAssertTrue(started.ok, "\(started)")
        await e.stop()
        let after = await call(r, "sessions.list")
        XCTAssertEqual(after, .failure("dch is not started"))
    }

    /// A start() that began before a stop() never publishes its feed after that stop closed the state (#2710's rule);
    /// a later start() does.
    @MainActor
    func testAStaleStartNeverPublishesAfterAStop() {
        let state = EngineControlState(), feed = SessionFeed()
        state.close(stops: 1)
        state.publish(feed, stops: 0)
        XCTAssertTrue(state.feed == nil, "the stale start's feed was dropped")
        state.publish(feed, stops: 1)
        XCTAssertTrue(state.feed === feed, "the next start publishes")
        state.close(stops: 2)
        XCTAssertTrue(state.feed == nil)
    }

    // MARK: Reads over the feed

    /// sessions.list answers the feed's rows (pane and action null: a host has no window); sessions.get one full row;
    /// a transcript-less session is refused with Prosper's text.
    func testSessionsListOverAnEngineReturnsTheFeedsRows() async throws {
        let e = engine([.dch], sessions: [session("api", cwd: "/Users/example/api"), session("api-qa")])
        var r = ControlRegistry()
        e.registerControlCommands(into: &r)
        try await e.start()
        let deadline = Date().addingTimeInterval(10)
        var list = await call(r, "sessions.list")
        while names(list).count < 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            list = await call(r, "sessions.list")
        }
        XCTAssertEqual(names(list), ["api", "api-qa"])
        guard case .object(let o)? = list.result, case .array(let rows)? = o["sessions"], case .object(let first)? = rows.first else {
            await e.stop()
            return XCTFail("no rows: \(list)")
        }
        XCTAssertEqual(first["cwd"], .string("/Users/example/api"))
        XCTAssertEqual(first["pane"], .null)
        XCTAssertEqual(first["action"], .null)
        let get = await call(r, "sessions.get", ["name": .string("api-qa")])
        guard case .object(let g)? = get.result else { await e.stop(); return XCTFail("\(get)") }
        XCTAssertEqual(g["name"], .string("api-qa"))
        XCTAssertEqual(g["status"], .string("idle"))
        XCTAssertEqual(g["transcript"], .bool(false))
        let blank = await call(r, "sessions.get", ["name": .string("  ")])
        XCTAssertEqual(blank, .failure("argument 'name' is empty"))
        let missing = await call(r, "sessions.get", ["name": .string("nope")])
        XCTAssertEqual(missing, .failure("no live session named nope (sessions.list lists them)"))
        let tr = await call(r, "sessions.transcript", ["name": .string("api")])
        XCTAssertEqual(tr, .failure("api has no transcript Prosper can read (not a Claude Code session dch mapped)"))
        await e.stop()
    }

    // MARK: #2737: wait, screen, search and ref over the engine's own runs

    /// A fake run: records each call and answers `answer` (never a dch, no process).
    final class FakeRun: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(path: String, args: [String], dir: String, stdin: String?)] = []
        var answer: (status: Int32, out: Data) = (0, Data())
        var calls: [[String]] { lock.withLock { seen.map(\.args) } }
        var dirs: [String] { lock.withLock { seen.map(\.dir) } }
        var paths: [String] { lock.withLock { seen.map(\.path) } }
        var stdins: [String?] { lock.withLock { seen.map(\.stdin) } }
        var run: DCHControl.Run {
            { [self] path, args, dir, stdin in
                lock.withLock {
                    seen.append((path, args, dir, stdin.map { String(decoding: $0, as: UTF8.self) }))
                    return answer
                }
            }
        }
    }

    /// A started engine whose feed lists `sessions`, and a registry over its state with `fake`'s run and `version`.
    private func started(_ sessions: [AgentSession], _ fake: FakeRun, version: [Int]? = [1, 110, 0]) async throws -> (Engine, ControlRegistry) {
        let e = engine([.dch], sessions: sessions)
        try await e.start()
        var r = ControlRegistry()
        DCHControl.register(&r, port: EngineDCHControlPort(state: e.controlState, run: fake.run, version: { _ in version }))
        let deadline = Date().addingTimeInterval(10)
        var listed = await call(r, "sessions.list")
        while names(listed).count < sessions.count, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            listed = await call(r, "sessions.list")
        }
        return (e, r)
    }

    /// dch's search object (ControlXrayTests.searchAnswer's bytes): a bell in the snippet that the answer cleans.
    static let searchAnswer = Data(#"""
    {"schema":1,"sessions":[{"session":"api","hits":[{"who":"user","snippet":"… fix the login\u0007 retry","at":1794304801}]},
    {"session":"api-qa","hits":[{"who":"assistant","snippet":"retry is done"}],"more":false}],"partial":false}
    """#.utf8)

    private func object(_ reply: ControlReply) -> [String: ControlJSON] {
        guard case .object(let o)? = reply.result else { return [:] }
        return o
    }

    /// Before start() the engine port's wait, screen, search and ref answer "dch is not started" and run nothing.
    func testWaitScreenSearchAndRefAnswerNotStartedBeforeStart() async {
        let fake = FakeRun()
        var r = ControlRegistry()
        DCHControl.register(&r, port: EngineDCHControlPort(state: EngineControlState(), run: fake.run, version: { _ in [1, 110, 0] }))
        let wait = await call(r, "sessions.wait", ["name": .string("api")])
        XCTAssertEqual(wait, .failure("dch is not started"))
        let screen = await call(r, "sessions.screen", ["name": .string("api")])
        XCTAssertEqual(screen, .failure("dch is not started"))
        let search = await call(r, "xray.search", ["session": .string("api"), "query": .string("login")])
        XCTAssertEqual(search, .failure("dch is not started"))
        let ref = await call(r, "xray.ref", ["session": .string("api"), "path": .string("README.md")])
        XCTAssertEqual(ref, .failure("dch is not started"))
        XCTAssertEqual(fake.calls.count, 0)
    }

    /// xray.search over the engine's run: one scoped read in the session's socket dir, the text on stdin, answered as
    /// the app answers (cleaned hits, the other session's group); scope "session" asks without --scope.
    func testSearchRunsOneScopedReadOverTheEnginesRun() async throws {
        let fake = FakeRun()
        fake.answer = (0, Self.searchAnswer)
        let (e, r) = try await started([session("api", cwd: "/Users/example/api")], fake)
        let reply = await call(r, "xray.search", ["session": .string("api"), "query": .string("login")])
        XCTAssertEqual(fake.calls, [["--xray", "api", "--search", "-", "--scope", "project", "--json"]])
        XCTAssertEqual(fake.dirs, [Self.dir])
        XCTAssertTrue(fake.paths.first?.hasPrefix("/") == true, "the started backend's dch (host.tools.dch): \(fake.paths)")
        XCTAssertEqual(fake.stdins.first ?? nil, "login\n")
        let o = object(reply)
        XCTAssertEqual(o["scope"], .string("project"), "\(reply)")
        guard case .array(let hits)? = o["hits"], case .object(let hit)? = hits.first else { await e.stop(); return XCTFail("\(reply)") }
        XCTAssertEqual(hit["snippet"], .string("fix the login retry"))
        let byCwd = await call(r, "xray.search", ["cwd": .string("/Users/example/api"), "query": .string("login"), "scope": .string("session")])
        XCTAssertEqual(fake.calls.last, ["--xray", "api", "--search", "-", "--json"])
        XCTAssertEqual(object(byCwd)["scope"], .string("session"))
        await e.stop()
    }

    /// xray.search's refusals: a bad query and a dch below 1.84.0 run nothing; exit 1 and 6 read as the app reads them.
    func testSearchRefusalsOverTheEnginesRun() async throws {
        let fake = FakeRun()
        let (e, r) = try await started([session("api")], fake, version: [1, 83, 0])
        let short = await call(r, "xray.search", ["session": .string("api"), "query": .string("a")])
        XCTAssertEqual(short, .failure(XraySearch.badQuery))
        let old = await call(r, "xray.search", ["session": .string("api"), "query": .string("login")])
        XCTAssertEqual(old, .failure("needs dch 1.84.0"))
        XCTAssertEqual(fake.calls.count, 0)
        await e.stop()
        let fake2 = FakeRun()
        fake2.answer = (1, Data())
        let (e2, r2) = try await started([session("api")], fake2)
        let one = await call(r2, "xray.search", ["session": .string("api"), "query": .string("login")])
        XCTAssertEqual(one, .failure(XraySearch.cannotSearch))
        fake2.answer = (6, Data())
        let six = await call(r2, "xray.search", ["session": .string("api"), "query": .string("login")])
        XCTAssertEqual(six, .failure(XraySearch.refused))
        await e2.stop()
    }

    /// xray.ref over the engine: the target is resolved (exactly one of session or cwd) and #2757 the read runs over the port's ref run, never its plain run (rows: EngineControlRefTests).
    func testRefResolvesTheTargetAndRefusesWithoutARun() async throws {
        let fake = FakeRun()
        let (e, r) = try await started([session("api")], fake)
        // #2757: the engine reads the ref itself, over its ref run (coldRefRun: no dch under XCTest, -1), never `run`
        let ref = await call(r, "xray.ref", ["session": .string("api"), "path": .string("README.md")])
        XCTAssertEqual(ref, .failure(XrayRefStream.Texts.failed))
        let both = await call(r, "xray.ref", ["session": .string("api"), "cwd": .string("/Users/example/api"), "path": .string("README.md")])
        XCTAssertEqual(both, .failure(DCHControl.oneTarget))
        let none = await call(r, "xray.ref", ["session": .string("api")])
        XCTAssertEqual(none, .failure("missing argument 'path' for xray.ref"))   // the registry's required-argument check
        XCTAssertEqual(fake.calls.count, 0)
        await e.stop()
    }

    /// sessions.screen over the engine's run: `--read <name>` in the session's dir, the last lines; a run that never
    /// answered (-1) is "dch did not answer".
    func testScreenReadsOverTheEnginesRun() async throws {
        let fake = FakeRun()
        fake.answer = (0, Data("one\ntwo\nthree\n   \n".utf8))
        let (e, r) = try await started([session("api")], fake)
        let reply = await call(r, "sessions.screen", ["name": .string("api"), "lines": .number(2)])
        XCTAssertEqual(fake.calls, [["--read", "api"]])
        XCTAssertEqual(fake.dirs, [Self.dir])
        XCTAssertEqual(object(reply)["text"], .string("two\nthree"), "\(reply)")
        fake.answer = (-1, Data())
        let none = await call(r, "sessions.screen", ["name": .string("api")])
        XCTAssertEqual(none, .failure("could not read api's screen: dch did not answer"))
        await e.stop()
    }

    /// #2743 (D11): a session whose name dch would read as a flag ("-x") is refused before any run, with the text the
    /// app's port answers (DCHControl.screenName); red without the check (screen-no-target): `--read -x` runs.
    func testScreenRefusesAFlagLikeNameWithoutARun() async throws {
        let fake = FakeRun()
        fake.answer = (0, Data("one\n".utf8))
        let (e, r) = try await started([session("-x")], fake)
        let reply = await call(r, "sessions.screen", ["name": .string("-x")])
        XCTAssertEqual(reply, .failure("-x has no screen dch can read (dch reads its name as a flag)"))
        XCTAssertEqual(fake.calls.count, 0)
        await e.stop()
    }

    /// sessions.wait over the feed: an idle session has reached idle at once; needs-you is not reached and the wait
    /// answers the timeout text.
    func testWaitFollowsTheFeed() async throws {
        let (e, r) = try await started([session("api")], FakeRun())
        // #2743: a 1 s timeout, so a wrong verdict (2737 P9) fails the assertion after 1 s, not the 30 s default.
        let idle = await call(r, "sessions.wait", ["name": .string("api"), "timeout": .number(1)])
        XCTAssertEqual(idle.result, .object(["reached": .bool(true), "state": .string("idle")]))
        let blocked = await call(r, "sessions.wait", ["name": .string("api"), "state": .string("needs-you"), "timeout": .number(1)])
        XCTAssertEqual(blocked, .failure(DCHControl.waitLate("needs-you", 1)))
        await e.stop()
    }

    // MARK: Guards

    /// No file under PA:Control registers a name DCHControl owns (standard() takes them from DCHControl.register, and a
    /// second registration would trip ControlRegistry.register's assert).
    func testNoAppControlFileRegistersADCHControlName() throws {
        let folder = Self.appDir.appendingPathComponent("Sources/ProsperApp/Control", isDirectory: true)
        let files = EngineTargetTests.swiftFiles(under: folder)
        XCTAssertTrue(files.count > 10, "the folder was read")
        XCTAssertTrue(files.contains("AppDCHControlPort.swift"))
        var found: [String] = []
        for f in files {
            let text = try String(contentsOf: folder.appendingPathComponent(f), encoding: .utf8)
            for n in DCHControl.names where text.contains("name: \"\(n)\"") || text.contains("add(\"\(n)\"") { found.append("\(f): \(n)") }
        }
        XCTAssertEqual(found, [])
        let dch = try String(contentsOf: Self.appDir.appendingPathComponent("Sources/ProsperEngine/Control/DCHControl.swift"), encoding: .utf8)
        for n in DCHControl.names { XCTAssertTrue(dch.contains("name: \"\(n)\"") || dch.contains("add(\"\(n)\""), "DCHControl defines \(n)") }
    }

    /// standard() registers each DCH name once, through the app's port (the duplicate assert passed to get here).
    func testStandardRegistersTheDCHNamesOnce() {
        let r = ControlRegistry.standard()
        for n in DCHControl.names { XCTAssertTrue(r.commands[n] != nil, n) }
    }
}
