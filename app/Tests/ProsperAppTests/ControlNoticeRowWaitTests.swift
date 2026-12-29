import AppKit
import ProsperControl
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperTerminal

/// #3296: a click on the notice of a session just started or resumed on another Mac waits for that Mac's row, then opens
/// it. Fakes only: the window's show, the list call, the clock and the wait's end are seams; no dch, no window on screen.
@MainActor
final class ControlNoticeRowWaitTests: XCTestCase {
    private let base = AgentWindowD1Tests()
    private static let gone = "api on studio is not listed right now. Nothing was opened."
    private static let api = AgentSidebar.RowID.remote(host: "studio", name: "api")

    private final class Rig {
        let m: AgentWindowModel, st: AgentIslandStore
        let lister = AgentWindowRemoteRowsTests.Lister("[]")
        var said: [String] = [], shows = 0, clock: TimeInterval = 100
        var waits: [(delay: TimeInterval, end: @MainActor () -> Void)] = []
        init(_ m: AgentWindowModel, _ st: AgentIslandStore) { (self.m, self.st) = (m, st) }

        @MainActor func click(_ name: String = "api", on host: String = "studio") {
            ControlSessions.open(ControlNoticeSession(name: name, mac: .other(host)))
        }
        /// That Mac's list as dch gives it.
        @MainActor func list(_ rows: (host: String, name: String)...) { m.remoteListed(Data(Self.json(rows).utf8)) }
        static func json(_ rows: [(host: String, name: String)]) -> String {
            "[" + rows.map { #"{"name":"\#($0.name)","alias":"","host":"\#($0.host)","state":"idle","stale":false,"cwd":null}"# }.joined(separator: ",") + "]"
        }
        /// Every wait's time is up, the ones begun before a drop or a second click too.
        @MainActor func timeUp() { waits.forEach { $0.end() } }
        /// Nothing opened by itself and nothing was said, also when the row comes after all.
        @MainActor func ended(_ what: String, line: UInt = #line) {
            let at = m.selection, form = m.newSession
            XCTAssertTrue(m.awaitedRow == nil, what, line: line)
            list(("studio", "api"))
            timeUp()
            XCTAssertEqual(m.selection, at, what, line: line)
            XCTAssertTrue(m.selection != ControlNoticeRowWaitTests.api, what, line: line)
            XCTAssertEqual(m.newSession, form, "\(what): the form stays", line: line)
            XCTAssertEqual(said, [], what, line: line)
        }
    }

    /// A shown window with the sessions "start" (selected) and "web" of this Mac, and no row of another.
    private func rig(_ body: (Rig) throws -> Void) rethrows {
        try base.withNewSessionPrefs {
            let st = base.store([base.session("start", .idle), base.session("web", .idle)])
            let m = base.newSessionModel(st, AgentWindowD1Tests.SpawnCalls())
            defer { m.close() }
            let r = Rig(m, st), lister = r.lister
            m.remoteRun = { args, _ in lister.run(args) }
            m.remoteClock = { [unowned r] in r.clock }
            m.remoteAfter = { [unowned r] in r.waits.append(($0, $1)) }
            m.select(.live(base.paneKey("start")))
            let saved = (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showForPerson, ControlSessions.say)
            defer { (ControlSessions.model, ControlSessions.islandStore, ControlSessions.showForPerson, ControlSessions.say) = saved }
            ControlSessions.model = { m }
            ControlSessions.islandStore = { st }
            ControlSessions.showForPerson = { [unowned r] in r.shows += 1; return m }
            ControlSessions.say = { [unowned r] in r.said.append($0) }
            try body(r)
        }
    }
    private var start: AgentSidebar.RowID { .live(base.paneKey("start")) }

    func testTheRowComesInTimeAndOpensOnce() {
        rig { r in
            r.click()
            XCTAssertEqual(r.shows, 1, "the window comes up at once")
            XCTAssertEqual(r.m.selection, start)
            XCTAssertEqual(r.waits.map(\.delay), [8])
            r.list(("studio", "web"))
            XCTAssertEqual(r.m.selection, start, "a new list without the row")
            XCTAssertTrue(r.m.awaitedRow != nil)
            r.list(("studio", "web"), ("studio", "api"))
            XCTAssertEqual(r.m.selection, Self.api)
            XCTAssertTrue(r.m.terminal.focusPending, "the keys go into its terminal, as a row click's")
            r.m.select(start)
            r.list(("studio", "api"))
            r.timeUp()
            XCTAssertEqual(r.m.selection, start, "once")
            XCTAssertEqual(r.said, [])
        }
    }

    func testTheRowNeverComes() {
        rig { r in
            r.click()
            XCTAssertEqual(r.said, [], "not before the time is up")
            r.timeUp()
            r.timeUp()
            XCTAssertEqual(r.said, [Self.gone])
            XCTAssertEqual(r.m.selection, start)
            r.list(("studio", "api"))
            XCTAssertEqual(r.m.selection, start, "too late")
        }
    }

    /// A row that is there opens at once: no wait, no list call.
    func testAListedRowOpensAtOnce() {
        rig { r in
            r.list(("studio", "api"))
            let calls = r.lister.calls.count
            r.click()
            XCTAssertEqual(r.m.selection, Self.api)
            XCTAssertEqual(r.waits.count, 0)
            XCTAssertEqual(r.lister.calls.count, calls)
        }
    }

    /// One call at the click, though the last was a moment ago; the next ones at dch's own pace while the click waits.
    func testTheListIsAskedOnceAtTheClick() {
        rig { r in
            r.m.pollRemote()
            let calls = r.lister.calls.count
            r.m.pollRemote()
            XCTAssertEqual(r.lister.calls.count, calls, "not due yet")
            r.click()
            XCTAssertEqual(r.lister.calls.count, calls + 1)
            r.click()
            r.m.refresh()
            XCTAssertEqual(r.lister.calls.count, calls + 1, "a second click asks no more")
            for i in 1...3 {
                r.clock += AgentWindowModel.remoteEvery
                r.m.refresh()
                XCTAssertEqual(r.lister.calls.count, calls + 1 + i, "the pace does not slow down while it waits")
            }
            r.lister.answer(Rig.json([("studio", "api")]))
            r.clock += AgentWindowModel.remoteEvery
            r.m.refresh()
            XCTAssertEqual(r.m.selection, Self.api, "from the call itself")
        }
    }

    /// The follow child of a newer dch lists by itself: no call, and its line opens the row.
    func testTheFollowChildsLineOpensIt() throws {
        let (m, st, rig) = AgentWindowRemoteFollowTests().model([1, 62, 0])
        defer { m.close() }
        _ = base.fakeTerminal(m)
        st.sessions = [base.session("start", .idle)]
        m.clickWhenListed(host: "studio", name: "api") { XCTFail("listed in time") }
        XCTAssertEqual(m.remoteCalls, 0)
        let child = try XCTUnwrap(rig.follows.last)
        child.send(AgentWindowRemoteFollowTests.line("mini", "api"))
        XCTAssertEqual(m.selection, start)
        child.send(AgentWindowRemoteFollowTests.line("studio", "api"))
        XCTAssertEqual(m.selection, Self.api)
        rig.pending.forEach { $0() }
    }

    func testTheSameNameOnAnotherHostIsNotIt() {
        rig { r in
            r.click()
            r.list(("mini", "api"), ("studio", "api-qa"))
            XCTAssertEqual(r.m.selection, start)
            r.timeUp()
            XCTAssertEqual(r.said, [Self.gone])
        }
    }

    func testThePersonGoesOnMeanwhile() throws {
        let acts: [(String, @MainActor (AgentWindowModel) throws -> Void)] = [
            ("another row", { $0.click(.live(self.base.paneKey("web"))) }),
            ("the row that is shown", { $0.click(self.start) }),
            ("a pane's title switcher", { $0.choose(.live(self.base.paneKey("web")), into: $0.layout.focused) }),
            ("a press in the sidebar", { $0.dropPendingFocus() }),
            ("the new-session form", { $0.openNewSession() }),
            ("the form, cancelled", { $0.openNewSession(); $0.cancelNewSession() }),
            ("a shell", { XCTAssertTrue($0.startShell()) }),
        ]
        for (what, act) in acts {
            try rig { r in
                r.click()
                XCTAssertTrue(r.m.awaitedRow != nil, what)
                try act(r.m)
                r.ended(what)
            }
        }
    }

    /// A form open at the click: untouched it closes as at any row click; changed since, it stays and nothing opens.
    func testAFormThatWasOpenAtTheClick() {
        rig { r in
            r.m.openNewSession()
            r.click()
            r.list(("studio", "api"))
            XCTAssertEqual(r.m.selection, Self.api)
            XCTAssertTrue(r.m.newSession == nil)
        }
        for comes in [true, false] {
            rig { r in
                r.m.openNewSession()
                r.click()
                r.m.setNewSessionPrompt("hello")
                if comes { r.list(("studio", "api")) }
                r.timeUp()
                XCTAssertEqual(r.m.newSession?.prompt, "hello")
                XCTAssertTrue(r.m.selection != Self.api)
                XCTAssertEqual(r.said, [])
            }
        }
    }

    func testAnotherPaneTakesTheFocusMeanwhile() throws {
        rig { r in
            r.click()
            let l = PaneLayout.single()
            r.m.adopt(l)
            r.ended("another layout")
        }
    }

    /// A key typed goes where the person types: the row that comes then does not take the keyboard.
    func testAKeyTypedEndsTheWait() throws {
        try rig { r in
            let win = AgentsNSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            win.model = r.m
            r.click()
            win.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber,
                                                         context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)))
            r.ended("a key")
        }
    }

    /// An agent's own jump is not the person's: the click still opens its row.
    func testAnAgentsJumpKeepsTheWait() {
        rig { r in
            r.click()
            r.m.keepingKeys { r.m.select(.live(base.paneKey("web"))) }
            XCTAssertEqual(r.m.selection, .live(base.paneKey("web")))
            r.list(("studio", "api"))
            XCTAssertEqual(r.m.selection, Self.api)
        }
    }

    /// The window's own close (kept hidden for a while), then its end; a covered window keeps the wait.
    func testTheWindowClosesMeanwhile() throws {
        let h = AgentWindowD1Tests.HideRig(base.store([base.session("start", .idle)]))
        defer { h.w.window?.close(); h.w.grace?.fire() }
        h.w.show()
        let m = try h.model()
        _ = base.fakeTerminal(m)
        var said = 0, waits: [@MainActor () -> Void] = []
        m.remoteAfter = { waits.append($1) }
        m.clickWhenListed(host: "studio", name: "api") { said += 1 }
        m.setVisible(true)
        m.setVisible(false)
        XCTAssertTrue(m.awaitedRow != nil, "covered by another window")
        h.w.window?.close()
        XCTAssertTrue(m.awaitedRow == nil, "closed")
        m.remoteListed(Data(Rig.json([("studio", "api")]).utf8))
        waits.forEach { $0() }
        XCTAssertTrue(m.selection != Self.api)
        XCTAssertEqual(said, 0)
        rig { r in
            r.click()
            r.m.close()
            r.ended("torn down")
        }
    }

    func testTwoClicksAreOneWait() {
        rig { r in
            r.click()
            r.click()
            XCTAssertEqual(r.shows, 2, "each click brings the window up")
            XCTAssertEqual(r.waits.count, 1)
            r.timeUp()
            XCTAssertEqual(r.said, [Self.gone], "one line")
            r.click()
            r.waits.first?.end()
            XCTAssertEqual(r.said, [Self.gone], "the end of the first wait is not the second's")
            r.list(("studio", "api"))
            XCTAssertEqual(r.m.selection, Self.api)
        }
    }

    func testAClickOnAnotherNoticeReplacesTheWait() {
        rig { r in
            r.click()
            r.click("db", on: "mini")
            r.waits.first?.end()
            XCTAssertEqual(r.said, [], "the first says nothing")
            r.list(("studio", "api"))
            XCTAssertEqual(r.m.selection, start)
            r.list(("studio", "api"), ("mini", "db"))
            XCTAssertEqual(r.m.selection, .remote(host: "mini", name: "db"))
        }
        rig { r in
            r.click()
            ControlSessions.open(ControlNoticeSession(name: "web", mac: .this))
            r.ended("a notice of this Mac")
        }
    }

    /// Agent Island is off: no window, so no wait; the line, but not for a row that is listed.
    func testNoWindowNoWait() {
        rig { r in
            ControlSessions.showForPerson = { nil }
            r.click()
            XCTAssertEqual(r.said, [Self.gone])
            r.list(("studio", "api"))
            r.click()
            XCTAssertEqual(r.said, [Self.gone])
            XCTAssertEqual(r.m.selection, start)
            XCTAssertEqual(r.waits.count, 0)
        }
    }
}
