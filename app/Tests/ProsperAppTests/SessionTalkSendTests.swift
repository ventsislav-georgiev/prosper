import AppKit
import ProsperCore
import ProsperLauncher
import ProsperShortcuts
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import ProsperDCH

/// #2885: a card in the launcher until dch has answered. dch is a recorder, the clock and VoiceOver are seams, the
/// launcher's panel is never on screen.
@MainActor
final class SessionTalkSendTests: XCTestCase {

    /// Records each argv and prints `out`; with `steps`, each line and the end wait for one.
    private final class Proc: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        var out: [String] = []
        var steps: DispatchSemaphore?
        var args: [[String]] { lock.withLock { calls } }
        func reset() { lock.withLock { calls = [] } }
        func runner() -> DchActionRunner {
            DchActionRunner(launch: { _, args, _, _, onPid, onOutput in
                self.lock.withLock { self.calls.append(args) }
                onPid(4242)
                var all = Data()
                for line in self.out {
                    _ = self.steps?.wait(timeout: .now() + 20)
                    all += Data(line.utf8)
                    onOutput(Data(line.utf8))
                }
                _ = self.steps?.wait(timeout: .now() + 20)
                return (0, all)
            }, signal: { _ in })
        }
    }

    private struct Launcher {
        let panel: RunnerPanel, opened: () -> [AgentSessionKey]
        @MainActor var model: RunnerModel { panel.model }
        @MainActor var desk: SessionTalkDesk { panel.model.talk }
        @MainActor var page: SessionTalkPage? { if case .sessions(let p) = model.outcome { p } else { nil } }
        @MainActor var card: SessionTalkCard? { page?.card }
        @MainActor func enter() { panel.view.commitSelected() }
    }

    private let proc = Proc()
    private var controller: AgentIslandController!
    private var time: TimeInterval = 100
    private var told: [String] = []

    override func setUp() async throws {
        let c = AgentIslandController(), dch = DchCommand.Binary(path: "/fake/dch", version: [1, 299, 1])
        c.showsPanel = false
        c.monitorClicks = { _ in nil }
        c.controlDch = { dch }
        c.controlEnv = { ["DCH_SOCKET_DIR": $0] }
        c.readHistory = { _, _ in [] }
        c.historyDirs = { [] }
        c.runner = proc.runner()
        let store = AgentIslandStore(geometry: AgentIslandGeometry.make(
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982), visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 950),
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32), safeTop: 32))
        store.controlDch = dch
        c.store = store
        controller = c
        let was = (CommandRouter.sessionTalk, CommandRouter.registry)
        CommandRouter.sessionTalk = SessionTalkRunner { c }
        CommandRouter.registry = nil
        addTeardownBlock { @MainActor in (CommandRouter.sessionTalk, CommandRouter.registry) = was }
    }

    override func tearDown() async throws { controller = nil }

    private func s(_ name: String, _ state: AgentState = .idle, title: String = "", id: String? = nil, version: String = "1.299.1") -> AgentSession {
        SessionTalkAnswerTests.session(name, state, dir: "/d", title: title, id: id, version: version)
    }
    private func key(_ name: String) -> AgentSessionKey { AgentSessionKey(dir: "/d", name: name) }
    private func list(_ all: AgentSession...) { controller.store?.sessions = all }
    private func said(_ name: String, _ result: String, _ detail: String = "") -> String {
        #"{"name":"\#(name)","result":"\#(result)","reason":"","detail":"\#(detail)"}"# + "\n"
    }
    private func settle(_ seconds: TimeInterval = 10, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }
    private func type(_ text: String, _ l: Launcher) {
        l.model.input = text
        l.model.inputChanged()
        settle { l.page?.text == text }
        XCTAssertEqual(l.page?.text, text)
    }
    private func launcher(_ text: String) -> Launcher {
        final class Seen { var opened: [AgentSessionKey] = [] }
        let seen = Seen(), rp = RunnerPanel(), p = rp.panel
        addTeardownBlock { MainActor.assumeIsolated { p.contentView = NSView() } }
        rp.onScreen = { _ in }
        rp.offScreen = { _ in }
        rp.showSession = { seen.opened.append($0) }
        rp.model.talk.uptime = { [unowned self] in time }
        rp.model.talk.announce = { [unowned self] in told.append($0) }
        rp.model.enterCommandMode(ModeTrigger.sessions.mode)
        let l = Launcher(panel: rp, opened: { seen.opened })
        type(text, l)
        return l
    }

    // MARK: One message

    func testEnterSendsAMessageToOneOnce() {
        list(s("api"), s("web"))
        proc.out = [said("api", "ok")]
        let l = launcher("tell api to rest")
        l.enter()
        time += 0.29
        l.enter()
        XCTAssertTrue(l.desk.runs.isEmpty, "the card had just come")
        let id = l.card?.id
        time += 0.02
        l.enter()
        l.enter()
        if let id { l.model.cardAct(.go(id)) }
        settle { l.desk.runs.first?.finished == true }
        XCTAssertEqual(proc.args, [["--say", "api", "--json", "--", "rest"]])
        XCTAssertEqual(l.desk.runs.first?.rows.map(\.text), ["Sent"])
        XCTAssertTrue(l.model.outcome == nil)
        settle(1.6) { l.model.outcome != nil }   // the once-a-second look goes on
        XCTAssertTrue(l.model.outcome == nil, "a card that went out is not made again")
        time += 1
        l.enter()
        XCTAssertEqual(proc.args.count, 1)
        type("tell web to rest", l)
        XCTAssertTrue(l.desk.runs.isEmpty, "a finished one goes with the next text")
        XCTAssertEqual(l.card?.targets.map(\.name), ["web"])
    }

    func testAKeyPauseStillRunningMakesNoSecondCard() {
        list(s("api"))
        let l = launcher("tell api to rest")
        l.model.input = "tell api to res"
        l.model.inputChanged()
        l.model.input = "tell api to rest"   // back within the pause: the old card counts, and another is on its way
        l.model.inputChanged()
        time += 1
        l.enter()
        XCTAssertEqual(l.desk.runs.count, 1)
        settle(0.8) { l.model.outcome != nil }
        XCTAssertTrue(l.model.outcome == nil)
    }

    func testEnterOnTheCardOfOlderWordsSendsNothing() {
        list(s("api"))
        let l = launcher("tell api to rest"), id = l.card?.id
        l.model.input = "tell api to rest well"
        l.model.inputChanged()
        time += 1
        l.enter()
        if let id { l.model.cardAct(.go(id)) }
        settle { l.page?.text == "tell api to rest well" }
        time += 1
        if let id { l.model.cardAct(.go(id)) }
        XCTAssertTrue(l.desk.runs.isEmpty, "nor a click on the button drawn for them")
        XCTAssertEqual(proc.args, [])
    }

    // MARK: The second step

    func testSeveralAllAndEveryStopAreAskedAndCancelIsSelected() {
        list(s("api"), s("web"))
        let texts: [(String, String, [String])] = [
            ("tell api and web to rest", "Send to 2 sessions?", ["--say", "api", "web", "--json", "--", "rest"]),
            ("tell all to rest", "Send to 2 sessions?", ["--say", "api", "web", "--json", "--", "rest"]),
            ("stop api", "Stop 1 session, api? It ends; History can resume it.", ["--stop", "api", "--json"]),
            ("stop all", "Stop 2 sessions? They end; History can resume them.", ["--stop", "api", "web", "--json"]),
        ]
        for (n, (text, question, args)) in texts.enumerated() {
            let l = launcher(text)
            time += 1
            l.panel.view.commandReturn()
            XCTAssertTrue(l.desk.asking == nil, "⌘⏎ is the second step's only")
            l.enter()
            XCTAssertTrue(l.desk.asking != nil && l.desk.asking == l.card?.id, text)
            XCTAssertEqual(told.last, question)
            l.enter()
            l.panel.view.commandReturn()
            XCTAssertTrue(l.desk.asking != nil, "too soon for either")
            time += 1
            l.enter()
            XCTAssertTrue(l.desk.asking == nil, "Enter is Cancel")
            XCTAssertTrue(l.desk.runs.isEmpty)
            XCTAssertEqual(proc.args.count, n)
            time += 1
            l.enter()
            time += 1
            if n == 0, let id = l.card?.id { l.model.cardAct(.confirm(id)) } else { l.panel.view.commandReturn() }
            l.panel.view.commandReturn()
            settle { l.desk.runs.first?.finished == true && self.proc.args.count == n + 1 }
            XCTAssertEqual(proc.args.count, n + 1)
            XCTAssertEqual(proc.args.last, args)
        }
    }

    func testAReturnFromAHeldKeyDoesNothingInThisMode() throws {
        var log: [String] = [], drops = true
        let c = RunnerKeyHandling.Coordinator(), w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 80, height: 40), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false   // never ordered in
        c.window = w
        c.handlers = .init(cancel: {}, commit: { log.append("enter") }, deleteWhenEmpty: { false }, clear: {},
                           secondary: { log.append("command") }, tertiary: {}, quickLook: {}, number: { _ in }, dropsHeldReturn: { drops })
        func press(_ flags: NSEvent.ModifierFlags, held: Bool) throws {
            let e = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: w.windowNumber,
                                                   context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: held, keyCode: 36))
            XCTAssertTrue(c.monitorHandler(e) == nil, "never on to the field")
        }
        for flags: NSEvent.ModifierFlags in [[], .command] { try press(flags, held: true) }
        XCTAssertEqual(log, [])
        for flags: NSEvent.ModifierFlags in [[], .command] { try press(flags, held: false) }
        XCTAssertEqual(log, ["enter", "command"])
        drops = false
        try press([], held: true)
        XCTAssertEqual(log.count, 3, "other modes as before")
        XCTAssertTrue(try Self.source("RunnerPanel.swift").contains("dropsHeldReturn: { model.mode.isSessions }"))
    }

    func testEscGoesOneStepBackThenOut() {
        list(s("api"))
        let l = launcher("stop api")
        time += 1
        l.enter()
        l.panel.view.escape()
        XCTAssertTrue(l.desk.asking == nil)
        XCTAssertTrue(l.card != nil && l.model.mode.isSessions)
        l.enter()
        XCTAssertTrue(l.desk.asking == nil, "the card came back just now")
        l.panel.view.escape()
        XCTAssertEqual(l.model.mode, .universal)
        XCTAssertTrue(l.model.outcome == nil)
        XCTAssertEqual(proc.args, [])
    }

    // MARK: The list moves

    func testSomebodyNewMeansANewCardFirst() {
        list(s("api"), s("web"))
        let l = launcher("tell all to rest"), id = l.card?.id
        time += 1
        l.enter()
        time += 1
        list(s("api", .working), s("web"))
        l.model.refreshSessions()
        XCTAssertEqual(l.card?.targets.map(\.note), [.queued, nil])
        XCTAssertEqual(l.desk.asking, id, "a state alone does not take the question away")
        list(s("api"), s("web"), s("new"))
        l.panel.view.commandReturn()
        XCTAssertTrue(l.desk.asking == nil)
        XCTAssertEqual(l.card?.targets.map(\.name), ["api", "web", "new"])
        XCTAssertNotEqual(l.card?.id, id)
        l.enter()
        XCTAssertTrue(l.desk.asking == nil, "the new card had just come")
        XCTAssertEqual(proc.args, [])
    }

    func testASessionThatEndedOrChangedGetsNothing() {
        list(s("api", id: "1"), s("web"))
        let l = launcher("tell api to rest")
        time += 1
        list(s("api", id: "2"), s("web"))
        l.enter()
        XCTAssertTrue(l.desk.runs.isEmpty, "another conversation has the name")
        XCTAssertEqual(l.card?.targets.map(\.claudeSessionID), ["2"])
        time += 1
        list(s("web"))
        l.enter()
        XCTAssertTrue(l.desk.runs.isEmpty && l.card == nil)
        XCTAssertEqual(proc.args, [])
    }

    // MARK: Results

    func testEveryKindOfResult() {
        list(s("a"), s("b"), s("c"), s("d"), s("-e"))
        proc.out = [said("a", "ok"), said("b", "skipped", "a draft is in the input"), said("c", "failed", "no such session")]
        let l = launcher("tell all to rest")
        time += 1
        l.enter()
        time += 1
        told = []
        l.panel.view.commandReturn()
        settle { l.desk.runs.first?.finished == true }
        let rows = l.desk.runs.first?.rows ?? []
        XCTAssertEqual(rows.map(\.state), [.ok, .skipped, .failed, .unconfirmed, .notSent])
        XCTAssertEqual(rows.map { SessionTalkRunView.offersOpen($0) }, [false, false, false, true, false])
        XCTAssertEqual(Set((rows.map(\.state) + [.running]).map { SessionTalkRunView.symbol($0) }).count, 6)
        for word in ["a: Sent", "b: a draft is in the input", "c: no such session", "d: Not confirmed, look at it", "-e: not sent"] {
            XCTAssertEqual(told.joined(separator: ". ").components(separatedBy: word).count, 2, "said once: \(word)")
        }
        XCTAssertEqual(l.model.resultOpens(key("d")), key("d"))
        XCTAssertTrue(l.model.resultOpens(key("gone")) == nil)
    }

    func testClosingTheLauncherEndsNoCallAndOpeningShowsIt() {
        list(s("api"))
        let steps = DispatchSemaphore(value: 0)
        proc.steps = steps
        proc.out = [said("api", "ok")]
        let l = launcher("tell api to rest")
        time += 1
        l.enter()
        settle { self.proc.args.count == 1 }
        l.panel.dismiss()
        XCTAssertTrue(l.model.outcome == nil)
        l.model.enterCommandMode(ModeTrigger.sessions.mode)
        type("", l)
        XCTAssertEqual(l.desk.runs.first?.rows.map(\.state), [.running])
        steps.signal()
        steps.signal()
        settle { l.desk.runs.first?.finished == true }
        XCTAssertEqual(told, ["api: Sent"])
        l.panel.dismiss()
        XCTAssertTrue(l.desk.runs.isEmpty, "a finished one goes with the close")
        XCTAssertEqual(proc.args.count, 1)
    }

    func testARunThatEndsBehindAClosedLauncherIsForgotten() {
        list(s("api"))
        let steps = DispatchSemaphore(value: 0)
        proc.steps = steps
        proc.out = [said("api", "ok")]
        let l = launcher("tell api to rest")
        time += 1
        l.enter()
        settle { self.proc.args.count == 1 }
        l.panel.dismiss()
        XCTAssertEqual(l.desk.runs.count, 1)
        steps.signal()
        steps.signal()
        settle { l.desk.runs.isEmpty }
        XCTAssertTrue(l.desk.runs.isEmpty)
        XCTAssertEqual(told, [])
        open(l)
        XCTAssertTrue(l.desk.runs.isEmpty)
        XCTAssertEqual(told, [], "all went well: nothing waits")
    }

    /// No app is in front, so a close hands the keyboard to nobody.
    private func nobodyInFront() {
        nonisolated(unsafe) let live = (WindowToggle.frontmost, WindowToggle.keyWindow, WindowToggle.openedOver)
        addTeardownBlock { @MainActor in (WindowToggle.frontmost, WindowToggle.keyWindow, WindowToggle.openedOver) = live }
        WindowToggle.frontmost = { nil }
        WindowToggle.keyWindow = { nil }
        WindowToggle.openedOver = nil
    }

    /// The mode opened again, with what the field then tells by itself: the text the launcher just set.
    private func open(_ l: Launcher) {
        l.model.enterCommandMode(ModeTrigger.sessions.mode)
        l.model.inputChanged()
    }

    /// Sends one message whose result comes when `steps` is signalled twice.
    private func sendHeld(_ result: String, _ detail: String = "") -> (Launcher, DispatchSemaphore) {
        list(s("api"))
        let steps = DispatchSemaphore(value: 0)
        proc.steps = steps
        proc.out = [said("api", result, detail)]
        let l = launcher("tell api to rest")
        time += 1
        l.enter()
        settle { self.proc.args.count == 1 }
        XCTAssertEqual(l.desk.runs.count, 1)
        return (l, steps)
    }

    func testARunThatWentWrongBehindAClosedLauncherWaitsForTheNextOpening() {
        for result in ["failed", "skipped", "unheard of"] {
            told = []
            proc.reset()
            let (l, steps) = sendHeld(result, "no such session")
            l.panel.dismiss()
            steps.signal()
            steps.signal()
            settle { l.desk.runs.first?.finished == true }
            XCTAssertEqual(l.desk.runs.count, 1, result)
            XCTAssertEqual(told, [], "nobody looks yet")
            l.panel.dismiss()   // the launcher opened and closed in another mode
            l.model.reset()
            XCTAssertEqual(l.desk.runs.count, 1, "not seen, so it stays")
            open(l)
            XCTAssertEqual(l.desk.runs.count, 1, result)
            XCTAssertEqual(told.count, 1, "said once: \(told)")
            XCTAssertEqual(told.first?.hasPrefix("api: "), true)
            l.model.refreshSessions()
            XCTAssertEqual(told.count, 1)
            if result == "failed" {
                l.model.input = "w"
                l.model.inputChanged()
                XCTAssertTrue(l.desk.runs.isEmpty, "it goes with the next text")
            } else {
                l.panel.dismiss()
                XCTAssertTrue(l.desk.runs.isEmpty, "or with the next close")
            }
            l.model.reset()
            open(l)
            XCTAssertTrue(l.desk.runs.isEmpty)
            XCTAssertEqual(told.count, 1)
            l.model.reset()
        }
    }

    func testARunThatWentWrongInAnotherModeWaitsToo() {
        nobodyInFront()
        let (l, steps) = sendHeld("failed", "no such session")
        l.panel.view.escape()
        l.model.input = "calc"
        l.model.inputChanged()
        steps.signal()
        steps.signal()
        settle { l.desk.runs.first?.finished == true }
        l.model.input = "calculator"
        l.model.inputChanged()
        XCTAssertEqual(l.desk.runs.count, 1, "a text in another mode is not the next one")
        XCTAssertEqual(told, [])
        l.panel.present(mode: ModeTrigger.sessions.mode)
        XCTAssertEqual(l.desk.runs.count, 1)
        XCTAssertEqual(told, ["api: no such session"])
        l.model.reset()
    }

    func testAFourthBadRunPushesTheOldestOut() {
        list(s("api"), s("web"), s("ops"), s("log"))
        let steps = DispatchSemaphore(value: 0)
        proc.steps = steps
        proc.out = []   // dch says nothing of it: not confirmed
        let l = launcher("tell api to rest")
        l.model.reset()
        l.model.enterCommandMode(ModeTrigger.sessions.mode)
        for name in ["api", "web", "ops", "log"] {
            type("tell \(name) to rest", l)
            time += 1
            l.enter()
        }
        settle { self.proc.args.count == 4 }
        XCTAssertEqual(l.desk.runs.count, 4)
        l.panel.dismiss()
        // All four wait on one signal, so which one ends next is not known; the order they end in is read.
        var ended: [String] = []
        for n in 1...4 {
            steps.signal()
            let before = Set(l.desk.runs.filter(\.finished).compactMap { $0.rows.first?.title })
            settle { l.desk.runs.contains { $0.finished && !before.contains($0.rows.first?.title ?? "") } }
            ended += l.desk.runs.filter(\.finished).compactMap { $0.rows.first?.title }.filter { !before.contains($0) }
            XCTAssertEqual(ended.count, n)
        }
        XCTAssertEqual(l.desk.runs.count, 3)
        XCTAssertEqual(Set(l.desk.runs.compactMap { $0.rows.first?.title }), Set(ended.dropFirst()))
        open(l)
        XCTAssertEqual(l.desk.runs.count, 3)
        XCTAssertEqual(told.count, 1)
        for name in ended.dropFirst() { XCTAssertEqual(told.first?.contains("\(name): Not confirmed"), true, name) }
        XCTAssertEqual(told.first?.contains("\(ended.first ?? "?"): "), false)
        l.model.reset()
    }

    func testARunHalfDoneAtTheOpeningIsSaidOncePerSession() {
        list(s("a"), s("b"))
        let steps = DispatchSemaphore(value: 0)
        proc.steps = steps
        proc.out = [said("a", "failed", "no such session"), said("b", "ok")]
        let l = launcher("tell all to rest")
        time += 1
        l.enter()
        time += 1
        l.panel.view.commandReturn()
        settle { self.proc.args.count == 1 }
        told = []
        l.panel.dismiss()
        steps.signal()
        settle { l.desk.runs.first?.rows.first?.state == .failed }
        XCTAssertEqual(told, [])
        open(l)
        XCTAssertEqual(l.desk.runs.first?.rows.map(\.state), [.failed, .running])
        XCTAssertEqual(told, ["a: no such session"])
        steps.signal()
        steps.signal()
        settle { l.desk.runs.first?.finished == true }
        XCTAssertEqual(told, ["a: no such session", "b: Sent"])
        l.panel.dismiss()
        XCTAssertTrue(l.desk.runs.isEmpty, "all of it was seen")
    }

    // MARK: The way in (#2886)

    func testTheShortcutOpensTheModeWhoeverHasThePrefix() throws {
        nobodyInFront()
        nonisolated(unsafe) let live = WindowToggle.state
        var up = false
        WindowToggle.state = { _ in (shown: up, focused: up) }
        addTeardownBlock { @MainActor in WindowToggle.state = live }
        list(s("api"))
        let l = launcher(""), rp = l.panel
        var on = 0, off = 0
        rp.onScreen = { _ in on += 1; up = true }
        rp.offScreen = { _ in off += 1; up = false }
        rp.dismiss()
        off = 0
        let press = try XCTUnwrap(AppDelegate.windowHotkey(.sessionsMode, runner: { rp }, clipboard: { fatalError() }, settings: { fatalError() }))

        press()
        XCTAssertTrue(l.model.mode.isSessions && on == 1 && off == 0, "from closed")
        l.model.input = "what failed"
        l.model.inputChanged()
        press()
        XCTAssertTrue(off == 1 && !up, "pressed again it closes, with a text in the field too")

        rp.present()
        on = 0
        press()
        XCTAssertTrue(l.model.mode.isSessions && on == 1 && off == 1, "from the plain launcher it switches")
        rp.present(mode: .ext(id: "x", title: "X", icon: ""))
        l.model.input = "words"
        press()
        XCTAssertTrue(l.model.mode.isSessions && l.model.input.isEmpty && off == 1, "from another mode too")
        l.panel.view.escape()
        press()
        XCTAssertTrue(l.model.mode.isSessions && off == 1, "left with Esc: back into the mode")

        // Somebody else answers to "s ".
        let d = Preferences.defaults, name = "ext.com.prosper.quicklinks.links"
        nonisolated(unsafe) let was = d.object(forKey: name)
        d.set(#"{"s":"https://example.com/?q={query}"}"#, forKey: name)
        addTeardownBlock { @MainActor in
            if let was { Preferences.defaults.set(was, forKey: name) } else { Preferences.defaults.removeObject(forKey: name) }
        }
        XCTAssertTrue(ModeTrigger.resolve("s ") == nil)
        press()
        XCTAssertTrue(off == 2 && !up, "pressed again it closes")
        press()
        XCTAssertTrue(l.model.mode.isSessions && l.model.input.isEmpty && up)
        rp.dismiss()
        l.model.reset()
    }

    func testTheShortcutHasNoKeyAndGoesWithTheIsland() {
        let a = ShortcutAction.sessionsMode
        XCTAssertEqual(a.defaultCombo, unsetKeyCombo)
        XCTAssertEqual(ShortcutAction.allCases.filter { $0.hotKeyId == a.hotKeyId }, [a])
        XCTAssertEqual(a.owningExtensionID, ShortcutAction.agentSessions.owningExtensionID)
        XCTAssertFalse(a.isAvailable(registry: nil))
        XCTAssertTrue(ShortcutStore.builtInRegistrations([(action: a, payload: 1)], isAvailable: { _ in true }, held: []).isEmpty)
        let row = ShortcutCatalog.build(prosperActions: [a], combos: [:]).first
        XCTAssertEqual(row?.title, "Open Sessions Mode")
        XCTAssertEqual(row?.isBound, false)
    }

    func testTypingSessionsFindsTheModeAndEnterOpensIt() {
        for q in ["sessions", "sess", "Sessions"] {
            var got: RunnerOutcome?
            Task { got = await CommandRouter.run(q) }
            settle { got != nil }
            guard case .search(let hits)? = got else { XCTFail(q); continue }
            let hit = hits.first { $0.commandID == CommandRouterCore.sessionsCommandID }
            XCTAssertEqual(hit?.title, "Sessions", q)
            guard let hit else { continue }
            let l = launcher("")
            l.model.exitMode()
            l.model.input = q
            l.model.outcome = .search([hit])
            l.enter()
            XCTAssertEqual(l.model.mode, ModeTrigger.sessions.mode)
            XCTAssertEqual(l.model.input, "")
            l.model.reset()
        }
    }

    func testWhatTheRunnerRefusesIsSaidOnTheCard() {
        list(s("api"))
        let l = launcher("tell api to rest"), dch = controller.store?.controlDch
        controller.store?.controlDch = nil
        time += 1
        l.enter()
        XCTAssertEqual(l.desk.refused?.hasPrefix("Controls "), true)
        XCTAssertTrue(l.card != nil && l.desk.runs.isEmpty)
        controller.store?.controlDch = dch
        l.enter()
        XCTAssertEqual(l.desk.runs.count, 1, "it was not used up; the person pressed again")
    }

    // MARK: QA's points

    func testAKilledSessionsMessageIsNeverEndedOk() {
        let skipped = said("a", "skipped", "a prompt is waiting")
        for (verb, out, state) in [(AgentIsland.Verb.message, skipped, SessionTalkRun.State.skipped), (.message, "", .unconfirmed), (.stop, "", .ok)] {
            var r = AgentIsland.actionResult(status: 1, output: Data(out.utf8))
            r.killed = ["a"]
            let run = SessionTalkRun(rows: [.init(key: key("a"), title: "a", state: .running, text: "")])
            run.done(r, dir: "/d", names: ["a"], verb)
            XCTAssertEqual(run.rows.map(\.state), [state])
        }
    }

    func testAnOldDchIsNotStoppedAndTheCardSaysWhy() throws {
        let all = [s("a"), s("b", version: "1.23.0")], runner = CommandRouter.sessionTalk
        controller.store?.sessions = all
        let card = try XCTUnwrap(runner.card(.stop(.all), text: "stop all"))
        XCTAssertEqual(card.targets.map(\.name), ["a"])
        XCTAssertEqual(card.unable.map(\.name), ["b"])
        XCTAssertEqual(card.unable.map { SessionTalkCardView.about($0, stop: true) }, ["/Users/example/api \u{B7} Idle \u{B7} not stopped: its dch is too old, restart this session first"])
        XCTAssertEqual(runner.card(.message(.all, words: "rest"), text: "")?.targets.count, 2, "a message is dch's to judge")
        // A card made without the rule: the runner asks again.
        let loose = try XCTUnwrap(SessionTalkCard(.stop(.all), sessions: all, text: "", canStop: { _ in true }))
        guard case .started(let run) = runner.send(loose, confirmed: true) else { return XCTFail("not started") }
        settle { run.finished }
        XCTAssertEqual(run.rows.last?.state, .notSent)
        XCTAssertEqual(proc.args, [["--stop", "a", "--json"]])

        list(s("b", version: "1.23.0"))
        let l = launcher("stop b")
        XCTAssertEqual(l.card?.refusal, SessionTalkCard.unableText)
        time += 1
        l.enter()
        XCTAssertTrue(l.desk.asking == nil)
        controller.store?.shim = DchShimBackend(path: "/fake/shim", handshake: SessionBackendTests.info(["say"]))
        XCTAssertEqual(runner.card(.stop(.all), text: "")?.unable.count, 0, "a shim's rows carry no version: the store's rule")
    }

    /// q2099 f1: the list is sorted by state and last output, so it moves while the same sessions are there.
    func testAListThatOnlyMovesKeepsTheCardItsStepAndItsTime() {
        func at(_ name: String, _ state: AgentState, _ ago: TimeInterval) -> AgentSession {
            SessionTalkAnswerTests.session(name, state, dir: "/d", ago: ago)
        }
        func sorted(_ all: AgentSession...) { controller.store?.sessions = AgentIslandPoller.sorted(all) }
        for text in ["tell all to rest", "stop all"] {
            for second in [false, true] {
                sorted(at("api", .working, 10), at("web", .working, 20), at("doc", .idle, 100))
                let l = launcher(text), id = l.card?.id
                XCTAssertEqual(l.card?.targets.map(\.name), ["api", "web", "doc"])
                if second {
                    time += 1
                    l.enter()
                    XCTAssertEqual(l.desk.asking, id)
                }
                time += 0.2
                sorted(at("api", .working, 10), at("web", .working, 1), at("doc", .idle, 100))   // web printed
                l.model.refreshSessions()
                XCTAssertEqual(l.card?.targets.map(\.name), ["web", "api", "doc"], "the drawn order may move")
                XCTAssertEqual(l.card?.id, id, "\(text): web printed")
                sorted(at("api", .idle, 0.5), at("web", .working, 1), at("doc", .idle, 100))     // api finished its turn
                l.model.refreshSessions()
                XCTAssertEqual(l.card?.id, id, "\(text): api finished")
                XCTAssertEqual(l.desk.asking, second ? id : nil)
                time += 0.11   // 0.31 s after the card or the question came, not after the list moved
                if second {
                    l.panel.view.commandReturn()
                    XCTAssertEqual(l.desk.runs.count, 1)
                    settle { l.desk.runs.first?.finished == true }
                } else {
                    l.enter()
                    XCTAssertEqual(l.desk.asking, id)
                    sorted(at("web", .working, 1), at("doc", .idle, 100))
                    l.model.refreshSessions()
                    XCTAssertNotEqual(l.card?.id, id, "one is gone")
                    XCTAssertTrue(l.desk.asking == nil)
                }
                l.model.reset()
            }
        }
    }

    /// q2099 r1.
    func testADoubleClickDoesNotCancelWhatItOpened() throws {
        list(s("api"))
        let l = launcher("stop api"), id = try XCTUnwrap(l.card?.id)
        time += 1
        l.model.cardAct(.go(id))
        time += 0.15
        l.model.cardAct(.cancel)
        XCTAssertEqual(l.desk.asking, id, "Cancel stands where the first button was")
        time += 0.16
        l.model.cardAct(.cancel)
        XCTAssertTrue(l.desk.asking == nil)
        time += 1
        l.model.cardAct(.go(id))
        XCTAssertEqual(l.desk.asking, id)
        l.panel.view.escape()
        XCTAssertTrue(l.desk.asking == nil, "Esc at once")
        XCTAssertEqual(proc.args, [])
    }

    /// q2099 r2.
    func testAStopWithACodexSaysWhatDchSkips() {
        let codex = SessionTalkAnswerTests.session("cdx", dir: "/d", agent: "codex")
        func question(_ order: SessionTalkPhrase.Order, _ all: [AgentSession]) -> String? { SessionTalkCard(order, sessions: all, text: "")?.question }
        XCTAssertEqual(question(.stop(.all), [codex]), "Stop 1 session, cdx? It ends; History can resume it." + AgentWindowControls.codexDaemonSentence)
        XCTAssertEqual(question(.stop(.all), [s("api"), codex])?.hasSuffix(AgentWindowControls.codexDaemonSentence), true)
        XCTAssertEqual(question(.stop(.all), [s("api")]), "Stop 1 session, api? It ends; History can resume it.")
        XCTAssertEqual(question(.message(.all, words: "rest"), [codex]), "Send to 1 session, cdx?")
    }

    /// q2099 r3 and r4.
    func testTheCardAndTheResultsTellTwoOfOneTitleApart() throws {
        let all = [s("n1", title: "api"), s("n2", title: "api"), s("web"), s("-x")]
        controller.store?.sessions = all
        let card = try XCTUnwrap(SessionTalkCard(.message(.all, words: "rest"), sessions: all, text: ""))
        XCTAssertEqual(card.targets.prefix(3).map { SessionTalkCardView.about($0, stop: false) },
                       ["n1 \u{B7} /Users/example/api \u{B7} Idle", "n2 \u{B7} /Users/example/api \u{B7} Idle", "/Users/example/api \u{B7} Idle"])
        guard case .started(let run) = CommandRouter.sessionTalk.send(card, confirmed: true) else { return XCTFail("not started") }
        XCTAssertEqual(run.rows.map(\.title), ["api \u{B7} n1", "api \u{B7} n2", "web", "-x"])
        settle { run.finished }
        let dirs = ["/d", "/e"].map { SessionTalkAnswerTests.session("api", dir: $0, cwd: "/Users/example" + $0) }
        let two = try XCTUnwrap(SessionTalkCard(.message(.all, words: "rest"), sessions: dirs, text: ""))
        XCTAssertEqual(two.targets.map { two.resultTitle($0) }, ["api \u{B7} /Users/example/d", "api \u{B7} /Users/example/e"])

        let stop = try XCTUnwrap(SessionTalkCard(.stop(.all), sessions: [s("-x")], text: ""))
        XCTAssertEqual(stop.targets.first.map { SessionTalkCardView.about($0, stop: true) }?.contains("not stopped: its name starts with"), true)
        XCTAssertEqual(stop.refusal, SessionTalkCard.unableText)
        XCTAssertEqual(card.targets.last.map { SessionTalkCardView.about($0, stop: false) }?.contains("not sent: its name starts with"), true)
        XCTAssertEqual(run.rows.last?.text, SessionTalkCard.Note.dashed.text(stop: false))
    }

    /// q2099 r5: a search still running, and the text waiting behind it, belong to the launcher.
    func testWhatTheLauncherStillRunsStaysOutOfTheMode() {
        list(s("api"))
        let l = launcher("")
        var seen: [String] = []
        let watch = l.model.$outcome.sink { outcome in
            guard let outcome, l.model.mode.isSessions else { return }
            if case .sessions(let page) = outcome { seen.append("page: \(page.text)") } else { seen.append("launcher") }
        }
        defer { watch.cancel() }
        for waiting in [false, true] {
            l.model.exitMode()
            seen = []
            l.model.input = "zzqx"
            l.model.rerun()
            if waiting {
                l.model.input = "what failed"
                l.model.rerun()
            }
            l.model.enterCommandMode(ModeTrigger.sessions.mode)
            settle(3) { l.page?.text == "" }
            XCTAssertEqual(Set(seen), ["page: "], "waiting: \(waiting)")
            XCTAssertFalse(l.model.isLoading)
        }
        // A text the opener gives with the mode still runs.
        l.model.exitMode()
        l.model.input = "zzqx"
        l.model.rerun()
        l.model.reset()
        l.model.mode = ModeTrigger.sessions.mode
        l.model.input = "what failed"
        l.model.inputChanged()
        settle(3) { l.page?.text == "what failed" }
        XCTAssertEqual(l.page?.text, "what failed")
        l.model.reset()
    }

    /// #2890: the other two ways into a mode, the quickdirs picker and a typed prefix, keep the launcher's results out too.
    func testWhatTheLauncherStillRunsStaysOutOfAQuickdirAndOfATypedPrefix() {
        AppIndex.shared.install(apps: [Self.app("Zzqx Editor")])
        defer { AppIndex.shared.install(apps: nil) }
        let l = launcher("")
        var seen: [RunnerOutcome] = []
        let watch = l.model.$outcome.sink { outcome in
            guard let outcome, l.model.mode != .universal else { return }
            seen.append(outcome)
        }
        defer { watch.cancel() }
        func search(_ waiting: Bool) {
            l.model.exitMode()
            seen = []
            l.model.input = "zzqx"
            l.model.rerun()
            if waiting {
                l.model.input = "zzqx e"
                l.model.rerun()
            }
        }
        func launcherRows() -> Int { seen.filter { if case .search = $0 { true } else { false } }.count }
        for waiting in [false, true] {
            search(waiting)
            l.panel.model.enterQuickdirMode(name: "nope")
            settle(1) { false }
            XCTAssertEqual(launcherRows(), 0, "quickdir, waiting: \(waiting)")
            XCTAssertEqual(seen.count, 1, "only the quickdir's own, waiting: \(waiting)")
            XCTAssertFalse(l.model.isLoading)

            search(waiting)
            l.model.input = "g hello"
            l.model.inputChanged()   // enters the mode; the field's own change may then run "hello"
            XCTAssertEqual(l.model.input, "hello")
            settle(1) { false }
            XCTAssertEqual(launcherRows(), 0, "prefix, waiting: \(waiting)")
            // The launcher's waiting text must not be run as the mode's.
            var asked: [String] = []
            for case .extLaunch(let hits) in seen { asked += hits.map(\.query) }
            XCTAssertEqual(asked.filter { $0 != "hello" }, [], "prefix, waiting: \(waiting)")
        }
        l.model.reset()
    }

    /// q2102 f1: a word of the mode's sentences must not put Sessions above an app.
    func testAWordOfASentenceLeavesAnAppFirstAndSessionsStillFindsTheMode() {
        AppIndex.shared.install(apps: [Self.app("Visual Studio Code")])
        defer { AppIndex.shared.install(apps: nil) }
        for (q, first) in [("cod", "Visual Studio Code"), ("code", "Visual Studio Code"), ("sessions", "Sessions")] {
            var got: RunnerOutcome?
            Task { got = await CommandRouter.run(q) }
            settle { got != nil }
            guard case .search(let hits)? = got else { XCTFail(q); continue }
            XCTAssertEqual(hits.first?.title, first, q)
        }
    }

    private static func app(_ name: String) -> AppEntry {
        AppEntry(name: name, url: URL(fileURLWithPath: "/Users/example/Applications/\(name).app"), bundleId: nil)
    }

    func testTheSameTextFromAnotherModeIsReadAgain() {
        @MainActor final class Held { var go: CheckedContinuation<Void, Never>? }
        list(s("api"))
        let l = launcher(""), held = Held()
        l.panel.panel.contentView = NSView()   // no field whose own change could ask a second time
        l.model.answer = { text, mode in
            if mode == .universal { await withCheckedContinuation { held.go = $0 } }
            return await CommandRouter.run(text, mode: mode)
        }
        l.model.exitMode()
        l.model.input = "s"
        l.model.rerun()   // the launcher's own, on its way
        l.model.input = "s "
        l.model.inputChanged()
        l.model.input = "s"
        l.model.inputChanged()
        settle { l.model.pendingText != nil }
        XCTAssertEqual(l.model.pendingText, "s", "the pause has passed and the launcher's run is still on its way")
        XCTAssertTrue(held.go != nil)
        held.go?.resume()
        settle(3) { l.page != nil }
        XCTAssertEqual(l.page?.text, "s")
        XCTAssertFalse(l.model.isLoading)
    }

    // MARK: Drawing and what must not be there

    func testManySessionsAndLongWordsScroll() throws {
        func height(_ n: Int, _ words: String, asking: Bool) throws -> CGFloat {
            let card = try XCTUnwrap(SessionTalkCard(.message(.all, words: words), sessions: (0..<n).map { s("s\($0)") }, text: ""))
            return NSHostingView(rootView: SessionTalkCardView(card: card, asking: asking, refused: nil, press: { _ in })
                .frame(width: 600).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        let long = String(repeating: "word ", count: 3000)
        for asking in [false, true] {
            let few = try height(2, "rest", asking: asking), many = try height(40, long, asking: asking)
            XCTAssertGreaterThan(many, few)
            XCTAssertLessThan(many, SessionTalkCardView.maxWhoHeight + SessionTalkCardView.maxWordsHeight + 150)
        }
    }

    private static func source(_ name: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp").appendingPathComponent(name), encoding: .utf8)
    }

    func testOnlyTheDeskSends() throws {
        XCTAssertEqual(try Self.source("SessionTalk/SessionTalkDesk.swift").components(separatedBy: "runner.send(").count, 2)
        for word in ["Pasteboard", "UserDefaults", "Preferences."] {
            XCTAssertFalse(try Self.source("SessionTalk/SessionTalkDesk.swift").contains(word), word)
        }
        for name in ["RunnerPanel.swift", "Commands/CommandRouter.swift"] {
            XCTAssertFalse(try Self.source(name).contains("sessionTalk.send"), name)
        }
    }
}
