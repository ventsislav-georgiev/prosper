import AppKit
import Darwin
import Network
import ProsperControl
import WebKit
import XCTest
import os
@testable import ProsperWebBlock

/// Plain sockets that all ask for a connection in the same instant.
private final class Burst: @unchecked Sendable {
    private let sockets: [Int32]

    init(_ count: Int, at ports: [UInt16]) {
        sockets = (0..<count).map { n in
            let s = socket(AF_INET, SOCK_STREAM, 0)
            _ = fcntl(s, F_SETFL, O_NONBLOCK)
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = ports[n % ports.count].bigEndian
            a.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            return s
        }
    }

    /// Those the system turned away.
    var reset: Int {
        sockets.filter { s in
            var byte: UInt8 = 0
            let n = recv(s, &byte, 1, MSG_PEEK)
            return n == 0 || n < 0 && ![EAGAIN, ENOTCONN].contains(errno)
        }.count
    }

    func close() { sockets.forEach { _ = Darwin.close($0) } }
}

/// Takes up every connection and says nothing.
private final class Taker: @unchecked Sendable {
    private let lock = NSLock(), queue = DispatchQueue(label: "web-port-taker")
    private var came: [NWConnection] = [], listeners: [NWListener] = [], ready = 0
    var taken: Int { lock.withLock { came.count } }
    var areReady: Bool { lock.withLock { ready == listeners.count } }
    var ports: [UInt16] { listeners.compactMap { $0.port?.rawValue } }

    init(_ count: Int) throws {
        listeners = try (0..<count).map { _ in try WebProxyParts.loopbackListener() }
        for l in listeners {
            l.newConnectionHandler = { [weak self] c in
                guard let self else { return c.cancel() }
                lock.withLock { came.append(c) }
                c.start(queue: queue)
            }
            l.stateUpdateHandler = { [weak self] in if case .ready = $0 { self?.lock.withLock { self?.ready += 1 } } }
            l.start(queue: queue)
        }
    }

    func stop() {
        listeners.forEach { $0.cancel() }
        lock.withLock { came }.forEach { $0.cancel() }
    }
}

@MainActor private final class PortHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
}

/// #2847: a listening port for each block.
@MainActor final class WebPortTests: WebBlockTestCase {
    /// Both ends of every connection live in this process.
    override func setUp() {
        super.setUp()
        var files = rlimit()
        getrlimit(RLIMIT_NOFILE, &files)
        if files.rlim_cur < 4096 { files.rlim_cur = min(4096, files.rlim_max); setrlimit(RLIMIT_NOFILE, &files) }
    }

    // MARK: the burst

    /// Why: the system turns away what does not fit in the queue of one port (128). Without WebKit, a proxy or a password.
    /// How many one port loses depends on the Mac, so only the sum is checked for that one.
    func testTheSystemTurnsConnectionsAwayAtOnePortAndNotAtTwelve() async throws {
        for count in [1, 12] {
            let taker = try Taker(count)
            let ready = await until { taker.areReady }
            XCTAssertTrue(ready)
            let burst = Burst(480, at: taker.ports)
            let settled = await until { taker.taken + burst.reset == 480 }
            print("#2847 \(count) ports: \(burst.reset) of 480 connections turned away")
            XCTAssertTrue(settled, "\(count) ports: taken \(taker.taken), reset \(burst.reset)")
            if count == 12 { XCTAssertEqual(taker.taken, 480) }
            burst.close()
            taker.stop()
        }
    }

    func testAPortForEachBlockTakesTwelveTimesFortyAtOnce() async throws {
        let site = try server(), all = WebTestProxies(to: site)
        var limits = WebProxy.Limits()
        limits.head = 120   // none of them says a word
        let proxy = WebProxy(parts: all.parts, limits: limits)
        addTeardownBlock { proxy.stop() }
        let own = try await proxy.start()
        var ports: [WebProxyPort] = []
        for _ in 0..<12 { ports.append(try await proxy.openPort { _ in }) }
        XCTAssertEqual(Set(ports.map(\.at.port) + [own.port]).count, 13)
        XCTAssertTrue(ports.allSatisfy { $0.at.username == own.username && $0.at.password == own.password })
        let burst = Burst(480, at: ports.map(\.at.port))
        let came = await until { proxy.openConnections == 480 }
        XCTAssertTrue(came, "\(proxy.openConnections) of 480, turned away \(burst.reset)")
        burst.close()
    }

    // MARK: whose port

    private func setup() throws -> (local: WebTestServer, net: WebTestServer, proxies: WebTestProxies, blocks: WebBlocks) {
        let site = WebTestSite(), local = try server(site), net = try server(site), proxies = WebTestProxies(to: net)
        site.page("/one", "<title>one</title>")
        site.page("/asks", "<title>asks</title><script>setInterval(()=>fetch('/tick?'+location.host).catch(()=>{}),50)</script>")
        let b = blocks(proxies.parts)
        addTeardownBlock { @MainActor in b.closeAll() }
        return (local, net, proxies, b)
    }

    /// The port is closed under the page, so nothing answers there: no password is asked for.
    func testAPageAsksAtItsOwnPortOnly() async throws {
        let (_, net, proxies, b) = try setup()
        let a = await b.open("a", Self.internet + "/one"), other = await b.open("b", Self.internet + "/one")
        XCTAssertEqual([a, other], [.loaded, .loaded])
        b.blocks["a"]?.port?.close()
        let over = await until { proxies.listener(1)?.state == .cancelled }
        XCTAssertTrue(over)
        let still = await b.open("b", Self.internet + "/b")
        XCTAssertEqual(still, .loaded)
        b.loadLimit = .seconds(2)   // a port where nobody listens gives no error (#2800)
        guard case .failed = await b.open("a", Self.internet + "/a") else { return XCTFail("it went through another port") }
        XCTAssertEqual([net.saw("/a"), net.saw("/b")], [0, 1])
    }

    func testABlockKeepsItsPortInItsViewAndANewViewHasANewOne() async throws {
        let (local, _, proxies, b) = try setup()
        _ = await b.open("a", Self.internet + "/one")
        let again = await b.open("a", Self.internet + "/two")
        XCTAssertEqual(again, .loaded)
        XCTAssertEqual(proxies.listeners.count, 2, "the proxy and a")
        let near = await b.open("a", local.url("/one"))
        XCTAssertEqual(near, .loaded)
        XCTAssertEqual(proxies.listeners.count, 3)
        let closed = await until { proxies.listener(1)?.state == .cancelled }
        XCTAssertTrue(closed, "the port of the view that went")
        XCTAssertEqual(proxies.listener(2)?.state, .ready)
        b.close("a")
        let over = await until { proxies.listener(2)?.state == .cancelled }
        XCTAssertTrue(over)
        XCTAssertEqual(proxies.listener(0)?.state, .ready, "the proxy serves the next open")
    }

    // MARK: a port that ends by itself

    /// The stranger never answers: one that answered 407 would bring up a dialog on this screen.
    func testAPortThatEndsTakesItsBlockAlongAndNoOther() async throws {
        let (_, net, proxies, b) = try setup(), stranger = WebTestStranger()
        addTeardownBlock { stranger.stop() }
        var lines: [String] = []
        b.note = { lines.append([$0, $1].compactMap(\.self).joined(separator: ": ")) }
        let a = await b.open("a", "http://a.example.test/asks"), other = await b.open("b", "http://b.example.test/asks")
        XCTAssertEqual([a, other], [.loaded, .loaded])
        func ticks(_ host: String) -> Int { net.requests.filter { $0.path == "/tick" && $0.target.hasSuffix(host) }.count }
        let both = await until { ticks("a.example.test") > 3 && ticks("b.example.test") > 3 }
        XCTAssertTrue(both)
        let port = try XCTUnwrap(proxies.listener(1)?.port?.rawValue)
        proxies.listener(1)?.cancel()
        let ended = await until { b.state(of: "a")?.isCrashed == true }
        XCTAssertTrue(ended)
        let took = await until { await stranger.take(port) }
        XCTAssertTrue(took)
        await settle()
        let before = ticks("a.example.test"), now = ticks("b.example.test")
        let goesOn = await until { ticks("b.example.test") > now + 5 }
        XCTAssertTrue(goesOn, "the other page")
        XCTAssertEqual(ticks("a.example.test"), before)
        XCTAssertEqual(stranger.connections, 0)
        XCTAssertEqual(b.state(of: "b")?.isCrashed, false)
        XCTAssertEqual(lines.last, "web block: the port of a block ended, and the block with it")
        let again = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(again, .loaded)
        XCTAssertEqual(proxies.listeners.count, 4, "the proxy, a, b, a again")
    }

    func testAPortThatEndsDuringALoadFailsItWithItsReason() async throws {
        let (_, net, proxies, b) = try setup()
        b.loadLimit = .seconds(120)
        let open = Task { await b.open("a", Self.internet + "/never") }
        let asked = await until { net.saw("/never") == 1 }
        XCTAssertTrue(asked)
        proxies.listener(1)?.cancel()
        let state = await open.value
        XCTAssertEqual(state, .failed("the page's port at the proxy ended"))
        XCTAssertTrue(b.view(for: "a") == nil && b.ids.isEmpty)
    }

    // MARK: a port that opens

    func testAPortThatCannotBeOpenedLeavesNothingOfTheBlock() async throws {
        let (_, net, proxies, b) = try setup()
        var lines: [String] = []
        let first = await b.open("a", Self.internet + "/one")
        XCTAssertEqual(first, .loaded)
        b.note = { lines.append([$0, $1].compactMap(\.self).joined(separator: ": ")) }
        proxies.fails = true
        let none = await b.open("b", Self.internet + "/b")
        XCTAssertEqual(none, .unavailable)
        XCTAssertEqual(lines, ["web block: the proxy did not start, nothing opened"])
        XCTAssertTrue(b.view(for: "b") == nil && b.ids == ["a"])
        let still = await b.open("a", Self.internet + "/two")
        XCTAssertEqual(still, .loaded, "the proxy goes on")
        proxies.fails = false
        let good = await b.open("b", Self.internet + "/one")
        XCTAssertEqual(good, .loaded)
        XCTAssertEqual(net.saw("/b"), 0)
    }

    /// The listener itself fails, after it was made.
    func testAPortThatIsTakenFailsAndTheProxyGoesOn() async throws {
        let taken = try server(), made = OSAllocatedUnfairLock(initialState: 0)
        var parts = WebTestProxies(to: taken).parts
        parts.listen = {
            if made.withLock({ $0 += 1; return $0 }) != 2 { return try WebProxyParts.loopbackListener() }
            let p = NWParameters.tcp
            p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: taken.port))
            return try NWListener(using: p)
        }
        let proxy = WebProxy(parts: parts)
        addTeardownBlock { proxy.stop() }
        let own = try await proxy.start()
        do { _ = try await proxy.openPort { _ in XCTFail("it never opened") }; XCTFail("the port is taken") } catch { XCTAssertEqual(error as? WebProxy.Failure, .noListener) }
        let port = try await proxy.openPort { _ in }
        XCTAssertNotEqual(port.at.port, own.port)
        proxy.stop()
        XCTAssertTrue(port.isOver)
        do { _ = try await proxy.openPort { _ in }; XCTFail("it is over") } catch { XCTAssertEqual(error as? WebProxy.Failure, .stopped) }
    }

    /// The late news of a port that was closed ends no other one. With the real listeners, which nothing keeps: a new one may
    /// get the address of an old one. Keyed by the address, 2 to 3 in 100 of these opens failed.
    func testAPortThatReplacesAnotherIsNotEndedByIt() async throws {
        let proxy = WebProxy(parts: .live), ends = OSAllocatedUnfairLock(initialState: 0)
        addTeardownBlock { proxy.stop() }
        _ = try await proxy.start()
        var failed = 0, over = 0
        var now: WebProxyPort? = try await proxy.openPort { _ in ends.withLock { $0 += 1 } }
        for _ in 0..<2_000 {
            now?.close()
            now = nil
            let until = ContinuousClock.now + .microseconds(Int.random(in: 0...300))
            while ContinuousClock.now < until {}
            now = try? await proxy.openPort { _ in ends.withLock { $0 += 1 } }
            if now == nil { failed += 1 }
            try? await Task.sleep(for: .microseconds(500))
            if now?.isOver == true { over += 1 }
        }
        XCTAssertEqual([failed, over, ends.withLock { $0 }], [0, 0, 0], "did not open, over at once, ended by themselves")
    }

    /// Closed or left by its listener between the port's start and the block.
    func testWhatHappensWhileAPortStarts() async throws {
        for act in ["close", "closeAll", "ends"] {
            let (_, net, proxies, b) = try setup(), waits = WebBox(false), go = WebBox(false)
            b.startPort = { proxy, _, onEnd in
                let port = try await proxy.openPort(onEnd: onEnd)
                waits.value = true
                while !go.value { try? await Task.sleep(for: .milliseconds(5)) }
                return port
            }
            let open = Task { await b.open("a", Self.internet + "/one") }
            let there = await until { waits.value }
            XCTAssertTrue(there, act)
            switch act {
            case "close": b.close("a")
            case "closeAll": b.closeAll()
            default:
                proxies.listener(1)?.cancel()
                await settle()   // its news came to the main queue, and there was no block yet
            }
            go.value = true
            let state = await open.value
            XCTAssertEqual(state, act == "ends" ? .unavailable : .failed("the block was closed, or opened again"), act)
            XCTAssertTrue(b.view(for: "a") == nil && b.ids.isEmpty, act)
            let over = await until { proxies.listener(1)?.state == .cancelled }
            XCTAssertTrue(over, act)
            XCTAssertEqual(net.connections, 0, act)
        }
    }

    // MARK: a port that closes

    func testAnOpenThatFailsAfterwardsClosesItsPort() async throws {
        let (_, _, proxies, b) = try setup()
        b.loadLimit = .milliseconds(500)
        guard case .failed = await b.open("a", Self.internet + "/never") else { return XCTFail("nobody answers") }
        XCTAssertTrue(b.ids.isEmpty)
        let over = await until { proxies.listener(1)?.state == .cancelled }
        XCTAssertTrue(over)
        XCTAssertEqual(proxies.listener(0)?.state, .ready)
    }

    func testTheBlocksGoWhileTheirPagesLoad() async throws {
        let (_, net, proxies, b) = try setup()
        b.loadLimit = .seconds(120)
        let opens = ["a", "b", "c"].map { id in Task { await b.open(id, Self.internet + "/never") } }
        let asked = await until { net.saw("/never") == 3 }
        XCTAssertTrue(asked)
        b.closeAll()
        for o in opens {
            let state = await o.value
            XCTAssertEqual(state, .failed("the block was closed, or opened again"))
        }
        let over = await until { proxies.areOver }
        XCTAssertTrue(over)
        XCTAssertEqual(proxies.listeners.count, 4)
    }

    // MARK: "incomplete"

    /// One place: the first part keeps it until another one was refused.
    func testTheRepliesSayWhenPartsGotNoPlace() async throws {
        let go = OSAllocatedUnfairLock(initialState: false)
        let site = try server { r, done in
            switch r.path {
            case "/many": done(.init(type: "text/html", body: "<title>many</title>" + (0..<3).map { "<img src='http://h\($0).example.test/part'>" }.joined()))
            case "/part":
                @Sendable func later() {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { go.withLock { $0 } ? done(.init()) : later() }
                }
                later()
            default: done(.init(type: "text/html", body: "<title>one</title>"))
            }
        }
        let b = blocks(WebTestProxies(to: site).parts), host = PortHost(), commands = WebBlockCommands(blocks: b, host: host)
        addTeardownBlock { @MainActor in b.closeAll() }
        (b.limits.connections, b.limits.place, b.limits.silent, b.loadLimit) = (1, 0.3, 600, .seconds(120))
        var r = ControlRegistry()
        commands.register(into: &r)
        let registry = r
        func send(_ command: String, _ args: [String: String]) async throws -> [String: ControlJSON] {
            let line = try JSONSerialization.data(withJSONObject: ["cmd": command, "args": args, "from": "api"] as [String: Any])
            guard case .object(let o)? = await registry.reply(to: line).result else { XCTFail(command); return [:] }
            return o
        }
        let open = Task { try await send("web.open", ["url": Self.internet + "/many"]) }
        let refused = await until { b.ids.first.map { b.isIncomplete($0) } == true }
        XCTAssertTrue(refused)
        go.withLock { $0 = true }
        let many = try await open.value
        XCTAssertEqual(many["state"], .string("loaded"), "\(many)")
        XCTAssertEqual(many["incomplete"], .bool(true))
        guard case .string(let id)? = many["block"] else { return XCTFail("no block") }
        let shown = try await send("web.snapshot", ["block": id])
        XCTAssertEqual(shown["incomplete"], .bool(true), "\(shown)")

        let one = try await send("web.open", ["url": Self.internet + "/one", "block": id])
        XCTAssertEqual(one["state"], .string("loaded"), "\(one)")
        XCTAssertTrue(one["incomplete"] == nil, "of the page before")
        let next = try await send("web.snapshot", ["block": id])
        XCTAssertTrue(next["incomplete"] == nil && next["hidden"] != nil, "\(next)")
        withExtendedLifetime(host) {}
    }
}
