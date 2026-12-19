import Foundation
import XCTest
import ProsperControl
import ProsperDCH
import ProsperEngine

/// #2743: the deadline both ports share (DCHControl.race) answers at its timeout without waiting for work stuck in one
/// blocking call, and the engine's cold run cancels its dch child with the deadline. No dch runs: the stuck work is a
/// semaphore on a detached thread, the dch a recorder child (and one /bin/sh the row starts and signals itself).
@MainActor
final class DCHControlDeadlineTests: XCTestCase {
    /// A blocking call the row ends: `block()` waits on the semaphore (at most `backstop` s, so a broken deadline fails
    /// the row by its assertion, never hangs it); `release()` ends it; `finished` once it returned.
    final class Stuck: @unchecked Sendable {
        private let lock = NSLock()
        private let sem = DispatchSemaphore(value: 0)
        private var ended = false
        let backstop: Double
        init(backstop: Double = 1.5) { self.backstop = backstop }
        func block() {
            _ = sem.wait(timeout: .now() + backstop)
            lock.withLock { ended = true }
        }
        func release() { sem.signal() }
        var finished: Bool { lock.withLock { ended } }
        /// Bounded wait (2 s) until the blocked call returned, so nothing outlives the row.
        func drained() async -> Bool {
            let end = Date().addingTimeInterval(2)
            while !finished, Date() < end { try? await Task.sleep(nanoseconds: 5_000_000) }
            return finished
        }
    }

    final class Pids: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [pid_t] = []
        func add(_ p: pid_t) { lock.withLock { all.append(p) } }
        var list: [pid_t] { lock.withLock { all } }
    }

    /// Red at base (the group awaited the work child after cancelAll: the reply came at the backstop, ~1.5 s): the
    /// deadline answers `late` at its timeout while the work is still blocked; the work ends later on its own.
    func testTheDeadlineRepliesWhileTheWorkIsStuck() async {
        let stuck = Stuck()
        let start = Date()
        var message: String?
        do {
            _ = try await DCHControl.deadline(0.05, "late") {
                await DCHControl.offMain { stuck.block(); return .success(.string("read")) }
            }
        } catch let e as ControlError { message = e.message } catch { XCTFail("\(error)") }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(message, "late")
        XCTAssertTrue(elapsed < 1.0, "the reply waited for the stuck work: \(elapsed) s")
        XCTAssertFalse(stuck.finished, "the reply came before the work returned")
        stuck.release()
        let drained = await stuck.drained()
        XCTAssertTrue(drained)
    }

    /// Work that answers first is the reply (the timer loses and never answers after it).
    func testWorkThatAnswersFirstIsTheReply() async throws {
        let r = try await DCHControl.deadline(5, "late") { .success(.string("read")) }
        XCTAssertEqual(r, .string("read"))
        let none = await DCHControl.race(5, sleep: { _ in try? await Task.sleep(nanoseconds: 5_000_000_000) }) { .failure(ControlError("no")) }
        guard case .failure(let e)? = none else { return XCTFail("the work's own answer: \(String(describing: none))") }
        XCTAssertEqual(e.message, "no")
    }

    /// Red without coldRun's cancel handler (no-child-cancel): the deadline's cancel reaches the run's child once, with
    /// the pid the run reported, so the engine's dch is signalled at the timeout, not left to remoteTimeout. The body
    /// stands in for XrayReader.run: it reports a pid, then blocks until the signal (the recorder) ends it.
    func testAnEngineRunCancelledByTheDeadlineSignalsItsChild() async {
        let stuck = Stuck(), sent = Pids()
        let child = XrayChild(signal: { p in sent.add(p); stuck.release() })
        let start = Date()
        var message: String?
        do {
            _ = try await DCHControl.deadline(0.05, "late") {
                let r = await DCHControl.cancellableRun(child) { c in
                    c.started(4242)
                    stuck.block()
                    c.reaped()
                    return (0, Data("screen".utf8))
                }
                return .success(.string(String(decoding: r.out, as: UTF8.self)))
            }
        } catch let e as ControlError { message = e.message } catch { XCTFail("\(error)") }
        XCTAssertEqual(message, "late")
        XCTAssertTrue(Date().timeIntervalSince(start) < 1.0)
        let drained = await stuck.drained()
        XCTAssertTrue(drained)
        XCTAssertEqual(sent.list, [4242], "the deadline's cancel signalled the run's child once")
    }

    /// XrayReader.run marks its child (`child:`): a child cancelled before the launch is signalled at the launch with
    /// the started pid. The process is a /bin/sh this row starts; the recorder SIGTERMs it, so the run ends at once.
    nonisolated func testAReaderRunSignalsItsCancelledChildAtTheLaunch() async {
        let sent = Pids()
        let child = XrayChild(signal: { p in sent.add(p); _ = Darwin.kill(p, SIGTERM) })
        child.cancel()
        let start = Date()
        let r = await Task.detached { XrayReader.run("/bin/sh", ["-c", "exec /bin/sleep 2"], dir: "/Users/example/dch", child: child) }.value
        XCTAssertEqual(sent.list.count, 1, "the run reported its pid to the child")
        XCTAssertTrue((sent.list.first ?? 0) > 0)
        XCTAssertNotEqual(r.status, 0)
        XCTAssertTrue(Date().timeIntervalSince(start) < 1.5, "the signal ended the run")
    }
}
