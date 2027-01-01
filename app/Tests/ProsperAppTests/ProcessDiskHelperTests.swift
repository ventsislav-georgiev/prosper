import Foundation
@testable import ProcessHelperAppSide
@testable import ProcessHelperCore
@testable import ProcessHelperService
@testable import ProsperApp
@testable import StatsCore
import XCTest

/// #3666: the app's end of the disk trace. The helper is made up; nothing is started and no trace is read.
@MainActor
final class ProcessDiskHelperTests: XCTestCase {
    /// Each call is answered with the next of `replies`; without one it waits for `reply`. The pauses end by hand.
    private final class Far: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [HelperCall] = [], _told: [DiskTraceEvent] = [], held: [HelperLine.Reply] = [], replies: [(HelperResult, Data?)] = [], _pauses = 0, going = 0, _lines = 0
        var calls: [HelperCall] { lock.withLock { _calls } }
        var told: [DiskTraceEvent] { lock.withLock { _told } }
        var pauses: Int { lock.withLock { _pauses } }
        var lines: Int { lock.withLock { _lines } }
        @Sendable func tell(_ event: DiskTraceEvent) { lock.withLock { _told.append(event) } }
        func will(_ result: HelperResult, _ data: Data? = nil) { lock.withLock { replies.append((result, data)) } }
        func reply(_ result: HelperResult, _ data: Data? = nil) {
            let reply = lock.withLock { held.isEmpty ? nil : held.removeFirst() }
            XCTAssertTrue(reply != nil, "a call is out")
            reply?(result.rawValue, data)
        }
        func go() { lock.withLock { going += 1 } }
        @Sendable func pause() async throws {
            lock.withLock { _pauses += 1 }
            while !lock.withLock({ if going > 0 { going -= 1; return true } else { return false } }) { try await Task.sleep(for: .milliseconds(2)) }
        }
        @Sendable func connect(_ lost: @escaping @Sendable () -> Void) -> HelperLine {
            lock.withLock { _lines += 1 }
            return HelperLine(send: { [self] call, reply in
                let next = lock.withLock { () -> (HelperResult, Data?)? in
                    _calls.append(call)
                    if call == .endDiskTrace { return (.done, HelperFrame.Writer(call.name.limits).data) }
                    if replies.isEmpty { held.append(reply); return nil }
                    return replies.removeFirst()
                }
                if let next { reply(next.0.rawValue, next.1) }
            }, info: { _ in }, setReads: { _, _, _ in }, close: {})
        }
    }

    private func answer(_ text: String = "", lost: UInt64 = 0, end: DiskTraceWhy? = nil) -> Data { DiskTraceAnswer.data(end: end, lost: lost, text: Array(text.utf8)) }
    private func source(_ far: Far, _ flag: ProcessHelperFlag? = nil) -> DiskTraceOfHelper {
        DiskTraceOfHelper(ProcessHelperClient(flag ?? raisedHelperFlag(), limit: 60, pause: 0, idle: 600, connect: far.connect), pause: far.pause)
    }

    func testWhatItTells() async {
        let far = Far(), source = source(far)
        far.will(.done, answer())
        far.will(.done, answer("one\ntwo\n", lost: 3))
        far.will(.tooEarly)
        far.will(.done, answer("three\n", end: .silent))
        source.start(far.tell)
        for n in 1...3 {
            await eventually("pause \(n)") { far.pauses == n }
            XCTAssertEqual(far.calls.count, n, "one question for each pause")
            far.go()
        }
        await eventually("the end") { far.told.last == .end(.ended) }
        XCTAssertEqual(far.told, [.bytes(Data("one\ntwo\n".utf8)), .lost(3), .bytes(Data("three\n".utf8)), .end(.ended)])
        source.stop()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(far.calls, [.diskTrace, .diskTrace, .diskTrace, .diskTrace], "it has ended: nothing is asked any more")
    }

    func testTheEnds() async {
        let cut = Data(answer("a\n").dropLast())
        for (result, data, end) in [(.busy, nil, .busy), (.done, answer(end: .busy), .busy), (.switchedOff, nil, .notAllowed), (.unknownCall, nil, .notAllowed), (.wrongUser, nil, .ended),
                                    (.unreadable, nil, .ended), (.done, cut, .ended), (.done, answer(end: .ended), .ended)] as [(HelperResult, Data?, DiskTraceEnd)] {
            let far = Far(), source = source(far)
            far.will(result, data)
            source.start(far.tell)
            await eventually("\(result)") { !far.told.isEmpty }
            XCTAssertEqual(far.told, [.end(end)], "\(result)")
            XCTAssertEqual(far.pauses, 0)
        }
        let far = Far(), source = source(far, ProcessHelperFlag())
        source.start(far.tell)
        await eventually("off") { !far.told.isEmpty }
        XCTAssertEqual(far.told, [.end(.notAllowed)])
        XCTAssertEqual(far.lines, 0, "no connection is made")
    }

    /// The tab is hidden while a question is out, and shown again at once.
    func testAfterStopNothingIsTold() async {
        let far = Far(), source = source(far), second = Far()
        source.start(far.tell)
        await eventually("a question") { far.calls.count == 1 }
        source.stop()
        source.start(second.tell)
        XCTAssertEqual(far.calls, [.diskTrace], "the next ones wait")
        far.reply(.done, answer("late\n", lost: 1))
        await eventually("the second run") { far.calls.count == 3 }
        XCTAssertEqual(far.calls, [.diskTrace, .endDiskTrace, .diskTrace], "the old run is ended first")
        far.reply(.done, answer("new\n"))
        await eventually("its line") { second.told == [.bytes(Data("new\n".utf8))] }
        XCTAssertEqual(far.told, [])
        source.stop()
        await eventually("the end") { far.calls.count == 4 }
        XCTAssertEqual(far.calls.last, .endDiskTrace, "a pause is no reason to wait")
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(far.calls.count, 4)
        XCTAssertEqual(second.told.count, 1, "its own end is no news")
    }

    /// The line that will turn the tab on, as the report has it.
    func testTheFeedOfTheAppFits() {
        let make: @MainActor () -> ProcessDiskLive.Feed = { (DiskTraceOfHelper(ProcessInspectorWindow.shared.details.allFacts.client), DiskThreads.live) }
        _ = make
        XCTAssertTrue(ProcessDiskLive.feedOfApp == nil, "only after a person tried it as root")
    }

    // MARK: whose a thread is

    func testThreadsAreGivenToTheProgramThatHasThemNow() {
        func program(_ pid: pid_t, _ start: Int) -> FlowProgram { FlowProgram(id: ProcessIdentity(pid: pid, startSeconds: start, startMicroseconds: 0), name: "p\(pid)") }
        var asked: [pid_t: Int] = [:]
        let read = ThreadOwners.read([1, 2, 3, 4], threads: { [1: [11, 12], 2: [21], 3: [31]][$0] }) { pid in
            asked[pid, default: 0] += 1
            return pid == 2 ? program(2, asked[2] ?? 0) : pid == 4 ? nil : program(pid, 7)        // 2 becomes another one meanwhile
        }
        XCTAssertEqual(read?.owners, [11: program(1, 7).id, 12: program(1, 7).id, 31: program(3, 7).id])
        XCTAssertEqual(read.map { Set($0.programs.keys) }, [program(1, 7).id, program(3, 7).id])
        XCTAssertTrue(ThreadOwners.read([], threads: { _ in [] }, program: { _ in nil }) == nil)
    }

    func testThisThreadIsOurs() async {
        let (number, read) = await Task.detached { () -> (UInt64, DiskThreads?) in
            var number: UInt64 = 0
            pthread_threadid_np(nil, &number)
            return (number, DiskThreads.live())
        }.value
        XCTAssertEqual(read?.owners[number]?.pid, getpid())
        XCTAssertTrue(read?.owners[number].flatMap { read?.programs[$0] } != nil)
    }

    // MARK: D7: what the person is told

    func testTheSameWordsWhereverItIsTurnedOn() {
        let words = "These facts include the files that are read and written by programs."
        XCTAssertTrue(ReadsRight.prompt.hasSuffix(" " + words), "macOS' question")
        XCTAssertEqual(ProcessHelperSwitch.about.filter { $0.contains(words) }.count, 1, "the panel")
    }
}
