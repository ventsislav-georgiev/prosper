import CryptoKit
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
