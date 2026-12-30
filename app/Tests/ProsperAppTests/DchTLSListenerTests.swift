import Darwin
import Foundation
import Network
import Security
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #3274: the TLS listener beside the plain one. 127.0.0.1 (and ::1) only, on ports the system gives; the key is an ordinary
/// P-256 key in memory: no row reaches the keychain, the Secure Enclave, 8771, 8772 or DchSessionServer.shared.
final class DchTLSListenerTests: XCTestCase {

    private var servers: [DchSessionServer] = []
    private var clients: [FrameClient] = []
    private var fds: [Int32] = []
    /// Opened in tearDown, so that no key stays blocked after a red row.
    private var gates: [Gate] = []

    override func setUpWithError() throws {
        // The 0x18 reply probes the dch binary: never the Mac's own.
        let script = tempDir("tls-dch").appendingPathComponent("fake-dch")
        try "#!/bin/sh\nexit 1\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        DchCommand.dchPathOverride = script.path
    }

    override func tearDown() {
        for g in gates { g.open() }
        for c in clients { c.cancel() }
        for s in servers { s.stop(); _ = s.isRunning; s.queue.sync {} }
        for fd in fds { Darwin.close(fd) }
        servers = []; clients = []; fds = []; gates = []
        DchCommand.dchPathOverride = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private static func owner(_ user: Int = 1, before: @escaping @Sendable () -> Void = {}) -> DchOwnerCheck {
        DchOwnerCheck(whois: { _, _ in
            before()
            return TailscaleWhois(host: TailscaleNode(userID: 1, name: "mac"), peer: TailscaleNode(userID: .init(user), name: "iphone"))
        }, allowWhenDown: { false })
    }

    private func server(host: @escaping @Sendable () -> String? = { "127.0.0.1" }, port: UInt16 = 0, tlsPort: UInt16 = 0,
                        retryBase: Double = 60, owner: DchOwnerCheck = DchTLSListenerTests.owner(),
                        key: @escaping @Sendable () -> MacKeyAnswer) -> DchSessionServer {
        let s = DchSessionServer(bindHost: host, port: port, retryBase: retryBase, onReady: {}, allowPeer: { _ in true },
                                 owner: owner,
                                 configure: { c in
                                     c.listSessions = { [DchListRow(name: "api", alias: "Api", activityEpoch: 0, state: "idle", agents: 0)] }
                                     c.clipboard.enabled = { false }
                                     c.commands.enabled = { false }
                                 },
                                 pathWatch: { _, _ in {} }, addressDebounce: 0.05,
                                 tls: DchTLSSetup(port: tlsPort, key: key))
        s.queue.sync { s.watch.remoteDir = { "/example" } }
        servers.append(s)
        return s
    }

    private func gate() -> Gate {
        let g = Gate()
        gates.append(g)
        return g
    }

    private func client(_ port: UInt16, tls: Bool, at most: tls_protocol_version_t = .TLSv13) -> FrameClient {
        let c = FrameClient(port: port, tls: tls, most: most)
        clients.append(c)
        return c
    }

    private func eventually(_ seconds: Double = 5, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if cond() { return true }
            usleep(5_000)
        }
        return cond()
    }

    private func tlsPort(_ s: DchSessionServer, file: StaticString = #filePath, line: UInt = #line) throws -> UInt16 {
        XCTAssertTrue(eventually { s.tlsHash != nil }, "the TLS listener never came up", file: file, line: line)
        return try XCTUnwrap(s.currentTLSListener?.port?.rawValue, file: file, line: line)
    }

    /// The 0x18 reply's JSON on that port.
    private func info(_ port: UInt16, tls: Bool, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        let c = client(port, tls: tls)
        c.send(DchFrame.encode(DchFrame.machineInfo, []))
        XCTAssertTrue(eventually { !c.frames.isEmpty }, "no 0x18 reply", file: file, line: line)
        let frame = try XCTUnwrap(c.frames.first, file: file, line: line)
        XCTAssertEqual(frame.type, DchFrame.machineInfoResp, file: file, line: line)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any], file: file, line: line)
    }

    private func list(_ port: UInt16, tls: Bool) -> Data? {
        let c = client(port, tls: tls)
        c.send(DchFrame.encode(DchFrame.list, []))
        _ = eventually { !c.frames.isEmpty }
        return c.frames.first.flatMap { $0.type == DchFrame.listResp ? $0.payload : nil }
    }

    /// A listening socket on a free port below the ephemeral range, as in DchSessionServerBindTests.pickPort: an outgoing
    /// connection of another program took a system-picked one right after `releasePorts` (30 Dec 2026).
    private func holdPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        fds.append(fd)
        for _ in 0..<50 {
            guard let port = Self.bound(fd, .random(in: 30_000..<45_000)) else { continue }
            XCTAssertEqual(Darwin.listen(fd, 1), 0)
            return port
        }
        throw XCTSkip("no free loopback port in 30000..<45000")
    }

    private func releasePorts() {
        for fd in fds { Darwin.close(fd) }
        fds = []
    }

    private static func address(_ port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return addr
    }

    /// The port `fd` is bound to afterwards; nil if the bind fails.
    private static func bound(_ fd: Int32, _ port: UInt16) -> UInt16? {
        var addr = address(port), len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        return ok ? UInt16(bigEndian: addr.sin_port) : nil
    }

    /// Free for a listener that allows reuse, as the server's do: a closed connection may linger on the port, a listener not.
    private func isFree(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        defer { Darwin.close(fd) }
        return Self.bound(fd, port) != nil
    }

    /// Sends `bytes` over a bare socket. What came back until the server closed; `closed` false: it did not within 5 s.
    private func raw(_ port: UInt16, send bytes: [UInt8], stopAtFirst: Bool = false) -> (got: [UInt8], closed: Bool) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var one: Int32 = 1, tv = timeval(tv_sec: 5, tv_usec: 0), addr = Self.address(port)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard ok else { return ([], true) }
        _ = Darwin.send(fd, bytes, bytes.count, 0)
        var got: [UInt8] = [], chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                got += chunk[0..<n]
                if stopAtFirst { return (got, false) }
                continue
            }
            return (got, n == 0 || errno == ECONNRESET)
        }
    }

    /// The first message of a TLS 1.3 client, by hand: X25519, AES-128-GCM, ECDSA P-256.
    private static let hello: [UInt8] = {
        func sized(_ b: [UInt8]) -> [UInt8] { [UInt8(b.count >> 8), UInt8(b.count & 0xff)] + b }
        func ext(_ type: UInt8, _ body: [UInt8]) -> [UInt8] { [0, type] + sized(body) }
        let point = [UInt8](repeating: 9, count: 32)
        let exts = ext(0x0a, sized([0, 0x1d])) + ext(0x0d, sized([4, 3])) + ext(0x2b, [2, 3, 4]) + ext(0x33, sized([0, 0x1d] + sized(point)))
        let body = [3, 3] + [UInt8](repeating: 7, count: 32) + [0] + sized([0x13, 0x01]) + [1, 0] + sized(exts)
        return [0x16, 3, 1] + sized([1, 0] + sized(body))
    }()

    // MARK: - Over TLS

    func testAListOverTLSIsTheListOverPlain() throws {
        let key = TestKey(), s = server { key.answer }
        try s.start()
        let port = try tlsPort(s), plain = try XCTUnwrap(s.boundPort)
        XCTAssertNotEqual(port, plain)
        let want = try XCTUnwrap(list(plain, tls: false))
        XCTAssertTrue(String(decoding: want, as: UTF8.self).contains("\"api\""))
        XCTAssertEqual(list(port, tls: true), want)
    }

    func testTheCertificateIsTheOneNamedInTheReplyOnBothPorts() throws {
        let key = TestKey(), s = server { key.answer }
        try s.start()
        let port = try tlsPort(s)
        XCTAssertEqual(key.hash.count, 43)
        XCTAssertEqual(try info(port, tls: true)["tls"] as? String, key.hash)
        XCTAssertEqual(clients.last?.seen, [key.hash])
        XCTAssertEqual(try info(try XCTUnwrap(s.boundPort), tls: false)["tls"] as? String, key.hash)
    }

    func testAClientWithTLS12IsRefused() throws {
        let key = TestKey(), s = server { key.answer }
        try s.start()
        let port = try tlsPort(s)
        let old = client(port, tls: true, at: .TLSv12)
        old.send(DchFrame.encode(DchFrame.list, []))
        XCTAssertTrue(eventually { old.refused || old.ready })
        XCTAssertFalse(old.ready, "TLS 1.2 was taken")
        XCTAssertTrue(old.frames.isEmpty)
        XCTAssertNotNil(list(port, tls: true), "TLS 1.3 is")
    }

    func testPlainBytesOnTheTLSPortAreClosedWithoutAFrame() throws {
        let key = TestKey(), s = server { key.answer }
        try s.start()
        let answer = raw(try tlsPort(s), send: [UInt8](DchFrame.encode(DchFrame.list, [])))
        XCTAssertTrue(answer.closed, "still open")
        // At most a TLS alert.
        XCTAssertTrue(answer.got.isEmpty || (answer.got.first == 0x15 && answer.got.count == 7), "\(answer.got)")
    }

    /// Resumption is on in this client. (sec-1 saw the certificate at each connection with every setting, so this row alone
    /// does not prove that the server has it off.)
    func testASecondConnectionShowsTheCertificateAgain() throws {
        let key = TestKey(), s = server { key.answer }
        try s.start()
        let port = try tlsPort(s)
        for _ in 0..<2 {
            XCTAssertNotNil(list(port, tls: true))
            XCTAssertEqual(clients.last?.seen, [key.hash])
        }
    }

    func testARefusedPeerGetsNotOneByte() throws {
        let key = TestKey(), mine = server { key.answer }
        try mine.start()
        XCTAssertEqual(raw(try tlsPort(mine), send: Self.hello, stopAtFirst: true).got.first, 0x16, "the hello is a good one")
        let foreign = server(owner: Self.owner(2, before: { usleep(300_000) })) { key.answer }   // time for a handshake
        try foreign.start()
        let answer = raw(try tlsPort(foreign), send: Self.hello)
        XCTAssertEqual(answer.got, [])
        XCTAssertTrue(answer.closed)
    }

    /// The owner check ends after the TLS listener went: the plain one, which lives, does not vouch for it.
    func testAPeerAllowedAfterItsListenerWentIsClosed() throws {
        let key = TestKey(), asked = Count(), open = gate()
        let s = server(owner: Self.owner(before: { _ = asked.next(); open.wait() })) { key.answer }
        try s.start()
        let port = try tlsPort(s), done = Box<[UInt8]?>(nil)
        let hello = Self.hello, l = try XCTUnwrap(s.currentTLSListener)
        DispatchQueue.global().async { [self] in done.value = raw(port, send: hello).got }
        XCTAssertTrue(eventually { asked.value == 1 })
        s.lifecycle.sync { s.tlsListenerStateChanged(.failed(.posix(.ENETDOWN)), of: l) }
        XCTAssertTrue(s.isRunning)
        open.open()
        XCTAssertTrue(eventually(7) { done.value != nil })
        XCTAssertEqual(done.value, [])
    }

    /// Prints the time of each handshake for the report.
    func testEightConnectionsAtOnce() throws {
        let key = TestKey(), s = server { key.answer }
        try s.start()
        let port = try tlsPort(s)
        let all = (0..<8).map { _ in client(port, tls: true) }
        XCTAssertTrue(eventually { all.allSatisfy(\.ready) })
        let ms = all.compactMap(\.readyAfter).map { Int($0 * 1000) }.sorted()
        print("#3274 eight handshakes at once, ms: \(ms)")
        XCTAssertEqual(ms.count, 8)
    }

    // MARK: - Two listeners

    func testThePlainListenerLivesWhileTheTLSPortIsTaken() throws {
        let key = TestKey(), taken = try holdPort()
        let s = server(tlsPort: taken, retryBase: 0.05) { key.answer }
        try s.start()
        let plain = try XCTUnwrap(s.currentListener), port = try XCTUnwrap(s.boundPort)
        XCTAssertTrue(eventually { key.calls.value >= 2 }, "no second try")
        XCTAssertTrue(s.tlsHash == nil)
        XCTAssertNotNil(list(port, tls: false))
        releasePorts()
        XCTAssertEqual(try tlsPort(s), taken)
        XCTAssertNotNil(list(taken, tls: true))
        XCTAssertTrue(s.currentListener === plain, "the plain listener was made again")
        XCTAssertEqual(plain.state, .ready)
    }

    func testTheTLSListenerLivesWhileThePlainPortIsTaken() throws {
        let key = TestKey(), taken = try holdPort()
        let s = server(port: taken, retryBase: 0.05) { key.answer }
        try s.start()
        let port = try tlsPort(s), tls = try XCTUnwrap(s.currentTLSListener)
        XCTAssertNotNil(list(port, tls: true))
        releasePorts()
        XCTAssertTrue(eventually { s.boundPort == taken && s.currentListener?.state == .ready })
        XCTAssertNotNil(list(taken, tls: false))
        XCTAssertTrue(s.currentTLSListener === tls, "the TLS listener was made again")
        XCTAssertEqual(key.calls.value, 1)
    }

    /// A failure while it runs, too: an open connection of the other one stays.
    func testAFailedTLSListenerLeavesThePlainOneAndItsConnections() throws {
        let key = TestKey(), s = server(retryBase: 0.05) { key.answer }
        try s.start()
        _ = try tlsPort(s)
        let plain = try XCTUnwrap(s.currentListener), old = try XCTUnwrap(s.currentTLSListener)
        let c = client(try XCTUnwrap(s.boundPort), tls: false)
        c.send(DchFrame.encode(DchFrame.list, []))
        XCTAssertTrue(eventually { c.frames.count == 1 })
        s.lifecycle.sync { s.tlsListenerStateChanged(.failed(.posix(.ENETDOWN)), of: old) }
        XCTAssertTrue(s.currentListener === plain)
        XCTAssertTrue(eventually { s.tlsHash != nil && s.currentTLSListener !== old }, "no new TLS listener")
        c.send(DchFrame.encode(DchFrame.list, []))
        XCTAssertTrue(eventually { c.frames.count == 2 }, "the plain connection went too")
        XCTAssertTrue(s.currentListener === plain)
    }

    func testAnAddressChangeMovesBothAndNoAddressDropsBoth() throws {
        let host = Box<String?>(nil), key = TestKey()
        let s = server(host: { host.value }) { key.answer }
        XCTAssertThrowsError(try s.start())
        XCTAssertEqual(key.calls.value, 0, "no key is asked for without an address")

        host.value = "127.0.0.1"
        s.pathChanged()
        let port = try tlsPort(s)
        XCTAssertTrue(eventually { s.currentListener?.state == .ready })
        let plain = try XCTUnwrap(s.currentListener), tls = try XCTUnwrap(s.currentTLSListener)
        let open = [client(try XCTUnwrap(s.boundPort), tls: false), client(port, tls: true)]
        for c in open { c.send(DchFrame.encode(DchFrame.list, [])) }
        XCTAssertTrue(eventually { open.allSatisfy { $0.frames.count == 1 } })

        s.pathChanged()   // the same address: nothing moves
        usleep(200_000)
        XCTAssertTrue(s.currentListener === plain && s.currentTLSListener === tls)

        host.value = "::1"
        s.pathChanged()
        XCTAssertTrue(eventually { s.boundAddress == "::1" && s.tlsHash != nil && s.currentTLSListener !== tls })
        XCTAssertTrue(eventually { plain.state == .cancelled && tls.state == .cancelled })
        XCTAssertTrue(eventually { open.allSatisfy(\.ended) }, "a connection of the old address lives")

        host.value = nil
        s.pathChanged()
        XCTAssertTrue(eventually { !s.isRunning && s.currentTLSListener == nil })
        XCTAssertTrue(s.tlsHash == nil)
    }

    func testStopFreesBothPorts() throws {
        let key = TestKey(), s = server { key.answer }
        try s.start()
        let port = try tlsPort(s), plain = try XCTUnwrap(s.boundPort)
        let c = client(port, tls: true)
        c.send(DchFrame.encode(DchFrame.list, []))
        XCTAssertTrue(eventually { c.frames.count == 1 })
        XCTAssertFalse(isFree(port) || isFree(plain))
        s.stop()
        XCTAssertTrue(s.currentTLSListener == nil && s.tlsHash == nil)
        XCTAssertTrue(eventually { c.ended }, "a TLS connection lives after stop()")
        XCTAssertTrue(eventually { isFree(port) && isFree(plain) })
    }

    // MARK: - The key

    func testAKeyThatComesAfterStopIsDropped() throws {
        let key = TestKey(), open = gate(), left = Count()
        let s = server { defer { _ = left.next() }; open.wait(); return key.answer }
        try s.start()
        s.stop()
        open.open()
        XCTAssertTrue(eventually { left.value == 1 })
        usleep(300_000)
        XCTAssertTrue(s.currentTLSListener == nil, "a stopped server listens")
        XCTAssertTrue(s.lifecycle.sync { s.tlsRetry == nil })
    }

    func testStopAndStartWhileTheKeyIsFetchedGivesOneListener() throws {
        let first = TestKey(), second = TestKey(), open = gate(), calls = Count()
        let s = server {
            guard calls.next() == 1 else { return second.answer }
            open.wait()
            return first.answer
        }
        try s.start()
        XCTAssertTrue(eventually { calls.value == 1 })
        s.stop()
        try s.start()
        try s.start()   // one fetch, not two
        open.open()
        _ = try tlsPort(s)
        XCTAssertEqual(s.tlsHash, second.hash, "the old answer was taken")
        let one = try XCTUnwrap(s.currentTLSListener)
        usleep(300_000)
        XCTAssertTrue(s.currentTLSListener === one)
        XCTAssertEqual(calls.value, 2)
    }

    func testAKeyThatFailsTwiceIsTriedAgain() throws {
        let key = TestKey(), calls = Count()
        let s = server(retryBase: 0.05) { calls.next() < 3 ? .failed(errSecInteractionNotAllowed) : key.answer }
        try s.start()
        XCTAssertNotNil(list(try tlsPort(s), tls: true))
        XCTAssertEqual(calls.value, 3)
    }

    func testAKeyThatNeedsAPersonOrAGroupIsNotTriedAgain() throws {
        for (name, answer) in [("unavailable", MacKeyAnswer.unavailable), ("replaced", .replacedNeedsAPerson)] {
            let calls = Count(), s = server(retryBase: 0.02) { _ = calls.next(); return answer }
            try s.start()
            XCTAssertTrue(eventually { calls.value == 1 }, name)
            usleep(200_000)
            s.pathChanged()
            usleep(200_000)
            XCTAssertEqual(calls.value, 1, "\(name): tried again")
            XCTAssertTrue(s.currentTLSListener == nil, name)
            let port = try XCTUnwrap(s.boundPort)
            XCTAssertNotNil(list(port, tls: false), name)
            XCTAssertFalse(try info(port, tls: false).keys.contains("tls"), name)
            try s.start()
            XCTAssertTrue(eventually { calls.value == 2 }, "\(name): the next start() asks again")
        }
    }

    func testTheReplyNamesTheKeyOnlyWhileTheTLSListenerIsReady() throws {
        let key = TestKey(), open = gate()
        let s = server { open.wait(); return key.answer }
        try s.start()
        let plain = try XCTUnwrap(s.boundPort)
        XCTAssertFalse(try info(plain, tls: false).keys.contains("tls"), "before the key is there")
        open.open()
        _ = try tlsPort(s)
        XCTAssertEqual(try info(plain, tls: false)["tls"] as? String, key.hash)
        let l = try XCTUnwrap(s.currentTLSListener)
        s.lifecycle.sync { s.tlsListenerStateChanged(.waiting(.posix(.ENETDOWN)), of: l) }
        XCTAssertTrue(s.currentTLSListener === l)
        XCTAssertFalse(try info(plain, tls: false).keys.contains("tls"), "it waits")
        s.lifecycle.sync { s.tlsListenerStateChanged(.ready, of: l) }
        XCTAssertEqual(try info(plain, tls: false)["tls"] as? String, key.hash)
        s.lifecycle.sync { s.tlsListenerStateChanged(.failed(.posix(.ENETDOWN)), of: l) }
        XCTAssertFalse(try info(plain, tls: false).keys.contains("tls"), "it failed")
        XCTAssertTrue(s.lifecycle.sync { s.tlsRetry != nil })
    }

    /// The gate's own limit (4 s) makes a wrong server slow, not stuck.
    func testStartOnMainDoesNotWaitForASlowKey() throws {
        XCTAssertTrue(Thread.isMainThread)
        let key = TestKey(), open = gate(), onMain = Box(false)
        let s = server { onMain.value = Thread.isMainThread; open.wait(); return key.answer }
        let began = Date()
        try s.start()
        XCTAssertTrue(s.isRunning)
        XCTAssertNotNil(list(try XCTUnwrap(s.boundPort), tls: false))
        s.stop()
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
        XCTAssertFalse(onMain.value)
    }

    // MARK: - C1

    func testAFrameForTLSOnlyIsAnUnknownOneOnPlain() throws {
        XCTAssertFalse(DchFrame.answered(0x36, on: .plain))
        XCTAssertTrue(DchFrame.answered(0x36, on: .tls))
        for type in UInt8.min...UInt8.max where type != 0x36 { XCTAssertTrue(DchFrame.answered(type, on: .plain), "\(type)") }
        let key = TestKey(), s = server { key.answer }
        try s.start()
        let port = try XCTUnwrap(s.boundPort)
        let got = [UInt8(0x36), 0x7f].map { type in
            let c = client(port, tls: false)
            c.send(DchFrame.encode(type, [UInt8]("{}".utf8)) + DchFrame.encode(DchFrame.list, []))
            XCTAssertTrue(eventually { !c.frames.isEmpty })
            usleep(50_000)
            XCTAssertFalse(c.ended)
            return c.bytes
        }
        XCTAssertEqual(got.first, got.last)
        XCTAssertEqual(got.first?.first, DchFrame.listResp)
    }

    // MARK: - The source

    /// Nothing answers 0x36 yet, so no byte can show whether `handle` asks; and only .shared may reach the keychain.
    func testTheWiringInTheSource() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func source(_ name: String) throws -> String {
            try String(contentsOf: app.appendingPathComponent("Sources/ProsperApp/Server/\(name).swift"), encoding: .utf8)
        }
        let server = try source("DchSessionServer"), connection = try source("DchConnection")
        XCTAssertEqual(DchSessionServer.tlsPort, 8772)
        XCTAssertTrue(server.contains(
            "static let shared = DchSessionServer(tls: DchTLSSetup(port: DchSessionServer.tlsPort, key: { MacKey.shared.answer() },\n"))
        XCTAssertTrue(server.contains("newKey: { MacKey.shared.makeNewKey() }))\n"))
        XCTAssertTrue(server.contains("tls: DchTLSSetup? = nil"), "the default is no TLS listener")
        XCTAssertEqual(server.components(separatedBy: "MacKey.shared").count, 3)
        XCTAssertFalse(connection.contains("MacKey.shared"))
        let handle = try XCTUnwrap(connection.components(separatedBy: "func handle(type: UInt8, payload: Data) {\n").last)
        let first = handle.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        XCTAssertEqual(first?.trimmingCharacters(in: .whitespaces), "guard DchFrame.answered(type, on: listener) else { return }")
        for line in server.split(separator: "\n") where line.contains("log.") || line.contains("logFailure(") {
            XCTAssertFalse(line.lowercased().contains("hash"), "\(line)")
        }
    }
}

// MARK: - Fakes

/// An ordinary P-256 key in memory only.
private final class TestKey: @unchecked Sendable {   // a SecKey never changes
    private let key: SecKey
    private let keyHash: MacKeyHash
    let calls = Count()
    var hash: String { keyHash.text }
    /// Counts.
    var answer: MacKeyAnswer { _ = calls.next(); return .ready(key, keyHash) }

    init() {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false],
        ]
        key = SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
        keyHash = MacKey.hash(of: key)!
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
    var value: Int { lock.withLock { n } }
}

/// Once open it stays open. A wait ends after 4 s in any case.
private final class Gate: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    func wait() { if sem.wait(timeout: .now() + 4) == .success { sem.signal() } }
    func open() { sem.signal() }
}

/// A client that keeps all it reads. In TLS it takes every certificate and notes its key's hash.
private final class FrameClient: @unchecked Sendable {   // `lock` guards what changes
    private let lock = NSLock()
    private let conn: NWConnection
    private let began = Date()
    private var _bytes = Data(), _seen: [String] = []
    private var _ready: TimeInterval?, _refused = false, _ended = false

    var bytes: Data { lock.withLock { _bytes } }
    /// The hash of each certificate shown.
    var seen: [String] { lock.withLock { _seen } }
    var ready: Bool { readyAfter != nil }
    var readyAfter: TimeInterval? { lock.withLock { _ready } }
    var refused: Bool { lock.withLock { _refused } }
    var ended: Bool { lock.withLock { _ended } }

    var frames: [(type: UInt8, payload: Data)] {
        var rest = [UInt8](bytes)[...], out: [(type: UInt8, payload: Data)] = []
        while rest.count >= 5 {
            let head = Array(rest.prefix(5)), n = Int(head[1]) << 24 | Int(head[2]) << 16 | Int(head[3]) << 8 | Int(head[4])
            guard rest.count >= 5 + n else { break }
            out.append((head[0], Data(rest.dropFirst(5).prefix(n))))
            rest = rest.dropFirst(5 + n)
        }
        return out
    }

    init(port: UInt16, tls: Bool, most: tls_protocol_version_t) {
        let queue = DispatchQueue(label: "tls-listener-client")
        let hashes = Box<[String]>([])
        var params = NWParameters.tcp
        if tls {
            let options = NWProtocolTLS.Options(), o = options.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(o, .TLSv12)
            sec_protocol_options_set_max_tls_protocol_version(o, most)
            sec_protocol_options_set_verify_block(o, { _, trust, done in
                let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
                let point = chain?.first.flatMap(SecCertificateCopyKey).flatMap { SecKeyCopyExternalRepresentation($0, nil) } as Data?
                hashes.value += [point.flatMap(MacKeyHash.init(point:))?.text ?? "none"]
                done(true)
            }, queue)
            params = NWParameters(tls: options)
        }
        conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: params)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.lock.withLock {
                self._seen = hashes.value
                switch state {
                case .ready: self._ready = Date().timeIntervalSince(self.began)
                case .waiting: self._refused = true
                case .failed: self._refused = true; self._ended = true
                case .cancelled: self._ended = true
                default: break
                }
            }
        }
        conn.start(queue: queue)
        read()
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, error in
            guard let self else { return }
            self.lock.withLock {
                if let data { self._bytes.append(data) }
                if done || error != nil { self._ended = true }
            }
            if !done, error == nil { self.read() }
        }
    }

    func send(_ data: Data) { conn.send(content: data, completion: .contentProcessed { _ in }) }
    func cancel() { conn.cancel() }
}
