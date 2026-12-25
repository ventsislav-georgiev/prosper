import AppKit
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// Never ordered in; `seen`: it says that it is on screen.
@MainActor private final class PointWindow: NSWindow {
    var seen = true
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override var isVisible: Bool { seen }
    override var occlusionState: NSWindow.OcclusionState { seen ? .visible : [] }
}

/// #2954: the ring and the card over a page an agent points at, in the real browser pane. Most rows are on the stub engine, one is on
/// WebKit. No window is on screen, no event is sent or posted, and nothing reads this Mac's own accessibility settings.
@MainActor final class AgentWebPointViewTests: WebBlockTestCase {
    private let base = AgentWindowD1Tests()
    private var pages: AgentWebPages { AgentWebPages.shared }
    private var stub: StubEngine?, shown: AgentWindowModel?, windows: [NSWindow] = [], said: [String] = []
    private var restore: [@MainActor () -> Void] = []

    override func setUp() async throws {
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        let look = (ThemeRuntime.palette, ThemeRuntime.increaseContrast), announce = RecorderView.announce, onScreen = AgentWebPageView.onScreen
        let cursor = AgentWebPickView.setCursor, isKey = AgentWebPickView.isKey
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
            (ThemeRuntime.palette, ThemeRuntime.increaseContrast) = look
            (RecorderView.announce, AgentWebPageView.onScreen) = (announce, onScreen)
            (AgentWebPickView.setCursor, AgentWebPickView.isKey) = (cursor, isKey)
        }]
        AgentPaneLayout.splitsEnabled = true
        (ThemeRuntime.scale, ThemeRuntime.palette, ThemeRuntime.increaseContrast) = (1, .default, false)
        (stub, shown, windows, said) = (nil, nil, [], [])
        RecorderView.announce = { [unowned self] in self.said.append($0) }
        AgentWebPageView.onScreen = { $0.occlusionState.contains(.visible) }
        AgentWebPickView.setCursor = {}
        AgentWebPickView.isKey = { _ in false }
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
        stub?.held.forEach { $0.resume(returning: nil) }
        stub?.held = []
        pages.engine?.closeAll()
        windows.forEach { $0.contentView = nil }
        windows = []
        shown?.close()
        shown = nil
        restore.forEach { $0() }
        restore = []
    }

    // MARK: - The rig

    @MainActor private struct Rig { let win: PointWindow, host: NSView, first: String, second: String }

    private func reply(_ command: String, _ args: [String: ControlJSON]) async throws -> ControlJSON {
        var r = ControlRegistry.standard()
        r.from = "api"
        return try await XCTUnwrap(r.commands[command]?.runAsync)(r, args)
    }

    private func open(_ url: String) async throws -> String {
        switch try await reply("web.open", ["url": .string(url)]) {
        case .string(let id): return id
        case .object(let o): if case .string(let id)? = o["block"] { return id }
        default: break
        }
        XCTFail("no block")
        return "w-none"
    }

    /// Two pages of "api" in its browser pane, the first in front.
    private func rig(_ url: String = "https://docs.example.test/a", _ size: CGSize = CGSize(width: 560, height: 460)) async throws -> Rig {
        let m = base.windowModel(base.store([base.session("api", .idle)]), layouts: base.layoutSuite())
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.adopt(base.paneLayout([base.paneTarget("api")]))
        m.setVisible(true)
        shown = m
        pages.attach(m)
        let first = try await open(url), second = try await open(url), pane = try XCTUnwrap(m.layout.pane(showing: .web(dir: "/tmp/dch-test", name: "api")))
        let win = PointWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: AgentWebPane(pages: pages, model: m, pane: pane, session: base.paneKey("api"), title: "api", ended: false, focused: false, compact: true)
            .environment(\.agentPaneID, pane).environment(\._accessibilityReduceMotion, true))
        host.frame = CGRect(origin: .zero, size: size)
        win.contentView = host
        windows.append(win)
        let there = await until { host.layoutSubtreeIfNeeded(); return self.pages.engine?.view(for: first)?.superview is AgentWebPageView }
        XCTAssertTrue(there, "the page is in the pane")
        return Rig(win: win, host: host, first: first, second: second)
    }

    private func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    private func over(_ r: Rig) -> AgentWebPointView? {
        r.host.layoutSubtreeIfNeeded()
        return views(AgentWebPointView.self, in: r.host).first
    }

    private let spot = CGRect(x: 100, y: 100, width: 80, height: 20)

    /// The stub's engine points at `spot` of `id`; the view once it is drawn there.
    @discardableResult
    private func pointed(_ r: Rig, _ number: Int = 1, _ note: String = "Press this", line: UInt = #line) async throws -> AgentWebPointView {
        let engine = try XCTUnwrap(stub, line: line)
        engine.points[r.first] = WebPointing(note: note, number: number)
        if engine.places[r.first] == nil { engine.places[r.first] = spot }
        pages.refresh()
        let drawn = await until { self.over(r)?.told.number == number && self.over(r)?.place != nil }
        XCTAssertTrue(drawn, "not drawn", line: line)
        return try XCTUnwrap(over(r), line: line)
    }

    private func gone(_ r: Rig, _ v: AgentWebPointView, _ note: String = "", line: UInt = #line) async {
        let gone = await until { r.host.layoutSubtreeIfNeeded(); return v.window == nil }
        XCTAssertTrue(gone, note, line: line)
        XCTAssertTrue(v.timer == nil && v.question == nil, "\(note): something is left", line: line)
    }

    /// The button `label` as VoiceOver finds it; a node of SwiftUI is no NSAccessibilityProtocol.
    private func pressable(_ e: Any, _ label: String, depth: Int = 0) -> NSObject? {
        guard depth < 60, let o = e as? NSObject else { return nil }
        if o.responds(to: Selector(("accessibilityLabel"))), o.value(forKey: "accessibilityLabel") as? String == label,
           o.responds(to: NSSelectorFromString("accessibilityPerformPress")) { return o }
        for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { if let found = pressable(k, label, depth: depth + 1) { return found } }
        return nil
    }

    // MARK: - The rows

    /// The ring 3 points outside of the part, the card below it, the mouse on nothing but the card, VoiceOver's words once, and Dismiss.
    func testTheRingTheCardAndDismiss() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let r = try await rig(), page = try XCTUnwrap(stub?.views[r.first]), focus = r.win.firstResponder
        let v = try await pointed(r, 7, "Press *this* [one](https://x.example.test)"), holder = try XCTUnwrap(v.superview)
        XCTAssertEqual(v.ring, CGRect(x: 93, y: 93, width: 94, height: 34), "a gap of 3, then lines of 4")
        XCTAssertEqual(v.card.frame.minY, 131)
        XCTAssertTrue(v.bounds.contains(v.card.frame) && !v.card.isHidden)
        func hit(_ x: CGFloat, _ y: CGFloat) -> NSView? { holder.hitTest(v.convert(NSPoint(x: x, y: y), to: holder.superview)) }
        for (x, y) in [(140, 110), (94, 94), (5, 5), (v.bounds.maxX - 2, v.bounds.maxY - 2)] as [(CGFloat, CGFloat)] { XCTAssertTrue(hit(x, y) === page, "\(x) \(y)") }
        let card = v.card.frame
        for (x, y) in [(card.midX, card.midY), (card.minX + 1, card.minY + 1), (card.maxX - 8, card.minY + 8)] {
            XCTAssertTrue(hit(x, y)?.isDescendant(of: v.card) == true, "the card's: \(x) \(y)")
        }
        XCTAssertTrue(v.trackingAreas.isEmpty && !v.acceptsFirstResponder && !v.card.acceptsFirstResponder)

        let tree = AXTreeSupport.poll(r.host) { $0.contains { $0.named("Dismiss") } }
        XCTAssertTrue(tree.contains { $0.reads("Claude points at something") }, "the group")
        XCTAssertTrue(tree.contains { $0.reads("Press *this* [one](https://x.example.test)") }, "as it is, no markdown")
        XCTAssertEqual(said, ["Claude points at something: Press *this* [one](https://x.example.test)"])
        pages.refresh()
        try await pointed(r, 7, "Press *this* [one](https://x.example.test)")
        XCTAssertEqual(said.count, 1, "a refresh says nothing")
        try await pointed(r, 8, "And this")
        XCTAssertEqual(said.last, "Claude points at something: And this")
        XCTAssertEqual(said.count, 2)
        XCTAssertTrue(over(r) === v, "one view")

        _ = AXTreeSupport.poll(r.host) { $0.contains { $0.named("And this") } }
        _ = try XCTUnwrap(pressable(v, "Dismiss")).perform(NSSelectorFromString("accessibilityPerformPress"))
        let pressed = await until { self.stub?.ended == [8] }
        XCTAssertTrue(pressed, "\(String(describing: stub?.ended))")
        await gone(r, v)
        XCTAssertTrue(r.win.firstResponder === focus)
    }

    /// The questions are counted: none without a pointing, in a window nobody sees, behind another tab and while the person picks; four a
    /// second at most else. Behind another tab there is a mark, and coming back says nothing again.
    func testItAsksOnlyWhileItIsSeen() async throws {
        var marks = 0
        AgentPaneArea.probe = { kind, _, _ in if kind == "webPointMark" { marks += 1 } }
        defer { AgentPaneArea.probe = nil }
        let r = try await rig(), engine = try XCTUnwrap(stub)
        func quiet(_ note: String, line: UInt = #line) async {
            let before = engine.asked
            try? await Task.sleep(for: .milliseconds(700))
            r.host.layoutSubtreeIfNeeded()
            XCTAssertEqual(engine.asked, before, note, line: line)
        }
        await quiet("nothing is pointed at")
        r.win.seen = false
        (engine.points[r.first], engine.places[r.first]) = (WebPointing(note: "Press this", number: 1), spot)
        pages.refresh()
        let made = await until { self.over(r) != nil }
        XCTAssertTrue(made)
        await quiet("nobody sees the window")
        XCTAssertEqual([engine.asked, said.count], [0, 0])
        XCTAssertTrue(over(r)?.timer == nil)

        func occluded(_ seen: Bool) {
            r.win.seen = seen
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.win)
        }
        occluded(true)
        let began = ContinuousClock.now, going = await until { engine.asked >= 4 }, took = ContinuousClock.now - began
        XCTAssertTrue(going)
        XCTAssertGreaterThan(took, .milliseconds(550), "the first at once, then one each quarter of a second")
        XCTAssertEqual(said.count, 1)
        XCTAssertEqual(marks, 0, "in front there is the ring")
        occluded(false)
        await quiet("the window went")
        occluded(true)

        let v = try XCTUnwrap(over(r))
        pages.select(r.second)
        await gone(r, v, "behind another tab")
        XCTAssertGreaterThan(marks, 0)
        XCTAssertEqual(pages.pages[base.paneKey("api")]?.front, r.second)
        await quiet("behind another tab")
        let tab = pages.pages[base.paneKey("api")]?.tabs.first
        XCTAssertEqual(AgentWebPane.spoken("docs", tab, front: false), "docs, Claude points at something")
        XCTAssertEqual(AgentWebPane.spoken("docs", tab, front: true), "docs")

        pages.select(r.first)
        let again = try await pointed(r)
        pages.asks[r.first] = AgentWebAsk(isOpen: true)
        pages.asks[r.first]?.picks = UUID()
        await gone(r, again, "the person picks")
        await quiet("the person picks")
        pages.asks[r.first] = nil
        try await pointed(r)
        XCTAssertEqual(said.count, 1, "the same one is said once")
    }

    /// One question at a time; what moved meanwhile asks once more at once; no place takes ring and card away and a place brings them back;
    /// an answer about the one before is dropped; a page that did not answer rests.
    func testOneQuestionAtATimeAndTheNewestWins() async throws {
        let r = try await rig(), engine = try XCTUnwrap(stub), v = try await pointed(r)
        var ahead = Duration.zero
        let start = ContinuousClock.now
        v.now = { start + ahead }
        /// Answers the question on its way.
        func answer(_ place: CGRect?) {
            XCTAssertEqual(engine.held.count, 1, "one at a time")
            if !engine.held.isEmpty { engine.held.removeFirst().resume(returning: place) }
        }
        engine.holds = true
        let out = await until { engine.held.count == 1 }
        XCTAssertTrue(out)
        let count = engine.asked
        for _ in 0..<3 { v.moved() }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(engine.asked, count, "it waits, the timer too")
        let low = spot.offsetBy(dx: 0, dy: 60)
        answer(low)
        let next = await until { v.place == low }
        XCTAssertTrue(next && v.question != nil, "\(String(describing: v.place)): the answer is drawn, and it asks at once")
        let second = await until { engine.held.count == 1 }
        XCTAssertTrue(second)

        answer(nil)
        let hidden = await until { v.place == nil }
        XCTAssertTrue(hidden && v.ring == nil && v.card.isHidden)
        let timer = await until { engine.held.count == 1 }
        XCTAssertTrue(timer, "a part out of view is asked for again")
        answer(spot)
        let back = await until { v.place == self.spot && !v.card.isHidden }
        XCTAssertTrue(back)

        let late = await until { engine.held.count == 1 }
        XCTAssertTrue(late)
        let old = engine.held.removeFirst()
        engine.points[r.first] = WebPointing(note: "And this", number: 2)
        pages.refresh()
        let told = await until { self.over(r)?.told.number == 2 && engine.held.count == 1 }
        XCTAssertTrue(told)
        XCTAssertTrue(v.place == nil && v.card.isHidden, "the new note is not at the old place")
        old.resume(returning: low)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(v.place == nil, "an answer about the one before")

        ahead = .seconds(1)
        answer(nil)
        let rests = await until { v.question == nil }, asked = engine.asked
        XCTAssertTrue(rests)
        v.moved()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(engine.asked, asked, "the page hangs: it is left alone")
        ahead = .seconds(3)
        let goesOn = await until { engine.asked > asked }
        XCTAssertTrue(goesOn)
    }

    /// Another size of the pane asks at once, and the card is inside of it before the answer.
    func testAnotherSizeAsksAtOnce() async throws {
        let r = try await rig(), engine = try XCTUnwrap(stub), v = try await pointed(r)
        engine.holds = true
        let free = await until { v.question != nil && engine.held.count == 1 }
        XCTAssertTrue(free)
        engine.held.removeFirst().resume(returning: spot)
        let idle = await until { v.question == nil }
        XCTAssertTrue(idle)
        v.setFrameSize(NSSize(width: 210, height: 200))
        XCTAssertTrue(v.question != nil, "not only with the timer")
        XCTAssertTrue(v.bounds.contains(v.card.frame), "\(v.card.frame)")
    }

    /// Every end while a question is on its way, right after the first answer, and with an engine that never answers.
    func testNothingIsLeftAfterAnyEnd() async throws {
        let ends: [(String, @MainActor (AgentWebPointViewTests, Rig) -> Void)] = [
            ("the tab closes", { $0.pages.close($1.first) }),
            ("the switch goes off", { t, _ in t.pages.switched(on: false) }),
            ("the window closes", { $1.win.contentView = nil }),
            ("another view of the page", { t, r in
                t.stub?.views[r.first] = NSView()
                t.stub?.points[r.first] = nil
                t.pages.refresh()
            }),
            ("Dismiss", { $0.pages.endPointing($1.first, 1) }),
        ]
        for (note, end) in ends {
            for isAnswered in [false, true] {
                let r = try await rig(), engine = try XCTUnwrap(stub)
                engine.holds = !isAnswered
                (engine.points[r.first], engine.places[r.first]) = (WebPointing(note: "Press this", number: 1), spot)
                pages.refresh()
                let ready = await until { isAnswered ? self.over(r)?.place != nil : engine.held.count == 1 && self.over(r) != nil }
                XCTAssertTrue(ready, note)
                let v = try XCTUnwrap(over(r), note)
                end(self, r)
                await gone(r, v, "\(note), answered \(isAnswered)")
                let asked = engine.asked
                engine.held.forEach { $0.resume(returning: spot) }   // late
                engine.held = []
                try await Task.sleep(for: .milliseconds(350))
                XCTAssertTrue(v.place == nil || isAnswered, "\(note): a late answer")
                XCTAssertEqual(engine.asked, asked, note)
                r.win.contentView = nil
                pages.switched(on: false)
                shown?.close()
                (shown, stub) = (nil, nil)
            }
        }
    }

    /// A late click on Dismiss does not end a newer one.
    func testDismissEndsOnlyItsOwn() async throws {
        let r = try await rig()
        try await pointed(r, 2)
        pages.endPointing(r.first, 1)
        XCTAssertEqual(pages.pages[base.paneKey("api")]?.tabs.first?.pointing?.number, 2)
    }

    // MARK: - The card

    /// Always in the page; over the part only when no side has room; whole when a side has room for all of it.
    func testThePlaceOfTheCard() {
        func size(_ width: CGFloat) -> CGSize { CGSize(width: min(width, 220), height: 24 + (9000 / min(width, 220)).rounded(.up)) }
        var over = 0, seen: Set<String> = []
        for area in [CGSize(width: 200, height: 120), CGSize(width: 320, height: 200), CGSize(width: 640, height: 480), CGSize(width: 90, height: 40)] {
            let area = CGRect(origin: .zero, size: area)
            for x in stride(from: CGFloat(0), to: area.width, by: 37) {
                for y in stride(from: CGFloat(0), to: area.height, by: 23) {
                    for part in [CGSize(width: 60, height: 20), CGSize(width: 400, height: 30), CGSize(width: 30, height: 300), CGSize(width: 900, height: 900)] {
                        let ring = CGRect(origin: CGPoint(x: x, y: y), size: part).insetBy(dx: -7, dy: -7).intersection(area)
                        let card = AgentWebPointView.cardPlace(by: ring, in: area, size: size), what = "\(ring) in \(area.size): \(card)"
                        XCTAssertTrue(area.contains(card) && card.width > 0 && card.height > 0, what)
                        let up = max(area.maxY - ring.maxY, ring.minY) - 10, side = max(area.maxX - ring.maxX, ring.minX) - 10
                        if card.intersects(ring) {
                            over += 1
                            XCTAssertTrue(up < 48 && side < 96, "\(what): there was room")
                            XCTAssertLessThanOrEqual(card.height, max(48, area.height / 2), "\(what): some of the part is free")
                        } else if card.minY >= ring.maxY { seen.insert("below") } else if card.maxY <= ring.minY { seen.insert("above") } else { seen.insert("beside") }
                        if up >= size(min(280, area.width - 12)).height { XCTAssertEqual(card.size, size(min(280, area.width - 12)), "\(what): whole") }
                    }
                }
            }
        }
        XCTAssertGreaterThan(over, 0)
        XCTAssertEqual(seen, ["below", "above", "beside"])
    }

    private static let long = String((1...40).map { "word\($0)" }.joined(separator: " ").prefix(200))

    /// The view alone over a page of `size`, with its place.
    private func alone(_ note: String, _ size: CGSize, _ place: CGRect) async throws -> AgentWebPointView {
        if stub == nil {
            shown = base.windowModel(base.store([base.session("api", .idle)]), layouts: base.layoutSuite())
            _ = try? await reply("web.open", ["url": .string("https://docs.example.test")])   // makes the engine
        }
        let engine = try XCTUnwrap(stub), id = "w-alone-\(windows.count)"
        engine.places[id] = place
        let win = PointWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        windows.append(win)
        let v = AgentWebPointView(id: id, told: WebPointing(note: note, number: windows.count), pages: pages)
        v.frame = CGRect(origin: .zero, size: size)
        win.contentView?.addSubview(v)
        let drawn = await until { v.place != nil }
        XCTAssertTrue(drawn)
        v.layoutSubtreeIfNeeded()
        base.settle(v)
        return v
    }

    /// 200 characters: whole in a pane with room, and in 200 x 120 points in a scroll view that has all of them, also with scroll bars that
    /// take room.
    func testALongNoteIsWholeOrScrolls() async throws {
        XCTAssertEqual(Self.long.count, 200)
        let wide = try await alone(Self.long, CGSize(width: 560, height: 400), spot)
        XCTAssertTrue(views(NSScrollView.self, in: wide.card).isEmpty, "whole")
        XCTAssertGreaterThan(wide.card.frame.height, 60, "it wraps")
        XCTAssertLessThanOrEqual(wide.card.frame.width, 280)
        let short = try await alone("Here", CGSize(width: 560, height: 400), spot)
        XCTAssertLessThan(short.card.frame.width, 120, "as wide as its words")

        let small = try await alone(Self.long, CGSize(width: 200, height: 120), CGRect(x: 20, y: 10, width: 60, height: 20))
        XCTAssertTrue(small.bounds.contains(small.card.frame))
        XCTAssertFalse(small.card.frame.intersects(try XCTUnwrap(small.ring)))
        let scroll = try XCTUnwrap(views(NSScrollView.self, in: small.card).first), text = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(text.frame.height, scroll.contentView.bounds.height, "there is more to scroll to")
        XCTAssertLessThanOrEqual(text.frame.width, scroll.contentView.bounds.width + 0.5, "no word is under the bar or cut")
        XCTAssertGreaterThanOrEqual(scroll.contentView.bounds.height, 14, "a line of it can be read")
    }

    /// The two lines of the ring are far from each other for any accent, so one is seen on a page of any colour.
    func testTheRingHasTwoLinesThatDiffer() async throws {
        let light = ThemePalette.load(for: try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" }))
        for (name, accent) in [("dark", ThemePalette.default.blue), ("light", light.blue), ("white", Color.white), ("black", .black), ("yellow", Color(red: 1, green: 0.9, blue: 0.2))] {
            ThemeRuntime.palette = .default
            ThemeRuntime.palette.blue = accent
            let v = try await alone("Here", CGSize(width: 400, height: 300), spot)
            let rep = try XCTUnwrap(v.bitmapImageRepForCachingDisplay(in: v.bounds))
            v.cacheDisplay(in: v.bounds, to: rep)
            let scale = CGFloat(rep.pixelsWide) / v.bounds.width, ring = try XCTUnwrap(v.ring)
            func color(_ inset: CGFloat) throws -> NSColor { try XCTUnwrap(rep.colorAt(x: Int((ring.minX + inset) * scale), y: Int(ring.midY * scale))) }
            let outer = try color(1.5), inner = try color(3.5)
            XCTAssertEqual([outer.alphaComponent, inner.alphaComponent], [1, 1], name)
            XCTAssertGreaterThanOrEqual(ThemeContrastTests.contrast(inner, on: outer), 3, name)
        }
    }

    /// PROSPER_RENDER_DIR: a picture per look: the card below and above a button, and the small pane.
    func testThePictures() async throws {
        let daylight = ThemePalette.load(for: try XCTUnwrap(ThemeVariantTests.phaseB.first { $0.title == "Daylight" }))
        for (look, palette, appearance, contrast) in [("dark", ThemePalette.default, NSAppearance.Name.darkAqua, false), ("dark-contrast", .default, .darkAqua, true),
                                                      ("light", daylight, .aqua, false), ("light-contrast", daylight, .aqua, true)] {
            (ThemeRuntime.palette, ThemeRuntime.increaseContrast) = (palette, contrast)
            let note = "Press this button to approve the change, then come back here."
            for (name, words, size, place) in [("below", note, CGSize(width: 420, height: 220), CGRect(x: 60, y: 40, width: 120, height: 32)),
                                               ("above", note, CGSize(width: 420, height: 220), CGRect(x: 240, y: 170, width: 120, height: 32)),
                                               ("small", Self.long, CGSize(width: 200, height: 120), CGRect(x: 20, y: 12, width: 70, height: 20))] {
                let v = try await alone(words, size, place), win = try XCTUnwrap(v.window), root = try XCTUnwrap(win.contentView)
                win.appearance = NSAppearance(named: appearance)
                let page = NSHostingView(rootView: ZStack(alignment: .topLeading) {
                    (look.hasPrefix("dark") ? Color(white: 0.12) : .white)
                    Text("Approve").frame(width: place.width, height: place.height).background(Color.gray.opacity(0.4)).offset(x: place.minX, y: place.minY)
                })
                page.frame = root.bounds
                root.addSubview(page, positioned: .below, relativeTo: v)
                base.settle(root)
                XCTAssertTrue(!v.card.isHidden && v.bounds.contains(v.card.frame), "\(look) \(name)")
                let rep = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                root.cacheDisplay(in: root.bounds, to: rep)
                if let folder = AgentWindowD1Tests.renderDir {
                    try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("point-\(name)-\(look).png"))
                }
            }
        }
    }

    // MARK: - On WebKit

    private nonisolated static let page = """
    <!doctype html><meta charset=utf-8><title>shop</title><style>body{margin:0;height:4000px}button{position:absolute;left:40px;top:60px;width:120px;height:30px}</style>
    <button id=b aria-label=Approve>x</button><script>var LOG=[];for(const t of ['focus','blur','mousedown','mouseup','click','keydown','wheel'])addEventListener(t,()=>LOG.push(t),true)</script>
    """

    /// The engine's `shown` is what is drawn, in front, behind another tab and with the window away; the ring follows a scroll, by the
    /// wheel at once; after Dismiss the page is nobody's and noticed nothing.
    func testOnARealPage() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let site = try server { _, done in done(.init(type: "text/html", body: Self.page)) }
        pages.makeEngine = { [unowned self] in AgentWebBlocks(self.blocks(site.proxy), host: $0) }
        let r = try await rig(site.url("/a")), page = try XCTUnwrap(pages.engine?.view(for: r.first) as? WebBlockView)
        for id in [r.first, r.second] {
            let input = try XCTUnwrap(pages.engine?.view(for: id) as? WebBlockView).input
            input.guards.add = { _ in NSObject() }
            input.guards.remove = { _ in }
            input.buttons = { 0 }
        }
        let areas = page.trackingAreas, focus = r.win.firstResponder
        func point(_ id: String) async throws -> ControlJSON? {
            guard case .object(let seen) = try await reply("web.snapshot", ["block": .string(id)]), case .array(let nodes)? = seen["nodes"] else { XCTFail("no nodes"); return nil }
            let refs = nodes.compactMap { n -> ControlJSON? in if case .object(let o) = n, o["label"] == .string("Approve") { o["ref"] } else { nil } }
            guard case .object(let o) = try await reply("web.point", ["block": .string(id), "ref": try XCTUnwrap(refs.first, "\(nodes)"), "note": .string("Press this")]) else { return nil }
            return o["shown"]
        }
        func occluded(_ seen: Bool) {
            r.win.seen = seen
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: r.win)
        }
        occluded(false)
        let away = try await point(r.first)
        XCTAssertEqual(away, .bool(false))
        XCTAssertTrue(over(r)?.place == nil && over(r)?.timer == nil, "the window is away")
        occluded(true)
        let shownFirst = try await point(r.first)
        XCTAssertEqual(shownFirst, .bool(true))
        let drawn = await until { self.over(r)?.place != nil }
        XCTAssertTrue(drawn)
        let v = try XCTUnwrap(over(r))
        XCTAssertEqual(v.place, CGRect(x: 40, y: 60, width: 120, height: 30))
        let behind = try await point(r.second)
        XCTAssertEqual(behind, .bool(false))
        XCTAssertEqual(over(r)?.id, r.first, "nothing comes to the front")
        XCTAssertEqual(pages.pages[base.paneKey("api")]?.tabs.map { $0.pointing != nil }, [true, true])

        _ = await js(page, "scrollTo(0,25)")
        let follows = await until(.seconds(5)) { v.place?.minY == 35 }
        XCTAssertTrue(follows, "\(String(describing: v.place))")
        let idle = await until { v.question == nil && v.timer != nil }
        XCTAssertTrue(idle)
        pages.scrolled(try wheel(at: page.convert(NSPoint(x: 100, y: 200), to: nil)), in: r.win)
        XCTAssertTrue(v.question != nil, "the wheel over the page asks at once")
        _ = await js(page, "scrollTo(0,2000)")
        let out = await until(.seconds(5)) { v.place == nil && v.card.isHidden }
        XCTAssertTrue(out, "out of view")
        XCTAssertTrue(pages.engine?.pointing(of: r.first) != nil, "but not over")
        _ = await js(page, "scrollTo(0,0)")
        let back = await until(.seconds(5)) { v.place?.minY == 60 }
        XCTAssertTrue(back)

        XCTAssertTrue(page.trackingAreas.count == areas.count && r.win.firstResponder === focus)
        _ = AXTreeSupport.poll(v) { $0.contains { $0.named("Dismiss") } }
        _ = try XCTUnwrap(pressable(v, "Dismiss")).perform(NSSelectorFromString("accessibilityPerformPress"))
        let ended = await until { self.pages.engine?.pointing(of: r.first) == nil }
        XCTAssertTrue(ended)
        XCTAssertTrue(pages.engine?.taking(of: r.first) == nil, "the page is not the person's")
        await gone(r, v)
        let log = await js(page, "LOG.join()")
        XCTAssertEqual(log, "")
        XCTAssertTrue(r.win.firstResponder === focus)
    }

    /// A built wheel event at a place of the window; it has no window, so its place is the screen's.
    private func wheel(at place: NSPoint) throws -> NSEvent {
        let e = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -10, wheel2: 0, wheel3: 0))
        e.location = .zero
        let top = try XCTUnwrap(NSEvent(cgEvent: e)).locationInWindow
        e.location = CGPoint(x: place.x - top.x, y: top.y - place.y)
        let event = try XCTUnwrap(NSEvent(cgEvent: e))
        XCTAssertEqual(event.locationInWindow.y, place.y, accuracy: 1)
        return event
    }
}
