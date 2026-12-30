import Darwin
import Network
import OSLog
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
import ProsperTerminal

/// #3334: Prosper's own server takes a voice message (--tell, op ctl-tell, dch 1.315.0), the guarded Escape (--interrupt,
/// op ctl-interrupt) and --recent on --xray (op xray-recent), both dch 1.316.0, as dch serve does (ctl_argv and ctl_xray,
/// rframe.c@v1.315.0 and @45e19819). Every "dch" is a /bin/sh fake in a tempDir().
final class DchCtlTellTests: XCTestCase {
    private static let tellDch = [1, 315, 0], new = [1, 316, 0]
    private static let tell = ["--tell", "api", "--id", "m1", "--kind", "voice", "-", "--json"]
    private static let interrupt = ["--interrupt", "api", "--json"]
    private static let shape = "--tell takes a session name, --id <id>, --kind <kind>, - and --json, each once"
    private static let noWord = "--tell takes no other word: the text goes on stdin"

    private func why(_ argv: [String], _ stdin: Int? = nil, create: Bool = true, dch: [Int]? = DchCtlTellTests.new) -> String? {
        DchCtl.refusal(argv, create: create, dch: dch, stdin: stdin)
    }

    // MARK: - The forms

    func testTellsForms() {
        func rest(_ head: [String]) -> [String] { head + Self.tell.dropFirst(2) }
        func more(_ words: [String]) -> [String] { Self.tell + words }
        let id32 = String(repeating: "a", count: 32), id33 = String(repeating: "a", count: 33), bad = "wants 1 to 32 of A-Z a-z 0-9 . _ -, not starting with -"
        // the words after the name in any order, as serve
        for argv in [Self.tell, ["--tell", "api", "--json", "-", "--kind", "voice", "--id", "m1"], ["--tell", "api", "--id", id32, "--kind", "A.z_9-", "-", "--json"],
                     ["--tell", "a b", "--id", ".x", "--kind", "_", "-", "--json"]] {
            XCTAssertNil(why(argv, 1), "\(argv)")
            XCTAssertNil(why(argv, 1, create: false), "not behind the create gate")
        }
        let refused: [([String], String)] = [
            (["--tell"], "a ctl request takes a verb and a session name"), (["--tell", "api"], Self.shape),
            (["--tell", "api", "--kind", "voice", "-", "--json"], Self.shape), (["--tell", "api", "--id", "m1", "-", "--json"], Self.shape),
            (["--tell", "api", "--id", "m1", "--kind", "voice", "--json"], Self.shape), (["--tell", "api", "--id", "m1", "--kind", "voice", "-"], Self.shape),
            (more(["--json"]), Self.shape), (more(["-"]), Self.shape), (more(["--id", "m1"]), Self.shape), (more(["--kind", "voice"]), Self.shape),
            (["--tell", "api", "--id", "m1", "--id", "m2", "-", "--json"], Self.shape), (["--tell", "api", "--id", "m1", "--kind", "voice", "-", "-"], Self.shape),
            (["--tell", "api", "--id"], "--id \(bad)"), (["--tell", "api", "--id", id33, "--kind", "voice", "-", "--json"], "--id \(bad)"),
            (["--tell", "api", "--id", "-a", "--kind", "voice", "-", "--json"], "--id \(bad)"), (["--tell", "api", "--id", "", "--kind", "voice", "-", "--json"], "--id \(bad)"),
            (["--tell", "api", "--id", "é", "--kind", "voice", "-", "--json"], "--id \(bad)"), (["--tell", "api", "--id", "a:b", "--kind", "voice", "-", "--json"], "--id \(bad)"),
            (["--tell", "api", "--id", "m1", "--kind", "a b", "-", "--json"], "--kind \(bad)"), (["--tell", "api", "--id", "m1", "--kind", "a\n", "-", "--json"], "--kind \(bad)"),
            (["--tell", "mac", "api", "--id", "m1", "--kind", "voice", "-", "--json"], Self.noWord), (rest(["--tell", "api", "--host", "mac"]), Self.noWord),
            (rest(["--tell", "--host", "mac", "api"]), DchControlOps.dashNameRefusal),
            (more(["my secret words"]), Self.noWord), (more(["--my-secret"]), Self.noWord), (more([""]), Self.noWord), (more(["--"]), Self.noWord),
            (rest(["--tell", "mac:api"]), DchCtl.localOnly), (rest(["--tell", "serve"]), "invalid session name"),
            (rest(["--tell", "a/b"]), "invalid session name"),
        ]
        for (argv, text) in refused { XCTAssertEqual(why(argv, 1), text, "\(argv)") }
    }

    func testTellsCountOfBytes() {
        for n in [1, 12_001] { XCTAssertNil(why(Self.tell, n), "\(n)") }
        for n in [nil, 0, -1, 12_002, Int.max, Int.min] as [Int?] {
            XCTAssertEqual(why(Self.tell, n), "--tell wants \"stdin\" with 1 to 12001 bytes", "\(n ?? -9)")
        }
    }

    func testInterruptsForms() {
        XCTAssertNil(why(Self.interrupt))
        XCTAssertNil(why(Self.interrupt, create: false), "not behind the create gate")
        let refused: [([String], String)] = [
            (["--interrupt"], "a ctl request takes a verb and a session name"), (["--interrupt", "api"], "--interrupt needs --json"),
            (["--interrupt", "api", "--json", "--json"], "--interrupt has a word too many"), (["--interrupt", "api", "--json", "x"], "unexpected x after --interrupt"),
            (["--interrupt", "mac", "api", "--json"], "unexpected api after --interrupt"), (["--interrupt", "api", "--host", "mac", "--json"], "--host is not allowed with --interrupt"),
            (["--interrupt", "api", "-f", "--json"], "-f is not allowed"), (["--interrupt", "mac:api", "--json"], DchCtl.localOnly),
            (["--interrupt", "--json", "api"], DchControlOps.dashNameRefusal),
        ]
        for (argv, text) in refused { XCTAssertEqual(why(argv), text, "\(argv)") }
        for n in [0, 1] { XCTAssertEqual(why(Self.interrupt, n), "--interrupt takes no stdin") }
    }

    func testRecentsForms() {
        func recent(_ after: [String], _ dch: [Int]? = DchCtlTellTests.new) -> String? { DchCtl.refusal(["--xray", "api"] + after, create: false, xrayDch: dch) }
        let alone = "--recent takes --json and --follow only", unlisted = "--recent is not allowed with --xray"
        for after in [["--recent", "--json"], ["--json", "--recent"], ["--follow", "--recent", "--json"], ["--recent", "--follow", "--tasks", "--memory", "--schedules", "--json"]] {
            XCTAssertNil(recent(after), "\(after)")
            XCTAssertEqual(recent(after, Self.tellDch), unlisted, "\(after)")
            // An unknown dch has no --schedules either; the first flag it lacks is named.
            XCTAssertEqual(recent(after, nil), after.contains("--schedules") ? "--schedules is not allowed with --xray" : unlisted, "\(after)")
        }
        for after in [["--tasks"], ["--memory"], ["--questions"], ["--schedules"], ["--prompts"], ["--refs"], ["--clear"], ["--search", "ab"], ["--ref", "#1"],
                      ["--chapter", "c1"], ["--answer", "q1", "yes"], ["--since", "2h"]] {
            XCTAssertEqual(recent(["--recent"] + after + ["--json"]), alone, "\(after)")
        }
        XCTAssertEqual(recent(["--recent"]), DchCtl.xrayNeedsJSON)
        XCTAssertEqual(recent(["--recent", "--recent", "--json"]), "--recent twice")
        XCTAssertEqual(recent(["--recent", "5", "--json"]), "unexpected 5 after --xray")
        XCTAssertEqual(DchCtl.refusal(["--xray", "mac:api", "--recent", "--json"], create: true, xrayDch: Self.new), DchCtl.localOnly)
        XCTAssertFalse(DchCtl.saysRecent(["--xray", "api", "--ref", "--recent", "--json"]), "a value, no flag")
    }

    func testTheOpsAndTheLimits() {
        for (dch, listed) in [(nil, []), ([1, 314, 0], []), ([1, 315, 0], ["ctl-tell"]), ([1, 316, 0], ["ctl-interrupt", "ctl-tell"])] as [([Int]?, [String])] {
            XCTAssertEqual(DchCtl.servedOps(dch).filter { ["ctl-interrupt", "ctl-tell"].contains($0) }, listed, "\(dch ?? [])")
            XCTAssertEqual(why(Self.tell, 1, dch: dch), listed.contains("ctl-tell") ? nil : "--tell is not allowed", "\(dch ?? [])")
            XCTAssertEqual(why(Self.interrupt, dch: dch), listed.contains("ctl-interrupt") ? nil : "--interrupt is not allowed", "\(dch ?? [])")
        }
        let ops = DchCtlOps()
        for argv in [Self.tell, Self.interrupt] {
            XCTAssertEqual(ops.timeout(for: argv), 60)
            XCTAssertEqual(ops.grace(for: argv), 2)
        }
        XCTAssertFalse(ops.xrayRecent(), "under XCTest no test probes a dch")
    }

    // MARK: - On a connection

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [Data] = [], n = 0, set: [TimeInterval] = []
        func add(_ f: Data) { lock.withLock { frames.append(f) } }
        func close() { lock.withLock { n += 1 } }
        func arm(_ d: TimeInterval) { lock.withLock { set.append(d) } }
        var all: [Data] { lock.withLock { frames } }
        var finals: [Data] { all.filter { $0.first == DchFrame.ctlExit || $0.first == DchFrame.error } }
        var out: Data { all.filter { $0.first == DchFrame.ctlStdout }.reduce(Data()) { $0 + $1.dropFirst(5) } }
        var closes: Int { lock.withLock { n } }
        var timers: [TimeInterval] { lock.withLock { set } }
    }

    private struct Rig {
        let conn: DchConnection, queue: DispatchQueue, box: Box
        func send(_ frames: Data...) { queue.sync { for f in frames { conn.ingest(f) } } }
    }

    private func rig(_ path: String, dch: [Int]? = DchCtlTellTests.new, subsystem: String = "test") -> Rig {
        let queue = DispatchQueue(label: "test.dchconn.tell"), box = Box(), sock = tempDir("tell-sock").path
        let conn = DchConnection(conn: NWConnection(host: "127.0.0.1", port: 9, using: .tcp), listener: .plain, queue: queue,
                                 log: Logger(subsystem: subsystem, category: "dch"), onClose: { @Sendable _ in box.close() })
        conn.sendOverride = { box.add($0) }
        conn.puts = DchPuts()
        conn.ctl.path = { path }
        conn.ctl.dch = { _ in dch }
        conn.ctl.xray = { true }
        conn.ctl.xrayDch = { dch }
        conn.ctl.shim = { nil }
        conn.ctl.env = { ["DCH_SOCKET_DIR": sock, "PATH": "/usr/bin:/bin"] }
        conn.ctl.after = { d, _ in box.arm(d) }
        conn.clipboard.enabled = { false }
        conn.commands.enabled = { false }
        conn.listSessions = { [] }
        conn.kill = { _ in }
        conn.rename = { _, _ in nil }
        conn.spawn = { _, _, _, _, _, _ in throw PtyChild.PtyError.forkFailed }
        addTeardownBlock { queue.sync { conn.close() } }
        return Rig(conn: conn, queue: queue, box: box)
    }

    private struct Fake {
        let path: String, dir: URL
        func text(_ name: String) -> String? { data(name).map { String(decoding: $0, as: UTF8.self) } }
        func data(_ name: String) -> Data? { try? Data(contentsOf: dir.appendingPathComponent(name)) }
        var pid: pid_t? { text("pid").flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        var terms: Int { (text("sig") ?? "").split(separator: "\n").count }
    }

    private static let line = #"{"id":"m1","kind":"voice","stored":true,"told":{"session":"api","via":"native","ok":true}}"#
    private static let copies = #"/bin/cat > "$D/in"; echo "${DCH_STDIN_LEN-none}" > "$D/len"; printf '%s\n' '"# + line + "'"
    private static let never = "while :; do /bin/sleep 0.05; done"

    /// $D/argv, a word a line; $D/env; $D/pid; a "term" line in $D/sig per SIGTERM (then exit 143); then `body`.
    private func fake(_ body: String = copies) throws -> Fake {
        let dir = tempDir("tell-fake"), f = Fake(path: dir.appendingPathComponent("dch").path, dir: dir)
        try """
            #!/bin/sh
            D='\(dir.path)'
            trap 'echo term >> "$D/sig"; exit 143' TERM
            printf '%s\\n' "$@" > "$D/argv"
            /usr/bin/env > "$D/env"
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

    private static func ask(_ argv: [String], _ n: Any? = nil) -> Data {
        var o: [String: Any] = ["argv": argv]
        o["stdin"] = n
        return DchFrame.encode(DchFrame.ctl, json: o)
    }
    private static func bytes(_ d: Data) -> Data { DchFrame.encode(DchFrame.ctlStdin, [UInt8](d)) }
    private static let ok = DchCtl.exitFrame(0), input = DchCtl.exitFrame(2, why: "input"), cancelled = DchCtl.exitFrame(2, why: "cancel")

    func testTheTextReachesDchByteForByte() throws {
        let cyrillic = Data("Пусни го\n\tслед обяд.\n".utf8)
        // the second cut is in the middle of a letter
        for (text, cuts) in [(Data("x".utf8), []), (Data(repeating: 0x61, count: 12_001), [5000]), (cyrillic, [1, 4]), (cyrillic, [])] as [(Data, [Int])] {
            let f = try fake(), r = rig(f.path)
            r.conn.createAllowed = { false }
            r.send(Self.ask(Self.tell, text.count))
            var from = 0
            for to in cuts + [text.count] { r.send(Self.bytes(text.subdata(in: from..<to))); from = to }
            XCTAssertTrue(wait { !r.box.finals.isEmpty })
            XCTAssertEqual(r.box.finals, [Self.ok])
            XCTAssertTrue(f.data("in") == text, "\(text.count) bytes, exact")
            XCTAssertEqual(f.text("len"), "\(text.count)\n")
            XCTAssertEqual(f.text("argv"), Self.tell.joined(separator: "\n") + "\n")
            XCTAssertEqual(String(decoding: r.box.out, as: UTF8.self), Self.line + "\n")
            XCTAssertTrue(r.box.timers.contains(60))
            XCTAssertEqual(r.box.closes, 0, "warm")
        }
    }

    func testEachExitComesBackWithItsLine() throws {
        for code in [0, 2, 3, 4, 6] as [Int32] {
            let f = try fake(#"/bin/cat > /dev/null; printf '%s\n' '{"why":"made up"}'; exit "# + "\(code)"), r = rig(f.path)
            r.send(Self.ask(Self.tell, 2), Self.bytes(Data("hi".utf8)))
            XCTAssertTrue(wait { !r.box.finals.isEmpty })
            XCTAssertEqual(r.box.finals, [DchCtl.exitFrame(code)])
            XCTAssertEqual(String(decoding: r.box.out, as: UTF8.self), "{\"why\":\"made up\"}\n", "\(code)")
        }
        for (code, line) in [(0, #"{"session":"api","ok":true}"#), (3, #"{"session":"api","ok":false,"why":"prompt"}"#)] as [(Int32, String)] {
            let f = try fake("printf '%s\\n' '\(line)'; exit \(code)"), r = rig(f.path)
            r.conn.createAllowed = { false }
            r.send(Self.ask(Self.interrupt))
            XCTAssertTrue(wait { !r.box.finals.isEmpty })
            XCTAssertEqual(r.box.finals, [DchCtl.exitFrame(code)])
            XCTAssertEqual(String(decoding: r.box.out, as: UTF8.self), line + "\n")
            XCTAssertEqual(f.text("argv"), "--interrupt\napi\n--json\n")
        }
    }

    func testRecentReachesDchWordForWord() throws {
        for argv in [["--xray", "api", "--recent", "--json"], ["--xray", "api", "--follow", "--recent", "--json"]] {
            let f = try fake("printf '{}\\n'"), r = rig(f.path)
            r.send(Self.ask(argv))
            XCTAssertTrue(wait { r.box.finals == [Self.ok] })
            XCTAssertEqual(f.text("argv"), argv.joined(separator: "\n") + "\n")
        }
    }

    /// One 0x13, the FIN and no child.
    func testARefusedRequestStartsNothing() throws {
        func refused(_ frame: Data, _ message: String, _ change: (Rig) -> Void = { _ in }) throws {
            let f = try fake(), r = rig(f.path)
            change(r)
            r.send(frame, Self.bytes(Data("x".utf8)))
            XCTAssertTrue(wait { r.box.closes == 1 }, message)
            XCTAssertEqual(r.box.all, [DchControlOps.error(message)])
            XCTAssertNil(f.pid, "nothing ran")
        }
        let words = Self.tell.map { "\"\($0)\"" }.joined(separator: ",")
        for raw in ["1.5", "true"] { try refused(DchFrame.encode(DchFrame.ctl, Array(#"{"argv":[\#(words)],"stdin":\#(raw)}"#.utf8)), DchCtl.unreadable) }
        for n in [nil, 0, -1, 12_002] as [Int?] { try refused(Self.ask(Self.tell, n), "--tell wants \"stdin\" with 1 to 12001 bytes") }
        try refused(Self.ask(Self.interrupt, 1), "--interrupt takes no stdin")
        // swapped between the hello and the run: the dch at the very path decides
        let old: (Rig) -> Void = { r in r.conn.ctl.dch = { $0 == nil ? Self.new : [1, 314, 0] } }
        try refused(Self.ask(Self.tell, 1), "--tell is not allowed", old)
        try refused(Self.ask(Self.interrupt), "--interrupt is not allowed", old)
        let recent = Self.ask(["--xray", "api", "--recent", "--json"])
        try refused(recent, "--recent is not allowed with --xray") { $0.conn.ctl.xrayDch = { Self.tellDch } }
        // a dch shim's own `xray` verb says nothing of its flags
        let shim = Self.shim([1, 316, 0], xray: true)
        try refused(recent, "--recent is not allowed with --xray") { $0.conn.ctl.shim = { shim } }
    }

    private static func shim(_ compat: [Int]?, xray: Bool = false) -> DchShimBackend {
        DchShimBackend(path: "/x/shim", handshake: BackendInfo(interface: [1, 0], name: "test-shim", version: "0.1.0",
                                                               verbs: BackendInfo.required.union(xray ? ["xray"] : []), compatDch: compat))
    }

    func testTheHelloFollowsTheDch() throws {
        func listed(_ change: (Rig) -> Void) throws -> [String] {
            let r = rig("/x/dch")
            change(r)
            r.send(DchFrame.encode(DchFrame.machineInfo, []))
            XCTAssertTrue(wait { !r.box.all.isEmpty })
            let info = try JSONSerialization.jsonObject(with: XCTUnwrap(r.box.all.first).dropFirst(5)) as? [String: Any]
            return (info?["ops"] as? [String] ?? []).filter { ["ctl-tell", "ctl-interrupt", "xray-recent"].contains($0) }.sorted()
        }
        for (dch, ops) in [([1, 314, 0], []), ([1, 315, 0], ["ctl-tell"]), ([1, 316, 0], ["ctl-interrupt", "ctl-tell", "xray-recent"])] as [([Int], [String])] {
            XCTAssertEqual(try listed { r in r.conn.ctl.dch = { _ in dch }; r.conn.ctl.xrayDch = { dch } }, ops, "\(dch)")
        }
        XCTAssertEqual(try listed { $0.conn.ctl.xray = { false } }, ["ctl-interrupt", "ctl-tell"], "no xray, no xray-recent")
        for (compat, ops) in [(nil, []), ([1, 315, 0], ["ctl-tell"]), ([1, 316, 0], ["ctl-interrupt", "ctl-tell"])] as [([Int]?, [String])] {
            let shim = Self.shim(compat, xray: true)
            XCTAssertEqual(try listed { r in
                r.conn.ctl.shim = { shim }
                r.conn.ctl.dch = { DchCtl.version(of: $0 ?? "/x/shim", shim: shim, probe: { _ in Self.new }) }
            }, ops, "a shim, compat_dch \(compat ?? [])")
        }
    }

    // MARK: - Lifecycle

    func testAChildThatNeverReadsIsCancelled() throws {
        let f = try fake(Self.never), r = rig(f.path)
        r.send(Self.ask(Self.tell, 12_001), Self.bytes(Data(repeating: 1, count: 12_001)))
        XCTAssertTrue(wait { f.pid != nil })
        r.send(DchFrame.encode(DchFrame.ctlCancel, []))
        XCTAssertTrue(wait { r.box.finals == [Self.cancelled] })
        XCTAssertEqual(f.terms, 1)
    }

    /// A short text is never told as a whole one: an "ok" without all N is "input", another exit stands.
    func testAChildThatEndsBeforeTheTextIsWhole() throws {
        for (code, frame) in [(0, Self.input), (3, DchCtl.exitFrame(3))] as [(Int, Data)] {
            let f = try fake("exit \(code)"), r = rig(f.path)
            r.send(Self.ask(Self.tell, 10), Self.bytes(Data("half".utf8)))
            XCTAssertTrue(wait { !r.box.finals.isEmpty })
            r.send(Self.bytes(Data("late".utf8)))
            XCTAssertEqual(r.box.finals, [frame], "\(code)")
        }
    }

    func testACloseInTheMiddleNeverLooksWhole() throws {
        let f = try fake(), r = rig(f.path)
        r.send(Self.ask(Self.tell, 100), Self.bytes(Data("half".utf8)))
        XCTAssertTrue(wait { f.text("in") == "half" })
        r.queue.sync { r.conn.close() }
        XCTAssertTrue(wait { f.terms == 1 })
        XCTAssertNil(f.text("len"), "it did not go on with half a text")
        XCTAssertEqual(r.box.finals, [])
    }

    /// Busy, its bytes dropped; a surplus byte cuts; and after each the connection takes a normal request.
    func testBusySurplusAndThenANormalRequest() throws {
        let f = try fake(#"case "$1" in --tell) /bin/cat > "$D/in"; while [ ! -e "$D/go" ]; do /bin/sleep 0.02; done;; esac"#), r = rig(f.path)
        r.send(Self.ask(Self.tell, 2), Self.bytes(Data("hi".utf8)))
        XCTAssertTrue(wait { f.text("in") == "hi" })
        r.send(Self.ask(Self.tell, 3), Self.bytes(Data("two".utf8)))
        usleep(100_000)
        XCTAssertEqual(r.box.finals, [DchCtl.busy])
        FileManager.default.createFile(atPath: f.dir.appendingPathComponent("go").path, contents: nil)
        XCTAssertTrue(wait { r.box.finals == [DchCtl.busy, Self.ok] })
        XCTAssertEqual(f.text("in"), "hi")
        r.send(Self.ask(["--status", "api"]))
        XCTAssertTrue(wait { r.box.finals == [DchCtl.busy, Self.ok, Self.ok] })
        XCTAssertEqual(f.text("argv"), "--status\napi\n")

        let g = try fake(), s = rig(g.path)
        s.send(Self.ask(Self.tell, 3), Self.bytes(Data("ab".utf8)))
        XCTAssertTrue(wait { g.text("in") == "ab" })
        s.send(Self.bytes(Data("cd".utf8)))
        XCTAssertTrue(wait { s.box.finals == [Self.input] })
        s.send(Self.ask(Self.interrupt))
        XCTAssertTrue(wait { s.box.finals == [Self.input, Self.ok] })
        XCTAssertEqual(s.box.closes, 0)
    }

    // MARK: - What the child and the log see

    /// A Prosper started inside a session: dch refuses --tell and --interrupt while DCH_SESSION is set.
    func testNoMarkOfASessionReachesTheChild() throws {
        for name in ["DCH_SESSION", "DCH_SESSIONS", "DCH_SESSION_CWD"] { overrideProcessEnv(name, "made-up") }
        XCTAssertNil(DchCommand.remoteEnv()["DCH_SESSION"])
        for argv in [Self.tell, Self.interrupt] {
            let f = try fake(), r = rig(f.path), sock = tempDir("tell-sock").path
            // only these names of the real environment: the fake writes what it gets to a file
            r.conn.ctl.env = {
                ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("DCH_SESSION") }.merging(["DCH_SOCKET_DIR": sock, "PATH": "/usr/bin:/bin"]) { $1 }
            }
            XCTAssertGreaterThanOrEqual(r.conn.ctl.env().count, 5, "the marks are there before")
            if argv == Self.tell { r.send(Self.ask(argv, 1), Self.bytes(Data("x".utf8))) } else { r.send(Self.ask(argv)) }
            XCTAssertTrue(wait { r.box.finals == [Self.ok] })
            let names = (f.text("env") ?? "").split(separator: "\n")
            XCTAssertTrue(names.contains("DCH_SOCKET_DIR=\(sock)"))
            XCTAssertFalse(names.contains { $0.hasPrefix("DCH_SESSION") }, argv[0])
        }
    }

    /// The log has the verb and N; never the text, the id, the kind or the session, not after a refusal either.
    func testTheLogHasTheVerbAndTheCountOnly() throws {
        let subsystem = "test.tell.\(UUID().uuidString)", f = try fake(), r = rig(f.path, subsystem: subsystem)
        let argv = ["--tell", "madeupname", "--id", "madeupid", "--kind", "madeupkind", "-", "--json"], text = Data("madeuptext".utf8)
        r.send(Self.ask(argv, text.count), Self.bytes(text))
        XCTAssertTrue(wait { r.box.finals == [Self.ok] })
        let bad = rig(f.path, subsystem: subsystem)
        bad.send(Self.ask(argv + ["madeuptext"], text.count), Self.bytes(text))
        XCTAssertTrue(wait { bad.box.closes == 1 })
        XCTAssertFalse(String(decoding: bad.box.all.reduce(Data(), +), as: UTF8.self).contains("madeup"), "nor in the refusal")
        let store = try OSLogStore(scope: .currentProcessIdentifier), from = store.position(date: Date() - 60)
        func lines() throws -> [String] {
            try store.getEntries(at: from, matching: NSPredicate(format: "subsystem == %@", subsystem)).map(\.composedMessage)
        }
        XCTAssertTrue(wait { ((try? lines()) ?? []).contains("ctl --tell: 10 bytes of stdin") })
        XCTAssertEqual(try lines(), ["ctl --tell: 10 bytes of stdin"])
    }
}
