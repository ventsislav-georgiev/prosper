// SPDX-License-Identifier: GPL-3.0-or-later
//
// #2625: the mode (b) client lifecycle (docs/extension-api-v2.md section 3, "Lifecycle"). A session connects through
// an injected connector, makes a NEW ProsperExtensionClient for every connection (close() is final), resubscribes,
// reconnects with backoff (1 s doubling to 30 s, cut short when the broker says the host is back), and after three
// failed sends in a row reports `.refused` and stops: a peer the host refuses sees only interrupted connections, so
// retrying would never end.
// #2654: every client connection pins Prosper's signature (ProsperHostPin) before resume().

import Foundation
import os

/// 1 s doubling to 30 s (`ProsperExtensionLimits.reconnect*`). `take()` returns the wait to use now and moves on.
public struct ReconnectBackoff: Sendable, Equatable {
    public private(set) var next: Int = ProsperExtensionLimits.reconnectInitialSeconds

    public init() {}

    public mutating func take() -> Int {
        let now = next
        // `next` never passes the cap, so the doubling cannot overflow.
        next = min(next * 2, ProsperExtensionLimits.reconnectMaxSeconds)
        return now
    }

    public mutating func reset() { next = ProsperExtensionLimits.reconnectInitialSeconds }
}

/// One connection's transport that also says when it ended.
public protocol ProsperExtensionLink: ProsperExtensionTransport {
    /// Returns once the connection has ended (invalidated or interrupted). Returns at once when it already has.
    func closed() async
    /// #2668: a `files.open` request envelope through the host's `open(_:reply:)`: the reply envelope and, on success,
    /// a read-only FileHandle (nil on any error). `XPCExtensionLink` is the one that talks to the host.
    func open(_ envelope: Data) async throws -> (reply: Data, handle: FileHandle?)
    /// Ends the connection.
    func cancel()
}

/// How a session reaches the host. The XPC one is `XPCBrokerConnector`; rows use a fake.
public protocol ProsperExtensionConnector: Sendable {
    /// A new connection to the host, or a throw when there is none (the broker has no endpoint, the record is off).
    func connect() async throws -> any ProsperExtensionLink
    /// Returns when the broker says the host is back. Must return when the calling task is cancelled.
    func waitForHost() async
}

/// The session's wait between attempts. Rows inject one that records the delays.
public protocol ProsperExtensionClock: Sendable {
    func sleep(seconds: Int) async throws
}

public struct SystemExtensionClock: ProsperExtensionClock {
    public init() {}
    public func sleep(seconds: Int) async throws {
        try await Task.sleep(nanoseconds: UInt64(max(0, seconds)) * 1_000_000_000)
    }
}

/// Why a session call did not reach the host.
public enum ProsperExtensionSessionError: Error, Sendable, Equatable {
    /// No connection right now; the session is reconnecting.
    case notConnected
    /// Three sends in a row failed: the host refuses this app. The session has stopped.
    case refused
    /// `stop()` was called.
    case stopped
}

/// #2668: what `ProsperExtensionSession.open(path:session:)` returns: the reply's result (`{session, path}`) and the
/// read-only handle on the file. The handle is the caller's to close. (`@unchecked Sendable`: FileHandle is not
/// declared Sendable on every SDK, and the handle is handed over, not shared.)
/// #2675: pass it to `ProsperExtensionSession.close(_:)` when done: that closes the handle here and frees its slot in
/// Prosper's 8-per-extension cap (`files.close`); closing `handle` alone frees the slot only when the connection ends.
public struct FileOpenReply: @unchecked Sendable {
    public let result: JSONValue
    public let handle: FileHandle?
    public init(result: JSONValue, handle: FileHandle?) { self.result = result; self.handle = handle }
    /// #2675: the handle id the host answered (`result.handle`), the one `files.close` takes; nil from a host before it.
    public var handleID: String? { result["handle"]?.stringValue }
}

public actor ProsperExtensionSession {
    public enum State: Sendable, Equatable {
        case idle
        case connecting
        case connected
        /// Waiting this many seconds (or for the broker's "host is back") before the next attempt.
        case waiting(seconds: Int)
        /// Three failed sends in a row. Final.
        case refused
        /// `stop()`. Final.
        case stopped
    }

    /// One live connection: its own client and the streams of the events the session subscribes to.
    public struct Connection: Sendable {
        public let client: ProsperExtensionClient
        public let streams: [Event: AsyncStream<Push>]
    }

    public static let refusedAfterFailedSends = 3

    private let connector: any ProsperExtensionConnector
    private let clock: any ProsperExtensionClock
    private let events: [Event]
    private let makeClient: @Sendable (any ProsperExtensionTransport) -> ProsperExtensionClient
    private var backoff = ReconnectBackoff()
    private var loop: Task<Void, Never>?
    private var link: (any ProsperExtensionLink)?
    private var client: ProsperExtensionClient?

    public private(set) var state: State = .idle
    /// Failed sends in a row (a transport error; a reply, even `ok:false`, resets it).
    public private(set) var failedSends = 0

    /// Each new connection, after its subscribe. The app re-pulls its feeds on each one.
    public nonisolated let connections: AsyncStream<Connection>
    private let connectionsContinuation: AsyncStream<Connection>.Continuation
    /// Every state change, in order. Ends at `.refused` or `.stopped`.
    public nonisolated let states: AsyncStream<State>
    private let statesContinuation: AsyncStream<State>.Continuation

    public init(connector: any ProsperExtensionConnector, clock: any ProsperExtensionClock = SystemExtensionClock(),
                events: [Event] = [],
                makeClient: @escaping @Sendable (any ProsperExtensionTransport) -> ProsperExtensionClient = {
                    ProsperExtensionClient(transport: $0)
                }) {
        self.connector = connector
        self.clock = clock
        self.events = events
        self.makeClient = makeClient
        (connections, connectionsContinuation) = AsyncStream.makeStream(of: Connection.self, bufferingPolicy: .unbounded)
        (states, statesContinuation) = AsyncStream.makeStream(of: State.self, bufferingPolicy: .unbounded)
    }

    /// Starts connecting. Does nothing once started, refused or stopped.
    public func start() {
        guard loop == nil, state == .idle else { return }
        loop = Task { await self.run() }
    }

    /// Ends the connection and the session. Final.
    public func stop() {
        guard state != .refused, state != .stopped else { return }
        loop?.cancel()
        endConnection()
        set(.stopped)
    }

    /// Sends `op` on the current connection. A transport failure counts toward `.refused`; any reply resets the count.
    public func call(_ op: Op, args: JSONValue = .object([:])) async throws -> JSONValue {
        switch state {
        case .refused: throw ProsperExtensionSessionError.refused
        case .stopped: throw ProsperExtensionSessionError.stopped
        default: break
        }
        guard let client else { throw ProsperExtensionSessionError.notConnected }
        do {
            let result = try await client.call(op, args: args)
            failedSends = 0
            return result
        } catch let e as ProsperExtensionError {
            failedSends = 0   // the host answered: the send itself went through
            throw e
        } catch {
            sendFailed()
            throw error
        }
    }

    /// #2672: `call` with typed args and result: the client's wrappers' types (`AnswerArgs` -> `AnswerDelivered`, ...)
    /// through the session's state checks and failed-send bookkeeping.
    public func call<A: Encodable & Sendable, R: Decodable & Sendable>(_ op: Op, _ args: A,
                                                                      as type: R.Type = R.self) async throws -> R {
        let raw: JSONValue
        do { raw = try WireCoder.json(args) } catch { throw ProsperExtensionError.badArgs("\(error)") }
        let result = try await call(op, args: raw)
        do { return try WireCoder.typed(type, from: result) } catch { throw ProsperExtensionError.badResult("\(error)") }
    }

    /// #2672: a `ProsperTerminalStream` on the current connection, with `call`'s state checks and failed-send
    /// bookkeeping. It ends with its connection: attach again on the next one.
    public func attachTerminal(session: String, cols: Int, rows: Int,
                               mode: TerminalMode = .passive) async throws -> ProsperTerminalStream {
        switch state {
        case .refused: throw ProsperExtensionSessionError.refused
        case .stopped: throw ProsperExtensionSessionError.stopped
        default: break
        }
        guard let client else { throw ProsperExtensionSessionError.notConnected }
        do {
            let stream = try await ProsperTerminalStream.attach(client: client, session: session, cols: cols, rows: rows,
                                                                mode: mode)
            failedSends = 0
            return stream
        } catch let e as ProsperExtensionError {
            failedSends = 0
            throw e
        } catch {
            sendFailed()
            throw error
        }
    }

    /// #2675: closes `file`'s handle here, then frees its slot on the host with `files.close {handle}` (`call`'s state
    /// checks and failed-send bookkeeping). The local close happens first and always, so a throw (not connected, a
    /// host error, a reply with no handle id: `badResult`) never leaves the descriptor open; a slot whose files.close
    /// did not reach the host is freed when this connection ends.
    @discardableResult
    public func close(_ file: FileOpenReply) async throws -> FilesClosed {
        try? file.handle?.close()
        guard let id = file.handleID, !id.isEmpty else {
            throw ProsperExtensionError.badResult("files.open answered no handle id")
        }
        let result = try await call(.filesClose, args: .object(["handle": .string(id)]))
        do { return try WireCoder.typed(FilesClosed.self, from: result) } catch {
            throw ProsperExtensionError.badResult("\(error)")
        }
    }

    /// #2668: `files.open {session, path}` through the current connection's `open(_:)`: the decoded result and, on
    /// success, the read-only handle (the caller closes it with `close(_:)`, #2675; Prosper counts it as open until
    /// then or until the connection ends, at most 8 per extension). State checks and failed-send bookkeeping are `call`'s: a transport failure counts toward
    /// `.refused`, any reply (even `ok:false`, thrown as `ProsperExtensionError.host`) resets the count.
    public func open(path: String, session: String) async throws -> FileOpenReply {
        switch state {
        case .refused: throw ProsperExtensionSessionError.refused
        case .stopped: throw ProsperExtensionSessionError.stopped
        default: break
        }
        guard let client, let link else { throw ProsperExtensionSessionError.notConnected }
        do {
            let request = await client.makeRequest(
                .filesOpen, args: .object(["session": .string(session), "path": .string(path)]))
            let answer = try await link.open(Envelope.request(request).encoded())
            // The host answered, so the send itself went through, `ok:false` or not (the catch below resets then).
            let result: JSONValue
            do {
                result = try ProsperExtensionClient.result(of: answer.reply, answering: request)
            } catch {
                try? answer.handle?.close()   // QA q1717: a handle beside an unusable reply is closed now, not at free
                throw error
            }
            failedSends = 0
            return FileOpenReply(result: result, handle: answer.handle)
        } catch let e as ProsperExtensionError {
            failedSends = 0
            throw e
        } catch {
            sendFailed()
            throw error
        }
    }

    // MARK: private

    private func run() async {
        while !Task.isCancelled, state != .refused, state != .stopped {
            set(.connecting)
            if let link = try? await connector.connect() {
                await serve(link)
                if state == .refused || state == .stopped || Task.isCancelled { return }
            }
            let seconds = backoff.take()
            set(.waiting(seconds: seconds))
            await pause(seconds)
        }
    }

    /// One connection: a new client, the subscribe, then wait for the end.
    private func serve(_ link: any ProsperExtensionLink) async {
        let fresh = makeClient(link)
        self.link = link
        self.client = fresh
        var streams: [Event: AsyncStream<Push>] = [:]
        var reached = true
        if !events.isEmpty {
            do {
                streams = try await fresh.subscribe(events)
            } catch is ProsperExtensionError {
                // The host answered (not_granted, unsupported): the connection is good, the streams are not there.
            } catch {
                reached = false
            }
        }
        if reached, state != .refused, state != .stopped {
            failedSends = 0
            backoff.reset()
            set(.connected)
            connectionsContinuation.yield(Connection(client: fresh, streams: streams))
            await link.closed()
        } else if !reached {
            sendFailed()
        }
        await fresh.close()
        if self.client === fresh {
            self.client = nil
            self.link = nil
        }
        link.cancel()
    }

    /// Waits `seconds` on the clock, or less when the broker says the host is back.
    private func pause(_ seconds: Int) async {
        let clock = self.clock, connector = self.connector
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await clock.sleep(seconds: seconds) }
            group.addTask { await connector.waitForHost() }
            await group.next()
            group.cancelAll()
        }
    }

    private func sendFailed() {
        failedSends += 1
        guard failedSends >= Self.refusedAfterFailedSends, state != .stopped else { return }
        loop?.cancel()
        endConnection()
        set(.refused)
    }

    private func endConnection() {
        link?.cancel()
        link = nil
        if let c = client { Task { await c.close() } }
        client = nil
    }

    private func set(_ new: State) {
        guard state != .refused, state != .stopped else { return }
        state = new
        statesContinuation.yield(new)
        if new == .refused || new == .stopped {
            statesContinuation.finish()
            connectionsContinuation.finish()
        }
    }
}

// MARK: - the XPC link and connector

/// Resumes a continuation once, from whichever XPC callback comes first.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    init(_ c: CheckedContinuation<T, Error>) { continuation = c }
    func resume(_ result: Result<T, Error>) {
        let c: CheckedContinuation<T, Error>? = lock.withLock { defer { continuation = nil }; return continuation }
        c?.resume(with: result)
    }
}

/// An endpoint crossing a Sendable boundary. NSXPCListenerEndpoint is immutable once made.
struct EndpointBox: @unchecked Sendable { let endpoint: NSXPCListenerEndpoint? }

/// A connection a cancellation handler invalidates (invalidate is safe from any thread).
struct ConnectionBox: @unchecked Sendable { let connection: NSXPCConnection }

public enum XPCLinkError: Error, Sendable, Equatable {
    case noProxy
    /// The broker has no endpoint: Prosper is not running.
    case noHost
    /// Prosper has no enabled record for this app.
    case notEnabled
}

/// The parts of NSXPCConnection the client pin drives, so a row can check the order with a fake.
protocol HostPinnedConnection: AnyObject {
    func setCodeSigningRequirement(_ requirement: String)
    func resume()
}

extension NSXPCConnection: HostPinnedConnection {}

/// #2654: the client side pins Prosper. Every connection a mode (b) client opens (the broker's Mach name, the front
/// endpoint, its own app's endpoint) carries a code requirement set before `resume()`, so a same-user process that
/// claimed the Mach name first, or handed out an endpoint of its own, is refused by the system before any message.
public enum ProsperHostPin {
    private static let log = Logger(subsystem: "eu.illegible.prosper.extensionkit", category: "xpc")

    /// A team id: ten uppercase letters or digits.
    static func validTeam(_ s: String) -> Bool {
        s.utf8.count == 10 && s.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) }
    }

    /// The requirement Prosper (`identifier` = its bundle id, the default) or its broker
    /// (`ProsperExtensionXPC.brokerIdentifier`) must meet. Route 1 signs every extension under Prosper's team, so with a
    /// team (Prosper's own, `pinnedTeam`) the client pins Apple's anchor, the identifier and that team. With no usable
    /// team (a DEBUG client) only the identifier is pinned.
    public static func requirement(team: String?, identifier: String = ProsperExtensionXPC.hostBundleID) -> String {
        let id = "identifier \"\(identifier)\""
        guard let team, validTeam(team) else { return id }
        return "anchor apple generic and \(id) and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// The team a client pins: Prosper's own (`ProsperExtensionXPC.hostTeamID`, whatever team signed the client, so an
    /// author's local build reaches the released Prosper) in a release-built client; none in a DEBUG client, which
    /// must also reach a local ad-hoc Prosper dev build.
    static func pinnedTeam(debug: Bool) -> String? { debug ? nil : ProsperExtensionXPC.hostTeamID }

    /// The team this client pins, read once. A DEBUG client logs one line saying the pin is identifier only.
    private static let team: String? = {
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        let team = ProsperHostPin.pinnedTeam(debug: debug)
        if team == nil {
            ProsperHostPin.log.notice("a DEBUG build of this app: Prosper and its broker are pinned by identifier only")
        }
        return team
    }()

    /// What Prosper must meet on the front and on this app's endpoint.
    public static var current: String { requirement(team: team) }

    /// What the broker must meet on its Mach name.
    public static var broker: String { requirement(team: team, identifier: ProsperExtensionXPC.brokerIdentifier) }

    /// Sets the requirement, then resumes: the system checks the peer before any message goes out.
    static func pinAndResume(_ c: HostPinnedConnection, requirement: String) {
        c.setCodeSigningRequirement(requirement)
        c.resume()
    }
}

/// One XPC connection to the endpoint Prosper serves this app's record on.
public final class XPCExtensionLink: NSObject, ProsperExtensionLink, ProsperExtensionPushXPC, @unchecked Sendable {
    private let connection: NSXPCConnection
    public let pushes: AsyncStream<Data>
    private let pushContinuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var ended = false                                   // guarded by `lock`
    private var waiters: [CheckedContinuation<Void, Never>] = []   // guarded by `lock`

    /// `requirement` is what Prosper must meet (`ProsperHostPin.current` unless a caller pins otherwise).
    public init(endpoint: NSXPCListenerEndpoint, requirement: String = ProsperHostPin.current) {
        connection = NSXPCConnection(listenerEndpoint: endpoint)
        (pushes, pushContinuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        super.init()
        connection.remoteObjectInterface = NSXPCInterface(with: ProsperExtensionHostXPC.self)
        connection.exportedInterface = NSXPCInterface(with: ProsperExtensionPushXPC.self)
        connection.exportedObject = self   // the cycle ends at invalidate
        // An endpoint connection never comes back after an interruption: both end it.
        connection.interruptionHandler = { @Sendable [weak self] in self?.end() }
        connection.invalidationHandler = { @Sendable [weak self] in self?.end() }
        ProsperHostPin.pinAndResume(connection, requirement: requirement)
    }

    public func send(_ envelope: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            let once = ResumeOnce(c)
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                once.resume(.failure(error))
            } as? ProsperExtensionHostXPC
            guard let proxy else { once.resume(.failure(XPCLinkError.noProxy)); return }
            proxy.send(envelope) { once.resume(.success($0)) }
        }
    }

    /// #2631: a `files.open` request envelope through the host's `open(_:reply:)`: the reply envelope and, on
    /// success, a read-only FileHandle (nil on any error). Close the handle when done; Prosper counts it as open until
    /// `files.close` names its id (#2675) or this connection ends, at most 8 per extension.
    public func open(_ envelope: Data) async throws -> (reply: Data, handle: FileHandle?) {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<FileReply, Error>) in
            let once = ResumeOnce(c)
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                once.resume(.failure(error))
            } as? ProsperExtensionHostXPC
            guard let proxy else { once.resume(.failure(XPCLinkError.noProxy)); return }
            proxy.open(envelope) { data, handle in once.resume(.success(FileReply(reply: data, handle: handle))) }
        }.pair
    }

    /// files.open's answer across the continuation (FileHandle is not declared Sendable on every SDK).
    struct FileReply: @unchecked Sendable {
        let reply: Data
        let handle: FileHandle?
        var pair: (reply: Data, handle: FileHandle?) { (reply, handle) }
    }

    public func push(_ envelope: Data) { pushContinuation.yield(envelope) }

    public func closed() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if ended { return true }
                waiters.append(c)
                return false
            }
            if now { c.resume() }
        }
    }

    public func cancel() { connection.invalidate() }

    private func end() {
        let woken: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !ended else { return [] }
            ended = true
            defer { waiters.removeAll() }
            return waiters
        }
        pushContinuation.finish()
        connection.invalidate()
        for w in woken { w.resume() }
    }
}

/// Reaches Prosper through its broker: the broker's front endpoint, then the front's endpoint for `appBundleID`.
public final class XPCBrokerConnector: ProsperExtensionConnector, @unchecked Sendable {
    private let appBundleID: String

    public init(appBundleID: String = Bundle.main.bundleIdentifier ?? "") { self.appBundleID = appBundleID }

    public func connect() async throws -> any ProsperExtensionLink {
        let broker = NSXPCConnection(machServiceName: ProsperExtensionXPC.serviceName)
        broker.remoteObjectInterface = NSXPCInterface(with: ProsperBrokerClientXPC.self)
        ProsperHostPin.pinAndResume(broker, requirement: ProsperHostPin.broker)
        defer { broker.invalidate() }
        let front: EndpointBox = try await ask(broker, ProsperBrokerClientXPC.self) { p, done in
            p.endpoint { done(EndpointBox(endpoint: $0)) }
        }
        guard let frontEndpoint = front.endpoint else { throw XPCLinkError.noHost }
        let frontConnection = NSXPCConnection(listenerEndpoint: frontEndpoint)
        frontConnection.remoteObjectInterface = NSXPCInterface(with: ProsperExtensionFrontXPC.self)
        ProsperHostPin.pinAndResume(frontConnection, requirement: ProsperHostPin.current)
        defer { frontConnection.invalidate() }
        let app = appBundleID
        let mine: EndpointBox = try await ask(frontConnection, ProsperExtensionFrontXPC.self) { p, done in
            p.open(app: app) { done(EndpointBox(endpoint: $0)) }
        }
        guard let endpoint = mine.endpoint else { throw XPCLinkError.notEnabled }
        return XPCExtensionLink(endpoint: endpoint)
    }

    public func waitForHost() async {
        let broker = NSXPCConnection(machServiceName: ProsperExtensionXPC.serviceName)
        broker.remoteObjectInterface = NSXPCInterface(with: ProsperBrokerClientXPC.self)
        ProsperHostPin.pinAndResume(broker, requirement: ProsperHostPin.broker)
        defer { broker.invalidate() }
        // A cancelled wait invalidates the connection, whose error handler resumes the ask.
        let box = ConnectionBox(connection: broker)
        _ = await withTaskCancellationHandler {
            try? await ask(broker, ProsperBrokerClientXPC.self) {
                (p: ProsperBrokerClientXPC, done: @escaping @Sendable (Bool) -> Void) in
                p.waitForHost { _ in done(true) }
            }
        } onCancel: {
            box.connection.invalidate()
        }
    }

    private func ask<P, R: Sendable>(_ connection: NSXPCConnection, _ type: P.Type,
                                     _ body: @escaping (P, @escaping @Sendable (R) -> Void) -> Void) async throws -> R {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<R, Error>) in
            let once = ResumeOnce(c)
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
                once.resume(.failure(error))
            } as? P
            guard let proxy else { once.resume(.failure(XPCLinkError.noProxy)); return }
            body(proxy) { once.resume(.success($0)) }
        }
    }
}
