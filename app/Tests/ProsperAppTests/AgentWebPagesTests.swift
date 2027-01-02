import AppKit
import Network
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// Stands for ProsperWebBlock: it asks the host for a place and tells it of a close, as WebBlockCommands does.
@MainActor final class StubEngine: AgentWebEngine {
    weak var host: (any WebBlockHost)?
    var signIns: WebSignIns?   // #3255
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
    func opensStrict(_ id: String) -> Bool? { states[id]?.isStrict }
    func setStrict(_ on: Bool, for id: String) {}
    func close(_ id: String) { closed.append(id); (views[id], states[id]) = (nil, nil) }
    func closeAll() { all += 1; (views, states) = ([:], [:]) }
    // #3265.
    var windows: [String: AgentWebWindow] = [:], windowViews: [String: NSView] = [:], didWindow: [String] = []
    func window(of id: String) -> AgentWebWindow? { windows[id] }
    func windowView(of id: String) -> NSView? { windowViews[id] }
    func windowBack(of id: String) { didWindow.append("back \(id)") }
    func closeWindow(of id: String) {
        didWindow.append("close \(id)")
        windows[id] = nil
        windowViews.removeValue(forKey: id)?.removeFromSuperview()
    }
    // The person's calls are AgentWebAddressTests', on the engine itself.
    func openForPerson(beside session: String, address: String) async -> WebPersonAnswer { .over }
    func go(_ id: String, to address: String) async -> WebPersonAnswer { .over }
    /// #3223: the reloads, and how each is answered; none left: it loads.
    var reloads: [String] = [], reloadAnswers: [WebPersonAnswer] = []
    func reload(_ id: String) async -> WebPersonAnswer {
        reloads.append(id)
        if !reloadAnswers.isEmpty { return reloadAnswers.removeFirst() }
        (views[id], states[id]) = (NSView(), Self.state("Page \(id)"))
        return .loaded(id)
    }
    func back(_ id: String) -> Bool { false }
    func forward(_ id: String) -> Bool { false }
    func stop(_ id: String) {}
    func moves(of id: String) -> WebMoves? { nil }
    func sharing(of id: String) -> WebSharing? { states[id].map { _ in .agents } }
    func setShared(_ on: Bool, for id: String) {}
    func fullAddress(of id: String) -> String? { states[id] == nil ? nil : whole }
    /// #2796 (AgentWebUnloadTests): the whole address of every page, the pages the person had, the presses, and their answers; none
    /// left: it loads.
    var whole: String?, had: Set<String> = [], opens: [String] = [], answers: [WebPersonAnswer] = []
    func isSpare(_ id: String) -> Bool { states[id]?.isCrashed == false && taken[id] == nil && !had.contains(id) }
    func openAgain(_ id: String, beside session: String, address: String, strict: Bool) async -> WebPersonAnswer {
        opens.append("\(id) \(session) \(address) \(strict)")
        if !answers.isEmpty { return answers.removeFirst() }
        (views[id], states[id]) = (NSView(), Self.state("Page \(id)"))
        return .loaded(id)
    }
    // #2879: AgentWebAskTests'.
    func selection(of id: String) async -> WebSelectionAnswer { .none }
    func point(at point: CGPoint, of id: String) async -> WebPointAnswer { .none }
    func pick(at point: CGPoint, of id: String) async -> WebPickAnswer { .none }
    func step(_ step: WebStep, from point: CGPoint?, of id: String) async -> WebPointAnswer { .none }
    func pickPresent(of id: String) async -> WebPickAnswer { .none }
    func offer(_ pick: WebPick) -> Bool { false }
    /// #2952: the pages the person has, with the number of their last act; what was asked back; and what comes right after.
    var taken: [String: Int] = [:], backs: [Int?] = [], afterBack: (@MainActor () -> Void)?
    func taking(of id: String) -> Int? { states[id] == nil ? nil : taken[id] }
    func giveBack(_ id: String, as number: Int?) -> Bool {
        backs.append(number)
        guard let has = taken[id], number == nil || number == has else { return false }
        taken[id] = nil
        afterBack?()
        return true
    }
    /// #2954 (AgentWebPointViewTests): what is pointed at and where it is, the questions for the place, which wait in `held` while
    /// `holds`, and the numbers that were ended.
    var points: [String: WebPointing] = [:], places: [String: CGRect] = [:], asked = 0, holds = false, ended: [Int?] = []
    /// #3622 (AgentWebQuestionTests): what is asked, the answers, and the hosts with a no.
    var questions: [String: WebQuestion] = [:], answered: [String] = [], refused: [String: String] = [:]
    func question(of id: String) -> WebQuestion? { questions[id] }
    func answer(_ number: Int, _ isYes: Bool, of id: String) { answered.append("\(number) \(isYes) \(id)"); questions[id] = nil }
    func refusedHost(of id: String) -> String? { refused[id] }
    func allow(_ host: String, in id: String) { answered.append("allow \(host) \(id)"); refused[id] = nil }
    /// #3224.
    var notices: [String: WebNotice] = [:], acts: [String: WebAct] = [:]
    func notice(of id: String) -> WebNotice? { notices[id] }
    func acting(of id: String) -> WebAct? { acts[id] }
    var held: [CheckedContinuation<CGRect?, Never>] = []
    func pointing(of id: String) -> WebPointing? { states[id] == nil ? nil : points[id] }
    func pointingPlace(of id: String) async -> CGRect? {
        asked += 1
        return holds ? await withCheckedContinuation { held.append($0) } : places[id]
    }
    func endPointing(_ id: String, _ number: Int?) {
        ended.append(number)
        if number == nil || points[id]?.number == number { points[id] = nil }
    }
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
        pages.listedDirs = { ["/tmp/dch-test"] }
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
        for command in ["web.open", "web.reload", "web.snapshot", "web.screenshot", "web.click", "web.type", "web.choose", "web.steps", "web.wait", "web.console", "web.point", "web.picked", "web.close", "web.list", "web.sign_in"] {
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
            XCTAssertEqual([ours[name]?.provesSession, command.provesSession], [true, true], name)   // #3046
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

    private func reply(_ command: String, _ args: [String: ControlJSON] = [:], from: String = "api") async throws -> [String: ControlJSON] {
        var r = ControlRegistry.standard()
        r.from = from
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

    /// The real engine over a test server.
    private func realServer() throws -> WebTestServer {
        let site = WebTestSite()
        site.page("/a", Self.page)
        let s = try server(site)
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(s.proxy), host: $0) }
        return s
    }

    private func block(_ url: String, _ more: [String: ControlJSON] = [:], from: String = "api", line: UInt = #line) async throws -> String {
        let r = try await reply("web.open", more.merging(["url": .string(url)]) { a, _ in a }, from: from)
        XCTAssertEqual(r["state"], .string("loaded"), "\(r)", line: line)
        guard case .string(let id)? = r["block"] else { XCTFail("no block in \(r)", line: line); return "w-none" }
        return id
    }

    private func code(_ body: @MainActor () async throws -> Void) async -> String {
        do { try await body(); return "no refusal" } catch { return (error as? ControlError)?.code ?? "\(error)" }
    }

    private func find<V: NSView>(_ type: V.Type, in view: NSView) -> V? {
        if let v = view as? V { return v }
        for sub in view.subviews { if let v = find(type, in: sub) { return v } }
        return nil
    }

    // MARK: - The person has a page (#2952)

    /// VoiceOver's sentences go to a list for the rest of the row.
    private func recorded() -> () -> [String] {
        final class Said { var all: [String] = [] }
        let said = Said(), was = RecorderView.announce
        RecorderView.announce = { said.all.append($0) }
        restore.append { RecorderView.announce = was }
        return { said.all }
    }

    private func titles(_ id: String) -> [String] { tabs()?.tabs.first { $0.id == id }.map(AgentWebTabItem.of)?.map(\.title) ?? [] }

    /// The tab, its menu and VoiceOver, once; no "Claude is using this page" beside it; and back by the menu's item.
    func testATakenPageSaysSoOnceAndIsGivenBack() async throws {
        let said = recorded()
        window([base.paneTarget("api")])
        let first = try await open(), second = try await open(), engine = try XCTUnwrap(stub), back = "Give Back to Claude"
        func tab(_ id: String) -> AgentWebPages.Tab? { tabs()?.tabs.first { $0.id == id } }
        XCTAssertFalse(titles(first).contains(back))
        engine.taken[first] = 1
        pages.refresh()
        XCTAssertEqual([tab(first)?.isTaken, tab(second)?.isTaken], [true, false])
        XCTAssertEqual(said(), ["You have this page. Claude waits until you give it back."])
        engine.taken[first] = 2
        pages.refresh()
        XCTAssertEqual(said().count, 1, "nothing at each press")
        XCTAssertEqual([titles(first).contains(back), titles(second).contains(back)], [true, false])
        XCTAssertEqual(AgentWebPane.spoken("docs", tab(first)), "docs, You have this page")
        XCTAssertEqual(AgentWebPane.spoken("docs", tab(second)), "docs")
        var used: [Bool?] = []
        engine.during = { used += [tab(first)?.isUsed, tab(first).map { $0.running > 0 }] }
        try await send("web.click", ["block": .string(first)])
        XCTAssertEqual(used, [false, true])
        pages.select(second)
        XCTAssertEqual(tab(first)?.isTaken, true, "behind another one")

        pages.choose(try XCTUnwrap(tab(first).map(AgentWebTabItem.of)?.first { $0.title == back }), for: first)
        XCTAssertEqual(engine.backs, [nil], "whatever they did before")
        XCTAssertEqual(tab(first)?.isTaken, false)
        XCTAssertFalse(titles(first).contains(back))
        XCTAssertEqual(tabs()?.front, second)
        XCTAssertEqual(said().count, 1)

        engine.taken[first] = 3
        pages.refresh()
        XCTAssertEqual(said().count, 2, "taken again")
        engine.afterBack = { engine.taken[first] = 4 }
        pages.giveBack(first)
        XCTAssertEqual(tab(first)?.isTaken, true, "a press right after the button: the page is theirs")
    }

    /// The page closes, the session ends, the switch goes off.
    func testWhatEndsWhileThePersonHasAPage() async throws {
        _ = recorded()
        let m = window([base.paneTarget("api")]), key = base.paneKey("api")
        let first = try await open(), second = try await open(), engine = try XCTUnwrap(stub)
        XCTAssertFalse(pages.hasPersons(key))
        engine.taken = [first: 1, second: 1]
        XCTAssertTrue(pages.hasPersons(key), "at once: an agent may not delete the layout under it")
        pages.refresh()
        pages.close(first)
        pages.refresh()
        XCTAssertEqual(tabs()?.tabs.map(\.id), [second])
        XCTAssertEqual(tabs()?.tabs.last?.isTaken, true)
        try XCTUnwrap(m.store).sessions = [base.session("db", .idle)]
        pages.refresh()
        XCTAssertEqual(tabs()?.tabs.last?.isTaken, true, "still theirs")
        pages.giveBack(second)
        XCTAssertEqual(tabs()?.tabs.last?.isTaken, false)
        XCTAssertFalse(pages.hasPersons(key))
        engine.taken[second] = 2
        pages.refresh()
        pages.switched(on: false)
        pages.giveBack(second)
        XCTAssertTrue(pages.pages.isEmpty && pages.engine == nil)
        XCTAssertEqual(engine.backs.count, 1)
    }

    /// The page the person has outlives a namesake's command and the person's own address beside the namesake; both say why.
    func testAPageThePersonHasOutlivesANamesake() async throws {
        let said = recorded(), other = AgentSessionKey(dir: "/tmp/dch-other", name: "api")
        let m = window([web("api"), .session(dir: other.dir, name: other.name)]), store = try XCTUnwrap(m.store)
        store.sessions = [base.session("api", .idle)]
        let a = try await open(), b = try await open(), engine = try XCTUnwrap(stub)
        engine.taken[a] = 1
        store.sessions = [base.session("api", .idle, dir: other.dir)]
        var ran = 0
        engine.during = { ran += 1 }
        for command in ["web.list", "web.snapshot", "web.open"] {
            do {
                try await send(command, ["block": .string(a)])
                XCTFail("\(command) ran")
            } catch {
                XCTAssertEqual((error as? ControlError)?.code, "busy", command)
                XCTAssertTrue((error as? ControlError)?.message.contains("the person has the page of an earlier session") == true, "\(error)")
            }
        }
        XCTAssertEqual(ran, 0)
        XCTAssertEqual(tabs()?.tabs.map(\.id), [a])
        XCTAssertEqual(engine.closed, [b])

        XCTAssertTrue(pages.draft(for: other, in: m))
        pages.submit("https://docs.example.test", in: try XCTUnwrap(pages.drafts[other]?.id))
        let words = "You have the page of an earlier session with this name. Give it back to Claude or close it, then try again."
        XCTAssertEqual(pages.drafts[other]?.said, words)
        XCTAssertEqual(said().last, words)
        XCTAssertEqual(tabs()?.tabs.map(\.id), [a])

        pages.giveBack(a)
        try await send("web.list")
        XCTAssertEqual(ran, 1)
        XCTAssertTrue(tabs() == nil)
        XCTAssertEqual(engine.closed, [b, a])
    }

    private func taken(_ field: Bool, _ on: Bool = true, strict: Bool = false) -> AgentWebPages.Tab {
        var tab = AgentWebPages.Tab(id: "w-1", state: WebBlockState(address: "https://docs.example.test", title: "Docs", blockedHost: "tracker.example.test", isLoading: false,
                                                                    isCrashed: false, isStrict: strict), opensStrict: true)
        (tab.field, tab.sharing, tab.isTaken, tab.running) = (field ? UUID() : nil, field ? .shared : .agents, on, 1)
        return tab
    }

    /// At every width: the button, whole and with its name; the words go before it does; the line and the page under it stay.
    func testTheButtonIsThereAtEveryWidthAndThePageStays() {
        let off = AXTreeSupport.axOn()
        defer { off() }
        for (field, strict) in [(true, false), (true, true), (false, false)] {
            var worded: [CGFloat] = []
            let widths: [CGFloat] = [300, 340, 380, 460, 540, 640, 760, 900]
            for width in widths {
                let what = "\(width) \(field) \(strict)"
                var both: [[CGRect]] = []
                for on in [false, true] {
                    var frames: [String: CGRect] = [:]
                    AgentPaneArea.probe = { frames[$0] = $2 }
                    defer { AgentPaneArea.probe = nil }
                    let (win, host) = AXTreeSupport.hosted(VStack(spacing: 0) {
                        AgentWebLine(pages: pages, tab: taken(field, on, strict: strict), draft: nil, ended: false)
                        Color.clear.modifier(AgentPaneProbe(kind: "page"))
                    }.environment(\.agentPaneID, UUID()), CGSize(width: width, height: 200))
                    defer { win.contentView = nil }
                    let tree = AXTreeSupport.poll(host) { $0.contains { $0.named(AgentWebAsk.help) } }
                    let buttons = tree.filter { $0.named("Give Back to Claude") && $0.role == "AXButton" }
                    XCTAssertEqual(buttons.count, on ? 1 : 0, what)
                    XCTAssertEqual(tree.contains { $0.named(AgentWebPane.usingText) } && on, false, what)
                    both.append([frames["webLine"] ?? .null, frames["page"] ?? .null])
                    guard on else { continue }
                    let words = tree.contains { $0.named("You have this page") }
                    if words { worded.append(width) }
                    XCTAssertEqual(buttons.first?.help, AgentWebTabItem.backHelp, what)
                    let button = [frames["webGiveBack"], frames["webGiveBackIcon"]].compactMap { $0 }
                    XCTAssertTrue(button.contains { $0.minX >= 0 && $0.maxX <= width && $0.width >= 16 }, "\(what): \(button)")
                    if width == 900 { XCTAssertGreaterThan(frames["webGiveBack"]?.width ?? 0, 100, "its words") }
                    XCTAssertGreaterThanOrEqual(frames["webAddress"]?.width ?? 0, strict ? 136 : 160, what)
                }
                XCTAssertEqual(both.first, both.last, what)
                XCTAssertEqual(both.last?.first?.height, 24, what)
            }
            XCTAssertEqual(worded, widths.filter { $0 >= worded.first ?? 0 }, "no gap")
            XCTAssertTrue(worded.contains(540) && !worded.contains(300), "\(worded)")
        }
    }

    /// #3224: at every width the line keeps its height and the address its place; a wide one has all three sentences.
    func testTheLineWithANoticeAndAnActAtEveryWidth() {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let act = WebAct(.clicked, on: "Save"), did = "Claude clicked \u{201C}Save\u{201D}"
        XCTAssertEqual(AgentWebPane.text(of: act), did)
        for (notice, strict) in [(WebNotice.message, false), (.question, false), (.download, true), (.signIn, true)] {
            let words = AgentWebPane.text(of: notice)
            for width in [300, 340, 380, 460, 540, 640, 760, 900, 1500] as [CGFloat] {
                for on in [false, true] {
                    let what = "\(width) \(notice) taken \(on)"
                    var frames: [String: CGRect] = [:], tab = taken(false, on, strict: strict)
                    (tab.notice, tab.act) = (notice, act)
                    AgentPaneArea.probe = { frames[$0] = $2 }
                    defer { AgentPaneArea.probe = nil }
                    let (win, host) = AXTreeSupport.hosted(VStack(spacing: 0) {
                        AgentWebLine(pages: pages, tab: tab, draft: nil, ended: false)
                        Color.clear.modifier(AgentPaneProbe(kind: "page"))
                    }.environment(\.agentPaneID, UUID()), CGSize(width: width, height: 200))
                    defer { win.contentView = nil }
                    let tree = AXTreeSupport.poll(host) { $0.contains { $0.named(AgentWebAsk.help) } }
                    XCTAssertEqual(frames["webLine"]?.height, 24, what)
                    XCTAssertEqual(frames["webLine"]?.width, width, what)
                    XCTAssertGreaterThanOrEqual(frames["webAddress"]?.width ?? 0, strict ? 136 : 160, what)
                    if width >= 380 { XCTAssertTrue(tree.contains { $0.named(words) }, what) }
                    if on { XCTAssertFalse(tree.contains { $0.named(did) || $0.named(AgentWebPane.usingText) }, what) }
                    if width == 1500 { XCTAssertEqual([tree.contains { $0.named(did) }, tree.contains { $0.named(AgentWebPane.usingText) }], [!on, !on], what) }
                }
            }
        }
    }

    func testTheWordsOfAnAct() {
        let rows: [(WebAct.Verb, String, String)] = [(.clicked, "Claude clicked", "Claude clicked \u{201C}Save\u{201D}"), (.typed, "Claude typed", "Claude typed in \u{201C}Save\u{201D}"),
                                                     (.pressed, "Claude pressed a key", "Claude pressed a key"), (.set, "Claude set a field", "Claude set \u{201C}Save\u{201D}")]
        for (verb, plain, named) in rows {
            XCTAssertEqual(AgentWebPane.text(of: WebAct(verb, on: nil)), plain)
            XCTAssertEqual(AgentWebPane.text(of: WebAct(verb, on: "Save")), named)
        }
    }

    func testANoticeIsSpokenOnceAndAnActGoesWithItsCommand() async throws {
        let said = recorded()
        window([base.paneTarget("api")])
        let id = try await open(), engine = try XCTUnwrap(stub), act = WebAct(.clicked, on: "Save")
        func tab() -> AgentWebPages.Tab? { tabs()?.tabs.first { $0.id == id } }
        engine.notices[id] = .message
        for _ in 0..<20 { pages.refresh() }
        XCTAssertEqual(tab()?.notice, .message)
        XCTAssertEqual(said(), ["This page showed a message. It was closed."])
        engine.notices[id] = .download
        pages.refresh()
        XCTAssertEqual(said().last, "This page has a file to download. Prosper did not download it.")
        engine.notices[id] = nil
        pages.refresh()
        XCTAssertTrue(tab()?.notice == nil)
        XCTAssertEqual(said().count, 2)

        engine.acts[id] = act
        pages.refresh()
        XCTAssertTrue(tab()?.act == nil, "no command runs")
        var during: [WebAct?] = []
        engine.during = { [unowned self] in
            self.pages.refresh()
            during.append(tab()?.act)
        }
        try await send("web.click", ["block": .string(id)])
        XCTAssertEqual(during, [act])
        pages.refresh()
        XCTAssertTrue(tab()?.act == nil)
    }

    /// PROSPER_RENDER_DIR: a sheet per look: the line free and taken, wide and narrow, the pane with a taken page behind another one,
    /// and the ask bar.
    func testThePicturesOfATakenPage() async throws {
        _ = recorded()
        let was = (ThemeRuntime.palette, ThemeRuntime.increaseContrast)
        restore.append { (ThemeRuntime.palette, ThemeRuntime.increaseContrast) = was }
        let m = window([base.paneTarget("api")]), key = base.paneKey("api"), first = try await open(), second = try await open(), engine = try XCTUnwrap(stub)
        engine.taken[first] = 1
        pages.select(second)
        pages.refresh()
        let pane = try XCTUnwrap(m.layout.pane(showing: web("api"))), daylight = try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" })
        let pick = WebPick(kind: .selection, block: first, address: "https://docs.example.test/pricing", title: "Pricing", text: "Buy now for 9 EUR", link: nil, number: 1)
        for (look, palette, appearance, contrast) in [("dark", ThemePalette.default, NSAppearance.Name.darkAqua, false), ("dark-contrast", .default, .darkAqua, true),
                                                      ("light", ThemePalette.load(for: daylight), .aqua, false), ("light-contrast", ThemePalette.load(for: daylight), .aqua, true)] {
            (ThemeRuntime.palette, ThemeRuntime.increaseContrast) = (palette, contrast)
            var marks = 0
            AgentPaneArea.probe = { kind, _, _ in if kind == "webTakenMark" { marks += 1 } }
            defer { AgentPaneArea.probe = nil }
            let sheet = VStack(alignment: .leading, spacing: 12) {
                ForEach([CGFloat(900), 520, 300], id: \.self) { width in
                    ForEach([false, true], id: \.self) { on in
                        AgentWebLine(pages: self.pages, tab: self.taken(true, on), draft: nil, ended: false).frame(width: width).border(Neon.stroke)
                    }
                }
                AgentWebPane(pages: self.pages, model: m, pane: pane, session: key, title: "api", ended: false, focused: false, compact: true).frame(width: 520, height: 150).border(Neon.stroke)
                AgentWebAskBar(pages: self.pages, tab: self.taken(true), ask: AgentWebAsk(isOpen: true, pick: pick, hasWords: true)).frame(width: 520).border(Neon.stroke)
            }.padding(12).frame(width: 924, height: 640, alignment: .topLeading).background(Neon.sidebar).environment(\.agentPaneID, pane)
            let (win, host) = AXTreeSupport.hosted(sheet, CGSize(width: 924, height: 640))
            defer { win.contentView = nil }
            win.appearance = NSAppearance(named: appearance)
            base.settle(host)
            XCTAssertGreaterThan(marks, 0, "\(look): the mark of the page behind")
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            if let folder = AgentWindowD1Tests.renderDir {
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("taken-\(look).png"))
            }
        }
    }

    // MARK: - The Strict switch (#2850)

    /// The switch shows the next open, the lock the page on screen, and the line says when they differ.
    func testTheStrictSwitch() async throws {
        let site = try realServer(), url = site.url("/a")
        let l = base.paneLayout([web("api")]), d = base.layoutSuite()
        d.set(try PaneLayoutStore(layouts: [l], active: l.id, mru: [l.id]).encode(), forKey: "agentWindowLayouts")
        let (win, host) = base.focusWindow(window([], layouts: d))
        func tab(_ id: String) -> AgentWebPages.Tab? { tabs()?.tabs.first { $0.id == id } }
        func check(_ id: String, now: Bool, next: Bool, _ note: String?, line: UInt = #line) {
            XCTAssertEqual(tab(id)?.isStrict, now, line: line)
            XCTAssertEqual(tab(id)?.opensStrict, next, line: line)
            XCTAssertEqual(tab(id)?.strictNote, note, line: line)
            XCTAssertEqual(tab(id).flatMap { AgentWebPane.strict($0, pages) }?.wrappedValue, next, line: line)
        }
        let a = try await block(url)
        let there = await shows(host) { self.find(NSSwitch.self, in: host)?.state == .off }
        XCTAssertTrue(there, "no switch on the line")
        find(NSSwitch.self, in: host)?.performClick(nil)
        check(a, now: false, next: true, "strict from the next open")
        let on = await shows(host) { self.find(NSSwitch.self, in: host)?.state == .on }
        XCTAssertTrue(on)

        _ = try await block(url, ["block": .string(a)])
        check(a, now: true, next: true, nil)
        let b = try await block(url)
        check(b, now: true, next: true, nil)
        AgentWebPane.strict(try XCTUnwrap(tab(b)), pages)?.wrappedValue = false
        check(b, now: true, next: false, "normal from the next open")
        check(a, now: true, next: true, nil)
        let c = try await block(url)
        check(c, now: false, next: false, nil)
        _ = try await block(url, ["block": .string(b)])
        check(b, now: false, next: false, nil)
        XCTAssertTrue(AgentWebPane.strict(AgentWebPages.Tab(id: "w-1"), pages) == nil, "the engine has no such block yet")
        win.contentView = nil
    }

    // MARK: - Ended sessions (#2850)

    func testOnlyASessionThatSurelyEndedHasEnded() async throws {
        let m = window([base.paneTarget("api")]), store = try XCTUnwrap(m.store), key = base.paneKey("api")
        try await open()
        XCTAssertFalse(pages.hasEnded(session: "api"), "live")
        let other = base.session("api", .idle, dir: "/tmp/dch-other"), db = base.session("db", .idle)
        store.sessions = [base.session("api", .idle), other]
        XCTAssertFalse(pages.isLive(session: "api"))
        XCTAssertFalse(pages.hasEnded(session: "api"), "two of one name")
        store.sessions = [db]
        XCTAssertTrue(pages.hasEnded(session: "api"))
        XCTAssertFalse(pages.hasEnded(session: "api-qa"), "no page is its own")
        store.sessions = [db, other]
        XCTAssertTrue(pages.hasEnded(session: "api"), "a namesake in another folder is another session")
        store.actions[key] = AgentIsland.restartingText
        XCTAssertFalse(pages.hasEnded(session: "api"), "it restarts")
        store.actions[key] = nil
        store.actions[AgentSessionKey(dir: key.dir, name: "")] = AgentIsland.restartingText
        XCTAssertFalse(pages.hasEnded(session: "api"), "its folder restarts")
        store.actions = [:]
        pages.listedDirs = { ["/tmp/dch-other"] }
        XCTAssertFalse(pages.hasEnded(session: "api"), "its folder is not read any more")
        pages.listedDirs = { ["/tmp/dch-test"] }
        XCTAssertTrue(pages.hasEnded(session: "api"))
        ControlSessions.model = { nil }
        let unread = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        ControlSessions.islandStore = { unread }
        XCTAssertFalse(pages.hasEnded(session: "api"), "the list has not come")
        ControlSessions.islandStore = { nil }
        XCTAssertFalse(pages.hasEnded(session: "api"), "the island is off")
    }

    /// Twelve pages are open: the thirteenth takes the place of the ended session, and its tab and pane go.
    func testThePageOfAnEndedSessionGivesItsPlace() async throws {
        let url = try realServer().url("/a"), m = window([base.paneTarget("api"), base.paneTarget("api-qa")])
        _ = try await block(url, from: "api-qa")
        for _ in 0..<11 { _ = try await block(url) }
        try XCTUnwrap(m.store).sessions = [base.session("api", .idle)]
        XCTAssertTrue(names(m.layout).contains("api-qa*"))
        let new = try await block(url)
        XCTAssertTrue(tabs("api-qa") == nil)
        XCTAssertFalse(names(m.layout).contains("api-qa*"))
        XCTAssertEqual(tabs()?.tabs.count, 12)
        XCTAssertEqual(tabs()?.tabs.last?.id, new)
    }

    /// A new session of the same name in another folder: whatever it asks first, the old pages with their sign-ins are gone.
    func testANamesakeInAnotherFolderGetsNoPages() async throws {
        let url = try realServer().url("/a"), m = window([base.paneTarget("api"), base.paneTarget("db")]), store = try XCTUnwrap(m.store)
        for command in ["web.list", "web.snapshot", "web.open"] {
            store.sessions = [base.session("api", .idle), base.session("db", .idle)]
            let old = try await block(url), view = WebWeak(pages.engine?.view(for: old))
            store.sessions = [base.session("api", .idle, dir: "/tmp/dch-other"), base.session("db", .idle)]
            if command == "web.list" {
                let all = try await reply(command)
                XCTAssertEqual(all["blocks"], .array([]))
            } else {
                let said = await code { _ = try await self.reply(command, ["block": .string(old)].merging(command == "web.open" ? ["url": .string(url)] : [:]) { a, _ in a }) }
                XCTAssertEqual(said, "gone", command)
            }
            XCTAssertTrue(pages.pages.isEmpty, command)
            XCTAssertTrue(pages.engine?.view(for: old) == nil, command)
            XCTAssertEqual(names(m.layout), ["api", "db"], command)
            let gone = await until { view.object == nil }
            XCTAssertTrue(gone, command)
        }
    }

    /// The same session back in its folder has its pages; while nobody knows the sessions nothing ends.
    func testTheSameSessionBackKeepsItsPages() async throws {
        let url = try realServer().url("/a"), m = window([base.paneTarget("api"), base.paneTarget("db")]), store = try XCTUnwrap(m.store)
        let a = try await block(url), view = pages.engine?.view(for: a), was = (ControlSessions.model, ControlSessions.islandStore)
        func refused(_ why: String, line: UInt = #line) async {
            let said = await code { _ = try await self.reply("web.list") }
            XCTAssertEqual(said, "invalid", why, line: line)
            XCTAssertEqual(tabs()?.tabs.map(\.id), [a], why, line: line)
        }
        store.sessions = [base.session("db", .idle)]
        await refused("not listed")
        store.sessions = [base.session("api", .idle), base.session("api", .idle, dir: "/tmp/dch-other")]
        await refused("two of one name")
        let unread = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        ControlSessions.model = { nil }
        ControlSessions.islandStore = { unread }
        await refused("the list has not come")
        ControlSessions.islandStore = { nil }
        await refused("the island is off")
        (ControlSessions.model, ControlSessions.islandStore) = was
        store.sessions = [base.session("api", .idle), base.session("db", .idle)]
        guard case .array(let all)? = try await reply("web.list")["blocks"] else { return XCTFail("no list") }
        XCTAssertEqual(all.count, 1)
        XCTAssertTrue(view != nil && pages.engine?.view(for: a) === view, "the same page")
    }

    // MARK: - The end

    /// The switch goes off while a page loads.
    func testOffDuringAnOpenLeavesNothing() async throws {
        let url = try realServer().url("/never"), m = window([base.paneTarget("api")])
        let run = Task { await self.code { _ = try await self.reply("web.open", ["url": .string(url)]) } }
        let loads = await until { self.tabs()?.tabs.first.flatMap { self.pages.engine?.view(for: $0.id) } != nil }
        XCTAssertTrue(loads)
        let engine = WebWeak(pages.engine)
        on = false
        pages.switched(on: false)
        let said = await run.value
        XCTAssertEqual(said, "gone")
        XCTAssertTrue(pages.pages.isEmpty)
        XCTAssertEqual(names(m.layout), ["api"])
        XCTAssertTrue(pages.engine == nil)
        let gone = await until { engine.object == nil }
        XCTAssertTrue(gone)
        let after = await refusal { _ = try await self.reply("web.list") }
        XCTAssertEqual(after, AgentWebPages.off)
        XCTAssertTrue(pages.engine == nil, "nor does a later command make one")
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
