import AppKit
import WebKit
import XCTest
@testable import ProsperWebBlock

/// #2820: the person comes first, and an action that ends early leaves nothing behind.
@MainActor final class WebInputLifecycleTests: WebInputTestCase {
    // MARK: busy

    func testBusyForThreeSecondsAfterThePersonsLastEvent() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view), base = ContinuousClock.now
        r.input.now = { base + r.later }
        await focus(r, "ta")
        let events: [(String, () -> Void)] = [
            ("key", { view.keyDown(with: r.letter()) }), ("mouse up", { view.mouseUp(with: r.mouse(.leftMouseUp)) }),
            ("mouse down", { view.mouseDown(with: r.mouse(.leftMouseDown)) }),
        ]
        for (name, send) in events {
            r.later += .seconds(60)
            send()
            r.later += .milliseconds(2900)
            let added = r.added, early = await r.input.insert("no")
            XCTAssertEqual(early, .busy, name)
            XCTAssertEqual(r.added, added, name)
            r.later += .milliseconds(100)
            assertDone(await r.input.press(.right), name)
        }
        let text = await js(r.view, "ta.value.includes('no')")
        XCTAssertEqual(text, "false", "nothing was sent")
    }

    func testBusyWhileThePersonHoldsAButton() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        r.buttons = 1
        view.mouseDown(with: r.mouse(.leftMouseDown))
        r.later += .seconds(60)
        let held = await r.input.press(.right)
        XCTAssertEqual(held, .busy)
        r.buttons = 0   // a menu took the way up, so the view never got it
        assertDone(await r.input.press(.right))
        r.assertClean()
    }

    func testBusyWhileThePersonComposesText() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        r.window.personAsks = true
        XCTAssertTrue(r.window.makeFirstResponder(view))
        await focus(r, "ta")
        let client = try XCTUnwrap(view as? any NSTextInputClient), nowhere = NSRange(location: NSNotFound, length: 0)
        client.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
        await has(r, "ta.value", "か")
        r.later += .seconds(60)
        let noted = await until(.seconds(5)) { r.later += .seconds(60); return await r.input.insert("") == .busy }
        XCTAssertTrue(noted, "busy long after the last event")
        client.insertText("蚊", replacementRange: nowhere)
        let free = await until(.seconds(5)) { r.later += .seconds(60); return await r.input.insert("") == .done }
        XCTAssertTrue(free)
    }

    func testASecondActionIsBusyWhileOneRuns() async throws {
        let r = try await rig()
        await focus(r, "ta")
        var second: WebInputResult?
        r.during = { if second == nil { second = await r.input.insert("two") } }
        assertDone(await r.input.insert("one"))
        XCTAssertEqual(second, .busy)
        await has(r, "ta.value", "one")
        r.assertClean()
    }

    // MARK: interrupted

    func testThePersonsKeyStopsAClickWithoutPressing() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        r.during = { if r.input.pressed { view.keyDown(with: r.letter()) } }
        let result = await r.input.click(at: await center(r, "b"))
        XCTAssertEqual(result, .interrupted(sent: 0))
        XCTAssertFalse(r.input.pressed)
        await has(r, "LOG.includes('mousedown@b') && LOG.some(e=>e.startsWith('mouseup@'))", "true", "the button is let go")
        let clicks = await js(r.view, "CLICKS")
        XCTAssertEqual(clicks, "0", "beside the page's button")
        r.assertClean()
    }

    func testThePersonsKeyStopsTextAndKeysWhereTheyAre() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        await focus(r, "ta")
        var waits = 0
        r.during = { if !r.input.guards.sent.isEmpty { waits += 1; if waits == 1 { view.mouseUp(with: r.mouse(.leftMouseUp)) } } }
        let keys = await r.input.type("abc", asKeys: true)
        XCTAssertEqual(keys, .interrupted(sent: 1))
        await has(r, "ta.value", "a")
        r.later += .seconds(60)
        var pieces = 0
        r.during = { pieces += 1; if pieces == 1 { view.mouseUp(with: r.mouse(.leftMouseUp)) } }
        let text = await r.input.insert(String(repeating: "b", count: 450))
        XCTAssertEqual(text, .interrupted(sent: 200))
        await has(r, "ta.value.length", "201")
        r.assertClean()
    }

    func testACancelledCallerStopsTheAction() async throws {
        let r = try await rig()
        await focus(r, "ta")
        let task = Task { await r.input.insert(String(repeating: "b", count: 450)) }
        r.during = { task.cancel() }
        let result = await task.value
        XCTAssertEqual(result, .interrupted(sent: 0))
        r.assertClean()
    }

    // MARK: gone

    func testCloseDuringAnActionEndsIt() async throws {
        for keys in [true, false] {
            let r = try await rig()
            await focus(r, "ta")
            var waits = 0
            r.during = { waits += 1; if waits == 2 { r.blocks.close("a") } }   // the first wait is the one for the focus
            let result = await r.input.type(String(repeating: "c", count: 450), asKeys: keys)
            XCTAssertEqual(result, .gone)
            XCTAssertEqual(r.added, 1)
            XCTAssertEqual(r.removed, 1)
            XCTAssertTrue(r.input.guards.sent.isEmpty)
            let after = await r.input.press(.enter)
            XCTAssertEqual(after, .gone)
        }
    }

    /// The end of the page process is told by the delegate call WebKit makes; no process is ended here.
    func testACrashDuringAnActionEndsIt() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        await focus(r, "ta")
        r.during = { if !r.input.guards.sent.isEmpty { view.guardian.webViewWebContentProcessDidTerminate(view) } }
        let result = await r.input.type("abc", asKeys: true)
        XCTAssertEqual(result, .gone)
        r.assertClean()
    }

    func testANewDocumentDuringAnActionEndsIt() async throws {
        let r = try await rig()
        await focus(r, "ta")
        var waits = 0
        r.during = {
            waits += 1
            if waits == 2 { _ = await r.blocks.open("a", r.server.url("/two")) }
        }
        let result = await r.input.insert(String(repeating: "c", count: 450))
        XCTAssertEqual(result, .gone)
        r.during = nil
        assertDone(await r.input.press(.right), "the block itself goes on")
        r.assertClean()
    }

    func testAnEnterThatOpensThePageItLeadsToIsDone() async throws {
        let r = try await rig("<!doctype html><title>input</title><body><form action=/two><input id=i></form><script>var LOG=[]</script>")
        await focus(r, "i")
        assertDone(await r.input.press(.enter))
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        r.assertClean()
    }

    func testABlockDroppedDuringAnActionIsFreed() async throws {
        let site = WebTestSite(), local = try server(site), proxy = try server(site)
        site.page("/page", Self.page)
        var b: WebBlocks? = blocks(proxy.proxy)
        _ = await b?.open("a", local.url("/page"))
        let view = WebWeak(b?.view(for: "a")), window = hiddenWindow(b?.view(for: "a"))
        let input = try XCTUnwrap(b?.input(for: "a")), count = WebBox(0), waits = WebBox(0)
        input.guards.add = { _ in count.value += 1; return NSObject() }
        input.guards.remove = { _ in count.value -= 1 }
        input.pause = { wait in
            waits.value += 1
            if waits.value == 2 {
                XCTAssertEqual(count.value, 1)
                b = nil
                window.contentView = nil
            }
            try? await Task.sleep(for: wait)
        }
        let result = await input.insert(String(repeating: "c", count: 450))
        XCTAssertEqual(result, .gone)
        let freed = await until { view.object == nil && count.value == 0 }
        XCTAssertTrue(freed, "view \(view.object == nil), monitors \(count.value)")
    }

    func testAPageThatHangsKeepsTheGuardsUntilItAnswers() async throws {
        let r = try await rig("<!doctype html><title>input</title><body><script>var LOG=[];onkeydown=()=>{const e=Date.now()+5000;while(Date.now()<e);}</script>")
        let result = await r.input.type("ab", asKeys: true)
        XCTAssertEqual(result, .unanswered(sent: 1))
        XCTAssertEqual(r.removed, 0, "the key can still come back")
        let lifted = await until { r.removed == 1 }
        XCTAssertTrue(lifted)
        r.assertClean()
    }

    func testAnActionThatCannotStartSendsNothing() async throws {
        let r = try await rig()
        r.view?.removeFromSuperview()
        let result = await r.input.press(.enter)
        XCTAssertEqual(result, .refused("the page is in no window"))
        XCTAssertEqual(r.added, 0)
    }
}

/// #2820: what a click may lead to. Two made-up hosts, both answered by the test proxy; no real link is ever tried.
@MainActor final class WebInputPageTests: WebInputTestCase {
    /// Passes everything to the guard and writes down what it answered.
    private final class Spy: NSObject, WKNavigationDelegate {
        let real: WebBlockGuard
        private(set) var answers: [String] = []
        init(_ real: WebBlockGuard) { self.real = real }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let kind = action.navigationType == .linkActivated ? "link" : action.navigationType == .other ? "load" : "form"
            let n = answers.count
            answers.append("")
            real.webView(webView, decidePolicyFor: action) { policy in
                self.answers[n] = "\(kind) \(action.request.url?.host() ?? "")\(action.request.url?.path() ?? "") \(policy == .allow ? "allow" : "cancel")"
                decisionHandler(policy)
            }
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { real.webView(webView, didStartProvisionalNavigation: navigation) }
    }

    private static let other = "http://other.example.test"

    private func linkRig(_ body: String) async throws -> (InputRig, Spy) {
        let site = WebTestSite(), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/page", "<!doctype html><title>links</title><style>a,button{display:block;width:300px;height:40px}</style><body>\(body)<script>var LOG=[]</script>")
        site.page("/two", "<title>two</title>")
        let opened = await b.open("a", Self.internet + "/page")
        XCTAssertEqual(opened, .loaded)
        let rig = try InputRig(blocks: b, site: site, server: proxy), view = try XCTUnwrap(rig.view), spy = Spy(view.guardian)
        view.navigationDelegate = spy
        addTeardownBlock { @MainActor in b.closeAll(); _ = spy }
        return (rig, spy)
    }

    /// WebKit asks macOS for an app when a link to another host is allowed, and never for a load the app starts.
    func testAClickedLinkToAnotherHostIsLoadedByTheApp() async throws {
        let (r, spy) = try await linkRig("<a id=l href='\(Self.other)/two'>two</a>")
        assertDone(await r.input.click(at: await center(r, "l")))
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        XCTAssertEqual(spy.answers, ["link other.example.test/two cancel", "load other.example.test/two allow"])
        XCTAssertEqual(r.server.saw("/two"), 1)
        XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.other)
        XCTAssertTrue(r.blocks.state(of: "a")?.blockedHost == nil)
        XCTAssertEqual(r.view?.backForwardList.backList.map { $0.url.absoluteString }, [Self.internet + "/page"])
        r.assertClean()
    }

    func testALinkOnTheSameHostAndItsRedirectToAnother() async throws {
        let (r, spy) = try await linkRig("<a id=l href='/r?u=\(Self.other)/two'>two</a>")
        assertDone(await r.input.click(at: await center(r, "l")))
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        XCTAssertEqual(spy.answers, ["link page.example.test/r allow", "link other.example.test/two cancel", "load other.example.test/two allow"])
        XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.other)
    }

    func testALinkToANewWindowIsRefusedBeforeMacOSIsAsked() async throws {
        let (r, spy) = try await linkRig("<a id=l target=_blank href='\(Self.other)/two'>two</a>")
        assertDone(await r.input.click(at: await center(r, "l")))
        let asked = await until { spy.answers.count == 1 }
        XCTAssertTrue(asked)
        XCTAssertEqual(spy.answers, ["link other.example.test/two cancel"])
        XCTAssertEqual(r.server.saw("/two"), 0)
        XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.internet)
    }

    func testAScriptAndAFormGoTheirOwnWay() async throws {
        for (name, body, answer) in [("script", "<button id=l onclick=\"location.href='\(Self.other)/two'\">go</button>", "load other.example.test/two allow"),
                                     ("form", "<form method=post action='\(Self.other)/two'><button id=l>go</button></form>", "form other.example.test/two allow")] {
            let (r, spy) = try await linkRig(body)
            assertDone(await r.input.click(at: await center(r, "l")), name)
            let two = await titled(r.blocks, "a", "two")
            XCTAssertTrue(two, name)
            XCTAssertEqual(spy.answers, [answer], name)
        }
    }

    /// A link clicked before the first load ended: the block's answer follows the load the app made of it.
    func testAFirstLoadThatEndsInAClickedLinkIsLoaded() async throws {
        let site = WebTestSite(), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/page", "<a id=l href='\(Self.other)/two'>two</a><script>l.click()</script><img src=/never>")
        site.page("/two", "<title>two</title>")
        let opened = await b.open("a", Self.internet + "/page")
        XCTAssertEqual(opened, .loaded)
        XCTAssertEqual(b.state(of: "a")?.address, Self.other)
        b.closeAll()
    }
}
