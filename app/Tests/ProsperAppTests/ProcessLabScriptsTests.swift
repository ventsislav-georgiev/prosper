import AppKit
@testable import LuaRuntime
import ProsperCore
@testable import ProsperApp
import XCTest

/// #3546: the scripts of the person: their files, their text, their runs and what is shown of them.
@MainActor
final class ProcessLabScriptsTests: XCTestCase {
    private typealias Folder = ProcessLabScriptsFolder
    private func rig(_ name: String = #function, kept: ProcessLabScriptsKept = .init(), holds: Bool = true, calls: [ProcessLabScriptCall] = ProcessLabScriptCall.basic) -> ScriptsRig {
        let rig = ScriptsRig(tempDir(name).appendingPathComponent("Scripts"), kept: kept, holds: holds, calls: calls)
        addTeardownBlock { @MainActor in rig.scripts.close() }
        return rig
    }
    private func fault(_ body: () throws -> Void) -> ProcessLabScriptsFault? {
        do { try body() } catch { return error as? ProcessLabScriptsFault }
        return nil
    }
    private func mode(_ url: URL) throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) }

    // MARK: the files

    func testANameIsOneFileInTheFolder() {
        for (typed, name) in [("..", "Script"), ("", "Script"), ("  ", "Script"), ("/", "-"), ("../../x", "-..-x"), ("a/b:c\\d", "a-b-c-d"), (".hidden", "hidden"), ("a\nb\u{0}c", "a b c"),
                              ("e\u{202E}vil", "evil"), ("\u{1F469}\u{200D}\u{1F4BB} work", "\u{1F469}\u{200D}\u{1F4BB} work")] {
            XCTAssertEqual(Folder.name(typed), name, typed.debugDescription)
        }
        for long in [String(repeating: "x", count: 300), String(repeating: "\u{1F469}\u{200D}\u{1F4BB}", count: 100), "e" + String(repeating: "\u{301}", count: 400)] {
            XCTAssertLessThanOrEqual((Folder.free(long, among: [Folder.name(long)]) + Folder.ending).utf8.count, 255)
            XCTAssertFalse(Folder.name(long).isEmpty)
        }
        XCTAssertEqual(Folder.free("Gold", among: ["gold", "GOLD 2"]), "Gold 3", "the disk takes them for one")
        XCTAssertEqual(Folder.free("Caf\u{E9}", among: ["Cafe\u{301}"]), "Caf\u{E9} 2")
    }

    func testEachKindOfNameIsSavedAndReadAgain() throws {
        let rig = rig()
        for name in ["..", "a/b", String(repeating: "x", count: 300), "\u{1F469}\u{200D}\u{1F4BB}", "gold", "GOLD"] {
            rig.scripts.add()
            rig.scripts.rename(name)
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: rig.folder.url.path)
        XCTAssertEqual(files.count, 6, "GOLD was not renamed over gold")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rig.folder.url.deletingLastPathComponent().path), ["Scripts"], "nothing left the folder")
        XCTAssertEqual(rig.scripts.problem, "It was not renamed. There is a script with this name already.")
        XCTAssertEqual(Set(try rig.folder.names()), Set(rig.names))
    }

    func testASaveIsWholeOrNotAtAll() throws {
        let rig = rig()
        rig.scripts.add()
        try rig.type("print(1)")
        XCTAssertTrue(rig.scripts.saveAll())
        XCTAssertEqual(rig.file("Script"), "print(1)")
        XCTAssertEqual(try mode(rig.folder.url), 0o700)
        XCTAssertEqual(try mode(rig.folder.url.appendingPathComponent("Script.lua")), 0o600)
        rig.disk.free = 5
        try rig.type("-- a longer one\n")
        rig.pass()
        XCTAssertEqual(rig.file("Script"), "print(1)", "the one before")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rig.folder.url.path), ["Script.lua"])
        XCTAssertEqual(try rig.chosen.text.string, "-- a longer one\nprint(1)", "the text stays")
        guard case .disk? = try rig.chosen.problem else { return XCTFail("it is said") }
        rig.disk.free = .max
        rig.scripts.tryAgain()
        XCTAssertEqual(rig.file("Script"), "-- a longer one\nprint(1)")
        XCTAssertNil(try rig.chosen.problem)
    }

    func testAFolderOthersCanReadIsClosed() throws {
        let rig = rig()
        try rig.put("x = 1", "one")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.folder.url.path)
        XCTAssertEqual(try rig.folder.names(), ["one"])
        XCTAssertEqual(try mode(rig.folder.url), 0o700)
    }

    func testALinkIsNotFollowed() throws {
        let dir = tempDir(), other = dir.appendingPathComponent("other"), link = dir.appendingPathComponent("Scripts")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: other.appendingPathComponent("a.lua"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        let rig = ScriptsRig(link)
        XCTAssertEqual(rig.names, [])
        XCTAssertTrue(rig.scripts.problem?.contains("is a link") == true)
        rig.scripts.add()
        XCTAssertEqual(try rig.chosen.problem, .isLink)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), ["a.lua"])

        let good = self.rig("good")
        try good.put("x", "real")
        try FileManager.default.createSymbolicLink(at: good.folder.url.appendingPathComponent("b.lua"), withDestinationURL: other.appendingPathComponent("a.lua"))
        XCTAssertEqual(try good.folder.names(), ["real"])
        XCTAssertNotNil(fault { _ = try good.folder.read("b") })
    }

    func testWhatIsTooLongOrNoTextIsASentenceAndStaysAsItIs() throws {
        let url = tempDir().appendingPathComponent("Scripts"), most = ProcessLabScriptLimits().text
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(repeating: 32, count: most + 1).write(to: url.appendingPathComponent("a.lua"))
        try Data([0x66, 0xFF, 0x66]).write(to: url.appendingPathComponent("b.lua"))
        try Data(repeating: 32, count: most).write(to: url.appendingPathComponent("c.lua"))
        let rig = ScriptsRig(url)
        XCTAssertEqual(try rig.chosen.problem, .tooLong)
        XCTAssertFalse(try rig.chosen.isRead)
        rig.scripts.run()
        rig.scripts.duplicate()
        rig.scripts.delete()
        XCTAssertEqual(rig.names, ["a", "b", "c"], "nothing of it is here, so it is not deleted")
        rig.scripts.choose(rig.scripts.items.dropFirst().first)
        XCTAssertEqual(try rig.chosen.problem, .notText)
        rig.scripts.choose(rig.scripts.items.last)
        XCTAssertEqual(try rig.chosen.text.storage.length, most)
        try rig.type("x")
        XCTAssertFalse(rig.scripts.saveAll())
        XCTAssertEqual(try rig.chosen.problem, .tooLong)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathComponent("c.lua")).count, most, "never cut")
        XCTAssertEqual(try Data(contentsOf: url.appendingPathComponent("a.lua")).count, most + 1)
        XCTAssertEqual(try Data(contentsOf: url.appendingPathComponent("b.lua")), Data([0x66, 0xFF, 0x66]))
    }

    func testItIsSavedAMomentAfterTheLastLetter() throws {
        let rig = rig()
        rig.scripts.add()
        try rig.type("a")
        try rig.type("b")
        XCTAssertEqual(rig.hands.pauses.count, 2)
        XCTAssertEqual(rig.hands.pauses.filter { !$0.isOff() }.count, 1, "the last one alone")
        XCTAssertEqual(rig.hands.pauses.last?.seconds, ProcessLabScripts.pause)
        XCTAssertEqual(rig.file("Script"), "")
        rig.pass()
        XCTAssertEqual(rig.file("Script"), "ba")
        try rig.type("c")
        rig.scripts.close()
        XCTAssertEqual(rig.file("Script"), "cba", "with the window")
    }

    func testAScriptThatCannotBeSavedHoldsTheWindowOnce() throws {
        let rig = rig()
        rig.scripts.add()
        XCTAssertTrue(rig.scripts.mayClose())
        rig.disk.free = 0
        try rig.type("a")
        XCTAssertFalse(rig.scripts.mayClose())
        XCTAssertTrue(rig.scripts.problem?.contains("not saved") == true)
        try rig.type("b")
        XCTAssertFalse(rig.scripts.mayClose(), "typed since then")
        XCTAssertTrue(rig.scripts.mayClose())
    }

    // MARK: another program

    func testChangedOutsideThePersonChooses() throws {
        let rig = rig()
        try rig.put("one", "a")
        rig.scripts.isVisible = true
        rig.scripts.isInFront = true
        func again() { rig.scripts.isInFront = false; rig.scripts.isInFront = true }
        XCTAssertEqual(rig.names, ["a"], "one that came later is found")
        rig.scripts.choose(rig.scripts.items.first)
        XCTAssertEqual(try rig.chosen.text.string, "one")
        try rig.put("one", "a")
        again()
        XCTAssertNil(try rig.chosen.problem, "the same text")
        try rig.put("two", "a")
        try rig.type("my ")
        rig.pass()
        XCTAssertEqual(try rig.chosen.outside, false)
        XCTAssertEqual(rig.file("a"), "two", "nothing goes over it before the person chose")
        rig.scripts.keepMine()
        XCTAssertEqual(rig.file("a"), "my one")
        XCTAssertNil(try rig.chosen.outside)

        try rig.put("three", "a")
        again()
        XCTAssertEqual(try rig.chosen.outside, false)
        XCTAssertEqual(try rig.chosen.text.string, "my one")
        rig.scripts.takeOutside()
        XCTAssertEqual(try rig.chosen.text.string, "three")
        XCTAssertFalse(try rig.chosen.text.undo.canUndo)

        try FileManager.default.removeItem(at: rig.folder.url.appendingPathComponent("a.lua"))
        again()
        XCTAssertEqual(try rig.chosen.outside, true)
        rig.scripts.keepMine()
        XCTAssertEqual(rig.file("a"), "three")
        try FileManager.default.removeItem(at: rig.folder.url.appendingPathComponent("a.lua"))
        again()
        rig.scripts.takeOutside()
        XCTAssertEqual(rig.names, [])
    }

    // MARK: the list

    func testNewRenameDuplicateDeleteAndBack() async throws {
        let rig = rig()
        rig.scripts.add()
        try rig.type("print(1)")
        rig.scripts.duplicate()
        XCTAssertEqual(rig.names, ["Script", "Script copy"])
        XCTAssertEqual(rig.file("Script copy"), "print(1)")
        rig.scripts.rename("gold")
        XCTAssertEqual(rig.names, ["gold", "Script"])
        XCTAssertNil(rig.file("Script copy"))
        rig.scripts.rename("Gold")
        XCTAssertEqual(try rig.folder.names(), ["Gold", "Script"], "another case of its own name")
        rig.scripts.rename("script")
        XCTAssertEqual(rig.names, ["Gold", "Script"])
        XCTAssertEqual(rig.hands.kept.last?.chosen, "Gold")
        try rig.type("wait(1000)\n")
        let item = try rig.chosen
        rig.scripts.run()
        rig.scripts.delete()
        XCTAssertFalse(item.runner.mayAct, "its run ends")
        XCTAssertEqual(rig.names, ["Script"])
        XCTAssertNil(rig.file("Gold"))
        XCTAssertTrue(rig.scripts.undo.canUndo)
        rig.scripts.undoDelete()
        XCTAssertEqual(rig.names, ["Gold", "Script"])
        XCTAssertEqual(rig.file("Gold"), "wait(1000)\nprint(1)")
        XCTAssertTrue(rig.scripts.chosen === item)
        XCTAssertTrue(rig.scripts.deleted.isEmpty)
    }

    func testADeletedScriptTypedInJustBeforeStaysAway() throws {
        for way in ["delete", "undo", "gone outside"] {
            let rig = rig("testADeletedScript" + way)
            rig.scripts.add()
            rig.scripts.add()
            rig.scripts.rename("gold")
            XCTAssertEqual(rig.file("gold"), "", way)
            try rig.type("print(1)")        // the pause is not over
            if way == "gone outside" {
                try FileManager.default.removeItem(at: rig.folder.url.appendingPathComponent("gold.lua"))
                (rig.scripts.isVisible, rig.scripts.isInFront) = (true, true)
                XCTAssertEqual(try rig.chosen.outside, true)
                rig.scripts.takeOutside()
            } else { rig.scripts.delete() }
            XCTAssertNil(rig.file("gold"), way)
            XCTAssertEqual(rig.names, ["Script"], way)
            if way == "undo" {
                rig.scripts.undoDelete()
                XCTAssertEqual(rig.file("gold"), "print(1)")
            }
            rig.pass()
            rig.scripts.close()
            XCTAssertEqual(rig.file("gold"), way == "undo" ? "print(1)" : nil, way)
            let next = ScriptsRig(rig.folder.url)
            XCTAssertEqual(next.names, way == "undo" ? ["gold", "Script"] : ["Script"], way)
            next.scripts.close()
        }
    }

    func testTheChosenOneIsKeptByItsNameAndNothingElse() throws {
        let url = tempDir().appendingPathComponent("Scripts")
        var kept = ProcessLabScriptsKept()
        kept.chosen = "b"
        for name in ["a", "b"] { try ScriptsRig(url).put("secret \(name)", name) }
        let rig = ScriptsRig(url, kept: kept)
        XCTAssertEqual(try rig.chosen.name, "b")
        rig.scripts.toggleHelp()
        rig.scripts.size(by: 100)
        rig.scripts.set(share: .nan)
        rig.scripts.set(share: 7)
        let last = try XCTUnwrap(rig.hands.kept.last)
        XCTAssertEqual(Set(last.stored.keys), ["share", "size", "help", "chosen"])
        XCTAssertFalse("\(last.stored)".contains("secret"))
        XCTAssertEqual([last.share, last.size], [0.85, 28])
        XCTAssertEqual(ProcessLabScriptsKept(last.stored), last)
        XCTAssertEqual(ProcessLabScriptsKept(["share": Double.nan, "size": -5.0, "help": "x", "chosen": 7]).share, 0.65)
        rig.scripts.size(by: nil)
        XCTAssertEqual(rig.scripts.kept.size, 12)
        try rig.type("-- ")
        for form in ["\(try rig.chosen)", String(reflecting: try rig.chosen)] { XCTAssertFalse(form.contains("secret")) }
        var dumped = ""
        dump(try rig.chosen, to: &dumped)
        XCTAssertFalse(dumped.contains("secret"))
        rig.scripts.close()
    }

    // MARK: a run

    func testARunKeepsTheTextItBeganWith() async throws {
        let rig = rig()
        rig.scripts.add()
        try await rig.run("print(\"old\")\nwait(1000)")
        let item = try rig.chosen
        XCTAssertEqual(ProcessLabScripts.words(item.state), "Waiting")
        XCTAssertEqual(Array(item.runner.output.lines), ["old"])
        XCTAssertFalse(item.isOfTextBefore)
        XCTAssertEqual(rig.file("Script"), "print(\"old\")\nwait(1000)", "saved as it runs")
        try rig.type("print(\"new\")\n")
        XCTAssertTrue(item.isOfTextBefore)
        rig.scripts.run()
        XCTAssertEqual(rig.hands.times.count, 1, "no second run")
        rig.scripts.stop()
        XCTAssertEqual(ProcessLabScripts.words(item.state), "Stopping\u{2026}")
        await until("the stop") { !item.state.isActive }
        XCTAssertEqual(item.state, .stopped)
        XCTAssertEqual(Array(item.runner.output.lines), ["old"])
        XCTAssertFalse(item.isOfTextBefore)
    }

    func testEachHasItsOwnRunAndOneOutOfSightHasADot() async throws {
        let rig = rig()
        rig.scripts.isVisible = true
        rig.scripts.isInFront = true
        rig.scripts.add()
        try await rig.run("print(1)\nwait(1000)")
        let first = try rig.chosen
        XCTAssertFalse(first.hasNews, "it is looked at")
        rig.scripts.add()
        XCTAssertEqual(first.state, .waiting, "another one is chosen, and it goes on")
        try await rig.run("print(2)\nwait(1000)")
        let second = try rig.chosen
        XCTAssertEqual(Array(second.runner.output.lines), ["2"])
        XCTAssertEqual(ProcessLabScriptsList.sign(first).words, "Waiting")
        first.runner.stop()
        await until("the dot") { first.hasNews }
        XCTAssertFalse(second.hasNews)
        XCTAssertEqual(ProcessLabScriptsList.sign(first).words, "new output")
        rig.scripts.choose(first)
        XCTAssertFalse(first.hasNews)
        rig.scripts.isInFront = false
        second.runner.stop()
        try await rig.run("print(3)\nwait(1000)")
        XCTAssertTrue(first.hasNews, "the window is not in front")
        rig.scripts.isInFront = true
        XCTAssertFalse(first.hasNews)
    }

    func testWhatEndsTheRuns() async throws {
        for way in ["close", "program", "tooMany"] {
            let rig = rig("testWhatEndsTheRuns" + way)
            rig.scripts.follow(isOpen: true)
            var items: [ProcessLabScriptsItem] = []
            for _ in 0..<2 {
                rig.scripts.add()
                try await rig.run("wait(1000)")
                items.append(try rig.chosen)
            }
            switch way {
            case "close": rig.scripts.close()
            case "program":
                rig.scripts.follow(isOpen: true)
                XCTAssertTrue(items.allSatisfy(\.runner.mayAct))
                rig.scripts.follow(isOpen: false)
            default:
                for _ in 0..<7 {
                    rig.scripts.add()
                    try rig.type("wait(1000)")
                    rig.scripts.run()
                }
                XCTAssertEqual(try rig.chosen.whyNot, ProcessLabScriptLines.tooMany)
                rig.scripts.close()
            }
            XCTAssertFalse(items.contains { $0.runner.mayAct }, way)
            await until("the ends") { !items.contains { $0.state.isActive } }
            XCTAssertEqual(items.map(\.state), way == "program" ? [.programEnded, .programEnded] : [.stopped, .stopped])
        }
    }

    func testNothingRunsByItself() async throws {
        let url = tempDir().appendingPathComponent("Scripts")
        try ScriptsRig(url).put("print(1)", "main")
        let rig = ScriptsRig(url), lab = LabSessionRig(), (held, _) = try rig.window(lab.session)
        await lab.open()
        try rig.type("print(2)\n")
        rig.scripts.insert("print(3)")
        rig.scripts.duplicate()
        rig.scripts.undoDelete()
        rig.pass()
        await rig.settle()
        XCTAssertEqual(rig.hands.times.count, 0)
        XCTAssertTrue(rig.scripts.items.allSatisfy { $0.state == .off })
        held.close()

        // One place starts a script, two things call it: the button and its key. Nothing outside the lab knows any of it.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var starts: [String] = [], runs: [String] = [], outside: Set<String> = []
        for file in (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? [] where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8), name = file.lastPathComponent
            if name.hasPrefix("ProcessLabScript") {
                starts += Array(repeating: name, count: text.components(separatedBy: "runner.start(").count - 1)
                runs += Array(repeating: name, count: text.components(separatedBy: "scripts?.run()").count + text.components(separatedBy: "scripts.run()").count - 2)
            } else if text.contains("ProcessLabScript") || text.contains("showScripts") { outside.insert(name) }
        }
        XCTAssertEqual(starts, ["ProcessLabScripts.swift"])
        XCTAssertEqual(runs.sorted(), ["ProcessLabScriptsView.swift", "ProcessLabScriptsWindow.swift"])
        // The byte view only says the sentences a script hears too (#3545). #3592: the hand writes for one that runs, and the changes have its line: neither starts one. #3611: the session searches for one that runs.
        XCTAssertEqual(outside, ["AppDelegate.swift", "ProcessLabBytes.swift", "ProcessLabChanges.swift", "ProcessLabChangesList.swift", "ProcessLabHand.swift", "ProcessLabModel.swift", "ProcessLabOwnNamesGoTo.swift", "ProcessLabSession.swift", "ProcessLabView.swift", "ProcessLabWindow.swift"])
    }

    // MARK: an error

    func testTheMarkIsOnTheLineOfTheErrorAndGoesWithIt() async throws {
        let rig = rig()
        rig.scripts.add()
        try await rig.run("local a = 1\nnope()\nlocal b")
        let item = try rig.chosen, text = item.text
        XCTAssertEqual(text.marked, 1)
        XCTAssertEqual(item.faultLine, "Line 2: There is no function named \"nope\".")
        XCTAssertEqual(ProcessLabScripts.words(item.state), "Ended with an error in line 2")
        var gone: [Int] = []
        rig.scripts.goTo = { gone.append($0) }
        rig.scripts.goToFault()
        XCTAssertEqual(gone, [1])
        var told = 0
        (rig.scripts.isVisible, rig.scripts.onOutput) = (true, { told += 1 })
        try rig.type("-- one\n-- two\n")
        XCTAssertEqual(text.marked, 3, "it moves with its line")
        XCTAssertEqual([item.faultLine, item.words], ["Line 4: There is no function named \"nope\".", "Ended with an error in line 4"], "#3592: all say the same line")
        XCTAssertEqual(told, 1, "the red line is drawn anew")
        try rig.type("x", at: 2)
        try rig.type(" ", at: text.storage.length)
        try rig.type("\n", at: text.range(ofLine: 3).location - 1)
        XCTAssertEqual(text.marked, 4)
        try rig.type("", at: 0, instead: text.range(ofLine: 1).location)
        XCTAssertEqual(text.marked, 3, "a whole line in front went")
        try rig.type("x", at: text.range(ofLine: 3).location + 1)
        XCTAssertNil(text.marked)
        rig.scripts.goToFault()
        XCTAssertEqual(gone, [1])

        // Typed before the error came: its line is one of the text before.
        try rig.type("nope()", instead: text.storage.length)
        rig.scripts.run()
        try rig.type("\n")
        await until("the error") { item.fault != nil }
        await rig.settle()
        XCTAssertNil(text.marked)
        try await rig.run("if")
        XCTAssertEqual(text.marked, 0)
        XCTAssertTrue(item.faultLine?.hasPrefix("Line 1: This cannot be read") == true)
    }

    // MARK: sec-1: text of the script and of the program

    private static let bad = "a\u{202E}b\u{1B}[31m\u{200B}\u{3164}c", good = "ab [31mc"

    func testALineIsCleanedWhenItIsShown() async throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session)
        rig.scripts.add()
        try await rig.run("print(\"\(Self.bad)\")")
        XCTAssertEqual(rig.scripts.chosen?.runner.output.lines.first, Self.bad, "as it came")
        XCTAssertEqual(try cells(window), [Self.good])
        XCTAssertEqual(ProcessLabScripts.shown(String(repeating: "x", count: 9_000)).count, ProcessLabScriptOutput.longestLine)
    }

    func testALineIsCleanedWhenItIsCopied() async throws {
        let rig = rig()
        rig.scripts.add()
        try await rig.run("print(\"\(Self.bad)\")\nprint(2)")
        XCTAssertEqual(rig.hands.copied, [], "only on a press")
        rig.scripts.copyOutput()
        rig.scripts.copyOutput([0])
        rig.scripts.copyOutput([7])
        XCTAssertEqual(rig.hands.copied, [Self.good + "\n2", Self.good])
    }

    func testTheOutputKeepsItsColumnsAndASentenceDoesNot() async throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session)
        rig.scripts.add()
        try await rig.run("print(\"  a   b\\tc\\t\\td\")\nprint(\"12345678\\te\u{301}\\tf\")\nerror(\"x     y\\tz\")")
        let lines = ["  a   b c               d", "12345678        e\u{301}       f", "Line 3: x y z"]
        XCTAssertEqual(try cells(window), lines)
        rig.scripts.copyOutput()
        XCTAssertEqual(rig.hands.copied, [lines.joined(separator: "\n")])
        XCTAssertEqual(ProcessLabScripts.shown(String(repeating: "\t", count: 4_096)).count, ProcessLabScriptOutput.longestLine, "cut after the tabs")
    }

    func testACopyIsPassedOverByClipboardHistories() {
        ProcessLabScripts.put("7")
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "7")
        XCTAssertTrue(Pasteboard.general.types?.contains(NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)) == true)
    }

    func testTheSentenceOfAnErrorIsCleanedWhenItIsShown() async throws {
        let rig = rig(), (_, window) = try rig.window(LabSessionRig().session)
        rig.scripts.add()
        try await rig.run("error(\"\(Self.bad)\")")
        XCTAssertTrue(rig.scripts.chosen?.fault?.sentence.contains("\u{202E}") == true, "as it came")
        XCTAssertEqual(try cells(window), ["Line 1: " + Self.good])
        XCTAssertEqual(ProcessLabScripts.words(try rig.chosen.state), "Ended with an error in line 1", "the state has no word of it")
    }

    func testTheSentenceOfAnErrorIsCleanedWhenItIsCopied() async throws {
        let rig = rig()
        rig.scripts.add()
        try await rig.run("error(\"\(Self.bad)\")")
        rig.scripts.copyOutput()
        XCTAssertEqual(rig.hands.copied, ["Line 1: " + Self.good])
    }

    /// The rows of the output that stand on the screen, in order, with what VoiceOver and the tooltip say.
    private func cells(_ window: NSWindow) throws -> [String] {
        window.contentView?.layoutSubtreeIfNeeded()
        let pane = try XCTUnwrap(ScriptsRig.views(ProcessLabScriptsOutputPane.self, in: window.contentView).first)
        return (0..<pane.numberOfRows(in: pane.table)).compactMap { row in
            guard let cell = pane.tableView(pane.table, viewFor: nil, row: row) as? NSTextField else { return nil }
            for other in [cell.accessibilityLabel(), cell.toolTip] { XCTAssertFalse(other?.unicodeScalars.contains("\u{202E}") == true) }
            return cell.stringValue
        }
    }

    // MARK: the help

    func testTheHelpIsTheListOfCallsAndAnExampleIsOneStep() throws {
        let more = ProcessLabScriptCall(name: "glow", help: "glow(n) shines.", example: "glow(1)\nglow(2)", work: .host { _, _ in .values(0) })
        let rig = rig(calls: ProcessLabScriptCall.basic + [more]), (_, window) = try rig.window(LabSessionRig().session)
        XCTAssertEqual(rig.scripts.helpCalls.map(\.name), rig.scripts.calls.map(\.name))
        rig.scripts.help = "SHINES glow"
        XCTAssertEqual(rig.scripts.helpCalls.map(\.name), ["glow"])
        rig.scripts.help = "nothing like it"
        XCTAssertTrue(rig.scripts.helpCalls.isEmpty)
        rig.scripts.insert(more.example)        // no script yet
        rig.scripts.add()
        let pane = try XCTUnwrap(ScriptsRig.views(ProcessLabScriptsPane.self, in: window.contentView).first), text = try rig.chosen.text
        pane.view.insertText("ab", replacementRange: NSRange(location: 0, length: 0))
        pane.view.setSelectedRange(NSRange(location: 1, length: 0))
        // The next event: until then AppKit puts all into one step, and it is AppKit that ends the step.
        let end = Date(timeIntervalSinceNow: 30)
        while text.undo.groupingLevel > 0, Date() < end { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        XCTAssertEqual(text.undo.groupingLevel, 0)
        rig.scripts.insert(more.example)
        XCTAssertEqual(text.string, "aglow(1)\nglow(2)b")
        XCTAssertEqual(text.spans(ofLine: 1).first?.kind, .call, "its colour is from the same list")
        text.undo.undo()
        XCTAssertEqual(text.string, "ab")
        text.undo.redo()
        XCTAssertEqual(text.string, "aglow(1)\nglow(2)b")
    }
}
