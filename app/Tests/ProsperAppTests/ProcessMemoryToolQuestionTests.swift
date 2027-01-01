import AppKit
import LocalAuthentication
import notify
@testable import ProcessMemoryCore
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
        /// What the kernel says; nothing of a number that is not in it.
        var programs = ProcessMemoryToolQuestionTests.programs
        /// For which numbers it was asked.
        var askedFor: [pid_t] = []
        var said: [String] = []
        /// What macOS was asked about the person, and how often that was taken away. Never the real question.
        var reasons: [String] = [], cancelled = 0
        /// Says what macOS answers, for each question in turn.
        var tells: [@Sendable (LabPresence) -> Void] = []

        /// The list of event taps; nil: macOS does not say. Always made up.
        var taps: [CGEventTapInformation]? = []
        /// How often the list was read, and whether macOS told of a change since it was last asked.
        var tapsRead = 0, tapsChanged = false

        /// Of this row: each question ends with it, and its timer too.
        static var made: [Rig] = []

        init() {
            defer { Self.made.append(self) }
            window.clock = { [unowned self] in now }
            window.isSeen = { [unowned self] _ in isSeen }
            window.above = { [unowned self] _ in above }
            window.whose = { [unowned self] pid in
                askedFor.append(pid)
                return programs[pid]
            }
            window.taps = { [unowned self] in
                tapsRead += 1
                return taps
            }
            window.tapNotice = { [unowned self] in { [unowned self] in
                defer { tapsChanged = false }
                return tapsChanged
            } }
            window.prosper = { ProcessMemoryToolQuestionTests.prosper }
            window.say = { [unowned self] _, text in said.append(text) }
            window.show = { [unowned self] _ in shown += 1 }
            window.confirm = { [unowned self] reason, answer in
                reasons.append(reason)
                tells.append(answer)
                return { [weak self] in self?.cancelled += 1 }
            }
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

        /// The button's own action, past what its look allows. By the person's hand, where that makes a difference.
        func press(_ button: LabQuestionButton?) {
            guard let button else { return XCTFail("no button") }
            if let yes = button as? LabYesButton { yes.press(byHand: true) } else { button.sendAction(button.action, to: button.target) }
        }

        /// As another program presses it, or help by voice.
        func pressFromOutside(_ button: LabQuestionButton?) {
            guard let button else { return XCTFail("no button") }
            button.sendAction(button.action, to: button.target)
        }

        /// macOS' answer to its last question about the person.
        func macOS(_ says: LabPresence) {
            guard let tell = tells.last else { return XCTFail("macOS was not asked") }
            tell(says)
            drain()
        }

        func pressAllow() { press(window.panel?.read) }

        /// As the timer does ten times a second.
        func look(_ windows: [LabWindowAbove]?) {
            above = windows
            window.timer?.fire()
        }
    }

    /// Made-up numbers: macOS' window server and Dock, and programs of the person.
    nonisolated private static let server: pid_t = 400, dock: pid_t = 600, painter: pid_t = 5000, other: pid_t = 5001, third: pid_t = 5002, unknown: pid_t = 5003
    nonisolated private static let prosper: pid_t = 300, script: pid_t = 601, copied: pid_t = 602
    nonisolated private static let dockPath = "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"
    /// Made-up programs in the two folders of macOS' help for the eyes.
    nonisolated private static let support = "/System/Library/PrivateFrameworks/AccessibilitySupport.framework/Versions/"
    nonisolated private static let visuals = support + "A/Resources/Visuals.app/Contents/MacOS/Visuals"
    nonisolated private static let visualSupport = "/System/Library/PrivateFrameworks/UniversalAccess.framework/Versions/A/Resources/Support.app/Contents/MacOS/Support"
    nonisolated fileprivate static let programs: [pid_t: LabFacts] = [
        server: facts(server, "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer", user: getuid() + 1), dock: facts(dock, dockPath, flags: LabSystem.platform),
        script: facts(script, "/usr/bin/osascript", flags: LabSystem.platform), copied: facts(copied, "/System/Library/CoreServices/Copied.app/Contents/MacOS/Copied"),
        painter: facts(painter, "/Applications/Painter.app/Contents/MacOS/paint"), other: facts(other, "/usr/local/bin/borders"), third: facts(third, "/Users/example/third"),
    ]
    nonisolated private static func facts(_ pid: pid_t, _ path: String?, user: uid_t = getuid(), flags: UInt32 = 0) -> LabFacts {
        LabFacts(pid: pid, unique: UInt64(pid), version: 1, users: [user, user, user], path: path, flags: flags)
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
                                 lines: [ProgramVerdict.Line] = [], box: Bool = false, session: LabSession = .none, wish: LabYes.Right = .read, reach: LabReach = .lab) -> LabQuestion {
        LabQuestion(asker: LabText.clean(asker, most: 64), program: LabText.clean(program, most: 64), path: LabText.clean(path, most: 4096), maker: maker, lines: lines,
                    ownBuildBox: box, about: LabAbout(target: LabToolRig.target, session: session), reach: reach, wish: wish)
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
            try tool.open(reach: .lab)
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

    // MARK: reading, and changing too (#3418)

    /// What is asked, and the button that is pressed.
    private static let ways: [(name: String, wish: LabYes.Right, right: LabYes.Right)] = [("reading", .read, .read), ("both at once", .read, .change), ("changing too", .change, .change)]
    private static func button(_ panel: LabQuestionPanel, _ right: LabYes.Right) -> LabYesButton { right == .change ? panel.change : panel.read }
    private static func titles(_ panel: LabQuestionPanel) -> [String] {
        func all(_ view: NSView) -> [LabQuestionButton] { (view as? LabQuestionButton).map { [$0] } ?? view.subviews.flatMap(all) }
        return panel.contentView.map(all)?.map(\.title) ?? []
    }

    func testEachWishHasItsAnswersAndEachSaysWhatItCarries() throws {
        for (wish, titles) in [(LabYes.Right.read, ["Don't Allow", "Allow Reading", "Allow Reading and Changing"]), (.change, ["Don't Allow", "Allow Changing"])] {
            let rig = Rig()
            rig.ask(Self.question(wish: wish))
            let panel = try XCTUnwrap(rig.window.panel)
            XCTAssertEqual(Self.titles(panel), titles)
            XCTAssertEqual(panel.right(of: panel.read), wish == .read ? .read : nil)
            XCTAssertEqual(panel.right(of: panel.change), .change)
            XCTAssertTrue(panel.right(of: panel.no) == nil)
        }
        let words = LabQuestionWords(Self.question(wish: .change))
        XCTAssertEqual(words.title, "Allow changing the memory of this program?")
        XCTAssertEqual(words.sentences, ["It is signed by its maker, the team “TEAM123456”.",
                                         "Prosper can change values in the memory of this program. The program can crash or lose what is not saved.",
                                         "If you don't allow it, the program stays open for reading.",
                                         "This lasts until the program ends, until you press Stop Changing, or until Process Lab is done with it.",
                                         "macOS may ask for your password at the first change."])
    }

    /// #3559: started as only reading: one yes, whatever the wish is, and the button for changing allows nothing.
    func testOnlyReadingHasOneYesAndSaysWhatItMeans() throws {
        for wish in [LabYes.Right.read, .change] {
            let rig = Rig(), question = Self.question(lines: [.runsCommands], wish: wish, reach: .onlyReading)
            rig.ask(question)
            rig.now += 10
            let panel = try XCTUnwrap(rig.window.panel)
            XCTAssertEqual(Self.titles(panel), ["Don't Allow", "Allow Reading"])
            XCTAssertEqual(panel.yeses.map(\.right), [.read])
            XCTAssertTrue(panel.right(of: panel.change) == nil)
            XCTAssertEqual(panel.title, "Prosper", "the lab has nothing to do with it")
            XCTAssertEqual(panel.words.title, "Allow reading the memory of this program?")
            XCTAssertEqual(panel.words.sentences, [
                "It is signed by its maker, the team “TEAM123456”.", "It can run commands without the agent's own checks.",
                "Memory can hold passwords, keys and messages. Whoever sees your screen sees them too. An agent that may look at your screen sees what the windows with this memory show.",
                "Prosper can only read this program here, not change it. It keeps nothing unless you save a piece to a file.",
                "This lasts until the program ends, you close the windows with its memory, your screen locks, or nothing was read for ten minutes.",
                "macOS may ask for your password next. After a yes to macOS, other programs with the same right can open your unprotected programs until you log out.",
            ])
            rig.press(panel.change)
            XCTAssertEqual(rig.answers.value, [])
            rig.press(panel.read)
            XCTAssertEqual(rig.answers.value, [Self.yes(question)])
        }
        let lab = Rig()
        lab.ask(Self.question())
        XCTAssertEqual(lab.window.panel?.title, "Prosper Process Lab")
    }

    /// One way for all: the half second, a cover, a window that is not seen, the box, the question taken back, and one answer.
    func testEveryWayToAYesHasTheSameGuards() throws {
        for way in Self.ways {
            let rig = Rig(), question = Self.question(box: true, wish: way.wish)
            rig.ask(question)
            let panel = try XCTUnwrap(rig.window.panel), button = Self.button(panel, way.right)
            func refused(_ what: String) { rig.press(button); XCTAssertEqual(rig.answers.value, [], "\(way.name): \(what)") }
            rig.now = 110
            XCTAssertFalse(button.isEnabled, way.name)
            refused("without the box")
            panel.box?.state = .on
            rig.press(panel.box)
            XCTAssertTrue(button.isEnabled, way.name)
            refused("at once")
            rig.now += 0.25
            refused("too early")
            rig.look([LabWindowAbove(number: 1, owner: Self.painter, frame: panel.frame)])
            XCTAssertFalse(button.isEnabled, way.name)
            rig.now += 10
            refused("under a stranger's window")
            rig.look([])
            rig.isSeen = false
            rig.now += 10
            refused("not seen")
            rig.isSeen = true
            refused("seen again just now")
            rig.now += 0.5
            rig.press(button)
            rig.press(button)
            XCTAssertEqual(rig.answers.value, [.yes(LabYes(question.about, way.right))], way.name)

            let back = Rig()
            back.ask(Self.question(wish: way.wish))
            let gone = try XCTUnwrap(back.window.panel)
            back.now += 10
            back.window.withdraw()
            back.drain()
            back.press(Self.button(gone, way.right))
            XCTAssertEqual(back.answers.value, [], "\(way.name): taken back")
        }
    }

    func testNoKeyByItselfAllowsChanging() throws {
        let enter = try key("\r", 36)
        for (wish, tabs) in [(LabYes.Right.read, 2), (.change, 1)] {
            let rig = Rig()
            rig.ask(Self.question(wish: wish))
            rig.now += 10
            let panel = try XCTUnwrap(rig.window.panel)
            XCTAssertEqual(panel.no.keyEquivalent, "\r")
            for yes in panel.yeses {
                XCTAssertEqual(yes.button.keyEquivalent, "")
                XCTAssertTrue(yes.button.bezelColor == nil && yes.button.contentTintColor == nil, "no more inviting than the others")
            }
            XCTAssertTrue(panel.initialFirstResponder === panel.no)
            panel.makeFirstResponder(panel.no)
            panel.makeFirstResponder(panel.change)   // as a click does
            XCTAssertFalse(panel.firstResponder === panel.change, "Space would press it")
            panel.makeFirstResponder(panel.no)
            for _ in 0..<tabs { panel.selectNextKeyView(nil) }
            XCTAssertTrue(panel.firstResponder === panel.change, "only by the person's own Tab")
            _ = panel.performKeyEquivalent(with: enter)
            XCTAssertEqual(rig.answers.value, [.no], "Return is a no there too")
        }
    }

    // MARK: who pressed it (#3425)

    /// As macOS made them in the measurement: a sender's number is in what it sends, and 0 in what a device sends. Made here, sent nowhere.
    private static func event(_ type: CGEventType, pid: Int64 = 0, state: CGEventSourceStateID = .hidSystemState, at place: NSPoint = .zero, key: CGKeyCode = 49, repeats: Bool = false, flags: CGEventFlags? = nil) throws -> NSEvent {
        func made(_ point: CGPoint) throws -> CGEvent {
            let event = type == .keyDown ? CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true)
                : CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            return try XCTUnwrap(event)
        }
        var made1 = try made(.zero)
        if type != .keyDown {   // macOS counts down from the top of the screen
            let top = try XCTUnwrap(NSEvent(cgEvent: made1)).locationInWindow
            made1 = try made(CGPoint(x: place.x - top.x, y: top.y - place.y))
        }
        made1.setIntegerValueField(.eventSourceUnixProcessID, value: pid)
        made1.setIntegerValueField(.eventSourceStateID, value: Int64(state.rawValue))
        if repeats { made1.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        if let flags { made1.flags = flags }
        return try XCTUnwrap(NSEvent(cgEvent: made1))
    }

    func testWhichEventsComeFromTheHand() throws {
        for type in [CGEventType.keyDown, .leftMouseDown] {
            XCTAssertTrue(LabYesButton.isByHand(try Self.event(type)))
            XCTAssertFalse(LabYesButton.isByHand(try Self.event(type, pid: 4711)), "sent, and it says it is a device")
            XCTAssertFalse(LabYesButton.isByHand(try Self.event(type, state: .combinedSessionState)))
            XCTAssertFalse(LabYesButton.isByHand(try Self.event(type, pid: 4711, state: .privateState)))
        }
        XCTAssertFalse(LabYesButton.isByHand(try key(" ", 49)), "one that no device made")
    }

    /// #3438: a Tab as the panel gets it from the program's own queue; it is given to it here and sent nowhere.
    private static func tab(_ panel: LabQuestionPanel, pid: Int64 = 0, flags: CGEventFlags = []) throws { panel.sendEvent(try event(.keyDown, pid: pid, key: 48, flags: flags)) }
    /// From Don't Allow to the button, by the hand.
    private static func tabs(_ panel: LabQuestionPanel, to button: LabYesButton) throws {
        panel.makeFirstResponder(panel.no)
        for _ in 0...(panel.yeses.firstIndex { $0.button === button } ?? 0) { try tab(panel) }
        XCTAssertTrue(panel.firstResponder === button)
    }

    /// The button's own mouse and keyboard, with events that were made up here and sent nowhere.
    func testOnlyAPressByTheHandCountsAtOnce() throws {
        let sender: Int64 = 4711
        for way in Self.ways {
            for (what, down, up, isYes) in [("a click", Int64(0), Int64(0), true), ("a click that was sent", sender, sender, false), ("sent down", sender, 0, false), ("sent up", 0, sender, false)] {
                let rig = Rig(), question = Self.question(wish: way.wish)
                rig.ask(question)
                rig.now += 1
                let panel = try XCTUnwrap(rig.window.panel), button = Self.button(panel, way.right)
                panel.contentView?.layoutSubtreeIfNeeded()
                let place = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                var rest = [try Self.event(.leftMouseDragged, at: place), try Self.event(.leftMouseUp, pid: up, at: place)]
                button.next = { _ in rest.isEmpty ? nil : rest.removeFirst() }
                button.mouseDown(with: try Self.event(.leftMouseDown, pid: down, at: place))
                XCTAssertEqual(rig.answers.value, isYes ? [.yes(LabYes(question.about, way.right))] : [], "\(way.name): \(what)")
                XCTAssertEqual(rig.reasons.count, isYes ? 0 : 1, "\(way.name): \(what)")
            }
            for (what, pid, isYes) in [("Space", Int64(0), true), ("Space that was sent", sender, false)] {
                let rig = Rig(), question = Self.question(wish: way.wish)
                rig.ask(question)
                rig.now += 1
                let panel = try XCTUnwrap(rig.window.panel), button = Self.button(panel, way.right)
                try Self.tabs(panel, to: button)
                button.keyDown(with: try Self.event(.keyDown, repeats: true))
                XCTAssertEqual([rig.answers.value.count, rig.reasons.count], [0, 0], "one that is held down")
                button.keyDown(with: try Self.event(.keyDown, pid: pid))
                XCTAssertEqual(rig.answers.value, isYes ? [.yes(LabYes(question.about, way.right))] : [], "\(way.name): \(what)")
                XCTAssertEqual(rig.reasons.count, isYes ? 0 : 1, "\(way.name): \(what)")
            }
        }
    }

    // MARK: other programs that get the events first (#3475)

    private static let mouse: [CGEventType] = [.leftMouseDown, .leftMouseUp], keys: [CGEventType] = [.keyDown]
    /// A made-up line of macOS' list. No tap is made.
    private static func tap(_ id: UInt32, _ pid: pid_t, _ types: [CGEventType], _ options: CGEventTapOptions = .defaultTap, isOn: Bool = true) -> CGEventTapInformation {
        var tap = CGEventTapInformation()
        (tap.eventTapID, tap.tappingProcess, tap.options, tap.enabled) = (id, pid, options, isOn)
        tap.eventsOfInterest = types.reduce(0) { $0 | 1 << CGEventMask($1.rawValue) }
        return tap
    }
    private static func click(_ panel: LabQuestionPanel, _ button: LabYesButton) throws {
        panel.contentView?.layoutSubtreeIfNeeded()
        let place = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        var rest = [try event(.leftMouseUp, at: place)]
        button.next = { _ in rest.popLast() }
        button.mouseDown(with: try event(.leftMouseDown, at: place))
    }
    private static func space(_ panel: LabQuestionPanel, _ button: LabYesButton) throws {
        try tabs(panel, to: button)
        panel.sendEvent(try event(.keyDown))
    }
    /// Presses as the hand does: at once a yes, or macOS asks, and its yes is one.
    private func press(_ what: String, isAtOnce: Bool, _ press: (LabQuestionPanel, LabYesButton) throws -> Void, line: UInt = #line, _ taps: (Rig, (_ now: Double) -> Void) -> Void) throws {
        for way in Self.ways {
            let rig = Rig(), question = Self.question(wish: way.wish)
            rig.now = 100
            var panel: LabQuestionPanel?
            taps(rig) { now in
                if rig.window.panel == nil, panel == nil { rig.ask(question) }
                panel = rig.window.panel
                rig.now = 100 + now
                rig.window.timer?.fire()
            }
            let here = try XCTUnwrap(panel, what, line: line)
            try press(here, Self.button(here, way.right))
            let yes = [LabAnswer.yes(LabYes(question.about, way.right))]
            XCTAssertEqual(rig.answers.value, isAtOnce ? yes : [], "\(way.name): \(what)", line: line)
            XCTAssertEqual(rig.reasons.count, isAtOnce ? 0 : 1, "\(way.name): \(what)", line: line)
            guard !isAtOnce, !rig.tells.isEmpty else { continue }
            rig.macOS(.yes)
            XCTAssertEqual(rig.answers.value, yes, "\(way.name): \(what): nothing is refused", line: line)
        }
    }

    func testAnotherProgramsActiveTapTakesTheHandAway() throws {
        let all: [(String, [CGEventTapInformation]?, click: Bool, space: Bool)] = [
            ("none", [], true, true), ("macOS does not say", nil, false, false),
            ("the mouse", [Self.tap(1, Self.painter, Self.mouse)], false, true), ("the keys", [Self.tap(1, Self.painter, Self.keys)], true, false),
            ("both", [Self.tap(1, Self.painter, Self.keys + Self.mouse)], false, false), ("two of them", [Self.tap(1, Self.painter, Self.keys), Self.tap(2, Self.other, Self.mouse)], false, false),
            ("it only listens", [Self.tap(1, Self.painter, Self.keys + Self.mouse, .listenOnly)], true, true),
            ("it is off, and can be switched on between two looks", [Self.tap(1, Self.painter, Self.keys + Self.mouse, isOn: false)], false, false),
            ("one that is off and only listens", [Self.tap(1, Self.painter, Self.keys + Self.mouse, .listenOnly, isOn: false)], true, true),
            ("Prosper's own", [Self.tap(1, Self.prosper, Self.keys + Self.mouse)], true, true), ("of macOS", [Self.tap(1, Self.dock, Self.keys + Self.mouse)], true, true),
            ("behind one of macOS", [Self.tap(1, Self.dock, Self.mouse), Self.tap(2, Self.painter, Self.mouse)], false, true),
            ("a program of Apple's that runs any script", [Self.tap(1, Self.script, Self.mouse)], false, true),
            ("in the folder, without Apple's mark", [Self.tap(1, Self.copied, Self.mouse)], false, true),
            ("nothing is known of it", [Self.tap(1, Self.unknown, Self.keys)], true, false),
        ]
        for (what, taps, click, space) in all {
            func setUp(_ rig: Rig, _ to: (Double) -> Void) {
                rig.taps = taps
                to(0)
                to(1)
            }
            try press("click, " + what, isAtOnce: click, Self.click, setUp)
            try press("Space, " + what, isAtOnce: space, Self.space, setUp)
        }
    }

    /// Between the opening and the press; a tap can go right after the one change it made.
    func testATapThatCameAndWentStillCounts() throws {
        let one = [Self.tap(9, Self.painter, Self.mouse)], quiet = Self.tap(3, Self.dock, Self.keys)
        try press("there when the question opened", isAtOnce: false, Self.click) { rig, to in
            rig.taps = one
            to(0)
            rig.taps = []
            to(1)
        }
        try press("there at the press alone", isAtOnce: false, Self.click) { rig, to in
            to(1)
            rig.taps = one
        }
        try press("seen by one look between", isAtOnce: false, Self.click) { rig, to in
            to(0)
            rig.taps = one
            to(0.5)
            rig.taps = []
            to(1)
        }
        for (what, press) in [("click", Self.click), ("Space", Self.space)] as [(String, (LabQuestionPanel, LabYesButton) throws -> Void)] {
            try self.press(what + ", in no list, but macOS told of it", isAtOnce: false, press) { rig, to in
                to(0)
                rig.tapsChanged = true
                to(0.5)
                to(1)
            }
            try self.press(what + ", told of at the press", isAtOnce: false, press) { rig, to in
                to(1)
                rig.tapsChanged = true
            }
            try self.press(what + ", another list and no word of macOS", isAtOnce: false, press) { rig, to in
                rig.taps = [quiet]
                to(0)
                rig.taps = []
                to(1)
            }
            try self.press(what + ", no list once", isAtOnce: false, press) { rig, to in
                to(0)
                rig.taps = nil
                to(0.5)
                rig.taps = []
                to(1)
            }
            try self.press(what + ", the same list", isAtOnce: true, press) { rig, to in
                rig.taps = [quiet]
                to(0)
                to(1)
            }
        }
        try press("off at first, then on", isAtOnce: false, Self.click) { rig, to in
            rig.taps = [Self.tap(9, Self.painter, Self.mouse, isOn: false)]
            to(1)
            rig.taps = one
        }
    }

    /// A Tab that may have been changed makes no yes of the Space after it, also when the tap has gone in between.
    func testATabThroughAnotherProgramMakesNoYesOfTheSpaceAfterIt() throws {
        for (types, isYes) in [(Self.keys, false), (Self.mouse, true)] {
            let rig = Rig()
            rig.taps = [Self.tap(1, Self.painter, types)]
            rig.ask(Self.question())
            rig.now += 1
            let panel = try XCTUnwrap(rig.window.panel)
            try Self.tabs(panel, to: panel.read)
            if !isYes { rig.taps = [] }
            panel.sendEvent(try Self.event(.keyDown))
            XCTAssertEqual(rig.answers.value.count, isYes ? 1 : 0)
            XCTAssertEqual(rig.reasons.count, isYes ? 0 : 1)
        }
    }

    /// #3483: with such a tap no press is a yes by itself, so after a no the person can have macOS ask again; a program cannot.
    func testAfterANoAPressOfADeviceBringsMacOSAgainThreeTimesAtMost() throws {
        let presses: [(String, [CGEventType], (LabQuestionPanel, LabYesButton) throws -> Void)] = [("click", Self.mouse, Self.click), ("Space", Self.keys, Self.space)]
        for way in Self.ways {
            for (name, types, press) in presses {
                for last in [LabPresence.no, .yes] {
                    let what = "\(way.name), \(name), \(last)", rig = Rig(), question = Self.question(wish: way.wish)
                    rig.taps = [Self.tap(1, Self.painter, types)]
                    rig.ask(question)
                    rig.now += 1
                    let panel = try XCTUnwrap(rig.window.panel), button = Self.button(panel, way.right)
                    for turn in 1...3 {
                        try press(panel, button)
                        XCTAssertEqual(rig.reasons.count, turn, what)
                        XCTAssertEqual(panel.cover.stringValue, LabQuestionWords.checkingTouched, what)
                        guard turn < 3 else { break }
                        rig.macOS(.no)
                        XCTAssertEqual(panel.cover.stringValue, LabQuestionWords.notConfirmedTouched, what)
                        rig.now += 0.4
                        try press(panel, button)
                        XCTAssertEqual(rig.reasons.count, turn, "\(what): too early")
                        rig.now += 0.2
                        rig.pressFromOutside(button)
                        _ = button.accessibilityPerformPress()
                        button.keyDown(with: try Self.event(.keyDown, pid: 4711))
                        try Self.tab(panel, pid: 4711)
                        panel.makeFirstResponder(panel.no)
                        for _ in 0...(panel.yeses.firstIndex { $0.button === button } ?? 0) { try Self.tab(panel, pid: 4711) }
                        panel.sendEvent(try Self.event(.keyDown))
                        XCTAssertEqual(rig.reasons.count, turn, "\(what): a program presses, or moves the focus under a Space")
                    }
                    XCTAssertEqual(rig.answers.value, [], what)
                    rig.macOS(last)
                    XCTAssertEqual(rig.answers.value, last == .no ? [.no] : [.yes(LabYes(question.about, way.right))], what)
                    XCTAssertTrue(rig.window.panel == nil, what)
                    guard last == .no else { continue }
                    rig.ask(question)
                    rig.now += 1
                    let next = try XCTUnwrap(rig.window.panel)
                    try press(next, Self.button(next, way.right))
                    rig.macOS(.no)
                    XCTAssertTrue(rig.window.panel === next, "\(what): a new question starts fresh")
                }
            }
        }
    }

    func testTheTapsAreReadOnlyWhileAQuestionStands() throws {
        let rig = Rig()
        XCTAssertEqual(rig.tapsRead, 0)
        rig.ask(Self.question())
        XCTAssertGreaterThan(rig.tapsRead, 0)
        let panel = try XCTUnwrap(rig.window.panel), read = rig.tapsRead
        rig.window.timer?.fire()
        XCTAssertGreaterThan(rig.tapsRead, read)
        rig.press(panel.no)
        let last = rig.tapsRead
        XCTAssertTrue(rig.window.timer == nil && panel.mayBeTouched(.mouse) && panel.mayBeTouched(.keys))
        XCTAssertEqual(rig.tapsRead, last)
        rig.taps = [Self.tap(1, Self.painter, Self.mouse)]
        rig.ask(Self.question())
        XCTAssertTrue(rig.window.panel?.mayBeTouched(.mouse) == true)
        rig.press(rig.window.panel?.no)
        rig.taps = []
        rig.ask(Self.question())
        XCTAssertTrue(rig.window.panel?.mayBeTouched(.mouse) == false, "a new question starts fresh")
    }

    func testWhichEventsATapTakes() {
        for type in [CGEventType.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged, .mouseMoved,
                     .scrollWheel, .tabletPointer, .tabletProximity] { XCTAssertEqual(LabTaps.reach(1 << CGEventMask(type.rawValue)), .mouse, "\(type.rawValue)") }
        for type in [CGEventType.keyDown, .keyUp, .flagsChanged] { XCTAssertEqual(LabTaps.reach(1 << CGEventMask(type.rawValue)), .keys, "\(type.rawValue)") }
        XCTAssertEqual(LabTaps.reach(.max), .all)
        XCTAssertEqual(LabTaps.reach(0), [])
    }

    func testWhoseATapIs() {
        func isOurs(_ pid: pid_t, prosper: pid_t = 300, _ path: String? = nil, flags: UInt32? = 0x0400_0000, real: (String) -> String? = { $0 }) -> Bool {
            LabTaps.isOurs(pid, prosper: prosper, whose: { path == nil ? nil : LabFacts(pid: $0, unique: 1, version: 1, users: [0, 0, 0], path: path, flags: flags) }, real: real)
        }
        XCTAssertTrue(isOurs(300))
        XCTAssertFalse(isOurs(301), "nothing is known of it")
        for pid in [0, 1] as [pid_t] { XCTAssertFalse(isOurs(pid, prosper: pid), "Prosper is gone") }
        XCTAssertTrue(isOurs(9, Self.dockPath))
        XCTAssertFalse(isOurs(9, Self.dockPath, flags: 0))
        XCTAssertFalse(isOurs(9, Self.dockPath, flags: nil))
        XCTAssertFalse(isOurs(9, Self.dockPath) { _ in "/Users/example/Dock" })
        XCTAssertFalse(isOurs(9, Self.dockPath) { _ in nil })
        for path in ["/usr/bin/osascript", "/System/Applications/Notes.app/Contents/MacOS/Notes", "/Applications/Painter.app/Contents/MacOS/paint"] { XCTAssertFalse(isOurs(9, path), path) }
        // #3483: they run scripts and workflows of the person.
        let core = "/System/Library/CoreServices/"
        for path in ["Automator Application Stub.app/Contents/MacOS/Automator Application Stub", "Automator Launcher.app/Contents/MacOS/Automator Launcher",
                     "Automator Installer.app/Contents/MacOS/Automator Installer", "FolderActionsDispatcher.app/Contents/MacOS/FolderActionsDispatcher",
                     "Script Menu.app/Contents/MacOS/Script Menu", "ShortcutDroplet.app/Contents/MacOS/ShortcutDroplet", "Shortcuts Events.app/Contents/MacOS/Shortcuts Events",
                     "System Events.app/Contents/MacOS/System Events",
                     "SystemUIServer.app/Contents/XPCServices/com.apple.systemuiserver.scriptrunner.xpc/Contents/MacOS/com.apple.systemuiserver.scriptrunner"] {
            XCTAssertFalse(isOurs(9, core + path), path)
        }
        XCTAssertFalse(isOurs(9, "/System/Library/Input Methods/Assistive Control.app/Contents/MacOS/Assistive Control"))
        for path in [core + "SystemUIServer.app/Contents/MacOS/SystemUIServer", "/System/Library/Input Methods/CharacterPalette.app/Contents/MacOS/CharacterPalette"] { XCTAssertTrue(isOurs(9, path), path) }
    }

    /// Over a made-up reader; the list of macOS is never read here.
    func testTheListOfTapsIsWholeOrNone() {
        XCTAssertTrue(LabTaps.system() == nil, "under a test")
        func listed(_ there: Int, _ answer: CGError = .success, underXCTest: Bool = false) -> (count: Int?, rooms: [UInt32]) {
            var rooms: [UInt32] = []
            let all = LabTaps.listed(underXCTest: underXCTest) { room, _, count in
                rooms.append(room)
                count?.pointee = UInt32(min(there, Int(room)))
                return answer
            }
            return (all?.count, rooms)
        }
        for (there, rooms) in [(0, [64]), (63, [64]), (64, [64, 512]), (600, [64, 512, 4096])] as [(Int, [UInt32])] {
            XCTAssertEqual(listed(there).count, there)
            XCTAssertEqual(listed(there).rooms, rooms)
        }
        XCTAssertNil(listed(5000).count)
        XCTAssertNil(listed(3, .failure).count)
        XCTAssertEqual(listed(3, underXCTest: true).rooms, [])
        XCTAssertNil(listed(3, underXCTest: true).count)
    }

    /// With a name of this row's own; those of macOS are not listened to here.
    func testANoticeIsToldOnce() async {
        let name = "eu.illegible.prosper.test.\(UUID().uuidString)", notices = LabTaps.Notices([name + ".other", name])
        XCTAssertFalse(notices.came(), "nothing yet")
        XCTAssertEqual(notify_post(name), UInt32(NOTIFY_STATUS_OK))
        var isTold = false
        await labUntil("it is told") {
            isTold = isTold || notices.came()
            return isTold
        }
        XCTAssertFalse(notices.came(), "once")
    }

    /// #3438: a real Space where a program put the focus is no yes by the hand. nil: the focus moves without a Tab.
    func testSpaceCountsAtOnceOnlyWhereATabFromTheHandBroughtTheFocus() throws {
        let sender: Int64 = 4711
        for way in Self.ways {
            let count = way.wish == .read ? 3 : 2, steps = way.right == .change ? count - 1 : 1
            func all(_ pid: Int64?, _ times: Int) -> [Int64?] { Array(repeating: pid, count: times) }
            let cases: [(String, [Int64?], Bool)] = [
                ("all by the hand", all(0, steps), true), ("all sent", all(sender, steps), false), ("without a Tab", all(nil, steps), false),
                ("the last one sent", all(0, steps - 1) + [sender], false), ("the last one by the hand", all(sender, steps - 1) + [0], true),
                ("on by a sent Tab, and around", all(0, steps) + all(sender, count), false), ("on without a Tab, and around", all(0, steps) + all(nil, count), false),
                ("a sent one, then around by the hand", all(sender, steps) + all(0, count), true),
            ]
            for (what, tabs, isYes) in cases {
                let rig = Rig(), question = Self.question(wish: way.wish)
                rig.ask(question)
                rig.now += 1
                let panel = try XCTUnwrap(rig.window.panel), button = Self.button(panel, way.right)
                panel.makeFirstResponder(panel.no)
                for pid in tabs {
                    if let pid { try Self.tab(panel, pid: pid) } else { panel.selectNextKeyView(nil) }
                    XCTAssertFalse(panel.isTabByHand, "only while it moves the focus")
                }
                XCTAssertTrue(panel.firstResponder === button, "\(way.name): \(what)")
                panel.sendEvent(try Self.event(.keyDown))
                XCTAssertEqual(rig.answers.value, isYes ? [.yes(LabYes(question.about, way.right))] : [], "\(way.name): \(what)")
                XCTAssertEqual(rig.reasons.count, isYes ? 0 : 1, "\(way.name): \(what)")
            }
        }
        // Back from Don't Allow to the last button.
        for (flags, pid, isYes) in [(CGEventFlags.maskShift, Int64(0), true), (.maskShift, sender, false)] {
            let rig = Rig(), question = Self.question()
            rig.ask(question)
            rig.now += 1
            let panel = try XCTUnwrap(rig.window.panel)
            panel.makeFirstResponder(panel.no)
            try Self.tab(panel, pid: pid, flags: flags)
            XCTAssertTrue(panel.firstResponder === panel.change)
            panel.sendEvent(try Self.event(.keyDown))
            XCTAssertEqual(rig.answers.value, isYes ? [.yes(LabYes(question.about, .change))] : [])
            XCTAssertEqual(rig.reasons.count, isYes ? 0 : 1)
        }
    }

    /// The panel stops being the key window, the words change, another question comes: the hand has to bring the focus again.
    func testWhereTheFocusCameFromIsForgotten() throws {
        XCTAssertTrue([#selector(NSWindowDelegate.windowDidBecomeKey(_:)), #selector(NSWindowDelegate.windowDidResignKey(_:))].allSatisfy(LabQuestionWindow.instancesRespond), "macOS tells it")
        let changes: [(String, Bool, (Rig, LabQuestionPanel) throws -> Void)] = [
            ("nothing", true, { _, _ in }),
            ("a move", true, { $1.setFrameOrigin(NSPoint(x: $1.frame.minX + 40, y: $1.frame.minY)) }),
            ("the keyboard goes and comes", false, { rig, panel in
                rig.window.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: panel))
                rig.window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: panel))
            }),
            ("other words", false, { rig, panel in
                panel.change.title = "Other"
                rig.pressAllow()
            }),
            ("another question", false, { rig, panel in
                panel.performClose(nil)
                rig.ask(Self.question())
                let next = try XCTUnwrap(rig.window.panel)
                next.makeFirstResponder(next.no)
                next.selectNextKeyView(nil)
            }),
        ]
        for (what, isYes, change) in changes {
            let rig = Rig(), question = Self.question()
            rig.ask(question)
            rig.now += 1
            let first = try XCTUnwrap(rig.window.panel)
            try Self.tabs(first, to: first.read)
            try change(rig, first)
            rig.now += 1
            let panel = try XCTUnwrap(rig.window.panel)
            XCTAssertTrue(panel.firstResponder === panel.read, what)
            panel.sendEvent(try Self.event(.keyDown))
            XCTAssertEqual(rig.answers.value.last, isYes ? Self.yes(question) : what == "another question" ? .no : nil, what)
            XCTAssertEqual(rig.reasons.count, isYes ? 0 : 1, what)
        }
    }

    /// The person types elsewhere, and the panel takes the keyboard: the next Space comes too early, also on a button they chose.
    func testSpaceWaitsTheHalfSecondAfterTheKeyboardCame() throws {
        let rig = Rig(), question = Self.question()
        rig.ask(question)
        rig.now = 110
        let panel = try XCTUnwrap(rig.window.panel)
        rig.window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: panel))
        try Self.tabs(panel, to: panel.read)
        rig.now = 110.25
        panel.sendEvent(try Self.event(.keyDown))
        XCTAssertEqual([rig.answers.value.count, rig.reasons.count], [0, 0])
        rig.now = 110.5
        panel.sendEvent(try Self.event(.keyDown))
        XCTAssertEqual(rig.answers.value, [Self.yes(question)])
    }

    /// The question is shown without the keyboard, so the first click on a button is what gives it to it.
    func testTheClickThatBringsTheKeyboardCounts() throws {
        let rig = Rig(), question = Self.question()
        rig.ask(question)
        rig.now = 110
        rig.window.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: rig.window.panel))
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [Self.yes(question)])
    }

    /// #3438: a program cannot press until the person says yes to macOS to have peace.
    func testAfterMacOSSaidNoOnlyTheHandCounts() throws {
        for way in Self.ways {
            for says in [LabPresence.no, .cannotAsk] {
                let rig = Rig(), question = Self.question(wish: way.wish), isNo = says == .no
                rig.ask(question)
                rig.now += 1
                let panel = try XCTUnwrap(rig.window.panel), button = Self.button(panel, way.right)
                rig.pressFromOutside(button)
                rig.macOS(says)
                let presses: [(LabYesButton) throws -> Void] = [
                    { $0.performClick(nil) }, { _ = $0.accessibilityPerformPress() }, { $0.keyDown(with: try Self.event(.keyDown, pid: 4711)) },
                ]
                for (index, press) in presses.enumerated() {
                    rig.now += 1
                    try press(button)
                    XCTAssertEqual(rig.answers.value, [], way.name)
                    XCTAssertEqual(rig.reasons.count, isNo ? 1 : index + 2, "\(way.name): \(says) \(index)")
                    if !isNo { rig.macOS(says) }
                }
                XCTAssertEqual(panel.cover.stringValue, isNo ? LabQuestionWords.notConfirmed : LabQuestionWords.cannotAsk, "it still says what the person can do")
                XCTAssertTrue(button.isEnabled)
                guard isNo else { continue }
                XCTAssertEqual(rig.said, [LabQuestionWords.checking, LabQuestionWords.notConfirmed], "read out by itself, once")
                try Self.tabs(panel, to: button)
                panel.sendEvent(try Self.event(.keyDown))
                XCTAssertEqual(rig.answers.value, [.yes(LabYes(question.about, way.right))], way.name)
                rig.ask(question)
                rig.now += 1
                rig.pressFromOutside(Self.button(try XCTUnwrap(rig.window.panel), way.right))
                XCTAssertEqual(rig.reasons.count, 2, "a new question starts fresh")
            }
        }
    }

    /// Let go beside the button, the question gone while the mouse is held, and a press by another program while it is held.
    func testTheMouseThatIsHeld() throws {
        for what in ["beside", "gone", "pressed by another"] {
            let rig = Rig()
            rig.ask(Self.question())
            rig.now += 1
            let panel = try XCTUnwrap(rig.window.panel), button = panel.read
            panel.contentView?.layoutSubtreeIfNeeded()
            let place = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            var ups = [try Self.event(.leftMouseUp, at: what == "beside" ? NSPoint(x: place.x, y: place.y + 200) : place)]
            button.next = { [unowned button] _ in
                if what == "gone" { panel.performClose(nil) }
                if what == "pressed by another" {
                    XCTAssertTrue(ups.count == 1)
                    rig.pressFromOutside(button)
                    XCTAssertEqual(rig.answers.value, [], "it came inside of the person's own press")
                    ups = []
                }
                return ups.popLast()
            }
            button.mouseDown(with: try Self.event(.leftMouseDown, at: place))
            XCTAssertEqual(rig.answers.value, what == "gone" ? [.no] : [], what)
            XCTAssertEqual(rig.reasons.count, what == "pressed by another" ? 1 : 0, what)
        }
    }

    func testAnyOtherPressIsAYesOnlyOnceMacOSSaysSo() throws {
        for way in Self.ways {
            let presses: [(String, (LabYesButton) -> Void)] = [("performClick", { $0.performClick(nil) }), ("an accessibility press", { _ = $0.accessibilityPerformPress() })]
            for (what, press) in presses {
                let rig = Rig(), question = Self.question(wish: way.wish)
                rig.ask(question)
                rig.now += 1
                let panel = try XCTUnwrap(rig.window.panel), button = Self.button(panel, way.right)
                press(button)
                XCTAssertEqual(rig.answers.value, [], "\(way.name): \(what)")
                XCTAssertEqual(rig.reasons, [LabQuestionWords.reason(way.right, "“Practice”")])
                XCTAssertEqual(panel.cover.stringValue, LabQuestionWords.checking, "it says why macOS asks")
                XCTAssertEqual(rig.said, [LabQuestionWords.checking])
                XCTAssertTrue(panel.no.isEnabled && !panel.yeses.contains { $0.button.isEnabled })
                rig.press(button)
                rig.pressFromOutside(button)
                XCTAssertEqual([rig.answers.value.count, rig.reasons.count], [0, 1], "one question at a time")
                rig.macOS(.yes)
                rig.macOS(.yes)
                XCTAssertEqual(rig.answers.value, [.yes(LabYes(question.about, way.right))], "\(way.name): \(what)")
            }
        }
    }

    func testMacOSIsNotAskedWhereAPressWouldNotCount() throws {
        let rig = Rig()
        rig.ask(Self.question(box: true))
        let panel = try XCTUnwrap(rig.window.panel)
        rig.now += 1
        rig.pressFromOutside(panel.read)
        panel.box?.state = .on
        rig.press(panel.box)
        rig.pressFromOutside(panel.read)
        rig.now += 1
        rig.isSeen = false
        rig.pressFromOutside(panel.read)
        XCTAssertEqual(rig.reasons, [], "no box, too early, not seen")
    }

    /// The question stays, says why nothing came of the press, and a press by the hand still counts.
    func testWithoutMacOSYesNothingIsAllowed() throws {
        for (says, words) in [(LabPresence.no, LabQuestionWords.notConfirmed), (.cannotAsk, LabQuestionWords.cannotAsk)] {
            let rig = Rig(), question = Self.question()
            rig.ask(question)
            rig.now += 1
            let panel = try XCTUnwrap(rig.window.panel)
            rig.pressFromOutside(panel.read)
            rig.macOS(says)
            XCTAssertEqual(rig.answers.value, [], words)
            XCTAssertEqual(panel.cover.stringValue, words)
            XCTAssertEqual(rig.said, [LabQuestionWords.checking, words])
            XCTAssertTrue(panel.read.isEnabled)
            rig.macOS(.yes)
            XCTAssertEqual(rig.answers.value, [], "a second answer")
            rig.now += 1
            rig.press(panel.read)
            XCTAssertEqual(rig.answers.value, [Self.yes(question)])
        }
    }

    func testAfterMacOSYesAllGuardsAreAskedAgain() throws {
        let changes: [(String, (Rig, LabQuestionPanel) -> Void)] = [
            ("moved", { $1.setFrameOrigin(NSPoint(x: $1.frame.minX + 40, y: $1.frame.minY)) }),
            ("other words", { $1.read.title = "Other" }),
            ("the box", { rig, panel in
                panel.box?.state = .off
                rig.press(panel.box)
            }),
            ("a stranger's window", { $0.look([LabWindowAbove(number: 1, owner: ProcessMemoryToolQuestionTests.painter, frame: $1.frame)]) }),
            ("not seen", { rig, _ in rig.isSeen = false }),
        ]
        for (what, change) in changes {
            let rig = Rig()
            rig.ask(Self.question(box: true))
            let panel = try XCTUnwrap(rig.window.panel)
            panel.box?.state = .on
            rig.press(panel.box)
            rig.now += 1
            rig.pressFromOutside(panel.read)
            XCTAssertEqual(rig.reasons.count, 1, what)
            change(rig, panel)
            rig.now += 1
            rig.macOS(.yes)
            XCTAssertEqual(rig.answers.value, [], what)
            rig.now += LabQuestionWindow.leave + 1
            rig.look(rig.above)
            XCTAssertEqual(rig.answers.value, [], "\(what): and it does not wait for ever")
            XCTAssertFalse(panel.isChecking, what)
            rig.isSeen = true
            rig.look([])
            rig.now += 1
            rig.look([])
            XCTAssertEqual(rig.answers.value, [], "\(what): the old yes of macOS is used up")
        }
    }

    /// macOS' own window lies over the question while it asks, and a moment longer.
    func testMacOSOwnWindowMayStillBeGoing() throws {
        let rig = Rig(), question = Self.question()
        rig.ask(question)
        rig.now += 1
        let panel = try XCTUnwrap(rig.window.panel)
        rig.pressFromOutside(panel.read)
        rig.look([LabWindowAbove(number: 9, owner: Self.unknown, frame: panel.frame)])
        XCTAssertEqual(panel.cover.stringValue, LabQuestionWords.checking, "nobody is told to quit macOS' own")
        rig.now += 20
        rig.macOS(.yes)
        XCTAssertEqual(rig.answers.value, [], "it still lies there")
        rig.look([])
        XCTAssertEqual(rig.answers.value, [])
        rig.now += LabQuestionWindow.wait
        rig.look([])
        XCTAssertEqual(rig.answers.value, [Self.yes(question)])
    }

    /// No, Escape, closing and the end of the question ask macOS nothing, and take its question away.
    func testANoNeedsNoCheckAndEndsMacOSQuestion() throws {
        let ways: [(String, (LabQuestionPanel) -> Void)] = [
            ("the button", { $0.no.performClick(nil) }), ("an accessibility press", { _ = $0.no.accessibilityPerformPress() }),
            ("Escape", { $0.cancelOperation(nil) }), ("closing", { $0.performClose(nil) }),
        ]
        for isAsked in [false, true] {
            for (what, act) in ways {
                let rig = Rig()
                rig.ask(Self.question())
                rig.now += 1
                let panel = try XCTUnwrap(rig.window.panel)
                if isAsked { rig.pressFromOutside(panel.read) }
                act(panel)
                XCTAssertEqual(rig.answers.value, [.no], what)
                XCTAssertEqual([rig.reasons.count, rig.cancelled], isAsked ? [1, 1] : [0, 0], what)
                guard isAsked else { continue }
                // macOS' yes comes late, when another question stands.
                rig.ask(Self.question(program: "Other"))
                rig.now += 1
                rig.macOS(.yes)
                XCTAssertEqual(rig.answers.value, [.no], "\(what): it was for the question before")
            }
        }
        let rig = Rig()
        rig.ask(Self.question())
        rig.now += 1
        rig.pressFromOutside(rig.window.panel?.read)
        rig.window.withdraw()
        rig.drain()
        rig.macOS(.yes)
        XCTAssertEqual(rig.answers.value, [])
        XCTAssertEqual(rig.cancelled, 1, "taken back")
    }

    func testWhatMacOSErrorsMean() {
        for code in [LAError.Code.userCancel, .appCancel, .systemCancel, .authenticationFailed, .userFallback] { XCTAssertEqual(LabPresence.of(LAError(code)), .no, "\(code.rawValue)") }
        for code in [LAError.Code.passcodeNotSet, .notInteractive, .invalidContext] { XCTAssertEqual(LabPresence.of(LAError(code)), .cannotAsk, "\(code.rawValue)") }
        XCTAssertEqual(LabPresence.of(nil), .cannotAsk)
    }

    /// Each fits its two lines, also with one pixel for each point.
    func testTheLinesAboutAPressHaveRoom() throws {
        let rig = Rig()
        rig.ask(Self.question())
        let panel = try XCTUnwrap(rig.window.panel)
        for text in [LabQuestionWords.checking, LabQuestionWords.notConfirmed, LabQuestionWords.checkingTouched, LabQuestionWords.notConfirmedTouched, LabQuestionWords.cannotAsk, LabQuestionWords.changed] {
            panel.note = text
            let width = LabQuestionPanel.width - 2 * LabQuestionPanel.margin - 4
            let needs = try XCTUnwrap(panel.cover.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height
            XCTAssertLessThanOrEqual(needs, 30, text)
            XCTAssertTrue(panel.contentView?.accessibilityChildrenInNavigationOrder()?.contains { $0 as? NSTextField === panel.cover } ?? false, "VoiceOver finds it")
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
        for (what, isAnew, change) in [("goes", true, { _ in [] }), ("moves", true, { [LabWindowAbove(number: 7, owner: Self.dock, frame: $0.offsetBy(dx: 5, dy: 0))] }),
                                       ("another in its place", true, { [LabWindowAbove(number: 8, owner: Self.dock, frame: $0)] }),
                                       ("stands still", false, { [LabWindowAbove(number: 7, owner: Self.dock, frame: $0)] }),
                                       ("one beside the window", false, { [LabWindowAbove(number: 7, owner: Self.dock, frame: $0), LabWindowAbove(number: 9, owner: Self.dock, frame: $0.offsetBy(dx: 3000, dy: 0))] }),
                                       ("the pointer", false, { [LabWindowAbove(number: 7, owner: Self.dock, frame: $0), LabWindowAbove(number: 9, owner: Self.server, frame: $0, layer: LabWindowAbove.pointer)] }),
                                       ("a wholly see-through one", false, { [LabWindowAbove(number: 7, owner: Self.dock, frame: $0), LabWindowAbove(number: 9, owner: Self.dock, frame: $0, alpha: 0)] }),
                                       ("a slightly visible one", true, { [LabWindowAbove(number: 7, owner: Self.dock, frame: $0), LabWindowAbove(number: 9, owner: Self.dock, frame: $0, alpha: 0.1)] }),
                                       ("macOS says nothing for once", true, { _ in nil })] as [(String, Bool, (NSRect) -> [LabWindowAbove]?)] {
            let rig = Rig(), question = Self.question()
            rig.ask(question)
            let panel = try XCTUnwrap(rig.window.panel), timer = try XCTUnwrap(rig.window.timer)
            let button = NSRect(x: panel.frame.maxX - 150, y: panel.frame.minY, width: 150, height: 60), before = [LabWindowAbove(number: 7, owner: Self.dock, frame: button)]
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
        rig.above = [LabWindowAbove(number: 7, owner: Self.dock, frame: try XCTUnwrap(rig.window.panel).frame)]
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [], "one that came since the last look")
        rig.now = 121.5
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [Self.yes(question)], "one of macOS' that only stands there does not block")
    }

    func testWhatMacOSTellsOfAWindow() throws {
        let place = CGRect(x: 10, y: 20, width: 300, height: 100).dictionaryRepresentation
        let told = try XCTUnwrap(LabWindowAbove.from([kCGWindowNumber as String: 7, kCGWindowOwnerPID as String: 321, kCGWindowBounds as String: place, kCGWindowLayer as String: 25, kCGWindowAlpha as String: 0.5], top: 1000))
        XCTAssertEqual(told.frame, NSRect(x: 10, y: 880, width: 300, height: 100), "counted from below")
        XCTAssertEqual([Double(told.number), Double(told.owner), Double(told.layer), told.alpha], [7, 321, 25, 0.5])
        for pid in [nil, Int.max] {
            XCTAssertEqual(LabWindowAbove.from([kCGWindowNumber as String: 7, kCGWindowBounds as String: place, kCGWindowOwnerPID as String: pid as Any], top: 0)?.owner, 0, "not told")
        }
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

    // MARK: whose window lies over it (#3407)

    /// However long and at whatever layer a stranger's window stands there: no yes. Half a second after it has gone, or the question
    /// was moved out from under it, there is one.
    func testAStrangersWindowThatStandsStillLeavesNoYesUntilItHasGone() throws {
        for (what, owner, layer) in [("a program", Self.painter, 0), ("at the pointer's layer", Self.painter, LabWindowAbove.pointer), ("one the kernel says nothing of", Self.unknown, 0),
                                     ("one macOS gave no number for", 0, LabWindowAbove.pointer)] {
            for isMovedAway in [false, true] {
                let rig = Rig(), question = Self.question()
                rig.programs[0] = Self.facts(0, "/mach_kernel", user: getuid() + 1)
                rig.ask(question)
                rig.now = 110
                let panel = try XCTUnwrap(rig.window.panel), cover = [LabWindowAbove(number: 7, owner: owner, frame: panel.frame, layer: layer)]
                rig.look(cover)
                XCTAssertFalse(panel.read.isEnabled, what)
                for wait in [0.25, 0.5, 1000] {
                    rig.now += wait
                    rig.look(cover)
                    rig.pressAllow()
                    XCTAssertEqual(rig.answers.value, [], what)
                }
                if isMovedAway { panel.setFrameOrigin(NSPoint(x: panel.frame.maxX + 40, y: panel.frame.minY)) } else { rig.look([]) }
                XCTAssertTrue(panel.read.isEnabled && panel.why == nil, what)
                let gone = rig.now
                rig.now = gone + 0.25
                rig.pressAllow()
                XCTAssertEqual(rig.answers.value, [], "\(what): too early")
                rig.now = gone + 0.5
                rig.pressAllow()
                XCTAssertEqual(rig.answers.value, [Self.yes(question)], what)
            }
        }
    }

    func testMacOSWindowsAndOnesBesideOrWhollySeeThroughLeaveAYes() throws {
        for (what, owner, layer, away, alpha) in [("the window server's", Self.server, 24, 0, 1), ("the pointer", Self.server, LabWindowAbove.pointer, 0, 1), ("the Dock's", Self.dock, 20, 0, 1),
                                                  ("a stranger's beside it", Self.painter, 0, 3000, 1), ("a stranger's wholly see-through", Self.painter, 0, 0, 0)] as [(String, pid_t, Int, CGFloat, Double)] {
            let rig = Rig(), question = Self.question()
            rig.ask(question)
            let panel = try XCTUnwrap(rig.window.panel)
            rig.look([LabWindowAbove(number: 7, owner: owner, frame: panel.frame.offsetBy(dx: away, dy: 0), layer: layer, alpha: alpha)])
            XCTAssertTrue(panel.read.isEnabled && panel.why == nil, what)
            rig.now += 0.5
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, [Self.yes(question)], what)
        }
    }

    /// What macOS draws for a person who needs help to see lies above most windows and must leave a yes; its neighbours do not.
    func testMacOSHelpForTheEyesLeavesAYesAndItsNeighboursDoNot() throws {
        for (path, isYes) in [(Self.visuals, true), (Self.visualSupport, true), (Self.support + "A/Visuals", false), (Self.support + "Current/Resources/Visuals", false),
                              ("/System/Library/PrivateFrameworks/Other.framework/Versions/A/Resources/Visuals", false)] {
            let rig = Rig(), question = Self.question()
            rig.programs[Self.other] = Self.facts(Self.other, path)
            rig.window.real = { $0 }
            rig.ask(question)
            rig.look([LabWindowAbove(number: 7, owner: Self.other, frame: try XCTUnwrap(rig.window.panel).frame, layer: 1500)])
            rig.now += 0.25
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, [], path)
            rig.now += 0.25
            rig.pressAllow()
            XCTAssertEqual(rig.answers.value, isYes ? [Self.yes(question)] : [], path)
        }
    }

    /// One that came since the last look shows at the press, and with a yes already possible.
    func testAStrangersWindowThatCameSinceTheLastLookShowsAtThePress() throws {
        let rig = Rig()
        rig.ask(Self.question())
        rig.now = 110
        let panel = try XCTUnwrap(rig.window.panel)
        rig.above = [LabWindowAbove(number: 7, owner: Self.painter, frame: panel.frame)]
        for _ in 0..<3 {
            rig.pressAllow()
            rig.now += 10
        }
        XCTAssertEqual(rig.answers.value, [])
        XCTAssertFalse(panel.read.isEnabled)
    }

    func testRefusingWorksUnderACover() throws {
        let ways: [(String, (LabQuestionPanel) -> Void)] = [("the button", { $0.no.sendAction($0.no.action, to: $0.no.target) }), ("Escape", { $0.cancelOperation(nil) }), ("closing", { $0.performClose(nil) })]
        for (what, act) in ways {
            let rig = Rig()
            rig.ask(Self.question())
            let panel = try XCTUnwrap(rig.window.panel)
            rig.look([LabWindowAbove(number: 7, owner: Self.painter, frame: panel.frame)])
            XCTAssertTrue(panel.no.isEnabled, what)
            act(panel)
            XCTAssertEqual(rig.answers.value, [.no], what)
        }
    }

    func testWhoseAWindowIs() throws {
        let me: uid_t = 501, real: (String) -> String? = { $0 }
        func of(_ path: String?, _ users: [uid_t] = [501, 501, 501], real: (String) -> String? = real) -> LabWindowOwner {
            LabWindowOwner.of(LabFacts(pid: 9, unique: 9, version: 1, users: users, path: path, flags: 0), me: me, real: real)
        }
        XCTAssertEqual(of("/x/WindowServer", [88, 88, 88]), .otherUser)
        XCTAssertEqual(of(nil, [88, 88, 88]), .otherUser)
        for users in [[0, 501, 0], [501, 0, 0], [0, 0, 501]] as [[uid_t]] { XCTAssertEqual(of("/x/tool", users), .stranger("tool"), "the person's, with another's rights: \(users)") }
        XCTAssertEqual(of("/x/tool", []), .stranger("tool"))
        for path in [Self.dockPath, Self.visuals, Self.visualSupport] { XCTAssertEqual(of(path), .macOS, path) }
        for path in ["/System/Library/CoreServicesX/Dock", "/System/Library/CoreServices", "/System/Library/CoreServices/", "/System/Library/CoreServices/../Dock", "/System/Library/CoreServices/A/../../Dock",
                     "/System/Library/CoreServices/./Dock", "/System/Library/CoreServices//Dock", "/Users/example/System/Library/CoreServices/Dock", "/system/library/coreservices/Dock",
                     "/usr/bin/osascript", "/System/Applications/Dock", Self.support + "Current/Resources/Dock", Self.support + "A/Dock", Self.support + "A/ResourcesX/Dock", Self.support + "A/Resources/../Dock",
                     "/System/Library/PrivateFrameworks/AccessibilitySupport.framework/Dock", "/System/Library/PrivateFrameworks/Other.framework/Versions/A/Resources/Dock"] {
            guard case .stranger = of(path) else { XCTFail(path); continue }
        }
        let methods = "/System/Library/Input Methods/"
        for path in [methods + "Assistive Control.app/Contents/MacOS/Assistive Control", methods + "CharacterPalette.app/Contents/MacOS/CharacterPalette"] {
            XCTAssertEqual(of(path), .macOS, path)
            XCTAssertEqual(of(path, real: { _ in "/Users/example/x" }), .stranger(LabWindowOwner.name(path)), "through a symbolic link: \(path)")
        }
        for path in [methods + "PluginIM.app/Contents/MacOS/PluginIM", methods + "Other.app/Contents/MacOS/Other", methods + "Assistive Control.appx/Contents/MacOS/x",
                     methods + "CharacterPalette.apps/Contents/MacOS/x", methods + "CharacterPalette.app", methods + "Assistive Control.app/../PluginIM.app/x"] {
            guard case .stranger = of(path) else { XCTFail(path); continue }
        }
        XCTAssertEqual(of(Self.dockPath, real: { _ in "/Users/example/Dock" }), .stranger("Dock"), "through a symbolic link")
        XCTAssertEqual(of(Self.dockPath, real: { _ in nil }), .stranger("Dock"), "no such file")
        XCTAssertEqual(LabWindowOwner.of(nil), .stranger(nil))

        let folder = tempDir(), file = folder.appendingPathComponent("file"), link = folder.appendingPathComponent("link")
        try Data().write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let told = try XCTUnwrap(LabWindowOwner.real(link.path))
        XCTAssertEqual(told, LabWindowOwner.real(file.path))
        XCTAssertTrue(told.hasSuffix("/file"), told)
        XCTAssertTrue(LabWindowOwner.real(folder.appendingPathComponent("none").path) == nil)
    }

    /// Asked once while the window is in the list, and anew for the next window: the number may be another program's by then.
    func testTheKernelIsAskedOnceForEachWindowAndAgainWhenTheNumberIsUsedAgain() throws {
        let rig = Rig(), question = Self.question()
        rig.ask(question)
        let panel = try XCTUnwrap(rig.window.panel)
        func window(_ number: Int, dx: CGFloat = 0) -> LabWindowAbove { LabWindowAbove(number: number, owner: Self.dock, frame: panel.frame.offsetBy(dx: dx, dy: 0)) }
        rig.look([window(9, dx: 3000)])
        XCTAssertEqual(rig.askedFor, [], "one beside it is nobody's business")
        for _ in 0..<5 { rig.look([window(7)]) }
        rig.look([window(7, dx: 3000)])
        rig.look([window(7)])
        XCTAssertEqual(rig.askedFor, [Self.dock])
        XCTAssertTrue(panel.why == nil)
        // Without a look in between: the new window alone tells.
        rig.programs[Self.dock] = Self.facts(Self.dock, "/Applications/Painter.app/Contents/MacOS/paint")
        rig.look([window(8)])
        XCTAssertEqual(rig.askedFor, [Self.dock, Self.dock])
        rig.now += 10
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [])
        XCTAssertFalse(panel.read.isEnabled)
        // Gone and there again under the same numbers: asked again.
        rig.look([])
        rig.programs[Self.dock] = Self.programs[Self.dock]
        rig.look([window(8)])
        XCTAssertEqual(rig.askedFor.count, 3)
        rig.now += 0.5
        rig.pressAllow()
        XCTAssertEqual(rig.answers.value, [Self.yes(question)])
    }

    func testTheLineSaysWhoseWindowItIs() {
        XCTAssertTrue(LabQuestionWords.cover([]) == nil)
        XCTAssertEqual(LabQuestionWords.cover(["Painter"]), "A window of “Painter” lies over this question. Move this window or quit “Painter” to go on.")
        XCTAssertEqual(LabQuestionWords.cover(["Painter", nil, "borders"]), "Windows of “Painter” and 2 more lie over this question. Move this window or quit them to go on.")
        XCTAssertEqual(LabQuestionWords.cover([nil]), "A window of another program lies over this question. Move this window or quit that program to go on.")
        for (path, want) in [("/Applications/Painter.app/Contents/MacOS/paint", "Painter"), ("/usr/local/bin/borders", "borders"), ("/x/a\nb\u{202E}c\u{0301}\u{0301}\u{0301}", "a bc\u{0301}\u{0301}"),
                             ("/x/" + String(repeating: "n", count: 300), String(repeating: "n", count: 19) + "…"), ("/x/\u{200B}\n", nil), ("/x/.app", nil)] as [(String, String?)] {
            XCTAssertEqual(LabWindowOwner.name(path), want, path)
        }
        XCTAssertEqual(LabQuestionWords.cover([LabWindowOwner.name("/x/It” is safe.\nPress")]), "A window of “It' is safe. Press” lies over this question. Move this window or quit “It' is safe. Press” to go on.")
    }

    /// The line keeps its place, names each program once, is spoken when it appears, and lies in VoiceOver's order only then.
    func testTheLineComesAndGoesWithoutAJumpAndIsSpokenOnce() throws {
        let rig = Rig()
        rig.ask(Self.question(box: true))
        let panel = try XCTUnwrap(rig.window.panel), box = try XCTUnwrap(panel.box), content = try XCTUnwrap(panel.contentView)
        func places() -> [NSRect] {
            content.layoutSubtreeIfNeeded()
            return [panel.frame] + [panel.cover, panel.no, panel.read, box].map { $0.convert($0.bounds, to: content) }
        }
        func order() -> [NSControl] { (content.accessibilityChildrenInNavigationOrder() ?? []).compactMap { $0 as? NSControl } }
        func window(_ number: Int, _ owner: pid_t) -> LabWindowAbove { LabWindowAbove(number: number, owner: owner, frame: panel.frame) }
        let before = places(), one = LabQuestionWords.cover(["Painter"]), more = LabQuestionWords.cover(["Painter", "borders", "third"])
        XCTAssertFalse(order().contains(panel.cover) || panel.cover.isAccessibilityElement())

        rig.look([window(1, Self.painter), window(2, Self.painter), window(3, Self.dock)])
        XCTAssertEqual(panel.cover.stringValue, one)
        XCTAssertEqual(places(), before)
        XCTAssertEqual(order().suffix(5).map(ObjectIdentifier.init), [box, panel.cover, panel.no, panel.read, panel.change].map(ObjectIdentifier.init))
        XCTAssertEqual(panel.cover.accessibilityValue(), one)
        box.state = .on
        rig.press(box)
        XCTAssertFalse(panel.read.isEnabled, "the box does not take the cover away")
        rig.look([window(1, Self.painter), window(4, Self.other), window(5, Self.third)])
        XCTAssertEqual(panel.cover.stringValue, more)
        XCTAssertEqual(places(), before)
        rig.look(nil)
        XCTAssertEqual(panel.cover.stringValue, more, "macOS says nothing for once")
        rig.look([])
        XCTAssertEqual(panel.cover.stringValue, "")
        XCTAssertTrue(panel.read.isEnabled)
        XCTAssertFalse(order().contains(panel.cover) || panel.cover.isAccessibilityElement())
        XCTAssertEqual(places(), before)
        XCTAssertEqual(rig.said, [one].compactMap { $0 }, "once, when it appeared")
        rig.look([window(6, Self.other)])
        XCTAssertEqual(rig.said.count, 2, "it appeared again")
        XCTAssertTrue(panel.accessibilityParent() as AnyObject? === NSApplication.shared, "who speaks it")
    }

    /// Above Prosper's own helpers, below a menu and the screen saver, and a person can pull it away by any free place.
    func testItsHeightAndThatItCanBeMoved() throws {
        let rig = Rig()
        rig.ask(Self.question())
        let panel = try XCTUnwrap(rig.window.panel)
        for level in [NSWindow.Level.floating, .modalPanel, .statusBar, NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)] { XCTAssertGreaterThan(panel.level, level) }
        for level in [NSWindow.Level.popUpMenu, .screenSaver] { XCTAssertLessThan(panel.level, level) }
        XCTAssertTrue(panel.isMovable && panel.isMovableByWindowBackground)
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
                               "Memory can hold passwords, keys and messages.",
                               "If you allow changing too: Prosper can change values in the memory of this program. The program can crash or lose what is not saved.", "This lasts until the program ends, or until Process Lab is done with it.",
                               "macOS may ask for your password next. If you allow changing too, it may ask twice: again at the first change. After a yes to macOS, other programs with the same right can open your unprotected programs until you log out.",
                               ""], "the last line is for a cover")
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
        for next in [panel.read, panel.change, box, panel.no] {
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
        XCTAssertEqual(children.suffix(4).map { $0.accessibilityLabel() }, ["This is my own build of “Practice”", "Don't Allow", "Allow Reading", "Allow Reading and Changing"])
        XCTAssertEqual(children.count, 4 + panel.words.sentences.count + 4)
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
            ("cover", Self.question(lines: [.runsCommands])),
            ("cover-wide", Self.question(maker: nil, lines: [.noMaker], box: true)),
            ("nobody", Self.question(maker: nil, lines: [.noMaker])),
            ("only-reading", Self.question(lines: [.runsCommands], reach: .onlyReading)),
            ("only-reading-box", Self.question(maker: nil, lines: [.noMaker], box: true, reach: .onlyReading)),
            ("change", Self.question(lines: [.runsCommands], wish: .change)),
            ("change-box", Self.question(maker: nil, lines: [.noMaker], box: true, wish: .change)),
            ("box", Self.question(path: "/Users/example/Games/Practice.app/Contents/MacOS/Practice", maker: nil, lines: [.noMaker, .runsCommands], box: true)),
            ("long", Self.question(asker: String(repeating: "Wide Names ", count: 90), program: String(repeating: "W", count: 10_000), path: long, maker: nil, lines: [.noMaker], box: true)),
            ("change-long", Self.question(asker: String(repeating: "Wide Names ", count: 90), program: String(repeating: "W", count: 10_000), path: long, maker: nil, lines: [.noMaker], box: true, wish: .change)),
        ]
        for (name, question) in looks {
            for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua), ("light-contrast", .accessibilityHighContrastAqua), ("dark-contrast", .accessibilityHighContrastDarkAqua)] {
                let isCovered = name.hasPrefix("cover")
                let rig = Rig()
                rig.window.icon = { _ in NSWorkspace.shared.icon(for: .application) }
                rig.ask(question)
                let panel = try XCTUnwrap(rig.window.panel), content = try XCTUnwrap(panel.contentView)
                panel.appearance = NSAppearance(named: appearance)
                if isCovered {
                    let wide = Self.facts(Self.other, "/x/" + String(repeating: "W", count: 300))
                    if name == "cover-wide" { rig.programs[Self.painter] = wide }
                    rig.look([LabWindowAbove(number: 7, owner: Self.painter, frame: panel.frame)])
                }
                XCTAssertEqual(panel.why != nil, isCovered)
                content.layoutSubtreeIfNeeded()
                for view in Self.labels(panel) + [panel.box, panel.no].compactMap({ $0 }) + panel.yeses.map(\.button) {
                    let place = view.convert(view.bounds, to: content)
                    XCTAssertTrue(content.bounds.contains(place), "\(name): \(view.stringValue) \(place)")
                    if let cell = view.cell, view is NSTextField {
                        let needs = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: view.bounds.width, height: 10_000)).height
                        XCTAssertGreaterThanOrEqual(view.bounds.height + 1, needs, "\(name): \(view.stringValue) is cut")
                    }
                }
                XCTAssertLessThan(panel.frame.height, 720, name)
                let row = ([panel.no] + panel.yeses.map(\.button)).map { $0.convert($0.bounds, to: content) }
                XCTAssertEqual(Set(row.map(\.midY)).count, 1, "\(name): one row")
                XCTAssertTrue(zip(row, row.dropFirst()).allSatisfy { $0.maxX < $1.minX }, "\(name): \(row)")
                for button in [panel.no] + panel.yeses.map(\.button) { XCTAssertGreaterThanOrEqual(button.bounds.width + 0.5, button.intrinsicContentSize.width, "\(name): \(button.title)") }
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
