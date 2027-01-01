import Darwin
import Foundation
@testable import ProcessHelperCore
@testable import ProcessHelperService
import Security
import XCTest

/// #3666: the run of the disk trace in the helper. NEVER Apple's tool: a made-up one, or a small program that the row itself starts.
/// The owner of the trace, the time and mostly the signals are made up too.
final class ProcessHelperDiskTraceTests: XCTestCase {
    private static let second: UInt64 = 1_000_000_000

    /// The Mac and its tool. Everything only under the lock.
    private final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var clock: UInt64 = 5_000 * ProcessHelperDiskTraceTests.second, user: uid_t? = 501, setting = HelperSwitch.on(user: 501)
        private var lines: [String] = [], ends: [HelperLogLine.End] = []
        private var owners: [DiskTraceOwner] = [.nobody], spawned = 0, pieces: [Data] = [], isGone = false, sent: [Int32] = [], obeyed: Set<Int32> = [SIGINT, SIGKILL], closed = 0
        private var held: DispatchSemaphore?, spawnFails: Int32 = 0, real: (path: String, arguments: [String])?, realPid: Int32 = 0

        func with<T>(_ body: () -> T) -> T { lock.withLock(body) }
        func set(user: uid_t?) { with { self.user = user } }
        func set(_ setting: HelperSwitch) { with { self.setting = setting } }
        func pass(_ seconds: Double) { with { clock += UInt64(seconds * 1e9) } }
        /// The last one stays.
        func set(owners: [DiskTraceOwner]) { with { self.owners = owners } }
        func say(_ text: String) { with { pieces.append(Data(text.utf8)) } }
        /// The thread of the run has read all of it, so it counts its seconds from before the next `pass`.
        var isHeard: Bool { with { pieces.isEmpty } }
        /// The tool ends by itself, after what it has said.
        func leave() { with { isGone = true } }
        /// Which signals it ends by.
        func set(obeys: Set<Int32>) { with { obeyed = obeys } }
        func failToSpawn(_ errno: Int32) { with { spawnFails = errno } }
        func holdSpawn() -> DispatchSemaphore { let gate = DispatchSemaphore(value: 0); with { held = gate }; return gate }
        /// A true child in place of the made-up one, started as the tool is.
        func use(_ path: String, _ arguments: [String]) { with { real = (path, arguments) } }
        var starts: Int { with { spawned } }
        var signals: [Int32] { with { sent } }
        var closes: Int { with { closed } }
        var pid: Int32 { with { realPid } }
        var log: [String] { with { lines } }
        var ended: [HelperLogLine.End] { with { ends } }
        var now: UInt64 { with { clock } }
        func note(_ line: HelperLogLine) { with { lines.append(line.text) } }

        var disk: DiskTraceOutside {
            DiskTraceOutside(spawn: { [self] in
                let (gate, failure, real) = with { spawned += 1; (isGone, pieces) = (false, []); return (held, spawnFails, self.real) }
                if let gate { _ = gate.wait(timeout: .now() + 20) }
                if failure != 0 { return (nil, failure) }
                if let real {
                    let (child, failure) = DiskTraceOutside.start(real.path, real.arguments)
                    with { realPid = child?.pid ?? 0 }
                    return (child, failure)
                }
                return (DiskTraceChild(pid: 4_242, read: { [self] room, wait in
                    let piece = with { () -> Data? in
                        guard var first = pieces.first else { return nil }
                        let count = min(first.count, room.count)
                        first.copyBytes(to: room, count: count)
                        first = Data(first.dropFirst(count))
                        if first.isEmpty { pieces.removeFirst() } else { pieces[0] = first }
                        return Data(count: count)
                    }
                    if piece == nil, wait > 0 { usleep(1_000) }
                    return piece?.count ?? (with { isGone && pieces.isEmpty } ? -1 : 0)     // a pipe ends after its last byte
                }, hasEnded: { [self] in with { isGone && pieces.isEmpty } }, close: { [self] in with { closed += 1 } }), 0)
            }, owner: { [self] in with { owners.count > 1 ? owners.removeFirst() : owners[0] } }, signal: { [self] pid, signal in
                let (real, isReal) = with { sent.append(signal); if self.real == nil, obeyed.contains(signal) { isGone = true }; return (realPid, self.real != nil) }
                XCTAssertEqual(pid, isReal ? real : 4_242, "only to its own child")
                if isReal, pid == real, pid > 1 { kill(pid, signal) }
            })
        }

        var outside: ProcessHelperOutside {
            ProcessHelperOutside(
                now: { self.now }, userAtScreen: { self.with { self.user } }, reads: { self.with { self.setting } },
                save: { setting in self.with { self.setting = setting }; return 0 },
                right: ReadsRightOutside(set: { _, _ in -1 }, get: { _ in nil }, ask: { _, _, _ in -1 }, remove: { _ in 0 }), acting: .untouched,
                look: { _ in .none }, read: { _, _ in HelperReading(result: .done, data: Data([1])) }, disk: self.disk,
                log: { self.note($0) }, end: { why in self.with { self.ends.append(why) } })
        }
    }

    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(HelperResult?, Data?)] = []
        func take(_ result: Int32, _ data: Data?) { lock.withLock { all.append((HelperResult(rawValue: result), data)) } }
        var last: (result: HelperResult?, data: Data?)? { lock.withLock { all.last } }
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ until: () -> Bool) {
        let end = Date() + 30
        while !until() {
            guard Date() < end else { return XCTFail("not in time: \(what)", file: file, line: line) }
            usleep(2_000)
        }
    }
    private func trace(_ mac: Mac) -> DiskTrace { DiskTrace(mac.disk, now: { mac.now }, log: { mac.note($0) }) }
    private func answer(_ data: Data?) -> DiskTraceAnswer? { data.flatMap { HelperFrame.read($0, HelperCall.Name.diskTrace.limits) }?.disk }
    private func text(_ answer: DiskTraceAnswer?) -> String { String(decoding: answer?.text ?? Data("no answer".utf8), as: UTF8.self) }
    private func ask(_ trace: DiskTrace, _ id: UInt64 = 1) -> (result: HelperResult, answer: DiskTraceAnswer?) {
        let reading = trace.ask(id, user: 501) {}
        return (reading.result, answer(reading.data))
    }
    private func ask(_ server: ProcessHelperServer, _ call: HelperCall, _ id: UInt64) -> (result: HelperResult?, answer: DiskTraceAnswer?) {
        let answers = Answers()
        server.ask(call, from: id, answers.take)
        wait("an answer") { answers.last != nil }
        return (answers.last?.result, answer(answers.last?.data))
    }

    // MARK: D1: what is started, and how

    func testTheToolAndItsWords() throws {
        XCTAssertEqual(DiskTraceOutside.path, "/usr/bin/fs_usage")
        XCTAssertEqual(DiskTraceOutside.arguments, ["-e", "-w", "-f", "diskio"])
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ProcessHelperService")
        let daemon = try String(contentsOf: dir.appendingPathComponent("ProcessHelperDaemon.swift"), encoding: .utf8)
        XCTAssertEqual(daemon.components(separatedBy: "disk: .live,").count, 2, "the program has the true one")
        let run = try String(contentsOf: dir.appendingPathComponent("DiskTraceRun.swift"), encoding: .utf8)
        XCTAssertEqual(run.components(separatedBy: "start(path, arguments)").count, 2, "one place starts it, with nothing of a caller")
    }

    /// Reads a child of this row to its end.
    private func all(_ path: String, _ arguments: [String]) throws -> String {
        let (child, failure) = DiskTraceOutside.start(path, arguments), room = UnsafeMutableRawBufferPointer.allocate(byteCount: 4_096, alignment: 1)
        defer { room.deallocate() }
        let it = try XCTUnwrap(child, "errno \(failure)")
        var text = Data(), isOver = false
        wait("its end") {
            let count = it.read(room, 50)
            if count > 0 { text.append(contentsOf: room[..<count]) }
            isOver = isOver || it.hasEnded()
            return isOver && count <= 0
        }
        it.close()
        XCTAssertEqual(waitpid(it.pid, nil, WNOHANG), -1, "it was waited for")
        return String(decoding: text, as: UTF8.self)
    }

    func testAChildGetsNothingOfOurs() throws {
        XCTAssertEqual(try all("/usr/bin/env", []), "", "no environment")
        let file = open("/dev/null", O_RDONLY), high = fcntl(file, F_DUPFD, 200)
        defer { close(file); close(high) }
        XCTAssertGreaterThanOrEqual(high, 200)
        XCTAssertEqual(fcntl(high, F_GETFD) & FD_CLOEXEC, 0, "control: a usual child would have it")
        let open = Set(try all("/bin/ls", ["/dev/fd"]).split(separator: "\n").compactMap { Int32($0) })
        XCTAssertTrue(open.isSuperset(of: [0, 1, 2]), "control: \(open)")
        XCTAssertFalse(open.contains(high), "\(open)")
        XCTAssertLessThanOrEqual(open.count, 5, "its own three, and the folder it reads: \(open)")
        // A shell cannot take back what it was told to ignore: it would live on and say so.
        let before = signal(SIGPIPE, SIG_IGN)
        defer { signal(SIGPIPE, before) }
        XCTAssertEqual(try all("/bin/sh", ["-c", "echo a; kill -PIPE $$; echo b"]), "a\n", "signals as macOS has them")
        XCTAssertTrue(DiskTraceOutside.start("/usr/bin/there is no such tool", []).child == nil)
    }

    // MARK: D3: whose the trace is

    func testItTakesTheTraceFromNobodyButTheBackground() {
        let there = ProcessRef.Look.found(ProcessRef(pid: 9, uniqueID: 1, pidVersion: 1))
        XCTAssertEqual([(0, 0), (0, 9), (9, 9), (9, 8), (9, 0), (-1, -1), (-1, 0)].map { DiskTraceOwner(owning: $0.0, background: $0.1, look: { _ in there }) },
                       [.nobody, .nobody, .background(9), .other(9), .other(9), .other(-1), .other(-1)])
        XCTAssertEqual([.none, .unreadable].map { look in DiskTraceOwner(owning: 9, background: 8, look: { _ in look }) }, [.gone(9), .other(9)], "a dead one keeps nobody out")
        XCTAssertEqual(DiskTraceOwner(owning: -1, background: 8, look: { _ in .none }), .other(-1))
        for (owner, result) in [(.nobody, .done), (.gone(9), .done), (.background(9), .done), (.other(9), .busy), (.unknown(errno: 1), .unreadable)] as [(DiskTraceOwner, HelperResult)] {
            let mac = Mac(), trace = trace(mac)
            mac.set(owners: [owner])
            XCTAssertEqual(ask(trace).result, result, "\(owner)")
            XCTAssertEqual(mac.starts, result == .done ? 1 : 0, "\(owner)")
            XCTAssertEqual(trace.user, result == .done ? 501 : nil)
            XCTAssertEqual(mac.log, result == .done ? ["disk trace start uid=501"] : [])
            trace.end(nil, .asked)
            wait("its end") { trace.user == nil }
        }
        let mac = Mac(), trace = trace(mac)
        mac.failToSpawn(EPERM)
        XCTAssertEqual(trace.ask(1, user: 501) {}, HelperReading(result: .unreadable, errno: EPERM))
        XCTAssertTrue(trace.user == nil, "and the next question may try again")
    }

    // MARK: D4: the text

    private func add(_ text: inout DiskTraceText, _ bytes: [UInt8]) { bytes.withUnsafeBytes { text.add($0) } }

    func testLinesCutAtAnyByte() {
        let whole = Array("a b\nc\u{e9} \u{2028}x\r\n\nlast one\nhalf".utf8)
        for cut in 1...whole.count {
            var text = DiskTraceText(), got: [UInt8] = []
            for at in stride(from: 0, to: whole.count, by: cut) {
                add(&text, Array(whole[at..<min(at + cut, whole.count)]))
                let now = text.take()
                XCTAssertTrue(now.text.last.map { $0 == 10 } ?? true, "whole lines only")
                XCTAssertEqual(now.lost, 0)
                got += now.text
            }
            XCTAssertEqual(got, Array(whole.dropLast(4)), "\(cut)")
            XCTAssertEqual(text.lines, 4)
            text.finish()
            XCTAssertTrue(text.take() == ([], 1), "half a line is none, and counted")
        }
    }

    func testALineThatIsTooLongIsLeftOut() {
        let most = [UInt8](repeating: 65, count: 64 << 10)
        for cut in [1_000, 64 << 10, 1 << 20] {
            var text = DiskTraceText()
            let all = most + [10] + most + [66, 10] + [67, 10] + most + most + most + [10, 68, 10]
            for at in stride(from: 0, to: all.count, by: cut) {
                add(&text, Array(all[at..<min(at + cut, all.count)]))
                XCTAssertLessThanOrEqual(text.size, 2 * most.count + 8, "nothing of a long one is kept")
            }
            let (got, lost) = text.take()
            XCTAssertEqual(got.count, most.count + 1 + 4, "\(cut)")
            XCTAssertEqual(Array(got.suffix(5)), [10, 67, 10, 68, 10])
            XCTAssertEqual(lost, 2)
        }
    }

    func testTheCapAndWhatFitsIntoAnAnswer() {
        var text = DiskTraceText()
        let line = [UInt8](repeating: 65, count: 1_023) + [10], piece = Array(repeatElement(line, count: 64).joined())
        for _ in 0..<80 { add(&text, piece) }          // 5 MB
        XCTAssertLessThanOrEqual(text.size, 4 << 20)
        let (got, lost) = text.take()
        XCTAssertEqual(got.count, 4 << 20)
        XCTAssertEqual(lost, 1_024)
        XCTAssertEqual(text.lines + text.allLost, 80 * 64)
        XCTAssertEqual(text.bytes, 5 << 20)
        XCTAssertEqual(answer(DiskTraceAnswer.data(end: .ended, lost: lost, text: got))?.text.count, 4 << 20, "the fullest answer is not cut")
        add(&text, line)
        XCTAssertTrue(text.take() == (line, 0), "there is room again")
    }

    func testACutAnswerIsNone() {
        let whole = DiskTraceAnswer.data(end: .busy, lost: 7, text: Array("a\nb\n".utf8)), read = answer(whole)
        XCTAssertEqual([read?.end == .busy, read?.lost == 7, read?.text == Data("a\nb\n".utf8)], [true, true, true])
        XCTAssertNil(answer(DiskTraceAnswer.data(end: nil, lost: 0, text: []))?.end)
        XCTAssertTrue(answer(DiskTraceAnswer.data(end: nil, lost: 0, text: [])) != nil, "nothing new is an answer")
        for count in 0..<whole.count { XCTAssertTrue(answer(whole.prefix(count)) == nil, "\(count)") }
        XCTAssertTrue(answer(DiskTraceAnswer.data(end: nil, lost: 0, text: Array("a\nb".utf8))) == nil, "half a line")
        func frame(_ entries: [[UInt8]], isCut: Bool = false) -> DiskTraceAnswer? { HelperFrame.Answer(entries: entries.map { Data($0) }, isCut: isCut).disk }
        let head = [UInt8](repeating: 0, count: 16)
        XCTAssertTrue(frame([head, []]) != nil, "control")
        for (name, wrong) in [("cut", frame([head, []], isCut: true)), ("one", frame([head])), ("three", frame([head, [], []])), ("short", frame([Array(head.dropLast()), []])),
                              ("end", frame([[9] + head.dropFirst(), []])), ("large end", frame([[1, 0, 0, 0, 1] + head.dropFirst(5), []]))] { XCTAssertTrue(wrong == nil, name) }
        let tooMuch = DiskTraceAnswer.data(end: nil, lost: 0, text: [UInt8](repeating: 10, count: 4 << 20 + 1))
        XCTAssertTrue(answer(tooMuch) == nil, "cut by its maker")
    }

    // MARK: D2: how long it goes on

    func testWhatHasGatheredComesWithTheNextQuestion() {
        let mac = Mac(), trace = trace(mac)
        XCTAssertEqual(text(ask(trace).answer), "", "it has only begun")
        mac.say("one\ntw")
        mac.say("o\nthr")
        var got = ""
        wait("two lines") { got += text(ask(trace).answer); return got == "one\ntwo\n" }
        XCTAssertEqual(mac.starts, 1)
        XCTAssertEqual(ask(trace, 2).result, .busy, "one run in the whole helper")
        XCTAssertEqual(mac.signals, [])
        trace.end(2, .asked)
        XCTAssertEqual(trace.user, 501, "another connection ends nothing")
        trace.end(1, .asked)
        wait("its end") { trace.user == nil }
        XCTAssertEqual(mac.signals, [SIGINT])
        XCTAssertEqual(mac.closes, 1)
        XCTAssertEqual(mac.log.last, "disk trace end asked lines=2 bytes=11 lost=0 held=0")
        XCTAssertEqual(ask(trace, 2).result, .done, "its turn now")
        XCTAssertEqual(mac.starts, 2)
        trace.end(2, .asked)
        wait("its end") { trace.user == nil }
    }

    func testWithoutAQuestionItEnds() {
        let mac = Mac(), trace = trace(mac)
        mac.set(obeys: [SIGKILL])
        _ = ask(trace)
        for _ in 0..<3 {
            mac.pass(14.9)
            XCTAssertTrue(ask(trace).answer.map { $0.end == nil } ?? false)
        }
        usleep(50_000)
        XCTAssertEqual(mac.signals, [], "a question each 15 s is enough")
        mac.pass(15)
        wait("the first signal") { mac.signals == [SIGINT] }
        XCTAssertEqual(text(ask(trace).answer), "", "it is ending: no new one yet")
        mac.pass(1.9)
        usleep(50_000)
        XCTAssertEqual(mac.signals, [SIGINT], "it has two seconds")
        mac.pass(0.1)
        wait("the second signal") { mac.signals == [SIGINT, SIGKILL] }
        wait("its end") { trace.user == nil }
        XCTAssertEqual(mac.signals, [SIGINT, SIGKILL], "each once")
        XCTAssertEqual(ask(trace).answer?.end, .silent, "told once")
        XCTAssertEqual(mac.starts, 1)
        XCTAssertTrue(ask(trace).answer.map { $0.end == nil } ?? false)
        XCTAssertEqual(mac.starts, 2, "then a new one")
        trace.end(1, .left)
        mac.pass(2)
        wait("the signal") { mac.signals.count >= 3 }
        mac.pass(2)
        wait("its end") { trace.user == nil }
    }

    /// Not even by the last signal: nobody waits for that for ever.
    func testOneThatNeverEnds() {
        let mac = Mac(), trace = trace(mac)
        mac.set(obeys: [])
        _ = ask(trace)
        trace.end(1, .asked)
        XCTAssertEqual(ask(trace).result, .done)
        XCTAssertEqual(ask(trace, 2).result, .done, "soon")
        mac.pass(5)
        XCTAssertEqual(ask(trace).result, .busy)
        XCTAssertEqual(mac.starts, 1)
        mac.leave()
        wait("its end") { trace.user == nil }
    }

    func testOneThatEndsByItself() {
        for (after, why, held) in [(.nobody, .ended, 0), (.background(9), .ended, 0), (.other(9), .busy, 0), (.other(4_242), .ended, 1)] as [(DiskTraceOwner, DiskTraceWhy, Int)] {
            let mac = Mac(), trace = trace(mac)
            mac.set(owners: [.nobody, after])
            _ = ask(trace)
            mac.say("last\nhalf")
            mac.leave()
            wait("its end") { trace.user == nil }
            let last = ask(trace).answer
            XCTAssertEqual(text(last), "last\n")
            XCTAssertEqual(last?.end, why)
            XCTAssertEqual(last?.lost, 1)
            XCTAssertEqual(mac.log.last, "disk trace end \(why) lines=1 bytes=9 lost=1 held=\(held)")
        }
    }

    // MARK: through the server

    private func server(_ mac: Mac) -> ProcessHelperServer { ProcessHelperServer(mac.outside, ours: 9, idleTime: .seconds(60), endTime: .seconds(20)) }

    func testWhatEndsARun() {
        typealias End = (name: String, why: String, run: (Mac, ProcessHelperServer, UInt64) -> Void)
        let all: [End] = [
            ("the tab", "asked", { _, server, id in XCTAssertEqual(self.ask(server, .endDiskTrace, id).result, .done) }),
            ("the connection", "left", { _, server, id in server.disconnect(id) }),
            ("the switch", "switchedOff", { _, server, id in server.setReads(false, HelperForm(0, 0, 0, 0), from: id) { _ in } }),
            ("the switch, by another hand", "switchedOff", { mac, _, _ in mac.set(.off); mac.pass(1) }),
            ("another person", "otherPerson", { mac, _, _ in mac.set(user: 502); mac.pass(1) }),
            ("nobody", "otherPerson", { mac, _, _ in mac.set(user: nil); mac.pass(1) }),
            ("the helper", "left", { _, server, _ in server.stop() }),
        ]
        for (name, why, end) in all {
            let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
            XCTAssertEqual(ask(server, .diskTrace, id).result, .done, name)
            mac.say("a\n")
            wait("\(name): its thread") { mac.isHeard }
            end(mac, server, id)
            wait("\(name): its end") { mac.log.last?.hasPrefix("disk trace end \(why) ") == true }
            XCTAssertEqual(mac.signals, [SIGINT], name)
            XCTAssertEqual(mac.starts, 1, name)
        }
    }

    func testAConnectionThatComesBackBeginsAnew() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        XCTAssertEqual(ask(server, .diskTrace, id).result, .done)
        XCTAssertEqual(ask(server, .diskTrace, id).result, .tooEarly, "half a second between two")
        mac.pass(0.5)
        XCTAssertEqual(ask(server, .endDiskTrace, id).result, .done)
        XCTAssertEqual(ask(server, .endDiskTrace, id).result, .done, "twice does no harm")
        wait("its end") { mac.log.count == 2 }
        let again = ask(server, .diskTrace, id)
        XCTAssertEqual(again.result, .done)
        XCTAssertTrue(again.answer.map { $0.end == nil } ?? false, "the end that was asked for is no news")
        XCTAssertEqual(mac.starts, 2)
        let other = server.connect(user: 501) ?? 0
        mac.pass(0.5)
        XCTAssertEqual(ask(server, .diskTrace, other).result, .busy)
        server.disconnect(id)
        wait("its end") { mac.log.count == 4 }
        mac.pass(0.5)
        XCTAssertEqual(ask(server, .diskTrace, other).result, .done)
        server.disconnect(other)
        wait("its end") { mac.log.count == 6 }
        XCTAssertTrue(mac.log.allSatisfy { $0.wholeMatch(of: /disk trace (start uid=\d+|end \w+ lines=\d+ bytes=\d+ lost=\d+ held=[01])/) != nil }, "\(mac.log)")
    }

    /// The helper does not go before its child has.
    func testTheHelperWaitsForItsChild() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0
        mac.set(obeys: [SIGKILL])
        XCTAssertEqual(ask(server, .diskTrace, id).result, .done)
        server.stop()
        wait("the first signal") { mac.signals == [SIGINT] }
        usleep(200_000)
        XCTAssertEqual(mac.ended, [])
        mac.pass(2)
        wait("its end") { !mac.ended.isEmpty }
        XCTAssertEqual(mac.signals, [SIGINT, SIGKILL])
    }

    /// Neither the start of a child nor a child that hangs holds the gate; and who leaves while it starts has no run afterwards.
    func testAStartThatHangsHoldsNobody() {
        let mac = Mac(), server = server(mac), id = server.connect(user: 501) ?? 0, other = server.connect(user: 501) ?? 0, gate = mac.holdSpawn()
        server.ask(.diskTrace, from: id) { _, _ in }
        wait("it starts") { mac.starts == 1 }
        XCTAssertEqual(ask(server, .whoHasFile(device: 1, inode: 1), other).result, .done)
        mac.pass(0.5)
        XCTAssertEqual(ask(server, .diskTrace, other).result, .busy)
        server.disconnect(id)
        XCTAssertEqual(ask(server, .whoHasFile(device: 1, inode: 1), other).result, .done)
        gate.signal()
        wait("its end") { mac.log.last?.hasPrefix("disk trace end left ") == true }
        XCTAssertEqual(mac.signals, [SIGINT])
    }

    // MARK: one true child

    private func isGone(_ pid: Int32) -> Bool { pid > 1 && waitpid(pid, nil, WNOHANG) == -1 && errno == ECHILD }

    func testATrueChildAndItsLines() {
        let mac = Mac(), trace = trace(mac)
        mac.use("/bin/sh", ["-c", #"printf 'one\ntw'; printf 'o /a name\nwith a break.11\nha'; printf lf; exit 3"#])
        _ = ask(trace)
        wait("its end") { trace.user == nil }
        let last = ask(trace).answer
        XCTAssertEqual(text(last), "one\ntwo /a name\nwith a break.11\n", "as it came: the helper does not know what a line says")
        XCTAssertEqual(last?.end, .ended)
        XCTAssertEqual(last?.lost, 1)
        XCTAssertTrue(isGone(mac.pid), "no dead child is left")
    }

    func testATrueChildThatDoesNotListen() {
        let mac = Mac(), trace = trace(mac)
        mac.use("/bin/sh", ["-c", "trap '' INT; echo ready; exec /bin/sleep 120"])
        _ = ask(trace)
        var got = ""
        wait("it is ready") { got += text(ask(trace).answer); return got == "ready\n" }
        trace.end(1, .asked)
        wait("the first signal") { mac.signals == [SIGINT] }
        usleep(50_000)
        XCTAssertEqual(trace.user, 501, "it goes on")
        mac.pass(2)
        wait("its end") { trace.user == nil }
        XCTAssertEqual(mac.signals, [SIGINT, SIGKILL])
        XCTAssertTrue(isGone(mac.pid))
    }

    func testATrueChildThatNeverStopsTalking() {
        let mac = Mac(), trace = trace(mac)
        mac.use("/usr/bin/yes", [String(repeating: "a line that says nothing ", count: 40)])
        _ = ask(trace)
        var pause: UInt32 = 200_000
        wait("more than fits") {
            usleep(pause)               // a slow Mac gets more time for it
            pause = min(pause * 2, 5_000_000)
            guard let one = ask(trace).answer else { return false }
            XCTAssertLessThanOrEqual(one.text.count, 4 << 20)
            return one.lost > 0 && one.text.count > 3 << 20
        }
        trace.end(1, .asked)
        wait("its end") { trace.user == nil }
        XCTAssertEqual(mac.signals, [SIGINT])
        XCTAssertTrue(isGone(mac.pid))
    }

    // MARK: D6: who knows of it

    /// #3676: and the one that says whose the threads are.
    func testWhoNamesTheTwoCalls() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var calls: Set<String> = [], all: Set<String> = [], seen = 0, control = 0
        for file in try FileManager.default.subpathsOfDirectory(atPath: dir.path) where file.hasSuffix(".swift") || file.hasSuffix(".lua") || file.hasSuffix(".js") {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            seen += 1
            if file.hasPrefix("ProsperApp/Control/") { control += 1 }
            if text.contains(/\b(?:diskTrace|endDiskTrace|threadOwners)\b/.wordBoundaryKind(.simple)) { calls.insert(file) }
            if text.contains(/\b(?:[dD]iskTrace\w*|endDiskTrace|[tT]hreadOwners|OtherThreads)\b/.wordBoundaryKind(.simple)) { all.insert(file) }
        }
        XCTAssertGreaterThan(seen, 500)
        XCTAssertGreaterThan(control, 5)
        XCTAssertEqual(calls, ["ProcessHelperCore/HelperCall.swift", "ProcessHelperCore/HelperLog.swift", "ProcessHelperCore/DiskTraceAnswer.swift", "ProcessHelperService/ProcessHelperReads.swift",
                               "ProcessHelperService/ProcessHelperServer.swift", "ProsperApp/ProcessWindow/ProcessDiskHelper.swift", "StatsCore/ThreadOwners.swift"])
        XCTAssertEqual(all.subtracting(calls), ["ProcessHelperService/DiskTraceRun.swift", "ProcessHelperService/HelperJobRun.swift", "ProcessHelperService/PurgeRun.swift",
                                                "ProsperApp/ProcessWindow/ProcessDiskModel.swift", "ProsperApp/ProcessWindow/ProcessDiskTab.swift"])
    }
}
