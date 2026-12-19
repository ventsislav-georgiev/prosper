import ProsperExtensions
import Foundation
import ProsperDCH
import ProsperExtensionKit
import ProsperTerminal

// #2671 (Atrium port GAP-6): sessions.read {name, recent}, one plain-text read of a live session's last lines, so an
// extension that wants a session's scrollback once does not hold a terminal.attach stream open. Behind terminal.read
// (the dispatch checks the grant) and its per-session scope (here). The read is the bounded dch child Prosper already
// runs for ctl sessions.screen (ControlSessionsRead.boundedRead: `dch --read <name>` in the session's socket dir, the
// island's timeout, an output cap, a cancel SIGTERMs it), with `--recent N` added; never a real dch under XCTest.

/// sessions.read: the arguments, a live session of this Mac with that name, its terminal.read scope, then one read off
/// main, cut to at most maxBytes from the start (the newest lines kept). Every refusal writes one audit line.
struct ExtensionSessionRead: Sendable {
    /// One read of `key`'s last `recent` lines (1...500); nil: dch did not answer (timed out, over the cap, never ran).
    typealias Read = @Sendable (_ key: AgentSessionKey, _ recent: Int) async -> Data?

    static let maxBytes = 64 << 10
    static let recentRange = 1...500
    /// What dch may write before the read is cut off (500 lines of a wide terminal fit; the reply is cut to maxBytes).
    static let readOutputLimit = 1 << 20
    static let argsMessage = "sessions.read needs {name, recent}: name a session name, recent a whole number (clamped to 1...500)"
    static let noLiveSession = "no live session of this Mac has that name"
    static let unreadMessage = "dch did not answer the read"
    static let busyMessage = "one sessions.read at a time per extension: the previous read has not returned yet"

    /// The extensions with a read in flight, shared by every call of the one ExtensionSessionRead the host builds.
    final class InFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var holders: Set<String> = []
        /// Takes `id`'s slot; false when it already holds one.
        func take(_ id: String) -> Bool { lock.withLock { holders.insert(id).inserted } }
        func release(_ id: String) { _ = lock.withLock { holders.remove(id) } }
    }

    static let liveRead: Read = { key, recent in
        await ControlSessionsRead.boundedRead(key, extra: ["--recent", String(recent)], outputLimit: ExtensionSessionRead.readOutputLimit)
    }

    let grants: ExtensionGrantStore
    let audit: ExtensionAuditLog?
    let sessions: ExtensionTerminalSessions
    let read: Read
    let inFlight = InFlight()

    init(grants: ExtensionGrantStore, audit: ExtensionAuditLog?, sessions: ExtensionTerminalSessions,
         read: @escaping Read = ExtensionSessionRead.liveRead) {
        self.grants = grants
        self.audit = audit
        self.sessions = sessions
        self.read = read
    }

    /// The dispatch's handler.
    func handlers() -> [Op: ExtensionXPCDispatch.Handler] {
        let reads = self
        return [.sessionsRead: { request, holder in await reads.serve(request, holder) }]
    }

    /// `recent` clamped to recentRange; nil when it is not a whole JSON number.
    static func recent(_ v: JSONValue?) -> Int? {
        guard let n = v?.intValue else { return nil }
        return min(max(n, recentRange.lowerBound), recentRange.upperBound)
    }

    /// `sessions.read {name, recent}` -> `{name, text, truncated}` or a typed error, in this order: the arguments
    /// (failed), a live session of this Mac named exactly `name` (not_found: none, two in different socket dirs, or a
    /// remote one), its terminal.read scope (out_of_scope), this extension's one read in flight (rate_limited: a read of
    /// its own has not returned; the slot is taken only here and released on every exit of the read), then the read (failed when dch did not answer; not a
    /// refusal, no audit line).
    func serve(_ request: Request, _ holder: GrantHolder) async -> Reply.Outcome {
        let op = request.op.rawValue
        guard let name = request.args["name"]?.stringValue, !name.isEmpty, let recent = Self.recent(request.args["recent"]) else {
            return refuse(holder, op, session: request.args["name"]?.stringValue, .failed, Self.argsMessage)
        }
        guard let target = await sessions.session(named: name), AgentTerminalSpawn.remoteHost(target.key) == nil else {
            return refuse(holder, op, session: name, .notFound, Self.noLiveSession)
        }
        let scope: GrantScope = holder.isSystem ? .all : grants.scope(holder.id, .terminalRead)
        guard scope.covers(target.subject) else {
            return refuse(holder, op, session: name, .outOfScope, "the session is outside the grant's scope")
        }
        guard inFlight.take(holder.id) else {
            return refuse(holder, op, session: name, .rateLimited, Self.busyMessage)
        }
        defer { inFlight.release(holder.id) }
        guard let data = await read(target.key, recent) else {
            return .failure(ReplyError(code: .failed, message: Self.unreadMessage))
        }
        let (text, truncated) = Self.tail(data)
        return .success(.object(["name": .string(name), "text": .string(text), "truncated": .bool(truncated)]))
    }

    /// The last `limit` bytes of `data` as text, started on a UTF-8 lead byte (a character cut by the byte cut is left
    /// out whole), and whether anything was cut.
    static func tail(_ data: Data, limit: Int = maxBytes) -> (text: String, truncated: Bool) {
        guard data.count > limit else { return (String(decoding: data, as: UTF8.self), false) }
        var start = data.endIndex - limit
        while start < data.endIndex, data[start] & 0xC0 == 0x80 { start += 1 }
        return (String(decoding: data[start...], as: UTF8.self), true)
    }

    private func refuse(_ holder: GrantHolder, _ op: String, session: String?, _ code: ErrorCode,
                        _ message: String) -> Reply.Outcome {
        audit?.append(ext: holder.id, grant: Grant.terminalRead.rawValue, op: op, session: session, outcome: "refused",
                      detail: .reason(code.rawValue))
        return .failure(ReplyError(code: code, message: message))
    }
}
