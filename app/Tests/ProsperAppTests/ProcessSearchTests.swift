import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3023: the search of the Process Inspector over its life: typed, refreshed, ended, closed. Every process is made up.
@MainActor
final class ProcessSearchTests: XCTestCase {
    /// 1 > 2 > 3, 4
    private let family = [fakeProcess(1, name: "launcher"), fakeProcess(2, parent: 1, name: "shell"),
                          fakeProcess(3, parent: 2, name: "worker"), fakeProcess(4, name: "other")]

    private func started(_ rows: [ProcessRow]) async -> (ProcessFeed, ProcessInspectorModel) {
        let feed = ProcessFeed(rows), model = feed.model()
        addTeardownBlock { @MainActor in model.stop() }
        model.start()
        await eventually("first") { feed.waits.count == 1 }
        return (feed, model)
    }
    private func pids(_ model: ProcessInspectorModel) -> [Int32] { model.rows.map(\.id.pid) }

    // MARK: the model

    func testTheCountSaysHowManyAreHidden() async {
        let (_, model) = await started(family)
        XCTAssertEqual(model.status, RowSearchStatus(), "no search: no count")
        model.type("worker")
        await eventually("found") { self.pids(model) == [1, 2, 3] }
        XCTAssertEqual(model.status.count, "1 of 4 shown", "the dim parents do not count")
        model.toggle(.exclude)
        await eventually("excluded") { model.status.count == "3 of 4 shown" }
        XCTAssertEqual(pids(model), [1, 2, 4])
        model.toggle(.exclude)
        model.type("nothing like it")
        await eventually("empty") { model.status.isEmpty }
        XCTAssertEqual(model.status.count, "0 of 4 shown")
        model.escape()
        XCTAssertEqual(pids(model), [1, 2, 3, 4], "at once")
        XCTAssertEqual(model.status, RowSearchStatus())
    }

    func testABrokenPatternShowsAllAndSaysSo() async {
        let (_, model) = await started(family)
        model.toggle(.regex)
        model.type("wor(")
        await eventually("said") { model.status.problem == .broken }
        XCTAssertEqual(pids(model), [1, 2, 3, 4])
        XCTAssertFalse(model.isSearching)
        model.type("wor(k)")
        await eventually("found") { self.pids(model) == [1, 2, 3] }
        XCTAssertTrue(model.status.problem == nil)
    }

    func testAClosedBranchIsClosedAgainAfterTheSearch() async {
        let (feed, model) = await started(family)
        model.setOpen(family[0].id, false)
        XCTAssertEqual(pids(model), [1, 4])
        model.type("worker")
        await eventually("open for the search") { self.pids(model) == [1, 2, 3] }
        model.setOpen(family[1].id, false)
        XCTAssertEqual(pids(model), [1, 2])
        XCTAssertEqual(model.status.count, "0 of 4 shown")
        XCTAssertFalse(model.status.isEmpty, "its parents are there")
        feed.go()
        await eventually("refreshed") { feed.waits.count == 2 }
        XCTAssertEqual(pids(model), [1, 2])
        model.type("")
        XCTAssertEqual(pids(model), [1, 4])
        model.setOpen(family[0].id, true)
        XCTAssertEqual(pids(model), [1, 2, 3, 4], "closed in the search only")
    }

    func testTypedWhileAReadingRuns() async {
        let feed = ProcessFeed(family), model = feed.model()
        defer { model.stop() }
        feed.held = true
        model.start()
        await eventually("first reading") { feed.running == 1 }
        model.type("worker")
        XCTAssertFalse(model.status.isOn, "nothing is read yet: no count of nothing")
        feed.held = false
        await eventually("searched") { self.pids(model) == [1, 2, 3] }

        feed.held = true
        feed.go()
        await eventually("second reading") { feed.running == 1 }
        model.type("other")
        await eventually("the rows it has, at once") { self.pids(model) == [4] }
        feed.rows = family + [fakeProcess(5, name: "another")]
        feed.held = false
        await eventually("the new rows, the new text") { self.pids(model) == [4, 5] }

        feed.held = true
        feed.go()
        await eventually("third reading") { feed.running == 1 }
        model.type("")
        feed.held = false
        await eventually("read") { feed.waits.count == 3 }
        XCTAssertEqual(pids(model), [1, 2, 3, 4, 5], "a late answer to the old text is not shown")
        XCTAssertFalse(model.isSearching)
    }

    func testTheSearchedProcessEnds() async {
        let (feed, model) = await started(family)
        model.type("worker")
        await eventually("found") { self.pids(model) == [1, 2, 3] }
        feed.rows = family.filter { $0.id.pid != 3 }
        feed.go()
        await eventually("ended") { model.status.isEmpty }
        XCTAssertEqual(model.status.count, "0 of 3 shown")
        XCTAssertEqual(model.search.text, "worker")
        feed.rows = family
        feed.go()
        await eventually("another one") { self.pids(model) == [1, 2, 3] }
    }

    func testStoppedDuringASearch() async {
        let (feed, model) = await started(family)
        model.type("worker")
        model.stop()
        XCTAssertEqual(model.search, RowSearch(), "no text is left")
        model.type("late")
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(model.search, RowSearch())
        XCTAssertEqual(model.rows.count, 0)
        XCTAssertEqual(feed.said, [])
    }

    func testAPatternThatTakesForEverDoesNotHoldTheMainThread() async {
        let (_, model) = await started(family + [fakeProcess(9, name: String(repeating: "a", count: 60) + "!")])
        model.toggle(.regex)
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        model.type("(a+)+$")
        let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        XCTAssertLessThan(spent, RowFinder.limit / 2, "typing only hands it over")
        await eventually("ended") { model.status.problem == .slow }
        XCTAssertEqual(model.rows.count, 5, "nothing is hidden")
    }

    func testTheCountIsSaidOnceTheTypingRestsAndNotAtARefresh() async {
        let (feed, model) = await started(family)
        for text in ["w", "wo", "wor"] { model.type(text) }
        await eventually("said") { !feed.said.isEmpty }
        XCTAssertEqual(feed.said, ["1 of 4 shown"])
        feed.rows = family + [fakeProcess(8, name: "worker 2")]
        feed.go()
        await eventually("refreshed") { model.status.count == "2 of 5 shown" }
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(feed.said.count, 1)
        model.toggle(.regex)
        model.type("(")
        await eventually("said") { feed.said.count == 2 }
        XCTAssertEqual(feed.said.last, "This pattern is not valid. Nothing is hidden.")
        model.type("")
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(feed.said.count, 2)
    }

    // MARK: the window, never ordered in

    private func opened(_ feed: ProcessFeed) async -> ProcessInspectorWindow {
        let w = ProcessInspectorWindow()
        w.present = { _ in }
        w.rememberFrame = { _ in }
        w.isCovered = { _ in false }
        w.makeModel = { feed.model() }
        w.extLive = true
        addTeardownBlock { @MainActor in w.window?.close() }
        w.show()
        let waits = feed.waits.count
        await eventually("read") { feed.waits.count > waits || w.model?.rows.isEmpty == false }
        w.window?.contentView?.layoutSubtreeIfNeeded()
        return w
    }

    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func field(_ win: NSWindow?) -> NSTextField? { views(NSTextField.self, in: win?.contentView).first { $0.isEditable } }

    private func key(_ text: String, _ code: UInt16, in win: NSWindow, ignoring: String? = nil) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: win.windowNumber, context: nil,
                         characters: text, charactersIgnoringModifiers: ignoring ?? text, isARepeat: false, keyCode: code)
    }

    func testTheKeysOfTheField() async throws {
        let w = await opened(ProcessFeed(family))
        let win = try XCTUnwrap(w.window), model = try XCTUnwrap(w.model), field = try XCTUnwrap(self.field(win))
        let table = try XCTUnwrap(views(ProcessNSTableView.self, in: win.contentView).first)
        XCTAssertEqual(field.accessibilityLabel(), "Search processes")
        win.makeFirstResponder(table)
        XCTAssertTrue(win.performKeyEquivalent(with: try XCTUnwrap(key("f", 3, in: win))))
        XCTAssertTrue(field.currentEditor() != nil, "Command-F")
        win.makeFirstResponder(table)
        XCTAssertTrue(win.performKeyEquivalent(with: try XCTUnwrap(key("f", 3, in: win, ignoring: "ф"))), "a Cyrillic layout")
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("worker", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(model.search.text, "worker")
        await eventually("found") { self.pids(model) == [1, 2, 3] }

        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertEqual(model.search.text, "")
        XCTAssertEqual(pids(model), [1, 2, 3, 4])
        await eventually("the field is empty") { win.contentView?.layoutSubtreeIfNeeded(); return field.stringValue.isEmpty }
        XCTAssertTrue(field.currentEditor() != nil, "still in the field")
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(win.firstResponder === table)
        XCTAssertTrue(w.window === win, "the window stays open")

        model.focusField?()
        try XCTUnwrap(field.currentEditor() as? NSTextView).doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertTrue(win.firstResponder === table)
        XCTAssertEqual(table.selectedRow, 0)
    }

    func testClosedAndTurnedOffDuringASearchAndOpenedAgainWithoutAText() async throws {
        let feed = ProcessFeed(family), w = await opened(feed)
        weak var first = w.model
        w.model?.type("worker")
        w.window?.close()
        XCTAssertTrue(w.model == nil)
        await eventually("no model is left") { first == nil }
        w.show()
        await eventually("read again") { w.model?.rows.count == 4 }
        XCTAssertEqual(w.model?.search, RowSearch())
        w.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(self.field(w.window)?.stringValue, "")

        weak var second = w.model
        w.model?.type("worker")
        await eventually("found") { w.model?.rows.count == 3 }
        w.extLive = false
        XCTAssertTrue(w.window == nil)
        await eventually("no model is left") { second == nil }
        XCTAssertEqual(feed.said, [])
    }

    /// The whole view with both values of Reduce Motion: the field, the table under it, the words of an empty result.
    func testTheWholeViewWithAndWithoutReduceMotion() async throws {
        for still in [false, true] {
            let (feed, model) = await started(family)
            let host = NSHostingView(rootView: ProcessInspectorView(model: model).environment(\._accessibilityReduceMotion, still))
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 360), styleMask: [.borderless], backing: .buffered, defer: true)
            win.isReleasedWhenClosed = false
            win.contentView = host
            defer { win.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let field = try XCTUnwrap(self.field(win)), scroll = try XCTUnwrap(views(NSScrollView.self, in: host).first)
            func frames() -> [NSRect] { [field.convert(field.bounds, to: nil), scroll.convert(scroll.bounds, to: nil)] }
            func settle() async { for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) } }
            await settle()
            let before = frames()
            XCTAssertGreaterThan(before[0].minY, before[1].maxY - 1, "the field stands above the table")
            XCTAssertGreaterThan(before[0].width, 100)
            model.type("nothing like it")
            await eventually("empty") { model.status.isEmpty }
            await settle()
            XCTAssertEqual(frames().last, before.last, "the table does not move")
            XCTAssertGreaterThan(frames()[0].width, 100)
            feed.go()
            await eventually("refreshed") { feed.waits.count == 2 }
            XCTAssertEqual(field.stringValue, "nothing like it")
            let drawn = StableMenuProbe.bodies[ProcessSearchField.menuID, default: 0], wide = frames()[0].width
            model.toggle(.exclude)
            await settle()
            XCTAssertGreaterThan(StableMenuProbe.bodies[ProcessSearchField.menuID, default: 0], drawn, "the menu has the new check mark")
            XCTAssertLessThan(frames()[0].width, wide, "and its name stands in the field")
        }
    }

    /// #3094: the name is found as it is shown, and as it is.
    func testANameWithALineBreakIsFoundAsItIsShown() async {
        let (_, model) = await started([fakeProcess(1, name: "a\nb"), fakeProcess(2, name: "other")])
        model.type("a b")
        await eventually("found") { self.pids(model) == [1] }
        model.toggle(.regex)
        model.type("^a\\sb$")
        await eventually("by a pattern") { self.pids(model) == [1] && model.status.isOn }
        XCTAssertTrue(model.status.problem == nil)
    }

    func testTheModesHaveNamesAndAMark() {
        XCTAssertEqual(RowSearch.Mode.allCases.map(\.rawValue), ["Match Case", "Regular Expression", "Fuzzy Match", "Exclude Matches"])
        XCTAssertEqual(ProcessSearchField.spoken([]), "None on")
        XCTAssertEqual(ProcessSearchField.spoken([.exclude, .matchCase]), "Match Case, Exclude Matches")
        XCTAssertEqual(ProcessSearchField.names([.exclude, .regex]), "Regex, Exclude")
        XCTAssertTrue(NSImage(systemSymbolName: "line.3.horizontal.decrease.circle", accessibilityDescription: nil) != nil)
    }

    func testTheTextIsNeverSavedOrLogged() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ProsperApp/ProcessWindow")
        for name in ["RowMatcher", "FlatTree", "ProcessInspectorModel", "ProcessSearchBar", "ProcessTableView", "ProcessColumns"] {
            let text = try String(contentsOf: dir.appendingPathComponent(name + ".swift"), encoding: .utf8)
            for word in ["UserDefaults", "Preferences", "AppStorage", "SceneStorage", "Logger", "Log.", "print(", "autosave", "Pasteboard"] {
                XCTAssertFalse(text.contains(word), "\(name): \(word)")
            }
        }
    }
}
