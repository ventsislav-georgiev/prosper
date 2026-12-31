import AppKit
@testable import ProsperApp
@testable import ProsperAppBlock
import ProsperAppStageCore
import ProsperControl
import XCTest

/// #3449: the window that asks whether an agent may use an app. No row orders it front, makes it key or reads a real window.
@MainActor final class AppAskWindowTests: XCTestCase {
    private var now = 100.0, isSeen = true, isCovered = false
    private var shown: [NSPanel] = [], keyboards = 0, said: [String] = [], told: [String] = []
    private var answers: [String] = [], reply = AppAsk.Reply.over()
    private var window: AppAskWindow!

    override func setUp() async throws {
        _ = ThemeStore.shared
        window = AppAskWindow { [unowned self] id, answer, isOwnBuild in
            answers.append("\(id) \(answer)\(isOwnBuild ? " own" : "")")
            return reply
        }
        fake(window)
    }
    override func tearDown() async throws {
        for _ in 0..<5 { if let id = window.panel?.question.id { window.gone(id) } }
        window = nil
    }

    private func fake(_ window: AppAskWindow) {
        window.mac = AppAskMac(clock: { [unowned self] in now }, show: { [unowned self] in shown.append($0) }, takeKeyboard: { [unowned self] _ in keyboards += 1 },
                               isSeen: { [unowned self] _ in isSeen }, isCovered: { [unowned self] _ in isCovered },
                               place: { NSRect(x: 1000, y: 0, width: 1400, height: 900) }, say: { [unowned self] in said.append($1) },
                               icon: { _ in NSImage(size: NSSize(width: 32, height: 32)) }, tell: { [unowned self] in told.append("\($0): \($1)") })
    }

    private func question(_ id: Int = 1, box: String? = nil, mayKeep: Bool = true) -> AppAsk {
        AppAsk(id: id, app: "Example Notes", place: "/Applications/Example Notes.app", maker: "MAKER00001",
               title: "Claude in session “api” wants to use Example Notes.",
               sentences: ["It can read everything this app shows and act in it as you.", "It can erase or move your data.", "This is a rule."],
               warnings: ["It can erase or move your data."], ownBuildBox: box, mayKeep: mayKeep)
    }
    private func open(_ question: AppAsk) throws -> AppAskPanel {
        window.ask(question)
        return try XCTUnwrap(window.panel)
    }
    private func stand(_ seconds: Double = 0.5) {
        now += seconds
        window.look()
    }
    private func until(_ what: String, line: UInt = #line, _ holds: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(20)
        while !holds() {
            guard ContinuousClock.now < end else { return XCTFail(what, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    /// Whatever an answer does has been done after this.
    private func settle() async { for _ in 0..<20 { await Task.yield() } }
    private func key(_ code: UInt16, _ text: String = "", _ flags: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: isRepeat, keyCode: code))
    }
    private func click() throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                         eventNumber: 0, clickCount: 1, pressure: 1))
    }
    private func focused(_ panel: AppAskPanel) -> String? { (panel.firstResponder as? AppAskControl)?.title }

    // MARK: the keyboard

    func testItComesInFrontAndLeavesTheKeyboard() throws {
        let panel = try open(question())
        XCTAssertEqual(shown.count, 1)
        XCTAssertTrue(shown.last === panel)
        XCTAssertFalse(panel.canBecomeKey, "not even when macOS looks for the next window")
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertEqual(keyboards, 0)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]))
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.statusBar.rawValue)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(NSRect(x: 1000, y: 0, width: 1400, height: 900).contains(panel.frame), "\(panel.frame)")
        XCTAssertTrue(panel.defaultButtonCell == nil)
        XCTAssertTrue(focused(panel) == nil, "nothing is chosen beforehand")
        XCTAssertTrue(panel.controls.allSatisfy { $0.keyEquivalent.isEmpty })

        XCTAssertFalse(panel.take(try click()), "the click goes on to what lies under it")
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertEqual(keyboards, 1)
        XCTAssertTrue(focused(panel) == nil)
        XCTAssertTrue(panel.take(try key(49, " ")), "a Space with nothing chosen presses nothing")
        XCTAssertTrue(window.panel === panel)
        panel.resignKey()
        XCTAssertFalse(panel.canBecomeKey, "it needs a new click")
    }

    func testReturnNeverAllows() async throws {
        let panel = try open(question())
        stand()
        _ = panel.take(try click())
        _ = panel.take(try key(48, "\t"))
        _ = panel.take(try key(48, "\t"))
        XCTAssertEqual(focused(panel), AppAskWords.session)
        XCTAssertTrue(panel.take(try key(36, "\r")))
        XCTAssertTrue(panel.take(try key(76, "\u{3}")))
        await settle()
        XCTAssertEqual(answers, [])
        XCTAssertTrue(window.panel === panel)
    }

    func testTabAndSpaceWorkAfterAClick() async throws {
        let panel = try open(question(box: "This is my own build of Own"))
        _ = panel.take(try click())
        func tab(_ flags: NSEvent.ModifierFlags = []) throws -> String? {
            XCTAssertTrue(panel.take(try key(48, "\t", flags)))
            return focused(panel)
        }
        XCTAssertEqual([try tab(), try tab(), try tab()], ["This is my own build of Own", AppAskWords.no, "This is my own build of Own"], "no Allow before its time")
        stand()
        panel.box?.performClick(nil)
        XCTAssertEqual([try tab(), try tab(), try tab(), try tab()], [AppAskWords.no, AppAskWords.session, AppAskWords.always, "This is my own build of Own"])
        XCTAssertEqual([try tab(.shift), try tab(.shift)], [AppAskWords.always, AppAskWords.session])
        XCTAssertTrue(panel.take(try key(49, " ", isRepeat: true)))
        await settle()
        XCTAssertEqual(answers, [], "one held down is no press")
        XCTAssertTrue(panel.take(try key(49, " ")))
        await until("Space presses it") { answers == ["1 thisSession own"] }
    }

    // MARK: when a press counts

    func testAPressCountsAfterHalfASecond() async throws {
        let panel = try open(question())
        for passed in [0, 0.4] {
            stand(passed)
            XCTAssertFalse(panel.session.isEnabled)
            panel.session.onPress()
            panel.always?.onPress()
            panel.no.onPress()   // a second click meant for the question before
        }
        await settle()
        XCTAssertEqual(answers, [])
        stand(0.2)
        XCTAssertTrue(panel.session.isEnabled)
        panel.session.performClick(nil)
        panel.session.onPress()
        await until("over") { window.panel == nil }
        XCTAssertEqual(answers, ["1 thisSession"], "once")
        XCTAssertFalse(window.isLooking)
    }

    func testACoveredWindowsPressDoesNotCount() async throws {
        let panel = try open(question())
        stand()
        isCovered = true
        panel.session.onPress()   // no look came between
        stand(5)
        panel.session.onPress()
        XCTAssertEqual(panel.cover.stringValue, AppAskWords.covered)
        XCTAssertEqual(said.last, AppAskWords.covered)
        window.look()
        XCTAssertEqual(said.count, 2, "it is said once")
        isCovered = false
        window.look()
        XCTAssertEqual(panel.cover.stringValue, "")
        panel.session.onPress()
        isSeen = false
        stand(5)
        panel.session.onPress()
        isSeen = true
        window.look()
        panel.session.onPress()
        await settle()
        XCTAssertEqual(answers, [], "the half second begins again")
        stand()
        panel.always?.onPress()
        await until("over") { window.panel == nil }
        XCTAssertEqual(answers, ["1 always"])
    }

    func testWhatCovers() {
        let frame = NSRect(x: 100, y: 100, width: 500, height: 300)   // from the top of a screen of 1000: 600 to 900
        func told(_ y: CGFloat, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
            [kCGWindowBounds as String: CGRect(x: 0, y: y, width: 200, height: 50).dictionaryRepresentation, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha]
        }
        func lies(_ told: [String: Any]) -> Bool { AppAskMac.lies(told, over: frame, top: 1000) }
        XCTAssertTrue(lies(told(620)))
        XCTAssertFalse(lies(told(100)), "elsewhere")
        XCTAssertFalse(lies(told(620, alpha: 0)))
        XCTAssertFalse(lies(told(620, layer: Int(CGWindowLevelForKey(.cursorWindow)))))
        XCTAssertTrue(lies([:]), "not told where")
    }

    func testTheBoxForAnOwnBuildIsAskedFor() async throws {
        let panel = try open(question(box: "This is my own build of Own", mayKeep: false))
        stand()
        XCTAssertFalse(panel.session.isEnabled)
        panel.session.onPress()
        await settle()
        XCTAssertEqual(answers, [])
        panel.box?.performClick(nil)
        XCTAssertTrue(panel.session.isEnabled)
        panel.build()   // a new theme
        XCTAssertTrue(panel.isBoxTicked)
        panel.session.onPress()
        await until("over") { window.panel == nil }
        XCTAssertEqual(answers, ["1 thisSession own"])
    }

    func testAlwaysIsThereOnlyWhereTheRuleOffersIt() throws {
        XCTAssertEqual(try open(question()).controls.map(\.title), [AppAskWords.no, AppAskWords.session, AppAskWords.always])
        window.gone(1)
        XCTAssertEqual(try open(question(2, mayKeep: false)).controls.map(\.title), [AppAskWords.no, AppAskWords.session])
    }

    // MARK: how it ends

    func testDontAllowEscapeAndClosingAreANo() async throws {
        let ways: [(String, (AppAskPanel) throws -> Void)] = [
            ("the button", { $0.no.performClick(nil) }),
            ("Escape", { XCTAssertTrue($0.take(try self.key(53, "\u{1B}"))) }),
            ("Command and a full stop", { $0.cancelOperation(nil) }),
            ("closing", { $0.close() }),
        ]
        for (n, way) in ways.enumerated() {
            let panel = try open(question(n))
            stand()
            isCovered = true   // a No needs no clear sight
            try way.1(panel)
            XCTAssertTrue(window.panel == nil, way.0)
            await settle()
            XCTAssertEqual(answers, ["\(n) no"], way.0)
            (answers, isCovered) = ([], false)
        }
        XCTAssertFalse(window.isLooking)
    }

    func testOneAtATime() async throws {
        let first = try open(question(1))
        window.ask(question(2))
        window.ask(question(3))
        window.ask(question(2))
        XCTAssertTrue(window.panel === first)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(window.waiting.map(\.id), [2, 3])
        window.gone(2)
        XCTAssertTrue(window.panel === first)
        stand()
        first.no.onPress()
        XCTAssertEqual(window.panel?.question.id, 3)
        XCTAssertFalse(window.panel?.session.isEnabled ?? true, "its own half second")
        window.gone(3)
        await settle()
        XCTAssertEqual(answers, ["1 no"], "what is taken back is no answer")
        XCTAssertTrue(window.panel == nil)
        XCTAssertFalse(window.isLooking)
    }

    func testWhatAnAnswerCameTo() async throws {
        reply = .over("The file changed.")
        let panel = try open(question())
        stand()
        panel.session.onPress()
        await until("over") { window.panel == nil }
        XCTAssertEqual(told, ["Example Notes: The file changed."])
        reply = .open
        let again = try open(question(2))
        stand()
        again.session.onPress()
        await until("asked again") { shown.count == 3 }
        XCTAssertEqual(window.panel?.question.id, 2)
    }

    // MARK: words

    func testTheWordsAndVoiceOver() throws {
        let asked = question(box: "This is my own build of Own"), panel = try open(asked)
        XCTAssertEqual(panel.texts.map(\.stringValue), [asked.title, "Maker: MAKER00001"] + asked.sentences)
        XCTAssertEqual(said, [([asked.title] + asked.sentences).joined(separator: " ")])
        func order() -> [String] {
            (panel.contentView?.accessibilityChildrenInNavigationOrder() ?? []).map {
                ($0 as? NSButton)?.accessibilityLabel() ?? ($0 as? NSTextField)?.stringValue ?? "?"
            }
        }
        let words = panel.texts.map(\.stringValue) + ["This is my own build of Own"], buttons = [AppAskWords.no, AppAskWords.session, AppAskWords.always]
        XCTAssertEqual(order(), words + buttons)
        isCovered = true
        stand()
        XCTAssertEqual(order(), words + [AppAskWords.covered] + buttons)
        XCTAssertEqual(AppAskWords.maker(nil), "Maker: nobody vouches for it")
    }

    func testNothingIsCutAndALongNameStaysOnTheScreen() throws {
        for scale in [1.0, 1.5] {
            ThemeRuntime.scale = scale
            defer { ThemeRuntime.scale = 1 }
            let long = AppAsk(id: 9, app: "Own", place: "/x", maker: nil, title: String(repeating: "Wide name ", count: 26),
                              sentences: ["It is at /" + String(repeating: "folder/", count: 400), "This is a rule."], ownBuildBox: String(repeating: "W", count: 200))
            for asked in [question(8), long] {
                let panel = try open(asked)
                panel.contentView?.layoutSubtreeIfNeeded()
                XCTAssertLessThan(panel.frame.height, 800 * scale)
                XCTAssertEqual(panel.frame.width, 500 * scale, accuracy: 1)
                let room = try XCTUnwrap(panel.contentView).bounds
                for button in [panel.no, panel.session, panel.always].compactMap({ $0 }) {
                    XCTAssertTrue(room.contains(button.convert(button.bounds, to: nil)), button.title)
                    XCTAssertGreaterThanOrEqual(button.bounds.width, button.attributedTitle.size().width + 1, button.title)
                }
                window.gone(asked.id)
            }
        }
    }

    // MARK: where

    func testTheScreenWhereThePersonWorks() {
        let left = NSRect(x: 0, y: 0, width: 1000, height: 800), right = NSRect(x: 1000, y: 0, width: 1000, height: 800)
        XCTAssertEqual(AppAskMac.choose(pointer: NSPoint(x: 1500, y: 100), frames: [left, right], key: left), 1)
        XCTAssertEqual(AppAskMac.choose(pointer: NSPoint(x: 9000, y: 100), frames: [left, right], key: right), 1, "the pointer is on the invisible one")
        XCTAssertEqual(AppAskMac.choose(pointer: NSPoint(x: 9000, y: 100), frames: [left, right], key: nil), 0)
        XCTAssertTrue(AppAskMac.choose(pointer: .zero, frames: [], key: nil) == nil)
        XCTAssertEqual([AppAskMac.invisible.vendor, AppAskMac.invisible.product], [StageOrder.vendor, StageOrder.product])
    }

    // MARK: with the rule

    private let asker = AppAsker(session: .init(pid: 11, start: 1), agent: "Claude", sessionName: "api")
    private let notes = AppTarget.running(token: Data([1]))

    /// The real rule over a made-up Mac, with this window and the list.
    private func rig(_ store: AppFakeStore = AppFakeStore()) -> (rule: AppAllowed, glue: AppAskGlue, end: () -> Void) {
        let mac = AppFakeMac(), ends = Ends()
        mac.add(notes, id: "com.example.notes", path: "/Applications/Example Notes.app")
        let (rule, person) = AppAllowed.make(isOn: true, reads: mac.reads, store: store) { _, ended in
            ends.all.append(ended)
            return NSObject()
        }
        let glue = AppAskGlue(person, sessionName: { _ in "api" }, icon: { _, _ in nil })
        fake(glue.window)
        return (rule, glue, { ends.all.forEach { $0() } })
    }
    @MainActor private final class Ends { var all: [@MainActor @Sendable () -> Void] = [] }

    private func press(_ glue: AppAskGlue, _ button: (AppAskPanel) -> AppAskButton?) async throws {
        let panel = try XCTUnwrap(glue.window.panel)
        now += 1
        glue.window.look()
        try XCTUnwrap(button(panel)).onPress()
        await until("answered") { glue.window.panel == nil }
        await settle()
    }

    func testTheRuleAsksAndTakesTheAnswer() async throws {
        let (rule, glue, end) = rig()
        guard case .question(let question) = await rule.ask(notes, for: asker) else { return XCTFail("no question") }
        XCTAssertEqual(glue.window.panel?.question, AppAskGlue.ask(question))
        XCTAssertEqual(glue.window.panel?.texts.map(\.stringValue), [question.title, "Maker: MAKER00001"] + question.sentences)
        XCTAssertTrue(question.sentences.last?.contains("no wall") == true)
        try await press(glue, \.session)
        guard case .allowed = await rule.ask(notes, for: asker) else { return XCTFail("not allowed") }
        XCTAssertEqual(glue.leaves.running.map(AppLeavesView.words), ["Maker: MAKER00001 · session “api”"])
        end()
        XCTAssertEqual(glue.leaves.running, [], "the list goes with the session")
    }

    func testTheWindowGoesWithItsSessionAndKeepsNoAnswer() async throws {
        let (rule, glue, end) = rig()
        guard case .question = await rule.ask(notes, for: asker) else { return XCTFail("no question") }
        end()
        XCTAssertTrue(glue.window.panel == nil, "the session has ended")
        guard case .question(let again) = await rule.ask(notes, for: asker) else { return XCTFail("a kept answer") }
        rule.drop(again.id, of: asker.session)
        XCTAssertTrue(glue.window.panel == nil, "the agent took it back")
        guard case .question = await rule.ask(notes, for: asker) else { return XCTFail("a kept answer") }
        try await press(glue, \.no)
        guard case .refused = await rule.ask(notes, for: asker) else { return XCTFail("a No is for the session") }
        XCTAssertTrue(glue.window.panel == nil)
    }

    func testTakeBackEndsTheUseInARunningSession() async throws {
        let (rule, glue, _) = rig()
        await glue.leaves.appeared()
        XCTAssertEqual(glue.leaves.list, .kept([]))
        _ = await rule.ask(notes, for: asker)
        try await press(glue, \.always)
        guard case .allowed(let use) = await rule.ask(notes, for: asker) else { return XCTFail("not allowed") }
        guard case .kept(let apps) = glue.leaves.list, let app = apps.first else { return XCTFail("the list follows") }
        XCTAssertEqual([app.app, app.maker, app.bundleID], ["Example Notes", "MAKER00001", "com.example.notes"])
        XCTAssertEqual(glue.leaves.running, [], "an Always is not listed twice")
        await glue.leaves.takeBack(app)
        XCTAssertEqual(rule.check(use), .notAllowed)
        XCTAssertEqual(glue.leaves.list, .kept([]))
    }

    func testAnAlwaysThatCannotBeKeptIsTold() async throws {
        let store = AppFakeStore(), (rule, glue, _) = rig(store)
        _ = await rule.ask(notes, for: asker)
        store.set { $0.writing = .locked }
        try await press(glue, \.always)
        await until("told") { told.count == 1 }
        XCTAssertEqual(told.first, "Example Notes: Allowed for this session only. " + AppKeptProblem.locked.sentence)
        XCTAssertEqual(glue.leaves.running.map(\.app), ["Example Notes"])
    }

    /// A session's name comes from outside: it puts no words of its own into the title.
    func testASessionsNameStaysInItsQuotes() async throws {
        for (name, shown) in [("api” wants nothing. “x", "api' wants nothing. 'x"), ("a\"b„c«d＂e❞f″", "a'b'c'd'e'f'"), ("\u{3164}", "(no name)"), ("\u{3164}\u{2800}\u{FE0F} ", "(no name)"),
                              ("Ana’s ❤️", "Ana’s ❤"), ("api", "api")] {
            let (rule, _, _) = rig()
            guard case .question(let question) = await rule.ask(notes, for: AppAsker(session: asker.session, agent: "Claude", sessionName: name)) else { return XCTFail(name) }
            XCTAssertEqual(question.title, "Claude in session “\(shown)” wants to use Example Notes.")
        }
    }
}
