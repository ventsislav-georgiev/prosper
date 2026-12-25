import Foundation
@testable import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2870: the local reader's slots and line (XrayLocalReader), the parts of a follow's first answer that are drawn at
/// once, and the ops that split an ask's time. The fake dch of XrayAskTurnTests; no dch, no process, no window.
@MainActor
final class XrayAskSlotTests: XCTestCase {
    typealias L = XrayLocalReaderTests
    typealias Turn = XrayAskTurnTests

    /// A reader whose stdout stays open after closeInput, as dch's does while its asks run (L.LocalChild ends at once).
    final class Slow: XrayRequestChild, @unchecked Sendable {
        private let lock = NSLock(), dch: Turn.Dch
        private var ready = true, ended = false, waiter: CheckedContinuation<Data?, Never>?
        init(_ dch: Turn.Dch) { self.dch = dch }
        func write(_ line: Data) {
            let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            if let n = o?["req"] as? Int, let argv = o?["argv"] as? [String] { dch.ask(n, argv) }
        }
        func nextLine() async -> Data? {
            await withCheckedContinuation { c in
                lock.withLock {
                    if ready { ready = false; c.resume(returning: Data(L.ready.utf8)) }
                    else if ended { c.resume(returning: nil) } else { waiter = c }
                }
            }
        }
        func closeInput() {}
        func terminate() {}
        func end() { lock.withLock { ended = true; waiter?.resume(returning: nil); waiter = nil } }
    }
    final class Children: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [Slow] = []
        var count: Int { lock.withLock { all.count } }
        func next(_ dch: Turn.Dch) -> Slow { let c = Slow(dch); lock.withLock { all.append(c) }; return c }
        func end() { lock.withLock { all }.forEach { $0.end() } }
    }

    /// One ask straight at the reader.
    func ask(_ r: XrayLocalReader, _ s: String, _ flag: String = "--tasks", shown: Bool = false, first: Bool = false) -> Task<Int32?, Never> {
        Task { await XrayReads.shown.withValue(shown) { await XrayPanels.firstFill.withValue(first) { await r.ask(L.path, [s, flag, "--json"], [:])?.status } } }
    }

    func reader(timeout: TimeInterval = 30) -> (Turn.Dch, XrayLocalReader, L.Spawns) {
        let dch = Turn.Dch()
        let spawns = L.Spawns {
            let c = L.LocalChild { n, argv in dch.ask(n, argv); return nil }
            dch.child = c
            return c
        }
        return (dch, XrayLocalReader(spawn: spawns.spawn, timeout: timeout), spawns)
    }

    func fill(_ dch: Turn.Dch, _ r: XrayLocalReader) async -> [Task<Int32?, Never>] {
        let all = (0..<8).map { ask(r, "run\($0)") }
        await L().until { dch.started.count == 8 }
        return all
    }

    /// Eight run and five wait, each queued before the next: a poll, another tab's first fill, a person's ref, the shown
    /// tab's, a second first fill. They start shown first, then first fills and the ref in their order, the poll last.
    func testTheShownTabGoesFirstAndAPollLast() async {
        let (dch, r, _) = reader()
        var all = await fill(dch, r)
        for (k, (s, flag, shown, first)) in [("poll", "--tasks", false, false), ("other", "--memory", false, true), ("person", "--ref", false, false),
                                             ("shown", "--tasks", true, true), ("other2", "--json", false, true)].enumerated() {
            all.append(ask(r, s, flag, shown: shown, first: first))
            await L().untilAsync { await r.waitingCount == k + 1 }
        }
        XCTAssertEqual(dch.unread, 0, "none waits in dch's stdin")
        for k in 0..<5 {
            dch.endOne()
            await L().until { dch.started.count == 9 + k }
        }
        XCTAssertEqual(dch.started.dropFirst(8).compactMap(\.first), ["shown", "other", "person", "other2", "poll"])
        for _ in 0..<8 { dch.endOne() }
        for t in all { let s = await t.value; XCTAssertEqual(s, 0) }
    }

    /// Asks given up keep dch's places only as long as they can: the reader's hide frees them for the next reader, and
    /// `timeout` frees them when dch never ends them.
    func testGivenUpSlotsComeBackAtACloseAndAtTheTimeout() async {
        for closedFirst in [false, true] {   // the hide's close comes before or after the panel's cancel
            let dch = Turn.Dch(), children = Children()
            let r = XrayLocalReader(spawn: { _, _, _ in children.next(dch) })
            let gone = await fill(dch, r)
            if closedFirst { await r.close() }
            gone.forEach { $0.cancel() }
            for t in gone { let s = await t.value; XCTAssertEqual(s, -1) }
            if !closedFirst { await r.close() }
            let next = ask(r, "next")
            await L().until { children.count == 2 }
            XCTAssertEqual(children.count, 2, "a close: the next ask dials at once (closed first: \(closedFirst))")
            next.cancel()
            _ = await next.value
            children.end()
        }
        let (dch, r, _) = reader(timeout: 1)
        let gone = await fill(dch, r)
        gone.forEach { $0.cancel() }
        for t in gone { _ = await t.value }
        let next = ask(r, "next")
        await L().untilAsync { await r.waitingCount == 1 }
        await L().untilAsync { await r.waitingCount == 0 }
        let waiting = await r.waitingCount
        XCTAssertEqual(waiting, 0, "the timeout freed a slot")
        next.cancel()
        _ = await next.value
    }

    /// The reader ends (dch went away) with given-up asks out: their slots come back once each, so exactly eight run on
    /// the next reader and the ninth waits. An answer that comes for a given-up ask changes nothing.
    func testALostReaderGivesEachSlotBackOnce() async {
        let (dch, r, spawns) = reader()
        let gone = await fill(dch, r)
        gone.prefix(4).forEach { $0.cancel() }
        for t in gone.prefix(4) { let s = await t.value; XCTAssertEqual(s, -1) }
        if let c = spawns.children.first, let n = c.req(["run0", "--tasks", "--json"]) { L.answer(n, []).forEach(c.push) }   // a given-up one's answer, late
        spawns.children.first?.end()
        for t in gone.dropFirst(4) { let s = await t.value; XCTAssertTrue(s == nil, "lost: run cold") }
        let next = (0..<9).map { ask(r, "next\($0)") }
        await L().untilAsync { await r.waitingCount == 1 }
        let waiting = await r.waitingCount
        XCTAssertEqual(waiting, 1)
        await L().until { spawns.children.last?.writes.count == 8 }
        XCTAssertEqual(spawns.children.last?.writes.count, 8)
        next.forEach { $0.cancel() }
        for t in next { _ = await t.value }
    }

    /// An ask cancelled while the reader still starts is never sent.
    func testAnAskGivenUpDuringTheDialIsNotSent() async {
        let spawns = L.Spawns { L.LocalChild(start: nil, reply: L.echo) }
        let r = XrayLocalReader(spawn: spawns.spawn)
        let a = ask(r, "gone")
        await L().until { spawns.children.last?.nextLines == 1 }
        let b = ask(r, "api")
        await L().untilAsync { await r.joined == 1 }
        a.cancel()
        spawns.children.last?.push(L.ready)
        let (sa, sb) = (await a.value, await b.value)
        XCTAssertEqual(sa, -1)
        XCTAssertEqual(sb, 0)
        XCTAssertEqual(spawns.children.last?.writes.compactMap { ($0["argv"] as? [String])?.first }, ["api"])
    }

    /// The open's asks carry the tab on screen: Memory on top and Schedules below are the shown ones.
    func testTheOpenMarksTheShownTabsAsks() async {
        final class Seen: @unchecked Sendable {
            let lock = NSLock()
            var flags: Set<String> = []
        }
        let seen = Seen(), p = XrayPollTests().panel(XrayPollTests.Clock())
        p.above = { true }; p.below = { .questions }
        let gate = XrayPanels.questionsTab
        defer { XrayPanels.questionsTab = gate }
        XrayPanels.questionsTab = { true }
        p.tab = .memory
        p.read(dch: "/fake/dch") { _, args, _ in
            if XrayReads.shown.get() { seen.lock.withLock { _ = seen.flags.insert(args.dropFirst(2).first ?? "") } }
            return (1, Data())
        }
        await p.reading?.value
        XCTAssertEqual(seen.flags, ["--memory", "--questions"])
        p.stop()
    }

    /// A block's first answer lands though a newer take began, as the snapshot's does; one the screen has does not.
    func testABlocksFirstAnswerDoesNotWaitEither() async {
        let offMain = XrayFollow.buildOffMain
        defer { XrayFollow.buildOffMain = offMain }
        XrayFollow.buildOffMain = { true }
        let f = XrayFollow(target: XrayFollowTests.target("api"))
        var tasks: [Int?] = []
        let sink = f.$state.dropFirst().sink { tasks.append($0?.tasks?.tasks.count) }
        defer { sink.cancel() }
        // Tasks alone: a memory in the same take is a first answer too and would hide a missing look at the tasks.
        func blocks(_ ids: [String]) -> [Data] {
            ([XrayFollowTasksTests.tasksHeader] + ids.map { XrayFollowTasksTests.task($0) } + [XrayFollowTasksTests.done]).map { Data($0.utf8) }
        }
        f.take([Data(XrayFollowTests.snapshot().utf8)])
        f.take(blocks(["1"]))
        f.take(blocks(["1", "2"]))
        f.take(blocks(["1", "2", "3"]))
        await f.settled()
        XCTAssertEqual(tasks, [nil, 1, 3], "the snapshot, the first block, then only the newest")
    }

    /// #2869 r1: after a reset (chapters and refs empty, not nil) its snapshot's rows land though a newer take began, as a
    /// first answer; the state after it waits for the newest.
    func testAResetsSnapshotDoesNotWaitEither() async {
        let offMain = XrayFollow.buildOffMain
        defer { XrayFollow.buildOffMain = offMain }
        XrayFollow.buildOffMain = { true }
        func chapter(_ n: Int) -> [Data] {
            [Data(#"{"schema":1,"chapter":{"anchor":"f3a41c:\#(n)00","offset":\#(n)00,"i":\#(n),"title":"Prompt \#(n)","kind":"prompt"}}"#.utf8)]
        }
        let f = XrayFollow(target: XrayFollowTests.target("api"))
        f.take([Data(XrayFollowTests.snapshot().utf8)])
        await f.settled()
        f.take([Data(XrayFollowTests.reset.utf8)])
        await f.settled()
        XCTAssertTrue(f.state?.chapters?.isEmpty == true, "control: the reset's empty state is on screen")
        var counts: [Int?] = []
        let sink = f.$state.dropFirst().sink { counts.append($0?.chapters?.count) }
        defer { sink.cancel() }
        f.take([Data(XrayFollowTests.snapshot().utf8)])
        for n in 7...9 { f.take(chapter(n)) }
        await f.settled()
        XCTAssertEqual(counts, [6, 9], "the snapshot's six at once, then only the newest")
    }

    /// #2869 r1: refs alone (no chapter yet) are a first answer after a reset too.
    func testAResetsRefsDoNotWaitEither() async {
        let offMain = XrayFollow.buildOffMain
        defer { XrayFollow.buildOffMain = offMain }
        XrayFollow.buildOffMain = { true }
        func ref(_ n: Int) -> String { ##"{"schema":1,"ref":{"key":"#\##(n)","shape":"issue","text":"#\##(n)","count":1}}"## }
        let f = XrayFollow(target: XrayFollowTests.target("api"))
        f.take([Data(XrayFollowTests.reset.utf8)])
        await f.settled()
        var counts: [Int?] = []
        let sink = f.$state.dropFirst().sink { counts.append($0?.refs?.entries.count) }
        defer { sink.cancel() }
        for n in 1...3 { f.take([Data(ref(n).utf8)]) }
        await f.settled()
        XCTAssertEqual(counts, [1, 3])
    }

    /// #2869 r2: a poll's read of a tab on screen that still waits goes first, as the open's; a ready tab's repeat poll does
    /// not. Each poll: Tasks and Memory above, Questions below, Refs through the chapters read.
    func testAPollMarksAWaitingShownTabsAsk() async {
        typealias Poll = XrayPollTests
        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var all: [String] = []
            func add(_ s: String) { lock.withLock { all.append(s) } }
            func take() -> [String] { lock.withLock { defer { all = [] }; return all } }
        }
        let gates = (XrayPanels.questionsTab, XrayPanels.refsTab), seen = Seen(), clock = Poll.Clock(), dch = Poll.PollRun(), p = Poll().panel(clock)
        defer { (XrayPanels.questionsTab, XrayPanels.refsTab) = gates }
        (XrayPanels.questionsTab, XrayPanels.refsTab) = ({ true }, { false })
        var below: XrayTab?
        p.above = { true }; p.below = { below }; p.bottomFolded = { false }
        dch.tasks = (1, Data())
        dch.memory = (0, XrayPanelTasksTests.ndjson(Array(XrayPanelTasksTests.memory.dropLast())))   // no done line: partial
        let run = dch.run
        p.read(dch: "/fake/dch") { path, args, env in
            let flag = args.dropFirst(2).first ?? ""
            seen.add("\(flag) \(XrayReads.shown.get())")
            return flag == "--questions" || flag == "--json" ? (1, Data()) : await run(path, args, env)
        }
        await p.reads()
        XCTAssertEqual(Set(seen.take()), ["--tasks true", "--memory false", "--questions false"], "control: the open's")
        clock.t = Poll.base + 2
        p.tick()
        await p.reads()
        XCTAssertEqual(seen.take(), ["--tasks true"], "Tasks' retry, still Reading…")
        p.select(.memory)
        await p.reads()
        XCTAssertEqual(seen.take(), ["--memory true"], "picked after the open, not whole yet")
        dch.memory = Poll.mem
        p.select(.memory)
        await p.reads()
        _ = seen.take()
        XCTAssertTrue(p.ready(.memory), "control: Memory whole")
        p.select(.memory)
        await p.reads()
        XCTAssertEqual(seen.take(), ["--memory false"], "a ready tab's repeat")
        XrayPanels.refsTab = { true }
        p.select(.refs)
        await p.reads()
        XCTAssertEqual(seen.take(), ["--json true"], "Refs")
        below = .questions
        clock.t = Poll.base + 4
        p.tick()
        await p.reads()
        XCTAssertEqual(seen.take().filter { $0.hasPrefix("--questions") }, ["--questions true"], "the bottom pane's tab")
        p.stop()
    }

    // MARK: the split in perf.report

    /// XrayReaderPerfTests' sink for the body, its store in this row's own tempDir (removed at its teardown).
    func withSink(_ body: () async -> Void) async -> [(op: String, ms: Double)] {
        let store = PerfStore(dir: tempDir())
        let was = PerfRecorder.sink
        PerfRecorder.sink = store
        await body()
        PerfRecorder.sink = was
        return XrayReaderPerfTests.ops(store)
    }

    /// An ask that waited for a slot writes "xray.ask.turn" (its wait), one that did not writes none, nor does one given
    /// up while it waited, nor a poll; "xray.ask.<kind>" still begins at the write.
    func testTheWaitForATurnIsWrittenApartFromTheAsk() async {
        let ops = await withSink {
            let (dch, r, _) = reader()
            var all = await fill(dch, r)
            let poll = ask(r, "poll")
            await L().untilAsync { await r.waitingCount == 1 }
            let gone = ask(r, "gone", first: true)
            await L().untilAsync { await r.waitingCount == 2 }
            gone.cancel()
            await L().untilAsync { await r.waitingCount == 1 }
            let left = await r.waitingCount
            XCTAssertEqual(left, 1, "given up: out of the line at once")
            let shown = ask(r, "shown", "--memory", shown: true, first: true)
            await L().untilAsync { await r.waitingCount == 2 }
            try? await Task.sleep(nanoseconds: 300_000_000)
            all += [poll, gone, shown]
            for _ in 0..<10 { dch.endOne(); await Turn().settle() }
            for t in all { _ = await t.value }
        }
        XCTAssertEqual(ops.map(\.op).filter { $0 != "xray.reader.start" }, ["xray.ask.turn", "xray.ask.memory"])
        XCTAssertGreaterThanOrEqual(ops.first { $0.op == "xray.ask.turn" }?.ms ?? 0, 290)
    }

    /// The remote line's asks go one at a time: the second one's wait is its turn.
    func testARemoteLinesSecondAskWritesItsTurn() async {
        let ops = await withSink {
            let c = XrayRequestsTests.Child { _, _ in [] }
            let line = XrayRequestLine(name: "box:api", spawn: { _, _, _ in c })
            func send() -> Task<Int32?, Never> {
                Task { await XrayPanels.firstFill.withValue(true) { await line.request(L.path, ["--json"], [:])?.status } }
            }
            let a = send()
            await L().until { c.writes.count == 1 }
            let b = send()
            await Turn().settle()
            c.push(#"{"req":1,"exit":0,"why":null}"#)
            await L().until { c.writes.count == 2 }
            c.push(#"{"req":2,"exit":0,"why":null}"#)
            _ = (await a.value, await b.value)
        }
        XCTAssertEqual(ops.map(\.op), ["xray.reader.start", "xray.ask.chapters", "xray.ask.turn", "xray.ask.chapters"])
    }

    /// A follow's first state writes its whole time (as before) and its two parts: to dch's first line (a remote host's
    /// on its own name) and from there to the state; nothing more for later states. The spawn's wait for its thread is
    /// "xray.ask.follow.turn".
    func testAFollowsTimeIsSplitAtDchsFirstLine() async {
        let ops = await withSink {
            for name in ["api", "box:api"] {
                await XrayFollowTests().withFollow { fake, _ in
                    let f = XrayFollow(target: XrayFollowTests.target(name))
                    f.start("/fake/dch")
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    fake.send(1, XrayFollowTests.chapter7)   // before any snapshot: a line, no state
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    fake.send(1, XrayFollowTests.snapshot())
                    fake.send(1, XrayFollowTests.chapter7)
                    f.stop()
                }
            }
        }
        XCTAssertEqual(ops.map(\.op), ["xray.ask.follow", "xray.ask.follow.dch", "xray.ask.follow.land",
                                       "xray.ask.follow", "xray.ask.follow.host", "xray.ask.follow.land"])
        guard ops.count == 6 else { return }
        for k in [0, 3] {
            XCTAssertGreaterThanOrEqual(ops[k + 1].ms, 95)
            XCTAssertGreaterThanOrEqual(ops[k + 2].ms, 195, "from the first line, not the last")
            XCTAssertEqual(ops[k].ms, ops[k + 1].ms + ops[k + 2].ms, accuracy: 1)
        }
        let turn = await withSink {
            let q = DispatchQueue(label: "2870-turn"), ran = expectation(description: "ran")
            q.suspend()
            XrayPanels.inTurn(q) { ran.fulfill() }
            try? await Task.sleep(nanoseconds: 100_000_000)
            q.resume()
            await fulfillment(of: [ran], timeout: 10)
        }
        XCTAssertEqual(turn.map(\.op), ["xray.ask.follow.turn"])
        XCTAssertGreaterThanOrEqual(turn.first?.ms ?? 0, 95)
    }
}
