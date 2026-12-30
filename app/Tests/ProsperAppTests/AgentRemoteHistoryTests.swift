import AppKit
import ProsperTerminal
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3289: History of another Mac: Resume (no message), Pin, Unpin and Remove there, the pane that follows its Resume, and
/// the pane whose session ended. Fakes only: JSON answers and a recording runner seam; no dch, no host, no window shown.
@MainActor
final class AgentRemoteHistoryTests: XCTestCase {
    private typealias Rig = AgentWindowRemoteHistoryTests
    private typealias Lister = AgentWindowRemoteRowsTests.Lister

    private static let now = AgentWindowD1Tests.now
    private static let api = AgentSessionKey(dir: "@studio", name: "api")
    private static let farAPI = AgentSidebar.RowID.remote(host: "studio", name: "api")

    private static func live(_ name: String, _ host: String = "studio", stale: Bool = false) -> String {
        #"{"name":"\#(name)","alias":"","host":"\#(host)","state":"idle","stale":\#(stale),"cwd":"/Users/example/far"}"#
    }
    private static func rec(_ name: String, _ host: String = "studio", file: String? = nil, ended: TimeInterval = now - 600,
                            pinned: Bool = false, stale: Bool = false) -> String {
        #"{"name":"\#(name)","alias":"","cwd":"/Users/example/far","started":100,"ended":\#(Int(ended)),"end":"exit 0","file":"\#(file ?? name)","#
            + #""pinned":\#(pinned),"host":"\#(host)","stale":\#(stale)}"#
    }
    private static func list(_ rows: String...) -> String { "[" + rows.joined(separator: ",") + "]" }

    @MainActor
    private final class Bench {
        let m: AgentWindowModel, store: AgentIslandStore, log: Rig.Log, verbs = Rig.Verbs(), lister: Lister, history: Lister
        var after: [@MainActor () -> Void] = []
        init(_ live: String, _ records: String) {
            (lister, history) = (Lister(live), Lister(records))
            (m, store, log) = Rig().model(history, verbs: verbs, lister: lister)
            m.remoteAfter = { [weak self] _, work in self?.after.append(work) }
        }
        var args: [[String]] { verbs.calls.map(\.args) }
        func record(_ id: String, _ host: String = "studio") throws -> DchHistoryRecord {
            try XCTUnwrap(m.row(.history(AgentSessionKey(dir: "@" + host, name: id)))?.record, id)
        }
        /// Both answers anew, as a later poll brings them.
        func come(_ live: String? = nil, _ records: String? = nil) {
            if let live { lister.answer(live) }
            if let records { history.answer(records) }
            log.clock += AgentWindowModel.remoteHistoryEvery + 1
            m.refresh()
        }
        func answer(_ status: Int32, _ line: String) throws {
            try XCTUnwrap(verbs.done)(AgentIsland.actionResult(status: status, output: Data((line + "\n").utf8)))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        func resumed(as name: String) throws {
            try answer(0, #"{"name":"api.json","as":"\#(name)","result":"ok","reason":"","detail":"","session_id":"","running":true}"#)
        }
        func text(_ id: String) -> String? {
            let key = AgentSessionKey(dir: "@studio", name: id)
            return m.refusalText(.history(key)) ?? m.remoteResumeText[key]
        }
    }

    private func bench(_ records: String) -> Bench { bench("[]", records) }
    private func bench(_ live: String, _ records: String) -> Bench {
        let b = Bench(live, records)
        addTeardownBlock { @MainActor in b.m.close() }
        return b
    }

    // MARK: R43, R44: what is sent

    func testEachVerbNamesThisOneRecordOnItsOwnMac() throws {
        let b = bench(Self.list(Self.rec("api"), Self.rec("api", file: "api.1700000000", ended: Self.now - 900), Self.rec("api", "mini"),
                                Self.rec("kept", pinned: true)))
        b.store.history = [DchHistoryRecord(key: AgentSessionKey(dir: Rig.dir, name: "api"), ended: Self.now - 600, end: "exit 0", file: "api")]
        b.m.act(.resumeNoMessage, try b.record("api"))
        b.m.act(.pin, try b.record("api"))
        b.m.act(.pin, try b.record("kept"))
        b.m.act(.remove, try b.record("api"))
        XCTAssertEqual(b.args.count, 3, "Remove asks first")
        b.m.confirm(true)
        XCTAssertEqual(b.args, [["--host", "studio", "--revive", "api.json", "--no-message", "--json"],
                                ["--host", "studio", "--pin", "api.json", "--json"],
                                ["--host", "studio", "--unpin", "kept.json", "--json"],
                                ["--host", "studio", "--forget", "api.json", "--json"]])
        XCTAssertEqual(b.verbs.calls.last?.dch, "/opt/example/bin/dch")
        XCTAssertTrue(b.verbs.calls.allSatisfy { $0.key.dir == "@studio" }, "never the key of a record here or on a third Mac")
        XCTAssertEqual(b.log.pins, 0, "nothing ran on this Mac")
        XCTAssertEqual(b.store.history.count, 1)
        XCTAssertTrue(b.m.row(.history(AgentSessionKey(dir: "@mini", name: "api"))) != nil)
    }

    func testOfTwoRecordsOfANameTheClickedOneIsNamed() throws {
        let both = Self.list(Self.rec("api"), Self.rec("api", file: "api.1700000000", ended: Self.now - 900))
        let b = bench(both), all = b.m.remoteHistory.map(\.record)
        let older = try XCTUnwrap(all.first { $0.isAside }), own = try XCTUnwrap(all.first { !$0.isAside })
        func args(_ r: DchHistoryRecord) -> [String]? { try? b.m.recordCall(.remove, r).get().args }
        XCTAssertEqual(args(older), ["--host", "studio", "--forget", "api.1700000000.json", "--json"])
        XCTAssertEqual(args(own), ["--host", "studio", "--forget", "api.json", "--json"])
        // A session "api" that runs there has api.json as its own record now; the one moved aside is still that one.
        b.come(Self.list(Self.live("api")))
        XCTAssertTrue(args(own) == nil, "the running session's file")
        XCTAssertEqual(args(older), ["--host", "studio", "--forget", "api.1700000000.json", "--json"])
    }

    func testANameDchCannotTakeIsNeverSentShorter() throws {
        let b = bench(Self.list(Self.rec("api"), Self.rec("api.json"), Self.rec("a:b"), Self.rec("nofile", file: "")))
        b.m.act(.pin, try b.record("api"))
        XCTAssertEqual(b.text("api"), "Not run: " + AgentIsland.ambiguousText)
        b.m.act(.pin, try b.record("a:b"))
        XCTAssertEqual(b.text("a:b"), "Not run: Pin (its name has \":\")")
        b.m.act(.pin, try b.record("nofile"))
        XCTAssertEqual(b.text("nofile"), "Not run: " + AgentWindowControls.unavailable)
        XCTAssertEqual(b.args, [], "no bare name in its place")
        for name in ["-k", "--all"] {
            b.m.act(.pin, DchHistoryRecord(key: AgentSessionKey(dir: "@studio", name: name), file: name))
            XCTAssertTrue(AgentRemoteActions.recordFile(DchHistoryRecord(key: Self.api, file: name), taken: []) == nil, name)
        }
        XCTAssertEqual(b.args, [])
        b.m.act(.pin, try b.record("api.json"))
        XCTAssertEqual(b.args, [["--host", "studio", "--pin", "api.json.json", "--json"]])
    }

    func testARecordThatWentOrChangedIsLeftAlone() throws {
        for later in ["[]", Self.list(Self.rec("api", ended: Self.now - 5))] {
            let b = bench(Self.list(Self.rec("api"))), was = try b.record("api")
            b.come(nil, later)
            for v in [AgentWindowVerb.resume, .resumeNoMessage, .pin, .remove] { b.m.act(v, was) }
            XCTAssertTrue(b.m.confirming == nil, later)
            XCTAssertTrue(b.store.actions.values.contains(AgentRemoteActions.goneText(Self.api)), later)
            // Between the question and the answer.
            let c = bench(Self.list(Self.rec("api")))
            c.m.act(.remove, try c.record("api"))
            XCTAssertTrue(c.m.confirmQuestion != nil)
            c.come(nil, later)
            c.m.confirm(true)
            XCTAssertEqual(b.args + c.args, [], later)
        }
    }

    func testRemoveAsksTheLocalQuestionWithTheMacAndNeverTakesAPinnedOne() throws {
        let b = bench(Self.list(Self.rec("api"), Self.rec("kept", pinned: true)))
        let r = try b.record("api")
        b.m.act(.remove, r)
        var named = r
        named.alias = "api on studio"
        XCTAssertEqual(b.m.confirmQuestion, AgentWindowControls.removeQuestion(named))
        b.m.confirm(false)
        XCTAssertEqual(b.args, [])
        b.m.act(.remove, r)
        b.come(nil, Self.list(Self.rec("api", pinned: true)))
        b.m.confirm(true)
        XCTAssertEqual(b.args, [], "pinned since the question")
        XCTAssertEqual(b.text("api"), "Not run: " + AgentWindowControls.removePinnedTitle)
        XCTAssertTrue(AgentRemoteActions.removeQuestion(DchHistoryRecord(key: Self.api, alias: "a\u{202E}b"), mac: "studio")
            .contains("a\u{202E}b") == false, "outside text")
    }

    func testAStaleListPinsAndRemovesNothing() throws {
        let b = bench(Self.list(Self.rec("api", stale: true)))
        b.m.act(.pin, try b.record("api"))
        XCTAssertEqual(b.text("api"), AgentRemoteActions.staleText(try b.record("api")))
        b.m.act(.remove, try b.record("api"))
        b.m.confirm(true)
        XCTAssertEqual(b.args, [])
    }

    func testTheMenuIsTheLocalOneAndOffWhereDchCannot() throws {
        let b = bench(Self.list(Self.rec("api"))), r = try b.record("api")
        var here = r
        here = DchHistoryRecord(key: AgentSessionKey(dir: Rig.dir, name: "x"), cwd: r.cwd, ended: r.ended, end: r.end, file: "x")
        let menu = AgentRowMenu.snapshot(try XCTUnwrap(b.m.row(.history(r.id))), store: b.store, model: b.m).entries
        XCTAssertEqual(menu, AgentWindowControls.historyMenu(here, store: b.store))
        XCTAssertTrue(menu.contains(.item(AgentIsland.resumeNoMessageLabel, enabled: true, verb: .resumeNoMessage)))
        b.store.controlDch = DchCommand.Binary(path: "/opt/example/bin/dch", version: [1, 40, 0])
        XCTAssertTrue(AgentWindowControls.notRun(AgentWindowControls.historyMenu(r, store: b.store), .pin) != nil, "no --host there yet")
        XCTAssertTrue(AgentWindowControls.notRun(AgentWindowControls.historyMenu(here, store: b.store), .pin) == nil, "the local one as before")
    }

    // MARK: The answers

    func testWhatTheOtherDchSaysIsShownAndTheListAskedAnew() throws {
        let refusals = ["dch: studio: does not support --pin (needs dch serve 1.41+)", "dch: studio: unreachable: down"]
        for (i, line) in refusals.enumerated() {
            let b = bench(Self.list(Self.rec("api")))
            b.m.act(.pin, try b.record("api"))
            let read = b.history.calls.count
            try b.answer(i == 0 ? 6 : 7, line)
            XCTAssertTrue(b.text("api")?.contains(line.dropFirst(5)) == true, b.text("api") ?? "nil")
            XCTAssertEqual(b.history.calls.count, read + 1, "asked at once")
            b.m.act(.pin, try b.record("api"))
            XCTAssertTrue(b.text("api") == nil, "a new try clears it")
            try b.answer(0, #"{"name":"api.json","result":"ok","reason":"","detail":""}"#)
            XCTAssertTrue(b.text("api") == nil, "a pin that worked says nothing")
        }
        let b = bench(Self.list(Self.rec("api")))
        b.m.act(.resumeNoMessage, try b.record("api"))
        try b.answer(6, "dch: studio: does not support --revive (needs dch serve --allow-create)")
        XCTAssertTrue(b.text("api")?.contains("--allow-create") == true, b.text("api") ?? "nil")
    }

    func testASecondOneAtOnceSaysBusyAndAFailedRemoveKeepsThePane() throws {
        let b = bench(Self.list(Self.rec("api")))
        b.verbs.answer = false
        b.m.act(.pin, try b.record("api"))
        XCTAssertEqual(b.text("api"), AgentRemoteActions.busyText(.pin))
        b.verbs.answer = true
        b.m.act(.remove, try b.record("api"))
        b.m.confirm(true)
        try b.answer(1, #"{"name":"api.json","result":"failed","reason":"live","detail":"is running"}"#)
        XCTAssertTrue(b.text("api")?.contains("is running") == true, b.text("api") ?? "nil")
        b.come(nil, "[]")
        XCTAssertTrue(b.m.focusedTarget != nil, "that row went by itself: no removal of ours")
    }

    func testAnAnswerAfterTheWindowClosedChangesNothing() throws {
        let b = bench(Self.list(Self.rec("api")))
        b.m.act(.pin, try b.record("api"))
        b.m.close()
        try b.answer(1, #"{"name":"api.json","result":"failed","reason":"x","detail":"y"}"#)
        XCTAssertTrue(b.m.remoteResumeText.isEmpty)
    }

    func testTheLimitOfAPinIsShortAndAResumesStays() {
        XCTAssertEqual(AgentRemoteActions.recordBound(["--host", "h", "--forget", "a.json"]), DchActionRunner.bound + AgentRemoteActions.linkSlack)
        XCTAssertEqual(AgentRemoteActions.recordBound(["--host", "h", "--revive", "--pin"]), AgentWindowModel.remoteReviveBound)
    }

    // MARK: Pin in History on a live row

    func testALiveRowPinsItsOwnRecordAndThenOffersUnpin() throws {
        let b = bench(Self.list(Self.live("api"), Self.live("api", "mini")), "[]")
        var calls: [[String]] = [], dones: [@Sendable (DchActionResult) -> Void] = []
        b.m.farActions.start = { _, _, args, _, _, done in calls.append(args); dones.append(done); return true }
        func title() throws -> String? {
            let r = try XCTUnwrap(b.m.row(Self.farAPI)?.remote)
            return AgentRemoteActions.menu(r, store: b.store).lazy.compactMap { if case let .item(t, _, .pin) = $0 { t } else { nil } }.first
        }
        XCTAssertEqual(try title(), AgentIsland.pinLiveLabel)
        b.m.ask(.pin, far: try XCTUnwrap(b.m.row(Self.farAPI)?.remote))
        XCTAssertEqual(calls, [["--host", "studio", "--pin", "api.json", "--json"]])
        XCTAssertTrue(b.m.confirming == nil && b.log.pins == 0)
        b.m.ask(.pin, far: try XCTUnwrap(b.m.row(Self.farAPI)?.remote))
        XCTAssertEqual(calls.count, 1, "one at a time")
        XCTAssertEqual(b.m.refusalText(Self.farAPI), AgentRemoteActions.busyText(.pin))
        try XCTUnwrap(dones.first)(DchActionResult(status: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(try title(), AgentIsland.unpinLiveLabel)
        XCTAssertTrue(b.m.refusalText(Self.farAPI) == nil)
        XCTAssertTrue(b.store.livePins[AgentSessionKey(dir: "@mini", name: "api")] == nil)
        b.m.ask(.pin, far: try XCTUnwrap(b.m.row(Self.farAPI)?.remote))
        XCTAssertEqual(calls.last, ["--host", "studio", "--unpin", "api.json", "--json"])
        // It ended: History says it itself from now on.
        b.come("[]", Self.list(Self.rec("api")))
        XCTAssertTrue(b.store.livePins[Self.api] == nil)
    }

    // MARK: R45: the pane follows its Resume

    private func follow(_ name: String = "api") throws -> Bench {
        let b = bench(Self.list(Self.rec("api"), Self.rec("docs")))
        b.m.click(.history(Self.api))
        b.m.actInPane(.resume, try b.record("api"))
        XCTAssertTrue(b.m.pendingResume != nil)
        return b
    }

    func testThePaneFollowsItsResumeOnceUnderTheNameDchSaid() throws {
        let b = try follow()
        b.come(Self.list(Self.live("api-2")))
        XCTAssertEqual(b.m.selection, .history(Self.api), "dch has not said the name yet")
        try b.resumed(as: "api-2")
        XCTAssertEqual(b.m.selection, .remote(host: "studio", name: "api-2"))
        XCTAssertEqual(b.m.terminal.armed, AgentTerminalSpawn.remoteKey(host: "studio", name: "api-2"), "the click on Resume attaches it")
        XCTAssertTrue(b.m.pendingResume == nil, "once")
    }

    func testTheFollowWaitsForTheAnswer() throws {
        let b = try follow()
        b.come(Self.list(Self.live("api")))
        XCTAssertTrue(b.m.terminal.armed == nil && b.m.pendingResume != nil, "listed, but dch has not said it is this one")
        try b.resumed(as: "api")
        XCTAssertEqual(b.m.terminal.armed, AgentTerminalSpawn.remoteKey(host: "studio", name: "api"))
    }

    /// sec-1 F1: "api" runs there; its older record comes back as api-2, and only the message failed.
    func testAResumeWhoseMessageFailedFollowsTheNameDchSaidAndNoOther() throws {
        for (said, armed) in [(#""as":"api-2","#, "api-2"), ("", nil)] as [(String, String?)] {
            let b = try follow()
            try b.answer(1, #"{"name":"api.json",\#(said)"result":"failed","reason":"not_idle","detail":"","running":true}"#)
            XCTAssertTrue(b.m.terminal.armed == nil)
            b.come(Self.list(Self.live("api"), Self.live("api-2")))
            // An "api" that runs there now is another session.
            XCTAssertEqual(b.m.terminal.armed, armed.map { AgentTerminalSpawn.remoteKey(host: "studio", name: $0) })
            XCTAssertTrue(b.m.pendingResume == nil)
        }
    }

    func testAResumeFromTheSidebarsMenuFollowsNothing() throws {
        let b = bench(Self.list(Self.rec("api")))
        b.m.act(.resume, try b.record("api"))
        XCTAssertTrue(b.m.pendingResume == nil)
        b.come(Self.list(Self.live("api")))
        try b.resumed(as: "api")
        XCTAssertTrue(b.m.terminal.armed == nil)
    }

    func testTheFollowIsDroppedWhenThePersonGoesOnOrItDoesNotCome() throws {
        let ways: [(String, (Bench) throws -> Void)] = [
            ("another row", { $0.m.click(.history(AgentSessionKey(dir: "@studio", name: "docs"))) }),
            ("a key", { $0.m.typed() }),
            ("hidden", { $0.m.setVisible(false); $0.m.setVisible(true) }),
            ("refused", { try $0.answer(6, "dch: studio: does not support --revive (needs dch serve --allow-create)") }),
            ("too late", { b in try b.resumed(as: "api"); b.after.forEach { $0() } }),
        ]
        for (how, go) in ways {
            let b = try follow()
            try go(b)
            XCTAssertTrue(b.m.pendingResume == nil, how)
            b.come(Self.list(Self.live("api")))
            if how != "refused", how != "too late" { try b.resumed(as: "api") }
            XCTAssertTrue(b.m.terminal.armed == nil, "\(how): nothing attached")
        }
        let b = try follow()
        b.m.close()
        try b.resumed(as: "api")
        XCTAssertTrue(b.m.terminal.armed == nil, "closed")
    }

    func testAnEarlierResumesTimeDoesNotEndALaterOne() throws {
        let b = try follow()
        try b.resumed(as: "api")
        b.m.actInPane(.resume, try b.record("api"))
        b.after.forEach { $0() }
        XCTAssertTrue(b.m.pendingResume != nil)
    }

    // MARK: R46: a pane whose session ended

    private func watched() -> Bench {
        let b = bench(Self.list(Self.live("api")), "[]")
        b.m.click(Self.farAPI)
        b.m.refresh()
        b.store.history = []   // a publish: the pane saw its session
        return b
    }

    func testAnEndedSessionsPaneShowsItsOwnRecordAndResumes() throws {
        let b = watched()
        XCTAssertEqual(b.m.selection, Self.farAPI)
        b.come("[]")
        XCTAssertEqual(b.m.content, .notRunning(Self.api), "no record yet")
        b.come(nil, Self.list(Self.rec("api", ended: Self.now + 1), Self.rec("api", file: "api.1700000000", ended: Self.now - 900),
                              Self.rec("api", "mini", ended: Self.now + 2)))
        XCTAssertEqual(b.m.selection, .history(Self.api))
        XCTAssertTrue(b.m.selectedRow?.record?.file == "api")
        let r = try b.record("api")
        b.m.actInPane(.resume, r)
        XCTAssertEqual(b.args, [["--host", "studio", "--revive", "api.json", "--json"]])
        b.come(Self.list(Self.live("api")), "[]")
        try b.resumed(as: "api")
        XCTAssertEqual(b.m.selection, Self.farAPI)
        XCTAssertEqual(b.m.terminal.armed, AgentTerminalSpawn.remoteKey(host: "studio", name: "api"))
    }

    func testAnEarlierOrStaleRecordIsNotThatSessions() throws {
        for (why, r) in [("ended before it was seen", Self.rec("api", ended: Self.now - 600)),
                         ("another Mac's", Self.rec("api", "mini", ended: Self.now + 1)),
                         ("a list of before", Self.rec("api", ended: Self.now + 1, stale: true))] {
            let b = watched()
            b.come("[]", Self.list(r))
            XCTAssertEqual(b.m.content, .notRunning(Self.api), why)
            XCTAssertEqual(AgentPanePlaceholder.title(b.m.content), "api isn't running", why)
        }
    }

    func testANewSessionOfThatNameIsShownAndNotAttached() throws {
        let b = watched()
        b.come("[]", Self.list(Self.rec("api", ended: Self.now + 1)))
        XCTAssertEqual(b.m.selection, .history(Self.api))
        b.m.terminal.attach(nil, leave: .detach)
        b.come(Self.list(Self.live("api")), Self.list(Self.rec("api", file: "api.1800000001", ended: Self.now + 1)))
        XCTAssertEqual(b.m.selection, Self.farAPI, "the running one, not the record")
        XCTAssertTrue(b.m.terminal.armed == nil, "nobody asked for it")
    }

    func testASightIsOnlyAListedSessionOfNow() {
        let pane = Pane(id: UUID(), target: .remote(host: "studio", name: "api")), layout = UUID()
        let slot = AgentPaneLayout.PaneSlot(layout: layout, pane: pane.id)
        func stamp(on map: AgentPaneLayout.LastLiveMap = [:], _ host: String, stale: Bool = false, fresh: Bool = false) -> LastLive? {
            AgentPaneLayout.stampFar(map, layout: layout, panes: [pane], visible: [pane.id],
                                     sessions: [.init(host: host, name: "api", alias: "", stale: stale, cwd: nil)], at: 5, fresh: fresh)[slot]
        }
        XCTAssertEqual(stamp("studio")?.at, 5)
        XCTAssertTrue(stamp("mini") == nil)
        XCTAssertTrue(stamp("studio", stale: true) == nil)
        XCTAssertEqual(stamp(on: [slot: LastLive(at: 1, claudeSessionID: "")], "studio", fresh: true)?.at, 1)
        XCTAssertEqual(stamp(on: [slot: LastLive(at: 1, claudeSessionID: "")], "studio")?.at, 5)
    }

    // MARK: R47

    func testTheXrayOfAnEndedOneIsItsRecordOnItsMac() throws {
        func target(_ file: String, _ v: [Int]?) -> XrayTarget? {
            let r = DchHistoryRecord(key: Self.api, ended: 5, agent: .init(kind: "claude", sessionID: "11111111-2222-3333-4444-555555555555"), file: file)
            return XrayTarget.of(AgentSidebar.row(r, now: 10, stale: false, action: nil), version: v)
        }
        let t = try XCTUnwrap(target("api.1700000000", XrayTarget.hostMinimum))
        XCTAssertEqual(t.head(dch: XrayTarget.hostMinimum), ["--host", "studio", "--xray", "api.1700000000.json"])
        XCTAssertTrue(t.record, "read only")
        XCTAssertTrue(target("api", [1, 305, 0]) == nil, "host:name could be a record here")
        XCTAssertTrue(target("", XrayTarget.hostMinimum) == nil)
        XCTAssertTrue(target("a:b", XrayTarget.hostMinimum) == nil)
        XCTAssertTrue(target("-k", XrayTarget.hostMinimum) == nil)
    }
}
