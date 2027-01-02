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

    // MARK: - A device of the person (#3516)

    /// The frames of a device over the pages as they are, and the app's own carried connections.
    private func line(_ notes: DchWebShared<[String]>, system: String = "iOS") -> DchWebLine {
        var web = DchWeb()
        web.folder = { "/tmp/dch-test" }
        web.note = { line in notes.change { $0.append(line) } }
        let line = DchWebLine(TailscaleNode(userID: 1, nodeID: "n-1", name: "iphone", system: system), web)
        addTeardownBlock { line.cut() }
        return line
    }
    private func reply(_ line: DchWebLine, to fields: [String: Any], at: UInt = #line) async -> [String: Any] {
        let before = line.frames.count
        line.takes(DchWebLine.web(["session": "api"].merging(fields) { $1 }))
        let there = await until { line.frames.count > before }
        XCTAssertTrue(there, line: at)
        line.settles()
        return DchWebLine.json(line.frames.last)
    }

    /// The whole way: the page takes its key out of the address, a device gets it whole, and it stands nowhere else. Then the page comes
    /// through a carried connection.
    func testADeviceOpensThePageThatIsOnScreen() async throws {
        let r = try rig(), notes = DchWebShared<[String]>([]), key = "made-up-key-7"
        r.site.page("/key", "<!doctype html><title>key</title><script>history.replaceState(null, '', location.pathname)</script>")
        let id = try await opened(r, "/key#k=\(key)"), port = Int(r.server.port)
        var lines: [String] = []
        (pages.engine as? AgentWebBlocks)?.blocks.note = { line, page in lines.append("\(line) \(page ?? "")") }
        let taken = await until { self.pages.engine?.devicePage(of: id)?.url.fragment == nil }
        XCTAssertTrue(taken)
        let phone = line(notes), list = await reply(phone, to: ["do": "list"]), row = (list["blocks"] as? [[String: Any]])?.first
        XCTAssertEqual(row?["address"] as? String, r.server.url(""))
        XCTAssertEqual([row?["block"] as? String, row?["way"] as? String, row?["state"] as? String], [id, "page", "page"])
        XCTAssertEqual([row?["mine"] as? Bool, row?["strict"] as? Bool], [true, false])
        let open = await reply(phone, to: ["do": "open", "block": id])
        XCTAssertEqual(open["address"] as? String, r.server.url("/key#k=\(key)"))
        XCTAssertEqual(open["port"] as? Int, port)
        let carried = await reply(phone, to: ["do": "carry", "block": id, "port": port])
        XCTAssertEqual(carried["v"] as? Int, 1, "\(carried)")
        phone.takes(DchWebLine.data("GET /two HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"))
        let whole = await until { phone.types.last == DchFrame.webEnd }
        XCTAssertTrue(whole)
        XCTAssertTrue(phone.frames.contains { String(decoding: $0, as: UTF8.self).contains("<title>two</title>") })

        pages.share(true, for: id)
        let agents = try await command("web.list", [:])
        XCTAssertTrue("\(agents)".contains(id))
        for (what, text) in [("the log", (lines + notes.value).joined()), ("the list", "\(list)"), ("an agent's list", "\(agents)"), ("the pages", "\(tab?.address ?? "") \(tab?.title ?? "")")] {
            XCTAssertFalse(text.contains(key) || text.contains("/key"), what)
        }
        XCTAssertEqual(notes.value, ["browser page opened from iphone, port \(port)"])
    }

    /// K1 over the real page: what the person did not share is there for the phone, and for a Mac of theirs only once they share it.
    func testAMacOfThePersonSeesOnlyAPageThatIsShared() async throws {
        let r = try rig(), notes = DchWebShared<[String]>([]), id = try await opened(r, "/one")
        func seen(_ system: String) async -> Int { (await reply(line(notes, system: system), to: ["do": "list"])["blocks"] as? [Any])?.count ?? -1 }
        var counts = [await seen("iOS"), await seen("macOS")]
        XCTAssertEqual(counts, [1, 0])
        let code = await reply(line(notes, system: "macOS"), to: ["do": "open", "block": id])["code"] as? String
        XCTAssertEqual(code, "no_block")
        pages.share(true, for: id)
        counts = [await seen("iOS"), await seen("macOS")]
        XCTAssertEqual(counts, [1, 1])
        let mac = line(notes, system: "macOS"), carried = await reply(mac, to: ["do": "carry", "block": id, "port": Int(r.server.port)])
        XCTAssertEqual(carried["v"] as? Int, 1)
        pages.share(false, for: id)
        let cut = await until { mac.closes == 1 }
        XCTAssertTrue(cut, "and no longer once they stop")
    }

    /// Conditions 3 and 24 by the real causes: each cuts at once, a reload and another page of the same port cut nothing.
    func testWhatHappensToThePageCutsItsConnections() async throws {
        let r = try rig(), other = try server(r.site), notes = DchWebShared<[String]>([])
        var id = try await opened(r, "/one")
        func carried(at: UInt = #line) async -> DchWebLine {
            let line = line(notes), reply = await reply(line, to: ["do": "carry", "block": id, "port": Int(r.server.port)], at: at)
            XCTAssertEqual(reply["v"] as? Int, 1, "\(reply)", line: at)
            return line
        }
        let engine = try XCTUnwrap(pages.engine as? AgentWebBlocks)
        let stays = await carried()
        view(id)?.load(URLRequest(url: try XCTUnwrap(URL(string: r.server.url("/two")))))
        var there = await settled("two")
        XCTAssertTrue(there)
        view(id)?.reload()
        there = await until { r.server.saw("/two") == 2 }
        XCTAssertTrue(there)
        there = await settled("two")
        stays.settles()
        XCTAssertEqual(stays.closes, 0, "the same port")
        view(id)?.load(URLRequest(url: try XCTUnwrap(URL(string: other.url("/one")))))
        there = await until { stays.closes == 1 }
        XCTAssertTrue(there, "another port")

        for why in ["crashed", "closed", "off"] {
            pages.engine?.closeAll()
            pages.pages[key]?.tabs.map(\.id).forEach { pages.close($0) }
            id = try await opened(r, "/one")
            let line = await carried()
            switch why {
            case "crashed": engine.blocks.blocks[id]?.processEnded()
            case "closed": pages.close(id)
            default: on = false; pages.switched(on: false)
            }
            there = await until { line.closes == 1 }
            XCTAssertTrue(there, why)
            XCTAssertEqual(line.types, [DchFrame.ok], why)
        }
        there = await until { self.pages.carries.number == 0 }
        XCTAssertTrue(there)
    }

    // MARK: - The way in

    /// The item and the globe, which reads the item: the switch on, a session of this Mac that runs, and splits.
    func testTheWayInIsThereForARunningSessionWhileTheSwitchIsOn() throws {
        let m = try model([base.paneTarget("api"), base.paneTarget("old"), .web(dir: "/tmp/dch-test", name: "db")])
        let item = AgentWindowMenuEntry.pane("Open Browser Pane", enabled: true, verb: .web)
        func there(_ i: Int) -> Bool {
            let menu = AgentWindowControls.paneMenu(m, pane: m.layout.panes[i].id), has = menu.contains(item)
            XCTAssertEqual(AgentWebButton.of(menu) { _ in } != nil, has || menu.contains { if case .pane(_, _, .webShow) = $0 { true } else { false } })   // #2792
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

    /// #3708: what leads the page elsewhere closes its window first. Of a page the person opened: Back is dead on any other.
    func testBackAndForwardCloseTheWindowOfThePage() async throws {
        let r = try rig(), id = try await opened(r, "/one"), field = try XCTUnwrap(tab?.field)
        pages.submit(r.server.url("/two"), in: field)
        let isTwo = await settled("two")
        XCTAssertTrue(isTwo)
        let block = try XCTUnwrap((pages.engine as? AgentWebBlocks)?.blocks.blocks[id])
        for (back, title) in [(true, "one"), (false, "two")] {
            block.window = WebBlock(windowOf: block, block.view.configuration)
            pages.step(id, back: back)
            XCTAssertTrue(block.window == nil, title)
            let there = await settled(title)
            XCTAssertTrue(there, title)
        }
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

    /// #3665: the page before it stays, with its address in the field, and the line says that there was a file.
    func testAnAddressThatIsAFileLeavesThePage() async throws {
        let r = try rig(), id = try await opened(r, "/one"), page = try XCTUnwrap(view(id)), other = try server(r.site)
        let field = try XCTUnwrap(base.focusViews(r.host, AgentWebAddressTextField.self).first)
        XCTAssertTrue(r.win.makeFirstResponder(field))
        enter(other.url("/file"), try XCTUnwrap(r.editor))
        let there = await shows(r) { self.pages.refresh(); return self.tab?.moving == 0 && self.tab?.notice == .download && r.win.firstResponder === page }
        XCTAssertTrue(there, "\(String(describing: tab)) \(String(describing: r.win.firstResponder))")
        XCTAssertEqual(tab?.phase, .page)
        XCTAssertEqual(tab?.isLoading, false)
        XCTAssertTrue(tab?.said == nil, tab?.said ?? "")
        XCTAssertEqual(said, [AgentWebPane.text(of: .download)])
        XCTAssertEqual(field.stringValue, r.server.url(""))
        XCTAssertEqual(pages.wholeAddress(try XCTUnwrap(tab?.field)), r.server.url("/one"))
        XCTAssertTrue(view(id) === page)
    }

    /// #3223: the card of the person's page too: it has the same Reload as the line, which is an icon.
    func testTheCardOfAPageThatIsGoneHasReload() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let r = try rig(), id = try await opened(r, "/one"), pane = try XCTUnwrap(webPane(r))
        for isCrash in [true, false] {
            let view = try XCTUnwrap(view(id)), before = r.server.saw("/one")
            if isCrash { view.guardian.webViewWebContentProcessDidTerminate(view) } else {
                r.site.redirect("/one", to: Self.internet + "/two")   // of the other kind, which the page's block does not take (#3665: a file keeps the page)
                pages.submit(r.server.url("/one"), in: try XCTUnwrap(tab?.field))
                let failed = await until { self.tab?.phase == .failed && self.tab?.moving == 0 }
                XCTAssertTrue(failed, "\(String(describing: tab))")
                r.site.redirect("/one", to: nil)
            }
            pages.refresh()
            XCTAssertEqual(tab?.phase, isCrash ? .crashed : .failed)
            let (win, host) = AXTreeSupport.hosted(
                AgentWebPane(pages: pages, model: r.m, pane: pane, session: key, title: "api", ended: false, focused: false, compact: true)
                    .environment(\.agentPaneID, pane).environment(\._accessibilityReduceMotion, isCrash), CGSize(width: 560, height: 300))
            func onCard(_ name: String) -> (AXTreeNode) -> Bool { { $0.named(name) && $0.role == "AXButton" && $0.frame.width > 40 } }
            let tree = AXTreeSupport.poll(host) { $0.contains(where: onCard("Reload")) }
            XCTAssertEqual(tree.filter(onCard("Reload")).count, 1, "crashed \(isCrash)")
            XCTAssertEqual(tree.filter(onCard("Close Page")).count, 1, "crashed \(isCrash)")
            XCTAssertFalse(tree.contains { $0.named("Open Again") })
            pages.reload(id)
            let back = await settled("one")
            XCTAssertTrue(back, "\(String(describing: tab))")
            XCTAssertGreaterThan(r.server.saw("/one"), before)
            win.contentView = nil
        }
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

    /// The address keeps its place at the least width of a pane. #2862: the Strict switch goes last, and once there it stays.
    func testTheAddressKeepsItsPlaceInANarrowPane() throws {
        let state = WebBlockState(address: "https://docs.example.test", title: "docs", blockedHost: "tracker.example.test", isLoading: false, isCrashed: false, isStrict: false)
        for field in [UUID(), nil] {
            var tab = AgentWebPages.Tab(id: "w-1", state: state, opensStrict: true)
            (tab.field, tab.running) = (field, field == nil ? 1 : 0)
            var address: [CGFloat: CGFloat] = [:], strict: [CGFloat] = []
            tab.sharing = field == nil ? .agents : .unshared
            let widths = Array(stride(from: CGFloat(280), through: 900, by: 20))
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
            XCTAssertLessThanOrEqual(strict.first ?? 900, 380)   // #2879: 360 before the Ask button, which never gives way
            XCTAssertEqual(strict, widths.filter { $0 >= strict.first ?? 0 }, "no gap")
        }
    }

    // MARK: - Pressed in the real views (#2862)

    /// The first element under `e` named `label` that takes a press.
    private func pressable(_ e: Any, _ label: String, depth: Int = 0) -> NSObject? {
        guard depth < 60, let o = e as? NSObject else { return nil }
        if o.responds(to: Selector(("accessibilityLabel"))), o.value(forKey: "accessibilityLabel") as? String == label,
           o.responds(to: NSSelectorFromString("accessibilityPerformPress")) { return o }
        for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] {
            if let found = pressable(k, label, depth: depth + 1) { return found }
        }
        return nil
    }

    private func press(_ view: NSView, _ label: String, line: UInt = #line) async {
        let there = await until { view.layoutSubtreeIfNeeded(); return self.pressable(view, label) != nil }
        XCTAssertTrue(there, "no \(label)", line: line)
        guard let o = pressable(view, label) else { return }
        if let p = o as? NSAccessibilityProtocol { _ = p.accessibilityPerformPress() } else { _ = o.perform(NSSelectorFromString("accessibilityPerformPress")) }
    }

    /// #2792: hidden while the person types: the keyboard goes, and what they typed is there when it is shown again.
    func testATypedAddressSurvivesHideAndShow() async throws {
        let r = try rig(), e = try await draft(r)
        type("site.example/typed", e)
        let id = try XCTUnwrap(pages.drafts[key]?.id)
        AgentWindowControls.runPane(.webHide, pane: r.api, in: r.m)
        XCTAssertTrue(webPane(r) == nil)
        XCTAssertEqual(r.m.layout.focused, r.api)
        let gone = await shows(r) { r.editor == nil }
        XCTAssertTrue(gone, "the address gave the keyboard up")
        AgentWindowControls.runPane(.webShow, pane: r.api, in: r.m)
        XCTAssertTrue(webPane(r) != nil)
        XCTAssertEqual(pages.drafts[key]?.id, id)
        XCTAssertEqual(pages.shownAddress(id), "site.example/typed")
    }

    /// The globe in the header and the plus after the tabs each put a draft in front with the keyboard in its address.
    func testTheGlobeAndThePlusOpenADraft() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let r = try rig()
        await press(r.host, AgentWebButton.help)
        var there = await shows(r) { r.editor != nil }
        XCTAssertTrue(there, "the globe")
        enter(r.server.url("/one"), try XCTUnwrap(r.editor))
        there = await shows(r) { self.tab?.phase == .page && r.win.pageHasKeys }
        XCTAssertTrue(there)
        XCTAssertTrue(pages.drafts.isEmpty)
        await press(r.host, AgentWebPane.newHelp)
        there = await shows(r) { self.pages.frontDraft(self.key) != nil && r.editor != nil }
        XCTAssertTrue(there, "the plus")
        XCTAssertEqual(pages.pages[key]?.tabs.count, 1)
    }

    // MARK: - The shortcut (#2862)

    private func chord(_ r: Rig) throws { _ = r.win.performKeyEquivalent(with: try XCTUnwrap(AgentsNSWindow.keyEvent("l", .command, 37))) }

    /// Beside a session: a draft. In a page of the person: the whole address, selected, again when they type in it. Over an
    /// agent's page: a draft. While the switch is off: nothing.
    func testTheShortcutPutsTheKeyboardInTheAddress() async throws {
        let r = try rig()
        on = false
        try chord(r)
        XCTAssertTrue(pages.drafts.isEmpty, "off")
        XCTAssertNotEqual(r.win.lastPerformed, .key(.web))
        on = true
        try chord(r)
        var there = await shows(r) { r.editor != nil }
        XCTAssertTrue(there, "a draft beside the session")
        XCTAssertEqual(r.m.layout.focused, webPane(r))
        enter(r.server.url("/one?q=1"), try XCTUnwrap(r.editor))
        there = await shows(r) { self.tab?.phase == .page && self.tab?.moving == 0 && r.win.pageHasKeys }
        XCTAssertTrue(there)

        for again in [false, true] {
            if again { r.editor?.setSelectedRange(NSRange(location: 2, length: 0)) }
            try chord(r)
            there = await shows(r) { r.editor != nil }
            XCTAssertTrue(there, "\(String(describing: r.win.firstResponder))")
            XCTAssertEqual(r.editor?.string, r.server.url("/one?q=1"))
            XCTAssertEqual(r.editor?.selectedRange(), NSRange(location: 0, length: r.server.url("/one?q=1").utf16.count), "again \(again)")
        }
        XCTAssertTrue(pages.drafts.isEmpty, "the page's own address, no new page")

        r.editor?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        let opened = try await command("web.open", ["url": .string(r.server.url("/two"))])
        guard case .string(let agents)? = opened["block"] else { return XCTFail("\(opened)") }
        pages.select(agents)
        try chord(r)
        there = await shows(r) { self.pages.frontDraft(self.key) != nil && r.editor != nil }
        XCTAssertTrue(there, "an agent's address is not typed over")
    }

    /// #2861: no page is offered, or there is no room for one: the sidebar keeps its keys.
    func testTheShortcutThatOpensNothingLeavesTheSidebarItsKeys() async throws {
        let r = try rig(), both = r.m.store?.sessions ?? []
        r.host.layoutSubtreeIfNeeded()
        r.m.dropPendingFocus()
        r.win.sidebarFocused = true
        XCTAssertTrue(r.win.sidebarFocused)
        r.m.store?.sessions = [base.session("db", .idle)]
        XCTAssertFalse(pages.offers(key))
        try chord(r)
        XCTAssertEqual(r.win.lastPerformed, .key(.web))
        XCTAssertTrue(r.win.sidebarFocused, "the session has ended")
        r.m.store?.sessions = both
        r.m.paneArea = CGRect(x: 0, y: 0, width: 300, height: 200)
        try chord(r)
        XCTAssertTrue(r.m.paneRefusal != nil)
        XCTAssertTrue(r.win.sidebarFocused, "no room")
        XCTAssertTrue(pages.drafts.isEmpty)
        r.m.paneArea = AgentWindowD1Tests.wideArea
        try chord(r)
        XCTAssertFalse(r.win.sidebarFocused)
        let there = await shows(r) { r.editor != nil }
        XCTAssertTrue(there)
    }

    /// #2861: another chord got Command-L while the browser pane was off, and wins: the item shows no key and works.
    func testTheMenuItemWorksWhileAnotherChordHasItsKey() throws {
        let r = try rig()
        defer { ShortcutStore.resetDrawerCombo(.both) }
        func item() -> AgentGoMenu.Entry? { AgentGoMenu.entries(splits: true).compactMap { $0 }.first { $0.title == "Open Browser Pane" } }
        XCTAssertEqual(item()?.key, "l")
        ShortcutStore.setDrawerCombo(AgentsDrawerChord.web.defaultCombo, for: .both)
        XCTAssertEqual(item()?.key, "")
        XCTAssertTrue(r.win.enabled(.key(.web)))
        r.win.perform(.web)
        XCTAssertTrue(pages.drafts[key] != nil)
    }

    /// #2861: the page now in front gets the keyboard. An address typed in another tab stays.
    func testClosingTheTabWhoseAddressIsTypedGivesTheKeyboardOn() async throws {
        let r = try rig(), one = try await opened(r, "/one"), two = try await opened(r, "/two")
        try chord(r)
        var there = await shows(r) { r.editor != nil }
        XCTAssertTrue(there)
        pages.close(two)
        XCTAssertEqual(tab?.id, one)
        there = await shows(r) { self.view(one).map { $0 === r.win.firstResponder } == true }
        XCTAssertTrue(there, "\(String(describing: r.win.firstResponder))")

        let three = try await opened(r, "/two")
        try chord(r)
        there = await shows(r) { r.editor != nil }
        XCTAssertTrue(there)
        let e = try XCTUnwrap(r.editor)
        type("exam", e)
        pages.close(one)
        for _ in 0..<10 { r.host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(tab?.id, three)
        XCTAssertTrue(r.editor === e, "\(String(describing: r.win.firstResponder))")
        XCTAssertEqual(e.string, "exam")
    }

    // MARK: - An agent and the layouts of the person (#2861)

    private func delete(_ layout: UUID) -> String? {
        do { _ = try ControlLayouts.delete(["id": .string(layout.uuidString)]); return nil } catch { return (error as? ControlError)?.message ?? "\(error)" }
    }

    /// A draft, a page, a shared page: the layout stays, in the words an agent also gets while the person types. The person may.
    func testAnAgentCannotDeleteTheLayoutWithThePersonsPages() async throws {
        let r = try rig(), home = r.m.layout.id
        _ = try await draft(r)
        XCTAssertEqual(delete(home), "the only layout cannot be deleted")
        XCTAssertTrue(r.m.newLayout() == nil)
        XCTAssertEqual(delete(home), ControlSessions.fieldOpen, "a draft")
        XCTAssertTrue(pages.drafts[key] != nil)
        XCTAssertTrue(r.m.switchLayout(home) == nil)
        r.host.layoutSubtreeIfNeeded()
        let id = try await opened(r, "/one"), other = try XCTUnwrap(r.m.layouts?.layouts.first { $0.id != home }?.id)
        XCTAssertTrue(r.m.switchLayout(other) == nil)
        for shared in [false, true] {
            pages.share(shared, for: id)
            XCTAssertEqual(delete(home), ControlSessions.fieldOpen, "shared \(shared)")
            XCTAssertEqual(pages.pages[key]?.tabs.map(\.id), [id])
        }
        XCTAssertTrue(r.m.deleteLayout(home) == nil)
        XCTAssertTrue(pages.pages[key] == nil)
    }

    func testAnAgentDeletesTheLayoutWithItsOwnPage() async throws {
        let r = try rig(), home = r.m.layout.id
        _ = try await command("web.open", ["url": .string(r.server.url("/one"))])
        XCTAssertEqual(pages.pages[key]?.tabs.count, 1)
        XCTAssertTrue(r.m.newLayout() == nil)
        XCTAssertTrue(delete(home) == nil)
        XCTAssertTrue(pages.pages[key] == nil)
    }

    /// The person opened a browser pane in the layout an agent made: its undo leaves both and says so.
    func testTheUndoOfAnAgentsLayoutLeavesThePersonsPages() async throws {
        let r = try rig(), home = r.m.layout.id, present = ControlChanges.shared.present
        var notices: [String] = []
        ControlChanges.shared.present = { c, _, _ in notices.append(c.text) }
        defer { ControlChanges.shared.present = present }
        r.win.setContentSize(NSSize(width: 2600, height: 680))
        base.settle(r.host)
        let two: [String: ControlJSON] = ["layout": .string("side-by-side"), "left": .string("api"), "right": .string("db")]
        let makes: [(String, () throws -> ControlChange)] = [
            ("layout.set", { try ControlSessions.setLayout(two) }),
            ("layouts.new", { try ControlLayouts.new([:]) }),
        ]
        for (name, make) in makes {
            notices = []
            let change = try make(), made = r.m.layout.id
            if name == "layouts.new" { r.m.select(.live(key)) }
            let pane = try XCTUnwrap(r.m.layout.pane(showing: base.paneTarget("api")), name)
            AgentWindowControls.runPane(.web, pane: pane, in: r.m)
            XCTAssertTrue(pages.drafts[key] != nil, name)
            let logged = LoggedUndo(change)
            XCTAssertFalse(logged.run(), name)
            XCTAssertEqual(r.m.layout.id, made, name)
            XCTAssertTrue(pages.drafts[key] != nil, name)
            XCTAssertEqual(notices.count, 1, name)
            XCTAssertTrue(notices.last?.hasSuffix(": layout not deleted\nit is in use, or the only one") == true, "\(notices)")
            pages.closeDraft(key)
            XCTAssertTrue(logged.run(), name)
            XCTAssertFalse(r.m.layouts?.layouts.contains { $0.id == made } == true, name)
            XCTAssertEqual(notices.count, 1, name)
            XCTAssertTrue(r.m.switchLayout(home) == nil || r.m.layout.id == home, name)
        }
    }

    // MARK: - Sharing (#2862)

    private func listed() async throws -> Int {
        guard case .array(let blocks)? = try await command("web.list", [:])["blocks"] else { return -1 }
        return blocks.count
    }

    private func titles(_ tab: AgentWebPages.Tab?) -> [String] { tab.map(AgentWebTabItem.of)?.map(\.title) ?? [] }

    private func choose(_ title: String, _ id: String, line: UInt = #line) throws {
        let tab = pages.pages[key]?.tabs.first { $0.id == id }
        pages.choose(try XCTUnwrap(tab.map(AgentWebTabItem.of)?.first { $0.title == title }, line: line), for: id)
    }

    /// The menu of the tab, by its entries. Shared: the agent has the page, its address stays the person's. Stopped: it is gone
    /// for the agent. A new page is never shared, and an agent's page has no sharing item.
    func testSharingAPageAndStopping() async throws {
        let r = try rig(), id = try await opened(r, "/one")
        XCTAssertEqual(titles(tab), ["Strict", "Ask About This Page…", "Share with Claude"])
        XCTAssertEqual(AgentWebPane.spoken("one", tab), "one, Claude cannot see this page")
        var n = try await listed()
        XCTAssertEqual(n, 0)
        try choose("Share with Claude", id)
        XCTAssertEqual(tab?.sharing, .shared)
        XCTAssertEqual(titles(tab), ["Strict", "Ask About This Page…", "Stop Sharing"])
        XCTAssertEqual(AgentWebPane.spoken("one", tab), "one")
        n = try await listed()
        XCTAssertEqual(n, 1)
        let went = try await command("web.open", ["block": .string(id), "url": .string(r.server.url("/two"))])
        XCTAssertEqual(went["state"], .string("loaded"), "\(went)")
        XCTAssertTrue(tab?.field != nil && tab?.moves != nil, "the address and the buttons stay")

        _ = try await opened(r, "/one")
        XCTAssertEqual(tab?.isUnshared, true, "a new page")
        try choose("Stop Sharing", id)
        n = try await listed()
        XCTAssertEqual(n, 0)
        let gone = try? await command("web.open", ["block": .string(id), "url": .string(r.server.url("/one"))])
        XCTAssertTrue(gone == nil)

        _ = try await command("web.open", ["url": .string(r.server.url("/two"))])
        let agents = try XCTUnwrap(pages.pages[key]?.tabs.last)
        XCTAssertEqual(titles(agents), ["Strict", "Ask About This Page…"])
        XCTAssertFalse(agents.isUnshared)
        try choose("Strict", agents.id)
        XCTAssertEqual(pages.pages[key]?.tabs.last?.strictNote, "strict from the next open")
        XCTAssertEqual(pages.pages[key]?.tabs.last.map(AgentWebTabItem.of)?.first?.on, true, "the check mark")
    }

    /// Stop Sharing while a command runs: the mark goes at once, the command ends, and the page stays the person's.
    func testStopSharingEndsWhatRuns() async throws {
        let r = try rig(), id = try await opened(r, "/one")
        pages.share(true, for: id)
        var ended = false
        let run = Task { _ = try? await self.command("web.open", ["block": .string(id), "url": .string(r.server.url("/never"))]); ended = true }
        defer { run.cancel() }
        let runs = await until { r.server.saw("/never") == 1 && self.tab?.isUsed == true }
        XCTAssertTrue(runs, "\(String(describing: tab))")
        pages.share(false, for: id)
        XCTAssertEqual(tab?.isUsed, false, "the mark")
        let over = await until(.seconds(8)) { ended }   // the open alone would wait 20 s
        XCTAssertTrue(over)
        XCTAssertEqual(tab?.running, 0)
        XCTAssertEqual(tab?.id, id)
        XCTAssertEqual(tab?.isUnshared, true)
    }

    /// The button in the line does what the menu's item does.
    func testTheLineHasTheSharingButton() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let r = try rig(), id = try await opened(r, "/one")
        for (title, after) in [("Share with Claude", WebSharing.shared), ("Stop Sharing", .unshared)] {
            let (win, host) = AXTreeSupport.hosted(AgentWebLine(pages: pages, tab: tab, draft: nil, ended: false), CGSize(width: 900, height: 24))
            await press(host, title)
            XCTAssertEqual(pages.engine?.sharing(of: id), after)
            win.contentView = nil
        }
    }

    /// #2952: the real page and engine: the person's press, the line's button in the pane, sharing stopped and the page closed while
    /// it is theirs. The keyboard and the page's place stay through the line's coming and the button's press.
    func testThePersonTakesAPageAndGivesItBack() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let r = try rig(), id = try await opened(r, "/one"), page = try XCTUnwrap(view(id)), title = "Give Back to Claude"
        page.input.guards.add = { _ in NSObject() }
        page.input.guards.remove = { _ in }
        page.input.buttons = { 0 }
        /// A button the page itself never gets: a real one could open a menu.
        func takes() throws {
            page.input.noted(try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: page.convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                              windowNumber: r.win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            pages.refresh()
        }
        func read() async -> String {
            do { return try await command("web.snapshot", ["block": .string(id)])["nodes"] == nil ? "no nodes" : "read" } catch { return (error as? ControlError)?.code ?? "\(error)" }
        }
        try takes()
        XCTAssertEqual(tab?.isTaken, false, "Claude cannot see it, so nothing is taken")
        pages.share(true, for: id)
        base.settle(r.host)
        let place = page.convert(page.bounds, to: nil), keys = r.win.firstResponder
        XCTAssertTrue(r.win.pageHasKeys)
        said = []
        try takes()
        base.settle(r.host)
        XCTAssertEqual(tab?.isTaken, true)
        XCTAssertEqual(said, [AgentWebPane.takenSpoken])
        XCTAssertEqual(titles(tab), ["Strict", "Ask About This Page…", title, "Stop Sharing"])
        var seen = await read()
        XCTAssertEqual(seen, "busy")
        XCTAssertEqual(page.convert(page.bounds, to: nil), place)
        XCTAssertTrue(r.win.firstResponder === keys)
        await press(r.host, title)
        base.settle(r.host)
        XCTAssertEqual(tab?.isTaken, false)
        XCTAssertTrue(pages.engine?.taking(of: id) == nil)
        XCTAssertTrue(r.win.firstResponder === keys, "\(String(describing: r.win.firstResponder))")
        XCTAssertEqual(page.convert(page.bounds, to: nil), place)
        seen = await read()
        XCTAssertEqual(seen, "read")

        try takes()
        XCTAssertEqual(tab?.isTaken, true)
        try choose("Stop Sharing", id)
        XCTAssertEqual([tab?.isTaken, tab?.isUnshared], [false, true])
        XCTAssertFalse(titles(tab).contains(title))
        pages.share(true, for: id)
        XCTAssertEqual(tab?.isTaken, false, "taken before the sharing stopped")
        try takes()
        pages.close(id)
        pages.refresh()
        XCTAssertTrue(tab == nil)
        XCTAssertFalse(r.win.isVisible || r.win.isKeyWindow)
    }

    // MARK: - What a command tells of a page that is not shared (#2862)

    /// A command's whole answer, or its refusal.
    private func answer(_ name: String, _ args: [String: ControlJSON] = [:]) async throws -> String {
        var r = ControlRegistry.standard()
        r.from = "api"
        let c = try XCTUnwrap(r.commands[name], name)
        do {
            if let run = c.runAsync { return text(try await run(r, args)) }
            return text(try c.run(r, args))
        } catch { return "\(error)" }
    }

    /// sessions.new with every outside effect replaced.
    private func startable(_ r: Rig) {
        let island = AgentIslandController()
        island.historyDirs = { ["/tmp/dch-test"] }
        island.io = AgentPromptIO(read: { _ in "" }, status: { _ in "" }, send: { _, _ in }, noMirror: { _ in true })
        r.m.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 46, 1])
        r.m.island = { island }
        r.m.home = "/Users/example"
        r.m.shell = "/bin/fish"
        r.m.folderExists = { $0.hasPrefix("/Users/example") }
        r.m.spawnSession = { _, _, name, _ in AgentSessionKey(dir: "/tmp/dch-test", name: name ?? "?") }
    }

    /// The keys in order: two equal answers read the same.
    private func text(_ json: ControlJSON) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(json)).map { String(decoding: $0, as: UTF8.self) } ?? "\(json)"
    }

    private func change(_ made: () throws -> ControlChange) -> String {
        do { let c = try made(); return "\(c.summary) \(c.result) \(c.object ?? "") \(c.verb ?? "") \(c.note ?? "")" } catch { return "\(error)" }
    }

    /// A page of the person, a draft, and both look the same to every command that meets the pane: a browser pane of the session.
    func testNoCommandTellsOfAnUnsharedPageOrADraft() async throws {
        let r = try rig()
        r.site.page("/zebra", "<!doctype html><title>zebra</title>")
        func told() async throws -> [String] {
            var out: [String] = []
            for name in ["layouts.list", "web.list"] { out.append(try await answer(name)) }
            return out
        }
        var e = try await draft(r)
        let withDraft = try await told()
        XCTAssertTrue(withDraft.first?.contains("api browser") == true, "the pane may be seen: \(withDraft)")
        enter(r.server.url("/zebra?token=quokka"), e)
        let there = await shows(r) { self.pages.refresh(); return self.tab?.state?.title == "zebra" && r.win.pageHasKeys }
        XCTAssertTrue(there)
        let id = try XCTUnwrap(tab?.id), withPage = try await told()
        XCTAssertEqual(withPage, withDraft)
        e = try await draft(r)
        type("walrus.example", e)
        let withBoth = try await told()
        XCTAssertEqual(withBoth, withDraft)

        var said = withBoth
        for name in ["sessions.list", "sessions.get", "sessions.groups.list", "sessions.history"] { said.append(try await answer(name, ["name": .string("api")])) }
        for name in ["web.snapshot", "web.click", "web.type", "web.close", "web.open"] {
            func args(_ block: String) -> [String: ControlJSON] {
                ["block": .string(block), "url": .string("https://example.com"), "ref": .string("s1:e1"), "text": .string("x")]
            }
            let mine = try await answer(name, args(id)), none = try await answer(name, args("w-nothere"))
            XCTAssertEqual(mine.replacingOccurrences(of: id, with: "w-nothere"), none, name)
            said.append(mine)
        }
        XCTAssertEqual(pages.pages[key]?.tabs.count, 1, "web.close closed nothing")
        let beside: [String: ControlJSON] = ["session": .string("db"), "beside": .string("api")]
        said.append(change { try ControlLayouts.new(["name": .string("next")]) })   // refused: the person types
        said.append(change { try ControlSessions.focus(["name": .string("db")]) })
        said.append(change { try ControlNav.nextNeedsYou() })
        let home = r.m.layout.id
        func delete() -> String { change { try ControlLayouts.delete(["id": .string(home.uuidString)]) } }
        func start(_ name: String) -> String { change { try ControlSessions.new(["agent": .string("claude"), "name": .string(name), "cwd": .string("/Users/example/web")]) } }
        startable(r)
        said += [delete(), start("next-1")]
        XCTAssertTrue(r.m.newSession == nil, "no form over the person: \(said.last ?? "")")
        e.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        said.append("\(try ControlSessions.beside(beside, changes: ControlChanges()).result)")
        said.append(change { try ControlLayouts.rename(["id": .string(r.m.layout.id.uuidString), "name": .string("")]) })
        said.append(change { try ControlLayouts.new(["name": .string("next")]) })
        said.append(delete())
        XCTAssertTrue(said.last?.contains(ControlSessions.fieldOpen) == true, "\(said.last ?? "")")
        said.append(change { try ControlLayouts.switchTo(["previous": .bool(true)]) })
        said.append(try await answer("layouts.list"))
        said.append(start("next-2"))
        XCTAssertTrue(said.last?.hasPrefix("next-2") == true, "\(said.last ?? "")")
        print("#2862 answers:\n" + said.joined(separator: "\n"))
        for word in ["zebra", "quokka", "walrus", "127.0.0.1", "localhost", AgentWebPane.draftTitle, "draft"] {
            XCTAssertEqual(said.filter { $0.localizedCaseInsensitiveContains(word) }, [], word)
        }
    }

    // MARK: - Rows #2853 did not have

    /// The session ends while the person's page loads: the page stays theirs, Stop ends the load, and the next address opens.
    func testTheSessionEndsDuringALoad() async throws {
        let r = try rig()
        enter(r.server.url("/never"), try await draft(r))
        var there = await shows(r) { r.server.saw("/never") == 1 && self.tab?.phase == .loading }
        XCTAssertTrue(there, "\(String(describing: tab))")
        let id = try XCTUnwrap(tab?.id), field = try XCTUnwrap(tab?.field)
        r.m.store?.sessions = [base.session("db", .idle)]
        pages.refresh()
        XCTAssertEqual(tab?.id, id)
        XCTAssertFalse(pages.offers(key), "no new page")
        pages.stop(id)
        there = await until { self.pages.refresh(); return self.tab?.isLoading == false }
        XCTAssertTrue(there, "\(String(describing: tab))")
        pages.submit(r.server.url("/one"), in: field)
        there = await settled("one")
        XCTAssertTrue(there, "\(String(describing: tab))")
        XCTAssertEqual(said, [])
        XCTAssertTrue(webPane(r) != nil)
    }

    /// 12 pages are open: the draft says so and stays; after one is closed the same Return opens it.
    func testADraftSaysThatNoPlaceIsFree() async throws {
        let r = try rig()
        for _ in 0..<WebBlockCommands.most { _ = try await command("web.open", ["url": .string(r.server.url("/two"))]) }
        XCTAssertEqual(pages.pages[key]?.tabs.count, WebBlockCommands.most)
        let e = try await draft(r)
        enter(r.server.url("/one"), e)
        let full = "12 web pages are open, the most at once: close one first."
        var there = await shows(r) { self.pages.drafts[self.key]?.said == full }
        XCTAssertTrue(there, "\(String(describing: pages.drafts))")
        XCTAssertTrue(r.editor === e)
        XCTAssertEqual(r.server.saw("/one"), 0)
        pages.close(try XCTUnwrap(pages.pages[key]?.tabs.last?.id))
        e.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        there = await shows(r) { self.tab?.field != nil && self.tab?.phase == .page }
        XCTAssertTrue(there, "\(String(describing: tab))")
        XCTAssertEqual(pages.pages[key]?.tabs.count, WebBlockCommands.most)
    }
}
