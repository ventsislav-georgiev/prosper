import AppKit
import ProsperControl
import WebKit
import XCTest
@testable import ProsperWebBlock

@MainActor private final class FragmentHost: WebBlockHost {
    func place(_ id: String, beside session: String) -> WebPlacement { .shown }
    func remove(_ id: String) {}
    func isLive(session: String) -> Bool { true }
    func hasEnded(session: String) -> Bool { false }
}

/// Holds the answers to `path` while `holds`.
private final class FragmentGate: @unchecked Sendable {
    private let lock = NSLock()
    private var _holds = false, held: [@Sendable () -> Void] = [], _path = "/one"
    var path: String {
        get { lock.withLock { _path } }
        set { lock.withLock { _path = newValue } }
    }
    var holds: Bool {
        get { lock.withLock { _holds } }
        set {
            let go = lock.withLock { _holds = newValue; defer { if !newValue { held = [] } }; return newValue ? [] : held }
            go.forEach { $0() }
        }
    }
    func pass(_ answer: @escaping @Sendable () -> Void) {
        let now = lock.withLock { if _holds { held.append(answer) }; return !_holds }
        if now { answer() }
    }
}

/// #3356: hands everything on to the guard of the block, and lets the page move at a moment of the app's load.
@MainActor private final class FragmentMover: NSObject, WKNavigationDelegate {
    /// Before the app asks, between its asking and the answer of the guard, after that answer.
    enum Moment: CaseIterable { case before, asking, after }
    private nonisolated(unsafe) let guardian: WebBlockGuard
    private let moment: Moment, script: String
    private var times: Int
    /// The moves of the page and the loads of the app the guard was asked about.
    private(set) var moves = 0, loads: [String] = []
    /// #3371: while it holds, the guard is not asked about a load of the app, and WebKit waits.
    /// #3383: called when the guard has answered a move of the page, before any repeat can go.
    var onMove: (@MainActor () -> Void)?
    var holds = false
    private(set) var held: [@MainActor () -> Void] = []
    /// #3624: called once, in the turn in which the guard let a load of the app go on: WebKit loses a stop there.
    var onLoad: (@MainActor () -> Void)?
    /// Starts and commits are told as those of this load. `mutes`: no start is told. `takesAll`: every answer of a server is let in, without the guard.
    var bears: WKNavigation?, mutes = false, takesAll = false
    /// The pages whose answer of the server was let in.
    private(set) var letIn: [String] = []
    func lets() {
        let go = held
        (holds, held) = (false, [])
        go.forEach { $0() }
    }

    init(_ block: WebBlock, _ moment: Moment, _ script: String = "location.hash='moved';1", times: Int = 1) {
        (guardian, self.moment, self.script, self.times) = (block.view.guardian, moment, script, times)
        super.init()
        block.view.navigationDelegate = self
    }
    nonisolated override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || guardian.responds(to: selector) }
    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? { guardian }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        // No page of these rows reloads itself.
        let url = action.request.url, isReload = action.navigationType == .reload || action.navigationType == .formResubmitted
        let isApps = isReload || action.navigationType == .other && action.request.timeoutInterval == WebBlockGuard.appsTimeout
        if isApps { loads.append(url?.absoluteString ?? "none") } else if url?.fragment != nil { moves += 1 }
        if isApps, holds { return held.append { [guardian] in guardian.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler) } }
        guard isApps, moment != .before, times > 0 else {
            guardian.webView(webView, decidePolicyFor: action, decisionHandler: decisionHandler)
            if !isApps, url?.fragment != nil { onMove?() }
            if isApps, let now = onLoad { onLoad = nil; now() }
            return
        }
        times -= 1
        if moment == .asking { webView.evaluateJavaScript(script) { _, _ in } }
        guardian.webView(webView, decidePolicyFor: action) { [moment] answer in
            guard moment == .asking else { return decisionHandler(answer) }
            Task { try? await Task.sleep(for: .milliseconds(100)); decisionHandler(answer) }
        }
        if moment == .after { webView.evaluateJavaScript(script) { _, _ in } }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if !mutes { guardian.webView(webView, didStartProvisionalNavigation: bears ?? navigation) }
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { guardian.webView(webView, didCommit: bears ?? navigation) }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let decides: @MainActor (WKNavigationResponsePolicy) -> Void = { [weak self] in
            if $0 == .allow, response.isForMainFrame { self?.letIn.append(response.response.url?.absoluteString ?? "none") }
            decisionHandler($0)
        }
        if takesAll { decides(.allow) } else { guardian.webView(webView, decidePolicyFor: response, decisionHandler: decides) }
    }

    /// The app asks for `url`; the page moves at the moment.
    func load(_ block: WebBlock, _ url: String, within limit: Duration = .seconds(15)) throws -> Task<WebOpenState, Never> {
        let url = try XCTUnwrap(URL(string: url))
        if moment == .before { block.view.evaluateJavaScript(script) { _, _ in } }
        return Task { await block.load(url, within: limit) }
    }
}

/// #2854: on an http page that is not on this Mac WebKit loads the page again when the app asks for another fragment, until macOS
/// 27.2 also when the page does (#3356); elsewhere it is a move within the page. A made-up host behind the test's proxy is that page; nothing leaves this Mac.
@MainActor final class WebFragmentTests: WebBlockTestCase {
    private struct Rig {
        let blocks: WebBlocks, gate: FragmentGate, far: WebTestServer, near: WebTestServer
        let commands: WebBlockCommands, registry: ControlRegistry, host: FragmentHost

        @MainActor func view(_ id: String) -> WebBlockView? { blocks.view(for: id) as? WebBlockView }
        @MainActor func block(_ id: String) -> WebBlock? { blocks.blocks[id] }
        /// The whole address of the page on screen.
        @MainActor func shown(_ id: String) -> String { block(id)?.shown?.absoluteString ?? "none" }

        @MainActor func opens(_ url: String, _ who: String, line: UInt = #line) async throws -> String {
            if who == "agent" { return try await agent(["url": url], line: line).block }
            let answer = await commands.openForPerson(beside: "api", address: url)
            guard case .loaded(let id) = answer else { XCTFail("\(answer)", line: line); return "w-none" }
            return id
        }
        /// In the block that is there: "loaded", "over" or what went wrong.
        @MainActor func goes(_ id: String, _ url: String, _ who: String) async throws -> String {
            if who == "agent" { return try await agent(["url": url, "block": id]).state }
            let answer = await commands.go(id, to: url)
            return answer == .loaded(id) ? "loaded" : "\(answer)"
        }
        @MainActor private func agent(_ args: [String: Any], line: UInt = #line) async throws -> (block: String, state: String) {
            let reply = await registry.reply(to: try JSONSerialization.data(withJSONObject: ["cmd": "web.open", "args": args, "from": "api"] as [String: Any]))
            guard case .object(let o)? = reply.result, case .string(let id)? = o["block"], case .string(let state)? = o["state"] else {
                XCTFail("\(reply)", line: line)
                return ("w-none", "no answer")
            }
            return (id, state)
        }
    }

    private func rig(secure: Bool = false) throws -> Rig {
        let site = WebTestSite(), gate = FragmentGate()
        site.page("/one", "<!doctype html><title>one</title><a id=l href='#link'>x</a>")
        site.page("/two", "<!doctype html><title>two</title>")
        site.page("/form", "<!doctype html><title>form</title><form id=f method=post action=/two><input name=a value=1></form>")
        site.page("/slow", "<!doctype html><title>slow</title><img src=/never>")
        site.page("/", "<!doctype html><title>root</title>")
        site.page("/away", "<!doctype html><title>away</title><script>location.replace('http://other.example.test/two')</script>")
        site.page("/leaves", "<!doctype html><title>leaves</title><script>onhashchange=()=>{location.href='/two'}</script>")
        for (name, to) in [("on", "/two"), ("back", "/one")] {
            site.redirect("/moved-\(name)", to: to)
            site.page("/sends-\(name)", "<!doctype html><title>sends</title><script>location.replace('\(to)')</script>")
        }
        let answer: WebTestServer.Handler = { r, done in
            if r.path == gate.path { gate.pass { site.answer(r, done) } } else { site.answer(r, done) }
        }
        let certificate = secure ? try WebTestCertificate.all().named : nil
        if secure { trusts(certificate) }
        let far = try server(answer), near = try server(https: certificate, answer), b = blocks(WebTestProxies(to: far).parts), host = FragmentHost()
        b.loadLimit = .seconds(15)
        let commands = WebBlockCommands(blocks: b, host: host)
        var registry = ControlRegistry()
        commands.register(into: &registry)
        addTeardownBlock { @MainActor in b.closeAll() }
        return Rig(blocks: b, gate: gate, far: far, near: near, commands: commands, registry: registry, host: host)
    }

    /// A page of an https address with no server: WebKit takes the text for its answer.
    private func turnsSecure(_ r: Rig, _ id: String) async throws -> String {
        let base = "https://page.example.test"
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/one")))
        request.timeoutInterval = WebBlockGuard.appsTimeout   // the guard takes it for a load of the app
        r.view(id)?.loadSimulatedRequest(request, responseHTML: "<!doctype html><title>one</title><a id=l href='#link'>x</a>")
        let there = await until { r.shown(id) == base + "/one" && r.view(id)?.isLoading == false && r.view(id)?.title == "one" }
        XCTAssertTrue(there, r.shown(id))
        return base
    }

    // MARK: the app opens a fragment of the page on screen

    /// The answer comes after the load WebKit made of it, for an agent and for the person.
    func testAFragmentOfAnInternetPageAnswersAfterItsLoad() async throws {
        for who in ["agent", "person"] {
            let r = try rig(), one = Self.internet + "/one", id = try await r.opens(one, who)
            let view = r.view(id)
            for (n, part) in ["#a", "#b"].enumerated() {
                let what = who + part, mark = await js(view, "(window.mark=1)"), answer = WebBox("none")
                XCTAssertEqual(mark, "1", what)
                r.gate.holds = true
                let going = Task { answer.value = try await r.goes(id, one + part, who) }
                let asked = await until(.seconds(5)) { r.far.saw("/one") == n + 2 }
                XCTAssertTrue(asked, "\(what): WebKit made no load of it")
                await settle()
                XCTAssertEqual(answer.value, "none", "\(what): answered before the page was there")
                XCTAssertEqual(r.blocks.state(of: id)?.address, Self.internet, what)
                r.gate.holds = false
                try await going.value
                XCTAssertEqual(answer.value, "loaded", what)
                XCTAssertEqual(r.shown(id), one + part)
                let new = await js(view, "window.mark")
                XCTAssertEqual(new, "undefined", "\(what): a new page")
                XCTAssertTrue(r.view(id) === view, what)
                XCTAssertEqual(r.far.saw("/one"), n + 2, what)
            }
        }
    }

    /// On this Mac and on https it is a move within the page, which has no start and no end of a load.
    func testAFragmentWithinThePageAnswersAtOnce() async throws {
        for secure in [false, true] {
            let r = try rig(), id = try await r.opens(secure ? Self.internet + "/two" : r.near.url("/one"), "person")
            let base = secure ? try await turnsSecure(r, id) : r.near.url(""), before = r.near.saw("/one")
            let block = try XCTUnwrap(r.block(id)), mark = await js(block.view, "(window.mark=1)")
            XCTAssertEqual(mark, "1")
            for part in ["#a", "#b", "#\u{00E9} '\"", "#"] {
                let url = try XCTUnwrap(URL(string: base + "/one" + part)), began = ContinuousClock.now
                let answer = await block.load(url, within: .seconds(15))
                XCTAssertEqual(answer, .loaded, "\(base) \(part)")
                XCTAssertLessThan(ContinuousClock.now - began, .seconds(3), "\(base) \(part)")
                XCTAssertFalse(block.isAsking || block.isStopping || block.view.isLoading, "\(base) \(part)")
                XCTAssertEqual(block.address, base, part)
                if part.count == 2 { XCTAssertEqual(r.shown(id), base + "/one" + part) }
            }
            let still = await js(block.view, "window.mark")
            XCTAssertEqual(still, "1", "\(base): the page stayed")
            XCTAssertEqual(r.near.saw("/one"), before)
            if !secure {   // the very address of the page: WebKit loads it anew, here too
                for part in ["#c", "#c"] {
                    let answer = await block.load(try XCTUnwrap(URL(string: base + "/one" + part)), within: .seconds(15))
                    XCTAssertEqual(answer, .loaded, part)
                }
                XCTAssertEqual(r.near.saw("/one"), before + 1)
                let new = await js(block.view, "window.mark")
                XCTAssertEqual(new, "undefined", "answered after the load")
            }
        }
    }

    /// A page of this Mac that never ends its own load: the move within it is made, and the page is not closed.
    func testAFragmentOfAPageThatLoadsOnKeepsThePage() async throws {
        let r = try rig(), id = try await r.opens(r.near.url("/one"), "agent"), view = r.view(id)
        _ = await js(view, "(location.href='/slow',1)")
        let there = await until { r.shown(id) == r.near.url("/slow") && view?.title == "slow" }
        XCTAssertTrue(there)
        XCTAssertEqual(view?.isLoading, true)
        r.blocks.loadLimit = .seconds(2)
        let answer = try await r.goes(id, r.near.url("/slow#a"), "agent"), hash = await js(view, "location.hash")
        XCTAssertEqual(answer, "loaded")
        XCTAssertEqual(hash, "#a")
        XCTAssertTrue(r.view(id) === view)
    }

    /// The second one comes while the first still loads, or has just been asked for.
    func testAnotherFragmentWhileTheFirstOneLoads() async throws {
        for far in [true, false] {
            let r = try rig(), one = far ? Self.internet + "/one" : r.near.url("/one"), id = try await r.opens(one, "person"), view = r.view(id)
            r.gate.holds = true
            let first = Task { try await r.goes(id, one + "#a", "person") }
            if far {
                let asked = await until { r.far.saw("/one") == 2 }
                XCTAssertTrue(asked)
            } else { await Task.yield() }
            let second = Task { try await r.goes(id, one + "#b", "person") }
            let gone = try await first.value
            if far { XCTAssertEqual(gone, "over") }
            r.gate.holds = false
            let answer = try await second.value
            XCTAssertEqual(answer, "loaded", one)
            let there = await until { r.shown(id) == one + "#b" }
            XCTAssertTrue(there, r.shown(id))
            XCTAssertTrue(r.view(id) === view, one)
        }
    }

    /// The page on screen stays, and the stop does not wait for a later load.
    func testAStopWhileAFragmentLoads() async throws {
        for far in [true, false] { for late in [true, false] {
            let r = try rig(), one = far ? Self.internet + "/one" : r.near.url("/one"), id = try await r.opens(one, "person")
            let block = try XCTUnwrap(r.block(id)), what = "\(one) \(late)"
            _ = await js(block.view, "(window.mark=1)")
            r.gate.holds = true
            let going = Task { try await r.goes(id, one + "#a", "person") }
            if late, far {
                let asked = await until { r.far.saw("/one") == 2 }
                XCTAssertTrue(asked, what)
            } else { while !block.isAsking, !block.view.isLoading, r.shown(id) == one { await Task.yield() } }
            r.commands.stop(id)
            _ = try await going.value
            let over = await until { !block.isAsking && !block.isStopping && !block.view.isLoading }
            XCTAssertTrue(over, "\(what): asking \(block.isAsking), stopping \(block.isStopping), loading \(block.view.isLoading)")
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "1", what)
            XCTAssertTrue(r.shown(id).hasPrefix(one), what)
            r.gate.holds = false
            let next = try await r.goes(id, one + "#b", "person")
            XCTAssertEqual(next, "loaded", what)
            XCTAssertEqual(r.shown(id), one + "#b", what)
        } }
    }

    // MARK: #2854, second round: a stop, a page that leaves, a page that hangs, another spelling

    /// The page still loads, an image that never comes, and the app opens a fragment of it: no start comes. One stop ends the load.
    func testAStopOfAFragmentEndsThePagesOwnLoad() async throws {
        for made in [true, false] {
            let r = try rig(), id = try await r.opens(r.near.url("/one"), "person"), block = try XCTUnwrap(r.block(id)), slow = r.near.url("/slow")
            _ = await js(block.view, "(location.href='/slow',1)")
            let there = await until { r.shown(id) == slow && block.view.title == "slow" }
            XCTAssertTrue(there && block.view.isLoading, r.shown(id))
            let going = Task { try await r.goes(id, slow + "#a", "person") }
            await asks(block)
            if made {
                let moved = await until { await self.js(block.view, "location.hash") == "#a" }
                XCTAssertTrue(moved)
            }
            r.commands.stop(id)
            _ = try await going.value
            let over = await until(.seconds(5)) { !block.isAsking && !block.isStopping && !block.view.isLoading }
            XCTAssertTrue(over, "\(made): asking \(block.isAsking), stopping \(block.isStopping), loading \(block.view.isLoading)")
            for _ in 0..<2 {   // the button's way, which asks whether a load runs, and the block's
                XCTAssertEqual(r.commands.moves(of: id)?.isLoading, false)
                XCTAssertEqual(r.commands.moves(of: id)?.canGoBack, true)
                XCTAssertTrue(r.shown(id).hasPrefix(slow), r.shown(id))
                XCTAssertEqual(r.blocks.state(of: id)?.address, r.near.url(""))
                r.commands.stop(id)
                block.stop()
                XCTAssertFalse(block.isAsking || block.isStopping, "\(made): a second stop waits for nothing")
            }
            let next = try await r.goes(id, r.near.url("/one"), "person")
            XCTAssertEqual(next, "loaded", "\(made)")
            XCTAssertEqual(r.shown(id), r.near.url("/one"))
        }
    }

    /// The page goes to another page when its fragment changes: that page answers the open, and the next load answers for itself.
    func testAPageThatLeavesOnTheAppsFragmentAnswersTheOpen() async throws {
        for far in [true, false] { for who in ["agent", "person"] {
            let r = try rig(), base = far ? Self.internet : r.near.url(""), what = "\(base) \(who)"
            let id = try await r.opens(base + "/leaves", who), view = r.view(id)
            r.blocks.loadLimit = .seconds(4)
            let answer = try await r.goes(id, base + "/leaves#a", who)
            XCTAssertEqual(answer, "loaded", what)
            XCTAssertTrue(view != nil && r.view(id) === view, "\(what): the block was closed")
            let there = await until(.seconds(5)) { r.shown(id) == base + "/two" && view?.title == "two" && view?.isLoading == false }
            XCTAssertTrue(there, "\(what): \(r.shown(id))")
            XCTAssertEqual(r.blocks.state(of: id)?.address, base, what)
            XCTAssertTrue(r.blocks.state(of: id)?.blockedHost == nil, what)

            r.blocks.loadLimit = .seconds(15)
            r.gate.holds = true
            let next = WebBox("none"), server = far ? r.far : r.near, going = Task { next.value = try await r.goes(id, base + "/one", who) }
            let asked = await until { server.saw("/one") == 1 }
            XCTAssertTrue(asked, what)
            await settle()
            XCTAssertEqual(next.value, "none", "\(what): answered before its page was there")
            r.gate.holds = false
            try await going.value
            XCTAssertEqual(next.value, "loaded", what)
            XCTAssertEqual(r.shown(id), base + "/one")
        } }
    }

    /// #2887: the page goes to another page of its host while the app's load, of no fragment, is asked for. Whichever wins answers.
    func testAPageThatLeavesWhileTheAppAsksAnswersTheOpen() async throws {
        for far in [true, false] {
            var won = 0
            for round in 0..<6 {
                let r = try rig(), base = far ? Self.internet : r.near.url(""), what = "\(base) \(round)"
                let id = try await r.opens(base + "/one", "person"), block = try XCTUnwrap(r.block(id)), other = try XCTUnwrap(URL(string: base + "/other"))
                let going = Task { await block.load(other, within: .seconds(3)) }
                await asks(block)
                block.view.evaluateJavaScript("location.href='/two';1") { _, _ in }
                let answer = await going.value
                XCTAssertEqual(answer, .loaded, what)
                let there = await until(.seconds(3)) { !block.view.isLoading && [base + "/two", base + "/other"].contains(r.shown(id)) }
                XCTAssertTrue(there, "\(what): \(r.shown(id))")
                XCTAssertEqual(block.address, base, what)
                if r.shown(id) == base + "/two" { won += 1 }
            }
            XCTAssertGreaterThan(won, 0, "far \(far): the page never came first, so this shows nothing")
        }
    }

    /// The page's own move is refused. After a move to a fragment the page is there and the refusal is shown with it; when it
    /// ended the app's load, the refusal is the answer.
    func testARefusedMoveOfThePageAnswersTheOpen() async throws {
        for far in [true, false] {
            let r = try rig(), base = far ? Self.internet : r.near.url(""), bad = far ? r.near.url("/two") : Self.internet + "/two"
            let host = far ? "127.0.0.1" : "page.example.test", id = try await r.opens(base + "/one", "person"), block = try XCTUnwrap(r.block(id))
            _ = await js(block.view, "(onhashchange=()=>{location.href='\(bad)'},1)")
            let answer = await block.load(try XCTUnwrap(URL(string: base + "/one#a")), within: .seconds(4))
            XCTAssertEqual(answer, .loaded, base)
            let told = await until(.seconds(3)) { block.blockedHost == host && !block.view.isLoading }
            XCTAssertTrue(told, "\(base): \(block.blockedHost ?? "none")")
            XCTAssertEqual(r.shown(id), base + "/one#a")

            var refused = 0
            for round in 0..<4 {
                let r = try rig(), base = far ? Self.internet : r.near.url(""), bad = far ? r.near.url("/two") : Self.internet + "/two"
                let id = try await r.opens(base + "/one", "person"), block = try XCTUnwrap(r.block(id)), other = try XCTUnwrap(URL(string: base + "/other"))
                let going = Task { await block.load(other, within: .seconds(2)) }
                await asks(block)
                block.view.evaluateJavaScript("location.href='\(bad)';1") { _, _ in }
                let answer = await going.value
                if answer == .failed("blocked \(host)") { refused += 1 } else { XCTAssertEqual(answer, .loaded, "\(base) \(round)") }
            }
            XCTAssertGreaterThan(refused, 0, "far \(far): the app's load always came first, so this shows nothing")
        }
    }

    /// A move the guard let go on before the next load was asked for starts after that: it is not that load.
    func testALateStartOfAnOlderMoveDoesNotAnswerTheNextLoad() async throws {
        let r = try rig(), id = try await r.opens(Self.internet + "/leaves", "person"), block = try XCTUnwrap(r.block(id))
        let first = try await r.goes(id, Self.internet + "/leaves#a", "person")
        XCTAssertEqual(first, "loaded")
        guard r.block(id) === block else { return XCTFail("the block was closed") }
        let other = WKWebView(), late = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
        r.gate.holds = true
        let answer = WebBox("none"), going = Task { answer.value = try await r.goes(id, Self.internet + "/one", "person") }
        await asks(block)
        block.started(late)
        block.finished(late)
        let asked = await until { r.far.saw("/one") == 1 }
        XCTAssertTrue(asked)
        await settle()
        XCTAssertEqual(answer.value, "none", "the older move answered")
        r.gate.holds = false
        try await going.value
        XCTAssertEqual(answer.value, "loaded")
        XCTAssertEqual(r.shown(id), Self.internet + "/one")
    }

    /// A page that hangs takes no move, and the open says so. (`WebBlocks` asks the page before; it can hang just after.)
    func testAFragmentOfAPageThatHangsFails() async throws {
        for far in [true, false] {
            let r = try rig(), one = far ? Self.internet + "/one" : r.near.url("/one"), id = try await r.opens(one, "person"), block = try XCTUnwrap(r.block(id))
            _ = await js(block.view, "setTimeout(()=>{const end=Date.now()+8000;while(Date.now()<end);},0)")
            try await Task.sleep(for: .milliseconds(200))
            let answer = await block.load(try XCTUnwrap(URL(string: one + "#a")), within: .seconds(2))
            XCTAssertEqual(answer, .failed("the page did not load in time"), one)
        }
    }

    /// WebKit compares the addresses in its own spelling, and so does the block.
    func testAFragmentInAnotherSpellingIsOfTheSamePage() async throws {
        for (far, path, typed) in [(false, "/", ""), (true, "/", ""), (true, "/one", "HTTP://PAGE.Example.TEST/one"), (true, "/one", "http://page.example.test:80/one")] {
            let r = try rig(), base = far ? Self.internet : r.near.url(""), id = try await r.opens(base + path, "agent"), view = r.view(id)
            let url = (typed.isEmpty ? base : typed) + "#a"
            r.blocks.loadLimit = .seconds(4)
            let answer = try await r.goes(id, url, "agent")
            XCTAssertEqual(answer, "loaded", url)
            XCTAssertTrue(view != nil && r.view(id) === view, "\(url): the block was closed")
            XCTAssertEqual(r.shown(id), base + path + "#a", url)
        }
    }

    // MARK: the page moves to a fragment itself

    /// A link, a script, Back and Forward: the page has an address at every moment, whether it loads anew or not. Far from this
    /// Mac it does until macOS 27.2 and stays on 27.3.1; the first far page tells which of the two this is.
    func testThePagesOwnFragmentKeepsTheAddress() async throws {
        var loadsAnew: Bool?
        for far in [true, false] { for (go, part) in [("l.click()", "#link"), ("location.hash='x'", "#x")] {
            let r = try rig(), one = far ? Self.internet + "/one" : r.near.url("/one"), id = try await r.opens(one, "person")
            let block = try XCTUnwrap(r.block(id)), base = far ? Self.internet : r.near.url(""), what = "\(one) \(go)"
            func comes(_ want: String) async -> Bool {
                await until {
                    XCTAssertEqual(block.address, base, what)
                    return r.shown(id) == want && !block.view.isLoading
                }
            }
            _ = await js(block.view, "(\(go),1)")
            let there = await comes(one + part)
            XCTAssertTrue(there, "\(what) \(r.shown(id))")
            if far {   // the address is there before the load that may follow the move has started
                let anew = await until(.seconds(loadsAnew == false ? 1 : 5)) { r.far.saw("/one") == 2 && !block.view.isLoading }
                XCTAssertEqual(anew, loadsAnew ?? anew, what)
                loadsAnew = anew
            }
            XCTAssertTrue(r.commands.back(id), what)
            if far, loadsAnew == true {   // the move and the load have an entry each, and a step to the move loads the page anew
                let again = await until { r.far.saw("/one") == 3 }, same = await comes(one + part)
                XCTAssertTrue(again && same, "\(what) back \(r.shown(id))")
                XCTAssertFalse(block.isAsking || block.isStopping, what)
                continue
            }
            let back = await comes(one)
            XCTAssertTrue(back, "\(what) back \(r.shown(id))")
            XCTAssertTrue(r.commands.forward(id), what)
            let forward = await comes(one + part)
            XCTAssertTrue(forward, "\(what) forward \(r.shown(id))")
            XCTAssertEqual((far ? r.far : r.near).saw("/one"), 1, "\(what): the page stayed")
            XCTAssertFalse(block.isAsking || block.isStopping, what)
        } }
    }

    /// The page asks for a fragment of itself while the app's load is asked for. Until macOS 27.2 that is a load on an internet page,
    /// it commits, and the page has an address then; on 27.3.1 the page stays and the app asks again.
    func testAPageThatTakesTheAppsLoadWithAFragmentHasItsAddress() async throws {
        var won = 0
        for stops in [false, true] { for round in 0..<2 {
            let r = try rig(), id = try await r.opens(Self.internet + "/one", "person"), block = try XCTUnwrap(r.block(id)), what = "\(stops) \(round)"
            let never = try XCTUnwrap(URL(string: "http://other.example.test/never"))
            let going = await loading(block, never)
            block.view.evaluateJavaScript("location.hash='x';1") { _, _ in }
            if stops { block.stop() }
            let came = await until(.seconds(stops ? 1 : 10)) { r.far.saw("/one") > 1 && !block.view.isLoading || r.far.saw("/never") > 0 }
            await settle()
            if r.far.saw("/one") > 1 || block.isRepeat { won += 1 }
            XCTAssertTrue(came || stops, what)
            XCTAssertFalse(block.hasPage && block.address.isEmpty, "\(what): a page without its address")
            if stops {
                let over = await until(.seconds(5)) { !block.isAsking && !block.isStopping && !block.view.isLoading }
                XCTAssertTrue(over, "\(what): asking \(block.isAsking), stopping \(block.isStopping)")
            }
            block.stop()
            _ = await going.value
        } }
        XCTAssertGreaterThan(won, 0, "the page never came first, so this shows nothing")
    }

    // MARK: #3356: the page moves within itself while the app asks for another address

    private enum Place: CaseIterable { case far, near, secure }

    /// A block with /one on screen at the place, and an address of its kind that loads.
    private func shows(_ place: Place) async throws -> (rig: Rig, id: String, block: WebBlock, one: String, two: String) {
        let r = try rig(), id = try await r.opens(place == .near ? r.near.url("/one") : Self.internet + "/one", "person")
        let base = place == .secure ? try await turnsSecure(r, id) : place == .near ? r.near.url("") : Self.internet
        return (r, id, try XCTUnwrap(r.block(id)), base + "/one", (place == .near ? base : Self.internet) + "/two")
    }

    /// Whichever comes first, what was typed is there at the end.
    func testTheTypedAddressArrivesAlthoughThePageMoves() async throws {
        var again = 0
        for place in Place.allCases { for moment in FragmentMover.Moment.allCases {
            let (r, id, block, _, two) = try await shows(place), mover = FragmentMover(block, moment), what = "\(place) \(moment)"
            let answer = await (try mover.load(block, two)).value
            XCTAssertEqual(answer, .loaded, what)
            XCTAssertEqual(r.shown(id), two, what)
            XCTAssertEqual(mover.moves, 1, what)
            XCTAssertLessThanOrEqual(mover.loads.count, 2, what)
            XCTAssertFalse(block.isAsking || block.isStopping, what)
            if mover.loads.count == 2 { again += 1 }
        } }
        XCTAssertGreaterThan(again, 0, "no load was lost, so this shows nothing")
    }

    /// Nothing is left that asks, stops or loads, long before the limit of the load.
    func testAStopEndsTheLoadWheneverThePageMoves() async throws {
        for place in Place.allCases { for moment in FragmentMover.Moment.allCases { for late in [false, true] {
            let (r, id, block, one, two) = try await shows(place), mover = FragmentMover(block, moment), what = "\(place) \(moment) \(late)"
            let going = try mover.load(block, two)
            await asks(block)
            if late {
                let moved = await until(.seconds(5)) { mover.moves == 1 }
                XCTAssertTrue(moved, what)
            }
            let isLost = late && moment != .before && !block.isRepeat, asked = mover.loads.count
            let shown = r.shown(id), isIn = mover.letIn.contains(two), before = "before the stop: \(shown), asking \(block.isAsking), let in \(isIn)"
            block.stop()
            let answer = await going.value
            if answer != .loaded { XCTAssertEqual(answer, WebBlock.stopped, what) }
            let over = await until(.seconds(5)) { !block.isAsking && !block.isStopping && !block.view.isLoading }
            XCTAssertTrue(over, "\(what): asking \(block.isAsking), stopping \(block.isStopping), loading \(block.view.isLoading)")
            if isLost { XCTAssertEqual(mover.loads.count, asked, "\(what): asked again after the stop") }
            // Stop keeps a page that was there, and one whose answer was let in before it can still come (#3624).
            XCTAssertTrue(r.shown(id).hasPrefix(one) || answer == .loaded || shown == two || isIn, "\(what) \(r.shown(id)); \(before)")
        } } }
    }

    /// The page moves on each load of the app: the second one ends in words, and there is no third.
    func testAPageThatTakesEveryLoadEndsTheOpenInWords() async throws {
        for place in Place.allCases {
            let (r, id, block, _, two) = try await shows(place), mover = FragmentMover(block, .after, "location.hash='m'+Math.random();1", times: 9)
            let answer = await (try mover.load(block, two)).value
            if answer == .loaded { XCTAssertEqual(r.shown(id), two, "\(place)") } else { XCTAssertEqual(answer, WebBlock.keptMoving, "\(place)") }
            if place == .far { await settle() }   // the longest wait for a repeat
            XCTAssertLessThanOrEqual(mover.loads.count, 2, "\(place)")
            XCTAssertFalse(block.isAsking || block.isStopping || block.view.isLoading, "\(place)")
        }
    }

    /// A script that moves the page every 20 ms.
    func testAPageThatMovesAllTheTimeDoesNotKeepTheOpen() async throws {
        for place in Place.allCases {
            let (r, id, block, _, two) = try await shows(place), mover = FragmentMover(block, .before, "1")
            _ = await js(block.view, "setInterval(()=>{location.hash='m'+Math.random()},20)")
            let moves = await until(.seconds(5)) { mover.moves > 2 }
            XCTAssertTrue(moves, "\(place): the page does not move, so this shows nothing")
            let answer = await (try mover.load(block, two)).value
            if answer == .loaded { XCTAssertEqual(r.shown(id), two, "\(place)") } else { XCTAssertEqual(answer, WebBlock.keptMoving, "\(place)") }
            XCTAssertLessThanOrEqual(mover.loads.count, 2, "\(place)")
        }
    }

    /// Nothing asks again for what was asked for before.
    func testANewerAddressWinsOverTheRepeat() async throws {
        for place in Place.allCases {
            let (r, id, block, one, two) = try await shows(place), mover = FragmentMover(block, .after), server = place == .near ? r.near : r.far
            let first = Task { try await r.goes(id, two, "person") }
            let moved = await until(.seconds(5)) { mover.moves == 1 }
            XCTAssertTrue(moved, "\(place)")
            let newer = two.replacingOccurrences(of: "/two", with: "/")
            let next = try await r.goes(id, newer, "person")
            _ = try await first.value
            XCTAssertEqual(next, "loaded", "\(place)")
            if place == .far { await settle() }   // the longest wait for a repeat
            XCTAssertEqual(r.shown(id), newer, "\(place) \(one)")
            XCTAssertEqual(mover.loads.filter { $0 == two }.count, 1, "\(place)")
            XCTAssertLessThanOrEqual(server.saw("/two"), 1, "\(place)")
        }
    }

    /// Until macOS 27.2 the page is loaded anew after its move: that load runs to its end, and then the app asks again.
    func testTheLoadAfterThePagesMoveIsFollowedByTheRepeat() async throws {
        let (r, id, block, _, two) = try await shows(.near), mover = FragmentMover(block, .after), going = try mover.load(block, two)
        let moved = await until(.seconds(5)) { mover.moves == 1 }
        XCTAssertTrue(moved && block.isAsking && !block.isRepeat, "no load was lost, so this shows nothing")
        let other = WKWebView(), anew = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
        block.started(anew)
        XCTAssertFalse(block.isAsking)
        block.finished(anew)
        let answer = await going.value
        XCTAssertEqual(answer, .loaded)
        XCTAssertEqual(r.shown(id), two)
        XCTAssertEqual(mover.loads, [two, two])
    }

    /// A link to another host, which the app loads for the page: nobody waits for an answer, and the page arrives. Until
    /// macOS 27.2 the old page may be loaded anew after its move instead, and the link is then lost, as it always was there.
    func testALinkToAnotherHostArrivesAlthoughThePageMoves() async throws {
        let (r, id, block, _, _) = try await shows(.far), mover = FragmentMover(block, .after), other = "http://other.example.test/two"
        _ = await js(block.view, "(location.href='\(other)',1)")
        let there = await until {
            let shown = r.shown(id)
            return !block.view.isLoading && (shown == other || shown.hasSuffix("/one#moved") && r.far.saw("/one") == 2)
        }
        XCTAssertTrue(there, r.shown(id))
        XCTAssertEqual(mover.moves, 1)
        XCTAssertFalse(block.isAsking || block.isStopping)
    }

    // MARK: #3371: the same for a reload

    /// A block with /one on screen, marked, and the server it came from. `secure`: https, from a server on this Mac.
    private func reloads(_ place: Place, _ path: String = "/one") async throws -> (rig: Rig, id: String, block: WebBlock, server: WebTestServer) {
        let r = try rig(secure: place == .secure), server = place == .far ? r.far : r.near
        let id = try await r.opens(place == .far ? Self.internet + path : server.url(path), "agent"), block = try XCTUnwrap(r.block(id))
        _ = await js(block.view, "(window.mark=1)")
        return (r, id, block, server)
    }
    private func isStill(_ block: WebBlock) -> Bool { !block.isAsking && !block.isMoving && !block.view.isLoading }

    /// `toEnd`: as for an agent.
    func testAReloadArrivesAlthoughThePageMoves() async throws {
        var again = 0
        for place in Place.allCases { for moment in FragmentMover.Moment.allCases { for toEnd in [false, true] {
            let (_, _, block, server) = try await reloads(place), what = "\(place) \(moment) \(toEnd)", before = server.saw("/one")
            let mover = FragmentMover(block, moment)
            if moment == .before { block.view.evaluateJavaScript("location.hash='moved';1") { _, _ in } }
            let answer = await block.reload(within: .seconds(15), toEnd: toEnd)
            XCTAssertEqual(answer, toEnd ? .loaded : nil, what)
            let came = await until { self.isStill(block) && server.saw("/one") > before }
            XCTAssertTrue(came, "\(what): asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)")
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "undefined", "\(what): the old page is still there")
            XCTAssertLessThanOrEqual(mover.loads.count, 2, what)
            if mover.loads.count == 2 { again += 1 }
        } } }
        XCTAssertGreaterThan(again, 0, "no reload was lost, so this shows nothing")
    }

    /// The page moves on each reload: words, no third one, and the page of the person stays.
    func testAPageThatTakesEveryReloadEndsItInWords() async throws {
        var words = 0
        for place in Place.allCases { for toEnd in [false, true] {
            let (_, _, block, server) = try await reloads(place), what = "\(place) \(toEnd)", before = server.saw("/one")
            let mover = FragmentMover(block, .after, "location.hash='m'+Math.random();1", times: 9)
            let answer = await block.reload(within: .seconds(15), toEnd: toEnd)
            if answer == WebBlock.keptMoving {
                words += 1
                let mark = await js(block.view, "window.mark")
                XCTAssertEqual(mark, "1", what)
            } else {
                XCTAssertEqual(answer, toEnd ? .loaded : nil, what)
                let came = await until { server.saw("/one") > before }
                XCTAssertTrue(came, what)
            }
            let still = await until { self.isStill(block) }
            XCTAssertTrue(still, what)
            XCTAssertLessThanOrEqual(mover.loads.count, 2, what)
        } }
        XCTAssertGreaterThan(words, 0, "no reload was lost twice, so this shows nothing")
    }

    /// WebKit says no word of the reload: the person's button and web.reload answer at their limit, here by a clock of the row.
    func testAReloadThatNeverStartsAnswersAtTheLimit() async throws {
        for who in ["person", "agent"] {
            let (r, id, block, server) = try await reloads(.near), mover = FragmentMover(block, .after, times: 0), before = server.saw("/one")
            var limits: [Duration] = [], passes: [CheckedContinuation<Void, Never>] = []
            block.sleeps = { limit in
                limits.append(limit)
                await withCheckedContinuation { passes.append($0) }
            }
            mover.holds = true
            let going = Task { () -> String in
                if who == "person" { return "\(await r.commands.reload(id))" }
                let args: [String: Any] = ["cmd": "web.reload", "args": ["block": id, "timeout": 3], "from": "api"]
                return "\(await r.registry.reply(to: try JSONSerialization.data(withJSONObject: args)))"
            }
            let waits = await until { !passes.isEmpty && !mover.held.isEmpty }
            XCTAssertTrue(waits, who)
            XCTAssertTrue(block.isMoving, who)
            passes.forEach { $0.resume() }
            let answer = try await going.value
            XCTAssertTrue(answer.contains("the page did not load in time"), "\(who) \(answer)")
            XCTAssertEqual(limits, [who == "person" ? .seconds(15) : .seconds(3)], who)
            XCTAssertFalse(block.isAsking || block.isMoving, who)
            mover.lets()
            await settle()
            XCTAssertEqual(server.saw("/one"), before, "\(who): it was loaded after its answer")
            guard who == "person" else { continue }
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "1", "the page stays")
        }
    }

    /// What ends a reload that has not started answers it, long before its limit. A second answer would trap.
    func testWhatEndsAReloadAnswersIt() async throws {
        let closed = WebOpenState.failed("the block was closed, or opened again")
        for end in ["load", "reload", "closed", "crash", "stop"] { for toEnd in [false, true] {
            let (r, id, block, server) = try await reloads(.near), mover = FragmentMover(block, .after, times: 0), what = "\(end) \(toEnd)"
            mover.holds = true
            let going = Task { await block.reload(within: .seconds(600), toEnd: toEnd) }
            let waits = await until { !mover.held.isEmpty }
            XCTAssertTrue(waits, what)
            mover.holds = false
            var next: WebOpenState?
            switch end {
            case "load": next = await block.load(try XCTUnwrap(URL(string: server.url("/two"))), within: .seconds(15))
            case "reload": next = await block.reload(within: .seconds(15), toEnd: true)
            case "closed": r.blocks.close(id)
            case "crash": block.view.guardian.webViewWebContentProcessDidTerminate(block.view)
            default: block.stop()
            }
            let answer = await going.value
            switch end {
            case "crash": XCTAssertEqual(answer, toEnd ? .failed("the page crashed") : nil, what)
            case "stop": XCTAssertEqual(answer, WebBlock.stopped, what)
            default: XCTAssertEqual(answer, closed, what)
            }
            mover.lets()
            if end == "load" || end == "reload" { XCTAssertEqual(next, .loaded, what) }
            if end == "load" { XCTAssertEqual(r.shown(id), server.url("/two"), what) }
            guard end == "stop" else { continue }
            let still = await until { self.isStill(block) }
            XCTAssertTrue(still, what)
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "1", what)
        } }
    }

    /// The page leaves right after the guard let the reload go on: what comes in its place answers.
    /// On a slow Mac the reload can win instead: then the page is there anew, and the wish of the old one is gone.
    func testAPageThatLeavesDuringAReloadAnswersIt() async throws {
        var left = 0
        for place in Place.allCases { for toEnd in [false, true] {
            let (r, id, block, server) = try await reloads(place), mover = FragmentMover(block, .after, "location.href='/two';1"), what = "\(place) \(toEnd)", before = server.saw("/one")
            let answer = await block.reload(within: .seconds(15), toEnd: toEnd)
            XCTAssertEqual(answer, toEnd ? .loaded : nil, what)
            let there = await until { server.saw("/two") == 1 && self.isStill(block) && r.shown(id).hasSuffix("/two") }
            if there { left += 1 } else {
                XCTAssertTrue(server.saw("/one") == before + 1 && server.saw("/two") == 0 && isStill(block) && r.shown(id).hasSuffix("/one"),
                              "\(what) \(r.shown(id)), one \(server.saw("/one") - before), two \(server.saw("/two")), loads \(mover.loads.count), \(block.isAsking) \(block.isMoving) \(block.view.isLoading)")
            }
            XCTAssertEqual(mover.loads.count, 1, what)
        } }
        XCTAssertGreaterThan(left, 1, "no page left, so this shows nothing")
    }

    /// Far away the repeat waits a second, so the stop comes before it.
    func testAStopEndsALostReload() async throws {
        let (_, _, block, server) = try await reloads(.far), mover = FragmentMover(block, .after), before = server.saw("/one")
        let going = Task { await block.reload(within: .seconds(600), toEnd: true) }
        let moved = await until { mover.moves == 1 }
        XCTAssertTrue(moved && block.isAsking && !block.isRepeat, "no reload was lost, so this shows nothing")
        block.stop()
        let answer = await going.value
        XCTAssertEqual(answer, WebBlock.stopped)
        XCTAssertTrue(isStill(block))
        await settle()   // the longest wait for a repeat
        XCTAssertEqual(mover.loads.count, 1)
        XCTAssertEqual(server.saw("/one"), before)
    }

    func testAReloadAsksTheServerOnce() async throws {
        for place in Place.allCases { for toEnd in [false, true] {
            let (_, _, block, server) = try await reloads(place), mover = FragmentMover(block, .after, times: 0), what = "\(place) \(toEnd)", before = server.saw("/one")
            let answer = await block.reload(within: .seconds(15), toEnd: toEnd)
            XCTAssertEqual(answer, toEnd ? .loaded : nil, what)
            let came = await until { server.saw("/one") > before && self.isStill(block) }
            XCTAssertTrue(came, what)
            await settle()
            XCTAssertEqual(server.saw("/one"), before + 1, what)
            XCTAssertEqual(mover.loads.count, 1, what)
        } }
    }

    /// The answer to a form is not asked for again, whenever the page moves.
    func testAReloadOfAFormIsNeverSentAgain() async throws {
        for moment in [FragmentMover.Moment.asking, .after] { for toEnd in [false, true] {
            let (r, id, block, server) = try await reloads(.near, "/form"), what = "\(moment) \(toEnd)"
            func posts() -> Int { server.requests.filter { $0.method == "POST" }.count }
            _ = await js(block.view, "(f.submit(),1)")
            let sent = await until { posts() == 1 && self.isStill(block) && r.shown(id).hasSuffix("/two") }
            XCTAssertTrue(sent, what)
            let mover = FragmentMover(block, moment), answer = await block.reload(within: .seconds(15), toEnd: toEnd)
            XCTAssertEqual(answer, .refused(WebBlock.resends), what)
            let moved = await until { mover.moves == 1 }
            XCTAssertTrue(moved, what)
            await settle()
            XCTAssertEqual(posts(), 1, what)
            XCTAssertEqual(mover.loads.count, 1, what)
            XCTAssertTrue(isStill(block), what)
        } }
    }

    // MARK: #3383: the old page is loaded anew before the repeat

    /// The open or the reload of the app will be lost, and the old page is loaded anew: WebKit does that far from this Mac and
    /// not always, so here its words are made up, at the moment of the page's move, on a page of this Mac, where it never does.
    private func losesTo(_ block: WebBlock) throws -> (mover: FragmentMover, anew: WKNavigation) {
        let mover = FragmentMover(block, .after), other = WKWebView(), anew = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
        mover.onMove = { [weak block] in block?.started(anew) }
        return (mover, anew)
    }
    private func isLost(_ block: WebBlock, _ mover: FragmentMover, _ what: String = "", line: UInt = #line) async {
        let moved = await until { mover.moves == 1 }
        XCTAssertTrue(moved && !block.isAsking && !block.isRepeat, "\(what): no load was lost, so this shows nothing", line: line)
    }
    private static let gone = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)

    /// An agent's open is lost, and the person takes the page over: before the old page is there anew, once it is, and while the
    /// repeat has no answer. The page stays each time.
    func testAPageThePersonTakesOverStaysWhenTheOpenWasLost() async throws {
        for moment in ["loads", "is there", "repeat"] {
            let r = try rig(), one = r.near.url("/one"), two = r.near.url("/two"), id = try await r.opens(one, "agent")
            let block = try XCTUnwrap(r.block(id)), view = block.view, (mover, anew) = try losesTo(block)
            (r.gate.path, r.gate.holds) = ("/two", true)
            let going = Task { try await r.goes(id, two, "agent") }
            await isLost(block, mover, moment)
            if moment != "loads" { block.didCommit() }
            if moment == "repeat" {
                block.finished(anew)
                let again = await until { block.isRepeat && !block.isAsking }
                XCTAssertTrue(again, moment)
            }
            XCTAssertTrue(block.isLeaving && block.isMoving, "\(moment): the open still runs")
            let asked = mover.loads.count
            XCTAssertTrue(r.commands.owners[id]?.taking.take() == true, moment)
            block.finished(anew)   // WebKit's load may end all the same
            r.gate.holds = false
            let answer = try await going.value
            XCTAssertEqual(answer, "failed", moment)
            await settle()
            XCTAssertEqual(mover.loads.count, asked, "\(moment): asked again")
            XCTAssertTrue(r.shown(id).hasPrefix(one), "\(moment) \(r.shown(id))")
            XCTAssertTrue(r.view(id) === view, moment)
            XCTAssertFalse(block.isMoving || block.isAsking || view.isLoading, moment)
        }
    }

    /// Its server is gone, or it leads to where the guard lets no page go.
    func testTheTypedAddressArrivesAlthoughTheOldPageFails() async throws {
        for refused in [false, true] {
            let (r, id, block, _, two) = try await shows(.near), (mover, anew) = try losesTo(block), what = "refused \(refused)"
            let going = Task { try await r.goes(id, two, "person") }
            await isLost(block, mover, what)
            if refused { block.blocked(URL(string: Self.internet)) }
            block.failed(anew, refused ? NSError(domain: "WebKitErrorDomain", code: 102) : Self.gone)
            let answer = try await going.value
            XCTAssertEqual(answer, "loaded", what)
            XCTAssertEqual(r.shown(id), two, what)
            XCTAssertTrue(r.block(id) === block, "\(what): the block was closed")
            XCTAssertTrue(block.blockedHost == nil, "\(what): told of the old page")
            XCTAssertEqual(mover.loads, [two, two], what)
        }
    }

    /// The limits of a block, which pass when the row says so.
    @MainActor private final class Limits {
        private(set) var all: [Duration] = []
        private var passes: [Int: CheckedContinuation<Void, Never>] = [:]
        init(_ block: WebBlock) {
            block.sleeps = { [self] limit in
                all.append(limit)
                let n = all.count
                await withCheckedContinuation { passes[n] = $0 }
            }
        }
        /// The first is number 1.
        func pass(_ n: Int) { passes.removeValue(forKey: n)?.resume() }
        func passAll() { passes.keys.forEach(pass) }
    }

    /// The server of the old page never answers: the wait for it ends within the time of the open.
    func testTheTypedAddressArrivesAlthoughTheOldPageNeverAnswers() async throws {
        for limit in [Duration.seconds(20), .seconds(4)] {
            let (r, id, block, _, two) = try await shows(.near), (mover, _) = try losesTo(block), limits = Limits(block), what = "\(limit)"
            let going = try mover.load(block, two, within: limit)
            await isLost(block, mover, what)
            let waits = await until(.seconds(5)) { limits.all.count == 2 }
            XCTAssertTrue(waits, "\(what): nothing ends the wait")
            XCTAssertEqual(limits.all.first, limit)
            XCTAssertLessThanOrEqual(limits.all.last ?? limit, min(.seconds(3), limit / 2), what)
            limits.pass(waits ? 2 : 1)
            let answer = await going.value
            XCTAssertEqual(answer, .loaded, what)
            XCTAssertEqual(r.shown(id), two, what)
            XCTAssertEqual(mover.loads, [two, two], what)
            limits.passAll()
        }
    }

    /// The wait is over after the old page came, after a stop, after a newer address: it asks for nothing.
    func testAWaitThatEndsLateAsksForNothing() async throws {
        for end in ["came", "stop", "newer"] {
            let (r, id, block, one, two) = try await shows(.near), (mover, anew) = try losesTo(block), limits = Limits(block)
            let newer = r.near.url("/"), going = try mover.load(block, two)
            await isLost(block, mover, end)
            let waits = await until(.seconds(5)) { limits.all.count == 2 }
            XCTAssertTrue(waits, end)
            switch end {
            case "came": block.finished(anew)
            case "stop": block.stop()
            default:
                let next = await block.load(try XCTUnwrap(URL(string: newer)), within: .seconds(15))
                XCTAssertEqual(next, .loaded, end)
            }
            let answer = await going.value, asked = end == "came" ? [two, two] : end == "stop" ? [two] : [two, newer]
            XCTAssertEqual(answer == .loaded, end == "came", "\(end) \(answer)")
            limits.passAll()
            await settle()
            XCTAssertEqual(mover.loads, asked, end)
            XCTAssertTrue(r.shown(id).hasPrefix(end == "stop" ? one : asked.last ?? one), "\(end) \(r.shown(id))")
            XCTAssertFalse(block.isAsking || block.isMoving || block.view.isLoading, end)
        }
    }

    /// The page loaded anew is what a reload wants: once it is there nothing takes it away, its failure is the answer, and
    /// nothing is asked for again.
    func testAReloadWhosePageFailsAnewAnswersWithThat() async throws {
        for isThere in [false, true] {
            let (_, _, block, _) = try await reloads(.near), (mover, anew) = try losesTo(block), limits = Limits(block)
            let going = Task { await block.reload(within: .seconds(15), toEnd: true) }
            await isLost(block, mover, "\(isThere)")
            if isThere {
                block.didCommit()
                XCTAssertFalse(block.isLeaving || block.isMoving)
            }
            block.failed(anew, Self.gone)
            let answer = await going.value
            guard case .failed(let why)? = answer else { return XCTFail("\(String(describing: answer))") }
            XCTAssertTrue(why.contains("-1005"), why)
            await settle()
            XCTAssertEqual(mover.loads.count, 1)
            XCTAssertEqual(limits.all, [.seconds(15)])
            limits.passAll()
        }
    }

    // MARK: #3604: the old page is loaded anew, and nothing of WebKit says that the app's load was lost

    /// Made up as in `losesTo`. The page moves and is loaded anew before the guard is asked about the app's load: the app asks once
    /// more, a second time in vain ends in words, and after a stop it asks for nothing.
    func testTheOldPageAnewBeforeTheGuardIsAskedIsNotTheAnswer() async throws {
        for end in ["arrives", "in vain", "stop"] {
            let (r, id, block, one, two) = try await shows(.near), mover = FragmentMover(block, .before, "1"), other = WKWebView()
            mover.holds = true
            let going = try mover.load(block, two)
            for n in 1...(end == "in vain" ? 2 : 1) {
                let asked = await until { mover.held.count == n }
                block.view.evaluateJavaScript("location.hash='m\(n)';1") { _, _ in }
                let moved = await until { mover.moves == n }
                XCTAssertTrue(asked && moved && block.isAsking, "\(end) \(n): the page does not come first, so this shows nothing")
                let anew = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
                block.started(anew)
                if end == "stop" { block.stop() }
                block.finished(anew)
            }
            mover.lets()
            let answer = await going.value
            XCTAssertEqual(answer, end == "arrives" ? .loaded : end == "stop" ? WebBlock.stopped : WebBlock.keptMoving, end)
            await settle()
            XCTAssertEqual(mover.loads, end == "stop" ? [two] : [two, two], end)
            XCTAssertTrue(r.shown(id).hasPrefix(end == "arrives" ? two : one), "\(end) \(r.shown(id))")
            XCTAssertFalse(block.isAsking || block.isMoving || block.view.isLoading, end)
        }
    }

    /// The app's load has started, the page moves, and a load of the page that was on its way commits: only then does the app's end.
    func testTheOldPageThatCommitsAfterTheAppsStartIsNotTheAnswer() async throws {
        let (r, id, block, one, two) = try await shows(.near), mover = FragmentMover(block, .before, "1"), other = WKWebView()
        (r.gate.path, r.gate.holds) = ("/two", true)
        let going = try mover.load(block, two)
        let started = await until { r.near.saw("/two") == 1 && !block.isAsking }
        XCTAssertTrue(started, "the app's load did not start, so this shows nothing")
        let anew = try XCTUnwrap(other.loadHTMLString("", baseURL: nil)), last = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
        block.pageMoves(to: try XCTUnwrap(URL(string: one + "#moved")))
        block.didCommit(anew)
        block.view.stopLoading()
        let isOver = await until { !block.view.isLoading && block.view.url?.absoluteString == one }
        XCTAssertTrue(isOver, "the app's load did not end")
        await settle()
        block.started(last)
        block.didCommit(last)
        XCTAssertTrue(block.isLeaving, "the open still runs")
        block.finished(last)
        r.gate.holds = false
        let answer = await going.value
        XCTAssertEqual(answer, .loaded)
        XCTAssertEqual(r.shown(id), two)
        XCTAssertEqual(mover.loads, [two, two])
    }

    /// What was asked for came, and its server or its script leads on, also back to the page before: that is the answer, asked for once.
    func testAnAddressThatLeadsOnIsLoadedOnce() async throws {
        for place in [Place.far, .near] { for path in ["/moved-on", "/sends-on", "/moved-back", "/sends-back"] {
            let (r, id, block, one, two) = try await shows(place), server = place == .near ? r.near : r.far
            let asked = two.replacingOccurrences(of: "/two", with: path), end = path.hasSuffix("back") ? one : two, what = "\(place) \(path)"
            let answer = await block.load(try XCTUnwrap(URL(string: asked)), within: .seconds(15))
            XCTAssertEqual(answer, .loaded, what)
            let there = await until { r.shown(id) == end && !block.view.isLoading }
            XCTAssertTrue(there, "\(what) \(r.shown(id))")
            await settle()
            XCTAssertEqual(server.saw(path), 1, what)
            XCTAssertFalse(block.isAsking || block.isMoving, what)
        } }
    }

    /// A stopped open leaves nothing behind: the page loaded anew is still all a later reload wants.
    func testAReloadAfterAStoppedOpenIsAnsweredByThePageAnew() async throws {
        let (r, id, block, one, two) = try await shows(.near)
        (r.gate.path, r.gate.holds) = ("/two", true)
        let address = try XCTUnwrap(URL(string: two)), open = Task { await block.load(address, within: .seconds(15)) }
        let started = await until { r.near.saw("/two") == 1 && !block.isAsking }
        XCTAssertTrue(started)
        block.stop()
        let stopped = await open.value
        XCTAssertEqual(stopped, WebBlock.stopped)
        let isOver = await until { self.isStill(block) }
        XCTAssertTrue(isOver)
        let (mover, anew) = try losesTo(block), going = Task { await block.reload(within: .seconds(15), toEnd: true) }
        await isLost(block, mover)
        block.finished(anew)
        let answer = await going.value
        XCTAssertEqual(answer, .loaded)
        await settle()
        XCTAssertEqual(mover.loads.count, 1)
        XCTAssertTrue(r.shown(id).hasPrefix(one), r.shown(id))
    }

    // MARK: #3624: a stopped load that starts late

    /// The person stops a load the guard has just let go on, and the page moves within itself, so the load counts as lost.
    private func stops(_ block: WebBlock, _ mover: FragmentMover, on page: String, isLost: Bool = true) throws {
        let moved = try XCTUnwrap(URL(string: page + "#moved"))
        mover.onLoad = { [weak block] in
            block?.stop()
            if isLost { block?.pageMoves(to: moved) }
        }
    }

    /// The stopped load comes after all, when the wait for its start is long over. WebKit does that on a slow Mac and not when a
    /// row wants it, so a living load bears its name here.
    private func comesLate(_ block: WebBlock, _ mover: FragmentMover, _ url: URL) async {
        XCTAssertTrue(block.halted != nil, "nothing was stopped, so this shows nothing")
        mover.bears = block.halted
        try? await Task.sleep(for: .milliseconds(1200))
        var request = URLRequest(url: url)
        request.timeoutInterval = WebBlockGuard.appsTimeout
        block.view.load(request)
    }

    func testAStoppedLoadThatStartsLateShowsNothing() async throws {
        for place in Place.allCases { for again in [false, true] {
            let (r, id, block, server) = try await reloads(place), mover = FragmentMover(block, .before, "1"), what = "\(place) \(again ? "reload" : "load")"
            let base = place == .far ? Self.internet : server.url(""), two = try XCTUnwrap(URL(string: base + "/two"))
            try stops(block, mover, on: base + "/one")
            let answer = again ? await block.reload(within: .seconds(15), toEnd: true) : await block.load(two, within: .seconds(15))
            XCTAssertEqual(answer, WebBlock.stopped, what)
            await comesLate(block, mover, two)
            let came = await until { mover.loads.count == 2 && !block.view.isLoading }
            XCTAssertTrue(came, "\(what): \(mover.loads), loading \(block.view.isLoading)")
            await settle()
            XCTAssertEqual(r.shown(id), base + "/one", what)
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "1", "\(what): another page is there")
            XCTAssertTrue(isStill(block), "\(what): asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)")
        } }
    }

    /// What is asked for right after the stop loads, also the very address that was stopped.
    func testWhatIsAskedForRightAfterAStopLoads() async throws {
        let link = { (to: String, more: String) in
            "(()=>{const a=document.createElement('a');a.href='\(to)';\(more);a.textContent='x';document.body.append(a);a.click();return 1})()"
        }
        for isLost in [true, false] { for way in ["open", "link", "host", "window", "download", "reload", "back"] {
            let (r, id, block, one, two) = try await shows(.far), what = "\(way) \(isLost)", root = Self.internet + "/"
            let there = try await r.goes(id, root, "person"), address = try XCTUnwrap(URL(string: two))
            XCTAssertEqual(there, "loaded", what)
            _ = await js(block.view, "(window.mark=1)")
            let mover = FragmentMover(block, .before, "1")
            try stops(block, mover, on: root, isLost: isLost)
            let answer = await block.load(address, within: .seconds(15))
            XCTAssertEqual(answer, WebBlock.stopped, what)
            var want = two, stays = false
            switch way {
            case "open":
                let next = try await r.goes(id, two, "person")
                XCTAssertEqual(next, "loaded", what)
            case "link": _ = await js(block.view, link(two, ""))
            case "host":
                want = "http://other.example.test/two"
                _ = await js(block.view, link(want, ""))
            case "window": _ = await js(block.view, link(two, "a.target='_blank'"))
            case "download":
                (want, stays) = (root, true)
                _ = await js(block.view, link(two, "a.download='x'"))
            case "reload":
                want = root
                _ = await r.commands.reload(id)
            default:
                want = one
                XCTAssertTrue(r.commands.back(id), what)
            }
            if way != "link", way != "download" { XCTAssertTrue(block.halted == nil, "\(what): the stopped load is kept") }
            let came = await until {
                guard r.shown(id) == want, !block.view.isLoading else { return false }
                return await self.js(block.view, "window.mark") == (stays ? "1" : "undefined")
            }
            XCTAssertTrue(came, "\(what): \(r.shown(id)), loading \(block.view.isLoading)")
            await settle()
            XCTAssertEqual(r.shown(id), want, what)
            XCTAssertTrue(isStill(block), "\(what): asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)")
        } }
    }

    // MARK: #3640: what is pressed before the stopped load starts

    private func link(_ to: String, _ more: String = "") -> String {
        "(()=>{const a=document.createElement('a');a.href='\(to)';\(more);a.textContent='x';document.body.append(a);a.click();return 1})()"
    }

    /// The guard has not been asked about the stopped load yet, so each press surely comes before its start.
    func testWhatIsPressedBeforeTheStoppedLoadStartsIsNotStopped() async throws {
        let root = Self.internet + "/", other = "http://other.example.test/two"
        for (way, again) in [("link", false), ("host", false), ("window", false), ("download", false), ("refused", false), ("link", true), ("download", true)] {
            let (r, id, block, one, two) = try await shows(.far), what = "\(way) after a \(again ? "reload" : "load")"
            _ = await js(block.view, "(window.mark=1)")
            let mover = FragmentMover(block, .before, "1"), address = try XCTUnwrap(URL(string: two))
            mover.holds = true
            let going = Task { again ? await block.reload(within: .seconds(15), toEnd: true) : await block.load(address, within: .seconds(15)) }
            let asked = await until { mover.held.count == 1 }
            XCTAssertTrue(asked, "\(what): the guard was not asked, so this shows nothing")
            block.stop()
            XCTAssertTrue(block.isStopping, what)
            let answer = await going.value
            XCTAssertEqual(answer, WebBlock.stopped, what)
            mover.holds = false
            let want = ["link": root, "host": other, "window": root][way] ?? one, stays = want == one
            switch way {
            case "window": _ = await js(block.view, link(want, "a.target='_blank'"))
            case "download": _ = await js(block.view, link(two, "a.download='x'"))
            case "refused": _ = await js(block.view, link(r.near.url("/two")))   // an address of the other kind
            default: _ = await js(block.view, link(want))
            }
            if way != "host", way != "window" { XCTAssertTrue(block.halted != nil, "\(what): the stopped load would show its page if it came late") }
            let came = await until { r.shown(id) == want && self.isStill(block) }
            XCTAssertTrue(came, "\(what): \(r.shown(id)), asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)")
            mover.lets()
            await settle()
            XCTAssertEqual(r.shown(id), want, what)
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, stays ? "1" : "undefined", what)
            XCTAssertTrue(isStill(block), "\(what): at the end, loading \(block.view.isLoading)")
        }
    }

    /// A step within the page leaves one behind that never starts; the guard's yes to it is told by hand.
    func testALinkAfterAStoppedStepLoads() async throws {
        for want in [Self.internet + "/two", "http://other.example.test/two"] {
            let (r, id, block, one, _) = try await shows(.far)
            _ = await js(block.view, "(history.pushState(0,'','/one?moved'),1)")
            let moved = await until { r.shown(id) == one + "?moved" }
            XCTAssertTrue(moved && r.commands.back(id), want)
            let within = await until { r.shown(id) == one && !block.view.isLoading }
            XCTAssertTrue(within, want)
            block.steps()
            block.stop()
            XCTAssertTrue(block.isStopping, want)
            _ = await js(block.view, link(want))
            if want.hasPrefix(Self.internet) { XCTAssertTrue(block.halted != nil, "the stopped step would show its page if it came late") }
            let came = await until { r.shown(id) == want && self.isStill(block) }
            XCTAssertTrue(came, "\(want): \(r.shown(id)), moving \(block.isMoving), loading \(block.view.isLoading)")
        }
    }

    /// The stop at the start is lost too: the answer of the server is turned down, and a page that gets in all the same loads nothing more.
    func testAStoppedLoadWhoseStopAtTheStartIsLostEndsToo() async throws {
        for gets in [false, true] {
            let (r, id, block, one, two) = try await shows(.near), mover = FragmentMover(block, .before, "1")
            let slow = two.replacingOccurrences(of: "/two", with: "/slow"), address = try XCTUnwrap(URL(string: gets ? slow : two))
            (mover.mutes, mover.takesAll) = (true, gets)
            try stops(block, mover, on: one)
            let answer = await block.load(address, within: .seconds(15))
            XCTAssertEqual(answer, WebBlock.stopped)
            block.started(block.halted)
            await comesLate(block, mover, address)
            let asked = await until { r.near.saw(address.path) == 1 }
            XCTAssertTrue(asked, "the load did not start, so this shows nothing")
            let isOver = await until { !block.view.isLoading && (!gets || r.shown(id) == slow) }
            XCTAssertTrue(isOver, "\(gets): loading \(block.view.isLoading), \(r.shown(id))")
            await settle()
            XCTAssertEqual(r.shown(id), gets ? slow : one)
        }
    }

    /// The load had started when the person stopped it, and this stop is lost.
    func testALoadStoppedAfterItsStartShowsNothing() async throws {
        let (r, id, block, one, two) = try await shows(.near), mover = FragmentMover(block, .before, "1"), address = try XCTUnwrap(URL(string: two))
        (r.gate.path, r.gate.holds) = ("/two", true)
        let going = Task { await block.load(address, within: .seconds(15)) }
        let started = await until { r.near.saw("/two") == 1 && !block.isAsking }
        XCTAssertTrue(started, "the load did not start, so this shows nothing")
        block.stop()
        let answer = await going.value
        XCTAssertEqual(answer, WebBlock.stopped)
        r.gate.holds = false
        await comesLate(block, mover, address)
        let came = await until { mover.loads.count == 2 && !block.view.isLoading }
        XCTAssertTrue(came, "\(mover.loads), loading \(block.view.isLoading)")
        await settle()
        XCTAssertEqual(r.shown(id), one)
    }

    func testAStoppedLoadIsLetGoWithItsPage() async throws {
        for end in ["close", "process"] {
            let (r, id, block, one, two) = try await shows(.near), mover = FragmentMover(block, .before, "1"), address = try XCTUnwrap(URL(string: two))
            try stops(block, mover, on: one)
            _ = await block.load(address, within: .seconds(15))
            XCTAssertTrue(block.halted != nil, end)
            if end == "close" { r.blocks.close(id) } else { block.processEnded() }
            XCTAssertTrue(block.halted == nil, end)
        }
    }

    // MARK: #3674: WebKit shows a page and never told its start

    /// At rest, and the next step works.
    private func rests(_ r: Rig, _ id: String, _ block: WebBlock, _ mover: FragmentMover, on want: String, then: String, _ what: String, line: UInt = #line) async {
        let came = await until { r.shown(id) == want && self.isStill(block) }
        XCTAssertTrue(came, "\(what): \(r.shown(id)), asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)", line: line)
        mover.mutes = false
        XCTAssertTrue(what.hasPrefix("back") ? r.commands.forward(id) : r.commands.back(id), what, line: line)
        let stepped = await until { r.shown(id) == then && self.isStill(block) }
        XCTAssertTrue(stepped, "\(what), then a step: \(r.shown(id)), moving \(block.isMoving), loading \(block.view.isLoading)", line: line)
    }

    /// What the app asks for, and a link to another host and a page that sends on to one, which the app loads for the page.
    func testALoadWithoutAStartIsThere() async throws {
        for place in [Place.far, .near] { for way in place == .far ? ["open", "link", "away"] : ["open"] {
            let (r, id, block, one, two) = try await shows(place), mover = FragmentMover(block, .before, "1"), what = "\(way) \(place)"
            let other = "http://other.example.test/two"
            mover.mutes = true
            if way == "link" {
                _ = await js(block.view, link(other))
            } else {
                let answer = await block.load(try XCTUnwrap(URL(string: way == "away" ? Self.internet + "/away" : two)), within: .seconds(15))
                XCTAssertEqual(answer, .loaded, what)
            }
            if way == "away" {   // its page stays in the list, and would send on again
                let came = await until { r.shown(id) == other && self.isStill(block) }
                XCTAssertTrue(came, "\(what): \(r.shown(id)), asking \(block.isAsking)")
            } else {
                await rests(r, id, block, mover, on: way == "link" ? other : two, then: one, what)
            }
        } }
    }

    func testAStepWithoutAStartIsThere() async throws {
        for place in [Place.far, .near] {
            let (r, id, block, one, two) = try await shows(place), what = "back \(place)", there = try await r.goes(id, two, "person")
            XCTAssertEqual(there, "loaded", what)
            let mover = FragmentMover(block, .before, "1")
            mover.mutes = true
            XCTAssertTrue(r.commands.back(id), what)
            await rests(r, id, block, mover, on: one, then: two, what)
        }
    }

    func testAReloadWithoutAStartIsThere() async throws {
        for place in [Place.far, .near] { for toEnd in [false, true] {
            let (r, id, block, one, two) = try await shows(place), what = "reload \(place) \(toEnd)", there = try await r.goes(id, two, "person")
            XCTAssertEqual(there, "loaded", what)
            _ = await js(block.view, "(window.mark=1)")
            let mover = FragmentMover(block, .before, "1")
            mover.mutes = true
            let answer = await block.reload(within: .seconds(15), toEnd: toEnd)
            XCTAssertEqual(answer, toEnd ? .loaded : nil, what)
            let mark = await js(block.view, "window.mark")
            XCTAssertEqual(mark, "undefined", "\(what): the old page is still there")
            await rests(r, id, block, mover, on: two, then: one, what)
        } }
    }

    /// A load that fails is over, and the next one is judged by itself.
    func testALoadThatFailsWithoutAStartIsOver() async throws {
        let (r, id, block, one, two) = try await shows(.near), mover = FragmentMover(block, .before, "1"), dead = try server(), gone = dead.url("/x")
        dead.stop()
        mover.mutes = true
        let answer = await block.load(try XCTUnwrap(URL(string: gone)), within: .seconds(15))
        guard case .failed = answer else { return XCTFail("\(answer)") }
        XCTAssertTrue(isStill(block), "asking \(block.isAsking), moving \(block.isMoving)")
        XCTAssertNil(block.visits?.trail, "the next page would be judged by this address")
        let next = await block.load(try XCTUnwrap(URL(string: two)), within: .seconds(15))
        XCTAssertEqual(next, .loaded)
        await rests(r, id, block, mover, on: two, then: one, "failed")
    }

    /// Its failure came late: a step was asked for since.
    func testAnOlderLoadThatFailsWithoutAStartEndsNoStep() async throws {
        let (r, id, block, _, two) = try await shows(.near), mover = FragmentMover(block, .before, "1"), other = WKWebView()
        let step = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
        mover.holds = true
        let going = Task { try await r.goes(id, two, "person") }
        let asked = await until { mover.held.count == 1 }
        XCTAssertTrue(asked && block.isAsking, "nothing is asked for, so this shows nothing")
        block.takes(step: step)
        block.steps()
        block.failed(block.asked, Self.gone)
        XCTAssertTrue(block.isStepping, "the older load ended the step")
        XCTAssertNotNil(block.visits?.trail)
        r.blocks.close(id)
        mover.lets()
        _ = try await going.value
    }

    /// Stop was pressed while the load was asked for. Its page is there by then, and loads nothing more.
    func testAStoppedLoadWithoutAStartLoadsNothingMore() async throws {
        let (r, id, block, one, two) = try await shows(.near), mover = FragmentMover(block, .before, "1")
        let slow = two.replacingOccurrences(of: "/two", with: "/slow")
        mover.mutes = true
        try stops(block, mover, on: one, isLost: false)
        let answer = await block.load(try XCTUnwrap(URL(string: slow)), within: .seconds(15))
        XCTAssertEqual(answer, WebBlock.stopped)
        await rests(r, id, block, mover, on: slow, then: one, "stopped")
    }

    /// The page of an older move commits while another one is asked for: its own start was told, or not, or it is a step.
    func testAnOlderPageWithoutAStartIsNotTheOneAskedFor() async throws {
        for older in ["told", "untold", "step"] {
            let (r, id, block, one, two) = try await shows(.near), mover = FragmentMover(block, .before, "1"), other = WKWebView()
            let old = try XCTUnwrap(other.loadHTMLString("", baseURL: nil)), answer = WebBox("none")
            mover.holds = true
            let going = Task { answer.value = try await r.goes(id, two, "person") }
            let asked = await until { mover.held.count == 1 }
            XCTAssertTrue(asked && block.isAsking, "\(older): nothing is asked for, so this shows nothing")
            if older == "told" { block.started(old) }
            if older == "step" {
                block.takes(step: old)
                block.steps()
            }
            block.didCommit(old)
            XCTAssertTrue(block.isAsking, "\(older): the older page ended the asking")
            XCTAssertTrue(block.shown == nil, "\(older): the older page has the address of the one asked for")
            block.finished(old)
            await settle()
            XCTAssertEqual(answer.value, "none", "\(older): the older page answered")
            mover.lets()
            try await going.value
            XCTAssertEqual(answer.value, "loaded", older)
            await rests(r, id, block, mover, on: two, then: one, older)
        }
    }

    /// A load starts once: neither its commit after a start that was told, nor a start told after its commit, ends the step asked for since.
    func testALoadStartsOnce() async throws {
        for late in [false, true] {
            let (r, id, block, _, two) = try await shows(.near), mover = FragmentMover(block, .before, "1"), other = WKWebView()
            let step = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
            mover.mutes = late
            let there = try await r.goes(id, two, "person")
            XCTAssertEqual(there, "loaded")
            XCTAssertTrue(isStill(block), "late \(late)")
            block.takes(step: step)
            block.steps()
            if late { block.started(block.asked) } else { block.didCommit(block.asked) }
            XCTAssertTrue(block.isStepping, "late \(late): the load started twice")
        }
    }

    /// With no step on its way too: a start that was told is not taken from the commit, so the next one told still counts.
    func testACommitAfterAToldStartIsNoSecondStart() async throws {
        let (r, id, block, _, two) = try await shows(.near), other = WKWebView()
        let step = try XCTUnwrap(other.loadHTMLString("", baseURL: nil)), there = try await r.goes(id, two, "person")
        XCTAssertEqual(there, "loaded")
        block.didCommit(block.asked)
        block.takes(step: step)
        block.steps()
        block.started(block.asked)
        XCTAssertFalse(block.isStepping, "the commit counted as a start")
    }

    /// #3685: a load is asked for, its start is not told, and something else is asked for since. `then`: what comes of the load at last.
    private func asksSince(_ since: (WebBlock) throws -> Void, then: (WebBlock) throws -> Void) async throws {
        let (r, id, block, _, two) = try await shows(.near), mover = FragmentMover(block, .before, "1")
        mover.holds = true
        let going = Task { try await r.goes(id, two, "person") }
        let asked = await until { mover.held.count == 1 }
        XCTAssertTrue(asked && block.isAsking, "nothing is asked for, so this shows nothing")
        try since(block)
        try then(block)
        r.blocks.close(id)
        mover.lets()
        _ = try await going.value
    }

    func testAnOlderLoadThatComesWithoutAStartEndsNoStep() async throws {
        let other = WKWebView(), step = try XCTUnwrap(other.loadHTMLString("", baseURL: nil))
        try await asksSince({ $0.takes(step: step); $0.steps() }, then: {
            $0.didCommit($0.asked)
            XCTAssertTrue($0.isStepping, "the older load ended the step")
        })
    }

    /// The page asks for the agent's callback since, which redirects to the service for another product: the older failure is not that one's.
    func testAnOlderLoadThatFailsWithoutAStartIsNotThePagesOwnMove() async throws {
        func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }
        let google = try url("https://accounts.google.com/authorize?response_type=code&client_id=a"), callback = try url("https://agents.auth0.com/callback")
        let forX = try url("https://accounts.google.com/o/saml2/initsso?spid=x"), x = try url("http://www.other.test/x")
        try await asksSince({
            let visits = try XCTUnwrap($0.visits)
            visits.moveEnds()
            visits.goes(from: try url("http://www.agents.test/page"), to: google, inHistory: false)
            visits.comes(google)
            visits.personSignsIn()
            XCTAssertTrue(visits.goes(from: google, to: callback, inHistory: false))
            $0.pageMoves(to: callback)
        }, then: {
            let visits = try XCTUnwrap($0.visits)
            $0.failed($0.asked, Self.gone)
            XCTAssertEqual(visits.trail, callback, "the older failure ended the move")
            visits.starts()
            XCTAssertTrue(visits.goes(from: google, to: forX, inHistory: false, isThere: true))
            XCTAssertFalse(visits.goes(from: google, to: x, inHistory: false, isThere: true))
        })
    }
}
