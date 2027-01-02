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
}
