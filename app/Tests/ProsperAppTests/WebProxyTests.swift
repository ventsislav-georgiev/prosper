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
        /// The status line's number; the rest of the head is consumed.
        func status() async -> Int {
            while buffer.range(of: Data("\r\n\r\n".utf8)) == nil, let d = await piece(15) { buffer += d }
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return 0 }
            let words = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).split(separator: " ")
            buffer = Data(buffer[end.upperBound...])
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
        enum Road { case server, refused, silent, proxied(NWParameters) }
        private let lock = NSLock()
        private var _names: [String: [[String]]] = [:], _own: Set<WebProxyAddress>? = [], _roads: [String: Road] = [:]
        private var _asked: [String] = [], _dialled: [String] = [], _late: [@Sendable () -> Void] = []
        var holdLookups = false
        let port: UInt16
        init(_ port: UInt16) { self.port = port }

        /// Each lookup takes the next answer; the last one stays.
        func name(_ n: String, _ answers: [String]...) { lock.withLock { _names[n] = answers } }
        func road(_ a: String, _ r: Road) { lock.withLock { _roads[a] = r } }
        func ours(_ a: [String]?) { lock.withLock { _own = a.map { Set($0.compactMap { WebProxyAddress($0) }) } } }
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
                case .server: return NWConnection(host: "127.0.0.1", port: to, using: .tcp)
                case .refused: return NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
                case .silent: return NWConnection(host: "127.0.0.1", port: to, using: .tls)   // the server never says hello back
                case .proxied(let p): return NWConnection(host: "proxied.test", port: 80, using: p)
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
        Wire(NWConnection(host: host, port: NWEndpoint.Port(rawValue: at.port) ?? .any, using: .tcp), queue)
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

    // MARK: who and what may ask

    func testWithoutTheCredentialThereIsOnly407() async throws {
        let r = try await rig()
        let wrong = "Proxy-Authorization: Basic " + Data("\(r.at.username):wrong".utf8).base64EncodedString() + "\r\n"
        for h in ["CONNECT page.test:443 HTTP/1.1\r\n\r\n", "CONNECT page.test:443 HTTP/1.1\r\n\(wrong)\r\n", "GET / HTTP/1.1\r\n\r\n"] {
            let c = client(r.at)
            c.send(h)
            let status = await c.status(), after = await c.rest()
            XCTAssertEqual(status, 407, h)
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

    func testConnection257Gets503() async throws {
        var files = rlimit()
        getrlimit(RLIMIT_NOFILE, &files)
        if files.rlim_cur < 4096 { files.rlim_cur = min(4096, files.rlim_max); setrlimit(RLIMIT_NOFILE, &files) }   // both ends live here
        let r = try await rig { $0.head = 60 }
        var idle: [Wire] = []
        for _ in 0..<8 {   // the system queues 128 new connections at most (kern.ipc.somaxconn)
            idle += (0..<32).map { _ in client(r.at) }
            try await until("\(idle.count) are open, not \(r.proxy.openConnections)") { r.proxy.openConnections == idle.count }
        }
        XCTAssertEqual(r.proxy.openConnections, 256)
        let over = await ask("page.test:80", r)
        XCTAssertEqual(over, 503)
        idle.first?.c.cancel()
        try await until("one is free again") { r.proxy.openConnections == 255 }
        let next = await ask("page.test:80", r)
        XCTAssertEqual(next, 200)
        idle.forEach { $0.c.cancel() }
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
