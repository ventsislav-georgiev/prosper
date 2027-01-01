import AppKit
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3538: full screen of the Process Inspector's main window and of System Information. No window is shown and none fills a
/// screen: `toggle` is counted, "is full" is an answer of the row, and the row posts the words of the way in and out.
@MainActor
final class ProcessFullScreenTests: XCTestCase {
    @MainActor private final class Rig {
        let mac = FakeMac(), detail = FakeDetail(), history: MacHistory, main = ProcessInspectorWindow(), feed = ProcessFeed([fakeProcess(1, name: "shop")])
        var toggles: [String] = [], full = false, sheet = false, onTop = false
        /// What the defaults would hold, and who has the name now.
        var saved: [String: NSRect] = [:], names: [ObjectIdentifier: String] = [:]

        init() {
            history = mac.history()
            main.present = { _ in }
            main.rememberFrame = { _ in }
            main.isCovered = { _ in false }
            main.makeModel = { [unowned self] in feed.model() }
            main.system.present = { _ in }
            main.system.rememberFrame = { _ in }
            main.system.isCovered = { _ in false }
            main.system.isOnTop = { [unowned self] in onTop }
            main.system.makeModel = { [unowned self] in
                let detail = detail
                return SystemInfoModel(history: history, machine: FakeMac.machine, read: { detail.read($0) })
            }
            main.extLive = true
        }
        /// Both windows, with nothing of this Mac behind them.
        func open() throws -> [(name: String, window: ProcessFullScreenWindow)] {
            main.show()
            main.system.open()
            let both: [(name: String, window: ProcessFullScreenWindow)] = [("main", try XCTUnwrap(main.window as? ProcessFullScreenWindow)),
                                                                           ("system", try XCTUnwrap(main.system.window))]
            for (name, window) in both { wire(name, window) }
            return both
        }
        private func wire(_ name: String, _ window: ProcessFullScreenWindow) {
            names[ObjectIdentifier(window)] = name
            window.full.toggle = { [unowned self] _ in toggles.append(name) }
            window.full.asksFull = { [unowned self] _ in full }
            window.full.hasSheet = { [unowned self] _ in sheet }
            window.full.frameName.now = { [unowned self] in names[ObjectIdentifier($0)] ?? "" }
            window.full.frameName.set = { [unowned self] in names[ObjectIdentifier($0)] = $1 }
            window.full.frameName.save = { [unowned self] in saved[$1] = $0.frame }
        }
        /// As the autosave does it: each new frame is kept under the name the window has then.
        func resize(_ window: NSWindow, _ frame: NSRect) {
            window.setFrame(frame, display: false)
            if let name = names[ObjectIdentifier(window)], !name.isEmpty { saved[name] = window.frame }
        }
        func post(_ name: Notification.Name, _ window: NSWindow) { NotificationCenter.default.post(name: name, object: window) }
        func enter(_ window: NSWindow) {
            post(NSWindow.willEnterFullScreenNotification, window)
            full = true
            post(NSWindow.didEnterFullScreenNotification, window)
        }
        func leave(_ window: NSWindow) {
            post(NSWindow.willExitFullScreenNotification, window)
            full = false
            post(NSWindow.didExitFullScreenNotification, window)
        }
        func done() {
            detail.held = false
            main.window?.close()
            main.extLive = false
        }
    }

    private func rig() -> Rig {
        let r = Rig()
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], held: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code))
    }
    private func escape(held: Bool = false) throws -> NSEvent { try key(53, "\u{1b}", held: held) }
    /// The search field of the main window, in the keys and with a text.
    private func search(_ r: Rig, _ text: String) async throws -> ProcessInspectorModel {
        let model = try XCTUnwrap(r.main.model), window = try XCTUnwrap(r.main.window)
        window.contentView?.layoutSubtreeIfNeeded()
        await eventually("the field is there") { model.focusField != nil }
        model.focusField?()
        XCTAssertTrue(window.firstResponder is NSTextView, "the keys are in the field")
        model.type(text)
        window.contentView?.layoutSubtreeIfNeeded()
        return model
    }

    // MARK: the windows

    func testBothWindowsSayThatTheyCanFillTheScreen() throws {
        for (name, window) in try rig().open() {
            XCTAssertEqual(window.collectionBehavior, [.fullScreenPrimary], "\(name): and nothing else is changed")
            XCTAssertTrue(window.styleMask.contains(.resizable), name)
            XCTAssertTrue(window.delegate === window.full, "\(name): hears of a failure")
            XCTAssertFalse(window.isVisible, "\(name) is never shown")
        }
    }

    // MARK: the keys

    func testEachKeyCountsOnceAlsoHeldDown() throws {
        let r = rig()
        for (name, window) in try r.open() {
            r.toggles = []
            XCTAssertTrue(window.performKeyEquivalent(with: try key(3, "f", [.command, .control])), name)
            XCTAssertTrue(window.performKeyEquivalent(with: try key(3, "f", [.command, .control], held: true)), "\(name): held it is used up")
            XCTAssertEqual(r.toggles, [name], "Control-Command-F")
            window.sendEvent(try key(103, "\u{F70E}", .function))
            window.sendEvent(try key(103, "\u{F70E}", .function, held: true))
            XCTAssertEqual(r.toggles, [name, name], "F11")
            XCTAssertTrue(window.performKeyEquivalent(with: try key(3, "\u{0430}", [.command, .control])), "\(name): a keyboard without Latin letters")
            XCTAssertTrue(window.performKeyEquivalent(with: try key(16, "f", [.command, .control])), "\(name): by the letter")
            XCTAssertEqual(r.toggles.count, 4, name)
            for (code, text, flags) in [(3, "f", [.command, .control, .shift]), (3, "f", [.command, .option]), (3, "u", [.command, .control])] as [(UInt16, String, NSEvent.ModifierFlags)] {
                XCTAssertFalse(ProcessFullScreen.isCommand(try key(code, text, flags)))
            }
            XCTAssertFalse(window.full.takes(try key(103, "\u{F70E}", [.function, .command])), "\(name): only F11 alone")
        }
    }

    func testOnTheWayInOrOutNothingTurnsAndEscapeClosesNothing() throws {
        let r = rig()
        for (name, window) in try r.open() {
            (r.toggles, r.full) = ([], false)
            r.post(NSWindow.willEnterFullScreenNotification, window)
            window.full.turn()
            window.sendEvent(try escape())
            XCTAssertEqual(r.toggles, [], "\(name) on the way in")
            r.full = true
            r.post(NSWindow.didEnterFullScreenNotification, window)
            r.post(NSWindow.willExitFullScreenNotification, window)
            window.full.turn()
            window.sendEvent(try escape())
            XCTAssertEqual(r.toggles, [], "\(name) on the way out")
            window.full.windowDidFailToExitFullScreen(window)
            window.full.turn()
            XCTAssertEqual(r.toggles, [name], "it stayed full: it can be tried again")
            r.leave(window)
        }
        XCTAssertTrue(r.main.window != nil && r.main.system.window != nil, "no Escape closed one")
    }

    // MARK: Escape and Command-W

    func testEscapeInSystemInformationLeavesFullScreenFirstAndThenCloses() throws {
        let r = rig(), window = try XCTUnwrap(try r.open().last?.window)
        r.enter(window)
        window.sendEvent(try escape())
        window.sendEvent(try escape(held: true))
        XCTAssertEqual(r.toggles, ["system"])
        XCTAssertTrue(r.main.system.window === window)
        r.leave(window)
        window.sendEvent(try escape(held: true))
        XCTAssertTrue(r.main.system.window === window, "still the same press")
        window.sendEvent(try escape())
        XCTAssertTrue(r.main.system.window == nil, "the next press closes it, as before")
        XCTAssertEqual(r.toggles, ["system"])
    }

    func testEscapeInTheMainWindowLeavesFullScreenAndKeepsTheFilter() async throws {
        let r = rig(), window = try XCTUnwrap(try r.open().first?.window), model = try await search(r, "shop")
        r.enter(window)
        window.sendEvent(try escape())
        XCTAssertEqual(r.toggles, ["main"])
        XCTAssertEqual(model.search.text, "shop")
        r.leave(window)
        window.sendEvent(try escape(held: true))
        XCTAssertEqual(model.search.text, "shop", "still the same press")
        window.sendEvent(try escape())
        XCTAssertEqual(model.search.text, "", "the next press clears it, as before")
        XCTAssertEqual(r.toggles, ["main"])
        XCTAssertTrue(r.main.window === window)
    }

    func testASheetAQuestionAndATextOnItsWayHaveEscapeFirst() async throws {
        let r = rig(), both = try r.open(), window = try XCTUnwrap(both.first?.window), model = try await search(r, "shop")
        for (_, window) in both { r.enter(window) }
        r.sheet = true
        for (name, window) in both { XCTAssertFalse(window.full.takesEscape(try escape(), isAsking: false), "\(name) with a sheet") }
        r.sheet = false
        // A name is typed in a panel of the window: that is a question too.
        model.choice.openChooser()
        XCTAssertTrue(model.isAsking)
        XCTAssertEqual((window as? ProcessNSWindow)?.isAsking(), true, "the window knows of it")
        window.sendEvent(try escape())
        XCTAssertEqual(r.toggles, [], "the panel had it")
        model.choice.close()
        // An input method is composing.
        let field = try XCTUnwrap(window.firstResponder as? NSTextView ?? { model.focusField?(); return window.firstResponder as? NSTextView }())
        field.setMarkedText("k", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(field.hasMarkedText())
        XCTAssertFalse(window.full.takesEscape(try escape(), isAsking: false))
        field.unmarkText()
        XCTAssertTrue(window.full.takesEscape(try escape(), isAsking: false))
        XCTAssertEqual(r.toggles, ["main"])
    }

    func testCommandWClosesInFullScreen() throws {
        let r = rig()
        for (name, window) in try r.open() {
            r.enter(window)
            XCTAssertTrue(window.performKeyEquivalent(with: try key(13, "w", .command)), name)
        }
        XCTAssertTrue(r.main.window == nil && r.main.system.window == nil)
        XCTAssertEqual(r.toggles, [])
    }

    // MARK: the menu

    func testTheMenuItemTurnsItsWordAndDoesItsWork() throws {
        let r = rig()
        _ = try r.open()
        let model = try XCTUnwrap(r.main.model)
        func item() throws -> ProcessMenuItem? {
            let view = try XCTUnwrap(ProcessMenu.all.first { $0.name == "View" })
            return ProcessMenu.menu(view.entries(in: model), in: model).items.first { $0.title.hasSuffix("Full Screen") } as? ProcessMenuItem
        }
        let enter = try XCTUnwrap(try item())
        XCTAssertEqual(enter.title, "Enter Full Screen")
        XCTAssertEqual(enter.keyEquivalent, "f")
        XCTAssertEqual(enter.keyEquivalentModifierMask, [.command, .control])
        enter.press()
        XCTAssertEqual(r.toggles, ["main"])
        r.full = true
        let exit = try XCTUnwrap(try item())
        XCTAssertEqual(exit.title, "Exit Full Screen")
        exit.press()
        XCTAssertEqual(r.toggles, ["main", "main"])
    }

    // MARK: Keep on Top

    func testKeepOnTopRestsInFullScreenAndComesBack() throws {
        let r = rig()
        for (name, window) in try r.open() {
            window.keep(onTop: true)
            XCTAssertEqual(window.level, .floating, name)
            r.enter(window)
            XCTAssertEqual(window.level, .normal, "\(name) in full screen")
            window.keep(onTop: true)
            XCTAssertEqual(window.level, .normal, "\(name): the switch says it again")
            r.leave(window)
            XCTAssertEqual(window.level, .floating, "\(name) after it")
            r.enter(window)
            window.keep(onTop: false)
            r.leave(window)
            XCTAssertEqual(window.level, .normal, "\(name): switched off in full screen")
            window.keep(onTop: true)
            r.post(NSWindow.willEnterFullScreenNotification, window)
            window.full.windowDidFailToEnterFullScreen(window)
            XCTAssertEqual(window.level, .floating, "\(name): it did not get there")
        }
    }

    // MARK: the kept frame

    private let whole = NSRect(x: 0, y: 0, width: 1_900, height: 1_200)

    func testTheFrameOfFullScreenIsNotKept() throws {
        let r = rig()
        for (name, window) in try r.open() {
            r.resize(window, NSRect(x: 40, y: 50, width: 1_000, height: 700))
            let before = window.frame
            XCTAssertEqual(r.saved[name], before, "kept before")
            r.saved = [:]
            r.post(NSWindow.willEnterFullScreenNotification, window)
            XCTAssertEqual(r.saved[name], before, "\(name): what the next opening finds if the program ends now")
            r.resize(window, whole)
            r.post(NSWindow.didEnterFullScreenNotification, window)
            r.post(NSWindow.willExitFullScreenNotification, window)
            XCTAssertEqual(r.saved[name], before, "\(name) in full screen")
            r.resize(window, before)
            r.post(NSWindow.didExitFullScreenNotification, window)
            r.resize(window, NSRect(x: 60, y: 50, width: 1_100, height: 720))
            XCTAssertEqual(r.saved[name], window.frame, "\(name): kept again after it")
            XCTAssertEqual(window.frame.width, 1_100)
        }
    }

    func testClosedInFullScreenTheFrameFromBeforeStaysAndTheNameIsNotTakenBack() throws {
        let r = rig()
        for (name, window) in try r.open() {
            let before = window.frame
            r.enter(window)
            r.resize(window, whole)
            window.close()
            XCTAssertEqual(r.saved[name], before, name)
            r.leave(window)
            XCTAssertEqual(r.names[ObjectIdentifier(window)], "", "\(name): a late word gives the closed window no name")
        }
        XCTAssertTrue(r.main.window == nil && r.main.system.window == nil)
    }

    func testAMinimumThatGrewInFullScreenHoldsAfterIt() throws {
        let r = rig()
        for (name, window) in try r.open() {
            let before = window.frame
            r.enter(window)
            r.resize(window, whole)
            window.contentMinSize = NSSize(width: before.width + 90, height: 300)
            window.setFrame(before, display: false)
            r.leave(window)
            XCTAssertGreaterThanOrEqual(window.contentRect(forFrameRect: window.frame).width, before.width + 90, name)
        }
    }
}
