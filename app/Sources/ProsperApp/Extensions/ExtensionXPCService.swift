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

// MARK: - the mode (b) record

/// How a mode (b) app is identified: its bundle id plus, for a Marketplace (route 1) install, the team that signed
/// it, or, for a local side-load (route 2), the cdhash values recorded at side-load (section 7).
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
    /// pins the recorded cdhash values: `identifier "<id>" and (cdhash H"<a>" or cdhash H"<b>")`.
    static func text(for identity: ModeBIdentity) -> String? {
        let id = identity.appBundleID
        guard validBundleID(id) else { return nil }
        switch identity.route {
        case .marketplace:
            guard let team = identity.teamID, validTeam(team) else { return nil }
            return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(id)\""
        case .sideLoad:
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

    let grants: ExtensionGrantStore
    let audit: ExtensionAuditLog?
    var handlers: [Op: Handler] = [:]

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
    func handle(_ bytes: Data, holder: GrantHolder?) async -> Data {
        guard case .request(let request)? = try? Envelope.decode(bytes) else {
            return Self.encode(.failure(id: "invalid", code: .failed, message: "not a request envelope"))
        }
        return Self.encode(Reply(id: request.id, outcome: await outcome(request, holder: holder)))
    }

    func outcome(_ request: Request, holder: GrantHolder?) async -> Reply.Outcome {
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
        guard let handler = handlers[request.op] else {
            return .failure(ReplyError(code: .unsupported, message: "\(request.op.rawValue) is not served yet"))
        }
        let out = await handler(request, holder)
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
    enum Outcome: Equatable { case skippedUnderXCTest, alreadyEnabled, registered, unregistered, idle, failed(String) }

    /// The broker agent follows the records: registered only while at least one mode (b) record exists (macOS shows
    /// "Background Items Added" at register, so a user with none never sees it); with none, an agent a build
    /// registered before is unregistered, else nothing. Never under XCTest.
    static func reconcileBroker(hasRecords: Bool, _ registrar: BrokerAgentRegistrar,
                                underXCTest: Bool = NSClassFromString("XCTestCase") != nil) -> Outcome {
        guard !underXCTest else { return .skippedUnderXCTest }
        let enabled = registrar.isEnabled
        do {
            if hasRecords {
                guard !enabled else { return .alreadyEnabled }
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
/// gets the records; on the first record the agent is registered and the host started, on the last removed the agent
/// is unregistered and the host stopped. Between those, nothing is re-registered.
final class ModeBBrokerLifecycle {
    private let registrar: BrokerAgentRegistrar
    private let host: ModeBHostControl
    private let underXCTest: Bool
    /// Whether the last apply had records; nil before the first.
    private(set) var active: Bool?

    init(registrar: BrokerAgentRegistrar, host: ModeBHostControl,
         underXCTest: Bool = NSClassFromString("XCTestCase") != nil) {
        self.registrar = registrar
        self.host = host
        self.underXCTest = underXCTest
    }

    /// Returns the broker outcome when the decision ran (records appeared or went), nil when nothing changed.
    @discardableResult
    func apply(_ records: [ModeBRecord]) -> ExtensionXPCLaunch.Outcome? {
        host.update(records)
        let has = !records.isEmpty
        guard has != active else { return nil }
        active = has
        let outcome = ExtensionXPCLaunch.reconcileBroker(hasRecords: has, registrar, underXCTest: underXCTest)
        if has { host.start() } else { host.stop() }
        return outcome
    }
}

// MARK: - the listeners (XPC glue; rows drive the pure parts above)

/// Prosper's mode (b) host: the front listener, one listener per enabled record, and the broker checkIn.
final class ExtensionXPCHost: NSObject, NSXPCListenerDelegate, ModeBHostControl, @unchecked Sendable {
    static let shared = ExtensionXPCHost(dispatch: ExtensionXPCDispatch(
        grants: .shared, audit: NSClassFromString("XCTestCase") == nil ? ExtensionAuditLog.shared : nil))

    private static let log = Logger(subsystem: "eu.illegible.prosper", category: "extensions-xpc")
    private let dispatch: ExtensionXPCDispatch
    private let lock = NSLock()
    private var records: [ModeBRecord] = []              // guarded by `lock`
    private var listeners: [String: NSXPCListener] = [:] // record id -> its listener; guarded by `lock`
    private var front: NSXPCListener?                   // guarded by `lock`
    private var broker: NSXPCConnection?                // guarded by `lock`

    init(dispatch: ExtensionXPCDispatch) { self.dispatch = dispatch }

    /// The enabled mode (b) records. A record that left loses its listener (its connections end with it).
    func update(_ new: [ModeBRecord]) {
        let gone: [NSXPCListener] = lock.withLock {
            records = new
            let keep = Set(new.map(\.id))
            let dropped = listeners.filter { !keep.contains($0.key) }
            for id in dropped.keys { listeners[id] = nil }
            return Array(dropped.values)
        }
        for l in gone { l.invalidate() }
    }

    func holder(_ id: String) -> GrantHolder? { lock.withLock { records.first { $0.id == id }?.holder } }

    func start() { start(underXCTest: NSClassFromString("XCTestCase") != nil) }

    /// Closes the front, every record listener and the broker connection (the last mode (b) record went).
    func stop() {
        let (all, conn): ([NSXPCListener], NSXPCConnection?) = lock.withLock {
            let out = (Array(listeners.values) + [front].compactMap { $0 }, broker)
            listeners = [:]; front = nil; broker = nil
            return out
        }
        for l in all { l.invalidate() }
        conn?.invalidate()
    }

    /// Opens the front listener and checks it in with the broker. Never under XCTest; nothing when already open.
    func start(underXCTest: Bool) {
        guard !underXCTest, lock.withLock({ front == nil }) else { return }
        let l = NSXPCListener.anonymous()
        l.delegate = self
        l.resume()
        let c = NSXPCConnection(machServiceName: ProsperExtensionXPC.hostCheckInName)
        c.remoteObjectInterface = NSXPCInterface(with: ProsperBrokerHostXPC.self)
        c.invalidationHandler = { @Sendable in
            Self.log.notice("broker connection ended; mode (b) extensions wait until the next launch")
        }
        c.resume()
        lock.withLock { front = l; broker = c }
        let proxy = c.remoteObjectProxyWithErrorHandler { @Sendable error in
            Self.log.error("broker checkIn failed (a dev or unsigned build has no host pin): \(error.localizedDescription, privacy: .public)")
        } as? ProsperBrokerHostXPC
        proxy?.checkIn(l.endpoint) { @Sendable ok in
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
        return ExtensionPeerGate.admit(c, requirement: requirement) { _ in
            guard let record else { return }
            c.exportedInterface = NSXPCInterface(with: ProsperExtensionHostXPC.self)
            c.remoteObjectInterface = NSXPCInterface(with: ProsperExtensionPushXPC.self)
            c.exportedObject = ConnectionService(id: record.id, host: self, dispatch: dispatch)
        }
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

    init(id: String, host: ExtensionXPCHost, dispatch: ExtensionXPCDispatch) {
        self.id = id; self.host = host; self.dispatch = dispatch
    }

    func send(_ envelope: Data, reply: @escaping @Sendable (Data) -> Void) {
        let holder = host?.holder(id)
        let dispatch = self.dispatch
        Task.detached { reply(await dispatch.handle(envelope, holder: holder)) }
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
