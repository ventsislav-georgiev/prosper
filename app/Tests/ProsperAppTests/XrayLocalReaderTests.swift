import AppKit
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2388 (dch #847, 1.274.0): a local target's reads through the window's one resident `dch --xray --requests --json`
/// reader (XrayLocalReader, XrayRequests.swift), through a fake child with scripted NDJSON, a recorder cold run and the
/// fake follow seam. No dch, no process, no window shown.
@MainActor
final class XrayLocalReaderTests: XCTestCase {
    static let local = XrayTarget(name: "api", dir: "/tmp/dch-test")
    static let path = "/fake/dch"
    nonisolated static let ready = #"{"schema":1,"ready":{"local":true}}"#

    /// The fake reader: `start` is its first line; each ask gets `reply`'s lines at once, or nothing (nil: held, the row
    /// answers it by hand with `push`). Stdin EOF ends its stdout, as dch exits once the asks running answered.
    final class LocalChild: XrayRequestChild, @unchecked Sendable {
        private let lock = NSLock()
        private var queued: [Data] = []
        private var waiter: CheckedContinuation<Data?, Never>?
        private var ended = false
        private var _writes: [[String: Any]] = []
        private var _inputClosed = false, _terminated = false, _nextLines = 0
        let reply: @Sendable (_ n: Int, _ argv: [String]) -> [String]?

        /// `start` nil: the ready line is held; the row pushes it by hand.
        init(start: String? = XrayLocalReaderTests.ready, reply: @escaping @Sendable (_ n: Int, _ argv: [String]) -> [String]?) {
            self.reply = reply
            if let start { push(start) }
        }

        var writes: [[String: Any]] { lock.withLock { _writes } }
        var inputClosed: Bool { lock.withLock { _inputClosed } }
        var terminated: Bool { lock.withLock { _terminated } }
        /// The reads of its stdout so far: the dial's ready line is one, a pump's reads are the others.
        var nextLines: Int { lock.withLock { _nextLines } }
        /// The N of the last ask sent with `argv`.
        func req(_ argv: [String]) -> Int? { writes.last { ($0["argv"] as? [String]) == argv }?["req"] as? Int }

        func push(_ s: String) {
            lock.withLock {
                if let w = waiter { waiter = nil; w.resume(returning: Data(s.utf8)) } else { queued.append(Data(s.utf8)) }
            }
        }

        func end() {
            lock.withLock {
                ended = true
                if let w = waiter { waiter = nil; w.resume(returning: nil) }
            }
        }

        func write(_ line: Data) {
            guard lock.withLock({ !_inputClosed }),
                  let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
            lock.withLock { _writes.append(o) }
            guard let n = o["req"] as? Int, let argv = o["argv"] as? [String], let lines = reply(n, argv) else { return }
            lines.forEach(push)
        }

        func nextLine() async -> Data? {
            await withCheckedContinuation { c in
                lock.withLock {
                    _nextLines += 1
                    if !queued.isEmpty { c.resume(returning: queued.removeFirst()) }
                    else if ended { c.resume(returning: nil) }
                    else { waiter = c }
                }
            }
        }

        func closeInput() { lock.withLock { _inputClosed = true }; end() }
        func terminate() { lock.withLock { _terminated = true }; end() }
    }

    final class Spawns: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[String]] = [], _children: [LocalChild] = []
        let make: @Sendable () -> LocalChild
        init(_ make: @escaping @Sendable () -> LocalChild) { self.make = make }
        var calls: [[String]] { lock.withLock { _calls } }
        var children: [LocalChild] { lock.withLock { _children } }
        var spawn: XrayRequests.Spawn {
            { [self] _, args, _ in
                let c = make()
                lock.withLock { _calls.append(args); _children.append(c) }
                return c
            }
        }
    }

    /// One ask's answer as the reader writes it: each one-shot line (a JSON object) wrapped, a stderr line, the end line.
    /// #2391: `kept`: the end line's "kept_ms" (dch 1.280.0's mark of an answer from its cache).
    nonisolated static func answer(_ n: Int, _ lines: [String], exit: Int = 0, why: String? = nil, kept: Int? = nil) -> [String] {
        lines.map { #"{"req":\#(n),"line":\#($0)}"# } + [#"{"req":\#(n),"stderr":"note"}"#,
                                                        #"{"req":\#(n),"exit":\#(exit),"why":\#(why.map { "\"\($0)\"" } ?? "null")\#(kept.map { ",\"kept_ms\":\($0)" } ?? "")}"#]
    }

    /// Echo: one line naming the ask's flag, then exit 0.
    nonisolated static let echo: @Sendable (Int, [String]) -> [String]? = { n, argv in
        answer(n, [#"{"form":"\#(argv.dropFirst().first ?? "")"}"#])
    }

    private var probed: DchCommand.Binary?
    override func setUp() {
        probed = XrayPanels.probed
        XrayPanels.probed = DchCommand.Binary(path: Self.path, version: [1, 277, 0])
    }
    override func tearDown() { XrayPanels.probed = probed }

    func until(_ cond: @escaping () -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !cond(), Date() < end { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    func untilAsync(_ cond: @escaping () async -> Bool) async {
        let end = Date().addingTimeInterval(5)
        while !(await cond()), Date() < end { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    func requests(_ spawns: Spawns) -> XrayRequests {
        let r = XrayRequests()
        r.spawn = spawns.spawn
        return r
    }

    func form(_ r: (status: Int32, out: Data)) -> String? {
        ((try? JSONSerialization.jsonObject(with: r.out)) as? [String: Any])?["form"] as? String
    }

    /// Two asks at once, answered in reverse order: each answer reaches its own ask (routed by req), one dial with no
    /// session, each ask's argv the session first. Red with answers taken in ask order, or one ask at a time (the
    /// second never written before the first answered: the until below times out and memory gets tasks' line).
    func testConcurrentAsksAnsweredOutOfOrderReachTheirAsk() async {
        let spawns = Spawns { LocalChild { _, _ in nil } }, cold = XrayRequestsTests.Cold()
        let run = requests(spawns).run(for: Self.local, cold: cold.run)
        let t = Task { await run(Self.path, ["--xray", "api", "--tasks", "--json"], [:]) }
        let m = Task { await run(Self.path, ["--xray", "api", "--memory", "--json"], [:]) }
        await until { spawns.children.last?.writes.count == 2 }
        guard let c = spawns.children.last, let tn = c.req(["api", "--tasks", "--json"]), let mn = c.req(["api", "--memory", "--json"]) else {
            t.cancel(); m.cancel()
            return XCTFail("both asks written before either answered")
        }
        // the later ask answers first (whichever task asked first)
        let answers = [(tn, #"{"form":"--tasks"}"#), (mn, #"{"form":"--memory"}"#)].sorted { $0.0 > $1.0 }
        for (n, line) in answers { Self.answer(n, [line]).forEach(c.push) }
        let (tr, mr) = (await t.value, await m.value)
        XCTAssertEqual(form(tr), "--tasks")
        XCTAssertEqual(form(mr), "--memory")
        XCTAssertEqual(tr.status, 0)
        XCTAssertEqual(spawns.calls, [["--xray", "--requests", "--json"]])
        XCTAssertEqual(cold.calls, [])
    }

    /// An ask the reader refuses (exit 2, "refused") runs cold once, whole argv, and that answer is the read's; the
    /// reader stays for the next ask. Red with refused kept as exit 2 (no cold call) or retried on the reader.
    func testARefusedAskFallsBackColdOnce() async {
        let spawns = Spawns {
            LocalChild { n, argv in argv.contains("--schedules") ? XrayLocalReaderTests.answer(n, [], exit: 2, why: "refused")
                                                                  : XrayLocalReaderTests.echo(n, argv) }
        }
        let cold = XrayRequestsTests.Cold(), run = requests(spawns).run(for: Self.local, cold: cold.run)
        let r = await run(Self.path, ["--xray", "api", "--schedules", "--json"], [:])
        XCTAssertEqual(cold.calls, [["--xray", "api", "--schedules", "--json"]])
        XCTAssertEqual(r.out, Data("cold\n".utf8))
        XCTAssertEqual(spawns.children.last?.writes.count, 1, "asked once on the reader")
        let next = await run(Self.path, ["--xray", "api", "--json"], [:])
        XCTAssertEqual(form(next), "--json")
        XCTAssertEqual(cold.calls.count, 1)
        XCTAssertEqual(spawns.calls.count, 1, "the same reader")
    }

    /// Below 1.274.0 (or no probe yet) no dial: every read cold, as before. Red with the version gate gone.
    func testBelowTheGateNoDial() async {
        for v in [[1, 273, 9], nil] as [[Int]?] {
            XrayPanels.probed = v.map { DchCommand.Binary(path: Self.path, version: $0) }
            let spawns = Spawns { LocalChild(reply: XrayLocalReaderTests.echo) }, cold = XrayRequestsTests.Cold(), r = requests(spawns)
            let run = r.run(for: Self.local, cold: cold.run)
            _ = await run(Self.path, ["--xray", "api", "--tasks", "--json"], [:])
            XCTAssertEqual(spawns.calls, [], "\(String(describing: v))")
            XCTAssertEqual(cold.calls, [["--xray", "api", "--tasks", "--json"]])
            XCTAssertTrue(r.locals.isEmpty)
            XCTAssertTrue(r.warmOnly(for: Self.local) == nil)
        }
    }

    /// The window's hide gives the reader stdin EOF, and the next ask dials again; its close drops it. Red with
    /// closeAll leaving the local readers.
    func testWindowHideClosesTheLocalReader() async {
        let spawns = Spawns { LocalChild(reply: XrayLocalReaderTests.echo) }, center = NotificationCenter()
        let r = requests(spawns)
        r.observe(center)
        let run = r.run(for: Self.local, cold: XrayRequestsTests.Cold().run)
        _ = await run(Self.path, ["--xray", "api", "--json"], [:])
        let win = AgentsNSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [], backing: .buffered, defer: true)
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)   // never shown: not visible
        await until { spawns.children.last?.inputClosed == true }
        XCTAssertEqual(spawns.children.last?.inputClosed, true, "hide: stdin EOF")
        _ = await run(Self.path, ["--xray", "api", "--json"], [:])
        XCTAssertEqual(spawns.calls.count, 2, "after a hide the next ask dials again")
        center.post(name: NSWindow.willCloseNotification, object: win)
        await until { spawns.children.last?.inputClosed == true }
        XCTAssertEqual(spawns.children.last?.inputClosed, true, "close: stdin EOF")
        XCTAssertTrue(r.locals.isEmpty)
    }

    /// A ready line that is not local:true (an older dch's remote form, an exit line) runs the ask cold and every ask
    /// after it until the next hide, with no second dial. Red with any ready taken, or a dial per ask.
    func testAReadyLineThatIsNotLocalRunsCold() async {
        for start in [#"{"schema":1,"ready":{"ops":["json"]}}"#, #"{"schema":1,"exit":2,"stderr":"dch: bad usage"}"#] {
            let spawns = Spawns { LocalChild(start: start, reply: XrayLocalReaderTests.echo) }, cold = XrayRequestsTests.Cold()
            let r = requests(spawns), run = r.run(for: Self.local, cold: cold.run)
            _ = await run(Self.path, ["--xray", "api", "--tasks", "--json"], [:])
            _ = await run(Self.path, ["--xray", "api", "--memory", "--json"], [:])
            XCTAssertEqual(cold.calls.count, 2, start)
            XCTAssertEqual(spawns.calls.count, 1, start)
            XCTAssertEqual(spawns.children.last?.writes.count, 0, "no ask on a reader that was never ready")
            r.closeAll()
            var waits = 0   // the close's Task: a few ms
            while waits < 2000, await r.locals[Self.local.dir ?? ""]?.failed != false {
                waits += 1
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            _ = await run(Self.path, ["--xray", "api", "--tasks", "--json"], [:])
            XCTAssertEqual(spawns.calls.count, 2, "a hide forgets the failed dial")
        }
    }

    /// #2390: a hide (or close) while the dial waits for the ready line: when the line comes, the fresh reader gets stdin
    /// EOF and is terminated, no pump reads it, and the ask that dialled it answers -1 (as a cancel), not cold. The next
    /// ask dials fresh. Red with close() not bumping the generation (the reader kept, a pump started).
    func testHideDuringTheDialEndsTheFreshReader() async {
        for viaWindowClosed in [false, true] {
            let spawns = Spawns { LocalChild(start: nil, reply: XrayLocalReaderTests.echo) }, cold = XrayRequestsTests.Cold()
            let r = requests(spawns), run = r.run(for: Self.local, cold: cold.run)
            let t = Task { await run(Self.path, ["--xray", "api", "--tasks", "--json"], [:]) }
            let w = Task { await run(Self.path, ["--xray", "api", "--memory", "--json"], [:]) }   // shares the dial
            await until { spawns.children.last?.nextLines == 1 }   // the dial is reading the ready line
            // #2389 (QA v1210 n1): waits on the reader's own counts, not on sleeps a loaded runner can outrun
            guard let reader = r.locals[Self.local.dir ?? ""] else { t.cancel(); w.cancel(); return XCTFail("no reader") }
            await untilAsync { await reader.joined == 1 }   // the second ask is waiting on the same dial
            guard let c = spawns.children.last else { t.cancel(); w.cancel(); return XCTFail("no dial") }
            if viaWindowClosed { r.windowClosed() } else { r.closeAll() }
            await untilAsync { await reader.generation == 1 }   // the close's Task has run (it closes nothing yet)
            c.push(Self.ready)   // the ready line comes after the close
            let (a, b) = (await t.value, await w.value)
            XCTAssertEqual(a.status, -1, "\(viaWindowClosed)")
            XCTAssertEqual(b.status, -1, "\(viaWindowClosed)")
            XCTAssertEqual(cold.calls, [])
            XCTAssertTrue(c.inputClosed)
            XCTAssertTrue(c.terminated)
            XCTAssertEqual(c.nextLines, 1, "no pump on the fresh reader")
            XCTAssertEqual(c.writes.count, 0)
            guard !viaWindowClosed else { continue }
            let next = Task { await run(Self.path, ["--xray", "api", "--json"], [:]) }
            await until { spawns.calls.count == 2 }
            spawns.children.last?.push(Self.ready)
            let nr = await next.value
            XCTAssertEqual(form(nr), "--json", "the next ask dials fresh")
            XCTAssertEqual(spawns.calls.count, 2)
        }
    }

    /// A dial with no close in between is as before: the reader kept, pumped, the ask answered.
    func testADialWithNoCloseKeepsTheReader() async {
        let spawns = Spawns { LocalChild(start: nil, reply: XrayLocalReaderTests.echo) }, cold = XrayRequestsTests.Cold()
        let run = requests(spawns).run(for: Self.local, cold: cold.run)
        let t = Task { await run(Self.path, ["--xray", "api", "--tasks", "--json"], [:]) }
        await until { spawns.children.last?.nextLines == 1 }
        spawns.children.last?.push(Self.ready)
        let a = await t.value
        XCTAssertEqual(form(a), "--tasks")
        let c = spawns.children.last
        XCTAssertEqual(c?.inputClosed, false)
        XCTAssertEqual(c?.terminated, false)
        XCTAssertEqual(spawns.calls.count, 1)
        XCTAssertEqual(cold.calls, [])
    }

    /// The reader's stdout ends with an ask out: that ask runs cold; the next ask dials again. Red with a lost ask
    /// left waiting (the until times out) or answered -1.
    func testALostReaderRunsItsAskCold() async {
        let spawns = Spawns { LocalChild { _, _ in nil } }, cold = XrayRequestsTests.Cold()
        let run = requests(spawns).run(for: Self.local, cold: cold.run)
        let t = Task { await run(Self.path, ["--xray", "api", "--tasks", "--json"], [:]) }
        await until { spawns.children.last?.writes.count == 1 }
        spawns.children.last?.end()
        let r = await t.value
        XCTAssertEqual(r.out, Data("cold\n".utf8))
        XCTAssertEqual(cold.calls, [["--xray", "api", "--tasks", "--json"]])
    }

    /// The ask forms (README v1.277.0:1527-1535): the snapshot alone and the read flags ending in --json, the session
    /// first; the write and act forms and anything else run cold; a stdin text goes in place of its "-".
    func testOnlyTheReadFormsAreAsked() {
        func f(_ a: [String], _ stdin: String? = nil) -> [String]? {
            XrayRequests.localForm(a, name: "api", stdin: stdin.map { Data($0.utf8) })
        }
        XCTAssertEqual(f(["--xray", "api", "--json"]), ["api", "--json"])
        for flag in ["--tasks", "--memory", "--schedules", "--questions", "--prompts", "--refs"] {
            XCTAssertEqual(f(["--xray", "api", flag, "--json"]), ["api", flag, "--json"])
        }
        XCTAssertEqual(f(["--xray", "api", "--chapter", "c1", "--json"]), ["api", "--chapter", "c1", "--json"])
        XCTAssertEqual(f(["--xray", "api", "--since", "2026-12-01T00:00:00Z", "--json"]), ["api", "--since", "2026-12-01T00:00:00Z", "--json"])
        XCTAssertEqual(f(["--xray", "api", "--ref", "-", "--json"], "#12\n"), ["api", "--ref", "#12", "--json"])
        XCTAssertEqual(f(["--xray", "api", "--search", "-", "--scope", "project", "--json"], "login\n"),
                       ["api", "--search", "login", "--scope", "project", "--json"])
        for (a, s) in [(["--xray", "api", "--follow", "--json"], nil), (["--xray", "api", "--clear", "--json"], nil),
                       (["--xray", "api", "--answer", "-", "--json"], "yes\n"), (["--xray", "api", "--tasks", "--follow", "--json"], nil),
                       (["--xray", "api", "--tasks", "--requests", "--json"], nil), (["--xray", "api", "--tasks", "--clear", "--json"], nil),
                       (["--xray", "api", "--tasks", "--answer", "-", "--json"], "y\n"),
                       (["--xray", "api", "--tasks"], nil), (["--xray", "other", "--tasks", "--json"], nil), (["--xray", "api"], nil),
                       (["--xray", "api", "--json"], "x\n"), (["--xray", "api", "--ref", "-", "--json"], "-x\n"),
                       (["--xray", "api", "--ref", "-", "--json"], "a\nb\n"), (["--xray", "api", "--ref", "-", "--json"], "ab"),
                       (["--xray", "api", "--ref", "#1", "--json"], "#1\n")] as [([String], String?)] {
            XCTAssertTrue(f(a, s) == nil, "\(a) \(String(describing: s))")
        }
    }

    /// The end lines: cap or Prosper's cap -> overCap; refused, lost and busy -> nil (cold); cancel and timeout -> -1;
    /// null keeps the exit and output.
    func testEndLinesMapToTodaysStatuses() {
        let out = Data("x\n".utf8)
        func s(_ e: Int, _ w: String?, over: Bool = false) -> Int32? { XrayLocalReader.status(exit: e, why: w, over: over, out: out)?.status }
        XCTAssertEqual(s(2, "cap"), XrayPanels.overCap)
        XCTAssertEqual(s(0, nil, over: true), XrayPanels.overCap)
        XCTAssertTrue(s(2, "refused") == nil)
        XCTAssertTrue(s(7, "lost") == nil)
        XCTAssertTrue(s(1, "busy") == nil)
        XCTAssertEqual(s(2, "timeout"), -1)
        XCTAssertEqual(s(1, nil), 1)
        XCTAssertEqual(XrayLocalReader.status(exit: 0, why: nil, over: false, out: out)?.out, out)
        // #2391: kept_ms goes up with the answer and changes no mapping
        XCTAssertEqual(XrayLocalReader.status(exit: 0, why: nil, kept: true, over: false, out: out)?.out, out)
        XCTAssertEqual(XrayLocalReader.status(exit: 0, why: nil, kept: true, over: false, out: out)?.kept, true)
        XCTAssertEqual(XrayLocalReader.status(exit: 0, why: nil, over: false, out: out)?.kept, false)
        XCTAssertTrue(XrayLocalReader.status(exit: 2, why: "refused", kept: true, over: false, out: out) == nil)
        XCTAssertEqual(XrayLocalReader.status(exit: 2, why: "timeout", kept: true, over: false, out: out)?.status, -1)
    }

    // MARK: the drawer: the reader's snapshot beside the follow

    /// `schedules` (#2389): the reader's --schedules answer, nil: refused (exit 2, as an ask it does not take); `hold`:
    /// held instead (the row answers it). `target`: the panel's (a remote one has no reader). No until with no reader.
    /// #2391: `kept`: the Tasks, Memory and Schedules answers carry "kept_ms".
    func withPanel(target: XrayTarget = XrayLocalReaderTests.local, schedules: [String]? = nil, exit: Int = 0, hold: Bool = false,
                   kept: Bool = false, _ body: (XrayFollowTests.Fake, XrayPanelModel, Spawns, XrayRequestsTests.Cold) async throws -> Void) async rethrows {
        let (ok, follow) = (XrayPanels.followOK, XrayPanels.follow)
        defer { (XrayPanels.followOK, XrayPanels.follow) = (ok, follow) }
        let fake = XrayFollowTests.Fake()
        XrayPanels.followOK = { true }
        XrayPanels.follow = fake.follow
        let panels = XrayPanels()
        // the snapshot ask is held (the row answers it); the others answer at once
        let spawns = Spawns {
            LocalChild { n, argv in
                switch argv.dropFirst().first {
                case "--json": nil
                case "--tasks": XrayLocalReaderTests.answer(n, [XrayPanelTasksTests.header] + XrayPanelTasksTests.rows + [XrayPanelTasksTests.done],
                                                            kept: kept ? 3120 : nil)
                case "--memory": XrayLocalReaderTests.answer(n, XrayPanelTasksTests.memory, kept: kept ? 0 : nil)
                case "--schedules" where hold: nil
                case "--schedules" where schedules != nil: XrayLocalReaderTests.answer(n, schedules ?? [], exit: exit, kept: kept ? 15 : nil)
                default: XrayLocalReaderTests.answer(n, [], exit: 2, why: "refused")
                }
            }
        }
        panels.requests.spawn = spawns.spawn
        defer { panels.requests.windowClosed() }
        let p = XrayPanelModel(target: target, tab: .prompts)
        p.now = { XrayChaptersTests.base }
        p.paneState = { (true, true) }
        p.mtime = { _ in XrayChaptersTests.base }
        p.fromDch = { true }
        p.panels = panels
        let cold = XrayRequestsTests.Cold()
        p.read(dch: Self.path, run: cold.run)
        if target.dir != nil, XrayPanels.probed.map({ DchCommand.isAtLeast($0.version, XrayRequests.localDch) }) == true {
            await until { spawns.children.last?.req(["api", "--json"]) != nil }
        }
        try await body(fake, p, spawns, cold)
        p.stop()
    }

    static let newer = XrayFollowTests.snapshot(#"{"schema":1,"chapters":[{"anchor":"f9:0","i":1,"title":"After the clear","kind":"prompt"}],"refs":[]}"#)

    /// The reader answers the snapshot before the follow's first one: Prompts fills from it (no cold spawn, Tasks and
    /// Memory from the reader too, on their tabs); the follow's snapshot then replaces it. Red at base: no snapshot asked
    /// beside a follow (the until in withPanel times out, no chapters).
    func testTheReaderFillsPromptsBeforeTheFollow() async throws {
        try await withPanel { fake, p, spawns, cold in
            let c = try XCTUnwrap(spawns.children.last), n = try XCTUnwrap(c.req(["api", "--json"]))
            Self.answer(n, [XrayChaptersTests.json]).forEach(c.push)
            await p.reading?.value
            XCTAssertTrue(p.follow?.state == nil, "control: the follow has sent nothing")
            XCTAssertEqual(p.dchChapters?.count, 6)
            XCTAssertEqual(p.tasks?.tasks.isEmpty, false, "the reader's tasks answer on Tasks")
            XCTAssertEqual(p.memory?.count, 1, "the reader's memory answer on Memory")
            XCTAssertTrue(cold.calls.allSatisfy { !$0.contains("--tasks") && !$0.contains("--memory") && $0 != ["--xray", "api", "--json"] })
            fake.send(1, Self.newer)
            XCTAssertEqual(p.dchChapters?.map(\.title), ["After the clear"], "the follow's snapshot lands over the reader's")
        }
    }

    /// The follow's snapshot lands first: the reader's older answer, later, never replaces it. Red with earlyFill's
    /// follow-state check gone.
    func testTheReaderNeverLandsOverTheFollow() async throws {
        try await withPanel { fake, p, spawns, _ in
            fake.send(1, Self.newer)
            let c = try XCTUnwrap(spawns.children.last), n = try XCTUnwrap(c.req(["api", "--json"]))
            Self.answer(n, [XrayChaptersTests.json]).forEach(c.push)
            await p.reading?.value
            XCTAssertEqual(p.dchChapters?.map(\.title), ["After the clear"])
        }
    }

    /// A failed reader snapshot beside the follow says nothing (the follow fills Prompts): no "unavailable", no refusal.
    /// Red with earlyFill's status check gone (Prompts refused before the follow speaks).
    func testAFailedReaderSnapshotLeavesPromptsToTheFollow() async throws {
        try await withPanel { fake, p, spawns, _ in
            let c = try XCTUnwrap(spawns.children.last), n = try XCTUnwrap(c.req(["api", "--json"]))
            Self.answer(n, [], exit: 1).forEach(c.push)
            await p.reading?.value
            XCTAssertFalse(p.refused.contains(.prompts))
            XCTAssertFalse(p.unavailable.contains(.prompts))
            fake.send(1, XrayFollowTests.snapshot())
            XCTAssertEqual(p.dchChapters?.count, 6)
        }
    }

    // MARK: #2389: Schedules from the reader beside the follow

    typealias S = XrayFollowSchedulesTests
    static let schedulesArgv = ["api", "--schedules", "--json"]

    /// The reader's snapshot answered as failed (exit 1): Prompts is left to the follow, and `reading` can end.
    func failSnapshot(_ spawns: Spawns) async throws {
        let c = try XCTUnwrap(spawns.children.last), n = try XCTUnwrap(c.req(["api", "--json"]))
        Self.answer(n, [], exit: 1).forEach(c.push)
    }

    /// The reader's whole --schedules answer fills Schedules before the follow says anything, and the tab is ready (not
    /// held for the follow: dch answers the reader's --schedules as of the ask); the follow's block then replaces it.
    /// The reader's whole Tasks answer stays held for the follow's block (#2184 kept, report.txt). Red at base: no
    /// --schedules ask (no rows before the follow).
    func testTheReaderFillsSchedulesBeforeTheFollow() async throws {
        try await withPanel(schedules: S.schedules([S.cron("c1"), S.wakeup()])) { fake, p, spawns, cold in
            try await failSnapshot(spawns)
            await p.reading?.value
            XCTAssertTrue(p.follow?.state == nil, "control: the follow has sent nothing")
            XCTAssertTrue(spawns.children.last?.req(Self.schedulesArgv) != nil, "asked of the reader")
            XCTAssertTrue(cold.calls.allSatisfy { !$0.contains("--schedules") }, "never cold")
            XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c1", "wakeup"])
            XCTAssertTrue(p.heard.contains(.schedules) && !p.pending.contains(.schedules), "ready on the reader's answer")
            XCTAssertFalse(p.awaitFollow.contains(.schedules))
            XCTAssertTrue(p.awaitFollow.contains(.tasks) && p.pending.contains(.tasks), "#2184: Tasks waits for the follow's block")
            for l in [XrayFollowTests.snapshot()] + S.schedules([S.cron("c2")]) { fake.send(1, l) }
            XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c2"], "the follow's block lands over the reader's")
            XCTAssertTrue(p.heard.contains(.schedules) && !p.pending.contains(.schedules))
        }
    }

    /// The follow's schedules block lands first: the reader's answer, later, is dropped. Red with earlySchedules' follow
    /// check gone (the reader's c1 over the follow's c2).
    func testAFollowSchedulesBlockThatLandsFirstWins() async throws {
        try await withPanel(schedules: [], hold: true) { fake, p, spawns, _ in
            try await failSnapshot(spawns)
            for l in [XrayFollowTests.snapshot()] + S.schedules([S.cron("c2")]) { fake.send(1, l) }
            XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c2"])
            let c = try XCTUnwrap(spawns.children.last), n = try XCTUnwrap(c.req(Self.schedulesArgv))
            Self.answer(n, S.schedules([S.cron("c1")])).forEach(c.push)
            await p.reading?.value
            XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c2"], "the reader's later answer never lands over the follow's block")
        }
    }

    /// A failed answer (exit 1), a partial one (no done line) or one with no header leaves Schedules to the follow: no
    /// rows, not heard, not unavailable; the follow's block fills it. Red with earlySchedules' status, partial or schema
    /// check gone.
    func testAFailedOrPartialReaderAnswerLeavesSchedulesToTheFollow() async throws {
        let whole = S.schedules([S.cron("c1")])
        for (name, lines, exit) in [("failed", whole, 1), ("partial", Array(whole.dropLast()), 0), ("no header", Array(whole.dropFirst()), 0)] {
            try await withPanel(schedules: lines, exit: exit) { fake, p, spawns, _ in
                try await failSnapshot(spawns)
                await p.reading?.value
                XCTAssertTrue(spawns.children.last?.req(Self.schedulesArgv) != nil, name)
                XCTAssertTrue(p.schedules == nil, name)
                XCTAssertFalse(p.heard.contains(.schedules), name)
                XCTAssertFalse(p.unavailable.contains(.schedules), name)
                for l in [XrayFollowTests.snapshot()] + S.schedules([S.cron("c2")]) { fake.send(1, l) }
                XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c2"], name)
            }
        }
    }

    /// A remote target, or a local dch before 1.274.0: no reader, no --schedules ask (warm or cold); Schedules waits for
    /// the follow as before. Red if the ask went through `run` (cold) instead of warmOnly.
    func testNoReaderNoSchedulesAsk() async throws {
        for (name, target, version) in [("remote", XrayFollowTests.target("host:api"), [1, 277, 0]), ("old dch", Self.local, [1, 273, 0])] {
            XrayPanels.probed = DchCommand.Binary(path: Self.path, version: version)
            try await withPanel(target: target, schedules: S.schedules([S.cron("c1")])) { fake, p, spawns, cold in
                await p.reading?.value
                XCTAssertTrue(fake.args.last?.contains("--schedules") == true, "control: the follow carries Schedules (\(name))")
                XCTAssertTrue(spawns.children.allSatisfy { $0.req(Self.schedulesArgv) == nil }, name)
                XCTAssertTrue(cold.calls.allSatisfy { !$0.contains("--schedules") }, name)
                XCTAssertTrue(p.schedules == nil, name)
            }
        }
    }

    // MARK: #2391: a fresh reader answer is ready at once, a kept one waits for the follow's block (#2184)

    /// The reader's answers to the open (snapshot failed, so the follow fills Prompts), with `version` the probed dch.
    func readerOpen(_ version: [Int], kept: Bool, schedules: [String]? = nil,
                    _ body: (XrayFollowTests.Fake, XrayPanelModel) async throws -> Void) async throws {
        XrayPanels.probed = DchCommand.Binary(path: Self.path, version: version)
        try await withPanel(schedules: schedules, kept: kept) { fake, p, spawns, cold in
            try await failSnapshot(spawns)
            await p.reading?.value
            XCTAssertTrue(p.follow?.running == true && p.follow?.state == nil, "control: a live follow that sent nothing")
            XCTAssertTrue(cold.calls.allSatisfy { !$0.contains("--tasks") && !$0.contains("--memory") }, "control: both from the reader")
            XCTAssertEqual(p.tasks?.tasks.isEmpty, false, "control: the reader's tasks on Tasks")
            XCTAssertEqual(p.memory?.count, 1, "control: the reader's memory on Memory")
            try await body(fake, p)
        }
    }

    /// dch 1.280.0, no kept_ms: Tasks and Memory are whole and final at once (not "Updating…"), before the follow says
    /// anything; still in awaitFollow (an ended follow's replay never lands over them); the follow's block then lands.
    /// Red at base (held: pending until the follow's block), or with the kept_ms read or keptDch gate not feeding land.
    func testAFreshReaderAnswerIsReadyAtOnce() async throws {
        try await readerOpen([1, 280, 0], kept: false) { fake, p in
            for t: XrayTab in [.tasks, .memory] {
                XCTAssertTrue(p.heard.contains(t) && !p.pending.contains(t), "\(t): ready on the fresh answer")
                XCTAssertFalse(p.updating(t), "\(t)")
                XCTAssertTrue(p.awaitFollow.contains(t), "\(t): kept from an ended follow's older replay")
            }
            fake.send(1, XrayFollowTests.snapshot())
            for l in XrayFollowTasksTests.blocks(tasks: ["9"], memories: ["m9"]) { fake.send(1, l) }
            XCTAssertEqual(p.tasks?.tasks.map(\.id), ["9"], "the follow's block lands over the reader's")
            XCTAssertTrue(p.heard.contains(.tasks) && !p.pending.contains(.tasks) && !p.awaitFollow.contains(.tasks))
        }
    }

    /// dch 1.280.0, kept_ms on the end line (any value, 0 included): the #2184 hold as before, Updating… until the
    /// follow's block. Red with kept_ms ignored (every answer fresh) or a kept answer marked ready.
    func testAKeptReaderAnswerWaitsForTheFollow() async throws {
        try await readerOpen([1, 280, 0], kept: true) { fake, p in
            for t: XrayTab in [.tasks, .memory] {
                XCTAssertTrue(p.awaitFollow.contains(t) && p.pending.contains(t), "\(t): #2184 held")
                XCTAssertTrue(p.updating(t), "\(t)")
            }
            fake.send(1, XrayFollowTests.snapshot())
            for l in XrayFollowTasksTests.blocks(tasks: ["9"], memories: ["m9"]) { fake.send(1, l) }
            for t: XrayTab in [.tasks, .memory] { XCTAssertFalse(p.pending.contains(t), "\(t): the block settles it") }
        }
    }

    /// A dch below 1.280.0 never sends kept_ms: its answer with no key may be kept, so it stays held. 1.279.0 is the
    /// release just below the gate. Red with the gate dropped or keptDch lowered.
    func testAnOlderDchsAnswerWithNoKeyWaitsForTheFollow() async throws {
        for v in [[1, 279, 0], [1, 274, 0]] {
            try await readerOpen(v, kept: false) { _, p in
                for t: XrayTab in [.tasks, .memory] {
                    XCTAssertTrue(p.awaitFollow.contains(t) && p.pending.contains(t), "\(v) \(t): #2184 held")
                }
            }
        }
    }

    /// kept_ms on a --schedules answer (dch never sends it there) changes nothing: Schedules lands whole and ready, not
    /// held, as without it; the kept Tasks beside it stays held. Red if the reader's schedules answer went through the
    /// #2184 hold.
    func testKeptOnASchedulesAnswerIsIgnored() async throws {
        try await readerOpen([1, 280, 0], kept: true, schedules: S.schedules([S.cron("c1")])) { _, p in
            XCTAssertEqual(p.schedules?.schedules.map(\.id), ["c1"])
            XCTAssertTrue(p.heard.contains(.schedules) && !p.pending.contains(.schedules), "ready on the reader's answer")
            XCTAssertFalse(p.awaitFollow.contains(.schedules))
            XCTAssertTrue(p.pending.contains(.tasks), "control: the kept Tasks is held")
        }
    }
}
