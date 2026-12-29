import Darwin
import Network
import os
import XCTest
@testable import ProsperApp
import ProsperTerminal
import ProsperEngineKernel
@testable import ProsperDCH

/// #838: the remote-frames "ctl" op (0x30 → 0x31/0x32 chunks, then 0x33). The "dch" every test runs
/// is a /bin/sh script in a tempDir(), never dch; frames go to sendOverride, the NWConnection never
/// starts. Children are killed by the pids they record, never by name.
final class DchCtlTests: XCTestCase {
    private final class Frames: @unchecked Sendable {
        let lock = NSLock()
        var all: [Data] = []
    }

    private struct Rig {
        let conn: DchConnection
        let queue: DispatchQueue
        let frames: Frames
        let closes: Recorder
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { t } }
        func advance(_ s: TimeInterval) { lock.withLock { t += s } }
    }

    /// #856: DchCtlOps.after's recorder: each armed timeout's delay and its fire, run only by hand.
    /// One never armed reads nil and fires nothing, so a failing test fails instead of trapping.
    private final class Timers: @unchecked Sendable {
        private let lock = NSLock()
        private var armed: [(delay: TimeInterval, fire: @Sendable () -> Void)] = []
        func add(_ d: TimeInterval, _ f: @escaping @Sendable () -> Void) { lock.withLock { armed.append((d, f)) } }
        var count: Int { lock.withLock { armed.count } }
        func delay(_ i: Int) -> TimeInterval? { lock.withLock { armed.indices.contains(i) ? armed[i].delay : nil } }
        func fire(_ i: Int) { lock.withLock { armed.indices.contains(i) ? armed[i].fire : nil }?() }
    }

    /// #1012: the signals CodexHarness.sendSignal sent one group (probes left out), each with its send time and
    /// the finals out at that instant.
    private final class Signals: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(sig: Int32, at: Date, finals: Int)] = []
        func add(_ sig: Int32, finals: Int) { lock.withLock { log.append((sig, Date(), finals)) } }
        var all: [(sig: Int32, at: Date, finals: Int)] { lock.withLock { log } }
    }

    /// #1024: every signal CodexHarness.sendSignal sends (probes left out), with its pid and send time, forwarded so
    /// the fake is really signalled. No queue.sync in it: term's SIGTERM is sent on the connection queue.
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(pid: pid_t, sig: Int32, at: Date)] = []
        func add(_ pid: pid_t, _ sig: Int32) { lock.withLock { log.append((pid, sig, Date())) } }
        /// The ones to `pid` or its group.
        func of(_ pid: pid_t) -> [(pid: pid_t, sig: Int32, at: Date)] { lock.withLock { log.filter { $0.pid == pid || $0.pid == -pid } } }
    }

    private func record() -> Sent {
        let sent = Sent(), saved = CodexHarness.sendSignal
        CodexHarness.sendSignal = { pid, sig in
            if sig != 0 { sent.add(pid, sig) }
            return Darwin.kill(pid, sig)
        }
        addTeardownBlock { CodexHarness.sendSignal = saved }
        return sent
    }

    /// #1024: a close's or 0x34's signals off the seam: a SIGTERM to dch, then a SIGKILL to its group at least
    /// `grace` (less 0.1 s) after it. Load only delays the SIGKILL's send, so this cannot fail falsely.
    private func termThenKill(_ sent: Sent, _ dch: pid_t, grace: TimeInterval, _ what: String) {
        let s = sent.of(dch)
        XCTAssertEqual(s.map { $0.pid }, [dch, -dch], "dch, then its group: \(what)")
        XCTAssertEqual(s.map { $0.sig }, [SIGTERM, SIGKILL], "a SIGTERM, then a SIGKILL: \(what)")
        if s.count == 2, let term = s.first, let kill = s.last {
            XCTAssertGreaterThanOrEqual(kill.at.timeIntervalSince(term.at), grace - 0.1, "the SIGKILL the grace after the SIGTERM: \(what)")
        }
    }

    private func rig(_ script: String? = nil, timeout: TimeInterval = 60, agentTimeout: TimeInterval = 660,
                     cap: Int = 8 << 20, reached: Recorder? = nil, timers: Timers? = nil,
                     host: String = "127.0.0.1", sock: String? = nil, follows: DchFollows? = nil) -> Rig {
        let queue = DispatchQueue(label: "test.dchconn.ctl")
        let frames = Frames(), closes = Recorder()
        let conn = DchConnection(conn: NWConnection(host: .init(host), port: 9, using: .tcp), listener: .plain, queue: queue,
                                 log: Logger(subsystem: "test", category: "dch"), onClose: { @Sendable _ in closes.add() })
        conn.sendOverride = { f in frames.lock.withLock { frames.all.append(f) } }
        let sock = sock ?? tempDir("ctl-sock").path
        if let follows { conn.follows = follows }
        conn.ctl.path = { reached?.add(); return script }
        conn.ctl.env = { ["DCH_SOCKET_DIR": sock, "PATH": "/usr/bin:/bin"] }
        conn.ctl.timeout = timeout
        conn.ctl.agentTimeout = agentTimeout
        conn.ctl.cap = cap
        if let timers { conn.ctl.after = { timers.add($0, $1) } }
        conn.clipboard.enabled = { false }
        conn.commands.enabled = { false }
        // QA #688 F2: every default that forks dch (DchCommand.dchPath, against the real socket dir) is seamed.
        conn.listSessions = { [] }
        conn.kill = { _ in }
        conn.rename = { _, _ in nil }
        conn.spawn = { _, _, _, _, _, _ in throw PtyChild.PtyError.forkFailed }
        addTeardownBlock { queue.sync { conn.close() } }
        return Rig(conn: conn, queue: queue, frames: frames, closes: closes)
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    /// A fake dch: `body` after a shebang, with $D its own dir. Every pid it writes to $D/pid or
    /// $D/kid is SIGKILLed at teardown if still alive.
    private func fake(_ body: String) throws -> (path: String, dir: URL) {
        let dir = tempDir("ctl-fake")
        let path = dir.appendingPathComponent("dch").path
        try "#!/bin/sh\nD='\(dir.path)'\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        addTeardownBlock {
            for f in ["pid", "kid"] {
                if let s = try? String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8),
                   let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1, Darwin.kill(pid, 0) == 0 {
                    Darwin.kill(pid, SIGKILL)
                }
            }
        }
        return (path, dir)
    }

    private static func ctl(_ argv: [String], _ extra: [String: Any] = [:]) -> Data {
        DchFrame.encode(DchFrame.ctl, json: extra.merging(["argv": argv]) { $1 })
    }
    private static func type(_ f: Data) -> UInt8 { f[f.startIndex] }
    private static func body(_ f: Data) -> Data { f.subdata(in: (f.startIndex + 5)..<f.endIndex) }
    private static func object(_ f: Data?) -> [String: Any] {
        f.flatMap { (try? JSONSerialization.jsonObject(with: body($0))) as? [String: Any] } ?? [:]
    }

    private func all(_ r: Rig) -> [Data] { r.frames.lock.withLock { r.frames.all } }
    private func send(_ r: Rig, _ frame: Data) { r.queue.sync { r.conn.ingest(frame) } }
    private func bytes(_ r: Rig, _ type: UInt8) -> Data {
        all(r).filter { Self.type($0) == type }.map(Self.body).reduce(Data(), +)
    }
    private func finals(_ r: Rig) -> [Data] {
        all(r).filter { [DchFrame.ctlExit, DchFrame.error].contains(Self.type($0)) }
    }

    @discardableResult
    private func wait(_ secs: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date() + secs
        while Date() < end { if cond() { return true }; usleep(20_000) }
        return cond()
    }

    private func pid(_ dir: URL, _ name: String) -> pid_t? {
        var p: pid_t?
        wait(10) {
            p = (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return p != nil
        }
        return p
    }

    /// The pid a fake recorded, read once (no wait): nil when it never got that far.
    private func recorded(_ dir: URL) -> pid_t? {
        (try? String(contentsOf: dir.appendingPathComponent("pid"), encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// Polls to the first probe that finds `pid` gone. #1012: a Date() right after it is never before the death, so
    /// "that Date() is at least the grace" cannot fail falsely under load (load can only make a too-early kill pass),
    /// and it fails a kill before the grace on a host that polls in time: the grace tests' "not sooner", no liveness sample.
    private func dead(_ pid: pid_t?, _ secs: TimeInterval = 10) -> Bool {
        guard let pid else { return false }
        return wait(secs) { Darwin.kill(pid, 0) != 0 }
    }

    // MARK: - The allowlist

    func testAllowlistMatrix() {
        let ok: [[String]] = [
            ["--read", "alpha"], ["--read", "alpha", "--ansi"], ["--read", "alpha", "--cursor", "--ansi"],
            ["--read", "alpha", "--recent"], ["--read", "alpha", "--recent", "40", "--ansi"],
            ["--read", "alpha", "--recent", "65535"], ["--read", "alpha", "--recent", "00001"], ["--read", "alpha", "--recent", "--ansi"],
            ["--send", "alpha", "hello", "-k", "x"], ["--send", "alpha", "--", "-k"], ["--send", "alpha", "-"],
            ["--run", "alpha", "ls", "-la"], ["--keys", "alpha", "ctrl+c", "up"],
            ["--follow", "alpha"], ["--status", "alpha"], ["-k", "alpha"], ["-d", "alpha"],
            ["-m", "alpha", ""], ["-m", "alpha", "--all"],
            ["--spawn", "alpha"], ["--spawn", "alpha", "--", "/bin/sh", "-c", "x"], ["--spawn", "alpha", "claude"],
            ["--history", "--json"],
            ["--revive", "alpha", "--json"], ["--revive", "work.1700000000.json", "--as", "alpha-2", "--no-message", "--json"],
            ["--pin", "alpha", "beta", "--json"], ["--unpin", "alpha", "--json"], ["--forget", "alpha", "--json"],
            ["--forget", "--all", "--json"], ["--stop", "alpha", "beta", "--json"],
            ["--say", "alpha", "--json", "--", "carry", "on"], ["--say", "alpha", "--json", "--", "-k"],
            ["--send", "alpha"] + Array(repeating: "w", count: 1022),
            ["--read", String(repeating: "n", count: 255)], ["--read", "naïve é"],
        ]
        for argv in ok { XCTAssertNil(DchCtl.refusal(argv, create: true), "\(argv)") }
        let refused: [([String], String)] = [
            ([], "ctl needs a verb and its arguments"), (["--status"], "ctl needs a verb and its arguments"),
            (["--config", "x"], "ctl does not run --config"), (["serve", "--bind"], "ctl does not run serve"),
            (["-h", "x"], "ctl does not run -h"), (["--help", "x"], "ctl does not run --help"),
            (["--restart", "alpha"], "ctl does not run --restart"), (["--meta", "alpha", "{}"], "ctl does not run --meta"),
            (["-kl", "x"], "ctl does not run -kl"), (["--wait", "alpha"], "ctl does not run --wait"),
            (["--read", "alpha", "--config"], "ctl does not allow --config with --read"),
            (["--read", "alpha", "x"], "ctl does not allow x with --read"),
            (["--read", "alpha", "--recent", "5x"], "--recent wants 1..65535 lines"),
            (["--read", "alpha", "--recent", "0"], "--recent wants 1..65535 lines"),
            (["--read", "alpha", "--recent", "65536"], "--recent wants 1..65535 lines"),
            (["--read", "alpha", "--recent", "000001"], "--recent wants 1..65535 lines"),
            (["--send", "alpha"] + Array(repeating: "w", count: 1023), "too many arguments"),
            (["--read", "serve"], "invalid session name"), (["--pin", "serve", "--json"], "invalid session name"),
            (["--read", "alpha", "-h"], "ctl does not allow -h with --read"),
            (["--send", "alpha", "-k", "beta"], "ctl does not allow -k with --send"),
            (["--run", "alpha", "--config", "x"], "ctl does not allow --config with --run"),
            (["--keys", "alpha", "--ls-json"], "ctl does not allow --ls-json with --keys"),
            (["--spawn", "alpha", "--size", "80x24"], "ctl does not allow --size with --spawn"),
            (["--spawn", "alpha", "--env", "A=1"], "ctl does not allow --env with --spawn"),
            (["--follow", "alpha", "-k"], "--follow takes nothing after the session name"),
            (["--status", "alpha", "beta"], "--status takes nothing after the session name"),
            (["-k", "alpha", "beta"], "-k takes nothing after the session name"),
            (["-d", "alpha", "--all"], "-d takes nothing after the session name"),
            (["-m", "alpha", "a", "b"], "-m takes a session name and an alias"),
            (["-m", "alpha"], "-m takes a session name and an alias"),
            (["--history"], "ctl needs a verb and its arguments"), (["--history", "alpha"], "--history takes only --json"),
            (["--history", "--json", "-f"], "--history takes only --json"),
            (["--revive", "--all", "--json"], DchControlOps.dashNameRefusal),
            (["--revive", "alpha", "-f"], "ctl does not allow -f with --revive"),
            (["--revive", "alpha", "--as"], "--as needs a session name"),
            (["--revive", "alpha", "--as", "-x"], DchControlOps.dashNameRefusal),
            (["--revive", "alpha", "--as", "a/b"], "invalid session name"),
            (["--pin", "alpha", "-f"], "ctl does not allow -f with --pin"),
            (["--pin", "--all", "--json"], "ctl does not allow --all with --pin"),
            (["--forget", "alpha", "-f", "--json"], "ctl does not allow -f with --forget"),
            (["--forget", "--json"], "--forget takes session names, or --all"),
            (["--forget", "alpha", "--all", "--json"], "--forget takes session names, or --all"),
            (["--pin", "--json"], "--pin needs a session name"),
            (["--revive", "alpha"], "--revive needs --json"), (["--revive", "alpha", "--as", "b", "--no-message"], "--revive needs --json"),
            (["--pin", "alpha"], "--pin needs --json"), (["--unpin", "alpha"], "--unpin needs --json"),
            (["--forget", "alpha"], "--forget needs --json"), (["--forget", "--all"], "--forget needs --json"),
            (["--stop", "alpha", "beta"], "--stop needs --json"), (["--say", "alpha", "--", "hi"], "--say needs --json"),
            (["--say", "alpha", "--", "--json"], "--say needs --json"),
            (["--stop", "--all"], "ctl does not allow --all with --stop"),
            (["--stop", "alpha", "a/b"], "invalid session name"),
            (["--say", "alpha", "hi"], "--say needs -- before its text"),
            (["--say", "alpha", "--json", "hi"], "--say needs -- before its text"),
            (["--say", "--all", "--", "hi"], DchControlOps.dashNameRefusal),
            (["--read", "-alpha"], DchControlOps.dashNameRefusal), (["-k", "--all"], DchControlOps.dashNameRefusal),
            (["--read", ""], "invalid session name"), (["--read", "a/b"], "invalid session name"),
            (["--read", "a\u{1b}[2J"], "invalid session name"), (["--read", "a\u{7f}"], "invalid session name"),
            (["--read", "a\u{85}"], "invalid session name"), (["--read", "a\u{202e}b"], "invalid session name"),
            (["--read", "a\u{2066}b"], "invalid session name"), (["--read", "a\u{2069}"], "invalid session name"),
            (["--read", String(repeating: "n", count: 256)], "invalid session name"),
        ]
        for (argv, why) in refused { XCTAssertEqual(DchCtl.refusal(argv, create: true), why, "\(argv)") }
    }

    /// #2176: the phone's Agents and Shells tabs read ctl ["--ls-json"] (prosper-ios XrayLists.sessionLists). Exactly
    /// that runs, create on or off; any word after it is refused, a name or a flag (--remote dials on, --follow streams).
    func testLsJsonAloneIsAllowedAndNothingAfterIt() {
        for create in [true, false] {
            XCTAssertTrue(DchCtl.refusal(["--ls-json"], create: create) == nil, "create \(create)")
            for (argv, why) in [(["--ls-json", "x"], "unexpected x after --ls-json"),
                                (["--ls-json", "api-qa", "y"], "unexpected api-qa after --ls-json"),
                                (["--ls-json", "--remote"], "--remote is not allowed with --ls-json"),
                                (["--ls-json", "--follow"], "--follow is not allowed with --ls-json"),
                                (["--ls-json", "--json"], "--json is not allowed with --ls-json"),
                                // rframe.c:934-937: ctl_never words and --all drop the " with <verb>"
                                (["--ls-json", "-f"], "-f is not allowed"),
                                (["--ls-json", "serve"], "serve is not allowed"),
                                (["--ls-json", "--all"], "--all is not allowed"),
                                // rframe.c:938: a[0] == '-' is a flag, a lone "-" included
                                (["--ls-json", "-"], "- is not allowed with --ls-json"),
                                // rframe.c:939-940 "%.60s": 70 bytes cut at 60
                                (["--ls-json", String(repeating: "a", count: 70)],
                                 "unexpected \(String(repeating: "a", count: 60)) after --ls-json"),
                                // rframe.c:939 "%.60s": byte 60 splits the 2-byte "é"; the Mac drops the torn scalar (as xrayShown does)
                                (["--ls-json", String(repeating: "a", count: 59) + "éé"],
                                 "unexpected \(String(repeating: "a", count: 59)) after --ls-json"),
                                // rframe.c:938-939: a flag word is cut the same way
                                (["--ls-json", "-" + String(repeating: "b", count: 69)],
                                 "-\(String(repeating: "b", count: 59)) is not allowed with --ls-json")] {
                XCTAssertEqual(DchCtl.refusal(argv, create: create), why, "\(argv) create \(create)")
            }
        }
        XCTAssertFalse(DchCtl.follows(["--ls-json"]), "the normal timeout and cap")
        XCTAssertEqual(DchCtlOps().timeout(of: "--ls-json"), 60)
        XCTAssertTrue(DchCtl.secret(["--ls-json"]).stdin == nil, "stdin /dev/null")
        XCTAssertEqual(DchCtl.secret(["--ls-json"]).argv, ["--ls-json"])
    }

    /// #2177: every argv prosper-ios (ae885ed) sends on the ctl op (0x30, ctl and ctlStream), written out as the phone builds
    /// it, passes the allowlist. The phone sends no create flag (only {"argv"}); this Mac's createAllowed is true, and no
    /// form is --spawn or --revive, so both settings pass. --xray forms against a dch that has every gated flag.
    func testEveryPhoneArgvShapePassesTheAllowlist() {
        let dch = [1, 225, 0]
        let forms: [[String]] = [
            ["--ls-json"],   // XrayLists.swift:282 (Agents, Shells)
            ["--xray", "api", "--prompts", "--json", "--limit", "500"],   // XrayLists.swift:131 (+:130)
            ["--xray", "api", "--refs", "--json", "--limit", "500"],   // XrayLists.swift:132 (+:130)
            ["--xray", "api", "--json"],   // XrayLists.swift:135 (corpus fallback)
            ["--xray", "api", "--tasks", "--json"],   // XrayLists.swift:143 (kind :72)
            ["--xray", "api", "--questions", "--json"],   // XrayLists.swift:143 (kind :73)
            ["--xray", "api", "--memory", "--json"],   // XrayLists.swift:143 (kind :74)
            ["--xray", "api", "--schedules", "--json"],   // XrayLists.swift:143 (kind :75)
            ["--xray", "api", "--json", "--follow", "--tasks", "--memory", "--schedules"],   // XrayLists.swift:255 (ctlStream)
            ["--xray", "api", "--answer", "q-1", "yes, ship it\n\tthanks", "--json"],   // XrayLists.swift:410 (sent :381)
            ["--xray", "api", "--chapter", "c:12", "--json"],   // XrayCorpus.swift:25
            ["--xray", "api", "--ref", "DchCtl.refusal", "--json"],   // XrayCorpus.swift:28
            ["--xray", "api", "--search", "allowlist", "--json"],   // XrayCorpus.swift:31
        ]
        XCTAssertEqual(forms.count, 13)
        for argv in forms {
            for create in [true, false] {
                let why = DchCtl.refusal(argv, create: create, xrayDch: argv.first == "--xray" ? dch : nil)
                XCTAssertTrue(why == nil, "\(argv) create \(create): \(why ?? "")")
            }
        }
    }

    func testSpawnAndReviveNeedCreate() {
        for argv in [["--spawn", "alpha"], ["--spawn", "alpha", "--", "/bin/sh"], ["--revive", "alpha", "--json"]] {
            XCTAssertEqual(DchCtl.refusal(argv, create: false), DchCtl.createOff, "\(argv)")
            XCTAssertNil(DchCtl.refusal(argv, create: true), "\(argv)")
        }
        for argv in [["--read", "alpha"], ["--send", "alpha", "x"], ["--history", "--json"], ["--forget", "--all", "--json"]] {
            XCTAssertNil(DchCtl.refusal(argv, create: false), "only --spawn and --revive start a process: \(argv)")
        }
    }

    /// dch dea6fd4: the child dch reads a name with ':' as host:name and dials the next host with
    /// this Mac's identity. Every name position refuses ':'; free text and -m's alias keep it.
    func testAColonNameIsLocalOnly() {
        let refused: [[String]] = [
            ["--read", "h:a"], ["--send", "h:a", "x"], ["--run", "h:a", "ls"], ["--keys", "h:a", "up"], ["--follow", "h:a"],
            ["--status", "h:a"], ["-k", "h:a"], ["-m", "h:a", "A"], ["-d", "h:a"], ["--spawn", "h:a", "--", "/bin/sh"],
            ["--revive", "h:a", "--json"], ["--revive", "alpha", "--as", "h:a", "--json"], ["--revive", "alpha", "--as", ":", "--json"],
            ["--pin", "alpha", "h:a", "--json"], ["--unpin", "h:a", "--json"], ["--forget", "alpha", "h:a", "--json"],
            ["--stop", "h:a", "beta", "--json"], ["--say", "h:a", "--json", "--", "x"], ["--xray", "h:a", "--json"],
            ["--read", ":a"], ["--read", "a:"],
        ]
        for argv in refused { XCTAssertEqual(DchCtl.refusal(argv, create: true), DchCtl.localOnly, "\(argv)") }
        XCTAssertEqual(DchCtl.refusal(["--read", "h:a/b"], create: true), "invalid session name", "name_ok first, as dch")
        let text: [[String]] = [
            ["--send", "alpha", "h:a"], ["--send", "alpha", "--", "h:a"], ["--run", "alpha", "ssh", "h:a"], ["--keys", "alpha", "a:b"],
            ["--say", "alpha", "--json", "--", "h:a"], ["--spawn", "alpha", "h:a"], ["--spawn", "alpha", "--", "/bin/sh", "-c", "h:a"],
            ["-m", "alpha", "h:a"], ["--xray", "alpha", "--ref", "h:a", "--json"], ["--xray", "alpha", "--chapter", "c:1", "--json"],
        ]
        for argv in text { XCTAssertNil(DchCtl.refusal(argv, create: true), "\(argv)") }
    }

    func testCwdMustBeAnAbsoluteExistingDirectoryAndOnlyForSpawn() throws {
        let dir = tempDir("ctl-cwd")
        let file = dir.appendingPathComponent("f")
        try Data().write(to: file)
        XCTAssertNil(DchCtl.cwdRefusal(nil, verb: "--spawn"))
        XCTAssertNil(DchCtl.cwdRefusal(dir.path, verb: "--spawn"))
        XCTAssertNil(DchCtl.cwdRefusal("/", verb: "--spawn"))
        for bad in [file.path, dir.appendingPathComponent("missing").path, "relative/dir", "", 7, ["/"]] as [Any] {
            XCTAssertEqual(DchCtl.cwdRefusal(bad, verb: "--spawn"), DchCtl.noDirectory, "\(bad)")
        }
        XCTAssertEqual(DchCtl.cwdRefusal(dir.path, verb: "--read"), "cwd is only for --spawn")
    }

    /// amendments 3 and 4: --xray's four read-only forms; each flag once, in any order; none behind
    /// create. --chapter takes an anchor, --ref 1-256 bytes with no control, --budget-ms 50-300.
    func testXrayAllowlist() {
        let long = String(repeating: "r", count: 256), anchor = String(repeating: "a", count: 128)
        let ok: [[String]] = [
            ["--xray", "alpha", "--json"], ["--xray", "alpha", "--ref", "why did it stop", "--json"],
            ["--xray", "alpha", "--json", "--ref", "x"], ["--xray", "alpha", "--ref", "x", "--full", "--json"],
            ["--xray", "alpha", "--ref", "x", "--scope", "session", "--full", "--json"],
            ["--xray", "alpha", "--scope", "project", "--ref", "x", "--json"], ["--xray", "alpha", "--ref", "x", "--scope", "all", "--json"],
            ["--xray", "alpha", "--ref", "naïve é ✓", "--json"], ["--xray", "alpha", "--ref", long, "--json"],
            ["--xray", "alpha", "--ref", "x", "--budget-ms", "50", "--json"], ["--xray", "alpha", "--budget-ms", "300", "--ref", "x", "--json"],
            ["--xray", "alpha", "--follow", "--json"], ["--xray", "alpha", "--json", "--follow"],
            ["--xray", "alpha", "--chapter", "0", "--json"], ["--xray", "alpha", "--chapter", "c3:turn_12.a-b", "--json"],
            ["--xray", "alpha", "--chapter", "-1", "--json"], ["--xray", "alpha", "--chapter", anchor, "--json"],
        ]
        for argv in ok {
            XCTAssertNil(DchCtl.refusal(argv, create: true), "\(argv)")
            XCTAssertNil(DchCtl.refusal(argv, create: false), "not behind create: \(argv)")
        }
        let scope = "bad scope", needsJSON = "--xray needs --json (the view is client-side only)"
        let withRef = "--scope, --full and --budget-ms come with --ref"
        let exclusion = "--ref, --search, --tasks, --memory, --questions, --follow, --chapter and --clear exclude each other"
        let refused: [([String], String)] = [
            (["--xray", "alpha"], needsJSON), (["--xray", "alpha", "--ref", "x"], needsJSON),
            (["--xray", "alpha", "--json", "-k"], "-k is not allowed with --xray"),
            (["--xray", "alpha", "--json", "--config"], "--config is not allowed"),
            (["--xray", "alpha", "--json", "x"], "unexpected x after --xray"),
            (["--xray", "alpha", "--json", "--all"], "--all is not allowed"),
            (["--xray", "alpha", "--json", "--"], "-- is not allowed with --xray"),
            (["--xray", "alpha", "--scope", "session", "--json"], withRef),
            (["--xray", "alpha", "--full", "--json"], withRef),
            (["--xray", "alpha", "--follow", "--full", "--json"], withRef),
            (["--xray", "alpha", "--budget-ms", "100", "--json"], withRef),
            (["--xray", "alpha", "--ref", "x", "--scope", "global", "--json"], scope),
            (["--xray", "alpha", "--ref", "x", "--scope", "Session", "--json"], scope),
            (["--xray", "alpha", "--ref", "x", "--scope", "", "--json"], scope),
            (["--xray", "alpha", "--ref", "x", "--scope", "--json"], needsJSON),
            (["--xray", "alpha", "--ref", "x", "--json", "--scope"], "--scope needs a value"),
            (["--xray", "alpha", "--json", "--chapter"], "--chapter needs a value"),
            (["--xray", "alpha", "--ref", "x", "--follow", "--json"], exclusion),
            (["--xray", "alpha", "--follow", "--chapter", "1", "--json"], exclusion),
            (["--xray", "alpha", "--json", "--json"], "--json twice"),
            (["--xray", "alpha", "--ref", "x", "--ref", "y", "--json"], "--ref twice"),
            (["--xray", "-alpha", "--json"], DchControlOps.dashNameRefusal), (["--xray", "--json"], DchControlOps.dashNameRefusal),
            (["--xray", "a/b", "--json"], "invalid session name"), (["--xray"], "ctl needs a verb and its arguments"),
        ]
        for (argv, why) in refused { XCTAssertEqual(DchCtl.refusal(argv, create: true), why, "\(argv)") }
        for bad in ["", anchor + "a", "a b", "a/b", "é", "a\n", " 1", "+3", "a,b", "~x", "a\u{0}"] {
            XCTAssertEqual(DchCtl.refusal(["--xray", "alpha", "--chapter", bad, "--json"], create: true), DchCtl.anchorShape, bad.debugDescription)
        }
        for bad in ["", long + "r", String(repeating: "é", count: 129), "a\u{1b}[2J", "a\u{7f}", "a\u{85}", "a\u{9b}", "a\nb", "a\tb", "a\u{0}",
                    "a\u{200e}", "a\u{200f}", "a\u{202a}", "a\u{202e}b", "a\u{2066}", "a\u{2069}"] {
            XCTAssertEqual(DchCtl.refusal(["--xray", "alpha", "--ref", bad, "--json"], create: true), DchCtl.refText, bad.debugDescription)
        }
        // R1348-i1: red with the hasPrefix("-") guard gone ("-" and "-x" pass refOK); the phone path's stdin is /dev/null
        for bad in ["-", "-x", "-k", "--follow", "--json"] {
            XCTAssertEqual(DchCtl.refusal(["--xray", "alpha", "--ref", bad, "--json"], create: true), "not a ref", bad.debugDescription)
        }
        XCTAssertNil(DchCtl.refusal(["--xray", "alpha", "--ref", "a-b", "--json"], create: true), "a dash inside the text runs")
        for bad in ["49", "301", "0", "", "1e2", "-50", "100.0", "abc", "\u{FF15}0", "1000", "99999999999999999999",
                    "18446744073709551716"] {   // #1881: 2^64 + 100, read as 100 if the clamp at 1000 is gone
            XCTAssertEqual(DchCtl.refusal(["--xray", "alpha", "--ref", "x", "--budget-ms", bad, "--json"], create: true), DchCtl.budgetRange,
                           bad.debugDescription)
        }
        for good in ["0050", "00100", "300", "0000000000000000000300"] {   // dch's digit run: any length, clamped at 1000, then 50...300
            XCTAssertNil(DchCtl.refusal(["--xray", "alpha", "--ref", "x", "--budget-ms", good, "--json"], create: true), good)
        }
        XCTAssertTrue(DchCtl.follows(["--xray", "alpha", "--follow", "--json"]))
        XCTAssertTrue(DchCtl.follows(["--follow", "alpha"]))
        XCTAssertFalse(DchCtl.follows(["--xray", "alpha", "--json"]))
        XCTAssertFalse(DchCtl.follows(["--xray", "alpha", "--ref", "--follow", "--json"]), "a --ref text, not the flag")
        XCTAssertEqual(DchCtlOps().timeout(of: "--xray"), 60, "--ref and the rest: 60 s")
    }

    /// amendment 3: "xray" is in ops only while the dch ctl runs has --xray: #1357 (P9) gates it at 1.91.0, the first
    /// dch whose serve ctl_xray lets --follow take --tasks and --memory as `.xray` does (rframe.c:676@v1.91.0).
    func testXrayOpsFollowTheDchVersion() {
        XCTAssertFalse(DchCtl.hasXray(nil))
        XCTAssertFalse(DchCtl.hasXray([1, 41, 0]))
        XCTAssertEqual(DchCtl.xrayMinDch, [1, 91, 0])
        XCTAssertFalse(DchCtl.hasXray([1, 78, 0]), "1.78.0's serve refuses --follow --tasks (rframe.c:673-680)")
        XCTAssertFalse(DchCtl.hasXray([1, 90, 99]))
        XCTAssertTrue(DchCtl.hasXray([1, 99, 0]), "the bundled DCH_TAG")
        XCTAssertTrue(DchCtl.hasXray(DchCtl.xrayMinDch))
        XCTAssertTrue(DchCtl.hasXray([999, 0, 1]))
        XCTAssertFalse(DchCtlOps().xray(), "off under XCTest: no test probes a dch")
        func ops(_ xray: Bool) -> [String] {
            DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, xray: xray)["ops"] as? [String] ?? []
        }
        XCTAssertFalse(ops(false).contains("xray"))
        XCTAssertTrue(ops(true).contains("xray"))
        XCTAssertTrue(ops(false).contains("ctl"))
        for on in [false, true] {
            let r = rig()
            r.conn.ctl.xray = { on }
            send(r, DchFrame.encode(DchFrame.machineInfo, []))
            XCTAssertTrue(wait(5) { all(r).contains { Self.type($0) == DchFrame.machineInfoResp } })
            let info = Self.object(all(r).first { Self.type($0) == DchFrame.machineInfoResp })
            XCTAssertEqual((info["ops"] as? [String] ?? []).contains("xray"), on, "the 0x08 reply follows the gate")
        }
    }

    /// amendment 3: while the gate is off, a well-formed --xray is one 0x13 and runs nothing; on, it runs.
    /// #841: that 0x13 is a refusal, so the FIN follows it (dch 1.42 golden 32).
    func testXrayIsRefusedWhileTheHostLacksIt() throws {
        let f = try fake("printf '%s\\n' \"$@\" > \"$D/argv\"; printf '{\"chapter\":0}\\n'")
        let r = rig(f.path)
        r.conn.ctl.xray = { false }
        send(r, Self.ctl(["--xray", "alpha", "--chapter", "0", "--json"]))
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        XCTAssertEqual(all(r).count, 1)
        XCTAssertEqual(Self.object(finals(r).first)["message"] as? String, DchCtl.xrayOff)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("argv").path), "nothing ran")
        XCTAssertTrue(wait(5) { r.closes.count == 1 }, "the FIN follows the refusal")
        let on = rig(f.path)
        on.conn.ctl.xray = { true }
        send(on, Self.ctl(["--xray", "alpha", "--chapter", "0", "--json"]))
        XCTAssertTrue(wait(5) { finals(on).count == 1 })
        XCTAssertEqual(Self.object(finals(on).last) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(on.closes.count, 0, "a ctl that ran leaves the connection warm")
        XCTAssertEqual(bytes(on, DchFrame.ctlStdout), Data("{\"chapter\":0}\n".utf8))
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "--xray\nalpha\n--chapter\n0\n--json\n")
    }

    /// #2496 (3c): with a dch shim, the phone's "xray" op and its --xray follow the shim's `xray` verb (dch's version does
    /// not count, no compat_dch needed): listed, the shim gets `xray NAME FORM...` at its own path (never the ctl path,
    /// never dch); not listed, "xray" leaves ops and an --xray is one 0x13 with nothing run.
    func testXrayGoesToTheShimsXrayVerbOnlyWhenItOffersIt() throws {
        let f = try fake("printf '%s\\n' \"$@\" > \"$D/argv\"; printf '{\"chapter\":0}\\n'")
        let ctlPath = try fake("printf '%s\\n' \"$@\" > \"$D/argv\"; exit 9")
        let info = { (verbs: Set<String>) in
            BackendInfo(interface: [1, 0], name: "test-shim", version: "0.1.0", verbs: BackendInfo.required.union(verbs), compatDch: nil)
        }
        let offered = DchShimBackend(path: f.path, handshake: info(["xray"]))
        let core = DchShimBackend(path: f.path, handshake: info([]))
        for (shim, on) in [(offered, true), (core, false)] {
            let r = rig(ctlPath.path)
            r.conn.ctl.xray = { !on }   // dch's own gate says the opposite: the shim's verb decides
            r.conn.ctl.shim = { shim }
            XCTAssertEqual(r.conn.ctl.xrayOffered(), on)
            send(r, DchFrame.encode(DchFrame.machineInfo, []))
            XCTAssertTrue(wait(5) { all(r).contains { Self.type($0) == DchFrame.machineInfoResp } })
            let info = Self.object(all(r).first { Self.type($0) == DchFrame.machineInfoResp })
            XCTAssertEqual((info["ops"] as? [String] ?? []).contains("xray"), on, "the 0x08 reply follows the shim's verb")
        }
        let off = rig(ctlPath.path)
        off.conn.ctl.shim = { core }
        send(off, Self.ctl(["--xray", "alpha", "--chapter", "0", "--json"]))
        XCTAssertTrue(wait(5) { !finals(off).isEmpty })
        XCTAssertEqual(Self.object(finals(off).first)["message"] as? String, DchCtl.xrayOff)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("argv").path), "nothing ran")
        let on = rig(ctlPath.path)
        on.conn.ctl.xray = { false }
        on.conn.ctl.shim = { offered }
        send(on, Self.ctl(["--xray", "alpha", "--chapter", "0", "--json"]))
        XCTAssertTrue(wait(5) { finals(on).count == 1 })
        XCTAssertEqual(Self.object(finals(on).last) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(bytes(on, DchFrame.ctlStdout), Data("{\"chapter\":0}\n".utf8))
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "xray\nalpha\n--chapter\n0\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ctlPath.dir.appendingPathComponent("argv").path), "the ctl path never ran")
        let none = rig(f.path)
        none.conn.ctl.xray = { true }
        none.conn.ctl.shim = { nil }
        XCTAssertTrue(none.conn.ctl.xrayOffered(), "no shim: dch's gate, as before")
    }

    /// #2169: --prompts, --refs and --limit run only while the host dch is 1.223.0 or later (DchCtlOps.xrayDch); below it they
    /// are refused as an old dch words them, nothing runs, and an existing read still runs.
    func testXrayPromptsFlagsFollowTheDchVersion() throws {
        let f = try fake("printf '%s\\n' \"$@\" > \"$D/argv\"; printf '[]\\n'")
        let off = rig(f.path)
        off.conn.ctl.xray = { true }
        off.conn.ctl.xrayDch = { [1, 222, 0] }
        send(off, Self.ctl(["--xray", "alpha", "--prompts", "--limit", "5", "--json"]))
        XCTAssertTrue(wait(5) { off.closes.count == 1 })
        XCTAssertEqual(Self.object(all(off).first)["message"] as? String, "--prompts is not allowed with --xray")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("argv").path), "nothing ran")
        let old = rig(f.path)
        old.conn.ctl.xray = { true }
        old.conn.ctl.xrayDch = { [1, 222, 0] }
        send(old, Self.ctl(["--xray", "alpha", "--tasks", "--json"]))
        XCTAssertTrue(wait(5) { finals(old).count == 1 })
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "--xray\nalpha\n--tasks\n--json\n")
        let on = rig(f.path)
        on.conn.ctl.xray = { true }
        on.conn.ctl.xrayDch = { [1, 223, 0] }
        send(on, Self.ctl(["--xray", "alpha", "--refs", "--limit", "5", "--json"]))
        XCTAssertTrue(wait(5) { finals(on).count == 1 })
        XCTAssertEqual(Self.object(finals(on).last) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "--xray\nalpha\n--refs\n--limit\n5\n--json\n")
        XCTAssertTrue(DchCtlOps().xrayDch() == nil, "off under XCTest: no test probes a dch")
    }

    /// #2172: the phone's --questions and --answer reach dch while the host dch is 1.171.0 / 1.189.0 or later
    /// (DchCtlOps.xrayDch); below it --questions is refused as that dch words it, nothing runs, and an existing read runs.
    /// r2: the fake holds dch's contract (dch.c:20943-20954@v1.224.0): `--answer <qid> -` with the text on stdin, else
    /// "bad usage", exit 2. Red on r1, which ran the text in argv with stdin /dev/null.
    func testXrayQuestionsAndAnswerFollowTheDchVersion() throws {
        let f = try fake("""
            printf '%s\\n' "$@" > "$D/argv"; /bin/cat > "$D/stdin"
            while [ $# -gt 0 ]; do
              if [ "$1" = --answer ] && [ "$3" != - ]; then echo 'dch: bad usage: --answer <qid> - (the answer on stdin)' >&2; exit 2; fi
              shift
            done
            printf '[]\\n'
            """)
        let stdin = { try String(contentsOf: f.dir.appendingPathComponent("stdin"), encoding: .utf8) }
        let off = rig(f.path)
        off.conn.ctl.xray = { true }
        off.conn.ctl.xrayDch = { [1, 170, 0] }
        send(off, Self.ctl(["--xray", "alpha", "--questions", "--json"]))
        XCTAssertTrue(wait(5) { off.closes.count == 1 })
        XCTAssertEqual(Self.object(all(off).first)["message"] as? String, "--questions is not allowed with --xray")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("argv").path), "nothing ran")
        let old = rig(f.path)
        old.conn.ctl.xray = { true }
        old.conn.ctl.xrayDch = { [1, 170, 0] }
        send(old, Self.ctl(["--xray", "alpha", "--tasks", "--json"]))
        XCTAssertTrue(wait(5) { finals(old).count == 1 })
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "--xray\nalpha\n--tasks\n--json\n")
        let on = rig(f.path)
        on.conn.ctl.xray = { true }
        on.conn.ctl.xrayDch = { [1, 224, 0] }
        send(on, Self.ctl(["--xray", "alpha", "--questions", "--json"]))
        XCTAssertTrue(wait(5) { finals(on).count == 1 })
        XCTAssertEqual(Self.object(finals(on).last) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "--xray\nalpha\n--questions\n--json\n")
        XCTAssertEqual(try stdin(), "", "a read keeps stdin /dev/null")
        // The phone's argv (prosper-ios XrayLists.swift:405); then a 4000-byte text, all of it through the pipe.
        let long = String(repeating: "\u{E9}", count: 2000)
        for text in ["Yes, ship it.", long] {
            let answer = rig(f.path)
            answer.conn.ctl.xray = { true }
            answer.conn.ctl.xrayDch = { [1, 189, 0] }
            send(answer, Self.ctl(["--xray", "alpha", "--answer", "OQ-7", text, "--json"]))
            XCTAssertTrue(wait(5) { finals(answer).count == 1 }, "\(text.utf8.count) bytes")
            XCTAssertEqual(Self.object(finals(answer).last) as NSDictionary, ["exit": 0] as NSDictionary, "\(text.utf8.count) bytes")
            XCTAssertEqual(bytes(answer, DchFrame.ctlStderr), Data(), "no bad usage")
            XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "--xray\nalpha\n--answer\nOQ-7\n-\n--json\n")
            XCTAssertEqual(try stdin(), text + "\n", "the text and the LF the child trims, \(text.utf8.count) bytes")
        }
    }

    /// #2173: an --xray --search or --ref text reaches dch through the real DchConnection -> DchCtlJob path as dch serve hands
    /// it (ctl_secret, serve.c:1611-1700@v1.225.0): "-" in argv and the text's bytes on stdin, no LF, once the host dch is
    /// 1.65.0 or later (dch.c:14663-14674@v1.65.0); below it, and for an unknown dch, in argv with stdin /dev/null. The fake
    /// refuses a text in argv (exit 2) and records argv and stdin. Red on #2172, which ran the text in argv at every version.
    func testXraySearchAndRefTextGoOnStdinFromDch165() throws {
        let f = try fake("""
            printf '%s\\n' "$@" > "$D/argv"; /bin/cat > "$D/stdin"
            while [ $# -gt 0 ]; do
              if { [ "$1" = --search ] || [ "$1" = --ref ]; } && [ "$2" != - ]; then echo 'dch: text in argv' >&2; exit 2; fi
              shift
            done
            printf '[]\\n'
            """)
        let read = { (n: String) in try String(contentsOf: f.dir.appendingPathComponent(n), encoding: .utf8) }
        for (argv, run, text) in [
            (["--xray", "alpha", "--search", "push retry", "--json"], "--xray\nalpha\n--search\n-\n--json\n", "push retry"),
            (["--xray", "alpha", "--json", "--ref", "src/a.swift:12", "--scope", "project"],
             "--xray\nalpha\n--json\n--ref\n-\n--scope\nproject\n", "src/a.swift:12"),
        ] {
            for v in [[1, 65, 0], [1, 224, 0]] {
                let on = rig(f.path)
                on.conn.ctl.xray = { true }
                on.conn.ctl.xrayDch = { v }
                send(on, Self.ctl(argv))
                XCTAssertTrue(wait(5) { finals(on).count == 1 }, "\(text) at \(v)")
                XCTAssertEqual(Self.object(finals(on).last) as NSDictionary, ["exit": 0] as NSDictionary, "\(text) at \(v)")
                XCTAssertEqual(bytes(on, DchFrame.ctlStderr), Data(), "\(text) at \(v): not in argv")
                XCTAssertEqual(try read("argv"), run, "\(text) at \(v)")
                XCTAssertEqual(try read("stdin"), text, "\(text) at \(v): the bytes, no LF")
            }
            for v in [nil, [1, 64, 0]] as [[Int]?] {
                let old = rig(f.path)
                old.conn.ctl.xray = { true }
                old.conn.ctl.xrayDch = { v }
                send(old, Self.ctl(argv))
                XCTAssertTrue(wait(5) { finals(old).count == 1 }, "\(text) at \(String(describing: v))")
                XCTAssertEqual(try read("argv"), argv.map { $0 + "\n" }.joined(), "\(text) at \(String(describing: v)): argv as sent")
                XCTAssertEqual(try read("stdin"), "", "\(text) at \(String(describing: v)): stdin /dev/null")
            }
        }
    }

    /// #2172 r2: an --answer text the stdin pipe cannot take whole (a short write) ends the request with an error and runs
    /// nothing, as serve's on_ctl (serve.c:1673-1680@v1.224.0). 1 MiB: past any empty pipe, so the write is short.
    func testAStdinTheRunCannotWriteRunsNothing() throws {
        let f = try fake("printf '%s\\n' \"$@\" > \"$D/argv\"")
        let replies = Frames(), returned = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {   // off the test's thread: a blocking write would hang there
            DchCtlJob().run(path: f.path, argv: ["--xray", "alpha", "--answer", "q1", "-", "--json"], env: ["PATH": "/usr/bin:/bin"],
                            cwd: nil, follow: false, cap: 1 << 20, stdin: Data(count: 1 << 20), timeout: 5, grace: DchCtl.cancelGrace,
                            send: { _ in true }, reply: { d in replies.lock.withLock { replies.all.append(d) } })
            returned.signal()
        }
        XCTAssertEqual(returned.wait(timeout: .now() + 10), .success, "run() returned")
        XCTAssertEqual(replies.lock.withLock { replies.all }, [DchControlOps.error("dch could not be run")])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("argv").path), "nothing ran")
    }

    /// #841 (QA #680 INFO-6): dch serve refuses --xray first, whatever follows (rframe.c ctl_check),
    /// so with the gate off a malformed --xray gets "not supported", not its shape error, then the FIN.
    func testXrayNotSupportedComesBeforeItsShapeError() throws {
        for argv in [["--xray"], ["--xray", "alpha"], ["--xray", "-alpha", "--json"], ["--xray", "alpha", "--json", "--bogus"]] {
            let r = rig("/nonexistent/dch")
            r.conn.ctl.xray = { false }
            send(r, Self.ctl(argv))
            XCTAssertTrue(wait(5) { r.closes.count == 1 }, "\(argv)")
            XCTAssertEqual(all(r).count, 1, "\(argv)")
            XCTAssertEqual(Self.object(all(r).first)["message"] as? String, DchCtl.xrayOff, "\(argv)")
        }
        let on = rig("/nonexistent/dch")
        on.conn.ctl.xray = { true }
        send(on, Self.ctl(["--xray", "alpha"]))
        XCTAssertTrue(wait(5) { on.closes.count == 1 })
        XCTAssertEqual(Self.object(all(on).first)["message"] as? String, "--xray needs --json (the view is client-side only)", "with the gate on, its shape")
    }

    /// amendment 3: --xray --follow streams with no timeout and no cap; a close sends SIGTERM, as for --follow.
    func testXrayFollowHasNoTimeoutAndCloseTermsIt() throws {
        let f = try fake("""
            echo $$ > "$D/pid"; trap 'echo term > "$D/sig"; exit 0' TERM
            /usr/bin/head -c 100 /dev/zero | /usr/bin/tr '\\0' x; while :; do /bin/sleep 0.05; done
            """)
        let timers = Timers()
        let r = rig(f.path, timeout: 0.3, cap: 10, timers: timers)
        r.conn.ctl.xray = { true }
        send(r, Self.ctl(["--xray", "alpha", "--follow", "--json"]))
        let script = pid(f.dir, "pid")
        XCTAssertTrue(wait(5) { bytes(r, DchFrame.ctlStdout).count == 100 }, "no cap")
        // #1012: run() arms the timeout before it reads a byte, so with the output out none is armed for good.
        XCTAssertEqual(timers.count, 0, "no timeout")
        XCTAssertEqual(finals(r).count, 0, "no timeout")
        r.queue.sync { r.conn.close() }
        XCTAssertTrue(dead(script))
        XCTAssertEqual(try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8), "term\n")
        XCTAssertEqual(finals(r).count, 0)
    }

    // MARK: - #1556: at most 2 --xray --follow of one session per device (serve.c:100, kids_note :2526-2544@v1.99.0)

    /// A follow rig: its own fake dch that loops until a signal, an own registry the rows share, one socket dir.
    private func followRig(_ follows: DchFollows, sock: String, host: String = "127.0.0.1") throws -> (rig: Rig, dir: URL) {
        let f = try fake("echo $$ > \"$D/pid\"; trap 'exit 0' TERM; while :; do /bin/sleep 0.05; done")
        let r = rig(f.path, host: host, sock: sock, follows: follows)
        r.conn.ctl.xray = { true }
        return (r, f.dir)
    }

    private func follow(_ r: (rig: Rig, dir: URL), _ argv: [String] = ["--xray", "api", "--follow", "--json"]) -> pid_t? {
        send(r.rig, Self.ctl(argv))
        return pid(r.dir, "pid")
    }

    /// A stand-in session socket in `sock` (stat'ed only, never connected): a plain file, a new inode each call
    /// (the new one is made beside the old, then renamed over it, so the two numbers cannot be one).
    private func session(_ sock: String, _ name: String = "api") throws {
        let path = "\(sock)/\(name).sock"
        try Data().write(to: URL(fileURLWithPath: path + ".new"))
        XCTAssertEqual(Darwin.rename(path + ".new", path), 0)
    }

    /// The third --xray --follow of one session from one device cuts that device's oldest as a timeout does: its
    /// 0x33 {"exit": 2, "why": "timeout"}, its dch killed, its connection warm (serve.c:2198-2208@v1.99.0). The two
    /// newer ones run on.
    func testAThirdXrayFollowOfASessionFromOneDeviceCutsTheOldestAsATimeout() throws {
        let reg = DchFollows(), sock = tempDir("ctl-follow").path
        try session(sock)
        let a = try followRig(reg, sock: sock), b = try followRig(reg, sock: sock), c = try followRig(reg, sock: sock)
        let first = follow(a), second = follow(b)
        XCTAssertEqual(finals(a.rig).count, 0, "two run")
        XCTAssertNotNil(follow(c))
        XCTAssertTrue(wait(5) { finals(a.rig).count == 1 }, "the oldest is cut")
        XCTAssertEqual(Self.object(finals(a.rig).first) as NSDictionary, ["exit": 2, "why": "timeout"] as NSDictionary)
        XCTAssertTrue(dead(first), "its dch is killed")
        XCTAssertEqual(a.rig.closes.count, 0, "its connection stays warm")
        usleep(200_000)
        XCTAssertEqual(finals(b.rig).count + finals(c.rig).count, 0, "the newer two run on")
        XCTAssertTrue(second.map { Darwin.kill($0, 0) == 0 } ?? false)
        XCTAssertEqual(reg.count(DchFollows.key(device: "127.0.0.1", dir: sock, name: "api")), 2)
    }

    /// Another device's follow of the session is its own count, and a plain --follow is never counted (serve counts
    /// only CTL_NOCAP, an --xray with --follow, serve.c:1515-1518@v1.99.0).
    func testAnotherDevicesFollowAndAPlainFollowAreNotCounted() throws {
        let reg = DchFollows(), sock = tempDir("ctl-follow").path
        try session(sock)
        let a = try followRig(reg, sock: sock), b = try followRig(reg, sock: sock)
        let other = try followRig(reg, sock: sock, host: "127.0.0.2"), plain = try followRig(reg, sock: sock)
        XCTAssertNotNil(follow(a))
        XCTAssertNotNil(follow(b))
        XCTAssertNotNil(follow(other))
        XCTAssertNotNil(follow(plain, ["--follow", "api"]))
        usleep(300_000)
        XCTAssertEqual(finals(a.rig).count + finals(b.rig).count + finals(other.rig).count + finals(plain.rig).count, 0, "nothing cut")
        XCTAssertEqual(reg.count(DchFollows.key(device: "127.0.0.1", dir: sock, name: "api")), 2)
        XCTAssertEqual(reg.count(DchFollows.key(device: "127.0.0.2", dir: sock, name: "api")), 1)
    }

    /// A follow that ended (its connection closed, its dch reaped) frees its slot: the next one cuts nothing.
    func testAnEndedXrayFollowFreesItsSlot() throws {
        let reg = DchFollows(), sock = tempDir("ctl-follow").path
        try session(sock)
        let key = DchFollows.key(device: "127.0.0.1", dir: sock, name: "api")
        let a = try followRig(reg, sock: sock), b = try followRig(reg, sock: sock), c = try followRig(reg, sock: sock)
        XCTAssertNotNil(follow(a))
        let second = follow(b)
        b.rig.queue.sync { b.rig.conn.close() }
        XCTAssertTrue(dead(second))
        XCTAssertTrue(wait(5) { reg.count(key) == 1 }, "its slot is free")
        XCTAssertNotNil(follow(c))
        usleep(300_000)
        XCTAssertEqual(finals(a.rig).count + finals(c.rig).count, 0, "nothing cut")
        XCTAssertEqual(reg.count(key), 2)
    }

    /// A session re-created under its name (a new socket inode) is a new key: the old one's two follows do not
    /// count against a follow of the new one. With no socket the key is the path, so it is one count by name.
    func testASessionReCreatedUnderItsNameIsANewKey() throws {
        let reg = DchFollows(), sock = tempDir("ctl-follow").path
        XCTAssertEqual(DchFollows.key(device: "d", dir: sock, name: "api"), DchFollows.key(device: "d", dir: sock, name: "api"), "no socket: by path")
        try session(sock)
        let old = DchFollows.key(device: "127.0.0.1", dir: sock, name: "api")
        let a = try followRig(reg, sock: sock), b = try followRig(reg, sock: sock), c = try followRig(reg, sock: sock)
        XCTAssertNotNil(follow(a))
        XCTAssertNotNil(follow(b))
        try session(sock)
        let new = DchFollows.key(device: "127.0.0.1", dir: sock, name: "api")
        XCTAssertNotEqual(old, new, "a new inode, a new key")
        XCTAssertNotNil(follow(c))
        usleep(300_000)
        XCTAssertEqual(finals(a.rig).count + finals(b.rig).count + finals(c.rig).count, 0, "nothing cut")
        XCTAssertEqual(reg.count(old), 2)
        XCTAssertEqual(reg.count(new), 1)
    }

    // MARK: - #1680: a counted follow busy at its start is run once more (serve's ctl_busy, serve.c:1538-1574@v1.99.0)

    /// A fake dch that logs each run to $D/runs, then `body`; the rig's retry wait is recorded and returns at once.
    private func busyRig(_ body: String) throws -> (rig: Rig, dir: URL, waits: Timers) {
        let f = try fake("echo x >> \"$D/runs\"\n\(body)")
        let r = rig(f.path), waits = Timers()
        r.conn.ctl.xray = { true }
        r.conn.ctl.retryWait = { waits.add($0, {}) }
        return (r, f.dir, waits)
    }

    private func runs(_ dir: URL) -> Int {
        ((try? String(contentsOf: dir.appendingPathComponent("runs"), encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    /// The first run's whole output is "dch: busy", exit 1: nothing is sent, one wait of 1 s, one more run, whose
    /// output goes out; 2 runs counted, the second not held.
    func testABusyStartOfAnXrayFollowRunsOnceMoreAfterTheDelayAndSendsNothingOfTheFirst() throws {
        let b = try busyRig("""
            if [ "$(/usr/bin/wc -l < "$D/runs")" -lt 2 ]; then echo 'dch: busy' >&2; exit 1; fi
            echo $$ > "$D/pid"; trap 'exit 0' TERM; printf hello; while :; do /bin/sleep 0.05; done
            """)
        send(b.rig, Self.ctl(["--xray", "api", "--follow", "--json"]))
        XCTAssertTrue(wait(5) { bytes(b.rig, DchFrame.ctlStdout) == Data("hello".utf8) })
        XCTAssertEqual(runs(b.dir), 2, "attempts: the first and one more")
        XCTAssertEqual(b.waits.count, 1)
        XCTAssertEqual(b.waits.delay(0), DchCtl.retryDelay)
        XCTAssertEqual(bytes(b.rig, DchFrame.ctlStderr).count, 0, "the busy line was never sent")
        XCTAssertEqual(finals(b.rig).count, 0, "no 0x33 of the first run")
        b.rig.queue.sync { b.rig.conn.close() }
        XCTAssertTrue(dead(pid(b.dir, "pid")))
    }

    /// Busy twice: never a third run (bounded, one wait); the second run's words go out with its exit 1.
    func testABusyFollowThatIsBusyAgainEndsWithItsWordsAfterTwoRuns() throws {
        let b = try busyRig("echo 'dch: busy' >&2; exit 1")
        send(b.rig, Self.ctl(["--xray", "api", "--follow", "--json"]))
        XCTAssertTrue(wait(5) { finals(b.rig).count == 1 })
        XCTAssertEqual(runs(b.dir), 2, "attempts capped at two")
        XCTAssertEqual(b.waits.count, 1, "one wait, no loop")
        XCTAssertEqual(String(decoding: bytes(b.rig, DchFrame.ctlStderr), as: UTF8.self), "dch: busy\n")
        XCTAssertEqual(Self.object(finals(b.rig).first) as NSDictionary, ["exit": 1] as NSDictionary)
    }

    /// #1693: a cut that lands after the reap but before the busy decision (forced by the afterReap seam): the 0x33
    /// timeout goes out, no wait, no rerun.
    func testACutBetweenTheReapAndTheBusyDecisionAnswersTimeoutAndStopsTheRerun() throws {
        let b = try busyRig("echo 'dch: busy' >&2; exit 1")
        let rig = b.rig
        rig.conn.ctl.afterReap = { rig.queue.sync { rig.conn.ctlJob }?.cutTimeout() }
        send(rig, Self.ctl(["--xray", "api", "--follow", "--json"]))
        XCTAssertTrue(wait(5) { finals(rig).count == 1 })
        XCTAssertEqual(Self.object(finals(rig).first) as NSDictionary, ["exit": 2, "why": "timeout"] as NSDictionary)
        XCTAssertEqual(runs(b.dir), 1, "no rerun")
        XCTAssertEqual(b.waits.count, 0)
        XCTAssertEqual(bytes(rig, DchFrame.ctlStderr).count, 0, "the busy line was never sent")
    }

    /// Not a busy start: a plain --follow is never held or rerun; stdout before the busy words, other words, or another
    /// exit are sent as they came. One run each.
    func testOnlyACountedFollowWithNothingButTheBusyWordsIsRerun() throws {
        for (argv, body) in [(["--follow", "api"], "echo 'dch: busy' >&2; exit 1"),
                             (["--xray", "api", "--follow", "--json"], "printf out; echo 'dch: busy' >&2; exit 1"),
                             (["--xray", "api", "--follow", "--json"], "echo 'dch: gone' >&2; exit 1"),
                             (["--xray", "api", "--follow", "--json"], "echo 'dch: busy' >&2; exit 3")] {
            let b = try busyRig(body)
            send(b.rig, Self.ctl(argv))
            XCTAssertTrue(wait(5) { finals(b.rig).count == 1 }, body)
            XCTAssertEqual(runs(b.dir), 1, body)
            XCTAssertEqual(b.waits.count, 0, body)
            XCTAssertTrue(bytes(b.rig, DchFrame.ctlStderr).count >= 10, "its words went out: \(body)")
        }
    }

    /// An unstubbed test never reaches a real dch: under XCTest the default path is a test's override or nil.
    func testTheDefaultPathRunsNoDchUnderXCTest() {
        XCTAssertNil(DchCommand.dchPathOverride)
        XCTAssertNil(DchCtlOps().path())
    }

    // MARK: - Running

    func testReadRoundTripStreamsStdoutAndStderrThenTheExit() throws {
        let f = try fake("""
            printf '%s\\n' "$@" > "$D/argv"; /bin/pwd -P > "$D/pwd"; printf '%s' "$DCH_SOCKET_DIR" > "$D/sock"
            printf 'screen'; printf 'warn' >&2; exit 3
            """)
        let r = rig(f.path)
        let sock = tempDir("ctl-env").path
        r.conn.ctl.env = { ["DCH_SOCKET_DIR": sock, "PATH": "/usr/bin:/bin"] }
        send(r, Self.ctl(["--read", "alpha", "--ansi", "--recent", "5"]))
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        let frames = all(r)
        XCTAssertEqual(Self.type(try XCTUnwrap(frames.last)), DchFrame.ctlExit, "0x33 is the last frame")
        XCTAssertEqual(finals(r).count, 1)
        XCTAssertEqual(Self.object(frames.last) as NSDictionary, ["exit": 3] as NSDictionary, "dch's own exit, no why")
        XCTAssertEqual(bytes(r, DchFrame.ctlStdout), Data("screen".utf8))
        XCTAssertEqual(bytes(r, DchFrame.ctlStderr), Data("warn".utf8))
        let argv = try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8)
        XCTAssertEqual(argv, "--read\nalpha\n--ansi\n--recent\n5\n", "argv as sent, no shell")
        let home = (NSHomeDirectory() as NSString).resolvingSymlinksInPath
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("pwd"), encoding: .utf8), home + "\n",
                       "no cwd: the host user's home")
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("sock"), encoding: .utf8), sock, "the env seam's dir")
        XCTAssertFalse(r.queue.sync { r.conn.inFlight }, "the exit ends the request")
    }

    /// #2176: the phone's ctl ["--ls-json"] through the connection to a fake dch: the argv arrives as sent, dch's JSON
    /// comes back on 0x31, then 0x33 {"exit": 0}. Before #2176 a 0x13 "ctl needs a verb and its arguments" and no run.
    func testLsJsonRoundTripReturnsTheListOnStdout() throws {
        let json = #"[{"name":"api","subagents":[{"id":"a1"}],"shells":[{"id":"s1"}]}]"#
        let f = try fake("printf '%s\\n' \"$@\" > \"$D/argv\"; printf '%s\\n' '\(json)'")
        let r = rig(f.path)
        send(r, Self.ctl(["--ls-json"]))
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        XCTAssertEqual(finals(r).count, 1)
        XCTAssertEqual(Self.type(try XCTUnwrap(all(r).last)), DchFrame.ctlExit, "0x33, not a refusal")
        XCTAssertEqual(Self.object(all(r).last) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(bytes(r, DchFrame.ctlStdout), Data((json + "\n").utf8))
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "--ls-json\n", "argv as sent")
    }

    /// #1171: the phone's `--send` that dch reports as dropped (dch 1.64.0+: exit 1, its words on stderr) reaches the
    /// phone as dch's own reply: the stderr chunk, then 0x33 {"exit": 1}. Exit 0: no stderr, {"exit": 0}.
    func testADroppedSendReachesThePhoneAsItsStderrAndExit() throws {
        let words = "dch: alpha: input dropped: the program is not reading (4 MB held); the text's start may still be in its input\n"
        for (code, err) in [(1, words), (0, "")] {
            let f = try fake("printf '%s\\n' \"$@\" > \"$D/argv\"; printf '%s' \"\(err)\" >&2; exit \(code)")
            let r = rig(f.path)
            send(r, Self.ctl(["--send", "alpha", "--", "hi"]))
            XCTAssertTrue(wait(5) { !finals(r).isEmpty }, "exit \(code)")
            XCTAssertEqual(finals(r).count, 1)
            XCTAssertEqual(Self.object(all(r).last) as NSDictionary, ["exit": code] as NSDictionary, "dch's own exit")
            XCTAssertEqual(String(decoding: bytes(r, DchFrame.ctlStderr), as: UTF8.self), err, "exit \(code): dch's words")
            XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("argv"), encoding: .utf8), "--send\nalpha\n--\nhi\n")
        }
    }

    func testSpawnRunsInTheGivenCwd() throws {
        let f = try fake("/bin/pwd -P > \"$D/pwd\"; printf 'alpha\\n'")
        let cwd = tempDir("ctl-spawn-cwd")
        let r = rig(f.path)
        send(r, Self.ctl(["--spawn", "alpha", "--", "/bin/sh"], ["cwd": cwd.path]))
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        XCTAssertEqual(Self.object(finals(r).first)["exit"] as? Int, 0)
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("pwd"), encoding: .utf8),
                       try XCTUnwrap(realpath(cwd.path, nil).map { p in defer { free(p) }; return String(cString: p) }) + "\n",
                       "pwd -P: /private/var, which NSString's resolving would strip")
    }

    /// The cap: what fits goes out (exactly `cap` bytes), then 0x33 {"exit": 2, "why": "cap"} and nothing
    /// after; the child's whole group (the script and the sleep it started) is killed.
    func testCapKillsTheGroupAndEndsWithCap() throws {
        let f = try fake("""
            echo $$ > "$D/pid"; /bin/sleep 30 & echo $! > "$D/kid"
            /usr/bin/head -c 5000 /dev/zero | /usr/bin/tr '\\0' a; wait
            """)
        let r = rig(f.path, cap: 1000)
        send(r, Self.ctl(["--read", "alpha"]))
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 2, "why": "cap"] as NSDictionary)
        XCTAssertTrue(dead(pid(f.dir, "pid")), "the script")
        XCTAssertTrue(dead(pid(f.dir, "kid")), "its child: the group")
        usleep(300_000)
        XCTAssertEqual(bytes(r, DchFrame.ctlStdout).count, 1000, "exactly the cap")
        XCTAssertEqual(Self.type(try XCTUnwrap(all(r).last)), DchFrame.ctlExit, "nothing after the cap")
        XCTAssertFalse(r.queue.sync { r.conn.inFlight })
    }

    func testTimeoutKillsTheGroupAndEndsWithTimeout() throws {
        let f = try fake("echo $$ > \"$D/pid\"; /bin/sleep 30 & echo $! > \"$D/kid\"; echo started; wait")
        let timers = Timers()
        let r = rig(f.path, timeout: 0.5, timers: timers)
        send(r, Self.ctl(["--read", "alpha"]))   // #852: --run has the 660 s timeout now
        // #856: the timeout fires once both pids are written (a 0.5 s timer under load beat the script's start).
        let script = pid(f.dir, "pid"), kid = pid(f.dir, "kid")
        XCTAssertTrue(wait(5) { timers.count == 1 })
        XCTAssertEqual(timers.delay(0), 0.5)
        XCTAssertEqual(finals(r).count, 0)
        timers.fire(0)
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 2, "why": "timeout"] as NSDictionary)
        XCTAssertTrue(dead(script))
        XCTAssertTrue(dead(kid))
        usleep(300_000)
        XCTAssertEqual(Self.type(try XCTUnwrap(all(r).last)), DchFrame.ctlExit)
        XCTAssertEqual(finals(r).count, 1)
    }

    /// Review round 1: a timeout that fires after dch was reaped while a child still holds the pipe
    /// ends nothing: the request ends with dch's own exit, not "timeout". #841 review: 2 s of timeout
    /// for a shell that exits at once (0.3 s fired first under full-suite load); the child holds the
    /// pipe 30 s, well past it (#1012: 5 s was not, for a "still alive" sample a stalled host can take past 5 s;
    /// fake()'s teardown SIGKILLs it). The 2.5 s wait is the 2 s timeout under test plus 0.5 s: what it rules
    /// out is a second final, which no later event could show sooner.
    func testATimeoutAfterTheExitEndsWithTheRealExit() throws {
        let f = try fake("/bin/sleep 30 & echo $! > \"$D/kid\"; echo done; exit 0")
        let r = rig(f.path, timeout: 2)
        let start = Date()
        send(r, Self.ctl(["--status", "alpha"]))
        XCTAssertTrue(wait(10) { !finals(r).isEmpty })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(bytes(r, DchFrame.ctlStdout), Data("done\n".utf8))
        usleep(useconds_t(max(0, 2.5 - Date().timeIntervalSince(start)) * 1_000_000))   // the timeout has passed
        XCTAssertEqual(Darwin.kill(try XCTUnwrap(pid(f.dir, "kid")), 0), 0, "the child still holds the pipe")
        XCTAssertEqual(finals(r).count, 1)
    }

    /// #856: the timeout's end and its 0x33 are one step. Before, the timer's end() SIGTERMed dch, the reap
    /// ran run() to its return (whose defer clears the timeout's reply) before the timer sent, and the
    /// request never got a final: its connection answered "busy" for good. The kill seam holds the timer
    /// thread right after the SIGTERM until run() returns; with the fix run() waits for the timer's 0x33
    /// instead, so the hold only ends at its 3 s bound.
    func testATimeoutRacingTheReapStillSendsItsFinal() throws {
        let f = try fake("echo $$ > \"$D/pid\"; exec /bin/sleep 30")   // #874: exec keeps the pid, so teardown reaps it
        let returned = DispatchSemaphore(value: 0), replies = Frames()
        let saved = CodexHarness.sendSignal
        defer { CodexHarness.sendSignal = saved }
        CodexHarness.sendSignal = { pid, sig in
            let r = Darwin.kill(pid, sig)
            if sig == SIGTERM, pid < -1 { _ = returned.wait(timeout: .now() + 3) }   // killGroup's SIGTERM only
            return r
        }
        let job = DchCtlJob()
        DispatchQueue.global().async {
            job.run(path: f.path, argv: ["--status", "alpha"], env: ["PATH": "/usr/bin:/bin"], cwd: nil, follow: false,
                    cap: 1 << 20, timeout: 0.05, grace: DchCtl.cancelGrace, send: { _ in true },
                    reply: { d in replies.lock.withLock { replies.all.append(d) } })
            returned.signal()
        }
        XCTAssertTrue(wait(10) { replies.lock.withLock { !replies.all.isEmpty } }, "the timeout's 0x33 is sent")
        XCTAssertEqual(replies.lock.withLock { replies.all }, [DchCtl.exitFrame(2, why: "timeout")])
        XCTAssertEqual(returned.wait(timeout: .now() + 5), .success, "run() returned")
        // The 0.05 s timeout can end the shell before it records its pid: then nothing is left to reap.
        if let p = recorded(f.dir) { XCTAssertTrue(dead(p), "the recorded pid (teardown's reap) is the one the timeout ended") }
    }

    /// #874 (QA #710 INFO-2): DchCtlOps' default `after` (not a recorder) arms a real timer: it fires
    /// once, off the test's thread, and not before its delay. A no-op default would disable every timeout.
    func testTheDefaultTimerFiresAfterItsDelayOffTheTestsThread() throws {
        final class Fired: @unchecked Sendable {
            let lock = NSLock()
            var at: [(Date, Bool)] = []
        }
        let fired = Fired(), done = DispatchSemaphore(value: 0), start = Date()
        DchCtlOps().after(0.3) {
            fired.lock.withLock { fired.at.append((Date(), Thread.isMainThread)) }
            done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success, "the default fires its closure")
        usleep(200_000)
        let at = fired.lock.withLock { fired.at }
        XCTAssertEqual(at.count, 1, "once")
        let first = try XCTUnwrap(at.first)
        XCTAssertGreaterThanOrEqual(first.0.timeIntervalSince(start), 0.29, "not before its delay")
        XCTAssertFalse(first.1, "on a queue that is not the test's (main) thread")
    }

    /// #874: through a real ctl with the default ops' timer (no Timers recorder), a dch that never exits
    /// is ended by the timeout: 0x33 {"exit": 2, "why": "timeout"} and its pid gone.
    func testTheDefaultTimerEndsADchThatNeverExits() throws {
        let f = try fake("echo $$ > \"$D/pid\"; exec /bin/sleep 30")
        let r = rig(f.path, timeout: 1)
        send(r, Self.ctl(["--status", "alpha"]))
        XCTAssertTrue(wait(10) { finals(r).count == 1 }, "the timeout ended it")
        // Only a dch still unreaped when the timer fires ends with why "timeout".
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 2, "why": "timeout"] as NSDictionary)
        // Under load the timer can beat the pid write; a recorded one is gone.
        if let p = recorded(f.dir) { XCTAssertTrue(dead(p), "killed by the timeout") }
    }

    /// #841 (QA #680 INFO-3): as dch 1.42 serve's ctl_read, the request ends at dch's reap: a process
    /// dch started that keeps the pipe open holds neither the 0x33 nor the slot, and what dch wrote
    /// before it exited still goes out first. --follow (no timeout) too.
    func testTheReapEndsTheRequestWhateverHoldsThePipe() throws {
        let f = try fake("/bin/sleep 30 & echo $! >> \"$D/kid\"; /usr/bin/head -c 70000 /dev/zero | /usr/bin/tr '\\0' a; echo done; exit 4")
        let kidFile = f.dir.appendingPathComponent("kid")
        let kids: @Sendable () -> [pid_t] = { (try? String(contentsOf: kidFile, encoding: .utf8))?
            .split(separator: "\n").compactMap { pid_t($0) } ?? [] }
        addTeardownBlock { for k in kids() where k > 1 && Darwin.kill(k, 0) == 0 { Darwin.kill(k, SIGKILL) } }   // the leftovers it started
        for argv in [["--status", "alpha"], ["--follow", "alpha"]] {
            let r = rig(f.path)
            let start = Date()
            send(r, Self.ctl(argv))
            // #1012: the bound is the behaviour (the reap, not the 30 s pipe holder, ends it), so 20 s, not 5.
            XCTAssertTrue(wait(20) { finals(r).count == 1 }, "\(argv)")
            XCTAssertLessThan(Date().timeIntervalSince(start), 20, "\(argv)")
            XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 4] as NSDictionary, "\(argv)")
            XCTAssertEqual(bytes(r, DchFrame.ctlStdout), Data(String(repeating: "a", count: 70000).utf8) + Data("done\n".utf8), "\(argv)")
            XCTAssertTrue(wait(10) { !r.queue.sync { r.conn.inFlight } }, "\(argv): the slot is free")
        }
        XCTAssertEqual(kids().count, 2)
    }

    /// --follow has neither the timeout nor the cap; the client's close sends dch SIGTERM and nothing after.
    func testFollowRunsPastTimeoutAndCapAndCloseTermsIt() throws {
        let f = try fake("""
            echo $$ > "$D/pid"; trap 'echo term > "$D/sig"; exit 0' TERM
            /usr/bin/head -c 100 /dev/zero | /usr/bin/tr '\\0' f; while :; do /bin/sleep 0.05; done
            """)
        let timers = Timers()
        let r = rig(f.path, timeout: 0.3, cap: 10, timers: timers)
        send(r, Self.ctl(["--follow", "alpha"]))
        let script = pid(f.dir, "pid")
        XCTAssertTrue(wait(5) { bytes(r, DchFrame.ctlStdout).count == 100 }, "no cap on --follow")
        // #1012: run() arms the timeout before it reads a byte, so with the output out none is armed for good.
        XCTAssertEqual(timers.count, 0, "no timeout on --follow")
        XCTAssertEqual(finals(r).count, 0, "no timeout on --follow")
        XCTAssertNotNil(script)
        XCTAssertEqual(Darwin.kill(try XCTUnwrap(script), 0), 0, "still running")
        r.queue.sync { r.conn.close() }
        XCTAssertTrue(dead(script), "the close ended it")
        XCTAssertEqual(try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8), "term\n", "by SIGTERM")
        usleep(300_000)
        XCTAssertEqual(finals(r).count, 0, "nothing after the close")
    }

    /// QA #688 INFO-2 and r4: a close sends dch SIGTERM, which --stop answers by typing its resume
    /// message (past 2 s here: an agent verb's grace is 660 s), and SIGKILL to its group the verb's
    /// grace later only if it is still unreaped: 2 s for --read. No frame either way.
    func testCloseSendsSIGTERMThenSIGKILLsTheGroupAfter2s() throws {
        let f = try fake("""
            echo $$ > "$D/pid"
            trap 'echo term >> "$D/sig"; /bin/sleep 3; echo resumed >> "$D/sig"; exit 0' TERM
            printf '{"stopping":"alpha"}\\n'; while :; do /bin/sleep 0.05; done
            """)
        let r = rig(f.path)
        let sent = record()
        send(r, Self.ctl(["--stop", "alpha", "--json"]))
        let script = pid(f.dir, "pid")
        XCTAssertTrue(wait(5) { !bytes(r, DchFrame.ctlStdout).isEmpty })
        r.queue.sync { r.conn.close() }
        XCTAssertTrue(wait(20) { (try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8)) == "term\nresumed\n" },
                      "one SIGTERM, then dch's own time to finish: no SIGKILL at 2 s for --stop")
        XCTAssertTrue(dead(script))
        XCTAssertEqual(sent.of(try XCTUnwrap(script)).map { $0.sig }, [SIGTERM], "#1024: one SIGTERM sent, no SIGKILL for --stop")
        XCTAssertEqual(finals(r).count, 0, "nothing after the close")
        // A --read that outlives the SIGTERM: its group is SIGKILLed 2 s after it, not sooner.
        let g = try fake("""
            echo $$ > "$D/pid"; /bin/sleep 30 & echo $! > "$D/kid"
            trap 'echo term >> "$D/sig"' TERM
            printf 'working\\n'; while :; do /bin/sleep 0.05; done
            """)
        let s = rig(g.path)
        send(s, Self.ctl(["--read", "alpha"]))
        let stuck = pid(g.dir, "pid"), kid = pid(g.dir, "kid")
        XCTAssertTrue(wait(5) { !bytes(s, DchFrame.ctlStdout).isEmpty })
        let start = Date()
        s.queue.sync { s.conn.close() }
        XCTAssertTrue(wait(10) { (try? String(contentsOf: g.dir.appendingPathComponent("sig"), encoding: .utf8)) != nil })
        // #1012: "alive inside the grace" is the first probe that finds it gone coming at 1.9 s or later (dead()),
        // not a liveness sample at one instant, which a host stalled past 2 s failed falsely.
        XCTAssertTrue(dead(stuck), "SIGKILLed")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 1.9, "not inside the 2 s grace")
        XCTAssertTrue(dead(kid), "its group too")
        termThenKill(sent, try XCTUnwrap(stuck), grace: DchCtl.cancelGrace, "--read close")   // #1024: off the seam
        usleep(300_000)
        XCTAssertEqual(finals(s).count, 0, "nothing after the close")
    }

    /// #841 r4, dch's ruling (2026-11-10): the SIGKILL backstop after a SIGTERM is 660 s for --say,
    /// --stop, --revive and --run (their clean-up on SIGTERM can take tens of seconds),
    /// 2 s for every other verb.
    func testTheSIGKILLGraceIsPerVerb() {
        XCTAssertEqual(DchCtl.agentGrace, 660)
        XCTAssertEqual(DchCtl.cancelGrace, 2)
        let ops = DchCtlOps(), long: Set = ["--say", "--stop", "--revive", "--run"]
        for verb in DchCtl.rules.keys { XCTAssertEqual(ops.grace(of: verb), long.contains(verb) ? 660 : 2, verb) }
    }

    /// A dch that ignores SIGTERM, with a kid in its group, runs `argv`; then a close or a 0x34.
    /// fake()'s teardown SIGKILLs both by their recorded pids.
    private func stuck(_ argv: [String], cancel: Bool, agentGrace: TimeInterval? = nil) throws
        -> (r: Rig, dch: pid_t, kid: pid_t, at: Date, sent: Sent) {
        let f = try fake("""
            echo $$ > "$D/pid"; /bin/sleep 30 & echo $! > "$D/kid"
            trap 'echo term >> "$D/sig"' TERM
            printf 'working\\n'; while :; do /bin/sleep 0.05; done
            """)
        let r = rig(f.path)
        if let agentGrace { r.conn.ctl.agentGrace = agentGrace }
        send(r, Self.ctl(argv))
        let dch = try XCTUnwrap(pid(f.dir, "pid")), kid = try XCTUnwrap(pid(f.dir, "kid"))
        XCTAssertTrue(wait(5) { !bytes(r, DchFrame.ctlStdout).isEmpty })
        let sent = record(), at = Date()
        if cancel { send(r, DchFrame.encode(DchFrame.ctlCancel, [])) } else { r.queue.sync { r.conn.close() } }
        XCTAssertTrue(wait(10) { (try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8)) != nil },
                      "the SIGTERM: \(argv[0])")
        return (r, dch, kid, at, sent)
    }

    /// #841 r4: an agent verb whose dch outlives the SIGTERM is not SIGKILLed at 2 s, after a close or a
    /// 0x34. Its backstop (660 s, set to 3.5 s here) still ends it and its group; a cancel's 0x33 follows.
    func testAnAgentVerbGetsTheLongGraceOnCloseAndCancel() throws {
        let waiting: [([String], Bool)] = [(["--say", "alpha", "--json", "--", "hi"], false), (["--run", "alpha", "ls"], true)]
        for (argv, cancel) in waiting {
            let s = try stuck(argv, cancel: cancel)
            // #1012: a negative with no later event to tie it to, so a wait derived from the grace it rules out
            // (cancelGrace, 2 s, plus 0.5 s). The sample cannot fail falsely: the real backstop is 660 s away.
            usleep(useconds_t(max(0, DchCtl.cancelGrace + 0.5 - Date().timeIntervalSince(s.at)) * 1_000_000))
            XCTAssertEqual(Darwin.kill(s.dch, 0), 0, "alive past 2 s: \(argv[0])")
            XCTAssertEqual(Darwin.kill(s.kid, 0), 0, "its group too: \(argv[0])")
            XCTAssertEqual(finals(s.r).count, 0, "no 0x33 while it runs: \(argv[0])")
            XCTAssertEqual(s.sent.of(s.dch).map { $0.sig }, [SIGTERM], "#1024: a SIGTERM sent and no SIGKILL by 2.5 s: \(argv[0])")
        }
        let backstop: [([String], Bool)] = [(["--stop", "alpha", "--json"], false), (["--revive", "alpha", "--json"], true)]
        for (argv, cancel) in backstop {
            let s = try stuck(argv, cancel: cancel, agentGrace: 3.5)
            // #1012: "alive past 2 s" is the first probe that finds it gone coming at 3.4 s or later (dead()), not a
            // sample at 2.5 s, which failed falsely once a stalled host took it past the 3.5 s backstop.
            XCTAssertTrue(dead(s.dch, 15), "SIGKILLed at the backstop: \(argv[0])")
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(s.at), 3.4, "alive past 2 s, to the backstop: \(argv[0])")
            XCTAssertTrue(dead(s.kid), "its group too: \(argv[0])")
            termThenKill(s.sent, s.dch, grace: 3.5, "backstop \(argv[0])")   // #1024: off the seam
            if cancel {
                XCTAssertTrue(wait(5) { finals(s.r).count == 1 })
                XCTAssertEqual(Self.object(finals(s.r).first) as NSDictionary, ["exit": 2, "why": "cancel"] as NSDictionary)
            } else {
                XCTAssertEqual(finals(s.r).count, 0, "nothing after the close")
            }
        }
    }

    /// QA #688 F1: a finished ctl keeps no fd. 20 on one warm connection plus 5 whose dch could not be
    /// run (the p.run() failure path) leave the process's open fd count where it was, long before any
    /// timeout (600 s here) fires.
    func testFinishedCtlsLeaveNoOpenFds() throws {
        let f = try fake("printf ok; printf err >&2")
        func fds() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1 }
        let r = rig(f.path, timeout: 600)
        send(r, Self.ctl(["--status", "alpha"]))   // the first run's one-time allocations are not counted
        XCTAssertTrue(wait(5) { finals(r).count == 1 })
        usleep(200_000)
        let before = fds()
        XCTAssertGreaterThan(before, 0)
        for i in 2...21 {
            send(r, Self.ctl(["--status", "alpha"]))
            XCTAssertTrue(wait(5) { finals(r).count == i }, "ctl \(i)")
        }
        XCTAssertEqual(finals(r).map(Self.object) as [NSDictionary], Array(repeating: ["exit": 0] as NSDictionary, count: 21))
        let missing = tempDir("ctl-missing").appendingPathComponent("no-dch").path
        for _ in 0..<5 {
            let m = rig(missing, timeout: 600)
            send(m, Self.ctl(["--status", "alpha"]))
            XCTAssertTrue(wait(5) { m.closes.count == 1 })
            XCTAssertEqual(Self.object(finals(m).last)["message"] as? String, "dch could not be run")
        }
        XCTAssertTrue(wait(5) { fds() <= before + 2 }, "fds: \(before) before, \(fds()) after 25 ctls")
    }

    /// QA #688 F1: the timeout's timer holds the job weakly, so a finished job is freed at once, not when
    /// its timeout would have fired.
    func testAFinishedJobIsFreedBeforeItsTimeout() throws {
        let f = try fake("printf ok")
        let replies = Frames()
        weak var gone: DchCtlJob?
        do {
            let job = DchCtlJob()
            gone = job
            job.run(path: f.path, argv: ["--status", "alpha"], env: ["PATH": "/usr/bin:/bin"], cwd: nil, follow: false,
                    cap: 1 << 20, timeout: 600, grace: DchCtl.cancelGrace, send: { _ in true },
                    reply: { d in replies.lock.withLock { replies.all.append(d) } })
        }
        XCTAssertEqual(replies.lock.withLock { replies.all.map(Self.object) } as [NSDictionary], [["exit": 0] as NSDictionary])
        XCTAssertTrue(wait(5) { gone == nil }, "freed long before its 600 s timeout")
        // Closed mid-run: the connection keeps its ctlJob and `reply` holds the connection, so the job
        // must let go of `reply` once run() returns, or the two hold each other for good.
        final class Owner: @unchecked Sendable { var job: DchCtlJob? }
        let g = try fake("echo $$ > \"$D/pid\"; trap 'exit 0' TERM; while :; do /bin/sleep 0.05; done")
        let ran = DispatchSemaphore(value: 0)
        weak var held: DchCtlJob?
        do {
            let owner = Owner(), job = DchCtlJob()
            owner.job = job
            held = job
            DispatchQueue.global().async {
                job.run(path: g.path, argv: ["--stop", "alpha", "--json"], env: ["PATH": "/usr/bin:/bin"], cwd: nil,
                        follow: false, cap: 1 << 20, timeout: 600, grace: DchCtl.agentGrace, send: { _ in true },
                        reply: { _ in _ = owner.job })
                ran.signal()
            }
            XCTAssertNotNil(pid(g.dir, "pid"), "dch is running")
            job.cancel()   // the connection's close
        }
        XCTAssertEqual(ran.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(wait(5) { held == nil }, "a closed connection's job is freed with it")
    }

    /// QA #688 INFO-5: exitFrame sorts its keys, so the cancel 0x33 is serve's bytes whatever the
    /// dictionary's order (each instance hashes with its own seed, so 64 tries see both orders).
    func testExitFrameKeysAreSorted() {
        for _ in 0..<64 {
            XCTAssertEqual(Self.body(DchCtl.exitFrame(2, why: "cancel")), Data(#"{"exit":2,"why":"cancel"}"#.utf8))
        }
        XCTAssertEqual(Self.body(DchCtl.exitFrame(7)), Data(#"{"exit":7}"#.utf8))
    }

    /// amendment 2: chunks go out as dch writes them, before it exits (--say/--stop/--revive stream progress).
    func testStdoutStreamsBeforeTheExit() throws {
        let f = try fake("""
            echo $$ > "$D/pid"; printf '{"progress":1}\\n'
            while [ ! -e "$D/go" ]; do /bin/sleep 0.05; done; printf '{"done":true}\\n'
            """)
        let r = rig(f.path)
        send(r, Self.ctl(["--say", "alpha", "--json", "--", "go", "on"]))
        XCTAssertTrue(wait(5) { bytes(r, DchFrame.ctlStdout) == Data("{\"progress\":1}\n".utf8) }, "before dch exits")
        XCTAssertEqual(finals(r).count, 0)
        XCTAssertEqual(Darwin.kill(try XCTUnwrap(pid(f.dir, "pid")), 0), 0, "dch still running")
        try Data().write(to: f.dir.appendingPathComponent("go"))
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(bytes(r, DchFrame.ctlStdout), Data("{\"progress\":1}\n{\"done\":true}\n".utf8))
    }

    /// amendment 2: --say, --stop and --revive wait for an agent: 660 s; every other non-follow verb 60 s.
    /// #852: --run too, as dch serve 1.45.0's CTL_LONG (rframe.c:470@v1.45.0, v1.57.0 :474): typing into an agent can take ~60 s.
    func testTheTimeoutIsPerVerb() throws {
        let ops = DchCtlOps()
        for v in ["--say", "--stop", "--revive", "--run"] { XCTAssertEqual(ops.timeout(of: v), 660, v) }
        for v in ["--read", "--send", "--keys", "--status", "-k", "-m", "-d", "--spawn", "--history",
                  "--pin", "--unpin", "--forget"] { XCTAssertEqual(ops.timeout(of: v), 60, v) }
        // #856: each ctl's armed delay is read off the timer seam, and only --status's timer is fired.
        let f = try fake("[ \"$1\" = --status ] && { echo $$ > \"$D/pid\"; exec /bin/sleep 30; }; printf ok")
        let timers = Timers()
        let r = rig(f.path, timeout: 0.3, agentTimeout: 20, timers: timers)
        for (argv, delay, want) in [(["--stop", "alpha", "--json"], 20, ["exit": 0]), (["--status", "alpha"], 0.3, ["exit": 2, "why": "timeout"]),
                                    (["--revive", "alpha", "--json"], 20, ["exit": 0]), (["--say", "alpha", "--json", "--", "hi"], 20, ["exit": 0]),
                                    (["--run", "alpha", "ls"], 20, ["exit": 0])]
                as [([String], TimeInterval, [String: Any])] {
            let n = finals(r).count, i = timers.count
            send(r, Self.ctl(argv))
            XCTAssertTrue(wait(10) { timers.count == i + 1 }, "\(argv)")
            XCTAssertEqual(timers.delay(i), delay, "\(argv)")
            if argv[0] == "--status" {
                XCTAssertNotNil(pid(f.dir, "pid"), "recorded before the fire, so teardown can reap it")
                timers.fire(i)
            }
            XCTAssertTrue(wait(10) { finals(r).count == n + 1 }, "\(argv)")
            XCTAssertEqual(Self.object(finals(r).last) as NSDictionary, want as NSDictionary, "\(argv)")
            // #1013: a timeout's 0x33 comes before the reap and the slot frees at it, as dch serve's: wait for it.
            XCTAssertTrue(wait(10) { r.queue.sync { r.conn.ctlJob == nil } }, "\(argv): the slot is free")
        }
        XCTAssertTrue(dead(pid(f.dir, "pid")), "--status's sleep: recorded for teardown, ended by the fired timeout")
    }

    func testFollowEndsWithTheRealExitWhenTheSessionEnds() throws {
        let f = try fake("printf 'frame'; exit 0")
        let r = rig(f.path, timeout: 0.01)
        send(r, Self.ctl(["--follow", "alpha"]))
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(bytes(r, DchFrame.ctlStdout), Data("frame".utf8))
    }

    /// One ctl at a time per connection: another meanwhile is answered "busy" at once and runs nothing.
    /// #841: dch 1.42 serve's coded busy, byte for byte (its golden 42), and nothing closes.
    func testASecondCtlWhileOneRunsIsBusy() throws {
        let f = try fake("echo x >> \"$D/runs\"; echo $$ > \"$D/pid\"; while [ ! -e \"$D/go\" ]; do /bin/sleep 0.05; done; printf done")
        let r = rig(f.path)
        send(r, Self.ctl(["--status", "alpha"]))
        XCTAssertTrue(wait(5) { FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("runs").path) })
        send(r, Self.ctl(["--status", "beta"]))
        send(r, Self.ctl(["--bogus", "beta"]))   // busy before any check, as serve's ctl_action
        let busy = finals(r)
        XCTAssertEqual(busy, [DchCtl.busy, DchCtl.busy])
        XCTAssertEqual(DchCtl.busy, RemoteFramesGoldenTests.unhex(
            "13 00000047 7b22636f6465223a2262757379222c226d657373616765223a22612063746c20697320616c72656164792072756e6e696e67206f6e207468697320636f6e6e656374696f6e227d"),
                       "dch serve.c BUSY_JSON")
        XCTAssertEqual(r.closes.count, 0, "busy closes nothing")
        try Data().write(to: f.dir.appendingPathComponent("go"))
        XCTAssertTrue(wait(5) { finals(r).count == 3 })
        XCTAssertEqual(finals(r).dropFirst(2).first.map(Self.type), DchFrame.ctlExit, "the running one went on")
        send(r, Self.ctl(["--status", "gamma"]))
        XCTAssertTrue(wait(5) { finals(r).count == 4 }, "free again once the first ended")
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("runs"), encoding: .utf8), "x\nx\n")
    }

    // MARK: - Amendment 4: 0x34 cancel, warm reuse, idle close

    /// 0x34 SIGTERMs dch; the request still ends with its one 0x33. #841, as dch 1.42 serve (its golden
    /// 41): {"exit": 2, "why": "cancel"} whatever dch exits with, and nothing dch writes after the 0x34.
    func testCancelSIGTERMsAndEndsWithWhyCancel() throws {
        let f = try fake("""
            echo $$ > "$D/pid"; trap 'printf bye; exit 7' TERM
            printf 'working\\n'; while :; do /bin/sleep 0.05; done
            """)
        let r = rig(f.path)
        send(r, Self.ctl(["--read", "alpha"]))
        XCTAssertTrue(wait(5) { !bytes(r, DchFrame.ctlStdout).isEmpty })
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))
        XCTAssertTrue(wait(5) { !finals(r).isEmpty })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 2, "why": "cancel"] as NSDictionary)
        XCTAssertEqual(bytes(r, DchFrame.ctlStdout), Data("working\n".utf8), "no output after the 0x34")
        XCTAssertTrue(dead(pid(f.dir, "pid")))
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))
        usleep(300_000)
        XCTAssertEqual(finals(r).count, 1, "exactly one final; a second 0x34 is late and ignored")
        XCTAssertEqual(Self.type(try XCTUnwrap(all(r).last)), DchFrame.ctlExit)
        XCTAssertEqual(r.closes.count, 0, "the connection stays open")
    }

    /// #841: a dch that outlives its 0x34's SIGTERM gets SIGKILL on its whole group 2 s later (serve's
    /// CTL_GRACE_MS), not sooner; a second 0x34 meanwhile sends nothing more, and the timeout passing
    /// meanwhile changes nothing (one why per request, serve's ctl_tick).
    func testCancelEscalatesToSIGKILLOfTheGroupAfter2s() throws {
        let f = try fake("""
            echo $$ > "$D/pid"; /bin/sleep 30 & echo $! > "$D/kid"
            trap 'echo term >> "$D/sig"' TERM
            printf 'working\\n'; while :; do /bin/sleep 0.05; done
            """)
        // #856: the timeout fires inside the 2 s grace, by hand (a 1.5 s timer under load fired before dch printed).
        let timers = Timers()
        let r = rig(f.path, timeout: 1.5, timers: timers)
        send(r, Self.ctl(["--read", "alpha"]))
        let script = pid(f.dir, "pid"), kid = pid(f.dir, "kid")
        XCTAssertTrue(wait(5) { !bytes(r, DchFrame.ctlStdout).isEmpty })
        let sent = record(), start = Date()
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))
        XCTAssertTrue(wait(10) { (try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8)) != nil })
        // After the trap ran: two SIGTERMs sent back to back coalesce into one pending signal.
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))
        XCTAssertEqual(timers.count, 1)
        timers.fire(0)
        // #1012: no 0x33 while dch runs, read before a probe that still finds it running (the cancel's 0x33
        // waits for the reap), so a host stalled past the SIGKILL skips the check instead of failing it.
        r.queue.sync {}   // a final the fire sent is queued by now: out before the count
        let early = finals(r).count
        if Darwin.kill(try XCTUnwrap(script), 0) == 0 { XCTAssertEqual(early, 0, "no 0x33 before the reap") }
        // #1012: "alive inside the grace" is the first probe that finds it gone coming at 1.9 s or later (dead()).
        XCTAssertTrue(dead(script), "SIGKILLed")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 1.9, "not inside the 2 s grace")
        XCTAssertTrue(dead(kid), "its group too")
        // #1024: off the seam; the second 0x34's SIGTERM would count here even where the trap coalesces it.
        termThenKill(sent, try XCTUnwrap(script), grace: DchCtl.cancelGrace, "0x34")
        // #1012: read once dch is gone, so the whole grace counts, not 0.3 s of it.
        XCTAssertEqual(try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8), "term\n", "one SIGTERM")
        XCTAssertTrue(wait(10) { finals(r).count == 1 })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 2, "why": "cancel"] as NSDictionary)
    }

    /// #1562: a 0x34 during an `--xray --ref` (not one of the four agent verbs) SIGTERMs dch, then SIGKILLs its group
    /// after serve's 2 s CTL_GRACE_MS, not 660 s and not sooner; the request ends with the cancel 0x33 (README
    /// :3176-3195@v1.99.0).
    func testCancelDuringAnXrayRefSIGTERMsThenKillsTheGroupAfter2s() throws {
        let f = try fake("""
            echo $$ > "$D/pid"; /bin/sleep 30 & echo $! > "$D/kid"
            trap 'echo term >> "$D/sig"' TERM
            printf '{"ref":"working"}\\n'; while :; do /bin/sleep 0.05; done
            """)
        let r = rig(f.path)
        r.conn.ctl.xray = { true }
        send(r, Self.ctl(["--xray", "api", "--ref", "#831", "--json"]))
        XCTAssertTrue(wait(5) { !bytes(r, DchFrame.ctlStdout).isEmpty })
        let script = try XCTUnwrap(pid(f.dir, "pid")), kid = try XCTUnwrap(pid(f.dir, "kid"))
        let sent = record(), start = Date()
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))
        XCTAssertTrue(wait(10) { (try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8)) != nil }, "the SIGTERM")
        XCTAssertTrue(dead(script), "SIGKILLed within 10 s: the 2 s grace, not 660 s")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 1.9, "not inside the 2 s grace")
        XCTAssertTrue(dead(kid), "its group too")
        termThenKill(sent, script, grace: DchCtl.cancelGrace, "0x34 during --xray --ref")
        XCTAssertTrue(wait(10) { finals(r).count == 1 })
        XCTAssertEqual(finals(r).first.map(Self.body), Data(#"{"exit":2,"why":"cancel"}"#.utf8), "byte for byte")
        XCTAssertEqual(r.closes.count, 0, "the connection stays warm")
    }

    /// #852: a timeout's cut (a cap's too), as dch serve's ctl_cut (serve.c:1263-1264@v1.45.1): SIGTERM, then
    /// SIGKILL to the group CTL_GRACE_MS (2 s) later, not 1 s. Its 0x33 still goes out at once (#856).
    func testATimeoutCutGetsServesTwoSecondGrace() throws {
        let f = try fake("""
            echo $$ > "$D/pid"; trap 'echo term >> "$D/sig"' TERM
            printf 'working\\n'; while :; do /bin/sleep 0.05; done
            """)
        let timers = Timers()
        let r = rig(f.path, timers: timers)
        send(r, Self.ctl(["--read", "alpha"]))
        let script = try XCTUnwrap(pid(f.dir, "pid"))
        XCTAssertTrue(wait(5) { !bytes(r, DchFrame.ctlStdout).isEmpty && timers.count == 1 })
        // #1012 (QA #729 r2 INFO): the cut's signals are read off the CodexHarness.sendSignal seam as they are sent,
        // not off dch's liveness at the test's instants, which needed a poll inside 1.3-2.0 s. Load only delays a
        // send, so the SIGKILL's distance from the SIGTERM is the grace, and the finals out when it is sent say
        // whether the 0x33 came first. The seam forwards, so dch is really signalled.
        let signals = Signals(), frames = r.frames, queue = r.queue
        let saved = CodexHarness.sendSignal
        defer { CodexHarness.sendSignal = saved }
        CodexHarness.sendSignal = { pid, sig in
            // #1024: only group sends match, and none is sent on the connection queue (term's to +pid is): no deadlock.
            if pid == -script, sig != 0 {
                queue.sync {}   // a 0x33 already replied is queued: out before the count
                signals.add(sig, finals: frames.lock.withLock {
                    frames.all.filter { [DchFrame.ctlExit, DchFrame.error].contains(DchCtlTests.type($0)) }.count
                })
            }
            return Darwin.kill(pid, sig)
        }
        let start = Date()
        timers.fire(0)
        XCTAssertTrue(dead(script, 15), "SIGKILLed")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 1.9, "not before the 2 s grace")
        let sent = signals.all
        XCTAssertEqual(sent.map { $0.sig }, [SIGTERM, SIGKILL], "the group: a SIGTERM, then a SIGKILL")
        if sent.count == 2, let term = sent.first, let kill = sent.last {
            XCTAssertGreaterThanOrEqual(kill.at.timeIntervalSince(term.at), 1.9, "the SIGKILL comes the 2 s grace after the SIGTERM")
            XCTAssertEqual(term.finals, 0, "the SIGTERM before the 0x33")
            XCTAssertEqual(kill.finals, 1, "the 0x33 goes out at once, not at the reap")
        }
        XCTAssertEqual(finals(r).count, 1)
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 2, "why": "timeout"] as NSDictionary)
        XCTAssertEqual(try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8), "term\n", "a SIGTERM first")
    }

    // MARK: - #1013: the slot after a cut, unread output

    /// #1013 (QA #729 INFO-3): a timeout's 0x33 still goes out at once (#856), but the connection's ctl slot stays
    /// taken until that dch is reaped, as dch serve's (c->ctl > 0 until the reap, serve.c:1603, :1632@v1.73.0): a 0x30
    /// meanwhile gets serve's busy 0x13 (ctl_action, serve.c:1383-1388), runs nothing and closes nothing; once
    /// reaped the next 0x30 runs. The group SIGKILL is held at the signal seam, so "not yet reaped" is a state.
    func testATimedOutCtlHoldsItsSlotUntilTheReap() throws {
        let f = try fake("""
            echo x >> "$D/runs"; [ -e "$D/pid" ] && { printf again; exit 0; }
            echo $$ > "$D/pid"; trap 'echo term >> "$D/sig"' TERM
            printf 'working\\n'; while :; do /bin/sleep 0.05; done
            """)
        let timers = Timers()
        let r = rig(f.path, timers: timers)
        send(r, Self.ctl(["--read", "alpha"]))
        let script = try XCTUnwrap(pid(f.dir, "pid"))
        XCTAssertTrue(wait(5) { !bytes(r, DchFrame.ctlStdout).isEmpty && timers.count == 1 })
        let release = DispatchSemaphore(value: 0), saved = CodexHarness.sendSignal
        defer { release.signal(); CodexHarness.sendSignal = saved }
        CodexHarness.sendSignal = { pid, sig in
            // The escalation's own thread (CodexHarness.escalate), never the connection queue: holding it blocks nothing else.
            if pid == -script, sig == SIGKILL { _ = release.wait(timeout: .now() + 20) }
            return Darwin.kill(pid, sig)
        }
        timers.fire(0)
        XCTAssertTrue(wait(5) { finals(r).count == 1 })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 2, "why": "timeout"] as NSDictionary, "the 0x33 at once")
        XCTAssertTrue(wait(10) { (try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8)) != nil }, "SIGTERM trapped")
        XCTAssertEqual(Darwin.kill(script, 0), 0, "not reaped: its SIGKILL is held")
        send(r, Self.ctl(["--status", "beta"]))
        XCTAssertEqual(finals(r).count, 2)
        XCTAssertEqual(finals(r).last, DchCtl.busy, "busy until the reap, as serve")
        XCTAssertEqual(r.closes.count, 0, "busy closes nothing")
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("runs"), encoding: .utf8), "x\n", "the 0x30 ran nothing")
        release.signal()
        XCTAssertTrue(dead(script), "SIGKILLed once released")
        XCTAssertTrue(wait(10) { r.queue.sync { r.conn.ctlJob == nil } }, "the slot frees at the reap")
        send(r, Self.ctl(["--status", "beta"]))
        XCTAssertTrue(wait(10) { finals(r).count == 3 })
        XCTAssertEqual(Self.object(finals(r).last) as NSDictionary, ["exit": 0] as NSDictionary, "the next 0x30 runs")
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("runs"), encoding: .utf8), "x\nx\n")
    }

    /// When the stream seam's frames were handed over, for the unread-output rows.
    private final class Handed: @unchecked Sendable {
        private let lock = NSLock()
        private var first: Date?
        func add() { lock.withLock { if first == nil { first = Date() } } }
        var at: Date? { lock.withLock { first } }
    }

    /// #1013 (dch #201): a 0x31 the socket has not taken for dch serve's STALL_MS (20 s; 0.5 s here, through
    /// DchCtlOps.stall) closes the connection with no frame, and the running ctl is cut as on a close (SIGTERM
    /// off the seam). A follow has no timeout, so the bound counts from the send (serve.c:2262-2270@v1.73.0, ctl_end 0).
    func testUntakenCtlOutputClosesAfterTheStall() throws {
        let f = try fake("echo $$ > \"$D/pid\"; printf 'line\\n'; exec /bin/sleep 30")
        let r = rig(f.path)
        r.conn.ctl.stall = 0.5
        let handed = Handed()
        r.conn.streamSendOverride = { _, _ in handed.add() }   // never taken
        let sent = record()
        send(r, Self.ctl(["--follow", "alpha"]))
        let script = try XCTUnwrap(pid(f.dir, "pid"))
        XCTAssertTrue(wait(10) { r.closes.count == 1 }, "closed: output not taken")
        let at = try XCTUnwrap(handed.at, "the 0x31 was handed to the socket")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(at), 0.45, "not before the stall")
        XCTAssertEqual(finals(r).count, 0, "no frame, as serve's break")
        XCTAssertTrue(dead(script), "the ctl is cut as on a close")
        XCTAssertEqual(sent.of(script).first?.sig, SIGTERM)
    }

    /// #1013 (dch #201): a ctl with a timeout may leave its output untaken until the stall past that timeout
    /// (serve's max(ctl_end, last_write), serve.c:2264@v1.73.0): with a 3 s timeout (its timer never fired) and a
    /// 0.5 s stall, the close comes no sooner than 3.5 s after the 0x30.
    func testACtlWithATimeoutGetsTheStallPastIt() throws {
        let f = try fake("echo $$ > \"$D/pid\"; printf 'line\\n'; exec /bin/sleep 30")
        let timers = Timers()
        let r = rig(f.path, timeout: 3, timers: timers)
        r.conn.ctl.stall = 0.5
        let handed = Handed()
        r.conn.streamSendOverride = { _, _ in handed.add() }   // never taken
        let start = Date()
        send(r, Self.ctl(["--read", "alpha"]))
        let script = try XCTUnwrap(pid(f.dir, "pid"))
        XCTAssertTrue(wait(20) { r.closes.count == 1 }, "closed: output not taken")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 3.45, "not before the timeout plus the stall")
        XCTAssertNotNil(handed.at, "the 0x31 was handed to the socket")
        XCTAssertEqual(timers.delay(0), 3)
        XCTAssertEqual(finals(r).count, 0, "no frame: the timeout never fired")
        XCTAssertTrue(dead(script), "the ctl is cut as on a close")
    }

    /// #1013: output the socket takes in time never closes, however long the ctl streams past its timeout plus the
    /// stall: the bound restarts at each send once the timeout has passed (serve's last_write, serve.c:838-839, :875).
    func testCtlOutputTakenInTimeKeepsTheConnection() throws {
        let f = try fake("i=0; while [ $i -lt 14 ]; do echo $i; /bin/sleep 0.15; i=$((i+1)); done")
        let timers = Timers()
        let r = rig(f.path, timeout: 0.2, timers: timers)   // never fired: dch runs on past it
        r.conn.ctl.stall = 1
        let frames = r.frames
        r.conn.streamSendOverride = { frame, done in
            frames.lock.withLock { frames.all.append(frame) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { done(false) }   // taken 0.05 s later
        }
        send(r, Self.ctl(["--read", "alpha"]))
        XCTAssertTrue(wait(15) { finals(r).count == 1 })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 0] as NSDictionary)
        XCTAssertEqual(bytes(r, DchFrame.ctlStdout), Data((0..<14).map { "\($0)\n" }.joined().utf8), "every line, in order")
        XCTAssertEqual(r.closes.count, 0, "taken in time: no close")
    }

    /// #852: a server stop (DchSessionServer.stop, through DchConnection.serverStop) cuts with dch serve's
    /// 2 s grace whatever the verb (serve.c:1251@v1.45.1, :1480-1481@v1.45.1; v1.57.0 serve.c:1281-1286, :1522-1523): an agent verb's 660 s goes, and so
    /// does the long grace of one a 0x34 cut before the stop.
    func testAServerStopCutsWithTheTwoSecondGrace() throws {
        for cancelFirst in [false, true] {
            let f = try fake("""
                echo $$ > "$D/pid"; /bin/sleep 30 & echo $! > "$D/kid"
                trap 'echo term >> "$D/sig"' TERM
                printf 'working\\n'; while :; do /bin/sleep 0.05; done
                """)
            let r = rig(f.path)
            send(r, Self.ctl(["--say", "alpha", "--json", "--", "hi"]))
            let dch = try XCTUnwrap(pid(f.dir, "pid")), kid = try XCTUnwrap(pid(f.dir, "kid"))
            XCTAssertTrue(wait(5) { !bytes(r, DchFrame.ctlStdout).isEmpty })
            if cancelFirst {
                send(r, DchFrame.encode(DchFrame.ctlCancel, []))
                XCTAssertTrue(wait(5) { (try? String(contentsOf: f.dir.appendingPathComponent("sig"), encoding: .utf8)) != nil })
            }
            let at = Date()
            r.queue.sync { r.conn.serverStop() }
            XCTAssertEqual(r.closes.count, 1, "closed")
            // #874 (QA #729 INFO-4): a late observation only adds time, so the lower bound holds under load;
            // the upper one is 15 s, far under the 660 s it rules out.
            XCTAssertTrue(wait(15) { Darwin.kill(dch, 0) != 0 }, "SIGKILLed (cancelFirst \(cancelFirst))")
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(at), 1.9, "not before the grace")
            XCTAssertTrue(wait(15) { Darwin.kill(kid, 0) != 0 }, "its group too (cancelFirst \(cancelFirst))")
            XCTAssertLessThan(Date().timeIntervalSince(at), 15, "2 s, not 660 s")
        }
    }

    /// #841: a 0x34 that lands before the spawn (the --xray probe still running) runs nothing and ends the
    /// request with the cancel 0x33.
    func testACancelBeforeTheSpawnRunsNothing() throws {
        let f = try fake("printf '%s\\n' \"$@\" > \"$D/argv\"; echo $$ > \"$D/pid\"; while :; do /bin/sleep 0.05; done")
        let r = rig(f.path)
        let probing = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        r.conn.ctl.xray = { probing.signal(); release.wait(); return true }
        send(r, Self.ctl(["--xray", "alpha", "--follow", "--json"]))
        XCTAssertEqual(probing.wait(timeout: .now() + 5), .success)
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))
        release.signal()
        XCTAssertTrue(wait(5) { finals(r).count == 1 })
        XCTAssertEqual(Self.object(finals(r).first) as NSDictionary, ["exit": 2, "why": "cancel"] as NSDictionary)
        usleep(300_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("argv").path), "nothing ran")
        XCTAssertEqual(r.closes.count, 0)
    }

    /// A 0x34 with nothing running, or after the 0x33, gets no frame; after a 0x33 the same
    /// connection takes the next 0x30 (warm reuse).
    func testAStrayCancelIsIgnoredAndTheConnectionIsReused() throws {
        let f = try fake("printf '%s\\n' \"$1\" >> \"$D/ran\"; printf ok")
        let r = rig(f.path)
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))
        usleep(200_000)
        XCTAssertEqual(all(r).count, 0, "nothing running: no frame")
        for (i, verb) in ["--status", "--read", "-k"].enumerated() {
            send(r, Self.ctl([verb, "alpha"]))
            XCTAssertTrue(wait(5) { finals(r).count == i + 1 }, verb)
            XCTAssertEqual(Self.object(finals(r).last) as NSDictionary, ["exit": 0] as NSDictionary, "no why: \(verb)")
            let n = all(r).count
            send(r, DchFrame.encode(DchFrame.ctlCancel, []))
            usleep(200_000)
            XCTAssertEqual(all(r).count, n, "after the 0x33: no frame")
        }
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("ran"), encoding: .utf8), "--status\n--read\n-k\n")
        XCTAssertEqual(r.closes.count, 0)
        let ops = DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil)["ops"] as? [String] ?? []
        XCTAssertTrue(ops.contains("ctl") && ops.contains("ctl-cancel"), "\(ops)")
    }

    /// A warm connection (it sent a 0x30) closes 300 s after the last frame or reply, through the
    /// injected clock; never while a request runs.
    func testAWarmConnectionClosesAfter300sIdle() throws {
        let f = try fake("[ \"$1\" = --follow ] && { echo $$ > \"$D/pid\"; while [ ! -e \"$D/go\" ]; do /bin/sleep 0.05; done; }; printf ok")
        let r = rig(f.path), clock = Clock()
        r.conn.clock = { clock.now }
        XCTAssertEqual(r.conn.ctlIdle, 300)
        send(r, Self.ctl(["--status", "alpha"]))
        XCTAssertTrue(wait(5) { finals(r).count == 1 })
        clock.advance(299)
        r.queue.sync { r.conn.idleTick() }
        XCTAssertEqual(r.closes.count, 0, "299 s")
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))   // a frame: the idle time starts again
        clock.advance(250)
        r.queue.sync { r.conn.idleTick() }
        XCTAssertEqual(r.closes.count, 0, "250 s since the last frame")
        send(r, Self.ctl(["--follow", "alpha"]))
        clock.advance(1000)
        r.queue.sync { r.conn.idleTick() }
        XCTAssertEqual(r.closes.count, 0, "a running request is not idle")
        try Data().write(to: f.dir.appendingPathComponent("go"))
        XCTAssertTrue(wait(5) { finals(r).count == 2 })
        clock.advance(299)
        r.queue.sync { r.conn.idleTick() }
        XCTAssertEqual(r.closes.count, 0, "299 s since the reply")
        clock.advance(1)
        r.queue.sync { r.conn.idleTick() }
        XCTAssertEqual(r.closes.count, 1, "300 s: closed")
    }

    /// The idle check is armed by the 0x30 itself: with a short idle it closes on its own.
    func testTheIdleCheckRunsOnItsOwn() throws {
        let f = try fake("printf ok")
        let r = rig(f.path)
        r.conn.ctlIdle = 0.3
        send(r, Self.ctl(["--status", "alpha"]))
        XCTAssertTrue(wait(5) { finals(r).count == 1 })
        XCTAssertTrue(wait(5) { r.closes.count == 1 }, "closed without a tick from the test")
        let cold = rig(f.path)
        cold.conn.ctlIdle = 0.3
        send(cold, DchFrame.encode(DchFrame.ctlCancel, []))
        usleep(1_800_000)
        XCTAssertEqual(cold.closes.count, 0, "a connection that never sent a 0x30 is not warm")
    }

    /// Every refusal is one 0x13 and runs nothing: the dch is never even chosen. #841, as dch 1.42
    /// serve: the FIN follows it, on a fresh connection and on a warm one.
    func testRefusalsRunNothingAndClose() throws {
        let missing = tempDir("ctl-missing").appendingPathComponent("nope").path
        let bad: [Data] = [
            DchFrame.encode(DchFrame.ctl, Array("not json".utf8)), DchFrame.encode(DchFrame.ctl, []),
            DchFrame.encode(DchFrame.ctl, json: ["argv": ["--read", 7] as [Any]]), DchFrame.encode(DchFrame.ctl, json: ["args": ["--read", "a"]]),
            Self.ctl(["--status"]), Self.ctl(["--config", "x"]), Self.ctl(["serve", "x"]), Self.ctl(["-h", "x"]),
            Self.ctl(["--read", "alpha", "--config"]), Self.ctl(["--read", "-alpha"]), Self.ctl(["--send", "alpha", "-k", "b"]),
            Self.ctl(["--read", "alpha"], ["cwd": "/"]), Self.ctl(["--spawn", "alpha"], ["cwd": missing]),
            Self.ctl(["--forget", "alpha", "-f"]), Self.ctl(["--read", "otherhost:alpha"]),
        ]
        for (i, frame) in bad.enumerated() {
            let reached = Recorder()
            let r = rig("/nonexistent/dch", reached: reached)
            send(r, frame)
            XCTAssertEqual(all(r).count, 1, "\(i): one reply")
            XCTAssertEqual(all(r).first.map(Self.type), DchFrame.error, "\(i)")
            XCTAssertNil(Self.object(all(r).first)["code"], "\(i): uncoded, as serve's")
            XCTAssertEqual(r.closes.count, 1, "\(i): then the FIN")
            XCTAssertEqual(reached.count, 0, "\(i)")
            XCTAssertFalse(r.queue.sync { r.conn.inFlight }, "\(i)")
            if i == 12 { XCTAssertEqual(Self.object(all(r).first)["message"] as? String, DchCtl.noDirectory) }
            if i == 14 { XCTAssertEqual(Self.object(all(r).first)["message"] as? String, DchCtl.localOnly) }
        }
        // A dch that cannot start: one 0x13, then the FIN.
        let r = rig("/nonexistent/dch")
        send(r, Self.ctl(["--status", "alpha"]))
        XCTAssertTrue(wait(5) { r.closes.count == 1 })
        XCTAssertEqual(all(r).count, 1)
        XCTAssertEqual(Self.object(all(r).last)["message"] as? String, "dch could not be run")
        XCTAssertFalse(r.queue.sync { r.conn.inFlight })
        // No dch at all: the same.
        let none = rig(nil)
        send(none, Self.ctl(["--status", "alpha"]))
        XCTAssertEqual(Self.object(all(none).last)["message"] as? String, "dch is not available on this Mac")
        XCTAssertEqual(none.closes.count, 1)
        // A warm connection too (serve: closing is set before every 0x30 that does not run).
        let f = try fake("printf ok")
        let warm = rig(f.path)
        send(warm, Self.ctl(["--status", "alpha"]))
        XCTAssertTrue(wait(5) { finals(warm).count == 1 })
        XCTAssertEqual(warm.closes.count, 0)
        send(warm, Self.ctl(["--read", "-alpha"]))
        XCTAssertEqual(Self.object(all(warm).last)["message"] as? String, DchControlOps.dashNameRefusal)
        XCTAssertEqual(warm.closes.count, 1)
    }

    /// "Run commands from iPhone" gates only 0x28/0x29: ctl's mutating verbs follow attach input
    /// (0x10), which no setting gates; the peer and owner check is the gate (RemoteFramesGoldenTests).
    func testMutatingVerbsDoNotFollowTheCommandsSetting() throws {
        let f = try fake("printf '%s ' \"$@\" >> \"$D/ran\"; echo >> \"$D/ran\"")
        let r = rig(f.path)
        XCTAssertFalse(r.conn.commands.enabled())
        for argv in [["--send", "alpha", "--", "hi"], ["--run", "alpha", "ls"], ["--keys", "alpha", "ctrl+c"],
                     ["-k", "alpha"], ["-m", "alpha", "A"], ["-d", "alpha"], ["--say", "alpha", "--json", "--", "go"]] {
            let n = finals(r).count
            send(r, Self.ctl(argv))
            XCTAssertTrue(wait(5) { finals(r).count == n + 1 }, "\(argv)")
            XCTAssertEqual(Self.object(finals(r).last)["exit"] as? Int, 0, "\(argv)")
        }
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("ran"), encoding: .utf8).split(separator: "\n").count, 7)
        let ops = DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, commands: false)["ops"] as? [String] ?? []
        XCTAssertTrue(ops.contains("ctl"), "listed whatever the commands setting says")
    }

    /// --spawn, --revive and 0x02 share one create gate, and "create" leaves ops with it. #841 (QA #680
    /// INFO-8): the Mac-only 0x0c revive and 0x0d restart start processes too, so they follow it.
    func testCreateGateCoversSpawnReviveAndCreate() throws {
        let f = try fake("printf '%s\\n' \"$1\" >> \"$D/ran\"")
        for argv in [["--spawn", "alpha", "--", "/bin/sh"], ["--revive", "alpha", "--json"]] {
            let r = rig(f.path)
            r.conn.createAllowed = { false }
            send(r, Self.ctl(argv))
            XCTAssertEqual(Self.object(all(r).last)["message"] as? String, DchCtl.createOff, "\(argv)")
            XCTAssertEqual(r.closes.count, 1, "\(argv): a refusal, then the FIN")
        }
        let r = rig(f.path)
        r.conn.createAllowed = { false }
        send(r, DchFrame.encode(DchFrame.create, json: ["name": "alpha", "command": ["/bin/sh"]]))
        XCTAssertEqual(Self.object(all(r).last)["message"] as? String, DchCtl.createOff, "0x02 too")
        XCTAssertNil(r.conn.attachedSession, "nothing attached")
        for (frame, json) in [(DchFrame.revive, ["name": "alpha"]), (DchFrame.restart, ["names": ["alpha"]])] as [(UInt8, [String: Any])] {
            let n = all(r).count
            send(r, DchFrame.encode(frame, json: json))
            XCTAssertEqual(all(r).count, n + 1, "answered at once, before any dch is looked at")
            XCTAssertEqual(Self.object(all(r).last)["message"] as? String, DchCtl.createOff, "\(frame)")
            XCTAssertFalse(r.queue.sync { r.conn.inFlight })
        }
        XCTAssertEqual(r.closes.count, 0, "a Mac-only refusal closes nothing")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("ran").path))
        let off = DchFrame.machineInfo(deviceID: "d", hostname: "h", wakeId: nil, create: false)["ops"] as? [String] ?? []
        XCTAssertFalse(off.contains("create"))
        XCTAssertTrue(off.contains("ctl"))
        let on = rig(f.path)
        for (frame, json) in [(DchFrame.revive, ["name": "alpha"]), (DchFrame.restart, ["names": ["alpha"]])] as [(UInt8, [String: Any])] {
            let n = finals(on).count
            send(on, DchFrame.encode(frame, json: json))
            XCTAssertTrue(wait(5) { finals(on).count == n + 1 })
            XCTAssertNotEqual(Self.object(finals(on).last)["message"] as? String, DchCtl.createOff, "create on: past the gate (\(frame))")
        }
        for argv in [["--spawn", "alpha", "--", "/bin/sh"], ["--revive", "alpha", "--json"]] {
            let n = finals(on).count
            send(on, Self.ctl(argv))
            XCTAssertTrue(wait(5) { finals(on).count == n + 1 })
            XCTAssertEqual(finals(on).last.map(Self.type), DchFrame.ctlExit, "\(argv)")
        }
        XCTAssertEqual(try String(contentsOf: f.dir.appendingPathComponent("ran"), encoding: .utf8), "--spawn\n--revive\n")
    }

    // MARK: - #841: dch 1.42 serve's connection rules

    /// A ctl connection, running or warm, takes 0x08, 0x03, 0x30 and 0x34 only; any other frame serve reads
    /// whole (0x01-0x09, 0x2e) is one 0x13 "a ctl connection takes only ctl frames", then the FIN, and is
    /// not handled. QA #680 INFO-2: a 0x2e there is refused, so no watch stream lives on a connection the
    /// ctl idle check closes. QA #688 INFO-1: the rest (0x10, 0x0a, a Mac-only request, an unknown type)
    /// is dropped unread as serve drops it: no frame, no close, and the connection still runs a 0x30.
    func testACtlConnectionTakesOnlyCtlFrames() throws {
        let f = try fake("[ \"$1\" = --follow ] && { echo $$ > \"$D/pid\"; while :; do /bin/sleep 0.05; done; }; printf ok")
        func warm() -> Rig {
            let r = rig(f.path)
            send(r, Self.ctl(["--status", "alpha"]))
            XCTAssertTrue(wait(5) { finals(r).count == 1 })
            return r
        }
        let r = warm()
        send(r, DchFrame.encode(DchFrame.machineInfo, []))
        XCTAssertTrue(wait(5) { all(r).contains { Self.type($0) == DchFrame.machineInfoResp } }, "0x08")
        send(r, DchFrame.encode(DchFrame.list, []))
        XCTAssertTrue(wait(5) { all(r).contains { Self.type($0) == DchFrame.listResp } }, "0x03")
        send(r, DchFrame.encode(DchFrame.ctlCancel, []))
        XCTAssertEqual(r.closes.count, 0)
        let kills = Recorder()
        let others: [Data] = [
            DchFrame.encode(DchFrame.watch, json: [:]), DchFrame.encode(DchFrame.attach, json: ["name": "alpha"]),
            DchFrame.encode(DchFrame.create, json: ["name": "alpha"]), DchFrame.encode(DchFrame.kill, json: ["name": "alpha"]),
            DchFrame.encode(DchFrame.rename, json: ["name": "alpha", "alias": "A"]), DchFrame.encode(DchFrame.snapshot, []),
            DchFrame.encode(DchFrame.resize, json: [:]), DchFrame.encode(DchFrame.redraw, []),
        ]
        for frame in others {
            let w = warm()
            w.conn.kill = { _ in kills.add() }
            w.conn.rename = { _, _ in kills.add(); return nil }
            send(w, frame)
            XCTAssertEqual(all(w).count, 3, "one reply: \(Self.type(frame))")
            XCTAssertEqual(Self.object(all(w).last)["message"] as? String, DchCtl.ctlOnly, "\(Self.type(frame))")
            XCTAssertEqual(w.closes.count, 1, "then the FIN: \(Self.type(frame))")
            XCTAssertFalse(w.conn.watching)
            XCTAssertNil(w.conn.attachedSession)
        }
        XCTAssertEqual(kills.count, 0, "nothing handled")
        let dropped: [Data] = [
            DchFrame.encode(DchFrame.data, [0x61]), DchFrame.encode(DchFrame.putClipboard, []),
            DchFrame.encode(DchFrame.history, []), DchFrame.encode(0x7f, []),
        ]
        let handled = Recorder()
        for frame in dropped {
            let w = warm()
            w.conn.ops.binary = { handled.add(); return nil }
            send(w, frame)
            usleep(100_000)
            XCTAssertEqual(all(w).count, 2, "no reply: \(Self.type(frame))")
            XCTAssertEqual(w.closes.count, 0, "no close: \(Self.type(frame))")
            send(w, Self.ctl(["--status", "alpha"]))
            XCTAssertTrue(wait(5) { finals(w).count == 2 }, "still a ctl connection: \(Self.type(frame))")
        }
        XCTAssertEqual(handled.count, 0, "nothing handled")
        // While the ctl runs: the refusal closes, and the close ends the ctl.
        let running = rig(f.path)
        send(running, Self.ctl(["--follow", "alpha"]))
        let script = pid(f.dir, "pid")
        send(running, DchFrame.encode(DchFrame.snapshot, []))
        XCTAssertEqual(Self.object(all(running).last)["message"] as? String, DchCtl.ctlOnly)
        XCTAssertEqual(running.closes.count, 1)
        XCTAssertTrue(dead(script))
        // A connection that never ran a ctl is not one: a refused 0x30 closes it before anything else matters.
        let cold = rig(f.path)
        send(cold, DchFrame.encode(DchFrame.ctlCancel, []))
        send(cold, DchFrame.encode(DchFrame.snapshot, []))
        XCTAssertEqual(all(cold).map(Self.type), [DchFrame.snapshotResp])
    }

    /// serve's on_ctl: a 0x30 on an attached or watch connection, or beside a Mac-only request in flight,
    /// is one 0x13 "ctl needs its own connection"; nothing runs, nothing closes, no idle check is armed.
    func testCtlNeedsItsOwnConnection() throws {
        let f = try fake("printf '%s\\n' \"$1\" >> \"$D/ran\"")
        // A watch stream.
        let w = rig(f.path)
        let hub = DchWatchHub(schedule: DchWatchHub.schedule(on: w.queue))
        hub.remoteDir = { "/ctl-test" }
        hub.sidekick = { DchSidekickOps.Value(pattern: "", updated: 0) }
        w.queue.sync { hub.island(DchWatchHub.Cache(dir: "/ctl-test", rows: [])) }
        w.conn.watch = hub
        w.conn.ctlIdle = 0.3
        send(w, DchFrame.encode(DchFrame.watch, json: [:]))
        XCTAssertTrue(w.queue.sync { w.conn.watching })
        let n = all(w).count
        send(w, Self.ctl(["--status", "alpha"]))
        XCTAssertEqual(all(w).count, n + 1)
        XCTAssertEqual(Self.object(all(w).last)["message"] as? String, DchCtl.ownConnection)
        // An attached connection (a pty running /bin/cat, never dch).
        let a = rig(f.path)
        a.conn.ctlIdle = 0.3
        a.conn.spawn = { _, _, cols, rows, out, exit in
            try PtyChild(exe: "/bin/cat", args: [], env: ["PATH": "/usr/bin:/bin"], cols: cols, rows: rows, onOutput: out, onExit: exit)
        }
        send(a, DchFrame.encode(DchFrame.attach, json: ["name": "alpha"]))
        XCTAssertEqual(a.conn.attachedSession, "alpha")
        send(a, Self.ctl(["--status", "alpha"]))
        XCTAssertEqual(Self.object(all(a).last)["message"] as? String, DchCtl.ownConnection)
        // A Mac-only request in flight (its dch lookup held).
        let m = rig(f.path)
        let held = DispatchSemaphore(value: 0), asked = DispatchSemaphore(value: 0)
        m.conn.ops.binary = { asked.signal(); held.wait(); return nil }
        send(m, DchFrame.encode(DchFrame.history, []))
        XCTAssertEqual(asked.wait(timeout: .now() + 5), .success)
        send(m, Self.ctl(["--status", "alpha"]))
        XCTAssertEqual(all(m).count, 1)
        XCTAssertEqual(Self.object(all(m).last)["message"] as? String, DchCtl.ownConnection)
        held.signal()
        XCTAssertTrue(wait(5) { all(m).count == 2 }, "the history request still gets its reply")
        usleep(1_500_000)
        for c in [w, a, m] { XCTAssertEqual(c.closes.count, 0, "no close, no idle check") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("ran").path), "nothing ran")
    }

    /// The idle re-check waits at least 1 s: with a 0 s idle and a ctl running it ticks once a second,
    /// never in a loop on the connection's queue.
    func testTheIdleCheckNeverSpins() throws {
        let f = try fake("echo $$ > \"$D/pid\"; while [ ! -e \"$D/go\" ]; do /bin/sleep 0.05; done; printf ok")
        let r = rig(f.path), ticks = Recorder()
        r.conn.ctlIdle = 0
        r.conn.clock = { ticks.add(); return Date() }
        send(r, Self.ctl(["--status", "alpha"]))
        usleep(1_500_000)
        XCTAssertLessThan(ticks.count, 10, "a tick a second while it runs")
        XCTAssertEqual(r.closes.count, 0, "running: not idle")
        try Data().write(to: f.dir.appendingPathComponent("go"))
        XCTAssertTrue(wait(5) { r.closes.count == 1 }, "idle once it ended")
    }
}
