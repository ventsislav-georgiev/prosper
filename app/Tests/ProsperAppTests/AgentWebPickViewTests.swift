import AppKit
import ProsperControl
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// One window that only says it is key, main and visible, as the person's is while they pick: in another one WebKit gives a page
/// no move and leaves :hover as it is after an exit. It is never shown, and what would show it or make it key is refused and written
/// down. AgentsNSWindow is final, so it gets the methods here; every other window answers as before.
private enum SaysKey {
    nonisolated(unsafe) static weak var window: AgentsNSWindow?
    /// Where the mouse is said to be, in the window: never where the real one is.
    nonisolated(unsafe) static var mouse = NSPoint.zero
    nonisolated(unsafe) static var refused: [String] = []

    @MainActor static func start(_ w: AgentsNSWindow) -> Bool {
        (window, mouse, refused) = (w, .zero, [])
        w.disableCursorRects()
        return isReady
    }

    private typealias Me = AnyObject
    private static let isReady: Bool = {
        var done = true
        func put(_ name: String, _ make: (Selector, IMP) -> Any) {
            let selector = NSSelectorFromString(name)
            guard let method = class_getInstanceMethod(AgentsNSWindow.self, selector) else { done = false; return }
            // False: the window has one of its own by now.
            let added = class_addMethod(AgentsNSWindow.self, selector, imp_implementationWithBlock(make(selector, method_getImplementation(method))), method_getTypeEncoding(method))
            done = done && added
        }
        for name in ["isKeyWindow", "isMainWindow", "isVisible"] {
            put(name) { s, old in
                let was = unsafeBitCast(old, to: (@convention(c) (Me, Selector) -> Bool).self)
                let now: @convention(block) (Me) -> Bool = { $0 === window ? true : was($0, s) }
                return now
            }
        }
        put("occlusionState") { s, old in
            let was = unsafeBitCast(old, to: (@convention(c) (Me, Selector) -> UInt).self)
            let now: @convention(block) (Me) -> UInt = { $0 === window ? NSWindow.OcclusionState.visible.rawValue : was($0, s) }
            return now
        }
        put("mouseLocationOutsideOfEventStream") { s, old in
            let was = unsafeBitCast(old, to: (@convention(c) (Me, Selector) -> NSPoint).self)
            let now: @convention(block) (Me) -> NSPoint = { $0 === window ? mouse : was($0, s) }
            return now
        }
        for name in ["makeKeyWindow", "makeMainWindow", "orderFrontRegardless"] {
            put(name) { s, old in
                let was = unsafeBitCast(old, to: (@convention(c) (Me, Selector) -> Void).self)
                let now: @convention(block) (Me) -> Void = { if $0 === window { refused.append(name) } else { was($0, s) } }
                return now
            }
        }
        for name in ["orderFront:", "makeKeyAndOrderFront:"] {
            put(name) { s, old in
                let was = unsafeBitCast(old, to: (@convention(c) (Me, Selector, AnyObject?) -> Void).self)
                let now: @convention(block) (Me, AnyObject?) -> Void = { if $0 === window { refused.append(name) } else { was($0, s, $1) } }
                return now
            }
        }
        put("orderWindow:relativeTo:") { s, old in
            let was = unsafeBitCast(old, to: (@convention(c) (Me, Selector, Int, Int) -> Void).self)
            let now: @convention(block) (Me, Int, Int) -> Void = { if $0 === window { refused.append("order \($1)") } else { was($0, s, $1, $2) } }
            return now
        }
        return done
    }()
}

/// #2880: the view over a page while the person takes a part of it, on WebKit in the real panes. The window is never on screen or
/// key (one row's only says it is), every event is built and goes through the window's or the view's own methods, and no cursor is set.
@MainActor final class AgentWebPickViewTests: WebBlockTestCase {
    private let base = AgentWindowD1Tests()
    private var restore: [@MainActor () -> Void] = []
    private var shown: AgentWindowModel?, windows: [NSWindow] = []
    private var pages: AgentWebPages { AgentWebPages.shared }
    private var key: AgentSessionKey { base.paneKey("api") }

    override func setUp() async throws {
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        let show = ControlSessions.showWindow, center = AgentWebKeys.center, announce = RecorderView.announce, cursor = AgentWebPickView.setCursor, isKey = AgentWebPickView.isKey
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
            (ControlSessions.showWindow, AgentWebKeys.center, RecorderView.announce, AgentWebPickView.setCursor) = (show, center, announce, cursor)
            AgentWebPickView.isKey = isKey
        }]
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        AgentWebKeys.center = NotificationCenter()
        RecorderView.announce = { _ in }
        AgentWebPickView.setCursor = {}
        AgentWebPages.shared = AgentWebPages()
        pages.isOn = { true }
        pages.agentsControl = { true }
        pages.askSender = { _, _, _ in }
        ControlSessions.showWindow = { [unowned self] in self.shown }
        ControlSessions.model = { [unowned self] in self.shown }
        ControlSessions.windowOpen = { [unowned self] in self.shown != nil }
        ControlSessions.islandStore = { [unowned self] in self.shown?.store }
    }

    override func tearDown() async throws {
        SaysKey.window = nil
        pages.engine?.closeAll()
        windows.forEach { $0.contentView = nil }
        windows = []
        shown?.close()
        shown = nil
        restore.forEach { $0() }
        restore = []
    }

    // MARK: - The rig

    /// Writes down all that a mouse or a key does to it.
    private nonisolated static func html(_ title: String) -> String {
        """
        <!doctype html><title>\(title)</title><style>body{margin:0;height:5000px}#p{margin:0;height:100px;width:300px}</style><p id=p>Part of \(title)</p><script>
        var LOG=[];for(const t of ['mousemove','mouseover','mouseout','pointermove','mousedown','mouseup','click','contextmenu','auxclick','keydown','keyup'])addEventListener(t,e=>LOG.push(t),true);
        </script>
        """
    }

    @MainActor private struct Rig { let win: AgentsNSWindow, host: NSView, id: String, page: WebBlockView }

    /// `saysKey`: SaysKey, from before the page comes into the window.
    private func rig(saysKey: Bool = false) async throws -> Rig {
        let site = try server { r, done in done(.init(type: "text/html", body: Self.html(r.path == "/two" ? "two" : "one"))) }
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(site.proxy), host: $0) }
        let l = base.paneLayout([base.paneTarget("api"), .web(dir: "/tmp/dch-test", name: "api")]), d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        let m = base.windowModel(base.store([base.session("api", .idle)]), layouts: d)
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.setVisible(true)
        shown = m
        pages.attach(m)
        let (win, host) = base.focusWindow(m)
        if saysKey { XCTAssertTrue(SaysKey.start(win)) }
        win.raise = { _ in }
        windows.append(win)
        XCTAssertTrue(pages.draft(for: key, in: m))
        pages.submit(site.url("/one"), in: try XCTUnwrap(pages.drafts[key]?.id))
        let loaded = await until { host.layoutSubtreeIfNeeded(); self.pages.refresh(); return self.pages.front(self.key)?.state?.title == "one" && self.pages.front(self.key)?.isLoading == false }
        XCTAssertTrue(loaded)
        let id = try XCTUnwrap(pages.front(key)?.id), page = try XCTUnwrap(pages.engine?.view(for: id) as? WebBlockView)
        page.input.guards.add = { _ in NSObject() }
        page.input.guards.remove = { _ in }
        win.webKeys?.give()
        let has = await until { host.layoutSubtreeIfNeeded(); return win.firstResponder === page && page.frame.width > 100 }
        XCTAssertTrue(has, "\(String(describing: win.firstResponder))")
        if saysKey { NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: win) }   // WebKit reads it again
        return Rig(win: win, host: host, id: id, page: page)
    }

    private func pickMode(_ r: Rig, _ start: () -> Void, line: UInt = #line) async throws -> AgentWebPickView {
        start()
        let there = await until {
            r.host.layoutSubtreeIfNeeded()
            return (r.win.firstResponder as? AgentWebPickView)?.isOn == true && self.pages.asks[r.id]?.isOpen == true
        }
        XCTAssertTrue(there, "\(String(describing: pages.asks[r.id])) \(String(describing: r.win.firstResponder))", line: line)
        return try XCTUnwrap(r.win.firstResponder as? AgentWebPickView, line: line)
    }

    private func gone(_ r: Rig, _ v: AgentWebPickView, line: UInt = #line) async {
        let gone = await until { r.host.layoutSubtreeIfNeeded(); return v.window == nil }
        XCTAssertTrue(gone, line: line)
    }

    /// The place 40,50 of the page, from its top left, in the window.
    private func spot(_ r: Rig) -> NSPoint { r.page.convert(NSPoint(x: 40, y: 50), to: nil) }

    /// AppKit hands no mouse on in a window that is never shown (AgentWebKeysTests), so this does its part: the window gets the
    /// event, then what lies under the mouse; a move goes to the owner of each area of the page that wants moves.
    private func send(_ r: Rig, _ types: [NSEvent.EventType], line: UInt = #line) throws {
        let p = spot(r)
        for type in types {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: r.win.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0))
            r.win.sendEvent(e)
            let under = try XCTUnwrap((r.win.contentView?.superview ?? r.win.contentView)?.hitTest(p), line: line)
            (under as? AgentWebPickView)?.updateTrackingAreas()   // AppKit asks for them only in a window that is shown
            switch type {
            case .leftMouseDown: under.mouseDown(with: e)
            case .leftMouseUp: under.mouseUp(with: e)
            case .rightMouseDown: under.rightMouseDown(with: e)
            case .rightMouseUp: under.rightMouseUp(with: e)
            case .otherMouseDown: under.otherMouseDown(with: e)
            case .otherMouseUp: under.otherMouseUp(with: e)
            default:
                for area in r.page.trackingAreas + under.trackingAreas where area.options.contains(.mouseMoved) {
                    _ = (area.owner as? NSObject)?.perform(#selector(NSResponder.mouseMoved(with:)), with: e)
                }
            }
        }
    }

    /// Built, never posted. It has no window in it, so its place on the screen is read as the place in the window.
    private func wheel(_ r: Rig, phase: Int64) throws -> NSEvent {
        let e = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0)), p = spot(r)
        e.location = CGPoint(x: p.x, y: CGDisplayBounds(CGMainDisplayID()).height - p.y)
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        return try XCTUnwrap(NSEvent(cgEvent: e))
    }

    private func stroke(_ r: Rig, _ code: UInt16, _ text: String, _ type: NSEvent.EventType = .keyDown) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: r.win.windowNumber,
                                       context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }

    private func log(_ r: Rig) async -> String { await js(r.page, "LOG.join()") }

    // MARK: - The rows

    /// A click, the other buttons, moves and keys reach no listener; what lay under the mouse is not hovered any more; WebKit's two
    /// areas go and the same ones return, twice; the click takes the part and the page has the mouse again after it.
    func testThePageGetsNothingAndItsAreasReturn() async throws {
        let r = try await rig(saysKey: true), areas = AgentWebPickView.mouseAreas(of: r.page), all = r.page.trackingAreas
        SaysKey.mouse = spot(r)
        XCTAssertTrue(r.win.isKeyWindow && r.win.isVisible, "premise: it says so")
        XCTAssertEqual(areas.count, 2, "\(all)")
        try send(r, [.mouseMoved, .leftMouseDown, .leftMouseUp])
        let control = await until(.seconds(5)) { let heard = await self.log(r); return heard.contains("mousemove") && heard.contains("click") }
        let first = await log(r)
        XCTAssertTrue(control, "the page has the mouse, moves too: \(first)")
        let hovered = await js(r.page, "p.matches(':hover')")
        XCTAssertEqual(hovered, "true", "premise")
        _ = await js(r.page, "(LOG=[])")

        var v = try await pickMode(r) { pages.ask(r.id) }
        XCTAssertEqual(AgentWebPickView.mouseAreas(of: r.page), [])
        XCTAssertEqual(r.page.trackingAreas.count, all.count - 2, "the web view's own stays")
        XCTAssertEqual(r.win.responderKind, .page)
        let left = await until(.seconds(5)) { await self.js(r.page, "p.matches(':hover')") == "false" }
        let parting = await log(r)
        XCTAssertTrue(left, "one exit was handed on; the page heard: \(parting)")
        _ = await js(r.page, "(LOG=[])")
        try send(r, [.mouseMoved, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp])
        r.win.sendEvent(try stroke(r, 0, "a"))
        r.win.sendEvent(try stroke(r, 0, "a", .keyUp))
        XCTAssertTrue(v.isOn)
        let seen = await until { v.outline == CGRect(x: 0, y: 0, width: 300, height: 100) }
        XCTAssertTrue(seen, "\(String(describing: v.outline))")
        r.win.sendEvent(try stroke(r, 53, "\u{1b}"))
        XCTAssertEqual(pages.asks[r.id]?.isPicking, false)
        await gone(r, v)
        let none = await log(r)
        XCTAssertEqual(none, "")
        XCTAssertEqual(r.page.trackingAreas.count, all.count)
        XCTAssertTrue(areas.allSatisfy { a in r.page.trackingAreas.contains { $0 === a } }, "the same ones")

        // From the page, by the bar's button: Escape gives the keyboard back to the page.
        r.win.webKeys?.leaveAsk()
        r.win.webKeys?.give()
        XCTAssertTrue(r.win.firstResponder === r.page)
        v = try await pickMode(r) { pages.pick(r.id) }
        r.win.sendEvent(try stroke(r, 53, "\u{1b}"))
        XCTAssertTrue(r.win.firstResponder === r.page, "\(String(describing: r.win.firstResponder))")
        await gone(r, v)

        v = try await pickMode(r) { pages.pick(r.id) }
        try send(r, [.leftMouseDown, .leftMouseUp])
        let taken = await until { r.host.layoutSubtreeIfNeeded(); return self.pages.asks[r.id]?.pick != nil && r.win.firstResponder is AgentWebAskTextView }
        XCTAssertTrue(taken, "\(String(describing: pages.asks[r.id]))")
        XCTAssertEqual(pages.asks[r.id]?.pick?.kind, .element)
        XCTAssertEqual(pages.asks[r.id]?.pick?.text, "Part of one")
        await gone(r, v)
        XCTAssertTrue(areas.allSatisfy { a in r.page.trackingAreas.filter { $0 === a }.count == 1 }, "once each")
        XCTAssertEqual(r.page.trackingAreas.count, all.count)
        let heard = await log(r)
        XCTAssertFalse(["down", "up", "click", "key"].contains { heard.contains($0) }, heard)
        r.win.webKeys?.leaveAsk()
        r.win.webKeys?.give()
        try send(r, [.leftMouseDown, .leftMouseUp])
        let again = await until(.seconds(5)) { await self.log(r).contains("click") }
        XCTAssertTrue(again)
        SaysKey.window = nil
        XCTAssertFalse(r.win.isVisible || r.win.isKeyWindow)
        XCTAssertEqual(SaysKey.refused, [], "nothing asked to show it")
    }

    /// The page goes on to another one: the mode stays and takes from the new page. The wheel scrolls it.
    func testANavigationAndTheWheel() async throws {
        let r = try await rig(), areas = AgentWebPickView.mouseAreas(of: r.page), v = try await pickMode(r) { pages.ask(r.id) }
        _ = await js(r.page, "(location.href='/two')")
        let two = await until { r.host.layoutSubtreeIfNeeded(); self.pages.refresh(); return self.pages.front(self.key)?.state?.title == "two" }
        XCTAssertTrue(two)
        XCTAssertTrue(v.isOn && r.win.firstResponder === v, "\(String(describing: r.win.firstResponder))")
        XCTAssertEqual(AgentWebPickView.mouseAreas(of: r.page), [])
        for phase: Int64 in [1, 2, 2, 2, 4] {
            v.scrollWheel(with: try wheel(r, phase: phase))
            try await Task.sleep(for: .milliseconds(30))
        }
        let scrolled = await until(.seconds(5)) { await self.js(r.page, "scrollY>0") == "true" }
        XCTAssertTrue(scrolled)
        _ = await js(r.page, "scrollTo(0,0)")
        let top = await until(.seconds(5)) { await self.js(r.page, "scrollY") == "0" }
        XCTAssertTrue(top)
        pages.takePick(r.id, at: CGPoint(x: 40, y: 50))
        let taken = await until { self.pages.asks[r.id]?.pick?.text == "Part of two" }
        XCTAssertTrue(taken, "\(String(describing: pages.asks[r.id]))")
        await gone(r, v)
        XCTAssertEqual(areas.count, 2)
        XCTAssertTrue(areas.allSatisfy { a in r.page.trackingAreas.contains { $0 === a } })
    }

    /// #2891: the keys on WebKit itself: Down, another page, Down and Return.
    func testTheKeysOnARealPage() async throws {
        AgentWebPickView.isKey = { _ in true }
        // For a red row (#3177): nothing said: the step was lost; "There is nothing more that way.": .none; another sentence: .failed.
        let said = WebBox<[String]>([]), quiet = RecorderView.announce
        RecorderView.announce = { said.value.append($0) }
        defer { RecorderView.announce = quiet }
        let r = try await rig(), v = try await pickMode(r) { pages.ask(r.id) }, part = CGRect(x: 0, y: 0, width: 300, height: 100)
        r.win.sendEvent(try stroke(r, 125, "\u{f701}"))
        let one = await until { v.outline == part }
        XCTAssertTrue(one, "\(String(describing: v.outline))")
        _ = await js(r.page, "(location.href='/two')")
        let two = await until { r.host.layoutSubtreeIfNeeded(); self.pages.refresh(); return self.pages.front(self.key)?.state?.title == "two" && v.outline == nil }
        XCTAssertTrue(two, "the outline of the page before is gone: \(String(describing: v.outline))")
        XCTAssertTrue(v.isOn && r.win.firstResponder === v)
        said.value = []
        r.win.sendEvent(try stroke(r, 125, "\u{f701}"))
        r.win.sendEvent(try stroke(r, 36, "\r"))
        let taken = await until { r.host.layoutSubtreeIfNeeded(); return self.pages.asks[r.id]?.pick?.text == "Part of two" && r.win.firstResponder is AgentWebAskTextView }
        XCTAssertTrue(taken, "said: \(said.value), \(String(describing: pages.asks[r.id]))")
        let heard = await log(r)
        XCTAssertFalse(heard.contains("key"), heard)
    }

    /// What an agent sent, and WebKit sends through the window again, neither clicks, moves the outline nor ends the mode.
    func testAnAgentsEventsDoNothing() async throws {
        let r = try await rig(), v = try await pickMode(r) { pages.ask(r.id) }, guards = r.page.input.guards
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: r.page.convert(NSPoint(x: 40, y: 50), to: nil), modifierFlags: [], timestamp: 0, windowNumber: r.win.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        }
        let down = try mouse(.leftMouseDown), up = try mouse(.leftMouseUp), move = try mouse(.mouseMoved), escape = try stroke(r, 53, "\u{1b}"), arrow = try stroke(r, 125, "\u{f701}")
        AgentWebPickView.isKey = { _ in true }
        guards.begin(r.page)
        guards.sent = [.init(down: down, up: up), .init(down: move, up: escape), .init(down: arrow, up: arrow)]
        XCTAssertTrue(WebInput.isAgents(down) && WebInput.isAgents(up) && WebInput.isAgents(move) && WebInput.isAgents(escape), "premise")
        v.mouseMoved(with: move)
        v.mouseDown(with: down)
        v.mouseUp(with: up)
        v.keyDown(with: escape)
        v.keyDown(with: arrow)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(v.place == nil && v.outline == nil)
        XCTAssertTrue(v.isOn)
        XCTAssertEqual(pages.asks[r.id]?.isReading, false)
        guards.sent = []
        guards.lift()
        v.keyDown(with: arrow)
        let stepped = await until { v.outline != nil }
        XCTAssertTrue(stepped, "the same key from the person")
        v.keyDown(with: escape)
        XCTAssertFalse(v.isOn)
    }

    /// A web view that has not just those two areas is left as it is.
    func testOtherAreasAreLeftAlone() {
        let view = NSView(), area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: view)
        view.addTrackingArea(area)
        XCTAssertEqual(AgentWebPickView.mouseAreas(of: view), [])
        XCTAssertTrue(AgentWebPickView.cut(CGRect(x: 500, y: 0, width: 5, height: 5), to: CGRect(x: 0, y: 0, width: 100, height: 100)) == nil)
        XCTAssertTrue(AgentWebPickView.cut(CGRect(x: CGFloat.nan, y: 0, width: 5, height: 5), to: CGRect(x: 0, y: 0, width: 100, height: 100)) == nil)
    }
}
