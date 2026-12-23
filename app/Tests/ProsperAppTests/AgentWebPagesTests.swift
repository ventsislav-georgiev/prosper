import AppKit
import Network
import ProsperControl
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// Stands for ProsperWebBlock: it asks the host for a place and tells it of a close, as WebBlockCommands does.
@MainActor private final class StubEngine: AgentWebEngine {
    weak var host: (any WebBlockHost)?
    var states: [String: WebBlockState] = [:], views: [String: NSView] = [:], closed: [String] = [], all = 0
    /// Runs in the middle of a command.
    var during: (@MainActor () -> Void)?
    private var made = 0
    init(_ host: any WebBlockHost) { self.host = host }

    static func state(_ title: String = "", address: String = "https://docs.example.test", blocked: String? = nil, crashed: Bool = false) -> WebBlockState {
        WebBlockState(address: address, title: title, blockedHost: blocked, isLoading: false, isCrashed: crashed, isStrict: false)
    }

    func run(_ command: String, _ registry: ControlRegistry, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        let from = registry.from ?? ""
        var id = "w-\(made + 1)"
        if case .string(let s)? = args["block"] { id = s } else { made += 1 }
        switch command {
        case "web.open":
            if case .notShown(let reason)? = host?.place(id, beside: from) { throw ControlError(reason) }
            during?()
            views[id] = NSView()
            states[id] = Self.state("Page \(id)")
        case "web.close":
            close(id)
            host?.remove(id)
        default: during?()
        }
        return .string(id)
    }
    func view(for id: String) -> NSView? { views[id] }
    func state(of id: String) -> WebBlockState? { states[id] }
    func close(_ id: String) { closed.append(id); (views[id], states[id]) = (nil, nil) }
    func closeAll() { all += 1; (views, states) = ([:], [:]) }
}

/// #2791: Claude's pages in the browser pane: the switch, the tabs, every way a page and the pane end. The app rows run on a
/// stub engine, the page rows on real blocks and a test server. No dch, no window on screen, layouts in a private suite.
@MainActor final class AgentWebPagesTests: WebBlockTestCase {
    private let base = AgentWindowD1Tests()
    private var pages: AgentWebPages! // made in setUp
    private var on = true, made = 0
    private var stub: StubEngine?
    private var shown: AgentWindowModel?
    private var restore: [@MainActor () -> Void] = []

    override func setUp() async throws {
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
        }]
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        (on, made, stub, shown) = (true, 0, nil, nil)
        pages = AgentWebPages()
        pages.isOn = { [unowned self] in self.on }
        pages.makeEngine = { [unowned self] host in
            self.made += 1
            let engine = StubEngine(host)
            self.stub = engine
            return engine
        }
        AgentWebPages.shared = pages
        ControlSessions.model = { [unowned self] in self.shown }
        ControlSessions.windowOpen = { [unowned self] in self.shown != nil }
        ControlSessions.islandStore = { [unowned self] in self.shown?.store }
    }

    override func tearDown() async throws {
        shown?.close()
        restore.forEach { $0() }
        restore = []
        shown = nil
        pages = nil
    }

    private func web(_ name: String) -> PaneTarget { .web(dir: "/tmp/dch-test", name: name) }

    private func names(_ l: PaneLayout?) -> [String] {
        l?.panes.map {
            switch $0.target {
            case let .session(_, n)?: n
            case let .web(_, n)?: n + "*"
            default: "-"
            }
        } ?? []
    }

    /// The window's model over `targets`, side by side; the sessions are api, api-qa and db.
    @discardableResult
    private func window(_ targets: [PaneTarget?], layouts: UserDefaults? = nil) -> AgentWindowModel {
        let m = base.windowModel(base.store(["api", "api-qa", "db"].map { base.session($0, .idle) }), layouts: layouts ?? base.layoutSuite())
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        if layouts == nil { m.adopt(base.paneLayout(targets)) }
        m.setVisible(true)
        shown = m
        pages.attach(m)
        return m
    }

    @discardableResult
    private func send(_ command: String, _ args: [String: ControlJSON] = [:], from: String = "api") async throws -> String {
        var r = ControlRegistry.standard()
        r.from = from
        let run = try XCTUnwrap(r.commands[command]?.runAsync)
        guard case .string(let id) = try await run(r, args) else { return "" }
        return id
    }

    @discardableResult
    private func open(_ from: String = "api") async throws -> String {
        try await send("web.open", ["url": .string("https://docs.example.test/a")], from: from)
    }

    private func refusal(_ body: @MainActor () async throws -> Void) async -> String {
        do { try await body(); return "no refusal" } catch { return (error as? ControlError)?.message ?? "\(error)" }
    }

    private func tabs(_ name: String = "api") -> AgentWebPages.Pages? { pages.pages[base.paneKey(name)] }

    // MARK: - The switch

    func testOffEveryCommandNamesTheSwitchAndNoEngineIsMade() async throws {
        on = false
        let m = window([base.paneTarget("api")])
        for command in ["web.open", "web.snapshot", "web.click", "web.type", "web.close", "web.list"] {
            let said = await refusal { try await self.send(command, ["url": .string("https://docs.example.test")]) }
            XCTAssertEqual(said, AgentWebPages.off, command)
        }
        XCTAssertTrue(AgentWebPages.off.contains(AgentWebPages.setting))
        XCTAssertEqual(made, 0)
        XCTAssertTrue(pages.engine == nil)
        XCTAssertEqual(names(m.layout), ["api"])
    }

    func testOffWhilePagesAreOpenEndsThemAndEveryPane() async throws {
        let m = window([base.paneTarget("api"), base.paneTarget("api-qa"), web("db")])
        try await open()
        try await open("api-qa")
        let engine = try XCTUnwrap(stub)
        pages.switched(on: false)
        XCTAssertEqual(engine.all, 1)
        XCTAssertTrue(pages.pages.isEmpty)
        XCTAssertTrue(pages.engine == nil)
        XCTAssertEqual(names(m.layout), ["api", "api-qa"], "also the pane without a page")
        XCTAssertEqual(m.layouts?.webOwners, [])
    }

    /// Turned off with no window: the panes a layout still has go with the next one.
    func testTheNextWindowDropsThePanesOfASwitchThatIsOff() throws {
        let l = base.paneLayout([base.paneTarget("api"), web("api")]), d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        on = false
        XCTAssertEqual(names(window([], layouts: d).layout), ["api"])
    }

    func testOnlyAPersonTurnsItOn() throws {
        let key = Preferences.agentBrowserPaneKey, before = Preferences.defaults.object(forKey: key) as? Bool
        XCTAssertThrowsError(try ControlSettings.apply(["agentBrowserPane": .bool(true)])) {
            XCTAssertEqual(($0 as? ControlError)?.message, "agentBrowserPane is changed in Settings only")
        }
        XCTAssertEqual(Preferences.defaults.object(forKey: key) as? Bool, before)
        XCTAssertFalse(EngineSettings(store: scratchDefaults("web-switch")).agentBrowserPane, "off by default")
    }

    /// The app's list of the commands and the engine's.
    func testTheCommandsAreTheEnginesOwn() {
        var theirs = ControlRegistry()
        let commands = WebBlockCommands(blocks: blocks(WebBlockProxy(endpoint: .hostPort(host: "127.0.0.1", port: 9), user: "nobody", password: "asks")), host: pages)
        commands.register(into: &theirs)
        let ours = ControlRegistry.standard().commands.filter { $0.key.hasPrefix("web.") }
        XCTAssertEqual(ours.keys.sorted(), theirs.commands.keys.sorted())
        for (name, command) in theirs.commands {
            XCTAssertEqual(ours[name]?.summary, command.summary, name)
            XCTAssertEqual(ours[name]?.args, command.args, name)
            XCTAssertEqual(ours[name]?.mutates, command.mutates, name)
            XCTAssertEqual(ours[name]?.endsWithCaller, command.endsWithCaller, name)
        }
    }

    // MARK: - Opens

    func testEveryOpenIsATabAndTheFrontOneAndTheFocusStay() async throws {
        let m = window([base.paneTarget("api")]), focused = m.layout.focused
        let first = try await open()
        XCTAssertEqual(names(m.layout), ["api", "api*"])
        let layout = m.layout, second = try await open(), third = try await open()
        XCTAssertEqual(tabs()?.tabs.map(\.id), [first, second, third])
        XCTAssertEqual(tabs()?.front, first)
        XCTAssertEqual(m.layout, layout)
        XCTAssertEqual(m.layout.focused, focused)
        XCTAssertEqual(made, 1)
        pages.select(third)
        try await send("web.open", ["block": .string(first), "url": .string("https://docs.example.test/b")])
        XCTAssertEqual(tabs()?.front, third, "an open in a block that is there")
        XCTAssertEqual(tabs()?.tabs.count, 3)
    }

    func testARefusalSaysWhyAndLeavesNothing() async throws {
        func check(_ why: AgentWindowModel.BesideRefusal, line: UInt = #line) async {
            let before = shown?.layout, said = await refusal { try await self.open() }
            XCTAssertEqual(said, why.rawValue, line: line)
            XCTAssertTrue(pages.pages.isEmpty, line: line)
            XCTAssertEqual(shown?.layout, before, line: line)
        }
        await check(.besideNotShown)   // no window, so no session either
        var m = window([base.paneTarget("db")])
        await check(.besideNotShown)
        ControlSessions.windowOpen = { false }
        await check(.windowClosed)
        ControlSessions.windowOpen = { true }
        m.close()
        m = window([base.paneTarget("api"), base.paneTarget("db")])
        var zoomed = m.layout
        zoomed.zoomed = zoomed.focused
        m.adopt(zoomed)
        await check(.zoomed)
        zoomed.zoomed = nil
        m.adopt(zoomed)
        m.paneArea = CGRect(x: 0, y: 0, width: 300, height: 200)
        await check(.noRoom)
        m.paneArea = AgentWindowD1Tests.wideArea
        AgentPaneLayout.splitsEnabled = false
        await check(.splitsOff)
    }

    func testTheTabSaysThatACommandRuns() async throws {
        window([base.paneTarget("api"), base.paneTarget("api-qa")])
        let id = try await open()
        let engine = try XCTUnwrap(stub)
        let seen = WebBox<[Int]>([])
        engine.during = { [unowned self] in seen.value.append(self.tabs()?.tabs.last?.running ?? -1) }
        try await send("web.click", ["block": .string(id)])
        try await send("web.click", ["block": .string(id)], from: "api-qa")
        let next = try await open()
        XCTAssertEqual(seen.value, [1, 0, 1], "another session's command shows nothing here")
        XCTAssertEqual(tabs()?.tabs.map(\.running), [0, 0])
        XCTAssertEqual(tabs()?.tabs.last?.id, next)
        XCTAssertEqual(tabs()?.tabs.last?.asked, "https://docs.example.test")
    }

    /// Sessions with a pane each; the name of one begins with the name of the other.
    func testTwoSessionsHaveTheirOwnPages() async throws {
        let m = window([base.paneTarget("api"), base.paneTarget("api-qa")])
        let a = try await open(), b = try await open("api-qa")
        XCTAssertEqual(Set(names(m.layout)), ["api", "api*", "api-qa", "api-qa*"])
        XCTAssertFalse(pages.isLive(session: "api-"))
        XCTAssertTrue(pages.isLive(session: "api-qa"))
        pages.close(a)
        XCTAssertEqual(tabs("api-qa")?.tabs.map(\.id), [b])
        XCTAssertEqual(stub?.closed, [a])
        XCTAssertEqual(Set(names(m.layout)), ["api", "api-qa", "api-qa*"])
    }

    // MARK: - Ends

    func testThePersonClosesTabsAndTheLastTakesThePane() async throws {
        let m = window([base.paneTarget("api")]), before = m.layout
        let a = try await open(), b = try await open()
        pages.close(a)
        XCTAssertEqual(stub?.closed, [a])
        XCTAssertEqual(tabs()?.front, b)
        XCTAssertEqual(names(m.layout), ["api", "api*"])
        pages.close(b)
        XCTAssertEqual(stub?.closed, [a, b])
        XCTAssertTrue(tabs() == nil)
        XCTAssertEqual(m.layout.panes, before.panes, "the pane the session had")
    }

    func testWebCloseEndsTheTabThenThePane() async throws {
        let m = window([base.paneTarget("api"), base.paneTarget("db")])
        let a = try await open(), b = try await open()
        try await send("web.close", ["block": .string(b)])
        XCTAssertEqual(names(m.layout).filter { $0 == "api*" }.count, 1)
        try await send("web.close", ["block": .string(a)])
        XCTAssertEqual(names(m.layout), ["api", "db"])
        XCTAssertEqual(stub?.closed, [b, a], "once each")
    }

    func testAPaneThatGoesEndsItsPagesOnceAndMovesNothingElse() async throws {
        let m = window([base.paneTarget("api"), base.paneTarget("api-qa")])
        let a = try await open(), b = try await open(), other = try await open("api-qa")
        m.closePane(try XCTUnwrap(m.layout.pane(showing: web("api"))))
        XCTAssertEqual(stub?.closed, [a, b])
        XCTAssertTrue(tabs() == nil)
        XCTAssertEqual(tabs("api-qa")?.tabs.map(\.id), [other])
        XCTAssertEqual(names(m.layout), ["api", "api-qa", "api-qa*"])
    }

    func testADeletedLayoutEndsItsPages() async throws {
        let l = base.paneLayout([base.paneTarget("api"), web("api")]), other = base.paneLayout([base.paneTarget("db")]), d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l, other], active: l.id, mru: [l.id, other.id]).encode(), forKey: "agentWindowLayouts")
        let m = window([], layouts: d), a = try await open()
        XCTAssertTrue(m.deleteLayout(m.layout.id) == nil)
        XCTAssertEqual(stub?.closed, [a])
        XCTAssertTrue(pages.pages.isEmpty)
    }

    /// The last page goes while the person types the layout's name: the field stays.
    func testTheLastPageGoesDuringARename() async throws {
        let m = window([base.paneTarget("api")]), a = try await open(), id = m.layout.id
        m.beginLayoutRename(id)
        XCTAssertEqual(m.layoutRenaming, id)
        pages.close(a)
        XCTAssertEqual(m.layoutRenaming, id)
        XCTAssertEqual(names(m.layout), ["api"])
        XCTAssertEqual(stub?.closed, [a])
    }

    /// No window can close the pane: the next one does.
    func testThePaneOfPagesThatEndedWithNoWindowGoesWithTheNext() async throws {
        let l = base.paneLayout([base.paneTarget("api"), web("api")]), d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        let m = window([], layouts: d), a = try await open()
        m.close()
        shown = nil
        pages.close(a)
        XCTAssertEqual(names(window([], layouts: d).layout), ["api"])
    }

    /// The layouts a new window reads have no pane for a session any more, and nobody told: its pages end, the others stay.
    func testANewWindowEndsThePagesThatHaveNoPane() async throws {
        let m = window([base.paneTarget("api"), base.paneTarget("api-qa")])
        let a = try await open(), b = try await open("api-qa")
        m.close()
        let l = base.paneLayout([base.paneTarget("api-qa"), web("api-qa")]), d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        window([], layouts: d)
        XCTAssertEqual(stub?.closed, [a])
        XCTAssertTrue(tabs() == nil)
        XCTAssertEqual(tabs("api-qa")?.tabs.map(\.id), [b])
    }

    /// The New session form is open in the pane when its last page ends: the pane goes when the form does.
    func testThePaneUnderTheFormGoesWhenTheFormCloses() async throws {
        let m = window([base.paneTarget("api"), base.paneTarget("db")]), a = try await open()
        m.focusPane(try XCTUnwrap(m.layout.pane(showing: web("api"))))
        let island = AgentIslandController()
        island.historyDirs = { ["/tmp/dch-test"] }
        (m.island, m.home) = ({ island }, "/Users/example")
        m.store?.controlDch = DchCommand.Binary(path: "/fake/dch", version: [1, 46, 1])
        m.openNewSession()
        XCTAssertTrue(m.newSession != nil, "the form is open")
        try await send("web.close", ["block": .string(a)])
        XCTAssertTrue(names(m.layout).contains("api*"), "under the form")
        m.cancelNewSession()
        let gone = await until(.seconds(5)) { !self.names(m.layout).contains("api*") }
        XCTAssertTrue(gone)
        XCTAssertEqual(names(m.layout), ["api", "db"])
    }

    /// The last page beside its session ends while another layout shows that session too: its row, already selected, is
    /// clicked and nothing moves.
    func testTheSelectedRowMovesNowhereAfterTheLastPage() async throws {
        let two = base.paneLayout([base.paneTarget("api"), base.paneTarget("db")]), one = base.paneLayout([base.paneTarget("api"), web("api")])
        let d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [two, one], active: one.id, mru: [one.id, two.id]).encode(), forKey: "agentWindowLayouts")
        let m = window([], layouts: d), a = try await open()
        pages.close(a)
        XCTAssertEqual(names(m.layout), ["api"])
        XCTAssertTrue(m.parked != nil, "the single-pane view")
        m.select(.live(base.paneKey("api")))
        XCTAssertEqual(names(m.layout), ["api"])
        m.select(.live(base.paneKey("db")))
        XCTAssertEqual(names(m.layout), ["api", "db"], "another row still goes to its layout")
    }

    func testAnEndedSessionKeepsItsPages() async throws {
        let m = window([base.paneTarget("api")]), a = try await open(), key = base.paneKey("api")
        XCTAssertFalse(m.webEnded(key))
        try XCTUnwrap(m.store).sessions = [base.session("db", .idle)]
        XCTAssertTrue(m.webEnded(key))
        XCTAssertEqual(tabs()?.tabs.map(\.id), [a])
        XCTAssertEqual(stub?.closed, [])
        XCTAssertFalse(pages.isLive(session: "api"))
    }

    // MARK: - A browser pane alone

    func testABrowserPaneAloneOutlivesASidebarPick() async throws {
        func only(_ target: PaneTarget) throws -> AgentWindowModel {
            let l = base.paneLayout([target]), d = base.layoutSuite()
            d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
            return window([], layouts: d)
        }
        let m = try only(web("api")), a = try await open(), id = m.layout.id
        XCTAssertTrue(m.layoutMade)
        m.select(.live(base.paneKey("db")))
        XCTAssertEqual(names(m.layout), ["db"])
        XCTAssertEqual(m.layouts?.webOwners, [base.paneKey("api")])
        XCTAssertEqual(stub?.closed, [])
        XCTAssertEqual(m.layoutRows?.map(\.id), [id], "the way back")
        XCTAssertTrue(m.switchLayout(id) == nil)
        XCTAssertEqual(names(m.layout), ["api*"])
        XCTAssertEqual(tabs()?.tabs.map(\.id), [a])
        m.close()
        XCTAssertFalse(try only(base.paneTarget("api")).layoutMade, "control: a session alone")
    }

    // MARK: - What the tabs show

    func testWhatAPageWroteIsOneCutLine() {
        let host = String(repeating: "a", count: 300) + ".example.test"
        var tab = AgentWebPages.Tab(id: "w-1", asked: "https://docs.example.test")
        tab.state = StubEngine.state("Pay\u{202E}moc\n\u{7}now " + String(repeating: "x", count: 300), blocked: host)
        for text in [tab.title, tab.blocked ?? ""] {
            XCTAssertFalse(text.unicodeScalars.contains { $0.value < 32 || $0.value == 0x202E }, text)
            XCTAssertLessThan(text.count, 120)
        }
        XCTAssertTrue(tab.title.hasPrefix("Pay"))
        tab.state = StubEngine.state("\u{202E} \n")
        XCTAssertEqual(tab.title, "https://docs.example.test", "no title: the address")
        tab.state = nil
        XCTAssertEqual(tab.phase, .failed)
        XCTAssertEqual(tab.address, "https://docs.example.test")
        tab.running = 1
        XCTAssertEqual(tab.phase, .loading)
        tab.state = StubEngine.state(crashed: true)
        XCTAssertEqual(tab.phase, .crashed)
    }

    /// The page view: one in front, the rest hidden in the same window; an open's new view takes the old one's place.
    func testANewViewAfterAnOpenIsTheOneShown() throws {
        let host = AgentWebPageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)), a = NSView(), b = NSView(), new = NSView()
        host.show([("w-1", a), ("w-2", b)], front: "w-1")
        XCTAssertEqual([a.isHidden, b.isHidden], [false, true])
        XCTAssertEqual(b.frame, host.bounds)
        host.show([("w-1", new), ("w-2", b)], front: "w-1")
        XCTAssertTrue(a.superview == nil)
        XCTAssertTrue(new.superview === host && !new.isHidden)
        host.show([("w-1", new), ("w-2", b)], front: nil)
        XCTAssertTrue(new.isHidden)
        let other = AgentWebPageView(frame: host.frame)
        other.show([("w-1", new)], front: "w-1")
        host.end()
        XCTAssertTrue(new.superview === other, "another pane has it already")
    }

    /// The state is asked for on screen only.
    func testThePollRunsOnlyOnScreen() {
        let was = AgentWebPageView.onScreen
        defer { AgentWebPageView.onScreen = was }
        let host = AgentWebPageView(frame: .zero)
        host.refresh = {}
        XCTAssertTrue(host.timer == nil, "in no window")
        let w = hiddenWindow(host)
        XCTAssertTrue(host.timer == nil, "a window that is not on screen")
        AgentWebPageView.onScreen = { _ in true }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: w)
        XCTAssertTrue(host.timer != nil)
        host.refresh = nil
        XCTAssertTrue(host.timer == nil, "the pane is not drawn")
        host.refresh = {}
        XCTAssertTrue(host.timer != nil)
        host.removeFromSuperview()
        XCTAssertTrue(host.timer == nil)
    }

    // MARK: - Real pages

    private nonisolated static let page = """
    <!doctype html><meta charset=utf-8><title>form</title><button id=b style="width:200px;height:40px" onclick="CLICKS++">Greet</button><script>var CLICKS=0</script>
    """

    private func shows(_ host: NSView, _ met: @MainActor () -> Bool) async -> Bool {
        await until { host.layoutSubtreeIfNeeded(); return met() }
    }

    /// The page's view is in the pane of the window; no event monitor is installed and the person's mouse is not read.
    private func drawn(_ id: String, in host: NSView) async throws -> WebBlockView {
        let found = await shows(host) { self.pages.engine?.view(for: id)?.superview is AgentWebPageView && self.pages.engine?.view(for: id)?.isDescendant(of: host) == true }
        XCTAssertTrue(found, "\(id) is not in the pane")
        let view = try XCTUnwrap(pages.engine?.view(for: id) as? WebBlockView), input = view.input
        input.guards.add = { _ in NSObject() }
        input.guards.remove = { _ in }
        input.buttons = { 0 }
        input.now = { ContinuousClock.now + .seconds(60) }
        input.pause = { try? await Task.sleep(for: $0) }
        return view
    }

    private func reply(_ command: String, _ args: [String: ControlJSON]) async throws -> [String: ControlJSON] {
        var r = ControlRegistry.standard()
        r.from = "api"
        let run = try XCTUnwrap(r.commands[command]?.runAsync)
        guard case .object(let o) = try await run(r, args) else { return [:] }
        return o
    }

    /// Two pages in one pane: the hidden one answers a snapshot and a click. Then the ways a pane leaves the screen and comes
    /// back: another layout, and the window closed and opened. No page loads twice, and what it holds is still there.
    func testPagesLiveOnInTheRealPane() async throws {
        let site = try server { _, done in done(.init(type: "text/html", body: Self.page)) }
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(site.proxy), host: $0) }
        let l = base.paneLayout([web("api")]), d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        var m = window([], layouts: d)
        var (win, host) = base.focusWindow(m)
        var ids: [String] = []
        for path in ["/a", "/b"] {
            let r = try await reply("web.open", ["url": .string(site.url(path))])
            XCTAssertEqual(r["state"], .string("loaded"), "\(r)")
            guard case .string(let id)? = r["block"] else { return XCTFail("no block in \(r)") }
            ids.append(id)
        }
        let a = try XCTUnwrap(ids.first), b = try XCTUnwrap(ids.last)
        let front = try await drawn(a, in: host), behind = try await drawn(b, in: host)
        XCTAssertEqual([front.isHidden, behind.isHidden], [false, true])
        XCTAssertTrue(behind.window === win)
        let person = win.firstResponder
        for (id, view) in [(b, behind), (a, front)] {
            let seen = try await reply("web.snapshot", ["block": .string(id)])
            guard case .array(let nodes)? = seen["nodes"] else { return XCTFail("no nodes in \(seen)") }
            let refs = nodes.compactMap { n -> ControlJSON? in if case .object(let o) = n, o["ref"] != nil { o["ref"] } else { nil } }
            let done = try await reply("web.click", ["block": .string(id), "ref": try XCTUnwrap(refs.first, "\(nodes)")])
            XCTAssertEqual(done["done"], .bool(true), "\(done)")
            let clicks = await js(view, "CLICKS")
            XCTAssertEqual(clicks, "1")
        }
        XCTAssertTrue(win.firstResponder === person, "the person's focus")
        pages.select(b)
        let swapped = await shows(host) { front.isHidden && !behind.isHidden }
        XCTAssertTrue(swapped)

        m.select(.live(base.paneKey("db")))
        let left = await shows(host) { front.window == nil }
        XCTAssertTrue(left, "another layout")
        XCTAssertTrue(m.switchLayout(l.id) == nil)
        _ = try await drawn(b, in: host)

        win.contentView = nil
        m.close()
        m = window([], layouts: d)
        (win, host) = base.focusWindow(m)
        let back = try await drawn(b, in: host), clicks = await js(back, "CLICKS")
        XCTAssertTrue(back === behind)
        XCTAssertEqual(clicks, "1")
        XCTAssertEqual([site.saw("/a"), site.saw("/b")], [1, 1], "no reload")
        win.contentView = nil
    }

    /// The app lets go of the pages: nothing of them is left.
    func testLettingGoEndsThePages() async throws {
        let site = try server { _, done in done(.init(type: "text/html", body: Self.page)) }
        window([web("api")])
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(site.proxy), host: $0) }
        guard case .string(let id)? = try await reply("web.open", ["url": .string(site.url("/a"))])["block"] else { return XCTFail("no block") }
        let view = WebWeak(pages.engine?.view(for: id)), engine = WebWeak(pages.engine)
        XCTAssertTrue(view.object != nil)
        pages = AgentWebPages()
        AgentWebPages.shared = pages
        shown?.webPaneGone = nil
        let gone = await until { engine.object == nil && view.object == nil }
        XCTAssertTrue(gone)
    }
}
