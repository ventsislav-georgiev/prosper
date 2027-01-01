import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3307: a dch shim's file that breaks, is repaired or changed outside Settings reaches an open X-ray panel at its next
/// read (XrayPanelModel.versionNow). The file is a made-up reader (XrayPanels.shimmed and dch), the runs go to a fake
/// that answers by path, the clock is injected and the ticks are called by hand: no file, no dch, no window.
@MainActor
final class XrayShimFileTests: XCTestCase {
    nonisolated static let shim = "/fake/shim", bundled = "/fake/dch"
    nonisolated static let takes = [1, 306, 0]
    nonisolated static let dir = "/tmp/dch-test"

    /// The made-up file: whether it is usable, whether it said it offers X-ray, and how often each was asked.
    private final class File {
        var works = true, offers = true
        var path = XrayShimFileTests.shim, changed = 1
        var asks = 0, gates = 0
    }

    /// The runs, by path. The shim's Tasks list has four rows, the bundled dch's one.
    private final class Runs: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(path: String, args: [String])] = []
        var calls: [(path: String, args: [String])] { lock.withLock { all } }
        var paths: [String] { calls.map(\.path) }
        func count(_ path: String, _ form: String) -> Int { calls.filter { $0.path == path && $0.args.contains(form) }.count }
        var run: XrayPanels.Run {
            { [self] path, args, _ in
                lock.withLock { all.append((path, args)) }
                if args.contains("--memory") { return XrayPollTests.mem }
                return path == XrayShimFileTests.shim ? XrayPollTests.ok : (0, XrayShimFileTests.one)
            }
        }
    }

    /// The fixture's header, its first row and its end.
    nonisolated static var one: Data {
        XrayPanelTasksTests.ndjson([XrayPanelTasksTests.header, XrayPanelTasksTests.rows[0], XrayPanelTasksTests.done])
    }

    private var back: (() -> Void)?
    private var file = File()
    private let clock = XrayPollTests.Clock()

    override func setUp() {
        let was = (XrayPanels.probed, XrayPanels.shimmed, XrayPanels.dch, XrayPanels.window, XrayPanels.questionsTab, XrayPanels.shimFile)
        back = { (XrayPanels.probed, XrayPanels.shimmed, XrayPanels.dch, XrayPanels.window, XrayPanels.questionsTab, XrayPanels.shimFile) = was }
        let f = File()
        file = f
        probe(Self.takes)
        XrayPanels.shimmed = { f.asks += 1; return f.works }
        XrayPanels.shimFile = { f.works ? "\(f.path) \(f.changed)" : nil }
        XrayPanels.dch = { f.gates += 1; return f.works ? (f.offers ? f.path : nil) : XrayPanels.probed?.path }
    }

    override func tearDown() {
        back?()
        back = nil
    }

    private func probe(_ v: [Int]) { XrayPanels.probed = DchCommand.Binary(path: Self.bundled, version: v) }

    private func open(_ p: XrayPanelModel, _ runs: Runs) async {
        p.read(dch: file.works ? Self.shim : Self.bundled, run: runs.run)
        await p.reading?.value
    }

    private func tick(_ p: XrayPanelModel, after s: TimeInterval) async {
        clock.t += s
        p.tick()
        await p.reading?.value
        await p.questionsReading?.value
    }

    private func rows(_ p: XrayPanelModel) -> Int? { p.tasks?.tasks.count }

    func testAPanelShowsTheShimThenTheBundledDchThenTheShimAgain() async {
        let runs = Runs(), p = XrayPollTests().panel(clock)
        await open(p, runs)
        XCTAssertEqual(rows(p), 4, "works: the shim's list")
        XCTAssertEqual(Set(runs.paths), [Self.shim])

        file.works = false
        await tick(p, after: 5)
        XCTAssertEqual(rows(p), 1, "broken: the bundled dch's list, at the next poll")
        XCTAssertEqual(runs.count(Self.shim, "--tasks"), 1, "the broken one is not run")
        XCTAssertEqual(runs.count(Self.bundled, "--memory"), 1, "every read of the open, not the shown tab's alone")

        (file.works, file.offers) = (true, false)
        let n = runs.calls.count
        await tick(p, after: 5)
        XCTAssertEqual(runs.calls.count, n, "repaired, but it has not said yet what it offers: nothing runs")
        XCTAssertEqual(rows(p), 1, "the rows stay")
        XCTAssertEqual(p.tasksFails, 1, "asked again after the short wait of a failed read")

        file.offers = true
        await tick(p, after: 2)
        XCTAssertEqual(rows(p), 4, "repaired: the shim's list again")
        XCTAssertEqual(runs.count(Self.shim, "--memory"), 2)
        XCTAssertEqual(p.tasksFails, 0)
    }

    func testTheSameVersionTwiceIsNoSecondLook() async {
        let runs = Runs(), p = XrayPollTests().panel(clock)
        await open(p, runs)
        file.works = false
        await tick(p, after: 5)
        let (gates, memory) = (file.gates, runs.count(Self.bundled, "--memory"))
        for n in 1...3 {
            let asks = file.asks
            await tick(p, after: 60)
            XCTAssertEqual(file.asks, asks + 1, "poll \(n): the file is asked about once, as before")
        }
        XCTAssertEqual(runs.count(Self.bundled, "--tasks"), 4, "the look and three polls")
        XCTAssertEqual(runs.count(Self.bundled, "--memory"), memory, "no second look")
        XCTAssertEqual(file.gates, gates)
        let asks = file.asks
        await tick(p, after: 1)
        XCTAssertEqual(file.asks, asks, "a tick with no read due asks nothing")
    }

    /// One working shim for another: a new path in Settings, then a new file at the same path. Both have the version nil.
    func testAnotherShimIsLookedAtOnce() async {
        let runs = Runs(), p = XrayPollTests().panel(clock)
        await open(p, runs)
        file.path = "/fake/other"
        await tick(p, after: 5)
        await tick(p, after: 60)
        XCTAssertEqual(runs.count("/fake/other", "--memory"), 1, "one look")
        XCTAssertEqual(runs.count("/fake/other", "--tasks"), 2, "the look and a poll")
        let old = runs.count(Self.shim, "--tasks")
        file.changed = 2
        await tick(p, after: 60)
        XCTAssertEqual(runs.count("/fake/other", "--memory"), 2, "the file is another one")
        await tick(p, after: 60)
        XCTAssertEqual(runs.count("/fake/other", "--memory"), 2)
        XCTAssertEqual(runs.count(Self.shim, "--tasks"), old, "the one before is not run any more")
    }

    func testAnotherVersionOfDchIsLookedAtOnce() async {
        file.works = false
        let runs = Runs(), p = XrayPollTests().panel(clock)
        await open(p, runs)
        probe([1, 307, 0])
        await tick(p, after: 5)
        await tick(p, after: 60)
        XCTAssertEqual(runs.count(Self.bundled, "--memory"), 2, "one look")
        XCTAssertEqual(runs.count(Self.bundled, "--tasks"), 3)
    }

    func testAHiddenOrClosedPanelDoesNothing() async {
        let runs = Runs(), p = XrayPollTests().panel(clock)
        var visible = false
        p.paneState = { (visible, true) }
        await open(p, runs)
        file.works = false
        let (n, asks, gates) = (runs.calls.count, file.asks, file.gates)
        for _ in 1...3 { await tick(p, after: 60) }
        XCTAssertEqual(runs.calls.count, n)
        XCTAssertEqual([file.asks, file.gates], [asks, gates], "hidden: the file is not asked about")
        visible = true
        await tick(p, after: 60)
        XCTAssertEqual(rows(p), 1, "shown again: the bundled dch's list")
        p.stop()
        file.works = true
        let (m, later) = (runs.calls.count, file.asks)
        await tick(p, after: 60)
        XCTAssertEqual(runs.calls.count, m)
        XCTAssertEqual(file.asks, later, "closed")
    }

    /// Each kind of read compares: none runs the path the panel opened with once the file changed.
    func testEveryReadCompares() async {
        XrayPanels.questionsTab = { true }
        let reads: [(String, (XrayPanelModel, Runs) -> Void)] = [
            ("memory", { p, _ in p.readMemory() }),
            ("questions", { p, r in p.readQuestions(Self.shim, r.run) }),
            ("chapters", { p, r in p.readChapters(Self.shim, r.run) }),
            ("the open's", { p, _ in p.readBoth() }),
        ]
        for (name, read) in reads {
            (file.works, file.offers) = (true, true)
            let runs = Runs(), p = XrayPollTests().panel(clock)
            await open(p, runs)
            let n = runs.calls.count
            (file.works, file.offers) = (false, true)
            read(p, runs)
            await p.reading?.value
            await p.questionsReading?.value
            XCTAssertEqual(Set(runs.paths.dropFirst(n)), [Self.bundled], name)
            XCTAssertEqual(rows(p), 1, name)
        }
    }

    /// What the other dch refused is asked again, and its follow ends: a new one starts with the path of now.
    func testRefusalsAndTheFollowOfTheOtherDchEnd() async {
        let was = (XrayPanels.followOK, XrayPanels.follow)
        defer { (XrayPanels.followOK, XrayPanels.follow) = was }
        probe([1, 80, 0])   // a follow without Tasks: the Tasks poll runs beside it
        final class Follows { var started: [String] = []; var stopped = 0 }
        let f = Follows()
        XrayPanels.followOK = { true }
        XrayPanels.follow = { path, _, _, _, _ in f.started.append(path); return { f.stopped += 1 } }
        let runs = Runs(), panels = XrayPanels(), p = XrayPollTests().panel(clock)
        p.panels = panels
        p.fromDch = { true }
        await open(p, runs)
        XCTAssertEqual(f.started, [Self.shim])
        (p.refused, p.searchable, p.searchGone) = ([.memory], false, "needs a newer dch")
        file.works = false
        await tick(p, after: 5)
        XCTAssertEqual(f.started, [Self.shim, Self.bundled])
        XCTAssertEqual(f.stopped, 1)
        XCTAssertEqual(panels.follows.follows.count, 1)
        XCTAssertTrue(p.refused.isEmpty && p.searchable && p.searchGone == nil)
        XCTAssertEqual(rows(p), 1)
        p.stop()
    }

    /// Another Mac's drawer: what was read as "host:name" may be a namesake's, so it closes and its window opens it
    /// again. A hidden drawer of another Mac stays as it is, and so does this Mac's.
    func testAnotherMacsDrawerInSightOpensAgainAndAHiddenOneStays() async throws {
        let runs = Runs(), panels = XrayPanels(), seen = UUID(), hidden = UUID(), here = UUID()
        let far = try XCTUnwrap(XrayTarget(host: "mini", name: "api")), other = try XCTUnwrap(XrayTarget(host: "mini", name: "web"))
        let local = XrayTarget(name: "api", dir: Self.dir)
        let p = XrayPanelModel(target: far, tab: .tasks)
        var asked: [UUID] = []
        XrayPanels.window = { asked.append($0); return nil }
        panels.open = [seen: p, hidden: XrayPanelModel(target: other, tab: .tasks), here: XrayPanelModel(target: local, tab: .tasks)]
        defer { panels.open = [:] }
        p.now = { [clock] in clock.t }
        p.paneState = { (true, true) }
        await open(p, runs)
        XCTAssertEqual(runs.calls.last?.args.contains("mini:api"), true, "a shim gets host:name")
        for t in [far, local] { panels.keep(t, .init(anchors: [:])) }
        asked = []
        let n = runs.calls.count
        file.works = false
        await tick(p, after: 15)
        XCTAssertEqual(Set(panels.open.keys), [hidden, here])
        XCTAssertEqual(Set(panels.kept.keys), [local])
        XCTAssertEqual(asked, [seen], "its window opens it again")
        XCTAssertEqual(runs.calls.count, n, "the closed one reads nothing")
    }
}
