import Foundation
import ProsperControl
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #1842: sessions.rename / sessions.model / sessions.effort on the seams: no dch, no window shown, no terminal typed into.
final class ControlSessionsEditTests: XCTestCase {
    let base = AgentWindowD1Tests()

    func args(_ d: [String: String]) -> [String: ControlJSON] { d.mapValues { .string($0) } }

    @MainActor
    func refused<T>(_ expr: @autoclosure () throws -> T, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expr(), file: file, line: line) {
            XCTAssertEqual(($0 as? ControlError)?.message, message, file: file, line: line)
        }
    }

    /// The Control seams swapped for the body and put back: the window's model, its show path (never reached), the edit seams.
    @MainActor
    func withSeams(_ m: AgentWindowModel?, store: AgentIslandStore? = nil,
                   rename: @escaping @MainActor (AgentSession, String) -> Bool = { _, _ in true },
                   switchTo: @escaping @MainActor (AgentWindowModel, AgentModelSwitch.Command, AgentSession) -> String? = { _, _, _ in nil },
                   _ body: () throws -> Void) rethrows {
        let saved = (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow,
                     ControlSessionsEdit.rename, ControlSessionsEdit.switchTo)
        defer { (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showWindow,
                 ControlSessionsEdit.rename, ControlSessionsEdit.switchTo) = saved }
        ControlSessions.model = { m }
        ControlSessions.islandStore = { store }
        ControlSessions.showWindow = { nil }
        ControlSessionsEdit.rename = rename
        ControlSessionsEdit.switchTo = switchTo
        try body()
    }

    func claude(_ name: String, _ state: AgentState, alias: String = "", model: String? = nil, effort: String? = nil,
                foreground: Bool? = true) -> AgentSession {
        var s = base.session(name, state, alias: alias)
        s.claudeForeground = foreground
        s.model = model
        s.effort = effort
        return s
    }

    // MARK: - sessions.rename

    /// By name or title; the alias before is what undo sends; no window needed (the island's store alone).
    @MainActor
    func testRenameSendsTheNewTitleAndUndoPutsTheOldOneBack() throws {
        let st = base.store([base.session("api", .idle, alias: "API"), base.session("web", .working)])
        var calls: [String] = []
        try withSeams(nil, store: st, rename: { calls.append("\($0.name)=\($1)"); return true }) {
            let c = try ControlSessionsEdit.renameSession(args(["name": "api", "to": "  Billing  "]))
            XCTAssertEqual(calls, ["api=Billing"], "trimmed, one line")
            XCTAssertEqual(c.verb, "renamed to Billing")
            XCTAssertEqual(c.result, .string("api"))
            XCTAssertEqual(c.summary, "API to Billing")
            c.undo?()
            XCTAssertEqual(calls, ["api=Billing", "api=API"])
            let byTitle = try ControlSessionsEdit.renameSession(args(["name": "WEB", "to": "site"]))
            XCTAssertEqual(calls.last, "web=site")
            byTitle.undo?()
            XCTAssertEqual(calls.last, "web=", "no alias before: cleared")
            ControlSessionsEdit.rename = { _, _ in false }
            XCTAssertFalse(LoggedUndo(byTitle).run(), "dch did not take it")
            st.sessions = []
            ControlSessionsEdit.rename = { _, _ in true }
            XCTAssertFalse(LoggedUndo(byTitle).run(), "the session is gone")
        }
    }

    /// A title is one line of outside text: a control character (ESC, tab, LF) or an unseen scalar is refused whole and
    /// the rename seam is never called; a title may start with / or !.
    @MainActor
    func testRenameRefusesControlAndHiddenCharacters() throws {
        let st = base.store([base.session("api", .idle)])
        var calls: [String] = []
        try withSeams(nil, store: st, rename: { calls.append("\($0.name)=\($1)"); return true }) {
            for bad in ["\u{1B}[2J", "a\u{202E}b", "a\tb", "a\nb", "a\u{200B}b"] {
                refused(try ControlSessionsEdit.renameSession(args(["name": "api", "to": bad])), "to has a control or hidden character")
            }
            XCTAssertEqual(calls, [], "refused whole: nothing renamed")
            _ = try ControlSessionsEdit.renameSession(args(["name": "api", "to": "api 2"]))
            _ = try ControlSessionsEdit.renameSession(args(["name": "api", "to": "/api"]))
            XCTAssertEqual(calls, ["api=api 2", "api=/api"])
        }
    }

    @MainActor
    func testRenameRefusesUnchangedUnknownBusyAndOff() throws {
        let st = base.store([base.session("api", .idle, alias: "API")])
        try withSeams(nil, store: st, rename: { _, _ in false }) {
            refused(try ControlSessionsEdit.renameSession(args(["name": "api", "to": "API"])), "API is already named API")
            refused(try ControlSessionsEdit.renameSession(args(["name": "api", "to": "x"])),
                    "API can't be renamed now: dch is unavailable or the session is busy")
            refused(try ControlSessionsEdit.renameSession(args(["name": "nope", "to": "x"])),
                    "no live session named nope (sessions.list lists them)")
            refused(try ControlSessionsEdit.renameSession(args(["name": "api", "to": "  "])), "argument 'to' is empty")
            st.actions[AgentSessionKey(dir: "/tmp/dch-test", name: "api")] = AgentIsland.renameBusyText
            refused(try ControlSessionsEdit.renameSession(args(["name": "api", "to": "x"])), AgentIsland.renameBusyText)
        }
        try withSeams(nil, store: nil) {
            refused(try ControlSessionsEdit.renameSession(args(["name": "api", "to": "x"])), ControlSessions.islandOff)
        }
    }

    // MARK: - sessions.model / sessions.effort

    @MainActor
    func testModelAndEffortSwitchAndUndoGoBackToTheValueBefore() throws {
        let st = base.store([claude("api", .idle, model: "claude-opus-4-1", effort: "high"), claude("web", .done)])
        let m = base.windowModel(st)
        defer { m.close() }
        var calls: [String] = []
        try withSeams(m, switchTo: { _, c, s in calls.append("\(s.name) \(c.text)"); return nil }) {
            let model = try ControlSessionsEdit.switchSession(args(["name": "api", "model": "sonnet"]), model: true)
            XCTAssertEqual(calls, ["api /model sonnet"])
            XCTAssertEqual(model.verb, "switched to model sonnet")
            XCTAssertEqual(model.result, .string("sonnet"))
            model.undo?()
            XCTAssertEqual(calls.last, "api /model opus")
            let effort = try ControlSessionsEdit.switchSession(args(["name": "api", "effort": "low"]), model: false)
            XCTAssertEqual(calls.last, "api /effort low")
            XCTAssertTrue(LoggedUndo(effort).run())
            XCTAssertEqual(calls.last, "api /effort high")
            let take = ControlSessionsEdit.switchTo
            ControlSessionsEdit.switchTo = { _, _, _ in "busy" }
            XCTAssertFalse(LoggedUndo(effort).run())
            ControlSessionsEdit.switchTo = take
            let unknown = try ControlSessionsEdit.switchSession(args(["name": "web", "effort": "max"]), model: false)
            XCTAssertTrue(unknown.undo == nil, "the row never showed an effort: no inverse")
            XCTAssertEqual(calls.count, 5)
        }
    }

    /// Only idle or done, Claude in front; the window's own refusal is the error and nothing is reported started.
    @MainActor
    func testSwitchRefusesNotIdleNotInFrontAndTheWindowsOwnRefusal() throws {
        let st = base.store([claude("w", .working), claude("b", .blocked), claude("bg", .idle, foreground: false),
                             claude("nf", .idle, foreground: nil), claude("ok", .idle)])
        let m = base.windowModel(st)
        defer { m.close() }
        var calls = 0
        try withSeams(m, switchTo: { _, _, _ in calls += 1; return "Restarting" }) {
            refused(try ControlSessionsEdit.switchSession(args(["name": "w", "effort": "low"]), model: false), AgentModelSwitch.working)
            refused(try ControlSessionsEdit.switchSession(args(["name": "b", "model": "opus"]), model: true), AgentWindowText.blocked)
            refused(try ControlSessionsEdit.switchSession(args(["name": "bg", "model": "opus"]), model: true), AgentWindowText.notForeground)
            refused(try ControlSessionsEdit.switchSession(args(["name": "nf", "model": "opus"]), model: true), AgentWindowText.notForeground)
            XCTAssertEqual(calls, 0, "refused before the window is asked")
            refused(try ControlSessionsEdit.switchSession(args(["name": "ok", "model": "opus"]), model: true), "Restarting")
            XCTAssertEqual(calls, 1)
            refused(try ControlSessionsEdit.switchSession(args(["name": "ok", "model": "gpt"]), model: true), "unknown model gpt")
        }
    }

    /// n133: the agent's switch goes through the window's own path (dch --say, no key, no focus): no row selected, no
    /// session opened in a terminal, no window shown, nothing sent but the one command. The default seam, a fake dch.
    @MainActor
    func testTheSwitchMovesNoFocusAndTypesOnlyTheCommand() throws {
        let sw = AgentModelSwitchTests()
        let st = base.store([claude("s", .idle, model: "claude-opus-4-1")])
        let m = base.windowModel(st)
        defer { m.close() }
        var moved: [String] = []
        m.openSession = { moved.append("open \($0.name)") }
        m.onVisible = { moved.append("visible \($0)") }
        let f = AgentModelSwitchTests.Fake()
        m.interaction.controller = sw.controller(f.io)
        m.interaction.pause = { _ in }
        m.interaction.readQueue = { $0() }
        m.interaction.files = AgentModelSwitchTests.noFiles
        let selected = m.selection, real = ControlSessionsEdit.switchTo
        try withSeams(m) {
            ControlSessionsEdit.switchTo = real
            let c = try ControlSessionsEdit.switchSession(args(["name": "s", "effort": "low"]), model: false)
            XCTAssertEqual(c.verb, "switched to effort low")
            sw.until("settled") { !m.interaction.busy }
        }
        XCTAssertEqual(f.lock.withLock { f.says }, ["/effort low"], "only the command, typed by dch --say")
        XCTAssertEqual(moved, [], "no terminal opened, no window shown")
        XCTAssertEqual(m.selection, selected, "no row selected")
    }

    // MARK: - #2785: a refusal's code

    @MainActor
    func refused<T>(_ expr: @autoclosure () throws -> T, _ message: String, code: String?,
                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expr(), file: file, line: line) {
            XCTAssertEqual(($0 as? ControlError)?.message, message, file: file, line: line)
            XCTAssertEqual(($0 as? ControlError)?.code, code, file: file, line: line)
        }
    }

    static let relaunchTexts = ["Restarting\u{2026}", "Queued\u{2026}", "Relaunching\u{2026}", "Resuming\u{2026}", "Starting\u{2026}",
                                "Queued, a restart ahead was suspended\u{2026}"]
    static let busyTexts = ["Preparing\u{2026}", "Pausing\u{2026}", "Exiting\u{2026}", "Stopping\u{2026}", "Ending\u{2026}", "Sending\u{2026}",
                            "Sending first message\u{2026}"]

    /// A relaunching row has no Claude in front (false, or nil before dch says) until its new Claude is up: the row's
    /// lock is the refusal (relaunching, retry later), not not_in_front, and the window is never asked. The row lock
    /// comes before the state too: a working row under Starting is relaunching.
    @MainActor
    func testARelaunchingRowIsRelaunchingNotNotInFrontAndTheWindowIsNeverAsked() throws {
        let st = base.store([claude("off", .idle, foreground: false), claude("unknown", .idle, foreground: nil),
                             claude("busy", .working, foreground: false)])
        let key = { (n: String) in AgentSessionKey(dir: "/tmp/dch-test", name: n) }
        st.actions[key("off")] = "Relaunching\u{2026}"
        st.actions[key("unknown")] = AgentIsland.restartingText
        st.actions[key("busy")] = "Starting\u{2026}"
        let m = base.windowModel(st)
        defer { m.close() }
        var calls = 0
        try withSeams(m, switchTo: { _, _, _ in calls += 1; return nil }) {
            refused(try ControlSessionsEdit.switchSession(args(["name": "off", "model": "opus"]), model: true),
                    AgentWindowControls.lockPlaceholder("Relaunching\u{2026}"), code: "relaunching")
            refused(try ControlSessionsEdit.switchSession(args(["name": "unknown", "effort": "low"]), model: false),
                    "Restarting: wait for it to finish", code: "relaunching")
            refused(try ControlSessionsEdit.switchSession(args(["name": "busy", "model": "opus"]), model: true),
                    "Starting: wait for it to finish", code: "relaunching")
            XCTAssertEqual(calls, 0, "the window is never asked")
        }
    }

    /// #2802: a session dch lists as relaunching and working is relaunching with a Restarting lock's text, with no lock of
    /// Prosper's own; a lock still answers first, and any other pair of the two fields keeps the state's code.
    @MainActor
    func testARelaunchProsperDidNotStartIsRelaunchingForModelAndEffort() throws {
        func row(_ name: String, _ state: AgentState, _ relaunch: DchListRow.Relaunch?, foreground: Bool? = nil) -> AgentSession {
            var s = claude(name, state, foreground: foreground)
            s.relaunch = relaunch
            return s
        }
        let st = base.store([row("up", .working, .relaunching), row("locked", .working, .relaunching),
                             row("dead", .blocked, .neverDrew), row("shell", .idle, .relaunching, foreground: true)])
        st.actions[AgentSessionKey(dir: "/tmp/dch-test", name: "locked")] = "Pausing\u{2026}"
        let m = base.windowModel(st)
        defer { m.close() }
        var calls: [String] = []
        try withSeams(m, switchTo: { _, _, s in calls.append(s.name); return nil }) {
            for (key, value, isModel) in [("model", "opus", true), ("effort", "low", false)] {
                refused(try ControlSessionsEdit.switchSession(args(["name": "up", key: value]), model: isModel),
                        "Restarting: wait for it to finish", code: "relaunching")
                refused(try ControlSessionsEdit.switchSession(args(["name": "locked", key: value]), model: isModel),
                        "Pausing: wait for it to finish", code: "busy")
                refused(try ControlSessionsEdit.switchSession(args(["name": "dead", key: value]), model: isModel),
                        AgentWindowText.blocked, code: "blocked")
            }
            XCTAssertEqual(calls, [], "the window is never asked")
            _ = try ControlSessionsEdit.switchSession(args(["name": "shell", "model": "opus"]), model: true)
            XCTAssertEqual(calls, ["shell"], "relaunching alone locks nothing")
        }
    }

    /// Every running text is classified: each relaunch text is relaunching, each other one busy, through the ctl's own
    /// row check and through the window's refusal text (ControlRefusal.code(for:)). A new running text fails here until
    /// it is put in one list.
    @MainActor
    func testEveryRunningTextIsRelaunchingOrBusy() throws {
        XCTAssertEqual(Set(Self.relaunchTexts + Self.busyTexts), AgentIsland.runningTexts, "every running text is classified")
        let st = base.store([claude("api", .idle, foreground: false)])
        let m = base.windowModel(st)
        defer { m.close() }
        var calls = 0
        try withSeams(m, switchTo: { _, _, _ in calls += 1; return nil }) {
            for (texts, code) in [(Self.relaunchTexts, "relaunching"), (Self.busyTexts, "busy")] {
                for text in texts {
                    st.actions[AgentSessionKey(dir: "/tmp/dch-test", name: "api")] = text
                    refused(try ControlSessionsEdit.switchSession(args(["name": "api", "model": "opus"]), model: true),
                            AgentWindowControls.lockPlaceholder(text), code: code)
                    XCTAssertEqual(ControlRefusal.code(for: AgentWindowControls.lockPlaceholder(text)), code, text)
                }
            }
            XCTAssertEqual(calls, 0)
        }
    }

    /// working, blocked and not_in_front each carry their code with the text unchanged; the window's busy is busy, a
    /// lock the window saw is its lock's code, any other window text has no code.
    @MainActor
    func testStateNotInFrontAndWindowRefusalsCarryTheirCodes() throws {
        let st = base.store([claude("w", .working), claude("b", .blocked), claude("bg", .idle, foreground: false),
                             claude("nf", .idle, foreground: nil), claude("ok", .idle)])
        let m = base.windowModel(st)
        defer { m.close() }
        var answer: String? = nil
        try withSeams(m, switchTo: { _, _, _ in answer }) {
            refused(try ControlSessionsEdit.switchSession(args(["name": "w", "effort": "low"]), model: false),
                    "Claude is working. Switch when it's done", code: "working")
            refused(try ControlSessionsEdit.switchSession(args(["name": "b", "model": "opus"]), model: true),
                    "A prompt is waiting. Answer it first", code: "blocked")
            refused(try ControlSessionsEdit.switchSession(args(["name": "bg", "model": "opus"]), model: true),
                    AgentWindowText.notForeground, code: "not_in_front")
            refused(try ControlSessionsEdit.switchSession(args(["name": "nf", "model": "opus"]), model: true),
                    AgentWindowText.notForeground, code: "not_in_front")
            answer = AgentWindowText.busy
            refused(try ControlSessionsEdit.switchSession(args(["name": "ok", "model": "opus"]), model: true),
                    "Another answer is in flight. Try again in a moment", code: "busy")
            answer = AgentWindowControls.lockPlaceholder(AgentIsland.stoppingText)
            refused(try ControlSessionsEdit.switchSession(args(["name": "ok", "model": "opus"]), model: true),
                    "Stopping: wait for it to finish", code: "busy")
            answer = AgentWindowControls.lockPlaceholder(AgentIsland.resumingText)
            refused(try ControlSessionsEdit.switchSession(args(["name": "ok", "model": "opus"]), model: true),
                    "Resuming: wait for it to finish", code: "relaunching")
            answer = ControlSessions.islandOff
            refused(try ControlSessionsEdit.switchSession(args(["name": "ok", "model": "opus"]), model: true),
                    ControlSessions.islandOff, code: nil)
            refused(try ControlSessionsEdit.switchSession(args(["name": "ok", "model": "gpt"]), model: true), "unknown model gpt", code: nil)
        }
    }

    /// The window has one in-flight action: a switch for B while A's has not finished is busy, through the DEFAULT
    /// switchTo seam and a fake dch whose first status read waits; once A's ends, B's goes through.
    @MainActor
    func testASwitchForBWhileAsIsInFlightIsBusyAndGoesThroughAfter() throws {
        let sw = AgentModelSwitchTests()
        let st = base.store([claude("a", .idle, model: "claude-opus-4-1"), claude("b", .idle, model: "claude-opus-4-1")])
        let m = base.windowModel(st)
        defer { m.close() }
        let held = HeldDch()
        defer { held.gate.signal() }   // never leave the first action's thread waiting
        let io = held.io
        m.interaction.controller = sw.controller(io)
        m.interaction.pause = { _ in }
        m.interaction.readQueue = { $0() }
        m.interaction.files = AgentModelSwitchTests.noFiles
        let real = ControlSessionsEdit.switchTo
        try withSeams(m) {
            ControlSessionsEdit.switchTo = real
            _ = try ControlSessionsEdit.switchSession(args(["name": "a", "effort": "low"]), model: false)
            XCTAssertTrue(m.interaction.busy, "A's switch is in flight")
            refused(try ControlSessionsEdit.switchSession(args(["name": "b", "effort": "high"]), model: false),
                    AgentWindowText.busy, code: "busy")
            held.gate.signal()
            sw.until("A's switch ended") { !m.interaction.busy }
            let c = try ControlSessionsEdit.switchSession(args(["name": "b", "effort": "high"]), model: false)
            XCTAssertEqual(c.verb, "switched to effort high")
            sw.until("B's switch ended") { !m.interaction.busy }
        }
        XCTAssertEqual(held.lock.withLock { held.says }, ["/effort low", "/effort high"], "A's and then B's command, nothing between")
    }

    /// A fake dch whose first status read (the first switch's driver, off main) waits on `gate` (at most 10 s).
    final class HeldDch: @unchecked Sendable {
        let lock = NSLock(), gate = DispatchSemaphore(value: 0)
        var first = true
        var says: [String] = []
        var io: AgentPromptIO {
            AgentPromptIO(read: { _ in AgentModelSwitchTests.idle },
                          status: { _ in
                              if self.lock.withLock({ let f = self.first; self.first = false; return f }) {
                                  _ = self.gate.wait(timeout: .now() + 10)
                              }
                              return "idle"
                          },
                          send: { _, _ in XCTFail("a switch never goes through --send") },
                          keys: { _, _ in XCTFail("a switch never sends keys") },
                          say: { _, t in self.lock.withLock { self.says.append(t) }; return AgentModelSwitchTests.ok })
        }
    }

    @MainActor
    func testTheThreeCommandsAreRegisteredAsChangesWithTheListsAsEnums() throws {
        // #2758: DCHControlSessions.registerEdits registers them (with history.pin/unpin), standard() through the app's port.
        let r = ControlRegistry.standard()
        let edits = ["sessions.effort", "sessions.model", "sessions.rename"]
        XCTAssertTrue(edits.allSatisfy { r.commands[$0]?.mutates == true })
        XCTAssertEqual(r.commands["sessions.model"]?.args["model"]?.allowed, AgentModelEffort.aliases)
        XCTAssertEqual(r.commands["sessions.effort"]?.args["effort"]?.allowed, AgentModelEffort.levelOrder)
        XCTAssertThrowsError(try r.commands["sessions.effort"]?.validate(["name": .string("a"), "effort": .string("huge")]))
    }
}
