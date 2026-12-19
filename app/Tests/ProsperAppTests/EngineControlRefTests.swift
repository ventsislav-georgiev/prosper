import Foundation
import XCTest
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
@testable import ProsperApp

/// #2757 (X-ray phase 4): xray.ref through the engine's port, against the app's port for the same dch bytes. Both runs
/// are fakes (never a dch, no process): the engine's a DCHControl.RefRun, the app's XrayPanels.run (ControlXrayTests'
/// seams). The engine takes the host's seams, a poller over closures and a fixed GitHub lookups setting.
@MainActor
final class EngineControlRefTests: XCTestCase {
    nonisolated static let dir = "/Users/example/.dch-test"
    static let api: [String: ControlJSON] = ["session": .string("api"), "path": .string("src/a.swift"), "line": .number(12)]
    static let qa: [String: ControlJSON] = ["session": .string("qa"), "path": .string("src/a.swift")]

    /// One fake for both ports. The engine's calls record argv, env and stdin; `answers` are taken in order (the last
    /// one repeats), so a retry can answer differently.
    final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(args: [String], env: [String: String], stdin: String?)] = []
        private var appSeen: [[String]] = []
        var answers: [(status: Int32, out: Data)] = [(0, Data())]
        var calls: [[String]] { lock.withLock { seen.map(\.args) } }
        var envs: [[String: String]] { lock.withLock { seen.map(\.env) } }
        var stdins: [String?] { lock.withLock { seen.map(\.stdin) } }
        var appCalls: [[String]] { lock.withLock { appSeen } }

        private func next(_ n: Int) -> (status: Int32, out: Data) {
            answers.isEmpty ? (-1, Data()) : answers[min(n, answers.count - 1)]
        }

        var run: DCHControl.RefRun {
            { [self] _, args, env, stdin in
                lock.withLock {
                    seen.append((args, env, stdin.map { String(decoding: $0, as: UTF8.self) }))
                    return next(seen.count - 1)
                }
            }
        }

        var appRun: XrayPanels.Run {
            { [self] _, args, _ in
                lock.withLock {
                    appSeen.append(args)
                    return next(appSeen.count - 1)
                }
            }
        }
    }

    var fake = Fake()
    let base = AgentWindowD1Tests()
    private var saved: (run: XrayPanels.Run, store: @MainActor () -> AgentIslandStore?, model: @MainActor () -> AgentWindowModel?,
                        cache: @MainActor () -> XrayRefResults?, light: @MainActor () -> Bool)?
    private var engines: [Engine] = []

    override func setUp() async throws {
        saved = (XrayPanels.run, ControlSessions.islandStore, ControlSessions.model, ControlXray.cache, XrayPanels.lightFirst)
        fake = Fake()
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 113, 0])
        XrayPanels.run = fake.appRun
        XrayPanels.lightFirst = { false }
        var api = base.session("api", .idle, dir: Self.dir)
        api.cwd = "/Users/example/api"
        let st = base.store([api, base.session("qa", .idle, dir: "@box")])
        ControlSessions.islandStore = { st }
        ControlSessions.model = { nil }
        ControlXray.cache = { nil }
    }

    override func tearDown() async throws {
        for e in engines { await e.stop() }
        engines = []
        if let s = saved {
            (XrayPanels.run, ControlSessions.islandStore, ControlSessions.model, ControlXray.cache, XrayPanels.lightFirst) = s
        }
        XrayPanels.probed = nil
    }

    // MARK: helpers

    private func host() -> EngineHost {
        let d = tempDir()
        return EngineHost(storageRoot: d, tools: ToolLocator.located(resources: d, bundle: d, extensions: nil),
                          defaults: scratchDefaults("engine-xray-ref"), log: ProsperEngineLog())
    }

    private func session(_ name: String, dir: String = EngineControlRefTests.dir) -> AgentSession {
        var s = AgentSession(key: AgentSessionKey(dir: dir, name: name), alias: "", activity: 0, state: .idle, agents: 0)
        s.cwd = "/Users/example/api"
        return s
    }

    /// A started engine listing api (local), qa (on host "box") and `more`, and a registry over its port with the
    /// fake's ref run, `version` and the lookups setting `lookups`.
    private func engine(version: [Int]? = [1, 113, 0], lookups: Bool = true, more: [AgentSession] = []) async throws -> ControlRegistry {
        let list = [session("api"), session("qa", dir: "@box")] + more
        let e = Engine(host: host(), components: [.dch], dchSeams: .host,
                       makePoller: { AgentIslandPoller(dirs: { [Self.dir] }, list: { _, _ in list }, listOnly: { true }) })
        try await e.start()
        engines.append(e)
        var r = ControlRegistry()
        let plain: DCHControl.Run = { _, _, _, _ in XCTFail("xray.ref never uses the plain run"); return (-1, Data()) }
        DCHControl.register(&r, port: EngineDCHControlPort(state: e.controlState, run: plain, version: { _ in version },
                                                           refRun: fake.run, lookups: { lookups }))
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if case .object(let o)? = await call(r, "sessions.list", [:]).result, case .array(let rows)? = o["sessions"],
               rows.count == list.count { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return r
    }

    private func appRegistry() -> ControlRegistry {
        var r = ControlRegistry()
        DCHControl.registerXray(&r, port: AppDCHControlPort())
        return r
    }

    private func call(_ r: ControlRegistry, _ cmd: String, _ args: [String: ControlJSON]) async -> ControlReply {
        await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: args)))
    }

    private func ref(_ r: ControlRegistry, _ args: [String: ControlJSON] = api) async -> ControlReply {
        await call(r, "xray.ref", args)
    }

    private func bytes(_ r: ControlReply) -> String {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return String(decoding: (try? e.encode(r)) ?? Data(), as: UTF8.self)
    }

    private func object(_ r: ControlReply) -> [String: ControlJSON] {
        if case .object(let o)? = r.result { return o }
        return [:]
    }

    // MARK: parity

    /// The full read's reply is the app's, byte for byte (cleaned title, capped rows), with the app's argv and the ref
    /// on stdin; and refJSON/refAnswer give both ports one answer for each local exit.
    func testTheFullReadAnswersTheAppsBytes() async throws {
        let r = try await engine()
        let many = (0..<25).map { #"{"schema":1,"mention":{"session":"api","line":"m\#($0) src/a.swift:12","offset":0}}"# }
        let fixtures = [ControlXrayTests.refStream, Data(([String(decoding: ControlXrayTests.refStream, as: UTF8.self)] + many).joined(separator: "\n").utf8)]
        for data in fixtures {
            fake.answers = [(0, data)]
            let mine = await ref(r), app = await ref(appRegistry())
            XCTAssertTrue(mine.ok, "\(mine)")
            XCTAssertEqual(bytes(mine), bytes(app))
        }
        for status in [1, 2, 3, 6, -1, DchCommand.overCap] as [Int32] {
            fake.answers = [(status, Data())]
            let mine = await ref(r), app = await ref(appRegistry())
            XCTAssertFalse(mine.ok, "\(status)")
            XCTAssertEqual(bytes(mine), bytes(app), "\(status)")
        }
        XCTAssertEqual(fake.calls, fake.appCalls)
        XCTAssertEqual(fake.calls.first, ["--xray", "api", "--ref", "-", "--scope", "project", "--full", "--json"])
        XCTAssertEqual(fake.stdins.first, "src/a.swift:12\n")
        XCTAssertEqual(fake.envs.first?["DCH_SOCKET_DIR"], Self.dir)
        XCTAssertTrue(fake.envs.first?["DCH_NO_GITHUB"] == nil)
    }

    /// The exits in words: local 1 no corpus, 2 not a ref, 6 and -1 failed; a remote 6 the host's missing X-ray, 4, 7
    /// and -1 host unreachable.
    func testExitsAnswerTheRefTexts() async throws {
        let r = try await engine()
        let local: [(Int32, String)] = [(1, XrayRefStream.Texts.noCorpus), (2, XrayRefStream.Texts.notARef),
                                        (6, XrayRefStream.Texts.failed), (-1, XrayRefStream.Texts.failed)]
        for (status, text) in local {
            fake.answers = [(status, Data())]
            let reply = await ref(r)
            XCTAssertEqual(reply.error, text, "\(status)")
        }
        let remote: [(Int32, String)] = [(6, XrayRefStream.Texts.noXray), (4, "host unreachable"), (7, "host unreachable"),
                                         (-1, "host unreachable"), (2, XrayRefStream.Texts.notARef)]
        for (status, text) in remote {
            fake.answers = [(status, Data())]
            let reply = await ref(r, Self.qa)
            XCTAssertEqual(reply.error, text, "remote \(status)")
        }
        XCTAssertEqual(fake.calls.last, ["--xray", "box:qa", "--ref", "src/a.swift", "--scope", "project", "--full", "--json"])
    }

    // MARK: fast (D4)

    /// `fast` on a local session: the light read (budget 250) runs first and its exit-0 answer is the reply; a light
    /// read that fails falls to the full read. A remote `fast` runs the full read only.
    func testFastRunsTheLightReadFirst() async throws {
        let r = try await engine()
        fake.answers = [(0, ControlXrayTests.refStream)]
        let fast = await ref(r, Self.api.merging(["fast": .bool(true)]) { $1 })
        XCTAssertEqual(fake.calls, [["--xray", "api", "--ref", "-", "--scope", "project", "--budget-ms", "250", "--json"]])
        XCTAssertEqual(object(fast)["light"], .bool(true))
        XCTAssertEqual(object(fast)["more"], .bool(true))
        fake = Fake()
        let r2 = try await engine()
        fake.answers = [(1, Data()), (0, ControlXrayTests.refStream)]
        let fell = await ref(r2, Self.api.merging(["fast": .bool(true)]) { $1 })
        XCTAssertEqual(fake.calls.count, 2)
        XCTAssertEqual(fake.calls.last, ["--xray", "api", "--ref", "-", "--scope", "project", "--full", "--json"])
        XCTAssertEqual(object(fell)["light"], .bool(false))
        fake = Fake()
        let r3 = try await engine()
        fake.answers = [(0, ControlXrayTests.refStream)]
        _ = await ref(r3, Self.qa.merging(["fast": .bool(true)]) { $1 })
        XCTAssertEqual(fake.calls, [["--xray", "box:qa", "--ref", "src/a.swift", "--scope", "project", "--full", "--json"]])
    }

    // MARK: the GitHub lookups setting (D6, #1623)

    /// Lookups off: a remote read adds --no-github only at dch 1.113.0+, a local one gets DCH_NO_GITHUB=1 and no flag.
    /// Lookups on: neither.
    func testNoGithubOnlyAt1113ForARemoteAndTheEnvForALocal() async throws {
        let off = try await engine(lookups: false)
        _ = await ref(off, Self.qa)
        XCTAssertEqual(fake.calls.last, ["--xray", "box:qa", "--ref", "src/a.swift", "--scope", "project", "--full", "--no-github", "--json"])
        _ = await ref(off)
        XCTAssertEqual(fake.envs.last?["DCH_NO_GITHUB"], "1")
        XCTAssertEqual(fake.calls.last?.contains("--no-github"), false)
        fake = Fake()
        let old = try await engine(version: [1, 112, 0], lookups: false)
        _ = await ref(old, Self.qa)
        XCTAssertEqual(fake.calls, [["--xray", "box:qa", "--ref", "src/a.swift", "--scope", "project", "--full", "--json"]])
        fake = Fake()
        let on = try await engine(lookups: true)
        _ = await ref(on, Self.qa)
        _ = await ref(on)
        XCTAssertEqual(fake.calls.filter { $0.contains("--no-github") }.count, 0)
        XCTAssertTrue(fake.envs.allSatisfy { $0["DCH_NO_GITHUB"] == nil })
    }

    /// #1623: a flagged read that exits 1 (a host older than 1.113.0 refuses the flag) runs once more without it; an
    /// unflagged exit 1 is the no-corpus answer after one run.
    func testAFlaggedExit1RunsOncePlain() async throws {
        let off = try await engine(lookups: false)
        fake.answers = [(1, Data()), (0, ControlXrayTests.refStream)]
        let reply = await ref(off, Self.qa)
        XCTAssertTrue(reply.ok, "\(reply)")
        XCTAssertEqual(fake.calls.count, 2)
        XCTAssertEqual(fake.calls.last, ["--xray", "box:qa", "--ref", "src/a.swift", "--scope", "project", "--full", "--json"])
        fake = Fake()
        let on = try await engine(lookups: true)
        fake.answers = [(1, Data()), (0, ControlXrayTests.refStream)]
        let none = await ref(on, Self.qa)
        XCTAssertEqual(none.error, XrayRefStream.Texts.noCorpus)
        XCTAssertEqual(fake.calls.count, 1)
    }

    // MARK: refusals with no run

    /// A local ref of 256 bytes is 257 on stdin with its newline: refused with no run (255 runs); a remote keeps it in
    /// argv and runs.
    func testA257ByteStdinIsRefusedWithNoRun() async throws {
        let r = try await engine()
        let long = String(repeating: "a", count: 256)
        let refused = await ref(r, ["session": .string("api"), "path": .string(long)])
        XCTAssertEqual(refused.error, XrayRefStream.Texts.tooLong)
        XCTAssertEqual(fake.calls.count, 0)
        _ = await ref(r, ["session": .string("api"), "path": .string(String(long.dropFirst()))])
        XCTAssertEqual(fake.stdins.last??.utf8.count, 256)
        _ = await ref(r, ["session": .string("qa"), "path": .string(long)])
        XCTAssertEqual(fake.calls.count, 2)
    }

    /// A "-x" session, both targets, a flag-like or missing ref, a bad line and a dch below the X-ray minimum answer
    /// with no run.
    func testFlagNamedBothTargetsBadTextAndOldDchRefuseWithNoRun() async throws {
        let r = try await engine(more: [session("-x")])
        let flag = await ref(r, ["session": .string("-x"), "path": .string("src/a.swift")])
        XCTAssertEqual(flag.error, "-x has no X-ray (dch reads its name as a flag)")
        let both = await ref(r, ["session": .string("api"), "cwd": .string("/Users/example/api"), "path": .string("src/a.swift")])
        XCTAssertEqual(both.error, DCHControl.oneTarget)
        let dash = await ref(r, ["session": .string("api"), "path": .string("-rf")])
        XCTAssertEqual(dash.error, DCHControl.badRef)
        let zero = await ref(r, ["session": .string("api"), "path": .string("src/a.swift"), "line": .number(0)])
        XCTAssertEqual(zero.error, DCHControl.badLine)
        fake = Fake()
        let old = try await engine(version: [1, 70, 0])
        let gated = await ref(old)
        XCTAssertEqual(gated.error, XrayTabs.gate(DchCommand.Binary(path: "/x", version: [1, 70, 0])).refusal)
        XCTAssertTrue(gated.error != nil)
        XCTAssertEqual(fake.calls.count, 0)
    }

    // MARK: off main

    /// The stream (each mention's Markdown runs with it) is parsed off main, for the full and the light read.
    func testTheStreamIsParsedOffMain() async throws {
        let r = try await engine()
        fake.answers = [(0, ControlXrayTests.refStream)]
        let (all, main) = (XrayRich.parses, XrayRich.mainParses)
        let full = await ref(r)
        let light = await ref(r, Self.api.merging(["fast": .bool(true)]) { $1 })
        XCTAssertTrue(full.ok && light.ok, "\(full) \(light)")
        XCTAssertTrue(XrayRich.parses - all >= 2, "the mention was parsed")
        XCTAssertEqual(XrayRich.mainParses, main, "no parse on main")
    }
}
