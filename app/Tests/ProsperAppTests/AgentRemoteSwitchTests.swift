import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3345: Model and Effort of a session of another Mac. Fakes only: a JSON list, a recording terminal, and the other Mac's
/// dch as a table of answers; no dch, no process, no network, windows that are never shown.
@MainActor
final class AgentRemoteSwitchTests: XCTestCase {
    private typealias Lister = AgentWindowRemoteRowsTests.Lister
    private typealias Command = AgentModelSwitch.Command

    private static let far = AgentSidebar.RowID.remote(host: "studio.local", name: "api")
    private static let third = AgentSidebar.RowID.remote(host: "mini.local", name: "api")
    private static let here = AgentSidebar.RowID.live(AgentWindowRemoteRowsTests.localKey)
    private static let farKey = AgentSessionKey(dir: "@studio.local", name: "api")
    private static let idle = AgentModelSwitchTests.idle, ok = AgentModelSwitchTests.ok
    private static let host = ["--host", "studio.local"]
    private static let status = host + ["--status", "api"], read = host + ["--read", "api"]

    private static func json(_ host: String = "studio.local", _ name: String = "api", state: String? = "idle", stale: Bool = false,
                             effort: String = "high", front: String = "true") -> String {
        let said = state.map { #","state":"\#($0)""# } ?? ""
        return #"{"name":"\#(name)","alias":"","host":"\#(host)"\#(said),"stale":\#(stale),"cwd":"/Users/example/far","agent":"claude","#
            + #""model":"claude-opus-4-8","effort":"\#(effort)","claude_foreground":\#(front)}"#
    }
    private static func both(_ row: String) -> String { "[\(row),\(json("mini.local"))]" }

    /// The other Mac's dch: each verb's answers in their order, the last one again and again.
    private final class Dch: @unchecked Sendable {
        struct Call { let dch: String, args: [String], limit: TimeInterval, max: Int, main: Bool }
        private let lock = NSLock()
        private var answers: [String: [(Int32, String)]]
        private var _calls: [Call] = [], _now: TimeInterval = 1_000, _slept = 0
        /// Seconds each call takes.
        private var takes: TimeInterval = 0
        init(_ answers: [String: [(Int32, String)]]) { self.answers = answers }
        func run(_ dch: String, _ args: [String], _ limit: TimeInterval, _ max: Int) -> (status: Int32, out: Data) {
            lock.withLock {
                _calls.append(Call(dch: dch, args: args, limit: limit, max: max, main: Thread.isMainThread))
                _now += takes
                let verb = args.dropFirst(2).first ?? ""
                var left = answers[verb] ?? []
                guard let a = left.first else { return (2, Data()) }
                if left.count > 1 { left.removeFirst(); answers[verb] = left }
                return (a.0, Data(a.1.utf8))
            }
        }
        func each(takes s: TimeInterval) { lock.withLock { takes = s } }
        func sleep(_ s: TimeInterval) { lock.withLock { _now += s; _slept += 1 } }
        var now: TimeInterval { lock.withLock { _now } }
        var calls: [Call] { lock.withLock { _calls } }
        var args: [[String]] { calls.map(\.args) }
        var says: [[String]] { args.filter { $0.contains("--say") } }
    }

    private struct Rig {
        let m: AgentWindowModel, store: AgentIslandStore, lister: Lister, log: AgentWindowRemoteRowsTests.Log, dch: Dch, work: Work
        let runner: DchActionRunner
    }
    private final class Work { var waiting: [@Sendable () -> Void] = [] }

    override func setUp() async throws {
        let saved = (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        _ = ThemeStore.shared
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        addTeardownBlock { @MainActor in (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = saved }
    }

    /// `after`: the screen once the command is in.
    private static func answers(status: (Int32, String) = (0, "idle\n"), screen: (Int32, String) = (0, idle), say: (Int32, String) = (0, ok),
                                after: String = idle) -> [String: [(Int32, String)]] {
        ["--status": [status], "--read": [screen, (0, after)], "--say": [say]]
    }

    private func rig(_ row: String = AgentRemoteSwitchTests.json(),
                     _ answers: [String: [(Int32, String)]] = AgentRemoteSwitchTests.answers()) -> Rig {
        let base = AgentWindowRemoteRowsTests(), lister = Lister(Self.both(row)), dch = Dch(answers), work = Work()
        var local = base.session("api")
        (local.model, local.effort) = ("claude-opus-4-8", "high")
        let (m, store, log) = base.model(lister, sessions: [local])
        store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 310, 0])
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        let macs = XrayFarMacs(), runner = DchActionRunner(launch: { _, _, _, _, _, _ in (0, Data()) })
        macs.run = { _, path, args, limit, max in dch.run(path, args, limit, max) }
        m.farActions.macs = macs
        m.farActions.runner = runner
        m.farActions.offMain = { work.waiting.append($0) }
        m.farActions.switchClock = { dch.now }
        m.farActions.switchSleep = { dch.sleep($0) }
        return Rig(m: m, store: store, lister: lister, log: log, dch: dch, work: work, runner: runner)
    }

    private func remote(_ r: Rig, _ id: AgentSidebar.RowID = AgentRemoteSwitchTests.far) throws -> AgentSidebar.Remote {
        try XCTUnwrap(r.m.row(id)?.remote)
    }

    private func ask(_ r: Rig, _ c: Command?) throws { r.m.ask(.switchTo(try XCTUnwrap(c)), far: try remote(r)) }

    /// The waiting switch runs to its end, on a thread that is not the main one.
    private func go(_ r: Rig, line: UInt = #line) {
        guard let w = r.work.waiting.first else { return XCTFail("nothing waits", line: line) }
        r.work.waiting.removeFirst()
        let e = expectation(description: "its end")
        DispatchQueue.global().async {
            w()
            DispatchQueue.main.async { e.fulfill() }
        }
        wait(for: [e], timeout: 10)
    }

    private func list(_ r: Rig, _ row: String) {
        r.lister.answer(Self.both(row))
        r.log.clock += AgentWindowModel.remoteEvery
        r.m.refresh()
    }

    private func said(_ r: Rig) -> String? { (try? remote(r)).flatMap { r.m.farNotice($0) } }

    /// One whole switch over `answers`; what the row says after, and the commands that went out.
    private func one(_ c: Command?, _ answers: [String: [(Int32, String)]]) throws -> (text: String?, says: [[String]]) {
        let r = rig(Self.json(), answers)
        defer { r.m.close() }
        try ask(r, c)
        go(r)
        XCTAssertTrue(r.m.farActions.words[Self.farKey] == nil, "it is over")
        return (said(r), r.dch.says)
    }

    // MARK: The menus

    func testTheMenusAreTheLocalOnesButForTheMacInTheDefaultLine() throws {
        let r = rig()
        defer { r.m.close() }
        func menus(_ id: AgentSidebar.RowID) throws -> [AgentModelSwitch.Submenu] {
            AgentRowMenu.snapshot(try XCTUnwrap(r.m.row(id)), store: r.store, model: r.m).switches
        }
        let here = try menus(Self.here), there = try menus(Self.far)
        XCTAssertEqual(there.map(\.title), ["Model", "Effort"])
        XCTAssertEqual(there.map(\.items), here.map(\.items), "the items and their check marks")
        XCTAssertEqual(there.map { $0.items.filter(\.checked).map(\.title) }, [["opus"], ["high"]])
        XCTAssertEqual(here.map(\.notes), [["Also becomes your default for new sessions"],
                                           ["Also becomes your default for new sessions", "max: This session only"]], "the local lines stay")
        XCTAssertEqual(there.map(\.notes), [["Also becomes your default for new sessions on studio"],
                                            ["Also becomes your default for new sessions on studio", "max: This session only"]])
        XCTAssertTrue((here + there).allSatisfy { $0.off == nil && $0.label == $0.title })
        for (model, family) in [("claude-opus-4-8", "opus"), ("Opus 4.8", "opus"), ("claude-sonnet-5-20260101", "sonnet"), ("gpt", "gpt")] {
            XCTAssertEqual(AgentModelSwitch.family(model), family)
        }
        XCTAssertTrue(AgentModelSwitch.family(nil) == nil && AgentModelSwitch.family("") == nil)
    }

    func testBothHeadersOfAFarPaneHaveTheMenusAndAnEndedOneHasNone() throws {
        let r = rig()
        defer { r.m.close() }
        r.m.click(Self.far)
        let row = try XCTUnwrap(r.m.row(Self.far)), remote = try remote(r)
        let want = AgentRemoteActions.switches(remote, store: r.store, mac: "studio")
        XCTAssertEqual(want.count, 2, "control")
        func header(_ x: AgentSidebar.Remote, compact: Bool) -> AgentRemoteHeader {
            AgentRemoteHeader.of(r.m, row: row, remote: x, pane: r.m.layout.focused, focused: true, compact: compact)
        }
        let full = try XCTUnwrap(AgentWindowD1Tests().paneRiderFind(header(remote, compact: false).body, AgentSessionHeader.self)).menuButton
        let short = try XCTUnwrap(AgentWindowD1Tests().paneRiderFind(header(remote, compact: true).body, AgentCompactHeader.self)?.menu)
        for b in [full, short] {
            XCTAssertEqual(AgentSessionMenuButton.snapshot(nil, store: nil, ended: false, panes: b.panes, far: b.far).switches, want)
        }
        var gone = remote
        gone.ended = true
        XCTAssertEqual(header(gone, compact: false).switches, [])
        // A local header takes nothing from `far`.
        let local = try XCTUnwrap(r.store.sessions.first)
        XCTAssertEqual(AgentSessionMenuButton.snapshot(local, store: r.store, ended: false, panes: [], far: want).switches, AgentModelSwitch.menus(local))
    }

    func testWhatDchCannotReachIsOffWithTheReasonAndAClickSaysIt() throws {
        func check(_ row: String, _ id: AgentSidebar.RowID, _ why: String, dch: [Int] = [1, 310, 0], old: Bool = false,
                   line: UInt = #line) throws {
            let r = rig(row)
            defer { r.m.close() }
            r.store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: dch)
            if old { r.store.farAnswers.old = [Self.farKey] }
            let there = try XCTUnwrap(r.m.row(id), line: line), x = try XCTUnwrap(there.remote, line: line)
            let menus = AgentRowMenu.snapshot(there, store: r.store, model: r.m).switches
            XCTAssertEqual(menus.map(\.label), ["Model (\(why))", "Effort (\(why))"], line: line)
            r.m.ask(.switchTo(try XCTUnwrap(Command.model("opus"))), far: x)
            XCTAssertEqual(r.m.farNotice(x), "Not run: Model (\(why))", line: line)
            XCTAssertTrue(r.work.waiting.isEmpty && r.dch.args.isEmpty, "nothing ran", line: line)
        }
        try check(Self.json(stale: true), Self.far, "that Mac does not answer")
        try check(Self.json("studio.local", "a:b"), .remote(host: "studio.local", name: "a:b"), #"its name has ":""#)
        try check(Self.json(), Self.far, "needs dch 1.41.0", dch: [1, 40, 0])
        try check(Self.json(), Self.far, "Prosper or dch on that Mac is too old", old: true)
    }

    func testTheMenusStandInTheRowsMenuAsAnAccessibilityClientReadsIt() throws {
        let r = rig()
        defer { r.m.close() }
        let off = AXTreeSupport.axOn()
        defer { off() }
        func tree(_ menus: [AgentModelSwitch.Submenu], until name: String) -> [AXTreeNode] {
            let (win, host) = AXTreeSupport.hosted(VStack { AgentSwitchMenus(menus: menus, act: { _ in }) }.frame(width: 500, height: 200),
                                                   CGSize(width: 500, height: 200))
            defer { win.contentView = nil; win.close() }
            return AXTreeSupport.poll(host) { $0.contains { $0.named(name) } }
        }
        let on = tree(AgentRemoteActions.switches(try remote(r), store: r.store, mac: "studio"), until: "Effort")
        for n in ["Model", "Effort"] { XCTAssertTrue(on.contains { $0.named(n) && $0.enabled }, "\(n): \(on.map(\.names))") }
        list(r, Self.json(stale: true))
        let name = "Effort (that Mac does not answer)"
        let grey = tree(AgentRemoteActions.switches(try remote(r), store: r.store, mac: "studio"), until: name)
        XCTAssertTrue(grey.contains { $0.named(name) && !$0.enabled }, "\(grey.map(\.names))")
    }

    // MARK: The calls

    func testTheCallsInTheirOrderOffTheMainThreadAndWhatTheRowSays() throws {
        for c in [Command.model("sonnet"), Command.effort("max")].compactMap({ $0 }) {
            let answer = c.isModel ? "Set model to sonnet" : "Set effort level to max"
            let r = rig(Self.json(), Self.answers(after: AgentModelSwitchTests.answered(c.text, answer)))
            defer { r.m.close() }
            let rows = { r.m.sections.flatMap(\.rows) }, before = rows(), lists = r.lister.calls.count
            try ask(r, c)
            XCTAssertEqual(r.dch.args, [], "not on the click's thread")
            XCTAssertEqual(rows().map { $0.id == Self.far ? "" : $0.detail }, before.map { $0.id == Self.far ? "" : $0.detail }, "the namesakes")
            XCTAssertEqual(r.m.row(Self.far)?.detail, "Switching\u{2026}")
            go(r)
            XCTAssertEqual(r.dch.args, [Self.status, Self.read, Self.host + ["--say", "api", "--json", "--", c.text], Self.read])
            XCTAssertTrue(r.dch.calls.allSatisfy { !$0.main && $0.dch == "/opt/example/bin/dch" })
            XCTAssertEqual(r.dch.calls.map(\.limit), [10, 10, 70, 10])
            XCTAssertEqual(r.dch.calls.map(\.max), [64 << 10, 1 << 20, 64 << 10, 1 << 20])
            XCTAssertEqual(said(r), c.isModel ? "Claude Code answered: Set model to sonnet"
                : "Requested: max (from the next message). Claude Code answered: Set effort level to max")
            XCTAssertEqual(rows(), before, "nothing else of any row: the new value comes with that Mac's list")
            XCTAssertGreaterThan(r.lister.calls.count, lists, "which is asked at once")
        }
    }

    func testWhatIsSeenThereRightBeforeTypesNothing() throws {
        let dialog = "Claude has written up a plan and is ready to execute. Would you like to proceed?\n\u{276F} 1. Yes"
        let rows: [(String, [String: [(Int32, String)]], String)] = [
            ("working", Self.answers(status: (0, "working\n")), AgentModelSwitch.working),
            ("blocked", Self.answers(status: (0, "blocked\n")), AgentWindowText.blocked),
            ("no state", Self.answers(status: (1, "")), AgentWindowText.noStatus),
            ("a dialog", Self.answers(screen: (0, dialog)), AgentWindowText.promptShown),
            ("an empty screen", Self.answers(screen: (0, "")), AgentWindowText.unconfirmed),
            ("no mirror", Self.answers(screen: (3, "")), "The dch on studio can't confirm a switch. Open in terminal"),
            ("status: away", Self.answers(status: (7, "")), "Not switched: studio does not answer"),
            ("status: too slow", Self.answers(status: (-1, "")), "Not switched: studio does not answer"),
            ("status: refused", Self.answers(status: (4, "")), "Not switched: studio refused it"),
            ("status: old", Self.answers(status: (6, "")), "Not switched: Prosper or dch on studio is too old"),
            ("read: away", Self.answers(screen: (7, "")), "Not switched: studio does not answer"),
        ]
        for (what, answers, text) in rows {
            let end = try one(.model("opus"), answers)
            XCTAssertEqual(end.text, text, what)
            XCTAssertEqual(end.says, [], what)
        }
    }

    func testHowTheCommandCanEndAndItGoesOutOnce() throws {
        func result(_ r: String, _ why: String) -> String { #"{"name":"api","result":"\#(r)","reason":"\#(why)","detail":""}"# }
        let no = "Claude Code answered: Unknown model"
        let rows: [(String, String, (Int32, String), String, String)] = [
            ("an unsent text", "opus", (0, result("skipped", "draft")), Self.idle, AgentWindowText.draft),
            ("a prompt came", "opus", (0, result("skipped", "prompt")), Self.idle, AgentWindowText.blocked),
            ("no Claude", "opus", (0, result("skipped", "not_claude")), Self.idle,
             "No Claude or Codex is running in this session on studio. Open in terminal"),
            ("not run", "opus", (1, result("failed", "not_submitted")), Self.idle, AgentModelSwitch.notSubmitted),
            ("refused by Claude Code", "opus", (0, Self.ok), AgentModelSwitchTests.answered("/model opus", "Unknown model"), "Not switched. " + no),
            ("unconfirmed", "opus", (0, Self.ok), Self.idle, AgentModelSwitch.unconfirmed),
            ("the Mac went away", "opus", (7, ""), Self.idle, AgentWindowText.unconfirmed),
            ("no answer in time", "opus", (-1, ""), Self.idle, AgentWindowText.unconfirmed),
            ("refused there", "opus", (4, ""), Self.idle, "Not switched: studio refused it"),
            ("old there", "opus", (6, ""), Self.idle, "Not switched: Prosper or dch on studio is too old"),
        ]
        for (what, alias, say, after, text) in rows {
            let end = try one(.model(alias), Self.answers(say: say, after: after))
            XCTAssertEqual(end.text, text, what)
            XCTAssertEqual(end.says.count, 1, what)
        }
        let effort = try one(.effort("low"), Self.answers())
        XCTAssertEqual(effort.text, "Requested: low (from the next message)", "no answer to an effort, as here")
    }

    func testAnOldDchThereIsRememberedAsTheIslandDoes() throws {
        let r = rig(Self.json(), Self.answers(status: (6, "")))
        defer { r.m.close() }
        try ask(r, .model("opus"))
        go(r)
        XCTAssertEqual(r.store.farAnswers.old, [Self.farKey])
        XCTAssertTrue(AgentRemoteActions.switches(try remote(r), store: r.store, mac: "studio").allSatisfy { $0.off != nil })
    }

    func testTheWholeSwitchHasOneLimit() throws {
        // Slow before the command: past the limit nothing more is asked, so nothing is typed.
        let slow = rig()
        defer { slow.m.close() }
        slow.dch.each(takes: AgentRemoteSwitch.limit + 1)
        try ask(slow, .model("opus"))
        go(slow)
        XCTAssertEqual(slow.dch.args, [Self.status], "an answer after the limit")
        XCTAssertEqual(said(slow), "Not switched: studio does not answer")
        // Slow after it: the reads stop at the limit, not after their number.
        let after = rig()
        defer { after.m.close() }
        after.dch.each(takes: 10)
        try ask(after, .model("opus"))
        let start = after.dch.now
        go(after)
        XCTAssertEqual(after.dch.says.count, 1)
        XCTAssertLessThanOrEqual(after.dch.now - start, AgentRemoteSwitch.limit + 10)
        XCTAssertLessThan(after.dch.args.count, 14, "fewer than the driver's twelve reads")
        XCTAssertTrue(after.dch.calls.allSatisfy { $0.limit > 0 && $0.limit <= 70 })
        XCTAssertLessThan(after.dch.calls.last?.limit ?? 10, 10, "the last one has only what is left")
        XCTAssertEqual(said(after), AgentModelSwitch.unconfirmed)
    }

    // MARK: Before any call

    func testTheListsWordRefusesBeforeAnythingIsAsked() throws {
        let rows: [(String, String)] = [
            (Self.json(state: "working"), AgentModelSwitch.working),
            (Self.json(state: "blocked"), AgentWindowText.blocked),
            (Self.json(state: nil), AgentWindowText.noStatus),
            (Self.json(front: "false"), AgentWindowText.notForeground),
            (Self.json(front: "null"), "Not switched: that Mac does not say that Claude is in front"),
        ]
        for (row, text) in rows {
            let r = rig(row)
            defer { r.m.close() }
            try ask(r, .effort("low"))
            XCTAssertEqual(said(r), text, row)
            XCTAssertTrue(r.work.waiting.isEmpty && r.dch.args.isEmpty, row)
        }
        let done = rig(Self.json(state: "done"))
        defer { done.m.close() }
        try ask(done, .effort("low"))
        XCTAssertEqual(done.work.waiting.count, 1, "done: as idle")
    }

    func testOneActionAtATimeOnASession() throws {
        let r = rig()
        defer { r.m.close() }
        try ask(r, .model("opus"))
        try ask(r, .model("haiku"))
        XCTAssertEqual(r.work.waiting.count, 1)
        XCTAssertEqual(said(r), AgentWindowText.busy)
        XCTAssertEqual(r.m.runFar(.stop, try remote(r)), AgentIsland.stopBusyText)
        XCTAssertFalse(r.runner.start(Self.farKey, path: "/opt/example/bin/dch", args: ["--ls-json"], env: { [:] }, done: { _ in }),
                       "a Message spoken to it waits too")
        go(r)
        XCTAssertEqual(r.dch.says.map(\.last), ["/model opus"])
        XCTAssertEqual(said(r), AgentModelSwitch.unconfirmed, "the busy word went with it")
        let ended = expectation(description: "its hold is gone")
        XCTAssertTrue(r.runner.start(Self.farKey, path: "/opt/example/bin/dch", args: ["--ls-json"], env: { [:] }, done: { _ in ended.fulfill() }))
        wait(for: [ended], timeout: 5)
        // The other way: while a Stop runs there.
        r.m.farActions.start = { _, _, _, _, _, _ in true }
        XCTAssertTrue(r.m.runFar(.stop, try remote(r)) == nil, "control")
        try ask(r, .model("haiku"))
        XCTAssertEqual(said(r), AgentWindowText.busy)
        XCTAssertTrue(r.work.waiting.isEmpty)
        XCTAssertEqual(r.m.row(Self.far)?.detail, AgentIsland.stoppingText)
    }

    func testAWindowClosedMeanwhileHearsNothingAndTheSessionIsFree() throws {
        let r = rig()
        try ask(r, .effort("low"))
        r.m.close()
        go(r)
        XCTAssertTrue(r.m.refusal == nil && r.m.interaction.requested.isEmpty)
        let ended = expectation(description: "free")
        XCTAssertTrue(r.runner.start(Self.farKey, path: "/opt/example/bin/dch", args: ["--ls-json"], env: { [:] }, done: { _ in ended.fulfill() }))
        wait(for: [ended], timeout: 5)
    }

    func testASessionThatWentMeanwhileLeavesNoWordBehind() throws {
        let r = rig()
        defer { r.m.close() }
        try ask(r, .effort("low"))
        list(r, Self.json("studio.local", "web"))
        XCTAssertTrue(r.m.row(Self.far) == nil, "control")
        go(r)
        list(r, Self.json())
        XCTAssertEqual(r.m.row(Self.far)?.detail, "Idle")
        XCTAssertEqual(r.m.interaction.requested, [:], "a later one of that name starts clean")
    }

    // MARK: An effort waits for the next answer

    func testAnEffortIsRequestedUntilThatMacsNextAnswer() throws {
        func note(_ r: Rig) throws -> String? {
            AgentRowMenu.snapshot(try XCTUnwrap(r.m.row(Self.far)), store: r.store, model: r.m).switches.last?.notes.last
        }
        for (effort, text) in [("low", nil), ("medium", AgentModelSwitch.kept("medium"))] as [(String, String?)] {
            let r = rig()
            defer { r.m.close() }
            try ask(r, .effort("low"))
            go(r)
            XCTAssertEqual(try note(r), "Requested: low (from the next message)")
            list(r, Self.json(state: "working"))
            XCTAssertEqual(try note(r), "Requested: low (from the next message)")
            list(r, Self.json(stale: true))
            XCTAssertEqual(r.m.interaction.requested[Self.farKey]?.level, "low", "a quiet Mac tells nothing")
            r.m.refusal = nil
            list(r, Self.json(state: "done", effort: effort))
            XCTAssertEqual(try note(r), "max: This session only")
            XCTAssertEqual(said(r), text)
            XCTAssertEqual(r.m.row(Self.far)?.effort, effort)
            XCTAssertTrue(r.m.refusalText(Self.here) == nil && r.m.refusalText(Self.third) == nil, "the namesakes")
        }
    }
}
