import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3170: Customize Toolbar, the opacity of the window and the menu Tools. No menu is opened, no window is ordered in, and
/// Activity Monitor is a closure.
@MainActor
final class ProcessToolbarTests: XCTestCase {
    private typealias Stage = ProcessServicesTabTests.Stage
    /// Today's toolbar, as it was before it could be changed.
    private static let before: [(command: ProcessCommand, showsText: Bool, line: Bool)] = [
        (.refresh, true, false), (.options, true, false), (.systemInfo(nil), true, false), (.findWindow, false, false),
        (.end, false, true), (.forceEnd, false, false), (.details, false, false), (.pause, false, true),
    ]
    private static let usual = ["refresh", "options", "system-information", "find-window", "separator", "end", "force-end", "details", "separator", "pause"]
    private let line = "separator"

    private func stage(_ size: NSSize = NSSize(width: 980, height: 420), tab: ProcessTab = .processes) async throws -> Stage {
        _ = ThemeStore.shared
        let feed = ServiceFeed(tempDir("3170"))
        try feed.fill()
        let s = try Stage(feed, [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell"), fakeProcess(15, name: "other")],
                          size: size, tab: tab.name, paused: false)
        addTeardownBlock { @MainActor in s.w.window?.close() }
        await eventually("first") { s.processes.reads == 1 }
        await s.settle()
        return s
    }
    private func strip(_ s: Stage, _ label: String = "Toolbar") throws -> ProcessStripView {
        try XCTUnwrap(s.views(ProcessStripView.self).first { $0.accessibilityLabel() == label })
    }
    private func titles(_ s: Stage) throws -> [String] { try strip(s).items.map { ($0.line ? "| " : "") + $0.title } }
    private func list(_ s: Stage, _ label: String) throws -> ProcessPickTable {
        try XCTUnwrap(s.views(ProcessPickTable.self).first { $0.accessibilityLabel() == label }, label)
    }
    private func buttons(_ s: Stage) -> [ProcessPanelButtonView] { s.views(ProcessPanelButtonView.self) }
    private func panelButton(_ s: Stage, _ title: String) throws -> ProcessPanelButtonView {
        try XCTUnwrap(buttons(s).first { $0.accessibilityLabel() == title }, title)
    }
    private func rightMenu(_ view: NSView) throws -> NSMenu? {
        view.menu(for: try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: view.convert(NSPoint(x: 5, y: 5), to: nil), modifierFlags: [], timestamp: 0,
                                                        windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }
    private func item(_ title: String, _ menu: NSMenu?) -> ProcessMenuItem? {
        for item in menu?.items ?? [] {
            if item.title == title { return item as? ProcessMenuItem }
            if let below = self.item(title, item.submenu) { return below }
        }
        return nil
    }
    private func menu(_ name: String, _ s: Stage) throws -> NSMenu {
        ProcessMenu.menu(try XCTUnwrap(ProcessMenu.all.first { $0.name == name }).entries(in: s.model), in: s.model)
    }
    private func tools(_ names: [String]) -> [String] { ProcessToolList.shown(names).map { ($0.line ? "| " : "") + $0.tool.rawValue } }

    // MARK: the list

    func testTheUsualToolbarIsWhatItWas() async throws {
        let s = try await stage(), strip = try strip(s)
        XCTAssertEqual(ProcessToolList.usual, Self.usual)
        var settings = ProcessFrame.Settings()
        settings.tab = s.model.frame.settings.tab
        XCTAssertEqual(settings, s.model.frame.settings)
        let wanted = Self.before.map { old in
            let look = old.command.look(in: s.model)
            return ProcessStripItem(id: "\(old.command)", title: look.title, tip: look.tip, symbol: look.symbol, showsText: old.showsText,
                                    isEnabled: look.isEnabled, isOn: look.isOn, isDragged: old.command == .findWindow, line: old.line)
        }
        XCTAssertEqual(strip.items, wanted)
        let old = ProcessStripView(.tools)
        old.show(wanted, strip.look.generation)
        XCTAssertEqual(old.fullWidth, strip.fullWidth)
        XCTAssertEqual(old.buttons.map(\.fullWidth), strip.buttons.map(\.fullWidth))
        XCTAssertEqual(strip.graphs.filter { !$0.isHidden }.count, 3)
        XCTAssertEqual(ProcessTool.allCases.filter(\.isNamed), [.refresh, .options, .systemInformation])
    }

    func testEachButtonHasASymbolThatFitsAndAnIDOfItsOwn() async throws {
        let s = try await stage()
        XCTAssertEqual(ProcessTool.allCases.count, 17)
        XCTAssertEqual(Set(ProcessTool.allCases.map(\.command)).count, 17)
        XCTAssertEqual(Set(ProcessTool.allCases.map { ProcessToolbar.id($0.command) }).count, 17)
        for tool in ProcessTool.allCases {
            let name = try XCTUnwrap(tool.command.look(in: s.model).symbol, tool.rawValue)
            let image = try XCTUnwrap(NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular)), name)
            XCTAssertLessThanOrEqual(image.size.width, 16 + 2 * 6, name)
        }
        XCTAssertTrue(try menu("Tools", s).items.allSatisfy { $0.image == nil }, "a menu shows no symbol")
    }

    func testSeparatorsAndUnknownNames() {
        XCTAssertEqual(tools([line, line, "end", line, line, "pause", line]), ["end", "| pause"])
        XCTAssertEqual(tools(["end", line, "from-the-future", line, "pause", "from-the-future"]), ["end", "| pause"])
        XCTAssertEqual(tools([line, "from-the-future", line]), [])
        XCTAssertEqual(tools(["from-the-future", line, "end"]), ["end"], "the first that is shown has none before it")
    }

    func testWhatIsKeptComesBackAndADamagedValueIsTheUsualList() {
        let key = "processInspectorTools", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        func read(_ stored: Any?) -> [String] {
            Preferences.defaults.set(stored, forKey: key)
            return Preferences.processInspectorFrame.tools
        }
        for damaged in [nil, 5, "end", [String](), ["end", 5] as [Any], ["end": 1], [line], [line, line], Data()] as [Any?] {
            XCTAssertEqual(read(damaged), Self.usual, "\(String(describing: damaged))")
        }
        XCTAssertEqual(read(["end", "from-the-future", line, "end", line]), ["end", "from-the-future", line, line], "each button once")
        XCTAssertEqual(read(["from-the-future"]), Self.usual + ["from-the-future"], "nobody emptied it")
        for names in [["pause", line, "from-the-future", "end"], [], ["from-the-future"], [line], Self.usual, Self.usual + ["from-the-future"]] {
            Preferences.processInspectorFrame = .init(tools: names)
            XCTAssertEqual(Preferences.processInspectorFrame.tools, names)
            Preferences.processInspectorFrame = Preferences.processInspectorFrame
            XCTAssertEqual(Preferences.processInspectorFrame.tools, names, "and once more")
        }
        Preferences.processInspectorFrame = .init()
        XCTAssertTrue(Preferences.defaults.object(forKey: key) == nil, "the usual list is not written down")
    }

    // MARK: the editor

    func testAddRemoveMoveAndResetChangeTheToolbarAtOnce() async throws {
        let s = try await stage(), editor = s.model.choice.toolbar
        var kept: [[String]] = []
        s.model.frame.keep = { kept.append($0.tools) }
        editor.add("save")
        XCTAssertEqual(kept, [], "the panel is not open")
        item("Customize Toolbar\u{2026}", try rightMenu(try strip(s)))?.press()
        XCTAssertTrue(s.model.choice.panel == .toolbar && s.model.isAsking)
        await s.settle()
        XCTAssertEqual(editor.available.map(ProcessToolList.title), ["Separator", "Keep on Top", "Why Is It Stuck", "Comments and Highlights", "Columns", "Row Colours",
                                                                    "Save", "Collapse All", "Expand All", "Find Open Files"])
        XCTAssertEqual(editor.offered, "keep-on-top")
        XCTAssertTrue(editor.picked == nil && !editor.canRemove && editor.step(1) == nil && !editor.canReset)
        editor.add()
        XCTAssertEqual(s.processes.said.last, "Keep on Top added. Keep on Top, 9 of 9")
        XCTAssertEqual(editor.offered, "why-is-it-stuck", "the next one")
        await s.settle()
        XCTAssertEqual(try titles(s).last, "Keep on Top")
        XCTAssertEqual(kept, [Self.usual + ["keep-on-top"]])

        editor.pick(5)
        XCTAssertEqual(editor.spoken(5), "End, 5 of 9")
        editor.move(by: 1)
        XCTAssertEqual(s.processes.said.last, "End, 6 of 9")
        editor.move(by: -2)
        XCTAssertEqual(s.processes.said.last, "End, 5 of 9, before a separator")
        await s.settle()
        XCTAssertEqual(try titles(s), ["Refresh", "Options", "System Information", "Find Window", "End\u{2026}", "| Force End\u{2026}", "Show Details", "| Pause", "Keep on Top"])
        editor.remove()
        XCTAssertEqual(s.processes.said.last, "End removed")
        XCTAssertTrue(editor.picked == 4 && editor.offered == "end")
        editor.pick(0)
        editor.add(line)
        editor.add(line)
        XCTAssertEqual(editor.offered, line)
        XCTAssertEqual(editor.shown.prefix(4), ["refresh", line, line, "options"], "after the picked one, both kept")
        XCTAssertEqual(editor.spoken(2), "Separator, after Refresh")
        await s.settle()
        XCTAssertEqual(try titles(s).prefix(3), ["Refresh", "| Options", "System Information"], "one is drawn")
        editor.move(from: 1, to: 0)
        XCTAssertEqual(editor.spoken(0), "Separator, at the beginning")
        for (from, to) in [(0, 99), (99, 0), (-1, 2), (3, 3)] {
            let now = editor.names
            editor.move(from: from, to: to)
            editor.remove(at: 99)
            XCTAssertEqual(editor.names, now)
        }
        editor.reset()
        XCTAssertEqual(editor.names, Self.usual)
        XCTAssertFalse(editor.canReset)
        await s.settle()
        XCTAssertEqual(try strip(s).items.count, 8)
        let count = kept.count
        s.model.choice.close()
        editor.add("save")
        XCTAssertEqual(kept.count, count, "closed: nothing more")
    }

    func testANameOfAnotherVersionStaysInItsPlace() async throws {
        let s = try await stage(), editor = s.model.choice.toolbar
        s.model.frame.change { $0.tools = ["refresh", "from-the-future", "end", "pause"] }
        s.model.choice.openToolbar()
        XCTAssertEqual(editor.shown, ["refresh", "end", "pause"])
        editor.move(from: 2, to: 1)
        XCTAssertEqual(editor.names, ["refresh", "from-the-future", "pause", "end"])
        editor.move(from: 0, to: 2)
        XCTAssertEqual(editor.names, ["from-the-future", "pause", "end", "refresh"])
        editor.remove(at: 0)
        XCTAssertEqual(editor.names, ["from-the-future", "end", "refresh"])
    }

    func testTheLabelsInAllThreeWays() async throws {
        let s = try await stage(NSSize(width: 1_600, height: 420)), strip = try strip(s), editor = s.model.choice.toolbar
        s.model.choice.openToolbar()
        await s.settle()
        let usual = strip.fullWidth
        editor.choose(.none)
        await s.settle()
        XCTAssertEqual(strip.items.map(\.showsText), Array(repeating: false, count: 8))
        XCTAssertLessThan(strip.fullWidth, usual)
        XCTAssertEqual(strip.buttons.first?.accessibilityLabel(), "Refresh")
        editor.choose(.all)
        XCTAssertEqual(s.processes.said.last, "All Text")
        await s.settle()
        XCTAssertEqual(strip.items.map(\.showsText), Array(repeating: true, count: 8))
        XCTAssertGreaterThan(strip.fullWidth, usual)
        XCTAssertEqual(try ["No Text", "Selected Text", "All Text"].map { try panelButton(s, $0).accessibilityValue() as? NSNumber }, [0, 0, 1])
        XCTAssertEqual(try panelButton(s, "All Text").accessibilityRole(), .radioButton)
        editor.choose(.selected)
        await s.settle()
        XCTAssertEqual(strip.items.map(\.showsText), Self.before.map(\.showsText))
        XCTAssertEqual(strip.fullWidth, usual)
    }

    func testTheEditorByKeysAlone() async throws {
        let s = try await stage(NSSize(width: 980, height: 640))
        ProcessCommand.customize.run(in: s.model)
        await eventually("the list has the keys") { (s.window.firstResponder as? ProcessPickTable)?.accessibilityLabel() == ProcessToolbarEditorView.available }
        let shown = try list(s, ProcessToolbarEditorView.shown)
        await s.settle()
        XCTAssertEqual(shown.rowView(atRow: 5, makeIfNecessary: true)?.accessibilityLabel(), "End, 5 of 8")
        XCTAssertEqual(shown.rowView(atRow: 4, makeIfNecessary: true)?.accessibilityLabel(), "Separator, after Find Window")
        try s.press(125, "")
        XCTAssertEqual(s.model.choice.toolbar.offered, "why-is-it-stuck")
        try s.press(49, " ")
        await s.settle()
        XCTAssertEqual(s.model.frame.settings.tools.last, "why-is-it-stuck")
        XCTAssertEqual(shown.selectedRow, 10, "the new one is picked")
        // Tab passes the grey ones, goes round and comes back.
        func who() -> String { (s.window.firstResponder as? NSView)?.accessibilityLabel() ?? "nobody" }
        var stops: [String] = []
        for _ in 0..<10 {
            try s.press(48, "\t")
            stops.append(who())
        }
        XCTAssertEqual(stops, ["Add", ProcessToolbarEditorView.shown, "Remove", "Move Up", "No Text", "Selected Text", "All Text", "Reset", "Close", ProcessToolbarEditorView.available])
        try s.press(48, "\t")
        try s.press(48, "\t")
        try s.press(126, "", .command)
        XCTAssertEqual(s.processes.said.last, "Why Is It Stuck, 8 of 9")
        await s.settle()
        XCTAssertEqual(shown.selectedRow, 9)
        try s.press(125, "", .command)
        await s.settle()
        XCTAssertEqual(s.model.frame.settings.tools.last, "why-is-it-stuck")
        try s.press(49, " ")
        await s.settle()
        XCTAssertEqual(s.model.frame.settings.tools, Self.usual)
        s.window.makeFirstResponder(try panelButton(s, "All Text"))
        try s.press(49, " ")
        XCTAssertEqual(s.model.frame.settings.toolLabels, .all)
        try s.press(53, "\u{1B}")
        XCTAssertTrue(s.model.choice.panel == nil)
        XCTAssertEqual(s.model.frame.settings.toolLabels, .all, "Escape keeps it")
        await s.settle()
        XCTAssertTrue(s.window.firstResponder is ProcessNSTableView)
    }

    func testARowIsDraggedAlsoToTheFirstPlace() async throws {
        let s = try await stage()
        s.model.choice.openToolbar()
        await s.settle()
        let table = try list(s, ProcessToolbarEditorView.shown), source = try XCTUnwrap(table.dataSource), board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func drag(_ from: Int, _ to: Int) -> Bool {
            guard let item = source.tableView?(table, pasteboardWriterForRow: from) else { return false }
            board.clearContents()
            board.writeObjects([item])
            let drag = RowDrag(board, from: table)
            guard source.tableView?(table, validateDrop: drag, proposedRow: to, proposedDropOperation: .above) == .move else { return false }
            return source.tableView?(table, acceptDrop: drag, row: to, dropOperation: .above) ?? false
        }
        XCTAssertTrue(drag(9, 0))
        XCTAssertEqual(s.model.frame.settings.tools.prefix(2), ["pause", "refresh"])
        await s.settle()
        XCTAssertTrue(drag(0, 10))
        XCTAssertEqual(s.model.frame.settings.tools, Self.usual)
    }

    /// Also at the size below the window's own least one, and with both values of Reduce Motion.
    func testEveryControlIsReachableInTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (size, still) in [(CGFloat(1), false), (1.3, true)] {
            ThemeRuntime.scale = size
            let feed = ProcessFeed([fakeProcess(1)]), model = feed.model()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520 * size, height: 300 * size), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, still))
            host.sizingOptions = []
            window.contentView = host
            defer { model.stop(); window.contentView = nil }
            model.choice.openToolbar()
            for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
            func all<V: NSView>(_ type: V.Type, _ view: NSView) -> [V] { (view as? V).map { [$0] } ?? view.subviews.flatMap { all(type, $0) } }
            let views = all(ProcessPanelButtonView.self, host) as [NSView] + all(ProcessPickTable.self, host).compactMap(\.enclosingScrollView)
            XCTAssertEqual(views.count, 11)
            var places: [NSRect] = []
            for view in views {
                let place = view.convert(view.bounds, to: host)
                XCTAssertTrue(host.bounds.insetBy(dx: 12, dy: 12).contains(place), "\(view.accessibilityLabel() ?? "a list") at \(size): \(place)")
                XCTAssertGreaterThan(place.height, view is NSScrollView ? 60 * size : 15 * size)
                for other in places { XCTAssertFalse(other.insetBy(dx: 0.5, dy: 0.5).intersects(place.insetBy(dx: 0.5, dy: 0.5)), "\(place) over \(other)") }
                places.append(place)
            }
        }
    }

    // MARK: the toolbar with other buttons

    func testInANarrowWindowAndOnTheTabServices() async throws {
        let s = try await stage(NSSize(width: 560, height: 420)), strip = try strip(s)
        s.model.choice.openToolbar()
        for tool in ProcessTool.allCases { s.model.choice.toolbar.add(tool.rawValue) }
        await s.settle()
        XCTAssertEqual(strip.items.count, 17)
        XCTAssertFalse(strip.hiddenItems.isEmpty)
        XCTAssertFalse(strip.more.isHidden)
        XCTAssertEqual(strip.buttons.filter { !$0.isHidden }.count + strip.hiddenItems.count, 17)
        XCTAssertEqual(strip.moreMenu().items.last?.title, "Find Open Files\u{2026}")
        s.model.choice.close()
        await s.settle()
        func grey() -> [String] { strip.items.filter { !$0.isEnabled }.map(\.id) }
        XCTAssertEqual(grey(), ["end", "forceEnd", "details", "stuck"], "nothing is selected")
        s.model.click(.cpuOfMac)
        await s.settle()
        XCTAssertEqual(grey(), ["end", "forceEnd", "details", "stuck", "collapse", "expand"], "sorted there are no branches")
        await s.open(.services)
        await eventually("services") { !s.list.visible.isEmpty }
        await s.settle()
        XCTAssertEqual(grey(), ["end", "forceEnd", "details", "stuck", "columns", "colours", "collapse", "expand"])
        // Its search hides all rows: there is nothing to save.
        s.list.filter = "no such service"
        await s.settle()
        XCTAssertTrue(grey().contains("save"))
        s.model.choice.openToolbar()
        s.model.choice.toolbar.reset()
        await s.settle()
        XCTAssertEqual(strip.items.count, 8, "changed there too")
    }

    func testKeepOnTopStaysPressed() async throws {
        let s = try await stage()
        s.model.frame.change { $0.tools.append("keep-on-top") }
        await s.settle()
        let button = try XCTUnwrap(try strip(s).buttons.last)
        XCTAssertEqual(button.item.isOn, false)
        button.performClick(nil)
        await s.settle()
        XCTAssertEqual(s.window.level, .floating)
        XCTAssertEqual(button.item.isOn, true)
        XCTAssertEqual(button.accessibilityValue() as? Int, 1)
        item("Keep on Top", try menu("View", s))?.press()
        await s.settle()
        XCTAssertEqual(s.window.level, .normal)
        XCTAssertEqual(button.item.isOn, false)
    }

    func testAnEmptyToolbarStillHasItsMenuAndIsNoStop() async throws {
        let s = try await stage(), strip = try strip(s)
        XCTAssertTrue(strip.canBecomeKeyView)
        s.model.frame.change { ($0.tools, $0.graphsOff) = ([], Set(ProcessToolGraph.names)) }
        await s.settle()
        XCTAssertTrue(strip.items.isEmpty && strip.isIdle)
        XCTAssertFalse(strip.canBecomeKeyView, "nor of the Mac's own keyboard navigation")
        XCTAssertGreaterThan(strip.bounds.width, 500)
        XCTAssertEqual(strip.bounds.height, 26)
        let host = try XCTUnwrap(s.window.contentView), middle = strip.convert(NSPoint(x: 100, y: 10), to: host.superview)
        XCTAssertTrue(host.hitTest(middle) === strip)
        XCTAssertEqual(try rightMenu(strip)?.items.last?.title, "Customize Toolbar\u{2026}")
        func who() -> String { ((s.window.firstResponder as? NSTextView)?.delegate as? NSView ?? s.window.firstResponder as? NSView)?.accessibilityLabel() ?? "nobody" }
        s.model.focusTable?(false)
        try s.press(48, "\t")
        XCTAssertEqual(who(), "Menus", "past the empty toolbar")
        try s.press(48, "\t")
        XCTAssertEqual(who(), "Search processes")
        item("Customize Toolbar\u{2026}", try rightMenu(strip))?.press()
        s.model.choice.toolbar.add("pause")
        await s.settle()
        XCTAssertEqual(try titles(s), ["Pause"])
        s.model.choice.close()
        await s.settle()
        XCTAssertTrue(strip.canBecomeKeyView)
    }

    // MARK: menus

    func testEachCommandStandsInOneMenu() async throws {
        let s = try await stage()
        func commands(_ entries: [ProcessMenu.Entry]) -> [ProcessCommand] {
            entries.flatMap { entry -> [ProcessCommand] in
                switch entry {
                case .command(let command): [command]
                case .below(_, let entries): commands(entries)
                case .line: []
                }
            }
        }
        let all = ProcessMenu.all.flatMap { commands($0.entries) }
        XCTAssertEqual(Set(all).count, all.count)
        XCTAssertEqual(try menu("Tools", s).items.map(\.title), ["Why Is It Stuck\u{2026}", "Search Stacks\u{2026}", "Find Window", "Find Open Files\u{2026}", "Windows\u{2026}", "Comments and Highlights\u{2026}", "", "Ping Address\u{2026}", "Traceroute Address\u{2026}", "Whois Address\u{2026}", "", "Open Activity Monitor"])
        XCTAssertTrue(item("Customize Toolbar\u{2026}", try menu("View", s))?.isEnabled == true)
        ProcessCommand.toolbar.run(in: s.model)
        let hidden = try XCTUnwrap(item("Customize Toolbar\u{2026}", try menu("View", s)))
        XCTAssertFalse(hidden.isEnabled)
        XCTAssertEqual(hidden.toolTip, "The toolbar is hidden. Switch on Show Toolbar first")
        ProcessCommand.customize.run(in: s.model)
        XCTAssertTrue(s.model.choice.panel == nil)
    }

    func testActivityMonitorGoesThroughTheFrameAndAFailureIsTold() async throws {
        let s = try await stage()
        var asked = 0, answer: String?
        s.model.frame.openActivityMonitor = { asked += 1; $0(answer) }
        func press() throws { item("Open Activity Monitor", try menu("Tools", s))?.press() }
        try press()
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(s.live.actions.notes.isEmpty)
        answer = "macOS does not find it"
        for tab in [ProcessTab.processes, .services] {
            await s.open(tab)
            try press()
            XCTAssertEqual(s.live.actions.notes.map(\.text), ["Activity Monitor was not opened: macOS does not find it"], tab.name)
        }
        answer = nil
        try press()
        XCTAssertTrue(s.live.actions.notes.isEmpty, "the old line goes")
        s.model.choice.openToolbar()
        try press()
        XCTAssertEqual(asked, 4, "nothing under a panel")
        // An answer after the window closed, and the closed window itself.
        var late: (@MainActor @Sendable (String?) -> Void)?
        s.model.choice.close()
        s.model.frame.openActivityMonitor = { late = $0 }
        try press()
        s.w.window?.close()
        late?("too late")
        XCTAssertTrue(s.live.actions.notes.isEmpty)
        s.model.frame.openActivityMonitor { _ in XCTFail("stopped: it opens nothing") }
    }

    // MARK: opacity

    func testTheOpacityIsTheMainWindowsAloneAndIsKept() throws {
        let r = ProcessKeepOnTopTests.Rig()
        defer { r.done() }
        XCTAssertTrue(r.main.show())
        r.openChildren()
        let model = try XCTUnwrap(r.main.model), window = try XCTUnwrap(r.main.window)
        var kept: [Int] = []
        model.frame.keep = { kept.append($0.opacity) }
        func below() throws -> [NSMenuItem] {
            let view = try XCTUnwrap(ProcessMenu.all.first { $0.name == "View" })
            return ProcessMenu.menu(view.entries, in: model).items.first { $0.title == "Opacity" }?.submenu?.items ?? []
        }
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual(try below().map(\.title), ["Opaque", "90%", "80%", "70%", "60%", "50%", "40%", "30%", "20%", "10%"])
        XCTAssertEqual(try below().filter { $0.state == .on }.map(\.title), ["Opaque"])
        (try below().first { $0.title == "40%" } as? ProcessMenuItem)?.press()
        XCTAssertEqual(window.alphaValue, 0.4, accuracy: 0.01)
        XCTAssertEqual(try below().filter { $0.state == .on }.map(\.title), ["40%"])
        for (name, child) in r.children { XCTAssertEqual(child?.alphaValue, 1, name) }
        ProcessCommand.onTop.run(in: model)
        XCTAssertEqual(window.alphaValue, 0.4, accuracy: 0.01)
        (try below().first as? ProcessMenuItem)?.press()
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual(kept, [40, 40, 100])

        // The next window has it before it is shown.
        window.close()
        let make = r.main.makeModel
        r.main.makeModel = {
            let model = make()
            model.frame.change { $0.opacity = 70 }
            return model
        }
        var shown: CGFloat?
        r.main.present = { shown = $0.alphaValue }
        XCTAssertTrue(r.main.show())
        XCTAssertEqual(shown ?? 0, 0.7, accuracy: 0.01)
    }

    func testAKeptOpacityOutOfRangeIsOpaque() {
        let key = "processInspectorOpacity", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for (stored, wanted) in [(nil, 100), (0, 100), (9, 100), (101, 100), (-50, 100), (Int.max, 100), (Int.min, 100), ("50", 100), (true, 100), ([50], 100), (Double.nan, 100),
                                 (10, 10), (14, 10), (55, 60), (99, 100), (100, 100)] as [(Any?, Int)] {
            Preferences.defaults.set(stored, forKey: key)
            XCTAssertEqual(Preferences.processInspectorFrame.opacity, wanted, "\(String(describing: stored))")
        }
        Preferences.processInspectorFrame = .init(opacity: 30)
        XCTAssertEqual(Preferences.processInspectorFrame.opacity, 30)
    }

    // MARK: pictures

    static func picture(_ page: NSView, height: CGFloat? = nil, to file: URL) throws {
        page.layoutSubtreeIfNeeded()
        let height = height ?? page.bounds.height
        let part = NSRect(x: 0, y: page.isFlipped ? 0 : page.bounds.maxY - height, width: page.bounds.width, height: height)
        let picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(part.width) * 2, pixelsHigh: Int(part.height) * 2, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = part.size
        page.cacheDisplay(in: part, to: picture)
        try picture.representation(using: .png, properties: [:])?.write(to: file)
    }

    /// Pictures for a person, only with PROSPER_RENDER_DIR.
    func testPictures() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"].map({ URL(fileURLWithPath: $0) }) else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, ThemeRuntime.scale, NSApp?.appearance)
        defer { (ThemeRuntime.palette, ThemeRuntime.scale) = (saved.0, saved.1); NSApp?.appearance = saved.2 }
        let themes = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/ProsperApp/Resources/extensions").standardized
        let store = ThemeStore(defaults: scratchDefaults("3170"), cacheDir: tempDir("3170-themes"))
        store.setAvailable([("dark", "theme-default", ThemeAppearance.dark), ("light", "theme-daylight", .light)].map {
            ThemeDescriptor(id: $0.0, title: $0.0, appearance: $0.2, extensionID: "test", jsonPath: themes.appendingPathComponent("\($0.1)/theme.json"))
        })
        for theme in ["dark", "light"] {
            store.select(id: theme)
            NSApplication.shared.appearance = NSAppearance(named: theme == "dark" ? .darkAqua : .aqua)
            for (name, size) in [("editor", NSSize(width: 980, height: 640)), ("editor-small", NSSize(width: 520, height: 300)), ("bar-alltext", NSSize(width: 980, height: 420))] {
                let s = try await stage(size), page = try XCTUnwrap(s.window.contentView)
                s.window.contentMinSize = .zero
                s.window.setContentSize(size)
                page.appearance = NSApp?.appearance
                if name == "bar-alltext" {
                    s.model.frame.change { ($0.tools, $0.toolLabels) = (Self.usual + ["keep-on-top"], .all) }
                } else {
                    s.model.choice.openToolbar()
                    if name == "editor" { s.model.choice.toolbar.add() }
                }
                await s.settle()
                try Self.picture(page, height: name == "bar-alltext" ? 200 : nil, to: dir.appendingPathComponent("look-\(theme)-\(name).png"))
            }
        }
    }
}
