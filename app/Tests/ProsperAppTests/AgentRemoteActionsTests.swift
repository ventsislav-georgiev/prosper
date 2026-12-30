import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
import ProsperTerminal
@testable import ProsperDCH

/// #3283: Rename, Stop, End and Open in terminal of a session of another Mac. Fakes only: a JSON list, a recording terminal
/// and a recording runner seam; no dch, no process, no network, windows that are never shown.
@MainActor
final class AgentRemoteActionsTests: XCTestCase {
    private typealias Lister = AgentWindowRemoteRowsTests.Lister
    private typealias Verb = AgentRemoteActions.Verb

    private static let far = AgentSidebar.RowID.remote(host: "studio.local", name: "api")
    private static let third = AgentSidebar.RowID.remote(host: "mini.local", name: "api")
    private static let here = AgentSidebar.RowID.live(AgentWindowRemoteRowsTests.localKey)
    private static let farKey = AgentSessionKey(dir: "@studio.local", name: "api")
    private static let thirdKey = AgentSessionKey(dir: "@mini.local", name: "api")

    private static func json(_ host: String = "studio.local", _ name: String = "api", alias: String = "") -> String {
        #"{"name":"\#(name)","alias":"\#(alias)","host":"\#(host)","state":"idle","stale":false,"cwd":"/Users/example/far"}"#
    }
    private static let both = "[\(json()),\(json("mini.local"))]"
    private static let onlyThird = "[\(json("mini.local"))]"

    /// The runner seam: what was asked of it, and the ends to answer with.
    private final class Runner {
        var calls: [(key: AgentSessionKey, dch: String, args: [String], verb: Verb)] = []
        var lines: [@Sendable (String) -> Void] = []
        var dones: [@Sendable (DchActionResult) -> Void] = []
        var free = true
        var local: [String] = []
        var opened: [AgentSession] = []
        var args: [[String]] { calls.map(\.args) }
    }

    override func setUp() async throws {
        let saved = (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        _ = ThemeStore.shared
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        addTeardownBlock { @MainActor in (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = saved }
    }

    /// "api" on this Mac, on studio and on mini.
    private func model(_ json: String = AgentRemoteActionsTests.both)
        -> (m: AgentWindowModel, run: Runner, lister: Lister, log: AgentWindowRemoteRowsTests.Log) {
        let rig = AgentWindowRemoteRowsTests(), lister = Lister(json), run = Runner()
        let (m, store, log) = rig.model(lister, sessions: [rig.session("api")])
        store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 307, 0])
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        m.farActions.start = { key, dch, args, verb, line, done in
            guard run.free else { return false }
            run.calls.append((key, dch, args, verb))
            run.lines.append(line)
            run.dones.append(done)
            return true
        }
        m.stopSession = { _ in run.local.append("stop"); return true }
        m.killSession = { _ in run.local.append("kill"); return true }
        m.renameSession = { _, _ in run.local.append("rename"); return true }
        m.openSession = { run.opened.append($0) }
        return (m, run, lister, log)
    }

    private func remote(_ m: AgentWindowModel, _ id: AgentSidebar.RowID = AgentRemoteActionsTests.far) throws -> AgentSidebar.Remote {
        try XCTUnwrap(m.row(id)?.remote)
    }

    private func list(_ m: AgentWindowModel, _ lister: Lister, _ log: AgentWindowRemoteRowsTests.Log, _ json: String) {
        lister.answer(json)
        log.clock += AgentWindowModel.remoteEvery
        m.refresh()
    }

    /// The main queue has run everything put on it before.
    private func settle() {
        let e = expectation(description: "main queue")
        DispatchQueue.main.async { e.fulfill() }
        wait(for: [e], timeout: 5)
    }

    private func answer(_ run: Runner, _ i: Int, _ r: DchActionResult) throws {
        try XCTUnwrap(run.dones.indices.contains(i) ? run.dones[i] : nil, "call \(i)")(r)
        settle()
    }

    private func yes(_ m: AgentWindowModel, _ v: AgentWindowVerb, _ id: AgentSidebar.RowID = AgentRemoteActionsTests.far) throws {
        m.ask(v, far: try remote(m, id))
        XCTAssertTrue(m.confirmQuestion != nil, "control: it asks")
        m.confirm(true)
    }

    private static func stopped(_ result: String = "ok", detail: String = "") -> DchActionResult {
        let l = #"{"name":"api","verb":"stop","result":"\#(result)","reason":"x","detail":"\#(detail)"}"#
        return DchActionResult(status: result == "ok" ? 0 : 1, json: [AgentIsland.jsonLine(l)].compactMap { $0 })
    }

    /// Nothing of the two namesakes moved.
    private func others(_ m: AgentWindowModel, _ run: Runner, _ at: String, line: UInt = #line) {
        XCTAssertEqual(run.local, [], "\(at): the local one", line: line)
        XCTAssertTrue(run.calls.allSatisfy { $0.key == Self.farKey }, "\(at): a third Mac's", line: line)
        for id in [Self.here, Self.third] {
            XCTAssertEqual(m.row(id)?.detail, "Idle", "\(at): \(id)", line: line)
            XCTAssertEqual(m.row(id)?.title, "api", "\(at): \(id)", line: line)
            XCTAssertTrue(m.refusalText(id) == nil, "\(at): \(id)", line: line)
        }
        XCTAssertTrue(m.farActions.words[Self.thirdKey] == nil, at, line: line)
    }

    // MARK: The calls

    func testEachVerbIsTheLocalCallBehindTheHost() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        try yes(m, .stop)
        XCTAssertEqual(run.args, [["--host", "studio.local"] + (try XCTUnwrap(AgentIsland.stopArgs(["api"])))])
        XCTAssertEqual(run.args.last, ["--host", "studio.local", "--stop", "api", "--json"])
        XCTAssertEqual(run.calls.last?.dch, "/opt/example/bin/dch")
        XCTAssertEqual(m.row(Self.far)?.detail, AgentIsland.stoppingText, "the row says what runs")
        others(m, run, "stop")
        try answer(run, 0, Self.stopped())
        XCTAssertEqual(m.row(Self.far)?.detail, "Idle", "its end is on the notice line")
        XCTAssertEqual(m.farActions.words[Self.farKey], "Stopped")
        try yes(m, .kill)
        XCTAssertEqual(run.args.last, ["--host", "studio.local", "-k", "api"])
        XCTAssertEqual(m.row(Self.far)?.detail, AgentIsland.killingText)
        others(m, run, "end")
        try answer(run, 1, DchActionResult(status: 0, text: ["killed: api"]))
        XCTAssertEqual(m.farActions.words[Self.farKey], AgentIsland.killedText)
        try yes(m, .stop)
        try answer(run, 2, Self.stopped())
        XCTAssertEqual(m.farActions.words[Self.farKey], "Stopped", "nothing is held back once the End is over")
        m.ask(.rename, far: try remote(m))
        XCTAssertFalse(m.endRename(try XCTUnwrap(m.renameEdit), "new name"))
        XCTAssertEqual(run.args.last, ["--host", "studio.local", "-m", "api", "new name"])
        XCTAssertEqual(m.row(Self.far)?.title, "new name")
        others(m, run, "rename")
        XCTAssertEqual(run.calls.map(\.verb), [.stop, .end, .stop, .rename])
    }

    func testALimitLongerThanTheLocalOne() {
        XCTAssertEqual(AgentRemoteActions.bound(.stop), DchActionRunner.restartBound + 60)
        XCTAssertEqual(AgentRemoteActions.bound(.end), DchActionRunner.bound + 60)
        XCTAssertEqual(AgentRemoteActions.bound(.rename), DchActionRunner.bound + 60)
    }

    func testASecondStopIsRefusedInTheLocalWordsUntilTheFirstEnds() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        try yes(m, .stop)
        try yes(m, .stop)
        XCTAssertEqual(run.calls.count, 1)
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.stopBusyText)
        XCTAssertEqual(m.row(Self.far)?.detail, AgentIsland.stoppingText, "the first one's word stays")
        m.ask(.rename, far: try remote(m))
        XCTAssertTrue(m.endRename(try XCTUnwrap(m.renameEdit), "new"), "the field stays open")
        XCTAssertEqual(m.renameEdit?.text, "new")
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.renameBusyText)
        try yes(m, .stop, Self.third)
        XCTAssertEqual(run.calls.last?.key, Self.thirdKey, "another Mac's session is free")
        m.select(Self.far, arms: false)
        try yes(m, .stop)
        try answer(run, 0, Self.stopped())
        XCTAssertTrue(m.refusalText(Self.far) == nil, "a busy word goes with the call it was about")
        try yes(m, .stop)
        XCTAssertEqual(run.calls.count, 3)
        run.free = false
        try answer(run, 2, Self.stopped())
        try yes(m, .kill)
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.killBusyText, "the runner's own no")
        XCTAssertEqual(m.farActions.words[Self.farKey], "Stopped", "and no word of a call that never ran")
    }

    func testAnEndCutsThroughARunningStopAndOnlyThrough() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        try yes(m, .stop)
        try yes(m, .kill)
        XCTAssertEqual(run.calls.map(\.verb), [.stop, .end])
        XCTAssertEqual(m.farActions.words[Self.farKey], AgentIsland.killingText)
        try answer(run, 0, Self.stopped("failed", detail: "api: it went away"))
        XCTAssertEqual(m.farActions.words[Self.farKey], AgentIsland.killingText, "the Stop's end waits behind the End")
        try yes(m, .kill)
        XCTAssertEqual(run.calls.count, 2, "no second End")
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.killBusyText)
        try answer(run, 1, DchActionResult(status: 7, text: ["dch: studio: unreachable: busy"]))
        XCTAssertEqual(m.farActions.words[Self.farKey], "it went away; End failed: dch: studio: unreachable: busy")
        m.ask(.rename, far: try remote(m))
        _ = m.endRename(try XCTUnwrap(m.renameEdit), "n")
        try yes(m, .kill)
        XCTAssertEqual(run.calls.count, 3, "an End does not cut a Rename")
    }

    func testPhasesOfAStopAreItsRowsWords() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        try yes(m, .stop)
        try XCTUnwrap(run.lines.first)(#"{"name":"api","verb":"stop","phase":"pausing"}"#)
        settle()
        XCTAssertEqual(m.row(Self.far)?.detail, "Pausing…")
        try XCTUnwrap(run.lines.first)(#"{"name":"web","verb":"stop","phase":"exiting"}"#)
        settle()
        XCTAssertEqual(m.row(Self.far)?.detail, "Pausing…", "another session's line")
        try answer(run, 0, Self.stopped())
        try XCTUnwrap(run.lines.first)(#"{"name":"api","verb":"stop","phase":"exiting"}"#)
        settle()
        XCTAssertEqual(m.farActions.words[Self.farKey], "Stopped", "a line after the end")
    }

    func testAnAnswerThatComesTwiceOrFromAnEarlierCallChangesNothing() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        try yes(m, .stop)
        try answer(run, 0, Self.stopped("failed", detail: "first"))
        try answer(run, 0, Self.stopped("failed", detail: "second"))
        XCTAssertEqual(m.farActions.words[Self.farKey], "first")
        try yes(m, .stop)
        try answer(run, 0, Self.stopped("failed", detail: "third"))
        XCTAssertEqual(m.row(Self.far)?.detail, AgentIsland.stoppingText, "the new call still runs")
    }

    func testARefusalSaysDchsOwnReasonWithoutControlCharacters() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        try yes(m, .kill)
        try answer(run, 0, DchActionResult(status: 4, text: ["dch: studio refused: not \u{1B}[2Jallowed\u{202E}"]))
        let said = try XCTUnwrap(m.farNotice(try remote(m)))
        XCTAssertTrue(said.hasPrefix("End failed: dch: studio refused: not "), said)
        XCTAssertFalse(said.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{202E}" }, said)
        others(m, run, "refused")
    }

    func testACallThatNeverAnswersEndsAtItsLimitAndSaysSo() throws {
        let (m, _, _, _) = model()
        defer { m.close() }
        let gate = DispatchSemaphore(value: 0)
        let runner = DchActionRunner(bound: 0.3, launch: { _, _, _, _, onPid, _ in
            onPid(4_000_000)   // no process: `signal` below is the only one that gets it
            _ = gate.wait(timeout: .now() + 10)
            return (-1, Data())
        }, signal: { _ in gate.signal() })
        m.farActions.start = { key, dch, args, verb, line, done in
            runner.start(key, path: dch, args: args, bound: 0.3, yields: verb == .stop, kill: verb == .end, env: { [:] }, onLine: line, done: done)
        }
        try yes(m, .kill)
        let end = Date().addingTimeInterval(8)
        while m.farActions.words[Self.farKey] == AgentIsland.killingText, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNotEqual(m.farActions.words[Self.farKey], AgentIsland.killingText)
        XCTAssertEqual(m.row(Self.far)?.detail, "Idle", "the row's word ends with it")
    }

    func testAnAnswerAfterTheWindowClosedChangesNothing() throws {
        let (m, run, lister, _) = model()
        try yes(m, .stop)
        m.close()
        let calls = lister.calls.count, words = m.farActions.words
        try answer(run, 0, Self.stopped("failed", detail: "late"))
        XCTAssertEqual(m.farActions.words, words)
        XCTAssertEqual(lister.calls.count, calls, "no list is asked for a closed window")
    }

    func testAnEndedCallAsksForTheListAtOnce() throws {
        let (m, run, lister, _) = model()
        defer { m.close() }
        try yes(m, .stop)
        let before = lister.calls.count
        lister.answer(Self.onlyThird)
        try answer(run, 0, Self.stopped())
        let end = Date().addingTimeInterval(3)
        while m.row(Self.far) != nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertGreaterThan(lister.calls.count, before, "without waiting for its time")
        XCTAssertTrue(m.row(Self.far) == nil)
        XCTAssertTrue(m.farActions.words[Self.farKey] == nil, "a later session of that name starts clean")
    }

    // MARK: The question

    func testTheQuestionIsTheLocalOneAndNamesTheMac() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        var local = AgentWindowRemoteRowsTests().session("api")
        for (v, name) in [(AgentWindowVerb.stop, "Stop api on studio? "), (.kill, "End api on studio? ")] {
            m.ask(v, far: try remote(m))
            let q = try XCTUnwrap(m.confirmQuestion)
            XCTAssertTrue(q.hasPrefix(name), q)
            local.alias = "api on studio"
            XCTAssertEqual(q, AgentWindowControls.question(v, local))
            m.confirm(false)
            XCTAssertTrue(m.confirming == nil)
        }
        XCTAssertEqual(run.calls.count, 0, "Cancel runs nothing")
        var r = try remote(m)
        r.agent = .codex
        r.alias = "a\u{1B}[2Jb\u{202E}c"
        let mac = String(repeating: "mac-", count: 40)
        let q = AgentRemoteActions.question(.stop, r, mac: mac)
        XCTAssertTrue(q.contains(" on \(mac)?"), "the whole name of the Mac: \(q)")
        XCTAssertTrue(q.contains("Codex is paused"), q)
        XCTAssertFalse(q.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{202E}" }, q)
    }

    func testAMacsNameThatTurnsTheTextRoundIsCleanInTheQuestion() throws {
        let host = "stu\u{202E}dio.local", (m, _, _, _) = model("[\(Self.json(host))]")
        defer { m.close() }
        for v in [AgentWindowVerb.stop, .kill] {
            m.ask(v, far: try remote(m, .remote(host: host, name: "api")))
            let q = try XCTUnwrap(m.confirmQuestion)
            XCTAssertTrue(q.contains("api on stu"), q)
            XCTAssertFalse(q.unicodeScalars.contains("\u{202E}"), q)
        }
    }

    func testTheQuestionGoesWithItsSessionAndNothingRuns() throws {
        let (m, run, lister, log) = model()
        defer { m.close() }
        m.ask(.stop, far: try remote(m))
        list(m, lister, log, Self.onlyThird)
        XCTAssertTrue(m.confirming == nil, "the host left the list; the namesakes do not keep it")
        m.confirm(true)
        XCTAssertEqual(run.calls.count, 0)
        others(m, run, "gone")
    }

    func testAYesForASessionGoneMeanwhileRunsNothingAndSaysSo() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        m.ask(.kill, far: try remote(m))
        m.remotes.unwant(.window)   // nobody asks for the list any more: it says nothing of now
        XCTAssertTrue(m.confirming != nil, "control: the card still stands")
        m.confirm(true)
        XCTAssertEqual(run.calls.count, 0)
        XCTAssertEqual(run.local, [])
        XCTAssertEqual(m.dirLine?.text, "Not run: api is no longer listed on studio")
        m.refresh()
        XCTAssertEqual(m.dirLine?.text, "Not run: api is no longer listed on studio", "an api of this Mac does not take it away")
    }

    func testAnAskFromAMenuWhoseRowIsGoneDoesNothing() throws {
        let (m, run, lister, log) = model()
        defer { m.close() }
        let old = try remote(m), was = m.selection
        list(m, lister, log, Self.onlyThird)
        for v in [AgentWindowVerb.stop, .kill, .rename] { m.ask(v, far: old) }
        m.openFar(old)
        XCTAssertTrue(m.confirming == nil && m.renameEdit == nil)
        XCTAssertEqual(m.selection, was)
        XCTAssertEqual(m.runFar(.stop, old), "Not run: api is no longer listed on studio")
        XCTAssertTrue(run.calls.isEmpty && run.opened.isEmpty)
    }

    /// The row still stands but nobody asks for the list, so it says nothing of now: the row says why nothing is asked.
    func testAnAskWithoutAListSaysWhy() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        let r = try remote(m)
        m.remotes.unwant(.window)
        XCTAssertTrue(m.row(Self.far) != nil, "control: the row stands")
        for v in [AgentWindowVerb.stop, .kill, .rename] {
            m.refusal = nil
            m.ask(v, far: r)
            XCTAssertTrue(m.confirming == nil && m.renameEdit == nil, "\(v)")
            XCTAssertEqual(m.refusalText(Self.far), "Not run: api is no longer listed on studio", "\(v)")
        }
        XCTAssertTrue(run.calls.isEmpty)
    }

    func testCommandBackspaceAsksForTheFarOneAndTakesNoTerminal() throws {
        let (m, run, _, log) = model()
        defer { m.close() }
        m.click(Self.here)
        let spawns = log.spawns.count
        m.ask(.kill, far: try remote(m))
        XCTAssertEqual(m.selection, Self.far)
        XCTAssertEqual(log.spawns.count, spawns, "asked from another row: not attached")
        XCTAssertTrue(m.terminal.armed != Self.farKey)
        m.confirm(false)
        m.askStopOrRemove()
        XCTAssertEqual(m.selection, Self.far)
        XCTAssertEqual(m.confirming?.verb, .stop)
        XCTAssertEqual(m.confirming?.key, Self.farKey)
        XCTAssertEqual(log.spawns.count, spawns, "a question never attaches it")
        XCTAssertTrue(m.terminal.armed != Self.farKey)
        m.confirm(true)
        XCTAssertEqual(run.args, [["--host", "studio.local", "--stop", "api", "--json"]])
        others(m, run, "command-backspace")
    }

    func testTheQuestionStandsOnThePaneOfItsOwnSession() throws {
        let (m, _, _, _) = model()
        defer { m.close() }
        m.click(Self.here)
        m.openToTheSide(Self.far)
        m.openToTheSide(Self.third)
        let ids = m.layout.panes.map(\.id)
        XCTAssertEqual(ids.count, 3, "control")
        m.ask(.stop, far: try remote(m))
        let on = m.confirmPane(among: ids)
        XCTAssertEqual(m.layout.panes.first { $0.id == on }?.target, .remote(host: "studio.local", name: "api"))
        let next = try XCTUnwrap(ids.first { $0 != on })
        m.focusPane(next)
        XCTAssertEqual(m.layout.focused, next, "control")
        XCTAssertTrue(m.confirming == nil, "another session has the keys: withdrawn, as a local one's (settle)")
    }

    // MARK: The menus

    func testTheMenuIsTheLocalOnesWithoutWhatDoesNotWorkThere() throws {
        let (m, _, _, _) = model()
        defer { m.close() }
        let store = try XCTUnwrap(m.store)
        let menu = AgentRowMenu.snapshot(try XCTUnwrap(m.row(Self.far)), store: store, model: m).entries
        let local = AgentRowMenu.snapshot(try XCTUnwrap(m.row(Self.here)), store: store, model: m).entries
        func verbs(_ e: [AgentWindowMenuEntry]) -> [String] {
            e.compactMap {
                switch $0 {
                case let .item(t, on, _): "\(t) \(on)"
                case let .open(on): "open \(on)"
                case let .side(t, on): "\(t) \(on)"
                case .copyCwd: "cwd"
                default: nil
                }
            }
        }
        XCTAssertEqual(verbs(menu), verbs(local), "the same items in the same order")
        XCTAssertEqual(menu.first, .open(enabled: true))
        XCTAssertTrue(menu.contains { if case let .item(_, on, v) = $0 { on && v == .restart } else { false } }, "#3290")
        XCTAssertFalse(zip(menu, menu.dropFirst()).contains { $0 == .divider && $1 == .divider }, "\(menu)")
        XCTAssertNotEqual(menu.last, .divider)
    }

    func testWhatDchCannotDoIsOffWithItsReason() throws {
        let (m, run, _, _) = model("[\(Self.json("studio.local", "a:b"))]")
        defer { m.close() }
        let r = try remote(m, .remote(host: "studio.local", name: "a:b")), store = try XCTUnwrap(m.store)
        func off(_ e: [AgentWindowMenuEntry]) -> [String] { e.compactMap { if case let .item(t, false, _) = $0 { t } else { nil } } }
        XCTAssertEqual(off(AgentRemoteActions.menu(r, store: store)),
                       [#"Rename (its name has ":")"#, #"Restart agent (its name has ":")"#, #"Stop (its name has ":")"#, #"End (its name has ":")"#, #"Pin in History (its name has ":")"#])
        XCTAssertEqual(AgentRemoteActions.menu(r, store: store).first, .open(enabled: true), "attach takes such a name")
        XCTAssertTrue(m.runFar(.stop, r) != nil && m.runFar(.kill, r) != nil && m.runFar(.rename, r, alias: "x") != nil)
        store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 40, 0])
        let plain = AgentSidebar.Remote(host: r.host, name: "api", alias: "", stale: false, cwd: nil, state: .idle)
        XCTAssertEqual(off(AgentRemoteActions.menu(plain, store: store)).count, 4, "a dch here from before the verbs; no Pin, as for a local one")
        XCTAssertEqual(run.calls.count, 0)
    }

    // MARK: Rename

    func testANewTitleStandsUntilItsMacSaysItAndABadOneGoesBack() throws {
        let (m, run, lister, log) = model("[\(Self.json(alias: "old")),\(Self.json("mini.local"))]")
        defer { m.close() }
        m.ask(.rename, far: try remote(m))
        let edit = try XCTUnwrap(m.renameEdit)
        XCTAssertEqual(edit.text, "old", "its alias stands in the field")
        XCTAssertFalse(m.endRename(edit, "new"))
        XCTAssertTrue(m.renameEdit == nil)
        XCTAssertEqual(m.row(Self.far)?.title, "new")
        try answer(run, 0, DchActionResult(status: 0))
        XCTAssertEqual(m.row(Self.far)?.title, "new", "the list is still the old one")
        list(m, lister, log, "[\(Self.json(alias: "newer")),\(Self.json("mini.local"))]")
        XCTAssertEqual(m.row(Self.far)?.title, "newer", "its Mac's own word wins")
        list(m, lister, log, "[\(Self.json(alias: "old")),\(Self.json("mini.local"))]")
        XCTAssertEqual(m.row(Self.far)?.title, "old", "and the sent one is gone for good")
        m.ask(.rename, far: try remote(m))
        XCTAssertFalse(m.endRename(try XCTUnwrap(m.renameEdit), ""), "empty clears the alias")
        XCTAssertEqual(run.args.last, ["--host", "studio.local", "-m", "api", ""])
        XCTAssertEqual(m.row(Self.far)?.title, "api")
        try answer(run, 1, DchActionResult(status: 1, text: ["dch: studio: no such session"]))
        XCTAssertEqual(m.row(Self.far)?.title, "old", "the old title is back")
        XCTAssertEqual(m.farNotice(try remote(m)), "Couldn't rename api: dch: studio: no such session")
        others(m, run, "rename")
    }

    func testARenameThatChangesNothingOrIsLeftSendsNothing() throws {
        let (m, run, lister, log) = model("[\(Self.json(alias: "old"))]")
        defer { m.close() }
        for text in [nil, "old"] as [String?] {
            m.ask(.rename, far: try remote(m))
            XCTAssertFalse(m.endRename(try XCTUnwrap(m.renameEdit), text))
            XCTAssertTrue(m.renameEdit == nil)
        }
        m.ask(.rename, far: try remote(m))
        let edit = try XCTUnwrap(m.renameEdit)
        list(m, lister, log, Self.onlyThird)
        XCTAssertTrue(m.renameEdit == nil, "it ended: no field")
        XCTAssertFalse(m.endRename(edit, "late"))
        XCTAssertEqual(run.calls.count, 0)
    }

    func testTheFieldStandsInTheFarHeaderOnlyAndTheHeaderIsAFullOne() throws {
        let (m, _, _, _) = model()
        defer { m.close() }
        m.click(Self.here)
        m.openToTheSide(Self.far)
        m.ask(.rename, far: try remote(m))
        let row = try XCTUnwrap(m.row(Self.far)), other = try XCTUnwrap(m.row(Self.third))
        let h = AgentRemoteHeader.of(m, row: row, remote: try remote(m), pane: m.layout.focused, focused: true, compact: true)
        XCTAssertFalse(h.compact)
        XCTAssertTrue(h.rename === m.renameEdit)
        XCTAssertTrue(AgentRemoteHeader.of(m, row: other, remote: try remote(m, Self.third), pane: UUID(), focused: true, compact: true).rename == nil)
        for reduce in [false, true] {
            let off = AXTreeSupport.axOn()
            defer { off() }
            let (win, host) = AXTreeSupport.hosted(h.frame(width: 700).environment(\._accessibilityReduceMotion, reduce), CGSize(width: 700, height: 120))
            defer { win.contentView = nil; win.close() }
            let tree = AXTreeSupport.poll(host) { $0.contains { $0.role == "AXTextField" } }
            XCTAssertEqual(tree.filter { $0.role == "AXTextField" && !$0.ignored }.count, 1, "the field, reduce \(reduce)")
        }
    }

    // MARK: Open in terminal

    func testOpenInTerminalAttachesOnThatMacAndNoNameBecomesAFlagOrACommand() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        m.openFar(try remote(m))
        XCTAssertEqual(run.opened.map(\.key), [Self.farKey])
        XCTAssertEqual(AgentIsland.attachArgv(Self.farKey, dch: "/opt/fake/dch"),
                       ["/usr/bin/env", "DCH_SOCKET_DIR=\(DchCommand.defaultSocketDir)", "/opt/fake/dch", "--host", "studio.local", "-a", "api"])
        for (host, name) in [("mini", "a'b"), ("mini", "a b"), ("mini", "a;rm"), ("mini", "$(id)`id`"), ("mi ni", "a\"b"), ("m;i'ni", "api")] {
            let key = AgentSessionKey(dir: "@" + host, name: name)
            XCTAssertEqual(Array(AgentIsland.attachArgv(key, dch: "/opt/fake/dch").suffix(4)), ["--host", host, "-a", name], "one word each")
            XCTAssertEqual(AgentIsland.attachCommand(key, defaultDir: DchCommand.defaultSocketDir),
                           "dch --host \(AgentIsland.shellQuoted(host)) -a \(AgentIsland.shellQuoted(name))")
        }
        for (host, name) in [("mini", "-k"), ("-x", "api")] {
            XCTAssertEqual(AgentRemoteList.parse(Data("[\(Self.json(host, name))]".utf8))?.rows, [], "never a row")
        }
        let shim = AgentSidebar.Remote(host: "elsewhere", name: "api", alias: "", stale: false, cwd: nil)
        m.openFar(shim)
        XCTAssertEqual(run.opened.count, 1, "not listed: nothing opens")
    }

    // MARK: The one-line header, through the view

    func testTheOneLineFarHeadersMenuRunsOnItsOwnPane() throws {
        let (m, run, _, _) = model()
        defer { m.close() }
        m.click(Self.far)
        m.openToTheSide(Self.here)
        let pane = try XCTUnwrap(m.layout.panes.first { $0.target == .remote(host: "studio.local", name: "api") }?.id), local = m.layout.focused
        let h = AgentRemoteHeader.of(m, row: try XCTUnwrap(m.row(Self.far)), remote: try remote(m), pane: pane, focused: false, compact: true)
        let menu = try XCTUnwrap(AgentWindowD1Tests().paneRiderFind(h.body, AgentCompactHeader.self)?.menu, "the one-line header")
        menu.open()
        XCTAssertEqual(run.opened.map(\.key), [Self.farKey])
        menu.ask(.stop)
        XCTAssertEqual(m.confirming?.key, Self.farKey)
        XCTAssertEqual(m.layout.focused, pane, "asked on its own pane")
        m.confirm(false)
        menu.pane(.action(.closePane))
        XCTAssertEqual(m.layout.panes.map(\.id), [local])
    }

    func testTheOneLineFarHeadersTitleIsItsPanesSwitcher() throws {
        let (m, _, _, _) = model()
        defer { m.close() }
        m.click(Self.here)
        m.openToTheSide(Self.far)
        let pane = m.layout.focused
        let h = AgentRemoteHeader.of(m, row: try XCTUnwrap(m.row(Self.far)), remote: try remote(m), pane: pane, focused: true, compact: true)
        for reduce in [false, true] {
            let opened = AgentWindowD1Tests().paneSwapHosted(AnyView(h.environment(\._accessibilityReduceMotion, reduce)),
                                                             after: { AgentWindowControls.runPane(.swap, pane: pane, in: m) }) { !$0.isEmpty }
            XCTAssertEqual(opened.map(\.pane), [pane], "\(reduce)")
        }
    }
}
