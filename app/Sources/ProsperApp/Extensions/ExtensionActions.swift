import Foundation
import ProsperExtensionKit

// #2629: phase 3a of docs/extension-api-v2.md section 4 (Actions): `questions.answer {session, qid, text}` over the mode
// (b) connection, behind `act.answer`. Every check runs on the host at call time (section 4: "Nothing about an action is
// trusted from the client"): the arguments, the text's size, the grant's scope, the rate, then the once-per-extension
// first-use strip (section 6, ExtensionFirstUseModel), then the qid must be Open in the latest read, and only then does
// X-ray's own answer path run (XrayAnswerRoutes). Each call writes one audit line with its session; the answer's text
// is logged as its length only (section 6, Audit log). sessions.start and sessions.stop are phase 3b.

/// What an answer's run ended with (XrayAnswerRoutes.answer).
enum ExtensionAnswerResult: Sendable, Equatable {
    case delivered
    /// The question or session is not there (answered, gone, never read): `not_found`.
    case notFound(String)
    /// The session's dch cannot answer (no answer_command, too old): `unsupported`.
    case unsupported(String)
    case failed(String)
}

/// What the action handlers reach in the rest of the app; rows fake it.
protocol ExtensionActionSinks: Sendable {
    /// The scope subject of the live session named `name` (its dch group); nil: no live session has that name.
    func session(named name: String) async -> GrantSession?
    /// Whether `qid` is Open in the latest questions read of `session` (the read `questions.list` serves).
    func isOpen(session: String, qid: String) async -> Bool
    /// X-ray's answer path: `dch --xray <session> --answer <qid> - --json --notify <asker>`, `text` on stdin.
    func answer(session: String, qid: String, text: String) async -> ExtensionAnswerResult
}

/// The live sinks: the island's rows (as the feeds read them) and X-ray's answer routes.
struct LiveExtensionActionSinks: ExtensionActionSinks {
    let feeds: ExtensionFeeds

    func session(named name: String) async -> GrantSession? {
        let rows = feeds.rows()
        guard rows.contains(where: { $0["name"]?.stringValue == name }) else { return nil }
        return feeds.session(named: name, rows: rows)
    }

    func isOpen(session: String, qid: String) async -> Bool {
        await XrayAnswerRoutes.shared.isOpen(session, qid)
    }

    func answer(session: String, qid: String, text: String) async -> ExtensionAnswerResult {
        let live = Set(feeds.rows().compactMap { $0["name"]?.stringValue })
        return await XrayAnswerRoutes.shared.answer(session: session, qid: qid, text: text, live: live)
    }
}

/// Calls per extension in a sliding minute. Thread-safe.
final class ExtensionActionRate: @unchecked Sendable {
    let limit: Int
    let window: TimeInterval
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var calls: [String: [Date]] = [:]   // guarded by `lock`

    init(limit: Int, window: TimeInterval = 60, now: @escaping @Sendable () -> Date = { Date() }) {
        self.limit = max(1, limit)
        self.window = window
        self.now = now
    }

    /// Takes one call for `id`: false (nothing taken) when `limit` calls were taken in the last `window`.
    func take(_ id: String) -> Bool {
        lock.withLock {
            let t = now()
            var kept = (calls[id] ?? []).filter { t.timeIntervalSince($0) < window }
            guard kept.count < limit else {
                calls[id] = kept
                return false
            }
            kept.append(t)
            calls[id] = kept
            return true
        }
    }
}

/// #2629: the requests one mode (b) connection has in flight. The host cancels them when the connection ends (it ended
/// by itself, or the record left or changed and the host invalidated it), so a request waiting on the first-use strip
/// answers false at once instead of waiting for a person who can no longer reach that extension. Thread-safe.
final class ExtensionRequestTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]   // guarded by `lock`
    private var ended = false                            // guarded by `lock`

    /// Runs `body` as its own task, tracked until it returns. After `cancelAll` a new one starts cancelled.
    @discardableResult
    func run(_ body: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let key = UUID()
        // Made under the lock, so a body that returns at once finds its key to remove (done takes the lock too).
        return lock.withLock {
            let task = Task.detached { [weak self] in
                await body()
                self?.done(key)
            }
            if ended { task.cancel() } else { tasks[key] = task }
            return task
        }
    }

    /// The connection ended: every request in flight, and any that arrives after, is cancelled.
    func cancelAll() {
        let all: [Task<Void, Never>] = lock.withLock {
            ended = true
            defer { tasks = [:] }
            return Array(tasks.values)
        }
        for t in all { t.cancel() }
    }

    var count: Int { lock.withLock { tasks.count } }

    private func done(_ key: UUID) { _ = lock.withLock { tasks.removeValue(forKey: key) } }
}

/// The action handlers ExtensionXPCDispatch runs (questions.answer). The dispatch lets an action grant that still waits
/// for its first-use answer through to these (ExtensionXPCDispatch.selfGated); everything else is checked here.
struct ExtensionActions: Sendable {
    /// Section 4: the answer's text in UTF-8 bytes, at most X-ray's own cap (the SDK publishes the same number).
    static let maxAnswerBytes = ProsperExtensionLimits.answerTextMaxBytes
    /// Section 4: at most 10 answers a minute per extension.
    static let answersPerMinute = 10

    let grants: ExtensionGrantStore
    let audit: ExtensionAuditLog?
    let sinks: ExtensionActionSinks
    /// The first-use strip (ExtensionFirstUseModel.requestFirstUse); true: the extension may use the grant.
    let firstUse: @Sendable (GrantHolder, Grant) async -> Bool
    let answerRate: ExtensionActionRate

    init(grants: ExtensionGrantStore, audit: ExtensionAuditLog?, sinks: ExtensionActionSinks,
         firstUse: @escaping @Sendable (GrantHolder, Grant) async -> Bool,
         answerRate: ExtensionActionRate = ExtensionActionRate(limit: ExtensionActions.answersPerMinute)) {
        self.grants = grants
        self.audit = audit
        self.sinks = sinks
        self.firstUse = firstUse
        self.answerRate = answerRate
    }

    func handlers() -> [Op: ExtensionXPCDispatch.Handler] {
        let actions = self
        return [.questionsAnswer: { request, holder in await actions.answer(request, holder) }]
    }

    // MARK: questions.answer

    static let argsMessage = "questions.answer needs {session, qid, text} as strings"

    /// `questions.answer {session, qid, text}` -> `{delivered:true}` or a typed error, in this order: the arguments
    /// (failed), the text's size (too_large) and emptiness (failed), the session's scope (out_of_scope), the rate
    /// (rate_limited), the first-use strip and the grant at that moment (not_granted), the qid Open in the latest read
    /// (not_found), then X-ray's answer path. One audit line per call.
    func answer(_ request: Request, _ holder: GrantHolder) async -> Reply.Outcome {
        let op = request.op.rawValue, grant = Grant.actAnswer
        guard let session = request.args["session"]?.stringValue, !session.isEmpty,
              let qid = request.args["qid"]?.stringValue, !qid.isEmpty,
              let text = request.args["text"]?.stringValue else {
            return refuse(holder, op, session: request.args["session"]?.stringValue, .failed, Self.argsMessage)
        }
        func line(_ outcome: String, _ detail: ExtensionAuditLog.Detail) {
            audit?.append(ext: holder.id, grant: grant.rawValue, op: op, session: session, outcome: outcome, detail: detail)
        }
        func refused(_ code: ErrorCode, _ message: String) -> Reply.Outcome {
            refuse(holder, op, session: session, code, message)
        }
        guard text.utf8.count <= Self.maxAnswerBytes else {
            return refused(.tooLarge, "the answer is over \(Self.maxAnswerBytes) bytes")
        }
        guard !text.allSatisfy(\.isWhitespace) else { return refused(.failed, "the answer is empty") }
        let subject = await sinks.session(named: session) ?? GrantSession(name: session)
        let scope: GrantScope = holder.isSystem ? .all : grants.scope(holder.id, grant)
        guard scope.covers(subject) else {
            return refused(.outOfScope, "the session is outside the grant's scope")
        }
        guard answerRate.take(holder.id) else { return refused(.rateLimited, "at most \(Self.answersPerMinute) answers a minute") }
        if grants.needsFirstUse(holder, grant) {
            guard await firstUse(holder, grant) else { return refused(.notGranted, "\(grant.rawValue) is not granted") }
        }
        // The answer, a revoke or a scope change meanwhile: the grant as it is now.
        guard grants.isGranted(holder, grant, session: subject) else {
            return refused(.notGranted, "\(grant.rawValue) is not granted")
        }
        guard await sinks.isOpen(session: session, qid: qid) else {
            return refused(.notFound, "the question is not open")
        }
        // Its own task: the caller's cancel (its connection ended) never stops a dch write half way.
        let sinks = self.sinks
        let result = await Task { await sinks.answer(session: session, qid: qid, text: text) }.value
        switch result {
        case .delivered:
            line("ok", .text(text))
            return .success(.object(["delivered": .bool(true)]))
        case .notFound(let m):
            line("failed", .reason(m))
            return .failure(ReplyError(code: .notFound, message: m))
        case .unsupported(let m):
            line("failed", .reason(m))
            return .failure(ReplyError(code: .unsupported, message: m))
        case .failed(let m):
            line("failed", .reason(m))
            return .failure(ReplyError(code: .failed, message: m))
        }
    }

    /// A refusal before anything ran: its audit line ("refused", the code as the reason) and the error.
    private func refuse(_ holder: GrantHolder, _ op: String, session: String?, _ code: ErrorCode,
                        _ message: String) -> Reply.Outcome {
        audit?.append(ext: holder.id, grant: Grant.actAnswer.rawValue, op: op, session: session, outcome: "refused",
                      detail: .reason(code.rawValue))
        return .failure(ReplyError(code: code, message: message))
    }
}
