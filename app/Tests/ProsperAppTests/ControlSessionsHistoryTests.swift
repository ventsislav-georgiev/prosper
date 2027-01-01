import Foundation
import ProsperControl
import ProsperEngine
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1833: sessions.history and sessions.resume over the control channel. The window model's own fakes (AgentWindowD1Tests,
/// AgentWindowRemoteHistoryTests): no dch, no window shown, no real island controller. ControlSessions' seams are put back
/// after each row.
final class ControlSessionsHistoryTests: XCTestCase {
    let base = AgentWindowD1Tests()
    let remote = AgentWindowRemoteHistoryTests()
    /// The resume seam's calls ("<name> <noMessage>") and its answer, on self: the seam is a @MainActor closure.
    var calls: [String] = []
    var started = true
    /// #1877: the model's sayFirst seam: what it was asked ("<name>: <text>") and its last `then`, for a row to answer.
    var said: [String] = []
    var pending: (@MainActor (String?) -> Void)?

    @MainActor
    func withSeams(model: AgentWindowModel? = nil, store: AgentIslandStore? = nil,
                   _ body: () throws -> Void) rethrows {
        let saved = (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow, ControlSessions.resumeRecord)
        defer { (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow, ControlSessions.resumeRecord) = saved }
        ControlSessions.model = { model }
        ControlSessions.islandStore = { store }
        ControlSessions.showWindow = { nil }
        calls = []
        started = true
        ControlSessions.resumeRecord = { r, quiet, launch in self.calls.append((["\(r.name) \(quiet)"] + launch.args).joined(separator: " ")); return self.started }
        try body()
    }

    func args(_ d: [String: String], noMessage: Bool? = nil) -> [String: ControlJSON] {
        var a = d.mapValues { ControlJSON.string($0) }
        if let noMessage { a["noMessage"] = .bool(noMessage) }
        return a
    }

    @MainActor
    func refused<T>(_ expr: @autoclosure () throws -> T, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expr(), file: file, line: line) {
            XCTAssertEqual(($0 as? ControlError)?.message, message, file: file, line: line)
        }
    }

    func rows(_ j: ControlJSON) -> [String: [String: ControlJSON]] {
        guard case .object(let o) = j, case .array(let a)? = o["history"] else { return [:] }
        var out: [String: [String: ControlJSON]] = [:]
        for case .object(let r) in a { if case .string(let n)? = r["id"] { out[n] = r } }
        return out
    }

    /// History: api (a Claude, its name live now), web (a shell) and a record whose name dch would read as a flag.
    @MainActor
    func historyStore() -> AgentIslandStore {
        var api = base.record("api"), web = base.record("web")
        api.argv = ["claude"]
        web.argv = ["/bin/zsh"]
        web.pinned = true
        // The live session's master is 1.24.0: a master raises every gate to its own version (DchCommand.gate).
        var live = base.session("api", .idle)
        live.version = "1.24.0"
        let st = base.store([live], history: [api, web, base.record("--all")])
        // Resume's gate open (1.24.0), Resume (no message)'s closed (1.27.0).
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 26, 0])
        return st
    }

    // MARK: - sessions.history

    /// Every History record with its fields and the History menu's gates: Resume on, Resume (no message) off with its
    /// reason, a flag-shaped name off with the menu's reason; with no window the island's store alone.
    @MainActor
    func testSessionsHistoryListsRecordsWithTheMenusGates() throws {
        let st = historyStore(), m = base.windowModel(st)
        defer { m.close() }
        let quietOff = "Not run: Resume (no message) (needs dch 1.27.0)"
        try withSeams(model: m) {
            let r = rows(try ControlSessions.history())
            XCTAssertEqual(r.count, 3)
            XCTAssertEqual(r["api"]?["name"], .string("api"))
            XCTAssertEqual(r["api"]?["cwd"], .string("/Users/example/api"))
            XCTAssertEqual(r["api"]?["ended"], .number(AgentWindowD1Tests.now - 3600))
            XCTAssertEqual(r["api"]?["status"], .string(AgentIsland.endLabel("exit 0")))
            XCTAssertEqual(r["api"]?["age"], .string(AgentIsland.age(3600)))
            XCTAssertEqual(r["api"]?["pinned"], .bool(false))
            XCTAssertEqual(r["web"]?["pinned"], .bool(true))
            XCTAssertEqual(r["api"]?["host"], .null)
            XCTAssertEqual(r["api"]?["resume"], .bool(true))
            XCTAssertEqual(r["api"]?["resumeWhyNot"], .null)
            XCTAssertEqual(r["api"]?["resumeNoMessage"], .bool(false))
            XCTAssertEqual(r["api"]?["resumeNoMessageWhyNot"], .string(quietOff))
            XCTAssertEqual(r["--all"]?["resume"], .bool(false))
            XCTAssertEqual(r["--all"]?["resumeWhyNot"], .string("Not run: Resume (not available for this session)"))
            st.historyActions[AgentSessionKey(dir: "/tmp/dch-test", name: "web")] = AgentIsland.resumingText
            XCTAssertEqual(rows(try ControlSessions.history())["web"]?["action"], .string(AgentIsland.resumingText))
            st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 27, 0])
            XCTAssertEqual(rows(try ControlSessions.history())["api"]?["resumeNoMessage"], .bool(true), "the gate open: on")
        }
        try withSeams(store: st) { XCTAssertEqual(rows(try ControlSessions.history()).count, 3, "no window: the island's store") }
        try withSeams { refused(try ControlSessions.history(), ControlSessions.islandOff) }
    }

    /// #1990: a record with dch 1.173.0's "codex" lists its thread id; one without it, null.
    @MainActor
    func testSessionsHistoryListsACodexRecordsThread() throws {
        let st = historyStore(), thread = "019a0000-aaaa-bbbb-cccc-0123456789ab"
        st.history = st.history.map { r in
            var r = r
            if r.name == "web" { r.codex = DchHistoryRecord.Codex(threadID: thread, home: "/Users/example/.codex") }
            return r
        }
        try withSeams(store: st) {
            let r = rows(try ControlSessions.history())
            XCTAssertEqual(r["web"]?["codex"], .string(thread))
            XCTAssertEqual(r["api"]?["codex"], .null)
        }
    }

    // MARK: - sessions.resume (this Mac)

    /// #1992: a message on a Codex record (dch 1.173.0's "codex" thread) resumes it as Resume (no message) and goes to
    /// sayFirst with codex true; a shell record is still refused. Red at base: "a message needs a Claude Code session".
    @MainActor
    func testSessionsResumeWithAMessageTypesIntoACodexRecord() throws {
        let st = historyStore(), m = base.windowModel(st)
        defer { m.close() }
        var cx = base.record("cx")
        cx.argv = ["codex"]
        cx.codex = DchHistoryRecord.Codex(threadID: "019a0000-aaaa-bbbb-cccc-0123456789ab", home: "/Users/example/.codex")
        st.history.append(cx)
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 27, 0])
        var said: [(String, String, Bool)] = []
        m.sayFirst = { key, text, codex, _ in said.append((key.name, text, codex)) }
        try withSeams(model: m) {
            refused(try ControlSessions.resume(args(["id": "web", "message": "hi"])), "a message needs a Claude Code or Codex session")
            XCTAssertEqual(calls, [], "a shell record: nothing resumes")
            let ch = try ControlSessions.resume(args(["id": "cx", "message": "carry on"]))
            XCTAssertEqual(ch.result, .string("cx"))
            XCTAssertEqual(calls, ["cx true"], "resumed without dch's carry-on message")
            XCTAssertEqual(said.count, 1)
            XCTAssertEqual(said.last?.0, "cx")
            XCTAssertEqual(said.last?.1, "carry on")
            XCTAssertEqual(said.last?.2, true, "a Codex record: codex true")
            _ = try ControlSessions.resume(args(["id": "api", "message": "hello"]))
            XCTAssertEqual(said.last?.2, false, "a Claude record: codex false")
        }
    }

    /// The menu's gate, then the controller's resume once with the record and noMessage; a message resumes as Resume (no
    /// message) and goes after it to the name it revives as (the first prompt's sayFirst seam). Refusals run nothing; no undo.
    @MainActor
    func testSessionsResumeTakesTheMenusGateTheControllerAndTheFirstPromptPath() throws {
        let st = historyStore(), m = base.windowModel(st)
        defer { m.close() }
        var said: [String] = []
        m.sayFirst = { key, text, _, _ in said.append("\(key.name): \(text)") }
        try withSeams(model: m) {
            // #1833 r1: a message replaces dch's carry-on message: it resumes as Resume (no message), on that gate.
            refused(try ControlSessions.resume(args(["id": "api", "message": "hello"])), "Not run: Resume (no message) (needs dch 1.27.0)")
            XCTAssertEqual(calls, [], "the no-message gate off: nothing runs")
            _ = try ControlSessions.resume(args(["id": "web"]))
            XCTAssertEqual(calls, ["web false"], "no message: the plain Resume")
            refused(try ControlSessions.resume(args(["id": "web"], noMessage: true)), "Not run: Resume (no message) (needs dch 1.27.0)")
            st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 27, 0])
            let ch = try ControlSessions.resume(args(["id": "api", "message": "hello"]))
            XCTAssertEqual(calls, ["web false", "api true"], "a message resumes without dch's carry-on message")
            XCTAssertEqual(said, ["api-2: hello"], "api is live: it revives as api-2 and the message goes there")
            XCTAssertEqual(ch.result, .string("api-2"))
            XCTAssertEqual(ch.verb, "resumed")
            XCTAssertTrue(ch.undo == nil, "a resume is not reversible")
            XCTAssertTrue(ch.summary.contains("no undo"), ch.summary)
            // QA n145: the agent's message is outside text: refused whole before anything resumes or is said.
            for bad in ["/x", "!x", "a\u{202E}b"] {
                XCTAssertThrowsError(try ControlSessions.resume(args(["id": "api", "message": bad])), bad)
            }
            XCTAssertEqual(calls, ["web false", "api true"], "a refused message resumes nothing")
            XCTAssertEqual(said.count, 1, "and says nothing")
            refused(try ControlSessions.resume(args(["id": "api", "message": "hello"], noMessage: false)),
                    "message already resumes without dch's carry-on message")
            _ = try ControlSessions.resume(args(["id": "web"], noMessage: true))
            XCTAssertEqual(calls.last, "web true", "Resume (no message)")
            XCTAssertEqual(said.count, 1, "no message: nothing said")
            refused(try ControlSessions.resume(args(["id": "web", "message": "hi"])), "a message needs a Claude Code or Codex session")
            refused(try ControlSessions.resume(args(["id": "--all"])), "Not run: Resume (not available for this session)")
            refused(try ControlSessions.resume(args(["id": "nope"])), "no History record nope (sessions.history lists them)")
            XCTAssertEqual(calls.count, 3, "a refusal runs nothing")
            started = false
            refused(try ControlSessions.resume(args(["id": "api", "message": "hello"])), "api is busy: try again")
            XCTAssertEqual(said.count, 1, "nothing started: nothing said")
            started = true
            st.controlDch = nil
            calls = []
            refused(try ControlSessions.resume(args(["id": "api"])), "Not run: Resume (needs dch 1.24.0)")
            XCTAssertEqual(calls, [], "a closed gate runs nothing")
        }
    }

    // MARK: - sessions.resume (another Mac)

    /// Another Mac's record (the window's History rows with a host): listed as "host:id", resumed through resumeRemote
    /// once; a second while it runs, Resume (no message) and a message for a record that is no agent's are refused and run nothing.
    @MainActor
    func testSessionsResumeOfAnotherMacsRecordGoesThroughResumeRemote() throws {
        let verbs = AgentWindowRemoteHistoryTests.Verbs()
        let (m, _, _) = remote.model(AgentWindowRemoteHistoryTests.Lister(AgentWindowRemoteHistoryTests.fixture), verbs: verbs,
                                      lister: AgentWindowRemoteHistoryTests.Lister(AgentWindowRemoteHistoryTests.list))
        defer { m.close() }
        remote.spin { m.rows.contains { $0.host != nil } }
        try withSeams(model: m) {
            let r = rows(try ControlSessions.history())
            XCTAssertEqual(r["host-a:api"]?["host"], .string("host-a"))
            XCTAssertEqual(r["host-a:api"]?["resumeNoMessage"], .bool(false))
            XCTAssertEqual(r["old"]?["host"], .null, "this Mac's record first")
            refused(try ControlSessions.resume(args(["id": "host-a:api"], noMessage: true)),
                    "Not run: Resume (no message) (this Mac's records only)")
            refused(try ControlSessions.resume(args(["id": "host-a:api", "message": "hi"])), "a message needs a Claude Code or Codex session")   // #3354: its record names none
            XCTAssertEqual(verbs.calls.count, 0)
            XCTAssertEqual(calls, [], "another Mac's record never takes this Mac's resume")
            let ch = try ControlSessions.resume(args(["id": "host-a:api"]))
            XCTAssertEqual(verbs.calls.count, 1)
            XCTAssertEqual(verbs.calls.last?.args, ["--host", "host-a", "--revive", "api.json", "--json"])
            XCTAssertEqual(ch.result, .string("api")); XCTAssertEqual([ch.session, ch.host], ["api", "host-a"], "#3280: the notice knows the Mac")
            refused(try ControlSessions.resume(args(["id": "host-a:api"])), "api is busy: try again")
            XCTAssertEqual(verbs.calls.count, 1, "running: not run again")
            for extra in [["model": "opus"], ["effort": "high"]] {   // #2786: dch refuses both for host:name
                refused(try ControlSessions.resume(args(["id": "host-a:docs"].merging(extra) { x, _ in x })),
                        "model and effort go only to a session on this Mac: dch sends neither to another Mac with a resume")
            }
            XCTAssertEqual(verbs.calls.count, 1, "refused: nothing ran")
            verbs.answer = false
            refused(try ControlSessions.resume(args(["id": "host-a:docs"])), "Docs is busy: try again")
        }
    }

    // MARK: - Registration and the wire

    /// sessions.history a read, sessions.resume a change; noMessage is checked as a boolean before the handler.
    @MainActor
    func testRegisterSessionsAddsHistoryAndResume() async throws {
        var reg = ControlRegistry()
        ControlRegistry.registerSessions(&reg)
        DCHControl.register(&reg, port: AppDCHControlPort())   // #2738: sessions.history is DCHControlSessions'
        XCTAssertEqual(reg.commands["sessions.history"]?.mutates, false)
        XCTAssertEqual(reg.commands["sessions.resume"]?.mutates, true)
        XCTAssertTrue(reg.commands["sessions.resume"]?.runAsync != nil, "#1877: resume with a message is awaited for its outcome")
        XCTAssertEqual(reg.commands["sessions.resume"]?.args["noMessage"]?.type, "boolean")
        let registry = reg
        let bad = await registry.reply(to: Data(#"{"cmd":"sessions.resume","args":{"id":"api","noMessage":"yes"}}"#.utf8))
        XCTAssertEqual(bad, .failure("argument 'noMessage' must be boolean, got string"))
    }

    // MARK: - #1877: sessions.resume waits for its message

    /// historyStore with Resume (no message)'s gate open, the window model's sayFirst a recorder keeping `then`, the
    /// change log a fresh one; ControlSessions' and ControlSessionsTalk's seams put back after.
    @MainActor
    func withResume(_ body: (AgentWindowModel, ControlChanges) async throws -> Void) async rethrows {
        let st = historyStore(), m = base.windowModel(st)
        defer { m.close() }
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 27, 0])
        let saved = (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow, ControlSessions.resumeRecord)
        let talk = (ControlSessionsTalk.resumeBound, ControlSessionsTalk.sleep)
        defer {
            (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow, ControlSessions.resumeRecord) = saved
            (ControlSessionsTalk.resumeBound, ControlSessionsTalk.sleep) = talk
        }
        ControlSessions.model = { m }
        ControlSessions.islandStore = { nil }
        ControlSessions.showWindow = { nil }
        calls = []; said = []; pending = nil; started = true
        ControlSessions.resumeRecord = { r, quiet, launch in self.calls.append((["\(r.name) \(quiet)"] + launch.args).joined(separator: " ")); return self.started }
        // A lost outcome ends a row in seconds (the sleep is cancelled once an outcome lands).
        ControlSessionsTalk.resumeBound = 2
        m.sayFirst = { key, text, _, then in self.said.append("\(key.name): \(text)"); self.pending = then }
        let changes = ControlChanges()
        changes.present = { _, _, _ in }
        try await body(m, changes)
    }

    /// A message: the reply waits for sayFirst's outcome, here landing after resume awaits: {name, delivered: true};
    /// the resume is recorded once.
    @MainActor
    func testResumeWithAMessageWaitsForItsDelivery() async throws {
        try await withResume { _, changes in
            ControlSessionsTalk.sleep = { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) }
            let a = args(["id": "api", "message": "hello"])
            let run = Task { @MainActor in try await ControlSessionsTalk.resume(a, changes: changes) }
            var spins = 0
            while pending == nil, spins < 10_000 { spins += 1; await Task.yield() }
            XCTAssertEqual(said, ["api-2: hello"], "api is live: it revives as api-2 and the message goes there")
            pending?(nil)
            let r = try await run.value
            XCTAssertEqual(r, .object(["name": .string("api-2"), "delivered": .bool(true)]))
            XCTAssertEqual(calls, ["api true"], "resumed as Resume (no message)")
            XCTAssertEqual(changes.entries.map(\.command), ["sessions.resume"], "recorded once")
        }
    }

    /// The message not sent: an error naming the resume (it happened, and is recorded) and sayFirst's reason.
    @MainActor
    func testResumeWithAMessageNotSentThrowsNamingTheResume() async throws {
        await withResume { m, changes in
            ControlSessionsTalk.sleep = { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) }
            m.sayFirst = { key, text, _, then in self.said.append("\(key.name): \(text)"); then?(AgentWindowText.notSubmitted) }
            do {
                _ = try await ControlSessionsTalk.resume(args(["id": "api", "message": "hello"]), changes: changes)
                XCTFail("not delivered is an error")
            } catch {
                XCTAssertEqual((error as? ControlError)?.message, "api: resumed as api-2, message not delivered: \(AgentWindowText.notSubmitted)")
            }
            XCTAssertEqual(said, ["api-2: hello"])
            XCTAssertEqual(calls, ["api true"])
            XCTAssertEqual(changes.entries.map(\.command), ["sessions.resume"], "the resume ran: still recorded")
        }
    }

    /// No outcome within the bound: {name, delivered: "unknown", note}, not an error.
    @MainActor
    func testResumeWithAMessageWithoutOutcomeInTimeIsUnknown() async throws {
        try await withResume { _, changes in
            ControlSessionsTalk.sleep = { _ in }
            let r = try await ControlSessionsTalk.resume(args(["id": "api", "message": "hello"]), changes: changes)
            XCTAssertEqual(r, .object(["name": .string("api-2"), "delivered": .string("unknown"),
                                       "note": .string(ControlSessionsTalk.resumeUnknownNote)]))
            XCTAssertEqual(said.count, 1)
            XCTAssertEqual(changes.entries.count, 1)
        }
    }

    /// No message: the reply is the name as before, at once (a wait would sit out the minute-long sleep), recorded once.
    @MainActor
    func testResumeWithoutAMessageRepliesAtOnce() async throws {
        try await withResume { _, changes in
            ControlSessionsTalk.sleep = { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) }
            let r = try await ControlSessionsTalk.resume(args(["id": "web"]), changes: changes)
            XCTAssertEqual(r, .string("web"), "a wait would answer unknown")
            XCTAssertEqual(calls, ["web false"])
            XCTAssertEqual(said, [], "nothing said")
            XCTAssertEqual(changes.entries.map(\.command), ["sessions.resume"])
        }
    }

    /// Through reply(to:): the awaited resume answers on the wire and its change is logged once; a refusal logs none.
    @MainActor
    func testResumeThroughTheRegistryRecordsTheChange() async throws {
        try await withResume { _, changes in
            Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
            var reg = ControlRegistry()
            ControlRegistry.registerSessions(&reg)
            reg.changes = changes
            let registry = reg
            let ok = await registry.reply(to: Data(#"{"cmd":"sessions.resume","args":{"id":"web"}}"#.utf8))
            XCTAssertEqual(ok, ControlReply(ok: true, result: .string("web"), error: nil))
            XCTAssertEqual(changes.entries.map(\.command), ["sessions.resume"], "recorded once")
            let bad = await registry.reply(to: Data(#"{"cmd":"sessions.resume","args":{"id":"nope"}}"#.utf8))
            XCTAssertEqual(bad, .failure("no History record nope (sessions.history lists them)"))
            XCTAssertEqual(changes.entries.count, 1, "a refusal records nothing")
        }
    }

    // MARK: - #2786: a model and an effort

    private static let saved = DchHistoryRecord.Agent(kind: "claude", sessionID: "0b7c2f3e-1111-2222-3333-444455556666")

    /// Every combination, with and without dch's message and with the caller's own, reaches the controller's resume; none
    /// given is an empty launch. 1.296.0 is enough.
    @MainActor
    func testResumePassesTheModelAndEffortWithEveryKindOfMessage() throws {
        let st = historyStore(), m = base.windowModel(st)
        defer { m.close() }
        st.history[0].agent = Self.saved   // api
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 296, 0])
        m.sayFirst = { key, text, _, _ in self.said.append("\(key.name): \(text)") }
        let flags: [([String: String], String)] = [
            ([:], ""), (["model": "opus"], " --model opus"), (["effort": "high"], " --effort high"),
            (["model": "claude-opus-5-6", "effort": "max"], " --model claude-opus-5-6 --effort max"),
        ]
        try withSeams(model: m) {
            for (extra, words) in flags {
                let a = ["id": "api"].merging(extra) { x, _ in x }
                calls = []; said = []
                _ = try ControlSessions.resume(args(a))
                _ = try ControlSessions.resume(args(a, noMessage: true))
                XCTAssertEqual(said, [])
                _ = try ControlSessions.resume(args(a.merging(["message": "hello"]) { x, _ in x }))
                XCTAssertEqual(calls, ["api false" + words, "api true" + words, "api true" + words])
                XCTAssertEqual(said, ["api-2: hello"], "the message still goes")
            }
        }
    }

    /// A Codex record (by its thread, by its command), a shell, another dch and a dch shim are refused with nothing run;
    /// the same records resume without the arguments. A Claude that dch saw in a shell takes them.
    @MainActor
    func testResumeRefusesAModelOrEffortNoClaudeWouldTake() throws {
        let st = historyStore(), m = base.windowModel(st)
        defer { m.close() }
        st.history[0].agent = Self.saved   // api
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 296, 0])
        var thread = base.record("cx"), typed = base.record("cx2"), inShell = base.record("sh")
        thread.argv = ["/bin/zsh"]
        thread.codex = DchHistoryRecord.Codex(threadID: "019a0000-aaaa-bbbb-cccc-0123456789ab", home: "/Users/example/.codex")
        typed.argv = ["codex"]
        inShell.argv = ["/bin/zsh"]
        inShell.agent = Self.saved
        // A claude command dch saved no conversation of: it would start a new one and drop the flags.
        var fresh = base.record("fresh"), blank = base.record("blank")
        fresh.argv = ["claude"]
        blank.argv = ["claude"]
        blank.agent = DchHistoryRecord.Agent(kind: "claude")
        st.history += [thread, typed, inShell, fresh, blank]
        try withSeams(model: m) {
            for extra in [["model": "opus"], ["effort": "high"]] {
                @MainActor func resume(_ id: String) throws { _ = try ControlSessions.resume(args(["id": id].merging(extra) { x, _ in x })) }
                calls = []
                refused(try resume("cx"), "cx runs Codex: model and effort are Claude Code launch flags")
                refused(try resume("cx2"), "cx2 runs Codex: model and effort are Claude Code launch flags")
                for id in ["web", "fresh", "blank"] {
                    refused(try resume(id), "\(id) has no saved Claude Code conversation: model and effort are Claude Code launch flags")
                }
                st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 295, 9])
                refused(try resume("api"), "Not run: model and effort (needs dch 1.296.0, found 1.295.9)")
                st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 296, 0])
                st.shim = DchShimBackend(path: "/Users/example/shim", handshake: SessionBackendTests.info(SessionBackendTests.actionVerbs))
                refused(try resume("api"), "Not run: model and effort (not offered by the dch shim)")
                st.shim = nil
                XCTAssertEqual(calls, [], "a refusal runs nothing")
                try resume("sh")
                XCTAssertEqual(calls.count, 1, "a Claude typed into a shell takes them")
            }
            calls = []
            for id in ["cx", "cx2", "web", "fresh"] { _ = try ControlSessions.resume(args(["id": id])) }
            XCTAssertEqual(calls, ["cx false", "cx2 false", "web false", "fresh false"], "without the arguments nothing changed")
        }
    }

    /// A bad value of each kind names its argument, before the record is even looked up; 128 bytes is fine.
    @MainActor
    func testABadModelOrEffortIsRefusedByName() throws {
        let st = historyStore(), m = base.windowModel(st)
        defer { m.close() }
        st.history[0].agent = Self.saved   // api
        st.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 296, 0])
        let words = "Only A-Z a-z 0-9 ._:-[]"
        try withSeams(model: m) {
            for (bad, why) in [("", "Type a model name"), ("two words", words), ("a\u{07}b", words), ("opus\n", words), (" opus", words),
                               (String(repeating: "a", count: 129), "Too long: 128 max"), ("-x", "Cannot start with -")] {
                refused(try ControlSessions.resume(args(["id": "api", "model": bad])), "argument 'model': \(why)")
            }
            for bad in ["", "turbo", "high low", "-x"] {
                refused(try ControlSessions.resume(args(["id": "api", "effort": bad])),
                        "argument 'effort': must be one of low, medium, high, xhigh, max")
            }
            refused(try ControlSessions.resume(["id": .string("api"), "model": .number(1)]), "argument 'model' must be a string")
            XCTAssertEqual(calls, [])
            let longest = String(repeating: "a", count: 128)
            _ = try ControlSessions.resume(args(["id": "api", "model": longest]))
            XCTAssertEqual(calls, ["api false --model \(longest)"])
        }
    }
}
