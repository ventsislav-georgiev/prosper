import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3669: a message goes to dch on its stdin, here and to another Mac, and to an older dch in its argv. A recorder stands in
/// for dch behind a real DchActionRunner; DchSay.run's own row has a /bin/sh file in a tempDir(). No dch, no host.
final class DchSayTests: XCTestCase {
    private static let tooOld = "dch: studio.local: does not support --say --say-stdin (needs dch serve 1.320.0+)\n"
    private static let far = ["--host", "studio.local", "--say", "api", "--json", "--"], here = ["--say", "api", "web", "--json", "--"]
    private static let farPiped = ["--host", "studio.local", "--say", "api", "--say-stdin", "--json"]
    private static let key = AgentSessionKey(dir: "@studio.local", name: "api")

    private struct Call: Equatable { var args: [String], text: String?, count: String? }

    private final class Dch: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [Call] = [], answers: [(Int32, String)]
        var during: (@Sendable () -> Void)?   // set before the run
        init(_ answers: [(Int32, String)]) { self.answers = answers }
        var calls: [Call] { lock.withLock { _calls } }
        func runner(_ version: [Int]?) -> DchActionRunner {
            DchActionRunner(launchInput: { _, args, env, _, stdin, onPid, onOutput, onExit in
                let (status, text) = self.lock.withLock { () -> (Int32, String) in
                    self._calls.append(Call(args: args, text: stdin.map { String(decoding: $0, as: UTF8.self) }, count: env["DCH_STDIN_LEN"]))
                    return self.answers.isEmpty ? (0, "") : self.answers.removeFirst()
                }
                onPid(4242)
                self.during?()
                onOutput(Data(text.utf8))
                onExit()
                return (status, Data(text.utf8))
            }, version: { _ in version }, signal: { _ in })
        }
    }

    private final class End: @unchecked Sendable {
        private let lock = NSLock()
        private var _r: DchActionResult?
        var r: DchActionResult? { get { lock.withLock { _r } } set { lock.withLock { _r = newValue } } }
    }

    private func run(_ dch: Dch, _ args: [String], version: [Int]? = [1, 320, 0], runner: DchActionRunner? = nil) throws -> DchActionResult {
        let done = expectation(description: "ended"), end = End()
        XCTAssertTrue((runner ?? dch.runner(version)).start(Self.key, path: "/fake/dch", args: args, env: { ["A": "b"] }) { end.r = $0; done.fulfill() })
        wait(for: [done], timeout: 60)
        return try XCTUnwrap(end.r)
    }

    func testAMessageGoesOnStdinHereAndThere() throws {
        for (head, piped) in [(Self.far, Self.farPiped), (Self.here, ["--say", "api", "web", "--say-stdin", "--json"])] {
            let dch = Dch([(0, "{}\n")])
            XCTAssertEqual(try run(dch, head + ["héy 😀"]).status, 0)
            XCTAssertEqual(dch.calls, [Call(args: piped, text: "héy 😀", count: "9")], "the text in no argument")
        }
    }

    func testAnOlderDchHereGetsTodaysForm() throws {
        for version in [nil, [1, 319, 9]] as [[Int]?] {
            for head in [Self.far, Self.here] {
                let dch = Dch([(0, "{}\n")])
                _ = try run(dch, head + ["go on"], version: version)
                XCTAssertEqual(dch.calls, [Call(args: head + ["go on"], text: nil, count: nil)])
            }
        }
    }

    /// Exit 6 in dch's words: no request went out, so the older form goes once. Its end is the message's end.
    func testAnOlderDchThereGetsTodaysFormOnce() throws {
        let dch = Dch([(6, Self.tooOld), (7, "dch: studio.local: unreachable\n")])
        let r = try run(dch, Self.far + ["go on"])
        XCTAssertEqual(r.status, 7)
        XCTAssertEqual(dch.calls, [Call(args: Self.farPiped, text: "go on", count: "5"), Call(args: Self.far + ["go on"], text: nil, count: nil)])
    }

    func testNoOtherEndIsSentAgain() throws {
        for (status, words) in [(7, "dch: studio.local: unreachable\n"), (7, Self.tooOld), (4, Self.tooOld), (1, Self.tooOld), (0, Self.tooOld), (-1, ""),
                                (6, ""), (6, "dch: studio.local: does not support --say\n")] as [(Int32, String)] {
            let dch = Dch([(status, words)])
            XCTAssertEqual(try run(dch, Self.far + ["go on"]).status, status)
            XCTAssertEqual(dch.calls.count, 1, "\(status) \(words)")
        }
        let here = Dch([(6, Self.tooOld)])
        _ = try run(here, Self.here + ["go on"])
        XCTAssertEqual(here.calls.count, 1, "this Mac's own is never asked twice")
    }

    func testATextThatTheOldFormCannotTakeIsNotSentAgain() throws {
        let dch = Dch([(6, Self.tooOld)]), long = String(repeating: "a", count: SessionTalkCard.farCap + 1)
        XCTAssertEqual(try run(dch, Self.far + [long]).status, 6)
        XCTAssertEqual(dch.calls.map(\.args), [Self.farPiped])
    }

    func testACancelledMessageIsNotSentAgain() throws {
        let dch = Dch([(6, Self.tooOld)]), runner = dch.runner([1, 320, 0])
        dch.during = { runner.cancel(Self.key) }
        XCTAssertTrue(try run(dch, Self.far + ["go on"], runner: runner).stopped)
        XCTAssertEqual(dch.calls.count, 1)
        dch.during = nil
    }

    // MARK: - The form

    func testTheLimitIsInBytes() {
        func count(_ text: String) -> Int? { DchSay.piped(Self.here + [text]) { [1, 320, 0] }?.stdin.count }
        XCTAssertEqual(count(String(repeating: "a", count: 262_144)), 262_144)
        XCTAssertNil(count(String(repeating: "a", count: 262_145)))
        XCTAssertEqual(count(String(repeating: "😀", count: 65_536)), 262_144)
        XCTAssertNil(count(String(repeating: "😀", count: 65_536) + "a"))
        XCTAssertNil(count(""))
    }

    func testOnlyAWholeSayHasTheForm() {
        for args in [["--say", "api", "--json", "text"], ["--say", "--json", "--", "x"], ["--say", "--all", "--json", "--", "x"], ["--say", "", "--json", "--", "x"],
                     ["--stop", "api", "--json", "--", "x"], ["--host", "studio.local", "--json", "--", "x"], ["--host", "--say"], ["--host"], []] {
            XCTAssertNil(DchSay.piped(args) { XCTFail("not asked"); return [1, 320, 0] }, "\(args)")
        }
    }

    /// The outcome of DchSay.run, and what its child got: argv, stdin and the count.
    func testTheWindowsSayRunsTheSameForm() throws {
        let dir = tempDir(), path = dir.appendingPathComponent("dch").path
        try "#!/bin/sh\ncd '\(dir.path)'\nprintf '%s\\n' \"$@\" > argv; /bin/cat > in; printf '%s' \"${DCH_STDIN_LEN-none}\" > len; echo said\n"
            .write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        func got(_ name: String) throws -> String { try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) }
        let text = String(repeating: "é", count: 100_000)   // more than a pipe holds
        for (version, argv, stdin, len) in [([1, 320, 0], "--say\napi\n--say-stdin\n--json\n", text, "200000"), (nil, "--say\napi\n--json\n--\n\(text)\n", "", "none")] as [([Int]?, String, String, String)] {
            let out = DchSay.run(["--say", "api", "--json", "--", text], env: [:], path: path, timeout: 60) { _ in version }
            XCTAssertEqual(out, Data("said\n".utf8))
            XCTAssertTrue(try got("argv") == argv)
            XCTAssertTrue(try got("in") == stdin)
            XCTAssertEqual(try got("len"), len)
        }
    }
}
