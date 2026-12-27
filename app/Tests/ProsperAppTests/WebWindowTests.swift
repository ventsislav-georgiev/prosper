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
        let (r, spy) = try await linkRig(button("window.open('\(Self.there)/two')")), view = try XCTUnwrap(r.view), point = await center(r, "l")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: r.window.windowNumber, context: nil,
                                                         eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        XCTAssertEqual(spy.answers, ["load other.example.test/two allow"])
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
