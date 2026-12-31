import AppKit
import ProsperClipboard
import ProsperControl
import ProsperCore
import XCTest
@testable import ProsperApp
@testable import ProsperEngineKernel
@testable import StatsCore

/// The one text that may be nowhere but in the list. Made up.
private let password = "made-up-hunter2"

/// Made-up arguments and folders. Nothing here asks macOS about a program.
private final class MadeUpPrograms: @unchecked Sendable {
    private let lock = NSLock()
    private var _arguments: [Int32: [String]] = [:], _folders: [Int32: String] = [:], _asked: [Int32] = [], _askedFolders: [Int32] = []
    private var _onMain = 0, _held = false
    var arguments: [Int32: [String]] { get { lock.withLock { _arguments } } set { lock.withLock { _arguments = newValue } } }
    var folders: [Int32: String] { get { lock.withLock { _folders } } set { lock.withLock { _folders = newValue } } }
    /// Whose arguments and whose folders were asked for, each time.
    var asked: [Int32] { lock.withLock { _asked } }
    var askedFolders: [Int32] { lock.withLock { _askedFolders } }
    var onMain: Int { lock.withLock { _onMain } }
    /// An answer does not come while this is true.
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    /// The clock of the book. It stands still until a row moves it.
    @MainActor var time = ContinuousClock.now

    var source: ProcessArgumentBook.Source {
        .init(arguments: { [self] id in
            lock.withLock { _asked.append(id.pid); _onMain += Thread.isMainThread ? 1 : 0 }
            while held { usleep(1_000) }
            return arguments[id.pid].map { .given(ProcessArguments($0)) } ?? .not(.refused)
        }, folder: { [self] id in
            lock.withLock { _askedFolders.append(id.pid); _onMain += Thread.isMainThread ? 1 : 0 }
            while held { usleep(1_000) }
            return folders[id.pid].map { .given($0) } ?? .not(.refused)
        }, user: 501)
    }
    @MainActor func book() -> ProcessArgumentBook { ProcessArgumentBook(source, now: { [self] in time }) }
}

private func row(_ pid: Int32, name: String = "tool", user: UInt32 = 501, program: Int = 0, state: ProcessState = .running) -> ProcessRow {
    ProcessRow(id: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0), parentPID: 1, userID: user, user: user == 0 ? "root" : user == 501 ? "example" : nil,
               state: state, nice: 0, name: name, path: "/opt/example/\(name)", numbers: nil, rates: nil, program: program)
}
private func item(_ row: ProcessRow) -> FlatRow { FlatRow(row: row, depth: 0, hasChildren: false, isOpen: false) }

/// #3233: how arguments are read and written.
final class ProcessArgumentTests: XCTestCase {
    /// As KERN_PROCARGS2 gives it: the count, the path, zeros up to a multiple of 8, the arguments, the variables.
    private func read(_ count: Int32, _ texts: [String], path: String = "/opt/example/tool") -> (list: [String], isCut: Bool)? {
        let zeros = (path.utf8.count + 8) / 8 * 8 - path.utf8.count
        let bytes = withUnsafeBytes(of: count) { Array($0) } + Array(path.utf8) + Array(repeating: 0, count: zeros) + texts.flatMap { Array($0.utf8) + [0] }
        let parsed = bytes.withUnsafeBytes { ProcessArguments.parse($0) }, split = bytes.withUnsafeBytes { ProcessArguments.split($0) }?.arguments
        let found = parsed?.behindName(path: path), whole = split?.behindName(path: path)
        XCTAssertEqual(found?.list, whole?.list)
        XCTAssertEqual(found?.isCut, whole?.isCut)
        XCTAssertEqual(parsed?.list, found.map { texts.prefix(1) + $0.list }, "whoever reads them gets no variable")
        return found
    }

    func testNoVariableIsEverAmongTheArguments() {
        let variables = ["HOME=/Users/example", "TOKEN=\(password)", "odd.name=1"]
        func check(_ count: Int32, _ texts: [String], _ list: [String], isCut: Bool = false, _ why: String, line: UInt = #line) {
            let found = read(count, texts + variables)
            XCTAssertEqual(found?.list, list, why, line: line)
            XCTAssertEqual(found?.isCut, isCut, why, line: line)
        }
        check(3, ["tool", "--all", "x"], ["--all", "x"], "as macOS counts them")
        check(4, ["tool", "", "x", ""], ["", "x", ""], "empty ones count")
        check(1, ["tool"], [], "none")
        check(3, ["/usr/local/bin/make", "CC=clang", "all"], ["CC=clang", "all"], "started by another name, and it looks like a variable")
        // The count is larger than what is left: one title was written over all of them.
        check(4, ["tool: worker 3 of 8      "], [], isCut: true, "a title over all")
        check(5, ["tool: worker", "--rest", "", ""], ["--rest"], isCut: true, "a title over some")
        check(4, ["tool: idle", "", "", ""], [], "a title, and the rest is wiped")
        check(3, ["-zsh", "-c", "A=1 make"], ["-c", "A=1 make"], "a login shell")
        XCTAssertEqual(read(2, ["/opt/My Tool/my tool", "A=1"], path: "/opt/My Tool/my tool")?.list, ["A=1"], "a name with a blank is no title")
        XCTAssertTrue(["--a=b", "=b", "a b=c", "/a=b", "a"].allSatisfy { !ProcessArguments.isVariable($0) })
    }

    func testOneLineOfAnyArguments() {
        func line(_ list: [String], isCut: Bool = false) -> String { ProcessArgumentWords.line(list, isCut: isCut) }
        XCTAssertEqual(line(["--password=\(password)", "a b", "", "say \"x y\""]), "--password=\(password) \"a b\" \"\" \"say \\\"x y\\\"\"")
        XCTAssertEqual(line(["a\nb", "c\u{202E}d", "\t"]), "\"a\\nb\" c\\u{202E}d \"\\t\"", "no line and no direction of its own")
        XCTAssertEqual(line([]), "")
        XCTAssertEqual(line(["x"], isCut: true), "x\u{2026}")
        let long = line([String(repeating: "l", count: 5_000), "last"])
        XCTAssertEqual(long.count, ProcessArgumentWords.longest + 1)
        XCTAssertTrue(long.hasSuffix("l\u{2026}"))
        XCTAssertEqual(line(Array(repeating: "x", count: 5_000)).count, ProcessArgumentWords.longest + 1)
        XCTAssertLessThanOrEqual(line([String(repeating: "\u{202E}", count: 9_000)]).count, ProcessArgumentWords.longest + 1)
        // The cell draws less of it, and its tip has the whole.
        var one = row(7)
        one.commandLine = .line(long)
        let content = ProcessCellContent(item(one), .arguments, ownUser: 501)
        XCTAssertEqual(content.text.count, ProcessArgumentWords.inCell)
        XCTAssertEqual(content.note, long)
    }

    func testTheTipHasThreeLinesAtMost() {
        func tip(_ text: String) -> [String] { ProcessArgumentWords.tip(.line(text)).split(separator: "\n").map(String.init) }
        XCTAssertEqual(tip("--all x"), ["Arguments: --all x"])
        XCTAssertEqual(tip(""), ["Arguments: none"])
        let words = tip(String(repeating: "word ", count: 300)), solid = tip(String(repeating: "l", count: 4_000))
        for lines in [words, solid] {
            XCTAssertEqual(lines.count, 3)
            XCTAssertTrue(lines.allSatisfy { $0.count <= ProcessArgumentWords.tipWidth + 1 } && lines.last?.hasSuffix("\u{2026}") == true)
        }
        XCTAssertTrue(words.first?.hasSuffix("word") == true, "broken at a blank")
        XCTAssertEqual(ProcessArgumentWords.tip(.not(.belongsTo("root"))), "Arguments: Not told: it belongs to root")
        XCTAssertEqual(ProcessArgumentWords.tip(.late), "Arguments: \(ProcessColumnSpec.notComing)")
    }

    func testACellWithoutThemSaysWhy() {
        func hint(_ column: ProcessColumn, _ line: ProcessRowCommandLine?, _ folder: ProcessDetailAnswer<String>? = nil) -> String? {
            var one = row(7)
            (one.commandLine, one.workingFolder) = (line, folder)
            let content = ProcessCellContent(item(one), column, ownUser: 501)
            XCTAssertEqual(content.text, ProcessCellContent.dash)
            return content.hint
        }
        XCTAssertEqual(hint(.arguments, .line("")), ProcessArgumentWords.none)
        XCTAssertEqual(hint(.arguments, .late), ProcessColumnSpec.tooEarly)
        XCTAssertEqual(hint(.arguments, nil), ProcessColumnSpec.tooEarly)
        XCTAssertEqual(hint(.arguments, .not(.belongsTo("root"))), "Not told: it belongs to root")
        XCTAssertEqual(hint(.folder, nil, .late), ProcessColumnSpec.tooEarly)
        XCTAssertEqual(hint(.folder, nil, .not(.refused)), "Not told: macOS refuses")
        XCTAssertEqual(ProcessFormat.folder(NSHomeDirectory() + "/work"), "~/work")
        XCTAssertEqual(ProcessFormat.folder(NSHomeDirectory() + "-other"), NSHomeDirectory() + "-other")
        XCTAssertFalse(ProcessColumn.arguments.spec.isUsual || ProcessColumn.folder.spec.isUsual)
    }

    // MARK: ways out

    private func secret(_ pid: Int32 = 7) -> ProcessRow {
        var one = row(pid)
        one.commandLine = .line("--password=\(password)")
        return one
    }

    func testNothingThatPrintsARowHasThem() {
        let look = ProcessArgumentLook(edition: 1, user: 501, arguments: [secret().id: .init(program: 0, value: .line(password))], folders: nil)
        var dumped = ""
        dump(secret(), to: &dumped)
        dump(look, to: &dumped)
        for text in ["\(secret())", String(reflecting: secret()), "\([secret()])", "\(look)", String(reflecting: look), "\(item(secret()))", dumped] {
            XCTAssertFalse(text.contains(password), "arguments are printed")
        }
    }

    /// procs.list is what `ProsperApp ctl` and the agents' tools give; there is no other answer with programs in it.
    func testTheAnswerToCtlAndAgentsHasNone() throws {
        let answer = ProcessQuery().answer([secret()], ProcessSessions.Found(), user: 501)
        XCTAssertEqual(answer.shown, 1)
        XCTAssertFalse("\(answer.json)".contains(password))
        XCTAssertTrue("\(answer.json)".contains("tool"))
        XCTAssertFalse(ProcessNameTip.text(secret(), nil).contains(password), "nor the tip by itself")
        XCTAssertFalse(ProcessCellContent.spoken(item(secret())).contains(password))
    }

    /// Whoever wants to use the arguments of a row somewhere else has to come by here.
    func testOnlyTheListTouchesThem() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var users = Set<String>(), seen = 0
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            seen += 1
            if try String(contentsOf: file, encoding: .utf8).contains(".commandLine") { users.insert(file.lastPathComponent) }
        }
        XCTAssertGreaterThan(seen, 500)
        XCTAssertEqual(users, ["ProcessArgumentBook.swift", "ProcessColumns.swift", "ProcessRowColour.swift", "RowMatcher.swift"], "the colours only take them away")
    }

    func testTheSearchFindsThemOnlyWhileTheyAreShown() {
        var finder = RowFinder()
        func find(_ rows: [ProcessRow], _ mode: RowSearch.Mode? = nil) -> Int? {
            var search = RowSearch(text: "hunter2")
            if let mode { search.toggle(mode) }
            return finder.find(search, in: rows).fitting?.count
        }
        for mode in [nil, .regex, .fuzzy] as [RowSearch.Mode?] {
            XCTAssertEqual(find([row(7)], mode), 0)
            XCTAssertEqual(find([secret()], mode), 1, "the same search, and the column is on since")
            XCTAssertEqual(find([row(7)], mode), 0, "and off again")
        }
    }
}

/// #3233: what is kept of them, how long, and in the list itself. Built and never shown.
@MainActor
final class ProcessArgumentBookTests: XCTestCase {
    private func filled(_ book: ProcessArgumentBook, _ rows: [ProcessRow]) -> [ProcessRow] {
        var rows = rows
        ProcessArgumentLook.fill(book.look, &rows)
        return rows
    }

    func testOnceForEachProgramAndAgainAfterAnExec() async {
        let mac = MadeUpPrograms(), book = mac.book()
        mac.arguments = [7: ["tool", "one"], 8: ["tool"]]
        let rows = [row(7), row(8), row(9, user: 0), row(10, user: 502), row(11, state: .zombie)]
        book.ask(rows)
        book.follow(arguments: true, folders: false)
        book.ask(rows)
        await eventually("the first answer") { self.filled(book, rows).first?.commandLine == .line("one") }
        XCTAssertEqual(mac.asked, [7, 8], "nobody wanted them before; of the person's own programs alone, once each")
        XCTAssertEqual(filled(book, rows).map(\.commandLine), [.line("one"), .line(""), .not(.belongsTo("root")), .not(.belongsTo("user 502")), .not(.ended)])
        XCTAssertTrue(filled(book, rows).allSatisfy { $0.workingFolder == nil } && mac.askedFolders.isEmpty)
        mac.time = mac.time.advanced(by: .seconds(100))
        book.ask(rows)
        // It has become another program: the old ones are not shown for it, and it is asked once more.
        mac.arguments[7] = ["other", "two"]
        let after = [row(7, program: 1), row(8)]
        XCTAssertEqual(filled(book, after).first?.commandLine, .late)
        book.ask(after)
        await eventually("after the exec") { self.filled(book, after).first?.commandLine == .line("two") }
        XCTAssertEqual(mac.asked, [7, 8, 7])
        XCTAssertEqual(mac.onMain, 0)
        // One that has ended is forgotten: its number comes again.
        book.ask([row(8)])
        book.ask(after)
        await eventually("asked again") { mac.asked == [7, 8, 7, 7] }
        XCTAssertTrue(book.holdsArguments)
        book.stop()
        XCTAssertFalse(book.holdsArguments)
        XCTAssertTrue(book.look == nil)
    }

    func testTheFoldersAreReadAgainAfterTenSeconds() async {
        let mac = MadeUpPrograms(), book = mac.book(), rows = [row(7), row(8, user: 0)]
        mac.folders = [7: "/opt/a", 9: "/opt/c"]
        book.follow(arguments: false, folders: true)
        book.ask(rows)
        await eventually("the folder") { self.filled(book, rows).first?.workingFolder == .given("/opt/a") }
        XCTAssertEqual(filled(book, rows).last?.workingFolder, .not(.belongsTo("root")))
        mac.folders[7] = "/opt/b"
        mac.time = mac.time.advanced(by: .seconds(9))
        let more = rows + [row(9)]
        book.ask(more)
        await eventually("one that has just come is not kept waiting") { self.filled(book, more).last?.workingFolder == .given("/opt/c") }
        XCTAssertEqual(mac.askedFolders, [7, 9])
        mac.time = mac.time.advanced(by: .seconds(1))
        book.ask(more)
        await eventually("ten seconds") { self.filled(book, more).first?.workingFolder == .given("/opt/b") }
        XCTAssertEqual(mac.askedFolders, [7, 9, 7, 9])
        XCTAssertEqual(mac.asked, [])
        book.stop()
    }

    func testWhatComesLateIsNotKept() async {
        let mac = MadeUpPrograms(), book = mac.book()
        var heard = 0
        book.hear = { heard += 1 }
        mac.arguments = [7: ["tool", password], 8: ["tool", "x"]]
        mac.held = true
        book.follow(arguments: true, folders: false)
        book.ask([row(7)])
        await eventually("held") { mac.asked == [7] }
        book.follow(arguments: false, folders: false)
        book.follow(arguments: true, folders: false)
        book.ask([row(8)])          // while the first still runs: after it
        book.follow(arguments: false, folders: false)
        mac.held = false
        // The next answer comes after the late one: they go one after the other.
        book.follow(arguments: false, folders: true)
        book.ask([row(8)])
        await eventually("another question was answered") { heard == 1 }
        XCTAssertFalse(book.holdsArguments, "the column had gone")
        XCTAssertEqual(mac.asked, [7])
        book.stop()
    }

    func testTheTipAsksForTheOneUnderThePointer() async {
        let mac = MadeUpPrograms(), book = mac.book()
        mac.arguments = [7: ["tool", "one"], 8: ["tool", "two"]]
        XCTAssertEqual(book.pointed(row(9, user: 0)), .not(.belongsTo("root")))
        XCTAssertEqual(book.pointed(row(7)), .late, "nobody waits for it")
        await eventually("read") { book.pointed(row(7)) == .line("one") }
        XCTAssertEqual(mac.asked, [7])
        book.point(at: row(8))
        await eventually("the next one") { book.pointed(row(8)) == .line("two") }
        XCTAssertEqual(mac.asked, [7, 8])
        XCTAssertEqual(mac.onMain, 0)
        book.point(at: nil)
        XCTAssertFalse(book.holdsArguments)
        // The pointer goes while it is read.
        mac.held = true
        book.point(at: row(7))
        await eventually("held") { mac.asked.count == 3 }
        book.point(at: nil)
        mac.held = false
        book.point(at: row(8))
        await eventually("the last one alone") { book.pointed(row(8)) == .line("two") }
        book.stop()
    }

    // MARK: in the list

    @MainActor private final class Stage {
        let mac = MadeUpPrograms(), feed: ProcessFeed, model: ProcessInspectorModel, controller: ProcessTableController, window: NSWindow
        var keptColumns: [[ProcessColumn]] = [], keptSets: [[ProcessColumnSet]] = [], told: [[ProcessRow]] = []
        init(_ columns: [ProcessColumn], off: Set<ProcessRowKind>) async {
            feed = ProcessFeed([row(7, name: "one"), row(8, name: "two"), row(9, name: "three", user: 0)])
            mac.arguments = [7: ["one", "--password=\(password)"], 8: ["two", "a b"]]
            mac.folders = [7: "/opt/a", 8: "/opt/b"]
            let kept = Kept()
            model = feed.model(columns: columns, keepColumns: { kept.columns.append($0) }, keepSets: { kept.sets.append($0) }, coloursOff: off)
            model.argumentBook = mac.book()
            controller = ProcessTableController(model: model)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 400), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            controller.scroll.frame = NSRect(x: 0, y: 0, width: 1_000, height: 400)
            window.contentView = NSView(frame: controller.scroll.frame)
            window.contentView?.addSubview(controller.scroll)
            keptNow = kept
            model.onReading = { [unowned self] in told.append($0) }
            model.start()
            await eventually("the first reading") { feed.waits.count == 1 }
            window.contentView?.layoutSubtreeIfNeeded()
        }
        final class Kept { var columns: [[ProcessColumn]] = [], sets: [[ProcessColumnSet]] = [] }
        let keptNow: Kept
        func next() async {
            let waits = feed.waits.count
            feed.go()
            await eventually("the next reading") { feed.waits.count > waits }
        }
        func text(_ column: ProcessColumn = .arguments) -> [String?] { model.rows.sorted { $0.id.pid < $1.id.pid }.map { $0.text(column) } }
        func label(_ pid: Int32) throws -> ProcessCellLabel {
            let place = try XCTUnwrap(controller.shown.firstIndex { $0.id.pid == pid })
            return try XCTUnwrap(controller.table.view(atColumn: 0, row: place, makeIfNecessary: true) as? ProcessCell).label
        }
        func tip(_ pid: Int32) throws -> String {
            let label = try label(pid)
            return label.view(label, stringForToolTip: 0, point: .zero, userData: nil)
        }
    }
    private func stage(_ columns: [ProcessColumn] = [.name, .pid], off: Set<ProcessRowKind> = Set(ProcessRowKind.allCases)) async -> Stage {
        let s = await Stage(columns, off: off)
        Pasteboard.general.clearContents()
        addTeardownBlock { @MainActor in
            s.mac.held = false
            s.model.stop()
            s.window.contentView = nil
            Pasteboard.general.clearContents()
        }
        return s
    }
    private let line = "--password=\(password)"

    func testTheyAreReadOnlyWhileAColumnThatCanBeSeenIsThere() async throws {
        let s = await stage()
        await s.next()
        XCTAssertTrue(s.mac.asked.isEmpty && s.mac.askedFolders.isEmpty, "no column, no call")
        s.model.isCovered = true
        s.model.setShown(.arguments, true)
        await s.next()
        XCTAssertEqual(s.mac.asked, [], "nobody sees it")
        s.model.isCovered = false
        await eventually("they come by themselves") { s.text() == [self.line, "\"a b\"", nil] }
        XCTAssertEqual(s.mac.asked, [7, 8])
        await s.next()
        await s.next()
        XCTAssertEqual(s.mac.asked, [7, 8])
        XCTAssertEqual(s.mac.askedFolders, [])
        XCTAssertFalse(s.told.joined().contains { $0.commandLine != nil }, "other windows get the rows without them")
        // Sorted and searched as the other texts of the list.
        s.model.click(.arguments)
        XCTAssertEqual(s.model.rows.last?.id.pid, 9, "none goes last")
        s.model.type("hunter2")
        await eventually("found") { s.model.status.shown == 1 }
        // The column goes, and everything with it, also while the search goes on.
        s.model.setShown(.arguments, false)
        XCTAssertEqual(s.model.argumentBook?.holdsArguments, false)
        XCTAssertEqual(s.text(), Array(repeating: nil, count: s.model.rows.count))
        await eventually("no longer found") { s.model.status.shown == 0 }
        s.model.type("")
        s.model.setShown(.folder, true)
        await eventually("the folders") { s.text(.folder) == ["/opt/a", "/opt/b", nil] }
        XCTAssertEqual(s.mac.asked, [7, 8])
        let book = try XCTUnwrap(s.model.argumentBook)
        s.model.setShown(.arguments, true)
        await eventually("asked anew") { book.holdsArguments }
        s.model.stop()
        XCTAssertFalse(book.holdsArguments, "the window was closed")
    }

    /// A row that has just ended stays a while with its last values, but not with those of a column that went.
    func testAnEndedRowLosesThemWithTheColumn() async throws {
        let s = await stage([.name, .pid, .arguments, .folder], off: [])
        await eventually("there") { s.text().first == self.line && s.text(.folder).first == "/opt/a" }
        s.feed.rows = s.feed.rows?.filter { $0.id.pid != 7 }
        await s.next()
        XCTAssertEqual(s.text().first, line, "its last values")
        s.model.type("hunter2")
        await eventually("found") { s.model.rows.filter(\.fits).map(\.id.pid) == [7] }       // the count beside the field leaves it out
        s.model.setShown(.arguments, false)
        XCTAssertFalse(s.model.marks.endedRows.isEmpty)
        XCTAssertTrue(s.model.marks.endedRows.allSatisfy { $0.commandLine == nil && $0.workingFolder != nil })
        XCTAssertFalse(s.model.rows.contains { $0.text(.arguments) != nil })
        await eventually("no longer found") { !s.model.rows.contains(where: \.fits) }
        s.model.setShown(.folder, false)
        XCTAssertTrue(s.model.marks.endedRows.allSatisfy { $0.workingFolder == nil })
    }

    func testAnotherTabAsksForNone() async {
        let s = await stage()
        s.model.frame.change { $0.tab = ProcessTab.services.name }
        s.model.setShown(.arguments, true)
        await eventually("the reading for the new column") { s.feed.reads >= 2 }
        await s.next()
        XCTAssertEqual(s.mac.asked, [])
        s.model.frame.change { $0.tab = ProcessTab.processes.name }
        await s.next()
        await eventually("back in the list") { s.mac.asked == [7, 8] }
    }

    func testCopyAndSaveHaveThemOnlyWhileTheColumnIsShown() async throws {
        let s = await stage()
        func copy(_ title: String, _ column: ProcessColumn = .name) throws {
            let place = try XCTUnwrap(s.controller.shown.firstIndex { $0.id.pid == 7 })
            let menu = try XCTUnwrap(s.controller.menu(at: place, column: s.controller.table.column(withIdentifier: .init(column.rawValue))))
            try XCTUnwrap(menu.items.first { $0.title == title } as? ProcessMenuItem, title).press()
        }
        func file() -> String { String(decoding: ProcessListFile.bytes(s.model.shot().table(false), .csv), as: UTF8.self) }
        let concealed = NSPasteboard.PasteboardType(ClipboardCapture.concealedMarker)
        for title in ["Copy", "Copy All"] {
            try copy(title)
            XCTAssertEqual(Pasteboard.general.string(forType: .string)?.contains(password), false, title)
            XCTAssertEqual(Pasteboard.general.types?.contains(concealed), false, title)
        }
        XCTAssertFalse(file().contains(password))
        XCTAssertFalse(file().contains("Arguments"))
        XCTAssertNil(s.model.shot().warning)
        s.model.setShown(.arguments, true)
        await eventually("read") { s.text().first == self.line }
        XCTAssertTrue(file().contains(password))
        XCTAssertEqual(s.model.shot().warning, ProcessArgumentWords.secret, "the panel says so")
        for (title, column) in [("Copy", ProcessColumn.name), ("Copy \"Arguments\"", .arguments), ("Copy All", .name)] {
            try copy(title, column)
            XCTAssertEqual(Pasteboard.general.string(forType: .string)?.contains(password), true, title)
            XCTAssertEqual(Pasteboard.general.types?.contains(concealed), true, title)
        }
        try copy("Copy \"Name\"", .name)
        XCTAssertEqual(Pasteboard.general.string(forType: .string), "one")
        XCTAssertEqual(Pasteboard.general.types?.contains(concealed), false, "a name alone is no secret")
        // What is kept for the next time: the names of the columns.
        s.model.choice.askName()
        s.model.choice.type("Mine")
        s.model.choice.save()
        XCTAssertEqual(s.keptNow.columns.last, [.name, .pid, .arguments])
        XCTAssertEqual(s.keptNow.sets.last?.last?.kept["columns"] as? [String], ["name", "pid", "arguments"])
        XCTAssertFalse("\(s.keptNow.sets.last?.map(\.kept) ?? [])".contains(password))
        s.model.setShown(.arguments, false)
        XCTAssertFalse(file().contains(password))
    }

    func testTheTipHasThemWhileItsSwitchIsOn() async throws {
        let s = await stage()
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.enterExitEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                 eventNumber: 0, trackingNumber: 0, userData: nil))
        }
        XCTAssertEqual(ProcessCommand.tipArguments.look(in: s.model).isOn, false, "off at first")
        try s.label(7).mouseEntered(with: event(.mouseEntered))
        XCTAssertEqual(try s.tip(7), "Path: /opt/example/one\nUser: example")
        await s.next()
        XCTAssertEqual(s.mac.asked, [], "off: nothing is read")
        ProcessCommand.tipArguments.run(in: s.model)
        XCTAssertEqual(ProcessCommand.tipArguments.look(in: s.model).isOn, true)
        XCTAssertTrue(ProcessCommand.tipArguments.look(in: s.model).tip.contains(ProcessArgumentWords.secret))
        await s.next()
        XCTAssertEqual(s.mac.asked, [], "on, and the pointer is on no name")
        try s.label(7).mouseEntered(with: event(.mouseEntered))
        await eventually("read when the pointer comes") { (try? s.tip(7)) == "Path: /opt/example/one\nUser: example\nArguments: \(self.line)" }
        XCTAssertEqual(s.mac.asked, [7], "of this program alone")
        XCTAssertEqual(s.text(), [nil, nil, nil], "the list has none of it")
        try s.label(7).mouseExited(with: event(.mouseExited))
        XCTAssertEqual(s.model.argumentBook?.holdsArguments, false)
        try s.label(7).mouseEntered(with: event(.mouseEntered))
        ProcessCommand.tipArguments.run(in: s.model)
        XCTAssertEqual(s.model.argumentBook?.holdsArguments, false)
        XCTAssertEqual(try s.tip(7), "Path: /opt/example/one\nUser: example")
    }
}

/// #3233: programs that the row itself has started, and no other one.
@MainActor
final class ProcessArgumentLiveTests: XCTestCase {
    private final class Child: @unchecked Sendable {
        let process = Process(), input = Pipe(), output = Pipe()
        private let lock = NSLock()
        private var text = ""
        var said: String { lock.withLock { text } }
        init(_ path: String, _ arguments: [String], _ variables: [String: String] = [:], in folder: URL? = nil) throws {
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.environment = variables
            process.currentDirectoryURL = folder
            (process.standardInput, process.standardOutput) = (input, output)
            output.fileHandleForReading.readabilityHandler = { [weak self] file in
                let more = String(decoding: file.availableData, as: UTF8.self)
                guard !more.isEmpty else { return file.readabilityHandler = nil }
                self.map { child in child.lock.withLock { child.text += more } }
            }
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)        // a program that is gone makes a red row and ends no run
            try process.run()
        }
        func id() throws -> ProcessIdentity { try ProcessDetailSource.record(process.processIdentifier).get().id }
        func end() async {
            output.fileHandleForReading.readabilityHandler = nil
            try? input.fileHandleForWriting.close()
            process.terminate()
            while process.isRunning { try? await Task.sleep(for: .milliseconds(5)) }
        }
    }
    private func child(_ path: String, _ arguments: [String], _ variables: [String: String] = [:], in folder: URL? = nil) async throws -> Child {
        let child = try Child(path, arguments, variables, in: folder)
        addTeardownBlock { @MainActor in await child.end() }
        await eventually("the program is ready") { child.said.contains("ready") || !child.process.isRunning }
        guard child.said.contains("ready") else { throw CocoaError(.executableLoad) }
        return child
    }
    /// The list, with this one program in it.
    private func table(_ child: Child) -> ProcessTable {
        let pid = child.process.processIdentifier
        var source = ProcessSource.live
        source.list = { [try? ProcessDetailSource.record(pid).get()].compactMap { $0 } }
        return ProcessTable(source: source)
    }

    func testAProgramOfOurOwnAndTheOneItBecomes() async throws {
        let folder = tempDir(), secret = "TOKEN_OF_ITS_OWN"
        let script = "$| = 1; print \"ready\\n\"; <STDIN>; exec '/bin/cat', '-u', '--', '-' or die"
        let given = ["--password=\(password)", "a b", "", "two\nlines", String(repeating: "l", count: 5_000)]
        let child = try await child("/usr/bin/perl", ["-e", script, "--"] + given, [secret: "never-shown"], in: folder)
        let book = ProcessArgumentBook(.live)
        var table = table(child), rows = try XCTUnwrap(table.read())
        XCTAssertEqual(rows.count, 1)
        book.follow(arguments: true, folders: true)
        func filled() -> ProcessRow? {
            var all = rows
            ProcessArgumentLook.fill(book.look, &all)
            return all.first
        }
        book.ask(rows)
        await eventually("its arguments") { filled()?.commandLine?.text != nil }
        let text = filled()?.commandLine?.text ?? ""
        XCTAssertTrue(text.contains("--password=\(password) \"a b\" \"\" \"two\\nlines\" lllll") && text.hasSuffix("l\u{2026}"), "what the row gave it")
        XCTAssertFalse(text.contains(secret) || text.contains("never-shown"))
        XCTAssertEqual((filled()?.workingFolder?.value as NSString?)?.lastPathComponent, folder.lastPathComponent)
        // It starts another program in its place.
        try child.input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
        await eventually("the exec") {
            rows = table.read() ?? rows
            return rows.first?.program == 1
        }
        XCTAssertEqual(filled()?.commandLine, .late)
        book.ask(rows)
        await eventually("its new arguments") { filled()?.commandLine == .line("-u -- -") }
        book.stop()
    }

    func testAProgramThatWritesATitleOverItsArguments() async throws {
        let script = "$| = 1; $0 = 'made up: at work'; print \"ready\\n\"; <STDIN>"
        let child = try await child("/usr/bin/perl", ["-e", script, "--", "--password=\(password)", "x"], ["TOKEN": "never-shown", "OTHER": "nor-this"])
        let answer = ProcessArgumentBook.Source.live.arguments(try child.id())
        guard case .line(let text) = ProcessArgumentWords.row(answer, path: "/usr/bin/perl") else { return XCTFail("no answer") }
        XCTAssertFalse(text.contains("never-shown") || text.contains("nor-this"))
    }

    /// Not a limit: the numbers are in the log of the run.
    func testWhatARoundCosts() async throws {
        let child = try await child("/usr/bin/perl", ["-e", "$| = 1; print \"ready\\n\"; <STDIN>", "--", "--all", "x y"], ["A": "b"])
        let id = try child.id(), live = ProcessArgumentBook.Source.live
        let (first, folders, fill) = await ProcessDetailWork.files { () -> (Duration, Duration, Duration) in
            let clock = ContinuousClock()
            let first = clock.measure { for _ in 0..<800 { _ = ProcessArgumentWords.row(live.arguments(id), path: "/usr/bin/perl") } }
            let folders = clock.measure { for _ in 0..<800 { _ = live.folder(id) } }
            var rows = (1...800).map { row(Int32($0)) }
            let known = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, ProcessArgumentLook.Known(program: 0, value: ProcessRowCommandLine.line("--all"))) })
            let look = ProcessArgumentLook(edition: 1, user: 501, arguments: known, folders: nil)
            return (first, folders, clock.measure { ProcessArgumentLook.fill(look, &rows) })
        }
        print("COST-3233 800 programs: arguments \(first), folders \(folders), filling the rows \(fill)")
    }
}
