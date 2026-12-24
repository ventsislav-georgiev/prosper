import AppKit
import Combine
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// #2853: the browser pane the person opens: the globe, the draft, the address field, back, forward, reload and stop. The real
/// panes and fields over the engine itself and a test server; the window is never on screen or key, events are built and given
/// to the window's own methods, and VoiceOver's sentences go to a list.
@MainActor final class AgentWebAddressTests: WebBlockTestCase {
    private let base = AgentWindowD1Tests()
    private var restore: [@MainActor () -> Void] = []
    private var shown: AgentWindowModel?
    private var windows: [NSWindow] = []
    private var on = true, said: [String] = []
    private var pages: AgentWebPages { AgentWebPages.shared }
    private var key: AgentSessionKey { base.paneKey("api") }

    override func setUp() async throws {
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        let show = ControlSessions.showWindow, center = AgentWebKeys.center, announce = RecorderView.announce
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
            (ControlSessions.showWindow, AgentWebKeys.center, RecorderView.announce) = (show, center, announce)
        }]
        (on, said) = (true, [])
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        AgentWebKeys.center = NotificationCenter()
        RecorderView.announce = { [unowned self] in self.said.append($0) }
        AgentWebPages.shared = AgentWebPages()
        AgentWebPages.shared.isOn = { [unowned self] in self.on }
        ControlSessions.showWindow = { [unowned self] in self.shown }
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

    // MARK: - The rig

    @MainActor private struct Rig {
        let m: AgentWindowModel, win: AgentsNSWindow, host: NSView, api: UUID, site: WebTestSite, server: WebTestServer
        var editor: NSTextView? { win.webKeys?.typesAddress == true ? win.firstResponder as? NSTextView : nil }
    }

    private func model(_ targets: [PaneTarget], _ d: UserDefaults? = nil) throws -> AgentWindowModel {
        let l = base.paneLayout(targets), d = d ?? base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        let m = base.windowModel(base.store(["api", "db"].map { base.session($0, .idle) }), layouts: d)
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.setVisible(true)
        shown = m
        pages.attach(m)
        return m
    }

    /// The session api alone in the window.
    private func rig(_ targets: [PaneTarget]? = nil) throws -> Rig {
        let site = WebTestSite(), s = try server(site)
        site.page("/one", "<!doctype html><title>one</title>")
        site.page("/two", "<!doctype html><title>two</title>")
        site.page("/post", "<!doctype html><title>post</title><form id=f method=post action=/sent><input name=a value=1></form>")
        site.page("/sent", "<!doctype html><title>sent</title>")
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(s.proxy), host: $0) }
        let m = try model(targets ?? [base.paneTarget("api")]), (win, host) = base.focusWindow(m)
        win.raise = { _ in }   // before any click: the real call never runs
        windows.append(win)
        return Rig(m: m, win: win, host: host, api: try XCTUnwrap(m.layout.order.first), site: site, server: s)
    }

    private func shows(_ r: Rig, _ met: @MainActor () -> Bool) async -> Bool {
        await until { r.host.layoutSubtreeIfNeeded(); return met() }
    }

    private var tab: AgentWebPages.Tab? { pages.pages[key]?.shown }
    private func view(_ id: String?) -> WebBlockView? { id.flatMap { pages.engine?.view(for: $0) as? WebBlockView } }
    private func webPane(_ r: Rig) -> UUID? { r.m.layout.panes.first { $0.target == .web(dir: "/tmp/dch-test", name: "api") }?.id }

    /// The menu's item in the session's pane; the keyboard is in the draft's address.
    private func draft(_ r: Rig, line: UInt = #line) async throws -> NSTextView {
        AgentWindowControls.runPane(.web, pane: r.api, in: r.m)
        let there = await shows(r) { r.editor != nil }
        XCTAssertTrue(there, "\(String(describing: r.win.firstResponder))", line: line)
        return try XCTUnwrap(r.editor, line: line)
    }

    private func type(_ text: String, _ e: NSTextView) {
        e.selectAll(nil)
        e.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    /// Types `address` and Return, as the field gets them.
    private func enter(_ address: String, _ e: NSTextView) {
        type(address, e)
        e.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    }

    /// A page of the person with the keyboard in it.
    private func opened(_ r: Rig, _ path: String, line: UInt = #line) async throws -> String {
        enter(r.server.url(path), try await draft(r, line: line))
        let there = await shows(r) { self.tab?.phase == .page && self.tab?.moving == 0 && r.win.pageHasKeys }
        XCTAssertTrue(there, "\(String(describing: tab)) \(String(describing: r.win.firstResponder))", line: line)
        return try XCTUnwrap(tab?.id, line: line)
    }

    private func settled(_ title: String) async -> Bool {
        await until { self.pages.refresh(); return self.tab?.state?.title == title && self.tab?.isLoading == false }
    }

    private func command(_ name: String, _ args: [String: ControlJSON]) async throws -> [String: ControlJSON] {
        var r = ControlRegistry.standard()
        r.from = "api"
        let run = try XCTUnwrap(r.commands[name]?.runAsync)
        guard case .object(let o) = try await run(r, args) else { return [:] }
        return o
    }

    // MARK: - The way in

    /// The item and the globe, which reads the item: the switch on, a session of this Mac that runs, and splits.
    func testTheWayInIsThereForARunningSessionWhileTheSwitchIsOn() throws {
        let m = try model([base.paneTarget("api"), base.paneTarget("old"), .web(dir: "/tmp/dch-test", name: "db")])
        let item = AgentWindowMenuEntry.pane("Open Browser Pane", enabled: true, verb: .web)
        func there(_ i: Int) -> Bool {
            let menu = AgentWindowControls.paneMenu(m, pane: m.layout.panes[i].id), has = menu.contains(item)
            XCTAssertEqual(AgentWebButton.of(menu) { _ in } != nil, has)
            return has
        }
        XCTAssertEqual([there(0), there(1), there(2)], [true, false, false], "runs, does not run, a browser pane")
        XCTAssertEqual(AgentWebButton.help, "Open a browser pane")
        on = false
        XCTAssertFalse(there(0), "the switch")
        on = true
        AgentPaneLayout.splitsEnabled = false
        XCTAssertFalse(there(0), "no splits")
        AgentPaneLayout.splitsEnabled = true
        m.store?.sessions = [base.session("api", .idle), base.session("api", .idle, dir: "/tmp/other")]
        XCTAssertFalse(there(0), "the engine would not know which of the two")
        m.store?.sessions = [base.session("db", .idle)]
        XCTAssertFalse(there(0), "it ended")
    }

    /// Nothing is loaded and no engine is made; Return loads once, the page gets the keyboard and only its host is shown.
    func testADraftThenReturnOpensThePage() async throws {
        let r = try rig(), e = try await draft(r)
        XCTAssertEqual(r.m.layout.order.count, 2)
        XCTAssertEqual(r.m.layout.focused, webPane(r))
        XCTAssertTrue(pages.engine == nil)
        XCTAssertTrue(pages.pages.isEmpty)
        XCTAssertEqual(r.server.requests.count, 0)
        enter(r.server.url("/one?token=secret"), e)
        e.doCommand(by: #selector(NSResponder.insertNewline(_:)))   // a second Return in the same moment
        let there = await shows(r) { self.pages.refresh(); return self.tab?.state?.title == "one" && r.win.pageHasKeys }
        XCTAssertTrue(there, "\(String(describing: tab)) \(String(describing: r.win.firstResponder))")
        XCTAssertEqual(pages.pages[key]?.tabs.count, 1)
        XCTAssertTrue(pages.drafts.isEmpty)
        XCTAssertEqual(r.server.saw("/one"), 1)
        XCTAssertEqual(tab?.address, r.server.url(""))
        let field = try XCTUnwrap(tab?.field)
        XCTAssertEqual(pages.shownAddress(field), r.server.url(""))
        XCTAssertEqual(pages.wholeAddress(field), r.server.url("/one?token=secret"))
        XCTAssertEqual(said, [])
        XCTAssertFalse(r.win.isVisible || r.win.isKeyWindow)
    }

    /// Escape in the first draft takes the pane; behind a page (the plus) the page is in front again and has the keyboard.
    func testEscapeDropsTheDraft() async throws {
        let r = try rig()
        try await draft(r).doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(pages.drafts.isEmpty)
        XCTAssertEqual(r.m.layout.order, [r.api])
        XCTAssertTrue(r.editor == nil)

        let id = try await opened(r, "/one"), page = try XCTUnwrap(view(id))
        let e = try await draft(r)
        let hidden = await shows(r) { page.isHidden }
        XCTAssertTrue(hidden)
        type("half", e)
        e.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        let back = await shows(r) { !page.isHidden && r.win.firstResponder === page }
        XCTAssertTrue(back, "\(String(describing: r.win.firstResponder))")
        XCTAssertEqual(r.m.layout.order.count, 2)
        XCTAssertTrue(pages.drafts.isEmpty)
    }

    /// The pane says why, where the person clicked, and nothing is left.
    func testNoPlaceSaysWhyWhereThePersonClicked() throws {
        let m = try model([base.paneTarget("db"), base.paneTarget("api")])
        let api = try XCTUnwrap(m.layout.order.last)
        func no(_ words: String, line: UInt = #line) {
            AgentWindowControls.runPane(.web, pane: api, in: m)
            XCTAssertEqual(m.paneRefusal?.notice, words, line: line)
            XCTAssertEqual(m.layout.focused, api, line: line)
            XCTAssertTrue(pages.drafts.isEmpty, line: line)
            XCTAssertEqual(m.layout.order.count, 2, line: line)
        }
        m.paneArea = CGRect(x: 0, y: 0, width: 620, height: 210)
        no(try XCTUnwrap(PaneRefusal.noRoom.notice))
        m.paneArea = AgentWindowD1Tests.wideArea
        m.focusPane(api)
        XCTAssertTrue(m.perform(.zoom))
        no(AgentWindowModel.BesideRefusal.zoomed.words)
        for why in AgentWindowModel.BesideRefusal.allCases { XCTAssertFalse(why.words.isEmpty, why.rawValue) }
    }

    // MARK: - The address

    /// A click selects the whole address; the page moves on by itself meanwhile, and what is typed stays. Escape puts the
    /// address back and the page has the keyboard.
    func testALoadLeavesWhatIsTyped() async throws {
        let r = try rig(), id = try await opened(r, "/one?q=1"), page = try XCTUnwrap(view(id)), other = try server(r.site)
        let field = try XCTUnwrap(base.focusViews(r.host, AgentWebAddressTextField.self).first)
        XCTAssertEqual(field.stringValue, r.server.url(""))
        let p = field.convert(NSPoint(x: 5, y: field.bounds.midY), to: nil)
        // To the field itself: AppKit gives a window that is not key no first click for it.
        field.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: r.win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        let e = try XCTUnwrap(r.editor, "\(String(describing: r.win.firstResponder))")
        XCTAssertEqual(e.string, r.server.url("/one?q=1"))
        XCTAssertEqual(e.selectedRange(), NSRange(location: 0, length: e.string.utf16.count))
        type("exam", e)
        _ = await js(page, "(location.href='\(other.url("/two"))',1)")   // another server, so the address on show changes under the typing
        let moved = await settled("two")
        XCTAssertTrue(moved)
        for _ in 0..<5 { r.host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(r.editor === e)
        XCTAssertEqual(e.string, "exam")
        e.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        let back = await shows(r) { r.win.firstResponder === page }
        XCTAssertTrue(back, "\(String(describing: r.win.firstResponder))")
        XCTAssertEqual(field.stringValue, other.url(""))
        XCTAssertEqual(pages.wholeAddress(try XCTUnwrap(tab?.field)), other.url("/two"))
    }

    /// The person typed on after Return: the page that loads takes neither the keyboard nor the text.
    func testALoadedPageTakesNoKeyboardFromNewText() async throws {
        let r = try rig()
        _ = try await opened(r, "/one")
        let field = try XCTUnwrap(base.focusViews(r.host, AgentWebAddressTextField.self).first)
        XCTAssertTrue(r.win.makeFirstResponder(field))
        let e = try XCTUnwrap(r.editor)
        enter(r.server.url("/two"), e)
        type("more", e)
        let there = await settled("two")
        XCTAssertTrue(there)
        for _ in 0..<10 { r.host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(r.editor === e)
        XCTAssertEqual(e.string, "more")
    }

    func testBackForwardReloadAndStop() async throws {
        let r = try rig(), id = try await opened(r, "/one"), field = try XCTUnwrap(tab?.field)
        XCTAssertEqual(tab?.moves?.canGoBack, false)
        pages.submit(r.server.url("/two"), in: field)
        XCTAssertEqual(tab?.isLoading, true, "the button is Stop at once")
        var there = await settled("two")
        XCTAssertTrue(there)
        XCTAssertEqual(tab?.moves?.canGoBack, true)
        pages.step(id, back: true)
        there = await settled("one")
        XCTAssertTrue(there)
        XCTAssertEqual([tab?.moves?.canGoBack, tab?.moves?.canGoForward], [false, true])
        pages.step(id, back: false)
        there = await settled("two")
        XCTAssertTrue(there)
        let seen = r.server.saw("/two")
        pages.reload(id)
        there = await until { self.pages.refresh(); return r.server.saw("/two") == seen + 1 && self.tab?.isLoading == false }
        XCTAssertTrue(there)
        pages.submit(r.server.url("/never"), in: field)
        there = await until { self.pages.refresh(); return r.server.saw("/never") == 1 && self.tab?.moves?.isLoading == true }
        XCTAssertTrue(there)
        pages.stop(id)
        there = await until { self.pages.refresh(); return self.tab?.isLoading == false }
        XCTAssertTrue(there)
        XCTAssertEqual(tab?.phase, .page, "the page before it stays")
        XCTAssertEqual(said, [])
    }

    // MARK: - The sentences

    /// Refused: the draft and the page stay. Failed: what went with the page is said, without the path. Each is read out once
    /// and goes with the next move.
    func testWhatWentWrongIsSaidUntilTheNextMove() async throws {
        let r = try rig(), e = try await draft(r)
        enter("hello", e)
        let no = "Type a whole address, such as example.com or localhost:3000."
        var there = await shows(r) { self.pages.drafts[self.key]?.said == no }
        XCTAssertTrue(there, "\(String(describing: pages.drafts))")
        XCTAssertTrue(r.editor === e, "to correct it")
        XCTAssertEqual(e.string, "hello")
        enter(r.server.url("/one"), e)
        there = await shows(r) { r.win.pageHasKeys }
        XCTAssertTrue(there)
        XCTAssertTrue(tab?.sentence == nil)
        let id = try XCTUnwrap(tab?.id), field = try XCTUnwrap(tab?.field)

        pages.submit("ftp://example.com", in: field)
        there = await until { self.tab?.sentence == "Only http and https addresses open here." }
        XCTAssertTrue(there, "\(String(describing: tab))")
        XCTAssertEqual(tab?.phase, .page)
        pages.reload(id)
        XCTAssertTrue(tab?.sentence == nil)
        there = await settled("one")
        XCTAssertTrue(there)

        let gone = try server(), dead = gone.url("")
        gone.stop()
        pages.submit(dead + "/a?token=secret", in: field)
        there = await until { self.tab?.phase == .failed }
        XCTAssertTrue(there)
        let line = try XCTUnwrap(tab?.sentence)
        XCTAssertTrue(line.hasPrefix("\(dead) did not load ("), line)
        XCTAssertTrue(line.hasSuffix("). The page before it, its history and its sign-ins are closed. Reload tries the address again."), line)
        XCTAssertEqual(said, [no, "Only http and https addresses open here.", line])
        XCTAssertEqual(AgentWebPages.failed("http://a.test", "x", hadPage: false), "http://a.test did not load (x). Reload tries the address again.")
    }

    /// The answer to a form: reload says so in the engine's words, back in the window's.
    func testASentFormIsNotSentAgain() async throws {
        let r = try rig(), id = try await opened(r, "/post"), page = try XCTUnwrap(view(id))
        _ = await js(page, "(f.submit(),1)")
        var there = await settled("sent")
        XCTAssertTrue(there)
        pages.reload(id)
        there = await until { self.tab?.sentence == AgentWebPages.sentence(WebBlock.resends) }
        XCTAssertTrue(there, "\(String(describing: tab))")
        pages.submit(r.server.url("/two"), in: try XCTUnwrap(tab?.field))
        XCTAssertTrue(tab?.sentence == nil)
        there = await settled("two")
        XCTAssertTrue(there)
        let ended = await view(id)?.guardian.block?.renews()   // takes the pages WebKit kept in memory
        XCTAssertEqual(ended, true)
        pages.step(id, back: true)
        there = await until { self.pages.refresh(); return self.tab?.sentence == AgentWebPages.resends }
        XCTAssertTrue(there, "\(String(describing: tab))")
        pages.refresh()
        XCTAssertEqual(said, [AgentWebPages.sentence(WebBlock.resends), AgentWebPages.resends])
        XCTAssertEqual(r.server.requests.filter { $0.method == "POST" }.count, 1)
    }

    // MARK: - An agent meanwhile

    /// #2859: a layout change is refused while the person types an address. A page an agent opens takes neither the keyboard
    /// nor the front, and an agent's command on the person's page marks nothing.
    func testAnAgentLeavesTheAddressAlone() async throws {
        let r = try rig(), mine = try await opened(r, "/one"), e = try await draft(r)
        type("exam", e)
        let two: [String: ControlJSON] = ["layout": .string("side-by-side"), "left": .string("api"), "right": .string("db")]
        XCTAssertThrowsError(try ControlSessions.setLayout(two)) { XCTAssertEqual(($0 as? ControlError)?.message, ControlSessions.fieldOpen) }
        let opened = try await command("web.open", ["url": .string(r.server.url("/two"))])
        XCTAssertEqual(opened["state"], .string("loaded"), "\(opened)")
        for _ in 0..<10 { r.host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(r.editor === e, "\(String(describing: r.win.firstResponder))")
        XCTAssertEqual(e.string, "exam")
        XCTAssertEqual(pages.pages[key]?.tabs.count, 2)
        XCTAssertEqual(pages.pages[key]?.front, mine)
        XCTAssertTrue(pages.pages[key]?.tabs.last?.field == nil, "the address of an agent's page is text")
        XCTAssertTrue(pages.frontDraft(key) != nil)

        var marks = 0
        let watch = pages.$pages.sink { marks = max(marks, $0.values.flatMap(\.tabs).first { $0.id == mine }?.running ?? 0) }
        defer { watch.cancel() }
        let gone = try? await command("web.snapshot", ["block": .string(mine)])
        XCTAssertTrue(gone == nil, "an unshared page is not there")
        XCTAssertEqual(marks, 0, "Claude is using this page")
    }

    // MARK: - What can end meanwhile

    /// The session ends: the draft stays and Return says why. The pane, the switch and the window each take a draft along.
    func testADraftOutlivesNoPaneSwitchOrWindow() async throws {
        let r = try rig(), e = try await draft(r)
        r.m.store?.sessions = [base.session("db", .idle)]
        enter(r.server.url("/one"), e)
        XCTAssertEqual(pages.drafts[key]?.said, AgentWebPages.sessionOver)
        XCTAssertTrue(pages.engine == nil)
        r.m.store?.sessions = ["api", "db"].map { base.session($0, .idle) }

        XCTAssertTrue(r.m.perform(.closePane))
        XCTAssertTrue(pages.drafts.isEmpty, "the pane")
        _ = try await draft(r)
        on = false
        pages.switched(on: false)
        XCTAssertTrue(pages.drafts.isEmpty, "the switch")
        XCTAssertTrue(webPane(r) == nil)
        on = true

        _ = try await draft(r)
        let d = r.m.layouts
        XCTAssertEqual(d?.webOwners, [key])
        r.m.close()
        let l = try XCTUnwrap(d?.activeLayout), next = base.layoutSuite()
        next.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        let m = base.windowModel(base.store(["api", "db"].map { base.session($0, .idle) }), layouts: next)
        m.setVisible(true)
        shown = m
        pages.attach(m)
        XCTAssertTrue(pages.drafts.isEmpty, "the window")
        XCTAssertEqual(m.layouts?.webOwners, [], "nor its pane")
    }

    /// The pane, the switch and the engine go while the page loads: nothing is left and nothing is said.
    func testWhatGoesDuringALoadLeavesNothing() async throws {
        for way in ["pane", "switch", "engine"] {
            let r = try rig(), e = try await draft(r)
            enter(r.server.url("/never"), e)
            let loads = await shows(r) { r.server.saw("/never") == 1 && self.tab?.phase == .loading }
            XCTAssertTrue(loads, "\(way): \(String(describing: tab))")
            weak var engine = pages.engine
            switch way {
            case "pane": XCTAssertTrue(r.m.perform(.closePane))
            case "switch": pages.switched(on: false)
            default: pages.engine?.closeAll()
            }
            let ended = await until { self.pages.refresh(); return self.tab?.isLoading != true }
            XCTAssertTrue(ended, "\(way): \(String(describing: tab))")
            if way == "engine" { XCTAssertEqual(tab?.phase, .failed) } else {
                XCTAssertTrue(pages.pages.isEmpty, way)
                XCTAssertTrue(webPane(r) == nil, way)
            }
            if way == "switch" {
                let freed = await until { engine == nil }
                XCTAssertTrue(freed, "the open does not keep it")
            }
            XCTAssertEqual(said, [], way)
            pages.engine?.closeAll()
            r.m.close()
            AgentWebPages.shared = AgentWebPages()
            AgentWebPages.shared.isOn = { [unowned self] in self.on }
        }
    }

    // MARK: - A narrow pane

    /// The address keeps its place at the least width of a pane; the Strict switch goes before the blocked host.
    func testTheAddressKeepsItsPlaceInANarrowPane() throws {
        let state = WebBlockState(address: "https://docs.example.test", title: "docs", blockedHost: "tracker.example.test", isLoading: false, isCrashed: false, isStrict: false)
        for field in [UUID(), nil] {
            var tab = AgentWebPages.Tab(id: "w-1", state: state, opensStrict: true)
            (tab.field, tab.running) = (field, field == nil ? 1 : 0)
            var address: [CGFloat: CGFloat] = [:], strict: [CGFloat] = []
            let widths = Array(stride(from: CGFloat(300), through: 900, by: 20))
            for width in widths {
                AgentPaneArea.probe = { if $0 == "webAddress" { address[width] = $2.width } }
                defer { AgentPaneArea.probe = nil }
                let host = NSHostingView(rootView: AgentWebLine(pages: pages, tab: tab, draft: nil, ended: false).environment(\.agentPaneID, UUID()))
                let win = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 24), styleMask: [.borderless], backing: .buffered, defer: true)
                win.isReleasedWhenClosed = false
                win.contentView = host
                base.settle(host)
                if !base.focusViews(host, NSSwitch.self).isEmpty { strict.append(width) }
                win.contentView = nil
            }
            print("#2853 widths, the person's page \(field != nil): address \(widths.map { "\(Int($0)):\(Int(address[$0] ?? -1))" }.joined(separator: " ")), Strict from \(strict.first ?? -1)")
            for width in widths { XCTAssertGreaterThanOrEqual(address[width] ?? 0, AgentWebLine.least, "\(width)") }
            XCTAssertFalse(strict.contains(300))
            XCTAssertTrue(strict.contains(900))
        }
    }
}
