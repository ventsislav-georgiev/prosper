import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3094: what stands around the Process Inspector's table: menus, toolbar, tabs, status bar. No menu is opened and no
/// window is ordered in.
@MainActor
final class ProcessFrameTests: XCTestCase {
    @MainActor private final class Stage {
        let feed: ProcessFeed, w = ProcessInspectorWindow(), mac = FakeTotals()
        let window: NSWindow, model: ProcessInspectorModel
        var menus: [NSMenu] = [], kept: [ProcessFrame.Settings] = [], settingsOpened = 0, asked: [String] = []
        var frame: ProcessFrame { model.frame }

        init(_ rows: [ProcessRow], width: CGFloat, refuses: String? = nil, tabs: [ProcessTab]? = nil, columns: [ProcessColumn] = ProcessColumn.usual) throws {
            let feed = ProcessFeed(rows), mac = self.mac
            self.feed = feed
            (mac.load, mac.used) = (0.0421, 9 << 30)
            w.present = { _ in }
            w.rememberFrame = { $0.setContentSize(NSSize(width: width, height: 420)) }
            w.isCovered = { _ in false }
            w.makeModel = {
                let model = feed.model(signals: ProcessSignals(refusal: { _ in refuses }, kill: { _, _, _ in "a test" }, start: { _ in nil }), columns: columns, totals: mac.book())
                if let tabs { model.frame.tabs = tabs }
                return model
            }
            w.extLive = true
            w.show()
            window = try XCTUnwrap(w.window)
            model = try XCTUnwrap(w.model)
            model.frame.popUp = { [unowned self] menu, _ in menus.append(menu) }
            model.frame.openSettings = { [unowned self] in settingsOpened += 1 }
            model.frame.keep = { [unowned self] in kept.append($0) }
        }

        func settle() async {
            for _ in 0..<6 {
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        func next() async {
            let waits = feed.waits.count
            mac.pass()
            feed.go()
            await eventually("next") { feed.waits.count == waits + 1 }
            await settle()
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        func strip(_ label: String) -> ProcessStripView? { views(ProcessStripView.self).first { $0.accessibilityLabel() == label } }
        func button(_ title: String) -> ProcessStripButton? {
            views(ProcessStripView.self).flatMap(\.buttons).first { $0.item.title == title }
        }
        var table: ProcessNSTableView? { views(ProcessNSTableView.self).first }
        var field: NSTextField? { views(NSTextField.self).first { $0.isEditable } }
        /// Who has the keys: "Menus", "Toolbar", "Search processes", "Processes".
        var keys: String {
            ((window.firstResponder as? NSTextView)?.delegate as? NSView ?? window.firstResponder as? NSView)?.accessibilityLabel() ?? "nobody"
        }
        func select(_ places: IndexSet) { table?.selectRowIndexes(places, byExtendingSelection: false) }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                           context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
            window.firstResponder?.keyDown(with: try key(code, text, flags))
        }
    }

    private let rows = [fakeProcess(11, name: "launcher"), fakeProcess(12, parent: 11, name: "shell"), fakeProcess(15, name: "other")]

    private func stage(_ width: CGFloat = 980, refuses: String? = nil, tabs: [ProcessTab]? = nil,
                       columns: [ProcessColumn] = ProcessColumn.usual) async throws -> Stage {
        let s = try Stage(rows, width: width, refuses: refuses, tabs: tabs, columns: columns)
        addTeardownBlock { @MainActor in s.w.window?.close() }
        await eventually("first") { s.feed.waits.count == 1 }
        await s.settle()
        return s
    }

    private func item(_ title: String, _ menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.title == title { return item }
            if let below = self.item(title, item.submenu) { return below }
        }
        return nil
    }
    private func press(_ item: NSMenuItem?, line: UInt = #line) {
        guard let item = item as? ProcessMenuItem else { return XCTFail("no such item", line: line) }
        item.press()
    }

    // MARK: menus

    func testTheMenusOpenAndEachItemDoesItsWorkOnce() async throws {
        let s = try await stage()
        XCTAssertEqual(s.strip("Menus")?.buttons.map(\.title), ["System", "View", "Tools"])
        s.button("System")?.performClick(nil)
        s.button("View")?.performClick(nil)
        XCTAssertEqual(s.menus.count, 2)
        let system = s.menus.first, view = s.menus.last
        XCTAssertEqual(system?.items.map(\.title), ["Save\u{2026}", "", "Settings\u{2026}", "Ask before Ending a Program", "", "Close Window"])
        XCTAssertEqual(view?.items.map(\.title), ["System Information", "Process Log\u{2026}", "", "Columns\u{2026}", "Totals in the Header", "Row Colours\u{2026}", "Colour New and Ended Rows For", "Search Options", "Search Box", "Start in the Search Box", "",
                                                  "Hide Other Users' Processes", "Hide Apple's System Processes", "Hide Signed Processes", "Collapse All", "Expand All",
                                                  "Sort Child Processes", "Sort Root Processes", "Collapse All at Start", "Include Hidden Programs in a Closed Branch", "Scroll to New Processes", "Arguments in the Tip", "", "Refresh Now", "Refresh Interval",
                                                  "Refresh Automatically", "", "Show Toolbar", "Customize Toolbar\u{2026}", "Toolbar Graphs", "Graphs", "Classic Graph Colours", "Show Status Bar", "Status Bar Fields", "Keep on Top", "Enter Full Screen", "Opacity"])
        XCTAssertEqual(item("Refresh Interval", view)?.submenu?.items.filter { $0.state == .on }.map(\.title), ["Every 2 seconds"])
        XCTAssertEqual(view?.items.filter { $0.state == .on }.map(\.title), ["Totals in the Header", "Search Box", "Include Hidden Programs in a Closed Branch", "Refresh Automatically", "Show Toolbar", "Show Status Bar"])

        press(item("Settings\u{2026}", system))
        XCTAssertEqual(s.settingsOpened, 1)
        press(item("Refresh Now", view))
        await eventually("read once") { s.feed.waits.count == 2 }
        XCTAssertEqual(s.feed.reads, 2)
        press(item("Every 10 seconds", view))
        XCTAssertEqual(s.model.refresh.interval, .ten)
        press(item("Refresh Automatically", view))
        XCTAssertTrue(s.model.refresh.isPaused)
        press(item("Match Case", view))
        XCTAssertEqual(s.model.search.modes, [.matchCase])
        press(item("Show Status Bar", view))
        XCTAssertEqual(s.kept, [.init(showsStatusBar: false)])
        press(item("Columns\u{2026}", view))
        XCTAssertTrue(s.model.choice.panel == .chooser)
        press(item("Close Window", system))
        XCTAssertTrue(s.w.window != nil, "nothing under a panel")
        s.model.choice.close()
        press(item("Row Colours\u{2026}", view))
        XCTAssertTrue(s.model.choice.panel == .colours)
        s.model.choice.close()
        press(item("Close Window", system))
        XCTAssertTrue(s.w.window == nil)
    }

    // MARK: toolbar

    func testEachButtonDoesItsWorkOnceAndIsGreyWhenItCannot() async throws {
        let s = try await stage()
        XCTAssertEqual(s.strip("Toolbar")?.buttons.map(\.title), ["Refresh", "Options", "System Information", "Find Window", "End\u{2026}", "Force End\u{2026}", "Show Details", "Pause"])
        s.button("Refresh")?.performClick(nil)
        await eventually("read once") { s.feed.waits.count == 2 }
        XCTAssertEqual(s.feed.reads, 2)
        s.button("Options")?.performClick(nil)
        XCTAssertEqual(s.settingsOpened, 1)
        for title in ["End\u{2026}", "Force End\u{2026}", "Show Details"] {
            let button = try XCTUnwrap(s.button(title))
            XCTAssertFalse(button.isEnabled, title)
            XCTAssertTrue(button.toolTip?.hasSuffix(": select a program first") == true, title)
            button.performClick(nil)
        }
        XCTAssertTrue(s.model.actions.question == nil)
        XCTAssertFalse(s.model.actions.isCardOpen)

        s.select([2])
        await s.settle()
        s.button("Show Details")?.performClick(nil)
        XCTAssertTrue(s.model.actions.isCardOpen)
        s.select([])
        await s.settle()
        let hide = try XCTUnwrap(s.button("Hide Details"))
        XCTAssertEqual(hide.accessibilityValue() as? Int, 1)
        hide.performClick(nil)
        XCTAssertFalse(s.model.actions.isCardOpen, "open, it can be closed with nothing selected")

        s.button("Pause")?.performClick(nil)
        await s.settle()
        XCTAssertTrue(s.model.refresh.isPaused)
        XCTAssertEqual(s.button("Pause")?.item.isOn, true, "it stays pressed")
        s.button("Pause")?.performClick(nil)
        await s.settle()
        XCTAssertFalse(s.model.refresh.isPaused)

        for (title, force) in [("End\u{2026}", false), ("Force End\u{2026}", true)] {
            s.select([2])
            await s.settle()
            s.button(title)?.performClick(nil)
            XCTAssertEqual(s.model.actions.question?.force, force)
            XCTAssertEqual(s.model.actions.question?.targets.map(\.name), ["other"])
            s.model.actions.answer(false)
            await s.settle()
        }
    }

    func testTheReasonOfARefusalIsInTheTooltip() async throws {
        let s = try await stage(refuses: "it belongs to the system")
        s.select([0])
        await s.settle()
        XCTAssertEqual(s.button("End\u{2026}")?.isEnabled, false)
        XCTAssertEqual(s.button("End\u{2026}")?.toolTip, "End is not possible: it belongs to the system")
        XCTAssertEqual(s.button("Force End\u{2026}")?.toolTip, "Force End is not possible: it belongs to the system")
        XCTAssertEqual(s.button("Show Details")?.isEnabled, true)
    }

    /// At the smallest window, for each interface size, with and without a search: what is not in the row is in the menu.
    func testTheMoreMenuHoldsWhatIsMissing() async throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for (text, width) in [("", 560), ("o", 560), ("o", 430), ("", 330)] as [(String, CGFloat)] {
            let s = try await stage()
            s.window.contentMinSize = NSSize(width: 100, height: 100)
            s.window.setContentSize(NSSize(width: width, height: 420))
            s.model.type(text)
            if !text.isEmpty { await eventually("searched") { s.model.status.isOn } }
            await s.settle()
            let strip = try XCTUnwrap(s.strip("Toolbar")), field = try XCTUnwrap(s.field)
            let seen = strip.buttons.filter { !$0.isHidden }, missing = strip.hiddenItems.map(\.title)
            XCTAssertEqual(seen.map(\.title) + missing, ["Refresh", "Options", "System Information", "Find Window", "End\u{2026}", "Force End\u{2026}", "Show Details", "Pause"], "\(width)")
            XCTAssertEqual(strip.more.isHidden, missing.isEmpty)
            XCTAssertEqual(strip.moreMenu().items.filter { !$0.isSeparatorItem }.map(\.title), missing)
            XCTAssertTrue(seen.allSatisfy { $0.frame.maxX <= strip.bounds.maxX + 0.5 }, "\(width): nothing is cut")
            let end = strip.convert(strip.bounds, to: nil).maxX
            XCTAssertLessThan(end, field.convert(field.bounds, to: nil).minX)
            if width < 560 {
                XCTAssertFalse(missing.isEmpty, "\(width)")
                press(item("Pause", strip.moreMenu()))
                XCTAssertTrue(s.model.refresh.isPaused, "it works from the menu")
                strip.more.performClick(nil)
                XCTAssertEqual(s.menus.count, 1)
            }
            s.w.window?.close()
        }
    }

    func testTheRoomOfTheRow() {
        XCTAssertEqual(ProcessStripView.fitting([10, 10, 10], room: 30, more: 5), 3)
        XCTAssertEqual(ProcessStripView.fitting([10, 10, 10], room: 29, more: 5), 2)
        XCTAssertEqual(ProcessStripView.fitting([10, 10, 10], room: 24, more: 5), 1)
        XCTAssertEqual(ProcessStripView.fitting([10, 10, 10], room: 4, more: 5), 0)
        let field = ProcessBarLayout.field, least = ProcessBarLayout.leastField
        XCTAssertTrue(ProcessBarLayout.widths(room: 2_000, strip: 300, status: 10) == (300, field))
        XCTAssertTrue(ProcessBarLayout.widths(room: 310 + least + 20, strip: 300, status: 10) == (300, least + 20), "the field gives way first")
        XCTAssertTrue(ProcessBarLayout.widths(room: 210 + least, strip: 300, status: 10) == (200, least), "then the buttons")
        XCTAssertTrue(ProcessBarLayout.widths(room: 100, strip: 300, status: 10) == (0, least))
    }

    // MARK: keys

    func testTabGoesRoundAndTheArrowsGoAlongTheRow() async throws {
        let s = try await stage()
        s.window.makeFirstResponder(s.table)
        for wanted in ["Toolbar", "Search processes", "Processes", "Toolbar"] {
            if let editor = s.field?.currentEditor() as? NSTextView { editor.doCommand(by: #selector(NSResponder.insertTab(_:))) }
            else { try s.press(48, "\t") }
            XCTAssertEqual(s.keys, wanted)
        }
        for wanted in ["Processes", "Search processes", "Toolbar"] {
            if let editor = s.field?.currentEditor() as? NSTextView { editor.doCommand(by: #selector(NSResponder.insertBacktab(_:))) }
            else { try s.press(48, "\u{19}", .shift) }
            XCTAssertEqual(s.keys, wanted)
        }
        let tools = try XCTUnwrap(s.strip("Toolbar"))
        XCTAssertEqual(tools.current, "refresh")
        try s.press(123, "")
        XCTAssertEqual(tools.graphs.filter(\.hasRing).map(\.item.title), ["Disk"], "round, to the graphs (#3133)")
        for _ in 0..<3 { try s.press(123, "") }
        XCTAssertEqual(tools.current, "pause", "past the grey ones")
        XCTAssertEqual(tools.buttons.filter(\.hasRing).map(\.title), ["Pause"])
        try s.press(49, " ")
        XCTAssertTrue(s.model.refresh.isPaused)
        try s.press(126, "")
        XCTAssertEqual(s.keys, "Menus")
        XCTAssertEqual(tools.buttons.filter(\.hasRing).count, 0)
        try s.press(125, "")
        XCTAssertEqual(s.menus.count, 1, "the down arrow opens the menu")
        try s.press(48, "\t")
        XCTAssertEqual(s.keys, "Toolbar")
        try s.press(53, "\u{1B}")
        XCTAssertEqual(s.keys, "Processes")
        XCTAssertTrue(s.window.performKeyEquivalent(with: try s.key(3, "f", .command)))
        XCTAssertEqual(s.keys, "Search processes")
    }

    func testWithoutTheToolbarTheSearchStandsBesideTheMenus() async throws {
        let s = try await stage(560)
        s.model.focusField?()
        s.model.type("other")
        await eventually("searched") { s.model.status.isOn }
        ProcessCommand.toolbar.run(in: s.model)
        XCTAssertEqual(s.keys, "Processes", "the keys are not lost with the old field")
        await s.settle()
        XCTAssertTrue(s.strip("Toolbar") == nil)
        let field = try XCTUnwrap(s.field), menus = try XCTUnwrap(s.strip("Menus"))
        XCTAssertEqual(field.stringValue, "other")
        XCTAssertEqual(field.convert(field.bounds, to: nil).midY, menus.convert(menus.bounds, to: nil).midY, accuracy: 2)
        XCTAssertTrue(s.window.performKeyEquivalent(with: try s.key(3, "f", .command)))
        XCTAssertEqual(s.keys, "Search processes")
        s.window.makeFirstResponder(s.table)
        try s.press(48, "\t")
        XCTAssertEqual(s.keys, "Menus")
        try s.press(48, "\t")
        XCTAssertEqual(s.keys, "Search processes")
        ProcessCommand.toolbar.run(in: s.model)
        await s.settle()
        XCTAssertTrue(s.strip("Toolbar") != nil)
        XCTAssertEqual(s.views(NSTextField.self).filter(\.isEditable).count, 1)
    }

    func testTheSystemsOwnOrderOfTheKeysIsLeftAlone() async throws {
        let s = try await stage()
        s.frame.systemHasTab = { true }
        for stop in ProcessFrame.Stop.allCases { XCTAssertFalse(s.model.tab(from: stop, back: false)) }
    }

    func testAQuestionAndAPanelCoverEverything() async throws {
        let s = try await stage(tabs: twoTabs), host = try XCTUnwrap(s.window.contentView)
        s.select([2])
        s.model.actions.ask(force: false, s.model.actions.selected)
        await s.settle()
        for strip in s.views(ProcessStripView.self) {
            XCTAssertFalse(strip.acceptsFirstResponder)
            for button in strip.buttons {
                let hit = host.hitTest(host.superview?.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), from: button) ?? .zero)
                XCTAssertFalse(hit is ProcessStripButton, button.title)
                button.performClick(nil)
            }
        }
        s.window.sendEvent(try s.key(48, "\t", .control))
        XCTAssertEqual(s.frame.tab.name, "Processes")
        XCTAssertEqual([s.menus.count, s.settingsOpened, s.feed.reads], [0, 0, 1])
        XCTAssertTrue(s.model.actions.question != nil)
        XCTAssertFalse(s.model.refresh.isPaused)
        s.model.actions.answer(false)
        s.model.choice.openChooser()
        await s.settle()
        for strip in s.views(ProcessStripView.self) {
            XCTAssertFalse(strip.acceptsFirstResponder)
            for button in strip.buttons { button.performClick(nil) }
        }
        XCTAssertEqual([s.menus.count, s.settingsOpened, s.feed.reads], [0, 0, 1])
    }

    // MARK: keep on top, tabs, what is kept

    func testKeepOnTopIsSetAndTakenBack() async throws {
        let s = try await stage()
        XCTAssertEqual(s.window.level, .normal)
        ProcessCommand.onTop.run(in: s.model)
        XCTAssertEqual(s.window.level, .floating)
        XCTAssertEqual(ProcessCommand.onTop.look(in: s.model).isOn, true)
        ProcessCommand.onTop.run(in: s.model)
        XCTAssertEqual(s.window.level, .normal)
        XCTAssertEqual(s.kept.map(\.isOnTop), [true, false])

        // Kept: the next window has it from the start.
        s.w.window?.close()
        let make = s.w.makeModel
        s.w.makeModel = {
            let model = make()
            model.frame.change { $0.isOnTop = true }
            return model
        }
        s.w.show()
        XCTAssertEqual(s.w.window?.level, .floating)
        XCTAssertEqual(s.kept.count, 2, "a closed window keeps nothing any more")
    }

    private var twoTabs: [ProcessTab] { [ProcessTab.processes, ProcessTab(name: "Second") { _ in AnyView(Text("second")) },
                           ProcessTab(name: "Third") { _ in AnyView(Text("third")) }] }

    func testTheTabs() async throws {
        let one = try await stage(tabs: [.processes])
        XCTAssertEqual(one.strip("Tabs")?.buttons.map(\.title), ["Processes"], "one tab is shown too")
        one.window.sendEvent(try one.key(48, "\t", .control))
        XCTAssertEqual(one.kept, [], "and there is nowhere to go")

        let s = try await stage(tabs: twoTabs)
        s.frame.change { $0.tab = "Of a newer version" }
        await s.settle()
        XCTAssertEqual(s.frame.tab.name, "Processes")
        XCTAssertTrue(s.table != nil)
        XCTAssertEqual(s.button("Processes")?.item.isOn, true)
        for wanted in ["Second", "Third", "Processes"] {
            s.window.sendEvent(try s.key(48, "\t", .control))
            XCTAssertEqual(s.frame.tab.name, wanted)
        }
        s.window.sendEvent(try s.key(48, "\u{19}", [.control, .shift]))
        XCTAssertEqual(s.frame.tab.name, "Third")
        s.button("Second")?.performClick(nil)
        await s.settle()
        XCTAssertEqual(s.kept.last?.tab, "Second")
        XCTAssertTrue(s.table == nil)
        XCTAssertEqual(s.button("Second")?.item.isOn, true)
    }

    // MARK: the order of the tabs (#3543)

    private func mouse(_ s: Stage, _ type: NSEvent.EventType, _ x: CGFloat, _ button: NSView) throws -> NSEvent {
        let middle = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: middle.y), modifierFlags: [], timestamp: 0, windowNumber: s.window.windowNumber,
                                                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    private func middle(_ button: NSView) -> CGFloat { button.convert(NSPoint(x: button.bounds.midX, y: 0), to: nil).x }
    /// As they stand in the row, from the left.
    private func standing(_ strip: ProcessStripView) -> [String] {
        strip.layoutSubtreeIfNeeded()
        return strip.buttons.sorted { $0.frame.minX < $1.frame.minX }.map(\.title)
    }

    func testAClickIsNoDragAndADragPutsTheTabElsewhere() async throws {
        let s = try await stage(tabs: twoTabs)
        var strip = try XCTUnwrap(s.strip("Tabs"))
        let second = try XCTUnwrap(s.button("Second")), at = middle(second)
        second.mouseDown(with: try mouse(s, .leftMouseDown, at, second))
        second.mouseDragged(with: try mouse(s, .leftMouseDragged, at + 3, second))
        XCTAssertEqual(strip.drag?.isMoving, false, "a hand that trembles")
        second.mouseUp(with: try mouse(s, .leftMouseUp, at + 3, second))
        await s.settle()
        XCTAssertEqual(s.frame.tab.name, "Second", "a click chooses")
        XCTAssertEqual(s.frame.settings.tabOrder, [])
        XCTAssertTrue(strip.drag == nil)

        let first = try XCTUnwrap(s.button("Processes")), from = middle(first), third = try XCTUnwrap(s.button("Third")), to = middle(third) + 40
        first.mouseDown(with: try mouse(s, .leftMouseDown, from, first))
        first.mouseDragged(with: try mouse(s, .leftMouseDragged, to, first))
        XCTAssertEqual(standing(strip), ["Second", "Third", "Processes"], "the others make room")
        XCTAssertTrue(first.isLifted)
        XCTAssertEqual(s.frame.settings.tabOrder, [], "not before it is let go")
        s.window.sendEvent(try s.key(53, "\u{1b}"))
        XCTAssertEqual(standing(strip), ["Processes", "Second", "Third"], "Escape puts all back")
        XCTAssertFalse(first.isLifted)
        first.mouseDragged(with: try mouse(s, .leftMouseDragged, to, first))
        first.mouseUp(with: try mouse(s, .leftMouseUp, to, first))
        XCTAssertEqual(s.frame.settings.tabOrder, [])
        XCTAssertEqual(s.frame.tab.name, "Second", "and it is no click")

        // A question that comes meanwhile ends the drag.
        first.mouseDown(with: try mouse(s, .leftMouseDown, from, first))
        first.mouseDragged(with: try mouse(s, .leftMouseDragged, to, first))
        s.model.choice.openColours()
        first.mouseUp(with: try mouse(s, .leftMouseUp, to, first))
        XCTAssertEqual(s.frame.settings.tabOrder, [])
        s.model.choice.close()
        await s.settle()

        strip = try XCTUnwrap(s.strip("Tabs"))
        let again = try XCTUnwrap(s.button("Processes"))
        again.mouseDown(with: try mouse(s, .leftMouseDown, from, again))
        again.mouseDragged(with: try mouse(s, .leftMouseDragged, from + 20, again))
        again.mouseUp(with: try mouse(s, .leftMouseUp, to, again))
        await s.settle()
        XCTAssertEqual(s.kept.last?.tabOrder, ["Second", "Third", "Processes"], "kept at once")
        XCTAssertEqual(strip.buttons.map(\.title), ["Second", "Third", "Processes"])
        XCTAssertEqual(standing(strip), ["Second", "Third", "Processes"])
        XCTAssertEqual(s.feed.said.last, "Processes, 3 of 3")
        XCTAssertEqual(s.frame.tab.name, "Second", "the open one stays open")
        for wanted in ["Third", "Processes", "Second"] {
            s.window.sendEvent(try s.key(48, "\t", .control))
            XCTAssertEqual(s.frame.tab.name, wanted, "Control-Tab goes as they stand")
        }
    }

    func testTheMenuOfATabAndVoiceOverMoveItToo() async throws {
        let s = try await stage(tabs: twoTabs), strip = try XCTUnwrap(s.strip("Tabs"))
        func menu(_ title: String) throws -> NSMenu {
            let button = try XCTUnwrap(s.button(title))
            return try XCTUnwrap(strip.menu(for: try mouse(s, .rightMouseDown, middle(button), button)))
        }
        func enabled(_ title: String) throws -> [Bool] { try menu(title).items.filter { !$0.isSeparatorItem }.map(\.isEnabled) }
        XCTAssertEqual(try menu("Second").items.map(\.title), ["Move Left", "Move Right", "", "Usual Order"])
        XCTAssertEqual(try enabled("Processes"), [false, true, false])
        XCTAssertEqual(try enabled("Third"), [true, false, false])
        press(item("Move Left", try menu("Second")))
        await s.settle()
        XCTAssertEqual(strip.buttons.map(\.title), ["Second", "Processes", "Third"])
        XCTAssertEqual(s.feed.said.last, "Second, 1 of 3")
        XCTAssertEqual(s.frame.tab.name, "Processes", "nobody chose another one")
        XCTAssertEqual(try enabled("Second"), [false, true, true])
        let actions = try XCTUnwrap(s.button("Third")?.accessibilityCustomActions())
        XCTAssertEqual(actions.map(\.name), ["Move Left", "Move Right", "Usual Order"])
        XCTAssertEqual(actions.first?.handler?(), true)
        await s.settle()
        XCTAssertEqual(strip.buttons.map(\.title), ["Second", "Third", "Processes"])
        press(item("Usual Order", try menu("Third")))
        await s.settle()
        XCTAssertEqual(strip.buttons.map(\.title), ["Processes", "Second", "Third"])
        XCTAssertEqual(s.kept.last?.tabOrder, [])
        s.model.choice.openColours()
        let button = try XCTUnwrap(s.button("Second"))
        XCTAssertTrue(strip.menu(for: try mouse(s, .rightMouseDown, middle(button), button)) == nil, "nothing under a panel")
    }

    func testTheOrderThatWasKept() {
        let usual = ["A", "B", "C"]
        XCTAssertEqual(ProcessTabOrder.shown(usual, []), usual)
        XCTAssertEqual(ProcessTabOrder.shown(usual, ["C", "A", "B"]), ["C", "A", "B"])
        XCTAssertEqual(ProcessTabOrder.shown(usual, ["X", "C", "Y", "A", "B"]), ["C", "A", "B"], "no tab is hidden by a name that is none")
        XCTAssertEqual(ProcessTabOrder.shown(usual, ["C", "C", "A", "C", "B"]), ["C", "A", "B"])
        XCTAssertEqual(ProcessTabOrder.shown(usual, ["C", "A"]), ["C", "A", "B"], "a new one stands behind the one it follows")
        XCTAssertEqual(ProcessTabOrder.shown(usual, ["C", "B"]), ["A", "C", "B"])
        XCTAssertEqual(ProcessTabOrder.shown(usual, ["X"]), usual)
        XCTAssertEqual(ProcessTabOrder.moved("C", to: 0, usual, ["A", "X", "B"]), ["C", "X", "A", "B"], "another version keeps its own")
        XCTAssertEqual(ProcessTabOrder.moved("C", to: 2, usual, ["C", "A", "B"]), [], "back at the usual order nothing is kept")
        XCTAssertTrue(ProcessTabOrder.moved("C", to: 2, usual, []) == nil)
        XCTAssertTrue(ProcessTabOrder.moved("C", to: 3, usual, []) == nil)
        XCTAssertTrue(ProcessTabOrder.moved("X", to: 0, usual, []) == nil)

        let key = "processInspectorTabOrder", before = Preferences.defaults.object(forKey: key)
        defer { Preferences.defaults.set(before, forKey: key) }
        for (stored, wanted) in [(nil, []), ("C", []), ([1, 2], []), (["C", "C", "A"], ["C", "A"]), (["X", "B"], ["X", "B"])] as [(Any?, [String])] {
            Preferences.defaults.set(stored, forKey: key)
            XCTAssertEqual(Preferences.processInspectorFrame.tabOrder, wanted)
            Preferences.processInspectorFrame = Preferences.processInspectorFrame
            XCTAssertEqual(Preferences.processInspectorFrame.tabOrder, wanted, "and once more")
        }
    }

    func testWhereADraggedTabStands() {
        let widths: [CGFloat] = [80, 60, 100]
        func place(_ from: Int, _ by: CGFloat) -> Int { ProcessTabDrag.place(from: from, by: by, widths: widths) }
        XCTAssertEqual([place(0, 30), place(0, 31), place(0, 110), place(0, 111), place(0, 9_999)], [0, 1, 1, 2, 2])
        XCTAssertEqual([place(2, -30), place(2, -31), place(2, -100), place(2, -101), place(2, -9_999)], [2, 1, 1, 0, 0])
        XCTAssertEqual([place(1, 0), place(3, 5)], [1, 3])
        XCTAssertEqual(ProcessTabDrag.lefts(from: 0, by: 31, widths: widths), [31, 0, 140])
        XCTAssertEqual(ProcessTabDrag.lefts(from: 0, by: 9_999, widths: widths), [160, 0, 60], "it stays in the row")
        XCTAssertEqual(ProcessTabDrag.lefts(from: 2, by: -9_999, widths: widths), [100, 180, 0])
    }

    // MARK: the warnings (#3543)

    func testTheSwitchOfTheWarningsSaysOnceWhatIsStillAsked() async throws {
        let s = try await stage()
        func entry() throws -> NSMenuItem {
            try XCTUnwrap(ProcessMenu.menu(try XCTUnwrap(ProcessMenu.all.first { $0.name == "System" }).entries, in: s.model).items.first { $0.title == ProcessEndRule.title })
        }
        XCTAssertEqual(try entry().state, .on)
        XCTAssertTrue(s.model.actions.asks())
        press(try entry())
        XCTAssertEqual(s.kept.map(\.asksToEnd), [false])
        XCTAssertFalse(s.model.actions.asks())
        XCTAssertEqual(s.frame.services.actions.notes.map(\.text), [ProcessEndRule.stillAsked])
        XCTAssertEqual(try entry().state, .off)
        press(try entry())
        XCTAssertEqual(s.kept.map(\.asksToEnd), [false, true])
        XCTAssertEqual(s.frame.services.actions.notes.map(\.text), [])
    }

    func testTheSettingsAreKeptAndRubbishIsTheUsual() {
        let keys = ["processInspectorToolbar", "processInspectorStatusBar", "processInspectorOnTop", "processInspectorTab", "processInspectorGraphsOff",
                    "processInspectorHides", "processInspectorScrollsToNew", "processInspectorStatusFields", "processInspectorToolLabels", "processInspectorOpacity",
                    "processInspectorSortsChildren", "processInspectorSortsRoots", "processInspectorFoldsAtStart", "processInspectorSumsClosed", "processInspectorClassicGraphs", "processInspectorGraphsOn", "processInspectorSearchBox", "processInspectorStartsInSearch",
                    "processInspectorTipsArguments", "processInspectorAsksToEnd", "processInspectorMarkSeconds", "processInspectorBoldKinds",
                    "processInspectorGraphText", "processInspectorGraphPeak", "processInspectorGraphFixed", "processInspectorHeaderTotals"]
        let before = keys.map { Preferences.defaults.object(forKey: $0) }
        defer { for (key, value) in zip(keys, before) { Preferences.defaults.set(value, forKey: key) } }
        for key in keys { Preferences.defaults.removeObject(forKey: key) }
        XCTAssertEqual(Preferences.processInspectorFrame, .init())
        for key in keys { Preferences.defaults.set(["x"], forKey: key) }
        XCTAssertEqual(Preferences.processInspectorFrame, .init())
        let other = ProcessFrame.Settings(showsToolbar: false, showsStatusBar: false, isOnTop: true, tab: "Second", graphsOff: ["Disk"], graphsOn: ["GPU"],
                                          hides: [.others], scrollsToNew: true, fields: [], toolLabels: .all, opacity: 40,
                                          sortsChildren: true, sortsRoots: true, foldsAtStart: true, sumsClosed: false, hasClassicGraphs: true, hasSearchBox: false, startsInSearch: true, tipsArguments: true,
                                          asksToEnd: false, markSeconds: 5, boldKinds: [.root, .new],
                                          graphsHaveText: false, graphsHavePeak: false, graphsAreFixed: true, hasHeaderTotals: false)
        defer { ProcessGraphStyle.take(.init()); ProcessMarkTime.set(1) }
        Preferences.processInspectorFrame = other
        let model = ProcessInspectorWindow().makeModel()            // the app's own; never started
        XCTAssertEqual(model.frame.settings, other)
        XCTAssertTrue(ProcessGraphStyle.isClassic, "from the first graph on")
        XCTAssertEqual(ProcessGraphStyle.shown, .init(hasText: false, hasPeak: false, isFixed: true), "#3569")
        XCTAssertEqual(ProcessMarkTime.now, .seconds(5))
        model.frame.change { $0.showsToolbar = true }
        XCTAssertTrue(Preferences.processInspectorFrame.showsToolbar)
        model.stop()
        model.frame.change { $0.showsToolbar = false }
        XCTAssertTrue(Preferences.processInspectorFrame.showsToolbar)
    }

    // MARK: the numbers

    private func texts(_ s: Stage) -> [String] {
        ProcessStatusBar.fields(s.frame.numbers, selected: s.model.actions.selection.count).map(\.text)
    }

    func testADashFirstThenTheNumbersAndADashForAFailedOne() async throws {
        let empty = ProcessStatusNumbers()
        XCTAssertEqual(ProcessStatusBar.fields(empty, selected: 0).map(\.text),
                       ["CPU usage: \u{2013}", "Physical memory: \u{2013}", "Free memory: \u{2013}", "Processes: \u{2013}"])
        let s = try await stage()
        XCTAssertEqual(texts(s), ["CPU usage: \u{2013}", "Physical memory: 9.0 GB (56.25%)", "Free memory: 7.0 GB (43.75%)", "Processes: 3"])
        await s.next()
        XCTAssertEqual(texts(s).first, "CPU usage: 4.21%")
        s.select([0, 1])
        XCTAssertEqual(texts(s).last, "Selected: 2")
        s.mac.load = .nan
        await s.next()
        XCTAssertEqual(texts(s).prefix(2), ["CPU usage: \u{2013}", "Physical memory: 9.0 GB (56.25%)"])
        s.mac.fails = true
        await s.next()
        XCTAssertEqual(texts(s).prefix(3), ["CPU usage: \u{2013}", "Physical memory: \u{2013}", "Free memory: \u{2013}"])
        XCTAssertEqual(ProcessStatusBar.fields(empty, selected: 1, less: 2).map(\.id), ["cpu", "used", "selected"], "narrow")
        XCTAssertEqual(s.mac.asked, [4, 4, 4], "once with each reading, for the header and the status bar together")
    }

    func testPausedCoveredOrHiddenTheNumbersAreNotRead() async throws {
        let s = try await stage(columns: [.name, .pid])         // no header asks for them
        await s.next()
        s.model.togglePause()
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(s.mac.asked, [2, 2, 0])
        XCTAssertEqual(texts(s).first, "CPU usage: 4.21%", "the last ones stay, as the rows do")
        s.mac.pass()
        s.model.togglePause()
        await eventually("goes on") { s.mac.asked == [3, 3, 0] && s.feed.waits.count == 3 }
        s.model.isCovered = true
        await s.next()
        XCTAssertEqual(s.feed.reads, 4)
        XCTAssertEqual(s.mac.asked, [3, 3, 0], "the table is read slowly, the numbers not at all")
        XCTAssertEqual(texts(s).first, "CPU usage: 4.21%")
        s.mac.pass()
        s.model.isCovered = false
        await eventually("seen again") { s.mac.asked == [4, 4, 0] && s.feed.waits.count == 5 }
        ProcessCommand.statusBar.run(in: s.model)
        await s.next()
        XCTAssertEqual(s.mac.asked, [4, 4, 0], "hidden it asks for none")
        XCTAssertEqual(texts(s).first, "CPU usage: \u{2013}", "and shown again it does not begin with old ones")
    }

    func testClosedDuringAReadingOfTheNumbers() async throws {
        let s = try await stage(), frame = s.frame, gate = DispatchSemaphore(value: 0)
        s.mac.gate = gate
        defer { s.mac.gate = nil; gate.signal() }
        s.mac.pass()
        s.feed.go()
        await eventually("reading") { s.mac.asked == [2, 2, 2] }
        s.w.window?.close()
        s.mac.gate = nil
        gate.signal()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(frame.numbers.mac, ProcessTotals())
        XCTAssertTrue(frame.numbers.processes == nil)
        XCTAssertEqual(s.feed.waits.count, 1)
        XCTAssertEqual(s.mac.asked, [2, 2, 2])
    }

    // MARK: look

    func testNoTextIsCutAtTheSmallestAndTheLargestSize() {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [Preferences.uiScaleRange.lowerBound, 1, Preferences.uiScaleRange.upperBound] {
            ThemeRuntime.scale = CGFloat(size)
            let look = ProcessTableLook(generation: 1), strip = ProcessStripLook(generation: 1)
            for font in [look.font, look.digits, look.slanted, look.slantedDigits] {
                let label = NSTextField(labelWithString: "Agjy|\u{C5}\u{419}")
                label.font = font
                XCTAssertLessThanOrEqual(label.intrinsicContentSize.height, look.rowHeight, "\(size)")
            }
            XCTAssertLessThan(look.icon, look.rowHeight)
            let text = ("Agjy|\u{C5}" as NSString).size(withAttributes: [.font: strip.font]).height
            for kind in [ProcessStripView.Kind.menus, .tools, .tabs] { XCTAssertLessThanOrEqual(text, strip.height(kind), "\(size)") }
        }
    }

    /// The whole view, hosted, at the smallest size: the rows stand under each other and the table has all the rest.
    func testTheWholeViewWithAndWithoutReduceMotion() async throws {
        for still in [false, true] {
            let feed = ProcessFeed(rows), model = feed.model()
            let host = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, still))
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 360), styleMask: [.borderless], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            win.contentView = host
            defer { model.stop(); win.contentView = nil }
            model.start()
            await eventually("first") { feed.waits.count == 1 }
            func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] { (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) } }
            func settle() async { for _ in 0..<6 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) } }
            func height() -> CGFloat { views(ProcessNSTableView.self, in: host).first?.enclosingScrollView?.frame.height ?? 0 }
            await settle()
            let tops = views(ProcessStripView.self, in: host).map { $0.convert($0.bounds, to: nil).maxY }
            XCTAssertEqual(tops.count, 3)
            XCTAssertEqual(tops, tops.sorted(by: >), "menus, toolbar, tabs")
            let before = height()
            XCTAssertEqual(before, 360 - sz(22 + 26 + 23 + 20), accuracy: 3)
            ProcessCommand.statusBar.run(in: model)
            ProcessCommand.toolbar.run(in: model)
            await settle()
            XCTAssertEqual(height(), before + sz(26 + 20), accuracy: 3)
        }
    }

    func testARefreshLeavesTheRowsAloneAndANewSizeChangesThemInPlace() async throws {
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        let s = try await stage(), button = try XCTUnwrap(s.button("Refresh")), strip = try XCTUnwrap(s.strip("Toolbar"))
        let drawn = StableMenuProbe.bodies[ProcessSearchField.menuID, default: 0]
        await s.next()
        XCTAssertTrue(s.button("Refresh") === button)
        XCTAssertEqual(StableMenuProbe.bodies[ProcessSearchField.menuID, default: 0], drawn)
        let width = button.fullWidth
        ThemeRuntime.scale = scale * 1.4
        strip.show(strip.items, 99)
        XCTAssertTrue(strip.buttons.first === button)
        XCTAssertGreaterThan(button.fullWidth, width * 1.2)
    }

    func testEveryControlHasANameATooltipAndItsSymbol() async throws {
        let s = try await stage()
        for strip in s.views(ProcessStripView.self) {
            for button in strip.buttons + [strip.more] {
                XCTAssertFalse((button.accessibilityLabel() ?? "").isEmpty)
                XCTAssertFalse((button.toolTip ?? "").isEmpty, button.title)
                if let symbol = button.item.symbol { XCTAssertTrue(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, symbol) }
            }
        }
    }
}
