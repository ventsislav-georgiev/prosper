import AppKit
import CryptoKit
import Network
import ProsperEngineKernel
import WebKit
import XCTest
@testable import ProsperWebBlock

/// A value a completion handler or a later look fills in.
@MainActor final class WebBox<T> {
    var value: T
    init(_ value: T) { self.value = value }
}
@MainActor final class WebWeak {
    private(set) weak var object: AnyObject?
    init(_ object: AnyObject?) { self.object = object }
}

/// A small HTTP server on 127.0.0.1, port picked by the system. As a proxy it answers every CONNECT and absolute address
/// itself: it never resolves a name and never dials, so a made-up name such as page.example.test is "the internet".
final class WebTestServer: @unchecked Sendable {
    struct Request: Sendable {
        var host = "", method = "", target = "", head = "", body = ""
        var path: String { String(target.prefix { $0 != "?" }) }
        func query(_ name: String) -> String {
            URLComponents(string: "http://x" + target)?.queryItems?.first { $0.name == name }?.value ?? ""
        }
    }
    struct Reply: Sendable {
        var status = "200 OK", type = "text/plain", body = "ok", headers: [String] = []
    }
    typealias Handler = @Sendable (Request, @escaping @Sendable (Reply) -> Void) -> Void

    private let queue = DispatchQueue(label: "web-test-server")
    private let lock = NSLock()
    private let listener: NWListener
    private let handler: Handler
    /// "user:password" the proxy asks for; nil asks nothing.
    private let login: String?
    /// #2917: what it shows, then every connection is TLS; nil: http.
    private let certificate: WebTestCertificate?
    private var _requests: [Request] = [], _connections = 0, live: [NWConnection] = []
    let port: UInt16

    var requests: [Request] { lock.withLock { _requests } }
    /// Counted when accepted, so a connection without a byte counts too.
    var connections: Int { lock.withLock { _connections } }
    func saw(_ path: String) -> Int { requests.filter { $0.path == path }.count }
    func url(_ path: String) -> String { "\(certificate == nil ? "http" : "https")://127.0.0.1:\(port)\(path)" }
    var isOver: Bool { listener.state == .cancelled }
    /// With the login the server asks for, so no row can load a page through a proxy that asks for another one.
    var proxy: WebBlockProxy {
        let words = (login ?? "nobody:asks").split(separator: ":", maxSplits: 1).map(String.init)
        return WebBlockProxy(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), user: words[0], password: words[1])
    }

    init(login: String? = nil, https certificate: WebTestCertificate? = nil, _ handler: @escaping Handler = { _, done in done(Reply()) }) throws {
        (self.login, self.certificate, self.handler) = (login, certificate, handler)
        let parameters = try certificate.map { NWParameters(tls: try $0.options()) } ?? .tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        let accept = Accept()
        listener.newConnectionHandler = { accept.run?($0) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success, let p = listener.port?.rawValue else { throw CocoaError(.featureUnsupported) }
        port = p
        queue.sync {
            accept.run = { [weak self] c in
                guard let self else { return c.cancel() }
                lock.withLock { _connections += 1; live.append(c) }
                c.start(queue: queue)
                read(c, Data(), host: "")
            }
        }
    }
    private final class Accept: @unchecked Sendable { var run: ((NWConnection) -> Void)? }

    func stop() {
        listener.cancel()
        lock.withLock { live }.forEach { $0.cancel() }
    }

    private func read(_ c: NWConnection, _ have: Data, host: String) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, ended, error in
            guard let self else { return c.cancel() }
            let all = have + (data ?? Data())
            guard let end = all.range(of: Data("\r\n\r\n".utf8)) else {
                // A name this macOS knows as https only: the page waits for ever, and this line says why.
                if !host.isEmpty, have.isEmpty, all.first == 0x16 { print("TEST SERVER: TLS for \(host)") }
                // Closed here too, or a caller that left early stays in CLOSE_WAIT until the row ends.
                if !ended, error == nil, all.count < 1 << 20 { read(c, all, host: host) } else { c.cancel() }
                return
            }
            let head = String(decoding: all[..<end.lowerBound], as: UTF8.self), body = all[end.upperBound...]
            let length = head.lowercased().firstMatch(of: /content-length: (\d+)/).flatMap { Int($0.1) } ?? 0
            if body.count < length {
                if !ended, error == nil { read(c, all, host: host) } else { c.cancel() }
                return
            }
            let words = head.split(separator: " ", maxSplits: 2).map(String.init)
            guard words.count == 3 else { return c.cancel() }
            var r = Request(host: host, method: words[0], target: words[1], head: head, body: String(decoding: body, as: UTF8.self))
            if let login, host.isEmpty, !head.contains("Basic " + Data(login.utf8).base64EncodedString()) {
                return send(c, Reply(status: "407 Proxy Authentication Required", headers: ["Proxy-Authenticate: Basic realm=\"test\""]))
            }
            if r.method == "CONNECT" {
                c.send(content: Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                return read(c, Data(), host: r.target)
            }
            if r.target.hasPrefix("http://") {
                let rest = r.target.dropFirst(7)
                r.host = String(rest.prefix { $0 != "/" })
                r.target = "/" + rest.drop { $0 != "/" }.dropFirst()
            }
            lock.withLock { _requests.append(r) }
            handler(r) { [weak self] in self?.send(c, $0) }
        }
    }

    private func send(_ c: NWConnection, _ r: Reply) {
        if r.status.hasPrefix("101") {   // a web socket: it stays open until the server stops
            return c.send(content: Data((["HTTP/1.1 \(r.status)"] + r.headers + ["", ""]).joined(separator: "\r\n").utf8), completion: .contentProcessed { _ in })
        }
        let head = ["HTTP/1.1 \(r.status)", "Content-Type: \(r.type)", "Content-Length: \(r.body.utf8.count)", "Cache-Control: no-store",
                    "Access-Control-Allow-Origin: *", "Connection: close"] + r.headers
        c.send(content: Data((head.joined(separator: "\r\n") + "\r\n\r\n" + r.body).utf8), completion: .contentProcessed { _ in c.cancel() })
    }
}

/// #2917: a certificate for `WebTestServer`, for loopback names only. All of them are made once in a run, by one openssl, in
/// a folder that is gone before the first is used. Key and identity live in memory: no Keychain item, no trust setting.
struct WebTestCertificate: Sendable {
    struct Made: Sendable {
        /// `named` and `other` differ in the serial number alone; `expired` ended years ago.
        let named, other, expired: WebTestCertificate
        let folder: URL, took: Duration
    }
    /// The openssl of macOS writes a key that begins with a zero one byte too short, one in about 200, and CryptoKit refuses it: once more then.
    private static let made = Result { () throws -> Made in
        for _ in 0..<3 { if let made = try? make() { return made } }
        return try make()
    }
    static func all() throws -> Made { try made.get() }

    let der: Data
    /// X9.63.
    private let key: Data

    func options() throws -> NWProtocolTLS.Options {
        let kind = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary
        guard let secret = SecKeyCreateWithData(key as CFData, kind, nil), let shown = SecCertificateCreateWithData(nil, der as CFData),
              let both = SecIdentityCreate(nil, shown, secret), let identity = sec_identity_create(both) else { throw CocoaError(.coderInvalidValue) }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        // Each connection shows the certificate anew.
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
        return tls
    }

    private static let config = """
    [req]
    distinguished_name = name
    prompt = no
    x509_extensions = page
    [name]
    CN = Prosper test server
    [page]
    basicConstraints = critical,CA:FALSE
    keyUsage = critical,digitalSignature
    extendedKeyUsage = serverAuth
    subjectAltName = DNS:localhost,IP:127.0.0.1
    [ca]
    default_ca = old
    [old]
    database = index
    serial = serial
    new_certs_dir = .
    default_md = sha256
    policy = any
    [any]
    commonName = supplied

    """
    private static let commands = """
    ecparam -name prime256v1 -genkey -noout -out key
    req -x509 -new -key key -sha256 -days 2 -config config -outform DER -out named
    req -x509 -new -key key -sha256 -days 2 -config config -outform DER -out other
    req -new -key key -config config -out ask
    ca -batch -selfsign -notext -config config -extensions page -keyfile key -in ask -startdate 20200101000000Z -enddate 20200102000000Z -out ended
    x509 -in ended -outform DER -out expired

    """

    private static func make() throws -> Made {
        let start = ContinuousClock.now, files = FileManager.default
        let folder = testTempRoot.appendingPathComponent("web-certificate-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        for (name, text) in [("config", config), ("commands", commands), ("index", ""), ("serial", "01\n")] {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")   // without a command it reads them from its input
        openssl.currentDirectoryURL = folder
        openssl.standardInput = try FileHandle(forReadingFrom: folder.appendingPathComponent("commands"))
        (openssl.standardOutput, openssl.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        try openssl.run()
        openssl.waitUntilExit()
        func read(_ name: String) throws -> Data { try Data(contentsOf: folder.appendingPathComponent(name)) }
        let key = try P256.Signing.PrivateKey(pemRepresentation: String(decoding: read("key"), as: UTF8.self)).x963Representation
        func one(_ name: String) throws -> WebTestCertificate { WebTestCertificate(der: try read(name), key: key) }
        return Made(named: try one("named"), other: try one("other"), expired: try one("expired"), folder: folder, took: ContinuousClock.now - start)
    }
}

extension NWParameters {
    /// For a connection to a server of the test. Never plain `.tcp`: `WebTestServer` listens with that, and now and then the
    /// system gives every connection with a listener's parameters the same local port; all but one then wait with EADDRINUSE,
    /// which the proxy answers with 502 (#2873). The dial of the product differs from its listeners in the same way.
    static var toTestServer: NWParameters {
        let p = NWParameters.tcp
        p.preferNoProxies = true
        return p
    }
}

/// What a WebBlocks of a row starts its own proxies from (#2832): every name leads to `site`, nothing is looked up.
final class WebTestProxies: @unchecked Sendable {
    private let lock = NSLock()
    private var _listeners: [NWListener] = [], _fails = false
    private let site: UInt16

    init(to site: WebTestServer) { self.site = site.port }

    /// In the order they were made: the one of the proxy itself, then one for each new view (#2847).
    var listeners: [NWListener] { lock.withLock { _listeners } }
    func listener(_ n: Int) -> NWListener? { listeners.dropFirst(n).first }
    var areOver: Bool { listeners.allSatisfy { $0.state == .cancelled } }
    var fails: Bool {
        get { lock.withLock { _fails } }
        set { lock.withLock { _fails = newValue } }
    }
    var parts: WebProxyParts {
        WebProxyParts(listen: { [self] in
            if fails { throw CocoaError(.featureUnsupported) }
            let l = try WebProxyParts.loopbackListener()
            lock.withLock { _listeners.append(l) }
            return l
        }, resolve: { _, done in done([WebProxyAddress("198.51.100.1")].compactMap { $0 }) }, own: { [] },
        dial: { [site] _, _ in NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: site), using: .toTestServer) })
    }
}

/// Another program that got the port of a dead proxy: it counts who comes and never answers.
final class WebTestStranger: @unchecked Sendable {
    private let lock = NSLock(), queue = DispatchQueue(label: "web-test-stranger")
    private var came: [NWConnection] = [], listener: NWListener?
    var connections: Int { lock.withLock { came.count } }

    /// False while the port is still taken.
    func take(_ port: UInt16) async -> Bool {
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: port))
        guard let l = try? NWListener(using: p) else { return false }
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return c.cancel() }
            lock.withLock { came.append(c) }
            c.start(queue: queue)
        }
        let ready = await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
            l.stateUpdateHandler = { state in
                switch state {
                case .ready: l.stateUpdateHandler = nil; k.resume(returning: true)
                case .waiting, .failed: l.stateUpdateHandler = nil; k.resume(returning: false)
                default: break
                }
            }
            l.start(queue: queue)
        }
        if ready { listener = l } else { l.cancel() }
        return ready
    }

    func stop() {
        listener?.cancel()
        lock.withLock { came }.forEach { $0.cancel() }
    }
}

/// The pages both the "internet" and the local server answer with.
final class WebTestSite: @unchecked Sendable {
    typealias Reply = WebTestServer.Reply
    private let lock = NSLock()
    private var pages: [String: String] = [:], moved: [String: String] = [:], held: [String: @Sendable (Reply) -> Void] = [:], waiting: [String: @Sendable (Reply) -> Void] = [:]

    func page(_ path: String, _ html: String) { lock.withLock { pages[path] = html } }
    /// From now on `path` redirects to `to`; nil: it is a page again.
    func redirect(_ path: String, to: String?) { lock.withLock { moved[path] = to } }

    func answer(_ r: WebTestServer.Request, _ done: @escaping @Sendable (Reply) -> Void) {
        let u = r.query("u"), k = r.query("k")
        if let to = lock.withLock({ moved[r.path] }) { return done(Reply(status: "302 Found", headers: ["Location: \(to)"])) }
        if let html = lock.withLock({ pages[r.path] }) { return done(Reply(type: "text/html", body: html)) }
        switch r.path {
        case "/r": done(Reply(status: "302 Found", headers: ["Location: \(u)"]))
        case "/w.js": done(Reply(type: "text/javascript", body: "fetch('\(u)',{mode:'no-cors'}).catch(()=>{})"))
        case "/login": done(Reply(status: "401 Unauthorized", type: "text/html", body: "<title>sign in</title>", headers: ["WWW-Authenticate: Basic realm=\"test\""]))
        // As a code host sends a raw file: no script runs.
        case "/raw": done(Reply(type: "text/html", body: "<title>raw</title><p>let x = 1", headers: ["Content-Security-Policy: default-src 'none'; sandbox"]))
        case "/file": done(Reply(type: "application/octet-stream"))
        case "/attached": done(Reply(type: "text/html", body: "<title>x</title>", headers: ["Content-Disposition: attachment; filename=x.html"]))
        case "/never": break
        // /hold answers with a redirect once /release came; /held answers once /hold came.
        case "/hold":
            let waiter = lock.withLock { () -> (@Sendable (Reply) -> Void)? in held[k] = done; return waiting.removeValue(forKey: k) }
            waiter?(Reply())
        case "/held":
            let there = lock.withLock { () -> Bool in if held[k] != nil { return true }; waiting[k] = done; return false }
            if there { done(Reply()) }
        case "/release":
            let holder = lock.withLock { held.removeValue(forKey: k) }
            holder?(Reply(status: "307 Temporary Redirect", headers: ["Location: \(u)"]))
            done(Reply())
        default: done(Reply())
        }
    }
}

/// A web view with none of the protections, for the control rows: only the same proxy.
@MainActor final class UnprotectedPage: NSObject, WKUIDelegate, WKScriptMessageHandler {
    let view: WKWebView
    var popups: [WKWebView] = [], frame: WKFrameInfo?

    init(proxy: WebBlockProxy) {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.websiteDataStore.proxyConfigurations = [proxy.configuration]
        c.preferences.inactiveSchedulingPolicy = .none
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: c)
        super.init()
        view.uiDelegate = self
        c.userContentController.add(self, name: "frame")
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        popups.append(WKWebView(frame: .zero, configuration: configuration))
        return popups.last
    }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { frame = message.frameInfo }
    func load(_ url: String) { view.load(URLRequest(url: URL(string: url)!)) }
    func end() {
        view.stopLoading()
        view.configuration.userContentController.removeAllScriptMessageHandlers()
        popups = []
    }
}

/// #3653: hands everything on to the guard of a block. While it holds, WebKit waits for the guard's answer to a load, a reload or a step of
/// the app, although the guard has given it: the moment between that answer and the start, which no row could time.
@MainActor final class WebHeldAnswers: NSObject, WKNavigationDelegate {
    private nonisolated(unsafe) let guardian: WebBlockGuard
    var holds = true
    /// Each answer that is held, and then given late; WebKit must get every one.
    private(set) var held: [@MainActor () -> Void] = []
    /// How often the guard was asked about one of the app.
    private(set) var asked = 0

    init(_ block: WebBlock) {
        guardian = block.view.guardian
        super.init()
        block.view.navigationDelegate = self
    }
    func lets() {
        let go = held
        (holds, held) = (false, [])
        go.forEach { $0() }
    }
    nonisolated override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || guardian.responds(to: selector) }
    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? { guardian }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let isApps = [.reload, .backForward].contains(action.navigationType)
            || action.navigationType == .other && action.request.timeoutInterval == WebBlockGuard.appsTimeout
        if isApps { asked += 1 }
        guard isApps, holds else { return guardian.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler) }
        guardian.webView(webView, decidePolicyFor: action) { answer in self.held.append { decisionHandler(answer) } }
    }
}

/// #3260: for a second view on the controller of a block: its moves are not the block's. Everything goes on in the view itself.
@MainActor final class WebQuietGuard: NSObject, WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(.allow)
    }
}

@MainActor class WebBlockTestCase: XCTestCase {
    static let internet = "http://page.example.test"

    /// Until the app's load is asked for. With an end: a block that was closed never asks, and a short load can be over.
    func asks(_ block: WebBlock, file: StaticString = #filePath, line: UInt = #line) async {
        let end = ContinuousClock.now + .seconds(5)
        while !block.isAsking, ContinuousClock.now < end { await Task.yield() }
        XCTAssertTrue(block.isAsking, "nothing was asked for: stopping \(block.isStopping), loading \(block.view.isLoading)", file: file, line: line)
    }

    /// A load of the app that is asked for and not further. It begins in this call where macOS can: with a turn of the
    /// main queue in between, WebKit can be done asking before the row looks.
    func loading(_ block: WebBlock, _ url: URL, within limit: Duration = .seconds(15), file: StaticString = #filePath,
                 line: UInt = #line) async -> Task<WebOpenState, Never> {
        let load: Task<WebOpenState, Never>
        if #available(macOS 26, *) { load = Task.immediate { await block.load(url, within: limit) } } else { load = Task { await block.load(url, within: limit) } }
        await asks(block, file: file, line: line)
        return load
    }

    /// Polls `met`; false after `limit`. Every wait of these rows is one of these, but for `settle`.
    func until(_ limit: Duration = .seconds(15), _ met: @MainActor () async -> Bool) async -> Bool {
        let end = ContinuousClock.now + limit
        while ContinuousClock.now < end {
            if await met() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await met()
    }

    /// The one fixed wait, before a victim's zero is counted: nothing tells when a request that must not come is not coming.
    /// 1.5 s, because the control rows' requests all arrive well inside a second on the same servers.
    func settle() async { try? await Task.sleep(for: .milliseconds(1500)) }

    func server(login: String? = nil, https certificate: WebTestCertificate? = nil,
                _ handler: @escaping WebTestServer.Handler = { _, done in done(.init()) }) throws -> WebTestServer {
        let s = try WebTestServer(login: login, https: certificate, handler)
        addTeardownBlock { s.stop() }
        return s
    }

    /// #2917: the one certificate every block takes from a server on this Mac until the row is over; nil: none, as in the app.
    func trusts(_ certificate: WebTestCertificate?) {
        WebBlockGuard.testCertificate = certificate?.der
        addTeardownBlock { @MainActor in WebBlockGuard.testCertificate = nil }
    }

    func servers(_ names: [String]) throws -> [String: WebTestServer] {
        try Dictionary(uniqueKeysWithValues: names.map { ($0, try server()) })
    }

    func server(_ site: WebTestSite) throws -> WebTestServer { try server { site.answer($0, $1) } }

    private var host: EngineHost {
        EngineHost(storageRoot: tempDir("web"), tools: ToolLocator(dch: nil), defaults: scratchDefaults("web"))
    }

    func blocks(_ proxy: WebBlockProxy) -> WebBlocks {
        let b = WebBlocks(host: host, proxy: proxy)
        b.note = { _, _ in }
        return b
    }

    /// With a proxy of its own (#2832). The process's file limit is left alone.
    func blocks(_ parts: WebProxyParts) -> WebBlocks {
        let b = WebBlocks(host: host, parts: parts)
        b.note = { _, _ in }
        b.openFiles = WebOpenFiles(read: { nil }, write: { _ in })
        return b
    }

    /// What `titled` saw of a title that took over 5 s or never came.
    private(set) var late = ""
    private var missed = false

    /// Waits for the title: WebKit reports it apart from the end of the load, at times just after it. In CI a page stood still
    /// for over 5 s (#2990): that is no red, but a LATE PAGE line in the log. Two of these titles came 0.03 s after the first
    /// look at the view, then at 5 s. Now it is at 6 s: a title just after 5 s means a limit of WebKit's own, one just after 6 s
    /// means that the look woke it. The view's address and history entry tell how far the move got (the block reads its title
    /// from the view, so the two never differ). At 8 s the page itself is asked, once and not awaited: it may not answer, and a
    /// title that always comes right after the question points to the question waking it. After the first miss of a test 5 s.
    func titled(_ blocks: WebBlocks, _ id: String, _ title: String, line: UInt = #line) async -> Bool {
        let start = ContinuousClock.now
        func isThere() -> Bool { blocks.state(of: id)?.title == title }
        func seconds() -> String { String(format: "%.2f s", (ContinuousClock.now - start) / .seconds(1)) }
        if await until(.seconds(5), isThere) { return true }
        if !missed, await until(.seconds(1), isThere) {
            late = "LATE PAGE '\(title)' at \(seconds()), line \(line): the view was not looked at"
            print("\(late) \(name)")
            return true
        }
        let view = blocks.view(for: id) as? WKWebView, entry = view?.backForwardList.currentItem?.url.absoluteString ?? "none"
        let had = "the view had '\(view?.title ?? "none")', loading \(view?.isLoading == true), \(view?.url?.absoluteString ?? "none"), entry \(entry) at \(seconds())"
        var said = missed ? "not asked after an earlier miss" : "not asked"
        var came = missed ? false : await until(.seconds(2), isThere)
        if !missed, !came {
            said = "asked at \(seconds()), no answer"
            view?.evaluateJavaScript("JSON.stringify([document.title, document.readyState])") { value, error in
                said = "the page said \(value ?? error ?? "nothing") at \(seconds()), the title there before: \(isThere())"
            }
            came = await until(.seconds(8), isThere)
        }
        if !came { missed = true }
        let state = blocks.state(of: id)
        late = "\(came ? "LATE PAGE" : "NO PAGE") '\(title)' at \(seconds()), line \(line): \(had); \(said); title '\(state?.title ?? "none")', loading \(state?.isLoading == true), address \(state?.address ?? "none")"
        print("\(late) \(name)")
        return came
    }

    /// A window that is never ordered in.
    func hiddenWindow(_ view: NSView?) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        if let view { w.contentView?.addSubview(view) }
        return w
    }

    /// The value of a JavaScript expression as text.
    func js(_ view: NSView?, _ expression: String) async -> String {
        guard let view = view as? WKWebView else { return "no view" }
        do { return try await view.evaluateJavaScript("String(\(expression))") as? String ?? "no text" } catch { return "error \(error)" }
    }
}
