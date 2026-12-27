import Darwin
import Foundation
import ProsperAppStageCore
import XCTest

/// #3061: the messages between Prosper and ProsperAppStage, the lifeline and the words the program takes.
final class StageWireTests: XCTestCase {
    private static let all: [StageMessage] = [
        .ask, .hello(serial: 0xDEAD_BEEF), .ready(StageReady(display: 7, width: 1440, height: 900)), .stop, .stopped, .failed("No display: “x”."), .failed(""),
        .request(1, .open(bundle: "/Applications/Exämple.app", file: nil)), .request(.max, .open(bundle: "/a", file: "/b c")), .request(3, .windows),
        .request(4, .bringHome(app)), .request(5, .quit(app)),
        .answer(1, .opened(app, windows: 2)), .answer(2, .alreadyOpen), .answer(3, .windows([], foreign: 7, more: 0)),
        .answer(4, .windows([StageWindow(id: 9, app: app, rect: StageRect(x: -300, y: 40, width: 800, height: 600)!, isInside: false, stays: true),
                             StageWindow(id: 10, app: app, rect: StageRect(x: 1728, y: 0, width: 1, height: 0)!, isInside: true, stays: false)], foreign: 0, more: 3)),
        .answer(5, .home(left: 1)), .answer(6, .ended), .answer(7, .stillOpen(left: 0)),
        .news(.windows(app, count: 2, staying: 1)), .news(.ended(app)), .news(.left(windows: 3)),
    ] + StageRefusal.allCases.map { .answer(8, .refused($0)) }
    private static let app = StageAppID(pid: 4321, started: 0x0006_1234_89AB_CDEF)

    private func problem(_ bytes: [UInt8]) -> StageDecoder.Problem? {
        var d = StageDecoder()
        d.push(bytes)
        do { while try d.next() != nil {} } catch { return error }
        return nil
    }

    func testEveryMessageComesBackInAnyPieces() throws {
        let bytes = Self.all.flatMap(StageWire.frame)
        for piece in [1, 3, 7, bytes.count] {
            var d = StageDecoder(), got: [StageMessage] = []
            for start in stride(from: 0, to: bytes.count, by: piece) {
                d.push(Array(bytes[start..<min(start + piece, bytes.count)]))
                while let m = try d.next() { got.append(m) }
            }
            XCTAssertEqual(got, Self.all, "pieces of \(piece)")
        }
    }

    func testALengthOutsideTheLimitIsRefusedAtOnce() {
        XCTAssertEqual(problem([0, 0, 0x10, 1]), .length, "4097, one too many, before its bytes are there")
        XCTAssertEqual(problem([0xFF, 0xFF, 0xFF, 0xFF, 1]), .length)
        XCTAssertEqual(problem([0, 0, 0, 0]), .length)
        XCTAssertEqual(problem([0, 0, 0, 1, 1]), .length, "no room for the kind")
        XCTAssertNil(problem([0, 0, 0x10, 0]), "4096 is allowed; its bytes are awaited")
    }

    func testAnotherVersionKindOrPayloadIsRefused() {
        XCTAssertEqual(problem([0, 0, 0, 2, 2, 3]), .version, "the one before programs")
        XCTAssertEqual(problem([0, 0, 0, 2, 3, 10]), .kind)
        XCTAssertEqual(problem([0, 0, 0, 3, 3, 3, 0]), .payload, "stop with something behind it")
        XCTAssertEqual(problem([0, 0, 0, 3, 3, 6, 0]), .payload, "ask with something behind it")
        XCTAssertEqual(problem([0, 0, 0, 5, 3, 1, 0, 0, 0]), .payload, "a short number")
        XCTAssertEqual(problem([0, 0, 0, 3, 3, 5, 0xFF]), .payload, "not text")
    }

    private func framed(_ body: [UInt8]) -> [UInt8] { [0, 0, UInt8((body.count + 1) >> 8), UInt8((body.count + 1) & 0xFF), StageWire.version] + body }

    /// #3062: every length and count inside a frame that is itself of a good length.
    func testAWrongPartOfARequestOrAnAnswerIsRefused() {
        func j(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
        let app: [UInt8] = [0, 0, 0, 100, 0, 0, 0, 0, 0, 0, 0, 1], number: [UInt8] = [0, 0, 0, 1], zeros = [UInt8](repeating: 0, count: 8)
        func path(_ n: Int, _ first: UInt8 = 0x2F) -> [UInt8] { [UInt8(n >> 8), UInt8(n & 0xFF), first] + [UInt8](repeating: 0x61, count: n - 1) }
        XCTAssertNil(problem(framed(j([7], number, [1], path(1023), path(1023)))), "the longest two")
        let window: [UInt8] = j(number, app, [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 3])
        func many(_ n: Int) -> [UInt8] { (0..<n).flatMap { _ in window } }
        XCTAssertNil(problem(framed(j([8], number, [3], zeros, [64], many(64)))), "the most windows")
        let wrong: [(String, [UInt8])] = [
            ("a path too long", j([7], number, [1], path(1024), [0, 0])), ("no bundle", j([7], number, [1, 0, 0, 0, 0])),
            ("not absolute", j([7], number, [1], path(5, 0x61), [0, 0])), ("a zero in it", j([7], number, [1, 0, 2, 0x2F, 0, 0, 0])),
            ("a longer length than bytes", j([7], number, [1, 0, 9, 0x2F, 0x61])), ("no text", j([7], number, [1, 0, 2, 0x2F, 0xFF, 0, 0])),
            ("something behind it", j([7], number, [2, 0])), ("no such request", j([7], number, [5])), ("no number", [7, 0, 0]),
            ("half a program", j([7], number, [4, 0, 0, 0, 100])), ("pid 1", j([7], number, [4, 0, 0, 0, 1], zeros)), ("pid -1", j([7], number, [4, 255, 255, 255, 255], zeros)),
            ("65 windows", j([8], number, [3], zeros, [65], many(65))), ("fewer windows than said", j([8], number, [3], zeros, [2], window)),
            ("a mark too many", j([8], number, [3], zeros, [1], Array(window.dropLast()), [4])),
            ("a place without sense", j([8], number, [3], zeros, [1], number, app, [0x7F, 0, 0, 0], zeros, [0, 0, 0, 0, 0])),
            ("no such reason", j([8], number, [7, 0])), ("no such answer", j([8], number, [9])), ("no such news", [9, 4]),
        ]
        for (what, body) in wrong { XCTAssertEqual(problem(framed(body)), .payload, what) }
    }

    /// Eight of the longest answers lie in the pipe before anybody reads.
    func testEightLongAnswersFitInThePipe() throws {
        let ends = try XCTUnwrap(StagePipe.pair())
        defer { close(ends.prosper); close(ends.helper) }
        let window = StageWindow(id: 1, app: Self.app, rect: StageRect(x: 0, y: 0, width: 1, height: 1)!, isInside: true, stays: false)
        let long = StageMessage.answer(1, .windows(Array(repeating: window, count: 64), foreign: 0, more: 0))
        let path = "/" + String(repeating: "a", count: 1022), request = StageMessage.request(1, .open(bundle: path, file: path))
        for message in [long, request] {
            XCTAssertLessThanOrEqual(StageWire.frame(message).count - 4, StageWire.longest)
            for _ in 0..<StageWire.mostOpen { XCTAssertTrue(StagePipe.send(message, to: message == long ? ends.helper : ends.prosper)) }
        }
        var decoder = StageDecoder(), got = 0
        while case .bytes(let bytes) = StagePipe.receive(ends.prosper) {
            decoder.push(bytes)
            while let m = try decoder.next() { XCTAssertEqual(m, long); got += 1 }
        }
        XCTAssertEqual(got, 8)
    }

    func testAfterAProblemNothingIsReadAnyMore() {
        var d = StageDecoder()
        d.push([0, 0, 0, 0])
        XCTAssertThrowsError(try d.next())
        d.push(StageWire.frame(.stop))
        XCTAssertThrowsError(try d.next()) { XCTAssertEqual($0 as? StageDecoder.Problem, .length) }
    }

    func testALongReasonIsCutBetweenCharacters() throws {
        var d = StageDecoder()
        d.push(StageWire.frame(.failed(String(repeating: "é", count: 400) + "end")))
        XCTAssertEqual(try d.next(), .failed(String(repeating: "é", count: 250)))
    }

    /// Any bytes: an answer or a problem, never a crash. The same bytes at every run.
    func testAnyBytesAreTakenWithoutACrash() {
        var seed: UInt64 = 3061
        func random(_ below: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(below))
        }
        var problems = 0, messages = 0
        for round in 0..<20_000 {
            var bytes: [UInt8]
            if round % 2 == 0 {
                bytes = (0..<random(40)).map { _ in UInt8(random(256)) }
                if round % 4 == 0, bytes.count > 3 { bytes.replaceSubrange(0..<3, with: [0, 0, 0]) }
            } else {   // a good frame with some bytes changed
                bytes = StageWire.frame(Self.all[random(Self.all.count)])
                for _ in 0..<random(3) { bytes[random(bytes.count)] = UInt8(random(256)) }
            }
            var d = StageDecoder(), rest = bytes[...]
            while !rest.isEmpty {
                let n = 1 + random(rest.count)
                d.push(Array(rest.prefix(n)))
                rest = rest.dropFirst(n)
                do { while try d.next() != nil { messages += 1 } } catch { problems += 1; break }
            }
        }
        XCTAssertGreaterThan(problems, 1000)
        XCTAssertGreaterThan(messages, 1000)
    }

    // MARK: The parent's end

    func testTheLifelineEndsOnlyAfterTheParent() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        let ended = expectation(description: "the lifeline"), early = expectation(description: "too early")
        early.isInverted = true
        let line = StageLifeline.hold(parent: sleeper.processIdentifier, after: 0.05) { ended.fulfill(); early.fulfill() }
        defer { line.cancel() }
        wait(for: [early], timeout: 0.3)
        kill(sleeper.processIdentifier, SIGKILL)
        wait(for: [ended], timeout: 5)
    }

    // MARK: Names and words

    func testEachProsperHasItsOwnSerial() {
        let app = "/Applications/Prosper.app"
        let one = StageOrder.serial(user: 501, app: app, version: "2.80.0")
        XCTAssertEqual(one, StageOrder.serial(user: 501, app: app, version: "2.81.0"), "an update keeps it")
        let others = [StageOrder.serial(user: 501, app: app, version: "2.81.0-beta.1"), StageOrder.serial(user: 502, app: app, version: "2.80.0"),
                      StageOrder.serial(user: 501, app: "/Users/example/Prosper.app", version: "2.80.0")]
        XCTAssertEqual(Set(others + [one]).count, 4)
        XCTAssertFalse((others + [one]).contains(0))
    }

    func testTheProgramTakesOnlyItsOwnWords() {
        XCTAssertEqual(StageProgram.from([]), .serve)
        XCTAssertEqual(StageProgram.from(["--fake-display"]), .fake(anyParent: false))
        XCTAssertEqual(StageProgram.from(["--fake-display", "--any-parent"]), .fake(anyParent: true))
        XCTAssertEqual(StageProgram.from(["--try-display", "8", "--make-a-real-display"]), .tryDisplay(seconds: 8))
        for refused in [["--any-parent"], ["--try-display"], ["--try-display", "5"], ["--make-a-real-display"], ["--try-display", "9", "--make-a-real-display"],
                        ["--try-display", "0", "--make-a-real-display"], ["--try-display", "x", "--make-a-real-display"], ["--help"], [""]] {
            XCTAssertNil(StageProgram.from(refused), "\(refused)")
        }
    }
}
