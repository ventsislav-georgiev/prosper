import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3543: "Ask before Ending a Program". The programs are made up, and a signal is written down and goes nowhere.
@MainActor
final class ProcessEndRuleTests: XCTestCase {
    private func program(_ pid: Int32, parent: Int32 = 500, name: String? = nil, path: String? = "/opt/tools/x", user: uid_t = geteuid()) -> ProcessRow {
        ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: parent, userID: user, user: "example", state: .running, nice: 0,
                   name: name ?? "p\(pid)", path: path, numbers: nil, rates: nil)
    }
    /// 8 > 9; 20 > 21 (a session) > 22
    private lazy var editor = program(8, parent: 1, name: "editor", path: "/Applications/Editor.app/Contents/MacOS/editor")
    private lazy var helper = program(9, parent: 8, name: "helper")
    private lazy var terminal = program(20, parent: 1, name: "terminal", path: "/Applications/Terminal.app/Contents/MacOS/terminal")
    private lazy var all = [editor, helper, terminal, program(21, parent: 20, name: "dch"), program(22, parent: 21, name: "shell")]

    private func why(_ row: ProcessRow, _ action: ProcessAction = .end, asks: Bool = false, in list: [ProcessRow]? = nil, isNeeded: Bool = false) -> ProcessEndRule.Why? {
        ProcessEndRule.why(action, tree: false, rows: [row], count: 1, in: list ?? all + [row], asks: asks, own: 4242, isNeeded: { _ in isNeeded })
    }

    func testEachCaseOfTheRule() {
        XCTAssertTrue(why(editor) == nil, "an app of the person, though launchd started it")
        XCTAssertTrue(why(helper, .suspend) == nil)
        XCTAssertTrue(why(helper, .lower(10)) == nil)
        XCTAssertEqual(why(editor, asks: true), .always)
        XCTAssertEqual(why(editor, .forceEnd), .force)
        XCTAssertEqual(why(editor, .restart), .restart)
        XCTAssertEqual(ProcessEndRule.why(.end, tree: true, rows: [editor], count: 1, in: all, asks: false, isNeeded: { _ in false }), .tree)
        XCTAssertEqual(ProcessEndRule.why(.end, tree: false, rows: [editor, helper], count: 2, in: all, asks: false, isNeeded: { _ in false }), .several)
        XCTAssertEqual(ProcessEndRule.why(.end, tree: false, rows: [editor], count: 2, in: all, asks: false, isNeeded: { _ in false }), .several, "the other one has ended")
        XCTAssertEqual(why(program(4242)), .prosper)
        XCTAssertEqual(why(program(30, path: "/usr/libexec/indexer")), .system)
        XCTAssertEqual(why(program(30, user: 0)), .otherUser, "root")
        XCTAssertEqual(why(program(30, user: geteuid() &+ 1)), .otherUser)
        XCTAssertEqual(why(program(30, path: nil)), .unknown)
        XCTAssertEqual(why(program(30, path: "")), .unknown)
        XCTAssertEqual(why(program(30), in: all), .unknown, "it is not in the reading")
        XCTAssertEqual(why(program(30, parent: 1)), .job)
        XCTAssertEqual(why(terminal), .session, "a session runs below it")
        XCTAssertEqual(all.suffix(2).map { why($0) }, [.session, .session], "the session itself, and what runs in it")
        var row = program(30)
        row.session = ProcessRowSession(name: "api", master: editor.id)
        XCTAssertEqual(why(row), .session)
        XCTAssertEqual(why(editor, isNeeded: true), .needed)
        let round = [program(40, parent: 41), program(41, parent: 40)]
        XCTAssertTrue(round.first.map { why($0, in: round) } == .some(nil), "parents that go round end")
    }

    private func actions(_ fake: FakeSignals, asks: Bool = false) -> ProcessActions {
        let actions = ProcessActions(signals: fake.signals, pause: { _ in try await Task.sleep(for: .seconds(3_600)) })
        actions.asks = { asks }
        actions.take(all, [])
        addTeardownBlock { @MainActor in fake.isHeld = false; actions.stop() }
        return actions
    }

    func testOneOrdinaryProgramActsAtOnceAndTheRestIsAsked() {
        let fake = FakeSignals(all), actions = actions(fake)
        var said: [String] = []
        actions.announce = { said.append($0) }
        actions.ask(.end, [helper.id])
        XCTAssertTrue(actions.question == nil)
        XCTAssertEqual(fake.sent, ["9 TERM"])
        XCTAssertEqual(said, ["End helper (9)"])
        actions.ask(.suspend, [helper.id])
        XCTAssertEqual(fake.sent, ["9 TERM", "9 STOP"])
        for ask in [{ actions.ask(force: true, [self.helper.id]) }, { actions.ask(.end, tree: true, [self.editor.id]) }, { actions.ask(.end, [self.editor.id, self.helper.id]) },
                    { actions.ask(.end, [self.terminal.id]) }] as [() -> Void] {
            ask()
            XCTAssertTrue(actions.question != nil)
            XCTAssertEqual(fake.sent.count, 2, "nothing before the answer")
            actions.answer(false)
        }
        func dots(_ action: ProcessAction, tree: Bool = false, _ id: ProcessIdentity) -> Bool {
            ProcessTableController.actionItem(action, tree: tree, [id], actions) { _ in }.title.hasSuffix("\u{2026}")
        }
        XCTAssertEqual([dots(.end, helper.id), dots(.forceEnd, helper.id), dots(.end, tree: true, editor.id), dots(.end, terminal.id)], [false, true, true, true])
        fake.end(9)
        actions.ask(.end, [helper.id])
        XCTAssertEqual(fake.sent.count, 2, "it has ended meanwhile")
    }

    func testSwitchedOnAllIsAsked() {
        let fake = FakeSignals(all), actions = actions(fake, asks: true)
        actions.ask(.end, [helper.id])
        XCTAssertTrue(actions.question != nil)
        XCTAssertEqual(fake.sent, [])
    }

    /// The windows of single programs have not every program: they read before they act.
    func testAWindowOfOneProgramLooksFirst() async {
        let fake = FakeSignals(all), actions = actions(fake)
        actions.readsBelow = true
        actions.take([terminal, helper], [])
        actions.ask(.end, [terminal.id])                    // that reading has no session
        await eventually("it asks without a list") { actions.question != nil }
        actions.answer(false)
        fake.listed = all
        actions.ask(.end, [terminal.id])
        await eventually("it asks: a session runs below it") { actions.question != nil }
        XCTAssertEqual(fake.sent, [])
        actions.answer(false)
        fake.isHeld = true
        let lists = fake.lists
        actions.ask(.end, [helper.id])
        actions.ask(.end, [helper.id])
        await eventually("it reads") { fake.lists > lists }
        XCTAssertEqual(fake.sent, [])
        fake.isHeld = false
        await eventually("ended") { !fake.sent.isEmpty }
        XCTAssertEqual(fake.sent, ["9 TERM"], "pressed twice, once")
        XCTAssertTrue(actions.question == nil)
        fake.isHeld = true
        let before = fake.lists
        actions.ask(.end, [helper.id])
        await eventually("it reads again") { fake.lists > before }
        actions.stop()
        fake.isHeld = false
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(fake.sent, ["9 TERM"], "the window closed meanwhile")
    }
}
