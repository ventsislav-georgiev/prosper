import AppKit
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// #3352: a session goes on with its page while the person does not see it. The real window view and the real engine over a test
/// server; the row says what is on screen and what time it is, and no window is ordered in.
@MainActor final class AgentWebHolderTests: WebBlockTestCase {
    private let base = AgentWindowD1Tests()
    private var pages: AgentWebPages! // made in setUp
    private var shown: AgentWindowModel?
    private var restore: [@MainActor () -> Void] = []
    private var windows: [NSWindow] = []
    private var isSeen = true, isOpen = true, later = Duration.zero

    override func setUp() async throws {
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        let seen = AgentWebPageView.onScreen
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
            AgentWebPageView.onScreen = seen
        }]
        _ = ThemeStore.shared
        AgentPaneLayout.splitsEnabled = true
        ThemeRuntime.scale = 1
        (shown, isSeen, isOpen, later) = (nil, true, true, .zero)
        AgentWebPageView.onScreen = { [unowned self] _ in self.isSeen }
        pages = AgentWebPages()
        pages.isOn = { true }
        pages.listedDirs = { ["/tmp/dch-test"] }
        pages.holder.isOn = true
        // Only the row moves the time on, so a Mac that stalls moves no page.
        let start = ContinuousClock.now
        pages.holder.clock = { [weak self] in start + (self?.later ?? .zero) }
        pages.holder.nap = { [weak self] wait in
            guard let end = self.map({ $0.later + wait }) else { return }
            while let now = self?.later, now < end, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
        }
        AgentWebPages.shared = pages
        ControlSessions.model = { [unowned self] in self.shown }
        ControlSessions.windowOpen = { [unowned self] in self.shown != nil && self.isOpen }
        ControlSessions.islandStore = { [unowned self] in self.shown?.store }
    }

    override func tearDown() async throws {
        pages?.engine?.closeAll()
        windows.forEach { $0.contentView = nil }
        shown?.close()
        restore.forEach { $0() }
        (restore, windows, shown, pages) = ([], [], nil, nil)
    }

    // MARK: - The rig

    private struct Rig {
        let m: AgentWindowModel, win: AgentsNSWindow, host: NSView, server: WebTestServer, api: UUID, web: UUID
    }

    private static let page = """
    <!doctype html><meta charset=utf-8><title>form</title><style>body{margin:0}</style><button id=b style="width:200px;height:40px" onclick="CLICKS++">Greet</button>
    <input id=i aria-label=Name style="width:200px;height:30px"><div style="height:3000px"></div><script>var CLICKS=0</script>
    """
    private var key: AgentSessionKey { base.paneKey("api") }
    private static let webTarget = PaneTarget.web(dir: "/tmp/dch-test", name: "api")

    private func rig(_ targets: [PaneTarget]? = nil, line: UInt = #line) throws -> Rig {
        let site = WebTestSite(), s = try server(site)
        site.page("/a", Self.page)
        site.page("/b", "<!doctype html><title>other</title><p>b")
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(s.proxy), host: $0) }
        let m = base.windowModel(base.store(["api", "db"].map { base.session($0, .idle) }), layouts: base.layoutSuite())
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.adopt(base.paneLayout(targets ?? [base.paneTarget("api"), Self.webTarget]))
        m.setVisible(true)
        shown = m
        pages.attach(m)
        let (win, host) = base.focusWindow(m)
        win.raise = { _ in }
        windows.append(win)
        return Rig(m: m, win: win, host: host, server: s, api: try XCTUnwrap(m.layout.pane(showing: base.paneTarget("api")), line: line),
                   web: m.layout.pane(showing: Self.webTarget) ?? UUID())
    }

    private func reply(_ command: String, _ args: [String: ControlJSON] = [:], from: String = "api") async throws -> [String: ControlJSON] {
        var r = ControlRegistry.standard()
        r.from = from
        guard case .object(let o) = try await XCTUnwrap(r.commands[command]?.runAsync)(r, args) else { return [:] }
        return o
    }

    private func code(_ body: @MainActor () async throws -> Void) async -> String {
        do { try await body(); return "no refusal" } catch { return (error as? ControlError)?.code ?? "\(error)" }
    }

    /// A page of the session on the real engine. No monitor is installed and the person's mouse is not read.
    private func open(_ r: Rig, _ path: String = "/a", from: String = "api", line: UInt = #line) async throws -> (id: String, view: WebBlockView) {
        let answer = try await reply("web.open", ["url": .string(r.server.url(path))], from: from)
        guard case .string(let id)? = answer["block"] else { XCTFail("\(answer)", line: line); throw CocoaError(.featureUnsupported) }
        let view = try XCTUnwrap(pages.engine?.view(for: id) as? WebBlockView, line: line)
        view.input.guards.add = { _ in NSObject() }
        view.input.guards.remove = { _ in }
        view.input.buttons = { 0 }
        view.input.now = { ContinuousClock.now + .seconds(60) }
        return (id, view)
    }

    private func shows(_ r: Rig, _ limit: Duration = .seconds(10), _ met: @MainActor () -> Bool) async -> Bool {
        await until(limit) { r.host.layoutSubtreeIfNeeded(); return met() }
    }

    private func isInPane(_ view: WebBlockView) -> Bool { view.superview is AgentWebPageView && !view.isHidden }

    private func zoom(_ r: Rig) { AgentWindowControls.runPane(.action(.zoom), pane: r.api, in: r.m) }

    /// The page is in its pane, then the session's own pane is zoomed.
    private func zoomedAway(_ r: Rig, _ view: WebBlockView, line: UInt = #line) async {
        let there = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(there, "not in its pane", line: line)
        zoom(r)
        XCTAssertEqual(r.m.layout.zoomed, r.api, line: line)
        let went = await shows(r) { view.isHeld }
        XCTAssertTrue(went, "not in the holder", line: line)
    }

    private func occlusionChanges(_ r: Rig) { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.win) }

    private func ref(_ label: String, _ id: String, from: String = "api", line: UInt = #line) async throws -> ControlJSON {
        let seen = try await reply("web.snapshot", ["block": .string(id)], from: from)
        guard case .array(let nodes)? = seen["nodes"] else { throw CocoaError(.featureUnsupported) }
        for case .object(let n) in nodes where n["label"] == .string(label) { if let ref = n["ref"] { return ref } }
        XCTFail("no \(label) in \(nodes)", line: line)
        throw CocoaError(.featureUnsupported)
    }

    private func click(_ id: String, line: UInt = #line) async throws {
        let done = try await reply("web.click", ["block": .string(id), "ref": try await ref("Greet", id)])
        XCTAssertEqual(done["done"], .bool(true), "\(done)", line: line)
    }

    // MARK: - Out of sight and back

    func testZoomedAwayItGoesOnAndComesBackAsItWas() async throws {
        let r = try rig(), (id, view) = try await open(r)
        await zoomedAway(r, view)
        let size = view.frame.size, person = r.win.firstResponder, key = NSApp.keyWindow, layout = r.m.layout
        XCTAssertGreaterThan(size.width, 100)
        try await click(id)
        let typed = try await reply("web.type", ["block": .string(id), "ref": try await ref("Name", id), "text": .string("ada"), "keys": .bool(true)])
        XCTAssertEqual(typed["done"], .bool(true), "\(typed)")
        _ = await js(view, "(scrollTo(0,700),1)")
        XCTAssertTrue(r.win.firstResponder === person && NSApp.keyWindow === key, "the person's keyboard")
        XCTAssertEqual(r.m.layout, layout, "no layout changes")
        XCTAssertFalse(AgentWebPageView.isSeen(view))
        zoom(r)
        let back = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(back, "\(view.frame) in \(String(describing: view.superview?.bounds)), \(r.m.shownPanes.count) panes drawn")
        let now = await js(view, "[CLICKS,i.value,scrollY].join('|')")
        XCTAssertEqual(now, "1|ada|700")
        XCTAssertEqual(r.server.saw("/a"), 1, "no reload")
        XCTAssertTrue(pages.engine?.view(for: id) === view)
        let gone = await until { self.pages.holder.window == nil && self.pages.holder.away.isEmpty }
        XCTAssertTrue(gone, "the holder goes with its last page")
    }

    /// To and fro between the button's way down and up, and between letters.
    func testZoomInTheMiddleOfAClickAndOfTyping() async throws {
        let r = try rig(), (id, view) = try await open(r)
        let there = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(there)
        let button = try await ref("Greet", id), name = try await ref("Name", id)
        var places: Set<Bool> = []
        view.input.pause = { [unowned self] wait in
            self.zoom(r)
            r.host.layoutSubtreeIfNeeded()
            places.insert(view.isHeld)
            try? await Task.sleep(for: wait)
        }
        let clicked = try await reply("web.click", ["block": .string(id), "ref": button])
        XCTAssertEqual(clicked["done"], .bool(true), "\(clicked)")
        let typed = try await reply("web.type", ["block": .string(id), "ref": name, "text": .string("abcdefghijkl"), "keys": .bool(true)])
        XCTAssertEqual(typed["done"], .bool(true), "\(typed)")
        let now = await js(view, "[CLICKS,i.value].join('|')")
        XCTAssertEqual(now, "1|abcdefghijkl")
        XCTAssertEqual(places, [true, false], "it was moved both ways")
    }

    func testAnotherLayoutAndBack() async throws {
        let r = try rig(), first = r.m.layout.id, (id, view) = try await open(r)
        let there = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(there)
        r.m.select(.live(base.paneKey("db")))
        let went = await shows(r) { view.isHeld }
        XCTAssertTrue(went)
        try await click(id)
        XCTAssertTrue(r.m.switchLayout(first) == nil)
        let back = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(back, "\(view.frame) in \(String(describing: view.superview?.bounds)), \(r.m.shownPanes.count) panes drawn")
        let clicks = await js(view, "CLICKS")
        XCTAssertEqual(clicks, "1")
    }

    /// Another address, a reload and a new page while the pane is zoomed away; nothing on screen changes. Without a browser pane
    /// the refusal is the old one.
    func testOpensWhileZoomedAway() async throws {
        let r = try rig(), (id, view) = try await open(r)
        await zoomedAway(r, view)
        let layout = r.m.layout
        var answer = try await reply("web.open", ["block": .string(id), "url": .string(r.server.url("/b"))])
        XCTAssertEqual([answer["shown"], answer["hidden"], answer["state"]], [.bool(true), .bool(true), .string("loaded")])
        let other = await until { await self.js(view, "document.title") == "other" }   // the title of the answer can come later than the load
        XCTAssertTrue(other)
        answer = try await reply("web.reload", ["block": .string(id)])
        XCTAssertEqual(answer["state"], .string("loaded"))
        let (new, second) = try await open(r)
        XCTAssertTrue(second.isHeld, "\(new) is awake from its first load on")
        XCTAssertEqual(second.frame.size, view.frame.size, "as large as the pane was")
        try await click(new)
        XCTAssertEqual(r.m.layout, layout)
        XCTAssertEqual(pages.pages[key]?.front, id)

        pages.close(new)
        pages.close(id)
        let gone = await until { self.pages.holder.window == nil }
        XCTAssertTrue(gone && view.superview == nil && second.superview == nil)
        if r.m.layout.zoomed == nil { zoom(r) }
        let bare = try rig([base.paneTarget("api"), base.paneTarget("db")])
        zoom(bare)
        answer = try await reply("web.open", ["url": .string(bare.server.url("/a"))])
        XCTAssertEqual(answer, ["shown": .bool(false), "reason": .string("zoomed")])
    }

    /// A page behind another tab is not seen either.
    func testThePageBehindAnotherTab() async throws {
        let r = try rig(), (a, front) = try await open(r), (b, behind) = try await open(r)
        let there = await shows(r) { self.isInPane(front) }
        XCTAssertTrue(there)
        let went = await shows(r) { self.later += .milliseconds(50); return behind.isHeld && !behind.isHidden }
        XCTAssertTrue(went)
        XCTAssertTrue(pages.holder.away.isEmpty, "the pane is drawn, and its tab says it")
        pages.select(b)
        let swapped = await shows(r) { self.later += .milliseconds(50); return self.isInPane(behind) && front.isHeld }
        XCTAssertTrue(swapped, a)
    }

    /// Two sessions type at once, each in its own page there, and the person in a view of the Agents window: no letter goes astray.
    func testTwoSessionsTypeThereWhileThePersonTypes() async throws {
        let r = try rig([base.paneTarget("api"), Self.webTarget, base.paneTarget("db"), .web(dir: "/tmp/dch-test", name: "db")])
        r.win.setContentSize(NSSize(width: 1600, height: 900))   // room for all four panes
        let (a, one) = try await open(r), (b, two) = try await open(r, from: "db")
        let there = await shows(r) { self.isInPane(one) && self.isInPane(two) }
        XCTAssertTrue(there)
        let person = InputRecorder(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        r.host.addSubview(person)
        XCTAssertTrue(r.win.makeFirstResponder(person))
        zoom(r)
        let went = await shows(r) { one.isHeld && two.isHeld }
        XCTAssertTrue(went)
        XCTAssertTrue(r.win.makeFirstResponder(person), "the zoom may have moved it")
        person.lost = 0
        let key = NSApp.keyWindow, letter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                          windowNumber: r.win.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x",
                                                                          isARepeat: false, keyCode: 7))
        var typed = 0
        for view in [one, two] {
            view.input.pause = { wait in
                typed += 1
                r.win.firstResponder?.keyDown(with: letter)
                try? await Task.sleep(for: wait)
            }
        }
        let first = try await ref("Name", a), second = try await ref("Name", b, from: "db")
        let mine = Task { try await self.reply("web.type", ["block": .string(a), "ref": first, "text": .string("aaaaaaaa"), "keys": .bool(true)]) }
        let theirs = Task { try await self.reply("web.type", ["block": .string(b), "ref": second, "text": .string("bbbbbbbb"), "keys": .bool(true)], from: "db") }
        let done = [try await mine.value["done"], try await theirs.value["done"]]
        XCTAssertEqual(done, [.bool(true), .bool(true)])
        let texts = [await js(one, "i.value"), await js(two, "i.value")]
        XCTAssertEqual(texts, ["aaaaaaaa", "bbbbbbbb"])
        XCTAssertGreaterThan(typed, 0)
        XCTAssertEqual(person.saw, Array(repeating: "down 7", count: typed), "the person's letters and no other")
        XCTAssertTrue(r.win.firstResponder === person && person.lost == 0 && NSApp.keyWindow === key, "the person's keyboard")
        let others = await code { _ = try await self.reply("web.type", ["block": .string(b), "ref": second, "text": .string("no")]) }
        XCTAssertNotEqual(others, "no refusal", "the page of another session")
        let still = await js(two, "i.value")
        XCTAssertEqual(still, "bbbbbbbb")
    }

    func testACrashedPageOpensAgainThere() async throws {
        let r = try rig(), (id, view) = try await open(r)
        await zoomedAway(r, view)
        view.guardian.webViewWebContentProcessDidTerminate(view)
        pages.refresh()
        let out = await until { !view.isHeld && self.pages.holder.window == nil }
        XCTAssertTrue(out)
        let answer = try await reply("web.open", ["block": .string(id), "url": .string(r.server.url("/b"))])
        XCTAssertEqual([answer["shown"], answer["hidden"], answer["state"]], [.bool(true), .bool(true), .string("loaded")])
        let now = try XCTUnwrap(pages.engine?.view(for: id) as? WebBlockView)
        XCTAssertTrue(now.isHeld)
        let title = await until { await self.js(now, "document.title") == "other" }
        XCTAssertTrue(title)
        zoom(r)
        let back = await shows(r) { self.isInPane(now) }
        XCTAssertTrue(back, "\(view.frame) in \(String(describing: view.superview?.bounds)), \(r.m.shownPanes.count) panes drawn")
    }

    // MARK: - A covered window, a locked screen

    func testACoveredWindow() async throws {
        let r = try rig(), (id, view) = try await open(r)
        let there = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(there)
        isSeen = false
        occlusionChanges(r)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(view.isHeld, "not at once")
        isSeen = true
        occlusionChanges(r)
        later += .seconds(5)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(view.isHeld, "covered for a moment only")

        isSeen = false
        occlusionChanges(r)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(100))
        later += .seconds(3)
        let went = await until { view.isHeld }
        XCTAssertTrue(went)
        try await click(id)
        let (_, second) = try await open(r)
        later += .seconds(3)
        let also = await until { second.isHeld }
        XCTAssertTrue(also, "a page opened there")
        isSeen = true
        occlusionChanges(r)
        XCTAssertTrue(isInPane(view), "back at once")
        let clicks = await js(view, "CLICKS")
        XCTAssertEqual(clicks, "1")
    }

    /// The page had the keyboard when the screen was locked, and has it again after.
    func testTheKeyboardComesBackWithThePage() async throws {
        let r = try rig(), (_, view) = try await open(r)
        r.m.focusPane(r.web)
        r.win.webKeys?.give()
        let has = await shows(r) { self.isInPane(view) && AgentWebKeys.page(of: r.win.firstResponder) === view }
        XCTAssertTrue(has, "\(String(describing: r.win.firstResponder))")
        isSeen = false
        occlusionChanges(r)
        try? await Task.sleep(for: .milliseconds(100))
        later += .seconds(3)
        let went = await until { view.isHeld }
        XCTAssertTrue(went)
        isSeen = true
        occlusionChanges(r)
        XCTAssertTrue(AgentWebKeys.page(of: r.win.firstResponder) === view, "\(String(describing: r.win.firstResponder))")
    }

    func testAMinimisedWindow() async throws {
        final class Shelved: NSWindow {
            var isDown = false
            override var isMiniaturized: Bool { isDown }
            override var canBecomeKey: Bool { false }
        }
        let r = try rig(), (id, view) = try await open(r)
        let win = Shelved(contentRect: r.host.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        windows.append(win)
        r.win.contentView = nil
        win.contentView = r.host
        let there = await shows(r) { self.isInPane(view) && view.window === win }
        XCTAssertTrue(there)
        win.isDown = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
        try? await Task.sleep(for: .milliseconds(100))
        later += .seconds(3)
        let went = await until { view.isHeld }
        XCTAssertTrue(went)
        try await click(id)
        win.isDown = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: win)
        XCTAssertTrue(isInPane(view), "back at once")
    }

    /// The page follows the look of the app where it is, and has the size of its pane again after.
    func testThemeAndScaleChangeMeanwhile() async throws {
        let r = try rig()
        r.win.setContentSize(NSSize(width: 1600, height: 900))   // both panes are drawn at the larger scale too
        let (_, view) = try await open(r)
        r.win.appearance = NSAppearance(named: .aqua)
        await zoomedAway(r, view)
        let dark = "matchMedia('(prefers-color-scheme: dark)').matches"
        let light = await until { await self.js(view, dark) == "false" }
        XCTAssertTrue(light)
        r.win.appearance = NSAppearance(named: .darkAqua)
        let turned = await until { await self.js(view, dark) == "true" }
        XCTAssertTrue(turned)
        ThemeRuntime.scale = 1.3
        zoom(r)
        let back = await shows(r) { self.isInPane(view) && view.frame == view.superview?.bounds }
        XCTAssertTrue(back, "\(view.frame) in \(String(describing: view.superview?.bounds)), \(r.m.shownPanes.count) panes drawn")
        let width = view.frame.width, fits = await until { await self.js(view, "Math.abs(innerWidth-\(width))<=1") == "true" }
        XCTAssertTrue(fits)
    }

    /// Its pane is closed, or its session ends, while the page is in the holder.
    func testThePaneClosesAndTheSessionEnds() async throws {
        let r = try rig(), (id, view) = try await open(r)
        await zoomedAway(r, view)
        r.m.closePane(r.web)
        let gone = await shows(r) { self.pages.holder.window == nil && view.superview == nil }
        XCTAssertTrue(gone)
        let answer = await code { _ = try await self.reply("web.snapshot", ["block": .string(id)]) }
        XCTAssertEqual(answer, "gone")

        let next = try rig(), (_, second) = try await open(next)
        await zoomedAway(next, second)
        try XCTUnwrap(next.m.store).sessions = [base.session("db", .idle)]
        later += .seconds(11 * 60)
        let left = await shows(next) { !second.isHeld && self.pages.holder.window == nil && self.pages.holder.away.isEmpty }
        XCTAssertTrue(left, "no command comes any more, so it rests after the 10 minutes")
    }

    // MARK: - What it costs

    func testAfterTenMinutesItLeavesAndTheNextCommandPutsItBack() async throws {
        let r = try rig(), (id, view) = try await open(r)
        await zoomedAway(r, view)
        let marked = await until { self.pages.holder.away == [self.key] }
        XCTAssertTrue(marked)
        later += .seconds(9 * 60)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(view.isHeld, "9 minutes")
        later += .seconds(60)
        let left = await until { view.superview == nil && self.pages.holder.window == nil }
        XCTAssertTrue(left, "10 minutes")
        XCTAssertTrue(pages.holder.away.isEmpty, "the mark goes too")
        XCTAssertTrue(pages.holder.timer == nil, "nothing is left to wait for")
        var was: [Bool] = []
        view.input.pause = { wait in
            was.append(view.isHeld)
            try? await Task.sleep(for: wait)
        }
        try await click(id)
        XCTAssertEqual(was.first, true, "before the command acts")
        let clicks = await js(view, "CLICKS")
        XCTAssertEqual(clicks, "1")
    }

    // MARK: - What stays the person's

    func testATakenPageAndAnUnsharedOneNeverGoIn() async throws {
        let r = try rig(), (id, view) = try await open(r)
        let there = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(there)
        let press = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: r.win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        view.input.noted(press)
        XCTAssertTrue(pages.engine?.taking(of: id) != nil, "the person has it")
        zoom(r)
        let went = await shows(r) { view.superview == nil }
        XCTAssertTrue(went)
        let answer = await code { _ = try await self.reply("web.snapshot", ["block": .string(id)]) }
        XCTAssertEqual(answer, "busy")
        XCTAssertFalse(view.isHeld)
        XCTAssertTrue(pages.holder.window == nil)
        zoom(r)
        _ = await shows(r) { self.isInPane(view) }

        // The person's own page, shared, then not any more.
        XCTAssertTrue(pages.draft(for: key, in: r.m))
        let field = try XCTUnwrap(pages.drafts[key]?.id)
        pages.submit(r.server.url("/a"), in: field)
        let loaded = await shows(r) { self.pages.front(self.key)?.field == field && self.pages.front(self.key)?.phase == .page }
        XCTAssertTrue(loaded)
        let own = try XCTUnwrap(pages.front(key)?.id), mine = try XCTUnwrap(pages.engine?.view(for: own) as? WebBlockView)
        _ = await shows(r) { self.isInPane(mine) }
        zoom(r)
        let hidden = await shows(r) { mine.superview == nil }
        XCTAssertTrue(hidden, "not shared")
        pages.holder.uses(own)
        XCTAssertFalse(mine.isHeld, "not even as if a command ran")
        pages.share(true, for: own)
        _ = try await reply("web.snapshot", ["block": .string(own)])
        XCTAssertTrue(mine.isHeld, "shared")
        pages.share(false, for: own)
        XCTAssertTrue(mine.superview == nil, "Stop Sharing takes it out in the same call")
    }

    // MARK: - The person looks on the iPhone (#3519)

    private func looks(_ id: String, after: UInt32 = 0, line: UInt = #line) async -> WebDevicePicture? {
        let answer = await pages.looks.look(id, device: "n-phone", after: after, draw: { await self.pages.picture(of: id, until: $0) }, fits: { true })
        guard case .picture(let picture) = answer else { XCTFail("\(answer)", line: line); return nil }
        return picture
    }

    /// The person has the page, so without the phone it is in no window.
    func testATakenPageIsDrawnForThePhoneAndIsAsBeforeAfterwards() async throws {
        let r = try rig(), (id, view) = try await open(r)
        _ = await shows(r) { self.isInPane(view) }
        let press = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: r.win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        view.input.noted(press)
        let taken = try XCTUnwrap(pages.engine?.taking(of: id))
        zoom(r)
        let went = await shows(r) { view.superview == nil }
        XCTAssertTrue(went)
        _ = await js(view, "scrollTo(0, 120)")
        let first = await looks(id), picture = try XCTUnwrap(first)
        XCTAssertTrue(view.isHeld, "a phone looks")
        XCTAssertEqual(pages.holder.away, [], "no session uses it there")
        XCTAssertEqual(picture.scroll.y, 120)
        XCTAssertEqual(Double(picture.width), picture.scale * view.bounds.width, accuracy: 1)
        XCTAssertLessThanOrEqual(max(picture.width, picture.height), 1568)
        XCTAssertEqual(pages.engine?.taking(of: id), taken, "still the person's, and the same taking")
        let answer = await code { _ = try await self.reply("web.snapshot", ["block": .string(id)]) }
        XCTAssertEqual(answer, "busy")

        view.input.now = { ContinuousClock.now + .seconds(120) }   // the press at the Mac was a minute ago
        // WebKit scrolls in the app and hears a moment later where a script has put the page: for it a way up from there is none
        // until then (17 of 30 were lost; none of 48 after 400 ms, downwards, or without a script).
        try await Task.sleep(for: .seconds(1))
        // #3520: a tap with the number of that picture, there in the holder; an older page gets nothing.
        let old = await pages.act(WebDeviceAct(number: picture.number + 1, what: .tap(CGPoint(x: 10, y: 10))), on: id, device: "n-phone") { true }
        XCTAssertEqual(old, .stale)
        let scrolled = await pages.act(WebDeviceAct(number: picture.number, what: .scroll(CGPoint(x: 10, y: 10), right: 0, down: -500)), on: id, device: "n-phone") { true }
        XCTAssertEqual(scrolled, .done(field: nil, taken: true))
        let top = await until { await self.js(view, "scrollY") == "0" }
        XCTAssertTrue(top)
        // #3672: that picture is from 120 points further down.
        let moved = await pages.act(WebDeviceAct(number: picture.number, what: .tap(CGPoint(x: 10, y: 10))), on: id, device: "n-phone") { true }
        XCTAssertEqual(moved, .stale)
        view.input.now = { ContinuousClock.now + .seconds(130) }   // #3681: that scroll is no longer on its way
        let second = await looks(id, after: picture.number), now = try XCTUnwrap(second)
        XCTAssertEqual(now.scroll.y, 0)
        let tapped = await pages.act(WebDeviceAct(number: now.number, what: .tap(CGPoint(x: 10, y: 10))), on: id, device: "n-phone") { true }
        XCTAssertEqual(tapped, .done(field: WebDeviceField.none, taken: true))
        let clicks = await js(view, "CLICKS")
        XCTAssertEqual(clicks, "1")
        XCTAssertTrue(view.isHeld)

        later += .seconds(9)
        pages.holder.look()
        XCTAssertTrue(view.isHeld, "9 s after the last request")
        later += .seconds(2)
        let gone = await shows(r) { view.superview == nil }
        XCTAssertTrue(gone, "and it is throttled again")

        // Seen here again while the phone looks: back at once.
        pages.holder.phone(id, looks: true)
        XCTAssertTrue(view.isHeld)
        later += .seconds(60)
        pages.holder.look()
        XCTAssertTrue(view.isHeld, "as long as a request waits")
        zoom(r)
        let back = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(back)
        pages.holder.phone(id, looks: false)

        isOpen = false
        XCTAssertTrue(pages.pictureView(of: id) == nil, "the Agents window is closed")
        zoom(r)
        pages.holder.phone(id, looks: true)
        XCTAssertFalse(view.isHeld)
        pages.holder.phone(id, looks: false)
    }

    /// An unshared page too; and a picture takes nothing from an agent: its refs stay good, and it counts as no command.
    func testAPictureForThePhoneIsNothingToTheAgent() async throws {
        let r = try rig(), (id, view) = try await open(r)
        _ = await shows(r) { self.isInPane(view) }
        let button = try await ref("Greet", id), sharing = try XCTUnwrap(pages.engine?.sharing(of: id))
        let first = await looks(id), sharp = await looks(id, after: try XCTUnwrap(first).number)
        XCTAssertEqual(sharp?.form, .png)
        XCTAssertEqual(pages.engine?.sharing(of: id), sharing)
        later += .seconds(11 * 60)
        zoom(r)
        pages.holder.phone(id, looks: true)
        let held = await shows(r) { view.isHeld }
        XCTAssertTrue(held)
        XCTAssertEqual(pages.holder.away, [], "no command for 11 minutes, whatever the phone did")
        pages.holder.phone(id, looks: false)
        _ = try await reply("web.click", ["block": .string(id), "ref": button])
        let clicks = await js(view, "String(CLICKS)")
        XCTAssertEqual(clicks, "1")
        zoom(r)
        _ = await shows(r) { self.isInPane(view) }

        XCTAssertTrue(pages.draft(for: key, in: r.m))
        let field = try XCTUnwrap(pages.drafts[key]?.id)
        pages.submit(r.server.url("/a"), in: field)
        let loaded = await shows(r) { self.pages.front(self.key)?.field == field && self.pages.front(self.key)?.phase == .page }
        XCTAssertTrue(loaded)
        let own = try XCTUnwrap(pages.front(key)?.id), mine = try XCTUnwrap(pages.engine?.view(for: own) as? WebBlockView)
        let picture = await looks(own)
        XCTAssertNotNil(picture?.number)
        XCTAssertEqual(pages.engine?.sharing(of: own), .unshared)
        zoom(r)
        pages.holder.phone(own, looks: true)
        let there = await shows(r) { mine.isHeld }
        XCTAssertTrue(there, "not shared, and its pane is zoomed away")
        pages.holder.phone(own, looks: false)
    }

    /// sec-1's: no letter reaches the page after Stop Sharing, also in the middle of a word.
    func testStopSharingInTheMiddleOfTypingThere() async throws {
        let r = try rig()
        XCTAssertTrue(pages.draft(for: key, in: r.m))
        let field = try XCTUnwrap(pages.drafts[key]?.id)
        pages.submit(r.server.url("/a"), in: field)
        let loaded = await shows(r) { self.pages.front(self.key)?.field == field && self.pages.front(self.key)?.phase == .page }
        XCTAssertTrue(loaded)
        let own = try XCTUnwrap(pages.front(key)?.id), mine = try XCTUnwrap(pages.engine?.view(for: own) as? WebBlockView)
        mine.input.guards.add = { _ in NSObject() }
        mine.input.guards.remove = { _ in }
        mine.input.buttons = { 0 }
        mine.input.now = { ContinuousClock.now + .seconds(60) }
        pages.share(true, for: own)
        _ = try await reply("web.snapshot", ["block": .string(own)])   // only a page a session uses goes there
        await zoomedAway(r, mine)
        let name = try await ref("Name", own)
        var atStop: String?
        mine.input.pause = { wait in
            guard atStop == nil, await self.js(mine, "i.value") != "" else { try? await Task.sleep(for: wait); return }
            atStop = ""
            self.pages.share(false, for: own)
            XCTAssertTrue(mine.superview == nil, "out of it in the same call")
            try? await Task.sleep(for: .milliseconds(500))   // the letters sent before the call arrive
            atStop = await self.js(mine, "i.value")
        }
        let answer = await code { _ = try await self.reply("web.type", ["block": .string(own), "ref": name, "text": .string("aaaaaaaa"), "keys": .bool(true)]) }
        XCTAssertNotEqual(answer, "no refusal")
        let stop = try XCTUnwrap(atStop, "it never typed")
        XCTAssertTrue(!stop.isEmpty && stop.count < 8, stop)
        try? await Task.sleep(for: .milliseconds(500))
        let end = await js(mine, "i.value")
        XCTAssertEqual(end, stop, "a letter after Stop Sharing")
    }

    // MARK: - The ends

    func testNothingIsLeftBehind() async throws {
        let r = try rig(), (a, one) = try await open(r), (b, two) = try await open(r)
        await zoomedAway(r, one)
        let both = await shows(r) { two.isHeld }
        XCTAssertTrue(both)
        XCTAssertEqual(pages.holder.window?.pages.count, 2)
        one.guardian.webViewWebContentProcessDidTerminate(one)
        pages.refresh()
        let crashed = await until { !one.isHeld }
        XCTAssertTrue(crashed, "a crashed page \(a)")
        _ = try? await reply("web.close", ["block": .string(b)])
        let closed = await until { self.pages.holder.window == nil }
        XCTAssertTrue(closed && two.superview == nil)

        let (_, three) = try await open(r)
        XCTAssertTrue(three.isHeld)
        isOpen = false   // the Agents window closes
        occlusionChanges(r)
        let out = await until { self.pages.holder.window == nil }
        XCTAssertTrue(out && three.superview == nil)
        let refused = try await reply("web.open", ["url": .string(r.server.url("/a"))])
        XCTAssertEqual(refused["reason"], .string("window-closed"))
        isOpen = true
        let (_, four) = try await open(r)
        XCTAssertTrue(four.isHeld)
        pages.isOn = { false }
        pages.switched(on: false)
        let off = await until { self.pages.holder.window == nil && four.superview == nil }
        XCTAssertTrue(off, "the switch")
        XCTAssertTrue(pages.holder.away.isEmpty && pages.holder.timer == nil)
    }

    // MARK: - The mark

    private func pressable(_ e: Any, _ label: String, depth: Int = 0) -> NSObject? {
        guard depth < 60, let o = e as? NSObject else { return nil }
        if o.responds(to: Selector(("accessibilityLabel"))), o.value(forKey: "accessibilityLabel") as? String == label,
           o.responds(to: NSSelectorFromString("accessibilityPerformPress")) { return o }
        guard o.responds(to: Selector(("accessibilityChildren"))) else { return nil }   // what stands for the page of another process has none
        for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { if let found = pressable(k, label, depth: depth + 1) { return found } }
        return nil
    }

    private func press(_ host: NSView, _ label: String) -> Bool {
        guard let button = pressable(host, label) else { return false }
        if let b = button as? NSAccessibilityProtocol { _ = b.accessibilityPerformPress() } else { _ = button.perform(NSSelectorFromString("accessibilityPerformPress")) }
        return true
    }

    // MARK: - Hidden by the person (#2792)

    /// The same view, never closed, with its scroll; a command works on it, a page Claude opens stays there, and the marks.
    func testHiddenByThePersonItGoesOnAndNoCommandShowsIt() async throws {
        let r = try rig(), (id, view) = try await open(r)
        var there = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(there)
        _ = await js(view, "(scrollTo(0,700),1)")
        let tree = r.m.layout.tree
        AgentWindowControls.runPane(.webHide, pane: r.api, in: r.m)
        let hidden = r.m.layout
        XCTAssertEqual(hidden.panes.map(\.id), [r.api])
        there = await shows(r) { !self.isInPane(view) }
        XCTAssertTrue(there)
        var place = await js(view, "scrollY")
        XCTAssertEqual(place, "700", "hidden")
        try await click(id)   // the button is at the top, so the page scrolls to it
        there = await shows(r) { self.pages.holder.away == [self.key] }
        XCTAssertTrue(there, "the blue dot")
        XCTAssertTrue(pages.holder.waiting.isEmpty)
        let other = try await reply("web.open", ["url": .string(r.server.url("/b"))])
        XCTAssertEqual(other["hidden"], .bool(true), "\(other)")
        let pointed = try await reply("web.point", ["block": .string(id), "ref": try await ref("Greet", id), "note": .string("here")])
        XCTAssertEqual(pointed["shown"], .bool(false), "\(pointed)")
        there = await shows(r) { self.pages.holder.waiting == [self.key] }
        XCTAssertTrue(there, "it waits for the person")
        XCTAssertEqual(r.m.layout, hidden, "no command shows it")
        _ = await js(view, "(scrollTo(0,700),1)")
        AgentWindowControls.runPane(.webShow, pane: r.api, in: r.m)
        XCTAssertEqual(r.m.layout.tree, tree)
        XCTAssertEqual(r.m.layout.focused, r.api)
        pages.select(id)
        there = await shows(r) { self.isInPane(view) && self.pages.holder.away.isEmpty }
        XCTAssertTrue(there, "back, the mark gone")
        XCTAssertTrue(pages.engine?.view(for: id) === view)
        place = await js(view, "scrollY")
        XCTAssertEqual(place, "700", "shown")
    }

    /// The page the person has waits for them; given back it does not.
    func testATakenPageMarksTheGlobe() async throws {
        let r = try rig(), (id, view) = try await open(r)
        let press = try XCTUnwrap(NSEvent.mouseEvent(with: .otherMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: r.win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        var there = await shows(r) { self.isInPane(view) }
        XCTAssertTrue(there)
        // #3391: taken and given back between two looks of the pane, so no tab ever showed it. All in one turn.
        view.input.noted(press)
        pages.holder.look()
        XCTAssertEqual(pages.holder.waiting, [key])
        XCTAssertEqual(pages.pages[key]?.tabs.map(\.isTaken), [false], "the tab knows of it, so this shows nothing")
        pages.giveBack(id)
        XCTAssertEqual(pages.holder.waiting, [], "given back")

        view.input.noted(press)
        XCTAssertTrue(pages.engine?.taking(of: id) != nil)
        AgentWindowControls.runPane(.webHide, pane: r.api, in: r.m)
        there = await shows(r) { self.pages.holder.waiting == [self.key] }
        XCTAssertTrue(there)
        pages.giveBack(id)
        there = await shows(r) { self.pages.holder.waiting.isEmpty }
        XCTAssertTrue(there)
    }

    /// Not async: XCTest ends the process of an async row that turns accessibility on ("freed pointer was not the last allocation").
    func testTheMarkOnTheGlobeEndsTheZoom() throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let r = try rig()
        func met(_ what: @MainActor () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(10)
            while Date() < end {
                r.host.layoutSubtreeIfNeeded()
                if what() { return true }
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            return what()
        }
        var opened: Result<WebBlockView, any Error>?
        let opening = Task { @MainActor in
            do { opened = .success(try await self.open(r).view) } catch { opened = .failure(error) }
        }
        defer { opening.cancel() }
        XCTAssertTrue(met { opened != nil }, "the page opens")
        let view = try XCTUnwrap(opened).get()
        XCTAssertTrue(met { self.pressable(r.host, AgentWebButton.hideHelp) != nil })
        XCTAssertTrue(pressable(r.host, AgentWebButton.awayHelp) == nil, "the pane is there")
        XCTAssertTrue(met { self.isInPane(view) }, "not in its pane")
        zoom(r)
        XCTAssertEqual(r.m.layout.zoomed, r.api)
        XCTAssertTrue(met { view.isHeld }, "not in the holder")
        XCTAssertTrue(met { self.pressable(r.host, AgentWebButton.awayHelp) != nil })
        XCTAssertTrue(press(r.host, AgentWebButton.awayHelp))
        XCTAssertTrue(r.m.layout.zoomed == nil)
        XCTAssertTrue(met { self.isInPane(view) && self.pressable(r.host, AgentWebButton.awayHelp) == nil })
        XCTAssertTrue(pages.drafts.isEmpty, "no new page")
        XCTAssertEqual(r.m.layout.panes.count, 2)
    }
}
