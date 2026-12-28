import Foundation
import XCTest
@testable import ProsperDCH
@testable import ProsperTerminal

/// #3173: `dch --put-image` as DchPutImage runs it. A small script stands in for dch; no real dch and no host.
final class DchPutImageTests: XCTestCase {
    private static let new = [1, 304, 0]

    /// An executable script in `dir`; every run leaves `dir`/ran.
    private func script(_ dir: URL, _ body: String) throws -> String {
        let f = dir.appendingPathComponent("dch-stand-in")
        try "#!/bin/sh\n: > '\(dir.path)/ran'\n\(body)\n".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        return f.path
    }

    private func ran(_ dir: URL) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ran").path) }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: DchPutImage.Outcome?
        func set(_ o: DchPutImage.Outcome) { lock.withLock { value = o } }
        var outcome: DchPutImage.Outcome? { lock.withLock { value } }
    }

    /// The run off this thread, under a ceiling; past it the script is stopped and the row fails.
    private func put(_ image: Data, _ path: String, version: [Int]? = DchPutImageTests.new, host: String = "studio",
                     child: XrayChild = XrayChild(), meanwhile: () -> Void = {}) -> DchPutImage.Outcome? {
        let done = expectation(description: "the run returned"), box = Box()
        DispatchQueue.global().async {
            box.set(DchPutImage.run(host: host, image: image, dch: path, version: version, child: child,
                                    env: ["PATH": "/usr/bin:/bin"]))
            done.fulfill()
        }
        meanwhile()
        if XCTWaiter().wait(for: [done], timeout: 30) != .completed { child.cancel(); XCTFail("the run did not return") }
        return box.outcome
    }

    func testTheImageGoesOverStdinWholeAndOnlyTheHostIsAnArgument() throws {
        let dir = tempDir(), image = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let p = try script(dir, """
        printf '%s\\n' "$@" > '\(dir.path)/args'
        cat > '\(dir.path)/stdin'
        echo '{"host":"studio","ok":true}'
        """)
        XCTAssertEqual(put(image, p), .sent)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8), "--put-image\nstudio\n--json\n")
        XCTAssertTrue(try Data(contentsOf: dir.appendingPathComponent("stdin")) == image, "every byte, in order")
    }

    func testEachExitCodeIsReadByTheCodeAndTheLineGivesOnlyTheMessage() {
        func o(_ s: Int32, _ line: String = "", signalled: Bool = false) -> DchPutImage.Outcome {
            DchPutImage.outcome(status: s, signalled: signalled, out: Data(line.utf8))
        }
        func line(_ m: String) -> String { "{\"host\":\"studio\",\"ok\":false,\"code\":\"error\",\"message\":\"\(m)\"}\n" }
        XCTAssertEqual(o(0, "{\"host\":\"studio\",\"ok\":true}\n"), .sent)
        XCTAssertEqual(o(1, line("unknown host")), .failed("unknown host"))
        XCTAssertEqual(o(1), .failed(""), "a usage error has no line")
        XCTAssertEqual(o(4, line("not \\u001b[31mallowed\\u202e")), .refused("not [31mallowed"), "cleaned")
        XCTAssertEqual(o(6, line("x")), .unsupported)
        XCTAssertEqual(o(7, line("x")), .lost)
        XCTAssertEqual(o(8, line("x")), .tooLarge)
        XCTAssertEqual(o(-1), .failed(""), "it never ran")
        XCTAssertEqual(o(DchCommand.overCap), .failed(""))
        for garbage in ["{\"host\":", "[1]", "\u{0}\u{1}", "{\"message\":7}", "\n\n", "null"] {
            XCTAssertEqual(o(4, garbage), .refused(""), "garbage gives no message")
            XCTAssertEqual(o(0, garbage), .sent, "the code decides")
        }
        XCTAssertEqual(o(6, signalled: true), .interrupted, "SIGABRT is 6 and no exit code")
    }

    func testTheWordsOfEachOutcome() {
        let words: [(DchPutImage.Outcome, String?)] = [
            (.sent, nil),
            (.needsDch, "Sending an image to studio needs dch 1.304.0 or later on this Mac."),
            (.unreadable, "This could not be read as an image, so nothing was sent."),
            (.tooLarge, "The image is too large to send (over 32 MB)."),
            (.unsupported, "studio takes no images. It needs Prosper with Remote Terminal on."),
            (.refused("not allowed"), "studio refused the image: not allowed"),
            (.refused(""), "studio refused the image."),
            (.lost, "studio was not reached or the connection was lost. The image may have arrived."),
            (.interrupted, "Sending the image to studio was interrupted. It may have arrived."),
            (.failed("unknown host"), "Sending the image to studio failed: unknown host"),
            (.failed(""), "Sending the image to studio failed."),
        ]
        for (o, text) in words { XCTAssertEqual(RemoteImage.words(o, mac: "studio"), text) }
    }

    /// SIGABRT's number is exit 6's: a crash must not read as "takes no images".
    func testASignalDeathIsNoExitCode() throws {
        let dir = tempDir()
        XCTAssertEqual(put(Data([1]), try script(dir, "cat > /dev/null; kill -ABRT $$; sleep 5")), .interrupted)
        XCTAssertTrue(ran(dir))
    }

    /// Lifecycle: dch ends before it read its input: no SIGPIPE, no hang, its code counts.
    func testADchThatEndsWithoutReadingAllOfALargeImage() throws {
        XCTAssertEqual(put(Data(count: DchPutImage.maxBytes), try script(tempDir(), "exit 7")), .lost)
    }

    func testExactly32MiBGoesAndOneByteMoreStartsNothing() throws {
        let dir = tempDir(), p = try script(dir, "test \"$(wc -c | tr -d ' ')\" = 33554432")
        XCTAssertEqual(put(Data(count: 32 << 20), p), .sent)
        let over = tempDir()
        XCTAssertEqual(put(Data(count: (32 << 20) + 1), try script(over, "cat > /dev/null")), .tooLarge)
        XCTAssertFalse(ran(over), "no dch started")
    }

    func testBelowTheGateOrForAHostLikeAnOptionNothingStarts() throws {
        let dir = tempDir(), p = try script(dir, "cat > /dev/null")
        XCTAssertEqual(put(Data([1]), p, version: [1, 303, 9]), .needsDch)
        XCTAssertEqual(put(Data([1]), p, version: nil), .needsDch, "no dch, or one that did not answer")
        XCTAssertEqual(put(Data([1]), p, host: "-x"), .failed(""))
        XCTAssertEqual(put(Data([1]), p, host: ""), .failed(""))
        let gone = XrayChild()
        gone.cancel()
        XCTAssertEqual(put(Data([1]), p, child: gone), .interrupted, "stopped before the start")
        XCTAssertFalse(ran(dir), "no dch started")
        XCTAssertEqual(put(Data([1]), p), .sent, "the same script at the gate")
        XCTAssertTrue(ran(dir))
    }

    /// Lifecycle: a stop ends the child while the image is still in the pipe.
    func testAStopEndsARunningTransfer() throws {
        let dir = tempDir(), child = XrayChild()
        let p = try script(dir, "echo $$ > '\(dir.path)/pid'\nexec /bin/sleep 25")
        let started = Date()
        let o = put(Data(count: 4 << 20), p, child: child) {
            let end = Date().addingTimeInterval(10)
            while (try? String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8))?.hasSuffix("\n") != true, Date() < end {
                usleep(5000)
            }
            child.cancel()
        }
        XCTAssertEqual(o, .interrupted)
        XCTAssertLessThan(Date().timeIntervalSince(started), 20, "stopped, not run out")
        let pid = try XCTUnwrap(pid_t(try String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(Darwin.kill(pid, 0), -1, "the child is gone")
    }
}
