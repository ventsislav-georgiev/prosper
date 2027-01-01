import AppKit
import Combine
import ProsperControl
import ProsperTerminal
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// #2849: the person's keyboard and the pages of the browser panes. Real pages from a test server in the real panes; the
/// window is never on screen or key, every event is built and goes through the window's own methods, no event monitor is
/// installed and no key that copies or pastes reaches a page.
@MainActor final class AgentWebKeysTests: WebBlockTestCase {
    private let base = AgentWindowD1Tests()
    private var restore: [@MainActor () -> Void] = []
    private var shown: AgentWindowModel?
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
        }]
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        AgentWebPages.shared = AgentWebPages()
        AgentWebPages.shared.isOn = { true }
        let center = AgentWebKeys.center, images = ControlSessions.storeImages
        restore.append { (AgentWebKeys.center, ControlSessions.storeImages) = (center, images) }
        AgentWebKeys.center = NotificationCenter()
        let show = ControlSessions.showWindow, xray = (XrayPanels.dch, XrayPanels.run, XrayPanels.searchTab)
        restore.append {
            ControlSessions.showWindow = show
            (XrayPanels.dch, XrayPanels.run, XrayPanels.searchTab) = xray
            XrayPanels.shared.open = [:]
        }
        ControlSessions.showWindow = { [unowned self] in self.shown }
        ControlSessions.model = { [unowned self] in self.shown }
        ControlSessions.windowOpen = { [unowned self] in self.shown != nil }
        ControlSessions.islandStore = { [unowned self] in self.shown?.store }
    }

    override func tearDown() async throws {
        AgentWebPages.shared.engine?.closeAll()
        windows.forEach { $0.contentView = nil }
        windows = []
        shown?.close()
        shown = nil
        restore.forEach { $0() }
        restore = []
    }

    // MARK: - The rig

    /// The page takes every key, so WebKit sends none through the app again.
    private nonisolated static let page = """
    <!doctype html><meta charset=utf-8><title>keys</title><style>input{display:block;width:200px;height:30px}</style>
    <input id=i aria-label=Name>
    <script>
    var LOG=[];
    addEventListener('keydown',e=>{LOG.push('key '+e.key);if(!window.LET)e.preventDefault()},true);
    addEventListener('mousedown',e=>LOG.push('down'),true);
    </script>
    """

    @MainActor private struct Rig {
        let m: AgentWindowModel, win: AgentsNSWindow, host: NSView, api: UUID, web: UUID
        /// Stands for the person's terminal.
        let terminal: InputRecorder
        var ids: [String] = []
        var page: WebBlockView
        /// One more page of the test server.
        let next: String
        var pageHasKeys: Bool { win.firstResponder === page }
    }

    private func model(_ layout: PaneLayout, in d: UserDefaults) throws -> AgentWindowModel {
        d.set(try PaneLayoutStore(layouts: [layout], active: layout.id, mru: [layout.id]).encode(), forKey: "agentWindowLayouts")
        return model(in: d)
    }

    private func model(in d: UserDefaults) -> AgentWindowModel {
        let m = base.windowModel(base.store(["api", "db"].map { base.session($0, .idle) }), layouts: d)
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.setVisible(true)
        shown = m
        return m
    }

    private func command(_ name: String, _ args: [String: ControlJSON], from: String = "api") async throws -> [String: ControlJSON] {
        var r = ControlRegistry.standard()
        r.from = from
        let run = try XCTUnwrap(r.commands[name]?.runAsync)
        guard case .object(let o) = try await run(r, args) else { return [:] }
        return o
    }

    /// The session api and its browser pane side by side, api focused, `count` pages, the first in front.
    private func rig(_ html: String = AgentWebKeysTests.page, pages count: Int = 1, alone: Bool = false, db: Bool = false) async throws -> Rig {
        if shown != nil {   // a second rig in one row starts from nothing
            AgentWebPages.shared.engine?.closeAll()
            shown?.close()
            AgentWebPages.shared = AgentWebPages()
            AgentWebPages.shared.isOn = { true }
        }
        let site = try server { _, done in done(.init(type: "text/html", body: html)) }
        AgentWebPages.shared.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(site.proxy), host: $0) }
        let pane = PaneTarget.web(dir: "/tmp/dch-test", name: "api"), l = base.paneLayout(alone ? [pane] : [base.paneTarget("api"), pane] + (db ? [base.paneTarget("db")] : []))
        let m = try model(l, in: base.layoutSuite())
        AgentWebPages.shared.attach(m)
        let (win, host) = base.focusWindow(m)
        win.raise = { _ in }   // before any click: the real call never runs
        windows.append(win)
        if db {   // drawn at that width first: the first open is refused where three panes have no room
            win.setContentSize(NSSize(width: 2600, height: 680))
            base.settle(host)
        }
        var ids: [String] = []
        for n in 0..<count {
            let r = try await command("web.open", ["url": .string(site.url("/\(n)"))])
            guard case .string(let id)? = r["block"] else {
                XCTFail("no block in \(r)")   // here: for an error thrown out of a row XCTest can name another one
                throw ControlError("no block")
            }
            ids.append(id)
        }
        let first = try XCTUnwrap(ids.first), found = await until {
            host.layoutSubtreeIfNeeded()
            guard let v = AgentWebPages.shared.engine?.view(for: first) else { return false }
            return v.isDescendant(of: host) && !v.isHidden && v.frame.width > 100
        }
        XCTAssertTrue(found, "the page is in the pane")
        for id in ids { quiet(try XCTUnwrap(AgentWebPages.shared.engine?.view(for: id) as? WebBlockView)) }
        let terminal = InputRecorder(frame: NSRect(x: 0, y: 0, width: 5, height: 5))
        host.addSubview(terminal)
        let page = try XCTUnwrap(AgentWebPages.shared.engine?.view(for: first) as? WebBlockView)
        let api = try XCTUnwrap(m.layout.order.first), web = try XCTUnwrap(m.layout.order.dropFirst(alone ? 0 : 1).first)
        m.focusPane(api)
        XCTAssertTrue(win.makeFirstResponder(terminal))
        return Rig(m: m, win: win, host: host, api: api, web: web, terminal: terminal, ids: ids, page: page, next: site.url("/next"))
    }

    /// The agent's hands without an event monitor and without the person's mouse.
    private func quiet(_ view: WebBlockView) {
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
        view.input.now = { ContinuousClock.now + .seconds(60) }
    }

    private func key(_ win: NSWindow?, _ code: UInt16, _ text: String, _ mods: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: win?.windowNumber ?? 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                         isARepeat: false, keyCode: code)!
    }

    private func mouse(_ type: NSEvent.EventType, _ p: NSPoint, _ win: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
    }

    private func logged(_ r: Rig, _ what: String, line: UInt = #line) async {
        let met = await until(.seconds(5)) { await self.js(r.page, "LOG.includes('\(what)')") == "true" }
        let log = await js(r.page, "LOG.join(' | ')")
        XCTAssertTrue(met, "\(what) is not in \(log)", line: line)
    }

    /// The page in front has the keyboard, by the pane key.
    private func enter(_ r: Rig, line: UInt = #line) {
        XCTAssertTrue(r.win.performKeyEquivalent(with: key(r.win, 30, "]", .command)), line: line)
        XCTAssertEqual(r.m.layout.focused, r.web, line: line)
        XCTAssertTrue(r.pageHasKeys, "\(String(describing: r.win.firstResponder))", line: line)
    }

    // MARK: - 1. The keys

    /// With a terminal in the pane and with the sidebar's focus left behind: the page's answer is the same.
    func testWhatAPageGetsAndWhatStaysTheWindows() {
        let passes: [(UInt16, String, NSEvent.ModifierFlags)] = [
            (36, "\r", []), (36, "\r", .shift), (76, "\u{3}", []), (51, "\u{7f}", []), (117, "\u{F728}", []),
            (126, "\u{F700}", []), (125, "\u{F701}", []), (123, "\u{F702}", []), (124, "\u{F703}", []),
            (48, "\t", []), (48, "\u{19}", .shift), (53, "\u{1b}", []), (0, "a", []), (0, "å", .option), (0, "a", .control),
            (8, "c", .command), (9, "v", .command), (7, "x", .command), (0, "a", .command), (6, "z", .command), (6, "z", [.command, .shift]),
            (3, "f", .command), (5, "g", .command), (5, "g", [.command, .shift]), (24, "=", .command), (24, "+", [.command, .shift]),
            (27, "-", .command), (29, "0", .command), (17, "t", .command), (51,"\u{7f}", .command),
            (126, "\u{F700}", .command), (125, "\u{F701}", .command),
        ]
        let kept: [(UInt16, String, NSEvent.ModifierFlags, AgentsNSWindow.KeyRoute)] = [
            (13, "w", .command, .close), (45, "n", .command, .newSession), (45, "n", [.command, .shift], .newShell),
            (18, "1", .command, .jump(1)), (25, "9", .command, .jump(9)), (18, "1", [.command, .option], .jump(10)),
            (37, "l", .command, .web),   // #2862: Open Browser Pane
            (37, "l", [.command, .shift], .ask),   // #2888: Ask About This Page
            (37, "l", [.command, .option], .webToggle),   // #2792
        ]
        for sidebar in [false, true] {
            for (code, text, mods) in passes {
                XCTAssertEqual(AgentsNSWindow.route(key(nil, code, text, mods), responder: .page, sidebarFocused: sidebar, terminalMode: true), .pass,
                               "\(code) \(mods.rawValue) \(sidebar)")
            }
            for (code, text, mods, route) in kept {
                XCTAssertEqual(AgentsNSWindow.route(key(nil, code, text, mods), responder: .page, sidebarFocused: sidebar, terminalMode: true), route)
            }
            let c = PaneKeys.Context(responder: .page, keyFocus: sidebar ? .sidebar : .pane, panes: 2, splitsEnabled: true)
            let panes: [(UInt16, String, NSEvent.ModifierFlags, PaneAction?)] = [
                (2, "d", .command, .split(.columns)), (13, "w", .command, .closePane), (30, "]", .command, .cycle(1)), (38, "j", .command, .nextNeedsYou),
                (123, "\u{F702}", [.command, .option], .focus(.left)), (36, "\r", [.command, .shift], .zoom), (18, "1", .control, .layout(1)),
                (48, "\t", .control, .previousLayout), (1, "s", [.command, .control], .toggleSidebar), (36, "\r", [], nil), (125, "\u{F701}", [], nil),
            ]
            for (code, text, mods, action) in panes {
                XCTAssertEqual(PaneKeys.action(for: key(nil, code, text, mods), context: c), action, "\(code) \(mods.rawValue)")
            }
        }
    }

    /// Return and Backspace go to the page: no card resumes or removes a session, no row moves.
    func testPlainKeysGoToThePageAndMoveNothing() async throws {
        let r = try await rig()
        XCTAssertEqual(r.win.responderKind, .other)
        enter(r)
        XCTAssertEqual(r.win.responderKind, .page)
        let before = (r.m.layout, r.m.selection, r.m.newSession == nil, r.m.store?.sessions.map(\.key.name))
        for side in [PaneKeys.KeyFocus.pane, .sidebar] {
            r.m.keyFocus = side
            _ = await js(r.page, "(LOG=[],1)")
            for (code, text, name) in [(UInt16(36), "\r", "Enter"), (51, "\u{7f}", "Backspace"), (125, "\u{F701}", "ArrowDown"), (48, "\t", "Tab"),
                                       (53, "\u{1b}", "Escape"), (7, "x", "x")] {
                r.win.sendEvent(key(r.win, code, text))
                await logged(r, "key \(name)")
            }
            XCTAssertTrue(r.pageHasKeys)
        }
        r.m.keyFocus = .pane
        for (code, text) in [(UInt16(0), "a"), (6, "z")] {
            _ = r.win.performKeyEquivalent(with: key(r.win, code, text, .command))
            await logged(r, "key \(text)")
        }
        XCTAssertEqual(r.m.layout, before.0)
        XCTAssertEqual(r.m.selection, before.1)
        XCTAssertEqual(r.m.newSession == nil, before.2)
        XCTAssertEqual(r.m.store?.sessions.map(\.key.name), before.3)
        XCTAssertTrue(r.m.confirmQuestion == nil)
        XCTAssertEqual(r.terminal.saw, [])
    }

    /// Tab past the page's last field: not to the next key view, which can be a terminal.
    func testTabAtTheEndOfAPageStaysInThePage() async throws {
        let r = try await rig()
        enter(r)
        (r.page.nextKeyView, r.terminal.nextKeyView) = (r.terminal, r.page)
        r.win.selectKeyView(following: r.page)
        XCTAssertTrue(r.pageHasKeys)
        r.win.selectKeyView(preceding: r.page)
        XCTAssertTrue(r.pageHasKeys)
    }

    // MARK: - 2. Clicks and the focus

    /// The first click focuses the pane and gives its page the keyboard, as a terminal pane's does; the page sees no mouse
    /// event of it. The next one is the page's.
    func testTheFirstClickGivesTheKeyboardAndTheNextOneIsThePages() async throws {
        let r = try await rig()
        let p = r.page.superview?.convert(NSPoint(x: r.page.frame.midX, y: r.page.frame.midY), to: nil) ?? .zero
        r.win.sendEvent(mouse(.leftMouseDown, p, r.win))
        XCTAssertTrue(r.win.focusClick.swallowing)
        r.win.sendEvent(mouse(.leftMouseUp, p, r.win))
        XCTAssertEqual(r.m.layout.focused, r.web)
        XCTAssertTrue(r.pageHasKeys, "\(String(describing: r.win.firstResponder))")
        r.win.sendEvent(key(r.win, 7, "x"))
        await logged(r, "key x")
        let none = await js(r.page, "LOG.filter(e=>e==='down').length")
        XCTAssertEqual(none, "0", "the first click is only the focus")
        // The second click in two halves: AppKit hands no click on in a window that is never shown. The window's half: it
        // keeps nothing of it, and what lies under it is the page. The page's half: its own mouseDown brings it to the document.
        let down = mouse(.leftMouseDown, p, r.win), up = mouse(.leftMouseUp, p, r.win)
        r.win.sendEvent(down)
        XCTAssertFalse(r.win.focusClick.swallowing)
        r.win.sendEvent(up)
        XCTAssertTrue(AgentWebKeys.page(of: (r.win.contentView?.superview ?? r.win.contentView)?.hitTest(p)) === r.page)
        r.page.mouseDown(with: down)
        r.page.mouseUp(with: up)
        await logged(r, "down")
        XCTAssertTrue(r.pageHasKeys, "\(String(describing: r.win.firstResponder))")
        let downs = await js(r.page, "LOG.filter(e=>e==='down').length")
        XCTAssertEqual(downs, "1")
        XCTAssertFalse(r.win.isVisible)
        XCTAssertFalse(r.win.isKeyWindow)
    }

    /// Only the page under the click, and only while the click is delivered.
    func testOnlyTheClickedPageMayTakeTheKeyboard() async throws {
        let r = try await rig(), keys = try XCTUnwrap(r.win.webKeys)
        let p = r.page.superview?.convert(NSPoint(x: r.page.frame.midX, y: r.page.frame.midY), to: nil) ?? .zero
        var may: [Bool] = []
        let ask = { may.append(keys.personAsks(for: r.page)) }
        keys.clicking(mouse(.leftMouseDown, p, r.win), ask)
        keys.clicking(mouse(.leftMouseDown, NSPoint(x: 20, y: 300), r.win), ask)
        keys.clicking(mouse(.leftMouseUp, p, r.win), ask)
        ask()
        XCTAssertEqual(may, [true, false, false, false])
        XCTAssertFalse(r.win.makeFirstResponder(r.page), "not by itself")
        XCTAssertTrue(r.win.firstResponder === r.terminal)
    }

    /// A pane key and a click on the header give the keyboard to the page; leaving the pane takes it back.
    func testAKeyOrTheHeaderGivesTheKeyboardAndLeavingTakesItBack() async throws {
        let r = try await rig()
        enter(r)
        XCTAssertTrue(r.win.performKeyEquivalent(with: key(r.win, 33, "[", .command)))
        XCTAssertEqual(r.m.layout.focused, r.api)
        XCTAssertTrue(AgentWebKeys.page(of: r.win.firstResponder) == nil)

        let size = r.win.contentLayoutRect.size, area = try XCTUnwrap(r.m.paneAreaFrame(in: size))
        let frame = try XCTUnwrap(r.m.paneFrames(in: CGRect(origin: .zero, size: area.size))[r.web])
        XCTAssertFalse(r.m.mouseDown(at: CGPoint(x: area.minX + frame.midX, y: area.minY + frame.minY + 5), in: size), "the header")
        XCTAssertEqual(r.m.layout.focused, r.web)
        XCTAssertTrue(r.pageHasKeys)

        r.win.sendEvent(mouse(.leftMouseDown, NSPoint(x: 20, y: 40), r.win))   // the sidebar
        XCTAssertFalse(r.pageHasKeys, "the arrows are the sidebar's")
        XCTAssertEqual(r.m.keyFocus, .sidebar)
    }

    /// An agent's pane change gives no page the keyboard.
    func testAnAgentsFocusMoveGivesNothing() async throws {
        let r = try await rig()
        r.m.keepingKeys { r.m.focusPane(r.web) }
        XCTAssertEqual(r.m.layout.focused, r.web)
        XCTAssertFalse(r.pageHasKeys)
    }

    /// Another tab in front takes it over; a page that ends leaves it to nobody. Never a hidden or removed view, never the
    /// next key view.
    func testAPageThatGoesKeepsNoKeyboard() async throws {
        let r = try await rig(pages: 2), pages = AgentWebPages.shared
        let a = try XCTUnwrap(r.ids.first), b = try XCTUnwrap(r.ids.last)
        let second = try XCTUnwrap(pages.engine?.view(for: b))
        (r.page.nextKeyView, second.nextKeyView) = (r.terminal, r.terminal)
        enter(r)
        pages.select(b)
        XCTAssertFalse(r.pageHasKeys, "before it is hidden")
        let moved = await until { r.host.layoutSubtreeIfNeeded(); return r.win.firstResponder === second }
        XCTAssertTrue(moved, "\(String(describing: r.win.firstResponder))")
        XCTAssertTrue(r.page.isHidden)
        pages.close(b)
        r.host.layoutSubtreeIfNeeded()
        XCTAssertTrue(r.win.firstResponder === r.win, "\(String(describing: r.win.firstResponder))")
        XCTAssertEqual(pages.pages.values.first?.front, a)
        XCTAssertEqual(r.terminal.saw, [])

        r.m.focusPane(r.api)
        r.m.focusPane(r.web)
        let back = await until { r.host.layoutSubtreeIfNeeded(); return r.pageHasKeys }
        XCTAssertTrue(back, "the page is shown again only now")
        XCTAssertTrue(r.win.performKeyEquivalent(with: key(r.win, 13, "w", .command)))
        XCTAssertEqual(r.m.layout.order, [r.api], "Command-W closes the pane")
        XCTAssertTrue(AgentWebKeys.page(of: r.win.firstResponder) == nil)
    }

    /// Stats covers the pane: the page gives the keyboard up, and has it again after.
    func testStatsTakesTheKeyboardAndGivesItBack() async throws {
        let r = try await rig()
        r.m.statsRunner = AgentStatsTests.FakeRunner(.failure(AgentStatsFailure(reason: "none")))
        enter(r)
        XCTAssertTrue(r.win.hiddenPaneHasKeys)
        r.m.openStats()
        XCTAssertFalse(r.pageHasKeys)
        r.m.closeStats()
        let back = await until { r.host.layoutSubtreeIfNeeded(); return r.pageHasKeys }
        XCTAssertTrue(back, "\(String(describing: r.win.firstResponder))")
    }

    // MARK: - 2b. A page that goes, and not by the person

    private func nobodyHasKeys(_ r: Rig) -> Bool { r.win.firstResponder === r.win || r.win.firstResponder === r.win.contentView }
    private func terminalHasKeys(_ r: Rig) -> Bool {
        r.m.terminal.focusPending || r.m.terminal.view.map { $0 === r.win.firstResponder } == true
    }

    /// The person goes on typing: letters, Return, Backspace, arrows, Space, Tab, Escape. No terminal, card or row has them.
    private func typeOnToNobody(_ r: Rig, _ why: String, line: UInt = #line) {
        let before = (r.m.layout, r.m.selection, r.m.keyFocus, r.m.store?.sessions.map(\.key.name)), saw = r.terminal.saw
        XCTAssertTrue(nobodyHasKeys(r), "\(why): \(String(describing: r.win.firstResponder))", line: line)
        XCTAssertFalse(r.m.terminal.focusPending, why, line: line)
        for (code, text) in [(UInt16(36), "\r"), (8, "c"), (2, "d"), (51, "\u{7f}"), (117, "\u{F728}"), (126, "\u{F700}"), (125, "\u{F701}"),
                             (124, "\u{F703}"), (49, " "), (48, "\t"), (53, "\u{1b}"), (76, "\u{3}"), (0, "a")] {
            let e = key(r.win, code, text)
            XCTAssertTrue(r.win.performKeyEquivalent(with: e), "\(why): \(code)", line: line)
            r.win.sendEvent(e)
            if case .key(.card)? = r.win.lastPerformed { XCTFail("\(why): \(code) acted on a card", line: line) }
            XCTAssertTrue(nobodyHasKeys(r), "\(why): \(code)", line: line)
            XCTAssertFalse(r.m.terminal.focusPending, "\(why): \(code)", line: line)
        }
        XCTAssertEqual(r.m.layout, before.0, why, line: line)
        XCTAssertEqual(r.m.selection, before.1, why, line: line)
        XCTAssertEqual(r.m.keyFocus, before.2, why, line: line)
        XCTAssertEqual(r.m.store?.sessions.map(\.key.name), before.3, why, line: line)
        XCTAssertTrue(r.m.newSession == nil && r.m.confirmQuestion == nil, why, line: line)
        XCTAssertEqual(r.terminal.saw, saw, why, line: line)
    }

    private func typing(_ r: Rig, _ text: String) async {
        for c in text {
            r.win.sendEvent(key(r.win, c == "a" ? 0 : 11, String(c)))
            await logged(r, "key \(c)")
        }
    }

    func testAfterAnAgentsCloseThePersonsKeysGoNowhere() async throws {
        let r = try await rig()
        enter(r)
        await typing(r, "ab")
        AgentWebPages.shared.giveBack(try XCTUnwrap(r.ids.first))   // #2952: typing took the page, and only then may an agent close it
        XCTAssertTrue(r.pageHasKeys)
        _ = try await command("web.close", ["block": .string(try XCTUnwrap(r.ids.first))])
        XCTAssertEqual(r.m.layout.order, [r.api], "the pane went with its last page")
        XCTAssertEqual(r.m.layout.focused, r.api)
        XCTAssertEqual(r.m.keyFocus, .pane)
        typeOnToNobody(r, "closed")
        r.host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        typeOnToNobody(r, "closed, drawn again")
        r.win.sendEvent(mouse(.leftMouseDown, NSPoint(x: 20, y: 40), r.win))   // the sidebar
        XCTAssertEqual(r.win.webKeys?.isQuiet, false, "a click ends it")
        XCTAssertFalse(r.win.performKeyEquivalent(with: key(r.win, 0, "a")))
    }

    /// The pages of an ended session go when a new one of its name asks (#2850): that is no close of the person.
    func testAfterANamesakesCommandThePersonsKeysGoNowhere() async throws {
        let r = try await rig()
        enter(r)
        r.m.store?.sessions = [base.session("api", .idle, dir: "/tmp/dch-other"), base.session("db", .idle)]
        _ = try await command("web.list", [:])
        XCTAssertTrue(AgentWebPages.shared.pages.isEmpty)
        XCTAssertEqual(r.m.layout.order, [r.api])
        typeOnToNobody(r, "a namesake")
    }

    /// The pane was the only one, so it stays and is empty: Return there would start a shell.
    func testAfterAnAgentsCloseReturnStartsNothingInTheEmptyPane() async throws {
        let r = try await rig(alone: true)
        XCTAssertTrue(r.m.focusSelection())
        XCTAssertTrue(r.pageHasKeys)
        _ = try await command("web.close", ["block": .string(try XCTUnwrap(r.ids.first))])
        XCTAssertTrue(r.m.layout.panes.count == 1 && r.m.layout.panes.first?.target == nil)
        typeOnToNobody(r, "empty")
    }

    func testAPageThatCrashesLeavesTheKeysToNobody() async throws {
        let r = try await rig()
        enter(r)
        r.page.guardian.webViewWebContentProcessDidTerminate(r.page)
        crashed(r)
    }

    /// #2846: the crashed block keeps its view when the proxy dies.
    func testADeadProxyLeavesTheKeysToNobody() async throws {
        let r = try await rig()
        enter(r)
        r.page.guardian.block?.proxyDied()
        crashed(r)
    }

    private func crashed(_ r: Rig) {
        AgentWebPages.shared.refresh()
        XCTAssertEqual(AgentWebPages.shared.pages.values.first?.shown?.phase, .crashed)
        XCTAssertEqual(r.m.layout.order, [r.api, r.web], "the pane stays")
        XCTAssertEqual(r.m.layout.focused, r.web)
        typeOnToNobody(r, "crashed")
        XCTAssertTrue(r.win.performKeyEquivalent(with: key(r.win, 33, "[", .command)))
        XCTAssertEqual(r.win.webKeys?.isQuiet, false, "a chord ends it")
        XCTAssertTrue(terminalHasKeys(r))
    }

    /// The tab's x and Command-W are the person's: the pane beside takes the keyboard.
    func testThePersonsOwnCloseHandsTheKeyboardOn() async throws {
        for x in [true, false] {
            let r = try await rig()
            enter(r)
            if x { AgentWebPages.shared.close(try XCTUnwrap(r.ids.first)) } else {
                XCTAssertTrue(r.win.performKeyEquivalent(with: key(r.win, 13, "w", .command)))
            }
            XCTAssertEqual(r.m.layout.order, [r.api])
            XCTAssertEqual(r.win.webKeys?.isQuiet, false)
            XCTAssertTrue(terminalHasKeys(r), "x \(x): \(String(describing: r.win.firstResponder))")
            XCTAssertFalse(r.win.performKeyEquivalent(with: key(r.win, 0, "a")), "x \(x)")
        }
    }

    /// An agent's new layout, switch and delete take the pane off the screen; none gives the keyboard away.
    func testAnAgentsLayoutChangeLeavesTheKeysToNobody() async throws {
        let r = try await rig(), old = r.m.layout.id
        enter(r)
        _ = try ControlLayouts.new([:])
        XCTAssertNotEqual(r.m.layout.id, old)
        typeOnToNobody(r, "new")
        _ = try ControlLayouts.switchTo(["id": .string(old.uuidString)])
        XCTAssertEqual(r.m.layout.id, old)
        typeOnToNobody(r, "switch")
        XCTAssertTrue(r.m.focusSelection())
        let back = await until { r.host.layoutSubtreeIfNeeded(); return r.pageHasKeys }
        XCTAssertTrue(back)
        _ = try ControlLayouts.delete(["id": .string(old.uuidString)])
        XCTAssertTrue(AgentWebPages.shared.pages.isEmpty)
        typeOnToNobody(r, "delete")
    }

    /// The page went, so a terminal pane has the focus. A layout.set that is refused deletes the layout it made and comes back to
    /// that pane; one that works shows two terminals. Neither gives a terminal the keyboard.
    func testAnAgentsLayoutSetLeavesTheKeysToNobody() async throws {
        let r = try await rig(), old = r.m.layout.id
        enter(r)
        _ = try await command("web.close", ["block": .string(try XCTUnwrap(r.ids.first))])
        typeOnToNobody(r, "closed")
        let two: [String: ControlJSON] = ["layout": .string("side-by-side"), "left": .string("api"), "right": .string("db")]
        r.m.paneArea = CGRect(x: 0, y: 0, width: 400, height: 300)
        XCTAssertThrowsError(try ControlSessions.setLayout(two)) {
            XCTAssertEqual(($0 as? ControlError)?.message, PaneRefusal.noRoom.notice)
        }
        XCTAssertEqual(r.m.layout.id, old)
        typeOnToNobody(r, "refused")
        r.m.paneArea = AgentWindowD1Tests.wideArea
        _ = try ControlSessions.setLayout(two)
        XCTAssertEqual(r.m.layout.order.count, 2)
        typeOnToNobody(r, "side by side")
    }

    /// The person gave the keyboard to something else before the page ended: its keys work on.
    func testAPageThatEndsWithoutTheKeyboardSilencesNothing() async throws {
        for stats in [true, false] {
            let r = try await rig()
            r.m.statsRunner = AgentStatsTests.FakeRunner(.failure(AgentStatsFailure(reason: "none")))
            enter(r)
            if stats { r.m.openStats() } else { r.win.sendEvent(mouse(.leftMouseDown, NSPoint(x: 20, y: 40), r.win)) }
            _ = try await command("web.close", ["block": .string(try XCTUnwrap(r.ids.first))])
            XCTAssertEqual(r.win.webKeys?.isQuiet, false, "stats \(stats)")
        }
    }

    // MARK: - 2c. What an agent does while the person types (#2852)

    /// Long enough for the panes to be drawn again and for a delayed first responder.
    private func drawn(_ r: Rig) async throws {
        for _ in 0..<20 {
            r.host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    /// The keyboard is in the live terminal of the focused pane.
    private func enterTerminal(_ r: Rig, line: UInt = #line) async throws -> NSView {
        r.m.focusSelection()
        let live = await until { r.host.layoutSubtreeIfNeeded(); return r.m.terminal.view.map { $0 === r.win.firstResponder } == true }
        XCTAssertTrue(live, "\(String(describing: r.win.firstResponder))", line: line)
        return try XCTUnwrap(r.m.terminal.view, line: line)
    }

    /// sessions.new with every outside effect replaced.
    private func startable(_ r: Rig) -> AgentWindowD1Tests.SpawnCalls {
        let spawns = AgentWindowD1Tests.SpawnCalls(), island = AgentIslandController()
        island.historyDirs = { ["/tmp/dch-test"] }
        island.io = AgentPromptIO(read: { _ in "" }, status: { _ in "" }, send: { _, _ in }, noMirror: { _ in true })
        r.m.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 46, 1])
        r.m.island = { island }
        r.m.home = "/Users/example"
        r.m.shell = "/bin/fish"
        r.m.folderExists = { $0.hasPrefix("/Users/example") }
        r.m.spawnSession = { folder, argv, name, done in
            spawns.calls.append((folder, argv, name))
            spawns.done.append(done)
            return AgentSessionKey(dir: "/tmp/dch-test", name: name ?? "?")
        }
        return spawns
    }

    private func start(_ name: String) throws {
        _ = try ControlSessions.new(["agent": .string("claude"), "name": .string(name), "cwd": .string("/Users/example/web")])
    }

    /// dch answers the last start, and the session is in the list.
    private func list(_ name: String, _ r: Rig, _ spawns: AgentWindowD1Tests.SpawnCalls) {
        spawns.done.last?(base.paneKey(name), nil)
        r.m.store?.sessions.append(base.session(name, .idle))
    }

    /// The page view stays in the window and keeps the keyboard while other panes open and close beside it: not for a moment
    /// does something else have it.
    func testAPaneAnAgentOpensLeavesThePageItsKeyboard() async throws {
        let r = try await rig(db: true), page = r.page
        try await drawn(r)
        var others: [String] = [], times = 0
        let watch = r.win.publisher(for: \.firstResponder).dropFirst().sink { now in
            times += 1
            if now !== page { others.append(String(describing: now)) }
        }
        defer { watch.cancel() }
        enter(r)
        XCTAssertGreaterThan(times, 0, "the watch sees a change")
        others = []
        let layout = r.m.layout.id
        _ = try await command("web.open", ["url": .string(try XCTUnwrap(r.page.url?.absoluteString))], from: "db")
        XCTAssertEqual(r.m.layout.order.count, 4, "the page of db has a pane")
        try await drawn(r)
        XCTAssertTrue(r.pageHasKeys, "web.open: \(String(describing: r.win.firstResponder))")
        XCTAssertEqual(others, [], "web.open")
        await typing(r, "ab")

        r.m.store?.sessions.append(base.session("web", .idle))
        let made = try ControlSessions.beside(["session": .string("web"), "beside": .string("api")])
        XCTAssertEqual(r.m.layout.order.count, 5)
        try await drawn(r)
        XCTAssertTrue(r.pageHasKeys, "layout.beside: \(String(describing: r.win.firstResponder))")
        XCTAssertEqual(others, [], "layout.beside")
        made.change?.undo?()
        XCTAssertEqual(r.m.layout.order.count, 4)
        try await drawn(r)
        XCTAssertTrue(r.pageHasKeys, "its undo: \(String(describing: r.win.firstResponder))")
        XCTAssertEqual(others, [], "its undo")
        XCTAssertEqual(r.m.layout.id, layout)
        XCTAssertEqual(r.m.layout.focused, r.web)
        _ = await js(r.page, "(LOG=[],1)")
        await typing(r, "ab")
    }

    /// No form, and the new session in a pane of its own, however late it is listed.
    func testAnAgentsNewSessionLeavesThePersonsKeyboard() async throws {
        for page in [true, false] {
            let r = try await rig(), spawns = startable(r)
            var holds: NSView = r.page
            if page { enter(r) } else { holds = try await enterTerminal(r) }
            let focused = r.m.layout.focused, row = r.m.selection
            r.m.paneArea = AgentWindowD1Tests.wideArea
            try start("web")
            XCTAssertEqual(spawns.calls.map(\.name), ["web"], "page \(page)")
            XCTAssertTrue(r.m.newSession == nil, "page \(page): no form")
            try await drawn(r)
            XCTAssertTrue(r.win.firstResponder === holds, "page \(page), started: \(String(describing: r.win.firstResponder))")
            r.m.now = { AgentWindowD1Tests.now + 600 }
            r.m.paneArea = AgentWindowD1Tests.wideArea
            list("web", r, spawns)
            let landed = await until(.seconds(5)) { r.m.layout.panes.contains { $0.target == self.base.paneTarget("web") } }
            XCTAssertTrue(landed, "page \(page): \(r.m.layout)")
            try await drawn(r)
            XCTAssertEqual(r.m.layout.order.count, 3, "page \(page)")
            XCTAssertEqual(r.m.layout.focused, focused, "page \(page)")
            XCTAssertEqual(r.m.selection, row, "page \(page)")
            XCTAssertTrue(r.m.unseenStarts.isEmpty, "page \(page)")
            XCTAssertTrue(r.win.firstResponder === holds, "page \(page), listed: \(String(describing: r.win.firstResponder))")
        }
    }

    /// #3642: the start itself opened the pane beside the page, so layout.beside finds it shown: it closes with its shell all
    /// the same. Without layout.beside it stays. The page keeps the keyboard.
    func testAShellThatItsOwnStartPutBesideAPageGoesWhenItHasEnded() async throws {
        for asked in [true, false] {
            let r = try await rig(), spawns = startable(r)
            enter(r)
            try land("web", r, spawns)
            XCTAssertEqual(r.m.layout.order.count, 3, "asked \(asked): \(r.m.layout)")
            if asked {
                let made = try ControlSessions.beside(["session": .string("web"), "beside": .string("api")])
                XCTAssertTrue(made.change == nil, "shown already")
            }
            r.m.store?.sessions.removeAll { $0.key == base.paneKey("web") }
            var gone = base.record("web", ago: 0)
            gone.ended = r.m.now()
            r.m.store?.history = [gone]
            XCTAssertEqual(r.m.layout.order.count, asked ? 2 : 3, "asked \(asked)")
            try await drawn(r)
            XCTAssertEqual(r.m.layout.focused, r.web, "asked \(asked)")
            XCTAssertTrue(r.pageHasKeys, "asked \(asked): \(String(describing: r.win.firstResponder))")
        }
    }

    /// With the keyboard in the sidebar an agent start shows the form and takes the pane, and so does the own start of the
    /// person, whatever has the keyboard.
    func testEveryOtherNewSessionTakesTheKeyboard() async throws {
        for own in [true, false] {
            let r = try await rig(), spawns = startable(r)
            if own {
                enter(r)
                r.m.openNewSession()
                r.m.setNewSessionName("web")
                r.m.setNewSessionFolder("/Users/example/web")
                XCTAssertTrue(r.m.startNewSession(persist: false))
            } else {
                r.m.dropPendingFocus()
                r.win.sidebarFocused = true
                XCTAssertTrue(r.win.makeFirstResponder(nil))
                XCTAssertFalse(r.m.personTypes)
                try start("web")
            }
            XCTAssertEqual(r.m.newSession?.starting?.name, "web", "own \(own)")
            list("web", r, spawns)
            let landed = await until(.seconds(5)) { r.m.focusedTarget == self.base.paneTarget("web") }
            XCTAssertTrue(landed, "own \(own)")
            XCTAssertTrue(r.m.newSession == nil, "own \(own)")
            XCTAssertTrue(terminalHasKeys(r), "own \(own): \(String(describing: r.win.firstResponder))")
        }
    }

    /// The images are written after the reply; by then the person has a form of their own open. A start that fails says so.
    func testAnUnseenStartLeavesTheFormOfThePersonAlone() async throws {
        let r = try await rig(), spawns = startable(r)
        r.m.promptImagesDir = tempDir("images")
        var write: (@MainActor @Sendable (AgentPromptImages.Outcome) -> Void)?
        ControlSessions.storeImages = { _, _, done in write = done }
        var said: [String] = []
        r.m.sayFirst = { key, text, _, _ in said.append("\(key.name) \(text)") }
        enter(r)
        _ = try ControlSessions.new(["agent": .string("claude"), "name": .string("web"), "cwd": .string("/Users/example/web"),
                                     "prompt": .string("hello"), "images": .array([.string("/Users/example/a.png")])])
        XCTAssertEqual(spawns.calls.count, 0, "not before the images are written")
        XCTAssertTrue(r.m.newSession == nil)
        r.m.openNewSession()
        r.m.setNewSessionName("mine")
        var out = AgentPromptImages.Outcome()
        out.made = [.init(path: "/Users/example/b.png", thumb: nil)]
        write?(out)
        XCTAssertEqual(spawns.calls.map(\.name), ["web"])
        XCTAssertEqual(r.m.newSession?.name, "mine")
        XCTAssertTrue(r.m.newSession?.starting == nil && r.m.newSession?.images.isEmpty == true)
        spawns.done.last?(base.paneKey("web"), nil)
        XCTAssertEqual(r.m.unseenStarts.map { $0.key.name }, ["web"])
        XCTAssertTrue(said.count == 1 && said.last?.contains("b.png") == true, "\(said)")
        r.m.cancelNewSession()
        r.m.now = { AgentWindowD1Tests.now + 600 }
        r.m.refresh()
        XCTAssertTrue(r.m.unseenStarts.isEmpty)
        XCTAssertEqual(r.m.dirLine?.text, AgentWindowModel.notListedText("web", command: false))
    }

    /// No place for a pane, by a zoom of the person or by the size of the window: the session is in the sidebar, nothing else moves.
    func testAnUnseenStartWithoutRoomIsInTheSidebarOnly() async throws {
        for zoom in [true, false] {
            let r = try await rig(), spawns = startable(r), web = base.paneKey("web")
            enter(r)
            if zoom {
                XCTAssertTrue(r.win.performKeyEquivalent(with: key(r.win, 36, "\r", [.command, .shift])))
                XCTAssertEqual(r.m.layout.zoomed, r.web)
                try await drawn(r)
                XCTAssertTrue(r.pageHasKeys, "zoomed: \(String(describing: r.win.firstResponder))")
            }
            try start("web")
            spawns.done.last?(web, nil)
            XCTAssertEqual(r.m.unseenStarts.map { $0.key.name }, ["web"], "zoom \(zoom)")
            if !zoom { r.m.paneArea = CGRect(x: 0, y: 0, width: 700, height: 300) }   // two panes fit, a third does not
            let before = r.m.layout, row = r.m.selection
            r.m.store?.sessions.append(base.session("web", .idle))
            let landed = await until(.seconds(5)) { r.m.unseenStarts.isEmpty }
            XCTAssertTrue(landed, "zoom \(zoom)")
            try await drawn(r)
            XCTAssertTrue(r.m.row(.live(web))?.session != nil, "zoom \(zoom): in the sidebar")
            XCTAssertEqual(r.m.layout, before, "zoom \(zoom)")
            XCTAssertEqual(r.m.selection, row, "zoom \(zoom)")
            XCTAssertTrue(r.m.newSession == nil && r.m.dirLine == nil, "zoom \(zoom)")
            XCTAssertTrue(r.pageHasKeys, "zoom \(zoom): \(String(describing: r.win.firstResponder))")
        }
    }

    /// dch refuses the start: its sentence is on the status line of the sidebar, and the name is free again.
    func testAnUnseenStartThatFailsSaysSoInTheSidebar() async throws {
        let r = try await rig(), spawns = startable(r), why = "dch: no such folder"
        enter(r)
        try start("web")
        XCTAssertTrue(r.m.spawnTaken.contains("web"), "claimed until dch answers")
        spawns.done.last?(nil, why)
        XCTAssertEqual(r.m.dirLine?.text, why)
        XCTAssertTrue(r.m.store?.actions.values.contains(why) == true)
        XCTAssertTrue(r.m.unseenStarts.isEmpty)
        XCTAssertFalse(r.m.spawnTaken.contains("web"))
        XCTAssertTrue(r.m.newSession == nil)
        XCTAssertEqual(r.m.layout.order, [r.api, r.web])
        try await drawn(r)
        XCTAssertTrue(r.pageHasKeys, "\(String(describing: r.win.firstResponder))")
    }

    /// #2857: an area with room for six panes, and the frames of the panes in it, whatever the window has room for.
    private static let hugeArea = CGRect(x: 0, y: 0, width: 6000, height: 4000)
    private func frames(_ m: AgentWindowModel) -> [UUID: CGRect] {
        guard case .tiled(let f) = m.layout.frames(in: Self.hugeArea, minimum: .zero, splitsEnabled: true) else { return [:] }
        return f
    }

    /// An agent starts `name` while the person types, dch answers and the session is listed, all in this turn.
    private func land(_ name: String, _ r: Rig, _ spawns: AgentWindowD1Tests.SpawnCalls, line: UInt = #line) throws {
        XCTAssertTrue(r.m.personTypes, "\(name): the person types", line: line)
        try start(name)
        XCTAssertTrue(r.m.newSession == nil, "\(name): no form", line: line)
        r.m.paneArea = Self.hugeArea
        list(name, r, spawns)
        XCTAssertTrue(r.m.unseenStarts.isEmpty, "\(name) landed", line: line)
    }

    /// #2857: a field of the window (the real History filter) keeps the keyboard, the text and the selection through an
    /// agent's start and its layout changes, a refused one too: no terminal gets it.
    func testAnAgentLeavesAFieldThePersonTypesInAlone() async throws {
        let two: [String: ControlJSON] = ["layout": .string("side-by-side"), "left": .string("api"), "right": .string("db")]
        let r = try await rig(), spawns = startable(r)
        r.m.store?.history = [base.record("old")]
        r.m.toggleHistoryFilter()
        r.m.dropPendingFocus()

        let has = await until { r.host.layoutSubtreeIfNeeded(); return r.win.firstResponder is NSTextView }
        XCTAssertTrue(has, "\(String(describing: r.win.firstResponder))")
        let typed = try XCTUnwrap(r.win.firstResponder as? NSTextView)
        typed.insertText("hello", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await drawn(r)
        typed.setSelectedRange(NSRange(location: 1, length: 3))
        var others: [String] = []
        let watch = r.win.publisher(for: \.firstResponder).dropFirst().sink { if $0 !== typed { others.append(String(describing: $0)) } }
        defer { watch.cancel() }
        func stays(_ step: String, line: UInt = #line) async throws {
            try await drawn(r)
            XCTAssertTrue(r.win.firstResponder === typed, "\(step): \(String(describing: r.win.firstResponder))", line: line)
            XCTAssertEqual(others, [], step, line: line)
            XCTAssertEqual(typed.string, "hello", step, line: line)
            XCTAssertEqual(typed.selectedRange(), NSRange(location: 1, length: 3), step, line: line)
            XCTAssertFalse(r.m.terminal.focusPending, "\(step): no terminal waits for the keyboard", line: line)
        }
        let focused = r.m.layout.focused, old = r.m.layout.id
        try land("web", r, spawns)
        XCTAssertEqual(r.m.layout.order.count, 3)
        XCTAssertEqual(r.m.layout.focused, focused)
        try await stays("sessions.new")
        r.m.paneArea = CGRect(x: 0, y: 0, width: 400, height: 300)
        XCTAssertThrowsError(try ControlSessions.setLayout(two))
        XCTAssertEqual(r.m.layout.id, old)
        try await stays("a refused layout.set")
        r.m.paneArea = AgentWindowD1Tests.wideArea
        let set = try ControlSessions.setLayout(two)
        try await stays("layout.set")
        set.undo?()
        XCTAssertEqual(r.m.layout.id, old)
        try await stays("its undo")
        let new = try ControlLayouts.new([:])
        try await stays("layouts.new")
        new.undo?()
        try await stays("the undo of layouts.new")
    }

    /// #2857: a text that is only read is no typing: the form is shown.
    func testATextToReadIsNoTyping() async throws {
        let r = try await rig()
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        tv.isEditable = false
        r.host.addSubview(tv)
        r.m.dropPendingFocus()
        XCTAssertTrue(r.win.makeFirstResponder(tv))
        XCTAssertFalse(r.m.personTypes)
        tv.isEditable = true
        XCTAssertTrue(r.m.personTypes)
    }

    /// #2857: listed and gone while the window was hidden, before or after dch answered: it did start, so nothing is said. One
    /// that was never listed says so, with its end once the History has it.
    func testAnUnseenStartThatEndedWhileHiddenDidStart() async throws {
        for listed in ["after", "before", "never"] {
            let r = try await rig(), spawns = startable(r), key = base.paneKey("web"), order = r.m.layout.order
            enter(r)
            try start("web")
            r.m.setVisible(false)
            if listed == "before" { r.m.store?.sessions.append(base.session("web", .idle)) }
            spawns.done.last?(key, nil)
            if listed == "after" { r.m.store?.sessions.append(base.session("web", .idle)) }
            r.m.store?.sessions.removeAll { $0.key == key }
            XCTAssertEqual(r.m.unseenStarts.map(\.key.name), ["web"], "\(listed): nothing lands while hidden")
            r.m.now = { AgentWindowD1Tests.now + 600 }
            r.m.setVisible(true)
            r.m.refresh()
            XCTAssertTrue(r.m.unseenStarts.isEmpty, listed)
            XCTAssertEqual(r.m.layout.order, order, listed)
            XCTAssertEqual(r.m.dirLine?.text, listed == "never" ? AgentWindowModel.notListedText("web", command: false) : nil, listed)
            guard listed == "never" else { continue }
            var ended = base.record("web")
            (ended.started, ended.end) = (AgentWindowD1Tests.now, "exit 3")
            r.m.store?.history = [ended]
            XCTAssertEqual(r.m.dirLine?.text, AgentWindowModel.notListedText("web", end: "exit 3", command: false))
        }
    }

    /// #2857: the name again after a first one that ended while the window was hidden: the second one still gets its pane.
    func testASecondUnseenStartOfANameIsNotDroppedWithTheFirst() async throws {
        let r = try await rig(), spawns = startable(r), key = base.paneKey("web")
        enter(r)
        try start("web")
        r.m.setVisible(false)
        list("web", r, spawns)
        r.m.store?.sessions.removeAll { $0.key == key }
        r.m.now = { AgentWindowD1Tests.now + 600 }   // the name is free again
        try start("web")
        spawns.done.last?(key, nil)
        XCTAssertEqual(r.m.unseenStarts.map(\.seen), [true, false])
        r.m.setVisible(true)
        r.m.refresh()
        XCTAssertEqual(r.m.unseenStarts.map(\.seen), [false], "the first one is over, the second waits")
        r.m.paneArea = AgentWindowD1Tests.wideArea
        r.m.store?.sessions.append(base.session("web", .idle))
        XCTAssertTrue(r.m.layout.panes.contains { $0.target == base.paneTarget("web") }, "\(r.m.layout)")
        XCTAssertTrue(r.m.unseenStarts.isEmpty)
    }

    /// #2857: the first start halves the pane the person types in, every later one the pane of the start before it.
    func testSeveralAgentStartsSplitThePersonsPaneOnce() async throws {
        let r = try await rig(), spawns = startable(r)
        enter(r)
        let whole = try XCTUnwrap(frames(r.m)[r.web])
        try land("one", r, spawns)
        let mine = try XCTUnwrap(frames(r.m)[r.web])
        XCTAssertLessThan(mine.width * mine.height, whole.width * whole.height, "beside the person's pane")
        for name in ["two", "three", "four"] {
            try land(name, r, spawns)
            XCTAssertEqual(frames(r.m)[r.web], mine, name)
        }
        XCTAssertEqual(r.m.layout.order.count, 6)
        XCTAssertEqual(r.m.layout.focused, r.web)

        // The cap: in the sidebar only.
        let full = r.m.layout
        try land("five", r, spawns)
        XCTAssertEqual(r.m.layout, full)
        XCTAssertTrue(r.m.row(.live(base.paneKey("five")))?.session != nil)
        XCTAssertTrue(r.m.dirLine == nil)
        try await drawn(r)
        XCTAssertTrue(r.pageHasKeys, "\(String(describing: r.win.firstResponder))")
    }

    /// #2857: what the person did with the last agent pane decides where the next start goes.
    func testWhereTheNextAgentStartGoesAfterThePersonsHand() async throws {
        for act in ["closed", "closed both", "took over", "focused", "other layout"] {
            let r = try await rig(), spawns = startable(r)
            enter(r)
            try land("one", r, spawns)
            try land("two", r, spawns)
            let one = try base.paneID(r.m, "one"), two = try base.paneID(r.m, "two"), home = r.m.layout.id
            var host = r.web
            switch act {
            case "closed":
                r.m.closePane(two)
                host = one
            case "closed both":
                r.m.closePane(two)
                r.m.closePane(one)
            case "took over":   // db in the pane of two: the newest that still shows its own session is one's
                r.m.choose(.live(base.paneKey("db")), into: two)
                XCTAssertTrue(r.m.layout.panes.contains { $0.id == two && $0.target == base.paneTarget("db") }, act)
                r.m.focusPane(r.web)
                host = one
            case "focused":
                r.m.focusPane(two)
                host = two
            default:
                XCTAssertTrue(r.m.newLayout() == nil, act)
                r.m.select(.live(base.paneKey("db")))
                host = r.m.layout.focused
            }
            r.m.focusSelection()
            let was = frames(r.m)
            try land("next", r, spawns)
            let now = frames(r.m), shrunk = was.filter { id, f in now[id].map { $0.width * $0.height < f.width * f.height } == true }.map(\.key)
            XCTAssertEqual(shrunk, [host], act)
            guard act == "other layout" else { continue }
            XCTAssertTrue(r.m.switchLayout(home) == nil)
            r.m.focusSelection()
            let before = frames(r.m)
            try land("back", r, spawns)
            XCTAssertEqual(frames(r.m)[r.web], before[r.web], "back in the first layout: beside the agent's pane there")
        }
    }

    /// #2857: the person opened their own form before the session was listed: it stays, and no pane opens over it.
    func testAnUnseenStartUnderThePersonsFormIsInTheSidebarOnly() async throws {
        let r = try await rig(), spawns = startable(r)
        enter(r)
        try start("web")
        r.m.openNewSession()
        r.m.setNewSessionName("mine")
        r.m.paneArea = AgentWindowD1Tests.wideArea
        let before = r.m.layout
        list("web", r, spawns)
        XCTAssertTrue(r.m.unseenStarts.isEmpty)
        XCTAssertEqual(r.m.layout, before)
        XCTAssertEqual(r.m.newSession?.name, "mine")
        XCTAssertTrue(r.m.newSession?.starting == nil)
        XCTAssertTrue(r.m.row(.live(base.paneKey("web")))?.session != nil)
        XCTAssertTrue(r.m.dirLine == nil)
    }

    /// #2857: the ways a start can go wrong before it lands: undone, the window closed, another program with the same name.
    func testTheLifeOfAnUnseenStart() async throws {
        // Undone before it is listed: nothing of that name to stop yet, and it lands as any other.
        var r = try await rig(), spawns = startable(r)
        enter(r)
        let change = try ControlSessions.new(["agent": .string("claude"), "name": .string("web"), "cwd": .string("/Users/example/web")])
        change.undo?()
        XCTAssertEqual(r.m.store?.sessions.map(\.name), ["api", "db"])
        r.m.paneArea = AgentWindowD1Tests.wideArea
        list("web", r, spawns)
        XCTAssertTrue(r.m.layout.panes.contains { $0.target == base.paneTarget("web") })

        // The window closed: dch's late answer opens nothing and starts no timer.
        r = try await rig()
        spawns = startable(r)
        enter(r)
        try start("web")
        r.m.close()
        var timers = 0
        r.m.scheduleDeadline = { timers += 1; return Timer(timeInterval: $0, repeats: false, block: $1) }
        let before = r.m.layout
        list("web", r, spawns)
        XCTAssertEqual(timers, 0)
        XCTAssertEqual(r.m.layout, before)

        // Another program started the name first: dch refuses, and that session gets no pane.
        r = try await rig()
        spawns = startable(r)
        enter(r)
        try start("web")
        r.m.paneArea = AgentWindowD1Tests.wideArea
        r.m.store?.sessions.append(base.session("web", .idle))
        XCTAssertFalse(r.m.layout.panes.contains { $0.target == base.paneTarget("web") }, "not ours before dch answers")
        spawns.done.last?(nil, "dch: web is running")
        r.m.refresh()
        XCTAssertTrue(r.m.unseenStarts.isEmpty)
        XCTAssertEqual(r.m.layout.order, [r.api, r.web])
        XCTAssertTrue(r.pageHasKeys, "\(String(describing: r.win.firstResponder))")
    }

    /// #2857: a start on another Mac: dch's failure is on the sidebar's line; a good one gets a pane once that Mac lists it.
    func testAnUnseenStartOnAnotherMac() async throws {
        let lister = AgentWindowRemoteRowsTests.Lister(AgentWindowRemoteRowsTests.fixture)
        let (m, _, calls) = AgentWindowRemoteSpawnTests().model(lister)
        shown = m
        _ = base.splitTerminals(m)
        m.cancelNewSession()

        func begin() throws {
            _ = try m.unseen { try ControlSessions.new(["agent": .string("claude"), "name": .string("new"), "host": .string("host-a"), "cwd": .string("/Users/example/web")]) }
        }
        try begin()
        XCTAssertTrue(m.newSession == nil)
        calls.done?(DchActionResult(status: 7, text: ["dch: host-a: unreachable: down"]))
        let said = await until(.seconds(15)) { m.dirLine != nil }
        XCTAssertTrue(said)
        XCTAssertTrue(m.unseenStarts.isEmpty)

        try begin()
        calls.done?(DchActionResult(status: 0))
        let waits = await until(.seconds(15)) { m.unseenStarts.count == 1 }
        XCTAssertTrue(waits)
        let focused = m.layout.focused, there = PaneTarget.remote(host: "host-a", name: "new")
        XCTAssertFalse(m.layout.panes.contains { $0.target == there })
        m.paneArea = AgentWindowD1Tests.wideArea
        lister.answer(AgentWindowRemoteRowsTests.fixture.replacingOccurrences(of: "[{\"name\":\"api\"", with:
            "[{\"name\":\"new\",\"alias\":\"\",\"host\":\"host-a\",\"state\":\"idle\",\"stale\":false,\"cwd\":null},{\"name\":\"api\""))
        m.remoteClock = { 1_000_000 }
        let landed = await until(.seconds(15)) { m.refresh(); return m.layout.panes.contains { $0.target == there } }
        XCTAssertTrue(landed, "\(m.layout) \(m.remoteSessions.map(\.name))")
        XCTAssertEqual(m.layout.focused, focused)
        XCTAssertTrue(m.unseenStarts.isEmpty)
    }

    /// layout.set and layouts.new take the page or the terminal off the screen: nobody has the keyboard, also after the undo.
    func testAnAgentsLayoutChangeAndItsUndoGiveNoOtherPaneTheKeyboard() async throws {
        let two: [String: ControlJSON] = ["layout": .string("side-by-side"), "left": .string("api"), "right": .string("db")]
        for page in [true, false] {
            let r = try await rig(), old = r.m.layout.id
            if page { enter(r) } else { _ = try await enterTerminal(r) }
            try await Task.sleep(for: .seconds(1))   // the page view leaves the window below
            r.m.paneArea = AgentWindowD1Tests.wideArea
            let set = try ControlSessions.setLayout(two)
            XCTAssertNotEqual(r.m.layout.id, old)
            typeOnToNobody(r, "page \(page), set")
            set.undo?()
            XCTAssertEqual(r.m.layout.id, old)
            typeOnToNobody(r, "page \(page), set undone")
            try await drawn(r)
            typeOnToNobody(r, "page \(page), set undone, drawn")
            XCTAssertTrue(r.m.focusSelection())
            func back() async -> Bool {
                await until { r.host.layoutSubtreeIfNeeded(); return page ? r.pageHasKeys : r.m.terminal.view.map { $0 === r.win.firstResponder } == true }
            }
            var has = await back()
            XCTAssertTrue(has, "page \(page)")

            let new = try ControlLayouts.new([:])
            typeOnToNobody(r, "page \(page), new")
            XCTAssertTrue(r.m.switchLayout(old) == nil)   // the person
            has = await back()
            XCTAssertTrue(has, "page \(page), the person is back")
            new.undo?()
            try await drawn(r)
            XCTAssertEqual(r.m.layouts?.layouts.count, 1)
            has = await back()
            XCTAssertTrue(has, "page \(page): the undo took a layout that is not on screen")
        }
    }

    /// A refused layout.set comes back to the pane the person types in: that one has the keyboard again.
    func testARefusedLayoutSetGivesTheKeyboardBack() async throws {
        for page in [true, false] {
            let r = try await rig(), old = r.m.layout.id
            if page { enter(r) } else { _ = try await enterTerminal(r) }
            try await Task.sleep(for: .seconds(1))
            r.m.paneArea = CGRect(x: 0, y: 0, width: 400, height: 300)
            XCTAssertThrowsError(try ControlSessions.setLayout(["layout": .string("side-by-side"), "left": .string("api"), "right": .string("db")]))
            r.m.paneArea = AgentWindowD1Tests.wideArea
            XCTAssertEqual(r.m.layout.id, old)
            let back = await until {
                r.host.layoutSubtreeIfNeeded()
                return page ? r.pageHasKeys : r.m.terminal.view.map { $0 === r.win.firstResponder } == true
            }
            XCTAssertTrue(back, "page \(page): \(String(describing: r.win.firstResponder))")
            XCTAssertEqual(r.win.webKeys?.isQuiet, false, "page \(page)")
        }
    }

    /// "Browser pane for Claude" turned off: the page and its pane go, and no terminal gets what the person types on.
    func testTheSettingsSwitchLeavesTheKeysToNobody() async throws {
        let r = try await rig()
        enter(r)
        try await Task.sleep(for: .seconds(1))
        AgentWebPages.shared.switched(on: false)
        XCTAssertTrue(AgentWebPages.shared.pages.isEmpty)
        XCTAssertEqual(r.m.layout.order, [r.api])
        typeOnToNobody(r, "switched off")
        try await drawn(r)
        typeOnToNobody(r, "switched off, drawn")
    }

    /// Back from another app the focused pane has the keyboard. A panel of Prosper that closes changes nothing, also after the
    /// person was in another app and came back to that panel.
    func testComingBackFromAnotherAppEndsTheQuiet() async throws {
        let r = try await rig(), center = AgentWebKeys.center
        enter(r)
        _ = try await command("web.close", ["block": .string(try XCTUnwrap(r.ids.first))])
        let keys = try XCTUnwrap(r.win.webKeys)
        keys.windowCame()
        typeOnToNobody(r, "a panel closed")
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(100))
        keys.windowCame()
        typeOnToNobody(r, "a panel closed later")
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        keys.windowCame()
        XCTAssertFalse(keys.isQuiet)
        XCTAssertTrue(terminalHasKeys(r), "\(String(describing: r.win.firstResponder))")
        XCTAssertFalse(r.win.isKeyWindow)
    }

    // MARK: - 3. A page never takes the keyboard

    func testAPageThatFocusesInALoopTakesNothing() async throws {
        let r = try await rig(Self.page + "<script>setInterval(()=>{i.blur();i.focus()},10)</script>")
        for _ in 0..<5 {
            r.win.sendEvent(key(r.win, 7, "x"))
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertEqual(r.terminal.saw, Array(repeating: "down 7", count: 5))
        XCTAssertTrue(r.win.firstResponder === r.terminal)
        enter(r)
        r.m.focusPane(r.api)   // the person goes on in the other pane
        XCTAssertTrue(r.win.makeFirstResponder(r.terminal))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(r.win.firstResponder === r.terminal)
        XCTAssertEqual(r.terminal.lost, 1, "to the pane key only")
    }

    /// An agent clicks into a text field and presses Tab past it: WebKit asks the window for the keyboard both times.
    func testAnAgentsClickAndTabLeaveTheKeyboardWhereItIs() async throws {
        let r = try await rig()
        let field = NSTextField(frame: NSRect(x: 0, y: 10, width: 60, height: 20))
        r.host.addSubview(field)
        (r.page.nextKeyView, r.terminal.nextKeyView) = (r.terminal, r.page)
        for person in [r.terminal, field] as [NSView] {
            XCTAssertTrue(r.win.makeFirstResponder(person))
            let holds = r.win.firstResponder
            _ = await js(r.page, "(document.activeElement.blur(),1)")
            let id = try XCTUnwrap(r.ids.first), seen = try await command("web.snapshot", ["block": .string(id)])
            guard case .array(let nodes)? = seen["nodes"] else { return XCTFail("no nodes in \(seen)") }
            let refs = nodes.compactMap { n -> ControlJSON? in if case .object(let o) = n, o["ref"] != nil { o["ref"] } else { nil } }
            let done = try await command("web.click", ["block": .string(id), "ref": try XCTUnwrap(refs.first, "\(nodes)")])
            XCTAssertEqual(done["done"], .bool(true), "\(done)")
            let inField = await until(.seconds(5)) { await self.js(r.page, "document.activeElement.id") == "i" }
            XCTAssertTrue(inField)
            XCTAssertTrue(r.win.firstResponder === holds, "\(String(describing: r.win.firstResponder))")
            _ = await js(r.page, "(LET=1)")
            let tab = await r.page.input.press(.tab)
            XCTAssertEqual(tab, .done)
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(r.win.firstResponder === holds, "\(String(describing: r.win.firstResponder))")
        }
        XCTAssertEqual(r.terminal.saw, [])
    }

    // MARK: - 4. The app's own key monitors

    func testAnAgentsKeyIsNotThePersons() async throws {
        let r = try await rig(), guards = r.page.input.guards
        let mine = key(r.win, 53, "\u{1b}"), up = key(r.win, 53, "\u{1b}"), person = key(r.win, 53, "\u{1b}")
        XCTAssertFalse(WebInput.isAgents(mine), "no action ran yet")
        guards.begin(r.page)
        guards.sent = [.init(down: mine, up: up)]
        XCTAssertTrue(WebInput.isAgents(mine))
        XCTAssertTrue(WebInput.isAgents(up))
        XCTAssertFalse(WebInput.isAgents(person))

        XCTAssertFalse(MixerEscape.takes(mine))
        XCTAssertTrue(MixerEscape.takes(person))
        XCTAssertFalse(MixerEscape.takes(key(r.win, 36, "\r")))

        let recorder = RecorderView(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        recorder.recording = true
        XCTAssertTrue(recorder.handle(mine) === mine)
        XCTAssertTrue(recorder.recording, "Claude's Escape does not end the recording")
        XCTAssertTrue(recorder.handle(person) === person)
        XCTAssertFalse(recorder.recording)
        guards.sent = []
        guards.lift()
    }

    // MARK: - 5. The person takes over

    func testThePersonsKeyInterruptsTheAgent() async throws {
        let r = try await rig()
        enter(r)
        _ = await js(r.page, "(i.focus(),1)")
        var typed = false
        r.page.input.pause = { [weak self] wait in
            if !typed, let self {
                typed = true
                r.win.sendEvent(self.key(r.win, 7, "x"))
            }
            try? await Task.sleep(for: wait)
        }
        let result = await r.page.input.type("abcdef", asKeys: true)
        XCTAssertTrue(typed)
        guard case .interrupted(let sent) = result else { return XCTFail("\(result)") }
        XCTAssertLessThan(sent, 6)
        await logged(r, "key x")
    }

    // MARK: - #2859: a field that would go with its pane

    private enum PaneField: String, CaseIterable { case find, header, layout, filter, search }

    /// Two layouts, `home` (api and its browser pane, or db's too) shown and `spare` (db); db needs the person.
    private func twoLayouts(db: Bool = false) async throws -> (r: Rig, home: UUID, spare: UUID) {
        let r = try await rig(db: db), home = r.m.layout.id
        XCTAssertTrue(r.m.newLayout() == nil)
        let spare = r.m.layout.id
        r.m.select(.live(base.paneKey("db")))
        XCTAssertTrue(r.m.switchLayout(home) == nil)
        r.m.store?.sessions = [base.session("api", .idle, agent: "claude"), base.session("db", .blocked)]
        let listed = await until { r.m.nextNeedingYou() == .live(self.base.paneKey("db")) }
        XCTAssertTrue(listed)
        XCTAssertEqual(r.m.layouts?.layouts.map(\.id), [home, spare])
        return (r, home, spare)
    }

    private func fields(_ v: NSView) -> [NSTextField] { base.focusViews(v, NSTextField.self) }

    /// The person types "hello" in the real field, "ell" is selected.
    private func typeHello(in field: PaneField, _ r: Rig, name: String = "api", line: UInt = #line) async throws -> NSTextView {
        r.m.dropPendingFocus()
        switch field {
        case .find:
            _ = try await enterTerminal(r, line: line)
            r.m.terminal.openFind()
        case .header:   // only the header of a pane that is shown alone has the field
            if r.m.layout.zoomed == nil, r.m.layout.order.count > 1 { XCTAssertTrue(r.win.performKeyEquivalent(with: key(r.win, 36, "\r", [.command, .shift])), line: line) }
            r.m.openRenameField(AgentRenameEdit(key: base.paneKey(name), text: ""))
        case .layout:
            r.m.beginLayoutRename(r.m.layout.id)
        case .filter, .search:
            XrayPanels.searchTab = { true }
            XrayPanels.dch = XrayPanelTasksTests.gate([1, 78, 0])
            XrayPanels.run = XrayPanelTasksTests.FakeRun().run
            let p = XrayPanelModel(target: try XCTUnwrap(XrayTarget.of(r.m.selectedRow), line: line), tab: field == .filter ? .tasks : .search)
            p.apply(tasks: (0, XrayPanelTasksTests.tasksOut), memory: (0, XrayPanelTasksTests.ndjson(XrayPanelTasksTests.memory)))
            p.finishOpen()
            XrayPanels.shared.open[r.m.layout.focused] = p
            let name = field == .filter ? "Filter" : "Search"
            let there = await until { r.host.layoutSubtreeIfNeeded(); return self.fields(r.host).contains { $0.placeholderString == name } }
            XCTAssertTrue(there, "\(field): \(fields(r.host).map { $0.placeholderString ?? "" })", line: line)
            let f = try XCTUnwrap(fields(r.host).first { $0.placeholderString == name }, line: line)
            XCTAssertTrue(r.win.makeFirstResponder(f), line: line)
        }
        let has = await until { r.host.layoutSubtreeIfNeeded(); return r.win.firstResponder is NSTextView }
        XCTAssertTrue(has, "\(field): \(String(describing: r.win.firstResponder))", line: line)
        let typed = try XCTUnwrap(r.win.firstResponder as? NSTextView, line: line)
        typed.insertText("hello", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await drawn(r)
        typed.setSelectedRange(NSRange(location: 1, length: 3))
        return typed
    }

    private func stays(_ typed: NSTextView, _ r: Rig, _ what: String, line: UInt = #line) async throws {
        try await drawn(r)
        XCTAssertTrue(r.win.firstResponder === typed, "\(what): \(String(describing: r.win.firstResponder))", line: line)
        XCTAssertEqual(typed.string, "hello", what, line: line)
        XCTAssertEqual(typed.selectedRange(), NSRange(location: 1, length: 3), what, line: line)
    }

    private static let sideBySide: [String: ControlJSON] = ["layout": .string("side-by-side"), "left": .string("api"), "right": .string("db")]

    /// Every command of an agent that would show another layout is refused in each of the fields, and nothing has changed.
    func testAnAgentCannotCloseTheFieldThePersonTypesIn() async throws {
        for field in PaneField.allCases {
            let (r, home, spare) = try await twoLayouts(), typed = try await typeHello(in: field, r)
            let before = (r.m.layout, r.m.layouts, r.m.layoutWrites, r.m.selection)
            let commands: [(String, () throws -> Void)] = [
                ("layout.set", { _ = try ControlSessions.setLayout(Self.sideBySide) }),
                ("layouts.switch", { _ = try ControlLayouts.switchTo(["id": .string(spare.uuidString)]) }),
                ("layouts.new", { _ = try ControlLayouts.new([:]) }),
                ("layouts.delete", { _ = try ControlLayouts.delete(["id": .string(home.uuidString)]) }),
                ("sessions.focus", { _ = try ControlSessions.focus(["name": .string("db")]) }),
                ("window.nextNeedsYou", { _ = try ControlNav.nextNeedsYou() }),
            ]
            for (name, run) in commands {
                let what = "\(field), \(name)"
                XCTAssertThrowsError(try run(), what) { XCTAssertEqual(($0 as? ControlError)?.message, ControlSessions.fieldOpen, what) }
                XCTAssertEqual(r.m.layout, before.0, what)
                XCTAssertTrue(r.m.layouts == before.1, what)
                XCTAssertEqual(r.m.layoutWrites, before.2, what)
                XCTAssertEqual(r.m.selection, before.3, what)
            }
            try await stays(typed, r, "\(field)")
        }
    }

    /// The row of another layout has the field: its delete is refused, the delete of a third one is not.
    func testAnAgentCannotDeleteTheLayoutThePersonRenames() async throws {
        let (r, home, spare) = try await twoLayouts()
        XCTAssertTrue(r.m.newLayout() == nil)
        let third = r.m.layout.id
        XCTAssertTrue(r.m.switchLayout(home) == nil)
        r.m.dropPendingFocus()
        r.m.beginLayoutRename(spare)
        let has = await until { r.host.layoutSubtreeIfNeeded(); return r.win.firstResponder is NSTextView }
        XCTAssertTrue(has, "\(String(describing: r.win.firstResponder))")
        XCTAssertThrowsError(try ControlLayouts.delete(["id": .string(spare.uuidString)])) {
            XCTAssertEqual(($0 as? ControlError)?.message, ControlSessions.fieldOpen)
        }
        XCTAssertEqual(r.m.layoutRenaming, spare)
        _ = try ControlLayouts.delete(["id": .string(third.uuidString)])
        try await drawn(r)
        XCTAssertEqual(r.m.layouts?.layouts.map(\.id), [home, spare])
        XCTAssertEqual(r.m.layoutRenaming, spare)
        XCTAssertTrue(r.win.firstResponder is NSTextView, "\(String(describing: r.win.firstResponder))")
    }

    /// The pane stays: the change goes through, and the field keeps the keyboard, its text and the selection.
    func testAnAgentsChangeThatKeepsThePaneLeavesTheField() async throws {
        for field in [PaneField.find, .layout] {
            let (r, home, spare) = try await twoLayouts(db: true), spawns = startable(r), typed = try await typeHello(in: field, r)
            _ = try ControlLayouts.rename(["id": .string(spare.uuidString), "name": .string("other")])
            try await stays(typed, r, "\(field), layouts.rename")
            try land("web", r, spawns)
            XCTAssertEqual(r.m.layout.order.count, 4, "\(field)")
            try await stays(typed, r, "\(field), sessions.new")
            _ = try ControlSessions.focus(["name": .string("db")])
            XCTAssertEqual(r.m.focusedTarget, base.paneTarget("db"), "\(field)")
            try await stays(typed, r, "\(field), sessions.focus")
            _ = try ControlLayouts.delete(["id": .string(spare.uuidString)])
            XCTAssertEqual(r.m.layouts?.layouts.map(\.id), [home], "\(field)")
            try await stays(typed, r, "\(field), layouts.delete of another one")
        }
    }

    /// An open field without the keyboard: nobody types, so the layout changes as before.
    func testAnOpenFieldWithoutTheKeyboardStopsNoAgent() async throws {
        for field in [PaneField.find, .search] {
            let (r, home, _) = try await twoLayouts()
            _ = try await typeHello(in: field, r)
            XCTAssertTrue(r.win.makeFirstResponder(r.terminal))
            r.m.paneArea = AgentWindowD1Tests.wideArea
            _ = try ControlSessions.setLayout(Self.sideBySide)
            XCTAssertNotEqual(r.m.layout.id, home, "\(field)")
        }
    }

    /// The person's click on Undo is never refused, although the field goes.
    func testTheUndoOfAnAgentsLayoutIsNeverRefused() async throws {
        for field in [PaneField.find, .layout] {
            let (r, home, spare) = try await twoLayouts()
            let undos: [(String, () throws -> ControlChange)] = [
                ("layout.set", { try ControlSessions.setLayout(Self.sideBySide) }),
                ("layouts.switch", { try ControlLayouts.switchTo(["id": .string(spare.uuidString)]) }),
            ]
            for (name, run) in undos {
                r.m.paneArea = AgentWindowD1Tests.wideArea
                let change = try run()
                _ = try await typeHello(in: field, r)
                XCTAssertTrue(r.m.typesInPaneField, "\(field), \(name)")
                change.undo?()
                XCTAssertEqual(r.m.layout.id, home, "\(field), \(name)")
                let gone = await until { r.host.layoutSubtreeIfNeeded(); return !r.m.typesInPaneField }
                XCTAssertTrue(gone, "\(field), \(name): \(String(describing: r.win.firstResponder))")
            }
        }
    }

    /// The fields that stay through a layout change: a group's name, a new group's, the New session form's.
    func testTheSidebarsAndTheFormsFieldsStopNoAgent() async throws {
        let r = try await rig()
        _ = startable(r)
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        r.host.addSubview(tv)
        r.m.dropPendingFocus()
        func typing() -> Bool { r.win.makeFirstResponder(tv) && r.m.typesInPaneField }
        XCTAssertTrue(typing())
        r.m.storedGroups = { [SessionGroup(id: "g1", name: "work", pattern: "")] }
        r.m.beginGroupEdit(.delete, name: "work")
        XCTAssertTrue(typing(), "a question, no field")
        r.m.beginGroupEdit(.rename, name: "work")
        XCTAssertFalse(typing())
        r.m.groupEdit.map { r.m.answerGroupEdit($0, nil) }
        XCTAssertTrue(typing())
        r.m.newGroup = .init()
        XCTAssertFalse(typing())
        r.m.newGroup = nil
        XCTAssertTrue(typing())
        r.m.openNewSession()
        XCTAssertTrue(r.m.newSession != nil)
        XCTAssertFalse(typing())
    }

    // MARK: - #2861: a field that goes with the focus, or when a second pane comes

    private func refused(_ r: Rig, _ what: String, line: UInt = #line, _ run: () throws -> Void) {
        let before = (r.m.layout, r.m.layouts, r.m.selection)
        XCTAssertThrowsError(try run(), what, line: line) { XCTAssertEqual(($0 as? ControlError)?.message, ControlSessions.fieldOpen, what, line: line) }
        XCTAssertEqual(r.m.layout, before.0, what, line: line)
        XCTAssertTrue(r.m.layouts == before.1, what, line: line)
        XCTAssertEqual(r.m.selection, before.2, what, line: line)
    }

    private func focus(_ name: String) throws { _ = try ControlSessions.focus(["name": .string(name)]) }

    /// api alone in the window, its page closed by the person.
    private func alone() async throws -> Rig {
        let r = try await rig()
        r.ids.forEach { AgentWebPages.shared.close($0) }
        r.m.store?.sessions = [base.session("api", .idle, agent: "claude"), base.session("db", .idle, agent: "claude")]
        let there = await until { r.host.layoutSubtreeIfNeeded(); return r.m.shownPanes.count == 1 && XrayTarget.of(r.m.selectedRow) != nil }
        XCTAssertTrue(there, "\(r.m.layout)")
        XCTAssertEqual(r.m.layout.panes.map(\.target), [base.paneTarget("api")])
        return r
    }

    /// The other pane is in the same layout, but a name in the header and the fields of the X-ray drawer are of the focused session.
    func testAnAgentCannotMoveTheFocusFromANameOrTheDrawer() async throws {
        for field in [PaneField.header, .filter, .search] {
            let r = try await twoLayouts(db: true).r, typed = try await typeHello(in: field, r)
            refused(r, "\(field), sessions.focus") { try focus("db") }
            refused(r, "\(field), window.nextNeedsYou") { _ = try ControlNav.nextNeedsYou() }
            try focus("api")   // it has the focus
            try await stays(typed, r, "\(field)")
            r.m.focusPane(try XCTUnwrap(r.m.layout.pane(showing: base.paneTarget("db"))))
            XCTAssertEqual(r.m.focusedTarget, base.paneTarget("db"), "\(field): the person moves on")
            XCTAssertTrue(r.m.renaming == nil, "\(field)")
        }
    }

    /// The same from the single-pane view: the focus would go back to the layout.
    func testAnAgentCannotEndTheSinglePaneViewThePersonTypesIn() async throws {
        for field in [PaneField.find, .header, .filter, .search] {
            let r = try await twoLayouts().r
            r.m.store?.sessions = [base.session("api", .blocked, agent: "claude"), base.session("db", .idle, agent: "claude")]
            r.m.select(.live(base.paneKey("db")))
            XCTAssertTrue(r.m.parked != nil, "\(field)")
            let listed = await until { r.host.layoutSubtreeIfNeeded(); return r.m.nextNeedingYou() == .live(self.base.paneKey("api")) }
            XCTAssertTrue(listed, "\(field)")
            let typed = try await typeHello(in: field, r, name: "db")
            refused(r, "\(field), sessions.focus") { try focus("api") }
            refused(r, "\(field), window.nextNeedsYou") { _ = try ControlNav.nextNeedsYou() }
            try focus("db")
            try await stays(typed, r, "\(field)")
        }
    }

    /// The one-line header has no field for the name, so the full one stays until the rename ends.
    func testASecondPaneOfAnAgentKeepsTheRename() async throws {
        for command in ["sessions.new", "layout.beside"] {
            let r = try await alone(), spawns = startable(r), typed = try await typeHello(in: .header, r)
            if command == "sessions.new" { try land("web", r, spawns) } else {
                XCTAssertTrue(try ControlSessions.beside(["session": .string("db"), "beside": .string("api")]).change != nil)
            }
            try await stays(typed, r, command)
            XCTAssertEqual(r.m.shownPanes.count, 2, command)
            XCTAssertEqual(r.m.renaming, base.paneKey("api"), command)
            typed.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            try await drawn(r)
            XCTAssertTrue(r.m.renaming == nil, command)
            XCTAssertFalse(r.m.typesInPaneField, command)
        }
    }

    /// The drawer moves out of the only pane when a second one comes, and what is typed in it goes: no second pane.
    func testASecondPaneOfAnAgentWaitsForTheDrawersField() async throws {
        for field in [PaneField.filter, .search] {
            let r = try await alone(), spawns = startable(r), typed = try await typeHello(in: field, r)
            refused(r, "\(field), layout.beside") { _ = try ControlSessions.beside(["session": .string("db"), "beside": .string("api")]) }
            try land("web", r, spawns)
            XCTAssertTrue(r.m.row(.live(base.paneKey("web"))) != nil, "\(field): in the sidebar")
            XCTAssertEqual(r.m.layout.order.count, 1, "\(field)")
            try await stays(typed, r, "\(field)")
        }
    }

    /// Room for two panes beside the open drawer: it takes its width from them.
    private func widen(_ r: Rig) {
        r.win.setContentSize(NSSize(width: 2600, height: 680))
        base.settle(r.host)
    }

    /// #2876: the same for the pane of an agent's page, until the person types there no more.
    func testAnAgentsPageWaitsForTheDrawersField() async throws {
        for field in [PaneField.filter, .search] {
            let r = try await alone()
            widen(r)
            let typed = try await typeHello(in: field, r), before = (r.m.layout, r.m.layouts, r.m.selection)
            let held = try await command("web.open", ["url": .string(r.next)])
            XCTAssertEqual(held, ["shown": .bool(false), "reason": .string(ControlSessions.fieldOpen)], "\(field)")
            XCTAssertEqual(r.m.layout, before.0, "\(field)")
            XCTAssertTrue(r.m.layouts == before.1, "\(field)")
            XCTAssertEqual(r.m.selection, before.2, "\(field)")
            XCTAssertTrue(AgentWebPages.shared.pages.isEmpty, "\(field)")
            try await stays(typed, r, "\(field)")
            XCTAssertTrue(r.win.makeFirstResponder(r.terminal))
            let open = try await command("web.open", ["url": .string(r.next)])
            XCTAssertEqual(open["shown"], .bool(true), "\(field): \(open)")
            XCTAssertEqual(r.m.shownPanes.count, 2, "\(field)")
        }
    }

    /// The pane is there: nothing moves, so nothing holds the page back.
    func testAnAgentsPageInAPaneOnScreenLeavesTheDrawersField() async throws {
        let r = try await rig()
        widen(r)
        r.m.store?.sessions = [base.session("api", .idle, agent: "claude"), base.session("db", .idle, agent: "claude")]
        let there = await until { r.host.layoutSubtreeIfNeeded(); return XrayTarget.of(r.m.selectedRow) != nil }
        XCTAssertTrue(there)
        let typed = try await typeHello(in: .search, r), order = r.m.layout.order
        let open = try await command("web.open", ["url": .string(r.next)])
        XCTAssertEqual(open["shown"], .bool(true), "\(open)")
        XCTAssertEqual(r.m.layout.order, order)
        XCTAssertEqual(AgentWebPages.shared.pages[base.paneKey("api")]?.tabs.count, 2)
        try await stays(typed, r, "a second tab")
    }

    /// The person's own Open Browser Pane, by the menu and by the key, although they type in the drawer.
    func testThePersonsBrowserPaneOpensOverTheDrawersField() async throws {
        let opens: [(String, @MainActor (AgentWindowModel) -> Void)] = [
            ("menu", { AgentWindowControls.runPane(.web, pane: $0.layout.focused, in: $0) }),
            ("key", { AgentWebPages.shared.openAddress(in: $0) }),
        ]
        for (name, open) in opens {
            let r = try await alone()
            _ = try await typeHello(in: .search, r)
            XCTAssertTrue(r.m.secondPaneEndsTyping, name)
            open(r.m)
            XCTAssertEqual(r.m.layout.order.count, 2, name)
            XCTAssertTrue(AgentWebPages.shared.drafts[base.paneKey("api")] != nil, name)
        }
    }

    /// The address the person sent lands after they moved to another layout and typed in the drawer there: it is still their page.
    func testThePersonsAddressOpensOverTheDrawersField() async throws {
        let r = try await alone(), key = base.paneKey("api")
        widen(r)
        AgentWindowControls.runPane(.web, pane: r.m.layout.focused, in: r.m)
        let draft = try XCTUnwrap(AgentWebPages.shared.drafts[key]?.id)
        XCTAssertTrue(r.m.newLayout() == nil)
        r.m.select(.live(key))
        let there = await until { r.host.layoutSubtreeIfNeeded(); return r.m.shownPanes.count == 1 && XrayTarget.of(r.m.selectedRow) != nil }
        XCTAssertTrue(there)
        _ = try await typeHello(in: .search, r)
        XCTAssertTrue(r.m.secondPaneEndsTyping)
        AgentWebPages.shared.submit(r.next, in: draft)
        let placed = await until { AgentWebPages.shared.pages[key]?.tabs.count == 1 }
        XCTAssertTrue(placed, "\(AgentWebPages.shared.drafts[key]?.said ?? "nothing said")")
        XCTAssertEqual(r.m.shownPanes.count, 2)
    }

    /// Nobody types in a window that is not on screen: the agent goes on, and the name typed so far is lost.
    func testAFieldInAHiddenWindowStopsNoAgent() async throws {
        let commands: [(String, () throws -> Void)] = [
            ("sessions.focus", { _ = try ControlSessions.focus(["name": .string("db")]) }),
            ("window.nextNeedsYou", { _ = try ControlNav.nextNeedsYou() }),
            ("layouts.new", { _ = try ControlLayouts.new([:]) }),
        ]
        for (name, run) in commands {
            let (r, home, _) = try await twoLayouts()
            _ = try await typeHello(in: .header, r)
            XCTAssertTrue(r.m.typesInPaneField, name)
            ControlSessions.showWindow = { [unowned self] in self.shown?.setVisible(true); return self.shown }   // as the real one
            r.m.setVisible(false)
            XCTAssertFalse(r.m.typesInPaneField, name)
            try run()
            XCTAssertTrue(r.m.layout.id != home || r.m.parked != nil, name)
            XCTAssertTrue(r.m.renaming == nil, name)
        }
    }

    // MARK: - The only layout is a browser pane alone

    /// A pick sets it aside; then its last page ends. The picked session is the layout now: saved, as the next picks are.
    func testThePickedSessionIsTheLayoutWhenTheLastPageEnds() throws {
        let l = base.paneLayout([.web(dir: "/tmp/dch-test", name: "api")]), d = base.layoutSuite(), m = try model(l, in: d)
        func saved() throws -> [[PaneTarget?]] { try XCTUnwrap(m.layouts).layouts.map { $0.panes.map(\.target) } }
        m.select(.live(base.paneKey("db")))
        XCTAssertTrue(m.parked != nil)
        let pane = m.layout.focused
        XCTAssertTrue(m.closeWebPane(of: base.paneKey("api")))
        XCTAssertTrue(m.parked == nil)
        XCTAssertEqual(m.layout.focused, pane, "the pane, and so its terminal, stays")
        XCTAssertEqual(try saved(), [[base.paneTarget("db")]])
        m.select(.live(base.paneKey("api")))
        XCTAssertEqual(try saved(), [[base.paneTarget("api")]])
        m.close()
        let next = model(in: d)
        XCTAssertEqual(next.layout.panes.map(\.target), [base.paneTarget("api")], "the next launch")
    }
}
