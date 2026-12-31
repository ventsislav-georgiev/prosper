import Network
import os
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
import ProsperTerminal

/// #3319: another Mac's --restart, --group-set, --stop-shell, --view-agent, --read-file and --tail on Prosper's own server,
/// as dch serve 1.310.0 takes them (ctl_argv, rframe.c:1028-1233), and their ops by the version of the dch that would run.
/// Every "dch" is a /bin/sh fake in a tempDir(). The cuts of a running --restart are DchCtlSignalTests'.
final class DchCtlServedTests: XCTestCase {
    private static let new = [1, 310, 0]
    private static let verbs = ["--restart", "--group-set", "--stop-shell", "--view-agent", "--read-file", "--tail"]
    /// One good form of each.
    private static let good: [[String]] = [
        ["--restart", "api", "--include-agents", "--json"], ["--group-set", "api", "work", "--json"],
        ["--stop-shell", "api", "bash_1", "--json"], ["--view-agent", "api", "main", "--json"],
        ["--read-file", "api", "docs/a.md", "--json"], ["--tail", "api", "--shell", "bash_1", "--json"],
    ]

    private func why(_ argv: [String], create: Bool = true, dch: [Int]? = DchCtlServedTests.new) -> String? {
        DchCtl.refusal(argv, create: create, dch: dch)
    }

    func testTheGoodForms() {
        let id63 = String(repeating: "a", count: 63)
        let more: [[String]] = [
            ["--restart", "api", "--json", "--include-agents"],
            ["--group-set", "api", "--json", "work"], ["--group-set", "api", "--auto", "--json"], ["--group-set", "api", "--json", "--auto"],
            ["--group-set", "api", "a b/c:d", "--json"], ["--group-set", "api", String(repeating: "é", count: 255), "--json"],
            ["--stop-shell", "api", "--json", "bash_1"], ["--stop-shell", "api", id63, "--json"],
            ["--stop-shell", "api", "main", "--json"],   // serve passes it on: its dch refuses it
            ["--view-agent", "api", "a.B-9_", "--json"], ["--view-agent", "api", "--json", id63],
            ["--read-file", "api", "--json", "/Users/example/a b.txt"], ["--read-file", "api", "../x:y", "--json"],
            ["--read-file", "api", "./-x", "--json"], ["--read-file", "api", String(repeating: "p", count: 4096), "--json"],
            ["--tail", "api", "--agent", "a1", "--json"], ["--tail", "api", "--json", "--agent", "a1"], ["--tail", "api", "--shell", "main", "--json"],
        ]
        for argv in Self.good + more { XCTAssertNil(why(argv), "\(argv.map { $0.prefix(40) })") }
    }

    func testTheBadForms() {
        let id64 = String(repeating: "a", count: 64), noId = "wants an id as --ls-json lists it"
        let group = "--group-set takes a session name and one group, or --auto", noGroup = "--group-set wants a group name"
        let oneId = "--stop-shell takes a session name and one id", viewId = "--view-agent takes a session name and one id"
        let onePath = "--read-file takes a session name and one path"
        let noPath = "--read-file wants a path of 1 to 4096 bytes, no control characters"
        let one = "--tail takes a session name and one of --shell <id> and --agent <id>"
        let bad: [([String], String)] = [
            (["--restart", "api"], "--restart needs --include-agents"), (["--restart", "api", "--json"], "--restart needs --include-agents"),
            (["--restart", "api", "--json", "--json"], "--restart needs --include-agents"),
            (["--restart", "api", "--include-agents"], "--restart needs --json"),
            (["--restart", "api", "--include-agents", "--json", "--json"], "--restart has a word too many"),
            (["--restart", "api", "--include-agents", "--include-agents", "--json"], "--restart has a word too many"),
            (["--restart", "api", "--include-agents", "--json", "x"], "unexpected x after --restart"),
            (["--restart", "api", "", "--include-agents", "--json"], "unexpected  after --restart"),
            (["--restart", "api", "--include-agents", "--json", "--model", "opus"], "--model is not allowed with --restart"),
            (["--restart", "api", "--include-agents", "--json", "--no-message"], "--no-message is not allowed with --restart"),
            (["--restart", "api", "--include-agents", "--json", "--"], "-- is not allowed with --restart"),
            (["--group-set", "api"], group), (["--group-set", "api", "--json"], group), (["--group-set", "api", "a", "b", "--json"], group),
            (["--group-set", "api", "a", "--auto", "--json"], group), (["--group-set", "api", "--auto", "--auto", "--json"], group),
            (["--group-set", "api", "", "--json"], noGroup), (["--group-set", "api", "a\nb", "--json"], noGroup),
            (["--group-set", "api", "a\u{202e}b", "--json"], noGroup), (["--group-set", "api", String(repeating: "a", count: 256), "--json"], noGroup),
            (["--group-set", "api", "-x", "--json"], "-x is not allowed with --group-set"), (["--group-set", "api", "work"], "--group-set needs --json"),
            (["--group-set", "api", "work", "--json", "--json"], "--group-set has a word too many"),
            (["--stop-shell", "api", "--json"], oneId), (["--stop-shell", "api", "a", "b", "--json"], oneId), (["--stop-shell", "api", "a"], "--stop-shell needs --json"),
            (["--stop-shell", "api", "", "--json"], "--stop-shell \(noId)"), (["--stop-shell", "api", id64, "--json"], "--stop-shell \(noId)"),
            (["--stop-shell", "api", "a/b", "--json"], "--stop-shell \(noId)"), (["--stop-shell", "api", "a\n", "--json"], "--stop-shell \(noId)"),
            (["--stop-shell", "api", "é", "--json"], "--stop-shell \(noId)"),
            (["--stop-shell", "api", "-x", "--json"], "-x is not allowed with --stop-shell"),
            (["--stop-shell", "api", "a", "--json", "--json"], "--stop-shell has a word too many"),
            (["--view-agent", "api", "--json"], viewId), (["--view-agent", "api", "main", "a", "--json"], viewId),
            (["--view-agent", "api", "main"], "--view-agent needs --json"), (["--view-agent", "api", id64, "--json"], "--view-agent \(noId)"),
            (["--view-agent", "api", "main", "--json", "--json"], "--view-agent has a word too many"),
            (["--read-file", "api", "--json"], onePath), (["--read-file", "api", "a", "b", "--json"], onePath), (["--read-file", "api", "a"], "--read-file needs --json"),
            (["--read-file", "api", "", "--json"], noPath), (["--read-file", "api", String(repeating: "p", count: 4097), "--json"], noPath),
            (["--read-file", "api", String(repeating: "é", count: 2049), "--json"], noPath),
            (["--read-file", "api", "a\u{1b}b", "--json"], noPath), (["--read-file", "api", "a\u{7f}", "--json"], noPath),
            (["--read-file", "api", "a\u{85}", "--json"], noPath), (["--read-file", "api", "a\u{2066}b", "--json"], noPath),
            (["--read-file", "api", "a\u{200f}b", "--json"], noPath), (["--read-file", "api", "a\u{2028}b", "--json"], noPath),
            (["--read-file", "api", "-x", "--json"], "-x is not allowed with --read-file"),
            (["--read-file", "api", "a", "--json", "--json"], "--read-file has a word too many"),
            (["--tail", "api", "--json"], one), (["--tail", "api", "--shell", "a", "--agent", "b", "--json"], one),
            (["--tail", "api", "--shell", "a", "--shell", "b", "--json"], one), (["--tail", "api", "--shell", "a"], "--tail needs --json"),
            (["--tail", "api", "--shell"], "--shell \(noId)"), (["--tail", "api", "--shell", "--json"], "--shell \(noId)"),
            (["--tail", "api", "--agent", "", "--json"], "--agent \(noId)"), (["--tail", "api", "--agent", "-x", "--json"], "--agent \(noId)"),
            (["--tail", "api", "--agent", id64, "--json"], "--agent \(noId)"), (["--tail", "api", "--shell", "a/b", "--json"], "--shell \(noId)"),
            (["--tail", "api", "a", "--json"], "unexpected a after --tail"), (["--tail", "api", "--shell=a", "--json"], "--shell=a is not allowed with --tail"),
            (["--tail", "api", "--shell", "a", "--json", "--json"], "--tail has a word too many"),
            (["--tail", "api", "--shell", "a", "--json", "--follow"], "--follow is not allowed with --tail"),
        ]
        for (argv, text) in bad { XCTAssertEqual(why(argv), text, "\(argv.map { $0.prefix(40) })") }
    }

    /// No other flag, no other name, no other count, for each verb.
    func testEveryVerbRefusesTheSameFlagsNamesAndCounts() {
        for argv in Self.good {
            let verb = argv[0], tail = Array(argv.dropFirst(2))
            for w in ["-f", "--all", "--config", "-h", "--help"] {
                XCTAssertEqual(why(argv + [w]), "\(w) is not allowed", verb)
                XCTAssertEqual(why([verb, w] + tail), "\(w) is not allowed", "\(verb): as a name")
            }
            for w in ["--model", "--size", "--ansi", "--codex-config", "-", "--", "-k"] {
                XCTAssertEqual(why(argv + [w]), "\(w) is not allowed with \(verb)", verb)
            }
            for name in ["", "serve", "a/b", "a\nb", "a\u{202e}b", String(repeating: "n", count: 256)] {
                XCTAssertEqual(why([verb, name] + tail), "invalid session name", verb)
            }
            XCTAssertEqual(why([verb, "-x"] + tail), DchControlOps.dashNameRefusal, verb)
            XCTAssertEqual(why([verb, "studio:api"] + tail), DchCtl.localOnly, verb)
            XCTAssertEqual(why([verb, "studio:api"]), why([verb, "api"]), "\(verb): serve looks for the \":\" last")
            XCTAssertEqual(why([verb]), "a ctl request takes a verb and a session name", verb)
            XCTAssertEqual(why([verb] + Array(repeating: "a", count: 1024)), "too many arguments", verb)
        }
        for verb in ["--put-image", "--meta", "--env"] { XCTAssertEqual(why([verb, "api", "--json"]), "ctl does not run \(verb)") }
    }

    func testOnlyRestartIsBehindTheCreateGateAndAfterItsShape() {
        XCTAssertEqual(why(Self.good[0], create: false), "--restart is off on this host (needs dch serve --allow-create)")
        XCTAssertEqual(why(["--restart", "api", "--json"], create: false), "--restart needs --include-agents", "serve's order")
        for argv in Self.good.dropFirst() { XCTAssertNil(why(argv, create: false), argv[0]) }
    }

    func testTheTimeouts() {
        let ops = DchCtlOps()
        for verb in Self.verbs {
            XCTAssertEqual(ops.timeout(of: verb), ["--restart", "--view-agent"].contains(verb) ? 660 : 60, verb)
            XCTAssertEqual(ops.grace(of: verb), ["--restart", "--view-agent"].contains(verb) ? 660 : 2, verb)
            XCTAssertFalse(DchCtl.follows([verb, "api"]), verb)
        }
        XCTAssertEqual(DchCtl.finishing, ["--restart"])
    }

    // MARK: - The ops

    private static let versions: [([Int]?, [String])] = [
        (nil, []), ([1, 306, 9], []), ([1, 307, 0], ["ctl-manage"]), ([1, 308, 9], ["ctl-manage", "ctl-stdin"]),
        ([1, 309, 0], ["ctl-files", "ctl-manage", "ctl-stdin"]), ([1, 309, 9], ["ctl-files", "ctl-manage", "ctl-stdin"]),
        ([1, 310, 0], ["ctl-files", "ctl-manage", "ctl-put", "ctl-stdin", "ctl-tail"]),   // #3320: ctl-put, ctl-stdin
    ]

    /// An op is listed, and its verbs run, from the same version on; below it, and for an unknown one, an old serve's words.
    func testTheOpsAndTheVerbsFollowTheVersion() {
        for (dch, ops) in Self.versions {
            XCTAssertEqual(DchCtl.servedOps(dch), ops, "\(dch ?? [])")
            for argv in Self.good {
                let listed = ops.contains(DchCtl.served[argv[0]]?.op ?? "")
                XCTAssertEqual(why(argv, dch: dch), listed ? nil : "\(argv[0]) is not allowed", "\(dch ?? [])")
            }
        }
        XCTAssertEqual(Set(DchCtl.served.keys), Set(Self.verbs + ["--put-file", "--tell", "--interrupt"]))   // #3320: DchCtlInputTests'; #3334: DchCtlTellTests'
        XCTAssertNil(DchCtlOps().dch("/bin/echo"), "under XCTest no test probes a dch")
    }

    private func shim(_ path: String, compat: [Int]?) -> DchShimBackend {
        DchShimBackend(path: path, handshake: BackendInfo(interface: [1, 0], name: "test-shim", version: "0.1.0",
                                                          verbs: BackendInfo.required, compatDch: compat))
    }

    /// With a dch shim only its own compat_dch counts, for its own path: dch's version is never asked.
    func testAShimIsJudgedByItsCompatDch() {
        XCTAssertEqual(DchCtl.version(of: "/x/dch", shim: nil, probe: { $0 == "/x/dch" ? Self.new : nil }), Self.new)
        let never: (String) -> [Int]? = { XCTFail("probed \($0)"); return Self.new }
        XCTAssertNil(DchCtl.version(of: "/x/shim", shim: shim("/x/shim", compat: nil), probe: never))
        XCTAssertNil(DchCtl.version(of: "/x/shim", shim: DchShimBackend(path: "/x/shim", handshake: nil), probe: never))
        XCTAssertNil(DchCtl.version(of: "/x/dch", shim: shim("/x/shim", compat: Self.new), probe: never), "another path")
        XCTAssertEqual(DchCtl.version(of: "/x/shim", shim: shim("/x/shim", compat: [1, 307, 0]), probe: never), [1, 307, 0])
    }

    // MARK: - On a connection

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = [], n = 0
        func add(_ f: Data) { lock.withLock { frames.append(f) } }
        func close() { lock.withLock { n += 1 } }
        var all: [Data] { lock.withLock { frames } }
        var closes: Int { lock.withLock { n } }
    }

    private func rig(_ path: String?, dch: [Int]?) -> (conn: DchConnection, queue: DispatchQueue, box: Box) {
        let queue = DispatchQueue(label: "test.dchconn.served"), box = Box(), sock = tempDir("served-sock").path
        let conn = DchConnection(conn: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), listener: .plain, queue: queue,
                                 log: Logger(subsystem: "test", category: "dch"), onClose: { @Sendable _ in box.close() })
        conn.sendOverride = { box.add($0) }
        conn.ctl.path = { path }
        conn.ctl.dch = { $0 == nil || $0 == path ? dch : nil }   // nil: the hello asks
        conn.ctl.env = { ["DCH_SOCKET_DIR": sock, "PATH": "/usr/bin:/bin"] }
        conn.ctl.after = { _, _ in }
        conn.clipboard.enabled = { false }
        conn.commands.enabled = { false }
        conn.listSessions = { [] }
        conn.kill = { _ in }
        conn.rename = { _, _ in nil }
        conn.spawn = { _, _, _, _, _, _ in throw PtyChild.PtyError.forkFailed }
        addTeardownBlock { queue.sync { conn.close() } }
        return (conn, queue, box)
    }

    /// Writes its argv, a word a line, to $D/argv.
    private func fake() throws -> (path: String, argv: () -> String?) {
        let dir = tempDir("served-fake"), path = dir.appendingPathComponent("dch").path
        try "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(dir.path)/argv'; printf '{}\\n'\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return (path, { try? String(contentsOf: dir.appendingPathComponent("argv"), encoding: .utf8) })
    }

    @discardableResult
    private func wait(_ secs: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date() + secs
        while Date() < end { if cond() { return true }; usleep(20_000) }
        return cond()
    }

    private func object(_ f: Data?) -> [String: Any] {
        f.flatMap { (try? JSONSerialization.jsonObject(with: $0.dropFirst(5))) as? [String: Any] } ?? [:]
    }

    func testTheHelloListsTheOpsOfTheDchCtlRuns() {
        for (dch, ops) in Self.versions {
            let r = rig("/x/dch", dch: dch)
            r.queue.sync { r.conn.ingest(DchFrame.encode(DchFrame.machineInfo, [])) }
            XCTAssertTrue(wait(20) { !r.box.all.isEmpty })
            let info = object(r.box.all.first), listed = info["ops"] as? [String] ?? []
            XCTAssertEqual(listed.filter { $0.hasPrefix("ctl") }.sorted(), (["ctl", "ctl-cancel", "ctl-groups"] + ops).sorted(), "\(dch ?? [])")
            XCTAssertEqual(info["proto"] as? String, "1.1")
        }
        let off = DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, ctl: false, served: ["ctl-tail"])["ops"] as? [String] ?? []
        XCTAssertFalse(off.contains { $0.hasPrefix("ctl") }, "none without ctl")
    }

    func testEachVerbReachesDchWordForWord() throws {
        for argv in Self.good {
            let f = try fake(), r = rig(f.path, dch: Self.new), hands = DchGroupRenameTests.Lines()
            let argvFile = URL(fileURLWithPath: f.path).deletingLastPathComponent().appendingPathComponent("argv").path
            r.conn.groupHost.byHand = { hands.add(FileManager.default.fileExists(atPath: argvFile) ? "after dch" : "before dch") }
            r.queue.sync { r.conn.ingest(DchFrame.encode(DchFrame.ctl, json: ["argv": argv])) }
            XCTAssertTrue(wait(20) { r.box.all.last == DchCtl.exitFrame(0) }, argv[0])
            XCTAssertEqual(f.argv(), argv.joined(separator: "\n") + "\n")
            XCTAssertEqual(hands.all, argv[0] == "--group-set" ? ["before dch"] : [], "#3384: \(argv[0])")
            XCTAssertEqual(r.box.closes, 0, "warm: \(argv[0])")
        }
    }

    /// One 0x13 and the FIN, and no child: an op not listed, no dch at all, a bad form, create off, a "cwd".
    func testARefusedVerbStartsNoChild() throws {
        func refused(_ argv: [String], _ text: String, dch: [Int]? = DchCtlServedTests.new, path: Bool = true, create: Bool = true, cwd: String? = nil) throws {
            let f = try fake(), r = rig(path ? f.path : nil, dch: dch)
            r.conn.createAllowed = { create }
            var o: [String: Any] = ["argv": argv]
            o["cwd"] = cwd
            r.queue.sync { r.conn.ingest(DchFrame.encode(DchFrame.ctl, json: o)) }
            XCTAssertTrue(wait(20) { r.box.closes == 1 }, "the FIN: \(argv[0])")
            XCTAssertEqual(r.box.all.count, 1, argv[0])
            XCTAssertEqual(r.box.all.first?.first, DchFrame.error, argv[0])
            XCTAssertEqual(object(r.box.all.first)["message"] as? String, text, argv[0])
            XCTAssertNil(f.argv(), "nothing ran: \(argv[0])")
        }
        for argv in Self.good {
            try refused(argv, "\(argv[0]) is not allowed", dch: [1, 306, 9])
            try refused(argv, "\(argv[0]) is not allowed", dch: nil)
            try refused(argv, "\(argv[0]) is not allowed", path: false)
            try refused(argv, "cwd is only for --spawn", cwd: "/")
        }
        try refused(Self.good[0], DchCtl.restartOff, create: false)
        try refused(["--tail", "api", "--json"], "--tail takes a session name and one of --shell <id> and --agent <id>")
    }

    /// Bytes that are no UTF-8, a NUL and a lone surrogate never get as far as a path: the request is unreadable.
    func testAPathThatIsNoTextIsUnreadable() throws {
        func answer(_ path: [UInt8]) throws -> String? {
            let f = try fake(), r = rig(f.path, dch: Self.new)
            let raw = Array(#"{"argv":["--read-file","api",""#.utf8) + path + Array(#"","--json"]}"#.utf8)
            r.queue.sync { r.conn.ingest(DchFrame.encode(DchFrame.ctl, raw)) }
            XCTAssertTrue(wait(20) { r.box.closes == 1 })
            XCTAssertNil(f.argv(), "nothing ran")
            return object(r.box.all.first)["message"] as? String
        }
        XCTAssertEqual(try answer([0x61, 0xff, 0x62])?.hasPrefix("malformed ctl request"), true)
        for escaped in [#"a\u0000b"#, #"a\ud800b"#] { XCTAssertEqual(try answer(Array(escaped.utf8)), DchCtl.unreadable, escaped) }
    }
}
