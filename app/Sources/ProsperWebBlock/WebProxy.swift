import Darwin
import Foundation
import Network
import os
import ProsperEngineKernel

/// #2819: the checking proxy of the web block (docs: entry #2800's trial). A page's web view sends every connection here as
/// `CONNECT name:port`. The proxy looks the name up itself, refuses this Mac and private networks, and dials the very address
/// it checked, so a name cannot mean one thing when checked and another when used. It never reads or ends TLS.
///
/// One run per instance: `start()` once, then `stop()` or let go of it; both end every connection.
package final class WebProxy: Sendable {
    package struct Endpoint: Sendable {
        package let host = "127.0.0.1"
        package let port: UInt16
        /// Random per instance. Any program on this Mac can reach the port; only the web view knows these.
        package let username, password: String
    }

    package struct Limits: Sendable {
        package var head = 10.0, lookup = 10.0, dial = 10.0, linger = 1.0
        /// Once one end of a tunnel is over: the longest time without a byte. With both open only `stuckWrite` counts.
        package var halfOpen = 30.0
        /// The longest time without a byte, either way, while the far end does not take a write. The page's end has no such
        /// limit: a paused video stops reading for as long as the person likes.
        ///
        /// Writes finish in steps of about 512 KB or more, and of about half the far end's receive buffer when that is larger
        /// (measured over loopback: 640 KB by default, 2 MB with a 4 MB buffer). So an upload slower than about 4 to 17 KB/s
        /// is cut here too, and with one end over, slower than about 17 to 69 KB/s (`halfOpen`), whatever makes it slow: the
        /// far end or the network. Not measured on a real slow network.
        package var stuckWrite = 120.0
        /// `connections`: a tunnel has two files and a refused connection that lingers one, so 256 can take 768 of the 1,024 of
        /// WebOpenFiles. The app keeps the 256 it had without the proxy.
        package var headBytes = 16 * 1024, pieceBytes = 64 * 1024, connections = 256, addresses = 8
        package init() {}
    }

    package enum Failure: Error { case alreadyUsed, stopped, noListener }

    private let core: WebProxyCore

    /// `onDeath` runs once, on the main queue, when the listener ends without `stop()`; every connection is closed by then.
    package init(parts: WebProxyParts, limits: Limits = Limits(), onDeath: @escaping @Sendable () -> Void = {}) {
        core = WebProxyCore(parts: parts, limits: limits, onDeath: onDeath)
    }

    package func start() async throws -> Endpoint {
        try await withCheckedThrowingContinuation { c in core.queue.async { self.core.start(c) } }
    }

    /// Done when it returns: nothing is dialled after it. Not to be called from inside one of the `WebProxyParts`.
    package func stop() { core.queue.sync { core.end() } }

    /// Connections open now, the refused ones that still linger included.
    package var openConnections: Int { core.queue.sync { core.peers.count } }

    deinit { core.queue.async { [core] in core.end() } }
}

/// #2832: how many files this process may have open. An app gets 256, and a tunnel takes two: near 120 tunnels nothing in the
/// app could open a file or a socket any more.
package struct WebOpenFiles: Sendable {
    /// The most that is safe: select() breaks on a file number of 1,024 and more.
    static let enough: rlim_t = 1024
    var read: @Sendable () -> rlimit?
    var write: @Sendable (rlimit) -> Void

    package static let live = WebOpenFiles(read: {
        var now = rlimit()
        return getrlimit(RLIMIT_NOFILE, &now) == 0 ? now : nil
    }, write: { new in
        var new = new
        setrlimit(RLIMIT_NOFILE, &new)   // refused: the old limit stays, and the proxy works with fewer pages
    })

    /// Never lowers the soft limit and never goes above the hard one. Programs the app starts afterwards inherit it.
    func raise() {
        guard var now = read() else { return }
        let wanted = min(Self.enough, now.rlim_max)
        guard now.rlim_cur < wanted else { return }
        now.rlim_cur = wanted
        write(now)
    }
}

/// Everything below runs on `queue`.
final class WebProxyCore: @unchecked Sendable {
    let queue = DispatchQueue(label: "web-proxy", qos: .userInitiated)
    let parts: WebProxyParts, limits: WebProxy.Limits
    let username = WebProxyCore.secret(), password = WebProxyCore.secret()
    var authorization: String { "Basic " + Data("\(username):\(password)".utf8).base64EncodedString() }
    private(set) var peers: [ObjectIdentifier: WebProxyPeer] = [:]
    private let onDeath: @Sendable () -> Void
    private var listener: NWListener?, starting: CheckedContinuation<WebProxy.Endpoint, any Error>?
    private var used = false, ended = false
    private static let log = EngineHost.current.log.logger(category: "WebProxy")

    init(parts: WebProxyParts, limits: WebProxy.Limits, onDeath: @escaping @Sendable () -> Void) {
        self.parts = parts; self.limits = limits; self.onDeath = onDeath
    }

    private static func secret() -> String {
        (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 36) }.joined()
    }

    /// Kinds and counts only: a StaticString cannot carry a host name, an address or a size.
    func note(_ kind: StaticString) { Self.log.info("\(kind, privacy: .public), open \(self.peers.count, privacy: .public)") }

    func start(_ c: CheckedContinuation<WebProxy.Endpoint, any Error>) {
        guard !ended else { return c.resume(throwing: WebProxy.Failure.stopped) }
        guard !used else { return c.resume(throwing: WebProxy.Failure.alreadyUsed) }
        used = true
        guard let l = try? parts.listen() else { end(); return c.resume(throwing: WebProxy.Failure.noListener) }
        listener = l; starting = c
        l.newConnectionHandler = { [weak self] in self?.accept($0) ?? $0.cancel() }
        l.stateUpdateHandler = { [weak self] in self?.listenerChanged($0) }
        l.start(queue: queue)
    }

    private func listenerChanged(_ state: NWListener.State) {
        guard !ended else { return }
        switch state {
        case .ready:
            guard let port = listener?.port?.rawValue, let c = starting else { return }
            starting = nil
            c.resume(returning: .init(port: port, username: username, password: password))
        case .waiting, .failed, .cancelled:
            let running = starting == nil
            note("listener ended")
            end(.noListener)
            if running { DispatchQueue.main.async(execute: onDeath) }
        default: break
        }
    }

    func end(_ why: WebProxy.Failure = .stopped) {
        ended = true
        listener?.cancel(); listener = nil
        starting?.resume(throwing: why); starting = nil
        for p in Array(peers.values) { p.close() }
    }

    private func accept(_ c: NWConnection) {
        // Past the limit a caller still gets its 503, but only as many of those at once as real ones.
        guard !ended, peers.count < limits.connections * 2 else { return c.cancel() }
        let peer = WebProxyPeer(core: self, client: c), full = peers.count >= limits.connections
        peers[ObjectIdentifier(peer)] = peer
        c.start(queue: queue)
        if full { peer.refuse(503, "too many connections") } else { peer.begin() }
    }

    func forget(_ p: WebProxyPeer) { peers[ObjectIdentifier(p)] = nil }
}

/// One client connection, from its head to the end of its tunnel.
final class WebProxyPeer: @unchecked Sendable {
    private unowned let core: WebProxyCore
    private let client: NWConnection
    private var server: NWConnection?
    private var head = Data(), left: ArraySlice<WebProxyAddress> = [], port: UInt16 = 0
    private var closed = false, dialled = false, finished = 0
    /// `lastByte` counts from `oneEnded()` on, and while `stuck` runs.
    private var ending = false, lastByte = DispatchTime.now()
    /// Runs only while a write to the far end is pending.
    private var stuck: (any DispatchSourceTimer)?
    /// The connections with a write that was not taken yet.
    private var writing: Set<ObjectIdentifier> = []
    /// Goes up with every wait, so an answer to an earlier one (a late lookup, a second state) finds itself out of date.
    private var step = 0

    init(core: WebProxyCore, client: NWConnection) { self.core = core; self.client = client }

    func close() {
        guard !closed else { return }
        closed = true; step += 1
        stuck?.cancel(); stuck = nil
        // `cancel` waits for a write that was not taken yet: its socket would stay open for as long as the far side does not read.
        for c in [client, server].compactMap({ $0 }) {
            if writing.contains(ObjectIdentifier(c)) { c.forceCancel() } else { c.cancel() }
        }
        core.forget(self)
    }

    /// Starts a wait; `late` runs unless another wait or the end comes first.
    private func wait(_ seconds: Double, _ late: @escaping @Sendable (WebProxyPeer) -> Void) -> Int {
        step += 1
        let mine = step
        core.queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if let self, self.step == mine { late(self) }
        }
        return mine
    }

    func begin() {
        _ = wait(core.limits.head) { $0.refuse(400, "head too slow") }
        readHead()
    }

    private func readHead() {
        let mine = step
        client.receive(minimumIncompleteLength: 1, maximumLength: core.limits.headBytes) { [weak self] data, _, fin, error in
            guard let self, self.step == mine else { return }
            self.head += data ?? Data()
            let end = self.head.range(of: Data("\r\n\r\n".utf8))
            if (end?.upperBound ?? self.head.count) > self.core.limits.headBytes { return self.refuse(400, "head too big") }
            guard let end else { return fin || error != nil ? self.close() : self.readHead() }
            let request = WebProxyRequest.parse(self.head[..<end.lowerBound], authorization: self.core.authorization)
            self.head = Data(self.head[end.upperBound...])   // what came right behind it belongs to the tunnel
            switch request {
            case .success(let r): self.lookUp(r)
            case .failure(let no): self.refuse(no.rawValue, "request refused")
            }
        }
    }

    private func lookUp(_ r: WebProxyRequest) {
        port = r.port
        let mine = wait(core.limits.lookup) { $0.refuse(504, "lookup too slow") }
        core.parts.resolve(r.host) { [weak self, queue = core.queue] found in
            queue.async { [weak self] in
                guard let self, self.step == mine else { return }
                if found.isEmpty { return self.refuse(502, "name not found") }
                self.left = found[...]
                self.dialNext()
            }
        }
    }

    /// The next address that passes, read against this Mac's own networks as they are now.
    private func dialNext() {
        server?.cancel(); server = nil
        guard let own = core.parts.own() else { return refuse(403, "own addresses unknown") }
        left = WebProxyAddress.choose(left, own: own, most: core.limits.addresses)[...]
        while let a = left.popFirst() {
            dialled = true
            guard let s = core.parts.dial(a, port) else { continue }
            server = s
            let mine = wait(core.limits.dial) { $0.dialNext() }
            s.stateUpdateHandler = { [weak self] state in
                guard let self, self.step == mine else { return }
                switch state {
                case .ready: self.checkDirect(s, mine)
                case .waiting, .failed, .cancelled: self.dialNext()
                default: break
                }
            }
            return s.start(queue: core.queue)
        }
        if dialled { refuse(502, "no address answered") } else { refuse(403, "no public address") }
    }

    /// `preferNoProxies` is only a preference: a connection that went through a system proxy is dropped before any page byte.
    private func checkDirect(_ s: NWConnection, _ mine: Int) {
        s.requestEstablishmentReport(queue: core.queue) { [weak self] report in
            guard let self, self.step == mine else { return }
            guard let report, !report.usedProxy else { return self.dialNext() }
            self.step += 1
            // An end that breaks while nothing is read from it or written to it (the other one is slow) shows only here.
            // What it had sent may still be on its way, so this is one end over, not both.
            for c in [s, self.client] {
                c.stateUpdateHandler = { [weak self] state in
                    if case .failed = state { self?.oneEnded() }
                }
            }
            self.send(Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8), to: self.client) { me in
                me.write(me.head, from: me.client, to: s, last: false)
                me.head = Data()
                me.copy(from: s, to: me.client)
            }
        }
    }

    /// One piece at a time: the next is read only after this one was written, so a slow reader slows the sender down.
    private func copy(from: NWConnection, to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: core.limits.pieceBytes) { [weak self] data, _, fin, error in
            guard let self, !self.closed else { return }
            if error != nil { return self.close() }
            self.lastByte = .now()
            self.write(data ?? Data(), from: from, to: to, last: fin)
        }
    }

    private func write(_ data: Data, from: NWConnection, to: NWConnection, last: Bool) {
        if last {   // the other direction stays open until its own end
            oneEnded()
            return send(data, to: to, last: true) { me in
                me.finished += 1
                if me.finished == 2 { me.close() }
            }
        }
        if data.isEmpty { return copy(from: from, to: to) }
        send(data, to: to) { $0.copy(from: from, to: to) }
    }

    /// Counts from the end that was read, not from the one that was passed on: a far side that stopped reading never takes it.
    private func oneEnded() {
        guard !closed, !ending else { return }
        ending = true; lastByte = .now()
        closeWhenSilent()
    }

    /// One timer at a time, however many pieces pass. The clock stands still while the Mac sleeps.
    private func closeWhenSilent() {
        core.queue.asyncAfter(deadline: lastByte + core.limits.halfOpen) { [weak self] in
            guard let self, !self.closed else { return }
            if self.lastByte + self.core.limits.halfOpen > .now() { self.closeWhenSilent() } else { self.close() }
        }
    }

    /// While the far end does not take a write, the page's end is not read, so its close is not seen; and a far end that lives
    /// answers the keepalive probes. Nothing but this ends such a tunnel. With one end over too, the shorter limit comes first.
    private func limitWrite() {
        let t = DispatchSource.makeTimerSource(queue: core.queue), limit = core.limits.stuckWrite
        t.setEventHandler { [weak self] in
            guard let self, let t = self.stuck else { return }
            let end = self.lastByte + limit
            if end > .now() { t.schedule(deadline: end) } else { self.close() }
        }
        t.schedule(deadline: .now() + limit)
        stuck = t
        t.activate()
    }

    /// One context for the whole stream: a `.finalMessage` would wait for ever behind unfinished `.defaultMessage` pieces.
    private func send(_ data: Data, to c: NWConnection, last: Bool = false, _ then: @escaping @Sendable (WebProxyPeer) -> Void) {
        let id = ObjectIdentifier(c), far = c === server
        writing.insert(id)
        if far { limitWrite() }
        c.send(content: data.isEmpty ? nil : data, contentContext: .defaultStream, isComplete: last,
               completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            self.lastByte = .now()
            self.writing.remove(id)
            if far { self.stuck?.cancel(); self.stuck = nil }
            if error != nil { self.close() } else { then(self) }
        })
    }

    /// Answers and closes. It reads on for a moment first: closing with unread bytes would reset the answer away.
    func refuse(_ status: Int, _ kind: StaticString) {
        if status != 407 { core.note(kind) }   // WebKit asks without the credential first, on every connection
        server?.cancel(); server = nil
        _ = wait(core.limits.linger) { $0.close() }
        let more = status == 407 ? "Proxy-Authenticate: Basic realm=\"web\"\r\n" : ""
        send(Data("HTTP/1.1 \(status) Refused\r\n\(more)Content-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: client, last: true) {
            $0.drain()
        }
    }

    private func drain() {
        client.receive(minimumIncompleteLength: 1, maximumLength: core.limits.pieceBytes) { [weak self] _, _, fin, error in
            guard let self, !self.closed else { return }
            if fin || error != nil { self.close() } else { self.drain() }
        }
    }
}
