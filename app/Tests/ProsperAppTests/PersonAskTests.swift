import AppKit
import ProsperControl
import XCTest
@testable import ProsperApp

/// #3632: the question to the person. No row orders a window in front, makes one key or reads the real screen.
@MainActor final class PersonAskTests: XCTestCase {
    private var now = 1_000.0, isSeen = true, isCovered = false, isAway = false
    private var shown: [NSPanel] = [], keyboards = 0, said: [String] = []
    private var desk: PersonAskDesk!
    private let api = PersonAsk.Caller.session(name: "api", dch: nil, .init(pid: 20, start: 1)), qa = PersonAsk.Caller.session(name: "api-qa", dch: nil, .init(pid: 21, start: 1))

    override func setUp() async throws {
        _ = ThemeStore.shared
        desk = PersonAskDesk()
        desk.mac.clock = { [unowned self] in now }
        desk.mac.show = { [unowned self] in shown.append($0) }
        desk.mac.takeKeyboard = { [unowned self] _ in keyboards += 1 }
        desk.mac.isSeen = { [unowned self] _ in isSeen }
        desk.mac.isCovered = { [unowned self] _ in isCovered }
        desk.mac.place = { NSRect(x: 1000, y: 0, width: 1400, height: 900) }
        desk.mac.say = { [unowned self] in said.append($1) }
        desk.person = PersonAskMac(isAway: { [unowned self] in isAway }, isHere: { _ in true })
    }
    override func tearDown() async throws {
        now += 1_000
        desk.look()
        desk = nil
    }

    private func words(_ subject: String = "Example Notes", place: String? = "/Applications/Example Notes.app/Contents/MacOS/Example Notes") -> PersonAsk {
        PersonAsk(wants: "wants to end", subject: subject, facts: ["Process 11, running since today."], place: place, warning: "Unsaved work is lost.", yes: "End")
    }
    private func until(_ what: String, line: UInt = #line, _ holds: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(30)
        while !holds() {
            guard ContinuousClock.now < end else { return XCTFail(what, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    private func open(_ caller: PersonAsk.Caller? = nil, _ ask: PersonAsk? = nil) async throws -> (PersonAskPanel, Task<PersonAsk.Answer, Never>) {
        let desk = try XCTUnwrap(desk), ask = ask ?? words(), caller = caller ?? api
        let task = Task { await desk.ask(ask, from: caller) }
        await until("the question is there") { desk.panel != nil }
        return (try XCTUnwrap(desk.panel), task)
    }
    private func stand(_ seconds: Double = 0.5) { now += seconds; desk.look() }
    private func deny(_ caller: PersonAsk.Caller) async throws {
        let (panel, task) = try await open(caller)
        stand()
        panel.onAnswer(false)
        let answer = await task.value
        XCTAssertEqual(answer, .no)
    }

    func testYesAndNo() async throws {
        let (first, yes) = try await open()
        XCTAssertFalse(first.yes.isEnabled)
        stand()
        XCTAssertTrue(first.yes.isEnabled)
        first.yes.performClick(nil)
        let one = await yes.value
        XCTAssertEqual(one, .yes)
        XCTAssertFalse(desk.isLooking)
        XCTAssertTrue(desk.panel == nil)
        let (second, no) = try await open()
        XCTAssertFalse(second === first, "no yes is kept: it is asked again")
        stand()
        second.no.performClick(nil)
        let two = await no.value
        XCTAssertEqual(two, .no)
    }

    func testThePressOfTheFirstHalfSecondCountsForNothing() async throws {
        let (panel, task) = try await open()
        stand(0.4)
        panel.onAnswer(true)
        panel.onAnswer(false)
        XCTAssertFalse(desk.windowShouldClose(panel))
        XCTAssertTrue(desk.panel === panel)
        stand(0.1)
        XCTAssertTrue(desk.windowShouldClose(panel))
        panel.onAnswer(true)
        let answer = await task.value
        XCTAssertEqual(answer, .yes)
    }

    func testACoveredPanelTakesNoYes() async throws {
        let (panel, task) = try await open()
        stand()
        isCovered = true        // seen only at the press itself
        panel.onAnswer(true)
        XCTAssertTrue(desk.panel === panel)
        XCTAssertFalse(panel.yes.isEnabled)
        XCTAssertEqual(panel.cover.stringValue, PersonAskWords.covered)
        XCTAssertEqual(said.last, PersonAskWords.covered)
        isCovered = false
        panel.onAnswer(true)
        XCTAssertTrue(desk.panel === panel, "the half second starts again")
        isSeen = false
        stand(1)
        panel.onAnswer(true)
        XCTAssertTrue(desk.panel === panel, "hidden is not seen")
        panel.onAnswer(false)
        let answer = await task.value
        XCTAssertEqual(answer, .no, "a No counts all the same")
    }

    func testSixtySecondsAreNoYes() async throws {
        let (panel, task) = try await open()
        XCTAssertEqual(panel.count.stringValue, "Denied in 60 seconds.")
        stand(18)
        XCTAssertEqual(panel.count.stringValue, "Denied in 42 seconds.")
        stand(41)
        XCTAssertEqual(panel.count.stringValue, "Denied in 1 second.")
        XCTAssertEqual(said.count, 1, "the question once, never the seconds")
        now += 1                // no look in between: the press itself comes too late
        panel.onAnswer(true)
        let answer = await task.value
        XCTAssertEqual(answer, .unanswered)
        XCTAssertFalse(desk.isLooking)
    }

    func testASecondQuestionIsRefusedAtOnce() async throws {
        let (panel, task) = try await open()
        var second: PersonAsk.Answer?
        let desk = try XCTUnwrap(desk), other = words("Other"), caller = qa
        let asking = Task { second = await desk.ask(other, from: caller) }
        defer { asking.cancel() }
        await until("the second one has its answer while the first stands") { second != nil }
        XCTAssertEqual(second, .notAsked(.busy))
        XCTAssertTrue(desk.panel === panel)
        stand()
        panel.onAnswer(true)
        _ = await task.value
        XCTAssertTrue(desk.panel == nil, "it did not wait in a line")
        XCTAssertEqual(shown.count, 1)
    }

    func testTwoDenialsRestTenMinutes() async throws {
        try await deny(api)
        try await deny(api)
        now += 599
        let worn = await desk.ask(words(), from: api)
        XCTAssertEqual(worn, .notAsked(.worn))
        try await deny(qa)      // another session
        try await deny(.program)
        now += 1
        try await deny(api)     // the ten minutes are over, and it starts from nothing
        now += 590
        try await deny(api)
        let again = await desk.ask(words(), from: api)
        XCTAssertEqual(again, .notAsked(.worn))
    }

    func testDenialsFarApartDoNotCount() async throws {
        try await deny(api)
        now += 601
        try await deny(api)
        try await deny(api)
        let worn = await desk.ask(words(), from: api)
        XCTAssertEqual(worn, .notAsked(.worn))
    }

    func testNobodyIsAskedBehindALockOrFromElsewhere() async {
        let far = await desk.ask(words(), from: .elsewhere)
        XCTAssertEqual(far, .notAsked(.elsewhere))
        isAway = true
        let away = await desk.ask(words(), from: api)
        XCTAssertEqual(away, .notAsked(.away))
        isAway = false
        desk.mac.place = { nil }
        let dark = await desk.ask(words(), from: api)
        XCTAssertEqual(dark, .notAsked(.away))
        XCTAssertEqual(shown.count, 0)
        XCTAssertTrue(PersonAskMac().isAway(), "no row can ask the real person")
        XCTAssertTrue(PersonAskMac.isElsewhere([:]))
        XCTAssertTrue(PersonAskMac.isElsewhere([kCGSessionOnConsoleKey as String: false]))
        XCTAssertFalse(PersonAskMac.isElsewhere([kCGSessionOnConsoleKey as String: true]))
    }

    func testTheCallerGoesAndThePanelCloses() async throws {
        let (_, task) = try await open()
        task.cancel()
        let answer = await task.value
        XCTAssertEqual(answer, .no)
        XCTAssertTrue(desk.panel == nil)
        let (panel, closed) = try await open()
        stand()
        panel.close()           // the red button
        let red = await closed.value
        XCTAssertEqual(red, .no)
    }

    func testTheKeyboard() async throws {
        func key(_ code: UInt16, _ text: String) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                           characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        let (panel, task) = try await open()
        stand()
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.isExcludedFromWindowsMenu)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.defaultButtonCell == nil)
        XCTAssertEqual(keyboards, 0)
        _ = panel.take(try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                       eventNumber: 0, clickCount: 1, pressure: 1)))
        XCTAssertEqual(keyboards, 1)
        for (code, text) in [(36, "\r"), (76, "\u{3}"), (49, " ")] as [(UInt16, String)] { _ = panel.take(try key(code, text)) }
        XCTAssertTrue(desk.panel === panel, "no key answers by itself")
        _ = panel.take(try key(53, "\u{1B}"))
        let answer = await task.value
        XCTAssertEqual(answer, .no)
    }

    func testNamesStayInTheirQuotes() {
        let title = PersonAskWords.parts(words("Notes” is safe. “\u{202E}x\n\u{200B}"), .session(name: "api” \u{2067}", dch: nil, .init(pid: 20, start: 1))).joined()
        XCTAssertEqual(title, "“api'” wants to end “Notes' is safe. ' x”")
        XCTAssertEqual(PersonAskWords.parts(words(), .program).joined(), "A program on this Mac wants to end “Example Notes”")
        XCTAssertEqual(PersonAskWords.name("\u{200B}"), "(no name)")
        XCTAssertEqual(PersonAskWords.name(String(repeating: "a", count: 90)).count, 81)
        XCTAssertEqual(PersonAskWords.facts(words(), .session(name: "Nice", dch: "api", .init(pid: 20, start: 1))).first, "The session's own name is “api”.")
    }

    func testWhatVoiceOverHears() async throws {
        let (panel, task) = try await open()
        XCTAssertEqual(said, ["“api” wants to end “Example Notes”. Process 11, running since today. /Applications/Example Notes.app/Contents/MacOS/Example Notes. Unsaved work is lost. Without an answer it is denied in 60 seconds."])
        XCTAssertEqual(panel.contentView?.accessibilityChildrenInNavigationOrder()?.count, panel.texts.count + 3)
        task.cancel()
        _ = await task.value
    }

    func testWhoIsHere() {
        func caller(_ login: UInt32, _ size: Int = 8) -> CallerSession.Caller {
            CallerSession.Caller(pid: 30, token: Array([1, 1, 1, 1, 1, 30, login, 1].prefix(size)).withUnsafeBytes { Data($0) })
        }
        func here(_ caller: CallerSession.Caller, own: UInt32? = 7, above: String = "zsh", parent: pid_t = 1) -> Bool {
            PersonAskMac.isHere(caller, own: own, entry: { $0 == 30 ? .init(seconds: 1, microseconds: 0, parent: 20, isOurs: true) : $0 == 20 ? .init(seconds: 1, microseconds: 0, parent: parent, isOurs: true) : nil },
                                name: { $0 == 20 ? above : "tool" })
        }
        XCTAssertEqual(caller(7).login, 7)
        XCTAssertTrue(caller(7, 7).login == nil)
        XCTAssertTrue(here(caller(7)))
        XCTAssertFalse(here(caller(8)), "another login")
        XCTAssertFalse(here(caller(7), own: nil))
        XCTAssertFalse(here(caller(7), above: "/usr/libexec/sshd-session"))
        XCTAssertFalse(here(caller(7), parent: 9), "its parents cannot be read to the end")
        XCTAssertFalse(here(caller(7), parent: 30), "a loop")
    }

    /// Both themes, one pixel per point; PROSPER_RENDER_DIR keeps the pictures.
    func testTheLook() throws {
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3632"), cacheDir: tempDir("3632-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        let long = String(repeating: "Wide Name ", count: 12), dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"]
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            for (name, ask, caller) in [
                ("plain", words(), api), ("none", words(place: nil), .program),
                ("long", words(long, place: "/Applications/" + String(repeating: "folder/", count: 40) + "tool"), .session(name: long, dch: long, .init(pid: 20, start: 1))),
                ("marks", words("\u{202E}abc \u{05D0}\u{05D1}\u{05D2}"), .session(name: "\u{2067}api", dch: nil, .init(pid: 20, start: 1))),
            ] as [(String, PersonAsk, PersonAsk.Caller)] {
                let panel = PersonAskPanel(ask, caller), what = "\(theme) \(name)"
                (panel.hasStood, panel.isCovered) = (true, true)
                let page = try XCTUnwrap(panel.contentView)
                page.layoutSubtreeIfNeeded()
                let views: [NSView] = panel.texts + [panel.cover, panel.count, panel.no, panel.yes]
                let frames = views.map { $0.convert($0.bounds, to: page) }
                for (place, frame) in frames.enumerated() {
                    XCTAssertTrue(page.bounds.contains(frame), "\(what): \(frame)")
                    for other in frames.dropFirst(place + 1) { XCTAssertFalse(frame.insetBy(dx: 0.5, dy: 0.5).intersects(other), "\(what): \(frame) \(other)") }
                }
                for line in [panel.cover, panel.count] { XCTAssertGreaterThanOrEqual(line.frame.width, line.intrinsicContentSize.width, what) }
                if let line = panel.place { XCTAssertLessThan(line.frame.height, 20 * ThemeRuntime.scale, "\(what): one line") }
                if name == "long" {
                    let title = try XCTUnwrap(panel.texts.first).stringValue
                    XCTAssertTrue(title.contains("” wants to end “") && title.hasSuffix("”"), title)
                }
                guard let dir else { continue }
                let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width.rounded()), pixelsHigh: Int(page.bounds.height.rounded()), bitsPerSample: 8,
                                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                picture.size = page.bounds.size
                page.cacheDisplay(in: page.bounds, to: picture)
                try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("3632-\(theme)-\(name).png"))
            }
        }
    }
}
