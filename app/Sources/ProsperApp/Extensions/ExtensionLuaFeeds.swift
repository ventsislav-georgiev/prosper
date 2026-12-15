import Foundation
import os
import ProsperExtensionKit

// #2622: phase 2c of docs/extension-api-v2.md (section 4 "In Lua", section 8): the v2 feeds for Lua extensions. The
// pulls are host.feed.sessions(), host.feed.questions{session?}, host.feed.prs{session?} and host.feed.ccpool(); the
// pushes are `[[contributes.events]]` handlers named after the native events. Both go through what the mode (b) host
// uses: ExtensionFeeds' functions (scope, strip, limits) for the pulls, and ExtensionFeedHub for the pushes, with this
// extension's GrantHolder. The hub's grant and scope checks at send time apply to a Lua sink as to an XPC one.

/// One Lua extension's push sink on the hub: the push envelope's event and its data, as JSON text, go to the
/// extension's `[[contributes.events]]` dispatch (`deliver`: its ExtensionLuaFeedLane's send, #2660, which hands each
/// push in order to the registry's dispatch, which runs each handler on the extension's Lua lane).
final class ExtensionLuaFeedSink: ExtensionPushSink, @unchecked Sendable {
    let extensionID: String
    private let deliver: ExtensionLuaFeeds.Deliver

    init(extensionID: String, deliver: @escaping ExtensionLuaFeeds.Deliver) {
        self.extensionID = extensionID
        self.deliver = deliver
    }

    /// Bytes that are not a push envelope are dropped (the hub sends only pushes).
    func push(_ envelope: Data) {
        guard case .push(let p)? = try? Envelope.decode(envelope), let json = ExtensionLuaFeeds.text(p.data) else { return }
        deliver(extensionID, p.event.rawValue, json)
    }
}

/// #2660: one Lua extension's ordered path from its hub connection into Lua. `send` (the sink's deliver, called on the
/// connection's serial queue) yields to one stream in the order the hub sent; one task awaits `handler` for each push
/// before it takes the next, so a later sessions.changed never reaches the panel before an earlier one. `close` (the
/// connection dropped) finishes the stream: what was sent before is still handed on, in order, then the task ends; a
/// send after it is dropped.
///
/// #2660 (QA q1675 n3): the stream keeps at most `bufferLimit` pushes waiting for the handler (sessions.state has no
/// rate of its own); past it the oldest waiting push is dropped, so a slow handler sees the newest state, in order.
/// A drop writes at most one os log line per lane (one extension's connection) per `dropLogInterval`, carrying how
/// many were dropped since the last one; no audit line.
final class ExtensionLuaFeedLane: @unchecked Sendable {
    static let bufferLimit = 256
    static let dropLogInterval: TimeInterval = 60
    private static let logger = Logger(subsystem: "com.prosper.app", category: "extension")
    /// The app's drop line (rows pass a recorder).
    static let logDrops: @Sendable (_ extensionID: String, _ dropped: Int) -> Void = { id, n in
        ExtensionLuaFeedLane.logger.notice("lua feed lane \(id, privacy: .public): \(n) push(es) dropped, handler behind")
    }

    private let extensionID: String
    private let continuation: AsyncStream<(event: String, json: String)>.Continuation
    private let now: @Sendable () -> Date
    private let dropLog: @Sendable (_ extensionID: String, _ dropped: Int) -> Void
    private let lock = NSLock()
    private var droppedSinceLog = 0   // guarded by `lock`
    private var lastDropLog: Date?    // guarded by `lock`

    init(extensionID: String, handler: @escaping ExtensionLuaFeeds.Handler,
         now: @escaping @Sendable () -> Date = { Date() },
         dropLog: @escaping @Sendable (_ extensionID: String, _ dropped: Int) -> Void = ExtensionLuaFeedLane.logDrops) {
        let (stream, continuation) = AsyncStream<(event: String, json: String)>
            .makeStream(bufferingPolicy: .bufferingNewest(ExtensionLuaFeedLane.bufferLimit))
        self.extensionID = extensionID
        self.continuation = continuation
        self.now = now
        self.dropLog = dropLog
        Task {
            for await push in stream { await handler(extensionID, push.event, push.json) }
        }
    }

    func send(_ event: String, _ json: String) {
        guard case .dropped = continuation.yield((event, json)) else { return }
        noteDrop()
    }

    func close() { continuation.finish() }

    /// One push dropped: counted; logged when this lane's last drop line is `dropLogInterval` old (or there is none,
    /// or the clock went back), with the count since that line.
    private func noteDrop() {
        let t = now()
        let n: Int? = lock.withLock {
            if droppedSinceLog < Int.max { droppedSinceLog += 1 }
            if let last = lastDropLog, t >= last, t.timeIntervalSince(last) < Self.dropLogInterval { return nil }
            lastDropLog = t
            defer { droppedSinceLog = 0 }
            return droppedSinceLog
        }
        if let n { dropLog(extensionID, n) }
    }
}

/// The Lua side of the feeds: which live Lua extensions hold which GrantHolder (the registry's records, set by
/// `reconcile` on every route rebuild: discover, enable, disable, trust, untrust, uninstall), their hub connections,
/// and the host.feed.* calls. Thread-safe: calls come from the main VM and the async lane, pushes from the hub's queues.
final class ExtensionLuaFeeds: @unchecked Sendable {
    /// (extension id, event name, payload as JSON text).
    typealias Deliver = @Sendable (_ extensionID: String, _ event: String, _ payloadJSON: String) -> Void
    /// #2660: the registry's handler of one push (its `[[contributes.events]]` dispatch), awaited one push at a time.
    typealias Handler = @Sendable (_ extensionID: String, _ event: String, _ payloadJSON: String) async -> Void

    /// The events a Lua extension may name in `[[contributes.events]]` to get the feed pushes.
    static let events: [Event] = [.sessionsChanged, .sessionsState, .questionsChanged, .prsChanged, .ccpoolChanged]
    /// The ops host.feed.* calls (the four pulls of section 4 this phase serves).
    static let ops: [Op] = [.sessionsList, .questionsList, .prsList, .ccpoolStatus]
    /// The error codes Lua sees as `nil, code` (section 4's wire codes).
    static let notGranted = ErrorCode.notGranted.rawValue
    static let failed = ErrorCode.failed.rawValue

    /// The app's: the mode (b) host's hub, so a Lua extension and a native one share one set of sources, gates and
    /// grant checks. nil under XCTest (rows build their own on fake sources and a scratch grant store), so the app's
    /// audit log is never written by a row (#2660).
    static let app: ExtensionLuaFeeds? = NSClassFromString("XCTestCase") == nil
        ? ExtensionXPCHost.shared.hub.map { ExtensionLuaFeeds(hub: $0, audit: .shared) } : nil

    let hub: ExtensionFeedHub
    var feeds: ExtensionFeeds { hub.feeds }
    /// #2660: where a refused host.feed.* call writes its "refused" line; nil: none (rows that do not read it).
    let audit: ExtensionAuditLog?

    /// One live Lua extension: its holder and the feed events its manifest subscribes to.
    struct Entry: Equatable {
        let holder: GrantHolder
        let events: Set<Event>
    }

    private let lock = NSLock()
    private var holders: [String: GrantHolder] = [:]                          // guarded by `lock`
    private var connections: [String: (id: UInt64, events: Set<Event>, lane: ExtensionLuaFeedLane)] = [:] // `lock`

    init(hub: ExtensionFeedHub, audit: ExtensionAuditLog? = nil) {
        self.hub = hub
        self.audit = audit
    }

    /// The holder of live extension `id` now; nil when it is not live (off, untrusted, uninstalled).
    func holder(_ id: String) -> GrantHolder? { lock.withLock { holders[id] } }

    /// The hub connection of extension `id`; nil when it has none.
    func connection(_ id: String) -> UInt64? { lock.withLock { connections[id]?.id } }

    /// The feed events `subs` names, in the order of `events`.
    static func feedEvents(_ subs: [EventSubscription]) -> Set<Event> {
        Set(events.filter { e in subs.contains { $0.event == e.rawValue } })
    }

    /// The live Lua extensions now. One that left (or no longer names a feed event) loses its connection; one that
    /// came (or names other events now) gets a new one, subscribed to its events. The holders are replaced whole, so
    /// a call or a push for an extension that left reads none. Each connection's pushes reach `deliver` through its
    /// own lane, in the order the hub sent them, one awaited at a time (#2660); a dropped connection's lane is closed.
    /// Called on main by the registry.
    func reconcile(_ entries: [Entry], deliver: @escaping Handler) {
        var wanted: [String: Entry] = [:]
        for e in entries where wanted[e.holder.id] == nil { wanted[e.holder.id] = e }
        let (drop, add): ([(id: UInt64, lane: ExtensionLuaFeedLane)], [Entry]) = lock.withLock {
            holders = wanted.mapValues(\.holder)
            var drop: [(id: UInt64, lane: ExtensionLuaFeedLane)] = []
            for (id, c) in connections where wanted[id]?.events != c.events {
                drop.append((c.id, c.lane))
                connections[id] = nil
            }
            let add = wanted.values.filter { !$0.events.isEmpty && connections[$0.holder.id] == nil }
            return (drop.sorted { $0.id < $1.id }, add.sorted { $0.holder.id < $1.holder.id })
        }
        for c in drop {
            hub.unregister(c.id)
            c.lane.close()
        }
        for e in add {
            let id = e.holder.id
            let lane = ExtensionLuaFeedLane(extensionID: id, handler: deliver)
            let sink = ExtensionLuaFeedSink(extensionID: id, deliver: { _, event, json in lane.send(event, json) })
            let conn = hub.register(record: id, sink: sink, holder: { [weak self] in self?.holder(id) })
            let names = Self.events.filter { e.events.contains($0) }.map { JSONValue.string($0.rawValue) }
            _ = hub.subscribe(Request(id: "lua", op: .subscribe, args: .object(["events": .array(names)])), connection: conn)
            lock.withLock { connections[id] = (conn, e.events, lane) }
        }
    }

    /// One host.feed.* call of extension `extensionID`: the result as JSON text, or the error code Lua gets as
    /// `nil, code` (not_granted: not live or the grant is not held; out_of_scope: the named session is outside the
    /// grant's scope; unsupported: an op host.feed does not serve). #2660: a not_granted for a grant the live
    /// extension does not hold, and an out_of_scope, write one "refused" audit line (ext, grant, op, session, the code
    /// as the reason), as ExtensionActions does for its refusals; a call that is answered writes none (feed reads are
    /// not audited, as in the XPC dispatch), nor does one from an extension that is not live (no holder: the XPC
    /// dispatch writes none for a peer without one either).
    func call(extensionID: String, op name: String, session: String?) -> (json: String?, error: String?) {
        let op = Op(rawValue: name)
        guard Self.ops.contains(op) else { return (nil, ErrorCode.unsupported.rawValue) }
        let request = Request(id: "lua", op: op, args: .object(session.map { ["session": JSONValue.string($0)] } ?? [:]))
        guard let holder = holder(extensionID),
              case .success(let grants) = ExtensionXPCDispatch.requiredGrants(request) else {
            return (nil, ErrorCode.notGranted.rawValue)
        }
        func refused(_ grant: Grant?, _ code: String) -> (json: String?, error: String?) {
            audit?.append(ext: holder.id, grant: (grant ?? grants.first)?.rawValue ?? "", op: op.rawValue,
                          session: session, outcome: "refused", detail: .reason(code))
            return (nil, code)
        }
        if let missing = grants.first(where: { !feeds.grants.isGranted(holder, $0) }) {
            return refused(missing, ErrorCode.notGranted.rawValue)
        }
        let outcome: Reply.Outcome
        switch op {
        case .sessionsList: outcome = .success(feeds.sessionsList(holder))
        case .questionsList: outcome = feeds.questionsList(request, holder)
        case .prsList: outcome = feeds.prsList(request, holder)
        default: outcome = .success(feeds.ccpoolStatus())
        }
        switch outcome {
        case .success(let v):
            guard let json = Self.text(v) else { return (nil, ErrorCode.failed.rawValue) }   // a JSONValue always encodes
            return (json, nil)
        case .failure(let e) where e.code == .outOfScope: return refused(nil, e.rawCode)
        case .failure(let e): return (nil, e.rawCode)
        }
    }

    /// `v` as JSON text (sorted keys); nil when it does not encode.
    static func text(_ v: JSONValue) -> String? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(v)).flatMap { String(data: $0, encoding: .utf8) }
    }
}
