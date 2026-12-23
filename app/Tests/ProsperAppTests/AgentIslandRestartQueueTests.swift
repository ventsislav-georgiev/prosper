import Foundation
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2812: dch 1.294.0 can hold a paused agent in a queue (the phase "queued") with no time limit of its own. While one
/// waits, DchActionRunner's idle bound does not run, and a job that queued once has the longer ceiling. Lines as dch
/// prints them (json_phase and the --restart results, README "Machine-readable output"); short limits, a fake process.
final class AgentIslandRestartQueueTests: XCTestCase {
    /// One dch run the test speaks for: `say` is its output, `exit` its end. The launch blocks between the two, so the
    /// runner's line reader is never touched by two threads at once.
    private final class Proc: @unchecked Sendable {
        private let lock = NSLock(), launched = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        private var out = Data(), write: (@Sendable (Data) -> Void)?, status: Int32 = 0
        private var signals: [(pid: pid_t, at: Date)] = [], results: [DchActionResult] = []
        let signalled = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        let key = AgentSessionKey(dir: "/d", name: "")

        /// The runner's own bound is never the one under test: each job passes its own, as a restart does.
        func start(bound: TimeInterval, ceiling: TimeInterval = 60, queuedCeiling: TimeInterval = 60) -> DchActionRunner {
            let runner = DchActionRunner(bound: 60, ceiling: ceiling, queuedCeiling: queuedCeiling, launch: { _, _, _, _, onPid, onOutput in
                self.lock.withLock { self.write = onOutput }
                onPid(4242)
                self.launched.signal()
                _ = self.release.wait(timeout: .now() + 30)   // only a broken test runs into this
                return self.lock.withLock { (self.status, self.out) }
            }, signal: { pid in
                self.lock.withLock { self.signals.append((pid, Date())) }
                self.signalled.signal()
            })
            XCTAssertTrue(runner.start(key, path: "/fake/dch", args: AgentIsland.restartAllArgs, bound: bound, yields: true,
                                       env: { [:] }, done: { r in
                self.lock.withLock { self.results.append(r) }
                self.done.signal()
            }))
            XCTAssertEqual(launched.wait(timeout: .now() + 5), .success)
            return runner
        }

        func say(raw: String) {
            let write = lock.withLock { () -> (@Sendable (Data) -> Void)? in
                out.append(Data(raw.utf8))
                return self.write
            }
            write?(Data(raw.utf8))
        }
        func phase(_ name: String, _ phase: String) { say(raw: #"{"name":"\#(name)","phase":"\#(phase)"}"# + "\n") }
        func result(_ name: String, _ result: String, _ reason: String = "", _ detail: String = "") {
            say(raw: AgentIslandRestartQueueTests.line(name, result, reason, detail) + "\n")
        }
        func exit(_ code: Int32 = 0) {
            lock.withLock { status = code }
            release.signal()
        }

        var sent: [pid_t] { lock.withLock { signals.map(\.pid) } }
        var firstSignal: Date? { lock.withLock { signals.first?.at } }
        var all: [DchActionResult] { lock.withLock { results } }
    }

    private let bound: TimeInterval = 0.6

    /// Longer than the bound twice over, so a bound that still ran would have fired.
    private func pastTheBound() { Thread.sleep(forTimeInterval: bound * 2.5) }

    /// The job is cancelled `bound` after `since`, not sooner, by one SIGTERM.
    private func cancelledOnce(_ p: Proc, since: Date, _ why: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(p.signalled.wait(timeout: .now() + 10), .success, "\(why): the bound runs again", file: file, line: line)
        XCTAssertGreaterThan(p.firstSignal?.timeIntervalSince(since) ?? 0, bound * 0.95, "\(why): counted from that line", file: file, line: line)
        pastTheBound()
        XCTAssertEqual(p.sent, [4242], "\(why): one SIGTERM", file: file, line: line)
    }

    /// Queued, then its next phase or its result: no cancel while it waits, however long; then the bound counts from
    /// that line.
    func testTheBoundStandsStillWhileQueuedAndCountsFromTheNextLine() {
        for ending in ["phase", "result"] {
            let p = Proc(), runner = p.start(bound: bound)
            p.phase("api", "pausing")
            p.phase("api", "queued")
            pastTheBound()
            XCTAssertEqual(p.sent, [], "\(ending): not cancelled in the queue")
            XCTAssertTrue(runner.isBusy(p.key))
            let t = Date()
            if ending == "phase" { p.phase("api", "exiting") } else { p.result("api", "failed", "claude_exited", "api: NOT restarted") }
            cancelledOnce(p, since: t, ending)
            p.exit(1)
            XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(p.all.map(\.stopped), [true], ending)
        }
    }

    private static let behind = "Queued, a restart ahead was suspended\u{2026}"

    /// A "queued" line with `holders` as written (nil: no key).
    private static func queued(_ holders: String?) -> String {
        #"{"name":"api","phase":"queued""# + (holders.map { #","holders":\#($0)"# } ?? "") + "}"
    }

    /// dch 1.296.0's "holders": only a `"suspended":true` counts, and no value of the key drops the line.
    func testOnlyASuspendedHolderChangesTheText() throws {
        let yes = #"{"name":"api-qa","pid":7,"suspended":true}"#, no = #"{"name":"api-b","pid":8,"suspended":false}"#
        let rows: [(String?, Bool)] = [
            (nil, false), ("[]", false), ("[\(yes)]", true), ("[\(no)]", false), ("[\(yes),\(no)]", true), ("[\(no),\(yes)]", true),
            ("null", false), ("true", false), (#""api""#, false), ("7", false), (yes, false),
            ("[1]", false), (#"["api"]"#, false), ("[null]", false), ("[[]]", false), ("[{}]", false),
            (#"[{"suspended":"true"}]"#, false), (#"[{"suspended":1}]"#, false), (#"[{"suspended":null}]"#, false),
            ("[1,null,{},\(yes)]", true), (#"[{"name":7,"pid":"x","suspended":true}]"#, true),
        ]
        for (holders, suspended) in rows {
            let why = holders ?? "no key"
            let o = try XCTUnwrap(AgentIsland.jsonLine(Self.queued(holders)), why)
            XCTAssertEqual(o.name, "api", why)
            XCTAssertEqual(o.holderSuspended, suspended, why)
            XCTAssertEqual(AgentIsland.phaseText(o), suspended ? Self.behind : "Queued\u{2026}", why)
        }
        var other = DchJSONLine(name: "api", phase: "pausing")
        other.holderSuspended = true
        XCTAssertEqual(AgentIsland.phaseText(other), "Pausing\u{2026}", "only the queued phase reads it")
    }

    /// #2822: the FIRST suspended holder's name is kept, as outside text; a suspended one with none still counts.
    func testTheFirstSuspendedHoldersNameIsKeptAsOutsideText() throws {
        func holder(_ name: String?, _ suspended: Bool = true) -> String {
            "{" + (name.map { #""name":\#($0),"# } ?? "") + #""pid":7,"suspended":\#(suspended)}"#
        }
        let sixty = String(repeating: "n", count: 60)
        let rows: [(String?, Bool, String?)] = [
            (nil, false, nil), ("[]", false, nil), ("7", false, nil),
            ("[\(holder(#""api-qa""#))]", true, "api-qa"),
            ("[\(holder(#""api""#, false))]", false, nil),
            ("[\(holder(#""api""#, false)),\(holder(#""web""#))]", true, "web"),
            ("[\(holder(#""api""#)),\(holder(#""web""#))]", true, "api"),
            ("[1,null,\(holder(#""web""#))]", true, "web"),
            ("[\(holder(nil))]", true, nil),
            ("[\(holder(nil)),\(holder(#""web""#))]", true, nil),
            ("[\(holder(#""""#))]", true, nil),
            ("[\(holder("7"))]", true, nil),
            ("[\(holder("null"))]", true, nil),
            ("[\(holder(#"["api"]"#))]", true, nil),
            ("[\(holder(#""\n\r\u0007""#))]", true, nil),
            ("[\(holder(#""a\np\r\ni\u0007\u001b-\u2028q\u2029\u202ea""#))]", true, "api-qa"),
            ("[\(holder("\"\(sixty)\""))]", true, sixty),
            ("[\(holder("\"\(sixty)nnnn\""))]", true, String(sixty.dropLast()) + "\u{2026}"),
        ]
        for (holders, suspended, name) in rows {
            let why = holders ?? "no key"
            let o = try XCTUnwrap(AgentIsland.jsonLine(Self.queued(holders)), why)
            XCTAssertEqual(o.holderSuspended, suspended, why)
            XCTAssertEqual(o.holderName, name, why)
        }
    }

    /// The new text is in every set "Queued\u{2026}" is in, through the functions the app calls.
    func testTheSuspendedTextActsAsQueued() {
        for text in ["Queued\u{2026}", Self.behind] {
            XCTAssertTrue(AgentIsland.runningTexts.contains(text), text)
            XCTAssertEqual(AgentWindowControls.lock(text), text)
            XCTAssertEqual(ControlRefusal.code(lock: text), "relaunching", text)
            XCTAssertEqual(ControlRefusal.code(for: AgentWindowControls.lockPlaceholder(text)), "relaunching", text)
        }
        XCTAssertEqual(AgentWindowControls.lockPlaceholder(Self.behind), "Queued, a restart ahead was suspended: wait for it to finish")
    }

    /// dch prints "queued" a second time when a holder is suspended during the wait: one wait still, ended by one line.
    func testASecondQueuedLineIsOneMoreLineOfTheSameWait() {
        let p = Proc(), runner = p.start(bound: bound, ceiling: bound, queuedCeiling: bound * 40)
        p.say(raw: Self.queued("[]") + "\n")
        p.say(raw: Self.queued(#"[{"name":"api-qa","pid":7,"suspended":true}]"#) + "\n")
        pastTheBound()
        XCTAssertEqual(p.sent, [], "neither the idle bound nor the short ceiling runs")
        XCTAssertTrue(runner.isBusy(p.key))
        let t = Date()
        p.phase("api", "exiting")
        cancelledOnce(p, since: t, "one line ends both")
        p.exit(1)
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(runner.isBusy(p.key))
    }

    /// Queued, relaunched, done: nothing is cancelled and the result is whole.
    func testAQueuedRestartFinishesUncancelled() {
        let p = Proc(), runner = p.start(bound: bound)
        p.phase("api", "queued")
        pastTheBound()
        p.phase("api", "exiting")
        p.phase("api", "relaunching")
        p.result("api", "ok")
        p.exit()
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(p.all.map(\.stopped), [false])
        XCTAssertEqual(p.all.last?.json.last?.result, "ok")
        XCTAssertFalse(runner.isBusy(p.key))
        pastTheBound()
        XCTAssertEqual(p.sent, [], "the re-armed bound signals nothing after the exit")
    }

    /// Two sessions, one queued and one silent: the queued one holds the bound for the job; the other's result does not
    /// end that wait, the queued one's own next line does.
    func testOneQueuedSessionHoldsTheBoundForTheOther() {
        let p = Proc(), runner = p.start(bound: bound)
        p.phase("api-qa", "pausing")
        p.phase("api", "queued")
        pastTheBound()
        XCTAssertEqual(p.sent, [], "api-qa is silent, api waits")
        p.result("api-qa", "ok")
        pastTheBound()
        XCTAssertEqual(p.sent, [], "another session's result ends no wait of api's")
        let t = Date()
        p.phase("api", "exiting")
        cancelledOnce(p, since: t, "api's own line")
        p.exit(1)
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(runner.isBusy(p.key))
    }

    /// Two queued: the first one's turn leaves the second one's wait.
    func testTheLastQueuedSessionEndsTheWait() {
        let p = Proc(), runner = p.start(bound: bound)
        p.phase("api", "queued")
        p.phase("api-qa", "queued")
        p.phase("api", "exiting")
        pastTheBound()
        XCTAssertEqual(p.sent, [], "api-qa still waits")
        p.exit()
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(runner.isBusy(p.key))
    }

    /// The person cancels while it is queued: one SIGTERM, the row locked until dch exits, its interrupted result kept.
    func testACancelWhileQueuedSendsOneSIGTERM() {
        let p = Proc(), runner = p.start(bound: bound)
        p.phase("api", "queued")
        runner.cancel(p.key)
        runner.cancel(p.key)
        XCTAssertEqual(p.sent, [4242])
        p.result("api", "interrupted", "signal", "api: interrupted")
        pastTheBound()
        XCTAssertEqual(p.sent, [4242], "the bound that ran out since sends no second one")
        XCTAssertTrue(runner.isBusy(p.key), "locked until dch exits")
        p.exit(1)
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(p.all.map(\.stopped), [true])
        XCTAssertEqual(p.all.last?.json.last?.result, "interrupted")
    }

    /// dch exits (killed, say) while a session is queued: the job ends, the row is free, no timer signals later.
    func testDchExitingWhileQueuedEndsTheJob() {
        let p = Proc(), runner = p.start(bound: bound, ceiling: bound, queuedCeiling: bound * 4)
        p.phase("api", "queued")
        pastTheBound()
        p.exit(137)
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(runner.isBusy(p.key))
        XCTAssertEqual(p.all.map(\.stopped), [false])
        XCTAssertEqual(p.all.last?.status, 137)
        pastTheBound()   // past the queued ceiling too
        XCTAssertEqual(p.sent, [], "the pid is reaped")
    }

    /// The word split over two chunks counts once its line is whole; a line without its newline does not.
    func testAQueuedLineSplitOverTwoChunksCountsOnlyWhenWhole() {
        let p = Proc(), runner = p.start(bound: bound)
        p.say(raw: #"{"name":"api","phase":"que"#)
        p.say(raw: #"ued"}"# + "\n")
        pastTheBound()
        XCTAssertEqual(p.sent, [], "whole: it waits")
        p.exit()
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(runner.isBusy(p.key))

        let cut = Proc(), cutRunner = cut.start(bound: bound), t = Date()
        cut.say(raw: #"{"name":"api","phase":"queued"}"#)
        cancelledOnce(cut, since: t, "no newline")
        XCTAssertTrue(cutRunner.isBusy(cut.key))
        cut.exit(1)
        XCTAssertEqual(cut.done.wait(timeout: .now() + 5), .success)
    }

    /// No queued phase: cancelled at the bound and at the 1 h ceiling as before, the word elsewhere in a line included
    /// (dch's reason "queued": the agent has a message queued).
    func testAJobThatNeverQueuedIsTimedAsBefore() {
        let p = Proc(), runner = p.start(bound: bound)
        p.phase("api", "pausing")
        let t = Date()
        p.result("api-qa", "failed", "queued", "api-qa: NOT restarted, a message is queued")
        cancelledOnce(p, since: t, "the reason is no phase")
        XCTAssertTrue(runner.isBusy(p.key))
        p.exit(1)
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)

        let long = Proc(), longRunner = long.start(bound: 60, ceiling: bound, queuedCeiling: 60)
        long.result("api-qa", "failed", "queued")
        XCTAssertEqual(long.signalled.wait(timeout: .now() + 10), .success, "the ceiling of every other job")
        XCTAssertTrue(longRunner.isBusy(long.key))
        long.exit(1)
        XCTAssertEqual(long.done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(DchActionRunner.ceiling, 3600)
        XCTAssertEqual(DchActionRunner.queuedCeiling, 4 * 3600)
    }

    /// A job that queued once keeps the longer ceiling after its wait ended, counted from its start.
    func testTheLongerCeilingStaysAfterTheWait() {
        let start = Date(), p = Proc(), runner = p.start(bound: 60, ceiling: bound * 2, queuedCeiling: bound * 4)
        p.phase("api", "queued")
        p.phase("api", "exiting")
        XCTAssertEqual(p.signalled.wait(timeout: .now() + 10), .success, "no job is without a limit")
        let at = p.firstSignal?.timeIntervalSince(start) ?? 0
        XCTAssertGreaterThan(at, bound * 3.8, "not at the 1 h ceiling")
        XCTAssertLessThan(at, bound * 5.7, "from the start, not from the first ceiling")
        XCTAssertTrue(runner.isBusy(p.key))
        p.exit(1)
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
    }

    /// Still queued at its ceiling: one SIGTERM; dch then takes its time (about 4 minutes) and prints the last results. They
    /// are in what `done` gets, the row stays locked until the exit, and a bound that runs out in between signals nothing.
    func testAtTheQueuedCeilingOneSIGTERMThenDchsLastResultsCount() {
        let p = Proc(), runner = p.start(bound: bound, ceiling: bound, queuedCeiling: bound * 3)
        p.phase("api", "queued")
        XCTAssertEqual(p.signalled.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(runner.isBusy(p.key))
        p.result("api", "interrupted", "signal", "api: interrupted")   // ends the wait: the bound runs again
        pastTheBound()
        XCTAssertEqual(p.sent, [4242], "no second signal")
        XCTAssertTrue(runner.isBusy(p.key), "locked until dch exits")
        XCTAssertEqual(p.all, [], "no result before the exit")
        p.exit(1)
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(runner.isBusy(p.key))
        XCTAssertEqual(p.all.map(\.stopped), [true])
        XCTAssertEqual(p.all.last?.json.last { $0.isFinal }?.result, "interrupted")
    }

    // MARK: - #2813: what ended a cancelled job, and the results dch gave before its exit

    private static func line(_ name: String, _ result: String, _ reason: String = "", _ detail: String = "") -> String {
        #"{"name":"\#(name)","result":"\#(result)","reason":"\#(reason)","detail":"\#(detail)","session_id":"","agent":"claude"}"#
    }
    private static func master(_ name: String, _ result: String) -> String {
        #"{"name":"\#(name)","phase":"master","result":"\#(result)","reason":"","detail":"restarted on dch 1.294.0","session_id":""}"#
    }

    /// A finished job of `lines`; `cause` nil: nobody cancelled it.
    private func job(_ cause: DchCancelCause?, _ lines: [String] = [], status: Int32 = 1) -> DchActionResult {
        var r = AgentIsland.actionResult(status: status, output: Data(lines.joined(separator: "\n").utf8), stopped: cause != nil)
        r.cancelledBy = cause
        return r
    }
    private func ok(_ names: [String]) -> Data { DchFrame.encode(DchFrame.ok, json: ["names": names]) }
    private func resumeTally(_ r: DchActionResult) -> String {
        AgentIsland.tally(r, .resume, title: "Resume interrupted", empty: "nothing to resume")
    }

    private static let hour = DchCancelCause.ceiling(DchActionRunner.ceiling)
    private static let fourHours = DchCancelCause.ceiling(DchActionRunner.queuedCeiling)
    private static let quiet = DchCancelCause.silence(DchActionRunner.restartBound)

    /// The runner records each cause with the seconds that applied; a later cancel never replaces the first.
    func testTheRunnerRecordsWhatEndedTheJobAndTheFirstCauseStays() {
        func cause(_ p: Proc, _ why: String) -> DchCancelCause? {
            p.exit(1)
            XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success, why)
            XCTAssertEqual(p.sent.count, 1, "\(why): one SIGTERM")
            XCTAssertEqual(p.all.map(\.stopped), [true], why)
            return p.all.last?.cancelledBy
        }
        let quiet = Proc(), quietRunner = quiet.start(bound: bound)
        XCTAssertEqual(quiet.signalled.wait(timeout: .now() + 10), .success)
        quietRunner.cancel(quiet.key)
        XCTAssertEqual(cause(quiet, "silence, then asked"), .silence(bound))

        let long = Proc(), longRunner = long.start(bound: 60, ceiling: bound, queuedCeiling: 50)
        XCTAssertEqual(long.signalled.wait(timeout: .now() + 10), .success)
        longRunner.cancel(long.key)
        XCTAssertEqual(cause(long, "ceiling, then asked"), .ceiling(bound))

        let queued = Proc(), queuedRunner = queued.start(bound: 60, ceiling: bound, queuedCeiling: bound * 2)
        queued.phase("api", "queued")
        XCTAssertEqual(queued.signalled.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(queuedRunner.isBusy(queued.key))
        XCTAssertEqual(cause(queued, "the longer ceiling"), .ceiling(bound * 2))

        let asked = Proc(), askedRunner = asked.start(bound: bound, ceiling: bound * 1.5)
        askedRunner.cancel(asked.key)
        pastTheBound()
        XCTAssertEqual(cause(asked, "asked, then both limits"), .asked)
    }

    func testAJobNobodyCancelledHasNoCause() {
        let p = Proc(), runner = p.start(bound: 60)
        p.result("api", "ok")
        p.exit()
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(runner.isBusy(p.key))
        XCTAssertEqual(p.all.map(\.stopped), [false])
        XCTAssertTrue(p.all.last?.cancelledBy == nil)
    }

    /// Through the runner: a result before the ceiling and an interrupted one after its SIGTERM.
    func testAResultBeforeTheCeilingIsKept() throws {
        let p = Proc(), runner = p.start(bound: 60, ceiling: bound)
        p.result("api", "ok")
        XCTAssertEqual(p.signalled.wait(timeout: .now() + 10), .success)
        p.result("api-qa", "interrupted", "signal", "api-qa: interrupted")
        p.exit(1)
        XCTAssertEqual(p.done.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(runner.isBusy(p.key))
        let r = try XCTUnwrap(p.all.last)
        XCTAssertEqual(AgentIsland.rowText(r, name: "api", .restart), "Restarted")
        XCTAssertEqual(AgentIsland.rowText(r, name: "api-qa", .restart), "Restart cancelled after 0 h")
        XCTAssertEqual(AgentIsland.restartAllSummary(r), "Restart all cancelled after 0 h: 1 agent restarted")
    }

    /// Each cause's words, on a row, for all, and in the texts that only name the limit.
    func testEachCauseHasItsWords() {
        for (cause, words) in [(Self.quiet, "cancelled: no answer in 15m"), (Self.hour, "cancelled after 1 h"),
                               (Self.fourHours, "cancelled after 4 h"), (DchCancelCause.asked, "cancelled")] {
            let r = job(cause)
            XCTAssertEqual(AgentIsland.rowText(r, name: "api", .restart), "Restart \(words)")
            XCTAssertEqual(AgentIsland.restartAllSummary(r), "Restart all \(words)")
            XCTAssertEqual(AgentIsland.tally(r, .stop, title: "Stop all", empty: "nothing stopped"), "Stop all \(words)")
            XCTAssertEqual(AgentIsland.messageTally(r, names: ["api"]), "Message all \(words)")
            XCTAssertEqual(AgentIsland.killText(r), "End \(words)")
            XCTAssertEqual(AgentIsland.editFailure(r, name: "api", .pin), "Pin api \(words)")
            XCTAssertEqual(DchControlOps.answer(named: [("api", r)], .restart), DchControlOps.error("api: Restart \(words)"))
            XCTAssertEqual(DchControlOps.answer(all: [r], .restart), DchControlOps.error("Restart all \(words)"))
            XCTAssertEqual(DchControlOps.answer(cleared: [r]), DchControlOps.error("Clear unpinned \(words)"))
        }
        // Clear and Message all name the limit alone, results or not.
        let done = job(Self.hour, [Self.line("api", "ok")])
        XCTAssertEqual(DchControlOps.answer(cleared: [done]), DchControlOps.error("Clear unpinned cancelled after 1 h"))
        XCTAssertEqual(AgentIsland.messageTally(done, names: ["api"]), "Message all cancelled after 1 h")
    }

    /// One session: a result that is not "interrupted" is read as if nobody had cancelled the job, on the row and the phone.
    func testACancelledRowReadsTheResultDchGave() {
        let failed = Self.line("api", "failed", "not_idle", "api: NOT restarted")
        for lines in [[Self.line("api", "ok")], [failed], [Self.line("api", "skipped", "not_claude", "api: no claude")],
                      [Self.master("api", "ok"), Self.line("api", "ok")], [Self.master("api", "failed")]] {
            let cut = job(Self.hour, lines), whole = job(nil, lines)
            XCTAssertEqual(AgentIsland.rowText(cut, name: "api", .restart), AgentIsland.rowText(whole, name: "api", .restart), "\(lines)")
            XCTAssertEqual(DchControlOps.answer(named: [("api", cut)], .restart), DchControlOps.answer(named: [("api", whole)], .restart), "\(lines)")
        }
        XCTAssertEqual(DchControlOps.answer(named: [("api", job(Self.hour, [Self.line("api", "ok")]))], .restart), ok(["api"]))
        XCTAssertEqual(DchControlOps.answer(named: [("api", job(Self.hour, [failed]))], .restart), DchControlOps.error("api: NOT restarted"))
        // Interrupted, another session's result, a phase, or the master pass alone (its agent's result never came): cancelled, exit 0 too.
        for lines in [[Self.line("api", "interrupted", "signal", "api: interrupted")], [Self.line("api-qa", "ok")],
                      [#"{"name":"api","phase":"pausing"}"#], [Self.master("api", "ok")],
                      [Self.master("api", "ok"), Self.line("api", "interrupted", "signal")]] {
            let r = job(Self.hour, lines, status: 0)
            XCTAssertEqual(AgentIsland.rowText(r, name: "api", .restart), "Restart cancelled after 1 h", "\(lines)")
            XCTAssertEqual(DchControlOps.answer(named: [("api", r)], .restart), DchControlOps.error("api: Restart cancelled after 1 h"), "\(lines)")
        }
    }

    /// A revive its SIGTERM reached before Claude ran is "failed" with the reason "interrupted": cancelled, on the row and the
    /// phone. With its Claude back and only the resume message cut, it resumed.
    func testACancelledResumeReadsCancelledUnlessItsClaudeIsBack() {
        func revive(_ running: Bool?) -> DchActionResult {
            job(.silence(DchActionRunner.bound), [#"{"name":"api","as":"api","result":"failed","reason":"interrupted","detail":"revived as api in /Users/example/p, but claude was not started: a signal came first","session_id":"S""#
                + (running.map { ",\"running\":\($0)" } ?? "") + "}"])
        }
        for running in [nil, false] {
            XCTAssertEqual(AgentIsland.rowText(revive(running), name: "api", .resume), "Resume cancelled: no answer in 5m")
            XCTAssertEqual(DchControlOps.answer(named: [("api", revive(running))], .resume), DchControlOps.error("api: Resume cancelled: no answer in 5m"))
        }
        XCTAssertEqual(AgentIsland.rowText(revive(true), name: "api", .resume), "Resumed; the resume message wasn't sent")
        XCTAssertEqual(resumeTally(revive(true)), "Resume interrupted cancelled: no answer in 5m: 1 resumed (1 resume message not sent)")
    }

    /// A named request over several sessions is ok only when each one is.
    func testACancelledNamedRequestIsOkOnlyWhenEveryNameIs() {
        let r = job(Self.hour, [Self.line("api", "ok"), Self.line("api-qa", "interrupted", "signal")])
        XCTAssertEqual(DchControlOps.answer(named: [("api", r), ("api-qa", r)], .stop), DchControlOps.error("api-qa: Stop cancelled after 1 h"))
        let both = job(Self.hour, [Self.line("api", "ok"), Self.line("api-qa", "ok")])
        XCTAssertEqual(DchControlOps.answer(named: [("api", both), ("api-qa", both)], .stop), ok(["api", "api-qa"]))
    }

    /// Many sessions: the limit, then the counts of what arrived; the interrupted ones are no failures. The phone: an error.
    func testACancelledAllKeepsTheCounts() {
        let done = (0..<18).map { Self.line("api-\($0)", "ok") }
        let cut = ["x", "y"].map { Self.line($0, "interrupted", "signal", "\($0): interrupted") }
        let failed = Self.line("z", "failed", "not_idle", "z: NOT restarted")
        let r = job(Self.fourHours, done + cut)
        XCTAssertEqual(AgentIsland.restartAllSummary(r), "Restart all cancelled after 4 h: 18 agents restarted")
        XCTAssertEqual(DchControlOps.answer(all: [r], .restart), DchControlOps.error("Restart all cancelled after 4 h: 18 agents restarted"))
        XCTAssertEqual(AgentIsland.restartAllSummary(job(Self.fourHours, done + [failed])),
                       "Restart all cancelled after 4 h: 18 agents restarted, 1 failed")
        XCTAssertEqual(resumeTally(r), "Resume interrupted cancelled after 4 h: 18 resumed")
        XCTAssertEqual(resumeTally(job(Self.hour, [failed] + cut)), "Resume interrupted cancelled after 1 h: 1 failed")
        // A revive the signal reached before its Claude started is "failed" with the reason "interrupted".
        XCTAssertEqual(resumeTally(job(Self.hour, [Self.line("api", "ok"), Self.line("x", "failed", "interrupted")])),
                       "Resume interrupted cancelled after 1 h: 1 resumed")
        // Nothing to count: the limit alone, never "all agents current" or the exit code.
        for lines in [cut, [Self.line("api", "skipped", "current")]] {
            XCTAssertEqual(AgentIsland.restartAllSummary(job(Self.hour, lines)), "Restart all cancelled after 1 h")
        }
        XCTAssertEqual(resumeTally(job(Self.hour, cut)), "Resume interrupted cancelled after 1 h")
        // A session a Kill ended meanwhile counts as ended, its interrupted line included.
        var killed = r
        killed.killed = ["x"]
        XCTAssertEqual(AgentIsland.restartAllSummary(killed), "Restart all cancelled after 4 h: 18 agents restarted, 1 ended")
        // Two dirs, one of them cancelled: its limit, the results of both.
        XCTAssertEqual(DchControlOps.answer(all: [job(nil, [Self.line("web", "ok")], status: 0), job(Self.hour, [Self.line("api", "ok")] + cut)], .restart),
                       DchControlOps.error("Restart all cancelled after 1 h: 2 agents restarted"))
    }

    /// Not cancelled: interrupted sessions still count as failed, and the exit code still shows.
    func testTheTextsOfAJobNobodyCancelledStay() {
        let lines = [Self.line("api", "ok"), Self.line("x", "interrupted", "signal", "x: interrupted")]
        XCTAssertEqual(AgentIsland.restartAllSummary(job(nil, lines)), "1 agent restarted, 1 failed")
        XCTAssertEqual(resumeTally(job(nil, lines)), "1 resumed, 1 failed")
        XCTAssertEqual(AgentIsland.rowText(job(nil, lines), name: "x", .restart), "interrupted")
        XCTAssertEqual(AgentIsland.rowText(job(nil, [Self.master("api", "ok")], status: 0), name: "api", .restart), "Restarted")
        XCTAssertEqual(AgentIsland.restartAllSummary(job(nil)), "Restart all failed (exit 1)")
        XCTAssertEqual(AgentIsland.restartAllSummary(job(nil, status: 0)), "all agents current")
        XCTAssertEqual(DchControlOps.answer(named: [("api", job(nil, status: 0))], .restart), ok(["api"]))
    }

    /// A History row's pin over two records, cancelled after the first one's answer: not done.
    func testACancelledPinOfTwoRecordsIsDoneOnlyWithBothAnswers() {
        let targets = ["api.json", "api.1.json"], one = Self.line("api.json", "ok")
        func answer(_ r: DchActionResult) -> Data {
            DchControlOps.answer(named: [("api", DchControlOps.edited(r, targets, to: "api", .pin))], .pin)
        }
        XCTAssertEqual(answer(job(Self.hour, [one])), DchControlOps.error("api: Pin cancelled after 1 h"))
        XCTAssertEqual(answer(job(Self.hour, [one, Self.line("api.1.json", "ok")])), ok(["api"]))
        XCTAssertEqual(answer(job(nil, [one], status: 0)), ok(["api"]), "not cancelled: as before")
    }
}
