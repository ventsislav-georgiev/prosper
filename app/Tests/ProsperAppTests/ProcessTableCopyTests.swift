import AppKit
import ProsperClipboard
import XCTest
@testable import ProsperApp
@testable import ProsperEngineKernel
@testable import StatsCore

/// #3229: Copy, Show in Finder and Search Online in the list of processes.
@MainActor
final class ProcessTableCopyTests: XCTestCase {
    /// The table in a window that is nowhere on screen. No row here reaches Finder or a browser: both are recorded.
    @MainActor private final class Stage {
        let feed: ProcessFeed, model: ProcessInspectorModel, controller: ProcessTableController, window: NSWindow
        let field = NSTextField(string: "words of the field")
        var shown: [String] = [], opened: [String] = []
        var table: ProcessNSTableView { controller.table }

        init(_ rows: [ProcessRow], _ columns: [ProcessColumn], width: CGFloat) async {
            feed = ProcessFeed(rows)
            model = feed.model(columns: columns)
            controller = ProcessTableController(model: model)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
            controller.scroll.frame = NSRect(x: 0, y: 0, width: width, height: 370)
            field.frame = NSRect(x: 0, y: 372, width: width, height: 24)
            content.addSubview(controller.scroll)
            content.addSubview(field)
            window.contentView = content
            model.actions.reveal = { [unowned self] in shown.append($0.path) }
            model.actions.browse = { [unowned self] in opened.append($0.absoluteString) }
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            content.layoutSubtreeIfNeeded()
            window.makeFirstResponder(table)
        }
        func next(_ rows: [ProcessRow]) async {
            let waits = feed.waits.count
            feed.rows = rows
            feed.go()
            await eventually("next") { feed.waits.count == waits + 1 }
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func place(_ pid: Int32) -> Int { controller.shown.firstIndex { $0.id.pid == pid } ?? -1 }
        func select(_ pids: Int32...) {
            table.selectRowIndexes([], byExtendingSelection: false)
            for pid in pids where place(pid) >= 0 { table.selectRowIndexes([place(pid)], byExtendingSelection: true) }
        }
        func menu(_ pid: Int32, _ column: ProcessColumn? = nil) throws -> NSMenu {
            try XCTUnwrap(controller.menu(at: place(pid), column: column.map { table.column(withIdentifier: .init($0.rawValue)) } ?? -1))
        }
    }

    private func stage(_ rows: [ProcessRow], _ columns: [ProcessColumn] = [.name, .pid, .user], width: CGFloat = 800) async -> Stage {
        let s = await Stage(rows, columns, width: width)
        Pasteboard.general.clearContents()
        addTeardownBlock { @MainActor in s.model.stop(); s.window.contentView = nil; Pasteboard.general.clearContents() }
        return s
    }
    private var copied: String? { Pasteboard.general.string(forType: .string) }
    private func item(_ title: String, _ menu: NSMenu) throws -> ProcessMenuItem {
        try XCTUnwrap(menu.items.first { $0.title == title } as? ProcessMenuItem, title)
    }
    private func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = .command, held: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code))
    }
    /// 11 > (12 > 13, 14), 15
    private let family = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell"),
                          fakeProcess(13, parent: 12, name: "worker"), fakeProcess(14, parent: 11, name: "helper"), fakeProcess(15, name: "other")]

    // MARK: Copy

    func testTheChosenRowsInTheOrderOfTheListWithoutTheIndent() async throws {
        let s = await stage(family)
        s.select(15, 13)
        try item("Copy", s.menu(13)).press()
        XCTAssertEqual(copied, "worker\t13\texample\nother\t15\texample")
    }

    func testTheShownColumnsInTheirOrder() async throws {
        let s = await stage(family)
        s.model.show([.name, .user, .pid])
        s.select(12)
        try item("Copy", s.menu(12)).press()
        XCTAssertEqual(copied, "shell\texample\t12", "moved")
        let menu = try s.menu(12)
        s.model.show([.name, .user])
        try item("Copy", menu).press()
        XCTAssertEqual(copied, "shell\texample", "one hidden")
    }

    func testTheCellUnderThePointer() async throws {
        let s = await stage(family)
        s.select(12, 14)
        func click(_ x: CGFloat) throws -> NSMenu {
            let at = s.table.convert(NSPoint(x: x, y: s.table.rect(ofRow: s.place(14)).midY), to: nil)
            return try XCTUnwrap(s.table.menu(for: try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))))
        }
        let pid = try click(s.table.rect(ofColumn: 1).midX)
        XCTAssertEqual(pid.items.suffix(3).map(\.title), ["Copy", "Copy \"PID\"", "Copy All"])
        try item("Copy \"PID\"", pid).press()
        XCTAssertEqual(copied, "12\n14")
        let none = try XCTUnwrap(s.controller.menu(at: s.place(14), column: s.controller.column(at: NSPoint(x: s.table.bounds.maxX + 50, y: 5))))
        XCTAssertEqual(none.items.suffix(3).map(\.title), ["", "Copy", "Copy All"], "no column there")
    }

    /// The name stands at the left edge, over the columns that went under it.
    func testTheNameThatStandsOverOtherColumns() async throws {
        let s = await stage(family, [.name, .pid, .user, .path, .comment], width: 420)
        let clip = s.controller.scroll.contentView, name = s.table.rect(ofColumn: 0).width
        clip.scroll(to: NSPoint(x: 260, y: clip.bounds.minY))
        s.controller.scroll.reflectScrolledClipView(clip)
        let left = clip.bounds.minX, at = NSPoint(x: left + name - 5, y: 5)
        XCTAssertGreaterThan(left, 100, "scrolled sideways")
        XCTAssertNotEqual(s.table.column(at: at), 0)
        XCTAssertEqual(s.controller.column(at: at), 0)
        XCTAssertNotEqual(s.controller.column(at: NSPoint(x: left + name + 5, y: 5)), 0)
    }

    func testCopyAllIsWhatTheListShows() async throws {
        let s = await stage(family), shell = try XCTUnwrap(family.dropFirst().first?.id)
        s.model.setOpen(shell, false)
        await eventually("folded") { s.place(13) < 0 }
        try item("Copy All", s.menu(12)).press()
        XCTAssertEqual(copied, "Name\tPID\tUser\nlauncher\t11\texample\nshell\t12\texample\nhelper\t14\texample\nother\t15\texample")
        s.model.type("other")
        await eventually("searched") { s.controller.shown.count == 1 }
        try item("Copy All", s.menu(15)).press()
        XCTAssertEqual(copied, "Name\tPID\tUser\nother\t15\texample")
    }

    func testTheProgramsOfTheMenuAndTheTextOfNow() async throws {
        let s = await stage(family)
        s.select(13, 14)
        let menu = try s.menu(14)
        await s.next([family[0], family[1], fakeProcess(14, parent: 11, name: "renamed"), family[4]])
        s.select(15)
        try item("Copy", menu).press()
        XCTAssertEqual(copied, "renamed\t14\texample", "13 has gone; 15 was chosen after the menu")
        await s.next([family[0], family[4]])
        let before = Pasteboard.general.changeCount
        try item("Copy", menu).press()
        XCTAssertEqual(Pasteboard.general.changeCount, before, "none is left")
        await s.next([])
        try item("Copy All", menu).press()
        XCTAssertEqual(Pasteboard.general.changeCount, before, "an empty list is no titles alone")
    }

    func testAValueIsOneCell() async throws {
        let s = await stage([fakeProcess(1, name: "a\tb\nc\u{7}d")])
        s.select(1)
        try item("Copy", s.menu(1)).press()
        XCTAssertEqual(copied, "a b c d\t1\texample")
        XCTAssertEqual(PlainListController.line(["one\ttwo\r\nthree", "", "four\u{1B}"]), "one two three\t\tfour", "the other lists")
    }

    func testAPictureIsItsNumber() async throws {
        let s = await stage([fakeProcess(1, cpu: nil), fakeProcess(2, cpu: 0.5)], [.name, .cpu, .cpuHistory])
        s.select(1, 2)
        try item("Copy", s.menu(1)).press()
        let lines = (copied ?? "").components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "p1\t\(ProcessCellContent.dash)\t", "a dash as on screen; a graph with no number is empty")
        XCTAssertEqual(lines.last, "p2\t50%\t\(ofMac(0.5))")
    }

    func testCommandC() async throws {
        let s = await stage(family), c = try key(8, "c")
        s.select(12)
        XCTAssertTrue(s.table.performKeyEquivalent(with: c))
        XCTAssertEqual(copied, "shell\t12\texample")
        let before = Pasteboard.general.changeCount
        for _ in 0..<3 { XCTAssertTrue(s.table.performKeyEquivalent(with: try key(8, "c", held: true)), "and it goes to nobody else") }
        XCTAssertEqual(Pasteboard.general.changeCount, before, "held: once")
        s.window.makeFirstResponder(s.field)
        XCTAssertFalse(s.table.performKeyEquivalent(with: c), "the field's own")
        XCTAssertEqual(Pasteboard.general.changeCount, before)
        s.window.makeFirstResponder(s.table)
        s.select()
        XCTAssertTrue(s.table.performKeyEquivalent(with: c))
        XCTAssertEqual(Pasteboard.general.changeCount, before, "nothing is chosen")
        s.select(15)
        s.table.copy(nil)
        XCTAssertEqual(copied, "other\t15\texample", "Copy of the Edit menu")
    }

    func testNoKeyWhileAQuestionIsOpen() async throws {
        let file = tempDir("process-copy").appendingPathComponent("tool")
        try Data().write(to: file)
        let s = await stage([fakeProcess(1, path: file.path)]), before = Pasteboard.general.changeCount
        s.select(1)
        s.model.actions.ask(force: true, [fakeProcess(1).id])
        XCTAssertTrue(s.model.isAsking)
        XCTAssertFalse(s.table.performKeyEquivalent(with: try key(8, "c")))
        XCTAssertFalse(s.table.performKeyEquivalent(with: try key(36, "\r")))
        s.table.copy(nil)
        XCTAssertEqual(Pasteboard.general.changeCount, before)
        XCTAssertEqual(s.shown, [])
    }

    // MARK: Show in Finder

    func testShowInFinder() async throws {
        let file = tempDir("process-copy").appendingPathComponent("tool")
        try Data().write(to: file)
        let rows = [fakeProcess(1, name: "tool", path: file.path), fakeProcess(2, name: "nowhere"), fakeProcess(3, path: "/gone/made-up")]
        let s = await stage(rows)
        s.select(1)
        let one = try item("Show in Finder", s.menu(1))
        XCTAssertTrue(one.isEnabled)
        XCTAssertEqual(one.toolTip, "Selects the program's file in the Finder (\u{2318}Return)")
        XCTAssertEqual(s.shown, [], "the menu shows nothing by itself")
        one.press()
        XCTAssertEqual(s.shown, [file.path])
        s.select(1, 2)
        XCTAssertEqual(try why("Show in Finder", s.menu(1)), "select one program")
        s.select(2)
        XCTAssertEqual(try why("Show in Finder", s.menu(2)), "macOS does not give its path")
        XCTAssertEqual(try why("Show in Finder", ProcessTableController.rowMenu([fakeProcess(9).id], s.model.actions)), "it has ended")
        let dead = ProcessRow(id: fakeProcess(4).id, parentPID: 0, userID: 501, user: "example", state: .zombie, nice: 0, name: "dead", path: file.path, numbers: nil, rates: nil)
        await s.next(rows + [dead])
        s.select(4)
        XCTAssertEqual(try why("Show in Finder", s.menu(4)), "it has ended", "its parent has not asked for it yet")
        s.select(3)
        try item("Show in Finder", s.menu(3)).press()
        XCTAssertEqual(s.shown.count, 1)
        XCTAssertEqual(s.model.actions.notes.map(\.text), ["The file of p3 (3) is no longer there"])
        s.model.actions.stop()
        one.press()
        XCTAssertEqual(s.shown.count, 1, "the window has closed")
    }

    private func why(_ title: String, _ menu: NSMenu) throws -> String? {
        let item = try item(title, menu), start = "\(title) is not possible: "
        XCTAssertFalse(item.isEnabled, title)
        return item.toolTip.flatMap { $0.hasPrefix(start) ? String($0.dropFirst(start.count)) : nil }
    }

    func testCommandReturn() async throws {
        let file = tempDir("process-copy").appendingPathComponent("tool")
        try Data().write(to: file)
        let s = await stage([fakeProcess(1, path: file.path), fakeProcess(2, path: file.path)])
        var windows = 0
        s.model.actions.properties = { _, _ in windows += 1; return nil }
        s.select(1)
        for code in [36, 76] as [UInt16] { XCTAssertTrue(s.table.performKeyEquivalent(with: try key(code, "\r"))) }
        XCTAssertTrue(s.table.performKeyEquivalent(with: try key(36, "\r", held: true)))
        XCTAssertEqual(s.shown.count, 2, "held: once")
        XCTAssertFalse(s.table.performKeyEquivalent(with: try key(36, "\r", [.command, .shift])))
        XCTAssertFalse(s.table.performKeyEquivalent(with: try key(36, "\r", [])))
        XCTAssertEqual(windows, 0)
        s.table.keyDown(with: try key(36, "\r", []))
        XCTAssertEqual([windows, s.shown.count], [1, 2], "Return alone is Properties")
        s.select(1, 2)
        XCTAssertFalse(s.table.performKeyEquivalent(with: try key(36, "\r")), "two")
        s.select(1)
        s.window.makeFirstResponder(s.field)
        XCTAssertFalse(s.table.performKeyEquivalent(with: try key(36, "\r")), "in the search field")
        XCTAssertEqual(s.shown.count, 2)
    }

    // MARK: Search Online

    func testTheAddress() {
        func words(_ name: String) -> String? { ProcessSearchEngine.usual.address(of: name).map { String($0.absoluteString.dropFirst("https://duckduckgo.com/?q=".count)) } }
        XCTAssertEqual(words("tool"), "%22tool%22")
        XCTAssertEqual(words("a b"), "%22a%20b%22")
        for (name, code) in [("&", "%26"), ("#", "%23"), ("+", "%2B"), ("\"", "%22"), ("%", "%25"), ("=", "%3D"), ("/", "%2F"), ("?", "%3F"), ("ж", "%D0%B6")] {
            XCTAssertEqual(words("x\(name)y"), "%22x\(code)y%22", name)
        }
        XCTAssertEqual(words("a\nb"), "%22a%20b%22")
        for empty in ["", "  ", "\n"] { XCTAssertTrue(words(empty) == nil) }
        XCTAssertEqual(ProcessSearchEngine.allCases.map { $0.address(of: "x")?.absoluteString }, [
            "https://duckduckgo.com/?q=%22x%22", "https://www.google.com/search?q=%22x%22", "https://www.bing.com/search?q=%22x%22",
            "https://www.ecosia.org/search?q=%22x%22", "https://www.startpage.com/sp/search?query=%22x%22"])
    }

    func testOnlyAPressSendsOnlyTheName() async throws {
        let s = await stage([fakeProcess(1, name: "tool", path: "/Users/example/tool"), fakeProcess(2, name: "")])
        var engine = ProcessSearchEngine.bing
        s.model.actions.engine = { engine }
        s.select(1)
        let menu = try s.menu(1), search = try item("Search Online", menu)
        XCTAssertEqual([search.toolTip, search.keyEquivalent], ["Sends the program's name to Bing, in your browser", ""])
        menu.cancelTrackingWithoutAnimation()
        XCTAssertEqual(s.opened + s.shown, [], "building and closing the menu sends nothing")
        engine = .google
        search.press()
        XCTAssertEqual(s.opened, ["https://www.bing.com/search?q=%22tool%22"], "the one that the tip named")
        s.select(2)
        XCTAssertEqual(try why("Search Online", s.menu(2)), "it has no name")
        s.select(1, 2)
        XCTAssertEqual(try why("Search Online", s.menu(1)), "select one program")
        XCTAssertEqual(try why("Search Online", ProcessTableController.rowMenu([fakeProcess(9).id], s.model.actions)), "it has ended")
        s.model.actions.stop()
        search.press()
        XCTAssertEqual(s.opened.count, 1, "the window has closed")
    }

    func testTheEngineIsAChoiceInSettings() throws {
        let key = EngineSettings.Key.processInspectorSearchEngine, old = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(old, forKey: key) }
        Preferences.defaults.removeObject(forKey: key)
        XCTAssertEqual(Preferences.processInspectorSearchEngine, .duckDuckGo)
        for unknown in ["https://example.com/?q=", 7] as [Any] {
            Preferences.defaults.set(unknown, forKey: key)
            XCTAssertEqual(Preferences.processInspectorSearchEngine, .duckDuckGo)
        }
        Preferences.processInspectorSearchEngine = .ecosia
        XCTAssertEqual(Preferences.defaults.string(forKey: key), "ecosia")
        XCTAssertEqual(ProcessSearchEngine.allCases.map(\.title), ["DuckDuckGo", "Google", "Bing", "Ecosia", "Startpage"])
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/ProcessWindow/ProcessInspectorWindow.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(source.contains("model.actions.engine = { Preferences.processInspectorSearchEngine }"), "the window asks for it")
        XCTAssertTrue(source.contains(".onChange(of: engine) { _, new in Preferences.processInspectorSearchEngine = new }"), "the page keeps it")
    }

    // MARK: the menu

    func testTheWholeMenu() async throws {
        let s = await stage(family)
        s.model.actions.stuck = { _ in nil }
        s.select(12)
        XCTAssertEqual(try s.menu(12, .user).items.map(\.title), [
            "Properties\u{2026}", "Show in Finder", "Search Online", ProcessStuckWindows.menuTitle, "",
            "End\u{2026}", "End Tree\u{2026}", "Suspend\u{2026}", "Suspend Tree\u{2026}", "Resume", "Resume Tree", "Restart\u{2026}", "Force End\u{2026}", "Force End Tree\u{2026}", "",
            "Priority", "Background", "", "Show Details", "", "Copy", "Copy \"User\"", "Copy All"])
    }
}
