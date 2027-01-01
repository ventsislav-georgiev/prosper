import AppKit
import WebKit
import XCTest
import ProsperBlockCore
@testable import ProsperWebBlock

/// #3262: what a page and its window may do to each other, and what the person's hand does while one comes over the other. Every name is made up and
/// leads to the row's own server. Events are made and handed to a view; their time is the row's.
@MainActor final class WebWindowGuardTests: WebInputTestCase {
    private nonisolated static let there = "http://www.login.test", third = "http://www.third.test"
    private var time: TimeInterval = 0

    override func setUp() async throws {
        try await super.setUp()
        let was = (WebHandover.now, WebHandover.doubleClick)
        WebWindow.isOn = true
        time = ProcessInfo.processInfo.systemUptime
        WebHandover.now = { [weak self] in self?.time ?? 0 }
        WebHandover.doubleClick = { 0.2 }
        addTeardownBlock { @MainActor in
            WebWindow.isOn = false
            (WebHandover.now, WebHandover.doubleClick) = was
        }
    }

    // MARK: the rig

    private nonisolated static func page(_ q: WebTestServer.Request) -> WebTestServer.Reply? {
        guard ["/login", "/next"].contains(q.path) else { return nil }
        return .init(type: "text/html", body: "<!doctype html><title>\(q.path)</title><style>input{display:block;width:300px;height:40px}</style><input id=i><input id=f type=file>")
    }
    /// A page whose button opens a window, and that window with its page, beside the page in a window of the row that is never ordered in.
    private func pair(_ address: String = there + "/login", line: UInt = #line) async throws -> (r: InputRig, block: WebBlock, window: WebBlock) {
        let r = try await linkRig("<button id=l onclick=\"W=window.open('\(address)','w')\">go</button><script>var W=null</script>") { Self.page($0) }.0
        let block = try XCTUnwrap(r.view?.guardian.block, line: line)
        assertDone(await r.input.click(at: await center(r, "l")), line: line)
        let isMade = await until { block.window != nil }
        XCTAssertTrue(isMade, line: line)
        let window = try XCTUnwrap(block.window, line: line)
        r.box.addSubview(window.view, positioned: .below, relativeTo: r.view)
        window.view.input.guards.add = { _ in NSObject() }
        window.view.input.guards.remove = { _ in }
        window.view.input.buttons = { 0 }
        if address.hasSuffix("/login") { await arrives(window, "/login", line: line) }
        return (r, block, window)
    }
    private func arrives(_ window: WebBlock, _ title: String, line: UInt = #line) async {
        let isThere = await until { window.view.title == title && !window.view.isLoading }
        XCTAssertTrue(isThere, "\(title) did not come: \(window.view.title ?? "none")", line: line)
        await listens(window.view)
    }
    /// The page writes down what its hand gets. Of the moves only the drags of `mouse`, by their place: WebKit makes moves of its own, and it asks
    /// the real mouse which button is down.
    private func listens(_ view: WebBlockView) async {
        _ = await js(view, """
            (window.HAND=[],['mousedown','mousemove','mouseup','click','dblclick','keydown','keyup'].forEach(t=>addEventListener(t,e=>{if(t!='mousemove'||e.clientX>602)HAND.push(t+(e.key??''))},true)),1)
            """)
    }
    /// What the page got, once it has all of it: each row ends with something that the page gets.
    private func got(_ view: WebBlockView, _ want: String, _ note: String = "", line: UInt = #line) async {
        let met = await until(.seconds(10)) { await self.js(view, "HAND.join(' ')") == want }
        let now = met ? "" : await js(view, "HAND.join(' ')")
        XCTAssertTrue(met, "\(note): got '\(now)', not '\(want)'", line: line)
    }

    private func mouse(_ view: WebBlockView, _ type: NSEvent.EventType, clicks: Int = 1, at: TimeInterval? = nil) throws {
        let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: type == .leftMouseDragged ? 604 : 600, y: 300), to: nil), modifierFlags: [], timestamp: at ?? time,
                                                 windowNumber: try XCTUnwrap(view.realWindow).windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1))
        switch type {
        case .leftMouseDown: view.mouseDown(with: e)
        case .leftMouseUp: view.mouseUp(with: e)
        case .leftMouseDragged: view.mouseDragged(with: e)
        case .rightMouseDown: view.rightMouseDown(with: e)
        case .rightMouseUp: view.rightMouseUp(with: e)
        case .otherMouseDown: view.otherMouseDown(with: e)
        default: view.otherMouseUp(with: e)
        }
    }
    private func press(_ view: WebBlockView, clicks: Int = 1) throws {
        try mouse(view, .leftMouseDown, clicks: clicks)
        try mouse(view, .leftMouseUp, clicks: clicks)
    }
    private func key(_ view: WebBlockView, _ type: NSEvent.EventType, _ text: String, _ code: UInt16, again: Bool = false) throws {
        let e = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: time, windowNumber: try XCTUnwrap(view.realWindow).windowNumber, context: nil,
                                               characters: text, charactersIgnoringModifiers: text, isARepeat: again, keyCode: code))
        if type == .keyDown { view.keyDown(with: e) } else { view.keyUp(with: e) }
    }
    private func strike(_ view: WebBlockView, _ text: String, _ code: UInt16) throws {
        try key(view, .keyDown, text, code)
        try key(view, .keyUp, text, code)
    }
    /// The person's click gives the view the keyboard, as AppKit does it before the press.
    private func takesKeyboard(_ r: InputRig, _ view: WebBlockView) {
        r.window.personAsks = true
        XCTAssertTrue(r.window.makeFirstResponder(view))
        r.window.personAsks = false
    }

    /// Nothing presses in this view for as long as the pause is, then a click does. `pause`: what it is to be.
    private func assertPause(_ view: WebBlockView, _ pause: TimeInterval, _ note: String, line: UInt = #line) async throws {
        let start = time, input = view.input, wasIn = input.personIsIn
        _ = input.usesPress()
        for later in [0, pause - 0.01] {
            time = start + later
            try press(view)
            try mouse(view, .rightMouseDown)
            try mouse(view, .rightMouseUp)
            try mouse(view, .otherMouseDown)
            try mouse(view, .otherMouseUp)
            try strike(view, "\r", 36)
            try strike(view, "\u{3}", 76)
            try strike(view, " ", 49)
            XCTAssertTrue(input.usesPress() == nil, "\(note): a press at \(later) counts as one of the person", line: line)
        }
        XCTAssertEqual(input.personIsIn, wasIn, note, line: line)
        time = start + pause + 0.01
        try press(view)
        XCTAssertTrue(input.usesPress() == .persons, note, line: line)
        await got(view, "mousedown mouseup click", note, line: line)
    }

    // MARK: who moves whom

    func testAWindowMovesItsOpenerOnlyWithinTheOpenersHost() async throws {
        let (r, block, window) = try await pair()
        _ = await js(window.view, "(opener.location.href='\(Self.internet)/two',1)")
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two)
        XCTAssertTrue(block.refusedWindow == nil && block.blockedHost == nil)
        for (address, host) in [(Self.third + "/next", "www.third.test"), (Self.there + "/next", "www.login.test"), (Self.internet + "/r?u=\(Self.third)/next", "www.third.test")] {
            block.refusedWindow = nil
            _ = await js(window.view, "(opener.location.href='\(address)',1)")
            let isTold = await until { block.refusedWindow == "the window may not move its page to \(host)" && block.blockedHost == host }
            XCTAssertTrue(isTold, "\(address): \(block.refusedWindow ?? "nothing") \(block.blockedHost ?? "")")
        }
        XCTAssertEqual(block.view.title, "two")
        XCTAssertEqual(r.server.saw("/next"), 0)
        XCTAssertTrue(block.window === window)
        // Its own moves are its own.
        _ = await js(block.view, "(location.href='\(Self.third)/next',1)")
        let next = await titled(r.blocks, "a", "/next")
        XCTAssertTrue(next)
    }

    /// Its page lives on for a moment.
    func testAWindowThatClosesMovesItNowhereEither() async throws {
        let (r, block, window) = try await pair()
        _ = await js(window.view, "(addEventListener('pagehide',()=>{opener.location.href='\(Self.third)/next'}),1)")
        let wait = WebClosedWindows.wait
        addTeardownBlock { @MainActor in WebClosedWindows.wait = wait }
        block.closesWindow()
        let isOver = await until { !WebClosedWindows.all.contains { $0 === window.view } }
        XCTAssertTrue(isOver)
        await settle()
        XCTAssertEqual(r.server.saw("/next"), 0)
        XCTAssertEqual(block.view.title, "links")
    }

    /// #3686: WebKit names a frame whose view is gone. It can have been a window's, so it gets no more than one that is there; what the app asks for goes on.
    func testWhoeverIsGoneMovesThePageOnlyWithinItsHost() async throws {
        let (r, block, window) = try await pair(), was = WebHandover.view, seen = WebBox<[Bool]>([])
        addTeardownBlock { @MainActor in WebHandover.view = was }
        WebHandover.view = { [weak gone = window.view] in $0.webView === gone ? nil : $0.webView }
        _ = await js(window.view, "(opener.location.href='\(Self.third)/next',1)")
        let isTold = await until { block.refusedWindow == "the window may not move its page to www.third.test" && block.blockedHost == "www.third.test" }
        XCTAssertTrue(isTold, "\(block.refusedWindow ?? "nothing") \(block.blockedHost ?? "")")
        XCTAssertEqual(r.server.saw("/next"), 0)
        XCTAssertEqual(block.view.title, "links")
        _ = await js(window.view, "(opener.location.href='\(Self.internet)/two',1)")
        let two = await titled(r.blocks, "a", "two")
        XCTAssertTrue(two, "its own host")

        // Nobody is there at all: the app's own load and reload. The window is over, and the page is still asked about.
        block.closesWindow()
        XCTAssertTrue(block.view.handover.isOn)
        WebHandover.view = { _ in nil }
        let next = await r.blocks.open("a", Self.third + "/next")
        XCTAssertEqual(next, .loaded)
        let again = await block.reload(toEnd: true)
        XCTAssertEqual(again, .loaded)
        XCTAssertEqual(r.server.saw("/next"), 2)
        // A step has no mark. It needs none: the page that is left asks for it.
        WebHandover.view = { [view = block.view] in
            seen.value.append($0.webView === view)
            return $0.webView
        }
        block.view.goBack()
        let back = await titled(r.blocks, "a", "two")
        XCTAssertTrue(back, "a step to another host: \(block.refusedWindow ?? "")")
        XCTAssertTrue(seen.value.last == true && !seen.value.contains(false), "\(seen.value)")
    }

    // MARK: a press and its page (#3686)

    /// The page opens a window by a script of the row, which WebKit takes for a press. True: there is one.
    private func opens(_ block: WebBlock) async -> Bool {
        let isStill = await until { !block.isMoving && !block.view.isLoading }   // else no window comes, whatever was pressed
        XCTAssertTrue(isStill)
        _ = await js(block.view, "(window.open('\(Self.there)/login','w'),1)")
        return block.window != nil
    }

    func testAPressGoesWithItsPage() async throws {
        for host in [Self.internet, Self.third] {
            let (r, _) = try await linkRig("") { Self.page($0) }, block = try XCTUnwrap(r.view?.guardian.block)
            try press(block.view)
            _ = await js(block.view, "(location.href='\(host)/next',1)")
            let next = await titled(r.blocks, "a", "/next")
            XCTAssertTrue(next, host)
            let old = await opens(block)
            XCTAssertFalse(old, "\(host): a press on the page before opened a window")
            try press(block.view)
            let new = await opens(block)
            XCTAssertTrue(new, "\(host): a press on this page")
        }
    }

    func testAPressStaysWhileThePageDoes() async throws {
        for move in ["location.hash='part'", "history.pushState(0,'','/other')", "history.replaceState(0,'','/other')"] {
            let (r, _) = try await linkRig("") { Self.page($0) }, block = try XCTUnwrap(r.view?.guardian.block), documents = block.view.input.documents
            try press(block.view)
            _ = await js(block.view, "(\(move),1)")
            let hasMoved = await until { block.view.url?.absoluteString != Self.internet + "/page" }
            XCTAssertTrue(hasMoved, move)
            let isOpen = await opens(block)
            XCTAssertTrue(isOpen, move)
            XCTAssertEqual(block.view.input.documents, documents, move)
            withExtendedLifetime(r) {}
        }
    }

    // MARK: the pause

    func testAWindowTakesNoPressRightAfterItOpened() async throws {
        let (_, block, window) = try await pair("")
        let input = window.view.input
        try press(window.view)
        try strike(window.view, "\r", 36)
        time += 0.49
        try press(window.view)
        XCTAssertTrue(input.usesPress() == nil)
        XCTAssertFalse(input.personIsIn)
        time += 0.02
        try press(window.view)
        XCTAssertTrue(input.usesPress() == .persons)
        XCTAssertTrue(block.window === window)
    }

    /// It is shown later than it is made, and only what is shown can be pressed.
    func testThePauseBeginsAnewWhenTheWindowIsShown() async throws {
        let (r, _, window) = try await pair("")
        let own = WebBlockView(guardian: window.view.guardian, configuration: window.view.configuration)
        time += 10
        r.box.addSubview(own)
        try press(own)
        XCTAssertTrue(own.input.usesPress() == nil)
        own.removeFromSuperview()
    }

    func testAnotherHostInTheWindowBeginsThePauseAndAPageOfTheSameHostDoesNot() async throws {
        let (r, _, window) = try await pair()
        defer { withExtendedLifetime(r) {} }   // it holds the window of the row
        try await assertPause(window.view, 0.5, "its first page")
        _ = await js(window.view, "(location.href='/next',1)")
        await arrives(window, "/next")
        try press(window.view)
        await got(window.view, "mousedown mouseup click", "the same host")
        time += 60
        WebHandover.doubleClick = { 2 }
        _ = await js(window.view, "(location.href='\(Self.third)/login',1)")
        await arrives(window, "/login")
        try await assertPause(window.view, 2, "another host, and a person who clicks slowly")
    }

    func testThePageTakesNoPressRightAfterItsWindowClosed() async throws {
        let (r, block, window) = try await pair()
        await listens(block.view)
        time += 60
        try press(window.view)
        XCTAssertTrue(block.personSignedIn, "a press that counts marks the page")
        block.closesWindow()
        try await assertPause(block.view, 0.5, "closed")
        // The agent's click is not the person's hand.
        block.view.handover.changes()
        block.view.input.handedBack()
        assertDone(await r.input.click(at: NSPoint(x: 600, y: 300)))
        await got(block.view, "mousedown mouseup click mousedown mouseup click", "the agent's")
    }

    func testADroppedPressIsNoSignInOfThePerson() async throws {
        let (r, block, window) = try await pair()
        takesKeyboard(r, window.view)
        try press(window.view)
        // AppKit asks with a key before it sends it, and what is let go of over the page can have been taken up over another one.
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: r.window.windowNumber, context: nil,
                                                 characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertFalse(window.view.performKeyEquivalent(with: key))
        XCTAssertTrue(window.view.input.usesPress() == nil)
        let board = NSPasteboard(name: NSPasteboard.Name("eu.illegible.prosper.xctest.webdrop.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        XCTAssertFalse(window.view.performDragOperation(WebDrag(board, at: .zero)))
        XCTAssertFalse(block.personSignedIn)
        XCTAssertFalse(block.visits?.isUsed == true || window.visits?.isUsed == true)
        time += 1
        try press(window.view)
        XCTAssertTrue(block.personSignedIn && window.visits?.isUsed == true)
    }

    /// The old picture can stay for a while; the color of the page is all that WebKit tells of a new one.
    func testThePauseBeginsAgainAtTheFirstPictureOnce() throws {
        let hand = WebHandover()
        func down(_ clicks: Int = 1, at: TimeInterval? = nil) throws -> Bool {
            hand.drops(try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: at ?? time, windowNumber: 0, context: nil, eventNumber: 0,
                                                        clickCount: clicks, pressure: 1)))
        }
        hand.pictured()
        XCTAssertFalse(try down(2), "a page that never had a window")
        hand.changes(toNewPage: true)
        time += 3
        hand.pictured()
        XCTAssertTrue(try down())
        time += 0.6
        hand.pictured()
        XCTAssertFalse(try down(), "once")
        hand.changes(toNewPage: true)
        time += 3
        XCTAssertFalse(try down())
        hand.pictured()
        XCTAssertFalse(try down(), "the page got a press already")
        hand.changes()
        time += 3
        hand.pictured()
        XCTAssertFalse(try down(), "no new page came")
        // Pressed in the pause, and the app was busy until now.
        hand.changes()
        let pressed = time + 0.1
        time += 3
        XCTAssertTrue(try down(at: pressed))
        XCTAssertFalse(try down(at: 0), "an event without a time")
    }

    // MARK: half a click

    func testTheSecondHalfOfADoubleClickIsDroppedHoweverLateItIs() async throws {
        let (r, _, window) = try await pair()
        defer { withExtendedLifetime(r) {} }   // it holds the window of the row
        let view = window.view
        time += 60
        try press(view, clicks: 2)
        try press(view, clicks: 3)
        XCTAssertTrue(view.input.usesPress() == nil)
        try press(view)
        try press(view, clicks: 2)
        await got(view, "mousedown mouseup click mousedown mouseup click dblclick")
    }

    func testThePageGetsNoHalfOfAPress() async throws {
        let (r, _, window) = try await pair()
        let view = window.view
        takesKeyboard(r, view)
        // Down in the pause, and the rest of it after.
        try mouse(view, .leftMouseDown)
        try key(view, .keyDown, " ", 49)
        time += 60
        try mouse(view, .leftMouseDragged)
        try mouse(view, .leftMouseUp)
        try key(view, .keyDown, " ", 49, again: true)
        try key(view, .keyUp, " ", 49)
        // Down in the page before, and the rest in the next one.
        try mouse(view, .leftMouseDown)
        try key(view, .keyDown, " ", 49)
        await got(view, "mousedown keydown ")
        _ = await js(view, "(location.href='\(Self.third)/next',1)")
        await arrives(window, "/next")
        time += 60
        try mouse(view, .leftMouseDragged)
        try mouse(view, .leftMouseUp)
        try key(view, .keyDown, " ", 49, again: true)
        try key(view, .keyUp, " ", 49)
        // A whole one.
        try mouse(view, .leftMouseDown)
        try mouse(view, .leftMouseDragged)
        try mouse(view, .leftMouseUp)
        await got(view, "mousedown mousemove mouseup click")   // WebKit has one queue for the mouse and one for keys
        try strike(view, " ", 49)
        await got(view, "mousedown mousemove mouseup click keydown  keyup ")
    }

    /// As today, and all of it at once: also what would be half of something.
    func testAPageThatNeverHadAWindowGetsEverything() async throws {
        let r = try await linkRig("<p>none</p>").0, view = try XCTUnwrap(r.view)
        await listens(view)
        takesKeyboard(r, view)
        try press(view, clicks: 2)
        await got(view, "mousedown mouseup click dblclick")
        try strike(view, "\r", 36)
        try key(view, .keyUp, "x", 7)
        XCTAssertFalse(view.handover.isOn)
        await got(view, "mousedown mouseup click dblclick keydownEnter keyupEnter keyupx")
    }

    // MARK: the keyboard, when the opener moves the window

    private func types(in window: WebBlock, _ r: InputRig, _ text: String = "x") async throws {
        time += 60
        takesKeyboard(r, window.view)
        try press(window.view)
        _ = await js(window.view, "(document.getElementById('i').focus(),1)")
        try strike(window.view, text, 7)
        let isThere = await until { await self.js(window.view, "document.getElementById('i').value") == text }
        XCTAssertTrue(isThere)
    }

    func testAfterTheOpenerMovedItTheWindowGetsNoKeyUntilAClick() async throws {
        let (r, block, window) = try await pair(), view = window.view
        await listens(block.view)
        try await types(in: window, r)
        _ = await js(block.view, "(W.location.href='\(Self.internet)/r?u=\(Self.third)/next',1)")
        await arrives(window, "/next")
        XCTAssertTrue(r.window.firstResponder === r.window, "\(String(describing: r.window.firstResponder))")
        time += 60
        _ = view.input.usesPress()   // the one from before the move
        _ = await js(view, "(document.getElementById('i').focus(),1)")
        // Also when something gives it the keyboard back without a click.
        takesKeyboard(r, view)
        try strike(view, "y", 16)
        (view as? any NSTextInputClient)?.insertText("z", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.input.usesPress() == nil)
        try press(view)
        _ = await js(view, "(document.getElementById('i').focus(),1)")
        try strike(view, "x", 7)
        await got(view, "mousedown mouseup click keydownx keyupx")
        let value = await js(view, "document.getElementById('i').value")
        XCTAssertEqual(value, "x")
        XCTAssertEqual(r.recorder.saw + r.before.saw + r.after.saw, [])
        let openers = await js(block.view, "HAND.length")
        XCTAssertEqual(openers, "0")
    }

    func testTheWindowKeepsTheKeyboardWhenItMovesByItselfOrNobodyTyped() async throws {
        for (note, types, isOpeners, address) in [("its own move", true, false, Self.third + "/next"), ("nobody typed", false, true, Self.third + "/next"), ("the same host", true, true, Self.there + "/next")] {
            let (r, block, window) = try await pair()
            if types { try await self.types(in: window, r) } else { takesKeyboard(r, window.view) }
            _ = await js(isOpeners ? block.view : window.view, isOpeners ? "(W.location.href='\(address)',1)" : "(location.href='\(address)',1)")
            await arrives(window, "/next")
            XCTAssertTrue(window.view.hasKeyboard, note)
            XCTAssertFalse(window.view.handover.awaitsClick, note)
        }
    }

    // MARK: where a window goes as little as a page

    func testAWindowGoesNowhereAPageMayNot() async throws {
        let (r, block, window) = try await pair(), local = try server(), port = local.url("/two")
        for (address, isTold) in [(port, true), ("http://10.0.0.1/two", true), ("http://192.168.1.1/two", true), ("http://localhost/two", true), ("http://[::1]/two", true), ("file:///etc/hosts", false),
                                  ("mailto:a@b.test", true), ("data:text/html,x", true), ("blob:\(Self.there)/0", true), (Self.there + "/file", false)] {
            _ = await js(window.view, "(location.href='\(address)',1)")
            if isTold {
                let host = address == port ? "127.0.0.1" : nil
                let isRefused = await until { host.map { window.blockedHost == $0 } ?? (window.blockedHost != nil) }
                XCTAssertTrue(isRefused, "\(address): \(window.blockedHost ?? "nothing")")
            }
            _ = await js(block.view, "(W.location.href='\(address)',1)")
        }
        _ = await js(block.view, "(W.location.href='javascript:document.title=String(1)',1)")
        await settle()
        XCTAssertEqual(window.view.title, "/login")
        XCTAssertEqual(WebAddress.host(of: try XCTUnwrap(window.view.url)), "www.login.test")
        XCTAssertEqual(local.requests.count, 0)
        XCTAssertEqual(r.server.saw("/two"), 0)
        XCTAssertTrue(block.window === window)
    }

    /// As in the page: only for the person's own press, in this very view.
    func testAFileFieldOfAWindowAsksOnlyForThePersonsPressInIt() async throws {
        let (r, block, window) = try await pair(), was = (WebFilePanel.show, WebFilePanel.isOnScreen), shown = WebBox(0)
        addTeardownBlock { @MainActor in
            block.close()
            (WebFilePanel.show, WebFilePanel.isOnScreen) = was
        }
        WebFilePanel.show = { _, _, _ in shown.value += 1; return {} }
        WebFilePanel.isOnScreen = { _ in true }
        try press(block.view)   // in the page beside it
        _ = await js(window.view, "(document.getElementById('f').click(),1)")   // WebKit takes this for a press
        await settle()
        XCTAssertEqual(shown.value, 0)
        time += 1
        try press(window.view)
        _ = await js(window.view, "(document.getElementById('f').click(),1)")
        let isAsked = await until { shown.value == 1 }
        XCTAssertTrue(isAsked)
        XCTAssertTrue(r.view === block.view)
    }
}
