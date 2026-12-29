import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ProsperApp
@testable import StatsCore

@MainActor private func note(_ path: String, _ arguments: [String]? = nil, _ comment: String = "", _ color: ProcessHighlight? = nil, collapsed: Bool = false, always: Bool = false) -> ProcessNote {
    var note = ProcessNote(.init(path: path, arguments: arguments))
    (note.comment, note.highlight, note.isCollapsed, note.isAlwaysInBackground) = (comment, color?.rawValue, collapsed, always)
    return note
}
@MainActor private func put(_ store: ProcessNoteStore, _ notes: ProcessNote..., file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(store.change { $0.set(notes); return nil }, nil, file: file, line: line)
}
private let secret = ["tool", "--token=hunter2", "two\nlines"]
private let long = String(repeating: "x", count: 2_001)

/// #3171: the entry under the list, without the window. Nothing runs, and nothing is spoken.
@MainActor
final class ProcessNotePanelTests: XCTestCase {
    @MainActor private final class Rig {
        let store: ProcessNoteStore, center = NotificationCenter(), model: ProcessNoteList
        var spoken: [String] = [], kept: [PlainListLayout] = []
        init(_ store: ProcessNoteStore, layout: PlainListLayout = .init()) {
            self.store = store
            final class Box { var add: (PlainListLayout) -> Void = { _ in } }
            let box = Box()
            model = ProcessNoteList(store: store, layout: layout, keep: { box.add($0) }, quitting: center)
            box.add = { [unowned self] in kept.append($0) }
            model.announce = { [unowned self] in spoken.append($0) }
        }
        var list: PlainList { model.list }
        var names: [String] { list.visible.compactMap { $0.cells.first?.text } }
        var name: String? { model.editing.map { ProcessNoteList.name($0.path) } }
        var chosen: [String] { list.visible.filter { list.selection.contains($0.id) }.compactMap { $0.cells.first?.text } }
        func comment(_ name: String) -> String? { store.notes.note(.init(path: "/opt/" + name))?.comment }
        /// As a click does it, and then the moment until the panel has followed.
        func choose(_ names: String...) async {
            list.selection = Set(list.visible.filter { names.contains($0.cells.first?.text ?? "") }.map(\.id))
            await turn()
        }
        func turn() async { for _ in 0..<4 { try? await Task.sleep(for: .milliseconds(2)) } }
    }
    private func three() -> ProcessNoteStore {
        let store = ProcessNoteStore(file: nil)
        put(store, note("/opt/a", nil, "first"), note("/opt/b", nil, "", .blue, collapsed: true), note("/opt/c", nil, "third", .red))
        return store
    }

    func testAnotherRowSavesTheTextAndShowsItsOwn() async throws {
        let r = Rig(three())
        XCTAssertTrue(r.model.editor == nil)
        await r.choose("a")
        let first = try XCTUnwrap(r.model.editor)
        XCTAssertEqual(first.text, "first")
        first.type("first, changed")
        XCTAssertEqual(r.comment("a"), "first")
        await r.choose("c")
        XCTAssertEqual(r.comment("a"), "first, changed")
        XCTAssertEqual(r.model.editor?.text, "third")
        first.type("late")
        await r.turn()
        XCTAssertEqual(r.comment("a"), "first, changed", "the field before has nothing to say any more")
        r.model.editor?.type("third, changed")
        r.model.saveText(of: first)
        XCTAssertEqual(r.comment("c"), "third", "leaving the field before saves nothing of this one")

        await r.choose("a", "c")
        XCTAssertEqual(r.comment("c"), "third, changed")
        XCTAssertTrue(r.model.editor == nil)
        XCTAssertEqual(ProcessNotePanel.instead(r.model.chosenCount), "2 entries chosen")
        await r.choose()
        XCTAssertEqual(ProcessNotePanel.instead(r.model.chosenCount), "Choose one entry to change it")
        await r.choose("b")
        XCTAssertEqual(r.model.editor?.text, "")
        XCTAssertEqual(r.model.entry?.isCollapsed, true)
    }

    func testATextThatCannotBeSavedKeepsItsRow() async throws {
        let r = Rig(three())
        await r.choose("a")
        r.model.editor?.type(long)
        for others in [["c"], ["a", "c"], []] {
            r.list.selection = Set(r.list.visible.filter { others.contains($0.cells.first?.text ?? "") }.map(\.id))
            await r.turn()
            XCTAssertEqual(r.chosen, ["a"], "after \(others)")
            XCTAssertEqual(r.model.editor?.text, long)
            XCTAssertEqual(r.model.editor?.message, ProcessNoteStore.tooLong(2_001))
        }
        XCTAssertEqual(r.spoken.last, ProcessNoteStore.tooLong(2_001))
        XCTAssertTrue(r.model.hasMessage)
        r.model.editor?.type("short")
        await r.choose("c")
        XCTAssertEqual(r.comment("a"), "short")
        XCTAssertEqual(r.name, "c")
        XCTAssertFalse(r.model.hasMessage)
    }

    func testAFileThatCannotBeWrittenKeepsItsRow() async throws {
        let folder = tempDir(), store = ProcessNoteStore(file: folder.appendingPathComponent("notes.json"))
        put(store, note("/opt/a", nil, "one"), note("/opt/b", nil, "two"))
        func turn(_ mode: Int) throws { try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path) }
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let r = Rig(store)
        await r.choose("a")
        r.model.editor?.type("mine")
        try turn(0o500)
        await r.choose("b")
        XCTAssertEqual(r.chosen, ["a"])
        XCTAssertEqual(r.model.editor?.text, "mine")
        XCTAssertEqual(r.model.editor?.message?.hasPrefix("Not saved: "), true)
        r.model.highlightEntry(.red)
        XCTAssertEqual(r.model.said?.hasPrefix("Not saved: "), true)
        XCTAssertTrue(r.model.entry?.highlight == nil)
        try turn(0o700)
        await r.choose("b")
        XCTAssertEqual(r.comment("a"), "mine")
        XCTAssertEqual(r.model.editor?.text, "two")
    }

    func testTheFilterTheOrderAndAChangeWhileTyping() async throws {
        let r = Rig(three())
        await r.choose("a")
        r.model.editor?.type("typed")
        r.list.click("comment")
        put(r.store, note("/opt/c", nil, "changed", .green), note("/opt/0", nil, "new"))
        await r.turn()
        XCTAssertEqual(r.model.editor?.text, "typed")
        XCTAssertEqual(r.comment("a"), "first", "nobody has left the entry")
        // The row goes from the list: saved, and back with the filter.
        r.list.filter = "changed"
        await r.turn()
        XCTAssertEqual(r.names, ["c"])
        XCTAssertEqual(r.comment("a"), "typed")
        XCTAssertTrue(r.model.editor == nil)
        r.list.filter = ""
        await r.turn()
        XCTAssertEqual(r.model.editor?.text, "typed", "it was still chosen")
        // What is typed no longer has the word of the filter: the field stays until the filter is another one.
        r.list.filter = "typed"
        await r.turn()
        r.model.editor?.type("other words")
        XCTAssertTrue(r.model.saveText())
        await r.turn()
        XCTAssertTrue(r.names.isEmpty)
        XCTAssertEqual(r.model.editor?.text, "other words")
        // Too long: the filter goes back to one that has the row.
        r.list.filter = "words"
        await r.turn()
        r.model.editor?.type(long)
        r.list.filter = "changed"
        await r.turn()
        XCTAssertEqual(r.list.filter, "words")
        XCTAssertEqual(r.chosen, ["a"])
        XCTAssertEqual(r.model.editor?.message, ProcessNoteStore.tooLong(2_001))
    }

    func testAnEntryThatGoesWhileItsTextIsTyped() async throws {
        let r = Rig(three())
        await r.choose("c")
        r.model.editor?.type("mine")
        put(r.store, note("/opt/c", nil, "theirs", .red))
        XCTAssertEqual(r.model.editor?.message, ProcessNoteEditor.elsewhere)
        put(r.store, note("/opt/c"))
        await r.turn()
        XCTAssertEqual(r.names, ["a", "b"])
        XCTAssertEqual(r.model.editor?.text, "mine")
        XCTAssertEqual(r.model.editor?.message, ProcessNoteEditor.removedMeanwhile)
        r.model.editor?.type("mine, longer")
        XCTAssertEqual(r.model.editor?.message, ProcessNoteEditor.removedMeanwhile, "it still holds")
        XCTAssertTrue(r.model.saveText())
        await r.turn()
        XCTAssertEqual(r.store.notes.note(.init(path: "/opt/c")), note("/opt/c", nil, "mine, longer"))
        XCTAssertEqual(r.chosen, ["c"], "made anew, and still the one in the panel")
        XCTAssertTrue(r.model.editor?.message == nil && r.model.editor?.isDirty == false)

        // Revert gives the text up, and there is no entry any more.
        r.model.editor?.type("again")
        put(r.store, note("/opt/c"))
        await r.turn()
        r.model.revertText()
        await r.turn()
        XCTAssertTrue(r.model.editor == nil && r.comment("c") == nil)

        // One that nobody types in goes at once.
        await r.choose("a")
        put(r.store, note("/opt/a"))
        await r.turn()
        XCTAssertTrue(r.model.editor == nil)
    }

    /// A text that could be saved: going on to the next row would save it, and with it bring back what has just been removed.
    func testDeleteWhileAShortTextIsTypedDoesNotBringTheEntryBack() async throws {
        let r = Rig(three())
        await r.choose("a")
        r.model.editor?.type("mine")
        r.list.onDelete?()
        await r.turn()
        XCTAssertEqual(r.names, ["b", "c"], "it stays removed")
        XCTAssertEqual(r.chosen, [], "the choice does not go on: the text is not saved")
        XCTAssertEqual(r.model.editor?.text, "mine")
        XCTAssertEqual(r.model.editor?.message?.hasPrefix(ProcessNoteEditor.removedMeanwhile), true)
        XCTAssertTrue(r.model.undo())
        await r.turn()
        XCTAssertEqual(r.comment("a"), "first")
        XCTAssertEqual(r.model.editor?.text, "mine")
    }

    /// An emptied field of an entry that is removed is nothing to keep: the choice goes on, and no field stays without an entry.
    func testDeleteAfterTheTextWasEmptiedGoesOn() async throws {
        for blank in ["", " "] {
            let r = Rig(three())
            await r.choose("a")
            r.model.editor?.type(blank)
            r.list.onDelete?()
            await r.turn()
            XCTAssertEqual(r.names, ["b", "c"])
            XCTAssertEqual(r.chosen, ["b"])
            XCTAssertEqual(r.model.editor?.text, r.comment("b"))
            XCTAssertTrue(r.model.editor?.message == nil)
            XCTAssertTrue(r.model.undo())
            await r.turn()
            XCTAssertEqual(r.comment("a"), "first")
            XCTAssertEqual(r.model.editor?.text, "first")
        }
    }

    func testDeleteInTheListAndUndoWhileTyped() async throws {
        let r = Rig(three())
        await r.choose("a")
        r.model.editor?.type(long)
        r.list.onDelete?()
        await r.turn()
        XCTAssertEqual(r.names, ["b", "c"])
        XCTAssertEqual(r.chosen, [], "the choice does not go on: the text is not saved")
        XCTAssertEqual(r.model.editor?.text, long)
        XCTAssertEqual(r.model.editor?.message?.hasPrefix(ProcessNoteEditor.removedMeanwhile), true)
        // No row to go back to, and still nothing is lost.
        await r.choose("c")
        XCTAssertEqual(r.chosen, [])
        XCTAssertEqual(r.model.editor?.text, long)
        r.model.editor?.type("mine")
        XCTAssertTrue(r.model.undo())
        await r.turn()
        XCTAssertEqual(r.chosen, ["a"])
        XCTAssertEqual(r.model.editor?.text, "mine")
        XCTAssertTrue(r.model.editor?.message == nil, "the entry is back as it was")
        XCTAssertEqual(r.comment("a"), "first")
        // Undo of another one goes there, and saves this one first.
        put(r.store, note("/opt/d", nil, "fourth"))
        r.model.remove(r.list.visible.filter { $0.path == "/opt/d" })
        XCTAssertTrue(r.model.undo())
        await r.turn()
        XCTAssertEqual(r.comment("a"), "mine")
        XCTAssertEqual(r.model.editor?.text, "fourth")
    }

    func testAnEmptyTextTakesTheEntryAwayAndUndoHasIt() async throws {
        let r = Rig(three())
        await r.choose("a")
        r.model.editor?.type(" \n")
        XCTAssertTrue(r.model.saveText())
        await r.turn()
        XCTAssertEqual(r.names, ["b", "c"])
        XCTAssertTrue(r.model.editor == nil)
        XCTAssertEqual(r.model.undoLine, "1 entry removed.")
        XCTAssertEqual(r.spoken.last, "1 entry removed.")
        XCTAssertTrue(r.model.undo())
        await r.turn()
        XCTAssertEqual(r.model.editor?.text, "first")
        await r.choose("c")
        r.model.editor?.type("")
        XCTAssertTrue(r.model.saveText())
        XCTAssertEqual(r.store.notes.note(.init(path: "/opt/c")), note("/opt/c", nil, "", .red), "its colour keeps it")
        XCTAssertTrue(r.model.undoLine == nil)
    }

    func testTheColourAndCollapsedTakeTheTextAlong() async throws {
        let r = Rig(three())
        await r.choose("b")
        r.model.editor?.type("typed")
        r.model.collapseEntry(false)
        r.model.highlightEntry(nil)
        await r.turn()
        XCTAssertEqual(r.store.notes.note(.init(path: "/opt/b")), note("/opt/b", nil, "typed"), "it has not gone for having no colour")
        XCTAssertTrue(r.model.undoLine == nil && r.model.editor?.isDirty == false)
        XCTAssertEqual(r.spoken, ["Collapse by Default, off", "Not highlighted"])
        r.model.editor?.type(long)
        r.model.highlightEntry(.green)
        XCTAssertEqual(r.store.notes.note(.init(path: "/opt/b")), note("/opt/b", nil, "typed", .green), "the colour alone")
        XCTAssertEqual(r.model.editor?.text, long)
        r.model.editor?.type("")
        r.model.highlightEntry(nil)
        await r.turn()
        XCTAssertEqual(r.names, ["a", "c"])
        XCTAssertEqual(r.model.undoLine, "1 entry removed.")
        XCTAssertTrue(r.model.editor == nil)
        r.model.undo()
        await r.turn()
        XCTAssertEqual(r.model.entry, note("/opt/b", nil, "typed", .green))
    }

    func testQuittingAndStoppingKeepWhatFits() async throws {
        let blanks = String(repeating: " ", count: 2_000)
        for (typed, kept) in [("mine", "mine"), (long, String(long.dropLast())), (blanks + "seen", "seen")] {
            let quits = Rig(three()), stops = Rig(three())
            for r in [quits, stops] {
                await r.choose("a")
                r.model.editor?.type(typed)
            }
            quits.center.post(name: NSApplication.willTerminateNotification, object: nil)
            XCTAssertEqual(quits.comment("a"), kept)
            stops.model.stop()
            XCTAssertEqual(stops.comment("a"), kept)
            XCTAssertTrue(stops.model.editor == nil)
            await stops.choose("c")
            XCTAssertTrue(stops.model.editor == nil, "closed")
        }
    }

    /// Two entries of one file: each has its own text, and no arguments are read.
    func testAnEntryWithArgumentsIsNotTheOneWithout() async throws {
        let store = ProcessNoteStore(file: nil)
        put(store, note("/opt/tool", secret, "exact"), note("/opt/tool", nil, "any"))
        let r = Rig(store)
        for row in r.list.visible {
            let isExact = row.cells[5].text == "Only these"
            r.list.selection = [row.id]
            await r.turn()
            XCTAssertEqual(r.model.editor?.text, isExact ? "exact" : "any")
            r.model.show(arguments: true)
            XCTAssertEqual(r.model.showsArguments, isExact)
            r.model.editor?.type(isExact ? "exact 2" : "any 2")
            XCTAssertTrue(r.model.saveText())
        }
        XCTAssertEqual(store.notes.note(.init(path: "/opt/tool", arguments: secret))?.comment, "exact 2")
        XCTAssertEqual(r.comment("tool"), "any 2")
        await r.choose()
        XCTAssertFalse(r.model.showsArguments)
        XCTAssertFalse((r.spoken + [r.model.said ?? ""]).contains { $0.contains("hunter2") })
    }

    func testTheHeightIsKeptWithTheLayout() {
        XCTAssertEqual(Rig(three()).model.panel, 150)
        let r = Rig(three())
        r.model.move(panel: 210, isDone: false)
        XCTAssertTrue(r.kept.isEmpty, "not at each step of the mouse")
        r.model.move(panel: 210, isDone: true)
        r.list.widen("comment", to: 300)
        r.list.usualColumns()
        XCTAssertEqual(r.kept.map { $0.widths["panel"] }, [210, 210, 210], "the columns do not take it away")
        let again = PlainListLayout(stored: r.kept.last?.kept)
        XCTAssertEqual(Rig(three(), layout: again).model.panel, 210)
        XCTAssertEqual(Rig(three(), layout: again).list.shownColumns.map(\.id), ProcessNoteList.columns.map(\.id))
        for (wild, height) in [(1.0, 96.0), (.nan, 150), (1e9, 2_000)] {
            r.model.move(panel: wild, isDone: false)
            XCTAssertEqual(r.model.panel, height)
        }
        func shown(_ height: Double, _ all: Double, _ hasMessage: Bool = false, _ hasArguments: Bool = false) -> Double {
            ProcessNotePanelHeight.shown(height, in: all, hasMessage: hasMessage, hasArguments: hasArguments)
        }
        XCTAssertEqual([shown(150, 400), shown(150, 260), shown(150, 200), shown(300, 299), shown(96, 400, true), shown(150, 400, true, true), shown(150, 0)], [150, 118, 96, 157, 140, 200, 0])
    }
}

/// #3171: the panel in its window. That is built and never shown.
@MainActor
final class ProcessNotePanelWindowTests: XCTestCase {
    private func opened(_ store: ProcessNoteStore) async throws -> (ProcessNoteWindow, ProcessNoteList, ProcessNoteNSWindow, PlainListTable) {
        let (notes, window) = try open(store)
        await settle(window)
        return (notes, try XCTUnwrap(notes.model), window, try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first))
    }
    private func open(_ store: ProcessNoteStore) throws -> (ProcessNoteWindow, ProcessNoteNSWindow) {
        let notes = ProcessNoteWindow()
        notes.present = { _ in }
        notes.rememberFrame = { _ in }
        notes.isOnTop = { false }
        notes.makeModel = { ProcessNoteList(store: store, quitting: NotificationCenter()) }
        notes.extLive = true
        addTeardownBlock { @MainActor in notes.extLive = false }
        XCTAssertTrue(notes.open())
        return (notes, try XCTUnwrap(notes.window))
    }
    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func field(_ window: NSWindow?) -> ProcessNoteTextView? { views(ProcessNoteTextView.self, in: window?.contentView).last }
    private func settle(_ window: NSWindow?) async {
        for _ in 0..<8 { window?.contentView?.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .milliseconds(5)) }
    }
    private func key(_ text: String, _ code: UInt16, _ held: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: held, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    }
    private func three() -> ProcessNoteStore {
        let store = ProcessNoteStore(file: nil)
        put(store, note("/opt/a", nil, "first"), note("/opt/b", nil, "second", .blue), note("/opt/c", secret, "third"))
        return store
    }
    private func comment(_ store: ProcessNoteStore, _ path: String) -> String? { store.notes.note(.init(path: path))?.comment }
    private func pick(_ table: PlainListTable, _ row: Int) async {
        table.selectRowIndexes([row], byExtendingSelection: false)
        await settle(table.window)
    }

    func testAllWaysOfClosingSave() async throws {
        func typed(_ text: String, _ close: (ProcessNoteWindow, ProcessNoteNSWindow) throws -> Void) async throws -> String? {
            let store = three(), (notes, model, window, table) = try await opened(store)
            await pick(table, 0)
            let field = try XCTUnwrap(field(window))
            XCTAssertTrue(window.makeFirstResponder(field))
            field.selectAll(nil)
            field.insertText(text, replacementRange: field.selectedRange())
            XCTAssertEqual(model.editor?.text, text)
            try close(notes, window)
            return comment(store, "/opt/a")
        }
        let button = try await typed("by the button") { $1.performClose(nil); XCTAssertTrue($0.window == nil) }
        XCTAssertEqual(button, "by the button")
        let commandW = try await typed("by Command-W") { notes, window in
            XCTAssertTrue(window.performKeyEquivalent(with: try key("w", 13, .command)))
            XCTAssertTrue(notes.window == nil)
        }
        XCTAssertEqual(commandW, "by Command-W")
        let escape = try await typed("by Escape") { notes, window in
            window.sendEvent(try key("\u{1B}", 53))
            XCTAssertTrue(notes.window == nil)
        }
        XCTAssertEqual(escape, "by Escape")
        let off = try await typed("the extension") { notes, _ in notes.extLive = false }
        XCTAssertEqual(off, "the extension")
        let keys = try await typed("by Command-S") { notes, window in
            XCTAssertTrue(window.performKeyEquivalent(with: try key("s", 1, .command)))
            XCTAssertTrue(notes.window === window)
        }
        XCTAssertEqual(keys, "by Command-S")
        let left = try await typed("by leaving") { _, window in XCTAssertTrue(window.makeFirstResponder(nil)) }
        XCTAssertEqual(left, "by leaving")
        let twice = try await typed(long) { notes, window in
            window.performClose(nil)
            XCTAssertTrue(notes.window === window, "once, to read why")
            XCTAssertEqual(notes.model?.editor?.message?.hasSuffix(ProcessNoteEditor.onceMoreCut), true)
            window.performClose(nil)
            XCTAssertTrue(notes.window == nil)
        }
        XCTAssertEqual(twice, String(long.dropLast()))
    }

    /// #3167: with the keys in the list Command-S writes the list; in the comment it keeps the comment.
    func testCommandSIsOfTheListOnlyWhileItHasTheKeys() async throws {
        let store = three(), (_, _, window, table) = try await opened(store)
        var saved = 0
        table.onSave = { saved += 1 }
        await pick(table, 0)
        let first = try XCTUnwrap(field(window))
        XCTAssertTrue(window.makeFirstResponder(first))
        first.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
        await settle(window)
        XCTAssertTrue(window.performKeyEquivalent(with: try key("s", 1, .command)))
        XCTAssertTrue(saved == 0 && comment(store, "/opt/a") == "typed first", "\(saved) \(comment(store, "/opt/a") ?? "none")")
        XCTAssertTrue(window.makeFirstResponder(table))
        XCTAssertFalse(first.performKeyEquivalent(with: try key("s", 1, .command)), "the comment leaves it, whichever is asked first")
        XCTAssertTrue(window.performKeyEquivalent(with: try key("s", 1, .command)))
        XCTAssertEqual(saved, 1, "the list's")
    }

    func testUndoOfOneEntryDoesNotReachAnother() async throws {
        let store = three(), (_, model, window, table) = try await opened(store), undo = try XCTUnwrap(window.undoManager)
        await pick(table, 0)
        let first = try XCTUnwrap(field(window))
        XCTAssertTrue(window.makeFirstResponder(first))
        first.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
        await settle(window)
        XCTAssertTrue(undo.canUndo, "control")
        // In the field Command-Z is the field's own: the window does not take the key.
        put(store, note("/opt/d", nil, "x"))
        model.remove(model.list.visible.filter { $0.path == "/opt/d" })
        _ = window.performKeyEquivalent(with: try key("z", 6, .command))
        XCTAssertTrue(comment(store, "/opt/d") == nil)
        XCTAssertTrue(window.makeFirstResponder(table))
        await pick(table, 1)
        XCTAssertEqual(comment(store, "/opt/a"), "typed first")
        let second = try XCTUnwrap(field(window))
        XCTAssertEqual(second.string, "second")
        XCTAssertFalse(undo.canUndo || undo.canRedo)
        XCTAssertEqual(views(ProcessNoteTextView.self, in: window.contentView).count, 1)
        // In the list it is Undo of the list.
        XCTAssertTrue(window.performKeyEquivalent(with: try key("z", 6, .command)))
        XCTAssertEqual(comment(store, "/opt/d"), "x")
    }

    /// The text does not change with the row here, so nothing else takes the undo entries away.
    func testTwoEntriesWithOneTextHaveTwoFields() async throws {
        let store = three(), (_, _, window, table) = try await opened(store), undo = try XCTUnwrap(window.undoManager)
        await pick(table, 0)
        let first = try XCTUnwrap(field(window))
        XCTAssertTrue(window.makeFirstResponder(first))
        first.selectAll(nil)
        first.insertText("second", replacementRange: first.selectedRange())
        XCTAssertTrue(undo.canUndo, "control")
        XCTAssertTrue(window.makeFirstResponder(table))
        await pick(table, 1)
        XCTAssertFalse(field(window) === first)
        XCTAssertFalse(undo.canUndo || undo.canRedo)
        XCTAssertEqual(comment(store, "/opt/a"), "second")
    }

    func testTheColoursByMouseAndByKeys() async throws {
        let store = three(), (_, model, window, table) = try await opened(store)
        await pick(table, 0)
        let field = try XCTUnwrap(field(window)), marks = try XCTUnwrap(views(ProcessNoteColourView.self, in: window.contentView).first)
        XCTAssertTrue(window.makeFirstResponder(field))
        func mouse(_ type: NSEvent.EventType, _ n: Int) throws -> NSEvent {
            let box = marks.convert(marks.box(n), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: box.midX, y: box.midY), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        marks.mouseDown(with: try mouse(.leftMouseDown, 1))
        marks.mouseUp(with: try mouse(.leftMouseUp, 3))
        XCTAssertTrue(model.entry?.highlight == nil, "let go on another mark")
        marks.mouseDown(with: try mouse(.leftMouseDown, 1))
        marks.mouseUp(with: try mouse(.leftMouseUp, 1))
        XCTAssertEqual(model.entry?.highlight, "red")
        XCTAssertTrue(window.firstResponder === field, "the comment keeps the keys")
        await settle(window)

        field.insertTab(nil)
        XCTAssertTrue(window.firstResponder === marks, "Tab goes to \(String(describing: window.firstResponder.map { type(of: $0) }))")
        marks.keyDown(with: try key("\t", 48, .shift))
        XCTAssertTrue(window.firstResponder === field, "and back")
        field.insertTab(nil)
        for _ in 0..<3 { marks.keyDown(with: try key("\u{F703}", 124)) }
        XCTAssertEqual(model.entry?.highlight, "red", "the arrows only go there")
        marks.keyDown(with: try key(" ", 49))
        XCTAssertEqual(model.entry?.highlight, "green")
        for _ in 0..<9 { marks.keyDown(with: try key("\u{F702}", 123)) }
        marks.keyDown(with: try key("\r", 36))
        XCTAssertTrue(model.entry != nil && model.entry?.highlight == nil)
        marks.keyDown(with: try key("\t", 48))
        XCTAssertFalse(window.firstResponder === marks, "Tab goes on")

        let named = (marks.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
        XCTAssertEqual(named.map { $0.accessibilityLabel() }, ["None", "Red", "Orange", "Yellow", "Green", "Blue", "Purple"])
        XCTAssertEqual(named.last?.accessibilityPerformPress(), true)
        XCTAssertEqual(model.entry?.highlight, "purple")
        await settle(window)
        XCTAssertEqual(named.map { ($0.accessibilityValue() as? NSNumber)?.boolValue }, [false, false, false, false, false, false, true])
        XCTAssertEqual(marks.view(marks, stringForToolTip: 0, point: NSPoint(x: marks.box(2).midX, y: marks.box(2).midY), userData: nil), "Orange")
    }

    /// Not async: as an async row it ended the process (tickets 2 and 3), "freed pointer was not the last allocation".
    func testTheArgumentsAreThereOnlyAfterShow() throws {
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let (notes, window) = try open(three())
        let model = try XCTUnwrap(notes.model), content = try XCTUnwrap(window.contentView)
        func words(_ tree: [AXTreeNode]) -> String { tree.flatMap { [$0.label, $0.title, $0.value, $0.help] }.joined(separator: "\n") }
        func turn() { for _ in 0..<5 { content.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
        func choose(_ row: Int) throws {
            try XCTUnwrap(views(PlainListTable.self, in: content).first).selectRowIndexes([row], byExtendingSelection: false)
            turn()
        }
        turn()
        try choose(2)
        let before = words(AXTreeSupport.poll(content) { words($0).contains("Only with 3 arguments") })
        XCTAssertTrue(before.contains("Only with 3 arguments"))
        XCTAssertFalse(before.contains("hunter2") || before.contains("--token"))
        model.show(arguments: true)
        let after = AXTreeSupport.poll(content) { words($0).contains("hunter2") }
        XCTAssertTrue(words(after).contains("--token=hunter2"))
        XCTAssertTrue(words(after).contains("two\\nlines"), "a line break is written out")
        XCTAssertFalse(after.contains { $0.help.contains("hunter2") }, "no tooltip")
        XCTAssertFalse(views(NSTextField.self, in: content).contains { $0.isSelectable && $0.stringValue.contains("hunter2") })
        XCTAssertFalse(views(NSTextView.self, in: content).contains { $0.string.contains("hunter2") })

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        turn()
        XCTAssertFalse(model.showsArguments, "the window lost the keys")
        let hidden = words(AXTreeSupport.poll(content) { !words($0).contains("hunter2") })
        XCTAssertFalse(hidden.contains("hunter2"))
        model.show(arguments: true)
        try choose(1)
        XCTAssertFalse(model.showsArguments, "another row")
        try choose(2)
        XCTAssertFalse(model.showsArguments, "and back")
        model.show(arguments: true)
        window.performClose(nil)
        XCTAssertFalse(model.showsArguments, "closed")
    }

    /// Three rows and two lines of the comment, with permanent bars too; with a message as well.
    func testTheSmallestWindow() async throws {
        _ = ThemeStore.shared
        let (_, model, window, table) = try await opened(three())
        window.setContentSize(ProcessNoteWindow.contentMinSize(scale: ThemeRuntime.scale))
        await settle(window)
        let scroll = try XCTUnwrap(table.enclosingScrollView), none = scroll.frame.height
        await pick(table, 2)
        XCTAssertEqual(scroll.frame.height, none, "the list does not jump")
        XCTAssertTrue(views(PlainListTable.self, in: window.contentView).first === table, "nor is it made anew")
        func check(_ what: String) throws {
            let bar = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy), box = try XCTUnwrap(field(window)?.enclosingScrollView)
            XCTAssertGreaterThanOrEqual(scroll.frame.height - (table.headerView?.frame.height ?? 0) - bar, 3 * table.rowHeight, what)
            XCTAssertGreaterThanOrEqual(box.frame.height, 2 * NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: sz(12))) + 6, what)
            let marks = try XCTUnwrap(views(ProcessNoteColourView.self, in: window.contentView).first), content = try XCTUnwrap(window.contentView)
            let place = marks.convert(marks.bounds, to: content)
            XCTAssertTrue(content.bounds.contains(place), "\(what): \(place)")
        }
        try check("usual")
        model.editor?.type(long)
        await settle(window)
        try check("with a message")
        model.editor?.type("short")
        model.move(panel: 96, isDone: false)
        await settle(window)
        try check("the lowest panel")
        model.show(arguments: true)
        await settle(window)
        try check("with the arguments")
    }

    /// Printed: from choosing a row to its text in the field, 1,000 entries with the longest comments.
    func testTheTimeToTheTextOfAThousandEntries() async throws {
        let store = ProcessNoteStore(file: nil), text = String(repeating: "Answers the shop. ", count: 110)
        XCTAssertNil(store.change { $0.set((1_000..<2_000).map { note("/opt/tools/api \($0)", nil, "\($0) " + text) }); return nil })
        let (_, model, window, table) = try await opened(store)
        var times: [Double] = []
        for row in stride(from: 10, to: 1_000, by: 99) {
            let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), wanted = "\(1_000 + row) "
            table.selectRowIndexes([row], byExtendingSelection: false)
            while field(window)?.string.hasPrefix(wanted) != true, times.count < 100, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start < 3_000_000_000 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .microseconds(200))
            }
            XCTAssertEqual(field(window)?.string.hasPrefix(wanted), true)
            times.append(Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e6)
        }
        let typing = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        model.editor?.type("typed")
        model.saveText()
        let saved = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - typing) / 1e6
        print("NOTE PANEL 1000: a row to its text in \(times.map { ($0 * 10).rounded() / 10 }) ms, saved in \(saved) ms (debug build)")
        XCTAssertLessThan(times.sorted()[times.count / 2], 500)
    }

    // MARK: Always in background (#3183). Not async, as the row above about the arguments.

    private func turn(_ window: NSWindow) { for _ in 0..<5 { window.contentView?.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } }
    private func choose(_ row: Int, _ window: NSWindow) throws {
        try XCTUnwrap(views(PlainListTable.self, in: window.contentView).first).selectRowIndexes([row], byExtendingSelection: false)
        turn(window)
    }
    /// What an assistive client reads as the state of a tick.
    private func tick(_ element: Any, _ name: String, _ depth: Int = 0) -> Bool? {
        guard depth < 60, let one = element as? NSObject else { return nil }
        func read(_ key: String) -> Any? { one.responds(to: Selector(key)) ? one.value(forKey: key) : nil }
        if read("accessibilityRole") as? String == NSAccessibility.Role.checkBox.rawValue,
           [read("accessibilityLabel"), read("accessibilityTitle")].contains(where: { $0 as? String == name || ($0 as? NSAttributedString)?.string == name }),
           let value = read("accessibilityValue") as? NSNumber { return value.boolValue }
        for child in read("accessibilityChildren") as? [Any] ?? [] { if let found = tick(child, name, depth + 1) { return found } }
        return nil
    }

    func testTheTickOfThePanel() throws {
        let restore = AXTreeSupport.axOn()
        defer { restore() }
        let store = ProcessNoteStore(file: nil), name = "Always in background"
        put(store, note("/bin/zsh", nil, "shell"), note("/opt/a", nil, "first"))
        let (notes, window) = try open(store), model = try XCTUnwrap(notes.model), content = try XCTUnwrap(window.contentView)
        turn(window)
        try choose(0, window)
        XCTAssertEqual(tick(content, name), false)
        model.editor?.type("typed")
        model.backgroundEntry(true)
        turn(window)
        XCTAssertEqual(tick(content, name), true)
        XCTAssertEqual(store.notes.note(.init(path: "/opt/a"))?.isAlwaysInBackground, true)
        XCTAssertEqual(comment(store, "/opt/a"), "typed", "what is typed goes along")
        try choose(1, window)
        let grey = try XCTUnwrap(AXTreeSupport.poll(content) { $0.contains { $0.named(name) && !$0.enabled } }.first { $0.named(name) && !$0.enabled })
        XCTAssertEqual(grey.help, "Always in Background is not possible: it is part of macOS")
        model.backgroundEntry(true)
        XCTAssertEqual(store.notes.note(.init(path: "/bin/zsh"))?.isAlwaysInBackground, false)
        XCTAssertEqual(model.said, "Always in Background is not possible: it is part of macOS")
    }

    /// At the smallest window: both ticks and Revert beside each other, and the lines of the store and of the keeper whole.
    func testNothingIsCutInTheSmallestWindow() throws {
        _ = ThemeStore.shared
        let restore = AXTreeSupport.axOn(), scale = ThemeRuntime.scale
        defer { restore(); ThemeRuntime.scale = scale }
        let trouble = "New programs cannot be noticed now, so Always in Background does not work: Too many open files."
        for size in [0.85, 1, 1.5] as [CGFloat] {
            ThemeRuntime.scale = size
            let file = tempDir().appendingPathComponent("notes.json")
            try Data("{".utf8).write(to: file)
            let store = ProcessNoteStore(file: file), problem = try XCTUnwrap(store.problem)
            put(store, note("/opt/a", nil, "first"), note("/opt/b", nil, "second"))
            let (notes, window) = try open(store), model = try XCTUnwrap(notes.model), content = try XCTUnwrap(window.contentView)
            model.follow(trouble: Just(trouble).eraseToAnyPublisher())
            window.setContentSize(ProcessNoteWindow.contentMinSize(scale: size))
            turn(window)
            try choose(0, window)
            model.editor?.type("typed")
            let names = ["Collapse by default", "Always in background", "Revert"]
            let tree = AXTreeSupport.poll(content) { tree in names.allSatisfy { name in tree.contains { $0.named(name) } } }
            let all = window.convertToScreen(content.convert(content.bounds, to: nil))
            let row = try names.map { name in try XCTUnwrap(tree.first { $0.named(name) && $0.frame.width > 0 }, name).frame }
            let marks = try XCTUnwrap(views(ProcessNoteColourView.self, in: content).first)
            var end = window.convertToScreen(marks.convert(marks.bounds, to: nil)).maxX
            for (name, place) in zip(names, row) {
                XCTAssertTrue(all.contains(place), "\(size) \(name): \(place) in \(all)")
                XCTAssertGreaterThanOrEqual(place.minX, end, "\(size) \(name)")
                end = place.maxX
            }
            let lines = try [problem, trouble].map { text in try XCTUnwrap(tree.first { $0.named(text) && $0.frame.height > 0 }, text).frame }
            for (text, place) in zip([problem, trouble], lines) {
                let needs = (text as NSString).boundingRect(with: NSSize(width: all.width - 2 * sz(8), height: 1_000), options: .usesLineFragmentOrigin,
                                                            attributes: [.font: NSFont.systemFont(ofSize: sz(11))]).height
                XCTAssertTrue(all.contains(place), "\(size): \(place) in \(all)")
                XCTAssertGreaterThanOrEqual(place.height, needs - 2, "\(size): \(text)")
            }
            XCTAssertFalse(lines.first?.intersects(lines.last ?? .zero) ?? true, "\(size)")
            XCTAssertLessThanOrEqual(lines.map(\.maxY).max() ?? 0, row.map(\.minY).min() ?? 0, "\(size): under the panel")
            notes.extLive = false
        }
    }

    /// For the eye.
    func testLooks() async throws {
        guard let dir = ProcessInfo.processInfo.environment["PROSPER_RENDER_DIR"] else { throw XCTSkip("no folder") }
        _ = ThemeStore.shared
        let saved = (ThemeRuntime.palette, NSApp?.appearance)
        defer { ThemeRuntime.palette = saved.0; NSApp?.appearance = saved.1 }
        func picture(_ name: String, isDark: Bool, row: String, isSmall: Bool = false, shows: Bool = false, hasTrouble: Bool = false) async throws {
            NSApplication.shared.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            ThemeRuntime.palette = try isDark ? saved.0 : ProcessThreadsPageTests.theme("daylight")
            let file = hasTrouble ? tempDir().appendingPathComponent("notes.json") : nil
            try file.map { try Data("{".utf8).write(to: $0) }
            let store = ProcessNoteStore(file: file)
            let words = ["Answers the shop. Restart it after midnight only, and ask the night shift before you do.\nIts port is 8080.", "", "Backup, may use the disk", "Belongs to the old printer", "", "Build server"]
            for (n, color) in ProcessHighlight.allCases.enumerated() {
                put(store, note("/opt/tools/bin/api-\(color.rawValue)", n == 2 ? ["api-yellow", "--port=8080", "--name=the shop", ""] : nil, words[n], color, collapsed: n % 3 == 0, always: n % 2 == 0))
            }
            put(store, note("/Users/example/Projects/a folder with a long name/build/release/worker", nil, "No colour, only a comment"))
            let (notes, model, window, table) = try await opened(store)
            if hasTrouble { model.follow(trouble: Just("New programs cannot be noticed now, so Always in Background does not work: Too many open files.").eraseToAnyPublisher()) }
            window.contentView?.appearance = NSApp?.appearance
            if isSmall { window.setContentSize(ProcessNoteWindow.contentMinSize(scale: ThemeRuntime.scale)) }
            await pick(table, try XCTUnwrap(model.list.visible.firstIndex { $0.cells.first?.text == row }))
            if shows { model.show(arguments: true) } else { model.editor?.type((model.editor?.text ?? "") + " Typed.") }
            await settle(window)
            let page = try XCTUnwrap(window.contentView), picture = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(page.bounds.width) * 2, pixelsHigh: Int(page.bounds.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            picture.size = page.bounds.size
            page.cacheDisplay(in: page.bounds, to: picture)
            try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            notes.extLive = false
        }
        try await picture("look-dark-panel", isDark: true, row: "api-red")
        try await picture("look-light-panel", isDark: false, row: "api-red")
        try await picture("look-dark-panel-small", isDark: true, row: "worker", isSmall: true)
        try await picture("look-light-panel-small", isDark: false, row: "api-red", isSmall: true)
        try await picture("look-light-panel-arguments", isDark: false, row: "api-yellow", shows: true)
        let scale = ThemeRuntime.scale
        defer { ThemeRuntime.scale = scale }
        for size in [1, 1.5] as [CGFloat] {
            ThemeRuntime.scale = size
            try await picture("look-dark-both-lines-\(size)", isDark: true, row: "api-red", isSmall: true, hasTrouble: true)
            try await picture("look-light-both-lines-\(size)", isDark: false, row: "api-red", isSmall: true, hasTrouble: true)
        }
    }
}
