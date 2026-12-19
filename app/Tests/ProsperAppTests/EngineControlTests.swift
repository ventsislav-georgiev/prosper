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
        XCTAssertEqual(withDCH.commands.keys.sorted(), ["sessions.get", "sessions.list", "sessions.transcript",
                                                         "xray.chapters", "xray.memory", "xray.recap", "xray.tasks"])
        XCTAssertEqual(withDCH.commands.keys.sorted(), DCHControl.names.sorted())
        XCTAssertTrue(withDCH.commands.values.allSatisfy { !$0.mutates }, "phase 2 moves reads only")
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

    /// DCHControl keeps its own copy of the timeout limit and its message (ProsperEngine cannot see ControlXray); the
    /// two pairs never drift apart (#2736 supervisor ruling 2).
    @MainActor
    func testTheEngineTimeoutLimitsEqualControlXrays() {
        XCTAssertEqual(DCHControl.maxTimeout, ControlXray.maxTimeout)
        XCTAssertEqual(DCHControl.badTimeout, ControlXray.badTimeout)
    }

    /// standard() registers each DCH name once, through the app's port (the duplicate assert passed to get here).
    func testStandardRegistersTheDCHNamesOnce() {
        let r = ControlRegistry.standard()
        for n in DCHControl.names { XCTAssertTrue(r.commands[n] != nil, n) }
    }
}
