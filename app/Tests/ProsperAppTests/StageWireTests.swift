import CCPoolKeeperCore
import Darwin
import Foundation
import ProsperAppStageCore
import XCTest

/// #3061: the messages between Prosper and ProsperAppStage, the proof of the parent and the words the program takes.
final class StageWireTests: XCTestCase {
    private static let all: [StageMessage] = [
        .hello(serial: 0xDEAD_BEEF), .ready(StageReady(display: 7, width: 1440, height: 900)), .stop, .stopped, .failed("No display: “x”."), .failed(""),
    ]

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
        XCTAssertEqual(problem([0, 0, 4, 1]), .length, "1025, one too many, before its bytes are there")
        XCTAssertEqual(problem([0xFF, 0xFF, 0xFF, 0xFF, 1]), .length)
        XCTAssertEqual(problem([0, 0, 0, 0]), .length)
        XCTAssertEqual(problem([0, 0, 0, 1, 1]), .length, "no room for the kind")
        XCTAssertNil(problem([0, 0, 4, 0]), "1024 is allowed; its bytes are awaited")
    }

    func testAnotherVersionKindOrPayloadIsRefused() {
        XCTAssertEqual(problem([0, 0, 0, 2, 2, 3]), .version)
        XCTAssertEqual(problem([0, 0, 0, 2, 1, 9]), .kind)
        XCTAssertEqual(problem([0, 0, 0, 3, 1, 3, 0]), .payload, "stop with something behind it")
        XCTAssertEqual(problem([0, 0, 0, 5, 1, 1, 0, 0, 0]), .payload, "a short number")
        XCTAssertEqual(problem([0, 0, 0, 3, 1, 5, 0xFF]), .payload, "not text")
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

    // MARK: The parent

    private func parent(_ change: (inout StageParent) -> Void = { _ in }) -> StageParent {
        var p = StageParent()
        p.team = { "TEAM123456" }
        p.parent = { getpid() }   // the pair below has this process at both ends
        p.signedLikeProsper = { _, team in team == "TEAM123456" }
        change(&p)
        return p
    }

    func testOnlyAProvenParentIsTaken() throws {
        let ends = try XCTUnwrap(StagePipe.pair())
        defer { close(ends.prosper); close(ends.helper) }
        XCTAssertTrue(parent().isProven(ends.helper), "user and token are read from the real socket")
        XCTAssertFalse(parent { $0.signedLikeProsper = { _, _ in false } }.isProven(ends.helper), "a foreign or unsigned one")
        XCTAssertFalse(parent { $0.team = { nil } }.isProven(ends.helper), "a build without a team trusts nobody, as the port keeper")
        XCTAssertFalse(parent { $0.user = { _ in getuid() + 1 } }.isProven(ends.helper), "another user")
        XCTAssertFalse(parent { $0.token = { _ in nil } }.isProven(ends.helper))
        XCTAssertFalse(parent { $0.token = { _ in Data([1, 2, 3]) } }.isProven(ends.helper))
        XCTAssertFalse(parent { $0.parent = { getppid() } }.isProven(ends.helper), "a pipe that leads to somebody other than the parent")
        XCTAssertFalse(parent().isProven(-1), "no pipe at all")
    }

    func testTheRealProofRefusesThisTestProgram() throws {
        let ends = try XCTUnwrap(StagePipe.pair())
        defer { close(ends.prosper); close(ends.helper) }
        var p = StageParent()
        p.parent = { getpid() }
        XCTAssertFalse(p.isProven(ends.helper), "xctest is not signed as Prosper")
    }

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
