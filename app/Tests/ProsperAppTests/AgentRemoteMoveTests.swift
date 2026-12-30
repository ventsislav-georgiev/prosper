import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3290: Restart and Move to group (menu and drag) of a session of another Mac. Fakes only: a JSON list, a recording runner seam,
/// the model's drop calls and the drag source's callbacks called directly; no dch, no process, no drag, windows never shown.
@MainActor
final class AgentRemoteMoveTests: XCTestCase {
    private typealias Lister = AgentWindowRemoteRowsTests.Lister
    private typealias Verb = AgentRemoteActions.Verb

    private static let far = AgentSidebar.RowID.remote(host: "studio.local", name: "api")
    private static let third = AgentSidebar.RowID.remote(host: "mini.local", name: "api")
    private static let here = AgentSidebar.RowID.live(AgentWindowRemoteRowsTests.localKey)
    private static let farKey = AgentSessionKey(dir: "@studio.local", name: "api")
    private static let busy = AgentIsland.groupSetBusyText

    private static func row(_ host: String = "studio.local", _ group: String? = nil, hand: String? = nil, name: String = "api", more: String = "") -> String {
        func q(_ s: String?) -> String { s.map { "\"\($0)\"" } ?? "null" }
        return #"{"name":"\#(name)","alias":"","host":"\#(host)","state":"idle","stale":false,"cwd":"/Users/example/far","group":\#(q(group)),"group_manual":\#(q(hand))\#(more)}"#
    }

    /// studio has WORK, Night and "-x"; mini has Work and Day.
    private static func list(_ rows: [String]) -> String {
        func host(_ h: String, _ g: [String]) -> String {
            #"{"host":"\#(h)","stale":false,"groups":[\#(g.map { #"{"name":"\#($0)"}"# }.joined(separator: ","))]}"#
        }
        return #"{"sessions":[\#(rows.joined(separator: ","))],"hosts":[\#(host("studio.local", ["WORK", "Night", "-x"])),\#(host("mini.local", ["Work", "Day"]))]}"#
    }
    private static func both(_ group: String? = nil, hand: String? = nil) -> String { list([row("studio.local", group, hand: hand), row("mini.local", "Work")]) }

    private final class Runner {
        var calls: [(key: AgentSessionKey, args: [String], verb: Verb)] = []
        var dones: [@Sendable (DchActionResult) -> Void] = []
        var free = true
        var local: [String] = []
        var args: [[String]] { calls.map(\.args) }
    }

    override func setUp() async throws {
        let saved = (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        _ = ThemeStore.shared
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        addTeardownBlock { @MainActor in (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = saved }
    }

    private struct Rig {
        let m: AgentWindowModel, store: AgentIslandStore, run: Runner, lister: Lister, log: AgentWindowRemoteRowsTests.Log
    }

    /// "api" here, on studio and on mini (there in Work); this Mac has Work and Here.
    private func rig(_ json: String = AgentRemoteMoveTests.both(), dch: [Int] = [1, 307, 0]) -> Rig {
        let base = AgentWindowRemoteRowsTests(), lister = Lister(json), run = Runner()
        let (m, store, log) = base.model(lister, sessions: [base.session("api")])
        store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: dch)
        store.sessionGroups = [SessionGroup(id: "w1", name: "Work", pattern: "zzz"), SessionGroup(id: "h1", name: "Here", pattern: "yyy")]
        m.paneArea = CGRect(x: 0, y: 0, width: 3000, height: 1000)
        m.farActions.clock = { log.clock }
        m.farActions.start = { key, _, args, verb, _, done in
            guard run.free else { return false }
            run.calls.append((key, args, verb))
            run.dones.append(done)
            return true
        }
        m.setGroup = { s, g, _ in run.local.append("\(s.name) \(g ?? "auto")") }
        m.restartSession = { _, _ in run.local.append("restart"); return true }
        m.refresh()
        return Rig(m: m, store: store, run: run, lister: lister, log: log)
    }

    private func remote(_ m: AgentWindowModel, _ id: AgentSidebar.RowID = AgentRemoteMoveTests.far) throws -> AgentSidebar.Remote {
        try XCTUnwrap(m.row(id)?.remote)
    }

    private func take(_ r: Rig, _ json: String, after: TimeInterval = AgentWindowModel.remoteEvery) {
        r.lister.answer(json)
        r.log.clock += after
        r.m.refresh()
    }

    private func answer(_ r: Rig, _ i: Int, _ res: DchActionResult) throws {
        try XCTUnwrap(r.run.dones.indices.contains(i) ? r.run.dones[i] : nil, "call \(i)")(res)
        let e = expectation(description: "main queue")
        DispatchQueue.main.async { e.fulfill() }
        wait(for: [e], timeout: 5)
    }

    private func place(_ m: AgentWindowModel, _ id: AgentSidebar.RowID = AgentRemoteMoveTests.far) -> String? {
        m.sections.first { $0.rows.contains { $0.id == id } }?.id
    }

    private static func said(_ status: Int32, _ lines: [String] = [], _ text: [String] = [], stopped: Bool = false) -> DchActionResult {
        DchActionResult(status: status, json: lines.compactMap { AgentIsland.jsonLine($0) }, text: text, stopped: stopped)
    }
    private static func line(_ result: String, _ reason: String = "", _ detail: String = "") -> String {
        #"{"name":"api","result":"\#(result)","reason":"\#(reason)","detail":"\#(detail)","session_id":""}"#
    }
    private static let master = #"{"name":"api","phase":"master","result":"ok","reason":"","detail":"restarted on dch 1.307.0","session_id":""}"#
    private static let moved = said(0, [#"{"name":"api","group":"WORK","result":"ok"}"#])
    /// dch's own stderr lines (remote.c at 1.313.0).
    private static func old(_ flag: String) -> DchActionResult { said(6, [], ["dch: studio.local: does not support \(flag) (needs dch serve 1.307.0+)"]) }
    private static let off = said(6, [], ["dch: studio.local: --restart is off there (needs dch serve --allow-create)"])
    private static let down = said(7, [], ["dch: studio.local: unreachable: connection lost"])

    private func yes(_ m: AgentWindowModel, _ v: AgentWindowVerb = .restart) throws {
        m.ask(v, far: try remote(m))
        XCTAssertTrue(m.confirmQuestion != nil, "control: it asks")
        m.confirm(true)
    }

    // MARK: Restart

    func testARestartIsTheExactCallAndItsPaneStays() throws {
        let r = rig(), m = r.m
        defer { m.close() }
        m.click(Self.far)
        let layout = m.layout, spawns = r.log.spawns.count
        m.ask(.restart, far: try remote(m))
        XCTAssertEqual(m.confirmQuestion, "Restart api on studio? Claude Code is paused, then relaunched on the same conversation, "
                       + "only when it is older than the version installed there. This can take minutes.")   // #3360: it goes without -f
        XCTAssertEqual(r.run.calls.count, 0, "it asks first")
        m.confirm(true)
        XCTAssertEqual(r.run.args, [["--host", "studio.local", "--restart", "api", "--include-agents", "--json"]])
        XCTAssertEqual(r.run.calls.last?.key, Self.farKey)
        XCTAssertEqual(m.row(Self.far)?.detail, AgentIsland.restartingText)
        XCTAssertEqual(m.row(Self.third)?.detail, "Idle", "a third Mac's of that name")
        XCTAssertEqual(m.row(Self.here)?.detail, "Idle", "this Mac's")
        try answer(r, 0, Self.said(0, [Self.master, Self.line("ok")]))
        XCTAssertEqual(m.farNotice(try remote(m)), "Restarted")
        XCTAssertEqual(m.row(Self.far)?.detail, "Idle")
        XCTAssertEqual(m.layout, layout, "the pane stays on it")
        XCTAssertEqual(r.log.spawns.count, spawns, "and is not attached anew")
        XCTAssertEqual(r.run.local, [])
        XCTAssertEqual(AgentRemoteActions.bound(.restart), DchActionRunner.restartBound + 60)
        XCTAssertGreaterThan(AgentRemoteActions.bound(.restart), 660, "dch's own limit there")
    }

    func testEachEndOfARestartHasItsWords() {
        let unknown = "Restart: no answer from studio, it may have run"
        let cases: [(DchActionResult, String)] = [
            (Self.old("--restart"), "Restart not run: studio needs a newer Prosper or dch"),
            (Self.said(1, [], ["dch: studio.local: --restart is not allowed"]), "Restart not run: studio needs a newer Prosper or dch"),
            (Self.off, "Restart not run: studio does not allow it: run dch serve --allow-create there"),
            (Self.said(1, [], ["dch: studio.local: --restart is off on this host (needs dch serve --allow-create)"]),
             "Restart not run: studio does not allow it: run dch serve --allow-create there"),
            (Self.said(4, [], ["dch: studio.local refused: no"]), "Restart failed: dch: studio.local refused: no"),
            (Self.down, unknown), (Self.said(7, [Self.master]), unknown), (Self.said(-1, [], [], stopped: true), unknown),
            (Self.said(143), unknown), (Self.said(2, [], ["dch: studio.local: --restart stopped by the host (timeout)"]), unknown),
            (Self.said(7, [Self.line("ok")]), "Restarted"),
            (Self.said(7, [Self.line("failed", "timeout", "api: did not pause")]), "did not pause"),
            (Self.said(1, [Self.line("failed", "not_idle", "api: NOT restarted: busy")]), "NOT restarted: busy"),
            (Self.said(1, [Self.line("failed", "agent_changed", "api: its agent changed")]), "its agent changed"),
            (Self.said(1, [Self.line("skipped", "old_master", "api: its dch is too old")]), "its dch is too old"),
            (Self.said(0, [Self.line("skipped", "newer", "api: on a newer dch")]), "on a newer dch"),
            (Self.said(0, [Self.line("skipped", "current", "already on the installed codex")]), "already on the installed codex"),
        ]
        for (res, words) in cases {
            XCTAssertEqual(AgentRemoteActions.restartText(res, name: "api", host: "studio.local"), words, "\(res)")
        }
        var ended = Self.down
        ended.killed = ["api"]
        XCTAssertEqual(AgentRemoteActions.restartText(ended, name: "api", host: "studio.local"), AgentIsland.killedText)
    }

    func testARestartAndTheOtherVerbsWaitForEachOtherAndAnEndCutsThrough() throws {
        let r = rig(Self.both("Night", hand: "Night")), m = r.m
        defer { m.close() }
        try yes(m)
        try yes(m)
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.restartBusyText)
        try yes(m, .stop)
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.stopBusyText)
        m.runMove(.moveToGroup("WORK"), far: try remote(m))
        XCTAssertEqual(m.refusalText(Self.far), Self.busy)
        XCTAssertEqual(place(m), "farGroup:night", "a move that did not run moves nothing")
        try yes(m, .kill)
        XCTAssertEqual(r.run.calls.map(\.verb), [.restart, .end])
        try answer(r, 0, Self.said(1, [Self.line("failed", "gone", "api: it went away")]))
        XCTAssertEqual(m.farActions.words[Self.farKey], AgentIsland.killingText, "the Restart's end waits behind the End")
        try answer(r, 1, Self.said(7, [], ["dch: studio: unreachable: busy"]))
        XCTAssertEqual(m.farActions.words[Self.farKey], "it went away; End failed: dch: studio: unreachable: busy")
        try yes(m)
        try yes(m)
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.restartBusyText)
        try answer(r, 2, Self.said(0, [Self.line("ok")]))
        XCTAssertTrue(m.refusalText(Self.far) == nil, "the busy word goes with the call")
        m.runMove(.moveToGroup("WORK"), far: try remote(m))
        try yes(m, .kill)
        XCTAssertEqual(r.run.calls.last?.verb, .move, "an End does not cut a move")
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.killBusyText)
    }

    func testAYesForASessionGoneMeanwhileOrAnAnswerNobodyWaitsForDoesNothing() throws {
        let r = rig(), m = r.m
        m.ask(.restart, far: try remote(m))
        m.remotes.unwant(.window)
        XCTAssertTrue(m.confirming != nil, "control: the card stands")
        m.confirm(true)
        XCTAssertEqual(r.run.calls.count, 0)
        XCTAssertEqual(m.dirLine?.text, "Not run: api is no longer listed on studio")
        m.remotes.want(.window)
        take(r, Self.both())
        try yes(m)
        m.runMove(.moveToGroup("WORK"), far: try remote(m, Self.third))
        XCTAssertEqual(r.run.calls.count, 2, "another Mac's session is free")
        m.close()
        let words = m.farActions.words
        try answer(r, 0, Self.old("--restart"))
        try answer(r, 1, Self.old("--group-set"))
        XCTAssertEqual(m.farActions.words, words, "after the window closed")
    }

    // MARK: The menus

    private func off(_ e: [AgentWindowMenuEntry]) -> [String] { e.compactMap { if case let .item(t, false, _) = $0 { t } else { nil } } }

    func testRestartStandsWhereTheLocalOneDoesAndIsOffWithItsReason() throws {
        let r = rig(Self.list([Self.row(), Self.row(name: "a:b")])), m = r.m
        defer { m.close() }
        let far = try remote(m), colon = try remote(m, .remote(host: "studio.local", name: "a:b"))
        XCTAssertTrue(AgentRemoteActions.menu(far, store: r.store).contains(.item("Restart agent…", enabled: true, verb: .restart)))
        XCTAssertTrue(off(AgentRemoteActions.menu(colon, store: r.store)).contains(#"Restart agent (its name has ":")"#))
        XCTAssertEqual(AgentRemoteActions.moveMenu(colon, groups: m.groupsThere("studio.local"), store: r.store),
                       [.item(#"Move to group (its name has ":")"#, enabled: false, checked: nil, verb: .moveToGroup(nil))])
        XCTAssertTrue(m.runFar(.restart, colon) != nil && m.moveFar("WORK", colon) != nil)
        r.store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 306, 0])
        XCTAssertEqual(off(AgentRemoteActions.menu(far, store: r.store)).count, 1, "Restart alone needs the newer dch here")
        XCTAssertTrue(off(AgentRemoteActions.menu(far, store: r.store)).first?.hasPrefix("Restart agent (") == true)
        XCTAssertTrue(m.runFar(.restart, far) != nil && m.moveFar("WORK", far) != nil)
        r.store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 307, 0])
        r.store.shim = DchShimBackend(path: "/fake/shim", handshake: SessionBackendTests.info(["restart", "group-set", "stop"]))
        XCTAssertFalse(AgentRemoteActions.menu(far, store: r.store).contains { if case .item(_, true, .restart) = $0 { true } else { false } })
        XCTAssertEqual(m.farMoveMenu(try XCTUnwrap(m.row(Self.far))), [])
        XCTAssertTrue(m.runFar(.restart, far) != nil && m.moveFar("WORK", far) != nil)
        XCTAssertEqual(r.run.calls.count, 0)
    }

    private func moves(_ m: AgentWindowModel, _ store: AgentIslandStore, _ id: AgentSidebar.RowID = AgentRemoteMoveTests.far) throws -> [String] {
        let menu = AgentRowMenu.snapshot(try XCTUnwrap(m.row(id)), store: store, model: m).move
        guard case let .submenu("Move to group", true, items)? = menu.first else { return menu.isEmpty ? [] : ["?"] }
        return items.map {
            switch $0 {
            case let .item(t, on, checked, .moveToGroup(g)): "\(t)\(on ? "" : " off")\(checked == true ? " *" : "") > \(g ?? "auto")"
            case .divider: "-"
            default: "?"
            }
        }
    }

    func testTheMoveMenuHasThatMacsGroupsAndAutomaticOnlyWhenSetByHand() throws {
        let dash = "-x (\(AgentIsland.dashNameText)) off > -x"
        for (json, want) in [(Self.both(), ["WORK > WORK", "Night > Night", dash]),
                             (Self.both("work"), ["WORK * > WORK", "Night > Night", dash]),
                             (Self.both("Night", hand: "Night"), ["WORK > WORK", "Night * > auto", dash, "-", "Automatic (by name) > auto"])] {
            let r = rig(json)
            XCTAssertEqual(try moves(r.m, r.store), want)
            XCTAssertEqual(try moves(r.m, r.store, Self.third), ["Work * > Work", "Day > Day"], "the other Mac's own")
            r.m.close()
        }
        let silent = rig("[\(Self.row())]")
        defer { silent.m.close() }
        XCTAssertEqual(try moves(silent.m, silent.store), [], "a Mac that has not said its groups")
        let block = rig(Self.list([Self.row(), Self.row(name: "view", more: #","block":{"type":"review","beside":"api"}"#)]))
        defer { block.m.close() }
        block.store.agentBlocks = true
        block.m.refresh()
        let child = try XCTUnwrap(block.m.row(.remote(host: "studio.local", name: "view")))
        XCTAssertTrue(child.block != nil, "control")
        XCTAssertEqual(block.m.farMoveMenu(child), [], "a block's place comes from its agent")
    }

    // MARK: Move by menu

    func testAMoveIsTheExactCallAndShowsAtOnceUntilItsMacSaysMore() throws {
        let r = rig(), m = r.m
        defer { m.close() }
        XCTAssertEqual(place(m), "Sessions", "control")
        m.runMove(.moveToGroup("work"), far: try remote(m))
        XCTAssertEqual(r.run.args, [["--host", "studio.local", "--group-set", "api", "WORK", "--json"]], "that Mac's spelling")
        XCTAssertEqual(r.run.calls.last?.key, Self.farKey)
        XCTAssertEqual(AgentRemoteActions.bound(.move), DchActionRunner.bound + 60)
        XCTAssertEqual(place(m), "group:w1", "at once, one group by name")
        XCTAssertEqual(place(m, Self.here), "Sessions", "this Mac's of that name stays")
        take(r, Self.both(), after: 30)
        XCTAssertEqual(place(m), "group:w1", "no answer yet: a list from before does not take it back")
        try answer(r, 0, Self.moved)
        XCTAssertTrue(m.farNotice(try remote(m)) == nil)
        take(r, Self.both())
        XCTAssertEqual(place(m), "group:w1", "a list asked before the answer")
        take(r, Self.both(), after: AgentRemoteActions.moveSettle)
        XCTAssertEqual(place(m), "Sessions", "its Mac still says so later: the list wins")
        m.runMove(.moveToGroup("WORK"), far: try remote(m))
        try answer(r, 1, Self.moved)
        take(r, Self.both("Night", hand: "Night"))
        XCTAssertEqual(place(m), "farGroup:night", "moved elsewhere there")
        take(r, Self.both())
        XCTAssertEqual(place(m), "Sessions", "and the sent one is gone for good")
        XCTAssertEqual(r.run.local, [])
    }

    func testARefusedMoveGoesBackWithAWord() throws {
        let r = rig(Self.both("Night")), m = r.m
        defer { m.close() }
        let cases: [(DchActionResult, String?)] = [
            (Self.old("--group-set"), "Couldn't move to the group: studio needs a newer Prosper or dch"),
            (Self.said(4, [], ["dch: studio.local refused: n\u{202E}o"]), nil),
            (Self.down, "Move to group: no answer from studio, it may have moved"),
            (Self.said(-1, [], [], stopped: true), "Move to group: no answer from studio, it may have moved"),
            (Self.said(1, [Self.line("failed", "no_group")]), AgentIsland.noGroupText),
            (Self.said(1, [Self.line("failed", "no_session")]), "That session is no longer running"),
            (Self.said(1, [Self.line("failed", "io_error")]), "Couldn't save the group: dch could not write it"),
            (Self.said(1), "Couldn't move to the group: dch exited 1"),
        ]
        for (i, (res, words)) in cases.enumerated() {
            m.runMove(.moveToGroup("WORK"), far: try remote(m))
            XCTAssertEqual(place(m), "group:w1", "\(i)")
            try answer(r, i, res)
            XCTAssertEqual(place(m), "farGroup:night", "back: \(res)")
            let said = try XCTUnwrap(m.farNotice(try remote(m)))
            if let words { XCTAssertEqual(said, words) }
            XCTAssertFalse(said.unicodeScalars.contains("\u{202E}"), said)
            XCTAssertTrue(AgentRemoteActions.isMoveWord(said), said)
        }
        m.runMove(.moveToGroup("WORK"), far: try remote(m))
        try answer(r, cases.count, Self.said(7, [#"{"name":"api","group":"WORK","result":"ok"}"#]))
        XCTAssertEqual(place(m), "group:w1", "it said ok before the link went")
        XCTAssertTrue(m.farNotice(try remote(m)) == nil, "the old word goes with the move that worked")
    }

    func testAutomaticOnlyWhenSetByHandAndASecondMoveStandsOverTheFirst() throws {
        let r = rig(Self.both("Night")), m = r.m
        defer { m.close() }
        m.runMove(.moveToGroup(nil), far: try remote(m))
        XCTAssertEqual(r.run.calls.count, 0, "by pattern: nothing to clear")
        XCTAssertTrue(m.refusalText(Self.far) == nil)
        m.runMove(.moveToGroup("Here"), far: try remote(m))
        XCTAssertEqual(m.refusalText(Self.far), AgentIsland.noGroupText, "a group only this Mac has")
        m.runMove(.moveToGroup("WORK"), far: try remote(m))
        try answer(r, 0, Self.moved)
        m.runMove(.moveToGroup(nil), far: try remote(m))
        XCTAssertEqual(r.run.args.last, ["--host", "studio.local", "--group-set", "api", "--auto", "--json"])
        XCTAssertEqual(place(m), "Sessions")
        take(r, Self.both("WORK", hand: "WORK"))
        XCTAssertEqual(place(m), "Sessions", "the list of the first move does not undo the second")
        try answer(r, 1, Self.old("--group-set"))
        XCTAssertEqual(place(m), "group:w1", "refused: where the first put it")
        take(r, Self.list([Self.row("mini.local", "Work")]))
        m.runMove(.moveToGroup("WORK"), far: AgentSidebar.Remote(host: "studio.local", name: "api", alias: "", stale: false, cwd: nil))
        XCTAssertEqual(m.dirLine?.text, "Not run: api is no longer listed on studio")
        XCTAssertEqual(r.run.calls.count, 2)
    }

    // MARK: Move by drag

    private func token(_ id: AgentSidebar.RowID = AgentRemoteMoveTests.far) throws -> String { try XCTUnwrap(AgentWindowModel.dragToken(id)) }

    func testADropFollowsTheLocalRulesOnTheGroupsOfItsOwnMac() throws {
        let view = Self.row(name: "v", more: "")
        let r = rig(Self.list([Self.row("studio.local", "Night", hand: "Night"), view, Self.row("mini.local", "Work"), Self.row("mini.local", "Day", name: "d")])), m = r.m
        defer { m.close() }
        XCTAssertEqual(m.sections.map(\.id), ["Sessions", "group:w1", "group:h1", "farGroup:day", "farGroup:night"], "control")
        let v = AgentSidebar.RowID.remote(host: "studio.local", name: "v")
        for (id, section) in [(Self.far, "group:h1"), (Self.far, "farGroup:day"), (Self.far, "farGroup:night"), (Self.far, "History"),
                              (v, "Sessions"), (Self.third, "group:w1"), (Self.third, "farGroup:night"), (Self.third, "Sessions")] {
            XCTAssertFalse(m.groupDrop(try token(id), onto: section), "\(id) \(section)")
        }
        XCTAssertFalse(m.groupDrop("remote(", onto: "group:w1"))
        XCTAssertTrue(r.run.calls.isEmpty && m.refusal == nil && m.dirLine == nil, "refused without a word")
        XCTAssertFalse(m.groupDrop(try token(Self.here), onto: "farGroup:night"), "a session of this Mac")
        XCTAssertEqual(r.run.local, [])
        XCTAssertTrue(m.groupDrop(try token(v), onto: "farGroup:night"))
        XCTAssertEqual(r.run.args.last, ["--host", "studio.local", "--group-set", "v", "Night", "--json"])
        XCTAssertEqual(place(m, v), "farGroup:night")
        XCTAssertTrue(m.groupDrop(try token(), onto: "Sessions"))
        XCTAssertEqual(r.run.args.last, ["--host", "studio.local", "--group-set", "api", "--auto", "--json"])
        XCTAssertEqual(place(m), "Sessions")
        try answer(r, 1, Self.moved)
        XCTAssertTrue(m.groupDrop(try token(), onto: "group:w1"))
        XCTAssertEqual(r.run.args.last, ["--host", "studio.local", "--group-set", "api", "WORK", "--json"])
        XCTAssertEqual(m.groupDrop(try token(Self.here), onto: "group:w1"), false, "control: no groups from its own dch, as before")
    }

    func testADropOfASessionGoneMeanwhileOrABusyOneMovesNothing() throws {
        let r = rig(Self.both("Night")), m = r.m
        defer { m.close() }
        let t = try token()
        r.run.free = false
        XCTAssertTrue(m.groupDrop(t, onto: "group:w1"))
        XCTAssertEqual(m.refusalText(Self.far), Self.busy)
        XCTAssertEqual(place(m), "farGroup:night")
        r.run.free = true
        m.refusal = nil
        m.remotes.unwant(.window)
        XCTAssertFalse(m.groupDrop(t, onto: "group:w1"), "nobody asks for the list: it says nothing of now")
        m.remotes.want(.window)
        take(r, Self.list([Self.row("mini.local", "Work")]))
        XCTAssertFalse(m.groupDrop(t, onto: "group:w1"))
        XCTAssertTrue(r.run.calls.isEmpty && m.refusal == nil && r.run.local.isEmpty)
    }

    func testADragLightsOnlyWhatTakesItAndALocalOneNoGroupOfAnotherMac() throws {
        let r = rig(Self.list([Self.row(), Self.row("studio.local", "Night", name: "n"), Self.row("mini.local", "Day")])), m = r.m
        defer { m.close() }
        m.groupUnfoldAfter = { _, _ in }
        func lit(_ id: AgentSidebar.RowID) throws -> [String] {
            let src = AgentRowDragSourceView()
            src.token = try token(id)
            src.started(m.dragHints)
            defer { src.ended() }
            return m.sections.map(\.id).filter {
                m.groupDropOver($0)
                defer { m.groupDropExit($0) }
                XCTAssertEqual(m.dragHints.group == $0, m.groupTakes($0) && !m.dragHints.groupless, $0)
                return m.dragHints.group == $0
            }
        }
        XCTAssertEqual(try lit(Self.far), ["group:w1", "farGroup:night"])
        XCTAssertEqual(try lit(Self.third), ["group:w1"])
        XCTAssertEqual(try lit(Self.here), ["Sessions", "group:w1", "group:h1"], "as before")
        XCTAssertTrue(m.dragHints.token == nil && m.dragHints.only == nil, "nothing left of a drag")
        r.store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 306, 0])
        XCTAssertEqual(try lit(Self.far), [], "a dch here that sends no move")
    }

    func testTheHeadersMarkedInADragAreThoseThatTakeIt() throws {
        final class Seen { var on: [String: Bool] = [:] }
        let seen = Seen(), r = rig(Self.list([Self.row(), Self.row("studio.local", "Night", name: "n"), Self.row("mini.local", "Day")])), m = r.m
        AgentGroupDropHint.probe = { seen.on[$0] = $1 }
        defer { AgentGroupDropHint.probe = nil; m.close() }
        for reduce in [false, true] {
            let size = CGSize(width: AgentWindowModel.fullSidebarWidth, height: 900)
            let (win, host) = AXTreeSupport.hosted(AgentSidebarView(model: m).frame(width: size.width, height: size.height)
                .environment(\._accessibilityReduceMotion, reduce), size)
            defer { win.contentView = nil; win.close() }
            let spin = { for _ in 0..<6 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
            for (id, want) in [(Self.far, ["Night", "Work"]), (Self.here, ["Here", "Work"])] {
                spin()
                m.dragHints.begin(try token(id))
                spin()
                XCTAssertEqual(seen.on.filter(\.value).keys.sorted(), want, "\(id), reduce \(reduce)")
                m.dragHints.end()
                spin()
                XCTAssertEqual(seen.on.filter(\.value).count, 0)
            }
            XCTAssertFalse(win.isVisible)
        }
    }

    func testWithoutGroupTabsHereTheMenuStillMovesItThere() throws {
        let r = rig(Self.both("Night", hand: "Night")), m = r.m
        defer { m.close() }
        r.store.groupTabs = false
        r.store.sessionGroups = []
        m.refresh()
        XCTAssertEqual(place(m), "Sessions", "control")
        m.runMove(.moveToGroup("WORK"), far: try remote(m))
        XCTAssertEqual(r.run.args.last, ["--host", "studio.local", "--group-set", "api", "WORK", "--json"])
        XCTAssertEqual(place(m), "Sessions")
        XCTAssertEqual(try remote(m).group, .named("WORK"))
    }
}
