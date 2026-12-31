import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import SwiftUI
import XCTest

/// #3444: saving, opening and adding lists, notes, the copy for a fault and the recent files. No row shows a panel or a window.
@MainActor
final class ProcessLabSavedTests: XCTestCase {
    private typealias Rig = LabSavedRig

    /// Waits for a word, not for a time: the disk may be slow.
    private func until(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isSo: () async -> Bool) async {
        for _ in 0..<6_000 {
            if await isSo() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)", file: file, line: line)
    }
    private func done(_ r: Rig, file: StaticString = #filePath, line: UInt = #line) async {
        await until("the work ends", file: file, line: line) { r.saved.work == nil }
    }
    private func mode(_ url: URL) -> mode_t {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o777 : 0
    }
    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    // MARK: saving

    func testSaveAsksWhereOnceAndThenSavesThere() async throws {
        let r = Rig(tempDir()), url = r.url("Shop.prosperlab")
        r.saved.program = { KeptFileProgram(name: "/Applications/Sh:op", bundleID: "com.example.shop") }
        r.kept.add([Rig.row("Health")])
        XCTAssertTrue(r.saved.isEdited)
        XCTAssertEqual(r.saved.title("Process Lab"), "Process Lab")
        r.said.places = [.init(url: url, values: .none)]
        r.saved.save()
        await done(r)
        XCTAssertEqual(r.said.names, ["Sh-op.prosperlab"])
        XCTAssertFalse(r.saved.isEdited)
        XCTAssertEqual(r.saved.title("Process Lab"), "Shop.prosperlab \u{2013} Process Lab")
        XCTAssertEqual(mode(url), 0o600)
        XCTAssertEqual(r.said.recents, [url.standardizedFileURL.path])
        r.kept.add([Rig.row("Gold", 0x2000)])
        XCTAssertTrue(r.saved.isEdited)
        r.saved.save()
        await done(r)
        XCTAssertEqual(r.said.names.count, 1, "it knows where")
        XCTAssertEqual(try SavedListFile.read(url).lines.map(\.content.name), ["Health", "Gold"])
        XCTAssertTrue(r.said.questions.isEmpty)
        // Back to what is on the disk.
        r.kept.add([Rig.row("More", 0x3000)])
        r.kept.clear()
        XCTAssertTrue(r.saved.isEdited && r.names.isEmpty)
    }

    func testValuesGoInOnlyByTheirBoxes() async throws {
        let r = Rig(tempDir())
        let ids = r.kept.add([Rig.row("Health"), KeptContent(name: "Word", data: KeptData(place: .address(0x2000), kind: .bytes(try XCTUnwrap(KeptLength(2)))))])
        r.kept.edit { list in
            let reads = list.reads(for: ids)
            list.take(reads.pieces.map { piece in [UInt8](repeating: 7, count: piece.size) }, for: reads)
        }
        for (name, values, count) in [("none", KeptFileValues.none, 0), ("numbers", .numbers, 1), ("all", .all, 2)] {
            r.said.places = [.init(url: r.url(name), values: values)]
            r.saved.save(isAs: true)
            await done(r)
            XCTAssertEqual(try SavedListFile.read(r.url(name)).values.count, count, name)
            XCTAssertFalse(r.saved.isEdited, name)
        }
        // The next plain saving takes none again.
        r.saved.save()
        await done(r)
        XCTAssertEqual(try SavedListFile.read(r.url("all")).values.count, 0)
        XCTAssertFalse(text(r.url("all")).contains("hold"))
    }

    func testTheBoxesOfThePanelAreOffEachTime() {
        let row = ProcessLabSavedPanelRow()
        XCTAssertEqual(row.values, .none)
        XCTAssertFalse(row.texts.isEnabled)
        row.numbers.state = .on
        row.turned()
        XCTAssertEqual(row.values, .numbers)
        row.texts.state = .on
        XCTAssertEqual(row.values, .all)
        row.numbers.state = .off
        row.turned()
        XCTAssertTrue(row.values == .none && row.texts.state == .off)
        XCTAssertEqual(ProcessLabSavedPanelRow().values, .none)
    }

    func testAFileThatSomebodyElseChangedIsAskedAbout() async throws {
        let r = Rig(tempDir()), url = try r.file("a.prosperlab", ["Health"])
        r.saved.open(url)
        await done(r)
        r.kept.add([Rig.row("Mine", 0x2000)])
        try r.file("a.prosperlab", ["Other", "Rows"])
        r.said.answers = [.cancel]
        r.saved.save()
        await done(r)
        XCTAssertEqual(r.said.questions, [.otherFile(name: "a.prosperlab", isGone: false)])
        XCTAssertEqual(try SavedListFile.read(url).lines.map(\.content.name), ["Other", "Rows"])
        XCTAssertTrue(r.saved.isEdited)
        try FileManager.default.removeItem(at: url)
        r.said.answers = [.save]
        r.saved.save()
        await until("written after the yes") { r.saved.work == nil && !r.saved.isEdited }
        XCTAssertEqual(r.said.questions.last, .otherFile(name: "a.prosperlab", isGone: true))
        XCTAssertEqual(try SavedListFile.read(url).lines.map(\.content.name), ["Health", "Mine"])
    }

    func testARefusedSavingLosesNothing() async throws {
        let r = Rig(tempDir()) { _, _ in .diskFull }
        r.kept.add([Rig.row("Health")])
        r.said.places = [.init(url: r.url("a"), values: .none)]
        var went = false
        r.saved.save { went = true }
        await done(r)
        XCTAssertTrue(r.saved.isEdited && !went && r.names == ["Health"] && r.saved.document.url == nil)
        XCTAssertEqual(r.kept.problem, "\u{201C}a\u{201D} was not saved. There is not enough free space to save the list.")
        XCTAssertEqual(r.said.recents, [])
    }

    /// The disk takes its time: what is changed, closed or undone meanwhile.
    func testWhatHappensWhileItIsSaved() async throws {
        let gate = DispatchSemaphore(value: 0), slow: @Sendable (KeptFile, URL) -> SavedListFault? = { file, url in
            gate.wait()
            do throws(SavedListFault) { try SavedListFile.write(file, to: url) } catch { return error }
            return nil
        }
        let r = Rig(tempDir(), write: slow), url = try r.file("a.prosperlab", ["A"]), undo = UndoManager()
        undo.groupsByEvent = false
        r.kept.undoManager = { undo }
        undo.beginUndoGrouping()
        r.saved.open(url)
        await done(r)
        undo.endUndoGrouping()
        func add(_ name: String, _ at: UInt64) { undo.beginUndoGrouping(); r.kept.add([Rig.row(name, at)]); undo.endUndoGrouping() }
        add("B", 0x2000)
        r.saved.save()
        XCTAssertFalse(r.saved.mayClose(), "first it is saved")
        XCTAssertEqual(r.said.questions, [])
        add("C", 0x3000)
        gate.signal()
        await done(r)
        XCTAssertEqual(try SavedListFile.read(url).lines.map(\.content.name), ["A", "B"])
        XCTAssertEqual(r.said.questions, [.changes(.closing)], "what came later is asked about")
        XCTAssertTrue(r.said.closed == 0 && r.saved.isEdited)

        let s = Rig(tempDir(), write: slow), other = try s.file("a.prosperlab", ["A"])
        undo.removeAllActions()
        s.kept.undoManager = { undo }
        undo.beginUndoGrouping()
        s.saved.open(other)
        await done(s)
        undo.endUndoGrouping()
        undo.beginUndoGrouping(); s.kept.add([Rig.row("B", 0x2000)]); undo.endUndoGrouping()
        s.saved.save()
        undo.undo()
        undo.undo()
        gate.signal()
        await done(s)
        XCTAssertTrue(s.saved.document.url == nil && !s.saved.isEdited, "the empty list has no file")
        undo.redo()
        undo.redo()
        XCTAssertTrue(s.saved.document.url == other && !s.saved.isEdited)
        undo.undo()
        s.saved.save()
        gate.signal()
        await done(s)
        XCTAssertEqual(s.said.questions, [], "it is our own writing that changed the file")
        XCTAssertEqual(try SavedListFile.read(other).lines.count, 1)
    }

    // MARK: opening

    func testOpeningIsOneStepAndTheFileGoesWithIt() async throws {
        let r = Rig(tempDir()), a = try r.file("a.prosperlab", ["A"], notes: "of a"), b = try r.file("b.prosperlab", ["B", "C"])
        let undo = UndoManager()
        undo.groupsByEvent = false
        r.kept.undoManager = { undo }
        func step(_ body: () async -> Void) async { undo.beginUndoGrouping(); await body(); undo.endUndoGrouping() }
        await step { r.saved.open(a); await done(r) }
        await step { r.saved.open(b); await done(r) }
        XCTAssertEqual(r.names, ["B", "C"])
        XCTAssertEqual(r.kept.problem, "Opened \u{201C}b.prosperlab\u{201D}: 2 rows.")
        XCTAssertEqual(r.said.opened.map(\.isAdded), [false, false])
        undo.undo()
        XCTAssertEqual(r.names, ["A"])
        XCTAssertEqual(r.saved.document.url, a, "the next saving goes into the file of these rows")
        XCTAssertFalse(r.saved.isEdited)
        undo.redo()
        XCTAssertTrue(r.saved.document.url == b && r.names == ["B", "C"])
        undo.undo()
        undo.undo()
        XCTAssertTrue(r.saved.document.url == nil && r.names.isEmpty && !r.saved.isEdited)
        XCTAssertEqual(r.said.recents, [b, a].map { $0.standardizedFileURL.path })
    }

    func testARefusalAndACancelLeaveTheList() async throws {
        let r = Rig(tempDir()), good = try r.file("a.prosperlab", ["A"]), bad = r.url("bad.prosperlab"), gone = r.url("gone.prosperlab")
        try Data("{ \"format\": ".utf8).write(to: bad)
        r.saved.open(good)
        r.saved.cancel()
        XCTAssertNil(r.saved.work)
        r.saved.open(bad)
        await done(r)
        XCTAssertTrue(r.names.isEmpty, "the cancelled one never comes")
        XCTAssertEqual(r.kept.problem?.hasPrefix("\u{201C}bad.prosperlab\u{201D} was not opened. "), true)
        r.saved.open(good)
        await done(r)
        try FileManager.default.removeItem(at: good)
        for url in [good, gone] {
            r.saved.open(url)
            await done(r)
            XCTAssertEqual(r.kept.problem, "\u{201C}\(url.lastPathComponent)\u{201D} was not opened. The file is no longer there.")
        }
        XCTAssertEqual(r.said.recents, [], "it leaves the menu")
        XCTAssertEqual(r.names, ["A"])
    }

    func testAListOfAnotherProgramIsShownFirst() async throws {
        let r = Rig(tempDir()), url = r.url("table.xml")
        let xml = ProcessMemoryForeignListXMLTests.sample
        try Data(xml.utf8).write(to: url)
        for isTaken in [false, true] {
            r.saved.open(url)
            await done(r)
            guard case .foreign(let foreign)? = r.saved.sheet else { return XCTFail("no summary: \(r.kept.problem ?? "")") }
            XCTAssertTrue(r.names.isEmpty && foreign.lines.contains("Rows: 1"))
            if isTaken { r.saved.take(foreign) } else { r.saved.closeSheet() }
            await done(r)
        }
        XCTAssertEqual(r.names.count, 1)
        XCTAssertEqual(r.kept.list.frame.notes, "Note")
        XCTAssertNil(r.saved.document.url, "never saved over")
        XCTAssertEqual(text(url), xml)
    }

    // MARK: adding

    func testAddingShowsThePlanFirstAndIsOneStep() async throws {
        for (choice, name) in [(KeptMerge.Choice.mine, "Mine"), (.theirs, "Theirs")] {
            let r = Rig(tempDir()), undo = UndoManager(), url = try r.file("b.prosperlab", ["Theirs", "New"])
            r.kept.add([Rig.row("Mine")])
            r.kept.undoManager = { undo }
            r.saved.add(url)
            await done(r)
            guard case .adding(let adding)? = r.saved.sheet else { return XCTFail("no plan") }
            XCTAssertEqual([adding.plan.added, adding.plan.same, adding.plan.other], [1, 0, 1])
            XCTAssertEqual(r.names, ["Mine"], "nothing before the yes")
            r.saved.take(adding, choice)
            XCTAssertEqual(r.names, [name, "New"])
            XCTAssertEqual(r.said.opened.last?.isAdded, true)
            XCTAssertTrue(r.saved.document.url == nil && r.saved.isEdited)
            undo.undo()
            XCTAssertEqual(r.names, ["Mine"])
        }
    }

    /// Two that lost different things are two rows, though they have one name and color.
    func testRowsWithDifferentMarksBothStay() throws {
        func group(_ mark: String) -> KeptContent {
            var row = KeptContent(name: "Speed", data: nil)
            row.extra = KeptExtra([ForeignMark.field: .array([.text(mark)])])
            return row
        }
        var mine = KeptList(), theirs = KeptList()
        try mine.add([group("script")])
        try theirs.add([group("pointer"), group("script")])
        let plan = try mine.merged(with: KeptFile(theirs))
        XCTAssertEqual([plan.added, plan.same, plan.other], [1, 1, 0])
        try mine.merge(plan)
        XCTAssertEqual(mine.count, 2)
    }

    // MARK: asking

    func testCancelLeavesAllAndSaveGoesOn() async throws {
        let r = Rig(tempDir())
        XCTAssertTrue(r.saved.mayClose())
        r.kept.add([Rig.row("Health")])
        r.said.answers = [.cancel]
        XCTAssertFalse(r.saved.mayClose())
        XCTAssertEqual(r.said.closed, 0)
        XCTAssertTrue(r.saved.isEdited)
        // Save, but nowhere: the window stays.
        r.said.answers = [.save]
        XCTAssertFalse(r.saved.mayClose())
        XCTAssertEqual(r.said.closed, 0)
        r.said.answers = [.save]
        r.said.places = [.init(url: r.url("a"), values: .none)]
        XCTAssertFalse(r.saved.mayClose())
        await until("it closes by itself") { r.said.closed == 1 }
        XCTAssertFalse(r.saved.isEdited)
        r.kept.add([Rig.row("Gold", 0x2000)])
        r.said.answers = [.dontSave]
        XCTAssertFalse(r.saved.mayClose())
        XCTAssertEqual(r.said.closed, 2)
        XCTAssertEqual(try SavedListFile.read(r.url("a")).lines.count, 1)
    }

    func testOpeningAnotherListAsks() async throws {
        let r = Rig(tempDir()), url = try r.file("a.prosperlab", ["A"])
        r.kept.add([Rig.row("Mine", 0x2000)])
        r.said.answers = [.cancel, .dontSave]
        r.saved.open(url)
        XCTAssertNil(r.saved.work)
        XCTAssertEqual(r.names, ["Mine"])
        r.kept.onFile?(url)
        await done(r)
        XCTAssertEqual(r.names, ["A"])
        XCTAssertEqual(r.said.questions, [.changes(.opening), .changes(.opening)])
    }

    // MARK: notes

    func testNotesAreAStepOfTheListAndHaveAnUndoOfTheirOwn() throws {
        let r = Rig(tempDir()), view = NSTextView(), keeper = ProcessLabNotesText.Coordinator()
        keeper.saved = r.saved
        ProcessLabNotesText.plain(view)
        XCTAssertFalse(view.isRichText || view.isAutomaticLinkDetectionEnabled || view.isAutomaticDataDetectionEnabled || view.importsGraphics)
        XCTAssertTrue(keeper.undoManager(for: view) === keeper.undo)
        view.string = String(repeating: "a", count: KeptFrame.notesLimit - 1)
        XCTAssertTrue(keeper.textView(view, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementString: "b"))
        XCTAssertFalse(r.saved.areNotesFull)
        XCTAssertFalse(keeper.textView(view, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementString: "\u{E9}"))
        XCTAssertTrue(r.saved.areNotesFull)
        r.saved.typedNotes = { "see https://example.com" }
        r.saved.editNotes()
        XCTAssertEqual(r.said.sheets, 1)
        r.saved.closeSheet()
        XCTAssertEqual(r.kept.list.frame.notes, "")
        r.saved.editNotes()
        XCTAssertTrue(keeper.textView(view, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(r.kept.list.frame.notes, "see https://example.com")
        XCTAssertTrue(r.saved.isEdited && r.saved.sheet == nil)
    }

    // MARK: the copy for a fault

    func testTheCopyComesAfterAChangeAndWithoutValues() async throws {
        let r = Rig(tempDir())
        r.saved.changed()
        r.saved.isVisible = false
        r.saved.isVisible = true
        r.copy.finish()
        XCTAssertTrue(r.said.clocks.isEmpty && !SavedListFile.kept(r.copy.url), "nothing changed")
        let ids = r.kept.add([Rig.row("Health")])
        r.kept.rename(Set(ids), to: "Life")
        r.kept.edit { list in
            let reads = list.reads(for: ids)
            list.take(reads.pieces.map { _ in [7, 0, 0, 0] }, for: reads)
        }
        XCTAssertEqual(r.said.clocks.map(\.seconds), [30], "one clock for both")
        r.said.clocks.last?.run()
        r.copy.finish()
        let file = try SavedListFile.readKept(r.copy.url)
        XCTAssertEqual(file.lines.map(\.content.name), ["Life"])
        XCTAssertTrue(file.values.isEmpty)
        XCTAssertEqual(mode(r.copy.url), 0o600)
        XCTAssertEqual(mode(r.copy.url.deletingLastPathComponent()), 0o700)
        // Out of sight there is no clock: what is not kept yet is kept at once.
        r.kept.rename(Set(ids), to: "Gold")
        XCTAssertEqual(r.said.clocks.count, 2)
        r.saved.isVisible = false
        r.copy.finish()
        XCTAssertEqual(try SavedListFile.readKept(r.copy.url).lines.map(\.content.name), ["Gold"])
        r.said.places = [.init(url: r.url("a"), values: .none)]
        r.saved.save()
        await done(r)
        r.copy.finish()
        XCTAssertFalse(SavedListFile.kept(r.copy.url), "a saved list has none")
    }

    /// Values that a caller took along stay behind too.
    func testTheCopyNeverHoldsAValueAndFollowsNoLink() throws {
        let r = Rig(tempDir()), ids = r.kept.add([Rig.row("Health")]), other = r.url("other")
        r.kept.edit { list in
            let reads = list.reads(for: ids)
            list.take(reads.pieces.map { _ in [7, 0, 0, 0] }, for: reads)
        }
        let file = KeptFile(r.kept.list, values: .all)
        XCTAssertEqual(file.values.count, 1)
        try Data("other".utf8).write(to: other)
        try FileManager.default.createDirectory(at: r.copy.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: r.copy.url, withDestinationURL: other)
        XCTAssertFalse(SavedListFile.kept(r.copy.url))
        XCTAssertThrowsError(try SavedListFile.readKept(r.copy.url))
        try SavedListFile.keep(file, as: r.copy.url)
        XCTAssertEqual(text(other), "other")
        XCTAssertTrue(try SavedListFile.readKept(r.copy.url).values.isEmpty)
        // A link in place of the folder: nothing is written behind it.
        let link = r.url("link"), behind = r.url("behind")
        try FileManager.default.createDirectory(at: behind, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: behind)
        XCTAssertThrowsError(try SavedListFile.keep(file, as: link.appendingPathComponent("x")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: behind.path), [])
    }

    func testAListThatWasNotSavedIsOfferedOnce() async throws {
        let folder = tempDir(), first = Rig(folder)
        first.kept.add([Rig.row("Health")])
        first.saved.leave()         // as when Prosper quits
        XCTAssertTrue(SavedListFile.kept(first.copy.url))
        let second = Rig(folder)
        second.said.answers = [.open]
        second.saved.offer()
        second.saved.offer()
        await until("it is back") { second.names == ["Health"] && second.saved.work == nil }
        second.saved.offer()
        await second.settle()
        XCTAssertEqual(second.said.questions, [.left])
        XCTAssertTrue(second.saved.isEdited && second.saved.document.url == nil)
        XCTAssertTrue(SavedListFile.kept(first.copy.url), "until it is saved or thrown away")
        second.said.answers = [.dontSave]
        XCTAssertFalse(second.saved.mayClose())
        second.saved.leave()
        XCTAssertFalse(SavedListFile.kept(first.copy.url))
        let third = Rig(folder)
        third.saved.offer()
        await third.settle()
        XCTAssertEqual(third.said.questions, [])
    }

    func testDeleteTakesTheCopyAwayAndNoAnswerLeavesIt() async throws {
        let folder = tempDir(), first = Rig(folder)
        first.kept.add([Rig.row("Health")])
        first.saved.leave()
        for (answer, stays) in [(ProcessLabSavedQuestion.Answer.cancel, true), (.delete, false)] {
            let r = Rig(folder)
            r.said.answers = [answer]
            r.saved.offer()
            r.saved.offer()
            await until("asked") { !r.said.questions.isEmpty }
            await r.settle()
            r.saved.offer()
            await r.settle()
            XCTAssertEqual(r.said.questions, [.left], "once")
            r.saved.leave()
            XCTAssertEqual(SavedListFile.kept(r.copy.url), stays)
            XCTAssertTrue(r.names.isEmpty)
        }
    }

    // MARK: recent files, the menu and the keys

    func testRecentFiles() async throws {
        let r = Rig(tempDir(), recents: (0..<25).map { "/Users/example/\($0).prosperlab" })
        XCTAssertEqual(r.saved.recents.count, 20)
        let url = try r.file("a.prosperlab", ["A"])
        r.saved.run(.recent(url.path))
        await done(r)
        XCTAssertEqual(r.said.recents.count, 20)
        XCTAssertEqual(r.said.recents.first, url.standardizedFileURL.path)
        r.saved.run(.forgetRecents)
        XCTAssertTrue(r.said.recents.isEmpty && r.saved.menu.recents.isEmpty)
        XCTAssertEqual(ProcessLabSaved.titles(["/a/one/x.prosperlab", "/a/two/x.prosperlab", "/a/y.prosperlab"]).map(\.title),
                       ["x.prosperlab \u{2013} one", "x.prosperlab \u{2013} two", "y.prosperlab"])
    }

    func testTheKeys() throws {
        let r = Rig(tempDir())
        func press(_ text: String, _ held: NSEvent.ModifierFlags) throws -> Bool {
            r.saved.key(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 1)))
        }
        XCTAssertTrue(try press("s", .command))
        XCTAssertEqual(r.said.names, ["List.prosperlab"])
        XCTAssertTrue(try press("S", [.command, .shift]))
        XCTAssertEqual(r.said.names.count, 2)
        XCTAssertTrue(try press("o", .command))
        XCTAssertFalse(try press("s", [.command, .option]))
        XCTAssertFalse(try press("s", []))
        XCTAssertFalse(try press("x", .command))
    }

    func testNamesOfFilesAreCleaned() {
        XCTAssertEqual(ProcessLabSaved.fileName("../a/b"), "-a-b.prosperlab")
        XCTAssertEqual(ProcessLabSaved.fileName(" "), "List.prosperlab")
        XCTAssertFalse(ProcessLabSaved.name(URL(fileURLWithPath: "/a/x\u{202E}y")).unicodeScalars.contains("\u{202E}"))
        XCTAssertLessThanOrEqual(ProcessLabSaved.name(URL(fileURLWithPath: "/a/" + String(repeating: "x", count: 250))).count, 200)
    }

    /// The own names of a window go into the file, and without one those of the file stay.
    func testOwnNamesGoAlong() async throws {
        let r = Rig(tempDir()), url = r.url("a.prosperlab"), copy = r.url("b.prosperlab")
        try Data("{\"format\":\"Process Lab list\",\"version\":1,\"rows\":[],\"names\":[{\"odd\":1}]}".utf8).write(to: url)
        r.saved.open(url)
        await done(r)
        r.said.places = [.init(url: copy, values: .none), .init(url: copy, values: .none)]
        r.saved.save(isAs: true)
        await done(r)
        XCTAssertTrue(text(copy).contains("odd"))
        r.saved.namesToSave = { OwnNamesPart() }
        r.saved.changed()
        XCTAssertTrue(r.saved.isEdited)
        r.saved.save(isAs: true)
        await done(r)
        XCTAssertFalse(text(copy).contains("odd"))
    }
}

extension LabSavedRig {
    /// All that was asked of the copy's queue and of the main thread is done.
    func settle() async {
        for _ in 0..<4 {
            copy.finish()
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
    }
}
