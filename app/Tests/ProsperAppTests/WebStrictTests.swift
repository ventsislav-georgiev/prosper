import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2825: blocks with WebKit's lockdown on, and the check before the first one.
@MainActor final class WebStrictTests: WebInputTestCase {
    private static let other = "http://other.example.test", message = "Strict does not work with this version of macOS"

    /// Our script never reaches the first window of a frame with a source (WebPageScript, #2824), so what is missing there
    /// WebKit took away. The second value says so: its fetch is the browser's own.
    private static let firstWindow = """
    (f=>{f.src='/one';document.documentElement.append(f);const w=f.contentWindow,t=typeof w.RTCPeerConnection+' '+/native code/.test(w.fetch);f.remove();return t})(document.createElement('iframe'))
    """

    private func setup() throws -> (site: WebTestSite, local: WebTestServer, proxy: WebTestServer, blocks: WebBlocks) {
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/one", "<title>one</title>")
        site.page("/two", "<title>two</title>")
        addTeardownBlock { @MainActor in b.closeAll() }
        return (site, local, proxy, b)
    }

    /// Keeps the check's questions until the row answers them.
    @MainActor private final class Held {
        var answers: [@MainActor (String?) -> Void] = []
        init(_ check: WebStrictCheck) { check.ask = { [weak self] in self?.answers.append($1) } }
    }

    private func assertFailed(_ state: WebOpenState, _ reason: String, line: UInt = #line) { XCTAssertEqual(state, .failed(reason), line: line) }

    // MARK: what strict is

    func testStrictIsOffByDefaultAndTakesWebRTCFromBothKindsOfPage() async throws {
        let (_, local, _, b) = try setup()
        for (id, url) in [("a", local.url("/one")), ("b", Self.internet + "/one")] {
            let normal = await b.open(id, url), has = await js(b.view(for: id), Self.firstWindow)
            XCTAssertEqual(normal, .loaded, url)
            XCTAssertEqual(has, "function true", "\(url): the control has it")
            XCTAssertEqual(b.state(of: id)?.isStrict, false)
            let strict = await b.open(id, url, strict: true), none = await js(b.view(for: id), Self.firstWindow)
            XCTAssertEqual(strict, .loaded, url)
            XCTAssertEqual(none, "undefined true", url)
            XCTAssertEqual(b.state(of: id)?.isStrict, true)
        }
        XCTAssertTrue(b.strictCheck.view == nil, "the hidden view is gone after the check")
        let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView)
        view.guardian.webViewWebContentProcessDidTerminate(view)
        XCTAssertEqual(b.state(of: "a")?.isCrashed, true)
        XCTAssertEqual(b.state(of: "a")?.isStrict, true, "also while crashed")
    }

    /// The top page: our scripts are taken off the view and the next page loads without them. The last two values prove that,
    /// the block's script would answer false to both.
    func testWebRTCIsGoneFromTheTopPageWithoutOurScript() async throws {
        let (_, local, _, b) = try setup()
        let question = "[typeof RTCPeerConnection,/native code/.test(navigator.sendBeacon),new Request('/',{keepalive:true}).keepalive].join()"
        for (strict, want) in [(false, "function,true,true"), (true, "undefined,true,true")] {
            _ = await b.open("a", local.url("/one"), strict: strict)
            let view = try XCTUnwrap(b.view(for: "a") as? WKWebView), ours = await js(view, question)
            XCTAssertEqual(ours, "undefined,false,false", "our script runs, strict \(strict)")
            view.configuration.userContentController.removeAllUserScripts()
            let again = await b.open("a", local.url("/two"), strict: strict), bare = await js(view, question)
            XCTAssertEqual(again, .loaded)
            XCTAssertTrue(b.view(for: "a") === view)
            XCTAssertEqual(bare, want)
        }
    }

    func testStrictIsFixedForTheLifeOfTheView() async throws {
        let (_, local, _, b) = try setup()
        var old = WebWeak(nil), stores: [ObjectIdentifier] = [], kept: [WKWebsiteDataStore] = []
        for strict in [true, false, true] {
            let opened = await b.open("a", local.url("/one"), strict: strict)
            XCTAssertEqual(opened, .loaded)
            let freed = await until { old.object == nil }
            XCTAssertTrue(freed, "the view before is freed")
            XCTAssertEqual(b.state(of: "a")?.isStrict, strict)
            old = WebWeak(b.view(for: "a"))
            let store = try XCTUnwrap((b.view(for: "a") as? WKWebView)?.configuration.websiteDataStore)
            stores.append(ObjectIdentifier(store))
            kept.append(store)   // or a new store could get the place of a freed one
            let same = await b.open("a", local.url("/two"), strict: strict)
            XCTAssertEqual(same, .loaded)
            XCTAssertTrue(old.object != nil && b.view(for: "a") === old.object, "the same value goes on in its view")
        }
        XCTAssertEqual(Set(stores).count, 3)
        XCTAssertEqual(kept.count, 3)
    }

    // MARK: what still works

    /// The page script by its fetch, the rule list by a request to this Mac, which arrives once the list is taken away.
    func testTheRuleListStillStopsARequestToThisMac() async throws {
        let (_, _, proxy, b) = try setup(), victim = try server()
        let opened = await b.open("a", Self.internet + "/one", strict: true)
        XCTAssertEqual(opened, .loaded)
        let view = try XCTUnwrap(b.view(for: "a") as? WKWebView)
        let script = await js(view, "/native code/.test(fetch)")
        XCTAssertEqual(script, "false", "the page script is there")
        let ask = "(fetch('\(victim.url("/x"))',{mode:'no-cors'}).catch(()=>{}),fetch('/own').catch(()=>{}),1)"
        _ = await js(view, ask)
        let own = await until { proxy.saw("/own") == 1 }
        XCTAssertTrue(own)
        await settle()
        XCTAssertEqual(victim.connections, 0)
        view.configuration.userContentController.removeAllContentRuleLists()
        _ = await js(view, ask)
        let came = await until { victim.connections > 0 }
        XCTAssertTrue(came, "the control: without the list it arrives")
    }

    func testTheReaderAndTheInputWork() async throws {
        let (site, local, _, b) = try setup()
        site.page("/page", Self.page + "<a href='/two'>second page</a><script>i.setAttribute('aria-label','name')</script>")
        let opened = await b.open("a", local.url("/page"), strict: true)
        XCTAssertEqual(opened, .loaded)
        let r = try InputRig(blocks: b, site: site, server: local), view = try XCTUnwrap(r.view), reader = WebReader(view)
        guard case .success(let shown) = await reader.snapshot() else { return XCTFail("no snapshot") }
        XCTAssertTrue(shown.nodes.contains { $0.link == local.url("/two") }, "\(shown.nodes)")
        let field = try XCTUnwrap(shown.nodes.first { $0.label == "name" }?.ref, "\(shown.nodes)")
        guard case .found(_, let point, let kind) = await reader.locate(field) else { return XCTFail("the field has no place") }
        XCTAssertEqual(kind, .text)
        assertDone(await r.input.click(at: point))
        assertDone(await r.input.insert("two words"))
        await has(r, "val(i)", "two words")
        assertDone(await r.input.click(at: await center(r, "b")))
        await has(r, "CLICKS", "1")
        r.assertClean()
    }

    /// Hands everything to the guard and writes down what it answered to a page's or the app's load.
    private final class Spy: NSObject, WKNavigationDelegate {
        let real: WebBlockGuard
        private(set) var answers: [String] = []
        init(_ real: WebBlockGuard) { self.real = real }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            real.webView(webView, decidePolicyFor: action) { policy in
                self.answers.append("\(action.request.url?.absoluteString ?? "") \(policy == .allow ? "allow" : "cancel")")
                decisionHandler(policy)
            }
        }
        nonisolated override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || real.responds(to: selector) }
        nonisolated override func forwardingTarget(for selector: Selector!) -> Any? { real }
    }

    func testAMoveToAnotherHostAndAReloadStayStrict() async throws {
        let (_, _, proxy, b) = try setup()
        let opened = await b.open("a", Self.internet + "/one", strict: true)
        XCTAssertEqual(opened, .loaded)
        let view = try XCTUnwrap(b.view(for: "a") as? WebBlockView), spy = Spy(view.guardian)
        view.navigationDelegate = spy
        _ = await js(view, "(location.href='\(Self.other)/two',1)")
        let moved = await until { b.state(of: "a")?.address == Self.other && !view.isLoading }
        XCTAssertTrue(moved)
        XCTAssertEqual(spy.answers, [Self.other + "/two cancel", Self.other + "/two allow"], "the page's move is loaded by the app")
        let there = await js(view, Self.firstWindow)
        XCTAssertEqual(there, "undefined true")
        _ = await js(view, "(window.before=1,location.reload(),1)")
        let reloaded = await until { proxy.saw("/two") == 2 && !view.isLoading }
        XCTAssertTrue(reloaded)
        let fresh = await until { await self.js(view, "typeof window.before") == "undefined" }
        XCTAssertTrue(fresh)
        let still = await js(view, Self.firstWindow)
        XCTAssertEqual(still, "undefined true")
        XCTAssertTrue(b.view(for: "a") === view && b.state(of: "a")?.isStrict == true)
        view.navigationDelegate = view.guardian
    }

    // MARK: the check

    /// The same page and question in a view without lockdown: both are there, so the check can say no.
    func testTheQuestionFindsBothInANormalView() async throws {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .nonPersistent()
        c.preferences.inactiveSchedulingPolicy = .throttle
        let view = WKWebView(frame: .zero, configuration: c)
        view.loadHTMLString(WebStrictCheck.html, baseURL: WebStrictCheck.base)
        let ready = await until { view.title == "check" && !view.isLoading }
        XCTAssertTrue(ready)
        let said = await js(view, WebStrictCheck.question)
        XCTAssertEqual(said, "function function")
    }

    func testTheHiddenViewIsLockedDownAndHasNoScriptOfOurs() async throws {
        let (_, local, _, b) = try setup(), real = b.strictCheck.ask
        XCTAssertEqual(b.strictCheck.limit, .seconds(5))
        var asked = 0
        b.strictCheck.ask = { view, answer in
            asked += 1
            let c = view.configuration
            XCTAssertTrue(c.defaultWebpagePreferences.isLockdownModeEnabled)
            XCTAssertTrue(c.userContentController.userScripts.isEmpty)
            XCTAssertFalse(c.websiteDataStore.isPersistent)
            XCTAssertTrue(view.window == nil && view.url == WebStrictCheck.base)
            real(view, answer)
        }
        for id in ["a", "b"] {
            let opened = await b.open(id, local.url("/one"), strict: true)
            XCTAssertEqual(opened, .loaded)
        }
        XCTAssertEqual(asked, 1, "a yes is kept")
    }

    func testACheckThatDoesNotPassOpensNothingAndTheNextOpenAsksAgain() async throws {
        let (_, local, _, b) = try setup(), real = b.strictCheck.ask
        for answer in ["function undefined", "undefined function", nil] {
            var asked = 0
            b.strictCheck.ask = { asked += 1; $1(answer) }
            assertFailed(await b.open("a", local.url("/one"), strict: true), Self.message)
            XCTAssertEqual(asked, 1, "\(answer ?? "an error")")
            XCTAssertTrue(b.view(for: "a") == nil && b.state(of: "a") == nil && b.strictCheck.view == nil)
        }
        b.strictCheck.ask = { _, _ in }
        b.strictCheck.limit = .milliseconds(500)
        assertFailed(await b.open("a", local.url("/one"), strict: true), Self.message)
        XCTAssertTrue(b.strictCheck.view == nil, "no answer in time")
        XCTAssertEqual(local.connections, 0)
        (b.strictCheck.ask, b.strictCheck.limit) = (real, .seconds(5))
        let good = await b.open("a", local.url("/one"), strict: true)
        XCTAssertEqual(good, .loaded)
    }

    func testTheHiddenPagesEndIsANo() async throws {
        let (_, local, _, b) = try setup(), held = Held(b.strictCheck)
        b.strictCheck.limit = .seconds(60)
        let open = Task { await b.open("a", local.url("/one"), strict: true) }
        let asked = await until { held.answers.count == 1 }
        XCTAssertTrue(asked)
        let view = try XCTUnwrap(b.strictCheck.view)
        b.strictCheck.webViewWebContentProcessDidTerminate(view)
        assertFailed(await open.value, Self.message)
    }

    // MARK: lifecycle

    func testANormalOpenDoesNotWaitForTheCheck() async throws {
        let (_, local, _, b) = try setup(), held = Held(b.strictCheck)
        b.strictCheck.limit = .seconds(60)
        let strict = Task { await b.open("a", local.url("/one"), strict: true) }
        let asked = await until { held.answers.count == 1 }
        XCTAssertTrue(asked)
        let normal = await b.open("b", local.url("/two"))
        XCTAssertEqual(normal, .loaded)
        XCTAssertTrue(b.strictCheck.view != nil && b.view(for: "a") == nil, "the check still runs")
        held.answers.last?("undefined undefined")
        let state = await strict.value
        XCTAssertEqual(state, .loaded)
    }

    func testTwoStrictOpensShareOneCheck() async throws {
        let (_, local, _, b) = try setup(), held = Held(b.strictCheck)
        b.strictCheck.limit = .seconds(60)
        let first = Task { await b.open("a", local.url("/one"), strict: true) }
        let asked = await until { held.answers.count == 1 }
        XCTAssertTrue(asked)
        let view = b.strictCheck.view
        let second = Task { await b.open("b", local.url("/two"), strict: true) }
        let waits = await until { b.strictCheck.waiting.count == 2 }
        XCTAssertTrue(waits)
        XCTAssertTrue(view != nil && b.strictCheck.view === view, "one hidden view")
        held.answers.first?("undefined undefined")
        let states = await [first.value, second.value]
        XCTAssertEqual(states, [.loaded, .loaded])
        XCTAssertEqual(held.answers.count, 1)
    }

    func testACloseOrANewerOpenDuringTheCheckEndsTheOlderOpen() async throws {
        let (_, local, _, b) = try setup(), held = Held(b.strictCheck), ended = "the block was closed, or opened again"
        b.strictCheck.limit = .seconds(60)
        let closed = Task { await b.open("a", local.url("/one"), strict: true) }
        let replaced = Task { await b.open("b", local.url("/one"), strict: true) }
        let asked = await until { held.answers.count == 1 && b.strictCheck.waiting.count == 2 }
        XCTAssertTrue(asked)
        b.close("a")
        let newer = await b.open("b", local.url("/two"))
        XCTAssertEqual(newer, .loaded)
        held.answers.last?("undefined undefined")
        assertFailed(await closed.value, ended)
        assertFailed(await replaced.value, ended)
        XCTAssertTrue(b.view(for: "a") == nil)
        XCTAssertEqual(b.state(of: "b")?.isStrict, false, "the newer one stays")
        XCTAssertEqual(local.saw("/one"), 0)
    }

    func testCloseAllDuringTheCheckFreesTheHiddenView() async throws {
        let (_, local, _, b) = try setup(), real = b.strictCheck.ask, held = Held(b.strictCheck)
        b.strictCheck.limit = .seconds(60)
        let open = Task { await b.open("a", local.url("/one"), strict: true) }
        let asked = await until { held.answers.count == 1 }
        XCTAssertTrue(asked)
        let hidden = WebWeak(b.strictCheck.view)
        XCTAssertTrue(hidden.object != nil)
        b.closeAll()
        XCTAssertTrue(b.strictCheck.view == nil, "at once, not at the limit")
        assertFailed(await open.value, "the block was closed, or opened again")
        let freed = await until { hidden.object == nil }
        XCTAssertTrue(freed)
        held.answers.last?("undefined undefined")   // late: nobody asks any more
        b.strictCheck.ask = { $1("function function") }
        assertFailed(await b.open("a", local.url("/one"), strict: true), Self.message)
        b.strictCheck.ask = real
        let good = await b.open("a", local.url("/one"), strict: true)
        XCTAssertEqual(good, .loaded)
    }

    /// The open that runs holds WebBlocks until the check answers or its time is over; then all of it goes.
    func testWebBlocksDroppedDuringTheCheck() async throws {
        let (_, local, proxy, _) = try setup()
        var b: WebBlocks? = blocks(proxy.proxy)
        b?.strictCheck.ask = { _, _ in }
        b?.strictCheck.limit = .seconds(1)
        let open = Task { [weak b] in await b?.open("a", local.url("/one"), strict: true) }
        let runs = await until { b?.strictCheck.view != nil }
        XCTAssertTrue(runs)
        let hidden = WebWeak(b?.strictCheck.view), dropped = WebWeak(b)
        b = nil
        let state = await open.value
        XCTAssertEqual(state, .failed(Self.message))
        let freed = await until { hidden.object == nil && dropped.object == nil }
        XCTAssertTrue(freed, "view \(hidden.object == nil), blocks \(dropped.object == nil)")
        XCTAssertEqual(local.connections, 0)
    }
}
