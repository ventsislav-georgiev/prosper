import ProsperExtensions
import Foundation
import ProsperControl
import ProsperEngineKernel
import ProsperExtensionKit

// #2629: phase 3a of docs/extension-api-v2.md section 4 (Actions): `questions.answer {session, qid, text}` over the mode
// (b) connection, behind `act.answer`. Every check runs on the host at call time (section 4: "Nothing about an action is
// trusted from the client"): the arguments, the text's size, the grant's scope, the rate, then the once-per-extension
// first-use strip (section 6, ExtensionFirstUseModel), then the qid must be Open in the latest read, and only then does
// X-ray's own answer path run (XrayAnswerRoutes). Each call writes one audit line with its session; the answer's text
// is logged as its length only (section 6, Audit log).
// #2629 3b: `sessions.start {name, cwd, harness, group?, host?}` behind `act.sessions.start` (the path `ctl sessions.new`
// takes, ControlSessions.new) and `sessions.stop {name}` behind `act.sessions.stop` (one named session, the island's
// single-session stop through ControlSessions.run(.stop)). Same order as questions.answer: arguments, scope, rate, the
// first-use strip, the grant at that moment, then the effect in its own task; one audit line per call.
// #2670: `sessions.revive {name}` behind `act.sessions.start` (a revive is a start: the same grant, first-use answer and
// 6/min bucket): an ended session of this host (in the island's History, not live) through the History row's Resume.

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
    /// #2629 3b: `ctl sessions.new`'s path (ControlSessions.new) with `agent` = `harness`; `cwd` already checked.
    func start(name: String, cwd: String, harness: String, group: String?, host: String?) async -> ExtensionSessionResult
    /// #2629 3b: the island's stop of the one live session named exactly `name` (never all).
    func stop(name: String) async -> ExtensionSessionResult
    /// #2670: the scope subject of the ended session of this host named `name` (in the island's History read, not
    /// live now); nil: no such ended session (unknown, live, or another Mac's).
    func ended(named name: String) async -> GrantSession?
    /// #2670: the island's Resume of that ended session (`dch --revive`, the History row's click through
    /// `ctl sessions.resume`'s path); `.done` carries the name it revived as.
    func revive(name: String) async -> ExtensionSessionResult
}

/// #2629 3b: what a start or a stop ended with.
enum ExtensionSessionResult: Sendable, Equatable {
    /// Done; the session's name (a start: the name it started under).
    case done(String)
    /// No live session has that name (a stop): `not_found`.
    case notFound(String)
    case failed(String)
}

/// The live sinks: the island's rows (as the feeds read them) and X-ray's answer routes.
struct LiveExtensionActionSinks: ExtensionActionSinks {
    let feeds: ExtensionFeeds
    /// Whether `qid` is Open in the store questions.list serves (X-ray's reads and ExtensionQuestionsWatch's).
    var openIn: @Sendable (String, String) async -> Bool = { s, q in await XrayAnswerRoutes.shared.isOpen(s, q) }
    /// #2669: one read of a live session now (ExtensionQuestionsWatch.refresh); false: none ran.
    var refresh: @Sendable (String) async -> Bool = { await ExtensionQuestionsWatch.shared.refresh($0) }

    func session(named name: String) async -> GrantSession? {
        let rows = feeds.rows()
        guard rows.contains(where: { $0["name"]?.stringValue == name }) else { return nil }
        return feeds.session(named: name, rows: rows)
    }

    /// #2669: Open in the last read; else one read of the live session now (no read of it yet, or its qids moved at
    /// the same row count), then Open in that read.
    func isOpen(session: String, qid: String) async -> Bool {
        if await openIn(session, qid) { return true }
        guard await refresh(session) else { return false }
        return await openIn(session, qid)
    }

    func answer(session: String, qid: String, text: String) async -> ExtensionAnswerResult {
        let live = Set(feeds.rows().compactMap { $0["name"]?.stringValue })
        return await XrayAnswerRoutes.shared.answer(session: session, qid: qid, text: text, live: live)
    }

    /// The `ctl sessions.new` path: the New session form filled and started (ControlSessions.new); no notice is shown.
    func start(name: String, cwd: String, harness: String, group: String?, host: String?) async -> ExtensionSessionResult {
        await MainActor.run {
            var args: [String: ControlJSON] = ["agent": .string(harness), "name": .string(name), "cwd": .string(cwd)]
            if let host { args["host"] = .string(host) }
            do {
                let change = try ControlSessions.new(args, group: group)
                if case .string(let started) = change.result { return .done(started) }
                return .done(name)
            } catch let e as ControlError {
                return .failed(e.message)
            } catch {
                return .failed("the session did not start")
            }
        }
    }

    /// The island's stop for one session (ControlSessions.run(.stop): the menu's gate, then the window model's
    /// stopSession or AgentIslandController.stop, which stop that one name). Only an exact live name: never a title, never all.
    func stop(name: String) async -> ExtensionSessionResult {
        await MainActor.run {
            guard let st = try? ControlSessions.store() else { return .failed(ControlSessions.islandOff) }
            guard st.sessions.contains(where: { $0.name == name }) else { return .notFound("no live session has that name") }
            do {
                _ = try ControlSessions.run(.stop, ["name": .string(name)])
                return .done(name)
            } catch let e as ControlError {
                return .failed(e.message)
            } catch {
                return .failed("the session did not stop")
            }
        }
    }

    /// #2670: an ended session of this host by its sessions.history row (the island's last History read, live names out).
    func ended(named name: String) async -> GrantSession? { feeds.endedSession(named: name) }

    /// #2670: the History row's Resume through `ctl sessions.resume`'s path (ControlSessions.resume: the History menu's
    /// gate, then the island controller's resume, `dch --revive`). The record is this Mac's newest of that name, looked
    /// up again on main: one that went live (or left the History) meanwhile is not_found, never a second session.
    func revive(name: String) async -> ExtensionSessionResult {
        await MainActor.run {
            guard let st = try? ControlSessions.store() else { return .failed(ControlSessions.islandOff) }
            guard !st.sessions.contains(where: { $0.name == name }),
                  let r = AgentIsland.newestPerName(st.history).first(where: { $0.name == name && !AgentWindowModel.isRemote($0) }) else {
                return .notFound("no ended session of this Mac has that name")
            }
            do {
                let change = try ControlSessions.resume(["id": .string(ControlSessions.recordID(r))])
                if case .string(let revived) = change.result { return .done(revived) }
                return .done(name)
            } catch let e as ControlError {
                return .failed(e.message)
            } catch {
                return .failed("the session did not resume")
            }
        }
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

/// The action handlers ExtensionXPCDispatch runs (questions.answer, sessions.start, sessions.stop). The dispatch lets an
/// action grant that still waits for its first-use answer through to these (ExtensionXPCDispatch.selfGated); everything
/// else is checked here.
struct ExtensionActions: Sendable {
    /// Section 4: the answer's text in UTF-8 bytes, at most X-ray's own cap (the SDK publishes the same number).
    static let maxAnswerBytes = ProsperExtensionLimits.answerTextMaxBytes
    /// Section 4: at most 10 answers a minute per extension.
    static let answersPerMinute = 10
    /// #2629 3b, section 4: at most 6 starts and 6 stops a minute per extension (the SDK publishes the same numbers).
    static let startsPerMinute = ProsperExtensionLimits.sessionsStartMaxPerMinute
    static let stopsPerMinute = ProsperExtensionLimits.sessionsStopMaxPerMinute
    /// #2629 3b: what sessions.start runs: `ctl sessions.new`'s agents, nothing free-form (section 4: an argv would be
    /// the System Access tier under another name).
    static let harnesses = Set(ControlSessions.agents)
    /// #2629 (QA q1672 n1): the audit reason of a first use nobody answered before the strip's deadline.
    static let firstUseTimeoutReason = "first_use_timeout"

    let grants: ExtensionGrantStore
    let audit: ExtensionAuditLog?
    let sinks: ExtensionActionSinks
    /// The first-use strip (ExtensionFirstUseModel.requestFirstUse); true: the extension may use the grant.
    let firstUse: @Sendable (GrantHolder, Grant) async -> Bool
    let answerRate: ExtensionActionRate
    let startRate: ExtensionActionRate
    let stopRate: ExtensionActionRate

    init(grants: ExtensionGrantStore, audit: ExtensionAuditLog?, sinks: ExtensionActionSinks,
         firstUse: @escaping @Sendable (GrantHolder, Grant) async -> Bool,
         answerRate: ExtensionActionRate = ExtensionActionRate(limit: ExtensionActions.answersPerMinute),
         startRate: ExtensionActionRate = ExtensionActionRate(limit: ExtensionActions.startsPerMinute),
         stopRate: ExtensionActionRate = ExtensionActionRate(limit: ExtensionActions.stopsPerMinute)) {
        self.grants = grants
        self.audit = audit
        self.sinks = sinks
        self.firstUse = firstUse
        self.answerRate = answerRate
        self.startRate = startRate
        self.stopRate = stopRate
    }

    func handlers() -> [Op: ExtensionXPCDispatch.Handler] {
        let actions = self
        return [
            .questionsAnswer: { request, holder in await actions.answer(request, holder) },
            .sessionsStart: { request, holder in await actions.start(request, holder) },
            .sessionsStop: { request, holder in await actions.stop(request, holder) },
            .sessionsRevive: { request, holder in await actions.revive(request, holder) },   // #2670
        ]
    }

    /// The first-use strip while `grant` still waits for its answer, then the grant as it is now (the answer, a revoke
    /// or a scope change meanwhile) for `subject`. nil: go on; else the not_granted message and the audit reason
    /// (first_use_timeout when the strip gave up with no answer stored and the caller is still here).
    private func gate(_ holder: GrantHolder, _ grant: Grant, _ subject: GrantSession) async -> (message: String, reason: String)? {
        let refused = (message: "\(grant.rawValue) is not granted", reason: ErrorCode.notGranted.rawValue)
        if grants.needsFirstUse(holder, grant) {
            guard await firstUse(holder, grant) else {
                guard grants.needsFirstUse(holder, grant), !Task.isCancelled else { return refused }
                return (message: "\(grant.rawValue) is not granted: nobody answered the first-use question in time",
                        reason: Self.firstUseTimeoutReason)
            }
        }
        guard grants.isGranted(holder, grant, session: subject) else { return refused }
        return nil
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
            return refuse(holder, grant, op, session: request.args["session"]?.stringValue, .failed, Self.argsMessage)
        }
        func line(_ outcome: String, _ detail: ExtensionAuditLog.Detail) {
            audit?.append(ext: holder.id, grant: grant.rawValue, op: op, session: session, outcome: outcome, detail: detail)
        }
        func refused(_ code: ErrorCode, _ message: String, reason: String? = nil) -> Reply.Outcome {
            refuse(holder, grant, op, session: session, code, message, reason: reason)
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
        if let no = await gate(holder, grant, subject) { return refused(.notGranted, no.message, reason: no.reason) }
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

    // MARK: sessions.start (#2629 3b)

    static let startArgsMessage = "sessions.start needs {name, cwd, harness} as strings, group and host strings when given"
    static let harnessMessage = "harness is claude, codex or shell"
    /// One message for a missing, non-folder or secret cwd: a secret path is refused exactly like a missing one
    /// (SecretPaths' rule), so the reply never says that it exists.
    static let folderMessage = "cwd is not an existing folder"

    /// An optional string argument: absent or null is nil; a non-empty string is itself; anything else is `.none`.
    private static func optional(_ v: JSONValue?) -> String?? {
        guard let v, v != .null else { return .some(nil) }
        guard let s = v.stringValue, !s.isEmpty else { return .none }
        return .some(s)
    }

    /// The folder a start may run in, resolved: an absolute path with no unseen scalar that is an existing directory
    /// and not a secret path (SecretPaths.denies, the host's one deny-list, judged on the resolved file). nil: refused.
    /// The resolved path is what starts, so the folder checked is the folder used.
    static func startFolder(_ cwd: String) -> String? {
        guard cwd.hasPrefix("/"), !cwd.unicodeScalars.contains(where: OutsideText.isUnseen) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else { return nil }
        guard !SecretPaths.denies(cwd), let real = SecretPaths.resolve(cwd) else { return nil }
        return real
    }

    /// `sessions.start {name, cwd, harness, group?, host?}` -> `{name}` or a typed error, in this order: the arguments
    /// and the harness (failed), the folder (failed), the new session's scope (out_of_scope: a group scope needs a
    /// group it names), the rate (rate_limited), the first-use strip and the grant at that moment (not_granted), then
    /// `ctl sessions.new`'s path. One audit line per call.
    func start(_ request: Request, _ holder: GrantHolder) async -> Reply.Outcome {
        let op = request.op.rawValue, grant = Grant.actSessionsStart, a = request.args
        guard let name = a["name"]?.stringValue, !name.isEmpty,
              let cwd = a["cwd"]?.stringValue, !cwd.isEmpty,
              let harness = a["harness"]?.stringValue,
              case .some(let group) = Self.optional(a["group"]),
              case .some(let host) = Self.optional(a["host"]) else {
            return refuse(holder, grant, op, session: a["name"]?.stringValue, .failed, Self.startArgsMessage)
        }
        func refused(_ code: ErrorCode, _ message: String, reason: String? = nil) -> Reply.Outcome {
            refuse(holder, grant, op, session: name, code, message, reason: reason)
        }
        guard Self.harnesses.contains(harness) else { return refused(.failed, Self.harnessMessage) }
        guard let folder = Self.startFolder(cwd) else { return refused(.failed, Self.folderMessage) }
        let subject = GrantSession(name: name, groups: group.map { [$0] } ?? [])
        let scope: GrantScope = holder.isSystem ? .all : grants.scope(holder.id, grant)
        guard scope.covers(subject) else {
            return refused(.outOfScope, "the new session is outside the grant's scope")
        }
        guard startRate.take(holder.id) else { return refused(.rateLimited, "at most \(Self.startsPerMinute) starts a minute") }
        if let no = await gate(holder, grant, subject) { return refused(.notGranted, no.message, reason: no.reason) }
        // Its own task: the caller's cancel (its connection ended) never stops a start half way.
        let sinks = self.sinks
        let result = await Task { await sinks.start(name: name, cwd: folder, harness: harness, group: group, host: host) }.value
        return finish(holder, grant, op, session: name, result) { .object(["name": .string($0)]) }
    }

    // MARK: sessions.stop (#2629 3b)

    static let stopArgsMessage = "sessions.stop needs {name} as a string"

    /// `sessions.stop {name}` -> `{stopped:true}` or a typed error, in this order: the argument (failed), a live session
    /// of that name (not_found), its scope (out_of_scope), the rate (rate_limited), the first-use strip and the grant at
    /// that moment (not_granted), then the island's stop of that one session. Named only: there is no "all".
    func stop(_ request: Request, _ holder: GrantHolder) async -> Reply.Outcome {
        let op = request.op.rawValue, grant = Grant.actSessionsStop
        guard let name = request.args["name"]?.stringValue, !name.isEmpty else {
            return refuse(holder, grant, op, session: request.args["name"]?.stringValue, .failed, Self.stopArgsMessage)
        }
        func refused(_ code: ErrorCode, _ message: String, reason: String? = nil) -> Reply.Outcome {
            refuse(holder, grant, op, session: name, code, message, reason: reason)
        }
        guard let subject = await sinks.session(named: name) else {
            return refused(.notFound, "no live session has that name")
        }
        let scope: GrantScope = holder.isSystem ? .all : grants.scope(holder.id, grant)
        guard scope.covers(subject) else {
            return refused(.outOfScope, "the session is outside the grant's scope")
        }
        guard stopRate.take(holder.id) else { return refused(.rateLimited, "at most \(Self.stopsPerMinute) stops a minute") }
        if let no = await gate(holder, grant, subject) { return refused(.notGranted, no.message, reason: no.reason) }
        let sinks = self.sinks
        let result = await Task { await sinks.stop(name: name) }.value
        return finish(holder, grant, op, session: name, result) { _ in .object(["stopped": .bool(true)]) }
    }

    // MARK: sessions.revive (#2670)

    static let reviveArgsMessage = "sessions.revive needs {name} as a string"

    /// `sessions.revive {name}` -> `{name}` (the name it revived as) or a typed error, in this order: the argument
    /// (failed), an ended session of this host with that name, in the island's History and not live now (not_found),
    /// its scope (out_of_scope), the rate (rate_limited: sessions.start's bucket, a revive is a start), the first-use
    /// strip and the grant at that moment (not_granted: act.sessions.start's, so a grant answered for a start asks
    /// nothing more), then the island's Resume. One audit line per call.
    func revive(_ request: Request, _ holder: GrantHolder) async -> Reply.Outcome {
        let op = request.op.rawValue, grant = Grant.actSessionsStart
        guard let name = request.args["name"]?.stringValue, !name.isEmpty else {
            return refuse(holder, grant, op, session: request.args["name"]?.stringValue, .failed, Self.reviveArgsMessage)
        }
        func refused(_ code: ErrorCode, _ message: String, reason: String? = nil) -> Reply.Outcome {
            refuse(holder, grant, op, session: name, code, message, reason: reason)
        }
        guard let subject = await sinks.ended(named: name) else {
            return refused(.notFound, "no ended session of this Mac has that name")
        }
        let scope: GrantScope = holder.isSystem ? .all : grants.scope(holder.id, grant)
        guard scope.covers(subject) else {
            return refused(.outOfScope, "the session is outside the grant's scope")
        }
        guard self.startRate.take(holder.id) else {   // sessions.start's own bucket
            return refused(.rateLimited, "at most \(Self.startsPerMinute) starts and revives a minute")
        }
        if let no = await gate(holder, grant, subject) { return refused(.notGranted, no.message, reason: no.reason) }
        // Its own task: the caller's cancel (its connection ended) never stops a revive half way.
        let sinks = self.sinks
        let result = await Task { await sinks.revive(name: name) }.value
        return finish(holder, grant, op, session: name, result) { .object(["name": .string($0)]) }
    }

    /// A start's or a stop's one line after it ran ("ok", or "failed" with the reason) and its reply.
    private func finish(_ holder: GrantHolder, _ grant: Grant, _ op: String, session: String,
                        _ result: ExtensionSessionResult, _ value: (String) -> JSONValue) -> Reply.Outcome {
        func line(_ outcome: String, _ detail: ExtensionAuditLog.Detail? = nil) {
            audit?.append(ext: holder.id, grant: grant.rawValue, op: op, session: session, outcome: outcome, detail: detail)
        }
        switch result {
        case .done(let name):
            line("ok")
            return .success(value(name))
        case .notFound(let m):
            line("failed", .reason(m))
            return .failure(ReplyError(code: .notFound, message: m))
        case .failed(let m):
            line("failed", .reason(m))
            return .failure(ReplyError(code: .failed, message: m))
        }
    }

    /// A refusal before anything ran: its audit line ("refused", the code, or `reason` when given, as the reason) and
    /// the error.
    private func refuse(_ holder: GrantHolder, _ grant: Grant, _ op: String, session: String?, _ code: ErrorCode,
                        _ message: String, reason: String? = nil) -> Reply.Outcome {
        audit?.append(ext: holder.id, grant: grant.rawValue, op: op, session: session, outcome: "refused",
                      detail: .reason(reason ?? code.rawValue))
        return .failure(ReplyError(code: code, message: message))
    }
}
