import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2519: the X-ray reader path's perf ops, so a perf tick names where a slow first open goes: "xray.reader.start" (a
/// reader's spawn to its first line), "xray.ask.<kind>" (a first fill's ask, its write to its end line; the follow's
/// start to its first state), "xray.decode.<kind>" (our parse of a first fill's answer) and "xray.hold" (#2184: a whole
/// answer held under "Updating…" for the follow's block). None is floored or capped; a repeat poll writes none.
/// Fakes only: the reader children of XrayLocalReaderTests / XrayRequestsTests, the poll runner of XrayPollTests, the
/// follow seam, an injected clock, a perf store in tempDir. No dch, no process, no window shown.
@MainActor
final class XrayReaderPerfTests: XCTestCase {
    typealias L = XrayLocalReaderTests
    typealias R = XrayRequestsTests
    typealias T = XrayFollowTasksTests
    typealias Poll = XrayPollTests
    static let base = XrayChaptersTests.base

    /// A child whose stdout ends at once: a reader that printed nothing (exited, or its dial was ended).
    final class Silent: XrayRequestChild, @unchecked Sendable {
        func write(_ line: Data) {}
        func nextLine() async -> Data? { nil }
        func closeInput() {}
        func terminate() {}
    }

    /// Each read the panel made: its flag (the one after the session) and whether it ran as a first fill.
    final class Flags: @unchecked Sendable {
        private let lock = NSLock()
        private var _seen: [(flag: String, first: Bool)] = []
        var seen: [(flag: String, first: Bool)] { lock.withLock { _seen } }
        func wrap(_ run: @escaping XrayPanels.Run) -> XrayPanels.Run {
            { [self] path, args, env in
                let first = XrayPanels.firstFill.get()
                lock.withLock { _seen.append((args.dropFirst(2).first ?? "", first)) }
                return await run(path, args, env)
            }
        }
    }

    private var probed: DchCommand.Binary?
    override func setUp() {
        probed = XrayPanels.probed
        XrayPanels.probed = DchCommand.Binary(path: L.path, version: [1, 277, 0])
    }
    override func tearDown() { XrayPanels.probed = probed }

    /// The perf sink on a store in tempDir for the body (floor 0: a floored op would pass its floor, so only the hourly
    /// cap could drop a line); this entry's op lines it got, in the order written, with their ms.
    func withSink(_ body: () async throws -> Void) async rethrows -> [(op: String, ms: Double)] {
        let store = PerfStore(dir: tempDir())
        let (was, floor) = (PerfRecorder.sink, PerfRecorder.floorForTests)
        PerfRecorder.sink = store
        PerfRecorder.floorForTests = 0
        defer {   // #2677: flushed on every exit, after the restore, so the batch timer never writes after teardown
            (PerfRecorder.sink, PerfRecorder.floorForTests) = (was, floor)
            store.flush()
        }
        try await body()
        return Self.ops(store)
    }

    static func ops(_ store: PerfStore) -> [(op: String, ms: Double)] {
        store.flush()
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: store.dir.path)) ?? []).filter { $0.hasSuffix(".jsonl") }.sorted()
        return files.flatMap { f -> [(op: String, ms: Double)] in
            let text = (try? String(contentsOf: store.dir.appending(path: f), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").compactMap { line in
                let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                guard o?["type"] as? String == "op", let n = o?["op"] as? String, let ms = o?["ms"] as? Double,
                      ["xray.reader.", "xray.ask.", "xray.decode.", "xray.hold"].contains(where: { n.hasPrefix($0) }) else { return nil }
                return (n, ms)
            }
        }
    }

    /// `body` as a first fill (what the open and a waiting tab's first read bind).
    func first<V>(_ body: () async -> V) async -> V { await XrayPanels.firstFill.withValue(true) { await body() } }

    /// The names: none floored (a first fill's line is never dropped by the floor or the hourly cap), every one passes the
    /// report's op-name check.
    func testOpNamesAreUnflooredAndReportable() {
        let flags = ["--json", "--tasks", "--memory", "--questions", "--schedules", "--ref", "--search", "--since", "--chapter",
                     "--prompts", "--refs", "--clear", "--follow", nil]
        XCTAssertEqual(flags.map { "\(XrayRequests.askOp($0))" },
                       ["xray.ask.chapters", "xray.ask.tasks", "xray.ask.memory", "xray.ask.questions", "xray.ask.schedules",
                        "xray.ask.ref", "xray.ask.search", "xray.ask.since", "xray.ask.chapter", "xray.ask.prompts",
                        "xray.ask.refs", "xray.ask.clear", "xray.ask.other", "xray.ask.other"])
        let kinds: [XrayParsed.Kind] = [.tasks, .memory, .questions, .chapters, .refs, .schedules]
        XCTAssertEqual(kinds.map { "\(XrayPanelModel.decodeOp($0))" },
                       ["xray.decode.tasks", "xray.decode.memory", "xray.decode.questions", "xray.decode.chapters",
                        "xray.decode.refs", "xray.decode.schedules"])
        let all = flags.map { "\(XrayRequests.askOp($0))" } + kinds.map { "\(XrayPanelModel.decodeOp($0))" }
            + ["xray.reader.start", "xray.ask.follow", "xray.hold"]
        XCTAssertEqual(PerfRecorder.flooredOps.filter { $0.hasPrefix("xray.") }, [], "no X-ray op is floored")
        XCTAssertTrue(all.allSatisfy(PerfDiagnostics.isOpName), "\(all.filter { !PerfDiagnostics.isOpName($0) })")
    }

    /// A local reader's first ask: "xray.reader.start" (the dial's ready line), then "xray.ask.tasks" (the write to its
    /// end line); a second first-fill ask on the same reader adds only its ask. Red with either op dropped (XrayRequests.swift
    /// open / route), or with the ask's kind taken from the session (argv[0]) instead of its flag.
    func testLocalReaderRecordsStartThenEachAskInOrder() async {
        let ops = await withSink {
            let spawns = L.Spawns { L.LocalChild(reply: L.echo) }, r = XrayRequests()
            r.spawn = spawns.spawn
            let run = r.run(for: L.local, cold: R.Cold().run)
            let a = await first { await run(L.path, ["--xray", "api", "--tasks", "--json"], [:]) }
            let b = await first { await run(L.path, ["--xray", "api", "--questions", "--json"], [:]) }
            XCTAssertEqual(a.status, 0, "control: answered by the reader")
            XCTAssertEqual(b.status, 0)
            XCTAssertEqual(spawns.calls.count, 1, "control: one dial")
        }
        XCTAssertEqual(ops.map { $0.op }, ["xray.reader.start", "xray.ask.tasks", "xray.ask.questions"])
    }

    /// A remote line: "xray.reader.start" at its ready line, then one "xray.ask.<kind>" per first-fill request at its end
    /// line. Red with either op dropped (XrayRequestLine dial / answer), or the kind read past the flag.
    func testRemoteLineRecordsStartThenEachRequestInOrder() async {
        let ops = await withSink {
            let spawns = R.Spawns { R.Child(reply: R.echo) }, r = XrayRequests()
            r.spawn = spawns.spawn
            let run = r.run(for: R.remote, cold: R.Cold().run)
            let a = await first { await run(R.path, ["--xray", "box:api", "--json"], [:]) }
            let b = await first { await run(R.path, ["--xray", "box:api", "--chapter", "c7", "--json"], [:]) }
            XCTAssertEqual(a.status, 0, "control: answered on the line")
            XCTAssertEqual(b.status, 0)
        }
        XCTAssertEqual(ops.map { $0.op }, ["xray.reader.start", "xray.ask.chapters", "xray.ask.chapter"])
    }

    /// An ask that serves no first fill (a repeat poll, a person's search or ref: XrayPanels.firstFill unbound) writes no
    /// "xray.ask.<kind>", local or remote, though the reader answered it; the dial still writes its start. Red with the
    /// flag ignored in either reader (every ask timed).
    func testAnAskThatIsNoFirstFillWritesNoAskLine() async {
        let ops = await withSink {
            let ls = L.Spawns { L.LocalChild(reply: L.echo) }, rs = R.Spawns { R.Child(reply: R.echo) }
            let r = XrayRequests()
            r.spawn = { path, args, env in args.contains("box:api") ? rs.spawn(path, args, env) : ls.spawn(path, args, env) }
            let local = r.run(for: L.local, cold: R.Cold().run), remote = r.run(for: R.remote, cold: R.Cold().run)
            let a = await local(L.path, ["--xray", "api", "--tasks", "--json"], [:])
            let b = await remote(R.path, ["--xray", "box:api", "--json"], [:])
            XCTAssertEqual(a.status, 0, "control: answered by the local reader")
            XCTAssertEqual(b.status, 0, "control: answered on the remote line")
            XCTAssertEqual(ls.calls.count + rs.calls.count, 2, "control: both dialled")
        }
        XCTAssertEqual(ops.map { $0.op }, ["xray.reader.start", "xray.reader.start"])
    }

    /// A reader that printed nothing (stdout ended before a first line): no "xray.reader.start", and its ask (run cold)
    /// no "xray.ask.*". Red with the start op written whatever the first line (`if first != nil` gone), local or remote.
    func testAReaderWithNoFirstLineRecordsNoStart() async {
        let ops = await withSink {
            for (target, args) in [(L.local, ["--xray", "api", "--tasks", "--json"]), (R.remote, ["--xray", "box:api", "--json"])] {
                let r = XrayRequests(), cold = R.Cold()
                r.spawn = { _, _, _ in Silent() }
                let run = r.run(for: target, cold: cold.run)
                _ = await first { await run(L.path, args, [:]) }
                XCTAssertEqual(cold.calls, [args], "control: run cold")
            }
        }
        XCTAssertEqual(ops.map { $0.op }, [])
    }

    /// Each kind's first-fill decode (the off-main parse of an answer) writes its own op, in the order run; a parse that
    /// serves no first fill writes none. Red with the decode op dropped, or the flag ignored (XrayPanelModel.parsed).
    func testEachFirstFillDecodeRecordsItsKindAndNoOtherDecodeDoes() async {
        let kinds: [XrayParsed.Kind] = [.questions, .tasks, .memory, .chapters, .refs, .schedules]
        let ops = await withSink {
            for k in kinds { _ = await XrayPanelModel.parsed(k, (0, Data("{}\n".utf8))) }   // polls: none
            for k in kinds { _ = await first { await XrayPanelModel.parsed(k, (0, Data("{}\n".utf8))) } }
        }
        XCTAssertEqual(ops.map { $0.op }, ["xray.decode.questions", "xray.decode.tasks", "xray.decode.memory", "xray.decode.chapters",
                                       "xray.decode.refs", "xray.decode.schedules"])
    }

    /// The review's two rows in one panel on a local reader (fake child): the hour's floored cap is used up for each of
    /// the open's op names first, yet the open's first-fill ask and decode of Tasks and Memory each write their line
    /// (unfloored, uncapped); the 5 s Tasks poll after it (Tasks ready: a repeat poll) asks the reader again and writes
    /// no "xray.ask.tasks" and no "xray.decode.tasks". Red with the asks floored (the cap drops the open's lines), with
    /// the poll treated as a first fill (firstFill's guard, or either reader's flag ignored), or the open not bound.
    func testTheOpenWritesItsAskPastAFullCapAndARepeatPollWritesNone() async {
        let names = ["xray.ask.tasks", "xray.ask.memory", "xray.decode.tasks", "xray.decode.memory"]
        let fill = PerfRecorder.flooredOpsPerHour + 1
        let tasks = String(decoding: XrayPanelTasksTests.tasksOut, as: UTF8.self).split(separator: "\n").map(String.init)
        let spawns = L.Spawns {
            L.LocalChild { n, argv in L.answer(n, argv.contains("--tasks") ? tasks : XrayPanelTasksTests.memory) }
        }
        let panels = XrayPanels()
        panels.requests.spawn = spawns.spawn
        panels.requests.shimmed = { false }
        defer { panels.requests.windowClosed() }
        let clock = Poll.Clock(), p = Poll().panel(clock)
        p.panels = panels
        p.above = { true }; p.below = { nil }
        let ops = await withSink {
            // the hour's cap used up for each name (a floored name would write no more lines this hour)
            let now = Date().timeIntervalSince1970
            for n in names { for i in 0..<fill { PerfRecorder.recordOp(n, ns: 3_000_000, now: now + Double(i) / 1000) } }
            await Poll().open(p, Poll.PollRun())
            XCTAssertTrue(p.ready(.tasks), "control: the open filled Tasks")
            await Poll().tick(p, clock, at: 5)
            let asked = spawns.children.flatMap { $0.writes }.filter { ($0["argv"] as? [String])?.contains("--tasks") == true }
            XCTAssertEqual(asked.count, 2, "control: the open's ask and the poll's, both through the reader")
            XCTAssertEqual(spawns.calls.count, 1, "control: one dial")
            p.stop()
        }
        for n in names {
            XCTAssertEqual(ops.filter { $0.op == n }.count, fill + 1, "\(n): the filler, then the open's one line; the poll none")
        }
        XCTAssertEqual(ops.filter { $0.op == "xray.reader.start" }.count, 1, "the one dial")
    }

    /// The first-fill seam (XrayPanelModel.firstFill) on a poll: the panel opens on Tasks and its Tasks read fails (exit 1,
    /// retried at 2, 5, 15 s, #2268). The open's reads run as first fills; the 2 s retry does not (the open already timed
    /// Tasks' fill this show); a switch to Memory reads it again, not as a first fill (Memory is ready); back on Tasks
    /// (a new show, still Reading…) the 7 s retry is its first fill, the 22 s one is not. Red with the open not marking
    /// its tabs, firstFill not marking the tab, the mark never cleared at a hide, or a ready tab's read timed.
    func testOnlyAWaitingTabsFirstReadOfAShowIsAFirstFill() async {
        let clock = Poll.Clock(), poll = Poll.PollRun(), flags = Flags(), p = Poll().panel(clock)
        p.above = { true }; p.below = { nil }   // the top tab alone is shown (not the shared bottom pane's)
        poll.tasks = (1, Data("dch: no such session\n".utf8))
        p.read(dch: "/fake/dch", run: flags.wrap(poll.run))
        await p.reading?.value
        XCTAssertTrue(p.tasks == nil && p.has(.memory) && !p.ready(.tasks), "control: Tasks Reading…, Memory rows")
        XCTAssertEqual(Set(flags.seen.map { "\($0.flag) \($0.first)" }), ["--tasks true", "--memory true"], "the open's reads")
        let opened = flags.seen.count
        await Poll().tick(p, clock, at: 2)
        p.select(.memory)
        await p.reading?.value
        p.select(.tasks)
        XCTAssertFalse(p.ready(.tasks), "control: Tasks still Reading…")
        await Poll().tick(p, clock, at: 7)
        await Poll().tick(p, clock, at: 22)
        XCTAssertEqual(flags.seen.dropFirst(opened).map { "\($0.flag) \($0.first)" },
                       ["--tasks false", "--memory false", "--tasks true", "--tasks false"])
        p.stop()
    }

    /// A fake dch by form: Tasks' rows, then `memory`, `questions` and the chapters read (`--json`) as given.
    nonisolated static func answers(memory: Poll.Answer = Poll.mem, questions: Poll.Answer = (1, Data()),
                                    json: Poll.Answer = (1, Data())) -> XrayPanels.Run {
        { _, args, _ in
            args.contains("--tasks") ? Poll.ok : args.contains("--memory") ? memory : args.contains("--questions") ? questions : json
        }
    }

    /// The other polls' wiring to the seam: each one's first read of a waiting show is a first fill, its next read in
    /// that show is not. Memory: its open answer partial (no done line: its rows cut, not ready), the switch to Memory
    /// reads it as its first fill, a second switch does not. Questions: not shown at the open, its read failed (retried
    /// at 2, then 5 s, #2210); shown, the 2 s retry is its first fill, the 7 s one is not. Refs: its tab turned on after
    /// the open (no refs read then), the switch to Refs reads them as its first fill; the answer refused (Refs ready),
    /// the next switch's read is not. Red with any of readMemory, readQuestions or readChapters not passing its flag.
    func testEachPollTimesOnlyItsTabsFirstReadOfAWaitingShow() async {
        func tail(_ f: Flags, _ from: Int) -> [String] { f.seen.dropFirst(from).map { "\($0.flag) \($0.first)" } }
        do {
            let clock = Poll.Clock(), flags = Flags(), p = Poll().panel(clock)
            p.above = { true }; p.below = { nil }
            let partial: Poll.Answer = (0, XrayPanelTasksTests.ndjson(Array(XrayPanelTasksTests.memory.dropLast())))
            p.read(dch: "/fake/dch", run: flags.wrap(Self.answers(memory: partial)))
            await p.reads()
            XCTAssertTrue(p.ready(.tasks) && !p.ready(.memory), "control: Tasks ready; Memory's partial rows are cut (not ready)")
            let opened = flags.seen.count
            p.select(.memory)
            await p.reads()
            p.select(.memory)
            await p.reads()
            XCTAssertFalse(p.ready(.memory), "control: Memory still waits for a whole list")
            XCTAssertEqual(tail(flags, opened), ["--memory true", "--memory false"], "Memory")
            p.stop()
        }
        do {
            let gate = XrayPanels.questionsTab
            defer { XrayPanels.questionsTab = gate }
            XrayPanels.questionsTab = { true }
            let clock = Poll.Clock(), flags = Flags(), p = Poll().panel(clock)
            var shown: XrayTab?
            p.above = { true }; p.below = { shown }; p.bottomFolded = { false }
            p.read(dch: "/fake/dch", run: flags.wrap(Self.answers()))
            await p.reads()
            XCTAssertEqual(flags.seen.filter { $0.flag == "--questions" }.map { $0.first }, [true], "control: the open's read")
            let opened = flags.seen.count
            shown = .questions
            for s in [2.0, 7] {
                clock.t = Poll.base + s
                p.tick()
                await p.reads()
            }
            XCTAssertFalse(p.ready(.questions), "control: Questions still Reading…")
            XCTAssertEqual(tail(flags, opened), ["--questions true", "--questions false"], "Questions")
            p.stop()
        }
        do {
            let gate = XrayPanels.refsTab
            defer { XrayPanels.refsTab = gate }
            XrayPanels.refsTab = { false }
            let clock = Poll.Clock(), flags = Flags(), p = Poll().panel(clock)
            p.above = { true }; p.below = { nil }
            p.read(dch: "/fake/dch", run: flags.wrap(Self.answers()))
            await p.reads()
            let opened = flags.seen.count
            XrayPanels.refsTab = { true }
            p.select(.refs)
            await p.reads()
            XCTAssertTrue(p.ready(.refs), "control: the refused answer made Refs ready")
            p.select(.refs)
            await p.reads()
            XCTAssertEqual(tail(flags, opened), ["--json true", "--json false"], "Refs")
            p.stop()
        }
    }

    /// #2184: the open's whole Tasks and Memory answers are held under "Updating…" while the follow carries them. Memory's
    /// fresh answer (#2391) at 0.5 s ends its hold there; Tasks' ends at the follow's block at 1.5 s; none is written
    /// before its hold ends. A fresh answer held with no hold running begins none (the next block writes nothing). The
    /// follow's start to its first state is "xray.ask.follow", once. Red with the hold written at its start (0 ms, before
    /// the block), with the hold's end gone (awaitFollow's didSet or holdEnded's record), with a fresh answer beginning a
    /// hold (`!fresh` gone), with a fresh answer not ending one, or with the follow's op dropped.
    func testHoldRecordsTheWaitUntilTheFollowsBlockOrAFreshAnswer() async {
        let t = T()
        var mid: [(op: String, ms: Double)] = []
        let ops = await withSink {
            await t.withFollow { fake, panels in
                let clock = XrayFollowTests.Clock()
                let p = t.panel(panels, clock: clock)
                await t.open(p, XrayChaptersTests.Run().run)
                XCTAssertTrue(p.has(.tasks) && p.updating(.tasks), "control: the one-shot rows wait for the follow's block")
                XCTAssertEqual(p.awaitFollow, [.tasks, .memory], "control: both held")
                clock.t = Self.base + 0.5
                p.land(.memory, ended: true, fresh: true) {}   // the local reader's fresh answer: shown at once
                clock.t = Self.base + 1
                mid = PerfRecorder.sink.map(Self.ops) ?? []
                clock.t = Self.base + 1.5
                t.send(fake, [XrayFollowTests.snapshot()] + T.blocks(tasks: ["1"], memories: ["m1"]))
                XCTAssertTrue(p.awaitFollow.isEmpty, "control: the blocks ended the holds")
                clock.t = Self.base + 2
                p.land(.tasks, ended: true, fresh: true) {}   // held, fresh, no hold running: none begins
                XCTAssertEqual(p.awaitFollow, [.tasks], "control: held again")
                clock.t = Self.base + 3
                t.send(fake, T.blocks(tasks: ["1", "2"], memories: ["m1"]))
                XCTAssertTrue(p.awaitFollow.isEmpty, "control: the block ended it")
                p.stop()
            }
        }
        XCTAssertEqual(mid.filter { $0.op == "xray.hold" }.map { $0.ms }, [500], "Memory's hold ended at its fresh answer; Tasks' still running")
        XCTAssertEqual(ops.filter { $0.op == "xray.hold" }.map { $0.ms }, [500, 1500], "Memory at its fresh answer, Tasks at the block")
        XCTAssertEqual(ops.filter { $0.op == "xray.ask.follow" }.count, 1, "the follow's first state, once")
        XCTAssertEqual(ops.filter { $0.op.hasPrefix("xray.decode.") }.map { $0.op }.sorted(), ["xray.decode.memory", "xray.decode.tasks"],
                       "the open's two reads decoded off main, as first fills")
    }
}
