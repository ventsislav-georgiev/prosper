import AppKit
import WebKit
import XCTest
import ProsperBlockCore
@testable import ProsperWebBlock

/// #3689: a window that hangs in a process of its own, a move of its page that is refused, and whom WebKit names for a move that a window asked for.
/// Every name is made up and leads to the row's own server.
@MainActor final class WebWindowProcessTests: WebInputTestCase {
    private nonisolated static let there = "http://www.login.test", third = "http://www.third.test"
    private static let shared = "W=window.open('\(there)/login?c=in','w')", own = "window.open('\(there)/login?c=in','_blank','noopener')"

    override func setUp() async throws {
        try await super.setUp()
        WebWindow.isOn = true
        let wait = WebClosedWindows.wait
        addTeardownBlock { @MainActor in
            WebWindow.isOn = false
            WebClosedWindows.wait = wait
        }
    }

    // MARK: the rig

    private nonisolated static func page(_ q: WebTestServer.Request) -> WebTestServer.Reply? {
        guard ["/login", "/away"].contains(q.path) else { return nil }
        let cookie = q.query("c")
        return .init(type: "text/html", body: "<!doctype html><title>\(q.path)</title>", headers: cookie.isEmpty ? [] : ["Set-Cookie: \(cookie)=1; Path=/"])
    }
    /// A page named `main` whose button opens a window, and that window with its page. `signsIn`: the person pressed in it at another site.
    private func pair(_ script: String = shared, signsIn: Bool = false, _ note: String = "", line: UInt = #line) async throws
        -> (r: InputRig, spy: LinkSpy, block: WebBlock, window: WebBlock) {
        let (r, spy) = try await linkRig("<button id=l onclick=\"\(script)\">go</button><script>var W=null;window.name='main';document.cookie='mine=1; Path=/'</script>") { Self.page($0) }
        let block = try XCTUnwrap(r.view?.guardian.block, note, line: line)
        assertDone(await r.input.click(at: await center(r, "l")), note, line: line)
        let isMade = await until { block.window != nil }
        XCTAssertTrue(isMade, "\(note): \(block.refusedWindow ?? "no window")", line: line)
        let window = try XCTUnwrap(block.window, note, line: line)
        r.box.addSubview(window.view, positioned: .below, relativeTo: r.view)
        window.view.input.guards.add = { _ in NSObject() }
        window.view.input.guards.remove = { _ in }
        window.view.input.buttons = { 0 }
        let isThere = await until { window.view.title == "/login" && !window.view.isLoading }
        XCTAssertTrue(isThere, note, line: line)
        if signsIn {
            window.view.input.noted(try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                     windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            XCTAssertTrue(window.visits?.isUsed == true, note, line: line)
        }
        return (r, spy, block, window)
    }

    /// The pid is asked with a key of WebKit's own; signal 0 only asks whether the process is there. 0: there is none.
    private func process(_ view: NSView?) -> pid_t { autoreleasepool { view?.value(forKey: "_webProcessIdentifier") as? pid_t ?? 0 } }
    private func isGone(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }
    /// Runs `first`, and in a turn of its own, as a page closes only between two, says so to the server and loops. Back once the server heard it.
    private func hangs(_ r: InputRig, _ view: NSView?, _ first: String = "", at path: String = "/hung", line: UInt = #line) async {
        _ = await js(view, "(setTimeout(()=>{\(first);setTimeout(()=>{const x=new XMLHttpRequest;x.open('GET','\(path)',false);x.send();for(;;);},0)},0),1)")
        let isHung = await until { r.server.saw(path) == 1 }
        XCTAssertTrue(isHung, path, line: line)
    }
    private func isOver(_ view: WKWebView) async -> Bool { await until { !WebClosedWindows.all.contains { $0 === view } } }
    private func cookies(_ block: WebBlock) async -> Set<String> { Set(await block.view.configuration.websiteDataStore.httpCookieStore.allCookies().map(\.name)) }

    // MARK: a process of its own

    func testAWindowThatHangsInAProcessOfItsOwnIsEndedAndItsPageGoesOn() async throws {
        let ends: [(String, goesOn: Bool, @MainActor (InputRig, WebBlock) async -> Void)] = [
            ("closed by Prosper", true, { _, block in block.closesWindow() }),
            ("closed by its page", true, { _, _ in }),
            ("its page is at another host", true, { r, _ in _ = await self.js(r.view, "(location.href='\(Self.third)/away',1)") }),
            ("its page is closed", false, { r, _ in r.blocks.close("a") }),
            ("closed, and its page right after", false, { r, block in block.closesWindow(); r.blocks.close("a") }),
            ("its page crashed", false, { _, block in _ = WebEndedViews.endProcess(of: block.view) }),
            ("its page hung", false, { _, block in _ = await block.renews() }),
        ]
        for signsIn in [false, true] {
            for (way, goesOn, end) in ends {
                let note = "\(way), signed in \(signsIn)", (r, _, block, window) = try await pair(Self.own, signsIn: signsIn, note)
                let pid = process(window.view), openers = process(block.view)
                XCTAssertTrue(pid > 0 && openers > 0 && pid != openers, "\(note): \(pid) \(openers)")
                _ = await js(r.view, "(window.MARK=1)")
                await hangs(r, window.view, way == "closed by its page" ? "window.close()" : "")
                await end(r, block)
                let isClosed = await until { block.window == nil }, isEnded = await until { self.isGone(pid) }, isLetGo = await isOver(window.view)
                XCTAssertTrue(isClosed && isEnded && isLetGo, "\(note): closed \(isClosed), ended \(isEnded), let go \(isLetGo)")
                guard goesOn else { continue }
                if way == "its page is at another host" {
                    let isThere = await titled(r.blocks, "a", "/away")
                    XCTAssertTrue(isThere, note)
                } else {
                    XCTAssertEqual(process(block.view), openers, note)
                    await has(r, "window.MARK", "1", note)
                }
                XCTAssertFalse(block.crashed, note)
                let isRemoved = await until { block.visits?.clearing == nil }, left = await cookies(block)
                XCTAssertTrue(isRemoved, note)
                XCTAssertEqual(left, signsIn ? ["mine"] : ["mine", "in"], note)
            }
        }
    }

    /// Each in its own process. Who is at fault is not known until the page answers, or is over.
    func testBothHang() async throws {
        for signsIn in [false, true] {
            let (r, _, block, window) = try await pair(Self.own, signsIn: signsIn), pid = process(window.view), openers = process(block.view)
            await hangs(r, window.view)
            await hangs(r, block.view, at: "/hung2")
            if signsIn { block.sleeps = { _ in } }   // the page gets no time to answer
            WebClosedWindows.wait = {}
            block.closesWindow()
            if !signsIn {
                await settle()
                XCTAssertFalse(isGone(openers), "a page without a login to remove keeps what it has")
                XCTAssertFalse(block.crashed)
                r.blocks.close("a")
            }
            let areEnded = await until { self.isGone(pid) && self.isGone(openers) }, isLetGo = await isOver(window.view)
            XCTAssertTrue(areEnded && isLetGo, "signed in \(signsIn): window \(isGone(pid)), page \(isGone(openers))")
            XCTAssertFalse(block.crashed)
        }
    }

    /// One process: it was busy for longer than the limit, and answers then. The window first, as it was asked first.
    func testAProcessThatIsSharedIsNotEndedWhenItWasOnlyBusy() async throws {
        let (r, _, block, window) = try await pair(), pid = process(block.view), asked = WebBox(false)
        XCTAssertEqual(process(window.view), pid)
        _ = await js(r.view, "(window.MARK=1)")
        _ = await js(window.view, "(setTimeout(()=>{const x=new XMLHttpRequest;x.open('GET','/hold?k=1',false);x.send()},0),1)")
        let isBusy = await until { r.server.saw("/hold") == 1 }
        XCTAssertTrue(isBusy)
        WebClosedWindows.wait = { asked.value = true }
        block.closesWindow()
        let isLate = await until { asked.value }
        XCTAssertTrue(isLate)
        await settle()
        XCTAssertTrue(WebClosedWindows.all.contains { $0 === window.view }, "it still waits for an answer")
        var release = WebTestServer.Request()
        release.target = "/release?k=1&u=\(Self.there)/ok"
        r.site.answer(release) { _ in }
        let isLetGo = await isOver(window.view)
        XCTAssertTrue(isLetGo)
        await settle()
        XCTAssertEqual(process(block.view), pid)
        XCTAssertFalse(block.crashed)
        await has(r, "window.MARK+String(W.closed)", "1true")
    }

    /// A page that closed itself still answers, so nobody takes it for one that hangs.
    func testAWindowThatClosesItselfEndsNothingOfItsPage() async throws {
        let (r, _, block, window) = try await pair(), pid = process(block.view)
        _ = await js(r.view, "(window.MARK=1)")
        _ = await js(window.view, "(setTimeout(()=>window.close(),0),1)")
        let isClosed = await until { block.window == nil }, isLetGo = await isOver(window.view)
        XCTAssertTrue(isClosed && isLetGo)
        await settle()
        XCTAssertEqual(process(block.view), pid)
        XCTAssertFalse(block.crashed)
        await has(r, "window.MARK", "1")
    }

    // MARK: a move of its page that is refused

    /// What WebKit asks the guard, for what no made-up page can bring about at another host.
    private final class Asked: WKNavigationAction {
        /// Never let go of: WebKit did not make them, and would take them apart as if it had.
        nonisolated(unsafe) static var all: [Asked] = []
        nonisolated(unsafe) var frame: WKFrameInfo?, target: WKFrameInfo?, type = WKNavigationType.other, isDownload = false, asks = URLRequest(url: URL(fileURLWithPath: "/"))
        override var sourceFrame: WKFrameInfo { frame! }
        override var targetFrame: WKFrameInfo? { target }
        override var navigationType: WKNavigationType { type }
        override var shouldPerformDownload: Bool { isDownload }
        override var request: URLRequest { asks }
    }

    private func assertStays(_ r: InputRig, _ window: WebBlock, _ note: String, line: UInt = #line) async {
        XCTAssertTrue(r.view?.guardian.block?.window === window, "\(note): the window closed", line: line)
        let answer = await js(window.view, "document.title+opener.closed")
        XCTAssertEqual(answer, "/loginfalse", note, line: line)
        XCTAssertEqual(r.view?.title, "links", note, line: line)
    }

    func testAMoveThatIsRefusedLeavesTheWindow() async throws {
        let (r, spy, block, window) = try await pair(signsIn: true), local = try server(), main = WebBox<WKFrameInfo?>(nil)
        spy.asked = { main.value = $0.targetFrame ?? main.value }
        for (address, host) in [(local.url("/away"), "127.0.0.1"), ("http://10.0.0.1/away", "10.0.0.1"), ("mailto:a@b.test", "mailto"), ("made-up-app://open", "open"),
                                ("data:text/html,x", "data")] {
            _ = await js(r.view, "(location.href='\(address)',1)")
            let isRefused = await until { block.blockedHost == host }
            XCTAssertTrue(isRefused, "\(address): \(block.blockedHost ?? "nothing")")
            await assertStays(r, window, address)
        }
        // A link to a file the page made, one to a file of its host, and a file of this Mac.
        _ = await js(r.view, "((a=>{a.href=URL.createObjectURL(new Blob(['x']));a.download='x';a.click()})(document.createElement('a')),1)")
        _ = await js(r.view, "(location.href='/file',1)")
        let isSent = await until { r.server.saw("/file") == 1 }
        XCTAssertTrue(isSent)
        _ = await js(r.view, "(location.href='file:///etc/hosts',1)")
        await settle()
        await assertStays(r, window, "files")

        let frame = try XCTUnwrap(main.value), away = URLRequest(url: try XCTUnwrap(URL(string: Self.third + "/away")))
        for way in ["a download", "a form again", "a new window"] {
            let action = Asked(), answer = WebBox<WKNavigationActionPolicy?>(nil)
            Asked.all.append(action)
            (action.frame, action.target, action.asks) = (frame, way == "a new window" ? nil : frame, away)
            (action.isDownload, action.type) = (way == "a download", way == "a form again" ? .formResubmitted : .other)
            block.view.guardian.webView(block.view, decidePolicyFor: action) { answer.value = $0 }
            XCTAssertEqual(answer.value, .cancel, way)
            await assertStays(r, window, way)
        }
        XCTAssertEqual(r.server.saw("/away") + local.requests.count, 0)
        let have = await cookies(block)
        XCTAssertEqual(have, ["mine", "in"])

        // And one that happens.
        _ = await js(r.view, "(location.href='\(Self.third)/away',1)")
        let isThere = await titled(r.blocks, "a", "/away")
        XCTAssertTrue(isThere)
        XCTAssertTrue(block.window == nil && window.view.guardian.block == nil)
        let sent = r.server.requests.last { $0.path == "/away" }?.head ?? "none", left = await cookies(block)
        XCTAssertFalse(sent.contains("in=1"), sent)
        XCTAssertEqual(left, ["mine"])
    }

    /// Two refusals for the login of another sign-in, in the page itself (#3675, #3629).
    func testAMoveThatIsRefusedForALoginLeavesTheWindow() async throws {
        func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }
        let service = "http://acme.okta-emea.com", ask = service + "/authorize?response_type=code&client_id=a&redirect_uri=http%3A%2F%2Fapp.product.test%2Fcb"
        for way in ["unclean", "blind"] {
            let (r, _, block, window) = try await pair(signsIn: true, way), visits = try XCTUnwrap(block.visits), home = try url(Self.internet + "/page")
            if way == "unclean" {
                visits.clears = { _, _, _, _ in ["okta-emea.com"] }
                visits.goes(from: home, to: try url(service + "/in"), inHistory: false)
                let isNoted = WebBox(false)
                visits.lets { isNoted.value = true }
                let noted = await until { isNoted.value }
                XCTAssertTrue(noted)
                visits.personSignsIn()
                visits.ends()
                let isOver = await until { visits.clearing == nil }
                let there = try url(ask)
                XCTAssertTrue(isOver && visits.isBarred(there), way)
            } else {
                let company = try url(Self.third + "/company"), there = try url(ask)
                visits.personSignsIn()
                visits.goes(from: home, to: there, inHistory: false)
                visits.comes(there)
                visits.goes(from: there, to: company, inHistory: false)
                visits.comes(company)
                visits.goes(from: company, to: there, inHistory: false)
                XCTAssertTrue(visits.isBlind, way)
            }
            _ = await js(r.view, "(location.href='\(way == "blind" ? "http://www.other.test/away" : ask)',1)")
            let isRefused = await until { block.blockedHost == (way == "blind" ? "www.other.test" : "acme.okta-emea.com") }
            XCTAssertTrue(isRefused, "\(way): \(block.blockedHost ?? "nothing")")
            await assertStays(r, window, way)
            XCTAssertFalse(r.server.requests.contains { ["/away", "/authorize"].contains($0.path) }, way)
        }
    }

    // MARK: whom WebKit names

    /// Every way in which a window can move its page.
    private static let ways: [(String, (String) -> String)] = [
        ("href", { "opener.location.href='\($0)'" }),
        ("replace", { "opener.location.replace('\($0)')" }),
        ("link", { "(a=>{a.href='\($0)';a.target='main';document.body.append(a);a.click()})(document.createElement('a'))" }),
        ("form", { "(f=>{f.action='\($0)';f.target='main';document.body.append(f);f.submit()})(document.createElement('form'))" }),
        ("post", { "(f=>{f.action='\($0)';f.target='main';f.method='post';document.body.append(f);f.submit()})(document.createElement('form'))" }),
        ("open", { "window.open('\($0)','main')" }),
    ]
    private func source(_ action: WKNavigationAction, _ window: WebWeak) -> String {
        guard let frame = action.value(forKey: #keyPath(WKNavigationAction.sourceFrame)) as? WKFrameInfo else { return "NO FRAME" }
        guard let view = frame.webView else { return "view gone" }
        return view === window.object ? "view there" : "another view"
    }

    /// `WebBlock.lets` lets a move without a source frame go anywhere, so there must be one.
    func testAMoveThatAWindowAskedForNamesTheWindow() async throws {
        let (r, spy, block, window) = try await pair(), seen = WebBox<[String]>([]), weak = WebWeak(window.view)
        spy.asked = { seen.value.append("\($0.request.url?.path() ?? "") \(self.source($0, weak))") }
        for (way, script) in Self.ways {
            (seen.value, block.refusedWindow) = ([], nil)
            _ = await js(window.view, "(\(script(Self.third + "/away")),1)")
            let isRefused = await until { block.refusedWindow == "the window may not move its page to www.third.test" }
            XCTAssertTrue(isRefused, way)
            _ = await js(block.view, "(window.OLD=1)")   // the next page is called `two` as well
            _ = await js(window.view, "(\(script(Self.internet + "/two")),1)")
            let isAsked = await until { await self.js(block.view, "window.OLD+document.title+document.readyState") == "undefinedtwocomplete" && !block.view.isLoading }
            XCTAssertTrue(isAsked, way)
            print("SOURCE \(way): \(seen.value)")
            XCTAssertEqual(seen.value, ["/away view there", "/two view there"], way)
        }
        XCTAssertEqual(r.server.saw("/away"), 0)
        XCTAssertTrue(block.window === window)
    }

    /// The window moves its page and is over in the same script, in both orders.
    func testAMoveOfAWindowThatClosesInTheSameScriptNamesIt() async throws {
        for (way, script) in Self.ways {
            for closesFirst in [false, true] {
                let note = "\(way), closes first \(closesFirst)", seen = WebBox<[String]>([]), (r, spy, block, window) = try await pair(Self.shared, note), weak = WebWeak(window.view)
                spy.asked = { seen.value.append(self.source($0, weak)) }
                let move = script(Self.third + "/away")
                _ = await js(window.view, "(setTimeout(()=>{\(closesFirst ? "window.close();\(move)" : "\(move);window.close()")},0),1)")
                let isClosed = await until { block.window == nil }, isLetGo = await isOver(window.view)
                XCTAssertTrue(isClosed && isLetGo, note)
                await settle()
                print("SOURCE \(note): \(seen.value.isEmpty ? ["never asked"] : seen.value)")
                XCTAssertFalse(seen.value.contains("NO FRAME"), note)
                XCTAssertEqual(r.server.saw("/away"), 0, note)
                XCTAssertEqual(block.view.title, "links", note)
            }
        }
    }
}
