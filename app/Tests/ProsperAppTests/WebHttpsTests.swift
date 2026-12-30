import CryptoKit
import Foundation
import os
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2917: the test server over https, and the one place where a row names the certificate the block takes from it.
@MainActor final class WebHttpsTests: WebBlockTestCase {
    private func blocks() throws -> WebBlocks {
        let b = blocks(try server().proxy)
        b.loadLimit = .seconds(15)
        addTeardownBlock { @MainActor in b.closeAll() }
        return b
    }

    private func trust(_ c: WebTestCertificate) throws -> SecTrust {
        let shown = try XCTUnwrap(SecCertificateCreateWithData(nil, c.der as CFData))
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(shown, SecPolicyCreateSSL(true, nil), &trust), errSecSuccess)
        return try XCTUnwrap(trust)
    }

    nonisolated private static let cookies: WebTestServer.Handler = { r, done in
        var reply = WebTestServer.Reply(type: "text/html", body: "<!doctype html><title>\(r.path)</title>")
        if r.path == "/set" {
            reply.headers = ["plain=0; Path=/", "a=1; Secure; HttpOnly; Path=/", "__Host-b=2; Secure; Path=/", "c=3; Secure; SameSite=None; Path=/"].map { "Set-Cookie: " + $0 }
        }
        done(reply)
    }

    /// The names of the cookies the second request came with.
    private func returned(_ s: WebTestServer, _ b: WebBlocks, _ id: String) async -> [String] {
        for path in ["/set", "/again"] {
            let state = await b.open(id, s.url(path))
            XCTAssertEqual(state, .loaded, path)
        }
        let there = await titled(b, id, "/again")
        XCTAssertTrue(there, late)
        let head = s.requests.last { $0.path == "/again" }?.head ?? ""
        let line = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("cookie:") } ?? "cookie:"
        return line.dropFirst(7).components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.sorted()
    }

    func testAPageWithTheNamedCertificateLoadsAndItsSecureCookiesComeBack() async throws {
        let all = try WebTestCertificate.all(), b = try blocks()
        trusts(all.named)
        let secure = try server(https: all.named, Self.cookies), plain = try server(Self.cookies)
        let got = await returned(secure, b, "a"), overHttp = await returned(plain, b, "b")
        XCTAssertEqual(got, ["__Host-b=2", "a=1", "c=3", "plain=0"])
        print("WEB HTTPS over http came back: \(overHttp)")
        XCTAssertTrue(overHttp.contains("plain=0"), "\(overHttp)")
    }

    /// Each refusal is the one of the app, where the place is empty, word for word, and no request reaches the server.
    func testEveryOtherCertificateIsRefusedAsInTheApp() async throws {
        let all = try WebTestCertificate.all(), b = try blocks()
        for (what, shown, named) in [("other", all.other, all.named), ("the other way round", all.named, all.other), ("expired", all.expired, all.expired)] {
            let s = try server(https: shown)
            trusts(nil)
            let empty = await b.open(what + " empty", s.url("/"))
            trusts(named)
            let state = await b.open(what, s.url("/"))
            XCTAssertEqual(state, empty, what)
            guard case .failed(let why) = empty else { XCTFail("\(what): \(empty)"); continue }
            print("WEB HTTPS \(what), the place empty: \(why)")
            XCTAssertTrue(why.hasPrefix("the site's certificate is not valid"), "\(what): \(why)")
            XCTAssertEqual(s.requests.count, 0, what)
            XCTAssertGreaterThan(s.connections, 1, what)
        }
    }

    /// Through the proxy, as a page on the internet: the server shows the named certificate.
    func testTheNamedCertificateIsRefusedForANameThatIsNotLoopback() async throws {
        let all = try WebTestCertificate.all(), s = try server(https: all.named), b = blocks(WebTestProxies(to: s).parts)
        b.loadLimit = .seconds(15)
        addTeardownBlock { @MainActor in b.closeAll() }
        let empty = await b.open("a", "https://page.example.test/")
        trusts(all.named)
        let state = await b.open("b", "https://page.example.test/")
        XCTAssertEqual(state, empty)
        guard case .failed(let why) = empty else { return XCTFail("\(empty)") }
        XCTAssertTrue(why.hasPrefix("the site's certificate is not valid"), why)
        XCTAssertEqual(s.requests.count, 0)
        XCTAssertGreaterThan(s.connections, 1, "the server was reached")
    }

    func testThePlaceTakesOneCertificateOnLoopbackNamesWhileItIsValid() throws {
        let all = try WebTestCertificate.all(), named = try trust(all.named)
        func takes(_ host: String, _ t: SecTrust) -> Bool { WebBlockGuard.isTestServer(host, t) }
        XCTAssertTrue(WebBlockGuard.testCertificate == nil)
        XCTAssertFalse(takes("127.0.0.1", named), "the place is empty")
        trusts(all.named)
        for host in ["localhost", "127.0.0.1"] { XCTAssertTrue(takes(host, named), host) }
        for host in ["", "page.example.test", "localhost.example.test", "127.0.0.1.example.test", "x.localhost", "127.0.0.2", "10.0.0.1", "0.0.0.0"] {
            XCTAssertFalse(takes(host, named), host)
        }
        XCTAssertFalse(takes("127.0.0.1", try trust(all.other)))
        trusts(all.expired)
        XCTAssertFalse(takes("127.0.0.1", try trust(all.expired)))
        XCTAssertFalse(takes("127.0.0.1", named))
    }

    /// The parts of a page that may use another connection than the page itself.
    private static let parts = ["frame", "fetch", "worker", "socket"]

    /// Answers each part, and a web socket as RFC 6455 wants it.
    nonisolated private static let part: WebTestServer.Handler = { r, done in
        if r.path == "/w.js" { return done(.init(type: "text/javascript", body: "fetch('\(r.query("u"))').catch(()=>{})")) }
        let key = r.head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("sec-websocket-key:") }?.dropFirst(18).trimmingCharacters(in: .whitespaces)
        guard let key else { return done(.init(type: "text/html", body: "<title>part</title>")) }
        let answer = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        done(.init(status: "101 Switching Protocols", headers: ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Accept: \(answer)"]))
    }

    nonisolated private static func page(_ url: (String) -> String) -> String {
        """
        <!doctype html><title>parts</title><iframe src="\(url("frame"))"></iframe><script>
        window.open_ = 'no'
        fetch('\(url("fetch"))').catch(() => {})
        new Worker('/w.js?u=' + encodeURIComponent('\(url("worker"))'))
        const s = new WebSocket('\(url("socket").replacing("https:", with: "wss:"))')
        s.onopen = () => { window.open_ = 'yes' }
        </script>
        """
    }

    /// An http page of this Mac whose parts come over https, each from a server of its own: the page itself never needs the
    /// place, so a part that arrives with the certificate named and not without it made WebKit ask.
    func testAFrameAFetchAWorkerAndASocketAskThePlaceToo() async throws {
        let all = try WebTestCertificate.all(), b = try blocks()
        for isNamed in [false, true] {
            trusts(isNamed ? all.named : nil)
            let servers = try Dictionary(uniqueKeysWithValues: Self.parts.map { ($0, try server(https: all.named, Self.part)) })
            let html = Self.page { servers[$0]?.url("/" + $0) ?? "" }, answer = Self.part
            let near = try server { r, done in r.path == "/start" ? done(.init(type: "text/html", body: html)) : answer(r, done) }
            let id = "named \(isNamed)", state = await b.open(id, near.url("/start"))
            XCTAssertEqual(state, .loaded)
            if !isNamed {
                let tried = await until { servers.values.allSatisfy { $0.connections > 0 } }
                XCTAssertTrue(tried, "\(servers.mapValues(\.connections))")
                await settle()
                XCTAssertEqual(servers.mapValues { $0.requests.count }, ["frame": 0, "fetch": 0, "worker": 0, "socket": 0])
                continue
            }
            let came = await until { servers.allSatisfy { $1.saw("/" + $0) == 1 } }
            XCTAssertTrue(came, "\(servers.mapValues { $0.requests.count })")
            let isOpen = await until { await self.js(b.view(for: id), "window.open_") == "yes" }
            XCTAssertTrue(isOpen, "the socket")
        }
    }

    /// As a sign-in page: all of it over https from one server.
    func testAPageOverHttpsHasItsPartsOverHttps() async throws {
        let all = try WebTestCertificate.all(), b = try blocks(), port = OSAllocatedUnfairLock(initialState: "")
        trusts(all.named)
        let s = try server(https: all.named) { r, done in
            guard r.path == "/start" else { return Self.part(r, done) }
            let base = port.withLock { $0 }
            done(.init(type: "text/html", body: Self.page { base + $0 }))
        }
        port.withLock { $0 = s.url("/") }
        let state = await b.open("a", s.url("/start"))
        XCTAssertEqual(state, .loaded)
        let came = await until { Self.parts.allSatisfy { s.saw("/" + $0) == 1 } }
        XCTAssertTrue(came, "\(s.requests.map(\.path))")
        let isOpen = await until { await self.js(b.view(for: "a"), "window.open_") == "yes" }
        XCTAssertTrue(isOpen, "the socket")
        let isSecure = await js(b.view(for: "a"), "window.isSecureContext")
        XCTAssertEqual(isSecure, "true")
    }

    /// Run by the row below and by nothing else: XCTest finds only methods whose name begins with "test".
    @MainActor private final class FailedRow: WebBlockTestCase {
        let issues = OSAllocatedUnfairLock(initialState: 0)
        var its: WebTestServer?
        nonisolated override func record(_ issue: XCTIssue) { issues.withLock { $0 += 1 } }
        @objc func fails() throws {
            let all = try WebTestCertificate.all()
            its = try server(https: all.named)
            trusts(all.named)
            XCTFail("on purpose, kept out of the run by record")
            throw CocoaError(.featureUnsupported)
        }
    }

    func testAfterAFailedRowTheServerIsStoppedThePlaceEmptyAndTheFolderGone() throws {
        let row = FailedRow(selector: #selector(FailedRow.fails))
        row.run()
        XCTAssertGreaterThan(row.issues.withLock { $0 }, 0, "it failed")
        let server = try XCTUnwrap(row.its), end = ContinuousClock.now + .seconds(5)
        while !server.isOver, ContinuousClock.now < end { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(server.isOver)
        XCTAssertTrue(WebBlockGuard.testCertificate == nil)
        let made = try WebTestCertificate.all()
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.folder.path))
        print("WEB HTTPS certificates made in \(made.took)")
    }
}
