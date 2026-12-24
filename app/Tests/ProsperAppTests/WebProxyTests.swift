import AppKit
import Network
@testable import ProsperWebBlock
import WebKit
import XCTest

/// #2819: the web block's proxy over real sockets. Every socket is on this Mac's loopback with a system-picked port; names, own
/// addresses and dialling are fakes, so nothing is looked up and no address a name "has" is ever contacted.
@MainActor
final class WebProxyTests: XCTestCase {
    private let queue = DispatchQueue(label: "web-proxy-tests")

    /// One end of a connection. Every read ends by itself: after `patience` the connection is cancelled.
    private final class Wire: @unchecked Sendable {
        let c: NWConnection
        private let queue: DispatchQueue
        private var buffer = Data()
        init(_ c: NWConnection, _ queue: DispatchQueue) { self.c = c; self.queue = queue; c.start(queue: queue) }

        func send(_ d: Data, fin: Bool = false) {
            c.send(content: d.isEmpty ? nil : d, contentContext: .defaultStream, isComplete: fin, completion: .contentProcessed { _ in })
        }
        func send(_ s: String, fin: Bool = false) { send(Data(s.utf8), fin: fin) }

        /// nil at the end of the stream, an error or a timeout.
        private func piece(_ patience: Double) async -> Data? {
            let late = DispatchWorkItem { [c] in c.cancel() }
            queue.asyncAfter(deadline: .now() + patience, execute: late)
            defer { late.cancel() }
            return await withCheckedContinuation { k in
                c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { d, _, _, _ in k.resume(returning: d.flatMap { $0.isEmpty ? nil : $0 }) }
            }
        }
        func read(_ n: Int, patience: Double = 15) async -> Data {
            while buffer.count < n, let d = await piece(patience) { buffer += d }
            defer { buffer = Data(buffer.dropFirst(n)) }
            return Data(buffer.prefix(n))
        }
        func text(_ n: Int) async -> String { String(decoding: await read(n), as: UTF8.self) }
        func rest() async -> String { String(decoding: await read(.max), as: UTF8.self) }
        func head() async -> String {
            while buffer.range(of: Data("\r\n\r\n".utf8)) == nil, let d = await piece(15) { buffer += d }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return "" }
            defer { buffer = Data(buffer[end.upperBound...]) }
            return String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        }
        /// The status line's number; the rest of the head is consumed.
        func status() async -> Int {
            let words = await head().split(separator: " ")
            return words.count > 1 ? Int(words[1]) ?? 0 : 0
        }
    }

    private final class Server: @unchecked Sendable {
        let listener: NWListener, arrivals: AsyncStream<Wire>
        private let into: AsyncStream<Wire>.Continuation
        init(_ queue: DispatchQueue) async throws {
            (arrivals, into) = AsyncStream.makeStream(of: Wire.self)
            listener = try WebProxyParts.loopbackListener()
            listener.newConnectionHandler = { [into] in into.yield(Wire($0, queue)) }
            let l = listener
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, any Error>) in
                l.stateUpdateHandler = { state in
                    switch state {
                    case .ready: l.stateUpdateHandler = nil; k.resume()
                    case .failed(let e): l.stateUpdateHandler = nil; k.resume(throwing: e)
                    default: break
                    }
                }
                l.start(queue: queue)
            }
            queue.asyncAfter(deadline: .now() + 60) { [into] in into.finish() }
        }
        var port: UInt16 { listener.port?.rawValue ?? 0 }
        func next() async throws -> Wire {
            var i = arrivals.makeAsyncIterator()
            let w = await i.next()
            return try XCTUnwrap(w, "nothing arrived")
        }
    }

    /// What names mean, which addresses are ours, and where a dialled address really leads.
    private final class World: @unchecked Sendable {
        /// `turnsOurs`: refused, and from then on this address is one of ours.
        enum Road { case server, refused, silent, proxied(NWParameters), samePort(NWParameters), turnsOurs(String) }
        private let lock = NSLock()
        private var _names: [String: [[String]]] = [:], _own: [WebProxyNetwork]? = [], _roads: [String: Road] = [:]
        private var _asked: [String] = [], _dialled: [String] = [], _late: [@Sendable () -> Void] = []
        var holdLookups = false
        let port: UInt16
        init(_ port: UInt16) { self.port = port }

        /// Each lookup takes the next answer; the last one stays.
        func name(_ n: String, _ answers: [String]...) { lock.withLock { _names[n] = answers } }
        func road(_ a: String, _ r: Road) { lock.withLock { _roads[a] = r } }
        func ours(_ a: [String]?) { lock.withLock { _own = a.map { $0.compactMap { WebProxyAddress($0) }.map { WebProxyNetwork($0) } } } }
        var asked: [String] { lock.withLock { _asked } }
        var dialled: [String] { lock.withLock { _dialled } }
        func answerHeldLookups() { for f in lock.withLock({ _late }) { f() } }

        func parts(listen: @escaping @Sendable () throws -> NWListener = WebProxyParts.loopbackListener) -> WebProxyParts {
            WebProxyParts(listen: listen, resolve: { [self] name, done in
                let found: [WebProxyAddress] = lock.withLock {
                    _asked.append(name)
                    var a = _names[name] ?? []
                    let now = a.first ?? []
                    if a.count > 1 { a.removeFirst(); _names[name] = a }
                    return now.compactMap { WebProxyAddress($0) }
                }
                if holdLookups { lock.withLock { _late.append { done(found) } } } else { done(found) }
            }, own: { [self] in lock.withLock { _own } }, dial: { [self] address, asked in
                let name = address.host.map { "\($0)" } ?? "?"
                let road = lock.withLock { () -> Road in _dialled.append("\(name) \(asked)"); return _roads[name] ?? .server }
                let to = NWEndpoint.Port(rawValue: port) ?? .any
                switch road {
                case .server: return NWConnection(host: "127.0.0.1", port: to, using: .toTestServer)
                case .samePort(let p): return NWConnection(host: "127.0.0.1", port: to, using: p)
                case .refused: return NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
                case .silent: return NWConnection(host: "127.0.0.1", port: to, using: .tls)   // the server never says hello back
                case .proxied(let p): return NWConnection(host: "proxied.test", port: 80, using: p)
                case .turnsOurs(let a):
                    ours([a])
                    return NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
                }
            })
        }
    }

    private struct Rig { let proxy: WebProxy, at: WebProxy.Endpoint, world: World, server: Server }

    private func rig(_ change: (inout WebProxy.Limits) -> Void = { _ in }, onDeath: @escaping @Sendable () -> Void = {}) async throws -> Rig {
        let server = try await Server(queue), world = World(server.port)
        world.name("page.test", ["198.51.100.1"])
        var limits = WebProxy.Limits()
        change(&limits)
        let proxy = WebProxy(parts: world.parts(), limits: limits, onDeath: onDeath)
        let at = try await proxy.start()
        addTeardownBlock { proxy.stop(); server.listener.cancel() }
        return Rig(proxy: proxy, at: at, world: world, server: server)
    }

    private func client(_ at: WebProxy.Endpoint, host: NWEndpoint.Host = "127.0.0.1") -> Wire {
        Wire(NWConnection(host: host, port: NWEndpoint.Port(rawValue: at.port) ?? .any, using: .toTestServer), queue)
    }
    private func head(_ target: String, _ at: WebProxy.Endpoint, extra: String = "") -> String {
        let secret = Data("\(at.username):\(at.password)".utf8).base64EncodedString()
        return "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\nProxy-Authorization: Basic \(secret)\r\n\(extra)\r\n"
    }
    private func ask(_ target: String, _ r: Rig) async -> Int {
        let c = client(r.at)
        c.send(head(target, r.at))
        let s = await c.status()
        c.c.cancel()
        return s
    }
    /// A tunnel to page.test: the page's end and the site's end.
    private func tunnel(_ r: Rig) async throws -> (Wire, Wire) {
        let c = client(r.at)
        c.send(head("page.test:443", r.at))
        let status = await c.status()
        XCTAssertEqual(status, 200)
        return (c, try await r.server.next())
    }
    private func until(_ what: @autoclosure () -> String, _ ok: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 where !ok() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(ok(), what(), file: file, line: line)
    }

    /// Everything sent to the main queue before this has run.
    private func mainQueue() async { await withCheckedContinuation { k in DispatchQueue.main.async { k.resume() } } }

    /// This process's connected sockets by their two ports, whoever holds them.
    private func sockets(_ which: (_ mine: UInt16, _ far: UInt16) -> Bool) -> [Int32] {
        func port(_ fd: Int32, _ name: (Int32, UnsafeMutablePointer<sockaddr>?, UnsafeMutablePointer<socklen_t>?) -> Int32) -> UInt16 {
            var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { name(fd, $0, &n) } }
            return ok == 0 && a.sin_family == UInt8(AF_INET) ? UInt16(bigEndian: a.sin_port) : 0
        }
        return (0..<4096).filter { fd in
            let far = port(fd, getpeername)
            return far != 0 && which(port(fd, getsockname), far)
        }
    }
    /// The proxy's two sockets of each tunnel: the accepted one and the dialled one.
    private func proxySockets(_ r: Rig) -> Int { sockets { $0 == r.at.port || $1 == r.server.port }.count }
    private func gone(_ r: Rig, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await until("\(r.proxy.openConnections) are still open", { r.proxy.openConnections == 0 }, file: file, line: line)
        try await until("\(proxySockets(r)) sockets are left", { proxySockets(r) == 0 }, file: file, line: line)
    }
    private func pause(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }

    // MARK: which address

    func testOnlyThePublicAddressOfANameIsDialled() async throws {
        let r = try await rig()
        r.world.name("mixed.test", ["10.0.0.1", "::1", "198.51.100.1"])
        let c = client(r.at)
        c.send(head("mixed.test:443", r.at) + "early")
        let s = try await r.server.next()
        let early = await s.text(5), status = await c.status()
        XCTAssertEqual(early, "early", "bytes right behind the head belong to the tunnel")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(r.world.dialled, ["198.51.100.1 443"])
        XCTAssertEqual(r.world.asked, ["mixed.test"])
    }

    func testANameThatTurnsPrivateIsJudgedOnEveryConnection() async throws {
        let r = try await rig()
        r.world.name("flip.test", ["198.51.100.2"], ["127.0.0.1"])
        let first = await ask("flip.test:80", r)
        XCTAssertEqual(first, 200)
        XCTAssertEqual(r.world.asked, ["flip.test"], "looked up once per connection")
        let second = await ask("flip.test:80", r)
        XCTAssertEqual(second, 403)
        XCTAssertEqual(r.world.dialled, ["198.51.100.2 80"])
    }

    func testThisMacsOwnPublicAddressIsRefusedAsItIsNow() async throws {
        let r = try await rig()
        let before = await ask("page.test:80", r)
        r.world.ours(["198.51.100.1"])
        let ours = await ask("page.test:80", r)
        r.world.ours(nil)
        let unknown = await ask("page.test:80", r)
        XCTAssertEqual([before, ours, unknown], [200, 403, 403])
        XCTAssertEqual(r.world.dialled, ["198.51.100.1 80"])
    }

    func testTheNextAddressIsTriedInOrder() async throws {
        let r = try await rig { $0.dial = 1 }
        r.world.road("198.51.100.1", .refused); r.world.road("198.51.100.2", .silent)
        r.world.name("many.test", ["198.51.100.1", "198.51.100.2", "198.51.100.3", "198.51.100.4"])
        r.world.name("dead.test", ["198.51.100.1"])
        let many = await ask("many.test:80", r)
        XCTAssertEqual(many, 200)
        XCTAssertEqual(r.world.dialled, ["198.51.100.1 80", "198.51.100.2 80", "198.51.100.3 80"])
        let dead = await ask("dead.test:80", r), unknown = await ask("unknown.test:80", r)
        XCTAssertEqual([dead, unknown], [502, 502])
    }

    /// Ten public ones behind two private ones: the private ones take no place.
    func testAtMostEightAddressesOfANameAreTried() async throws {
        let r = try await rig()
        let all = (1...10).map { "198.51.100.\($0)" }
        all.forEach { r.world.road($0, .refused) }
        r.world.name("many.test", ["10.0.0.1", "10.0.0.2"] + all)
        let status = await ask("many.test:80", r)
        XCTAssertEqual(status, 502)
        XCTAssertEqual(r.world.dialled, all.prefix(8).map { "\($0) 80" })
    }

    func testAnAddressThatBecomesOursBetweenTwoDialsIsRefused() async throws {
        let r = try await rig()
        r.world.name("moving.test", ["198.51.100.1", "198.51.100.2"])
        r.world.road("198.51.100.1", .turnsOurs("198.51.100.2"))
        let status = await ask("moving.test:80", r)
        XCTAssertEqual(status, 502)
        XCTAssertEqual(r.world.dialled, ["198.51.100.1 80"])
    }

    /// `preferNoProxies` is a preference; a connection that did go through a proxy (here a second one of ours) is dropped.
    func testAConnectionThroughAnotherProxyIsNotUsed() async throws {
        let r = try await rig(), other = try await rig()
        other.world.name("proxied.test", ["198.51.100.1"])
        let via = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: other.at.port) ?? .any))
        via.applyCredential(username: other.at.username, password: other.at.password)
        let context = NWParameters.PrivacyContext(description: "web-proxy-test")
        context.proxyConfigurations = [via]
        let p = NWParameters.tcp
        p.setPrivacyContext(context)
        r.world.road("198.51.100.1", .proxied(p))
        let status = await ask("page.test:80", r)
        XCTAssertEqual(status, 502)
        XCTAssertEqual(other.world.asked, ["proxied.test"], "it did go through the other proxy")
    }

    /// #2873: what made every page opened at once fail in the tests: the system gave all dials one local port. Here two dials ask
    /// for the same one; the second is over at once, not after the limit, and the first goes on.
    func testADialWhoseLocalPortIsTakenGets502AndTheOtherGoesOn() async throws {
        let r = try await rig(), spare = try await Server(queue), own = NWParameters.tcp
        let port = spare.port
        spare.listener.cancel()
        try await until("the port is free") { spare.listener.state == .cancelled }
        own.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        own.allowLocalEndpointReuse = true
        r.world.road("198.51.100.1", .samePort(own))
        let (c, s) = try await tunnel(r), start = ContinuousClock.now
        let second = await ask("page.test:443", r)
        XCTAssertEqual(second, 502)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        c.send("ping")
        let ping = await s.text(4)
        XCTAssertEqual(ping, "ping")
    }

    /// #2873: the parameters of a listener, used for a dial, give the fault above. No listener prefers no proxies.
    func testNoDialHasTheParametersOfAListener() async throws {
        let site = try WebTestServer()
        defer { site.stop() }
        let address = try XCTUnwrap(WebProxyAddress("198.51.100.1"))
        let dials = [WebProxyParts.directConnection(address, 80), WebTestProxies(to: site).parts.dial(address, 80)]   // never started
        XCTAssertEqual(dials.map { $0?.parameters.preferNoProxies }, [true, true])
        let listener = try WebProxyParts.loopbackListener()
        XCTAssertFalse(listener.parameters.preferNoProxies)
        listener.cancel()
    }

    // MARK: who and what may ask

    /// #2832: 407 only when none was sent. A second 407 behind a wrong one makes macOS ask the person for a password.
    func testWithoutTheCredentialThereIsOnly407AndAWrongOneGets403() async throws {
        let r = try await rig { $0.head = 1 }, ask = "CONNECT page.test:443 HTTP/1.1\r\n"
        func basic(_ s: String) -> String { "Proxy-Authorization: Basic " + Data(s.utf8).base64EncodedString() + "\r\n" }
        let right = basic("\(r.at.username):\(r.at.password)")
        for (h, expected) in [(ask, 407), ("GET / HTTP/1.1\r\n", 407),
                              (ask + basic("\(r.at.username):wrong"), 403), (ask + basic("wrong:\(r.at.password)"), 403),
                              (ask + "Proxy-Authorization:\r\n", 403), (ask + "proxy-authorization: Bearer x\r\n", 403),
                              (ask + right + right, 403), ("GET / HTTP/1.1\r\n" + basic("a:b"), 403)] {
            let c = client(r.at)
            c.send(h + "\r\n")
            let head = await c.head(), after = await c.rest()
            XCTAssertTrue(head.hasPrefix("HTTP/1.1 \(expected) "), "\(h): \(head)")
            XCTAssertEqual(head.lowercased().contains("proxy-authenticate"), expected == 407, h)
            XCTAssertEqual(after, "")
        }
        XCTAssertEqual(r.world.asked, [])
        let other = try await rig()
        XCTAssertNotEqual(other.at.password, r.at.password)
        XCTAssertGreaterThan(r.at.password.count, 30)
    }

    func testARefusedHostIsNeverLookedUp() async throws {
        let r = try await rig()
        for t in ["127.0.0.1:80", "[::1]:80", "2130706433:80", "localhost:80", "a.localhost:80", "printer.local:80", "page.test.:80"] {
            let status = await ask(t, r)
            XCTAssertEqual(status, 403, t)
        }
        let shapeless = await ask("page.test", r)
        XCTAssertEqual(shapeless, 400)
        XCTAssertEqual(r.world.asked, [])
    }

    func testTheHeadHasASizeAndATime() async throws {
        let r = try await rig { $0.head = 1 }
        let big = client(r.at), slow = client(r.at), split = client(r.at)
        big.send(head("page.test:443", r.at, extra: "X: " + String(repeating: "x", count: 16 * 1024) + "\r\n"))
        slow.send("CONNECT page.test:443 HTTP/1.1\r\n")
        for b in head("page.test:443", r.at).utf8 { split.send(Data([b])) }
        let a = await big.status(), b = await slow.status(), c = await split.status()
        XCTAssertEqual([a, b, c], [400, 400, 200])
        XCTAssertEqual(r.world.asked, ["page.test"])
    }

    func testItListensOnOneLoopbackAddressOnly() async throws {
        let r = try await rig()
        let c = client(r.at, host: "::1")
        c.send(head("page.test:443", r.at))
        let got = await c.read(1, patience: 1)
        XCTAssertEqual(got.count, 0)
        XCTAssertEqual(r.proxy.openConnections, 0)
    }

    // MARK: the tunnel

    func testEachDirectionEndsOnItsOwn() async throws {
        let r = try await rig()
        let (c, s) = try await tunnel(r)
        c.send("question", fin: true)
        let question = await s.rest()
        XCTAssertEqual(question, "question")
        s.send("answer")
        let answer = await c.text(6)
        XCTAssertEqual(answer, "answer", "the page's end was over, the site's was not")
        s.send("bye", fin: true)
        let bye = await c.rest()
        XCTAssertEqual(bye, "bye")
        try await until("the tunnel is gone") { r.proxy.openConnections == 0 }

        let (c2, s2) = try await tunnel(r)
        s2.send("closing", fin: true)
        let closing = await c2.rest()
        XCTAssertEqual(closing, "closing")
        c2.send("still here", fin: true)
        let still = await s2.rest()
        XCTAssertEqual(still, "still here")
        try await until("the tunnel is gone") { r.proxy.openConnections == 0 }
    }

    /// One tunnel whose page is over and one whose site is over: each lives while the other end sends now and then, for longer
    /// than the limit, and closes once that end is silent.
    func testWithOneEndOverTheTunnelLivesOnlyWhileTheOtherSends() async throws {
        let r = try await rig { $0.halfOpen = 1 }
        let (c, s) = try await tunnel(r), (c2, s2) = try await tunnel(r)
        c.send("", fin: true); s2.send("", fin: true)
        for _ in 0..<5 {
            try await pause(0.3)
            s.send("a"); c2.send("a")
        }
        let down = await c.text(5), up = await s2.text(5)
        XCTAssertEqual([down, up], ["aaaaa", "aaaaa"])
        XCTAssertEqual(r.proxy.openConnections, 2)
        XCTAssertEqual(proxySockets(r), 4)
        try await gone(r)
    }

    func testAnIdleTunnelWithBothEndsOpenHasNoLimit() async throws {
        let r = try await rig { $0.halfOpen = 0.2; $0.stuckWrite = 0.2; $0.silent = 0.2 }
        let (c, s) = try await tunnel(r)
        c.send("ping")
        let ping = await s.text(4)
        try await pause(1.2)
        XCTAssertEqual(r.proxy.openConnections, 1)
        s.send("pong")
        let pong = await c.text(4)
        XCTAssertEqual([ping, pong], ["ping", "pong"])
    }

    /// The end that is over does not read any more either, so what the other one sends is never taken.
    func testAnEndThatIsOverAndDoesNotReadDoesNotHoldTheTunnel() async throws {
        let r = try await rig { $0.halfOpen = 0.5 }
        let (c, s) = try await tunnel(r), (c2, s2) = try await tunnel(r)
        c.send("", fin: true); s2.send("", fin: true)
        s.send(Data(count: 20 << 20)); c2.send(Data(count: 20 << 20))
        XCTAssertEqual(proxySockets(r), 4)
        try await gone(r)
    }

    /// The page does not read, so the proxy neither reads from the site nor writes to it when the site's end is reset.
    func testAnEndThatBreaksUnreadDoesNotHoldTheTunnel() async throws {
        let r = try await rig { $0.halfOpen = 0.5 }
        let (c, s) = try await tunnel(r)
        s.send(Data(count: 20 << 20))
        try await pause(1)
        XCTAssertEqual(r.proxy.openConnections, 1)
        let far = sockets { mine, _ in mine == r.server.port }
        XCTAssertEqual(far.count, 1)
        var now = linger(l_onoff: 1, l_linger: 0)   // closing resets
        for fd in far { setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size)) }
        s.c.forceCancel()
        try await gone(r)
        c.c.cancel()
    }

    // MARK: a far end that lives but does not read

    /// The page's end as a plain socket: it sends until nothing more is taken and closes. What it sent, and the close behind
    /// it, then wait in the system for the proxy to read them.
    private func pageThatSendsAndCloses(_ r: Rig) async throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var on: Int32 = 1, to = sockaddr_in()
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        to.sin_family = sa_family_t(AF_INET); to.sin_port = r.at.port.bigEndian; to.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        XCTAssertEqual(connected, 0)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let ask = Array(head("page.test:443", r.at).utf8), block = [UInt8](repeating: 0, count: 65536)
        XCTAssertEqual(send(fd, ask, ask.count, 0), ask.count)
        var answer = [UInt8](repeating: 0, count: 200), got = 0
        try await until("it is a tunnel") {   // asked again after the first yes
            if got <= 0 { got = recv(fd, &answer, 200, 0) }
            return got > 0
        }
        XCTAssertTrue(String(decoding: answer, as: UTF8.self).contains(" 200 "))
        var sent = 0, full = 0
        while full < 10, sent < 64 << 20 {
            let n = send(fd, block, block.count, 0)
            if n > 0 { sent += n; full = 0 } else { full += 1; try await pause(0.02) }
        }
        XCTAssertEqual(full, 10, "the far end took everything")
    }

    /// The second proxy has the real limit, far away: its tunnel shows that nothing else ends this one.
    func testAStuckUploadOfAPageThatClosedEnds() async throws {
        let r = try await rig { $0.stuckWrite = 1 }, unlimited = try await rig { $0.halfOpen = 0.2 }
        try await pageThatSendsAndCloses(unlimited)
        try await pageThatSendsAndCloses(r)   // it saw the tunnel; on a slow Mac the limit has ended it by now
        try await gone(r)
        XCTAssertEqual(unlimited.proxy.openConnections, 1)
    }

    func testAStuckUploadOfAnOpenPageEnds() async throws {
        let r = try await rig { $0.stuckWrite = 0.5 }
        let (c, _) = try await tunnel(r)
        c.send(Data(count: 20 << 20))
        try await gone(r)
    }

    /// Three times the limit in all; then it stops reading. 1 MB at a time: the proxy sees it only once per half receive
    /// buffer, up to 2 MB.
    func testAFarEndThatReadsSlowlyIsNotCut() async throws {
        let r = try await rig { $0.stuckWrite = 0.8 }
        let (c, s) = try await tunnel(r)
        c.send(Data(count: 40 << 20))
        for _ in 0..<12 {
            let got = await s.read(1 << 20)
            XCTAssertEqual(got.count, 1 << 20)
            try await pause(0.2)
        }
        XCTAssertEqual(r.proxy.openConnections, 1)
        try await gone(r)
    }

    /// The same write is pending all the time; what the far end sends keeps the tunnel.
    func testAStuckUploadIsNotCutWhileTheFarEndSends() async throws {
        let r = try await rig { $0.stuckWrite = 0.8 }
        let (c, s) = try await tunnel(r)
        c.send(Data(count: 20 << 20))
        for _ in 0..<12 { s.send("a"); try await pause(0.2) }
        let got = await c.text(12)
        XCTAssertEqual(got, String(repeating: "a", count: 12))
        XCTAssertEqual(r.proxy.openConnections, 1)
        try await gone(r)
    }

    /// A paused video. Once the page closes, the write to it fails: neither limit is near.
    func testAPageThatDoesNotReadIsNotCutAndItsCloseIsSeen() async throws {
        let r = try await rig { $0.stuckWrite = 0.3 }
        let (c, s) = try await tunnel(r)
        s.send(Data(count: 20 << 20))
        try await pause(1.5)
        XCTAssertEqual(r.proxy.openConnections, 1)
        c.c.cancel()
        try await gone(r)
    }

    func testStopDuringAStuckUpload() async throws {
        let r = try await rig { $0.stuckWrite = 1 }
        let (c, _) = try await tunnel(r)
        c.send(Data(count: 20 << 20))
        try await pause(0.4)
        XCTAssertEqual(r.proxy.openConnections, 1)
        r.proxy.stop()
        XCTAssertEqual(r.proxy.openConnections, 0)
        try await gone(r)
        try await pause(1)   // past the limit: no timer is left to find anything
        XCTAssertEqual(r.proxy.openConnections, 0)
    }

    func testADroppedOwnerDuringAStuckUpload() async throws {
        let server = try await Server(queue), world = World(server.port)
        defer { server.listener.cancel() }
        world.name("page.test", ["198.51.100.1"])
        var limits = WebProxy.Limits()
        limits.stuckWrite = 1
        var proxy: WebProxy? = WebProxy(parts: world.parts(), limits: limits)
        let started = try await proxy?.start(), at = try XCTUnwrap(started)
        let c = client(at)
        c.send(head("page.test:443", at))
        let status = await c.status(), s = try await server.next()
        XCTAssertEqual(status, 200)
        c.send(Data(count: 20 << 20))
        try await pause(0.4)
        XCTAssertEqual(proxy?.openConnections, 1)
        proxy = nil
        try await until("its sockets are closed") { sockets { mine, far in mine == at.port || far == server.port }.isEmpty }
        try await pause(1)
        s.c.cancel()
    }

    func testAClientGoneDuringItsLookupOrADialLeavesNothing() async throws {
        let r = try await rig { $0.halfOpen = 0.5; $0.dial = 0.5 }
        r.world.road("198.51.100.1", .silent)
        r.world.name("page.test", ["198.51.100.1", "198.51.100.2"])
        r.world.holdLookups = true
        let c = client(r.at)
        c.send(head("page.test:443", r.at))
        try await until("it is looking the name up") { r.world.asked.count == 1 }
        c.c.cancel()
        r.world.holdLookups = false
        let c2 = client(r.at)
        c2.send(head("page.test:443", r.at))
        try await until("it is dialling") { r.world.dialled.count == 1 }
        c2.c.cancel()
        r.world.answerHeldLookups()
        try await until("both went on to the second address") { r.world.dialled.count == 4 }
        try await gone(r)
    }

    func testTheAcceptedConnectionHasKeepalive() async throws {
        let r = try await rig(), (c, _) = try await tunnel(r)
        let accepted = sockets { mine, _ in mine == r.at.port }
        XCTAssertEqual(accepted.count, 1)
        for fd in accepted {
            let got = [(SOL_SOCKET, SO_KEEPALIVE), (IPPROTO_TCP, TCP_KEEPALIVE), (IPPROTO_TCP, TCP_KEEPINTVL), (IPPROTO_TCP, TCP_KEEPCNT)].map { level, name in
                var v: Int32 = -1, n = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, level, name, &v, &n)
                return v
            }
            XCTAssertNotEqual(got.first, 0)
            XCTAssertEqual(got.dropFirst(), [60, 15, 4])
        }
        c.c.cancel()
    }

    func testFiveMegabytesEachWayToASlowReader() async throws {
        let r = try await rig()
        let (c, s) = try await tunnel(r)
        let up = Data((0..<5_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) }), down = Data(up.reversed())
        c.send(up, fin: true); s.send(down, fin: true)
        @Sendable func slowly(_ w: Wire) async throws -> Data {
            var all = Data()
            for _ in 0..<10 { all += await w.read(100_000); try await Task.sleep(for: .milliseconds(30)) }
            return all + (await w.read(.max))
        }
        async let a = slowly(s), b = slowly(c)
        let (gotUp, gotDown) = try await (a, b)
        XCTAssertTrue(gotUp == up, "\(gotUp.count) bytes up")
        XCTAssertTrue(gotDown == down, "\(gotDown.count) bytes down")
    }

    /// Nobody reads at the page's end: the site gets rid of what the socket buffers hold and then has to wait.
    func testAReaderThatStopsStopsTheSender() async throws {
        let r = try await rig()
        let (c, s) = try await tunnel(r)
        let taken = Counter(), piece = Data(count: 1 << 20)
        @Sendable func more() {
            guard taken.value < 200 else { return }
            s.c.send(content: piece, contentContext: .defaultStream, isComplete: false, completion: .contentProcessed { if $0 == nil { taken.add(); more() } })
        }
        more()
        var last = -1
        while last != taken.value { last = taken.value; try await Task.sleep(for: .seconds(1)) }
        XCTAssertLessThan(last, 40, "MiB taken from the site while the page read nothing")
        let read = await c.read(50 << 20)
        XCTAssertEqual(read.count, 50 << 20, "it goes on when the page reads again")
    }

    // MARK: room (#2845)

    /// WebKit asks without the password first, on every connection. A second 407 could make macOS ask the person.
    func testThePasswordMayComeOnTheSameConnectionAfterOne407() async throws {
        let r = try await rig(), bare = "CONNECT page.test:443 HTTP/1.1\r\n\r\n"
        let c = client(r.at), both = client(r.at), never = client(r.at)
        c.send(bare)
        let first = await c.head()
        XCTAssertTrue(first.hasPrefix("HTTP/1.1 407 ") && first.contains("\r\nConnection: keep-alive") && first.contains("\r\nContent-Length: 0"), first)
        XCTAssertEqual(r.proxy.places, 0)
        c.send(head("page.test:443", r.at))
        let status = await c.status(), s = try await r.server.next()
        XCTAssertEqual(status, 200)
        c.send("ping"); s.send("pong")
        let ping = await s.text(4), pong = await c.text(4)
        XCTAssertEqual([ping, pong], ["ping", "pong"])
        both.send(bare + head("page.test:443", r.at))
        let a = await both.status(), b = await both.status()
        XCTAssertEqual([a, b], [407, 200])
        never.send(bare + bare)
        let one = await never.status(), two = await never.head(), rest = await never.rest()
        XCTAssertEqual(one, 407)
        XCTAssertTrue(two.hasPrefix("HTTP/1.1 403 ") && !two.lowercased().contains("authenticate"), two)
        XCTAssertEqual(rest, "")
        XCTAssertEqual(r.world.asked.count, 2)
    }

    /// The third is closed by its own page's end afterwards: the read that watched it in the line goes on as the tunnel's.
    func testATunnelOverTheLimitWaitsForAPlace() async throws {
        XCTAssertEqual([WebProxy.Limits().connections, WebProxy.Limits().all], [256, 512])
        let r = try await rig { $0.connections = 2; $0.halfOpen = 0.5 }
        let (c, _) = try await tunnel(r), (c2, s2) = try await tunnel(r), third = client(r.at)
        third.send(head("page.test:443", r.at))
        try await until("the third is there") { r.proxy.openConnections == 3 }
        try await pause(0.3)
        XCTAssertEqual(r.proxy.places, 2)
        XCTAssertEqual(r.world.dialled.count, 2)
        c.c.cancel()
        let status = await third.status(), s = try await r.server.next()
        XCTAssertEqual(status, 200)
        third.send("ping"); s.send("pong")
        let ping = await s.text(4), pong = await third.text(4)
        XCTAssertEqual([ping, pong], ["ping", "pong"])
        third.send("more", fin: true); s.send("", fin: true)
        let more = await s.rest()
        XCTAssertEqual(more, "more")
        try await until("only the second is left") { r.proxy.openConnections == 1 }
        c2.send("still")
        let still = await s2.text(5)
        XCTAssertEqual(still, "still")
    }

    /// A page full of requests that nobody answers does not keep the others out; a tunnel that is used stays.
    func testASilentTunnelGivesItsPlaceToOneThatWaits() async throws {
        let r = try await rig { $0.connections = 2; $0.silent = 0.6 }
        let (used, site) = try await tunnel(r), (silent, _) = try await tunnel(r), third = client(r.at)
        third.send(head("page.test:443", r.at))
        for _ in 0..<12 { site.send("a"); try await pause(0.1) }
        let status = await third.status(), ended = await silent.rest(), got = await used.text(12)
        XCTAssertEqual(status, 200)
        XCTAssertEqual(ended, "")
        XCTAssertEqual(got, String(repeating: "a", count: 12))
        XCTAssertEqual(r.proxy.places, 2)
    }

    func testAWaitForAPlaceEndsWith503() async throws {
        let r = try await rig { $0.connections = 1; $0.place = 0.5 }
        let (c, s) = try await tunnel(r)
        let status = await ask("page.test:443", r)
        XCTAssertEqual(status, 503)
        XCTAssertEqual(r.world.dialled.count, 1)
        c.send("ping")
        let ping = await s.text(4)
        XCTAssertEqual(ping, "ping")
    }

    func testAPageThatLeavesTheLineIsForgottenAndNothingIsDialledForIt() async throws {
        let r = try await rig { $0.connections = 1; $0.halfOpen = 0.5 }
        let (c, _) = try await tunnel(r), gone = client(r.at)
        gone.send(head("page.test:443", r.at))
        try await until("it waits") { r.proxy.openConnections == 2 }
        try await pause(0.2)
        gone.c.cancel()
        try await until("it left") { r.proxy.openConnections == 1 }
        c.c.cancel()
        try await until("all left") { r.proxy.openConnections == 0 }
        XCTAssertEqual(r.world.dialled.count, 1)
        let next = await ask("page.test:443", r)
        XCTAssertEqual(next, 200)
    }

    /// Its page keeps its end open, so it lingers for the whole time.
    func testARefusedConnectionGivesItsPlaceBackAtOnce() async throws {
        let r = try await rig { $0.connections = 1; $0.linger = 60; $0.place = 1 }
        let refused = client(r.at)
        refused.send(head("unknown.test:443", r.at))
        let no = await refused.status(), yes = await ask("page.test:443", r)
        XCTAssertEqual([no, yes], [502, 200])
        refused.c.cancel()
    }

    /// Those without the password fill all the room there is, and a new connection takes that of the oldest of them;
    /// a tunnel is never the one that goes.
    func testManyWithoutThePasswordDoNotKeepAPageOut() async throws {
        let r = try await rig { $0.all = 8; $0.head = 60; $0.linger = 60; $0.exchange = 0.2 }
        let (c, s) = try await tunnel(r)
        let strangers = (0..<40).map { _ in client(r.at) }
        strangers.prefix(20).forEach { $0.send("CONNECT page.test:443 HTTP/1.1\r\n\r\n") }
        for _ in 0..<20 {
            XCTAssertLessThanOrEqual(r.proxy.openConnections, 8)
            XCTAssertEqual(r.proxy.places, 1)
            try await pause(0.02)
        }
        let (c2, s2) = try await tunnel(r)
        c.send("one"); c2.send("two")
        let one = await s.text(3), two = await s2.text(3)
        XCTAssertEqual([one, two], ["one", "two"])
        XCTAssertLessThanOrEqual(r.proxy.openConnections, 8)
        strangers.forEach { $0.c.cancel() }
    }

    /// WebKit is about to send the password on it: a cut there could make macOS ask the person. A silent one goes instead, though
    /// it is younger; with none left the new one is cut, and its block's port counts it for "incomplete".
    func testAConnectionBetweenIts407AndThePasswordIsNotTheOneThatGoes() async throws {
        let r = try await rig { $0.all = 2; $0.head = 60; $0.exchange = 60 }
        let port = try await r.proxy.openPort { _ in }
        let asked = client(port.at), silent = client(port.at)
        asked.send("CONNECT page.test:443 HTTP/1.1\r\n\r\n")
        let first = await asked.status()
        XCTAssertEqual(first, 407)
        try await until("both are there") { r.proxy.openConnections == 2 }
        let c = client(port.at)
        c.send(head("page.test:443", port.at))
        let new = await c.status(), gone = await silent.rest()
        XCTAssertEqual(new, 200)
        XCTAssertEqual(gone, "")
        XCTAssertEqual(port.refused, 0)
        let third = client(port.at)
        third.send(head("page.test:443", port.at))
        let none = await third.status()
        XCTAssertEqual(none, 0)
        XCTAssertEqual(port.refused, 1)
        asked.send(head("page.test:443", port.at))
        let status = await asked.status()
        XCTAssertEqual(status, 200)
    }

    /// Neither one that lets its time go by nor one that was refused after its 407 keeps the room.
    func testA407KeepsTheRoomOnlyForAMoment() async throws {
        let bare = "CONNECT page.test:443 HTTP/1.1\r\n\r\n"
        let slow = try await rig { $0.all = 1; $0.head = 60; $0.exchange = 0.2 }, a = client(slow.at)
        a.send(bare)
        let first = await a.status()
        try await pause(0.4)
        let next = await ask("page.test:443", slow), end = await a.rest()
        XCTAssertEqual([first, next], [407, 200])
        XCTAssertEqual(end, "")
        let wrong = try await rig { $0.all = 1; $0.linger = 60; $0.exchange = 60 }, b = client(wrong.at)
        b.send(bare + bare)
        let one = await b.status(), two = await b.status(), after = await ask("page.test:443", wrong)
        XCTAssertEqual([one, two, after], [407, 403, 200])
        b.c.cancel()
    }

    /// Neither the tunnel nor the one in line gives way to a third with the password: that one is cut.
    func testThereIsAnEndToTheRoomForThoseWithThePasswordToo() async throws {
        let r = try await rig { $0.connections = 1; $0.all = 2 }
        let (c, s) = try await tunnel(r), waits = client(r.at)
        waits.send(head("page.test:443", r.at))
        try await until("one waits") { r.proxy.openConnections == 2 }
        try await pause(0.2)
        let third = await ask("page.test:443", r)
        XCTAssertEqual(third, 0)
        XCTAssertEqual(r.proxy.openConnections, 2)
        c.send("ping", fin: true); s.send("", fin: true)
        let ping = await s.rest(), turn = await waits.status()
        XCTAssertEqual(ping, "ping")
        XCTAssertEqual(turn, 200)
    }

    /// Far more than there are places, and nobody is turned away.
    func testMoreThanFitAllGetTheirTurn() async throws {
        let r = try await rig { $0.connections = 2; $0.halfOpen = 0.01 }
        let server = r.server, site = Task { for await s in server.arrivals { s.send("x", fin: true); s.c.cancel() } }
        defer { site.cancel() }
        var got: [Int] = []
        let all = (0..<60).map { _ in client(r.at) }
        all.forEach { $0.send(head("page.test:443", r.at)) }
        for c in all { got.append(await c.status()) }
        XCTAssertEqual(got, Array(repeating: 200, count: 60))
        all.forEach { $0.c.cancel() }
        try await gone(r)
    }

    /// One waits for a place, one was refused and lingers, one got its 407 and says nothing more.
    private func crowd(_ at: WebProxy.Endpoint, _ open: () -> Int?) async throws -> [Wire] {
        let waits = client(at), lingers = client(at), silent = client(at)
        waits.send(head("page.test:443", at))
        lingers.send(head("localhost:443", at))
        silent.send("CONNECT page.test:443 HTTP/1.1\r\n\r\n")
        let no = await lingers.status(), ask = await silent.status()
        XCTAssertEqual([no, ask], [403, 407])
        try await until("four are open") { open() == 4 }
        return [waits, lingers, silent]
    }

    func testStopWhileOthersWaitAndLinger() async throws {
        let r = try await rig { $0.connections = 1; $0.linger = 60 }
        let (c, _) = try await tunnel(r), others = try await crowd(r.at) { r.proxy.openConnections }
        r.proxy.stop()
        XCTAssertEqual(r.proxy.openConnections, 0)
        XCTAssertEqual(r.proxy.places, 0)
        for w in others + [c] {
            let rest = await w.rest()
            XCTAssertEqual(rest, "")
        }
        try await gone(r)
        XCTAssertEqual(r.world.dialled.count, 1, "the place that came free is given to nobody")
    }

    func testADroppedOwnerWhileOthersWaitAndLinger() async throws {
        let server = try await Server(queue), world = World(server.port)
        defer { server.listener.cancel() }
        world.name("page.test", ["198.51.100.1"])
        var limits = WebProxy.Limits()
        (limits.connections, limits.linger) = (1, 60)
        var proxy: WebProxy? = WebProxy(parts: world.parts(), limits: limits)
        let started = try await proxy?.start(), at = try XCTUnwrap(started), c = client(at)
        c.send(head("page.test:443", at))
        let status = await c.status()
        XCTAssertEqual(status, 200)
        let others = try await crowd(at) { proxy?.openConnections }
        proxy = nil
        for w in others + [c] {
            let rest = await w.rest()
            XCTAssertEqual(rest, "")
        }
        try await until("its sockets are closed") { sockets { mine, far in mine == at.port || far == server.port }.isEmpty }
        XCTAssertEqual(world.dialled.count, 1)
    }

    /// #2832, with made-up limits: this process's own is never changed.
    func testTheFileLimitIsRaisedTo1024AndNeverLoweredOrAboveTheHardOne() {
        final class Limit: @unchecked Sendable { var now: rlimit?, writes: [rlimit] = []; init(_ n: rlimit?) { now = n } }
        let none = rlim_t(Int64.max)   // RLIM_INFINITY
        for (soft, hard, expected) in [(256, none, 1024), (256, 1024, 1024), (256, 512, 512), (1023, none, 1024),
                                       (1024, none, nil), (4096, none, nil), (none, none, nil), (512, 512, nil)] as [(rlim_t, rlim_t, rlim_t?)] {
            let l = Limit(rlimit(rlim_cur: soft, rlim_max: hard))
            let files = WebOpenFiles(read: { l.now }, write: { l.writes.append($0); l.now = $0 })
            files.raise()
            files.raise()
            XCTAssertEqual(l.writes.map(\.rlim_cur), expected.map { [$0] } ?? [], "\(soft) of \(hard)")
            XCTAssertTrue(l.writes.allSatisfy { $0.rlim_max == hard }, "the hard limit stays")
        }
        let unread = Limit(nil)
        WebOpenFiles(read: { unread.now }, write: { unread.writes.append($0) }).raise()
        XCTAssertEqual(unread.writes.count, 0)
        var real = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &real), 0)
        XCTAssertEqual(WebOpenFiles.live.read()?.rlim_cur, real.rlim_cur)
    }

    func testAFailureOnOneConnectionLeavesTheOtherAlone() async throws {
        let r = try await rig()
        r.world.name("dead.test", ["198.51.100.9"]); r.world.road("198.51.100.9", .refused)
        let (c, s) = try await tunnel(r), (c2, s2) = try await tunnel(r)
        let dead = await ask("dead.test:80", r)
        XCTAssertEqual(dead, 502)
        s2.c.forceCancel()
        let gone = await c2.rest()
        XCTAssertEqual(gone, "")
        c.send("ping"); s.send("pong")
        let ping = await s.text(4), pong = await c.text(4)
        XCTAssertEqual([ping, pong], ["ping", "pong"])
    }

    // MARK: lifecycle

    func testStopDuringALookupDialsNothing() async throws {
        let r = try await rig()
        r.world.holdLookups = true
        let c = client(r.at)
        c.send(head("page.test:443", r.at))
        try await until("it is looking the name up") { r.world.asked.count == 1 }
        r.proxy.stop(); r.proxy.stop()
        XCTAssertEqual(r.proxy.openConnections, 0)
        r.world.answerHeldLookups()
        let rest = await c.rest()
        XCTAssertEqual(rest, "")
        XCTAssertEqual(r.proxy.openConnections, 0)
        XCTAssertEqual(r.world.dialled, [])
        do { _ = try await r.proxy.start(); XCTFail("one run per instance") } catch { XCTAssertEqual(error as? WebProxy.Failure, .stopped) }
    }

    func testALateLookupAnswerIsIgnored() async throws {
        let r = try await rig { $0.lookup = 0.3 }
        r.world.holdLookups = true
        let status = await ask("page.test:443", r)
        XCTAssertEqual(status, 504)
        r.world.answerHeldLookups()
        _ = r.proxy.openConnections   // waits for the proxy's queue
        XCTAssertEqual(r.world.dialled, [])
    }

    func testStopEndsOpenTunnelsAndTheListener() async throws {
        let died = Counter(), r = try await rig(onDeath: { died.add() })
        let (c, s) = try await tunnel(r)
        r.proxy.stop()
        let a = await c.rest(), b = await s.rest()
        XCTAssertEqual([a, b], ["", ""])
        let after = await ask("page.test:80", r)
        XCTAssertEqual(after, 0)
        await mainQueue()
        XCTAssertEqual(died.value, 0, "stop() is not a death")
    }

    func testStopClosesTheSocketOfAPageThatDoesNotRead() async throws {
        let r = try await rig()
        let (c, s) = try await tunnel(r)
        s.send(Data(count: 20 << 20))
        try await pause(0.5)
        r.proxy.stop()
        try await gone(r)
        c.c.cancel()
    }

    func testStopWhileOneEndIsOver() async throws {
        let r = try await rig { $0.halfOpen = 0.5 }
        let (c, s) = try await tunnel(r)
        c.send("", fin: true)
        let over = await s.rest()
        XCTAssertEqual(over, "")
        r.proxy.stop()
        XCTAssertEqual(r.proxy.openConnections, 0)
        let rest = await c.rest()
        XCTAssertEqual(rest, "")
        try await pause(0.7)   // past the limit: its timer finds nothing to do
        try await gone(r)
    }

    func testADroppedOwnerWhileOneEndIsOver() async throws {
        let server = try await Server(queue), world = World(server.port)
        defer { server.listener.cancel() }
        world.name("page.test", ["198.51.100.1"])
        var limits = WebProxy.Limits()
        limits.halfOpen = 0.5
        var proxy: WebProxy? = WebProxy(parts: world.parts(), limits: limits)
        let started = try await proxy?.start(), at = try XCTUnwrap(started)
        let c = client(at)
        c.send(head("page.test:443", at))
        let status = await c.status(), s = try await server.next()
        XCTAssertEqual(status, 200)
        c.send("", fin: true)
        let over = await s.rest()
        proxy = nil
        let rest = await c.rest()
        XCTAssertEqual([over, rest], ["", ""])
        try await pause(0.7)
        try await until("its sockets are closed") { sockets { mine, far in mine == at.port || far == server.port }.isEmpty }
    }

    func testAFailedStartLeavesNothing() async throws {
        let taken = try await Server(queue), died = Counter(), world = World(taken.port)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: taken.port))
        defer { taken.listener.cancel() }
        struct No: Error {}
        let listens: [@Sendable () throws -> NWListener] = [{ throw No() }, {
            let p = NWParameters.tcp
            p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            return try NWListener(using: p)
        }]
        for listen in listens {
            let proxy = WebProxy(parts: world.parts(listen: listen), onDeath: { died.add() })
            do { _ = try await proxy.start(); XCTFail("the port is taken") } catch { XCTAssertEqual(error as? WebProxy.Failure, .noListener) }
            do { _ = try await proxy.start(); XCTFail("it is over") } catch { XCTAssertEqual(error as? WebProxy.Failure, .stopped) }
        }
        await mainQueue()
        XCTAssertEqual(died.value, 0, "the caller got the error already")
    }

    func testADroppedOwnerClosesEverything() async throws {
        let server = try await Server(queue), world = World(server.port)
        defer { server.listener.cancel() }
        world.name("page.test", ["198.51.100.1"])
        var proxy: WebProxy? = WebProxy(parts: world.parts())
        let started = try await proxy?.start(), at = try XCTUnwrap(started)
        let c = client(at)
        c.send(head("page.test:443", at))
        let status = await c.status(), s = try await server.next()
        XCTAssertEqual(status, 200)
        proxy = nil
        let a = await c.rest(), b = await s.rest()
        XCTAssertEqual([a, b], ["", ""])
        let again = client(at)
        again.send(head("page.test:443", at))
        let after = await again.status()
        XCTAssertEqual(after, 0)
    }

    func testADeadListenerIsReportedOnceAndClosesEverything() async throws {
        let server = try await Server(queue), world = World(server.port), died = Counter()
        defer { server.listener.cancel() }
        world.name("page.test", ["198.51.100.1"])
        let own = try WebProxyParts.loopbackListener()
        let proxy = WebProxy(parts: world.parts(listen: { own }), onDeath: { died.add() })
        let at = try await proxy.start()
        do { _ = try await proxy.start(); XCTFail("already running") } catch { XCTAssertEqual(error as? WebProxy.Failure, .alreadyUsed) }
        let c = client(at)
        c.send(head("page.test:443", at))
        let status = await c.status()
        XCTAssertEqual(status, 200)
        own.cancel()
        try await until("the owner is told") { died.value == 1 }
        let rest = await c.rest()
        XCTAssertEqual(rest, "")
        proxy.stop()
        await mainQueue()
        XCTAssertEqual(died.value, 1)
    }

    // MARK: WebKit

    /// WebKit sends the credential, and http and https pages both as CONNECT; the window is never shown.
    @MainActor
    func testAWebViewLoadsThroughItAndNotFromThisMac() async throws {
        let r = try await rig()
        r.world.name("rebind.test", ["127.0.0.1"])
        let server = r.server
        let site = Task {
            for await s in server.arrivals {
                Task {
                    let first = await s.text(4)
                    let body = "<title>through</title>"
                    if first == "GET " { s.send("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)", fin: true) } else { s.c.cancel() }
                }
            }
        }
        defer { site.cancel() }
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: r.at.port))
        var through = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        through.applyCredential(username: r.at.username, password: r.at.password)
        through.allowFailover = false
        let conf = WKWebViewConfiguration()
        conf.websiteDataStore = .nonPersistent()
        conf.websiteDataStore.proxyConfigurations = [through]
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: conf), end = LoadEnd()
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.navigationDelegate = end
        func load(_ s: String) async throws -> String {
            end.result = nil
            view.load(URLRequest(url: try XCTUnwrap(URL(string: s))))
            for _ in 0..<750 where end.result == nil { try await Task.sleep(for: .milliseconds(20)) }
            return end.result ?? "no end"
        }
        let page = try await load("http://page.test/")
        XCTAssertEqual(page, "loaded")
        let title = try await view.evaluateJavaScript("document.title") as? String   // view.title is still empty at didFinish
        XCTAssertEqual(title, "through")
        let rebind = try await load("http://rebind.test/")
        XCTAssertEqual(rebind, "failed")
        XCTAssertTrue(r.world.asked.contains("rebind.test"))
        _ = try await load("https://page.test/")   // no TLS at the fake site: only the way it asks counts
        XCTAssertEqual(Set(r.world.dialled), ["198.51.100.1 80", "198.51.100.1 443"])
        XCTAssertFalse(window.isVisible)
    }

    @MainActor
    private final class LoadEnd: NSObject, WKNavigationDelegate {
        var result: String?
        func webView(_ w: WKWebView, didFinish _: WKNavigation!) { result = "loaded" }
        func webView(_ w: WKWebView, didFail _: WKNavigation!, withError _: any Error) { result = "failed" }
        func webView(_ w: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError _: any Error) { result = "failed" }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var value: Int { lock.withLock { n } }
        func add() { lock.withLock { n += 1 } }
    }
}
