// Agent Island session controls (#578, phase 1a): the History tab's records
// (`dch --history --json`), Resume (`dch --revive`), and the runner every long
// dch verb goes through. Pure or seamed like AgentIslandModel: no test runs a
// real dch. The binary these verbs run with is DchCommand.controlDch(), gated
// by DchCommand.gate.

import Darwin
import ProsperDCH
import ProsperEngineKernel
import Foundation

/// One `dch --history --json` record, keyed like a live session (socket dir, name).
/// Unknown fields are ignored and missing ones read as empty or 0.
struct DchHistoryRecord: Equatable, Identifiable {
    struct Agent: Equatable {
        var kind = "", sessionID = "", name = "", cwd = ""
        var launch: [String] = []
        /// #719: dch 1.28.2's "config_dir", the Claude's own CLAUDE_CONFIG_DIR ("" = the default).
        var configDir = ""
    }

    /// #1990: dch 1.173.0's "codex" object, the Codex thread `--revive` resumes (`codex resume <threadID>`).
    struct Codex: Equatable {
        var threadID = "", home = ""
    }

    let key: AgentSessionKey
    var alias = ""
    var cwd = ""
    var argv: [String] = []
    var started: TimeInterval = 0
    var updated: TimeInterval = 0
    /// 0 while running, or after a master that died without a word.
    var ended: TimeInterval = 0
    /// "exit N", "signal N", "killed" (dch -k), "stopped" (--stop, 1.24.0), "vanished"
    /// ("" reads as vanished). endLabel puts them in words.
    var end = ""
    var agent: Agent?
    /// #605: dch 1.25.0's `--pin`: kept by every prune and by `--forget --all`.
    var pinned = false
    /// #714: dch's "file", the record file without ".json": 1.28.0 sends it only on a
    /// record a cold start under its name moved aside (`<name>.<ended>`), 1.28.1 on
    /// every record (the name's own: the name). One name can have several records.
    var file = ""
    /// #1990: nil when dch sends no "codex" object or no string "thread_id" in it.
    var codex: Codex? = nil

    /// #714: moved aside: a file that is not the name (1.28.0 and 1.28.1 alike).
    var isAside: Bool { !file.isEmpty && file != key.name }
    /// #714: unique per record and the same under 1.28.0 and 1.28.1: an aside record
    /// by its file, else by its name.
    var id: AgentSessionKey { isAside ? AgentSessionKey(dir: key.dir, name: file) : key }
    var name: String { key.name }
    /// #714: what --revive takes: the file matches only this aside record; the bare
    /// name, the name's newest ended record.
    var target: String { isAside ? file : key.name }
    /// #714: what --pin, --unpin and --forget take. `exact` (dch 1.28.1): `<file>.json`,
    /// this one record file; else `target`, where the bare name matches every record
    /// of the name (1.28.0 cannot pick the name's own record alone).
    func editTarget(exact: Bool) -> String { exact && !file.isEmpty ? file + ".json" : target }
    /// #1320, #1340: the argument --revive, --pin, --unpin and --forget get. dch refuses `<file>.json` as ambiguous
    /// when that is a session's name (rec_arg, dch.c:11204-11207 at v1.76.0, exact compare); `taken`, the dir's live
    /// and recorded names, holding it sends `target`, which names this record there too (the name's newest, or an aside file).
    func recordArg(exact: Bool, taken: Set<String>) -> String {
        exact && taken.contains(file + ".json") ? target : editTarget(exact: exact)
    }
    /// #592: display only (revive, keys and sorting use `name`): the alias, else
    /// the agent's session name, else the dch name, like a Sessions row's title.
    var title: String {
        if !alias.isEmpty { return alias }
        if let a = agent?.name, !a.isEmpty { return a }
        return key.name
    }
    /// dch's own "last seen": ended, else updated.
    var lastSeen: TimeInterval { ended > 0 ? ended : updated }
}

/// #580: one `--json` stdout line of a long verb (dch 1.24.0's "Machine-readable
/// output"). A phase is {"name","phase"}; a result {"name","result","reason",
/// "detail","session_id"} (`--revive` adds "as"); --restart's master pass
/// carries both, with phase "master". Missing fields decode as nil.
/// #886: dch 1.58.0's --revive final line ends `"running":true|false` (rv_json_final, dch.c:10093-10101
/// at v1.58.0); absent (older dch) or not a JSON bool, nil, and the rest of the line reads as before.
struct DchJSONLine: Decodable, Equatable, Sendable {
    var name: String
    var phase: String?
    var result: String?
    var reason: String?
    var detail: String?
    var revivedAs: String?
    var sessionID: String?
    var running: Bool?
    /// #1993: dch 1.177.0's "agent" on a --stop/--restart --include-agents final: "claude", "codex" or nil (null, older dch).
    var agent: String?
    /// dch 1.296.0's "holders" of a "queued" phase: one of the restarts waited for is suspended.
    var holderSuspended = false
    /// #2822: the first suspended holder's session name, as it may be drawn; nil when it has none. No pid is kept.
    var holderName: String?

    enum CodingKeys: String, CodingKey {
        case name, phase, result, reason, detail, running, agent, holders
        case revivedAs = "as", sessionID = "session_id"
    }

    /// QA #452: a result is an object with "result" and no "phase", or phase
    /// "master"; any other object with a "phase" is progress.
    var isMaster: Bool { phase == "master" && result != nil }
    /// A step on the way ("pausing", "starting", …), never a result.
    var isPhase: Bool { phase != nil && phase != "master" }
    /// One session's result (an agent's, for --restart); the master pass is not one.
    var isFinal: Bool { result != nil && phase == nil }
    var failed: Bool { result == "failed" || result == "interrupted" }
}

extension DchJSONLine {
    /// One entry of "holders": not an object, or a "suspended" that is no bool, reads as not suspended.
    private struct Holder: Decodable {
        enum CodingKeys: String, CodingKey { case name, suspended }
        let suspended: Bool
        let name: String?
        init(from decoder: Decoder) {
            let c = try? decoder.container(keyedBy: CodingKeys.self)
            suspended = (try? c?.decode(Bool.self, forKey: .suspended)) ?? false
            name = try? c?.decode(String.self, forKey: .name)
        }
    }

    /// The synthesized decode, except that a "running" of another type is nil instead of dropping the line.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        phase = try c.decodeIfPresent(String.self, forKey: .phase)
        result = try c.decodeIfPresent(String.self, forKey: .result)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        revivedAs = try c.decodeIfPresent(String.self, forKey: .revivedAs)
        sessionID = try c.decodeIfPresent(String.self, forKey: .sessionID)
        running = try? c.decodeIfPresent(Bool.self, forKey: .running)
        agent = try? c.decodeIfPresent(String.self, forKey: .agent)
        let holders = try? c.decodeIfPresent([Holder?].self, forKey: .holders)
        let first = holders?.compactMap { $0 }.first { $0.suspended }
        holderSuspended = first != nil
        holderName = first?.name.map { OutsideText.shown($0, max: 60) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// One finished long verb. `json`: its NDJSON objects in order; `text`: every
/// other non-empty line, trimmed (stderr's human text; all of --spawn's).
/// `stopped`: the runner cancelled the job and sent its one SIGTERM; `cancelledBy`: what for.
struct DchActionResult: Equatable, Sendable {
    let status: Int32
    var json: [DchJSONLine] = []
    var text: [String] = []
    var stopped = false
    /// #2813: what ended a `stopped` job, set by the runner; the first cause stays.
    var cancelledBy: DchCancelCause?
    /// #750 (QA #576 INFO-2): a dir-wide Stop's or Restart's: the sessions a Kill ended (dch
    /// said "killed: ") while it ran, set by the runner. Their failed lines read "killed".
    var killed: Set<String> = []

    var line: String { text.last ?? "" }
    /// QA #449 L1: the reason behind a failure no result names.
    var dchLine: String? { text.last { $0.hasPrefix("dch: ") } }
}

/// #2813: why DchActionRunner cancelled a job, each limit with the seconds that applied to it.
enum DchCancelCause: Equatable, Sendable {
    case silence(TimeInterval), ceiling(TimeInterval), asked
}

extension AgentIsland {
    // MARK: - History

    /// #580: dch 1.24.0, DchCommand.controlMinimum (#2642 2c: moved there; this name forwards).
    static let controlMinimum = DchCommand.controlMinimum
    /// #580 addendum 2: Restart agent, Restart all and Stop need 1.24.1. 1.24.0
    /// sends /exit to a claude typed into a session's shell, and the shell then
    /// runs whatever followed it (`claude && git push`); 1.24.1 skips that case
    /// (reason in_shell) and its --stop never types /exit there.
    static let restartMinimum = [1, 24, 1]

    /// A risky verb's label while the control dch is under `restartMinimum`.
    static func label(_ label: String, needs: String?) -> String { needs.map { "\(label) (\($0))" } ?? label }
    /// #605: --pin, --unpin and --forget (the History tab's pin, X and Clear unpinned).
    static let historyEditMinimum = [1, 25, 0]
    /// #669: `--revive … --no-message` (Resume without the resume message), dch 1.27.0.
    static let reviveNoMessageMinimum = [1, 27, 0]
    /// #714: `--pin|--unpin|--forget <file>.json`, exactly one record file, dch 1.28.1.
    static let recordFileMinimum = [1, 28, 1]
    /// #719: `--revive <file>.json`, exactly one record file, and --revive --all's held
    /// Claude ids (live_sid, dup_sid), dch 1.28.2.
    static let reviveFileMinimum = [1, 28, 2]
    /// #719: 1.28.3's --all also holds the id of a record that ended on purpose.
    static let reviveEndedHoldMinimum = [1, 28, 3]
    /// #1499: `--revive <n> [--env K=V]... [--unset K]...`, applied after dch's login-shell env, dch 1.94.0 (local only).
    static let reviveEnvMinimum = DchHere.reviveEnvMinimum
    /// #2031: `--codex-drop-provider` and `--codex-config K=V` on --revive and --restart --include-agents, dch 1.189.0.
    static let codexReviveMinimum = [1, 189, 0]
    /// #2786: `--model M` and `--effort E` on --revive and --restart --include-agents, dch 1.296.0: the control dch alone.
    static let launchFlagsMinimum = [1, 296, 0]

    /// #2786: what a Restart or Resume relaunches Claude on, as dch's launch flags. Empty (every caller but ctl): the
    /// argv is what it was, dch keeps the last effort and Claude its conversation's model.
    struct ClaudeLaunch: Equatable, Sendable {
        var model: String?, effort: String?
        var args: [String] { (model.map { ["--model", $0] } ?? []) + (effort.map { ["--effort", $0] } ?? []) }
    }

    /// #2786: a record dch relaunches as a Codex, or (asked second) one whose Claude conversation it resumes: without a saved
    /// id dch runs the recorded command as it is, a new conversation, and drops --model and --effort without a word.
    static func recordRunsCodex(_ r: DchHistoryRecord) -> Bool { r.codex != nil || isInteractiveCodex(r.argv) }
    static func recordResumesClaude(_ r: DchHistoryRecord) -> Bool { r.agent?.sessionID.isEmpty == false }
    /// The History tab lists this many records in all, the newest first, unless more
    /// are pinned: pinned ones are never capped, unpinned ones fill the rest.
    static let historyCap = 50

    /// #1347: dch's History order (picker.c pk_natcmp at v1.78.0) on the shown title: ASCII case folded, a run
    /// of digits by value ("a2" before "a10"), other bytes by value ('-' < '.' < digits < letters), a prefix first.
    /// shortcut: ASCII only, as dch's tolower/isdigit in the C locale; a byte above 127 sorts after every ASCII one.
    static func natCompare(_ a: String, _ b: String) -> Int {
        let x = Array(a.utf8), y = Array(b.utf8)
        func at(_ s: [UInt8], _ i: Int) -> UInt8 { i < s.count ? s[i] : 0 }
        func low(_ c: UInt8) -> Int { Int(c >= 65 && c <= 90 ? c + 32 : c) }
        func digit(_ c: UInt8) -> Bool { c >= 48 && c <= 57 }
        var i = 0, j = 0
        while i < x.count, j < y.count {
            if digit(x[i]), digit(y[j]) {
                while at(x, i) == 48, digit(at(x, i + 1)) { i += 1 }
                while at(y, j) == 48, digit(at(y, j + 1)) { j += 1 }
                var la = 0, lb = 0
                while digit(at(x, i + la)) { la += 1 }
                while digit(at(y, j + lb)) { lb += 1 }
                if la != lb { return la < lb ? -1 : 1 }
                for k in 0..<la where x[i + k] != y[j + k] { return Int(x[i + k]) - Int(y[j + k]) }
                i += la; j += lb
                continue
            }
            if low(x[i]) != low(y[j]) { return low(x[i]) - low(y[j]) }
            i += 1; j += 1
        }
        return Int(at(x, i)) - Int(at(y, j))
    }

    /// #1347: dch's pk_hcmp: by title (`natCompare`); a tie the newest first, then the name, then the dir.
    static func historyBefore(_ a: DchHistoryRecord, _ b: DchHistoryRecord) -> Bool {
        let c = natCompare(a.title, b.title)
        if c != 0 { return c < 0 }
        if a.lastSeen != b.lastSeen { return a.lastSeen > b.lastSeen }
        return (a.key.name, a.key.dir) < (b.key.name, b.key.dir)
    }

    /// #605: the History tab's rows: every pinned record (never capped), then
    /// unpinned ones up to `historyCap` minus the pinned count, the newest of them (`history` is newest first).
    /// #1347: then each part A to Z by title, as dch's picker does: it caps the newest first, sorts after.
    /// #743: one row per name in a dir, its newest record (`newestPerName`).
    /// #1364: none for a name live in its socket dir (`live`, the live sessions' keys): a cold start under the name
    /// moved its record aside with its pin, and the live row already shows the session. It comes back when that ends.
    static func cappedHistory(_ history: [DchHistoryRecord], live: Set<AgentSessionKey> = []) -> [DchHistoryRecord] {
        let rows = newestPerName(history).filter { !live.contains($0.key) }
        let pinned = rows.filter(\.pinned)
        let rest = rows.filter { !$0.pinned }.prefix(max(0, historyCap - pinned.count))
        return pinned.sorted(by: historyBefore) + rest.sorted(by: historyBefore)
    }

    /// #2422: the sidebar's History filter: `query` (folded) is in the record's shown title, its dch name, its folder (the
    /// record's cwd or its agent's) or `host` (a remote record's; nil for a local one), case and diacritics ignored.
    /// An empty query matches every record.
    static func historyMatches(_ r: DchHistoryRecord, host: String?, query: String) -> Bool {
        func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let q = fold(query)
        guard !q.isEmpty else { return true }
        return [r.title, r.name, r.cwd, r.agent?.cwd ?? "", host ?? ""].contains { fold($0).contains(q) }
    }

    /// #743: a cold start under a name (`dch <name>` by hand, never --revive) moves the
    /// name's record aside and copies its pin, so one name can have several records:
    /// the row is the newest (`history` is newest first), the others fold into it.
    /// A name in another socket dir is another session (its own records, its own --revive).
    static func newestPerName(_ history: [DchHistoryRecord]) -> [DchHistoryRecord] {
        var seen = Set<AgentSessionKey>()
        return history.filter { seen.insert($0.key).inserted }
    }

    /// #743: the records a row folds in: its name's others in its dir, newest first.
    static func older(_ r: DchHistoryRecord, in history: [DchHistoryRecord]) -> [DchHistoryRecord] {
        history.filter { $0.key == r.key && $0.id != r.id }
    }

    /// #743: what a row's pin, unpin or X passes: every record it folds, as dch's pin
    /// follows the name. 1.28.1 (`exact`): each `<file>.json`. Below it the bare name,
    /// which matches them all, while the name's own record is among them; else (it is
    /// live, or gone) each aside file. `forget`: the unpinned ones (dch refuses a pinned one).
    /// #1340: `taken`, the dir's live and recorded names: recordArg's plain target where `<file>.json` is one of them.
    /// shortcut: that plain name of the name's own record matches every record of the name, so an X there also
    /// reaches an older pinned one (dch refuses it, a "pinned" line); exact dch has no other one-record argument.
    static func editTargets(_ r: DchHistoryRecord, older: [DchHistoryRecord], exact: Bool, forget: Bool,
                            taken: Set<String>) -> [String] {
        let all = [r] + older
        if !exact, all.contains(where: { !$0.isAside }) { return [r.name] }
        // #1069 (QA r1278 R1340-s1): the own record's plain name already reaches every record of the name; listed
        // again, the older files answer not_found (or the pinned one "pinned") and read as this row's failure.
        if !r.isAside, !r.file.isEmpty, r.recordArg(exact: exact, taken: taken) == r.name { return [r.name] }
        return (forget ? all.filter { !$0.pinned } : all).map { $0.recordArg(exact: exact, taken: taken) }
    }

    static func parseHistory(_ data: Data, dir: String) -> [DchHistoryRecord] {
        guard let rows = JSONDepth.object(data) as? [[String: Any]] else { return [] }
        func num(_ v: Any?) -> TimeInterval { (v as? NSNumber)?.doubleValue ?? 0 }
        func strings(_ v: Any?) -> [String] { (v as? [Any])?.compactMap { $0 as? String } ?? [] }
        return rows.compactMap { o in
            guard let name = o["name"] as? String, !name.isEmpty else { return nil }
            let a = o["agent"] as? [String: Any], c = o["codex"] as? [String: Any]
            return DchHistoryRecord(
                key: AgentSessionKey(dir: dir, name: name), alias: o["alias"] as? String ?? "",
                cwd: o["cwd"] as? String ?? "", argv: strings(o["argv"]), started: num(o["started"]),
                updated: num(o["updated"]), ended: num(o["ended"]), end: o["end"] as? String ?? "",
                agent: a.map {
                    .init(kind: $0["kind"] as? String ?? "", sessionID: $0["session_id"] as? String ?? "",
                          name: $0["name"] as? String ?? "", cwd: $0["cwd"] as? String ?? "", launch: strings($0["launch"]),
                          configDir: $0["config_dir"] as? String ?? "")
                }, pinned: o["pinned"] as? Bool ?? false, file: o["file"] as? String ?? "",
                codex: (c?["thread_id"] as? String).flatMap { $0.isEmpty ? nil : DchHistoryRecord.Codex(threadID: $0, home: c?["home"] as? String ?? "") })
        }
    }

    /// Every dir's records, newest first (dch's array is not in end order: a
    /// vanished record has ended 0). `run` is bound to the control binary.
    static func history(dirs: [String], run: Runner) -> [DchHistoryRecord] {
        newestFirst(dirs.flatMap { parseHistory(run(["--history", "--json"], listEnv(dir: $0)) ?? Data(), dir: $0) })
    }

    /// History's order (#2495: a dch shim's `history` too): last seen first, then name, dir and file.
    static func newestFirst(_ records: [DchHistoryRecord]) -> [DchHistoryRecord] {
        records.sorted { $0.lastSeen != $1.lastSeen ? $0.lastSeen > $1.lastSeen : ($0.name, $0.key.dir, $0.file) < ($1.name, $1.key.dir, $1.file) }
    }

    /// #585: the end in neutral words; nothing the user did on purpose reads as
    /// a crash. "closed" (dch -k), "stopped", "exited" / "exited (N)", "ended
    /// (signal N)" for TERM, HUP and INT (also logout and reboot), "crashed
    /// (signal N)" for any other signal, "vanished" ("" too); else as dch wrote it.
    /// #839: dch 1.40.1's "signal N from <pid>[ <cmd>]" reads as "signal N" plus
    /// " from <the sender's whole command>" (#937: cleaned by senderCommand, cut to 48 characters
    /// and an ellipsis by displayCommand); the pid is never shown.
    static func endLabel(_ end: String) -> String {
        if let s = signalSender(end) { return endLabel(s.end) + (s.command.map { " from " + displayCommand($0) } ?? "") }
        switch end {
        case "", "vanished": return "vanished"
        case "killed": return "closed"
        case "exit 0": return "exited"
        case "signal 15", "signal 1", "signal 2": return "ended (\(end))"
        default:
            // outside text: unseen scalars dropped and cut (OutsideText.shown), the fixed words above untouched
            if end.hasPrefix("signal ") { return "crashed (\(OutsideText.shown(end, max: 40)))" }
            if end.hasPrefix("exit ") { return "exited (\(OutsideText.shown(String(end.dropFirst(5)), max: 40)))" }
            return OutsideText.shown(end, max: 60)
        }
    }

    /// #839: dch 1.40.1's "signal N from <pid>[ <cmd>]" as its old "signal N" and the
    /// basename of the cmd's program (nil with no cmd); nil for any other end.
    /// #937: `command` is the whole sender command (dch joins argv with spaces, so a path with a space
    /// cannot be split), cleaned by senderCommand; `from` stays the old first word's basename (the phone's end_from).
    static func signalSender(_ end: String) -> (end: String, from: String?, command: String?)? {
        let p = end.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: false)
        guard p.count >= 4, p[0] == "signal", Int(p[1]) != nil, p[2] == "from", Int(p[3]) != nil else { return nil }
        let program = p.count == 5 ? p[4].split(separator: " ").first.map { (String($0) as NSString).lastPathComponent } : nil
        return ("signal " + p[1], program, p.count == 5 ? senderCommand(p[4]) : nil)
    }

    /// #937: the sender command as outside data: hidden and control characters dropped (AgentPrompt.isHidden),
    /// blank runs folded to one, at most 120 Unicode scalars (dch's own 120-byte cap), cut between characters
    /// (#1332 N937-a: piled combining marks are bounded too); nil when nothing is left.
    static func senderCommand(_ raw: Substring) -> String? {
        var kept = String.UnicodeScalarView()
        for u in raw.unicodeScalars where !AgentPrompt.isHidden(u) { kept.append(u) }
        let one = String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var scalars = 0   // whole characters while their scalars still fit in 120; one longer character alone is dropped
        let cut = String(one.prefix { scalars += $0.unicodeScalars.count; return scalars <= 120 }).trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? nil : cut
    }

    /// #937: the label's share of the command: 48 grapheme clusters, then an ellipsis (display only).
    static func displayCommand(_ c: String) -> String { c.count > 48 ? String(c.prefix(48)) + "\u{2026}" : c }

    /// #585: dch's own `--revive --all` rule (rv_all_takes, dch 1.24.1): an
    /// abnormal end (not exit 0, killed or stopped; vanished counts), last seen
    /// within 3 days, after running at least 5 minutes (last seen minus started).
    /// #992 R950-1: dch refuses the name it starts (do_spawn_verb on h->as, dch.c:10855 at v1.76.0): `live`, the
    /// record's dir's live names, sends a live name to `<name>-N` (dch.c:11336-11350), which is never id-shaped.
    static func reviveAllTakes(_ r: DchHistoryRecord, now: TimeInterval, live: Set<String> = []) -> Bool {
        let refused = refusedName(r.name)   // #950: dch fails such a record on every run, so it is no work to offer
        return !endedOnPurpose.contains(r.end) && r.lastSeen >= now - 3 * 86400 && r.lastSeen - r.started >= 5 * 60
            && (refused == nil || refused == .idShaped && live.contains { $0.lowercased() == r.name.lowercased() })
    }

    /// #950: why dch starts no session of this name (refuse_id_name, dch.c:2124-2135 at v1.65.0): its first
    /// byte is '-', or it is shaped like a session id ("m" + 16 hex digits, any case, trimmed: xr_label_id_shaped,
    /// xray.c:1126-1142). One linear pass over the bytes, no index.
    enum NameRefusal { case dash, idShaped }
    static func refusedName(_ name: String) -> NameRefusal? {
        if !passable(name) { return .dash }
        return DchControlOps.idShaped(name) ? .idShaped : nil
    }

    static let endedOnPurpose = ["exit 0", "killed", "stopped"]

    /// #719 (QA #533 F1): the records `--revive --all` takes, by id. `held` nil (control
    /// dch below 1.28.2): reviveAllTakes alone. Else dch's do_revive_verb: per dir, newest
    /// first (`history` is), a record whose Claude id is held is skipped (live_sid,
    /// dup_sid). `held` starts as the live sessions' Claude ids and gains each taken
    /// record's; with `endedHolds` (1.28.3) also the id of a record that ended on purpose.
    /// #992 R950-1: `live`, the live sessions' keys (reviveAllTakes reads its dir's names).
    static func reviveAllTaken(_ history: [DchHistoryRecord], now: TimeInterval, held: Set<String>?,
                               endedHolds: Bool, live: Set<AgentSessionKey> = []) -> Set<AgentSessionKey> {
        func names(_ dir: String) -> Set<String> { Set(live.filter { $0.dir == dir }.map(\.name)) }
        guard let held else { return Set(history.filter { reviveAllTakes($0, now: now, live: names($0.key.dir)) }.map(\.id)) }
        var taken = Set<AgentSessionKey>()
        for dir in Set(history.map(\.key.dir)) {
            var ids = held
            let liveNames = names(dir)
            for r in history where r.key.dir == dir {
                let sid = r.agent?.sessionID ?? ""
                guard reviveAllTakes(r, now: now, live: liveNames) else {
                    if endedHolds, endedOnPurpose.contains(r.end), !sid.isEmpty { ids.insert(sid) }
                    continue
                }
                if sid.isEmpty || ids.insert(sid).inserted { taken.insert(r.id) }
            }
        }
        return taken
    }

    /// `--revive <name>`; a name live now goes to `--as` the first free
    /// `<name>-2`, `-3`, … — free of live sessions and of other records in the dir
    /// (dch would overwrite that record). #669: `noMessage` adds `--no-message`.
    /// #714: an aside record by its file; it comes back under its name (or `--as`).
    /// #719: `exact` (dch 1.28.2): `<file>.json`, this one record file.
    static func reviveArgs(_ r: DchHistoryRecord, live: Set<String>, records: Set<String>,
                           noMessage: Bool = false, exact: Bool = false, launch: ClaudeLaunch = ClaudeLaunch()) -> [String]? {
        // #1320 (QA #535 INFO a): recordArg's plain target when `<file>.json` is another session's name.
        let tail = (noMessage ? ["--no-message"] : []) + ["--json"] + launch.args, arg = r.recordArg(exact: exact, taken: live.union(records))
        guard let new = reviveAs(r, live: live, records: records) else { return named("--revive", [arg], tail) }
        return named("--revive", [arg], ["--as", new] + tail)
    }

    /// reviveArgs's `--as` name, nil when the name is free. #1311: the Resume's runner job holds it busy too.
    static func reviveAs(_ r: DchHistoryRecord, live: Set<String>, records: Set<String>) -> String? {
        // QA #713 INFO-2: dch folds case, as freeName does: a live "Proj" holds a record "proj"'s name.
        live.contains(where: { $0.lowercased() == r.name.lowercased() }) ? freeName(r.name, taken: live.union(records)) : nil
    }

    /// #627: dch takes a session name that starts with '-' and its argv has no
    /// "--", so a record named "--all" makes `--forget <name>` `--forget --all`.
    /// #878 (QA #727 INFO-4): the first byte, as dch's name[0] == '-': hasPrefix compares whole
    /// Characters, and "-" with a combining mark after it is not "-".
    static func passable(_ name: String) -> Bool { name.utf8.first != 0x2d }

    /// Every verb that names sessions builds its argv here: `verb names… rest`,
    /// nil (nothing runs) when any name is not `passable`.
    static func named(_ verb: String, _ names: [String], _ rest: [String] = ["--json"]) -> [String]? {
        names.allSatisfy(passable) ? [verb] + names + rest : nil
    }

    /// Resume interrupted. dch skips stopped, killed and exit 0 records itself.
    static let reviveAllArgs = ["--revive", "--all", "--json"]
    /// #669: the same without the resume message.
    static let reviveAllNoMessageArgs = ["--revive", "--all", "--no-message", "--json"]

    /// #2495: a control the dch shim's `info` does not list (or a dch-only form: a record file, `--all`), as its gate says it.
    static let shimRefusal = "not offered by the dch shim"

    /// #2510: the note under the menus when the base gate (revive) refuses. Under a dch shim Kill, New session and Message
    /// follow their own verbs, so it names the revive family only; without a shim it reads "Controls <why>" as before.
    /// #2512: under a shim Restart and Stop follow restart and stop too, so it names only those off ("Resume <why>",
    /// "Resume and Stop <why>", ..., "Resume, Restart and Stop <why>").
    static func controlsNote(_ why: String, shim: Bool, restartOn: Bool, stopOn: Bool) -> String {
        guard shim else { return "Controls \(why)" }
        switch (restartOn, stopOn) {
        case (true, true): return "Resume \(why)"
        case (true, false): return "Resume and Stop \(why)"
        case (false, true): return "Resume and Restart \(why)"
        case (false, false): return "Resume, Restart and Stop \(why)"
        }
    }

    /// `name` when free, else the first free `<name>-2`, `-3`, ….
    /// #847: compared case-folded: on a case-insensitive APFS "Proj" and "proj" share one socket path.
    static func freeName(_ name: String, taken: Set<String>) -> String {
        let folded = Set(taken.map { $0.lowercased() })
        func free(_ n: String) -> Bool { !folded.contains(n.lowercased()) }
        return free(name) ? name : (2...).lazy.map { "\(name)-\($0)" }.first { free($0) }!
    }

    // MARK: - Rename (#829 G4)

    static let renameLabel = "Rename…"
    /// The longest alias the window sends: 120 characters, and (QA #693 INFO-2) never more than the 599
    /// bytes dch keeps (write_alias, dch.c:2051 at v1.46.1), which it cuts on a code point and can split
    /// a character. Cut here on a character, dch stores what was sent and Return does not run it again.
    static let renameMax = 120
    static let renameMaxBytes = 599
    static let renameBusyText = "Rename not run: another job is running"

    static func renameHelp(_ name: String) -> String { "Display name only; the dch session name stays \(name)" }

    /// The field's text as dch -m gets it: tabs and newlines become spaces (dch does it too),
    /// trimmed, at most `renameMax` characters and `renameMaxBytes` UTF-8 bytes, whole characters only.
    static func renameText(_ alias: String) -> String {
        let flat = String(alias.map { $0 == "\t" || $0.isNewline ? " " : $0 })
        var bytes = 0
        let cut = flat.trimmingCharacters(in: .whitespaces).prefix(renameMax).prefix {
            bytes += $0.utf8.count
            return bytes <= renameMaxBytes
        }
        return String(cut).trimmingCharacters(in: .whitespaces)
    }

    /// `-m <name> <alias>`: two argv elements taken verbatim by dch, so any name works (no
    /// passable check); "" clears the alias. nil: the text is the alias already, nothing runs.
    static func renameArgs(_ name: String, _ alias: String, current: String) -> [String]? {
        let text = renameText(alias)
        return text == current ? nil : ["-m", name, text]
    }

    /// QA #693 INFO-3: an alias a rename set over the one it replaced. #2694: SessionOverlays' (ProsperDCH, the feed's).
    typealias SentAlias = SessionOverlays.SentAlias

    /// #2694: SessionOverlays.overlaySent (ProsperDCH), which the feed applies.
    static func overlaySent(_ sessions: [AgentSession], _ sent: [AgentSessionKey: SentAlias])
        -> (sessions: [AgentSession], sent: [AgentSessionKey: SentAlias]) {
        SessionOverlays.overlaySent(sessions, sent)
    }

    /// DchConnection.setAlias's copy: nil when it worked, else "Couldn't rename <name>: <dch's first line>".
    static func renameFailure(_ r: DchActionResult, name: String) -> String? {
        guard r.status != 0 || r.stopped else { return nil }
        let line = r.text.first.map { String($0.prefix(120)) }
        let shown = name.count > 64 ? String(name.prefix(64)) + "…" : name
        return "Couldn't rename \(shown): \(line ?? (r.status < 0 ? "dch could not be run" : "dch exited \(r.status)"))"
    }

    // MARK: - Session groups (#2062)

    /// #2062 (#2059 contract): dch 1.196.0 takes `--group-set` and lists `group`/`group_manual`.
    static let groupSetMinimum = [1, 196, 0]
    /// #2085: from dch 1.202.0 `--host H --spawn --group` forwards the group over ctl (an older host answers exit 6).
    static let groupRemoteMinimum = [1, 202, 0]
    static let moveToGroupLabel = "Move to group"
    static let automaticGroupLabel = "Automatic (by name)"
    static let newGroupLabel = "New group\u{2026}"
    static let groupSetBusyText = "Move not run: another job is running"
    static let groupsFullText = "New group (all \(SessionGroup.maxCount) groups in use)"
    static let groupTabsOffText = "New group (turn on Group tabs in Settings)"
    static let dashNameText = "A name can't start with \"-\""

    /// `--group-set <name> <group>|--auto --json`; nil `group` is --auto. nil (nothing runs) for a name dch would read as a flag.
    /// r3: a group dch would read as a flag is nil too ("--auto" would be Automatic).
    static func groupSetArgs(_ name: String, _ group: String?) -> [String]? {
        guard group.map(passable) != false else { return nil }
        return named("--group-set", [name], [group ?? "--auto", "--json"])
    }

    static let noGroupText = "That group no longer exists", groupSetFailedPrefix = "Couldn't move to the group: "
    static let manualNoGroupText = "That group needs a newer dch (manual groups)"
    static func isGroupSetFailure(_ t: String) -> Bool {
        [noGroupText, manualNoGroupText, "That session is no longer running", "Couldn't save the group: dch could not write it"].contains(t)
            || t.hasPrefix(groupSetFailedPrefix)
    }

    /// nil when dch said ok; else the row's line: dch's reason in words, or how the call ended. Never retried.
    /// r3: `manual`, the target is a manual-only group: no_group there means a dch before #721 (it skips that line).
    static func groupSetFailure(_ r: DchActionResult, manual: Bool = false) -> String? {
        let last = r.json.last { $0.isFinal }
        if last?.result == "ok", r.status == 0 { return nil }
        switch last?.reason {
        case "no_group": return manual ? manualNoGroupText : noGroupText
        case "no_session": return "That session is no longer running"
        case "io_error": return "Couldn't save the group: dch could not write it"
        default: return groupSetFailedPrefix + (r.stopped ? "dch timed out" : r.status < 0 ? "dch could not be run" : "dch exited \(r.status)")
        }
    }

    /// #2105: a move shown before dch's list says it. #2694: SessionOverlays' (ProsperDCH, the feed's).
    typealias MovedGroup = SessionOverlays.MovedGroup

    /// #2694: SessionOverlays.overlayMoved (ProsperDCH), which the feed applies.
    static func overlayMoved(_ sessions: [AgentSession], _ moved: [AgentSessionKey: MovedGroup])
        -> (sessions: [AgentSession], moved: [AgentSessionKey: MovedGroup]) {
        SessionOverlays.overlayMoved(sessions, moved)
    }

    /// #2694: SessionOverlays.placed (ProsperDCH).
    static func placed(_ s: AgentSession, _ at: (group: String?, manual: String?)) -> AgentSession {
        SessionOverlays.placed(s, at)
    }

    // MARK: - Restart (#579)

    static let restartingText = "Restarting…"
    /// #829: a row's Restart or Stop a busy row refused (the island's was silent; the window says so), worded like killBusyText (QA #665 INFO-2).
    static let restartBusyText = "Restart not run: another job is running"
    static let stopBusyText = "Stop not run: another job is running"
    static let restartAllRunningText = "Restarting stale agents…"
    static let restartLabel = "Restart agent"
    static let restartAllLabel = "Restart stale agents"
    static let restartAllQuestion = "Restart stale agents? Each pauses for up to minutes."
    /// #700: the "⋯" menu's forced Restart all: every agent, current and busy ones too.
    static let restartAllForceLabel = "Restart all agents (force)"
    static let restartAllForceQuestion = "Restart every agent, busy ones too? Each pauses for up to minutes."
    static let restartAllForceRunningText = "Restarting all agents…"
    /// #2060: a group header's Restart question: the group and its count ("Restart stale agents in 4 sessions in Sidekicks?").
    static func restartGroupQuestion(_ n: Int, group: String, force: Bool, onThisMac: Bool = false) -> String {
        "Restart \(force ? "every agent, busy ones too," : "stale agents") in \(n) session\(n == 1 ? "" : "s")\(onThisMac ? " on this Mac" : "") in \(group)? Each pauses for up to minutes."
    }

    /// An explicit row click: `-f`, so a current agent restarts too.
    /// #2060: `force` false (a group's Restart stale agents): only the session's stale agents restart.
    /// #2786: `launch`, ctl's model and effort, last.
    static func restartArgs(_ name: String, force: Bool = true, launch: ClaudeLaunch = ClaudeLaunch()) -> [String]? {
        named("--restart", [name], ["--include-agents"] + (force ? ["-f"] : []) + ["--json"] + launch.args)
    }
    /// No `-f`: only stale agents restart.
    static let restartAllArgs = ["--restart", "--all", "--include-agents", "--json"]
    /// #700: `-f`: current agents restart too.
    static let restartAllForceArgs = ["--restart", "--all", "--include-agents", "-f", "--json"]

    /// #2378: masters only, never `--include-agents` or `-f`: dch re-execs the named master onto the binary that runs
    /// this (the bundled one) and leaves its agents running. Always by name (#2379: never `--all`, which also moves newer masters down).
    static func followArgs(_ name: String) -> [String]? { named("--restart", [name], ["--json"]) }

    /// #2378: the binary masters move onto. The rule is the version (never below the dch Prosper ships), not the path:
    /// the control dch (the bundled one first since #2505, so a tie is the bundled one) when it is at least the bundled
    /// one; else the bundled one. No bundled dch: nil (nothing to follow).
    static func followTarget(control: DchCommand.Binary?, bundled: DchCommand.Binary?) -> DchCommand.Binary? {
        guard let bundled else { return nil }
        if let control, DchCommand.isAtLeast(control.version, bundled.version) { return control }
        return bundled
    }

    /// #2378: the restarts that move local masters older than `bundled` onto it, one by name per stale row. Remote rows
    /// ("@host" dirs) are never touched; a master at or above `bundled` is never restarted (no downgrade); a row with no
    /// known version (#2379: "" when the list could not say) is never stale; each job carries its row's version as `from` (#2386, for the follow log); a row in `tried` at this version is not tried again.
    static func followJobs(_ sessions: [AgentSession], bundled: [Int], tried: [AgentSessionKey: [Int]])
        -> [(dir: String, names: [String], args: [String], from: String)] {
        guard DchCommand.isAtLeast(bundled, restartMinimum) else { return [] }
        let local = sessions.filter { !$0.key.dir.hasPrefix("@") }
        var jobs: [(dir: String, names: [String], args: [String], from: String)] = []
        for dir in Set(local.map(\.key.dir)).sorted() {
            for s in local where s.key.dir == dir {
                let v = DchCommand.masterVersion(s.version)
                guard !v.isEmpty, !DchCommand.isAtLeast(v, bundled), tried[s.key] != bundled,
                      let args = followArgs(s.key.name) else { continue }
                jobs.append((dir, [s.key.name], args, s.version))
            }
        }
        return jobs
    }

    // MARK: - --json results (#580)

    /// A row's verb: its done word and the minutes of its bound.
    enum Verb: String, CaseIterable {
        case restart = "Restart", stop = "Stop", resume = "Resume"
        /// #669: Resume (no message); its results read like Resume's, saying the message was skipped.
        case resumeNoMessage = "Resume (no message)"
        /// #605: a History row's pin toggle and X, and Clear unpinned.
        case pin = "Pin", unpin = "Unpin", remove = "Remove", clear = "Clear"
        /// #584: a row's Message… and Message all (`--say`).
        case message = "Message"

        var done: String {
            switch self {
            case .restart: "Restarted"
            case .stop: "Stopped"
            case .resume: "Resumed"
            case .resumeNoMessage: "Resumed without the message"
            case .pin: "Pinned"
            case .unpin: "Unpinned"
            case .remove: "Removed"
            case .clear: "Cleared"
            case .message: "Sent"
            }
        }
        var minutes: Int {
            Int((self == .restart || self == .stop ? DchActionRunner.restartBound
                 : self == .message ? DchActionRunner.messageBound : DchActionRunner.bound) / 60)
        }
    }

    /// One output line as a --json object; nil for anything else (stderr's text,
    /// a stray line, an object with neither a phase nor a result).
    static func jsonLine(_ line: String) -> DchJSONLine? {
        guard line.hasPrefix("{"), let o = try? JSONDepth.decode(DchJSONLine.self, from: Data(line.utf8)),
              o.phase != nil || o.result != nil else { return nil }
        return o
    }

    /// A phase as a row's running text: "Preparing…" (#2802: dch waits on a new claude binary's first launch), "Pausing…",
    /// "Queued…" (#2812: dch 1.294.0 holds the paused agent until fewer others relaunch, however long that takes),
    /// "Exiting…", "Relaunching…", "Resuming…", "Starting…", "Ending…"; nil for a result or the master pass.
    /// A "queued" with a suspended holder (dch 1.296.0) says so: the person has to act on that one. dch prints no line
    /// when it is continued, so the text says "was".
    static func phaseText(_ o: DchJSONLine) -> String? {
        guard o.isPhase, let p = o.phase, phaseWords.contains(p) else { return nil }
        if p == queuedPhase, o.holderSuspended { return queuedSuspendedText }
        return p.prefix(1).uppercased() + p.dropFirst() + "…"
    }

    static let phaseWords = ["preparing", "pausing", queuedPhase, "exiting", "relaunching", "resuming", "starting", "ending"]

    /// #2812: dch's phase of a paused agent that waits its turn; DchActionRunner's limits read it too.
    static let queuedPhase = "queued"
    static let queuedSuspendedText = "Queued, a restart ahead was suspended\u{2026}"

    /// The texts a row shows while a job runs; a dir job clears any left when it ends.
    static var runningTexts: Set<String> {
        Set(phaseWords.map { $0.prefix(1).uppercased() + $0.dropFirst() + "\u{2026}" }
            + [restartingText, stoppingText, resumingText, sendingText, firstSendingText, queuedSuspendedText])
    }

    /// #847 D2.1: a new session's row while the controller types its first message (the window's composer locks).
    static let firstSendingText = "Sending first message\u{2026}"

    /// A result as its row's text: a short word for ok, else dch's detail
    /// without a leading "<name>: ".
    static func finalText(_ o: DchJSONLine, _ verb: Verb) -> String {
        if o.result == "ok" {
            guard verb == .resume || verb == .resumeNoMessage else { return verb.done }
            if verb == .resume, o.reason == "no_screen" { return "Resumed (resume message not typed)" }   // dch-lite
            // #1990: dch 1.173.0 revived the session but not its Codex: its own words and by-hand command follow.
            let codex = o.detail.flatMap { d in d.range(of: "; codex NOT resumed").map { String(d[$0.lowerBound...]) } } ?? ""
            if let a = o.revivedAs, !a.isEmpty, a != o.name {
                return "Resumed as \(a)" + (verb == .resume ? "" : " without the message") + codex
            }
            return verb.done + codex
        }
        if o.reason == "pinned" { return pinnedRefusal }   // QA #489 I5: never dch's -f hint
        if let w = reasonWords(o, verb) { return w }
        let detail = o.detail ?? ""
        let d = detail.hasPrefix(o.name + ": ") ? String(detail.dropFirst(o.name.count + 2)) : detail
        return d.isEmpty ? "\(verb.rawValue) \(o.result ?? "failed") (\(o.reason ?? ""))" : d
    }

    /// #714: dch 1.28.0's new revive and stop reasons in words; nil: dch's detail.
    /// not_utf8 names the Claude id (#1995: the Codex thread for a Codex record) in a short line (dch's runs long and ends with
    /// it). An interruption keeps dch's detail (it says which step), plus the id
    /// when the detail lacks it, as dch's own text line does.
    static func reasonWords(_ o: DchJSONLine, _ verb: Verb) -> String? {
        let sid = o.sessionID ?? "", resume = verb == .resume || verb == .resumeNoMessage
        switch o.reason {
        case "not_utf8" where resume:
            return "Not resumed: its record has bytes that are not UTF-8" + (sid.isEmpty ? "" : "; \(o.agent == "codex" ? "codex resume" : "claude --resume") \(sid)")
        case "live" where resume:
            return "Not resumed: \(o.revivedAs.flatMap { $0.isEmpty ? nil : $0 } ?? o.name) is running"
        case "live_sid", "dup_sid":
            // #719: dch 1.28.2 never runs two Claudes on one conversation. Its detail
            // says where the id is; "skipped — " and "(record <file>)" go.
            var d = o.detail ?? ""
            if d.hasPrefix("skipped — ") { d.removeFirst(10) }
            if let file = recordFile(o) { d = String(d.dropLast(file.count + 10)) }
            if d.isEmpty { d = o.reason == "live_sid" ? "its Claude already runs" : "a newer record holds its Claude" }
            return (o.result == "skipped" ? "Skipped: " : "Not resumed: ") + d
        case "ambiguous":
            return (resume ? "Not resumed: " : "\(verb.rawValue) failed: ") + ambiguousText
        case _ where resumedUnsent(o, verb):
            // #854: dch 1.46 revived it; only the resume message failed. #886: any message step under "running" true.
            let a = o.revivedAs.flatMap { $0.isEmpty || $0 == o.name ? nil : $0 }
            return (a.map { "Resumed as \($0)" } ?? "Resumed") + (messageLeft(o)
                ? "; the resume message may still be in Claude's input, not sent" : "; the resume message wasn't sent")
        case "not_started" where nameRefusal(o, verb) != nil:
            return nameRefusal(o, verb) == .dash ? dashRefusedText : idShapedRefusedText
        case _ where o.isFinal && o.result == "failed" && resume && o.running == false && messageReasons.contains(o.reason ?? ""):
            // #950 (QA 816): dch's detail says "claude resumed" here, but with running false its agent does not
            // run and the tally counts a failure: the row says the same.
            return "Not resumed: its Claude is not running; the resume message wasn't sent"
        case "claude_exited" where o.isFinal && o.result == "failed" && resume && o.running == false:
            // #2812: dch 1.294.0's detail says "claude resumed" here too (dch.c:19255 at v1.294.0), as #950's.
            return "Not resumed: its Claude exited before the resume message"
        case "not_foreground":
            return notInFrontText
        case "claude_unreadable":
            return "Not stopped: its Claude session record can't be read; left running"
        case "signal" where o.result == "interrupted":
            let d = o.detail ?? "", bare = d.hasPrefix(o.name + ": ") ? String(d.dropFirst(o.name.count + 2)) : d
            // #1993: dch 1.177.0 names a Codex agent; its by-hand resume is codex's. Codex's detail ends with its own note.
            let id = sid.isEmpty || d.contains(sid) ? "" : o.agent == "codex" ? " (codex resume \(sid))" : " (claude --resume \(sid))"
            return (bare.isEmpty ? "\(verb.rawValue) interrupted" : bare) + id
        default:
            return nil
        }
    }

    /// #719: dch 1.28.2's "ambiguous": the `<file>.json` argument is another session's name.
    static let ambiguousText = "another session's name matches its record file"

    /// #719 L-1: dch 1.28.2's skip detail ends "(record <file>)"; that file, else nil.
    /// #1320 (QA #535 INFO b): the file is the record's (rv_say's `name`): itself or `<name>.<ended>`, and either can
    /// hold " (record ": the shortest tail that is one of those, else the last " (record " as before.
    /// shortcut: a long name's hashed file (canon_name) takes the fallback; match it if such a name ever holds the tag.
    static func recordFile(_ o: DchJSONLine) -> String? {
        guard let d = o.detail, d.hasSuffix(")") else { return nil }
        var tails: [String] = [], end = d.endIndex
        while let r = d.range(of: " (record ", options: .backwards, range: d.startIndex..<end) {
            tails.append(String(d[r.upperBound...].dropLast()))
            end = r.lowerBound
        }
        let file = tails.first { $0 == o.name || $0.hasPrefix(o.name + ".") } ?? tails.first
        return file?.isEmpty == false ? file : nil
    }

    /// #719: dch's (and our) by-hand `claude --resume <id>` under the record's own
    /// CLAUDE_CONFIG_DIR, when its agent has one.
    static func byHand(_ text: String, _ r: DchHistoryRecord?) -> String {
        guard let a = r?.agent, !a.configDir.isEmpty, !a.sessionID.isEmpty else { return text }
        let hint = "claude --resume \(a.sessionID)"
        return text.replacingOccurrences(of: hint, with: "CLAUDE_CONFIG_DIR=\(shellQuoted(a.configDir)) \(hint)")
    }

    /// "failed: <last dch: line>", else "failed (exit N)".
    static func failedText(_ r: DchActionResult) -> String {
        r.dchLine.map { "failed: \($0)" } ?? "failed (exit \(r.status))"
    }

    /// #2813: the one text of a job the runner cancelled (`r.stopped`): the limit that ended it, then `counts`, if any.
    /// `minutes`: the verb's silence limit, for a result that carries no cause.
    static func cancelledText(_ what: String, _ r: DchActionResult, minutes: Int, counts: String = "") -> String {
        let why = switch r.cancelledBy {
        case .silence(let s): ": no answer in \(Int(s / 60))m"
        case .ceiling(let s): " after \(Int(s / 3600)) h"
        case .asked: ""
        case nil: ": no answer in \(minutes)m"
        }
        return "\(what) cancelled\(why)" + (counts.isEmpty ? "" : ": \(counts)")
    }

    /// `name`'s last result (for --restart the agent's, else the master pass's). #2813: a cancelled job's counts only when
    /// it ended the session's part: not `wasInterrupted`, and no master pass that went well, as the agent's comes after it.
    static func lastResult(_ r: DchActionResult, _ name: String, _ verb: Verb) -> DchJSONLine? {
        let last = r.json.last { $0.name == name && ($0.isFinal || $0.isMaster) }
        guard r.stopped, let o = last else { return last }
        return wasInterrupted(o, verb) || (o.isMaster && !o.failed) ? nil : o
    }

    /// #2813: the job's SIGTERM cut this session short: result "interrupted", or a revive's "failed" with that reason,
    /// unless its Claude is back and only the resume message was cut.
    static func wasInterrupted(_ o: DchJSONLine, _ verb: Verb) -> Bool {
        o.result == "interrupted" || (o.failed && o.reason == "interrupted" && !resumedUnsent(o, verb))
    }

    /// #2813: a cancelled job's results without the sessions its SIGTERM interrupted: they did not fail.
    static func withoutInterrupted(_ r: DchActionResult, _ verb: Verb) -> DchActionResult {
        guard r.stopped else { return r }
        var r = r
        r.json.removeAll { wasInterrupted($0, verb) }
        return r
    }

    /// A one-row job's text: its last result for `name` (for --restart the
    /// agent's, else the master pass's), else the exit.
    /// QA #453 L2: a failed master pass reads dch's "dch: " line (its detail only points at stderr).
    /// QA #453 L3: a Resume that did not start reads its exec line, "dch: <as>: …", as spawnText does.
    /// #584: a Message with no line for its name failed, whatever the exit.
    /// #2813: a cancelled job's row reads the result dch gave before its exit; none, or an interrupted one: cancelled.
    static func rowText(_ r: DchActionResult, name: String, _ verb: Verb) -> String {
        // #991 (QA #579 INFO-3): a Kill ended the session while the job ran: it reads killed, as the row does.
        if killedHere(r, name) { return killedText }
        if let f = lastResult(r, name, verb) {
            let started = f.revivedAs.flatMap { $0.isEmpty ? nil : $0 } ?? f.name
            let exec = f.isFinal && f.reason == "not_started" && nameRefusal(f, verb) == nil
                ? r.text.last { $0.hasPrefix("dch: \(started): ") } : nil
            return (f.isMaster && f.failed ? r.dchLine : exec).map { "\(verb.rawValue) failed: \($0)" } ?? finalText(f, verb)
        }
        if r.stopped { return cancelledText(verb.rawValue, r, minutes: verb.minutes) }
        return r.status == 0 && verb != .message ? verb.done : "\(verb.rawValue) \(failedText(r))"
    }

    /// #991: a Kill that worked ended `name` while `r`'s job ran (`r.killed`), and dch's last word on it is no ok.
    static func killedHere(_ r: DchActionResult, _ name: String) -> Bool {
        r.killed.contains(name) && r.json.last(where: { $0.name == name && $0.isFinal })?.result != "ok"
    }

    /// Restart all's one line: the masters moved to this dch, the agents
    /// restarted, failed, waiting on a question (#2802: `needsInput`) and skipped (not_claude and current are no skip), else
    /// "all agents current". A non-zero exit no result explains reads as failed.
    /// #2813: a cancelled one says so, then the counts of the results that arrived (interrupted sessions left out).
    static func restartAllSummary(_ r: DchActionResult) -> String {
        let cut = cutByKill(r), killed = cut.killed, r = withoutInterrupted(cut.rest, .restart)   // #750 (QA #576 INFO-3)
        let masters = r.json.filter(\.isMaster), agents = r.json.filter(\.isFinal), all = masters + agents
        let moved = masters.filter { $0.result == "ok" }
        let restarted = agents.filter { $0.result == "ok" }.count
        let asks = agents.filter { needsInput($0, .restart) }.count
        let failed = all.filter { $0.failed && !needsInput($0, .restart) }.count
        let skipped = all.filter { $0.result == "skipped" && !needsInput($0, .restart) && !["not_claude", "current"].contains($0.reason ?? "") }.count
        let other = r.status != 0 && !r.stopped && failed + killed + asks == 0 ? failedText(r) : nil
        guard r.stopped || !moved.isEmpty || restarted + killed + failed + asks > 0 else {
            if let other { return "Restart all \(other)" }
            return "all agents current" + (skipped > 0 ? " (\(skipped) skipped)" : "")
        }
        let dch = moved.last?.detail.flatMap { $0.isEmpty ? nil : $0 } ?? "restarted"
        let line = [moved.isEmpty ? nil : "\(moved.count) session\(moved.count == 1 ? "" : "s") \(dch)",
                restarted > 0 ? "\(restarted) agent\(restarted == 1 ? "" : "s") restarted" : nil,
                killed > 0 ? "\(killed) ended" : nil, failed > 0 ? "\(failed) failed" : nil,
                asks > 0 ? "\(asks) \(needInput(asks))" : nil, skipped > 0 ? "\(skipped) skipped" : nil, other]
            .compactMap { $0 }.joined(separator: ", ")
        return r.stopped ? cancelledText("Restart all", r, minutes: Verb.restart.minutes, counts: line) : line
    }

    /// #2802: a session dch left alone because a prompt there (a folder trust, a model switch, any dialog) waits for the
    /// person: its result's reason is "prompt", skipped or failed. Never a resume's, where the prompt only kept the
    /// message out (`resumedUnsent`).
    static func needsInput(_ o: DchJSONLine, _ verb: Verb) -> Bool {
        o.isFinal && o.reason == "prompt" && (o.result == "failed" || o.result == "skipped")
            && verb != .resume && verb != .resumeNoMessage
    }
    static func needInput(_ n: Int) -> String { n == 1 ? "needs input" : "need input" }

    /// Resume interrupted's and Stop all's one line: "N resumed|stopped, N failed,
    /// N skipped"; `empty` when dch named no session and exited 0.
    /// #749 (QA #572 INFO-R5): a failed session a Kill ended (`r.killed`) counts as "killed".
    /// #861: a revive whose message was not sent (`resumedUnsent`) counts as resumed, and says so.
    /// #886 (QA #728 INFO-3): right after the resumed count, so it never reads as the failed ones'.
    /// #2813: cancelled: as restartAllSummary; Clear unpinned's names the limit alone.
    static func tally(_ r: DchActionResult, _ verb: Verb, title: String, empty: String) -> String {
        if r.stopped, verb == .clear { return cancelledText(title, r, minutes: verb.minutes) }
        let cut = cutByKill(r), k = cut.killed, r = withoutInterrupted(cut.rest, verb)
        let c = counts(r)
        let asks = r.json.filter { needsInput($0, verb) }, asksFailed = asks.filter(\.failed).count   // #2802
        let other = r.status != 0 && c.failed + k + asks.count == 0 ? failedText(r) : nil
        let unsent = r.json.filter { resumedUnsent($0, verb) }, left = unsent.filter(messageLeft).count
        let messages = { (n: Int) in "\(n) resume message\(n == 1 ? "" : "s")" }
        let notes = ((unsent.count > left ? ["\(messages(unsent.count - left)) not sent"] : [])
            + (left > 0 ? ["\(messages(left)) may still be in Claude's input, not sent"] : [])).joined(separator: "; ")
        let dashed = r.json.filter { dashRefused($0, verb) }.count
        let idShaped = r.json.filter { nameRefusal($0, verb) == .idShaped }.count
        let parts = [(c.ok + unsent.count, verb.done.lowercased() + (notes.isEmpty ? "" : " (\(notes))")), (k, "ended"),
                     (c.failed - asksFailed - unsent.count - dashed - idShaped, "failed"),
                     (asks.count, needInput(asks.count)), (c.skipped - asks.count + asksFailed, "skipped")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
            + (dashed > 0 ? ["\(dashed) session\(dashed == 1 ? " has a name" : "s have names") dch can no longer start"] : [])
            + (idShaped > 0 ? ["\(idShaped) session\(idShaped == 1 ? " has a name shaped like a session id" : "s have names shaped like session ids"), which dch can no longer start"] : [])
        if r.stopped { return cancelledText(title, r, minutes: verb.minutes, counts: parts.joined(separator: ", ")) }
        if parts.isEmpty { return other.map { "\(title) \($0)" } ?? empty }
        return (parts + [other].compactMap { $0 }).joined(separator: ", ")
    }

    /// #750 (QA #576 INFO-2, INFO-3): the failed session lines of the sessions a Kill ended
    /// (`r.killed`): how many, and `r` without them.
    static func cutByKill(_ r: DchActionResult) -> (killed: Int, rest: DchActionResult) {
        var rest = r
        rest.json.removeAll { $0.isFinal && $0.failed && r.killed.contains($0.name) }
        return (r.json.count - rest.json.count, rest)
    }

    /// #861: a revive dch 1.46+ answered withdrawn or draft_left (dch.c:9694-9699@v1.47.0): the session
    /// revived (under `as`), only its resume message was not sent. A failed result line, exit 1.
    /// #886: with dch 1.58.0's "running" the line decides: any reason of the message step (revive_message,
    /// dch.c:10324-10377 at v1.58.0, printed at :10811) while its agent runs; false is a failure. Absent: as before.
    static func resumedUnsent(_ o: DchJSONLine, _ verb: Verb) -> Bool {
        guard (verb == .resume || verb == .resumeNoMessage) && o.isFinal && o.result == "failed" else { return false }
        guard let running = o.running else { return o.reason == "withdrawn" || o.reason == "draft_left" }
        return running && messageReasons.contains(o.reason ?? "")
    }

    /// #886: revive_message's reasons (dch.c:10324-10377 at v1.58.0; cg_code :6376-6378, say_code :7998-8002).
    /// Never "live", "no_history" or "ambiguous": those name a session that may run while nothing was revived.
    static let messageReasons: Set = ["withdrawn", "draft_left", "interrupted", "not_idle", "prompt", "draft", "queued",
                                      "no_screen", "not_submitted", "not_typed"]

    /// #886: the message may sit in Claude's input: draft_left, or not_submitted (it stayed through every Enter).
    static func messageLeft(_ o: DchJSONLine) -> Bool { o.reason == "draft_left" || o.reason == "not_submitted" }

    /// #878 (QA #722 INFO-3): dch 1.54+ starts no session whose name begins with '-' (refuse_id_name,
    /// dch.c:2053-2058 at v1.58.0, from do_spawn_verb :5460), so `--revive --all` fails an older record
    /// of such a name on every run: not_started (revive_spawn, :10242-10246). Nothing the user can act
    /// on (the row's Resume is off): a reason, not a failure.
    /// #886 (#878 INFO-1): dch refuses the name it starts, `as` (do_spawn_verb(exe, r->as, …), dch.c:10231).
    static func dashRefused(_ o: DchJSONLine, _ verb: Verb) -> Bool { nameRefusal(o, verb) == .dash }

    /// #950: the same line for either refusal of refuse_id_name; nil when it is none.
    static func nameRefusal(_ o: DchJSONLine, _ verb: Verb) -> NameRefusal? {
        guard (verb == .resume || verb == .resumeNoMessage) && o.isFinal && o.result == "failed" && o.reason == "not_started"
        else { return nil }
        return refusedName(o.revivedAs.flatMap { $0.isEmpty ? nil : $0 } ?? o.name)
    }

    static let dashRefusedText = "Not resumed: dch no longer starts a name that begins with '-'"
    static let idShapedRefusedText = "Not resumed: dch no longer starts a name shaped like a session id"

    /// #620: `tally`'s numbers, the session results by kind (dch's own --json tally line counts the same).
    static func counts(_ r: DchActionResult) -> (ok: Int, failed: Int, skipped: Int) {
        let finals = r.json.filter(\.isFinal)
        return (finals.filter { $0.result == "ok" }.count, finals.filter(\.failed).count,
                finals.filter { $0.result == "skipped" }.count)
    }

    // MARK: - Message (#584)

    static let messageLabel = "Message…"
    static func messageAllLabel(tab: String) -> String { "Message all in \(tab)…" }
    static let sendingText = "Sending…"
    static let messageBusyText = "Message not sent: another job is running"
    /// #1104 (QA #836 INFO-5): the longest text sent, in UTF-8 bytes. The text is one argv element and macOS's
    /// ARG_MAX (1 MiB) holds the argv and the env together: past it the spawn failed as "Message failed (exit -1)".
    static let messageCap = 256 * 1024
    static let messageTooLongText = "Message not sent: longer than 256 KB"
    /// #1953: a group message (Message all, or more than one row) that starts with "!".
    static let messageShellGroupText = "Message not sent: a shell command (!) goes to one session at a time"
    /// #1135: dch 1.63's not_foreground (--say, --stop) and a click refused on claude_foreground false: Claude is
    /// suspended or in the background, so a shell would read the keys.
    static let notInFrontText = "Claude is not in front in that session; nothing was typed"
    /// #792: a row whose prompt Always allow (or dch) answered; refuseBusy writes a refusal over it (#927).
    static let autoAllowedText = "Allowed automatically"
    /// #1733: the row texts that are plain good news and hide after `noteLife`: each verb's done word, a Kill's outcome, "Allowed automatically".
    /// Every other text (a failure, a refusal, a count, dch's detail) is an error line and stays.
    static let infoNotes: Set<String> = Set(Verb.allCases.map(\.done) + [killedText, alreadyEndedText, autoAllowedText])

    /// The composer's text as sent: the window's sanitizer (AgentWindowDriver.message: controls but LF
    /// and tab dropped, CR to LF, trimmed), then its line breaks as spaces: one line, one argv element.
    static func messageText(_ draft: String) -> String? {
        AgentWindowDriver.message(draft).map { $0.split(whereSeparator: \.isNewline).joined(separator: " ") }
    }

    /// `--say <names…> --json -- <text>`: named sessions only, never `--all`; the text after "--", so a
    /// leading "-" is text.
    static func messageArgs(_ names: [String], _ text: String) -> [String]? { named("--say", names, ["--json", "--", text]) }

    /// #584 r2: the window's screen guard before its say (#820, QA #651 F1: dch can say idle over a prompt it
    /// misreads, and a pasted digit then picks a row), per name, on the job's thread: one `--read` each (and
    /// `--read`'s no-mirror probe after an empty one). The names it clears, and a skipped line in the window's
    /// words for each it refuses: a prompt on screen, or an empty read (fails closed; no mirror: noScreen).
    /// #1104 (QA #836 INFO-4): a pass of reads that took longer than `messageReadAge` is read once more over the
    /// names it cleared, so a prompt that came up while a stuck session's read timed out (8 s) is seen before the say.
    /// #1104 item 2: the reads are bounded on their own, inside the job's 60 s idle bound (DchActionRunner.messageBound):
    /// the first pass starts no read at or past `messageReadBudget`, the re-read none at or past `messageRereadBy`;
    /// a name not read in time is skipped as unconfirmed. Worst case: a read (8 s) and its no-mirror probe (8 s)
    /// started just before 40 s end by 56 s, under 60 s.
    static let messageReadAge: TimeInterval = 2
    static let messageReadBudget: TimeInterval = 20
    static let messageRereadBy: TimeInterval = 40

    /// #1994: `codex`, the names that run Codex (AgentIsland.runsCodex): refusal(codex:) checks their reads.
    static func messageScreens(_ io: AgentPromptIO, dir: String, names: [String], codex: Set<String> = [],
                               clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> (names: [String], out: Data) {
        let start = clock()
        var out = Data()
        func pass(_ names: [String], by: TimeInterval) -> [String] {
            var clear: [String] = []
            for name in names {
                var why = AgentWindowText.unconfirmed
                if clock() - start < by {
                    let key = AgentSessionKey(dir: dir, name: name), shown = io.read(key)
                    guard let refused = AgentWindowDriver(key: key, io: io).refusal(shown, lite: AgentWindowText.noScreen,
                                                                                            codex: codex.contains(name)) else {
                        clear.append(name)
                        continue
                    }
                    why = refused
                }
                let line = ["name": name, "result": "skipped", "reason": "screen", "detail": why]
                out += ((try? JSONSerialization.data(withJSONObject: line, options: .sortedKeys)) ?? Data()) + Data("\n".utf8)
            }
            return clear
        }
        var clear = pass(names, by: messageReadBudget)
        if clock() - start > messageReadAge { clear = pass(clear, by: messageRereadBy) }
        return (clear, out)
    }

    /// Message all's dir line, "N sent, K skipped, F failed", over the asked names only: a line naming
    /// another session is ignored, and an asked name with no result line counts as failed.
    /// #1104 (QA #836 INFO-3): `dashed`, the dir's rows of the tab left out for a "-" name, is said after it.
    static func messageTally(_ r: DchActionResult, names: [String], dashed: Int = 0) -> String {
        let tally = messageCounts(r, names: names)
        return dashed > 0 ? tally + "." + dashSkipped(dashed) : tally
    }

    private static func messageCounts(_ r: DchActionResult, names: [String]) -> String {
        if r.stopped { return cancelledText("Message all", r, minutes: Verb.message.minutes) }
        let asked = Set(names)
        var last: [String: String] = [:]
        for o in r.json where o.isFinal && asked.contains(o.name) { last[o.name] = o.result }
        let sent = last.values.filter { $0 == "ok" }.count, skipped = last.values.filter { $0 == "skipped" }.count
        // sent + skipped <= last.count <= asked.count: `last` holds asked names only.
        return [(sent, "sent"), (skipped, "skipped"), (asked.count - sent - skipped, "failed")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }

    // MARK: - Pin, Remove and Clear unpinned (#605)

    static let pinLabel = "Pin"
    static let unpinLabel = "Unpin"
    /// #2452: a live row's pin. dch pins every record of the name, the running session's own included (the pin follows
    /// the name), so the session lands pinned in History when it stops.
    static let pinLiveLabel = "Pin in History", unpinLiveLabel = "Unpin from History"

    /// #2452: whether live `key` reads pinned. History's records of that key when it holds any (dch pins or unpins them
    /// all, and any pinned one keeps the name); none (`dch --history` lists ended sessions only): what the last live pin or
    /// unpin of the key left this run (`livePins`), else false.
    static func livePinned(_ key: AgentSessionKey, history: [DchHistoryRecord], livePins: [AgentSessionKey: Bool]) -> Bool {
        let own = history.filter { $0.key == key }
        return own.isEmpty ? livePins[key] ?? false : own.contains(where: \.pinned)
    }
    static let removeLabel = "Remove from History"
    static let clearUnpinnedLabel = "Clear unpinned"
    static let clearingText = "Clearing…"

    static func clearQuestion(_ n: Int) -> String { "Clear \(n) unpinned?" }

    /// #714: a pin or X on a name's own record also acts on the name's `older`
    /// aside records under dch 1.28.0, which matches them all by the bare name.
    static func editLabel(_ label: String, older: Int) -> String {
        older == 0 ? label : "\(label) (also \(older) older record\(older == 1 ? "" : "s") of this name)"
    }

    /// #1069 (QA #743 INFO-2): the X's label; it removes the `unpinned` of the row's `older` records, and says
    /// that a pinned older one stays (dch keeps it, and the row then shows it).
    static func removeEditLabel(older: Int, unpinned: Int) -> String {
        let kept = older - unpinned
        guard kept > 0 else { return editLabel(removeLabel, older: unpinned) }
        let also = unpinned == 0 ? "" : "also \(unpinned) older record\(unpinned == 1 ? "" : "s") of this name; "
        return "\(removeLabel) (\(also)\(kept) pinned older record\(kept == 1 ? " stays" : "s stay"))"
    }

    /// `--pin|--unpin <name> --json`; `--forget <name> --json`, never -f (a pin protects).
    /// #714: callers pass a record's `editTarget`. #743: a History row, its `editTargets`.
    static func pinArgs(_ names: [String], pin: Bool) -> [String]? { named(pin ? "--pin" : "--unpin", names) }
    static func forgetArgs(_ names: [String]) -> [String]? { named("--forget", names) }
    /// Every record neither live nor pinned; dch skips those (-f is a usage error here).
    static let forgetAllArgs = ["--forget", "--all", "--json"]
    /// dch's reason "pinned" for a remove, in the island's words and the phone's (never dch's -f hint).
    static let pinnedRefusal = "pinned, unpin it first"

    /// A pin, unpin or remove's line for its dir's status; nil when it worked.
    /// dch's detail for a failed result (io_error's is the OS error), else the exit.
    /// #716 L-2: `bare`, the X ran by the bare name (below 1.28.1): dch forgets every record of the name,
    /// one line each, newest (the row's own) first, and refuses a pinned aside one: not this row's failure.
    /// #991 (QA #534 L-1, I-1): told by its place, never its Claude id: an aside may share the row's id,
    /// and the row's own record may hold another since the read.
    static func editFailure(_ r: DchActionResult, name: String, _ verb: Verb, bare: Bool = false) -> String? {
        let what = "\(verb.rawValue) \(name)"
        if r.stopped { return cancelledText(what, r, minutes: verb.minutes) }
        // #719: an unpin that finds nothing (dch 1.28.2: not_found, exit 1): the record went; the re-read drops its row.
        let failed = r.json.filter { $0.isFinal && $0.failed && !unpinGone($0, verb) }
        let own = r.json.first { $0.isFinal }
        let another = { (o: DchJSONLine) in bare && o.reason == "pinned" && o != own }
        if let f = failed.first(where: { !another($0) }) {
            if f.reason == "pinned" { return "\(what) failed: \(pinnedRefusal)" }
            if f.reason == "ambiguous" { return "\(what) failed: \(ambiguousText)" }
            let d = f.detail ?? ""
            return "\(what) failed: \(d.isEmpty ? f.reason ?? "" : d)"
        }
        return r.status == 0 || !failed.isEmpty || r.json.contains(where: { unpinGone($0, verb) }) ? nil : "\(what) \(failedText(r))"
    }

    /// #719: dch 1.28.2's unpin of a record that is gone (and its pin with it).
    static func unpinGone(_ o: DchJSONLine, _ verb: Verb) -> Bool { verb == .unpin && o.reason == "not_found" }

    // MARK: - Stop (#580)

    static let stopLabel = "Stop"
    static let stopOldMasterLabel = "Stop (restart this session first)"
    static let stoppingText = "Stopping…"

    static func stopAllLabel(tab: String) -> String { "Stop all in \(tab)…" }
    /// #744: every tab's sessions.
    static let stopAllGlobalLabel = "Stop all…"

    /// QA #572 INFO-4: the question names its scope, the asked tab or every tab (`tab` nil).
    /// #749 (QA #572 INFO-R6): `dashed` of the `skipped` rows for their "-" name, the rest for an old dch.
    /// #991 (QA #576 INFO-7): one clause, "Skipped: N <why>[, N <why>].", short words, so the whole line
    /// fits the dir line's one line (AgentIslandControlsTests measures it).
    static func stopAllQuestion(_ n: Int, skipped: Int, dashed: Int = 0, tab: String?, tabs: Bool = true, onThisMac: Bool = false) -> String {
        let old = max(0, skipped - dashed)
        let why = [old > 0 ? "\(old) old dch" : nil, dashed > 0 ? "\(dashed) \u{201C}-\u{201D} name\(dashed == 1 ? "" : "s")" : nil]
        return "Stop \(n) session\(n == 1 ? "" : "s")\(onThisMac ? " on this Mac" : "")\(scope(tab, tabs: tabs))?"
            + (skipped > 0 ? " Skipped: " + why.compactMap { $0 }.joined(separator: ", ") + "." : "")
    }

    /// #749 (QA #572 INFO-R6): no scope for every tab while the tabs are off (`tabs` false).
    static func scope(_ tab: String?, tabs: Bool = true) -> String {
        tab.map { " in \($0)" } ?? (tabs ? " in every tab" : "")
    }

    static func dashSkipped(_ n: Int) -> String { n > 0 ? " \(n) skipped: name starts with “-”." : "" }

    /// Named sessions only, never `--all`.
    static func stopArgs(_ names: [String]) -> [String]? { named("--stop", names) }

    /// A row's master can stop: its --ls-json version reads >= 1.24.0, compared
    /// numerically. A 1.23.x master records a stop as a crash; "" is too old to say.
    static func canStop(_ s: AgentSession) -> Bool {
        !s.version.isEmpty && DchCommand.isAtLeast(DchCommand.masterVersion(s.version), controlMinimum)
    }

    // MARK: - Kill (#744)

    static let killLabel = "End\u{2026}"
    static let killingText = "Ending session\u{2026}"
    static func killAllLabel(tab: String) -> String { "End all in \(tab)\u{2026}" }
    static let killAllGlobalLabel = "End all\u{2026}"
    /// QA #572 INFO-5: what Stop does and Kill does not (Stop messages Claude to pause first).
    /// Short: the inline line is one line, ~350 pt. #749 (QA #572 INFO-R6): names no agent,
    /// as the session may run none, or another.
    static let killWarning = "No pause message first."

    static func killQuestion(_ name: String) -> String { "End \(name)? \(killWarning)" }

    /// QA #572 INFO-4/5: the scope, and why a row is skipped (killArgs refuses a "-" name).
    static func killAllQuestion(_ n: Int, skipped: Int, tab: String?, tabs: Bool = true, onThisMac: Bool = false) -> String {
        "End \(n) session\(n == 1 ? "" : "s")\(onThisMac ? " on this Mac" : "")\(scope(tab, tabs: tabs))? \(killWarning)" + dashSkipped(skipped)
    }

    /// `-k <name>`: one name per call, no --json (dch rejects it). Never `-kl` (every
    /// session in the dir), never without a name: `-k` alone, `-k -x` and `-k ""` all
    /// make dch pick one itself (its picker, or the cwd's auto-name). nil: nothing runs.
    static func killArgs(_ name: String) -> [String]? { name.isEmpty ? nil : named("-k", [name], []) }

    /// dch's kill_session: "killed: <name>" on stdout and exit 0; anything else failed
    /// ("no session: <name>" on stderr, exit 1). dch canonicalises the name (an alias,
    /// a hashed name), so the printed one may differ from ours: any "killed: " line.
    static func killed(_ r: DchActionResult) -> Bool {
        !r.stopped && r.status == 0 && r.text.contains { $0.hasPrefix("killed: ") }
    }

    /// QA #572 INFO-7: "no session: <name>" (exit 1): it ended before the kill reached it.
    static func killGone(_ r: DchActionResult) -> Bool {
        !r.stopped && r.status != 0 && r.text.contains { $0.hasPrefix("no session: ") }
    }

    static let alreadyEndedText = "Already ended"
    /// QA #572 INFO-1: the row runs a job a Kill may not cut through (only a Stop or Restart).
    static let killBusyText = "End not run: another job is running"

    /// A Kill's row text: "Killed", "Already ended", else why not.
    static let killedText = "Ended"
    static func killText(_ r: DchActionResult) -> String {
        if r.stopped { return cancelledText("End", r, minutes: Int(DchActionRunner.bound / 60)) }
        if killed(r) { return killedText }
        if killGone(r) { return alreadyEndedText }
        return r.line.isEmpty ? "End failed (exit \(r.status))" : "End failed: \(r.line)"
    }

    /// Kill all's dir line: "N killed, N already ended, N failed, N busy"; busy rows ran a job
    /// a Kill may not cut through (or a Kill already) and were not asked.
    static func killTally(killed: Int, gone: Int, failed: Int, busy: Int) -> String {
        let parts = [(killed, "ended"), (gone, "already ended"), (failed, "failed"), (busy, "busy")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? "nothing ended" : parts.joined(separator: ", ")
    }

    // MARK: - New session (#579)

    static let newSessionLabel = "New session"
    static let chooseFolderLabel = "Choose folder…"
    /// #910: the island menu's last New session item; opens the Agent Sessions window's form.
    static let newSessionFormLabel = "New session\u{2026}"
    static let recentFoldersMax = 8

    /// A record's folder: its Claude agent's cwd, else the session's.
    static func folder(_ r: DchHistoryRecord) -> String {
        if let c = r.agent?.cwd, !c.isEmpty { return c }
        return r.cwd
    }

    /// Distinct folders of the agent records that still exist, newest first
    /// (`history` is), at most 8. One stat per distinct folder, stopping at 8.
    /// #2002 (gap 9): a Codex record (dch's `codex` object) is an agent record too.
    static func recentFolders(_ history: [DchHistoryRecord], exists: (String) -> Bool = isFolder) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for r in history where (r.agent != nil || r.codex != nil) && out.count < recentFoldersMax {
            let f = folder(r)
            if !f.isEmpty, seen.insert(f).inserted, exists(f) { out.append(f) }
        }
        return out
    }

    static func isFolder(_ path: String) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
    }

    /// A record's agent command, dch's revive_spawn choice: the session's argv
    /// when it holds a `claude` token (RV_ARGV, which keeps a wrapper such as
    /// `headroom wrap claude`, since agent.launch is the process below the
    /// session's child), else agent.launch (RV_SHELL: claude typed into a shell).
    /// A record with no agent, or an empty command, is no source.
    static func recordCommand(_ r: DchHistoryRecord) -> [String]? {
        guard let agent = r.agent else { return nil }
        let argv = r.argv.contains { dchBase($0, is: "claude") } ? r.argv : agent.launch
        return argv.isEmpty ? nil : argv
    }

    /// #606: the command the user runs, while the setting is unset: the first
    /// live session's record with one (newest activity first), else the newest
    /// history record's; resume flags stripped. nil: no source (New session runs
    /// `claude` and nothing is stored).
    /// #847 D7.3: and without a recorded `--name` (a record of a named spawn carries one).
    /// #867: and without Claude's one-shot prompt, dch's way for that record (strippingPrompt's `agent`).
    /// #1228: and without a recorded model (the Default model has its own setting; a stored one would win over it).
    /// #1997: never a Codex record's (the result is stored as the Claude command): the next record instead.
    static func inferredCommand(live: [DchHistoryRecord], history: [DchHistoryRecord]) -> [String]? {
        (live + history).lazy.compactMap { r -> [String]? in
            guard let c = recordCommand(r), !isInteractiveCodex(c) else { return nil }
            return strippingResume(c, agent: r.agent?.kind == "claude")
        }
            .first.map { strippingModel(strippingName($0)) }
    }

    /// #847: Claude Code 2.1.318's commands and aliases (dch v1.50.1 cargv.c:92-97 csubs): as the
    /// first operand one is dispatched, never a session.
    static let claudeCommands: Set<String> = [
        "agents", "attach", "auth", "auto-mode", "doctor", "gateway", "import", "install", "logs", "mcp", "plugin",
        "plugins", "purge", "respawn", "rm", "setup-token", "stop", "kill", "ultrareview", "update", "upgrade",
        "help", "remote-control", "rc", "sandbox", "import-conversations",
    ]

    /// #847: claude's options, dch v1.50.1 cargv.c:11-87 (copts, Claude Code 2.1.318). "b" a flag; "r" takes
    /// the next token whatever it is; "o" an optional value, the next token unless it is dashed; "v"
    /// variadic, the next token and then every one up to the next dashed one.
    static let claudeOptions: [String: Character] = [
        "--add-dir": "v", "--agent": "r", "--agents": "r", "--allow-dangerously-skip-permissions": "b",
        "--allowedTools": "v", "--allowed-tools": "v", "--append-system-prompt": "r", "--autocompact": "r",
        "--ax-screen-reader": "b", "--bg": "b", "--background": "b", "--bare": "b", "--betas": "v", "--brief": "b",
        "--chrome": "b", "--cloud": "o", "-c": "b", "--continue": "b", "--dangerously-skip-permissions": "b",
        "-d": "o", "--debug": "o", "--debug-file": "r", "--desktop": "b", "--disable-slash-commands": "b",
        "--disallowedTools": "v", "--disallowed-tools": "v", "--effort": "r", "--environment": "r",
        "--exclude-dynamic-system-prompt-sections": "b", "--fallback-model": "r", "--file": "v",
        "--fork-session": "b", "--forward-subagent-text": "b", "--from-pr": "o", "-h": "b", "--help": "b",
        "--ide": "b", "--include-hook-events": "b", "--include-partial-messages": "b", "--input-format": "r",
        "--json-schema": "r", "--max-budget-usd": "r", "--mcp-config": "v", "--model": "r", "-n": "r", "--name": "r",
        "--no-chrome": "b", "--no-session-persistence": "b", "--output-format": "r", "--permission-mode": "r",
        "--permission-prompts": "r", "--plugin-dir": "r", "--plugin-url": "r", "-p": "b", "--print": "b",
        "--prompt-suggestions": "o", "--remote-control": "o", "--remote-control-session-name-prefix": "r",
        "--replay-user-messages": "b", "--restricted": "b", "-r": "o", "--resume": "o", "--safe-mode": "b",
        "--session-id": "r", "--setting-sources": "r", "--settings": "r", "--strict-mcp-config": "b",
        "--system-prompt": "r", "--system-prompt-snapshot": "r", "--teleport": "o", "--tmux": "b", "--tools": "v",
        "--verbose": "b", "-v": "b", "--version": "b", "-w": "o", "--worktree": "o",
    ]

    /// #847: one word of claude's args as commander reads them: an option with its values (`known`: in
    /// claudeOptions, a cluster of them, or an --opt=value), an operand (the prompt, or a command), or a
    /// bare `--` with everything after it.
    enum ClaudeArg: Equatable {
        case option([String], known: Bool)
        case operand(String)
        case rest([String])
    }

    /// #847: a single-dash cluster's first letter that is not a flag, and that letter's kind (cargv.c:212-222:
    /// -cp is -c -p, -nfoo is -n foo, -cn takes n's value from the next token). at == count: all flags.
    static func clusterStop(_ letters: [Character]) -> (at: Int, kind: Character?) {
        for (i, c) in letters.enumerated() where claudeOptions["-\(c)"] != "b" { return (i, claudeOptions["-\(c)"]) }
        return (letters.count, "b")
    }

    /// #847: the args after the claude token, read as dch_claude_strip's loop reads them (dch v1.50.1
    /// cargv.c:188-241): a bare `--` ends it (:193-194); a variadic option's non-dashed followers are its
    /// values (:195-199); a non-dashed word is an operand (:200-208); `--opt=value` takes nothing more
    /// (:210-211); a cluster's value is its rest or the next token (:212-225); an unknown option takes
    /// nothing here (dch keeps that argv whole, :226-235); "r"/"v" take the next token whatever it is, "o"
    /// one that is not dashed (:236-240). So a value is never read as an option of its own.
    static func claudeArgs(_ args: ArraySlice<String>) -> [ClaudeArg] {
        func dashed(_ s: String) -> Bool { s.hasPrefix("-") && s.utf8.count > 1 }   // cargv.c:115-119: "-" is an operand
        var out: [ClaudeArg] = [], k = args.startIndex, variadic = false
        while k < args.endIndex {
            let a = args[k]
            k += 1
            if a == "--" { out.append(.rest(Array(args[(k - 1)...]))); break }
            if variadic, !dashed(a), case .option(let o, let known)? = out.last {
                out[out.count - 1] = .option(o + [a], known: known)
                continue
            }
            variadic = false
            guard dashed(a) else { out.append(.operand(a)); continue }
            var kind: Character? = a.hasPrefix("--") && a.contains("=") ? "b" : claudeOptions[a]
            if kind == nil && !a.hasPrefix("--") {
                let letters = Array(a.dropFirst()), stop = clusterStop(letters)
                kind = stop.kind == "b" || stop.kind != nil && stop.at + 1 < letters.count ? "b" : stop.kind
            }
            var o = [a]
            if (kind == "r" || kind == "v") && k < args.endIndex || kind == "o" && k < args.endIndex && !dashed(args[k]) {
                o.append(args[k])
                k += 1
            }
            variadic = kind == "v"
            out.append(.option(o, known: kind != nil))
        }
        return out
    }

    /// #847 D1.2: argv opens a Claude composer: a token whose basename is `claude` (dch_claude_tok,
    /// cargv.c:99-112), and after it no -p/--print before a bare `--` and no command word first
    /// (dch claude_batch, v1.50.1 dch.c:5831-5846).
    /// shortcut: any `claude` word counts (the spec's rule: `headroom wrap claude` must be named, and a spawn has
    /// no "agent seen" yet), so `vim ~/claude` gets `--name` after that word; use dch's claude_runs if one shows.
    static func isInteractiveClaude(_ argv: [String]) -> Bool {
        guard let tok = argv.firstIndex(where: { dchBase($0, is: "claude") }) else { return false }
        let rest = argv[(tok + 1)...]
        return !rest.prefix { $0 != "--" }.contains { $0 == "-p" || $0 == "--print" }
            && !(rest.first.map(claudeCommands.contains) ?? false)
    }

    /// #1992: Codex 0.167's subcommands that are not its TUI (dch v1.174.0 bridge.c:1160-1171, codex_not_tui).
    static let codexNotTUI: Set<String> = [
        "agents", "exec", "e", "review", "login", "logout", "mcp", "mcp-server", "plugin", "app-server", "remote-control",
        "app", "completion", "update", "doctor", "sandbox", "debug", "apply", "a", "queue", "archive", "delete",
        "migrate-rollouts", "migrate-nfs-db", "unarchive", "cloud", "exec-server", "features", "help",
    ]

    /// #1992: argv opens Codex's TUI, as dch reads it for --revive (dch_codex_tui_word, v1.174.0 bridge.c:1180-1209,
    /// nd = 1): `codex …` or `headroom wrap codex …` (no env or other wrapper), no --remote, and the first word that is
    /// not an option names no non-TUI subcommand (a prompt, `resume` and `fork` are the TUI). An explicit --no-daemon is
    /// still the TUI.
    /// #1994: a live session runs Codex as dch's --say finds it: no Claude under it (--ls-json's claude_session_id; --say
    /// tries Claude first, dch.c:9914-9918@v1.177.0) and its own live record's command an interactive Codex (the rule dch
    /// records its Codex thread by).
    /// #1996: dch 1.182's --ls-json `agent` decides when the row has it (a Codex typed at the shell prompt too), and
    /// `records` is then never evaluated (no file read); only a row without it (an older dch) falls back to #1994's rule.
    static func runsCodex(_ s: AgentSession, records: @autoclosure () -> [DchHistoryRecord]) -> Bool {
        if let agent = s.agent { return agent == "codex" }
        return s.claudeSessionID?.isEmpty != false && records().contains { $0.key == s.key && isInteractiveCodex($0.argv) }
    }

    /// #2031: dch replays the argv it recorded on every restart, so a restart of any Codex row (Restart all, the control
    /// server's) carries the same words as a Resume: `flags` of the Codex rows' LIVE record argvs (`records`, read only
    /// when needed; a row with none counts as a plain ["codex"]), one set for all of them (the rule's Restart all case).
    /// Claude and shell rows alone, or a dch before 1.189.0: `args` as they are.
    static func withCodexRestartFlags(_ args: [String], rows: [AgentSession], records: @autoclosure () -> [DchHistoryRecord],
                                      dch: [Int]?, flags: CodexReviveFlags) -> [String] {
        let codex = rows.filter { runsCodex($0, records: []) }
        guard let dch, DchCommand.isAtLeast(dch, codexReviveMinimum), !codex.isEmpty else { return args }
        let live = records()
        return args + flags(codex.map { row in live.first { $0.key == row.key }?.argv ?? ["codex"] })
    }

    static func isInteractiveCodex(_ argv: [String]) -> Bool {
        let at: Int
        if let a0 = argv.first, dchBase(a0, is: "codex") { at = 0 }
        else if argv.count > 2, dchBase(argv[0], is: "headroom"), argv[1] == "wrap", dchBase(argv[2], is: "codex") { at = 2 }
        else { return false }
        let rest = argv[(at + 1)...]
        if rest.contains(where: { $0 == "--remote" || $0.hasPrefix("--remote=") }) { return false }
        return !(rest.first { !$0.hasPrefix("-") }.map(codexNotTUI.contains) ?? false)
    }

    /// #847 D1.2: an interactive Claude's argv without its own name. Read by claudeArgs, so another option's
    /// value is never taken for a name: -n/--name with its value, --name=…, -nfoo go; a cluster -cn x keeps
    /// -c. A bare `--` and what follows stay. Anything else is returned as is.
    static func strippingName(_ argv: [String]) -> [String] {
        guard isInteractiveClaude(argv), let tok = argv.firstIndex(where: { dchBase($0, is: "claude") })
        else { return argv }
        return Array(argv.prefix(tok + 1)) + claudeArgs(argv[(tok + 1)...]).flatMap { arg -> [String] in
            switch arg {
            case .operand(let a): return [a]
            case .rest(let r): return r
            case .option(let o, _):
                let a = o[0]
                if a == "-n" || a == "--name" || a.hasPrefix("--name=") { return [] }
                guard !a.hasPrefix("--"), claudeOptions[a] == nil else { return o }
                let letters = Array(a.dropFirst()), stop = clusterStop(letters)
                guard stop.at < letters.count, letters[stop.at] == "n" else { return o }
                return stop.at == 0 ? [] : ["-" + String(letters[..<stop.at])]   // n's value goes with it
            }
        }
    }

    /// #1228: an interactive Claude's argv without a recorded model: --model with its value, --model=… (the table
    /// knows no short form). Read by claudeArgs, so another option's value is never taken for a model; a bare `--`
    /// and what follows stay. Used by inferredCommand only: a command the user typed keeps its model.
    static func strippingModel(_ argv: [String]) -> [String] {
        guard isInteractiveClaude(argv), let tok = argv.firstIndex(where: { dchBase($0, is: "claude") })
        else { return argv }
        return Array(argv.prefix(tok + 1)) + claudeArgs(argv[(tok + 1)...]).flatMap { arg -> [String] in
            switch arg {
            case .operand(let a): return [a]
            case .rest(let r): return r
            case .option(let o, _):   // #1454: and the recorded effort, so a later Default effort wins (as the model)
                return ["--model", "--effort"].contains { o[0] == $0 || o[0].hasPrefix($0 + "=") } ? [] : o
            }
        }
    }

    /// #847 D1.2 (OQ-68): an interactive Claude named `name`, the user's own name replaced. Right after
    /// the claude token, as dch's resume_argv inserts --resume (v1.50.1 dch.c:5870-5874): a trailing
    /// `-- <prompt>` can never swallow it. Anything else (a shell, another agent, a batch run) as is.
    static func naming(_ argv: [String], name: String) -> [String] {
        guard isInteractiveClaude(argv), let tok = argv.firstIndex(where: { dchBase($0, is: "claude") })
        else { return argv }
        var out = strippingName(argv)
        out.insert(contentsOf: ["--name", name], at: tok + 1)
        return out
    }

    /// #1228: the Default model is one argv element, never passed through a shell: 1 to `modelMax` ASCII letters,
    /// digits, . _ : - [ ], not starting with "-". nil: it passes; else why not (the settings field shows it).
    /// The reasons stay short: with "Not used: " before them each fits the row's one subtitle line at UI scale 0.7.
    static let modelMax = 128
    private static let modelBytes = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-[]".utf8)
    static func modelRefusal(_ m: String) -> String? {
        if m.isEmpty { return "Type a model name" }
        if m.utf8.count > modelMax { return "Too long: \(modelMax) max" }
        if !m.utf8.allSatisfy(modelBytes.contains) { return "Only A-Z a-z 0-9 ._:-[]" }
        if m.hasPrefix("-") { return "Cannot start with -" }
        return nil
    }

    /// #1237 (N1228-a): the options that continue an EXISTING conversation (a resumed one keeps the model it ran on,
    /// as Restart and Resume already do): withModel adds nothing when claudeArgs holds one. `--fork-session` and
    /// `--session-id` alone start a NEW conversation and do not skip (fork-session acts only with resume or continue,
    /// which skip already). Only `o[0]` of an option counts, so a value (`--name --resume`, `--append-system-prompt -c`)
    /// never does; a combined short group (`-cp`, `-rfoo`) is one option word `-cp` here and does NOT match (pinned
    /// as it is). `--resume=`, `--from-pr=` and `--teleport=` are the table's "o" options and take the = spelling.
    private static let conversationFlags: Set<String> = ["--resume", "-r", "--continue", "-c", "--from-pr", "--teleport"]
    private static let conversationFlagsEq = ["--resume=", "--from-pr=", "--teleport="]

    /// #1237 (R1237-a): a single-dash cluster that continues a conversation: a c or r among the letters up to and
    /// including its stop letter (`-rabc`, `-r=abc`, `-cn x`, `-cw`, `-cv`); letters after the stop letter are its value
    /// (`-nrc` is the name "rc"). "", "-", "--" and any `--` word are not clusters; the prefix is bounded by the count.
    private static func clusterContinues(_ a: String) -> Bool {
        guard a.hasPrefix("-"), !a.hasPrefix("--") else { return false }
        let letters = Array(a.dropFirst())
        return letters.prefix(clusterStop(letters).at + 1).contains { $0 == "c" || $0 == "r" }
    }

    /// #1228: a NEW session's argv with the Default model: `--model <model>` right after the claude token (naming's
    /// walk), only when (a) it is an interactive Claude that is the program run (argv[0] or after `env`: claudeRuns)
    /// or behind plain wrapper words (`headroom wrap claude`; a dashed word before it makes that claude an option's
    /// value or another program's argument), (b) it carries no --model / --model= of its own (claudeArgs: a typed
    /// model wins; the table has no short form: Claude Code's CLI reference, read 2026-11-14, documents `--model`
    /// only), (c) it continues no existing conversation (conversationFlags) and (d) `model` passes modelRefusal (the
    /// key can be written from outside). Anything else (a shell, codex, an empty argv, an unset model) comes back as is.
    /// shortcut: the walk reads a line whose second word is `claude` with no dashed word before it (`vim claude`) as a
    /// wrapper, for --name and --model alike: a list of known wrapper words would stop unknown wrappers (a person's
    /// own launcher script, the common case) from getting the flags; an editor opening a file named claude is the
    /// rare one, and the form shows the command before it starts. Upgrade if that ever bites.
    /// #1454: `effort` the same way, by the same rules (a typed --effort / --effort= wins), only when it is one of
    /// effortLevels ("" = Claude Code picks); it goes after the model (`claude --model m --effort e`).
    static func withModel(_ argv: [String], model: String, effort: String = "") -> [String] {
        let withEffort = effortLevels.contains(effort) ? adding("--effort", effort, to: argv) : argv
        return modelRefusal(model) == nil ? adding("--model", model, to: withEffort) : withEffort
    }

    /// #1454: Claude Code's --effort levels, in the settings menu's order (AgentModelEffort.levels, the transcript's set).
    static let effortLevels = ["low", "medium", "high", "xhigh", "max"]

    /// #1228: `flag value` right after the claude token under withModel's rules (a) to (c); `flag` is typed when
    /// claudeArgs holds `flag` or `flag=`.
    private static func adding(_ flag: String, _ value: String, to argv: [String]) -> [String] {
        guard isInteractiveClaude(argv),
              let tok = argv.firstIndex(where: { dchBase($0, is: "claude") }),
              claudeRuns(argv, tok: tok) || !argv[..<tok].contains(where: { $0.hasPrefix("-") }),
              !claudeArgs(argv[(tok + 1)...]).contains(where: { arg in
                  guard case .option(let o, _) = arg, let a = o.first else { return false }
                  return a == flag || a.hasPrefix(flag + "=") || conversationFlags.contains(a)
                      || conversationFlagsEq.contains { a.hasPrefix($0) } || clusterContinues(a)
              })
        else { return argv }
        var out = argv
        out.insert(contentsOf: [flag, value], at: tok + 1)
        return out
    }

    /// #606: a command line as argv, no expansion of any kind. Whitespace
    /// separates words; '…' is literal; "…" groups, a backslash in it escaping
    /// only " and \; outside quotes a backslash takes the next character as is
    /// (so `shellLine`'s '\'' reads back). An unclosed quote runs to the end.
    static func shellWords(_ s: String) -> [String] {
        let cs = Array(s)
        var out: [String] = [], word = "", started = false, quote: Character?, i = 0
        while i < cs.count {
            let c = cs[i]
            i += 1
            if quote == "'" {
                if c == "'" { quote = nil } else { word.append(c) }
            } else if c == "\\", i < cs.count, quote == nil || cs[i] == "\"" || cs[i] == "\\" {
                word.append(cs[i])
                i += 1
                started = true
            } else if quote == "\"" {
                if c == "\"" { quote = nil } else { word.append(c) }
            } else if c == "'" || c == "\"" {
                quote = c
                started = true
            } else if c.isWhitespace {
                if started { out.append(word) }
                word = ""
                started = false
            } else {
                word.append(c)
                started = true
            }
        }
        if started { out.append(word) }
        return out
    }

    /// #606: argv as one line that `shellWords` reads back word for word.
    static func shellLine(_ argv: [String]) -> String { argv.map(shellQuoted).joined(separator: " ") }

    /// #606: dch's record of each live session, newest activity first (dch's
    /// README contract: `$XDG_STATE_HOME/dch/sessions/<slug>/<name>.json`,
    /// `~/.local/state` when XDG_STATE_HOME is unset or relative; <slug> is the
    /// socket dir with each `/` as `-`). The master rewrites it while it runs,
    /// and `--history` leaves it out. Its command gets run, so as dch's
    /// hrec_load (#608): the slug dir lstat'd ours and closed to others, as
    /// dch_history_dir does (and dch/, sessions/ above it, stricter than dch);
    /// the record opened O_NOFOLLOW and its fd a regular file, ours, closed to
    /// others, at most 1 MB; its sock_dir the session's own (the slug folds /
    /// and -); and only one still running.
    /// #2495 (Q5): with a dch shim in use (`shim` set) no record file is read: its `history` carries live records.
    static func liveRecords(_ sessions: [AgentSession],
                            env: [String: String] = ProcessInfo.processInfo.environment,
                            shim: Bool = SessionBackends.shim != nil) -> [DchHistoryRecord] {
        guard !shim else { return [] }
        let xdg = env["XDG_STATE_HOME"] ?? ""
        let root = xdg.hasPrefix("/") ? xdg : (env["HOME"] ?? NSHomeDirectory()) + "/.local/state"
        return sessions.sorted { $0.activity > $1.activity }.compactMap { s -> DchHistoryRecord? in
            let dir = "\(root)/dch/sessions/\(s.key.dir.replacingOccurrences(of: "/", with: "-"))"
            guard ["\(root)/dch", "\(root)/dch/sessions", dir].allSatisfy({ p in
                var st = stat()
                return lstat(p, &st) == 0 && isOurs(st, type: S_IFDIR)
            }) else { return nil }
            let fd = Darwin.open("\(dir)/\(s.name).json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var st = stat()
            guard fstat(fd, &st) == 0, isOurs(st, type: S_IFREG), st.st_size <= 1 << 20,
                  let body = try? h.read(upToCount: Int(st.st_size)),
                  (JSONDepth.object(body) as? [String: Any])?["sock_dir"] as? String == s.key.dir
            else { return nil }
            return parseHistory(Data("[".utf8) + body + Data("]".utf8), dir: s.key.dir).first { $0.end.isEmpty }
        }
    }

    /// #720 (QA #535 M-1): dch 1.28.2's --revive --all holds a Claude that runs in any
    /// dir (sid_live), so the held seed lists both of Prosper's socket dirs, not only the
    /// ones a view lists. Only a dir that exists: dch's --ls-json would create it.
    static func seedSocketDirs(_ dirs: [String] = seedSocketDirCandidates,
                               exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [String] {
        dirs.reduce(into: []) { if !$0.contains($1), exists($1) { $0.append($1) } }
    }

    /// #720: Prosper's two socket dirs, the Mac's and Remote Terminal's isolated one.
    static var seedSocketDirCandidates: [String] { [DchCommand.defaultSocketDir, DchCommand.isolatedSocketDir] }

    /// #608: of `type`, our uid's and closed to others (no group or other write).
    static func isOurs(_ st: stat, type: mode_t) -> Bool {
        st.st_mode & S_IFMT == type && st.st_uid == getuid() && st.st_mode & 0o022 == 0
    }

    /// QA #726 F1: dch's basename test (dch_claude_tok, claude_runs; v1.54.0 cargv.c:99-112, :155-156): the text
    /// after the last "/", else the whole word, is `word`. Never NSString's lastPathComponent, which drops a trailing
    /// "/": "/x/claude/" is a directory, no claude word.
    static func dchBase(_ s: String, is word: String) -> Bool {
        (s.lastIndex(of: "/").map { s[s.index(after: $0)...] } ?? s[...]) == word
    }

    /// #867: dch's claude_runs (v1.50.1 cargv.c:133-172): claude is the program run, argv[0], or after `env`
    /// with only NAME=value words and the value-less env flags between. A `claude` anywhere else (a
    /// directory, an option value, an ssh or sh -c argument) belongs to another command (dch #141).
    static func claudeRuns(_ argv: [String], tok: Int) -> Bool {
        if tok == 0 { return true }
        guard dchBase(argv[0], is: "env") else { return false }
        return argv[1..<tok].allSatisfy { a in
            let name = a.prefix { $0 == "_" || $0.isASCII && ($0.isLetter || $0.isNumber) }   // NAME=value
            return name.first.map { !$0.isNumber } == true && a.dropFirst(name.count).first == "="
                || ["-i", "-0", "-v", "--ignore-environment", "--null", "--debug"].contains(a)
        }
    }

    /// #867: dch_claude_strip (dch v1.50.1 cargv.c:174-249), which dch runs on every record it reads
    /// (hrec_strip, dch.c:8382-8400, called at :8469 and :8473) and on every relaunch (resume_argv, :5891):
    /// Claude's one-shot prompt out, so a record a <=1.48 master wrote, or a 1.50.1 live record written before
    /// its agent was seen (QA #715), never hands it to New session. After the claude token every operand goes,
    /// and a bare `--` with everything after it; every option and its values stay (claudeArgs). The whole
    /// argv stays when there is no claude token (another agent), claude does not run (claudeRuns) unless
    /// `agent` (dch saw Claude run: hrec_strip's agent.kind "claude", cargv.c:184-185), the first operand is a
    /// command (:201-205), or an unknown option, not a --no-x, is followed by a non-dashed token that may be
    /// its value (:226-233).
    static func strippingPrompt(_ argv: [String], agent: Bool) -> [String] {
        guard let tok = argv.firstIndex(where: { dchBase($0, is: "claude") }),
              agent || claudeRuns(argv, tok: tok) else { return argv }
        let args = claudeArgs(argv[(tok + 1)...])
        var kept = Array(argv.prefix(tok + 1)), firstOperand = true
        for (i, arg) in args.enumerated() {
            switch arg {
            case .operand(let a):
                if firstOperand && claudeCommands.contains(a) { return argv }
                firstOperand = false
            case .option(let o, let known):
                if !known, !o[0].hasPrefix("--no-"), i + 1 < args.count, case .operand = args[i + 1] { return argv }
                kept += o
            case .rest:
                break
            }
        }
        return kept
    }

    /// dch's resume_argv rules, so a new session never resumes a recorded
    /// conversation a second time (only --revive may carry --resume). After the
    /// `claude` token (else after argv[0]), up to a bare `--`: --resume/-r and
    /// a next token not starting with '-'; --session-id and its next token;
    /// --resume=, --session-id=, --continue, -c, --fork-session alone.
    /// #867: the one-shot prompt first, as resume_argv runs dch_claude_strip first (v1.50.1 dch.c:5891, agent 1);
    /// a record passes its own `agent` (hrec_strip's). A <=1.48 record's prompt is never resent by New session.
    static func strippingResume(_ argv: [String], agent: Bool = true) -> [String] {
        let argv = strippingPrompt(argv, agent: agent)
        let tok = argv.firstIndex { dchBase($0, is: "claude") } ?? 0
        var out = Array(argv.prefix(tok + 1)), k = tok + 1
        while k < argv.count {
            let a = argv[k]
            k += 1
            switch a {
            case "--":
                return out + argv[(k - 1)...]
            case "--resume", "-r":
                if k < argv.count, !argv[k].hasPrefix("-") { k += 1 }
            case "--session-id":
                k += 1
            case "--continue", "-c", "--fork-session":
                break
            case _ where a.hasPrefix("--resume=") || a.hasPrefix("--session-id="):
                break
            default:
                out.append(a)
            }
        }
        return out
    }

    /// The folder's basename as a session name: [A-Za-z0-9._-] kept, any other
    /// run as one "-", no leading "-" or "." (dch would read a flag), never empty.
    static func sessionName(folder: String) -> String {
        var out = ""
        for c in (folder as NSString).lastPathComponent {
            let ok = c.isASCII && (c.isLetter || c.isNumber || "._-".contains(c))
            if ok { out.append(c) } else if out.last != "-" { out.append("-") }
        }
        let trimmed = out.drop { $0 == "-" || $0 == "." }.reversed().drop { $0 == "-" }.reversed()
        return trimmed.isEmpty ? "session" : String(trimmed)
    }

    /// `--spawn <name> -- [launch argv]`; the name is free of the dir's live
    /// sessions and records (a record of that name would be overwritten). QA #629
    /// sweep: "--" so a setting's command starting with "-" is never a dch flag.
    /// #847: `name` given (the window's form): used as is; the caller checked it (AgentNewSession.nameError).
    /// #847 D1.3: an interactive Claude gets `--name <name>` (naming), the island's New session too.
    /// #2063: `group`, the form's chosen group: `--group <group>` (dch 1.196.0; 1.202.0 for another Mac); nil, placed by pattern.
    static func newSessionArgs(folder: String, command: [String], taken: Set<String>, name: String? = nil,
                               group: String? = nil) -> [String] {
        let n = name ?? freeName(sessionName(folder: folder), taken: taken)
        return ["--spawn", n] + (group.map { ["--group", $0] } ?? []) + ["--"] + naming(command, name: n)
    }

    /// #2494: a dch shim's create argv for New session; the program's argv is named as dch's (`naming`).
    static func shimCreateArgs(_ name: String, command: [String], group: String?, cwd: String?) -> [String] {
        DchShimBackend.createArgs(name, argv: naming(command, name: name), group: group, cwd: cwd)
    }

    /// #847: the names a new session in `dir` must not take: its live sessions' and its records'.
    static func spawnTaken(dir: String, sessions: [AgentSession], history: [DchHistoryRecord]) -> Set<String> {
        Set(sessions.filter { $0.key.dir == dir }.map(\.name)).union(history.filter { $0.key.dir == dir }.map(\.name))
    }

    /// --spawn passes its env to the session: a Claude Code identity in it
    /// would make the child Claude think it runs inside the caller's. #2707: the rule is ProsperDCH's now (a host
    /// engine's new sessions strip the same keys); this name forwards.
    static func spawnEnv(_ env: [String: String]) -> [String: String] { SessionActions.stripIdentity(env) }

    /// --spawn has no --json. #580 (QA #452 L1): a program that cannot be executed
    /// prints "dch: <name>: <cmd>: <reason>", then "dch: failed to spawn session":
    /// the last "dch: <name>: " line says why; else the last line.
    static func spawnText(_ r: DchActionResult, name: String) -> String? {
        if r.status == 0 { return nil }
        // #2063: `dch: --group: no group <g> in the config (no_group)`: the picked group went meanwhile; nothing spawned.
        if r.text.contains(where: { $0.hasSuffix("(no_group)") }) { return "New session failed: " + noGroupText }
        let line = r.text.last { $0.hasPrefix("dch: \(name): ") } ?? r.line
        return line.isEmpty ? "New session failed (exit \(r.status))" : "New session failed: \(line)"
    }

    // MARK: - Action results

    /// The one place a verb's output becomes a result: #580's --json objects
    /// (a line that does not decode is text, never an error) and the other lines.
    static func actionResult(status: Int32, output: Data, stopped: Bool = false) -> DchActionResult {
        var r = DchActionResult(status: status, stopped: stopped)
        for l in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let line = l.trimmingCharacters(in: .whitespaces)
            if let o = jsonLine(line) { r.json.append(o) } else if !line.isEmpty { r.text.append(line) }
        }
        return r
    }

    static let resumingText = "Resuming…"
    /// #585: shown only with n > 0 records reviveAllTakes.
    static func resumeAllLabel(_ n: Int) -> String { "Resume interrupted (\(n))" }
    /// #669: a History row's icon and VoiceOver action, and the header's choice next to Resume interrupted.
    /// #747: also the row's right-click menu item (one action, one name).
    static let resumeNoMessageLabel = "Resume (no message)"
    /// #1069 (QA #742 INFO-1): the row's two resume icons differ in shape, not only filled or hollow.
    static let resumeWithMessageSymbol = "play.fill"
    static let resumeNoMessageSymbol = "forward.end"
    /// #742: a row click is dch's own `--revive`, which types its carry-on message
    /// ("resume all work. This session ended … Re-read your ledger and task list, …").
    /// The row's menu items, its play.fill icon and its tooltip name both kinds.
    static let resumeLabel = "Resume"
    static let resumeWithMessageHelp = "Resume with dch's carry-on message"
    static let resumeAllNoMessageLabel = "(no message)"
    static func resumeAllNoMessageAccessibility(_ n: Int) -> String { "Resume interrupted (\(n)) without the message" }
    /// QA #445 I2: `--revive --all` takes every abnormal end, not only signals.
    /// #580: never a stopped or closed session (dch skips them).
    static let resumeAllHelp = "Brings back the sessions that ended on a signal, crashed, exited with an error "
        + "or vanished (a reboot) in the last 3 days, after running at least 5 minutes. Closed, stopped and "
        + "cleanly exited sessions come back only from their own row"

    /// The env every control verb runs with: listEnv (DCH_SOCKET_DIR, no
    /// DCH_SESSION) plus the user's PATH. QA #445 M1: under launchd the PATH is
    /// /usr/bin:/bin:/usr/sbin:/sbin, and a revived record whose argv[0] is a
    /// bare "headroom" or "claude" dies at once while dch prints "revived".
    /// #579's --spawn uses it too, with spawnEnv on top. `login`: LoginPath.read(), nil
    /// when the probe failed (the well-known dirs go in front of the process PATH).
    static func controlEnv(dir: String, login: String?,
                           base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = DchCommand.withColour(listEnv(dir: dir, base: base))   // #1266: sessions this env starts draw 24-bit
        env["PATH"] = LoginPath.path(login: login, process: base["PATH"] ?? "",
                                     home: base["HOME"] ?? NSHomeDirectory())
        return env
    }
}

/// #3534: where DchActionRunner reads the time and leaves its limits; a test gives one it steps itself.
struct DchActionClock: Sendable {
    var now: @Sendable () -> DispatchTime
    var at: @Sendable (_ due: DispatchTime, _ body: @escaping @Sendable () -> Void) -> Void

    static let live = DchActionClock(now: { .now() }, at: { DispatchQueue.global(qos: .utility).asyncAfter(deadline: $0, execute: $1) })
}

/// #578: runs the long dch verbs, one per row at a time, off main. The verb is
/// just its args: Resume, Restart and New session (#579), Stop (#580). `key.name == ""`
/// stands for a whole socket dir (`--revive --all`, Restart all, Stop all): it and
/// any row of its dir exclude each other. A busy request is refused, never queued.
/// #672: the bound is an idle bound, the longest silence allowed; each output chunk
/// restarts it, so a long `--all` batch that keeps reporting is never cut off.
/// #2812: it does not run while a session waits in dch's restart queue (its newest line is the phase "queued").
final class DchActionRunner: @unchecked Sendable {
    /// A revive waits up to dch's DCH_AGENT_STEP_MS (60 s) per agent step.
    static let bound: TimeInterval = 300
    /// #579: a restart waits up to DCH_AGENT_TIMEOUT_MS (10 min) for its agents
    /// to pause, then up to DCH_AGENT_STEP_MS per step. #580: --stop waits the same.
    static let restartBound: TimeInterval = 900
    /// #584: `--say` waits up to 30 s for its paste, then re-presses Enter (AgentPromptIO.sayTimeout).
    static let messageBound: TimeInterval = 60
    /// #990 (QA #512 INFO-1): the absolute ceiling, from the start, for a dch that never stops writing.
    /// The longest real action, Restart all or Stop all, waits up to DCH_AGENT_TIMEOUT_MS (10 min) for
    /// its agents to pause, then DCH_AGENT_STEP_MS (60 s) per step: about 14 min; this is about 4x that.
    static let ceiling: TimeInterval = 3600
    /// #2812: the ceiling, also from the start, of a job that printed "queued" at least once: dch relaunches at most
    /// three agents at a time over all its processes and sets the wait no limit of its own.
    static let queuedCeiling: TimeInterval = 4 * 3600
    /// #591 r2 (QA #462 M2): the one runner the island's buttons and the phone's
    /// verbs share, so a phone job and an island job on one row or dir exclude each other.
    static let shared = DchActionRunner()

    /// Starts the process in `cwd` (nil: ours), reports its pid and each output
    /// chunk as it comes, waits for it: (exit code, stdout+stderr).
    typealias Launch = @Sendable (_ path: String, _ args: [String], _ env: [String: String], _ cwd: String?,
                                  _ onPid: @escaping @Sendable (pid_t) -> Void,
                                  _ onOutput: @escaping @Sendable (Data) -> Void) -> (status: Int32, out: Data)

    /// #1380: as Launch, plus `onExit`, called when the process has exited (before the reap is reported).
    typealias LaunchExit = @Sendable (_ path: String, _ args: [String], _ env: [String: String], _ cwd: String?,
                                      _ onPid: @escaping @Sendable (pid_t) -> Void,
                                      _ onOutput: @escaping @Sendable (Data) -> Void,
                                      _ onExit: @escaping @Sendable () -> Void) -> (status: Int32, out: Data)

    /// #3669: as LaunchExit, plus the child's whole stdin (nil: none, as before): a message's text.
    typealias LaunchInput = @Sendable (_ path: String, _ args: [String], _ env: [String: String], _ cwd: String?, _ stdin: Data?,
                                       _ onPid: @escaping @Sendable (pid_t) -> Void,
                                       _ onOutput: @escaping @Sendable (Data) -> Void,
                                       _ onExit: @escaping @Sendable () -> Void) -> (status: Int32, out: Data)

    private final class Job: @unchecked Sendable {   // touched under `lock` only
        var exited = false   // #1380: the process is reaped: its pid is never signalled again
        var yields = false   // #744: a Stop or Restart, which a Kill may cut through
        var pid: pid_t?
        var cancelled = false
        var cause: DchCancelCause?   // #2813: the first cancel's
        var signalled = false
        var lastOutput: DispatchTime   // #672: the idle bound counts from here
        var killed: Set<String> = []   // #750: DchActionResult.killed
        var waiting: Set<String> = []   // #2812: the sessions whose newest line is the phase "queued"
        var queued = false   // #2812: one was, at least once
        var idleOff = false   // #2812: the idle bound ran out while one waited; the line that ends the last wait re-arms it
        init(at now: DispatchTime) { lastOutput = now }
    }

    private let lock = NSLock()
    private var jobs: [AgentSessionKey: Job] = [:]
    /// #744 (QA #572 INFO-1): Kills, apart from `jobs`: one may run beside its row's
    /// (or its dir's) Stop or Restart, as dch -k only SIGTERMs the master.
    private var kills: [AgentSessionKey: Job] = [:]
    /// #1314 (R990-n1): the sessions a window answer, key sequence or Always allow check holds (the island's
    /// inFlight, mirrored): a start on one is refused like a busy one; a Kill still cuts through (#744: the user's escape).
    private var held: Set<AgentSessionKey> = []
    /// #991 (QA #579 INFO-1): a dir job reaped while a Kill on a row of its dir still ran: its `done`,
    /// run once the dir's last Kill reaps, so a Kill that worked there counts in its `killed`.
    private var parked: [(dir: String, job: Job, finish: @Sendable () -> Void)] = []
    private let bound: TimeInterval
    private let ceiling: TimeInterval
    private let queuedCeiling: TimeInterval
    private let clock: DchActionClock
    private let launch: LaunchInput
    /// #3304: the version of the dch at a path, for a --revive of a name with ":" (DchHere.call). #3669: and for a --say (DchSay).
    private let version: @Sendable (String) -> [Int]?
    private let signal: @Sendable (pid_t) -> Void

    init(bound: TimeInterval = DchActionRunner.bound, ceiling: TimeInterval = DchActionRunner.ceiling,
         queuedCeiling: TimeInterval = DchActionRunner.queuedCeiling, clock: DchActionClock = .live,
         launch: Launch? = nil, launchExit: LaunchExit? = nil, launchInput: LaunchInput? = nil,
         version: @escaping @Sendable (String) -> [Int]? = { NSClassFromString("XCTestCase") == nil ? DchCommand.probedVersion($0) : nil },
         signal: @escaping @Sendable (pid_t) -> Void = { _ = Darwin.kill($0, SIGTERM) }) {
        self.bound = bound
        self.ceiling = ceiling
        self.queuedCeiling = queuedCeiling
        self.clock = clock
        self.version = version
        // A `launch` seam never reports an exit: its job is reaped when it returns, as before #1380.
        if let launchInput {
            self.launch = launchInput
        } else if let launchExit {
            self.launch = { @Sendable path, args, env, cwd, _, onPid, onOutput, onExit in launchExit(path, args, env, cwd, onPid, onOutput, onExit) }
        } else if let launch {
            self.launch = { @Sendable path, args, env, cwd, _, onPid, onOutput, _ in launch(path, args, env, cwd, onPid, onOutput) }
        } else {
            self.launch = { @Sendable path, args, env, cwd, stdin, onPid, onOutput, onExit in
                let r = DchCommand.runCapturingBoth(args: args, env: env, path: path, merge: true, cwd: cwd,
                                                    onPid: onPid, onOutput: onOutput, onExit: onExit,
                                                    stdin: stdin, stdinLimit: DchSay.maxBytes)
                return (r.status, r.out)
            }
        }
        self.signal = signal
    }

    func isBusy(_ key: AgentSessionKey) -> Bool { lock.withLock { conflicts(key) } }

    private func conflicts(_ key: AgentSessionKey) -> Bool {
        jobs[key] != nil || jobs[AgentSessionKey(dir: key.dir, name: "")] != nil || kills[key] != nil
            || (key.name.isEmpty && (jobs.keys.contains { $0.dir == key.dir } || kills.keys.contains { $0.dir == key.dir }))
    }

    /// #750 (QA #576 INFO-1): a Kill on the key would be refused now.
    func isKillBusy(_ key: AgentSessionKey) -> Bool { lock.withLock { killConflicts(key) } }

    /// #744: a Kill refuses a second Kill on its row, and any job but a Stop or Restart on the row or its dir.
    private func killConflicts(_ key: AgentSessionKey) -> Bool {
        kills[key] != nil || [key, AgentSessionKey(dir: key.dir, name: "")].contains { jobs[$0].map { !$0.yields } ?? false }
    }

    /// #1314: hold or free a session for a window action; only the island's inFlight sets these.
    func hold(_ key: AgentSessionKey) { lock.withLock { _ = held.insert(key) } }
    func release(_ key: AgentSessionKey) { lock.withLock { _ = held.remove(key) } }

    /// #744: a job of the key's own (a dir-wide one for `(dir, "")`), not one of its rows.
    func hasJob(_ key: AgentSessionKey) -> Bool { lock.withLock { jobs[key] != nil } }

    /// false: the row (or its dir's --all) is busy and nothing ran. `done` runs
    /// on the runner's thread once the process has exited.
    /// `env` is built on the job's thread (it may probe the login shell).
    /// #579: `cwd` for --spawn, `bound` overrides the runner's, and `onLine` gets
    /// each non-empty output line (trimmed) as it comes, all before `done`.
    /// #744: `yields` marks a Stop or Restart, which a `kill` job may run beside.
    /// #584 r2: `prepare` runs on the job's thread, under its hold, before the launch: the argv to run
    /// (nil: nothing runs) and lines of its own, read as if dch had printed them first (a guard's skips).
    /// #1311 (QA #462 L-B): `alias`, a Resume --as's new name, is held beside `key` for the job's life: a start
    /// on either is refused, isBusy and cancel reach the job by either, the reap frees both. Not for a Kill.
    /// #1314: a held `key` or `alias` refuses a start but a Kill's; so does, for a dir-wide job, a held one of
    /// `rows`, the session names it acts on (Stop all's names, Restart all's live rows; empty: none).
    @discardableResult
    func start(_ key: AgentSessionKey, alias: AgentSessionKey? = nil, rows: [String] = [], path: String, args: [String], cwd: String? = nil,
               bound: TimeInterval? = nil, yields: Bool = false, kill: Bool = false,
               env: @escaping @Sendable () -> [String: String], onLine: (@Sendable (String) -> Void)? = nil,
               prepare: (@Sendable () -> (args: [String]?, out: Data))? = nil,
               done: @escaping @Sendable (DchActionResult) -> Void) -> Bool {
        let job = Job(at: clock.now()), keys: Set<AgentSessionKey> = kill ? [key] : Set([key] + [alias].compactMap { $0 })
        guard lock.withLock({ () -> Bool in
            guard !(kill ? killConflicts(key) : keys.contains { conflicts($0) || held.contains($0) }) else { return false }
            guard kill || !rows.contains(where: { held.contains(AgentSessionKey(dir: key.dir, name: $0)) }) else { return false }
            job.yields = yields
            if kill { kills[key] = job } else { for k in keys { jobs[k] = job } }
            return true
        }) else { return false }
        let launch = launch, version = version, lines = LineSplitter(onLine), limit = bound ?? self.bound
        let queue = LineSplitter { [weak self] in self?.noteQueue($0, job, bound: limit) }
        DispatchQueue.global(qos: .utility).async { [self] in
            let prepared: (args: [String]?, out: Data) = prepare?() ?? (args, Data())
            let pre = prepared.out
            lines.add(pre)
            // #1104: a job cancelled while `prepare` ran launches nothing and reads cancelled; the idle bound
            // counts from the launch, so prepare's own time (a Message's screen reads) is not the say's.
            let go = lock.withLock { () -> Bool in
                job.lastOutput = self.clock.now()
                return !job.cancelled
            }
            // #3298, #3304: a name with ":" stays on this Mac
            let call = (go ? prepared.args : nil).map { DchHere.call($0, env(), dir: key.dir, version: { version(path) }) }
            func run(_ args: [String], _ env: [String: String], _ stdin: Data?) -> (status: Int32, out: Data) { launch(path, args, env, cwd, stdin, { pid in
                // Cancelled before the pid was known: its one SIGTERM goes now.
                let late = self.lock.withLock { () -> pid_t? in
                    job.pid = pid
                    return job.cancelled ? self.claimSignal(job) : nil
                }
                if let late { self.signal(late) }
            }, { chunk in
                self.lock.withLock { job.lastOutput = self.clock.now() }
                queue.add(chunk)
                lines.add(chunk)
            }, { self.lock.withLock { job.exited = true } }) }
            var r = (status: Int32(0), out: Data())
            if let call, let piped = DchSay.piped(call.args, version: { version(path) }) {   // #3669: a message's text on dch's stdin
                r = run(piped.args, piped.env(call.env), piped.stdin)
                // Only exit 6 says that an older dch or Prosper there was sent nothing: then once in today's form, if that takes it.
                if call.args.first == "--host", DchSay.unsupported(r.status, r.out),
                   SessionTalkCard.wired(call.args.last ?? "") <= SessionTalkCard.farCap, again(job) {
                    lines.flush()
                    r = run(call.args, call.env, nil)
                }
            } else if let call {
                r = run(call.args, call.env, nil)
            }
            lines.flush()
            var result = AgentIsland.actionResult(status: r.status, output: pre + r.out)
            let (parks, resume) = lock.withLock { () -> (Bool, [@Sendable () -> Void]) in
                if kill { kills[key] = nil } else { for k in keys { jobs[k] = nil } }
                job.pid = nil   // reaped: never signalled again (the pid may be reused)
                result.stopped = job.cancelled
                result.cancelledBy = job.cause
                // #750 (QA #576 INFO-2): a Kill that worked marks the dir's Stop all or Restart all it
                // cut through, in the same lock as its reap (a row's own job reads no tally); #991: a parked one too.
                if kill, AgentIsland.killed(result) {
                    jobs[AgentSessionKey(dir: key.dir, name: "")]?.killed.insert(key.name)
                    jobs[key]?.killed.insert(key.name)   // #1328: the row's own Stop or Restart too
                    for p in parked where p.dir == key.dir { p.job.killed.insert(key.name) }
                }
                if kill {
                    guard !kills.keys.contains(where: { $0.dir == key.dir }) else { return (false, []) }
                    let mine = parked.filter { $0.dir == key.dir }.map(\.finish)
                    parked.removeAll { $0.dir == key.dir }
                    return (false, mine)
                }
                // #991 (QA #579 INFO-1): a dir job reaped before a Kill in its dir: done waits for that Kill.
                guard key.name.isEmpty, kills.keys.contains(where: { $0.dir == key.dir }) else {
                    result.killed = job.killed
                    return (false, [])
                }
                let parkedResult = result
                parked.append((key.dir, job, { [self] in
                    var r = parkedResult
                    r.killed = lock.withLock { job.killed }
                    done(r)
                }))
                return (true, [])
            }
            if !parks { done(result) }
            resume.forEach { $0() }
        }
        arm(job, bound: limit)
        // #990: the same one-SIGTERM cancel as the idle bound; after the reap it signals nothing.
        // #2812: a job that has printed "queued" by then ends at queuedCeiling instead.
        let begun = clock.now(), late = begun + queuedCeiling
        clock.at(begun + ceiling) { [weak self] in
            guard let self else { return }
            guard self.lock.withLock({ job.queued }) else { return self.cancel(job, .ceiling(self.ceiling)) }
            self.clock.at(late) { [weak self, limit = self.queuedCeiling] in self?.cancel(job, .ceiling(limit)) }
        }
        return true
    }

    /// #3669: `job` may run a second process, its first one reaped: false once it was cancelled.
    private func again(_ job: Job) -> Bool {
        lock.withLock {
            guard !job.cancelled else { return false }
            (job.pid, job.exited, job.lastOutput) = (nil, false, clock.now())
            return true
        }
    }

    /// #2812: one complete output line: "queued" starts its session's wait, that session's next phase or result ends it.
    /// JSON is decoded only for a line that holds the word, or while a session waits.
    private func noteQueue(_ line: String, _ job: Job, bound: TimeInterval) {
        guard line.contains(AgentIsland.queuedPhase) || lock.withLock({ !job.waiting.isEmpty }),
              let o = AgentIsland.jsonLine(line) else { return }
        let rearm = lock.withLock { () -> Bool in
            if o.phase == AgentIsland.queuedPhase {
                job.waiting.insert(o.name)
                job.queued = true
            } else {
                job.waiting.remove(o.name)
            }
            guard job.idleOff, job.waiting.isEmpty else { return false }
            job.idleOff = false
            return true
        }
        if rearm { arm(job, bound: bound) }
    }

    /// #672: fires `bound` after the last output; output since re-arms it, else
    /// it cancels. After the reap the silence runs out and that cancel signals
    /// nothing (claimSignal), which ends the chain.
    /// #2812: while a session waits in the queue it does neither; noteQueue re-arms it.
    private func arm(_ job: Job, bound: TimeInterval) {
        let due = lock.withLock { job.lastOutput + bound }
        clock.at(due) { [weak self] in
            guard let self else { return }
            let (off, more) = self.lock.withLock { () -> (Bool, Bool) in
                job.idleOff = !job.waiting.isEmpty
                return (job.idleOff, job.lastOutput + bound > due)
            }
            if off { return }
            if more { self.arm(job, bound: bound) } else { self.cancel(job, .silence(bound)) }
        }
    }

    /// Exactly one SIGTERM to the recorded dch client pid; the job's own wait
    /// carries on until it exits. Never SIGKILL and never a second signal: a
    /// second one can leave agents paused. The idle bound expiring cancels too.
    func cancel(_ key: AgentSessionKey) {
        guard let job = lock.withLock({ jobs[key] }) else { return }
        cancel(job, .asked)
    }

    private func cancel(_ job: Job, _ cause: DchCancelCause) {
        let pid = lock.withLock { () -> pid_t? in
            if job.cause == nil { job.cause = cause }
            job.cancelled = true
            return claimSignal(job)
        }
        if let pid { signal(pid) }
    }

    /// Under `lock`: the pid to signal, at most once per job; nil before the pid is known or after the reap.
    private func claimSignal(_ job: Job) -> pid_t? {
        guard !job.signalled, !job.exited, let pid = job.pid else { return nil }
        job.signalled = true
        return pid
    }
}

/// Output chunks into lines for `DchActionRunner.start`'s `onLine` and its noteQueue. Bytes are
/// buffered until a newline, so a multi-byte character split across chunks
/// decodes whole. Touched only on the job's thread.
private final class LineSplitter: @unchecked Sendable {
    private var buf = Data()
    private let onLine: (@Sendable (String) -> Void)?

    init(_ onLine: (@Sendable (String) -> Void)?) { self.onLine = onLine }

    func add(_ chunk: Data) {
        guard onLine != nil else { return }
        buf.append(chunk)
        while let nl = buf.firstIndex(of: 0x0A) {
            emit(buf[buf.startIndex..<nl])
            buf = Data(buf[(nl + 1)...])
        }
    }

    /// The last line when it had no newline.
    func flush() {
        emit(buf)
        buf = Data()
    }

    private func emit(_ bytes: Data) {
        let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        if !line.isEmpty { onLine?(line) }
    }
}
