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
    private func source(_ far: Far, _ flag: ProcessHelperFlag? = nil, now: @escaping @Sendable () -> Double = { 0 }) -> DiskTraceOfHelper {
        DiskTraceOfHelper(ProcessHelperClient(flag ?? raisedHelperFlag(), limit: 60, pause: 0, idle: 600, connect: far.connect), pause: far.pause, now: now)
    }
    /// As the helper writes them.
    private func answer(of entries: [Data], isCut: Bool = false) -> Data {
        var frame = HelperFrame.Writer(HelperCall.Name.threadOwners.limits)
        for entry in entries { _ = entry.withUnsafeBytes { frame.add($0) } }
        if isCut { frame.cut() }
        return frame.data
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

    /// #3676: only between a first answer and the stop, and once a second.
    func testWhenItAsksWhoseTheThreadsAre() async {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var _time = 10.0
            var time: Double { get { lock.withLock { _time } } set { lock.withLock { _time = newValue } } }
        }
        let far = Far(), clock = Clock(), source = source(far, now: { clock.time })
        func ask() async -> OtherThreads? { await source.others() }
        func asked() -> Int { far.calls.filter { $0 == .threadOwners }.count }
        var told = await ask()
        XCTAssertTrue(told == nil && far.calls.isEmpty, "no run")
        far.will(.done, answer())
        source.start(far.tell)
        await eventually("a run") { far.pauses == 1 }
        far.will(.done, answer(of: [otherThreadsEntry(70, threads: [5])], isCut: true))
        told = await ask()
        XCTAssertEqual(told?.isCut, true)
        XCTAssertEqual(told?.has(5), true)
        for (time, count) in [(10.9, 1), (11.0, 2), (11.5, 2), (3.0, 3)] {
            clock.time = time
            if asked() < count { far.will(.tooEarly) }
            told = await ask()
            XCTAssertTrue(told == nil, "\(time)")
            XCTAssertEqual(asked(), count, "\(time)")
        }
        // The tab is hidden while the question is out.
        clock.time = 20
        let late = Task { await source.others() != nil }
        await eventually("it is out") { asked() == 4 }
        source.stop()
        far.reply(.done, answer(of: [otherThreadsEntry(70, threads: [5])]))
        let isTold = await late.value
        XCTAssertFalse(isTold, "nobody looks any more")
        clock.time = 30
        told = await ask()
        XCTAssertTrue(told == nil)
        XCTAssertEqual(asked(), 4, "hidden: nothing is asked")
    }

    /// The line that turns the tab on.
    func testTheFeedOfTheAppFits() {
        let make: @MainActor () -> ProcessDiskLive.Feed = { (DiskTraceOfHelper(ProcessInspectorWindow.shared.details.allFacts.client), DiskThreads.live) }
        _ = make
        XCTAssertTrue(ProcessDiskLive.feedOfApp != nil, "the app has the tab")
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

    /// Every byte of an answer may be wrong.
    func testWhatCountsOfAnAnswer() {
        let good = otherThreadsEntry(70, threads: [5, 6, 8]), second = otherThreadsEntry(71, threads: [8, 9]), id = ProcessIdentity(pid: 70, startSeconds: 10, startMicroseconds: 3)
        let all = OtherThreads([good, second], isCut: false, live: otherThreadsLive)
        XCTAssertEqual([5, 6, 8, 9, 10].map { all.owner(of: $0)?.pid }, [70, 70, nil, 71, nil], "8 has two owners")
        XCTAssertEqual(all.owner(of: 5), id)
        var wrong = [Data(), good.prefix(31), good + [0], otherThreadsEntry(1, threads: [5]), otherThreadsEntry(-4, threads: [5]), otherThreadsEntry(70, unique: 0, threads: [5])]
        wrong += [otherThreadsEntry(70, start: .max, threads: [5]), otherThreadsEntry(70, more: 1 << 40, threads: [5])]
        for (n, entry) in wrong.enumerated() { XCTAssertFalse(OtherThreads([entry], isCut: false, live: otherThreadsLive).has(5), "\(n)") }
        // The pid is another one's by now, or the program has become another one; or it has ended.
        for now in [ProcessHelperProgram(pid: 70, uniqueID: 71, pidVersion: 1), .init(pid: 70, uniqueID: 70, pidVersion: 2), nil] {
            XCTAssertTrue(OtherThreads([good], isCut: false, live: { _ in now }).owner(of: 5) == nil)
        }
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

/// #3676: an entry of `threadOwners` as the helper writes it. The unique id of a made-up program is its pid, its version 1.
func otherThreadsEntry(_ pid: Int32, unique: UInt64? = nil, start: UInt64 = 10, more: UInt64 = 3, threads: [UInt64]) -> Data {
    var data = Data()
    withUnsafeBytes(of: pid) { data.append(contentsOf: $0) }
    withUnsafeBytes(of: Int32(1)) { data.append(contentsOf: $0) }
    for number in [unique ?? UInt64(max(pid, 9)), start, more] + threads { withUnsafeBytes(of: number) { data.append(contentsOf: $0) } }
    return data
}
/// Every made-up program is still there.
@Sendable func otherThreadsLive(_ pid: Int32) -> ProcessHelperProgram? { ProcessHelperProgram(pid: pid, uniqueID: UInt64(pid), pidVersion: 1) }
