import AppKit
import WebKit
import XCTest
import ProsperBlockCore
@testable import ProsperWebBlock

/// #2966: a window that a page opens after a press is loaded in the page's own block. Two made-up hosts, both answered by the
/// test proxy.
@MainActor final class WebWindowTests: WebInputTestCase {
    private nonisolated static let there = "http://other.example.test"

    private func button(_ script: String) -> String { "<button id=l onclick=\"\(script)\">go</button>" }
    private func form(_ address: String, _ more: String = "") -> String {
        "<form target=_blank action='\(address)' \(more)><button id=l>go</button></form>"
    }
    private func click(_ r: InputRig, _ note: String = "", line: UInt = #line) async {
        assertDone(await r.input.click(at: await center(r, "l")), note, line: line)
    }
    private func assertStays(_ r: InputRig, _ note: String = "", line: UInt = #line) {
        let state = r.blocks.state(of: "a")
        XCTAssertEqual(r.server.saw("/two"), 0, note, line: line)
        XCTAssertEqual(state?.address, Self.internet, note, line: line)
        XCTAssertEqual(state?.title, "links", note, line: line)
        XCTAssertEqual(r.view?.backForwardList.backList.count, 0, note, line: line)
    }

    // MARK: it opens

    /// macOS is never asked for an app: WebKit asks no policy for a window.open, and every other one is cancelled and loaded by the app.
    func testAPressOpensTheWindowInThisBlock() async throws {
        for host in [Self.there, Self.internet] {
            let name = try XCTUnwrap(URL(string: host)?.host())
            for (what, body, asked) in [("script", button("window.open('\(host)/two')"), []), ("noopener", button("window.open('\(host)/two','_blank','noopener')"), []),
                                        ("name", button("window.open('\(host)/two','w1')"), []), ("later", button("setTimeout(()=>window.open('\(host)/two'),200)"), []),
                                        ("form", form(host + "/two"), ["form \(name)/two cancel"])] {
                let note = "\(what) \(host)", (r, spy) = try await linkRig(body)
                await click(r, note)
                let two = await titled(r.blocks, "a", "two")
                XCTAssertTrue(two, "\(note): \(late); \(spy.events.joined(separator: "; "))")
                XCTAssertEqual(spy.answers, asked + ["load \(name)/two allow"], note)
                XCTAssertEqual(r.server.saw("/two"), 1, note)
                XCTAssertEqual(r.blocks.state(of: "a")?.address, host, note)
                XCTAssertTrue(r.blocks.state(of: "a")?.blockedHost == nil, note)
                XCTAssertEqual(r.view?.backForwardList.backList.map { $0.url.absoluteString }, [Self.internet + "/page"], note)
                r.view?.goBack()
                let back = await titled(r.blocks, "a", "links")
                XCTAssertTrue(back, note)
                r.assertClean()
            }
        }
    }

    func testThePersonsClickOpensItToo() async throws {
        let (r, spy) = try await linkRig(button("window.open('\(Self.there)/two')"))
        try personClicks(r, at: await center(r, "l"))
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        XCTAssertEqual(spy.answers, ["load other.example.test/two allow"])
    }

    private func personClicks(_ r: InputRig, at point: NSPoint) throws {
        let view = try XCTUnwrap(r.view)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: r.window.windowNumber, context: nil,
                                                         eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
    }

    func testAWindowFromAFrameOfAnotherSiteIsLoadedAsItsLinkIs() async throws {
        for inside in ["<button style='position:fixed;inset:0;width:100%' onclick=\"window.open('\(Self.internet)/two')\">x</button>",
                       "<a style='position:fixed;inset:0' target=_blank href='\(Self.internet)/two'>x</a>"] {
            let (r, _) = try await linkRig("<iframe id=l src='\(Self.there)/frame'></iframe>") { q in
                q.path != "/frame" ? nil : .init(type: "text/html", body: "<!doctype html>\(inside)<script>fetch('/there')</script>")
            }
            let there = await until { r.server.saw("/there") == 1 }
            XCTAssertTrue(there, inside)
            await settle()
            await click(r, inside)
            let two = await titled(r.blocks, "a", "two")
            XCTAssertTrue(two, inside)
        }
    }

    // MARK: it does not

    /// The rule list of a public page (WebRules) ends a script's window to this Mac inside WebKit, before the app hears of it, so
    /// nothing is told. The other way round it is: WebCommandsTests.testAClickSaysWhatCameOfANewWindow.
    func testAWindowOfTheOtherKindIsBlocked() async throws {
        let local = try server(), address = local.url("/two")
        for (body, isTold) in [(button("window.open('\(address)')"), false), (form(address), true), ("<a id=l target=_blank href='\(address)'>go</a>", true)] {
            let (r, _) = try await linkRig(body)
            await click(r, body)
            await settle()
            XCTAssertEqual(r.blocks.state(of: "a")?.blockedHost, isTold ? "127.0.0.1" : nil, body)
            XCTAssertEqual(r.view?.guardian.block?.refusedWindow, isTold ? "the page wanted a new window, and nothing was opened: blocked 127.0.0.1" : nil, body)
            assertStays(r, body)
        }
        XCTAssertEqual(local.requests.count, 0)
    }

    func testAWindowWithoutAnAddressIsNotOpened() async throws {
        for script in ["window.open()", "window.open('about:blank')", "window.open('javascript:1')", "window.open(window.URL.createObjectURL(new Blob(['x'],{type:'text/html'})))",
                       "window.open('data:text/html,x')", "const w=window.open('about:blank');setTimeout(()=>{w.location='\(Self.there)/two'},50)"] {
            let (r, spy) = try await linkRig(button("window.GOT=0;\(script);window.GOT=1"))
            await click(r, script)
            await has(r, "window.GOT", "1", script)
            await settle()
            assertStays(r, script)
            XCTAssertEqual(spy.answers, [], script)
            XCTAssertTrue(r.blocks.state(of: "a")?.blockedHost == nil, script)
        }
    }

    func testAWindowWithoutAPressIsNotOpened() async throws {
        let open = "window.open('\(Self.there)/two')"
        let (r, spy) = try await linkRig("""
            <form id=f target=_blank action='\(Self.there)/two'></form>
            <script>\(open);setTimeout(()=>{\(open);f.submit()},100);fetch('/x').then(()=>{\(open);fetch('/tried')})</script>
            """)
        let tried = await until { r.server.saw("/tried") == 1 }
        XCTAssertTrue(tried)
        await settle()
        assertStays(r)
        // WebKit takes a script the app runs in the page for a press.
        let got = await js(r.view, open)
        XCTAssertEqual(got, "null")
        await settle()
        assertStays(r)
        XCTAssertFalse(spy.answers.contains { $0.hasSuffix("allow") }, "\(spy.answers)")
    }

    /// #3686: a press nobody used does nothing for the next page, on the same host or on another.
    func testAPressGoesWithItsPage() async throws {
        for host in [Self.internet, Self.there] {
            let (r, _) = try await linkRig("<p id=l>Text</p>") { $0.path != "/next" ? nil : .init(type: "text/html", body: "<title>next</title><p id=l>Text</p>") }
            try personClicks(r, at: await center(r, "l"))
            _ = await js(r.view, "(location.href='\(host)/next',1)")
            let next = await titled(r.blocks, "a", "next")
            XCTAssertTrue(next, host)
            _ = await js(r.view, "(window.open('\(host)/two'),1)")
            await settle()
            XCTAssertEqual(r.server.saw("/two"), 0, host)
            try personClicks(r, at: await center(r, "l"))
            _ = await js(r.view, "(window.open('\(host)/two'),1)")
            let two = await titled(r.blocks, "a", "two")
            XCTAssertTrue(two, "\(host): a press on this page")
        }
    }

    /// VoiceOver presses a link without an event, so a link needs none.
    func testALinkNeedsNoEvent() async throws {
        let (r, _) = try await linkRig("<a id=l target=_blank href='\(Self.there)/two'>go</a>")
        _ = await js(r.view, "(l.click(),1)")
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
    }

    /// The first load gets no answer, so the page stays and can try again.
    func testOnePressOpensOneWindow() async throws {
        for more in ["", ",'w1'", ",'w1','noopener'"] {
            let (r, _) = try await linkRig("<script>var N=0,GOT=[]</script>" + button("GOT.push(window.open(N++?'/two':'/never'\(more)));window.open('/third'\(more));setTimeout(()=>window.open('/third'),50)"))
            await click(r, more)
            let first = await until { r.server.saw("/never") == 1 }
            XCTAssertTrue(first, more)
            await settle()
            await has(r, "GOT.length+' '+GOT[0]", "1 null", more)
            assertStays(r, more)
            await click(r, more)
            let two = await titled(r.blocks, "a", "two")
            XCTAssertTrue(two, more)
            await settle()
            XCTAssertEqual(r.server.saw("/third"), 0, more)
        }
    }

    func testALinkUsesThePressUp() async throws {
        let (r, _) = try await linkRig("<a id=l target=_blank href='/never' onclick=\"setTimeout(()=>{window.open('/two');fetch('/tried')},300)\">go</a>")
        await click(r)
        let tried = await until { r.server.saw("/tried") == 1 }
        XCTAssertTrue(tried)
        await settle()
        XCTAssertEqual(r.server.saw("/never"), 1)
        assertStays(r)
    }

    func testAKeyThatIsHeldDownIsOnePress() async throws {
        let (r, _) = try await linkRig("<script>var N=0;addEventListener('keydown',()=>window.open(N++?'/two':'/never'))</script>"), view = try XCTUnwrap(r.view)
        r.personTakesTheWebView()
        view.keyDown(with: r.letter())
        let first = await until { r.server.saw("/never") == 1 }
        XCTAssertTrue(first)
        let again = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: r.window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x", isARepeat: true, keyCode: 7))
        view.keyDown(with: again)
        await has(r, "N", "2")
        await settle()
        assertStays(r)
        view.keyUp(with: r.letter(.keyUp))
    }

    // MARK: between the press and the window

    private static let late = "setTimeout(()=>{window.open('/two');fetch('/tried')},700)"

    func testABlockThatIsClosedOpensNothing() async throws {
        let (r, _) = try await linkRig(button(Self.late))
        await click(r)
        r.blocks.close("a")
        await settle()
        XCTAssertEqual(r.server.saw("/two"), 0)
    }

    func testAPageThatThePersonTookOpensNothingForTheAgent() async throws {
        for isTaken in [true, false] {
            let (r, _) = try await linkRig(button(Self.late)), taking = BlockTaking()
            r.view?.guardian.block?.taking = { taking }
            await click(r)
            if isTaken { _ = taking.take() }
            let tried = await until { r.server.saw("/tried") == 1 || r.server.saw("/two") == 1 }
            XCTAssertTrue(tried)
            await settle()
            if isTaken { assertStays(r) } else { XCTAssertEqual(r.server.saw("/two"), 1) }
        }
    }

    // MARK: #3653: right after Stop, before the stopped load has started

    private nonisolated static let ways = ["load", "reload", "step"]
    /// A page with the button, one page before it, and a load, a reload or a step back that the guard let go on and WebKit has not begun.
    private func begins(_ way: String, _ body: String) async throws -> (r: InputRig, block: WebBlock, held: WebHeldAnswers, center: NSPoint, going: Task<Void, Never>?) {
        let (r, _) = try await linkRig(body), block = try XCTUnwrap(r.view?.guardian.block)
        r.site.page("/first", "<title>first</title>")
        for path in ["/first", "/page"] {
            let there = await block.load(try XCTUnwrap(URL(string: Self.internet + path)), within: .seconds(15))
            XCTAssertEqual(there, .loaded, way)
        }
        _ = await js(r.view, "(window.MARK=1)")
        let point = await center(r, "l"), held = WebHeldAnswers(block), first = try XCTUnwrap(URL(string: Self.internet + "/first"))
        addTeardownBlock { @MainActor in held.lets() }
        var going: Task<Void, Never>?
        switch way {
        case "load": going = Task { _ = await block.load(first, within: .seconds(20)) }
        case "reload": going = Task { _ = await block.reload(within: .seconds(20)) }
        default: block.takes(step: block.view.goBack())
        }
        let asked = await until { held.held.count == 1 }
        XCTAssertTrue(asked, "\(way): the guard was not asked, so this shows nothing")
        held.holds = false
        XCTAssertTrue(block.isMoving, way)
        return (r, block, held, point, going)
    }
    /// window.open is over, with the answer of the app, when PRESSED is there.
    private func pressed(_ script: String) -> String { "\(script);window.PRESSED=(window.PRESSED||0)+1" }
    private func isStill(_ block: WebBlock) -> Bool { !block.isAsking && !block.isMoving && !block.view.isLoading }

    func testAButtonsWindowRightAfterStopOpensAtOnce() async throws {
        for way in Self.ways {
            let (r, block, held, point, going) = try await begins(way, button("window.open('\(Self.there)/two')")), first = r.server.saw("/first")
            block.stop()
            XCTAssertTrue(block.isStopping, way)
            try personClicks(r, at: point)
            let two = await titled(r.blocks, "a", "two")
            XCTAssertTrue(two, way)
            held.lets()   // the stopped one comes late, and shows nothing
            await going?.value
            await settle()
            XCTAssertEqual(r.blocks.state(of: "a")?.title, "two", way)
            XCTAssertEqual(r.blocks.state(of: "a")?.address, Self.there, way)
            XCTAssertEqual(r.server.saw("/first"), first, way)
            XCTAssertEqual(r.server.saw("/two"), 1, way)
            XCTAssertTrue(isStill(block), "\(way): asking \(block.isAsking), moving \(block.isMoving), loading \(block.view.isLoading)")
        }
    }

    /// Without a Stop the page cannot end what the person asked for.
    func testAButtonsWindowTakesNoPlaceOfAMoveThatRuns() async throws {
        for way in Self.ways {
            let (r, block, held, point, going) = try await begins(way, button(pressed("window.open('\(Self.there)/two')")))
            try personClicks(r, at: point)
            await has(r, "window.PRESSED", "1", way)
            held.lets()
            await going?.value
            let came = await until { self.isStill(block) && r.blocks.state(of: "a")?.title == (way == "reload" ? "links" : "first") }
            XCTAssertTrue(came, "\(way): \(r.blocks.state(of: "a")?.title ?? "none"), moving \(block.isMoving), loading \(block.view.isLoading)")
            await has(r, "window.MARK", "undefined", way)
            XCTAssertEqual(r.server.saw("/two"), 0, way)
        }
    }

    /// A script without a press, and the press of an agent: nothing more than before. `js` counts as a press for WebKit, not for the app.
    func testAfterStopOnlyAPressOfThePersonOpensAWindow() async throws {
        for way in Self.ways { for isAgent in [false, true] {
            let script = pressed("window.open('\(Self.there)/two')"), note = "\(way) agent \(isAgent)"
            let (r, block, held, _, going) = try await begins(way, button(script))
            block.stop()
            XCTAssertTrue(block.isStopping, note)
            if isAgent { await click(r, note) } else { _ = await js(r.view, "(()=>{\(script)})()") }
            await has(r, "window.PRESSED", "1", note)
            XCTAssertTrue(block.isStopping, "\(note): the stop is over, so this shows nothing")
            held.lets()
            await going?.value
            let still = await until { self.isStill(block) }
            XCTAssertTrue(still, note)
            await settle()
            XCTAssertEqual(r.server.saw("/two"), 0, note)
            XCTAssertEqual(r.blocks.state(of: "a")?.title, "links", note)
        } }
    }

    /// An agent's open asks the page first, and the Stop still waits for its load by then. One event leads to this window, so it comes before the page's answer.
    func testAWindowAfterStopTakesNoPlaceOfAnOpenThatAsksThePage() async throws {
        let (r, block, held, point, going) = try await begins("load", "<button id=l onmousedown=\"\(pressed("window.open('\(Self.there)/two')"))\">go</button>")
        block.stop()
        try personClicks(r, at: point)
        // In this turn where macOS can, so that the page's window cannot come first.
        let go: @MainActor () async -> WebOpenState = { await r.blocks.open("a", Self.internet + "/first") }, open: Task<WebOpenState, Never>
        if #available(macOS 26, *) { open = Task.immediate { await go() } } else { open = Task { await go() }; await Task.yield() }
        XCTAssertTrue(block.question != nil && block.isStopping, "the open does not ask, so this shows nothing")
        let answer = await open.value
        XCTAssertEqual(answer, .loaded)
        held.lets()
        await going?.value
        XCTAssertEqual(r.blocks.state(of: "a")?.title, "first")
        XCTAssertEqual(r.server.saw("/two"), 0)
    }

    func testALoadOfAnAgentOrThePersonWins() async throws {
        let (r, _) = try await linkRig(button(Self.late))
        await click(r)
        let open = Task { await r.blocks.open("a", Self.internet + "/never") }
        let tried = await until { r.server.saw("/tried") == 1 }
        XCTAssertTrue(tried)
        await settle()
        XCTAssertEqual(r.server.saw("/never"), 1)
        XCTAssertEqual(r.server.saw("/two"), 0)
        r.blocks.close("a")
        _ = await open.value
    }
}
