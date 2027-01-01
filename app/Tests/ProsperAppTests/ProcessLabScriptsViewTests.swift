import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3546: the colours of a script, its editor, the output and the window.
@MainActor
final class ProcessLabScriptsViewTests: XCTestCase {
    private func rig(_ name: String = #function, holds: Bool = true) -> ScriptsRig {
        let rig = ScriptsRig(tempDir(name).appendingPathComponent("Scripts"), holds: holds)
        addTeardownBlock { @MainActor in rig.scripts.close() }
        return rig
    }
    private func text(_ string: String) -> ProcessLabScriptsText {
        let text = ProcessLabScriptsText(calls: ProcessLabScriptCall.basic)
        text.put(string)
        return text
    }
    /// Each coloured piece with its first letter of the kind.
    private func look(_ text: ProcessLabScriptsText) -> [String] {
        (0..<text.lineCount).flatMap { line in
            text.spans(ofLine: line).map { "\($0.kind) " + (text.string as NSString).substring(with: $0.range).trimmingCharacters(in: .newlines) }
        }
    }
    private func type(_ new: String, _ text: ProcessLabScriptsText, at place: Int, instead length: Int = 0) {
        text.storage.replaceCharacters(in: NSRange(location: place, length: length), with: new)
    }

    // MARK: colours

    func testWhatHasWhichColour() {
        XCTAssertEqual(look(text("local n = 0x1F + 1e-3 .. 'it\\'s' -- end\nprint(t.print, t:wait(), ends) wait(.5)")),
                       ["word local", "number 0x1F", "number 1e-3", "text 'it\\'s'", "note -- end", "call print", "call wait", "number .5"])
        XCTAssertEqual(look(text("a = [[x\n]=] end\n]] end")), ["text [[x", "text ]=] end", "text ]]", "word end"])
        XCTAssertEqual(look(text("--[==[ one\n]] print\n]==] print")), ["note --[==[ one", "note ]] print", "note ]==]", "call print"])
        XCTAssertEqual(look(text("a = \"x\\\nend\" end")), ["text \"x\\", "text end\"", "word end"], "a text goes on behind its \\")
        XCTAssertEqual(look(text("a = \"x\nend")), ["text \"x", "word end"], "one without its end stops with the line")
        XCTAssertEqual(look(text("")), [])
    }

    func testEachColourCanBeReadOnItsGround() {
        for set in [ProcessLabScriptsColours.dark, .light] {
            for colour in ProcessLabScriptsKind.allCases.map({ set[$0] }) + [set.text] {
                XCTAssertGreaterThanOrEqual(ThemeContrastTests.contrast(colour, on: set.ground), 7)
                XCTAssertGreaterThanOrEqual(ThemeContrastTests.contrast(colour, on: set.mark), 4.5)
            }
            XCTAssertGreaterThanOrEqual(ThemeContrastTests.contrast(set.text, on: set.chosen), 7)
        }
    }

    func testOneLetterInAMegabyteReadsItsLineAlone() {
        let line = "local value = 12 -- a note of it\n", text = text(String(repeating: line, count: (1 << 20) / line.utf8.count))
        XCTAssertGreaterThan(text.lineCount, 30_000)
        let place = text.range(ofLine: 15_000).location + 6, before = text.readLines
        var drawn: [NSRange] = []
        text.onLook = { drawn.append($0) }
        type("x", text, at: place)
        // AppKit tells the whole line as changed, so its two neighbours are read too.
        let once = text.readLines - before
        XCTAssertLessThanOrEqual(once, 3)
        XCTAssertEqual(drawn.count, 0, "nothing else is drawn again")
        type("\n", text, at: place)
        XCTAssertLessThanOrEqual(text.readLines - before - once, 4, "two lines now")
        XCTAssertEqual(text.range(ofLine: 20_000).location, 20_000 * line.utf8.count + 2 - line.utf8.count)
    }

    func testAnOpenTextColoursToTheEndAndBack() {
        let text = text(String(repeating: "print(1)\n", count: 50))
        var drawn: [NSRange] = []
        text.onLook = { drawn.append($0) }
        for open in ["[[", "--[["] {
            type(open, text, at: 9)
            XCTAssertEqual(text.spans(ofLine: 40).map(\.kind), [open == "[[" ? .text : .note])
            XCTAssertEqual(drawn.last.map { NSMaxRange($0) }, text.storage.length)
            type("", text, at: 9, instead: open.count)
            XCTAssertEqual(text.spans(ofLine: 40).map(\.kind), [.call, .number])
        }
    }

    /// Whatever is typed, it looks as the same text read at once.
    func testEveryChangeLooksAsTheTextReadAnew() {
        var seed: UInt64 = 3_546
        func dice(_ most: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % max(1, most)
        }
        let parts = ["\n", "\r\n", "\r", "[[", "]]", "--", "--[=[", "]=]", "\"", "\\", "\\\n", "print", " ", "12", "end\n", "\u{2028}", "é"], changing = text("")
        for step in 0..<600 {
            let place = dice(changing.storage.length + 1), length = dice(4) == 0 ? dice(min(12, changing.storage.length - place) + 1) : 0
            type(dice(5) == 0 ? "" : parts[dice(parts.count)], changing, at: place, instead: length)
            let fresh = text(changing.string)
            guard changing.lineCount == fresh.lineCount, look(changing) == look(fresh) else { return XCTFail("step \(step): \(changing.string.debugDescription)") }
        }
    }

    // MARK: the editor

    private func pane(_ window: NSWindow) throws -> ProcessLabScriptsPane { try XCTUnwrap(ScriptsRig.views(ProcessLabScriptsPane.self, in: window.contentView).first) }

    func testTheEditorChangesNothingByItself() throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session), view = try pane(window).view
        XCTAssertFalse(view.isEditable, "no script yet")
        rig.scripts.add()
        XCTAssertTrue(view.isEditable)
        for (name, isOn) in [("quotes", view.isAutomaticQuoteSubstitutionEnabled), ("dashes", view.isAutomaticDashSubstitutionEnabled), ("texts", view.isAutomaticTextReplacementEnabled),
                             ("spelling", view.isContinuousSpellCheckingEnabled), ("correction", view.isAutomaticSpellingCorrectionEnabled), ("grammar", view.isGrammarCheckingEnabled),
                             ("completion", view.isAutomaticTextCompletionEnabled), ("links", view.isAutomaticLinkDetectionEnabled), ("rich", view.isRichText)] { XCTAssertFalse(isOn, name) }
        XCTAssertEqual(view.inlinePredictionType, .no)
        XCTAssertTrue(view.usesFindBar)
        XCTAssertEqual(view.accessibilityLabel(), ProcessLabScriptsPane.voice)
        XCTAssertEqual(try pane(window).layoutManager(view.layoutManager!, shouldUseTemporaryAttributes: [:], forDrawingToScreen: true, atCharacterIndex: 0, effectiveRange: nil)?.count, 0)
    }

    /// The numbers lie over the left of the clip view: at 0 they would cover the first signs of each line.
    func testTheTextBeginsBesideItsNumbers() throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session), pane = try pane(window)
        func check(_ what: String, line: UInt = #line) throws {
            window.contentView?.layoutSubtreeIfNeeded()
            let ruler = try XCTUnwrap(pane.scroll.verticalRulerView)
            XCTAssertGreaterThan(ruler.ruleThickness, 10, what, line: line)
            XCTAssertGreaterThanOrEqual(pane.scroll.convert(NSPoint.zero, from: pane.view).x, pane.scroll.convert(ruler.bounds, from: ruler).maxX - 0.5, what, line: line)
        }
        rig.scripts.add()
        try check("empty")
        let first = try rig.chosen, thin = pane.scroll.verticalRulerView?.ruleThickness ?? 0
        pane.view.insertText(String(repeating: "print(1)\n", count: 1_200), replacementRange: pane.view.selectedRange())
        XCTAssertGreaterThan(pane.scroll.verticalRulerView?.ruleThickness ?? 0, thin)
        try check("wider numbers")
        rig.scripts.add()
        try check("another")
        rig.scripts.choose(first)
        try check("back")
        for _ in 0..<4 { rig.scripts.size(by: 1) }
        pane.look()
        try check("larger")
    }

    func testTabsAndReturn() throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session), pane = try pane(window), view = pane.view
        rig.scripts.add()
        func press(_ act: Selector) { if !pane.textView(view, doCommandBy: act) { view.doCommand(by: act) } }
        press(#selector(NSResponder.insertTab(_:)))
        view.insertText("if a", replacementRange: view.selectedRange())
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, "  if a\n  ")
        view.insertText("b\n\nc", replacementRange: view.selectedRange())
        view.setSelectedRange(NSRange(location: 0, length: 11))
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, "    if a\n    b\n\nc", "an empty line stays empty, and the one behind is not chosen")
        press(#selector(NSResponder.insertBacktab(_:)))
        press(#selector(NSResponder.insertBacktab(_:)))
        XCTAssertEqual(view.string, "if a\nb\n\nc")
        press(#selector(NSResponder.insertBacktab(_:)))
        XCTAssertEqual(view.string, "if a\nb\n\nc")
        XCTAssertEqual(try rig.chosen.text.string, view.string)
    }

    func testEachScriptHasItsOwnStepsAndPlace() throws {
        let rig = rig(), (held, window) = try rig.window(LabSessionRig().session), view = try pane(window).view
        rig.scripts.add()
        let first = try rig.chosen
        view.insertText("one", replacementRange: view.selectedRange())
        rig.scripts.add()
        view.insertText("two", replacementRange: view.selectedRange())
        rig.scripts.choose(first)
        XCTAssertEqual(view.string, "one")
        XCTAssertEqual(view.selectedRange().location, 3)
        XCTAssertTrue(view.undoManager === first.text.undo)
        first.text.undo.undo()
        XCTAssertEqual(view.string, "")
        XCTAssertEqual(rig.scripts.items.last?.text.string, "two")
        XCTAssertTrue(held.windowWillReturnUndoManager(window) === rig.scripts.undo)
    }

    // MARK: the output

    func testTenThousandLinesMakeOnlyThoseOnScreenAndStayWhereThePersonIs() async throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session)
        rig.scripts.add()
        let output = try XCTUnwrap(ScriptsRig.views(ProcessLabScriptsOutputPane.self, in: window.contentView).first), item = try rig.chosen
        try await rig.run("for i = 1, 10000 do print(i) end wait(1000)")
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(output.numberOfRows(in: output.table), 10_000)
        XCTAssertLessThan(output.made, 400)
        let clip = output.scroll.contentView
        XCTAssertGreaterThanOrEqual(clip.bounds.maxY, output.table.frame.maxY - 1, "the end")
        clip.scroll(to: NSPoint(x: 0, y: output.table.rowHeight * 5_000))
        XCTAssertFalse(item.outputFollows)
        rig.scripts.stop()
        await until("the stop") { !item.state.isActive }

        // A run that goes on printing while the person looks at what was before.
        try await rig.run("for i = 1, 10000 do print(i) end wait(1000)")
        clip.scroll(to: NSPoint(x: 0, y: output.table.rowHeight * 5_000))
        XCTAssertEqual(item.outputTop, 5_000)
        output.table.selectRowIndexes([5_000], byExtendingSelection: false)
        rig.scripts.onOutput()
        XCTAssertEqual(clip.bounds.minY, output.table.rowHeight * 5_000, accuracy: 1, "it stays")
        XCTAssertEqual(output.table.selectedRowIndexes, [5_000])
        clip.scroll(to: NSPoint(x: 0, y: output.table.frame.maxY - clip.bounds.height))
        XCTAssertTrue(item.outputFollows, "at the end again")
        rig.scripts.clearOutput()
        XCTAssertEqual(output.numberOfRows(in: output.table), 0)
        XCTAssertEqual(item.state, .waiting, "it goes on")
    }

    func testOlderLinesThatGoLeaveThoseOnScreen() async throws {
        let rig = rig(holds: false), (_, window) = try rig.window(LabSessionRig().session)
        rig.scripts.add()
        let output = try XCTUnwrap(ScriptsRig.views(ProcessLabScriptsOutputPane.self, in: window.contentView).first), item = try rig.chosen
        try await rig.run("for i = 1, 10300 do print(i) end nope()")
        XCTAssertEqual(item.runner.output.lines.first, "301")
        XCTAssertEqual(item.runner.output.gone, 300)
        XCTAssertNotNil(item.runner.output.notice)
        XCTAssertEqual(output.numberOfRows(in: output.table), 10_001, "and the error below")
        var gone: [Int] = []
        rig.scripts.goTo = { gone.append($0) }
        output.pressed(5)
        XCTAssertEqual(gone, [])
        output.pressed(10_000)
        XCTAssertEqual(gone, [0])
    }

    // MARK: the window

    private func key(_ letters: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil, characters: letters,
                                       charactersIgnoringModifiers: letters, isARepeat: false, keyCode: code))
    }

    func testTheKeysOfTheWindow() async throws {
        let rig = rig(), (held, window) = try rig.window(LabSessionRig().session)
        var found: [NSTextFinder.Action] = []
        held.find = { found.append($0) }
        XCTAssertTrue(window.performKeyEquivalent(with: try key("n", 45)))
        XCTAssertEqual(rig.names, ["Script"])
        try rig.type("wait(1000)")
        let item = try rig.chosen
        XCTAssertTrue(window.performKeyEquivalent(with: try key("\r", 36)))
        XCTAssertTrue(item.state.isActive)
        XCTAssertEqual(item.text.string, "wait(1000)", "the text stays")
        XCTAssertTrue(window.performKeyEquivalent(with: try key(".", 47)))
        XCTAssertEqual(item.state, .stopping)
        for (letters, flags) in [("+", NSEvent.ModifierFlags.command), ("=", .command), ("-", .command)] { XCTAssertTrue(window.performKeyEquivalent(with: try key(letters, 0, flags))) }
        XCTAssertEqual(rig.scripts.kept.size, 13)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("0")))
        XCTAssertEqual(rig.scripts.kept.size, 12)
        for (letter, flags) in [("f", NSEvent.ModifierFlags.command), ("f", [.command, .option]), ("g", .command), ("g", [.command, .shift])] { XCTAssertTrue(held.key(try key(letter, 0, flags))) }
        XCTAssertEqual(found, [.showFindInterface, .showReplaceInterface, .nextMatch, .previousMatch])
        XCTAssertFalse(held.key(try key("s", 1)))
        XCTAssertFalse(held.key(try key("n", 45, [])))
        await until("the stop") { !item.state.isActive }
    }

    func testItIsNotDrawnWhileNobodySeesIt() async throws {
        let rig = rig(), (held, window) = try rig.window(LabSessionRig().session)
        XCTAssertTrue(window.isExcludedFromWindowsMenu)
        XCTAssertFalse(window.isRestorable)
        rig.scripts.add()
        held.isCovered = { _ in true }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertFalse(rig.scripts.isVisible)
        var drawn = 0
        rig.scripts.onOutput = { drawn += 1 }
        let item = try rig.chosen
        try rig.type("print(1)\nwait(1000)")
        rig.scripts.run()
        let turn = rig.scripts.turn
        await until("the output") { item.hasNews }
        XCTAssertEqual(drawn, 0)
        XCTAssertEqual(rig.scripts.turn, turn)
        held.isCovered = { _ in false }
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertGreaterThan(drawn, 0)
        XCTAssertFalse(item.hasNews)
    }

    func testTheLabOpensHoldsAndClosesIt() async throws {
        _ = ThemeStore.shared
        for way in ["close", "quit", "ended", "other"] {
            let rig = LabSessionRig(), own = self.rig("lab" + way), center = NotificationCenter()
            let model = ProcessLabModel(session: rig.session, picker: LabRig([]).picker, kept: KeptTableModel(locale: Locale(identifier: "en_US")), icons: ProcessIcons(fetch: { _, _ in nil }), libraries: { _, _ in nil })
            let lab = ProcessLabWindow { model }
            (lab.present, lab.rememberFrame, lab.isCovered, lab.quitting) = ({ _ in }, { _ in }, { _ in false }, center)
            lab.makeScripts = { model in
                let made = ProcessLabScriptsWindow(own.scripts, model.session)
                (made.present, made.rememberFrame, made.isCovered, made.isKey) = ({ _ in }, { _ in }, { _ in false }, { _ in true })
                return made
            }
            lab.show()
            addTeardownBlock { @MainActor in lab.close() }
            await rig.open()
            model.run(.scripts)
            let held = try XCTUnwrap(lab.scripts)
            model.run(.scripts)
            XCTAssertTrue(lab.scripts === held, "one at a time")
            own.scripts.add()
            try await own.run("wait(1000)")
            try own.type("-- typed\n")
            let item = try own.chosen
            XCTAssertTrue(item.runner.mayAct)
            switch way {
            case "close": lab.close()
            case "quit": center.post(name: NSApplication.willTerminateNotification, object: nil)
            case "ended": await rig.say(.over(MemoryOver(.ended, "It ended.")))
            default: rig.session.open(LabSessionRig.program(8))
            }
            XCTAssertFalse(item.runner.mayAct, way)
            await until("the end") { !item.state.isActive }
            XCTAssertEqual(item.state, way == "close" || way == "quit" ? .stopped : .programEnded, way)
            if way == "close" || way == "quit" { XCTAssertEqual(own.file("Script"), "-- typed\nwait(1000)", way) }
            XCTAssertEqual(lab.scripts == nil, way == "close", way)
            if way == "close" { XCTAssertNil(held.window) }
        }
    }

    func testItHoldsAtItsSmallestSize() async throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session)
        rig.scripts.add()
        try await rig.run("nope()")
        let size = ProcessLabScriptsView.smallestSize(scale: ThemeRuntime.scale)
        window.setContentSize(size)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(window.contentView?.bounds.size, size)
        XCTAssertGreaterThan(try pane(window).frame.height, 60)
        XCTAssertGreaterThan(try pane(window).frame.width, 250)
        let list = try XCTUnwrap(ScriptsRig.views(ProcessLabScriptsList.self, in: window.contentView).first)
        list.look(rig.scripts.turn, -2)
        XCTAssertEqual((list.tableView(list.table, viewFor: nil, row: 0) as? NSTableCellView)?.textField?.accessibilityLabel(), "Script")
    }
}
