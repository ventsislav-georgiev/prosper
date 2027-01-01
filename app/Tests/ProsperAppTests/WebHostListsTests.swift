import CryptoKit
import ProsperControl
import Foundation
import os
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2921: the hosts of a sign-in in the guard and in the rule list, and the landing. Made-up names only: the product's own proxy, with its
/// password, takes every one of them to one https server of the test.
@MainActor final class WebHostListsTests: WebBlockTestCase {
    nonisolated private static let app = "app.example.test", sign = "sign.idp.test", login = "login.example.test", part = "cdn.parts.test"
    /// Begins with a listed name.
    nonisolated private static let longer = "app.example.test.out.test"

    /// Takes the test's certificate for a made-up name, which the product does not, and writes down every other challenge. The rest
    /// of the delegate is the block's guard.
    private final class Takes: NSObject, WKNavigationDelegate {
        nonisolated let guardian: WebBlockGuard
        private(set) var others: [String] = []
        init(_ guardian: WebBlockGuard) { self.guardian = guardian }
        nonisolated override func responds(to s: Selector!) -> Bool { super.responds(to: s) || guardian.responds(to: s) }
        nonisolated override func forwardingTarget(for s: Selector!) -> Any? { guardian }
        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if let trust = challenge.protectionSpace.serverTrust { return completionHandler(.useCredential, URLCredential(trust: trust)) }
            others.append(challenge.protectionSpace.authenticationMethod)
            completionHandler(.rejectProtectionSpace, nil)
        }
        /// #3355: the guard has answered, and WebKit hears it when the row calls `answer`.
        var holdsAnswer = false
        private(set) var answer: (@MainActor () -> Void)?
        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
            guardian.webView(webView, decidePolicyFor: response) { [self] policy in
                if holdsAnswer { answer = { decisionHandler(policy) } } else { decisionHandler(policy) }
            }
        }
    }
    private var delegates: [Takes] = []
    private func takesCertificates(_ block: WebBlock) {
        let takes = Takes(block.view.guardian)
        delegates.append(takes)
        block.view.navigationDelegate = takes
    }

    private func start(sites: [String] = [app], signin: [String] = [sign, login], parts: [String] = [part], strict: Bool = false) throws -> WebSignInStart {
        let raw = WebSignInTarget.Raw(name: "t", start: "https://\(sites.first ?? "")/start", sites: sites, signin: signin, parts: parts, strict: strict)
        let target = try WebSignInTarget(raw, for: "t")
        return WebSignInStart(session: "api", target: target,
                              signIn: WebSignIn(hosts: target.asking, ends: .now + .seconds(600), asks: { $0.refuse() }, ended: { _, _ in }))
    }

    // MARK: the server

    private struct Seen: Hashable { let host: String, path: String }
    private func seen(_ s: WebTestServer) -> [Seen] { s.requests.map { Seen(host: Self.host($0), path: $0.path) } }
    nonisolated private static func host(_ r: WebTestServer.Request) -> String { field("host", r) ?? "" }
    nonisolated private static func field(_ name: String, _ r: WebTestServer.Request) -> String? {
        r.head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix(name + ":") }
            .map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
    }

    /// Each way a page has to `u`.
    nonisolated private static func way(_ name: String, _ u: String) -> String {
        func later(_ js: String) -> String { "<script>onload = () => setTimeout(() => { \(js) }, 0)</script>" }
        return switch name {
        case "link": "<a id=a href='\(u)'>x</a>" + later("a.click()")
        case "window": "<a id=a target=_blank href='\(u)'>x</a>"   // clicked by `arrived`: WebKit wants a press, or a script of the app
        case "form": "<form id=f method=post action='\(u)'><input name=x value=1></form>" + later("f.submit()")
        case "redirect": later("location.href = '/r?u=' + encodeURIComponent('\(u)')")
        case "frame": "<iframe src='\(u)'></iframe>"
        case "innerframe": "<iframe src='/inner?u=\(u)'></iframe>"
        case "framepost": "<iframe name=n></iframe><form id=f target=n method=post action='\(u)'><input name=x value=1></form>" + later("f.submit()")
        case "fetch": later("fetch('\(u)', {mode: 'no-cors'}).catch(() => {})")
        case "image": "<img src='\(u)'>"
        case "socket": later("new WebSocket('\(u.replacing("https:", with: "wss:"))')")
        case "worker": later("new Worker('/w.js?u=' + encodeURIComponent('\(u)'))")
        case "blob": "<iframe id=i></iframe>" + later("i.src = URL.createObjectURL(new Blob([`<img src='\(u)'>`], {type: 'text/html'}))")
        default: "no such way"
        }
    }
    private static let pageWays = ["link", "window", "form", "redirect"], frameWays = ["frame", "innerframe", "framepost"]
    private static let requestWays = ["fetch", "image", "socket", "worker", "blob"]

    nonisolated private static let site: WebTestServer.Handler = { r, done in
        let u = r.query("u")
        func html(_ body: String, _ headers: [String] = []) {
            done(.init(type: "text/html", body: "<!doctype html><title>\(r.path)</title>" + body, headers: headers))
        }
        if let key = field("sec-websocket-key", r) {
            let answer = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
            return done(.init(status: "101 Switching Protocols", headers: ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Accept: \(answer)"]))
        }
        switch r.path {
        case "/go": html(way(r.query("way"), u))
        case "/r": done(.init(status: "302 Found", headers: ["Location: \(u)"]))
        case "/w.js": done(.init(type: "text/javascript", body: "fetch('\(u)', {mode: 'no-cors'}).catch(() => {})"))
        case "/framed": html("<h1>Around</h1><iframe width=400 height=300 src=\"https://\(sign)/frame\"></iframe>")
        case "/frame": html("<body onclick=\"fetch(`/clicked`)\"><h1>FRAMETEXT</h1><button>FRAMEBUTTON</button></body>")
        case "/consent": html("<h1>SECRETPAGE</h1><a id=a href=\"https://\(app)/home\">Allow</a>")
        case "/x.js": done(.init(type: "text/javascript", body: "window.ran = (window.ran || 0) + 1"))
        case "/inner": html("<iframe src='\(u)'></iframe>")
        case "/never": break
        case "/set":
            let whole = String(host(r).split(separator: ".", maxSplits: 1).last ?? "")
            html("<script>localStorage.setItem('k', '1')</script>",
                 ["own=1; Secure; Path=/", "whole-\(host(r))=1; Domain=\(whole); Secure; Path=/"].map { "Set-Cookie: " + $0 })
        default: html("")
        }
    }

    private func site() throws -> WebTestServer { try server(https: WebTestCertificate.all().named, Self.site) }

    // MARK: each way out, three times

    /// The ways that reached `host`, each in a block of its own. The port takes every name, so only the walls given here stand.
    private func arrived(_ ways: [String], at host: String, guards hosts: WebHostLists?, rules json: String, all: Bool, line: UInt = #line) async throws -> [String] {
        let s = try site(), proxy = WebProxy(parts: WebTestProxies(to: s).parts)
        addTeardownBlock { proxy.stop() }
        _ = try await proxy.start()
        let compiled = try await WebRules(storageRoot: tempDir("web-lists")).compile(tempDir("web-lists"), "row", json), list = try XCTUnwrap(compiled)
        var blocks: [WebBlock] = [], loads: [Task<WebOpenState, Never>] = []
        for way in ways {
            let port = try await proxy.openPort { _ in }
            let block = WebBlock(kind: .internet, rules: list, proxy: WebBlockProxy(port.at), port: port, hosts: hosts)
            takesCertificates(block)
            blocks.append(block)
            let u = "https://\(host)/out-\(way)".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            let url = try XCTUnwrap(URL(string: "https://\(Self.app)/go?way=\(way)&u=\(u)"))
            loads.append(Task { await block.load(url, within: .seconds(15)) })
        }
        if let n = ways.firstIndex(of: "window"), n < loads.count {
            let state = await loads[n].value
            XCTAssertEqual(state, .loaded, "the page with the link for a new window", line: line)
            _ = await js(blocks[n].view, "a.click()")
        }
        func came() -> [String] { ways.filter { way in seen(s).contains { $0.host == host && $0.path == "/out-" + way } } }
        let served = await until { s.saw("/go") == ways.count }
        XCTAssertTrue(served, "\(s.saw("/go")) of \(ways.count) pages were asked for", line: line)
        if all { _ = await until { came().count == ways.count } } else { await settle() }
        let result = came()
        for block in blocks { block.close() }
        for load in loads { _ = await load.value }
        return result
    }

    func testEachWallAloneStopsEachWayToAnUnlistedHostAndWithoutThemEachArrives() async throws {
        let ways = Self.pageWays + Self.frameWays, all = ways + Self.requestWays
        let hosts = WebHostLists(try start()), json = WebRules.json(for: hosts.names), open = WebRules.json(for: .internet)
        let broken = try await arrived(all, at: Self.longer, guards: nil, rules: open, all: true)
        XCTAssertEqual(broken, all, "without the walls")
        let byGuard = try await arrived(ways, at: Self.longer, guards: hosts, rules: open, all: false)
        XCTAssertEqual(byGuard, [], "the guard alone")
        let byRules = try await arrived(all, at: Self.longer, guards: nil, rules: json, all: false)
        XCTAssertEqual(byRules, [], "the rule list alone")
    }

    func testEachWayArrivesAtAListedHostAndAPartIsNeverThePage() async throws {
        let ways = Self.pageWays + Self.frameWays + Self.requestWays
        let two = WebHostLists(try start(sites: [Self.app, Self.longer]))
        let asSite = try await arrived(ways, at: Self.longer, guards: two, rules: WebRules.json(for: two.names), all: true)
        XCTAssertEqual(asSite, ways)
        let hosts = WebHostLists(try start()), json = WebRules.json(for: hosts.names)
        let asPart = try await arrived(Self.frameWays + Self.requestWays, at: Self.part, guards: hosts, rules: json, all: true)
        XCTAssertEqual(asPart, Self.frameWays + Self.requestWays)
        let asPage = try await arrived(Self.pageWays, at: Self.part, guards: hosts, rules: json, all: false)
        XCTAssertEqual(asPage, [], "a part as the page")
    }

    // MARK: the lists

    func testWhatMayBeThePageAndWhatAFrameBeforeAndAfterTheLanding() throws {
        // okta.com is of WebSignInNever; nothing is loaded here.
        let hosts = WebHostLists(try start(parts: [Self.part, Self.login, "x.okta.com"]))
        func page(_ url: String) -> Bool { hosts.allows(URL(string: url), inMainFrame: true) }
        func frame(_ url: String) -> Bool { hosts.allows(URL(string: url), inMainFrame: false) }
        for host in [Self.app, Self.sign, Self.login] { XCTAssertTrue(page("https://\(host)/x") && frame("https://\(host)/x"), host) }
        for host in [Self.part, "x.okta.com"] {
            XCTAssertFalse(page("https://\(host)/"), host)
            XCTAssertTrue(frame("https://\(host)/"), host)
        }
        XCTAssertEqual(hosts.names, [Self.app, Self.sign, Self.login, Self.part, "x.okta.com"])
        hosts.lands()
        XCTAssertTrue(page("https://\(Self.app)/") && frame("https://\(Self.app)/") && frame("https://\(Self.part)/"))
        for host in [Self.sign, Self.login, Self.part, "x.okta.com"] { XCTAssertFalse(page("https://\(host)/"), host) }
        for host in [Self.sign, Self.login, "x.okta.com"] { XCTAssertFalse(frame("https://\(host)/"), "a frame of \(host)") }
        XCTAssertEqual(hosts.names, [Self.app, Self.part, Self.login, "x.okta.com"], "a part stays one for scripts and images")
        for isMain in [true, false] {
            for url in ["https://user:x@\(Self.app)/", "https://user@\(Self.app)/", "https://\(Self.app)./", "https://\(Self.longer)/", "https://x.\(Self.app)/", "https://x\(Self.app)/",
                        "http://\(Self.app)/", "https://\(Self.app):8443/", "http://127.0.0.1/", "https://127.0.0.1/", "http://localhost/", "file:///x", "wss://\(Self.app)/"] {
                XCTAssertFalse(hosts.allows(URL(string: url), inMainFrame: isMain), url)
            }
            XCTAssertFalse(hosts.allows(nil, inMainFrame: isMain))
            XCTAssertTrue(hosts.allows(URL(string: "https://\(Self.app):443/"), inMainFrame: isMain))
            for url in ["about:blank", "about:srcdoc", "data:text/html,x", "blob:https://\(Self.app)/1"] {
                XCTAssertEqual(hosts.allows(URL(string: url), inMainFrame: isMain), !isMain, url)
            }
        }
        for text in ["\(hosts)", String(reflecting: hosts), WebHostLists.outside] { XCTAssertFalse(text.contains("example") || text.contains("idp"), text) }
    }

    func testTheRuleListIsTheOneThatHeldInTheTrial() throws {
        let json = WebRules.json(for: [Self.app])
        XCTAssertTrue(json.hasPrefix(##"[{"action":{"type":"block"},"trigger":{"url-filter":".*"}},{"action":{"type":"ignore-previous-rules"},"trigger":{"url-filter":"^https://app\\.example\\.test/"}},{"action":{"type":"ignore-previous-rules"},"trigger":{"url-filter":"^wss://app\\.example\\.test/"}},{"action":{"type":"ignore-previous-rules"},"trigger":{"url-filter":"^blob:"}},"##), json)
        XCTAssertTrue(json.hasSuffix(WebRules.json(for: .internet).dropFirst()), "today's rules, last")
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(WebRules.json(for: [Self.app, Self.part]).utf8)) as? [[String: [String: Any]]])
        let lets = rules.filter { $0["action"]?["type"] as? String == "ignore-previous-rules" }.compactMap { $0["trigger"]?["url-filter"] as? String }
        XCTAssertEqual(lets.count, 5)
        func passes(_ url: String) -> Bool { lets.contains { url.range(of: $0, options: .regularExpression) != nil } }
        for url in ["https://\(Self.app)/", "wss://\(Self.app)/x", "https://\(Self.part)/a?b", "blob:https://\(Self.app)/1"] { XCTAssertTrue(passes(url), url) }
        for url in ["https://\(Self.longer)/", "https://appxexample.test/", "https://\(Self.app)./", "https://\(Self.app):8443/", "https://user:x@\(Self.app)/", "https://\(Self.app):x@out.test/",
                    "https://\(Self.app)@out.test/", "http://\(Self.app)/", "ws://\(Self.app)/", "https://out.test/?https://\(Self.app)/", "https://x.\(Self.app)/"] {
            XCTAssertFalse(passes(url), url)
        }
    }

    // MARK: a whole block

    private func blocks(_ s: WebTestServer, _ change: (inout WebProxyParts) -> Void = { _ in }) -> WebBlocks {
        var parts = WebTestProxies(to: s).parts
        change(&parts)
        let b = blocks(parts)
        b.loadLimit = .seconds(15)
        b.onView = { [weak self, weak b] id in if let block = b?.blocks[id] { self?.takesCertificates(block) } }
        addTeardownBlock { @MainActor in b.closeAll() }
        return b
    }
    private func opened(_ b: WebBlocks, _ start: WebSignInStart, line: UInt = #line) async throws -> WebBlock {
        let state = await b.open("a", signIn: start)
        XCTAssertEqual(state, .loaded, line: line)
        return try XCTUnwrap(b.blocks["a"], line: line)
    }
    private func goes(_ b: WebBlocks, _ host: String, _ path: String, line: UInt = #line) async {
        let state = await b.open("a", "https://\(host)\(path)")
        XCTAssertEqual(state, .loaded, path, line: line)
        let there = await titled(b, "a", path)
        XCTAssertTrue(there, late, line: line)
    }

    /// Back, forward and the address line, first before the landing, where each works.
    func testAfterTheLandingThePersonsOwnWaysToTheSignInHostStayShut() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start())
        await goes(b, Self.sign, "/login")
        await goes(b, Self.app, "/home")
        block.view.goBack()
        let back = await titled(b, "a", "/login")
        XCTAssertTrue(back, "before the landing: \(late)")
        block.view.goForward()
        let forward = await titled(b, "a", "/home")
        XCTAssertTrue(forward, late)

        let landed = await block.lands()
        XCTAssertTrue(landed)
        XCTAssertEqual(block.port?.names.now, [Self.app, Self.part])
        let asked = seen(s).filter { $0.host == Self.sign }.count
        block.takes(step: block.view.goBack())
        await settle()
        XCTAssertEqual([block.view.url?.path, block.view.title], ["/home", "/home"], "back, also from the page cache")
        XCTAssertEqual(block.blockedHost, WebHostLists.outside)
        XCTAssertFalse(block.isMoving)
        let first = try XCTUnwrap(block.view.backForwardList.backList.first)
        block.view.go(to: first)
        let atStart = await titled(b, "a", "/start")
        XCTAssertTrue(atStart, "a site stays open: \(late)")
        block.view.goForward()
        await settle()
        XCTAssertEqual(block.view.title, "/start", "forward")
        for address in ["https://\(Self.sign)/login", "https://\(Self.part)/", "https://\(Self.longer)/", s.url("/here"), "http://localhost:\(s.port)/here", "http://\(Self.app)/"] {
            let state = await b.open("a", address)
            XCTAssertEqual(state, .refused("only addresses of this sign-in open here"), address)
            XCTAssertTrue(b.blocks["a"] === block && block.view.title == "/start", "\(address): the page stays")
            let direct = try await block.load(XCTUnwrap(URL(string: address)), within: .seconds(5))
            XCTAssertEqual(direct, .failed("blocked \(WebHostLists.outside)"), address)
        }
        XCTAssertEqual(seen(s).filter { $0.host == Self.sign }.count, asked)
        XCTAssertEqual(s.saw("/here"), 0)
        await goes(b, Self.app, "/later")
    }

    func testAReloadOfASignInPageIsRefusedAfterTheLanding() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start())
        await goes(b, Self.sign, "/login")
        let works = await block.reload(within: .seconds(15), toEnd: true)
        XCTAssertEqual(works, .loaded)
        XCTAssertEqual(s.saw("/login"), 2)
        let early = await block.lands()
        XCTAssertFalse(early, "the page on screen is no site")
        XCTAssertEqual(block.hosts?.hasLanded, false)
        block.hosts?.lands()   // the lists alone, as if the page had moved in that moment
        let agents = await block.reload(within: .seconds(5), toEnd: true), persons = await block.reload()
        XCTAssertEqual([agents, persons], [.refused("blocked \(WebHostLists.outside)"), .refused("blocked \(WebHostLists.outside)")])
        await settle()
        XCTAssertEqual(s.saw("/login"), 2)
    }

    /// The tunnels are not cut here: the port has no part in this row.
    func testAnAnswerThatComesAfterTheLandingIsNotShown() async throws {
        let held = OSAllocatedUnfairLock<(@Sendable (WebTestServer.Reply) -> Void)?>(initialState: nil)
        let s = try server(https: WebTestCertificate.all().named) { r, done in
            if r.path == "/late" { held.withLock { $0 = done } } else { Self.site(r, done) }
        }
        let b = blocks(s), block = try await opened(b, start())
        let load = Task { await b.open("a", "https://\(Self.sign)/late") }
        let asked = await until { held.withLock { $0 != nil } }
        XCTAssertTrue(asked)
        block.hosts?.lands()
        held.withLock { $0 }?(.init(type: "text/html", body: "<title>/late</title>"))
        let state = await load.value
        XCTAssertEqual(state, .failed("blocked \(WebHostLists.outside)"))
        XCTAssertNotEqual(block.view.title, "/late")
    }

    /// C5: the product's proxy asks for its password on each connection, and the page keeps streams open to both hosts.
    func testALandingEndsTheStreamsOfTheSignInHostAndNothingElse() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start())
        _ = await js(block.view, """
        (() => { window.now = {}; for (const [k, h] of [['app', '\(Self.app)'], ['sign', '\(Self.sign)']]) {
          const w = new WebSocket('wss://' + h + '/stream'); w.onopen = () => now[k] = 'open'; w.onclose = () => { now[k] = 'closed' };
          fetch('https://' + h + '/never', {mode: 'no-cors'}).catch(() => { now[k + 'fetch'] = 'ended' }) } })()
        """)
        let state = "[now.app, now.appfetch, now.sign, now.signfetch].join()"
        let isOpen = await until { await self.js(block.view, state) == "open,,open," && s.saw("/never") == 2 }
        XCTAssertTrue(isOpen, "the streams")
        let began = ContinuousClock.now, landed = await block.lands(), took = ContinuousClock.now - began
        XCTAssertTrue(landed)
        let ended = await until { await self.js(block.view, state) == "open,,closed,ended" }
        XCTAssertTrue(ended, "the sign-in host's streams end, the site's go on")
        print("WEB LISTS the landing took \(took), the page saw the ends within \(ContinuousClock.now - began)")
        _ = await js(block.view, "fetch('https://\(Self.sign)/more', {mode: 'no-cors'}).catch(() => {}), fetch('https://\(Self.app)/more').catch(() => {}), 1")
        let goesOn = await until { self.seen(s).contains(Seen(host: Self.app, path: "/more")) }
        XCTAssertTrue(goesOn)
        await settle()
        XCTAssertFalse(seen(s).contains(Seen(host: Self.sign, path: "/more")))
        let after = await js(block.view, state)
        XCTAssertEqual(after, "open,,closed,ended")
        XCTAssertEqual(delegates.flatMap(\.others), [], "nothing but the server's certificate was asked about")
    }

    /// The block does not know its port here, and that port takes every name: only the change of the rule list can stop the request.
    func testTheRuleListAloneShutsTheSignInHostsAtTheLanding() async throws {
        let s = try site(), proxy = WebProxy(parts: WebTestProxies(to: s).parts), hosts = WebHostLists(try start())
        addTeardownBlock { proxy.stop() }
        _ = try await proxy.start()
        let port = try await proxy.openPort { _ in }, compiled = await WebRules(storageRoot: tempDir("web-lists")).list(for: hosts)
        let block = WebBlock(hosts: hosts, rules: try XCTUnwrap(compiled), proxy: WebBlockProxy(port.at), port: nil)
        addTeardownBlock { @MainActor in block.close() }
        takesCertificates(block)
        let state = await block.load(hosts.target.start, within: .seconds(15))
        XCTAssertEqual(state, .loaded)
        func asks(_ path: String) async {
            _ = await js(block.view, "fetch('https://\(Self.sign)\(path)', {mode: 'no-cors'}).catch(() => {}), fetch('https://\(Self.app)\(path)').catch(() => {}), 1")
        }
        await asks("/before")
        let came = await until { s.saw("/before") == 2 }
        XCTAssertTrue(came, "both hosts, before the landing")
        let landed = await block.lands()
        XCTAssertTrue(landed)
        await asks("/after")
        let goesOn = await until { self.seen(s).contains(Seen(host: Self.app, path: "/after")) }
        XCTAssertTrue(goesOn)
        await settle()
        XCTAssertFalse(seen(s).contains(Seen(host: Self.sign, path: "/after")))
    }

    /// F3: the proxy's queue stands still, so the port cannot be done. The guard and the rule list are shut by then, and every cookie is still there.
    func testTheCookiesGoOnlyWhenThePortIsDoneAndOnlyThoseOfTheSignInHosts() async throws {
        let hold = DispatchSemaphore(value: 0), stands = OSAllocatedUnfairLock(initialState: false)
        let s = try site()
        let b = blocks(s) { parts in
            let answer = parts.resolve
            parts.resolve = { name, done in
                if name == "hold.parts.test" {
                    stands.withLock { $0 = true }
                    _ = hold.wait(timeout: .now() + 20)
                }
                answer(name, done)
            }
        }
        addTeardownBlock { hold.signal() }
        let block = try await opened(b, start(parts: [Self.part, "hold.parts.test"])), store = block.view.configuration.websiteDataStore
        for host in [Self.sign, Self.login, Self.app] { await goes(b, host, "/set") }
        func cookies() async -> [String] { await store.httpCookieStore.allCookies().map { "\($0.name) \($0.domain)" }.sorted() }
        func records() async -> [String] { await store.dataRecords(ofTypes: [WKWebsiteDataTypeLocalStorage]).map(\.displayName).sorted() }
        let before = await cookies()
        XCTAssertEqual(before, ["own \(Self.app)", "own \(Self.login)", "own \(Self.sign)", "whole-\(Self.app) .example.test", "whole-\(Self.login) .example.test", "whole-\(Self.sign) .idp.test"])
        let stored = await until { await records() == ["example.test", "idp.test"] }
        XCTAssertTrue(stored)
        _ = await js(block.view, "fetch('https://hold.parts.test/', {mode: 'no-cors'}).catch(() => {}), 1")
        let isHeld = await until { stands.withLock { $0 } }
        XCTAssertTrue(isHeld)
        let landing = Task { await block.lands() }
        let begun = await until { block.hosts?.hasLanded == true }
        XCTAssertTrue(begun)
        try await Task.sleep(for: .milliseconds(400))
        let during = await cookies()
        XCTAssertEqual(during, before, "the port is not done")
        hold.signal()
        let landed = await landing.value
        XCTAssertTrue(landed)
        let after = await cookies(), left = await records()
        XCTAssertEqual(after, ["own \(Self.app)", "whole-\(Self.app) .example.test", "whole-\(Self.login) .example.test"], "a cookie the site gets too is the site's")
        XCTAssertEqual(left, ["example.test"])
        let again = await block.lands()
        XCTAssertTrue(again, "a second landing changes nothing")
    }

    func testALandingThatTheEndOfTheBlockOvertakesIsNone() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start())
        let landing = Task { await block.lands() }
        let begun = await until { block.hosts?.hasLanded == true }
        XCTAssertTrue(begun)
        b.close("a")
        let landed = await landing.value, late = await block.lands()
        // Over before the close, or not at all.
        print("WEB LISTS a landing beside a close: \(landed)")
        XCTAssertFalse(late)
        XCTAssertEqual(block.port?.names.now, [])
    }

    // MARK: the port, a new view and the end

    func testASignInHasNoBlockWithoutItsNamesAtThePort() async throws {
        let s = try site(), b = blocks(s), start = try start()
        b.startPort = { proxy, _, onEnd in try await proxy.openPort(onEnd: onEnd) }
        let state = await b.open("a", signIn: start)
        XCTAssertEqual(state, .unavailable)
        XCTAssertTrue(b.view(for: "a") == nil && b.ids.isEmpty)
        let other = blocks(s.proxy), given = await other.open("a", signIn: start)
        XCTAssertEqual(given, .unavailable, "a proxy that is not ours")
        other.closeAll()
        XCTAssertEqual(s.requests.count, 0)
        let good = blocks(s), block = try await opened(good, start)
        XCTAssertEqual(block.port?.names.now, [Self.app, Self.sign, Self.login, Self.part])
        let second = await good.open("a", signIn: start)
        XCTAssertEqual(second, .refused("there is a page already"))
        XCTAssertTrue(good.blocks["a"] === block)
    }

    func testANewViewAfterTheLandingIsAsNarrow() async throws {
        let s = try site(), b = blocks(s), old = try await opened(b, start())
        let landed = await old.lands()
        XCTAssertTrue(landed)
        old.proxyDied()
        await goes(b, Self.app, "/new")
        let new = try XCTUnwrap(b.blocks["a"]), hosts = try XCTUnwrap(new.hosts)
        XCTAssertFalse(new === old)
        XCTAssertTrue(hosts === old.hosts)
        XCTAssertEqual(new.port?.names.now, [Self.app, Self.part])
        let list = await b.rules.list(for: hosts)
        XCTAssertEqual(list?.identifier, "after-\(hosts.id)")
        let state = await b.open("a", "https://\(Self.sign)/login")
        XCTAssertEqual(state, .refused("only addresses of this sign-in open here"))
        XCTAssertFalse(seen(s).contains { $0.host == Self.sign })
    }

    /// F2, and beside it a block that is no sign-in, whose port closes as before.
    func testTheEndOfASignInEmptiesTheListOfItsPort() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start()), port = try XCTUnwrap(block.port)
        b.close("a")
        XCTAssertEqual(port.names.now, [])
        let other = try await opened(b, start()), second = try XCTUnwrap(other.port)
        XCTAssertFalse(other.hosts === block.hosts)
        b.cut("a")
        XCTAssertEqual(second.names.now, [])
        let plain = await b.open("b", "https://\(Self.longer)/plain")
        XCTAssertEqual(plain, .loaded)
        let ordinary = try XCTUnwrap(b.blocks["b"]), its = try XCTUnwrap(ordinary.port)
        XCTAssertTrue(ordinary.hosts == nil && its.names.now == nil)
        let isNarrowed = await ordinary.lands()
        XCTAssertFalse(isNarrowed)
        b.close("b")
        XCTAssertTrue(its.names.now == nil)
        let over = await until { its.isOver && port.isOver && second.isOver }
        XCTAssertTrue(over)
    }

    func testTheCompiledListsLieInAFolderThatGoesWithTheSignIn() async throws {
        let s = try site(), b = blocks(s), folders = WebBox<[URL]>([]), compile = b.rules.compile
        b.rules.compile = { folder, name, json in
            folders.value.append(folder)
            return try await compile(folder, name, json)
        }
        func isThere(_ url: URL?) -> Bool { url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
        for all in [false, true] {
            folders.value = []
            let block = try await opened(b, start()), folder = try XCTUnwrap(folders.value.first)
            XCTAssertEqual(folders.value, [folder, folder])
            XCTAssertEqual(folder.lastPathComponent, block.hosts?.id)
            XCTAssertTrue(isThere(folder))
            if all { b.closeAll() } else { b.close("a") }
            XCTAssertFalse(isThere(folder))
        }
        // The end comes while the second list compiles.
        let waits = WebBox(false), go = WebBox(false)
        b.rules.compile = { folder, name, json in
            let list = try await compile(folder, name, json)
            if name.hasPrefix("after-") {
                (folders.value, waits.value) = ([folder], true)
                while !go.value { try? await Task.sleep(for: .milliseconds(5)) }
            }
            return list
        }
        let start = try start(), open = Task { await b.open("a", signIn: start) }
        let there = await until { waits.value }
        XCTAssertTrue(there)
        b.close("a")
        _ = try await compile(folders.value.first ?? tempDir("web-lists"), "written-late", WebRules.json(for: []))
        go.value = true
        let state = await open.value
        XCTAssertEqual(state, .failed("the block was closed, or opened again"))
        XCTAssertFalse(isThere(folders.value.first))
        // What a crash left goes with the next start.
        let root = tempDir("web-lists"), left = root.appendingPathComponent("web-block/sign-ins/x", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        _ = WebRules(storageRoot: root)
        XCTAssertFalse(isThere(left))
    }

    func testWhenOneListDoesNotCompileNothingLoads() async throws {
        for broken in ["until-", "after-"] {
            let s = try site(), b = blocks(s), compile = b.rules.compile
            b.rules.compile = { folder, name, json in name.hasPrefix(broken) ? nil : try await compile(folder, name, json) }
            let state = try await b.open("a", signIn: start())
            XCTAssertEqual(state, .unavailable, broken)
            XCTAssertTrue(b.ids.isEmpty, broken)
            XCTAssertEqual(s.connections, 0, broken)
        }
    }

    /// WebPageScript takes both away in every block; the rule list and the proxy see neither.
    func testASignInBlockHasNoWebRTCAndIsAsStrictAsItsTarget() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start())
        XCTAssertFalse(block.isStrict)
        let types = "[typeof RTCPeerConnection, typeof webkitRTCPeerConnection, typeof WebTransport].join()"
        let before = await js(block.view, types)
        let landed = await block.lands(), after = await js(block.view, types)
        XCTAssertTrue(landed)
        XCTAssertEqual([before, after], ["undefined,undefined,undefined", "undefined,undefined,undefined"])
        let state = await b.open("a", "https://\(Self.app)/again", strict: true)
        XCTAssertEqual(state, .loaded)
        XCTAssertTrue(b.blocks["a"] === block && !block.isStrict, "the target says how strict it is")
    }
}

// MARK: - the landing (#3355)

@MainActor private final class LandingHost: WebBlockHost {
    var placed: [String] = [], removed: [String] = []
    func place(_ id: String, beside session: String) -> WebPlacement { placed.append(id); return .shown }
    func remove(_ id: String) { removed.append(id) }
    func isLive(session: String) -> Bool { session == "api" }
}

/// The commands, the requests and a real block at the test's server; only the phone and the clock are made up.
@MainActor private final class Landing {
    let b: WebBlocks, host = LandingHost(), commands: WebBlockCommands, rig: SignInRig
    var registry = ControlRegistry()
    private var ids = 0

    init(_ b: WebBlocks, takes: @escaping @MainActor (WebBlock) -> Void) {
        self.b = b
        commands = WebBlockCommands(blocks: b, host: host)
        let open = commands.signIns.seams.open, close = commands.signIns.seams.close
        rig = SignInRig(commands.signIns)
        commands.register(into: &registry)
        commands.newID = { [unowned self] in ids += 1; return "w-\(ids)" }
        commands.signIns.seams.open = { [unowned self] in rig.starts.append($0); return await open($0) }
        commands.signIns.seams.close = { [unowned self] in rig.closed.append($0); return close($0) }
        b.onView = { [weak b] id in if let block = b?.blocks[id] { takes(block) } }
    }

    func send(_ command: String, _ args: [String: ControlJSON] = [:]) async throws -> ControlReply {
        await registry.reply(to: try JSONEncoder().encode(ControlRequest(cmd: command, args: args, from: "api")))
    }
    func fields(_ reply: ControlReply) -> [String: ControlJSON] { if case .object(let o)? = reply.result { o } else { ["error": .string("\(reply)")] } }
}

extension WebHostListsTests {
    private func landing(_ s: WebTestServer) -> Landing { Landing(blocks(s)) { [weak self] in self?.takesCertificates($0) } }

    private func raw(parts: [String] = [part]) -> WebSignInTarget.Raw {
        .init(name: "t", start: "https://\(Self.app)/start", sites: [Self.app], signin: [Self.sign, Self.login], parts: parts, strict: false)
    }

    /// Opened, its start page there.
    private func opened(_ l: Landing, _ raw: WebSignInTarget.Raw? = nil, line: UInt = #line) async throws -> (WebSignInRequest, WebBlock) {
        let request = try l.rig.ask("t")
        XCTAssertEqual(l.commands.signIns.open(request.id, raw ?? self.raw(), by: "n-phone"), .state(.page), line: line)
        let isThere = await until { request.block != nil || request.state.isOver }
        XCTAssertTrue(isThere, line: line)
        return (request, try XCTUnwrap(request.block.flatMap { l.b.blocks[$0] }, line: line))
    }

    /// As a script of the page does it.
    private func moves(_ block: WebBlock, _ host: String, _ path: String, line: UInt = #line) async {
        _ = await js(block.view, "location.href = 'https://\(host)\(path)', 1")
        let isThere = await until { block.view.title == path && block.address == "https://\(host)" && !block.view.isLoading }
        XCTAssertTrue(isThere, "\(path) did not come", line: line)
    }

    private func isIn(_ request: WebSignInRequest, _ state: WebSignInState, line: UInt = #line) async {
        let came = await until { request.state == state }
        XCTAssertTrue(came, "\(request.state.rawValue) and not \(state.rawValue)", line: line)
    }

    // MARK: C4

    /// From Open to the login: the page goes through a sign-in host, has its answer there, asks for a consent and comes back to the site.
    func testAWholeSignInLandsOnTheSite() async throws {
        let s = try site(), l = landing(s), (request, block) = try await opened(l), store = block.view.configuration.websiteDataStore
        let id = try XCTUnwrap(request.block)
        XCTAssertEqual(block.port?.names.now, [Self.app, Self.sign, Self.login, Self.part])
        XCTAssertFalse(l.commands.isSpare(id), "a page that is closed to save memory would be signed out")
        await moves(block, Self.sign, "/set")
        await moves(block, Self.app, "/home")
        XCTAssertEqual(request.state, .page, "a site before the signature is no landing")
        await moves(block, Self.sign, "/set")
        try l.rig.sent(request)
        XCTAssertEqual(request.state, .sent)
        XCTAssertFalse(request.needsPerson)
        let shown = l.host.placed.count
        await moves(block, Self.sign, "/consent")
        let isOffered = await until { request.needsPerson }
        XCTAssertTrue(isOffered)
        XCTAssertEqual(l.host.placed.count, shown + 1, "the pane is shown once more")
        XCTAssertEqual(request.until, l.rig.start + .seconds(600), "#3464: time for the person")
        let waits = l.fields(try await l.send("web.sign_in", ["id": .string(request.id)]))
        XCTAssertEqual(waits, ["id": .string(request.id), "state": .string("sent"), "target": .string("t"), "block": .string(id), "reason": .string(WebSignIns.personsPage)])
        for (command, args) in [("web.click", ["ref": ControlJSON.string("s1:e1")]), ("web.snapshot", [:])] {
            let no = try await l.send(command, args.merging(["block": .string(id)]) { a, _ in a })
            XCTAssertEqual(no, .failure(WebBlockCommands.shutWords, code: "busy"), command)
        }
        _ = await js(block.view, "a.click(), 1")   // the person's
        await isIn(request, .signedIn)
        XCTAssertFalse(request.needsPerson)
        XCTAssertEqual(block.address, "https://\(Self.app)")
        XCTAssertEqual(block.port?.names.now, [Self.app, Self.part])
        let left = await store.httpCookieStore.allCookies().map(\.domain).filter { $0.hasSuffix("idp.test") }
        XCTAssertEqual(left, [])
        let done = l.fields(try await l.send("web.sign_in", ["id": .string(request.id)]))
        XCTAssertEqual(done, ["id": .string(request.id), "state": .string("signed_in"), "target": .string("t"), "block": .string(id)])
        let settled = await until { !block.view.isLoading }
        XCTAssertTrue(settled)
        let sees = try await l.send("web.snapshot", ["block": .string(id)])
        XCTAssertEqual(sees.ok, true, "the agent has its eyes back: \(sees)")
        XCTAssertFalse(l.rig.notes.joined().contains("test"))
        XCTAssertTrue(l.commands.signIns.end(login: try XCTUnwrap(request.login)))
        XCTAssertEqual(block.port?.names.now, [])
        XCTAssertTrue(l.b.ids.isEmpty)
    }

    /// #3621: their passkey counts as signing in, as a press of theirs does.
    func testThePasskeyOfThePersonSetsTheMark() async throws {
        let s = try site(), l = landing(s), host = "acme.okta-emea.com"
        let (request, block) = try await opened(l, .init(name: "t", start: "https://\(Self.app)/start", sites: [Self.app], signin: [host], parts: [Self.part], strict: false))
        await moves(block, host, "/set")
        XCTAssertFalse(block.personSignedIn)
        try l.rig.sent(request)
        XCTAssertTrue(block.personSignedIn)
    }

    /// #3622: on a host of no list it is noted as a typed password is.
    func testThePasskeyOfThePersonIsNotedOnAnyOtherHost() async throws {
        let s = try site(), l = landing(s), host = "login.idp.test"
        let (request, block) = try await opened(l, .init(name: "t", start: "https://\(Self.app)/start", sites: [Self.app], signin: [host], parts: [Self.part], strict: false))
        await moves(block, host, "/set")
        XCTAssertNil(block.found.typedOn)
        try l.rig.sent(request)
        XCTAssertEqual(block.found.typedOn, host)
        XCTAssertTrue(block.personSignedIn)
    }

    /// The removal is held: the walls are narrow already, and nobody is told of a login.
    func testNoLoginBeforeEverythingIsReadBack() async throws {
        let s = try site(), l = landing(s), (request, block) = try await opened(l), waits = WebBox(false), go = WebBox(false)
        await moves(block, Self.sign, "/set")
        block.empties = { hosts, store in
            waits.value = true
            while !go.value { try? await Task.sleep(for: .milliseconds(5)) }
            return await hosts.empties(store)
        }
        try l.rig.sent(request)
        await moves(block, Self.app, "/home")
        let isHeld = await until { waits.value }
        XCTAssertTrue(isHeld)
        XCTAssertEqual(block.hosts?.hasLanded, true)
        XCTAssertEqual(block.port?.names.now, [Self.app, Self.part], "the port is narrow before anything is removed")
        XCTAssertEqual(request.state, .sent)
        XCTAssertTrue(l.commands.signIns.sight(of: "w-1").isShut)
        let signIn = try XCTUnwrap(l.rig.starts.last).signIn
        signIn.asks(WebPasskeyQuestion(id: UUID(), ask: try PasskeySample.ask()))
        XCTAssertTrue(request.question == nil && request.state == .sent, "no question from the landing on")
        go.value = true
        await isIn(request, .signedIn)
    }

    func testALandingThatFailsLeavesNothing() async throws {
        for isClosed in [false, true] {
            let s = try site(), l = landing(s), (request, block) = try await opened(l), waits = WebBox(false), go = WebBox(false), port = block.port
            await moves(block, Self.sign, "/set")
            block.empties = { _, _ in
                waits.value = true
                while !go.value { try? await Task.sleep(for: .milliseconds(5)) }
                return isClosed   // something was still there
            }
            try l.rig.sent(request)
            _ = await js(block.view, "location.href = 'https://\(Self.app)/home', 1")
            let isHeld = await until { waits.value }
            XCTAssertTrue(isHeld)
            if isClosed { l.b.close("w-1") }
            go.value = true
            await isIn(request, .failed)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(request.state == .failed && request.login == nil)
            XCTAssertTrue(l.b.ids.isEmpty && l.commands.owners.isEmpty)
            XCTAssertEqual(port?.names.now, [])
            let over = l.fields(try await l.send("web.sign_in", ["id": .string(request.id)]))
            XCTAssertEqual(over, ["id": .string(request.id), "state": .string("failed"), "target": .string("t"), "reason": .string(WebSignIns.broken)])
        }
    }

    func testASignInWhoseStartPageDoesNotLoadIsNone() async throws {
        let s = try site(), l = landing(s), request = try l.rig.ask("t")
        l.b.startPort = { proxy, _, onEnd in try await proxy.openPort(onEnd: onEnd) }   // a port that takes every host
        _ = l.commands.signIns.open(request.id, raw(), by: "n-phone")
        await isIn(request, .failed)
        XCTAssertTrue(request.block == nil && l.b.ids.isEmpty && l.commands.owners.isEmpty)
        let isGone = await until { l.host.removed == ["w-1"] }
        XCTAssertTrue(isGone, "its pane")
        XCTAssertEqual(s.requests.count, 0)
    }

    /// The end comes while the block still opens.
    func testAnEndWhileTheBlockOpensLeavesNoBlock() async throws {
        let s = try site(), l = landing(s), go = WebBox(false), port = l.b.startPort, request = try l.rig.ask("t")
        l.b.startPort = { proxy, names, onEnd in
            while !go.value { try? await Task.sleep(for: .milliseconds(5)) }
            return try await port(proxy, names, onEnd)
        }
        _ = l.commands.signIns.open(request.id, raw(), by: "n-phone")
        let isSeated = await until { l.commands.owners["w-1"] != nil }
        XCTAssertTrue(isSeated)
        l.commands.signIns.endAll()
        XCTAssertEqual(request.state, .gone)
        XCTAssertTrue(l.b.ids.isEmpty && l.commands.owners.isEmpty, "at once, not after the load")
        go.value = true
        let isGone = await until { l.host.removed.count == 2 }   // by the end, and by the open that finds it over
        XCTAssertTrue(isGone)
        XCTAssertTrue(l.b.ids.isEmpty && request.state == .gone && request.block == nil)
        XCTAssertEqual(l.rig.closed, ["w-1"])
        XCTAssertEqual(s.requests.count, 0)
    }

    // MARK: M3.6

    /// Every command that names a block, by the registry's own list: a new one that goes round the gate answers something else here.
    func testNoCommandSeesThePageBetweenTheSignatureAndTheLanding() async throws {
        let s = try site(), l = landing(s), go = WebBox(false), port = l.b.startPort
        l.b.startPort = { proxy, names, onEnd in
            while !go.value { try? await Task.sleep(for: .milliseconds(5)) }
            return try await port(proxy, names, onEnd)
        }
        let request = try l.rig.ask("t")
        _ = l.commands.signIns.open(request.id, raw(), by: "n-phone")
        let isSeated = await until { l.commands.owners["w-1"] != nil }
        XCTAssertTrue(isSeated)
        func walk(_ what: String, line: UInt = #line) async throws {
            var walked: [String] = [], without: [String] = []
            for (name, command) in l.registry.commands.sorted(by: { $0.key < $1.key }) {
                guard command.args["block"] != nil else { without.append(name); continue }
                if name == "web.close" { continue }
                var args: [String: ControlJSON] = [:]
                for (key, arg) in command.args where arg.required {
                    args[key] = arg.type == "array" ? .array([.object(["click": .string("s1:e1")])]) : .string(key == "url" ? "https://\(Self.app)/" : "s1:e1")
                }
                args["block"] = .string("w-1")
                let reply = try await l.send(name, args)
                XCTAssertEqual(reply, .failure(WebBlockCommands.shutWords, code: "busy"), "\(name), \(what)", line: line)
                walked.append(name)
            }
            XCTAssertEqual(without, ["web.list", "web.sign_in"], "a command without a block shows nothing of a page", line: line)
            XCTAssertGreaterThanOrEqual(walked.count, 12, line: line)
            guard case .array(let rows)? = l.fields(try await l.send("web.list"))["blocks"], case .object(let row)? = rows.first else { return XCTFail("no list", line: line) }
            XCTAssertEqual([row["address"], row["title"]], [.string(""), .string("")], what, line: line)
        }
        try await walk("while it opens")
        go.value = true
        let isThere = await until { request.block != nil }
        XCTAssertTrue(isThere)
        let block = try XCTUnwrap(l.b.blocks["w-1"]), owner = try XCTUnwrap(l.commands.owners["w-1"])
        await moves(block, Self.sign, "/login")
        let sees = try await l.send("web.snapshot", ["block": .string("w-1")])
        XCTAssertEqual(sees.ok, true, "before the signature the agent goes on in it: \(sees)")
        XCTAssertTrue(owner.console.isFree())
        let running = Task { try await l.send("web.wait", ["block": .string("w-1"), "text": .string("never there")]) }
        let runs = await until { owner.running?.isWait == true }
        XCTAssertTrue(runs)

        try l.rig.sent(request)
        let ended = try await running.value
        XCTAssertEqual(ended, .failure(WebBlockCommands.shutWords, code: "busy"), "what ran into the signature")
        XCTAssertFalse(owner.console.isFree())
        try await walk("with the answer")
        let again = try l.rig.question(request)
        XCTAssertEqual(request.state, .question)
        try await walk("the page asks once more")
        try l.rig.ends(again, .stopped)
        await moves(block, Self.sign, "/consent")
        let isOffered = await until { request.needsPerson }
        XCTAssertTrue(isOffered)
        try await walk("a page for the person")
        let closed = try await l.send("web.close", ["block": .string("w-1")])
        XCTAssertEqual(closed.ok, true, "closing is left")
        XCTAssertEqual(request.state, .failed)
    }

    // MARK: G1

    func testAPartThatIsASignInHostGetsNoCookieAfterTheLanding() async throws {
        let held = OSAllocatedUnfairLock<(@Sendable (WebTestServer.Reply) -> Void)?>(initialState: nil)
        let s = try server(https: WebTestCertificate.all().named) { r, done in
            if r.path == "/late" { held.withLock { $0 = done } } else { Self.site(r, done) }
        }
        let b = blocks(s), block = try await opened(b, start(parts: [Self.part, Self.login, "x.okta.com"])), store = block.view.configuration.websiteDataStore
        XCTAssertEqual(block.hosts?.cookieless, [Self.login, "x.okta.com"], "of the never list too")
        await goes(b, Self.login, "/set")
        await goes(b, Self.app, "/set")
        func asks(_ path: String) async {
            _ = await js(block.view, """
            (() => { for (const h of ['\(Self.login)', '\(Self.app)']) fetch('https://' + h + '\(path)', {mode: 'no-cors', credentials: 'include'}).catch(() => {});
              const e = document.createElement('script'); e.src = 'https://\(Self.login)/x.js?\(path)'; document.head.append(e); return 1 })()
            """)
        }
        func sent(_ host: String, _ path: String) -> [String] { s.requests.filter { Self.host($0) == host && $0.path == path }.map { Self.field("cookie", $0) ?? "" } }
        await asks("/before")
        let came = await until { sent(Self.login, "/before").count == 1 && sent(Self.login, "/x.js").count == 1 && sent(Self.app, "/before").count == 1 }
        XCTAssertTrue(came)
        XCTAssertTrue(sent(Self.login, "/before").allSatisfy { $0.contains("own=1") }, "before the landing it has its cookie")
        _ = await js(block.view, "fetch('https://\(Self.login)/late', {mode: 'no-cors', credentials: 'include'}).catch(() => {}), 1")
        let isHeld = await until { held.withLock { $0 != nil } }
        XCTAssertTrue(isHeld)
        let landed = await block.lands()
        XCTAssertTrue(landed)
        let cookies = store.httpCookieStore, gone = await cookies.allCookies().contains { $0.domain == Self.login }
        XCTAssertFalse(gone)
        held.withLock { $0 }?(.init(type: "text/plain", body: "late", headers: ["Set-Cookie: late=1; Secure; Path=/"]))
        await settle()
        let isBack = await cookies.allCookies().contains { $0.name == "late" }
        print("WEB LANDING the late answer's cookie is stored: \(isBack)")
        // Whatever WebKit made of the late one, there is a cookie now.
        await cookies.setCookie(try XCTUnwrap(HTTPCookie(properties: [.name: "new", .value: "1", .domain: Self.login, .path: "/", .secure: "TRUE"])))
        await asks("/after")
        let goesOn = await until { sent(Self.login, "/after").count == 1 && sent(Self.login, "/x.js").count == 2 && sent(Self.app, "/after").count == 1 }
        XCTAssertTrue(goesOn, "scripts and requests still go there")
        let ran = await until { await self.js(block.view, "String(window.ran)") == "2" }
        XCTAssertTrue(ran, "and run")
        XCTAssertEqual(sent(Self.login, "/after") + [sent(Self.login, "/x.js").last ?? "none"], ["", ""])
        XCTAssertTrue(sent(Self.app, "/after").allSatisfy { $0.contains("own=1") }, "the site keeps its own")
        let json = WebRules.json(for: [Self.app, Self.login], cookieless: [Self.login])
        XCTAssertTrue(json.contains(#""^wss://app"#) && !json.contains(#""^wss://login"#), json)
    }

    // MARK: G2

    /// A block at a port it does not know, so that the landing cuts no tunnel and the held page can still come.
    private func alone(_ s: WebTestServer) async throws -> WebBlock {
        let proxy = WebProxy(parts: WebTestProxies(to: s).parts), hosts = WebHostLists(try start())
        addTeardownBlock { proxy.stop() }
        _ = try await proxy.start()
        let port = try await proxy.openPort { _ in }, compiled = await WebRules(storageRoot: tempDir("web-lists")).list(for: hosts)
        let block = WebBlock(hosts: hosts, rules: try XCTUnwrap(compiled), proxy: WebBlockProxy(port.at), port: nil)
        addTeardownBlock { @MainActor in block.close() }
        takesCertificates(block)
        let state = await block.load(hosts.target.start, within: .seconds(15))
        XCTAssertEqual(state, .loaded)
        return block
    }

    func testAPageLetInJustBeforeTheLandingIsNoLogin() async throws {
        for isAfter in [false, true] {
            let s = try site(), block = try await alone(s), takes = try XCTUnwrap(delegates.last), waits = WebBox(false), go = WebBox(isAfter)
            block.empties = { hosts, store in
                waits.value = true
                while !go.value { try? await Task.sleep(for: .milliseconds(5)) }
                return await hosts.empties(store)
            }
            takes.holdsAnswer = true
            _ = await js(block.view, "location.href = 'https://\(Self.sign)/login', 1")
            let isHeld = await until { takes.answer != nil }
            XCTAssertTrue(isHeld)
            XCTAssertEqual(block.address, "https://\(Self.app)")
            let landing = Task { await block.lands() }
            let begun = await until { waits.value }
            XCTAssertTrue(begun)
            if isAfter {
                let landed = await landing.value
                XCTAssertTrue(landed)
                takes.answer?()
                let ended = await until { block.crashed }
                XCTAssertTrue(ended, "a page the lists do not allow ends the block")
                XCTAssertEqual(block.address, "")
                let isOver = await until { block.whyOver == WebBlock.outsideCame }
                XCTAssertTrue(isOver)
            } else {
                takes.answer?()
                let came = await until { block.address == "https://\(Self.sign)" }
                XCTAssertTrue(came)
                go.value = true
                let landed = await landing.value
                XCTAssertFalse(landed, "the page on screen is no site")
            }
        }
    }

    // MARK: a frame of a sign-in host

    func testNoLandingOnAPageWithALivingFrameOfASignInHost() async throws {
        let s = try site(), l = landing(s), (request, block) = try await opened(l)
        XCTAssertEqual(block.landingHost, Self.app)
        await moves(block, Self.app, "/framed")
        let isFramed = await until { s.saw("/frame") == 1 && !block.view.isLoading }
        XCTAssertTrue(isFramed)
        XCTAssertNil(block.landingHost)
        let window = hiddenWindow(block.view), id: [String: ControlJSON] = ["block": .string("w-1")]
        // What such a frame would give an agent; the same before the signature as after a landing.
        let nodes = try await l.send("web.snapshot", id), text = String(decoding: try JSONEncoder().encode(nodes), as: UTF8.self)
        let picture = l.fields(try await l.send("web.screenshot", id))
        print("WEB LANDING a living frame, snapshot: \(text)")
        print("WEB LANDING a living frame, picture: covered \(String(describing: picture["covered"])) \(String(describing: picture["error"]))")
        for (n, ref) in text.matches(of: /"(s\d+:e\d+)"/).map({ String($0.1) }).enumerated() where n < 6 {
            let click = try await l.send("web.click", id.merging(["ref": .string(ref)]) { a, _ in a })
            print("WEB LANDING a living frame, click \(ref): ok \(String(describing: click.ok)) \(click.code ?? "")")
        }
        await settle()
        print("WEB LANDING a living frame heard \(s.saw("/clicked")) clicks")
        XCTAssertFalse(text.contains("FRAMETEXT") || text.contains("FRAMEBUTTON"), text)

        try l.rig.sent(request)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(request.state == .sent && block.hosts?.hasLanded == false, "it waits for the next page")
        await moves(block, Self.app, "/home")
        await isIn(request, .signedIn)
        withExtendedLifetime(window) {}
    }

    /// The site asks itself, and its page may stay: with nothing of a sign-in host in it, it lands there.
    func testASiteThatAsksItselfLandsWhereItIs() async throws {
        let s = try site(), l = landing(s), (request, _) = try await opened(l)
        try l.rig.sent(request)
        XCTAssertEqual(request.state, .sent, "not before the removal")
        await isIn(request, .signedIn)
        XCTAssertEqual(l.rig.notes, ["waiting", "page", "question", "sent", "signed_in"])
    }

    /// #3464: it asks itself and stays, with a living frame of a sign-in host: loaded anew once, and nobody sees it before the landing.
    func testASiteThatKeepsSuchAFrameIsLoadedAnewAndLands() async throws {
        let framed = "<!doctype html><title>there</title><iframe src=\"https://\(Self.sign)/frame\"></iframe>"
        for isForm in [false, true] {
            let isAnew = OSAllocatedUnfairLock(initialState: false), held = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
            let s = try server(https: WebTestCertificate.all().named) { r, done in
                guard r.path == "/stays" else { return Self.site(r, done) }
                let answer: @Sendable () -> Void = { done(.init(type: "text/html", body: framed)) }
                if isAnew.withLock({ $0 }) { held.withLock { $0 = answer } } else { answer() }
            }
            func pages() -> [String] { s.requests.filter { $0.path == "/stays" }.map(\.method) }
            let l = landing(s), (request, block) = try await opened(l)
            await moves(block, Self.sign, "/set")
            await moves(block, Self.app, "/home")
            _ = await js(block.view, isForm
                ? "(() => { const f = document.createElement(`form`); f.method = `post`; f.action = `/stays`; document.body.append(f); f.submit(); return 1 })()"
                : "location.href = `/stays#here`, 1")
            let isThere = await until { block.view.title == "there" && s.saw("/frame") == 1 && !block.view.isLoading }
            XCTAssertTrue(isThere)
            try l.rig.sent(request, from: Self.app)
            XCTAssertTrue(request.state == .sent && block.hosts?.hasLanded == false)
            isAnew.withLock { $0 = true }
            l.rig.passes(WebSignIns.untilAnew)
            l.commands.signIns.tick()
            let isAsked = await until { held.withLock { $0 != nil } }
            XCTAssertTrue(isAsked)
            XCTAssertEqual(request.state, .sent)
            XCTAssertEqual(block.hosts?.hasLanded, true, "the walls are narrow before the page comes")
            for command in ["web.snapshot", "web.screenshot", "web.console", "web.reload"] {
                let no = try await l.send(command, ["block": .string("w-1")])
                XCTAssertEqual(no, .failure(WebBlockCommands.shutWords, code: "busy"), command)
            }
            held.withLock { $0 }?()
            await isIn(request, .signedIn)
            XCTAssertEqual(pages(), [isForm ? "POST" : "GET", "GET"], "once, and no form a second time")
            XCTAssertEqual(block.port?.names.now, [Self.app, Self.part])
            let left = await block.view.configuration.websiteDataStore.httpCookieStore.allCookies().map(\.domain).filter { $0.hasSuffix("idp.test") }
            XCTAssertEqual(left, [])
            let isDone = await until { !block.view.isLoading }
            XCTAssertTrue(isDone)
            XCTAssertEqual(s.saw("/frame"), 1, "the frame does not come again")
            XCTAssertEqual(l.rig.notes, ["waiting", "page", "question", "sent", "signed_in"])
        }
    }

    /// #3464: loaded anew it wants the sign-in host.
    func testASiteThatCannotLandWhenLoadedAnewFails() async throws {
        let isAnew = OSAllocatedUnfairLock(initialState: false)
        let s = try server(https: WebTestCertificate.all().named) { r, done in
            if r.path == "/framed", isAnew.withLock({ $0 }) { done(.init(status: "302 Found", headers: ["Location: https://\(Self.sign)/login"])) } else { Self.site(r, done) }
        }
        let l = landing(s), (request, block) = try await opened(l), port = block.port
        await moves(block, Self.app, "/framed")
        let isFramed = await until { s.saw("/frame") == 1 && !block.view.isLoading }
        XCTAssertTrue(isFramed)
        try l.rig.sent(request, from: Self.app)
        isAnew.withLock { $0 = true }
        l.rig.passes(WebSignIns.untilAnew)
        l.commands.signIns.tick()
        await isIn(request, .failed)
        XCTAssertEqual(request.reason, WebSignIns.notAnew)
        XCTAssertEqual(s.saw("/framed"), 2, "not a third time")
        XCTAssertFalse(seen(s).contains { $0.host == Self.sign && $0.path == "/login" })
        XCTAssertTrue(l.b.ids.isEmpty && request.login == nil)
        XCTAssertEqual(port?.names.now, [])
    }

    /// #3476: a sign-in host asked and then goes back to a page of the site that holds such a frame.
    func testASiteReachedFromASignInHostIsLoadedAnewAndLands() async throws {
        for way in ["lands", "goes on", "fails"] {
            let isAnew = OSAllocatedUnfairLock(initialState: false)
            let s = try server(https: WebTestCertificate.all().named) { r, done in
                if way == "fails", r.path == "/framed", isAnew.withLock({ $0 }) { done(.init(status: "302 Found", headers: ["Location: https://\(Self.sign)/login"])) } else { Self.site(r, done) }
            }
            let l = landing(s), (request, block) = try await opened(l)
            await moves(block, Self.app, "/framed")
            let isFramed = await until { s.saw("/frame") == 1 && !block.view.isLoading }
            XCTAssertTrue(isFramed, way)
            await moves(block, Self.sign, "/set")
            try l.rig.sent(request, from: Self.sign)
            await moves(block, Self.sign, "/consent")
            let isOffered = await until { request.needsPerson }
            XCTAssertTrue(isOffered, way)
            l.rig.passes(.seconds(300))
            l.commands.signIns.tick()
            await settle()
            XCTAssertTrue(request.state == .sent && request.needsPerson && block.hosts?.hasLanded == false, "\(way): the person is at it")
            XCTAssertEqual(s.saw("/consent"), 1, way)

            let back = try XCTUnwrap(block.view.backForwardList.backList.last { $0.url.path == "/framed" })
            block.view.go(to: back)
            let isBack = await until { block.view.title == "/framed" && block.address == "https://\(Self.app)" && !block.view.isLoading && !request.needsPerson }
            XCTAssertTrue(isBack, way)
            let pages = s.saw("/framed"), frames = s.saw("/frame")
            l.rig.passes(WebSignIns.untilAnew - .seconds(1))
            l.commands.signIns.tick()
            await settle()
            XCTAssertTrue(request.state == .sent && block.hosts?.hasLanded == false, "\(way): not from the signature")
            if way == "goes on" {
                await moves(block, Self.app, "/home")
                await isIn(request, .signedIn)
            }
            isAnew.withLock { $0 = true }
            l.rig.passes(.seconds(1))
            l.commands.signIns.tick()
            await isIn(request, way == "fails" ? .failed : .signedIn)
            await settle()
            XCTAssertEqual(s.saw("/framed"), way == "goes on" ? pages : pages + 1, "\(way): once at most")
            XCTAssertEqual(s.saw("/frame"), frames, "\(way): the frame does not come again")
            XCTAssertEqual(request.reason, way == "fails" ? WebSignIns.notAnew : nil, way)
            XCTAssertEqual(l.b.ids.isEmpty, way == "fails", way)
            XCTAssertEqual(l.rig.notes, ["waiting", "page", "question", "sent", way == "fails" ? "failed" : "signed_in"], way)
        }
    }

    /// #3464: such a page could bring a frame the guard is not asked about, so also one that shows none is no place to land.
    func testAPageFromTheHistoryIsNoPlaceToLand() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start())
        await goes(b, Self.app, "/home")
        await goes(b, Self.app, "/home2")
        XCTAssertEqual(block.landingHost, Self.app)
        block.view.goBack()
        let back = await titled(b, "a", "/home")
        XCTAssertTrue(back, late)
        XCTAssertNil(block.landingHost)
        XCTAssertEqual(s.saw("/frame"), 0)
        await goes(b, Self.app, "/home3")
        XCTAssertEqual(block.landingHost, Self.app)
    }

    /// #3464: a part of the never list that is no sign-in host. Nothing is asked of it here.
    func testAPartOfTheNeverListKeepsNoCookie() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start(parts: [Self.part, "x.okta.com"]))
        let cookies = block.view.configuration.websiteDataStore.httpCookieStore
        for host in ["x.okta.com", Self.part] {
            await cookies.setCookie(try XCTUnwrap(HTTPCookie(properties: [.name: "own", .value: "1", .domain: host, .path: "/", .secure: "TRUE"])))
        }
        let before = await cookies.allCookies().map(\.domain)
        XCTAssertEqual(Set(before), ["x.okta.com", Self.part])
        let landed = await block.lands()
        XCTAssertTrue(landed)
        let after = await cookies.allCookies().map(\.domain)
        XCTAssertEqual(after, [Self.part])
    }

    /// Back to a page of the site that held such a frame: WebKit kept the page, and the landing takes that away.
    func testAPageKeptForBackIsLoadedAnewAfterTheLanding() async throws {
        let s = try site(), b = blocks(s), block = try await opened(b, start())
        await goes(b, Self.app, "/framed")
        let isFramed = await until { s.saw("/frame") == 1 && !block.view.isLoading }
        XCTAssertTrue(isFramed)
        _ = await js(block.view, "window.mark = 'kept', 1")
        await goes(b, Self.app, "/home")
        block.view.goBack()
        let back = await titled(b, "a", "/framed")
        XCTAssertTrue(back, late)
        let before = await js(block.view, "String(window.mark)")
        print("WEB LANDING back before the landing: \(before), and the page may land: \(block.landingHost != nil)")
        XCTAssertNil(block.landingHost, "a page from the history may bring its frames with it")
        _ = await js(block.view, "window.mark = 'kept', 1")
        await goes(b, Self.app, "/home2")
        let landed = await block.lands()
        XCTAssertTrue(landed)
        let asked = seen(s).filter { $0.host == Self.sign }.count
        block.view.goBack()
        let again = await titled(b, "a", "/framed")
        XCTAssertTrue(again, late)
        await settle()
        let after = await js(block.view, "String(window.mark)")
        print("WEB LANDING back after the landing: \(after)")
        XCTAssertEqual(after, "undefined", "the kept page is gone")
        XCTAssertEqual(seen(s).filter { $0.host == Self.sign }.count, asked, "and its frame stays shut")
    }
}

// MARK: - the hosts that were refused (#3591)

extension WebHostListsTests {
    /// What the page of `script` asks for, in order of the names.
    private func told(_ names: [WebSignInMissing.Name]) -> [String] { names.map { "\($0.name) \($0.uses.map(\.rawValue).joined(separator: "+"))" }.sorted() }
    /// An element of the page; "" when it went in.
    private func adds(_ tag: String, _ url: String, to block: WebBlock, line: UInt = #line) async {
        let key = tag == "link" ? "href" : "src"
        let done = await js(block.view, "(() => { const e = document.createElement('\(tag)'); if ('\(tag)' === 'link') e.rel = 'stylesheet'; e.\(key) = '\(url)'; document.documentElement.append(e); return 'added'; })()")
        XCTAssertEqual(done, "added", tag, line: line)
    }
    /// A picture of a host of its own: once that one is told, everything the page asked for before is told too.
    private func fence(_ name: String, _ block: WebBlock, _ missing: WebSignInMissing, line: UInt = #line) async {
        await adds("img", "https://\(name)/", to: block, line: line)
        let came = await until { (missing.before.parts + missing.after.parts).contains { $0.name == name } }
        XCTAssertTrue(came, "\(name) was not told", line: line)
    }

    func testThePageAndTheGuardTellTheHostAndNothingElseOfTheAddress() async throws {
        let s = try site(), l = landing(s), (request, block) = try await opened(l), missing = try XCTUnwrap(request.missed)
        XCTAssertTrue(missing.isEmpty)
        XCTAssertTrue(l.commands.signIns.missing(row: request.id) == nil)
        let window = hiddenWindow(block.view)   // WebKit loads no sound or video for a view without one
        defer { block.view.removeFromSuperview(); window.close() }
        for (tag, host) in [("script", "js.out.test"), ("link", "css.out.test"), ("img", "pic.out.test"), ("video", "film.out.test"), ("audio", "sound.out.test")] {
            await adds(tag, "https://\(host)/secretpath/x?token=secretquery#secretpart", to: block)
        }
        await adds("iframe", "https://frame.out.test/secretpath?token=secretquery", to: block)
        _ = await js(block.view, "location.href = 'https://page.out.test/secretpath?token=secretquery#secretpart', 1")
        let came = await until { missing.count == 7 }
        XCTAssertTrue(came, "\(missing.count) of 7")
        XCTAssertEqual(told(missing.before.pages), ["frame.out.test frame", "page.out.test page"])
        XCTAssertEqual(told(missing.before.parts), ["css.out.test style", "film.out.test media", "js.out.test script", "pic.out.test picture", "sound.out.test media"])
        XCTAssertTrue(missing.after.isEmpty)
        XCTAssertTrue(missing.before.parts.allSatisfy { $0.frame == nil }, "the page itself")

        // Not for https on its usual port, and an address without a name.
        await adds("img", "http://plain.out.test/", to: block)
        await adds("img", "https://port.out.test:8443/", to: block)
        await adds("img", "https://192.0.2.7/", to: block)
        // Made by the page, for an element that loads nothing.
        let made = await js(block.view, """
        (() => { const e = document.createElement('script'); e.type = 'text/plain'; e.src = 'https://made.out.test/'; document.documentElement.append(e);
          e.dispatchEvent(new Event('error')); e.dispatchEvent(new ErrorEvent('error', { message: 'x' })); return 'made'; })()
        """)
        XCTAssertEqual(made, "made")
        await fence("fence.out.test", block, missing)
        XCTAssertEqual(missing.before.parts.count, 6, "the fence alone: \(told(missing.before.parts))")
        XCTAssertEqual(missing.before.unnamed, 1)

        // Nothing of it in a reply, a line of the log, or what writes a value out.
        var out = l.rig.notes.joined()
        for (command, args) in [("web.sign_in", ["id": ControlJSON.string(request.id)]), ("web.list", [:])] { out += "\(try await l.send(command, args))" }
        dump(request, to: &out)
        dump(missing, to: &out)
        dump(missing.before, to: &out)
        dump(l.commands.signIns.rows, to: &out)
        XCTAssertFalse(out.contains("out.test"))

        // The port has one way in, and its name comes from another queue.
        block.port?.misses("socket.out.test")
        let atPort = await until { missing.before.parts.contains { $0.name == "socket.out.test" && $0.uses == [.connection] } }
        XCTAssertTrue(atPort)
    }

    func testAPartInAFrameNamesTheHostOfTheFrameAndADocumentWrittenAnewIsHeard() async throws {
        let s = try site(), l = landing(s), (request, block) = try await opened(l), missing = try XCTUnwrap(request.missed)
        let u = "https://inner.out.test/x".addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        await adds("iframe", "https://\(Self.part)/go?way=image&u=\(u)", to: block)
        let came = await until { missing.before.parts.last?.name == "inner.out.test" }
        XCTAssertTrue(came)
        XCTAssertEqual(missing.before.parts.last?.frame, Self.part)
        _ = await js(block.view, "document.open(), document.write('<p>anew'), document.close(), 1")
        await fence("anew.out.test", block, missing)
    }

    /// An agent's own load and the person's address line, and then the page's own move, before the landing and after it.
    func testWhatIsAskedForByCommandIsNotNotedAndAfterTheLandingNoHostOfTheTargetIs() async throws {
        let s = try site(), l = landing(s), (request, block) = try await opened(l), missing = try XCTUnwrap(request.missed), id = try XCTUnwrap(request.block)
        func commands(_ line: UInt = #line) async throws {
            let had = missing.count
            for host in ["asked.out.test", Self.part] {
                let reply = try await l.send("web.open", ["block": .string(id), "url": .string("https://\(host)/")])
                XCTAssertEqual(reply.ok, false, line: line)
                let state = await l.b.open(id, "https://\(host)/")
                XCTAssertEqual(state, .refused("only addresses of this sign-in open here"), line: line)
            }
            XCTAssertEqual(missing.count, had, line: line)
        }
        try await commands()
        _ = await js(block.view, "location.href = 'https://early.out.test/', 1")
        let early = await until { missing.before.pages.last?.name == "early.out.test" }
        XCTAssertTrue(early)

        await moves(block, Self.sign, "/set")
        try l.rig.sent(request)
        await moves(block, Self.app, "/home")
        await isIn(request, .signedIn)
        try await commands()
        for host in [Self.sign, "late.out.test"] { _ = await js(block.view, "location.href = 'https://\(host)/', 1") }
        let late = await until { missing.after.pages.last?.name == "late.out.test" }
        XCTAssertTrue(late)
        for host in [Self.sign, Self.login] { await adds("img", "https://\(host)/x", to: block) }
        await adds("iframe", "https://\(Self.sign)/frame", to: block)
        await fence("fence.out.test", block, missing)
        XCTAssertEqual(told(missing.after.names), ["fence.out.test picture", "late.out.test page"], "the sign-in hosts are refused on purpose")
        XCTAssertEqual(told(missing.before.names), ["early.out.test page"])
    }

    func testOneDocumentTellsSixteenNamesAndAPageStillHasItsPlace() async throws {
        let s = try site(), l = landing(s), (request, block) = try await opened(l), missing = try XCTUnwrap(request.missed)
        _ = await js(block.view, "Array.from({ length: 40 }, (_, i) => { const e = new Image(); e.src = `https://p${i}.out.test/`; document.documentElement.append(e); }).length")
        let full = await until { missing.before.parts.count == 16 }
        XCTAssertTrue(full, "\(missing.before.parts.count)")
        _ = await js(block.view, "location.href = 'https://needed.out.test/', 1")
        let came = await until { missing.before.pages.last?.name == "needed.out.test" }
        XCTAssertTrue(came)
        XCTAssertFalse(missing.before.isMore, "the script told no seventeenth")
        XCTAssertEqual(missing.before.unnamed, 0)
    }

    /// Any other block has nobody to tell, and hears nothing.
    func testABlockThatIsNoSignInHasNoListener() async throws {
        let s = try site(), b = blocks(s), signIn = try await opened(b, start())
        let state = await b.open("b", "https://\(Self.app)/plain")
        XCTAssertEqual(state, .loaded)
        let plain = try XCTUnwrap(b.blocks["b"])
        func has(_ block: WebBlock) async -> String {
            let value = try? await block.view.evaluateJavaScript("String('missingScript' in (webkit.messageHandlers || {}))", in: nil, contentWorld: WebPageNews.world)
            return value as? String ?? "nothing"
        }
        let inSignIn = block(signIn, hears: WebMissingNews.script.source), inPlain = block(plain, hears: WebMissingNews.script.source)
        XCTAssertEqual([inSignIn, inPlain], [true, false])
        let page = await js(signIn.view, "!!(window.webkit && webkit.messageHandlers && webkit.messageHandlers.missingScript)")
        XCTAssertEqual(page, "false", "the page has no way to it")
        let ours = await has(signIn)
        XCTAssertNotEqual(ours, "nothing")
    }
    private func block(_ block: WebBlock, hears source: String) -> Bool { block.view.configuration.userContentController.userScripts.contains { $0.source == source } }
}
