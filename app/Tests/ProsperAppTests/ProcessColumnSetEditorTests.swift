import AppKit
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

/// #3238: the sets of columns are renamed and put in order in a panel, and every other list of the Process Inspector has its own.
@MainActor
final class ProcessColumnSetEditorTests: XCTestCase {
    private func sets(_ names: [String]) -> [ProcessColumnSet] { names.map { ProcessColumnSet(name: $0, stored: ["cpu", "from-the-future"]) } }

    private func editor(_ names: [String], _ kept: @escaping ([ProcessColumnSet]) -> Void = { _ in }) -> ProcessSetEditor {
        let editor = ProcessSetEditor(ProcessSetBook(sets(names), keep: kept))
        editor.open(.sets)
        return editor
    }

    func testANameIsChangedOrRefusedWithTheSentenceOfAdding() {
        var kept: [[ProcessColumnSet]] = []
        let e = editor(["One", "Two"]) { kept.append($0) }
        for (text, why) in [("  ", "A set needs a name."), (String(repeating: "x", count: 61), "A name has at most 60 characters."),
                            ("t\u{57}o", "There is a set \u{201C}Two\u{201D} already.")] {
            XCTAssertFalse(e.rename("One", to: text))
            XCTAssertEqual(e.note, why)
        }
        XCTAssertEqual(kept, [])
        XCTAssertTrue(e.rename("One", to: " ONE "), "another case of its own name")
        XCTAssertEqual(e.sets.map(\.name), ["ONE", "Two"])
        XCTAssertEqual(e.sets.first?.stored, ["cpu", "from-the-future"])
        XCTAssertTrue(e.note == nil)
        XCTAssertEqual(e.picked, "ONE")
        XCTAssertEqual(kept.count, 1)
        XCTAssertTrue(e.rename("Gone", to: "Two"), "another window has removed it: there is nothing to refuse")
        XCTAssertEqual(kept.count, 1)
    }

    func testTheOrderAndUndo() {
        var said: [String] = []
        let names = (1...40).map { "Set \($0)" }, e = editor(names)
        e.announce = { said.append($0) }
        XCTAssertEqual(e.picked, "Set 1")
        XCTAssertTrue(e.step(-1) == nil)
        e.move(by: 1)
        XCTAssertEqual(e.sets.prefix(3).map(\.name), ["Set 2", "Set 1", "Set 3"])
        e.move("Set 1", to: 39)
        XCTAssertEqual(e.sets.last?.name, "Set 1")
        XCTAssertTrue(e.step(1) == nil)
        XCTAssertEqual(said, ["Set 1, 2 of 40", "Set 1, 40 of 40"])
        e.removePicked()
        XCTAssertEqual(e.sets.count, 39)
        XCTAssertEqual(e.picked, "Set 40")
        XCTAssertTrue(e.canUndo)
        e.undo()
        XCTAssertEqual(e.sets.map(\.name), names)
        XCTAssertFalse(e.canUndo)
        e.close()
        e.move("Set 1", to: 5)
        XCTAssertEqual(e.sets.map(\.name), names, "no panel, no change")
    }

    func testTwoWindowsHaveTheSameSetsAndUndoLeavesThoseOfTheOther() {
        let book = ProcessSetBook(sets(["One", "Two"])), first = ProcessSetEditor(book), second = ProcessSetEditor(book)
        first.open(.sets)
        second.open(.sets)
        first.move("Two", to: 0)
        XCTAssertEqual(second.menu(isOn: { _ in false }, show: { _ in }).submenu?.items.map(\.title),
                       ["Two", "One", "", "Save as Set\u{2026}", "Edit Sets\u{2026}", "Remove Set"])
        second.rename("One", to: "Mine")
        XCTAssertFalse(first.canUndo, "it would take back what the other window did")
        XCTAssertTrue(second.canUndo)
        second.undo()
        XCTAssertEqual(first.sets.map(\.name), ["Two", "One"])
    }

    /// The kept sets, in scratch defaults: of the main list, the others, and what is broken.
    func testEachListKeepsItsOwnAndADamagedOneIsNone() {
        let key = "processInspectorListSets", main = "processInspectorColumnSets"
        let before = [key, main].map { Preferences.defaults.object(forKey: $0) }
        defer { for (key, value) in zip([key, main], before) { Preferences.defaults.set(value, forKey: key) } }
        Preferences.defaults.removeObject(forKey: key)
        Preferences.processInspectorColumnSets = sets(["Of the main list"])
        do {
            let e = ProcessSetEditor(.live("test.a")), other = ProcessSetEditor(.live("test.a")), b = ProcessSetEditor(.live("test.b"))
            XCTAssertTrue(e.book === other.book)
            XCTAssertEqual(e.sets, [], "an older Prosper kept none")
            var look = ProcessColumnSetLook()
            (look.widths, look.sort, look.ascending) = (["path": 210], "path", true)
            e.now = { ProcessColumnSet(name: "", stored: ["path"], look: look) }
            for name in ["One", "Two"] {
                e.open(.naming)
                e.type(name)
                e.save()
            }
            e.open(.sets)
            e.move("Two", to: 0)
            XCTAssertEqual(other.sets.map(\.name), ["Two", "One"])
            XCTAssertEqual(b.sets, [])
        }
        let again = ProcessSetBook.live("test.a")
        XCTAssertEqual(again.sets.map(\.name), ["Two", "One"], "the order after a restart")
        XCTAssertEqual(again.sets.first?.look?.widths, ["path": 210])
        XCTAssertEqual(Preferences.processInspectorColumnSets.map(\.name), ["Of the main list"])
        Preferences.keepProcessInspectorSets(of: "test.a", [])
        XCTAssertEqual(Preferences.processInspectorSets(of: "test.a"), [])
        for damaged in ["x", 5, ["test.c": "x"], ["test.c": [5, ["name": 7]] as [Any]]] as [Any] {
            Preferences.defaults.set(damaged, forKey: key)
            XCTAssertEqual(Preferences.processInspectorSets(of: "test.c"), [])
        }
    }

    // MARK: the other lists

    private static let columns = ["name", "path", "size"].map { PlainListColumn(id: $0, title: $0.capitalized, hint: "", width: 90, isUsual: $0 != "size") }

    func testASetOfAnotherListHasItsColumnsWidthsAndOrder() {
        var kept = PlainListLayout(), old = PlainListLayout(), now = PlainListLayout()
        (old.shown, old.widths, old.sort) = (["name", "size"], ["size": 120, "path": 300], .init(column: "size", ascending: false))
        (now.shown, now.widths) = (["name", "path"], ["name": 50, "path": 300, "size": 40])
        let first = PlainList(name: "test", columns: Self.columns, layout: old), list = PlainList(name: "test", columns: Self.columns, layout: now, keep: { kept = $0 })
        let book = ProcessSetBook()
        first.sets.use(book)
        list.sets.use(book)
        first.sets.open(.naming)
        first.sets.type("Sizes")
        first.sets.save()
        let set = list.sets.sets.first
        XCTAssertEqual(set?.stored, ["name", "size"])
        XCTAssertEqual(set?.look?.widths, ["size": 120], "only of its own columns")
        guard let set else { return }
        XCTAssertFalse(list.isShown(set))
        list.show(set)
        XCTAssertTrue(list.isShown(set))
        XCTAssertEqual(list.shownColumns.map(\.id), ["name", "size"])
        XCTAssertEqual(kept.widths, ["path": 300, "size": 120], "the usual width where the set has none")
        XCTAssertEqual(kept.sort, .init(column: "size", ascending: false))
        // What is left of a set whose columns are gone.
        list.show(ProcessColumnSet(name: "Old", stored: ["gone", "path"]))
        XCTAssertTrue(list.shownColumns.map(\.id).contains("path"))
        XCTAssertTrue(kept.sort == nil, "that column is not shown any more")
        list.show(ProcessColumnSet(name: "Older", stored: ["gone"]))
        XCTAssertEqual(list.shownColumns.map(\.id), ["name", "path"], "the usual ones")
    }

    @MainActor private final class Stage {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 460), styleMask: [.borderless], backing: .buffered, defer: true)
        let list: PlainList
        init(_ names: [String]) {
            list = PlainList(name: "test", columns: ProcessColumnSetEditorTests.columns)
            list.sets.use(ProcessSetBook(names.map { ProcessColumnSet(name: $0, stored: ["name"]) }))
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: PlainListView(list: list, instead: nil, status: "").overlay { ProcessSetLayers(lists: [list]) }
                .environment(\._accessibilityReduceMotion, true))
        }
        func settle() async {
            for _ in 0..<6 {
                window.contentView?.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        func views<V: NSView>(_ type: V.Type, in view: NSView? = nil) -> [V] {
            guard let view = view ?? window.contentView else { return [] }
            return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        var table: ProcessPickTable? { views(ProcessPickTable.self).first }
        var names: [String] {
            table.map { table in (0..<table.numberOfRows).compactMap { (table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? ProcessPickCell)?.label.stringValue } } ?? []
        }
        var editing: NSTextView? { (window.firstResponder as? NSTextView).flatMap { ($0.delegate as? NSTextField)?.accessibilityLabel() == "Name of the set" ? $0 : nil } }
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                       characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code))
            if flags.contains(.command) { _ = table?.performKeyEquivalent(with: event) } else { table?.keyDown(with: event) }
        }
        func write(_ text: String) {
            editing?.selectAll(nil)
            editing?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    /// In the panel over a list, by keys only.
    func testThePanelRenamesInPlaceAndMovesByKeys() async throws {
        let s = Stage(["One", "Two", "Three"])
        addTeardownBlock { @MainActor in s.window.contentView = nil }
        await s.settle()
        s.list.sets.open(.sets)
        await eventually("the panel") { s.window.contentView?.layoutSubtreeIfNeeded(); return s.table?.numberOfRows == 3 }
        s.window.makeFirstResponder(s.table)
        try s.press(125, .command)
        await s.settle()
        XCTAssertEqual(s.names, ["Two", "One", "Three"])
        try s.press(36)
        await eventually("the name can be changed") { s.window.contentView?.layoutSubtreeIfNeeded(); return s.editing != nil }
        s.write("two")
        s.editing?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(s.list.sets.note, "There is a set \u{201C}Two\u{201D} already.")
        await s.settle()
        XCTAssertEqual(s.editing?.string, "two", "refused: it stays to be put right")
        s.write("Mine")
        s.editing?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await s.settle()
        XCTAssertEqual(s.names, ["Two", "Mine", "Three"])
        XCTAssertTrue(s.window.firstResponder === s.table, "the list has the keys again")
        try s.press(36)
        await eventually("again") { s.window.contentView?.layoutSubtreeIfNeeded(); return s.editing != nil }
        s.write("Other")
        s.editing?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        await s.settle()
        XCTAssertEqual(s.names, ["Two", "Mine", "Three"], "Escape leaves it")
        XCTAssertTrue(s.list.sets.panel == .sets, "and the panel open")
        // A press on a button takes no keys: what is being typed is kept before the panel goes.
        try s.press(36)
        await eventually("once more") { s.window.contentView?.layoutSubtreeIfNeeded(); return s.editing != nil }
        s.write("Kept")
        _ = s.views(ProcessPanelButtonView.self).first { $0.accessibilityLabel() == "Done" }?.accessibilityPerformPress()
        await s.settle()
        XCTAssertTrue(s.table == nil && s.list.sets.panel == nil)
        XCTAssertEqual(s.list.sets.sets.map(\.name), ["Two", "Kept", "Three"])
    }

    func testDraggingPutsThemInOrder() async throws {
        let s = Stage(["One", "Two", "Three"])
        addTeardownBlock { @MainActor in s.window.contentView = nil }
        await s.settle()
        s.list.sets.open(.sets)
        await eventually("the panel") { s.window.contentView?.layoutSubtreeIfNeeded(); return s.table?.numberOfRows == 3 }
        let table = try XCTUnwrap(s.table), source = try XCTUnwrap(table.dataSource), board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func drag(_ from: Int, _ to: Int) -> Bool {
            guard let item = source.tableView?(table, pasteboardWriterForRow: from) else { return false }
            board.clearContents()
            board.writeObjects([item])
            let drag = RowDrag(board, from: table)
            guard source.tableView?(table, validateDrop: drag, proposedRow: to, proposedDropOperation: .above) == .move else { return false }
            return source.tableView?(table, acceptDrop: drag, row: to, dropOperation: .above) ?? false
        }
        XCTAssertTrue(drag(0, 3))
        XCTAssertEqual(s.list.sets.sets.map(\.name), ["Two", "Three", "One"])
        await s.settle()
        XCTAssertTrue(drag(2, 0), "also to the first place")
        XCTAssertEqual(s.list.sets.sets.map(\.name), ["One", "Two", "Three"])
    }

    func testTheMainWindowShowsThePanelForTheListOfAnotherTab() {
        let model = ProcessFeed().model()
        addTeardownBlock { @MainActor in model.stop() }
        let services = model.frame.services
        services.join(model)
        services.list.sets.open(.naming)
        XCTAssertTrue(model.choice.panel == .naming)
        XCTAssertTrue(model.choice.editor === services.list.sets)
        services.list.sets.type("Mine")
        services.list.sets.save()
        XCTAssertTrue(model.choice.panel == nil)
        XCTAssertEqual(services.list.sets.sets.map(\.name), ["Mine"])
        XCTAssertEqual(model.choice.sets, [])
        model.choice.openChooser()
        services.list.sets.open(.sets)
        XCTAssertTrue(services.list.sets.panel == nil, "one panel at a time")
        model.choice.editSets()
        XCTAssertTrue(model.choice.panel == .sets && model.choice.editor === model.choice.ownSets)
    }
}
