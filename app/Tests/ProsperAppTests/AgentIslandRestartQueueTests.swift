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
            say(raw: #"{"name":"\#(name)","result":"\#(result)","reason":"\#(reason)","detail":"\#(detail)","session_id":"","agent":"claude"}"# + "\n")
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
}
