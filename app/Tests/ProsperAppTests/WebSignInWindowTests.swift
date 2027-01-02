import AppKit
import WebKit
import XCTest
import ProsperBlockCore
@testable import ProsperWebBlock

/// #3261: the window a page opens to sign in. Every name is made up and leads to the row's own server; the opener and `there` are two sites.
@MainActor final class WebSignInWindowTests: WebInputTestCase {
    private nonisolated static let there = "http://www.login.test", third = "http://www.third.test"

    override func setUp() async throws {
        try await super.setUp()
        WebWindow.isOn = true
        addTeardownBlock { @MainActor in WebWindow.isOn = false }
    }

    /// A page of a window: it tells its opener that it is there, keeps what it is told, and has a link that wants a window. `c`: its cookie.
    private nonisolated static func page(_ q: WebTestServer.Request) -> WebTestServer.Reply? {
        guard ["/login", "/next", "/help", "/close", "/mail"].contains(q.path) else { return nil }
        let cookie = q.query("c")
        return .init(type: "text/html", body: """
            <!doctype html><title>\(q.path)</title><style>a,button{display:block;width:300px;height:40px}</style>
            <a id=l target=_blank href='/help'>help</a><button id=b onclick="window.GOT2=window.open('/two')">more</button>
            <script>var GOT=[];addEventListener('message',e=>GOT.push(e.data));opener?.postMessage('\(q.path)','*');\(q.path == "/close" ? "window.close()" : "")</script>
            """, headers: cookie.isEmpty ? [] : ["Set-Cookie: \(cookie)=1; Path=/"])
    }

    /// The opener. Its button runs `script`, and it keeps what its window tells it.
    private func opener(_ script: String, _ more: String = "") async throws -> InputRig {
        try await linkRig("\(more)<button id=l onclick=\"\(script)\">go</button><script>var W=null,HEARD=[];addEventListener('message',e=>HEARD.push(e.data))</script>") { Self.page($0) }.0
    }
    private func block(_ r: InputRig, line: UInt = #line) throws -> WebBlock { try XCTUnwrap(r.view?.guardian.block, line: line) }
    private func click(_ r: InputRig, _ note: String = "", line: UInt = #line) async {
        assertDone(await r.input.click(at: await center(r, "l")), note, line: line)
    }

    /// Presses the button and gives the window, beside its opener in a window of the row that is never ordered in.
    private func opens(_ r: InputRig, _ note: String = "", line: UInt = #line) async throws -> WebBlock {
        let block = try block(r, line: line)
        await click(r, note, line: line)
        let isMade = await until { block.window != nil }
        XCTAssertTrue(isMade, "\(note): \(block.refusedWindow ?? "no window")", line: line)
        let window = try XCTUnwrap(block.window, note, line: line)
        r.box.addSubview(window.view, positioned: .below, relativeTo: r.view)
        window.view.input.guards.add = { _ in NSObject() }
        window.view.input.guards.remove = { _ in }
        window.view.input.buttons = { 0 }
        return window
    }
    private func signIn(_ path: String = "/login", at host: String = there) -> String { "W=window.open('\(host)\(path)','w','width=500,height=600')" }

    private func arrives(_ window: WebBlock, _ title: String, _ note: String = "", line: UInt = #line) async {
        let isThere = await until { window.view.title == title && !window.view.isLoading }
        XCTAssertTrue(isThere, "\(note): \(title) did not come: \(window.view.title ?? "none")", line: line)
    }
    /// Both ways, with the page of the window that is there now.
    private func assertTalks(_ r: InputRig, _ window: WebBlock, _ word: String, line: UInt = #line) async {
        _ = await js(window.view, "opener?.postMessage('up \(word)','*')")
        await has(r, "HEARD.includes('up \(word)')", "true", word, line: line)
        _ = await js(r.view, "W?.postMessage('down \(word)','*')")
        let came = await until(.seconds(5)) { await self.js(window.view, "GOT.includes('down \(word)')") == "true" }
        XCTAssertTrue(came, "\(word): nothing came down", line: line)
        await has(r, "W?.closed", "false", word, line: line)
    }
    private func isGone(_ view: WebWeak) async -> Bool { await until { view.object == nil } }
    /// The opener's page is the one that was there, and it still gets what it asks for.
    private func assertLives(_ r: InputRig, _ note: String = "", line: UInt = #line) async throws {
        XCTAssertFalse(try block(r, line: line).crashed, note, line: line)
        let before = r.server.saw("/alive")
        _ = await js(r.view, "(fetch('/alive'),1)")
        let asks = await until { r.server.saw("/alive") > before }
        XCTAssertTrue(asks, "\(note): the opener gets nothing any more", line: line)
    }

    // MARK: the five ways a life goes wrong

    func testItIsClosedBeforeItsFirstPageCame() async throws {
        let r = try await opener(signIn("/never")), view: WebWeak
        do {
            let window = try await opens(r)
            view = WebWeak(window.view)
            let isAsked = await until { r.server.saw("/never") == 1 }
            XCTAssertTrue(isAsked)
            try block(r).closesWindow()
            XCTAssertTrue(window.view.superview == nil)
        }
        let gone = await isGone(view)
        XCTAssertTrue(gone)
        await has(r, "W.closed", "true")
        try await assertLives(r)
    }

    func testItEndsAtOnce() async throws {
        let r = try await opener(signIn("/close")), block = try block(r)
        await click(r)
        let isSeen = await until { await self.js(r.view, "HEARD.join()+' '+W?.closed") == "/close true" }
        let isOver = await until { block.window == nil }
        XCTAssertTrue(isSeen && isOver)
        try await assertLives(r)

        // Opener and window are one process: the opener crashes with it, once.
        _ = try await opens(r, "the second")
        let states = WebBox<[Bool]>([])
        block.turned = { states.value.append(block.crashed) }
        XCTAssertTrue(WebEndedViews.endProcess(of: try XCTUnwrap(block.window).view))
        let crashed = await until { block.crashed }
        XCTAssertTrue(crashed)
        XCTAssertTrue(block.window == nil)
        await settle()
        XCTAssertEqual(zip([false] + states.value, states.value).filter { !$0 && $1 }.count, 1, "one crash, told once: \(states.value)")
        let again = await r.blocks.open("a", Self.internet + "/page")
        XCTAssertEqual(again, .loaded)
    }

    /// Somebody still holds the view, and its page goes on: it loads nothing, and its end is not that of the process.
    func testAPageThatGoesOnEndsNothingOfTheOpener() async throws {
        let r = try await opener(signIn()), window = try await opens(r), answers = WebBox<[Bool]>([])
        await arrives(window, "/login")
        _ = await js(r.view, "(window.MARK=1)")
        try block(r).closesWindow()
        window.view.guardian.onClosedAnswer = { answers.value.append($1) }
        window.view.load(URLRequest(url: try XCTUnwrap(URL(string: Self.there + "/next"))))
        let isAsked = await until { !answers.value.isEmpty }
        XCTAssertTrue(isAsked)
        await settle()
        XCTAssertEqual(answers.value, [false])
        XCTAssertEqual(r.server.saw("/next"), 0)
        await has(r, "window.MARK", "1")
        try await assertLives(r)
    }

    func testAWindowThatHangsIsClosedAndTheOpenerRenews() async throws {
        let r = try await opener(signIn()), block = try block(r), view: WebWeak
        do {
            let window = try await opens(r)
            view = WebWeak(window.view)
            await arrives(window, "/login")
            _ = await js(window.view, "(setTimeout(()=>{for(;;);},0),1)")
            r.blocks.answerLimit = .milliseconds(300)
            block.closesWindow()
        }
        XCTAssertFalse(block.crashed)
        let again = await r.blocks.open("a", Self.internet + "/page")
        XCTAssertEqual(again, .loaded)
        XCTAssertTrue(r.blocks.blocks["a"] === block, "the opener went on in its view")
        let gone = await isGone(view)   // #3689: not before, or nothing could end a window that hangs beside it
        XCTAssertTrue(gone, "the page that hangs never says that it closed")
    }

    /// The same, when the app opens something in the opener while the window is there.
    func testTheOpenersOwnWayOutOfAHangClosesTheWindow() async throws {
        let r = try await opener(signIn()), block = try block(r), window = try await opens(r)
        await arrives(window, "/login")
        _ = await js(window.view, "(setTimeout(()=>{for(;;);},0),1)")
        r.blocks.answerLimit = .milliseconds(300)
        let again = await r.blocks.open("a", Self.internet + "/page")
        XCTAssertEqual(again, .loaded)
        XCTAssertTrue(block.window == nil)
        XCTAssertTrue(window.view.guardian.block == nil)
        XCTAssertFalse(block.crashed)
    }

    func testItGoesWithItsOpener() async throws {
        let ends: [(String, @MainActor (InputRig, WebBlock) async -> Void)] = [
            ("closed", { r, _ in r.blocks.close("a") }),
            ("crashed", { _, block in _ = WebEndedViews.endProcess(of: block.view) }),
            ("the proxy", { _, block in block.proxyDied() }),
            ("the port", { _, block in block.proxyDied(WebBlock.portEnded) }),
            ("another host", { r, _ in _ = await self.js(r.view, "(location.href='\(Self.third)/two',1)") }),
            ("opened anew", { r, _ in _ = await r.blocks.open("a", Self.third + "/two") }),
        ]
        for (note, end) in ends {
            let r = try await opener(signIn()), block = try block(r), view: WebWeak
            do {
                let window = try await opens(r, note)
                view = WebWeak(window.view)
                await arrives(window, "/login", note)
            }
            await end(r, block)
            let isOver = await until { block.window == nil }
            XCTAssertTrue(isOver, note)
            let gone = await isGone(view)
            XCTAssertTrue(gone, note)
        }
    }

    func testTheOpenerMovesWithinItsHostAndTheWindowStays() async throws {
        let r = try await opener(signIn()), window = try await opens(r)
        await arrives(window, "/login")
        _ = await js(r.view, "(location.href='/two',1)")
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        await settle()
        XCTAssertTrue(try block(r).window === window)
        XCTAssertFalse(window.view.guardian.block == nil)
    }

    /// The end of another view is not the window's, and what a window that is over still tells reaches nobody.
    func testNothingForeignEndsItAndItTellsTheOpenerNothing() async throws {
        let r = try await opener(signIn()), block = try block(r), window = try await opens(r), other = try await opener("0")
        await arrives(window, "/login")
        window.view.guardian.webViewDidClose(try XCTUnwrap(other.view))
        block.view.guardian.webViewDidClose(block.view)
        XCTAssertTrue(block.window === window)
        let documents = block.view.input.documents
        block.closesWindow()
        _ = try? await window.view.evaluateJavaScript("webkit.messageHandlers.news.postMessage('document'), 0", in: nil, contentWorld: WebPageNews.world)
        await settle()
        XCTAssertEqual(block.view.input.documents, documents)
    }

    // MARK: what it is made of

    func testItTalksWithItsOpenerAndHasAllTheOpenerHas() async throws {
        let r = try await opener(signIn()), block = try block(r), lines = WebConsole()
        block.console = { lines }
        lines.view = { [weak block] in block?.view }
        let scripts = block.view.configuration.userContentController.userScripts.count, documents = block.view.input.documents, turn = lines.turn
        let window = try await opens(r)
        await arrives(window, "/login")
        await has(r, "HEARD.join()", "/login")
        await assertTalks(r, window, "first")
        let (own, theirs) = (window.view.configuration, block.view.configuration)
        XCTAssertTrue(own.websiteDataStore === theirs.websiteDataStore)
        XCTAssertTrue(own.userContentController === theirs.userContentController)
        XCTAssertEqual(theirs.userContentController.userScripts.count, scripts, "nothing was added again")
        XCTAssertTrue(window.port == nil)
        XCTAssertEqual(window.kind, block.kind)

        // Its page is heard, by its own side.
        XCTAssertEqual(window.view.input.documents, 1)
        XCTAssertEqual(block.view.input.documents, documents)
        XCTAssertEqual(lines.turn, turn, "the opener's console heard of no document")
        let console = try XCTUnwrap(window.console())
        XCTAssertGreaterThan(console.turn, 0)
        XCTAssertFalse(console === lines)
    }

    /// Loaded by the app these would cut it from its opener.
    func testItsOwnMovesKeepItsOpener() async throws {
        let r = try await opener(signIn()), window = try await opens(r)
        await arrives(window, "/login")
        _ = await js(window.view, "(location.href='\(Self.third)/next',1)")
        await arrives(window, "/next")
        await assertTalks(r, window, "elsewhere")
        _ = await js(window.view, "(location.href='\(Self.internet)/r?u='+encodeURIComponent('\(Self.there)/login'),1)")
        await arrives(window, "/login")
        await assertTalks(r, window, "redirected")

        // A link that wants a window stays in this one, and there is a way back.
        let text = await js(window.view, "(r=>(r.left+20)+' '+(r.top+20))(document.getElementById('l').getBoundingClientRect())")
        let at = text.split(separator: " ").compactMap { Double($0) }
        assertDone(await window.view.input.click(at: NSPoint(x: at.first ?? -1, y: at.last ?? -1)))
        await arrives(window, "/help")
        await assertTalks(r, window, "help")
        XCTAssertEqual(window.view.backForwardList.backList.last?.url.path(), "/login")
        window.view.goBack()
        await arrives(window, "/login")
        await assertTalks(r, window, "back")
        XCTAssertTrue(try block(r).window === window)
    }

    /// The guard's other answers are those of a page.
    func testItGoesNowhereAPageMayNot() async throws {
        let r = try await opener(signIn()), window = try await opens(r), local = try server()
        await arrives(window, "/login")
        for address in [local.url("/two"), "http://198.51.100.1/two", "data:text/html,x", "http://u:p@www.login.test/next", Self.there + "/file"] {
            _ = await js(window.view, "(location.href='\(address)',1)")
            await settle()
            XCTAssertEqual(window.view.title, "/login", address)
        }
        XCTAssertEqual(local.requests.count, 0)
        await assertTalks(r, window, "still")
    }

    // MARK: which request opens one

    func testAPressOpensIt() async throws {
        for (note, script) in [("address", signIn()), ("own site", signIn(at: Self.internet)), ("noopener", "window.open('\(Self.there)/login','_blank','noopener')"),
                               ("later", "setTimeout(()=>{\(signIn())},200)")] {
            let r = try await opener(script), window = try await opens(r, note)
            await arrives(window, "/login", note)
            XCTAssertEqual(r.blocks.state(of: "a")?.title, "links", note)
        }
        for empty in ["", "about:blank"] {
            let r = try await opener("W=window.open('\(empty)','w');setTimeout(()=>{W.location='\(Self.there)/login'},100)"), window = try await opens(r, empty)
            await arrives(window, "/login", "empty '\(empty)'")
            await assertTalks(r, window, "empty")
        }
    }

    func testThePersonsPressOpensItAndAnAgentsDoesNotWhileThePersonHasThePage() async throws {
        let r = try await opener(signIn()), block = try block(r), point = await center(r, "l")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: block.view.convert(point, to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            if type == .leftMouseDown { block.view.mouseDown(with: event) } else { block.view.mouseUp(with: event) }
        }
        let isMade = await until { block.window != nil }
        XCTAssertTrue(isMade)

        let late = try await opener("setTimeout(()=>{\(signIn());fetch('/tried')},700)"), taking = BlockTaking()
        try self.block(late).taking = { taking }
        await click(late)
        _ = taking.take()
        let tried = await until { late.server.saw("/tried") == 1 }
        XCTAssertTrue(tried)
        XCTAssertTrue(try self.block(late).window == nil)
    }

    func testOnePressOneWindowAndOneAtATime() async throws {
        let r = try await opener("W=window.open('\(Self.there)/login');window.X=String(window.open('\(Self.there)/next'));setTimeout(()=>{X+=window.open('\(Self.there)/next');fetch('/tried')},50)")
        let block = try block(r), window = try await opens(r)
        let tried = await until { r.server.saw("/tried") == 1 }
        XCTAssertTrue(tried)
        await has(r, "X", "nullnull")
        XCTAssertTrue(block.refusedWindow == nil, "without a press nothing is told")
        await click(r)   // there is one already, and the press is used up
        let second = await until { r.server.saw("/tried") == 2 }
        XCTAssertTrue(second)
        XCTAssertEqual(block.refusedWindow, "the page wanted a new window, and nothing was opened: one is open already")
        XCTAssertTrue(block.window === window)
        XCTAssertEqual(r.server.saw("/next"), 0)

        // The press of one that ended opens no other.
        let again = try await opener("W=window.open('\(Self.there)/login')"), first = try await opens(again)
        await arrives(first, "/login")
        try self.block(again).closesWindow()
        _ = await js(again.view, "(W=window.open('\(Self.there)/next'),1)")   // WebKit takes this for a press
        await settle()
        XCTAssertTrue(try self.block(again).window == nil)
    }

    func testWithoutAPressThereIsNone() async throws {
        let r = try await opener("0", "<script>window.open('\(Self.there)/login');setTimeout(()=>{window.open('\(Self.there)/login');fetch('/tried')},100)</script>")
        let tried = await until { r.server.saw("/tried") == 1 }
        XCTAssertTrue(tried)
        await settle()
        XCTAssertTrue(try block(r).window == nil)
        XCTAssertEqual(r.server.saw("/login"), 0)
    }

    func testLinksAndFormsStayInThePage() async throws {
        for body in ["<a id=l target=_blank href='\(Self.there)/two'>go</a>", "<form target=_blank action='\(Self.there)/two'><button id=l>go</button></form>"] {
            let (r, _) = try await linkRig(body)
            await click(r, body)
            let two = await titled(r.blocks, "a", "two")
            XCTAssertTrue(two, body)
            XCTAssertTrue(try block(r).window == nil, body)
        }
        let (r, _) = try await linkRig("<form target=_blank method=post action='\(Self.there)/two'><button id=l>go</button></form>")
        await click(r)
        await settle()
        XCTAssertEqual(try block(r).refusedWindow, "the page wanted a new window, and nothing was opened: it would send a form (POST)")
        XCTAssertTrue(try block(r).window == nil)
        XCTAssertEqual(r.server.saw("/two"), 0)
    }

    func testAnAddressThatIsNoneAndOneOfTheOtherKindAreRefused() async throws {
        for address in ["'data:text/html,x'", "window.URL.createObjectURL(new Blob(['x'],{type:'text/html'}))"] {
            let r = try await opener("window.X=String(window.open(\(address)))")
            await click(r, address)
            await has(r, "window.X", "null", address)
            XCTAssertEqual(try block(r).refusedWindow, "the page wanted a new window, and nothing was opened: it has no address of its own", address)
            XCTAssertTrue(try block(r).window == nil, address)
        }
        let site = WebTestSite(), local = try server(site), proxy = try server(site), b = blocks(proxy.proxy)
        site.page("/page", "<button id=l style='width:300px;height:40px' onclick=\"window.X=String(window.open('\(Self.there)/two'))\">go</button><script>var LOG=[]</script>")
        let opened = await b.open("a", local.url("/page"))
        XCTAssertEqual(opened, .loaded)
        let r = try InputRig(blocks: b, site: site, server: local)
        addTeardownBlock { @MainActor in b.closeAll() }
        await click(r)
        await has(r, "window.X", "null")
        XCTAssertEqual(try block(r).refusedWindow, "the page wanted a new window, and nothing was opened: blocked www.login.test")
        XCTAssertTrue(try block(r).window == nil)
        XCTAssertEqual(proxy.saw("/two"), 0)
    }

    func testAWindowOpensNoOther() async throws {
        let r = try await opener(signIn()), window = try await opens(r)
        await arrives(window, "/login")
        let text = await js(window.view, "(r=>(r.left+20)+' '+(r.top+20))(document.getElementById('b').getBoundingClientRect())")
        let at = text.split(separator: " ").compactMap { Double($0) }
        assertDone(await window.view.input.click(at: NSPoint(x: at.first ?? -1, y: at.last ?? -1)))
        let isRefused = await until { window.refusedWindow == "the page wanted a new window, and nothing was opened: a window cannot open another" }
        XCTAssertTrue(isRefused)
        XCTAssertTrue(window.window == nil)
        XCTAssertEqual(r.server.saw("/two"), 0)
        XCTAssertEqual(window.view.title, "/login")
    }

    func testWhileTheAppLoadsThereIsNone() async throws {
        let r = try await opener("setTimeout(()=>{\(signIn());fetch('/tried')},700)")
        await click(r)
        let open = Task { await r.blocks.open("a", Self.internet + "/never") }
        let tried = await until { r.server.saw("/tried") == 1 }
        XCTAssertTrue(tried)
        XCTAssertTrue(try block(r).window == nil)
        r.blocks.close("a")
        _ = await open.value
    }

    /// Nobody could see one yet.
    func testInTheAppItIsOff() async throws {
        WebWindow.isOn = false
        let r = try await opener("W=window.open('\(Self.there)/two')")
        await click(r)
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        XCTAssertTrue(try block(r).window == nil)
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var said: [String] = []
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).allObjects.compactMap { $0 as? URL }
        for file in files where file.pathExtension == "swift" {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") where line.contains("WebWindow.isOn") || file.lastPathComponent == "WebWindow.swift" && line.contains("isOn =") {
                said.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        XCTAssertEqual(said.sorted(), ["guard WebWindow.isOn else { return }",   // #3691: what a person types is heard only where windows are
                                       "if WebWindow.isOn, block?.hosts == nil { return opensWindow(action, with: configuration, in: webView) }", "static var isOn = false"])
    }

    // MARK: its end

    func testItsEndLeavesTheOpenersPortStoreAndProcess() async throws {
        let site = WebTestSite(), server = try server { q, done in if let own = Self.page(q) { done(own) } else { site.answer(q, done) } }
        let proxies = WebTestProxies(to: server), b = blocks(proxies.parts)
        site.page("/page", "<title>links</title><button id=l style='width:300px;height:40px' onclick=\"\(signIn())\">go</button><script>var W,LOG=[]</script>")
        let opened = await b.open("a", Self.internet + "/page")
        XCTAssertEqual(opened, .loaded)
        addTeardownBlock { @MainActor in b.closeAll() }
        let r = try InputRig(blocks: b, site: site, server: server), block = try block(r), store = block.view.configuration.websiteDataStore
        _ = await js(r.view, "(window.MARK=1,document.cookie='mine=1; Path=/')")
        let window = try await opens(r)
        await arrives(window, "/login")
        block.closesWindow()
        XCTAssertTrue(block.window == nil)
        XCTAssertTrue(window.view.guardian.block == nil && window.view.superview == nil)
        XCTAssertEqual(window.address, "")
        block.closesWindow()   // there is none
        XCTAssertEqual(WebClosedWindows.all.filter { $0 === window.view }.count, 1)
        await has(r, "W.closed", "true")
        let isOver = await until { !WebClosedWindows.all.contains { $0 === window.view } }
        XCTAssertTrue(isOver)
        await has(r, "window.MARK+document.cookie", "1mine=1")
        try await assertLives(r)
        XCTAssertFalse(try XCTUnwrap(block.port).isOver)
        XCTAssertTrue(block.view.configuration.websiteDataStore === store)
        XCTAssertEqual(store.proxyConfigurations.count, 1)
        _ = try await opens(r, "the next one")
    }

    /// WebKit keeps a controller for as long as it has a handler, and with it all a handler holds.
    func testABlockAndItsWindowAreFreed() async throws {
        var held: [(String, WebWeak)] = []
        do {
            let r = try await opener(signIn()), block = try block(r), window = try await opens(r)
            await arrives(window, "/login")
            held = [("opener", WebWeak(block)), ("window", WebWeak(window)), ("its view", WebWeak(window.view)), ("the page's view", WebWeak(block.view)), ("its console", WebWeak(window.console())),
                    ("controller", WebWeak(block.view.configuration.userContentController))]
            r.view?.navigationDelegate = block.view.guardian
            r.blocks.close("a")
        }
        let list = await WebRules(storageRoot: tempDir("rules")).list(for: .internet), rules = try XCTUnwrap(list)
        do {
            let signIn = WebSignIn(hosts: ["page.example.test"], ends: .now + .seconds(300), asks: { _ in }, ended: { _, _ in })
            let block = WebBlock(kind: .internet, rules: rules, proxy: try server().proxy, signIn: signIn), router = WebPageNews()
            let controller = block.view.configuration.userContentController
            controller.add(router, contentWorld: WebPageNews.world, name: "another")   // as WebPageNews.hears does it
            held += [("passkeys", WebWeak(block.passkeys)), ("router", WebWeak(router)), ("controller of a sign-in", WebWeak(controller)), ("block of a sign-in", WebWeak(block))]
            block.close()
        }
        let freed = await until { held.allSatisfy { $0.1.object == nil } }
        XCTAssertTrue(freed, "left: \(held.filter { $0.1.object != nil }.map(\.0))")
    }

    // MARK: what the sign-in left (#3267), and the mark of the person

    private func presses(_ r: InputRig, in window: WebBlock) throws {
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: r.window.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        window.view.input.noted(event)
    }
    private func cookies(_ store: WKWebsiteDataStore) async -> Set<String> { Set(await store.httpCookieStore.allCookies().map(\.name)) }
    /// The opener with a login of its own, and a window in which the person signs in elsewhere.
    private func signedIn(_ press: Bool = true, _ note: String = "", line: UInt = #line) async throws -> (r: InputRig, block: WebBlock, window: WebBlock, store: WKWebsiteDataStore) {
        let r = try await opener(signIn("/login?c=in")), block = try block(r), store = block.view.configuration.websiteDataStore
        _ = await js(r.view, "(document.cookie='mine=1; Path=/')")
        let window = try await opens(r, note, line: line)
        await arrives(window, "/login", note, line: line)
        if press { try presses(r, in: window) }
        let have = await cookies(store)
        XCTAssertEqual(have, ["mine", "in"], note, line: line)
        return (r, block, window, store)
    }

    func testTheLoginGoesWithTheWindowHoweverItEnds() async throws {
        let ends: [(String, @MainActor (InputRig, WebBlock, WebBlock) async -> Void)] = [
            ("closed by Prosper", { _, block, _ in block.closesWindow() }),
            ("closed by its page", { _, _, window in _ = await self.js(window.view, "(setTimeout(()=>window.close(),0),1)") }),
            ("crashed", { _, _, window in _ = WebEndedViews.endProcess(of: window.view) }),
            ("the opener hung", { _, block, _ in _ = await block.renews() }),
        ]
        for (note, end) in ends {
            let (r, block, window, store) = try await signedIn(true, note)
            await end(r, block, window)
            let isOver = await until { block.window == nil && block.visits?.clearing == nil }
            XCTAssertTrue(isOver, note)
            let left = await cookies(store)
            XCTAssertEqual(left, ["mine"], note)
            XCTAssertEqual(block.crashed, note == "crashed", note)
        }
    }

    func testWithoutAPressOfThePersonNothingGoes() async throws {
        let (_, block, _, store) = try await signedIn(false)
        block.closesWindow()
        XCTAssertTrue(block.visits?.clearing == nil)
        await settle()
        let left = await cookies(store)
        XCTAssertEqual(left, ["mine", "in"])
    }

    /// It waits for the removal, so its page comes without the login.
    func testWhatTheOpenerOpensNextComesWithoutTheLogin() async throws {
        for isAgents in [true, false] {
            let (r, block, window, _) = try await signedIn()
            if isAgents {
                await block.agentOpens()
                let opened = await r.blocks.open("a", Self.there + "/mail")
                XCTAssertEqual(opened, .loaded)
            } else {
                _ = await js(r.view, "(location.href='\(Self.there)/mail',1)")
                let isThere = await until { r.blocks.state(of: "a")?.title == "/mail" }
                XCTAssertTrue(isThere)
            }
            XCTAssertTrue(window.view.guardian.block == nil)
            let asked = r.server.requests.last { $0.path == "/mail" }?.head ?? "none"
            XCTAssertFalse(asked.contains("in=1"), asked)
        }
    }

    /// Nothing is removed while the page that could bring it back is there, and a command finds the removal under way at once. This page hangs, and the
    /// opener with it, so it is the opener's way out of that which lets WebKit remove anything.
    func testTheRemovalWaitsForTheEndOfThePage() async throws {
        let (r, block, window, store) = try await signedIn(), isHeld = WebBox(true), wait = WebClosedWindows.wait
        addTeardownBlock { @MainActor in
            isHeld.value = false
            WebClosedWindows.wait = wait
        }
        WebClosedWindows.wait = { while isHeld.value { try? await Task.sleep(for: .milliseconds(5)) } }
        _ = await js(window.view, "(setTimeout(()=>{for(;;);},0),1)")   // so it never says that it closed
        await settle()
        block.closesWindow()
        XCTAssertTrue(block.visits?.clearing != nil)
        let sleeps = block.sleeps
        block.sleeps = { _ in }   // the opener gets no time to answer
        await settle()
        XCTAssertTrue(WebClosedWindows.all.contains { $0 === window.view }, "it was not waited for")
        let still = await cookies(store)
        XCTAssertEqual(still, ["mine", "in"])
        isHeld.value = false
        let isOver = await until { block.visits?.clearing == nil }
        XCTAssertTrue(isOver)
        let left = await cookies(store)
        XCTAssertEqual(left, ["mine"])
        XCTAssertFalse(block.crashed)
        block.sleeps = sleeps   // an open needs its time
        let again = await r.blocks.open("a", Self.internet + "/page")
        XCTAssertEqual(again, .loaded)
        XCTAssertTrue(r.blocks.blocks["a"] === block, "the opener went on in its view")
    }

    func testThePersonsPressInItMarksTheOpener() async throws {
        for (host, isMarked) in [(Self.there, true), (Self.internet, false)] {
            let r = try await opener(signIn(at: host)), block = try block(r), window = try await opens(r, host)
            await arrives(window, "/login", host)
            XCTAssertFalse(block.personSignedIn, host)
            try presses(r, in: window)
            XCTAssertEqual(block.personSignedIn, isMarked, host)
        }
    }

    // MARK: the company sign-in rules in a window (#3694)

    /// A sign-in service with two hosts, the company's own page, a page on the way, and another product.
    private nonisolated static let service = "http://acme.okta-emea.com", beside = "http://other.okta-emea.com", via = "http://www.via.test", other = "http://www.other.test"
    private nonisolated static let forA = "response_type=code&client_id=a", forX = "response_type=code&client_id=x"

    private static func address(_ host: String, _ path: String, set: String? = nil, to: String? = nil) -> String {
        func coded(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        let parts = [set.map { "c=" + coded($0) }, to.map { "to=" + coded($0) }].compactMap(\.self)
        return host + path + (parts.isEmpty ? "" : (path.contains("?") ? "&" : "?") + parts.joined(separator: "&"))
    }
    /// Each path that begins with "/s-" is a page; `c` is the cookie it sets, `to` where it redirects. Its button opens a window at `TO`.
    private func serviceRig(_ note: String = "", line: UInt = #line) async throws -> InputRig {
        let button = "<button id=l onclick=\"W=window.open(TO,'w')\">go</button><script>var W=null,TO=''</script>"
        let r = try await linkRig(button) { q in
            guard q.path.hasPrefix("/s-") else { return nil }
            let set = q.query("c").isEmpty ? [] : ["Set-Cookie: \(q.query("c"))=1; Path=/"], to = q.query("to")
            if !to.isEmpty { return .init(status: "302 Found", headers: set + ["Location: \(to)"]) }
            return .init(type: "text/html", body: "<!doctype html><title>\(q.path)</title><style>button{display:block;width:300px;height:40px}</style>\(button)", headers: set)
        }.0
        _ = await js(r.view, "(document.cookie='mine=1; Path=/',localStorage.setItem('mine','1'),1)")
        return r
    }
    private func comes(_ block: WebBlock, _ address: String, _ note: String = "", line: UInt = #line) async {
        let isThere = await until { !block.view.isLoading && block.view.title?.hasPrefix("/s-") == true && block.view.url?.absoluteString == address }
        XCTAssertTrue(isThere, "\(note): \(address) did not come: \(block.view.url?.absoluteString ?? "none"), blocked \(block.blockedHost ?? "nothing")", line: line)
    }
    /// By a script of its page. `end`: where that redirects to.
    private func moves(_ block: WebBlock, to address: String, end: String? = nil, _ note: String = "", line: UInt = #line) async {
        _ = await js(block.view, "(location.href='\(address)',1)")
        await comes(block, end ?? address, note, line: line)
    }
    private func opens(_ r: InputRig, at address: String, end: String? = nil, _ note: String = "", line: UInt = #line) async throws -> WebBlock {
        _ = await js(r.view, "(TO='\(address)',1)")
        let window = try await opens(r, note, line: line)
        if !address.isEmpty { await comes(window, end ?? address, note, line: line) }
        return window
    }
    private static func form(_ address: String) -> String {
        "(f=>{f.method='post';f.action='\(address)';f.innerHTML='<input name=a value=1>';document.body.append(f);f.submit()})(document.createElement('form')),1"
    }
    /// The Cookie line of the newest request for `path`; nil: nobody asked.
    private func sent(_ r: InputRig, _ path: String) -> String? {
        r.server.requests.last { $0.path == path }.map { q in q.head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("cookie:") } ?? "" }
    }
    private func isCleared(_ block: WebBlock) async -> Bool { await until { block.visits?.clearing == nil } }
    private func stored(_ store: WKWebsiteDataStore) async -> Set<String> {
        Set(await store.dataRecords(ofTypes: [WKWebsiteDataTypeLocalStorage]).map { WebSite.of($0.displayName) })
    }
    /// The window is at the service and the person signed in there, for the product `a`.
    private func signedInForA(_ r: InputRig, _ note: String = "", line: UInt = #line) async throws -> WebBlock {
        let window = try await opens(r, at: Self.address(Self.service, "/s-in?" + Self.forA, set: "in"), note, line: line)
        try presses(r, in: window)
        let have = await cookies(window.view.configuration.websiteDataStore)
        XCTAssertEqual(have, ["mine", "in"], note, line: line)
        return window
    }
    /// The way out was refused, and nobody asked for it.
    private func assertStopped(_ r: InputRig, _ window: WebBlock, _ path: String, _ note: String, line: UInt = #line) async {
        let isBlocked = await until { window.blockedHost == "www.other.test" && !window.view.isLoading }
        XCTAssertTrue(isBlocked, "\(note): \(window.blockedHost ?? "nothing") blocked at \(window.view.url?.absoluteString ?? "none")", line: line)
        let isOver = await isCleared(window)
        XCTAssertTrue(isOver, note, line: line)
        XCTAssertEqual(r.server.saw(path), 0, note, line: line)
        let left = await cookies(window.view.configuration.websiteDataStore)
        XCTAssertFalse(left.contains("in"), "\(note): \(left)", line: line)
    }

    /// Row 1. Each page comes, the company's too, and at the end only what the opener's site has is left.
    func testASignInOverTheCompanysPageInAWindow() async throws {
        for isOver in [false, true] {
            let r = try await serviceRig(), block = try block(r), store = block.view.configuration.websiteDataStore, note = "over another page: \(isOver)"
            let service = Self.address(Self.service, "/s-in?" + Self.forA, set: "in")
            let window = try await opens(r, at: isOver ? Self.address(Self.via, "/s-start", set: "via", to: service) : service, end: service, note)
            try presses(r, in: window)
            await moves(window, to: Self.address(Self.third, "/s-company", set: "company"), note)
            try presses(r, in: window)
            XCTAssertTrue(window.visits?.isOutside == true, note)
            let wayBack = Self.address(Self.service, "/s-acs", set: "more")
            _ = await js(window.view, Self.form(wayBack))
            await comes(window, wayBack, note)
            XCTAssertTrue(sent(r, "/s-acs")?.contains("in=1") == true, "\(note): \(sent(r, "/s-acs") ?? "not asked")")
            XCTAssertTrue(window.visits?.isBlind == true, note)
            if isOver { await moves(window, to: Self.address(Self.via, "/s-code", set: "code"), note) }
            await moves(window, to: Self.address(Self.internet, "/s-done", set: "login"), note)
            XCTAssertFalse(window.visits?.isOn == true, note)
            for end in ["at its opener's site", "closed"] {
                let isDone = await isCleared(block), left = await cookies(store)
                XCTAssertTrue(isDone, "\(note), \(end)")
                XCTAssertEqual(left, ["mine", "login"], "\(note), \(end)")
                block.closesWindow()
            }
        }
    }

    /// Row 2. What it kept without a cookie goes too, however the window ends.
    func testAGoBetweenLeavesNothing() async throws {
        for isBack in [true, false] {
            let r = try await serviceRig(), block = try block(r), store = block.view.configuration.websiteDataStore
            let window = try await opens(r, at: Self.address(Self.via, "/s-start", set: "via"))
            _ = await js(window.view, "(localStorage.setItem('via','1'),1)")
            await moves(window, to: Self.address(Self.service, "/s-in?" + Self.forA, set: "in"))
            try presses(r, in: window)
            await moves(window, to: Self.address(Self.via, "/s-code", set: "code"))
            let isStored = await until { await self.stored(store).isSuperset(of: ["via.test", "example.test"]) }
            XCTAssertTrue(isStored)
            if isBack { await moves(window, to: Self.internet + "/s-done") } else { block.closesWindow() }
            let isDone = await isCleared(block), left = await cookies(store), kept = await stored(store)
            XCTAssertTrue(isDone)
            XCTAssertEqual(left, ["mine"], "back: \(isBack)")
            XCTAssertEqual(kept, ["example.test"], "back: \(isBack)")
        }
    }

    /// Row 3. The company's page opens it in the middle of a sign-in, which goes on afterwards.
    func testASecondFactorInAWindowOfTheCompanysPage() async throws {
        for isBack in [true, false] {
            let r = try await serviceRig(), block = try block(r), store = block.view.configuration.websiteDataStore
            await moves(block, to: Self.address(Self.service, "/s-in?" + Self.forA, set: "in"))
            block.personSignsIn()
            await moves(block, to: Self.address(Self.third, "/s-company", set: "company"))
            let window = try await opens(r, at: Self.address(Self.via, "/s-factor", set: "factor"))
            try presses(r, in: window)
            if isBack { await moves(window, to: Self.third + "/s-known") }
            block.closesWindow()
            let isDone = await isCleared(block), left = await cookies(store)
            XCTAssertTrue(isDone)
            XCTAssertEqual(left, ["mine", "in", "company"], "back: \(isBack)")
            await moves(block, to: Self.service + "/s-acs")
            XCTAssertEqual(sent(r, "/s-acs"), "Cookie: in=1", "back: \(isBack)")
            await moves(block, to: Self.internet + "/s-done")
            let isOver = await isCleared(block), end = await cookies(store)
            XCTAssertTrue(isOver)
            XCTAssertEqual(end, ["mine"], "back: \(isBack)")
        }
    }

    /// Row 5. The opener is at a page of its own after a sign-in for `a`, and the login is still there.
    func testAWindowOfAPageAfterASignInGetsNoOtherProduct() async throws {
        let x = Self.service + "/s-x?" + Self.forX, sso = Self.address(Self.service, "/s-sso", to: Self.other + "/s-there")
        for way in ["another product", "an address that names none", "the same product", "an empty window", "a second page", "back at the opener's site"] {
            let r = try await serviceRig(way), block = try block(r)
            await moves(block, to: Self.address(Self.service, "/s-in?" + Self.forA, set: "in"), way)
            block.personSignsIn()
            await moves(block, to: Self.third + "/s-agents", way)
            XCTAssertTrue(block.visits?.isOutside == true, way)
            switch way {
            case "an address that names none", "the same product":
                let to = way == "the same product" ? Self.address(Self.service, "/s-sso?" + Self.forA, to: Self.other + "/s-there") : sso
                _ = await js(r.view, "(TO='\(to)',1)")
                let window = try await opens(r, way)
                await assertStopped(r, window, "/s-there", way)
            case "another product": _ = try await opens(r, at: x, way)
            case "an empty window":
                let window = try await opens(r, at: "", way)
                XCTAssertTrue(window.view.url.flatMap(WebAgentHosts.host(of:)) == nil, "supposed: no host before its first page")
                _ = await js(r.view, "(W.location='\(x)',1)")
                await comes(window, x, way)
            default:
                let window = try await opens(r, at: (way == "a second page" ? Self.via : Self.third) + "/s-second", way)
                await moves(window, to: x, way)
            }
            if way != "an address that names none", way != "the same product" {
                XCTAssertEqual(sent(r, "/s-x"), "", way)
                let isDone = await isCleared(block), left = await cookies(block.view.configuration.websiteDataStore)
                XCTAssertTrue(isDone, way)
                XCTAssertEqual(left, ["mine"], way)
            }
        }
    }

    /// Row 6. WebKit names the opener for each way it has, and its page is where such a move comes from. "while it redirects": the server holds that.
    func testTheOpenerMovesItToAnotherProduct() async throws {
        let x = Self.service + "/s-x?" + Self.forX
        for way in ["a script", "a link", "a form", "while it redirects"] {
            let r = try await serviceRig(way), window = try await signedInForA(r, way)
            switch way {
            case "a link": _ = await js(r.view, "(()=>{const a=document.createElement('a');a.href='\(x)';a.target='w';document.body.append(a);a.click()})(),1")
            case "a form": _ = await js(r.view, "(f=>{f.action='\(Self.service)/s-x';f.target='w';f.innerHTML='<input name=response_type value=code><input name=client_id value=x>';document.body.append(f);f.submit()})(document.createElement('form')),1")
            default:
                if way == "while it redirects" {
                    _ = await js(window.view, "(location.href='\(Self.service)/hold?k=1',1)")
                    let isHeld = await until { r.server.saw("/hold") == 1 }
                    XCTAssertTrue(isHeld)
                }
                _ = await js(r.view, "(W.location='\(x)',1)")
            }
            await comes(window, x, way)
            XCTAssertEqual(sent(r, "/s-x"), "", way)
            XCTAssertTrue(try block(r).window === window, way)
        }
        // It shows the other product's page first, or lets that one begin the sign-in. Neither is a way out.
        for way in ["shown before", "it began there"] {
            let r = try await serviceRig(way), window: WebBlock, service = Self.address(Self.service, "/s-in?" + Self.forA, set: "in")
            if way == "shown before" {
                window = try await signedInForA(r, way)
                _ = await js(r.view, "(W.location='\(Self.other)/s-public',1)")
                await comes(window, Self.other + "/s-public", way)
            } else {
                window = try await opens(r, at: Self.address(Self.other, "/s-public", to: service), end: service, way)
                try presses(r, in: window)
            }
            _ = await js(r.view, "(W.location='\(Self.address(Self.service, "/s-sso", to: Self.other + "/s-there"))',1)")
            await assertStopped(r, window, "/s-there", way)
        }
    }

    /// Row 8. Every address is elsewhere, so the person's press counts, and nothing is kept.
    func testAWindowOfAPageWithoutASite() async throws {
        let r = try await serviceRig(), site = WebTestSite(), proxy = try server(site), b = blocks(proxy.proxy), load = Task { await b.open("a", Self.internet + "/never") }
        let isMade = await until { b.blocks["a"] != nil }
        XCTAssertTrue(isMade)
        let block = try XCTUnwrap(b.blocks["a"]), window = WebBlock(windowOf: block, block.view.configuration)
        XCTAssertEqual(window.visits?.home, "")
        window.view.load(URLRequest(url: try XCTUnwrap(URL(string: Self.internet + "/two"))))
        let isThere = await until { window.shown != nil }
        XCTAssertTrue(isThere)
        XCTAssertFalse(block.personSignedIn)
        try presses(r, in: window)
        XCTAssertTrue(block.personSignedIn && window.visits?.isUsed == true)
        window.endsAsWindow()
        b.closeAll()
        _ = await load.value

        let opener = try Side(at: nil), side = Side(windowOf: opener)
        try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in")
        side.visits.personSignsIn()
        try await passes(side, Self.internet + "/done", cookie: "login")
        XCTAssertTrue(side.visits.isOn)
        side.visits.ends()
        let left = await side.cookies()
        XCTAssertEqual(left, [])
    }

    /// Row 10. Also what the page asks after that (#3685), and the opener's page for itself.
    func testAStopInTheWindowIsToldAndForgottenInBoth() async throws {
        let r = try await serviceRig(), block = try block(r), told = WebBox<[WebNotice?]>([])
        await moves(block, to: Self.address(Self.service, "/s-in?" + Self.forA, set: "in"))
        block.personSignsIn()
        await moves(block, to: Self.third + "/s-agents")
        block.noted = { told.value.append($0) }
        _ = await js(r.view, "(TO='\(Self.address(Self.service, "/s-sso", to: Self.other + "/s-there"))',1)")
        let window = try await opens(r)
        await assertStopped(r, window, "/s-there", "the first")
        XCTAssertEqual(told.value, [.signIn])
        XCTAssertTrue(block.visits?.isOn == true)
        // An empty window has no page that could ask, so the opener does: a stop did not end the window's visit.
        window.blocked(nil)
        _ = await js(r.view, "(W.location='\(Self.other)/s-there',1)")
        await assertStopped(r, window, "/s-there", "after the stop")
        XCTAssertEqual(told.value, [.signIn, .signIn])
        XCTAssertTrue(block.window === window)
    }

    /// Row 11. Whoever moved it is gone: then it counts as the opener. What the app asks for does not.
    func testWhoeverIsGoneMovesTheWindowAsTheOpener() async throws {
        let r = try await serviceRig(), window = try await signedInForA(r), names = WebHandover.view
        addTeardownBlock { @MainActor in WebHandover.view = names }
        WebHandover.view = { _ in nil }
        let again = await window.reload(toEnd: true)
        XCTAssertEqual(again, .loaded)
        XCTAssertEqual(sent(r, "/s-in"), "Cookie: in=1")
        XCTAssertFalse(window.visits?.isBlind == true)
        let x = Self.service + "/s-x?" + Self.forX
        _ = await js(r.view, "(W.location='\(x)',1)")
        await comes(window, x)
        XCTAssertEqual(sent(r, "/s-x"), "")
    }

    // MARK: the same, where only the order counts

    private func passes(_ side: Side, _ address: String, byOpener: Bool = false, cookie: String? = nil, redirects: Bool = false, isTold: Bool = true, inHistory: Bool = false,
                        _ note: String = "", line: UInt = #line) async throws {
        let isLet = try await side.goes(address, byOpener: byOpener, cookie: cookie, redirects: redirects, isTold: isTold, inHistory: inHistory)
        XCTAssertTrue(isLet, "\(note): \(address) was stopped", line: line)
    }
    private func stops(_ side: Side, _ address: String, byOpener: Bool = false, _ note: String = "", line: UInt = #line) async throws {
        let isLet = try await side.goes(address, byOpener: byOpener)
        XCTAssertFalse(isLet, "\(note): \(address) was let", line: line)
    }
    private func assertLeft(_ side: Side, _ wanted: Set<String>, _ note: String = "", line: UInt = #line) async {
        let left = await side.cookies()
        XCTAssertEqual(left, wanted, note, line: line)
    }

    /// Row 4. The company's page is a way out once more, and no other.
    func testAStepBackInAWindow() async throws {
        for isOver in [false, true] {
            let opener = try Side(at: Self.internet + "/page"), side = Side(windowOf: opener), note = "over another page: \(isOver)"
            if isOver { try await passes(side, Self.via + "/start", cookie: "via", note) }
            try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in", note)
            side.visits.personSignsIn()
            try await passes(side, Self.third + "/company", note)
            try await passes(side, Self.service + "/in?" + Self.forA, inHistory: true, note)
            XCTAssertTrue(side.visits.isBlind, note)
            try await passes(side, Self.third + "/company", note)
            XCTAssertFalse(side.visits.isBlind, note)
            try await passes(side, Self.service + "/acs", note)
            await assertLeft(side, isOver ? ["via", "in"] : ["in"], note)
            try await stops(side, Self.other + "/x", note)
            try await passes(side, isOver ? Self.via + "/code" : Self.internet + "/done", note)
            XCTAssertEqual(side.visits.isOn, isOver, note)
        }
    }

    /// Row 7. Opener and service are one site, so only the hosts tell. `isBefore`: nobody signed in when the window opened.
    func testAWindowAtASecondHostOfTheService() async throws {
        for isBefore in [true, false] {
            let opener = try Side(at: Self.internet + "/page"), note = "before: \(isBefore)"
            if !isBefore {
                try await passes(opener, Self.service + "/in?" + Self.forA, cookie: "in", note)
                opener.visits.personSignsIn()
            }
            try await passes(opener, Self.beside + "/agents", note)
            let side = Side(windowOf: opener)
            if isBefore {
                try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in", note)
                [side, opener].forEach { $0.visits.personSignsIn() }
                try await passes(side, Self.beside + "/agents", note)
            }
            await assertLeft(side, ["in"], note)
            try await passes(side, Self.service + "/x?" + Self.forX, note)
            await assertLeft(side, [], note)
        }
    }

    /// The first address brings no page, so the next one begins anew. What the window took from its opener stays.
    func testAnAddressThatBroughtNoPageKeepsWhatTheWindowKnows() async throws {
        let opener = try Side(at: Self.internet + "/page")
        try await passes(opener, Self.service + "/in?" + Self.forA, cookie: "in")
        opener.visits.personSignsIn()
        try await passes(opener, Self.third + "/agents")
        let side = Side(windowOf: opener)
        try await passes(side, Self.via + "/slow", byOpener: true, redirects: true, isTold: false)
        try await passes(side, Self.service + "/x?" + Self.forX, byOpener: true)
        await assertLeft(side, [])
    }

    /// W1. The person signs in at another host of the service in the window, and the opener never asked for that one.
    func testWhatTheWindowAskedForIsKnownToTheNextOne() async throws {
        for isClosed in [false, true] {
            let opener = try Side(at: Self.internet + "/page"), note = "closed: \(isClosed)"
            try await passes(opener, Self.beside + "/agents", note)
            var side = Side(windowOf: opener)
            try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in", note)
            [side, opener].forEach { $0.visits.personSignsIn() }
            try await passes(side, Self.beside + "/agents", note)
            if isClosed {
                side.visits.ends()
                await assertLeft(side, ["in"], "\(note): the opener's site is kept")
                side = Side(windowOf: opener)
            }
            try await passes(side, Self.service + "/x?" + Self.forX, note)
            await assertLeft(side, [], note)
        }
        // At a service of another site the way back ends the window's visit, and what it left is gone.
        let opener = try Side(at: Self.internet + "/page")
        try await passes(opener, Self.beside + "/in")
        try await passes(opener, Self.third + "/agents")
        let side = Side(windowOf: opener)
        try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in")
        [side, opener].forEach { $0.visits.personSignsIn() }
        try await passes(side, Self.third + "/agents")
        XCTAssertFalse(side.visits.isOn)
        await assertLeft(side, [])
    }

    /// W2. A login from before could not be removed there, and the opener's own visit is at another service.
    func testWhatCouldNotBeRemovedIsBlindInAWindowToo() async throws {
        for isOver in [false, true] {
            let opener = try Side(at: Self.internet + "/page"), note = "over another page: \(isOver)"
            opener.visits.clears = { _, _, _, _ in ["okta-emea.com"] }
            try await passes(opener, Self.service + "/in?" + Self.forA, cookie: "in", note)
            opener.visits.personSignsIn()
            opener.visits.ends()
            await assertLeft(opener, ["in"], note)
            XCTAssertEqual(opener.visits.unclean, ["okta-emea.com"], note)
            opener.page = URL(string: Self.internet + "/page")
            try await passes(opener, "http://acme.onelogin.com/in", note)
            let side = Side(windowOf: opener)
            if isOver { try await passes(side, Self.via + "/start", note) }
            try await passes(side, Self.service + "/sso", note)
            XCTAssertTrue(side.visits.isBlind, note)
            try await stops(side, Self.other + "/x", note)
        }
    }

    /// #3674: WebKit does not always tell a start. Then the redirect of the opener's move comes as a move too, and as whose is not sure.
    func testAMoveByTheOpenerWhoseStartWasNotTold() async throws {
        for isOpeners in [true, false] {
            for way in [Self.service + "/go", Self.via + "/go"] {
                for isNamed in [true, false] {
                    let opener = try Side(at: Self.internet + "/page"), side = Side(windowOf: opener), note = "\(way), the redirect is the opener's: \(isOpeners), named: \(isNamed)"
                    try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in", note)
                    side.visits.personSignsIn()
                    try await passes(side, way, byOpener: true, redirects: true, isTold: false, note)
                    try await passes(side, Self.service + (isNamed ? "/x?" + Self.forX : "/sso"), byOpener: isOpeners, redirects: !isNamed, note)
                    if !isNamed { try await stops(side, Self.other + "/x", note) }
                    await assertLeft(side, [], note)
                }
            }
        }
    }

    /// Row 9. The person signed in to that site itself, so it is no other page of a service to the window either.
    func testTheSignInPageAnAgentOpenedAndItsWindow() async throws {
        let own = "http://console.anthropic.com", opener = try Side(at: Self.internet + "/page")
        opener.visits.opens(try XCTUnwrap(URL(string: own + "/oauth/x")), isAgents: true)
        try await passes(opener, own + "/oauth/x", cookie: "own")
        let side = Side(windowOf: opener)
        try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in")
        [side, opener].forEach { $0.visits.personSignsIn() }
        try await passes(side, own + "/board")
        await assertLeft(side, ["own", "in"])
        side.visits.ends()
        await assertLeft(side, ["own"])
    }

    /// The opener's site has a sign-in page too, which is no end but must not shut the rest of it.
    func testTheOpenersOwnSignInPageIsAWayOut() async throws {
        let own = "http://console.anthropic.com", opener = try Side(at: own + "/board"), side = Side(windowOf: opener)
        try await passes(side, Self.via + "/start")
        try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in")
        side.visits.personSignsIn()
        try await passes(side, Self.third + "/company")
        try await passes(side, Self.service + "/acs")
        try await passes(side, own + "/oauth/callback", cookie: "own")
        try await passes(side, own + "/board")
        XCTAssertFalse(side.visits.isOn)
        await assertLeft(side, ["own"])

        // And a way through it before anybody signed in is no other site: the company's page after that is open.
        let second = Side(windowOf: try Side(at: own + "/board"))
        try await passes(second, Self.service + "/in?" + Self.forA)
        try await passes(second, own + "/begin", redirects: true)
        try await passes(second, Self.service + "/in?" + Self.forA, cookie: "in")
        second.visits.personSignsIn()
        try await passes(second, Self.service + "/next")
        XCTAssertFalse(second.visits.isBlind)
        try await passes(second, Self.third + "/company")
    }

    /// A page of the service that is none of signing in: the login goes, and what comes after that goes with the window.
    func testWhatComesAfterAMisuseGoesWithTheWindow() async throws {
        let opener = try Side(at: Self.internet + "/page"), side = Side(windowOf: opener)
        try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in")
        side.visits.personSignsIn()
        try await passes(side, Self.third + "/company")
        try await passes(side, "http://okta-emea.com/mail")
        await assertLeft(side, [])
        try await side.sets("late", "okta-emea.com")
        side.visits.ends()
        await assertLeft(side, [])
    }

    /// While the address the person typed in the opener is on its way, its old page is still there (#3685), and so is what its visit knows.
    func testAWindowGoesOnWithTheVisitThatWasPutAside() async throws {
        let opener = try Side(at: Self.internet + "/page"), typed = try XCTUnwrap(URL(string: Self.via + "/typed"))
        try await passes(opener, Self.service + "/in?" + Self.forA, cookie: "in")
        opener.visits.personSignsIn()
        try await passes(opener, Self.third + "/company")
        try await passes(opener, Self.service + "/acs")
        let side = Side(windowOf: opener)
        opener.visits.personOpens(typed)
        opener.visits.opens(typed, isAgents: false)
        XCTAssertTrue(opener.visits.isAside)
        try await passes(side, Self.beside + "/sso")
        XCTAssertTrue(side.visits.isBlind)
        try await stops(side, Self.other + "/x")
    }

    /// The ends of a window while something of it still runs. What it removes belongs to the store, so none of that is lost.
    func testItEndsWhileItNotesOrRemoves() async throws {
        let isHeld = WebBox(true), calls = WebBox(0)
        addTeardownBlock { @MainActor in isHeld.value = false }
        func holds() async { while isHeld.value { try? await Task.sleep(for: .milliseconds(5)) } }

        // While it waits for the note: nobody signed in there, and the question is answered.
        let opener = try Side(at: Self.internet + "/page"), notes = opener.visits.notes, clears = opener.visits.clears
        opener.visits.notes = { store in calls.value += 1; await holds(); return await notes(store) }
        let first = Side(windowOf: opener), isAnswered = WebBox(false), url = try XCTUnwrap(URL(string: Self.service + "/in?" + Self.forA))
        XCTAssertTrue(first.visits.goes(from: nil, to: url, inHistory: false))
        first.visits.lets(url) { isAnswered.value = true }
        let isAsked = await until { calls.value == 1 }
        XCTAssertTrue(isAsked && !isAnswered.value)
        first.visits.ends()
        XCTAssertTrue(first.visits.clearing == nil)
        isHeld.value = false
        let isOver = await until { isAnswered.value }
        XCTAssertTrue(isOver)
        opener.visits.notes = notes

        // While what a stop removes runs: one more, after that one.
        opener.visits.clears = { calls.value += 1; await holds(); return await clears($0, $1, $2, $3) }
        let second = Side(windowOf: opener)
        try await passes(second, Self.service + "/in?" + Self.forA, cookie: "in")
        second.visits.personSignsIn()
        try await passes(second, Self.third + "/company", cookie: "company")
        try await passes(second, Self.service + "/acs")
        (isHeld.value, calls.value) = (true, 0)
        try await stops(second, Self.other + "/x")
        let isRemoving = await until { calls.value == 1 }
        XCTAssertTrue(isRemoving)
        second.visits.ends()
        XCTAssertTrue(opener.visits.clearing != nil, "the opener waits for it too")
        isHeld.value = false
        await assertLeft(opener, [])
        XCTAssertEqual(calls.value, 2)

        // It fails twice: then no agent may go there, in the opener neither.
        opener.visits.clears = { _, _, _, _ in calls.value += 1; return ["okta-emea.com"] }
        calls.value = 0
        let third = Side(windowOf: opener)
        try await passes(third, Self.service + "/in?" + Self.forA, cookie: "in")
        third.visits.personSignsIn()
        third.visits.ends()
        await assertLeft(opener, ["in"])
        XCTAssertEqual(calls.value, 2)
        XCTAssertTrue(opener.visits.isUnclean(url))
    }

    func testItsPageComesWhenTheOpenerIsGone() async throws {
        var opener: Side? = try Side(at: Self.internet + "/page")
        let visits = WebWeak(opener?.visits), side = Side(windowOf: try XCTUnwrap(opener))
        opener = nil
        XCTAssertTrue(visits.object == nil)
        try await passes(side, Self.service + "/in?" + Self.forA, cookie: "in")
        side.visits.personSignsIn()
        try await passes(side, Self.service + "/x?" + Self.forX, byOpener: true)
        await assertLeft(side, [])
        try await passes(side, Self.internet + "/done")
        XCTAssertFalse(side.visits.isOn)
    }
}

/// #3694: one view's visits in a store of their own, and no page: what the guard and WebKit tell of each step is told here.
@MainActor private final class Side {
    let store: WKWebsiteDataStore, visits: WebVisits
    var page: URL?
    /// What was asked for last answers with a redirect, so the next address is where that leads.
    private var isRedirected = false

    init(at page: String?) throws {
        store = .nonPersistent()
        visits = WebVisits(store)
        self.page = try page.map { try XCTUnwrap(URL(string: $0)) }
    }
    init(windowOf opener: Side) { (store, visits) = (opener.store, WebVisits(windowOf: opener.visits, from: opener.page)) }

    /// False: it was stopped. `cookie`: what its page sets. `redirects`: no page of it comes. `isTold`: its start is.
    func goes(_ address: String, byOpener: Bool = false, cookie: String? = nil, redirects: Bool = false, isTold: Bool = true, inHistory: Bool = false) async throws -> Bool {
        let url = try XCTUnwrap(URL(string: address)), visits = visits
        guard visits.goes(from: page, to: url, inHistory: inHistory, isThere: isRedirected, byOpener: byOpener) else {
            isRedirected = false
            return false
        }
        let isLet = await withCheckedContinuation { done in visits.lets(url, refused: { done.resume(returning: false) }) { done.resume(returning: true) } }
        guard isLet else { return false }
        if let cookie, let host = url.host() { try await sets(cookie, host) }
        isRedirected = redirects
        if redirects {
            if isTold { visits.starts() }
            return true
        }
        visits.comes(url)
        page = url
        return true
    }

    func sets(_ name: String, _ host: String) async throws {
        await store.httpCookieStore.setCookie(try XCTUnwrap(HTTPCookie(properties: [.name: name, .value: "1", .domain: host, .path: "/"])))
    }

    func cookies() async -> Set<String> {
        while let clearing = visits.clearing { await clearing.value }
        return Set(await store.httpCookieStore.allCookies().map(\.name))
    }
}
