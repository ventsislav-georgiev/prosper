import Darwin
import Network
import os
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
import ProsperTerminal

/// #3320: Prosper's own server takes requests that carry bytes ("stdin":N on 0x30, then 0x38 frames), --put-file and
/// --spawn --say-stdin, as dch serve 1.310.0 does (serve.c:1690-1865, :2120-2165, :2424-2452; rframe.c:1028-1255).
/// Every "dch" is a /bin/sh fake in a tempDir(); its clock and timers are the test's.
final class DchCtlInputTests: XCTestCase {
    private static let new = [1, 310, 0]

    // MARK: - The request

    private func why(_ argv: [String], _ stdin: Int?, create: Bool = true, dch: [Int]? = DchCtlInputTests.new) -> String? {
        DchCtl.refusal(argv, create: create, dch: dch, stdin: stdin)
    }

    func testTheFileNames() {
        let bad = "--put-file wants one file name of 1 to 255 bytes, no '/', no control characters, no leading '-', and --json"
        for name in ["a", "a b.png", ".x", "...", "a:b", "é", String(repeating: "n", count: 255), String(repeating: "é", count: 127)] {
            XCTAssertNil(why(["--put-file", name, "--json"], 1), String(name.prefix(20)))
        }
        for name in ["", ".", "..", "-x", "-", "a/b", "/a", "a\nb", "a\u{7f}", "a\u{85}", "a\u{200f}b", "a\u{202e}b", "a\u{2028}b",
                     String(repeating: "n", count: 256), String(repeating: "é", count: 128)] {
            XCTAssertEqual(why(["--put-file", name, "--json"], 1), bad, name.prefix(20).debugDescription)
        }
        let words = "--put-file takes one file name and one --json"
        XCTAssertEqual(why(["--put-file", "studio", "a.png", "--json"], 1), bad, "a host word")
        XCTAssertEqual(why(["--put-file", "a.png", "b.png"], 1), bad)
        for argv in [["--put-file", "a.png"], ["--put-file", "--json"], ["--put-file", "--json", "a.png"], ["--put-file", "--json", "--json"],
                     ["--put-file", "a.png", "--json", "--json"]] { XCTAssertEqual(why(argv, 1), words, "\(argv)") }
        for w in ["--host", "--config", "--"] { XCTAssertEqual(why(["--put-file", w, "--json"], 1), bad, w) }
        XCTAssertEqual(why(["--put-file"], 1), "a ctl request takes a verb and a session name")
    }

    func testTheCountOfBytes() {
        let put = ["--put-file", "a.png", "--json"], say = ["--spawn", "api", "--say-stdin", "--json", "--", "claude"]
        for (argv, max) in [(put, 33_554_432), (say, 262_144)] {
            for n in [1, max] { XCTAssertNil(why(argv, n), "\(n)") }
            for n in [nil, 0, -1, max + 1, Int.max, Int.min] as [Int?] {
                XCTAssertEqual(why(argv, n), "\(argv[0]) wants \"stdin\" with 1 to \(max) bytes", "\(n ?? -9)")
            }
        }
        for argv in [["--read", "api"], ["--spawn", "api"], ["--spawn", "api", "--", "x", "--say-stdin"], ["--say", "api", "--json", "--", "x"],
                     ["--tail", "api", "--shell", "a", "--json"], ["--xray", "api", "--json"], ["--ls-json"]] {
            XCTAssertNil(why(argv, nil), "\(argv)")
            for n in [0, 1] { XCTAssertEqual(why(argv, n), "\(argv[0]) takes no stdin", "\(argv)") }
        }
    }

    func testSpawnTakesBothFlagsOrNeither() {
        let both = "--spawn takes --say-stdin and --json together"
        XCTAssertNil(why(["--spawn", "api", "--json", "--say-stdin", "claude"], 5))
        XCTAssertNil(why(["--spawn", "api", "--say-stdin", "--json"], 5))
        XCTAssertEqual(why(["--spawn", "api", "--say-stdin", "--", "claude"], 5), both)
        XCTAssertEqual(why(["--spawn", "api", "--json", "--", "claude"], nil), both)
        XCTAssertNil(why(["--spawn", "api", "--", "claude", "--json"], nil), "the command's own")
        for w in ["--size", "--group", "--env", "--config"] {
            XCTAssertEqual(why(["--spawn", "api", "--say-stdin", "--json", w, "x"], 5), "ctl does not allow \(w) with --spawn")
        }
        for dch in [nil, [1, 307, 9]] as [[Int]?] {
            XCTAssertEqual(why(["--spawn", "api", "--say-stdin", "--json"], 5, dch: dch), "ctl does not allow --say-stdin with --spawn")
        }
        XCTAssertEqual(why(["--spawn", "api", "--say-stdin", "--json"], 5, create: false), DchCtl.createOff)
        XCTAssertNil(why(["--put-file", "a.png", "--json"], 5, create: false), "not behind create")
        XCTAssertEqual(why(["--put-file", "a.png", "--json"], 5, dch: [1, 309, 9]), "--put-file is not allowed")
        XCTAssertEqual(why(["--put-file", "a.png", "--json"], 5, dch: nil), "--put-file is not allowed")
    }

    func testTheOpsTheTimeoutsAndTheGraces() {
        for (dch, listed) in [(nil, []), ([1, 307, 9], []), ([1, 308, 0], ["ctl-stdin"]), ([1, 309, 9], ["ctl-stdin"]),
                              ([1, 310, 0], ["ctl-put", "ctl-stdin"])] as [([Int]?, [String])] {
            XCTAssertEqual(DchCtl.servedOps(dch).filter { ["ctl-put", "ctl-stdin"].contains($0) }, listed, "\(dch ?? [])")
        }
        let ops = DchCtlOps()
        for argv in [["--put-file", "a", "--json"], ["--spawn", "api", "--say-stdin", "--json"]] {
            XCTAssertEqual(ops.timeout(for: argv), 660)
            XCTAssertEqual(ops.grace(for: argv), 660)
        }
        XCTAssertEqual(ops.timeout(for: ["--spawn", "api", "--", "--say-stdin"]), 60)
        XCTAssertEqual(ops.grace(for: ["--spawn", "api"]), 2)
        XCTAssertEqual(ops.inputStall, 30)
        XCTAssertEqual(DchCtlInput.room, 1 << 20)
    }

    // MARK: - #3669: a message on --say's stdin, a model and an effort with --revive

    private static let far = [1, 320, 0]
    private static let said = ["--say", "api", "--say-stdin", "--json"]
    private static let revived = ["--revive", "docs", "--json", "--model", "opus", "--effort", "high"]

    func testTheTwoFormsPassOnlyFromTheirVersionOn() {
        let revives = [Self.revived, ["--revive", "docs", "--json", "--model", String(repeating: "m", count: 128)], ["--revive", "docs", "--json", "--effort", "high"]]
        XCTAssertNil(why(Self.said, 5, dch: Self.far))
        XCTAssertNil(why(Self.said, 5, create: false, dch: Self.far), "as --say today: not behind create")
        for argv in revives {
            XCTAssertNil(why(argv, nil, dch: Self.far), "\(argv)")
            XCTAssertEqual(why(argv, nil, create: false, dch: Self.far), DchCtl.createOff)
            XCTAssertEqual(why(argv, 1, dch: Self.far), "--revive takes no stdin")
        }
        for dch in [nil, [1, 319, 9]] as [[Int]?] {
            XCTAssertEqual(why(Self.said, 5, dch: dch), "--say needs -- before its text")
            XCTAssertEqual(why(Self.revived, nil, dch: dch), "ctl does not allow --model with --revive")
        }
        XCTAssertNil(why(["--say", "api", "--json", "--", "--say-stdin"], nil, dch: Self.far), "today's form, its text a word like the flag")
        XCTAssertNil(why(["--revive", "docs", "--as", "x", "--no-message", "--json"], nil, dch: Self.far), "today's form")
    }

    func testNothingNearTheTwoFormsPasses() {
        for argv in [
            ["--say", "api", "--json", "--say-stdin"], ["--say", "--say-stdin", "api", "--json"], ["--say", "api", "--say-stdin"],
            ["--say", "api", "--say-stdin", "--say-stdin", "--json"], ["--say", "api", "--say-stdin", "--json", "--json"],
            ["--say", "api", "web", "--say-stdin", "--json"], ["--say", "api", "--say-stdin", "--json", "--", "x"],
            ["--say", "api", "--say-stdin", "--json", "x"], ["--say", "--say-stdin", "--json"], ["--say", "", "--say-stdin", "--json"],
            ["--say", "-k", "--say-stdin", "--json"], ["--say", "--all", "--say-stdin", "--json"], ["--say", "a:b", "--say-stdin", "--json"],
            ["--say", "a\nb", "--say-stdin", "--json"],
        ] {
            for n in [nil, 5] as [Int?] { XCTAssertNotNil(why(argv, n, dch: Self.far), "\(argv)") }
        }
        let head = ["--revive", "docs", "--json"]
        for argv in [
            ["--revive", "docs", "--model", "opus", "--json"], ["--revive", "--json", "docs", "--model", "opus"],
            head + ["--effort", "high", "--model", "opus"], head + ["--model", "opus", "--model", "opus"], head + ["--effort", "high", "--effort", "high"],
            head + ["--json", "--model", "opus"], Self.revived + ["x"], Self.revived + ["--json"], head + ["--model"], head + ["--model", "opus", "--effort"],
            head + ["--model", "--effort", "high"], head + ["--model", ""], head + ["--model", "-x"], head + ["--effort", "-x"],
            head + ["--model", "a b"], head + ["--model", "opus\n"], head + ["--model", "é"], head + ["--model", String(repeating: "m", count: 129)],
            ["--revive", "", "--json", "--model", "opus"], ["--revive", "-k", "--json", "--model", "opus"], ["--revive", "a:b", "--json", "--model", "opus"],
            ["--revive", "--all", "--json", "--model", "opus"], ["--revive", "docs", "web", "--json", "--model", "opus"],
            ["--revive", "docs", "--as", "x", "--json", "--model", "opus"], ["--revive", "docs", "--no-message", "--json", "--model", "opus"],
        ] { XCTAssertNotNil(why(argv, nil, dch: Self.far), "\(argv)") }
    }

    func testAMessageHasItsLimitAndASpawnsTime() {
        for n in [1, 262_144] { XCTAssertNil(why(Self.said, n, dch: Self.far), "\(n)") }
        for n in [nil, 0, -1, 262_145, Int.max] as [Int?] {
            XCTAssertEqual(why(Self.said, n, dch: Self.far), "--say wants \"stdin\" with 1 to 262144 bytes", "\(n ?? -9)")
        }
        XCTAssertEqual(DchCtlOps().timeout(for: Self.said), 660)
        XCTAssertEqual(DchCtlOps().grace(for: Self.said), 660)
    }

    func testTheirTwoOpsFollowTheVersionAndCreate() {
        let both = ["ctl-revive-model", "ctl-say-stdin"]
        func listed(_ dch: [Int]?, ctl: Bool = true, create: Bool = true) -> [String] {
            let info = DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, create: create, ctl: ctl, served: DchCtl.servedOps(dch))
            return (info["ops"] as? [String] ?? []).filter(both.contains).sorted()
        }
        XCTAssertEqual(listed(Self.far), both)
        XCTAssertEqual(listed(Self.far, create: false), ["ctl-say-stdin"], "a resume starts a program")
        XCTAssertEqual(listed(Self.far, ctl: false), [])
        for dch in [nil, [1, 319, 9]] as [[Int]?] { XCTAssertEqual(listed(dch), []) }
        XCTAssertTrue(DchCtl.servedOps(Self.far).contains("ctl-stdin"))
    }

    /// The text goes to the dch's stdin whole, also with a letter cut by the frames, and into no argv and no answer.
    func testAMessageReachesDchOnItsStdinOnly() throws {
        let f = try fake(#"printf '%s\n' "$@" > "$D/argv"; "# + Self.copies), r = rig(f.path), text = Data("héy 😀 there".utf8)
        r.conn.ctl.dch = { _ in Self.far }
        r.send(Self.ask(Self.said, text.count))
        for b in text { r.send(Self.bytes(Data([b]))) }
        XCTAssertTrue(wait { !r.box.finals.isEmpty })
        XCTAssertEqual(r.box.finals, [Self.ok])
        XCTAssertEqual(f.data("in-api"), text)
        XCTAssertEqual(f.text("len-api"), "\(text.count)\n")
        XCTAssertEqual(f.text("argv"), Self.said.joined(separator: "\n") + "\n")
        XCTAssertTrue(r.box.all.allSatisfy { $0.range(of: Data("there".utf8)) == nil })
        r.send(Self.ask(Self.revived, nil))
        XCTAssertTrue(wait { r.box.finals == [Self.ok, Self.ok] })
        XCTAssertEqual(f.text("argv"), Self.revived.joined(separator: "\n") + "\n")
        XCTAssertEqual(f.text("len-docs"), "none\n")
    }

    func testARefusedMessageOrResumeStartsNothing() throws {
        for (argv, n, create) in [(Self.said, 262_145, true), (Self.said + ["--json"], 5, true), (Self.revived + ["--json"], nil, true),
                                  (Self.revived, nil, false)] as [([String], Int?, Bool)] {
            let f = try fake(), r = rig(f.path)
            r.conn.ctl.dch = { _ in Self.far }
            r.conn.createAllowed = { create }
            r.send(Self.ask(argv, n))
            XCTAssertTrue(wait { r.box.closes == 1 }, "\(argv)")
            XCTAssertEqual(r.box.all.count, 1)
            XCTAssertEqual(r.box.all.first?.first, DchFrame.error)
            XCTAssertNil(f.pid, "nothing ran")
        }
    }

    // MARK: - On a connection

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = [], n = 0, timers: [(TimeInterval, @Sendable () -> Void)] = [], clock: TimeInterval = 1000
        func add(_ f: Data) { lock.withLock { frames.append(f) } }
        func close() { lock.withLock { n += 1 } }
        var all: [Data] { lock.withLock { frames } }
        /// The 0x33s and 0x13s.
        var finals: [Data] { all.filter { $0.first == DchFrame.ctlExit || $0.first == DchFrame.error } }
        var closes: Int { lock.withLock { n } }
        var now: TimeInterval { lock.withLock { clock } }
        func pass(_ s: TimeInterval) { lock.withLock { clock += s } }
        func arm(_ d: TimeInterval, _ f: @escaping @Sendable () -> Void) { lock.withLock { timers.append((d, f)) } }
        var stalls: [TimeInterval] { lock.withLock { timers.map(\.0).filter { $0 <= 30 } } }
        /// Fires the stdin's timers that are set (never the verb's own 660 s one).
        func fire() {
            let due = lock.withLock { () -> [@Sendable () -> Void] in
                defer { timers.removeAll { $0.0 <= 30 } }
                return timers.filter { $0.0 <= 30 }.map(\.1)
            }
            for f in due { f() }
        }
    }

    private struct Rig {
        let conn: DchConnection, queue: DispatchQueue, box: Box
        func send(_ frames: Data...) { queue.sync { for f in frames { conn.ingest(f) } } }
    }

    private static func set(_ conn: DchConnection, _ box: Box, _ path: String, sock: String) {
        conn.puts = DchPuts()
        conn.ctl.path = { path }
        conn.ctl.dch = { _ in [1, 310, 0] }
        conn.ctl.env = { ["DCH_SOCKET_DIR": sock, "PATH": "/usr/bin:/bin", "DCH_STDIN_LEN": "99"] }
        conn.ctl.after = { box.arm($0, $1) }
        conn.ctl.uptime = { box.now }
        conn.clipboard.enabled = { false }
        conn.commands.enabled = { false }
        conn.listSessions = { [] }
        conn.kill = { _ in }
        conn.rename = { _, _ in nil }
        conn.spawn = { _, _, _, _, _, _ in throw PtyChild.PtyError.forkFailed }
    }

    private func rig(_ path: String, teardown: Bool = true) -> Rig {
        let queue = DispatchQueue(label: "test.dchconn.input"), box = Box()
        let conn = DchConnection(conn: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), listener: .plain, queue: queue,
                                 log: Logger(subsystem: "test", category: "dch"), onClose: { @Sendable _ in box.close() })
        conn.sendOverride = { box.add($0) }
        Self.set(conn, box, path, sock: tempDir("input-sock").path)
        if teardown { addTeardownBlock { queue.sync { conn.close() } } }
        return Rig(conn: conn, queue: queue, box: box)
    }

    private struct Fake {
        let path: String, dir: URL
        func text(_ name: String) -> String? { try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) }
        func data(_ name: String) -> Data? { try? Data(contentsOf: dir.appendingPathComponent(name)) }
        var pid: pid_t? { text("pid").flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        var terms: Int { (text("sig") ?? "").split(separator: "\n").count }
    }

    /// Its stdin whole into in-<word 2>, then its DCH_STDIN_LEN into len-<word 2>.
    private static let copies = #"/bin/cat > "$D/in-$2"; echo "${DCH_STDIN_LEN-none}" > "$D/len-$2"; printf '{}\n'"#
    private static let never = "while :; do /bin/sleep 0.05; done"

    /// $D/pid, a "term" line in $D/sig per SIGTERM (then exit 143), and `body`.
    private func fake(_ body: String = copies) throws -> Fake {
        let dir = tempDir("input-fake"), f = Fake(path: dir.appendingPathComponent("dch").path, dir: dir)
        try """
            #!/bin/sh
            D='\(dir.path)'
            trap 'echo term >> "$D/sig"; exit 143' TERM
            echo $$ > "$D/pid"
            \(body)

            """.write(toFile: f.path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        addTeardownBlock { if let pid = f.pid, pid > 1, Darwin.kill(pid, 0) == 0 { Darwin.kill(pid, SIGKILL) } }
        return f
    }

    @discardableResult
    private func wait(_ secs: TimeInterval = 20, _ cond: () -> Bool) -> Bool {
        let end = Date() + secs
        while Date() < end { if cond() { return true }; usleep(10_000) }
        return cond()
    }

    private static func ask(_ argv: [String], _ n: Any?) -> Data {
        var o: [String: Any] = ["argv": argv]
        o["stdin"] = n
        return DchFrame.encode(DchFrame.ctl, json: o)
    }
    private static func put(_ name: String, _ n: Any?) -> Data { ask(["--put-file", name, "--json"], n) }
    private static func bytes(_ d: Data) -> Data { DchFrame.encode(DchFrame.ctlStdin, [UInt8](d)) }
    private static let cancel = DchFrame.encode(DchFrame.ctlCancel, [])
    private static let input = DchCtl.exitFrame(2, why: "input"), timeout = DchCtl.exitFrame(2, why: "timeout")
    private static let ok = DchCtl.exitFrame(0)

    /// `n` bytes in which no two 64 KiB pieces are alike.
    private func text(_ n: Int) -> Data {
        var d = Data(capacity: n + 65_536), k: UInt32 = 7
        let block = Data((0..<65_532).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ ($0 >> 8)) })
        while d.count < n { withUnsafeBytes(of: &k) { d.append(contentsOf: $0) }; d.append(block); k += 1 }
        return Data(d.prefix(n))
    }
    private func pieces(_ d: Data) -> [Data] {
        stride(from: 0, to: d.count, by: 65_536).map { Self.bytes(d.subdata(in: $0..<min($0 + 65_536, d.count))) }
    }

    func testTheBytesReachDchWholeAndInOrder() throws {
        for n in [1, 65_536, 65_537, 33_554_432] {
            let f = try fake(), r = rig(f.path), all = text(n)
            r.send(Self.put("a.png", n))
            for p in pieces(all) { r.send(p) }
            XCTAssertTrue(wait(60) { !r.box.finals.isEmpty }, "\(n)")
            XCTAssertEqual(r.box.finals, [Self.ok], "\(n)")
            XCTAssertTrue(f.data("in-a.png") == all, "\(n) bytes, exact")
            XCTAssertEqual(f.text("len-a.png"), "\(n)\n")
            XCTAssertEqual(r.box.closes, 0, "warm")
        }
    }

    func testASpawnGetsItsTextAndAnotherVerbNoCount() throws {
        let f = try fake(), r = rig(f.path)
        r.send(Self.ask(["--spawn", "api", "--say-stdin", "--json", "--", "claude"], 5), Self.bytes(Data("he".utf8)), Self.bytes(Data("llo".utf8)))
        XCTAssertTrue(wait { r.box.finals == [Self.ok] })
        XCTAssertEqual(f.text("in-api"), "hello")
        XCTAssertEqual(f.text("len-api"), "5\n")
        r.send(Self.ask(["--status", "web"], nil))
        XCTAssertTrue(wait { r.box.finals == [Self.ok, Self.ok] })
        XCTAssertEqual(f.text("len-web"), "none\n", "the one Prosper was started with is taken out")
        XCTAssertEqual(f.text("in-web"), "")
    }

    /// One 0x13, the FIN and no child.
    func testARefusedCountStartsNothing() throws {
        func refused(_ frame: Data, _ message: String, create: Bool = true) throws {
            let f = try fake(), r = rig(f.path)
            r.conn.createAllowed = { create }
            r.send(frame, Self.bytes(Data("x".utf8)))
            XCTAssertTrue(wait { r.box.closes == 1 }, message)
            XCTAssertEqual(r.box.all, [DchControlOps.error(message)])
            XCTAssertNil(f.pid, "nothing ran")
            XCTAssertTrue(wait { r.conn.puts.enter("127.0.0.1").map { r.conn.puts.leave("127.0.0.1", $0) } != nil }, "its slot is free")
        }
        for raw in ["1.5", "1.0", "1e2", "true", "\"5\"", "null", "[1]", "99999999999999999999", "18446744073709551615"] {
            try refused(DchFrame.encode(DchFrame.ctl, Array(#"{"argv":["--put-file","a","--json"],"stdin":\#(raw)}"#.utf8)), DchCtl.unreadable)
        }
        try refused(DchFrame.encode(DchFrame.ctl, Array(#"{"argv":["--put-file","a","--json"],"stdin":1,"stdin":1}"#.utf8)), DchCtl.unreadable)
        for n in [nil, 0, -1, 33_554_433] as [Int?] { try refused(Self.put("a", n), "--put-file wants \"stdin\" with 1 to 33554432 bytes") }
        try refused(Self.ask(["--read", "api"], 1), "--read takes no stdin")
        try refused(Self.ask(["--spawn", "api", "--say-stdin", "--json"], 1), DchCtl.createOff, create: false)
    }

    func testAPutRunsWithCreateOff() throws {
        let f = try fake(), r = rig(f.path)
        r.conn.createAllowed = { false }
        r.send(Self.put("a", 1), Self.bytes(Data("x".utf8)))
        XCTAssertTrue(wait { r.box.finals == [Self.ok] })
        XCTAssertEqual(f.text("in-a"), "x")
    }

    func testAFrameOver64KiBCloses() throws {
        let f = try fake(), r = rig(f.path)
        r.send(Self.put("a", 70_000))
        XCTAssertTrue(wait { f.pid != nil })
        r.send(Self.bytes(Data(count: 65_537)))
        XCTAssertEqual(r.box.all, [DchControlOps.error("frame too large")])
        XCTAssertEqual(r.box.closes, 1)
        XCTAssertTrue(wait { f.terms == 1 }, "its dch is cut")
    }

    func testOneByteTooManyIsInput() throws {
        let f = try fake(), r = rig(f.path)
        r.send(Self.put("a", 3), Self.bytes(Data("ab".utf8)))
        XCTAssertTrue(wait { f.pid != nil })
        r.send(Self.bytes(Data("cd".utf8)))
        XCTAssertTrue(wait { !r.box.finals.isEmpty })
        XCTAssertEqual(r.box.finals, [Self.input])
        XCTAssertEqual(f.terms, 1)
        XCTAssertEqual(f.text("in-a"), "ab", "none of a frame that is too long")
        // a verb that takes none
        let g = try fake(Self.never), s = rig(g.path)
        s.send(Self.ask(["--status", "api"], nil))
        XCTAssertTrue(wait { g.pid != nil })
        s.send(Self.bytes(Data()))
        usleep(100_000)
        XCTAssertEqual(s.box.finals, [], "an empty one is nothing")
        s.send(Self.bytes(Data("x".utf8)))
        XCTAssertTrue(wait { s.box.finals == [Self.input] })
    }

    func testARequestWhileBytesAreDueCutsTheRunningOne() throws {
        let f = try fake(), r = rig(f.path)
        r.send(Self.put("a", 3), Self.bytes(Data("ab".utf8)))
        XCTAssertTrue(wait { f.pid != nil })
        r.send(Self.put("b", 1), Self.bytes(Data("z".utf8)))
        XCTAssertTrue(wait { r.box.finals.count == 2 })
        XCTAssertEqual(r.box.finals, [DchCtl.busy, Self.input])
        XCTAssertEqual(f.text("in-a"), "ab")
        XCTAssertEqual(r.box.closes, 0)
    }

    /// Nothing due: the running one goes on, and the busy one's own N bytes are dropped, not one more.
    func testABusyRequestsOwnBytesAreDropped() throws {
        let f = try fake("/bin/cat > \"$D/in\"; while [ ! -e \"$D/go\" ]; do /bin/sleep 0.02; done"), r = rig(f.path)
        r.send(Self.put("a", 2), Self.bytes(Data("ab".utf8)))
        XCTAssertTrue(wait { f.text("in") == "ab" })
        r.send(Self.put("b", 3), Self.bytes(Data("xy".utf8)), Self.bytes(Data("z".utf8)))
        usleep(100_000)
        XCTAssertEqual(r.box.finals, [DchCtl.busy], "it runs on")
        FileManager.default.createFile(atPath: f.dir.appendingPathComponent("go").path, contents: nil)
        XCTAssertTrue(wait { r.box.finals == [DchCtl.busy, Self.ok] })
        let g = try fake(Self.never), s = rig(g.path)
        s.send(Self.ask(["--status", "api"], nil))
        XCTAssertTrue(wait { g.pid != nil })
        s.send(Self.put("b", 3), Self.bytes(Data("wxyz".utf8)))
        XCTAssertTrue(wait { s.box.finals == [DchCtl.busy, Self.input] }, "more than its own")
    }

    /// sec-1's row: late and surplus frames never reach the next verb.
    func testBytesAfterACutNeverReachTheNextRequest() throws {
        let f = try fake(), r = rig(f.path)
        r.send(Self.bytes(Data("stray".utf8)))
        XCTAssertEqual(r.box.all, [])
        r.send(Self.put("a", 100_000), Self.bytes(text(40_000)))
        XCTAssertTrue(wait { f.pid != nil })
        r.send(Self.cancel, Self.bytes(Data(repeating: 1, count: 60_000)))
        XCTAssertTrue(wait { r.box.finals == [DchCtl.exitFrame(2, why: "cancel")] })
        r.send(Self.bytes(Data("late".utf8)))
        let second = text(90_000)
        r.send(Self.put("b", second.count))
        for p in pieces(second) { r.send(p) }
        XCTAssertTrue(wait { r.box.finals.count == 2 })
        XCTAssertEqual(r.box.finals.last, Self.ok)
        XCTAssertTrue(f.data("in-b") == second, "exact")
        XCTAssertNotEqual(f.data("in-a")?.count, 100_000, "the cut one never looked whole")
        XCTAssertEqual(r.box.closes, 0)
    }

    func testAChildThatNeverReadsIsCancelledAtOnce() throws {
        let f = try fake(Self.never), r = rig(f.path)
        r.send(Self.put("a", 1 << 20))
        XCTAssertTrue(wait { f.pid != nil })
        for p in pieces(text(1 << 19)) { r.send(p) }
        let at = Date()
        r.send(Self.cancel)
        XCTAssertLessThan(Date().timeIntervalSince(at), 1, "the queue is not blocked")
        XCTAssertTrue(wait { r.box.finals == [DchCtl.exitFrame(2, why: "cancel")] })
        XCTAssertEqual(f.terms, 1)
    }

    /// 30 s: no byte comes, or dch takes none. Progress starts it anew.
    func testThirtySecondsWithoutProgressIsTimeout() throws {
        let f = try fake(), r = rig(f.path)
        r.send(Self.put("a", 3), Self.bytes(Data("a".utf8)))
        XCTAssertTrue(wait { f.text("in-a") == "a" && r.box.stalls == [30] })
        r.box.pass(20)
        r.send(Self.bytes(Data("b".utf8)))
        XCTAssertTrue(wait { f.text("in-a") == "ab" })
        r.box.pass(10)
        r.box.fire()
        XCTAssertEqual(r.box.stalls, [20], "20 s are left")
        XCTAssertEqual(r.box.finals, [])
        r.box.pass(20)
        r.box.fire()
        XCTAssertTrue(wait { r.box.finals == [Self.timeout] })
        XCTAssertEqual(f.terms, 1)

        let g = try fake(Self.never), s = rig(g.path)
        s.send(Self.put("a", 1 << 20))
        for p in pieces(text(1 << 18)) { s.send(p) }
        XCTAssertTrue(wait { g.pid != nil && s.box.stalls == [30] })
        s.box.pass(29)
        s.send(Self.bytes(Data("more".utf8)))   // while some wait, bytes that come are no progress
        s.box.fire()
        XCTAssertEqual(s.box.stalls, [1])
        s.box.pass(1)
        s.box.fire()
        XCTAssertTrue(wait { s.box.finals == [Self.timeout] })
    }

    /// Once dch took all N its stdin has no clock any more.
    func testAWholeTextHasNoStall() throws {
        let f = try fake("/bin/cat > \"$D/in\"; " + Self.never), r = rig(f.path)
        r.send(Self.put("a", 2), Self.bytes(Data("ab".utf8)))
        XCTAssertTrue(wait { f.text("in") == "ab" && r.box.stalls == [30] })
        r.box.pass(100)
        r.box.fire()
        XCTAssertEqual(r.box.stalls, [])
        usleep(100_000)
        XCTAssertEqual(f.terms, 0)
        XCTAssertEqual(r.box.finals, [])
    }

    func testAnEarlyExitKeepsItsOwnCodeButNeverAnOk() throws {
        for (code, frame) in [(0, Self.input), (7, DchCtl.exitFrame(7))] {
            let f = try fake("exit \(code)"), r = rig(f.path)
            r.send(Self.put("a", 1 << 20))
            for p in pieces(text(1 << 18)) { r.send(p) }
            XCTAssertTrue(wait { !r.box.finals.isEmpty })
            for p in pieces(text(1 << 18)) { r.send(p) }   // on their way when it ended
            XCTAssertEqual(r.box.finals, [frame], "\(code)")
            XCTAssertEqual(f.terms, 0)
            XCTAssertEqual(r.box.closes, 0)
        }
    }

    func testOnePutPerDeviceAtATime() throws {
        let f = try fake(), r = rig(f.path), s = rig(f.path)
        s.conn.puts = r.conn.puts
        r.send(Self.put("a", 2), Self.bytes(Data("a".utf8)))
        XCTAssertTrue(wait { f.pid != nil })
        s.send(Self.put("b", 1), Self.bytes(Data("z".utf8)))
        XCTAssertEqual(s.box.all, [DchPuts.busy])
        XCTAssertEqual(s.box.closes, 0)
        s.send(Self.ask(["--status", "c"], nil))
        XCTAssertTrue(wait { s.box.finals == [DchPuts.busy, Self.ok] }, "another verb is not held up")
        r.send(Self.bytes(Data("b".utf8)))
        XCTAssertTrue(wait { r.box.finals == [Self.ok] })
        s.send(Self.put("b", 1), Self.bytes(Data("z".utf8)))
        XCTAssertTrue(wait { s.box.finals.count == 3 })
        XCTAssertEqual(s.box.finals.last, Self.ok)
        XCTAssertEqual(f.text("in-b"), "z")
        XCTAssertEqual(f.text("in-a"), "ab")
        let puts = DchPuts(), one = try XCTUnwrap(puts.enter("x"))
        puts.leave("x", one)
        XCTAssertNotNil(puts.enter("x"))
        puts.leave("x", one)
        XCTAssertNil(puts.enter("x"), "an old slot frees no new one")
    }

    /// No other child holds the write end: dch sees the end of its text while that one lives.
    func testAnotherChildDoesNotKeepTheTextOpen() throws {
        let f = try fake(), r = rig(f.path)
        r.send(Self.put("a", 2), Self.bytes(Data("a".utf8)))
        XCTAssertTrue(wait { f.text("in-a") == "a" })
        var pid: pid_t = 0
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("60"), nil]
        defer { for a in argv { free(a) } }
        XCTAssertEqual(posix_spawn(&pid, "/bin/sleep", nil, nil, &argv, nil), 0)   // inherits every fd not close-on-exec
        defer { if pid > 1 { Darwin.kill(pid, SIGKILL); var st: Int32 = 0; waitpid(pid, &st, 0) } }
        r.send(Self.bytes(Data("b".utf8)))
        XCTAssertTrue(wait { r.box.finals == [Self.ok] })
        XCTAssertEqual(f.text("in-a"), "ab")
    }

    // MARK: - Lifecycle

    func testACloseOrAStopHalfWayLeavesNothing() throws {
        for stop in [false, true] {
            let f = try fake(), r = rig(f.path)
            r.send(Self.put("a", 100), Self.bytes(Data("half".utf8)))
            XCTAssertTrue(wait { f.text("in-a") == "half" })
            let pid = try XCTUnwrap(f.pid)
            r.queue.sync { if stop { r.conn.serverStop() } else { r.conn.close() } }
            // its cat ends at EOF only, and the trap runs after it: both came
            XCTAssertTrue(wait { f.terms == 1 && Darwin.kill(pid, 0) != 0 }, "stop \(stop)")
            XCTAssertNil(f.text("len-a"), "it did not go on with half a text")
            XCTAssertEqual(r.box.finals, [])
            XCTAssertTrue(wait { r.conn.puts.enter("127.0.0.1") != nil }, "its slot is free")
        }
    }

    /// Cut while the dch's version is still asked: nothing runs.
    func testACutBeforeTheStartRunsNothing() throws {
        let edges: [(String, (Rig) -> Void, [Data])] = [
            ("stop", { r in r.queue.sync { r.conn.serverStop() } }, []),
            ("0x34", { $0.send(Self.cancel) }, [DchCtl.exitFrame(2, why: "cancel")]),
            ("too many", { $0.send(Self.bytes(Data("abcd".utf8))) }, [Self.input]),
        ]
        for (name, edge, frames) in edges {
            let f = try fake(), r = rig(f.path), gate = DispatchSemaphore(value: 0), path = f.path
            r.conn.ctl.path = { gate.wait(); return path }
            r.send(Self.put("a", 3), Self.bytes(Data("ab".utf8)))
            edge(r)
            gate.signal()
            XCTAssertTrue(wait { r.conn.puts.enter("127.0.0.1") != nil }, name)
            XCTAssertTrue(wait { r.box.finals == frames }, name)
            XCTAssertNil(f.pid, "nothing ran: \(name)")
        }
    }

    /// Nobody holds the connection, no close: the 30 s rule ends its dch, then it goes.
    func testADroppedOwnerEndsByTheClock() throws {
        let f = try fake(), box: Box
        weak var gone: DchConnection?
        do {
            let r = rig(f.path, teardown: false)
            box = r.box
            gone = r.conn
            r.send(Self.put("a", 3), Self.bytes(Data("a".utf8)))
            XCTAssertTrue(wait { f.text("in-a") == "a" && box.stalls == [30] })
        }
        box.pass(30)
        box.fire()
        XCTAssertTrue(wait { f.terms == 1 })
        XCTAssertTrue(wait { gone == nil }, "nothing keeps it")
    }

    // MARK: - Over a socket: what the app holds

    private final class Accepted: @unchecked Sendable {
        private let lock = NSLock()
        private var c: DchConnection?
        var conn: DchConnection? { get { lock.withLock { c } } set { lock.withLock { c = newValue } } }
    }

    /// A DchConnection on a loopback port the system gave, and its client.
    private func socket(_ path: String) throws -> (client: NWConnection, server: Accepted, queue: DispatchQueue, box: Box) {
        let queue = DispatchQueue(label: "test.dchconn.input.socket"), box = Box(), server = Accepted(), sock = tempDir("input-sock").path
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { c in
            let conn = DchConnection(conn: c, listener: .plain, queue: queue, log: Logger(subsystem: "test", category: "dch"),
                                     onClose: { @Sendable _ in box.close() })
            conn.sendOverride = { box.add($0) }
            Self.set(conn, box, path, sock: sock)
            server.conn = conn
            conn.start()
        }
        listener.start(queue: queue)
        XCTAssertTrue(wait { (listener.port?.rawValue ?? 0) != 0 })
        let client = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(listener.port), using: .tcp)
        client.start(queue: DispatchQueue(label: "test.dchconn.input.client"))
        addTeardownBlock {
            client.cancel()
            listener.cancel()
            queue.sync { server.conn?.close() }
        }
        return (client, server, queue, box)
    }

    /// dch reads nothing: the socket is not read past about 1 MiB, the 30 s rule still ends it, what was on its way is
    /// dropped, and the next --put-file on the same connection is exact.
    func testTheSocketIsNotReadPastOneMiBAndTheClockStillEndsIt() throws {
        let f = try fake(#"if [ "$2" = a ]; then while :; do /bin/sleep 0.05; done; fi; "# + Self.copies)
        let s = try socket(f.path), big = text(8 << 20), next = text(3 << 20)
        var wire = Self.put("a", big.count)
        for p in pieces(big) { wire.append(p) }
        s.client.send(content: wire, completion: .contentProcessed { _ in })
        func held() -> Int { s.queue.sync { s.server.conn?.ctlJob?.input?.waiting ?? 0 } }
        XCTAssertTrue(wait { held() > DchCtlInput.room })
        usleep(500_000)
        XCTAssertLessThanOrEqual(held(), DchCtlInput.room + (128 << 10))
        XCTAssertTrue(wait { f.pid != nil && s.box.stalls == [30] })
        s.box.pass(30)
        s.box.fire()
        XCTAssertTrue(wait { s.box.finals == [Self.timeout] })
        wire = Self.put("b", next.count)
        for p in pieces(next) { wire.append(p) }
        s.client.send(content: wire, completion: .contentProcessed { _ in })
        XCTAssertTrue(wait(40) { s.box.finals.count == 2 })
        XCTAssertEqual(s.box.finals.last, Self.ok)
        XCTAssertTrue(f.data("in-b") == next, "exact")
        XCTAssertEqual(s.box.closes, 0)
    }

    /// A slow dch: reading stops and goes on, and all 32 MiB arrive.
    func testThirtyTwoMiBOverASocket() throws {
        let f = try fake("/bin/sleep 0.5; " + Self.copies), s = try socket(f.path), all = text(33_554_432)
        var wire = Self.put("a", all.count)
        for p in pieces(all) { wire.append(p) }
        s.client.send(content: wire, completion: .contentProcessed { _ in })
        var most = 0
        XCTAssertTrue(wait(60) {
            most = max(most, s.queue.sync { s.server.conn?.ctlJob?.input?.waiting ?? 0 })
            return !s.box.finals.isEmpty
        })
        XCTAssertEqual(s.box.finals, [Self.ok])
        XCTAssertTrue(f.data("in-a") == all, "exact")
        XCTAssertGreaterThan(most, DchCtlInput.room)
        XCTAssertLessThanOrEqual(most, DchCtlInput.room + (128 << 10))
    }
}
