import AppKit
import ProsperControl
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperEngineKernel
@testable import ProsperWebBlock

/// #3622: the question over a page, in the real browser pane on the stub engine. No window is on screen, no event is sent or posted,
/// and nothing reads this Mac's own accessibility settings.
@MainActor final class AgentWebQuestionTests: XCTestCase {
    private let base = AgentWindowD1Tests()
    private var pages: AgentWebPages { AgentWebPages.shared }
    private var stub: StubEngine?, shown: AgentWindowModel?, windows: [NSWindow] = [], said: [String] = []
    private var restore: [@MainActor () -> Void] = []

    override func setUp() async throws {
        _ = ThemeStore.shared
        let was = (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen, ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale)
        let look = (ThemeRuntime.palette, ThemeRuntime.increaseContrast), announce = RecorderView.announce
        restore = [{
            (AgentWebPages.shared, ControlSessions.model, ControlSessions.windowOpen) = (was.0, was.1, was.2)
            (ControlSessions.islandStore, AgentPaneLayout.splitsEnabled, ThemeRuntime.scale) = (was.3, was.4, was.5)
            (ThemeRuntime.palette, ThemeRuntime.increaseContrast) = look
            RecorderView.announce = announce
            AgentPaneArea.probe = nil
        }]
        AgentPaneLayout.splitsEnabled = true
        (ThemeRuntime.scale, ThemeRuntime.palette, ThemeRuntime.increaseContrast) = (1, .default, false)
        (stub, shown, windows, said) = (nil, nil, [], [])
        RecorderView.announce = { [unowned self] in self.said.append($0) }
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
        pages.engine?.closeAll()
        windows.forEach { $0.contentView = nil }
        windows = []
        shown?.close()
        shown = nil
        restore.forEach { $0() }
        restore = []
    }

    private func open() async throws -> String {
        var r = ControlRegistry.standard()
        r.from = "api"
        guard case .string(let id) = try await XCTUnwrap(r.commands["web.open"]?.runAsync)(r, ["url": .string("https://login.example.test/a")]) else { throw ControlError("no block") }
        return id
    }

    /// Two pages of "api" in its browser pane, the first in front.
    private func opened() async throws -> (m: AgentWindowModel, pane: UUID, first: String, second: String) {
        let m = base.windowModel(base.store([base.session("api", .idle)]), layouts: base.layoutSuite())
        _ = base.splitTerminals(m)
        m.paneArea = AgentWindowD1Tests.wideArea
        m.adopt(base.paneLayout([base.paneTarget("api")]))
        m.setVisible(true)
        shown = m
        pages.attach(m)
        let first = try await open(), second = try await open()
        return (m, try XCTUnwrap(m.layout.pane(showing: .web(dir: "/tmp/dch-test", name: "api"))), first, second)
    }

    private func hosted(_ m: AgentWindowModel, _ pane: UUID, _ size: CGSize, reduced: Bool = true) -> (NSWindow, NSView) {
        let (win, host) = AXTreeSupport.hosted(AgentWebPane(pages: pages, model: m, pane: pane, session: base.paneKey("api"), title: "api", ended: false, focused: false, compact: true)
            .environment(\.agentPaneID, pane).environment(\._accessibilityReduceMotion, reduced), size)
        windows.append(win)
        return (win, host)
    }

    private func pressable(_ e: Any, _ label: String, depth: Int = 0) -> NSObject? {
        guard depth < 60, let o = e as? NSObject else { return nil }
        if o.responds(to: Selector(("accessibilityLabel"))), o.value(forKey: "accessibilityLabel") as? String == label,
           o.responds(to: NSSelectorFromString("accessibilityPerformPress")) { return o }
        for k in o.value(forKey: "accessibilityChildren") as? [Any] ?? [] { if let found = pressable(k, label, depth: depth + 1) { return found } }
        return nil
    }

    private static let long = (0..<12).map { "part\($0)-of-a-name" }.joined(separator: ".") + ".example.test"

    /// Over the top edge of the page, whole in the smallest pane too, in both themes, and the page under it stays where it is.
    func testTheLook() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let (m, pane, first, _) = try await opened(), themes = (ThemeRuntime.palette, try ProcessThreadsPageTests.theme("daylight"))
        var number = 0
        for size in [PaneLayout.minimumPane, CGSize(width: 560, height: 460), CGSize(width: 1100, height: 600)] {
            for isDark in [true, false] {
                for host in ["login.example.test", Self.long] {
                    for reduced in [true, false] {
                        number += 1
                        let what = "\(size) dark \(isDark) \(host.count) \(reduced)", question = WebQuestion(number: number, host: host)
                        ThemeRuntime.palette = isDark ? themes.0 : themes.1
                        stub?.questions = [:]
                        pages.refresh()
                        var frames: [String: CGRect] = [:]
                        AgentPaneArea.probe = { frames[$0] = $2 }
                        let (win, view) = hosted(m, pane, size, reduced: reduced), focus = win.firstResponder
                        let without = AXTreeSupport.poll(view) { $0.contains { $0.named(AgentWebAsk.help) } }, page = stub?.views[first]
                        XCTAssertFalse(without.contains { $0.named("Allow") }, what)
                        let place = page?.frame
                        stub?.questions[first] = question
                        pages.refresh()
                        let tree = AXTreeSupport.poll(view) { $0.contains { $0.named("Allow") } }
                        XCTAssertTrue(tree.contains { $0.reads(AgentWebQuestions.sentence(question)) }, what)
                        XCTAssertTrue(tree.contains { $0.named("Don\u{2019}t Allow") && $0.role == "AXButton" } && tree.contains { $0.named("Allow") && $0.role == "AXButton" }, what)
                        let bar = frames["webQuestion"] ?? .null, pane = frames["web"] ?? .null
                        XCTAssertTrue(pane.insetBy(dx: -0.5, dy: -0.5).contains(bar), "\(what): \(bar) in \(pane)")
                        XCTAssertEqual(bar.width, size.width, accuracy: 1, what)
                        if size.width > 1000, host.count < 64 { XCTAssertLessThan(bar.height, 45, "\(what): one line") }
                        XCTAssertEqual(page?.frame, place, "\(what): the page stays")
                        XCTAssertTrue(win.firstResponder === focus, what)
                        win.contentView = nil
                    }
                }
            }
        }
    }

    /// #3704: the other question is as whole as the first, and one line in a wide pane.
    func testTheQuestionAboutASiteASignInLedTo() async throws {
        XCTAssertEqual(AgentWebQuestions.sentence(WebQuestion(number: 1, host: "www.x.test", isHeld: true)), "You signed in, and it led to www.x.test. May Claude read and use it?")
        let off = AXTreeSupport.axOn()
        defer { off() }
        let (m, pane, first, _) = try await opened()
        var number = 20
        for size in [PaneLayout.minimumPane, CGSize(width: 1100, height: 600)] {
            for host in ["login.example.test", Self.long] {
                number += 1
                let question = WebQuestion(number: number, host: host, isHeld: true), what = "\(size) \(host.count)"
                stub?.questions = [first: question]
                pages.refresh()
                var frames: [String: CGRect] = [:]
                AgentPaneArea.probe = { frames[$0] = $2 }
                let (win, view) = hosted(m, pane, size, reduced: true), tree = AXTreeSupport.poll(view) { $0.contains { $0.named("Allow") } }
                XCTAssertTrue(tree.contains { $0.reads(AgentWebQuestions.sentence(question)) }, what)
                let bar = frames["webQuestion"] ?? .null, around = frames["web"] ?? .null
                XCTAssertTrue(around.insetBy(dx: -0.5, dy: -0.5).contains(bar), "\(what): \(bar) in \(around)")
                if size.width > 1000, host.count < 64 { XCTAssertLessThan(bar.height, 45, "\(what): one line") }
                win.contentView = nil
            }
        }
    }

    /// Nothing that is pressed in the first half second counts, and a question that came back on screen is a new one in that.
    func testTheFirstHalfSecondAndTheAnswers() async throws {
        let off = AXTreeSupport.axOn()
        defer { off() }
        let (m, pane, first, _) = try await opened(), engine = try XCTUnwrap(stub), now = ContinuousClock.now
        var later = Duration.zero
        pages.questions.clock = { now + later }
        let question = WebQuestion(number: 7, host: "login.example.test")
        pages.answer(question, true, of: first)
        XCTAssertEqual(engine.answered, [], "never on screen")
        engine.questions[first] = question
        pages.refresh()
        let (_, view) = hosted(m, pane, CGSize(width: 560, height: 460))
        func press(_ label: String, line: UInt = #line) throws {
            _ = AXTreeSupport.poll(view) { $0.contains { $0.named(label) } }
            _ = try XCTUnwrap(pressable(view, label), line: line).perform(NSSelectorFromString("accessibilityPerformPress"))
        }
        try press("Allow")
        later = .milliseconds(499)
        try press("Allow")
        try press("Don\u{2019}t Allow")
        XCTAssertEqual(engine.answered, [])
        later = .milliseconds(500)
        try press("Allow")
        XCTAssertEqual(engine.answered, ["7 true \(first)"])
        XCTAssertNil(pages.pages[base.paneKey("api")]?.tabs.first?.question)

        engine.questions[first] = WebQuestion(number: 8, host: "login.example.test")
        pages.refresh()
        try press("Don\u{2019}t Allow")
        XCTAssertEqual(engine.answered.count, 1, "the next one counts anew")
        later = .seconds(2)
        try press("Don\u{2019}t Allow")
        XCTAssertEqual(engine.answered.last, "8 false \(first)")
        pages.questions.appears(9, true)
        later = .seconds(4)
        pages.questions.appears(9, false)
        XCTAssertFalse(pages.questions.hears(9), "not on screen")
    }

    /// The globe says that somebody waits, a tab behind has a mark, and VoiceOver hears of it once.
    func testAPageNobodySeesAndTheWords() async throws {
        let (_, _, first, second) = try await opened(), engine = try XCTUnwrap(stub), key = base.paneKey("api")
        XCTAssertEqual(pages.holder.waiting, [])
        engine.questions[second] = WebQuestion(number: 3, host: "login.example.test")
        pages.refresh()
        pages.refresh()
        XCTAssertEqual(pages.holder.waiting, [key])
        XCTAssertEqual(said, ["Claude wants to press and type on login.example.test, where you signed in."])
        let tab = try XCTUnwrap(pages.pages[key]?.tabs.last)
        XCTAssertEqual(AgentWebPane.spoken("Page", tab, front: false), "Page, Claude asks you")
        XCTAssertEqual(AgentWebPane.spoken("Page", tab), "Page")
        engine.questions[second] = nil
        pages.refresh()
        XCTAssertEqual(pages.holder.waiting, [])

        // The way back after a no.
        XCTAssertFalse(pages.pages[key]?.tabs.first.map(AgentWebTabItem.of)?.contains { $0.verb == .allow } ?? true)
        engine.refused[first] = "login.example.test"
        pages.refresh()
        let item = try XCTUnwrap(pages.pages[key]?.tabs.first.map(AgentWebTabItem.of)?.first { $0.verb == .allow })
        XCTAssertEqual(item.title, "Allow Claude on This Site")
        pages.choose(item, for: first)
        XCTAssertEqual(engine.answered, ["allow login.example.test \(first)"])
        XCTAssertNil(pages.pages[key]?.tabs.first?.refusedHost)
    }

    func testTheHostIsShownCleanAndCutInTheMiddle() {
        XCTAssertEqual(AgentWebQuestions.shown("login.example.test"), "login.example.test")
        XCTAssertEqual(AgentWebQuestions.shown("lo\u{202E}gin.exa\u{200B}mple.test"), "login.example.test")
        let cut = AgentWebQuestions.shown(Self.long)
        XCTAssertEqual(cut.count, 64)
        XCTAssertTrue(cut.hasPrefix("part0-of-a-name") && cut.hasSuffix(".example.test") && cut.contains("\u{2026}"), cut)
    }

    /// The small Allow in the line over the page, beside Give Back.
    func testTheSmallAllow() {
        let off = AXTreeSupport.axOn()
        defer { off() }
        for (host, count) in [(nil, 0), ("login.example.test", 1)] as [(String?, Int)] {
            var tab = AgentWebPages.Tab(id: "w-1", state: StubEngine.state("Docs"), opensStrict: false)
            (tab.sharing, tab.isTaken, tab.refusedHost) = (.agents, true, host)
            let (win, view) = AXTreeSupport.hosted(AgentWebLine(pages: pages, tab: tab, draft: nil, ended: false).environment(\.agentPaneID, UUID()), CGSize(width: 900, height: 40))
            defer { win.contentView = nil }
            let tree = AXTreeSupport.poll(view) { $0.contains { $0.named(AgentWebAsk.help) } }
            XCTAssertEqual(tree.filter { $0.named("Allow Claude on This Site") && $0.role == "AXButton" }.count, count)
        }
    }
}
