import Foundation
import XCTest
import ProsperControl
import ProsperDCH
import ProsperEngine
import ProsperEngineKernel
@testable import ProsperApp

/// #2738 (the ctl plan's phase 4): DCH's session lifecycle and talk commands are defined once in
/// ProsperEngine/Control/DCHControlSessions.swift. The rows drive the definitions over a fake port (no app part, no dch),
/// and the engine's port over a SessionActions whose dch is a fake script in a temp folder (never a real dch).
final class EngineControlSessionsTests: XCTestCase {
    private static let appDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    private static let dir = "/Users/example/dch"
    private static let mutating = ["sessions.new", "sessions.stop", "sessions.restart", "sessions.say", "sessions.interrupt",
                                         "sessions.rename", "sessions.model", "sessions.effort", "history.pin", "history.unpin"]   // #2758

    // MARK: Fakes

    /// A change log that names "perf-1" as "Perf" and keeps each record with its sender.
    @MainActor final class FakeLog: ControlChangeLog {
        var records: [(command: String, sender: String?, summary: String, undoable: Bool)] = []
        var undos: [@MainActor () -> Void] = []
        func sender(for session: String) -> String? { session == "perf-1" ? "Perf" : nil }
        func record(command: String, change: ControlChange, sender: String?) {
            records.append((command, sender, change.summary, change.undo != nil))
            if let u = change.undo { undos.append(u) }
        }
    }

    @MainActor final class Refused { var count = 0 }

    /// A port that answers each session command with a change named after it and logs which member ran.
    final class FakePort: DCHControlPort, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var calls: [String] { lock.withLock { seen } }
        private func hit(_ m: String) -> ControlChange {
            lock.withLock { seen.append(m) }
            var c = ControlChange(summary: "did \(m)", result: .string(m))
            if m == "new" { c.undo = {} }   // sessions.new offers an undo here: the log must keep it
            return c
        }
        private func read(_ m: String) -> ControlJSON { lock.withLock { seen.append(m) }; return .string(m) }
        @MainActor func list() throws -> ControlJSON { read("list") }
        @MainActor func get(_ args: [String: ControlJSON]) throws -> ControlJSON { read("get") }
        @MainActor func transcript(_ args: [String: ControlJSON]) async throws -> ControlJSON { read("transcript") }
        @MainActor func xray(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON { read(command) }
        @MainActor func wait(_ args: [String: ControlJSON]) async throws -> ControlJSON { read("wait") }
        @MainActor func screen(_ args: [String: ControlJSON]) async throws -> ControlJSON { read("screen") }
        @MainActor func search(_ args: [String: ControlJSON]) async throws -> ControlJSON { read("search") }
        @MainActor func ref(_ args: [String: ControlJSON]) async throws -> ControlJSON { read("ref") }
        @MainActor func new(_ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange { hit("new") }
        @MainActor func stop(_ args: [String: ControlJSON]) async throws -> ControlChange { hit("stop") }
        @MainActor func restart(_ args: [String: ControlJSON]) throws -> ControlChange { hit("restart") }
        @MainActor func history() throws -> ControlJSON { read("history") }
        @MainActor func say(_ args: [String: ControlJSON], _ registry: ControlRegistry) async throws -> ControlChange { hit("say") }
        @MainActor func interrupt(_ args: [String: ControlJSON], _ registry: ControlRegistry) throws -> ControlChange { hit("interrupt") }
        @MainActor func prompt(_ args: [String: ControlJSON]) throws -> ControlJSON { read("prompt") }
        @MainActor func rename(_ args: [String: ControlJSON]) async throws -> ControlChange { hit("rename") }
        @MainActor func switchSession(_ args: [String: ControlJSON], model: Bool) throws -> ControlChange { hit(model ? "model" : "effort") }
        @MainActor func pin(_ args: [String: ControlJSON], pinned: Bool) throws -> ControlChange { hit(pinned ? "pin" : "unpin") }
    }

    private static let args: [String: [String: ControlJSON]] = [
        "sessions.new": ["agent": .string("claude"), "name": .string("web")],
        "sessions.say": ["name": .string("api"), "text": .string("go on")],
        "sessions.rename": ["name": .string("api"), "to": .string("API two")],   // #2758
        "sessions.model": ["name": .string("api"), "model": .string("opus")],
        "sessions.effort": ["name": .string("api"), "effort": .string("high")],
        "history.pin": ["id": .string("r1")], "history.unpin": ["id": .string("r1")],
    ]

    private static func call(_ r: ControlRegistry, _ cmd: String, _ args: [String: ControlJSON]? = nil, from: String? = nil) async -> ControlReply {
        let a = args ?? Self.args[cmd] ?? ["name": .string("api")]
        return await r.reply(to: try! JSONEncoder().encode(ControlRequest(cmd: cmd, args: a, from: from)))
    }

    // MARK: Definitions

    /// The golden: standard() describes each moved command as before (Fixtures/ctl-describe.json is
    /// ControlDescribeGoldenTests'), and an engine registry describes it the same, byte for byte.
    @MainActor
    func testTheEngineDescribesTheSessionCommandsAsProsperDoes() throws {
        var engine = ControlRegistry()
        DCHControl.register(&engine, port: EngineDCHControlPort(state: EngineControlState()))
        let standard = ControlRegistry.standard()
        XCTAssertEqual(DCHControlSessions.names.count, 12)
        for n in DCHControlSessions.names {
            XCTAssertEqual(try engine.describe(command: n), try standard.describe(command: n), n)
            XCTAssertEqual(engine.commands[n]?.mutates, Self.mutating.contains(n), n)
        }
        XCTAssertTrue(engine.commands["sessions.say"]?.runAsync != nil, "#1875: say is awaited for its outcome")
        for n in ["sessions.new", "sessions.stop"] { XCTAssertTrue(engine.commands[n]?.runAsync != nil, "#2738 r2: \(n) is awaited") }
        // #2758: the edit commands' golden row: rename awaited (the engine's dch -m runs off main), the others as before;
        // the enums are the one list the app's menus read; the engine's title cap is the Rename field's.
        XCTAssertTrue(engine.commands["sessions.rename"]?.runAsync != nil, "#2758: rename is awaited")
        for n in ["sessions.model", "sessions.effort", "history.pin", "history.unpin"] { XCTAssertTrue(engine.commands[n]?.runAsync == nil, n) }
        XCTAssertEqual(engine.commands["sessions.model"]?.args["model"]?.allowed, AgentModelEffort.aliases)
        XCTAssertEqual(engine.commands["sessions.effort"]?.args["effort"]?.allowed, AgentModelEffort.levelOrder)
        XCTAssertEqual(DCHControlSessions.renameMaxBytes, AgentIsland.renameMaxBytes)
        XCTAssertEqual(ControlSessions.agents, DCHControlSessions.agents, "ExtensionActions' list is the engine's")
        XCTAssertEqual(DCHControlSessions.messageCap, AgentIsland.messageCap, "both ports cap a message the same")
    }

    /// Each mutating command records once through the registry's change log, with the sender named by the request's
    /// `from`; each runs its own port member.
    @MainActor
    func testEachMutatingCommandRecordsThroughTheChangeLogWithItsSender() async {
        Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        let port = FakePort(), log = FakeLog()
        var r = ControlRegistry()
        DCHControl.register(&r, port: port)
        r.changeLog = log
        for n in Self.mutating {
            let reply = await Self.call(r, n, from: "perf-1")
            XCTAssertTrue(reply.ok, "\(n): \(reply)")
        }
        XCTAssertEqual(port.calls, ["new", "stop", "restart", "say", "interrupt", "rename", "model", "effort", "pin", "unpin"])
        XCTAssertEqual(log.records.map(\.command), Self.mutating)
        XCTAssertEqual(log.records.map(\.sender), Array(repeating: "Perf", count: 10))
        XCTAssertEqual(log.records.last?.summary, "did unpin")
        // #2738 r2: new and stop are awaited (runAsync) and still record once; sessions.new's undo reaches the log.
        XCTAssertEqual(log.records.map(\.undoable), [true] + Array(repeating: false, count: 9))
        // An unknown sender is recorded as nil; a read records nothing.
        let say = await Self.call(r, "sessions.say", from: "nobody")
        XCTAssertEqual(say, ControlReply(ok: true, result: .string("say"), error: nil))
        XCTAssertTrue(log.records.last?.sender == nil)
        for n in ["sessions.history", "sessions.prompt"] {
            let reply = await Self.call(r, n, n == "sessions.history" ? [:] : nil, from: "perf-1")
            XCTAssertTrue(reply.ok, "\(n): \(reply)")
        }
        XCTAssertEqual(log.records.count, 11, "reads record nothing")
    }

    /// The off switch refuses each mutating command before its port member runs; the reads still answer.
    @MainActor
    func testTheOffSwitchRefusesEachMutatingCommand() async {
        Preferences.agentControlEnabled = false
        defer { Preferences.defaults.removeObject(forKey: Preferences.agentControlKey) }
        let port = FakePort(), log = FakeLog()
        var r = ControlRegistry()
        DCHControl.register(&r, port: port)
        r.changeLog = log
        for n in Self.mutating {
            let reply = await Self.call(r, n)
            XCTAssertEqual(reply, .failure(r.offMessage), n)
        }
        XCTAssertEqual(port.calls, [], "nothing ran")
        XCTAssertEqual(log.records.count, 0)
        let history = await Self.call(r, "sessions.history", [:])
        XCTAssertTrue(history.ok, "a read is not a change")
        let standard = await ControlRegistry.standard().reply(to: try! JSONEncoder().encode(ControlRequest(cmd: "sessions.stop", args: ["name": .string("api")])))
        XCTAssertEqual(standard, .failure(ControlChanges.offError), "Prosper's wire text")
    }

    // MARK: The engine's port

    /// A fake dch at `<tmp>/dch`: logs its argv to `<tmp>/dch.argv`; `--say` answers ok, or dch's draft skip for the
    /// text "draft"; `-k` and `--spawn` exit 0; `-m` exits 0, or 1 with dch's "no session" line for the alias "fail".
    /// `hold`: `-k`, `--spawn` and `-m` first wait (up to 3 s, polling) for the file `<tmp>/dch.go<verb>`, which the row
    /// writes from main; when it never comes the fake appends the verb to `<tmp>/dch.late` and goes on.
    private func fakeDch(hold: Bool = false) throws -> URL {
        let d = tempDir()
        let script = d.appendingPathComponent("dch")
        let wait = hold ? """
        if [ "$1" = -k ] || [ "$1" = --spawn ] || [ "$1" = -m ]; then
          i=0
          while [ ! -e "$0.go$1" ]; do
            i=$((i+1)); if [ $i -gt 60 ]; then printf '%s\\n' "$1" >> "$0.late"; break; fi; /bin/sleep 0.05
          done
        fi
        """ : ""
        try """
        #!/bin/sh
        printf '%s\\n' "$@" >> "$0.argv"
        \(wait)
        if [ "$1" = --say ]; then
          if [ "$5" = draft ]; then printf '{"result":"skipped","reason":"draft"}\\n'; else printf '{"result":"ok"}\\n'; fi
        fi
        if [ "$1" = -m ] && [ "$3" = fail ]; then printf 'no session: %s\\n' "$2" >&2; exit 1; fi
        exit 0
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    private func argv(_ script: URL) -> [String] {
        ((try? String(contentsOf: URL(fileURLWithPath: script.path + ".argv"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    private func session(_ name: String, _ state: AgentState, alias: String = "") -> AgentSession {
        AgentSession(key: AgentSessionKey(dir: Self.dir, name: name), alias: alias, activity: 0, state: state, agents: 0)
    }

    private func host() -> EngineHost {
        let d = tempDir()
        return EngineHost(storageRoot: d, tools: ToolLocator.located(resources: d, bundle: d, extensions: nil),
                          defaults: scratchDefaults("engine-control-sessions"), log: ProsperEngineLog())
    }

    /// A started engine listing `sessions` (closures only) and a registry over a state that carries its feed and a
    /// SessionActions over `script`.
    private func started(_ sessions: [AgentSession], script: URL) async throws -> (Engine, ControlRegistry) {
        let e = Engine(host: host(), components: [.dch], dchSeams: .host,
                       makePoller: { AgentIslandPoller(dirs: { [Self.dir] }, list: { _, _ in sessions }, listOnly: { true }) })
        try await e.start()
        let published = await e.sessionFeed
        let feed = try XCTUnwrap(published)
        let state = EngineControlState()
        state.publish(feed, stops: 0, dch: script.path,
                      actions: SessionActions(backend: DchBackend(path: script.path), dir: Self.dir))
        var r = ControlRegistry()
        DCHControl.register(&r, port: EngineDCHControlPort(state: state))
        let deadline = Date().addingTimeInterval(10)
        func listed() async -> Int {
            guard case .object(let o)? = await Self.call(r, "sessions.list", [:]).result, case .array(let rows)? = o["sessions"] else { return 0 }
            return rows.count
        }
        while await listed() < sessions.count, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return (e, r)
    }

    /// The engine port's say goes over SessionActions' backend: `dch --say NAME --json -- TEXT`, ok is
    /// {delivered: true}; dch's skip is the error naming its reason; a working session is refused before any run.
    func testTheEnginePortSaysOverItsSessionActionsBackend() async throws {
        Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        let script = try fakeDch()
        let (e, r) = try await started([session("api", .idle, alias: "API"), session("busy", .working)], script: script)
        let ok = await Self.call(r, "sessions.say", ["name": .string("api"), "text": .string("  go on  ")])
        XCTAssertEqual(ok, ControlReply(ok: true, result: .object(["delivered": .bool(true)]), error: nil))
        XCTAssertEqual(argv(script), ["--say", "api", "--json", "--", "go on"])
        let draft = await Self.call(r, "sessions.say", ["name": .string("api"), "text": .string("draft")])
        XCTAssertEqual(draft, .failure("API: not delivered: dch didn't send it (draft)"))
        let before = argv(script).count
        let busy = await Self.call(r, "sessions.say", ["name": .string("busy"), "text": .string("hi")])
        XCTAssertFalse(busy.ok)
        let slash = await Self.call(r, "sessions.say", ["name": .string("api"), "text": .string("/clear")])
        XCTAssertEqual(slash, .failure("a message cannot start with / or !: slash commands and shell mode stay with the person"))
        XCTAssertEqual(argv(script).count, before, "a refusal runs no dch")
        await e.stop()
    }

    /// stop runs `dch -k NAME` through SessionActions; restart, interrupt and history refuse by name ("not in the engine
    /// yet"); new refuses the form's extras and starts a named session; prompt answers a session that waits on nothing.
    func testTheEnginePortsLifecycleCommands() async throws {
        Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        let script = try fakeDch()
        let (e, r) = try await started([session("api", .idle), session("run", .working)], script: script)
        let stop = await Self.call(r, "sessions.stop", ["name": .string("api")])
        XCTAssertEqual(stop, ControlReply(ok: true, result: .string("api"), error: nil))
        XCTAssertEqual(argv(script).first, "-k")
        for (cmd, args) in [("sessions.restart", ["name": ControlJSON.string("api")]), ("sessions.interrupt", ["name": .string("run")]),
                            ("sessions.history", [:])] {
            let reply = await Self.call(r, cmd, args)
            XCTAssertTrue(reply.error?.hasPrefix("\(cmd) is not in the engine yet") == true, "\(cmd): \(reply)")
        }
        let prompted = await Self.call(r, "sessions.new", ["agent": .string("claude"), "name": .string("web"), "prompt": .string("hi")])
        XCTAssertTrue(prompted.error?.contains("is not in the engine yet") == true, "\(prompted)")
        let taken = await Self.call(r, "sessions.new", ["agent": .string("claude"), "name": .string("api")])
        XCTAssertEqual(taken, .failure("a live session is named api already"))
        let far = await Self.call(r, "sessions.new", ["agent": .string("claude"), "name": .string("mini:api"), "cwd": .string(tempDir().path)])
        XCTAssertEqual(far, .failure("Use ASCII letters, digits, . _ and - only"), "#3304")
        XCTAssertFalse(argv(script).contains("--spawn"), "\(argv(script))")
        let made = await Self.call(r, "sessions.new", ["agent": .string("claude"), "name": .string("web"), "cwd": .string(tempDir().path)])
        XCTAssertEqual(made, ControlReply(ok: true, result: .string("web"), error: nil))
        XCTAssertTrue(argv(script).contains("--spawn") && argv(script).contains("web"), "\(argv(script))")
        let prompt = await Self.call(r, "sessions.prompt", ["name": .string("api")])
        XCTAssertEqual(prompt.result, .object(["name": .string("api"), "state": .string(session("api", .idle).state.label),
                                               "waiting": .bool(false), "reading": .bool(false)]))
        await e.stop()
    }

    /// #2738 r2 (review F1): the engine port's stop and new run dch off main. The fake dch holds `-k` and `--spawn` until
    /// this row writes their go file on main once dch runs, so main must be free while dch runs: were dch on main, the
    /// write would wait until the fake gave up and wrote dch.late. Both still reply and record once; new's undo is in
    /// the log and runs `dch -k web`.
    func testTheEnginePortsStopAndNewRunDchOffMain() async throws {
        Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        let script = try fakeDch(hold: true)
        let (e, r0) = try await started([session("api", .idle, alias: "Old")], script: script)
        var r = r0
        let log = await FakeLog()
        r.changeLog = log
        let runs: [(cmd: String, args: [String: ControlJSON], verb: String, result: String)] = [
            ("sessions.rename", ["name": .string("api"), "to": .string("API two")], "-m", "api"),   // #2758
            ("sessions.stop", ["name": .string("api")], "-k", "api"),
            ("sessions.new", ["agent": .string("claude"), "name": .string("web"), "cwd": .string(tempDir().path)], "--spawn", "web"),
        ]
        for run in runs {
            let registry = r
            let (cmd, args) = (run.cmd, run.args)
            let reply = Task { await Self.call(registry, cmd, args) }
            let deadline = Date().addingTimeInterval(10)
            while !argv(script).contains(run.verb), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
            let go = URL(fileURLWithPath: script.path + ".go" + run.verb)
            try await MainActor.run { try Data().write(to: go) }   // waits for main: blocked while dch runs on main
            let answer = await reply.value
            XCTAssertEqual(answer, ControlReply(ok: true, result: .string(run.result), error: nil), run.cmd)
            XCTAssertFalse(FileManager.default.fileExists(atPath: script.path + ".late"), "\(run.cmd): dch ran on main")
        }
        let records = await MainActor.run { log.records.map { "\($0.command) \($0.undoable)" } }
        XCTAssertEqual(records, ["sessions.rename true", "sessions.stop false", "sessions.new true"],
                       "recorded once each; rename's and sessions.new's undo reach the log")
        XCTAssertEqual(Array(argv(script).prefix(3)), ["-m", "api", "API two"])
        await MainActor.run { log.undos.last?() }
        let undone = Date().addingTimeInterval(10)
        while Array(argv(script).suffix(2)) != ["-k", "web"], Date() < undone { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(Array(argv(script).suffix(2)), ["-k", "web"], "undo stops the new session")
        // #2758: rename's undo puts the alias before back (`dch -m api Old`), off main: the row lets its -m go.
        try Data().write(to: URL(fileURLWithPath: script.path + ".go-m"))
        await MainActor.run { log.undos.first?() }
        while Array(argv(script).suffix(3)) != ["-m", "api", "Old"], Date() < undone { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(Array(argv(script).suffix(3)), ["-m", "api", "Old"], "undo renames back")
        // #2876: dch fails now: each undo says so to the log that ran it, once dch has answered.
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: script)
        let refused = await Refused()
        await MainActor.run { for undo in log.undos { ControlChange.runUndo(undo) { refused.count += 1 } } }
        let answered = Date().addingTimeInterval(10)
        while await refused.count < 2, Date() < answered { try await Task.sleep(nanoseconds: 20_000_000) }
        let count = await refused.count
        XCTAssertEqual(count, 2)
        await e.stop()
    }

    /// #2758: the engine port's rename runs `dch -m NAME TITLE` over its backend (dch's refusal is the error); a name
    /// dch would read as a flag, a hidden character, a title over the cap and the title it has already are refused
    /// before any dch run; model and effort refuse by name once the session is found (ProsperDCH has no call for them);
    /// history pin and unpin refuse by name (the History store is Prosper's).
    func testTheEnginePortsEditCommands() async throws {
        Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        let script = try fakeDch()
        let (e, r) = try await started([session("api", .idle, alias: "API"), session("-x", .idle)], script: script)
        let ok = await Self.call(r, "sessions.rename", ["name": .string("api"), "to": .string("  Front  ")])
        XCTAssertEqual(ok, ControlReply(ok: true, result: .string("api"), error: nil))
        XCTAssertEqual(argv(script), ["-m", "api", "Front"])
        let failed = await Self.call(r, "sessions.rename", ["name": .string("api"), "to": .string("fail")])
        XCTAssertEqual(failed, .failure("Couldn't rename api: no session: api"))
        let before = argv(script).count
        let refusals: [(String, String)] = [
            ("-x", "Front"), ("api", "a\tb"), ("api", String(repeating: "x", count: 600)), ("api", "API"),
        ]
        for (name, to) in refusals {
            let reply = await Self.call(r, "sessions.rename", ["name": .string(name), "to": .string(to)])
            XCTAssertFalse(reply.ok, "\(name) to \(to.prefix(20))")
        }
        let flag = await Self.call(r, "sessions.rename", ["name": .string("-x"), "to": .string("Front")])
        XCTAssertTrue(flag.error?.contains("dch would read its name as a flag") == true, "\(flag)")
        XCTAssertEqual(argv(script).count, before, "a refusal runs no dch")
        for (cmd, args) in [("sessions.model", ["name": ControlJSON.string("api"), "model": .string("opus")]),
                            ("sessions.effort", ["name": .string("api"), "effort": .string("high")]),
                            ("history.pin", ["id": .string("r1")]), ("history.unpin", ["id": .string("r1")])] {
            let reply = await Self.call(r, cmd, args)
            XCTAssertTrue(reply.error?.hasPrefix("\(cmd) is not in the engine yet") == true, "\(cmd): \(reply)")
        }
        let unknown = await Self.call(r, "sessions.model", ["name": .string("nope"), "model": .string("opus")])
        XCTAssertEqual(unknown, .failure("no live session named nope (sessions.list lists them)"), "the session is checked first")
        XCTAssertEqual(argv(script).count, before, "model, effort and the pins run no dch")
        await e.stop()
    }

    /// QA q1865 n1: the engine port's sessions.new refuses a relative cwd and an absolute one that is no folder (never
    /// made), naming it, before any dch run.
    func testTheEnginePortsNewRefusesARelativeOrMissingCwd() async throws {
        Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        let script = try fakeDch()
        let (e, r) = try await started([session("api", .idle)], script: script)
        let missing = tempDir().appendingPathComponent("never-made").path
        for cwd in [".", missing] {   // "." is a folder wherever the runner stands: only its relativeness refuses it
            let reply = await Self.call(r, "sessions.new", ["agent": .string("claude"), "name": .string("web"), "cwd": .string(cwd)])
            XCTAssertFalse(reply.ok, cwd)
            XCTAssertTrue(reply.error?.contains("cwd \(cwd) is not an existing folder") == true, "\(cwd): \(reply)")
        }
        XCTAssertFalse(argv(script).contains("--spawn"), "no dch run")
        await e.stop()
    }

    /// The engine publishes its SessionActions with the feed and drops them on stop(); before start() the session
    /// commands answer "dch is not started".
    func testTheEnginePublishesItsActionsWithTheFeed() async throws {
        Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
        let e = Engine(host: host(), components: [.dch], dchSeams: .host,
                       makePoller: { AgentIslandPoller(dirs: { [Self.dir] }, list: { _, _ in [] }, listOnly: { true }) })
        var r = ControlRegistry()
        e.registerControlCommands(into: &r)
        for n in DCHControlSessions.names {
            let reply = await Self.call(r, n, n == "sessions.history" ? [:] : nil)
            XCTAssertEqual(reply, .failure("dch is not started"), n)
        }
        XCTAssertTrue(e.controlState.actions == nil)
        try await e.start()
        XCTAssertTrue(e.controlState.actions != nil, "published with the feed")
        await e.stop()
        XCTAssertTrue(e.controlState.actions == nil, "dropped on stop()")
    }

    /// The engine's reading of a `--say` reply: its last JSON line with a result.
    func testSayAnswerReadsDchsLastResultLine() throws {
        XCTAssertEqual(try DCHControlSessions.sayAnswer(Data("noise\n{\"result\":\"ok\"}\n".utf8), title: "API"), .object(["delivered": .bool(true)]))
        XCTAssertThrowsError(try DCHControlSessions.sayAnswer(Data(#"{"result":"failed","reason":"not_submitted"}"#.utf8), title: "API"))
        XCTAssertEqual(try DCHControlSessions.sayAnswer(nil, title: "API"),
                       .object(["delivered": .string("unknown"), "note": .string(DCHControlSessions.unknownNote)]))
        XCTAssertEqual(try DCHControlSessions.sayAnswer(Data("plain\n".utf8), title: "API"),
                       .object(["delivered": .string("unknown"), "note": .string(DCHControlSessions.unknownNote)]))
        XCTAssertEqual(DCHControlSessions.harness("shell", shell: "/bin/bash"), ["/bin/bash"])
        XCTAssertEqual(DCHControlSessions.harness("shell", shell: "bash"), ["/bin/zsh"], "only an absolute shell path")
        XCTAssertEqual(DCHControlSessions.harness("codex", shell: nil), ["codex"])
    }

    // MARK: Guards

    /// No file under PA:Control registers a name DCHControlSessions owns, and DCHControlSessions.swift defines each;
    /// standard() registers each once (the duplicate-name assert passed to get here).
    @MainActor
    func testNoAppControlFileRegistersASessionCommandName() throws {
        let folder = Self.appDir.appendingPathComponent("Sources/ProsperApp/Control", isDirectory: true)
        let files = EngineTargetTests.swiftFiles(under: folder)
        XCTAssertTrue(files.count > 10, "the folder was read")
        var found: [String] = []
        for f in files {
            let text = try String(contentsOf: folder.appendingPathComponent(f), encoding: .utf8)
            for n in DCHControlSessions.names where text.contains("name: \"\(n)\"") { found.append("\(f): \(n)") }
        }
        XCTAssertEqual(found, [])
        let engine = try String(contentsOf: Self.appDir.appendingPathComponent("Sources/ProsperEngine/Control/DCHControlSessions.swift"), encoding: .utf8)
        for n in DCHControlSessions.names { XCTAssertTrue(engine.contains("name: \"\(n)\""), "DCHControlSessions defines \(n)") }
        let r = ControlRegistry.standard()
        for n in DCHControlSessions.names { XCTAssertTrue(r.commands[n] != nil, n) }
    }
}
