import Foundation
import ProsperEngineKernel

// #786 Agent window, spike A: Claude Code transcript decoding (design rules 1-3).
//
// The transcript (~/.claude/projects/<project>/<sessionId>.jsonl) is internal and
// undocumented and drifts every release, so nothing here trusts its shape:
// - one JSONL line at a time; a bad line costs only its own block (rule 1);
// - every field optional, unknown keys ignored, lookups through `TranscriptKeys`
//   aliases (rule 2);
// - three tiers: a specific renderer, else a generic card, else hidden noise. A
//   specific renderer that cannot fill itself returns nil and the generic card
//   takes over; nothing ever yields an empty block (rule 3).
// Read-only: nothing in AgentWindow writes Claude's files (rule 8).
// #2726: moved here from ProsperApp/AgentWindow (package visibility, text unchanged but for TranscriptTitle) so the
// engine's TranscriptReader.entries reads the transcript the way the Agents window and ctl sessions.transcript do.
// The window's blocks (TranscriptBlock, TierCounts) stay in the app.

package enum TranscriptTier: Int, Sendable { case specific = 1, generic = 2 }

/// Text capped for display, with where to re-read the full text (lazy expand).
package struct Clip: Equatable, Sendable {
    package var text: String
    package var total: Int
    /// Byte range of the source line in the transcript; nil when not re-readable.
    package var source: Range<UInt64>? = nil
    /// The tool_use id whose result this is, so expand finds the same text again.
    package var toolID: String? = nil
    /// #1354: a prompt's author when it is not the user (dch's markers); nil on every other clip.
    package var origin: PromptOrigin? = nil
    package var capped: Bool { total > text.count }

    package init(_ s: String, cap: Int, source: Range<UInt64>? = nil, toolID: String? = nil) {
        total = s.count
        text = s.count > cap ? String(s.prefix(cap)) : s
        self.source = source
        self.toolID = toolID
    }
    package var lineCount: Int { text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 } }
}

/// #1354 (X-ray P6, dch v1.80.0 xray.c injected/harness/peer): who wrote a prompt the user did not type. Only the
/// record's literal markers set it; a typed look-alike stays the user's.
package struct PromptOrigin: Equatable, Sendable {
    /// dch's `auto`: harness text in a record the harness says it wrote (a task notification), or a subagent's hand-back.
    package var auto = false
    /// dch's `peer`: another agent session sent it; its name, "" for a path or a bare id; nil: not a peer.
    package var peer: String?
    /// An auto prompt's title: the notification's <summary>, else its <event>; a hand-back's "subagent <name>: <line>".
    package var summary: String?

    package init(auto: Bool = false, peer: String? = nil, summary: String? = nil) {
        self.auto = auto
        self.peer = peer
        self.summary = summary
    }
}

package struct DiffLine: Equatable, Sendable {
    package enum Kind: Sendable { case context, added, removed }
    package var kind: Kind
    package var text: String
}

package struct CardField: Equatable, Sendable {
    package var key: String
    package var value: String
}

/// What a block draws. Every case has a header line, so none renders blank.
package enum BlockBody: Equatable, Sendable {
    case user(Clip)
    case assistant(Clip)
    case thinking(Clip)
    case image
    case bash(command: String, description: String?, output: Clip?, isError: Bool)
    case diff(tool: String, path: String, lines: [DiffLine], more: Int, isError: Bool)
    case read(path: String, detail: String?)
    case search(tool: String, pattern: String, scope: String?, results: [String], more: Int)
    case compaction(trigger: String?, preTokens: Int?, summary: Clip?)
    case notice(String)
    case thread(agentId: String, title: String)
    /// A slash command the user ran (`/model opus`): a small chip (OQ-56 default).
    case command(name: String, args: String?)
    /// Tier 2: a tool's name and inputs, or "Unrecognized entry (type)" with raw JSON.
    case card(title: String, fields: [CardField], body: Clip?, raw: Clip?, isError: Bool)
    /// A line that failed to decode at all.
    case failed(reason: String, raw: Clip?)
}

// MARK: - Tolerant field access (rule 2)

package enum TranscriptKeys {
    /// Canonical key → every spelling Claude Code has used or plausibly will.
    package static let aliases: [String: [String]] = [
        "type": ["type", "entryType", "entry_type"],
        "sessionId": ["sessionId", "session_id"],
        "version": ["version", "claudeVersion", "claude_version"],
        "isSidechain": ["isSidechain", "is_sidechain"],
        "agentId": ["agentId", "agent_id"],
        "isMeta": ["isMeta", "is_meta"],
        "isCompactSummary": ["isCompactSummary", "is_compact_summary"],
        "toolUseResult": ["toolUseResult", "tool_use_result"],
        "tool_use_id": ["tool_use_id", "toolUseId", "tool_use_ID"],
        "is_error": ["is_error", "isError"],
        "subtype": ["subtype", "sub_type"],
        "compactMetadata": ["compactMetadata", "compact_metadata"],
        "preTokens": ["preTokens", "pre_tokens"],
        "file_path": ["file_path", "filePath"],
        "old_string": ["old_string", "oldString"],
        "new_string": ["new_string", "newString"],
        "structuredPatch": ["structuredPatch", "structured_patch"],
        "subagent_type": ["subagent_type", "subagentType"],
        "output_mode": ["output_mode", "outputMode"],
        "numLines": ["numLines", "num_lines"],
        "startLine": ["startLine", "start_line"],
        "totalLines": ["totalLines", "total_lines"],
        "cwd": ["cwd", "workingDirectory", "working_directory"],
        "model": ["model", "modelId", "model_id"],
        "effort": ["effort", "effortLevel", "effort_level"],
    ]

    package static func get(_ o: [String: Any]?, _ key: String) -> Any? {
        guard let o else { return nil }
        for k in aliases[key] ?? [key] {
            if let v = o[k], !(v is NSNull) { return v }
        }
        return nil
    }
    package static func str(_ o: [String: Any]?, _ key: String) -> String? { get(o, key) as? String }
    package static func obj(_ o: [String: Any]?, _ key: String) -> [String: Any]? { get(o, key) as? [String: Any] }
    package static func arr(_ o: [String: Any]?, _ key: String) -> [Any]? { get(o, key) as? [Any] }
    package static func bool(_ o: [String: Any]?, _ key: String) -> Bool { (get(o, key) as? Bool) ?? false }
    /// JSON numbers arrive as NSNumber; a Bool is not an Int here.
    package static func int(_ o: [String: Any]?, _ key: String) -> Int? {
        guard let n = get(o, key) as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.intValue
    }
}

// MARK: - One line → items

/// The result half of a tool call, kept until its tool_use is found.
package struct ToolResultInfo {
    package var text: Clip
    package var isError: Bool
    /// `toolUseResult`: Claude Code's structured result (dict or string).
    package var extra: Any?

    package init(text: Clip, isError: Bool, extra: Any?) {
        self.text = text
        self.isError = isError
        self.extra = extra
    }
}

package struct DecodedEntry {
    package enum Item {
        case block(BlockBody, TranscriptTier)
        case toolUse(id: String?, name: String, input: [String: Any])
        case toolResult(id: String?, ToolResultInfo)
        case hidden(String)
    }
    package var version: String?
    package var sessionId: String?
    /// The agentId of a sidechain (subagent) entry; nil on the main thread.
    package var sidechain: String?
    /// The working directory the entry was written in (the header's project line).
    package var cwd: String?
    /// #802: a plan_mode attachment's plan file (absolute path), the plan a pending ExitPlanMode
    /// shows; nil on every other entry and on a subagent's.
    package var planFile: String?
    package var items: [Item] = []

    package init(version: String? = nil, sessionId: String? = nil, sidechain: String? = nil, cwd: String? = nil,
                 planFile: String? = nil, items: [Item] = []) {
        self.version = version
        self.sessionId = sessionId
        self.sidechain = sidechain
        self.cwd = cwd
        self.planFile = planFile
        self.items = items
    }
}

package enum TranscriptDecoder {
    package static let textCap = 6_000
    package static let outputCap = 3_000
    package static let rawCap = 1_500
    package static let fieldCap = 240
    package static let diffLineCap = 60
    package static let searchCap = 20

    /// Internal bookkeeping types: hidden, counted (tier 3).
    package static let noiseTypes: Set<String> = [
        "queue-operation", "atis-latch", "last-prompt", "mode", "permission-mode", "ai-title",
        "custom-title", "agent-name", "api-request", "api-request-blob", "api-request-shape",
        "file-history-snapshot", "file-history-delta", "cost-state", "bridge-session",
        "session-owner", "pr-link", "frame-link", "tools-used", "artifact-autoreact-ledger",
        "artifact-comment-monitor", "summary",
    ]
    package static let noiseSystemSubtypes: Set<String> = [
        "turn_duration", "stop_hook_summary", "scheduled_task_fire", "agents_killed",
    ]

    /// One tail line; a line over the size bound becomes a counted "too large" block.
    package static func decode(_ l: LineBuffer.Line) -> DecodedEntry {
        switch l {
        case .line(let d, let r): return decode(line: d, source: r)
        case .oversized(let r):
            let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: r.count), countStyle: .file)
            return DecodedEntry(items: [.block(.failed(reason: "Entry too large to show (\(size))", raw: nil), .generic)])
        }
    }

    package static func decode(line: Data, source: Range<UInt64>? = nil, cap: Int = textCap) -> DecodedEntry {
        guard let o = JSONDepth.object(line, options: [.fragmentsAllowed]) as? [String: Any] else {
            let raw = String(decoding: line.prefix(rawCap * 4), as: UTF8.self)
            return DecodedEntry(items: [.block(.failed(reason: "Unreadable entry", raw: Clip(raw, cap: rawCap)), .generic)])
        }
        typealias K = TranscriptKeys
        var e = DecodedEntry()
        e.version = K.str(o, "version")
        e.sessionId = K.str(o, "sessionId")
        e.cwd = K.str(o, "cwd").flatMap { $0.hasPrefix("/") && $0.count <= 1024 ? $0 : nil }
        if K.bool(o, "isSidechain") { e.sidechain = K.str(o, "agentId") ?? "subagent" }
        let type = K.str(o, "type") ?? ""
        if noiseTypes.contains(type) {
            e.items = [.hidden(type)]
            return e
        }
        switch type {
        case "user": e.items = user(o, source: source, cap: cap)
        case "assistant": e.items = assistant(o, source: source, cap: cap)
        case "system": e.items = system(o, source: source, cap: cap)
        case "attachment":
            e.items = attachment(o, cap: cap)
            let a = K.obj(o, "attachment")
            if K.str(a, "type") == "plan_mode", !K.bool(a, "isSubAgent"),
               let f = K.str(a, "planFilePath"), f.hasPrefix("/"), f.count <= 1024 { e.planFile = f }
        default: e.items = [unrecognized(type.isEmpty ? "no type" : type, o)]
        }
        return e
    }

    package static func unrecognized(_ what: String, _ o: Any) -> DecodedEntry.Item {
        .block(.card(title: "Unrecognized entry (\(what))", fields: [], body: nil,
                     raw: Clip(rawJSON(o), cap: rawCap), isError: false), .generic)
    }

    package static func rawJSON(_ o: Any) -> String {
        guard JSONSerialization.isValidJSONObject(o),
              let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .prettyPrinted]) else {
            return String(describing: o)
        }
        return String(decoding: d, as: UTF8.self)
    }

    private static func message(_ o: [String: Any]) -> [String: Any]? { TranscriptKeys.obj(o, "message") }

    private static func user(_ o: [String: Any], source: Range<UInt64>?, cap: Int) -> [DecodedEntry.Item] {
        typealias K = TranscriptKeys
        // #1354: Claude Code writes another agent's message as meta (dch xray.c:6431): a peer is read before isMeta
        if let p = peer(o) { return [prompt(p.text, origin: p.origin, source: source, cap: cap) ?? .hidden("user/empty")] }
        if K.bool(o, "isMeta") { return [.hidden("user/meta")] }
        let inj = injected(o)
        let m = message(o)
        let content = K.get(m, "content")
        if K.bool(o, "isCompactSummary") {
            let t = (content as? String) ?? texts(content as? [Any]) ?? ""
            return [.block(.compaction(trigger: nil, preTokens: nil,
                                       summary: t.isEmpty ? nil : Clip(t, cap: cap, source: source)), .specific)]
        }
        if let s = content as? String { return [prompt(s, inj: inj, source: source, cap: cap) ?? .hidden("user/empty")] }
        guard let parts = content as? [Any] else { return [unrecognized("user without content", o)] }
        var items: [DecodedEntry.Item] = []
        var text = ""
        for p in parts {
            guard let b = p as? [String: Any] else { continue }
            switch K.str(b, "type") {
            case "text": text += (text.isEmpty ? "" : "\n") + (K.str(b, "text") ?? "")
            case "image": items.append(.block(.image, .specific))
            case "tool_result":
                let id = K.str(b, "tool_use_id")
                let body = resultText(K.get(b, "content")) ?? ""
                items.append(.toolResult(id: id, ToolResultInfo(
                    text: Clip(body, cap: outputCap, source: source, toolID: id),
                    isError: K.bool(b, "is_error"), extra: K.get(o, "toolUseResult"))))
            default: items.append(unrecognized("content \(K.str(b, "type") ?? "?")", b))
            }
        }
        if let p = prompt(text, inj: inj, source: source, cap: cap) { items.insert(p, at: 0) }
        return items.isEmpty ? [.hidden("user/empty")] : items
    }

    /// A user text: a slash command's chip, else a prompt (nil when blank). `inj`: the record is the harness's, so a text
    /// of harness blocks only is auto (dch xray.c:6218); `origin` (a peer's) wins.
    private static func prompt(_ s: String, inj: Bool = false, origin: PromptOrigin? = nil, source: Range<UInt64>?,
                               cap: Int) -> DecodedEntry.Item? {
        if origin == nil, let c = command(s) { return .block(c, .specific) }   // a peer's text is never the user's command
        guard !s.isBlank else { return nil }
        var clip = Clip(unwrapPasted(s), cap: cap, source: source)
        clip.origin = origin ?? (inj ? harness(s) : nil)
        return .block(.user(clip), .specific)
    }

    /// #1354, dch injected() (xray.c:6188): "origin":{"kind":"task-notification"} on `o`; text alone never makes it.
    package static func injected(_ o: [String: Any]?) -> Bool {
        TranscriptKeys.str(TranscriptKeys.obj(o, "origin"), "kind") == "task-notification"
    }

    package static let harnessTags = ["task-notification", "system-reminder"]

    /// #1354, dch harness() (xray.c:1825): the text is only <task-notification> and <system-reminder> blocks (whitespace
    /// between) -> auto, titled by the first notification's <summary>, else its <event>; nil for any other text.
    package static func harness(_ s: String) -> PromptOrigin? {
        var rest = Substring(s), summary: String?, first = true
        while let c = rest.first {
            if c.isWhitespace { rest = rest.dropFirst(); continue }
            guard let t = harnessTags.first(where: { rest.hasPrefix("<\($0)>") }),
                  let end = rest.range(of: "</\(t)>") else { return nil }
            if t == harnessTags[0], first {
                first = false
                let inner = String(rest[rest.index(rest.startIndex, offsetBy: t.count + 2)..<end.lowerBound])
                summary = [tag("summary", in: inner), tag("event", in: inner)].lazy.compactMap { $0 }.first { !$0.isEmpty }
            }
            rest = rest[end.upperBound...]
        }
        return s.isBlank ? nil : PromptOrigin(auto: true, summary: summary)
    }

    package static let handbackLead = "[Subagent hand-back]"

    /// #1354, dch peer() / peer_body() / peer_text() (xray.c:6238-6332): "origin":{"kind":"peer"} with a string "body" is
    /// another agent's message. A hand-back ("handback": JSON true) is auto: its report when not blank, else its body,
    /// without the hand-back lead. The sender's name is "" when it holds "/" or is 12+ hex digits. nil: not a peer.
    package static func peer(_ o: [String: Any]?) -> (text: String, origin: PromptOrigin)? {
        guard let g = TranscriptKeys.obj(o, "origin"), TranscriptKeys.str(g, "kind") == "peer",
              let body = g["body"] as? String else { return nil }
        let hb = (g["handback"] as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
        var text = body
        if hb {
            if let r = g["handbackReportText"] as? String, !r.isBlank { text = r }
            let t = text.drop(while: \.isWhitespace)
            if t.hasPrefix(handbackLead) { text = String(t.dropFirst(handbackLead.count).drop(while: \.isWhitespace)) }
        }
        var name = TranscriptTitle.title(g["name"] as? String ?? "", or: "")
        if name.contains("/") || (name.count >= 12 && name.allSatisfy(\.isHexDigit)) { name = "" }
        let line = TranscriptTitle.title(text, or: "")
        let summary = hb ? "subagent" + (name.isEmpty ? "" : " " + name) + (line.isEmpty ? "" : ": " + line) : nil
        return (text, PromptOrigin(auto: hb, peer: name, summary: summary))
    }

    private static func assistant(_ o: [String: Any], source: Range<UInt64>?, cap: Int) -> [DecodedEntry.Item] {
        typealias K = TranscriptKeys
        let content = K.get(message(o), "content")
        if let s = content as? String {
            return s.isBlank ? [.hidden("assistant/empty")] : [.block(.assistant(Clip(s, cap: cap, source: source)), .specific)]
        }
        guard let parts = content as? [Any] else { return [unrecognized("assistant without content", o)] }
        var items: [DecodedEntry.Item] = []
        for p in parts {
            guard let b = p as? [String: Any] else { continue }
            let bt = K.str(b, "type") ?? ""
            switch bt {
            case "text":
                let t = K.str(b, "text") ?? ""
                items.append(t.isBlank ? .hidden("assistant/empty")
                                       : .block(.assistant(Clip(t, cap: cap, source: source)), .specific))
            case "thinking", "redacted_thinking":
                // OQ-56 default: a thinking block with no recorded text (signature only) is hidden.
                let t = K.str(b, "thinking") ?? ""
                items.append(t.isBlank ? .hidden("assistant/thinking-unrecorded")
                                       : .block(.thinking(Clip(t, cap: cap, source: source)), .specific))
            case "tool_use", "server_tool_use":
                items.append(.toolUse(id: K.str(b, "id"), name: K.str(b, "name") ?? "Tool",
                                      input: K.obj(b, "input") ?? [:]))
            default: items.append(unrecognized("content \(bt.isEmpty ? "?" : bt)", b))
            }
        }
        return items.isEmpty ? [.hidden("assistant/empty")] : items
    }

    private static func system(_ o: [String: Any], source: Range<UInt64>?, cap: Int) -> [DecodedEntry.Item] {
        typealias K = TranscriptKeys
        let sub = K.str(o, "subtype") ?? ""
        if sub == "compact_boundary" {
            let meta = K.obj(o, "compactMetadata")
            return [.block(.compaction(trigger: K.str(meta, "trigger"), preTokens: K.int(meta, "preTokens"),
                                       summary: nil), .specific)]
        }
        if noiseSystemSubtypes.contains(sub) { return [.hidden("system/\(sub)")] }
        if let c = K.str(o, "content").map(stripWrapperTags), !c.isBlank { return [.block(.notice(String(c.prefix(cap))), .specific)] }
        return [unrecognized("system \(sub.isEmpty ? "?" : sub)", o)]
    }

    private static func attachment(_ o: [String: Any], cap: Int) -> [DecodedEntry.Item] {
        let a = TranscriptKeys.obj(o, "attachment")
        // A prompt typed while the agent worked: the one attachment the user wrote.
        guard TranscriptKeys.str(a, "type") == "queued_command" else { return [.hidden("attachment")] }
        // #1354, dch xray.c:7017-7018: auto by commandMode or the attachment's origin. A queued peer stays the visible prompt
        // it was at TIP (shortcut: not marked as a peer; mark it when the transcript can show the mark).
        let inj = TranscriptKeys.str(a, "commandMode") == "task-notification" || injected(a)
        if let p = TranscriptKeys.str(a, "prompt"), !p.isBlank {
            var clip = Clip(unwrapPasted(p), cap: cap)
            clip.origin = inj ? harness(p) : nil
            return [.block(.user(clip), .specific)]
        }
        return [.hidden("attachment")]
    }

    /// `<command-name>/model</command-name><command-args>opus</command-args>` → a
    /// command chip. Only when the text is that markup and nothing else, so prose
    /// that mentions the tags stays prose; nil otherwise.
    package static func command(_ s: String) -> BlockBody? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("<command-"), let name = tag("command-name", in: t), name.hasPrefix("/"),
              name.count <= 80, !name.contains(where: \.isNewline),
              t.replacingOccurrences(of: "<(command-[a-z-]+)>[\\s\\S]*?</\\1>", with: "", options: .regularExpression).isBlank
        else { return nil }
        let args = tag("command-args", in: t).map { String($0.prefix(fieldCap)) }
        return .command(name: name, args: args?.isBlank == false ? args : nil)
    }

    private static func tag(_ name: String, in s: String) -> String? {
        guard let a = s.range(of: "<\(name)>"), let b = s.range(of: "</\(name)>", range: a.upperBound..<s.endIndex) else { return nil }
        return s[a.upperBound..<b.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// #828: Claude Code wraps a paste in `<pasted_content id="k3x9">` … `</pasted_content id="k3x9">`
    /// (the closer repeats a random id). Each matched pair becomes its text: no tags, no id. A
    /// shape this does not know (no closer, another id, other attributes) stays as written.
    /// QA #660 INFO-3: one forward scan (it was a lazy backreference regex, O(k*n) for k openers with
    /// no closer). The same pairs as that regex: an opener `<pasted_content id="ID">` (ID 1...64 of
    /// [A-Za-z0-9_-]), one optional newline, the body up to the FIRST closer of the same id after it,
    /// one optional newline before that closer; the scan goes on after the closer. Bytes, not
    /// Characters, so "\r\n" splits as the regex's UTF-16 did.
    package static func unwrapPasted(_ s: String) -> String {
        guard s.contains("<pasted_content") else { return s }
        let b = Array(s.utf8)
        let open = Array(#"<pasted_content id=""#.utf8), close = Array(#"</pasted_content id=""#.utf8)
        func at(_ i: Int, _ p: [UInt8]) -> Bool { i + p.count <= b.count && b[i..<(i + p.count)].elementsEqual(p) }
        // From `i`, an id then `">`: the index after the `>`.
        func idEnd(_ i: Int) -> Int? {
            var j = i
            while j < b.count, j - i < 64, Self.idBytes.contains(b[j]) { j += 1 }
            guard j > i, j + 1 < b.count, b[j] == UInt8(ascii: "\""), b[j + 1] == UInt8(ascii: ">") else { return nil }
            return j + 2
        }
        // Every closer, by id, in order: each opener then moves its id's cursor forward only.
        var closers: [ArraySlice<UInt8>: [Int]] = [:]
        for i in b.indices where b[i] == UInt8(ascii: "<") && at(i, close) {
            if let e = idEnd(i + close.count) { closers[b[(i + close.count)..<(e - 2)], default: []].append(i) }
        }
        var cursor: [ArraySlice<UInt8>: Int] = [:], out: [UInt8] = [], copied = 0, i = 0
        let nl = UInt8(ascii: "\n")
        while i < b.count {
            guard b[i] == UInt8(ascii: "<"), at(i, open), let e = idEnd(i + open.count) else { i += 1; continue }
            let id = b[(i + open.count)..<(e - 2)], list = closers[id] ?? []
            let start = e < b.count && b[e] == nl ? e + 1 : e
            var c = cursor[id] ?? 0
            while c < list.count, list[c] < start { c += 1 }
            cursor[id] = c
            guard c < list.count, let after = idEnd(list[c] + close.count) else { i = e; continue }
            let end = list[c] > start && b[list[c] - 1] == nl ? list[c] - 1 : list[c]
            out += b[copied..<i]
            out += b[start..<end]
            i = after
            copied = after
        }
        guard copied > 0 else { return s }
        out += b[copied...]
        return String(decoding: out, as: UTF8.self)
    }

    private static let idBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-".utf8)

    /// `<local-command-stdout>x</local-command-stdout>` → `x`: Claude Code's wrapper tags
    /// around notices and tool errors. Only for those two; user and model text stay as written.
    package static func stripWrapperTags(_ s: String) -> String {
        s.replacingOccurrences(of: "</?[a-z][a-z_-]*>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// tool_result content: a string, or an array of {type:text,...} parts.
    package static func resultText(_ c: Any?) -> String? {
        if let s = c as? String { return s }
        return texts(c as? [Any])
    }

    package static func texts(_ parts: [Any]?) -> String? {
        guard let parts else { return nil }
        let t = parts.compactMap { p -> String? in
            guard let b = p as? [String: Any] else { return nil }
            if let s = TranscriptKeys.str(b, "text") { return s }
            return TranscriptKeys.str(b, "type").map { "[\($0)]" }
        }
        return t.isEmpty ? nil : t.joined(separator: "\n")
    }

    /// Lazy expand: the full text `clip` was cut from, re-read from its line. A line can
    /// carry several texts ([thinking, text]): the one the clip is a prefix of is it.
    package static func fullText(line: Data, clip: Clip) -> String? {
        let e = decode(line: line, cap: Int.max)
        for item in e.items {
            let full: String
            switch item {
            case .toolResult(let id, let r) where clip.toolID != nil && id == clip.toolID:
                return ToolRenderer.outputText(r) ?? r.text.text
            case .block(.user(let c), _), .block(.assistant(let c), _), .block(.thinking(let c), _),
                 .block(.compaction(_, _, let c?), _):
                full = c.text
            default: continue
            }
            if clip.toolID == nil, full.hasPrefix(clip.text) { return full }
        }
        return nil
    }
}

// MARK: - Tool renderers (tier 1 → tier 2)

package enum ToolRenderer {
    /// Tools with a tier-1 renderer; a generic card under one of these names is a fallback.
    package static let specificNames: Set<String> = ["Bash", "Edit", "MultiEdit", "Write", "Read", "Grep", "Glob"]

    /// The block for a tool call: the tool's specific renderer, else the generic card.
    package static func render(name: String, input: [String: Any], result: ToolResultInfo?) -> (BlockBody, TranscriptTier) {
        if let b = specific(name: name, input: input, result: result) { return (b, .specific) }
        return (generic(name: name, input: input, result: result), .generic)
    }

    /// nil when the shape is not what the renderer knows: the caller falls back a tier.
    package static func specific(name: String, input: [String: Any], result: ToolResultInfo?) -> BlockBody? {
        typealias K = TranscriptKeys
        let err = result?.isError ?? false
        switch name {
        case "Bash":
            guard let cmd = K.str(input, "command"), !cmd.isBlank else { return nil }
            let out = result.map { r in outputText(r).map { Clip($0, cap: TranscriptDecoder.outputCap,
                                                                 source: r.text.source, toolID: r.text.toolID) } ?? r.text }
            return .bash(command: cmd, description: K.str(input, "description"), output: out, isError: err)
        case "Edit", "MultiEdit", "Write":
            guard let path = K.str(input, "file_path"), !path.isBlank else { return nil }
            var lines: [DiffLine]
            if let patch = K.arr(result?.extra as? [String: Any], "structuredPatch"), !patch.isEmpty {
                lines = patch.flatMap { h -> [DiffLine] in
                    ((h as? [String: Any]).flatMap { K.arr($0, "lines") } ?? []).compactMap { ($0 as? String).map(diffLine) }
                }
            } else if name == "Write" {
                guard let content = K.str(input, "content") else { return nil }
                lines = content.split(separator: "\n", omittingEmptySubsequences: false).map { DiffLine(kind: .added, text: String($0)) }
            } else {
                guard let old = K.str(input, "old_string"), let new = K.str(input, "new_string") else { return nil }
                lines = old.split(separator: "\n", omittingEmptySubsequences: false).map { DiffLine(kind: .removed, text: String($0)) }
                    + new.split(separator: "\n", omittingEmptySubsequences: false).map { DiffLine(kind: .added, text: String($0)) }
            }
            if lines.count > 1, lines.last?.text.isEmpty == true { lines.removeLast() }
            if err, let r = result { lines.append(DiffLine(kind: .context, text: TranscriptDecoder.stripWrapperTags(r.text.text))) }
            let cap = TranscriptDecoder.diffLineCap
            return .diff(tool: name, path: path, lines: Array(lines.prefix(cap)), more: max(0, lines.count - cap), isError: err)
        case "Read":
            guard let path = K.str(input, "file_path"), !path.isBlank else { return nil }
            let file = K.obj(result?.extra as? [String: Any], "file")
            var detail: String?
            if let start = K.int(file, "startLine"), let n = K.int(file, "numLines"), n > 0,
               case (let last, false) = start.addingReportingOverflow(n - 1) {
                detail = "lines \(start)–\(last)" + (K.int(file, "totalLines").map { " of \($0)" } ?? "")
            } else if let off = K.int(input, "offset") {
                detail = "from line \(off)" + (K.int(input, "limit").map { ", \($0) lines" } ?? "")
            }
            if err { detail = "error: " + String((result?.text.text ?? "").prefix(TranscriptDecoder.fieldCap)) }
            return .read(path: path, detail: detail)
        case "Grep", "Glob":
            guard let pattern = K.str(input, "pattern"), !pattern.isEmpty else { return nil }
            let extra = result?.extra as? [String: Any]
            var rows: [String] = []
            if let files = K.arr(extra, "filenames") as? [String], !files.isEmpty { rows = files }
            else if let c = K.str(extra, "content") ?? result?.text.text { rows = c.split(separator: "\n").map(String.init) }
            let cap = TranscriptDecoder.searchCap
            return .search(tool: name, pattern: pattern, scope: K.str(input, "path") ?? K.str(input, "glob"),
                           results: rows.prefix(cap).map { String($0.prefix(TranscriptDecoder.fieldCap)) },
                           more: max(0, rows.count - cap))
        default:
            return nil
        }
    }

    package static func generic(name: String, input: [String: Any], result: ToolResultInfo?) -> BlockBody {
        let fields = input.keys.sorted().prefix(8).map { k in
            CardField(key: k, value: String(fieldText(input[k]).prefix(TranscriptDecoder.fieldCap)))
        }
        let body = result.map { r in outputText(r).map { Clip($0, cap: TranscriptDecoder.outputCap,
                                                             source: r.text.source, toolID: r.text.toolID) } ?? r.text }
        return .card(title: name, fields: Array(fields), body: body, raw: nil, isError: result?.isError ?? false)
    }

    package static func fieldText(_ v: Any?) -> String {
        guard let v, !(v is NSNull) else { return "null" }
        switch v {
        case let s as String: return s
        case let n as NSNumber: return CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : n.stringValue
        default: return TranscriptDecoder.rawJSON(v).replacingOccurrences(of: "\n", with: " ")
        }
    }

    /// Bash's stdout+stderr from toolUseResult when present; else the tool_result text.
    package static func outputText(_ r: ToolResultInfo) -> String? {
        guard let x = r.extra as? [String: Any] else { return nil }
        let out = TranscriptKeys.str(x, "stdout"), errText = TranscriptKeys.str(x, "stderr")
        guard out != nil || errText != nil else { return nil }
        var s = out ?? ""
        if let e = errText, !e.isEmpty { s += (s.isEmpty ? "" : "\n") + e }
        if TranscriptKeys.bool(x, "interrupted") { s += (s.isEmpty ? "" : "\n") + "[interrupted]" }
        return s
    }

    package static func diffLine(_ s: String) -> DiffLine {
        switch s.first {
        case "+": DiffLine(kind: .added, text: String(s.dropFirst()))
        case "-": DiffLine(kind: .removed, text: String(s.dropFirst()))
        case " ": DiffLine(kind: .context, text: String(s.dropFirst()))
        default: DiffLine(kind: .context, text: s)
        }
    }
}

/// #904's chapter title rule (TranscriptOutline.title in the app forwards here since #2726, so a peer's name and a
/// hand-back's line are cut the same way a chapter title is).
package enum TranscriptTitle {
    /// Ruling R3 (spec v3.2.6): a title holds at most this many Unicode scalars.
    package static let titleCap = 120

    /// The first non-blank line, whitespace collapsed, cut to `titleCap` scalars on a character boundary
    /// (a multi-scalar emoji at the edge is left out whole, never split).
    package static func title(_ s: String, or blank: String) -> String {
        let line = s.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) } ?? ""
        let collapsed = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var out = "", n = 0
        for ch in collapsed {
            n += ch.unicodeScalars.count
            if n > titleCap { break }
            out.append(ch)
        }
        return out.isEmpty ? blank : out
    }
}

// The app keeps its own `isBlank` (TranscriptBlock.swift); this one is the module's own, so the two never meet.
fileprivate extension String {
    var isBlank: Bool { allSatisfy(\.isWhitespace) }
}
