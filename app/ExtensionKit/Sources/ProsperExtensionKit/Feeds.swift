// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// One `sessions.list` row (§4): dch's `--ls-json` row with the never-exposed keys removed. Wire names are §4's.
///
/// - A key the kit does not know is kept in `extra` and written back, so a new dch field reaches an extension
///   without a release of either side.
/// - A known key whose value is null or has another type than the typed field's is kept in `extra` under its own
///   key too (the typed field stays nil), so nothing the host sent is lost.
/// - `transcript_path` and every `*_session_id` key are dropped on decode and never encoded (§4, §6).
public struct SessionRow: Codable, Sendable, Equatable {
    public var name: String
    public var alias: String?
    public var state: String?
    public var stateReason: String?
    public var activityEpoch: Int?
    public var agents: Int?
    public var cwd: String?
    public var group: String?
    public var harness: String?
    public var shells: JSONValue?
    public var subagents: JSONValue?
    /// dch's `meta` as dch sent it.
    public var meta: JSONValue?
    public var clients: JSONValue?
    public var passiveClients: JSONValue?
    public var cols: Int?
    public var rows: Int?
    /// Always nil today: every row is a session of this Mac (#3607). Kept so that code which reads it compiles.
    public var host: String?
    /// Every other key, as sent.
    public var extra: [String: JSONValue]

    public init(name: String, alias: String? = nil, state: String? = nil, stateReason: String? = nil,
                activityEpoch: Int? = nil, agents: Int? = nil, cwd: String? = nil, group: String? = nil,
                harness: String? = nil, shells: JSONValue? = nil, subagents: JSONValue? = nil, meta: JSONValue? = nil,
                clients: JSONValue? = nil, passiveClients: JSONValue? = nil, cols: Int? = nil, rows: Int? = nil,
                host: String? = nil, extra: [String: JSONValue] = [:]) {
        self.name = name; self.alias = alias; self.state = state; self.stateReason = stateReason
        self.activityEpoch = activityEpoch; self.agents = agents; self.cwd = cwd; self.group = group
        self.harness = harness; self.shells = shells; self.subagents = subagents; self.meta = meta
        self.clients = clients; self.passiveClients = passiveClients; self.cols = cols; self.rows = rows
        self.host = host; self.extra = extra.filter { !Self.isNeverExposed($0.key) }
    }

    /// The §4 keys, in the order §4 lists them.
    public static let knownKeys = ["name", "alias", "state", "state_reason", "activity_epoch", "agents", "cwd", "group",
                                   "harness", "shells", "subagents", "meta", "clients", "passive_clients", "cols", "rows",
                                   "host"]

    /// `transcript_path` and `*_session_id` point into `~/.claude`, which is never exposed (§4, §6).
    public static func isNeverExposed(_ key: String) -> Bool {
        key == "transcript_path" || key.hasSuffix("_session_id")
    }

    public init(from decoder: Decoder) throws {
        guard case .object(let o) = try JSONValue(from: decoder) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a row is an object"))
        }
        guard let name = o["name"]?.stringValue else {
            throw DecodingError.keyNotFound(SessionRowKey("name"),
                                            .init(codingPath: decoder.codingPath, debugDescription: "a row has a name"))
        }
        var extra = o.filter { !Self.knownKeys.contains($0.key) && !Self.isNeverExposed($0.key) }
        func string(_ k: String) -> String? {
            guard let v = o[k] else { return nil }
            if let s = v.stringValue { return s }
            extra[k] = v
            return nil
        }
        func int(_ k: String) -> Int? {
            guard let v = o[k] else { return nil }
            if let i = v.intValue { return i }
            extra[k] = v
            return nil
        }
        func raw(_ k: String) -> JSONValue? {
            guard let v = o[k] else { return nil }
            if v == .null { extra[k] = v; return nil }
            return v
        }
        self.name = name
        alias = string("alias"); state = string("state"); stateReason = string("state_reason")
        activityEpoch = int("activity_epoch"); agents = int("agents"); cwd = string("cwd"); group = string("group")
        harness = string("harness"); shells = raw("shells"); subagents = raw("subagents"); meta = raw("meta")
        clients = raw("clients"); passiveClients = raw("passive_clients"); cols = int("cols"); rows = int("rows")
        host = string("host")
        self.extra = extra
    }

    public func encode(to encoder: Encoder) throws { try json.encode(to: encoder) }

    /// The row as its wire object.
    public var json: JSONValue {
        var o = extra.filter { !Self.isNeverExposed($0.key) }
        o["name"] = .string(name)
        func put(_ k: String, _ v: JSONValue?) { if let v { o[k] = v } }
        put("alias", alias.map(JSONValue.string)); put("state", state.map(JSONValue.string))
        put("state_reason", stateReason.map(JSONValue.string)); put("activity_epoch", activityEpoch.map(JSONValue.int))
        put("agents", agents.map(JSONValue.int)); put("cwd", cwd.map(JSONValue.string))
        put("group", group.map(JSONValue.string)); put("harness", harness.map(JSONValue.string))
        put("shells", shells); put("subagents", subagents); put("meta", meta); put("clients", clients)
        put("passive_clients", passiveClients); put("cols", cols.map(JSONValue.int)); put("rows", rows.map(JSONValue.int))
        put("host", host.map(JSONValue.string))
        return .object(o)
    }
}

private struct SessionRowKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

/// `sessions.list` result and `sessions.changed` data: always the whole list.
public struct SessionsList: Codable, Sendable, Equatable {
    public var rows: [SessionRow]
    public init(rows: [SessionRow]) { self.rows = rows }
}

/// #2670: one `sessions.history` row: an ended session of this host, from the island's History read (`dch --history
/// --json`), with the never-exposed keys removed at any depth by the host (as `sessions.list`'s are). The typed fields
/// are §4's; every other key is kept in `extra` (a key of another type than its typed field's stays there too), and a
/// never-exposed key is dropped on decode and never encoded.
public struct HistoryRow: Codable, Sendable, Equatable {
    public var name: String
    /// The shown title: the alias, else the agent's session name, else the name.
    public var title: String?
    public var cwd: String?
    /// The record's dch group; nil when the record carries none (dch's History records do not store one today).
    public var group: String?
    /// claude, codex or shell.
    public var harness: String?
    /// Epoch seconds; nil when dch recorded no end (a master that died without a word).
    public var endedAt: Int?
    /// How it ended, as dch wrote it ("exit 0", "signal 15", "killed", "stopped", "vanished").
    public var end: String?
    public var pinned: Bool?
    /// Every other key, as sent.
    public var extra: [String: JSONValue]

    public init(name: String, title: String? = nil, cwd: String? = nil, group: String? = nil, harness: String? = nil,
                endedAt: Int? = nil, end: String? = nil, pinned: Bool? = nil, extra: [String: JSONValue] = [:]) {
        self.name = name; self.title = title; self.cwd = cwd; self.group = group; self.harness = harness
        self.endedAt = endedAt; self.end = end; self.pinned = pinned
        self.extra = extra.filter { !SessionRow.isNeverExposed($0.key) }
    }

    public static let knownKeys = ["name", "title", "cwd", "group", "harness", "ended_at", "end", "pinned"]

    public init(from decoder: Decoder) throws {
        guard case .object(let o) = try JSONValue(from: decoder), let name = o["name"]?.stringValue else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "a row is an object with a name"))
        }
        var extra = o.filter { !Self.knownKeys.contains($0.key) && !SessionRow.isNeverExposed($0.key) }
        func string(_ k: String) -> String? {
            guard let v = o[k] else { return nil }
            if case .string(let s) = v { return s }
            extra[k] = v   // null or another type: kept as sent
            return nil
        }
        self.name = name
        title = string("title"); cwd = string("cwd"); group = string("group"); harness = string("harness")
        end = string("end")
        endedAt = o["ended_at"]?.intValue
        if endedAt == nil, let v = o["ended_at"] { extra["ended_at"] = v }
        pinned = o["pinned"]?.boolValue
        if pinned == nil, let v = o["pinned"] { extra["pinned"] = v }
        self.extra = extra
    }

    public func encode(to encoder: Encoder) throws { try json.encode(to: encoder) }

    /// The row as its wire object.
    public var json: JSONValue {
        var o = extra.filter { !SessionRow.isNeverExposed($0.key) }
        o["name"] = .string(name)
        func put(_ k: String, _ v: JSONValue?) { if let v { o[k] = v } }
        put("title", title.map(JSONValue.string)); put("cwd", cwd.map(JSONValue.string))
        put("group", group.map(JSONValue.string)); put("harness", harness.map(JSONValue.string))
        put("ended_at", endedAt.map(JSONValue.int)); put("end", end.map(JSONValue.string))
        put("pinned", pinned.map(JSONValue.bool))
        return .object(o)
    }
}

/// #2670: `sessions.history` result and `sessions.history.changed` data: always the whole list.
public struct SessionsHistory: Codable, Sendable, Equatable {
    public var rows: [HistoryRow]
    public init(rows: [HistoryRow]) { self.rows = rows }
}

/// #2670: `sessions.revive` args and result (`{name}`: the result's is the name it revived as).
public struct SessionName: Codable, Sendable, Equatable {
    public var name: String
    public init(name: String) { self.name = name }
}

/// #2674: `terminal.detach` args: the stream id `terminal.attach` answered.
public struct TerminalStreamID: Codable, Sendable, Equatable {
    public var stream: String
    public init(stream: String) { self.stream = stream }
}

/// #2674: `terminal.detach` result: always `{detached: true}` (an unknown stream is the error `not_found`).
public struct TerminalDetached: Codable, Sendable, Equatable {
    public var detached: Bool
    public init(detached: Bool) { self.detached = detached }
}

/// #2675: `files.close` args: the handle id `files.open` answered.
public struct FileHandleID: Codable, Sendable, Equatable {
    public var handle: String
    public init(handle: String) { self.handle = handle }
}

/// #2675: `files.close` result: always `{closed: true}` (an unknown handle is the error `not_found`).
public struct FilesClosed: Codable, Sendable, Equatable {
    public var closed: Bool
    public init(closed: Bool) { self.closed = closed }
}

/// #2671: `sessions.read` args: a live session's name and how many of its last lines, 1...500.
public struct SessionReadArgs: Codable, Sendable, Equatable {
    public var name: String
    public var recent: Int
    public init(name: String, recent: Int) { self.name = name; self.recent = recent }
}

/// #2671: `sessions.read` result: the session's last lines as plain text, at most 64 KiB (the newest kept), and
/// whether the host cut it.
public struct SessionScrollback: Codable, Sendable, Equatable {
    public var name: String
    public var text: String
    public var truncated: Bool
    public init(name: String, text: String, truncated: Bool) { self.name = name; self.text = text; self.truncated = truncated }
}

/// #2671: one ref of `refs.list` and `refs.changed`: kind file, pull, issue, ticket, commit or url.
public struct SessionRef: Codable, Sendable, Equatable {
    public var kind: String
    public var value: String
    public var defined: Bool
    public var count: Int
    public init(kind: String, value: String, defined: Bool, count: Int) {
        self.kind = kind; self.value = value; self.defined = defined; self.count = count
    }
}

/// #2671: `refs.list` result and `refs.changed` data: one session's whole list.
public struct RefsList: Codable, Sendable, Equatable {
    public var session: String
    public var refs: [SessionRef]
    public init(session: String, refs: [SessionRef]) { self.session = session; self.refs = refs }
}

/// #2671: one project of `ledger.projects`: its name and the cwd substrings it claims.
public struct LedgerProject: Codable, Sendable, Equatable {
    public var name: String
    public var paths: [String]
    public init(name: String, paths: [String]) { self.name = name; self.paths = paths }
}

/// #2671: `ledger.projects` result.
public struct LedgerProjects: Codable, Sendable, Equatable {
    public var rows: [LedgerProject]
    public init(rows: [LedgerProject]) { self.rows = rows }
}

/// #2672: `questions.answer` args: the session, the open question's id and the answer text (≤ 4000 bytes).
public struct AnswerArgs: Codable, Sendable, Equatable {
    public var session: String
    public var qid: String
    public var text: String
    public init(session: String, qid: String, text: String) { self.session = session; self.qid = qid; self.text = text }
}

/// #2672: `questions.answer` result: always `{delivered: true}` (a refusal is an error).
public struct AnswerDelivered: Codable, Sendable, Equatable {
    public var delivered: Bool
    public init(delivered: Bool) { self.delivered = delivered }
}

/// #2672: `sessions.start` args. `harness` is claude, codex or shell; `group` and `host` are left out when nil (the host
/// takes a missing or null one as none, and refuses an empty string).
public struct SessionStartArgs: Codable, Sendable, Equatable {
    public var name: String
    public var cwd: String
    public var harness: String
    public var group: String?
    /// Not served (#3607): a start with a host is refused as `unsupported`. Leave it nil.
    public var host: String?
    public init(name: String, cwd: String, harness: String, group: String? = nil, host: String? = nil) {
        self.name = name; self.cwd = cwd; self.harness = harness; self.group = group; self.host = host
    }
}

/// #2672: `sessions.stop` result: always `{stopped: true}`.
public struct SessionStopped: Codable, Sendable, Equatable {
    public var stopped: Bool
    public init(stopped: Bool) { self.stopped = stopped }
}

/// #2672: `ledger.questions` args: both filters optional and left out when nil (`state` is case-folded by the host).
public struct LedgerQuestionsArgs: Codable, Sendable, Equatable {
    public var project: String?
    public var state: String?
    public init(project: String? = nil, state: String? = nil) { self.project = project; self.state = state }
}

/// #2672: one row of `ledger.questions`.
public struct LedgerQuestion: Codable, Sendable, Equatable {
    public var id: String
    public var project: String
    public var text: String
    /// ≤ 8 KB (#2671); nil from a host before it.
    public var body: String?
    public var askedAt: String
    public var state: String
    public var session: String?
    public init(id: String, project: String, text: String, body: String? = nil, askedAt: String, state: String,
                session: String? = nil) {
        self.id = id; self.project = project; self.text = text; self.body = body; self.askedAt = askedAt
        self.state = state; self.session = session
    }
    enum CodingKeys: String, CodingKey {
        case id, project, text, body, state, session
        case askedAt = "asked_at"
    }
}

/// #2672: `ledger.questions` result.
public struct LedgerQuestions: Codable, Sendable, Equatable {
    public var questions: [LedgerQuestion]
    public init(questions: [LedgerQuestion]) { self.questions = questions }
}

/// #2672: `helper.send` args: one JSON value, written to the helper's stdin as one line.
public struct HelperSendArgs: Codable, Sendable, Equatable {
    public var message: JSONValue
    public init(message: JSONValue) { self.message = message }
}

/// #2672: `helper.send` result: always `{sent: true}`.
public struct HelperSent: Codable, Sendable, Equatable {
    public var sent: Bool
    public init(sent: Bool) { self.sent = sent }
}

/// #2672: a terminal stream's mode (§5): passive never takes input; active needs `terminal.write` and the focus gate.
public enum TerminalMode: String, Codable, Sendable, Equatable {
    case passive, active
}

/// #2672: `terminal.attach` args (`cols` and `rows` 1...1000).
public struct TerminalAttachArgs: Codable, Sendable, Equatable {
    public var session: String
    public var cols: Int
    public var rows: Int
    public var mode: TerminalMode
    public init(session: String, cols: Int, rows: Int, mode: TerminalMode) {
        self.session = session; self.cols = cols; self.rows = rows; self.mode = mode
    }
}

/// #2672: `terminal.attach` result, and `terminal.resize`'s args and result: a stream and its size.
public struct TerminalSize: Codable, Sendable, Equatable {
    public var stream: String
    public var cols: Int
    public var rows: Int
    public init(stream: String, cols: Int, rows: Int) { self.stream = stream; self.cols = cols; self.rows = rows }
}

/// #2672: `terminal.focus` args and result.
public struct TerminalFocus: Codable, Sendable, Equatable {
    public var stream: String
    public var focused: Bool
    public init(stream: String, focused: Bool) { self.stream = stream; self.focused = focused }
}

/// #2672: `terminal.input` args: `data` is the bytes as base64 (≤ 64 KiB decoded).
public struct TerminalInputArgs: Codable, Sendable, Equatable {
    public var stream: String
    public var data: String
    public init(stream: String, data: String) { self.stream = stream; self.data = data }
    public init(stream: String, bytes: Data) { self.stream = stream; self.data = bytes.base64EncodedString() }
}

/// #2672: `terminal.input` result: the bytes written, or `written: 0, dropped: true` while the stream is not active.
public struct TerminalWritten: Codable, Sendable, Equatable {
    public var stream: String
    public var written: Int
    public var dropped: Bool?
    public init(stream: String, written: Int, dropped: Bool? = nil) {
        self.stream = stream; self.written = written; self.dropped = dropped
    }
}

/// #2672: `terminal.ack` args: the decoded bytes of output taken since the last ack (≥ 1).
public struct TerminalAckArgs: Codable, Sendable, Equatable {
    public var stream: String
    public var bytes: Int
    public init(stream: String, bytes: Int) { self.stream = stream; self.bytes = bytes }
}

/// #2672: `terminal.ack` result: what the host still counts as unacknowledged.
public struct TerminalAcked: Codable, Sendable, Equatable {
    public var stream: String
    public var unacked: Int
    public init(stream: String, unacked: Int) { self.stream = stream; self.unacked = unacked }
}

/// #2672: `terminal.output` data: one chunk (≤ 64 KiB decoded) of stream `stream`, `data` in base64.
public struct TerminalOutput: Codable, Sendable, Equatable {
    public var stream: String
    public var seq: Int
    public var data: String
    public init(stream: String, seq: Int, data: String) { self.stream = stream; self.seq = seq; self.data = data }
    /// The chunk's bytes; nil when `data` is not base64.
    public var bytes: Data? { Data(base64Encoded: data) }
}

/// `sessions.state` data: `{name, from, to, reason, at}`.
public struct SessionStateChange: Codable, Sendable, Equatable {
    public var name: String
    public var from: String
    public var to: String
    public var reason: String?
    /// Epoch seconds, as `activity_epoch`.
    public var at: Int
    public init(name: String, from: String, to: String, reason: String? = nil, at: Int) {
        self.name = name; self.from = from; self.to = to; self.reason = reason; self.at = at
    }
}

/// `questions.list{session?}` and `prs.list{session?}` args: nil for every session in scope.
public struct SessionFilter: Codable, Sendable, Equatable {
    public var session: String?
    public init(session: String? = nil) { self.session = session }
}

/// One question of `questions.list`.
public struct Question: Codable, Sendable, Equatable {
    public var qid: String
    public var text: String
    public var asker: String?
    public var options: [String]
    /// ISO 8601, as dch writes it.
    public var askedAt: String?
    public var state: String

    public init(qid: String, text: String, asker: String? = nil, options: [String] = [], askedAt: String? = nil,
                state: String) {
        self.qid = qid; self.text = text; self.asker = asker; self.options = options; self.askedAt = askedAt
        self.state = state
    }

    enum CodingKeys: String, CodingKey {
        case qid, text, asker, options, state
        case askedAt = "asked_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        qid = try c.decode(String.self, forKey: .qid)
        text = try c.decode(String.self, forKey: .text)
        asker = try c.decodeIfPresent(String.self, forKey: .asker)
        options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
        askedAt = try c.decodeIfPresent(String.self, forKey: .askedAt)
        state = try c.decode(String.self, forKey: .state)
    }
}

/// `questions.list` result and `questions.changed` data.
public struct QuestionsList: Codable, Sendable, Equatable {
    public var session: String?
    public var questions: [Question]
    public init(session: String?, questions: [Question]) { self.session = session; self.questions = questions }
}

/// One PR of `prs.list`, from the row's `meta.prs`.
public struct PullRequest: Codable, Sendable, Equatable {
    public var url: String
    public var repo: String
    public var number: Int?
    public var title: String
    public var state: String?
    public var mergeable: String?
    /// Passed through as the host sends it.
    public var checks: JSONValue?

    public init(url: String, repo: String, number: Int? = nil, title: String, state: String? = nil,
                mergeable: String? = nil, checks: JSONValue? = nil) {
        self.url = url; self.repo = repo; self.number = number; self.title = title; self.state = state
        self.mergeable = mergeable; self.checks = checks
    }
}

/// `prs.list` result and `prs.changed` data.
public struct PRsList: Codable, Sendable, Equatable {
    public var session: String?
    public var prs: [PullRequest]
    public init(session: String?, prs: [PullRequest]) { self.session = session; self.prs = prs }
}

/// One pool account of `ccpool.status`: label-level, never a token.
public struct CCPoolAccount: Codable, Sendable, Equatable {
    public var label: String
    /// active, ready, limited, held or refused.
    public var state: String
    /// Epoch seconds, for limited and held only.
    public var until: Int?
    public init(label: String, state: String, until: Int? = nil) { self.label = label; self.state = state; self.until = until }
}

/// `ccpool.status` result and `ccpool.changed` data: today's shape.
public struct CCPoolStatus: Codable, Sendable, Equatable {
    public var running: Bool
    public var port: Int
    public var current: String?
    public var accounts: [CCPoolAccount]
    public init(running: Bool, port: Int, current: String? = nil, accounts: [CCPoolAccount]) {
        self.running = running; self.port = port; self.current = current; self.accounts = accounts
    }
}

/// `subscribe` args: `{"events":[...]}`.
public struct SubscribeArgs: Codable, Sendable, Equatable {
    public var events: [Event]
    public init(events: [Event]) { self.events = events }
}

/// The empty args of an op that takes none.
public struct NoArgs: Codable, Sendable, Equatable {
    public init() {}
}
