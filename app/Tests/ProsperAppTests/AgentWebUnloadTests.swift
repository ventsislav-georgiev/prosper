import AppKit
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// #2796: a page Claude opened that nobody needs any more is closed to save memory, and its tab stays with a way back. The clock is
/// the row's; no dch, no window on screen.
@MainActor final class AgentWebUnloadTests: WebBlockTestCase {
    private let base = AgentWindowD1Tests()
    private var pages: AgentWebPages! // made in setUp
    private var stub: StubEngine?
    private var shown: AgentWindowModel?
    private var restore: [@MainActor () -> Void] = []
    private var now = ContinuousClock.now
    /// How often a new list was asked for, and how it is answered.
    private var asked = 0, answer: @MainActor (@escaping @MainActor @Sendable () -> Void) -> Void = { _ in }
    private var said: [String] = []

    override func setUp() async throws {
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        let seen = AgentWebPageView.onScreen, announce = RecorderView.announce
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
            (AgentWebPageView.onScreen, RecorderView.announce) = (seen, announce)
        }]
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        (stub, shown, asked, said, now) = (nil, nil, 0, [], .now)
        answer = { done in DispatchQueue.main.async { MainActor.assumeIsolated { done() } } }
        RecorderView.announce = { [weak self] in self?.said.append($0) }
        pages = AgentWebPages()
        pages.isOn = { true }
        pages.listedDirs = { ["/tmp/dch-test"] }
        pages.makeEngine = { [unowned self] host in
            let engine = StubEngine(host)
            engine.whole = "https://docs.example.test/a?k=v"
            self.stub = engine
            return engine
        }
        pages.clock = { [weak self] in self?.now ?? .now }
        pages.nap = { [weak self] wait in
            guard let end = self?.now.advanced(by: wait) else { return }
            while let here = self?.now, here < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
        pages.freshList = { [weak self] done in
            self?.asked += 1
            self?.answer(done)
        }
        AgentWebPages.shared = pages
        ControlSessions.model = { [unowned self] in self.shown }
        ControlSessions.windowOpen = { [unowned self] in self.shown != nil }
        ControlSessions.islandStore = { [unowned self] in self.shown?.store }
    }

    override func tearDown() async throws {
        pages?.engine?.closeAll()
        shown?.close()
        restore.forEach { $0() }
        restore = []
        (shown, pages, stub) = (nil, nil, nil)
    }

    // MARK: - The rig

    private var key: AgentSessionKey { base.paneKey("api") }

    /// The sessions api and db, a pane each.
    @discardableResult private func window() -> AgentWindowModel {
        let m = base.windowModel(base.store(["api", "db"].map { base.session($0, .idle) }), layouts: base.layoutSuite())
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.adopt(base.paneLayout([base.paneTarget("api"), base.paneTarget("db")]))
        m.setVisible(true)
        shown = m
        pages.attach(m)
        return m
    }

    /// The new list: only these run.
    private func runs(_ names: String...) async {
        shown?.store?.sessions = names.map { base.session($0, .idle) }
        await turns()
    }

    private func turns() async {
        for _ in 0..<4 {
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
            await Task.yield()
        }
    }

    private func after(_ minutes: Int) async {
        now = now.advanced(by: .seconds(minutes * 60))
        try? await Task.sleep(for: .milliseconds(40))
        await turns()
    }

    private func reply(_ command: String, _ args: [String: ControlJSON] = [:], from: String = "api") async throws -> ControlJSON {
        var r = ControlRegistry.standard()
        r.from = from
        return try await XCTUnwrap(r.commands[command]?.runAsync)(r, args)
    }

    /// A page of Claude on the stub.
    private func open(_ from: String = "api") async throws -> String {
        guard case .string(let id) = try await reply("web.open", ["url": .string("https://docs.example.test/a")], from: from) else { return "w-none" }
        return id
    }

    private func tab(_ id: String) -> AgentWebPages.Tab? { pages.pages.values.lazy.compactMap { $0.tabs.first { $0.id == id } }.first }

    /// The engine itself over a test server.
    private func real() throws -> WebTestServer {
        let site = WebTestSite()
        site.page("/a", "<!doctype html><title>orders</title><p>x")
        let s = try server(site)
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(s.proxy), host: $0) }
        return s
    }

    private func block(_ url: String, from: String = "api", line: UInt = #line) async throws -> String {
        guard case .object(let r) = try await reply("web.open", ["url": .string(url)], from: from), case .string(let id)? = r["block"] else {
            XCTFail("no block", line: line)
            return "w-none"
        }
        XCTAssertEqual(r["state"], .string("loaded"), "\(r)", line: line)
        return id
    }

    private func listed(from: String = "api") async throws -> Int {
        guard case .object(let r) = try await reply("web.list", from: from), case .array(let all)? = r["blocks"] else { return -1 }
        return all.count
    }

    // MARK: - The way there and back

    /// #3519: not under the eyes of the person at their iPhone; the time begins when they have left.
    func testAPageThatIsLookedAtOnTheIPhoneIsNotUnloaded() async throws {
        let site = try real()
        window()
        pages.holder.clock = { [weak self] in self?.now ?? .now }
        let a = try await block(site.url("/a"))
        pages.holder.phone(a, looks: true)
        await runs("db")
        await after(31)
        XCTAssertEqual(tab(a)?.phase, .page)
        pages.holder.phone(a, looks: false)
        await after(1)
        pages.holder.look()
        await turns()   // the time begins here
        await after(29)
        XCTAssertEqual(tab(a)?.phase, .page, "29 minutes")
        await after(2)
        let unloaded = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(unloaded)
    }

    /// Its process ends, its tab stays, an agent finds it closed; only the press opens it again, and then the time begins anew.
    func testAnIdlePageIsUnloadedAndThePressOpensItAgain() async throws {
        let site = try real()
        window()
        let a = try await block(site.url("/a?k=secret1")), view = WebWeak(pages.engine?.view(for: a))
        let pid = autoreleasepool { pages.engine?.view(for: a)?.value(forKey: "_webProcessIdentifier") as? pid_t ?? 0 }
        XCTAssertGreaterThan(pid, 0)
        await runs("db")
        await after(29)
        XCTAssertEqual(tab(a)?.phase, .page)
        await after(1)
        let unloaded = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(unloaded)
        let gone = await until { view.object == nil && kill(pid, 0) == -1 }
        XCTAssertTrue(gone, "its view and its process")
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(pages.timer == nil, "nothing is due any more")
        XCTAssertEqual(tab(a)?.title, "orders")
        XCTAssertEqual(tab(a)?.address, site.url(""), "never the path")
        XCTAssertEqual(pages.pages[key]?.front, a)

        pages.select(a)
        await runs("api", "db")
        await after(31)
        XCTAssertEqual(site.saw("/a"), 1, "nothing opens by itself")

        let none = try await listed()
        XCTAssertEqual(none, 0)
        do {
            _ = try await reply("web.snapshot", ["block": .string(a)])
            XCTFail("a snapshot of an unloaded page")
        } catch {
            XCTAssertEqual((error as? ControlError)?.code, "gone")
            XCTAssertEqual((error as? ControlError)?.message, "your session has no such web block: web.list names those it has, web.open makes one")
        }
        let b = try await block(site.url("/a"))
        XCTAssertEqual(pages.pages[key]?.tabs.map(\.id), [a, b], "the session goes on beside it")

        await runs("db")
        pages.openAgain(a)
        XCTAssertEqual(tab(a)?.phase, .loading)
        let back = await until { self.tab(a)?.phase == .page && self.tab(a)?.moving == 0 }
        XCTAssertTrue(back, "the session need not run")
        XCTAssertEqual(site.requests.last { $0.path == "/a" }?.method, "GET")
        XCTAssertEqual(site.requests.last { $0.path == "/a" }?.target.hasSuffix("/a?k=secret1"), true, "the whole address")
        await turns()
        await after(29)
        XCTAssertEqual(tab(a)?.phase, .page)
        await after(1)
        let again = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(again)
    }

    /// Its place among the twelve is free, and the way back needs one.
    func testItsPlaceIsFree() async throws {
        let site = try real(), url = site.url("/a")
        window()
        let a = try await block(url)
        await runs("db")
        await after(30)
        let unloaded = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(unloaded)
        var last = ""
        for _ in 0..<12 { last = try await block(url, from: "db") }
        XCTAssertEqual(tab(a)?.phase, .unloaded, "none of them took its tab")
        pages.openAgain(a)
        let refused = await until { self.tab(a)?.said != nil }
        XCTAssertTrue(refused)
        XCTAssertEqual(tab(a)?.said, "12 web pages are open, the most at once: close one first.")
        XCTAssertEqual(tab(a)?.phase, .unloaded)
        pages.close(last)
        pages.openAgain(a)
        let back = await until { self.tab(a)?.phase == .page }
        XCTAssertTrue(back)
        XCTAssertTrue(tab(a)?.said == nil)
    }

    /// It did not load: unloaded again, with the reason. A second press at once opens nothing twice; nor does one on a tab that closes.
    func testThePressThatFails() async throws {
        window()
        let a = try await open(), engine = try XCTUnwrap(stub)
        await runs("db")
        await after(30)
        let unloaded = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(unloaded)
        engine.answers = [.failed(a, reason: "timed out")]
        pages.openAgain(a)
        pages.openAgain(a)
        let failed = await until { self.tab(a)?.said != nil }
        XCTAssertTrue(failed)
        XCTAssertEqual(tab(a)?.sentence, "The page did not load (timed out).")
        XCTAssertEqual(said, ["The page did not load (timed out)."])
        XCTAssertEqual(tab(a)?.phase, .unloaded)
        XCTAssertEqual(engine.opens, ["\(a) api https://docs.example.test/a?k=v false"])
        pages.openAgain(a)
        pages.close(a)
        await turns()
        XCTAssertEqual(engine.opens.count, 1, "closed in the same moment")
        XCTAssertTrue(pages.pages.isEmpty)
    }

    // MARK: - What is never unloaded

    func testEachNever() async throws {
        let m = window(), store = try XCTUnwrap(m.store), a = try await open(), engine = try XCTUnwrap(stub)
        let live = [base.session("api", .idle), base.session("db", .idle)], left = [base.session("db", .idle)], dirs = pages.listedDirs
        let unread = AgentIslandStore(geometry: AgentWindowD1Tests.geometry)
        let cases: [(String, () -> Void, () -> Void)] = [
            ("it runs", { store.sessions = live }, { store.sessions = left }),
            ("it restarts", { store.actions[self.key] = AgentIsland.restartingText }, { store.actions = [:] }),
            ("its folder is not read", { self.pages.listedDirs = { [] } }, { self.pages.listedDirs = dirs }),
            ("the list has not come", { ControlSessions.model = { nil }; ControlSessions.islandStore = { unread } },
             { ControlSessions.model = { [unowned self] in self.shown }; ControlSessions.islandStore = { [unowned self] in self.shown?.store } }),
            ("the island is off", { ControlSessions.model = { nil }; ControlSessions.islandStore = { nil } },
             { ControlSessions.model = { [unowned self] in self.shown }; ControlSessions.islandStore = { [unowned self] in self.shown?.store } }),
            ("the person has it", { engine.taken[a] = 1 }, { engine.taken = [:] }),
            ("the person had it", { engine.had = [a] }, { engine.had = [] }),
            ("it crashed", { engine.states[a] = StubEngine.state(crashed: true) }, { engine.states[a] = StubEngine.state() }),
            ("words for Claude", { self.pages.asks[a] = AgentWebAsk() }, { self.pages.asks = [:] }),
        ]
        store.sessions = left
        for (why, begin, end) in cases {
            begin()
            pages.looksSoon()
            await turns()
            XCTAssertTrue(pages.timer == nil, "\(why): no timer")
            await after(40)
            XCTAssertEqual(engine.closed, [], why)
            end()
        }
        pages.looksSoon()
        await turns()
        await after(30)
        let closed = await until { engine.closed == [a] }
        XCTAssertTrue(closed, "control")
    }

    /// Shared or not; the page of Claude beside them goes.
    func testThePersonsOwnPagesStay() async throws {
        let site = try real(), m = window(), a = try await block(site.url("/a"))
        var mine: [String] = []
        for _ in 0..<2 {
            XCTAssertTrue(pages.draft(for: key, in: m))
            let field = try XCTUnwrap(pages.drafts[key]?.id)
            pages.submit(site.url("/a"), in: field)
            let there = await until { self.pages.pages[self.key]?.tabs.contains { $0.field == field && $0.phase == .page && $0.moving == 0 } == true }
            XCTAssertTrue(there)
            mine += pages.pages[key]?.tabs.filter { $0.field == field }.map(\.id) ?? []
        }
        pages.share(true, for: try XCTUnwrap(mine.first))
        await runs("db")
        await after(30)
        let unloaded = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(unloaded)
        await after(40)
        XCTAssertEqual(mine.map { tab($0)?.phase }, [.page, .page])
        XCTAssertTrue(pages.timer == nil)
    }

    // MARK: - The time

    /// Each in minute 29.
    func testEachBreakStartsTheTimeAnew() async throws {
        let m = window(), store = try XCTUnwrap(m.store), a = try await open(), engine = try XCTUnwrap(stub)
        let host = AgentWebPageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        var seen = false
        AgentWebPageView.onScreen = { _ in seen }
        host.moved = { [weak self] in self?.pages?.looksSoon() }
        host.show([(a, try XCTUnwrap(engine.view(for: a)))], front: a)
        let win = hiddenWindow(host)
        func look(_ on: Bool) async {
            seen = on
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
            await turns()
        }
        let breaks: [(String, @MainActor () async throws -> Void)] = [
            ("the session runs again", { await self.runs("api", "db"); await self.runs("db") }),
            ("the page is looked at", { await look(true); await look(false) }),
            ("a command", { _ = try await self.reply("web.snapshot", ["block": .string(a)]) }),
            ("a restart that failed", { store.actions[self.key] = AgentIsland.restartingText; await self.turns(); store.actions = [:] }),
            ("another list", { self.shown?.bind(self.base.store([self.base.session("db", .idle)])) }),
        ]
        await runs("db")
        for (why, happens) in breaks {
            await after(29)
            XCTAssertEqual(engine.closed, [], "before: \(why)")
            try await happens()
            pages.looksSoon()
            await turns()
        }
        await after(29)
        XCTAssertEqual(engine.closed, [], "the last one")
        await after(1)
        let closed = await until { engine.closed == [a] }
        XCTAssertTrue(closed)
    }

    func testTwoPagesDueAtDifferentTimes() async throws {
        window()
        let a = try await open(), b = try await open("db"), engine = try XCTUnwrap(stub)
        await runs("db")
        await after(10)
        await runs()
        await after(20)
        let first = await until { engine.closed == [a] }
        XCTAssertTrue(first, "\(engine.closed)")
        XCTAssertTrue(pages.timer != nil)
        await after(9)
        XCTAssertEqual(engine.closed, [a])
        await after(1)
        let both = await until { engine.closed == [a, b] }
        XCTAssertTrue(both)
        await turns()
        XCTAssertTrue(pages.timer == nil)
    }

    /// The Mac slept through the end of the time: the list from before says nothing. No new one: the page stays, and a minute later the timer asks again.
    func testOnlyANewListClosesAPage() async throws {
        let m = window(), store = try XCTUnwrap(m.store), a = try await open(), engine = try XCTUnwrap(stub), ends = answer
        let live = [base.session("api", .idle), base.session("db", .idle)]
        await runs("db")
        answer = { done in store.sessions = live; ends(done) }
        await after(600)
        let once = await until { self.asked == 1 }
        XCTAssertTrue(once)
        await turns()
        XCTAssertEqual(engine.closed, [], "it runs again")
        await runs("db")
        answer = { _ in }
        await after(30)
        let twice = await until { self.asked == 2 }
        XCTAssertTrue(twice)
        await turns()
        XCTAssertEqual(engine.closed, [], "no list")
        answer = ends
        await after(1)
        let closed = await until { engine.closed == [a] }
        XCTAssertTrue(closed)
    }

    /// Whatever happens meanwhile, one question a minute, and one that nobody else has to begin.
    func testAListThatNeverComesIsAskedForOnceAMinute() async throws {
        let m = window(), store = try XCTUnwrap(m.store), a = try await open(), engine = try XCTUnwrap(stub)
        var late: [@MainActor @Sendable () -> Void] = []
        await runs("db")
        answer = { late.append($0) }
        await after(30)
        let first = await until { self.asked == 1 }
        XCTAssertTrue(first)
        for i in 1...100 {
            now = now.advanced(by: .seconds(6))
            if i % 2 == 0 { store.sessions = [base.session("db", i % 4 == 0 ? .idle : .working)] } else { pages.looksSoon() }
            await turns()
            XCTAssertLessThanOrEqual(asked, 1 + i / 10, "trigger \(i)")
        }
        let ten = await until { self.asked == 11 }
        XCTAssertTrue(ten, "\(asked)")
        for more in 12...13 {
            await after(1)
            let alone = await until { self.asked == more }
            XCTAssertTrue(alone, "no trigger: \(asked)")
        }
        late.dropLast().forEach { $0() }
        await turns()
        XCTAssertEqual(engine.closed, [], "answers to old questions")
        now = now.advanced(by: .seconds(59))
        late.last?()
        await turns()
        XCTAssertEqual(engine.closed, [a])
        XCTAssertEqual(asked, 13)
        XCTAssertTrue(pages.timer == nil)
    }

    // MARK: - Namesakes and ends

    /// A live session of the same name in another folder keeps nothing here; its first command ends the unloaded tab, as any page of the old one.
    func testANamesakeInAnotherFolder() async throws {
        let m = window(), a = try await open(), engine = try XCTUnwrap(stub)
        try XCTUnwrap(m.store).sessions = [base.session("api", .idle, dir: "/tmp/dch-other")]
        await turns()
        await after(30)
        let closed = await until { engine.closed == [a] }
        XCTAssertTrue(closed)
        XCTAssertEqual(tab(a)?.phase, .unloaded)
        _ = try await reply("web.list")
        XCTAssertTrue(pages.pages.isEmpty)
    }

    /// The pane, and the pages themselves, go while a timer runs.
    func testNothingIsLeftOfATimer() async throws {
        let m = window()
        _ = try await open()
        await runs("db")
        let first = try XCTUnwrap(pages.timer)
        XCTAssertTrue(m.closeWebPane(of: key))
        await turns()
        XCTAssertTrue(first.isCancelled && pages.timer == nil, "the pane")

        await runs("api", "db")
        _ = try await open()
        await runs("db")
        let second = try XCTUnwrap(pages.timer), old = WebWeak(pages)
        m.webPaneGone = nil
        pages = AgentWebPages()
        AgentWebPages.shared = pages
        let gone = await until { old.object == nil }
        XCTAssertTrue(gone)
        XCTAssertTrue(second.isCancelled)
    }

    /// The switch goes off while the page loads again.
    func testTheSwitchGoesOffDuringOpenAgain() async throws {
        let site = WebTestSite()
        site.page("/a", "<!doctype html><title>orders</title><p>x")
        let s = try server(site)
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(s.proxy), host: $0) }
        let m = window(), a = try await block(s.url("/a"))
        await runs("db")
        await after(30)
        let unloaded = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(unloaded)
        site.redirect("/a", to: s.url("/never"))
        pages.openAgain(a)
        let loads = await until { s.saw("/never") == 1 }
        XCTAssertTrue(loads)
        XCTAssertEqual(tab(a)?.phase, .loading)
        let view = WebWeak(pages.engine?.view(for: a)), engine = WebWeak(pages.engine)
        XCTAssertTrue(view.object != nil && engine.object != nil)
        pages.isOn = { false }
        pages.switched(on: false)
        let gone = await until { view.object == nil && engine.object == nil }
        XCTAssertTrue(gone, "view \(view.object == nil), engine \(engine.object == nil)")
        await turns()
        XCTAssertTrue(pages.pages.isEmpty && pages.engine == nil && pages.timer == nil)
        XCTAssertTrue(m.layout.pane(showing: .web(dir: "/tmp/dch-test", name: "api")) == nil)
        XCTAssertEqual(said, [], "nothing to say of a page that is closed")
    }

    // MARK: - What is drawn

    /// The person sees a page only in front of a pane that is drawn, in a window that is there.
    func testWhatCountsAsSeen() {
        final class Shelved: NSWindow {
            var isDown = false
            override var isMiniaturized: Bool { isDown }
        }
        let host = AgentWebPageView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)), front = NSView(), behind = NSView(), outer = NSView(frame: host.frame)
        var told = 0
        host.moved = { told += 1 }
        outer.addSubview(host)
        let win = Shelved(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        win.contentView = outer
        host.show([("a", front), ("b", behind)], front: "a")
        XCTAssertFalse(AgentWebPageView.isSeen(front), "a window that is not on screen, by macOS")
        AgentWebPageView.onScreen = { _ in true }
        XCTAssertTrue(AgentWebPageView.isSeen(front))
        XCTAssertFalse(AgentWebPageView.isSeen(behind) || AgentWebPageView.isSeen(nil) || AgentWebPageView.isSeen(NSView()))
        told = 0
        outer.isHidden = true
        XCTAssertFalse(AgentWebPageView.isSeen(front), "something around it is hidden")
        XCTAssertEqual(told, 1)
        outer.isHidden = false
        XCTAssertTrue(AgentWebPageView.isSeen(front))
        XCTAssertEqual(told, 2)
        win.isDown = true
        XCTAssertFalse(AgentWebPageView.isSeen(front), "miniaturised")
        win.isDown = false
        host.show([("a", front), ("b", behind)], front: nil)
        XCTAssertFalse(AgentWebPageView.isSeen(front), "the pane is kept, not drawn")
        host.show([("a", front), ("b", behind)], front: "a")
        XCTAssertTrue(AgentWebPageView.isSeen(front))
        host.end()
        XCTAssertFalse(AgentWebPageView.isSeen(front), "the pane went")
    }

    private func press(_ name: String, in e: Any, depth: Int = 0) -> Bool {
        guard depth < 60, let o = e as? NSObject else { return false }
        let press = NSSelectorFromString("accessibilityPerformPress")
        if ["accessibilityLabel", "accessibilityTitle"].contains(where: { o.responds(to: Selector($0)) && (o.value(forKey: $0) as? String) == name }), o.responds(to: press) {
            if let p = o as? NSAccessibilityProtocol { return p.accessibilityPerformPress() }
            _ = o.perform(press)
            return true
        }
        return (o.value(forKey: "accessibilityChildren") as? [Any] ?? []).contains { self.press(name, in: $0, depth: depth + 1) }
    }

    // MARK: - Reload on the card (#3223)

    /// The buttons of the card of a page Claude opened that crashed or did not load.
    func testTheCardOfAPageOfClaudeThatIsGoneHasReload() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let m = window(), a = try await open(), engine = try XCTUnwrap(stub)
        let pane = try XCTUnwrap(m.layout.pane(showing: .web(dir: "/tmp/dch-test", name: "api")))
        var last: NSWindow?
        for (i, (isCrash, width, still)) in [(true, CGFloat(560), false), (false, 560, true), (true, 300, true), (false, 300, false)].enumerated() {
            let what = "crashed \(isCrash), \(width) \(still)"
            engine.states[a] = isCrash ? StubEngine.state(crashed: true) : nil
            pages.refresh()
            XCTAssertEqual(tab(a)?.phase, isCrash ? .crashed : .failed, what)
            let (win, host) = AXTreeSupport.hosted(
                AgentWebPane(pages: pages, model: m, pane: pane, session: key, title: "api", ended: false, focused: false, compact: true)
                    .environment(\.agentPaneID, pane).environment(\._accessibilityReduceMotion, still), CGSize(width: width, height: 300))
            let tree = AXTreeSupport.poll(host) { $0.contains { $0.named("Reload") } }
            XCTAssertTrue(tree.contains { $0.named(isCrash ? "The page crashed" : "The page did not load") }, what)
            XCTAssertFalse(tree.contains { $0.named("Open Again") }, what)
            let buttons = ["Reload", "Close Page"].map { name in tree.first { $0.named(name) && $0.role == "AXButton" } }
            for button in buttons {
                XCTAssertTrue(button.map { $0.frame.minX >= win.frame.minX && $0.frame.maxX <= win.frame.maxX && $0.frame.width > 40 } == true, "\(what): \(String(describing: button))")
            }
            XCTAssertLessThan(buttons.first??.frame.maxX ?? .infinity, buttons.last??.frame.minX ?? 0, "\(what): Reload is first")
            XCTAssertTrue(press("Reload", in: host), what)
            let back = await until { self.tab(a)?.phase == .page && self.tab(a)?.moving == 0 }
            XCTAssertTrue(back, what)
            XCTAssertEqual(engine.reloads, Array(repeating: a, count: i + 1), what)
            XCTAssertEqual([tab(a)?.isTaken, tab(a)?.isUsed], [false, false], "\(what): it stays Claude's")
            last?.contentView = nil
            last = win
        }
        last?.contentView = nil
        XCTAssertEqual(engine.opens, [])
    }

    /// It did not load again: said over the card and read out once, until a page is there or the next try.
    func testAReloadOfClaudesPageThatFailsSaysSo() async throws {
        window()
        let a = try await open(), engine = try XCTUnwrap(stub)
        engine.states[a] = nil
        pages.refresh()
        engine.reloadAnswers = [.failed(a, reason: "timed out"), .refused("the page is closed")]
        pages.reload(a)
        XCTAssertEqual(tab(a)?.phase, .loading)
        let line = "https://docs.example.test did not load (timed out). Reload tries the address again."
        var told = await until { self.tab(a)?.said == line }
        XCTAssertTrue(told, "\(String(describing: tab(a)))")
        XCTAssertEqual(tab(a)?.phase, .failed)
        pages.refresh()
        XCTAssertEqual(tab(a)?.sentence, line, "it stays")
        pages.reload(a)
        XCTAssertTrue(tab(a)?.said == nil, "the next try")
        told = await until { self.tab(a)?.said == "The page is closed." }
        XCTAssertTrue(told)
        XCTAssertEqual(said, [line, "The page is closed."])
        engine.states[a] = StubEngine.state()   // Claude opened it again
        pages.refresh()
        XCTAssertTrue(tab(a)?.said == nil)
        // Closed while it reloads.
        engine.states[a] = nil
        pages.refresh()
        engine.reloadAnswers = [.failed(a, reason: "the block was closed")]
        pages.reload(a)
        pages.close(a)
        await turns()
        XCTAssertTrue(tab(a) == nil)
        XCTAssertEqual(said.count, 2, "nothing to tell")
    }

    /// The engine itself. A web.wait that ran ends with the crash and is not started again; the page is not the person's after it.
    func testAReloadOfAPageOfClaudeStartsNoCommandAgain() async throws {
        let s = try real()
        window()
        let id = try await block(s.url("/a")), view = try XCTUnwrap(pages.engine?.view(for: id) as? WebBlockView)
        let wait = Task { try await self.reply("web.wait", ["block": .string(id), "text": .string("never there"), "timeout": .number(15)]) }
        let runs = await until { self.tab(id)?.running == 1 }
        XCTAssertTrue(runs)
        view.guardian.webViewWebContentProcessDidTerminate(view)
        var ended = "answered"
        do { _ = try await wait.value } catch { ended = (error as? ControlError)?.code ?? "\(error)" }
        XCTAssertEqual(ended, "gone")
        pages.refresh()
        XCTAssertEqual(tab(id)?.phase, .crashed)
        XCTAssertEqual(s.saw("/a"), 1)
        pages.reload(id)
        let back = await until { self.pages.refresh(); return self.tab(id)?.phase == .page && self.tab(id)?.moving == 0 }
        XCTAssertTrue(back, "\(String(describing: tab(id)))")
        XCTAssertEqual(s.saw("/a"), 2)
        XCTAssertEqual(tab(id)?.running, 0, "no command runs")
        XCTAssertTrue(pages.engine?.taking(of: id) == nil)
        XCTAssertEqual(tab(id)?.isTaken, false)
        guard case .object(let seen) = try await reply("web.snapshot", ["block": .string(id)]) else { return XCTFail("no snapshot") }
        XCTAssertEqual(seen["title"], .string("orders"), "Claude goes on at once: \(seen)")
    }

    /// Claude's web.open that runs on a crashed page as the person reloads: it answers `gone`, once, and the person's load goes on.
    func testAReloadEndsTheOpenOfClaudeThatRuns() async throws {
        let s = try real()
        window()
        let id = try await block(s.url("/a")), view = try XCTUnwrap(pages.engine?.view(for: id) as? WebBlockView)
        view.guardian.webViewWebContentProcessDidTerminate(view)   // the card's case: no page is on screen
        let open = Task { try await self.reply("web.open", ["block": .string(id), "url": .string(s.url("/never"))]) }
        let asked = await until { s.saw("/never") == 1 }
        XCTAssertTrue(asked)
        pages.reload(id)
        var ended = "answered"
        do { _ = try await open.value } catch { ended = (error as? ControlError)?.code ?? "\(error)" }
        XCTAssertEqual(ended, "gone")
        XCTAssertEqual(tab(id)?.running, 0)
        XCTAssertTrue(pages.engine?.taking(of: id) == nil)
        pages.close(id)
    }

    /// The page in front of a pane on screen stays, the one behind goes and says so, the switch to it opens nothing, the button does.
    /// Once the pane is off screen the front one's time begins.
    func testTheUnloadedTab() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        AgentWebPageView.onScreen = { _ in true }
        let m = window(), a = try await open(), b = try await open(), engine = try XCTUnwrap(stub)
        let pane = try XCTUnwrap(m.layout.pane(showing: .web(dir: "/tmp/dch-test", name: "api")))
        var last: NSWindow?
        for (i, (width, still)) in [(CGFloat(560), false), (560, true), (300, false), (300, true)].enumerated() {
            let what = "\(width) \(still)"
            var marks = 0
            AgentPaneArea.probe = { kind, _, _ in if kind == "webUnloadedMark" { marks += 1 } }
            defer { AgentPaneArea.probe = nil }
            let (win, host) = AXTreeSupport.hosted(
                AgentWebPane(pages: pages, model: m, pane: pane, session: key, title: "api", ended: true, focused: false, compact: true)
                    .environment(\.agentPaneID, pane).environment(\._accessibilityReduceMotion, still), CGSize(width: width, height: 300))
            let there = await until { host.layoutSubtreeIfNeeded(); return AgentWebPageView.isSeen(engine.view(for: a)) }
            XCTAssertTrue(there, what)
            await runs("db")
            await after(30)
            let unloaded = await until { self.tab(b)?.phase == .unloaded }
            XCTAssertTrue(unloaded, what)
            await after(40)
            XCTAssertEqual(tab(a)?.phase, .page, "\(what): on screen")
            _ = AXTreeSupport.poll(host) { _ in marks > 0 }
            XCTAssertGreaterThan(marks, 0, what)
            XCTAssertEqual(AgentWebPane.spoken("docs", tab(b)), "docs, Unloaded to save memory")

            pages.select(b)
            let tree = AXTreeSupport.poll(host) { $0.contains { $0.named("Open Again") } }
            XCTAssertTrue(tree.contains { $0.named("Unloaded to save memory") }, what)
            XCTAssertFalse(tree.contains { $0.named("Reload") }, "\(what): it has Open Again (#3223)")
            for name in ["Open Again", "Close Page"] {
                let button = tree.first { $0.named(name) && $0.role == "AXButton" }
                XCTAssertTrue(button.map { $0.frame.minX >= win.frame.minX && $0.frame.maxX <= win.frame.maxX && $0.frame.width > 40 } == true, "\(what) \(name): \(String(describing: button))")
            }
            XCTAssertEqual(engine.opens.count, i, "\(what): not by the switch")
            XCTAssertTrue(press("Open Again", in: host), what)
            let back = await until { self.tab(b)?.phase == .page }
            XCTAssertTrue(back, what)
            XCTAssertEqual(engine.opens.count, i + 1, what)
            pages.select(a)
            await runs("api", "db")
            last?.contentView = nil
            last = win
        }
        await runs("db")
        engine.taken[b] = 1
        await turns()
        let before = engine.closed.count
        last?.contentView = nil
        await turns()
        await after(30)
        let gone = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(gone, "its pane left the window")
        XCTAssertEqual(engine.closed.count, before + 1)
    }

    /// Only the view tells of a window that is covered; a pane that goes is seen in other ways too.
    func testAPageInACoveredWindow() async throws {
        var covered = false
        AgentWebPageView.onScreen = { _ in !covered }
        let m = window(), a = try await open(), engine = try XCTUnwrap(stub)
        let pane = try XCTUnwrap(m.layout.pane(showing: .web(dir: "/tmp/dch-test", name: "api")))
        let (win, host) = AXTreeSupport.hosted(
            AgentWebPane(pages: pages, model: m, pane: pane, session: key, title: "api", ended: true, focused: false, compact: true)
                .environment(\.agentPaneID, pane), CGSize(width: 560, height: 300))
        defer { win.contentView = nil }
        let there = await until { host.layoutSubtreeIfNeeded(); return AgentWebPageView.isSeen(engine.view(for: a)) }
        XCTAssertTrue(there)
        await runs("db")
        await after(30)
        XCTAssertEqual(tab(a)?.phase, .page, "on screen")
        covered = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
        await turns()
        await after(29)
        XCTAssertEqual(tab(a)?.phase, .page, "29 minutes")
        await after(1)
        let gone = await until { self.tab(a)?.phase == .unloaded }
        XCTAssertTrue(gone, "30 minutes")
    }
}
