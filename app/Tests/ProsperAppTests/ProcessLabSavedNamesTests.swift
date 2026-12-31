import AppKit
@testable import ProcessMemoryCore
@testable import ProsperApp
import XCTest

/// #3454: the own names go into the saved list and come out of it, and no copy of a lost list goes without an answer.
@MainActor
final class ProcessLabSavedNamesTests: XCTestCase {
    private typealias Rig = LabSavedRig
    private static let build = "0F1E2D3C-0000-4000-8000-000000000001"

    /// Waits for a word, not for a time: the disk may be slow.
    private func until(_ what: String, line: UInt = #line, _ isSo: () async -> Bool) async {
        for _ in 0..<6_000 {
            if await isSo() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)", line: line)
    }
    private func done(_ r: Rig, line: UInt = #line) async { await until("the work ends", line: line) { r.saved.work == nil && r.own?.isSettled != false && r.own?.isActing != true } }

    private func rig(_ folder: URL? = nil, write: (@Sendable (KeptFile, URL) -> SavedListFault?)? = nil) -> Rig { Rig(folder ?? tempDir(), hasNames: true, write: write) }
    private static func entry(_ name: String, _ offset: String = "20") -> String { #"{"name":"\#(name)","place":"program+\#(offset)","build":"\#(build)"}"# }
    /// `names`: the part as it stands in the file.
    @discardableResult
    private func file(_ r: Rig, _ name: String, _ names: String, rows: String = "") throws -> URL {
        let url = r.url(name)
        try Data(#"{"format":"Process Lab list","version":1,"rows":[\#(rows)],"names":\#(names)}"#.utf8).write(to: url)
        return url
    }
    private static func row(_ name: String, _ address: String = "1000") -> String { #"{"name":"\#(name)","type":"int32","place":"\#(address)"}"# }
    private func own(_ r: Rig) throws -> ProcessLabOwnNames { try XCTUnwrap(r.own) }
    private func shown(_ r: Rig) throws -> [String] {
        let own = try own(r)
        return own.names.ids.compactMap { own.names[$0]?.name }
    }
    private func inFile(_ url: URL) throws -> [String] { try SavedListFile.read(url).frame.names.names.map(\.name) }
    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    private func open(_ r: Rig, _ url: URL) async {
        r.saved.open(url)
        await done(r)
    }
    private func rename(_ r: Rig, _ old: String, _ new: String, line: UInt = #line) async throws {
        let own = try own(r), id = try XCTUnwrap(own.names.id(of: old), line: line), why = await own.rename(id, to: new)
        XCTAssertNil(why, line: line)
    }
    /// An act on the names that has begun and does not end before `letGo`.
    private func hold(_ r: Rig, _ old: String, _ new: String) async throws -> Task<OwnNameRefusal?, Never> {
        let own = try own(r), id = try XCTUnwrap(own.names.id(of: old))
        r.said.isHeld = true
        let act = Task { await own.rename(id, to: new) }
        await until("the act is under way") { !r.said.blocks.isEmpty }
        return act
    }
    private func letGo(_ r: Rig) {
        r.said.isHeld = false
        let blocks = r.said.blocks
        r.said.blocks = []
        blocks.forEach { $0() }
    }

    // MARK: there and back

    func testNamesComeWithTheFileAndGoIntoIt() async throws {
        let r = rig(), url = try file(r, "a.prosperlab", "[\(Self.entry("gold")),\(Self.entry("door", "30"))]"), own = try own(r)
        await open(r, url)
        XCTAssertEqual(try shown(r), ["gold", "door"])
        XCTAssertFalse(r.saved.isEdited, "a list just opened is not changed")
        XCTAssertTrue(own.names.undoAct == nil, "the opening is a step of the list, not a second one here")
        XCTAssertEqual(r.kept.problem, "Opened \u{201C}a.prosperlab\u{201D}: 0 rows, 2 own names.")
        // Each act, and its undo, counts.
        let gold = try XCTUnwrap(own.names.id(of: "gold"))
        for (what, act) in [("name", { await own.rename(gold, to: "silver") }), ("note", { await own.setNote([gold], "a note") }), ("color", { await own.setColor([gold], .red) }),
                            ("delete", { await own.delete([gold]) })] as [(String, () async -> OwnNameRefusal?)] {
            let why = await act()
            XCTAssertNil(why, what)
            XCTAssertTrue(r.saved.isEdited, what)
            await own.step(back: true)
            XCTAssertFalse(r.saved.isEdited, "\(what), undone")
        }
        await own.step(back: false)
        XCTAssertTrue(r.saved.isEdited)
        r.saved.save()
        await done(r)
        XCTAssertFalse(r.saved.isEdited)
        XCTAssertEqual(try inFile(url), ["door"])
        XCTAssertTrue(r.said.questions.isEmpty)
        // Another file takes the place of all.
        await open(r, try file(r, "b.prosperlab", "[]"))
        XCTAssertEqual(try shown(r), [])
    }

    /// Saving, opening, adding and closing wait for an act on the names; the list can be used meanwhile.
    func testAllWaitForAnActOnTheNames() async throws {
        let r = rig(), url = try file(r, "a.prosperlab", "[\(Self.entry("gold"))]")
        await open(r, url)
        let before = text(url), act = try await hold(r, "gold", "silver")
        r.saved.save()
        XCTAssertEqual(r.saved.work, .names)
        XCTAssertEqual(ProcessLabSavedLine.text(.names), "Waiting for a change of your names\u{2026}")
        r.saved.save()
        r.saved.open(url)
        r.saved.add(url)
        XCTAssertFalse(r.saved.mayClose())
        XCTAssertFalse(r.saved.mayClose())
        r.kept.add([Rig.row("Meanwhile")])
        XCTAssertEqual(text(url), before)
        letGo(r)
        _ = await act.value
        await until("it closes by itself") { r.said.closed > 0 }
        await done(r)
        XCTAssertEqual(try inFile(url), ["silver"], "the whole act")
        XCTAssertEqual(try SavedListFile.read(url).lines.count, 1)
        XCTAssertEqual(r.said.questions, [])
        XCTAssertEqual(r.said.closed, 1)

        // What the act changes is asked about, though nothing was changed when the button was pressed.
        let again = try await hold(r, "silver", "gold")
        XCTAssertFalse(r.saved.isEdited)
        r.saved.open(url)
        letGo(r)
        _ = await again.value
        await until("asked") { !r.said.questions.isEmpty }
        XCTAssertEqual(r.said.questions, [.changes(.opening)])
        XCTAssertEqual(try shown(r), ["gold"])
    }

    func testAWaitCanBeCancelled() async throws {
        let r = rig(), url = try file(r, "a.prosperlab", "[\(Self.entry("gold"))]")
        await open(r, url)
        let before = text(url), act = try await hold(r, "gold", "silver")
        r.saved.save()
        r.saved.cancel()
        XCTAssertNil(r.saved.work)
        letGo(r)
        _ = await act.value
        await r.settle()
        XCTAssertEqual(text(url), before)
        XCTAssertTrue(r.saved.isEdited)
    }

    // MARK: what could not be read

    func testWhatCannotBeReadGoesBackAsItWas() async throws {
        for odd in [#"[{"odd":1},\#(Self.entry("gold"))]"#, #"{"newer":["x"]}"#] {
            let r = rig(), url = try file(r, "a.prosperlab", odd), was = try SavedListFile.read(url)
            await open(r, url)
            XCTAssertFalse(r.saved.isEdited, odd)
            r.kept.add([Rig.row("Health")])
            r.saved.save()
            await done(r)
            let now = try SavedListFile.read(url)
            XCTAssertEqual(now.lines.count, 1)
            XCTAssertTrue(now.frame.names == was.frame.names && now.frame.extra == was.frame.extra, odd)
            XCTAssertTrue(text(url).contains(odd.contains("newer") ? "newer" : "odd"))
            XCTAssertTrue(r.said.questions.isEmpty)
        }
    }

    func testASaveAsksOnceBeforeItDropsSomething() async throws {
        let r = rig(write: nil), url = try file(r, "a.prosperlab", #"[{"odd":1},\#(Self.entry("gold"))]"#), own = try own(r)
        await open(r, url)
        try await rename(r, "gold", "silver")
        let before = text(url)
        r.said.answers = [.cancel]
        r.saved.save()
        await done(r)
        XCTAssertEqual(r.said.questions, [.unread("1 name of the file could not be read.", ["Name 1: The name is missing."], isMore: false)])
        XCTAssertEqual(text(url), before, "no leaves the file alone")
        XCTAssertTrue(r.saved.isEdited && own.unreadWords != nil)
        r.said.answers = [.save]
        r.saved.save()
        await done(r)
        XCTAssertFalse(text(url).contains("odd"))
        XCTAssertEqual(try inFile(url), ["silver"])
        XCTAssertTrue(!r.saved.isEdited && own.unreadWords == nil)
        try await rename(r, "silver", "gold")
        r.saved.save()
        await done(r)
        XCTAssertEqual(r.said.questions.count, 2, "once")
        XCTAssertEqual(try inFile(url), ["gold"])
    }

    func testARefusedSaveDropsNothing() async throws {
        let r = rig { _, _ in .diskFull }, url = try file(r, "a.prosperlab", #"[{"odd":1},\#(Self.entry("gold"))]"#), own = try own(r)
        await open(r, url)
        try await rename(r, "gold", "silver")
        r.said.answers = [.save]
        r.saved.save()
        await done(r)
        XCTAssertNotNil(own.unreadWords, "the file has it still")
        XCTAssertTrue(r.saved.isEdited && text(url).contains("odd"))
    }

    // MARK: undo

    func testUndoOfAnOpenedListBringsItsNamesBackWhole() async throws {
        let r = rig(), a = try file(r, "a.prosperlab", "[\(Self.entry("gold"))]"), b = try file(r, "b.prosperlab", "[\(Self.entry("door"))]"), own = try own(r), undo = UndoManager()
        undo.groupsByEvent = false
        r.kept.undoManager = { undo }
        func step(_ url: URL) async { undo.beginUndoGrouping(); await open(r, url); undo.endUndoGrouping() }
        await step(a)
        try await rename(r, "gold", "silver")
        let mine = own.names.ids
        r.said.answers = [.dontSave]
        await step(b)
        XCTAssertEqual(try shown(r), ["door"])
        XCTAssertTrue(Set(own.names.ids).isDisjoint(with: mine), "a chosen name is never another one after it")
        undo.undo()
        await done(r)
        XCTAssertEqual(try shown(r), ["silver"])
        XCTAssertTrue(r.saved.document.url == a && r.saved.isEdited, "it was not saved")
        XCTAssertEqual(own.names.undoAct?.kind, .name)
        await own.step(back: true)
        XCTAssertEqual(try shown(r), ["gold"])
        XCTAssertFalse(r.saved.isEdited)
        undo.redo()
        await done(r)
        XCTAssertEqual(try shown(r), ["door"])
        XCTAssertTrue(own.names.undoAct == nil && own.names.redoAct == nil && !r.saved.isEdited)
        undo.undo()
        await done(r)
        XCTAssertEqual(try shown(r), ["gold"])
        XCTAssertEqual(own.names.redoAct?.kind, .name)
        // An act that was meant for the list before it does nothing to this one, and says so.
        let act = try await hold(r, "gold", "late")
        undo.redo()
        letGo(r)
        let why = await act.value
        await done(r)
        XCTAssertEqual(why, .outdated)
        XCTAssertEqual(try shown(r), ["door"])
        undo.undo()
        await done(r)
        XCTAssertEqual(try shown(r), ["gold"])
    }

    // MARK: adding

    func testAddingAsksOnceForAllNames() async throws {
        for (choice, places) in [(OwnNamesMerge.Choice.mine, ["20", "30", "50"]), (.theirs, ["21", "31", "50"])] {
            let r = rig(), own = try own(r)
            await open(r, try file(r, "a.prosperlab", "[\(Self.entry("gold")),\(Self.entry("door", "30"))]"))
            r.saved.add(try file(r, "b.prosperlab", "[\(Self.entry("gold", "21")),\(Self.entry("door", "31")),\(Self.entry("new", "50"))]", rows: Self.row("Health")))
            await done(r)
            guard case .adding(let adding)? = r.saved.sheet, let plan = adding.own else { return XCTFail("no plan") }
            XCTAssertEqual(OwnNamesWords.question(plan, locale: r.kept.locale), "2 names are already there with other places.")
            XCTAssertEqual(ProcessLabSavedWords.names(plan, locale: r.kept.locale), "1 new own name, 0 own names already there")
            XCTAssertTrue(try shown(r) == ["gold", "door"] && r.names.isEmpty, "nothing before the yes")
            r.saved.take(adding, .mine, names: choice)
            await done(r)
            XCTAssertEqual(own.names.ids.compactMap { own.names[$0] }.map { ProcessLabOwnNamesList.typed($0.place, whole: true) }, places.map { "program+\($0)" })
            XCTAssertEqual(r.names, ["Health"])
            XCTAssertTrue(r.saved.isEdited && r.said.questions.isEmpty)
            XCTAssertEqual(own.names.undoAct?.kind, .merge)
        }
    }

    func testRowsAndNamesAreAddedTogetherOrNotAtAll() async throws {
        let r = rig(), url = try file(r, "b.prosperlab", "[\(Self.entry("new")),{\"odd\":1}]", rows: Self.row("Health")), own = try own(r)
        func plan() async throws -> ProcessLabSaved.Adding? {
            r.saved.add(url)
            await done(r)
            guard case .adding(let adding)? = r.saved.sheet else { return nil }
            return adding
        }
        let first = try await plan()
        r.said.isHeld = true
        r.saved.take(try XCTUnwrap(first), .mine)
        await until("it is under way") { !r.said.blocks.isEmpty }
        XCTAssertEqual(r.saved.work, .adding("b.prosperlab"))
        r.saved.cancel()
        letGo(r)
        await done(r)
        XCTAssertTrue(try r.names.isEmpty && shown(r).isEmpty && !r.saved.isEdited)
        let second = try await plan()
        r.saved.take(try XCTUnwrap(second), .mine)
        await done(r)
        XCTAssertTrue(try r.names == ["Health"] && shown(r) == ["new"])
        guard case .sayFirst = own.forFile else { return XCTFail("the entry of the added file is told before a save") }
    }

    // MARK: the copy for a fault

    func testTheCopyHoldsTheNamesAndGivesThemBack() async throws {
        let folder = tempDir(), r = rig(folder), url = try file(r, "a.prosperlab", #"[{"odd":1},\#(Self.entry("gold"))]"#)
        await open(r, url)
        try await rename(r, "gold", "silver")
        r.said.clocks.last?.run()
        r.copy.finish()
        XCTAssertEqual(try SavedListFile.readKept(r.copy.url).frame.names.names.map(\.name), ["silver"])
        r.saved.leave()
        let next = rig(folder)
        next.said.answers = [.open]
        next.saved.offer()
        await until("it is back") { (try? shown(next)) == ["silver"] }
        await done(next)
        XCTAssertTrue(next.saved.isEdited && next.saved.document.url == nil)
        XCTAssertEqual(next.own?.unreadWords, "1 name of the file could not be read.")
        XCTAssertTrue(text(url).contains("odd") && text(url).contains("gold"), "the file was not touched")
        next.saved.leave()      // its copy is written now, not after the folder of the row is gone
    }

    private func left(_ r: Rig) async -> [String] {
        var names: [String] = []
        for one in await r.copy.left() { names.append((try? await r.copy.read(one) { $0.lines.map(\.content.name).joined(separator: "+") }.get()) ?? "?") }
        return names
    }
    private func lost(_ folder: URL, _ name: String) {
        let r = Rig(folder)
        r.kept.add([Rig.row(name)])
        r.saved.leave()
    }

    /// sec-1, W1.
    func testACopyWithoutAnAnswerIsNeverWrittenOver() async throws {
        let folder = tempDir()
        lost(folder, "Old")
        let r = Rig(folder)
        r.said.answers = [.cancel]
        r.saved.offer()
        await until("asked") { !r.said.questions.isEmpty }
        r.kept.add([Rig.row("New")])
        r.said.clocks.last?.run()
        r.copy.finish()
        let waiting = await left(r)
        XCTAssertEqual(waiting, ["Old"])
        XCTAssertEqual(try SavedListFile.readKept(r.copy.url).lines.map(\.content.name), ["New"])
        r.saved.leave()
        // The oldest first, and the next one behind it.
        let next = Rig(folder), all = await left(next)
        XCTAssertEqual(all, ["Old", "New"])
        next.said.answers = [.delete, .open]
        next.saved.offer()
        await until("the second is open") { next.names == ["New"] && next.saved.work == nil }
        await next.settle()
        XCTAssertEqual(next.said.questions, [.left, .left])
        let rest = await left(next)
        XCTAssertEqual(rest, [], "it is this window's own now")
        XCTAssertTrue(SavedListFile.kept(next.copy.url))
        next.saved.leave()
        let last = await left(Rig(folder))
        XCTAssertEqual(last, ["New"], "one, not two")
    }

    func testACopyThatCannotBeReadStaysAndIsTold() async throws {
        let folder = tempDir()
        lost(folder, "Good")
        let r = Rig(folder), bad = r.copy.url.deletingLastPathComponent().appendingPathComponent("Not Saved 2.prosperlab")
        try Data("{ broken".utf8).write(to: bad)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: bad.path)
        r.said.answers = [.open, .open]
        r.saved.offer()
        await until("the good one is open") { r.names == ["Good"] && r.saved.work == nil }
        XCTAssertTrue(r.said.words.contains { $0.hasPrefix("The list was not opened, and its copy stays. ") }, "\(r.said.words)")
        XCTAssertEqual(text(bad), "{ broken")
        r.saved.leave()
        XCTAssertEqual(text(bad), "{ broken")
    }

    /// Two that run at once never write over each other's, and each takes only its own away.
    func testTwoAtOnceKeepTheirCopiesApart() async throws {
        let folder = tempDir(), one = Rig(folder), two = Rig(folder)
        func edit(_ r: Rig, _ name: String) {
            r.kept.add([Rig.row(name, 0x1000 + UInt64(r.kept.list.count) * 8)])
            r.said.clocks.last?.run()
            r.copy.finish()
        }
        for turn in 0..<8 {
            edit(one, "a\(turn)")
            edit(two, "b\(turn)")
        }
        let ofOne = await left(two), ofTwo = await left(one)
        XCTAssertEqual(ofOne, [(0..<8).map { "a\($0)" }.joined(separator: "+")])
        XCTAssertEqual(ofTwo, [(0..<8).map { "b\($0)" }.joined(separator: "+")])
        one.said.places = [.init(url: one.url("saved"), values: .none)]
        one.saved.save()
        await until("saved") { one.saved.work == nil }
        one.copy.finish()
        let rest = await left(one), none = await left(two)
        XCTAssertTrue(rest == ofTwo && none.isEmpty)
    }

    func testOnlyAFewWaitAndNoneIsLostForANewOne() async throws {
        let folder = tempDir(), all = (0...ProcessLabSavedCopy.mostAside).map { "\($0)" }
        for name in all { lost(folder, name) }
        let r = Rig(folder)
        r.kept.add([Rig.row("one too many")])
        r.said.clocks.last?.run()
        await r.settle()
        await until("told") { r.kept.problem?.contains("too many lists that were not saved wait") == true }
        let waiting = await left(r)
        XCTAssertEqual(waiting, all)
    }

    /// #3483: the one there cannot get another name, for a reason nobody guesses at.
    func testACopyThatCannotBeKeptSaysNoWrongReason() async throws {
        let folder = tempDir(), own = folder.appendingPathComponent("own").path, files = FileManager.default
        lost(folder, "a")
        let r = Rig(folder)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: own)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: own) }
        r.kept.add([Rig.row("b")])
        r.said.clocks.last?.run()
        await r.settle()
        await until("told") { r.kept.problem != nil }
        XCTAssertEqual(r.kept.problem, "No copy of this list could be kept in case of a fault. Save the list to be sure of it.")
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: own)
        let waiting = await left(r)
        XCTAssertEqual(waiting, ["a"])
    }

    // MARK: values, and the end

    /// sec-1, W2.
    func testASaveThatLeavesValuesOutSaysSo() async throws {
        let r = rig(), url = r.url("a.prosperlab")
        let ids = r.kept.add([Rig.row("Health")])
        func read() {
            r.kept.edit { list in
                let reads = list.reads(for: ids)
                list.take(reads.pieces.map { _ in [7, 0, 0, 0] }, for: reads)
            }
        }
        read()
        r.said.places = [.init(url: url, values: .numbers)]
        r.saved.save()
        await done(r)
        XCTAssertEqual(r.kept.problem, "Saved \u{201C}a.prosperlab\u{201D}.")
        let next = rig()
        await open(next, url)
        for (r, what) in [(r, "saved with values"), (next, "opened with values")] {
            r.kept.add([Rig.row("Gold", 0x2000)])
            if r === next { r.said.answers = [.save] }          // the other one has written it meanwhile
            r.saved.save()
            await until(what) { r.saved.work == nil && !r.saved.isEdited }
            XCTAssertEqual(r.kept.problem, "Saved \u{201C}a.prosperlab\u{201D}, without the values that were in it.", what)
            XCTAssertTrue(try SavedListFile.read(url).values.isEmpty, what)
            r.saved.save()
            await done(r)
            XCTAssertEqual(r.kept.problem, "Saved \u{201C}a.prosperlab\u{201D}.", "once")
        }
    }

    /// sec-1, W3.
    func testQuittingWhileAFileIsWritten() async throws {
        let gate = DispatchSemaphore(value: 0), r = rig { file, url in
            gate.wait()
            do throws(SavedListFault) { try SavedListFile.write(file, to: url) } catch { return error }
            return nil
        }
        let url = try file(r, "a.prosperlab", "[\(Self.entry("gold"))]"), old = text(url)
        await open(r, url)
        try await rename(r, "gold", "silver")
        r.saved.save()
        await until("it is being written") { r.saved.work == .saving("a.prosperlab") }
        r.saved.leave()
        XCTAssertEqual(text(url), old, "the old one, whole")
        XCTAssertEqual(try SavedListFile.readKept(r.copy.url).frame.names.names.map(\.name), ["silver"])
        gate.signal()
        await until("the new one, whole") { (try? inFile(url)) == ["silver"] }
        await r.settle()
        XCTAssertTrue(SavedListFile.kept(r.copy.url), "nobody was there to say that it is saved")
        let folder = try FileManager.default.contentsOfDirectory(atPath: r.folder.path)
        XCTAssertEqual(Set(folder), ["a.prosperlab", "own"], "nothing half is left")
    }
}
