import Darwin
import Foundation
import Network
import os

/// #2819: the checking proxy of the web block (docs: entry #2800's trial). A page's web view sends every connection here as
/// `CONNECT name:port`. The proxy looks the name up itself, refuses this Mac and private networks, and dials the very address
/// it checked, so a name cannot mean one thing when checked and another when used. It never reads or ends TLS.
///
/// One run per instance: `start()` once, then `stop()` or let go of it; both end every connection and every port.
///
/// #2847: each block has a port of its own (`openPort`). The system keeps 128 new connections for one port and resets the rest
/// before anything here sees them: 480 at once lost 180 to 235 at one port and none at twelve. Limits, places and password are
/// one for all ports. No block uses the port of `start()`: its end is the end of the proxy.
///
/// It writes nothing to the log (#2854). Any program of this user can read that, and the proxy runs only for pages and does not
/// know which of them an agent may know of: any line of it, also one of a refused request, would tell that a page is open.
/// WebBlocks writes the end of a port, of the proxy and of a load, for the blocks that are no secret.
package final class WebProxy: Sendable {
    package struct Endpoint: Sendable {
        package let host = "127.0.0.1"
        package let port: UInt16
        /// Random per instance. Any program on this Mac can reach the port; only the web view knows these.
        package let username, password: String
    }

    package struct Limits: Sendable {
        /// `head` is for both heads of a connection, the one without the password and the one with it. `place`: the longest wait
        /// for one of the `connections`.
        package var head = 10.0, place = 15.0, lookup = 10.0, dial = 10.0, linger = 1.0
        /// A tunnel without a byte for so long gives its place to a request in line, the longest silent one first. Otherwise one
        /// page with 300 requests that nobody answers holds all 256 (measured). With no line a silent tunnel has no limit.
        /// WebKit sends a GET that was cut again, up to three times measured, so a cut long poll comes back to the line and to
        /// its server. A POST is not sent again.
        package var silent = 3.0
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
        /// `connections`: those with the right password that look a name up, dial or are a tunnel. Every other one has no place
        /// among them (#2845): it waits for one, or did not show the password yet, or was refused. `all` counts these too. A
        /// tunnel has two files and every other connection one, so both can take 768 of the 1,024 of WebOpenFiles. The app
        /// keeps the 256 it had without the proxy.
        package var headBytes = 16 * 1024, pieceBytes = 64 * 1024, connections = 256, all = 512, addresses = 8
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

    /// A port for one block. `onEnd` runs once, on the main queue, when the port ends without `close()` or `stop()`; the proxy
    /// goes on then, and so do the connections that came through it.
    /// #2922: with `names` only those hosts are looked up and dialled, on port 443; every other request gets the 403 of a private
    /// address. The names are in lower case and without a dot at the end; any other spelling matches nothing. nil: every host.
    package func openPort(names: Set<String>? = nil, onEnd: @escaping @Sendable (WebProxyPort) -> Void) async throws -> WebProxyPort {
        let list = WebProxyNames(names)
        return try await withCheckedThrowingContinuation { c in core.queue.async { self.core.openPort(list, onEnd, c) } }
    }

    /// Done when it returns: nothing is dialled after it. Not to be called from inside one of the `WebProxyParts`.
    package func stop() { core.queue.sync { core.end() } }

    /// Connections open now, those without a place included.
    package var openConnections: Int { core.queue.sync { core.peers.count } }
    /// Those that have one of the `Limits.connections`.
    package var places: Int { core.queue.sync { core.placed.count } }
    /// Those in line for one.
    var inLine: Int { core.queue.sync { core.waiting.count } }

    deinit { core.queue.async { [core] in core.end() } }
}

/// #2922: the hosts one port takes, or nil for every host. Its connections hold it too, so the list also counts for one that
/// arrives while the port closes. The names never go to a log, an error or a perf record.
final class WebProxyNames: Sendable {
    private let names: OSAllocatedUnfairLock<Set<String>?>
    init(_ names: Set<String>?) { self.names = OSAllocatedUnfairLock(initialState: names) }
    var now: Set<String>? { names.withLock { $0 } }
    /// Never wider: a name that is not in the list now does not come in.
    func narrow(to new: Set<String>) { names.withLock { $0 = $0?.intersection(new) ?? new } }
}

/// #2847: the listening port of one block. Its owner closes it.
package final class WebProxyPort: Sendable {
    package let at: WebProxy.Endpoint
    private let core: WebProxyCore, listener: Int
    let names: WebProxyNames
    private let state = OSAllocatedUnfairLock(initialState: (isOver: false, refused: 0))

    init(at: WebProxy.Endpoint, core: WebProxyCore, listener: Int, names: WebProxyNames) {
        (self.at, self.core, self.listener, self.names) = (at, core, listener, names)
    }

    /// Nothing listens there any more, or soon: another program may get it.
    package var isOver: Bool { state.withLock { $0.isOver } }
    /// The requests that waited for a place in vain (503) and the connections there was no room for.
    package var refused: Int { state.withLock { $0.refused } }

    /// Connections that came through it go on until WebKit or their limits end them: to cut one in the middle of its question
    /// for the password could make macOS ask the person.
    package func close() { core.queue.async { [self] in core.closePort(listener) } }

    /// #2922, a landing after a sign-in: from now on only those of its names that are in `names` too, and every connection to another host is cut, a tunnel as well
    /// as one that waits, looks up or dials. One that did not show the password yet is left alone, or macOS could ask the person
    /// for it; it meets the new list when it does. When this returns nothing more passes, either way, to or from a host that is
    /// not listed: only then remove cookies and storage. Also works after `close()`; an empty list cuts everything.
    /// Returns how many it cut.
    @discardableResult
    package func narrow(to names: Set<String>) async -> Int {
        await withCheckedContinuation { c in core.queue.async { [self] in c.resume(returning: core.narrow(self.names, to: names)) } }
    }

    /// #2921, the end of a sign-in: `narrow(to: [])` and then `close()`, which alone leaves tunnels open. New requests are refused from
    /// this call on; the tunnels are cut on the proxy's queue, before the port closes.
    func cut() {
        names.narrow(to: [])
        core.queue.async { [self] in
            _ = core.narrow(names, to: [])
            core.closePort(listener)
        }
    }

    /// #3591: told the host of each request that had the right password, for port 443, and is not on the list. Of a sign-in only. On the proxy's queue.
    private let missing = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)
    func onMissing(_ told: @escaping @Sendable (String) -> Void) { missing.withLock { $0 = told } }
    func misses(_ host: String) { missing.withLock { $0 }?(host) }

    func ends() { state.withLock { $0.isOver = true } }
    func refuses() { state.withLock { $0.refused += 1 } }

    /// #3224: the hosts that could not be reached since `forgets`, the newest of at most 100: a page can ask for any number.
    private let troubles = OSAllocatedUnfairLock(initialState: [(host: String, why: WebTrouble)]())
    func trouble(with host: String?) -> WebTrouble? { troubles.withLock { $0.last { $0.host == host }?.why } }
    func forgets() { troubles.withLock { $0 = [] } }
    func fails(_ host: String, _ why: WebTrouble) { troubles.withLock { $0 = ($0.filter { $0.host != host } + [(host, why)]).suffix(100) } }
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

/// Everything below runs on `queue`, but for the two handlers of the listener.
final class WebProxyCore: @unchecked Sendable {
    let queue = DispatchQueue(label: "web-proxy", qos: .userInitiated)
    private let arrivals = DispatchQueue(label: "web-proxy-arrivals", qos: .userInitiated)
    let parts: WebProxyParts, limits: WebProxy.Limits
    let username = WebProxyCore.secret(), password = WebProxyCore.secret()
    var authorization: String { "Basic " + Data("\(username):\(password)".utf8).base64EncodedString() }
    private(set) var peers: [ObjectIdentifier: WebProxyPeer] = [:]
    /// Every peer is in one of these. `spare`: no right password yet, or refused; oldest first, and the first to go when a new
    /// connection needs the room, so a program without the password never keeps a page out. One between its
    /// 407 and its password has no exception: with one, a stranger that keeps dialling kept most asks out (measured, #2873).
    /// `waiting`: in line for a place.
    private(set) var placed: Set<ObjectIdentifier> = []
    private var spare: [WebProxyPeer] = []
    private(set) var waiting: [WebProxyPeer] = []
    private let onDeath: @Sendable () -> Void
    private var listener: NWListener?, starting: CheckedContinuation<WebProxy.Endpoint, any Error>?
    private var used = false, ended = false, looking = false
    /// The ports of the blocks. `port` is nil until it listens; until then `starting` waits.
    private struct Door {
        let listener: NWListener, names: WebProxyNames, onEnd: @Sendable (WebProxyPort) -> Void
        var starting: CheckedContinuation<WebProxyPort, any Error>?, port: WebProxyPort?
    }
    /// By a number, never by the listener's address: a new listener can get the address of one that is gone, and the late news
    /// of the old one would then close the new port. 0 is the proxy's own listener.
    private var doors: [Int: Door] = [:], lastDoor = 0

    init(parts: WebProxyParts, limits: WebProxy.Limits, onDeath: @escaping @Sendable () -> Void) {
        self.parts = parts; self.limits = limits; self.onDeath = onDeath
    }

    private static func secret() -> String {
        (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 36) }.joined()
    }

    func start(_ c: CheckedContinuation<WebProxy.Endpoint, any Error>) {
        guard !ended else { return c.resume(throwing: WebProxy.Failure.stopped) }
        guard !used else { return c.resume(throwing: WebProxy.Failure.alreadyUsed) }
        used = true
        guard let l = try? parts.listen() else { end(); return c.resume(throwing: WebProxy.Failure.noListener) }
        listener = l; starting = c
        listen(l, 0, WebProxyNames(nil)) { $0.listenerChanged($1) }
    }

    private func listen(_ l: NWListener, _ id: Int, _ names: WebProxyNames,
                        _ changed: @escaping @Sendable (WebProxyCore, NWListener.State) -> Void) {
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return c.cancel() }
            queue.async { self.accept(c, self.doors[id]?.port, names) }
        }
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            queue.async { changed(self, state) }
        }
        l.start(queue: arrivals)   // `queue` can be behind
    }

    func openPort(_ names: WebProxyNames, _ onEnd: @escaping @Sendable (WebProxyPort) -> Void,
                  _ c: CheckedContinuation<WebProxyPort, any Error>) {
        guard !ended else { return c.resume(throwing: WebProxy.Failure.stopped) }
        guard let l = try? parts.listen() else { return c.resume(throwing: WebProxy.Failure.noListener) }
        lastDoor += 1
        let id = lastDoor
        doors[id] = Door(listener: l, names: names, onEnd: onEnd, starting: c)
        listen(l, id, names) { $0.portChanged(id, $1) }
    }

    private func portChanged(_ id: Int, _ state: NWListener.State) {
        guard let door = doors[id] else { return }   // closed
        switch state {
        case .ready:
            guard let c = door.starting, let number = door.listener.port?.rawValue else { return }
            let port = WebProxyPort(at: .init(port: number, username: username, password: password), core: self, listener: id, names: door.names)
            doors[id]?.port = port
            doors[id]?.starting = nil
            c.resume(returning: port)
        case .waiting, .failed, .cancelled:
            closePort(id, .noListener)
            if let port = door.port { DispatchQueue.main.async { door.onEnd(port) } }
        default: break
        }
    }

    func closePort(_ id: Int, _ why: WebProxy.Failure = .stopped) {
        guard let door = doors.removeValue(forKey: id) else { return }
        door.port?.ends()
        door.listener.cancel()
        door.starting?.resume(throwing: why)
    }

    /// #2922: in one turn. Those in line go first: the place of a tunnel that is cut goes to the first in line, which would be
    /// looked up at once.
    func narrow(_ list: WebProxyNames, to names: Set<String>) -> Int {
        list.narrow(to: names)
        let gone = peers.values.filter(\.isUnlisted), line = Set(waiting.map(ObjectIdentifier.init))
        for p in gone where line.contains(ObjectIdentifier(p)) { p.close() }
        for p in gone { p.close() }
        return gone.count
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
            end(.noListener)
            if running { DispatchQueue.main.async(execute: onDeath) }
        default: break
        }
    }

    func end(_ why: WebProxy.Failure = .stopped) {
        ended = true
        listener?.cancel(); listener = nil
        starting?.resume(throwing: why); starting = nil
        for id in Array(doors.keys) { closePort(id, why) }
        for p in Array(peers.values) { p.close() }
    }

    private func accept(_ c: NWConnection, _ door: WebProxyPort?, _ names: WebProxyNames) {
        if peers.count >= limits.all { spare.first?.close() }
        guard !ended, peers.count < limits.all else {
            door?.refuses()
            return c.cancel()
        }
        let peer = WebProxyPeer(core: self, client: c, door: door, names: names)
        peers[ObjectIdentifier(peer)] = peer
        spare.append(peer)
        c.start(queue: queue)
        peer.begin()
    }

    /// It has the right password.
    func admit(_ p: WebProxyPeer) {
        leave(p)
        if placed.count < limits.connections {
            placed.insert(ObjectIdentifier(p))
            p.lookUp()
        } else {
            waiting.append(p)
            p.waitForPlace()
            endSilent()
        }
        changed()
    }

    /// It is refused: it only lingers now, and its place is free.
    func release(_ p: WebProxyPeer) {
        leave(p)
        spare.append(p)
        changed()
    }

    func forget(_ p: WebProxyPeer) {
        leave(p)
        peers[ObjectIdentifier(p)] = nil
        changed()
    }

    private func leave(_ p: WebProxyPeer) {
        placed.remove(ObjectIdentifier(p))
        spare.removeAll { $0 === p }
        waiting.removeAll { $0 === p }
    }

    /// Looks again while there is a line, which is `limits.place` at most for each request in it.
    private func endSilent() {
        guard !ended, !waiting.isEmpty else { return }
        let now = DispatchTime.now()
        let silent = placed.compactMap { peers[$0] }.filter { $0.open && $0.lastByte + limits.silent <= now }
        for p in silent.sorted(by: { $0.lastByte < $1.lastByte }).prefix(waiting.count) { p.close() }
        guard !waiting.isEmpty, !looking else { return }
        looking = true
        queue.asyncAfter(deadline: .now() + min(0.5, limits.silent)) { [weak self] in
            self?.looking = false
            self?.endSilent()
        }
    }

    /// Hands out the places that are free.
    private func changed() {
        guard !ended else { return }
        while placed.count < limits.connections, !waiting.isEmpty {
            let next = waiting.removeFirst()
            placed.insert(ObjectIdentifier(next))
            next.lookUp()
        }
    }
}

/// One client connection, from its head to the end of its tunnel.
final class WebProxyPeer: @unchecked Sendable {
    private unowned let core: WebProxyCore
    private let client: NWConnection
    /// The block's port it came through.
    private let door: WebProxyPort?
    let names: WebProxyNames
    private var server: NWConnection?
    private var head = Data(), left: ArraySlice<WebProxyAddress> = [], port: UInt16 = 0
    private var closed = false, dialled = false, finished = 0
    private var request: WebProxyRequest?
    /// Of the request, also after it was looked up.
    private var host = ""
    /// `asked`: it got its 407. `watching`: a read of the page's end is out since `waitForPlace()`. `open`: it is a tunnel.
    private var asked = false, watching = false
    private(set) var open = false
    /// `lastByte` counts from `oneEnded()` on, while `stuck` runs, and while others wait for a place.
    private var ending = false
    private(set) var lastByte = DispatchTime.now()
    /// Runs only while a write to the far end is pending.
    private var stuck: (any DispatchSourceTimer)?
    /// The connections with a write that was not taken yet.
    private var writing: Set<ObjectIdentifier> = []
    /// Goes up with every wait, so an answer to an earlier one (a late lookup, a second state) finds itself out of date.
    private var step = 0

    init(core: WebProxyCore, client: NWConnection, door: WebProxyPort?, names: WebProxyNames) {
        self.core = core; self.client = client; self.door = door; self.names = names
    }

    /// #2922: past its password, and its host is not in the list of its port, or no longer.
    var isUnlisted: Bool { !host.isEmpty && !WebProxyRequest.isListed(host, port, in: names.now) }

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
        _ = wait(core.limits.head) { $0.asked ? $0.close() : $0.refuse(400) }
        readHead()
    }

    private func readHead() {
        let mine = step
        client.receive(minimumIncompleteLength: 1, maximumLength: core.limits.headBytes) { [weak self] data, _, fin, error in
            guard let self, self.step == mine else { return }
            self.head += data ?? Data()
            self.takeHead(over: fin || error != nil)
        }
    }

    private func takeHead(over: Bool) {
        let end = self.head.range(of: Data("\r\n\r\n".utf8))
        if (end?.upperBound ?? self.head.count) > self.core.limits.headBytes { return self.refuse(400) }
        guard let end else { return over ? close() : readHead() }
        let whole = self.head[..<end.lowerBound]
        let request = WebProxyRequest.parse(whole, authorization: self.core.authorization, names: self.names.now)
        self.head = Data(self.head[end.upperBound...])   // what came right behind it belongs to the tunnel
        switch request {
        case .success(let r):
            (self.request, self.host, self.port) = (r, r.host, r.port)
            core.admit(self)
        case .failure(.credential) where !asked: askForPassword()
        case .failure(let no):
            // #3591: only the list refused it. Without the right password it is none of a page, so nothing is told.
            if let door, no == .forbidden, case .success(let r) = WebProxyRequest.parse(whole, authorization: core.authorization), r.port == 443 { door.misses(r.host) }
            self.refuse(no == .credential ? 403 : no.rawValue)
        }
    }

    /// WebKit asks without the password first, on every connection, and sends it on the same one when the 407 leaves it open
    /// (#2845). Only one 407 for each connection: a second one could make macOS ask the person.
    private func askForPassword() {
        asked = true
        send(Data("HTTP/1.1 407 Refused\r\nProxy-Authenticate: Basic realm=\"web\"\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n".utf8), to: client) {
            $0.takeHead(over: false)
        }
    }

    /// The page's end is read meanwhile, or a page that left would keep its place in the line. One piece at most.
    func waitForPlace() {
        _ = wait(core.limits.place) {
            $0.door?.refuses()
            $0.refuse(503)
        }
        guard head.isEmpty else { return }
        watching = true
        client.receive(minimumIncompleteLength: 1, maximumLength: core.limits.headBytes) { [weak self] data, _, fin, error in
            guard let self, !self.closed else { return }
            self.watching = false
            if self.open, let server = self.server { return self.took(data, fin, error, from: self.client, to: server) }
            if error != nil || fin && self.request != nil { return self.close() }
            self.head += data ?? Data()
        }
    }

    func lookUp() {
        guard let r = request else { return close() }
        request = nil
        let mine = wait(core.limits.lookup) { $0.refuse(504, .late) }
        core.parts.resolve(r.host) { [weak self, queue = core.queue] found in
            queue.async { [weak self] in
                guard let self, self.step == mine else { return }
                if found.isEmpty { return self.refuse(502, .noSite) }
                self.left = found[...]
                self.dialNext()
            }
        }
    }

    /// The next address that passes, read against this Mac's own networks as they are now.
    private func dialNext() {
        server?.cancel(); server = nil
        guard let own = core.parts.own() else { return refuse(403) }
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
        if dialled { refuse(502, .unreached) } else { refuse(403) }
    }

    /// `preferNoProxies` is only a preference: a connection that went through a system proxy is dropped before any page byte.
    private func checkDirect(_ s: NWConnection, _ mine: Int) {
        s.requestEstablishmentReport(queue: core.queue) { [weak self] report in
            guard let self, self.step == mine else { return }
            guard let report, !report.usedProxy else { return self.dialNext() }
            if self.isUnlisted { return self.refuse(403) }   // #2922: `narrow` cuts it already; asked again before a byte can pass
            self.step += 1
            // An end that breaks while nothing is read from it or written to it (the other one is slow) shows only here.
            // What it had sent may still be on its way, so this is one end over, not both.
            for c in [s, self.client] {
                c.stateUpdateHandler = { [weak self] state in
                    if case .failed = state { self?.oneEnded() }
                }
            }
            self.send(Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8), to: self.client) { me in
                (me.open, me.lastByte) = (true, .now())
                me.write(me.head, from: me.client, to: s, last: false)
                me.head = Data()
                me.copy(from: s, to: me.client)
            }
        }
    }

    /// One piece at a time: the next is read only after this one was written, so a slow reader slows the sender down.
    private func copy(from: NWConnection, to: NWConnection) {
        if from === client, watching { return }   // that read is still out, and its answer comes to `took` too
        from.receive(minimumIncompleteLength: 1, maximumLength: core.limits.pieceBytes) { [weak self] data, _, fin, error in
            self?.took(data, fin, error, from: from, to: to)
        }
    }

    private func took(_ data: Data?, _ fin: Bool, _ error: NWError?, from: NWConnection, to: NWConnection) {
        guard !closed else { return }
        if error != nil { return close() }
        lastByte = .now()
        write(data ?? Data(), from: from, to: to, last: fin)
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
    /// `why` is known before the page can hear of it.
    func refuse(_ status: Int, _ why: WebTrouble = .other) {
        if !host.isEmpty { door?.fails(host, why) }
        server?.cancel(); server = nil
        request = nil
        _ = wait(core.limits.linger) { $0.close() }
        send(Data("HTTP/1.1 \(status) Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: client, last: true) {
            $0.drain()
        }
        core.release(self)
    }

    private func drain() {
        client.receive(minimumIncompleteLength: 1, maximumLength: core.limits.pieceBytes) { [weak self] _, _, fin, error in
            guard let self, !self.closed else { return }
            if fin || error != nil { self.close() } else { self.drain() }
        }
    }
}
