@testable import ProsperExtensions
import Foundation
import ProsperExtensionKit
import XCTest
@testable import ProsperApp
@testable import ProsperAgentPool
@testable import ProsperDCH

/// #2669 (Atrium GAP-3): questions.list, questions.changed and questions.answer's isOpen cover every live session the
/// rows name, read when a row's `questions` count moves (ExtensionQuestionsWatch). Fake reads (the fixture of
/// XrayAnswerTests), a scratch store and routes, in-memory rows: no dch, no transcript, no home.
@MainActor
final class ExtensionQuestionsWatchTests: XCTestCase {
    private let ext = "com.example.board"
    private let dirA = "/Users/example/.dch-a"

    // MARK: fakes

    /// The fake `--questions` read: every call recorded; answers `out` (nil: a failed read); `held` reads wait for open().
    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [XrayTarget] = []
        private var _out: Data? = XrayAnswerTests.out()
        private var _held = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        var calls: [XrayTarget] { lock.withLock { _calls } }
        var out: Data? { get { lock.withLock { _out } } set { lock.withLock { _out = newValue } } }
        var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
        func open() {
            let w = lock.withLock { () -> [CheckedContinuation<Void, Never>] in let w = waiting; waiting = []; _held = false; return w }
            for c in w { c.resume() }
        }
        var read: ExtensionQuestionsWatch.Read {
            { [self] t in
                let hold = lock.withLock { () -> Bool in _calls.append(t); return _held }
                if hold {
                    await withCheckedContinuation { c in
                        // opened meanwhile: go on at once (open() resumes only what waits)
                        let now = lock.withLock { () -> Bool in if _held { waiting.append(c); return false }; return true }
                        if now { c.resume() }
                    }
                }
                return out.map { XrayTasks.parse($0) }
            }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var _on: Bool
        private var _hits = 0
        init(_ on: Bool) { _on = on }
        var on: Bool { get { lock.withLock { _on } } set { lock.withLock { _on = newValue } } }
        var hits: Int { lock.withLock { _hits } }
        func hit() { lock.withLock { _hits += 1 } }
    }

    private final class Rows: ExtensionFeedSources, @unchecked Sendable {
        private let lock = NSLock()
        private var _byDir: [(dir: String, json: Data)] = []
        let store: ExtensionFeedXrayQuestions
        init(_ store: ExtensionFeedXrayQuestions) { self.store = store }
        var byDir: [(dir: String, json: Data)] { get { lock.withLock { _byDir } } set { lock.withLock { _byDir = newValue } } }
        func sessionRows() -> [JSONValue] {
            byDir.flatMap { (try? JSONDecoder().decode([JSONValue].self, from: $0.json)) ?? [] }
        }
        func questions() -> [String: [Question]] { store.snapshot() }
        func poolStatus() -> CCPoolStatus? { nil }
    }

    private final class Sink: ExtensionPushSink, @unchecked Sendable {
        private let lock = NSLock()
        private var _pushes: [Push] = []
        func push(_ envelope: Data) {
            guard case .push(let p)? = try? Envelope.decode(envelope) else { return }
            lock.withLock { _pushes.append(p) }
        }
        func of(_ e: Event) -> [Push] { lock.withLock { _pushes.filter { $0.event == e } } }
    }

    private struct Rig {
        let reader: Reader
        let store: ExtensionFeedXrayQuestions
        let routes: XrayAnswerRoutes
        let rows: Rows
        let wanted: Flag
        let watch: ExtensionQuestionsWatch
        let grants: ExtensionGrantStore
        let feeds: ExtensionFeeds
    }

    private func rig(wanted on: Bool = true) -> Rig {
        let reader = Reader(), store = ExtensionFeedXrayQuestions(), routes = XrayAnswerRoutes()
        let rows = Rows(store), wanted = Flag(on)
        let watch = ExtensionQuestionsWatch(read: reader.read, record: { t, q in
            await MainActor.run {
                store.record(t.name, q.feedQuestions)
                routes.record(t, q)
            }
        })
        watch.setWanted { wanted.on }
        let grants = ExtensionGrantStore(defaults: scratchDefaults("questions-watch"), center: NotificationCenter())
        grants.grantFeeds(holder())
        return Rig(reader: reader, store: store, routes: routes, rows: rows, wanted: wanted, watch: watch, grants: grants,
                   feeds: ExtensionFeeds(sources: rows, grants: grants))
    }

    private func holder() -> GrantHolder {
        GrantHolder(id: ext, trusted: true, isSystem: false, requested: [.feedSessions, .feedQuestions])
    }

    /// One dir's `--ls-json` array: each (name, questions count; nil: no key, a string: a non-number) with a group.
    private func dir(_ rows: [(String, Any?)], group: String = "work") -> Data {
        let list: [[String: Any]] = rows.map { name, n in
            var o: [String: Any] = ["name": name, "state": "idle", "group": group]
            if let n { o["questions"] = n }
            return o
        }
        // sorted keys: two dictionaries with the same keys can serialize them in different orders (CI flake 12-16)
        return (try? JSONSerialization.data(withJSONObject: list, options: .sortedKeys)) ?? Data()
    }

    private func set(_ r: Rig, _ rows: [(String, Any?)]) -> [(dir: String, json: Data)] {
        r.rows.byDir = [(dir: dirA, json: dir(rows))]
        return r.rows.byDir
    }

    /// Waits (at most 5 s) until `cond` holds; a timeout fails the row.
    private func until(_ what: String, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !cond() {
            if Date() > end { return XCTFail("timed out: \(what)") }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Waits until no read runs (every started read recorded and finished).
    private func settled(_ r: Rig) async {
        await until("reads settle") { r.watch.inFlight.isEmpty }
    }

    private func qids(_ o: Reply.Outcome) -> [String] {
        guard case .success(let v) = o, case .array(let qs)? = v["questions"] else { return [] }
        return qs.compactMap { $0["qid"]?.stringValue }
    }

    private func sessions(_ o: Reply.Outcome) -> [String] {
        guard case .success(let v) = o, case .array(let qs)? = v["questions"] else { return [] }
        return qs.compactMap { $0["session"]?.stringValue }
    }

    // MARK: coverage

    /// A session no X-ray panel ever read: its row count is above 0, so one `--questions` read of it runs (with its own
    /// dir), and questions.list then has its questions, the Open one included.
    func testASessionNeverOpenedInXrayHasItsOpenQuestionInQuestionsList() async {
        let r = rig()
        XCTAssertTrue(r.feeds.liveQuestions(rows: r.feeds.rows()).isEmpty)
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 1)])), ["api"])
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 1)
        XCTAssertEqual(r.reader.calls.last, XrayTarget(name: "api", dir: dirA))
        let all = r.feeds.questionsList(Request(id: "1", op: .questionsList), holder())
        XCTAssertEqual(qids(all), ["OQ-7", "OQ-1"])
        XCTAssertEqual(sessions(all), ["api", "api"])
        XCTAssertTrue(r.routes.isOpen("api", "OQ-7"))
    }

    /// #3596: a dir whose rows nest deeper than 64 levels is not read; the other dir is.
    func testADirWithRowsNestedTooDeepIsLeftOut() async {
        func rows(_ name: String, _ levels: Int) -> Data {
            let n = levels - 2   // the array and the row
            return Data(#"[{"name":"\#(name)","questions":1,"meta":\#(String(repeating: "[", count: n) + String(repeating: "]", count: n))}]"#.utf8)
        }
        let r = rig()
        XCTAssertEqual(r.watch.rowsChanged([(dir: dirA, json: rows("api", 65)), (dir: dirA + "-2", json: rows("docs", 64))]), ["docs"])
        await settled(r)
    }

    /// A count that does not move reads nothing more; a count moving to the same list reads again but pushes nothing; a
    /// new list pushes questions.changed once.
    func testACountChangePushesQuestionsChangedOnce() async {
        let r = rig()
        let hub = ExtensionFeedHub(feeds: r.feeds, hop: { $0() }, pushRun: { queue, block in queue.sync(execute: block) })
        let id = ext, h = holder()
        hub.setHolderLookup { $0 == id ? h : nil }
        r.store.setListener { [weak hub] s in hub?.questionsDidChange(s) }
        let sink = Sink()
        let conn = hub.register(record: ext, sink: sink)
        _ = hub.subscribe(Request(id: "s", op: .subscribe, args: .object(["events": .array([.string("questions.changed")])])),
                          connection: conn)
        r.watch.rowsChanged(set(r, [("api", 1)]))
        await settled(r)
        await until("one push") { sink.of(.questionsChanged).count == 1 }
        XCTAssertEqual(sink.of(.questionsChanged).last?.data["session"]?.stringValue, "api")
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 1)])), [], "the same count: no read")
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 1)
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 2)])), ["api"])
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 2)
        XCTAssertEqual(sink.of(.questionsChanged).count, 1, "the same list: no second push")
        r.reader.out = XrayAnswerTests.out(rows: [XrayAnswerTests.open])
        r.watch.rowsChanged(set(r, [("api", 1)]))
        await settled(r)
        await until("a second push") { sink.of(.questionsChanged).count == 2 }
        XCTAssertEqual(sink.of(.questionsChanged).count, 2)
    }

    /// A count first seen at 0 (or not a whole number >= 0, or no key) reads nothing; a move to 0 after a read reads
    /// again (the answered list).
    func testAZeroOrMalformedCountIsNotReadButAMoveToZeroIs() async {
        let r = rig()
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 0), ("docs", -1), ("web", "2"), ("cli", nil), ("-x", 3)])), [])
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 0)
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 1)])), ["api"])
        await settled(r)
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 0)])), ["api"], "answered: read again")
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 2)
    }

    /// A count that moves while the session's read runs starts no second read beside it; one more runs after it.
    func testACountMovingDuringAReadReadsOnceMoreAfter() async {
        let r = rig()
        r.reader.held = true
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 1)])), ["api"])
        await until("the read started") { r.reader.calls.count == 1 }
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 2)])), [], "one read at a time per session")
        XCTAssertEqual(r.watch.inFlight, ["api"])
        r.reader.open()
        await until("the second read") { r.reader.calls.count == 2 }
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 2)
    }

    /// A failed read records nothing: no questions, no route.
    func testAFailedReadRecordsNothing() async {
        let r = rig()
        r.reader.out = nil
        r.watch.rowsChanged(set(r, [("api", 1)]))
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 1)
        XCTAssertTrue(r.store.snapshot().isEmpty)
        XCTAssertFalse(r.routes.isOpen("api", "OQ-7"))
    }

    /// No connection: nothing is read and no count is taken, so the first look once reads are wanted reads it.
    func testNothingIsReadWhileReadsAreNotWanted() async {
        let r = rig(wanted: false)
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 1)])), [])
        let none = await r.watch.refresh("api")
        XCTAssertFalse(none)
        XCTAssertEqual(r.reader.calls.count, 0)
        r.wanted.on = true
        XCTAssertEqual(r.watch.rowsChanged(r.rows.byDir), ["api"])
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 1)
    }

    // MARK: lifetime and scope

    /// A session no row names any more leaves questions.list, cannot be refreshed, and is read again when it comes back.
    func testASessionThatEndedDropsOutAndIsReadAgainWhenItComesBack() async {
        let r = rig()
        r.watch.rowsChanged(set(r, [("api", 1), ("docs", nil)]))
        await settled(r)
        XCTAssertEqual(qids(r.feeds.questionsList(Request(id: "1", op: .questionsList), holder())), ["OQ-7", "OQ-1"])
        r.watch.rowsChanged(set(r, [("docs", nil)]))
        XCTAssertEqual(qids(r.feeds.questionsList(Request(id: "1", op: .questionsList), holder())), [])
        let gone = await r.watch.refresh("api")
        XCTAssertFalse(gone)
        XCTAssertEqual(r.reader.calls.count, 1)
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", 1)])), ["api"], "back with the same count: read again")
        await settled(r)
        XCTAssertEqual(r.reader.calls.count, 2)
    }

    /// The watch's questions follow feed.questions' scope as X-ray's did: an out-of-scope session is hidden and refused.
    func testScopeStillHidesAnOutOfScopeSessionsQuestions() async {
        let r = rig()
        r.rows.byDir = [(dir: dirA, json: dir([("api", 1)], group: "work")), (dir: "/Users/example/.dch-b", json: dir([("api-qa", 1)], group: "qa"))]
        XCTAssertEqual(r.watch.rowsChanged(r.rows.byDir), ["api", "api-qa"])
        await settled(r)
        XCTAssertEqual(r.reader.calls.first(where: { $0.name == "api-qa" })?.dir, "/Users/example/.dch-b")
        XCTAssertTrue(r.grants.setScope(holder(), .feedQuestions, .groups(["qa"])))
        let list = r.feeds.questionsList(Request(id: "1", op: .questionsList), holder())
        XCTAssertEqual(Set(sessions(list)), ["api-qa"])
        let one = r.feeds.questionsList(Request(id: "1", op: .questionsList, args: .object(["session": .string("api")])), holder())
        guard case .failure(let e) = one else { return XCTFail("served out of scope") }
        XCTAssertEqual(e.code, .outOfScope)
        XCTAssertTrue(r.feeds.questionsChanged("api", holder()) == nil)
    }

    // MARK: questions.answer's isOpen

    /// The live sinks' isOpen asks the same store: a question the watch read is Open with no further read; a qid not
    /// Open there gets one read of the live session first.
    func testAQuestionTheWatchReadIsOpenForAnAnswer() async {
        let r = rig()
        let routes = r.routes, watch = r.watch
        var sinks = LiveExtensionActionSinks(feeds: r.feeds)
        sinks.openIn = { s, q in await MainActor.run { routes.isOpen(s, q) } }
        sinks.refresh = { await watch.refresh($0) }
        r.watch.rowsChanged(set(r, [("api", 1)]))
        await settled(r)
        let open = await sinks.isOpen(session: "api", qid: "OQ-7")
        XCTAssertTrue(open)
        XCTAssertEqual(r.reader.calls.count, 1, "Open on record: no read")
        let answered = await sinks.isOpen(session: "api", qid: "OQ-1")
        XCTAssertFalse(answered)
        XCTAssertEqual(r.reader.calls.count, 2, "not Open on record: one read first")
    }

    /// A live session whose dch sends no count (or whose count never moved) is read when an answer names it; a session
    /// no row names is not read and is not Open.
    func testAnAnswerReadsALiveSessionWithNoReadYet() async {
        let r = rig()
        let routes = r.routes, watch = r.watch
        var sinks = LiveExtensionActionSinks(feeds: r.feeds)
        sinks.openIn = { s, q in await MainActor.run { routes.isOpen(s, q) } }
        sinks.refresh = { await watch.refresh($0) }
        XCTAssertEqual(r.watch.rowsChanged(set(r, [("api", nil)])), [])
        let open = await sinks.isOpen(session: "api", qid: "OQ-7")
        XCTAssertTrue(open)
        XCTAssertEqual(r.reader.calls.count, 1)
        let gone = await sinks.isOpen(session: "old", qid: "OQ-7")
        XCTAssertFalse(gone)
        XCTAssertEqual(r.reader.calls.count, 1, "no row names it: no read")
    }

    // MARK: the hub and the rows

    /// The hub says whether a connection is registered, and runs the first-connection listener once per first one.
    func testTheFirstConnectionListenerRunsOnlyForAFirstConnection() {
        let r = rig()
        let hub = ExtensionFeedHub(feeds: r.feeds, hop: { $0() })
        let flag = Flag(true)
        hub.setFirstConnectionListener { flag.hit() }
        XCTAssertFalse(hub.hasConnections)
        let a = hub.register(record: ext, sink: Sink())
        let b = hub.register(record: ext, sink: Sink())
        XCTAssertTrue(hub.hasConnections)
        XCTAssertEqual(flag.hits, 1)
        hub.unregister(a)
        hub.unregister(b)
        XCTAssertFalse(hub.hasConnections)
        _ = hub.register(record: ext, sink: Sink())
        XCTAssertEqual(flag.hits, 2)
    }

    /// Each kept dir's array with its dir, sorted by dir.
    func testIslandRowsSnapshotByDirKeepsEachDir() {
        let rows = ExtensionFeedIslandRows()
        rows.prune(keeping: ["/Users/example/.dch-b", dirA])
        rows.record(dir([("api-qa", 1)]), dir: "/Users/example/.dch-b")
        rows.record(dir([("api", 1)]), dir: dirA)
        XCTAssertEqual(rows.snapshotByDir().map { $0.dir }, [dirA, "/Users/example/.dch-b"])
        XCTAssertEqual(rows.snapshotByDir().first?.json, dir([("api", 1)]))
    }

    // MARK: the live read and record

    /// The live read is X-ray's own `--questions` read, behind X-ray's Questions gate; a failed run reads as nil.
    func testTheLiveReadIsXraysQuestionsReadBehindItsGate() async {
        let (savedRun, savedTab) = (XrayPanels.run, XrayPanels.questionsTab)
        XrayPanels.probed = DchCommand.Binary(path: "/fake/dch", version: XrayPanelModel.answerDch)
        defer { XrayPanels.run = savedRun; XrayPanels.questionsTab = savedTab; XrayPanels.probed = nil }
        let rec = XrayAnswerTests.Recorder((0, Data()))
        XrayPanels.run = rec.run
        XrayPanels.questionsTab = { false }
        let t = XrayTarget(name: "api", dir: dirA)
        let off = await ExtensionQuestionsWatch.liveRead(t)
        XCTAssertTrue(off == nil)
        XCTAssertEqual(rec.calls.count, 0, "the Questions gate is off: nothing runs")
        XrayPanels.questionsTab = { true }
        let q = await ExtensionQuestionsWatch.liveRead(t)
        XCTAssertEqual(rec.calls.last?.args, ["--xray", "api", "--questions", "--json"])
        XCTAssertEqual(q?.tasks.map(\.id), ["OQ-7", "OQ-1"])
        XrayPanels.run = { _, _, _ in (1, Data()) }
        let failed = await ExtensionQuestionsWatch.liveRead(t)
        XCTAssertTrue(failed == nil)
    }

    /// The live record fills the stores X-ray's panel fills; a later X-ray panel read of the same session wins.
    func testTheXrayPanelReadStillFillsTheStoreAndALaterOneWins() async {
        let name = "api-2669-xray"
        let t = XrayTarget(name: name, dir: dirA)
        // QA q1720 r2: the shared stores keep no open question of this row's session afterwards
        addTeardownBlock {
            await ExtensionQuestionsWatch.liveRecord(t, XrayTasks.parse(XrayAnswerTests.out(rows: [])))
        }
        await ExtensionQuestionsWatch.liveRecord(t, XrayTasks.parse(XrayAnswerTests.out()))
        XCTAssertEqual(ExtensionFeedXrayQuestions.shared.snapshot()[name]?.map(\.qid), ["OQ-7", "OQ-1"])
        XCTAssertTrue(XrayAnswerRoutes.shared.isOpen(name, "OQ-7"))
        let p = XrayPanelModel(target: t, tab: .questions)
        p.takeQuestions((0, XrayAnswerTests.out(rows: [XrayAnswerTests.answered])))
        XCTAssertEqual(ExtensionFeedXrayQuestions.shared.snapshot()[name]?.map(\.qid), ["OQ-1"])
        XCTAssertFalse(XrayAnswerRoutes.shared.isOpen(name, "OQ-7"))
    }
}
