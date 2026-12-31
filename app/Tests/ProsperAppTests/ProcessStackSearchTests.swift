import AppKit
import Darwin
import ProsperEngineKernel
import XCTest
@testable import ProsperApp
@testable import StatsCore

private let english = Locale(identifier: "en_US")
private let api = fakeProcess(7, name: "api", path: "/opt/example/api"), db = fakeProcess(8, name: "db", path: "/opt/example/db"), web = fakeProcess(9, name: "web")

/// Made-up reports in the form that `sample` writes: no program, path or name of this Mac.
private func report(_ name: String, system: String = "macOS 27.2.1 (26B131)", path: String = "/opt/example/", cut: Bool = false) -> Data {
    let text = """
    Analysis of sampling \(name) (pid 7) every 1 millisecond
    Process:         \(name) [7]
    Path:            \(path)\(name)
    OS Version:      \(system)
    Report Version:  7
    ----

    Call graph:
        100 Thread_51   DispatchQueue_1: com.apple.main-thread  (serial)
        + 100 start  (in dyld) + 6652  [0x30010]
        +   100 main  (in \(name)) + 40  [0x10010]
        +     75 load_rows  (in \(name)) + 12  [0x10020]
        +     ! 75 read_page  (in Engine) + 4  [0x20010]
        +     25 read  (in libsystem_kernel.dylib) + 8  [0x40010]
        100 Thread_52: reader.one
          100 begin  (in libsystem_c.dylib) + 8  [0x50010]
            100 poll  (in libsystem_kernel.dylib) + 8  [0x40020]

    Total number in stack (recursive counted multiple, when >=5):

    """ + (cut ? "" : """

    Binary Images:
           0x10000 -        0x1ffff +\(name) (0) <00000000-0000-0000-0000-000000000001> \(path)\(name)
           0x20000 -        0x2ffff +Engine (1) <00000000-0000-0000-0000-000000000002> /opt/example/Engine.framework/Engine
           0x30000 -        0x3ffff  dyld (1) <00000000-0000-0000-0000-000000000003> /usr/lib/dyld
           0x40000 -        0x4ffff  libsystem_kernel.dylib (1) <00000000-0000-0000-0000-000000000004> /usr/lib/system/libsystem_kernel.dylib
           0x50000 -        0x5ffff  libsystem_c.dylib (1) <00000000-0000-0000-0000-000000000005> /usr/lib/system/libsystem_c.dylib

    """)
    return Data(text.utf8)
}
private func looked(_ row: ProcessRow, _ data: Data? = nil) throws -> ProcessStackProgram {
    let result = try XCTUnwrap(ProcessStuckResult(data ?? report(row.shownName), state: .sleeping, seconds: 1, at: Date(timeIntervalSince1970: 0), locale: english))
    return ProcessStackProgram(row: row, step: .done, last: ProcessStackReport(result))
}
private func names(_ rows: [PlainListRow]) -> [String] { rows.map { $0.cells.first?.text ?? "" } }

/// Stands in for macOS and for `sample`.
private final class FakeLooks: @unchecked Sendable {
    private let lock = NSLock()
    private var _asked: [Int32] = [], _held = false, _refused: Set<Int32> = [], _ended: Set<Int32> = [], _running = 0, _most = 0
    let parent: String
    init(_ parent: String) { self.parent = parent }
    var asked: [Int32] { lock.withLock { _asked } }
    var most: Int { lock.withLock { _most } }
    var held: Bool { get { lock.withLock { _held } } set { lock.withLock { _held = newValue } } }
    var refused: Set<Int32> { get { lock.withLock { _refused } } set { lock.withLock { _refused = newValue } } }
    var ended: Set<Int32> { get { lock.withLock { _ended } } set { lock.withLock { _ended = newValue } } }
    var left: [String] { (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? [] }
    private func count(_ step: Int) { lock.withLock { _running += step; _most = max(_most, _running) } }
    var sampler: ProcessStuckSampler {
        ProcessStuckSampler(look: { id in
            if self.ended.contains(id.pid) { return .ended }
            let row = ProcessRow(id: id, parentPID: 1, userID: 501, user: "example", state: .sleeping, nice: 0, name: "p", path: nil, numbers: nil, rates: nil)
            return .there(row, parent: nil)
        }, run: { argv, _ in
            let pid = argv.dropFirst().first.flatMap { Int32($0) } ?? 0
            self.lock.withLock { self._asked.append(pid) }
            self.count(1)
            defer { self.count(-1) }
            while self.held, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
            if self.refused.contains(pid) { return .init(status: 1, stderr: "sample cannot examine process \(pid); try running with `sudo`.\n") }
            try? report(["api", "db", "web"][Int(max(min(pid, 9), 7)) - 7]).write(to: URL(fileURLWithPath: argv.last ?? ""))
            return .init(status: 0)
        }, parent: { self.parent }, now: { Date(timeIntervalSince1970: 1_000) })
    }
}

/// #3235: what a text finds, without a window.
final class ProcessStackRowsTests: XCTestCase {
    private func made(_ all: [ProcessStackProgram], _ how: ProcessStackRows.How, most: Int = ProcessStackRows.most) -> ProcessStackRows { ProcessStackRows(all, how, most: most, locale: english) }

    func testProgramThreadFunction() throws {
        let found = made([try looked(api), try looked(db)], .init(text: "READ"))
        XCTAssertEqual(names(found.rows), ["api", "Main Thread", "read_page", "read", "reader.one", "db", "Main Thread", "read_page", "read", "reader.one"])
        XCTAssertEqual([found.count, found.functions, found.names, found.threads, found.programs, found.hidden], [6, 4, 2, 4, 2, 0])
        let row = try XCTUnwrap(found.rows.dropFirst(2).first)
        XCTAssertEqual(row.cells.map(\.text), ["read_page", "", "Engine", "+ 4", "In 75% of the looks", "0x20010", "api", "Main Thread"], "the program and the thread are in the row too")
        XCTAssertEqual(row.spoken, "read_page, Engine, Main Thread of api")
        XCTAssertEqual(row.cells.first?.hint, "Called by load_rows")
        XCTAssertEqual(found.places[row.id], .init(program: 0, thread: 51))
        XCTAssertEqual(found.rows.last.flatMap { found.places[$0.id] }, .init(program: 1, thread: 52))
        XCTAssertEqual(found.rows.first?.cells.map(\.text).prefix(5), ["api", "7", "", "", "3 found"])
        XCTAssertEqual(Set(found.rows.map(\.id)).count, found.rows.count, "the same function in two programs is two rows")
        XCTAssertEqual(PlainListPast.nested(found.rows, []).map(\.depth), [0, 1, 2, 2, 1, 0, 1, 2, 2, 1])
    }

    func testProgramsWithoutAReportAreNamedWithTheReason() throws {
        var again = try looked(api)
        again.step = .not(text: "Refused.", detail: "Because.")
        let all = [again, ProcessStackProgram(row: db, step: .not(text: "Refused.", detail: "Because.")), ProcessStackProgram(row: web), ProcessStackProgram(row: web, step: .stopped), try looked(db, report("db", cut: true))]
        let found = made(all, .init(text: "poll")), results = found.rows.filter { $0.parent == nil }.compactMap { $0.cell(4) }
        XCTAssertEqual(results.map(\.text), ["Refused.", "Refused.", "Waits for its turn", "Not looked at", "1 found, not complete"])
        XCTAssertEqual(results.first?.hint, "Refused. Because.")
        XCTAssertEqual(found.programs, 2, "what was found at the look before is still there")
        let none = made(all, .init(text: " "))
        XCTAssertEqual(none.rows.count, 5, "without a text the programs alone")
        XCTAssertEqual(none.rows.last?.cell(4)?.text, "2 threads, not complete")
    }

    func testHideAndHighlight() throws {
        let all = [try looked(api)]
        let noOwn = made(all, .init(text: "read", hidesOwn: true))
        XCTAssertEqual(names(noOwn.rows), ["api", "Main Thread", "read", "reader.one"])
        XCTAssertEqual(noOwn.hidden, 1)
        let noMacOS = made(all, .init(text: "poll", hidesMacOS: true))
        XCTAssertEqual(names(noMacOS.rows), ["api"], "a thread with nothing left is no result")
        XCTAssertEqual([noMacOS.count, noMacOS.hidden], [0, 1])
        let plain = made(all, .init(text: "read")).rows, bright = made(all, .init(text: "read", highlights: true)).rows
        XCTAssertEqual(plain.map(\.kind), [nil, nil, nil, nil, nil])
        XCTAssertEqual(bright.map(\.kind), [nil, nil, nil, .system, nil])
        XCTAssertEqual(plain.dropFirst(3).first?.cells.first?.isDim, true)
        XCTAssertEqual(bright.dropFirst(3).first?.cells.first?.isDim, false)
        XCTAssertEqual(bright.dropFirst(3).first?.spoken.hasSuffix("part of macOS"), true)
    }

    func testNoMoreThanTheLimit() throws {
        let found = made([try looked(api), try looked(db)], .init(text: "read"), most: 1)
        XCTAssertTrue(found.isCut)
        XCTAssertEqual(found.functions, 1)
        XCTAssertFalse(made([try looked(api)], .init(text: "read"), most: 2).isCut)
    }

    /// `sample` writes a folder of a person as "/Users/*/".
    /// #3381: "Not found" only where nothing is.
    func testWhatWasNotCountedOrIsHiddenIsSaid() throws {
        let both = [try looked(api), try looked(db)]
        func results(_ how: ProcessStackRows.How, most: Int = ProcessStackRows.most) -> [String?] { made(both, how, most: most).rows.filter { $0.parent == nil }.map { $0.cell(4)?.text } }
        XCTAssertEqual(results(.init(text: "poll"), most: 1), ["1 found", "Not counted: over the limit"])
        XCTAssertEqual(results(.init(text: "poll"), most: 2), ["1 found", "1 found"])
        XCTAssertEqual(results(.init(text: "read"), most: 1), ["2+ found", "1+ found"], "a function and the name of a thread, then the name alone")
        XCTAssertEqual(results(.init(text: "poll", hidesMacOS: true)), ["1 hidden", "1 hidden"])
        XCTAssertEqual(results(.init(text: "load_rows", hidesOwn: true)), ["1 hidden", "1 hidden"])
        XCTAssertEqual(results(.init(text: "nowhere", hidesMacOS: true)), ["Not found", "Not found"])
        XCTAssertEqual(made(both, .init(text: "poll", hidesMacOS: true)).hidden, 2, "all together, for the line below the list")
    }

    func testTheFileOfALibrary() throws {
        func paths(_ data: Data, _ row: ProcessRow) throws -> [String?] { made([try looked(row, data)], .init(text: "a")).rows.filter { $0.cell(3)?.text.isEmpty == false }.map(\.path) }
        XCTAssertEqual(try paths(report("api"), api), ["/usr/lib/dyld", "/opt/example/api", "/opt/example/api", "/opt/example/Engine.framework/Engine", "/usr/lib/system/libsystem_kernel.dylib"])
        let own = fakeProcess(7, name: "api", path: "/Users/example/bin/api")
        XCTAssertEqual(try paths(report("api", path: "/Users/*/"), own).dropFirst().first, "/Users/example/bin/api", "the program's own path is known from the list")
        XCTAssertEqual(try paths(report("api", path: "/Users/*/"), web).dropFirst().first, .some(nil))
        let folder = tempDir(), file = folder.appendingPathComponent("libexample.dylib")
        try Data().write(to: file)
        XCTAssertEqual(ProcessStackLibrary.find(file.path)?.path, file.path)
        XCTAssertTrue(ProcessStackLibrary.find(folder.path + "/none.framework/none") == nil)
        XCTAssertEqual(ProcessStackLibrary.find("/System/Library/Frameworks/CoreFoundation.framework/Versions/A/no-such-file")?.lastPathComponent, "CoreFoundation.framework", "its folder, where macOS keeps the file in its cache")
        XCTAssertTrue(ProcessStackLibrary.find("/System/no-such-folder/none") == nil)
        XCTAssertEqual(ProcessStackLibrary.gone("/usr/lib/libexample.dylib"), "libexample.dylib is no file of its own: macOS keeps it in the one cache of its libraries")
        XCTAssertEqual(ProcessStackLibrary.gone("/opt/example/x"), "x is no longer there")
    }
}

/// #3235: the list as a tree.
@MainActor
final class ProcessStackTreeTests: XCTestCase {
    private func row(_ id: String, _ number: Double, below parent: String? = nil) -> PlainListRow {
        var row = PlainListRow(id: id, cells: [PlainListCell(id), PlainListCell("\(Int(number))", number)], spoken: id)
        row.parent = parent
        return row
    }
    private func list() -> PlainList {
        let list = PlainList(name: "things", columns: [PlainListColumn(id: "name", title: "Name", hint: "", width: 200, isWide: true), PlainListColumn(id: "n", title: "N", hint: "", width: 60, isRight: true)])
        list.treeColumn = "name"
        list.show([row("a", 1), row("a1", 5, below: "a"), row("a2", 9, below: "a"), row("a1x", 1, below: "a1"), row("b", 2), row("lost", 3, below: "gone")])
        return list
    }

    func testBranchesSortAndClose() {
        let list = list()
        XCTAssertEqual(list.visible.map(\.id), ["a", "a1", "a1x", "a2", "b"])
        XCTAssertEqual(list.visible.map(\.isOpen), [true, true, nil, nil, nil])
        list.click("n")
        XCTAssertEqual(list.visible.map(\.id), ["b", "a", "a2", "a1", "a1x"], "each branch by itself")
        list.setOpen("a1", false)
        XCTAssertEqual(list.visible.map(\.id), ["b", "a", "a2", "a1"])
        XCTAssertEqual(list.visible.last?.saidNow, "a1, branch closed")
        list.show(list.rows + [row("c", 0)])
        XCTAssertEqual(list.visible.map(\.id), ["b", "a", "a2", "a1", "c"], "still closed after new rows")
        list.setAllOpen(false)
        XCTAssertEqual(list.visible.map(\.id), ["b", "a", "c"])
        list.setAllOpen(true)
        XCTAssertEqual(list.visible.count, 6)
    }

    func testTriangleAndArrowKeys() throws {
        let list = list(), controller = PlainListController(list), table = controller.table
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.scroll
        window.contentView?.layoutSubtreeIfNeeded()
        controller.update()
        func cell(_ row: Int) -> PlainListCellView? { table.view(atColumn: 0, row: row, makeIfNecessary: true) as? PlainListCellView }
        for row in 0..<4 { cell(row)?.layoutSubtreeIfNeeded() }
        let lefts = (0..<4).compactMap { cell($0)?.label.frame.minX }
        XCTAssertEqual(lefts.count, 4)
        XCTAssertTrue(zip(lefts, lefts.dropFirst()).prefix(2).allSatisfy { $0 < $1 }, "\(lefts)")
        XCTAssertEqual((0..<4).map { cell($0)?.triangle?.isHidden }, [false, false, true, true])
        cell(1)?.triangle?.performClick(nil)
        controller.update()
        XCTAssertEqual(list.visible.map(\.id), ["a", "a1", "a2", "b"])
        XCTAssertEqual(cell(1)?.triangle?.accessibilityLabel(), "Open the branch of a1")
        func key(_ code: UInt16) throws {
            table.keyDown(with: try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: 0, windowNumber: 0, context: nil,
                                                               characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)))
            controller.update()
        }
        table.selectRowIndexes([1], byExtendingSelection: false)
        try key(124)
        XCTAssertEqual(list.visible.count, 5, "Right opens")
        try key(124)
        XCTAssertEqual(list.selection, ["a1x"], "and goes in")
        try key(123)
        XCTAssertEqual(list.selection, ["a1"], "Left goes out")
        try key(123)
        XCTAssertEqual(list.visible.count, 4, "and closes")
        window.contentView = nil
    }
}

/// #3235: the looks and the window. None is shown and no program of the person is looked at.
@MainActor
final class ProcessStackSearchTests: XCTestCase {
    @MainActor private final class Rig {
        let pages: ProcessPagesTests.Rig, fake: FakeLooks
        var stacks: ProcessStackSearchWindow { pages.main.stacks }
        var stuck: ProcessStuckWindows { pages.windows.stuck }
        var presented = 0, covered = false, revealed: [String] = [], said: [String] = []
        init(_ rows: [ProcessRow], _ fake: FakeLooks) {
            self.fake = fake
            pages = ProcessPagesTests.Rig(rows)
            stuck.sampler = fake.sampler
            stuck.ownPID = 99
            stuck.reveal = { [unowned self] in revealed.append($0.path) }
            stacks.present = { [unowned self] _ in presented += 1 }
            stacks.rememberFrame = { _ in }
            stacks.isOnTop = { false }
            stacks.isCovered = { [unowned self] _ in covered }
            stacks.makeModel = { [unowned self] in ProcessStackSearch(sampler: stuck.sampler, line: stuck.line, ownPID: stuck.ownPID) }
        }
        func done() {
            fake.held = false
            pages.done()
        }
    }
    private func rig(_ rows: [ProcessRow] = [api, db, web]) -> Rig {
        let r = Rig(rows, FakeLooks(tempDir().path))
        addTeardownBlock { @MainActor in r.done() }
        return r
    }
    private func opened(_ r: Rig, _ rows: [ProcessRow] = [api, db, web], search: String = "") throws -> ProcessStackSearch {
        XCTAssertTrue(r.stacks.open(rows) == nil)
        let model = try XCTUnwrap(r.stacks.model)
        model.announce = { r.said.append($0) }
        model.search = search
        return model
    }
    private func ready(_ model: ProcessStackSearch) async { await eventually("looked and found") { !model.isLooking && model.isSettled } }
    private func result(_ model: ProcessStackSearch, _ place: Int) -> String? { model.list.rows.filter { $0.parent == nil }.dropFirst(place).first?.cell(4)?.text }

    func testOneAfterTheOtherAndTheRefusedOneIsNamed() async throws {
        let r = rig()
        r.fake.refused = [8]
        let model = try opened(r, [api, db, fakeProcess(99, name: "prosper"), web, api], search: "read_page")
        XCTAssertEqual(model.said, "Looking at api, 1 of 4\u{2026}")
        await ready(model)
        XCTAssertEqual(r.fake.asked, [7, 8, 9])
        XCTAssertEqual(r.fake.most, 1, "never two of them at once")
        XCTAssertEqual((0..<4).map { result(model, $0) }, ["1 found", "macOS does not let Prosper look at db.", "Prosper cannot look at itself.", "1 found"])
        XCTAssertEqual(names(model.list.visible), ["api", "Main Thread", "read_page", "db", "prosper", "web", "Main Thread", "read_page"])
        XCTAssertEqual([model.said, model.count], ["Looked at 2 of 4 programs", "2 found, 2 threads of 2 programs"])
        XCTAssertEqual(r.said.last, "Looked at 2 of 4 programs")
        XCTAssertEqual(r.fake.left, [])
        model.search = "nobody has this"
        await ready(model)
        XCTAssertEqual(model.count, "Not found")
        XCTAssertEqual(r.fake.asked.count, 3, "another text looks at nothing")
    }

    func testStopEndsAtOnceAndKeepsWhatIsThere() async throws {
        let r = rig(), model = try opened(r, search: "main")
        await ready(model)
        r.fake.held = true
        model.again()
        await eventually("it runs again") { r.fake.asked.count == 4 }
        model.stop()
        XCTAssertFalse(model.isLooking)
        XCTAssertEqual(model.programs.map(\.step), [.stopped, .stopped, .stopped])
        await ready(model)
        XCTAssertEqual((0..<3).map { result(model, $0) }, ["1 found", "1 found", "1 found"], "of the look before")
        await eventually("its place is free again") { r.stuck.line.inside.isEmpty }
        XCTAssertEqual(model.programs.map(\.step), [.stopped, .stopped, .stopped], "its late end says nothing")
        XCTAssertEqual(r.fake.asked.count, 4, "the others had no turn")
        XCTAssertEqual(r.fake.left, [])
        model.stop()
        r.fake.held = false
        model.again()
        await ready(model)
        XCTAssertEqual(model.programs.map(\.step), [.done, .done, .done])
    }

    /// Stopped and begun again before the first run is over: its late end belongs to nobody.
    func testOtherProgramsTakeTheirPlace() async throws {
        let r = rig()
        r.fake.held = true
        let model = try opened(r, [api], search: "main")
        await eventually("it runs") { r.fake.asked == [7] }
        XCTAssertTrue(r.stacks.open([db]) == nil)
        XCTAssertTrue(r.stacks.model === model && r.presented == 2)
        await eventually("the next one runs") { r.fake.asked == [7, 8] }
        XCTAssertEqual(model.programs.map(\.step), [.looking])
        r.fake.held = false
        await ready(model)
        XCTAssertEqual(names(model.list.visible).first, "db")
        XCTAssertEqual(model.programs.count, 1)
        XCTAssertEqual(model.search, "main")
    }

    func testTheLineOfTheOtherWindowsAndACoveredOne() async throws {
        let r = rig(), others = [UUID(), UUID()]
        for id in others { r.stuck.line.enter(id) {} }
        let model = try opened(r, [api, db])
        XCTAssertEqual(model.said, "Waiting: Prosper looks at two other programs now\u{2026}")
        XCTAssertEqual(r.fake.asked, [])
        let window = try XCTUnwrap(r.stacks.window)
        func cover(_ isCovered: Bool) {
            r.covered = isCovered
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        cover(true)
        for id in others { r.stuck.line.leave(id) }
        XCTAssertTrue(r.stuck.line.inside.isEmpty, "hidden, it does not begin")
        XCTAssertEqual(model.said, "Goes on when this window can be seen")
        XCTAssertEqual(r.fake.asked, [])
        cover(false)
        await ready(model)
        XCTAssertEqual(r.fake.asked, [7, 8])
    }

    func testClosedMidwayAndTheExtensionOff() async throws {
        let r = rig()
        r.fake.held = true
        let model = try opened(r)
        await eventually("it runs") { r.fake.asked.count == 1 }
        r.stacks.window?.close()
        XCTAssertTrue(r.stacks.window == nil && r.stacks.model == nil && model.programs.isEmpty && model.list.rows.isEmpty)
        await eventually("gone") { r.stuck.line.inside.isEmpty }
        XCTAssertEqual(r.fake.asked.count, 1)
        XCTAssertEqual(r.fake.left, [])
        r.fake.held = false
        _ = try opened(r)
        r.pages.main.extLive = false
        XCTAssertTrue(r.stacks.window == nil)
        XCTAssertEqual(r.stacks.open([api]), "The Process Inspector is off.")
    }

    func testTheWaysIn() async throws {
        let r = rig()
        XCTAssertTrue(r.pages.main.show())
        await eventually("first") { r.pages.feed.waits.count >= 1 }
        let main = try XCTUnwrap(r.pages.main.model)
        XCTAssertFalse(ProcessCommand.stacks.look(in: main).isEnabled, "nothing is selected")
        main.actions.select([api.id, db.id])
        XCTAssertTrue(ProcessCommand.stacks.look(in: main).isEnabled)
        let tools = try XCTUnwrap(ProcessMenu.all.first { $0.name == "Tools" })
        (ProcessMenu.menu(tools.entries, in: main).items.first { $0.title == "Search Stacks\u{2026}" } as? ProcessMenuItem)?.press()
        XCTAssertEqual(r.stacks.model?.programs.map(\.row.id), [api.id, db.id])
        func item(_ count: Int) -> ProcessMenuItem? {
            let ids = [api.id, db.id, web.id] + (0..<max(count - 3, 0)).map { fakeProcess(Int32(100 + $0)).id }
            return ProcessTableController.rowMenu(Array(ids.prefix(count)), main.actions).items.first { $0.title == "Search Stacks\u{2026}" } as? ProcessMenuItem
        }
        item(3)?.press()
        XCTAssertEqual(r.stacks.model?.programs.count, 3)
        XCTAssertEqual([item(1)?.isEnabled, item(20)?.isEnabled, item(21)?.isEnabled], [true, true, false])
        XCTAssertEqual(item(21)?.toolTip, ProcessStackSearch.tooMany)
        if let model = r.stacks.model { await ready(model) }
        r.pages.main.model?.frame.setOnTop?(true)
        XCTAssertEqual(r.stacks.window?.level, .floating)
    }

    func testGoToProcessThreadAndLibrary() async throws {
        let r = rig(), model = try opened(r, [api, db], search: "read_page")
        await ready(model)
        var programs: [Int32] = [], threads: [String] = []
        r.stacks.goToProgram = { pid, _ in programs.append(pid); return pid == 7 ? "a rule hides it" : nil }
        r.stacks.goToThread = { threads.append("\($0.id.pid) \($1)"); return nil }
        let controller = PlainListController(model.list)
        controller.update()
        func press(_ row: Int, _ title: String) { (controller.menu(row: row, column: 0).items.first { $0.title == title } as? ProcessMenuItem)?.press() }
        XCTAssertEqual(controller.menu(row: 2, column: 0).items.prefix(3).map(\.title), ["Go to Thread", "Go to Process", "Show Library in Finder"])
        XCTAssertEqual(controller.menu(row: 0, column: 0).items.prefix(3).map(\.isEnabled), [false, true, false], "a program is no thread")
        press(5, "Go to Process")
        await eventually("the program") { programs == [8] }
        press(2, "Go to Process")
        await eventually("why not") { model.notice == "Go to Process: a rule hides it" }
        XCTAssertTrue(controller.table.onOpen?(nil) == true, "Return")
        await eventually("the thread") { threads == ["7 51"] && model.notice == nil }
        press(2, "Show Library in Finder")
        await eventually("no such file here") { model.notice == "Engine is no longer there" }
        XCTAssertEqual(r.revealed, [])
        let file = tempDir().appendingPathComponent("libexample.dylib")
        try Data().write(to: file)
        model.showLibrary(file.path)
        await eventually("shown") { r.revealed == [file.path] }
        r.fake.ended = [7]
        press(2, "Go to Thread")
        await eventually("gone") { model.notice == "api has ended" }
        XCTAssertEqual(threads, ["7 51"])
    }

    /// The page Threads of its window.
    func testAThreadInTheWindowOfItsProgram() async throws {
        let r = rig()
        r.pages.fake.look = .there(api, parent: nil)
        XCTAssertTrue(r.pages.windows.open(api, thread: 51) == nil)
        let detail = try XCTUnwrap(r.pages.windows.model(api.id))
        XCTAssertEqual(detail.page, .threads)
        await eventually("read, and it is not there") { detail.actions.notes.contains { $0.text == "Thread 51 is no longer there" } }
        XCTAssertEqual(detail.threads.selection, [])
    }

    func testKeysMenusAndTheText() async throws {
        let r = rig(), model = try opened(r, [api], search: "read")
        await ready(model)
        let window = try XCTUnwrap(r.stacks.window)
        func press(_ title: String) { (model.viewMenu().items.first { $0.title == title } as? ProcessMenuItem)?.press() }
        XCTAssertEqual(model.viewMenu().items.map(\.title), ["Look Again", "", "Expand All", "Collapse All", "", "Hide macOS", "Hide Own Frames", "Highlight System Frames"])
        press("Collapse All")
        XCTAssertEqual(names(model.list.visible), ["api"])
        press("Expand All")
        XCTAssertEqual(model.list.visible.count, 5)
        press("Collapse All")
        model.search = "rea"
        await eventually("another text opens all") { model.isSettled && model.list.visible.count == 5 }
        press("Hide Own Frames")
        await eventually("hidden") { model.isSettled && names(model.list.visible) == ["api", "Main Thread", "read", "reader.one"] }
        XCTAssertEqual(model.count, "2 found, 2 threads of 1 program, 1 hidden")
        press("Highlight System Frames")
        await eventually("highlighted") { model.isSettled && model.list.visible.contains { $0.kind == .system } }
        window.onRefresh?()
        XCTAssertTrue(model.isLooking)
        await ready(model)
        XCTAssertTrue(window.onEscape())
        XCTAssertEqual(model.search, "")
        XCTAssertFalse(window.onEscape(), "now it closes")
        await ready(model)
        XCTAssertEqual(model.count, "Type what to look for")
    }

    /// At the smallest size nothing is cut off, with permanent scroll bars too.
    func testItFitsAndFollowsTheTextSize() async throws {
        _ = ThemeStore.shared
        let r = rig(), model = try opened(r, search: "read")
        await ready(model)
        let window = try XCTUnwrap(r.stacks.window)
        window.setContentSize(ProcessStackSearchWindow.contentMinSize(scale: ThemeRuntime.scale))
        for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
        func tables(_ view: NSView?) -> [PlainListTable] { view.map { ($0 as? PlainListTable).map { [$0] } ?? $0.subviews.flatMap(tables) } ?? [] }
        let table = try XCTUnwrap(tables(window.contentView).first)
        XCTAssertEqual(table.numberOfRows, 15)
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
        XCTAssertLessThanOrEqual(table.tableColumns.map { $0.width + table.intercellSpacing.width }.reduce(0, +), clip.bounds.width + 1, "all columns are seen")
        XCTAssertGreaterThan(table.enclosingScrollView?.frame.height ?? 0, 180)
        XCTAssertEqual(window.contentView?.frame.width ?? 0, ProcessStackSearchWindow.contentMinSize(scale: ThemeRuntime.scale).width, accuracy: 0.5)
        AppDelegate.applyThemedWindowSizing([window], scale: 1.5)
        XCTAssertEqual(window.contentMinSize, ProcessStackSearchWindow.contentMinSize(scale: 1.5))
    }

    /// The stack window of one program has the same three.
    func testTheStackWindowOfOneProgram() async throws {
        let r = rig(), stuck = r.stuck
        (stuck.present, stuck.rememberFrame, stuck.keepFrame) = ({ _ in }, { _, _ in }, { _ in })
        stuck.makeModel = { ProcessStuckModel(id: $0.id, name: $0.shownName, sampler: stuck.sampler, line: stuck.line) }
        XCTAssertTrue(stuck.open(api) == nil)
        let model = try XCTUnwrap(stuck.model(api.id))
        await eventually("looked") { model.phase == .still && model.result != nil }
        func shown() -> [String?] { model.calls.visible.map { $0.cell(1)?.text } }
        XCTAssertEqual(shown(), ["read_page", "load_rows", "main", "start"])
        func press(_ title: String) { (model.viewMenu().items.first { $0.title == title } as? ProcessMenuItem)?.press() }
        press("Highlight System Frames")
        XCTAssertEqual(model.calls.visible.map(\.kind), [nil, nil, nil, .system])
        press("Hide Own Frames")
        XCTAssertEqual(shown(), ["start"])
        XCTAssertEqual(model.calls.hiddenWords, "of the program")
        press("Hide macOS")
        XCTAssertEqual(shown(), [])
        XCTAssertEqual(model.calls.hiddenWords, "of macOS and of the program")
        press("Hide macOS")
        press("Hide Own Frames")
        let controller = PlainListController(model.calls)
        controller.update()
        let item = controller.menu(row: 2, column: 0).items.first as? ProcessMenuItem
        XCTAssertEqual(item?.title, "Show Library in Finder")
        XCTAssertEqual(model.calls.visible.dropFirst(2).first?.path, "/opt/example/api")
        item?.press()
        await eventually("no such file here") { model.callsStatus == "api is no longer there" }
        let file = tempDir().appendingPathComponent("libexample.dylib")
        try Data().write(to: file)
        model.showLibrary(file.path)
        await eventually("shown") { r.revealed == [file.path] }
    }

    /// For the eye.
    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        for (isDark, isSmall) in [(true, false), (false, false), (false, true)] {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let r = rig()
            r.fake.refused = [8]
            let model = try opened(r, search: "read"), window = try XCTUnwrap(r.stacks.window)
            window.contentView?.appearance = NSApp?.appearance
            if isSmall { window.setContentSize(window.contentMinSize) }
            await ready(model)
            if !isDark { model.list.turn(ProcessStuckList.highlight) }
            for _ in 0..<20 { window.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(page.bitmapImageRepForCachingDisplay(in: page.bounds))
            page.cacheDisplay(in: page.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("stacks-\(isDark ? "dark" : "light")\(isSmall ? "-small" : "").png"))
            r.done()
        }
    }
}
