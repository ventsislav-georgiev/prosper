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

    /// A composition whose frame the page removed reports no end; it ends when the view gives up the keyboard.
    func testACompositionEndsWithTheKeyboard() async throws {
        let r = try await rig()
        r.personTakesTheWebView()
        r.input.composition(true)
        r.later += .seconds(60)
        let composing = await r.input.insert("")
        XCTAssertEqual(composing, .busy)
        XCTAssertTrue(r.window.makeFirstResponder(r.recorder))
        r.personTakesTheWebView()
        assertDone(await r.input.insert(""))
    }

    /// Only a drop is tried: a paste would read the person's clipboard. The app side treats both alike (WebTakingTests).
    func testADropByThePersonCountsAsTheirs() async throws {
        let r = try await rig(), view = try XCTUnwrap(r.view)
        let board = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.webdrop.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("dropped", forType: .string)
        assertDone(await r.input.insert(""))
        let drag = WebDrag(board, at: view.convert(await center(r, "ta"), to: nil))
        _ = view.draggingEntered(drag)
        let ready = await until(.seconds(5)) { view.draggingUpdated(drag) != [] }
        XCTAssertTrue(ready)
        XCTAssertTrue(view.prepareForDragOperation(drag))
        XCTAssertTrue(view.performDragOperation(drag))
        await has(r, "ta.value", "dropped")
        let noted = await until(.seconds(5)) { await r.input.insert("") == .busy }
        XCTAssertTrue(noted)
    }

    func testASecondActionIsBusyWhileOneRuns() async throws {
        let r = try await rig()
        await focus(r, "ta")
        var asked = false, second: WebInputResult?
        r.during = {
            if asked { return }   // else a second one that goes ahead asks for a third, without end
            asked = true
            second = await r.input.insert("two")
        }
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
            let lifted = await until { r.added == r.removed && r.input.guards.answered }
            XCTAssertTrue(lifted)
            XCTAssertGreaterThan(r.added, 0)
            let after = await r.input.press(.enter)
            XCTAssertEqual(after, .gone)
        }
    }

    /// The page holds the keydown for a second and the block closes meanwhile. The action answers at once; the unused
    /// Enter comes back later and is still dropped. The engine holds the closed view for 2 s (#2843), so the key comes back
    /// in both rounds; `held` holds it for longer, as a pane might. That is so on a macOS without WebKit's call to end the
    /// page's process; with it (#2846) the key goes with the page.
    func testCloseWhileThePageHoldsAKeyKeepsTheMonitor() async throws {
        let call = WebEndedViews.endCall
        addTeardownBlock { @MainActor in WebEndedViews.endCall = call }
        // Once on CI the key neither came back nor got out (v2.216.0-beta.8, cause not known): one of three tries has to
        // show the key that comes back; no try may let it out.
        var cameBack = false
        for (held, ends) in [(true, false), (true, false), (true, false), (false, false), (true, true), (false, true)] {
            if held, !ends, cameBack { continue }
            WebEndedViews.endCall = ends ? call : "_noSuchCallOfWebKit"
            let hang = "addEventListener('keydown',()=>{const e=Date.now()+1000;while(Date.now()<e);})"
            let r = try await rig("<!doctype html><title>input</title><body><script>var LOG=[];\(hang)</script>")
            let keys = r.useTheRealMonitor(self), weak = WebWeak(r.view)
            var view = held ? r.view : nil
            var closed: ContinuousClock.Instant?
            r.during = {
                guard closed == nil, r.input.guards.keyIsOut else { return }
                closed = ContinuousClock.now
                r.blocks.close("a")
            }
            let result = await r.input.press(.enter)
            XCTAssertEqual(result, .gone)
            let start = try XCTUnwrap(closed)
            XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500), "at once")
            if held, !ends { XCTAssertLessThan(r.removed, r.added, "the key can still come back") }
            let lifted = await until { r.added == r.removed }
            XCTAssertTrue(lifted)
            if held, !ends {
                if keys.dropped == [36] { cameBack = true } else {
                    print("the key did not come back: \(ContinuousClock.now - start) after the close, dropped \(keys.dropped)")
                }
            }
            await settle()
            if ends { XCTAssertEqual(keys.dropped, [], "held \(held)") }
            XCTAssertEqual(keys.leaked, [], "held \(held), ends \(ends)")
            XCTAssertEqual(r.recorder.saw, [])
            XCTAssertTrue(view == nil || view?.nextResponder == nil)
            view = nil
            let freed = await until { weak.object == nil }
            XCTAssertTrue(freed, "held \(held)")
        }
        XCTAssertTrue(cameBack, "the key that comes back was never seen")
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
        XCTAssertEqual(r.added - r.removed, 1, "the key can still come back")
        let lifted = await until { r.added == r.removed }
        XCTAssertTrue(lifted)
        r.assertClean()
    }

    /// #2839: the click waits for the page, and the wait ends with the block, its page and its document.
    func testTheWaitForAClickEndsWithTheBlockAndThePage() async throws {
        let ends: [(String, WebInputResult, @MainActor (InputRig, WebBlockView) -> Void)] = [
            ("closed", .gone, { r, _ in r.blocks.close("a") }),
            ("crashed", .gone, { _, view in view.guardian.webViewWebContentProcessDidTerminate(view) }),
            ("another document", .done, { r, _ in r.input.documentChanged() })]
        for (name, wanted, end) in ends {
            let r = try await rig("<!doctype html><title>input</title><button id=b>b</button><script>var LOG=[];onmousedown=()=>{const e=Date.now()+1500;while(Date.now()<e);}</script>")
            let view = try XCTUnwrap(r.view), point = await center(r, "b")
            var wasPressed = false, ended: ContinuousClock.Instant?
            r.during = {
                if r.input.pressed { wasPressed = true; return }
                guard wasPressed, ended == nil else { return }
                ended = .now
                end(r, view)
            }
            let result = await r.input.click(at: point)
            XCTAssertEqual(result, wanted, name)
            let start = try XCTUnwrap(ended, name)
            XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500), name)
        }
    }

    func testAnActionThatCannotStartSendsNothing() async throws {
        let r = try await rig()
        r.view?.removeFromSuperview()
        let result = await r.input.press(.enter)
        XCTAssertEqual(result, .refused("the page is in no window"))
        XCTAssertEqual(r.added, 0)
    }
}

/// What the person drags over the page.
@MainActor final class WebDrag: NSObject, @preconcurrency NSDraggingInfo {
    let draggingPasteboard: NSPasteboard, draggingLocation: NSPoint
    init(_ board: NSPasteboard, at point: NSPoint) { (draggingPasteboard, draggingLocation) = (board, point) }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

/// Passes everything to the guard and writes down what it answered.
@MainActor final class LinkSpy: NSObject, WKNavigationDelegate {
    let real: WebBlockGuard
    private(set) var answers: [String] = []
    /// What WebKit told the delegate and when, for the message of a red row (#2988).
    private(set) var events: [String] = []
    private let start = ContinuousClock.now
    var answered: ((WKWebView, String) -> Void)?, asked: ((WKNavigationAction) -> Void)?
    init(_ real: WebBlockGuard) { self.real = real }
    private func note(_ what: String, _ view: WKWebView) {
        let ms = (ContinuousClock.now - start) / .milliseconds(1)
        events.append("\(Int(ms)) ms \(what) at \(view.url?.path() ?? "-")")
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let kind = switch action.navigationType {
        case .linkActivated: "link"
        case .other: "load"
        case .backForward: "back"
        case .reload: "reload"
        default: "form"
        }
        asked?(action)
        let n = answers.count
        answers.append("")
        real.webView(webView, decidePolicyFor: action) { policy in
            self.answers[n] = "\(kind) \(action.request.url?.host() ?? "")\(action.request.url?.path() ?? "") \(policy == .allow ? "allow" : "cancel")"
            self.note(self.answers[n], webView)
            decisionHandler(policy)
        }
        answered?(webView, answers[n])
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { note("start", webView); real.webView(webView, didStartProvisionalNavigation: navigation) }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { note("commit", webView); real.webView(webView, didCommit: navigation) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { note("finish", webView); real.webView(webView, didFinish: navigation) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { note("fail \((error as NSError).code)", webView); real.webView(webView, didFail: navigation, withError: error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        note("fail before commit \((error as NSError).code)", webView)
        real.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        real.webView(webView, decidePolicyFor: response, decisionHandler: decisionHandler)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { note("process ended", webView); real.webViewWebContentProcessDidTerminate(webView) }
}

extension WebInputTestCase {
    /// The mouse events the window sees, with their target and time.
    static let linkLog = "var LOG=[];for(const t of ['mousedown','mouseup','click'])addEventListener(t,e=>LOG.push(t+'@'+(e.target.id||e.target.nodeName)+' '+Math.round(performance.now())),true)"

    /// `extra` answers first; nil leaves the request to the site.
    func linkRig(_ body: String, at path: String = "/page", extra: @escaping @Sendable (WebTestServer.Request) -> WebTestServer.Reply? = { _ in nil }) async throws -> (InputRig, LinkSpy) {
        let site = WebTestSite(), proxy = try server { q, done in if let own = extra(q) { done(own) } else { site.answer(q, done) } }, b = blocks(proxy.proxy)
        site.page("/page", "<!doctype html><title>links</title><style>a,button{display:block;width:300px;height:40px}</style><body>\(body)<script>\(Self.linkLog)</script>")
        site.page("/two", "<title>two</title>")
        let opened = await b.open("a", Self.internet + path)
        XCTAssertEqual(opened, .loaded)
        let rig = try InputRig(blocks: b, site: site, server: proxy), view = try XCTUnwrap(rig.view), spy = LinkSpy(view.guardian)
        view.navigationDelegate = spy
        addTeardownBlock { @MainActor in b.closeAll(); _ = spy }
        return (rig, spy)
    }
}

/// #2820: what a click may lead to. Two made-up hosts, both answered by the test proxy; no real link is ever tried.
@MainActor final class WebInputPageTests: WebInputTestCase {
    private nonisolated static let other = "http://other.example.test"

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

    func testAClickedLinkToANewWindowIsLoadedInThisBlock() async throws {
        for host in [Self.other, Self.internet] {
            let (r, spy) = try await linkRig("<a id=l target=_blank href='\(host)/two'>two</a>")
            assertDone(await r.input.click(at: await center(r, "l")))
            let two = await titled(r.blocks, "a", "two"), name = try XCTUnwrap(URL(string: host)?.host())
            XCTAssertTrue(two)
            XCTAssertEqual(spy.answers, ["link \(name)/two cancel", "load \(name)/two allow"])
            XCTAssertEqual(r.server.saw("/two"), 1)
            XCTAssertEqual(r.blocks.state(of: "a")?.address, host)
        }
    }

    /// The windows that open are in WebWindowTests.
    func testEveryOtherNewWindowIsRefusedBeforeMacOSIsAsked() async throws {
        let (r, spy) = try await linkRig("<form target=_blank method=post action='\(Self.other)/two'><button id=l>go</button></form>")
        assertDone(await r.input.click(at: await center(r, "l")))
        await settle()
        XCTAssertEqual(spy.answers, ["form other.example.test/two cancel"])
        XCTAssertEqual(r.server.saw("/two"), 0)
        XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.internet)
    }

    /// Every GET of the page to another host is loaded by the app; the body of a POST is not handed to us, so that one goes.
    func testAScriptAndAFormToAnotherHost() async throws {
        let other = "other.example.test/two"
        for (name, body, answers, back) in [
            ("script", "<button id=l onclick=\"location.href='\(Self.other)/two'\">go</button>", ["load \(other) cancel", "load \(other) allow"], 1),
            ("replace", "<button id=l onclick=\"location.replace('\(Self.other)/two')\">go</button>", ["load \(other) cancel", "load \(other) allow"], 1),
            ("get", "<form action='\(Self.other)/two'><button id=l>go</button></form>", ["form \(other) cancel", "load \(other) allow"], 1),
            ("post", "<form method=post action='\(Self.other)/two'><button id=l>go</button></form>", ["form \(other) allow"], 1),
        ] {
            let (r, spy) = try await linkRig(body)
            assertDone(await r.input.click(at: await center(r, "l")), name)
            let two = await titled(r.blocks, "a", "two")
            XCTAssertTrue(two, name)
            XCTAssertEqual(spy.answers, answers, name)
            XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.other, name)
            XCTAssertTrue(r.blocks.state(of: "a")?.blockedHost == nil, name)
            XCTAssertEqual(r.view?.backForwardList.backList.count, back, name)
        }
    }

    func testBackForwardAndReloadAreLeftAlone() async throws {
        let (r, spy) = try await linkRig("<a id=l href='\(Self.other)/two'>two</a>")
        assertDone(await r.input.click(at: await center(r, "l")))
        // #2988: red once in CI, the page stood still for over 10 s after the step back, and nothing said why.
        func what(_ step: String) -> String {
            "\(step): state \(String(describing: r.blocks.state(of: "a"))), loading \(r.view?.isLoading == true), asked for /page \(r.server.saw("/page")) "
                + "and /two \(r.server.saw("/two")) times, \(late); \(spy.events.joined(separator: "; "))"
        }
        var there = await titled(r.blocks, "a", "two")
        XCTAssertTrue(there, what("link"))
        let count = spy.answers.count
        r.view?.goBack()
        there = await titled(r.blocks, "a", "links")
        XCTAssertTrue(there, what("back"))
        r.view?.goForward()
        there = await titled(r.blocks, "a", "two")
        XCTAssertTrue(there, what("forward"))
        _ = await js(r.view, "(location.reload(),1)")
        let all = await until { spy.answers.count >= count + 3 }
        XCTAssertTrue(all, what("reload"))
        await settle()
        XCTAssertEqual(Array(spy.answers.dropFirst(count)),
                       ["back page.example.test/page allow", "back other.example.test/two allow", "reload other.example.test/two allow"])
        XCTAssertEqual(r.view?.backForwardList.backList.count, 1)
    }

    /// The pane's reload repeats the app's own request, with the app's mark, a page's reload does not (macOS 27.2.1). The
    /// redirect of either is the page's.
    func testAPagesReloadThatIsSentToAnotherHost() async throws {
        for who in ["page", "pane"] {
            let turn = Turn()
            let (r, spy) = try await linkRig("x") { q in
                guard q.path == "/flip" else { return nil }
                return turn.next() == 1 ? .init(type: "text/html", body: "<title>flip</title>") : .init(status: "302 Found", headers: ["Location: \(Self.other)/two"])
            }
            let opened = await r.blocks.open("a", Self.internet + "/flip"), count = spy.answers.count
            XCTAssertEqual(opened, .loaded)
            if who == "page" { _ = await js(r.view, "(location.reload(),1)") } else { _ = await r.view?.guardian.block?.reload() }
            let two = await titled(r.blocks, "a", "two")
            // #2980: red once in CI, and nothing said whether the page was late or never came.
            XCTAssertTrue(two, "\(who): state \(String(describing: r.blocks.state(of: "a"))), loading \(r.view?.isLoading == true), asked for /two \(r.server.saw("/two")) times")
            XCTAssertEqual(Array(spy.answers.dropFirst(count)),
                           ["reload page.example.test/flip allow", "reload other.example.test/two cancel", "load other.example.test/two allow"], who)
        }
    }

    /// A step is allowed wherever it leads: loaded anew by the app it would take the pages ahead away. The pages in between push
    /// the first one out of WebKit's cache, else nobody asks the server again.
    func testAStepBackThatIsSentToAnotherHost() async throws {
        let turn = Turn()
        let (r, spy) = try await linkRig("x") { q in
            guard q.path == "/flip" else { return nil }
            return turn.next() == 1 ? .init(type: "text/html", body: "<title>flip</title>") : .init(status: "302 Found", headers: ["Location: http://third.example.test/two"])
        }
        for url in [Self.internet + "/flip"] + (1...5).map({ "\(Self.other)/two?\($0)" }) {
            let opened = await r.blocks.open("a", url)
            XCTAssertEqual(opened, .loaded, url)
        }
        let view = try XCTUnwrap(r.view), count = spy.answers.count
        view.go(to: try XCTUnwrap(view.backForwardList.backList.first { $0.url.path() == "/flip" }))
        let there = await until { r.blocks.state(of: "a")?.address == "http://third.example.test" }
        XCTAssertTrue(there, "\(spy.answers.dropFirst(count)), /flip \(r.server.saw("/flip")) times")
        XCTAssertEqual(Array(spy.answers.dropFirst(count)), ["back page.example.test/flip allow", "back third.example.test/two allow"])
        XCTAssertEqual(view.backForwardList.forwardList.count, 5)
    }
    private final class Turn: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func next() -> Int { lock.withLock { n += 1; return n } }
    }

    /// The app's load of one host hangs and the page, still there, moves to a third: that is no redirect of the app's load.
    func testAPageThatMovesDuringALoadOfTheApp() async throws {
        let (r, spy) = try await linkRig("<a id=l href='\(Self.other)/never'>two</a>")
        assertDone(await r.input.click(at: await center(r, "l")))
        let asked = await until { r.server.saw("/never") == 1 }
        XCTAssertTrue(asked)
        _ = await js(r.view, "(location.href='http://third.example.test/two',1)")
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        XCTAssertEqual(spy.answers, ["link other.example.test/never cancel", "load other.example.test/never allow",
                                     "load third.example.test/two cancel", "load third.example.test/two allow"])
        XCTAssertEqual(r.blocks.state(of: "a")?.address, "http://third.example.test")
    }

    /// The address is the page on screen or empty, never the page the app only asks for. The commit is told by the
    /// delegate call WebKit makes, in the moment before the app's load starts, which no page can hit on purpose.
    func testTheAddressWhileTheReplyToAClickedLinkIsHeldBack() async throws {
        let (r, spy) = try await linkRig("<a id=l href='\(Self.other)/hold?k=1'>two</a>")
        var early: String?
        spy.answered = { view, answer in
            guard answer.hasPrefix("link") else { return }
            r.view?.guardian.webView(view, didCommit: nil)
            early = r.blocks.state(of: "a")?.address
            // A move within the page does not end the app's load.
            guard let page = URL(string: Self.internet + "/page#x") else { return }
            r.view?.guardian.block?.pageMoves(to: page)
            r.view?.guardian.webView(view, didCommit: nil)
            early? += r.blocks.state(of: "a")?.address ?? "none"
        }
        XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.internet)
        assertDone(await r.input.click(at: await center(r, "l")))
        let waits = await until { r.server.saw("/hold") == 1 }
        XCTAssertTrue(waits)
        XCTAssertEqual(early, "")
        XCTAssertNotEqual(r.blocks.state(of: "a")?.address, Self.other, "nothing of it is shown yet")
        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: r.server.url("/release?k=1&u=\(Self.other)/two"))))
        let there = await titled(r.blocks, "a", "two")
        XCTAssertTrue(there)
        XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.other)
    }

    /// The app's load asked for its page. On a slow Mac it starts after the page's early move and ends that one, so then the
    /// old page stays; a move after `late` ms must happen.
    private func appsLoadWon(_ r: InputRig, _ wait: Int) -> Bool { wait < Self.late && r.server.saw("/never") == 1 }
    private static let late = 1000

    /// What happened to the click, the page's move and the app's load, for a move that did not come. A second load of the
    /// page starts its log again: read it with the number of /page requests.
    private func whatHappened(_ r: InputRig, _ spy: LinkSpy) async -> String {
        let page = await js(r.view, "[LOG.join(),location.href,'scrollY '+scrollY,JSON.stringify(l.getBoundingClientRect()),'now '+Math.round(performance.now())].join(' | ')")
        return "page: \(page); state: \(String(describing: r.blocks.state(of: "a"))); url: \(r.view?.url?.absoluteString ?? "none"); asked: \(r.server.requests.map(\.path)); loading: \(r.view?.isLoading == true); guard: \(spy.answers)"
    }

    /// The same with a real move of the old page, at different moments after the click.
    func testTheAddressWhenTheOldPageMovesDuringTheAppsLoad() async throws {
        for wait in [5, 30, Self.late] {
            let (r, spy) = try await linkRig("<a id=l href='\(Self.other)/never'>go</a><script>l.onclick=()=>{LOG.push('onclick');setTimeout(()=>{LOG.push('move');location.href='/two?same'},\(wait))}</script>")
            assertDone(await r.input.click(at: await center(r, "l")))
            var seen: Set<String> = []
            let moved = await until(.seconds(wait < Self.late ? 3 : 15)) {
                seen.insert(r.blocks.state(of: "a")?.address ?? "none")
                return r.blocks.state(of: "a")?.title == "two"
            }
            if !moved, !appsLoadWon(r, wait) { XCTFail("\(wait) \(await whatHappened(r, spy))") }
            XCTAssertFalse(seen.contains(Self.other), "\(wait) \(seen)")
            XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.internet, "\(wait)")
        }
    }

    /// A frame that clicks its own link, with nobody near it, moves nothing; a clicked link still loads here. Not a row: a
    /// frame of the page's own host with target=_top may move the page, as in every browser.
    func testAFrameThatClicksItsOwnLinkMovesNothing() async throws {
        for (target, host) in [("_blank", Self.other), ("_top", Self.other), ("_blank", Self.internet)] {
            let (r, _) = try await linkRig("<a id=l target=_blank href='\(Self.other)/two'>two</a><div id=d></div>") { q in
                q.path != "/frame" ? nil : .init(type: "text/html", body: """
                    <a id=k target=\(target) href='http://third.example.test/third'>x</a>
                    <script>setTimeout(()=>{k.click();fetch('/clicked')},300)</script>
                    """)
            }
            _ = await js(r.view, "(d.innerHTML=\"<iframe src='\(host)/frame'></iframe>\",1)")
            let clicked = await until { r.server.saw("/clicked") + r.server.saw("/third") > 0 }
            XCTAssertTrue(clicked, "\(target) \(host)")
            await settle()
            XCTAssertEqual(r.server.saw("/third"), 0, "\(target) \(host)")
            XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.internet, "\(target) \(host)")
            XCTAssertEqual(r.blocks.state(of: "a")?.title, "links", "\(target) \(host)")
            guard r.server.saw("/third") == 0 else { continue }
            assertDone(await r.input.click(at: await center(r, "l")), "\(target) \(host)")
            let two = await titled(r.blocks, "a", "two")
            XCTAssertTrue(two, "\(target) \(host)")
            XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.other, "\(target) \(host)")
        }
    }

    /// The old page loads its own address again during the app's load: a real load, but for a move to a fragment.
    /// The app opens /page#a itself: when a script sets the fragment of an http page that is not on this Mac, WebKit loads the
    /// page once more (macOS 27.2, a plain web view too), and the count below would be wrong.
    func testTheAddressWhenTheOldPageLoadsItselfAgainDuringTheAppsLoad() async throws {
        let form = "<form id=f method=post action='/page#a'></form>"
        for (name, move, extra, loads) in [
            ("href", "location.href=location.href", "", true), ("replace", "location.replace(location.href)", "", true),
            ("reload", "location.reload()", "", true), ("reload #a", "location.reload()", "", true),
            ("href #a to #a", "location.href=location.href", "", false), ("href #a to none", "location.href=location.pathname", "", true),
            ("post to #a", "f.submit()", form, true),
        ] {
            for wait in [5, 30, Self.late] {
                let (r, spy) = try await linkRig("""
                    <a id=l href='\(Self.other)/never'>go</a>\(extra)
                    <script>l.onclick=()=>{LOG.push('onclick');setTimeout(()=>{LOG.push('move');\(move);\(loads ? "" : "fetch('/moved')")},\(wait))}</script>
                    """, at: name.contains("#a") ? "/page#a" : "/page")
                XCTAssertEqual(r.server.saw("/page"), 1, "\(name) \(wait)")
                assertDone(await r.input.click(at: await center(r, "l")), "\(name) \(wait)")
                var seen: Set<String> = []
                let moved = await until(.seconds(wait < Self.late ? 3 : 15)) {
                    seen.insert(r.blocks.state(of: "a")?.address ?? "none")
                    return loads ? r.server.saw("/page") == 2 && r.view?.isLoading == false : r.server.saw("/moved") == 1
                }
                if !moved, !appsLoadWon(r, wait) { XCTFail("\(name) \(wait) \(await whatHappened(r, spy))") }
                let own = await until(.seconds(5)) {
                    seen.insert(r.blocks.state(of: "a")?.address ?? "none")
                    return r.blocks.state(of: "a")?.address == Self.internet
                }
                XCTAssertTrue(own, "\(name) \(wait) \(seen)")
                XCTAssertFalse(seen.contains(Self.other), "\(name) \(wait) \(seen)")
            }
        }
    }

    /// The page loads itself anew after the app's load was asked for and before it starts: nobody waits for the app's load
    /// any more, at once. What starts next ends the wait too (#2854), so no page can show this. The page's move is one WebKit
    /// told of before, a real reload and a real form, handed to the guard again in that moment.
    func testAPageThatLoadsItselfAnewEndsTheWaitForTheAppsLoadAtOnce() async throws {
        for (name, script) in [("no fragment", nil), ("reload #a", "location.reload()"), ("post to #a", "f.submit()")] as [(String, String?)] {
            let (r, spy) = try await linkRig("<a id=l href='\(Self.other)/never'>go</a><form id=f method=post action='/page#a'></form>", at: "/page#a")
            let block = try XCTUnwrap(r.view?.guardian.block), page = try XCTUnwrap(URL(string: Self.internet + "/page"))
            var own: WKNavigationAction?
            if let script {
                spy.asked = { own = $0 }
                _ = await js(r.view, "(\(script),1)")
                let again = await until { r.server.saw("/page") == 2 && r.view?.isLoading == false }
                XCTAssertTrue(again, name)
                spy.asked = nil
                XCTAssertEqual(own?.request.url?.fragment, "a", name)
                XCTAssertEqual(own?.navigationType == .reload, name == "reload #a", name)
                XCTAssertEqual(own?.request.httpMethod, name == "reload #a" ? "GET" : "POST", name)
            }
            var asks: [Bool] = []
            spy.answered = { view, answer in
                guard answer.hasPrefix("link") else { return }
                asks.append(block.isAsking)
                if let own { r.view?.guardian.webView(view, decidePolicyFor: own) { _ in } } else { block.pageMoves(to: page) }
                asks.append(block.isAsking)
            }
            assertDone(await r.input.click(at: await center(r, "l")), name)
            let clicked = await until { asks.count == 2 }
            XCTAssertTrue(clicked, name)
            XCTAssertEqual(asks, [true, false], name)
        }
    }

    /// Two hosts that redirect to each other: one load of the app, so WebKit's own limit ends it.
    func testTwoHostsThatRedirectToEachOtherEndAsInAPlainWebView() async throws {
        let home = Self.internet
        let loop: @Sendable (WebTestServer.Request) -> WebTestServer.Reply? = { q in
            q.path != "/loop" ? nil : .init(status: "302 Found", headers: ["Location: \(q.host.hasPrefix("other") ? home : Self.other)/loop"])
        }
        let site = WebTestSite(), net = try server { q, done in if let own = loop(q) { done(own) } else { site.answer(q, done) } }
        site.page("/page", "<title>page</title>")
        let plain = UnprotectedPage(proxy: net.proxy)
        plain.load(Self.internet + "/page")
        let up = await until { plain.view.title == "page" }
        XCTAssertTrue(up)
        _ = await js(plain.view, "(location.href='\(Self.other)/loop',1)")
        let over = await until { net.saw("/loop") > 1 && !plain.view.isLoading }
        XCTAssertTrue(over)
        plain.end()

        let (r, spy) = try await linkRig("<a id=l href='\(Self.other)/loop'>two</a>", extra: loop)
        assertDone(await r.input.click(at: await center(r, "l")))
        let ended = await until { r.server.saw("/loop") > 1 && r.view?.isLoading == false }
        XCTAssertTrue(ended)
        await settle()
        XCTAssertEqual(r.server.saw("/loop"), net.saw("/loop"), "21 requests on macOS 27.2")
        XCTAssertEqual(spy.answers.filter { $0.hasSuffix("cancel") }, ["link other.example.test/loop cancel"])
        XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.internet)
    }

    /// A click to another site carries the Lax cookie and not the Strict one, though the app loads the request.
    func testAClickToAnotherSiteCarriesTheLaxCookieOnly() async throws {
        let bank = "http://bank.example.org"   // page and other.example.test are one site
        for body in ["<a id=l href='\(bank)/to'>to</a>", "<button id=l onclick=\"location.href='\(bank)/to'\">to</button>"] {
            let (r, _) = try await linkRig(body) { q in
                switch q.path {
                case "/set": .init(type: "text/html", body: "<title>set</title>", headers: ["Set-Cookie: strict=1; SameSite=Strict; Path=/", "Set-Cookie: lax=1; SameSite=Lax; Path=/"])
                case "/to": .init(type: "text/html", body: "<title>to</title>")
                default: nil
                }
            }
            let set = await r.blocks.open("a", bank + "/set"), typed = await r.blocks.open("a", bank + "/to")
            XCTAssertEqual([set, typed], [.loaded, .loaded])
            let cookies = { r.server.requests.last { $0.path == "/to" }?.head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("cookie:") } ?? "none" }
            XCTAssertTrue(cookies().contains("strict=1") && cookies().contains("lax=1"), "the control: \(cookies())")
            let back = await r.blocks.open("a", Self.internet + "/page")
            XCTAssertEqual(back, .loaded)
            assertDone(await r.input.click(at: await center(r, "l")))
            let to = await until { r.server.saw("/to") == 2 }
            XCTAssertTrue(to)
            XCTAssertTrue(cookies().contains("lax=1") && !cookies().contains("strict=1"), "\(body) \(cookies())")
        }
    }

    /// A link clicked before the first load ended: the block's answer follows the load the app made of it.
    func testAFirstLoadThatEndsInAClickedLinkIsLoaded() async throws {
        for move in ["l.click()", "location.href=l.href", "location.href='/two'"] {
            let site = WebTestSite(), proxy = try server(site), b = blocks(proxy.proxy)
            site.page("/page", "<a id=l href='\(Self.other)/two'>two</a><script>\(move)</script><img src=/never>")
            site.page("/two", "<title>two</title>")
            let opened = await b.open("a", Self.internet + "/page")
            XCTAssertEqual(opened, .loaded, move)
            let there = await titled(b, "a", "two")
            XCTAssertTrue(there, move)
            XCTAssertEqual(b.state(of: "a")?.address, move.contains("'/two'") ? Self.internet : Self.other, move)
            b.closeAll()
        }
    }
}
