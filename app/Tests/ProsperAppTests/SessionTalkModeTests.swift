import AppKit
import ProsperCore
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH
@testable import ProsperExtensions

/// #2884: the launcher's Sessions mode. Sessions made here, dch a recorder that must stay silent, the launcher's panel
/// never on screen, its close and the window it opens recorders.
@MainActor
final class SessionTalkModeTests: XCTestCase {

    typealias Page = SessionTalkPage

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [[String]] = []
        func add(_ args: [String]) { lock.withLock { list.append(args) } }
        var all: [[String]] { lock.withLock { list } }
    }
    private let calls = Calls()
    private var controller: AgentIslandController!

    override func setUp() async throws {
        let calls = calls
        let c = AgentIslandController()
        c.showsPanel = false
        c.monitorClicks = { _ in nil }
        c.controlDch = { calls.add(["which dch"]); return nil }
        c.controlEnv = { ["DCH_SOCKET_DIR": $0] }
        c.readHistory = { _, _ in [] }
        c.historyDirs = { [] }
        c.runner = DchActionRunner(launch: { _, args, _, _, _, _ in calls.add(args); return (0, Data()) }, signal: { _ in })
        c.store = AgentIslandStore(geometry: AgentIslandGeometry.make(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32), safeTop: 32))
        controller = c
        let was = (CommandRouter.sessionTalk, CommandRouter.registry)
        CommandRouter.sessionTalk = SessionTalkRunner { c }
        CommandRouter.registry = nil
        addTeardownBlock { @MainActor in (CommandRouter.sessionTalk, CommandRouter.registry) = was }
    }

    override func tearDown() async throws { controller = nil }

    private func s(_ name: String, _ state: AgentState = .idle, title: String = "", reason: String? = nil, questions: Int? = nil,
                   fresh: Bool = true) -> AgentSession {
        SessionTalkAnswerTests.session(name, state, dir: "/d", title: title, ago: SessionTalkAnswerTests.now - Date().timeIntervalSince1970 + 370,
                                       reason: reason, questions: questions, fresh: fresh)
    }
    private func key(_ name: String) -> AgentSessionKey { AgentSessionKey(dir: "/d", name: name) }
    private func list(_ all: AgentSession...) { controller.store?.sessions = all }
    private func page(_ text: String) -> Page { Page.make(text, runner: CommandRouter.sessionTalk) }

    private func settle(_ seconds: TimeInterval = 10, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }
    private func shownPage(_ m: RunnerModel) -> Page? { if case .sessions(let p) = m.outcome { p } else { nil } }

    /// The launcher in the mode with `text` in the field and its page there.
    private func launcher(_ text: String = "") -> (panel: RunnerPanel, opened: () -> [AgentSessionKey], closed: () -> Int) {
        final class Seen { var opened: [AgentSessionKey] = [], closed = 0 }
        let seen = Seen(), rp = RunnerPanel(), p = rp.panel
        addTeardownBlock { MainActor.assumeIsolated { p.contentView = NSView() } }
        rp.onScreen = { _ in }
        rp.offScreen = { _ in seen.closed += 1 }
        rp.showSession = { seen.opened.append($0) }
        rp.model.talk.uptime = { 0 }   // a card never settles here: SessionTalkSendTests sends
        rp.model.talk.announce = { _ in }
        rp.model.enterCommandMode(ModeTrigger.sessions.mode)
        type(text, rp.model)
        settle { self.shownPage(rp.model)?.text == text }
        XCTAssertEqual(shownPage(rp.model)?.text, text)
        return (rp, { seen.opened }, { seen.closed })
    }
    private func type(_ text: String, _ m: RunnerModel) {
        m.input = text
        m.inputChanged()
    }

    // MARK: 1. The prefix

    func testThePrefixLocksTheMode() {
        for typed in ["s ", "S "] {
            XCTAssertEqual(ModeTrigger.resolve(typed)?.mode, ModeTrigger.sessions.mode)
            XCTAssertEqual(ModeTrigger.resolve(typed)?.stripped, "")
        }
        XCTAssertEqual(ModeTrigger.resolve("s what failed")?.stripped, "what failed")
        for other in ["s", "ss x", "sn x", "sc x", "status"] { XCTAssertTrue(ModeTrigger.resolve(other) == nil, other) }
        XCTAssertEqual(ModeTrigger.sessions.mode.title, "Sessions")
        XCTAssertEqual(ModeTrigger.sessions.mode.placeholder, "What waits on me? Tell dobby to \u{2026}")
        XCTAssertTrue(ModeTrigger.match("s x") == nil, "not one of those that win over extensions")
        XCTAssertEqual(ModeTrigger.resolve("g x")?.mode, ModeTrigger.match("g x")?.mode)
    }

    private func registry(_ command: String) throws -> ExtensionRegistry {
        let root = tempDir("sessions-prefix")
        let dir = root.appendingPathComponent("mine", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try """
        [extension]
        id = "com.test.mine"
        name = "mine"
        title = "Mine"
        description = "a prefix of its own"
        version = "1.0.0"
        author = "test"
        system = true

        [extension.host]
        min_version = "2.0.0"
        api_level = 1

        [extension.entry]
        main = "init.lua"

        [[contributes.commands]]
        id = "mine.run"
        title = "Mine"
        mode = "no-view"
        \(command)
        """.write(to: dir.appendingPathComponent("extension.toml"), atomically: true, encoding: .utf8)
        try "".write(to: dir.appendingPathComponent("init.lua"), atomically: true, encoding: .utf8)
        let r = ExtensionRegistry(systemDir: root, userDir: tempDir("sessions-prefix-user"), defaults: scratchDefaults("sessions-prefix"))
        r.discover()
        XCTAssertTrue(r.command(id: "mine.run") != nil, command)
        return r
    }

    func testAnExtensionThatHasThePrefixKeepsIt() throws {
        for (command, locks) in [("prefix = \"s \"", true), ("prefix = \"s log \"", false), ("match = \"^s( |$)\"", false)] {
            let r = try registry(command)
            CommandRouter.registry = r
            let got = ModeTrigger.resolve("s ")?.mode
            if locks { XCTAssertEqual(got?.title, "Mine") } else { XCTAssertTrue(got == nil, command) }
            try r.setEnabled(false, id: "com.test.mine")
            XCTAssertEqual(ModeTrigger.resolve("s ")?.mode, ModeTrigger.sessions.mode, "off: \(command)")
        }
        CommandRouter.registry = try registry("match = \".\"")
        XCTAssertEqual(ModeTrigger.resolve("s ")?.mode, ModeTrigger.sessions.mode, "a match for any text is not for \"s \"")
    }

    func testAQuicklinkNamedSKeepsItsWords() {
        let d = Preferences.defaults, name = "ext.com.prosper.quicklinks.links"
        nonisolated(unsafe) let was = d.object(forKey: name)
        d.set(#"{"s":"https://example.com/?q={query}"}"#, forKey: name)
        addTeardownBlock { @MainActor in
            if let was { Preferences.defaults.set(was, forKey: name) } else { Preferences.defaults.removeObject(forKey: name) }
        }
        XCTAssertTrue(ModeTrigger.resolve("s words") == nil)
    }

    func testNoShippedExtensionIsShadowed() {
        let shipped = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/Resources/extensions", isDirectory: true)
        let r = ExtensionRegistry(systemDir: shipped, userDir: tempDir("sessions-shipped"), defaults: scratchDefaults("sessions-shipped"))
        r.discover()
        CommandRouter.registry = r
        let triggers = r.modeTriggers()
        XCTAssertGreaterThan(triggers.count, 10)
        XCTAssertTrue(triggers.contains { $0.prefix == "ss " })
        for t in triggers {
            guard case .ext(let id, _, _, _)? = ModeTrigger.resolve(t.prefix)?.mode else { XCTFail(t.prefix); continue }
            XCTAssertEqual(id, t.commandID, t.prefix)
        }
        XCTAssertEqual(ModeTrigger.resolve("s ")?.mode, ModeTrigger.sessions.mode)
    }

    // MARK: 2. Questions

    func testTheEmptyFieldAsksWhatWaits() {
        list(s("n1", .blocked, title: "api", reason: "Which database?", questions: 2), s("web", .done, fresh: false), s("busy", .working))
        let m = launcher().panel.model, p = shownPage(m)
        XCTAssertEqual(p?.summary, "1 waits on you \u{B7} 1 finished \u{B7} +2 open questions")
        XCTAssertEqual(p?.sections.map(\.title), ["Waiting", "Finished"])
        XCTAssertEqual(p?.rows.map(\.act), [.open(key("n1")), .open(key("web"))])
        XCTAssertEqual(p?.rows.first?.text, "Which database? \u{B7} +2 open questions")
        XCTAssertEqual(p?.rows.map(\.old), [false, true])
        XCTAssertEqual(p?.footer, SessionTalkAnswer.otherMacsText)
        XCTAssertEqual(m.selectedIndex, 0)
        XCTAssertEqual(page("What is running?").rows.map(\.act), [.open(key("busy"))])
        XCTAssertEqual(page("what failed").summary, "No errors")
        XCTAssertEqual(page("who finished").sections.map(\.title), ["Finished"])
        XCTAssertEqual(p?.rows.last?.spoken.hasSuffix(SessionTalkAnswer.oldText), true)
        XCTAssertEqual(p?.rows.first?.spoken.hasPrefix("api, Which database?"), true)
    }

    func testAgentIslandOffIsOneLineForEverySentence() {
        controller.store = nil
        for text in ["", "what failed", "tell api to rest", "open api", "nonsense"] {
            let p = page(text)
            XCTAssertEqual(p.summary, ControlSessions.islandOff)
            XCTAssertTrue(p.rows.isEmpty && p.notes.isEmpty && p.order == nil, text)
        }
    }

    func testEnterOpensTheSessionAndTheLauncherForgets() {
        list(s("api", .blocked, reason: "Which database?"), s("web", .blocked))
        let l = launcher()
        l.panel.model.selectedIndex = 1
        l.panel.view.commitSelected()
        XCTAssertEqual(l.opened(), [key("web")])
        XCTAssertEqual(l.closed(), 1)
        XCTAssertTrue(l.panel.model.outcome == nil)
        XCTAssertEqual(l.panel.model.mode, .universal)
    }

    func testASessionThatEndedIsNotOpened() {
        list(s("api", .blocked), s("web", .blocked))
        let l = launcher()
        list(s("web", .blocked))
        l.panel.view.commitSelected()
        XCTAssertEqual(l.opened(), [])
        XCTAssertEqual(shownPage(l.panel.model)?.rows.map(\.act), [.open(key("web"))])
        XCTAssertEqual(l.panel.model.selectedIndex, -1)
    }

    // MARK: 3. Names

    func testAListToPickFromHasNothingSelectedAndAPickGoesOn() {
        list(s("n1", title: "api"), s("n2", title: "api"))
        let l = launcher("tell api to rest"), m = l.panel.model
        XCTAssertEqual(shownPage(m)?.rows.count, 2)
        XCTAssertEqual(m.selectedIndex, -1)
        l.panel.view.commitSelected()
        XCTAssertEqual(shownPage(m)?.rows.count, 2, "Enter chose nobody")
        XCTAssertEqual(shownPage(m)?.rows.first?.text, "n1 \u{B7} /Users/example/api \u{B7} \u{201C}rest\u{201D}")
        m.selectedIndex = 1
        l.panel.view.commitSelected()
        XCTAssertEqual(shownPage(m)?.order, .message(.sessions([key("n2")]), words: "rest"))
        m.refreshSessions()
        XCTAssertEqual(shownPage(m)?.order, .message(.sessions([key("n2")]), words: "rest"), "the pick stays while the list moves")
        list(s("n1", title: "api"), s("n2", title: "api"), s("n3", title: "api"))
        m.refreshSessions()
        XCTAssertEqual(shownPage(m)?.order, .message(.sessions([key("n2")]), words: "rest"))
        XCTAssertEqual(l.opened(), [])
        XCTAssertEqual(calls.all, [])
    }

    func testANameNobodyHasOffersTheNearOnesAndAPickGoesOn() {
        list(s("dobby"), s("web"))
        let l = launcher("tell dolby to rest"), m = l.panel.model
        XCTAssertEqual(shownPage(m)?.summary, "No session called \u{201C}dolby\u{201D}")
        XCTAssertEqual(shownPage(m)?.rows.map(\.act), [.heard(key("dobby"), said: "dolby")])
        XCTAssertEqual(m.selectedIndex, -1)
        m.selectedIndex = 0
        l.panel.view.commitSelected()
        XCTAssertEqual(shownPage(m)?.order, .message(.sessions([key("dobby")]), words: "rest"))

        let both = page("tell dobby and dolby to rest").after(.heard(key("dobby"), said: "dolby"), runner: CommandRouter.sessionTalk)
        XCTAssertEqual(both.order, .message(.sessions([key("dobby")]), words: "rest"), "one session, once")
        XCTAssertTrue(page("tell xylophone to rest").rows.isEmpty)
    }

    func testOpenNameOpensItOnEnterOnly() {
        list(s("dobby"), s("web"))
        let l = launcher("open web")
        XCTAssertEqual(l.opened(), [], "typing opens nothing")
        XCTAssertEqual(l.panel.model.selectedIndex, 0)
        l.panel.view.commitSelected()
        XCTAssertEqual(l.opened(), [key("web")])

        let near = launcher("open dolby")
        near.panel.model.selectedIndex = 0
        near.panel.view.commitSelected()
        XCTAssertEqual(near.opened(), [key("dobby")])
    }

    func testWhatIsNotUnderstoodGivesThreeSentencesAndNoRow() {
        list(s("api"))
        let l = launcher("make me a sandwich"), p = shownPage(l.panel.model)
        XCTAssertEqual(p?.summary, "I did not understand")
        XCTAssertEqual(p?.notes.count, 3)
        XCTAssertEqual(p?.rows.count, 0)
        for sentence in Page.examples {
            guard case .answer = SessionTalkPhrase.read(sentence, names: []) else { XCTFail(sentence); continue }
        }
        l.panel.view.commitSelected()
        XCTAssertEqual(l.closed(), 0)
    }

    // MARK: 4 and 6. Nothing goes out

    func testAMessageOrAStopIsOnlySaid() {
        list(s("api"), s("web"))
        for (text, says) in [("tell api to run the tests", "Tell api: \u{201C}run the tests\u{201D}"), ("stop api", "Stop api"),
                             ("tell all to rest", "Tell all sessions: \u{201C}rest\u{201D}"), ("stop api and web", "Stop api, web")] {
            let l = launcher(text), p = shownPage(l.panel.model)
            XCTAssertEqual(p?.summary, says)
            XCTAssertEqual(p?.notes, [])
            XCTAssertEqual(p?.rows.count, 0)
            XCTAssertTrue(p?.order != nil && p?.card != nil)
            l.panel.view.commitSelected()
            XCTAssertEqual(l.closed(), 0, "Enter does nothing")
        }
        XCTAssertEqual(calls.all, [])
    }

    func testTypingAnySentenceAsksNothingOfDch() async {
        list(s("api"), s("web", .blocked, reason: "Which?"), s("n1", title: "qa"), s("n2", title: "qa"))
        for sentence in ["", "what waits on me", "what failed", "what is done", "status", "tell api to rest", "tell api: rest",
                         "ask api to rest", "tell api and web to rest", "tell all to rest", "stop api", "tell api to stop", "stop all",
                         "open api", "show web", "stop qa", "tell aqi to rest", "yes", "nonsense"] {
            for end in 0...sentence.count {
                let out = await CommandRouter.run(String(sentence.prefix(end)), mode: ModeTrigger.sessions.mode)
                guard case .sessions = out else { XCTFail(sentence); continue }
                XCTAssertEqual(out.copyText, "")
            }
        }
        XCTAssertEqual(calls.all, [], "no send, no stop, no dch")
    }

    // MARK: 5. Enter and older words

    func testEnterOnARowOfOlderWordsDoesNothing() {
        list(s("api", .blocked), s("web", .blocked))
        let l = launcher(), m = l.panel.model
        type("open web", m)   // inside the 0.25 s: the old page still stands
        XCTAssertEqual(shownPage(m)?.text, "")
        XCTAssertEqual(m.selectedIndex, -1)
        l.panel.view.commitSelected()
        m.selectedIndex = 0   // an arrow in that time
        l.panel.view.commitSelected()
        XCTAssertTrue(m.sessionsAct(.open(key("api"))) == nil, "nor a click")
        XCTAssertEqual(l.opened(), [])
        XCTAssertEqual(l.closed(), 0)
        settle { self.shownPage(m)?.text == "open web" }
        l.panel.view.commitSelected()
        XCTAssertEqual(l.opened(), [key("web")])
    }

    func testTheLaunchersOwnResultDoesNotTakeAnEnterMeantForTheMode() {
        let l = launcher(), m = l.panel.model
        m.exitMode()
        m.outcome = .ext(kind: "old", value: "old words", detail: "")
        type("s ", m)
        XCTAssertEqual(m.mode, ModeTrigger.sessions.mode)
        XCTAssertTrue(m.outcome == nil)
        l.panel.view.commitSelected()
        XCTAssertEqual(l.closed(), 0)
    }

    func testTheLaunchersLateResultDoesNotLandInTheMode() {
        list(s("api", .blocked))
        let m = launcher().panel.model
        m.exitMode()
        m.input = "s"
        m.rerun()   // on its way
        type("s ", m)
        m.inputChanged()   // what the field does after the prefix is gone
        settle { m.outcome != nil }
        XCTAssertTrue(shownPage(m) != nil, "the first thing shown is the mode's own")
    }

    func testBackspaceOnTheEmptyFieldLeavesTheMode() {
        list(s("api", .blocked))
        let m = launcher().panel.model
        m.exitMode()
        XCTAssertEqual(m.mode, .universal)
        XCTAssertTrue(m.outcome == nil)
        XCTAssertFalse(m.refreshSessions(), "and it is no longer followed")
        XCTAssertTrue(m.outcome == nil)
    }

    func testClosedInTheMiddleNothingComesBack() {
        list(s("api", .blocked, reason: "Which database?"))
        let l = launcher(), m = l.panel.model
        type("what is running", m)
        l.panel.dismiss()
        XCTAssertEqual(m.input, "")
        settle(0.6) { m.outcome != nil }
        XCTAssertTrue(m.outcome == nil)
    }

    // MARK: 7. The list moves

    func testTheAnswerFollowsAndTheSelectionStaysOnItsSessionOrGoes() {
        list(s("api", .blocked), s("web", .blocked), s("qa", .working))
        let m = launcher().panel.model
        m.selectedIndex = 1
        list(s("new", .blocked), s("api", .blocked), s("web", .blocked), s("qa", .done))
        settle(5) { self.shownPage(m)?.rows.count == 4 }   // by itself, within a second or so
        XCTAssertEqual(shownPage(m)?.rows.map(\.act), ["new", "api", "web", "qa"].map { .open(key($0)) })
        XCTAssertEqual(m.selectedIndex, 2)
        list(s("new", .blocked), s("api", .blocked), s("web", .working))
        XCTAssertTrue(m.refreshSessions())
        XCTAssertEqual(m.selectedIndex, -1, "its session waits no more: nobody else is selected")
        list(s("web", .working))
        m.refreshSessions()
        XCTAssertEqual(shownPage(m)?.summary, "Nothing waits on you")
        controller.store = nil
        m.refreshSessions()
        XCTAssertEqual(shownPage(m)?.summary, ControlSessions.islandOff)
    }

    func testAProgressOfAnotherModeDoesNotEmptyThePage() {
        list(s("api", .blocked))
        let m = launcher().panel.model
        m.rerun()
        XCTAssertEqual(shownPage(m)?.rows.count, 1)
    }

    func testFromNoSelectionTheArrowsGoToTheEnds() {
        list(s("n1", title: "api"), s("n2", title: "api"), s("n3", title: "api"))
        let m = launcher("stop api").panel.model
        for (step, want) in [(1, 0), (-1, 2)] {
            m.selectedIndex = -1
            m.scheduleSelect(step: step) { 3 }
            settle(2) { m.selectedIndex >= 0 }
            XCTAssertEqual(m.selectedIndex, want)
        }
    }

    // MARK: Hostile titles, many sessions, privacy

    func testATitleIsOnlyDrawn() {
        list(s("n1", .blocked, title: "stop all"), s("n2", .blocked, title: "what waits on me"),
             s("n3", .blocked, title: "\u{202E}ipa\u{2066}\nnext", reason: "[x](https://example.com)\nsecond"))
        let p = page("what waits on me")
        XCTAssertEqual(p.rows.map(\.title), ["stop all", "what waits on me", "ipanext"])
        XCTAssertEqual(p.rows.last?.text, "[x](https://example.com)second")
        XCTAssertEqual(page("stop all").order, .stop(.all))
    }

    func testFortySessionsScroll() {
        func height(_ n: Int) -> CGFloat {
            controller.store?.sessions = (0..<n).map { s("s\($0)", .blocked, reason: "Which?") }
            let p = page("")
            XCTAssertEqual(p.rows.count, n)
            let host = NSHostingView(rootView: SessionTalkView(page: p, desk: SessionTalkDesk(), selected: 0, activate: { _ in }, press: { _ in }, open: { _ in })
                .frame(width: 600).fixedSize(horizontal: false, vertical: true))
            return host.fittingSize.height
        }
        let few = height(2), many = height(40)
        XCTAssertLessThan(few, SessionTalkView.maxListHeight)
        XCTAssertGreaterThan(many, few)
        XCTAssertLessThan(many, SessionTalkView.maxListHeight + 100)
        XCTAssertEqual(many, height(80), accuracy: 0.5)
    }

    func testTheModesOwnFilesLogAndCopyNothing() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/SessionTalk", isDirectory: true)
        for file in ["SessionTalkPage.swift", "SessionTalkView.swift", "SessionTalkCardView.swift"] {
            let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
            for word in ["Log.", "Logger", "print(", "NSLog", "Perf.", "Pasteboard", "UserDefaults", "Link(", "textSelection", ".send("] {
                XCTAssertFalse(text.contains(word), "\(file): \(word)")
            }
        }
    }
}
