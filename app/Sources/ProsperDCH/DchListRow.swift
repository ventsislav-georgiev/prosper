// dch session list rows (#2642 2c: moved out of DchConnection.swift, no UI): the `--ls-json` decode the session
// backend, Agent Island and Remote Terminal share. #2689: in ProsperDCH, `package` access.

import Foundation
import ProsperEngineKernel

// MARK: - Session list rows

/// #792: `--ls-json`'s per-row "auto_allowed" {at, title}: when (epoch seconds) and which
/// dialog the master's auto-allow answered last. nil for null, absent or malformed.
package struct DchAutoAllowed: Equatable, Sendable {
    package let at: Int
    package let title: String

    package init(at: Int, title: String) { (self.at, self.title) = (at, title) }

    package init?(json: Any?) {
        guard let o = json as? [String: Any], let at = o["at"] as? Int, let title = o["title"] as? String else { return nil }
        (self.at, self.title) = (at, title)
    }
}

/// One `dch --ls-json` (or `-lj`) row: the one decode Agent Island and Remote
/// Terminal share. `meta`/`metaEpoch` are dch 1.22+; older dch omits them (nil, 0).
package struct DchListRow: Equatable, Sendable {
    package let name: String
    package let alias: String
    package let activityEpoch: Int
    package let state: String
    package let agents: Int
    package var meta: DchSessionMeta? = nil
    /// When the meta's content last changed (not liveness); 0 = unknown.
    package var metaEpoch: Int = 0
    /// #578: the dch version of the master serving it; "" from a master too old to say.
    package var version: String = ""
    /// #792: the prompt the master's own auto-allow answered last (dch 1.29.2+), nil when none.
    package var autoAllowed: DchAutoAllowed? = nil
    /// #877: dch 1.52's `cwd` (dch #115), the session's start dir from its live history record; "" when
    /// dch has none (no record, an ended one, an older dch: `null` or no key).
    package var cwd: String = ""
    /// #1210: `harness`, the Claude Code or Codex session title dch prints (1.9+), "" when none. Matched
    /// by the Sidekicks split as dch's picker does (1.32+), never shown in place of a set alias.
    package var harness: String = ""
    /// #1519: the Mac row's model label and effort when they differ from the Default's (AgentIslandRowDetails.modelEffort); "" = none.
    package var model: String = ""
    package var effort: String = ""
    /// The label is AgentModelEffort's id (at most maxModelLength bytes) shortened; outside text still, so capped on the wire.
    package static let maxModelBytes = DchModelLimits.maxModelLength
    /// dch reads a title from a record under 8192 bytes, and json_quote may turn each byte into U+FFFD
    /// (3 bytes): a longer one is not dch's, so it is dropped, never matched.
    package static let maxHarnessBytes = 3 * 8191
    /// #1467 m1: the sub-agent count kept from dch's unbounded `agents`, so a sum over every session cannot overflow.
    package static let maxAgents = 9_999
    /// #2087: dch 1.195's `subagents` (files-based, so it holds while Claude Code's agent panel is hidden or covered,
    /// unlike the panel-scraped `agents`): the entries whose state is "running" or, #2130 (dch 1.218.0), "background" (the turn ended but a background shell still runs); nil when the key is not an array (an
    /// older dch, a non-Claude or --remote row), so the caller falls back to `agents`. A non-object entry or a
    /// non-string state, or any other state, is not live.
    package static func runningSubagents(_ v: Any?) -> Int? {
        (v as? [Any]).map { $0.lazy.filter { let s = ($0 as? [String: Any])?["state"] as? String; return s == "running" || s == "background" }.count }
    }
    /// #2146: dch 1.195's `subagents` (DchSubagent.list), every state, in dch's order; nil when the key is not an array (an
    /// older dch, a non-Claude or --remote row): the X-ray Agents tab says it does not know. runningSubagents counts the same array.
    package var subagents: [DchSubagent]? = nil
    /// #2222: dch 1.232.0's `viewing` (DchListRow.viewing(_:)): the agentId Claude Code's main view shows, "main" for the
    /// main conversation; nil when the key is left out (unknown, an older dch) or not a clean short string.
    package var viewing: String? = nil
    /// #1558: dch 1.101's `shells` (DchShell.list), newest first; nil when the key is left out (an older dch, no Claude,
    /// a --remote row): the row stays as before.
    package var shells: [DchShell]? = nil
    /// #1996: dch 1.182's `agent` (DchListRow.agent(_:)): "claude", "codex", "" when dch says neither runs, nil when
    /// the key is left out (an older dch, a --remote row from a host before 1.182).
    package var agent: String? = nil
    /// #2062: dch 1.196's `group` (effective: its manual group while that config group exists, else the first pattern match)
    /// and `group_manual` (the stored one), as `groupName(_:)` reads them; nil when the key is left out (an older dch).
    package var group: String? = nil
    package var groupManual: String? = nil
    /// #2138: dch 1.217's `questions` (dch #755): the session's open (pending) questions_command rows; nil when the key is
    /// left out (no questions_command, before dch's first background run, an older dch) or not a whole number >= 0.
    package var questions: Int? = nil
    /// #2138: the cap on `questions`, as maxAgents caps `agents`.
    package static let maxQuestions = 9_999
    /// #2159: dch 1.223's `schedules` (dch #766): the session's scheduled-task count, same contract as `questions`; nil when
    /// the key is left out or not a whole number >= 0. Only the phone's wire carries it (the Mac reads its own --schedules).
    package var schedules: Int? = nil
    /// #2802: dch 1.291's `relaunch` and `prompt`, each a word Prosper knows; nil for null, a key left out, another
    /// JSON type, "" and for `relaunch` a later dch's word: the row then reads as before. #2817: a later `prompt` word
    /// is `unknown`.
    package var relaunch: Relaunch? = nil
    package var prompt: Prompt? = nil

    /// #2802: a respawned program that drew nothing yet, or an agent a restart relaunched twice that never drew.
    package enum Relaunch: String, Equatable, Sendable { case relaunching, neverDrew = "never_drew" }
    /// #2802: the Claude Code startup question on screen: its folder trust, or a resumed conversation's model switch.
    /// #2817: or its "Resume from summary" menu; `unknown` is any other word, a startup prompt that waits for the person.
    package enum Prompt: String, Equatable, Sendable {
        case trust, modelSwitch = "model_switch", resumeSummary = "resume_summary", unknown

        /// #2817: dch's word; nil for "". The word of an unknown one is outside text and is not kept.
        package init?(word: String) {
            if word.isEmpty { return nil }
            self = Prompt(rawValue: word) ?? .unknown
        }
    }

    /// #2790: dch 1.293's `block`: a session a program spawned with --block; nil for an ordinary session (null), an older dch
    /// (no key), another JSON type and an empty type.
    package var block: Block? = nil

    /// #2790: `type` and `title` are outside text, cleaned here (OutsideText.shown, 120), so every place that draws them has
    /// the clean one; `beside` is a session name, matched and never drawn, so it stays as dch gave it ("" when not given).
    package struct Block: Equatable, Sendable {
        package let type: String, title: String, beside: String
        package static let maxText = 120

        package init?(type: String, title: String = "", beside: String = "") {
            func text(_ s: String) -> String { OutsideText.shown(s, max: Self.maxText).trimmingCharacters(in: .whitespaces) }
            (self.type, self.title, self.beside) = (text(type), text(title), beside)
            if self.type.isEmpty { return nil }
        }

        package init?(json: Any?) {
            guard let o = json as? [String: Any], let type = o["type"] as? String else { return nil }
            self.init(type: type, title: o["title"] as? String ?? "", beside: o["beside"] as? String ?? "")
        }
    }

    /// #2866: dch's `state_reason`, why the session is in its state (dch 1.299.1: the question or prompt of a blocked one, a
    /// failed turn's error on an idle one, "compacting" on a working one; 1.319.0: "shell", "agent" or "monitor" on an idle one that left that running), as `line(_:)` reads it. A --remote row has no key.
    package var stateReason: String? = nil
    /// #1135/#3342: dch 1.63's `claude_foreground`, read here only: false while the session's Claude is suspended or in the
    /// background; nil when the key is left out (no Claude, an older dch) or not a JSON true or false (DchSubagent.jsonBool).
    package var claudeForeground: Bool? = nil
    /// #2866: dch 1.298's `program_status`, what the program itself reported last (OSC 7501); nil for null, no key (an older
    /// dch, a --remote row) and another JSON type. It may outlive its program: `state` stays the session's state.
    package var programStatus: ProgramStatus? = nil

    /// #2866: `progress`, `children` and `app` are left out: nothing reads them, and the first two change often.
    package struct ProgramStatus: Equatable, Sendable {
        /// As Prompt: `unknown` is a later dch's word, which is not kept.
        package enum State: String, Equatable, Sendable { case idle, working, done, blocked, error, unknown }
        /// What a blocked program needs.
        package enum Kind: String, Equatable, Sendable { case permission, question, auth, unknown }
        package let state: State?, kind: Kind?
        /// The program's own line, outside text: cleaned here (`line(_:)`), shown as plain text only.
        package let msg: String?
        /// Epoch seconds of the last report that changed `state`, `kind` or `msg`; nil when not a whole number above 0.
        package let since: Int?

        package init(state: State?, kind: Kind? = nil, msg: String? = nil, since: Int? = nil) {
            (self.state, self.kind, self.msg, self.since) = (state, kind, DchListRow.line(msg), since)
        }

        /// Each value is read on its own: null, no key, another JSON type or "" is nil for that one. An object with none of
        /// the four says nothing: nil.
        package init?(json: Any?) {
            guard let o = json as? [String: Any] else { return nil }
            func word<W: RawRepresentable>(_ v: Any?, else unknown: W) -> W? where W.RawValue == String {
                (v as? String).flatMap { $0.isEmpty ? nil : W(rawValue: $0) ?? unknown }
            }
            self.init(state: word(o["state"], else: .unknown), kind: word(o["kind"], else: .unknown),
                      msg: o["msg"] as? String, since: DchListRow.wholeNumber(o["since"]).flatMap { $0 > 0 ? $0 : nil })
            if state == nil, kind == nil, msg == nil, since == nil { return nil }
        }
    }

    /// #3227: dch 1.311's `usage`: what the session's agent used in the last 24 hours, per model; nil for no key (not known: an
    /// older dch, nothing measured yet, a record) and for one that is not whole. Only the Account Pool's target reads the
    /// counts, to weigh them; the rest of Prosper hands the value on.
    package var usage: Usage? = nil

    /// #3227: outside data, all or nothing: one missing, wrong or absurd value anywhere in it and the whole is nil (a part of
    /// the use would look like less use); the row stays. `models` empty: known, and nothing used.
    package struct Usage: Equatable, Sendable {
        /// Whose transcript it is from, which says how it is weighed; a later dch's word is not known.
        package enum Source: String, Equatable, Sendable { case claude, codex }

        package struct Model: Equatable, Sendable {
            package let name: String
            /// Tokens; `input` is without the cached ones.
            package let input: Int, output: Int, cacheRead: Int, cacheWrite5m: Int, cacheWrite1h: Int

            package init(name: String, input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite5m: Int = 0, cacheWrite1h: Int = 0) {
                (self.name, self.input, self.output, self.cacheRead) = (name, input, output, cacheRead)
                (self.cacheWrite5m, self.cacheWrite1h) = (cacheWrite5m, cacheWrite1h)
            }

            /// The cache writes are two counts, or one `cache_write` when the transcript does not tell them apart (taken as
            /// 5 minutes); Codex has none.
            init?(json: Any?, source: Source) {
                guard let o = json as? [String: Any], let name = o["model"] as? String, name.utf8.count <= Usage.maxName else { return nil }
                func count(_ key: String) -> Int? { DchListRow.wholeNumber(o[key]).flatMap { $0 <= Usage.maxCount ? $0 : nil } }
                guard let input = count("input"), let output = count("output"), let read = count("cache_read") else { return nil }
                let writes: (Int, Int)
                if o["cache_write_5m"] != nil || o["cache_write_1h"] != nil {
                    guard let short = count("cache_write_5m"), let long = count("cache_write_1h") else { return nil }
                    writes = (short, long)
                } else if o["cache_write"] != nil {
                    guard let one = count("cache_write") else { return nil }
                    writes = (one, 0)
                } else {
                    guard source == .codex else { return nil }
                    writes = (0, 0)
                }
                self.init(name: name, input: input, output: output, cacheRead: read, cacheWrite5m: writes.0, cacheWrite1h: writes.1)
            }
        }

        package let source: Source
        package let models: [Model]

        /// The one window that can be compared with the pool's own files.
        package static let window = 86_400
        package static let maxModels = 32, maxName = 128
        /// The pool's own bound on a count.
        package static let maxCount = 1_000_000_000_000
        /// The year 9999 in epoch seconds.
        package static let maxEpoch = 253_402_300_799

        package init(source: Source, models: [Model]) { (self.source, self.models) = (source, models) }

        /// `at` is checked and not kept: it moves each minute, and dch takes the key away when it is old.
        package init?(json: Any?) {
            guard let o = json as? [String: Any], DchListRow.wholeNumber(o["window_s"]) == Self.window,
                  let at = DchListRow.wholeNumber(o["at"]), at > 0, at <= Self.maxEpoch,
                  let source = (o["source"] as? String).flatMap(Source.init(rawValue:)),
                  let list = o["models"] as? [Any], list.count <= Self.maxModels else { return nil }
            let models = list.compactMap { Model(json: $0, source: source) }
            guard models.count == list.count else { return nil }
            self.init(source: source, models: models)
        }
    }

    /// #2866: the cap on `state_reason` and a report's `msg`, in characters; dch's own cap on a `msg` is 200 bytes.
    package static let maxLine = 200
    /// #2866: outside text as one clean line (OutsideText.shown: no control, line or bidi character), at most maxLine
    /// characters; nil when it is not a string or nothing of it can be seen.
    package static func line(_ v: Any?) -> String? {
        guard let s = v as? String else { return nil }
        let t = OutsideText.shown(s, max: maxLine).trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }

    /// #2689: the memberwise init, spelled out so ProsperApp (another module) builds a row as before.
    package init(name: String, alias: String, activityEpoch: Int, state: String, agents: Int, meta: DchSessionMeta? = nil,
                 metaEpoch: Int = 0, version: String = "", autoAllowed: DchAutoAllowed? = nil, cwd: String = "",
                 harness: String = "", model: String = "", effort: String = "", subagents: [DchSubagent]? = nil,
                 viewing: String? = nil, shells: [DchShell]? = nil, agent: String? = nil,
                 relaunch: Relaunch? = nil, prompt: Prompt? = nil, block: Block? = nil,
                 stateReason: String? = nil, claudeForeground: Bool? = nil, programStatus: ProgramStatus? = nil,
                 usage: Usage? = nil, group: String? = nil,
                 groupManual: String? = nil, questions: Int? = nil, schedules: Int? = nil) {
        (self.name, self.alias, self.activityEpoch, self.state, self.agents) = (name, alias, activityEpoch, state, agents)
        (self.meta, self.metaEpoch, self.version, self.autoAllowed, self.cwd) = (meta, metaEpoch, version, autoAllowed, cwd)
        (self.harness, self.model, self.effort, self.subagents, self.viewing) = (harness, model, effort, subagents, viewing)
        (self.shells, self.agent, self.group, self.groupManual) = (shells, agent, group, groupManual)
        (self.questions, self.schedules) = (questions, schedules)
        (self.relaunch, self.prompt, self.block) = (relaunch, prompt, block)
        (self.stateReason, self.claudeForeground, self.programStatus) = (stateReason, claudeForeground, programStatus)
        self.usage = usage
    }
    /// #2159: the cap on `schedules`, as maxQuestions.
    package static let maxSchedules = 9_999

    /// #2222: the cap on `viewing` (an agentId or "main"; dch's ids are far shorter).
    package static let maxViewing = 64
    /// #2222: a non-empty string of at most maxViewing characters that OutsideText.shown leaves whole (no control, format
    /// or other unseen scalar); anything else is nil, so the drawer falls back to Prosper's own last switch.
    package static func viewing(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty, s.count <= maxViewing, OutsideText.shown(s, max: maxViewing) == s else { return nil }
        return s
    }

    /// #2138: a JSON whole number >= 0, capped at maxQuestions; a bool, a float, a string, a negative number or no key is nil.
    package static func questionsCount(_ v: Any?) -> Int? {
        guard let i = wholeNumber(v) else { return nil }
        return min(i, maxQuestions)
    }

    /// #2866: questionsCount's rule without its cap: a JSON whole number >= 0 that fits an Int, else nil.
    package static func wholeNumber(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), !CFNumberIsFloatType(n),
              let i = v as? Int, i >= 0 else { return nil }
        return i
    }

    /// #2159: as questionsCount, capped at maxSchedules.
    package static func schedulesCount(_ v: Any?) -> Int? { questionsCount(v).map { min($0, maxSchedules) } }

    /// #2062: a group name; `null` (no group) or a name dch would not keep (outside text: SessionGroup.validName) is "";
    /// a key left out or of another JSON type is nil (dch did not say: the pattern places the row).
    package static func groupName(_ v: Any?) -> String? {
        if v is NSNull { return "" }
        guard let s = v as? String else { return nil }
        return DchGroupName.validName(s) ? s : ""
    }

    /// #1996: `null` or a word other than claude/codex is "" (dch looked: neither of the two runs); a key left out or
    /// of another JSON type is nil (dch did not say), so runsCodex falls back to the record.
    package static func agent(_ v: Any?) -> String? {
        if v is NSNull { return "" }
        guard let w = v as? String else { return nil }
        return w == "claude" || w == "codex" ? w : ""
    }

    /// #877: listResp's "cwd" as dch serve writes it (serve.c:340, :358-359, :374-378@v1.54.0): the
    /// string as dch gave it, unchecked (no absolute or trailing-slash rule), nil when empty or when its
    /// UTF-8 does not fit serve's cwd[512] with its NUL (512 bytes or more), so the key is left out.
    package var wireCwd: String? { cwd.isEmpty || cwd.utf8.count >= Self.maxCwdBytes ? nil : cwd }
    /// dch serve's `char cwd[512]` (serve.c:340@v1.54.0): bytes, the NUL included.
    package static let maxCwdBytes = 512

    /// The phone's `meta`/`meta_epoch` row keys, re-encoded from the decoded fields
    /// (never dch's raw JSON); empty when there is no meta or it holds no PR fact.
    /// The phone is a second untrusted-text consumer: only allowlisted PR URLs
    /// go out, repo/title truncated.
    package var metaWire: [String: Any] {
        guard let meta else { return [:] }
        var m: [String: Any] = [:]
        var prs: [String: Any] = [:]
        let open = meta.openPRs.compactMap { pr -> [String: Any]? in
            // repo/num come from the URL, not dch's fields, so the chip names what opens.
            guard let u = pr.pullURL else { return nil }
            let p = u.path.split(separator: "/")   // owner, repo, "pull", digits
            var o: [String: Any] = ["url": u.absoluteString, "repo": String("\(p[0])/\(p[1])".prefix(Self.maxRepoChars)),
                                    "title": String(String.UnicodeScalarView(pr.title.unicodeScalars.prefix(Self.maxTitleChars)))]
            if let n = Int(p[3]) { o["num"] = n }
            // #2266: the kit 0.4.5 counts, for the phone (#2269), each only when known.
            if let n = pr.approvals { o["approvals"] = n }
            if let n = pr.comments { o["comments"] = n }
            if let n = pr.threadsTotal { o["threads_total"] = n }
            // #2300: the status keys under dch's own names (readStatus); false draft/autoMerge/conflict stay out (= unknown).
            if let v = pr.ci { o["ci"] = v.rawValue }
            if let v = pr.review { o["review"] = v.rawValue }
            if let n = pr.threads { o["threads"] = n }
            if pr.draft { o["draft"] = true }
            if pr.conflict { o["mergeable"] = "conflict" }
            if pr.autoMerge { o["autoMerge"] = true }
            if !pr.approvers.isEmpty { o["approvers"] = pr.approvers }
            return o
        }
        // #2209: dch sent a prs object with no open PR at all: known empty, goes out as open [] so the phone can tell
        // "none" from "not reported". Judged on the list BEFORE the allowlist: a list the filter emptied is not "none".
        let knownEmpty = meta.hasPRs && meta.openPRs.isEmpty
        // No PR fact at all: no meta key, as with no meta. #2212: judged on dch's list, so PRs the allowlist all
        // dropped still go out as their count.
        guard !meta.openPRs.isEmpty || knownEmpty || meta.merged != nil || meta.openTotal != nil else { return [:] }
        // #2212: a list the allowlist emptied never goes out as open [] ("none"): the key stays out, and open_total
        // below carries the count, which the phone shows as "+N more open" with no rows.
        if !open.isEmpty || knownEmpty { prs["open"] = open }
        // #2212: rows dropped by the allowlist still count: open_total is never below dch's own list, so the phone's
        // count is not short. dch's open_total wins below (DchSessionMeta already raised it to the list).
        if open.count < meta.openPRs.count { prs["open_total"] = meta.openPRs.count }
        if let v = meta.openTotal { prs["open_total"] = v }
        if let v = meta.merged { prs["merged"] = v }
        if let v = meta.checked { prs["checked"] = v }   // #2300: epoch seconds
        m["prs"] = prs
        var w: [String: Any] = ["meta": m]
        if metaEpoch > 0 { w["meta_epoch"] = metaEpoch }
        return w
    }

    package static let maxRepoChars = 100
    /// Unicode scalars, not Characters: combining marks cannot grow a "200" title.
    package static let maxTitleChars = 200
}

/// #1558: one of dch 1.101's `--ls-json` `shells` (README.md:473@v1.101.0): a live Bash tool shell of the session's
/// Claude. Outside text: shown only through OutsideText.shown. pid and started together name one shell.
/// #2089: dch 1.203's Claude Code Monitor tasks are listed in the same array, marked `"monitor":true`.
package struct DchShell: Equatable, Sendable {
    /// #2089: nil for a monitor dch could not pair with its Monitor call (`"id":null`): counted and listed, never named
    /// to `dch --stop-shell`.
    package let id: String?
    package let pid: Int
    /// The process start, epoch seconds, from the kernel.
    package let started: Int
    /// At most 200 bytes from dch, controls already spaces.
    package let command: String
    /// Who started it, only when dch found the call in a transcript: .some(nil) the main conversation, .some(id) that
    /// subagent; nil: unknown (dch left the key out).
    package var agent: String?? = nil
    package var agentDescription: String? = nil
    /// The Bash call's own description; nil when dch left it out.
    package var description: String? = nil
    /// `"background":true`; false when dch left it out (unknown).
    package var background = false
    /// #2089: `"monitor":true` (a Claude Code Monitor task); a Bash shell never has the key.
    package var monitor = false
    /// #2052: the shell's `.output` file, read locally for its tail; nil unless an absolute path with no NUL, at most
    /// PATH_MAX bytes.
    package var output: String? = nil
    /// #2052: the process group, when dch gives it (the pid is not its leader); 1...Int32.max, else nil.
    package var pgid: Int? = nil

    /// dch cuts every text to 200 bytes between UTF-8 characters; three bytes each covers a U+FFFD per byte, as
    /// maxHarnessBytes does. A longer text is not dch's.
    package static let maxTextBytes = 3 * 200
    /// The shells kept per row (a bound on what one --ls-json row can make Prosper hold).
    package static let maxShells = 99

    /// nil when `json` is not an array (the key left out, or a wrong type: the row stays as with an older dch);
    /// an element that is not a whole shell is dropped, the rest kept in dch's order (newest first).
    package static func list(_ json: Any?) -> [DchShell]? {
        guard let a = json as? [Any] else { return nil }
        return Array(a.lazy.compactMap { DchShell(json: $0) }.prefix(maxShells))
    }

    package init(id: String?, pid: Int, started: Int, command: String, agent: String?? = nil, agentDescription: String? = nil,
         description: String? = nil, background: Bool = false, monitor: Bool = false, output: String? = nil, pgid: Int? = nil) {
        self.id = id; self.pid = pid; self.started = started; self.command = command
        self.agent = agent; self.agentDescription = agentDescription; self.description = description; self.background = background
        self.monitor = monitor; self.output = output; self.pgid = pgid
    }

    /// #2052: `v` when it is an absolute path dch could have written: a String starting "/", no NUL, at most PATH_MAX bytes.
    package static func outputPath(_ v: Any?) -> String? {
        guard let p = v as? String, p.hasPrefix("/"), p.utf8.count <= Int(PATH_MAX), !p.utf8.contains(0) else { return nil }
        return p
    }

    /// nil unless an object with a non-empty `id` (#2089: or a JSON null, read as nil) and `command` (each within maxTextBytes), a `pid` of 1...Int32.max and
    /// a `started` from 0 (plain JSON integers, never a bool). The optional keys each drop alone when malformed.
    package init?(json: Any?) {
        func text(_ v: Any?) -> String? {
            (v as? String).flatMap { !$0.isEmpty && $0.utf8.count <= Self.maxTextBytes ? $0 : nil }
        }
        func int(_ v: Any?) -> Int? {
            guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return n as? Int   // nil for a fraction or a value outside Int
        }
        func flag(_ v: Any?) -> Bool { (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false }
        guard let o = json as? [String: Any] else { return nil }
        // #2089: .some(nil) for a JSON null id, nil (drop) for any other non-text id
        let id: String?? = o["id"] is NSNull ? .some(nil) : text(o["id"]).map { .some($0) }
        guard let id, let command = text(o["command"]),
              let pid = int(o["pid"]), (1...Int(Int32.max)).contains(pid), let started = int(o["started"]), started >= 0
        else { return nil }
        self.init(id: id, pid: pid, started: started, command: command)
        if o["agent"] is NSNull { agent = .some(nil) } else if let a = text(o["agent"]) { agent = .some(a) }
        agentDescription = text(o["agent_description"])
        description = text(o["description"])
        background = flag(o["background"])
        monitor = flag(o["monitor"])
        output = Self.outputPath(o["output"])
        pgid = int(o["pgid"]).flatMap { (1...Int(Int32.max)).contains($0) ? $0 : nil }
    }
}

/// #2146: one of dch 1.195's `--ls-json` `subagents` (#2087; dch 1.218.0 adds "background", #2130): a Claude Code
/// subagent of the session. Outside text: shown only through OutsideText.shown.
package struct DchSubagent: Equatable, Sendable {
    /// "running", "background" (ended its turn, owns a live background shell), "done", "failed", or a later dch's word.
    package let state: String
    /// Each text "" when dch left it out, it is not a string, or it is longer than DchShell.maxTextBytes (not dch's).
    package var id = ""
    /// The agent type, e.g. "worker-opus-medium".
    package var type = ""
    package var description = ""
    /// Epoch seconds; nil when left out or not a whole number >= 0.
    package var started: Int? = nil
    /// #2221: dch 1.232.0's `run_in_background`: true when the Agent call was backgrounded, false exactly when
    /// `--view-agent` refuses it ("runs in the foreground (not in /tasks)"), nil when dch left it out (unknown, an older dch)
    /// or it is not a JSON bool.
    package var runInBackground: Bool? = nil

    /// The rule DchListRow.runningSubagents counts by: "running" or "background".
    package var live: Bool { state == "running" || state == "background" }

    /// nil when `json` is not an array (as DchShell.list); an entry is dropped only when it is not an object with a string
    /// `state`, the entries runningSubagents never counts either, so the live ones here are its count (up to maxAgents).
    /// shortcut: the first maxAgents entries of every state are kept; a row with more could list fewer live than it counts.
    package static func list(_ json: Any?) -> [DchSubagent]? {
        guard let a = json as? [Any] else { return nil }
        return Array(a.lazy.compactMap { DchSubagent(json: $0) }.prefix(DchListRow.maxAgents))
    }

    package init(state: String, id: String = "", type: String = "", description: String = "", started: Int? = nil,
         runInBackground: Bool? = nil) {
        (self.state, self.id, self.type, self.description, self.started) = (state, id, type, description, started)
        self.runInBackground = runInBackground
    }

    /// #2221: a JSON true or false only (JSONSerialization hands 1 and true over as the same NSNumber type, so the
    /// CFBoolean check, as DchSessionMeta.PR.isTrue); any other type is nil.
    package static func jsonBool(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    package init?(json: Any?) {
        func text(_ v: Any?) -> String { (v as? String).flatMap { $0.utf8.count <= DchShell.maxTextBytes ? $0 : nil } ?? "" }
        guard let o = json as? [String: Any], let state = o["state"] as? String else { return nil }
        // a plain JSON integer (never a bool or a fraction), >= 0
        let n = o["started"] as? NSNumber
        let started = n.flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0 as? Int }.flatMap { $0 >= 0 ? $0 : nil }
        self.init(state: state, id: text(o["id"]), type: text(o["type"]), description: text(o["description"]), started: started,
                  runInBackground: Self.jsonBool(o["run_in_background"]))
    }
}

/// dch 1.22's per-session `meta`, written by `dch --meta` from ANY program in the
/// session, so untrusted: every key is optional and decoded on its own, a wrong
/// type drops that key only, counts clamp to >= 0, unknown keys are ignored.
package struct DchSessionMeta: Equatable, Sendable {
    package struct PR: Equatable, Sendable {
        package let url: String
        package let repo: String
        package let num: Int?
        /// Plain text for a tooltip or accessibility label, never markup or a link.
        package let title: String

        /// #2051: the kit dch-bridge's per-PR status (prosper-agentkit 0.4.1+). Each is set only when the writer sent it
        /// with the right type and a known value; nil or false is unknown or absent, never "passing" or "no threads".
        package enum CI: String, Equatable, Sendable { case pass, fail, pending }
        package enum Review: String, Equatable, Sendable { case approved, changesRequested = "changes_requested", required }
        package var ci: CI? = nil
        package var review: Review? = nil
        /// Unresolved review threads, 0...maxThreads.
        package var threads: Int? = nil
        /// #2266 (kit 0.4.5+): approving reviewers (informative; `review` stays the merge gate), conversation plus inline
        /// review comments, and every review thread resolved or not; each 0...maxThreads, nil when absent or not a
        /// non-negative whole number.
        package var approvals: Int? = nil
        /// #2289: the approvers' GitHub logins (outside text, re-checked here), at most maxApprovers; empty when absent or malformed.
        package var approvers: [String] = []
        package var comments: Int? = nil
        package var threadsTotal: Int? = nil
        package var draft = false
        /// `mergeable: "conflict"`.
        package var conflict = false
        package var autoMerge = false

        /// #2689: the memberwise init, spelled out so ProsperApp (another module) builds a PR as before.
        package init(url: String, repo: String, num: Int?, title: String, ci: CI? = nil, review: Review? = nil,
                     threads: Int? = nil, approvals: Int? = nil, approvers: [String] = [], comments: Int? = nil,
                     threadsTotal: Int? = nil, draft: Bool = false, conflict: Bool = false, autoMerge: Bool = false) {
            (self.url, self.repo, self.num, self.title) = (url, repo, num, title)
            (self.ci, self.review, self.threads, self.approvals, self.approvers) = (ci, review, threads, approvals, approvers)
            (self.comments, self.threadsTotal, self.draft, self.conflict, self.autoMerge) = (comments, threadsTotal, draft, conflict, autoMerge)
        }

        package static let maxThreads = 9999
        package static let maxApprovers = 20

        /// #2051: the status keys of one `prs.open` item, each on its own: a wrong type or an unknown string drops that key only.
        package mutating func readStatus(_ e: [String: Any]) {
            ci = (e["ci"] as? String).flatMap(CI.init(rawValue:))
            review = (e["review"] as? String).flatMap(Review.init(rawValue:))
            threads = DchSessionMeta.count(e["threads"]).map { min($0, Self.maxThreads) }
            approvals = Self.tally(e["approvals"])   // #2266
            approvers = Self.logins(e["approvers"])
            comments = Self.tally(e["comments"])
            threadsTotal = Self.tally(e["threads_total"])
            draft = Self.isTrue(e["draft"])
            conflict = (e["mergeable"] as? String) == "conflict"
            autoMerge = Self.isTrue(e["autoMerge"])
        }

        /// #2266: a JSON whole number >= 0 (a negative drops, unlike `threads`' clamp: a newer key, no older writer to
        /// forgive), capped at maxThreads; nil for anything else.
        package static func tally(_ v: Any?) -> Int? {
            guard let n = DchSessionMeta.count(v), (v as? Int).map({ $0 >= 0 }) == true else { return nil }
            return min(n, maxThreads)
        }

        /// #2289: the valid GitHub logins of a JSON array, invalid entries dropped, capped at maxApprovers; [] for anything
        /// that is not an array. A login is 1-39 letters or digits with single inner hyphens (none leading, trailing or
        /// doubled), plus an optional "[bot]" suffix for a GitHub App.
        package static func logins(_ v: Any?) -> [String] {
            guard let a = v as? [Any] else { return [] }
            let ok = a.compactMap { $0 as? String }.filter {
                let b = Array(($0.hasSuffix("[bot]") ? String($0.dropLast(5)) : $0).utf8)
                return (1...39).contains(b.count) && b.first != 45 && b.last != 45
                    && !zip(b, b.dropFirst()).contains { $0 == 45 && $1 == 45 }
                    && b.allSatisfy { $0 == 45 || ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) }
            }
            return Array(ok.prefix(maxApprovers))
        }

        /// A JSON `true` only: JSONSerialization hands 1 and true over as the same NSNumber type, so the CFBoolean check.
        package static func isTrue(_ v: Any?) -> Bool {
            guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
            return n.boolValue
        }

        /// #2051: what "Copy repo#N" puts on the pasteboard, e.g. "prosper#2051" ("owner/repo#N" only when `repo` holds the
        /// owner). From the URL when it is clickable, so it names what opens; else `repo` when it is a GitHub name (a pasted
        /// newline would run in a terminal). nil with no `num`: the row gets no copy item.
        package var copyText: String? {
            guard num != nil else { return nil }
            let owner = repo.contains("/")
            if let u = pullURL {
                let p = u.path.split(separator: "/")
                return owner ? "\(p[0])/\(p[1])#\(p[3])" : "\(p[1])#\(p[3])"
            }
            let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
            guard let num, let name = parts.last, (1...2).contains(parts.count), parts.allSatisfy(Self.isName), name.count <= 100,
                  parts.count == 1 || parts[0].count <= 39 else { return nil }
            return "\(repo)#\(num)"
        }

        /// A GitHub owner or repo name (#2699: PRLinks.isName, the one rule).
        package static func isName(_ s: Substring) -> Bool { PRLinks.isName(s) }

        /// `url` only when it is exactly `https://github.com/<owner>/<repo>/pull/<digits>`:
        /// no userinfo, port, query or fragment, owner/repo in GitHub's name charset
        /// and within GitHub's lengths (owner 39, repo 100), so the forwarded url is bounded.
        /// Anything else is a label, never opened.
        /// #2699: the rule is PRLinks.pullURL's, shared with the transcript and screen text scan.
        package var pullURL: URL? { PRLinks.pullURL(url) }

        /// "prosper#12": the repo's name part and the number. From the URL when it
        /// is clickable, so the label names what opens; else from `repo`/`num`.
        package var label: String? {
            if let u = pullURL {
                let p = u.path.split(separator: "/")
                return "\(p[1])#\(p[3])"
            }
            guard let num, let repoName = repo.split(separator: "/").last else { return nil }
            return "\(repoName)#\(num)"
        }
    }

    /// #772: dch's `tasks` key is ignored (iOS #763 stopped reading it), so it never reaches the phone.
    package var openPRs: [PR] = []
    package var merged: Int?
    /// Every open PR, uncapped (kit 0.4.2's `prs.open_total`; `open` holds at most 50). Never below
    /// `openPRs.count`; nil when dch did not send a whole number.
    package var openTotal: Int?
    /// #2229: kit 0.4.4's `prs.checked`: when the kit last read every listed PR's status from gh (epoch seconds). nil
    /// before a good read, from an older kit, or for anything but a whole number in 0...now + maxCheckedAhead.
    package var checked: Int?
    /// #2200: dch sent a `prs` object (an empty `open` included): the PR list is known. False when the key is missing or
    /// not an object (the kit's dch-bridge off, an older writer): unknown, never "no pull requests".
    package var hasPRs = false
    /// #2799: the kit status line's `meta.claude`; nil when the key is missing or bad. Never on the wire (metaWire).
    package var claude: Claude?

    /// #2799 (kit 0.4.55's contract): the model and effort Claude Code's status line reports for one Claude session, and
    /// when that set became current. All or nothing for the id, the model and the time; the effort drops on its own.
    package struct Claude: Equatable, Sendable {
        package let sessionID: String
        /// Passes DchModelLimits.isModelID; a "[1m]"-style suffix is dropped.
        package let model: String
        /// One of DchModelLimits.effortLevels; nil when the model has none, or for anything else.
        package let effort: String?
        /// Epoch seconds, by `checked`'s rule.
        package let at: Int

        package init(sessionID: String, model: String, effort: String?, at: Int) {
            (self.sessionID, self.model, self.effort, self.at) = (sessionID, model, effort, at)
        }

        package init?(json: Any?, now: TimeInterval) {
            guard let o = json as? [String: Any], let sid = o["claude_session_id"] as? String, !sid.isEmpty,
                  let id = (o["model"] as? String).map(DchModelLimits.unsuffixed), DchModelLimits.isModelID(id),
                  let at = DchSessionMeta.checked(o["at"], now: now) else { return nil }
            let level = (o["effort"] as? String).flatMap { DchModelLimits.effortLevels.contains($0) ? $0 : nil }
            self.init(sessionID: sid, model: id, effort: level, at: at)
        }
    }

    /// #2799: a new listing's meta beside the last one kept for the row, `prs` and `claude` each on its own.
    /// prs (#2259): a listing with no `prs` object keeps the PR facts last seen. claude: the row's own Claude session's
    /// value, the new one before the kept one; a kept value of another session is dropped once the row names its session
    /// (`sessionID`), and stays through an answer that names none. For one id the later `at` wins (two pushes can land out
    /// of order). nil when nothing is known.
    package static func merged(_ new: DchSessionMeta?, kept: DchSessionMeta?, sessionID: String?) -> DchSessionMeta? {
        var m = new?.hasPRs != true && kept?.hasPRs == true ? kept : new
        var claude = new?.claude ?? kept?.claude
        if let sessionID, claude?.sessionID != sessionID {
            claude = kept?.claude?.sessionID == sessionID ? kept?.claude : new?.claude
        }
        if let c = claude, let k = kept?.claude, k.sessionID == c.sessionID, k.at > c.at { claude = k }
        if m == nil, claude != nil { m = DchSessionMeta(hasPRs: false) }
        m?.claude = claude
        return m
    }

    /// dch caps `prs.open` at 50; so does the decode, whatever the writer sent.
    package static let maxOpenPRs = 50

    /// A JSON integer clamped to >= 0; nil for anything else (bools included:
    /// JSONSerialization hands them over as NSNumber, and `true as? Int` is 1).
    package static func count(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let i = v as? Int else { return nil }
        return max(0, i)
    }

    /// #2229: how far past this Mac's clock a `checked` stamp may be (the kit runs on this Mac: a little skew only).
    package static let maxCheckedAhead: TimeInterval = 3600

    /// #2229: a JSON integer in 0...now + maxCheckedAhead (never a bool, fraction, string or a negative); else nil.
    package static func checked(_ v: Any?, now: TimeInterval) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let i = v as? Int, i >= 0,
              TimeInterval(i) <= now + maxCheckedAhead else { return nil }
        return i
    }

    /// nil when `json` is not an object (dch's null, a missing key). `now`: this Mac's clock, for `checked`'s bound.
    package init?(json: Any?, now: TimeInterval = Date().timeIntervalSince1970) {
        guard let o = json as? [String: Any] else { return nil }
        claude = Claude(json: o["claude"], now: now)   // #2799
        if let p = o["prs"] as? [String: Any] {
            hasPRs = true
            merged = Self.count(p["merged"])
            checked = Self.checked(p["checked"], now: now)   // #2229
            openPRs = ((p["open"] as? [Any]) ?? []).prefix(Self.maxOpenPRs).compactMap { e in
                guard let e = e as? [String: Any] else { return nil }
                var pr = PR(url: e["url"] as? String ?? "", repo: e["repo"] as? String ?? "",
                            num: Self.count(e["num"]), title: e["title"] as? String ?? "")
                pr.readStatus(e)   // #2051
                return pr
            }
            openTotal = Self.count(p["open_total"]).map { max($0, openPRs.count) }
        }
    }

    package init(openPRs: [PR] = [], merged: Int? = nil, checked: Int? = nil, openTotal: Int? = nil, hasPRs: Bool = true) {
        (self.openPRs, self.merged, self.hasPRs, self.checked) = (openPRs, merged, hasPRs, checked)
        self.openTotal = openTotal.map { max($0, openPRs.count) }
    }
}
