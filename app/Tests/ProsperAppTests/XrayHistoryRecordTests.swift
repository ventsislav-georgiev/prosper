import XCTest
import SwiftUI
@testable import ProsperApp
@testable import ProsperDCH

/// #2073 (OQ-208): a local History row opens X-ray on its ended record, read only. dch README "X-ray queries": `<n>` may
/// be "a History record name, `<file>.json`: that ended record ... answered from History only and never reads a live
/// ring"; dch 1.174.0 reads ended Codex records too. Pure rows and a fake runner: no dch, no process, no window.
@MainActor
final class XrayHistoryRecordTests: XCTestCase {

    static let dir = "/tmp/dch-test"
    static func record(_ name: String = "api", file: String = "api", dir: String = dir) -> DchHistoryRecord {
        var r = DchHistoryRecord(key: AgentSessionKey(dir: dir, name: name), cwd: "/Users/example/api", ended: 1_790_000_000,
                                 end: "exit 0", file: file)
        r.agent = DchHistoryRecord.Agent(kind: "claude", sessionID: "0b7c2f3e-1111-2222-3333-444455556666")   // #2196: a Claude's record
        return r
    }
    static func historyRow(_ r: DchHistoryRecord = record()) -> AgentSidebar.Row { AgentSidebar.row(r, now: 1_790_000_600) }
    static let gate = XrayTarget.recordMinimum

    override func tearDown() { XrayPanels.probed = nil }

    /// Red at base: XrayTarget.of had no History branch (XrayPanel.swift:30-31 `?? row?.remote.map ...`), so a History
    /// row gave nil. Mutant record-target-bare-name, record-flag-off.
    func testAHistoryRowYieldsItsRecordFileTarget() throws {
        let t = try XCTUnwrap(XrayTarget.of(Self.historyRow(), version: Self.gate))
        XCTAssertEqual(t, XrayTarget(name: "api.json", dir: Self.dir, record: true))
        XCTAssertTrue(t.record, "read only")
        XCTAssertEqual(t.args("tasks"), ["--xray", "api.json", "--tasks", "--json"])
        XCTAssertEqual(t.chaptersArgs, ["--xray", "api.json", "--json"])
        XCTAssertEqual(t.env["DCH_SOCKET_DIR"], Self.dir, "the record's own socket dir, as --history listed it")
        let aside = try XCTUnwrap(XrayTarget.of(Self.historyRow(Self.record(file: "api.1790000000")), version: [1, 214, 0]))
        XCTAssertEqual(aside.name, "api.1790000000.json", "an aside record by its own file, never the name's newest")
    }

    /// Below dch 1.174.0 or with no probe: no target, so no button, menu item or chord. Mutant record-gate-off.
    func testBelowTheGateAHistoryRowHasNoTarget() {
        XCTAssertTrue(XrayTarget.of(Self.historyRow(), version: [1, 173, 9]) == nil, "below the gate")
        XCTAssertTrue(XrayTarget.of(Self.historyRow(), version: nil) == nil, "no probe yet")
        XCTAssertTrue(XrayTarget.of(Self.historyRow(), version: Self.gate) != nil, "at the gate")
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: [1, 173, 0])
        XCTAssertTrue(XrayTarget.of(Self.historyRow()) == nil, "the probed dch decides")
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: Self.gate)
        XCTAssertTrue(XrayTarget.of(Self.historyRow()) != nil)
    }

    /// No file (a bare name reads a live session first), a flag-shaped file, and a remote record (the host's dch version is
    /// unknown here): no target. Mutant record-remote-allowed, record-empty-file.
    func testRecordsDchCannotNameExactlyHaveNoTarget() {
        XCTAssertTrue(XrayTarget.of(Self.historyRow(Self.record(file: "")), version: Self.gate) == nil, "no file")
        XCTAssertTrue(XrayTarget.of(Self.historyRow(Self.record(file: "-k")), version: Self.gate) == nil, "a flag")
        let remote = Self.record(dir: "@example-host")
        XCTAssertTrue(XrayTarget.of(AgentSidebar.row(remote, now: 1_790_000_600, stale: false, action: nil), version: Self.gate) == nil)
        XCTAssertTrue(XrayTarget.of(Self.historyRow(remote), version: Self.gate) == nil, "an @host dir without the host slot")
    }

    /// A live row and a remote row read as before, at any version, never as records.
    func testLiveAndRemoteRowsAreUnchanged() {
        var s = AgentSession(key: AgentSessionKey(dir: Self.dir, name: "api"), alias: "", activity: 0, state: .idle, agents: 0)
        s.claudeSessionID = "11111111-2222-3333-4444-555555555555"
        var live = AgentSidebar.Row(id: .live(s.key), title: "api", state: .idle, detail: "", age: "", prs: [])
        live.session = s
        for v in [nil, [1, 78, 0], Self.gate] as [[Int]?] {
            XCTAssertEqual(XrayTarget.of(live, version: v), XrayTarget(name: "api", dir: Self.dir))
            XCTAssertEqual(XrayTarget.of(XrayRemoteTabsTests.remoteRow, version: v), XrayTarget(name: "example-host:api", dir: nil))
        }
        XCTAssertTrue(XrayTarget.of(nil, version: Self.gate) == nil)
    }

    /// The drawer on a record is read only: an answerable Questions read (dch at --answer's version, the header's
    /// answer:true) shows no Answer button, opens no editor and runs no `--answer`; the same panel on the live session
    /// does (non-vacuous). Red without `!target.record` in answerShown (XrayAnswer.swift:66). Mutant record-answer-shown.
    func testARecordDrawerOffersNoAnswer() async throws {
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        let target = try XCTUnwrap(XrayTarget.of(Self.historyRow(), version: XrayPanelModel.answerDch))
        let rec = XrayAnswerTests.Recorder((0, Data(#"{"answered":true,"id":"OQ-7"}"#.utf8)))
        func panel(_ t: XrayTarget) -> XrayPanelModel {   // XrayAnswerTests.panel's setup
            let p = XrayPanelModel(target: t, tab: .questions)
            p.now = { XrayChaptersTests.base }
            p.takeQuestions((0, XrayAnswerTests.out()))
            p.dch = "/fake/dch"
            p.run = rec.run
            return p
        }
        XCTAssertTrue(panel(XrayChaptersTests.local).answerShown, "the live session's drawer answers")
        let p = panel(target)
        XCTAssertTrue(p.questions?.answerable == true, "dch offered an answer")
        XCTAssertFalse(p.answerShown, "no Answer slot on a record (taskList's `answers`)")
        let q = try XCTUnwrap(p.questions?.tasks.first { $0.id == "OQ-7" })
        p.openAnswer(q)
        p.answerText = "9090"
        p.sendAnswer()
        await p.answerTask?.value
        await p.reading?.value
        XCTAssertTrue(p.answerQuestion == nil, "no editor")
        XCTAssertFalse(p.canSend)
        XCTAssertEqual(rec.count("--answer"), 0, "no write ran for the record")
    }

    /// The Refs rows resolve relative paths against XrayPanels.cwd: on a History record that is the record's own cwd, not
    /// the focused runtime's transcript's. Mutant record-cwd-dropped.
    func testARecordTargetsCwdIsTheRecordsOwn() throws {
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        store.history = [Self.record()]
        let m = AgentWindowModel(lastLive: AgentLastLiveHome(), layouts: nil)
        m.now = { AgentWindowD1Tests.now }
        m.bind(store)
        m.setVisible(true)
        defer { m.close() }
        m.select(.history(AgentSessionKey(dir: Self.dir, name: "api")))
        let (model, probed) = (XrayPanels.model, XrayPanels.probed)
        defer { XrayPanels.model = model; XrayPanels.probed = probed }
        XrayPanels.model = { [weak m] _ in m }
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: Self.gate)
        let row = try XCTUnwrap(m.selectedRow)
        let target = try XCTUnwrap(XrayTarget.of(row))
        XCTAssertTrue(target.record)
        XCTAssertEqual(XrayPanels.cwd(m.layout.focused, target), "/Users/example/api")
    }

    /// F1: a History pane drawn before the dch probe lands gets its X-ray button when it lands. The target is computed in
    /// XrayRecordDock (observes XrayPanels.shared), not in AgentDetailView (does not). Red with the target computed in
    /// the parent again: the hosted pane is not redrawn by the publish, so the button never appears. Mutant record-target-in-parent.
    func testAHistoryPaneGetsItsXrayButtonWhenTheProbeLandsAfterTheFirstDraw() throws {
        _ = ThemeStore.shared
        let store = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        store.history = [Self.record()]
        let m = AgentWindowModel(lastLive: AgentLastLiveHome(), layouts: nil)
        m.now = { AgentWindowD1Tests.now }
        m.bind(store)
        m.setVisible(true)
        defer { m.close() }
        m.select(.history(AgentSessionKey(dir: Self.dir, name: "api")))
        let (model, probe) = (XrayPanels.model, XrayPanels.probed)
        defer { XrayPanels.model = model; XrayPanels.probed = probe }
        XrayPanels.model = { [weak m] _ in m }
        XrayPanels.probed = nil
        let restoreAX = AXTreeSupport.axOn()
        defer { restoreAX() }
        let size = CGSize(width: 800, height: 500)
        let host = NSHostingView(rootView: AgentDetailView(model: m, transcript: m.transcript, scrolls: false)
            .environment(\.agentPaneID, m.layout.focused).frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        defer { win.contentView = nil; win.close() }
        win.contentView = host
        host.layoutSubtreeIfNeeded()
        func button(_ present: Bool) -> Bool {
            let tree = AXTreeSupport.poll(host) { ($0.contains { $0.named(AgentXrayButton.label) }) == present }
            return tree.contains { $0.named(AgentXrayButton.label) && !$0.ignored }
        }
        XCTAssertFalse(button(false), "no probe yet: no X-ray button on the record")
        XrayPanels.publish(DchCommand.Binary(path: "/fake/dch", version: Self.gate))   // what warm's Task does
        XCTAssertTrue(button(true), "the probe landed: the same pane gets the button")
        XCTAssertFalse(win.isVisible, "never on screen")
    }
}
