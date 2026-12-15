import Combine
import Foundation
import os
import ProsperExtensionKit
import ServiceManagement

// #2625: mode (b) of docs/extension-api-v2.md section 3, the host side. An extension's own app reaches Prosper over XPC
// through the bundled broker (ProsperExtensionBroker): while at least one mode (b) record exists, Prosper registers the broker's launch agent, opens an
// anonymous front listener and checks its endpoint in with the broker. A client asks the front for its own app's
// endpoint; each enabled mode (b) record gets its own anonymous listener, and every connection on it has the record's
// code requirement set before resume(), so the system refuses a peer that is not that app before any op runs. Ops go
// through ExtensionXPCDispatch, behind the #2624 grant store.
// #2654: the host checks in again whenever its broker connection ends (BrokerCheckInLoop), the agent is registered
// again when the app version changes, and a record that leaves or changes ends the connections accepted for it.

// MARK: - the mode (b) record

/// How a mode (b) app is identified: its bundle id plus, for a Marketplace (route 1) install, the team that signed
/// it, or, for a local side-load (route 2), what was recorded at side-load (section 7): its team when the build has
/// one (#2653), else its cdhash values.
struct ModeBIdentity: Codable, Sendable, Equatable {
    enum Route: String, Codable, Sendable { case marketplace, sideLoad = "side-load" }

    var appBundleID: String
    var route: Route
    var teamID: String?
    var cdhashes: [String]

    init(appBundleID: String, route: Route, teamID: String? = nil, cdhashes: [String] = []) {
        self.appBundleID = appBundleID
        self.route = route
        self.teamID = teamID
        self.cdhashes = cdhashes
    }
}

/// The identities of mode (b) records, keyed by extension id, as one JSON value in the app's store (as the grants
/// are). The Marketplace install path and the route 2 side-load write it (later phases); nothing in #2625 does, so with
/// no identity every peer is refused. Thread-safe.
final class ModeBIdentityStore: @unchecked Sendable {
    static let shared = ModeBIdentityStore()
    static let storeKey = "extensionModeBIdentities"

    /// The change point: posted on `center` after every `set`. ExtensionXPCService observes it and runs the same
    /// broker decision as at launch (the first record registers and starts, the last removed unregisters and stops), so
    /// an enable flow (#2653) only writes the store.
    static let didChange = Notification.Name("ModeBIdentityStore.didChange")

    private let store: UserDefaults
    private let center: NotificationCenter
    private let lock = NSLock()
    private var table: [String: ModeBIdentity]   // guarded by `lock`

    init(store: UserDefaults = Preferences.defaults, center: NotificationCenter = .default) {
        self.store = store
        self.center = center
        if let data = store.data(forKey: Self.storeKey),
           let t = try? JSONDecoder().decode([String: ModeBIdentity].self, from: data) {
            table = t
        } else {
            table = [:]
        }
    }

    func identity(_ id: String) -> ModeBIdentity? { lock.withLock { table[id] } }

    func set(_ identity: ModeBIdentity?, for id: String) {
        lock.withLock {
            table[id] = identity
            if let data = try? JSONEncoder().encode(table) { store.set(data, forKey: Self.storeKey) }
        }
        center.post(name: Self.didChange, object: self, userInfo: ["id": id])
    }
}

/// An enabled, trusted extension record with a mode (b) identity: what the listener matches a peer against.
struct ModeBRecord: Sendable, Equatable {
    let id: String
    let title: String
    let identity: ModeBIdentity
    let holder: GrantHolder
}

// MARK: - the peer requirement (pure)

enum ExtensionPeerRequirement {
    /// A bundle id a record may carry: reverse-DNS characters, at most 255 bytes, and never Prosper's own id or one
    /// under it (`eu.illegible.prosper.*`, section 7).
    static func validBundleID(_ s: String) -> Bool {
        guard !s.isEmpty, s.utf8.count <= 255 else { return false }
        guard s.utf8.allSatisfy({ isAlnum($0) || $0 == 0x2E || $0 == 0x2D }) else { return false }
        let host = ProsperExtensionXPC.hostBundleID
        return s != host && !s.hasPrefix(host + ".")
    }

    /// A team id: ten uppercase letters or digits.
    static func validTeam(_ s: String) -> Bool {
        s.utf8.count == 10 && s.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) }
    }

    /// A cdhash: 40 lowercase hex digits (the SHA-1 or truncated SHA-256 form codesign prints).
    static func validCDHash(_ s: String) -> Bool {
        s.utf8.count == 40 && s.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }

    /// The code requirement a peer must meet to be this record's app, or nil (refused) when the identity is not usable:
    /// route 1 is `anchor apple generic and certificate leaf[subject.OU] = "<team>" and identifier "<id>"`; route 2
    /// pins the recorded cdhash values: `identifier "<id>" and (cdhash H"<a>" or cdhash H"<b>")`. #2653: a route 2
    /// side-load of a team-signed build (any team but Prosper's) keeps its team and gets the team pin of route 1.
    static func text(for identity: ModeBIdentity) -> String? {
        let id = identity.appBundleID
        guard validBundleID(id) else { return nil }
        switch identity.route {
        case .marketplace:
            guard let team = identity.teamID, validTeam(team) else { return nil }
            return teamPin(team, id)
        case .sideLoad:
            if let team = identity.teamID {
                guard validTeam(team) else { return nil }
                return teamPin(team, id)
            }
            let hashes = identity.cdhashes.map { $0.lowercased() }
            guard !hashes.isEmpty, hashes.allSatisfy(validCDHash) else { return nil }
            let pins = hashes.map { "cdhash H\"\($0)\"" }.joined(separator: " or ")
            return "identifier \"\(id)\" and (\(pins))"
        }
    }

    /// The front listener's requirement: a peer must be the app of SOME enabled record. nil (refuse) when none is usable.
    static func front(_ records: [ModeBRecord]) -> String? {
        let each = records.compactMap { text(for: $0.identity) }
        guard !each.isEmpty else { return nil }
        return each.map { "(\($0))" }.joined(separator: " or ")
    }

    private static func teamPin(_ team: String, _ id: String) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(id)\""
    }

    private static func isAlnum(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b)
    }
}

/// The parts of NSXPCConnection the gate drives, so a row can check the order with a fake.
protocol PeerConnection: AnyObject {
    func setCodeSigningRequirement(_ requirement: String)
    func resume()
    func invalidate()
}

extension NSXPCConnection: PeerConnection {}

enum ExtensionPeerGate {
    /// Admits a new connection: the requirement is set before `configure` and `resume()`, so the system checks the
    /// peer before any message reaches the exported object. No requirement: invalidated, never resumed.
    static func admit(_ c: PeerConnection, requirement: String?, configure: (PeerConnection) -> Void) -> Bool {
        guard let requirement else {
            c.invalidate()
            return false
        }
        c.setCodeSigningRequirement(requirement)
        configure(c)
        c.resume()
        return true
    }
}

// MARK: - the envelope dispatch

/// Answers one request envelope: the record must be enabled, every grant the op needs must be held (#2624
/// ExtensionGrantStore.isGranted), then its handler runs. An op with no handler yet answers `unsupported`.
struct ExtensionXPCDispatch: Sendable {
    typealias Handler = @Sendable (Request, GrantHolder) async -> Reply.Outcome
    /// #2626: a handler that needs the connection it came on (subscribe: the feed hub's connection id).
    typealias ConnectionHandler = @Sendable (Request, GrantHolder, UInt64) async -> Reply.Outcome

    let grants: ExtensionGrantStore
    let audit: ExtensionAuditLog?
    var handlers: [Op: Handler] = [:]
    var connectionHandlers: [Op: ConnectionHandler] = [:]

    /// #2626: the dispatch with the feed handlers (sessions.list, questions.list, prs.list, ccpool.status) and the
    /// hub's subscribe.
    static func feeds(grants: ExtensionGrantStore, audit: ExtensionAuditLog?, hub: ExtensionFeedHub) -> ExtensionXPCDispatch {
        ExtensionXPCDispatch(grants: grants, audit: audit, handlers: hub.feeds.handlers(),
                             connectionHandlers: [.subscribe: { request, _, id in hub.subscribe(request, connection: id) }])
    }

    /// The grant a push event needs (section 4 feeds, section 5 terminal). nil: an event this host does not know.
    static func grant(for event: Event) -> Grant? {
        switch event {
        case .sessionsChanged, .sessionsState: return .feedSessions
        case .questionsChanged: return .feedQuestions
        case .prsChanged: return .feedPRs
        case .ledgerChanged: return .feedLedger
        case .ccpoolChanged: return .feedCCPool
        case .terminalOutput, .terminalResync: return .terminalRead
        default: return nil
        }
    }

    /// The grants `request` needs, or the error to answer with: an unknown op is `unsupported`, a subscribe whose
    /// `events` is not a list of names is `failed`, and a subscribe to an unknown event is `unsupported`.
    static func requiredGrants(_ request: Request) -> Result<[Grant], ReplyError> {
        switch request.op {
        case .subscribe:
            guard case .array(let list)? = request.args["events"] else {
                return .failure(ReplyError(code: .failed, message: "subscribe needs events: [names]"))
            }
            var out: [Grant] = []
            for item in list {
                guard let name = item.stringValue else {
                    return .failure(ReplyError(code: .failed, message: "subscribe needs events: [names]"))
                }
                guard let g = grant(for: Event(rawValue: name)) else {
                    return .failure(ReplyError(code: .unsupported, message: "unknown event"))
                }
                if !out.contains(g) { out.append(g) }
            }
            return .success(out)
        case .sessionsList: return .success([.feedSessions])
        case .questionsList: return .success([.feedQuestions])
        case .prsList: return .success([.feedPRs])
        case .refsList, .filesOpen: return .success([.feedFiles])
        case .ledgerQuestions: return .success([.feedLedger])
        case .ccpoolStatus: return .success([.feedCCPool])
        case .questionsAnswer: return .success([.actAnswer])
        case .sessionsStart: return .success([.actSessionsStart])
        case .sessionsStop: return .success([.actSessionsStop])
        case .terminalAttach, .terminalFocus, .terminalResize, .terminalAck: return .success([.terminalRead])
        case .terminalInput: return .success([.terminalRead, .terminalWrite])
        case .panelOpen, .panelClose: return .success([])   // the extension's own scenes: no grant (section 4)
        default: return .failure(ReplyError(code: .unsupported, message: "unknown op"))
        }
    }

    /// The reply bytes for `bytes`. `holder` is nil when the peer's record is no longer enabled and trusted.
    /// `connection`: the feed hub's id of the connection the bytes came on (nil: none, so a connection handler's op
    /// answers `unsupported`).
    func handle(_ bytes: Data, holder: GrantHolder?, connection: UInt64? = nil) async -> Data {
        guard case .request(let request)? = try? Envelope.decode(bytes) else {
            return Self.encode(.failure(id: "invalid", code: .failed, message: "not a request envelope"))
        }
        return Self.encode(Reply(id: request.id, outcome: await outcome(request, holder: holder, connection: connection)))
    }

    func outcome(_ request: Request, holder: GrantHolder?, connection: UInt64? = nil) async -> Reply.Outcome {
        guard let holder else {
            return .failure(ReplyError(code: .notGranted, message: "the extension is not enabled"))
        }
        let needed: [Grant]
        switch Self.requiredGrants(request) {
        case .failure(let e): return .failure(e)
        case .success(let g): needed = g
        }
        for g in needed where !grants.isGranted(holder, g) {
            if g.isAction {
                audit?.append(ext: holder.id, grant: g.rawValue, op: request.op.rawValue, outcome: "refused",
                              detail: .reason("not granted"))
            }
            return .failure(ReplyError(code: .notGranted, message: "\(g.rawValue) is not granted"))
        }
        let out: Reply.Outcome
        if let ch = connectionHandlers[request.op], let connection {
            out = await ch(request, holder, connection)
        } else if let handler = handlers[request.op] {
            out = await handler(request, holder)
        } else {
            return .failure(ReplyError(code: .unsupported, message: "\(request.op.rawValue) is not served yet"))
        }
        if let action = needed.first(where: { $0.isAction }) {
            let ok: Bool
            if case .success = out { ok = true } else { ok = false }
            audit?.append(ext: holder.id, grant: action.rawValue, op: request.op.rawValue, outcome: ok ? "ok" : "failed")
        }
        return out
    }

    private static func encode(_ reply: Reply) -> Data {
        (try? Envelope.reply(reply).encoded()) ?? Data()
    }
}

// MARK: - the broker launch agent

/// SMAppService behind a seam: rows never register a real launch agent.
protocol BrokerAgentRegistrar {
    var isEnabled: Bool { get }
    func register() throws
    func unregister() throws
}

struct SMAppServiceBrokerRegistrar: BrokerAgentRegistrar {
    private var service: SMAppService { SMAppService.agent(plistName: ProsperExtensionXPC.brokerPlistName) }
    var isEnabled: Bool { service.status == .enabled }
    func register() throws { try service.register() }
    func unregister() throws { try service.unregister() }
}

enum ExtensionXPCLaunch {
    enum Outcome: Equatable {
        case skippedUnderXCTest, alreadyEnabled, registered, reregistered, unregistered, idle, failed(String)
    }

    /// The broker agent follows the records: registered only while at least one mode (b) record exists (macOS shows
    /// "Background Items Added" at register, so a user with none never sees it); with none, an agent a build
    /// registered before is unregistered, else nothing. Never under XCTest.
    /// #2654: an agent already enabled is unregistered and registered again when `appVersion` (this build's
    /// CFBundleVersion) differs from `registeredVersion` (the one stored at the last successful register; nil when none
    /// was stored, as after a build before #2654), so an update replaces the old job and its old host pin. With no
    /// `appVersion` (a build with no Info.plist) there is nothing to compare and the agent is left.
    static func reconcileBroker(hasRecords: Bool, _ registrar: BrokerAgentRegistrar,
                                underXCTest: Bool = NSClassFromString("XCTestCase") != nil,
                                appVersion: String? = nil, registeredVersion: String? = nil) -> Outcome {
        guard !underXCTest else { return .skippedUnderXCTest }
        let enabled = registrar.isEnabled
        do {
            if hasRecords {
                if enabled {
                    guard let appVersion, appVersion != registeredVersion else { return .alreadyEnabled }
                    try registrar.unregister()
                    try registrar.register()
                    return .reregistered
                }
                try registrar.register()
                return .registered
            }
            guard enabled else { return .idle }
            try registrar.unregister()
            return .unregistered
        } catch {
            return .failed("\(error)")
        }
    }
}

/// The host's start and stop, behind a seam for rows.
protocol ModeBHostControl: AnyObject {
    func update(_ records: [ModeBRecord])
    func start()
    func stop()
}

/// Runs the broker decision whenever the records change (launch, the registry, the identity store): the host always
/// gets the records; on the first record the agent is registered (or registered again after an update, #2654) and the
/// host started, on the last removed the agent is unregistered and the host stopped. Between those, nothing is
/// re-registered. A failed register or unregister leaves `active` as it was, so the next apply runs the decision again.
final class ModeBBrokerLifecycle {
    /// Where the CFBundleVersion of the last successful register is kept.
    static let versionKey = "extensionModeBBrokerVersion"

    private let registrar: BrokerAgentRegistrar
    private let host: ModeBHostControl
    private let underXCTest: Bool
    private let defaults: UserDefaults
    private let appVersion: () -> String?
    /// Whether the last successful apply had records; nil before the first.
    private(set) var active: Bool?

    init(registrar: BrokerAgentRegistrar, host: ModeBHostControl,
         underXCTest: Bool = NSClassFromString("XCTestCase") != nil,
         defaults: UserDefaults = Preferences.defaults,
         appVersion: @escaping () -> String? = { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String }) {
        self.registrar = registrar
        self.host = host
        self.underXCTest = underXCTest
        self.defaults = defaults
        self.appVersion = appVersion
    }

    /// Returns the broker outcome when the decision ran (records appeared or went, or the last one failed), nil when
    /// nothing changed.
    @discardableResult
    func apply(_ records: [ModeBRecord]) -> ExtensionXPCLaunch.Outcome? {
        host.update(records)
        let has = !records.isEmpty
        guard has != active else { return nil }
        let version = appVersion()
        let outcome = ExtensionXPCLaunch.reconcileBroker(hasRecords: has, registrar, underXCTest: underXCTest,
                                                         appVersion: version,
                                                         registeredVersion: defaults.string(forKey: Self.versionKey))
        switch outcome {
        case .failed:
            break   // not active: the next apply retries
        case .registered, .reregistered:
            active = has
            defaults.set(version, forKey: Self.versionKey)
        case .unregistered:
            active = has
            defaults.removeObject(forKey: Self.versionKey)
        case .skippedUnderXCTest, .alreadyEnabled, .idle:
            active = has
        }
        if has { host.start() } else { host.stop() }
        return outcome
    }
}

// MARK: - the broker check-in loop

/// #2654: the host's check-in with the broker, kept alive. `start` checks in (attempt 1); when that attempt's broker
/// connection is interrupted or invalidated (the broker crashed, its job was replaced, or it refused the checkIn), the
/// next attempt runs after a backoff of 1 s doubling to 30 s on the injected `schedule`. A checkIn the broker took
/// resets the backoff. `stop` ends the loop: a wait already scheduled then does nothing. Thread-safe.
final class BrokerCheckInLoop: @unchecked Sendable {
    /// Runs the block after the given seconds. Rows inject one that records the waits and runs blocks by hand.
    typealias Schedule = @Sendable (Int, @escaping @Sendable () -> Void) -> Void

    static let dispatchSchedule: Schedule = { seconds, block in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(seconds), execute: block)
    }

    private let schedule: Schedule
    private let lock = NSLock()
    private var connect: (@Sendable (Int) -> Void)?   // guarded by `lock`
    private var attempt = 0                         // guarded by `lock`; the live attempt's number
    private var waiting = false                     // guarded by `lock`; a retry of `attempt` is scheduled
    private var backoff = ReconnectBackoff()        // guarded by `lock`

    init(schedule: @escaping Schedule = BrokerCheckInLoop.dispatchSchedule) { self.schedule = schedule }

    /// Starts the loop: `connect(attempt)` opens a broker connection and checks in, and reports its end through
    /// `ended(attempt:)` and the broker's answer through `checkedIn(attempt:ok:)`. Nothing when already running.
    func start(_ connect: @escaping @Sendable (Int) -> Void) {
        let first: Int? = lock.withLock {
            guard self.connect == nil else { return nil }
            self.connect = connect
            attempt += 1
            waiting = false
            backoff.reset()
            return attempt
        }
        if let first { connect(first) }
    }

    /// Ends the loop. A later `ended` or a scheduled retry does nothing.
    func stop() {
        lock.withLock {
            connect = nil
            attempt += 1
            waiting = false
        }
    }

    /// The broker connection of `attempt` was interrupted or invalidated. Only the live attempt's first end schedules
    /// a retry (an interruption is followed by the invalidation of the same connection).
    func ended(attempt ended: Int) {
        let wait: Int? = lock.withLock {
            guard connect != nil, ended == attempt, !waiting else { return nil }
            waiting = true
            return backoff.take()
        }
        guard let wait else { return }
        schedule(wait) { [weak self] in self?.retry(after: ended) }
    }

    /// The broker answered the checkIn of `attempt`: a taken one resets the backoff.
    func checkedIn(attempt answered: Int, ok: Bool) {
        lock.withLock {
            guard ok, answered == attempt else { return }
            backoff.reset()
        }
    }

    private func retry(after ended: Int) {
        let next: (Int, @Sendable (Int) -> Void)? = lock.withLock {
            guard let connect, ended == attempt, waiting else { return nil }
            waiting = false
            attempt += 1
            return (attempt, connect)
        }
        if case let (n, connect)? = next { connect(n) }
    }
}

// MARK: - the listeners (XPC glue; rows drive the pure parts above)

/// Prosper's mode (b) host: the front listener, one listener per enabled record, and the broker checkIn.
final class ExtensionXPCHost: NSObject, NSXPCListenerDelegate, ModeBHostControl, @unchecked Sendable {
    /// #2626: the host with the feeds: the hub reads the live sources (the island's rows, X-ray's questions, the pool
    /// status) and resolves a record's holder through this host at send time. Built only by ExtensionXPCService.start
    /// (never under XCTest), so the sources' listeners are set only in the app.
    static let shared: ExtensionXPCHost = {
        let hub = ExtensionFeedHub(feeds: ExtensionFeeds(sources: LiveExtensionFeedSources(), grants: .shared))
        let host = ExtensionXPCHost(dispatch: .feeds(grants: .shared, audit: NSClassFromString("XCTestCase") == nil
                                                     ? ExtensionAuditLog.shared : nil, hub: hub), hub: hub)
        hub.setHolderLookup { [weak host] id in host?.holder(id) }
        ExtensionFeedIslandRows.shared.setListener { [weak hub] in hub?.sessionsDidChange() }
        ExtensionFeedXrayQuestions.shared.setListener { [weak hub] session in hub?.questionsDidChange(session) }
        return host
    }()

    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "extensions-xpc")
    private let dispatch: ExtensionXPCDispatch
    /// #2626: the pushes of every accepted connection; nil: a host with no feeds (rows).
    let hub: ExtensionFeedHub?
    private let lock = NSLock()
    private var records: [ModeBRecord] = []              // guarded by `lock`
    private var listeners: [String: NSXPCListener] = [:] // record id -> its listener; guarded by `lock`
    private var front: NSXPCListener?                   // guarded by `lock`
    private var broker: NSXPCConnection?                // guarded by `lock`
    /// #2654: each record's accepted connections, by record id then connection. Guarded by `lock`.
    private var accepted: [String: [ObjectIdentifier: PeerConnection]] = [:]
    private let checkIns: BrokerCheckInLoop

    init(dispatch: ExtensionXPCDispatch, hub: ExtensionFeedHub? = nil,
         checkInSchedule: @escaping BrokerCheckInLoop.Schedule = BrokerCheckInLoop.dispatchSchedule) {
        self.dispatch = dispatch
        self.hub = hub
        self.checkIns = BrokerCheckInLoop(schedule: checkInSchedule)
    }

    /// The enabled mode (b) records. A record that left, or whose identity changed, loses its listener and every
    /// connection accepted on it: those are invalidated here (invalidating a listener alone does not end the
    /// connections it accepted).
    func update(_ new: [ModeBRecord]) {
        let (gone, ended): ([NSXPCListener], [PeerConnection]) = lock.withLock {
            let old = records
            records = new
            let unchanged = new.filter { r in !old.contains { $0.id == r.id && $0.identity != r.identity } }
            let keep = Set(unchanged.map(\.id))
            let dropped = listeners.filter { !keep.contains($0.key) }
            for id in dropped.keys { listeners[id] = nil }
            let droppedConnections = accepted.filter { !keep.contains($0.key) }
            for id in droppedConnections.keys { accepted[id] = nil }
            return (Array(dropped.values), droppedConnections.values.flatMap(\.values))
        }
        for l in gone { l.invalidate() }
        for c in ended { c.invalidate() }
    }

    /// Records `c`, just admitted on `record`'s listener, so an update that drops the record ends it. When the record
    /// already left or changed since the connection was matched against it, `c` is invalidated and false returned.
    @discardableResult
    func track(_ c: PeerConnection, record: ModeBRecord) -> Bool {
        let current = lock.withLock { () -> Bool in
            guard records.contains(record) else { return false }
            accepted[record.id, default: [:]][ObjectIdentifier(c)] = c
            return true
        }
        if !current { c.invalidate() }
        return current
    }

    /// `c` ended by itself: forget it.
    func forget(_ key: ObjectIdentifier, record id: String) {
        lock.withLock {
            accepted[id]?[key] = nil
            if accepted[id]?.isEmpty == true { accepted[id] = nil }
        }
    }

    /// The accepted connections of record `id` the host holds now.
    func acceptedCount(_ id: String) -> Int { lock.withLock { accepted[id]?.count ?? 0 } }

    func holder(_ id: String) -> GrantHolder? { lock.withLock { records.first { $0.id == id }?.holder } }

    func start() { start(underXCTest: NSClassFromString("XCTestCase") != nil) }

    /// Closes the front, every record listener and connection, and the broker connection (the last mode (b) record
    /// went), and ends the check-in loop.
    func stop() {
        checkIns.stop()
        let (all, conns, conn): ([NSXPCListener], [PeerConnection], NSXPCConnection?) = lock.withLock {
            let out = (Array(listeners.values) + [front].compactMap { $0 }, accepted.values.flatMap(\.values), broker)
            listeners = [:]; front = nil; broker = nil; accepted = [:]
            return out
        }
        for l in all { l.invalidate() }
        for c in conns { c.invalidate() }
        conn?.invalidate()
    }

    /// Opens the front listener and checks it in with the broker, again whenever the broker connection ends
    /// (BrokerCheckInLoop). Never under XCTest; nothing when already open.
    func start(underXCTest: Bool) {
        guard !underXCTest, lock.withLock({ front == nil }) else { return }
        let l = NSXPCListener.anonymous()
        l.delegate = self
        l.resume()
        lock.withLock { front = l }
        checkIns.start { [weak self] attempt in self?.checkIn(attempt: attempt) }
    }

    /// One check-in: a new broker connection (the previous one is invalidated) whose end, interrupted or invalidated,
    /// schedules the next attempt. Nothing when the host was stopped meanwhile.
    private func checkIn(attempt: Int) {
        let c = NSXPCConnection(machServiceName: ProsperExtensionXPC.hostCheckInName)
        c.remoteObjectInterface = NSXPCInterface(with: ProsperBrokerHostXPC.self)
        let loop = checkIns
        c.interruptionHandler = { @Sendable in
            Self.log.notice("broker connection interrupted; checking in again")
            loop.ended(attempt: attempt)
        }
        c.invalidationHandler = { @Sendable in
            Self.log.notice("broker connection ended; checking in again")
            loop.ended(attempt: attempt)
        }
        let (endpoint, old): (NSXPCListenerEndpoint?, NSXPCConnection?) = lock.withLock {
            guard let front else { return (nil, nil) }
            let old = broker
            broker = c
            return (front.endpoint, old)
        }
        old?.invalidate()
        guard let endpoint else {
            c.invalidate()   // stopped meanwhile: the loop is over, so its end schedules nothing
            return
        }
        c.resume()
        let proxy = c.remoteObjectProxyWithErrorHandler { @Sendable error in
            Self.log.error("broker checkIn failed (a dev or unsigned build has no host pin): \(error.localizedDescription, privacy: .public)")
        } as? ProsperBrokerHostXPC
        proxy?.checkIn(endpoint) { @Sendable ok in
            loop.checkedIn(attempt: attempt, ok: ok)
            if !ok { Self.log.error("broker refused the checkIn") }
        }
    }

    /// The front's answer to `open(app:)`: the endpoint of the listener serving that app's record, nil when none.
    func endpoint(forApp bundleID: String) -> NSXPCListenerEndpoint? {
        let made: NSXPCListener? = lock.withLock {
            guard let rec = records.first(where: { $0.identity.appBundleID == bundleID }) else { return nil }
            if let l = listeners[rec.id] { return l }
            let l = NSXPCListener.anonymous()
            l.delegate = self
            listeners[rec.id] = l
            l.resume()
            return l
        }
        return made?.endpoint
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        let (isFront, record, all): (Bool, ModeBRecord?, [ModeBRecord]) = lock.withLock {
            let id = listeners.first { $0.value === listener }?.key
            return (listener === front, records.first { $0.id == id }, records)
        }
        if isFront {
            return ExtensionPeerGate.admit(c, requirement: ExtensionPeerRequirement.front(all)) { _ in
                c.exportedInterface = NSXPCInterface(with: ProsperExtensionFrontXPC.self)
                c.exportedObject = FrontService(host: self)
            }
        }
        let requirement = record.flatMap { ExtensionPeerRequirement.text(for: $0.identity) }
        if requirement == nil { Self.log.notice("refused a mode (b) peer: no enabled record for its listener") }
        let admitted = ExtensionPeerGate.admit(c, requirement: requirement) { _ in
            guard let record else { return }
            c.exportedInterface = NSXPCInterface(with: ProsperExtensionHostXPC.self)
            c.remoteObjectInterface = NSXPCInterface(with: ProsperExtensionPushXPC.self)
            // #2626: the connection's pushes go to its peer's push proxy; its feed id rides on every envelope it sends.
            let pushID = hub?.register(record: record.id, sink: XPCPushSink(c))
            c.exportedObject = ConnectionService(id: record.id, host: self, dispatch: dispatch, connection: pushID)
            let key = ObjectIdentifier(c), id = record.id
            c.invalidationHandler = { @Sendable [weak self] in
                self?.forget(key, record: id)
                if let pushID { self?.hub?.unregister(pushID) }
            }
        }
        // #2654: the host holds each accepted connection, so a record that leaves or changes ends it (update).
        guard admitted, let record else { return admitted }
        return track(c, record: record)
    }
}

/// The front's exported object.
private final class FrontService: NSObject, ProsperExtensionFrontXPC, @unchecked Sendable {
    private weak var host: ExtensionXPCHost?
    init(host: ExtensionXPCHost) { self.host = host }

    func open(app bundleID: String, reply: @escaping @Sendable (NSXPCListenerEndpoint?) -> Void) {
        reply(host?.endpoint(forApp: bundleID))
    }
}

/// One record connection's exported object: every envelope through the dispatch, with the record's holder read at
/// call time (a record turned off since the connection opened gets not_granted).
private final class ConnectionService: NSObject, ProsperExtensionHostXPC, @unchecked Sendable {
    private let id: String
    private weak var host: ExtensionXPCHost?
    private let dispatch: ExtensionXPCDispatch
    private let connection: UInt64?

    init(id: String, host: ExtensionXPCHost, dispatch: ExtensionXPCDispatch, connection: UInt64?) {
        self.id = id; self.host = host; self.dispatch = dispatch; self.connection = connection
    }

    func send(_ envelope: Data, reply: @escaping @Sendable (Data) -> Void) {
        let holder = host?.holder(id)
        let dispatch = self.dispatch, connection = self.connection
        Task.detached { reply(await dispatch.handle(envelope, holder: holder, connection: connection)) }
    }
}

/// #2626: one accepted connection's pushes, through its peer's ProsperExtensionPushXPC proxy. Weak: the host's
/// accepted table owns the connection; a push after it ended goes nowhere.
private final class XPCPushSink: ExtensionPushSink, @unchecked Sendable {
    private weak var connection: NSXPCConnection?
    init(_ c: NSXPCConnection) { connection = c }

    func push(_ envelope: Data) {
        let proxy = connection?.remoteObjectProxyWithErrorHandler { _ in } as? ProsperExtensionPushXPC
        proxy?.push(envelope)
    }
}

// MARK: - launch wiring

@MainActor
enum ExtensionXPCService {
    private static var observer: AnyCancellable?
    private static var storeObserver: NSObjectProtocol?
    private static var refreshQueued = false
    private static var lifecycle: ModeBBrokerLifecycle?
    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "extensions-xpc")

    /// At launch (AppDelegate): run the broker decision on the enabled mode (b) records (register the agent and open
    /// the listeners only when there is at least one), and again on every registry or identity store change. Nothing
    /// under XCTest.
    static func start(registry: ExtensionRegistry, underXCTest: Bool = NSClassFromString("XCTestCase") != nil) {
        guard !underXCTest else { return }
        lifecycle = ModeBBrokerLifecycle(registrar: SMAppServiceBrokerRegistrar(), host: ExtensionXPCHost.shared,
                                         underXCTest: underXCTest)
        refresh(registry)
        // objectWillChange fires before the change: read the records on a later main turn, once per burst.
        observer = registry.objectWillChange.sink { [weak registry] _ in
            Task { @MainActor in queueRefresh(registry) }
        }
        storeObserver = NotificationCenter.default.addObserver(forName: ModeBIdentityStore.didChange,
                                                               object: ModeBIdentityStore.shared, queue: nil) { [weak registry] _ in
            Task { @MainActor in queueRefresh(registry) }
        }
    }

    private static func queueRefresh(_ registry: ExtensionRegistry?) {
        guard let registry, !refreshQueued else { return }
        refreshQueued = true
        Task { @MainActor in
            refreshQueued = false
            refresh(registry)
        }
    }

    static func refresh(_ registry: ExtensionRegistry) {
        let records = registry.modeBRecords(ModeBIdentityStore.shared)
        guard let outcome = lifecycle?.apply(records) else { return }
        log.notice("mode (b) broker: \(records.count) record(s), \(String(describing: outcome), privacy: .public)")
    }
}
