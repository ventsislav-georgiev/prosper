import AppKit
import Carbon.HIToolbox
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3167: a list as a file. The panel is a seam everywhere, no window is ordered in, and files are written only to a folder of the row.
@MainActor
final class ProcessListSaveTests: XCTestCase {
    /// The panel of a row: it is answered by hand.
    @MainActor private final class Desk {
        let saver = ProcessListSaver()
        var asked: [ProcessListSaver.Question] = [], answers: [(ProcessListSaver.Answer?) -> Void] = [], ended = 0, kind = ProcessListKind.text, spoken: [String] = []
        init() {
            saver.panel = { [unowned self] _, question, answer in
                asked.append(question)
                answers.append(answer)
                return { [weak self] in self?.ended += 1 }
            }
            (saver.kept, saver.keep) = ({ [unowned self] in kind }, { [unowned self] in kind = $0 })
            saver.now = { Date(timeIntervalSince1970: 1_798_482_660) }
            saver.announce = { [unowned self] in spoken.append($0) }
        }
        func answer(_ file: URL?, _ kind: ProcessListKind = .text, onlyChosen: Bool = false) {
            answers.last?(file.map { .init(file: $0, kind: kind, onlyChosen: onlyChosen) })
        }
        /// What a file would hold, in place of a panel and a file.
        static func lines(_ shot: ProcessListShot, _ kind: ProcessListKind = .text, onlyChosen: Bool = false) -> [String] {
            String(decoding: ProcessListFile.bytes(shot.table(onlyChosen), kind), as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
        }
    }

    private func plain(_ name: String = "threads", _ rows: [PlainListRow]? = nil, options: [PlainListOption] = []) -> PlainList {
        let columns = [PlainListColumn(id: "a", title: "Name", hint: "", width: 80), PlainListColumn(id: "b", title: "Size", hint: "", width: 80, isRight: true),
                       PlainListColumn(id: "c", title: "More", hint: "", width: 80, isUsual: false)]
        let list = PlainList(name: name, columns: columns, options: options)
        list.show(rows ?? [("x", 3), ("y", 1), ("z", 2)].map { name, size in
            PlainListRow(id: name, cells: [PlainListCell(name), PlainListCell("\(size) KB", Double(size)), PlainListCell("more \(name)")], spoken: name)
        })
        return list
    }
    private func window(_ view: NSView? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        if let view { window.contentView = view }
        return window
    }
    private func press(_ letter: String, _ window: NSWindow, again: Bool = false) throws -> Bool {
        window.performKeyEquivalent(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                                         characters: letter, charactersIgnoringModifiers: letter, isARepeat: again, keyCode: UInt16(kVK_ANSI_S))))
    }
    private func text(_ file: URL) -> String? { try? String(contentsOf: file, encoding: .utf8) }
    private func mode(_ file: URL) -> Int? { (try? FileManager.default.attributesOfItem(atPath: file.path))?[.posixPermissions] as? Int }
    private func names(_ dir: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? ["cannot be read"]).sorted() }

    // MARK: the text

    func testNothingRunsInASpreadsheet() {
        for (cell, field) in [("=1+1", "'=1+1"), (" =1", "' =1"), ("\u{A0}=1", "'\u{A0}=1"), ("-cmd", "'-cmd"), ("@a", "'@a"), ("+a", "'+a"), ("-", "'-"), ("=1", "'=1"), ("@1", "'@1"), ("-3 KB", "-3 KB"), ("-1.5 MB/s", "-1.5 MB/s"), ("-2%", "-2%"), ("-3 A1", "'-3 A1"), ("-3 cmd()", "'-3 cmd()"), ("-3 |a", "'-3 |a"), ("-3 abcdefg", "'-3 abcdefg"), ("-1-2", "'-1-2"), ("-3.", "'-3."),
                              ("\ta", "'\ta"), ("\ra", "\"'\ra\""), ("\n=1", "\"'\n'=1\""), ("\u{202E}=1+1", "'=1+1"), ("=\u{301}1", "'=\u{301}1"), ("=a,b", "\"'=a,b\""),
                              ("a;=1", "a;'=1"), ("a; -3 KB", "a;' -3 KB"), ("a;-3", "a;'-3"), ("a;-x", "a;'-x"), ("a; =1;b;@c", "a;' =1;b;'@c"), ("a\t=1", "a\t'=1"), ("a\n=1", "\"a\n'=1\""), ("a;", "a;"),
                              ("a;\"=1", "\"a;'\"\"=1\""), ("a; \"\" =1", "\"a;' \"\"\"\" =1\""), ("a;\"b=1", "\"a;\"\"b=1\""),
                              ("-3", "-3"), ("+0.5", "+0.5"), (" -3", " -3"), ("-1,234.5", "\"-1,234.5\""), ("a=1", "a=1"), ("3-1", "3-1"), ("\u{2013}", "\u{2013}"), ("", "")] {
            XCTAssertEqual(ProcessListFile.field(cell), field, String(reflecting: cell))
        }
        let table = ProcessListTable(titles: ["A", "B"], tree: nil, rows: [.init(cells: ["-3", "-3"]), .init(cells: [" -3 KB", "5+B2;"])])
        XCTAssertEqual(ProcessListFile.csv(table), "A,B\r\n'-3,-3\r\n' -3 KB,5+B2;\r\n", "the first of a line: the next cell would go on with it")
    }

    func testCSVIsAsRFC4180() {
        let table = ProcessListTable(titles: ["Name", "=Size"], tree: 0, rows: [
            .init(cells: ["a \"b\", c", ""], depth: 2), .init(cells: ["one\r\ntwo\nthree", "\u{1F600}\u{202E}x\u{7}"]), .init(cells: ["", ""]),
        ])
        XCTAssertEqual(ProcessListFile.csv(table).unicodeScalars.map { $0 }, "Name,'=Size\r\n\"a \"\"b\"\", c\",\r\n\"one\r\ntwo\nthree\",\u{1F600} x\r\n,\r\n".unicodeScalars.map { $0 }, "no spaces for the tree")
        XCTAssertEqual(Array(ProcessListFile.bytes(table, .csv).prefix(4)), [0xEF, 0xBB, 0xBF, 0x4E])
    }

    func testTheTextHasOneLineForARowAndSpacesForTheTree() {
        let table = ProcessListTable(titles: ["Na\tme", "Size"], tree: 1, rows: [.init(cells: ["=a\tb\r\nc", "p\u{200F}q"], depth: 2), .init(cells: ["", "\u{1F600}"])])
        XCTAssertEqual(ProcessListFile.text(table), "Na me\tSize\n=a b c\t    p q\n\t\u{1F600}\n")
        XCTAssertEqual(ProcessListFile.bytes(table, .text).first, UInt8(ascii: "N"), "no mark")
    }

    func testTheSuggestedNameFitsAFile() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Sofia")), time = Date(timeIntervalSince1970: 1_798_482_660)
        XCTAssertEqual(ProcessListFile.name("threads", "node", time, zone), "Threads node 2026-12-28 20.31")
        XCTAssertEqual(ProcessListFile.name("Processes", nil, time, zone), "Processes 2026-12-28 20.31")
        XCTAssertEqual(ProcessListFile.name("open files", "a/b:c\n\u{202E}d", time, zone), "Open files a-b-c d 2026-12-28 20.31")
        XCTAssertLessThan(ProcessListFile.name("threads", String(repeating: "\u{1F600}", count: 400), time, zone).utf8.count, 200)
        XCTAssertEqual(ProcessListKind.csv.named("Threads 2026-12-28 20.31"), "Threads 2026-12-28 20.31.csv", "31 is no ending")
        XCTAssertEqual(ProcessListKind.text.named("Threads 20.31.CSV"), "Threads 20.31.txt")
        XCTAssertEqual(ProcessListKind.csv.named("a.csv"), "a.csv")
    }

    // MARK: the file

    func testANewFileIsForThePersonAloneAndAnOldOneKeepsItsMode() throws {
        let dir = tempDir(), new = dir.appendingPathComponent("new.txt"), old = dir.appendingPathComponent("old.txt"), link = dir.appendingPathComponent("link.txt")
        XCTAssertNil(ProcessListFile.write(Data("a".utf8), to: new))
        XCTAssertEqual(mode(new), 0o600)
        try Data("before".utf8).write(to: old)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: old.path)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
        XCTAssertNil(ProcessListFile.write(Data("b".utf8), to: link))
        XCTAssertEqual(text(old), "b")
        XCTAssertEqual(mode(old), 0o644)
        XCTAssertNil(ProcessListFile.write(Data(), to: old))
        XCTAssertEqual(text(old), "")
        XCTAssertEqual(names(dir), ["link.txt", "new.txt", "old.txt"], "nothing else is left")
    }

    func testAFailureLeavesTheOldFileAndNothingBesideIt() throws {
        let dir = tempDir(), old = dir.appendingPathComponent("old.txt")
        try Data("before".utf8).write(to: old)
        XCTAssertEqual(ProcessListFile.write(Data(repeating: 65, count: 10), to: old, put: { file, bytes, count in
            if count == 10 { return Darwin.write(file, bytes, 4) }
            errno = ENOSPC
            return -1
        }), "No space left on device")
        XCTAssertEqual(text(old), "before")
        XCTAssertEqual(ProcessListFile.write(Data("x".utf8), to: dir), "Is a directory")
        XCTAssertEqual(names(dir), ["old.txt"])
        let shut = dir.appendingPathComponent("shut")
        try FileManager.default.createDirectory(at: shut, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        XCTAssertEqual(ProcessListFile.write(Data("x".utf8), to: shut.appendingPathComponent("a.txt")), "Permission denied")
        XCTAssertEqual(names(shut), [])
    }

    // MARK: a list

    func testAListIsWrittenAsItIsShown() {
        let list = plain(options: [PlainListOption(id: "hide", title: "", hint: "")])
        XCTAssertEqual(Desk.lines(list.shot()), ["Name\tSize", "x\t3 KB", "y\t1 KB", "z\t2 KB"])
        list.toggle("c")
        list.move(to: ["c", "b", "a"])
        list.click("b")
        XCTAssertEqual(Desk.lines(list.shot()), ["More\tSize\tName", "more x\t3 KB\tx", "more z\t2 KB\tz", "more y\t1 KB\ty"])
        list.selection = ["y", "x"]
        XCTAssertEqual(list.shot().chosen, 2)
        XCTAssertEqual(Desk.lines(list.shot(), .csv, onlyChosen: true), ["\u{FEFF}More,Size,Name", "more x,3 KB,x", "more y,1 KB,y"])
        list.filter = "x"
        XCTAssertEqual(list.shot().chosen, 1, "a chosen row that the filter hides is not in sight")
        XCTAssertEqual(Desk.lines(list.shot()), ["More\tSize\tName", "more x\t3 KB\tx"])
        var hidden = PlainListRow(id: "h", cells: [PlainListCell("h")], spoken: ""), cut = PlainListCell("lo\u{2026}")
        hidden.option = "hide"
        cut.whole = "long"
        let other = plain("files", [hidden, PlainListRow(id: "i", cells: [cut, PlainListCell(unknown: "why")], spoken: "")], options: [PlainListOption(id: "hide", title: "", hint: "", isUsual: true)])
        XCTAssertEqual(Desk.lines(other.shot()), ["Name\tSize", "long\t\u{2013}"])
    }

    func testAHiddenValueStaysHiddenAndThePanelSaysWhatTheFileHolds() {
        let list = PlainList(name: "environment", columns: ProcessEnvironmentColumn.all(hasGroups: false), usual: ProcessEnvironmentColumn.usual)
        let reader = ProcessEnvironmentReader(id: fakeProcess(1).id, read: { _ in .not(.refused) }, login: nil, list: list, live: ProcessDetailLive())
        list.show(ProcessEnvironmentRows(ProcessEnvironmentReading([ProcessVariable("example_token", "made-up-1"), ProcessVariable("PATH", "/usr/bin")]), login: nil, [.hideSecrets]).rows)
        for kind in ProcessListKind.allCases {
            let all = Desk.lines(list.shot(), kind).joined()
            XCTAssertTrue(all.contains("Hidden") && all.contains("/usr/bin") && !all.contains("made-up"), all)
        }
        XCTAssertEqual(list.shot().warning, "This file will hold the values of the variables, which can contain passwords.")
        list.toggle("value")
        XCTAssertTrue(list.shot().warning == nil && !Desk.lines(list.shot()).joined().contains("/usr/bin"))
        withExtendedLifetime(reader) {}

        let services = ProcessServicesLive().list
        XCTAssertTrue(services.shot().warning == nil, "the column with the arguments is not shown")
        services.toggle(ServiceColumn.command.rawValue)
        XCTAssertEqual(services.shot().warning, "This file will hold the arguments of the programs, which can contain passwords.")
    }

    func testTheFileIsWhatWasSeenWhenSaveWasChosen() async {
        let desk = Desk(), list = plain(), dir = tempDir(), window = window(), file = dir.appendingPathComponent("a.csv")
        list.saver = desk.saver
        list.program = "node"
        list.selection = ["x", "z"]
        list.save(in: window)
        XCTAssertEqual(desk.asked.map(\.chosen), [2])
        XCTAssertTrue(desk.asked.last?.name.hasPrefix("Threads node 2026-12-2") == true)
        list.save(in: window)
        XCTAssertEqual(desk.asked.count, 1, "one panel at a time")
        list.selection = []
        list.filter = "nothing"
        list.show([])
        desk.answer(file, .csv, onlyChosen: true)
        await eventually("written") { desk.saver.writing == 0 && !desk.spoken.isEmpty }
        XCTAssertEqual(try? Data(contentsOf: file), Data("\u{FEFF}Name,Size\r\nx,3 KB\r\nz,2 KB\r\n".utf8))
        XCTAssertEqual(desk.spoken, ["Saved a.csv"])
        XCTAssertEqual(mode(file), 0o600)
        XCTAssertEqual(desk.kind, .csv, "the next panel begins with it")
        desk.answer(dir.appendingPathComponent("twice.csv"))
        XCTAssertFalse(desk.saver.isAsking)
        XCTAssertEqual(desk.saver.writing, 0, "an answer counts once")
        list.save(in: window)
        XCTAssertEqual(desk.asked.count, 1, "there is no row")
        list.filter = ""
        list.show([PlainListRow(id: "n", cells: [PlainListCell("n")], spoken: "")])
        list.save(in: window)
        XCTAssertEqual(desk.asked.last?.kind, .csv)
        desk.answer(nil, .text)
        XCTAssertFalse(desk.saver.isAsking)
        XCTAssertEqual(desk.kind, .csv, "called off, nothing is kept")
        XCTAssertEqual(names(dir), ["a.csv"])
    }

    func testThePanelGoesWithItsWindow() {
        let desk = Desk(), list = plain(), dir = tempDir(), one = window(), other = window()
        list.saver = desk.saver
        list.save(in: one)
        list.save(in: other)
        XCTAssertEqual(desk.asked.count, 2, "each window has its own")
        one.close()
        XCTAssertEqual(desk.ended, 1)
        desk.answers.first?(ProcessListSaver.Answer(file: dir.appendingPathComponent("late.txt"), kind: .text, onlyChosen: false))
        XCTAssertEqual(desk.saver.writing, 0)
        XCTAssertTrue(desk.saver.isAsking, "the other one stays")
        desk.answer(nil)
        other.close()
        XCTAssertEqual(desk.ended, 1, "it was answered")
        XCTAssertEqual(names(dir), [])
        list.save(in: nil)
        XCTAssertEqual(desk.asked.count, 2)
    }

    func testAnErrorIsSaidInTheWindowWithoutThePath() async {
        let desk = Desk(), list = plain(), window = window(), dir = tempDir()
        list.saver = desk.saver
        list.save(in: window)
        desk.answer(dir.appendingPathComponent("gone/a.txt"))
        await eventually("said") { list.notSaved != nil }
        XCTAssertEqual(list.notSaved, "\u{201C}a.txt\u{201D} was not saved: No such file or directory.")
        XCTAssertEqual(desk.spoken, [list.notSaved ?? ""])
        list.save(in: window)
        XCTAssertTrue(list.notSaved == nil, "a new try begins")
        desk.answer(nil)
    }

    func testTheListHasTheKeyOnlyWhileItHasTheKeys() throws {
        let desk = Desk(), list = plain(), controller = PlainListController(list), note = ProcessNoteTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        list.saver = desk.saver
        var left = 0
        note.onLeave = { left += 1 }
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 300)), window = window(view)
        controller.scroll.frame = view.bounds
        view.addSubview(controller.scroll)
        view.addSubview(note)
        controller.update()
        XCTAssertTrue(window.makeFirstResponder(note))
        XCTAssertTrue(try press("s", window))
        XCTAssertTrue(left == 1 && desk.asked.isEmpty, "the comment is kept, as before")
        XCTAssertTrue(window.makeFirstResponder(controller.table))
        left = 0
        XCTAssertTrue(try press("s", window, again: true))
        XCTAssertTrue(desk.asked.isEmpty, "a held key")
        XCTAssertTrue(try press("s", window))
        XCTAssertTrue(desk.asked.count == 1 && left == 0)
        desk.answer(nil)

        let item = try XCTUnwrap(controller.menu(row: 0, column: 0).items.last as? ProcessMenuItem)
        XCTAssertTrue(item.title == "Save\u{2026}" && item.isEnabled && item.keyEquivalent == "s")
        item.press()
        XCTAssertEqual(desk.asked.count, 2)
        desk.answer(nil)
        list.filter = "nothing"
        controller.update()
        let grey = controller.menu(row: -1, column: 0).items.last
        XCTAssertTrue(grey?.isEnabled == false && grey?.toolTip == "Save: the list has no row")
        window.close()
    }

    func testAQuestionInTheWindowComesFirst() {
        let desk = Desk(), list = plain(), controller = PlainListController(list)
        list.saver = desk.saver
        let window = ProcessDetailNSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scroll
        var isAsking = true
        window.isAsking = { isAsking }
        controller.table.onSave?()
        XCTAssertTrue(desk.asked.isEmpty)
        isAsking = false
        controller.table.onSave?()
        XCTAssertEqual(desk.asked.count, 1)
        desk.answer(nil)
        window.close()
    }

    // MARK: the main window

    private func stage(_ rows: [ProcessRow], _ columns: [ProcessColumn] = [.name, .pid, .memory]) async throws -> (window: NSWindow, model: ProcessInspectorModel, desk: Desk) {
        let feed = ProcessFeed(rows), w = ProcessInspectorWindow(), desk = Desk()
        w.present = { _ in }
        w.rememberFrame = { $0.setContentSize(NSSize(width: 980, height: 420)) }
        w.isCovered = { _ in false }
        w.makeModel = {
            let model = feed.model(columns: columns, totals: FakeTotals().book())
            model.frame.saver = desk.saver
            model.frame.services.list.saver = desk.saver
            return model
        }
        w.extLive = true
        w.show()
        let window = try XCTUnwrap(w.window), model = try XCTUnwrap(w.model)
        addTeardownBlock { @MainActor in w.window?.close() }
        await eventually("first") { model.rows.count == rows.count }
        return (window, model, desk)
    }
    private func names(_ model: ProcessInspectorModel) -> [String] { Desk.lines(model.shot()).dropFirst().map { $0.components(separatedBy: "\t").first ?? "" } }

    func testTheTableIsWrittenAsItIsShown() async throws {
        let s = try await stage([fakeProcess(11, name: "launcher", memory: 1 << 20), fakeProcess(12, parent: 11, name: "=shell", memory: 3 << 20), fakeProcess(13, parent: 12, name: "tool", memory: 2 << 20),
                                 ProcessRow(id: ProcessIdentity(pid: 15, startSeconds: 10, startMicroseconds: 0), parentPID: 0, userID: ProcessCellContent.ownUser &+ 1, user: "guest", state: .running, nice: 0, name: "other", path: nil, numbers: nil, rates: nil)])
        s.model.frame.change { $0.hides = [] }
        let one = StatsFormat.bytes(Double(1 << 20)), three = StatsFormat.bytes(Double(3 << 20))
        let tree = Desk.lines(s.model.shot())
        XCTAssertEqual(Array(tree.prefix(3)), ["Name\tPID\tMemory", "launcher\t11\t\(one)", "  =shell\t12\t\(three)"])
        XCTAssertEqual(tree.last, "other\t15\t\u{2013}")
        XCTAssertEqual(Desk.lines(s.model.shot(), .csv).dropFirst(2).first, "'=shell,12,\(three.contains(",") ? "\"\(three)\"" : three)")
        s.model.show([.name, .memory, .pid])
        XCTAssertEqual(Desk.lines(s.model.shot()).first, "Name\tMemory\tPID")
        s.model.setOpen(s.model.rows[1].id, false)
        XCTAssertEqual(names(s.model), ["launcher", "  =shell", "other"], "a closed branch")
        s.model.setOpen(s.model.rows[1].id, true)
        s.model.type("tool")
        await eventually("searched") { s.model.rows.count == 3 }
        XCTAssertEqual(names(s.model), ["launcher", "  =shell", "    tool"])
        s.model.type("")
        await eventually("all") { s.model.rows.count == 4 }
        s.model.click(.memory)
        XCTAssertEqual(names(s.model), ["=shell", "tool", "launcher", "other"], "sorted there is no tree")
        s.model.actions.select([s.model.rows[2].id, s.model.rows[0].id])
        XCTAssertEqual(s.model.shot().chosen, 2)
        XCTAssertEqual(Desk.lines(s.model.shot(), onlyChosen: true).count, 3)
        ProcessCommand.hide(.others).run(in: s.model)
        await eventually("ruled") { s.model.rows.allSatisfy { $0.row.shownName != "other" } }
        XCTAssertFalse(names(s.model).contains("other"))
    }

    func testCommandSAndTheMenuSaveTheTabThatIsShown() async throws {
        let s = try await stage([fakeProcess(11, name: "launcher")]), dir = tempDir()
        XCTAssertTrue(try press("s", s.window, again: true))
        XCTAssertTrue(s.desk.asked.isEmpty)
        XCTAssertTrue(try press("s", s.window))
        XCTAssertTrue(s.desk.asked.last?.name.hasPrefix("Processes 2026") == true && s.desk.asked.last?.chosen == 0 && s.desk.asked.last?.warning == nil)
        s.desk.answer(dir.appendingPathComponent("gone/a.txt"))
        await eventually("said") { !s.model.actions.notes.isEmpty }
        XCTAssertEqual(s.model.actions.notes.map(\.text), ["\u{201C}a.txt\u{201D} was not saved: No such file or directory."])
        ProcessCommand.save.run(in: s.model)
        XCTAssertTrue(s.model.actions.notes.isEmpty && s.desk.asked.count == 2)
        s.desk.answer(nil)
        s.model.choice.openChooser()
        XCTAssertTrue(try press("s", s.window))
        XCTAssertEqual(s.desk.asked.count, 2, "nothing under a panel")
        s.model.choice.close()
        s.model.frame.change { $0.tab = ProcessTab.services.name }
        let look = ProcessCommand.save.look(in: s.model)
        XCTAssertTrue(!look.isEnabled && look.tip == "Save: the list has no row" && look.key == "s")
        s.model.frame.services.list.show([PlainListRow(id: "s", cells: [PlainListCell("com.example.sync")], spoken: "")])
        XCTAssertTrue(try press("s", s.window))
        XCTAssertTrue(s.desk.asked.last?.name.hasPrefix("Services 2026") == true && s.desk.asked.count == 3)
        s.window.close()
        XCTAssertEqual(s.desk.ended, 1)
    }

    // MARK: the panel and the time

    func testTheRowOfThePanel() {
        let row = ProcessListPanelRow(.init(name: "a", kind: .csv, chosen: 3, warning: "This file."))
        XCTAssertTrue(row.kind == .csv && !row.onlyChosen && row.tick?.title == "Only the 3 chosen rows" && row.warning?.stringValue == "This file.")
        var kinds: [ProcessListKind] = []
        row.onKind = { kinds.append($0) }
        row.kinds.selectItem(at: 0)
        row.kinds.sendAction(row.kinds.action, to: row.kinds.target)
        row.tick?.state = .on
        XCTAssertTrue(kinds == [.text] && row.onlyChosen)
        let bare = ProcessListPanelRow(.init(name: "a", kind: .text, chosen: 1, warning: nil))
        XCTAssertTrue(bare.tick == nil && bare.warning == nil && bare.kind == .text && !bare.onlyChosen)
        XCTAssertGreaterThan(row.frame.height, bare.frame.height)
        var answered = 0
        _ = ProcessListPanel.show(on: window(), .init(name: "a", kind: .text, chosen: 0, warning: nil)) { answered += $0 == nil ? 1 : 10 }
        XCTAssertEqual(answered, 1, "no sheet on a window that is not on the screen")
    }

    func testTheKindIsKept() {
        let key = "processInspectorSaveKind", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        Preferences.defaults.removeObject(forKey: key)
        XCTAssertEqual(Preferences.processInspectorSaveKind, .text)
        Preferences.processInspectorSaveKind = .csv
        XCTAssertEqual(Preferences.processInspectorSaveKind, .csv)
        Preferences.defaults.set("odd", forKey: key)
        XCTAssertEqual(Preferences.processInspectorSaveKind, .text)
    }

    func testManyRowsDoNotHoldTheWindow() async {
        let columns = (0..<30).map { PlainListColumn(id: "c\($0)", title: "Column \($0)", hint: "", width: 80) }, list = PlainList(name: "threads", columns: columns), desk = Desk(), window = window()
        list.show((0..<5_000).map { row in PlainListRow(id: "\(row)", cells: (0..<30).map { PlainListCell("cell \(row) \($0)") }, spoken: "") })
        list.selection = Set(list.rows.prefix(2_500).map(\.id))
        list.saver = desk.saver
        let clock = ContinuousClock(), file = tempDir().appendingPathComponent("a.csv")
        let asking = clock.measure { list.save(in: window) }
        let answering = clock.measure { desk.answer(file, .csv) }
        let begin = clock.now
        await eventually("written") { !desk.spoken.isEmpty }
        print("#3167 5,000 rows of 30 columns: main thread \(asking) and \(answering), then beside it \(begin.duration(to: clock.now))")
        XCTAssertLessThan(asking + answering, .milliseconds(50))
        XCTAssertEqual(text(file)?.components(separatedBy: "\r\n").count, 5_002)
        window.close()
    }

    func testLooks() throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        for (name, look) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            let row = ProcessListPanelRow(.init(name: "a", kind: .csv, chosen: 3, warning: "This file will hold the arguments of the programs, which can contain passwords."))
            let ground = NSBox(frame: NSRect(x: 0, y: 0, width: 480, height: row.frame.height))
            (ground.boxType, ground.borderWidth, ground.fillColor, ground.contentViewMargins, ground.appearance) = (.custom, 0, .windowBackgroundColor, .zero, NSAppearance(named: look))
            row.frame = ground.bounds
            ground.addSubview(row)
            let height = row.frame.height, window = window(ground)
            window.setContentSize(NSSize(width: 480, height: height))
            ground.layoutSubtreeIfNeeded()
            let picture = try XCTUnwrap(ground.bitmapImageRepForCachingDisplay(in: ground.bounds))
            ground.cacheDisplay(in: ground.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("look-\(name)-panel.png"))
            window.close()
        }
    }
}
