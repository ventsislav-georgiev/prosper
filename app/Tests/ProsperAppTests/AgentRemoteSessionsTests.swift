import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3284: the one list of the other Macs' sessions: who wants it, who is told of it, and what a window finds in it. The rules
/// of the list itself are in AgentWindowRemote*Tests, through a window's model. Fakes only: the version, the child, the calls
/// and the delays are seams; no dch, no process, no window.
@MainActor
final class AgentRemoteSessionsTests: XCTestCase {
    private typealias Lister = AgentWindowRemoteRowsTests.Lister
    private typealias Fake = AgentWindowRemoteFollowTests.FakeFollow
    private let rows = AgentWindowRemoteRowsTests()
    private static let far = AgentSidebar.RowID.remote(host: "studio", name: "api")
    private static let farKey = AgentSessionKey(dir: "@studio", name: "api")

    private final class Reader: AgentRemoteSessionsReader {
        var told: [AgentRemoteList.Change] = []
        var awaitsRemoteRow = false
        var onTold: () -> Void = {}
        func remoteSessionsChanged(_ change: AgentRemoteList.Change) { told.append(change); onTold() }
    }

    private static func line(_ names: [String], activity: Int = 1_767_000_060, stale: Bool = false) -> String {
        let rows = names.map {
            #"{"name":"\#($0)","alias":"","host":"studio","state":"idle","stale":\#(stale),"activity":\#(activity)}"#
        }
        return #"{"sessions":["# + rows.joined(separator: ",") + #"],"hosts":[{"host":"studio","stale":\#(stale)}]}"# + "\n"
    }

    private static let history = #"[{"name":"api","alias":"","cwd":"/Users/example/api","ended":1799999000,"end":"exit 1","file":"api","host":"studio","stale":false}]"#

    private func list(_ version: [Int]?, lister: Lister = .init(nil), history: Lister = .init(nil))
        -> (AgentRemoteSessions, AgentWindowRemoteFollowTests.Rig) {
        let rig = AgentWindowRemoteFollowTests.Rig(), l = AgentRemoteSessions()
        l.remoteRun = { args, _ in lister.run(args) }
        l.remoteHistoryRun = { args, _ in history.run(args) }
        l.remoteClock = { rig.clock }
        l.remoteFollowVersion = { version }
        l.remoteFollowStart = { args, _, data, exit in
            let f = Fake(args, data, exit)
            rig.follows.append(f)
            return f
        }
        l.remoteAfter = { delay, work in rig.delays.append(delay); rig.pending.append(work) }
        return (l, rig)
    }

    private func names(_ l: AgentRemoteSessions) -> [String] { l.remoteSessions.map(\.name) }

    /// A shown window's model on `remotes`.
    private func window(_ remotes: AgentRemoteSessions) -> AgentWindowModel {
        let m = AgentWindowModel(remotes: remotes)
        m.now = { AgentWindowD1Tests.now }
        m.openSession = { _ in }
        m.resume = { _ in }
        m.onVisible = { _ in }
        m.ageInterval = 3600
        m.bind(AgentIslandStore(geometry: AgentWindowD1Tests.geometry))
        m.setVisible(true)
        return m
    }

    // MARK: Who wants it

    func testTheChildRunsUntilTheLastWhoWantsItLeaves() throws {
        let (l, rig) = list([1, 305, 0])
        XCTAssertEqual(rig.follows.count, 0, "nobody wants it")
        l.want(.window)
        l.want(.island)
        XCTAssertEqual(rig.follows.count, 1, "one child for both")
        let f = try XCTUnwrap(rig.follows.last)
        l.unwant(.window)
        XCTAssertEqual(f.stops, 0, "the other one stays")
        f.send(Self.line(["api"]))
        XCTAssertEqual(names(l), ["api"])
        XCTAssertTrue(l.listsNow(Self.farKey))
        XCTAssertNotNil(l.remoteHostNow("studio"))
        l.unwant(.island)
        XCTAssertEqual(f.stops, 1, "the last one stops it")
        f.send(Self.line(["web"]))
        f.exit(15)
        XCTAssertEqual(names(l), ["api"], "its late line is dropped, the rows stay")
        XCTAssertEqual(rig.delays, [], "its late exit restarts nothing")
        XCTAssertFalse(l.listsNow(Self.farKey), "kept is not listed now")
        XCTAssertTrue(l.remoteHostNow("studio") == nil)
        l.want(.island)
        XCTAssertEqual(rig.follows.count, 2, "wanted again")
        XCTAssertTrue(l.remoteHostNow("studio") == nil, "kept from the old child: the new one has said nothing yet")
        f.send(Self.line(["web"]))
        XCTAssertEqual(names(l), ["api"], "a line of the old child beside the new one")
        l.unwant(.island)
    }

    func testAnOlderDchIsCalledOnlyWhileSomebodyWantsTheList() {
        let lister = Lister(Self.line(["api"]))
        let (l, rig) = list([1, 61, 0], lister: lister)
        l.want(.island)
        XCTAssertEqual(lister.calls, [["--ls-json", "--remote"]])
        l.want(.window)
        XCTAssertEqual(lister.calls.count, 1, "the spacing is one for all")
        rig.clock += AgentRemoteSessions.remoteEvery
        l.want(.island)
        XCTAssertEqual(lister.calls.count, 2)
        l.unwant(.window)
        l.unwant(.island)
        rig.clock += 100
        XCTAssertEqual(lister.calls.count, 2)
    }

    func testHistoryIsReadForTheWindowAlone() {
        let history = Lister(Self.history)
        let (l, rig) = list([1, 305, 0], history: history)
        l.want(.island)
        rig.clock += AgentRemoteSessions.remoteHistoryEvery
        l.want(.island)
        XCTAssertEqual(history.calls, [], "the island draws no records")
        l.want(.window)
        XCTAssertEqual(history.calls.count, 1)
        XCTAssertEqual(l.remoteHistory.map(\.record.name), ["api"])
        l.unwant(.window)
        rig.clock += AgentRemoteSessions.remoteHistoryEvery
        l.want(.island)
        XCTAssertEqual(history.calls.count, 1, "the window left")
        l.unwant(.island)
    }

    func testAskingAgainListsAtOnceAndTheRecordsOnlyWhenTold() {
        let lister = Lister(Self.line(["api"])), history = Lister(Self.history)
        let (l, _) = list(nil, lister: lister, history: history)
        l.want(.window)
        l.want(.window)
        XCTAssertEqual([lister.calls.count, history.calls.count], [1, 1], "control: spaced")
        l.askAgain()
        l.want(.window)
        XCTAssertEqual([lister.calls.count, history.calls.count], [2, 1])
        l.askAgain(history: true)
        l.want(.window)
        XCTAssertEqual([lister.calls.count, history.calls.count], [3, 2])
        l.unwant(.window)
    }

    func testAStopWhileTheVersionIsReadStartsNothing() {
        let (l, rig) = list([1, 305, 0])
        l.remoteOffMain = true
        l.want(.window)
        l.unwant(.window)
        var later = false   // long after the fake's answer
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { later = true } }
        rows.spin { later }
        XCTAssertTrue(later)
        XCTAssertEqual(rig.follows.count, 0)
        XCTAssertTrue(l.remoteFollows == nil, "the next one reads it anew")
        l.want(.window)
        rows.spin { !rig.follows.isEmpty }
        XCTAssertEqual(rig.follows.count, 1)
        l.unwant(.window)
    }

    // MARK: Who is told

    func testEachListIsToldOnceToEachReaderInOrderWithWhatChanged() throws {
        let (l, rig) = list([1, 305, 0])
        let window = Reader(), island = Reader()
        var order: [String] = []
        window.onTold = { order.append("window") }
        island.onTold = { order.append("island") }
        l.join(island, as: .island)
        l.join(window, as: .window)
        l.want(.island)
        l.want(.window)
        let f = try XCTUnwrap(rig.follows.last)
        f.send(Self.line(["api"]))
        XCTAssertEqual(order, ["window", "island"], "not the order they came in")
        f.send(Self.line(["api"]))
        XCTAssertEqual(order.count, 2, "the same list: nobody")
        f.send(Self.line(["api"], activity: 1_767_000_120))
        f.send(Self.line(["web"], activity: 1_767_000_120))
        XCTAssertEqual(window.told, [.content, .times, .content])
        XCTAssertEqual(island.told, window.told)
        XCTAssertEqual(l.remoteContent, 2, "new times are no new content")
        l.unwant(.window)
        l.unwant(.island)
    }

    func testAListAndRecordsInOneAnswerAreToldOnce() {
        let (l, _) = list(nil, lister: Lister(Self.line(["api"])), history: Lister(Self.history))
        let window = Reader()
        l.join(window, as: .window)
        l.want(.window)
        XCTAssertEqual(window.told, [.content])
        XCTAssertEqual([l.remoteSessions.count, l.remoteHistory.count], [1, 1], "control: both came")
        l.unwant(.window)
    }

    func testAChildThatEndsEarlyIsStartedAgainAndBothAreStillTold() throws {
        let (l, rig) = list([1, 305, 0])
        let window = Reader(), island = Reader()
        l.join(window, as: .window)
        l.join(island, as: .island)
        l.want(.window)
        l.want(.island)
        try XCTUnwrap(rig.follows.last).exit(0)
        XCTAssertEqual(rig.delays, [1])
        l.want(.island)
        XCTAssertEqual(rig.follows.count, 1, "the backoff is one for all")
        try XCTUnwrap(rig.pending.last)()
        XCTAssertEqual(rig.follows.count, 2)
        try XCTUnwrap(rig.follows.last).send(Self.line(["api"]))
        XCTAssertEqual([window.told, island.told], [[.content], [.content]])
        l.unwant(.window)
        l.unwant(.island)
    }

    func testAReaderThatIsGoneIsNotKeptNotToldAndWantsNothing() throws {
        let (l, rig) = list([1, 305, 0])
        let island = Reader()
        var window: Reader? = Reader()
        weak var gone = window
        l.join(island, as: .island)
        l.join(try XCTUnwrap(window), as: .window)
        l.want(.window)
        let f = try XCTUnwrap(rig.follows.last)
        window = nil
        XCTAssertTrue(gone == nil, "the list does not hold it")
        f.send(Self.line(["api"]))
        XCTAssertEqual(f.stops, 1, "it went without a word: its child stops with the next line")
        XCTAssertEqual(island.told, [], "nobody wants that line")
        XCTAssertEqual(names(l), [])
    }

    func testOneThatLeavesWhileTheListIsToldIsNotToldAndALateLeaveSparesItsSuccessor() throws {
        let (l, rig) = list([1, 305, 0])
        let window = Reader(), island = Reader(), next = Reader()
        l.join(window, as: .window)
        l.join(island, as: .island)
        l.want(.window)
        l.want(.island)
        window.onTold = { l.leave(island, as: .island) }
        let f = try XCTUnwrap(rig.follows.last)
        f.send(Self.line(["api"]))
        XCTAssertEqual(window.told, [.content])
        XCTAssertEqual(island.told, [])
        l.join(next, as: .window)
        l.leave(window, as: .window)
        XCTAssertEqual(f.stops, 0, "the one in its place wants it still")
        l.leave(next, as: .window)
        XCTAssertEqual(f.stops, 1)
    }

    func testACallsPaceStaysWhileAnyReaderAwaitsARow() {
        let (l, rig) = list(nil, lister: Lister(Self.line(["api"])))
        let window = Reader(), island = Reader()
        l.join(window, as: .window)
        l.join(island, as: .island)
        l.want(.window)
        window.awaitsRemoteRow = true
        rig.clock += AgentRemoteSessions.remoteEvery
        l.want(.window)
        XCTAssertEqual(l.remoteGap, AgentRemoteSessions.remoteEvery)
        window.awaitsRemoteRow = false
        rig.clock += AgentRemoteSessions.remoteEvery
        l.want(.window)
        XCTAssertEqual(l.remoteGap, 2 * AgentRemoteSessions.remoteEvery)
        l.unwant(.window)
    }

    // MARK: A window on it

    /// Hidden (a close keeps the window 30 minutes) and shown: the rows at once, then the new list. A window built anew begins
    /// from nothing, as before #3284.
    func testAWindowShownAgainHasTheKeptRowsAndOneBuiltAnewHasNone() throws {
        let (l, rig) = list([1, 305, 0], history: Lister(Self.history))
        let m = window(l)
        try XCTUnwrap(rig.follows.last).send(Self.line(["api"]))
        XCTAssertNotNil(m.row(Self.far))
        m.setVisible(false)
        m.setVisible(true)
        XCTAssertNotNil(m.row(Self.far), "at once")
        try XCTUnwrap(rig.follows.last).send(Self.line(["web"]))
        XCTAssertEqual(m.remoteSessions.map(\.name), ["web"])
        m.close()
        XCTAssertEqual(rig.follows.map(\.stops), [1, 1])

        rig.clock += 1
        let n = window(l)
        defer { n.close() }
        XCTAssertEqual(n.remoteSessions, [], "what the closed window left can be old")
        XCTAssertEqual(n.remoteHistory.map(\.record.name), ["api"], "read at once, whatever the last window's spacing")
        try XCTUnwrap(rig.follows.last).send(Self.line(["api"]))
        XCTAssertNotNil(n.row(Self.far))
    }

    /// The answer of a call that a closed window began is not the next window's, which begins its own at once.
    func testACallOfAClosedWindowIsNotTheNextOnes() {
        final class Gate: @unchecked Sendable {
            let open = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var count = 0
            var calls: Int { lock.withLock { count } }
            func call() -> Int { lock.withLock { count += 1; return count } }
        }
        let gate = Gate(), old = Data(Self.line(["old"]).utf8), new = Data(Self.line(["new"]).utf8)
        let (l, _) = list(nil)
        l.remoteOffMain = true
        l.remoteRun = { _, _ in
            guard gate.call() == 1 else { return new }
            _ = gate.open.wait(timeout: .now() + 5)
            return old
        }
        let first = Reader(), second = Reader()
        l.join(first, as: .window)
        l.want(.window)
        rows.spin { gate.calls == 1 }
        l.leave(first, as: .window)
        l.join(second, as: .window)
        l.want(.window)
        rows.spin { !second.told.isEmpty }
        XCTAssertEqual(names(l), ["new"])
        gate.open.signal()
        var later = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { later = true } }
        rows.spin { later }
        XCTAssertEqual(names(l), ["new"], "the late answer is dropped")
        XCTAssertEqual([first.told, second.told], [[], [.content]])
        l.leave(second, as: .window)
    }

    /// #3300: a call begun before everybody stopped wanting the list gives its rows, and they are not of now.
    func testACallFromBeforeAStopDoesNotSpeak() {
        final class Gate: @unchecked Sendable {
            let open = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var count = 0
            var calls: Int { lock.withLock { count } }
            func call() -> Int { lock.withLock { count += 1; return count } }
        }
        let gate = Gate(), data = Data(Self.line(["api"]).utf8)
        let (l, rig) = list(nil)
        l.remoteOffMain = true
        l.remoteRun = { _, _ in
            if gate.call() == 1 { _ = gate.open.wait(timeout: .now() + 5) }
            return data
        }
        l.want(.island)
        rows.spin { gate.calls == 1 }
        l.unwant(.island)
        l.want(.island)
        gate.open.signal()
        rows.spin { !l.remoteSessions.isEmpty }
        XCTAssertEqual(names(l), ["api"])
        XCTAssertFalse(l.speaks)
        rig.clock += AgentRemoteSessions.remoteEvery
        l.want(.island)
        rows.spin { l.speaks }
        XCTAssertTrue(l.speaks, "its own call does")
        l.unwant(.island)
        XCTAssertFalse(l.speaks)
    }

    /// OSC 52 (#3282) and the link's address (#3295) ask of this window, whoever else keeps the list alive.
    func testAnotherOneWhoWantsTheListOpensNothingForAHiddenOrClosedWindow() throws {
        let (l, rig) = list([1, 305, 0])
        let m = window(l), island = Reader()
        l.join(island, as: .island)
        l.want(.island)
        try XCTUnwrap(rig.follows.last).send(Self.line(["api"]))
        m.select(Self.far, arms: false)
        let t = m.terminal
        XCTAssertTrue(t.isSelected(Self.farKey), "control")
        XCTAssertNotNil(m.remoteHostNow("studio"), "control")
        m.setVisible(false)
        XCTAssertNotNil(l.remoteHostNow("studio"), "control: the list goes on")
        XCTAssertTrue(m.remoteHostNow("studio") == nil, "hidden")
        l.unwant(.island)
        XCTAssertFalse(t.isSelected(Self.farKey), "nobody wants it: the row it still draws is not listed now")
        m.setVisible(true)
        l.want(.island)
        try XCTUnwrap(rig.follows.last).send(Self.line(["api"]))
        XCTAssertTrue(t.isSelected(Self.farKey), "control")
        m.close()
        XCTAssertTrue(l.listsNow(Self.farKey), "control: the island has it listed")
        XCTAssertFalse(t.isSelected(Self.farKey), "closed")
        XCTAssertTrue(m.remoteHostNow("studio") == nil)
        l.unwant(.island)
    }

    /// #3346: "out of sight" is the window's own state, not "no entry", and only where showing it helps.
    func testOnlyAWindowOutOfSightSaysItsListIsHidden() throws {
        let (l, rig) = list([1, 305, 0])
        let m = window(l), t = m.terminal
        XCTAssertTrue(t.remoteEntry("studio") == nil && !t.remoteHidden(), "shown, no list yet")
        try XCTUnwrap(rig.follows.last).send(Self.line(["api"]))
        XCTAssertTrue(t.remoteEntry("studio") != nil && !t.remoteHidden())
        XCTAssertTrue(t.remoteEntry("mini") == nil && !t.remoteHidden(), "shown, that Mac is gone")
        let starts = l.remoteFollowStarts
        m.setVisible(false)
        XCTAssertTrue(t.remoteEntry("studio") == nil && t.remoteHidden(), "hidden")
        XCTAssertEqual(l.remoteFollowStarts, starts, "asking starts no list")
        m.setVisible(true)
        XCTAssertFalse(t.remoteHidden())
        try XCTUnwrap(rig.follows.last).send(Self.line(["api"]))
        XCTAssertTrue(t.remoteEntry("studio") != nil, "shown again: the same closure has it")
        m.bind(nil)
        m.setVisible(false)
        XCTAssertFalse(t.remoteHidden(), "the island off: showing the window lists nothing")
        m.bind(AgentIslandStore(geometry: AgentWindowD1Tests.geometry))
        XCTAssertTrue(t.remoteHidden(), "control")
        m.close()
        XCTAssertFalse(t.remoteHidden(), "closed for good: a new window is another model")
    }

    /// The app's window hands its model the app's list; another AgentsWindow, as tests build, has its own.
    func testTheAppHasOneListAndEachTestItsOwn() {
        XCTAssertTrue(AgentsWindow.shared.remotes === AgentRemoteSessions.shared)
        XCTAssertFalse(AgentsWindow().remotes === AgentRemoteSessions.shared)
        XCTAssertFalse(AgentWindowModel().remotes === AgentWindowModel().remotes)
        let rig = AgentWindowD1Tests.HideRig(AgentIslandStore(geometry: AgentWindowD1Tests.geometry))
        rig.w.show()
        XCTAssertTrue(rig.w.model?.remotes === rig.w.remotes, "handed to the model it builds")
        rig.w.window?.close()
        rig.w.grace?.fire()
    }
}
