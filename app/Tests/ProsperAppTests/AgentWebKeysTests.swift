import AppKit
import ProsperControl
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

    private func command(_ name: String, _ args: [String: ControlJSON]) async throws -> [String: ControlJSON] {
        var r = ControlRegistry.standard()
        r.from = "api"
        let run = try XCTUnwrap(r.commands[name]?.runAsync)
        guard case .object(let o) = try await run(r, args) else { return [:] }
        return o
    }

    /// The session api and its browser pane side by side, api focused, `count` pages, the first in front.
    private func rig(_ html: String = AgentWebKeysTests.page, pages count: Int = 1, alone: Bool = false) async throws -> Rig {
        if shown != nil {   // a second rig in one row starts from nothing
            AgentWebPages.shared.engine?.closeAll()
            shown?.close()
            AgentWebPages.shared = AgentWebPages()
            AgentWebPages.shared.isOn = { true }
        }
        let site = try server { _, done in done(.init(type: "text/html", body: html)) }
        AgentWebPages.shared.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(site.proxy), host: $0) }
        let pane = PaneTarget.web(dir: "/tmp/dch-test", name: "api"), l = base.paneLayout(alone ? [pane] : [base.paneTarget("api"), pane])
        let m = try model(l, in: base.layoutSuite())
        AgentWebPages.shared.attach(m)
        let (win, host) = base.focusWindow(m)
        win.raise = { _ in }   // before any click: the real call never runs
        windows.append(win)
        var ids: [String] = []
        for n in 0..<count {
            let r = try await command("web.open", ["url": .string(site.url("/\(n)"))])
            guard case .string(let id)? = r["block"] else { throw ControlError("no block in \(r)") }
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
        let api = try XCTUnwrap(m.layout.order.first), web = try XCTUnwrap(m.layout.order.last)
        m.focusPane(api)
        XCTAssertTrue(win.makeFirstResponder(terminal))
        return Rig(m: m, win: win, host: host, api: api, web: web, terminal: terminal, ids: ids, page: page)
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
            (27, "-", .command), (29, "0", .command), (17, "t", .command), (37, "l", .command), (51, "\u{7f}", .command),
            (126, "\u{F700}", .command), (125, "\u{F701}", .command),
        ]
        let kept: [(UInt16, String, NSEvent.ModifierFlags, AgentsNSWindow.KeyRoute)] = [
            (13, "w", .command, .close), (45, "n", .command, .newSession), (45, "n", [.command, .shift], .newShell),
            (18, "1", .command, .jump(1)), (25, "9", .command, .jump(9)), (18, "1", [.command, .option], .jump(10)),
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
