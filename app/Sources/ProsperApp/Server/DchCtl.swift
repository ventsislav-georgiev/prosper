import Darwin
import ProsperDCH
import Foundation

/// #838: the remote-frames "ctl" op (docs/protocol/remote-frames.md, 0x30-0x33). A client sends
/// dch's argv minus the program; this Mac runs its own dch with it, never through a shell, behind
/// a per-verb and per-flag allowlist, and streams stdout and stderr back. Seamed: no test runs dch.
struct DchCtlOps: Sendable {
    /// The dch attach and create run (DchCommand.dchPath, the bundled one first). Under XCTest only
    /// a test's dchPathOverride: nil there refuses the request, so an unstubbed test runs no dch.
    /// #2494 (Q4): with a dch shim set, the shim when its `info` names a compat_dch, else nil (refused).
    var path: @Sendable () -> String? = {
        NSClassFromString("XCTestCase") == nil || DchCommand.dchPathOverride != nil ? SessionBackends.ctlPath(dch: DchCommand.dchPath) : nil
    }
    /// #2494 (Q4): whether "ctl" and "ctl-cancel" go in the handshake's ops: dch, or a dch shim with compat_dch.
    var offered: @Sendable () -> Bool = { SessionBackends.ctlPath(dch: "") != nil }
    /// Remote Terminal's one dir, as list, kill and rename.
    var env: @Sendable () -> [String: String] = { DchCommand.remoteEnv() }
    /// Non-follow verbs but DchCtl.longVerbs: dch serve's CTL_MS.
    var timeout: TimeInterval = 60
    /// DchCtl.longVerbs wait for an agent: dch's own 600 s idle wait (DCH_AGENT_TIMEOUT_MS) plus margin,
    /// dch serve's CTL_LONG_MS. #852: --run too (rframe.c:470@v1.45.1): typing into an agent can take ~60 s.
    var agentTimeout: TimeInterval = 660
    /// #856: arms the timeout's timer; tests record it and fire it by hand.
    var after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = DchCtl.after
    /// #1680: waits `delay` s (serve's CTL_RETRY_MS) before the one rerun of a follow that was busy at its start; tests
    /// record it and return at once. The wait ends early never: a cut or 0x34 during it is seen by the rerun.
    var retryWait: @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// #1693: runs between a run's reap and its busy decision; tests cut the job there, the window a cut can land in.
    var afterReap: @Sendable () -> Void = {}
    /// stdout + stderr of a non-follow verb.
    var cap = 8 << 20
    /// #1013: dch serve's STALL_MS (#201, serve.c:85 and :2262-2270@v1.73.0): a 0x31/0x32 the socket has not taken
    /// this long closes the connection, counted from the send or from the ctl's timeout when that is later.
    var stall: TimeInterval = 20

    /// The timeout `verb` runs under (not --follow: it has none).
    func timeout(of verb: String) -> TimeInterval { DchCtl.longVerbs.contains(verb) ? agentTimeout : timeout }
    /// #3320: the same of a whole argv: a --spawn with --say-stdin waits for its agent (serve: CTL_STDIN | CTL_LONG).
    func timeout(for argv: [String]) -> TimeInterval { DchCtl.saysStdin(argv) ? agentTimeout : timeout(of: argv.first ?? "") }
    func grace(for argv: [String]) -> TimeInterval { DchCtl.saysStdin(argv) ? agentGrace : grace(of: argv.first ?? "") }
    /// #3320: serve's CTL_IN_MS: a stdin that neither gets a due byte nor is read for this long ends its verb ("timeout").
    var inputStall: TimeInterval = 30
    /// #3320: the clock of `inputStall`, seconds.
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// #841 r4: the SIGKILL backstop after a 0x34's or a close's SIGTERM (tests set it small).
    var agentGrace: TimeInterval = DchCtl.agentGrace
    /// The grace `verb` gets: `agentGrace` for DchCtl.longVerbs, else DchCtl.cancelGrace.
    func grace(of verb: String) -> TimeInterval { DchCtl.longVerbs.contains(verb) ? agentGrace : DchCtl.cancelGrace }

    /// "xray" in ops, and --xray allowed: the dch ctl runs answers `--version` with at least
    /// DchCtl.xrayMinDch. The probe is DchCommand's (cached per path and mtime, bounded at 4 s), so
    /// never on the connection's queue. Under XCTest false: no test probes a dch.
    var xray: @Sendable () -> Bool = {
        NSClassFromString("XCTestCase") == nil && DchCtl.hasXray(DchCommand.probedVersion(DchCommand.dchPath))
    }
    /// #2496 (3c): the dch shim the phone's X-ray goes through: its `xray NAME FORM...` at its own path (no compat_dch
    /// needed) when its `info` lists `xray`; else "xray" leaves ops and --xray is refused. nil: dch, as before.
    var shim: @Sendable () -> DchShimBackend? = { SessionBackends.shim }
    /// #2496: "xray" in ops and --xray allowed: with a dch shim its `xray` verb decides, else `xray` (dch's version).
    func xrayOffered() -> Bool {
        if let s = shim() { return s.offers("xray") }
        return xray()
    }
    /// #2169, #2172: the host dch's version for --xray's gated flags (DchCtl.xrayGated), the same cached probe. Under XCTest nil.
    var xrayDch: @Sendable () -> [Int]? = {
        NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion(DchCommand.dchPath) : nil
    }
    /// #3319: the version of the binary at `path` (`path()`'s answer to a 0x30; nil, for the hello: the one it would be
    /// now), for DchCtl.served: dch's by the cached probe `xray` uses (bounded at 4 s, so never on the connection's queue),
    /// a dch shim's `compat_dch`. nil: not known, none is served. Under XCTest nil: no test probes a dch.
    var dch: @Sendable (_ path: String?) -> [Int]? = { path in
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        let shim = SessionBackends.shim
        return (path ?? SessionBackends.ctlPath(dch: DchCommand.dchPath, shim: shim)).flatMap {
            DchCtl.version(of: $0, shim: shim, probe: { DchCommand.probedVersion($0) })
        }
    }
    /// #3334: "xray-recent" in ops and --recent on --xray allowed: the dch that runs --xray is DchCtl.xrayRecentMinDch or
    /// later. Never with a dch shim: its `xray` verb does not say which flags it takes.
    func xrayRecent() -> Bool {
        shim() == nil && xray() && (xrayDch().map { DchCommand.isAtLeast($0, DchCtl.xrayRecentMinDch) } ?? false)
    }
    /// #3319: the ops of DchCtl.served's verbs for the hello, and #3334's "xray-recent".
    func servedOps() -> [String] { DchCtl.servedOps(dch(nil)) + (xrayRecent() ? ["xray-recent"] : []) }
}

enum DchCtl {
    static let createOff = "creating sessions is off on this host"
    static let noDirectory = "no such directory"
    /// #885: dch serve's words for an argv or cwd it cannot read (ctl_request, v1.58.0 serve.c:1232-1233), then the FIN.
    static let unreadable = "malformed ctl request: argv must be an array of strings, cwd a string, stdin a number"
    static let xrayOff = "xray not supported by this host"
    static let localOnly = "a session name with ':' is local only"
    /// #841, dch 1.42 serve's words: a 0x30 on an attached or watch connection (or beside another request), no close.
    static let ownConnection = "ctl needs its own connection"
    /// #841: a frame dch serve reads whole (0x01-0x09, 0x2e) but 0x08 or 0x03, on a ctl connection (running or warm), then the FIN.
    static let ctlOnly = "a ctl connection takes only ctl frames"
    /// #841: a 0x30 while this connection's ctl runs; the connection stays open. serve.c's BUSY_JSON byte for byte.
    static let busy = DchFrame.encode(DchFrame.error, Array(#"{"code":"busy","message":"a ctl is already running on this connection"}"#.utf8))
    /// #841: serve's CTL_GRACE_MS: a 0x34's or a close's SIGTERM, then SIGKILL to the group this long after.
    /// #852: a cap's and a timeout's too, and every cut's on a server stop (serve.c:1251-1264@v1.45.1).
    static let cancelGrace: TimeInterval = 2
    /// #841 r4 (dch's ruling, 2026-11-10): an agent verb's grace instead. On SIGTERM dch 1.46.0+ --say/--run/--revive
    /// stop at a safe point (Ctrl-U take-back, up to 30 s DCH_AGENT_LAND_MS for a paste to paint) and --stop
    /// types its resume message; a SIGKILL at 2 s cuts that short. dch serve's CTL_LONG_MS.
    static let agentGrace: TimeInterval = 660
    /// dch serve's CTL_LONG verbs (rframe.c:470-485@v1.45.1): the 660 s timeout and grace.
    static let longVerbs: Set<String> = ["--say", "--stop", "--revive", "--run", "--restart", "--view-agent", "--put-file"]   // #3319, #3320: the last three, rframe.c:606-627@v1.310.0
    /// dch's CTL_ARGV_MAX.
    static let argvMax = 1024
    /// #1680: serve's CTL_RETRY_MS (serve.c:101@v1.99.0) and the stderr of a follow the master had no subscriber slot for.
    static let retryDelay: TimeInterval = 1
    static let busyText = Array("dch: busy\n".utf8)

    /// #1357 (P9): the first dch whose serve ctl_xray is `.xray`'s allowlist. #1247 ported rframe.c@v1.99.0 (flags, words,
    /// order of checks, --budget-ms, refOK's code points). Re-read at v1.78.0 (rframe.c:630-694): the same eleven flags,
    /// words, order, anchor/scope/budget/search checks, but no #446 exemption, so serve refuses --follow with --tasks or
    /// --memory (:673-680) where `.xray` allows it. That exemption is v1.91.0's (rframe.c:676); ctl_xray and its helpers are
    /// byte-identical from v1.91.0 to v1.99.0. Left as before: xr_ref_parse's grammar ("not a ref": only a blank text and
    /// a text starting with "-" are refused here, the dch child refuses the rest when it runs) and a 60-byte cut of a
    /// shown word at a scalar boundary.
    static let xrayMinDch = [1, 91, 0]
    static func hasXray(_ version: [Int]?) -> Bool { version.map { DchCommand.isAtLeast($0, xrayMinDch) } ?? false }
    /// #2169: the first dch whose ctl_xray lists --prompts, --refs and --limit (rframe.c:747-835@v1.223.0, dch #767). Below it
    /// they are refused here as an old dch serve words them; it gates only these three, not --xray (xrayMinDch).
    static let xrayPromptsMinDch = [1, 223, 0]
    static func hasXrayPrompts(_ version: [Int]?) -> Bool { version.map { DchCommand.isAtLeast($0, xrayPromptsMinDch) } ?? false }
    /// #2171: the first dch whose exclusion text names all twelve flags (rframe.c:831-834@v1.225.0, dch #774; the mask is v1.224.0's).
    /// Below it, and for an unknown dch, xrayExclusion.
    static let xrayExclusionMinDch = [1, 225, 0]
    /// #2172: the first dch whose ctl_xray lists each flag the phone sends (rframe.c, `git log -S'"--flag"'`, its first tag):
    /// --since and --no-github v1.113.0 (#88), --questions v1.171.0 (#147), --schedules v1.187.0 (#165), --answer and --notify
    /// v1.189.0 (#167). Above a gate the checks are v1.224.0's; the host dch refuses what its own release words otherwise
    /// (--since beside another one-of flag 1.113-1.115, --follow with --schedules at 1.187).
    static let xraySinceMinDch = [1, 113, 0]
    static let xrayQuestionsMinDch = [1, 171, 0]
    static let xraySchedulesMinDch = [1, 187, 0]
    static let xrayAnswerMinDch = [1, 189, 0]
    /// The flags past xrayFlags, each with its first dch; below it a flag is unlisted, as that dch's serve words it.
    static let xrayGated: [String: [Int]] = [
        "--since": xraySinceMinDch, "--no-github": xraySinceMinDch, "--questions": xrayQuestionsMinDch,
        "--schedules": xraySchedulesMinDch, "--answer": xrayAnswerMinDch, "--notify": xrayAnswerMinDch,
        "--prompts": xrayPromptsMinDch, "--refs": xrayPromptsMinDch, "--limit": xrayPromptsMinDch,
        "--recent": xrayRecentMinDch,
    ]
    /// #3334: "xray-recent": the first dch whose ctl_xray lists --recent (rframe.c@45e19819, dch #982).
    static let xrayRecentMinDch = [1, 316, 0]
    /// --recent among the flags of an --xray, never a value spelled so.
    static func saysRecent(_ argv: [String]) -> Bool {
        argv.first == "--xray" && xrayScan(Array(argv.dropFirst(2)), dch: [Int.max]).seen["--recent"] != nil
    }
    static let recentUnlisted = "--recent is not allowed with --xray"

    /// The timeout's timer (DchCtlOps.after's default).
    @Sendable static func after(_ delay: TimeInterval, _ fire: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: fire)
    }

    /// What each allowlisted verb takes after itself. Anything else is refused before dch runs.
    enum Rule: Equatable {
        case name            // <name>
        case alias           // -m <name> <alias>
        case text            // <name> [--] <words...>: no flag before the words
        case read            // <name> [--ansi] [--cursor] [--recent [N]]
        case history         // --json, no name
        case bare            // nothing: the verb alone (--ls-json)
        case revive          // <name> [--as <new>] [--no-message] --json
        case names(all: Bool)  // <name>... --json; --forget: or --all
        case say             // <name> --json -- <text...>
        case xray            // <name> --json | --ref <text> [--scope s] [--full] [--budget-ms n] --json | --follow --json | --chapter <anchor> --json
    }

    /// dch serve's ctl_verbs (rframe.c:470-490@v1.225.0) plus one row serve lacks: #2176, --ls-json alone (the phone's
    /// Agents and Shells tabs; read-only, the list this Mac's own island reads). dch is asked to add the same row to serve.
    static let rules: [String: Rule] = [
        "--read": .read, "--send": .text, "--run": .text, "--keys": .text, "--follow": .name, "--status": .name,
        "-k": .name, "-m": .alias, "-d": .name, "--spawn": .text, "--history": .history, "--revive": .revive,
        "--pin": .names(all: false), "--unpin": .names(all: false), "--forget": .names(all: true),
        "--stop": .names(all: false), "--say": .say, "--xray": .xray, "--ls-json": .bare,
    ]

    /// The verbs that start a process: the create gate (0x02's) decides them.
    static let creating: Set<String> = ["--spawn", "--revive"]

    /// --follow, and --xray --follow: no cap, no timeout. Read from --xray's parse, so a --ref
    /// whose text is "--follow" is not one.
    static func follows(_ argv: [String]) -> Bool {
        argv.first == "--follow" || argv.first == "--xray" && xrayScan(Array(argv.dropFirst(2)), dch: [Int.max]).seen["--follow"] != nil
    }

    /// #2173: the first dch that reads `--search -` / `--ref -` from stdin (dch.c:14663-14674@v1.65.0, ctl_text_read
    /// rframe.c:860-873: to EOF, at most 256 bytes, no LF trimmed; dch fd2fd99). Below it, and for an unknown dch, argv.
    static let xrayStdinMinDch = [1, 65, 0]

    /// #2172, dch serve's ctl_secret (serve.c:1611-1629, on_ctl :1673-1680@v1.224.0), its first --search, --ref or --answer.
    /// --answer: dch takes only `--answer <qid> -` with the text on stdin (dch.c:20943-20954, else "bad usage", exit 2), so
    /// the text becomes "-" and stdin its bytes plus the one LF the child trims. #2173: --search's or --ref's text becomes
    /// "-" and stdin its bytes, no LF (serve adds none), when `xrayDch` is xrayStdinMinDch or later. Any other argv as it
    /// came, stdin nil (/dev/null). Only for an argv refusal() passed (so a --ref never starts with "-"): the walk steps
    /// over values as xrayScan does, so a value spelled "--answer" or "--search" is not the flag.
    static func secret(_ argv: [String], xrayDch: [Int]? = nil) -> (argv: [String], stdin: Data?) {
        guard argv.first == "--xray" else { return (argv, nil) }
        let piped = xrayDch.map { DchCommand.isAtLeast($0, xrayStdinMinDch) } ?? false
        var i = 2
        while i + 1 < argv.count {
            if argv[i] == "--answer", i + 2 < argv.count {
                var run = argv
                run[i + 2] = "-"
                return (run, Data((argv[i + 2] + "\n").utf8))
            }
            if piped, argv[i] == "--search" || argv[i] == "--ref" {
                var run = argv
                run[i + 1] = "-"
                return (run, Data(argv[i + 1].utf8))
            }
            i += xrayValued.contains(argv[i]) || xrayGatedValued.contains(argv[i]) ? 2 : 1
        }
        return (argv, nil)
    }


    // MARK: - #3319: dch serve 1.310.0's verbs behind an op of their own (rframe.c:606-619, ctl_argv :1028-1233)

    /// What a served verb takes after its session name, beside --json.
    enum Tail: Equatable {
        case agents   // --include-agents (--restart)
        case group    // <group> or --auto
        case id       // <id>, "main" too: which verb knows it is dch's to say, as with serve
        case path     // <path>
        case tail     // --shell <id> or --agent <id>
        case file     // <file name>, and no session name before it (--put-file)
        case tell     // --id <id>, --kind <kind> and "-", the text on stdin (--tell)
        case nothing  // --interrupt
    }

    struct Served { let op: String, minDch: [Int], tail: Tail }

    /// Each runs, and its op is in the hello, only while the dch that ctl runs is `minDch` or later.
    static let served: [String: Served] = [
        "--restart": Served(op: "ctl-manage", minDch: [1, 307, 0], tail: .agents),
        "--group-set": Served(op: "ctl-manage", minDch: [1, 307, 0], tail: .group),
        "--stop-shell": Served(op: "ctl-manage", minDch: [1, 307, 0], tail: .id),
        "--view-agent": Served(op: "ctl-manage", minDch: [1, 307, 0], tail: .id),
        "--read-file": Served(op: "ctl-files", minDch: [1, 309, 0], tail: .path),
        "--tail": Served(op: "ctl-tail", minDch: [1, 310, 0], tail: .tail),
        "--put-file": Served(op: "ctl-put", minDch: [1, 310, 0], tail: .file),   // #3320
        "--tell": Served(op: "ctl-tell", minDch: [1, 315, 0], tail: .tell),   // #3334, rframe.c@v1.315.0
        "--interrupt": Served(op: "ctl-interrupt", minDch: [1, 316, 0], tail: .nothing),   // #3334, rframe.c@45e19819
    ]

    // MARK: #3320: requests that carry bytes ("stdin":N on the 0x30, then N bytes in 0x38 frames)

    /// serve's "ctl-stdin": the first dch whose --spawn takes --say-stdin.
    static let sayStdinMinDch = [1, 308, 0]
    static func hasSayStdin(_ dch: [Int]?) -> Bool { dch.map { DchCommand.isAtLeast($0, sayStdinMinDch) } ?? false }
    static let putMax = 32 << 20        // PUT_MAX
    static let sayStdinMax = 262_144    // SAY_IN_MAX
    static let tellMax = 12_001         // TELL_MAX + 1: the text and one LF

    /// #3669: serve's "ctl-say-stdin" and "ctl-revive-model": the first dch whose --say takes --say-stdin, and whose
    /// --revive there takes --model and --effort (rframe.c@v1.320.0).
    static let farTalkMinDch = [1, 320, 0]
    static let reviveModelOp = "ctl-revive-model"
    static func hasFarTalk(_ dch: [Int]?) -> Bool { dch.map { DchCommand.isAtLeast($0, farTalkMinDch) } ?? false }

    /// #3669: exactly `--say <name> --say-stdin --json`. serve takes the two flags in either order; dch sends them in this one.
    static func sayPiped(_ argv: [String]) -> Bool {
        argv.count == 4 && argv[0] == "--say" && argv[2] == "--say-stdin" && argv[3] == "--json"
    }

    /// #3669: exactly `--revive <name> --json`, then `--model <m>`, `--effort <e>` or both, in this order.
    static func revivesOn(_ argv: [String]) -> Bool {
        guard argv.count >= 5, argv[0] == "--revive", argv[2] == "--json" else { return false }
        var rest = argv.dropFirst(3)
        for flag in ["--model", "--effort"] where rest.first == flag {
            guard let value = rest.dropFirst().first, modelOK(value) else { return false }
            rest = rest.dropFirst(2)
        }
        return rest.isEmpty
    }

    /// dch's ctl_model_ok (rframe.c:732-740@v1.320.0): one word of 1 to 128 printable ASCII characters, no leading "-".
    static func modelOK(_ s: String) -> Bool {
        (1...128).contains(s.utf8.count) && s.utf8.first != 0x2d && s.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }

    /// --say-stdin among --spawn's flags: before "--" and before its command's first word. #3669: or a --say's one form.
    static func saysStdin(_ argv: [String]) -> Bool {
        sayPiped(argv) || argv.first == "--spawn" && argv.dropFirst(2).prefix { isFlag($0) && $0 != "--" }.contains("--say-stdin")
    }

    /// The most bytes `argv` may have on its stdin; nil: it takes none.
    static func stdinMax(_ argv: [String]) -> Int? {
        switch argv.first {
        case "--put-file": putMax
        case "--tell": tellMax
        default: saysStdin(argv) ? sayStdinMax : nil
        }
    }

    /// ctl_check's N (rframe.c:1240-1255@v1.310.0), for an argv that may run.
    static func stdinRefusal(_ argv: [String], _ count: Int?) -> String? {
        let verb = argv.first ?? ""
        guard let max = stdinMax(argv) else { return count == nil ? nil : "\(xrayShown(verb)) takes no stdin" }
        guard let count, count >= 1, count <= max else { return "\(verb) wants \"stdin\" with 1 to \(max) bytes" }
        return nil
    }

    /// dch's put_name_ok (rframe.c:731-736@v1.310.0): one name of 1 to 255 bytes, never a path or a flag.
    static func fileNameOK(_ s: String) -> Bool {
        (1...255).contains(s.utf8.count) && s.utf8.first != 0x2d && s != "." && s != ".." && !s.utf8.contains(0x2f) && textOK(s, max: 255)
    }

    /// --put-file, after its op: exactly the verb, one file name and --json, so no host word (this Mac's dch would dial on
    /// to it as this Mac). serve takes the two words in either order; dch always sends them in this one.
    private static func putRefusal(_ argv: [String]) -> String? {
        var named = false
        for w in argv.dropFirst() where w != "--json" {
            guard !named, fileNameOK(w) else {
                return "--put-file wants one file name of 1 to 255 bytes, no '/', no control characters, no leading '-', and --json"
            }
            named = true
        }
        return named && argv.count == 3 && argv[2] == "--json" ? nil : "--put-file takes one file name and one --json"
    }

    /// serve's CTL_FINISH: told to /exit an agent, it must reach the relaunch, so no SIGKILL ever follows a cut
    /// (DchCtlJob), and a server stop sends it nothing at all (ctl_cut, ctl_wait: serve.c:1787-1806, :2184-2237@v1.310.0).
    static let finishing: Set<String> = ["--restart"]

    static let restartOff = "--restart is off on this host (needs dch serve --allow-create)"   // serve.c:1923-1925

    static func servedOps(_ dch: [Int]?) -> [String] {
        guard let dch else { return [] }
        return Set(served.values.filter { DchCommand.isAtLeast(dch, $0.minDch) }.map(\.op) + (hasSayStdin(dch) ? ["ctl-stdin"] : [])
            + (hasFarTalk(dch) ? [reviveModelOp, "ctl-say-stdin"] : [])).sorted()
    }

    /// DchCtlOps.dch's body. With a dch shim only its own `compat_dch`, and only for its own path: never dch's version.
    static func version(of path: String, shim: DchShimBackend?, probe: (String) -> [Int]?) -> [Int]? {
        guard let shim else { return probe(path) }
        return shim.path == path ? shim.handshake?.compatDch : nil
    }

    /// dch's text_ok (rframe.c:547-558): at most `max` code points, none a cp_ctl (nameOK's, but "/" is fine).
    static func textOK(_ s: String, max: Int) -> Bool {
        s.unicodeScalars.count <= max && !s.unicodeScalars.contains { c in
            let v = c.value
            return v < 0x20 || (0x7f..<0xa0).contains(v) || (0x202a...0x202e).contains(v) || (0x2066...0x2069).contains(v)
                || [0x200e, 0x200f, 0x061c, 0x2028, 0x2029].contains(v)
        }
    }

    /// dch's ctl_path_ok (rframe.c:719-723): 1 to 4096 bytes, no control character, no leading "-".
    static func pathOK(_ s: String) -> Bool { (1...4096).contains(s.utf8.count) && s.utf8.first != 0x2d && textOK(s, max: 4096) }

    /// ctl_check for a served verb, in serve's order and words: the count, the op (an old serve's words for a verb it
    /// lacks), the name, each word as it comes, then what is missing or too many, a ":" in the name, the create gate.
    private static func servedRefusal(_ argv: [String], _ rule: Served, create: Bool, dch: [Int]?) -> String? {
        let verb = argv[0]
        guard argv.count >= 2 else { return "a ctl request takes a verb and a session name" }
        guard argv.count <= argvMax else { return "too many arguments" }
        guard let dch, DchCommand.isAtLeast(dch, rule.minDch) else { return "\(verb) is not allowed" }
        if rule.tail == .file { return putRefusal(argv) }   // #3320: no session name, and not behind the create gate
        let nameWhy = nameRefusal(argv[1])
        if let nameWhy, nameWhy != localOnly {
            return ["--config", "-h", "--help", "-f", "--all"].contains(argv[1]) ? "\(argv[1]) is not allowed" : nameWhy
        }
        var words = 0, json = false, agents = false, i = 2
        while i < argv.count {
            let w = argv[i], dash = w.utf8.first == 0x2d
            i += 1
            if w == "--json" { json = true; continue }
            switch rule.tail {
            case .agents where w == "--include-agents": agents = true
            case .group where !dash:
                guard !w.isEmpty, textOK(w, max: nameCap) else { return "\(verb) wants a group name" }
                words += 1
            case .group where w == "--auto": words += 1
            case .id where !dash:
                guard idOK(w, max: 63) else { return "\(verb) wants an id as --ls-json lists it" }
                words += 1
            case .path where !dash:
                guard pathOK(w) else { return "\(verb) wants a path of 1 to 4096 bytes, no control characters" }
                words += 1
            case .tail where w == "--shell" || w == "--agent":
                guard i < argv.count, idOK(argv[i], max: 63) else { return "\(w) wants an id as --ls-json lists it" }
                i += 1
                words += 1
            case .tell where w == "-": words |= 1
            case .tell where w == "--id" || w == "--kind":
                guard i < argv.count, idOK(argv[i], max: 32) else { return "\(w) wants 1 to 32 of A-Z a-z 0-9 . _ -, not starting with -" }
                i += 1
                words |= w == "--id" ? 2 : 4
            case .tell: return "\(verb) takes no other word: the text goes on stdin"   // it may be the text: never in a message
            default: return xrayUnlisted(w, verb)
            }
        }
        switch rule.tail {
        case .agents: if !agents { return "\(verb) needs --include-agents" }
        case .group: if words != 1 { return "\(verb) takes a session name and one group, or --auto" }
        case .id: if words != 1 { return "\(verb) takes a session name and one id" }
        case .path: if words != 1 { return "\(verb) takes a session name and one path" }
        case .tail: if words != 1 { return "\(verb) takes a session name and one of --shell <id> and --agent <id>" }
        case .tell:
            if words != 7 || !json || argv.count != 8 { return "\(verb) takes a session name, --id <id>, --kind <kind>, - and --json, each once" }
            return nameWhy
        case .file, .nothing: break   // --put-file: above
        }
        if !json { return "\(verb) needs --json" }
        if argv.count > (rule.tail == .tail ? 5 : rule.tail == .nothing ? 3 : 4) { return "\(verb) has a word too many" }   // a flag twice
        if let nameWhy { return nameWhy }
        return rule.tail == .agents && !create ? restartOff : nil
    }

    /// dch's flag test (dch.c main): "-" alone is a word, not a flag.
    static func isFlag(_ w: String) -> Bool { w.utf8.first == 0x2d && w.utf8.count > 1 }   // #877: the byte, as dch

    /// dch serve's ctl_name (v1.57.0 rframe.c:560-569): name_ok (see nameOK), not "serve", then no ':'
    /// (dch dea6fd4, v1.57.0 serve.c:1246-1254: the child dch reads a:b as host:name and dials on with this
    /// Mac's identity). The leading "-" has 0x04's message.
    static func nameRefusal(_ n: String) -> String? {
        if n.utf8.first == 0x2d { return DchControlOps.dashNameRefusal }   // QA #727 INFO-4: the byte, not a Character
        if !nameOK(n) || n == "serve" { return invalidName }
        return n.utf8.contains(0x3a) ? localOnly : nil   // #879: the byte, as serve's strchr (":" + a combining mark is one Character)
    }

    static let invalidName = "invalid session name"
    /// dch's NAME_CAP (rframe.h:29@v1.54.0): name_ok's byte bound.
    static let nameCap = 255

    /// dch's name_ok (v1.57.0 rframe.c:437-450): non-empty, at most 255 bytes, no leading "-", no "/",
    /// no control (cp_ctl, v1.57.0 rframe.c:70-81: C0, DEL, C1, the bidi embeddings, overrides and isolates
    /// U+202A-E and U+2066-9, and since dch 1.55.0 (#879) the bidi marks U+200E, U+200F, U+061C and the
    /// line and paragraph separators U+2028, U+2029). Scalars, as cp_ctl reads code points.
    static func nameOK(_ n: String) -> Bool {
        !n.isEmpty && n.utf8.count <= nameCap && n.utf8.first != 0x2d && !n.unicodeScalars.contains { c in
            let v = c.value
            return v == 0x2f || v < 0x20 || (0x7f..<0xa0).contains(v) || (0x202a...0x202e).contains(v) || (0x2066...0x2069).contains(v)
                || [0x200e, 0x200f, 0x061c, 0x2028, 0x2029].contains(v)
        }
    }

    private static func shown(_ w: String) -> String { w.count > 64 ? String(w.prefix(64)) + "…" : w }
    private static func unlisted(_ w: String, _ verb: String) -> String { "ctl does not allow \(shown(w)) with \(verb)" }

    /// nil when `argv` may run, else 0x13's reason. `create`: the create gate. `dch`: the version of the dch it would run
    /// on, for `served`, --say-stdin and a --revive's --model and --effort (nil: not known, refused). `stdin`: the request's "stdin", nil without one.
    static func refusal(_ argv: [String], create: Bool, xrayDch: [Int]? = nil, dch: [Int]? = nil, stdin: Int?) -> String? {
        refusal(argv, create: create, xrayDch: xrayDch, dch: dch) ?? stdinRefusal(argv, stdin)
    }

    /// The same but for its bytes.
    static func refusal(_ argv: [String], create: Bool, xrayDch: [Int]? = nil, dch: [Int]? = nil) -> String? {
        if let verb = argv.first, let rule = served[verb] { return servedRefusal(argv, rule, create: create, dch: dch) }   // #3319
        // #3311: Prosper's own two, so whatever the dch; the gate first, for a peer that never looked at the hello
        if let verb = argv.first, DchGroupEdit.verbs.contains(verb) {
            guard create else { return createOff }
            return DchGroupEdit(argv) == nil ? DchGroupEdit.shape(verb) : nil
        }
        guard argv.count >= 2 || argv.first.flatMap({ rules[$0] }) == .bare else { return "ctl needs a verb and its arguments" }
        guard argv.count <= argvMax else { return "too many arguments" }
        let verb = argv[0], rest = Array(argv.dropFirst())
        guard let rule = rules[verb] else { return "ctl does not run \(shown(verb))" }
        if creating.contains(verb), !create { return createOff }
        switch rule {
        case .history:
            return rest == ["--json"] ? nil : "--history takes only --json"
        case .bare:
            // #2176: no name, no flag, no tail; dch serve 1.227.0 (#778) words the refusals so
            return rest.first.map { xrayUnlisted($0, verb) }   // rframe.c:933-941, byte for byte
        case .names(let all):
            var named = false, everything = false
            for w in rest {
                if w == "--json" || (all && w == "--all") { everything = everything || w == "--all"; continue }
                if isFlag(w) { return unlisted(w, verb) }
                if let why = nameRefusal(w) { return why }
                named = true
            }
            if named == everything { return all ? "--forget takes session names, or --all" : "\(verb) needs a session name" }
            return json(rest, verb)
        default:
            break
        }
        if let why = nameRefusal(rest[0]) { return why }
        let after = Array(rest.dropFirst())
        switch rule {
        case .name:
            return after.isEmpty ? nil : "\(verb) takes nothing after the session name"
        case .alias:
            return after.count == 1 ? nil : "-m takes a session name and an alias"
        case .text:
            // dch reads flags until "--" or the first plain word; after either, every word is text.
            var say = false, json = false
            for w in after.prefix(while: { isFlag($0) && $0 != "--" }) {
                switch w {
                case "--say-stdin" where verb == "--spawn" && hasSayStdin(dch): say = true   // #3320
                case "--json" where verb == "--spawn": json = true
                default: return unlisted(w, verb)
                }
            }
            return say == json ? nil : "--spawn takes --say-stdin and --json together"   // rframe.c:1225-1227@v1.310.0
        case .read:
            var i = 0
            while i < after.count {
                switch after[i] {
                case "--ansi", "--cursor": i += 1
                case "--recent":
                    i += 1
                    // dch's ctl_count: a word that starts with a digit is the count, 1-5 digits, 1..65535.
                    if i < after.count, let d = after[i].utf8.first, (0x30...0x39).contains(d) {
                        let n = after[i]
                        guard n.utf8.count <= 5, n.utf8.allSatisfy({ (0x30...0x39).contains($0) }), (1...65535).contains(Int(n) ?? 0)
                        else { return "--recent wants 1..65535 lines" }
                        i += 1
                    }
                default: return unlisted(after[i], verb)
                }
            }
            return nil
        case .revive:
            if revivesOn(argv), hasFarTalk(dch) { return nil }   // #3669; any other --model or --effort is unlisted below
            var i = 0
            while i < after.count {
                switch after[i] {
                case "--no-message", "--json": i += 1
                case "--as":
                    guard i + 1 < after.count else { return "--as needs a session name" }
                    if let why = nameRefusal(after[i + 1]) { return why }
                    i += 2
                default: return unlisted(after[i], verb)
                }
            }
            return json(after, verb)
        case .say:
            if sayPiped(argv), hasFarTalk(dch) { return nil }   // #3669
            let text = after.first == "--json" ? Array(after.dropFirst()) : after
            guard text.first == "--" else { return "--say needs -- before its text" }
            return after.first == "--json" ? nil : "--say needs --json"
        case .xray:
            return xrayRefusal(after, dch: xrayDch)
        case .history, .bare, .names:
            return nil
        }
    }

    /// dch's CTL_JSON: --json is required (the flags were already checked, so any "--json" is one).
    private static func json(_ words: [String], _ verb: String) -> String? { words.contains("--json") ? nil : "\(verb) needs --json" }

    static let refText = "bad ref"                 // serve.c ctl_request: xr_ref_ok
    static let notARef = "not a ref"               // serve.c ctl_request: xr_ref_parse
    static let anchorShape = "bad anchor"          // rframe.c:688
    static let scopeShape = "bad scope"            // :690
    static let budgetRange = "bad budget"          // :692

    /// --ref's text (amendment 4): 1-256 bytes of UTF-8, no C0, DEL, C1 or bidi control
    /// (U+200E/F, U+202A-E, U+2066-9), and (#1247, dch's cp_ctl) U+061C, U+2028, U+2029.
    /// #2755: XrayReader.refOK (ProsperDCH's).
    static func refOK(_ t: String) -> Bool { XrayReader.refOK(t) }

    /// --chapter's anchor, as --xray --json gives it (amendment 4): [A-Za-z0-9:_.-], 1-128 bytes.
    /// #2755: XrayReader.anchorOK (ProsperDCH's; XrayChapters checks `response_from` with it).
    static func anchorOK(_ a: String) -> Bool { XrayReader.anchorOK(a) }

    /// dch serve's ctl_xray flag list (rframe.c:631-692@v1.99.0), and which take a value (k 4...8).
    static let xrayFlags: Set<String> = ["--json", "--follow", "--clear", "--full", "--ref", "--chapter", "--scope", "--budget-ms",
                                         "--search", "--tasks", "--memory"]
    static let xrayValued: Set<String> = ["--ref", "--chapter", "--scope", "--budget-ms", "--search"]
    /// xrayGated's flags that take a value (rframe.c:766-797@v1.224.0, k 11, 16, 19): --limit's and --notify's CK_VALUE,
    /// --since's CK_TEXT. --answer takes two (k 15).
    static let xrayGatedValued: Set<String> = ["--since", "--notify", "--limit"]
    static let xrayLimitNeedsList = "--limit comes with --prompts or --refs"
    static let xrayNeedsJSON = "--xray needs --json (the view is client-side only)"   // rframe.c:679-680
    static let xrayExclusion = "--ref, --search, --tasks, --memory, --questions, --follow, --chapter and --clear exclude each other"   // :830-833@v1.224.0
    static let xrayExclusionFull = "--ref, --search, --tasks, --memory, --questions, --follow, --chapter, --clear, --prompts, --refs, --schedules and --since exclude each other"   // :831-834@v1.225.0
    static let xraySinceAlone = "--since takes --json only"   // :826-829@v1.224.0
    static let xrayRecentAlone = "--recent takes --json and --follow only"   // rframe.c@45e19819
    static let xrayNoGitHubWithRef = "--no-github comes with --ref"   // :840-841
    static let xrayAnswerNeedsTwo = "--answer needs a qid and a text"   // :798-799
    static let xrayNotifyWithAnswer = "--notify comes with --answer"   // :861-862
    static let sinceShape = "bad since: epoch seconds, 2026-11-19T10:00:00Z (UTC) or <N>m, <N>h, <N>d"   // rframe.h XRAY_SINCE_BAD
    static let qidShape = "bad qid: 1 to 32 of A-Z a-z 0-9 . _ -, not starting with -"   // XRAY_QID_BAD
    static let answerShape = "bad answer: 1 to 4000 bytes of UTF-8, no control character but LF and tab"   // XRAY_ANSWER_BAD
    static let notifyShape = "bad notify: 1 to 64 of A-Z a-z 0-9 . _ -, not starting with -"   // XRAY_NOTIFY_BAD
    static let xrayWithRef = "--scope, --full and --budget-ms come with --ref"   // :685-686
    static let searchShape = "bad search: 2 to 200 bytes, no control character"   // :694-695

    /// dch's xray_search_ok (rframe.c:591-604): 2 to 200 bytes of UTF-8, no cp_ctl code point (cp_ctl, rframe.c:75-81:
    /// C0, DEL, C1, U+202A-E, U+2066-9, U+200E/F, U+061C, U+2028/9). #2709: XrayReader.queryOK (ProsperDCH's, a host's
    /// search checks it too).
    static func searchOK(_ t: String) -> Bool { XrayReader.queryOK(t) }

    /// dch's xray_budget (rframe.c:607-617): a run of ASCII digits of any length, clamped at 1000 as it is read, then 50 to 300.
    static func budgetOK(_ s: String) -> Bool {
        var v = 0
        for b in s.utf8 {
            guard (0x30...0x39).contains(b) else { return false }
            v = min(v * 10 + Int(b - 0x30), 1000)   // v <= 1000 before the step: no overflow
        }
        return !s.isEmpty && (50...300).contains(v)
    }

    /// rframe.c:656-661: "%.60s", the first 60 bytes (here cut at a scalar boundary: a String holds no torn scalar).
    private static func xrayShown(_ w: String) -> String {
        var out = "", n = 0
        for c in w.unicodeScalars { n += String(c).utf8.count; if n > 60 { break }; out.unicodeScalars.append(c) }
        return out
    }

    /// An element that is no flag of `verb`, as rframe.c:933-941 (--xray: :656-661) words it.
    private static func xrayUnlisted(_ w: String, _ verb: String = "--xray") -> String {
        let s = xrayShown(w)
        if ["--config", "serve", "-h", "--help", "-f", "--all"].contains(w) { return "\(s) is not allowed" }
        return w.utf8.first == 0x2d ? "\(s) is not allowed with \(verb)" : "unexpected \(s) after \(verb)"
    }

    /// dch's xray_since (rframe.c:688-726@v1.224.0), its shape only: 1-12 ASCII digits, 1-6 digits and one of m h d, or
    /// YYYY-MM-DDTHH:MM:SSZ naming a real UTC second from 1970 on.
    static func sinceOK(_ s: String) -> Bool {
        let b = Array(s.utf8)
        var k = 0
        while k < b.count, k < 13, (0x30...0x39).contains(b[k]) { k += 1 }
        if k >= 1, k <= 12, k == b.count { return true }
        if k >= 1, k <= 6, b.count == k + 1, [0x6d, 0x68, 0x64].contains(b[k]) { return true }
        let iso = Array("9999-99-99T99:99:99Z".utf8)
        guard b.count == iso.count else { return false }
        var v = [0, 0, 0, 0, 0, 0], j = 0
        for (i, p) in iso.enumerated() {
            if p == 0x39, (0x30...0x39).contains(b[i]) {
                v[j] = v[j] * 10 + Int(b[i] - 0x30)   // at most 4 digits per field (the shape): no overflow
            } else if p == 0x39 || b[i] != p {
                return false
            } else if j < 5 {
                j += 1
            }
        }
        let mdays = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard v[0] >= 1970, (1...12).contains(v[1]), v[2] >= 1, v[2] <= mdays[v[1] - 1] else { return false }
        if v[1] == 2, v[2] == 29, v[0] % 4 != 0 || (v[0] % 100 == 0 && v[0] % 400 != 0) { return false }
        return v[3] <= 23 && v[4] <= 59 && v[5] <= 59
    }

    /// dch's xray_qid_ok (1-32, #692) and xray_notify_ok (1-64, #693): [A-Za-z0-9._-], no leading "-".
    static func idOK(_ s: String, max: Int) -> Bool {
        (1...max).contains(s.utf8.count) && s.utf8.first != 0x2d && s.utf8.allSatisfy { b in
            (0x30...0x39).contains(b) || (0x41...0x5a).contains(b) || (0x61...0x7a).contains(b) || [0x2e, 0x5f, 0x2d].contains(b)
        }
    }

    /// dch's xray_answer_ok (#692): 1-4000 bytes of UTF-8, no C0 but LF and tab, no DEL or C1, not all space, LF and tab.
    static func answerOK(_ t: String) -> Bool {
        (1...4000).contains(t.utf8.count)
            && !t.unicodeScalars.contains { c in (c.value < 0x20 && c != "\n" && c != "\t") || (0x7f..<0xa0).contains(c.value) }
            && !t.unicodeScalars.allSatisfy { $0 == " " || $0 == "\n" || $0 == "\t" }
    }

    /// --xray after its name: each flag once, in any order, a value taken as the next element (--answer: two). `seen`: flag
    /// to value (--answer's qid; `text` its text). A flag of xrayGated is unlisted below its dch (`dch`, nil: below all).
    private static func xrayScan(_ after: [String], dch: [Int]?) -> (seen: [String: String], text: String?, why: String?) {
        var seen: [String: String] = [:], text: String?, i = 0
        while i < after.count {
            let w = after[i]
            let gated = xrayGated[w].map { first in dch.map { DchCommand.isAtLeast($0, first) } ?? false } ?? false
            guard xrayFlags.contains(w) || gated else { return (seen, text, xrayUnlisted(w)) }
            guard seen[w] == nil else { return (seen, text, "\(w) twice") }
            var value = ""
            if xrayValued.contains(w) || xrayGatedValued.contains(w) {
                guard i + 1 < after.count else { return (seen, text, "\(w) needs a value") }
                value = after[i + 1]
                i += 1
            } else if w == "--answer" {
                guard i + 2 < after.count else { return (seen, text, xrayAnswerNeedsTwo) }
                value = after[i + 1]
                text = after[i + 2]
                i += 2
            }
            seen[w] = value
            i += 1
        }
        return (seen, text, nil)
    }

    /// --xray after its name, in rframe.c's order (ctl_xray :747-866@v1.224.0, then ctl_request's --ref check): the scan
    /// (unknown, twice, needs a value), --json, --since alone, the exclusion (--follow takes --tasks, --memory and
    /// --schedules, #446, #686), --limit with a list, --full/--budget-ms with --ref, --no-github with --ref, --scope with
    /// --ref or --search, then the values (anchor, scope, budget, search, since, qid, answer, notify), then --ref's bytes and shape.
    private static func xrayRefusal(_ after: [String], dch: [Int]?) -> String? {
        let (seen, text, why) = xrayScan(after, dch: dch)
        if let why { return why }
        guard seen["--json"] != nil else { return xrayNeedsJSON }
        var one = ["--follow", "--clear", "--ref", "--chapter", "--search", "--tasks", "--memory", "--since", "--questions",
                   "--schedules", "--answer", "--prompts", "--refs"].filter { seen[$0] != nil }
        if seen["--follow"] != nil { one.removeAll { $0 == "--tasks" || $0 == "--memory" || $0 == "--schedules" } }
        if seen["--since"] != nil, one.count > 1 || ["--scope", "--full", "--budget-ms"].contains(where: { seen[$0] != nil }) {
            return xraySinceAlone
        }
        guard one.count <= 1 else {
            return dch.map { DchCommand.isAtLeast($0, xrayExclusionMinDch) } == true ? xrayExclusionFull : xrayExclusion
        }
        if seen["--limit"] != nil, seen["--prompts"] == nil, seen["--refs"] == nil { return xrayLimitNeedsList }
        if seen["--ref"] == nil, seen["--full"] != nil || seen["--budget-ms"] != nil { return xrayWithRef }
        if seen["--ref"] == nil, seen["--no-github"] != nil { return xrayNoGitHubWithRef }
        if seen["--ref"] == nil, seen["--search"] == nil, seen["--scope"] != nil { return xrayWithRef }
        if let v = seen["--chapter"], !anchorOK(v) { return anchorShape }
        if let v = seen["--scope"], !["session", "project", "all"].contains(v) { return scopeShape }
        if let v = seen["--budget-ms"], !budgetOK(v) { return budgetRange }
        if let v = seen["--search"], !searchOK(v) { return searchShape }
        if let v = seen["--since"], !sinceOK(v) { return sinceShape }
        if let v = seen["--answer"], !idOK(v, max: 32) { return qidShape }
        if let text, !answerOK(text) { return answerShape }
        if seen["--notify"] != nil, seen["--answer"] == nil { return xrayNotifyWithAnswer }
        if let v = seen["--notify"], !idOK(v, max: 64) { return notifyShape }
        if seen["--recent"] != nil, one.contains(where: { $0 != "--follow" }) { return xrayRecentAlone }   // #3334
        if let v = seen["--ref"] {
            if !refOK(v) { return refText }
            // R1348-i1: a leading "-" as runRef refuses it (dch 1.83.0 reads "--ref -" from stdin, here /dev/null: exit 2);
            // a blank text parses to no ref in dch's grammar (trim of White_Space, then no span).
            if v.hasPrefix("-") || v.unicodeScalars.allSatisfy({ $0.properties.isWhitespace }) { return notARef }
        }
        return nil
    }

    /// 0x30's "cwd" (--spawn only): nil when it may run there, else 0x13's reason.
    static func cwdRefusal(_ cwd: Any?, verb: String) -> String? {
        guard let cwd else { return nil }
        guard verb == "--spawn" else { return "cwd is only for --spawn" }
        var isDir: ObjCBool = false
        guard let path = cwd as? String, path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return noDirectory }
        return nil
    }

    /// #841: keys sorted, so {"exit":2,"why":"cancel"} is dch serve's bytes (its goldens compare them).
    static func exitFrame(_ code: Int32, why: String? = nil) -> Data {
        var o: [String: Any] = ["exit": Int(code)]
        if let why { o["why"] = why }
        return DchFrame.encode(DchFrame.ctlExit, [UInt8]((try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data()))
    }
}

/// #838: one ctl request's dch child. Its stdout and stderr go out as 0x31/0x32 chunks, then one
/// final frame: 0x33 with dch's exit, 0x33 {"exit": 2, "why"} once the cap, the timeout or a 0x34
/// cut it, or 0x13 when dch could not start. `cancel` (the connection closed) ends it as a 0x34 does
/// but sends no frame: SIGTERM (the four agent verbs clean up on it, see DchCtl.agentGrace), SIGKILL
/// to the group the verb's grace later if dch is still unreaped (DchCtlOps.grace: 660 s for the agent
/// verbs, 2 s for the rest, as dch serve 1.45.1+). The cap and timeout kill is CodexHarness.killGroup: SIGTERM to the child's
/// whole process group (Foundation makes it the leader), SIGKILL to the group DchCtl.cancelGrace (2 s) later (#852).
/// QA #729 F1: a dch is SIGTERMed once per request, whatever comes after the cut: dch's ty_on_sig _exits on a
/// second signal (dch.c:6256-6272@v1.54.0) and so would skip its take-back; serve's conn_end cuts only an uncut ctl.
/// #1556: dch serve's MAX_FOLLOW_PER_DEV (serve.c:100@v1.99.0): one device runs at most 2 `--xray --follow` of one
/// session, across its connections; a third cuts that device's oldest as a timeout (kids_note, serve.c:2526-2544).
/// The device is the peer's address, as serve's `kids[i].ip`. The session is its socket's st_dev and st_ino
/// (serve's fino/fdev: `svf` and `SVF` on a case-insensitive volume are one), so a session re-created under the
/// same name is a new one; with no socket to stat, its path. A job leaves when its run ends (serve's "F <pid> ").
final class DchFollows: @unchecked Sendable {
    static let shared = DchFollows()
    static let perDevice = 2

    struct Key: Hashable {
        let device: String
        let path: String   // "" once the socket was stat'ed
        let dev: UInt64
        let ino: UInt64
    }

    private let lock = NSLock()
    private var live: [(key: Key, job: DchCtlJob)] = []   // oldest first

    /// `name`'s session in socket dir `dir`, as `device` follows it.
    static func key(device: String, dir: String, name: String) -> Key {
        let path = "\(dir)/\(name).sock"
        var st = stat()
        guard stat(path, &st) == 0 else { return Key(device: device, path: path, dev: 0, ino: 0) }
        return Key(device: device, path: "", dev: UInt64(UInt32(bitPattern: st.st_dev)), ino: UInt64(st.st_ino))
    }

    /// Adds `job` under `key`; returns the jobs it puts past the cap, oldest first, taken out (serve clears their
    /// follow before the SIGUSR1, so a cut one is not counted again). `job` itself is never one: it is the newest.
    func add(_ job: DchCtlJob, _ key: Key) -> [DchCtlJob] {
        lock.withLock {
            live.append((key, job))
            var cut: [DchCtlJob] = []
            while live.filter({ $0.key == key }).count > Self.perDevice, let i = live.firstIndex(where: { $0.key == key }) {
                cut.append(live.remove(at: i).job)
            }
            return cut
        }
    }

    func remove(_ job: DchCtlJob) { lock.withLock { live.removeAll { $0.job === job } } }

    /// The jobs counted under `key` (tests).
    func count(_ key: Key) -> Int { lock.withLock { live.filter { $0.key == key }.count } }
}

final class DchCtlJob: @unchecked Sendable {
    enum Stop { case none, term, killGroup }

    private let lock = NSLock()      // pid, ended, cancelled, grace, stopping
    private let sendLock = NSLock()  // chunks, then the one final frame
    private var pid: pid_t = 0
    private var ended = false
    private var cancelled = false
    /// #3320: the "why" of the 0x33 a cut ends with: a 0x34's, or a stdin's "input" or "timeout" (under lock, set with `cancelled`).
    private var cutWhy = "cancel"
    /// #3320: the N bytes of the request; nil: none, its stdin is /dev/null or DchCtl.secret's text.
    let input: DchCtlInput?
    /// #3320 (under lock): the bytes still to drop of a 0x30 refused as busy while this one runs (serve's in_skip).
    private var skip = 0
    /// A server stop came (serverStop): its 2 s grace wins over the verb's that run() sets (QA #729 INFO-1).
    private var stopping = false
    private var sent = 0
    /// The SIGKILL grace after a SIGTERM (DchCtlOps.grace of the verb). Set in run(), before the pid.
    private var grace = DchCtl.cancelGrace
    /// #3319 (under lock): a DchCtl.finishing verb: a cut sends dch one SIGTERM and never a SIGKILL, a server stop nothing.
    /// Set in run(), in the lock hold that sets the pid.
    private var finish = false
    /// The timeout's 0x33 goes here, so the timer holds nothing but a weak job (QA #688 F1). Set in run(), before the
    /// spawn: #1556's cut (cutTimeout) may come from another connection as soon as the pid is set.
    private var timeoutReply: (@Sendable (Data) -> Void)?
    /// #1680 (under sendLock): the first run of a counted follow holds its stderr, at most busyText's length, until
    /// stdout or other stderr shows it is not a busy start. `waiting` (under lock): busy, between the two runs.
    private var hold = false
    private var held: [UInt8] = []
    private var waiting = false
    /// #1693 (under lock): the run was reaped (pid 0 after a spawn), and a cut found it so: busy or not, it is not rerun.
    private var reapedRun = false
    private var cutAfterReap = false

    init(input: DchCtlInput? = nil) { self.input = input }

    /// #3311 (under lock): a request Prosper does itself has no child whose reap ends it: told at a cut, let go at the end.
    private var whenCut: (@Sendable () -> Void)?
    func onCut(_ f: @escaping @Sendable () -> Void) { lock.withLock { whenCut = f } }
    private func cutHere() { lock.withLock { whenCut }?() }
    /// #3311: neither cut nor over.
    var open: Bool { lock.withLock { !ended && !cancelled } }
    /// #3311: ends such a request, once: nil when it is over already (answered, a close, a server stop), else the "why" of its
    /// cut, "" with none.
    func endOwn() -> String? {
        let why = lock.withLock { cancelled ? cutWhy : "" }
        return end(.none) ? why : nil
    }

    /// #3320: a 0x38's bytes, on the connection's queue (serve's ctl_take). Dropped once the run is cut, over or reaped, and
    /// those of a 0x30 refused as busy; more than are due, or any for a verb that takes none, cut it: "input".
    func take(_ bytes: Data) {
        let mine: Bool = lock.withLock {
            guard !ended, !cancelled, !reapedRun, !bytes.isEmpty else { return false }
            guard bytes.count > skip else { skip -= bytes.count; return false }
            return true
        }
        if mine, input?.take(bytes) != true { cutInput("input") }
    }

    /// #3320: another 0x30 came while this runs, with `count` bytes of its own (serve's CA_BUSY): bytes due here cannot be told
    /// from those, so this one is cut; else those are dropped.
    func busy(_ count: Int) {
        if input?.due == true { cutInput("input") } else { lock.withLock { skip = count } }
    }

    /// #3320: serve's ctl_cut for a stdin that went wrong: a SIGTERM and the short grace whatever the verb, the pipe closed
    /// after it, the 0x33 at the reap. Nothing once dch is reaped: an exit of its own stands.
    private func cutInput(_ why: String) {
        let pid: pid_t? = lock.withLock {
            guard !ended, !cancelled, !reapedRun else { return nil }
            (cancelled, cutWhy, grace) = (true, why, DchCtl.cancelGrace)
            return self.pid
        }
        guard let pid else { return }
        if pid > 0 { term(pid) } else { cutHere() }   // 0: before the spawn, run() runs nothing
        input?.end()
    }

    /// Ends the request once: true for the one caller that did. `running` (the timeout): only while
    /// dch is not yet reaped (one that exited in time ends with its own exit) and not cut by a 0x34
    /// (serve's ctl_tick: one why per request).
    /// A 0x34 already SIGTERMed it, so nothing is signalled here then (QA #729 F1): its grace timer stands.
    private func end(_ stop: Stop, running: Bool = false) -> Bool {
        let (pid, finish): (pid_t?, Bool) = lock.withLock {
            guard !ended, !(running && (self.pid == 0 || cancelled)) else { return (nil, false) }
            (ended, whenCut) = (true, nil)
            return (cancelled ? 0 : self.pid, self.finish)
        }
        guard let pid else { return false }
        defer { input?.end() }   // #3320: after the signal, so a cut text never looks like a whole one
        guard pid > 0 else { return true }
        switch stop {
        case .killGroup where finish: term(pid)   // #3319: dch alone, no SIGKILL: its group holds what it starts again
        case .none: break
        case .term: term(pid)
        case .killGroup: CodexHarness.killGroup(pid, grace: DchCtl.cancelGrace)   // #852: serve's cap/timeout cut, CTL_GRACE_MS
        }
        return true
    }

    func cancel() { _ = end(.term) }

    /// The timeout's cut, and #1556's: a newer `--xray --follow` of the session from this device ends this one as
    /// a timeout does (serve.c:2198-2208@v1.99.0: ctl_cut "timeout", 0x33 {"exit": 2, "why": "timeout"}, the
    /// connection stays warm). Only while dch runs (serve: an unreaped, uncut ctl); the end and its 0x33 under
    /// one sendLock, as the cap's: between the two the reap could end run(), whose defer clears timeoutReply.
    func cutTimeout() {
        sendLock.withLock {
            if end(.killGroup, running: true) { timeoutReply?(DchCtl.exitFrame(2, why: "timeout")) }
            // #1680: cut between a busy start and its rerun (serve: "cut while it waited: its 0x33 now"); the rerun then runs nothing.
            else if lock.withLock({ if !ended && !cancelled && reapedRun { cutAfterReap = true }; return waiting }), end(.none) { timeoutReply?(DchCtl.exitFrame(2, why: "timeout")) }
        }
    }

    /// #1013: no dch of this job is left to reap (never spawned, or reaped). Until then a cut's early 0x33 leaves
    /// the connection's ctl slot taken, as dch serve's ctl stays c->ctl > 0 until its reap (serve.c:1603, :1632@v1.73.0).
    var reaped: Bool { lock.withLock { pid == 0 } }

    /// #852: a server stop, as dch serve's: an uncut ctl is cut with DchCtl.cancelGrace whatever the verb
    /// (ctl_grace, serve.c:1261-1267@v1.54.0). QA #729 F1: one already cut (a 0x34, a timeout, a cap) gets no
    /// second SIGTERM; its group SIGKILL only comes no later than DchCtl.cancelGrace from now (ctl_wait under
    /// g_stop, serve.c:1502-1503@v1.54.0). The earlier timer stays, guarded by the pid like every other.
    func serverStop() {
        let cut: pid_t? = lock.withLock {
            (grace, stopping) = (DchCtl.cancelGrace, true)
            // #3319, serve's ctl_cut and ctl_wait under g_stop: left to finish, unsignalled (a second SIGTERM makes it
            // give up on an agent it told to /exit). `ended`: nothing is forwarded, and the close's cancel() signals nothing.
            if finish { ended = true; return 0 }
            return cancelled || ended ? pid : nil
        }
        guard let cut else { return cancel() }
        if cut > 0 { killGroup(cut, after: DchCtl.cancelGrace) }
    }

    /// The one SIGTERM path, a 0x34's and a close's: SIGTERM to dch, then SIGKILL to its group `grace` later.
    private func term(_ pid: pid_t) {
        // #1024: through the seam, on the caller's queue (a close's, 0x34's and stop's: the connection queue); only -pid sends stay off it.
        _ = CodexHarness.sendSignal(pid, SIGTERM)
        guard let grace = lock.withLock({ finish ? nil : grace }) else { return }   // #3319: never a SIGKILL
        killGroup(pid, after: grace)
    }

    /// SIGKILL to dch's group `delay` from now while it is still unreaped. A reaped dch left pid 0, so
    /// nothing is signalled however late, and a recycled pid never.
    private func killGroup(_ pid: pid_t, after delay: TimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }   // run() returned: dch was reaped
            self.lock.withLock { if self.pid == pid, CodexHarness.mayKillGroup(pid) { _ = CodexHarness.sendSignal(-pid, SIGKILL) } }
        }
    }

    /// 0x34, as dch 1.42 serve's ctl_cut "cancel": nothing more is forwarded, dch gets SIGTERM and,
    /// still unreaped its verb's grace later, its group SIGKILL; once reaped the request ends with
    /// 0x33 {"exit": 2, "why": "cancel"}. Nothing once it ended or was already cancelled (a late 0x34).
    func cancelRequest() {
        let pid: pid_t? = lock.withLock {
            guard !ended, !cancelled else { return nil }
            cancelled = true
            return self.pid
        }
        defer { input?.end() }
        guard let pid else { return }
        guard pid > 0 else { return cutHere() }   // before the spawn: run() sees `cancelled` and runs nothing
        term(pid)
    }

    /// Blocks its thread (never the connection's queue) until dch exits or is killed.
    /// #1680: `holdBusy` (serve's ctl_hold, a counted follow's first run): when it ends with exit 1, no stdout and stderr
    /// exactly "dch: busy\n" (the master's 4 subscriber slots full while the oldest is cut), nothing is sent, the job
    /// stays open and this returns true: the caller waits retryDelay and runs it once more. Else false, as before.
    /// #2172: `stdin` (DchCtl.secret's, an --answer's text) is written whole into a pipe before the spawn, else /dev/null.
    @discardableResult
    func run(path: String, argv: [String], env: [String: String], cwd: String?, follow: Bool, cap: Int, stdin: Data? = nil,
             holdBusy: Bool = false, afterReap: @Sendable () -> Void = {}, timeout: TimeInterval, grace: TimeInterval, finish: Bool = false, after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = DchCtl.after,
             send: @escaping @Sendable (Data) -> Bool, reply: @escaping @Sendable (Data) -> Void) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = argv
        p.environment = env
        p.currentDirectoryURL = URL(fileURLWithPath: cwd ?? NSHomeDirectory(), isDirectory: true)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        if let stdin {
            // serve's on_ctl: at most 4001 bytes into an empty pipe (it holds them all), then closed so dch reads to EOF.
            // A partial write goes on from where it stopped; non-blocking, so a text the pipe cannot hold fails (EAGAIN)
            // and runs nothing, never a hang.
            let pin = Pipe(), w = pin.fileHandleForWriting.fileDescriptor
            // No forkpty child between here and the close inherits the write end (dch would never see EOF); Process dup2s the read end onto fd 0.
            for fd in [pin.fileHandleForReading.fileDescriptor, w] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            var n = fcntl(w, F_SETFL, O_NONBLOCK) == 0 ? 0 : -1
            while n >= 0, n < stdin.count {
                let k = stdin.withUnsafeBytes { Darwin.write(w, $0.baseAddress! + n, $0.count - n) }
                n = k > 0 ? n + k : k < 0 && errno == EINTR ? n : -1
            }
            try? pin.fileHandleForWriting.close()
            guard n == stdin.count else {
                if end(.none) { reply(DchControlOps.error("dch could not be run")) }
                return false
            }
            p.standardInput = pin
        }
        // #3320: the request's bytes: a pipe of our own, fed by `input` from the spawn on. Both ends close-on-exec, as above, so
        // no other child holds the write end; no SIGPIPE when dch ends early.
        var feed: [Int32] = [-1, -1]
        defer { for fd in feed where fd >= 0 { Darwin.close(fd) }; input?.end() }
        if input != nil {
            let made = Darwin.pipe(&feed) == 0
            for fd in feed where fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            guard made, fcntl(feed[1], F_SETFL, O_NONBLOCK) == 0, fcntl(feed[1], F_SETNOSIGPIPE, 1) == 0 else {
                if end(.none) { reply(DchControlOps.error("dch could not be run")) }
                return false
            }
            p.standardInput = FileHandle(fileDescriptor: feed[0], closeOnDealloc: false)
        }
        // #841: the reap writes `wake`, so the pump stops waiting on a pipe a leftover writer holds.
        // QA #688 F1: closed here on every return. The early returns never spawn, so nothing writes it;
        // past the spawn, run() returns only after exited.wait(), which follows the handler's one write,
        // and after the pump, the one reader: no write or poll can reach a closed (or reused) fd number.
        var wake: [Int32] = [-1, -1]
        guard Darwin.pipe(&wake) == 0 else {
            if end(.none) { reply(DchControlOps.error("dch could not be run")) }
            return false
        }
        defer { Darwin.close(wake[0]); Darwin.close(wake[1]) }
        // A closed connection keeps its ctlJob, and `reply` holds the connection: clear it, or the two hold each other.
        // #1680: not while it waits for its rerun, which a cut in between needs.
        var again = false
        defer { if !again { sendLock.withLock { timeoutReply = nil } } }
        for fd in wake { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }   // no forkpty child inherits them
        sendLock.withLock { timeoutReply = reply; hold = holdBusy; held = [] }
        let exited = DispatchSemaphore(value: 0), poke = wake[1]
        // Cleared once reaped: a late kill must not signal a recycled pid.
        p.terminationHandler = { [lock] _ in
            lock.withLock { self.pid = 0; self.reapedRun = true }
            var b: UInt8 = 0
            _ = Darwin.write(poke, &b, 1)
            exited.signal()
        }
        lock.lock()   // a cancel either sees the pid or stops the spawn
        if !stopping { self.grace = grace }   // QA #729 INFO-1: a stop that came first keeps its 2 s
        waiting = false; reapedRun = false; cutAfterReap = false
        self.finish = finish
        guard !ended else { lock.unlock(); return false }
        if cancelled {   // a 0x34 that came before the spawn: nothing runs
            ended = true
            let why = cutWhy
            lock.unlock()
            reply(DchCtl.exitFrame(2, why: why))
            return false
        }
        do { try p.run() } catch {
            lock.unlock()
            if end(.none) { reply(DchControlOps.error("dch could not be run")) }
            return false
        }
        pid = p.processIdentifier
        lock.unlock()
        if let input {
            Darwin.close(feed[0])   // dch has its own: once it ends, a write fails instead of filling the pipe
            let w = feed[1]
            feed = [-1, -1]
            input.attach(w) { [weak self] in self?.cutInput("timeout") }
        }
        if !follow {
            // QA #688 F1: weak, so a finished job (and what it holds) goes now, not when the timer fires.
            after(timeout) { [weak self] in self?.cutTimeout() }   // gone: it ended
        }
        pump([(out.fileHandleForReading, DchFrame.ctlStdout), (err.fileHandleForReading, DchFrame.ctlStderr)],
             woken: wake[0], follow: follow, cap: cap, send: send, reply: reply)
        exited.wait()
        let code = p.terminationReason == .uncaughtSignal ? 128 + p.terminationStatus : p.terminationStatus
        // #3320: a refusal of dch's own stands; an "ok" without all N does not (ctl_tick, serve.c:2155-2159@v1.310.0)
        let short = code == 0 && input?.complete == false
        let why = lock.withLock { cancelled ? cutWhy : nil } ?? (short ? "input" : nil)
        let frame = why.map { DchCtl.exitFrame(2, why: $0) } ?? DchCtl.exitFrame(code)
        afterReap()
        sendLock.withLock {
            if hold {
                hold = false
                let live = lock.withLock { !ended && !cancelled }
                if live, held == DchCtl.busyText, code == 1, p.terminationReason == .exit {
                    // #1693: a cut that came after the reap (cutTimeout saw pid 0): the job ends here with its 0x33, no rerun.
                    if lock.withLock({ cutAfterReap }) {
                        held = []
                        if end(.none) { reply(DchCtl.exitFrame(2, why: "timeout")) }
                        return
                    }
                    held = []
                    lock.withLock { waiting = true }
                    again = true
                    return
                }
                if live, !held.isEmpty { sent += held.count; _ = send(DchFrame.encode(DchFrame.ctlStderr, held)) }
                held = []
            }
            if end(.none) { reply(frame) }
        }
        return again
    }

    /// #841 (QA #680 INFO-3): dch's stdout and stderr, each chunk as it comes (--say/--stop/--revive
    /// stream progress), as dch 1.42 serve's ctl_read: once dch is reaped an empty pipe is done, so a
    /// leftover writer (a process dch started that kept the pipe) holds neither the 0x33 nor the slot.
    /// Until the reap the pipes are read even after the end (dropped), so a child writing into a full
    /// pipe still exits.
    private func pump(_ pipes: [(FileHandle, UInt8)], woken: Int32, follow: Bool, cap: Int,
                      send: (Data) -> Bool, reply: (Data) -> Void) {
        var open = pipes.map { (fd: $0.0.fileDescriptor, type: $0.1) }
        for fd in open.map(\.fd) { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
        var buf = [UInt8](repeating: 0, count: 1 << 16)
        while !open.isEmpty {
            let reaped = lock.withLock { pid == 0 }
            if !reaped {
                var fds = (open.map(\.fd) + [woken]).map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                _ = poll(&fds, nfds_t(fds.count), -1)
            }
            open = open.filter { p in
                for _ in 0..<16 {   // one pass, then the reap is checked again
                    let n = Darwin.read(p.fd, &buf, buf.count)
                    if n > 0 { deliver(p.type, Data(buf[..<n]), follow: follow, cap: cap, send: send, reply: reply); continue }
                    if n < 0, errno == EINTR { continue }
                    return n < 0 && errno == EAGAIN && !reaped   // EOF, or empty after the reap: done
                }
                // shortcut: after the reap one 1 MiB pass per pipe; a leftover writer still filling it is cut off there.
                return !reaped
            }
        }
    }

    /// One chunk, in order with the final frame. A non-follow verb stops at `cap` bytes: what fits
    /// goes out, then the kill and 0x33 cap; nothing after. Nothing after a 0x34 either.
    private func deliver(_ type: UInt8, _ chunk: Data, follow: Bool, cap: Int,
                         send: (Data) -> Bool, reply: (Data) -> Void) {
        sendLock.lock()
        defer { sendLock.unlock() }
        guard !lock.withLock({ ended || cancelled }) else { return }
        if hold {
            if type == DchFrame.ctlStderr, held.count + chunk.count <= DchCtl.busyText.count { held += chunk; return }
            hold = false   // not a busy start: what was held goes first, in order
            if !held.isEmpty { sent += held.count; _ = send(DchFrame.encode(DchFrame.ctlStderr, held)); held = [] }
        }
        if !follow, sent + chunk.count > cap {
            if cap > sent { _ = send(DchFrame.encode(type, [UInt8](chunk.prefix(cap - sent)))) }
            sent = cap
            if end(.killGroup) { reply(DchCtl.exitFrame(2, why: "cap")) }
            return
        }
        sent += chunk.count
        if !send(DchFrame.encode(type, [UInt8](chunk))) { _ = end(.term) }   // the connection is gone: a close
    }
}
