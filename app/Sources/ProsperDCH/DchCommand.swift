// dch CLI (#2642: moved out of DchConnection.swift, no UI). #2690 (phase 5c1): in ProsperDCH, `package` access; LoginPath
// moved with it (LoginPath.swift), AgentDirScanner.mtime, AgentIsland.listEnv, AgentIslandPoller.followArgs and
// AgentPromptIO.sayTimeout are its own now (the app ones forward), and the transport check is a seam the app sets.

import Foundation
import ProsperEngineKernel
import os

// MARK: - dch CLI

/// Resolves the `dch` binary and builds its argument vectors. Centralized so the
/// attach/create/list/kill call sites stay declarative.
package enum DchCommand {
    /// Bundled copy first (the "user installs nothing" goal), then a brew install,
    /// then the dev clone, then PATH. ponytail: bundling into Resources is a
    /// build.sh step (TODO) — until then the dev clone path keeps it working.
    /// #2494: the bundled-first resolution now lives in SessionBackends.bundledPath (DchBackend's path). Always dch:
    /// a dch shim speaks interface 1.0's own verbs, never this argv, so it is reached only through SessionBackends.current.
    package static var dchPath: String {
        if let dchPathOverride { return dchPathOverride }
        return SessionBackends.bundledPath
    }

    /// Test seam (#486): the executable every dch call runs. Tests point it at
    /// /bin/sh or a sleeping script, never at dch.
    nonisolated(unsafe) package static var dchPathOverride: String?

    // MARK: Version minimums (#2642 2c: moved here from AgentIsland and AgentTerminalController, which forward)

    /// #580: every control (and the History read) needs dch 1.24.0: --json, and
    /// --stop. Also a row's master minimum for Stop (a 1.23.x master records the
    /// stop as a crash).
    package static let controlMinimum = [1, 24, 0]
    /// #1793: `dch --passive|--active <name> --pid <client pid>` (dch 1.130.0): a passive client gets the output, never
    /// sets the size, is not counted, so plain `dch` in a terminal joins a session Prosper keeps instead of <name>-2.
    package static let passiveDch = [1, 130, 0]   // #2494: read by BackendInfo.dch off main
    /// #1407: the status of a read that went past XrayPanels.maxReadBytes. Int32.min: a dch exit is 0...255 and the timeout (and a
    /// launch that failed) is -1, so no other answer shares it. The readers treat it as a refusal, never as unreachable.
    package static let overCap = Int32.min

    // MARK: Control verbs (#578)

    /// The binaries a control verb (--history, --revive; later --restart, --spawn)
    /// may run with. Never ~/personal/dch/dch: that is dch's working tree, built
    /// from uncommitted code, so its version string proves nothing. The bundled dch first, so it wins a
    /// version tie (operator ruling 2026-12-05: dch comes from Prosper only; #2378 moves live masters onto
    /// a newer bundled dch itself, so the old "Homebrew first, a path that survives the app moving" is gone).
    /// Then /opt/homebrew/bin, /usr/local/bin:
    /// #1460: then dch's README install (~/.local/bin/dch) and a dch on the login PATH,
    /// read only from LoginPath's cache (never a shell spawn here), so an installed dch
    /// newer than the bundled one is found. Absolute dirs only, deduplicated.
    package static var controlCandidates: [String] {
        controlCandidates(bundled: EngineHost.current.tools.dch?.path, home: NSHomeDirectory(),   // #2639
                          loginPath: LoginPath.shared.lock.withLock { LoginPath.shared.path })
    }

    package static func controlCandidates(bundled: String?, home: String, loginPath: String?) -> [String] {
        let tree = home + "/personal/dch/dch"
        let path = (loginPath ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/dch" }
        var seen = Set<String>()
        return ([bundled, "/opt/homebrew/bin/dch", "/usr/local/bin/dch", home + "/.local/bin/dch"].compactMap { $0 } + path)
            .filter { $0 != tree && seen.insert($0).inserted }
    }

    /// `dch --version` is exactly "dch X.Y.Z" (one trailing newline allowed).
    package static func parseVersion(_ s: String) -> [Int]? {
        let t = s.hasSuffix("\n") ? String(s.dropLast()) : s
        guard t.hasPrefix("dch ") else { return nil }
        let parts = t.dropFirst(4).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
        return parts.compactMap { Int($0) }
    }

    /// A master's `--ls-json` "version" ("1.23.0"; "" from a master too old to
    /// say, which is []). Each component's leading digits, so "1.24.0-rc1" is 1.24.0.
    package static func masterVersion(_ s: String) -> [Int] {
        s.isEmpty ? [] : s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0.prefix { $0.isASCII && $0.isNumber }) ?? 0 }
    }

    /// Numeric per component (1.10.0 > 1.9.0), never as strings; missing components are 0.
    package static func isAtLeast(_ a: [Int], _ b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return true
    }

    package static func versionString(_ v: [Int]) -> String { v.map(String.init).joined(separator: ".") }

    package struct Binary: Equatable, Sendable {
        package let path: String
        package let version: [Int]

        package init(path: String, version: [Int]) { (self.path, self.version) = (path, version) }
    }

    /// The newest candidate that answers `--version`; on a tie the earlier one.
    package static func newest(_ candidates: [String], version: (String) -> [Int]?) -> Binary? {
        var best: Binary?
        for path in candidates {
            guard let v = version(path) else { continue }
            if best.map({ !isAtLeast($0.version, v) }) ?? true { best = Binary(path: path, version: v) }
        }
        return best
    }

    /// The binary control verbs run with; probes are cached, so this forks only
    /// for a binary not seen at its current mtime. Off main: a probe is bounded
    /// at `islandTimeout`.
    /// #2494 (Q1): with a dch shim in use there is no control binary and no candidate search (SessionBackends.controlBinary).
    package static func controlDch() -> Binary? {
        if case .some(let set) = SessionBackends.controlBinary() { return set }
        return newest(trusted(controlCandidates, home: NSHomeDirectory()), version: probedVersion)
    }

    /// #1460 b: the candidates that may be probed, judged on the resolved binary, never the path string:
    /// not dch's working tree (a link or a "dir/" PATH entry into it included), and a regular executable
    /// whose file and directory are owned by you or root and not group- or world-writable, so a dch in
    /// a shared PATH dir claiming a high version never drives Restart, Stop or End. Order kept.
    package static func trusted(_ candidates: [String], home: String) -> [String] {
        func resolve(_ p: String) -> String { ((p as NSString).resolvingSymlinksInPath as NSString).standardizingPath }
        func closed(_ p: String, type: mode_t) -> Bool {
            var st = stat()
            return stat(p, &st) == 0 && st.st_mode & S_IFMT == type && (st.st_uid == getuid() || st.st_uid == 0)
                && st.st_mode & 0o022 == 0
        }
        let tree = resolve(home + "/personal/dch/dch")
        return candidates.filter {
            let real = resolve($0)
            return real != tree && closed(real, type: S_IFREG) && FileManager.default.isExecutableFile(atPath: real)
                && closed((real as NSString).deletingLastPathComponent, type: S_IFDIR)
        }
    }

    private final class VersionCache: @unchecked Sendable {
        let lock = NSLock()
        /// `until`: the expiry of a probe that timed out or never started; nil for an answer, kept for the mtime.
        var map: [String: (mtime: TimeInterval, version: [Int]?, until: Date?)] = [:]
    }
    private static let versionCache = VersionCache()

    /// #704: how long a probe that timed out or never started (#3276) stays nil before it is run again. A var only
    /// so tests can shorten it. ponytail: no in-flight dedupe, so calls during a hung
    /// candidate's first 4 s each probe it; add one if a hung dch is ever seen.
    nonisolated(unsafe) package static var probeTimeoutTTL: TimeInterval = 60

    /// #3279: called, on the probing thread and outside the caches' locks, each time dch (probedVersion) or a dch shim
    /// (SessionBackends) answers whose last kept probe gave no answer, a file replaced since included. Never for a first
    /// answer, a failure or a cached answer; of two overlapping answers only the first. One listener: the island
    /// controller, which does what the failure left undone.
    private static let lateAnswer = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    package static func onLateAnswer(_ f: @escaping @Sendable () -> Void) { lateAnswer.withLock { $0 = f } }
    static func tellLateAnswer() { lateAnswer.withLock { $0 }?() }

    /// `path --version`, cached per resolved path and mtime (a brew upgrade
    /// retargets the symlink, a rebuild moves the mtime), never per call. A
    /// missing or non-executable path is nil; a probe that timed out (#704) or never
    /// started (#3276) is nil for `probeTimeoutTTL`, or until the mtime moves.
    package static func probedVersion(_ path: String) -> [Int]? {
        let real = (path as NSString).resolvingSymlinksInPath
        guard FileManager.default.isExecutableFile(atPath: real), let m = mtime(real) else { return nil }
        if let hit = versionCache.lock.withLock({ versionCache.map[real] }), hit.mtime == m,
           hit.until.map({ Date() < $0 }) ?? true { return hit.version }
        guard let r = bounded(islandTimeout, { onPid, onExit in
            runCapturingBoth(args: ["--version"], env: listEnv(dir: defaultSocketDir), path: real, onPid: onPid,
                             onExit: onExit)
        }), r.status != -1 else {   // -1: it never started (#3276)
            versionCache.lock.withLock {   // never over an overlapping call's answer (QA #518 LOW-1)
                if let e = versionCache.map[real], e.mtime == m, e.until == nil { return }
                versionCache.map[real] = (m, nil, Date().addingTimeInterval(probeTimeoutTTL))
            }
            return nil
        }
        let v = parseVersion(String(decoding: r.out, as: UTF8.self))
        let late = versionCache.lock.withLock { () -> Bool in
            let failed = versionCache.map[real]?.until != nil
            versionCache.map[real] = (m, v, nil)
            return failed && v != nil
        }
        if late { tellLateAnswer() }   // #3279
        return v
    }

    /// #2170: probedVersion's cached answer for `path`, never a child: nil when it was not probed at this mtime (or it
    /// timed out, never started, or answered no version). A moved mtime (an upgrade or a downgrade) is a miss, so an
    /// older dch is probed.
    package static func cachedVersion(_ path: String) -> [Int]? {
        let real = (path as NSString).resolvingSymlinksInPath
        guard FileManager.default.isExecutableFile(atPath: real), let m = mtime(real),
              let hit = versionCache.lock.withLock({ versionCache.map[real] }), hit.mtime == m, hit.until == nil else { return nil }
        return hit.version
    }

    /// Whether a control may run: the binary is at least the verb's minimum and
    /// every live master's version ("" = an old master, which passes), so it never
    /// downgrades a newer master. `.refused` carries the one-line reason.
    package enum Gate: Equatable {
        case ok(String)
        case refused(String)

        package var isOK: Bool { if case .ok = self { true } else { false } }
        /// The reason, nil when it may run.
        package var refusal: String? { if case .refused(let why) = self { why } else { nil } }
    }

    package static func gate(_ dch: Binary?, masters: [String], minimum: [Int]) -> Gate {
        let need = masters.map(masterVersion).reduce(minimum) { isAtLeast($0, $1) ? $0 : $1 }
        guard let dch, isAtLeast(dch.version, need) else { return .refused("needs dch \(versionString(need))") }
        return .ok(dch.path)
    }

    /// `-E` disables dch's in-band detach escape (Ctrl-\) so it passes through to the
    /// inner app (Claude Code); the app detaches by closing the TCP connection.
    /// `-f` force-attaches so an app client can mirror a session already attached in
    /// a standalone terminal. dch's `-n name [cmd]` is attach-or-create.
    /// SIGHUP dch clients that outlived the Prosper that spawned them.
    ///
    /// A client killed by `-9`, a crash, or a force quit is reparented to launchd and
    /// keeps its pty — and its window size. dch keeps ONE size per session and the last
    /// client to report wins, so a leftover client at 49 columns silently narrows the
    /// session for the phone that is actually looking at it. SIGHUP is dch's own detach
    /// signal (`attach.c` installs `signal(SIGHUP, die)`): the client leaves, the master
    /// daemon and everything running inside it are untouched.
    package static func sweepOrphanedClients() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,ppid=,tty=,command="]
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let pids = orphanedClientPIDs(ps: String(decoding: out, as: UTF8.self))
        // DchCommand.kill(_:) shadows the global, hence Darwin.kill.
        for pid in pids { Darwin.kill(pid, SIGHUP) }
        guard !pids.isEmpty else { return }
        // A client stuck writing to an undrained pty ignores SIGHUP (and SIGTERM) —
        // observed on 39 leaked clients that only died to SIGKILL. They are leaves: the
        // master daemon and the program inside the session don't notice.
        Thread.sleep(forTimeInterval: 0.3)
        for pid in pids where Darwin.kill(pid, 0) == 0 { Darwin.kill(pid, SIGKILL) }
    }

    /// Parse `ps -axo pid=,ppid=,tty=,command=` for our orphans. Three conditions, all
    /// needed: `ppid == 1` (its Prosper is gone — a live one still owns its children),
    /// a real tty (the `--master-of` daemons are ppid 1 too, but have none, and killing
    /// one would kill the session), and `-E` in the argv, which only Prosper passes.
    package static func orphanedClientPIDs(ps: String) -> [pid_t] {
        ps.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            guard f.count >= 4, let pid = pid_t(f[0]), f[1] == "1", f[2] != "??" else { return nil }
            let command = f[3...].joined(separator: " ")
            guard command.contains("dch"), !command.contains("--master-of"),
                  f[3...].contains("-E") else { return nil }
            return pid
        }
    }

    /// #2494: the phone's attach/create program and argv: dch's (`spawnArgs`) or, with a dch shim set, the shim's
    /// `attach` with `--create` (the session is made when missing, as dch's `-E -n` does).
    package static func phoneSpawn(name: String?, command: [String], attach: Bool,
                           shim: DchShimBackend? = SessionBackends.shim) -> (exe: String, args: [String]) {
        guard let shim else { return (dchPath, spawnArgs(name: name, command: command, attach: attach)) }
        let n = name.flatMap { $0.isEmpty ? nil : $0 } ?? "phone-" + UUID().uuidString.prefix(6).lowercased()
        let s = shim.attach(AgentSessionKey(dir: socketDir, name: n), create: command, force: attach, scrollback: nil)
        return (s.path, s.args)
    }

    package static func spawnArgs(name: String?, command: [String], attach: Bool) -> [String] {
        var args = ["-E"]
        if attach { args.append("-f") }
        if let name, !name.isEmpty { args += ["-n", name] }
        // #803: "--" ends dch's flags, so a create's command ["-kl"] runs as a command instead
        // of killing every session. Only with a command: dch reads "-E -n x --" exactly as
        // "-E -n x" (dch.c main: "--" breaks the flag loop, inner_argc 0 either way), and the
        // bare form keeps an attach's argv as it always was.
        if !command.isEmpty { args += ["--"] + command }
        return args
    }

    /// #1266: the terminal draws 24-bit colour, so a program is told so (a Dock-launched app has no
    /// COLORTERM and Claude Code then sends the nearest of 256 colours). A value already there is kept.
    package static func withColour(_ env: [String: String]) -> [String: String] {
        var env = env
        if (env["COLORTERM"] ?? "").isEmpty { env["COLORTERM"] = "truecolor" }
        return env
    }

    package static func childEnv() -> [String: String] {
        var env = withColour(ProcessInfo.processInfo.environment)
        env["TERM"] = "xterm-256color"
        // If Prosper was itself launched from inside a dch session, its env carries
        // DCH_SESSION and dch would refuse to spawn ("nesting disabled"). Strip it.
        env.removeValue(forKey: "DCH_SESSION")
        if isolateRemote {
            // Private socket dir so app sessions don't intermix with standalone dch.
            env["DCH_SOCKET_DIR"] = isolatedSocketDir
        }
        return env
    }

    /// Sessions with dch's own agent state (`working`/`idle`/`blocked`/`done`),
    /// which it resolves from the session's rendered screen — that's why we ask dch
    /// instead of guessing from output timestamps. `--ls-json` arrived in dch 1.4;
    /// against an older binary it prints nothing and we fall back to `-lj`'s
    /// `name\talias\tactivityEpoch` lines (state empty).
    package static func listSessions() -> [DchListRow] {
        if let shim = SessionBackends.shim { return shim.list(dir: remoteSocketDir()) ?? [] }   // #2494: the shim's `list`
        let end = ProcessInfo.processInfo.systemUptime + remoteTimeout   // R988e-b: one bound for both calls
        guard let json = runCapturingData(args: ["--ls-json"]) else { return [] }   // #988: timed out, no -lj wait
        let rows = parseListJSON(json)
        if !rows.isEmpty { return rows }
        return parseListTSV(runCapturing(args: ["-lj"], until: end) ?? "")
    }

    /// `[{"name","alias","harness","activity_epoch","state","agents"}]` — dch 1.4+
    /// `--ls-json`; the live subagent count is the running entries of `subagents` (dch 1.195+, #2087), else
    /// `agents` (the panel-scraped count, only from newer dch), else 0.
    ///
    /// `harness` is the Claude Code session name running inside the session (dch
    /// 1.9+). `dch -l` shows it whenever no explicit alias exists, so the phone
    /// does the same: an empty alias falls back to it, and the raw socket name is
    /// the last resort. Folding it into `alias` keeps the wire format unchanged.
    /// #1210: it is also kept on its own (`harness`), for the Sidekicks split when an alias is set.
    package static func parseListJSON(_ data: Data) -> [DchListRow] {
        guard let rows = JSONDepth.object(data) as? [[String: Any]] else { return [] }   // #3605: too deep is unreadable
        return rows.compactMap { o in
            guard let name = o["name"] as? String, !name.isEmpty else { return nil }
            var alias = o["alias"] as? String ?? ""
            let harness = (o["harness"] as? String).flatMap { $0.utf8.count <= DchListRow.maxHarnessBytes ? $0 : nil } ?? ""
            if alias.isEmpty { alias = harness }
            return DchListRow(name: name, alias: alias,
                              activityEpoch: o["activity_epoch"] as? Int ?? 0, state: o["state"] as? String ?? "",
                              agents: min(DchListRow.runningSubagents(o["subagents"]) ?? DchSessionMeta.count(o["agents"]) ?? 0,
                                          DchListRow.maxAgents),
                              meta: DchSessionMeta(json: o["meta"]),
                              metaEpoch: DchSessionMeta.count(o["meta_epoch"]) ?? 0,
                              version: o["version"] as? String ?? "",
                              autoAllowed: DchAutoAllowed(json: o["auto_allowed"]),
                              cwd: o["cwd"] as? String ?? "", harness: harness, subagents: DchSubagent.list(o["subagents"]),
                              viewing: DchListRow.viewing(o["viewing"]), shells: DchShell.list(o["shells"]),
                              agent: DchListRow.agent(o["agent"]),
                              relaunch: (o["relaunch"] as? String).flatMap(DchListRow.Relaunch.init(rawValue:)),
                              prompt: (o["prompt"] as? String).flatMap(DchListRow.Prompt.init(word:)),
                              block: DchListRow.Block(json: o["block"]),
                              stateReason: DchListRow.line(o["state_reason"]), claudeForeground: DchSubagent.jsonBool(o["claude_foreground"]),
                              programStatus: DchListRow.ProgramStatus(json: o["program_status"]),
                              usage: DchListRow.Usage(json: o["usage"]),
                              group: DchListRow.groupName(o["group"]), groupManual: DchListRow.groupName(o["group_manual"]),
                              questions: DchListRow.questionsCount(o["questions"]),
                              schedules: DchListRow.schedulesCount(o["schedules"]))
        }
    }

    /// `name\talias\tactivityEpoch` lines — every dch's `-lj`, state unknown.
    package static func parseListTSV(_ text: String) -> [DchListRow] {
        text
            .split(separator: "\n")
            .compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard let name = parts.first, !name.isEmpty else { return nil }
                let alias = parts.count > 1 ? String(parts[1]) : ""
                let epoch = parts.count > 2 ? Int(parts[2]) ?? 0 : 0
                return DchListRow(name: String(name), alias: alias, activityEpoch: epoch, state: "", agents: 0)
            }
    }

    /// dch's rendered screen for `name`, colors included, with the caret appended as a
    /// CUP when dch can tell us where it is. Empty when the master has no VT mirror
    /// (dch < 1.2 / lite build — it exits 3 and prints nothing).
    ///
    /// The mirror is cell contents only, so a client painting it has to guess the
    /// caret — which drew the phone's input row a line off its box. `--read --cursor`
    /// (dch ≥ 1.5) reports `cursor <row> <col> <visible> <wrap>` on stderr; turning
    /// that into `ESC[row;colH` needs no protocol change, because it's just more
    /// screen bytes. Older dch rejects the flag and older masters report nothing —
    /// both fall back to the screen alone.
    package static func readScreen(_ name: String) -> Data {
        if let shim = SessionBackends.shim {   // #2494: `read NAME --ansi`, its cursor as the same CUP
            guard let r = shim.read(AgentSessionKey(dir: remoteSocketDir(), name: name), ansi: true, cursor: true) else { return Data() }
            return r.screen + Data((r.cursor ?? "").utf8)
        }
        let end = ProcessInfo.processInfo.systemUptime + remoteTimeout   // R988e-b: one bound for both reads
        guard let r = runCapturingBoth(args: ["--read", name, "--ansi", "--cursor"]) else { return Data() }   // #988: timed out
        guard !r.out.isEmpty else { return runCapturingData(args: ["--read", name, "--ansi"], until: end) ?? Data() }
        guard let cup = cursorCUP(r.err) else { return r.out }
        return r.out + Data(cup.utf8)
    }

    /// `cursor 7 12 1 0` (1-based, on stderr) → `ESC[7;12H`.
    package static func cursorCUP(_ stderrText: String) -> String? {
        for line in stderrText.split(separator: "\n") where line.hasPrefix("cursor ") {
            let f = line.split(separator: " ")
            guard f.count >= 3, let row = Int(f[1]), let col = Int(f[2]),
                  row > 0, col > 0 else { continue }
            return "\u{1b}[\(row);\(col)H"
        }
        return nil
    }

    /// The dch socket directory the spawned client/master use, resolved exactly as
    /// dch's `compute_sock_dir` does from the SAME env we hand it: `$DCH_SOCKET_DIR`,
    /// else `$XDG_RUNTIME_DIR/dch-$UID`, else `/tmp/dch-$UID`. Authoritative in every
    /// isolation mode (no guessing, no subprocess).
    package static var socketDir: String { socketDir(env: childEnv()) }

    /// #474: the dir a terminal-started `dch` uses — Prosper's own env, no isolation
    /// override. Agent Island lists it whatever Remote Terminal does.
    package static var defaultSocketDir: String { socketDir(env: ProcessInfo.processInfo.environment) }

    /// Remote Terminal's private dir while `isolateRemoteSessions` is on.
    package static var isolatedSocketDir: String { "\(NSHomeDirectory())/.config/prosper/dch-isolated" }

    /// Test seam (#591 r2): stands in for `EngineSettings.current.isolateRemoteSessions`; nil reads it.
    nonisolated(unsafe) package static var isolateOverride: Bool?

    /// #594: the one isolation input childEnv and remoteSocketDir both read.
    package static var isolateRemote: Bool { isolateOverride ?? EngineSettings.current.isolateRemoteSessions }

    /// #591 r2 (QA #462 H2): Remote Terminal's one dir, isolated while
    /// `isolateRemoteSessions` is on, else the default. The phone's list, kill and
    /// rename, and its history and control verbs (DchControlOps.dirs), all read it.
    package static func remoteSocketDir(isolate: Bool = DchCommand.isolateRemote) -> String {
        isolate ? isolatedSocketDir : defaultSocketDir
    }

    package static func socketDir(env: [String: String]) -> String {
        if let d = env["DCH_SOCKET_DIR"], !d.isEmpty { return d }
        if let x = env["XDG_RUNTIME_DIR"], !x.isEmpty { return "\(x)/dch-\(getuid())" }
        return "/tmp/dch-\(getuid())"
    }

    /// True while the transport a remote session needs is up: the default route is
    /// alive AND a Tailscale address is assigned. Nothing here is "remote" without
    /// both: on a network drop the local pty of a detached session keeps stamping
    /// activity and stale NWConnections linger for ~160s of TCP keepalive, so the
    /// keep-awake hold used to be renewed forever for a session no client could
    /// possibly reach — the Mac never slept. The address check alone is NOT enough:
    /// Tailscale's utun keeps its 100.x address when the physical network drops, so
    /// only the route check catches the actual "Mac lost network" case (the address
    /// check catches Tailscale being stopped). No transport → zero remote sessions,
    /// everywhere this is read.
    package static var transportUp: Bool { transportCheck() }

    /// #2690 seam: the route and Tailscale reads above are ProsperApp's (`SystemInfo.networkReachable() &&
    /// DchSessionServer.tailscaleIPv4() != nil`); the app sets this at start (ProsperDCHWiring.install). The default is
    /// no transport: zero remote sessions, the answer a Mac with no network gets.
    nonisolated(unsafe) package static var transportCheck: @Sendable () -> Bool = { false }

    /// #2690: dch's env for one dir: DCH_SOCKET_DIR always set explicitly, because the
    /// Remote Terminal env pins the isolated dir whenever isolation is on. (AgentIsland.listEnv forwards here.)
    package static func listEnv(dir: String, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env.removeValue(forKey: "DCH_SESSION")   // inside a dch session dch refuses to nest
        env["DCH_SOCKET_DIR"] = dir
        return env
    }

    /// #2690: a path's mtime (s, with nanoseconds); nil when it cannot be stat'ed. (AgentDirScanner.mtime forwards here.)
    package static func mtime(_ path: String) -> TimeInterval? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9
    }

    /// #2163: the follow stream's argv (AgentIslandPoller.followArgs forwards here).
    package static let followArgs = ["--ls-json", "--follow"]

    /// #798: `--say` waits up to 30 s for the paste to land, then re-presses Enter up to 5 times
    /// 5 s apart (dch's DCH_AGENT_LAND_MS and retry), so it gets more than the island's 4 s. (AgentPromptIO.sayTimeout
    /// forwards here.)
    package static let sayTimeout: TimeInterval = 70

    /// True if any detached session produced pty output within `seconds`. Lets the
    /// keep-awake hold survive a client disconnect while a session is still working:
    /// the master stamps `<name>.sock.act`'s mtime on each output, so we just scan
    /// those sidecars directly — no `dch` fork on the (possibly hours-long) poll
    /// loop. A long-running command that prints nothing reads as idle — an accepted
    /// limitation (per the design).
    package static func anySessionActive(within seconds: Int) -> Bool {
        guard transportUp else { return false }
        let backend = SessionBackends.current
        guard backend.sideChannels else {   // #2494 (Q5): a non-dch backend's activity_epoch from list
            let cutoff = Date().timeIntervalSince1970 - Double(seconds)
            return backend.activity(dirs: [socketDir]).values.contains { $0 >= cutoff }
        }
        let dir = socketDir
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return false }
        let cutoff = Date().addingTimeInterval(-Double(seconds))
        for n in names where n.hasSuffix(".sock.act") {
            if let m = (try? fm.attributesOfItem(atPath: "\(dir)/\(n)"))?[.modificationDate] as? Date,
               m >= cutoff {
                return true
            }
        }
        return false
    }

    /// True if ANY detached session exists at all (its socket is present),
    /// regardless of activity. Drives the keep-awake watch mode: with no sessions
    /// there is nothing whose resumed output could re-acquire the hold, so the
    /// watcher tick can stop. Same no-fork sidecar-scan approach as
    /// `anySessionActive` (a `.sock.act` sidecar ends in ".act", so the suffix
    /// filter below sees only the live sockets).
    package static func anySessionExists() -> Bool {
        let backend = SessionBackends.current
        guard backend.sideChannels else { return !backend.activity(dirs: [socketDir]).isEmpty }   // #2494 (Q5)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: socketDir)
        else { return false }
        return names.contains { $0.hasSuffix(".sock") }
    }

    /// Per-session keep-awake view for the OpenLid Status UI: every live session
    /// plus whether it stamped pty output within `seconds` — the exact per-session
    /// signal `anySessionActive` OR's into the keep-awake hold. (A session running a
    /// silent long command reads inactive, same documented limitation.)
    package static func sessionsStatus(within seconds: Int) -> [(name: String, alias: String, active: Bool)] {
        let dir = socketDir
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Double(seconds))
        let up = transportUp
        let listOnly = !SessionBackends.current.sideChannels   // #2494 (Q5): activity_epoch, no .sock.act
        return listSessions().map { s in
            let m = listOnly ? Date(timeIntervalSince1970: TimeInterval(max(0, s.activityEpoch)))
                : (try? fm.attributesOfItem(atPath: "\(dir)/\(s.name).sock.act"))?[.modificationDate] as? Date
            return (s.name, s.alias, up && (m.map { $0 >= cutoff } ?? false))
        }
    }

    /// #1119: dch serve's 0x12 payload (v1.99.0 serve.c:2242-2254), its keys in that order: `"why":"detach"` only
    /// when the client exited 0 (a signal is 128+n, never 0) for a named session that is still there.
    package static func exitIsDetach(code: Int32, name: String?, dir: String) -> Bool {
        guard code == 0, let name, !name.isEmpty else { return false }
        return SessionBackends.current.isLive(AgentSessionKey(dir: dir, name: name))   // #2494: dch: sessionLive of its .sock
    }

    package static func exitPayload(code: Int32, detach: Bool) -> [UInt8] {
        Array("{\"code\":\(code)\(detach ? ",\"why\":\"detach\"" : "")}".utf8)
    }

    /// #1119: dch serve's sock_live (v1.99.0 serve.c:1962-1981, dch #230/#271): a live master takes the connect and
    /// then sends nothing for 100 ms. A killed master's socket file refuses the connect, so the file alone never
    /// counts; a dying one's accepted connection is reset or closed (an event) within the 100 ms.
    /// shortcut: dch on macOS also counts a refused connect to a stuck master (full backlog, stuck_master) as live;
    /// here that reads as an exit. Upgrade if a stuck master is ever seen behind a detach.
    package static func sessionLive(_ path: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let p = Array(path.utf8CString)
        guard p.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in p.withUnsafeBytes { raw.copyMemory(from: $0) } }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard r == 0 else { return false }
        var pf = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&pf, 1, 100) <= 0   // an EINTR: as connected, as serve
    }

    package static func kill(_ name: String) {
        if let shim = SessionBackends.shim { _ = shim.kill(AgentSessionKey(dir: remoteSocketDir(), name: name)); return }   // #2494
        _ = runCapturing(args: ["-k", name])
    }

    /// Set (or clear, when empty) a session's display alias. #811: nil on exit 0, else one
    /// line for the phone (renameFailure).
    package static func setAlias(_ name: String, alias: String) -> String? {
        if let shim = SessionBackends.shim { return shim.rename(AgentSessionKey(dir: remoteSocketDir(), name: name), alias: alias) }   // #2494
        guard let r = runCapturingBoth(args: ["-m", name, alias]) else { return renameTimedOut(name) }
        guard r.status != 0 else { return nil }
        return renameFailure(name, err: r.err, status: r.status)
    }

    private static let log = EngineHost.current.log.logger(category: "DchServer")

    /// #988: the phone's text for a refused `dch -m`: a sentence of ours for each of dch -m's own refusal lines
    /// (dch.c A_SETALIAS at v1.69.0), else its exit status; never dch's line itself (a remote route or another
    /// binary could print a path or a host). The name is the phone's own, echoed cut as before. dch's line goes to the log.
    /// R988b-1: "no session" is compared on the whole first line (the 120 cut is the log's only); a Substring, no
    /// copy, and == stops within the phone's own name's length. R988b-2: a remote dch prints the name after the
    /// first ":" (dch_remote_ctl strips "host:", remote.c v1.69.0), compared exactly too.
    package static func renameFailure(_ name: String, err: String, status: Int32) -> String {
        let first = err.split(whereSeparator: \.isNewline).first
        let line = first.map { String($0.prefix(120)) }
        let shown = renameShown(name)
        if let line { log.error("dch server: dch -m refused: \(line, privacy: .private)") }
        let remote = name.unicodeScalars.firstIndex(of: ":").map { String(name.unicodeScalars[name.unicodeScalars.index(after: $0)...]) }
        if let first, first == "no session: \(name)" || remote.map({ first == "no session: \($0)" }) == true {
            return "Couldn't rename \(shown): no session: \(shown)"
        }
        switch line {
        case "dch: name looks like a session_id"?: return "Couldn't rename \(shown): the new name looks like a session id"
        default: return "Couldn't rename \(shown): \(status < 0 ? "dch could not be run" : "dch exited \(status)")"
        }
    }

    /// The phone's own name as a rename answer shows it: cut at 64 characters.
    package static func renameShown(_ name: String) -> String { name.count > 64 ? String(name.prefix(64)) + "\u{2026}" : name }

    /// #988: the phone's text when dch -m gave no answer within `remoteTimeout`: our words only.
    package static func renameTimedOut(_ name: String) -> String { "Couldn't rename \(renameShown(name)): dch didn't answer in time" }

    /// nil when the call timed out (#988).
    private static func runCapturing(args: [String], until end: TimeInterval? = nil) -> String? {
        runCapturingData(args: args, until: end).map { String(data: $0, encoding: .utf8) ?? "" }
    }

    /// Run dch for a short control command and capture stdout. Not used for attach
    /// (that needs a pty) — only for `--ls-json` / `-k` / `--read`, whose output is
    /// raw bytes (escape sequences), hence Data rather than String. nil when it timed out.
    private static func runCapturingData(args: [String], until end: TimeInterval? = nil) -> Data? {
        runCapturingBoth(args: args, until: end)?.out
    }

    /// Same as `runCapturingData`, plus stderr as text — `--read --cursor` reports the
    /// caret there so it can't corrupt the screen on stdout.
    /// #988: bounded at `remoteTimeout`; on expiry the child is killed by its recorded pid and nil comes back.
    /// path, args and env are read on the caller's thread (#486 r2).
    /// R988e-b: `end` (systemUptime) is set for a fallback call: it gets only what is left of its request's bound.
    private static func runCapturingBoth(args: [String], until end: TimeInterval? = nil) -> (out: Data, err: String, status: Int32)? {
        let left: TimeInterval? = if let end { remoteLeft(until: end) } else { remoteTimeout }
        guard let left else { return nil }   // nothing left: the fallback is not started; the request's failure answer
        let standIn = remoteStandIn, fallback = end == nil ? nil : remoteFallbackStandIn
        let path = fallback?.path ?? standIn?.path ?? dchPath, argv = fallback?.args ?? standIn?.args ?? args
        let env = DchHere.env(remoteEnv(), dir: remoteSocketDir(), args: args)   // #3298: a phone names this Mac's sessions
        if let f = callStandIn { return f(path, args, env) }
        return bounded(left, terminate: standIn?.terminate ?? sigkill) { onPid, onExit in
            runCapturingBoth(args: argv, env: env, path: path, onPid: onPid, onExit: onExit)
        }
    }

    /// #988: Remote Terminal's own dch calls for the phone (list, read, rename, kill) give up after this, so a
    /// dch or a relayed host that never closes its output no longer holds the server queue every phone shares.
    /// 10 s, not the island's 4: a "host:name" call is relayed by dch to another machine over the network, and a
    /// slow first connection must still answer; 15 s at most. A var only so tests can shorten it; a test pins the 10.
    nonisolated(unsafe) package static var remoteTimeout: TimeInterval = 10

    /// Test seam (#988): stands in for the program, its arguments and the kill of every Remote Terminal call
    /// above (rows: /bin/sleep or /bin/sh, and a recorder); nil runs dch with the call's own arguments.
    nonisolated(unsafe) package static var remoteStandIn: (path: String, args: [String], terminate: @Sendable (pid_t) -> Void)?

    /// Test seam (R988e-b): a fallback call (list's -lj, read's plain --read) runs this instead of `remoteStandIn`'s
    /// program and arguments (the kill stays remoteStandIn's); nil is the call it is today.
    nonisolated(unsafe) package static var remoteFallbackStandIn: (path: String, args: [String])?

    /// Test seam (#3298): stands in for the whole run (no process) of Remote Terminal's calls above, every backend's
    /// (SessionBackend.run) and XrayReader.run: it gets the program, the argv and the env; nil runs them.
    nonisolated(unsafe) package static var callStandIn: (@Sendable (_ path: String, _ args: [String], _ env: [String: String]) -> (out: Data, err: String, status: Int32)?)?

    /// R988e-b: the seconds left until `end` (systemUptime, monotonic); nil when none are left.
    package static func remoteLeft(until end: TimeInterval) -> TimeInterval? {
        let left = end - ProcessInfo.processInfo.systemUptime
        return left > 0 ? left : nil
    }

    /// Remote Terminal's one-shot dch env (list, kill, rename, --read; #838's ctl): its one dir, no DCH_SESSION.
    package static func remoteEnv() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "DCH_SESSION")
        env["DCH_SOCKET_DIR"] = remoteSocketDir()
        return env
    }

    /// Run dch with exactly `env` — #474 lists each socket dir with its own
    /// DCH_SOCKET_DIR, whatever the isolation preference says.
    /// `path` defaults to dchPath read here; a bounded caller resolves it on its own
    /// thread instead (#486 r2), so a late-starting body never reads a reset override.
    /// #578: `merge` sends stderr into `out` (a control verb prints results on
    /// stdout and refusals on stderr; its last line is whichever came last), and
    /// `status` is the exit code (-1 when it never started).
    /// #579: `cwd` is the child's working dir (--spawn has no --cwd); `onOutput`
    /// gets each stdout chunk as it comes (a restart reports per session).
    /// #1405: `outputLimit` (nil: none, every caller but X-ray's reads) stops the read at max + 1 bytes of stdout,
    /// ends the child through its `terminate` (its own pid, not once it exited) and returns (no data, stderr, DchCommand.overCap); the status of every other path is unchanged.
    /// #1410: `stdin` (nil: none, the child inherits ours as before) is the child's whole stdin, a pipe written and closed.
    /// #2711: written after the spawn by a writer thread (a write past PIPE_BUF can block until the child reads; the
    /// caller never does), so up to `stdinMax` bytes run; over it nothing runs (-1). The write end has F_SETNOSIGPIPE: a
    /// child that exits without reading ends the write with EPIPE (its status comes back), never SIGPIPE in Prosper; any
    /// other write failure, or a write end that cannot take F_SETNOSIGPIPE, is -1 (nothing runs for the latter).
    /// #3173: `stdinLimit` past stdinMax (an image): the writer thread waits for the child to read, and ends with EPIPE
    /// once the child is gone; only for a child that reads all of its stdin before it starts one of its own. `onSignal`
    /// runs before the return when a signal ended the child (`status` is then the signal's number, no exit code).
    package static func runCapturingBoth(args: [String], env: [String: String], path: String = dchPath, merge: Bool = false,
                                 cwd: String? = nil, onPid: (pid_t) -> Void = { _ in },
                                 onOutput: (Data) -> Void = { _ in },
                                 onExit: @escaping @Sendable () -> Void = {},
                                 outputLimit: (max: Int, terminate: @Sendable (pid_t) -> Void)? = nil,
                                 stdin: Data? = nil, stdinLimit: Int = stdinMax,
                                 onSignal: @escaping @Sendable () -> Void = {}) -> (out: Data, err: String, status: Int32) {
        let p = Process()
        // #2711 (q1788 n1): Foundation's Pipe owns both ends: Process closes the parent's read end after the spawn (as
        // for any Pipe given to a child) and the handles close on dealloc; nothing here closes an fd by number.
        var input: Pipe?
        if let stdin {
            guard stdin.count <= stdinLimit else { return (Data(), "", -1) }
            let inPipe = Pipe()
            guard fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { return (Data(), "", -1) }
            input = inPipe
            p.standardInput = inPipe
        }
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.environment = env
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true) }
        let pipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = pipe
        p.standardError = merge ? pipe : errPipe
        // #1380: `onExit` runs from the termination handler (Foundation's own reap comes first there), and this call
        // returns only after it ran, so a caller marks its pid done before anyone can act on it after the return.
        // shortcut: the pid is reaped just before the handler runs, a window only the OS could close; upgrade if a
        // pre-reap exit event is ever needed.
        let exited = DispatchSemaphore(value: 0)
        final class Reaped: @unchecked Sendable { let lock = NSLock(); var done = false }
        let reaped = Reaped()
        p.terminationHandler = { _ in reaped.lock.withLock { reaped.done = true }; onExit(); exited.signal() }
        do { try p.run() } catch { return (Data(), "", -1) }
        onPid(p.processIdentifier)
        // #2711: the child has its copy of the read end and Foundation closed ours, so a child that exits makes the
        // write EPIPE. At most stdinMax (one pipe buffer) bytes never block, even if no one ever reads; more (stdinLimit) can.
        final class Wrote: @unchecked Sendable { var failed = false }
        let wrote = Wrote(), writer = DispatchGroup()
        if let input, let stdin {
            let w = input.fileHandleForWriting
            DispatchQueue.global().async(group: writer) {
                wrote.failed = !writeAll(w.fileDescriptor, stdin)
                try? w.close()
            }
        }
        // R988c-1: stderr is read to its end on another thread while this one drains stdout (the screen), so
        // a child writing more than a pipe holds to stderr never blocks; only its first 4096 bytes are kept.
        // Written by the reader only, read only after group.wait(): the group orders the two.
        final class Err: @unchecked Sendable { var kept = Data(), cut = false }
        let err = Err(), group = DispatchGroup(), errRead = errPipe.fileHandleForReading
        if !merge {
            DispatchQueue.global().async(group: group) {
                while case let chunk = errRead.availableData, !chunk.isEmpty {
                    let room = 4096 - err.kept.count
                    err.kept.append(chunk.prefix(room))
                    err.cut = err.cut || chunk.count > room
                }
            }
        }
        var data = Data(), over = false
        while case var chunk = pipe.fileHandleForReading.availableData, !chunk.isEmpty {
            if let outputLimit, data.count + chunk.count > outputLimit.max {
                chunk = chunk.prefix(outputLimit.max + 1 - data.count)   // exactly max + 1 bytes were read
                over = true
            }
            data.append(chunk)
            onOutput(chunk)
            if over {
                if !reaped.lock.withLock({ reaped.done }) { outputLimit?.terminate(p.processIdentifier) }
                break
            }
        }
        group.wait()
        p.waitUntilExit()
        exited.wait()
        writer.wait()   // the child exited, so its read end is gone: a write still pending ends with EPIPE
        if p.terminationReason == .uncaughtSignal { onSignal() }
        if wrote.failed { return (Data(), "", -1) }
        // A cut can end inside a UTF-8 sequence: decode what is valid (U+FFFD for the cut end), never "" for all of it.
        let text = String(data: err.kept, encoding: .utf8) ?? (err.cut ? String(decoding: err.kept, as: UTF8.self) : "")
        return over ? (Data(), text, DchCommand.overCap) : (data, text, p.terminationStatus)
    }

    /// #2711: the most stdin runCapturingBoth writes: 16 KiB, past the largest caller (an X-ray answer, answerMax 4000
    /// bytes plus its newline; a search is 200 at most; LoginPath's is empty) and at most a fresh pipe's buffer
    /// (16 KiB on Darwin), so the writer thread never blocks, even when a grandchild holds stdin open unread (q1788 n2).
    package static let stdinMax = 16 * 1024

    /// #2711: writes all of `data` to `fd`, retrying EINTR and short writes. false on any failure but EPIPE (the child
    /// closed its stdin or exited without reading it all: not ours to fail; its status answers).
    package static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
            guard let base = buf.baseAddress else { return true }
            var off = 0
            while off < buf.count {
                let n = Darwin.write(fd, base + off, buf.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }
                return n < 0 && errno == EPIPE
            }
            return true
        }
    }

    /// #477: every Agent Island dch call (--ls-json, -lj, --read, --status, --send)
    /// gives up after this, so a wedged dch never parks the island queue, which
    /// also carries the poll. Remote Terminal's calls have their own, `remoteTimeout` (#988). A var only
    /// so tests can shorten it (#486); a test pins the 4.
    nonisolated(unsafe) package static var islandTimeout: TimeInterval = 4

    /// stdout of one island call; nil when it timed out (#486: list keeps the last sessions).
    /// #578: `path` is the control binary for --history.
    /// #2052: `timeout` defaults to `islandTimeout`; only a call that waits on dch's own work passes a longer one.
    package static func runIsland(args: [String], env: [String: String], path: String? = nil, timeout: TimeInterval? = nil) -> Data? {
        let path = path ?? dchPath   // on the caller's thread, not the body's
        return bounded(timeout ?? islandTimeout) { onPid, onExit in runCapturingBoth(args: args, env: env, path: path, onPid: onPid, onExit: onExit).out }
    }

    private final class BoundedCall<T>: @unchecked Sendable {
        let lock = NSLock(), done = DispatchSemaphore(value: 0)
        var pid: pid_t?, out: T?, exited = false   // R1380-s1: the child was reaped; its pid may be reused
    }

    /// `bounded`'s kill: SIGKILL to the one pid the body recorded.
    package static let sigkill: @Sendable (pid_t) -> Void = { _ = Darwin.kill($0, SIGKILL) }

    /// Runs `body` on its own thread and waits at most `timeout`. On expiry the
    /// child `body` reported through `onPid` is killed by that pid and nil
    /// comes back at once; a body that still never returns strands only its own
    /// thread, never the caller. #988: generic, so a Remote Terminal call keeps stderr and the status.
    package static func bounded<T>(_ timeout: TimeInterval,
                           terminate: @escaping @Sendable (pid_t) -> Void = DchCommand.sigkill,
                           _ body: @escaping @Sendable (_ onPid: (pid_t) -> Void, _ onExit: @escaping @Sendable () -> Void) -> T) -> T? {
        let call = BoundedCall<T>()
        DispatchQueue.global(qos: .utility).async {
            let out = body({ pid in call.lock.withLock { call.pid = pid } }, { call.lock.withLock { call.exited = true } })
            call.lock.withLock { call.out = out }
            call.done.signal()
        }
        if call.done.wait(timeout: .now() + timeout) == .success { return call.lock.withLock { call.out } }
        // A body that has returned, or whose child reported its exit (a grandchild may still hold the pipe), has
        // reaped that child: never signal a pid that may be reused.
        if let pid = call.lock.withLock({ call.out == nil && !call.exited ? call.pid : nil }) { terminate(pid) }
        return nil
    }
}
