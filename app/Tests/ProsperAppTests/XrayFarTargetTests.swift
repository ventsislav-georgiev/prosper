import AppKit
import ProsperControl
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngine

/// #3281: an X-ray read, an answer and Command-K of another Mac's session name that Mac on its own (`--host H --xray NAME`,
/// dch 1.306.0), so a session of this Mac named exactly "host:name" is never taken for it. An older dch keeps "host:name"
/// for the reads and is refused the two writes while such a namesake is here. Fakes only: no dch, no process, no window
/// on screen.
@MainActor
final class XrayFarTargetTests: XCTestCase {
    nonisolated static let dir = "/tmp/dch-test"
    /// This Mac's session named exactly as the other Mac's reads.
    let local = XrayTarget(name: "mini:api", dir: XrayFarTargetTests.dir)
    let far = XrayTarget(host: "mini", name: "api")!
    nonisolated static let takes = [1, 306, 0]
    /// The versions that take no host: one below, and not known.
    nonisolated static let older: [[Int]?] = [[1, 305, 1], nil]
    static let line = "api on mini cannot be told apart from a session of this Mac with the same name. Nothing was changed."

    private var saved: (probed: DchCommand.Binary?, names: @MainActor () -> Set<String>, shimmed: @MainActor () -> Bool)?

    override func setUp() {
        saved = (XrayPanels.probed, XrayPanels.namesHere, XrayPanels.shimmed)
        XrayPanels.shimmed = { false }
        XrayPanels.namesHere = { [] }
    }

    override func tearDown() {
        if let s = saved { (XrayPanels.probed, XrayPanels.namesHere, XrayPanels.shimmed) = (s.probed, s.names, s.shimmed) }
        saved = nil
    }

    private func probe(_ v: [Int]?) { XrayPanels.probed = v.map { DchCommand.Binary(path: "/fake/dch", version: $0) } }

    // MARK: the argv

    /// Every form: its flags after the beginning.
    private static let forms: [(name: String, args: (XrayTarget, [Int]?) -> [String], tail: [String])] = [
        ("read", { $0.args("tasks", dch: $1) }, ["--tasks", "--json"]),
        ("clear", { $0.args("clear", dch: $1) }, ["--clear", "--json"]),
        ("chapters", { $0.chaptersArgs(dch: $1) }, ["--json"]),
        ("follow", { $0.followArgs(tasks: true, schedules: true, dch: $1) }, ["--follow", "--tasks", "--memory", "--schedules", "--json"]),
        ("search", { $0.searchArgs("x y", scope: "project", dch: $1) }, ["--search", "x y", "--scope", "project", "--json"]),
        ("chapter", { $0.chapterArgs("f3:9", dch: $1) }, ["--chapter", "f3:9", "--json"]),
        ("ref, full", { $0.refArgs("a.swift", dch: $1) }, ["--ref", "a.swift", "--scope", "project", "--full", "--json"]),
        ("ref, light", { $0.lightArgs("a.swift", budget: 90, dch: $1) }, ["--ref", "a.swift", "--scope", "project", "--budget-ms", "90", "--json"]),
        ("recap", { $0.sinceArgs(Date(timeIntervalSince1970: 1_700_000_000), dch: $1) }, ["--since", "1700000000", "--json"]),
        ("answer", { $0.answerArgs("OQ-7", notify: "api-qa", dch: $1) }, ["--answer", "OQ-7", "-", "--json", "--notify", "api-qa"]),
    ]

    func testEveryFormNamesTheHostFromDch1306() {
        for f in Self.forms {
            for v in [Self.takes, [1, 306, 1], [2, 0, 0]] {
                XCTAssertEqual(f.args(far, v), ["--host", "mini", "--xray", "api"] + f.tail, f.name)
                XCTAssertEqual(f.args(local, v), ["--xray", "mini:api"] + f.tail, "\(f.name): this Mac's, as it was")
            }
            for v in Self.older {
                XCTAssertEqual(f.args(far, v), ["--xray", "mini:api"] + f.tail, "\(f.name): an older dch, as it was")
                XCTAssertEqual(f.args(local, v), ["--xray", "mini:api"] + f.tail, f.name)
            }
        }
    }

    func testTheHostIsOneWordAndABadOneIsNoTarget() {
        for host in ["me@mini", "mini.example.com", "me@mini.example.com", "fd7a::1", "a b"] {
            XCTAssertEqual(XrayTarget(host: host, name: "api")?.head(dch: Self.takes), ["--host", host, "--xray", "api"])
        }
        for (host, name) in [("", "api"), ("-oProxy", "api"), ("mini", ""), ("mini", "-k")] {
            XCTAssertTrue(XrayTarget(host: host, name: name) == nil, "\(host) \(name)")
            XCTAssertTrue(XrayTarget.of(key: AgentSessionKey(dir: "@" + host, name: name)) == nil, "\(host) \(name)")
        }
        XCTAssertEqual(XrayTarget.of(key: AgentSessionKey(dir: "@mini", name: "api")), far)
        XCTAssertEqual(XrayTarget.of(key: AgentSessionKey(dir: Self.dir, name: "mini:api")), local)
    }

    /// What `split` reads back; the shim, which has no --host, gets "host:name".
    func testTheBeginningIsReadBackInBothForms() {
        XCTAssertEqual(XrayTarget.split(["--host", "mini", "--xray", "api", "--json"])?.rest, ["--json"])
        XCTAssertEqual(XrayTarget.split(["--host", "mini", "--xray", "api", "--json"])?.name, "mini:api")
        XCTAssertEqual(XrayTarget.split(["--xray", "mini:api", "--json"])?.head, ["--xray", "mini:api"])
        for bad in [[], ["--xray"], ["--host", "mini", "--xray"], ["--host", "mini", "--say", "api"], ["--json", "x"]] {
            XCTAssertTrue(XrayTarget.split(bad) == nil, "\(bad)")
        }
        XCTAssertEqual(DchShimBackend.xrayArgs(["--host", "mini", "--xray", "api", "--tasks", "--json"]), ["xray", "mini:api", "--tasks"])
        XCTAssertTrue(DchShimBackend.xrayArgs(["--host", "mini", "--xray", "a/b", "--json"]) == nil)
        XrayPanels.shimmed = { true }
        probe(Self.takes)
        XCTAssertTrue(XrayPanels.hostVersion == nil, "a shim takes no host, whatever the bundled dch is")
    }

    func testTheEnginesReadsNameTheHostToo() {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        for (c, tail) in [("xray.chapters", ["--json"]), ("xray.tasks", ["--tasks", "--json"]), ("xray.memory", ["--memory", "--json"]),
                          ("xray.recap", ["--since", "1700000000", "--json"])] {
            XCTAssertEqual(DCHControl.xrayForm(c, far, since: since, dch: Self.takes)?.argv, ["--host", "mini", "--xray", "api"] + tail)
            XCTAssertEqual(DCHControl.xrayForm(c, far, since: since, dch: nil)?.argv, ["--xray", "mini:api"] + tail)
        }
    }

    // MARK: two targets

    func testANamesakeIsAnotherTargetInEveryStore() {
        XCTAssertEqual(local.name, far.name, "they read the same")
        XCTAssertNotEqual(local, far)
        XCTAssertEqual(Set([local, far, XrayTarget(host: "studio", name: "api")!]).count, 3)
        XCTAssertNotEqual(XrayTarget(host: "a:b", name: "c"), XrayTarget(host: "a", name: "b:c"), "one word, two sessions")
        let p = XrayPanels()
        p.keep(local, XrayPanels.Kept(anchors: ["m2": 1]))
        XCTAssertTrue(p.kept[far] == nil)
        p.keep(far, XrayPanels.Kept(anchors: ["m3": 2]))
        XCTAssertEqual(p.kept[local]?.anchors, ["m2": 1])
        let refs = XrayRefResults()
        func key(_ t: XrayTarget) -> XrayRefResults.Key { .init(target: t, ref: "a.swift", light: false, scope: "project") }
        refs.put(key(local), Data("here".utf8))
        XCTAssertTrue(refs.get(key(far)) == nil)
        XCTAssertTrue(refs.get(key(local)) != nil)
    }

    /// The extension's lists and answers go by the bare name of a session of this Mac: another Mac's read never fills them.
    func testAnotherMacsQuestionsAreNoRouteOfTheNamesake() async {
        let routes = XrayAnswerRoutes()
        routes.record(far, XrayTasks.parse(XrayAnswerTests.out()))
        XCTAssertFalse(routes.isOpen("mini:api", "OQ-7"))
        routes.record(local, XrayTasks.parse(XrayAnswerTests.out()))
        XCTAssertTrue(routes.isOpen("mini:api", "OQ-7"))
        routes.record(far, XrayTasks.parse(XrayAnswerTests.out(rows: [XrayAnswerTests.answered])))
        XCTAssertEqual(routes.routes["mini:api"]?.target, local)
        XCTAssertTrue(routes.isOpen("mini:api", "OQ-7"), "still the local one's")
        let p = XrayPanelModel(target: XrayTarget(host: "mini", name: "api-3281")!, tab: .questions)
        p.takeQuestions((0, XrayAnswerTests.out()))
        XCTAssertTrue(ExtensionFeedXrayQuestions.shared.snapshot()["mini:api-3281"] == nil)
    }

    // MARK: follow and requests

    func testAFollowIsStartedAtTheHostAndTheTwoAreApart() {
        let was = (XrayPanels.followOK, XrayPanels.follow)
        defer { (XrayPanels.followOK, XrayPanels.follow) = was }
        XrayPanels.followOK = { true }
        for (v, head) in [(Self.takes, ["--host", "mini", "--xray", "api"]), ([1, 305, 1], ["--xray", "mini:api"])] {
            let fake = XrayFollowTests.Fake(), follows = XrayFollows()
            XrayPanels.follow = fake.follow
            probe(v)
            let a = follows.attach(far, dch: "/fake/dch"), b = follows.attach(local, dch: "/fake/dch")
            XCTAssertFalse(a === b)
            XCTAssertEqual(fake.args.map { Array($0.prefix(head.count)) }.first, head)
            XCTAssertEqual(fake.args.last.map { Array($0.prefix(3)) }, ["--xray", "mini:api", "--follow"])
        }
    }

    /// The warm line dials the host; one dialled before this Mac's dch took a host is closed, never asked again.
    func testTheWarmLineIsDialledAnewWhenDchTakesTheHost() async {
        let spawns = XrayRequestsTests.Spawns { XrayRequestsTests.Child(reply: XrayRequestsTests.echo) }
        let r = XrayRequests()
        r.spawn = spawns.spawn
        r.shimmed = { false }
        let cold: XrayPanels.Run = { _, _, _ in (99, Data()) }
        for v in [[1, 305, 1], Self.takes, Self.takes] {
            probe(v)
            let out = await r.run(for: far, cold: cold)("/fake/dch", far.args("clear", dch: XrayPanels.hostVersion), [:])
            XCTAssertEqual(out.status, 0, "warm")
        }
        XCTAssertEqual(spawns.calls, [["--xray", "mini:api", "--requests", "--json"], ["--host", "mini", "--xray", "api", "--requests", "--json"]])
        XCTAssertEqual(spawns.children.first?.inputClosed, true)
        XCTAssertEqual(spawns.children.first?.writes.count, 1)
        XCTAssertEqual(spawns.children.last?.writes.count, 2, "one line for both")
        XCTAssertEqual(spawns.children.last?.writes.last?["argv"] as? [String], ["--clear", "--json"])
        r.windowClosed()
    }

    // MARK: answer

    private func panel(_ t: XrayTarget, _ rec: XrayAnswerTests.Recorder) -> XrayPanelModel {
        let p = XrayPanelModel(target: t, tab: .questions)
        p.now = { XrayChaptersTests.base }
        p.takeQuestions((0, XrayAnswerTests.out()))
        p.dch = "/fake/dch"
        p.run = rec.run
        return p
    }

    private func recorder() -> XrayAnswerTests.Recorder { .init((0, Data(#"{"answered":true,"id":"OQ-7"}"#.utf8))) }

    /// Opens the editor, runs `between` (the time from the drawing to the press), presses Send.
    private func answer(_ p: XrayPanelModel, between: () -> Void = {}) async {
        guard let q = p.questions?.tasks.first(where: { $0.id == "OQ-7" }) else { return XCTFail("no open row") }
        p.openAnswer(q)
        p.answerText = "9090"
        between()
        p.sendAnswer()
        await p.answerTask?.value
        await p.reads()
    }

    private static let tail = ["--answer", "OQ-7", "-", "--json", "--notify", "api"]

    func testAnAnswerIsWrittenAtTheHost() async {
        let rows: [(version: [Int], names: [String], head: [String])] = [
            (Self.takes, ["mini:api"], ["--host", "mini", "--xray", "api"]),   // a namesake is no matter
            ([1, 305, 1], ["api", "studio:api"], ["--xray", "mini:api"]),
        ]
        for (v, names, head) in rows {
            probe(v)
            XrayPanels.namesHere = { Set(names) }
            let rec = recorder(), p = panel(far, rec)
            await answer(p)
            let calls = rec.calls.map(\.args)
            XCTAssertEqual(calls.filter { $0.contains("--answer") }, [head + Self.tail])
            XCTAssertEqual(calls.last, head + ["--questions", "--json"], "the read after it")
            XCTAssertTrue(p.answerQuestion == nil, "sent")
        }
    }

    /// An older dch and a namesake: nothing runs, the line stands, the text stays. The namesake that comes after the
    /// drawing counts, the one that went before the press does not.
    func testAnOlderDchIsRefusedAnAnswerWithANamesake() async {
        probe([1, 305, 1])
        XrayPanels.namesHere = { ["mini:api"] }
        let rec = recorder(), p = panel(far, rec)
        await answer(p)
        XCTAssertEqual(rec.count("--answer"), 0)
        XCTAssertEqual(p.answerLine, Self.line)
        XCTAssertEqual(p.answerText, "9090")
        XCTAssertFalse(p.sending)
        await answer(p) { XrayPanels.namesHere = { [] } }
        XCTAssertEqual(rec.count("--answer"), 1, "gone at the press")

        let late = recorder(), q = panel(far, late)
        await answer(q) { XrayPanels.namesHere = { ["mini:api"] } }
        XCTAssertEqual(late.count("--answer"), 0, "here at the press")
        XCTAssertEqual(q.answerLine, Self.line)

        let own = recorder(), l = panel(local, own)
        await answer(l)
        XCTAssertEqual(own.calls.first { $0.args.contains("--answer") }?.args.prefix(2), ["--xray", "mini:api"], "this Mac's own is never refused")
    }

    /// Not known (nil) is refused as an older one is; from 1.306.0 on nothing is.
    func testTheRefusalGoesByTheVersionAtThePress() {
        XrayPanels.namesHere = { ["mini:api"] }
        for v in Self.older {
            probe(v)
            XCTAssertEqual(XrayPanels.namesakeRefusal(far), Self.line)
            XCTAssertTrue(XrayPanels.namesakeRefusal(local) == nil)
        }
        probe(Self.takes)
        XCTAssertTrue(XrayPanels.namesakeRefusal(far) == nil)
        XrayPanels.shimmed = { true }
        XCTAssertEqual(XrayPanels.namesakeRefusal(far), Self.line, "a shim gets host:name")
    }

    /// #3298: an older dch looks for the socket file, and this Mac's disk ignores case.
    func testANamesakeInAnotherCaseIsRefusedBelow1306Only() {
        XrayPanels.namesHere = { ["web", "Mini:API"] }
        probe([1, 305, 1])
        XCTAssertEqual(XrayPanels.namesakeRefusal(far), Self.line)
        probe(Self.takes)
        XCTAssertTrue(XrayPanels.namesakeRefusal(far) == nil)
        XrayPanels.shimmed = { true }
        XCTAssertEqual(XrayPanels.namesakeRefusal(far), Self.line, "a shim gets host:name")
        XrayPanels.namesHere = { ["Mini:API2", "mini:ap", "API"] }
        XCTAssertTrue(XrayPanels.namesakeRefusal(far) == nil, "another name")
    }

    /// The names: live sessions and this Mac's History records, not another Mac's record.
    func testTheNamesAreTheLiveSessionsAndTheHistoryOfThisMac() {
        let rows = AgentEndSymbolTests()
        XCTAssertEqual(XrayPanels.names(nil), [])
        XCTAssertEqual(XrayPanels.names(rows.store([rows.session("mini:api")])), ["mini:api"])
        XCTAssertEqual(XrayPanels.names(rows.store([rows.session("web")], history: [rows.record("mini:api")])), ["web", "mini:api"])
        XCTAssertEqual(XrayPanels.names(rows.store([], history: [DchHistoryRecord(key: AgentSessionKey(dir: "@studio", name: "mini:api"))])), [])
    }

    // MARK: Command-K

    func testCommandKClearsAtTheHostOrIsRefusedWhole() async throws {
        let base = XrayClearTests(), runs = XrayClearTests.Runs()
        let head = ["/fake/dch", "--host", "mini", "--xray", "api", "--clear", "--json"]
        let old = ["/fake/dch", "--xray", "mini:api", "--clear", "--json"]
        await base.withSeams(runs) { _ in
            let r = base.rig(AgentSessionKey(dir: "@mini", name: "api"))
            defer { base.tearDown(r) }
            r.t.announce = { _ in }
            var want: [[String]] = [], clears = 0
            let rows: [(version: [Int]?, namesake: Bool, sent: [String]?)] = [
                (Self.takes, true, head), ([1, 305, 1], false, old), (nil, false, old), ([1, 305, 1], true, nil), (nil, true, nil),
            ]
            for (v, namesake, sent) in rows {
                probe(v)
                XrayPanels.namesHere = { namesake ? ["mini:api"] : [] }
                XCTAssertTrue(r.v.performKeyEquivalent(with: XrayClearTests.cmd("k")))
                if let sent {
                    want.append(sent)
                    clears += 1
                    XCTAssertTrue(r.t.notice == nil)
                    let n = want.count
                    await base.until { runs.calls.count == n }
                } else {
                    XCTAssertEqual(r.t.notice, Self.line)
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                XCTAssertEqual(runs.calls, want)
                XCTAssertEqual(r.clears, clears, "a refused one clears nothing here either")
            }
        }
    }

    // MARK: this Mac's dch became newer

    /// What was read as "host:name" may be the namesake's: rows, follow and drawer of the other Mac go, this Mac's stay.
    func testWhatAnOlderDchReadOfAnotherMacIsForgotten() {
        let was = (XrayPanels.followOK, XrayPanels.follow, XrayPanels.dch)
        defer { (XrayPanels.followOK, XrayPanels.follow, XrayPanels.dch) = was }
        let fake = XrayFollowTests.Fake()
        (XrayPanels.followOK, XrayPanels.follow, XrayPanels.dch) = ({ true }, fake.follow, { XrayPanels.probed?.path })
        let p = XrayPanels(), here = UUID(), there = UUID()
        p.open = [here: XrayPanelModel(target: local, tab: .tasks), there: XrayPanelModel(target: far, tab: .tasks)]
        for t in [local, far] { p.keep(t, .init(anchors: [:])); _ = p.follows.attach(t, dch: "/fake/dch") }
        p.forgetFar()
        XCTAssertEqual(Set(p.open.keys), [here])
        XCTAssertEqual(Set(p.kept.keys), [local])
        XCTAssertEqual(p.follows.follows.map(\.target), [local])

        let shared = XrayPanels.shared
        for (from, to, stays) in [([1, 305, 1], [1, 305, 2], true), (Self.takes, [1, 307, 0], true), ([1, 305, 1], Self.takes, false)] {
            probe(from)
            shared.keep(far, .init(anchors: [:]))
            XrayPanels.publish(DchCommand.Binary(path: "/fake/dch", version: to))
            XCTAssertEqual(shared.kept[far] != nil, stays, "\(from) to \(to)")
        }
    }

    @MainActor private final class Turns { var n = 0 }

    /// #3298 (QA q2504): a dch shim set or taken away with drawers open: the other Mac's goes, this Mac's stays, once.
    func testAShimSetOrTakenAwayForgetsAnotherMacsDrawer() {
        let wasDch = XrayPanels.dch, shared = XrayPanels.shared, here = UUID(), there = UUID()
        var gate = true, on = false
        let opened = Turns()
        XrayPanels.dch = { gate ? "/fake/dch" : nil }
        XrayPanels.shimmed = { on }
        let seen = NotificationCenter.default.addObserver(forName: XrayPanels.gateOpened, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { opened.n += 1 }
        }
        defer {
            NotificationCenter.default.removeObserver(seen)
            XrayPanels.dch = wasDch
            (shared.open[here], shared.open[there]) = (nil, nil)
            shared.forgetFar()
        }
        probe(Self.takes)
        shared.open[here] = XrayPanelModel(target: local, tab: .tasks)
        func step(_ to: Bool, gone: Bool, turns: Int, _ why: String) {
            shared.open[there] = XrayPanelModel(target: far, tab: .tasks)
            shared.keep(far, .init(anchors: [:]))
            shared.keep(local, .init(anchors: [:]))
            XrayPanels.shimChange { on = to }
            XCTAssertEqual(shared.open[there] == nil, gone, why)
            XCTAssertEqual(shared.kept[far] == nil, gone, why)
            XCTAssertTrue(shared.open[here] != nil && shared.kept[local] != nil, "\(why): this Mac's stays")
            XCTAssertEqual(opened.n, turns, why)
        }
        step(true, gone: true, turns: 1, "on")
        step(true, gone: false, turns: 1, "on again")
        step(false, gone: true, turns: 2, "off")
        step(false, gone: false, turns: 2, "off again")
        step(true, gone: true, turns: 3, "on once more")
        gate = false
        step(false, gone: true, turns: 3, "off, after the shim stopped offering xray")
        gate = true
        probe([1, 305, 1])
        step(true, gone: false, turns: 3, "an older dch: host:name before and after")
    }

    /// The one place that writes the setting goes that way.
    func testTheSettingGoesThroughShimChange() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/SettingsWindow.swift"), encoding: .utf8)
        let writes = text.split(separator: "\n").filter { $0.contains("Preferences.sessionBackendPath = ") }
        XCTAssertEqual(writes.count, 1)
        XCTAssertTrue(writes.allSatisfy { $0.contains("XrayPanels.shimChange { Preferences.sessionBackendPath = ") })
    }
}
