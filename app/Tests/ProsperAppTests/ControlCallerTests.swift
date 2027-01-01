import Foundation
import ProsperControl
import ProsperEngineKernel
import XCTest

/// What the commands of these rows did, by the id of their request.
private final class CallerLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _started: Set<String> = [], _finished: Set<String> = [], _cancelled: [String: ContinuousClock.Instant] = [:], _ended: Set<String> = []
    var started: Set<String> { lock.withLock { _started } }
    /// Ran to its own end.
    var finished: Set<String> { lock.withLock { _finished } }
    var cancelled: [String: ContinuousClock.Instant] { lock.withLock { _cancelled } }
    /// The clean-up ran.
    var ended: Set<String> { lock.withLock { _ended } }
    func start(_ id: String) { lock.withLock { _ = _started.insert(id) } }
    func finish(_ id: String) { lock.withLock { _ = _finished.insert(id) } }
    func cancel(_ id: String) { lock.withLock { _cancelled[id] = .now } }
    func end(_ id: String) { lock.withLock { _ = _ended.insert(id) } }
}

/// #2834: a command that says so ends when its caller goes away; every other one finishes. Real sockets under tempDir(),
/// never the app's own.
final class ControlCallerTests: XCTestCase {
    private static let long = String(repeating: "x", count: 100_000)

    /// "ends" ends with its caller, "stays" does not; both wait `ms` and answer 100,000 letters.
    private func served() -> (path: String, log: CallerLog) {
        let log = CallerLog()
        var r = ControlRegistry()
        for (name, ends) in [("ends", true), ("stays", false)] {
            var c = ControlCommand(name: name, summary: "Wait.", args: ["id": ControlArg(type: "string", required: true), "ms": ControlArg(type: "number", required: true)],
                                   mutates: true, run: { _, _ in throw ControlError("not this one") }, runAsync: { _, args in
                guard case .string(let id)? = args["id"], case .number(let ms)? = args["ms"] else { throw ControlError("no id") }
                log.start(id)
                defer { log.end(id) }
                do { try await Task.sleep(for: .milliseconds(ms)) } catch {
                    log.cancel(id)
                    throw ControlError("the caller went away", code: "gone")
                }
                log.finish(id)
                return .string(Self.long)
            })
            c.endsWithCaller = ends
            r.register(c)
        }
        let server = ControlServer(path: tempDir("caller").appendingPathComponent("c.sock").path, registry: r)
        XCTAssertTrue(server.start(), "server did not start at \(server.path)")
        addTeardownBlock { server.stop() }
        return (server.path, log)
    }

    private static func line(_ command: String, _ id: String, _ ms: Int) -> Data {
        Data(#"{"cmd":"\#(command)","args":{"id":"\#(id)","ms":\#(ms)}}"#.utf8) + Data("\n".utf8)
    }

    /// Sends the request, closes the sending side as the ctl command line does, and does not read.
    private func ask(_ path: String, _ command: String, _ id: String, _ ms: Int) throws -> Int32 {
        // The server's queue holds 16: on a busy Mac 200 quick callers can fill it, and macOS refuses the next one.
        var reached = ControlServer.connect(path), tries = 0
        while reached == nil, tries < 200 {
            usleep(10_000)
            (reached, tries) = (ControlServer.connect(path), tries + 1)
        }
        let fd = try XCTUnwrap(reached)
        XCTAssertTrue(ControlServer.writeAll(fd, Self.line(command, id, ms)))
        XCTAssertEqual(shutdown(fd, SHUT_WR), 0)
        return fd
    }

    private func until(_ limit: Duration = .seconds(10), _ met: () -> Bool) async -> Bool {
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            if met() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return met()
    }

    private func answer(_ fd: Int32) async -> ControlReply? {
        await Task.detached {
            ControlServer.setTimeout(fd, SO_RCVTIMEO, 10)
            var all = Data(), buf = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if n <= 0 { break }
                all.append(contentsOf: buf[0..<n])
            }
            return try? JSONDecoder().decode(ControlReply.self, from: all)
        }.value
    }

    func testAGoneCallerEndsItsCommand() async throws {
        let (path, log) = served(), fd = try ask(path, "ends", "a", 15_000)
        let started = await until { log.started.contains("a") }
        XCTAssertTrue(started)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(log.cancelled.isEmpty, "the caller only closed its sending side")
        let left = ContinuousClock.now
        Darwin.close(fd)
        let ended = await until { log.ended.contains("a") }
        XCTAssertTrue(ended, "the clean-up ran")
        let at = try XCTUnwrap(log.cancelled["a"])
        print("#2834 cancelled \(at - left) after the caller went")
        XCTAssertLessThan(at - left, .seconds(2))
        XCTAssertTrue(log.finished.isEmpty)
    }

    func testAHalfClosedCallerGetsTheWholeReply() async throws {
        let (path, log) = served()
        for ms in [0, 1000] {
            let fd = try ask(path, "ends", "\(ms)", ms), reply = await answer(fd)
            Darwin.close(fd)
            XCTAssertEqual(reply?.result == .string(Self.long), true, "after \(ms) ms: \(reply?.error ?? "no reply")")
        }
        XCTAssertTrue(log.cancelled.isEmpty)
    }

    func testAnyOtherCommandFinishesWithoutItsCaller() async throws {
        let (path, log) = served(), fd = try ask(path, "stays", "a", 700)
        let started = await until { log.started.contains("a") }
        XCTAssertTrue(started)
        Darwin.close(fd)
        let ended = await until { log.ended.contains("a") }
        XCTAssertTrue(ended)
        XCTAssertEqual(log.finished, ["a"])
        XCTAssertTrue(log.cancelled.isEmpty)
    }

    func testOnlyTheGoneCallersCommandEnds() async throws {
        let (path, log) = served(), a = try ask(path, "ends", "a", 15_000), b = try ask(path, "ends", "b", 1500)
        let started = await until { log.started == ["a", "b"] }
        XCTAssertTrue(started)
        Darwin.close(a)
        let reply = await answer(b)
        Darwin.close(b)
        XCTAssertEqual(reply?.ok, true, reply?.error ?? "no reply")
        XCTAssertEqual(Set(log.cancelled.keys), ["a"])
        XCTAssertEqual(log.finished, ["b"])
    }

    /// The caller goes within a few milliseconds of the command's end, on both sides of it. A number closed twice would
    /// close one of the files opened in between, which are looked at again 32 rounds later.
    func testACallerThatGoesAsTheCommandEnds() async throws {
        let (path, log) = served(), file = tempDir("canary").appendingPathComponent("f").path
        XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: Data()))
        func inode(_ fd: Int32) -> UInt64 { var s = stat(); return fstat(fd, &s) == 0 ? s.st_ino : 0 }
        func files() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        let first = try ask(path, "ends", "first", 0)
        _ = await answer(first)
        Darwin.close(first)
        let before = files()
        var open: [Int32] = [], stolen = 0, right: UInt64 = 0
        // On a busy Mac many callers are gone before the server looks at them: then it takes more of them.
        var round = -1
        while round < 199 || log.started.count <= 100 && round < 1_999 {
            round += 1
            let fd = try ask(path, "ends", "\(round)", 3)
            try await Task.sleep(for: .microseconds(round * 53 % 6000))
            Darwin.close(fd)
            let canary = Darwin.open(file, O_RDONLY | O_CLOEXEC)
            if right == 0 { right = inode(canary) }
            open.append(canary)
            if open.count > 32 {
                let old = open.removeFirst()
                if inode(old) != right { stolen += 1 }
                Darwin.close(old)
            }
        }
        // A caller that is gone before the server looks at it is refused, and its command never starts.
        let over = await until { log.started.count > 100 && log.ended == log.started }
        XCTAssertTrue(over, "\(log.started.count) started, \(log.ended.count) ended")
        for old in open {
            if inode(old) != right { stolen += 1 }
            Darwin.close(old)
        }
        XCTAssertNotEqual(right, 0)
        XCTAssertEqual(stolen, 0, "another file's number was closed")
        print("#2834 of 200 rounds \(log.finished.count - 1) finished, \(log.cancelled.count) were cancelled")
        XCTAssertGreaterThan(log.finished.count, 1, "some callers went after the end")
        XCTAssertGreaterThan(log.cancelled.count, 0, "some went before it")
        // Another part of the test process may open a file of its own; a leak would be 200.
        let closed = await until { files() <= before + 5 }
        XCTAssertTrue(closed, "\(before) open files before, \(files()) after")
        let last = try ask(path, "ends", "last", 0), reply = await answer(last)
        Darwin.close(last)
        XCTAssertEqual(reply?.ok, true, "the server still answers")
    }

    func testTheRefusalsBeforeACommandRunsStay() async throws {
        let key = EngineSettings.Key.agentControlEnabled
        addTeardownBlock { EngineHost.current.defaults.removeObject(forKey: key) }
        let (path, log) = served()
        func refusal(_ json: String) async throws -> String? {
            let fd = try XCTUnwrap(ControlServer.connect(path))
            defer { Darwin.close(fd) }
            ControlServer.writeAll(fd, Data((json + "\n").utf8))
            shutdown(fd, SHUT_WR)
            return await answer(fd)?.error
        }
        let bad = try await refusal(#"{"cmd":"ends","args":{"id":1,"ms":1}}"#)
        XCTAssertEqual(bad, "argument 'id' must be string, got number")
        EngineHost.current.defaults.set(false, forKey: key)
        let off = try await refusal(#"{"cmd":"ends","args":{"id":"a","ms":1}}"#)
        XCTAssertEqual(off, "agent control is off")
        XCTAssertTrue(log.started.isEmpty)
    }

    func testACommandFinishesWithoutItsCallerUnlessItSaysSo() {
        XCTAssertFalse(ControlCommand(name: "a", summary: "", args: [:], mutates: false) { _, _ in .null }.endsWithCaller)
        XCTAssertFalse(ControlCommand.change(name: "a", summary: "") { _, _ in ControlChange(summary: "") }.endsWithCaller)
    }
}
