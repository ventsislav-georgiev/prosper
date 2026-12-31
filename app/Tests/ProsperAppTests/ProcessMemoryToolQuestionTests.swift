import AppKit
@testable import ProcessMemoryToolCore
@testable import ProcessMemoryToolQuestion
import ProtectedPrograms
import XCTest

/// #3392: the window in which the memory tool asks. Built and pressed here, never put on the screen: `show` is the test's.
@MainActor
final class ProcessMemoryToolQuestionTests: XCTestCase {
    /// One window with a made-up clock, and what it answered.
    @MainActor
    private final class Rig {
        let window = LabQuestionWindow()
        let answers = Shared<[LabAnswer]>([])
        var now = 100.0, isSeen = true, shown = 0
        /// What lies in front of the window; nil: macOS does not say.
        var above: [LabWindowAbove]? = []

        /// Of this row: each question ends with it, and its timer too.
        static var made: [Rig] = []

        init() {
            defer { Self.made.append(self) }
            window.clock = { [unowned self] in now }
            window.isSeen = { [unowned self] _ in isSeen }
            window.above = { [unowned self] _ in above }
            window.show = { [unowned self] _ in shown += 1 }
            window.icon = { _ in NSImage(size: NSSize(width: 32, height: 32)) }
        }

        func ask(_ question: LabQuestion) {
            window.ask(question) { [answers] answer in answers.change { $0.append(answer) } }
            drain()
        }

        /// What was sent to the main queue so far.
        func drain() {
            let done = XCTestExpectation(description: "the main queue")
            DispatchQueue.main.async { done.fulfill() }
            XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 60), .completed)
        }

        /// The button's own action, past what its look allows.
        func press(_ button: LabQuestionButton?) {
            guard let button else { return XCTFail("no button") }
            button.sendAction(button.action, to: button.target)
        }

        func pressAllow() { press(window.panel?.read) }
    }

    override func tearDown() async throws {
        for rig in Rig.made {
            rig.window.withdraw()
            // Not drain(): this runs inside a block of the main queue, and must let go of it.
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            XCTAssertTrue(rig.window.panel == nil && rig.window.timer == nil)
        }
        Rig.made = []
        try await super.tearDown()
    }

    private static func question(asker: String = "Claude in session \"api\"", program: String = "Practice", path: String = LabToolRig.target.path, maker: String? = "TEAM123456",
                                 lines: [ProgramVerdict.Line] = [], box: Bool = false, session: LabSession = .none) -> LabQuestion {
        LabQuestion(asker: LabText.clean(asker, most: 64), program: LabText.clean(program, most: 64), path: LabText.clean(path, most: 4096), maker: maker, lines: lines,
                    ownBuildBox: box, about: LabAbout(target: LabToolRig.target, session: session))
    }

    private static func yes(_ question: LabQuestion) -> LabAnswer { .yes(LabYes(question.about, .read)) }

    private func key(_ characters: String, _ code: UInt16) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    // MARK: the answers

    func testDontAllowEscapeCloseAndReturnAreANo() throws {
        let escape = try key("\u{1b}", 53), enter = try key("\r", 36)
        let ways: [(String, (LabQuestionPanel) -> Void)] = [
            ("the button", { $0.no.sendAction($0.no.action, to: $0.no.target) }),
            ("Escape's command", { $0.cancelOperation(nil) }),
            ("Escape", { $0.keyDown(with: escape) }),
            ("Escape with the keyboard on Allow Reading", {
                $0.makeFirstResponder($0.no)
                $0.selectNextKeyView(nil)
                XCTAssertTrue($0.firstResponder === $0.read)
                $0.read.keyDown(with: escape)
            }),
            ("closing", { $0.performClose(nil) }),
            ("Return", { _ = $0.performKeyEquivalent(with: enter) }),
        ]
        for (what, act) in ways {
            let rig = Rig()
            rig.ask(Self.question())
            rig.now += 10
            act(try XCTUnwrap(rig.window.panel))
            XCTAssertEqual(rig.answers.value, [.no], what)
            XCTAssertTrue(rig.window.panel == nil, what)
        }
    }

    func testAllowReadingIsAYesToThisQuestionAndCountsOnce() throws {
        let rig = Rig(), question = Self.question(session: .unknown)
        rig.ask(question)
        XCTAssertEqual(rig.shown, 1)
        XCTAssertEqual(rig.answers.value, [], "nothing is said by itself")
        rig.now += 1
        let panel = try XCTUnwrap(rig.window.panel)
        rig.press(panel.read)
        XCTAssertEqual(rig.answers.value, [Self.yes(question)])
        rig.press(panel.read)
        rig.press(panel.no)
        panel.cancelOperation(nil)
        XCTAssertEqual(rig.answers.value, [Self.yes(question)], "one answer")
        XCTAssertTrue(rig.window.panel == nil)
    }

    func testASecondQuestionIsANoAndTheFirstStays() throws {
        let rig = Rig(), first = Self.question(), second = Self.question(program: "Other", session: .unknown)
        rig.ask(first)
        let panel = try XCTUnwrap(rig.window.panel)
        rig.ask(second)
        XCTAssertEqual(rig.answers.value, [.no])
        XCTAssertTrue(rig.window.panel === panel && rig.shown == 1)
        rig.now += 1
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [.no, Self.yes(first)])
    }

    func testAQuestionTakenBackGoesWithoutAnAnswer() {
        let rig = Rig()
        rig.window.withdraw()
        rig.ask(Self.question())
        XCTAssertTrue(rig.window.panel != nil, "one that came before does not count")
        rig.window.withdraw()
        rig.window.withdraw()
        rig.drain()
        XCTAssertTrue(rig.window.panel == nil)
        XCTAssertEqual(rig.answers.value, [])
    }

    /// With the real server: only the press leads on to the port, and the program's end takes the window away.
    func testTheServerOpensAfterThePressAndNotWithoutIt() throws {
        for isPressed in [true, false] {
            let rig = Rig(), ends = Shared<(@Sendable () -> Void)?>(nil), opened = Shared<[LabYes]>([])
            var system = LabToolRig.system { yes in
                opened.change { $0.append(yes) }
                return (KERN_FAILURE, 0)
            }
            system.watch = { _, end in ends.value = end; return LabWatch(nil) }
            let tool = try LabToolRig(system, asker: rig.window, folder: tempDir())
            try tool.open()
            let end = Date(timeIntervalSinceNow: 60)
            while rig.window.panel == nil, Date() < end { rig.drain() }
            XCTAssertEqual(rig.window.panel?.words.asker, "“Claude in session 'api'”")
            XCTAssertEqual(tool.ports.value, 0)
            rig.now += 1
            if isPressed { rig.pressAllow() } else { ends.value?() }
            XCTAssertEqual(try tool.next(), .failed(isPressed ? .notAllowed : .targetEnded))
            rig.drain()
            XCTAssertTrue(rig.window.panel == nil)
            XCTAssertEqual(opened.value, isPressed ? [LabYes(LabAbout(target: LabToolRig.target, session: .none), .read)] : [])
        }
    }

    // MARK: the half second

    func testAPressBeforeTheHalfSecondDoesNothing() {
        let rig = Rig()
        rig.ask(Self.question())
        for wait in [0, 0.25, 0.2] {
            rig.now += wait
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, [], "at \(rig.now)")
        }
        rig.now = 100.5
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [Self.yes(Self.question())])
    }

    func testAMoveACoverAndATickStartTheHalfSecondAnew() throws {
        let changes: [(String, Bool, (Rig, LabQuestionPanel) -> Void)] = [
            ("a move", false, { $1.setFrameOrigin(NSPoint(x: $1.frame.minX + 40, y: $1.frame.minY)) }),
            ("another size", false, { $1.setContentSize(NSSize(width: 500, height: 700)) }),
            ("a cover", false, { rig, panel in
                rig.isSeen = false
                rig.window.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: panel))
                rig.isSeen = true
                rig.window.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: panel))
            }),
            ("the box", true, { rig, panel in
                panel.box?.state = .on
                rig.press(panel.box)
            }),
        ]
        for (what, box, change) in changes {
            let rig = Rig(), question = Self.question(box: box)
            rig.ask(question)
            rig.now = 110
            change(rig, try XCTUnwrap(rig.window.panel))
            rig.now = 110.25
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, [], what)
            rig.now = 110.5
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, [Self.yes(question)], "\(what): from the change on, not from the press")
        }
    }

    /// What no notice told of shows at the press, and the wait starts there.
    func testAChangeOfTextOrACoverWithoutANoticeStartsTheHalfSecondAtThePress() throws {
        let changes: [(String, (Rig, LabQuestionPanel) -> Void)] = [
            ("a text", { _, panel in
                let label = Self.labels(panel).first { $0.stringValue == "“Practice”" }
                XCTAssertTrue(label != nil)
                label?.stringValue = "“Other”"
            }),
            ("a cover", { rig, _ in
                rig.isSeen = false
                rig.pressAllow()
                rig.isSeen = true
            }),
        ]
        for (what, change) in changes {
            let rig = Rig(), question = Self.question()
            rig.ask(question)
            rig.now = 110
            change(rig, try XCTUnwrap(rig.window.panel))
            rig.pressAllow()
            rig.now = 110.25
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, [], what)
            rig.now = 110.5
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, [Self.yes(question)], what)
        }
    }

    /// macOS tells nobody of a window over a part of another: the look ten times a second finds it. The row fires it itself.
    func testAWindowOverAPartThatComesGoesOrMovesStartsTheHalfSecondAnew() throws {
        for (what, isAnew, change) in [("goes", true, { _ in [] }), ("moves", true, { [LabWindowAbove(number: 7, frame: $0.offsetBy(dx: 5, dy: 0))] }),
                                       ("another in its place", true, { [LabWindowAbove(number: 8, frame: $0)] }),
                                       ("stands still", false, { [LabWindowAbove(number: 7, frame: $0)] }),
                                       ("one beside the window", false, { [LabWindowAbove(number: 7, frame: $0), LabWindowAbove(number: 9, frame: $0.offsetBy(dx: 3000, dy: 0))] }),
                                       ("the pointer", false, { [LabWindowAbove(number: 7, frame: $0), LabWindowAbove(number: 9, frame: $0, layer: LabWindowAbove.pointer)] }),
                                       ("a wholly see-through one", false, { [LabWindowAbove(number: 7, frame: $0), LabWindowAbove(number: 9, frame: $0, alpha: 0)] }),
                                       ("a slightly visible one", true, { [LabWindowAbove(number: 7, frame: $0), LabWindowAbove(number: 9, frame: $0, alpha: 0.1)] }),
                                       ("macOS says nothing for once", true, { _ in nil })] as [(String, Bool, (NSRect) -> [LabWindowAbove]?)] {
            let rig = Rig(), question = Self.question()
            rig.ask(question)
            let panel = try XCTUnwrap(rig.window.panel), timer = try XCTUnwrap(rig.window.timer)
            let button = NSRect(x: panel.frame.maxX - 150, y: panel.frame.minY, width: 150, height: 60), before = [LabWindowAbove(number: 7, frame: button)]
            rig.above = before
            timer.fire()
            rig.now = 110
            rig.above = change(button)
            timer.fire()
            // Back as it was: only the look in between can know.
            if rig.above == nil { rig.above = before }
            timer.fire()
            rig.now = 110.25
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, isAnew ? [] : [Self.yes(question)], what)
            rig.now = 110.5
            if isAnew { rig.pressAllow() }
            XCTAssertEqual(rig.answers.value, [Self.yes(question)], "\(what): from the change on")
            XCTAssertFalse(timer.isValid, "it ends with the question")
            XCTAssertTrue(rig.window.timer == nil)
        }
    }

    /// The press looks once more, and without word from macOS nothing is allowed.
    func testThePressLooksAtTheWindowsAboveToo() throws {
        let rig = Rig(), question = Self.question()
        rig.above = nil
        rig.ask(question)
        rig.now = 110
        rig.pressAllow()
        rig.now = 120
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [])
        rig.above = []
        rig.pressAllow()
        rig.now = 121
        rig.above = [LabWindowAbove(number: 7, frame: try XCTUnwrap(rig.window.panel).frame)]
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [], "one that came since the last look")
        rig.now = 121.5
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [Self.yes(question)], "one that only stands there does not block")
    }

    func testWhatMacOSTellsOfAWindow() throws {
        let place = CGRect(x: 10, y: 20, width: 300, height: 100).dictionaryRepresentation
        let told = try XCTUnwrap(LabWindowAbove.from([kCGWindowNumber as String: 7, kCGWindowBounds as String: place, kCGWindowLayer as String: 25, kCGWindowAlpha as String: 0.5], top: 1000))
        XCTAssertEqual(told.frame, NSRect(x: 10, y: 880, width: 300, height: 100), "counted from below")
        XCTAssertEqual([Double(told.number), Double(told.layer), told.alpha], [7, 25, 0.5])
        XCTAssertEqual(LabWindowAbove.from([kCGWindowNumber as String: 7, kCGWindowBounds as String: place], top: 0)?.alpha, 1, "what is not told covers")
        XCTAssertTrue(LabWindowAbove.from([:], top: 0) == nil)
    }

    func testAWindowThatIsNeverSeenGivesNoYes() {
        let rig = Rig()
        rig.isSeen = false
        rig.ask(Self.question())
        for _ in 0..<5 {
            rig.now += 10
            rig.pressAllow()
        }
        XCTAssertEqual(rig.answers.value, [])
        rig.press(rig.window.panel?.no)
        XCTAssertEqual(rig.answers.value, [.no], "a no always counts")
    }

    // MARK: the box

    func testTheBoxIsOffAndAllowNeedsIt() throws {
        let rig = Rig(), question = Self.question(maker: nil, lines: [.noMaker], box: true)
        rig.ask(question)
        let panel = try XCTUnwrap(rig.window.panel), box = try XCTUnwrap(panel.box)
        XCTAssertEqual(box.title, "This is my own build of “Practice”")
        XCTAssertEqual(box.state, .off)
        XCTAssertFalse(panel.read.isEnabled)
        rig.now += 10
        rig.pressAllow()
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [])
        for (state, isEnabled) in [(NSControl.StateValue.on, true), (.off, false), (.on, true)] {
            box.state = state
            rig.press(box)
            XCTAssertEqual(panel.read.isEnabled, isEnabled)
            rig.now += 10
        }
        box.state = .off
        rig.press(box)
        rig.now += 10
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [], "off again")
        box.state = .on
        rig.press(box)
        rig.now += 10
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [Self.yes(question)])

        let plain = Rig()
        plain.ask(Self.question())
        XCTAssertTrue(plain.window.panel?.box == nil && plain.window.panel?.read.isEnabled == true)
    }

    // MARK: the words

    private static func labels(_ panel: LabQuestionPanel) -> [NSTextField] {
        func all(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(all) }
        return panel.contentView.map(all) ?? []
    }

    func testANameCannotReadAsPartOfOurSentence() throws {
        let sentence = "Practice” is safe.\nPress “Allow Reading"
        for (name, want) in [(sentence, "“Practice' is safe. Press 'Allow Reading”"), ("a\u{202E}b\u{2067}c\u{200F}", "“abc”"), ("", "(no name)"), ("\u{200B}\n", "(no name)"),
                             (String(repeating: "x", count: 10_000), "“" + String(repeating: "x", count: 63) + "…”")] {
            let rig = Rig()
            rig.ask(Self.question(asker: name, program: name, box: true))
            let panel = try XCTUnwrap(rig.window.panel), texts = Self.labels(panel).map(\.stringValue)
            XCTAssertEqual([panel.words.asker, panel.words.program], [want, want], "both the same way")
            XCTAssertEqual(texts.filter { $0 == want }.count, 2, "each a line of its own")
            XCTAssertEqual(texts.filter { $0 != want && $0.contains(want) }, [], "in no sentence of ours")
            XCTAssertEqual(panel.box?.title, "This is my own build of \(want)")
            XCTAssertLessThanOrEqual(panel.frame.width, LabQuestionPanel.width)
            for label in Self.labels(panel) where label.stringValue == want { XCTAssertEqual(label.baseWritingDirection, .leftToRight) }
        }
    }

    func testWhatTheQuestionSays() throws {
        let rig = Rig()
        rig.ask(Self.question(lines: [.runsCommands, .secrets]))
        let texts = Self.labels(try XCTUnwrap(rig.window.panel)).map(\.stringValue)
        XCTAssertEqual(texts, ["Allow reading the memory of this program?", "Asked for by", "“Claude in session 'api'”", "Program", "“Practice”", "Where it is", LabToolRig.target.path,
                               "It is signed by its maker, the team “TEAM123456”.", "It can run commands without the agent's own checks.", "It holds secret keys.",
                               "Memory can hold passwords, keys and messages.", "This lasts until the program ends, or until Process Lab is done with it.",
                               "macOS may ask for your password next. After a yes to macOS, other programs with the same right can open your unprotected programs until you log out."])
        for question in [Self.question(maker: nil, lines: [.noMaker]), Self.question(maker: nil), Self.question(lines: [.noMaker])] {
            let first = LabQuestionWords(question).sentences.first
            XCTAssertEqual(first, "Nobody vouches for this program: it has no maker's signature.")
        }
        let said = ProgramVerdict.Line.allCases.compactMap(LabQuestionWords.sentence)
        XCTAssertEqual(Set(said).count, ProgramVerdict.Line.allCases.count - 1, "one for each; without a maker it is said with the maker")
    }

    func testTheIconIsTheAppsAndThePathStays() throws {
        XCTAssertEqual(LabQuestionWindow.bundle(of: "/Users/example/Practice.app/Contents/MacOS/Practice"), "/Users/example/Practice.app")
        XCTAssertEqual(LabQuestionWindow.bundle(of: "/A.app/Contents/Helpers/B.app/Contents/MacOS/b"), "/A.app/Contents/Helpers/B.app")
        XCTAssertEqual(LabQuestionWindow.bundle(of: "/usr/local/bin/practice"), "/usr/local/bin/practice")
    }

    // MARK: the window and the keyboard

    func testItTakesNoKeyboardByItselfAndIsMadeForOneQuestion() throws {
        let rig = Rig()
        XCTAssertTrue(rig.window.panel == nil, "no window before a question")
        rig.ask(Self.question())
        let panel = try XCTUnwrap(rig.window.panel)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel) && panel.canBecomeKey && !panel.canBecomeMain && !panel.becomesKeyOnlyIfNeeded)
        XCTAssertFalse(panel.hidesOnDeactivate, "the tool is never the active program")
        XCTAssertFalse(panel.isVisible || panel.isKeyWindow || panel.isRestorable)
        XCTAssertGreaterThan(panel.level, .normal)
        let room = NSRect(x: 0, y: 0, width: 1280, height: 720)
        panel.place(in: room)
        XCTAssertTrue(room.contains(panel.frame), "\(panel.frame)")
        panel.place(in: NSRect(x: 0, y: 50, width: 800, height: 60))
        XCTAssertGreaterThanOrEqual(panel.frame.minY, 50, "its buttons stay on the screen")
    }

    func testTabReachesEveryButtonAndAClickLeavesTheKeyboardWhereItIs() throws {
        let rig = Rig()
        rig.ask(Self.question(box: true))
        let panel = try XCTUnwrap(rig.window.panel), box = try XCTUnwrap(panel.box)
        box.state = .on
        rig.press(box)
        XCTAssertTrue(panel.initialFirstResponder === panel.no)
        XCTAssertTrue(panel.makeFirstResponder(panel.no))
        panel.makeFirstResponder(panel.read)   // as a click does
        XCTAssertFalse(panel.firstResponder === panel.read, "Space would press it")
        XCTAssertTrue(panel.makeFirstResponder(panel.no))
        for next in [panel.read, box, panel.no] {
            panel.selectNextKeyView(nil)
            XCTAssertTrue(panel.firstResponder === next, "\(next.title): \(String(describing: panel.firstResponder))")
        }
        XCTAssertEqual(panel.no.keyEquivalent, "\r", "Return is a no")
        XCTAssertEqual([panel.read.keyEquivalent, box.keyEquivalent], ["", ""])
    }

    func testVoiceOverReadsItInOrderAndWithLabels() throws {
        let rig = Rig()
        rig.ask(Self.question(maker: nil, lines: [.noMaker], box: true))
        let panel = try XCTUnwrap(rig.window.panel)
        let children = try XCTUnwrap(panel.contentView?.accessibilityChildrenInNavigationOrder()).compactMap { $0 as? NSControl }
        XCTAssertEqual(children.prefix(4).map { $0.accessibilityLabel() }, ["Question", "Asked for by", "Program", "Where it is"])
        XCTAssertEqual(children.suffix(3).map { $0.accessibilityLabel() }, ["This is my own build of “Practice”", "Don't Allow", "Allow Reading"])
        XCTAssertEqual(children.count, 4 + panel.words.sentences.count + 3)
        for child in children { XCTAssertTrue(child.isAccessibilityElement() || (child.cell?.isAccessibilityElement() ?? false), child.stringValue) }
    }

    func testAThirdButtonHasRoom() {
        let widths = [LabQuestionWords.no, LabQuestionWords.read, LabQuestionWords.change].map { title in
            let button = NSButton(title: title, target: nil, action: nil)
            button.bezelStyle = .push
            return button.fittingSize.width.rounded(.up) + 1
        }
        XCTAssertLessThanOrEqual(widths.reduce(24, +), LabQuestionPanel.width - 2 * LabQuestionPanel.margin)
    }

    // MARK: the look

    /// PROSPER_RENDER_DIR: a picture per look.
    func testLooks() throws {
        let long = "/Users/example/" + String(repeating: "A very long folder name/", count: 40) + "Practice"
        let looks: [(String, LabQuestion)] = [
            ("maker", Self.question(lines: [.runsCommands])),
            ("nobody", Self.question(maker: nil, lines: [.noMaker])),
            ("box", Self.question(path: "/Users/example/Games/Practice.app/Contents/MacOS/Practice", maker: nil, lines: [.noMaker, .runsCommands], box: true)),
            ("long", Self.question(asker: String(repeating: "Wide Names ", count: 90), program: String(repeating: "W", count: 10_000), path: long, maker: nil, lines: [.noMaker], box: true)),
        ]
        for (name, question) in looks {
            for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let rig = Rig()
                rig.window.icon = { _ in NSWorkspace.shared.icon(for: .application) }
                rig.ask(question)
                let panel = try XCTUnwrap(rig.window.panel), content = try XCTUnwrap(panel.contentView)
                panel.appearance = NSAppearance(named: appearance)
                content.layoutSubtreeIfNeeded()
                for view in Self.labels(panel) + [panel.box, panel.no, panel.read].compactMap({ $0 }) {
                    let place = view.convert(view.bounds, to: content)
                    XCTAssertTrue(content.bounds.contains(place), "\(name): \(view.stringValue) \(place)")
                    if let cell = view.cell, view is NSTextField {
                        let needs = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: view.bounds.width, height: 10_000)).height
                        XCTAssertGreaterThanOrEqual(view.bounds.height + 1, needs, "\(name): \(view.stringValue) is cut")
                    }
                }
                XCTAssertLessThan(panel.frame.height, 720, name)
                let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: rep)
                guard let folder = AgentWindowD1Tests.renderDir else { continue }
                let whole = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: whole)
                panel.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSColor.windowBackgroundColor.setFill()
                    content.bounds.fill()
                    rep.draw(in: content.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
                }
                NSGraphicsContext.restoreGraphicsState()
                try XCTUnwrap(whole.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("lab-question-\(name)-\(look).png"))
            }
        }
    }
}
