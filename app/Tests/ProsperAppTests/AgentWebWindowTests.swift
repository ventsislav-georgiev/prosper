import AppKit
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// #3265: the window of a page over that page, in the real pane with real pages of the row's own server; every name is made up. No window of the
/// rows is on screen or key, events are made and handed to a view.
@MainActor final class AgentWebWindowTests: WebBlockTestCase {
    private nonisolated static let there = "http://www.login.test"
    private let base = AgentWindowD1Tests()
    private var restore: [@MainActor () -> Void] = [], shown: AgentWindowModel?, windows: [NSWindow] = [], said: [String] = []
    private var time: TimeInterval = 0
    private var pages: AgentWebPages { AgentWebPages.shared }

    override func setUp() async throws {
        try await super.setUp()
        _ = ThemeStore.shared
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        let hand = (WebHandover.now, WebHandover.doubleClick, AgentWebWindowView.now, AgentWebWindowView.pause), center = AgentWebKeys.center, announce = RecorderView.announce
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
            (WebHandover.now, WebHandover.doubleClick, AgentWebWindowView.now, AgentWebWindowView.pause) = hand
            (AgentWebKeys.center, RecorderView.announce) = (center, announce)
            WebWindow.isOn = false
        }]
        (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale, WebWindow.isOn) = (true, 1, true)
        AgentWebKeys.center = NotificationCenter()
        RecorderView.announce = { [unowned self] in self.said.append($0) }
        time = ProcessInfo.processInfo.systemUptime
        WebHandover.now = { [unowned self] in self.time }
        WebHandover.doubleClick = { 0.2 }
        AgentWebWindowView.now = { [unowned self] in self.time }
        AgentWebWindowView.pause = { 0.5 }
        ControlSessions.model = { [unowned self] in self.shown }
        ControlSessions.windowOpen = { [unowned self] in self.shown != nil }
        ControlSessions.islandStore = { [unowned self] in self.shown?.store }
    }

    override func tearDown() async throws {
        pages.engine?.closeAll()
        windows.forEach { $0.contentView = nil }
        windows = []
        shown?.close()
        shown = nil
        restore.forEach { $0() }
        restore = []
        try await super.tearDown()
    }

    // MARK: the rig

    @MainActor private struct Rig {
        let m: AgentWindowModel, win: AgentsNSWindow, host: NSView, server: WebTestServer, engine: AgentWebBlocks, ids: [String]
        let terminal: InputRecorder, nap: WebBox<CheckedContinuation<Void, Never>?>
        var id: String { ids.first ?? "" }
        var keys: AgentWebKeys? { win.webKeys }
        @MainActor var block: WebBlock? { engine.blocks.blocks[id] }
        @MainActor var page: WebBlockView? { block?.view }
        @MainActor var window: WebBlockView? { block?.window?.view }
        @MainActor var sheet: AgentWebWindowView? { window?.superview as? AgentWebWindowView }
    }

    private nonisolated static func page(_ path: String) -> String {
        """
        <!doctype html><title>page</title><button id=l style="position:fixed;inset:0;width:100%;height:100%" onclick="sign()">x</button>
        <script>var W=null,LOG=[],TICKS=0;setInterval(()=>TICKS++,50);
        function sign(){W=window.open('\(path)','w','width=200,height=100,left=5,top=5')}
        ['mousedown','mousemove','keydown'].forEach(t=>addEventListener(t,e=>LOG.push(t),true));</script>
        """
    }
    /// #3708: a page whose key opens the window, and two whose frame has the button: of another site, and of the page's own.
    private nonisolated static func other(_ name: String, _ path: String) -> String? {
        func framed(_ host: String) -> String {
            "<!doctype html><title>framed</title><iframe src='http://\(host)/page' onload='window.READY=1' style='position:fixed;inset:0;width:100%;height:100%;border:0'></iframe>"
        }
        return switch name {
        case "/keys": "<!doctype html><title>keys</title><script>addEventListener('keydown',()=>{window.open('\(path)','w')},true)</script>"
        case "/framed": framed("www.login.test")
        case "/framed-own": framed("login.example.test")
        default: nil
        }
    }
    private nonisolated static func answer(_ q: WebTestServer.Request, _ path: String) -> WebTestServer.Reply? {
        if q.path == "/slow" { return nil }
        if let html = other(q.path, path) { return .init(type: "text/html", body: html) }
        let body = q.path == "/page" ? page(path) : "<!doctype html><title>\(q.path)</title><input id=i autofocus><script>var LOG=[];addEventListener('keydown',e=>LOG.push(e.key),true)</script>"
        return .init(type: "text/html", body: body)
    }

    /// The browser pane of "api" with `count` pages, the first in front. `press`: how a window was opened, unless the block itself says it (`real`).
    private func rig(_ path: String = there + "/login", count: Int = 1, press: AgentWebWindow.Opening.Press? = .click, real: Bool = false, first: String = "/page", line: UInt = #line) async throws -> Rig {
        pages.engine?.closeAll()
        shown?.close()
        AgentWebPages.shared = AgentWebPages()
        pages.isOn = { true }
        let site = try server { q, done in if let own = Self.answer(q, path) { done(own) } }
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(site.proxy), host: $0) }
        let suite = base.layoutSuite(), l = base.paneLayout([base.paneTarget("api"), PaneTarget.web(dir: "/tmp/dch-test", name: "api")])
        suite.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        let m = base.windowModel(base.store([base.session("api", .idle)]), layouts: suite)
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.setVisible(true)
        shown = m
        pages.attach(m)
        let (win, host) = base.focusWindow(m)
        win.raise = { _ in }
        windows.append(win)
        var ids: [String] = []
        for n in 0..<count {
            guard case .object(let o) = try await command("web.open", ["url": .string(Self.internet + (n == 0 ? first : "/other"))]), case .string(let id)? = o["block"] else {
                XCTFail("no block", line: line)
                throw ControlError("no block")
            }
            ids.append(id)
        }
        let engine = try XCTUnwrap(pages.engine as? AgentWebBlocks, line: line)
        if !real { engine.opening = { _ in .init(press: press) } }
        let terminal = InputRecorder(frame: NSRect(x: 0, y: 0, width: 5, height: 5)), nap = WebBox<CheckedContinuation<Void, Never>?>(nil)
        host.addSubview(terminal)
        win.webKeys?.nap = { _ in await withCheckedContinuation { nap.value = $0 } }
        addTeardownBlock { @MainActor in nap.value?.resume(); nap.value = nil }
        let r = Rig(m: m, win: win, host: host, server: site, engine: engine, ids: ids, terminal: terminal, nap: nap)
        let isThere = await until {
            self.draws(r)
            return r.page?.isDescendant(of: host) == true && r.page?.isHidden == false && (r.page?.frame.width ?? 0) > 100
        }
        XCTAssertTrue(isThere, "the page is in its pane", line: line)
        if let page = r.page { quiet(page) }
        if let web = m.layout.order.last { m.focusPane(web) }
        return r
    }
    private func command(_ name: String, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        var r = ControlRegistry.standard()
        r.from = "api"
        return try await XCTUnwrap(r.commands[name]?.runAsync)(r, args)
    }
    private func quiet(_ view: WebBlockView) {
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
    }
    private func draws(_ r: Rig) {
        pages.refresh()
        base.settle(r.host)
    }
    private func tab(_ r: Rig) -> AgentWebPages.Tab? { pages.pages[base.paneKey("api")]?.tabs.first { $0.id == r.id } }

    private func mouse(_ type: NSEvent.EventType, _ view: NSView, _ r: Rig) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), modifierFlags: [], timestamp: time,
                           windowNumber: r.win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
    }
    /// The person's click in a page: AppKit gives it the keyboard, if the window lets it, and then the press.
    private func clicks(_ view: WebBlockView, _ r: Rig) {
        let down = mouse(.leftMouseDown, view, r)
        r.keys?.clicking(down) {
            _ = r.win.makeFirstResponder(view)
            view.mouseDown(with: down)
        }
        view.mouseUp(with: mouse(.leftMouseUp, view, r))
    }
    private func types(_ view: WebBlockView, _ r: Rig) {
        view.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: r.win.windowNumber, context: nil, characters: "x",
                                            charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7)!)
    }
    private func page(_ view: WebBlockView?, is title: String, line: UInt = #line) async {
        let isThere = await until { view?.title == title && view?.isLoading == false }
        XCTAssertTrue(isThere, "\(title): \(view?.title ?? "none")", line: line)
    }
    private func has(_ r: Rig, _ view: NSView?) -> Bool { view != nil && r.win.firstResponder === view }
    private var nobody: (Rig) -> Bool { { $0.win.firstResponder === $0.win } }

    /// The person clicks in the page and its window lies over it, past the time in which it takes no press. `keys`: the page has the keyboard.
    private func opened(_ r: Rig, keys: Bool = true, title: String? = "/login", line: UInt = #line) async throws -> WebBlockView {
        let page = try XCTUnwrap(r.page, line: line)
        time += 10
        if keys { clicks(page, r) } else {
            page.mouseDown(with: mouse(.leftMouseDown, page, r))
            page.mouseUp(with: mouse(.leftMouseUp, page, r))
        }
        let isMade = await until { r.window != nil }
        XCTAssertTrue(isMade, "no window", line: line)
        let window = try XCTUnwrap(r.window, line: line)
        quiet(window)
        draws(r)
        XCTAssertTrue(r.sheet?.isHidden == false, "no sheet", line: line)
        if let title { await self.page(window, is: title, line: line) }
        draws(r)
        time += 10
        return window
    }
    /// The half second is over.
    private func pauses(_ r: Rig, line: UInt = #line) async {
        let waits = await until(.seconds(5)) { r.nap.value != nil }
        XCTAssertTrue(waits, "nothing waits", line: line)
        r.nap.value?.resume()
        r.nap.value = nil
    }
    private func assertGone(_ r: Rig, _ note: String, line: UInt = #line) {
        XCTAssertTrue(r.block?.window == nil, note, line: line)
        XCTAssertFalse((r.page?.superview?.subviews ?? []).contains { $0 is AgentWebWindowView && !$0.isHidden }, "\(note): the sheet is there", line: line)
    }

    // MARK: 1, 4 and 6: the sheet, and what its line says

    func testTheSheetLiesOverThePageAndSaysWhatIsOnScreen() async throws {
        let r = try await rig(Self.there + "/slow"), page = try XCTUnwrap(r.page), place = page.frame
        XCTAssertTrue(tab(r)?.window == nil && r.sheet == nil)
        let window = try await opened(r, title: nil), sheet = try XCTUnwrap(r.sheet), all = try XCTUnwrap(r.win.contentView)
        let isOnItsWay = await until { r.server.requests.contains { $0.path == "/slow" } }   // before that nothing loads, and the line says an empty window
        XCTAssertTrue(isOnItsWay)
        draws(r)
        XCTAssertEqual(tab(r)?.window?.address, "", "asked for and not on screen")
        XCTAssertEqual(tab(r)?.window?.spoken, "Loading\u{2026}, opened by page.example.test")
        XCTAssertEqual(sheet.frame, page.superview?.bounds)
        XCTAssertEqual(page.frame, place, "the page keeps its size")
        XCTAssertFalse(page.isHidden, "it goes on")
        XCTAssertEqual(window.frame, NSRect(x: 0, y: 0, width: sheet.bounds.width, height: sheet.bounds.height - AgentWebWindowLine.height), "the asked size does not count")
        for (x, y) in [(0.02, 0.02), (0.98, 0.02), (0.5, 0.5), (0.02, 0.98), (0.98, 0.98)] {
            let at = sheet.convert(NSPoint(x: sheet.bounds.width * x, y: sheet.bounds.height * y), to: nil)
            let hit = (all.superview ?? all).hitTest(at)
            XCTAssertFalse(hit?.isDescendant(of: page) == true, "\(x) \(y)")
            if y < 0.9 { XCTAssertTrue(hit?.isDescendant(of: window) == true, "\(x) \(y): \(String(describing: hit))") }
        }
        _ = await js(page, "(W.location.href='\(Self.there)/login',1)")
        await self.page(window, is: "/login")
        draws(r)
        XCTAssertEqual(tab(r)?.window?.host, "www.login.test")
        XCTAssertEqual(tab(r)?.window?.isSecure, false)
        // As WebKit has the name, so a look-alike letter is seen.
        _ = await js(window, "(location.href='http://b\u{fc}cher.login.test/next',1)")
        await self.page(window, is: "/next")
        draws(r)
        XCTAssertEqual(tab(r)?.window?.host, "xn--bcher-kva.login.test")
        _ = await js(window, "(location.href='\(Self.there)/login',1)")
        await self.page(window, is: "/login")
        draws(r)
        // Another address is asked for and never answers: the old page is on screen, and so is its name.
        _ = await js(window, "(location.href='http://www.third.test/slow',1)")
        let isAsked = await until { r.server.requests.filter { $0.path == "/slow" }.count == 2 }
        XCTAssertTrue(isAsked)
        for _ in 0..<3 { draws(r) }
        XCTAssertEqual(tab(r)?.window?.host, "www.login.test")
        XCTAssertTrue(r.sheet === sheet && !sheet.isHidden, "a refresh takes nothing away")
        XCTAssertEqual(said.filter { $0.hasPrefix(AgentWebWindow.openText) }.count, 4, "each new name once: \(said)")
    }

    func testAnEmptyWindowHasNoName() async throws {
        let r = try await rig("")
        _ = try await opened(r, title: nil)
        let isEmpty = await until { self.draws(r); return self.tab(r)?.window?.isLoading == false }
        XCTAssertTrue(isEmpty)
        _ = await js(r.page, "(W.document.write('<title>www.bank.test</title>'),1)")
        draws(r)
        XCTAssertEqual(tab(r)?.window?.spoken, "Empty window of page.example.test")
        XCTAssertNil(tab(r)?.window?.host)
    }

    // MARK: 9: each end

    func testEachEndTakesTheSheetAwayInTheSameMoment() async throws {
        let ends: [(String, @MainActor (Rig, AgentWebPages) -> Void)] = [
            ("the page", { r, _ in r.window?.evaluateJavaScript("window.close()", completionHandler: nil) }),
            ("its line", { r, pages in pages.closeWindow(of: r.id) }),
            ("twice", { r, pages in r.block?.closesWindow(.closed); pages.closeWindow(of: r.id); r.block?.closesWindow() }),
            ("an address", { r, pages in pages.reload(r.id) }),
        ]
        for (name, end) in ends {
            for had in [true, false] {
                let note = "\(name) \(had)", r = try await rig(press: nil), window = try await opened(r), sheet = try XCTUnwrap(r.sheet)
                if had { clicks(window, r) } else { XCTAssertTrue(r.win.makeFirstResponder(r.terminal)) }
                XCTAssertEqual(has(r, window), had, note)
                weak var old: WebBlockView? = window
                end(r, pages)
                let isOver = await until { r.block?.window == nil }
                XCTAssertTrue(isOver, note)
                XCTAssertTrue(sheet.isHidden || sheet.superview == nil, "\(note): at once, before anything is drawn")
                draws(r)
                assertGone(r, note)
                let isBack = await until(.seconds(had ? 10 : 1)) { self.draws(r); return self.has(r, r.page) }
                XCTAssertEqual(isBack, had, "\(note): \(String(describing: r.win.firstResponder))")
                if !had { XCTAssertTrue(has(r, r.terminal), note) }
                _ = old
            }
        }
    }

    func testTheTabAndItsPaneTakeTheWindowAlong() async throws {
        for byTab in [true, false] {
            let r = try await rig(count: 2, press: nil)
            weak var window: WebBlockView?
            weak var sheet: AgentWebWindowView?
            do {
                window = try await opened(r)
                sheet = r.sheet
            }
            // Behind another tab it is there and hidden.
            let second = try XCTUnwrap(r.ids.last)
            pages.select(second)
            base.settle(r.host)
            XCTAssertEqual(sheet?.isHiddenOrHasHiddenAncestor, true)
            XCTAssertTrue(r.block?.window != nil)
            pages.select(r.id)
            base.settle(r.host)
            XCTAssertEqual(sheet?.isHiddenOrHasHiddenAncestor, false)
            if byTab { pages.close(r.id) } else if let pane = r.m.layout.order.last { r.m.closePane(pane) }
            XCTAssertTrue(r.block == nil, "\(byTab)")
            let isFreed = await until { self.draws(r); return window == nil && sheet == nil }
            XCTAssertTrue(isFreed, "\(byTab): something holds it")
            XCTAssertFalse(r.host.subviews.contains { $0 is AgentWebWindowView })
        }
    }

    /// Down in the window, then that goes: the page below gets no half of the click.
    func testAWindowThatGoesInTheMiddleOfAClick() async throws {
        let r = try await rig(press: nil), window = try await opened(r), page = try XCTUnwrap(r.page)
        _ = await js(page, "(LOG.length=0,addEventListener('mouseup',()=>LOG.push('up'),true),addEventListener('click',()=>LOG.push('click'),true),1)")
        window.mouseDown(with: mouse(.leftMouseDown, window, r))
        pages.closeWindow(of: r.id)
        page.mouseUp(with: mouse(.leftMouseUp, page, r))
        draws(r)
        await settle()
        let log = await js(page, "LOG.join(' ')")
        XCTAssertEqual(log, "")
        assertGone(r, "")
    }

    // MARK: 7: the page below

    func testThePageBelowGoesOnAndGetsNothing() async throws {
        let r = try await rig(press: nil), page = try XCTUnwrap(r.page)
        pages.asks[r.id] = AgentWebAsk()
        pages.startPick(r.id)
        XCTAssertNotNil(pages.asks[r.id]?.picks)
        let areas = AgentWebPickView.mouseAreas(of: page).count
        _ = page   // the press of a page that is picked from does not reach it, so the click is handed to the page
        let window = try await opened(r, keys: false)
        XCTAssertNil(pages.asks[r.id]?.picks, "the pick is over")
        pages.startPick(r.id)
        XCTAssertNil(pages.asks[r.id]?.picks, "and none begins")
        XCTAssertEqual(AgentWebPickView.mouseAreas(of: page).count, 0, "no move of the mouse")
        XCTAssertTrue(page.isAccessibilityHidden())
        let sheet = try XCTUnwrap(r.sheet), pane = try XCTUnwrap(sheet.superview)
        sheet.removeFromSuperview()
        XCTAssertFalse(page.isAccessibilityHidden(), "a pane that went leaves the page as it was")
        pane.addSubview(sheet)
        XCTAssertTrue(page.isAccessibilityHidden(), "back, and nothing drew the pane")
        XCTAssertEqual(AgentWebPickView.mouseAreas(of: page).count, 0)
        sheet.removeFromSuperview()
        page.removeFromSuperview()
        pane.addSubview(sheet)
        XCTAssertFalse(page.isAccessibilityHidden(), "the page is in another pane by now")
        sheet.removeFromSuperview()
        pane.addSubview(page)
        pane.addSubview(sheet)
        XCTAssertTrue(page.isAccessibilityHidden())
        draws(r)
        XCTAssertTrue(page.isAccessibilityHidden())
        let before = Int(await js(page, "TICKS")) ?? 0
        let goesOn = await until { (Int(await self.js(page, "TICKS")) ?? 0) > before }
        XCTAssertTrue(goesOn)
        XCTAssertFalse(r.keys?.give() == true, "the pane gives the keyboard to neither")
        XCTAssertFalse(has(r, page) || has(r, window))
        pages.closeWindow(of: r.id)
        draws(r)
        XCTAssertFalse(page.isAccessibilityHidden())
        XCTAssertEqual(AgentWebPickView.mouseAreas(of: page).count, max(areas, 2), "they are back")
        XCTAssertTrue(r.keys?.give() == true)
        XCTAssertTrue(has(r, page))
    }

    // MARK: 8: the keyboard

    func testTheKeyboardGoesAlongOnlyAfterThePersonsClick() async throws {
        for press in [AgentWebWindow.Opening.Press.click, .key, .agent, nil] {
            for had in [true, false] where press == .click || had {
                let note = "\(String(describing: press)) \(had)", r = try await rig(press: press)
                if !had { XCTAssertTrue(r.win.makeFirstResponder(r.terminal)) }
                let window = try await opened(r, keys: had)
                XCTAssertFalse(has(r, r.page), "\(note): the page lost it")
                XCTAssertFalse(has(r, window), "\(note): not yet")
                XCTAssertEqual(r.keys?.isQuiet, had, note)
                if press == .click, had {
                    await pauses(r)
                    let came = await until { self.has(r, window) }
                    XCTAssertTrue(came, note)
                    XCTAssertEqual(r.keys?.isQuiet, false, note)
                } else {
                    for _ in 0..<5 { await Task.yield(); draws(r) }
                    XCTAssertTrue(r.nap.value == nil, "\(note): nothing waits")
                    XCTAssertFalse(has(r, window), note)
                    if !had { XCTAssertTrue(has(r, r.terminal), note) }
                }
            }
        }
    }

    /// #3708: the same with what the block itself saw: the press, and nothing the page says of it.
    func testTheBlockSaysWhoPressed() async throws {
        for what in ["click", "key", "agent", "nobody"] {
            let r = try await rig(real: true, first: what == "key" ? "/keys" : "/page"), page = try XCTUnwrap(r.page, what)
            await self.page(page, is: what == "key" ? "keys" : "page")
            var window: WebBlockView?
            switch what {
            case "click": window = try await opened(r)
            case "key":   // after a click that opened nothing
                time += 10
                clicks(page, r)
                XCTAssertTrue(has(r, page), "nothing to take along")
                types(page, r)
            case "agent":
                guard case .object(let seen) = try await command("web.snapshot", ["block": .string(r.id)]), case .array(let nodes)? = seen["nodes"],
                      case .object(let button)? = nodes.first(where: { if case .object(let o) = $0 { o["label"] == .string("x") } else { false } }), let ref = button["ref"] else { return XCTFail("no button") }
                _ = try await command("web.click", ["block": .string(r.id), "ref": ref])
            default:
                // A script of the app counts as a press for WebKit, so the app is asked.
                let none = await js(page, "(sign(),W===null)")
                XCTAssertTrue(["true", "1"].contains(none), none)
            }
            if what != "nobody", window == nil {
                let isMade = await until { r.window != nil }
                XCTAssertTrue(isMade, what)
                window = r.window
            }
            draws(r)
            let want: AgentWebWindow.Opening.Press? = ["click": .click, "key": .key, "agent": .agent][what]
            XCTAssertEqual(tab(r)?.window?.opening, want.map { .init(press: $0) }, what)
            XCTAssertEqual(tab(r)?.window?.spoken.contains("Claude") ?? false, what == "agent", what)
            if what == "click" {
                await pauses(r)
                let came = await until { self.has(r, window) }
                XCTAssertTrue(came, what)
            } else {
                for _ in 0..<5 { await Task.yield(); draws(r) }
                XCTAssertTrue(r.nap.value == nil, "\(what): nothing waits")
                XCTAssertFalse(has(r, window), what)
            }
        }
    }

    /// #3708: a frame is named by its origin, and only when it is of another site than the page.
    func testAForeignFrameThatOpenedItIsNamed() async throws {
        for (first, frame) in [("/framed", "www.login.test" as String?), ("/framed-own", nil)] {
            let r = try await rig(real: true, first: first), page = try XCTUnwrap(r.page)
            let isThere = await until { await self.js(page, "window.READY") == "1" }
            XCTAssertTrue(isThere, "\(first): no frame")
            _ = try await opened(r)
            XCTAssertEqual(tab(r)?.window?.opening, .init(press: .click, frame: frame), first)
            XCTAssertEqual(tab(r)?.window?.openedBy, frame.map { "opened by \($0) in page.example.test" } ?? "opened by page.example.test", first)
        }
    }

    /// The person did something else in that half second, or the window is gone by then, or they came back from another app.
    func testTheKeyboardGoesNowhereWhenThingsMovedOn() async throws {
        for what in ["terminal", "closed", "away"] {
            let r = try await rig(press: what == "away" ? .agent : .click), window = try await opened(r)
            switch what {
            case "terminal": XCTAssertTrue(r.win.makeFirstResponder(r.terminal))
            case "closed":
                pages.closeWindow(of: r.id)
                draws(r)
            default:
                AgentWebKeys.center.post(name: NSApplication.didResignActiveNotification, object: nil)
                r.keys?.windowCame()
            }
            if what != "away" { await pauses(r) }
            for _ in 0..<5 { await Task.yield(); draws(r) }
            XCTAssertFalse(has(r, window), what)
            XCTAssertEqual(has(r, r.terminal), what == "terminal", what)
            if what == "closed" { XCTAssertFalse(has(r, r.page), "the window never had it") }
        }
    }

    func testAClickMeantForThePageGivesTheWindowNoKeyboard() async throws {
        let r = try await rig(press: nil), window = try await opened(r)
        time -= 9.6
        clicks(window, r)
        XCTAssertFalse(has(r, window))
        time += 0.2
        clicks(window, r)
        XCTAssertTrue(has(r, window))
    }

    func testTheOpenersMoveTakesTheKeyboardUntilTheNextClickAndTheWindowsOwnDoesNot() async throws {
        for byOpener in [true, false] {
            let r = try await rig(press: nil), window = try await opened(r)
            clicks(window, r)
            types(window, r)
            let host = "http://www.third.test"
            if byOpener { _ = await js(r.page, "(W.location.href='\(host)/next',1)") } else { _ = await js(window, "(location.href='\(host)/next',1)") }
            await page(window, is: "/next")
            draws(r)
            XCTAssertEqual(tab(r)?.window?.host, "www.third.test")
            XCTAssertEqual(has(r, window), !byOpener, "\(byOpener)")
            guard byOpener else { continue }
            XCTAssertTrue(nobody(r))
            XCTAssertEqual(r.keys?.isQuiet, true, "what they go on typing goes nowhere")
            XCTAssertFalse(r.keys?.give() == true, "nor does the pane give it back")
            time += 10
            clicks(window, r)
            XCTAssertTrue(has(r, window))
            XCTAssertEqual(r.keys?.isQuiet, false)
        }
    }
}

/// #3265: the words and the look, on the stub engine.
@MainActor final class AgentWebWindowLookTests: XCTestCase {
    private let base = AgentWindowD1Tests()
    private var pages: AgentWebPages { AgentWebPages.shared }
    private var stub: StubEngine?, shown: AgentWindowModel?, windows: [NSWindow] = [], said: [String] = [], frames: [String: CGRect] = [:]
    private var restore: [@MainActor () -> Void] = []
    private static let tail = "." + Array(repeating: "abcdefghij", count: 22).joined(separator: ".") + ".evil.example"

    /// A page to look at; it knows nothing of the network.
    private final class Sheet: NSView {
        let words: String
        init(_ words: String) { self.words = words; super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600)) }
        required init?(coder: NSCoder) { nil }
        override func draw(_ dirty: NSRect) {
            NSColor.white.setFill()
            bounds.fill()
            (words as NSString).draw(at: NSPoint(x: 20, y: bounds.height - 40), withAttributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black])
        }
    }

    override func setUp() async throws {
        _ = ThemeStore.shared
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        let look = (ThemeRuntime.palette, ThemeRuntime.increaseContrast), announce = RecorderView.announce
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
            (ThemeRuntime.palette, ThemeRuntime.increaseContrast) = look
            RecorderView.announce = announce
            AgentPaneArea.probe = nil
        }]
        (AgentPaneLayout.splitsEnabled, ThemeRuntime.scale, ThemeRuntime.palette, ThemeRuntime.increaseContrast) = (true, 1, .default, false)
        RecorderView.announce = { [unowned self] in self.said.append($0) }
        AgentWebPages.shared = AgentWebPages()
        pages.isOn = { true }
        pages.listedDirs = { ["/tmp/dch-test"] }
        pages.makeEngine = { [unowned self] in
            let engine = StubEngine($0)
            self.stub = engine
            return engine
        }
        ControlSessions.model = { [unowned self] in self.shown }
        ControlSessions.windowOpen = { [unowned self] in self.shown != nil }
        ControlSessions.islandStore = { [unowned self] in self.shown?.store }
    }

    override func tearDown() async throws {
        pages.engine?.closeAll()
        windows.forEach { $0.contentView = nil }
        windows = []
        shown?.close()
        shown = nil
        restore.forEach { $0() }
        restore = []
    }

    private func opened() async throws -> (m: AgentWindowModel, pane: UUID, id: String) {
        let m = base.windowModel(base.store([base.session("api", .idle)]), layouts: base.layoutSuite())
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.adopt(base.paneLayout([base.paneTarget("api")]))
        m.setVisible(true)
        shown = m
        pages.attach(m)
        var r = ControlRegistry.standard()
        r.from = "api"
        guard case .string(let id) = try await XCTUnwrap(r.commands["web.open"]?.runAsync)(r, ["url": .string("https://app.example.test")]) else { throw ControlError("no block") }
        stub?.views[id] = Sheet("The page below")
        stub?.states[id] = StubEngine.state("Claude", address: "https://app.example.test")
        pages.refresh()
        return (m, try XCTUnwrap(m.layout.pane(showing: .web(dir: "/tmp/dch-test", name: "api"))), id)
    }

    private func hosted(_ m: AgentWindowModel, _ pane: UUID, _ size: CGSize, dark: Bool = true) -> (win: NSWindow, view: NSView) {
        frames = [:]
        AgentPaneArea.probe = { [unowned self] in self.frames[$0] = $2 }
        let (win, host) = AXTreeSupport.hosted(AgentWebPane(pages: pages, model: m, pane: pane, session: base.paneKey("api"), title: "api", ended: false, focused: false, compact: true)
            .environment(\.agentPaneID, pane).environment(\._accessibilityReduceMotion, true), size)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        windows.append(win)
        base.settle(host)
        return (win, host)
    }

    private func put(_ window: AgentWebWindow?, _ id: String, _ page: Sheet = Sheet("The window\u{2019}s page")) {
        stub?.windowViews[id] = window == nil ? nil : page
        stub?.windows[id] = window
        pages.refresh()
    }
    private func window(_ address: String, loading: Bool = false, back: Bool = false, _ opening: AgentWebWindow.Opening = .init()) -> AgentWebWindow {
        AgentWebWindow(view: ObjectIdentifier(self), address: address, isLoading: loading, canGoBack: back, opener: "app.example.test", opening: opening)
    }
    private func picture(_ view: NSView, _ part: CGRect? = nil) throws -> NSBitmapImageRep {
        base.settle(view)
        let area = part ?? view.bounds, rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: area))
        view.cacheDisplay(in: area, to: rep)
        return rep
    }

    // MARK: the words

    func testWhoOpenedIt() {
        let site = "https://accounts.login.test"
        XCTAssertEqual(window(site).spoken, "accounts.login.test, opened by app.example.test")
        XCTAssertEqual(window("http://accounts.login.test:8080").spoken, "accounts.login.test:8080, Not secure, opened by app.example.test")
        XCTAssertEqual(window(site, .init(press: .click, frame: "ads.example")).spoken, "accounts.login.test, opened by ads.example in app.example.test")
        XCTAssertEqual(window(site, .init(press: .agent)).spoken, "accounts.login.test, opened by Claude\u{2019}s click in app.example.test")
        XCTAssertEqual(window(site, .init(press: .agent, frame: "ads.example")).spoken, "accounts.login.test, opened by Claude\u{2019}s click on ads.example in app.example.test")
        XCTAssertEqual(window("", loading: true).spoken, "Loading\u{2026}, opened by app.example.test")
        XCTAssertEqual(window("").spoken, "Empty window of app.example.test")
        XCTAssertEqual(window("", .init(press: .agent)).spoken, "Empty window of app.example.test, opened by Claude\u{2019}s click in app.example.test")

        XCTAssertNil(window("").host)
    }

    func testACrashAndAPageThatWasEnded() async throws {
        let (m, pane, id) = try await opened(), (_, view) = hosted(m, pane, CGSize(width: 560, height: 460)), key = base.paneKey("api")
        var now = ContinuousClock.now
        pages.clock = { now }
        func words() -> String? { pages.pages[key]?.tabs.first?.windowWords }
        put(window("https://a.test"), id)
        XCTAssertEqual(words(), "Window open")
        put(nil, id)
        XCTAssertNil(words(), "an end like any other")
        stub?.states[id] = StubEngine.state("", address: "", crashed: true)
        now += .seconds(1)
        pages.refresh()
        XCTAssertEqual(words(), "The window crashed")
        XCTAssertEqual(said.last, "The window crashed")
        now += .seconds(60)
        pages.refresh()
        XCTAssertEqual(words(), "The window crashed", "until a page is there")
        stub?.states[id] = StubEngine.state("Claude", address: "https://app.example.test")
        pages.refresh()
        XCTAssertNil(words())
        // Long after the window: the page's own crash.
        stub?.states[id] = StubEngine.state("", address: "", crashed: true)
        pages.refresh()
        XCTAssertNil(words())
        // Ended after a hang: a view without a page.
        stub?.states[id] = StubEngine.state("Claude", address: "https://app.example.test")
        pages.refresh()
        base.settle(view)
        XCTAssertNil(frames["webEmptied"])
        stub?.states[id] = StubEngine.state("", address: "")
        pages.refresh()
        base.settle(view)
        XCTAssertNotNil(frames["webEmptied"])
    }

    /// The page's own buttons close the window before they do anything.
    func testWhatLeadsThePageElsewhereClosesTheWindow() async throws {
        let (_, _, id) = try await opened()
        put(window("https://a.test"), id)
        pages.reload(id)
        XCTAssertEqual(stub?.didWindow, ["close \(id)"])
        XCTAssertTrue(pages.pages[base.paneKey("api")]?.tabs.first?.window == nil)
        let isReloaded = Date().addingTimeInterval(5)
        while stub?.reloads.isEmpty == true, Date() < isReloaded { await Task.yield() }
        XCTAssertEqual(stub?.reloads, [id])
    }

    // MARK: the line

    /// The end of a name that is too long is what is seen: two that differ at their front look the same, two that differ at their end do not.
    func testALongNameIsCutAtItsFront() async throws {
        let (m, pane, id) = try await opened()
        for size in [PaneLayout.minimumPane, CGSize(width: 1100, height: 600)] {
            var lines: [Data?] = []
            for host in ["accounts.login" + Self.tail, "www.anothern" + "ame" + Self.tail, "accounts.login" + Self.tail.replacingOccurrences(of: "evil", with: "good")] {
                XCTAssertLessThanOrEqual(host.count, 300)
                put(nil, id)
                put(window("https://" + host, back: true), id)
                let (win, view) = hosted(m, pane, size), line = try XCTUnwrap(frames["webWindowLine"]), name = try XCTUnwrap(frames["webWindowHost"]), close = try XCTUnwrap(frames["webWindowClose"])
                XCTAssertLessThanOrEqual(name.maxX, close.minX, "\(size)")
                XCTAssertGreaterThan(name.width, size.width * 0.6, "\(size): what it has is the name's")
                XCTAssertNil(frames["webWindowBack"], "\(size): Back went before the name was cut")
                XCTAssertNil(frames["webWindowOpener"], "\(size)")
                XCTAssertNotNil(frames["webWindowWords"], "\(size)")
                XCTAssertTrue((frames["web"] ?? .null).insetBy(dx: -0.5, dy: -0.5).contains(line), "\(size)")
                lines.append(try picture(view, CGRect(x: name.minX, y: view.isFlipped ? name.minY : view.bounds.height - name.maxY, width: name.width, height: name.height)).tiffRepresentation)
                win.contentView = nil
            }
            XCTAssertEqual(lines.count, 3)
            XCTAssertTrue(lines.first == lines.dropFirst().first, "\(size): the front is cut")
            XCTAssertFalse(lines.first == lines.last, "\(size): the end is there")
        }
    }

    func testWhoOpenedItGoesBeforeBack() async throws {
        let (m, pane, id) = try await opened()
        put(window("https://accounts.login.test", back: true, .init(press: .agent, frame: "ads.example")), id)
        var seen: [Bool] = []
        for width in [1100.0, 340] {
            let (win, _) = hosted(m, pane, CGSize(width: width, height: 400))
            XCTAssertNotNil(frames["webWindowBack"], "\(width)")
            seen.append(frames["webWindowOpener"] != nil)
            win.contentView = nil
        }
        XCTAssertEqual(seen, [true, false])
    }

    /// Nothing of it is there without a window, and the pane is the same again after one.
    func testWithoutAWindowNothingIsThere() async throws {
        let (m, pane, id) = try await opened(), (_, view) = hosted(m, pane, CGSize(width: 700, height: 460)), page = try XCTUnwrap(stub?.views[id])
        let before = try picture(view).tiffRepresentation, place = page.frame, line = frames["webLine"], parts = Set(frames.keys)
        XCTAssertFalse(parts.contains { $0.hasPrefix("webWindow") }, "\(parts)")
        XCTAssertFalse(page.superview?.subviews.contains { $0 is AgentWebWindowView } == true)
        put(window("https://a.test"), id)
        XCTAssertFalse(try picture(view).tiffRepresentation == before)
        XCTAssertEqual(page.frame, place)
        pages.closeWindow(of: id)
        XCTAssertTrue(try picture(view).tiffRepresentation == before)
        XCTAssertEqual(frames["webLine"], line)
    }

    func testVoiceOverReadsTheWholeLineAndPressesItsButtons() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let (m, pane, id) = try await opened(), host = "accounts.login" + Self.tail
        put(window("http://" + host, back: false), id)
        let (_, view) = hosted(m, pane, PaneLayout.minimumPane)
        let tree = AXTreeSupport.poll(view) { $0.contains { $0.named("Close Window") } }
        XCTAssertTrue(tree.contains { $0.reads("\(host), Not secure, opened by app.example.test") }, "\(tree.flatMap(\.names))")
        func find(_ e: Any, _ depth: Int = 0) -> NSObject? {
            guard depth < 60, let o = e as? NSObject, o.responds(to: Selector(("accessibilityChildren"))) else { return nil }
            if o.value(forKey: "accessibilityLabel") as? String == "Close Window", o.responds(to: NSSelectorFromString("accessibilityPerformPress")) { return o }
            for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { if let found = find(k, depth + 1) { return found } }
            return nil
        }
        _ = try XCTUnwrap(find(view)).perform(NSSelectorFromString("accessibilityPerformPress"))
        XCTAssertEqual(stub?.didWindow, ["close \(id)"])
    }

    // MARK: for the eye

    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        let (m, pane, id) = try await opened(), themes = (ThemeRuntime.palette, try ProcessThreadsPageTests.theme("daylight")), look = NSApp?.appearance
        defer { NSApp?.appearance = look }
        let site = "https://accounts.login.test"
        let all: [(String, AgentWebWindow?)] = [
            ("none", nil), ("normal", window(site, back: true)), ("long", window("https://accounts.login" + Self.tail, back: true)), ("notsecure", window("http://accounts.login.test")),
            ("loading", window("", loading: true)), ("frame", window(site, .init(press: .click, frame: "ads.example"))), ("agent", window(site, .init(press: .agent))), ("empty", window("")),
        ]
        for isDark in [true, false] {
            ThemeRuntime.palette = isDark ? themes.0 : themes.1
            NSApp?.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            for (width, size) in [("wide", CGSize(width: 900, height: 360)), ("narrow", CGSize(width: PaneLayout.minimumPane.width, height: 260))] {
                for (name, one) in all {
                    put(nil, id)
                    if let one { put(one, id) }
                    let (win, view) = hosted(m, pane, size, dark: isDark), rep = try picture(view)
                    let whole = NSImage(size: size, flipped: false) { rect in
                        (isDark ? NSColor(white: 0.1, alpha: 1) : NSColor(white: 0.95, alpha: 1)).setFill()
                        rect.fill()
                        return rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                    }
                    let png = try XCTUnwrap(whole.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("3265-\(name)-\(width)-\(isDark ? "dark" : "light").png"))
                    win.contentView = nil
                }
            }
        }
    }
}
