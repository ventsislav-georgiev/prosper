import Foundation
import XCTest
@testable import ProsperDCH

/// #3309: `dch --put-file` as DchPutFile runs it. A small script stands in for dch; no real dch and no host.
final class DchPutFileTests: XCTestCase {
    private static let new = [1, 310, 0]
    private static let folder = "/tmp/dch-files-501/0123456789abcdef0123456789abcdef"

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: DchPutFile.Outcome?
        func set(_ o: DchPutFile.Outcome) { lock.withLock { value = o } }
        var outcome: DchPutFile.Outcome? { lock.withLock { value } }
    }

    private func script(_ dir: URL, _ body: String) throws -> String {
        let f = dir.appendingPathComponent("dch-stand-in")
        try "#!/bin/sh\n: > '\(dir.path)/ran'\n\(body)\n".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        return f.path
    }
    private func ran(_ dir: URL) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent("ran").path) }

    private func put(_ bytes: Data, _ path: String, name: String = "notes.txt", version: [Int]? = DchPutFileTests.new,
                     host: String = "studio", child: XrayChild = XrayChild()) -> DchPutFile.Outcome? {
        let done = expectation(description: "the run returned"), box = Box()
        DispatchQueue.global().async {
            box.set(DchPutFile.run(host: host, name: name, bytes: bytes, dch: path, version: version, child: child,
                                   env: ["PATH": "/usr/bin:/bin"]))
            done.fulfill()
        }
        if XCTWaiter().wait(for: [done], timeout: 30) != .completed { child.cancel(); XCTFail("the run did not return") }
        return box.outcome
    }

    func testTheBytesGoOverStdinAndHostAndNameAreWordsOfTheirOwn() throws {
        let dir = tempDir(), bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }), name = "it's $(x) é🙂.txt"
        let p = try script(dir, """
        printf '%s\\n' "$@" > '\(dir.path)/args'
        cat > '\(dir.path)/stdin'
        printf '{"schema":1,"ok":true,"path":"\(Self.folder)/%s","size":300000}\\n' "$3"
        """)
        XCTAssertEqual(put(bytes, p, name: name), .arrived("\(Self.folder)/\(name)"))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("args"), encoding: .utf8), "--put-file\nstudio\n\(name)\n--json\n")
        XCTAssertTrue(try Data(contentsOf: dir.appendingPathComponent("stdin")) == bytes, "every byte, in order")
    }

    /// The answer is another machine's: only exit 0 with a path that holds is typed.
    func testOnlyAnAnswerThatHoldsGivesAPath() {
        func o(_ out: String, _ status: Int32 = 0, name: String = "a b.txt", signalled: Bool = false) -> DchPutFile.Outcome {
            DchPutFile.outcome(status: status, signalled: signalled, out: Data(out.utf8), name: name, size: 5)
        }
        func line(_ path: String, size: String = "5", ok: String = "true") -> String {
            "{\"schema\":1,\"ok\":\(ok),\"path\":\"\(path)\",\"size\":\(size)}\n"
        }
        let good = "\(Self.folder)/a b.txt"
        XCTAssertEqual(o(line(good)), .arrived(good))
        XCTAssertEqual(o(line("/" + String(repeating: "d", count: 4096 - 9) + "/a b.txt")),
                       .arrived("/" + String(repeating: "d", count: 4096 - 9) + "/a b.txt"), "4096 bytes")
        let bad = [("relative", line("tmp/a b.txt")), ("another name", line("\(Self.folder)/b.txt")), ("a folder", line(good + "/")),
                   ("ESC", line("/tmp/\\u001b[31m/a b.txt")), ("a newline", line("/tmp/x\\n/a b.txt")), ("a return", line("/tmp/x\\r/a b.txt")),
                   ("C1", line("/tmp/\\u009b/a b.txt")), ("a right-to-left mark", line("/tmp/\\u200f/a b.txt")),
                   ("too long", line("/" + String(repeating: "d", count: 4097 - 9) + "/a b.txt")),
                   ("a wrong size", line(good, size: "4")), ("no number", line(good, size: "\"5\"")), ("a huge size", line(good, size: "99999999999999999999")),
                   ("not ok", line(good, ok: "false")), ("two lines", line(good) + line(good)), ("a line before", "\n" + line(good)),
                   ("no size", "{\"ok\":true,\"path\":\"\(good)\"}\n"), ("half", String(line(good).dropLast(9))),
                   ("nothing", ""), ("garbage", "\u{0}\u{1}"), ("a list", "[1]"), ("null", "null")]
        for (what, out) in bad { XCTAssertEqual(o(out), .failed(""), what) }
        for status: Int32 in [1, 2, 4, 6, 7, 8, -1, DchCommand.overCap] {
            if case .arrived = o(line(good), status) { XCTFail("exit \(status) is no success, whatever it printed") }
        }
        XCTAssertEqual(o(line(good), signalled: true), .interrupted)
    }

    func testEachExitCodeAndEachWordOfExitOne() {
        func o(_ s: Int32, _ code: String = "error", signalled: Bool = false) -> DchPutFile.Outcome {
            let line = "{\"schema\":1,\"ok\":false,\"code\":\"\(code)\",\"message\":\"not \\u001b[31mnow\\u202e\"}\n"
            return DchPutFile.outcome(status: s, signalled: signalled, out: Data(line.utf8), name: "a", size: 1)
        }
        let codes: [(String, DchPutFile.Outcome)] = [
            ("empty", .empty), ("too_large", .tooLarge), ("cut", .cut), ("full", .full), ("busy", .busy),
            ("no_permission", .noPermission), ("error", .failed("not [31mnow")), ("a new one", .failed("not [31mnow"))]
        for (code, want) in codes { XCTAssertEqual(o(1, code), want, code) }
        XCTAssertEqual(o(4), .refused("not [31mnow"), "cleaned")
        XCTAssertEqual(o(6), .unsupported)
        XCTAssertEqual(o(7), .lost)
        XCTAssertEqual(o(2), .failed("not [31mnow"))
        XCTAssertEqual(o(6, signalled: true), .interrupted, "SIGABRT is 6 and no exit code")
        XCTAssertEqual(DchPutFile.outcome(status: 7, signalled: false, out: Data("{\"schema\":1,\"ok\":tr".utf8), name: "a", size: 1), .lost)
    }

    func testNothingStartsBelowTheGateOrForWhatDchWouldRefuse() throws {
        let dir = tempDir(), p = try script(dir, "cat > /dev/null; exit 7"), one = Data([1])
        XCTAssertEqual(put(one, p, version: [1, 309, 9]), .needsDch)
        XCTAssertEqual(put(one, p, version: nil), .needsDch)
        XCTAssertEqual(put(one, p, host: "-x"), .failed(""))
        for name in ["", "-x", ".", "..", "a/b", "a\nb", "a\u{200f}b", String(repeating: "a", count: 256)] {
            XCTAssertEqual(put(one, p, name: name), .failed(""), "a name of \(name.utf8.count) bytes")
        }
        XCTAssertEqual(put(Data(), p), .empty)
        XCTAssertEqual(put(Data(count: (32 << 20) + 1), p), .tooLarge)
        let gone = XrayChild()
        gone.cancel()
        XCTAssertEqual(put(one, p, child: gone), .interrupted)
        XCTAssertFalse(ran(dir), "no dch started")
        XCTAssertEqual(put(Data(count: 32 << 20), p, name: String(repeating: "a", count: 255)), .lost, "at every limit it starts, and an early end is no hang")
        XCTAssertTrue(ran(dir))
    }
}
