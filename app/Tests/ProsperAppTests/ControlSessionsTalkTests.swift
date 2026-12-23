import Foundation
import ProsperControl
import ProsperEngine
@testable import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1839: sessions.say / sessions.interrupt / sessions.prompt. Every row runs on seams: the island store is a test
/// store (AgentWindowD1Tests' fakes), the controller's human-click path is a recorder that runs the window's driver on a
/// fake IO, the screen read is a recorder, the notice goes to a recorder. No dch, no window, no real controller.
final class ControlSessionsTalkTests: XCTestCase {
    let base = AgentWindowD1Tests()

    /// A fake dch for the driver: the screen, the status before and after the say or Esc, and what was sent.
    final class FakeDch: @unchecked Sendable {
        let lock = NSLock()
        var screen = "> "
        var status = "idle"
        var after = "working"
        var said: [String] = []
        var keys: [[String]] = []
        /// dch --say --json's answer.
        var reply = #"{"result":"ok"}"#

        var io: AgentPromptIO {
            AgentPromptIO(read: { _ in self.lock.withLock { self.screen } }, status: { _ in self.lock.withLock { self.status } },
                          send: { _, _ in },
                          keys: { _, k in self.lock.withLock { self.keys.append(k); self.status = self.after } },
                          say: { _, t in
                              self.lock.withLock { self.said.append(t); self.status = self.after }
                              return self.lock.withLock { self.reply }
                          })
        }
    }

    var acted: [String] = []
    var outcomes: [AgentWindowOutcome] = []
    var reads: [AgentSessionKey] = []
    var pendingRead: (@MainActor @Sendable (String) -> Void)?
    var notices: [String] = []
    /// What the human-click path answers: false = held (nothing runs).
    var free = true

    @MainActor
    func withSeams(_ store: AgentIslandStore?, dch: FakeDch = FakeDch(), _ body: (ControlChanges) async throws -> Void) async rethrows {
        let saved = (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow,
                     ControlSessionsTalk.act, ControlSessionsTalk.read, ControlSessionsTalk.bound, ControlSessionsTalk.sleep,
                     ControlSessionsTalk.liveRecords)
        defer {
            (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow) = (saved.0, saved.1, saved.2)
            (ControlSessionsTalk.act, ControlSessionsTalk.read) = (saved.3, saved.4)
            (ControlSessionsTalk.bound, ControlSessionsTalk.sleep, ControlSessionsTalk.liveRecords) = (saved.5, saved.6, saved.7)
        }
        ControlSessionsTalk.liveRecords = { { _ in [] } }
        // #1875: a lost outcome ends a row in seconds (the default sleep is cancelled once an outcome lands).
        ControlSessionsTalk.bound = 2
        ControlSessions.model = { nil }
        ControlSessions.islandStore = { store }
        ControlSessions.showWindow = { nil }
        acted = []; outcomes = []; reads = []; pendingRead = nil; notices = []; free = true
        let io = dch.io
        ControlSessionsTalk.act = { s, run, done in
            self.acted.append(s.name)
            guard self.free else { return false }
            let r = run(io)
            self.outcomes.append(r)
            done(r)
            return true
        }
        ControlSessionsTalk.read = { key, done in self.reads.append(key); self.pendingRead = done }
        let changes = ControlChanges()
        changes.present = { text, _, _ in self.notices.append(text.text) }
        try await body(changes)
    }

    func args(_ d: [String: String]) -> [String: ControlJSON] { d.mapValues { .string($0) } }

    @MainActor
    func refused<T>(_ expr: @autoclosure () throws -> T, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expr(), file: file, line: line) {
            XCTAssertEqual(($0 as? ControlError)?.message, message, file: file, line: line)
        }
    }

    /// `refused` for an awaited call (an autoclosure cannot await).
    @MainActor
    func refusedAsync<T>(_ expr: () async throws -> T, _ message: String, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await expr()
            XCTFail("no error, expected: \(message)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? ControlError)?.message, message, file: file, line: line)
        }
    }

    func object(_ j: ControlJSON) -> [String: ControlJSON] {
        guard case .object(let o) = j else { return [:] }
        return o
    }

    static let permission = [String(repeating: "─", count: 90), " Bash command", "", "   rm -rf .build", "",
                             " Do you want to proceed?", " ❯ 1. Yes", "   2. No"].joined(separator: "\n")

    // MARK: - text

    /// Agent text is outside text: a control character other than LF and tab, or a text past the composer's cap, is
    /// refused whole; blank is refused; the rest is trimmed as the composer sends it.
    @MainActor
    func testSayTextRefusesControlCharactersAndLongText() throws {
        for bad in ["go\r", "go\u{1B}[201~rm", "go\u{7F}", "go\u{85}", "go\u{00}"] {
            refused(try ControlSessionsTalk.text(["text": .string(bad)]),
                    "text has a control or hidden character: only line breaks (LF) and tabs are allowed")
        }
        for bad in ["a\u{202E}b", "a\u{200B}b", "a\u{2028}b", "\u{2003}/x"] {
            refused(try ControlSessionsTalk.text(["text": .string(bad)]),
                    "text has a control or hidden character: only line breaks (LF) and tabs are allowed")
        }
        for bad in ["/x", "  /x", "\n/x", "\t!x", "!x"] {
            refused(try ControlSessionsTalk.text(["text": .string(bad)]),
                    "a message cannot start with / or !: slash commands and shell mode stay with the person")
        }
        XCTAssertEqual(try ControlSessionsTalk.text(["text": .string("see /tmp/x")]), "see /tmp/x")
        XCTAssertEqual(try ControlSessionsTalk.text(["text": .string("hi!")]), "hi!")
        refused(try ControlSessionsTalk.text(["text": .string(String(repeating: "a", count: ControlSessionsTalk.maxBytes + 1))]),
                "text is longer than \(ControlSessionsTalk.maxBytes) bytes")
        XCTAssertEqual(try ControlSessionsTalk.text(["text": .string(String(repeating: "a", count: ControlSessionsTalk.maxBytes))]).count,
                       ControlSessionsTalk.maxBytes, "the cap itself is allowed")
        refused(try ControlSessionsTalk.text(["text": .string(" \n\t ")]), "argument 'text' is empty")
        XCTAssertEqual(try ControlSessionsTalk.text(["text": .string("  fix the build\n\tthen test \n")]), "fix the build\n\tthen test")
    }

    // MARK: - sessions.say

    /// The composer's send through the human-click path: the driver's say with the text, confirmed by Claude starting
    /// work; #1875: the reply waits for that outcome and says delivered; the change names the session, no undo.
    @MainActor
    func testSayRunsTheDriversSendOnTheHumanPath() async throws {
        let st = base.store([base.session("api", .idle, alias: "API")])
        let dch = FakeDch()
        try await withSeams(st, dch: dch) { changes in
            let c = try await ControlSessionsTalk.say(args(["name": "api", "text": "run the tests"]), changes: changes)
            XCTAssertEqual(acted, ["api"])
            XCTAssertEqual(dch.said, ["run the tests"])
            XCTAssertEqual(outcomes, [.done])
            XCTAssertEqual(c.result, .object(["delivered": .bool(true)]))
            XCTAssertEqual(c.summary, "API: run the tests", "the notice names the session")
            XCTAssertEqual(c.verb, "sent")
            XCTAssertTrue(c.undo == nil, "no inverse")
            XCTAssertEqual(notices, [], "a sent message adds no failure notice")
        }
    }

    /// #1994: sessions.say on a Codex session (its own record an interactive Codex, no Claude) skips Claude's screen
    /// check: a "❯ 1." caret row in Codex's output goes to --say. The same screen on a Claude session is refused.
    @MainActor
    func testSayToACodexSessionLeavesTheScreenToDch() async throws {
        let st = base.store([base.session("api", .idle, alias: "API"), base.session("api-qa", .idle, alias: "QA")])
        let dch = FakeDch()
        dch.screen = AgentWindowInteractionTests.codexScreen
        var rec = DchHistoryRecord(key: AgentSessionKey(dir: "/tmp/dch-test", name: "api"))
        rec.argv = ["codex"]
        let live = [rec]
        try await withSeams(st, dch: dch) { changes in
            ControlSessionsTalk.liveRecords = { { _ in live } }
            let c = try await ControlSessionsTalk.say(args(["name": "api", "text": "go on"]), changes: changes)
            XCTAssertEqual(c.result, .object(["delivered": .bool(true)]))
            XCTAssertEqual(dch.said, ["go on"])
            dch.status = "idle"
            await refusedAsync({ try await ControlSessionsTalk.say(self.args(["name": "api-qa", "text": "go on"]), changes: changes) },
                               "QA: not delivered: \(AgentWindowText.promptShown)")
            XCTAssertEqual(dch.said, ["go on"], "nothing typed into the Claude session")
        }
    }

    /// #1996: sessions.say on a row whose list says "codex" (a Codex typed at the shell prompt: no Codex record) skips
    /// Claude's screen check and never reads the record.
    @MainActor
    func testSayTakesTheListsAgentAndReadsNoRecord() async throws {
        final class Count: @unchecked Sendable { let lock = NSLock(); var n = 0 }
        var s = base.session("api", .idle, alias: "API")
        s.agent = "codex"
        let st = base.store([s]), dch = FakeDch(), count = Count()
        dch.screen = AgentWindowInteractionTests.codexScreen
        try await withSeams(st, dch: dch) { changes in
            ControlSessionsTalk.liveRecords = { { _ in count.lock.withLock { count.n += 1 }; return [] } }
            let c = try await ControlSessionsTalk.say(args(["name": "api", "text": "go on"]), changes: changes)
            XCTAssertEqual(c.result, .object(["delivered": .bool(true)]))
            XCTAssertEqual(dch.said, ["go on"])
            XCTAssertEqual(count.lock.withLock { count.n }, 0, "the list said: no record read")
        }
    }

    /// #1875: the outcome lands after say awaits (the real path hands it back on main later): the reply waits for it.
    @MainActor
    func testSayWaitsForAnOutcomeThatLandsLater() async throws {
        let st = base.store([base.session("api", .idle, alias: "API")])
        try await withSeams(st) { changes in
            ControlSessionsTalk.sleep = { _ in try? await Task.sleep(nanoseconds: 60_000_000_000) }
            ControlSessionsTalk.act = { _, _, done in Task { @MainActor in done(.done) }; return true }
            let c = try await ControlSessionsTalk.say(args(["name": "api", "text": "go on"]), changes: changes)
            XCTAssertEqual(c.result, .object(["delivered": .bool(true)]))
        }
    }

    /// A failure the driver finds (here a prompt on screen) is an error naming the session, and still a notice.
    @MainActor
    func testSayFailureLaterIsANoticeNamingTheSession() async throws {
        let st = base.store([base.session("api", .done, alias: "API")])
        let dch = FakeDch()
        dch.screen = Self.permission
        try await withSeams(st, dch: dch) { changes in
            do {
                _ = try await ControlSessionsTalk.say(args(["name": "api", "text": "go on"]), changes: changes)
                XCTFail("a prompt on screen is not delivered")
            } catch let e as ControlError {
                XCTAssertTrue(e.message.hasPrefix("API: not delivered: "), e.message)
            }
            XCTAssertEqual(dch.said, [], "nothing typed over a prompt")
            XCTAssertEqual(notices.count, 1)
            XCTAssertEqual(notices.last?.hasPrefix("Message to API failed\n"), true, "\(notices)")
        }
    }

    /// #1875 (session-tokens, 2026-11-22): dch --say skips over a composer that already holds a draft; the ctl reply
    /// was ok and nothing showed. Now the reply is an error naming the draft.
    @MainActor
    func testSayOverADraftThrowsTheReason() async throws {
        let st = base.store([base.session("api", .idle, alias: "API")])
        let dch = FakeDch()
        dch.reply = #"{"result":"skipped","reason":"draft"}"#
        await withSeams(st, dch: dch) { changes in
            await refusedAsync({ try await ControlSessionsTalk.say(self.args(["name": "api", "text": "(end of note)"]), changes: changes) },
                               "API: not delivered: \(AgentWindowText.draft)")
            XCTAssertEqual(outcomes, [.failed(AgentWindowText.draft)])
            XCTAssertEqual(notices, ["Message to API failed\n\(AgentWindowText.draft)"], "the UI notice stays")
        }
    }

    /// The failure reason is outside text too: a hidden character in it is dropped from the error and the notice.
    @MainActor
    func testSayFailureReasonIsCleaned() async throws {
        let st = base.store([base.session("api", .done, alias: "API")])
        await withSeams(st) { changes in
            ControlSessionsTalk.act = { s, _, done in done(.failed("no\u{202E}pe")); return true }
            await refusedAsync({ try await ControlSessionsTalk.say(self.args(["name": "api", "text": "go on"]), changes: changes) },
                               "API: not delivered: nope")
            XCTAssertEqual(notices, ["Message to API failed\nnope"])
        }
    }

    /// #1875: no outcome within the bound is not an error: {"delivered": "unknown", note}.
    @MainActor
    func testSayWithoutOutcomeInTimeIsUnknown() async throws {
        let st = base.store([base.session("api", .idle, alias: "API")])
        try await withSeams(st) { changes in
            ControlSessionsTalk.sleep = { _ in }
            ControlSessionsTalk.act = { _, _, _ in true }
            let c = try await ControlSessionsTalk.say(args(["name": "api", "text": "go on"]), changes: changes)
            XCTAssertEqual(c.result, .object(["delivered": .string("unknown"), "note": .string(ControlSessionsTalk.unknownNote)]))
        }
    }

    /// Blocked, working, a row lock, Claude not in front, a held session and an unknown name are errors; none but the
    /// held one reaches the human-click path, and nothing is typed.
    @MainActor
    func testSayRefusalsTypeNothing() async throws {
        var away = base.session("away", .idle)
        away.claudeForeground = false
        let st = base.store([base.session("ask", .blocked), base.session("busy", .working), base.session("api", .idle), away])
        st.actions[AgentSessionKey(dir: "/tmp/dch-test", name: "api")] = AgentIsland.restartingText
        let dch = FakeDch()
        await withSeams(st, dch: dch) { changes in
            @MainActor func say(_ name: String) async throws { _ = try await ControlSessionsTalk.say(args(["name": name, "text": "hi"]), changes: changes) }
            await refusedAsync({ try await say("ask") }, AgentWindowText.blocked)
            await refusedAsync({ try await say("busy") }, AgentWindowText.working)
            await refusedAsync({ try await say("api") }, AgentWindowControls.lockPlaceholder(AgentIsland.restartingText))
            await refusedAsync({ try await say("away") }, AgentWindowText.notForeground)
            await refusedAsync({ try await say("nope") }, "no live session named nope (sessions.list lists them)")
            XCTAssertEqual(acted, [])
            st.actions = [:]
            free = false
            await refusedAsync({ try await say("api") }, AgentWindowText.busy)
            XCTAssertEqual(acted, ["api"])
            XCTAssertEqual(dch.said, [])
        }
        await withSeams(nil) { changes in
            await refusedAsync({ try await ControlSessionsTalk.say(self.args(["name": "api", "text": "hi"]), changes: changes) },
                               ControlSessions.islandOff)
        }
    }

    /// #2785: the code a refused say or interrupt carries, for the same causes as sessions.model's.
    @MainActor
    func code(_ expr: () async throws -> Void) async -> String?? {
        do { try await expr(); return .none } catch { return .some((error as? ControlError)?.code) }
    }

    /// #2785: say and interrupt give sessions.model's codes: a relaunching row (Claude not in front, or not known yet)
    /// is relaunching, not not_in_front; another running text busy; Claude not in front not_in_front; working and
    /// blocked their own; a held session busy. Texts as before, and nothing is typed.
    @MainActor
    func testSayAndInterruptCarryTheRefusalsCode() async throws {
        var off = base.session("off", .idle)
        off.claudeForeground = false
        var away = base.session("away", .idle)
        away.claudeForeground = false
        var running = base.session("run", .working)
        running.claudeForeground = false
        let st = base.store([off, away, running, base.session("unknown", .idle), base.session("ask", .blocked),
                             base.session("busy", .working), base.session("api", .idle)])
        let key = { (n: String) in AgentSessionKey(dir: "/tmp/dch-test", name: n) }
        st.actions[key("off")] = "Relaunching\u{2026}"
        st.actions[key("unknown")] = AgentIsland.resumingText
        st.actions[key("run")] = AgentIsland.restartingText
        st.actions[key("api")] = AgentIsland.stoppingText
        let dch = FakeDch()
        await withSeams(st, dch: dch) { changes in
            @MainActor func say(_ name: String) async throws { _ = try await ControlSessionsTalk.say(args(["name": name, "text": "hi"]), changes: changes) }
            @MainActor func interrupt(_ name: String) async throws { _ = try ControlSessionsTalk.interrupt(args(["name": name]), changes: changes) }
            let offCode = await code { try await say("off") }
            XCTAssertEqual(offCode, .some("relaunching"))
            let unknownCode = await code { try await say("unknown") }
            XCTAssertEqual(unknownCode, .some("relaunching"))
            await refusedAsync({ try await say("off") }, "Relaunching: wait for it to finish")
            let runCode = await code { try await interrupt("run") }
            XCTAssertEqual(runCode, .some("relaunching"))
            await refusedAsync({ try await interrupt("run") }, "Restarting: wait for it to finish")
            let apiCode = await code { try await say("api") }
            XCTAssertEqual(apiCode, .some("busy"))
            let awayCode = await code { try await say("away") }
            XCTAssertEqual(awayCode, .some("not_in_front"))
            let askCode = await code { try await say("ask") }
            XCTAssertEqual(askCode, .some("blocked"))
            let busyCode = await code { try await say("busy") }
            XCTAssertEqual(busyCode, .some("working"))
            let idleCode = await code { try await interrupt("api") }
            XCTAssertEqual(idleCode, .some(nil), "interrupt's not-working refusal has no code")
            XCTAssertEqual(acted, [], "refused before the human-click path")
            st.actions = [:]
            free = false
            let heldCode = await code { try await say("api") }
            XCTAssertEqual(heldCode, .some("busy"))
            XCTAssertEqual(acted, ["api"])
            XCTAssertEqual(dch.said, [])
        }
    }

    /// #2802: say to a session dch lists as relaunching and working, with no lock of Prosper's own: relaunching and a
    /// Restarting lock's text; one that never drew is blocked. Nothing is typed.
    @MainActor
    func testSayToARelaunchProsperDidNotStartIsRelaunching() async throws {
        var up = base.session("up", .working), dead = base.session("dead", .blocked)
        up.relaunch = .relaunching
        dead.relaunch = .neverDrew
        let st = base.store([up, dead])
        let dch = FakeDch()
        await withSeams(st, dch: dch) { changes in
            @MainActor func say(_ name: String) async throws { _ = try await ControlSessionsTalk.say(args(["name": name, "text": "hi"]), changes: changes) }
            let upCode = await code { try await say("up") }
            XCTAssertEqual(upCode, .some("relaunching"))
            await refusedAsync({ try await say("up") }, "Restarting: wait for it to finish")
            let deadCode = await code { try await say("dead") }
            XCTAssertEqual(deadCode, .some("blocked"))
            XCTAssertEqual(acted, [])
            XCTAssertEqual(dch.said, [])
        }
    }

    // MARK: - in-process say and prompt dismissal (#2782)

    /// The in-process say (the channel's) refuses a session that is not idle or done with the ctl say's own text, and
    /// types nothing; on an idle one it types through the human-click path and says delivered, as the ctl reply's true.
    @MainActor
    func testInProcessSayRefusesANonIdleSessionWithTheCtlText() async throws {
        let st = base.store([base.session("busy", .working), base.session("ask", .blocked), base.session("api", .idle, alias: "API")])
        let dch = FakeDch()
        try await withSeams(st, dch: dch) { changes in
            for name in ["busy", "ask"] {
                let s = try XCTUnwrap(st.sessions.first { $0.name == name })
                var ctl: String?, inProcess: String?
                do { _ = try await ControlSessionsTalk.say(args(["name": name, "text": "hi"]), changes: changes) } catch let e as ControlError { ctl = e.message }
                do { _ = try await ControlSessionsTalk.say(session: s, message: "hi", changes: changes) } catch let e as ControlError { inProcess = e.message }
                XCTAssertEqual(inProcess, name == "busy" ? AgentWindowText.working : AgentWindowText.blocked)
                XCTAssertEqual(inProcess, ctl, "the same refusal text as the ctl path")
            }
            XCTAssertEqual(acted, [], "a refusal reaches no human-click path")
            let api = try XCTUnwrap(st.sessions.first { $0.name == "api" })
            await refusedAsync({ try await ControlSessionsTalk.say(session: api, message: "/clear", changes: changes) },
                               "a message cannot start with / or !: slash commands and shell mode stay with the person")
            XCTAssertEqual(dch.said, [], "the text checks run in-process too")
            let said = try await ControlSessionsTalk.say(session: api, message: "  run the tests \n", changes: changes)
            XCTAssertEqual(said, .delivered)
            XCTAssertEqual(acted, ["api"])
            XCTAssertEqual(dch.said, ["run the tests"])
            ControlSessionsTalk.sleep = { _ in }
            ControlSessionsTalk.act = { _, _, _ in true }
            let late = try await ControlSessionsTalk.say(session: api, message: "go on", changes: changes)
            XCTAssertEqual(late, .unknown, "no outcome within the bound")
        }
    }

    /// The channel's dismissal goes through the human-click path: a row refusal or a held session sends nothing; else the
    /// driver's one Esc, its outcome handed back; no outcome within the bound is unconfirmed.
    @MainActor
    func testInProcessDismissRunsTheDriverOnTheHumanPath() async throws {
        var away = base.session("away", .blocked)
        away.claudeForeground = false
        let st = base.store([base.session("ask", .blocked), away])
        let dch = FakeDch()
        dch.screen = Self.permission
        dch.status = "blocked"
        dch.after = "idle"
        let expect = try XCTUnwrap(AgentPrompt.screen(Self.permission)?.prompt, "the dialog as the phone saw it")
        try await withSeams(st, dch: dch) { changes in
            let ask = try XCTUnwrap(st.sessions.first { $0.name == "ask" })
            let gone = try XCTUnwrap(st.sessions.first { $0.name == "away" })
            await refusedAsync({ try await ControlSessionsTalk.dismissPrompt(session: gone, expect: expect) }, AgentWindowText.notForeground)
            XCTAssertEqual(acted, [])
            free = false
            await refusedAsync({ try await ControlSessionsTalk.dismissPrompt(session: ask, expect: expect) }, AgentWindowText.busy)
            XCTAssertEqual(dch.keys, [], "a held session gets no key")
            free = true
            let wrong = try await ControlSessionsTalk.dismissPrompt(session: ask, expect: AgentPrompt(question: "Other?", context: [], options: []))
            XCTAssertEqual(wrong, .wrongPrompt)
            XCTAssertEqual(dch.keys, [])
            let d = try await ControlSessionsTalk.dismissPrompt(session: ask, expect: expect)
            XCTAssertEqual(d, .dismissed)
            XCTAssertEqual(dch.keys, [["esc"]])
            XCTAssertEqual(notices, [], "no failure notice from the channel's dismissal")
            ControlSessionsTalk.sleep = { _ in }
            ControlSessionsTalk.act = { _, _, _ in true }
            let late = try await ControlSessionsTalk.dismissPrompt(session: ask, expect: expect)
            XCTAssertEqual(late, .unconfirmed)
        }
    }

    /// #2809: the newest list is asked right before the driver runs, whatever the caller's row says: a startup question
    /// there refuses (the click path is not reached, no key); none there is dismissed as before.
    @MainActor
    func testInProcessDismissNeverSendsEscOntoAStartupQuestion() async throws {
        let expect = try XCTUnwrap(AgentPrompt.screen(Self.permission)?.prompt)
        let words: [(DchListRow.Prompt, String)] = [
            (.trust, "Claude asks \"Trust this folder?\" and waits for your answer on the Mac."),
            (.modelSwitch, "Claude asks \"Switch model?\" and waits for your answer on the Mac."),
            (.resumeSummary, "Claude asks \"Resume from summary?\" and waits for your answer on the Mac."),
            (.unknown, "Claude shows a menu that waits for your answer on the Mac."),
        ]
        for (word, detail) in words {
            let older = base.session("ask", .blocked)
            var named = older
            named.prompt = word
            let other = base.session("other", .blocked)
            let dch = FakeDch()
            dch.screen = Self.permission
            dch.status = "blocked"
            dch.after = "idle"
            let st = base.store([other, named])
            try await withSeams(st, dch: dch) { _ in
                await refusedAsync({ try await ControlSessionsTalk.dismissPrompt(session: older, expect: expect) }, detail)
                st.sessions = [other]
                await refusedAsync({ try await ControlSessionsTalk.dismissPrompt(session: named, expect: expect) }, detail)
                XCTAssertEqual(acted, [], "the click path is not reached")
                XCTAssertEqual(dch.keys, [], "no key")
                st.sessions = [other, older]
                let d = try await ControlSessionsTalk.dismissPrompt(session: named, expect: expect)
                XCTAssertEqual(d, .dismissed, "the newest list names no question")
                XCTAssertEqual(dch.keys, [["esc"]])
            }
        }
    }

    /// #2809: the channel over the live dismissal: the word comes up after the prompt is read and posted, before the Esc.
    /// The receipt has the question's detail and no key goes out; with no word the same run sends its one Esc and types.
    @MainActor
    func testChannelStartupQuestionBetweenTheReadAndTheEscSendsNoKey() async throws {
        let expect = try XCTUnwrap(AgentPrompt.screen(Self.permission)?.prompt)
        let rows: [(DchListRow.Prompt?, String?)] = [
            (.trust, "Claude asks \"Trust this folder?\" and waits for your answer on the Mac."),
            (.modelSwitch, "Claude asks \"Switch model?\" and waits for your answer on the Mac."),
            (.resumeSummary, "Claude asks \"Resume from summary?\" and waits for your answer on the Mac."),
            (.unknown, "Claude shows a menu that waits for your answer on the Mac."), (nil, nil),
        ]
        for (word, detail) in rows {
            let ask = base.session("ask", .blocked), st = base.store([ask])
            let dch = FakeDch()
            dch.screen = Self.permission
            dch.status = "blocked"
            dch.after = "idle"
            await withSeams(st, dch: dch) { _ in
                let live = ChannelDelivery.Env.live
                var env = live
                env.prompt = { _ in .prompt(expect) }
                env.dismiss = { s, p in
                    st.sessions = [ask].map { var n = $0; n.prompt = word; return n }
                    return try await live.dismiss(s, p)
                }
                env.say = { _, text, _ in dch.said.append(text); return .delivered }
                env.interrupt = { _, _ in XCTFail("no interrupt") }
                env.waitIdle = { _, _ in
                    st.sessions = [self.base.session("ask", .idle)]
                    return .reached
                }
                env.sleep = { _ in }
                let sink = ChannelDeliveryTests.Sink(), d = ChannelDelivery(env: env)
                d.accept(ChannelMessage(id: "m_1", seq: 1, kind: "send", clientID: "c", createdAt: 1_800_000_000, text: "hello",
                                        session: "ask", setDefault: false, originTS: 1_800_000_000), sink: sink)
                await d.settled()
                XCTAssertEqual(sink.posts.map(\.kind), ["prompt", "receipt"])
                XCTAssertEqual(sink.receipts.last?["status"] as? String, detail == nil ? "delivered" : "not_delivered")
                XCTAssertEqual(sink.receipts.last?["reason"] as? String, detail == nil ? nil : "prompt_dismiss_failed")
                XCTAssertEqual(sink.receipts.last?["detail"] as? String, detail)
                XCTAssertEqual(dch.keys, detail == nil ? [["esc"]] : [])
                XCTAssertEqual(dch.said.count, detail == nil ? 1 : 0)
            }
        }
    }

    /// #2810: the channel over the live dismissal, dch naming no question: Claude Code's own menu is posted, no key goes
    /// out and the receipt says why; the same menu with one of the two hints gets its one Esc and the message is typed.
    @MainActor
    func testChannelLeavesAConfirmMenuToThePerson() async throws {
        let rows: [(String, Bool)] = [("enter to confirm · esc to cancel", true), ("Enter to confirm · Esc to cancel", true),
                                      ("Enter to confirm · Tab to amend · Esc to cancel", true), ("Esc to cancel · Tab to amend", false)]
        for (footer, left) in rows {
            let ask = base.session("ask", .blocked), st = base.store([ask])
            let dch = FakeDch()
            dch.screen = AgentWindowDriverDismissTests.menu(footer)
            dch.status = "blocked"
            dch.after = "idle"
            let expect = try XCTUnwrap(AgentPrompt.screen(dch.screen)?.prompt, footer)
            await withSeams(st, dch: dch) { _ in
                var env = ChannelDelivery.Env.live
                env.prompt = { _ in .prompt(expect) }
                env.say = { _, text, _ in dch.said.append(text); return .delivered }
                env.interrupt = { _, _ in XCTFail("no interrupt") }
                env.waitIdle = { _, _ in
                    st.sessions = [self.base.session("ask", .idle)]
                    return .reached
                }
                env.sleep = { _ in }
                let sink = ChannelDeliveryTests.Sink(), d = ChannelDelivery(env: env)
                d.accept(ChannelMessage(id: "m_1", seq: 1, kind: "send", clientID: "c", createdAt: 1_800_000_000, text: "hello",
                                        session: "ask", setDefault: false, originTS: 1_800_000_000), sink: sink)
                await d.settled()
                XCTAssertEqual(sink.posts.map(\.kind), ["prompt", "receipt"], footer)
                XCTAssertEqual(sink.posts.first?.body["question"] as? String, "How do you want to resume?")
                XCTAssertEqual(sink.receipts.last?["status"] as? String, left ? "not_delivered" : "delivered", footer)
                XCTAssertEqual(sink.receipts.last?["reason"] as? String, left ? "prompt_dismiss_failed" : nil, footer)
                XCTAssertEqual(sink.receipts.last?["detail"] as? String,
                               left ? "Claude shows a menu that waits for your answer on the Mac." : nil, footer)
                XCTAssertEqual(dch.keys, left ? [] : [["esc"]], footer)
                XCTAssertEqual(dch.said.count, left ? 0 : 1, footer)
            }
        }
    }

    // MARK: - sessions.interrupt

    /// Esc only while the list says working, through the driver (which presses it only with no prompt on screen).
    @MainActor
    func testInterruptPressesEscOnlyWhileWorking() async throws {
        let st = base.store([base.session("api", .working), base.session("idle", .idle), base.session("ask", .blocked)])
        let dch = FakeDch()
        dch.status = "working"
        dch.after = "idle"
        try await withSeams(st, dch: dch) { changes in
            refused(try ControlSessionsTalk.interrupt(args(["name": "idle"]), changes: changes), AgentWindowText.notWorking)
            refused(try ControlSessionsTalk.interrupt(args(["name": "ask"]), changes: changes), AgentWindowText.notWorking)
            XCTAssertEqual(acted, [])
            let c = try ControlSessionsTalk.interrupt(args(["name": "api"]), changes: changes)
            XCTAssertEqual(acted, ["api"])
            XCTAssertEqual(dch.keys, [["esc"]])
            XCTAssertEqual(outcomes, [.done])
            XCTAssertEqual(c.verb, "interrupted")
            XCTAssertTrue(c.undo == nil, "no inverse")
        }
    }

    /// #2029: the refusals name the target's agent: a Codex row (the list's `agent`) says Codex, a Claude row keeps
    /// today's words, for say (list busy, and dch busy after an idle list) and for interrupt (list not working, and dch
    /// not working after a working list). Red at base: all four Codex lines say "Claude".
    @MainActor
    func testBusyRefusalsNameCodexOnACodexTarget() async throws {
        func row(_ name: String, _ state: AgentState, codex: Bool) -> AgentSession {
            var s = base.session(name, state)
            s.agent = codex ? "codex" : "claude"
            return s
        }
        let st = base.store([row("cx-busy", .working, codex: true), row("cl-busy", .working, codex: false),
                             row("cx-idle", .idle, codex: true), row("cl-idle", .idle, codex: false),
                             row("cx-late", .idle, codex: true), row("cl-late", .idle, codex: false)])
        let working = "Codex is working. Send when it's done, or interrupt it"
        let notWorking = "Codex isn't working, so there's nothing to interrupt"
        let dch = FakeDch()
        try await withSeams(st, dch: dch) { changes in
            @MainActor func say(_ name: String) async throws { _ = try await ControlSessionsTalk.say(args(["name": name, "text": "hi"]), changes: changes) }
            await refusedAsync({ try await say("cx-busy") }, working)
            await refusedAsync({ try await say("cl-busy") }, AgentWindowText.working)
            refused(try ControlSessionsTalk.interrupt(args(["name": "cx-idle"]), changes: changes), notWorking)
            refused(try ControlSessionsTalk.interrupt(args(["name": "cl-idle"]), changes: changes), AgentWindowText.notWorking)
            XCTAssertEqual(acted, [])
            // The list said idle, dch says working: the driver's refusal reaches the caller in the same words.
            dch.status = "working"
            await refusedAsync({ try await say("cx-late") }, "cx-late: not delivered: " + working)
            dch.status = "working"
            await refusedAsync({ try await say("cl-late") }, "cl-late: not delivered: " + AgentWindowText.working)
        }
        let late = base.store([row("cx", .working, codex: true), row("cl", .working, codex: false)])
        try await withSeams(late, dch: FakeDch()) { changes in
            // The list said working, dch says idle: the driver's refusal is the failure notice.
            for name in ["cx", "cl"] {
                let dch = FakeDch()
                dch.status = "idle"
                ControlSessionsTalk.act = { _, run, done in done(run(dch.io)); return true }
                _ = try ControlSessionsTalk.interrupt(args(["name": name]), changes: changes)
            }
            XCTAssertEqual(notices, ["Interrupt to cx failed\n" + notWorking,
                                     "Interrupt to cl failed\n" + AgentWindowText.notWorking])
        }
    }

    // MARK: - sessions.prompt

    /// Not blocked: not waiting, no read. Blocked with the island's card: its question and options, no read. Blocked
    /// without one: one read starts (none more while it runs), the reply says reading; once it lands the question is
    /// there; a changed activity reads again.
    @MainActor
    func testPromptReadsTheCardOrOneScreenRead() async throws {
        let dir = "/tmp/dch-test-\(UUID().uuidString)"
        let st = base.store([base.session("api", .idle, dir: dir), base.session("ask", .blocked, dir: dir),
                             base.session("card", .blocked, dir: dir)])
        let p = try XCTUnwrap(AgentPrompt.screen(Self.permission)?.prompt)
        st.cards[AgentSessionKey(dir: dir, name: "card")] = .prompt(p)
        try await withSeams(st) { _ in
            let idle = object(try ControlSessionsTalk.prompt(args(["name": "api"])))
            XCTAssertEqual(idle["waiting"], .bool(false))
            XCTAssertTrue(idle["question"] == nil)
            let card = object(try ControlSessionsTalk.prompt(args(["name": "card"])))
            XCTAssertEqual(card["question"], .string("Do you want to proceed?"))
            guard case .array(let options)? = card["options"] else { return XCTFail("options: \(card)") }
            XCTAssertEqual(options.count, 2)
            XCTAssertEqual(object(options.last ?? .null)["label"], .string("No"))
            XCTAssertEqual(reads, [], "a card needs no read")

            let first = object(try ControlSessionsTalk.prompt(args(["name": "ask"])))
            XCTAssertEqual(first["reading"], .bool(true))
            XCTAssertTrue(first["question"] == nil)
            _ = try ControlSessionsTalk.prompt(args(["name": "ask"]))
            XCTAssertEqual(reads.count, 1, "one read at a time")
            pendingRead?(Self.permission)
            let landed = object(try ControlSessionsTalk.prompt(args(["name": "ask"])))
            XCTAssertEqual(landed["reading"], .bool(false))
            XCTAssertEqual(landed["question"], .string("Do you want to proceed?"))
            XCTAssertEqual(landed["hidden"], .bool(false))
            XCTAssertEqual(reads.count, 1)

            let moved = base.session("ask", .blocked, ago: 5, dir: dir)
            st.sessions = [moved]
            XCTAssertEqual(object(try ControlSessionsTalk.prompt(args(["name": "ask"])))["reading"], .bool(true), "new activity: read again")
            XCTAssertEqual(reads.count, 2)
            pendingRead?("")
        }
    }

    /// Screen text in a reply is outside text: a bidi override in the question is dropped and flagged as hidden.
    @MainActor
    func testPromptStripsHiddenCharacters() async throws {
        let dir = "/tmp/dch-test-\(UUID().uuidString)"
        let st = base.store([base.session("ask", .blocked, dir: dir)])
        try await withSeams(st) { _ in
            _ = try ControlSessionsTalk.prompt(args(["name": "ask"]))
            pendingRead?(Self.permission.replacingOccurrences(of: "Do you want", with: "Do\u{202E} you want"))
            let r = object(try ControlSessionsTalk.prompt(args(["name": "ask"])))
            XCTAssertEqual(r["question"], .string("Do you want to proceed?"))
            XCTAssertEqual(r["hidden"], .bool(true))
        }
    }

    // MARK: - registry

    /// say and interrupt are changes (refused while the switch is off); prompt is a read with no answer verb.
    @MainActor
    func testRegistryDeclaresTwoChangesAndOneRead() {
        var r = ControlRegistry()
        DCHControl.register(&r, port: AppDCHControlPort())   // #2738: the talk commands are DCHControlSessions'
        XCTAssertEqual(r.commands.keys.filter { ["sessions.interrupt", "sessions.prompt", "sessions.say"].contains($0) }.sorted(),
                       ["sessions.interrupt", "sessions.prompt", "sessions.say"])
        XCTAssertEqual(r.commands["sessions.say"]?.mutates, true)
        XCTAssertEqual(r.commands["sessions.interrupt"]?.mutates, true)
        XCTAssertEqual(r.commands["sessions.prompt"]?.mutates, false)
        XCTAssertEqual(r.commands["sessions.say"]?.args["text"]?.required, true)
        XCTAssertTrue(r.commands["sessions.say"]?.runAsync != nil, "#1875: say is awaited for its outcome")
    }

    /// #1877 (QA R1875 q1): through reply(to:), say's hand-written record line logs the change once, with its notice.
    @MainActor
    func testSayThroughTheRegistryRecordsTheChange() async {
        let st = base.store([base.session("api", .idle, alias: "API")])
        await withSeams(st) { changes in
            Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
            var r = ControlRegistry()
            DCHControl.register(&r, port: AppDCHControlPort())   // #2738: the talk commands are DCHControlSessions'
            r.changes = changes
            let registry = r
            let reply = await registry.reply(to: Data(#"{"cmd":"sessions.say","args":{"name":"api","text":"go on"}}"#.utf8))
            XCTAssertEqual(reply, ControlReply(ok: true, result: .object(["delivered": .bool(true)]), error: nil))
            XCTAssertEqual(changes.entries.map(\.command), ["sessions.say"], "recorded once")
            XCTAssertEqual(changes.entries.last?.summary, "API: go on")
            XCTAssertEqual(notices, ["Message to API sent\nby an agent\ngo on"], "the change's notice, no failure notice")
        }
    }

    /// #2047: say from a known session (the client's DCH_SESSION): the notice names the sender and the target and holds
    /// the whole message (300 characters); the log entry carries the sender.
    @MainActor
    func testSayFromAKnownSessionNamesSenderAndTargetWithTheWholeMessage() async {
        let st = base.store([base.session("api", .idle, alias: "API"), base.session("perf-1", .idle, alias: "Perf")])
        await withSeams(st) { changes in
            Preferences.defaults.removeObject(forKey: Preferences.agentControlKey)
            var r = ControlRegistry()
            DCHControl.register(&r, port: AppDCHControlPort())   // #2738: the talk commands are DCHControlSessions'
            r.changes = changes
            let registry = r
            let message = (0..<30).map { _ in "word word " }.joined().trimmingCharacters(in: .whitespaces)
            let line = #"{"cmd":"sessions.say","args":{"name":"api","text":"\#(message)"},"from":"perf-1"}"#
            let reply = await registry.reply(to: Data(line.utf8))
            XCTAssertTrue(reply.ok, "\(reply)")
            XCTAssertEqual(notices, ["Message to API sent\nby session Perf\n" + message])
            XCTAssertEqual(changes.entries.last?.sender, "Perf")
        }
    }
}
