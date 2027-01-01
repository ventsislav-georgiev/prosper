import AppKit
@testable import LuaRuntime
@testable import ProsperApp
import XCTest

/// #3574: the keys of a question, signs that cannot be seen, names and the sentences of the window for scripts.
@MainActor
final class ProcessLabScriptsMendsTests: XCTestCase {
    private func rig(_ name: String = #function) -> ScriptsRig {
        let rig = ScriptsRig(tempDir(name).appendingPathComponent("Scripts"))
        addTeardownBlock { @MainActor in rig.scripts.close() }
        return rig
    }

    // MARK: the sheet of a question

    private final class Clock { var now = 100.0, pressed: Double?, isSeen = false }
    private static let enter = #selector(NSResponder.insertNewline(_:))

    func testReturnInTheFieldCountsOneSecondAfterTheSheetIsSeen() {
        let clock = Clock(), keys = ProcessLabScriptFieldKeys(nil, isSeen: { clock.isSeen }, now: { clock.now }, pressed: { clock.pressed })
        let field = NSTextField(string: "usual"), view = NSTextView()
        func isHeld(_ act: Selector = ProcessLabScriptsMendsTests.enter) -> Bool { keys.control(field, textView: view, doCommandBy: act) }
        keys.look()
        clock.now = 200
        XCTAssertTrue(isHeld(), "nobody has seen it")
        clock.isSeen = true
        keys.look()
        clock.now = 200.9
        keys.look()
        for act in [Self.enter, #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:))] { XCTAssertTrue(isHeld(act), "\(act)") }
        for act in [#selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.moveLeft(_:))] { XCTAssertFalse(isHeld(act), "\(act)") }
        XCTAssertEqual(field.stringValue, "usual", "the field stays as it is")
        clock.now = 201
        XCTAssertFalse(isHeld(), "from when it was seen first")
        (clock.now, clock.pressed) = (300, 200.5)
        XCTAssertTrue(isHeld(), "pressed in that second, and read later")
        clock.pressed = 201.5
        XCTAssertFalse(isHeld())
        XCTAssertEqual(ProcessLabScriptFieldKeys.wait, 1)
    }

    /// #3592: a Return that is held down since before the sheet came is past the second too.
    func testAKeyThatIsHeldDownDoesNotAnswerInTheField() {
        var isRepeat = true
        let keys = ProcessLabScriptFieldKeys(nil, isSeen: { true }, now: { 100 }, pressed: { 105 }, repeats: { isRepeat })
        keys.look()
        func isHeld() -> Bool { keys.control(NSTextField(), textView: NSTextView(), doCommandBy: Self.enter) }
        XCTAssertTrue(isHeld())
        isRepeat = false
        XCTAssertFalse(isHeld(), "pressed afresh")
    }

    /// #3592
    func testTheQuestionToChangeValuesHearsNoHeldKeyAndNoYesInItsFirstSecond() throws {
        let clock = Clock(), all = ["take", "leave", "stop"].map { NSButton(title: $0, target: nil, action: nil) }
        guard let take = all.first, let stop = all.last, all.count == 3 else { return XCTFail("three") }
        var isRepeat = false, codes: [NSApplication.ModalResponse] = [], later: [(Double, @MainActor () -> Void)] = []
        let keys = ProcessLabScriptFieldKeys(nil, isSeen: { clock.isSeen }, now: { clock.now }, pressed: { clock.pressed }, repeats: { isRepeat })
        let gate = ProcessLabScriptGate(keys, [(take, .alertFirstButtonReturn), (all[1], .alertSecondButtonReturn), (stop, .alertThirdButtonReturn)], late: take, later: { later.append(($0, $1)) }) { codes.append($0) }
        func press(_ button: NSButton) { _ = button.sendAction(button.action, to: button.target) }
        keys.look()
        XCTAssertFalse(take.isEnabled)
        XCTAssertTrue(later.isEmpty, "nobody has seen it")
        (clock.isSeen, clock.now) = (true, 200)
        keys.look()
        XCTAssertEqual(later.map(\.0), [1])
        clock.now = 200.9
        press(take)
        XCTAssertEqual(codes, [], "in the first second")
        later.first?.1()
        XCTAssertTrue(take.isEnabled)
        clock.now = 201
        isRepeat = true
        for button in all { press(button) }
        XCTAssertEqual(codes, [], "a key that is held down")
        isRepeat = false
        for button in all { press(button) }
        XCTAssertEqual(codes, [.alertFirstButtonReturn, .alertSecondButtonReturn, .alertThirdButtonReturn], "pressed afresh")
        gate.end()
        press(all[1])
        XCTAssertEqual(codes.count, 3)
    }

    /// It tells by itself: the second does not begin with the first Return.
    func testTheSecondBeginsWhenMacOSSaysTheSheetIsSeen() {
        let clock = Clock(), sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 50), styleMask: .titled, backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        let keys = ProcessLabScriptFieldKeys(sheet, isSeen: { clock.isSeen }, now: { clock.now }, pressed: { nil })
        defer { keys.end() }
        clock.isSeen = true
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: sheet)
        clock.now = 101
        XCTAssertFalse(keys.control(NSTextField(), textView: NSTextView(), doCommandBy: Self.enter))
    }

    /// Plain buttons in a window that is never shown, in both orders: the keys go to the first one that takes them.
    func testCommandPeriodInTheSheetIsStopScriptAndEscapeIsNo() throws {
        final class Pressed: NSObject { var names: [String] = []; @objc func press(_ button: NSButton) { names.append(button.title) } }
        for hasField in [true, false] {
            for isTurned in [true, false] {
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: .titled, backing: .buffered, defer: true), pressed = Pressed()
                window.isReleasedWhenClosed = false
                let all = ["take", "leave", "stop"].map { NSButton(title: $0, target: pressed, action: #selector(Pressed.press)) }
                guard let take = all.first, let stop = all.last, all.count == 3 else { return XCTFail("three") }
                ProcessLabScriptSheet.keys(take, all[1], stop, hasField: hasField)
                for button in isTurned ? all.reversed() : all { window.contentView?.addSubview(button) }
                for (letter, code, flags) in [(".", 47, NSEvent.ModifierFlags.command), ("\u{1B}", 53, []), (".", 47, []), ("\r", 36, [])] as [(String, UInt16, NSEvent.ModifierFlags)] {
                    _ = window.contentView?.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                                                                     characters: letter, charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code)))
                }
                XCTAssertEqual(pressed.names, ["stop", "leave"] + (hasField ? ["take"] : []), "turned \(isTurned)")
            }
        }
    }

    // MARK: signs that cannot be seen

    private func find(_ text: String) -> [Int]? { ProcessLabScriptsUnseen.find(Array(text.utf16)).map { [$0.line, $0.more] } }

    func testWhichSignsCannotBeSeen() {
        for plain in ["", "print(1)\n\tx = 'caf\u{E9}' -- \u{4E16}\r\n\r", "-- \u{2764}\u{FE0F} \u{1F469}\u{200D}\u{1F4BB} 1\u{FE0F}\u{20E3} \u{1F469}\u{1F3FD}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F468} \u{1F1E7}\u{1F1EC}",
                      "-- \u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}", "e\u{301}"] { XCTAssertNil(find(plain), plain.debugDescription) }
        for sign in ["\u{202E}", "\u{2066}", "\u{200B}", "\u{200D}", "\u{FE0F}", "\u{3164}", "\u{A0}", "\u{0}", "\u{7F}", "\u{FEFF}", "\u{E0067}", "\u{2028}", "\u{85}"] {
            XCTAssertEqual(find("a\r\nb\rx\(sign)y"), [2, 0], sign.debugDescription)
        }
        XCTAssertEqual(find("1\u{FE0F}"), [0, 0], "a number is no emoji")
        XCTAssertEqual(find("\u{1F469}\u{200D}x"), [0, 0], "nothing to join")
        XCTAssertEqual(find("\u{1F3F4}\u{E0067}\u{E0062}"), [0, 0], "no flag")
        XCTAssertEqual(ProcessLabScriptsUnseen.find([97, 0xD800, 97]), ProcessLabScriptsUnseen(line: 0, more: 0), "half a sign")
        XCTAssertEqual(find("\u{200B}\u{200B}\n\n\u{200B}a\u{200B}\n\u{2028}\u{200B}"), [0, 3])
        XCTAssertEqual([0, 1, 4].map { ProcessLabScriptsUnseen(line: 11, more: $0).words },
                       ["Line 12 has signs that cannot be seen.", "Line 12 has signs that cannot be seen. So has 1 more line.", "Line 12 has signs that cannot be seen. So have 4 more lines."])
    }

    /// The line of the note is the editor's, whatever breaks it.
    func testTheLineIsTheOneOfTheEditor() {
        for end in ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}", "\u{85}"] {
            let text = ProcessLabScriptsText(calls: [])
            text.put("-- \(end)--\(end)\(end)x\u{200B}")
            let found = ProcessLabScriptsUnseen.find(text.signs), isBreakUnseen = end.unicodeScalars.contains { $0.value > 13 }
            XCTAssertEqual(found.map { $0.line + $0.more }, isBreakUnseen ? 3 : text.line(at: text.storage.length - 1), end.debugDescription)
            XCTAssertEqual(text.lineCount, 4)
        }
    }

    func testTheNoteComesWhenTypingRestsAndAPressGoesToTheLine() async throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session)
        var gone: [Int] = []
        rig.scripts.goTo = { gone.append($0) }
        rig.scripts.add()
        let item = try rig.chosen
        try rig.type("print(1)\nwait(1000) -- \u{202E}x")
        XCTAssertNil(item.unseen, "not at each letter")
        rig.pass()
        XCTAssertEqual(item.unseen, ProcessLabScriptsUnseen(line: 1, more: 0))
        rig.scripts.goToUnseen()
        try rig.type("\n")
        rig.scripts.goToUnseen()
        XCTAssertEqual(gone, [1, 2], "as the text is now")
        rig.scripts.run()
        XCTAssertTrue(item.state.isActive, "Run stays possible")
        try rig.type("", instead: item.text.storage.length)
        rig.pass()
        XCTAssertNil(item.unseen)

        // One that was not made here has it when it is opened.
        try rig.put("\u{200B}", "other")
        (rig.scripts.isInFront, rig.scripts.isInFront) = (false, true)
        rig.scripts.choose(rig.scripts.items.first { $0.name == "other" })
        XCTAssertEqual(try rig.chosen.unseen?.line, 0)
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func testALargeTextIsLookedAtBesideTheMainThread() async throws {
        let rig = rig(), line = "local value = 12 -- a note of it\n", count = (1 << 20) / line.utf8.count - 1
        rig.scripts.add()
        let item = try rig.chosen
        try rig.type(String(repeating: line, count: count) + "\u{200B}")
        rig.pass()
        XCTAssertNil(item.unseen, "this thread did not wait for it")
        await until("the look") { item.unseen != nil }
        XCTAssertEqual(item.unseen?.line, count)
        // What is typed meanwhile makes the answer one of another text.
        try rig.type("", at: item.text.storage.length - 1, instead: 1)
        rig.pass()
        try rig.type("\u{200B}")
        rig.pass()
        await until("the look at the last text") { item.unseen?.line == 0 }
        await rig.settle()
        XCTAssertEqual(item.unseen, ProcessLabScriptsUnseen(line: 0, more: 0))
    }

    // MARK: names

    func testOneThatCouldNotBeReadIsRenamedWithItsFile() throws {
        let url = tempDir().appendingPathComponent("Scripts"), bytes = Data([0x66, 0xFF, 0x66])
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try bytes.write(to: url.appendingPathComponent("b.lua"))
        let rig = ScriptsRig(url)
        addTeardownBlock { @MainActor in rig.scripts.close() }
        XCTAssertFalse(try rig.chosen.isRead)
        rig.scripts.rename("gold")
        (rig.scripts.isVisible, rig.scripts.isInFront) = (true, true)
        XCTAssertEqual(rig.names, ["gold"], "once")
        XCTAssertEqual(try rig.folder.names(), ["gold"])
        XCTAssertEqual(try Data(contentsOf: url.appendingPathComponent("gold.lua")), bytes)
        XCTAssertNil(rig.scripts.problem)
    }

    /// Such a volume answers EEXIST where both stand, as it does for any other name; here a seam says it.
    func testAnotherCaseOfTheNameNeverGoesOverAFile() throws {
        final class Moves: @unchecked Sendable { var flags: [UInt32] = [] }     // the main thread's
        let url = tempDir().appendingPathComponent("Scripts"), moves = Moves()
        var folder = ProcessLabScriptsFolder(url: url)
        try ScriptsRig(url).put("one", "a")
        try folder.rename("a", to: "A")
        XCTAssertEqual(try folder.names(), ["A"], "the volume of this Mac takes them for one")
        folder.move = { _, _, _, flags in
            moves.flags.append(flags)
            errno = EEXIST
            return -1
        }
        let scripts = ProcessLabScripts(folder: folder, copyText: { _ in })
        scripts.rename("a")
        XCTAssertEqual(moves.flags, [UInt32(RENAME_EXCL)])
        XCTAssertEqual(scripts.problem, "It was not renamed. There is a script with this name already.")
        XCTAssertEqual(scripts.items.map(\.name), ["A"])
        scripts.close()
    }

    // MARK: sentences

    func testTheSentenceAboutClosingGoesWithItsReason() throws {
        for way in ["Try Again", "Keep Mine", "typed"] {
            let rig = rig("testTheSentence" + way)
            rig.scripts.add()
            try rig.type("a")
            if way == "Keep Mine" { try rig.put("two", "Script") } else { rig.disk.free = 0 }
            XCTAssertFalse(rig.scripts.mayClose())
            XCTAssertTrue(rig.scripts.problem?.contains("Close once more") == true, way)
            if way == "typed" {
                try rig.type("b")
                XCTAssertNil(rig.scripts.problem, "one more press would not close")
                XCTAssertFalse(rig.scripts.mayClose())
                XCTAssertTrue(rig.scripts.mayClose())
                continue
            }
            rig.disk.free = .max
            if way == "Keep Mine" { rig.scripts.keepMine() } else { rig.scripts.tryAgain() }
            XCTAssertEqual(rig.file("Script"), "a", way)
            XCTAssertNil(rig.scripts.problem, way)
            rig.disk.free = 0
            try rig.type("c")
            XCTAssertFalse(rig.scripts.mayClose(), "it is said again")
        }
    }

    /// Two are not saved, and the press that closes saves one of them.
    func testTheSecondPressClosesAlsoWhenItSavesAnother() throws {
        let rig = rig()
        rig.scripts.add()
        rig.scripts.add()
        try rig.type("a")
        let long = try rig.chosen
        rig.scripts.choose(rig.scripts.items.first { $0 !== long })
        rig.disk.free = 0
        try rig.type("b")
        try rig.put("other", long.name)
        long.text.storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "c")
        XCTAssertFalse(rig.scripts.mayClose())
        rig.disk.free = .max
        XCTAssertTrue(rig.scripts.mayClose())
        XCTAssertEqual(rig.file(long.name), "other", "the person did not choose")
    }

    func testTheStateNamesTheLineOfTheMark() async throws {
        let rig = rig()
        rig.scripts.add()
        try await rig.run("local a = 1\nnope()")
        let item = try rig.chosen
        XCTAssertEqual(item.words, "Ended with an error in line 2")
        try rig.type("-- zero\n")
        let turn = rig.scripts.turn
        try rig.type("-- one\n")
        XCTAssertEqual(item.words, "Ended with an error in line 4")
        XCTAssertGreaterThan(rig.scripts.turn, turn, "it is drawn again")
        try rig.type("x", at: item.text.range(ofLine: 3).location + 1)
        XCTAssertEqual(item.words, "Ended with an error", "that line is another one now")
    }
}
