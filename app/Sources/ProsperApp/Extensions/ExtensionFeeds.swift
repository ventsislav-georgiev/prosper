import ProsperExtensions
import Foundation
import ProsperAgentPool
import ProsperDCH
import ProsperExtensionKit

// #2626: phase 1d of docs/extension-api-v2.md section 4, the host FEEDS over the mode (b) connection: sessions.list,
// questions.list, prs.list and ccpool.status (pull), and their pushes (sessions.changed, sessions.state,
// questions.changed, prs.changed, ccpool.changed). Every source is one Prosper already holds, so nothing here runs dch:
// the island's `--ls-json` bytes as AgentIsland last mapped them, the questions X-ray last read, the row's meta.prs
// and the pool status host.ccpool.status() reads. Rows reach them through ExtensionFeedSources and use fakes.

// MARK: - sources

/// What the feeds read. Every call is cheap (an in-memory copy); none runs dch.
protocol ExtensionFeedSources: Sendable {
    /// Every `--ls-json` row object the island holds now, every dir's rows in one list, as dch sent them.
    func sessionRows() -> [JSONValue]
    /// The questions X-ray last read, by session name.
    func questions() -> [String: [Question]]
    /// The pool's label-level status (host.ccpool.status()'s shape); nil when it does not read.
    func poolStatus() -> CCPoolStatus?
    /// #2670: the island's last History read (`dch --history --json`, newest first), as the island holds it.
    func historyRecords() -> [DchHistoryRecord]
}

extension ExtensionFeedSources {
    /// #2670: a source with no History (a Lua or ledger row's fake) serves none.
    func historyRecords() -> [DchHistoryRecord] { [] }
}

/// #2670: the island's last History read (AgentIslandController.setHistory stores every read here, a copy of the array
/// it already holds), so sessions.history runs no dch and never waits on main. The read itself stays the island's: on
/// build, on open, after an action and on a session leaving, never on a timer; `wanted` adds "an extension connection is
/// open" to the leaving edge (AgentIslandController.extensionsWantHistory). Thread-safe; the listener runs on the
/// recording thread (main) only when the records changed, so the hub hops off main itself.
final class ExtensionFeedIslandHistory: @unchecked Sendable {
    static let shared = ExtensionFeedIslandHistory()

    private let lock = NSLock()
    private var records: [DchHistoryRecord] = []           // guarded by `lock`
    private var listener: (@Sendable () -> Void)?           // guarded by `lock`
    private var wanted: (@Sendable () -> Bool)?             // guarded by `lock`

    func setListener(_ l: (@Sendable () -> Void)?) { lock.withLock { listener = l } }
    func setWanted(_ w: (@Sendable () -> Bool)?) { lock.withLock { wanted = w } }

    /// Whether an extension wants the History kept fresh (a mode (b) connection is open); false with no host.
    var isWanted: Bool { (lock.withLock { wanted })?() ?? false }

    func record(_ history: [DchHistoryRecord]) {
        let notify: (@Sendable () -> Void)? = lock.withLock {
            guard records != history else { return nil }
            records = history
            return listener
        }
        notify?()
    }

    func snapshot() -> [DchHistoryRecord] { lock.withLock { records } }
}

/// The island poller's latest `--ls-json` array per socket dir (AgentIsland.sessions offers every list it maps: a poll,
/// a follow line, a shim's list, the phone server's). Only the dirs the island poller last listed (prune(keeping:))
/// feed extensions (#2659): a list of any other dir is ignored. Storing is a reference copy; the bytes are compared only once a listener is set (the
/// mode (b) host's feed hub), so the island pays nothing with no mode (b) record. A `-lj` fallback (no JSON array)
/// keeps the dir's last array. Thread-safe: the island records on its poll queue.
final class ExtensionFeedIslandRows: @unchecked Sendable {
    static let shared = ExtensionFeedIslandRows()

    private let lock = NSLock()
    private var byDir: [String: Data] = [:]                 // guarded by `lock`
    private var listener: (@Sendable () -> Void)?           // guarded by `lock`
    private var kept: Set<String> = []                      // guarded by `lock`: the dirs the island poller last listed

    /// Called once per change of any dir's array, off the main thread.
    func setListener(_ l: (@Sendable () -> Void)?) { lock.withLock { listener = l } }

    /// Stores `dir`'s array only when the island poller lists that dir (the last prune(keeping:) named it): the phone
    /// server lists dirs the island does not poll, and those must not flash through the feeds. Before the first prune
    /// nothing is stored (the poller's first tick prunes before it lists).
    func record(_ json: Data, dir: String) {
        // A JSON array starts with "[" after optional whitespace; anything else (empty, the -lj fallback) is not stored.
        guard let first = json.first(where: { !($0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09) }), first == 0x5B else {
            return
        }
        let notify: (@Sendable () -> Void)? = lock.withLock {
            guard kept.contains(dir) else { return nil }
            guard let listener else { byDir[dir] = json; return nil }
            guard byDir[dir] != json else { return nil }
            byDir[dir] = json
            return listener
        }
        notify?()
    }

    /// #2659: forgets every dir not in `dirs` (the island polls it no more: a settings change, an isolated dir gone), so
    /// its sessions leave sessions.list, prs.list and the questions scope. The listener runs once when a dir went. Called
    /// by the island poller every tick with the dirs it reads: one lock and a scan of at most a few keys. It also sets
    /// the dirs record(_:dir:) accepts: only the island poller's dirs feed extensions.
    func prune(keeping dirs: [String]) {
        let notify: (@Sendable () -> Void)? = lock.withLock {
            kept = Set(dirs)
            let gone = byDir.keys.filter { !dirs.contains($0) }
            guard !gone.isEmpty else { return nil }
            for d in gone { byDir[d] = nil }
            return listener
        }
        notify?()
    }

    /// Each dir's array, sorted by dir.
    func snapshot() -> [Data] { lock.withLock { byDir.sorted { $0.key < $1.key }.map(\.value) } }

    /// #2669: each dir's array with its dir, sorted by dir (ExtensionQuestionsWatch reads a session's dir from it).
    func snapshotByDir() -> [(dir: String, json: Data)] {
        lock.withLock { byDir.sorted { $0.key < $1.key }.map { (dir: $0.key, json: $0.value) } }
    }
}

/// The questions X-ray's panel last read (XrayPanelModel.questions), and #2669 the reads ExtensionQuestionsWatch runs
/// for every live session whose row count moved (the later read wins), by session name. A read that failed (nil) keeps
/// the last list. Thread-safe; the listener runs on the recording thread (main), so it only stores and calls the
/// listener (the hub hops off main itself). A session no row has any more is dropped at read time by ExtensionFeeds
/// (#2659), not here.
final class ExtensionFeedXrayQuestions: @unchecked Sendable {
    static let shared = ExtensionFeedXrayQuestions()

    private let lock = NSLock()
    private var bySession: [String: [Question]] = [:]        // guarded by `lock`
    private var listener: (@Sendable (String) -> Void)?      // guarded by `lock`

    func setListener(_ l: (@Sendable (String) -> Void)?) { lock.withLock { listener = l } }

    func record(_ session: String, _ questions: [Question]) {
        let notify: (@Sendable (String) -> Void)? = lock.withLock {
            guard bySession[session] != questions else { return nil }
            bySession[session] = questions
            return listener
        }
        notify?(session)
    }

    func snapshot() -> [String: [Question]] { lock.withLock { bySession } }
}

/// #2671: where each X-ray refs read of a live session is offered for refs.changed: the Refs tab's (XrayPanelModel.refs'
/// didSet, on main) and refs.list's own (ExtensionFiles.compute). It keeps nothing: the hub keeps the last list it
/// pushed per session and compares there, off main. No listener (no mode (b) host, every row): nothing happens.
final class ExtensionFeedXrayRefs: @unchecked Sendable {
    static let shared = ExtensionFeedXrayRefs()

    private let lock = NSLock()
    private var listener: (@Sendable (String, XrayRefs) -> Void)?   // guarded by `lock`

    func setListener(_ l: (@Sendable (String, XrayRefs) -> Void)?) { lock.withLock { listener = l } }

    func record(_ session: String, _ refs: XrayRefs) {
        let notify = lock.withLock { listener }
        notify?(session, refs)
    }
}

extension XrayTasks {
    /// The read as `questions.list` questions: the whole description when there is one, else the title.
    var feedQuestions: [Question] {
        tasks.map { t in
            Question(qid: t.id, text: t.description ?? t.title, asker: t.asker, options: t.options,
                     askedAt: t.created.map { $0.ISO8601Format() }, state: t.label.isEmpty ? t.status.rawValue : t.label)
        }
    }
}

/// The live sources: the island's rows, X-ray's questions and ExtensionPoolStatus.
struct LiveExtensionFeedSources: ExtensionFeedSources {
    func sessionRows() -> [JSONValue] {
        SessionFeed.rowData().flatMap { (try? JSONDecoder().decode([JSONValue].self, from: $0)) ?? [] }
    }

    func questions() -> [String: [Question]] { ExtensionFeedXrayQuestions.shared.snapshot() }

    func poolStatus() -> CCPoolStatus? {
        try? JSONDecoder().decode(CCPoolStatus.self, from: Data(ExtensionPoolStatus.json().utf8))
    }

    func historyRecords() -> [DchHistoryRecord] { ExtensionFeedIslandHistory.shared.snapshot() }
}

// MARK: - the pull feeds

/// The four pull feeds, their scope filter, the field strip and the limits (section 4). Over a limit the reply is cut,
/// never failed. #2631: refs.list and files.open are served by `files` (ExtensionFiles); #2663: ledger.questions by
/// `ledger` (ExtensionLedger).
struct ExtensionFeeds: Sendable {
    static let maxRows = 2_000
    /// Strings in a row, a question's other fields, a PR: at most this many Unicode scalars (PanelBudget.cut's unit).
    static let maxString = 4_096
    static let maxQuestionText = 8_192
    static let maxQuestionsPerSession = 200
    static let maxPRsPerSession = 100

    let sources: ExtensionFeedSources
    let grants: ExtensionGrantStore
    /// #2631: refs.list and files.open (ExtensionFiles); the app's shared one unless a row gives its own.
    var files: ExtensionFiles = .shared
    /// #2663: ledger.questions and the ledger.changed watch (ExtensionLedger); the app's unless a row gives its own.
    var ledger: ExtensionLedger = .shared

    /// The handlers ExtensionXPCDispatch runs once the grant is held.
    func handlers() -> [Op: ExtensionXPCDispatch.Handler] {
        let feeds = self
        return [
            .sessionsList: { _, holder in .success(feeds.sessionsList(holder)) },
            .questionsList: { request, holder in feeds.questionsList(request, holder) },
            .prsList: { request, holder in feeds.prsList(request, holder) },
            .ccpoolStatus: { _, _ in .success(feeds.ccpoolStatus()) },
            .refsList: { request, holder in await feeds.files.refsList(request, holder, feeds: feeds) },
            .filesOpen: { request, holder in await feeds.files.open(request, holder, feeds: feeds) },
            .ledgerQuestions: { request, holder in await feeds.ledger.questions(request, holder) },
            .sessionsHistory: { _, holder in .success(feeds.sessionsHistory(holder)) },   // #2670
            .ledgerProjects: { request, holder in await feeds.ledger.projects(request, holder) },   // #2671
        ]
    }

    // MARK: strip and cut

    /// `s` cut to `limit` Unicode scalars, as PanelBudget.cut cuts (a short UTF-8 count skips the scalar count).
    static func cut(_ s: String, _ limit: Int = maxString) -> String {
        if s.utf8.count <= limit || s.unicodeScalars.count <= limit { return s }
        return PanelBudget.prefix(s, limit)
    }

    /// The field strip: every `transcript_path` and `*_session_id` key removed at any depth (they point into ~/.claude,
    /// section 6), and every string cut to maxString. Everything else passes as dch sent it.
    static func strip(_ v: JSONValue) -> JSONValue {
        switch v {
        case .string(let s): return .string(cut(s))
        case .array(let a): return .array(a.map(strip))
        case .object(let o):
            var out: [String: JSONValue] = [:]
            for (k, x) in o where !ProsperExtensionKit.SessionRow.isNeverExposed(k) { out[k] = strip(x) }   // #2704: ProsperDCH has a SessionRow too
            return .object(out)
        default: return v
        }
    }

    // MARK: scope

    /// The scope `holder` holds `grant` with: a system extension's is all.
    func scope(_ holder: GrantHolder, _ grant: Grant) -> GrantScope {
        holder.isSystem ? .all : grants.scope(holder.id, grant)
    }

    /// A row's scope subject: its name and its dch group.
    static func session(of row: JSONValue) -> GrantSession? {
        guard let name = row["name"]?.stringValue, !name.isEmpty else { return nil }
        return GrantSession(name: name, groups: row["group"]?.stringValue.map { [$0] } ?? [])
    }

    /// Every row object with a name, stripped, in the source's order (not yet scoped or capped).
    func rows() -> [JSONValue] {
        sources.sessionRows().compactMap { r in
            guard case .object(var o) = r, Self.session(of: r) != nil else { return nil }
            o["usage"] = nil        // #3227: what a session used is not what the sessions grant names
            return Self.strip(.object(o))
        }
    }

    /// The scope subject of `name`: its group from the current rows, none when no row has it.
    func session(named name: String, rows: [JSONValue]) -> GrantSession {
        rows.first { $0["name"]?.stringValue == name }.flatMap(Self.session(of:)) ?? GrantSession(name: name)
    }

    // MARK: sessions.list

    func sessionsList(_ holder: GrantHolder, rows given: [JSONValue]? = nil) -> JSONValue {
        let sc = scope(holder, .feedSessions)
        let kept = (given ?? rows()).lazy.filter { r in Self.session(of: r).map(sc.covers) ?? false }
        let text = textScope(holder)
        let shown = Array(kept.prefix(Self.maxRows)).map { r in
            Self.session(of: r).map { text?.covers($0) ?? false } == true ? r : Self.withoutProgramText(r)
        }
        return .object(["rows": .array(shown)])
    }

    // MARK: the program's own text (#2863)

    /// The sessions whose program text (a waiting question, an error) `holder` may read: its feed.questions scope; nil
    /// without that grant. Read at each pull and push, so a revoke or a narrower scope counts from the next one on.
    func textScope(_ holder: GrantHolder) -> GrantScope? {
        grants.isGranted(holder, .feedQuestions) ? scope(holder, .feedQuestions) : nil
    }

    /// `row` without what the program wrote: `state_reason` and `program_status.msg`, whatever the state is. The rest of
    /// the report stays. A report that is neither an object nor null may be the text itself, so it goes whole.
    static func withoutProgramText(_ row: JSONValue) -> JSONValue {
        guard case .object(var o) = row else { return row }
        o["state_reason"] = nil
        switch o["program_status"] {
        case nil, .null?: break
        case .object(var report)?:
            report["msg"] = nil
            o["program_status"] = .object(report)
        default: o["program_status"] = nil
        }
        return .object(o)
    }

    // MARK: sessions.history (#2670)

    /// One History record as a sessions.history row. Built from named fields only: the record's agent session id
    /// (dch's `agent.session_id`, a key the strip's `*_session_id` rule would not catch), its CLAUDE_CONFIG_DIR, its
    /// argv and its Codex thread are never copied. Then the sessions feed's own strip (every `transcript_path` and
    /// `*_session_id` at any depth, strings cut to maxString) runs over it, so a field added here later is held to the
    /// same rule. `group`: dch's History records store none, so null.
    static func historyRow(_ r: DchHistoryRecord) -> JSONValue {
        let harness = r.codex != nil || AgentIsland.isInteractiveCodex(r.argv) ? "codex"
            : r.agent?.kind == "claude" || AgentIsland.isInteractiveClaude(r.argv) ? "claude" : "shell"
        let ended = ExtensionFeedHub.epoch(r.ended), started = ExtensionFeedHub.epoch(r.started)
        var o: [String: JSONValue] = [
            "name": .string(r.name), "title": .string(r.title), "cwd": r.cwd.isEmpty ? .null : .string(r.cwd),
            "group": .null, "harness": .string(harness), "ended_at": ended > 0 ? .int(ended) : .null,
            "started_at": started > 0 ? .int(started) : .null, "end": .string(r.end.isEmpty ? "vanished" : r.end),
            "pinned": .bool(r.pinned),
        ]
        if !r.alias.isEmpty { o["alias"] = .string(r.alias) }
        if let a = r.agent {
            o["agent"] = .object(["kind": .string(a.kind), "name": .string(a.name)])
        }
        return strip(.object(o))
    }

    /// The ended sessions of this host, stripped, newest first: one row per name per socket dir (its newest record), none
    /// for another Mac's record and none for a name live now (`live`: the sessions feed's rows; nil reads them).
    func historyRows(live given: [JSONValue]? = nil) -> [JSONValue] {
        let live = Set((given ?? rows()).compactMap { $0["name"]?.stringValue })
        return AgentIsland.newestPerName(sources.historyRecords())
            .filter { !AgentWindowModel.isRemote($0) && !live.contains($0.name) }
            .map(Self.historyRow)
    }

    /// The scope subject of the ended session `name` of this host; nil when none has that name (or it is live now).
    func endedSession(named name: String) -> GrantSession? {
        historyRows().first { $0["name"]?.stringValue == name }.flatMap(Self.session(of:))
    }

    /// `sessions.history` -> `{rows:[...]}`: the ended rows the holder's feed.sessions scope covers, at most maxRows.
    func sessionsHistory(_ holder: GrantHolder, history given: [JSONValue]? = nil) -> JSONValue {
        let sc = scope(holder, .feedSessions)
        let covered = (given ?? historyRows()).filter { Self.session(of: $0).map { sc.covers($0) } == true }
        return .object(["rows": .array(Array(covered.prefix(Self.maxRows)))])
    }

    // MARK: questions.list

    /// `args.session` when it is a string, nil when absent; failure when present with another type.
    static func sessionArg(_ request: Request) -> Result<String?, ReplyError> {
        switch request.args["session"] {
        case nil, .null?: return .success(nil)
        case .string(let s)?: return .success(s)
        default: return .failure(ReplyError(code: .failed, message: "session must be a string"))
        }
    }

    /// One session's questions: at most maxQuestionsPerSession, text cut to maxQuestionText, every other string to
    /// maxString.
    static func questionsJSON(_ qs: [Question], session: String?) -> [JSONValue] {
        qs.prefix(maxQuestionsPerSession).map { q in
            var o: [String: JSONValue] = [
                "qid": .string(cut(q.qid)), "text": .string(cut(q.text, maxQuestionText)),
                "options": .array(q.options.map { .string(cut($0)) }), "state": .string(cut(q.state)),
            ]
            if let a = q.asker { o["asker"] = .string(cut(a)) }
            if let t = q.askedAt { o["asked_at"] = .string(cut(t)) }
            if let session { o["session"] = .string(cut(session)) }
            return .object(o)
        }
    }

    func questionsList(_ request: Request, _ holder: GrantHolder) -> Reply.Outcome {
        let wanted: String?
        switch Self.sessionArg(request) {
        case .failure(let e): return .failure(e)
        case .success(let s): wanted = s
        }
        let sc = scope(holder, .feedQuestions)
        let rows = sources.sessionRows()
        let all = liveQuestions(rows: rows)
        if let wanted {
            guard sc.covers(session(named: wanted, rows: rows)) else {
                return .failure(ReplyError(code: .outOfScope, message: "the session is outside the grant's scope"))
            }
            return .success(.object(["session": .string(wanted),
                                     "questions": .array(Self.questionsJSON(all[wanted] ?? [], session: nil))]))
        }
        // Every session in scope: each question carries its session (a key the typed Question ignores).
        let list = all.keys.sorted().filter { sc.covers(session(named: $0, rows: rows)) }
            .flatMap { Self.questionsJSON(all[$0] ?? [], session: $0) }
        return .success(.object(["questions": .array(list)]))
    }

    /// #2659: the questions of the sessions some row of `rows` still names. The source keeps every session X-ray read;
    /// one that left every row (it ended, or its dir was pruned) reads as having none.
    func liveQuestions(rows: [JSONValue]) -> [String: [Question]] {
        let names = Set(rows.compactMap { $0["name"]?.stringValue })
        return sources.questions().filter { names.contains($0.key) }
    }

    /// The questions.changed data for `session`, or nil when `holder`'s scope does not cover it. `rows`: the source's
    /// rows when the caller has them (the hub reads them once per change).
    func questionsChanged(_ session: String, _ holder: GrantHolder, rows given: [JSONValue]? = nil) -> JSONValue? {
        let rows = given ?? sources.sessionRows()
        guard scope(holder, .feedQuestions).covers(self.session(named: session, rows: rows)) else { return nil }
        return .object(["session": .string(session),
                        "questions": .array(Self.questionsJSON(liveQuestions(rows: rows)[session] ?? [], session: nil))])
    }

    // MARK: prs.list

    /// A stripped row's `meta.prs.open` as section 4's PRs, at most maxPRsPerSession (strings were cut by the strip).
    static func prs(of row: JSONValue) -> [JSONValue] {
        guard case .array(let open)? = row["meta"]?["prs"]?["open"] else { return [] }
        return Array(open.lazy.compactMap { e -> JSONValue? in
            guard case .object(let p) = e else { return nil }
            var o: [String: JSONValue] = ["url": .string(p["url"]?.stringValue ?? ""),
                                          "repo": .string(p["repo"]?.stringValue ?? ""),
                                          "title": .string(p["title"]?.stringValue ?? "")]
            if let n = p["number"]?.intValue ?? p["num"]?.intValue { o["number"] = .int(n) }
            o["state"] = .string(p["state"]?.stringValue ?? (p["draft"]?.boolValue == true ? "draft" : "open"))
            if let m = p["mergeable"]?.stringValue { o["mergeable"] = .string(m) }
            if let c = p["checks"] ?? p["ci"] { o["checks"] = c }
            return .object(o)
        }.prefix(maxPRsPerSession))
    }

    func prsList(_ request: Request, _ holder: GrantHolder) -> Reply.Outcome {
        let wanted: String?
        switch Self.sessionArg(request) {
        case .failure(let e): return .failure(e)
        case .success(let s): wanted = s
        }
        let sc = scope(holder, .feedPRs)
        let all = rows()
        if let wanted {
            guard sc.covers(session(named: wanted, rows: all)) else {
                return .failure(ReplyError(code: .outOfScope, message: "the session is outside the grant's scope"))
            }
            let row = all.first { $0["name"]?.stringValue == wanted }
            return .success(.object(["session": .string(wanted), "prs": .array(row.map(Self.prs(of:)) ?? [])]))
        }
        var list: [JSONValue] = []
        for row in all {
            guard let s = Self.session(of: row), sc.covers(s) else { continue }
            for case .object(var p) in Self.prs(of: row) {
                p["session"] = .string(s.name)
                list.append(.object(p))
            }
        }
        return .success(.object(["prs": .array(list)]))
    }

    // MARK: ccpool.status

    /// Today's shape; "not running, no accounts" when the pool status does not read. Labels cut to maxString.
    func ccpoolStatus() -> JSONValue { Self.poolJSON(sources.poolStatus()) }

    static func poolJSON(_ s: CCPoolStatus?) -> JSONValue {
        let s = s ?? CCPoolStatus(running: false, port: 0, accounts: [])
        var o: [String: JSONValue] = [
            "running": .bool(s.running), "port": .int(s.port),
            "accounts": .array(s.accounts.map { a in
                var x: [String: JSONValue] = ["label": .string(cut(a.label)), "state": .string(cut(a.state))]
                if let u = a.until { x["until"] = .int(u) }
                return .object(x)
            }),
        ]
        if let c = s.current { o["current"] = .string(cut(c)) }
        return .object(o)
    }
}

// MARK: - pushes

/// Where one connection's pushes go (the peer's ProsperExtensionPushXPC proxy; a recorder in rows).
protocol ExtensionPushSink: AnyObject, Sendable {
    func push(_ envelope: Data)
}

/// One rate gate: at most one send per `interval`. A change inside the interval waits for its end and then sends once,
/// whatever came in between (the send reads the newest state).
struct PushCoalescer: Sendable {
    enum Step: Equatable { case sendNow, wait(TimeInterval), alreadyWaiting }

    let interval: TimeInterval
    private(set) var last = -TimeInterval.infinity
    private(set) var pending = false

    init(interval: TimeInterval) { self.interval = interval }

    mutating func offer(at t: TimeInterval) -> Step {
        if pending { return .alreadyWaiting }
        let due = last + interval
        if t >= due {
            last = t
            return .sendNow
        }
        pending = true
        return .wait(due - t)
    }

    mutating func fired(at t: TimeInterval) {
        pending = false
        last = t
    }
}

/// The pushes of every mode (b) connection: `subscribe` registers events per connection; sessions.changed is coalesced
/// to at most 4/s, ccpool.changed to at most 1/s, sessions.state is held to 20/s per extension (past that dropped: the
/// next sessions.changed carries the state). Scope filters every push, and the grant is checked again at send time
/// against the record's holder as it is then: a push to a connection whose record lost the grant (or went) is dropped.
final class ExtensionFeedHub: @unchecked Sendable {
    typealias Clock = @Sendable () -> TimeInterval
    typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    static let sessionsInterval: TimeInterval = 0.25
    static let ccpoolInterval: TimeInterval = 1
    static let statePerSecond = 20
    /// #2663: a burst of ledger file changes sends one ledger.changed this long after its last change.
    static let ledgerDebounce: TimeInterval = 0.25
    static let dispatchSchedule: Schedule = { seconds, block in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: block)
    }
    /// #2659: runs a block off the recording thread. Live: async on the hub's serial utility queue.
    typealias Hop = @Sendable (@escaping @Sendable () -> Void) -> Void
    /// #2659: runs one push on its connection's serial queue. Live: async; rows may run it in place.
    typealias PushRun = @Sendable (DispatchQueue, @escaping @Sendable () -> Void) -> Void
    static let asyncPush: PushRun = { queue, block in queue.async(execute: block) }

    let feeds: ExtensionFeeds
    private let now: Clock
    private let schedule: Schedule
    private let hop: Hop
    private let pushRun: PushRun

    private struct Subscription {
        let record: String
        /// The peer's sink; the live one holds its connection weakly (the host's accepted table owns it).
        let sink: ExtensionPushSink
        /// #2659: this connection's pushes, one at a time in seq order (seq is taken and the push queued under `lock`).
        let queue: DispatchQueue
        /// #2622: the connection's own holder lookup (a Lua extension's, ExtensionLuaFeeds); nil: the host's
        /// `setHolderLookup` one (mode (b) records).
        let holder: (@Sendable () -> GrantHolder?)?
        var events: Set<Event> = []
        var seq = 0
    }

    private let lock = NSLock()
    private var holderOf: (@Sendable (String) -> GrantHolder?)?    // guarded by `lock`
    private var subs: [UInt64: Subscription] = [:]                 // guarded by `lock`
    private var nextID: UInt64 = 0                                 // guarded by `lock`
    private var sessionsGate = PushCoalescer(interval: ExtensionFeedHub.sessionsInterval)   // guarded by `lock`
    private var ccpoolGate = PushCoalescer(interval: ExtensionFeedHub.ccpoolInterval)       // guarded by `lock`
    /// The last list's state and reason by session name; nil: no baseline (no row subscriber since the last reset).
    private var lastStates: [String: (state: String?, reason: String?)]?   // guarded by `lock`
    private var lastPRs: [String: [JSONValue]] = [:]               // guarded by `lock`
    /// sessions.state send times per record id, the last second's only.
    private var stateSent: [String: [TimeInterval]] = [:]          // guarded by `lock`
    private var lastPool: CCPoolStatus?                            // guarded by `lock`
    private var poolTicking = false                                // guarded by `lock`
    /// #2663: each record's ledger.changed debounce generation; only the newest wait sends.
    private var ledgerGen: [String: UInt64] = [:]                  // guarded by `lock`
    /// #2669: setFirstConnectionListener's listener.
    private var firstConnection: (@Sendable () -> Void)?           // guarded by `lock`
    /// #2670: the last sessions.history list (unscoped) the subscribers were sent or started from; nil: no subscriber.
    private var lastHistory: [JSONValue]?                          // guarded by `lock`
    /// #2671: the refs list last pushed per session (refs.changed); emptied when no subscriber is left.
    private var lastRefs: [String: [JSONValue]] = [:]              // guarded by `lock`
    /// #2671: the most sessions whose last refs list is kept; past it one kept session is dropped (its next read pushes).
    static let maxRefSessions = ExtensionFiles.maxKept

    init(feeds: ExtensionFeeds, now: @escaping Clock = { Date().timeIntervalSince1970 },
         schedule: @escaping Schedule = ExtensionFeedHub.dispatchSchedule, hop: Hop? = nil,
         pushRun: @escaping PushRun = ExtensionFeedHub.asyncPush) {
        self.feeds = feeds
        self.now = now
        self.schedule = schedule
        let work = DispatchQueue(label: "eu.illegible.prosper.extension-feeds", qos: .utility)
        self.hop = hop ?? { work.async(execute: $0) }
        self.pushRun = pushRun
    }

    /// How a record id resolves to its holder now (the host's records); nil: the record is gone.
    func setHolderLookup(_ f: @escaping @Sendable (String) -> GrantHolder?) { lock.withLock { holderOf = f } }

    // MARK: connections

    /// A new connection of record `record`; its id is what `subscribe` and `unregister` take. `holder` (#2622, a Lua
    /// extension's sink): where this connection's holder is read at send time instead of the host's lookup.
    func register(record: String, sink: ExtensionPushSink, holder: (@Sendable () -> GrantHolder?)? = nil) -> UInt64 {
        let (id, first, listener): (UInt64, Bool, (@Sendable () -> Void)?) = lock.withLock {
            let first = subs.isEmpty
            nextID &+= 1
            subs[nextID] = Subscription(record: record, sink: sink,
                                        queue: DispatchQueue(label: "eu.illegible.prosper.extension-push.\(nextID)", qos: .utility),
                                        holder: holder)
            return (nextID, first, firstConnection)
        }
        // #2669: the first connection after none: the questions watch looks at the rows as they are now
        if first, let listener { hop(listener) }
        return id
    }

    /// #2669: whether any connection is registered (the questions watch reads only then).
    var hasConnections: Bool { lock.withLock { !subs.isEmpty } }

    /// #2669: run (on the hub's hop) when a connection registers while none was.
    func setFirstConnectionListener(_ l: (@Sendable () -> Void)?) { lock.withLock { firstConnection = l } }

    func unregister(_ id: UInt64) {
        let ledgerRecord: String? = lock.withLock {
            let gone = subs.removeValue(forKey: id)
            resetIfIdleLocked()
            guard let gone, gone.events.contains(.ledgerChanged) else { return nil }
            return gone.record
        }
        // #2663: the record's last ledger.changed subscriber went: its file is watched no more. #2663 (QA q1692 r1):
        // "the last" is decided under the ledger's lock, where the stop happens, so a subscribe of the record landing
        // after this connection left keeps (or restarts) the watch.
        if let ledgerRecord {
            feeds.ledger.unwatch(record: ledgerRecord, wanted: { self.hasLedgerSubscriber(ledgerRecord) })
        }
        feeds.files.connectionEnded(id)   // #2631: its file handles stop counting
    }

    /// The events connection `id` is subscribed to (rows).
    func events(_ id: UInt64) -> Set<Event> { lock.withLock { subs[id]?.events ?? [] } }

    /// #2632: the live connections of record `record` (XPC and Lua sinks alike), in id order.
    func connections(record: String) -> [UInt64] {
        lock.withLock { subs.filter { $0.value.record == record }.keys.sorted() }
    }

    /// #2630: one push to connection `id` outside its subscriptions (a terminal stream's output and resync: the stream
    /// checked terminal.read at attach and closes on its revoke). The seq is taken and the push queued on the
    /// connection's serial queue under `lock`, as deliver does, so pushes leave in call order. false: the connection is gone.
    @discardableResult
    func push(_ event: Event, data: JSONValue, to id: UInt64) -> Bool {
        lock.withLock {
            guard let sub = subs[id] else { return false }
            subs[id]?.seq += 1
            let seq = subs[id]?.seq ?? 0, sink = sub.sink, queue = sub.queue
            pushRun(queue) {
                guard let bytes = try? Envelope.push(Push(event: event, seq: seq, data: data)).encoded() else { return }
                sink.push(bytes)
            }
            return true
        }
    }

    /// The dispatch's `subscribe` handler (the grants were checked there): adds the events to the connection's set.
    func subscribe(_ request: Request, connection id: UInt64) -> Reply.Outcome {
        guard case .array(let list)? = request.args["events"] else {
            return .failure(ReplyError(code: .failed, message: "subscribe needs events: [names]"))
        }
        let events = list.compactMap { $0.stringValue.map(Event.init(rawValue:)) }
        let needsRows = !Set(events).isDisjoint(with: [.sessionsState, .prsChanged])
        let baseline = needsRows ? feeds.rows() : nil
        let pool = events.contains(.ccpoolChanged) ? feeds.sources.poolStatus() : nil
        let history = events.contains(.sessionsHistoryChanged) ? feeds.historyRows() : nil   // #2670: the baseline
        let done: (all: [Event], startTick: Bool, record: String)? = lock.withLock {
            guard let record = subs[id]?.record else { return nil }
            subs[id]?.events.formUnion(events)
            if let baseline, lastStates == nil { setBaselineLocked(baseline) }
            if let history, lastHistory == nil { lastHistory = history }
            var start = false
            if events.contains(.ccpoolChanged), !poolTicking {
                poolTicking = true
                lastPool = pool
                start = true
            }
            return (all: (subs[id]?.events ?? []).sorted { $0.rawValue < $1.rawValue }, startTick: start, record: record)
        }
        guard let done else { return .failure(ReplyError(code: .failed, message: "the connection is gone")) }
        if done.startTick { schedulePoolTick() }
        // #2663: the record's ledger file is watched while a connection of it subscribes to ledger.changed
        if events.contains(.ledgerChanged) {
            let record = done.record
            feeds.ledger.watch(record: record, onChange: { [weak self] in self?.ledgerDidChange(record: record) },
                               wanted: { self.hasLedgerSubscriber(record) })
        }
        return .success(.object(["events": .array(done.all.map { .string($0.rawValue) })]))
    }

    // MARK: source changes

    /// The island's list changed: sessions.state and prs.changed for what moved, then a coalesced sessions.changed.
    func sessionsDidChange() {
        let wanted: Set<Event> = [.sessionsChanged, .sessionsState, .prsChanged, .sessionsHistoryChanged]
        guard lock.withLock({ subs.values.contains { !$0.events.isDisjoint(with: wanted) } }) else { return }
        let rows = feeds.rows()
        let (moves, prMoves) = lock.withLock { diffLocked(rows) }
        let at = Self.epoch(now())
        for m in moves {
            let subject = feeds.session(named: m.name, rows: rows)
            deliver(.sessionsState, session: subject, rateLimited: true) { holder in
                // #2863: the reason is the row's state_reason, so it needs feed.questions too
                let reason = self.feeds.textScope(holder)?.covers(subject) == true ? m.reason : nil
                return .object(["name": .string(m.name), "from": .string(m.from), "to": .string(m.to),
                                "reason": reason.map(JSONValue.string) ?? .null, "at": .int(at)])
            }
        }
        for (name, prs) in prMoves {
            let data: JSONValue = .object(["session": .string(name), "prs": .array(prs)])
            deliver(.prsChanged, session: feeds.session(named: name, rows: rows)) { _ in data }
        }
        offerSessions()
        sendHistoryIfChanged(live: rows)   // #2670: a session that ended or came back moves the ended list
    }

    /// #2670: the island read its History again (it ran on main: one lock and a hop, as questionsDidChange). With no
    /// sessions.history.changed subscriber, nothing more.
    func historyDidChange() {
        guard lock.withLock({ lastHistory != nil }) else { return }
        hop { [weak self] in self?.sendHistoryIfChanged(live: nil) }
    }

    /// #2670: sessions.history.changed, the whole list per holder's scope, only when the ended list differs from the
    /// last one sent (the compare and the store under one lock, so two callers with one new list push once).
    private func sendHistoryIfChanged(live: [JSONValue]?) {
        guard lock.withLock({ lastHistory != nil }) else { return }
        let list = feeds.historyRows(live: live)
        let changed: Bool = lock.withLock {
            guard let last = lastHistory, last != list else { return false }
            lastHistory = list
            return true
        }
        guard changed else { return }
        deliver(.sessionsHistoryChanged, session: nil) { holder in self.feeds.sessionsHistory(holder, history: list) }
    }

    /// X-ray re-read `session`'s questions. Runs on main (XrayPanelModel.questions' didSet, through the source's
    /// listener), so here it is one lock and a hop (#2659): no subscriber, nothing more; else the rows are read and
    /// decoded and the push built on the hub's utility queue.
    func questionsDidChange(_ session: String) {
        guard lock.withLock({ subs.values.contains { $0.events.contains(.questionsChanged) } }) else { return }
        hop { [weak self] in
            guard let self else { return }
            let rows = self.feeds.sources.sessionRows()
            self.deliver(.questionsChanged, session: self.feeds.session(named: session, rows: rows)) { holder in
                self.feeds.questionsChanged(session, holder, rows: rows)
            }
        }
    }

    /// #2671: an X-ray refs read of the live session `session` landed (ExtensionFeedXrayRefs; the Refs tab's runs on
    /// main): one lock and a hop, as questionsDidChange. No refs.changed subscriber, nothing more.
    func refsDidChange(_ session: String, _ refs: XrayRefs) {
        guard lock.withLock({ subs.values.contains { $0.events.contains(.refsChanged) } }) else { return }
        hop { [weak self] in self?.sendRefsIfChanged(session, refs) }
    }

    /// #2671: refs.changed `{session, refs}` (refs.list's shape and cuts) to each subscriber whose feed.files scope
    /// covers the session, only when the list differs from the last one pushed for it (the compare and the store under
    /// one lock, so two reads with one new list push once). The first read after a subscribe pushes.
    private func sendRefsIfChanged(_ session: String, _ read: XrayRefs) {
        // Only a session refs.list would answer: exactly one live row of this Mac with that name (not another Mac's
        // "host:name" read, not a name two socket dirs share).
        let rows = feeds.sources.sessionRows()
        guard ExtensionFiles.onlyIndex(of: session, in: rows.map { $0["name"]?.stringValue ?? "" }) != nil else { return }
        let list = ExtensionFiles.rows(read).refs
        let changed: Bool = lock.withLock {
            guard subs.values.contains(where: { $0.events.contains(.refsChanged) }), lastRefs[session] != list else { return false }
            if lastRefs[session] == nil, lastRefs.count >= Self.maxRefSessions, let drop = lastRefs.keys.first {
                lastRefs[drop] = nil
            }
            lastRefs[session] = list
            return true
        }
        guard changed else { return }
        let data: JSONValue = .object(["session": .string(session), "refs": .array(list)])
        deliver(.refsChanged, session: feeds.session(named: session, rows: rows)) { _ in data }
    }

    /// The pool status changed: a coalesced ccpool.changed (at most 1/s).
    func ccpoolDidChange() {
        let step = lock.withLock { ccpoolGate.offer(at: now()) }
        switch step {
        case .sendNow: sendPool()
        case .wait(let s):
            schedule(s) { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.ccpoolGate.fired(at: self.now()) }
                self.sendPool()
            }
        case .alreadyWaiting: break
        }
    }

    /// One pool check (every second while a connection subscribes to ccpool.changed): a status unlike the last seen
    /// is a change. The checks stop when no subscriber is left.
    func poolTick() {
        let status = feeds.sources.poolStatus()
        let (changed, again): (Bool, Bool) = lock.withLock {
            guard subs.values.contains(where: { $0.events.contains(.ccpoolChanged) }) else {
                poolTicking = false
                return (false, false)
            }
            let changed = status != lastPool
            lastPool = status
            return (changed, true)
        }
        if changed { ccpoolDidChange() }
        if again { schedulePoolTick() }
    }

    /// #2663: record `record`'s ledger file (or its -wal) changed. Debounced: each change restarts a ledgerDebounce
    /// wait, and only the last wait of a burst sends one ledger.changed{} to the record's subscribers that hold
    /// feed.ledger at send time. The extension pulls ledger.questions again.
    func ledgerDidChange(record: String) {
        let gen: UInt64? = lock.withLock {
            guard hasLedgerSubscriberLocked(record) else { return nil }
            let g = (ledgerGen[record] ?? 0) &+ 1
            ledgerGen[record] = g
            return g
        }
        guard let gen else { return }
        schedule(Self.ledgerDebounce) { [weak self] in
            guard let self, self.lock.withLock({ self.ledgerGen[record] == gen }) else { return }
            self.deliver(.ledgerChanged, session: nil, record: record) { _ in .object([:]) }
        }
    }

    /// #2663: a connection of record `record` is subscribed to ledger.changed now. Read by the ledger under its own
    /// lock (QA q1692 r1), so it takes `lock` and nothing else.
    func hasLedgerSubscriber(_ record: String) -> Bool { lock.withLock { hasLedgerSubscriberLocked(record) } }

    private func hasLedgerSubscriberLocked(_ record: String) -> Bool {
        subs.values.contains { $0.record == record && $0.events.contains(.ledgerChanged) }
    }

    // MARK: private

    private func schedulePoolTick() {
        schedule(Self.ccpoolInterval) { [weak self] in self?.poolTick() }
    }

    private func offerSessions() {
        let step = lock.withLock { sessionsGate.offer(at: now()) }
        switch step {
        case .sendNow: sendSessions()
        case .wait(let s):
            schedule(s) { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.sessionsGate.fired(at: self.now()) }
                self.sendSessions()
            }
        case .alreadyWaiting: break
        }
    }

    private func sendSessions() {
        let rows = feeds.rows()   // the newest list at send time: everything coalesced into it
        deliver(.sessionsChanged, session: nil) { holder in self.feeds.sessionsList(holder, rows: rows) }
    }

    private func sendPool() {
        let data = ExtensionFeeds.poolJSON(feeds.sources.poolStatus())
        deliver(.ccpoolChanged, session: nil) { _ in data }
    }

    private struct StateMove { let name: String; let from: String; let to: String; let reason: String? }

    private func setBaselineLocked(_ rows: [JSONValue]) {
        var states: [String: (state: String?, reason: String?)] = [:]
        var prs: [String: [JSONValue]] = [:]
        for r in rows {
            guard let name = r["name"]?.stringValue else { continue }
            states[name] = (r["state"]?.stringValue, r["state_reason"]?.stringValue)
            prs[name] = ExtensionFeeds.prs(of: r)
        }
        lastStates = states
        lastPRs = prs
    }

    /// The state moves and PR list changes since the last list, then the new baseline. No baseline: none.
    private func diffLocked(_ rows: [JSONValue]) -> ([StateMove], [(String, [JSONValue])]) {
        guard let before = lastStates else { return ([], []) }
        let prsBefore = lastPRs
        setBaselineLocked(rows)
        var moves: [StateMove] = []
        var prMoves: [(String, [JSONValue])] = []
        for (name, cur) in lastStates ?? [:] {
            if let was = before[name], was.state != cur.state {
                moves.append(StateMove(name: name, from: was.state ?? "", to: cur.state ?? "", reason: cur.reason))
            }
        }
        for (name, list) in lastPRs where (prsBefore[name] ?? []) != list { prMoves.append((name, list)) }
        for (name, list) in prsBefore where lastPRs[name] == nil && !list.isEmpty { prMoves.append((name, [])) }
        return (moves.sorted { $0.name < $1.name }, prMoves.sorted { $0.0 < $1.0 })
    }

    /// With no row subscriber left the baseline goes, so the next one starts from the list as it is then.
    private func resetIfIdleLocked() {
        let rowEvents: Set<Event> = [.sessionsState, .prsChanged]
        if !subs.values.contains(where: { !$0.events.isDisjoint(with: rowEvents) }) {
            lastStates = nil
            lastPRs = [:]
        }
        // #2670: with no sessions.history.changed subscriber left, no baseline: the next one starts from the list then
        if !subs.values.contains(where: { $0.events.contains(.sessionsHistoryChanged) }) { lastHistory = nil }
        // #2671: with no refs.changed subscriber left, no kept lists: the next one's first read of a session pushes
        if !subs.values.contains(where: { $0.events.contains(.refsChanged) }) { lastRefs = [:] }
    }

    /// Whole seconds since 1970 for `sessions.state`'s `at`; 0 for a clock that is not finite.
    static func epoch(_ t: TimeInterval) -> Int {
        guard t.isFinite, t >= 0, t < Double(Int.max) else { return 0 }
        return Int(t)
    }

    /// Sends `event` to every connection subscribed to it whose record holds the event's grant NOW (looked up at send
    /// time), whose scope covers `session` (nil: a list the data filters itself), and, for sessions.state, whose
    /// extension is under statePerSecond. `data` builds the payload per holder; nil skips that connection.
    private func deliver(_ event: Event, session: GrantSession?, rateLimited: Bool = false, record: String? = nil,
                         data: (GrantHolder) -> JSONValue?) {
        guard let grant = ExtensionXPCDispatch.grant(for: event) else { return }
        // #2663: `record`: only that record's connections (a ledger file is one record's)
        let (targets, lookup) = lock.withLock {
            (subs.filter { $0.value.events.contains(event) && (record == nil || $0.value.record == record) }
                .sorted { $0.key < $1.key }, holderOf)
        }
        for (id, sub) in targets {
            // #2622: a connection with its own lookup (a Lua extension) never falls back to the host's.
            let current: GrantHolder?
            if let own = sub.holder { current = own() } else { current = lookup?(sub.record) }
            guard let holder = current, feeds.grants.isGranted(holder, grant) else { continue }   // revoked
            if let session, !feeds.scope(holder, grant).covers(session) { continue }
            if rateLimited, !takeStateSlot(sub.record) { continue }
            guard let payload = data(holder) else { continue }
            // #2659: the seq is taken and the push queued on the connection's serial queue under one lock, so two
            // delivers racing on one connection leave in seq order. The encoding runs on that queue, not under the lock.
            let sink = sub.sink
            lock.withLock {
                guard subs[id] != nil else { return }
                subs[id]?.seq += 1
                let seq = subs[id]?.seq ?? 0
                pushRun(sub.queue) {
                    guard let bytes = try? Envelope.push(Push(event: event, seq: seq, data: payload)).encoded() else { return }
                    sink.push(bytes)
                }
            }
        }
    }

    /// One sessions.state slot of extension `record` in the last second; false when its statePerSecond are used.
    private func takeStateSlot(_ record: String) -> Bool {
        let t = now()
        return lock.withLock {
            var sent = (stateSent[record] ?? []).filter { t - $0 < 1 }
            guard sent.count < Self.statePerSecond else {
                stateSent[record] = sent
                return false
            }
            sent.append(t)
            stateSent[record] = sent
            return true
        }
    }
}
