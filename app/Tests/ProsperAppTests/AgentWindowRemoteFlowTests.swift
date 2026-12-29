import Combine
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3190: how the list of other Macs' sessions gets to the window and stays right: `--with-hosts` by version, a first list
/// without rows, groups and their renames, lines with only new times, and the reading off main. The lines have the form of
/// dch 1.305.0's own (`--with-hosts`). Fakes only: the version, the child and the delays are seams; no dch, no process.
@MainActor
final class AgentWindowRemoteFlowTests: XCTestCase {

    private let base = AgentWindowRemoteFollowTests()
    private static let hostsDch = [1, 305, 0]
    private static let plain = ["--ls-json", "--remote", "--follow"]
    private static let withHosts = plain + ["--with-hosts"]

    private static func row(_ name: String, host: String = "studio", group: String? = nil, activity: Int = 1_767_000_060,
                            stale: Bool = false) -> String {
        #"{"name":"\#(name)","alias":"","host":"\#(host)","state":"idle","stale":\#(stale),"activity":\#(activity),"#
            + #""group":\#(group.map { "\"\($0)\"" } ?? "null")}"#
    }

    /// `groups`: id and name; nil: the host does not say.
    private static func host(_ name: String = "studio", stale: Bool = false, _ groups: [(String, String)]? = nil) -> String {
        let said = groups.map { g in #","groups":["# + g.map { #"{"id":"\#($0.0)","name":"\#($0.1)"}"# }.joined(separator: ",") + "]" }
        return #"{"host":"\#(name)","stale":\#(stale)\#(said ?? "")}"#
    }

    private static func host(_ groups: [(String, String)]?) -> String { host("studio", groups) }

    private static func line(_ rows: [String], _ hosts: [String]) -> String {
        #"{"sessions":["# + rows.joined(separator: ",") + #"],"hosts":["# + hosts.joined(separator: ",") + "]}\n"
    }

    private static let silent = line([], [host(stale: true)])

    private func names(_ m: AgentWindowModel) -> [String] { m.remoteSessions.map(\.name) }
    private func groups(_ m: AgentWindowModel) -> [AgentSidebar.Remote.InGroup] { m.remoteSessions.map(\.group) }

    /// Everything the main queue holds now has run.
    private func drainMain() {
        var done = false
        DispatchQueue.main.async { MainActor.assumeIsolated { done = true } }
        AgentWindowRemoteRowsTests().spin { done }
        XCTAssertTrue(done)
    }

    // MARK: 1. --with-hosts by version, exit 2

    func testOnlyADchThatKnowsItIsAskedForTheHosts() {
        for (version, args) in [([1, 62, 0], Self.plain), ([1, 304, 0], Self.plain), ([1, 304, 99], Self.plain),
                                (Self.hostsDch, Self.withHosts), ([1, 306, 1], Self.withHosts), ([2, 0], Self.withHosts)] {
            let (m, _, rig) = base.model(version)
            defer { m.close() }
            XCTAssertEqual(rig.follows.map(\.args), [args], "\(version): one child")
        }
    }

    func testExitTwoAsksOnceWithoutTheHostsThenTheCallTakesOverAndANewVersionIsAskedAgain() throws {
        let lister = AgentWindowRemoteRowsTests.Lister(AgentWindowRemoteFollowTests.line("host-a", "api"))
        let (m, _, rig) = base.model(Self.hostsDch, lister: lister)
        defer { m.close() }
        try XCTUnwrap(rig.follows.last).exit(2)
        XCTAssertEqual(rig.follows.map(\.args), [Self.withHosts, Self.plain], "once more, without the flag")
        XCTAssertEqual(rig.delays, [], "at once")
        XCTAssertEqual(lister.calls, [], "it still follows")
        try XCTUnwrap(rig.follows.last).exit(0)
        try XCTUnwrap(rig.pending.last)()
        XCTAssertEqual(rig.follows.last?.args, Self.plain, "a restart does not ask again")
        try XCTUnwrap(rig.follows.last).exit(2)
        XCTAssertEqual(rig.follows.count, 3, "the second exit 2 starts no child")
        XCTAssertEqual(lister.calls, [["--ls-json", "--remote"]])
        XCTAssertEqual(names(m), ["api"])

        m.setVisible(false)
        m.setVisible(true)
        XCTAssertEqual(rig.follows.last?.args, Self.plain, "the same dch at the next showing: not asked")
        m.setVisible(false)
        m.remoteFollowVersion = { [1, 306, 0] }
        m.setVisible(true)
        XCTAssertEqual(rig.follows.last?.args, Self.withHosts, "another dch is")
        XCTAssertEqual(rig.follows.count, 5)
    }

    // MARK: 2. A first list without a host's rows

    /// Rows of an earlier showing, then a new child whose first line has the host stale and empty.
    private func waiting() throws -> (AgentWindowModel, AgentWindowRemoteFollowTests.Rig, AgentWindowRemoteFollowTests.FakeFollow) {
        let (m, _, rig) = base.model(Self.hostsDch)
        try XCTUnwrap(rig.follows.last).send(Self.line([Self.row("api"), Self.row("web")], [Self.host()]))
        m.setVisible(false)
        m.setVisible(true)
        let f = try XCTUnwrap(rig.follows.last)
        f.send(Self.silent)
        XCTAssertEqual(names(m), ["api", "web"], "the rows stay")
        XCTAssertTrue(m.remoteSessions.allSatisfy { $0.stale && $0.state == nil }, "as stale")
        XCTAssertEqual(rig.delays, [7], "for seven seconds at most, by one timer")
        return (m, rig, f)
    }

    func testARowlessFirstListKeepsTheRowsAsStaleUntilTheHostAnswersOrSevenSecondsPass() throws {
        do {   // it never answers: another empty line changes nothing, the timer ends it
            let (m, rig, f) = try waiting()
            defer { m.close() }
            f.send(Self.line([Self.row("db", host: "mini")], [Self.host("mini"), Self.host(stale: true)]))
            XCTAssertEqual(names(m), ["db", "api", "web"])
            let builds = m.sectionBuilds
            try XCTUnwrap(rig.pending.last)()
            XCTAssertEqual(names(m), ["db"], "the silent host's go")
            XCTAssertEqual(m.sectionBuilds, builds + 1)
            XCTAssertFalse(m.rows.contains { $0.title == "api" }, "from the sidebar too")
            f.send(Self.silent)
            XCTAssertEqual(rig.delays, [7], "a later line starts no second wait")
        }
        do {   // it answers in time: the timer finds nothing to do
            let (m, rig, f) = try waiting()
            defer { m.close() }
            f.send(Self.line([Self.row("api")], [Self.host()]))
            XCTAssertEqual(m.remoteSessions.map(\.stale), [false])
            let builds = m.sectionBuilds
            try XCTUnwrap(rig.pending.last)()
            XCTAssertEqual(names(m), ["api"])
            XCTAssertEqual(m.sectionBuilds, builds)
        }
        do {   // it answers that it has none
            let (m, _, f) = try waiting()
            defer { m.close() }
            f.send(Self.line([], [Self.host()]))
            XCTAssertEqual(names(m), [])
        }
        do {   // it leaves the list
            let (m, _, f) = try waiting()
            defer { m.close() }
            f.send(Self.line([], []))
            XCTAssertEqual(names(m), [])
        }
    }

    func testTheWaitOfAnEarlierShowingOrChildDoesNothing() throws {
        do {
            let (m, rig, _) = try waiting()
            m.setVisible(false)
            try XCTUnwrap(rig.pending.last)()
            XCTAssertEqual(names(m), ["api", "web"], "hidden")
            m.setVisible(true)
            try XCTUnwrap(rig.follows.last).send(Self.silent)
            XCTAssertEqual(rig.delays, [7, 7], "the next showing waits anew")
            try XCTUnwrap(rig.pending.first)()
            XCTAssertEqual(names(m), ["api", "web"], "the first showing's timer ends nothing of the second's")
            m.close()
            try XCTUnwrap(rig.pending.last)()
            XCTAssertEqual(names(m), ["api", "web"], "closed")
        }
        do {
            let (m, rig, f) = try waiting()
            defer { m.close() }
            let timer = try XCTUnwrap(rig.pending.last)
            f.exit(0)
            try XCTUnwrap(rig.pending.last)()
            XCTAssertEqual(rig.follows.count, 3, "a new child")
            timer()
            XCTAssertEqual(names(m), ["api", "web"], "it waits for that child's own first list")
        }
    }

    /// dch drops the rows of a host that was quiet for two minutes and goes on listing it: that is no first list.
    func testAHostWithoutRowsInALaterListLosesThem() throws {
        let (m, _, rig) = base.model(Self.hostsDch)
        defer { m.close() }
        let f = try XCTUnwrap(rig.follows.last)
        f.send(Self.line([Self.row("api", stale: true)], [Self.host(stale: true)]))
        f.send(Self.silent)
        XCTAssertEqual(names(m), [])
        XCTAssertEqual(rig.delays, [])
    }

    // MARK: 3. Groups said, not said, none

    func testAHostKeepsTheGroupsItSaidLastUntilItSaysNoneOrLeaves() throws {
        let (m, _, rig) = base.model(Self.hostsDch)
        defer { m.close() }
        let f = try XCTUnwrap(rig.follows.last), api = Self.row("api", group: "Backend")
        func said() -> [[String]?] { m.remoteHosts.map { $0.groups?.map(\.name) } }
        f.send(Self.line([api], [Self.host()]))
        XCTAssertEqual(said(), [nil], "never said")
        f.send(Self.line([api], [Self.host([("g-b", "Backend")])]))
        XCTAssertEqual(said(), [["Backend"]])
        f.send(Self.line([api], [Self.host()]))
        XCTAssertEqual(said(), [["Backend"]], "not said: the last ones")
        m.setVisible(false)
        m.setVisible(true)
        let g = try XCTUnwrap(rig.follows.last)
        g.send(Self.line([api], [Self.host()]))
        XCTAssertEqual(said(), [["Backend"]], "a first line without them after a hide: no colour flashes")
        g.send(Self.line([api], [Self.host([])]))
        XCTAssertEqual(said(), [[]], "it has none")
        XCTAssertEqual(groups(m), [.named("Backend")], "the row's own word stands")
        g.send(Self.line([api], [Self.host([("g-b", "Backend")])]))
        g.send(Self.line([], []))
        XCTAssertEqual(said(), [])
        g.send(Self.line([api], [Self.host()]))
        XCTAssertEqual(said(), [nil], "a host that left is not remembered")
    }

    // MARK: 4. Renames

    func testARenamedGroupsRowsStandUnderTheNameItHasNow() throws {
        let (m, _, rig) = base.model(Self.hostsDch)
        defer { m.close() }
        let f = try XCTUnwrap(rig.follows.last), api = Self.row("api", group: "Backend")
        func send(_ row: String, _ groups: [(String, String)]?) { f.send(Self.line([row], [Self.host(groups)])) }
        send(api, [("g-b", "Backend"), ("g-d", "Docs")])
        send(api, [("g-b", "Services"), ("g-d", "Docs")])
        XCTAssertEqual(groups(m), [.named("Services")])
        send(api, [("g-b", "Core"), ("g-d", "Docs")])
        XCTAssertEqual(groups(m), [.named("Core")], "renamed twice before the rows' next list")
        send(Self.row("api", group: "SERVICES"), nil)
        XCTAssertEqual(groups(m), [.named("Core")], "the name between, any case, in a line without groups")
        send(Self.row("api", group: "Core"), [("g-b", "Core"), ("g-d", "Docs")])
        XCTAssertEqual(groups(m), [.named("Core")])
        send(api, [("g-b", "Core"), ("g-n", "Backend")])
        XCTAssertEqual(groups(m), [.named("Backend")], "a new group has the old name now")
        send(api, [("g-b", "Core")])
        XCTAssertEqual(groups(m), [.named("Backend")], "so the old one is forgotten")
        send(Self.row("api", group: "Services"), [("g-x", "Core")])
        XCTAssertEqual(groups(m), [.named("Services")], "its id is gone")
        send(Self.row("api", group: "Services"), [("g-b", "Core")])
        XCTAssertEqual(groups(m), [.named("Services")], "and with it the old names")
    }

    func testARenameIsOfItsOwnHostAndGoesWithIt() throws {
        let (m, _, rig) = base.model(Self.hostsDch)
        defer { m.close() }
        let f = try XCTUnwrap(rig.follows.last)
        let rows = [Self.row("api", group: "Ops"), Self.row("api", host: "mini", group: "Ops")]
        f.send(Self.line(rows, [Self.host([("g", "Ops")]), Self.host("mini", [("g", "Ops")])]))
        f.send(Self.line(rows, [Self.host([("g", "Night")]), Self.host("mini", [("g", "Ops")])]))
        XCTAssertEqual(groups(m), [.named("Night"), .named("Ops")])
        f.send(Self.line([], [Self.host("mini")]))
        f.send(Self.line(rows, [Self.host([("g", "Night")]), Self.host("mini")]))
        XCTAssertEqual(groups(m), [.named("Ops"), .named("Ops")], "the host left the list in between")
    }

    func testOldNamesAreBoundedAndTheOneARowSaysStays() {
        var flow = AgentRemoteFlow()
        let row = AgentSidebar.Remote(host: "studio", name: "api", alias: "", stale: false, cwd: nil, group: .named("n0"))
        var shown = AgentRemoteList(rows: [], hosts: [])
        for i in 0...200 {
            let host = AgentRemoteList.Host(host: "studio", stale: false, groups: [.init(id: "g", name: "n\(i)", color: nil)])
            shown = flow.take(AgentRemoteList(rows: [row], hosts: [host]), first: i == 0, shown: shown)
            XCTAssertEqual(shown.rows.map(\.group), [.named("n\(i)")])
        }
        XCTAssertEqual(flow.kept["studio"]?.oldNames.count, AgentRemoteList.KeptHost.maxOldNames)
    }

    // MARK: 5. Only new times

    func testOnlyNewTimesRenewTheAgesAndBuildAndPublishNothing() throws {
        let (m, _, rig) = base.model(Self.hostsDch)
        defer { m.close() }
        let f = try XCTUnwrap(rig.follows.last)
        f.send(Self.line([Self.row("api")], [Self.host()]))
        var published = 0
        let sink = m.$sections.dropFirst().sink { _ in published += 1 }
        defer { sink.cancel() }
        let (builds, refreshes) = (m.sectionBuilds, m.refreshes)
        f.send(Self.line([Self.row("api", activity: 1_767_000_120)], [Self.host()]))
        XCTAssertEqual(m.remoteSessions.map(\.activity), [1_767_000_120], "the new time is there for the ages")
        XCTAssertEqual(m.refreshes, refreshes + 1, "and they are read again")
        XCTAssertEqual(m.sectionBuilds, builds, "no build")
        XCTAssertEqual(published, 0)
        f.send(Self.line([Self.row("api", activity: 1_767_000_120)], [Self.host()]))
        XCTAssertEqual(m.refreshes, refreshes + 1, "the same line: not even that")
        m.refresh()
        XCTAssertEqual(m.sectionBuilds, builds, "nor at the next refresh")
        f.send(Self.line([Self.row("web", activity: 1_767_000_120)], [Self.host()]))
        XCTAssertEqual(m.sectionBuilds, builds + 1, "content: one build")
    }

    func testInTheRepeatedCallNewTimesLeaveTheGrowingPauseAlone() {
        func list(_ activity: Int) -> String { "[\(Self.row("api", activity: activity))]" }
        let lister = AgentWindowRemoteRowsTests.Lister(list(1_767_000_060))
        let (m, _, rig) = base.model(nil, lister: lister)
        defer { m.close() }
        let builds = m.sectionBuilds
        lister.answer(list(1_767_000_120))
        rig.clock += AgentWindowModel.remoteEvery
        m.pollRemote()
        XCTAssertEqual(m.remoteSessions.map(\.activity), [1_767_000_120])
        XCTAssertEqual(m.remoteGap, 2 * AgentWindowModel.remoteEvery, "as for the same answer")
        XCTAssertEqual(m.sectionBuilds, builds)
    }

    func testAnAnswerOfTheCallThatComesAfterTheChildBeganIsNotTaken() throws {
        let (m, _, rig) = base.model(Self.hostsDch)
        defer { m.close() }
        try XCTUnwrap(rig.follows.last).send(Self.line([Self.row("api")], [Self.host([("g", "Ops")])]))
        m.remoteListed(Data("[]".utf8))
        XCTAssertEqual(names(m), ["api"])
        XCTAssertEqual(m.remoteHosts.map(\.host), ["studio"])
    }

    // MARK: 6. Read off main

    /// A shown model whose child is read off main, as in the app.
    private func offMain() throws -> (AgentWindowModel, AgentIslandStore, AgentWindowRemoteFollowTests.Rig,
                                      AgentWindowRemoteFollowTests.FakeFollow) {
        let (m, store, rig) = base.model(Self.hostsDch)
        m.setVisible(false)
        m.remoteOffMain = true
        m.setVisible(true)
        AgentWindowRemoteRowsTests().spin { rig.follows.count == 2 }
        XCTAssertEqual(rig.follows.count, 2)
        return (m, store, rig, try XCTUnwrap(rig.follows.last))
    }

    /// Parsed, and on its way to the main thread.
    private func parsed() { AgentRemoteFollowReader.queue.sync {} }

    func testALineIsReadOffMainAndAnExitComesAfterIt() throws {
        let (m, _, rig, f) = try offMain()
        defer { m.close() }
        f.send(Self.line([Self.row("api")], [Self.host()]))
        f.exit(0)
        parsed()
        XCTAssertEqual(names(m), [], "nothing on the caller's turn")
        AgentWindowRemoteRowsTests().spin { !rig.delays.isEmpty }
        XCTAssertEqual(names(m), ["api"])
        XCTAssertEqual(rig.delays, [1])
    }

    func testOfTheLinesThatWaitOnlyTheNewestIsParsed() {
        var got: [[String]] = [], exits: [Int32] = []
        let reader = AgentRemoteFollowReader(offMain: true, onList: { got.append($0.rows.map(\.name)) }, onExit: { exits.append($0) })
        let gate = DispatchSemaphore(value: 0)
        AgentRemoteFollowReader.queue.async { gate.wait() }
        for name in ["a", "b", "c"] { reader.read(Data(Self.line([Self.row(name)], [Self.host()]).utf8)) }
        reader.exited(0)
        gate.signal()
        parsed()
        drainMain()
        XCTAssertEqual(got, [["c"]])
        XCTAssertEqual(exits, [0])
        XCTAssertEqual(reader.parses, 1)
    }

    /// Each time the line is parsed already and waits for the main thread.
    func testALineThatArrivesAfterAHideACloseANewChildOrTheIslandOffIsDropped() throws {
        let late = Self.line([Self.row("late")], [Self.host()])
        typealias Act = @MainActor (AgentWindowModel) -> Void
        let acts: [(String, Act)] = [("hide", { $0.setVisible(false) }), ("close", { $0.close() }), ("island off", { $0.bind(nil) }),
                                     ("new child", { $0.setVisible(false); $0.remoteOffMain = false; $0.setVisible(true) })]
        for (what, act) in acts {
            let (m, _, rig, f) = try offMain()
            defer { m.close() }
            f.send(late)
            parsed()
            act(m)
            XCTAssertEqual(f.stops, 1, what)
            drainMain()
            XCTAssertEqual(names(m), [], what)
            f.send(late)
            f.exit(15)
            parsed()
            drainMain()
            XCTAssertEqual(names(m), [], "\(what): nor one sent after it")
            XCTAssertEqual(rig.delays, [], "\(what): its exit restarts nothing")
            XCTAssertEqual(rig.follows.count, what == "new child" ? 3 : 2, what)
        }
    }

    func testAHideWhileTheVersionIsAskedStartsNoChild() {
        let (m, _, rig) = base.model(Self.hostsDch)
        defer { m.close() }
        m.setVisible(false)
        m.remoteOffMain = true
        let asked = expectation(description: "asked")
        m.remoteFollowVersion = { defer { asked.fulfill() }; return [1, 305, 0] }
        m.setVisible(true)
        m.setVisible(false)
        wait(for: [asked], timeout: 5)
        drainMain()
        drainMain()
        XCTAssertEqual(rig.follows.count, 1)
    }

    func testAChildThatEndsBeforeItsFirstLineKeepsTheRowsAndTheNextAsksTheSame() throws {
        let (m, rig, f) = try waiting()
        defer { m.close() }
        f.exit(1)
        try XCTUnwrap(rig.pending.last)()
        try XCTUnwrap(rig.follows.last).exit(1)
        XCTAssertEqual(names(m), ["api", "web"])
        try XCTUnwrap(rig.pending.last)()
        XCTAssertEqual(rig.follows.map(\.args), Array(repeating: Self.withHosts, count: 4))
        XCTAssertEqual(rig.delays, [7, 1, 2])
    }

    /// F3: one host may send 1 MiB, and each line holds this Mac's rows too.
    func testALineOverOneMiBIsTaken() throws {
        XCTAssertEqual(AgentRemoteFollowLines.maxPending, 8 << 20)
        let (m, _, rig) = base.model(Self.hostsDch)
        defer { m.close() }
        let f = try XCTUnwrap(rig.follows.last)
        f.send(String(repeating: " ", count: 1 << 20))
        f.send(Self.line([Self.row("api")], [Self.host()]))
        XCTAssertEqual(names(m), ["api"])
    }
}
