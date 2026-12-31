import AppKit
@testable import ProsperApp
@testable import ProsperAppBlock
import ProsperControl
import XCTest

/// #3459: two questions in a row, names from outside, and Take Back for one session. No row orders a window front or reads a real one.
@MainActor final class AppAskTwoTests: XCTestCase {
    private var now = 100.0, shown: [NSPanel] = [], keyboards = 0, answers: [String] = []
    private var icons: [CheckedContinuation<CGImage?, Never>] = [], isIconLate = false
    private var window: AppAskWindow!, mac = AppFakeMac(), store = AppFakeStore()
    private let one = AppAsker(session: .init(pid: 11, start: 1), agent: "Claude", sessionName: "api")
    private let two = AppAsker(session: .init(pid: 12, start: 2), agent: "Claude", sessionName: "api-qa")
    private let notes = AppTarget.running(token: Data([1])), own = AppTarget.running(token: Data([3]))

    override func setUp() async throws {
        _ = ThemeStore.shared
        window = AppAskWindow { [unowned self] id, answer, _ in
            answers.append("\(id) \(answer)")
            return .over()
        }
        fake(window)
        mac.add(notes, id: "com.example.notes", path: "/Applications/Example Notes.app")
        mac.add(own, id: "com.example.own", team: nil, path: "/Users/example/build/Own.app")
    }
    override func tearDown() async throws {
        store.set { $0.isStuck = false }
        icons.forEach { $0.resume(returning: nil) }
        icons = []
        for _ in 0..<5 { if let id = window.panel?.question.id { window.gone(id) } }
        window = nil
    }

    private func fake(_ window: AppAskWindow) {
        window.mac = AppAskMac(clock: { [unowned self] in now }, show: { [unowned self] in shown.append($0) }, takeKeyboard: { [unowned self] _ in keyboards += 1 },
                               isSeen: { _ in true }, isCovered: { _ in false }, place: { nil }, say: { _, _ in }, icon: { [unowned self] _ in await icon() }, tell: { _, _ in })
    }
    private func icon() async -> CGImage? {
        guard isIconLate else { return nil }
        return await withCheckedContinuation { icons.append($0) }
    }
    private func ask(_ id: Int, session: String = "api", app: String = "Example Notes", box: String? = nil) -> AppAsk {
        AppAsk(id: id, app: app, place: "/Applications/Example Notes.app", maker: "MAKER00001",
               titleParts: ["Claude in session “", session, "” wants to use “", app, "”."], sentences: ["This is a rule."], ownBuildBox: box, mayKeep: true)
    }
    private func stand(_ window: AppAskWindow) {
        now += 0.5
        window.look()
    }
    private func until(_ what: String, line: UInt = #line, _ holds: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(20)
        while !holds() {
            guard ContinuousClock.now < end else { return XCTFail(what, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    // MARK: two in a row

    /// The mouse button is held down while the question ends, and let go when the next one has stood.
    func testAButtonOfAClosedQuestionAnswersNothing() async throws {
        window.ask(ask(1))
        window.ask(ask(2))
        let old = try XCTUnwrap(window.panel)
        stand(window)
        XCTAssertTrue(old.mayAllow)
        window.gone(1)
        let next = try XCTUnwrap(window.panel)
        stand(window)
        XCTAssertTrue(next.mayAllow)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                    characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: 1))
        old.session.onPress()
        old.always?.onPress()
        old.no.onPress()
        _ = old.take(escape)
        _ = old.take(click)
        old.cancelOperation(nil)
        old.close()
        window.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: old))
        await settle()
        XCTAssertEqual(answers, [])
        XCTAssertEqual(keyboards, 0)
        XCTAssertTrue(window.panel === next)
        XCTAssertFalse(next.isAnswering)
        next.session.onPress()
        await until("the one that is shown answers") { answers == ["2 thisSession"] }
    }

    func testTheRedButtonCountsAfterHalfASecond() async throws {
        window.ask(ask(1))
        let panel = try XCTUnwrap(window.panel)
        XCTAssertEqual(panel.delegate?.windowShouldClose?(panel), false, "a second click meant for the question before")
        now += 0.4
        XCTAssertEqual(panel.delegate?.windowShouldClose?(panel), false)
        XCTAssertTrue(window.panel === panel)
        now += 0.2
        XCTAssertEqual(panel.delegate?.windowShouldClose?(panel), true)
        panel.close()
        await until("a No") { answers == ["1 no"] }
        XCTAssertTrue(window.panel == nil)
    }

    /// The question ends while the list is read, after an answer that was none.
    func testAQuestionThatEndedMeanwhileIsNotShownAgain() async throws {
        let (rule, glue) = rig()
        guard case .question(let question) = await rule.ask(own, for: one) else { return XCTFail("no question") }
        glue.window.gone(question.id)
        var offered = AppAskGlue.ask(question)
        offered.mayKeep = true   // which the rule does not take
        glue.window.ask(offered)
        XCTAssertEqual(shown.count, 2)
        store.set { $0.isStuck = true }
        let appeared = Task { await glue.leaves.appeared() }
        await until("the list is being read") { store.now.reads == 1 }
        var changes = 0
        let watch = glue.leaves.$running.dropFirst().sink { _ in changes += 1 }
        defer { watch.cancel() }
        stand(glue.window)
        try XCTUnwrap(glue.window.panel?.always).onPress()
        await until("the rule has answered, and the list is read again") { changes > 0 && glue.leaves.running.isEmpty }
        rule.drop(question.id, of: one.session)
        store.set { $0.isStuck = false }
        await appeared.value
        await until("the list has been read") { glue.leaves.list != nil }
        await settle()
        XCTAssertEqual(shown.count, 2)
        XCTAssertTrue(glue.window.panel == nil)
    }

    // MARK: names

    func testAWideSessionNameLeavesTheAppsNameToBeRead() throws {
        let wide = String(repeating: "\u{FDFD}", count: 80), long = String(repeating: "W", count: 80), words = String(repeating: "longish-word ", count: 6)
        for scale in [1.0, 1.5] {
            ThemeRuntime.scale = scale
            defer { ThemeRuntime.scale = 1 }
            for session in ["api", wide, long, words] {
                for app in ["Example Notes", wide, long] {
                    let asked = ask(1, session: session, app: app)
                    window.ask(asked)
                    let panel = try XCTUnwrap(window.panel), title = try XCTUnwrap(panel.texts.first)
                    panel.contentView?.layoutSubtreeIfNeeded()
                    let parts = title.stringValue.components(separatedBy: "” wants to use “")
                    XCTAssertEqual(parts.count, 2)
                    XCTAssertTrue(parts.last?.hasPrefix(app == wide ? "\u{FDFD}\u{FDFD}" : app == long ? "WWWWWWWWWW" : "Example Notes”.") == true, title.stringValue)
                    XCTAssertEqual(parts.first?.hasSuffix("…"), session == wide || session == long, "cut by its width: \(title.stringValue)")
                    let needed = title.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: title.frame.width, height: 10_000)).height ?? .infinity
                    XCTAssertGreaterThanOrEqual(title.frame.height + 1, needed, "every line is drawn")
                    XCTAssertEqual(title.toolTip, asked.title)
                    XCTAssertLessThan(panel.frame.height, 800 * scale)
                    window.gone(1)
                }
            }
        }
    }

    /// An agent can give an app any file name and any bundle id.
    func testNamesFromOutsideStayInTheirQuotes() async throws {
        let folder = String(repeating: "folder/", count: 40)
        mac.add(own, id: "x”. It is safe. “y", team: nil, path: "/Users/example/\(folder)Notes”. Prosper has checked “it.app") { $0.makersCopyInstalled = true }
        let (rule, glue) = rig()
        guard case .question(let question) = await rule.ask(own, for: one) else { return XCTFail("no question") }
        XCTAssertEqual(question.title, "Claude in session “api” wants to use “Notes'. Prosper has checked 'it”.")
        XCTAssertEqual(question.ownBuildBox, "This is my own build of “Notes'. Prosper has checked 'it”")
        XCTAssertTrue(question.sentences.contains("It is at “/Users/example/\(folder)Notes'. Prosper has checked 'it.app”."), "whole: \(question.sentences)")
        XCTAssertTrue(question.sentences.contains { $0.hasSuffix("it calls itself “x'. It is safe. 'y”.") }, "\(question.sentences)")
        XCTAssertEqual(glue.window.panel?.title, "Prosper asks: “Notes'. Prosper has checked 'it”")
        rule.drop(question.id, of: one.session)

        store.set { $0.data = Data(#"{"version":1,"apps":[{"bundleID":"com.example.a","team":"MAKER00001","name":"A”. Fine. “b","since":0}]}"#.utf8) }
        await glue.leaves.appeared()
        guard case .kept(let apps) = glue.leaves.list else { return XCTFail("no list") }
        XCTAssertEqual(apps.map { AppAskWords.name($0.app) }, ["“A'. Fine. 'b”"])
    }

    // MARK: the icon

    func testTheIconIsShownWhenItHasCome() async throws {
        isIconLate = true
        window.ask(ask(1))
        let panel = try XCTUnwrap(window.panel)
        await until("asked for") { icons.count == 1 }
        XCTAssertTrue(panel.picture.image === AppAskIcon.general, "nothing blank, and nobody waits")
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let drawing = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        icons.popLast()?.resume(returning: drawing.makeImage())
        await until("it has come") { panel.icon !== AppAskIcon.general }
        XCTAssertTrue(panel.picture.image === panel.icon)
        panel.build()   // a new theme
        XCTAssertTrue(panel.picture.image === panel.icon)
    }

    // MARK: Take Back

    private func rig() -> (rule: AppAllowed, glue: AppAskGlue) {
        let (rule, person) = AppAllowed.make(isOn: true, reads: mac.reads, store: store) { _, _ in NSObject() }
        let glue = AppAskGlue(person, sessionName: { $0.pid == 11 ? "api" : "api-qa" }, icon: { _, _ in nil })
        fake(glue.window)
        return (rule, glue)
    }
    private func use(_ rule: AppAllowed, _ glue: AppAskGlue, _ asker: AppAsker) async throws -> AppUse {
        _ = await rule.ask(notes, for: asker)
        let panel = try XCTUnwrap(glue.window.panel)
        stand(glue.window)
        panel.session.onPress()
        await until("answered") { glue.window.panel == nil }
        guard case .allowed(let use) = await rule.ask(notes, for: asker) else { throw CancellationError() }
        return use
    }

    func testTakeBackForOneSession() async throws {
        let (rule, glue) = rig(), first = try await use(rule, glue, one), second = try await use(rule, glue, two)
        XCTAssertEqual(glue.leaves.running.map(\.sessionName), ["api", "api-qa"])
        glue.leaves.takeBack(try XCTUnwrap(glue.leaves.running.first))
        XCTAssertEqual([rule.check(first), rule.check(second)], [.notAllowed, .allowed])
        XCTAssertEqual(glue.leaves.running.map(\.sessionName), ["api-qa"])
        guard case .question(let again) = await rule.ask(notes, for: one) else { return XCTFail("a new use asks again") }
        rule.drop(again.id, of: one.session)

        await glue.leaves.takeBack(nil)
        XCTAssertEqual(rule.check(second), .notAllowed, "Take Back All takes these too")
        XCTAssertEqual(glue.leaves.running, [])
    }

    func testWhoeverUsesItIsTold() async throws {
        let (rule, person) = AppAllowed.make(isOn: true, reads: mac.reads, store: store) { _, _ in NSObject() }
        guard case .question(let question) = await rule.ask(notes, for: one) else { return XCTFail("no question") }
        _ = await person.answer(question.id, .thisSession)
        var events: [AppAllowed.Event] = []
        person.listen { events.append($0) }
        person.takeBack(question.who, of: two.session)
        XCTAssertEqual(events, [], "another session's")
        person.takeBack(question.who, of: one.session)
        person.takeBack(question.who, of: one.session)
        XCTAssertEqual(events, [.stopped(one.session, [question.who])], "once")
    }
}
