import Foundation
import ProsperExtensionKit

// #2622: phase 2c of docs/extension-api-v2.md (section 4 "In Lua", section 8): the v2 feeds for Lua extensions. The
// pulls are host.feed.sessions(), host.feed.questions{session?}, host.feed.prs{session?} and host.feed.ccpool(); the
// pushes are `[[contributes.events]]` handlers named after the native events. Both go through what the mode (b) host
// uses: ExtensionFeeds' functions (scope, strip, limits) for the pulls, and ExtensionFeedHub for the pushes, with this
// extension's GrantHolder. The hub's grant and scope checks at send time apply to a Lua sink as to an XPC one.

/// One Lua extension's push sink on the hub: the push envelope's event and its data, as JSON text, go to the
/// extension's `[[contributes.events]]` dispatch (`deliver`: the registry's, which runs each handler on the
/// extension's Lua lane).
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

/// The Lua side of the feeds: which live Lua extensions hold which GrantHolder (the registry's records, set by
/// `reconcile` on every route rebuild: discover, enable, disable, trust, untrust, uninstall), their hub connections,
/// and the host.feed.* calls. Thread-safe: calls come from the main VM and the async lane, pushes from the hub's queues.
final class ExtensionLuaFeeds: @unchecked Sendable {
    /// (extension id, event name, payload as JSON text).
    typealias Deliver = @Sendable (_ extensionID: String, _ event: String, _ payloadJSON: String) -> Void

    /// The events a Lua extension may name in `[[contributes.events]]` to get the feed pushes.
    static let events: [Event] = [.sessionsChanged, .sessionsState, .questionsChanged, .prsChanged, .ccpoolChanged]
    /// The ops host.feed.* calls (the four pulls of section 4 this phase serves).
    static let ops: [Op] = [.sessionsList, .questionsList, .prsList, .ccpoolStatus]
    /// The error codes Lua sees as `nil, code` (section 4's wire codes).
    static let notGranted = ErrorCode.notGranted.rawValue
    static let failed = ErrorCode.failed.rawValue

    /// The app's: the mode (b) host's hub, so a Lua extension and a native one share one set of sources, gates and
    /// grant checks. nil under XCTest (rows build their own on fake sources and a scratch grant store).
    static let app: ExtensionLuaFeeds? = NSClassFromString("XCTestCase") == nil
        ? ExtensionXPCHost.shared.hub.map { ExtensionLuaFeeds(hub: $0) } : nil

    let hub: ExtensionFeedHub
    var feeds: ExtensionFeeds { hub.feeds }

    /// One live Lua extension: its holder and the feed events its manifest subscribes to.
    struct Entry: Equatable {
        let holder: GrantHolder
        let events: Set<Event>
    }

    private let lock = NSLock()
    private var holders: [String: GrantHolder] = [:]                          // guarded by `lock`
    private var connections: [String: (id: UInt64, events: Set<Event>)] = [:] // guarded by `lock`

    init(hub: ExtensionFeedHub) { self.hub = hub }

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
    /// a call or a push for an extension that left reads none. Called on main by the registry.
    func reconcile(_ entries: [Entry], deliver: @escaping Deliver) {
        var wanted: [String: Entry] = [:]
        for e in entries where wanted[e.holder.id] == nil { wanted[e.holder.id] = e }
        let (drop, add): ([UInt64], [Entry]) = lock.withLock {
            holders = wanted.mapValues(\.holder)
            var drop: [UInt64] = []
            for (id, c) in connections where wanted[id]?.events != c.events {
                drop.append(c.id)
                connections[id] = nil
            }
            let add = wanted.values.filter { !$0.events.isEmpty && connections[$0.holder.id] == nil }
            return (drop.sorted(), add.sorted { $0.holder.id < $1.holder.id })
        }
        for c in drop { hub.unregister(c) }
        for e in add {
            let id = e.holder.id
            let conn = hub.register(record: id, sink: ExtensionLuaFeedSink(extensionID: id, deliver: deliver),
                                    holder: { [weak self] in self?.holder(id) })
            let names = Self.events.filter { e.events.contains($0) }.map { JSONValue.string($0.rawValue) }
            _ = hub.subscribe(Request(id: "lua", op: .subscribe, args: .object(["events": .array(names)])), connection: conn)
            lock.withLock { connections[id] = (conn, e.events) }
        }
    }

    /// One host.feed.* call of extension `extensionID`: the result as JSON text, or the error code Lua gets as
    /// `nil, code` (not_granted: not live or the grant is not held; out_of_scope: the named session is outside the
    /// grant's scope; unsupported: an op host.feed does not serve).
    func call(extensionID: String, op name: String, session: String?) -> (json: String?, error: String?) {
        let op = Op(rawValue: name)
        guard Self.ops.contains(op) else { return (nil, ErrorCode.unsupported.rawValue) }
        let request = Request(id: "lua", op: op, args: .object(session.map { ["session": JSONValue.string($0)] } ?? [:]))
        guard let holder = holder(extensionID),
              case .success(let grants) = ExtensionXPCDispatch.requiredGrants(request),
              grants.allSatisfy({ feeds.grants.isGranted(holder, $0) }) else {
            return (nil, ErrorCode.notGranted.rawValue)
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
